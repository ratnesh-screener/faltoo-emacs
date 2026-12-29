;;; faltoo-performance-test.el --- Performance behavior specs for faltoo -*- lexical-binding: t; -*-

(require 'faltoo-test-helper
         (expand-file-name "faltoo-test-helper.el" (file-name-directory load-file-name)))
(require 'benchmark)
;; Colors at every change instead of on display, so it shows redundant work.
(require 'web-mode)

(defun faltoo-perf--elapsed (body)
  (let ((result (benchmark-run 1 (funcall body))))
    (car result)))

(defun faltoo-perf--should-finish-under (seconds body)
  (let ((elapsed (faltoo-perf--elapsed body)))
    (should (< elapsed seconds))))

(defun faltoo-perf--color ()
  "Turn on syntax coloring here; batch Emacs refuses it, which hides its cost."
  (let ((noninteractive nil))
    (font-lock-mode 1)))

(defun faltoo-perf--count (functions body)
  "Call BODY and return how often each of FUNCTIONS was called."
  (let ((counts (mapcar (lambda (_) 0) functions)))
    (cl-loop for function in functions for index from 0
             do (let ((index index))
                  (advice-add function :before (lambda (&rest _) (cl-incf (nth index counts)))
                              '((name . faltoo-perf)))))
    (unwind-protect (funcall body)
      (dolist (function functions) (advice-remove function 'faltoo-perf)))
    counts))

(defun faltoo-perf--with-temp-git-file (line-count body)
  "Create a large temporary Git-backed file, then call BODY."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-perf" t))))
         (default-directory root)
         (file (expand-file-name "large.py" root)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" root))
          (with-temp-file file
            (dotimes (index line-count)
              (insert (format "line_%05d = %d\n" index index))))
          (find-file file)
          (cl-letf (((symbol-function 'magit--insert-diff) #'faltoo-test--insert-diff)
                    ((symbol-function 'magit-bare-repo-p) (lambda () nil))
                    ((symbol-function 'faltoo-test--patch) (lambda (&rest _) "")))
            (funcall body file root)))
      (when-let* ((review (get-buffer (faltoo-review-buffer-name file))))
        (kill-buffer review))
      (when (get-file-buffer file) (kill-buffer (get-file-buffer file)))
      (delete-directory root t))))

(ert-deftest faltoo-performance-ask-context-from-large-current-line-is-instant ()
  "Scenario: Ask context extraction stays fast in large source buffers."
  (faltoo-perf--with-temp-git-file
   10000
   (lambda (_file _root)
     ;; Given point is near the end of a large source file.
     (goto-char (point-min))
     (forward-line 9000)

     ;; When Ask context is extracted repeatedly.
     ;; Then it remains comfortably interactive.
     (faltoo-perf--should-finish-under
      0.1
      (lambda ()
        (dotimes (_ 200)
          (faltoo-ask--context)))))))

(ert-deftest faltoo-performance-mode-line-status-is-cheap-when-idle ()
  "Scenario: The mode-line status, evaluated on every redisplay, costs little when idle."
  (faltoo-perf--with-temp-git-file
   10
   (lambda (_file _root)
     (faltoo-status-string)
     ;; 1000 redisplays of one mode line; the uncached status took about 0.16s.
     (faltoo-perf--should-finish-under
      0.08 (lambda () (dotimes (_ 1000) (faltoo-status-string)))))))

(ert-deftest faltoo-performance-large-review-first-render-stays-interactive ()
  "Scenario: Building a large full-file review stays interactive."
  (faltoo-perf--with-temp-git-file
   20000
   (lambda (file _root)
     (cl-letf (((symbol-function 'faltoo-test--patch) (lambda (&rest _args) "")))
       (faltoo-perf--should-finish-under
        0.2
        (lambda ()
          (let ((review (faltoo-review-buffer file)))
            (kill-buffer review))))))))

(ert-deftest faltoo-performance-redraw-work-does-not-grow-with-the-file ()
  "Scenario: However long a file or its diff, a redraw colors it once and runs the same Git commands.
Counting the work shows waste that a time limit loose enough for a busy machine hides."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-perf" t))))
         (default-directory root)
         (auto-mode-alist (cons '("\\.html\\'" . web-mode) auto-mode-alist))
         (cases (cl-loop for (extension line) in '(("py" "def f_%d(x): return \"value\"")
                                                   ("html" "<p class=\"row\"><b style=\"color: red\">%d</b></p>"))
                         append (cl-loop for (lines rewritten) in '((100 0) (1500 0) (1500 500))
                                         collect (list (format "%d-of-%d.%s" rewritten lines extension)
                                                       line lines rewritten))))
         git-commands)
    (cl-flet ((write (file line lines rewritten)
                (with-temp-file file
                  (dotimes (index lines)
                    (insert (format line index) (if (< index rewritten) " \n" "\n"))))))
      (unwind-protect
          (progn
            ;; Given committed Python and HTML files, some with many lines rewritten.
            (magit-call-git "init" "-q")
            (pcase-dolist (`(,file ,line ,lines ,_) cases) (write file line lines 0))
            (magit-call-git "add" ".")
            (magit-call-git "-c" "user.name=Test" "-c" "user.email=test@example.invalid" "commit" "-qm" "Base")
            (pcase-dolist (`(,file ,line ,lines ,rewritten) cases) (write file line lines rewritten))
            (pcase-dolist (`(,file ,_ ,lines ,rewritten) cases)
              (with-current-buffer (faltoo-review-buffer (expand-file-name file))
                (faltoo-perf--color)
                (ert-info (file)
                  ;; When its review is redrawn with coloring on.
                  (pcase-let ((`(,colorings ,commands)
                               (faltoo-perf--count '(font-lock-fontify-region process-file)
                                                   (lambda () (faltoo-perf--should-finish-under
                                                               0.6 #'faltoo-review-refresh-buffer)))))
                    ;; Then every row is there, colored in a pass or two.
                    (should (= (count-lines (point-min) (point-max)) (+ lines rewritten)))
                    (should (<= colorings 2))
                    (push commands git-commands)))))
            ;; And each redraw ran as many Git commands as the smallest.
            (should (= (length (delete-dups git-commands)) 1)))
        (dolist (buffer (buffer-list))
          ;; Killing a review kills its diff buffer, which may be later in the list.
          (when (and (buffer-live-p buffer)
                     (string-prefix-p root (buffer-local-value 'default-directory buffer)))
            (kill-buffer buffer)))
        (delete-directory root t)))))

(ert-deftest faltoo-performance-review-rendering-retains-no-undo-history ()
  "Scenario: Large read-only reviews allocate no undo history; source undo works."
  (dolist (line-count '(1000 20000))
    (faltoo-perf--with-temp-git-file
     line-count
     (lambda (file _root)
       ;; Given a real source buffer with an undoable edit.
       (let ((source (current-buffer))
             (original-size (buffer-size)))
         (goto-char (point-max))
         (undo-boundary)
         (insert "# local edit\n")
         (undo-boundary)
         (let ((source-undo buffer-undo-list))
           (cl-letf (((symbol-function 'faltoo-test--patch) (lambda (&rest _) "")))
             (let ((review (faltoo-review-buffer file)))
               (unwind-protect
                   (progn
                     ;; Rendering and repeated rebuilds must retain zero undo records.
                     (with-current-buffer review
                       (dotimes (_ 3)
                         (should (eq buffer-undo-list t))
                         (should buffer-read-only)
                         (faltoo-review-refresh-buffer))
                       (should (eq buffer-undo-list t)))
                     ;; The real source history must be untouched and usable.
                     (with-current-buffer source
                       (should (eq buffer-undo-list source-undo))
                       (undo-only 1)
                       (should (= (buffer-size) original-size))
                       (set-buffer-modified-p nil)))
                 (kill-buffer review))))))))))

(ert-deftest faltoo-performance-returning-to-loaded-review-buffer-is-instant ()
  "Scenario: Repeated review file navigation reuses already-rendered buffers."
  (faltoo-perf--with-temp-git-file
   10000
   (lambda (file _root)
     (let ((patch-calls 0))
       (cl-letf (((symbol-function 'faltoo-test--patch)
                  (lambda (&rest _args)
                    (cl-incf patch-calls)
                    "")))
         (let ((review (faltoo-review-buffer file)))
           (unwind-protect
               (progn
                 (faltoo-perf--should-finish-under
                  0.1
                  (lambda ()
                    (dotimes (_ 100)
                      (faltoo-review-buffer file))))
                 (should (= patch-calls 2)))
             (kill-buffer review))))))))

(ert-deftest faltoo-performance-comment-refresh-for-many-comments-stays-interactive ()
  "Scenario: Refreshing many pending comment overlays stays interactive."
  (faltoo-perf--with-temp-git-file
   2000
   (lambda (file _root)
     ;; Given many pending line comments in one review buffer.
     (setq faltoo-comments (make-hash-table :test #'equal))
     (faltoo-comments--set
      (cl-loop for index below 300
               collect (make-faltoo-comment :file "large.py"
                                            :path (file-truename file)
                                            :start (+ 1 (* index 3))
                                            :end (+ 1 (* index 3))
                                            :code "line"
                                            :text "comment")))

     ;; When overlays are refreshed.
     ;; Then the operation remains interactive.
     (faltoo-perf--should-finish-under
      0.25
      (lambda ()
        (faltoo-comments-refresh))))))

(ert-deftest faltoo-performance-rendering-large-transcript-stays-interactive ()
  "Scenario: Rendering a large transcript stays interactive."
  ;; Given a long transcript.
  (let ((messages nil))
    (dotimes (index 400)
      (push `((role . ,(if (cl-evenp index) "user" "assistant"))
              (text . ,(format "message %d\n%s" index (make-string 200 ?x))))
            messages))

    ;; When rendering the transcript, with coloring on.
    ;; Then it remains fast enough to use as background history.
    (with-current-buffer (faltoo-chat-buffer) (faltoo-perf--color))
    (faltoo-perf--should-finish-under
     0.35
     (lambda ()
       (faltoo-chat-render (nreverse messages))))
    (kill-buffer (faltoo-chat-buffer-name-for (faltoo-workspace)))))


(ert-deftest faltoo-performance-routing-many-stream-chunks-stays-interactive ()
  "Scenario: Routing many stream chunks to popup and transcript stays interactive."
  (let ((popup (get-buffer-create "*Faltoo Perf Popup*")))
    (unwind-protect
        (progn
          ;; Given an active popup and transcript stream.
          (with-current-buffer popup (erase-buffer))
          (faltoo-chat-start-stream "Assistant · answering")
          (with-current-buffer (faltoo-chat-buffer) (faltoo-perf--color))

          ;; When many answer chunks arrive.
          ;; Then routing remains interactive without forcing font-lock refreshes.
          (let ((fontify-calls 0))
            (cl-letf (((symbol-function 'font-lock-flush)
                       (lambda (&rest _args) (cl-incf fontify-calls)))
                      ((symbol-function 'font-lock-ensure)
                       (lambda (&rest _args) (cl-incf fontify-calls))))
              (faltoo-perf--should-finish-under
               0.25
               (lambda ()
                 (dotimes (_ 1000)
                   (faltoo-request--route-event '((classes . "answer") (text . "x")) (faltoo-workspace) popup)))))
            (should (= fontify-calls 0))))
      (when (get-buffer popup) (kill-buffer popup))
      (let ((chat-buffer-name (faltoo-chat-buffer-name-for (faltoo-workspace))))
        (when (get-buffer chat-buffer-name) (kill-buffer chat-buffer-name))))))

;;; faltoo-performance-test.el ends here
