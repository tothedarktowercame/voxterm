;;; voxmic.el --- Voxterm's always-listening mode inside Android Emacs  -*- lexical-binding: t -*-

;; The Mic button in the extra-keys row turns always-listening on and off,
;; like the 🚀 button on the Voxterm page.  While it is on:
;;
;; - android/voxrec.c, run as a subprocess (`voxrec --vad DIR'), calibrates
;;   the noise floor for about a second (stay quiet), then writes each
;;   stretch of speech to a WAV file and names it on its output;
;; - each segment is sent, strictly in order, over one kept-open HTTPS
;;   connection (url.el, not curl), to Voxterm's POST /transcribe
;;   on Zone and appended to a pending buffer, which is mirrored into Zone's
;;   Emacs as ghost text (POST /preview);
;; - saying "rocket" sends everything before it (POST /route, as the page
;;   does) and starts a new buffer with anything after it.
;;
;; The rules for what is kept follow the page (index.html) and its dated
;; reasons: whisper's stock near-silence phrases are dropped, a one-word
;; segment that would open a paragraph is dropped, a buffer of at most 4
;; words left for 45 s is retracted, and a segment with too little speech
;; in it (5 frames, or 3 when text is waiting) is not sent at all.
;;
;; Turning the mic off sends the segment in progress for transcription; the
;; pending buffer stays.  `voxmic-send-pending' sends it without saying
;; rocket, `voxmic-retract' drops it.
;;
;; Android silences the microphone while Emacs is in the background, and
;; the screen turning off puts Emacs in the background.
;;
;; Button labels: Mic (off), [CAL] (calibrating), [LIVE] (listening),
;; [LIVE+] (listening, text buffered), Mic! / [LIVE!] after a failure.
;; Everything is logged in *voxmic*.

;;; Code:

(require 'json)
(require 'seq)
(require 'subr-x)
(require 'url)
(require 'url-http)
(require 'url-parse)
(require 'url-util)

(defgroup voxmic nil
  "Always-listening dictation in Android Emacs through Voxterm."
  :group 'convenience
  :prefix "voxmic-")

(defcustom voxmic-program (locate-user-emacs-file "bin/voxrec")
  "The recorder: android/voxrec.c built for this device."
  :type 'file)

(defcustom voxmic-url "https://zone.hyperreal.enterprises/voxterm/"
  "Base URL of the Voxterm server, with a trailing slash."
  :type 'string)

(defcustom voxmic-netrc-file (expand-file-name "~/.netrc")
  "Netrc file with the Voxterm basic-auth login, or nil for none."
  :type '(choice file (const nil)))

(defcustom voxmic-model "parakeet"
  "Voxterm transcription model.
Parakeet took 74-884 ms on phone segments where small.en took 2.7-4.4 s
(2026-12-20, eight of Joe's segments); the server falls back to whisper
small.en when Parakeet is unavailable."
  :type 'string)

(defcustom voxmic-transcribe-params "ac=512&greedy=0&backend=cli"
  "Further /transcribe query parameters, as the page sends them.
ac=512 clips whisper's encoder window to the segment (the page's
default, 2-2.5x faster than full context); greedy=0 is beam search."
  :type 'string)

(defcustom voxmic-sink "emacs"
  "Voxterm sink for sent text: \"emacs\", \"tmux\" or \"none\".
Ghost-text previews are shown only for \"emacs\"."
  :type 'string)

(defcustom voxmic-submit t
  "Non-nil means sent text is submitted (RET), as on the page."
  :type 'boolean)

(defcustom voxmic-sensitivity 3.5
  "Speech threshold as a multiple of the calibrated noise floor (page: 3.5).
Raise it if room noise opens segments; lower it if first syllables are lost."
  :type 'number)

(defcustom voxmic-wake-words
  '("joystick" "joy stick" "joysticks" "joy sticks" "joystick's"
    "lizard" "lizards" "lizard's" "lizzard" "lizzards"
    "blizzard" "blizzards" "blizzard's")
  "Words that open a spoken command (voxterm-commands.el on Zone).
Keep in step with `voxterm-commands-wake-words' there: lizard for
moving around and agents (Super), joystick for Mojira codes (Hyper).
A segment that starts with one, is at most `voxmic-command-max-words'
long, and arrives while the dictation buffer is empty is sent at once
instead of joining the buffer.  With text waiting, the segment is part of
that dictation (Joe, 2026-12-29: a wake word counts only at the start)."
  :type '(repeat string))

(defcustom voxmic-command-max-words 9
  "Longest segment, wake word included, sent as a command."
  :type 'integer)

(defcustom voxmic-labels
  '((off . "Mic") (calibrating . "CAL") (listening . "LIVE")
    (pending . "LIVE+") (failed . "Mic!") (failed-listening . "LIVE!"))
  "Extra-keys button label for each state.
Keep them no wider than the other keys (\"Shift\"); every label is
reserved in `extra-keys-reserved-labels' so a change does not reflow."
  :type '(alist :key-type symbol :value-type string))

;; From index.html, with the page's reasons there.
(defconst voxmic--min-speech-frames 5)
(defconst voxmic--min-speech-frames-pending 3)
(defconst voxmic--retract-max-words 4)
(defconst voxmic--retract-idle-seconds 45)

(defconst voxmic--trigger-words
  "rocket+s?\\|rock[[:space:]]?it\\|rock[[:space:]]?et\\|rocked\\|rockit"
  "\"rocket\" as whisper renders it, homophones included (page: TRIGGER).")

(defconst voxmic--junk-re
  (concat "\\`\\(?:thank you\\.?\\|thank\\(?:s\\| you\\) for watching[.!?]?"
          "\\|you\\(?:[[:space:].,!?]+you\\)*[.!?]?\\|bye\\.?\\|\\.\\|,\\)\\'")
  "Whisper's stock near-silence phrases (page: JUNK).")

(defconst voxmic--keep-caps
  '("I" "I'm" "I'll" "I've" "I'd" "Claude" "Codex" "Opus" "Sonnet" "Haiku"
    "Fable" "Zai" "GLM" "Kimi" "Emacs" "Lean" "Joe" "Rob" "Clojure" "Elisp"
    "English" "Chinese")
  "Words a chunk join does not lower-case (page: KEEP_CAPS).")

