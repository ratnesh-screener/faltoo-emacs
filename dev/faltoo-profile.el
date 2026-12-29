;;; faltoo-profile.el --- Profile one Faltoo command in your own Emacs -*- lexical-binding: t; -*-

;; The specs run without your packages, so slowness those cause shows up only in
;; your own session. Load this file, run M-x faltoo-dev-profile-next, then use the
;; slow command once. The report names the functions the time went to.

(require 'cl-lib)
(require 'profiler)

(defvar faltoo-dev-profile-file "/tmp/faltoo-profile.txt"
  "Where the last profile is written.")

(defun faltoo-dev-profile-next (command)
  "Profile the next run of COMMAND, by default review's `R', and write a report."
  (interactive (list (intern (completing-read "Profile the next: " obarray #'commandp t nil nil
                                              "faltoo-review-unstaged"))))
  (advice-add command :around
              (lambda (original &rest args)
                ;; Once only: the command is as it was before it even runs.
                (advice-remove command 'faltoo-dev-profile)
                (faltoo-dev--profile command (lambda () (apply original args))))
              '((name . faltoo-dev-profile)))
  (message "Now run %s once" command))

(defun faltoo-dev--profile (command body)
  "Profile BODY, the run of COMMAND, and write where its time went."
  (let ((start (float-time)))
    (profiler-cpu-start 1000000)
    (unwind-protect (funcall body)
      (let ((elapsed (- (float-time) start)))
        (profiler-cpu-stop)
        (let ((log (profiler-cpu-log)))
          (with-temp-file faltoo-dev-profile-file
            (insert (format "%s took %.2fs\n" command elapsed)
                    "\nTime including what each function calls\n" (faltoo-dev--profile-totals log nil)
                    "\nTime in the function itself\n" (faltoo-dev--profile-totals log t))))
        (message "%s took %.2fs; see %s" command elapsed faltoo-dev-profile-file)))))

(defun faltoo-dev--profile-totals (log innermost)
  "Return LOG's share of samples per function, largest first.
With INNERMOST, count a sample only for the function running at that moment."
  (let ((totals (make-hash-table :test #'equal))
        (samples 0)
        (print-length 6)
        (print-level 3)
        rows)
    (maphash
     (lambda (trace count)
       (cl-incf samples count)
       ;; A function that calls itself still counts once per sample.
       (let ((names (delete-dups (mapcar (lambda (entry) (truncate-string-to-width (format "%S" entry) 100))
                                         (delq nil (append trace nil))))))
         (dolist (name (if innermost (take 1 names) names))
           (cl-incf (gethash name totals 0) count))))
     log)
    (maphash (lambda (name count) (push (cons name count) rows)) totals)
    (mapconcat (lambda (row) (format "%5.1f%%  %s\n" (/ (* 100.0 (cdr row)) samples) (car row)))
               (take 50 (sort rows (lambda (a b) (> (cdr a) (cdr b)))))
               "")))

(provide 'faltoo-profile)
;;; faltoo-profile.el ends here
