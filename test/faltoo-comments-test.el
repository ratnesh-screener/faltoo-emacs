;;; faltoo-comments-test.el --- Review comments specs -*- lexical-binding: t; -*-

(require 'faltoo-test-helper
         (expand-file-name "faltoo-test-helper.el" (file-name-directory load-file-name)))

(ert-deftest faltoo-comment-uses-full-lines-for-active-region ()
  "Scenario: Review comments expand a partial active region to complete source lines."
  (faltoo-test--with-temp-git-file
   '("one" "two" "three")
   (lambda (_file _root)
     ;; Given text inside lines 2-3 is selected, not whole lines.
     (goto-char (point-min))
     (forward-line 1)
     (forward-char 1)
     (set-mark (point))
     (forward-line 1)
     (forward-char 2)
     (activate-mark)

     ;; When comment range is built.
     (let ((range (faltoo-current-line-range)))

       ;; Then the comment snippet contains complete lines 2-3.
       (should (equal (nth 2 range) 2))
       (should (equal (nth 3 range) 3))
       (should (equal (nth 4 range) "two\nthree"))))))

(ert-deftest faltoo-request-review-formats-transcript-comments-as-response-comments ()
  "Scenario: Transcript comments read as direct response comments, not source reviews."
  (let ((prompt (faltoo-comments--prompt
                 (list (make-faltoo-comment :file "Faltoo transcript" :language "markdown" :start 2291 :end 2295
                                            :code "assistant text" :text "follow up")))))
    ;; Given a pending comment targets transcript text.

    ;; Then the prompt keeps only the response excerpt and comment.
    (should (string-match-p "Your response:\n\n```markdown\nassistant text\n```" prompt))
    (should-not (string-match-p "Comments in code review" prompt))
    (should-not (string-match-p "File name" prompt))
    (should-not (string-match-p "Faltoo transcript" prompt))
    (should-not (string-match-p "### Line" prompt))
    (should-not (string-match-p "Code:" prompt))))

