;;; faltoo-claude-test.el --- Claude connector specs -*- lexical-binding: t; -*-

(require 'ert)
(require 'package)
(package-initialize)
(let ((root (file-name-directory (directory-file-name (file-name-directory load-file-name)))))
  (add-to-list 'load-path root)
  (add-to-list 'load-path (expand-file-name "lisp" root))
  (add-to-list 'load-path (expand-file-name "connectors" root)))
(require 'faltoo)

(defmacro faltoo-claude-test--with-home (&rest body)
  "Run BODY with Claude's files and Faltoo's state in a temporary directory.
Binds `root' and `workspace', a repo folder inside it."
  (declare (indent 0))
  `(let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-claude" t))))
          (workspace (file-name-as-directory (expand-file-name "repo" root)))
          (faltoo-claude-home (expand-file-name "claude" root))
          (faltoo-claude--state-dir (expand-file-name "state" root)))
     (unwind-protect (progn ,@body)
       (delete-directory root t))))

(defun faltoo-claude-test--write (file records &optional age)
  "Write RECORDS to FILE, one JSON line each, last modified AGE seconds after the epoch."
  (make-directory (file-name-directory file) t)
  (with-temp-file file
    (dolist (record records)
      (insert (decode-coding-string (json-serialize record) 'utf-8) "\n")))
  (when age (set-file-times file (seconds-to-time age))))

(ert-deftest faltoo-claude-workspace-session-prefers-faltoo-choice-then-latest ()
  "Scenario: Each workspace continues its selected or most recent Claude session."
  (faltoo-claude-test--with-home
    (should (equal (file-name-nondirectory (faltoo-claude--project-dir "/Users/me/screener_dev/faltoo-emacs/"))
                   "-Users-me-screener-dev-faltoo-emacs"))
    ;; Given no session yet, a new one is created and remembered.
    (let ((created (faltoo-claude--session-id workspace)))
      (should (string-match-p "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-4" created))
      (should (equal (faltoo-claude--session-id workspace) created)))
    ;; Given Claude sessions exist but Faltoo has no choice, the latest continues.
    (delete-file (faltoo-claude--sessions-file))
    (faltoo-claude-test--write (faltoo-claude--session-file workspace "old") nil 1)
    (faltoo-claude-test--write (faltoo-claude--session-file workspace "new") nil 2)
    (should (equal (faltoo-claude--session-id workspace) "new"))
    ;; Given Faltoo chose a session, that choice wins.
    (faltoo-claude--set-session-id workspace "old")
    (should (equal (faltoo-claude--session-id workspace) "old"))))

(ert-deftest faltoo-claude-history-renders-like-the-live-stream ()
  "Scenario: Reloaded Claude transcripts match live rendering."
  (faltoo-claude-test--with-home
    (let ((file (expand-file-name "session.jsonl" root)))
      (faltoo-claude-test--write
       file
       '(((type . "queue-operation") (content . "Fix it"))
         ((type . "user") (message . ((content . "Fix it"))))
         ((type . "user") (isMeta . t) (message . ((content . "<local-command-caveat>"))))
         ((type . "assistant") (message . ((content . [((type . "thinking") (thinking . "hmm"))]))))
         ((type . "assistant") (message . ((content . [((type . "tool_use") (name . "Bash") (input . ((command . "ls"))))]))))
         ((type . "user") (message . ((content . [((type . "tool_result") (content . "a"))]))))
         ((type . "attachment") (attachment . ((type . "queued_command") (commandMode . "task-notification")
                                               (prompt . "<task-notification>\n<summary>Folded done</summary>\n</task-notification>"))))
         ((type . "attachment") (attachment . ((type . "total_tokens_reminder"))))
         ((type . "attachment") (attachment . ((type . "queued_command") (commandMode . "prompt") (prompt . "skip the tests"))))
         ((type . "system") (subtype . "compact_boundary") (content . "Conversation compacted")
          (compactMetadata . ((trigger . "manual") (preTokens . 18862) (postTokens . 1737))))
         ((type . "user") (isCompactSummary . t) (message . ((content . "This session is being continued..."))))
         ((type . "assistant") (isSidechain . t) (message . ((content . [((type . "text") (text . "sub"))]))))
         ((type . "assistant") (message . ((content . [((type . "text") (text . "Fixed.\n"))]))))
         ((type . "user") (message . ((content . "<local-command-stdout>Set model to `opus (claude-opus-5-5)`</local-command-stdout>"))))
         ((type . "user") (message . ((content . [((type . "text") (text . "[Request interrupted by user]"))]))))
         ((type . "user") (message . ((content . "<command-name>/usage</command-name>\n            <command-message>usage</command-message>\n            <command-args></command-args>"))))
         ((type . "system") (subtype . "local_command") (content . "<local-command-stdout>Current week: 10% used</local-command-stdout>"))
         ((type . "user") (message . ((content . "<command-message>debug</command-message>\n<command-name>/debug</command-name>\n<command-args>say hi</command-args>"))))
         ((type . "user") (message . ((content . "Why is <command-name>/x</command-name> stored?"))))
         ((type . "user") (origin . ((kind . "task-notification")))
          (message . ((content . "<task-notification>\n<summary>Task done</summary>\n</task-notification>"))))))
      (should (equal (mapcar (lambda (message) (cons (alist-get 'role message) (alist-get 'text message)))
                             (faltoo-claude--history file "/repo/"))
                     '(("user" . "Fix it")
                       ("tool" . "Bash: ls")
                       ("tool" . "Folded done")
                       ("tool" . "Steer: skip the tests")
                       ("tool" . "Conversation compacted: 18,862 → 1,737 tokens")
                       ("assistant" . "Fixed.")
                       ("tool" . "Set model to `opus (claude-opus-5-5)`")
                       ("user" . "/usage")
                       ("assistant" . "Current week: 10% used")
                       ("user" . "/debug say hi")
                       ("user" . "Why is <command-name>/x</command-name> stored?")
                       ("user" . "# Background update\n\nsource: Claude Code\n\n## message\nTask done")))))))

(ert-deftest faltoo-claude-tool-summaries-show-repo-paths-relative-to-the-workspace ()
  "Scenario: Tool summaries name repo files by repo path and others in full."
  (pcase-dolist (`(,block ,expected)
                  '((((name . "Read") (input . ((file_path . "/repo/docs/guide.md")))) "Read: docs/guide.md")
                    (((name . "Grep") (input . ((pattern . "defun") (path . "/repo/python")))) "Grep: defun")
                    (((name . "Glob") (input . ((path . "/repo/test")))) "Glob: test")
                    (((name . "Read") (input . ((file_path . "/tmp/task.output")))) "Read: /tmp/task.output")
                    (((name . "Read") (input . ((file_path . "/repository/x.el")))) "Read: /repository/x.el")
                    (((name . "TodoWrite") (input . ((todos)))) "TodoWrite")
                    ;; Sub-agents name the model asked for, else their type, whose definition decides.
                    (((name . "Agent") (input . ((description . "Map clients") (subagent_type . "Explore") (model . "sonnet"))))
                     "Agent (sonnet): Map clients")
                    (((name . "Agent") (input . ((description . "Map clients") (subagent_type . "Explore"))))
                     "Agent (Explore · default model): Map clients")))
    (should (equal (faltoo-claude--tool-summary block "/repo/") expected))))

(ert-deftest faltoo-claude-session-commands-reset-resume-name-and-list-sessions ()
  "Scenario: /reset, /resume, /name, and the resume list use Claude's session files."
  (faltoo-claude-test--with-home
    (let ((file (lambda (id) (faltoo-claude--session-file workspace id)))
          labels)
      ;; Given sessions titled by the user, by Claude, by their prompt, and one empty.
      (faltoo-claude-test--write (funcall file "named")
                                 '(((type . "ai-title") (aiTitle . "Auto title"))
                                   ((type . "user") (message . ((content . "First prompt"))))
                                   ((type . "custom-title") (customTitle . "Old name"))
                                   ((type . "custom-title") (customTitle . "Chosen\nname")))
                                 3)
      (faltoo-claude-test--write (funcall file "auto")
                                 '(((type . "user") (isMeta . t) (message . ((content . "<caveat>"))))
                                   ((type . "user") (message . ((content . [((type . "text") (text . "Prompt"))]))))
                                   ((type . "ai-title") (aiTitle . "Auto title")))
                                 2)
      (faltoo-claude-test--write (funcall file "plain")
                                 `(((type . "user") (message . ((content . ,(concat "Fix   the\nbridge " (make-string 80 ?x)))))))
                                 1)
      (faltoo-claude-test--write (funcall file "empty") '(((type . "custom-title") (customTitle . "No messages"))) 4)
      (cl-letf (((symbol-function 'faltoo-active-workspace) (lambda () workspace))
                ((symbol-function 'faltoo-bridge-stop-daemon) #'ignore)
                ((symbol-function 'faltoo-chat-refresh) #'ignore)
                ((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq labels (all-completions "" collection))
                   (nth 2 labels))))
        ;; When resuming from the list.
        (faltoo-claude-resume)
        ;; Then sessions with messages are listed newest first under their best title.
        (should (equal labels (list "Chosen name" "Auto title" (concat "Fix the bridge " (make-string 45 ?x)))))
        (should (equal (faltoo-claude--session-id workspace) "plain"))
        ;; When naming it, its title follows.
        (faltoo-claude-name "Bridge fix")
        (should (equal (faltoo-claude--title (funcall file "plain")) "Bridge fix"))
        ;; When resetting, a new session is chosen that cannot be named before its first message.
        (faltoo-claude-reset)
        (should-not (member (faltoo-claude--session-id workspace) '("named" "auto" "plain")))
        (should-error (faltoo-claude-name "Too early") :type 'user-error)))))

(ert-deftest faltoo-claude-resume-labels-duplicates-with-their-id ()
  "Scenario: Session titles stay clean; time and id are annotations, and a repeated title shows its id."
  (faltoo-claude-test--with-home
    (pcase-dolist (`(,id ,title ,age) '(("aaaaaaaa-1111" "Bridge fix" 3)
                                         ("bbbbbbbb-2222" "Review" 2)
                                         ("cccccccc-3333" "Bridge fix" 1)))
      (faltoo-claude-test--write (faltoo-claude--session-file workspace id)
                                 `(((type . "user") (message . ((content . ,title))))) age))
    (let (labels annotations)
      (cl-letf (((symbol-function 'faltoo-active-workspace) (lambda () workspace))
                ((symbol-function 'faltoo-bridge-stop-daemon) #'ignore)
                ((symbol-function 'faltoo-chat-refresh) #'ignore)
                ((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (let ((annotate (completion-metadata-get (completion-metadata "" collection nil)
                                                            'annotation-function)))
                     (setq labels (all-completions "" collection)
                           annotations (mapcar (lambda (label) (substring-no-properties (funcall annotate label)))
                                               labels))
                     (nth 2 labels)))))
        ;; When picking the older duplicate.
        (faltoo-claude-resume))
      ;; Then only the duplicate carries its id, and that session resumes.
      (should (equal labels '("Bridge fix" "Review" "Bridge fix · cccccccc")))
      (should (cl-every (lambda (annotation id) (string-match-p (concat "\\`  [0-9]+ [A-Z][a-z]\\{2\\} [0-9:]\\{5\\} · " id "\\'") annotation))
                        annotations '("aaaaaaaa" "bbbbbbbb" "cccccccc")))
      (should (equal (faltoo-claude--session-id workspace) "cccccccc-3333")))))

(ert-deftest faltoo-claude-status-shows-the-session-model-and-context ()
  "Scenario: /status summarizes the current Claude session from its file."
  (faltoo-claude-test--with-home
    (faltoo-claude--set-session-id workspace "s1")
    (faltoo-claude-test--write
     (faltoo-claude--session-file workspace "s1")
     '(((type . "user") (message . ((content . "Hi"))))
       ((type . "assistant") (message . ((model . "old-model") (usage . ((input_tokens . 1))))))
       ((type . "custom-title") (customTitle . "Status check"))
       ((type . "assistant") (message . ((model . "claude-opus-5-5")
                                         (usage . ((input_tokens . 2) (cache_read_input_tokens . 1000)
                                                   (cache_creation_input_tokens . 300) (output_tokens . 50))))))))
    (let (shown)
      (cl-letf (((symbol-function 'faltoo-active-workspace) (lambda () workspace))
                ((symbol-function 'faltoo-popup-show) (lambda (buffer &rest _) (setq shown buffer))))
        (faltoo-claude-status))
      (with-current-buffer shown
        (should (string-match-p (regexp-quote (concat "## Session\n- session_id=s1\n- name=Status check\n- workspace=" workspace))
                                (buffer-string)))
        (should (string-match-p "## Session usage\n- model=claude-opus-5-5\n- context_tokens=1,302\n- last_usage:\n```json\n{\n"
                                (buffer-string)))))))

(ert-deftest faltoo-claude-subagents-list-newest-first-and-render-their-conversation ()
  "Scenario: A session's sub-agents are listed from Claude's files and render like history."
  (faltoo-claude-test--with-home
    (faltoo-claude--set-session-id workspace "s1")
    (let ((dir (faltoo-claude--subagent-dir workspace)))
      (cl-flet ((agent (id description age records)
                  (faltoo-claude-test--write (expand-file-name (format "agent-%s.meta.json" id) dir)
                                             (list `((agentType . "general-purpose") (description . ,description))))
                  (faltoo-claude-test--write (expand-file-name (format "agent-%s.jsonl" id) dir) records age)))
        ;; Given two sub-agents, one with a tool call and answer, and an orphan meta file.
        (agent "old" "Count entries" 1
               `(((type . "user") (isSidechain . t) (message . ((content . "Run ls /"))))
                 ((type . "assistant") (isSidechain . t)
                  (message . ((model . "claude-haiku-4-5")
                              (content . [((type . "tool_use") (name . "Read")
                                           (input . ((file_path . ,(expand-file-name "a.txt" workspace)))))]))))
                 ((type . "assistant") (isSidechain . t)
                  (message . ((model . "claude-haiku-4-5") (content . [((type . "text") (text . "17"))]))))))
        (agent "new" "Review diff" 2 nil)
        (faltoo-claude-test--write (expand-file-name "agent-gone.meta.json" dir) '(((description . "Gone")))))
      ;; Then they are listed newest first with their type and the model that answered.
      (should (equal (mapcar (lambda (agent) (mapcar (lambda (key) (alist-get key agent)) '(id description agent_type model)))
                             (faltoo-claude--subagents workspace))
                     '(("new" "Review diff" "general-purpose" "") ("old" "Count entries" "general-purpose" "claude-haiku-4-5"))))
      ;; And a sub-agent's task, tools, and answer render like the transcript.
      (should (equal (mapcar (lambda (message) (cons (alist-get 'role message) (alist-get 'text message)))
                             (faltoo-claude--history (expand-file-name "agent-old.jsonl" dir) workspace t))
                     '(("user" . "Run ls /") ("tool" . "Read: a.txt") ("assistant" . "17")))))))

;;; faltoo-claude-test.el ends here
