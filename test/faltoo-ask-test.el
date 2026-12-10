;;; faltoo-ask-test.el --- Ask and last-response popups specs -*- lexical-binding: t; -*-

(require 'faltoo-test-helper
         (expand-file-name "faltoo-test-helper.el" (file-name-directory load-file-name)))

(ert-deftest faltoo-ask-uses-current-line-when-region-is-not-active ()
  "Scenario: Ask uses the current line when no region is active."
  (faltoo-test--with-temp-git-file
   '("one" "two" "three")
   (lambda (_file _root)
     ;; Given point is on line 2 with no active region.
     (goto-char (point-min))
     (forward-line 1)

     ;; When Ask builds context.
     (let ((context (faltoo-ask--context)))

       ;; Then only the current line is included.
       (should (equal (plist-get context :start) 2))
       (should (equal (plist-get context :end) 2))
       (should (equal (plist-get context :code) "two"))))))

(ert-deftest faltoo-ask-uses-full-lines-for-active-region ()
  "Scenario: Ask expands a partial active region to complete source lines."
  (faltoo-test--with-temp-git-file
   '("one" "two" "three")
   (lambda (_file _root)
     ;; Given text inside lines 1-3 is selected, not whole lines.
     (goto-char (point-min))
     (forward-char 1)
     (set-mark (point))
     (forward-line 2)
     (forward-char 2)
     (activate-mark)

     ;; When Ask builds context.
     (let ((context (faltoo-ask--context)))

       ;; Then the snippet contains complete lines 1-3.
       (should (equal (plist-get context :start) 1))
       (should (equal (plist-get context :end) 3))
       (should (equal (plist-get context :code) "one\ntwo\nthree"))))))

(ert-deftest faltoo-ask-popup-separates-sections-with-horizontal-rules ()
  "Scenario: Ask popup sections are visually separated."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     ;; Given the Ask popup is opened.
     (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
       (faltoo-ask))

     ;; Then major sections have Markdown horizontal rules between them.
     (with-current-buffer "*Faltoo Popup*"
       (should (string-match-p "---\n## Code\n\n" (buffer-string)))
       (should (string-match-p "---\n## Question\n\n" (buffer-string)))))))

(ert-deftest faltoo-ask-recomputes-current-line-each-time ()
  "Scenario: Ask always starts from the current source context."
  (faltoo-test--with-temp-git-file
   '("one" "two")
   (lambda (_file _root)
     ;; Given Ask is opened on the first line.
     (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
       (goto-char (point-min))
       (faltoo-ask)
       (with-current-buffer "*Faltoo Popup*"
         (should (string-match-p "```python\none\n```" (buffer-string))))

       ;; When Ask is opened again on another line.
       (goto-char (point-min))
       (forward-line 1)
       (faltoo-ask)

       ;; Then the popup is rebuilt from the new source context.
       (with-current-buffer "*Faltoo Popup*"
         (should (string-match-p "```python\ntwo\n```" (buffer-string)))
         (should-not (string-match-p "```python\none\n```" (buffer-string))))))))

(ert-deftest faltoo-ask-empty-question-does-not-capture-help-text ()
  "Scenario: Ask help text is not submitted as the question."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     ;; Given an Ask popup is opened but no question is typed.
     (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
       (faltoo-ask))

     ;; When reading the editable question payload.
     (with-current-buffer "*Faltoo Popup*"

       ;; Then it is empty; footer/help text is outside the payload.
       (should (string-empty-p (faltoo-ask--question-text)))))))