(ert-deftest faltoo-generic-chat-comments-use-generic-workspace-queue ()
  "Scenario: Generic chat comments remain attached to the generic chat workspace."
  (let* ((parent (file-name-as-directory (file-truename (make-temp-file "faltoo-generic-comments" t))))
         (workspace (expand-file-name "quick-chat/" parent))
         (faltoo-generic-chat-directory workspace)
         (faltoo-generic-chat-workspace-cache nil)
         (faltoo-comments (make-hash-table :test #'equal))
         (faltoo-submitting-workspaces (make-hash-table :test #'equal))
         submitted-workspace)
    (unwind-protect
        (progn
          ;; Given the generic chat directory lives under an unrelated Git repo.
          (make-directory (expand-file-name ".git" parent))
          (faltoo-set-workspace-submitting (file-name-as-directory (file-truename parent)) t)
          (setq workspace (faltoo-generic-chat-workspace))
          (let ((chat (faltoo-chat-buffer workspace)))
            (with-current-buffer chat
              (let ((inhibit-read-only t))
                (erase-buffer)
                (insert "assistant response\n"))
              (goto-char (point-min))

              ;; When a transcript comment is saved and submitted.
              (faltoo-test--without-popup-display
               (lambda ()
                 (faltoo-comment)
                 (with-current-buffer "*Faltoo Comment*"
                   (goto-char (point-max))
                   (insert "follow up")
                   (faltoo-comment-save))))
              (cl-letf (((symbol-function 'faltoo-request-consume-queue)
                         (lambda (queued-workspace)
                           (setq submitted-workspace queued-workspace))))
                (faltoo-submit-review-comments)))

            ;; Then it enters the generic queue, not the busy parent repo.
            (should (equal submitted-workspace workspace))
            (should (= (faltoo-queue-count workspace) 1))
            (should-not (faltoo-comments--list workspace))
            (should-not (faltoo-comments--list parent))))
      (when (get-buffer "*Faltoo Chat*")
        (kill-buffer "*Faltoo Chat*"))
      (when (get-buffer "*Faltoo Comment*")
        (kill-buffer "*Faltoo Comment*"))
      (when-let* ((buffer (get-buffer (faltoo-queue-buffer-name-for workspace))))
        (with-current-buffer buffer (erase-buffer))
        (kill-buffer buffer))
      (delete-directory parent t))))

(ert-deftest faltoo-submit-review-comments-uses-current-workspace-queue ()
  "Scenario: Submitting comments sends only the current repo's pending comments."
  (let* ((root-a (file-name-as-directory (file-truename (make-temp-file "faltoo-comments-a" t))))
         (root-b (file-name-as-directory (file-truename (make-temp-file "faltoo-comments-b" t))))
         (faltoo-comments (make-hash-table :test #'equal))
         submitted)
    (unwind-protect
        (progn
          ;; Given two workspaces have independent pending comments.
          (make-directory (expand-file-name ".git" root-a))
          (make-directory (expand-file-name ".git" root-b))
          (faltoo-comments--set
           (list (make-faltoo-comment :file "a.py" :path "a.py" :start 1 :end 1 :code "a" :text "from a"))
           root-a)
          (faltoo-comments--set
           (list (make-faltoo-comment :file "b.py" :path "b.py" :start 1 :end 1 :code "b" :text "from b"))
           root-b)

          ;; When comments are submitted from workspace B.
          (let ((default-directory root-b))
            (cl-letf (((symbol-function 'faltoo-request-message)
                       (lambda (text &rest _args) (setq submitted text))))
              (faltoo-submit-review-comments)))

          ;; Then only workspace B comments are sent and workspace A remains pending.
          (should (string-match-p "## File name `b.py`" submitted))
          (should-not (string-match-p "a.py" submitted))
          (should (= (faltoo-comments-count root-a) 1))
          (should-not (faltoo-comments--list root-b)))
      (delete-directory root-a t)
      (delete-directory root-b t))))

(ert-deftest faltoo-submit-review-comments-preserves-insertion-order ()
  "Scenario: Submitted review comments keep the order they were added."
  (let* ((first (make-faltoo-comment :file "sample.py" :path "sample.py" :start 3 :end 3 :code "three" :text "first"))
         (second (make-faltoo-comment :file "sample.py" :path "sample.py" :start 7 :end 7 :code "seven" :text "second"))
         (third (make-faltoo-comment :file "sample.py" :path "sample.py" :start 1 :end 1 :code "one" :text "third"))
         (faltoo-comments (make-hash-table :test #'equal))
         submitted)
    ;; Given pending comments are stored newest-first internally after line 3, 7, then 1 were added.
    (faltoo-comments--set (list third second first))

    ;; When comments are submitted.
    (cl-letf (((symbol-function 'faltoo-request-message)
               (lambda (text &rest _args) (setq submitted text))))
      (faltoo-submit-review-comments))

    ;; Then the prompt uses insertion order, not newest-first storage order.
    (should (string-match-p "Line `3-3`.*Line `7-7`.*Line `1-1`"
                            (replace-regexp-in-string "\n" " " submitted)))))

(ert-deftest faltoo-request-review-records-review-prompt-in-transcript ()
  "Scenario: Review submissions write the user review prompt to the transcript."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     (faltoo-test--kill-chat-buffer)
     ;; Given the bridge will immediately stream the review answer.
     (cl-letf (((symbol-function 'faltoo-connector-send)
                (faltoo-test--stream-stub (lambda (_args _payload on-event on-done)
                  (funcall on-event '((classes . "answer") (text . "review answer")))
                  (funcall on-done t))))
               ((symbol-function 'ding) (lambda (&rest _args) nil)))

       ;; When review comments are submitted.
       (faltoo-comments--set
        (list (make-faltoo-comment :file "sample.py" :path "sample.py" :language "python" :start 20 :end 21
                                   :code "changed code" :text "please fix this")))
       (faltoo-submit-review-comments))

     ;; Then the transcript shows the same user prompt sent to Claude.
     (with-current-buffer (faltoo-test--chat-buffer-name)
       (should (string-match-p "# User\n\n# Comments in code review" (buffer-string)))
       (should (string-match-p "## File name `sample.py`" (buffer-string)))
       (should (string-match-p "### Line `20-21`" (buffer-string)))
       (should (string-match-p "```python\nchanged code\n```" (buffer-string)))
       (should (string-match-p "Comment:\nplease fix this" (buffer-string)))
       (should (string-match-p "---\n# Assistant" (buffer-string)))))))

(ert-deftest faltoo-comment-save-deactivates-source-selection ()
  "Scenario: Saving a review comment clears the selected source region."
  (faltoo-test--with-temp-git-file
   '("one" "two")
   (lambda (_file _root)
     ;; Given a comment popup was opened from an active source selection.
     (setq faltoo-comments (make-hash-table :test #'equal))
     (let ((source (current-buffer))
           (source-window (selected-window)))
       (goto-char (point-min))
       (set-mark (point))
       (forward-line 1)
       (activate-mark)
       (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
         (faltoo-comment))

       ;; When the comment is saved.
       (with-current-buffer "*Faltoo Comment*"
         (setq faltoo-popup-return-window source-window)
         (insert "please review this")
         (cl-letf (((symbol-function 'select-frame-set-input-focus) (lambda (&rest _args) nil)))
           (faltoo-comment-save)))

       ;; Then returning to the source buffer will not leave the region selected.
       (with-current-buffer source
         (should-not mark-active))))))

(ert-deftest faltoo-comment-save-marks-line-as-pending-review-comment ()
  "Scenario: Saving a line comment marks the source line."
  (faltoo-test--with-temp-git-file
   '("one" "two" "three")
   (lambda (_file _root)
     ;; Given point is on line 2 and the comment popup is open.
     (setq faltoo-comments (make-hash-table :test #'equal))
     (goto-char (point-min))
     (forward-line 1)

     ;; When the user writes and saves a review comment.
     (faltoo-test--without-popup-display
      (lambda ()
        (faltoo-comment)
        (with-current-buffer "*Faltoo Comment*"
          (goto-char (point-max))
          (insert "please review this")
          (faltoo-comment-save))))

     ;; Then there is one pending comment with a source overlay.
     (should (= (faltoo-comments-count) 1))
     (let ((comment (car (faltoo-comments--list))))
       (should (equal (faltoo-comment-start comment) 2))
       (should (overlayp (faltoo-comment-overlay comment)))
       (should-not (overlay-get (faltoo-comment-overlay comment) 'before-string))))))

(ert-deftest faltoo-comment-cleared-while-editing-removes-source-highlight ()
  "Scenario: Clearing an existing comment removes its pending line highlight."
  (faltoo-test--with-temp-git-file
   '("one" "two" "three")
   (lambda (_file _root)
     ;; Given line 2 has a saved pending comment and source highlight.
     (setq faltoo-comments (make-hash-table :test #'equal))
     (goto-char (point-min))
     (forward-line 1)
     (faltoo-test--without-popup-display
      (lambda ()
        (faltoo-comment)
        (with-current-buffer "*Faltoo Comment*"
          (goto-char (point-max))
          (insert "remove this comment")
          (faltoo-comment-save))))
     (let* ((comment (car (faltoo-comments--list)))
            (overlay (faltoo-comment-overlay comment)))
       (should (overlay-buffer overlay))

       ;; When editing the comment, clearing its text, and saving.
       (faltoo-test--without-popup-display
        (lambda ()
          (faltoo-comment)
          (with-current-buffer "*Faltoo Comment*"
            (delete-region faltoo-comment-text-marker (point-max))
            (faltoo-comment-save))))

       ;; Then both the pending comment and its visible highlight are gone.
       (should-not (faltoo-comments--list))
       (should-not (overlay-buffer overlay))))))

(ert-deftest faltoo-file-comment-does-not-create-line-overlay ()
  "Scenario: File-level comments are pending but do not mark a line."
  (faltoo-test--with-temp-git-file
   '("one" "two")
   (lambda (_file _root)
     ;; Given no pending comments.
     (setq faltoo-comments (make-hash-table :test #'equal))

     ;; When saving a file-level review comment.
     (faltoo-test--without-popup-display
      (lambda ()
        (faltoo-file-comment)
        (with-current-buffer "*Faltoo Comment*"
          (goto-char (point-max))
          (insert "file-level concern")
          (faltoo-comment-save))))

     ;; Then the comment exists but has no line overlay.
     (should (= (faltoo-comments-count) 1))
     (should (= (faltoo-comment-start (car (faltoo-comments--list))) 0))
     (should-not (faltoo-comment-overlay (car (faltoo-comments--list)))))))

(ert-deftest faltoo-comments-summary-renders-pending-comments ()
  "Scenario: Pending comments can be reviewed before submission."
  (let ((faltoo-comments (make-hash-table :test #'equal)))
    ;; Given there is a pending range comment.
    (faltoo-comments--set
     (list (make-faltoo-comment :file "sample.py"
                                :path "/repo/sample.py"
                                :start 2
                                :end 3
                                :text "tighten this up")))

    ;; When rendering the comments summary.
    (let ((buf (faltoo-comments-summary-render)))

      ;; Then the summary shows target, range, text, and actions.
      (with-current-buffer buf
        (should (string-match-p "sample.py:lines 2-3" (buffer-string)))
        (should (string-match-p "tighten this up" (buffer-string)))
        (should (string-match-p "RET jump" (buffer-string)))))))

(ert-deftest faltoo-comments-summary-jumps-to-comment-source ()
  "Scenario: Comments summary jumps back to the source line."
  (faltoo-test--with-temp-git-file
   '("one" "two" "three")
   (lambda (file _root)
     ;; Given the summary is showing a pending comment on line 2.
     (let ((faltoo-comments (make-hash-table :test #'equal)))
       (faltoo-comments--set
        (list (make-faltoo-comment :file "sample.py"
                                   :path (file-truename file)
                                   :start 2
                                   :end 2
                                   :text "check this")))
       (with-current-buffer (faltoo-comments-summary-render)
         (search-forward "sample.py")

         ;; When jumping from the summary.
         (faltoo-comments-summary-jump))

       ;; Then the source file is selected at the comment line.
       (should (equal (file-truename buffer-file-name) (file-truename file)))
       (should (= (line-number-at-pos) 2))))))

(ert-deftest faltoo-delete-current-comment-removes-pending-comment-and-overlay ()
  "Scenario: Deleting the current pending comment clears its source marker."
  (faltoo-test--with-temp-git-file
   '("one" "two" "three")
   (lambda (file _root)
     ;; Given line 2 has a pending comment marker.
     (let ((comment (make-faltoo-comment :file "sample.py"
                                         :path (file-truename file)
                                         :start 2
                                         :end 2
                                         :text "remove me")))
       (faltoo-comments--set (list comment))
       (faltoo-comments-refresh)
       (goto-char (point-min))
       (forward-line 1)
       (let ((overlay (faltoo-comment-overlay comment)))
         (should (overlayp overlay))

         ;; When deleting the current pending comment.
         (faltoo-delete-current-comment)

         ;; Then the comment and overlay are gone.
         (should-not (faltoo-comments--list))
         (should-not (overlay-buffer overlay)))))))

(ert-deftest faltoo-chat-comment-uses-selected-transcript-lines ()
  "Scenario: Transcript selections can be queued as review comments."
  (let ((workspace (file-name-as-directory (file-truename (make-temp-file "faltoo-chat-comment" t))))
        (faltoo-comments (make-hash-table :test #'equal)))
    (unwind-protect
        (let ((buf (faltoo-chat-render '(((role . "assistant")
                                          (text . "alpha\nbeta\ncharlie")))
                                        workspace)))
          ;; Given part of two transcript lines is selected.
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "eta")
            (set-mark (point))
            (search-forward "char")
            (activate-mark)

            ;; When adding a Faltoo comment from the transcript.
            (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
              (faltoo-comment)))

          ;; Then the popup targets full transcript lines and can save a pending comment.
          (with-current-buffer "*Faltoo Comment*"
            (should (string-match-p "# Faltoo Transcript Comment" (buffer-string)))
            (should (string-match-p "```markdown\nbeta\ncharlie\n```" (buffer-string)))
            (insert "explain this answer")
            (faltoo-comment-save))

          (let ((comment (car (faltoo-comments--list workspace))))
            (should (equal (faltoo-comment-file comment) "Faltoo transcript"))
            (should (equal (faltoo-comment-code comment) "beta\ncharlie"))
            (should (equal (faltoo-comment-text comment) "explain this answer"))
            (should (eq (overlay-buffer (faltoo-comment-overlay comment)) buf))))
      (when (get-buffer (faltoo-chat-buffer-name-for workspace))
        (kill-buffer (faltoo-chat-buffer-name-for workspace)))
      (delete-directory workspace t))))

(ert-deftest faltoo-submit-review-comments-clears-transcript-comment-overlays ()
  "Scenario: Submitted transcript comments remove their transcript highlights."
  (let ((workspace (file-name-as-directory (file-truename (make-temp-file "faltoo-chat-submit-comment" t))))
        (faltoo-comments (make-hash-table :test #'equal)))
    (unwind-protect
        (let* ((buf (faltoo-chat-render '(((role . "assistant") (text . "answer line"))) workspace))
               (comment (make-faltoo-comment :file "Faltoo transcript"
                                             :path (buffer-name buf)
                                             :start 3
                                             :end 3
                                             :code "answer line"
                                             :text "follow up here"
                                             :source-buffer buf)))
          ;; Given a pending transcript comment has marked its source line.
          (faltoo-comments--set (list comment))
          (faltoo-comments-refresh)
          (let ((overlay (faltoo-comment-overlay comment)))
            (should (overlayp overlay))

            ;; When the bridge accepts the submitted comment batch.
            (cl-letf (((symbol-function 'faltoo-request-message)
                       (lambda (&rest _args) nil)))
              (faltoo-submit-review-comments))

            ;; Then the submitted marker disappears from the transcript.
            (should-not (faltoo-comments--list workspace))
            (should-not (overlay-buffer overlay))))
      (when (get-buffer (faltoo-chat-buffer-name-for workspace))
        (kill-buffer (faltoo-chat-buffer-name-for workspace)))
      (delete-directory workspace t))))

(ert-deftest faltoo-comment-popup-separates-sections-with-horizontal-rules ()
  "Scenario: Comment popup sections are visually separated."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     ;; Given the comment popup is opened.
     (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
       (faltoo-comment))

     ;; Then major sections have Markdown horizontal rules between them.
     (with-current-buffer "*Faltoo Comment*"
       (should (string-match-p "---\n## Code\n\n" (buffer-string)))
       (should (string-match-p "---\n## Comment\n\n" (buffer-string)))))))

(ert-deftest faltoo-comment-uses-source-language-in-code-fence ()
  "Scenario: A comment's code fence names the source language, in its popup and its prompt."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     (setq faltoo-comments (make-hash-table :test #'equal))
     ;; When commenting in a Python source buffer.
     (faltoo-test--without-popup-display
      (lambda ()
        (faltoo-comment)
        (with-current-buffer "*Faltoo Comment*"
          (should (string-match-p "```python\none\n```" (buffer-string)))
          (goto-char (point-max))
          (insert "note")
          (faltoo-comment-save))))
     ;; Then the submitted prompt keeps the language.
     (should (string-match-p "```python\none\n```" (faltoo-comments--prompt (faltoo-comments--list)))))))

(ert-deftest faltoo-comment-empty-comment-does-not-capture-help-text ()
  "Scenario: Comment help text is not saved as a review comment."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     ;; Given a comment popup is opened but no comment is typed.
     (setq faltoo-comments (make-hash-table :test #'equal))

     ;; When saving the empty popup.
     (faltoo-test--without-popup-display
      (lambda ()
        (faltoo-comment)
        (with-current-buffer "*Faltoo Comment*"
          (faltoo-comment-save))))

     ;; Then no pending review comment is created.
     (should-not (faltoo-comments--list)))))

(ert-deftest faltoo-comment-popup-places-cursor-in-editable-comment-area ()
  "Scenario: Comment popup starts with point in the editable area."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     ;; Given the comment popup is opened.
     (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (&rest _args) nil)))
       (faltoo-comment))

     ;; Then point is exactly where the comment should be typed.
     (with-current-buffer "*Faltoo Comment*"
       (should (= (point) faltoo-comment-text-marker))))))

(ert-deftest faltoo-submit-review-comments-clears-submitted-overlays ()
  "Scenario: Submitted review comments remove their source highlights."
  (faltoo-test--with-temp-git-file
   '("one" "two" "three")
   (lambda (file _root)
     ;; Given a pending review comment has marked its source line.
     (let ((comment (make-faltoo-comment :file "sample.py"
                                         :path (file-truename file)
                                         :start 2
                                         :end 2
                                         :code "two"
                                         :text "review note")))
       (faltoo-comments--set (list comment))
       (faltoo-comments-refresh)
       (let ((overlay (faltoo-comment-overlay comment)))
         (should (overlayp overlay))

         ;; When the bridge accepts the submitted comment batch.
         (cl-letf (((symbol-function 'faltoo-request-message)
                    (lambda (&rest _args) nil)))
           (faltoo-submit-review-comments))

         ;; Then the submitted marker disappears from the source buffer.
         (should-not (faltoo-comments--list))
         (should-not (overlay-buffer overlay)))))))

(ert-deftest faltoo-queued-review-clears-comments-and-overlays ()
  "Scenario: Queued review text replaces pending source comment state."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-review-queue" t))))
         (default-directory root)
         (faltoo-comments (make-hash-table :test #'equal))
         (faltoo-submitting-workspaces (make-hash-table :test #'equal))
         (faltoo-queue-paused-workspaces (make-hash-table :test #'equal))
         (overlay (make-overlay (point-min) (point-min)))
         (comment (make-faltoo-comment :file "sample.py" :path "sample.py"
                                       :start 1 :end 1 :code "value = 1"
                                       :text "rename this" :overlay overlay)))
    (unwind-protect
        (progn
          (faltoo-comments--set (list comment) root)
          (faltoo-set-workspace-submitting root t)
          (faltoo-submit-review-comments)
          (should-not (faltoo-comments--list root))
          (should-not (overlay-buffer overlay))
          (with-current-buffer (faltoo-queue-buffer root)
            (should (string-match-p "rename this" (buffer-string)))))
      (faltoo-set-workspace-submitting root nil)
      (when-let* ((buffer (get-buffer (faltoo-queue-buffer-name-for root))))
        (with-current-buffer buffer (erase-buffer))
        (kill-buffer buffer))
      (delete-directory root t))))

(ert-deftest faltoo-next-and-previous-comment-step-through-the-buffer-and-wrap ()
  "Scenario: Comment navigation visits each comment in line order, wrapping at the ends."
  (faltoo-test--with-temp-git-file
   (mapcar (lambda (n) (format "line %d" n)) (number-sequence 1 30))
   (lambda (file _root)
     (let ((faltoo-comments (make-hash-table :test #'equal)))
       ;; Given comments on lines 5 and 20.
       (faltoo-comments--set
        (mapcar (lambda (line) (make-faltoo-comment :path (file-truename file) :start line :end line :text "x"))
                '(20 5)))
       (pcase-dolist (`(,command ,from ,to) '((faltoo-next-comment 1 5) (faltoo-next-comment 5 20)
                                              (faltoo-next-comment 10 20) (faltoo-next-comment 20 5)
                                              (faltoo-prev-comment 30 20) (faltoo-prev-comment 20 5)
                                              (faltoo-prev-comment 10 5) (faltoo-prev-comment 5 20)))
         (goto-char (point-min))
         (forward-line (1- from))
         (funcall command)
         (ert-info ((format "%s from line %d" command from))
           (should (= (line-number-at-pos) to))))))))

;;; faltoo-comments-test.el ends here
