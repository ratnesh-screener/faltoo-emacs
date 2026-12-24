;;; faltoo-core.el --- Core state for Faltoo -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'subr-x)

(defgroup faltoo nil
  "Code-first Faltoo integration."
  :group 'tools)

(defvar-local faltoo-buffer-workspace nil
  "The workspace a Faltoo buffer (transcript, queue, popup) belongs to.")
(defvar faltoo-submitting-workspaces (make-hash-table :test #'equal))
(defvar faltoo-review-files nil
  "Files under review, across all repositories.")
(defvar faltoo-last-assistant-messages (make-hash-table :test #'equal))
(defvar faltoo-last-rate-limits (make-hash-table :test #'equal))
(defvar faltoo-after-reload-workspace-buffers-hook nil
  "Hook run with the workspace after Faltoo reloads source buffers.")
(defvar faltoo-last-non-git-workspace-message nil
  "Last non-Git workspace Faltoo reported as a folder fallback.")

(declare-function faltoo-linked-workspace "faltoo-connector")
(declare-function faltoo-linked-repos "faltoo-connector")

(defun faltoo-git-root ()
  "Return the current Git root, or current folder when outside Git."
  (if-let* ((root (locate-dominating-file default-directory ".git")))
      (file-truename root)
    (let ((workspace (file-truename default-directory)))
      (unless (equal faltoo-last-non-git-workspace-message workspace)
        (setq faltoo-last-non-git-workspace-message workspace)
        (message "Faltoo: no Git repository found; using current folder"))
      workspace)))

(defun faltoo-workspace ()
  "Return the workspace whose session the current buffer works with.
That is a Faltoo buffer's own, else the Git root or the workspace it is linked
to. For Git itself use the Git root: a linked repository keeps its own.
Always a true directory name, so callers compare and key by it as is."
  (or faltoo-buffer-workspace (faltoo-linked-workspace (faltoo-git-root))))

(defun faltoo-workspace-submitting-p (&optional workspace)
  "Return non-nil when WORKSPACE has a running Faltoo request."
  (gethash (or workspace (faltoo-workspace)) faltoo-submitting-workspaces))

(defun faltoo-any-submitting-p ()
  "Return non-nil when any Faltoo workspace has a running request."
  (> (hash-table-count faltoo-submitting-workspaces) 0))

(defun faltoo-set-workspace-submitting (workspace running)
  "Mark WORKSPACE as RUNNING or idle."
  (if running
      (puthash workspace t faltoo-submitting-workspaces)
    (remhash workspace faltoo-submitting-workspaces))
  ;; The mode line shows which workspaces are answering.
  (force-mode-line-update t))

(defun faltoo-relative-file (file)
  "Return FILE relative to the active workspace."
  (file-relative-name (file-truename file) (faltoo-workspace)))


(defun faltoo-current-line-range ()
  "Return full-line range for active region or current line.
The result is (BEG END START-LINE END-LINE CODE)."
  (let* ((region (use-region-p))
         (beg (if region (region-beginning) (point)))
         (end (if region (region-end) (point)))
         (line-beg (save-excursion (goto-char beg) (line-beginning-position)))
         (line-end (save-excursion (goto-char end) (line-end-position)))
         (end-line-beg (save-excursion (goto-char end) (line-beginning-position)))
         (position line-beg)
         lines)
    (save-excursion
      (while (<= position line-end)
        (goto-char position)
        (let ((row-end (min line-end (line-end-position))))
          (push (concat (pcase (get-text-property position 'faltoo-review-line-type)
                          ('insert "+")
                          ('delete "-")
                          (_ ""))
                        (buffer-substring-no-properties position row-end))
                lines)
          (setq position (if (= row-end line-end)
                             (1+ line-end)
                           (line-beginning-position 2))))))
    (list line-beg line-end
          (or (get-text-property line-beg 'faltoo-review-file-line)
              (and (= line-beg (point-max))
                   (bound-and-true-p faltoo-review-eof-line))
              (line-number-at-pos line-beg))
          (or (get-text-property end-line-beg 'faltoo-review-file-line)
              (and (= end-line-beg (point-max))
                   (bound-and-true-p faltoo-review-eof-line))
              (line-number-at-pos end))
          (mapconcat #'identity (nreverse lines) "\n"))))

(defun faltoo-current-file ()
  "Return the source file represented by the current buffer."
  (let ((file (or (and (boundp 'faltoo-review-source-file)
                       faltoo-review-source-file)
                  buffer-file-name)))
    (unless file
      (user-error "Current buffer is not visiting a file"))
    (file-truename file)))

(defun faltoo-current-language ()
  "Return the Markdown fence language for the current buffer."
  (let ((name (symbol-name major-mode)))
    (if (string-match "\\`\\(.+?\\)\\(?:-ts\\)?-mode\\'" name)
        (match-string 1 name)
      "text")))

(declare-function faltoo-connector "faltoo-connector")
(declare-function faltoo-workspace-setting "faltoo-connector")
(defvar faltoo-connectors)
(declare-function faltoo-queue-count "faltoo-queue")
(declare-function faltoo-queue-paused-p "faltoo-queue")
(declare-function faltoo-comments-count "faltoo-comments")
(defvar faltoo-queue-paused-workspaces)
(defvar faltoo-comments)

(defvar-local faltoo--status-root nil
  "This buffer's (DIRECTORY . GIT-ROOT), so redisplay need not search the disk.")

(defun faltoo-status-string ()
  "Return a compact status string for mode-line use."
  ;; Mode lines redisplay constantly, so the Git root is cached per
  ;; directory and empty comment and pause tables are not searched.
  (let* ((workspace
          (or faltoo-buffer-workspace
              (faltoo-linked-workspace
               (cdr (if (equal (car faltoo--status-root) default-directory)
                        faltoo--status-root
                      (setq faltoo--status-root
                            (cons default-directory
                                  (file-truename (or (locate-dominating-file default-directory ".git")
                                                     default-directory)))))))))
         (queued (faltoo-queue-count workspace))
         (comments (if (zerop (hash-table-count faltoo-comments))
                       0
                     (faltoo-comments-count workspace)))
         (parts (delq nil (list (and (faltoo-workspace-submitting-p workspace) "answering")
                                (and (> queued 0) (format "%d queued" queued))
                                (and (> (hash-table-count faltoo-queue-paused-workspaces) 0)
                                     (faltoo-queue-paused-p workspace)
                                     "paused")
                                (and (> comments 0)
                                     (format "%d comment%s" comments (if (= comments 1) "" "s")))))))
    (if parts
        (concat " " (or (faltoo-workspace-setting workspace 'model)
                        (alist-get (faltoo-connector workspace) faltoo-connectors))
                ":" (string-join parts " · "))
      "")))

(unless (member '(:eval (faltoo-status-string)) global-mode-string)
  (add-to-list 'global-mode-string '(:eval (faltoo-status-string)) t))

(defun faltoo-reload-workspace-buffers (workspace)
  "Reload unmodified file buffers under WORKSPACE and its linked repositories."
  (let ((roots (cons workspace (faltoo-linked-repos workspace))))
    (dolist (buf (buffer-list))
      (with-current-buffer buf
        (when (and buffer-file-name
                   (file-exists-p buffer-file-name)
                   (let ((file (file-truename buffer-file-name)))
                     (seq-some (lambda (root) (string-prefix-p root file)) roots))
                   (not (buffer-modified-p))
                   (not (verify-visited-file-modtime)))
          (let ((buffer-read-only nil))
            (revert-buffer :ignore-auto :noconfirm))))))
  (run-hook-with-args 'faltoo-after-reload-workspace-buffers-hook workspace))

;;; Quit guard

(declare-function faltoo-queue-total-count "faltoo-queue")
(declare-function faltoo-comments-total-count "faltoo-comments")

(defun faltoo-pending-work-labels ()
  "Return labels for pending Faltoo work."
  (append
   (when (faltoo-any-submitting-p) (list "a running request"))
   (let ((count (faltoo-comments-total-count)))
     (when (> count 0)
       (list (format "%d pending review comment(s)" count))))
   (let ((count (faltoo-queue-total-count)))
     (when (> count 0)
       (list (format "%d queued message(s)" count))))))

(defun faltoo-confirm-kill-emacs ()
  "Ask before quitting Emacs with pending Faltoo work."
  (let ((labels (faltoo-pending-work-labels)))
    (or (not labels)
        (yes-or-no-p (format "Faltoo has %s. Quit anyway? " (string-join labels " and "))))))

(add-hook 'kill-emacs-query-functions #'faltoo-confirm-kill-emacs)

(provide 'faltoo-core)
;;; faltoo-core.el ends here