(defvar voxmic-stop-grace 3
  "Seconds a recorder gets to finish after the toggle before it is killed.")
(defvar voxmic--process nil "The running recorder, if any.")
(defvar voxmic--button nil "The (LABEL . KEYS) cell in `extra-keys-buttons'.")
(defvar voxmic--state 'off "One of off, calibrating, listening.")
(defvar voxmic--failed nil "Non-nil after a failure, until the next toggle.")
(defvar voxmic--pending "" "Text buffered since the last send.")
(defvar voxmic--pending-at 0 "When `voxmic--pending' last changed.")
(defvar voxmic--queue nil "Segments (FILE . SPEECH-FRAMES) waiting, oldest first.")
(defvar voxmic--busy nil "Non-nil while a segment is being transcribed.")
(defvar voxmic--gap nil "Non-nil if a segment in the pending buffer failed to transcribe.")
(defvar voxmic--retract-timer nil)

;;;; Log, errors, label

(defun voxmic--log (fmt &rest args)
  "Log FMT with ARGS to the *voxmic* buffer and return the string."
  (let ((s (apply #'format fmt args)))
    (with-current-buffer (get-buffer-create "*voxmic*")
      (goto-char (point-max))
      (insert (format-time-string "%H:%M:%S ") s "\n"))
    s))

(defun voxmic--update-label ()
  "Show the current state on the extra-keys button."
  (when voxmic--button
    (let ((state (cond ((and voxmic--failed (eq voxmic--state 'off)) 'failed)
                       (voxmic--failed 'failed-listening)
                       ((eq voxmic--state 'listening)
                        (if (string-empty-p voxmic--pending) 'listening 'pending))
                       (t voxmic--state))))
      (setcar voxmic--button (or (cdr (assq state voxmic-labels)) "Mic"))
      (force-mode-line-update t))))

(defun voxmic--error (fmt &rest args)
  "Report an error loudly: label, echo area and the *voxmic* log."
  (let ((s (apply #'voxmic--log (concat "ERROR " fmt) args)))
    (setq voxmic--failed t)
    (voxmic--update-label)
    (message "voxmic: %s" s)
    (ding)))

(defun voxmic--say (fmt &rest args)
  "Log FMT with ARGS and echo it."
  (message "voxmic: %s" (apply #'voxmic--log fmt args)))

;;;; Text rules (ports of the page's)

(defun voxmic--find-trigger (text)
  "Return (START . END) of the last trigger word in TEXT, or nil."
  (let ((case-fold-search t) (re (concat "\\b\\(?:" voxmic--trigger-words "\\)\\b"))
        (pos 0) last)
    (while (string-match re text pos)
      (setq last (cons (match-beginning 0) (match-end 0))
            pos (match-end 0)))
    last))

(defun voxmic--strip-trailing-triggers (text)
  "Remove repeated trigger words from the end of TEXT."
  (let ((case-fold-search t))
    (replace-regexp-in-string
     (concat "\\(?:[[:space:].,!?;:]*\\b\\(?:" voxmic--trigger-words
             "\\)\\b[[:space:].,!?;:]*\\)+\\'")
     "" text t t)))

(defun voxmic--join (prev next)
  "Join chunk NEXT onto PREV as the page's joinChunk does.
Whisper ends each chunk with a stop and capitalises the next; one stop
is removed and the next word lowered unless it is a name."
  (setq prev (string-trim-right prev) next (string-trim-left next))
  (if (or (string-empty-p prev) (string-empty-p next))
      (if (string-empty-p prev) next prev)
    (when (string-match-p "\\(?:\\`\\|[^.]\\)\\.\\'" prev)
      (setq prev (substring prev 0 -1))
      (let ((case-fold-search nil))
        (when (and (string-match "\\`[A-Za-z']+" next)
                   (let ((w (match-string 0 next)))
                     (and (not (member w voxmic--keep-caps))
                          (string-match-p "\\`[A-Z][^A-Z]*\\'" w))))
          (setq next (concat (downcase (substring next 0 1)) (substring next 1))))))
    (concat prev " " next)))

(defun voxmic--words (text)
  (length (split-string text nil t)))

;;;; Server calls

(defvar url-http-end-of-headers)
(defvar url-http-response-status)

(defun voxmic--netrc-login (file host)
  "Return (LOGIN . PASSWORD) for HOST from netrc FILE, or nil."
  (with-temp-buffer
    (insert-file-contents file)
    (let ((tokens (split-string (buffer-string) nil t)) machine login password found)
      (while tokens
        (let ((key (pop tokens)) (val (pop tokens)))
          (pcase key
            ("machine" (when (and (equal machine host) login) (setq found (cons login password)))
                       (setq machine val login nil password nil))
            ("login" (setq login val))
            ("password" (setq password val)))))
      (or found (and (equal machine host) login (cons login password))))))

(defun voxmic--auth-header ()
  "The basic-auth header for `voxmic-url' from `voxmic-netrc-file', or nil."
  (when (and voxmic-netrc-file (file-exists-p voxmic-netrc-file))
    (let ((login (voxmic--netrc-login voxmic-netrc-file
                                      (url-host (url-generic-parse-url voxmic-url)))))
      (when login
        (cons "Authorization"
              (concat "Basic "
                      (base64-encode-string
                       (encode-coding-string (concat (car login) ":" (cdr login)) 'utf-8)
                       t)))))))

(defvar-local voxmic--request nil
  "Non-nil in the url.el buffer of a voxmic request.")

(defun voxmic--no-auth-retry (orig proxy)
  "Around `url-http-handle-authentication': hand a 401 back to voxmic.
url.el would otherwise prompt for a login from inside a process filter,
or resend stored credentials; voxmic reports the 401 instead."
  (if voxmic--request t (funcall orig proxy)))

(advice-add 'url-http-handle-authentication :around #'voxmic--no-auth-retry)

(defun voxmic--http (name path content-type body callback &optional on-fail)
  "POST BODY (a unibyte string) of CONTENT-TYPE to PATH under `voxmic-url'.
Runs inside Emacs with url.el, which keeps the TLS connection open between
requests.  Each curl process cost about 0.9 s on phone2 (2026-12-20):
0.18 s to start a process under the exec loader, then a new TCP and TLS
handshake every time.  CALLBACK gets the parsed JSON reply on HTTP
success.  On failure ON-FAIL, if non-nil, gets a message string;
otherwise the failure is reported under NAME."
  (let* ((fail (lambda (msg)
                 (if on-fail (funcall on-fail msg)
                   (voxmic--error "%s: %s" name msg))))
         (done nil)
         (url-request-method "POST")
         (url-request-extra-headers
          (delq nil (list (cons "Content-Type" content-type) (voxmic--auth-header))))
         (url-request-data body)
         (url-show-status nil)
         buffer timer)
    (setq timer
          (run-at-time 60 nil
                       (lambda ()
                         (unless done
                           (setq done t)
                           (when (buffer-live-p buffer)
                             (let ((p (get-buffer-process buffer)))
                               (when p (delete-process p))))
                           (funcall fail "no reply in 60 s")))))
    (condition-case err
        (progn
          (setq buffer
              (url-retrieve
               (concat voxmic-url path)
               (lambda (status)
                 (unless done
                   (setq done t)
                   (cancel-timer timer)
                   (let ((code (bound-and-true-p url-http-response-status))
                         (text (if (bound-and-true-p url-http-end-of-headers)
                                   (decode-coding-string
                                    (buffer-substring-no-properties
                                     url-http-end-of-headers (point-max))
                                    'utf-8)
                                 "")))
                     (kill-buffer (current-buffer))
                     (cond
                      ((plist-get status :error)
                       (funcall fail (format "%s%s" (plist-get status :error)
                                             (if (string-empty-p (string-trim text)) ""
                                               (concat ": " (string-trim text))))))
                      ((not (eql code 200))
                       (funcall fail (format "HTTP %s: %s" code (string-trim text))))
                      (t
                       (let ((reply (condition-case e (json-parse-string text)
                                      (error (funcall fail (format "bad reply %S: %s"
                                                                   (cadr e) (string-trim text)))
                                             nil))))
                         (when reply (funcall callback reply))))))))
               nil t t))
          (when (buffer-live-p buffer)
            (with-current-buffer buffer (setq voxmic--request t))))
      (error (setq done t)
             (cancel-timer timer)
             (funcall fail (error-message-string err))))))

(defun voxmic--json-body (alist)
  "ALIST as a UTF-8 JSON request body."
  (encode-coding-string (json-encode alist) 'utf-8))

(defun voxmic--login-missing-p ()
  (and voxmic-netrc-file (not (file-exists-p voxmic-netrc-file))
       (string-prefix-p "https:" voxmic-url)))

(defun voxmic--preview (text)
  "Mirror TEXT into Zone's Emacs as ghost text (page: preview)."
  (when (equal voxmic-sink "emacs")
    (voxmic--http "preview" "preview" "application/json"
                  (voxmic--json-body `((text . ,text) (sink . "emacs")))
                  #'ignore
                  (lambda (msg) (voxmic--log "preview failed: %s" msg)))))

(defun voxmic--route (text)
  "Send TEXT through Voxterm's /route.  On failure put it back in front."
  (voxmic--http
   "route" "route" "application/json"
   (voxmic--json-body `((text . ,text) (sink . ,voxmic-sink)
                        (submit . ,(if voxmic-submit t :json-false))))
   (lambda (reply)
     (if (eq (gethash "ok" reply) t)
         (voxmic--say "sent %d words → %s" (voxmic--words text)
                      (or (gethash "detail" reply) voxmic-sink))
       (voxmic--route-failed text (format "%s" (gethash "detail" reply)))))
   (lambda (msg) (voxmic--route-failed text msg))))

(defun voxmic--route-failed (text msg)
  "TEXT was not delivered: report MSG and restore TEXT to the buffer."
  (voxmic--set-pending (voxmic--join text voxmic--pending))
  (voxmic--error "send failed, text kept in the buffer: %s" msg))

;;;; Pending buffer

(defun voxmic--set-pending (text &optional no-preview)
  "Make TEXT the pending buffer; mirror it unless NO-PREVIEW."
  (setq voxmic--pending text voxmic--pending-at (float-time))
  (unless no-preview (voxmic--preview text))
  (voxmic--update-label))

(defun voxmic-send-pending ()
  "Send the pending buffer now, as saying rocket would."
  (interactive)
  (if (string-empty-p voxmic--pending)
      (voxmic--say "nothing buffered")
    (let ((text voxmic--pending))
      (setq voxmic--gap nil)
      (voxmic--set-pending "" t)
      (voxmic--route text))))

(defun voxmic-retract ()
  "Drop the pending buffer without sending it."
  (interactive)
  (voxmic--log "retracted: %s" voxmic--pending)
  (setq voxmic--gap nil)
  (voxmic--set-pending ""))

(defun voxmic--retract-idle ()
  "Retract a short buffer left idle (page: PENDING_IDLE_MS)."
  (when (and (not (string-empty-p voxmic--pending))
             (<= (voxmic--words voxmic--pending) voxmic--retract-max-words)
             (> (- (float-time) voxmic--pending-at) voxmic--retract-idle-seconds))
    (voxmic--log "retracted a short idle buffer: %s" voxmic--pending)
    (voxmic--set-pending "")))

(defconst voxmic--bare-rock-re "\\`\\(?:rock[[:space:].,!?]*\\)+\\'"
  "A segment that is only \"Rock.\" (once or more).
Parakeet renders a clipped \"rocket\" this way: on 2026-12-20 two of
Joe's three rockets came back as \"Rock.\" and went into the buffer.")

(defun voxmic--command-p (text)
  "Non-nil if segment TEXT starts with a wake word and is short."
  (let ((norm (downcase (replace-regexp-in-string "[^[:alnum:]' -]" " " text))))
    (and (<= (voxmic--words norm) voxmic-command-max-words)
         (seq-some (lambda (w) (string-prefix-p (concat w " ") (concat (string-trim norm) " ")))
                   voxmic-wake-words))))

(defun voxmic--command (text)
  "Send command TEXT now, unsubmitted; Zone's voxterm-commands.el runs it.
If Zone does not recognise a command there, the words land as text
in the input line, not sent."
  (voxmic--log "command: %s" text)
  ;; A spoken command interrupts a reply being read aloud (voxsay.el).
  (when (fboundp 'voxsay-stop) (voxsay-stop))
  (voxmic--http
   "command" "route" "application/json"
   (voxmic--json-body `((text . ,text) (sink . ,voxmic-sink) (submit . :json-false)))
   (lambda (reply)
     (if (eq (gethash "ok" reply) t)
         (voxmic--say "%s" (or (gethash "detail" reply) "command sent"))
       (voxmic--error "command: %s" (gethash "detail" reply))))))

(defun voxmic--heard (text)
  "Apply the page's rules to segment TEXT: run it as a command, buffer
it, drop it, or send."
  (setq text (string-trim (or text "")))
  (if (and (equal voxmic-sink "emacs") (string-empty-p voxmic--pending)
           (voxmic--command-p text))
      (voxmic--command text)
    (voxmic--heard-dictation text)))

(defun voxmic--heard-dictation (text)
  "Apply the page's rules to dictation segment TEXT."
  (let ((trigger (or (voxmic--find-trigger text)
                     ;; Not in the page's list: bare "rock" is a real word, so
                     ;; it counts only as a whole segment with text waiting.
                     (and (not (string-empty-p voxmic--pending))
                          (let ((case-fold-search t))
                            (string-match-p voxmic--bare-rock-re text))
                          (cons 0 (length text))))))
    (cond
     ((or (string-empty-p text)
          (let ((case-fold-search t)) (string-match-p voxmic--junk-re text)))
      (voxmic--log "dropped: %S" text))
     ((and (not trigger) (string-empty-p voxmic--pending) (= (voxmic--words text) 1))
      (voxmic--log "dropped one-word opener: %S" text))
     ((not trigger)
      (voxmic--log "heard: %s" text)
      (voxmic--set-pending (voxmic--join voxmic--pending text)))
     (t
      (let* ((before (string-trim (voxmic--strip-trailing-triggers
                                   (substring text 0 (car trigger)))))
             (after (string-trim (substring text (cdr trigger))))
             (after (if (string-match-p "[[:alnum:]]" after) after ""))
             (payload (voxmic--join voxmic--pending before)))
        (voxmic--log "heard: %s  [ROCKET]" text)
        (cond
         ((string-empty-p payload)
          (voxmic--set-pending after)
          (voxmic--say "rocket with an empty buffer: nothing sent"))
         (voxmic--gap
          (setq voxmic--gap nil)
          (voxmic--set-pending (voxmic--join payload after))
          (voxmic--error "a segment failed to transcribe, so this was not sent; say rocket again to send what is buffered"))
         ((and (equal voxmic-sink "emacs") (voxmic--command-p after))
          ;; A command right after the send word opens a new utterance.
          ;; After a clear from Emacs, Zone puts the send word in front of
          ;; the next segment, so without this the command sat in the
          ;; buffer unsent (Joe, 2026-12-30: "Joystick F1" did nothing).
          (voxmic--set-pending "" t)
          (voxmic--route payload)
          (voxmic--command after))
         (t
          (voxmic--set-pending after (string-empty-p after))
          (voxmic--route payload))))))))

;;;; Segments

(defun voxmic--segment (file speech)
  "Queue segment FILE with SPEECH frames above threshold, or drop it."
  (let ((need (if (or (not (string-empty-p voxmic--pending)) voxmic--queue voxmic--busy)
                  voxmic--min-speech-frames-pending
                voxmic--min-speech-frames)))
    (if (< speech need)
        (progn (voxmic--log "noise burst (%d frames, need %d), not sent" speech need)
               (ignore-errors (delete-file file)))
      (setq voxmic--queue (append voxmic--queue (list (cons file speech))))
      (voxmic--drain))))

(defun voxmic--drain (&optional attempt)
  "Transcribe the oldest queued segment; ATTEMPT counts retries."
  (when (and voxmic--queue (or attempt (not voxmic--busy)))
    (setq voxmic--busy t)
    (let ((file (car (car voxmic--queue)))
          (attempt (or attempt 1)))
      (voxmic--http
       "transcribe"
       (format "transcribe?model=%s&%s"
               (url-hexify-string voxmic-model) voxmic-transcribe-params)
       "audio/wav"
       (with-temp-buffer
         (set-buffer-multibyte nil)
         (insert-file-contents-literally file)
         (buffer-string))
       (lambda (reply)
         (pop voxmic--queue)
         (ignore-errors (delete-file file))
         (if (gethash "error" reply)
             (progn (setq voxmic--gap t)
                    (voxmic--error "transcribe: %s" (gethash "error" reply)))
           (voxmic--heard (gethash "text" reply)))
         (setq voxmic--busy nil)
         (voxmic--drain))
       (lambda (msg)
         (if (< attempt 3)
             (progn (voxmic--log "transcribe attempt %d failed, retrying: %s" attempt msg)
                    (run-at-time (* 0.5 (expt 2 (1- attempt))) nil
                                 #'voxmic--drain (1+ attempt)))
           (pop voxmic--queue)
           (setq voxmic--gap t voxmic--busy nil)
           (voxmic--error "transcribe failed 3 times, kept %s: %s" file msg)
           (voxmic--drain)))))))

;;;; The recorder

(defun voxmic--filter (proc output)
  "Handle recorder PROC's OUTPUT lines."
  (let ((buf (concat (or (process-get proc 'partial) "") output)))
    (while (string-match "\n" buf)
      (let ((line (substring buf 0 (match-beginning 0))))
        (setq buf (substring buf (match-end 0)))
        (cond
         ((string-match "\\`CAL \\(.*\\)" line)
          (setq voxmic--state 'listening)
          (voxmic--update-label)
          (voxmic--say "listening (%s); say rocket to send" (match-string 1 line)))
         ((string-match "\\`SEG \\(.+\\) seconds=\\([0-9.]+\\) speech=\\([0-9]+\\)" line)
          ;; Only the current recorder is heard.  A recorder that outlived
          ;; its toggle (2026-12-27: the label read Mic while room speech
          ;; was still transcribed) has its audio deleted, unsent.
          (if (eq proc voxmic--process)
              (voxmic--segment (match-string 1 line) (string-to-number (match-string 3 line)))
            (ignore-errors (delete-file (match-string 1 line)))
            (voxmic--log "segment from a stopped recorder, not sent")))
         ((string-prefix-p "DROP" line) (voxmic--log "%s" line))
         ((string= line "END"))
         (t (voxmic--log "recorder: %s" line)))))
    (process-put proc 'partial buf)))

(defun voxmic--sentinel (proc _event)
  "Report the end of recorder PROC."
  (unless (process-live-p proc)
    (let ((status (process-exit-status proc))
          (err (let ((b (process-get proc 'stderr)))
                 (if (buffer-live-p b) (with-current-buffer b (buffer-string)) ""))))
      (if (and voxmic--process (not (eq proc voxmic--process))
               (process-live-p voxmic--process))
          ;; An earlier recorder ended; the current one is still listening.
          (voxmic--log "an earlier recorder ended")
      (setq voxmic--process nil voxmic--state 'off)
      (when (timerp voxmic--retract-timer) (cancel-timer voxmic--retract-timer))
      (if (and (/= status 0) (not (process-get proc 'killed)))
          (voxmic--error "recorder exit %s: %s" status (string-trim err))
        (voxmic--log "stopped%s" (if (string-empty-p voxmic--pending) ""
                                   "; the buffer is kept (M-x voxmic-send-pending)")))
      (voxmic--update-label)))))

(defun voxmic--recorders ()
  "Every live recorder process, whether or not `voxmic--process' names it."
  (seq-filter (lambda (p) (and (process-live-p p)
                               (string-match-p "\\`voxmic-rec\\(<[0-9]+>\\)?\\'" (process-name p))))
              (process-list)))

(defun voxmic--kill (proc)
  "Kill recorder PROC; its exit is then a stop, not a failure."
  (process-put proc 'killed t)
  (delete-process proc))

(defun voxmic-listening-p ()
  "Return non-nil while any recorder is running."
  (and (voxmic--recorders) t))

;;;###autoload
(defun voxmic-toggle ()
  "Turn always-listening on or off."
  (interactive)
  (if (voxmic-listening-p) (voxmic-stop) (voxmic-start)))

(defun voxmic-start ()
  "Start always-listening."
  (interactive)
  (unless (file-executable-p voxmic-program)
    (user-error "voxmic: recorder not found: %s" voxmic-program))
  (setq voxmic--failed nil)
  ;; One recorder at a time: a second one fed the same buffer and survived
  ;; the toggle that stopped the first.
  (mapc #'voxmic--kill (voxmic--recorders))
  (when (voxmic--login-missing-p)
    (voxmic--error "no login file %s (a line: machine %s login USER password PASS)"
                   voxmic-netrc-file (url-host (url-generic-parse-url voxmic-url))))
  (let ((dir (make-temp-file "voxmic-" t))
        (stderr (generate-new-buffer " *voxmic-stderr*")))
    (setq voxmic--process
          (make-process
           :name "voxmic-rec" :noquery t :connection-type 'pipe
           :command (list voxmic-program "--vad" dir
                          "--sens" (number-to-string voxmic-sensitivity))
           :stderr stderr
           :filter #'voxmic--filter
           :sentinel #'voxmic--sentinel))
    (process-put voxmic--process 'stderr stderr)
    (setq voxmic--state 'calibrating)
    (setq voxmic--retract-timer (run-at-time 1 1 #'voxmic--retract-idle))
    (voxmic--update-label)
    (voxmic--say "calibrating: stay quiet for a second")))

(defun voxmic-stop ()
  "Stop listening.  Speech in progress is still transcribed."
  (interactive)
  (dolist (p (voxmic--recorders))
    (ignore-errors (process-send-eof p))
    ;; A recorder that ignores end-of-input is killed, so off means off.
    (run-at-time voxmic-stop-grace nil
                 (lambda () (when (process-live-p p) (voxmic--kill p))))))

;;;; Extra keys button

(defvar extra-keys-buttons)
(defvar tt-mirror-input-mode-map)
(defvar tt-mirror-native-input-mode-map)
(defvar tt-mirror-native-local-prefix-map)

(defun voxmic-extra-keys-setup ()
  "Add the Mic toggle to the extra-keys row.
The button sends the event `voxmic-toggle', bound globally and, when
tt-mirror is loaded, in `tt-mirror-input-mode-map' (whose catch-all
would otherwise send it to Zone)."
  (keymap-global-set "<voxmic-toggle>" #'voxmic-toggle)
  (defvar extra-keys-reserved-labels)
  (setq extra-keys-reserved-labels
        (seq-union (bound-and-true-p extra-keys-reserved-labels)
                   (mapcar #'cdr voxmic-labels)))
  (with-eval-after-load 'tt-mirror-terminal
    (when (boundp 'tt-mirror-input-mode-map)
      (define-key tt-mirror-input-mode-map [voxmic-toggle] #'voxmic-toggle))
    ;; The native frame's map also sends every unbound event to Zone with a
    ;; [t] default, which took the Mic tap on phone2 (2026-12-24).
    (when (boundp 'tt-mirror-native-input-mode-map)
      (define-key tt-mirror-native-input-mode-map [voxmic-toggle]
                  #'voxmic-toggle))
    ;; A key for the same toggle: on the external screen a mouse click on the
    ;; Mic cell never reached Emacs (phone2, 2027-01-01).
    (when (boundp 'tt-mirror-native-local-prefix-map)
      (define-key tt-mirror-native-local-prefix-map (kbd "m") #'voxmic-toggle)))
  (with-eval-after-load 'extra-keys
    (setq voxmic--button (seq-find (lambda (b) (equal (cdr b) [voxmic-toggle]))
                                   extra-keys-buttons))
    (unless voxmic--button
      (setq voxmic--button (cons (cdr (assq 'off voxmic-labels)) [voxmic-toggle]))
      (setq extra-keys-buttons (append extra-keys-buttons (list voxmic--button))))
    (voxmic--update-label)))

(provide 'voxmic)
;;; voxmic.el ends here
