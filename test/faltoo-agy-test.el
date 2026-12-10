;;; faltoo-agy-test.el --- Antigravity connector specs -*- lexical-binding: t; -*-

(require 'faltoo-test-helper
         (expand-file-name "faltoo-test-helper.el" (file-name-directory load-file-name)))

(defun faltoo-agy-test--update (update)
  `((jsonrpc . "2.0") (method . "session/update") (params . ((sessionId . "s1") (update . ,update)))))

(defun faltoo-agy-test--chunk (kind text)
  (faltoo-agy-test--update `((sessionUpdate . ,kind) (content . ((type . "text") (text . ,text))))))

(defun faltoo-agy-test--tool (title)
  (faltoo-agy-test--update `((sessionUpdate . "tool_call") (toolCallId . ,title) (title . ,title)
                             (kind . "execute") (status . "in_progress"))))

(defconst faltoo-agy-test--options
  [((id . "model") (name . "Model") (category . "model") (type . "select") (currentValue . "neon")
    (options . [((value . "neon") (name . "Gemini Neon")) ((value . "carbon") (name . "Gemini Carbon"))]))])

(defmacro faltoo-agy-test--with-agy (agent &rest body)
  "Run BODY with a stand-in agy for `workspace', which uses the agy connector.
AGENT takes each request's method, params, and id and returns the messages
agy sends back. Binds `written', a function returning what Emacs wrote."
  (declare (indent 1))
  `(let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-agy" t))))
          (workspace (file-name-as-directory (expand-file-name "repo" root)))
          (faltoo-agy-command (expand-file-name "fake-agy" root))
          (faltoo-workspaces-file (expand-file-name "workspaces.eld" root))
          (faltoo-workspace-settings nil)
          (faltoo-agy-processes (make-hash-table :test #'equal))
          (faltoo-submitting-workspaces (make-hash-table :test #'equal))
          (faltoo-queue-paused-workspaces (make-hash-table :test #'equal))
          (faltoo-request-stream-flush-delay 0)
          (agent ,agent)
          (sent nil)
          (written (lambda () sent)))
     (make-directory workspace t)
     (write-region "#!/bin/sh\nexec cat >/dev/null\n" nil faltoo-agy-command nil 'silent)
     (set-file-modes faltoo-agy-command #o755)
     (faltoo-set-workspace-setting workspace 'connector 'agy)
     (unwind-protect
         (cl-letf (((symbol-function 'ding) #'ignore)
                   ((symbol-function 'faltoo-agy--write)
                    (lambda (process message)
                      ;; As agy reads it, with lists for arrays.
                      (setq message (json-parse-string (json-serialize message) :object-type 'alist
                                                       :array-type 'list :null-object nil :false-object nil))
                      (setq sent (append sent (list message)))
                      ;; agy answers requests, not notifications or replies.
                      (when (and (alist-get 'method message) (alist-get 'id message))
                        (faltoo-connector-read-lines
                         process
                         (mapconcat (lambda (reply) (concat (decode-coding-string (json-serialize reply) 'utf-8) "\n"))
                                    (funcall agent (alist-get 'method message) (alist-get 'params message)
                                             (alist-get 'id message))
                                    "")
                         #'faltoo-agy--handle)))))
           ,@body)
       (dolist (process (hash-table-values faltoo-agy-processes))
         (delete-process process))
       (dolist (name (list (faltoo-chat-buffer-name-for workspace) (faltoo-queue-buffer-name-for workspace)))
         (when (get-buffer name)
           ;; Queued text would ask before killing its buffer.
           (with-current-buffer name (let ((inhibit-read-only t)) (erase-buffer)))
           (kill-buffer name)))
       (delete-directory root t))))

(defun faltoo-agy-test--agent (prompt-replies &optional replay)
  "Return an agent opening session s1, replaying REPLAY on load.
PROMPT-REPLIES takes a prompt's text and request id and returns agy's messages."
  (lambda (method params id)
    (let ((reply (lambda (result) `((jsonrpc . "2.0") (id . ,id) (result . ,result)))))
      (pcase method
        ("initialize" (list (funcall reply '((protocolVersion . 1)))))
        ("session/new" (list (funcall reply `((sessionId . "s1") (configOptions . ,faltoo-agy-test--options)))))
        ("session/load" (append replay (list (funcall reply `((configOptions . ,faltoo-agy-test--options))))))
        ("session/prompt" (funcall prompt-replies (alist-get 'text (car (alist-get 'prompt params))) id))
        (_ (list (funcall reply nil)))))))

(defun faltoo-agy-test--receive (workspace message)
  "Deliver MESSAGE from WORKSPACE's agy."
  (with-current-buffer (process-buffer (gethash workspace faltoo-agy-processes))
    (faltoo-agy--handle message)))

(defun faltoo-agy-test--methods (messages)
  (delq nil (mapcar (lambda (message) (alist-get 'method message)) messages)))

(ert-deftest faltoo-agy-prompt-streams-its-answer-and-tools-and-approves-them ()
  "Scenario: A prompt to agy streams answer and tool lines, runs tools without asking, and is history."
  (faltoo-agy-test--with-agy
      (faltoo-agy-test--agent
       (lambda (_text id)
         ;; Given agy answers, asks to run a tool, then finishes.
         (list (faltoo-agy-test--chunk "agent_message_chunk" "Look")
               (faltoo-agy-test--chunk "agent_message_chunk" "ing.")
               (faltoo-agy-test--tool "ls /")
               '((jsonrpc . "2.0") (id . 99) (method . "session/request_permission")
                 (params . ((sessionId . "s1")
                            (options . [((optionId . "allow") (kind . "allow_once"))
                                        ((optionId . "deny") (kind . "reject_once"))]))))
               (faltoo-agy-test--chunk "agent_message_chunk" "Done.")
               `((jsonrpc . "2.0") (id . ,id) (result . ((stopReason . "end_turn")))))))
    (let (done)
      ;; When a prompt is sent.
      (faltoo-request-message "Fix it" nil (lambda (ok) (setq done ok)) nil workspace)

      ;; Then agy opened a new session, remembered for the workspace, and got the prompt.
      (should (equal (faltoo-agy-test--methods (funcall written))
                     '("initialize" "session/new" "session/prompt")))
      (should (equal (faltoo-workspace-setting workspace 'agy-session) "s1"))
      ;; And the tool was allowed.
      (should (equal (alist-get 'result (car (last (funcall written))))
                     '((outcome . ((outcome . "selected") (optionId . "allow"))))))
      ;; And the answer streamed into the transcript and finished.
      (with-current-buffer (faltoo-chat-buffer-name-for workspace)
        (should (string-match-p
                 (concat "# User\n\nFix it\n\n---\n# Assistant\n\n"
                         "> Submitted message\\. Waiting for assistant\\.\\.\\.\n\n"
                         "Looking\\.\n\n> Execute: ls /\n\nDone\\.")
                 (buffer-string))))
      (should (eq done t))
      ;; And the session's history holds it.
      (should (equal (faltoo-connector-history 'agy workspace nil)
                     '(((role . "user") (text . "Fix it")) ((role . "assistant") (text . "Looking."))
                       ((role . "tool") (text . "Execute: ls /")) ((role . "assistant") (text . "Done."))))))))

(ert-deftest faltoo-agy-history-is-the-loaded-session-replay ()
  "Scenario: A workspace's agy session loads on demand, and its replay is the history."
  (faltoo-agy-test--with-agy
      (faltoo-agy-test--agent
       #'ignore
       ;; Given agy replays a session whose messages arrive in chunks.
       (list (faltoo-agy-test--chunk "user_message_chunk" "Fix ")
             (faltoo-agy-test--chunk "user_message_chunk" "it")
             (faltoo-agy-test--tool "ls /")
             (faltoo-agy-test--chunk "agent_message_chunk" "Done")
             (faltoo-agy-test--chunk "agent_message_chunk" ".\n")
             (faltoo-agy-test--chunk "user_message_chunk" "Thanks")))
    ;; Then a workspace without a session has no history and starts no agy.
    (should-not (faltoo-connector-history 'agy workspace nil))
    (should-not (funcall written))
    ;; When the workspace has a session, its history loads it, joining chunks.
    (faltoo-set-workspace-setting workspace 'agy-session "s1")
    (should (equal (faltoo-connector-history 'agy workspace nil)
                   '(((role . "user") (text . "Fix it")) ((role . "tool") (text . "Execute: ls /"))
                     ((role . "assistant") (text . "Done.")) ((role . "user") (text . "Thanks")))))
    (should (equal (alist-get 'sessionId (alist-get 'params (nth 1 (funcall written)))) "s1"))
    ;; And the last turns are the last user messages on.
    (should (equal (faltoo-connector-history 'agy workspace 1) '(((role . "user") (text . "Thanks")))))))

(ert-deftest faltoo-agy-cancel-and-failures-end-the-answer ()
  "Scenario: A cancelled prompt reads as cancelled; other stops and errors show why."
  (pcase-dolist (`(,result ,shown)
                 '((((result . ((stopReason . "cancelled")))) "> Cancelled\\.")
                   (((result . ((stopReason . "refusal")))) "> Error: agy stopped: refusal")
                   (((error . ((code . -32603) (message . "Quota exceeded")))) "> Error: Quota exceeded")))
    (let (reply)
      (faltoo-agy-test--with-agy
          ;; Given agy holds its reply until the test sends it.
          (faltoo-agy-test--agent (lambda (_text id) (setq reply `((jsonrpc . "2.0") (id . ,id) ,@result)) nil))
        (let ((done 'pending))
          (faltoo-request-message "Run" nil (lambda (ok) (setq done ok)) nil workspace)
          ;; When cancelling, agy is told.
          (faltoo-request-cancel workspace)
          (should (equal (car (last (faltoo-agy-test--methods (funcall written)))) "session/cancel"))
          ;; Then its reply ends the answer, unsuccessfully.
          (faltoo-agy-test--receive workspace reply)
          (should-not done)
          (with-current-buffer (faltoo-chat-buffer-name-for workspace)
            (should (string-match-p shown (buffer-string)))))))))

(ert-deftest faltoo-agy-commands-come-from-agy ()
  "Scenario: C-c / offers agy's own commands and options besides session commands."
  (faltoo-agy-test--with-agy
      (faltoo-agy-test--agent
       (lambda (_text id) (list `((jsonrpc . "2.0") (id . ,id) (result . ((stopReason . "end_turn"))))))
       (list (faltoo-agy-test--update
              '((sessionUpdate . "available_commands_update")
                (availableCommands . [((name . "compact") (description . "Compact the conversation now."))])))))
    (faltoo-set-workspace-setting workspace 'agy-session "s1")
    (cl-letf (((symbol-function 'faltoo-workspace) (lambda () workspace))
              ((symbol-function 'faltoo-popup-read) (lambda (_title _workspace on-submit &rest _)
                                                      (funcall on-submit "keep the plan")))
              ((symbol-function 'completing-read) (lambda (&rest _) "Gemini Carbon")))
      (let ((commands (faltoo-connector-commands 'agy workspace)))
        ;; Then agy's command and option sit beside the session commands, described.
        (should (equal (mapcar #'car commands) '("/reset" "/resume" "/status" "/model" "/compact")))
        (should (equal (documentation (cdr (assoc "/compact" commands))) "Compact the conversation now."))
        ;; When running agy's command, it is sent as a prompt with its text.
        (call-interactively (cdr (assoc "/compact" commands)))
        (should (equal (alist-get 'text (car (alist-get 'prompt (alist-get 'params (car (last (funcall written)))))))
                       "/compact keep the plan"))
        ;; When picking a model, agy sets it and the mode line names it.
        (call-interactively (cdr (assoc "/model" commands)))
        (should (equal (alist-get 'params (car (last (funcall written))))
                       '((sessionId . "s1") (configId . "model") (value . "carbon"))))
        (should (equal (faltoo-workspace-setting workspace 'model) "Gemini Carbon"))))))

(ert-deftest faltoo-agy-resume-and-reset-switch-the-workspace-session ()
  "Scenario: /resume lists this workspace's agy sessions only; /reset starts a new one."
  (let (labels)
    (faltoo-agy-test--with-agy
        (let ((open (faltoo-agy-test--agent #'ignore)))
          (lambda (method params id)
            (if (equal method "session/list")
                ;; agy lists every folder's sessions.
                `(((jsonrpc . "2.0") (id . ,id)
                   (result . ((sessions . [((sessionId . "s2") (cwd . ,(directory-file-name workspace))
                                            (title . "Review") (updatedAt . "2026-12-10T06:54:55Z"))
                                           ((sessionId . "other") (cwd . "/elsewhere") (title . "Other"))])))))
              (funcall open method params id))))
      (cl-letf (((symbol-function 'faltoo-workspace) (lambda () workspace))
                ((symbol-function 'faltoo-chat-refresh) #'ignore)
                ((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq labels (all-completions "" collection))
                   (car labels))))
        ;; When resuming.
        (faltoo-agy-resume)
        ;; Then only this workspace's session was offered, and it is loaded and remembered.
        (should (equal labels '("Review")))
        (should (equal (faltoo-workspace-setting workspace 'agy-session) "s2"))
        (should (equal (car (last (faltoo-agy-test--methods (funcall written)))) "session/load"))
        ;; When resetting, a new session replaces it.
        (faltoo-agy-reset)
        (should (equal (faltoo-workspace-setting workspace 'agy-session) "s1"))))))

(ert-deftest faltoo-agy-tool-summaries-describe-calls-by-their-input ()
  "Scenario: agy tool lines use the call's input, not its raw title, with repo paths relative."
  (let ((workspace "/repo/"))
    (pcase-dolist (`(,update ,expected)
                   '((((kind . "execute") (title . "python3 -c '\n...'")
                       (rawInput . ((CommandLine . "python3 -c '\n...'") (toolSummary . "Probe agy acp"))))
                      "Execute: Probe agy acp")
                     ;; A blank summary falls through to the next key.
                     (((kind . "execute") (rawInput . ((toolSummary . "  ") (CommandLine . "git status"))))
                      "Execute: git status")
                     (((kind . "read") (title . "File docs/design.md") (rawInput . ((Path . "/repo/docs/design.md"))))
                      "Read: docs/design.md")
                     (((kind . "read") (title . "File ../../etc/hosts") (rawInput . ((Path . "/etc/hosts"))))
                      "Read: /etc/hosts")
                     ;; Without input, the first location stands in.
                     (((kind . "edit") (title . "File foo.el") (locations . (((path . "/repo/foo.el")))))
                      "Edit: foo.el")
                     (((kind . "read") (title . "")) "Read")))
      (should (equal (faltoo-agy--tool-summary update workspace) expected)))))

;;; faltoo-agy-test.el ends here