(ert-deftest faltoo-ask-send-deactivates-source-selection ()
  "Scenario: Submitting Ask clears the selected source region."
  (faltoo-test--with-temp-git-file
   '("one" "two")
   (lambda (_file _root)
     ;; Given Ask was opened from an active source selection.
     (let ((source (current-buffer))
           (source-window (selected-window)))
       (goto-char (point-min))
       (set-mark (point))
       (forward-line 1)
       (activate-mark)
       (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
         (faltoo-ask))

       ;; When the popup question is submitted.
       (with-current-buffer "*Faltoo Popup*"
         (setq faltoo-popup-return-window source-window)
         (insert "explain this")
         (cl-letf (((symbol-function 'faltoo-request-message)
                    (lambda (_message _popup _on-done &optional _skip _workspace) nil)))
           (faltoo-ask-send)))

       ;; Then returning to the source buffer will not leave the region selected.
       (with-current-buffer source
         (should-not mark-active))))))

(ert-deftest faltoo-ask-adds-editable-follow-up-after-response ()
  "Scenario: Ask popup becomes reusable after an assistant response finishes."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     ;; Given an Ask popup has a typed question.
     (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
       (faltoo-ask))
     (with-current-buffer "*Faltoo Popup*"
       (insert "first question")

       ;; When the request completes successfully.
       (cl-letf (((symbol-function 'faltoo-request-message)
                  (lambda (_message _popup on-done &optional _skip _workspace)
                    (funcall on-done t))))
         (faltoo-ask-send))

       ;; Then a fresh follow-up prompt is ready for input.
       (should-not faltoo-ask-sent)
       (should (string-match-p "## Follow-up" (buffer-string)))
       (should (= (point) faltoo-ask-question-marker))))))

(ert-deftest faltoo-ask-follow-up-keeps-original-code-context ()
  "Scenario: Ask follow-ups reuse the original source context."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     (let (captured-message)
       ;; Given a completed Ask popup has a follow-up prompt.
       (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
         (faltoo-ask))
       (with-current-buffer "*Faltoo Popup*"
         (insert "first question")
         (cl-letf (((symbol-function 'faltoo-request-message)
                    (lambda (_message _popup on-done &optional _skip _workspace)
                      (funcall on-done t))))
           (faltoo-ask-send))
         (insert "second question")

         ;; When sending the follow-up.
         (cl-letf (((symbol-function 'faltoo-request-message)
                    (lambda (message _popup _on-done &optional _skip _workspace)
                      (setq captured-message message))))
           (faltoo-ask-send)))

       ;; Then the second request still includes the same code context.
       (should (string-match-p "lines 1-1" captured-message))
       (should (string-match-p "```python\none\n```" captured-message))
       (should (string-match-p "second question" captured-message))))))

