;;; faltoo-claude.el --- Claude Code connector -*- lexical-binding: t; -*-

;; Claude Code through the Python bridge: one daemon per workspace holding one
;; `claude' process, so background tasks outlive turns and Claude can start
;; turns of its own.

(require 'cl-lib)
(require 'subr-x)
(require 'faltoo-core)
(require 'faltoo-connector)
(require 'faltoo-bridge)
(require 'faltoo-ui)
(require 'faltoo-chat)
(require 'faltoo-queue)
(require 'faltoo-request)
(require 'faltoo-session)

(defvar faltoo-claude-prompts (make-hash-table :test #'equal)
  "Per workspace, the prompt sent whose turn has not started.
A plist of :text, :on-event, :on-done, and :echoed once Claude echoed it.")

;;; The interface

(cl-defmethod faltoo-connector-send ((_ (eql claude)) workspace text on-event on-done)
  ;; Claude echoes the prompt when its turn starts; the turn streams to these.
  (puthash workspace (list :text text :on-event on-event :on-done on-done) faltoo-claude-prompts)
  (faltoo-bridge-claude-send workspace text))

(cl-defmethod faltoo-connector-cancel ((_ (eql claude)) workspace)
  (faltoo-bridge-cancel-stream (gethash workspace faltoo-bridge-daemons)))

(cl-defmethod faltoo-connector-history ((_ (eql claude)) workspace turns)
  (faltoo-bridge-messages turns workspace))

(cl-defmethod faltoo-connector-commands ((_ (eql claude)) _workspace)
  '(("/reset" . faltoo-claude-reset)
    ("/resume" . faltoo-claude-resume)
    ("/name" . faltoo-claude-name)
    ("/status" . faltoo-claude-status)
    ("/steer" . faltoo-claude-steer)
    ("/btw" . faltoo-claude-btw)
    ("/compact" . faltoo-claude-compact)
    ("/model" . faltoo-claude-model)
    ("/effort" . faltoo-claude-effort)
    ("/agents" . faltoo-claude-agents)))

;;; Claude's turns

(defun faltoo-claude--event (workspace process event)
  "Handle daemon PROCESS's turn EVENT for WORKSPACE.
Claude echoes the sent prompt, already shown, at its turn's start; a turn
without a prompt echo was started by Claude and follows its notification."
  (let ((sent (gethash workspace faltoo-claude-prompts)))
    (pcase (alist-get 'type event)
      ("submitted"
       (funcall (plist-get sent :on-event)
                '((classes . "status") (text . "Submitted message. Waiting for assistant..."))))
      ("prompt"
       (if sent
           (puthash workspace (plist-put sent :echoed t) faltoo-claude-prompts)
         (faltoo-chat-append-message (alist-get 'text event) workspace)))
      ("status" (faltoo-request-status workspace (alist-get 'text event)))
      ("notification"
       ;; A sent prompt's section is already open; its heading would split it.
       (unless (faltoo-workspace-submitting-p workspace)
         (faltoo-chat-append-message (alist-get 'text event) workspace)))
      ("turn"
       (let ((id (alist-get 'id event)))
         (cond
          ((plist-get sent :echoed)
           (remhash workspace faltoo-claude-prompts)
           (faltoo-bridge-attach process id (plist-get sent :on-event) (plist-get sent :on-done)))
          (sent
           ;; Claude's own turn raced the sent prompt: stream into its open section.
           (faltoo-bridge-attach process id (plist-get sent :on-event) #'ignore))
          (t
           (let ((callbacks (faltoo-request-turn workspace)))
             (faltoo-bridge-attach process id (car callbacks) (cdr callbacks))))))))))

(remove-hook 'faltoo-bridge-claude-hook #'faltoo-claude--event)
(add-hook 'faltoo-bridge-claude-hook #'faltoo-claude--event)

(defun faltoo-claude--exit (workspace error)
  "Fail WORKSPACE's unanswered prompt after daemon ERROR, and requeue it paused."
  (when-let* ((sent (gethash workspace faltoo-claude-prompts)))
    (remhash workspace faltoo-claude-prompts)
    (funcall (plist-get sent :on-event)
             `((classes . "error") (text . ,(if (string-empty-p error) "Claude stopped" error))))
    ;; Failing the answer pauses the queue before the prompt returns to it.
    (funcall (plist-get sent :on-done) nil)
    (faltoo-queue-add (plist-get sent :text) workspace)))

(remove-hook 'faltoo-bridge-daemon-exit-hook #'faltoo-claude--exit)
(add-hook 'faltoo-bridge-daemon-exit-hook #'faltoo-claude--exit)

;;; Commands

