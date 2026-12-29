;;; voxterm-keys.el --- s-h: a transient listing the Super and Hyper keys  -*- lexical-binding: t -*-

;; Joe, 2026-12-28: "a lizard h command that brings up a transient with all
;; shortcodes for both s- and H- explained and annotated accordingly".
;;
;; s-h (or "lizard h", "lizard help") opens it.  Both columns are read
;; from the live tables each time, so a key or code added later shows up
;; without editing this file:
;;
;;   Super / lizard   `voxterm-commands-super-keys' and s-0..s-9, as bound
;;                      in `global-map'.  Press the key (without Super) to run it.
;;   Hyper / joystick     the Mojira shortcodes (futon4/dev/mojira-codes.json,
;;                      the ~/code allowlist, the open agent REPLs), one row
;;                      per first character.  Press H-<char> to open ※ with
;;                      it typed, exactly as H-<char> does outside.

;;; Code:

(require 'transient)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(declare-function voxterm-commands-super-keys "voxterm-commands")
(defvar mojira-agent-kinds)
(defvar mojira-agent-modals)
(defvar mojira-kinds)
(defvar mojira-shortcodes)
(declare-function mojira--load-table "mojira-dispatch")
(declare-function mojira--repos "mojira-dispatch")
(declare-function mojira--agents "mojira-dispatch")
(declare-function mojira--table "mojira-dispatch")
(declare-function mojira-dispatch-hyper "mojira-dispatch")
(declare-function mojira-help "mojira-dispatch")

(defun voxterm-keys--describe (cmd)
  "A short description of CMD: what it inserts, or its first doc line."
  (let ((printed (format "%S" cmd)))
    (cond
     ((string-match "(insert \"\\([^\"]+\\)\")" printed)
      (format "insert %s" (match-string 1 printed)))
     ((and (symbolp cmd) (documentation cmd))
      (format "%s: %s" cmd (car (split-string (documentation cmd) "\n"))))
     ((symbolp cmd) (symbol-name cmd))
     (t "a lambda"))))

(defun voxterm-keys-super ()
  "Run what s-<the key just pressed> is bound to in `global-map'."
  (interactive)
  (let* ((key (concat "s-" (char-to-string last-command-event)))
         (cmd (lookup-key global-map (kbd key))))
    (if (commandp cmd)
        (if (fboundp 'voxterm-commands-call-at-input)
            (voxterm-commands-call-at-input cmd)
          (call-interactively cmd))
      (user-error "%s is not bound" key))))

(defun voxterm-keys--super-children (_)
  (transient-parse-suffixes
   'voxterm-keys
   (let (specs)
     (dolist (key (append (and (fboundp 'voxterm-commands-super-keys)
                                       (mapcar #'car (voxterm-commands-super-keys)))
                          (mapcar #'char-to-string (string-to-list "1234567890"))))
       (let ((cmd (lookup-key global-map (kbd (concat "s-" key)))))
         (when (and (commandp cmd) (not (equal key "h")))
           (push (list key (format "s-%s  %s" key (voxterm-keys--describe cmd))
                       #'voxterm-keys-super)
                 specs))))
     (nreverse specs))))

(defun voxterm-keys--table-labels (field)
  "Alist (KEY . LABEL) for FIELD of the shared Mojira table."
  (when (fboundp 'mojira--table)
    (mapcar (lambda (e) (cons (alist-get 'code e) (alist-get 'label e)))
            (alist-get field (mojira--table)))))

(defun voxterm-keys--hyper-rows ()
  "Alist (FIRST-CHAR . DESCRIPTIONS) for the Mojira codes, in display order."
  (mojira--load-table)
  (let ((rows nil)
        (open (mojira--agents)))
    (cl-flet ((add (char text)
                (let ((cell (assoc char rows)))
                  (if cell (setcdr cell (append (cdr cell) (list text)))
                    (setq rows (append rows (list (list char text))))))))
      (dolist (k mojira-agent-kinds)
        (let ((nums (sort (seq-keep (lambda (a)
                                      (and (string-match (format "\\`%s \\([0-9]+\\)\\'" (car k)) (car a))
                                           (string-to-number (match-string 1 (car a)))))
                                    open)
                          #'<)))
          (add (car k) (format "%s N  %s REPL N; %s l  last %s  (open: %s)"
                               (car k) (cdr k) (car k) (cdr k)
                               (if nums (mapconcat #'number-to-string nums " ") "none")))))
      (dolist (c (voxterm-keys--table-labels 'codes))
        (add (substring (car c) 0 1)
             (format "%s  %s%s" (car c) (cdr c)
                     (if (assoc (car c) mojira-shortcodes)
                         (if (string-match-p "code-server Mojira only"
                                             (format "%S" (cdr (assoc (car c) mojira-shortcodes))))
                             "  [code-server only]" "")
                       ""))))
      (let ((repos (sort (seq-remove (lambda (r) (string-prefix-p "r " (car r))) (mojira--repos))
                         (lambda (a b) (string< (car a) (car b))))))
        (dolist (r repos)
          (add (substring (car r) 0 1) (format "%s  %s" (car r) (cdr r)))))
      (add "r" "r <name>  any other repo on the ~/code allowlist")
      (add "l" "l  the last buffer")
      (add "?" "?  every code, in a help buffer"))
    (sort rows (lambda (a b)
                 (let ((da (string-match-p "\\`[0-9]" (car a)))
                       (db (string-match-p "\\`[0-9]" (car b))))
                   (if (eq (and da t) (and db t)) (string< (car a) (car b)) db))))))

(defun voxterm-keys-hyper ()
  "Open ※ with the character of the H- key just pressed typed."
  (interactive)
  (if (eq (logand last-command-event (1- (ash 1 22))) ??)
      (mojira-help)
    (mojira-dispatch-hyper)))

(defun voxterm-keys--hyper-children (_)
  (if (not (fboundp 'mojira-dispatch-hyper))
      (transient-parse-suffixes
       'voxterm-keys '(("H-?" "mojira-dispatch.el is not loaded" ignore)))
    (transient-parse-suffixes
     'voxterm-keys
     (mapcar (lambda (row)
               (list (concat "H-" (car row))
                     (string-join (cdr row) " · ")
                     #'voxterm-keys-hyper))
             (voxterm-keys--hyper-rows)))))

(defun voxterm-keys--kinds-line ()
  (concat "after a repo:  "
          (mapconcat (lambda (k) (format "%s %s" (car k) (cadr k)))
                     (bound-and-true-p mojira-kinds) " · ")
          " · l the last file there      e.g. H-6 d  (joystick six docs)"))

;;;###autoload (autoload 'voxterm-keys "voxterm-keys" nil t)
(transient-define-prefix voxterm-keys ()
  "The Super (lizard) and Hyper (joystick, ※) keys, read from their live tables."
  [:description
   (lambda () "Super = lizard <key>: press the key here to run it")
   :class transient-column
   :setup-children voxterm-keys--super-children]
  [:description
   (lambda () (concat "Hyper = joystick <code> = ※ <code>: press H-<char> to start the code\n"
                      (voxterm-keys--kinds-line)))
   :class transient-column
   :setup-children voxterm-keys--hyper-children])

(provide 'voxterm-keys)
;;; voxterm-keys.el ends here
