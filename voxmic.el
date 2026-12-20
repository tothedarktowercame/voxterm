;;; voxmic.el --- Voxterm's microphone inside Android Emacs  -*- lexical-binding: t -*-

;; A toggle microphone for Emacs on Android.  The first press starts
;; recording, the second stops it; the recording is sent to the Voxterm
;; server on Zone, which transcribes it (POST /transcribe) and routes the
;; text the same way the browser page does (POST /route, sink "emacs"
;; puts it into Zone's Emacs through `voxterm-insert').  It runs beside
;; tt-mirror, not over it.
;;
;; Pieces:
;; - `voxmic-program': the AAudio recorder built from android/voxrec.c.
;;   Emacs runs it as an ordinary subprocess and stops it with SIGINT.
;; - `voxmic-curl-program': curl, from Termux (Emacs shares its uid),
;;   reading the Voxterm basic-auth login from `voxmic-netrc-file'.
;; - An extra-keys button (see `voxmic-extra-keys-setup'), labelled
;;   "Mic", "[REC]" while recording, "Mic.." while sending and "Mic!"
;;   after a failure (details in *voxmic*).
;;
;; Android silences the microphone while Emacs is in the background, so
;; keep Emacs in front while talking.  The recorder reports the silenced
;; (zero) frames, and voxmic warns when most of a recording was silent.

;;; Code:

