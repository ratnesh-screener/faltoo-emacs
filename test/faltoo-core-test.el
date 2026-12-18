;;; faltoo-core-test.el --- Workspace, status, quit guard, entrypoint, and reload specs -*- lexical-binding: t; -*-

(require 'faltoo-test-helper
         (expand-file-name "faltoo-test-helper.el" (file-name-directory load-file-name)))

(ert-deftest faltoo-workspace-follows-current-buffer-git-root ()
  "Scenario: Opening files from different repos switches the active Faltoo workspace."
  (faltoo-test--with-two-temp-git-files
   (lambda (file-a root-a file-b root-b)
     ;; Given two files from different Git repositories are open.
     (let ((buf-a (find-file-noselect file-a))
           (buf-b (find-file-noselect file-b)))

       ;; When each buffer asks for its Faltoo workspace.
       ;; Then the workspace follows that buffer's Git root.
       (with-current-buffer buf-a
         (should (equal (faltoo-workspace) (file-truename root-a))))
       (with-current-buffer buf-b
         (should (equal (faltoo-workspace) (file-truename root-b))))))))

(ert-deftest faltoo-workspace-falls-back-to-current-folder-outside-git ()
  "Scenario: Faltoo chat sessions can start from non-Git folders."
  (let ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-non-git" t)))))
    (unwind-protect
        (let ((default-directory root)
              (faltoo-last-non-git-workspace-message nil)
              messages)
          (cl-letf (((symbol-function 'message)
                     (lambda (fmt &rest args)
                       (push (apply #'format fmt args) messages))))
            ;; When resolving a workspace outside Git.
            ;; Then Faltoo uses the current folder and informs the user once.
            (should (equal (faltoo-workspace) (file-truename root)))
            (should (equal (car messages)
                           "Faltoo: no Git repository found; using current folder"))
            (faltoo-workspace)
            (should (= (length messages) 1))))
      (delete-directory root t))))

(ert-deftest faltoo-status-shows-answering-only-for-current-workspace ()
  "Scenario: Mode-line status shows the workspace's model (or CLI fallback) and active state."
  (faltoo-test--with-two-temp-git-files
   (lambda (file-a root-a file-b _root-b)
     (let ((faltoo-submitting-workspaces (make-hash-table :test #'equal))
           (ws-a (file-truename root-a)))
       ;; Given repo A has a running request and repo B does not.
       (faltoo-set-workspace-submitting ws-a t)

       ;; Then repo A falls back to the connector name until a model is known, and repo B stays idle.
       (with-current-buffer (find-file-noselect file-a)
         (should (equal (faltoo-status-string) " Claude:answering"))
         ;; And once a model is recorded, the mode line shows it as is.
         (faltoo-set-workspace-setting ws-a 'model "Gemini 4 Neon")
         (should (equal (faltoo-status-string) " Gemini 4 Neon:answering"))
         ;; And without one, a CLI shows by its display name.
         (faltoo-set-workspace-setting ws-a 'model nil)
         (faltoo-set-workspace-setting ws-a 'connector 'agy)
         (should (equal (faltoo-status-string) " Gemini:answering")))
       (with-current-buffer (find-file-noselect file-b)
         (should-not (string-match-p "answering" (faltoo-status-string))))))))

(ert-deftest faltoo-main-prefix-p-pauses-workspace-queue ()
  "Scenario: The main Faltoo prefix pauses the current workspace queue."
  (let ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-queue-pause" t))))
        (faltoo-queue-paused-workspaces (make-hash-table :test #'equal)))
    (unwind-protect
        (cl-letf (((symbol-function 'faltoo-workspace) (lambda () root)))
          (should (eq (lookup-key faltoo-command-map (kbd "p")) #'faltoo-queue-pause))
          (call-interactively (lookup-key faltoo-command-map (kbd "p")))
          (should (faltoo-queue-paused-p root)))
      (delete-directory root t))))

(ert-deftest faltoo-main-prefix-binds-its-commands ()
  "Scenario: The C-c f prefix reaches each top-level command."
  (pcase-dolist (`(,key ,command) '(("i" faltoo-generic-chat)
                                    ("j" faltoo-queue-open)
                                    ("o" faltoo-chat-directory)
                                    ("q" faltoo-request-cancel)))
    (should (eq (lookup-key faltoo-command-map (kbd key)) command))))

(ert-deftest faltoo-current-line-range-includes-bol-endpoint-in-both-directions ()
  "Scenario: A region endpoint at the next line start includes that full line."
  (faltoo-test--with-temp-git-file
   '("one" "two" "three")
   (lambda (_file _root)
     (dolist (direction '(forward reverse))
       ;; Given two lines are selected with point at a line beginning.
       (goto-char (point-min))
       (when (eq direction 'reverse)
         (forward-line 1))
       (set-mark (point))
       (forward-line (if (eq direction 'forward) 1 -1))
       (activate-mark)

       ;; When the shared Ask/comment source range is expanded.
       (let ((range (faltoo-current-line-range)))

         ;; Then both touched lines are included in either selection direction.
         (should (equal (nth 2 range) 1))
         (should (equal (nth 3 range) 2))
         (should (equal (nth 4 range) "one\ntwo")))))))

(ert-deftest faltoo-reload-restores-main-prefix-bindings ()
  "Scenario: Reload reapplies every main-prefix binding to the existing keymap."
  (let ((chat-binding (lookup-key faltoo-command-map (kbd "h")))
        (directory-binding (lookup-key faltoo-command-map (kbd "o"))))
    (unwind-protect
        (progn
          ;; Given bindings were changed after the keymap was first created.
          (define-key faltoo-command-map (kbd "h") nil)
          (define-key faltoo-command-map (kbd "o") nil)
          (define-key faltoo-command-map (kbd "z") #'ignore)

          ;; When the entrypoint is loaded again.
          (load-file (expand-file-name "faltoo.el" faltoo-root))

          ;; Then all declared bindings are restored, not only recent additions.
          (should (eq (lookup-key faltoo-command-map (kbd "h")) #'faltoo-chat))
          (should (eq (lookup-key faltoo-command-map (kbd "o")) #'faltoo-chat-directory))
          (should-not (lookup-key faltoo-command-map (kbd "z"))))
      (define-key faltoo-command-map (kbd "h") chat-binding)
      (define-key faltoo-command-map (kbd "o") directory-binding)
      (define-key faltoo-command-map (kbd "z") nil))))

(ert-deftest faltoo-reload-loads-plugin-files-in-place ()
  "Scenario: Faltoo code can be reloaded without restarting Emacs."
  (let (loaded)
    ;; Given load-file is observed.
    (cl-letf (((symbol-function 'load-file)
               (lambda (file) (push (file-name-nondirectory file) loaded))))

      ;; When reloading Faltoo.
      (faltoo-reload))

    ;; Then core modules and the entrypoint are loaded in dependency order.
    (setq loaded (nreverse loaded))
    (should (equal (car loaded) "faltoo-core.el"))
    (should (member "faltoo-chat.el" loaded))
    (should (equal (car (last loaded)) "faltoo.el"))))

(ert-deftest faltoo-quit-guard-detects-pending-review-comments ()
  "Scenario: Quit guard treats pending comments as unsaved work."
  ;; Given a pending review comment.
  (let ((faltoo-submitting-workspaces (make-hash-table :test #'equal))
        (faltoo-comments (make-hash-table :test #'equal)))
    (faltoo-comments--set (list (make-faltoo-comment :file "x" :path "x" :start 1 :end 1 :text "note")))

    ;; Then Faltoo reports pending work before Emacs quits.
        (should (equal (faltoo-pending-work-labels) '("1 pending review comment(s)")))))

(ert-deftest faltoo-quit-guard-detects-queued-messages ()
  "Scenario: Quit guard treats queued messages as unsaved work."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-quit-queue" t))))
         (faltoo-queue-paused-workspaces (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (faltoo-queue-add "queued prompt" root)
                    (should (member "1 queued message(s)" (faltoo-pending-work-labels))))
      (with-current-buffer (faltoo-queue-buffer root)
        (erase-buffer))
      (kill-buffer (faltoo-queue-buffer-name-for root))
      (delete-directory root t))))

(ert-deftest faltoo-reload-workspace-buffers-refreshes-unmodified-stale-buffers ()
  "Scenario: Assistant-edited files refresh in Emacs before the user saves."
  (faltoo-test--with-temp-git-file
   '("old")
   (lambda (file root)
     ;; Given an unmodified source buffer is stale because the file changed on disk.
     (should (equal (buffer-string) "old"))
     (with-temp-file file (insert "new"))

     ;; When Faltoo reloads buffers after the request completes.
     (faltoo-reload-workspace-buffers root)

     ;; Then the buffer is refreshed instead of later triggering a save conflict.
     (should (equal (buffer-string) "new"))
     (should-not (buffer-modified-p)))))

(ert-deftest faltoo-reload-workspace-buffers-preserves-unsaved-local-edits ()
  "Scenario: Reloading assistant edits does not discard unsaved user edits."
  (faltoo-test--with-temp-git-file
   '("old")
   (lambda (file root)
     ;; Given the user has local unsaved edits and the file also changed on disk.
     (erase-buffer)
     (insert "local edit")
     (set-buffer-modified-p t)
     (with-temp-file file (insert "assistant edit"))

     ;; When Faltoo reloads workspace buffers.
     (faltoo-reload-workspace-buffers root)

     ;; Then local unsaved edits are left alone for Emacs' normal conflict handling.
     (should (equal (buffer-string) "local edit"))
     (should (buffer-modified-p)))))

(ert-deftest faltoo-buffers-keep-their-workspace-inside-another-git-repo ()
  "Scenario: Generic chat under a Git repo (e.g. ~/.emacs.d) acts on itself, not that repo."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-generic" t))))
         (faltoo-generic-chat-directory (expand-file-name "generic/" root))
         (faltoo-generic-chat-workspace-cache nil))
    (unwind-protect
        (progn
          ;; Given the generic chat directory sits inside a Git repository.
          (make-directory (expand-file-name ".git" root))
          (with-current-buffer (faltoo-chat-buffer (faltoo-generic-chat-workspace))
            ;; Then commands run from its transcript use the generic workspace.
            (should (equal (faltoo-workspace) (expand-file-name "generic/" root)))
            (kill-buffer)))
      (delete-directory root t))))

;;; faltoo-core-test.el ends here
