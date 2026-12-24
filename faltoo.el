;;; faltoo.el --- Code-first Faltoo integration -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "30.2") (posframe "1.4.4") (magit "4.0.0") (markdown-mode "2.7"))

(defconst faltoo-root (file-name-directory (or load-file-name buffer-file-name)))

(add-to-list 'load-path (expand-file-name "lisp" faltoo-root))
(add-to-list 'load-path (expand-file-name "connectors" faltoo-root))

(defconst faltoo-features
  '(faltoo-core faltoo-connector faltoo-ui faltoo-session faltoo-prompts faltoo-chat
    faltoo-queue faltoo-request faltoo-ask faltoo-comments faltoo-review
    faltoo-claude faltoo-agy)
  "Faltoo's modules, in dependency order.")

(mapc #'require faltoo-features)

(defun faltoo-reload ()
  "Reload Faltoo's source without restarting Emacs or its CLI processes."
  (interactive)
  (dolist (feature faltoo-features)
    (load-file (locate-library (format "%s.el" feature))))
  (load-file (expand-file-name "faltoo.el" faltoo-root))
  (message "Faltoo reloaded"))

(defvar faltoo-command-map (make-sparse-keymap)
  "Faltoo command prefix map.")

(setcdr faltoo-command-map nil)
(dolist (binding '(("a" . faltoo-ask)
                   ("l" . faltoo-show-last-response)
                   ("c" . faltoo-comment)
                   ("C" . faltoo-file-comment)
                   ("s" . faltoo-submit-review-comments)
                   ("m" . faltoo-comments-summary)
                   ("d" . faltoo-delete-current-comment)
                   ("h" . faltoo-chat)
                   ("i" . faltoo-generic-chat)
                   ("j" . faltoo-queue-open)
                   ("o" . faltoo-chat-directory)
                   ("r" . faltoo-reload)
                   ("R" . faltoo-restart)
                   ("b" . faltoo-choose-connector)
                   ("L" . faltoo-link-repo)
                   ("A" . faltoo-subagent)
                   ("q" . faltoo-request-cancel)
                   ("u" . faltoo-review-unstaged)
                   ("x" . faltoo-review-stop)
                   ("g" . faltoo-magit-status)
                   ("]" . faltoo-next-change)
                   ("[" . faltoo-prev-change)
                   ("n" . faltoo-next-comment)
                   ("p" . faltoo-queue-pause)
                   ("S" . faltoo-stage-current-file)
                   ("U" . faltoo-unstage-current-file)))
  (keymap-set faltoo-command-map (car binding) (cdr binding)))

(define-minor-mode faltoo-mode
  "Global Faltoo command keymap."
  :global t
  :group 'faltoo
  :lighter ""
  :keymap `((,(kbd "C-c f") . ,faltoo-command-map)))

(faltoo-mode 1)

(provide 'faltoo)
;;; faltoo.el ends here
