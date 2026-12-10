;;; faltoo-chat-test.el --- Transcript specs -*- lexical-binding: t; -*-

(require 'faltoo-test-helper
         (expand-file-name "faltoo-test-helper.el" (file-name-directory load-file-name)))

(ert-deftest faltoo-chat-targets-current-folder-outside-git ()
  "Scenario: Repo transcript opens from a non-Git folder using that folder as workspace."
  (let ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-non-git-chat" t))))
        captured-workspace)
    (unwind-protect
        (let ((default-directory root)
              (faltoo-last-non-git-workspace-message nil))
          (cl-letf (((symbol-function 'faltoo-connector-history)
                     (lambda (_connector workspace _turns)
                       (setq captured-workspace workspace)
                       nil))
                    ((symbol-function 'pop-to-buffer) (lambda (buf &rest _args) buf))
                    ((symbol-function 'message) (lambda (&rest _args) nil)))
            ;; When the repo transcript is opened outside Git.
            (faltoo-chat)

            ;; Then the bridge receives the current folder as the workspace.
            (should (equal captured-workspace (file-name-as-directory (file-truename root))))))
      (when (get-buffer (faltoo-chat-buffer-name-for root))
        (kill-buffer (faltoo-chat-buffer-name-for root)))
      (delete-directory root t))))

(ert-deftest faltoo-chat-directory-opens-selected-git-workspace ()
  "Scenario: Directory selection opens its repository transcript without visiting a file."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-chat-directory" t))))
         (nested (expand-file-name "src/" root))
         captured-workspace)
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" root))
          (make-directory nested)
          ;; Given directory completion selects a folder inside a Git repository.
          (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _args) nested))
                    ((symbol-function 'faltoo-chat-refresh)
                     (lambda (workspace) (setq captured-workspace workspace))))
            ;; When opening a transcript by directory.
            (call-interactively #'faltoo-chat-directory))

          ;; Then the repository-root transcript is opened directly.
          (should (equal captured-workspace (file-truename root))))
      (delete-directory root t))))

