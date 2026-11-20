;;; faltoo-chat.el --- Faltoo transcript buffer -*- lexical-binding: t; -*-

(require 'subr-x)
(require 'faltoo-core)
(require 'faltoo-bridge)
(require 'faltoo-ui)
(require 'faltoo-faces)
(require 'markdown-mode)
(require 'faltoo-compose)

(declare-function faltoo-request-message "faltoo-request")

(defvar-local faltoo-chat-prompt-marker nil)
(defvar-local faltoo-chat-prompt-heading-marker nil)
(defvar-local faltoo-chat-user-overlays nil)
(defvar-local faltoo-chat-tool-overlays nil)
(defvar-local faltoo-chat-assistant-overlays nil)
(defvar-local faltoo-chat-stream-heading-marker nil)
(defvar-local faltoo-chat-stream-answer-started nil)
(defvar-local faltoo-chat-stream-last-block nil)
(defvar-local faltoo-chat-workspace nil)

(defcustom faltoo-generic-chat-directory
  (expand-file-name "faltoo-generic-chat/" user-emacs-directory)
  "Directory used for the repo-independent Faltoo chat session."
  :type 'directory
  :group 'faltoo)

(defvar faltoo-generic-chat-workspace-cache nil)

(defcustom faltoo-chat-turns 20
  "Number of recent user turns shown in the Faltoo transcript."
  :type 'integer
  :group 'faltoo)

(defvar faltoo-chat-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'faltoo-chat-send)
    (define-key map (kbd "C-c C-r") #'faltoo-chat-refresh)
    (define-key map (kbd "C-c C-l") #'faltoo-chat-load-more)
    (define-key map (kbd "C-c C-p") #'faltoo-chat-prev-user-message)
    (define-key map (kbd "C-c C-n") #'faltoo-chat-next-user-message)
    (define-key map (kbd "C-c C-f") #'faltoo-insert-file-reference)
    (define-key map (kbd "C-c C-v") #'faltoo-paste-image)
    (define-key map (kbd "C-c /") #'faltoo-run-session-command)
    (define-key map (kbd "C-c p") #'faltoo-insert-prompt-template)
    map))

(define-derived-mode faltoo-chat-mode markdown-mode "Faltoo"
  "Faltoo transcript/history buffer."
  (faltoo-ui-enable-pretty-markdown)
  (setq-local truncate-lines nil))

(defun faltoo-generic-chat-workspace ()
  "Return the repo-independent Faltoo chat workspace directory."
  (let ((directory (file-name-as-directory (expand-file-name faltoo-generic-chat-directory))))
    (unless (and faltoo-generic-chat-workspace-cache
                 (equal (car faltoo-generic-chat-workspace-cache) directory))
      (make-directory directory t)
      (setq faltoo-generic-chat-workspace-cache
            (cons directory (file-name-as-directory (file-truename directory)))))
    (cdr faltoo-generic-chat-workspace-cache)))

(defun faltoo-generic-chat-workspace-p (workspace)
  "Return non-nil when WORKSPACE is the generic chat workspace."
  (and faltoo-generic-chat-workspace-cache
       (equal (file-name-as-directory (expand-file-name workspace))
              (cdr faltoo-generic-chat-workspace-cache))))

(defun faltoo-chat-buffer-name-for (workspace)
  "Return the transcript buffer name for WORKSPACE."
  (let ((workspace (file-name-as-directory (file-truename workspace))))
    (if (faltoo-generic-chat-workspace-p workspace)
        "*Faltoo Chat*"
      (format "*Faltoo: %s*" (file-name-nondirectory (directory-file-name workspace))))))

(defun faltoo-chat-buffer (&optional workspace)
  "Return the Faltoo chat buffer for WORKSPACE."
  (let* ((workspace (file-name-as-directory (file-truename (or workspace (faltoo-workspace)))))
         (buf (get-buffer-create (faltoo-chat-buffer-name-for workspace))))
    (with-current-buffer buf
      (unless (derived-mode-p 'faltoo-chat-mode)
        (faltoo-chat-mode))
      (setq default-directory workspace
            faltoo-chat-workspace workspace)
      (setq-local list-buffers-directory workspace))
    buf))

(defun faltoo-chat--highlight-block (start end face overlays-var)
  (let ((overlay (make-overlay start end nil nil nil)))
    (overlay-put overlay 'face face)
    (overlay-put overlay 'priority 10)
    (push overlay (symbol-value overlays-var))))

(defun faltoo-chat--highlight-user-block (start end)
  (faltoo-chat--highlight-block start (min (1+ end) (point-max))
                                'faltoo-chat-user-face 'faltoo-chat-user-overlays))

(defun faltoo-chat--highlight-tool-block (start end)
  (faltoo-chat--highlight-block start end 'faltoo-chat-tool-face 'faltoo-chat-tool-overlays))

(defun faltoo-chat--highlight-hook-feedback-block (start end)
  (faltoo-chat--highlight-block start end 'faltoo-chat-hook-feedback-face 'faltoo-chat-tool-overlays))

(defun faltoo-chat--highlight-assistant-block (start end)
  (faltoo-chat--highlight-block start (min (1+ end) (point-max))
                                'faltoo-chat-assistant-face 'faltoo-chat-assistant-overlays))

(defconst faltoo-chat--hook-feedback-separator "────────────────")

(defun faltoo-chat--format-hook-feedback (text)
  "Wrap hook feedback TEXT in its transcript separators."
  (string-join (list faltoo-chat--hook-feedback-separator
                     (string-trim text)
                     faltoo-chat--hook-feedback-separator)
               "\n"))

(defun faltoo-chat--format-background-update (text)
  "Return concise transcript Markdown when TEXT is a background update."
  (let* ((text (string-trim text))
         (message-start (string-match "\n## message\n" text)))
    (when (and message-start (string-prefix-p "# Background update\n" text))
      (let* ((message-end (match-end 0))
             (metadata (split-string
                        (substring text (length "# Background update") message-start)
                        "\n" t "[ \t]+"))
             (message (string-trim (substring text message-end))))
        (concat "# Background Update\n\n"
                (when metadata
                  (concat (mapconcat
                           (lambda (line)
                             (concat "> " (upcase (substring line 0 1)) (substring line 1)))
                           metadata "\n")
                          "\n\n"))
                message)))))

(defun faltoo-chat--insert-rule ()
  (unless (bobp)
    (unless (looking-back "\n" nil)
      (insert "\n"))
    (insert "---\n")))

(defun faltoo-chat--insert-assistant-heading ()
  (faltoo-chat--insert-rule)
  (let ((start (point)))
    (insert "# Assistant\n\n")
    (faltoo-chat--highlight-assistant-block
     start (save-excursion (goto-char start) (line-end-position)))))

(defun faltoo-chat--insert-message (message &optional assistant-continuation)
  (let* ((start (point))
         (role-text (or (alist-get 'role message) "message"))
         (role-key (downcase role-text))
         (role (capitalize role-text))
         (text (or (alist-get 'text message) ""))
         (background (and (string= role-key "user")
                          (faltoo-chat--format-background-update text))))
    (cond
     (background
      (faltoo-chat--insert-rule)
      (setq start (point))
      (insert background "\n\n")
      (faltoo-chat--highlight-block
       start (save-excursion (goto-char start) (line-end-position))
       'faltoo-chat-background-face 'faltoo-chat-user-overlays))
     ((member role-key '("tool" "hook-feedback"))
      (setq text (if (string= role-key "hook-feedback")
                     (faltoo-chat--format-hook-feedback text)
                   (faltoo-compose-tool-summary text)))
      (unless (or (bobp) (looking-back "\n" nil))
        (insert "\n"))
      (setq start (point))
      (insert "> " (mapconcat #'identity (split-string (string-trim-right text) "\n") "\n> ") "\n")
      (if (string= role-key "hook-feedback")
          (faltoo-chat--highlight-hook-feedback-block start (point))
        (faltoo-chat--highlight-tool-block start (point))))
     ((and assistant-continuation (string= role-key "assistant"))
      (unless (looking-back "\n\n" nil)
        (unless (looking-back "\n" nil)
          (insert "\n"))
        (insert "\n"))
      (insert text "\n\n"))
     (t
      (faltoo-chat--insert-rule)
      (setq start (point))
      (insert (format "# %s" role))
      (let ((heading-end (point)))
        (insert "\n\n" text "\n\n")
        (cond
         ((string= role-key "user")
          (faltoo-chat--highlight-user-block start heading-end))
         ((string= role-key "assistant")
          (faltoo-chat--highlight-assistant-block start heading-end))))))))

(defun faltoo-chat--insert-user-prompt ()
  (goto-char (point-max))
  (unless (or (bobp) (bolp)) (insert "\n"))
  (let ((start (point)))
    (faltoo-chat--insert-rule)
    (setq start (point))
    (setq faltoo-chat-prompt-heading-marker (point-marker))
    (insert "# User\n\n")
    (setq faltoo-chat-prompt-marker (point-marker))
    (faltoo-chat--highlight-user-block
     start (save-excursion (goto-char start) (line-end-position)))))

(defun faltoo-chat-render (messages &optional workspace)
  "Render MESSAGES into the workspace transcript with an editable prompt."
  (let ((buf (faltoo-chat-buffer workspace)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (mapc #'delete-overlay faltoo-chat-user-overlays)
        (mapc #'delete-overlay faltoo-chat-tool-overlays)
        (mapc #'delete-overlay faltoo-chat-assistant-overlays)
        (setq faltoo-chat-user-overlays nil
              faltoo-chat-tool-overlays nil
              faltoo-chat-assistant-overlays nil
              faltoo-chat-stream-heading-marker nil
              faltoo-chat-stream-answer-started nil
              faltoo-chat-stream-last-block nil
              faltoo-chat-prompt-heading-marker nil)
        (erase-buffer)
        (faltoo-chat--insert-messages messages)
        (faltoo-ui-align-tables (point-min) (point-max))
        (faltoo-chat--insert-user-prompt))
      (goto-char faltoo-chat-prompt-marker))
    buf))

(defun faltoo-chat--insert-messages (messages)
  "Insert history MESSAGES, grouping each answer under one Assistant heading."
  (let (assistant-active)
    (dolist (message messages)
      (let ((role (downcase (or (alist-get 'role message) "message")))
            (class (alist-get 'class message)))
        (cond
         ;; Live streaming intentionally omits reasoning summaries.
         ((string= class "thinking"))
         ((string= role "user")
          (setq assistant-active nil)
          (faltoo-chat--insert-message message))
         ((member role '("tool" "hook-feedback"))
          (unless assistant-active
            (faltoo-chat--insert-assistant-heading)
            (setq assistant-active t))
          (faltoo-chat--insert-message message))
         ((string= role "assistant")
          (faltoo-chat--insert-message message assistant-active)
          (setq assistant-active t))
         (t
          (setq assistant-active nil)
          (faltoo-chat--insert-message message)))))))

(defvar-local faltoo-agent-id nil
  "Claude sub-agent shown in this buffer.")

(defvar faltoo-agent-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "g") #'faltoo-agent-refresh)
    map))

(define-derived-mode faltoo-agent-mode markdown-mode "Faltoo-Agent"
  "Read-only view of a Claude sub-agent's conversation."
  (faltoo-ui-enable-pretty-markdown)
  (setq-local truncate-lines nil)
  (setq buffer-read-only t))

(defun faltoo-agent-refresh ()
  "Re-read this sub-agent's conversation, keeping point where possible."
  (interactive)
  (let ((inhibit-read-only t)
        (point (point)))
    (mapc #'delete-overlay (append faltoo-chat-user-overlays faltoo-chat-tool-overlays
                                   faltoo-chat-assistant-overlays))
    (setq faltoo-chat-user-overlays nil
          faltoo-chat-tool-overlays nil
          faltoo-chat-assistant-overlays nil)
    (erase-buffer)
    (faltoo-chat--insert-messages
     (faltoo-bridge-subagent-messages faltoo-agent-id default-directory))
    (goto-char (min point (point-max)))))

(defun faltoo-subagent ()
  "Open a sub-agent's conversation from the current Claude session.
On a transcript `Agent:' line, open that sub-agent directly."
  (interactive)
  (let ((workspace (faltoo-active-workspace)))
    (unless (faltoo-bridge-claude-p workspace)
      (user-error "Sub-agent inspection needs the Claude core"))
    (let* ((agents (or (faltoo-bridge-subagents workspace)
                       (user-error "No sub-agents in this Claude session")))
           (labels (mapcar (lambda (agent) (alist-get 'description agent)) agents))
           (at-point (save-excursion
                       (beginning-of-line)
                       ;; The line may name the model: "> Agent (sonnet): description".
                       (and (looking-at "> Agent\\(?: ([^)]*)\\)?: \\(.*\\)$")
                            (match-string-no-properties 1))))
           (choice (if (member at-point labels)
                       at-point
                     (completing-read
                      "Sub-agent: "
                      (faltoo-session-completion-table
                       labels
                       (lambda (label)
                         (let ((agent (nth (cl-position label labels :test #'string=) agents)))
                           (propertize (concat "  " (string-join
                                                     (seq-remove #'string-empty-p
                                                                 (list (alist-get 'agent_type agent)
                                                                       (alist-get 'model agent)
                                                                       (alist-get 'modified agent)))
                                                     " · "))
                                       'face 'completions-annotations))))
                      nil t)))
           (agent (nth (cl-position choice labels :test #'string=) agents))
           (buf (get-buffer-create (format "*Faltoo Agent: %s*" choice))))
      (with-current-buffer buf
        (faltoo-agent-mode)
        (setq default-directory workspace
              faltoo-agent-id (alist-get 'id agent))
        (faltoo-agent-refresh))
      (pop-to-buffer buf #'display-buffer-pop-up-window))))

(defun faltoo-chat-current-workspace ()
  "Return the workspace attached to this chat buffer or the current Git repo."
  (or faltoo-chat-workspace (faltoo-workspace)))

(defun faltoo-chat-refresh (&optional workspace)
  "Refresh transcript from FaltooBot session."
  (interactive)
  (let ((workspace (or workspace (faltoo-chat-current-workspace))))
    (pop-to-buffer (faltoo-chat-render (faltoo-bridge-messages faltoo-chat-turns workspace) workspace))))

(defun faltoo-chat ()
  "Open Faltoo transcript for the current Git repo."
  (interactive)
  (faltoo-chat-refresh (faltoo-workspace)))

(defun faltoo-generic-chat ()
  "Open the repo-independent Faltoo chat transcript."
  (interactive)
  (faltoo-chat-refresh (faltoo-generic-chat-workspace)))

(defun faltoo-chat-directory (directory)
  "Open the Faltoo transcript for DIRECTORY's workspace."
  (interactive (list (read-directory-name "Faltoo workspace: " nil nil t)))
  (let ((default-directory (file-name-as-directory directory)))
    (faltoo-chat-refresh (faltoo-git-root))))

(defun faltoo-chat-prev-user-message ()
  "Jump to the previous persisted user message heading in the transcript."
  (interactive)
  (when (and (markerp faltoo-chat-prompt-heading-marker)
             (>= (point) faltoo-chat-prompt-heading-marker))
    (goto-char faltoo-chat-prompt-heading-marker))
  (beginning-of-line)
  (when (looking-at "^# User$")
    (forward-line -1))
  (let (found)
    (while (and (not found) (re-search-backward "^# User$" nil t))
      (unless (and (markerp faltoo-chat-prompt-heading-marker)
                   (= (match-beginning 0) faltoo-chat-prompt-heading-marker))
        (setq found (match-beginning 0))))
    (unless found
      (user-error "No previous user message"))))

(defun faltoo-chat-next-user-message ()
  "Jump to the next persisted user message heading in the transcript."
  (interactive)
  (beginning-of-line)
  (when (looking-at "^# User$")
    (forward-line 1))
  (let (found)
    (while (and (not found) (re-search-forward "^# User$" nil t))
      (unless (and (markerp faltoo-chat-prompt-heading-marker)
                   (= (match-beginning 0) faltoo-chat-prompt-heading-marker))
        (setq found (match-beginning 0))))
    (if found
        (goto-char found)
      (user-error "No next user message"))))

(defun faltoo-chat-load-more (arg)
  "Load more transcript turns. With prefix ARG, show exactly that many user turns."
  (interactive "P")
  (setq faltoo-chat-turns
        (if arg
            (prefix-numeric-value arg)
          (* 2 faltoo-chat-turns)))
  (faltoo-chat-refresh (faltoo-chat-current-workspace))
  (message "Faltoo transcript showing last %s user turn(s)" faltoo-chat-turns))

(defun faltoo-chat--prompt-text ()
  (string-trim (buffer-substring-no-properties faltoo-chat-prompt-marker (point-max))))

(defun faltoo-chat-clear-user-prompt (&optional workspace)
  "Remove WORKSPACE's current editable transcript prompt."
  (when-let ((buffer (get-buffer (faltoo-chat-buffer-name-for
                                  (or workspace (faltoo-chat-current-workspace))))))
    (with-current-buffer buffer
      (when (markerp faltoo-chat-prompt-heading-marker)
        (let ((inhibit-read-only t)
              (start faltoo-chat-prompt-heading-marker))
          (save-excursion
            (goto-char start)
            (when (> (line-beginning-position) (point-min))
              (forward-line -1)
              (when (looking-at "^---$")
                (setq start (point))))
            (delete-region start (point-max)))
          (setq faltoo-chat-prompt-marker nil
                faltoo-chat-prompt-heading-marker nil))))))

(defun faltoo-chat-append-message (text &optional workspace role)
  "Append TEXT as a ROLE message to the workspace transcript.
ROLE defaults to a user turn; a tool ROLE quotes TEXT after the last answer."
  (with-current-buffer (faltoo-chat-buffer workspace)
    (let ((inhibit-read-only t)
          (message `((role . ,(or role "user")) (text . ,text))))
      (if (and (equal role "tool") (markerp faltoo-chat-prompt-heading-marker))
          ;; An idle status line (e.g. a model switch) goes above the prompt's
          ;; rule, so it is not sent as part of the prompt.
          (save-excursion
            (goto-char faltoo-chat-prompt-heading-marker)
            (forward-line -1)
            (faltoo-chat--insert-message message)
            (insert "\n"))
        ;; A user turn replaces an empty prompt; its answer restores it.
        (when (and (markerp faltoo-chat-prompt-marker)
                   (string-empty-p (faltoo-chat--prompt-text)))
          (faltoo-chat-clear-user-prompt workspace))
        (goto-char (point-max))
        (faltoo-chat--insert-message message)))))

(defun faltoo-chat-send ()
  "Send the current workspace transcript prompt."
  (interactive)
  (let ((text (faltoo-chat--prompt-text)))
    (when (string-empty-p text)
      (user-error "Prompt is empty"))
    (faltoo-request-message text nil nil t faltoo-chat-workspace)))

(defun faltoo-chat-start-stream (title &optional workspace)
  "Prepare the workspace transcript for a streaming message titled TITLE."
  (let ((buf (faltoo-chat-buffer workspace)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (goto-char (point-max))
        (unless (or (bobp) (looking-back "\n\n" nil))
          (insert "\n"))
        (faltoo-chat--insert-rule)
        (let ((start (point)))
          (setq faltoo-chat-stream-heading-marker (copy-marker start)
                faltoo-chat-stream-answer-started nil
                faltoo-chat-stream-last-block nil)
          (insert (format "# %s\n\n" title))
          (faltoo-chat--highlight-assistant-block
           start (save-excursion (goto-char start) (line-end-position))))))
    buf))

(defun faltoo-chat-append-stream (text &optional workspace)
  "Append assistant stream TEXT to transcript without moving the reader."
  (let ((buf (faltoo-chat-buffer workspace))
        (prefix ""))
    (with-current-buffer buf
      (when (or (not faltoo-chat-stream-answer-started)
                faltoo-chat-stream-last-block)
        (setq faltoo-chat-stream-answer-started t)
        (save-excursion
          (goto-char (point-max))
          (unless (looking-back "\n\n" nil)
            (setq prefix "\n"))))
      (setq faltoo-chat-stream-last-block nil))
    (faltoo-popup-append buf (concat prefix text) t)))

(defun faltoo-chat-append-stream-block (text &optional face workspace)
  "Append stream TEXT as a quoted transcript block, optionally with FACE."
  (with-current-buffer (faltoo-chat-buffer workspace)
    (let* ((inhibit-read-only t)
           (end (point-max))
           (prefix (cond
                    (faltoo-chat-stream-last-block "")
                    ((= end (point-min)) "")
                    ((not (= (char-before end) ?\n)) "\n\n")
                    ((and (> end (1+ (point-min)))
                          (= (char-before (1- end)) ?\n))
                     "")
                    (t "\n")))
           (start (+ end (length prefix)))
           (body (concat "> " (mapconcat #'identity (split-string (string-trim-right text) "\n") "\n> "))))
      (setq faltoo-chat-stream-last-block t)
      (faltoo-popup-append (current-buffer) (concat prefix body "\n") t)
      (when face
        (faltoo-chat--highlight-block start (point-max) face 'faltoo-chat-tool-overlays)))))

(defun faltoo-chat--duration-label (elapsed-seconds)
  (format "%.1fs" elapsed-seconds))

(defun faltoo-chat-finish-stream (&optional workspace elapsed-seconds rate-limit)
  "Finish streaming in-place and append the next editable user prompt."
  (let ((buf (get-buffer (faltoo-chat-buffer-name-for (or workspace (faltoo-workspace))))))
    (when buf
      (with-current-buffer buf
        (save-excursion
          (let ((inhibit-read-only t))
            (when (markerp faltoo-chat-stream-heading-marker)
              (faltoo-ui-align-tables faltoo-chat-stream-heading-marker (point-max))
              (save-excursion
                (goto-char faltoo-chat-stream-heading-marker)
                (when (looking-at "# Assistant · answering")
                  (delete-region (point) (line-end-position))
                  (insert "# Assistant")))
              (setq faltoo-chat-stream-heading-marker nil))
            (goto-char (point-max))
            (cond
             ((looking-back "\n\n" nil))
             ((looking-back "\n" nil) (insert "\n"))
             (t (insert "\n\n")))
            (when elapsed-seconds
              (insert (format "> Assistant took: %s\n"
                              (faltoo-chat--duration-label elapsed-seconds))))
            (when rate-limit
              (insert (format "> %s\n" rate-limit)))
            (when (or elapsed-seconds rate-limit)
              (insert "\n"))
            (faltoo-chat--insert-user-prompt)))))))


(provide 'faltoo-chat)
;;; faltoo-chat.el ends here
