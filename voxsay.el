;;; voxsay.el --- speak agent replies on the phone, with the phone's own voice  -*- lexical-binding: t -*-

;; Joe, 2026-12-29: replies should be heard on the phone without sending
;; audio to it ("we'd have to generate the audio speech locally on my
;; device"), and the way voxterm already does it for the web page "is
;; perfectly adequate".
;;
;; So this file is the web page's `drainSay' for Android Emacs.  Zone's Emacs
;; already queues the gist of each reply as text (voxterm.el, POST /say); the
;; page takes it with GET say/next and asks the server for audio.  Here the
;; phone takes the same text from the same queue and renders it itself:
;;
;;     espeak-ng -f TEXT-FILE -w WAV    then    voxplay WAV
;;
;; voxplay is android/voxplay.c (AAudio output), built like voxrec.  Only
;; text crosses the network, over the connection voxmic.el already uses for
;; dictation.  One reply is spoken at a time; nothing is fetched while one is
;; being spoken, as on the page.
;;
;;   M-x voxsay-mode    turn speaking on or off (off stops the current reply)
;;   M-x voxsay-stop    stop the reply being spoken
;;
;; The queue gives each reply to one listener: while this is on and polling,
;; an open voxterm page does not also speak (server.py, `take_say').

;;; Code:

(require 'url)
(require 'json)
(require 'subr-x)

(defgroup voxsay nil
  "Speak agent replies on the phone."
  :group 'convenience
  :prefix "voxsay-")

(defcustom voxsay-player (locate-user-emacs-file "bin/voxplay")
  "The voxplay program (android/voxplay.c)."
  :type 'file)

(defcustom voxsay-espeak "espeak-ng"
  "The espeak-ng program."
  :type 'string)

(defcustom voxsay-espeak-args '("-s" "220")
  "Extra arguments for espeak-ng, for example the speed or a voice.
-s is words a minute; espeak-ng's own default is 175.  Joe, 2026-12-29,
after hearing it at 165: \"we might as well make you sound like a
fast-talking Dalek\"."
  :type '(repeat string))

(defcustom voxsay-poll-seconds 1.5
  "How often to ask Zone for the next reply to speak.  The page uses 1.2."
  :type 'number)

(defcustom voxsay-failed-poll-seconds 15
  "How long to wait before asking again after a request failed."
  :type 'number)

(defvar voxmic-url)
(declare-function voxmic--auth-header "voxmic")

(defvar voxsay--page (format "emacs-%06x" (random #xffffff))
  "This listener's name in the server's say queue.")
(defvar voxsay--timer nil)
(defvar voxsay--asking nil "Non-nil while a say/next request is out.")
(defvar voxsay--process nil "The espeak-ng or voxplay process, while speaking.")
(defvar voxsay--not-before 0 "No request before this `float-time'.")
(defvar voxsay-last-text nil "The last text spoken, for looking at.")

(defun voxsay--log (fmt &rest args)
  (with-current-buffer (get-buffer-create "*voxsay*")
    (goto-char (point-max))
    (insert (format-time-string "%T ") (apply #'format fmt args) "\n")))

(defun voxsay--speaking-p ()
  (and voxsay--process (process-live-p voxsay--process)))

(defun voxsay--file (name)
  (expand-file-name name temporary-file-directory))

(defun voxsay-speak (text)
  "Speak TEXT now with espeak-ng and voxplay, replacing anything being spoken."
  (voxsay-stop)
  (let ((text-file (voxsay--file "voxsay.txt"))
        (wav (voxsay--file "voxsay.wav")))
    (setq voxsay-last-text text)
    (let ((coding-system-for-write 'utf-8))
      (write-region text nil text-file nil 'silent))
    (setq voxsay--process
          (make-process
           :name "voxsay-espeak" :buffer nil :noquery t :connection-type 'pipe
           :command (append (list voxsay-espeak) voxsay-espeak-args
                            (list "-f" text-file "-w" wav))
           :sentinel
           (lambda (proc _event)
             (when (and (eq proc voxsay--process)
                        (memq (process-status proc) '(exit signal)))
               (if (not (eq 0 (process-exit-status proc)))
                   (progn (setq voxsay--process nil)
                          (voxsay--log "espeak-ng failed (%s)" (process-exit-status proc)))
                 (voxsay--play wav))))))))

(defun voxsay--play (wav)
  "Play WAV with voxplay.  Its standard input stays open: closing it stops it."
  (setq voxsay--process
        (make-process
         :name "voxsay-play" :buffer nil :noquery t :connection-type 'pipe
         :command (list (expand-file-name voxsay-player) wav)
         :sentinel
         (lambda (proc _event)
           (when (memq (process-status proc) '(exit signal))
             (unless (eq 0 (process-exit-status proc))
               (voxsay--log "voxplay failed (%s)" (process-exit-status proc)))
             (when (eq proc voxsay--process)
               (setq voxsay--process nil)))))))

(defun voxsay-stop ()
  "Stop the reply being spoken, if any."
  (interactive)
  (when (voxsay--speaking-p)
    (let ((proc voxsay--process))
      (setq voxsay--process nil)
      ;; voxplay stops cleanly when its standard input closes; espeak-ng is
      ;; simply ended.
      (ignore-errors (process-send-eof proc))
      (run-at-time 0.5 nil (lambda () (when (process-live-p proc)
                                        (delete-process proc)))))))

(defvar voxmic--state)

(defun voxsay--mic-off-p ()
  "Non-nil when voxmic is loaded and its microphone is off."
  (and (boundp 'voxmic--state) (eq voxmic--state 'off)))

(defun voxsay--handle (reply)
  "Speak the text in REPLY, the parsed JSON of say/next, if it has any.
With the microphone off nothing is spoken (Joe 2026-12-29: mic off
turns speech off); the text is taken and dropped, so it does not
play later when the microphone comes back on."
  (let ((text (and (hash-table-p reply) (gethash "text" reply))))
    (when (and (stringp text) (not (string-empty-p (string-trim text))))
      (if (voxsay--mic-off-p)
          (voxsay--log "not spoken, the microphone is off: %s" text)
        (voxsay--log "say (%s): %s" (or (gethash "kind" reply) "paragraph") text)
        (voxsay-speak text)))))

(defun voxsay--mic-stopped (&rest _)
  "Stop speaking when the microphone is turned off."
  (voxsay-stop))

(with-eval-after-load 'voxmic
  (advice-add 'voxmic-stop :after #'voxsay--mic-stopped))

(defun voxsay--ask ()
  "Ask Zone for the next reply, unless one is being spoken or asked for."
  (when (and (boundp 'voxmic-url) (not voxsay--asking) (not (voxsay--speaking-p))
             (>= (float-time) voxsay--not-before))
    (setq voxsay--asking t)
    (let ((url-request-method "GET")
          (url-request-extra-headers
           (delq nil (list (and (fboundp 'voxmic--auth-header) (voxmic--auth-header)))))
          (url-show-status nil))
      (condition-case err
          (url-retrieve
           (format "%ssay/next?page=%s&hidden=0" voxmic-url voxsay--page)
           (lambda (status)
             (setq voxsay--asking nil)
             (let ((code (bound-and-true-p url-http-response-status))
                   (body (and (bound-and-true-p url-http-end-of-headers)
                              (decode-coding-string
                               (buffer-substring-no-properties
                                url-http-end-of-headers (point-max))
                               'utf-8))))
               (kill-buffer (current-buffer))
               (if (or (plist-get status :error) (not (eql code 200)) (not body))
                   (voxsay--failed (or (plist-get status :error) code))
                 (condition-case nil
                     (voxsay--handle (json-parse-string body :null-object nil))
                   (error (voxsay--failed "bad reply"))))))
           nil t t)
        (error (setq voxsay--asking nil)
               (voxsay--failed (error-message-string err)))))))

(defun voxsay--failed (why)
  "Stay quiet for a while after a failed request: WHY goes to the log."
  (setq voxsay--not-before (+ (float-time) voxsay-failed-poll-seconds))
  (voxsay--log "say/next failed: %s" why))

;;;###autoload
(define-minor-mode voxsay-mode
  "Speak the gist of each agent reply on this device."
  :global t :lighter " Say"
  (when voxsay--timer (cancel-timer voxsay--timer) (setq voxsay--timer nil))
  (setq voxsay--asking nil voxsay--not-before 0)
  (if voxsay-mode
      (setq voxsay--timer (run-at-time 1 voxsay-poll-seconds #'voxsay--ask))
    (voxsay-stop)))

(provide 'voxsay)
;;; voxsay.el ends here
