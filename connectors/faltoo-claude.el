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

;;; Claude's files
;; Claude's session files are the history; Faltoo only remembers which session
;; each workspace uses, and the model and effort picked for a session.

(defcustom faltoo-claude-home
  (expand-file-name (or (getenv "CLAUDE_CONFIG_DIR") "~/.claude"))
  "Claude Code's configuration directory, holding its session files."
  :type 'directory
  :group 'faltoo)

(defvar faltoo-claude--state-dir
  (expand-file-name "faltoo" (or (getenv "XDG_STATE_HOME") "~/.local/state"))
  "Where Faltoo remembers each workspace's session and each session's settings.")

(defconst faltoo-claude--background-notice "Claude continued in the background.")

(defconst faltoo-claude--tool-detail-keys
  '(description command file_path pattern path url query prompt skill)
  "Tool input keys whose first string value describes a tool call.")

(defun faltoo-claude--read-json (file)
  "Return FILE's JSON object as a hash table; an empty one when it is missing."
  (if (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (json-parse-buffer :object-type 'hash-table))
    (make-hash-table :test #'equal)))

(defun faltoo-claude--write-json (file table)
  (make-directory (file-name-directory file) t)
  (with-temp-file file (insert (json-serialize table))))

(defun faltoo-claude--uuid ()
  "Return a random version 4 UUID, as Claude names sessions."
  (let ((hex (md5 (format "%s%s%s" (random) (float-time) (emacs-pid)))))
    (format "%s-%s-4%s-%s%s-%s" (substring hex 0 8) (substring hex 8 12) (substring hex 13 16)
            (nth (random 4) '("8" "9" "a" "b")) (substring hex 17 20) (substring hex 20 32))))

(defun faltoo-claude--project-dir (workspace)
  ;; Claude names project folders after the cwd with non-alphanumerics dashed.
  (expand-file-name (replace-regexp-in-string "[^A-Za-z0-9]" "-" (directory-file-name workspace))
                    (expand-file-name "projects" faltoo-claude-home)))

(defun faltoo-claude--session-file (workspace session-id)
  (expand-file-name (concat session-id ".jsonl") (faltoo-claude--project-dir workspace)))

(defun faltoo-claude--sessions-file ()
  (expand-file-name "claude-sessions.json" faltoo-claude--state-dir))

(defun faltoo-claude--set-session-id (workspace session-id)
  (let ((state (faltoo-claude--read-json (faltoo-claude--sessions-file))))
    (puthash (directory-file-name workspace) session-id state)
    (faltoo-claude--write-json (faltoo-claude--sessions-file) state)))

(defun faltoo-claude--session-files (workspace)
  "Return WORKSPACE's session files, newest first."
  (let ((dir (faltoo-claude--project-dir workspace)))
    (and (file-directory-p dir)
         (sort (directory-files dir t "\\.jsonl\\'")
               (lambda (a b) (time-less-p (file-attribute-modification-time (file-attributes b))
                                          (file-attribute-modification-time (file-attributes a))))))))

(defun faltoo-claude--session-id (workspace)
  "Return WORKSPACE's session, continuing Claude's latest when Faltoo chose none."
  (or (gethash (directory-file-name workspace) (faltoo-claude--read-json (faltoo-claude--sessions-file)))
      (let* ((latest (car (faltoo-claude--session-files workspace)))
             (session-id (if latest (file-name-base latest) (faltoo-claude--uuid))))
        (faltoo-claude--set-session-id workspace session-id)
        session-id)))

(defun faltoo-claude--settings-file ()
  (expand-file-name "claude-session-settings.json" faltoo-claude--state-dir))

(defun faltoo-claude--session-settings (session-id)
  "Return the model and effort picked for SESSION-ID; resuming forgets the effort."
  (gethash session-id (faltoo-claude--read-json (faltoo-claude--settings-file))
           (make-hash-table :test #'equal)))

(defun faltoo-claude--set-session-setting (session-id key value)
  (let* ((settings (faltoo-claude--read-json (faltoo-claude--settings-file)))
         (session (or (gethash session-id settings) (make-hash-table :test #'equal))))
    (puthash key value session)
    (puthash session-id session settings)
    (faltoo-claude--write-json (faltoo-claude--settings-file) settings)))

(defun faltoo-claude--records (file)
  "Return FILE's JSON records, one per line, as alists."
  (with-temp-buffer
    (insert-file-contents file)
    (let (records)
      (while (not (eobp))
        (let ((end (line-end-position)))
          (unless (= (point) end)
            (push (json-parse-string (buffer-substring-no-properties (point) end)
                                     :object-type 'alist :array-type 'list
                                     :null-object nil :false-object nil)
                  records))
          (goto-char (min (1+ end) (point-max)))))
      (nreverse records))))

(defun faltoo-claude--content-text (content)
  "Return the text of message CONTENT, a string or a list of blocks."
  (if (stringp content)
      content
    (mapconcat (lambda (block) (alist-get 'text block))
               (seq-filter (lambda (block) (equal (alist-get 'type block) "text")) content)
               "\n")))

(defun faltoo-claude--tool-summary (block workspace)
  "Return a one-line summary of tool-use BLOCK, with WORKSPACE paths made relative."
  (let* ((input (alist-get 'input block))
         (key (seq-find (lambda (key) (stringp (alist-get key input))) faltoo-claude--tool-detail-keys))
         (detail (if key (alist-get key input) ""))
         (name (alist-get 'name block)))
    (when (and (memq key '(file_path path)) (string-prefix-p (file-name-as-directory workspace) detail))
      (setq detail (file-relative-name detail workspace)))
    (setq detail (truncate-string-to-width (string-join (split-string detail) " ") 200))
    (when (member name '("Agent" "Task"))
      ;; The model asked for, else the type whose definition (or the parent) decides.
      (setq name (format "%s (%s)" name (or (alist-get 'model input)
                                            (concat (or (alist-get 'subagent_type input) "agent")
                                                    " · default model")))))
    (if (string-empty-p detail) name (format "%s: %s" name detail))))

(defun faltoo-claude--notice (text)
  "Return the summary of <task-notification> TEXT, or the generic notice."
  (if (string-match "<summary>\\(\\(?:.\\|\n\\)*?\\)</summary>" text)
      (match-string 1 text)
    faltoo-claude--background-notice))

(defun faltoo-claude--background-text (summary)
  ;; The transcript renders this as a Background Update heading.
  (format "# Background update\n\nsource: Claude Code\n\n## message\n%s" summary))

(defun faltoo-claude--compaction-text (trigger pre post)
  (format "%s: %s → %s tokens"
          (if (equal trigger "auto") "Context compacted automatically" "Conversation compacted")
          (faltoo-claude--thousands pre) (faltoo-claude--thousands post)))

(defun faltoo-claude--thousands (number)
  (let ((text (number-to-string number)))
    (while (string-match "\\([0-9]\\)\\([0-9]\\{3\\}\\)\\(,\\|\\'\\)" text)
      (setq text (replace-match "\\1,\\2\\3" t nil text)))
    text))

(defun faltoo-claude--local-output (text)
  "Return the output in a <local-command-stdout> record TEXT, or nil."
  (and (string-match "\\`<local-command-stdout>\\(\\(?:.\\|\n\\)*\\)</local-command-stdout>\\'" text)
       (string-trim (match-string 1 text))))

(defun faltoo-claude--history (file workspace &optional sidechain)
  "Render session FILE as messages, the way the live stream shows it.
SIDECHAIN selects a sub-agent's records instead of the main conversation's."
  (let (messages)
    (cl-flet ((add (role text) (push `((role . ,role) (text . ,text)) messages)))
      (dolist (item (and (file-exists-p file) (faltoo-claude--records file)))
        (let ((attachment (alist-get 'attachment item))
              (type (alist-get 'type item)))
          (cond
           ((equal (alist-get 'subtype item) "local_command")
            ;; A typed command's output, answered live by a synthetic message.
            (when-let* ((output (faltoo-claude--local-output (string-trim (alist-get 'content item)))))
              (add "assistant" output)))
           ((equal (alist-get 'subtype item) "compact_boundary")
            (let ((meta (alist-get 'compactMetadata item)))
              (add "tool" (faltoo-claude--compaction-text (alist-get 'trigger meta)
                                                          (or (alist-get 'preTokens meta) 0)
                                                          (or (alist-get 'postTokens meta) 0)))))
           ;; A steer Claude took mid-turn, shown inline live.
           ((equal (alist-get 'commandMode attachment) "prompt")
            (add "tool" (concat "Steer: " (alist-get 'prompt attachment))))
           ;; A notification Claude folded into a running turn, shown inline live.
           ((equal (alist-get 'commandMode attachment) "task-notification")
            (add "tool" (faltoo-claude--notice (alist-get 'prompt attachment))))
           ((or (not (member type '("user" "assistant")))
                (not (eq (and (alist-get 'isSidechain item) t) sidechain))
                (alist-get 'isMeta item)
                ;; The compaction line stands in for its long summary.
                (alist-get 'isCompactSummary item)))
           ((equal type "user")
            (let* ((text (string-trim (faltoo-claude--content-text
                                       (alist-get 'content (alist-get 'message item)))))
                   (output (faltoo-claude--local-output text)))
              (cond
               (output (add "tool" output))
               ((equal (alist-get 'kind (alist-get 'origin item)) "task-notification")
                (add "user" (faltoo-claude--background-text (faltoo-claude--notice text))))
               ;; A typed slash command is stored as tags; a prompt merely quoting them is not.
               ((and (string-prefix-p "<command-" text)
                     (string-match "<command-name>\\(.*?\\)</command-name>" text))
                (let ((name (match-string 1 text)))
                  (add "user" (string-trim
                               (concat name " " (and (string-match "<command-args>\\(\\(?:.\\|\n\\)*?\\)</command-args>" text)
                                                     (match-string 1 text)))))))
               ((or (string-empty-p text) (string-prefix-p "[Request interrupted" text)))
               (t (add "user" text)))))
           (t
            (dolist (block (alist-get 'content (alist-get 'message item)))
              (pcase (alist-get 'type block)
                ("text" (unless (string-blank-p (alist-get 'text block))
                          (add "assistant" (string-trim (alist-get 'text block)))))
                ("tool_use" (add "tool" (faltoo-claude--tool-summary block workspace))))))))))
    (nreverse messages)))

(defun faltoo-claude--last-turns (messages turns)
  "Return MESSAGES from the TURNS-th last user message on, or all of them."
  (let ((users (cl-loop for message in messages for index from 0
                        when (equal (alist-get 'role message) "user") collect index)))
    (if (and turns (>= (length users) turns))
        (nthcdr (nth (- (length users) turns) users) messages)
      messages)))

(defun faltoo-claude--title (file)
  "Return session FILE's resume title, or nil when it has no messages yet."
  (let (custom ai prompt)
    (dolist (item (faltoo-claude--records file))
      (setq custom (or (alist-get 'customTitle item) custom)
            ai (or (alist-get 'aiTitle item) ai))
      (when (and (not prompt) (equal (alist-get 'type item) "user") (not (alist-get 'isMeta item)))
        (let ((text (string-trim (faltoo-claude--content-text (alist-get 'content (alist-get 'message item))))))
          (unless (string-empty-p text) (setq prompt text)))))
    (and prompt (truncate-string-to-width (string-join (split-string (or custom ai prompt)) " ") 60))))

(defun faltoo-claude--modified (file)
  (format-time-string "%-d %b %H:%M" (file-attribute-modification-time (file-attributes file))))

(defun faltoo-claude--subagent-dir (workspace)
  (expand-file-name "subagents" (file-name-sans-extension
                                 (faltoo-claude--session-file workspace (faltoo-claude--session-id workspace)))))

(defun faltoo-claude--subagents (workspace)
  "Return WORKSPACE's current sub-agents, newest first."
  (let ((dir (faltoo-claude--subagent-dir workspace)))
    (cl-loop for meta in (and (file-directory-p dir) (directory-files dir t "\\`agent-.*\\.meta\\.json\\'"))
             for file = (concat (string-remove-suffix ".meta.json" meta) ".jsonl")
             when (file-exists-p file)
             collect (let ((info (faltoo-claude--read-json meta)))
                       `((id . ,(string-remove-prefix "agent-" (file-name-base file)))
                         (description . ,(or (gethash "description" info) (file-name-base file)))
                         (agent_type . ,(or (gethash "agentType" info) ""))
                         ;; Replies record the model that answered.
                         (model . ,(or (alist-get 'model (alist-get 'message (car (last (seq-filter
                                                                                         (lambda (item) (equal (alist-get 'type item) "assistant"))
                                                                                         (faltoo-claude--records file))))))
                                       ""))
                         (modified . ,(faltoo-claude--modified file))
                         (time . ,(file-attribute-modification-time (file-attributes file)))))
             into agents
             finally return (sort agents (lambda (a b) (time-less-p (alist-get 'time b) (alist-get 'time a)))))))

;;; The interface

(cl-defmethod faltoo-connector-send ((_ (eql claude)) workspace text on-event on-done)
  ;; Claude echoes the prompt when its turn starts; the turn streams to these.
  (puthash workspace (list :text text :on-event on-event :on-done on-done) faltoo-claude-prompts)
  (faltoo-bridge-claude-send workspace text))

(cl-defmethod faltoo-connector-cancel ((_ (eql claude)) workspace)
  (faltoo-bridge-cancel-stream (gethash workspace faltoo-bridge-daemons)))

(cl-defmethod faltoo-connector-history ((_ (eql claude)) workspace turns)
  (faltoo-claude--last-turns
   (faltoo-claude--history
    (faltoo-claude--session-file workspace (faltoo-claude--session-id workspace)) workspace)
   turns))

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

(defun faltoo-claude--switch-session (workspace session-id)
  "Make SESSION-ID WORKSPACE's session; the next prompt starts Claude on it."
  (faltoo-bridge-stop-daemon workspace)
  (faltoo-claude--set-session-id workspace session-id)
  (faltoo-chat-refresh workspace))

(defun faltoo-claude-reset ()
  "Start a fresh session for the current workspace."
  (interactive)
  (faltoo-claude--switch-session (faltoo-active-workspace) (faltoo-claude--uuid))
  (message "Faltoo session reset"))

(defun faltoo-claude-name (name)
  "Name the current session NAME, as the CLI's /rename does."
  (interactive (list (read-string "Session name: ")))
  (let* ((workspace (faltoo-active-workspace))
         (session-id (faltoo-claude--session-id workspace))
         (file (faltoo-claude--session-file workspace session-id)))
    ;; Claude can neither resume nor reuse the id of a file without messages.
    (unless (file-exists-p file)
      (user-error "Send a message before naming this session"))
    (write-region (concat (json-serialize `((type . "custom-title") (customTitle . ,name)
                                            (sessionId . ,session-id)))
                          "\n")
                  nil file 'append 'silent)
    (faltoo-chat-refresh workspace)
    (message "Faltoo session named: %s" name)))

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

(defun faltoo-claude-status ()
  "Show the current session, its model, and its context size."
  (interactive)
  (let* ((workspace (faltoo-active-workspace))
         (session-id (faltoo-claude--session-id workspace))
         (file (faltoo-claude--session-file workspace session-id))
         (records (and (file-exists-p file) (faltoo-claude--records file)))
         (reply (alist-get 'message (car (last (seq-filter (lambda (item) (equal (alist-get 'type item) "assistant"))
                                                           records)))))
         (usage (alist-get 'usage reply))
         (buf (faltoo-popup-buffer "*Faltoo Status*" #'faltoo-popup-mode)))
    (with-current-buffer buf
      (setq default-directory workspace)
      (let ((inhibit-read-only t))
        (faltoo-compose-insert-title "Faltoo Status")
        (insert "\n---\n## Session\n"
                (format "- session_id=%s\n- name=%s\n- workspace=%s\n- messages_path=%s\n"
                        session-id (or (and records (faltoo-claude--title file)) "") workspace file))
        (when usage
          (insert "\n---\n## Session usage\n"
                  (format "- model=%s\n- context_tokens=%s\n- last_usage:\n```json\n%s\n```\n"
                          (alist-get 'model reply)
                          (faltoo-claude--thousands (+ (or (alist-get 'input_tokens usage) 0)
                                                       (or (alist-get 'cache_read_input_tokens usage) 0)
                                                       (or (alist-get 'cache_creation_input_tokens usage) 0)))
                          (with-temp-buffer
                            (insert (json-serialize usage))
                            (json-pretty-print-buffer)
                            (string-trim (buffer-string))))))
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
              (file-name-base
               (faltoo-session-pick
                "Resume session: "
                ;; Sessions without a message yet have nothing to resume.
                (seq-filter #'faltoo-claude--title (faltoo-claude--session-files workspace))
                #'faltoo-claude--title
                (lambda (file) (format "  %s · %s" (faltoo-claude--modified file)
                                       (string-limit (file-name-base file) 8)))
                (lambda (file) (string-limit (file-name-base file) 8)))))))
    (faltoo-claude--switch-session workspace session-id)
    (message "Faltoo session resumed: %s" session-id)))

(defun faltoo-claude-agents ()
  "Open a sub-agent's conversation; on an `Agent:' line, that sub-agent."
  (interactive)
  (let* ((workspace (faltoo-active-workspace))
         (agents (or (faltoo-claude--subagents workspace)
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
       (lambda () (faltoo-claude--history (expand-file-name (format "agent-%s.jsonl" id)
                                                            (faltoo-claude--subagent-dir workspace))
                                          workspace t))))))

(provide 'faltoo-claude)
;;; faltoo-claude.el ends here
