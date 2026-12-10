;;; faltoo-session.el --- The C-c / command menu and the shared picker -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'subr-x)
(require 'faltoo-core)
(require 'faltoo-connector)

(defun faltoo-session-pick (prompt items label annotation &optional duplicate)
  "Return the item of ITEMS picked by its LABEL, offered in ITEMS' order.
ANNOTATION returns an item's completion annotation. A repeated label gets
\" · \" and DUPLICATE's text for its item, so each stays selectable."
  (let* ((seen nil)
         (choices (mapcar (lambda (item)
                            (let ((name (funcall label item)))
                              (prog1 (cons (if (member name seen)
                                               (format "%s · %s" name (funcall duplicate item))
                                             name)
                                           item)
                                (push name seen))))
                          items))
         (labels (mapcar #'car choices))
         (choice (completing-read
                  prompt
                  (lambda (string pred action)
                    (if (eq action 'metadata)
                        `(metadata (display-sort-function . identity)
                                   (cycle-sort-function . identity)
                                   (annotation-function
                                    . ,(lambda (choice)
                                         (when-let* ((text (funcall annotation
                                                                    (cdr (assoc choice choices)))))
                                           (propertize text 'face 'completions-annotations)))))
                      (complete-with-action action labels string pred)))
                  nil t)))
    (cdr (assoc choice choices))))

(defun faltoo-run-session-command ()
  "Run one of the workspace connector's commands."
  (interactive)
  (let ((workspace (faltoo-active-workspace)))
    (call-interactively
     (cdr (faltoo-session-pick
           "Command: " (or (faltoo-connector-commands (faltoo-connector workspace) workspace)
                           (user-error "%s has no commands" (faltoo-connector workspace)))
           (lambda (command)
             (format "%s — %s" (car command)
                     (car (split-string (or (documentation (cdr command)) "") "\n"))))
           #'ignore)))))

(provide 'faltoo-session)
;;; faltoo-session.el ends here
