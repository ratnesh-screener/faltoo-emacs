;;; faltoo-review-test.el --- Generated review buffers on synthetic diffs specs -*- lexical-binding: t; -*-

(require 'faltoo-test-helper
         (expand-file-name "faltoo-test-helper.el" (file-name-directory load-file-name)))

(ert-deftest faltoo-review-selection-prefixes-added-and-removed-lines ()
  "Scenario: Ask and comment snippets preserve visible diff meaning."
  (with-temp-buffer
    (insert "context
added
removed")
    (goto-char (point-min))
    (forward-line 1)
    (add-text-properties (line-beginning-position) (line-beginning-position 2)
                         '(faltoo-review-line-type insert))
    (forward-line 1)
    (add-text-properties (line-beginning-position) (line-end-position)
                         '(faltoo-review-line-type delete))
    (goto-char (point-min))
    (set-mark (point))
    (goto-char (point-max))
    (activate-mark)
    (should (equal (nth 4 (faltoo-current-line-range))
                   "context
+added
-removed"))))

(ert-deftest faltoo-review-prompt-groups-files-in-the-order-first-commented ()
  "Scenario: A file's comments stay together, files ordered by their first comment."
  (let ((prompt (faltoo-comments--prompt
                 (list (make-faltoo-comment :file "a.py" :start 3 :end 3 :code "x" :text "first")
                       (make-faltoo-comment :file "b.py" :start 0 :end 0 :code "" :text "second")
                       (make-faltoo-comment :file "a.py" :start 9 :end 9 :code "z" :text "third")))))
    (should (string-match-p
             (concat "\\`# Comments in code review\n\n## File name `a.py`\n\n### Line `3-3`"
                     "[^#]*first\n\n### Line `9-9`[^#]*third\n\n---\n\n"
                     "## File name `b.py`\n\n### File comment\n\nComment:\nsecond\\'")
             prompt))))

(ert-deftest faltoo-review-star-cycles-through-uses-of-the-symbol-at-point ()
  "Scenario: Like Vim's `*', review jumps to the symbol's next use and wraps."
  (should (eq (lookup-key faltoo-review-mode-map (kbd "*")) #'faltoo-review-next-symbol))
  (with-temp-buffer
    (insert "def get_filings():\n    pass\n\n"
            "def f():\n    filings = get_filings()\n\n"
            "def g():\n    Get_filings = get_filings_all()\n    filings = get_filings()\n")
    ;; Given point inside the definition's name.
    (goto-char (point-min))
    (search-forward "get_fil")
    ;; When pressing * repeatedly.
    ;; Then point visits the two calls, skipping `Get_filings' and
    ;; `get_filings_all', then wraps to the definition.
    (dolist (line '(5 9 1))
      (faltoo-review-next-symbol)
      (should (= (line-number-at-pos) line))
      (should (looking-at-p "get_filings()"))))
  ;; Off a symbol, it refuses.
  (with-temp-buffer
    (insert "  ")
    (goto-char (point-min))
    (should-error (faltoo-review-next-symbol) :type 'user-error)))

(ert-deftest faltoo-reload-restores-review-mode-bindings ()
  "Scenario: Reload reapplies review bindings to the existing keymap."
  (let ((refresh-binding (lookup-key faltoo-review-mode-map (kbd "R"))))
    (unwind-protect
        (progn
          (define-key faltoo-review-mode-map (kbd "R") nil)
          (define-key faltoo-review-mode-map (kbd "z") #'ignore)
          (load-file (expand-file-name "lisp/faltoo-review.el" faltoo-root))
          (should (eq (lookup-key faltoo-review-mode-map (kbd "R"))
                      #'faltoo-review-unstaged))
          (should-not (lookup-key faltoo-review-mode-map (kbd "z"))))
      (define-key faltoo-review-mode-map (kbd "R") refresh-binding)
      (define-key faltoo-review-mode-map (kbd "z") nil))))

(ert-deftest faltoo-review-from-transcript-opens-in-another-window ()
  "Scenario: Starting review from a transcript keeps the transcript visible."
  (let ((review-buffer (get-buffer-create "*Faltoo Review Test*"))
        displayed-buffer display-action switched-buffer)
    (unwind-protect
        (with-temp-buffer
          ;; Given the review command starts from a transcript buffer.
          (faltoo-chat-mode)
          (cl-letf (((symbol-function (quote faltoo-workspace)) (lambda () "/repo/"))
                    ((symbol-function 'faltoo-review--unstaged-files)
                     (lambda (_workspace) '("/repo/sample.py")))
                    ((symbol-function 'file-truename) #'identity)
                    ((symbol-function 'faltoo-review-buffer) (lambda (_file) review-buffer))
                    ((symbol-function 'pop-to-buffer)
                     (lambda (buffer &optional action &rest _args)
                       (setq displayed-buffer buffer
                             display-action action)))
                    ((symbol-function 'switch-to-buffer)
                     (lambda (buffer &rest _args) (setq switched-buffer buffer))))
            ;; When review starts.
            (faltoo-review-unstaged)))

      ;; Then it opens beside the transcript instead of replacing its window.
      (should (eq displayed-buffer review-buffer))
      (should (eq display-action #'display-buffer-pop-up-window))
      (should-not switched-buffer)
      (kill-buffer review-buffer))))

(ert-deftest faltoo-review-buffer-name-follows-the-reviewed-file-repository ()
  "Scenario: Review buffer identity does not depend on the currently selected repo."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (file _root)
     (let ((default-directory (file-name-as-directory (file-truename (make-temp-file "faltoo-other" t)))))
       (unwind-protect
           (should (equal (faltoo-review-buffer-name file)
                          "*Faltoo Review: sample.py*"))
         (delete-directory default-directory t))))))

(ert-deftest faltoo-review-buffer-renders-full-file-with-inline-deletions ()
  "Scenario: Review buffers show removed and added rows inside the complete file."
  (faltoo-test--with-temp-git-file
   '("new value" "unchanged")
   (lambda (file _root)
     ;; Given Git reports the first working-tree line as a replacement.
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_relative &optional cached)
                  (if cached ""
                    "@@ -1 +1 @@
-old value
+new value"))))

       ;; When Faltoo builds the generated review buffer.
       (let ((buf (faltoo-review-buffer file)))

         ;; Then it contains the full file with the removed row inserted.
         (with-current-buffer buf
           (should buffer-read-only)
           (should (equal (buffer-string) "old value
new value
unchanged"))
           (font-lock-ensure)
           (goto-char (point-min))
           (should (eq (get-text-property (point) 'faltoo-review-line-type) 'delete))
           (should (equal
                    (overlay-get
                     (cl-find-if (lambda (overlay)
                                   (overlay-get overlay 'faltoo-review-diff))
                                 (overlays-at (point)))
                     'face)
                    (faltoo-review--line-background-face 'delete nil)))
           (forward-line 1)
           (should (eq (get-text-property (point) 'faltoo-review-line-type) 'insert))
           (should (equal
                    (overlay-get
                     (cl-find-if (lambda (overlay)
                                   (overlay-get overlay 'faltoo-review-diff))
                                 (overlays-at (point)))
                     'face)
                    (faltoo-review--line-background-face 'insert nil)))))))))

(ert-deftest faltoo-review-shows-binary-paths-and-inline-images-without-opening-source ()
  "Scenario: Non-text files never become raw-byte review or source buffers."
  (pcase-dolist (`(,name ,bytes ,image)
                  `(("document.pdf" "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n" nil)
                    ("data.bin" ,(unibyte-string 0 1 2 255 0 1) nil)
                    ("pixel.png" ,(base64-decode-string
                                   "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC") t)))
    (let* ((root (file-name-as-directory (file-truename (make-temp-file "faltoo-binary" t))))
           (default-directory root)
           (file (expand-file-name name root))
           review)
      (unwind-protect
          (progn
            (make-directory (expand-file-name ".git" root))
            (let ((coding-system-for-write 'no-conversion))
              (write-region bytes nil file nil 'silent))
            ;; Opening and refreshing must not visit the source or request a diff.
            (cl-letf (((symbol-function 'find-file-noselect)
                       (lambda (&rest _) (ert-fail "Visited binary source")))
                      ((symbol-function 'faltoo-review--diff-sections)
                       (lambda (&rest _) (ert-fail "Diffed a non-text file"))))
              (setq review (faltoo-review-buffer file))
              (with-current-buffer review
                (dotimes (_ 2)
                  (should buffer-read-only)
                  (should (string-match-p (regexp-quote file) (buffer-string)))
                  (should-not (string-match-p (regexp-quote bytes) (buffer-string)))
                  (should-not faltoo-review-hunk-positions)
                  (let* ((pos (text-property-not-all (point-min) (point-max) 'display nil))
                         (display (and pos (get-text-property pos 'display))))
                    (should (eq (eq (car-safe display) 'image) image))
                    (when image (should (equal (plist-get (cdr display) :file) (file-truename file)))))
                  (faltoo-review-refresh-buffer)))))
        (when (buffer-live-p review) (kill-buffer review))
        (delete-directory root t)))))

(ert-deftest faltoo-review-keeps-structured-and-unicode-text-in-the-diff-path ()
  "Scenario: Content detection does not exclude code, JSON, XML or empty files."
  (dolist (text '("" "print('hello')\n" "Hello नमस्ते\n"
                  "{\"items\": [1, 2, 3]}\n" "<?xml version=\"1.0\"?><root/>\n"))
    (let ((file (make-temp-file "faltoo-content")))
      (unwind-protect
          (progn
            (write-region text nil file nil 'silent)
            (should (eq (faltoo-review--file-type file) 'text)))
        (delete-file file)))))

(ert-deftest faltoo-review-buffer-includes-already-staged-hunks ()
  "Scenario: Review buffers show staged hunks after unstaged line shifts."
  (faltoo-test--with-temp-git-file
   '("unstaged insertion" "context" "staged value")
   (lambda (file _root)
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_relative &optional cached)
                  (if cached
                      "@@ -2 +2 @@
-old staged
+staged value"
                    "@@ -0,0 +1 @@
+unstaged insertion"))))
       (with-current-buffer (faltoo-review-buffer file)
         (should (equal (buffer-string)
                        "unstaged insertion
context
old staged
staged value"))
         (goto-char (point-min))
         (should-not (get-text-property (point) 'faltoo-review-hunk-staged))
         (forward-line 2)
         (should (get-text-property (point) 'faltoo-review-hunk-staged))
         (forward-line 1)
         (should (get-text-property (point) 'faltoo-review-hunk-staged)))))))

(ert-deftest faltoo-review-buffer-keeps-staged-snapshot-before-later-edits ()
  "Scenario: A partially staged line shows both staged and working snapshots."
  (faltoo-test--with-temp-git-file
   '("working")
   (lambda (file _root)
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_relative &optional cached)
                  (if cached
                      "@@ -1 +1 @@
-old
+staged"
                    "@@ -1 +1 @@
-staged
+working"))))
       (with-current-buffer (faltoo-review-buffer file)
         (should (equal (buffer-string) "old
staged
staged
working"))
         (goto-char (point-min))
         (should (get-text-property (point) 'faltoo-review-hunk-staged))
         (forward-line 1)
         (should (get-text-property (point) 'faltoo-review-hunk-staged))
         (forward-line 1)
         (should-not (get-text-property (point) 'faltoo-review-hunk-staged)))))))

(ert-deftest faltoo-review-diff-background-preserves-source-syntax-faces ()
  "Scenario: Git line backgrounds do not replace source syntax highlighting."
  (faltoo-test--with-temp-git-file
   '("def new_value():" "    return 1")
   (lambda (file _root)
     (let ((original-face-background (symbol-function 'face-background)))
       (cl-letf (((symbol-function 'faltoo-test--patch)
                  (lambda (_relative &optional cached)
                    (if cached ""
                      "@@ -1 +1 @@
-def old_value():
+def new_value():")))
                 ((symbol-function 'face-background)
                  (lambda (face &rest args)
                    (pcase face
                      ('magit-diff-added-highlight "#246824")
                      ('magit-diff-removed "#654321")
                      (_ (apply original-face-background face args))))))
         (with-current-buffer (faltoo-review-buffer file)
           (font-lock-ensure)
           (goto-char (point-min))
           (forward-line 1)
           (should (eq (get-text-property (point) 'face)
                       'font-lock-keyword-face))
           (let* ((overlay (cl-find-if
                            (lambda (candidate)
                              (overlay-get candidate 'faltoo-review-diff))
                            (overlays-at (point))))
                  (face (overlay-get overlay 'face)))
             (should (equal face '(:background "#246824" :extend t)))
             (should-not (plist-member face :foreground))
             (should (< (overlay-get overlay 'priority) 0)))))))))

(ert-deftest faltoo-review-html-lines-show-theme-aware-diff-backgrounds ()
  "Scenario: HTML syntax faces retain visible Git line backgrounds."
  (faltoo-test--with-temp-git-file
   '("<div class=\"new\">new</div>")
   (lambda (file _root)
     (let ((original-face-background (symbol-function 'face-background)))
       (cl-letf (((symbol-function 'faltoo-test--patch)
                  (lambda (_relative &optional cached)
                    (if cached ""
                      "@@ -1 +1 @@
-<div class=\"old\">old</div>
+<div class=\"new\">new</div>")))
                 ((symbol-function 'face-background)
                  (lambda (face &rest args)
                    (pcase face
                      ('magit-diff-added-highlight "#336633")
                      ('magit-diff-removed "#552222")
                      (_ (apply original-face-background face args))))))
         (with-current-buffer (faltoo-review-buffer file)
           (font-lock-ensure)
           (goto-char (point-min))
           (let ((removed (cl-find-if
                           (lambda (overlay) (overlay-get overlay 'faltoo-review-diff))
                           (overlays-at (point)))))
             (should (equal (overlay-get removed 'face)
                            '(:background "#552222" :extend t))))
           (forward-line 1)
           (let ((added (cl-find-if
                         (lambda (overlay) (overlay-get overlay 'faltoo-review-diff))
                         (overlays-at (point)))))
             (should (equal (overlay-get added 'face)
                            '(:background "#336633" :extend t)))
             (should (< (overlay-get added 'priority) 0)))
           (forward-char 1)
           (should (eq (get-text-property (point) 'face)
                       'font-lock-function-name-face))))))
   "sample.html"))

(ert-deftest faltoo-review-buffer-places-end-of-file-deletions-after-current-lines ()
  "Scenario: A removed final line appears at the end of the full-file review."
  (faltoo-test--with-temp-git-file
   '("one" "two")
   (lambda (file _root)
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_relative &optional cached)
                  (if cached "" "@@ -3 +2,0 @@
-old three"))))
       (with-current-buffer (faltoo-review-buffer file)
         (should (equal (buffer-string) "one
two
old three
"))
         (goto-char (point-min))
         (forward-line 2)
         (should (eq (get-text-property (point) 'faltoo-review-line-type) 'delete)))))))

(ert-deftest faltoo-review-buffer-reuses-rendered-file-until-refresh ()
  "Scenario: Returning to a reviewed file does not regenerate its buffer."
  (faltoo-test--with-temp-git-file
   '("one" "two")
   (lambda (file _root)
     (let ((patch-calls 0))
       (cl-letf (((symbol-function 'faltoo-test--patch)
                  (lambda (&rest _args)
                    (cl-incf patch-calls)
                    "")))
         ;; Given the file already has a generated review buffer.
         (let ((first (faltoo-review-buffer file)))
           (with-current-buffer first (forward-line 1))

           ;; When the same file is opened again.
           (let ((second (faltoo-review-buffer file)))

             ;; Then Faltoo reuses it without reading Git or resetting point.
             (should (eq second first))
             (should (= patch-calls 2))
             (with-current-buffer second
               (should (= (line-number-at-pos) 2))))))))))

(ert-deftest faltoo-review-buffer-uses-source-file-for-comment-identity ()
  "Scenario: Generated and ordinary source buffers share one file comment list."
  (faltoo-test--with-temp-git-file
   '("changed")
   (lambda (file _root)
     ;; Given a generated review buffer represents the source file.
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_relative &optional cached)
                  (if cached "" "@@ -1 +1 @@
-old
+changed"))))
       (let ((buf (faltoo-review-buffer file)))

         ;; Then file identity remains the real source path for comment lookup.
         (with-current-buffer buf
           (should (equal (faltoo-current-file) (file-truename file)))))))))

(ert-deftest faltoo-comments-save-with-review-selection-ending-at-eof ()
  "Scenario: EOF review comments do not break review or transcript saves."
  (dolist (deleted '(nil t))
    (faltoo-test--with-temp-git-file
     '("changed" "")
     (lambda (file root)
       (let ((faltoo-comments (make-hash-table :test #'equal)))
         (cl-letf (((symbol-function 'faltoo-test--patch)
                    (lambda (_file &optional cached)
                      (cond (cached "")
                            (deleted "@@ -1 +1 @@\n-old\n+changed")
                            (t "@@ -0,0 +1 @@\n+changed"))))
                   ((symbol-function 'faltoo-popup-show) #'ignore)
                   ((symbol-function 'faltoo-popup-close) #'ignore))
           (let ((review (faltoo-review-buffer file)))
             (unwind-protect
                 (progn
                   ;; Given added text selected through the trailing empty line.
                   (with-current-buffer review
                     (goto-char (point-min))
                     (when deleted (forward-line 1))
                     (set-mark (point))
                     (goto-char (point-max))
                     (activate-mark)
                     (faltoo-comment))
                   ;; When saving it, EOF must map back into the review buffer.
                   (with-current-buffer "*Faltoo Comment*"
                     (insert "Review EOF")
                     (faltoo-comment-save))
                   (let ((comment (car (faltoo-comments--list root))))
                     (should (= (faltoo-comment-end comment) 2))
                     (should (= (overlay-end (faltoo-comment-overlay comment))
                                (with-current-buffer review (point-max))))
                     ;; Then saving another comment in the transcript also works.
                     (with-temp-buffer
                       (faltoo-chat-mode)
                       (setq-local faltoo-buffer-workspace root)
                       (insert "An answer")
                       (faltoo-comment)
                       (with-current-buffer "*Faltoo Comment*"
                         (insert "Transcript question")
                         (faltoo-comment-save))
                       (should (= (faltoo-comments-count root) 2))
                       (should (overlay-buffer (faltoo-comment-overlay comment))))))
               (kill-buffer review)))))))))

(ert-deftest faltoo-review-comments-survive-generated-buffer-session ()
  "Scenario: Review comments remain attached to the source file after review stops."
  (faltoo-test--with-temp-git-file
   '("changed" "unchanged")
   (lambda (file root)
     ;; Given a generated review buffer contains a replacement row.
     (setq faltoo-comments (make-hash-table :test #'equal)
           faltoo-review-files (list (file-truename file)))
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_relative &optional cached)
                  (if cached "" "@@ -1 +1 @@
-old
+changed"))))
       (let ((review (faltoo-review-buffer file)))
        (switch-to-buffer review)
        (goto-char (point-min))
        (forward-line 1)

        ;; When a comment is saved on the added row and review is stopped.
        (faltoo-test--without-popup-display
         (lambda ()
           (faltoo-comment)
           (with-current-buffer "*Faltoo Comment*"
             (goto-char (point-max))
             (insert "keep this comment")
             (faltoo-comment-save))))
        (let ((comment (car (faltoo-comments--list root))))
          (should (equal (faltoo-comment-path comment) (file-truename file)))
          (should (= (faltoo-comment-start comment) 1))
          (faltoo-review-stop)

          ;; Then the same workspace queue and source-file highlight remain.
          (should (eq comment (car (faltoo-comments--list root))))
          (should (eq (faltoo-comment-source-buffer comment) (get-file-buffer file)))
          (should (overlay-buffer (faltoo-comment-overlay comment)))))))))

(ert-deftest faltoo-review-cycles-removed-added-and-full-views ()
  "Scenario: Review view cycling hides only the opposite diff rows."
  (faltoo-test--with-temp-git-file
   '("context" "changed")
   (lambda (file _root)
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_file &optional cached)
                  (if cached "" "@@ -2 +2 @@\n-old\n+changed"))))
       (let ((review (faltoo-review-buffer file)))
         (unwind-protect
             (with-current-buffer review
               ;; Given the full file with interleaved removed/added rows.
               (should (eq (key-binding (kbd "o")) #'faltoo-review-cycle-view))
               (let ((text (buffer-string)))
                 (pcase-dolist (`(,removed-hidden ,added-hidden)
                                '((nil t) (t nil) (nil nil)))
                   ;; When cycling, only display visibility changes.
                   (faltoo-review-cycle-view)
                   (should (equal text (buffer-string)))
                   (should buffer-read-only)
                   (dotimes (refresh 2)
                     (when (= refresh 1) (faltoo-review-refresh-buffer))
                     ;; Then context stays visible, even after refresh.
                     (goto-char (point-min))
                     (should-not (invisible-p (point)))
                     (forward-line 1)
                     (should (eq (not (null (invisible-p (point)))) removed-hidden))
                     (forward-line 1)
                     (should (eq (not (null (invisible-p (point)))) added-hidden))))))
           (kill-buffer review)))))))

(ert-deftest faltoo-review-mode-keybindings-use-plain-keys-in-read-only-review-buffers ()
  "Scenario: Generated review buffers use direct single-key commands."
  (should (eq (lookup-key faltoo-review-mode-map (kbd "a")) #'faltoo-ask))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "c")) #'faltoo-comment))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "d")) #'faltoo-delete-current-comment))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "]")) #'faltoo-next-change))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "g")) #'beginning-of-buffer))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "G")) #'end-of-buffer))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "n")) #'faltoo-review-next-file))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "p")) #'faltoo-review-prev-file))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "N")) #'faltoo-next-comment))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "P")) #'faltoo-prev-comment))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "s")) #'faltoo-stage-current-hunk))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "u")) #'faltoo-unstage-current-hunk))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "S")) #'faltoo-stage-current-file))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "U")) #'faltoo-unstage-current-file))
  (should-not (commandp (lookup-key faltoo-review-mode-map (kbd "C-c f d")))))

(ert-deftest faltoo-review-refresh-bindings-separate-current-and-all-buffers ()
  "Scenario: Review mode exposes separate current-file and all-buffer refresh commands."
  (should (eq (lookup-key faltoo-review-mode-map (kbd "r")) #'faltoo-vc-refresh))
  (should (eq (lookup-key faltoo-review-mode-map (kbd "R")) #'faltoo-review-unstaged)))

(ert-deftest faltoo-review-refresh-command-rebuilds-the-intended-review-buffers ()
  "Scenario: Lowercase refresh rebuilds one buffer and uppercase refresh rebuilds all."
  (pcase-dolist (`(,command ,expected)
                  '((faltoo-vc-refresh ("*Faltoo Review: first.py*"))
                    (faltoo-review-refresh-all
                     ("*Faltoo Review: first.py*" "*Faltoo Review: second.py*"))))
    (let ((first (get-buffer-create "*Faltoo Review: first.py*"))
          (second (get-buffer-create "*Faltoo Review: second.py*"))
          (faltoo-review-files '("/repo/first.py" "/repo/second.py"))
          refreshed)
      (unwind-protect
          (cl-letf (((symbol-function 'faltoo-review-buffer-name)
                     (lambda (file) (format "*Faltoo Review: %s*" (file-name-nondirectory file))))
                    ((symbol-function 'faltoo-review-refresh-buffer)
                     (lambda () (push (buffer-name) refreshed)))
                    ((symbol-function 'magit-refresh) #'ignore)
                    ((symbol-function 'faltoo-comments-refresh) #'ignore))
            (with-current-buffer first
              (funcall command))
            (should (equal (sort refreshed #'string<) expected)))
        (kill-buffer first)
        (kill-buffer second)))))

(ert-deftest faltoo-review-refresh-preserves-visible-reader-positions ()
  "Scenario: Both refresh commands preserve review positions, clamping shorter files."
  (dolist (command '(faltoo-vc-refresh faltoo-review-refresh-all))
    (dolist (shorten '(nil t))
      (faltoo-test--with-temp-git-file
       (make-list 100 "some source code")
       (lambda (file root)
         (let ((faltoo-review-files (list file))
               (faltoo-review-workspace root))
           (cl-letf (((symbol-function 'faltoo-test--patch) (lambda (&rest _) ""))
                     ((symbol-function 'magit-refresh) #'ignore))
             (let ((review (faltoo-review-buffer file)))
               (unwind-protect
                   (save-window-excursion
                     ;; Given two views of the same review at different offsets.
                     (delete-other-windows)
                     (switch-to-buffer review)
                     (let* ((first (selected-window))
                            (second (split-window-right))
                            (positions (list (list first 341 256)
                                             (list second 681 596))))
                       (dolist (state positions)
                         (set-window-point (nth 0 state) (nth 1 state))
                         (set-window-start (nth 0 state) (nth 2 state)))
                       (when shorten (write-region "short\n" nil file nil 'silent))
                       ;; When refreshing the file or the whole review set.
                       (funcall command)
                       ;; Then each view retains its offsets within the new bounds.
                       (dolist (state positions)
                         (should (= (window-point (nth 0 state))
                                    (min (nth 1 state) (point-max))))
                         (should (= (window-start (nth 0 state))
                                    (min (nth 2 state) (point-max)))))))
                 (kill-buffer review))))))))))

(ert-deftest faltoo-review-unstaged-closes-the-old-workspace-review-set ()
  "Scenario: Starting review elsewhere preserves comments owned by the old workspace."
  (let* ((old-file "/old/old.py")
         (new-file "/new/new.py")
         (old-buffer (get-buffer-create "*Faltoo Review: old.py*"))
         (new-buffer (get-buffer-create "*Faltoo Review: new.py*"))
         (source-buffer (get-buffer-create "old.py"))
         (comment (make-faltoo-comment :path old-file :source-buffer old-buffer))
         (faltoo-review-files (list old-file))
         (faltoo-review-workspace "/old/")
         comment-workspaces)
    (unwind-protect
        (cl-letf (((symbol-function (quote faltoo-workspace)) (lambda () "/new/"))
                  ((symbol-function 'faltoo-review--unstaged-files) (lambda (_workspace) (list new-file)))
                  ((symbol-function 'file-truename) #'identity)
                  ((symbol-function 'faltoo-review-buffer-name)
                   (lambda (file) (format "*Faltoo Review: %s*" (file-name-nondirectory file))))
                  ((symbol-function 'faltoo-comments--list)
                   (lambda (workspace)
                     (push workspace comment-workspaces)
                     (and (equal workspace "/old/") (list comment))))
                  ((symbol-function 'faltoo-comments--delete-overlays) #'ignore)
                  ((symbol-function 'faltoo-comments-refresh) #'ignore)
                  ((symbol-function 'find-file-noselect) (lambda (_file) source-buffer))
                  ((symbol-function 'faltoo-review-refresh-all) #'ignore)
                  ((symbol-function 'faltoo-review-buffer) (lambda (_file) new-buffer))
                  ((symbol-function 'switch-to-buffer) #'ignore)
                  ((symbol-function 'message) #'ignore))
          (with-temp-buffer
            (faltoo-review-unstaged))
          (should-not (buffer-live-p old-buffer))
          (should (member "/old/" comment-workspaces))
          (should (eq (faltoo-comment-source-buffer comment) source-buffer)))
      (when (buffer-live-p old-buffer) (kill-buffer old-buffer))
      (kill-buffer new-buffer)
      (kill-buffer source-buffer))))

(ert-deftest faltoo-review-unstaged-refreshes-loaded-review-buffers ()
  "Scenario: Starting review again refreshes every loaded buffer in its new review set."
  (let ((review-buffer (get-buffer-create "*Faltoo Review Test*")) refreshed)
    (unwind-protect
        (cl-letf (((symbol-function (quote faltoo-workspace)) (lambda () "/repo/"))
                  ((symbol-function 'faltoo-review--unstaged-files)
                   (lambda (_workspace) '("/repo/sample.py")))
                  ((symbol-function 'file-truename) #'identity)
                  ((symbol-function 'faltoo-review-refresh-all) (lambda () (setq refreshed t)))
                  ((symbol-function 'faltoo-review-buffer) (lambda (_file) review-buffer))
                  ((symbol-function 'switch-to-buffer) #'ignore)
                  ((symbol-function 'message) #'ignore))
          (with-temp-buffer
            (faltoo-review-unstaged))
          (should refreshed))
      (kill-buffer review-buffer))))

(ert-deftest faltoo-review-staged-background-mutes-the-theme-blue ()
  "Scenario: Staged rows use a subdued version of the theme's blue background."
  (cl-letf (((symbol-function 'color-darken-name)
             (lambda (color percent)
               (should (equal color "#224466"))
               (should (= percent 40))
               "#16293d")))
    (should (equal (faltoo-review--line-background-face 'insert t)
                   '(:background "#16293d" :extend t)))))

(ert-deftest faltoo-review-change-navigation-wraps-between-hunks ()
  "Scenario: Change navigation moves between generated hunks and wraps at edges."
  (faltoo-test--with-temp-git-file
   '("first" "context" "second" "context")
   (lambda (file _root)
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_relative &optional cached)
                  (if cached ""
                    "@@ -1 +1 @@
-old first
+first
@@ -3 +3 @@
-old second
+second"))))
       (with-current-buffer (faltoo-review-buffer file)
         (goto-char (point-min))
         (faltoo-next-change)
         (should (= (line-number-at-pos) 4))
         (faltoo-next-change)
         (should (= (line-number-at-pos) 1))
         (faltoo-prev-change)
         (should (= (line-number-at-pos) 4))
         (cl-letf (((symbol-function 'recenter) #'ignore))
           (faltoo-show-change)
           (should (= (line-number-at-pos) 4))))))))

(ert-deftest faltoo-review-buffer-is-read-only-and-shows-file-index ()
  "Scenario: Generated review buffers are read-only and identify their review position."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (file _root)
     (setq faltoo-review-files (list (file-truename file)))
     (cl-letf (((symbol-function 'faltoo-test--patch) (lambda (&rest _args) "")))
       (with-current-buffer (faltoo-review-buffer file)
         (should faltoo-review-mode)
         (should buffer-read-only)
         (should (string-match-p "Faltoo.*1/1" (eval (cadr header-line-format)))))))))

(ert-deftest faltoo-review-stop-closes-generated-buffer-and-restores-source ()
  "Scenario: Stopping review closes generated UI without changing the source buffer."
  (faltoo-test--with-temp-git-file
   '("one")
   (lambda (file _root)
     (setq faltoo-review-files (list (file-truename file)))
     (cl-letf (((symbol-function 'faltoo-test--patch) (lambda (&rest _args) "")))
       (let ((review (faltoo-review-buffer file)))
         (switch-to-buffer review)
         (faltoo-review-stop)
         (should-not (buffer-live-p review))
         (should (equal buffer-file-name file))
         (should-not buffer-read-only))))))

(ert-deftest faltoo-source-and-review-comments-share-one-file-queue ()
  "Scenario: A source comment is reused when editing the same line in review."
  (faltoo-test--with-temp-git-file
   '("changed")
   (lambda (file root)
     (setq faltoo-comments (make-hash-table :test #'equal)
           faltoo-review-files (list (file-truename file)))
     (faltoo-test--without-popup-display
      (lambda ()
        (faltoo-comment)
        (with-current-buffer "*Faltoo Comment*"
          (goto-char (point-max))
          (insert "source note")
          (faltoo-comment-save))))
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_relative &optional cached)
                  (if cached "" "@@ -1 +1 @@\n-old\n+changed"))))
       (let ((review (faltoo-review-buffer file)))
         (with-current-buffer review
           (let ((overlay (faltoo-comment-overlay (car (faltoo-comments--list root)))))
             (should (= (line-number-at-pos (overlay-start overlay)) 2)))
           (goto-char (point-min))
           (forward-line 1)
           (faltoo-test--without-popup-display
            (lambda ()
              (faltoo-comment)
              (with-current-buffer "*Faltoo Comment*"
                (should (string-match-p "source note" (buffer-string)))))))
         (should (= (faltoo-comments-count root) 1)))))))

(ert-deftest faltoo-review-comments-distinguish-consecutive-deleted-rows ()
  "Scenario: Consecutive deleted rows can hold separate pending comments."
  (faltoo-test--with-temp-git-file
   '("survivor")
   (lambda (file root)
     (setq faltoo-comments (make-hash-table :test #'equal)
           faltoo-review-files (list (file-truename file)))
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_relative &optional cached)
                  (if cached "" "@@ -1,2 +0,0 @@
-old one
-old two"))))
       (with-current-buffer (faltoo-review-buffer file)
         (dotimes (index 2)
           (goto-char (point-min))
           (forward-line index)
           (faltoo-test--without-popup-display
            (lambda ()
              (faltoo-comment)
              (with-current-buffer "*Faltoo Comment*"
                (goto-char (point-max))
                (insert (format "deleted note %d" index))
                (faltoo-comment-save)))))
         (should (= (faltoo-comments-count root) 2)))))))

(ert-deftest faltoo-review-comment-payload-keeps-diff-and-source-line-numbers ()
  "Scenario: Generated review comments submit both visible and source line coordinates."
  (faltoo-test--with-temp-git-file
   '("changed")
   (lambda (file root)
     (setq faltoo-comments (make-hash-table :test #'equal)
           faltoo-review-files (list (file-truename file)))
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_relative &optional cached)
                  (if cached "" "@@ -1 +1 @@
-old
+changed"))))
       (with-current-buffer (faltoo-review-buffer file)
         (goto-char (point-min))
         (forward-line 1)
         (faltoo-test--without-popup-display
          (lambda ()
            (faltoo-comment)
            (with-current-buffer "*Faltoo Comment*"
              (goto-char (point-max))
              (insert "coordinate note")
              (faltoo-comment-save))))
         ;; Then the prompt names the source line, not the generated row.
         (should (string-match-p "### Line `1-1`"
                                 (faltoo-comments--prompt (faltoo-comments--list root)))))))))

(ert-deftest faltoo-review-comment-can-be-deleted-from-its-generated-row ()
  "Scenario: Comment deletion works at the highlighted generated review row."
  (faltoo-test--with-temp-git-file
   '("changed")
   (lambda (file root)
     (setq faltoo-comments (make-hash-table :test #'equal)
           faltoo-review-files (list (file-truename file)))
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_relative &optional cached)
                  (if cached "" "@@ -1 +1 @@
-old
+changed"))))
       (with-current-buffer (faltoo-review-buffer file)
         (goto-char (point-min))
         (forward-line 1)
         (faltoo-test--without-popup-display
          (lambda ()
            (faltoo-comment)
            (with-current-buffer "*Faltoo Comment*"
              (goto-char (point-max))
              (insert "remove me")
              (faltoo-comment-save))))
         (faltoo-delete-current-comment)
         (should (= (faltoo-comments-count root) 0)))))))

(ert-deftest faltoo-review-comment-highlight-follows-the-selected-generated-row ()
  "Scenario: A comment on an added row highlights that row rather than its deleted neighbour."
  (faltoo-test--with-temp-git-file
   '("changed")
   (lambda (file root)
     (setq faltoo-comments (make-hash-table :test #'equal)
           faltoo-review-files (list (file-truename file)))
     (cl-letf (((symbol-function 'faltoo-test--patch)
                (lambda (_relative &optional cached)
                  (if cached "" "@@ -1 +1 @@\n-old\n+changed"))))
       (let ((review (faltoo-review-buffer file)))
         (with-current-buffer review
           (goto-char (point-min))
           (forward-line 1)
           (faltoo-test--without-popup-display
            (lambda ()
              (faltoo-comment)
              (with-current-buffer "*Faltoo Comment*"
                (goto-char (point-max))
                (insert "added row note")
                (faltoo-comment-save))))
           (let ((overlay (faltoo-comment-overlay (car (faltoo-comments--list root)))))
             (should (= (line-number-at-pos (overlay-start overlay)) 2)))))))))

(ert-deftest faltoo-reload-workspace-buffers-refreshes-related-comments-without-regenerating-reviews ()
  "Scenario: Request completion refreshes related comments without rebuilding review buffers."
  (let (comment-workspace review-refreshed)
    ;; Given comment and review refresh callbacks are loaded.
    (cl-letf (((symbol-function 'faltoo-comments-refresh)
               (lambda (&optional workspace) (setq comment-workspace workspace)))
              ((symbol-function 'faltoo-vc-refresh)
               (lambda () (setq review-refreshed t))))

      ;; When workspace buffers reload after a request.
      (faltoo-reload-workspace-buffers default-directory)

      ;; Then only comments from that workspace refresh; review buffers stay unchanged.
      (should (equal comment-workspace default-directory))
      (should-not review-refreshed))))

;;; faltoo-review-test.el ends here
