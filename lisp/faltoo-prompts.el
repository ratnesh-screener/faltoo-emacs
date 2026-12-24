;;; faltoo-prompts.el --- Inserting saved prompts, files, and images -*- lexical-binding: t; -*-

(require 'subr-x)
(require 'faltoo-core)
(require 'faltoo-connector)
(require 'faltoo-session)

(defun faltoo-insert-file-reference ()
  "Insert a backtick reference to a Git file of the workspace or a linked repo.
Paths are relative to the workspace, where its CLI runs."
  (interactive)
  (let* ((workspace (faltoo-workspace))
         (files (mapcan (lambda (repo)
                          (let ((default-directory repo)
                                (prefix (string-remove-prefix "./" (file-relative-name repo workspace))))
                            (mapcar (lambda (file) (concat prefix file))
                                    (split-string (shell-command-to-string
                                                   "git ls-files --cached --others --exclude-standard")
                                                  "\n" t))))
                        (cons workspace (faltoo-linked-repos workspace))))
         (file (completing-read "File: " files nil t)))
    (insert "`" file "`")))

(defun faltoo-paste-image ()
  "Save the clipboard image to a temporary file and insert its path.
Claude reads images from paths in the prompt."
  (interactive)
  (let ((png (gui-get-selection 'CLIPBOARD 'image/png))
        (coding-system-for-write 'no-conversion))
    ;; macOS answers "" rather than nil when no image is copied.
    (when (length= png 0)
      (user-error "No PNG image on the clipboard"))
    (insert "`" (make-temp-file "faltoo-image-" nil ".png" png) "`")))

(defcustom faltoo-prompts-directory (locate-user-emacs-file "faltoo/prompts/")
  "Directory of saved prompts for \\[faltoo-insert-prompt-template], one file each.
They belong to no CLI; each file's name is the prompt's name."
  :type 'directory
  :group 'faltoo)

(defun faltoo-insert-prompt-template ()
  "Insert a saved prompt from `faltoo-prompts-directory' for editing."
  (interactive)
  (let* ((files (or (and (file-directory-p faltoo-prompts-directory)
                         (directory-files faltoo-prompts-directory t "\\`[^.]"))
                    (user-error "No saved prompts in %s" faltoo-prompts-directory)))
         (prompts (mapcar (lambda (file)
                            (cons (file-name-base file)
                                  (string-trim (with-temp-buffer
                                                 (insert-file-contents file)
                                                 (buffer-string)))))
                          files)))
    (insert (cdr (faltoo-session-pick
                  "Prompt: " prompts
                  (lambda (prompt)
                    (format "%s — %s" (car prompt)
                            (truncate-string-to-width (string-join (split-string (cdr prompt)) " ")
                                                      48 nil nil "…")))
                  #'ignore)))))

(provide 'faltoo-prompts)
;;; faltoo-prompts.el ends here
