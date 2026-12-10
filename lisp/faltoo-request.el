;;; faltoo-request.el --- Faltoo request/stream orchestration -*- lexical-binding: t; -*-

(require 'subr-x)
(require 'seq)
(require 'faltoo-core)
(require 'faltoo-connector)
(require 'faltoo-chat)
(require 'faltoo-queue)
(require 'faltoo-ui)

(defvar faltoo-request-cancelled (make-hash-table :test #'equal))
(defvar faltoo-request-stream-flush-delay 0.05)
(defvar faltoo-request-pending (make-hash-table :test #'equal)
  "Per workspace, answer text not yet shown: (TIMER POPUP-BUFFER . CHUNKS).
Chunks are batched, newest first, so fast streams redraw once per delay.")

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
  (let ((target (or workspace (faltoo-workspace))))
    (unless (faltoo-workspace-submitting-p target)
      (user-error "No Faltoo request running for this workspace"))
    (puthash target t faltoo-request-cancelled)
    (faltoo-queue-pause target)
    (faltoo-connector-cancel (faltoo-connector target) target)))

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
      ((or "status" "tool") (faltoo-request--block workspace popup-buffer text
                                                   'faltoo-chat-tool-face)))))

(defun faltoo-request--stream (workspace popup-buffer on-done start)
  "Open WORKSPACE's answer section and stream into it from START.
START is called with the event and completion callbacks."
  (let ((started (float-time))
        rate-limit)
    (faltoo-set-workspace-submitting workspace t)
    (puthash workspace "" faltoo-last-assistant-messages)
    (when popup-buffer
      (faltoo-popup-start-stream popup-buffer))
    (faltoo-chat-start-stream "Assistant · answering" workspace)
    (funcall
     start
     (lambda (event)
              ;; The footer shows this answer's rate limit, if it reported one.
              (when (equal (alist-get 'classes event) "rate-limit")
                (setq rate-limit (alist-get 'text event)))
       (faltoo-request--route-event event workspace popup-buffer))
     (lambda (ok)
       (let ((cancelled (gethash workspace faltoo-request-cancelled)))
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

(defun faltoo-request-consume-queue (workspace)
  "Send WORKSPACE's next queued message when it is idle."
  (unless (or (faltoo-workspace-submitting-p workspace)
              (faltoo-queue-paused-p workspace))
    (when-let* ((entry (faltoo-queue-pop workspace)))
      (faltoo-chat-append-message (plist-get entry :text) workspace)
      (faltoo-request--stream
       workspace (plist-get entry :popup-buffer) (plist-get entry :on-done)
       (lambda (on-event on-done)
         (faltoo-connector-send (faltoo-connector workspace) workspace
                                (plist-get entry :text) on-event on-done))))))

;;; For connectors

(defun faltoo-request-turn (workspace)
  "Open WORKSPACE's answer section for a turn the CLI started itself.
Return (ON-EVENT . ON-DONE) to stream that turn into it."
  (let (callbacks)
    (faltoo-request--stream workspace nil nil
                            (lambda (on-event on-done) (setq callbacks (cons on-event on-done))))
    callbacks))

(defun faltoo-request-status (workspace text)
  "Show status TEXT in WORKSPACE's running answer, or after the last one."
  (if (faltoo-workspace-submitting-p workspace)
      (faltoo-request--route-event `((classes . "status") (text . ,text)) workspace nil)
    (faltoo-chat-append-message text workspace "tool")))

(defun faltoo-request-message (text &optional popup-buffer on-done skip-transcript-user workspace)
  "Queue TEXT as a chat message."
  (let ((workspace (or workspace (faltoo-workspace))))
    (when skip-transcript-user
      (faltoo-chat-clear-user-prompt workspace))
    (faltoo-queue-add text workspace popup-buffer on-done)
    (faltoo-request-consume-queue workspace)))

(provide 'faltoo-request)
;;; faltoo-request.el ends here
