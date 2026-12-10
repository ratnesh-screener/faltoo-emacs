;;; faltoo-claude.el --- Claude Code connector -*- lexical-binding: t; -*-

;; Claude Code over `claude -p' stream-json: one long-lived process per
;; workspace, so background tasks outlive turns and Claude can start turns of
;; its own. Claude's session files are the history.

(require 'cl-lib)
(require 'subr-x)
(require 'faltoo-core)
(require 'faltoo-connector)
(require 'json)
(require 'faltoo-ui)
(require 'faltoo-chat)
(require 'faltoo-queue)
(require 'faltoo-request)
(require 'faltoo-session)

(defcustom faltoo-claude-command "claude"
  "Claude Code command."
  :type 'string
  :group 'faltoo)

(defcustom faltoo-claude-context-warnings '(500000 750000)
  "Context sizes, in tokens, at which a workspace warns once each.
A compaction resets them; Claude itself auto-compacts near its limit."
  :type '(repeat integer)
  :group 'faltoo)

(defcustom faltoo-claude-idle-seconds 1800
  "Seconds an idle Claude process with no background tasks stays alive."
  :type 'integer
  :group 'faltoo)

;; A fork otherwise takes the question as the next message and resumes unfinished
;; work, e.g. relaunching a lost sub-agent. In the message, so the cache still hits.
(defconst faltoo-claude--btw-framing
  (concat "This is a side question about our conversation, asked while you may be working on "
          "something else. Answer it from what is already in the conversation, in one reply. "
          "Don't continue or resume any task, don't use tools, and don't start sub-agents."))

(add-to-list 'faltoo-connectors 'claude)

(defvar faltoo-claude-processes (make-hash-table :test #'equal)
  "Each workspace's live `claude' process.")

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

;;; The process
;; Each process's buffer holds its state as buffer-local variables, and its
;; output until a line is complete.

