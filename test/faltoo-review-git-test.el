;;; faltoo-review-git-test.el --- Real Git/Magit review specs -*- lexical-binding: t; -*-

(require 'faltoo-test-helper
         (expand-file-name "faltoo-test-helper.el" (file-name-directory load-file-name)))

(defvar magit-before-change-functions)
(defvar magit-after-apply-functions)

;; Batch frames do not have the GUI theme's diff backgrounds.
(set-face-attribute 'magit-diff-file-heading-selection nil :background "#224466")
(set-face-attribute 'magit-diff-added-highlight nil :background "#224422")
(set-face-attribute 'magit-diff-removed nil :background "#442222")

(defun faltoo-git-test--with-review (base changed body)
  "Run BODY in a real temporary repo reviewing CHANGED against committed BASE."
  (let* ((root (file-name-as-directory (make-temp-file "faltoo-git-spec" t)))
         (default-directory root)
         (file (expand-file-name "sample.txt" root))
         (faltoo-review-files (list file))
         (faltoo-comments (make-hash-table :test #'equal))
         review)
    (unwind-protect
        (progn
          (should (zerop (magit-call-git "init" "-q")))
          (magit-call-git "config" "core.hooksPath" "/dev/null")
          (write-region base nil file nil 'silent)
          (magit-call-git "add" "sample.txt")
          (should (zerop (magit-call-git "-c" "user.name=Test" "-c" "user.email=test@example.invalid"
                                        "commit" "-qm" "Base")))
          (write-region changed nil file nil 'silent)
          (setq review (faltoo-review-buffer file))
          (save-window-excursion
            (switch-to-buffer review)
            (funcall body file)
            (should (equal (buffer-local-value 'faltoo-review-source-file (window-buffer))
                           (file-truename file)))))
      (when-let* ((buffer (get-buffer (faltoo-review-buffer-name file))))
        (kill-buffer buffer))
      (when-let* ((source (find-buffer-visiting file)))
        (with-current-buffer source (set-buffer-modified-p nil))
        (kill-buffer source))
      (dolist (buffer (magit-mode-get-buffers))
        (when (equal (buffer-local-value 'default-directory buffer) root)
          (kill-buffer buffer)))
      (delete-directory root t))))

(defun faltoo-git-test--select (text staged &optional through)
  "Select changed row TEXT with STAGED state, optionally THROUGH another row."
  (goto-char (point-min))
  (while (not (and (equal (buffer-substring-no-properties
                          (line-beginning-position) (line-end-position)) text)
                  (eq (get-text-property (point) 'faltoo-review-hunk-staged) staged)))
    (when (eobp) (ert-fail (format "Missing review row %S staged=%S" text staged)))
    (forward-line 1))
  (let ((overlay (seq-find (lambda (overlay) (overlay-get overlay 'faltoo-review-diff))
                           (overlays-at (point)))))
    (should (equal (overlay-get overlay 'face)
                   (faltoo-review--line-background-face
                    (get-text-property (point) 'faltoo-review-line-type) staged))))
  (deactivate-mark)
  (when through
    (set-mark (point))
    (search-forward through)
    (activate-mark)))

(ert-deftest faltoo-git-review-roundtrips-edits-inside-a-staged-block ()
  "Scenario: Edits sharing a Magit hunk are separate stops, stage alone, and s/u repeats."
  (let* ((base "before\nafter\n")
         (staged "before\nblock-0\nblock-1\nblock-2\nblock-3\nblock-4\nblock-5\nafter\n")
         (edited (string-replace "block-4" "EDIT-4"
                                 (string-replace "block-1" "EDIT-1" staged))))
    (faltoo-git-test--with-review
     base staged
     (lambda (file)
       (faltoo-git-test--select "block-0" nil)
       (faltoo-stage-current-hunk)
       (should (equal (magit-git-output "show" ":sample.txt") staged))
       ;; Two non-adjacent line edits inside an already staged block.
       (write-region edited nil file nil 'silent)
       (faltoo-vc-refresh)
       (faltoo-git-test--select "block-1" nil)
       (faltoo-next-change)
       (should (equal (buffer-substring-no-properties (point) (line-end-position)) "block-4"))
       (faltoo-git-test--select "EDIT-1" nil)
       (faltoo-stage-current-hunk)
       (should (equal (magit-git-output "show" ":sample.txt")
                      (string-replace "block-1" "EDIT-1" staged)))
       (faltoo-git-test--select "EDIT-4" nil)
       (faltoo-stage-current-hunk)
       (should (equal (magit-git-output "show" ":sample.txt") edited))
       (dotimes (_ 2)
         (faltoo-git-test--select "block-0" t)
         (faltoo-unstage-current-hunk)
         (should (equal (magit-git-output "show" ":sample.txt") base))
         (faltoo-git-test--select "block-0" nil)
         (faltoo-stage-current-hunk)
         (should (equal (magit-git-output "show" ":sample.txt") edited)))
       (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string)) edited))))))

(ert-deftest faltoo-git-review-stages-separated-insertions-inside-a-staged-block ()
  "Scenario: Staging a later insertion first neither mislabels nor duplicates lines."
  (let* ((base "before\nafter\n")
         (staged (concat "before\n"
                         (mapconcat (lambda (n) (format "block-%02d\n" n))
                                    (number-sequence 0 39) "") "after\n"))
         (later (string-replace "block-30\n" "block-30\nLATER\n" staged))
         (edited (string-replace "block-05\n" "block-05\nEARLIER\n" later)))
    (faltoo-git-test--with-review
     base staged
     (lambda (file)
       (faltoo-git-test--select "block-00" nil)
       (faltoo-stage-current-hunk)
       (write-region edited nil file nil 'silent)
       (faltoo-vc-refresh)
       ;; Both insertions must be visibly unstaged, despite the staged block.
       (faltoo-git-test--select "EARLIER" nil)
       (faltoo-git-test--select "LATER" nil)
       (faltoo-stage-current-hunk)
       (should (equal (magit-git-output "show" ":sample.txt") later))
       (faltoo-git-test--select "EARLIER" nil)
       (faltoo-stage-current-hunk)
       (should (equal (magit-git-output "show" ":sample.txt") edited))
       (faltoo-git-test--select "block-00" t)
       (faltoo-unstage-current-hunk)
       (should (equal (magit-git-output "show" ":sample.txt") base))
       (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string)) edited))))))

(ert-deftest faltoo-git-review-applies-only-selected-distant-hunks ()
  "Scenario: Selected lower hunks roundtrip without including the earlier change."
  (dolist (operation '(insert delete))
    (let* ((base (mapconcat (lambda (n) (format "line-%02d\n" n))
                           (number-sequence 0 79) ""))
           (changed base)
           selected)
      (dolist (n '(60 35 10))
        (setq changed (string-replace
                       (format "line-%02d\n" n)
                       (if (eq operation 'insert)
                           (format "line-%02d\nADD-%02d\n" n n) "") changed))
        (when (= n 35) (setq selected changed)))
      (faltoo-git-test--with-review
       base changed
       (lambda (file)
         (let ((first (if (eq operation 'insert) "ADD-35" "line-35"))
               (last (if (eq operation 'insert) "ADD-60" "line-60")))
           (faltoo-git-test--select first nil last)
           (faltoo-stage-current-hunk)
           (should (equal (magit-git-output "show" ":sample.txt") selected))
           (faltoo-git-test--select first t last)
           (faltoo-unstage-current-hunk)
           (should (equal (magit-git-output "show" ":sample.txt") base)))
         (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string)) changed)))))))

(defvar faltoo-git-test--asked nil
  "Source position and identifier the fake source xref backend was asked about.")

(defvar faltoo-git-test--definition nil
  "File and line the fake source xref backend answers with; nil means line 1 here.")

(defun faltoo-git-test--source-backend () 'faltoo-git-test)

(cl-defmethod xref-backend-identifier-at-point ((_backend (eql faltoo-git-test)))
  (thing-at-point 'symbol t))

(cl-defmethod xref-backend-definitions ((_backend (eql faltoo-git-test)) identifier)
  (setq faltoo-git-test--asked (list (line-number-at-pos) (current-column) identifier))
  (list (xref-make "definition" (if faltoo-git-test--definition
                                    (xref-make-file-location (car faltoo-git-test--definition)
                                                             (cdr faltoo-git-test--definition) 4)
                                  (xref-make-buffer-location (current-buffer) (point-min))))))

(ert-deftest faltoo-git-review-finds-definitions-through-the-source-buffer ()
  "Scenario: M-. asks the source buffer's backend and lands in review; M-, comes back."
  (faltoo-git-test--with-review
   "def helper():\n    pass\n" "def helper():\n    pass\n\nvalue = helper()\n"
   (lambda (file)
     (let* ((other (expand-file-name "other.py"))
            (outside (make-temp-file "faltoo-outside" nil ".py" "x\n"))
            (faltoo-git-test--definition nil)
            (faltoo-review-files (list (file-truename file)))
            (review (current-buffer)))
       (write-region "one\n\ndef other():\n    pass\n" nil other nil 'silent)
       (magit-call-git "add" "other.py")
       (with-current-buffer (find-file-noselect file)
         (add-hook 'xref-backend-functions #'faltoo-git-test--source-backend nil t))
       (setq faltoo-git-test--asked nil)
       (unwind-protect
           (progn
             ;; Given point on a symbol in an added row, below an inserted blank row.
             (faltoo-git-test--select "value = helper()" nil)
             (search-forward "help")

             ;; When the definition is in this reviewed file.
             (xref-find-definitions (xref-backend-identifier-at-point (xref-find-backend)))
             ;; Then the source backend answered at the same spot, and review jumped
             ;; within itself; M-, comes back.
             (should (equal faltoo-git-test--asked '(4 12 "helper")))
             (should (eq (current-buffer) review))
             (should (= (point) (point-min)))
             (xref-go-back)
             (should (looking-at "er()"))

             ;; When it is in an unchanged tracked file.
             (setq faltoo-git-test--definition (cons other 3))
             (xref-find-definitions (xref-backend-identifier-at-point (xref-find-backend)))
             ;; Then that file opens as a read-only review, at the same line and column,
             ;; and joins the review set.
             (should faltoo-review-mode)
             (should buffer-read-only)
             (should (equal faltoo-review-source-file (file-truename other)))
             (should (looking-at "other()"))
             (should (member (file-truename other) faltoo-review-files))
             (xref-go-back)
             (should (eq (current-buffer) review))

             ;; When it is outside the repository, the file opens as usual.
             (setq faltoo-git-test--definition (cons outside 1))
             (xref-find-definitions (xref-backend-identifier-at-point (xref-find-backend)))
             (should (equal buffer-file-name outside))
             (xref-go-back))
         (when-let* ((buffer (get-buffer (faltoo-review-buffer-name other))))
           (kill-buffer buffer))
         (dolist (path (list other outside))
           (when-let* ((buffer (find-buffer-visiting path)))
             (kill-buffer buffer)))
         (delete-file outside)))

     ;; Deleted rows are not in the worktree, so they have nothing to ask about.
     (write-region "def helper():\n" nil file nil 'silent)
     (faltoo-vc-refresh)
     (faltoo-git-test--select "    pass" nil)
     (search-forward "pa")
     (should-error (xref-find-definitions (xref-backend-identifier-at-point (xref-find-backend)))
                   :type 'user-error))))

(ert-deftest faltoo-git-review-git-actions-run-hooks-and-refresh-once ()
  "Scenario: Hunk and file actions retain native hooks and refresh Magit only once."
  (dolist (scope '(hunk file))
    (faltoo-git-test--with-review
     "before\n" "after\n"
     (lambda (file)
       (let* ((refresh (symbol-function 'magit-refresh))
              (refreshes 0)
              before after
              (magit-before-change-functions (list (lambda (_files task) (push task before))))
              (magit-after-apply-functions (list (lambda (_files task) (push task after)))))
         (cl-letf (((symbol-function 'magit-refresh)
                    (lambda () (cl-incf refreshes) (funcall refresh))))
           (funcall (if (eq scope 'hunk) #'faltoo-stage-current-hunk #'faltoo-stage-current-file))
           (should (equal (magit-git-output "show" ":sample.txt") "after\n"))
           (should (= refreshes 1))
           (faltoo-git-test--select "after" t)
           (funcall (if (eq scope 'hunk) #'faltoo-unstage-current-hunk #'faltoo-unstage-current-file))
           (should (equal (magit-git-output "show" ":sample.txt") "before\n"))
           (should (= refreshes 2)))
         (should (equal before '(" before unstage" " before stage")))
         (should (equal after '(" after unstage" " after stage")))
         (faltoo-git-test--select "after" nil)
         (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string)) "after\n")))))))

(ert-deftest faltoo-git-review-shares-one-mode-free-backing-buffer ()
  "Scenario: Both Git states share one plain buffer, reused on refresh and killed with review."
  (faltoo-git-test--with-review
   "before\nafter\n" "before\nadded\nafter\n"
   (lambda (file)
     (faltoo-git-test--select "added" nil)
     (let* ((section (get-char-property (point) 'faltoo-review-hunk))
            (apply-patch (symbol-function 'magit-apply-patch))
            (buffer (marker-buffer (oref section start)))
            applied)
       (should (eq (buffer-local-value 'major-mode buffer) 'fundamental-mode))
       (should (eq (buffer-local-value 'buffer-undo-list buffer) t))
       (should (magit-section-match [hunk file unstaged] section))
       (cl-letf (((symbol-function 'magit-apply-patch)
                  (lambda (file args patch)
                    (should (eq file (oref section parent)))
                    (should (eq (current-buffer) buffer))
                    (setq applied t)
                    (funcall apply-patch file args patch))))
         (faltoo-stage-current-hunk))
       (should applied)
       ;; Both sides must coexist after editing a staged line.
       (write-region "before\nedited\nafter\n" nil file nil 'silent)
       (faltoo-review-refresh-buffer)
       (dolist (staged '(nil t))
         (faltoo-git-test--select (if staged "added" "edited") staged)
         (let ((section (get-char-property (point) 'faltoo-review-hunk)))
           (should (eq (marker-buffer (oref section start)) buffer))
           (should (magit-section-match (if staged [hunk file staged] [hunk file unstaged]) section))))
       (should-not (get-buffer-window buffer t))
       (kill-buffer (current-buffer))
       (should-not (buffer-live-p buffer))
       (with-current-buffer (find-buffer-visiting file) (revert-buffer t t))
       (switch-to-buffer (faltoo-review-buffer file))))))

(ert-deftest faltoo-git-review-maps-staged-lines-through-worktree-edits ()
  "Scenario: Deletions, multiple shifts, and overlaps keep both Git states and source coordinates."
  (pcase-dolist (`(,base ,index ,worktree ,expected)
                '(("head\nremove\ncontext\nold\nend\n"
                   "head\nremove\ncontext\nstaged\nend\n" "context\nstaged\nend\n"
                   ((delete nil "head" 1) (delete nil "remove" 1)
                    (delete t "old" 2) (insert t "staged" 2)))
                  ("a\nold\nz\n" "a\nstaged\nz\n" "first\na\nstaged\nmiddle\nz\nlast\n"
                   ((insert nil "first" 1) (delete t "old" 3) (insert t "staged" 3)
                    (insert nil "middle" 4) (insert nil "last" 6)))
                  ("old\n" "staged\n" "working\n"
                   ((delete t "old" 1) (insert t "staged" 1)
                    (delete nil "staged" 1) (insert nil "working" 1)))
                  ("a\nz\n" "a\nblock1\nblock2\nz\n" "a\nz\n"
                   ((insert t "block1" 2) (delete nil "block1" 2)
                    (insert t "block2" 2) (delete nil "block2" 2)))))
    (faltoo-git-test--with-review
     base index
     (lambda (file)
       (faltoo-stage-current-file)
       (write-region worktree nil file nil 'silent)
       (faltoo-review-refresh-buffer)
       (let (rows)
         (goto-char (point-min))
         (while (not (eobp))
           (let ((type (get-text-property (point) 'faltoo-review-line-type)))
             (unless (eq type 'context)
               ;; Inserting staged snapshots must not expand an existing red
               ;; overlay onto the blue row and give it two staging targets.
               (let* ((overlays (seq-filter (lambda (overlay)
                                             (overlay-get overlay 'faltoo-review-diff))
                                           (overlays-at (point))))
                      (section (overlay-get (car overlays) 'faltoo-review-hunk)))
                 (should (= (length overlays) 1))
                 (should (eq (get-text-property (point) 'faltoo-review-hunk-staged)
                             (magit-section-match [hunk file staged] section))))
               (push (list type (get-text-property (point) 'faltoo-review-hunk-staged)
                           (buffer-substring-no-properties (point) (line-end-position))
                           (get-text-property (point) 'faltoo-review-file-line)) rows)))
           (forward-line 1))
         (should (equal (nreverse rows) expected)))
       (should (equal (magit-git-output "show" ":sample.txt") index))))))

(ert-deftest faltoo-git-review-roundtrips-empty-files-and-missing-final-newlines ()
  "Scenario: Boundary rows remain selectable without treating diff metadata as code."
  (pcase-dolist (`(,base ,changed ,row)
                '(("" "added\n" "added")
                  ("gone\n" "" "gone")
                  ("before" "after" "after")
                  ("first\nlast" "first\n" "last")))
    (faltoo-git-test--with-review
     base changed
     (lambda (_file)
       (faltoo-git-test--select row nil)
       (should-not (string-match-p "No newline at end" (buffer-string)))
       (faltoo-stage-current-hunk)
       (should (equal (magit-git-output "show" ":sample.txt") changed))
       (faltoo-git-test--select row t)
       (faltoo-unstage-current-hunk)
       (should (equal (magit-git-output "show" ":sample.txt") base))))))

(ert-deftest faltoo-git-review-large-file-load-and-cached-navigation-stay-interactive ()
  "Scenario: A 20,000-line file uses real Git on load, not on cached navigation."
  (let* ((base (mapconcat (lambda (n) (format "line-%05d\n" n))
                         (number-sequence 1 20000) ""))
         (changed base))
    (dolist (n '(100 4000 8000 12000 16000 19900))
      (setq changed (string-replace (format "line-%05d" n)
                                    (format "EDIT-%05d" n) changed)))
    (faltoo-git-test--with-review
     base changed
     (lambda (file)
       (kill-buffer (current-buffer))
       (garbage-collect)
       (let* ((start (float-time))
              (buffer (faltoo-review-buffer file))
              (elapsed (- (float-time) start)))
         (should (< elapsed 0.3))
         (switch-to-buffer buffer)
         (should (eq buffer-undo-list t))
         (should (= (length faltoo-review-hunk-positions) 6))
         (let ((start (float-time)))
           (cl-letf (((symbol-function 'magit--insert-diff)
                      (lambda () (ert-fail "Cached navigation rebuilt the diff"))))
             (dotimes (_ 100) (should (eq (faltoo-review-buffer file) buffer))))
           (should (< (- (float-time) start) 0.1)))
         (message "Real Git review: load %.3fs; 100 cached visits %.3fs"
                  elapsed (- (float-time) start elapsed)))))))


(ert-deftest faltoo-git-review-R-rereads-the-unstaged-files-and-stays-put ()
  "Scenario: R picks up files changed since review began, on the same file."
  (faltoo-git-test--with-review
   "one\n" "one changed\n"
   (lambda (file)
     ;; The helper's temp paths are not canonical; review's own are.
     (setq faltoo-review-files (list (file-truename file)))
     (progn
       ;; Given a review of one file, and a new file written since.
       (should (string-match-p "Faltoo\\[1/1\\]" (eval (cadr header-line-format))))
       (write-region "new\n" nil (expand-file-name "new.txt") nil 'silent)
       ;; When pressing R.
       (execute-kbd-macro (kbd "R"))
       ;; Then the header counts both files, and review stays on this one.
       (should (string-match-p "Faltoo\\[[12]/2\\]" (eval (cadr header-line-format))))
       (when-let* ((buffer (get-buffer (faltoo-review-buffer-name (expand-file-name "new.txt")))))
         (kill-buffer buffer))))))

(ert-deftest faltoo-chat-aligns-markdown-tables-in-finished-answers ()
  "Scenario: Tables Claude writes unpadded line up once an answer is shown in full."
  (let ((table "| Field | Values |\n|---|---:|\n| Equity capital | 133 |\n| Tax | 7 |\n")
        (aligned (concat "| Field          | Values |\n"
                         "|----------------|-------:|\n"
                         "| Equity capital |    133 |\n"
                         "| Tax            |      7 |\n"))
        (fenced "```\n| a | bb |\n```\n"))
    ;; When an answer with a table, and one inside a code block, streams and finishes.
    (when-let* ((buffer (get-buffer (faltoo-chat-buffer-name-for default-directory))))
      (kill-buffer buffer))
    (faltoo-chat-start-stream "Assistant · answering")
    (faltoo-chat-append-stream (concat "Counts:\n\n" table "\n" fenced))
    (faltoo-chat-finish-stream)
    ;; Then the table lines up and the code block is left as written.
    (with-current-buffer (faltoo-chat-buffer-name-for default-directory)
      (should (string-match-p (regexp-quote aligned) (buffer-string)))
      (should (string-match-p (regexp-quote fenced) (buffer-string))))

    ;; When the same answer is reloaded from history, it lines up too.
    (with-current-buffer (faltoo-chat-render `(((role . "assistant") (text . ,(concat table "\n" fenced)))))
      (should (string-match-p (regexp-quote aligned) (buffer-string)))
      (should (string-match-p (regexp-quote fenced) (buffer-string))))))

(ert-deftest faltoo-git-review-highlights-the-words-changed-within-a-line ()
  "Scenario: Off by default, w marks the words changed within rewritten lines; new lines get none."
  (faltoo-git-test--with-review
   "def function(list: type): list\nkeep\n"
   "def function(List: type): List\nkeep\nbrand new line\n"
   (lambda (_file)
     (cl-flet ((refined (face)
                 (mapcar (lambda (overlay) (buffer-substring-no-properties (overlay-start overlay) (overlay-end overlay)))
                         (sort (seq-filter (lambda (overlay) (eq (overlay-get overlay 'face) face))
                                           (overlays-in (point-min) (point-max)))
                               (lambda (a b) (< (overlay-start a) (overlay-start b)))))))
       ;; Given the review opened without word marks.
       (should-not (or (refined 'diff-refine-removed) (refined 'diff-refine-added)))
       ;; When pressing w, the removed and added rows mark their changed words,
       ;; and the added-only line has nothing to compare with.
       (should (eq (keymap-lookup faltoo-review-mode-map "w") #'faltoo-review-toggle-word-marks))
       (faltoo-review-toggle-word-marks)
       (should (equal (refined 'diff-refine-removed) '("list" "list")))
       (should (equal (refined 'diff-refine-added) '("List" "List")))
       ;; When the review refreshes, the marks are not doubled.
       (faltoo-review-refresh-buffer)
       (should (equal (refined 'diff-refine-added) '("List" "List")))
       ;; When pressing w again, the marks go.
       (faltoo-review-toggle-word-marks)
       (should-not (or (refined 'diff-refine-removed) (refined 'diff-refine-added)))))))

(defun faltoo-git-test--with-two-repos (body)
  "Call BODY with same.txt in each of two real repos, both with an unstaged line."
  (let* ((top (file-name-as-directory (file-truename (make-temp-file "faltoo-two" t))))
         (files (mapcar (lambda (repo) (expand-file-name (concat repo "/same.txt") top)) '("main" "other")))
         (faltoo-review-files nil)
         (faltoo-comments (make-hash-table :test #'equal)))
    (unwind-protect
        (save-window-excursion
          (dolist (file files)
            (make-directory (file-name-directory file))
            (let ((default-directory (file-name-directory file)))
              (magit-call-git "init" "-q")
              (magit-call-git "config" "core.hooksPath" "/dev/null")
              (write-region "base\n" nil file nil 'silent)
              (magit-call-git "add" "same.txt")
              (magit-call-git "-c" "user.name=Test" "-c" "user.email=test@example.invalid" "commit" "-qm" "Base")
              (write-region (format "base\nadded in %s\n" (file-name-nondirectory (directory-file-name default-directory)))
                            nil file nil 'silent)))
          (apply body files))
      (dolist (buffer (buffer-list))
        ;; Killing a review kills its diff buffer, which may be later in the list.
        (when (and (buffer-live-p buffer)
                   (string-prefix-p top (buffer-local-value 'default-directory buffer)))
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer)))
      (delete-directory top t))))

(ert-deftest faltoo-git-reviews-of-two-repos-stay-open-side-by-side ()
  "Scenario: Each repo has its own review: starting, staging in, or stopping one leaves the other."
  (faltoo-git-test--with-two-repos
   (lambda (main other)
     (cl-flet ((review (file) (get-buffer (faltoo-review-buffer-name file)))
               (staged (file) (let ((default-directory (file-name-directory file)))
                                (magit-git-string "diff" "--cached" "--name-only"))))
       ;; Given reviews started in both repos, with a file of the same name.
       (dolist (file (list main other))
         (find-file file)
         (faltoo-review-unstaged))

       ;; Then both are open, each counting and cycling its own files.
       (dolist (file (list main other))
         (with-current-buffer (review file)
           (should (string-match-p "added in" (buffer-string)))
           (should (string-match-p "Faltoo\\[1/1\\]" (faltoo-review-lighter)))))
       (switch-to-buffer (review main))
       (faltoo-review-next-file)
       (should (eq (current-buffer) (review main)))

       ;; When staging in one repo, the other's index is untouched.
       (faltoo-stage-current-file)
       (should (equal (staged main) "same.txt"))
       (should-not (staged other))

       ;; When stopping one review, the other stays.
       (faltoo-review-stop)
       (should-not (review main))
       (should (review other))
       (should (equal faltoo-review-files (list other)))))))

(ert-deftest faltoo-git-review-of-a-linked-repo-comments-to-the-session ()
  "Scenario: Reviewing a linked repo diffs and stages there, and its comments join the session."
  (faltoo-git-test--with-two-repos
   (lambda (main other)
     (let ((faltoo-workspace-settings nil)
           (session (file-name-directory main)))
       (faltoo-set-workspace-setting (file-name-directory other) 'linked-to session)
       ;; Given a review of the linked repo.
       (find-file other)
       (faltoo-review-unstaged)
       (should (string-match-p "added in other" (buffer-string)))

       ;; When commenting on its added line.
       (goto-char (point-min))
       (forward-line 1)
       (cl-letf (((symbol-function 'faltoo-popup-show) #'ignore)
                 ((symbol-function 'faltoo-popup-close) #'ignore))
         (faltoo-comment)
         (with-current-buffer "*Faltoo Comment*"
           (goto-char (point-max))
           (insert "why?")
           (faltoo-comment-save)))

       ;; Then the session holds it, naming the file from the session's folder.
       (should (string-match-p "File name `\\.\\./other/same\\.txt`"
                               (faltoo-comments--prompt (faltoo-comments--list session))))

       ;; And stopping the review moves its highlight back to the source file.
       (faltoo-review-stop)
       (should (eq (overlay-buffer (faltoo-comment-overlay (car (faltoo-comments--list session))))
                   (find-buffer-visiting other)))

       ;; And staging works on the linked repo.
       (faltoo-review-unstaged)
       (faltoo-stage-current-file)
       (let ((default-directory (file-name-directory other)))
         (should (equal (magit-git-string "diff" "--cached" "--name-only") "same.txt")))))))

(ert-deftest faltoo-git-review-of-a-linked-session-covers-every-repo ()
  "Scenario: With a repo linked, one review holds both repos' files, wherever it is started."
  (faltoo-git-test--with-two-repos
   (lambda (main other)
     (let ((faltoo-workspace-settings nil)
           (session (file-name-directory main)))
       (faltoo-set-workspace-setting (file-name-directory other) 'linked-to session)
       ;; When starting review from the session's transcript.
       (switch-to-buffer (faltoo-chat-render nil session))
       (faltoo-review-unstaged)
       (set-buffer (window-buffer))
       ;; Then it opens on the session's file, and n and p move through both repos.
       (dolist (file (list main other main))
         (should (equal faltoo-review-source-file file))
         (should (string-match-p "/2\\]" (faltoo-review-lighter)))
         (faltoo-review-next-file))
       ;; And stopping it from either repo closes both.
       (faltoo-review-stop)
       (should-not faltoo-review-files)
       ;; When starting from the linked repo's file, it opens there.
       (find-file other)
       (faltoo-review-unstaged)
       (should (equal faltoo-review-source-file other))
       (should (= (length faltoo-review-files) 2))))))

;;; faltoo-review-git-test.el ends here
