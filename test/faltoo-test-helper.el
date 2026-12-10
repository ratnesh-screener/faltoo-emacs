;;; faltoo-test-helper.el --- Shared setup for Faltoo specs -*- lexical-binding: t; -*-

;; Specs run on the installed posframe, magit, and markdown-mode.

(require 'ert)
(require 'package)
(package-initialize)
(let ((root (file-name-directory (directory-file-name (file-name-directory load-file-name)))))
  (add-to-list 'load-path root)
  (add-to-list 'load-path (expand-file-name "lisp" root))
  (add-to-list 'load-path (expand-file-name "connectors" root)))
(require 'faltoo)

;; Specs never touch the saved workspace settings.
(setq faltoo-workspaces-file (make-temp-file "faltoo-workspaces")
      faltoo-workspace-settings nil)

;; Known diff colors, whatever the theme, for the review background specs.
(set-face-attribute 'magit-diff-added nil :background "#123456")
(set-face-attribute 'magit-diff-added-highlight nil :background "#246824")
(set-face-attribute 'magit-diff-file-heading-selection nil :background "#224466")
(set-face-attribute 'magit-diff-removed nil :background "#654321")

(defun faltoo-test--insert-diff (&rest args)
  "Parse the current fixture with Magit, without querying a Git repository."
  (magit-insert-section (file "sample")
    (magit-insert-heading "sample")
    (let ((start (point)))
      (insert (faltoo-test--patch nil (and (member "--cached" args) t)) "\n")
      (goto-char start)
      (while (magit-diff-wash-hunk)))))

(defun faltoo-test--with-temp-git-file (lines body &optional filename)
  "Create a temporary Git-backed FILENAME with LINES, then call BODY."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-test" t))))
         (default-directory root)
         (file (expand-file-name (or filename "sample.py") root)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" root))
          (write-region (string-join lines "\n") nil file nil 'silent)
          (find-file file)
          (cl-letf (((symbol-function 'magit--insert-diff) #'faltoo-test--insert-diff)
                    ((symbol-function 'magit-bare-repo-p) (lambda () nil))
                    ((symbol-function 'faltoo-test--patch) (lambda (&rest _) "")))
            (funcall body file root)))
      (when-let* ((review (get-buffer (faltoo-review-buffer-name file))))
        (kill-buffer review))
      (when (get-file-buffer file) (kill-buffer (get-file-buffer file)))
      (delete-directory root t))))

(defun faltoo-test--without-popup-display (body)
  "Run BODY without showing posframes."
  (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil))
            ((symbol-function 'faltoo-popup-close) (lambda () nil)))
    (funcall body)))

(defun faltoo-test--chat-buffer-name ()
  "Return the current workspace transcript buffer name."
  (faltoo-chat-buffer-name-for (faltoo-workspace)))

(defun faltoo-test--kill-chat-buffer ()
  "Kill the current workspace transcript buffer when it exists."
  (let ((name (faltoo-test--chat-buffer-name)))
    (when (get-buffer name)
      (kill-buffer name))))

(defun faltoo-test--kill-last-response-buffer (&optional workspace)
  "Kill the last-response popup buffer for WORKSPACE when it exists."
  (let ((buf (get-buffer (faltoo-last-response-buffer-name (or workspace (faltoo-workspace))))))
    (when buf (kill-buffer buf))))

(defun faltoo-test--with-two-temp-git-files (body)
  "Create two temporary Git-backed files, then call BODY with file/root pairs."
  (let* ((root-a (file-name-as-directory (file-truename (make-temp-file "faltoo-root-a" t))))
         (root-b (file-name-as-directory (file-truename (make-temp-file "faltoo-root-b" t))))
         (file-a (expand-file-name "a.py" root-a))
         (file-b (expand-file-name "b.py" root-b)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" root-a))
          (make-directory (expand-file-name ".git" root-b))
          (write-region "a = 1
" nil file-a nil 'silent)
          (write-region "b = 1
" nil file-b nil 'silent)
          (funcall body file-a root-a file-b root-b))
      (when (get-file-buffer file-a) (kill-buffer (get-file-buffer file-a)))
      (when (get-file-buffer file-b) (kill-buffer (get-file-buffer file-b)))
      (let ((buf-a (get-buffer (faltoo-chat-buffer-name-for root-a)))
            (buf-b (get-buffer (faltoo-chat-buffer-name-for root-b))))
        (when buf-a (kill-buffer buf-a))
        (when buf-b (kill-buffer buf-b)))
      (delete-directory root-a t)
      (delete-directory root-b t))))

(defun faltoo-test--stream-stub (fn)
  "Stand in for a connector's send: hand each prompt's answer to FN.
FN gets ARGS, PAYLOAD, ON-EVENT and ON-DONE, and may finish the answer at
once or keep its callbacks for later."
  (lambda (_connector workspace text on-event on-done)
    (funcall fn '("append-message") `((workspace . ,workspace) (text . ,text)) on-event on-done)))

(provide 'faltoo-test-helper)
;;; faltoo-test-helper.el ends here