(ert-deftest faltoo-generic-chat-opens-repo-independent-transcript ()
  "Scenario: Generic chat uses a fixed non-Git workspace instead of the current repo."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-generic" t))))
         (workspace (expand-file-name "quick-chat/" root))
         (faltoo-generic-chat-directory workspace)
         captured-workspace)
    (unwind-protect
        (progn
          ;; Given the generic workspace has no Git metadata.
          (cl-letf (((symbol-function 'faltoo-connector-history)
                     (lambda (_connector workspace _turns)
                       (setq captured-workspace workspace)
                       nil))
                    ((symbol-function 'pop-to-buffer) (lambda (buf &rest _args) buf)))

            ;; When generic chat opens.
            (faltoo-generic-chat))

          ;; Then it creates and renders the repo-independent transcript.
          (should (file-directory-p workspace))
          (should (equal captured-workspace (file-name-as-directory (file-truename workspace))))
          (should (get-buffer "*Faltoo Chat*"))
          (with-current-buffer "*Faltoo Chat*"
            (should (equal default-directory (file-name-as-directory (file-truename workspace))))
            (should (equal faltoo-buffer-workspace (file-name-as-directory (file-truename workspace))))))
      (when (get-buffer "*Faltoo Chat*")
        (kill-buffer "*Faltoo Chat*"))
      (delete-directory root t))))

(ert-deftest faltoo-generic-chat-send-targets-generic-workspace ()
  "Scenario: Sending from generic chat routes the request to the generic workspace."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-generic" t))))
         (workspace (expand-file-name "quick-chat/" root))
         (faltoo-generic-chat-directory workspace)
         captured)
    (unwind-protect
        (progn
          ;; Given the generic chat prompt has a quick question.
          (cl-letf (((symbol-function 'faltoo-connector-history) (lambda (&rest _args) nil))
                    ((symbol-function 'pop-to-buffer) (lambda (buf &rest _args) buf)))
            (faltoo-generic-chat))
          (with-current-buffer "*Faltoo Chat*"
            (insert "quick question")

            ;; When the prompt is submitted.
            (cl-letf (((symbol-function 'faltoo-request-message)
                       (lambda (text popup on-done skip-transcript-user workspace)
                         (setq captured (list text popup on-done skip-transcript-user workspace)))))
              (faltoo-chat-send)))

          ;; Then the request bypasses Git-root lookup and uses the generic workspace.
          (should (equal (nth 0 captured) "quick question"))
          (should (eq (nth 3 captured) t))
          (should (equal (nth 4 captured) (file-name-as-directory (file-truename workspace)))))
      (when (get-buffer "*Faltoo Chat*")
        (kill-buffer "*Faltoo Chat*"))
      (delete-directory root t))))

(ert-deftest faltoo-chat-buffer-exposes-workspace-path-to-buffer-annotations ()
  "Scenario: Buffer completion annotations can show transcript workspace paths."
  (let ((workspace (file-name-as-directory (file-truename (make-temp-file "faltoo-annotated-workspace" t)))))
    (unwind-protect
        (let ((buf (faltoo-chat-buffer workspace)))
          ;; When a transcript buffer is created.
          ;; Then it exposes the workspace through Emacs' standard buffer directory metadata.
          (with-current-buffer buf
            (should (equal list-buffers-directory (file-name-as-directory (file-truename workspace))))))
      (when (get-buffer (faltoo-chat-buffer-name-for workspace))
        (kill-buffer (faltoo-chat-buffer-name-for workspace)))
      (delete-directory workspace t))))

(ert-deftest faltoo-chat-uses-separate-transcripts-per-workspace ()
  "Scenario: Each Git repo gets its own transcript buffer and default directory."
  (faltoo-test--with-two-temp-git-files
   (lambda (_file-a root-a _file-b root-b)
     ;; Given two workspaces render transcripts.
     (let ((chat-a (faltoo-chat-render '(((role . "assistant") (text . "from a"))) root-a))
           (chat-b (faltoo-chat-render '(((role . "assistant") (text . "from b"))) root-b)))

       ;; Then each transcript is separate and bound to its workspace root.
       (should-not (eq chat-a chat-b))
       (with-current-buffer chat-a
         (should (equal default-directory (file-name-as-directory (file-truename root-a))))
         (should (string-match-p "from a" (buffer-string))))
       (with-current-buffer chat-b
         (should (equal default-directory (file-name-as-directory (file-truename root-b))))
         (should (string-match-p "from b" (buffer-string))))))))

(ert-deftest faltoo-chat-send-targets-transcript-workspace ()
  "Scenario: Sending from a repo transcript keeps using that transcript's Git root."
  (faltoo-test--with-two-temp-git-files
   (lambda (_file-a _root-a _file-b root-b)
     ;; Given a transcript exists for the second repository.
     (let ((chat-b (faltoo-chat-render nil root-b)) captured-workspace)
       (with-current-buffer chat-b
         (insert "continue here")

         ;; When sending from inside that transcript.
         (cl-letf (((symbol-function 'faltoo-request-message)
                    (lambda (_text &optional _popup _on-done _skip-transcript-user workspace)
                      (setq captured-workspace workspace))))
           (faltoo-chat-send)))

       ;; Then the transcript's workspace is used, not some other current buffer.
       (should (equal captured-workspace (file-name-as-directory (file-truename root-b))))))))

(ert-deftest faltoo-chat-opens-editable-user-prompt ()
  "Scenario: Transcript opens with an editable user prompt."
  (let ((messages '(((role . "assistant") (text . "hello")))))
    ;; Given persisted Faltoo messages exist.

    ;; When rendering the transcript.
    (let ((buf (faltoo-chat-render messages)))

      ;; Then the buffer is editable and point starts in the user prompt.
      (with-current-buffer buf
        (should (derived-mode-p 'faltoo-chat-mode))
        (should-not buffer-read-only)
        (should (markerp faltoo-chat-prompt-marker))
        (should (= (point) faltoo-chat-prompt-marker))
        (should (string-match-p "# User" (buffer-string)))))))

(ert-deftest faltoo-chat-mode-uses-markdown-mode-for-transcript-styling ()
  "Scenario: Transcript uses Markdown mode styling."
  ;; Given the transcript buffer is rendered.
  (let ((buf (faltoo-chat-render nil)))

    ;; Then it derives from Markdown mode and uses Markdown headings.
    (with-current-buffer buf
      (should (derived-mode-p 'markdown-mode))
      (should (string-match-p "# User" (buffer-string))))))

(ert-deftest faltoo-chat-render-separates-message-blocks-with-blank-lines ()
  "Scenario: Transcript message blocks have breathing room between them."
  (let ((buf (faltoo-chat-render '(((role . "user") (text . "question"))
                                   ((role . "assistant") (text . "answer"))))))
    ;; Given user and assistant messages are rendered.

    ;; Then there is an empty line between message blocks.
    (with-current-buffer buf
      (should (string-match-p "question\n\n---\n# Assistant" (buffer-string))))))

(ert-deftest faltoo-chat-render-separates-transcript-headings-with-horizontal-rules ()
  "Scenario: Transcript turns are visually separated like popups."
  (let ((buf (faltoo-chat-render '(((role . "user") (text . "question"))
                                   ((role . "assistant") (text . "answer"))))))
    ;; Given multiple transcript turns are rendered.

    ;; Then later headings are preceded by Markdown horizontal rules.
    (with-current-buffer buf
      (should (string-match-p "---\n# Assistant" (buffer-string)))
      (should (string-match-p "---\n# User\n\n$" (buffer-string))))))

(ert-deftest faltoo-chat-render-highlights-user-heading-only ()
  "Scenario: User transcript headings are visually distinct without covering content."
  (let ((buf (faltoo-chat-render '(((role . "user") (text . "question"))))))
    ;; Given a user message is rendered.

    ;; Then the heading has Faltoo's user face overlay, but the body does not.
    (with-current-buffer buf
      (goto-char (point-min))
      (search-forward "User")
      (backward-char 1)
      (should (cl-some (lambda (overlay)
                         (eq (overlay-get overlay 'face) 'faltoo-chat-user-face))
                       (overlays-at (point))))
      (search-forward "question")
      (backward-char 1)
      (should-not (cl-some (lambda (overlay)
                             (eq (overlay-get overlay 'face) 'faltoo-chat-user-face))
                           (overlays-at (point)))))))

(ert-deftest faltoo-chat-render-extends-every-turn-heading-across-the-line ()
  "Scenario: Earlier user and assistant headings retain full-line backgrounds."
  (let ((buf (faltoo-chat-render '(((role . "user") (text . "question"))
                                   ((role . "assistant") (text . "answer"))))))
    (with-current-buffer buf
      (dolist (heading-face '(("User" . faltoo-chat-user-face)
                              ("Assistant" . faltoo-chat-assistant-face)))
        (goto-char (point-min))
        (search-forward (car heading-face))
        (let ((overlay (cl-find-if
                        (lambda (item)
                          (eq (overlay-get item 'face) (cdr heading-face)))
                        (overlays-at (1- (point))))))
          (should overlay)
          (should (= (overlay-end overlay) (1+ (line-end-position))))
          (should (face-attribute (cdr heading-face) :extend nil)))))))

(ert-deftest faltoo-chat-stream-extends-assistant-heading-across-the-line ()
  "Scenario: The live assistant heading has the same full-line background."
  (let ((buf (faltoo-chat-render nil)))
    (faltoo-chat-start-stream "Assistant · answering")
    (with-current-buffer buf
      (goto-char faltoo-chat-stream-heading-marker)
      (let ((overlay (cl-find-if
                      (lambda (item)
                        (eq (overlay-get item 'face) 'faltoo-chat-assistant-face))
                      (overlays-at (point)))))
        (should overlay)
        (should (= (overlay-end overlay) (1+ (line-end-position))))))))

(ert-deftest faltoo-chat-render-keeps-user-highlights-inside-user-blocks ()
  "Scenario: User highlighting does not leak into the rest of the transcript."
  (let ((buf (faltoo-chat-render '(((role . "user") (text . "question"))
                                   ((role . "assistant") (text . "answer"))))))
    ;; Given user and assistant messages are rendered.

    ;; Then assistant text is not covered by the user block face.
    (with-current-buffer buf
      (goto-char (point-min))
      (search-forward "answer")
      (backward-char 1)
      (should-not (cl-some (lambda (overlay)
                             (eq (overlay-get overlay 'face) 'faltoo-chat-user-face))
                           (overlays-at (point)))))))

(ert-deftest faltoo-chat-renders-background-notifications-as-distinct-updates ()
  "Scenario: Background notifications have the same concise live and reload rendering."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-background" t))))
         (notification "# Background update

source: faltoo-emacs:test

## message
Task completed."))
    (unwind-protect
        (dolist (path '(reload live))
          (if (eq path 'reload)
              (faltoo-chat-render
               `(((role . "user") (text . ,notification))) root)
            (with-current-buffer (faltoo-chat-buffer root)
              (let ((inhibit-read-only t))
                (setq faltoo-chat-prompt-marker nil
                      faltoo-chat-prompt-heading-marker nil)
                (faltoo-chat--clear)))
            (faltoo-chat-append-message notification root))
          (with-current-buffer (faltoo-chat-buffer root)
            (should (string-prefix-p "# Background Update

> Source: faltoo-emacs:test

Task completed."
                                     (buffer-string)))
            (should-not (string-match-p "## message" (buffer-string)))
            (goto-char (point-min))
            (should (cl-some
                     (lambda (overlay)
                       (eq (overlay-get overlay 'face) 'faltoo-chat-background-face))
                     (overlays-at (point))))))
      (when-let* ((buffer (get-buffer (faltoo-chat-buffer-name-for root))))
        (kill-buffer buffer))
      (delete-directory root t))))

(ert-deftest faltoo-chat-render-highlights-assistant-heading-only ()
  "Scenario: Assistant transcript headings are visually distinct without covering content."
  (let ((buf (faltoo-chat-render '(((role . "assistant") (text . "answer"))))))
    ;; Given an assistant message is rendered.

    ;; Then the heading has Faltoo's assistant face overlay, but the body does not.
    (with-current-buffer buf
      (goto-char (point-min))
      (search-forward "Assistant")
      (backward-char 1)
      (should (cl-some (lambda (overlay)
                         (eq (overlay-get overlay 'face) 'faltoo-chat-assistant-face))
                       (overlays-at (point))))
      (search-forward "answer")
      (backward-char 1)
      (should-not (cl-some (lambda (overlay)
                             (eq (overlay-get overlay 'face) 'faltoo-chat-assistant-face))
                           (overlays-at (point)))))))

(ert-deftest faltoo-chat-stream-preserves-reader-position ()
  "Scenario: Streaming transcript text does not drag the reader to the bottom."
  (faltoo-test--kill-chat-buffer)
  ;; Given the reader is looking at the top of a visible transcript.
  (let ((buf (faltoo-chat-render '(((role . "assistant")
                                    (text . "old answer\nline 2\nline 3\nline 4"))))))
    (with-current-buffer buf
      (goto-char (point-min)))
    (let ((window (display-buffer buf)))
      (set-window-point window (point-min))
      (set-window-start window (point-min))

      ;; When new stream text is appended.
      (faltoo-chat-append-stream "new streamed text")

      ;; Then the reader's point and scroll position stay where they were.
      (should (= (window-point window) (point-min)))
      (should (= (window-start window) (point-min))))))

(ert-deftest faltoo-chat-jumps-between-persisted-user-messages ()
  "Scenario: Transcript navigation jumps between user turns without stopping on the draft prompt."
  (let ((buf (faltoo-chat-render '(((role . "user") (text . "first question"))
                                   ((role . "assistant") (text . "first answer"))
                                   ((role . "user") (text . "second question"))
                                   ((role . "assistant") (text . "second answer"))))))
    ;; Given a transcript has multiple persisted user turns and an editable draft prompt.
    (with-current-buffer buf
      (goto-char (point-max))

      ;; When jumping backward from the draft prompt.
      (faltoo-chat-prev-user-message)

      ;; Then point lands on the latest persisted user message, not the empty draft prompt.
      (should (looking-at "# User"))
      (should (save-excursion
                (search-forward "second question" nil t)))

      ;; When jumping backward and forward between persisted user messages.
      (faltoo-chat-prev-user-message)
      (should (save-excursion
                (search-forward "first question" nil t)))
      (faltoo-chat-next-user-message)
      (should (save-excursion
                (search-forward "second question" nil t)))

      ;; Then the editable draft prompt is skipped by next-user navigation,
      ;; and point stays on the last message.
      (let ((last (point)))
        (should-error (faltoo-chat-next-user-message) :type 'user-error)
        (should (= (point) last))))))

(ert-deftest faltoo-chat-user-message-navigation-has-transcript-bindings ()
  "Scenario: Transcript buffers expose explicit previous/next user-turn bindings."
  ;; Given transcript-mode keybindings are active.

  ;; Then C-c C-p and C-c C-n navigate user messages.
  (should (eq (lookup-key faltoo-chat-mode-map (kbd "C-c C-p"))
              #'faltoo-chat-prev-user-message))
  (should (eq (lookup-key faltoo-chat-mode-map (kbd "C-c C-n"))
              #'faltoo-chat-next-user-message)))

(ert-deftest faltoo-chat-render-shows-persisted-tool-summaries-without-headings ()
  "Scenario: Persisted tool summaries do not inflate the heading list."
  (let ((buf (faltoo-chat-render '(((role . "tool") (text . "Shell: inspect files"))))))
    ;; Given a persisted tool message is rendered.

    ;; Then it is a one-line summary, not its own Tool heading.
    (with-current-buffer buf
      (should (string-match-p "> Shell: inspect files" (buffer-string)))
      (should-not (string-match-p "\* Tool" (buffer-string)))
      (goto-char (point-min))
      (search-forward "inspect files")
      (backward-char 1)
      (should (cl-some (lambda (overlay)
                         (eq (overlay-get overlay 'face) 'faltoo-chat-tool-face))
                       (overlays-at (point)))))))

(ert-deftest faltoo-chat-refresh-loads-configured-number-of-turns ()
  "Scenario: Transcript refresh asks the bridge for the configured turn count."
  (let ((faltoo-chat-turns 12) captured-turns)
    ;; Given a transcript turn limit is configured.

    ;; When refreshing the transcript.
    (cl-letf (((symbol-function 'faltoo-connector-history)
               (lambda (_connector _workspace turns)
                 (setq captured-turns turns)
                 nil))
              ((symbol-function 'pop-to-buffer) (lambda (&rest _args) nil)))
      (faltoo-chat-refresh))

    ;; Then the bridge receives that turn count.
    (should (= captured-turns 12))))

(ert-deftest faltoo-chat-load-more-sets-the-visible-turn-count ()
  "Scenario: Loading more doubles the visible turns, or uses an exact prefix count."
  (pcase-dolist (`(,arg ,expected) '((nil 20) (50 50)))
    (let ((faltoo-chat-turns 10) captured-turns)
      (cl-letf (((symbol-function 'faltoo-connector-history)
                 (lambda (_connector _workspace turns) (setq captured-turns turns) nil))
                ((symbol-function 'pop-to-buffer) #'ignore))
        (faltoo-chat-load-more arg))
      (should (= faltoo-chat-turns expected))
      (should (= captured-turns expected)))))

(ert-deftest faltoo-chat-faces-are-theme-aware ()
  "Scenario: Transcript headings use three distinct theme colors."
  ;; Then user, assistant, and background headings inherit distinct theme faces.
  (should (equal (face-attribute 'faltoo-chat-user-face :inherit nil)
                 '(font-lock-builtin-face region)))
  (should (equal (face-attribute 'faltoo-chat-assistant-face :inherit nil)
                 '(success region)))
  (should (eq (face-attribute 'faltoo-chat-background-face :inherit nil)
              'warning))
  (should (eq (face-attribute 'faltoo-chat-tool-face :inherit nil)
              'font-lock-comment-face)))

(ert-deftest faltoo-chat-heading-colors-override-markdown-heading-colors ()
  "Scenario: Transcript heading colors remain visible after Markdown fontification."
  (let (attributes)
    (cl-letf (((symbol-function 'face-foreground)
               (lambda (face &rest _)
                 (alist-get face '((font-lock-builtin-face . "user-color")
                                   (success . "assistant-color")
                                   (warning . "background-color")))))
              ((symbol-function 'set-face-attribute)
               (lambda (face _frame &rest args)
                 (push (cons face args) attributes))))
      (faltoo-chat-apply-theme-faces))
    (dolist (expected '((faltoo-chat-user-face . "user-color")
                        (faltoo-chat-assistant-face . "assistant-color")
                        (faltoo-chat-background-face . "background-color")))
      (should (equal (plist-get (alist-get (car expected) attributes) :foreground)
                     (cdr expected))))))

(ert-deftest faltoo-chat-assistant-heading-changes-text-not-line-color ()
  "Scenario: Assistant headings share the user background but use distinct text."
  (let (attributes background-faces)
    (cl-letf (((symbol-function 'face-foreground)
               (lambda (face &rest _)
                 (if (eq face 'success)
                     "assistant-text"
                   "other-text")))
              ((symbol-function 'face-background)
               (lambda (face &rest _)
                 (push face background-faces)
                 "user-background"))
              ((symbol-function 'set-face-attribute)
               (lambda (face _frame &rest args)
                 (push (cons face args) attributes))))
      (faltoo-chat-apply-theme-faces))
    (should (equal background-faces '(region)))
    (let ((assistant (alist-get 'faltoo-chat-assistant-face attributes)))
      (should (equal (plist-get assistant :foreground) "assistant-text"))
      (should (equal (plist-get assistant :background) "user-background")))))

(ert-deftest faltoo-chat-send-submits-typed-slash-text-as-prompt ()
  "Scenario: Typed slash text in the transcript is submitted as a normal prompt."
  (let (captured-text reset-called)
    ;; Given the transcript prompt contains text that looks like a command.
    (with-current-buffer (faltoo-chat-render nil)
      (insert "/reset")

      ;; When sending the prompt.
      (cl-letf (((symbol-function 'faltoo-claude-reset)
                 (lambda () (setq reset-called t)))
                ((symbol-function 'faltoo-request-message)
                 (lambda (text &rest _args) (setq captured-text text))))
        (faltoo-chat-send)))

    ;; Then submit remains honest: text is sent to the model, not intercepted.
    (should (equal captured-text "/reset"))
    (should-not reset-called)))

(ert-deftest faltoo-chat-send-submits-current-user-prompt ()
  "Scenario: Sending from transcript submits only the current prompt."
  (let (captured-text)
    ;; Given the transcript has history and a typed prompt.
    (with-current-buffer (faltoo-chat-render '(((role . "assistant") (text . "old answer"))))
      (insert "please continue")

      ;; When sending the prompt.
      (cl-letf (((symbol-function 'faltoo-request-message)
                 (lambda (text &rest _args)
                   (setq captured-text text))))
        (faltoo-chat-send)))

    ;; Then only the current prompt is submitted, not transcript history.
    (should (equal captured-text "please continue"))))

(ert-deftest faltoo-chat-stream-highlights-assistant-heading-only ()
  "Scenario: Streaming assistant output keeps heading styling off the answer body."
  (faltoo-test--kill-chat-buffer)
  ;; Given a streaming answer starts.
  (faltoo-chat-start-stream "Assistant · answering")

  ;; When answer text arrives.
  (faltoo-chat-append-stream "answer body with `code`")

  ;; Then the assistant face is on the heading, not the body.
  (with-current-buffer (faltoo-test--chat-buffer-name)
    (goto-char (point-min))
    (search-forward "Assistant")
    (backward-char 1)
    (should (cl-some (lambda (overlay)
                       (eq (overlay-get overlay 'face) 'faltoo-chat-assistant-face))
                     (overlays-at (point))))
    (search-forward "answer body")
    (backward-char 1)
    (should-not (cl-some (lambda (overlay)
                           (eq (overlay-get overlay 'face) 'faltoo-chat-assistant-face))
                         (overlays-at (point))))))

(ert-deftest faltoo-chat-reloaded-transcript-matches-live-response-grouping ()
  "Scenario: Reloaded responses group every event like the equivalent live stream."
  (let* ((workspace (file-name-as-directory (file-truename (make-temp-file "faltoo-chat-render" t))))
         live loaded)
    (unwind-protect
        (progn
          ;; Given one live response contains answer and tool events.
          (with-current-buffer (faltoo-chat-render nil workspace)
            (insert "Inspect this code.

"))
          (faltoo-chat-start-stream "Assistant · answering" workspace)
          (faltoo-request--route-event
           '((classes . "answer") (text . "I will inspect it.

")) workspace nil)
          (faltoo-request--route-event
           '((classes . "tool") (text . "Shell: inspect repository")) workspace nil)
          (faltoo-request--route-event
           '((classes . "tool") (text . "Web search: relevant API")) workspace nil)
          (faltoo-request--route-event
           '((classes . "answer") (text . "The tools confirm the current flow."))
           workspace nil)
          (faltoo-request--route-event
           '((classes . "tool") (text . "Read: a.py")) workspace nil)
          (faltoo-request--route-event
           '((classes . "answer") (text . "The implementation looks correct."))
           workspace nil)
          (faltoo-request--flush-answer workspace)
          (faltoo-chat-finish-stream workspace)
          (with-current-buffer (faltoo-chat-buffer workspace)
            (setq live (buffer-substring-no-properties (point-min) (point-max))))
          (kill-buffer (faltoo-chat-buffer workspace))

          ;; When the equivalent persisted events are loaded from history.
          (with-current-buffer
              (faltoo-chat-render
               `(((role . "user") (text . "Inspect this code."))
                 ((role . "assistant") (class . "answer") (text . "I will inspect it."))
                 ((role . "tool") (class . "tool") (text . "Shell: inspect repository"))
                 ((role . "tool") (class . "tool") (text . "Web search: relevant API"))
                 ((role . "assistant") (class . "answer")
                  (text . "The tools confirm the current flow."))
                 ((role . "tool") (class . "tool") (text . "Read: a.py"))
                 ((role . "assistant") (class . "answer")
                  (text . "The implementation looks correct.")))
               workspace)
            (setq loaded (buffer-substring-no-properties (point-min) (point-max))))

          ;; Then reloading reproduces the minimal live transcript exactly.
          (should (equal loaded live)))
      (faltoo-request--flush-answer workspace)
      (when (get-buffer (faltoo-chat-buffer-name-for workspace))
        (kill-buffer (faltoo-chat-buffer-name-for workspace)))
      (delete-directory workspace t))))

(ert-deftest faltoo-chat-finish-stream-appends-next-prompt-without-refreshing-history ()
  "Scenario: Completed streams stay in-place and add the next user turn."
  (faltoo-test--kill-chat-buffer)
  ;; Given a stream is active in the transcript.
  (faltoo-chat-start-stream "Assistant · answering")
  (faltoo-chat-append-stream "streamed answer")

  ;; When the stream finishes.
  (cl-letf (((symbol-function 'faltoo-connector-history)
             (lambda (&rest _args)
               (error "Transcript should not refresh after streaming"))))
    (faltoo-chat-finish-stream))

  ;; Then the assistant heading is finalized and a fresh user prompt is appended.
  (with-current-buffer (faltoo-test--chat-buffer-name)
    (should (string-match-p "# Assistant\n\nstreamed answer\n\n---\n# User\n\n$" (buffer-string)))
    (should-not (string-match-p "Assistant · answering" (buffer-string)))))

(ert-deftest faltoo-chat-finish-stream-preserves-reader-position ()
  "Scenario: Finishing a stream appends footer text without dragging the transcript view."
  (faltoo-test--kill-chat-buffer)
  ;; Given the reader is looking at the top of a visible transcript while a stream is active.
  (let ((buf (faltoo-chat-render '(((role . "user") (text . "old prompt"))
                                   ((role . "assistant")
                                    (text . "old answer\nline 2\nline 3\nline 4"))))))
    (with-current-buffer buf
      (faltoo-chat-start-stream "Assistant · answering")
      (faltoo-chat-append-stream "new answer"))
    (delete-other-windows)
    (switch-to-buffer buf)
    (goto-char (point-min))
    (set-window-start (selected-window) (point-min))

    ;; When the stream finishes.
    (faltoo-chat-finish-stream nil 1.2 nil)

    ;; Then the visible transcript position stays where the reader left it.
    (should (= (point) (point-min)))
    (should (= (window-point) (point-min)))
    (should (= (window-start) (point-min)))))

(ert-deftest faltoo-chat-finish-stream-shows-time-and-limit-in-footer ()
  "Scenario: A finished answer's footer shows its duration, and its rate limit when known."
  (pcase-dolist (`(,limit ,footer)
                  '((nil "> Assistant took: 20.0s\n")
                    ("Remaining limit: 5h = 98%"
                     "> Assistant took: 20.0s\n> Remaining limit: 5h = 98%\n")))
    (faltoo-test--kill-chat-buffer)
    (faltoo-chat-start-stream "Assistant · answering")
    (faltoo-chat-append-stream "streamed answer")
    (faltoo-chat-finish-stream nil 20.0 limit)
    ;; The heading stays clean; the footer sits before the next prompt.
    (with-current-buffer (faltoo-test--chat-buffer-name)
      (should (string-suffix-p (concat "# Assistant\n\nstreamed answer\n\n" footer "\n---\n# User\n\n")
                               (buffer-string))))))

;;; faltoo-chat-test.el ends here
