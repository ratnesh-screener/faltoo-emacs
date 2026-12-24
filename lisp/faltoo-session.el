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

(declare-function faltoo-chat-refresh "faltoo-chat")

(defun faltoo-choose-connector (connector)
  "Use CONNECTOR for the current workspace, also after restarts."
  (interactive (let ((current (faltoo-connector (faltoo-workspace))))
                 (list (car (faltoo-session-pick "Connector: " faltoo-connectors #'cdr
                                                 (lambda (connector) (and (eq (car connector) current)
                                                                          "  current")))))))
  (let ((workspace (faltoo-workspace)))
    ;; The running answer belongs to the old connector.
    (when (faltoo-workspace-submitting-p workspace)
      (user-error "Wait for the running answer to finish"))
    ;; The model picked belongs to the CLI left.
    (unless (eq connector (faltoo-connector workspace))
      (faltoo-set-workspace-setting workspace 'model nil))
    (faltoo-set-workspace-setting workspace 'connector connector)
    (faltoo-chat-refresh workspace)))

(declare-function faltoo-comments-count "faltoo-comments")

(defun faltoo-link-repo (repo)
  "Link REPO to the current workspace's session, or unlink it when linked.
Ask, comments, and answers' reloads then treat its files as the workspace's;
Git commands keep to REPO. Its own session waits until it is unlinked."
  (interactive
   (list (or (when-let* ((linked (faltoo-linked-repos (faltoo-workspace))))
               ;; The last item, nil, asks for a folder.
               (faltoo-session-pick "Link or unlink: " (append linked '(nil))
                                    (lambda (repo) (if repo (abbreviate-file-name repo) "Another folder…"))
                                    (lambda (repo) (and repo "  linked"))))
             (read-directory-name "Link repository: " (file-name-parent-directory (faltoo-workspace)) nil t))))
  (let* ((workspace (faltoo-workspace))
         (repo (let ((default-directory (file-name-as-directory repo))) (faltoo-git-root)))
         (unlink (equal (faltoo-workspace-setting repo 'linked-to) workspace)))
    (unless unlink
      (when (equal repo workspace)
        (user-error "This session already works in %s" (abbreviate-file-name repo)))
      ;; Links are one level deep; files linked to REPO would lose this session.
      (when (faltoo-linked-repos repo)
        (user-error "Unlink the repositories linked to %s first" (abbreviate-file-name repo)))
      ;; Its comments belong to its own session, out of reach once linked.
      (when (> (faltoo-comments-count repo) 0)
        (user-error "Submit or delete the comments pending in %s first" (abbreviate-file-name repo))))
    (faltoo-set-workspace-setting repo 'linked-to (and (not unlink) workspace))
    (force-mode-line-update t)
    (message "%s %s %s" (abbreviate-file-name repo) (if unlink "unlinked from" "linked to")
             (abbreviate-file-name workspace))))

(defun faltoo-run-session-command ()
  "Run one of the workspace connector's commands."
  (interactive)
  (let ((workspace (faltoo-workspace)))
    (call-interactively
     (cdr (faltoo-session-pick
           "Command: " (or (faltoo-connector-commands (faltoo-connector workspace) workspace)
                           (user-error "%s has no commands" (faltoo-connector workspace)))
           #'car
           ;; Described in the annotation, so typing matches names only.
           (lambda (command)
             (concat "  " (car (split-string (or (documentation (cdr command)) "") "\n"))))
           #'ignore)))))

;; Keys for commands each connector implements its own way.

(defun faltoo--run-command (name)
  "Run the workspace connector's command NAME."
  (let ((workspace (faltoo-workspace)))
    (call-interactively
     (or (cdr (assoc name (faltoo-connector-commands (faltoo-connector workspace) workspace)))
         (user-error "%s has no %s command" (faltoo-connector workspace) name)))))

(defun faltoo-subagent ()
  "Run the workspace connector's /agents command."
  (interactive)
  (faltoo--run-command "/agents"))

(defun faltoo-restart ()
  "Run the workspace connector's /restart command."
  (interactive)
  (faltoo--run-command "/restart"))

(provide 'faltoo-session)
;;; faltoo-session.el ends here
