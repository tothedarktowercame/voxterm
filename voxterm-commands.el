;;; voxterm-commands.el --- spoken "Emacs ..." commands for voxterm  -*- lexical-binding: t -*-

;; Dictation that starts with the wake word ("Emacs ...") is a command for
;; this Emacs instead of text to insert.  It runs where dictation would
;; otherwise land, through `voxterm-insert', so every voxterm client (the
;; browser page and the phone's voxmic.el) gets the same commands.
;;
;;   Emacs Claude 69        move the cursor to *claude-repl:claude-69*
;;                          (also codex, kimi, openai, zai; `voxterm-focus')
;;   Emacs pin Codex 23     pin dictation there (`voxterm-pin'); Emacs unpin
;;   Emacs frame 30         show frame F30 on this terminal (switches the
;;                          tmux client from this frame's session to F30's)
;;   Emacs other window / split right / split below / one window /
;;         close window / other frame
;;   Emacs page up / page down / top / bottom
;;   Emacs run <words>      M-x with the words as initial input, for anything
;;                          not covered above ("Emacs run magit status")
;;
;; Numbers may be digits or words ("sixty nine").  Text that starts with the
;; wake word but matches no command is inserted as ordinary dictation, so a
;; sentence like "Emacs is slow today" is never swallowed.  Every attempt is
;; logged in *voxterm-commands*.
;;
;; The idea comes from emacslisten.org (phony.el), whose grammar runs on the
;; Talon recognizer; here the recognizer is free-form (Parakeet/whisper), so
;; the matcher accepts the misheard forms we have seen.

;;; Code:

(require 'seq)
(require 'subr-x)

(defgroup voxterm-commands nil
  "Spoken commands for voxterm."
  :group 'convenience
  :prefix "voxterm-commands-")

(defcustom voxterm-commands-wake-words
  '("emacs" "e max" "emax" "imacs" "e-max" "e macs" "e-macs" "emacs's")
  "Words that open a command, as the recognizers render \"Emacs\"."
  :type '(repeat string))

(defcustom voxterm-commands-agent-kinds '("claude" "codex" "kimi" "openai" "zai")
  "Agent kinds whose REPL buffers are named *KIND-repl:KIND-N*."
  :type '(repeat string))

(defcustom voxterm-commands-max-words 8
  "Text after the wake word longer than this is never treated as a command."
  :type 'integer)

(defconst voxterm-commands--number-words
  '(("zero" . 0) ("one" . 1) ("two" . 2)
    ("three" . 3) ("four" . 4) ("five" . 5) ("six" . 6)
    ("seven" . 7) ("eight" . 8) ("nine" . 9) ("ten" . 10) ("eleven" . 11)
    ("twelve" . 12) ("thirteen" . 13) ("fourteen" . 14) ("fifteen" . 15)
    ("sixteen" . 16) ("seventeen" . 17) ("eighteen" . 18) ("nineteen" . 19)
    ("twenty" . 20) ("thirty" . 30) ("forty" . 40) ("fifty" . 50)
    ("sixty" . 60) ("seventy" . 70) ("eighty" . 80) ("ninety" . 90))
  "Spoken numbers up to 99.")

(defun voxterm-commands--numbers (words)
  "Replace number words in WORDS (a list) with digit strings."
  (let (out)
    (while words
      (let* ((w (pop words))
             (n (cdr (assoc w voxterm-commands--number-words))))
        (cond
         ((and n (>= n 20) (zerop (% n 10)) words
               (let ((m (cdr (assoc (car words) voxterm-commands--number-words))))
                 (and m (< 0 m 10))))
          (push (number-to-string (+ n (cdr (assoc (pop words) voxterm-commands--number-words))))
                out))
         (n (push (number-to-string n) out))
         (t (push w out)))))
    (nreverse out)))

(defun voxterm-commands--normalize (text)
  "Lower-case TEXT, drop punctuation, split numbers like \"F37\" or \"69.\"."
  (let* ((s (downcase text))
         (s (replace-regexp-in-string "[^[:alnum:]' -]" " " s))
         (s (replace-regexp-in-string "\\([a-z]\\)\\([0-9]\\)" "\\1 \\2" s)))
    (string-join (voxterm-commands--numbers (split-string s "[ -]+" t)) " ")))

(defun voxterm-commands--strip-wake (norm)
  "Return NORM without its leading wake word, or nil if it has none."
  (seq-some (lambda (w)
              (let ((w (voxterm-commands--normalize w)))
                (and (string-prefix-p (concat w " ") (concat norm " "))
                     (string-trim (substring norm (length w))))))
            voxterm-commands-wake-words))

(defvar voxterm-commands--table
  `(("\\`\\(?:talk to \\|go to \\|focus \\)?\\(KIND\\) \\([0-9]+\\)\\'"
     . voxterm-commands--focus)
    ("\\`pin \\(KIND\\) \\([0-9]+\\)\\'" . voxterm-commands--pin)
    ("\\`unpin\\'" . voxterm-commands--unpin)
    ("\\`frame \\(?:f \\)?\\([0-9]+\\)\\'" . voxterm-commands--frame)
    ("\\`\\(?:other\\|are the\\|of the\\|another\\|order\\) window\\'" . other-window)
    ("\\`\\(?:other\\|next\\|are the\\) frame\\'" . other-frame)
    ("\\`split \\(?:right\\|write\\|rite\\)\\'" . split-window-right)
    ("\\`split \\(?:below\\|down\\)\\'" . split-window-below)
    ("\\`\\(?:one\\|1\\|only\\|single\\) window\\'" . delete-other-windows)
    ("\\`\\(?:close\\|delete\\|kill\\) window\\'" . delete-window)
    ("\\`page up\\'" . scroll-down-command)
    ("\\`page down\\'" . scroll-up-command)
    ("\\`\\(?:top\\|go to top\\)\\'" . beginning-of-buffer)
    ("\\`\\(?:bottom\\|go to bottom\\|end\\)\\'" . end-of-buffer)
    ("\\`\\(?:run\\|meta x\\|m x\\) \\(.+\\)\\'" . voxterm-commands--run))
  "Command patterns, tried in order.  KIND stands for the agent kinds.
The value is a command (called interactively) or a function of the
match strings.")

(defun voxterm-commands--repl (kind n)
  (let ((name (format "*%s-repl:%s-%s*" kind kind n)))
    (or (and (get-buffer name) name)
        (user-error "No buffer %s" name))))

(defun voxterm-commands--focus (kind n)
  (voxterm-focus (voxterm-commands--repl kind n)))

(defun voxterm-commands--pin (kind n)
  (voxterm-pin (voxterm-commands--repl kind n)))

(defun voxterm-commands--unpin ()
  (voxterm-unpin))

(defun voxterm-commands--tmux (&rest args)
  "Run tmux with ARGS; return its output lines, or signal its error."
  (with-temp-buffer
    (let ((status (apply #'call-process "tmux" nil t nil args)))
      (unless (eql status 0)
        (user-error "tmux %s: %s" (car args) (string-trim (buffer-string))))
      (split-string (buffer-string) "\n" t))))

(defun voxterm-commands--tmux-session (tty)
  "The tmux session whose pane runs on TTY, or nil."
  (seq-some (lambda (line)
              (pcase (split-string line " ")
                (`(,pane-tty ,session) (and (equal pane-tty tty) session))))
            (voxterm-commands--tmux "list-panes" "-a" "-F" "#{pane_tty} #{session_name}")))

(defun voxterm-commands--looking-at-frame ()
  "The frame dictation goes to, which is the one being looked at."
  (let ((win (and (fboundp 'voxterm--target-window) (voxterm--target-window))))
    (if (window-live-p win) (window-frame win) (selected-frame))))

(defun voxterm-commands--frame (n)
  "Show frame FN on the terminal that shows the frame being looked at.
Each frame here is an emacsclient in its own tmux session (eg), and a
phone or desk terminal shows one session through mosh.  Selecting
another frame inside Emacs would change nothing on that terminal, so
the terminal's tmux client is switched to FN's session instead.

This is for the Termux era only (Joe, 2026-12-20): once teletype ships,
Android Emacs holds the frames itself, and \"frame N\" belongs on the
phone, in voxmic.el, calling teletype.  Remove this function then."
  (let* ((target (or (seq-find (lambda (f) (equal (frame-parameter f 'name) (concat "F" n)))
                               (frame-list))
                     (user-error "No frame F%s" n)))
         (source (voxterm-commands--looking-at-frame))
         (to-session (or (voxterm-commands--tmux-session (terminal-name (frame-terminal target)))
                         (user-error "F%s is not in a tmux session, so it cannot be brought to this terminal" n)))
         (from-session (or (voxterm-commands--tmux-session (terminal-name (frame-terminal source)))
                           (user-error "The frame being looked at (%s) is not in a tmux session"
                                       (frame-parameter source 'name))))
         (clients (seq-keep (lambda (line)
                              (pcase (split-string line " ")
                                (`(,tty ,session) (and (equal session from-session) tty))))
                            (voxterm-commands--tmux "list-clients" "-F" "#{client_tty} #{session_name}"))))
    (if (equal to-session from-session)
        (format "F%s is already showing" n)
      (unless clients (user-error "No terminal is showing %s" from-session))
      (dolist (tty clients)
        (voxterm-commands--tmux "switch-client" "-c" tty "-t" to-session))
      (select-frame-set-input-focus target)
      (format "F%s: tmux %s -> %s on %s" n from-session to-session
              (string-join clients ", ")))))

(defun voxterm-commands--run (words)
  "Open M-x with WORDS, joined by hyphens, as initial input."
  (let ((initial (replace-regexp-in-string " " "-" words)))
    ;; From a timer, so the emacsclient call that delivered the command
    ;; returns at once instead of waiting on the minibuffer.
    (run-at-time 0 nil
                 (lambda ()
                   (minibuffer-with-setup-hook (lambda () (insert initial))
                     (call-interactively #'execute-extended-command))))
    (format "M-x %s" initial)))

(defun voxterm-commands--log (fmt &rest args)
  (let ((s (apply #'format fmt args)))
    (with-current-buffer (get-buffer-create "*voxterm-commands*")
      (goto-char (point-max))
      (insert (format-time-string "%F %T ") s "\n"))
    s))

(defun voxterm-commands-parse (text)
  "Return (FUNCTION . ARGS) for command TEXT, or nil if it is not one."
  (let ((rest (voxterm-commands--strip-wake (voxterm-commands--normalize text)))
        (kinds (regexp-opt voxterm-commands-agent-kinds)))
    (when (and rest (not (string-empty-p rest))
               (<= (length (split-string rest)) voxterm-commands-max-words))
      (seq-some
       (lambda (entry)
         (let ((re (string-replace "KIND" kinds (car entry))))
           (when (string-match re rest)
             (let (args (i 1))
               (while (match-beginning i)
                 (push (match-string i rest) args)
                 (setq i (1+ i)))
               (cons (cdr entry) (nreverse args))))))
       voxterm-commands--table))))

(defun voxterm-commands-dispatch (text)
  "Run TEXT if it is a command; return a description, or nil if it is not."
  (let ((parsed (voxterm-commands-parse text)))
    (if (not parsed)
        (progn
          (when (voxterm-commands--strip-wake (voxterm-commands--normalize text))
            (voxterm-commands--log "not a command, inserted as text: %S" text))
          nil)
      (condition-case err
          (let* ((fn (car parsed))
                 (result (if (and (commandp fn) (null (cdr parsed)))
                             (progn (call-interactively fn) fn)
                           (apply fn (cdr parsed))))
                 (desc (format "voice command %S -> %s %s" text fn
                               (if (stringp result) result ""))))
            (voxterm-commands--log "%s" desc)
            (message "%s" desc)
            desc)
        (error
         (let ((desc (format "voice command %S failed: %s" text (error-message-string err))))
           (voxterm-commands--log "%s" desc)
           (message "%s" desc)
           desc))))))

(defun voxterm-commands--around-insert (orig text &optional submit)
  "Run TEXT as a command if it is one; otherwise insert it with ORIG."
  (or (voxterm-commands-dispatch text)
      (funcall orig text submit)))

(declare-function voxterm-focus "voxterm")
(declare-function voxterm--target-window "voxterm")
(declare-function voxterm-pin "voxterm")
(declare-function voxterm-unpin "voxterm")

(with-eval-after-load 'voxterm
  (advice-add 'voxterm-insert :around #'voxterm-commands--around-insert))

(provide 'voxterm-commands)
;;; voxterm-commands.el ends here