(ert-deftest faltoo-ask-stream-routes-answer-to-popup-and-transcript ()
  "Scenario: Ask responses stream near code and into transcript history."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file root)
     ;; Given a mocked bridge stream that emits status, answer, and done events.
     (setq faltoo-review-files nil)
     (faltoo-test--kill-chat-buffer)
     (let ((popup (get-buffer-create "*Faltoo Test Popup*")))
       (with-current-buffer popup (erase-buffer))

       ;; When a message is sent.
       (cl-letf (((symbol-function 'faltoo-connector-send)
                  (faltoo-test--stream-stub (lambda (_args _payload on-event on-done)
                    (funcall on-event '((classes . "status") (text . "Submitted message")))
                    (funcall on-event '((classes . "answer") (text . "hello from assistant")))
                    (funcall on-event '((classes . "done") (text . "Assistant response saved.")))
                    (funcall on-done t))))
                 ((symbol-function 'faltoo-connector-history)
                  (lambda (&rest _args) '(((role . "assistant") (text . "hello from assistant")))))
                 ((symbol-function 'ding) (lambda (&rest _args) nil)))
         (faltoo-request-message "question" popup))

       ;; Then latest response, popup, and transcript all receive the answer.
       (should (equal (gethash (file-truename root) faltoo-last-assistant-messages) "hello from assistant"))
       (with-current-buffer popup
         (should (string-match-p "> Submitted message\n\nhello from assistant" (buffer-string)))
)
       (with-current-buffer (faltoo-test--chat-buffer-name)
         (should (string-match-p "hello from assistant" (buffer-string))))
       (kill-buffer popup)))))

(ert-deftest faltoo-ask-stream-shows-rate-limit-before-follow-up ()
  "Scenario: Ask popups show the latest rate limit before the next follow-up prompt."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     (faltoo-test--kill-chat-buffer)
     (let ((popup (faltoo-popup-buffer "*Faltoo Test Popup*" #'faltoo-ask-mode)))
       (with-current-buffer popup (erase-buffer))

       ;; Given an Ask response receives a rate-limit event.
       (cl-letf (((symbol-function 'faltoo-connector-send)
                  (faltoo-test--stream-stub (lambda (_args _payload on-event on-done)
                    (funcall on-event '((classes . "rate-limit") (text . "Remaining limit: 5h = 98%")))
                    (funcall on-event '((classes . "answer") (text . "popup answer")))
                    (funcall on-done t))))
                 ((symbol-function 'ding) (lambda (&rest _args) nil)))

         ;; When the popup request completes and installs its follow-up section.
         (faltoo-request-message
          "question" popup
          (lambda (_ok)
            (with-current-buffer popup
              (faltoo-ask--insert-follow-up)))))

       ;; Then the usage footer is visible before the editable follow-up area.
       (with-current-buffer popup
         (goto-char (point-min))
         (let ((answer (search-forward "popup answer"))
               (limit (search-forward "> Remaining limit: 5h = 98%"))
               (follow-up (search-forward "## Follow-up")))
           (should (< answer limit))
           (should (< limit follow-up))))
       (kill-buffer popup)))))

(ert-deftest faltoo-ask-follow-up-insertion-preserves-reader-position ()
  "Scenario: Adding a popup follow-up after completion does not scroll the reader."
  (let ((buf (faltoo-popup-buffer "*Faltoo Followup Scroll Test*" #'faltoo-ask-mode)))
    (unwind-protect
        (progn
          ;; Given the reader is looking at the top of an answered popup.
          (with-current-buffer buf
            (insert "# Ask Faltoo\n\nanswer\nline 2\nline 3\nline 4")
            (goto-char (point-min)))
          (let ((window (display-buffer buf)))
            (select-window window)
            (set-window-point window (point-min))
            (set-window-start window (point-min))

            ;; When the follow-up section is added after completion.
            (with-current-buffer buf
              (faltoo-ask--insert-follow-up))

            ;; Then the visible popup position stays where the reader left it.
            (should (= (point) (point-min)))
            (should (= (window-point window) (point-min)))
            (should (= (window-start window) (point-min)))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest faltoo-last-response-popup-renders-markdown-content ()
  "Scenario: Last response popup uses Markdown headings and an editable follow-up."
  (let ((workspace (faltoo-workspace)))
    (faltoo-test--kill-last-response-buffer workspace)
    ;; Given a latest assistant response exists for the current workspace.
    (puthash workspace "answer body" faltoo-last-assistant-messages)

    ;; When opening it without displaying the real posframe.
    (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
      (faltoo-show-last-response))

    ;; Then the popup uses Markdown mode and starts in the follow-up prompt.
    (with-current-buffer (faltoo-last-response-buffer-name workspace)
      (should (derived-mode-p 'markdown-mode))
      (should (derived-mode-p 'faltoo-ask-mode))
      (should (string-match-p "# Last Assistant Response" (buffer-string)))
      (should (string-match-p "---\n## Assistant\n\nanswer body" (buffer-string)))
      (should (string-match-p "---\n## Follow-up\n\n" (buffer-string)))
      (should (= (point) faltoo-ask-question-marker)))))

(ert-deftest faltoo-last-response-popup-preserves-follow-up-draft-after-close ()
  "Scenario: Last response follow-up drafts survive closing and reopening the posframe."
  (let ((workspace (faltoo-workspace)))
    (faltoo-test--kill-last-response-buffer workspace)
    ;; Given the last response popup has an unsent follow-up draft.
    (puthash workspace "answer body" faltoo-last-assistant-messages)
    (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
      (faltoo-show-last-response))
    (with-current-buffer (faltoo-last-response-buffer-name workspace)
      (insert "long follow-up draft"))

    ;; When opening the last response popup again.
    (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
      (faltoo-show-last-response))

    ;; Then the existing follow-up text is still present.
    (with-current-buffer (faltoo-last-response-buffer-name workspace)
      (should (string-match-p "answer body" (buffer-string)))
      (should (string-match-p "long follow-up draft" (buffer-string)))
      (should (= (point) faltoo-ask-question-marker)))))

(ert-deftest faltoo-last-response-popup-keeps-draft-when-response-updates ()
  "Scenario: Last response popup keeps typed follow-up text when rendering a newer answer."
  (let ((workspace (faltoo-workspace)))
    (faltoo-test--kill-last-response-buffer workspace)
    ;; Given the last response popup has an unsent follow-up draft.
    (puthash workspace "older answer" faltoo-last-assistant-messages)
    (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
      (faltoo-show-last-response))
    (with-current-buffer (faltoo-last-response-buffer-name workspace)
      (insert "long follow-up draft"))

    ;; When a newer answer becomes the latest response and the popup is reopened.
    (puthash workspace "newer answer" faltoo-last-assistant-messages)
    (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
      (faltoo-show-last-response))

    ;; Then the displayed answer updates without dropping the typed follow-up.
    (with-current-buffer (faltoo-last-response-buffer-name workspace)
      (should (string-match-p "newer answer" (buffer-string)))
      (should (string-match-p "long follow-up draft" (buffer-string))))))

(ert-deftest faltoo-last-response-popup-sends-plain-follow-up-question ()
  "Scenario: Last response follow-up sends only the typed question."
  (let ((workspace (faltoo-workspace)) captured-message)
    (faltoo-test--kill-last-response-buffer workspace)
    ;; Given the last response popup is open with a typed follow-up.
    (puthash workspace "answer body" faltoo-last-assistant-messages)
    (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
      (faltoo-show-last-response))
    (with-current-buffer (faltoo-last-response-buffer-name workspace)
      (insert "please explain")

      ;; When sending from that popup.
      (cl-letf (((symbol-function 'faltoo-request-message)
                 (lambda (message _popup _on-done &optional _skip _workspace)
                   (setq captured-message message))))
        (faltoo-ask-send)))

    ;; Then no stale code context is added.
    (should (equal captured-message "please explain"))))

(ert-deftest faltoo-chat-ask-sends-selected-lines-to-its-workspace ()
  "Scenario: Ask reuses transcript lines in repo and generic chats."
  (dolist (selection '(nil t))
    (dolist (workspace '("/tmp/repo/" "/tmp/repo/general/"))
      (with-temp-buffer
        ;; Given a transcript whose workspace must not be rediscovered.
        (faltoo-chat-mode)
        (setq-local faltoo-buffer-workspace workspace)
        (insert "alpha\nbeta\ncharlie")
        (goto-char 9)
        (when selection
          (set-mark (point))
          (goto-char 14)
          (activate-mark))
        (cl-letf (((symbol-function 'faltoo-popup-show) #'ignore)
                  ((symbol-function 'faltoo-git-root) (lambda () "/tmp/repo/"))
                  ((symbol-function 'faltoo-request-message)
                   (lambda (text _popup _done _skip target)
                     (should (equal target workspace))
                     (should (equal text
                                    (concat "Your response:\n\n```markdown\n"
                                            (if selection "beta\ncharlie" "beta")
                                            "\n```\n\nExplain this"))))))
          ;; When Ask is opened and sent, its full-line context is preserved.
          (faltoo-ask)
          (with-current-buffer "*Faltoo Popup*"
            (should (string-match-p "Your response" (buffer-string)))
            (should-not (string-match-p "Range:" (buffer-string)))
            (insert "Explain this")
            (faltoo-ask-send)))))))

;;; faltoo-ask-test.el ends here
