;;; faltoo-agy.el --- Antigravity connector over ACP -*- lexical-binding: t; -*-

;; `agy acp' speaks the Agent Client Protocol, JSON-RPC over stdio
;; (https://agentclientprotocol.com). One process per workspace holds its
;; session. Loading a session replays it as updates, so the updates recorded
;; since are the history.

(require 'cl-lib)
(require 'subr-x)
(require 'faltoo-core)
(require 'faltoo-connector)
(require 'faltoo-ui)
(require 'faltoo-chat)
(require 'faltoo-request)
(require 'faltoo-session)

(defcustom faltoo-agy-command "agy"
  "Antigravity CLI command."
  :type 'string
  :group 'faltoo)

(add-to-list 'faltoo-connectors '(agy . "Gemini"))

(defvar faltoo-agy-processes (make-hash-table :test #'equal)
  "Each workspace's live `agy acp' process.")

;;; The process
;; Each process's buffer holds its state as buffer-local variables.

(defvar-local faltoo-agy--workspace nil)
(defvar-local faltoo-agy--session nil)
(defvar-local faltoo-agy--next-id 0)
(defvar-local faltoo-agy--replies nil
  "Pending requests: id to the function taking the response.")
(defvar-local faltoo-agy--messages nil
  "The session as history messages, newest first.")
(defvar-local faltoo-agy--turn nil
  "The running prompt's (ON-EVENT . ON-DONE).")
(defvar-local faltoo-agy--commands nil)
(defvar-local faltoo-agy--options nil
  "The session's config options, e.g. its model.")
(defvar-local faltoo-agy--title nil)
(defvar-local faltoo-agy--usage nil)
(defvar-local faltoo-agy--stderr nil)

(defun faltoo-agy--write (process message)
  (process-send-string process (concat (json-serialize `((jsonrpc . "2.0") ,@message)) "\n")))

(defun faltoo-agy--request (process method params on-reply)
  "Send request METHOD with PARAMS to PROCESS.
ON-REPLY takes the response, in PROCESS's buffer."
  (with-current-buffer (process-buffer process)
    (let ((id (cl-incf faltoo-agy--next-id)))
      (puthash id on-reply faltoo-agy--replies)
      (faltoo-agy--write process `((id . ,id) (method . ,method) (params . ,params))))))