(require 'json)
(require 'seq)
(require 'subr-x)
(require 'url-parse)
(require 'url-util)

(defgroup voxmic nil
  "Record in Android Emacs and transcribe through Voxterm."
  :group 'convenience
  :prefix "voxmic-")

(defcustom voxmic-program (locate-user-emacs-file "bin/voxrec")
  "The recorder: android/voxrec.c built for this device."
  :type 'file)

(defcustom voxmic-curl-program
  (or (executable-find "curl")
      (and (file-executable-p "/data/data/com.termux/files/usr/bin/curl")
           "/data/data/com.termux/files/usr/bin/curl")
      "curl")
  "curl, used to talk to the Voxterm server."
  :type 'file)

(defcustom voxmic-url "https://zone.hyperreal.enterprises/voxterm/"
  "Base URL of the Voxterm server, with a trailing slash."
  :type 'string)

(defcustom voxmic-netrc-file (expand-file-name "~/.netrc")
  "Netrc file with the Voxterm basic-auth login, or nil for none."
  :type '(choice file (const nil)))

(defcustom voxmic-model "small.en"
  "Voxterm transcription model (the browser page's default)."
  :type 'string)

(defcustom voxmic-sink "emacs"
  "Where the text goes.
A string is a Voxterm sink (\"emacs\", \"tmux\" or \"none\"), routed by
the server just as the browser page routes it.  The symbol `local'
inserts the text at point in this Emacs instead."
  :type '(choice string (const local)))

(defcustom voxmic-submit t
  "Non-nil means the routed text is submitted (RET), as on the browser page."
  :type 'boolean)

(defcustom voxmic-max-seconds 120
  "The recorder stops by itself after this many seconds."
  :type 'number)

(defcustom voxmic-labels
  '((idle . "Mic") (recording . "[REC]") (sending . "Mic..") (failed . "Mic!"))
  "Extra-keys button label for each state.
`sending' lasts from the end of a recording until the text is
delivered; `failed' stays until the next recording starts, and the
*voxmic* buffer says what went wrong."
  :type '(alist :key-type symbol :value-type string))

(defvar voxmic--process nil "The running recorder, if any.")
(defvar voxmic--button nil "The (LABEL . KEYS) cell in `extra-keys-buttons'.")
(defvar voxmic--started nil "When the current recording started.")

(defun voxmic--log (fmt &rest args)
  "Log FMT with ARGS to the *voxmic* buffer and return the string."
  (let ((s (apply #'format fmt args)))
    (with-current-buffer (get-buffer-create "*voxmic*")
      (goto-char (point-max))
      (insert (format-time-string "%H:%M:%S ") s "\n"))
    s))

(defun voxmic--error (fmt &rest args)
  "Report an error loudly: echo area and the *voxmic* log."
  (let ((s (apply #'voxmic--log (concat "ERROR " fmt) args)))
    (voxmic--set-label 'failed)
    (message "voxmic: %s" s)
    (ding)))

(defun voxmic--set-label (state)
  "Show STATE (a key of `voxmic-labels') on the extra-keys button."
  (when voxmic--button
    (setcar voxmic--button (or (cdr (assq state voxmic-labels)) "Mic"))
    (force-mode-line-update t)))

(defun voxmic-recording-p ()
  "Return non-nil while recording."
  (and voxmic--process (process-live-p voxmic--process)))

;;;###autoload
(defun voxmic-toggle ()
  "Start recording, or stop and transcribe the recording."
  (interactive)
  (if (voxmic-recording-p)
      (voxmic-stop)
    (voxmic-start)))

(defun voxmic-start ()
  "Start the recorder."
  (interactive)
  (unless (file-executable-p voxmic-program)
    (user-error "voxmic: recorder not found: %s" voxmic-program))
  (let* ((wav (make-temp-file "voxmic-" nil ".wav"))
         (buf (generate-new-buffer " *voxmic-rec*")))
    (setq voxmic--started (float-time))
    (setq voxmic--process
          (make-process
           :name "voxmic-rec" :buffer buf :noquery t
           :connection-type 'pipe
           :command (list voxmic-program wav (number-to-string voxmic-max-seconds))
           :sentinel (lambda (proc _event)
                       (unless (process-live-p proc)
                         (voxmic--recorded proc wav)))))
    (voxmic--set-label 'recording)
    (voxmic--log "recording to %s" wav)
    (message "voxmic: recording; press Mic again to stop")))

(defun voxmic-stop ()
  "Stop the recorder; its sentinel sends the recording off.
Closing its standard input stops it.  Not SIGINT: under Android
Emacs's exec loader the signal killed the recorder before its
handler could write the file."
  (interactive)
  (when (voxmic-recording-p)
    (process-send-eof voxmic--process)))

(defun voxmic--summary (output)
  "Parse the recorder's summary line in OUTPUT into a plist."
  (when (string-match
         "frames=\\([0-9]+\\) seconds=\\([0-9.]+\\) peak=\\([0-9]+\\) rms=[0-9.]+ zero=\\([0-9]+\\)"
         output)
    (list :frames (string-to-number (match-string 1 output))
          :seconds (string-to-number (match-string 2 output))
          :peak (string-to-number (match-string 3 output))
          :zero (string-to-number (match-string 4 output)))))

(defun voxmic--recorded (proc wav)
  "Handle the end of recorder PROC, which wrote WAV."
  (voxmic--set-label 'idle)
  (setq voxmic--process nil)
  (let* ((buf (process-buffer proc))
         (output (if (buffer-live-p buf)
                     (with-current-buffer buf (buffer-string))
                   ""))
         (status (process-exit-status proc))
         (sum (voxmic--summary output)))
    (when (buffer-live-p buf) (kill-buffer buf))
    (voxmic--log "recorder exit %s: %s" status (string-trim output))
    (cond
     ((or (/= status 0) (null sum))
      (voxmic--error "recorder failed (exit %s): %s" status (string-trim output))
      (ignore-errors (delete-file wav)))
     ((< (plist-get sum :frames) 1600)
      (message "voxmic: recording too short, discarded")
      (ignore-errors (delete-file wav)))
     (t
      (when (> (plist-get sum :zero) (/ (plist-get sum :frames) 2))
        (voxmic--error "most of the recording was silent (%d of %d frames zero): was Emacs in the background?"
                       (plist-get sum :zero) (plist-get sum :frames)))
      (voxmic--set-label 'sending)
      (message "voxmic: transcribing %.1f s…" (plist-get sum :seconds))
      (voxmic--transcribe wav)))))

(defun voxmic--curl (name args stdin callback &optional on-fail)
  "Run curl with ARGS asynchronously; feed STDIN (a string) if non-nil.
CALLBACK gets the parsed JSON object (a hash table) on HTTP success.
Failures are reported with `voxmic--error' under NAME, and then
ON-FAIL, if non-nil, is called with no arguments."
  (let* ((buf (generate-new-buffer (format " *voxmic-%s*" name)))
         (proc
          (condition-case err
          (make-process
           :name (concat "voxmic-" name) :buffer buf :noquery t
           :connection-type 'pipe
           :coding 'utf-8
           :command (append (list voxmic-curl-program "-sS" "--fail-with-body"
                                  "--max-time" "120")
                            (and voxmic-netrc-file (file-exists-p voxmic-netrc-file)
                                 (list "--netrc-file" voxmic-netrc-file))
                            args)
           :sentinel
           (lambda (p _e)
             (unless (process-live-p p)
               (let ((out (with-current-buffer (process-buffer p) (buffer-string)))
                     (st (process-exit-status p)))
                 (kill-buffer (process-buffer p))
                 (if (/= st 0)
                     (progn
                       (voxmic--error "%s: curl exit %s: %s" name st (string-trim out))
                       (when on-fail (funcall on-fail)))
                   (condition-case err
                       (funcall callback (json-parse-string out))
                     (error (voxmic--error "%s: bad reply %S: %s"
                                           name (cadr err) (string-trim out))
                            (when on-fail (funcall on-fail)))))))))
            (error
             (kill-buffer buf)
             (voxmic--error "%s: cannot run %s: %s" name voxmic-curl-program
                            (error-message-string err))
             (when on-fail (funcall on-fail))
             nil))))
    (when proc
      (when stdin
        (process-send-string proc stdin))
      (process-send-eof proc))))

(defvar voxmic--unsent nil
  "A recording whose transcription failed, kept for `voxmic-retry'.")

(defun voxmic-retry ()
  "Send the last recording that failed to transcribe again."
  (interactive)
  (unless (and voxmic--unsent (file-exists-p voxmic--unsent))
    (user-error "voxmic: no unsent recording"))
  (voxmic--transcribe voxmic--unsent))

(defun voxmic--transcribe (wav)
  "Send WAV to Voxterm's /transcribe, then deliver the text.
If that fails, WAV is kept and named in the log; `voxmic-retry' sends it."
  (if (and voxmic-netrc-file (not (file-exists-p voxmic-netrc-file))
           (string-prefix-p "https:" voxmic-url))
      (progn
        (setq voxmic--unsent wav)
        (voxmic--error "no login file %s (a line: machine %s login USER password PASS); kept %s for M-x voxmic-retry"
                       voxmic-netrc-file (url-host (url-generic-parse-url voxmic-url)) wav))
  (voxmic--curl
   "transcribe"
   (list "-H" "Content-Type: audio/wav" "--data-binary" (concat "@" wav)
         (format "%stranscribe?model=%s" voxmic-url (url-hexify-string voxmic-model)))
   nil
   (lambda (reply)
     (ignore-errors (delete-file wav))
     (when (equal voxmic--unsent wav) (setq voxmic--unsent nil))
     (let ((err (gethash "error" reply))
           (text (string-trim (or (gethash "text" reply) ""))))
       (cond
        (err (voxmic--error "transcribe: %s" err))
        ((string-empty-p text)
         (voxmic--set-label 'idle)
         (message "voxmic: %s" (voxmic--log "heard nothing")))
        (t (voxmic--log "heard: %s" text)
           (voxmic--deliver text)))))
   (lambda ()
     (setq voxmic--unsent wav)
     (voxmic--log "kept the recording at %s; M-x voxmic-retry sends it" wav)))))

(defun voxmic--deliver (text)
  "Insert TEXT locally or route it through Voxterm, per `voxmic-sink'."
  (if (eq voxmic-sink 'local)
      (progn (insert text) (voxmic--set-label 'idle) (message "voxmic: %s" text))
    (voxmic--curl
     "route"
     (list "-H" "Content-Type: application/json" "--data-binary" "@-"
           (concat voxmic-url "route"))
     (json-encode `((text . ,text) (sink . ,voxmic-sink)
                    (submit . ,(if voxmic-submit t :json-false))))
     (lambda (reply)
       (if (eq (gethash "ok" reply) t)
           (progn
             (voxmic--set-label 'idle)
             (message "voxmic: %s" (voxmic--log "sent %d words → %s"
                                              (length (split-string text))
                                              (or (gethash "detail" reply) voxmic-sink))))
         (voxmic--error "route: %s" (gethash "detail" reply))
         (voxmic--keep-text text)))
     (lambda () (voxmic--keep-text text)))))

(defun voxmic--keep-text (text)
  "Put undelivered TEXT on the kill ring and say so."
  (kill-new text)
  (voxmic--log "undelivered text is on the kill ring: %s" text))

;;;; Extra keys button

(defvar extra-keys-buttons)
(defvar tt-mirror-input-mode-map)

(defun voxmic-extra-keys-setup ()
  "Add a Mic toggle to the extra-keys row.
The button sends the event `voxmic-toggle', bound globally and, when
tt-mirror is loaded, in `tt-mirror-input-mode-map' (whose catch-all
would otherwise send it to Zone)."
  (keymap-global-set "<voxmic-toggle>" #'voxmic-toggle)
  (with-eval-after-load 'tt-mirror-terminal
    (when (boundp 'tt-mirror-input-mode-map)
      (define-key tt-mirror-input-mode-map [voxmic-toggle] #'voxmic-toggle)))
  (with-eval-after-load 'extra-keys
    (setq voxmic--button (seq-find (lambda (b) (equal (cdr b) [voxmic-toggle]))
                                   extra-keys-buttons))
    (unless voxmic--button
      (setq voxmic--button (cons (cdr (assq 'idle voxmic-labels)) [voxmic-toggle]))
      (setq extra-keys-buttons (append extra-keys-buttons (list voxmic--button))))
    (force-mode-line-update t)))

(provide 'voxmic)
;;; voxmic.el ends here
