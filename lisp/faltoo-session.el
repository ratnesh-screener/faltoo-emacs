;;; faltoo-session.el --- Session commands and pickers -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'faltoo-core)
(require 'faltoo-bridge)
(require 'faltoo-ui)

(declare-function faltoo-chat-refresh "faltoo-chat")

(defconst faltoo-session-commands
  '(("/name" "name the current session" faltoo-session-name)
    ("/reset" "start a fresh session" faltoo-session-reset)
    ("/resume" "resume another session" faltoo-session-resume)
    ("/status" "show Faltoo status" faltoo-session-status)
    ("/steer" "nudge the running Claude answer" faltoo-session-steer)
    ("/btw" "ask Claude a side question, kept out of the session" faltoo-session-btw)
    ("/compact" "summarize the Claude conversation to free context" faltoo-session-compact)
    ("/model" "switch the Claude model for this session" faltoo-session-model)
    ("/effort" "set Claude's reasoning effort for this session" faltoo-session-effort))
  "Built-in session commands handled by Emacs: name, description, command.")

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

(defun faltoo-session-reset ()
  "Start a fresh Faltoo session for the current workspace."
  (interactive)
  (let ((info (faltoo-bridge-reset-session (faltoo-active-workspace))))
    (faltoo-chat-refresh)
    (message "Faltoo session reset: %s" (alist-get 'session_id info))))

(defun faltoo-session-name (name)
  "Rename the current Faltoo session to NAME. Empty NAME clears it."
  (interactive (list (read-string "Session name (empty clears): ")))
  (let ((info (faltoo-bridge-name-session name (faltoo-active-workspace))))
    (faltoo-chat-refresh)
    (message "Faltoo session named: %s" (alist-get 'session_id info))))

(defvar faltoo-request-processes)

(declare-function faltoo-request-message "faltoo-request")

(defun faltoo-session-steer ()
  "Steer the running Claude answer; Claude takes the text at its next step."
  (interactive)
  (let ((workspace (faltoo-active-workspace)))
    (unless (gethash workspace faltoo-request-processes)
      (user-error "No running Claude answer to steer"))
    (faltoo-popup-read
     "Steer the running answer" workspace
     (lambda (text)
       (if (gethash workspace faltoo-request-processes)
           (progn
             (faltoo-bridge-claude-send workspace text "steer")
             (message "Steer sent; Claude takes it at its next step"))
         ;; The answer finished while typing; Claude would take it as the next prompt too.
         (faltoo-request-message text nil nil nil workspace))))))

(declare-function faltoo-request-claude-submit "faltoo-request")

(defun faltoo-session-compact ()
  "Compact the Claude conversation; an optional focus says what the summary keeps."
  (interactive)
  (let ((workspace (faltoo-active-workspace)))
    (when (faltoo-workspace-submitting-p workspace)
      (user-error "Wait for the running answer to finish"))
    (faltoo-popup-read
     "Compact the conversation (optional focus)" workspace
     (lambda (focus)
       (faltoo-request-claude-submit workspace (list :text (string-trim (concat "/compact " focus)))))
     t)))

(defun faltoo-session--claude-models (workspace)
  "Return Claude's models for WORKSPACE with the current model and effort."
  (faltoo-bridge-claude-request workspace "models"))

(defun faltoo-session-model ()
  "Switch the Claude model for this session; the current one is annotated."
  (interactive)
  (let* ((workspace (faltoo-active-workspace))
         (reply (faltoo-session--claude-models workspace))
         (model (faltoo-session-pick
                 "Model: " (alist-get 'models reply)
                 (lambda (model) (alist-get 'displayName model))
                 (lambda (model)
                   (format "  %s%s"
                           (if (equal (alist-get 'resolvedModel model) (alist-get 'model reply))
                               "current · " "")
                           (alist-get 'description model))))))
    (faltoo-bridge-claude-request workspace "set-model" `((value . ,(alist-get 'value model))))
    (message "Claude model: %s" (alist-get 'displayName model))))

(defun faltoo-session-effort ()
  "Set Claude's reasoning effort from the levels the current model supports."
  (interactive)
  (let* ((workspace (faltoo-active-workspace))
         (reply (faltoo-session--claude-models workspace))
         (model (cl-find (alist-get 'model reply) (alist-get 'models reply)
                         :key (lambda (model) (alist-get 'resolvedModel model))
                         :test #'equal))
         (levels (or (alist-get 'supportedEffortLevels model)
                     (user-error "%s has no effort levels" (alist-get 'model reply))))
         (choice (faltoo-session-pick
                  "Effort: " levels #'identity
                  (lambda (level) (and (equal level (alist-get 'effort reply)) "  current")))))
    (faltoo-bridge-claude-request workspace "set-effort" `((value . ,choice)))
    (message "Claude effort: %s" choice)))

(defvar-local faltoo-btw-question nil
  "Side question this buffer shows; streams for older ones are ignored.")

(define-derived-mode faltoo-btw-mode markdown-mode "Faltoo-BTW"
  "Read-only answer to the latest side question."
  (faltoo-ui-enable-pretty-markdown)
  (setq-local truncate-lines nil)
  (setq buffer-read-only t))

(defun faltoo-session-btw ()
  "Ask Claude a side question, answered from an unsaved fork of the session.
The answer streams into a reusable buffer shown without taking focus."
  (interactive)
  (let ((workspace (faltoo-active-workspace)))
    (faltoo-popup-read "Side question" workspace
                       (lambda (question) (faltoo-session--btw-ask workspace question)))))

(defun faltoo-session--btw-ask (workspace question)
  "Stream the answer to side QUESTION for WORKSPACE into its reusable buffer."
  (let* (;; A fresh string per ask identifies its stream even for equal text.
         (token (copy-sequence question))
         (buf (get-buffer-create
               (format "*Faltoo BTW: %s*" (file-name-nondirectory (directory-file-name workspace))))))
    (with-current-buffer buf
      (faltoo-btw-mode)
      (setq default-directory workspace
            faltoo-btw-question token)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "# Side question\n\n" question "\n\n---\n# Answer\n\n"))
      (faltoo-popup-start-stream buf))
    (faltoo-bridge-btw
     workspace question
     (lambda (event)
       (when (and (buffer-live-p buf)
                  (eq token (buffer-local-value 'faltoo-btw-question buf)))
         (let ((text (or (alist-get 'text event) "")))
           (pcase (or (alist-get 'classes event) (alist-get 'type event))
             ("answer" (faltoo-popup-append-stream buf text))
             ((or "tool" "status")
              (faltoo-popup-append-stream-block buf text 'faltoo-chat-tool-face))
             ("error"
              (faltoo-popup-append-stream-block buf (format "Error: %s" (string-trim text))
                                                'faltoo-chat-error-face))))))
     (lambda (ok)
       (when (and (buffer-live-p buf)
                  (eq token (buffer-local-value 'faltoo-btw-question buf)))
         (message (if ok "Side question answered" "Side question failed")))))
    (display-buffer buf)))

(defun faltoo-session-status--pretty-json (text)
  "Return pretty JSON for TEXT, or TEXT when parsing fails."
  (with-temp-buffer
    (insert text)
    (condition-case nil
        (progn
          (json-pretty-print (point-min) (point-max))
          (string-trim (buffer-string)))
      (error text))))

(defun faltoo-session-status--markdown (text)
  "Return pretty Markdown for Faltoo status TEXT."
  (mapconcat
   (lambda (line)
     (cond
      ((string-empty-p line) "")
      ((member line '("Session" "Session usage"))
       (format "---\n## %s" line))
      ((string-prefix-p "• last_usage=" line)
       (concat "- last_usage:\n```json\n"
               (faltoo-session-status--pretty-json (substring line 13))
               "\n```"))
      ((string-prefix-p "• " line)
       (concat "- " (substring line 2)))
      (t line)))
   (split-string text "\n")
   "\n"))

(defun faltoo-session-status ()
  "Show current Faltoo status in a temporary popup."
  (interactive)
  (let* ((status (faltoo-bridge-status (faltoo-active-workspace)))
         (buf (faltoo-popup-buffer "*Faltoo Status*" #'faltoo-popup-mode)))
    (with-current-buffer buf
      (setq default-directory (file-name-as-directory (alist-get 'workspace status)))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (faltoo-compose-insert-title "Faltoo Status")
        (insert "\n" (faltoo-session-status--markdown (alist-get 'text status)))
        (faltoo-compose-insert-help "C-c C-k/C-g close")
        (goto-char (point-min))
        (setq buffer-read-only t)))
    (faltoo-popup-show buf 100 30)))

(defun faltoo-session-resume (&optional session-id)
  "Resume SESSION-ID, or a picked session, for the current workspace."
  (interactive)
  (let* ((workspace (faltoo-active-workspace))
         (session-id
          (or session-id
              (alist-get 'id (faltoo-session-pick
                              "Resume session: " (faltoo-bridge-list-sessions workspace)
                              (lambda (session) (or (alist-get 'name session) (alist-get 'id session)))
                              (lambda (session)
                                (when-let* ((modified (alist-get 'modified session)))
                                  (format "  %s · %s" modified
                                          (string-limit (alist-get 'id session) 8))))
                              (lambda (session) (string-limit (alist-get 'id session) 8))))))
         (info (faltoo-bridge-resume-session session-id workspace)))
    (faltoo-chat-refresh)
    (message "Faltoo session resumed: %s" (alist-get 'session_id info))))

(defun faltoo-run-session-command ()
  "Run a built-in Faltoo session command."
  (interactive)
  (call-interactively
   (nth 2 (faltoo-session-pick "Command: " faltoo-session-commands
                               (lambda (command) (format "%s — %s" (car command) (cadr command)))
                               #'ignore))))

(provide 'faltoo-session)
;;; faltoo-session.el ends here