(defun faltoo-agy--call (process method params)
  "Return the result of request METHOD, waiting for it; signal its error."
  (let (reply)
    (faltoo-agy--request process method params (lambda (response) (setq reply response)))
    (with-timeout (60 (user-error "agy did not answer %s" method))
      (while (not reply)
        ;; Its sentinel shows why it exited.
        (unless (process-live-p process)
          (user-error "agy exited"))
        (accept-process-output process 0.05)))
    (when-let* ((error (alist-get 'error reply)))
      (user-error "agy: %s" (alist-get 'message error)))
    (alist-get 'result reply)))

(defun faltoo-agy--process (workspace)
  "Return WORKSPACE's live agy, starting it on the workspace's session."
  (let ((process (gethash workspace faltoo-agy-processes)))
    (if (process-live-p process)
        process
      (let* ((default-directory workspace)
             (stderr (make-pipe-process :name "faltoo-agy-stderr" :noquery t :sentinel #'ignore
                                        :buffer (generate-new-buffer " *faltoo-agy-stderr*")))
             (process (make-process
                       :name "faltoo-agy"
                       :buffer (generate-new-buffer (format " *faltoo-agy: %s*" workspace))
                       :command (list faltoo-agy-command "acp")
                       :coding 'utf-8-unix
                       :connection-type 'pipe
                       :noquery t
                       :stderr stderr
                       :filter (lambda (process chunk)
                                 (faltoo-connector-read-lines process chunk #'faltoo-agy--handle))
                       :sentinel #'faltoo-agy--sentinel)))
        (with-current-buffer (process-buffer process)
          (setq faltoo-agy--workspace workspace
                faltoo-agy--replies (make-hash-table)
                faltoo-agy--stderr (process-buffer stderr)))
        (puthash workspace process faltoo-agy-processes)
        (faltoo-agy--call process "initialize"
                          `((protocolVersion . 1) (clientCapabilities . ,(make-hash-table))))
        (faltoo-agy--open process (faltoo-workspace-setting workspace 'agy-session))
        process))))

(defun faltoo-agy--open (process session-id)
  "Open SESSION-ID, or a new session, in PROCESS as its workspace's session."
  (with-current-buffer (process-buffer process)
    ;; Loading replays the session into the history.
    (setq faltoo-agy--messages nil)
    (let ((result (faltoo-agy--call process (if session-id "session/load" "session/new")
                                    `(,@(and session-id `((sessionId . ,session-id)))
                                      (cwd . ,(directory-file-name faltoo-agy--workspace))
                                      (mcpServers . [])))))
      (setq faltoo-agy--session (or session-id (alist-get 'sessionId result))
            faltoo-agy--options (alist-get 'configOptions result))
      (faltoo-set-workspace-setting faltoo-agy--workspace 'agy-session faltoo-agy--session))))

(defun faltoo-agy--sentinel (process event)
  (unless (process-live-p process)
    (with-current-buffer (process-buffer process)
      (let ((error (string-trim (with-current-buffer faltoo-agy--stderr (buffer-string)))))
        (when (string-empty-p error)
          (setq error (string-trim event)))
        (when (eq process (gethash faltoo-agy--workspace faltoo-agy-processes))
          (remhash faltoo-agy--workspace faltoo-agy-processes))
        (message "agy exited: %s" error)
        ;; The running prompt ends with agy's last words.
        (when faltoo-agy--turn
          (funcall (car faltoo-agy--turn) `((classes . "error") (text . ,(concat "agy exited: " error))))
          (funcall (cdr faltoo-agy--turn) nil)))
      (kill-buffer faltoo-agy--stderr)
      (kill-buffer))))

;;; agy's messages

(defun faltoo-agy--handle (message)
  "Handle one JSON-RPC MESSAGE from agy, in its process buffer."
  (let ((method (alist-get 'method message))
        (id (alist-get 'id message))
        (process (get-buffer-process (current-buffer))))
    (cond
     ;; A response to one of Emacs's requests.
     ((not method)
      (funcall (gethash id faltoo-agy--replies) message)
      (remhash id faltoo-agy--replies))
     ;; Faltoo runs CLIs without asking, as Claude runs with bypassPermissions.
     ((equal method "session/request_permission")
      (let ((option (seq-find (lambda (option) (string-prefix-p "allow" (alist-get 'kind option)))
                              (alist-get 'options (alist-get 'params message)))))
        (faltoo-agy--write process `((id . ,id)
                                     (result . ((outcome . ((outcome . "selected")
                                                            (optionId . ,(alist-get 'optionId option))))))))))
     ;; Emacs offers agy no other methods, e.g. file access.
     (id (faltoo-agy--write process `((id . ,id) (error . ((code . -32601) (message . "Method not found"))))))
     ((equal method "session/update")
      (faltoo-agy--update (alist-get 'update (alist-get 'params message)))))))

(defconst faltoo-agy--tool-detail-keys
  '(toolSummary description Path path file_path CommandLine command query pattern url Role Prompt prompt)
  "Tool input keys whose first non-blank string describes a tool call.")

(defun faltoo-agy--tool-summary (update workspace)
  "Return a one-line summary of tool-call UPDATE, WORKSPACE paths made relative.
ACP's title is a fallback: agy's titles are raw multi-line commands or paths
relative to its own folder."
  (let* ((input (alist-get 'rawInput update))
         (key (seq-find (lambda (key)
                          (let ((value (alist-get key input)))
                            (and (stringp value) (not (string-blank-p value)))))
                        faltoo-agy--tool-detail-keys))
         (location (alist-get 'path (car (alist-get 'locations update)))))
    (faltoo-connector-tool-line (capitalize (or (alist-get 'kind update) "other"))
                                (if key (alist-get key input) (or location (alist-get 'title update)))
                                workspace
                                (if key (memq key '(Path path file_path)) location))))

(defun faltoo-agy--update (update)
  "Record session UPDATE in the history, and stream it into the running prompt."
  (let ((text (alist-get 'text (alist-get 'content update))))
    (pcase (alist-get 'sessionUpdate update)
      ;; Only text chunks; images and other content have none.
      ((and "user_message_chunk" (guard text)) (faltoo-agy--add "user" text))
      ((and "agent_message_chunk" (guard text))
       (faltoo-agy--add "assistant" text)
       (faltoo-agy--emit "answer" text))
      ("tool_call"
       (let ((summary (faltoo-agy--tool-summary update faltoo-agy--workspace)))
         (push `((role . "tool") (text . ,summary)) faltoo-agy--messages)
         (faltoo-agy--emit "tool" summary)))
      ("available_commands_update" (setq faltoo-agy--commands (alist-get 'availableCommands update)))
      ("config_option_update" (setq faltoo-agy--options (alist-get 'configOptions update)))
      ("session_info_update" (setq faltoo-agy--title (or (alist-get 'title update) faltoo-agy--title)))
      ("usage_update" (setq faltoo-agy--usage update)))))

(defun faltoo-agy--add (role text)
  "Add TEXT to the history; a message's chunks join it."
  (if (equal role (alist-get 'role (car faltoo-agy--messages)))
      (setf (alist-get 'text (car faltoo-agy--messages))
            (concat (alist-get 'text (car faltoo-agy--messages)) text))
    (push `((role . ,role) (text . ,text)) faltoo-agy--messages)))

(defun faltoo-agy--emit (classes text)
  ;; Replays while loading a session have no prompt to stream into.
  (when faltoo-agy--turn
    (funcall (car faltoo-agy--turn) `((classes . ,classes) (text . ,text)))))

;;; The interface

(cl-defmethod faltoo-connector-send ((_ (eql agy)) workspace text on-event on-done)
  (let ((process (faltoo-agy--process workspace)))
    (with-current-buffer (process-buffer process)
      ;; Pushed, not added: a prompt never joins an unanswered one.
      (push `((role . "user") (text . ,text)) faltoo-agy--messages)
      (setq faltoo-agy--turn (cons on-event on-done))
      (faltoo-agy--request
       process "session/prompt" `((sessionId . ,faltoo-agy--session) (prompt . [((type . "text") (text . ,text))]))
       (lambda (response)
         (let ((reason (alist-get 'stopReason (alist-get 'result response))))
           (pcase reason
             ("end_turn")
             ("cancelled" (faltoo-agy--emit "status" "Cancelled."))
             (_ (faltoo-agy--emit "error" (or (alist-get 'message (alist-get 'error response))
                                              (format "agy stopped: %s" reason)))))
           (funcall (cdr (prog1 faltoo-agy--turn (setq faltoo-agy--turn nil)))
                    (equal reason "end_turn"))))))))

(cl-defmethod faltoo-connector-cancel ((_ (eql agy)) workspace)
  (let ((process (gethash workspace faltoo-agy-processes)))
    (faltoo-agy--write process `((method . "session/cancel")
                                 (params . ((sessionId . ,(buffer-local-value 'faltoo-agy--session
                                                                              (process-buffer process)))))))))

(cl-defmethod faltoo-connector-history ((_ (eql agy)) workspace turns)
  ;; A workspace without a session has no history, so showing it starts no agy.
  (when (or (gethash workspace faltoo-agy-processes) (faltoo-workspace-setting workspace 'agy-session))
    (faltoo-connector-last-turns
     (mapcar (lambda (message) `((role . ,(alist-get 'role message)) (text . ,(string-trim (alist-get 'text message)))))
             (reverse (buffer-local-value 'faltoo-agy--messages (process-buffer (faltoo-agy--process workspace)))))
     turns)))

(cl-defmethod faltoo-connector-commands ((_ (eql agy)) workspace)
  (with-current-buffer (process-buffer (faltoo-agy--process workspace))
    (append
     '(("/reset" . faltoo-agy-reset)
       ("/resume" . faltoo-agy-resume)
       ("/status" . faltoo-agy-status))
     ;; agy's config options, e.g. model, thought level, and mode.
     (mapcar (lambda (option)
               (cons (concat "/" (alist-get 'id option))
                     (lambda ()
                       (:documentation (format "Set agy's %s." (downcase (alist-get 'name option))))
                       (interactive)
                       (faltoo-agy--set-option workspace option))))
             faltoo-agy--options)
     ;; agy's own commands run from prompt text.
     (mapcar (lambda (command)
               (let ((name (concat "/" (alist-get 'name command))))
                 (cons name
                       (lambda ()
                         (:documentation (alist-get 'description command))
                         (interactive)
                         (faltoo-popup-read (concat name " (optional text)") workspace
                                            (lambda (text)
                                              (faltoo-request-message (string-trim (concat name " " text))
                                                                      nil nil nil workspace))
                                            t)))))
             faltoo-agy--commands))))

;;; Commands

(defun faltoo-agy--set-option (workspace option)
  "Set config OPTION to a picked value; the current one is annotated."
  (let ((process (faltoo-agy--process workspace))
        (choice (faltoo-session-pick (format "%s: " (alist-get 'name option)) (alist-get 'options option)
                                     (lambda (choice) (alist-get 'name choice))
                                     (lambda (choice) (and (equal (alist-get 'value choice)
                                                                  (alist-get 'currentValue option))
                                                           "  current")))))
    (with-current-buffer (process-buffer process)
      (setq faltoo-agy--options
            (alist-get 'configOptions
                       (faltoo-agy--call process "session/set_config_option"
                                         `((sessionId . ,faltoo-agy--session) (configId . ,(alist-get 'id option))
                                           (value . ,(alist-get 'value choice)))))))
    ;; The mode line shows the model picked.
    (when (equal (alist-get 'id option) "model")
      (faltoo-set-workspace-setting workspace 'model (alist-get 'name choice)))
    (message "agy %s: %s" (downcase (alist-get 'name option)) (alist-get 'name choice))))

(defun faltoo-agy--switch (workspace session-id)
  "Make SESSION-ID, or a new session, WORKSPACE's session and show it."
  ;; The running answer belongs to the current session.
  (when (faltoo-workspace-submitting-p workspace)
    (user-error "Wait for the running answer to finish"))
  (faltoo-agy--open (faltoo-agy--process workspace) session-id)
  ;; The model picked belongs to the session left.
  (faltoo-set-workspace-setting workspace 'model nil)
  (faltoo-chat-refresh workspace))

(defun faltoo-agy-reset ()
  "Start a new agy session for the current workspace."
  (interactive)
  (faltoo-agy--switch (faltoo-workspace) nil)
  (message "agy session reset"))

(defun faltoo-agy-resume ()
  "Resume a picked agy session of the current workspace."
  (interactive)
  (let* ((workspace (faltoo-workspace))
         ;; agy lists every folder's sessions, ignoring the cwd filter.
         (sessions (seq-filter (lambda (session) (equal (file-name-as-directory (file-truename (alist-get 'cwd session)))
                                                        workspace))
                               (alist-get 'sessions (faltoo-agy--call (faltoo-agy--process workspace) "session/list"
                                                                      `((cwd . ,(directory-file-name workspace)))))))
         (session (faltoo-session-pick "Resume session: "
                                       (or sessions (user-error "No agy sessions in this workspace"))
                                       (lambda (session) (or (alist-get 'title session) (alist-get 'sessionId session)))
                                       (lambda (session) (concat "  " (alist-get 'updatedAt session)))
                                       (lambda (session) (string-limit (alist-get 'sessionId session) 8)))))
    (faltoo-agy--switch workspace (alist-get 'sessionId session))
    (message "agy session resumed: %s" (alist-get 'sessionId session))))

(defun faltoo-agy-status ()
  "Show the agy session, its options, and its context use."
  (interactive)
  (with-current-buffer (process-buffer (faltoo-agy--process (faltoo-workspace)))
    (message "%s" (string-join
                   (append (list (or faltoo-agy--title "Untitled") faltoo-agy--session)
                           (mapcar (lambda (option) (format "%s %s" (alist-get 'id option) (alist-get 'currentValue option)))
                                   faltoo-agy--options)
                           (and faltoo-agy--usage
                                (list (format "context %d of %d tokens" (alist-get 'used faltoo-agy--usage)
                                              (alist-get 'size faltoo-agy--usage)))))
                   " · "))))

(provide 'faltoo-agy)
;;; faltoo-agy.el ends here
