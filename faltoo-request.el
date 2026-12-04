;;; faltoo-request.el --- Faltoo request/stream orchestration -*- lexical-binding: t; -*-

(require 'subr-x)
(require 'seq)
(require 'faltoo-core)
(require 'faltoo-bridge)
(require 'faltoo-chat)
(require 'faltoo-queue)
(require 'faltoo-ui)
(require 'faltoo-faces)
(require 'faltoo-compose)

(defvar faltoo-request-processes (make-hash-table :test #'equal))
(defvar faltoo-request-cancelled (make-hash-table :test #'equal))
(defvar faltoo-request-stream-flush-delay 0.05)
(defvar faltoo-request-pending (make-hash-table :test #'equal)
  "Per workspace, answer text not yet shown: (TIMER POPUP-BUFFER . CHUNKS).
Chunks are batched, newest first, so fast streams redraw once per delay.")
(defvar faltoo-request-claude-prompts (make-hash-table :test #'equal)
  "Queue entry each Claude workspace sent whose turn has not started.")

(defun faltoo-request-ensure-idle (&optional workspace)
  "Signal when another Faltoo request is already running for WORKSPACE."
  (when (faltoo-workspace-submitting-p (or workspace (faltoo-workspace)))
    (user-error "Faltoo request already running for this workspace")))

(defun faltoo-request--flush-answer (workspace)
  "Show WORKSPACE's batched answer text in its transcript and popup."
  (when-let* ((pending (gethash workspace faltoo-request-pending)))
    (remhash workspace faltoo-request-pending)
    (cancel-timer (car pending))
    (let ((text (apply #'concat (reverse (cddr pending))))
          (popup-buffer (cadr pending)))
      (puthash workspace (concat (or (gethash workspace faltoo-last-assistant-messages) "") text)
               faltoo-last-assistant-messages)
      (when (buffer-live-p popup-buffer)
        (faltoo-popup-append-stream popup-buffer text))
      (faltoo-chat-append-stream text workspace))))

(defun faltoo-request--queue-answer (workspace popup-buffer text)
  "Batch answer TEXT for WORKSPACE; the first chunk starts the flush timer."
  (let ((pending (or (gethash workspace faltoo-request-pending)
                     (list (run-at-time faltoo-request-stream-flush-delay nil
                                        #'faltoo-request--flush-answer workspace)
                           popup-buffer))))
    (puthash workspace (append (list (car pending) popup-buffer text) (cddr pending))
             faltoo-request-pending)))

(defun faltoo-request-cancel (&optional workspace)
  "Cancel the running Faltoo request for WORKSPACE."
  (interactive)
  (let* ((target (or workspace (faltoo-workspace)))
         (process (gethash target faltoo-request-processes)))
    (unless process
      (user-error "No Faltoo request running for this workspace"))
    (puthash target t faltoo-request-cancelled)
    (faltoo-queue-pause target)
    (faltoo-bridge-cancel-stream process)))

(defun faltoo-request--block (workspace popup-buffer text face)
  "Show stream TEXT as a quoted block in WORKSPACE's transcript and POPUP-BUFFER."
  (faltoo-request--flush-answer workspace)
  (when popup-buffer
    (faltoo-popup-append-stream-block popup-buffer text face))
  (faltoo-chat-append-stream-block text face workspace))

(defun faltoo-request--route-event (event workspace popup-buffer)
  (let ((text (or (alist-get 'text event) "")))
    (pcase (or (alist-get 'classes event) (alist-get 'type event))
      ("answer" (faltoo-request--queue-answer workspace popup-buffer text))
      ("rate-limit" (puthash workspace text faltoo-last-rate-limits))
      ("error" (faltoo-request--block workspace popup-buffer (format "Error: %s" (string-trim text))
                                      'faltoo-chat-error-face))
      ("hook-feedback" (faltoo-request--block workspace popup-buffer
                                              (faltoo-chat--format-hook-feedback text)
                                              'faltoo-chat-hook-feedback-face))
      ((or "status" "tool") (faltoo-request--block workspace popup-buffer
                                                   (faltoo-compose-tool-summary text)
                                                   'faltoo-chat-tool-face))
      ("done" (faltoo-request--flush-answer workspace)))))

(defun faltoo-request-stream (args payload &optional popup-buffer on-done)
  "Run Faltoo bridge ARGS with PAYLOAD and route stream output."
  (faltoo-request-ensure-idle (alist-get 'workspace payload))
  (faltoo-request--stream
   (alist-get 'workspace payload) popup-buffer on-done
   (lambda (on-event on-finish)
     (faltoo-bridge-stream args payload on-event on-finish))))

(defun faltoo-request--stream (workspace popup-buffer on-done start)
  "Route WORKSPACE stream output from the process START returns.
START is called with the event and completion callbacks."
  (let ((started (float-time))
        rate-limit)
    (faltoo-set-workspace-submitting workspace t)
    (puthash workspace "" faltoo-last-assistant-messages)
    (when popup-buffer
      (faltoo-popup-start-stream popup-buffer))
    (faltoo-chat-start-stream "Assistant · answering" workspace)
    (let ((process
           (funcall
            start
            (lambda (event)
              ;; The footer shows this answer's rate limit, if it reported one.
              (when (equal (alist-get 'classes event) "rate-limit")
                (setq rate-limit (alist-get 'text event)))
              (faltoo-request--route-event event workspace popup-buffer))
            (lambda (ok)
              (let ((cancelled (gethash workspace faltoo-request-cancelled)))
                (remhash workspace faltoo-request-processes)
                (remhash workspace faltoo-request-cancelled)
                (faltoo-set-workspace-submitting workspace nil)
                (faltoo-request--flush-answer workspace)
                (faltoo-reload-workspace-buffers workspace)
                (faltoo-chat-finish-stream workspace (- (float-time) started) rate-limit)
                (when (and ok popup-buffer rate-limit)
                  (faltoo-popup-append popup-buffer (format "\n\n> %s\n" rate-limit) t))
                (when on-done (funcall on-done (and ok (not cancelled))))
                (if (and ok (not cancelled))
                    (progn
                      (ding)
                      (faltoo-request-consume-queue workspace))
                  (faltoo-queue-pause workspace)))))))
      (when (faltoo-workspace-submitting-p workspace)
        (puthash workspace process faltoo-request-processes)))))

(defun faltoo-request--group-review-comments (comments)
  "Group review COMMENTS by filename while preserving submission order."
  (let (groups)
    (dolist (comment comments)
      (let* ((filename (alist-get 'filename comment))
             (group (assoc filename groups)))
        (if group
            (setcdr group (append (cdr group) (list comment)))
          (setq groups (append groups (list (cons filename (list comment))))))))
    groups))

(defun faltoo-request--transcript-review-prompt (comments)
  "Return the user prompt for transcript COMMENTS."
  (string-trim
   (string-join
    (mapcar (lambda (comment)
              (string-join
               (list "Your response:"
                     ""
                     "```"
                     (alist-get 'code comment)
                     "```"
                     ""
                     "Comment:"
                     (alist-get 'comment comment))
               "\n"))
            comments)
    "\n\n---\n\n")))

(defun faltoo-request--review-prompt (comments)
  "Return the user prompt FaltooBot receives for review COMMENTS."
  (if (seq-every-p (lambda (comment)
                    (string= (alist-get 'filename comment) "Faltoo transcript"))
                  comments)
      (faltoo-request--transcript-review-prompt comments)
    (let ((groups (faltoo-request--group-review-comments comments))
          (lines '("# Comments in code review" "")))
      (dolist (group groups)
        (let ((filename (car group)))
          (setq lines (append lines (list (format "## File name `%s`" filename) "")))
          (dolist (comment (cdr group))
            (let* ((start (or (alist-get 'file_line_number_start comment)
                              (alist-get 'line_number_start comment)))
                   (end (or (alist-get 'file_line_number_end comment)
                            (alist-get 'line_number_end comment))))
              (cond
               ((string= filename "Faltoo transcript")
                (setq lines (append lines
                                    (list "Your response:"
                                          ""
                                          "```"
                                          (alist-get 'code comment)
                                          "```"
                                          ""))))
               ((and (= start 0) (= end 0))
                (setq lines (append lines '("### File comment" ""))))
               (t
                (setq lines (append lines
                                    (list (format "### Line `%s-%s`" start end)
                                          ""
                                          "Code:"
                                          ""
                                          "```"
                                          (alist-get 'code comment)
                                          "```"
                                          "")))))
              (setq lines (append lines (list "Comment:" (alist-get 'comment comment) ""))))))
        (unless (eq group (car (last groups)))
          (setq lines (append lines '("---" "")))))
      (string-trim (string-join lines "\n")))))

(defun faltoo-request-consume-queue (workspace)
  "Start WORKSPACE's next queued message when it is idle."
  (unless (or (faltoo-workspace-submitting-p workspace)
              (faltoo-queue-paused-p workspace)
              (gethash workspace faltoo-request-claude-prompts))
    (when-let ((entry (faltoo-queue-pop workspace)))
      (let ((text (plist-get entry :text)))
        (if (faltoo-bridge-claude-p workspace)
            (faltoo-request-claude-submit workspace entry)
          (faltoo-chat-append-message text workspace)
          (faltoo-request-stream
           (list "append-message")
           (list (cons 'workspace workspace) (cons 'text text))
           (plist-get entry :popup-buffer) (plist-get entry :on-done)))))))

(defun faltoo-request-claude-submit (workspace entry)
  "Show ENTRY's :text and send it to WORKSPACE's Claude daemon.
The section opens now; the turn after Claude echoes it streams into it."
  (faltoo-chat-append-message (plist-get entry :text) workspace)
  (faltoo-request--stream
   workspace (plist-get entry :popup-buffer) (plist-get entry :on-done)
   (lambda (on-event on-done)
     (puthash workspace (plist-put entry :callbacks (cons on-event on-done))
              faltoo-request-claude-prompts)
     (faltoo-bridge-claude-send workspace (plist-get entry :text)))))

(defun faltoo-request--queue-notification (workspace text)
  "Add background notification TEXT to WORKSPACE's submission queue."
  (faltoo-queue-add text workspace)
  (faltoo-request-consume-queue workspace))

(remove-hook 'faltoo-bridge-queue-hook #'faltoo-request--queue-notification)
(add-hook 'faltoo-bridge-queue-hook #'faltoo-request--queue-notification)

(defun faltoo-request--claude-event (workspace process event)
  "Show Claude stream EVENT from daemon PROCESS in WORKSPACE's transcript.
Claude echoes the sent prompt, already shown, at its turn's start; a turn
without a prompt echo was started by Claude and follows its notification."
  (let ((entry (gethash workspace faltoo-request-claude-prompts)))
    (pcase (alist-get 'type event)
      ("submitted"
       (funcall (car (plist-get entry :callbacks))
                '((classes . "status") (text . "Submitted message. Waiting for assistant..."))))
      ("prompt"
       (if entry
           (puthash workspace (plist-put entry :echoed t) faltoo-request-claude-prompts)
         (faltoo-chat-append-message (alist-get 'text event) workspace)))
      ("status"
       (if (faltoo-workspace-submitting-p workspace)
           (faltoo-request--route-event `((classes . "status") ,(assq 'text event)) workspace nil)
         (faltoo-chat-append-message (alist-get 'text event) workspace "tool")))
      ("notification"
       ;; A sent prompt's section is already open; its heading would split it.
       (unless (faltoo-workspace-submitting-p workspace)
         (faltoo-chat-append-message (alist-get 'text event) workspace)))
      ("turn"
       (let ((id (alist-get 'id event))
             (callbacks (plist-get entry :callbacks)))
         (cond
          ((plist-get entry :echoed)
           (remhash workspace faltoo-request-claude-prompts)
           (faltoo-bridge-attach process id (car callbacks) (cdr callbacks)))
          ((faltoo-workspace-submitting-p workspace)
           ;; Claude's own turn raced a sent prompt: stream into its open section.
           (faltoo-bridge-attach process id
                                 (lambda (event) (faltoo-request--route-event event workspace nil))
                                 #'ignore))
          (t
           (faltoo-request--stream
            workspace nil nil
            (lambda (on-event on-done)
              (faltoo-bridge-attach process id on-event on-done))))))))))

(remove-hook 'faltoo-bridge-claude-hook #'faltoo-request--claude-event)
(add-hook 'faltoo-bridge-claude-hook #'faltoo-request--claude-event)

(defun faltoo-request--claude-exit (workspace error)
  "Requeue WORKSPACE's unanswered Claude prompt, paused, after daemon ERROR."
  (when-let ((entry (gethash workspace faltoo-request-claude-prompts)))
    (remhash workspace faltoo-request-claude-prompts)
    (let ((callbacks (plist-get entry :callbacks)))
      (funcall (car callbacks)
               `((classes . "error")
                 (text . ,(if (string-empty-p error) "Claude stopped" error))))
      ;; Failing the section pauses the queue before the prompt returns to it.
      (funcall (cdr callbacks) nil))
    (faltoo-queue-add (plist-get entry :text) workspace
                      (plist-get entry :popup-buffer) (plist-get entry :on-done))))

(remove-hook 'faltoo-bridge-daemon-exit-hook #'faltoo-request--claude-exit)
(add-hook 'faltoo-bridge-daemon-exit-hook #'faltoo-request--claude-exit)

(defun faltoo-request-message (text &optional popup-buffer on-done skip-transcript-user workspace)
  "Queue TEXT as a chat message."
  (let ((workspace (or workspace (faltoo-workspace))))
    (when skip-transcript-user
      (faltoo-chat-clear-user-prompt workspace))
    (faltoo-queue-add text workspace popup-buffer on-done)
    (faltoo-request-consume-queue workspace)))

(defun faltoo-request-review (comments on-submitted &optional on-done workspace)
  "Queue COMMENTS as review text for WORKSPACE."
  (let ((workspace (or workspace (faltoo-active-workspace))))
    (faltoo-queue-add (faltoo-request--review-prompt comments) workspace nil on-done)
    (funcall on-submitted)
    (faltoo-request-consume-queue workspace)))

(provide 'faltoo-request)
;;; faltoo-request.el ends here
