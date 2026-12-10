;;; faltoo.el --- Code-first Faltoo integration -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "30.2") (posframe "1.4.4") (magit "4.0.0") (markdown-mode "2.7"))

(defconst faltoo-root (file-name-directory (or load-file-name buffer-file-name)))

(add-to-list 'load-path (expand-file-name "lisp" faltoo-root))
(add-to-list 'load-path (expand-file-name "connectors" faltoo-root))

(require 'faltoo-core)
(require 'faltoo-connector)
(require 'faltoo-ui)
(require 'faltoo-session)
(require 'faltoo-prompts)
(require 'faltoo-chat)
(require 'faltoo-queue)
(require 'faltoo-request)
(require 'faltoo-ask)
(require 'faltoo-comments)
(require 'faltoo-review)
(require 'faltoo-claude)
(require 'faltoo-agy)

(defconst faltoo-reload-files
  '("lisp/faltoo-core.el"
    "lisp/faltoo-ui.el"
    "lisp/faltoo-session.el"
    "lisp/faltoo-prompts.el"
    "lisp/faltoo-connector.el"
    "lisp/faltoo-chat.el"
    "lisp/faltoo-queue.el"
    "lisp/faltoo-request.el"
    "lisp/faltoo-ask.el"
    "lisp/faltoo-comments.el"
    "lisp/faltoo-review.el"
    "connectors/faltoo-claude.el"
    "connectors/faltoo-agy.el"
    "faltoo.el")
  "Files `faltoo-reload' loads, in dependency order, relative to `faltoo-root'.")

(defun faltoo-reload ()
  "Reload Faltoo Emacs without restarting Emacs."
  (interactive)
  (dolist (file faltoo-reload-files)
    (load-file (expand-file-name file faltoo-root)))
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
                   ("R" . faltoo-restart-daemon)
                   ("b" . faltoo-choose-connector)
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