(defvar-local faltoo-claude--workspace nil)
(defvar-local faltoo-claude--sent nil
  "The prompt sent whose turn has not started: :text, :on-event, :on-done,
and :echoed once Claude echoed it.")
(defvar-local faltoo-claude--turn nil
  "The open turn's (ON-EVENT . ON-DONE), or nil between turns.")
(defvar-local faltoo-claude--command nil
  "The slash command sent; Claude does not echo it.")
(defvar-local faltoo-claude--steer nil
  "A steer written mid-turn; Claude echoes it where it takes it.")
(defvar-local faltoo-claude--prompted nil
  "Non-nil when the next turn answers a prompt, not Claude's own work.")
(defvar-local faltoo-claude--interrupting nil)
(defvar-local faltoo-claude--notice nil
  "Summary of the background task that may start Claude's next own turn.")
(defvar-local faltoo-claude--last-class nil)
(defvar-local faltoo-claude--context 0)
(defvar-local faltoo-claude--warned nil
  "Context warning levels already shown; a compaction clears them.")
(defvar-local faltoo-claude--background-tasks 0)
(defvar-local faltoo-claude--controls nil
  "Pending control requests: request id to the function taking the response.")
(defvar-local faltoo-claude--idle-timer nil)
(defvar-local faltoo-claude--stopping nil
  "Non-nil when Faltoo stopped the process, so its exit is no failure.")
(defvar-local faltoo-claude--stderr nil)

(defun faltoo-claude--start (workspace args &optional sent)
  "Start `claude' with ARGS for WORKSPACE and return the process.
SENT, when given, is a prompt already shown whose turn streams to its callbacks."
  (let* ((default-directory workspace)
         (buffer (generate-new-buffer (format " *faltoo-claude: %s*" workspace)))
         (stderr (make-pipe-process :name "faltoo-claude-stderr" :noquery t :sentinel #'ignore
                                    :buffer (generate-new-buffer " *faltoo-claude-stderr*")))
         (process (make-process
                   :name "faltoo-claude"
                   :buffer buffer
                   :command (cons (or (executable-find faltoo-claude-command)
                                      (user-error "Claude Code not found in PATH: %s" faltoo-claude-command))
                                  args)
                   :coding 'utf-8-unix
                   :connection-type 'pipe
                   :noquery t
                   :stderr stderr
                   :filter #'faltoo-claude--filter
                   :sentinel #'faltoo-claude--sentinel)))
    (with-current-buffer buffer
      (setq faltoo-claude--workspace workspace
            faltoo-claude--sent sent
            faltoo-claude--prompted (and sent t)
            faltoo-claude--notice faltoo-claude--background-notice
            faltoo-claude--controls (make-hash-table :test #'equal)
            faltoo-claude--stderr (process-buffer stderr)))
    process))

(defun faltoo-claude--process (workspace)
  "Return WORKSPACE's live `claude' process, starting one on its session."
  (let ((process (gethash workspace faltoo-claude-processes)))
    (if (process-live-p process)
        process
      (let* ((session-id (faltoo-claude--session-id workspace))
             (settings (faltoo-claude--session-settings session-id)))
        (puthash workspace
                 (faltoo-claude--start
                  workspace
                  (append (list "-p" "--input-format" "stream-json" "--output-format" "stream-json"
                                "--verbose" "--include-partial-messages" "--replay-user-messages"
                                "--permission-mode" "bypassPermissions"
                                (if (file-exists-p (faltoo-claude--session-file workspace session-id))
                                    "--resume" "--session-id")
                                session-id)
                          ;; Claude restores a resumed session's model but not its effort.
                          (mapcan (lambda (key) (when-let* ((value (gethash key settings)))
                                                  (list (concat "--" key) value)))
                                  '("model" "effort"))))
                 faltoo-claude-processes)))))

(defun faltoo-claude--write (process message)
  (process-send-string process (concat (json-serialize message) "\n")))

(defun faltoo-claude--filter (process chunk)
  "Handle each complete JSON line of PROCESS's output.
Tool results arrive as single lines of megabytes, so only new text is scanned."
  (with-current-buffer (process-buffer process)
    (goto-char (point-max))
    (let ((scan (point)))
      (insert chunk)
      (goto-char scan)
      (while (search-forward "\n" nil t)
        (let ((line (buffer-substring-no-properties (point-min) (1- (point)))))
          (delete-region (point-min) (point))
          (unless (string-blank-p line)
            (faltoo-claude--handle (json-parse-string line :object-type 'alist :array-type 'list
                                                      :null-object nil :false-object nil))))))
    (faltoo-claude--schedule-idle-stop process)))

(defun faltoo-claude--schedule-idle-stop (process)
  "Stop idle PROCESS after `faltoo-claude-idle-seconds' unless work remains."
  (when faltoo-claude--idle-timer (cancel-timer faltoo-claude--idle-timer))
  (setq faltoo-claude--idle-timer
        (and (eq process (gethash faltoo-claude--workspace faltoo-claude-processes))
             (not faltoo-claude--turn) (not faltoo-claude--sent) (zerop faltoo-claude--background-tasks)
             (run-at-time faltoo-claude-idle-seconds nil #'faltoo-claude--quit process))))

(defun faltoo-claude--quit (process)
  "Stop PROCESS without treating its exit as a failure."
  (when (process-live-p process)
    (with-current-buffer (process-buffer process)
      (setq faltoo-claude--stopping t))
    (delete-process process)))

(defun faltoo-claude--sentinel (process _event)
  (unless (process-live-p process)
    (let ((buffer (process-buffer process)))
      (with-current-buffer buffer
        (when faltoo-claude--idle-timer (cancel-timer faltoo-claude--idle-timer))
        (when (eq process (gethash faltoo-claude--workspace faltoo-claude-processes))
          (remhash faltoo-claude--workspace faltoo-claude-processes))
        (unless faltoo-claude--stopping
          (let ((error (string-trim (with-current-buffer faltoo-claude--stderr (buffer-string)))))
            (when (string-empty-p error)
              (setq error (format "Claude exited with code %d" (process-exit-status process))))
            (faltoo-claude--fail error)))
        (kill-buffer faltoo-claude--stderr))
      (kill-buffer buffer))))

(defun faltoo-claude--fail (error)
  "Fail the open turn and the unanswered prompt with ERROR.
The prompt returns to the queue, paused, as the failed answer pauses it."
  (when faltoo-claude--turn
    (faltoo-claude--emit "error" error)
    (faltoo-claude--complete nil))
  (when-let* ((sent faltoo-claude--sent))
    (setq faltoo-claude--sent nil)
    (funcall (plist-get sent :on-event) `((classes . "error") (text . ,error)))
    (funcall (plist-get sent :on-done) nil)
    ;; A /btw question has no queue to return to.
    (unless (plist-get sent :echoed)
      (faltoo-queue-add (plist-get sent :text) faltoo-claude--workspace))))

;;; Claude's stream
;; Every turn ends at Claude's result. Emacs sends one prompt at a time and
;; shows it when Claude echoes it. A turn without a prompt echo was started by
;; Claude, e.g. after a background task finished, and follows its notification.

(defun faltoo-claude--emit (classes text)
  (setq faltoo-claude--last-class classes)
  (funcall (car faltoo-claude--turn) `((classes . ,classes) (text . ,text))))

(defun faltoo-claude--complete (ok)
  (let ((on-done (cdr faltoo-claude--turn)))
    (setq faltoo-claude--turn nil
          faltoo-claude--interrupting nil
          faltoo-claude--command nil)
    (funcall on-done ok)))

(defun faltoo-claude--echo (text)
  "Note Claude's echo of prompt TEXT: the one sent, or a prompt from elsewhere."
  (if faltoo-claude--sent
      (setq faltoo-claude--sent (plist-put faltoo-claude--sent :echoed t))
    (faltoo-chat-append-message text faltoo-claude--workspace)))

(defun faltoo-claude--open-turn ()
  (let ((workspace faltoo-claude--workspace)
        (sent faltoo-claude--sent))
    (cond
     ;; Stands in for the echo Claude does not send for slash commands.
     (faltoo-claude--command (faltoo-claude--echo faltoo-claude--command))
     ((and (not faltoo-claude--prompted)
           ;; A sent prompt's section is already open; a heading would split it.
           (not (faltoo-workspace-submitting-p workspace)))
      (faltoo-chat-append-message (faltoo-claude--background-text faltoo-claude--notice) workspace)))
    (setq sent faltoo-claude--sent
          faltoo-claude--prompted nil
          faltoo-claude--notice faltoo-claude--background-notice
          faltoo-claude--last-class nil
          faltoo-claude--turn
          (cond
           ((plist-get sent :echoed)
            (setq faltoo-claude--sent nil)
            (cons (plist-get sent :on-event) (plist-get sent :on-done)))
           ;; Claude's own turn raced the sent prompt: stream into its open section.
           (sent (cons (plist-get sent :on-event) #'ignore))
           (t (faltoo-request-turn workspace))))))

(defun faltoo-claude--replay (text)
  "Handle Claude's replay of user record TEXT."
  (let ((output (faltoo-claude--local-output text)))
    (cond
     ;; Not a prompt, e.g. a model switch's output.
     (output (faltoo-request-status faltoo-claude--workspace output))
     ;; Claude folded a finished task into the running turn.
     ((string-prefix-p "<task-notification>" text)
      (setq faltoo-claude--notice (faltoo-claude--notice text))
      (when faltoo-claude--turn (faltoo-claude--emit "status" faltoo-claude--notice)))
     ;; Claude took the steer mid-turn: a line in the running answer.
     ((and faltoo-claude--turn (equal text faltoo-claude--steer))
      (setq faltoo-claude--steer nil)
      (faltoo-claude--emit "status" (concat "Steer: " text)))
     (t
      ;; Claude finished before taking the steer; it is the next prompt.
      (when (equal text faltoo-claude--steer) (setq faltoo-claude--steer nil))
      ;; Claude took the prompt mid-turn; the prompt starts the next turn.
      (when faltoo-claude--turn (faltoo-claude--complete t))
      (setq faltoo-claude--prompted t)
      (faltoo-claude--echo text)))))

(defun faltoo-claude--rate-limit-text (info)
  (when-let* ((windows (alist-get 'unifiedWindows info)))
    (concat "Remaining limit: "
            (mapconcat (lambda (window)
                         (format "%s = %d%%" (pcase (car window) ('five_hour "5h") ('seven_day "7d")
                                                    (name (symbol-name name)))
                                 (round (- 100 (* 100 (alist-get 'utilization (cdr window)))))))
                       windows ", "))))

(defun faltoo-claude--handle (message)
  "Handle one MESSAGE of Claude's stream, in its process buffer."
  (let ((type (alist-get 'type message))
        (subtype (alist-get 'subtype message)))
    (cond
     ((equal type "control_response")
      (let ((response (alist-get 'response message)))
        (when-let* ((id (alist-get 'request_id response))
                    (on-response (gethash id faltoo-claude--controls)))
          (remhash id faltoo-claude--controls)
          (funcall on-response response))))
     ((equal subtype "background_tasks_changed")
      (setq faltoo-claude--background-tasks (length (alist-get 'tasks message))))
     ((equal subtype "task_notification")
      (setq faltoo-claude--notice (or (alist-get 'summary message) faltoo-claude--background-notice)))
     ((equal subtype "compact_boundary")
      (let ((meta (alist-get 'compact_metadata message)))
        (unless faltoo-claude--turn (faltoo-claude--open-turn))
        (faltoo-claude--emit "status" (faltoo-claude--compaction-text
                                       (alist-get 'trigger meta) (alist-get 'pre_tokens meta)
                                       (alist-get 'post_tokens meta)))
        (setq faltoo-claude--warned nil
              faltoo-claude--context (alist-get 'post_tokens meta))))
     ((and (equal type "user") (alist-get 'isReplay message))
      ;; A command's own echoes, e.g. /compact's "Compacted" or a skill's expansion, are not prompts.
      (unless faltoo-claude--command
        (faltoo-claude--replay (string-trim (faltoo-claude--content-text
                                             (alist-get 'content (alist-get 'message message)))))))
     ;; Sub-agents' own messages and bookkeeping records stay out of the answer.
     ((or (alist-get 'parent_tool_use_id message)
          (not (member type '("stream_event" "assistant" "rate_limit_event" "result")))))
     ;; A failed /compact ends with a result and nothing else.
     ((and (not faltoo-claude--turn)
           (not (or (member type '("stream_event" "assistant"))
                    (and (equal type "result") faltoo-claude--command)))))
     (t
      (unless faltoo-claude--turn (faltoo-claude--open-turn))
      (pcase type
        ("stream_event"
         (let ((event (alist-get 'event message)))
           (pcase (alist-get 'type event)
             ("content_block_start"
              (when (and (equal (alist-get 'type (alist-get 'content_block event)) "text")
                         (equal faltoo-claude--last-class "answer"))
                (faltoo-claude--emit "answer" "\n\n")))
             ("content_block_delta"
              (let ((delta (alist-get 'delta event)))
                (when (equal (alist-get 'type delta) "text_delta")
                  (faltoo-claude--emit "answer" (alist-get 'text delta))))))))
        ("assistant"
         (let ((reply (alist-get 'message message)))
           (when-let* ((usage (alist-get 'usage reply)))
             (setq faltoo-claude--context
                   (apply #'+ (mapcar (lambda (key) (or (alist-get key usage) 0))
                                      '(input_tokens cache_creation_input_tokens
                                                     cache_read_input_tokens output_tokens)))))
           (dolist (block (alist-get 'content reply))
             (pcase (alist-get 'type block)
               ("tool_use" (faltoo-claude--emit "tool" (faltoo-claude--tool-summary block faltoo-claude--workspace)))
               ;; Commands Claude runs itself answer with a finished, unstreamed message;
               ;; API errors are synthetic too, and their error result shows them.
               ("text" (when (and (equal (alist-get 'model reply) "<synthetic>") (not (alist-get 'error message)))
                         (faltoo-claude--emit "answer" (alist-get 'text block))))))))
        ("rate_limit_event"
         (when-let* ((text (faltoo-claude--rate-limit-text (alist-get 'rate_limit_info message))))
           (faltoo-claude--emit "rate-limit" text)))
        ("result"
         (let ((crossed (seq-filter (lambda (level) (and (>= faltoo-claude--context level)
                                                         (not (memq level faltoo-claude--warned))))
                                    faltoo-claude-context-warnings)))
           (when crossed
             (setq faltoo-claude--warned (append crossed faltoo-claude--warned))
             (faltoo-claude--emit "status" (format "Context is %dk tokens; consider /compact"
                                                   (round faltoo-claude--context 1000)))))
         (let ((ok (not (alist-get 'is_error message))))
           (cond
            (ok)
            (faltoo-claude--interrupting (faltoo-claude--emit "status" "Cancelled."))
            (t (faltoo-claude--emit "error" (or (alist-get 'result message)
                                                (string-join (alist-get 'errors message) "\n")
                                                subtype))))
           (faltoo-claude--complete ok))))))))

(defun faltoo-claude--control (workspace request)
  "Send control REQUEST to WORKSPACE's Claude and return its response.
Claude answers within a second, even mid-turn."
  (let ((process (faltoo-claude--process workspace))
        (id (faltoo-claude--uuid))
        response)
    (with-current-buffer (process-buffer process)
      (puthash id (lambda (reply) (setq response reply)) faltoo-claude--controls))
    (faltoo-claude--write process `((type . "control_request") (request_id . ,id) (request . ,request)))
    (with-timeout (30 (user-error "Claude did not answer"))
      (while (not response) (accept-process-output process 0.05)))
    response))

(defun faltoo-claude-stop (workspace)
  "Stop WORKSPACE's Claude, asking first when it has background tasks."
  (when-let* ((process (gethash workspace faltoo-claude-processes)))
    (when (and (> (buffer-local-value 'faltoo-claude--background-tasks (process-buffer process)) 0)
               (not (yes-or-no-p (format "Stopping kills %d Claude background tasks. Continue? "
                                         (buffer-local-value 'faltoo-claude--background-tasks
                                                             (process-buffer process))))))
      (user-error "Kept Claude running"))
    (faltoo-claude--quit process)))

(defun faltoo-restart-daemon ()
  "Stop this workspace's Claude, e.g. to re-read CLAUDE.md.
The next prompt starts it again."
  (interactive)
  (let ((workspace (faltoo-active-workspace)))
    (unless (gethash workspace faltoo-claude-processes)
      (user-error "No Claude running for this workspace"))
    (faltoo-claude-stop workspace)
    (message "Claude stopped; the next prompt starts it again")))

;;; The interface

(cl-defmethod faltoo-connector-send ((_ (eql claude)) workspace text on-event on-done)
  (let ((process (faltoo-claude--process workspace)))
    (with-current-buffer (process-buffer process)
      (setq faltoo-claude--sent (list :text text :on-event on-event :on-done on-done)
            ;; Claude does not echo slash commands it runs, so remember the text to echo it.
            faltoo-claude--command (and (string-prefix-p "/" text) text))
      (faltoo-claude--schedule-idle-stop process))
    (faltoo-claude--write process `((type . "user") (message . ((role . "user") (content . ,text)))))
    (funcall on-event '((classes . "status") (text . "Submitted message. Waiting for assistant...")))))

(cl-defmethod faltoo-connector-cancel ((_ (eql claude)) workspace)
  ;; An interrupt, since killing Claude would also kill its background tasks.
  (when-let* ((process (gethash workspace faltoo-claude-processes)))
    (with-current-buffer (process-buffer process)
      (setq faltoo-claude--interrupting t))
    (faltoo-claude--write process `((type . "control_request") (request_id . ,(faltoo-claude--uuid))
                                    (request . ((subtype . "interrupt")))))))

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

;;; Commands

(defun faltoo-claude--switch-session (workspace session-id)
  "Make SESSION-ID WORKSPACE's session; the next prompt starts Claude on it."
  (faltoo-claude-stop workspace)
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
             ;; Written now, not queued: Claude takes it at its next step.
             (let ((process (faltoo-claude--process workspace)))
               (with-current-buffer (process-buffer process)
                 (setq faltoo-claude--steer text))
               (faltoo-claude--write process `((type . "user") (message . ((role . "user") (content . ,text))))))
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
  (let ((applied (alist-get 'applied (alist-get 'response (faltoo-claude--control workspace '((subtype . "get_settings")))))))
    ;; Disabled models need a newer Claude Code.
    `((models . ,(seq-remove (lambda (model) (alist-get 'disabled model))
                             (alist-get 'models (alist-get 'response (faltoo-claude--control
                                                                      workspace '((subtype . "list_models")))))))
      (model . ,(alist-get 'model applied))
      (effort . ,(alist-get 'effort applied)))))

(defun faltoo-claude--apply (workspace key value request)
  "Apply control REQUEST, then remember KEY as VALUE for the session.
Claude switches only the running process; restarts pass the choice as flags."
  (let ((response (faltoo-claude--control workspace request)))
    (unless (equal (alist-get 'subtype response) "success")
      (user-error "Claude: %s" (alist-get 'error response)))
    (faltoo-claude--set-session-setting (faltoo-claude--session-id workspace) key value)))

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
    (faltoo-claude--apply workspace "model" (alist-get 'value model)
                          `((subtype . "set_model") (model . ,(alist-get 'value model))))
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
    (faltoo-claude--apply workspace "effort" choice
                          `((subtype . "apply_flag_settings") (settings . ((effortLevel . ,choice)))))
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
    ;; The fork re-reads the session from Claude's prompt cache, so it stays cheap,
    ;; and is never saved. The question is its prompt, already shown.
    (faltoo-claude--start
     workspace
     (list "-p" "--resume" (faltoo-claude--session-id workspace) "--fork-session" "--no-session-persistence"
           "--output-format" "stream-json" "--verbose" "--include-partial-messages"
           "--permission-mode" "bypassPermissions" (concat faltoo-claude--btw-framing "\n\n" question))
     (list :echoed t
           :on-event
           (lambda (event)
             (when (and (buffer-live-p buf) (eq token (buffer-local-value 'faltoo-btw-question buf)))
               (let ((text (alist-get 'text event)))
                 (pcase (alist-get 'classes event)
                   ("answer" (faltoo-popup-append-stream buf text))
                   ((or "tool" "status") (faltoo-popup-append-stream-block buf text 'faltoo-chat-tool-face))
                   ("error" (faltoo-popup-append-stream-block buf (format "Error: %s" (string-trim text))
                                                              'faltoo-chat-error-face))))))
           :on-done
           (lambda (ok)
             (when (and (buffer-live-p buf) (eq token (buffer-local-value 'faltoo-btw-question buf)))
               (message (if ok "Side question answered" "Side question failed"))))))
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
