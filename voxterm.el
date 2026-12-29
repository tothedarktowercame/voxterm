;;; voxterm.el --- receive dictated text from the voxterm server -*- lexical-binding: t; -*-

;; Loaded on demand by voxterm's server.py via emacsclient; nothing to add to init.el.
;; Text arrives as a plain elisp call, so Emacs needs no listener of its own.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'url)   ; url-request-* must be special when voxterm--post-say binds them

(defgroup voxterm nil
  "Dictated text arriving from the voxterm whisper server."
  :group 'external)

(defcustom voxterm-fallback-buffer "*voxterm*"
  "Buffer used when the active buffer cannot accept an insertion."
  :type 'string :group 'voxterm)

(defcustom voxterm-space-before t
  "Insert a separating space when point is mid-line and not already after whitespace."
  :type 'boolean :group 'voxterm)

(defvar voxterm-after-insert-hook nil
  "Run in the target buffer after text is inserted, before any submit.")

(defvar voxterm-pinned-buffer-name nil
  "Buffer explicitly selected as voxterm's dictation target.
Nil means continue following terminal focus.")

(defun voxterm--submit-here ()
  "Run whatever RET is bound to in the current buffer; return a label.
Calling the command is deliberate: in `claude-repl-mode' RET is bound to
`claude-repl-send-input', and invoking it directly is more reliable than
synthesising a keypress from a daemon eval."
  (let ((cmd (key-binding (kbd "RET"))))
    (if (commandp cmd)
        (progn (call-interactively cmd) (format "%s" cmd))
      (progn (insert "\n") "newline"))))

(defun voxterm--usable-frame-p (f)
  (and (frame-live-p f)
       (frame-visible-p f)
       (not (frame-parameter f 'voxterm-ignore))))

(defun voxterm--live-buffer-window (buf)
  "Return a live non-minibuffer window showing BUF, or nil.
`get-buffer-window' will happily answer with a minibuffer window once BUF has
been planted in one, which would keep a corrupted layout alive across every
later dictation."
  (car (seq-remove #'window-minibuffer-p (get-buffer-window-list buf nil t))))

;; Focus reports over mosh are not trustworthy: a terminal can send focus-in
;; and never the matching focus-out, so it reads `focused' forever and takes
;; every dictation (2026-08-29, again 2026-11-25: F10/claude-16 stuck focused
;; while Joe typed in F8/claude-14).  Record when each frame last *gained*
;; focus and when the last keystroke happened, so a keystroke in another frame
;; after that focus-in outranks the report.
(defvar voxterm--focus-log (make-hash-table :test 'eq :weakness 'key)
  "Frame -> (FOCUSED-P . TIME-IT-LAST-BECAME-FOCUSED).")

(defvar voxterm--last-key-time 0
  "`float-time' of the last command run from the keyboard.
`last-event-frame' is the frame it came from.")

(defun voxterm--note-focus ()
  "Stamp frames whose focus state has just turned to t."
  (dolist (f (frame-list))
    (let ((now (eq (ignore-errors (frame-focus-state f)) t))
          (old (gethash f voxterm--focus-log)))
      (unless (eq now (car old))
        (puthash f (cons now (if now (float-time) (cdr old))) voxterm--focus-log)))))

(defun voxterm--note-key ()
  (setq voxterm--last-key-time (float-time)))

(defun voxterm--focus-time (f)
  "When F last gained focus, or 0 if voxterm never saw it happen."
  (or (cdr (gethash f voxterm--focus-log)) 0))

(add-function :after after-focus-change-function #'voxterm--note-focus)
(add-hook 'pre-command-hook #'voxterm--note-key)

(defun voxterm--shown-frame (frame)
  "The frame FRAME's terminal is showing, if FRAME is on a text terminal.
A terminal shows one frame at a time.  After a switch to another frame on
the same terminal (C-M-2 on the phone, or \"joystick F2\"), the keystroke
that made the switch was still read in the old frame, so `last-event-frame'
names a frame nobody can see, and dictation went there (Joe, 2026-12-29:
\"the text doesn't necessarily follow\")."
  (let ((top (and (frame-live-p frame)
                  (not (display-graphic-p frame))
                  (ignore-errors (tty-top-frame (frame-terminal frame))))))
    (if (and (frame-live-p top) (voxterm--usable-frame-p top)) top frame)))

(defun voxterm--focus-frame ()
  "The frame the user is at: the focused frame, unless a keystroke in another
frame happened after that frame gained focus; then `last-event-frame'.
Either way, the frame that terminal is showing now (`voxterm--shown-frame')."
  (voxterm--shown-frame (voxterm--focus-frame-1)))

(defun voxterm--focus-frame-1 ()
  "The frame of the last focus report or keystroke; see `voxterm--focus-frame'."
  (let ((focused (car (filtered-frame-list
                       (lambda (f) (and (voxterm--usable-frame-p f)
                                        (eq (ignore-errors (frame-focus-state f)) t))))))
        (typed (and (voxterm--usable-frame-p last-event-frame) last-event-frame)))
    (or (and focused typed (not (eq focused typed))
             (> voxterm--last-key-time (voxterm--focus-time focused))
             typed)
        focused
        typed
        (car (filtered-frame-list #'voxterm--usable-frame-p))
        (selected-frame))))

(defun voxterm--focus-window ()
  "Return the window selected by voxterm's terminal-focus heuristic.

Never answers with a minibuffer window.  `frame-selected-window' returns the
minibuffer window whenever a prompt is open in that frame, and nothing
downstream catches it: a minibuffer window is not `window-dedicated-p', so
`voxterm--pinned-window' falls through to its last clause and
`set-window-buffer's the pinned agent buffer straight into the minibuffer.
The REPL then occupies the echo area, the pending prompt is stranded behind it
in ` *Minibuf-1*', and every later dictation lands there too (2026-08-30).
`voxterm--writable-p' cannot catch it either: it asks `minibufferp' about the
*buffer*, which by then is an ordinary REPL buffer, not a minibuffer.

`minibuffer-selected-window' is the window that was selected before the prompt
opened, which is exactly what \"the window the user is typing in\" means."
  (let* ((frame (voxterm--focus-frame))
         (win (frame-selected-window frame)))
    (if (not (window-minibuffer-p win))
        win
      (let ((prior (minibuffer-selected-window)))
        (if (and (window-live-p prior) (not (window-minibuffer-p prior)))
            prior
          (car (window-list frame 'nomini)))))))

(defun voxterm--place-in-focus-window (buf)
  "Show BUF in the window the user is looking at; return that window.

Rather than reusing whatever window already holds it.  With one tty frame per
agent every agent buffer is already displayed somewhere, so searching all
frames first found codex-17 in F10 while the user was watching F11 and selected
a window on a terminal they could not see: the pin moved and the screen did not
(2026-08-29).  Emacs cannot raise a tty frame — that belongs to the terminal —
so the only way to put a buffer in front of someone is to put it in the window
already in front of them."
  (let ((win (voxterm--focus-window)))
    (cond
     ((not (window-live-p win)) (voxterm--live-buffer-window buf))
     ((eq (window-buffer win) buf) win)
     ;; Dedicated windows are somebody else's: side windows, mission
     ;; control. Leave them be and fall back to wherever it already shows.
     ((window-dedicated-p win) (or (voxterm--live-buffer-window buf) win))
     (t (set-window-buffer win buf) win))))

(defun voxterm--repl-prompt-p (&optional buf)
  "Non-nil when BUF is an agent REPL whose input line is the end of the buffer.
`agent-chat-send-input' reads from `agent-chat--input-start' to `point-max',
so for these buffers point anywhere earlier is point in the transcript."
  (with-current-buffer (or buf (current-buffer))
    (and (boundp 'agent-chat--input-start)
         (markerp agent-chat--input-start)
         (marker-position agent-chat--input-start)
         t)))

(defun voxterm--land-on-input (win)
  "Put point in WIN at the end of its buffer, where a REPL's input line is.
`recenter' is best-effort — it is meaningless on a window that is not
displaying yet, and a failure there must not undo a target change that
otherwise worked."
  (with-selected-window win
    (goto-char (point-max))
    (ignore-errors (recenter -1)))
  (set-window-point win (with-current-buffer (window-buffer win) (point-max))))

(defun voxterm--pinned-window ()
  "Return a live window for the pinned buffer, or nil when no pin survives.

Prefer a window that already shows the pinned buffer.  Only when none does is
the buffer put in the window in front of the user.  This is called passively,
by every dictation and by the server's target polls; placing the buffer in the
focused window each time made the pin take over any window Joe looked at
(2026-11-20: \"I don't want voxterm to have another opinion about what other
windows I might have open, because I might actually be looking at those\").
Tapping the chip (`voxterm-pin') is the explicit request to bring it forward."
  (when voxterm-pinned-buffer-name
    (let ((buf (get-buffer voxterm-pinned-buffer-name)))
      (if (not (buffer-live-p buf))
          (progn (setq voxterm-pinned-buffer-name nil) nil)
        (or (voxterm--live-buffer-window buf)
            (voxterm--place-in-focus-window buf))))))

(defun voxterm--target-window ()
  "The window a dictation should land in: the selected window of the frame
the user is actually typing in.

We are called from a daemon eval, so `selected-frame' is meaningless.  With
several tty frames (`emacsclient -t' per terminal) every one is visible and
the first of `frame-list' is arbitrary — that once sent dictation meant for
claude-13 into claude-4.

Order of preference:
1. a live explicitly pinned buffer;
2. the window the cursor is in (`voxterm--focus-window': the frame whose
   terminal reports focus, else `last-event-frame', where the last keystroke
   happened, else the first visible frame);
3. only when that window's buffer cannot take text, the buffer voxterm is
   speaking from (`voxterm--speaking-window').

The cursor outranks the speaking buffer: with the speaking buffer first,
moving the cursor into claude-19's REPL still sent dictation to claude-17,
because speak-only was set to claude-17 (2026-09-28).  Joe: \"If my cursor is
in a buffer, voxterm should know that.\"

A killed pinned buffer clears the pin and resumes this focus order."
  (or (voxterm--pinned-window)
      (let* ((win (voxterm--focus-window))
             (buf (and (window-live-p win) (window-buffer win))))
        (if (voxterm--writable-p buf)
            win
          (or (voxterm--speaking-window) win)))))

;; The agent you dictate to is the agent you hear.  811f5e4 let the cursor
;; outrank the speaking buffer for dictation, but speech stayed where it was:
;; Joe talked to claude-19 while `voxterm-speak-only-buffer' still named
;; claude-17, so every claude-19 Gist went unspoken (2026-09-28).
(defun voxterm--follow-speech (name)
  "Speak from agent REPL NAME, if speech is restricted to one buffer.
nil (speak every buffer) is left alone: it already includes NAME."
  (when (and (stringp voxterm-speak-only-buffer)
             (not (equal voxterm-speak-only-buffer name)))
    (setq voxterm-speak-only-buffer name)))

(defun voxterm--speaking-window ()
  "A window showing `voxterm-speak-only-buffer', when that is set.
Talking with one agent means both directions go through its buffer: its
replies are spoken, so dictation belongs there too.  Without this, a phone
user who is not typing leaves the focus guess to whichever tty frame last
reported focus (2026-09-27: dictation for claude-17 landed in claude-1's
REPL, unsent).  Since 2026-09-28 it is consulted only when the cursor's window
cannot take text; see `voxterm--target-window'."
  (when-let ((buf (and (stringp voxterm-speak-only-buffer)
                       (get-buffer voxterm-speak-only-buffer))))
    (voxterm--live-buffer-window buf)))

(defun voxterm--writable-p (buf)
  (and (buffer-live-p buf)
       (with-current-buffer buf
         (and (not buffer-read-only)
              (not (minibufferp))))))

;;;###autoload
(defun voxterm-pin (name)
  "Pin voxterm dictation to the live buffer named NAME and raise it."
  (interactive (list (read-buffer "Pin voxterm to buffer: " (buffer-name) t)))
  (let ((buf (get-buffer name)))
    (unless (buffer-live-p buf)
      (user-error "No live buffer named %s" name))
    (setq voxterm-pinned-buffer-name (buffer-name buf))
    ;; the tap is an explicit request: bring the buffer to the window in front
    (let ((win (voxterm--place-in-focus-window buf)))
      (unless (window-live-p win)
        (setq voxterm-pinned-buffer-name nil)
        (user-error "Could not display buffer %s" name))
      (select-window win)
      ;; Land on the prompt, not wherever the buffer was last read. Tapping a chip
      ;; means "I am talking to this agent now", and a REPL's input line is at the
      ;; end; leaving point halfway up the scrollback would insert dictation into
      ;; the middle of the transcript.
      (voxterm--land-on-input win)
      (buffer-name (window-buffer win)))))

;;;###autoload
(defun voxterm-focus (name)
  "Move the cursor into the live buffer named NAME without pinning to it.

The first tap on a chip means \"talk to this one now\", which is what focus
already expresses: with no pin, `voxterm--target-window' answers with whatever
the focused window shows, so putting that buffer there is enough to redirect
dictation.  Pinning is the stronger claim — the buffer follows you into every
frame you look at — and is a second tap away, in `voxterm-pin'.

A surviving pin would outrank focus in `voxterm--target-window', so asking for
the cursor here necessarily drops it."
  (interactive (list (read-buffer "Move voxterm cursor to buffer: " (buffer-name) t)))
  (let ((buf (get-buffer name)))
    (unless (buffer-live-p buf)
      (user-error "No live buffer named %s" name))
    (setq voxterm-pinned-buffer-name nil)
    (let ((win (voxterm--place-in-focus-window buf)))
      (unless (window-live-p win)
        (user-error "Could not display buffer %s" name))
      (select-window win)
      (voxterm--land-on-input win)
      (buffer-name (window-buffer win)))))

;;;###autoload
(defun voxterm-unpin ()
  "Clear the explicit voxterm target and resume following focus."
  (interactive)
  (setq voxterm-pinned-buffer-name nil)
  (voxterm-target-name))

;;;###autoload
(defun voxterm-target-pinned-p ()
  "Return non-nil when voxterm currently has a live explicit target pin."
  (and (voxterm--pinned-window) t))

;;;###autoload
(defun voxterm-target-name ()
  "Return the buffer a dictation would land in right now, without inserting.
Handy for checking the wiring before letting it write anywhere."
  (let* ((win (voxterm--target-window))
         (buf (and (window-live-p win) (window-buffer win))))
    (if (voxterm--writable-p buf)
        (buffer-name buf)
      (format "%s (fallback; active buffer %s not writable)"
              voxterm-fallback-buffer
              (if (buffer-live-p buf) (buffer-name buf) "none")))))

(defun voxterm--append-fallback (text submit)
  (with-current-buffer (get-buffer-create voxterm-fallback-buffer)
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    (insert text)
    (run-hooks 'voxterm-after-insert-hook)
    (if submit (voxterm--submit-here) (insert "\n")))
  (format "%s (fallback)" voxterm-fallback-buffer))

;;; Live preview of the pending buffer ---------------------------------------
;;
;; Always-listening mode buffers segments on the phone until "rocket". Showing
;; that buffer as ghost text at point in the target buffer lets the user see
;; what is about to be sent — including noise residue ("Puck. Pelley.") — from
;; the screen they are already looking at. It is an overlay, so nothing is in
;; the buffer text until `voxterm-insert' replaces it.

(defface voxterm-preview-face
  '((t :inherit shadow :slant italic))
  "Face for dictation buffered on the phone but not yet sent.")

(defvar voxterm--preview-overlay nil)

(defun voxterm--fill (text width)
  "TEXT hard-wrapped to WIDTH columns."
  (with-temp-buffer
    (insert text)
    (let ((fill-column (max 20 width)))
      (fill-region (point-min) (point-max)))
    (buffer-string)))

(defun voxterm--clear-preview ()
  (when (overlayp voxterm--preview-overlay)
    (delete-overlay voxterm--preview-overlay))
  (setq voxterm--preview-overlay nil))

;;;###autoload
(defun voxterm-preview (text)
  "Show TEXT as ghost text at point in the dictation target; empty TEXT clears.
Returns the buffer name, or nil if the target is not writable."
  (voxterm--clear-preview)
  (let* ((win (voxterm--target-window))
         (buf (and (window-live-p win) (window-buffer win))))
    (when (and (voxterm--writable-p buf)
               (not (string-empty-p (string-trim text))))
      (with-current-buffer buf
        (let* ((pos (window-point win))
               ;; Both ends advance: the REPL streams agent output at exactly
               ;; this position, and with front-advance alone the overlay
               ;; stayed behind the stream and scrolled off with the ghost
               ;; text (only a line of it visible, 2026-08-24).
               (ov (make-overlay pos pos buf t t)))
          ;; A before-string, not an after-string: the input line sits at the
          ;; bottom of the window, and redisplay only keeps the cursor row on
          ;; screen — text *after* point spilled below the edge, so only the
          ;; first line of the preview was ever visible. Hard-filled to the
          ;; window width so it lays out the same whatever the wrap settings.
          (overlay-put ov 'before-string
                       (propertize (concat "\N{U+1F399} "
                                           (voxterm--fill (string-trim text)
                                                          (- (window-body-width win) 4))
                                           " \u2026\n")
                                   'face 'voxterm-preview-face))
          (overlay-put ov 'voxterm-preview t)
          (setq voxterm--preview-overlay ov)))
      (buffer-name buf))))

;;;###autoload
(defcustom voxterm-dictation-marker "🗣 "
  "String prepended to the first dictated chunk of a turn, or nil for none.
Joe dictates and types into the same REPL buffers, and nothing downstream
could tell the two apart: the recorded turn looked identical either way.
The marker makes the surface visible in the buffer and, because it is
inserted before submission, it survives into the evidence record."
  :type '(choice (const :tag "None" nil) string)
  :group 'voxterm)

(defun voxterm--input-empty-p ()
  "Non-nil when the REPL's input region holds nothing but whitespace.
Dictation arrives in chunks; the marker belongs on the first one only."
  (and (boundp 'agent-chat--input-start)
       (markerp agent-chat--input-start)
       (marker-position agent-chat--input-start)
       (string-blank-p (buffer-substring-no-properties
                        (marker-position agent-chat--input-start)
                        (point-max)))))

;; Each dictated chunk is transcribed on its own, so whisper closes each one
;; with a full stop and opens the next with a capital -- the pause for breath
;; becomes a sentence break.  `soften_punctuation' in server.py only sees one
;; chunk at a time, so the break at the join has to be removed here, where the
;; chunks meet.  The final stop of the last chunk survives.

(defcustom voxterm-join-chunks t
  "When non-nil, a dictated chunk that continues the previous one joins it.
The previous chunk's final full stop is removed and the new chunk's first
word lowered, so a turn spoken with pauses reads as one run of words."
  :type 'boolean :group 'voxterm)

(defcustom voxterm-keep-caps
  '("I" "I'm" "I'll" "I've" "I'd" "Claude" "Codex" "Opus" "Sonnet" "Haiku"
    "Fable" "Zai" "GLM" "Kimi" "Emacs" "Lean" "Joe" "Rob" "Clojure" "Elisp"
    "English" "Chinese")
  "Words whose capital survives when a chunk is joined to the previous one."
  :type '(repeat string) :group 'voxterm)

(defvar voxterm--last-chunk-end nil
  "Marker at the end of the last dictated chunk, while that turn is open.")

(defun voxterm--continues-chunk-p ()
  "Non-nil when point is where the last dictated chunk ended."
  (and voxterm--last-chunk-end
       (eq (marker-buffer voxterm--last-chunk-end) (current-buffer))
       (= (point) voxterm--last-chunk-end)))

(defun voxterm--lower-first-word (text)
  "Lower TEXT's first letter unless its first word is in `voxterm-keep-caps'."
  (if (and (string-match "\\`\\([[:alpha:]']+\\)" text)
           (not (member (match-string 1 text) voxterm-keep-caps))
           (let ((case-fold-search nil))
             (string-match-p "\\`[[:upper:]][^[:upper:]]*\\'" (match-string 1 text))))
      (concat (downcase (substring text 0 1)) (substring text 1))
    text))

(defun voxterm--join-chunk (text)
  "Join TEXT to the dictated chunk that ends at point.
Removes one full stop before point (not an ellipsis) and lowers TEXT's first
word.  Returns TEXT, possibly lowered."
  (if (and (eq (char-before) ?.)
           (not (eq (char-before (1- (point))) ?.)))
      (progn (delete-char -1) (voxterm--lower-first-word text))
    text))

(defun voxterm-insert (text &optional submit)
  "Insert TEXT at point in the active buffer, or append to the fallback buffer.
With SUBMIT non-nil, then run RET's binding there — for `claude-repl-mode'
that is `claude-repl-send-input', so dictation actually sends.
Returns a description of where the text went."
  (voxterm--clear-preview)
  (let* ((win (voxterm--target-window))
         (buf (and (window-live-p win) (window-buffer win))))
    (if (not (voxterm--writable-p buf))
        (voxterm--append-fallback text submit)
      (let ((sent (with-selected-window win
                    ;; A REPL takes dictation at its input line, never at point.
                    ;; Point drifts: scrolling back to read the transcript leaves
                    ;; it mid-buffer, and the unpinned path never landed on the
                    ;; prompt at all.  Inserting there put the sentence into the
                    ;; transcript while `agent-chat-send-input' sent the (empty)
                    ;; input region instead.  An ordinary buffer still takes text
                    ;; at point — dictating prose into a file means dictating it
                    ;; where you are.
                    (when (voxterm--repl-prompt-p)
                      (voxterm--follow-speech (buffer-name))
                      (goto-char (point-max))
                      (when (and voxterm-dictation-marker
                                 (voxterm--input-empty-p))
                        (insert voxterm-dictation-marker)))
                    (when (and voxterm-join-chunks (voxterm--continues-chunk-p))
                      (setq text (voxterm--join-chunk text)))
                    (when (and voxterm-space-before
                               (not (bolp))
                               (not (memq (char-before) '(?\s ?\t ?\( ?\[ ?\" ?'))))
                      (insert " "))
                    (insert text)
                    (setq voxterm--last-chunk-end (point-marker))
                    (run-hooks 'voxterm-after-insert-hook)
                    (when submit
                      (setq voxterm--last-chunk-end nil)
                      (voxterm--submit-here)))))
        (if sent
            (format "%s (%s)" (buffer-name buf) sent)
          (buffer-name buf))))))

;;; Speaking the agent's first paragraph ------------------------------------
;;
;; The first paragraph of a streamed reply is the agent's orientation for the
;; turn. Speaking it needs no cooperation from the agent and no surface
;; contract: paragraph breaks are a boundary that already exists. The audio is
;; a pure duplicate of the buffer, so every failure here degrades to silence.

(defcustom voxterm-port 8081
  "Port the voxterm server listens on."
  :type 'integer :group 'voxterm)

(defun voxterm-toggle-microphone ()
  "Toggle VoxTerm's browser microphone through the local server."
  (interactive)
  (ignore-errors
    (let ((url-request-method "POST")
          (url-request-extra-headers '(("Content-Type" . "application/json")))
          (url-request-data "{}"))
      (url-retrieve (format "http://127.0.0.1:%d/mic-toggle" voxterm-port)
                    (lambda (_status) (ignore-errors (kill-buffer (current-buffer))))
                    nil t t)))
  (message "VoxTerm microphone toggle requested"))

(defcustom voxterm-microphone-key "<f5>"
  "Global key used to toggle VoxTerm's browser microphone.
F5, not <prior>, since Joe 2026-11-19: <prior>/<next> step through version
layers in the Arxana incubator form."
  :type 'string :group 'voxterm)

(defvar voxterm-microphone-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd voxterm-microphone-key) #'voxterm-toggle-microphone)
    map)
  "Keymap for `voxterm-microphone-mode'.")

(define-minor-mode voxterm-microphone-mode
  "Make the VoxTerm microphone key available ahead of scrolling minor modes."
  :global t
  :group 'voxterm
  :keymap voxterm-microphone-mode-map)

(voxterm-microphone-mode 1)

(defcustom voxterm-speak-stream t
  "When non-nil, send the first paragraph of each streamed reply to voxterm.
On by default: after an Emacs restart Voxterm should retain its ordinary
spoken-reply capability rather than silently reverting to text only.
Toggle with \\[voxterm-toggle-speaking]."
  :type 'boolean :group 'voxterm)

(defcustom voxterm-speak-only-buffer nil
  "When a string, speak streamed replies only in the buffer of that name.
nil speaks every agent buffer that streams, which in a busy daemon means
every seat's replies at once.  Set it to one conversation, e.g.
\"*claude-repl:claude-17*\", to talk with that agent alone.  The symbol
`cursor' speaks the buffer that is voxterm's target (where the cursor is,
or the pinned buffer) when the reply starts streaming; see
`voxterm-voice-conversation'."
  :type '(choice (const :tag "Every buffer" nil)
                 (const :tag "The buffer at the cursor" cursor)
                 string)
  :group 'voxterm)

(defcustom voxterm-gist-only nil
  "When non-nil, speak only a turn's Gist line, wherever it appears.
The default speaks the first paragraph (or the Gist if it comes first) as
soon as it is ready, which is right for a turn-start signal.  An agent that
works first and writes its Gist after its tool calls (2026-09-27: talking
through decisions) had its narration spoken instead, and the Gist never.
In gist-only mode narration and tool lines are never spoken; the first
complete Gist line in the turn is.  A turn that ends without one has its
opening paragraphs spoken instead, as in the default mode, but only at the
end, since until then a Gist may still arrive."
  :type 'boolean :group 'voxterm)

(defvar-local voxterm--stream-here 'unset
  "Whether this turn is spoken, decided at its first streamed text.
In `cursor' mode the answer must not change when the cursor moves away
while the agent is still working: the turn belongs to the buffer that was
the target when it started.")

(defun voxterm--speak-here-p ()
  "Non-nil when the current buffer's replies should be spoken."
  (cond
   ((null voxterm-speak-only-buffer) t)
   ((eq voxterm-speak-only-buffer 'cursor)
    (when (eq voxterm--stream-here 'unset)
      (setq voxterm--stream-here
            (equal (buffer-name) (ignore-errors (voxterm-target-name)))))
    voxterm--stream-here)
   (t (equal (buffer-name) voxterm-speak-only-buffer))))

(defvar-local voxterm--stream-acc ""
  "Text streamed so far in the current turn, until a paragraph is sent.")
(defvar-local voxterm--stream-tail ""
  "Prose streamed since the turn's last tool line, for gist-only mode.
A turn with no Gist falls back to this, not to the turn's opening: an
agent that works before it writes (claude-16, 2026-10-29) streams stray
prose between its tools, and the opening paragraphs were those strays
\(subagent chatter, bug-number lists) rather than its reply.")
(defvar-local voxterm--stream-sent nil
  "Non-nil once this turn's paragraph has been queued.")
(defvar-local voxterm--stream-start nil
  "When the current turn began streaming, for measuring time-to-first-speech.")

(defun voxterm--post-say (text &optional elapsed-ms kind)
  "Queue TEXT for speech. Fire-and-forget; never signals."
  (ignore-errors
    (let ((url-request-method "POST")
          (url-request-extra-headers '(("Content-Type" . "application/json")))
          (url-request-data
           (encode-coding-string
            (json-serialize `(:text ,text
                              :elapsed_ms ,(or elapsed-ms 0)
                              :kind ,(or kind "paragraph")))
            'utf-8)))
      (url-retrieve (format "http://127.0.0.1:%d/say" voxterm-port)
                    (lambda (_status) (ignore-errors (kill-buffer (current-buffer))))
                    nil t t))))

(defcustom voxterm-min-chars 120
  "Keep adding paragraphs until the spoken text reaches this many characters.
One turn in four opens with a paragraph under 100 characters — about six
seconds of speech — too thin to be worth hearing on its own.  Measured
over recent transcripts the median opener is 145 characters, so 120 pads
the thin quarter while leaving a typical turn to send on its own; raising
this much above the median makes ordinary turns wait for a second
paragraph that may never come.

Waiting is cheap either way: a tool line or the end of the stream flushes
whatever has accumulated."
  :type 'integer :group 'voxterm)

(defcustom voxterm-max-paragraphs 3
  "Never speak more than this many paragraphs, however short they are."
  :type 'integer :group 'voxterm)

(defconst voxterm--mark-gist-re
  "^[ \t]*㊥[ \t]*\\(?:([^)\n]*)[ \t]*\\)?\\(\\(?:.\\|\n[ \t]*[^ \t\n]\\)+?\\)[ \t]*\n[ \t]*\n"
  "A Gist paragraph in the reply proforma of futon3c/CLAUDE.md (2026-09-30):
it opens with ㊥ and an optional bracketed target, e.g. ㊥ (\"what Joe
said\") text.  The paragraph is spoken without the mark or the bracket.  It
is complete only when a blank line closes it.")

(defconst voxterm--gist-re "^[ \t]*Gist:[ \t]*\\(.+?\\)[ \t]*\n"
  "A turn's spoken opening line, per the Gist convention in futon3c/CLAUDE.md.
When an agent follows it there is nothing to infer: this line is the spoken
part, full stop.  Everything below is the fallback for agents that don't.

The trailing newline is load-bearing twice over: it proves the line has
finished streaming, and it stands in for `$', which in an Emacs regexp is an
anchor only at the very end of the pattern — elsewhere it is a literal
dollar sign, so `[ \\t]*$\\n' silently matches nothing.")

(defun voxterm--gist (acc)
  "The Gist line, or ㊥ Gist paragraph, from ACC once it is complete, else nil."
  (cond
   ((string-match voxterm--gist-re acc) (match-string 1 acc))
   ((string-match voxterm--mark-gist-re acc)
    (replace-regexp-in-string "[ \t]*\n[ \t]*" " " (match-string 1 acc)))))

(defun voxterm--collect (acc force)
  "Text to speak from ACC, or nil to keep waiting.
Only paragraphs closed by a blank line count — the trailing one may still
be streaming.  FORCE means the turn has moved on (a tool call started, or
the stream ended), so send whatever is in hand."
  ;; A gist short-circuits everything: no minimum length, no paragraph
  ;; accumulation, no waiting for a tool line to force a flush.
  (or (voxterm--gist acc)
      (voxterm--collect-paragraphs acc force)))

(defun voxterm--collect-paragraphs (acc force)
  "Fallback for turns with no Gist line: accumulate whole paragraphs."
  (let* ((ends-blank (string-match-p "\n[ \t]*\n[ \t]*\\'" acc))
         (paras (split-string acc "\n[ \t]*\n" t "[ \t\n]+"))
         (complete (if (or ends-blank force) paras (butlast paras)))
         (out "") (n 0) (enough nil))
    (catch 'done
      (dolist (p complete)
        (setq out (string-trim (concat out " " p))
              n (1+ n))
        (when (or (>= (length out) voxterm-min-chars)
                  (>= n voxterm-max-paragraphs))
          (setq enough t)
          (throw 'done nil))))
    (when (and (not (string-empty-p out))
               (or force enough)
               (string-match-p "[[:alpha:]]" out))
      out)))

(defun voxterm--flush (&optional force)
  "Send accumulated prose if it is ready, or if FORCE."
  (unless voxterm--stream-sent
    (let ((out (voxterm--collect voxterm--stream-acc force)))
      (when out
        (setq voxterm--stream-sent t)
        ;; Time from the turn's first streamed token to speech. The open
        ;; question is whether a worker's Gist beats the separate fast model;
        ;; thinking precedes text, so this is the number that decides it.
        (voxterm--post-say
         out
         (and voxterm--stream-start
              (round (* 1000 (float-time (time-since voxterm--stream-start)))))
         (if (voxterm--gist voxterm--stream-acc) "gist" "paragraph"))))))

(defun voxterm--tool-line-p (text)
  "Non-nil if TEXT is claude-repl tool progress rather than agent prose.
Tool events arrive through the same `agent-chat-stream-text' call
\(claude-repl.el:1044\) and carry no distinguishing face — the tool styling
is applied afterwards as an overlay — so they can only be recognised by
shape.  Each event opens with \"[Name] preview\", per
`claude-repl--format-tool-detail'.  Only the opening line is tested: a
multi-line command (a heredoc, a second shell line) continues on lines
with no bracket, and requiring one on every line spoke the command as
prose (\"import json, os ...\", claude-16, 2026-10-29)."
  (string-match-p "\\`[ \t\n]*\\[[A-Za-z][A-Za-z0-9_:-]*\\][ \t\n]" text))

(defun voxterm--stream-advice (text &rest _)
  "Accumulate streamed TEXT and speak once enough prose has arrived."
  (when (and voxterm-speak-stream (voxterm--speak-here-p)
             (stringp text) (not voxterm--stream-sent))
    (unless voxterm--stream-start (setq voxterm--stream-start (current-time)))
    (cond
     (voxterm-gist-only
      (if (voxterm--tool-line-p text)
          ;; The tool line is not spoken, but it carried the line break
          ;; between two prose blocks.  Keep one, or "...kind:" and a
          ;; following "Gist: ..." glue together and the line-anchored
          ;; match never sees the Gist (P3's Gist was lost this way).
          (setq voxterm--stream-acc (concat voxterm--stream-acc "\n")
                voxterm--stream-tail "")
        (setq voxterm--stream-acc (concat voxterm--stream-acc text)
              voxterm--stream-tail (concat voxterm--stream-tail text))
        (voxterm--send-gist voxterm--stream-acc)))
     ((voxterm--tool-line-p text)
        ;; A tool line means the agent has stopped writing prose and started
        ;; working. Say what we have rather than waiting for a paragraph that
        ;; may never come.
      (voxterm--flush t))
     (t
      (setq voxterm--stream-acc (concat voxterm--stream-acc text))
      (voxterm--flush)))))

(defun voxterm--send-gist (acc)
  "Speak the Gist line in ACC once it is complete; return non-nil if sent."
  (let ((g (voxterm--gist acc)))
    (when g
      (setq voxterm--stream-sent t)
      (voxterm--post-say
       g (and voxterm--stream-start
              (round (* 1000 (float-time (time-since voxterm--stream-start)))))
       "gist"))))

(defun voxterm--stream-end-advice (&rest _)
  "Flush whatever is left, then reset for the next turn."
  (when (and voxterm-speak-stream (voxterm--speak-here-p))
    (if voxterm-gist-only
        ;; A Gist that is the stream's very last line, or a ㊥ paragraph
        ;; that is its last paragraph, has no closing blank line yet.
        ;; A turn with no Gist at all falls back to the opening paragraphs
        ;; of the prose after its last tool line, which is its reply
        ;; (Joe, 2026-10-29; see `voxterm--stream-tail').
        (unless (or voxterm--stream-sent
                    (voxterm--send-gist (concat voxterm--stream-acc "\n\n")))
          (let ((out (voxterm--collect-paragraphs
                      (concat voxterm--stream-tail "\n\n") t)))
            (when out
              (setq voxterm--stream-sent t)
              (voxterm--post-say
               out (and voxterm--stream-start
                        (round (* 1000 (float-time
                                        (time-since voxterm--stream-start)))))
               "paragraph"))))
      (voxterm--flush t)))
  (setq voxterm--stream-acc "" voxterm--stream-tail "" voxterm--stream-sent nil
        voxterm--stream-start nil voxterm--stream-here 'unset))

;;;###autoload
(defun voxterm-context (&optional chars)
  "Return the last CHARS of the conversation buffer, base64 encoded.
Base64 because the text comes back through `emacsclient -e', where a
multi-line propertised string is painful to parse reliably.  Text
properties are dropped; the caller only wants the words."
  (let* ((chars (or chars 6000))
         (win (voxterm--target-window))
         (buf (and (window-live-p win) (window-buffer win))))
    (if (not (buffer-live-p buf))
        ""
      (with-current-buffer buf
        (base64-encode-string
         (encode-coding-string
          (buffer-substring-no-properties (max (point-min) (- (point-max) chars))
                                          (point-max))
          'utf-8)
         t)))))

;;;###autoload
(defun voxterm--sync-speaking-advice ()
  "Make the stream advice agree with `voxterm-speak-stream'.
Safe to call repeatedly, including after hot reloads."
  (if voxterm-speak-stream
      (progn
        (unless (advice-member-p #'voxterm--stream-advice
                                 'agent-chat-stream-text)
          (advice-add 'agent-chat-stream-text :before #'voxterm--stream-advice))
        (unless (advice-member-p #'voxterm--stream-end-advice
                                 'agent-chat-end-streaming-message)
          (advice-add 'agent-chat-end-streaming-message :after
                      #'voxterm--stream-end-advice)))
    (advice-remove 'agent-chat-stream-text #'voxterm--stream-advice)
    (advice-remove 'agent-chat-end-streaming-message
                   #'voxterm--stream-end-advice)))

;;;###autoload
(defun voxterm-toggle-speaking ()
  "Toggle speaking the first paragraph of streamed agent replies."
  (interactive)
  (setq voxterm-speak-stream (not voxterm-speak-stream))
  (voxterm--sync-speaking-advice)
  (if voxterm-speak-stream
      (message "voxterm: speaking agent replies")
    (message "voxterm: silent")))

;;;###autoload
(defun voxterm-voice-conversation (&optional on)
  "Talk with the agent at the cursor: speak only the Gist of its replies.
With ON non-nil (interactively, toggle), switch speech on, speak only the
buffer that is voxterm's target when a reply starts, and only its Gist
(`Gist:' line or ㊥ paragraph).  With ON nil, switch speech off.  This is
what the voxterm page's \"voice conversation\" toggle calls.  Returns
`voxterm-speech-state'."
  (interactive (list (not (and voxterm-speak-stream
                               (eq voxterm-speak-only-buffer 'cursor)))))
  (if on
      (setq voxterm-speak-only-buffer 'cursor voxterm-gist-only t)
    (setq voxterm-speak-only-buffer nil voxterm-gist-only nil))
  (unless (eq (and voxterm-speak-stream t) (and on t))
    (voxterm-toggle-speaking))
  (voxterm-speech-state))

;; The mic: one agent's replies are spoken and every other buffer stays silent,
;; wherever the cursor goes.  Joe, 2026-12-12: "a microphone that I can toggle on
;; so that all the other agents aren't talking and overtaking this conversation".
;; The voice conversation follows the cursor; the mic stays with one buffer.
(defvar voxterm--before-mic nil
  "What was spoken before an agent was given the mic, to restore on release.
A list (SPEAK-STREAM ONLY-BUFFER GIST-ONLY), or nil when nobody holds the mic.")

;;;###autoload
(defun voxterm-give-mic (&optional buffer-name)
  "Speak only BUFFER-NAME's replies (their Gist); with nil, take the mic back.
Taking it back restores what was being spoken before it was given.  Giving
it to a second buffer moves it; the settings to restore stay the first
ones.  Signals when BUFFER-NAME is not a live buffer, changing nothing.
Returns `voxterm-speech-state'."
  (interactive
   (list (unless (stringp voxterm-speak-only-buffer) (buffer-name))))
  (cond
   (buffer-name
    (unless (get-buffer buffer-name)
      (error "voxterm: no buffer %s to give the mic to" buffer-name))
    (unless voxterm--before-mic
      (setq voxterm--before-mic
            (list voxterm-speak-stream voxterm-speak-only-buffer voxterm-gist-only)))
    (setq voxterm-speak-only-buffer buffer-name voxterm-gist-only t)
    (unless voxterm-speak-stream (voxterm-toggle-speaking)))
   (voxterm--before-mic
    (pcase-let ((`(,stream ,only ,gist) voxterm--before-mic))
      (setq voxterm-speak-only-buffer only voxterm-gist-only gist
            voxterm--before-mic nil)
      (unless (eq (and voxterm-speak-stream t) (and stream t))
        (voxterm-toggle-speaking))))
   ((stringp voxterm-speak-only-buffer)
    ;; Set by hand, with nothing recorded to go back to: every buffer speaks.
    (setq voxterm-speak-only-buffer nil)))
  (when (called-interactively-p 'interactive)
    (message (if (stringp voxterm-speak-only-buffer)
                 (format "voxterm: %s has the mic" voxterm-speak-only-buffer)
               "voxterm: nobody has the mic")))
  (voxterm-speech-state))

(defun voxterm-speech-state ()
  "Plist describing what voxterm speaks, for the page's toggle."
  (list :speaking (and voxterm-speak-stream t)
        :conversation (and voxterm-speak-stream
                           (eq voxterm-speak-only-buffer 'cursor) t)
        :only (and (stringp voxterm-speak-only-buffer) voxterm-speak-only-buffer)
        :gist-only (and voxterm-gist-only t)
        :target (ignore-errors (voxterm-target-name))))

;; Loading this file is the startup boundary: install the default-on stream
;; hooks here, not only after an interactive toggle.
(voxterm--sync-speaking-advice)

(provide 'voxterm)
;;; voxterm.el ends here
