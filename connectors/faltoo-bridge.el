;;; faltoo-bridge.el --- Python bridge to Claude Code -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'faltoo-core)

(defconst faltoo-bridge-root
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory of this file; the bridge script is in ../python.")

(defcustom faltoo-python-command "python3"
  "Python that runs the Claude bridge; it needs only the standard library."
  :type 'string
  :group 'faltoo)

(defcustom faltoo-claude-command "claude"
  "Claude Code command used by the bridge."
  :type 'string
  :group 'faltoo)

(defcustom faltoo-claude-context-warnings '(500000 750000)
  "Context sizes, in tokens, at which a workspace warns once each.
A compaction resets them; Claude itself auto-compacts near its limit."
  :type '(repeat integer)
  :group 'faltoo)

(defcustom faltoo-bridge-daemon-idle-seconds 1800
  "Seconds an idle daemon with no background tasks stays alive."
  :type 'integer
  :group 'faltoo)

(defvar faltoo-bridge-daemons (make-hash-table :test #'equal))
(defvar faltoo-bridge-daemon-next-id 0)
(defvar faltoo-bridge-claude-hook nil
  "Functions called with WORKSPACE, PROCESS and a Claude stream EVENT.
EVENT confirms a sent prompt, echoes it, notifies, or starts a turn.")
(defvar faltoo-bridge-daemon-exit-hook nil
  "Functions called with WORKSPACE and its stderr text when its daemon exits.")

(defun faltoo-bridge--command (args)
  "Return the bridge command line running ARGS."
  (append (list faltoo-python-command
                (expand-file-name "../python/claude_bridge.py" faltoo-bridge-root)
                "--claude" (or (executable-find faltoo-claude-command)
                               (user-error "Claude Code not found in PATH: %s" faltoo-claude-command)))
          args))

;; Bridge processes start in the plugin folder: a pyenv shim picks its Python
;; from the current directory, and a project's own version could be too old.

(defun faltoo-bridge-call-raw (args &optional input)
  "Run bridge ARGS synchronously with INPUT and return stdout."
  (let* ((default-directory faltoo-bridge-root)
         (cmd (faltoo-bridge--command args))
         (stdin-file (when input (make-temp-file "faltoo-stdin")))
         (stderr-file (make-temp-file "faltoo-stderr")))
    (unwind-protect
        (progn
          (when stdin-file (write-region input nil stdin-file nil 'silent))
          (with-temp-buffer
            (let ((code (apply #'process-file (car cmd) stdin-file (list t stderr-file) nil (cdr cmd))))
              (unless (zerop code)
                (let ((err (with-temp-buffer
                             (insert-file-contents stderr-file)
                             (string-trim (buffer-string)))))
                  (user-error "%s" (if (string-empty-p err) "Faltoo bridge failed" err)))))
            (buffer-string)))
      (when stdin-file (delete-file stdin-file))
      (delete-file stderr-file))))

(defun faltoo-bridge-call-json (args &optional input)
  "Run bridge ARGS and parse JSON output."
  (json-parse-string (faltoo-bridge-call-raw args input)
                     :object-type 'alist :array-type 'list))

(defun faltoo-bridge-call (command workspace &optional payload)
  "Run bridge COMMAND for WORKSPACE with PAYLOAD on stdin; return its JSON reply."
  (faltoo-bridge-call-json (list command "--workspace" workspace)
                           (and payload (json-serialize payload))))

(defun faltoo-bridge--stderr-pipe (name)
  "Return a pipe collecting a process's stderr in its own buffer.
Its sentinel stays silent; the default one appends \"Process ... finished\"
to that buffer, which then leaked into error messages."
  (make-pipe-process :name name :buffer (generate-new-buffer (format " *%s*" name))
                     :noquery t :sentinel #'ignore))

(defun faltoo-bridge--line-filter (on-line)
  "Return a process filter calling ON-LINE with each complete, non-empty line."
  (let ((pending ""))
    (lambda (_process chunk)
      (let ((lines (split-string (concat pending chunk) "\n")))
        (setq pending (car (last lines)))
        (dolist (line (butlast lines))
          (unless (string-empty-p line)
            (funcall on-line line)))))))

(defun faltoo-bridge-stop-daemon (workspace)
  "Stop WORKSPACE's daemon, asking first when Claude has background tasks."
  (when-let* ((process (gethash workspace faltoo-bridge-daemons))
              (count (process-get process 'faltoo-background-tasks))
              ((> count 0))
              ((not (yes-or-no-p
                     (format "Stopping kills %d Claude background tasks. Continue? " count)))))
    (user-error "Kept Claude running"))
  (when-let* ((process (gethash workspace faltoo-bridge-daemons)))
    (remhash workspace faltoo-bridge-daemons)
    (delete-process process)))

(defun faltoo-restart-daemon ()
  "Restart the current workspace's bridge daemon to pick up bridge changes.
The next prompt starts a fresh daemon."
  (interactive)
  (let ((workspace (faltoo-active-workspace)))
    (unless (gethash workspace faltoo-bridge-daemons)
      (user-error "No Faltoo daemon running for this workspace"))
    (faltoo-bridge-stop-daemon workspace)
    (message "Faltoo daemon stopped; the next prompt starts a fresh one")))

(defun faltoo-bridge--daemon-handle-line (workspace process line)
  (let* ((event (json-parse-string line :object-type 'alist :array-type 'list))
         (type (or (alist-get 'type event) "")))
    (cond
     ((string= type "background-tasks")
      (process-put process 'faltoo-background-tasks (alist-get 'count event)))
     ((member type '("submitted" "prompt" "status" "notification" "turn"))
      (run-hook-with-args 'faltoo-bridge-claude-hook workspace process event))
     (t
      (let* ((request-id (alist-get 'id event))
             (requests (process-get process 'faltoo-requests))
             (callbacks (gethash request-id requests)))
        ;; A turn nobody attached to has no one to tell.
        (when callbacks
          (if (string= type "complete")
              (progn
                (remhash request-id requests)
                (funcall (cdr callbacks) (eq (alist-get 'ok event) t)))
            (funcall (car callbacks) event))))))))

(defun faltoo-bridge--daemon-sentinel (workspace buffer stderr-buffer process _event)
  (when (memq (process-status process) '(exit signal))
    (let ((stderr (string-trim (with-current-buffer stderr-buffer (buffer-string)))))
      (maphash (lambda (_id callbacks)
                 (funcall (car callbacks)
                          `((classes . "error")
                            (text . ,(if (string-empty-p stderr) "Faltoo bridge failed" stderr))))
                 (funcall (cdr callbacks) nil))
               (process-get process 'faltoo-requests))
      (run-hook-with-args 'faltoo-bridge-daemon-exit-hook workspace stderr))
    (remhash workspace faltoo-bridge-daemons)
    (kill-buffer buffer)
    (kill-buffer stderr-buffer)))

(defun faltoo-bridge--ensure-daemon (workspace)
  (or (and-let* ((process (gethash workspace faltoo-bridge-daemons))
                 ((process-live-p process)))
        process)
      (let* ((default-directory faltoo-bridge-root)
             (buffer (generate-new-buffer " *faltoo-bridge-daemon*"))
             (stderr (faltoo-bridge--stderr-pipe "faltoo-bridge-daemon-stderr"))
             (stderr-buffer (process-buffer stderr))
             process)
        ;; Assigned after the binding so the filter can refer to its own process.
        (setq process (make-process
                       :name "faltoo-bridge-daemon"
                       :buffer buffer
                       :command (faltoo-bridge--command
                                 (list "daemon" "--workspace" workspace
                                       "--idle-seconds" (number-to-string faltoo-bridge-daemon-idle-seconds)
                                       "--context-warnings"
                                       (mapconcat #'number-to-string faltoo-claude-context-warnings ",")))
                       :connection-type 'pipe
                       :noquery t
                       :stderr stderr
                       :filter (faltoo-bridge--line-filter
                                (lambda (line)
                                  (faltoo-bridge--daemon-handle-line workspace process line)))
                       :sentinel (lambda (proc event)
                                   (faltoo-bridge--daemon-sentinel
                                    workspace buffer stderr-buffer proc event))))
        (process-put process 'faltoo-requests (make-hash-table :test #'equal))
        (puthash workspace process faltoo-bridge-daemons)
        process)))

(defun faltoo-bridge--daemon-send (process message)
  (process-send-string process (concat (json-serialize message) "\n")))

(defun faltoo-bridge-claude-send (workspace text &optional command)
  "Write prompt TEXT to WORKSPACE's daemon and return the daemon.
COMMAND is \"append-message\" by default, or \"steer\" for the running turn.
Claude's echo and turns come back through `faltoo-bridge-claude-hook'."
  (let ((process (faltoo-bridge--ensure-daemon workspace)))
    (faltoo-bridge--daemon-send process `((command . ,(or command "append-message"))
                                          (payload . ((text . ,text)))))
    process))

(defun faltoo-bridge-claude-request (workspace command &optional payload)
  "Run COMMAND with PAYLOAD in WORKSPACE's daemon; return its reply event.
Waits for Claude, which answers within a second even mid-turn."
  (let ((process (faltoo-bridge--ensure-daemon workspace))
        (request-id (number-to-string (cl-incf faltoo-bridge-daemon-next-id)))
        reply done ok)
    (faltoo-bridge-attach process request-id
                          (lambda (event) (setq reply event))
                          (lambda (success) (setq done t ok success)))
    (faltoo-bridge--daemon-send process `((id . ,request-id) (command . ,command)
                                          (payload . ,(or payload #s(hash-table)))))
    (while (not done) (accept-process-output nil 0.05))
    (unless ok (user-error "Claude: %s" (alist-get 'text reply)))
    reply))

(defun faltoo-bridge-attach (process request-id on-event on-done)
  "Route daemon PROCESS events for REQUEST-ID to ON-EVENT and ON-DONE."
  (puthash request-id (cons on-event on-done) (process-get process 'faltoo-requests))
  process)

(defun faltoo-bridge-cancel-stream (process)
  "Interrupt the turn running in daemon PROCESS.
Killing the daemon would also kill Claude's background tasks."
  (faltoo-bridge--daemon-send process '((command . "interrupt"))))

(defun faltoo-bridge-btw (workspace question on-event on-done)
  "Stream the answer to side QUESTION from an unsaved fork of WORKSPACE's session."
  (let* ((default-directory faltoo-bridge-root)
         (buffer (generate-new-buffer " *faltoo-bridge*"))
         (stderr-pipe (faltoo-bridge--stderr-pipe "faltoo-bridge-stderr"))
         (stderr-buffer (process-buffer stderr-pipe))
         (proc (make-process
                :name "faltoo-bridge"
                :buffer buffer
                :command (faltoo-bridge--command (list "btw" "--workspace" workspace))
                :connection-type 'pipe
                :noquery t
                :stderr stderr-pipe
                :filter (faltoo-bridge--line-filter
                         (lambda (line)
                           (funcall on-event
                                    (json-parse-string line :object-type 'alist :array-type 'list))))
                :sentinel (lambda (proc _event)
                            (when (memq (process-status proc) '(exit signal))
                              (let ((ok (zerop (process-exit-status proc)))
                                    (stderr (string-trim (with-current-buffer stderr-buffer
                                                           (buffer-string)))))
                                (unless ok
                                  (funcall on-event
                                           `((classes . "error")
                                             (text . ,(if (string-empty-p stderr) "Faltoo bridge failed" stderr)))))
                                (kill-buffer buffer)
                                (kill-buffer stderr-buffer)
                                (funcall on-done ok)))))))
    (process-send-string proc (json-serialize `((question . ,question))))
    (process-send-eof proc)
    proc))

(defun faltoo-bridge-messages (&optional turns workspace)
  (let ((workspace (or workspace (faltoo-workspace))))
    (alist-get 'messages
               (faltoo-bridge-call-json
                (append (list "messages" "--workspace" workspace "--limit" "2000")
                        (and turns (list "--turns" (number-to-string turns))))))))

(defun faltoo-bridge-reset-session (workspace)
  "Start a fresh session for WORKSPACE and return session info.
The daemon stops so the next message starts the new session."
  (faltoo-bridge-stop-daemon workspace)
  (faltoo-bridge-call "reset-session" workspace))

(defun faltoo-bridge-name-session (name workspace)
  "Rename WORKSPACE's current session to NAME and return session info."
  (faltoo-bridge-call "name-session" workspace `((name . ,name))))

(defun faltoo-bridge-list-sessions (workspace)
  "Return WORKSPACE's sessions."
  (alist-get 'sessions (faltoo-bridge-call "list-sessions" workspace)))

(defun faltoo-bridge-resume-session (session-id workspace)
  "Resume SESSION-ID for WORKSPACE and return session info.
The daemon stops so the next message resumes that session."
  (faltoo-bridge-stop-daemon workspace)
  (faltoo-bridge-call "resume-session" workspace `((session_id . ,session-id))))

(defun faltoo-bridge-status (workspace)
  "Return Faltoo status for WORKSPACE."
  (faltoo-bridge-call "status" workspace))

(defun faltoo-bridge-subagents (workspace)
  "Return the sub-agents of WORKSPACE's current session, newest first."
  (alist-get 'agents (faltoo-bridge-call "subagents" workspace)))

(defun faltoo-bridge-subagent-messages (agent-id workspace)
  "Return sub-agent AGENT-ID's history messages in WORKSPACE."
  (alist-get 'messages (faltoo-bridge-call "subagent-messages" workspace `((agent_id . ,agent-id)))))

(provide 'faltoo-bridge)
;;; faltoo-bridge.el ends here