(defun faltoo-claude-reset ()
  "Start a fresh Faltoo session for the current workspace."
  (interactive)
  (let ((info (faltoo-bridge-reset-session (faltoo-active-workspace))))
    (faltoo-chat-refresh)
    (message "Faltoo session reset: %s" (alist-get 'session_id info))))

(defun faltoo-claude-name (name)
  "Rename the current Faltoo session to NAME. Empty NAME clears it."
  (interactive (list (read-string "Session name (empty clears): ")))
  (let ((info (faltoo-bridge-name-session name (faltoo-active-workspace))))
    (faltoo-chat-refresh)
    (message "Faltoo session named: %s" (alist-get 'session_id info))))

(defun faltoo-claude-steer ()
  "Steer the running Claude answer; Claude takes the text at its next step."
  (interactive)
  (let ((workspace (faltoo-active-workspace)))
    (unless (faltoo-workspace-submitting-p workspace)
      (user-error "No running Claude answer to steer"))
    (faltoo-popup-read
     "Steer the running answer" workspace
     (lambda (text)
       (if (faltoo-workspace-submitting-p workspace)
           (progn
             (faltoo-bridge-claude-send workspace text "steer")
             (message "Steer sent; Claude takes it at its next step"))
         ;; The answer finished while typing; Claude would take it as the next prompt too.
         (faltoo-request-message text nil nil nil workspace))))))

(defun faltoo-claude-compact ()
  "Compact the Claude conversation; an optional focus says what the summary keeps."
  (interactive)
  (let ((workspace (faltoo-active-workspace)))
    (when (faltoo-workspace-submitting-p workspace)
      (user-error "Wait for the running answer to finish"))
    (faltoo-popup-read
     "Compact the conversation (optional focus)" workspace
     (lambda (focus)
       (faltoo-request-message (string-trim (concat "/compact " focus)) nil nil nil workspace))
     t)))

(defun faltoo-claude--models (workspace)
  "Return Claude's models for WORKSPACE with the current model and effort."
  (faltoo-bridge-claude-request workspace "models"))

(defun faltoo-claude-model ()
  "Switch the Claude model for this session; the current one is annotated."
  (interactive)
  (let* ((workspace (faltoo-active-workspace))
         (reply (faltoo-claude--models workspace))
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

(defun faltoo-claude-effort ()
  "Set Claude's reasoning effort from the levels the current model supports."
  (interactive)
  (let* ((workspace (faltoo-active-workspace))
         (reply (faltoo-claude--models workspace))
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

(defun faltoo-claude-btw ()
  "Ask Claude a side question, answered from an unsaved fork of the session.
The answer streams into a reusable buffer shown without taking focus."
  (interactive)
  (let ((workspace (faltoo-active-workspace)))
    (faltoo-popup-read "Side question" workspace
                       (lambda (question) (faltoo-claude--btw-ask workspace question)))))

(defun faltoo-claude--btw-ask (workspace question)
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

(defun faltoo-claude-status--pretty-json (text)
  "Return pretty JSON for TEXT, or TEXT when parsing fails."
  (with-temp-buffer
    (insert text)
    (condition-case nil
        (progn
          (json-pretty-print (point-min) (point-max))
          (string-trim (buffer-string)))
      (error text))))

(defun faltoo-claude-status--markdown (text)
  "Return pretty Markdown for Faltoo status TEXT."
  (mapconcat
   (lambda (line)
     (cond
      ((string-empty-p line) "")
      ((member line '("Session" "Session usage"))
       (format "---\n## %s" line))
      ((string-prefix-p "• last_usage=" line)
       (concat "- last_usage:\n```json\n"
               (faltoo-claude-status--pretty-json (substring line 13))
               "\n```"))
      ((string-prefix-p "• " line)
       (concat "- " (substring line 2)))
      (t line)))
   (split-string text "\n")
   "\n"))

(defun faltoo-claude-status ()
  "Show current Faltoo status in a temporary popup."
  (interactive)
  (let* ((status (faltoo-bridge-status (faltoo-active-workspace)))
         (buf (faltoo-popup-buffer "*Faltoo Status*" #'faltoo-popup-mode)))
    (with-current-buffer buf
      (setq default-directory (file-name-as-directory (alist-get 'workspace status)))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (faltoo-compose-insert-title "Faltoo Status")
        (insert "\n" (faltoo-claude-status--markdown (alist-get 'text status)))
        (faltoo-compose-insert-help "C-c C-k/C-g close")
        (goto-char (point-min))
        (setq buffer-read-only t)))
    (faltoo-popup-show buf 100 30)))

(defun faltoo-claude-resume (&optional session-id)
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

(defun faltoo-claude-agents ()
  "Open a sub-agent's conversation; on an `Agent:' line, that sub-agent."
  (interactive)
  (let* ((workspace (faltoo-active-workspace))
         (agents (or (faltoo-bridge-subagents workspace)
                     (user-error "No sub-agents in this Claude session")))
         (at-point (save-excursion
                     (beginning-of-line)
                     ;; The line may name the model: "> Agent (sonnet): description".
                     (and (looking-at "> Agent\\(?: ([^)]*)\\)?: \\(.*\\)$")
                          (match-string-no-properties 1))))
         (agent (or (cl-find at-point agents :test #'equal
                             :key (lambda (agent) (alist-get 'description agent)))
                    (faltoo-session-pick
                     "Sub-agent: " agents
                     (lambda (agent) (alist-get 'description agent))
                     (lambda (agent)
                       (concat "  " (string-join
                                     (seq-remove #'string-empty-p
                                                 (list (alist-get 'agent_type agent)
                                                       (alist-get 'model agent)
                                                       (alist-get 'modified agent)))
                                     " · ")))))))
    (faltoo-chat-show-messages
     (format "*Faltoo Agent: %s*" (alist-get 'description agent)) workspace
     (let ((id (alist-get 'id agent)))
       (lambda () (faltoo-bridge-subagent-messages id workspace))))))

(provide 'faltoo-claude)
;;; faltoo-claude.el ends here
