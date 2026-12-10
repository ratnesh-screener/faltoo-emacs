;;; faltoo-request-test.el --- Request, stream, and queue specs -*- lexical-binding: t; -*-

(require 'faltoo-test-helper
         (expand-file-name "faltoo-test-helper.el" (file-name-directory load-file-name)))

(ert-deftest faltoo-request-message-targets-current-buffer-workspace ()
  "Scenario: Sending from a source buffer targets that file's Git repo session."
  (faltoo-test--with-two-temp-git-files
   (lambda (_file-a _root-a file-b root-b)
     ;; Given point is in a source buffer from the second repository.
     (let ((buf-b (find-file-noselect file-b)) captured-payload)

       ;; When sending a message from that buffer.
       (with-current-buffer buf-b
         (cl-letf (((symbol-function 'faltoo-connector-send)
                    (faltoo-test--stream-stub (lambda (_args payload _on-event on-done)
                      (setq captured-payload payload)
                      (funcall on-done t)))))
           (faltoo-request-message "hello from repo b")))

       ;; Then the second repo is the request's workspace.
       (should (equal (alist-get 'workspace captured-payload)
                      (file-truename root-b)))))))

(ert-deftest faltoo-request-completion-records-elapsed-time-in-transcript-footer ()
  "Scenario: Request completion records assistant duration in the transcript footer."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     (faltoo-test--kill-chat-buffer)
     (let ((times '(10.0 30.0)))
       ;; Given request timing is deterministic.
       (cl-letf (((symbol-function 'float-time)
                  (lambda () (or (pop times) 30.0)))
                 ((symbol-function 'faltoo-connector-send)
                  (faltoo-test--stream-stub (lambda (_args _payload on-event on-done)
                    (funcall on-event '((classes . "answer") (text . "timed answer")))
                    (funcall on-done t))))
                 ((symbol-function 'ding) (lambda (&rest _args) nil)))

         ;; When the request completes.
         (faltoo-request-message "time this"))

       ;; Then the transcript shows the elapsed time footer.
       (with-current-buffer (faltoo-test--chat-buffer-name)
         (should (string-match-p "timed answer\n\n> Assistant took: 20.0s\n\n---\n# User" (buffer-string))))))))

(ert-deftest faltoo-request-completion-records-rate-limit-in-transcript-footer ()
  "Scenario: Rate-limit events are shown in the assistant footer."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     (faltoo-test--kill-chat-buffer)
     (let ((times '(10.0 30.0))
           (faltoo-last-rate-limits (make-hash-table :test #'equal)))
       ;; Given the bridge emits the remaining limit during streaming.
       (cl-letf (((symbol-function 'float-time)
                  (lambda () (or (pop times) 30.0)))
                 ((symbol-function 'faltoo-connector-send)
                  (faltoo-test--stream-stub (lambda (_args _payload on-event on-done)
                    (funcall on-event '((classes . "rate-limit") (text . "Remaining limit: 5h = 98%")))
                    (funcall on-event '((classes . "answer") (text . "limited answer")))
                    (funcall on-done t))))
                 ((symbol-function 'ding) (lambda (&rest _args) nil)))

         ;; When the request completes.
         (faltoo-request-message "show limit"))

       ;; Then the limit is remembered and appears with the assistant footer, not as an earlier tool quote.
       (should (equal (gethash (faltoo-workspace) faltoo-last-rate-limits)
                      "Remaining limit: 5h = 98%"))
       (with-current-buffer (faltoo-test--chat-buffer-name)
         (should (string-match-p "limited answer\n\n> Assistant took: 20.0s\n> Remaining limit: 5h = 98%\n\n---\n# User" (buffer-string)))
         (should-not (string-match-p "> Remaining limit: 5h = 98%\n\nlimited answer" (buffer-string))))))))

(ert-deftest faltoo-request-message-records-source-prompt-in-transcript ()
  "Scenario: Source-buffer prompts are written to transcript before assistant output."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     (faltoo-test--kill-chat-buffer)
     ;; Given the bridge will immediately stream an assistant answer.
     (cl-letf (((symbol-function 'faltoo-connector-send)
                (faltoo-test--stream-stub (lambda (_args _payload on-event on-done)
                  (funcall on-event '((classes . "answer") (text . "assistant answer")))
                  (funcall on-done t))))
               ((symbol-function 'ding) (lambda (&rest _args) nil)))

       ;; When a source-buffer request is sent.
       (faltoo-request-message "source question"))

     ;; Then the transcript contains the source prompt and submitted status before the assistant response.
     (with-current-buffer (faltoo-test--chat-buffer-name)
       (should (string-match-p
                "# User\n\nsource question\n\n---\n# Assistant\n\n> Submitted message\\. Waiting for assistant\\.\\.\\.\n\nassistant answer"
                (buffer-string)))))))

(ert-deftest faltoo-request-allows-parallel-streams-in-different-workspaces ()
  "Scenario: Running one repo session does not block prompts in another repo."
  (faltoo-test--with-two-temp-git-files
   (lambda (file-a root-a file-b root-b)
     (let ((faltoo-submitting-workspaces (make-hash-table :test #'equal))
           (started-workspaces nil))
       ;; Given bridge streams stay running until the test ends.
       (cl-letf (((symbol-function 'faltoo-connector-send)
                  (faltoo-test--stream-stub (lambda (_args payload _on-event _on-done)
                    (push (alist-get 'workspace payload) started-workspaces)))))

         ;; When a request starts in repo A and another starts in repo B.
         (with-current-buffer (find-file-noselect file-a)
           (faltoo-request-message "from repo a"))
         (with-current-buffer (find-file-noselect file-b)
           (faltoo-request-message "from repo b")))

       ;; Then both workspace sessions were allowed to start.
       (should (equal (sort started-workspaces #'string<)
                      (sort (list (file-truename root-a) (file-truename root-b)) #'string<)))))))

(ert-deftest faltoo-request-cancel-stops-current-workspace-process ()
  "Scenario: Cancelling a running request stops the bridge process for this workspace."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file root)
     (let ((faltoo-submitting-workspaces (make-hash-table :test #'equal))
           (faltoo-request-cancelled (make-hash-table :test #'equal))
           (faltoo-queue-paused-workspaces (make-hash-table :test #'equal))
           cancelled done)
       ;; Given a request is running for the current workspace.
       (cl-letf (((symbol-function 'faltoo-connector-send)
                  (faltoo-test--stream-stub (lambda (_args _payload _on-event on-done)
                    (setq done on-done)
                    'bridge-process)))
                 ((symbol-function 'faltoo-connector-cancel)
                  (lambda (connector workspace) (setq cancelled (list connector workspace)))))
         (faltoo-request-message "question")
         (faltoo-request-message "queued follow-up")

         ;; When cancelling it.
         (faltoo-request-cancel (file-truename root))

         ;; Then the workspace's connector cancels, and the workspace is marked cancelled.
         (should (equal cancelled (list 'claude (file-truename root))))
         (should (gethash (file-truename root) faltoo-request-cancelled))

         ;; When the bridge sentinel reports completion after cancellation.
         (cl-letf (((symbol-function 'ding) (lambda (&rest _args) nil)))
           (funcall done nil))

         ;; Then the workspace is idle, paused, and keeps its queued follow-up.
         (should-not (faltoo-workspace-submitting-p (file-truename root)))
         (should (faltoo-queue-paused-p (file-truename root)))
         (should (= (faltoo-queue-count root) 1))
         (with-current-buffer (faltoo-queue-buffer root)
           (erase-buffer))
         (kill-buffer (faltoo-queue-buffer-name-for root)))))))

(ert-deftest faltoo-request-completion-clears-only-that-workspace ()
  "Scenario: Completing one repo stream leaves other repo streams running."
  (faltoo-test--with-two-temp-git-files
   (lambda (file-a root-a file-b root-b)
     (let ((faltoo-submitting-workspaces (make-hash-table :test #'equal))
           done-a done-b)
       ;; Given two repo requests are running.
       (cl-letf (((symbol-function 'faltoo-connector-send)
                  (faltoo-test--stream-stub (lambda (_args payload _on-event on-done)
                    (if (string= (alist-get 'workspace payload) (file-truename root-a))
                        (setq done-a on-done)
                      (setq done-b on-done)))))
                 ((symbol-function 'ding) (lambda (&rest _args) nil)))
         (with-current-buffer (find-file-noselect file-a)
           (faltoo-request-message "from repo a"))
         (with-current-buffer (find-file-noselect file-b)
           (faltoo-request-message "from repo b"))

         ;; When repo A finishes.
         (funcall done-a t)

         ;; Then repo A is idle and repo B is still marked running.
         (should-not (faltoo-workspace-submitting-p (file-truename root-a)))
         (should (faltoo-workspace-submitting-p (file-truename root-b)))
         (funcall done-b t))))))

(ert-deftest faltoo-request-renders-stream-errors-in-popup-and-transcript ()
  "Scenario: Bridge failures are visible in the UI instead of only the message area."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     (faltoo-test--kill-chat-buffer)
     (let ((popup (get-buffer-create "*Faltoo Test Popup*")))
       (with-current-buffer popup (erase-buffer))

       ;; Given the bridge reports a stream error and fails the request.
       (cl-letf (((symbol-function 'faltoo-connector-send)
                  (faltoo-test--stream-stub (lambda (_args _payload on-event on-done)
                    (funcall on-event '((classes . "error")
                                        (text . "Claude exited")))
                    (funcall on-done nil)))))

         ;; When a popup-backed request runs.
         (faltoo-request-message "question" popup))

       ;; Then the error is visible near code and in the transcript.
       (with-current-buffer popup
         (should (string-match-p "> Error: Claude exited" (buffer-string))))
       (with-current-buffer (faltoo-test--chat-buffer-name)
         (should (string-match-p "> Error: Claude exited" (buffer-string)))
         (goto-char (point-min))
         (search-forward "Claude exited")
         (should (cl-some (lambda (overlay)
                            (eq (overlay-get overlay 'face) 'faltoo-chat-error-face))
                          (overlays-at (point)))))
       (kill-buffer popup)))))

(ert-deftest faltoo-request-batches-answer-stream-appends ()
  "Scenario: Answer chunks are queued and inserted in one UI append."
  (let ((workspace (faltoo-workspace))
        (popup (get-buffer-create "*Faltoo Batch Popup*"))
        chat-appends popup-appends)
    (unwind-protect
        (cl-letf (((symbol-function 'faltoo-chat-append-stream)
                   (lambda (text _workspace) (push text chat-appends)))
                  ((symbol-function 'faltoo-popup-append-stream)
                   (lambda (_buffer text) (push text popup-appends))))

          ;; When several answer chunks arrive before the flush timer runs.
          (faltoo-request--route-event '((classes . "answer") (text . "one")) workspace popup)
          (faltoo-request--route-event '((classes . "answer") (text . " two")) workspace popup)
          (faltoo-request--route-event '((classes . "answer") (text . " three")) workspace popup)

          ;; Then the transcript and popup are not mutated per chunk.
          (should-not chat-appends)
          (should-not popup-appends)

          ;; When the queued stream is flushed.
          (faltoo-request--flush-answer workspace)

          ;; Then each UI gets one combined append.
          (should (equal chat-appends '("one two three")))
          (should (equal popup-appends '("one two three"))))
      (faltoo-request--flush-answer workspace)
      (when (buffer-live-p popup) (kill-buffer popup)))))

(ert-deftest faltoo-request-renders-status-events-as-compact-quotes ()
  "Scenario: Streaming status/tool blocks are compact Markdown quotes."
  (faltoo-test--kill-chat-buffer)
  ;; Given a chat stream is active.
  (faltoo-chat-start-stream "Assistant · answering")

  ;; When status events are routed into the transcript.
  (faltoo-request--route-event '((classes . "status") (text . "first block")) (faltoo-workspace) nil)
  (faltoo-request--route-event '((classes . "tool") (text . "second block")) (faltoo-workspace) nil)

  ;; Then status/tool blocks are quoted without blank lines between them and have a tool face.
  (with-current-buffer (faltoo-test--chat-buffer-name)
    (should (string-match-p "> first block\n> second block\n" (buffer-string)))
    (should-not (string-match-p "> first block\n\n> second block" (buffer-string)))
    (goto-char (point-min))
    (search-forward "first block")
    (should (cl-some (lambda (overlay)
                       (eq (overlay-get overlay 'face) 'faltoo-chat-tool-face))
                     (overlays-at (point))))))

(ert-deftest faltoo-request-popup-completion-preserves-reader-position ()
  "Scenario: Completing a popup response does not drag the popup reader to the bottom."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file _root)
     (let ((popup (faltoo-popup-buffer "*Faltoo Popup Finish Scroll Test*" #'faltoo-popup-mode)))
       (unwind-protect
           (progn
             ;; Given the reader is looking at the top of a visible popup.
             (with-current-buffer popup
               (insert "# Ask Faltoo\n\nold answer\nline 2\nline 3\nline 4")
               (goto-char (point-min)))
             (let ((window (display-buffer popup)))
               (select-window window)
               (set-window-point window (point-min))
               (set-window-start window (point-min))

               ;; When the answer finishes streaming.
               (cl-letf (((symbol-function 'faltoo-connector-send)
                          (faltoo-test--stream-stub (lambda (_args _payload on-event on-done)
                            (funcall on-event '((classes . "answer") (text . "\nnew answer")))
                            (funcall on-done t))))
                         ((symbol-function 'ding) (lambda (&rest _args) nil)))
                 (faltoo-request-message "question" popup))

               ;; Then completion leaves the popup reader where it was.
               (should (= (point) (point-min)))
               (should (= (window-point window) (point-min)))
               (should (= (window-start window) (point-min)))))
         (when (buffer-live-p popup)
           (kill-buffer popup)))))))

(ert-deftest faltoo-queue-buffer-is-editable-message-storage ()
  "Scenario: A workspace queue is an editable buffer of message pages."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-queue" t))))
         (faltoo-queue-paused-workspaces (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (faltoo-queue-add "first prompt" root)
          (faltoo-queue-add "second prompt" root)
          (should (= (faltoo-queue-count root) 2))
          (with-current-buffer (faltoo-queue-buffer root)
            (should (derived-mode-p 'markdown-mode))
            (should-not buffer-read-only)
            (goto-char (point-min))
            (search-forward "first")
            (replace-match "edited")
            (should (string= (plist-get (faltoo-queue-pop root) :text)
                             "edited prompt"))))
      (when-let* ((buffer (get-buffer (faltoo-queue-buffer-name-for root))))
        (with-current-buffer buffer (erase-buffer))
        (kill-buffer buffer))
      (delete-directory root t))))

(ert-deftest faltoo-request-queues-overlapping-workspace-messages ()
  "Scenario: A busy workspace sends queued messages after the active answer."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (_file root)
     (let ((faltoo-submitting-workspaces (make-hash-table :test #'equal))
           (faltoo-request-cancelled (make-hash-table :test #'equal))
           (faltoo-queue-paused-workspaces (make-hash-table :test #'equal))
           calls completions)
       (faltoo-test--kill-chat-buffer)
       (cl-letf (((symbol-function 'faltoo-connector-send)
                  (faltoo-test--stream-stub (lambda (_args payload _on-event on-done)
                    (setq calls (append calls (list (alist-get 'text payload)))
                          completions (append completions (list on-done)))
                    'bridge-process)))
                 ((symbol-function 'faltoo-reload-workspace-buffers) #'ignore)
                 ((symbol-function 'ding) #'ignore))
         (faltoo-request-message "first" nil nil nil root)
         (faltoo-request-message "second" nil nil nil root)
         (should (equal calls '("first")))
         (should (= (faltoo-queue-count root) 1))
         (with-current-buffer (faltoo-chat-buffer root)
           (should-not (string-match-p "second" (buffer-string))))
         (funcall (car completions) t)
         (should (equal calls '("first" "second")))
         (should (= (faltoo-queue-count root) 0))
         (with-current-buffer (faltoo-chat-buffer root)
           (should (< (string-match "first" (buffer-string))
                      (string-match "second" (buffer-string))))))
       (when-let* ((buffer (get-buffer (faltoo-queue-buffer-name-for root))))
         (with-current-buffer buffer (erase-buffer))
         (kill-buffer buffer))))))

(ert-deftest faltoo-opening-queue-does-not-pause-consumption ()
  "Scenario: Viewing the queue does not change its running state."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-queue-open" t))))
         (default-directory root)
         (faltoo-queue-paused-workspaces (make-hash-table :test #'equal)))
    (unwind-protect
        (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
          (faltoo-queue-add "queued" root)
          (faltoo-queue-open)
          (should-not (faltoo-queue-paused-p root)))
      (when-let* ((buffer (get-buffer (faltoo-queue-buffer-name-for root))))
        (with-current-buffer buffer (erase-buffer))
        (kill-buffer buffer))
      (delete-directory root t))))

(ert-deftest faltoo-chat-send-resumes-a-paused-queue ()
  "Scenario: A prompt sent from the transcript after a cancel goes out instead of waiting."
  (let* ((workspace (file-name-as-directory (file-truename (make-temp-file "faltoo-chat-resume" t))))
         (faltoo-submitting-workspaces (make-hash-table :test #'equal))
         (faltoo-queue-paused-workspaces (make-hash-table :test #'equal))
         sent)
    (unwind-protect
        (cl-letf (((symbol-function 'faltoo-connector-send)
                   (lambda (_connector _workspace text &rest _) (push text sent))))
          ;; Given a cancelled answer left the queue paused.
          (faltoo-queue-pause workspace)
          (with-current-buffer (faltoo-chat-render nil workspace)
            (insert "next prompt")
            ;; When sending from the transcript.
            (faltoo-chat-send))
          ;; Then the queue resumes and the prompt is sent.
          (should-not (faltoo-queue-paused-p workspace))
          (should (equal sent '("next prompt"))))
      (kill-buffer (faltoo-chat-buffer-name-for workspace))
      (kill-buffer (faltoo-queue-buffer-name-for workspace))
      (delete-directory workspace t))))

;;; faltoo-request-test.el ends here
