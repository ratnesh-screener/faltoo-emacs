;;; faltoo-review.el --- Full-file Git review buffers for Faltoo -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'eieio)
(require 'color)
(require 'image)
(require 'xref)
(require 'magit)
(require 'faltoo-core)
(require 'faltoo-comments)
(require 'faltoo-ask)

(declare-function magit-apply-patch "magit-apply")
(declare-function lsp "lsp-mode")
(declare-function lsp-feature? "lsp-mode")
(defvar lsp--buffer-deferred)
(declare-function magit-apply--adjust-hunk-new-starts "magit-apply")
(defvar magit-root-section)

(defvar-local faltoo-review-source-file nil)
(defvar-local faltoo-review-repo nil
  "The Git root this review buffer's file belongs to.")
(defvar-local faltoo-review-file-type 'text
  "Either text, an Emacs image type, or nil for a path-only binary review.")
(defvar-local faltoo-review-eof-line nil
  "Source line of the trailing empty EOF row, which has no text properties.")
(defvar-local faltoo-review-hunk-positions nil)
(defvar-local faltoo-review-hidden-type nil
  "Diff row type hidden in this review buffer, or nil for the full view.")

(defvar faltoo-review-word-marks nil
  "Non-nil to mark the words changed within rewritten lines.
Off by default: they are wanted now and then, and off, a refresh also skips
the `diff' run per hunk that finds them.")

(defvar-local faltoo-review-diff-buffer nil
  "Plain backing buffer for this file's staged and unstaged Magit sections.")

(defun faltoo-review--kill-diff ()
  "Release the backing buffer owned by this review."
  (kill-buffer faltoo-review-diff-buffer)
  (setq faltoo-review-diff-buffer nil))

(defun faltoo-review--diff-sections ()
  "Refresh and return this file's unstaged and staged Magit section groups."
  (let ((file faltoo-review-source-file)
        (repo faltoo-review-repo))
    (unless faltoo-review-diff-buffer
      (setq faltoo-review-diff-buffer (generate-new-buffer " *Faltoo diff*"))
      (add-hook 'kill-buffer-hook #'faltoo-review--kill-diff nil t))
    (with-current-buffer faltoo-review-diff-buffer
      (setq default-directory repo)
      (setq-local magit-buffer-diff-args '("-U3" "--no-ext-diff")
                  magit-buffer-diff-files (list (file-relative-name file repo)))
      (erase-buffer)
      (remove-overlays)
      (magit-insert-section (diffbuf)
        (magit-insert-unstaged-changes)
        (magit-insert-staged-changes))
      ;; Mark the words changed within rewritten lines, as Magit does.
      (let ((magit-diff-refine-hunk (and faltoo-review-word-marks 'all)))
        (magit-diff-update-hunk-refinement))
      (set-buffer-modified-p nil)
      (oref magit-root-section children))))

(defvar faltoo-review-mode-map (make-sparse-keymap))

(setcdr faltoo-review-mode-map nil)
(dolist (binding '(("a" . faltoo-ask)
                   ("l" . faltoo-show-last-response)
                   ("c" . faltoo-comment)
                   ("C" . faltoo-file-comment)
                   ("s" . faltoo-stage-current-hunk)
                   ("h" . faltoo-chat)
                   ("o" . faltoo-review-cycle-view)
                   ("w" . faltoo-review-toggle-word-marks)
                   ("r" . faltoo-vc-refresh)
                   ("R" . faltoo-review-unstaged)
                   ("u" . faltoo-unstage-current-hunk)
                   ("x" . faltoo-review-stop)
                   ("g" . beginning-of-buffer)
                   ("G" . end-of-buffer)
                   ("D" . faltoo-magit-diff-current-file)
                   ("d" . faltoo-delete-current-comment)
                   ("m" . faltoo-comments-summary)
                   ("]" . faltoo-next-change)
                   ("[" . faltoo-prev-change)
                   ("=" . faltoo-show-change)
                   ("*" . faltoo-review-next-symbol)
                   ("n" . faltoo-review-next-file)
                   ("p" . faltoo-review-prev-file)
                   ("N" . faltoo-next-comment)
                   ("P" . faltoo-prev-comment)
                   ("S" . faltoo-stage-current-file)
                   ("U" . faltoo-unstage-current-file)))
  (keymap-set faltoo-review-mode-map (car binding) (cdr binding)))

(defun faltoo-review-next-symbol ()
  "Jump to the next use of the symbol at point, wrapping, like Vim's `*'."
  (interactive)
  (let ((regexp (concat "\\_<" (regexp-quote (or (thing-at-point 'symbol t)
                                                 (user-error "No symbol at point")))
                        "\\_>"))
        (case-fold-search nil))
    (goto-char (cdr (bounds-of-thing-at-point 'symbol)))
    ;; After the last use, continue from the top.
    (unless (re-search-forward regexp nil t)
      (goto-char (point-min))
      (re-search-forward regexp))
    (goto-char (match-beginning 0))))

(defun faltoo-review-cycle-view ()
  "Cycle full, removed-only, and added-only views, retaining unchanged context."
  (interactive)
  (setq faltoo-review-hidden-type
        (pcase faltoo-review-hidden-type ('insert 'delete) ('delete nil) (_ 'insert)))
  (dolist (overlay (overlays-in (point-min) (point-max)))
    (when (overlay-get overlay 'faltoo-review-diff)
      (overlay-put overlay 'invisible
                   (eq faltoo-review-hidden-type
                       (get-text-property (overlay-start overlay) 'faltoo-review-line-type)))))
  (message "Faltoo review: %s"
           (pcase faltoo-review-hidden-type ('insert "removed") ('delete "added") (_ "full"))))

(defun faltoo-review-toggle-word-marks ()
  "Turn the marks on changed words on or off, in every review buffer."
  (interactive)
  (setq faltoo-review-word-marks (not faltoo-review-word-marks))
  (faltoo-review-refresh-all faltoo-review-files)
  (message "Faltoo review: word marks %s" (if faltoo-review-word-marks "on" "off")))

(defun faltoo-review-header-line ()
  "Return visible review header text."
  (concat " Faltoo Review " (faltoo-review-lighter)
          "  ·  a ask  ·  c comment  ·  x stop"))

(define-minor-mode faltoo-review-mode
  "Minor mode for generated Faltoo review buffers."
  :lighter (:eval (faltoo-review-lighter))
  :keymap faltoo-review-mode-map
  (setq buffer-read-only faltoo-review-mode
        header-line-format (and faltoo-review-mode '(:eval (faltoo-review-header-line))))
  (if faltoo-review-mode
      (add-hook 'xref-backend-functions #'faltoo-review--xref-backend nil t)
    (remove-hook 'xref-backend-functions #'faltoo-review--xref-backend t)))

(defun faltoo-review--xref-backend ()
  "Answer xref in review buffers by asking the source buffer."
  'faltoo-review)

(cl-defmethod xref-backend-identifier-at-point ((_backend (eql faltoo-review)))
  (when-let* ((symbol (thing-at-point 'symbol t)))
    ;; Worktree rows keep their text, so line and column carry over to the source.
    (if (eq (get-text-property (point) 'faltoo-review-line-type) 'delete)
        symbol
      (propertize symbol 'faltoo-review-position
                  (cons (get-text-property (point) 'faltoo-review-file-line)
                        (current-column))))))

(cl-defmethod xref-backend-identifier-completion-table ((_backend (eql faltoo-review)))
  nil)

(defun faltoo-review--source-xref (identifier method)
  "Call xref METHOD in the source buffer where IDENTIFIER sits in the worktree."
  (let ((position (or (get-text-property 0 'faltoo-review-position identifier)
                      (user-error "Only symbols on worktree lines can be looked up"))))
    (with-current-buffer (find-file-noselect faltoo-review-source-file)
      ;; lsp-deferred waits for a window, which this hidden buffer never gets.
      (when (and (bound-and-true-p lsp--buffer-deferred)
                 (not (bound-and-true-p lsp-mode)))
        (lsp)
        (with-timeout (10 (user-error "LSP is still starting; try again"))
          (while (not (lsp-feature? "textDocument/definition"))
            (accept-process-output nil 0.05))))
      (save-excursion
        (goto-char (point-min))
        (forward-line (1- (car position)))
        (move-to-column (cdr position))
        (let ((backend (xref-find-backend)))
          (funcall method backend (xref-backend-identifier-at-point backend)))))))

(defun faltoo-review--review-xref (xref)
  "Point XREF at its row in a review buffer when its file is in the repository.
Unchanged files open as review buffers too and join the review set."
  (let* ((marker (xref-location-marker (xref-item-location xref)))
         (file (buffer-file-name (marker-buffer marker))))
    ;; Library code outside the repository keeps its normal location.
    (if (not (and file (or (member (file-truename file) faltoo-review-files)
                           (magit-file-tracked-p file))))
        xref
      (let ((line (with-current-buffer (marker-buffer marker) (line-number-at-pos marker)))
            (column (with-current-buffer (marker-buffer marker)
                      (save-excursion (goto-char marker) (current-column))))
            (buffer (faltoo-review-buffer file)))
        (add-to-list 'faltoo-review-files (file-truename file) t)
        (with-current-buffer buffer
          (save-excursion
            (goto-char (or (faltoo-comments--review-line-position line) (point-max)))
            (move-to-column column)
            (xref-make (xref-item-summary xref) (xref-make-buffer-location buffer (point)))))))))

(cl-defmethod xref-backend-definitions ((_backend (eql faltoo-review)) identifier)
  (mapcar #'faltoo-review--review-xref
          (faltoo-review--source-xref identifier #'xref-backend-definitions)))

(cl-defmethod xref-backend-references ((_backend (eql faltoo-review)) identifier)
  (faltoo-review--source-xref identifier #'xref-backend-references))

(defun faltoo-review-buffer-name (file)
  "Return the generated review buffer name for FILE, led by its repository's name."
  (format "*Faltoo Review: %s*"
          (file-relative-name file (file-name-parent-directory (locate-dominating-file file ".git")))))

(defun faltoo-review--repo ()
  "Return the current buffer's Git root, without a disk search in review buffers."
  (or faltoo-review-repo (faltoo-git-root)))

(defun faltoo-review--repos ()
  "Return the repositories reviewed together: a session's own and its linked ones."
  (let ((workspace (faltoo-linked-workspace (faltoo-review--repo))))
    (cons workspace (faltoo-linked-repos workspace))))

(defun faltoo-review--files ()
  "Return the files in the current buffer's review."
  (let ((repos (faltoo-review--repos)))
    (seq-filter (lambda (file) (seq-some (lambda (repo) (string-prefix-p repo file)) repos))
                faltoo-review-files)))

(defun faltoo-review-file-index (file)
  "Return FILE's zero-based index in the current buffer's review."
  (cl-position (file-truename file) (faltoo-review--files) :test #'string=))

(defun faltoo-review-lighter ()
  "Return mode-line lighter for `faltoo-review-mode'."
  (let ((index (and faltoo-review-source-file
                    (faltoo-review-file-index faltoo-review-source-file))))
    (if index
        (format " Faltoo[%d/%d]" (1+ index) (length (faltoo-review--files)))
      " Faltoo")))

(defun faltoo-review--line-background-face (type staged)
  "Return the theme-aware background face for a review line."
  (let ((background
         (face-background
          (if staged
              'magit-diff-file-heading-selection
            (if (eq type 'delete)
                'magit-diff-removed
              'magit-diff-added-highlight))
          nil t)))
    (list :background (if staged (color-darken-name background 40) background)
          :extend t)))

(defun faltoo-review--file-type (file)
  "Classify FILE by content before opening it in a source buffer."
  (let ((mime (with-temp-buffer
                (call-process "file" nil t nil "--brief" "--mime-type" "--" file)
                (string-trim (buffer-string)))))
    (cond ((string-prefix-p "image/" mime) (image-type-from-file-header file))
          ((or (string-prefix-p "text/" mime)
               (member mime '("application/json" "application/xml"
                              "application/javascript" "application/x-empty" "inode/x-empty"))
               (string-suffix-p "+json" mime)
               (string-suffix-p "+xml" mime))
           'text))))

(defun faltoo-review-refresh-buffer ()
  "Refresh review contents, preserving reader offsets within the new bounds."
  (buffer-disable-undo)
  (let ((position (point))
        (windows (mapcar (lambda (window)
                           (list window (window-point window) (window-start window)))
                         (get-buffer-window-list (current-buffer) nil t))))
    (if (eq faltoo-review-file-type 'text)
        ;; Reported as one change. A redraw makes one or more per line, and modes
        ;; like web-mode re-color the text at each, which took seconds.
        (combine-change-calls (point-min) (point-max)
          (faltoo-review--refresh-text-buffer))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert faltoo-review-source-file "\n")
        (when (and faltoo-review-file-type
                   (image-type-available-p faltoo-review-file-type))
          (clear-image-cache faltoo-review-source-file)
          (insert-image (create-image faltoo-review-source-file faltoo-review-file-type)))
        (set-buffer-modified-p nil)))
    (goto-char (min position (point-max)))
    (pcase-dolist (`(,window ,point ,start) windows)
      (set-window-point window (min point (point-max)))
      (set-window-start window (min start (point-max))))))

(defun faltoo-review--render-diff (group positions)
  "Render GROUP against new-side POSITIONS and return old-side positions.
Each position pairs an insertion-following marker with a canonical source line.
The unstaged pass maps worktree to index; the staged pass uses that same map."
  (let ((line 1)
        (staged (eq (oref group type) 'staged))
        (sections (cl-loop for file in (oref group children)
                           append (oref file children)))
        previous)
    (dolist (section sections)
      (pcase-let* ((`(,start ,count) (oref section to-range))
                   (rows (with-current-buffer (marker-buffer (oref section start))
                           (split-string (buffer-substring-no-properties
                                          (oref section content) (oref section end)) "\n" t)))
                   (row-start (oref section content))
                   (block-start t))
        (dotimes (_ (- (if (zerop count) (1+ start) start) line))
          (push (pop positions) previous)
          (cl-incf line))
        (dolist (row rows)
          (pcase (aref row 0)
            (?\s (push (pop positions) previous) (cl-incf line) (setq block-start t))
            ((or ?+ ?-)
             (goto-char (caar positions))
             ;; Keep a blue snapshot when a staged addition was later deleted.
             (let* ((type (if (= (aref row 0) ?+) 'insert 'delete))
                    (source-line (cdar positions))
                    (insert-row (or (eq type 'delete)
                                    (and staged (eq (get-text-property
                                                     (point) 'faltoo-review-line-type)
                                                    'delete)))))
               (when (and insert-row (not (bolp))) (insert "\n"))
               (let ((beg (point)))
                 (if insert-row (insert (substring row 1) "\n") (forward-line 1))
                 (add-text-properties
                  beg (point) (list 'faltoo-review-line-type type
                                    'faltoo-review-file-line source-line
                                    'faltoo-review-hunk-staged staged
                                    'rear-nonsticky t))
                 (let ((overlay (make-overlay beg (point) nil t)))
                   (overlay-put overlay 'face (faltoo-review--line-background-face type staged))
                   (overlay-put overlay 'invisible (eq type faltoo-review-hidden-type))
                   (overlay-put overlay 'priority -100)
                   (overlay-put overlay 'faltoo-review-diff t)
                   (overlay-put overlay 'faltoo-review-hunk section)
                   (overlay-put overlay 'faltoo-review-diff-row row-start))
                 ;; Copy Magit's word marks for this row; its text starts after the +/-.
                 (dolist (fine (with-current-buffer faltoo-review-diff-buffer
                                 (overlays-in row-start (+ row-start (length row)))))
                   ;; Refinement also leaves a faceless overlay over each whole row.
                   (when (and (eq (overlay-get fine 'diff-mode) 'fine) (overlay-get fine 'face))
                     (let ((overlay (make-overlay
                                     (+ beg (max 0 (- (overlay-start fine) row-start 1)))
                                     (+ beg (- (min (overlay-end fine) (+ row-start (length row)))
                                               row-start 1)))))
                       (overlay-put overlay 'face (overlay-get fine 'face))
                       (overlay-put overlay 'faltoo-review-refine t))))
                 (when block-start
                   (push (copy-marker beg t) faltoo-review-hunk-positions)
                   (setq block-start nil))
                 (if (eq type 'delete)
                     (push (cons (copy-marker beg t) source-line) previous)
                   (pop positions)
                   (cl-incf line))))))
          (cl-incf row-start (1+ (length row))))))
    (nconc (nreverse previous) positions)))

(defun faltoo-review--refresh-text-buffer ()
  "Regenerate the full file using the same Magit sections used for staging."
  ;; Reuse Magit's repository queries across both sides of this refresh.
  (let* ((magit--refresh-cache (list (cons 0 0)))
         (groups (faltoo-review--diff-sections))
         (inhibit-read-only t)
         (line 1)
         positions)
    (remove-overlays (point-min) (point-max) 'faltoo-review-diff t)
    (remove-overlays (point-min) (point-max) 'faltoo-review-refine t)
    (erase-buffer)
    (insert-file-contents faltoo-review-source-file)
    (goto-char (point-max))
    (setq faltoo-review-eof-line (and (bolp) (line-number-at-pos))
          faltoo-review-hunk-positions nil)
    (goto-char (point-min))
    (while (< (point) (point-max))
      (let ((start (point)))
        (push (cons (copy-marker start t) line) positions)
        (forward-line 1)
        (add-text-properties start (point)
                             (list 'faltoo-review-line-type 'context
                                   'faltoo-review-file-line line 'rear-nonsticky t)))
      (cl-incf line))
    ;; The sentinel anchors deletions at EOF, including empty files.
    (push (cons (copy-marker (point-max) t) (max 1 (1- line))) positions)
    (setq positions (nreverse positions))
    (dolist (group groups)
      (setq positions (faltoo-review--render-diff group positions)))
    (setq faltoo-review-hunk-positions
          (sort (mapcar #'marker-position faltoo-review-hunk-positions) #'<))
    (set-buffer-modified-p nil)))

(defun faltoo-review--attach-comments (file buffer)
  "Attach pending comments for FILE to generated review BUFFER."
  (dolist (comment (faltoo-comments--list (faltoo-workspace)))
    (when (and (string= file (faltoo-comment-path comment))
               (not (eq buffer (faltoo-comment-source-buffer comment))))
      (faltoo-comments--delete-overlays (list comment))
      (setf (faltoo-comment-source-buffer comment) buffer)
      (with-current-buffer buffer
        (faltoo-comments--mark comment)))))

(defun faltoo-review-buffer (file)
  "Return the generated full-file review buffer for FILE."
  (let* ((file (file-truename file))
         (name (faltoo-review-buffer-name file))
         (buf (get-buffer name)))
    (unless (and buf (equal (buffer-local-value 'faltoo-review-source-file buf) file))
      (when buf (kill-buffer buf))
      (let* ((type (faltoo-review--file-type file))
             (mode (if (eq type 'text)
                       (buffer-local-value 'major-mode (find-file-noselect file))
                     #'fundamental-mode)))
        (setq buf (get-buffer-create name))
        (with-current-buffer buf
          (funcall mode)
          (setq default-directory (file-name-directory file)
                faltoo-review-repo (faltoo-git-root)
                faltoo-review-source-file file
                faltoo-review-file-type type)
          (faltoo-review-refresh-buffer)
          (faltoo-review-mode 1))))
    (faltoo-review--attach-comments file buf)
    buf))

(defun faltoo-review--close-files (files workspace)
  "Close generated review buffers for FILES while preserving WORKSPACE comments."
  (dolist (comment (faltoo-comments--list workspace))
    (when (member (faltoo-comment-path comment) files)
      (faltoo-comments--delete-overlays (list comment))
      (setf (faltoo-comment-source-buffer comment)
            (find-file-noselect (faltoo-comment-path comment)))))
  (dolist (file files)
    (when-let* ((buffer (get-buffer (faltoo-review-buffer-name file))))
      (kill-buffer buffer))))

(defun faltoo-review--unstaged-files (repo)
  "Return REPO's changed and untracked files, as Magit lists them."
  (let ((default-directory repo))
    (unless (magit-toplevel)
      (user-error "Not inside a Git repository"))
    ;; Deleted files have nothing to show.
    (seq-filter #'file-regular-p
                (mapcar (lambda (file) (file-truename (expand-file-name file)))
                        (delete-dups (append (magit-unstaged-files) (magit-untracked-files)))))))

(defun faltoo-review-unstaged ()
  "Review the unstaged files of the session's repositories, or re-read them.
Reviews of other sessions' repositories stay as they are."
  (interactive)
  (let* ((workspace (faltoo-workspace))
         ;; From a review buffer (e.g. R), stay on its file while it is unstaged.
         (current faltoo-review-source-file)
         (old-files (faltoo-review--files))
         (new-files (mapcan #'faltoo-review--unstaged-files (faltoo-review--repos)))
         (removed-files (cl-set-difference old-files new-files :test #'string=)))
    (setq faltoo-review-files
          (append (cl-set-difference faltoo-review-files old-files :test #'string=) new-files))
    (when removed-files
      (faltoo-review--close-files removed-files workspace)
      (faltoo-comments-refresh workspace))
    (unless new-files
      (user-error "No unstaged files"))
    (faltoo-review-refresh-all new-files)
    (let* ((repo (faltoo-review--repo))
           (buffer (faltoo-review-buffer
                    (or (car (member current new-files))
                        (seq-find (lambda (file) (string-prefix-p repo file)) new-files)
                        (car new-files)))))
      (if (derived-mode-p 'faltoo-chat-mode)
          (pop-to-buffer buffer #'display-buffer-pop-up-window)
        (switch-to-buffer buffer)))
    (message "Faltoo reviewing %d unstaged file(s)" (length new-files))))

(defun faltoo-review--switch (delta)
  (let ((files (or (faltoo-review--files)
                   (user-error "No Faltoo review files"))))
    (switch-to-buffer
     (faltoo-review-buffer
      ;; From outside the review set, start at its first file.
      (nth (mod (+ (or (and faltoo-review-source-file
                            (faltoo-review-file-index faltoo-review-source-file))
                       (- delta))
                   delta)
                (length files))
           files)))))

(defun faltoo-review-next-file ()
  "Visit next Faltoo review file."
  (interactive)
  (faltoo-review--switch 1))

(defun faltoo-review-prev-file ()
  "Visit previous Faltoo review file."
  (interactive)
  (faltoo-review--switch -1))

(defun faltoo-review-stop ()
  "Stop the current review: close its buffers, keep pending comments."
  (interactive)
  (let ((source (and faltoo-review-source-file (find-file-noselect faltoo-review-source-file)))
        (workspace (faltoo-workspace))
        (files (faltoo-review--files)))
    (setq faltoo-review-files (cl-set-difference faltoo-review-files files :test #'string=))
    (faltoo-review--close-files files workspace)
    (when source
      (switch-to-buffer source))
    (faltoo-comments-refresh workspace)
    (message "Faltoo review stopped")))

(defun faltoo-vc-refresh ()
  "Regenerate the current review buffer and refresh Magit."
  (interactive)
  (faltoo-review-refresh-buffer)
  (magit-refresh)
  (faltoo-comments-refresh (faltoo-workspace))
  (force-mode-line-update t))

(defun faltoo-review-refresh-all (files)
  "Regenerate the review buffers already open for FILES."
  (dolist (file files)
    (when-let* ((buf (get-buffer (faltoo-review-buffer-name file))))
      (with-current-buffer buf
        (faltoo-review-refresh-buffer))))
  (magit-refresh)
  ;; FILES can span workspaces, and rendering dropped their highlights.
  (faltoo-comments-refresh))

(defun faltoo-review--apply-hunks (reverse)
  "Apply the change block at point or the selected rows, unstaging when REVERSE.
Magit builds region patches from the full hunks, so context stays intact."
  (let* ((range (and (use-region-p) (faltoo-current-line-range)))
         (overlays (if range
                       (overlays-in (car range) (min (point-max) (1+ (cadr range))))
                     (overlays-at (point))))
         (rows (cl-loop for overlay in overlays
                        for section = (overlay-get overlay 'faltoo-review-hunk)
                        when (and section
                                  (magit-section-match
                                   (if reverse [hunk file staged] [hunk file unstaged])
                                   section))
                        collect (cons section (overlay-get overlay 'faltoo-review-diff-row))))
         (sections (sort (delete-dups (mapcar #'car rows))
                         (lambda (a b) (< (oref a start) (oref b start)))))
         (args (cons "--cached" (and reverse '("--reverse")))))
    (unless sections (user-error "No %s change selected" (if reverse "staged" "unstaged")))
    (with-current-buffer faltoo-review-diff-buffer
      (let ((this-command (if reverse 'magit-unstage 'magit-stage))
            patches)
        (dolist (section sections)
          (let* ((starts (sort (cl-loop for (row-section . start) in rows
                                        when (eq row-section section) collect start)
                               #'<))
                 (beg (car starts)))
            ;; Without a region, widen to the whole contiguous change block.
            (goto-char beg)
            (unless range
              (while (progn (forward-line -1) (looking-at-p "[-+\\]"))
                (setq beg (point))))
            (goto-char (car (last starts)))
            (forward-line 1)
            (while (looking-at-p (if range "\\\\" "[-+\\]"))
              (forward-line 1))
            (set-mark beg)
            (goto-char (line-end-position 0))
            (push (magit-diff-hunk-region-patch section args) patches)))
        (magit-apply-patch (oref (car sections) parent) args
                           (concat (magit-diff-file-header (car sections))
                                   (string-join (magit-apply--adjust-hunk-new-starts
                                                 (nreverse patches)))))))
    (faltoo-review-refresh-buffer)
    (faltoo-comments-refresh (faltoo-workspace))
    (deactivate-mark)))

(defun faltoo-stage-current-hunk ()
  "Stage the change block at point or the rows in the active region."
  (interactive)
  (faltoo-review--apply-hunks nil))

(defun faltoo-unstage-current-hunk ()
  "Unstage the change block at point or the rows in the active region."
  (interactive)
  (faltoo-review--apply-hunks t))

(defun faltoo-review--apply-file (apply verb)
  "Run Magit's APPLY on the reviewed file, then report VERB."
  (let ((file (faltoo-current-file)))
    (funcall apply (list file))
    (faltoo-review-refresh-buffer)
    (faltoo-comments-refresh (faltoo-workspace))
    (message "%s %s" verb (faltoo-relative-file file))))

(defun faltoo-stage-current-file ()
  "Stage the reviewed source file through Magit."
  (interactive)
  (faltoo-review--apply-file #'magit-stage-files "Staged"))

(defun faltoo-unstage-current-file ()
  "Unstage the reviewed source file through Magit."
  (interactive)
  (faltoo-review--apply-file #'magit-unstage-files "Unstaged"))

(defun faltoo-review--move-change (direction)
  "Move to the next changed hunk in DIRECTION, wrapping at the buffer edge."
  (let ((origin (line-beginning-position)))
    (unless faltoo-review-hunk-positions (user-error "No Git changes"))
    (goto-char
     (if (> direction 0)
         (or (cl-find-if (lambda (pos) (> pos origin)) faltoo-review-hunk-positions)
             (car faltoo-review-hunk-positions))
       (or (car (last (cl-remove-if-not
                       (lambda (pos) (< pos origin)) faltoo-review-hunk-positions)))
           (car (last faltoo-review-hunk-positions)))))))

(defun faltoo-next-change ()
  "Jump to the next changed hunk."
  (interactive)
  (faltoo-review--move-change 1))

(defun faltoo-prev-change ()
  "Jump to the previous changed hunk."
  (interactive)
  (faltoo-review--move-change -1))

(defun faltoo-show-change ()
  "Recenter the current changed hunk."
  (interactive)
  (unless (get-char-property (point) 'faltoo-review-hunk)
    (faltoo-next-change))
  (recenter))

(defun faltoo-magit-status ()
  "Open Magit status for the current repository."
  (interactive)
  (magit-status-setup-buffer (faltoo-review--repo)))

(defun faltoo-magit-diff-current-file ()
  "Open Magit diff for the reviewed source file."
  (interactive)
  (magit-diff-working-tree nil (list "--" (faltoo-current-file))))


(provide 'faltoo-review)
;;; faltoo-review.el ends here
