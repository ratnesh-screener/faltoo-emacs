;;; faltoo-session-test.el --- Command menu, connector choice, and saved prompts specs -*- lexical-binding: t; -*-

(require 'faltoo-test-helper
         (expand-file-name "faltoo-test-helper.el" (file-name-directory load-file-name)))

(ert-deftest faltoo-command-and-prompt-template-bindings-are-separate ()
  "Scenario: Commands and saved prompt templates use separate keybindings."
  ;; Then command completion is on C-c /, while template insertion is on C-c p.
  (dolist (map (list faltoo-chat-mode-map faltoo-ask-mode-map))
    (should (eq (lookup-key map (kbd "C-c /")) #'faltoo-run-session-command))
    (should (eq (lookup-key map (kbd "C-c p")) #'faltoo-insert-prompt-template))))

(ert-deftest faltoo-run-session-command-runs-built-in-command ()
  "Scenario: C-c / lists command names, described in annotations, and runs the one picked."
  (with-temp-buffer
    (let (reset-called labels annotation)
      ;; Given the connector offers /reset.
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq labels (all-completions "" collection)
                         annotation (funcall (completion-metadata-get (completion-metadata "" collection nil)
                                                                      'annotation-function)
                                             "/reset"))
                   "/reset"))
                ((symbol-function 'faltoo-claude-reset)
                 (lambda () "Start a fresh session.\nMore detail." (interactive) (setq reset-called t))))

        ;; When choosing /reset from the command picker.
        (faltoo-run-session-command))

      ;; Then only names are matched; the description is an annotation.
      (should (member "/reset" labels))
      (should (equal (substring-no-properties annotation) "  Start a fresh session."))
      ;; And no prompt text is inserted; the command executes directly.
      (should reset-called)
      (should (string-empty-p (buffer-string))))))

(defconst faltoo-test--subagents
  '(((id . "a1") (description . "Count entries") (agent_type . "general-purpose")
     (model . "claude-haiku-4-5") (modified . "5 Oct 14:00"))
    ((id . "a2") (description . "Review diff") (agent_type . "Explore") (model . "") (modified . "5 Oct 13:00"))))

(ert-deftest faltoo-subagent-opens-the-agent-at-point-read-only-and-refreshes ()
  "Scenario: On a transcript Agent line, C-c f A opens that sub-agent's conversation."
  (should (eq (keymap-lookup faltoo-command-map "A") #'faltoo-subagent))
  (let (fetched)
    (cl-letf (((symbol-function 'faltoo-workspace) (lambda () "/repo/"))
              ((symbol-function 'faltoo-claude--subagents) (lambda (_workspace) faltoo-test--subagents))
              ((symbol-function 'faltoo-claude--history)
               (lambda (file &rest _)
                 (push (string-remove-prefix "agent-" (file-name-base file)) fetched)
                 '(((role . "user") (text . "Run ls /"))
                   ((role . "tool") (text . "Bash: List root"))
                   ((role . "assistant") (text . "17")))))
              ((symbol-function 'completing-read)
               (lambda (&rest _args) (error "Should open the agent at point without asking"))))
      ;; Given point is on a transcript Agent line naming its model.
      (with-temp-buffer
        (insert "> Agent (sonnet): Review diff\n")
        (goto-char (point-min))

        ;; When opening sub-agents.
        (faltoo-subagent))

      ;; Then that agent's conversation renders read-only, and g re-reads it.
      (with-current-buffer "*Faltoo Agent: Review diff*"
        (should buffer-read-only)
        (should (string-match-p "# User\n\nRun ls /[^z]*# Assistant[^z]*> Bash: List root[^z]*17"
                                (buffer-string)))
        (should (eq (keymap-lookup (current-local-map) "g") #'faltoo-agent-refresh))
        (faltoo-agent-refresh)
        (kill-buffer))
      (should (equal fetched '("a2" "a2"))))))

(ert-deftest faltoo-subagent-picks-by-description-with-type-and-time-annotations ()
  "Scenario: Away from an Agent line, sub-agents are picked by description."
  (let (annotations opened)
    (cl-letf (((symbol-function 'faltoo-workspace) (lambda () "/repo/"))
              ((symbol-function 'faltoo-claude--subagents) (lambda (_workspace) faltoo-test--subagents))
              ((symbol-function 'faltoo-claude--history)
               (lambda (file &rest _) (setq opened (string-remove-prefix "agent-" (file-name-base file))) nil))
              ((symbol-function 'completing-read)
               (lambda (_prompt collection &rest _args)
                 (let ((annotate (completion-metadata-get (completion-metadata "" collection nil)
                                                          'annotation-function)))
                   (setq annotations (mapcar (lambda (label) (substring-no-properties (funcall annotate label)))
                                             (all-completions "" collection)))
                   "Count entries"))))
      (with-temp-buffer (faltoo-subagent))
      (kill-buffer "*Faltoo Agent: Count entries*")

      ;; A sub-agent that has not answered yet has no model to show.
      (should (equal annotations '("  general-purpose · claude-haiku-4-5 · 5 Oct 14:00"
                                   "  Explore · 5 Oct 13:00")))
      (should (equal opened "a1")))))

(ert-deftest faltoo-paste-image-inserts-a-path-claude-can-read ()
  "Scenario: A clipboard image is saved to a file and its path inserted."
  (let ((png (unibyte-string #x89 ?P ?N ?G 13 10 26 10 0 #xff))
        ;; macOS answers an empty string when no image is copied.
        (clipboard ""))
    (cl-letf (((symbol-function 'gui-get-selection)
               (lambda (_selection type) (and (eq type 'image/png) clipboard))))
      (with-temp-buffer
        ;; Given no image on the clipboard, pasting refuses.
        (should-error (faltoo-paste-image) :type 'user-error)

        ;; When a PNG is on the clipboard.
        (setq clipboard png)
        (insert "look at ")
        (faltoo-paste-image)

        ;; Then its path is inserted, and the file holds the exact bytes.
        (should (string-match "\\`look at `\\(/.+\\.png\\)`\\'" (buffer-string)))
        (let ((file (match-string 1 (buffer-string))))
          (unwind-protect
              (should (equal (with-temp-buffer
                               (set-buffer-multibyte nil)
                               (insert-file-contents-literally file)
                               (buffer-string))
                             png))
            (delete-file file))))))
  ;; And it is bound wherever file references are.
  (dolist (map (list faltoo-chat-mode-map faltoo-ask-mode-map faltoo-comment-mode-map faltoo-input-mode-map))
    (should (eq (lookup-key map (kbd "C-c C-v")) #'faltoo-paste-image))))

(ert-deftest faltoo-insert-prompt-template-pastes-a-saved-prompt ()
  "Scenario: C-c p offers the prompts in `faltoo-prompts-directory' and inserts one."
  (let ((faltoo-prompts-directory (file-name-as-directory (file-truename (make-temp-file "faltoo-prompts" t))))
        labels)
    (unwind-protect
        (with-temp-buffer
          ;; Given two saved prompts, and a hidden file that is not one.
          (write-region "Please write a focused\ncommit message.\n" nil
                        (expand-file-name "commit.md" faltoo-prompts-directory))
          (write-region "Pull, then rebase.\n" nil (expand-file-name "pull.md" faltoo-prompts-directory))
          (write-region "x" nil (expand-file-name ".DS_Store" faltoo-prompts-directory))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt collection &rest _args)
                       (setq labels (all-completions "" collection))
                       (car labels))))
            ;; When picking the first.
            (faltoo-insert-prompt-template))
          ;; Then each is named by its file, previewed on one line, and inserted as written.
          (should (equal labels '("commit — Please write a focused commit message."
                                  "pull — Pull, then rebase.")))
          (should (equal (buffer-string) "Please write a focused\ncommit message.")))
      (delete-directory faltoo-prompts-directory t))))

(ert-deftest faltoo-connector-choice-is-per-workspace-and-saved ()
  "Scenario: A workspace keeps its chosen connector across restarts; others use the default."
  (let* ((dir (make-temp-file "faltoo-workspaces" t))
         (faltoo-workspaces-file (expand-file-name "faltoo/workspaces.eld" dir))
         (faltoo-workspace-settings nil)
         (faltoo-connectors '((claude . "Claude") (agy . "Gemini")))
         refreshed labels)
    (unwind-protect
        (cl-letf (((symbol-function 'faltoo-workspace) (lambda () "/repo-a/"))
                  ((symbol-function 'faltoo-chat-refresh) (lambda (workspace) (setq refreshed workspace)))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt collection &rest _)
                     (setq labels (all-completions "" collection))
                     "Gemini")))
          ;; Given repo A had a model saved from the previous connector.
          (faltoo-set-workspace-setting "/repo-a/" 'model "claude-opus-5-5")
          ;; When choosing Gemini in one workspace.
          (call-interactively #'faltoo-choose-connector)
          ;; Then the CLIs were offered by their display names.
          (should (equal labels '("Claude" "Gemini")))
          ;; And it uses agy, clears the old model, and shows its transcript, while another keeps the default.
          (should (eq (faltoo-connector "/repo-a/") 'agy))
          (should-not (faltoo-workspace-setting "/repo-a/" 'model))
          (should (eq (faltoo-connector "/repo-b/") 'claude))
          (should (equal refreshed "/repo-a/"))
          ;; And after a restart the choice is read back.
          (setq faltoo-workspace-settings (faltoo-read-workspace-settings))
          (should (eq (faltoo-connector "/repo-a/") 'agy)))
      (delete-directory dir t))))

(ert-deftest faltoo-linked-repo-shares-the-session-until-unlinked ()
  "Scenario: C-c f L makes another repo's files work with this session; picking it again undoes it."
  (should (eq (keymap-lookup faltoo-command-map "L") #'faltoo-link-repo))
  (faltoo-test--with-two-temp-git-files
   (lambda (file-a root-a file-b root-b)
     (let ((faltoo-workspace-settings nil)
           (faltoo-submitting-workspaces (make-hash-table :test #'equal))
           (faltoo-comments (make-hash-table :test #'equal))
           (buffer-b (find-file-noselect file-b))
           offered)
       (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) root-b))
                 ((symbol-function 'completing-read)
                  (lambda (_prompt collection &rest _)
                    (setq offered (all-completions "" collection))
                    (car offered))))
         (with-current-buffer (find-file-noselect file-a)
           ;; When linking repo B from a file in repo A.
           (call-interactively #'faltoo-link-repo)

           ;; Then B's files belong to A's session, also after a restart.
           (setq faltoo-workspace-settings (faltoo-read-workspace-settings))
           (faltoo-set-workspace-submitting root-a t)
           (with-current-buffer buffer-b
             (should (equal (faltoo-workspace) root-a))
             (should (equal (faltoo-status-string) " Claude:answering"))
             (should (equal (faltoo-relative-file file-b) (file-relative-name file-b root-a)))
             ;; Git commands still act on B.
             (should (equal (faltoo-review--repo) root-b)))

           ;; And file references offer both repos, relative to the session's folder.
           (cl-letf (((symbol-function 'shell-command-to-string)
                      (lambda (_) (if (equal default-directory root-a) "a.py\n" "b.py\n"))))
             (with-temp-buffer
               (setq faltoo-buffer-workspace root-a)
               (faltoo-insert-file-reference))
             (should (equal offered (list "a.py" (file-relative-name file-b root-a)))))

           ;; And an answer reloads the files it changed in B.
           (write-region "b = 2\n" nil file-b nil 'silent)
           (set-file-times file-b (time-add nil 5))
           (faltoo-reload-workspace-buffers root-a)
           (should (equal (with-current-buffer buffer-b (buffer-string)) "b = 2\n"))

           ;; When picking B again, listed first, it is on its own again.
           (call-interactively #'faltoo-link-repo)
           (should (equal (car offered) (abbreviate-file-name root-b)))
           (should (equal (with-current-buffer buffer-b (faltoo-workspace)) root-b))))))))

(ert-deftest faltoo-link-repo-refuses-links-that-would-lose-something ()
  "Scenario: A repo can't be linked to itself, over its own links, or with comments pending."
  (faltoo-test--with-two-temp-git-files
   (lambda (_file-a root-a _file-b root-b)
     (pcase-dolist (`(,repo ,settings ,comments)
                    `((,root-a nil nil)
                      (,root-b (("/third/" linked-to ,root-b)) nil)
                      (,root-b nil (,(make-faltoo-comment :text "pending")))))
       (let ((faltoo-workspace-settings settings)
             (faltoo-comments (make-hash-table :test #'equal))
             (default-directory root-a))
         (faltoo-comments--set comments root-b)
         (should-error (faltoo-link-repo repo) :type 'user-error)
         (should-not (faltoo-workspace-setting repo 'linked-to)))))))

;;; faltoo-session-test.el ends here
