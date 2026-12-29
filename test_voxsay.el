;;; test_voxsay.el --- checks for voxsay.el  -*- lexical-binding: t -*-
;; Run: emacs -Q --batch -l test_voxsay.el   (exits nonzero on failure)
;; No phone and no sound: espeak-ng and voxplay are replaced by shell scripts
;; that record how they were called.
(load (expand-file-name "voxsay.el" (file-name-directory (or load-file-name buffer-file-name))) nil t)
(require 'cl-lib)
(defvar voxmic-url)
(defvar failures 0)
(defun check (name got want)
  (unless (equal got want) (setq failures (1+ failures)))
  (princ (format "%s %s: %S%s\n" (if (equal got want) "PASS" "FAIL") name got
                 (if (equal got want) "" (format " (want %S)" want)))))
(defun wait-until (pred)
  (let ((n 0)) (while (and (not (funcall pred)) (< n 100))
                 (accept-process-output nil 0.05) (setq n (1+ n)))))
(defun slurp (file) (if (file-exists-p file)
                        (with-temp-buffer (insert-file-contents file) (buffer-string)) ""))

(let* ((dir (make-temp-file "voxsay-test" t))
       (temporary-file-directory (file-name-as-directory dir))
       (log (expand-file-name "calls" dir))
       (espeak (expand-file-name "espeak" dir))
       (player (expand-file-name "player" dir))
       (slow (expand-file-name "slow-player" dir)))
  (with-temp-file espeak
    (insert "#!/bin/sh\n# args: ... -f TEXT -w WAV\nwhile [ $# -gt 0 ]; do case $1 in -f) t=$2; shift;; -w) w=$2; shift;; esac; shift; done\n"
            "printf 'espeak:%s\\n' \"$(cat \"$t\")\" >> " log "\ncp \"$t\" \"$w\"\n"))
  (with-temp-file player
    (insert "#!/bin/sh\nprintf 'play:%s\\n' \"$(cat \"$1\")\" >> " log "\n"))
  (with-temp-file slow
    (insert "#!/bin/sh\nprintf 'start\\n' >> " log "\ncat >/dev/null\nprintf 'stdin-closed\\n' >> " log "\n"))
  (dolist (f (list espeak player slow)) (set-file-modes f #o755))
  (setq voxsay-espeak espeak voxsay-espeak-args nil voxsay-player player)

  ;; A reply with text is rendered, then played, once.
  (let ((reply (make-hash-table :test 'equal)))
    (puthash "text" "gist. The phone can speak -- with a leading mark" reply)
    (voxsay--handle reply)
    (wait-until (lambda () (and (not (voxsay--speaking-p))
                                (string-match-p "play:" (slurp log)))))
    (check "rendered then played"
           (slurp log)
           "espeak:gist. The phone can speak -- with a leading mark\nplay:gist. The phone can speak -- with a leading mark\n"))

  ;; No text, or blank text: nothing happens.
  (delete-file log)
  (let ((reply (make-hash-table :test 'equal)))
    (puthash "text" nil reply) (voxsay--handle reply)
    (puthash "text" "  " reply) (voxsay--handle reply)
    (accept-process-output nil 0.2)
    (check "empty reply speaks nothing" (list (slurp log) (voxsay--speaking-p)) '("" nil)))

  ;; While one reply is being spoken, the queue is not asked.
  (setq voxsay-player slow)
  (voxsay-speak "long reply")
  (wait-until (lambda () (string-match-p "start" (slurp log))))
  (let ((asked 0) (voxmic-url "http://127.0.0.1:1/"))
    (cl-letf (((symbol-function 'url-retrieve) (lambda (&rest _) (setq asked (1+ asked)) nil)))
      (voxsay--ask)
      (check "no request while speaking" (list asked (and (voxsay--speaking-p) t)) '(0 t))
      ;; Stopping closes the player's standard input, which is how voxplay stops.
      (voxsay-stop)
      (wait-until (lambda () (string-match-p "stdin-closed" (slurp log))))
      (check "stop closes the player's input" (and (string-match-p "stdin-closed" (slurp log)) t) t)
      (check "not speaking after stop" (voxsay--speaking-p) nil)
      (setq voxsay--asking nil)
      (voxsay--ask)
      (check "asks again once quiet" asked 1)
      ;; A failed request keeps it quiet for a while.
      (setq voxsay--asking nil)
      (voxsay--failed "test")
      (voxsay--ask)
      (check "no request straight after a failure" asked 1)))
  (delete-directory dir t))
(kill-emacs (if (> failures 0) 1 0))
