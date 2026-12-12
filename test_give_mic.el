;;; test_give_mic.el --- one agent holds the mic; the others are not spoken -*- lexical-binding: t -*-
;; Run: emacs -Q --batch -l voxterm.el -l test_give_mic.el
;; Joe, 2026-12-12: "a microphone that I can toggle on so that all the other
;; agents aren't talking and overtaking this conversation".
(require 'cl-lib)
(defvar agent-chat--input-start nil)
(make-variable-buffer-local 'agent-chat--input-start)
(let ((a (get-buffer-create "*claude-repl:claude-15*"))
      (b (get-buffer-create "*claude-repl:claude-11*"))
      (fails 0) (said nil))
  (dolist (buf (list a b))
    (with-current-buffer buf (setq agent-chat--input-start (point-min-marker))))
  (cl-flet ((check (label got want)
              (unless (equal got want)
                (setq fails (1+ fails))
                (message "FAIL %s: got %S want %S" label got want)))
            (turn (buf &rest chunks)
              (with-current-buffer buf
                (dolist (c chunks) (voxterm--stream-advice c))
                (voxterm--stream-end-advice))))
    (cl-letf (((symbol-function 'voxterm--post-say) (lambda (text &rest _) (push text said))))
      (delete-other-windows)
      (let ((voxterm-pinned-buffer-name nil) (voxterm--before-mic nil)
            (voxterm-speak-stream nil) (voxterm-speak-only-buffer nil)
            (voxterm-gist-only nil))
        ;; Start from the voice conversation, so release has something to restore.
        (voxterm-voice-conversation t)
        (let ((state (voxterm-give-mic "*claude-repl:claude-15*")))
          (check "given: only" (plist-get state :only) "*claude-repl:claude-15*")
          (check "given: speaking" (plist-get state :speaking) t)
          (check "given: not the cursor conversation" (plist-get state :conversation) nil))

        ;; The bad case: the cursor is in claude-11's buffer and claude-11 replies.
        (set-window-buffer (selected-window) b)
        (turn b "㊥ (status) Eleven is talking over the conversation.\n\n")
        (check "another agent is not spoken, even with the cursor in its buffer" said nil)
        (turn a "㊥ (status) Fifteen holds the mic.\n\n")
        (check "the holder is spoken while the cursor is elsewhere"
               said '("Fifteen holds the mic."))
        (setq said nil)

        ;; Moving the mic keeps the first settings as the ones to go back to.
        (voxterm-give-mic "*claude-repl:claude-11*")
        (turn a "㊥ (status) Fifteen again.\n\n")
        (check "after the mic moves, the old holder is silent" said nil)
        (turn b "㊥ (status) Eleven has it now.\n\n")
        (check "and the new holder is spoken" said '("Eleven has it now."))
        (setq said nil)

        (check "a dead buffer is refused"
               (condition-case nil (progn (voxterm-give-mic "*claude-repl:nobody*") 'given)
                 (error 'refused))
               'refused)
        (check "and the refusal moved nothing"
               voxterm-speak-only-buffer "*claude-repl:claude-11*")

        (let ((state (voxterm-give-mic nil)))
          (check "released: nobody" (plist-get state :only) nil)
          (check "released: back to the cursor conversation" (plist-get state :conversation) t)
          (check "released: nothing left to restore" voxterm--before-mic nil))

        ;; Given from silence, release goes back to silence.
        (voxterm-voice-conversation nil)
        (voxterm-give-mic "*claude-repl:claude-15*")
        (check "from silence: speaking while held" (and voxterm-speak-stream t) t)
        (voxterm-give-mic nil)
        (check "from silence: silent again on release" (and voxterm-speak-stream t) nil)
        (check "from silence: every-buffer setting restored" voxterm-speak-only-buffer nil))))
  (if (zerop fails) (message "test_give_mic: all passed")
    (kill-emacs 1)))
