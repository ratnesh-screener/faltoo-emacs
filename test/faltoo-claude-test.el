;;; faltoo-claude-test.el --- Claude connector specs -*- lexical-binding: t; -*-

(require 'faltoo-test-helper
         (expand-file-name "faltoo-test-helper.el" (file-name-directory load-file-name)))

(defmacro faltoo-claude-test--with-home (&rest body)
  "Run BODY with Claude's files and the workspace settings in a temporary directory.
Binds `root' and `workspace', a repo folder inside it."
  (declare (indent 0))
  `(let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-claude" t))))
          (workspace (file-name-as-directory (expand-file-name "repo" root)))
          (faltoo-claude-home (expand-file-name "claude" root))
          (faltoo-workspaces-file (expand-file-name "workspaces.eld" root))
          (faltoo-workspace-settings nil))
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
    (setq faltoo-workspace-settings nil)
    (faltoo-claude-test--write (faltoo-claude--session-file workspace "old") nil 1)
    (faltoo-claude-test--write (faltoo-claude--session-file workspace "new") nil 2)
    (should (equal (faltoo-claude--session-id workspace) "new"))
    ;; Given Faltoo chose a session, that choice wins.
    (faltoo-set-workspace-setting workspace 'claude-session "old")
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
                  `((((name . "Read") (input . ((file_path . "/repo/docs/guide.md")))) "Read: docs/guide.md")
                    (((name . "Grep") (input . ((pattern . "defun") (path . "/repo/python")))) "Grep: defun")
                    (((name . "Glob") (input . ((path . "/repo/test")))) "Glob: test")
                    (((name . "Read") (input . ((file_path . "/tmp/task.output")))) "Read: /tmp/task.output")
                    (((name . "Read") (input . ((file_path . "/repository/x.el")))) "Read: /repository/x.el")
                    (((name . "TodoWrite") (input . ((todos)))) "TodoWrite")
                    ;; Commands collapse onto one line of at most 200 characters.
                    (((name . "Bash") (input . ((command . ,(concat "git log\n  " (make-string 300 ?x))))))
                     ,(concat "Bash: git log " (make-string 192 ?x)))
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
      (cl-letf (((symbol-function 'faltoo-workspace) (lambda () workspace))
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
        ;; When resetting, a new session is chosen, without the old one's model,
        ;; and it cannot be named before its first message.
        (faltoo-set-workspace-setting workspace 'model "Opus 5.5")
        (faltoo-claude-reset)
        (should-not (faltoo-workspace-setting workspace 'model))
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
      (cl-letf (((symbol-function 'faltoo-workspace) (lambda () workspace))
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
    (faltoo-set-workspace-setting workspace 'claude-session "s1")
    (faltoo-claude-test--write
     (faltoo-claude--session-file workspace "s1")
     '(((type . "user") (message . ((content . "Hi"))))
       ((type . "assistant") (message . ((model . "old-model") (usage . ((input_tokens . 1))))))
       ((type . "custom-title") (customTitle . "Status check"))
       ((type . "assistant") (message . ((model . "claude-opus-5-5")
                                         (usage . ((input_tokens . 2) (cache_read_input_tokens . 1000)
                                                   (cache_creation_input_tokens . 300) (output_tokens . 50))))))))
    (let (shown)
      (cl-letf (((symbol-function 'faltoo-workspace) (lambda () workspace))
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
    (faltoo-set-workspace-setting workspace 'claude-session "s1")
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

;;; The live stream
;; A stand-in executable plays Claude; tests feed its output to the filter.

(defun faltoo-claude-test--fake (root script)
  "Return an executable in ROOT running shell SCRIPT, standing in for `claude'."
  (let ((file (expand-file-name "fake-claude" root)))
    (write-region (concat "#!/bin/sh\n" script "\n") nil file nil 'silent)
    (set-file-modes file #o755)
    file))

(defun faltoo-claude-test--feed (process messages)
  "Feed MESSAGES to PROCESS's filter as Claude's output, in chunks splitting lines."
  (let ((output (mapconcat (lambda (message) (concat (decode-coding-string (json-serialize message) 'utf-8) "\n"))
                           messages "")))
    (while (not (string-empty-p output))
      (let ((size (min 100 (length output))))
        (faltoo-claude--filter process (substring output 0 size))
        (setq output (substring output size))))))

(defun faltoo-claude-test--replay (text)
  `((type . "user") (isReplay . t) (message . ((role . "user") (content . ,text)))))

(defun faltoo-claude-test--delta (text)
  `((type . "stream_event")
    (event . ((type . "content_block_delta") (delta . ((type . "text_delta") (text . ,text)))))))

(defun faltoo-claude-test--tool (name input &optional parent)
  `((type . "assistant") ,@(and parent `((parent_tool_use_id . ,parent)))
    (message . ((content . [((type . "tool_use") (name . ,name) (input . ,input))])))))

(defun faltoo-claude-test--synthetic (text &optional error)
  `((type . "assistant") ,@(and error `((error . ,error)))
    (message . ((model . "<synthetic>") (content . [((type . "text") (text . ,text))])))))

(defun faltoo-claude-test--result (&optional error)
  `((type . "result") (subtype . "success") (is_error . ,(if error t :false)) (result . ,(or error ""))))

(defun faltoo-claude-test--compact (trigger pre post)
  `((type . "system") (subtype . "compact_boundary")
    (compact_metadata . ((trigger . ,trigger) (pre_tokens . ,pre) (post_tokens . ,post)))))

(defconst faltoo-claude-test--init '((type . "system") (subtype . "init")))
(defconst faltoo-claude-test--block
  '((type . "stream_event") (event . ((type . "content_block_start") (content_block . ((type . "text")))))))

(defun faltoo-claude-test--outline (root workspace messages &optional setup)
  "Feed MESSAGES to a fresh stand-in Claude and return what Emacs was shown.
SETUP runs first in its process buffer. Items are (user TEXT), (turn),
(CLASSES TEXT) of the open turn, (status-line TEXT), and (done OK)."
  (let* ((faltoo-claude-command (faltoo-claude-test--fake root "exec cat >/dev/null"))
         (process (faltoo-claude--start workspace nil))
         shown)
    (cl-flet ((show (&rest item) (setq shown (append shown (list item)))))
      (cl-letf (((symbol-function 'faltoo-chat-append-message) (lambda (text _workspace &rest _) (show "user" text)))
                ((symbol-function 'faltoo-request-status) (lambda (_workspace text) (show "status-line" text)))
                ((symbol-function 'faltoo-request-turn)
                 (lambda (_workspace)
                   (show "turn")
                   (cons (lambda (event) (show (alist-get 'classes event) (alist-get 'text event)))
                         (lambda (ok) (show "done" ok))))))
        (with-current-buffer (process-buffer process)
          (when setup (funcall setup)))
        (faltoo-claude-test--feed process messages)))
    (faltoo-claude--quit process)
    shown))

(ert-deftest faltoo-claude-stream-turns-become-transcript-sections ()
  "Scenario: Claude's stream opens one section per turn, headed by its prompt or notification."
  (faltoo-claude-test--with-home
    (make-directory workspace t)
    (let ((background (faltoo-claude--background-text "Claude continued in the background.")))
      (pcase-dolist
          (`(,name ,setup ,messages ,expected)
           `(("A prompt streams its answer, tools, and limit; sub-agent work stays hidden" nil
              (,(faltoo-claude-test--replay "Fix it") ,faltoo-claude-test--block
               ,(faltoo-claude-test--delta "Look") ,(faltoo-claude-test--delta "ing.")
               ,(faltoo-claude-test--tool "Bash" '((command . "git status") (description . "Show  status")))
               ,(faltoo-claude-test--tool "Read" '((file_path . "/x")) "toolu_subagent")
               ,faltoo-claude-test--block ,(faltoo-claude-test--delta "Done.")
               ((type . "rate_limit_event")
                (rate_limit_info . ((unifiedWindows . ((five_hour . ((utilization . 0.08)))
                                                       (seven_day . ((utilization . 0.04))))))))
               ,(faltoo-claude-test--result))
              (("user" "Fix it") ("turn") ("answer" "Look") ("answer" "ing.") ("tool" "Bash: Show status")
               ("answer" "Done.") ("rate-limit" "Remaining limit: 5h = 92%, 7d = 96%") ("done" t)))
             ("Text blocks split by hidden thinking get a paragraph" nil
              (,(faltoo-claude-test--replay "Hi") ,faltoo-claude-test--block ,(faltoo-claude-test--delta "One.")
               ,faltoo-claude-test--block ,(faltoo-claude-test--delta "Two."))
              (("user" "Hi") ("turn") ("answer" "One.") ("answer" "\n\n") ("answer" "Two.")))
             ("Claude's own turn is headed by the task that started it" nil
              (((type . "system") (subtype . "task_notification") (summary . "Sleep completed"))
               ,faltoo-claude-test--init ,(faltoo-claude-test--delta "finished") ,(faltoo-claude-test--result))
              (("user" ,(faltoo-claude--background-text "Sleep completed")) ("turn") ("answer" "finished") ("done" t)))
             ("A task finishing mid-turn is a line in that turn" nil
              (,(faltoo-claude-test--replay "Fix it") ,(faltoo-claude-test--tool "Bash" '((description . "Wait")))
               ((type . "system") (subtype . "task_notification") (summary . "Task done"))
               ,(faltoo-claude-test--replay "<task-notification>\n<summary>Task done</summary>\n</task-notification>")
               ,(faltoo-claude-test--delta "Done.") ,(faltoo-claude-test--result))
              (("user" "Fix it") ("turn") ("tool" "Bash: Wait") ("status" "Task done") ("answer" "Done.") ("done" t)))
             ("A prompt Claude takes mid-turn ends that turn and starts its own" nil
              (,faltoo-claude-test--init ,(faltoo-claude-test--tool "Bash" '((description . "Read output")))
               ,(faltoo-claude-test--replay "Question") ,(faltoo-claude-test--delta "Answer.")
               ,(faltoo-claude-test--result))
              (("user" ,background) ("turn") ("tool" "Bash: Read output") ("done" t)
               ("user" "Question") ("turn") ("answer" "Answer.") ("done" t)))
             ("A model switch's output is a status line, idle or mid-turn" nil
              (,(faltoo-claude-test--replay "<local-command-stdout>Set model to `opus`</local-command-stdout>")
               ,(faltoo-claude-test--replay "Go") ,(faltoo-claude-test--delta "Working")
               ,(faltoo-claude-test--replay "<local-command-stdout>Set model to `fable`</local-command-stdout>")
               ,(faltoo-claude-test--result))
              (("status-line" "Set model to `opus`") ("user" "Go") ("turn") ("answer" "Working")
               ("status-line" "Set model to `fable`") ("done" t)))
             ("A forked skill answers its command with one finished message"
              ,(lambda () (setq faltoo-claude--command "/code-review low"))
              (((type . "system") (subtype . "task_started")) ,faltoo-claude-test--init
               ,(faltoo-claude-test--tool "Bash" '((command . "git diff")) "forked-command-code-review")
               ,(faltoo-claude-test--synthetic "a.py:1 — Division by zero") ,(faltoo-claude-test--result))
              (("user" "/code-review low") ("turn") ("answer" "a.py:1 — Division by zero") ("done" t)))
             ("An inline skill's echoed expansion is no prompt"
              ,(lambda () (setq faltoo-claude--command "/debug say hi"))
              (,faltoo-claude-test--init
               ,(faltoo-claude-test--replay "<command-message>debug</command-message>\n<command-name>/debug</command-name>")
               ,(faltoo-claude-test--delta "Hi") ,(faltoo-claude-test--result))
              (("user" "/debug say hi") ("turn") ("answer" "Hi") ("done" t)))
             ("An API error shows once, from its result" nil
              (,(faltoo-claude-test--replay "Hi") ,(faltoo-claude-test--synthetic "Bad model" "model_not_found")
               ,(faltoo-claude-test--result "Bad model"))
              (("user" "Hi") ("turn") ("error" "Bad model") ("done" nil)))
             ("A steer Claude takes mid-turn is a line in that answer"
              ,(lambda () (setq faltoo-claude--steer "skip the third"))
              (,(faltoo-claude-test--replay "Run three") ,(faltoo-claude-test--tool "Bash" '((description . "First")))
               ,(faltoo-claude-test--replay "skip the third") ,(faltoo-claude-test--delta "Stopping.")
               ,(faltoo-claude-test--result))
              (("user" "Run three") ("turn") ("tool" "Bash: First") ("status" "Steer: skip the third")
               ("answer" "Stopping.") ("done" t)))
             ("A steer taken after the turn is the next prompt"
              ,(lambda () (setq faltoo-claude--steer "skip the third"))
              (,(faltoo-claude-test--replay "Run three") ,(faltoo-claude-test--delta "Done.")
               ,(faltoo-claude-test--result) ,(faltoo-claude-test--replay "skip the third")
               ,(faltoo-claude-test--delta "Nothing left.") ,(faltoo-claude-test--result))
              (("user" "Run three") ("turn") ("answer" "Done.") ("done" t)
               ("user" "skip the third") ("turn") ("answer" "Nothing left.") ("done" t)))
             ("/compact answers with the compaction line, not its echoes"
              ,(lambda () (setq faltoo-claude--command "/compact keep the bridge"))
              (,faltoo-claude-test--init ,(faltoo-claude-test--compact "manual" 18862 1737)
               ((type . "user") (message . ((content . "This session is being continued..."))))
               ,(faltoo-claude-test--replay "<local-command-stdout>Compacted </local-command-stdout>")
               ,(faltoo-claude-test--result))
              (("user" "/compact keep the bridge") ("turn")
               ("status" "Conversation compacted: 18,862 → 1,737 tokens") ("done" t)))
             ("A failed /compact still ends its answer"
              ,(lambda () (setq faltoo-claude--command "/compact"))
              (,faltoo-claude-test--init ,(faltoo-claude-test--result "Not enough messages"))
              (("user" "/compact") ("turn") ("error" "Not enough messages") ("done" nil)))
             ("An automatic compaction is a line in the turn" nil
              (,(faltoo-claude-test--replay "Reply") ,(faltoo-claude-test--compact "auto" 126678 3036)
               ,(faltoo-claude-test--delta "after") ,(faltoo-claude-test--result))
              (("user" "Reply") ("turn") ("status" "Context compacted automatically: 126,678 → 3,036 tokens")
               ("answer" "after") ("done" t)))
             ("An interrupted turn reads as cancelled"
              ,(lambda () (setq faltoo-claude--interrupting t))
              (,(faltoo-claude-test--replay "Hi") ,(faltoo-claude-test--delta "Partial")
               ((type . "result") (subtype . "error_during_execution") (is_error . t)))
              (("user" "Hi") ("turn") ("answer" "Partial") ("status" "Cancelled.") ("done" nil)))))
        (ert-info (name)
          (should (equal (faltoo-claude-test--outline root workspace messages setup) expected)))))))

(ert-deftest faltoo-claude-context-warns-once-per-level-until-compacted ()
  "Scenario: Long contexts warn once at each level, and again only after compacting."
  (faltoo-claude-test--with-home
    (make-directory workspace t)
    (let ((faltoo-claude-context-warnings '(500000 750000))
          messages)
      ;; Given turns whose context grows, then compacts and grows again.
      (pcase-dolist (`(,tokens . ,before) `((400000) (520000) (600000) (760000) (800000)
                                            (510000 ,(faltoo-claude-test--compact "auto" 966000 30000))))
        (setq messages (append messages (list (faltoo-claude-test--replay "go")) before
                               `(((type . "assistant")
                                  (message . ((usage . ((input_tokens . ,tokens) (output_tokens . 1000)))
                                              (content . [])))))
                               (list (faltoo-claude-test--result)))))
      ;; Then each level warns once, and a compaction resets them.
      (should (equal (seq-filter (lambda (item) (equal (car item) "status"))
                                 (faltoo-claude-test--outline root workspace messages))
                     '(("status" "Context is 521k tokens; consider /compact")
                       ("status" "Context is 761k tokens; consider /compact")
                       ("status" "Context compacted automatically: 966,000 → 30,000 tokens")
                       ("status" "Context is 511k tokens; consider /compact")))))))

;;; Through the request layer

(defmacro faltoo-claude-test--with-claude (script &rest body)
  "Run BODY with a stand-in Claude running shell SCRIPT for `workspace'.
Binds `written', a function returning the messages written to it."
  (declare (indent 1))
  `(faltoo-claude-test--with-home
     (make-directory workspace t)
     (let* ((faltoo-claude-command (faltoo-claude-test--fake root ,script))
            (faltoo-claude-processes (make-hash-table :test #'equal))
            (faltoo-submitting-workspaces (make-hash-table :test #'equal))
            (faltoo-queue-paused-workspaces (make-hash-table :test #'equal))
            (faltoo-request-stream-flush-delay 0)
            (sent nil)
            (written (lambda () sent)))
       (unwind-protect
           (cl-letf (((symbol-function 'ding) #'ignore)
                     ((symbol-function 'faltoo-claude--write)
                      (lambda (_process message) (setq sent (append sent (list message))))))
             ,@body)
         (when-let* ((process (gethash workspace faltoo-claude-processes)))
           (faltoo-claude--quit process))
         (dolist (name (list (faltoo-chat-buffer-name-for workspace) (faltoo-queue-buffer-name-for workspace)))
           (when (get-buffer name)
             ;; Queued text would ask before killing its buffer.
             (with-current-buffer name (let ((inhibit-read-only t)) (erase-buffer)))
             (kill-buffer name)))))))

(defun faltoo-claude-test--prompts (messages)
  "Return the prompt texts among written MESSAGES."
  (mapcar (lambda (message) (alist-get 'content (alist-get 'message message)))
          (seq-filter (lambda (message) (equal (alist-get 'type message) "user")) messages)))

(ert-deftest faltoo-claude-prompt-shows-when-sent-and-owns-its-echoed-turn ()
  "Scenario: A prompt shows when sent; its echoed turn streams to its popup, then the queue moves on."
  (faltoo-claude-test--with-claude "exec cat >/dev/null"
    (let ((popup (get-buffer-create "*Faltoo Claude Test Popup*"))
          done)
      (with-current-buffer popup (erase-buffer))
      ;; Given a prompt with a popup is sent, and another waits.
      (faltoo-request-message "question" popup (lambda (ok) (setq done ok)) nil workspace)
      (faltoo-request-message "follow-up" nil nil nil workspace)
      (should (equal (faltoo-claude-test--prompts (funcall written)) '("question")))
      (with-current-buffer (faltoo-chat-buffer-name-for workspace)
        (should (string-match-p "# User\n\nquestion\n\n---\n# Assistant · answering\n\n> Submitted message"
                                (buffer-string))))

      ;; When Claude's own turn races it, then echoes and answers it.
      (let ((process (gethash workspace faltoo-claude-processes)))
        (faltoo-claude-test--feed process (list (faltoo-claude-test--delta "racing") (faltoo-claude-test--result)))
        (should (faltoo-workspace-submitting-p workspace))
        (faltoo-claude-test--feed process (list (faltoo-claude-test--replay "question")
                                                (faltoo-claude-test--delta "the answer")
                                                (faltoo-claude-test--result))))

      ;; Then both stream into its one section and popup, with no second copy of the
      ;; prompt; its callback runs and the next prompt is sent.
      (with-current-buffer (faltoo-chat-buffer-name-for workspace)
        (should (string-match-p "# User\n\nquestion\n\n---\n# Assistant[^\n]*\n\n> Submitted message[^\n]*\n\nracingthe answer"
                                (buffer-string)))
        (should (= (how-many "^question$" (point-min) (point-max)) 1)))
      (with-current-buffer popup
        (should (string-match-p "the answer" (buffer-string))))
      (should (eq done t))
      (should (equal (faltoo-claude-test--prompts (funcall written)) '("question" "follow-up")))
      (kill-buffer popup))))

(ert-deftest faltoo-claude-status-lines-follow-the-last-answer-or-join-the-open-one ()
  "Scenario: A model switch is a quoted line, never a user turn or prompt text."
  (faltoo-claude-test--with-claude "exec cat >/dev/null"
    (let ((switch (lambda (model) (faltoo-claude-test--replay
                                   (format "<local-command-stdout>Set model to `%s`</local-command-stdout>" model)))))
      ;; Given an answered prompt and a draft.
      (faltoo-request-message "question" nil nil nil workspace)
      (faltoo-claude-test--feed (gethash workspace faltoo-claude-processes)
                                (list (faltoo-claude-test--replay "question") (faltoo-claude-test--delta "the answer")
                                      (faltoo-claude-test--result)))
      (with-current-buffer (faltoo-chat-buffer-name-for workspace)
        (goto-char (point-max))
        (insert "draft"))

      ;; When Claude reports switches while idle, they follow the last answer, above the draft.
      (faltoo-claude-test--feed (gethash workspace faltoo-claude-processes)
                                (list (funcall switch "fable") (funcall switch "opus")))
      (with-current-buffer (faltoo-chat-buffer-name-for workspace)
        (should (string-match-p (concat "the answer\n\n> Assistant took[^\n]*\n\n> Set model to `fable`\n\n"
                                        "> Set model to `opus`\n\n---\n# User\n\ndraft\\'")
                                (buffer-string)))
        (should (string= (faltoo-chat--prompt-text) "draft"))
        (delete-region faltoo-chat-prompt-marker (point-max)))

      ;; When one arrives while an answer is open, it joins that answer.
      (faltoo-request-message "next" nil nil nil workspace)
      (faltoo-claude-test--feed (gethash workspace faltoo-claude-processes) (list (funcall switch "sonnet")))
      (with-current-buffer (faltoo-chat-buffer-name-for workspace)
        (should (string-match-p "next\n\n---\n# Assistant · answering\n\n> Submitted message[^\n]*\n> Set model to `sonnet`\n"
                                (buffer-string)))))))

(ert-deftest faltoo-claude-exit-returns-the-unanswered-prompt-to-a-paused-queue ()
  "Scenario: Claude dying before echoing a prompt shows its error and keeps the prompt."
  ;; Given a Claude that fails on its first message.
  (faltoo-claude-test--with-claude "read line; echo 'No conversation found' >&2; exit 1"
    (cl-letf (((symbol-function 'faltoo-claude--write)
               (lambda (process message) (process-send-string process (concat (json-serialize message) "\n")))))
      ;; When a prompt is sent and Claude exits.
      (faltoo-request-message "question" nil nil nil workspace)
      (let ((process (gethash workspace faltoo-claude-processes)))
        (while (buffer-live-p (process-buffer process))
          (accept-process-output nil 0.05))))
    ;; Then its section shows the error, the workspace is idle, and the queue is
    ;; paused with the prompt kept.
    (with-current-buffer (faltoo-chat-buffer-name-for workspace)
      (should (string-match-p "Error: No conversation found" (buffer-string))))
    (should-not (faltoo-workspace-submitting-p workspace))
    (should (faltoo-queue-paused-p workspace))
    (should (= (faltoo-queue-count workspace) 1))))

(ert-deftest faltoo-claude-writes-prompts-commands-steers-and-interrupts ()
  "Scenario: Prompts, steers, and cancels go straight to the running Claude."
  (faltoo-claude-test--with-claude "exec cat >/dev/null"
    (cl-letf (((symbol-function 'faltoo-workspace) (lambda () workspace))
              ((symbol-function 'faltoo-popup-read) (lambda (_title _workspace on-submit &rest _)
                                                      (funcall on-submit "use the helper"))))
      ;; When a slash command is sent, steered, then cancelled.
      (faltoo-request-message "/code-review low" nil nil nil workspace)
      (faltoo-claude-steer)
      (faltoo-request-cancel workspace)
      (let ((process (gethash workspace faltoo-claude-processes)))
        ;; Then the command is remembered, as Claude does not echo it, and so is the steer.
        (with-current-buffer (process-buffer process)
          (should (equal faltoo-claude--command "/code-review low"))
          (should (equal faltoo-claude--steer "use the helper"))
          (should faltoo-claude--interrupting))
        ;; And the steer is written, not queued, then the interrupt keeps Claude running.
        (should (equal (faltoo-claude-test--prompts (funcall written)) '("/code-review low" "use the helper")))
        (should (= (faltoo-queue-count workspace) 0))
        (should (equal (alist-get 'request (car (last (funcall written)))) '((subtype . "interrupt"))))
        (should (process-live-p process))))))

(ert-deftest faltoo-claude-stopping-confirms-running-background-tasks ()
  "Scenario: Stopping Claude asks first while its background tasks run; idle expiry waits for them."
  (faltoo-claude-test--with-claude "exec cat >/dev/null"
    (let ((process (faltoo-claude--process workspace))
          answer asked)
      (cl-letf (((symbol-function 'faltoo-workspace) (lambda () workspace))
                ((symbol-function 'yes-or-no-p) (lambda (prompt) (setq asked prompt) answer)))
        ;; Given a background task runs.
        (faltoo-claude-test--feed process '(((type . "system") (subtype . "background_tasks_changed")
                                             (tasks . [((task_id . "b1"))]))))
        (should-not (buffer-local-value 'faltoo-claude--idle-timer (process-buffer process)))
        ;; When declining to stop, Claude keeps running.
        (should-error (faltoo-restart) :type 'user-error)
        (should (string-match-p "kills 1 Claude background tasks" asked))
        (should (process-live-p process))
        ;; When confirming, it stops.
        (setq answer t)
        (faltoo-restart)
        (should-not (process-live-p process))))))

;;; Commands

(ert-deftest faltoo-claude-model-and-effort-pick-from-what-claude-offers ()
  "Scenario: /model and /effort list Claude's choices, switch it live, and survive a restart."
  (faltoo-claude-test--with-claude "exec cat >/dev/null"
    (let ((replies
           '(("list_models" (models ((value . "opus") (resolvedModel . "claude-opus-5-5")
                                     (displayName . "Opus 5.5") (description . "Complex work")
                                     (supportedEffortLevels "low" "medium" "max"))
                                    ((value . "sonnet") (resolvedModel . "claude-sonnet-5-5")
                                     (displayName . "Sonnet 5.5") (description . "Everyday tasks"))
                                    ((value . "new") (resolvedModel . "claude-new") (displayName . "New")
                                     (disabled . t))))
             ("get_settings" (applied (model . "claude-opus-5-5") (effort . "medium")))))
          requests shown pick args)
      (cl-letf (((symbol-function 'faltoo-workspace) (lambda () workspace))
                ;; Claude answers each control request at once.
                ((symbol-function 'faltoo-claude--write)
                 (lambda (process message)
                   (let ((request (alist-get 'request message)))
                     (push request requests)
                     (with-current-buffer (process-buffer process)
                       (faltoo-claude--handle
                        `((type . "control_response")
                          (response . ((subtype . "success") (request_id . ,(alist-get 'request_id message))
                                       (response . ,(cdr (assoc (alist-get 'subtype request) replies)))))))))))
                ((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (let ((annotate (completion-metadata-get (completion-metadata "" collection nil)
                                                            'annotation-function))
                         (all (all-completions "" collection)))
                     (push (list all (mapcar (lambda (label) (substring-no-properties (or (funcall annotate label) "")))
                                             all))
                           shown)
                     pick))))
        ;; When picking Sonnet, then max effort.
        (setq pick "Sonnet 5.5")
        (faltoo-claude-model)
        (setq pick "max")
        (faltoo-claude-effort)
        ;; And Claude restarts.
        (faltoo-claude--quit (gethash workspace faltoo-claude-processes))
        (cl-letf (((symbol-function 'faltoo-claude--start) (lambda (_workspace start-args &rest _) (setq args start-args))))
          (remhash workspace faltoo-claude-processes)
          (faltoo-claude--process workspace)))
      ;; Then usable models and the current model's levels were offered, current marked.
      (should (equal (reverse shown)
                     '((("Opus 5.5" "Sonnet 5.5") ("  current · Complex work" "  Everyday tasks"))
                       (("low" "medium" "max") ("" "  current" "")))))
      ;; And Claude switched live, the mode line names the model, and a restart keeps the choices.
      (should (equal (faltoo-workspace-setting workspace 'model) "Sonnet 5.5"))
      (should (equal (seq-remove (lambda (request) (member (alist-get 'subtype request) '("list_models" "get_settings")))
                                 (reverse requests))
                     '(((subtype . "set_model") (model . "sonnet"))
                       ((subtype . "apply_flag_settings") (settings . ((effortLevel . "max")))))))
      (should (equal (last args 4) '("--model" "sonnet" "--effort" "max"))))))

(ert-deftest faltoo-claude-btw-streams-a-side-answer-into-a-reusable-buffer ()
  "Scenario: /btw asks an unsaved fork in its own buffer without taking focus; a new one replaces it."
  (faltoo-claude-test--with-home
    (faltoo-set-workspace-setting workspace 'claude-session "s1")
    (let ((questions '("How many words?" "Which file?"))
          calls)
      (cl-letf (((symbol-function 'faltoo-workspace) (lambda () workspace))
                ((symbol-function 'display-buffer) #'ignore)
                ((symbol-function 'faltoo-popup-read)
                 (lambda (_title _workspace on-submit &rest _) (funcall on-submit (pop questions))))
                ((symbol-function 'faltoo-claude--start)
                 (lambda (_workspace args sent) (push (cons args sent) calls))))
        (with-temp-buffer
          (let ((origin (current-buffer))
                (name (format "*Faltoo BTW: %s*" (file-name-nondirectory (directory-file-name workspace)))))
            ;; Given a side question streams an answer.
            (faltoo-claude-btw)
            (pcase-let ((`(,args . ,sent) (car calls)))
              ;; Then it forks the session unsaved, framed as a side question.
              (should (equal (seq-take args 5) '("-p" "--resume" "s1" "--fork-session" "--no-session-persistence")))
              (should (string-match-p "\\`This is a side question.*\n\nHow many words\\?\\'" (car (last args))))
              (funcall (plist-get sent :on-event) '((classes . "tool") (text . "Read: notes.txt")))
              (funcall (plist-get sent :on-event) '((classes . "answer") (text . "Twelve.")))
              (funcall (plist-get sent :on-done) t))
            ;; And its buffer shows the question and answer, read-only, and focus stays put.
            (should (eq (current-buffer) origin))
            (with-current-buffer name
              (should buffer-read-only)
              (should (string-match-p "How many words\\?[^z]*> Read: notes.txt[^z]*Twelve\\." (buffer-string))))

            ;; When asking another, then late output of the first arrives.
            (faltoo-claude-btw)
            (funcall (plist-get (cdr (cadr calls)) :on-event) '((classes . "answer") (text . "stale")))
            (funcall (plist-get (cdr (car calls)) :on-event) '((classes . "answer") (text . "src/app.el")))

            ;; Then the buffer holds only the new question and its answer.
            (with-current-buffer name
              (should (string-match-p "Which file\\?[^z]*src/app\\.el" (buffer-string)))
              (should-not (string-match-p "How many words\\|stale\\|Twelve" (buffer-string)))
              (kill-buffer))))))))

;;; faltoo-claude-test.el ends here
