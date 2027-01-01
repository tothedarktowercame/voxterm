;;; voxterm-commands.el --- spoken commands for voxterm: lizard and joystick  -*- lexical-binding: t -*-

;; Dictation that starts with a wake word is a command for this Emacs instead
;; of text to insert.  It runs where dictation would otherwise land, through
;; `voxterm-insert', so every voxterm client (the browser page and the phone's
;; voxmic.el) gets the same commands.  There are two wake words, one per key
;; modifier (Joe, 2026-12-28; he swapped the two words on 2026-12-29), so the
;; spoken and typed forms read one table:
;;
;; LIZARD -- moving around and controlling agents; the Super key.
;;   lizard Claude 69     move the cursor to *claude-69*
;;                          (also codex, kimi, openai, zai; `voxterm-focus')
;;   lizard pin Codex 23  pin dictation there (`voxterm-pin'); lizard unpin
;;   lizard frame 30      show frame F30 on this terminal (switches the
;;                          tmux client from this frame's session to F30's)
;;   lizard other window / split right / split below / one window /
;;            close window / other frame
;;   lizard page up / page down / top / bottom
;;   lizard run <words>   M-x with the words as initial input
;;   lizard <key>         whatever s-<key> is bound to: "lizard six" is s-6
;;   lizard h / help      s-h: a transient listing every Super and Hyper key
;;                          (voxterm-keys.el)
;;
;; JOYSTICK -- the Mojira ※ prompt (futon4/dev/mojira-dispatch.el); the Hyper key.
;;   joystick <code>          the Mojira shortcode, spoken: "joystick six docs" is
;;                          ※ 6 d, "joystick Claude nine" ※ c 9, "joystick codex
;;                          last" ※ x l, "joystick one" ※ 1 (futon1).  H-6 d
;;                          types the same code.
;;
;; Both words were picked because Joe never says them in dictation (0 of 887
;; dictated turns to 2026-12-28, against 72 for "Emacs", the old wake word).
;; So a wake word followed by something that is no command is shown as not
;; understood and logged, never inserted.  Numbers may be digits or words
;; ("sixty nine").  Every attempt is logged in *voxterm-commands*.
;;
;; The idea comes from emacslisten.org (phony.el), whose grammar runs on the
;; Talon recognizer; here the recognizer is free-form (Parakeet/whisper), so
;; the matcher accepts the misheard forms we have seen.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defgroup voxterm-commands nil
  "Spoken commands for voxterm."
  :group 'convenience
  :prefix "voxterm-commands-")

;; The areas are named for the key, not the word, so the words can change.
(defcustom voxterm-commands-wake-words
  '((super "lizard" "lizards" "lizard's" "lizzard" "lizzards"
           ;; Joe 2026-12-29: "lizard" is sometimes heard as "blizzard".
           "blizzard" "blizzards" "blizzard's")
    (hyper "joystick" "joy stick" "joysticks" "joy sticks" "joystick's"))
  "Wake words: (AREA FORM...), with the forms the recognizers produce.
AREA `super' reads `voxterm-commands--table' and the Super keys;
AREA `hyper' reads Mojira shortcodes, as the Hyper keys do.
Until 2026-12-29 the words were the other way round."
  :type '(alist :key-type symbol :value-type (repeat string)))

;; An Emacs that loaded an earlier version keeps its value across a reload,
;; since defcustom does not reset: a flat list of forms of "emacs" until
;; 2026-12-28, then areas named `joystick' and `lizard' until 2026-12-29.
(unless (and (assq 'super voxterm-commands-wake-words)
             (assq 'hyper voxterm-commands-wake-words))
  (custom-reevaluate-setting 'voxterm-commands-wake-words))

(defcustom voxterm-commands-continue-seconds 90
  "A dictated chunk this soon after the last one may continue it.
A wake word counts only at the start of an utterance (Joe, 2026-12-29:
the words were being taken as commands in the middle of ordinary
dictation, whenever a pause made one the first word of a chunk).  A chunk
continues an utterance when the previous chunk ended where this one would
be inserted, is still unsent, and arrived within this many seconds."
  :type 'number)

(defcustom voxterm-commands-agent-kinds '("claude" "codex" "kimi" "openai" "zai")
  "Agent kinds whose REPL buffers are named *KIND-N* (*KIND-repl:KIND-N* before 2027)."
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
  "Return (AREA . REST) if NORM starts with a wake word, else nil."
  (seq-some (lambda (area)
              (seq-some (lambda (w)
                          (let ((w (voxterm-commands--normalize w)))
                            (and (string-prefix-p (concat w " ") (concat norm " "))
                                 (cons (car area) (string-trim (substring norm (length w)))))))
                        (cdr area)))
            voxterm-commands-wake-words))

;; A defconst, so a reload takes a changed table (a defvar kept the old one
;; and "help" was not understood after the 2026-12-29 reload).
(defconst voxterm-commands--table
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
    ("\\`\\(?:help\\|keys\\|key list\\)\\'" . voxterm-keys)
    ;; Speech on and off by name (Joe, 2026-12-29); s-s toggles.
    ("\\`\\(?:quiet\\|be quiet\\|silence\\|silent\\|mute\\|hush\\|stop talking\\|stop speaking\\)\\'"
     . voxterm-commands--quiet)
    ("\\`\\(?:speak\\|speak up\\|speaking\\|talk\\|unmute\\|start talking\\|start speaking\\)\\'"
     . voxterm-commands--speak)
    ("\\`\\(?:run\\|meta x\\|m x\\) \\(.+\\)\\'" . voxterm-commands--run))
  "Command patterns, tried in order.  KIND stands for the agent kinds.
The value is a command (called interactively) or a function of the
match strings.")

(defun voxterm-commands--repl (kind n)
  ;; *claude-69* since 2027-01-01; *claude-repl:claude-69* before.
  (let ((names (list (format "*%s-%s*" kind n)
                     (format "*%s-repl:%s-%s*" kind kind n))))
    (or (seq-find #'get-buffer names)
        (user-error "No buffer %s" (car names)))))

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

(defvar tt-mirror--owned-frames)
(declare-function tt-mirror--owned-top-frame "tt-mirror-host")
(declare-function tt-mirror--select-owned-frame "tt-mirror-host")

(defun voxterm-commands--mirror-frame (n)
  "Show the phone mirror's frame N (a string), or return nil if no mirror is attached.
This is what C-M-N does on the phone.  N is the frame's position on the
mirror (1 is the first), or the number in its name (43 for F43).  Asking
for the position just past the last one makes a new frame there, as the
key does; asking further than that is refused, since it would make
several frames at once."
  (when (and (fboundp 'tt-mirror--select-owned-frame)
             (fboundp 'tt-mirror--owned-top-frame)
             (bound-and-true-p tt-mirror--owned-frames)
             (frame-live-p (tt-mirror--owned-top-frame)))
    (let* ((frames tt-mirror--owned-frames)
           (named (cl-position (concat "F" n) frames :test #'equal
                               :key (lambda (f) (frame-parameter f 'name))))
           (number (string-to-number n))
           (position (cond (named (1+ named))
                           ((<= 1 number (min 9 (1+ (length frames)))) number)
                           (t (user-error "The phone shows %d frame%s; say a number up to %d"
                                          (length frames) (if (= 1 (length frames)) "" "s")
                                          (min 9 (1+ (length frames))))))))
      ;; The mirror's own function insists on being called from its tty.
      (select-frame (tt-mirror--owned-top-frame) 'norecord)
      (tt-mirror--select-owned-frame position)
      (format "phone frame %d (%s)" position
              (frame-parameter (selected-frame) 'name)))))

(defun voxterm-commands--frame (n)
  "Show frame N: on the phone mirror if one is attached, else through tmux."
  (or (voxterm-commands--mirror-frame n)
      (voxterm-commands--tmux-frame n)))

(defun voxterm-commands--tmux-frame (n)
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


(defconst voxterm-commands--letter-words
  '(("a" . "a") ("ay" . "a") ("bee" . "b") ("be" . "b") ("b" . "b")
    ("see" . "c") ("sea" . "c") ("c" . "c") ("dee" . "d") ("d" . "d")
    ("e" . "e") ("ee" . "e") ("eff" . "f") ("f" . "f") ("gee" . "g") ("g" . "g")
    ("aitch" . "h") ("h" . "h") ("i" . "i") ("eye" . "i") ("jay" . "j") ("j" . "j")
    ("kay" . "k") ("k" . "k") ("el" . "l") ("ell" . "l") ("l" . "l")
    ("em" . "m") ("m" . "m") ("en" . "n") ("n" . "n") ("oh" . "o") ("o" . "o")
    ("pee" . "p") ("pea" . "p") ("p" . "p") ("queue" . "q") ("cue" . "q") ("q" . "q")
    ("ar" . "r") ("are" . "r") ("r" . "r") ("ess" . "s") ("s" . "s")
    ("tee" . "t") ("tea" . "t") ("t" . "t") ("you" . "u") ("u" . "u")
    ("vee" . "v") ("v" . "v") ("double u" . "w") ("w" . "w") ("ex" . "x") ("x" . "x")
    ("why" . "y") ("y" . "y") ("zee" . "z") ("zed" . "z") ("z" . "z"))
  "Spoken letter names, as the recognizers write them.")

(defconst voxterm-commands--mojira-words
  '(("claude" . "c") ("clod" . "c") ("cloud" . "c") ("codex" . "x") ("codecs" . "x")
    ("zai" . "z") ("kimi" . "k") ("last" . "l") ("docs" . "d") ("doc" . "d")
    ("documents" . "d") ("readme" . "d") ("holes" . "h") ("hole" . "h")
    ("missions" . "m") ("mission" . "m") ("technotes" . "t") ("tech notes" . "t")
    ("notes" . "t") ("scripts" . "s") ("script" . "s") ("patterns" . "p")
    ("repo" . "r") ("help" . "?") ("question mark" . "?") ("question" . "?")
    ("futon" . nil) ("photon" . nil) ("fu ton" . nil))
  "Spoken words for Mojira shortcode parts; nil drops the word (\"futon six\").")

(defun voxterm-commands--spoken-tokens (rest table)
  "Read REST (normalized words) as key tokens using TABLE, then letter names.
Return the list of tokens, or nil if some word is neither."
  (let ((words (split-string rest " " t)) out (ok t))
    (while (and ok words)
      (let* ((two (and (cdr words) (concat (car words) " " (cadr words))))
             (hit (or (and two (assoc two table))
                      (and two (assoc two voxterm-commands--letter-words))))
             (one (or (assoc (car words) table) (assoc (car words) voxterm-commands--letter-words))))
        (cond
         (hit (when (cdr hit) (push (cdr hit) out)) (setq words (cddr words)))
         (one (when (cdr one) (push (cdr one) out)) (setq words (cdr words)))
         ((string-match-p "\\`[0-9]+\\'" (car words)) (push (car words) out) (setq words (cdr words)))
         (t (setq ok nil)))))
    (and ok out (nreverse out))))

(defun voxterm-commands-mojira-resolve (tokens codes)
  "The Mojira code TOKENS name, given the complete CODES.
Spoken codes come apart where typed ones do not (\"three c\" for 3c), so
try each way of joining a number to the letter after it, and prefer the
first that is a complete code; otherwise TOKENS joined by spaces."
  (let* ((plain (string-join tokens " "))
         (variants (list plain)))
    (let ((i 0))
      (while (< (1+ i) (length tokens))
        (when (and (string-match-p "\\`[0-9]+\\'" (nth i tokens))
                   (string-match-p "\\`[a-z]\\'" (nth (1+ i) tokens)))
          (push (string-join (append (seq-take tokens i)
                                     (list (concat (nth i tokens) (nth (1+ i) tokens)))
                                     (seq-drop tokens (+ i 2)))
                             " ")
                variants))
        (setq i (1+ i))))
    (or (seq-find (lambda (v) (member v codes)) (reverse variants)) plain)))

(defun voxterm-commands-parse (text)
  "Return (FUNCTION . ARGS) for command TEXT, `(not-understood AREA REST)' when
TEXT opens with a wake word and names no command, or nil if it is dictation."
  (let* ((woke (voxterm-commands--strip-wake (voxterm-commands--normalize text)))
         (area (car woke))
         (rest (cdr woke))
         (kinds (regexp-opt voxterm-commands-agent-kinds)))
    (when (and woke (<= (length (split-string rest)) voxterm-commands-max-words))
      (or
       (pcase area
         ('super
          (or (seq-some
               (lambda (entry)
                 (let ((re (string-replace "KIND" kinds (car entry))))
                   (when (string-match re rest)
                     (let (args (i 1))
                       (while (match-beginning i)
                         (push (match-string i rest) args)
                         (setq i (1+ i)))
                       (cons (cdr entry) (nreverse args))))))
               voxterm-commands--table)
              (let ((tokens (voxterm-commands--spoken-tokens rest nil)))
                (and tokens (null (cdr tokens)) (= 1 (length (car tokens)))
                     (list 'voxterm-commands--super (car tokens))))))
         ('hyper
          (let ((tokens (voxterm-commands--spoken-tokens rest voxterm-commands--mojira-words)))
            (cond
             ;; "joystick F2": frame 2 (Joe, 2026-12-29), as C-M-2 on the
             ;; phone.  No Mojira code is f followed by a number.
             ((and (= (length tokens) 2) (equal (car tokens) "f")
                   (string-match-p "\\`[0-9]+\\'" (cadr tokens)))
              (list 'voxterm-commands--frame (cadr tokens)))
             (tokens (list 'voxterm-commands--mojira tokens))))))
       (list 'not-understood area rest)))))

(defvar voxterm-speak-stream)
(declare-function voxterm-toggle-speaking "voxterm")

(defun voxterm-commands--set-speaking (on)
  "Turn speaking of agent replies ON or off; say which it now is."
  (unless (eq (and (bound-and-true-p voxterm-speak-stream) t) (and on t))
    (voxterm-toggle-speaking))
  (if on "speaking" "silent"))

(defun voxterm-commands--quiet () (voxterm-commands--set-speaking nil))
(defun voxterm-commands--speak () (voxterm-commands--set-speaking t))

(defun voxterm-commands-call-at-input (cmd)
  "Call CMD interactively, at the input line if point is in a REPL's transcript.
A key that inserts (s-1 inserts a fruit) fails on the read-only
transcript, where scrolling back leaves point; dictation goes to the
input line for the same reason."
  (when (and (fboundp 'voxterm--repl-prompt-p) (voxterm--repl-prompt-p)
             (< (point) (point-max))
             (get-text-property (point) 'read-only))
    (goto-char (point-max)))
  (call-interactively cmd))

(defun voxterm-commands--super (key)
  "Run what s-KEY is bound to, so \"lizard KEY\" and the key do one thing."
  (let ((cmd (key-binding (kbd (concat "s-" key)))))
    (unless (commandp cmd) (user-error "s-%s is not bound" key))
    (voxterm-commands-call-at-input cmd)
    (format "s-%s" key)))

(defun voxterm-commands--in-target (thunk)
  "Call THUNK with the dictation target window selected.
A spoken command arrives through the Emacs server, where the current
buffer is the hidden server buffer: on 2026-12-29 \"lizard one\" put its
cherry there.  If THUNK leaves the selection alone, the window selected
before is selected again; a command that moves to another window keeps
its move."
  (let ((win (and (fboundp 'voxterm--target-window) (voxterm--target-window)))
        (before (selected-window)))
    (if (not (window-live-p win))
        (funcall thunk)
      (select-window win 'norecord)
      (prog1 (with-current-buffer (window-buffer win) (funcall thunk))
        (when (and (eq (selected-window) win) (window-live-p before))
          (select-window before 'norecord))))))

(declare-function mojira-dispatch "mojira-dispatch")
(declare-function mojira--all-codes "mojira-dispatch")
(declare-function mojira--load-table "mojira-dispatch")

(defun voxterm-commands--mojira (tokens)
  "Run the Mojira shortcode spoken as TOKENS, as ※ would."
  (unless (fboundp 'mojira-dispatch)
    (user-error "mojira-dispatch.el is not loaded"))
  (mojira--load-table)
  (let ((code (voxterm-commands-mojira-resolve tokens (mojira--all-codes))))
    (mojira-dispatch code)
    (format "※ %s" code)))

(defun voxterm-commands--log (fmt &rest args)
  (let ((s (apply #'format fmt args)))
    (with-current-buffer (get-buffer-create "*voxterm-commands*")
      (goto-char (point-max))
      (insert (format-time-string "%F %T ") s "\n"))
    s))

(defun voxterm-commands-dispatch (text)
  "Run TEXT if it is a command; return a description, or nil if it is dictation.
TEXT that opens with a wake word is never dictation: if it names no
command, it is reported as not understood and nothing is inserted."
  (let ((parsed (voxterm-commands-parse text)))
    (cond
     ((not parsed) nil)
     ((eq (car parsed) 'not-understood)
      (let ((desc (format "%s: not understood: %S" (nth 1 parsed) (nth 2 parsed))))
        (voxterm-commands--log "%s (heard %S)" desc text)
        (message "%s" desc)
        desc))
     (t
      (condition-case err
          (let* ((fn (car parsed))
                 (result (voxterm-commands--in-target
                          (lambda ()
                            (if (and (commandp fn) (null (cdr parsed)))
                                (progn (call-interactively fn) fn)
                              (apply fn (cdr parsed))))))
                 (desc (format "voice command %S -> %s %s" text fn
                               (if (stringp result) result ""))))
            (voxterm-commands--log "%s" desc)
            (message "%s" desc)
            desc)
        (error
         (let ((desc (format "voice command %S failed: %s" text (error-message-string err))))
           (voxterm-commands--log "%s" desc)
           (message "%s" desc)
           desc)))))))

(defvar voxterm-commands--last-chunk-time nil
  "When the last dictated chunk was inserted as text (`float-time').")

(defvar voxterm--last-chunk-end)
(declare-function voxterm--repl-prompt-p "voxterm")

(defun voxterm-commands--continuing-p ()
  "Non-nil when the next chunk would continue an unsent dictated utterance."
  (and voxterm-commands--last-chunk-time
       (< (- (float-time) voxterm-commands--last-chunk-time)
          voxterm-commands-continue-seconds)
       (bound-and-true-p voxterm--last-chunk-end)
       (marker-buffer voxterm--last-chunk-end)
       (let ((win (voxterm--target-window)))
         (and (window-live-p win)
              (eq (window-buffer win) (marker-buffer voxterm--last-chunk-end))
              (with-selected-window win
                ;; A REPL takes dictation at the end of its input line.
                (= voxterm--last-chunk-end
                   (if (voxterm--repl-prompt-p) (point-max) (point))))))))

(defun voxterm-commands--around-insert (orig text &optional submit)
  "Run TEXT as a command if it is one; otherwise insert it with ORIG.
A chunk that continues an utterance is always text, wake word or not."
  (or (and (not (voxterm-commands--continuing-p))
           (voxterm-commands-dispatch text))
      (prog1 (funcall orig text submit)
        (setq voxterm-commands--last-chunk-time (and (not submit) (float-time))))))

;; Super keys: the typed side of "lizard".  "lizard <key>" runs s-<key>
;; (`voxterm-commands--super'), so a binding added here is spoken too.
;; s-0..s-9 stay Joe's emoji keys from init.el.
(defconst voxterm-commands--super-defaults
  '(("o" . other-window)
    ("a" . voxterm-focus)
    ("p" . voxterm-pin)
    ("u" . voxterm-unpin)
    ("m" . voxterm-toggle-microphone)
    ("s" . voxterm-toggle-speaking)
    ("v" . voxterm-voice-conversation)
    ("g" . voxterm-give-mic)
    ("h" . voxterm-keys))
  "The built-in Super keys.  A constant, so a reload of this file updates them.")

(defcustom voxterm-commands-super-extra nil
  "Your own (KEY . COMMAND) Super keys, bound as s-KEY after the built-in ones."
  :type '(alist :key-type string :value-type function))

(defun voxterm-commands-super-keys ()
  "Every (KEY . COMMAND) this file binds as s-KEY."
  (append voxterm-commands--super-defaults voxterm-commands-super-extra))

(dolist (f '(voxterm-focus voxterm-pin voxterm-unpin voxterm-toggle-microphone
             voxterm-toggle-speaking voxterm-voice-conversation voxterm-give-mic))
  (unless (fboundp f)
    (autoload f (expand-file-name "voxterm" (file-name-directory
                                             (or load-file-name buffer-file-name default-directory)))
      nil t)))

(unless (fboundp 'voxterm-keys)
  (autoload 'voxterm-keys (expand-file-name "voxterm-keys" (file-name-directory
                                                           (or load-file-name buffer-file-name default-directory)))
    nil t))

(dolist (k (voxterm-commands-super-keys))
  (global-set-key (kbd (concat "s-" (car k))) (cdr k)))

(declare-function voxterm-focus "voxterm")
(declare-function voxterm--target-window "voxterm")
(declare-function voxterm-pin "voxterm")
(declare-function voxterm-unpin "voxterm")

;;;; Retract: one command, from the desk, that empties the phone's buffer

(defcustom voxterm-commands-phone-host "phone2"
  "SSH host of the phone whose Emacs runs voxmic."
  :type 'string :group 'voxterm)

(defcustom voxterm-commands-phone-emacsclient
  "/data/data/org.gnu.emacs/lib/libemacsclient.so -s /data/data/org.gnu.emacs/cache/emacs10376/server"
  "The emacsclient command line on the phone, socket included."
  :type 'string :group 'voxterm)

(declare-function voxterm--clear-preview "voxterm")

(defun voxmic-retract ()
  "Drop the voice text the phone has heard but not sent.
voxmic's buffer lives in the phone's Emacs, so this calls
`voxmic-retract' there over SSH and reports what was dropped, or
says plainly that it failed.  (Joe 2026-12-29: one command that
works, typed in the desk Emacs or in a mirror frame.)"
  (interactive)
  (let ((buf (generate-new-buffer " *voxmic-retract*")))
    (make-process
     :name "voxmic-retract" :buffer buf :noquery t
     :command
     (list "ssh" "-o" "BatchMode=yes" "-o" "ConnectTimeout=5"
           voxterm-commands-phone-host
           (concat voxterm-commands-phone-emacsclient " --eval "
                   "'(if (fboundp (quote voxmic--set-pending))"
                   " (let ((txt voxmic--pending)) (voxmic-retract) txt)"
                   " (quote not-loaded))'"))
     :sentinel
     (lambda (proc _event)
       (when (memq (process-status proc) '(exit signal))
         (let ((out (with-current-buffer (process-buffer proc)
                      (string-trim (buffer-string))))
               (ok (and (eq (process-status proc) 'exit)
                        (zerop (process-exit-status proc)))))
           (kill-buffer (process-buffer proc))
           (cond
            ((not ok)
             (message "voxmic-retract FAILED, nothing dropped: %s"
                      (if (string-empty-p out) "no answer from the phone" out)))
            ((equal out "not-loaded")
             (message "voxmic-retract FAILED: voxmic is not loaded on the phone"))
            (t
             (when (fboundp 'voxterm--clear-preview)
               (ignore-errors (voxterm--clear-preview)))
             (if (equal out "\"\"")
                 (message "voxmic-retract: nothing was pending")
               (message "voxmic-retract: dropped %s" out))))))))))

(with-eval-after-load 'voxterm
  (advice-add 'voxterm-insert :around #'voxterm-commands--around-insert))

(provide 'voxterm-commands)
;;; voxterm-commands.el ends here
