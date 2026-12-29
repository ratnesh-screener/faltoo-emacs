;;; faltoo-ui-test.el --- Popups and Markdown specs -*- lexical-binding: t; -*-

(require 'faltoo-test-helper
         (expand-file-name "faltoo-test-helper.el" (file-name-directory load-file-name)))

(ert-deftest faltoo-popup-read-hands-trimmed-text-to-its-callback ()
  "Scenario: The reusable input popup submits trimmed text, refuses empty text, and cancels."
  (let (shown submitted closed)
    (cl-letf (((symbol-function 'faltoo-popup-show) (lambda (buffer &rest _) (setq shown buffer)))
              ((symbol-function 'faltoo-popup-close) (lambda () (setq closed t))))
      ;; Given an input popup for a workspace.
      (faltoo-popup-read "Steer" "/tmp/repo/" (lambda (text) (push text submitted)))
      (with-current-buffer shown
        (should (eq major-mode 'faltoo-input-mode))
        (should (equal default-directory "/tmp/repo/"))
        (should (string-match-p "# Steer" (buffer-string)))
        (should (eq (keymap-lookup (current-local-map) "C-c C-c") #'faltoo-input-submit))
        (should (eq (keymap-lookup (current-local-map) "C-c C-k") #'faltoo-popup-close))

        ;; When submitting nothing, it is refused and stays open.
        (should-error (faltoo-input-submit) :type 'user-error)
        (should-not closed)

        ;; When submitting text, the popup closes and the callback gets it trimmed.
        (goto-char (point-max))
        (insert "  use the helper \n")
        (faltoo-input-submit))
      (should closed)
      (should (equal submitted '("use the helper")))

      ;; Given a caller allows empty text, an empty submit still calls back.
      (faltoo-popup-read "Compact" "/tmp/repo/" (lambda (text) (push text submitted)) t)
      (with-current-buffer shown (faltoo-input-submit))
      (should (equal submitted '("" "use the helper"))))))

(ert-deftest faltoo-markdown-modes-enable-pretty-rendering ()
  "Scenario: Transcript and popup buffers hide Markdown noise where possible."
  ;; Given a transcript and popup buffer are created.
  (let ((chat (faltoo-chat-render nil))
        (popup (faltoo-popup-buffer "*Faltoo Pretty Markdown Test*" #'faltoo-popup-mode)))

    ;; Then both use markdown-mode with local pretty-rendering settings enabled and active.
    (dolist (buf (list chat popup))
      (with-current-buffer buf
        (should (derived-mode-p 'markdown-mode))
        (should markdown-hide-markup)
        (should markdown-hide-urls)
        (should markdown-fontify-code-blocks-natively)
        (should markdown-fontify-whole-heading-line)
        (should markdown-header-scaling)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert "See [faltoo-ui.el](file:///tmp/faltoo-ui.el#L1), **bold**, `code`.\n\n```elisp\n(setq x 1)\n```\n"))
        (font-lock-mode 1)
        (font-lock-ensure)
        (cl-flet ((shown (text) (save-excursion
                                  (goto-char (point-min))
                                  (search-forward text)
                                  (let ((start (match-beginning 0)))
                                    (and (not (invisible-p start)) (not (get-text-property start 'composition)))))))
          ;; A link's long target folds into one character; its text stays.
          (should-not (shown "file://"))
          (should (shown "faltoo-ui.el"))
          ;; Other markup stays as written: fences, backticks, emphasis.
          (should (shown "```elisp"))
          (should (shown "`code`"))
          (should (shown "**bold**")))))))

(ert-deftest faltoo-markdown-modes-remap-heading-and-quote-faces-without-resizing-text ()
  "Scenario: Pretty Markdown keeps heading sizes from fighting the user's theme."
  ;; Given a transcript buffer is rendered.
  (let ((buf (faltoo-chat-render nil)))

    ;; Then headings and blockquotes have local pretty Markdown face remaps,
    ;; while inline/fenced code and heading size keep the user's markdown-mode styling.
    (with-current-buffer buf
      (let ((heading-face (assoc 'markdown-header-face-1 face-remapping-alist)))
        (should heading-face)
        (should-not (plist-member (cdr heading-face) :height)))
      (should (assoc 'markdown-blockquote-face face-remapping-alist))
      (should-not (assoc 'markdown-code-face face-remapping-alist))
      (should-not (assoc 'markdown-pre-face face-remapping-alist)))))

(ert-deftest faltoo-popup-and-transcript-stream-the-same-layout ()
  "Scenario: Answers and quoted blocks lay out alike in popups and the transcript."
  (let ((expected (concat "Looking.\n\n> Bash: ls\n> Read: a.py\n\nDone.\n\n"
                          "> Error: boom\n"))
        (popup (get-buffer-create "*Faltoo Test Stream*")))
    (unwind-protect
        (progn
          ;; Given a popup and a transcript whose streams just started.
          (with-current-buffer popup (erase-buffer) (insert "## Assistant\n\n"))
          (faltoo-popup-start-stream popup)
          (faltoo-test--kill-chat-buffer)
          (faltoo-chat-start-stream "Assistant · answering")
          ;; When the same events stream into both.
          (pcase-dolist (`(,block ,text) '((nil "Looking.") (t "Bash: ls") (t "Read: a.py")
                                          (nil "Done.") (t "Error: boom")))
            (if block
                (progn (faltoo-popup-append-stream-block popup text 'faltoo-chat-tool-face)
                       (faltoo-chat-append-stream-block text 'faltoo-chat-tool-face))
              (faltoo-popup-append-stream popup text)
              (faltoo-chat-append-stream text)))
          ;; Then both show it identically after their heading.
          (with-current-buffer popup
            (should (equal (buffer-string) (concat "## Assistant\n\n" expected))))
          (with-current-buffer (faltoo-test--chat-buffer-name)
            (should (string-suffix-p (concat "· answering\n\n" expected) (buffer-string)))))
      (kill-buffer popup))))

(ert-deftest faltoo-popup-stream-block-face-uses-priority-overlay ()
  "Scenario: A live popup block's face wins over Markdown quote styling."
  (let ((buf (faltoo-popup-buffer "*Faltoo Popup Hook Face Test*" #'faltoo-popup-mode)))
    (unwind-protect
        (progn
          ;; Given an error block is appended to a live popup stream.
          (faltoo-popup-append-stream-block buf "Error body" 'faltoo-chat-error-face)

          ;; Then the block has a high-priority face overlay, not only a text property.
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "Error body")
            (let ((hook-overlay (cl-find-if
                                 (lambda (overlay)
                                   (eq (overlay-get overlay 'face) 'faltoo-chat-error-face))
                                 (overlays-at (point)))))
              (should hook-overlay)
              (should (> (overlay-get hook-overlay 'priority) 0)))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest faltoo-popup-mode-uses-markdown-mode-for-popup-styling ()
  "Scenario: Faltoo posframes use Markdown mode styling."
  (with-current-buffer (faltoo-popup-buffer "*Faltoo Markdown Popup Test*" #'faltoo-popup-mode)
    ;; Then popups inherit the the user's Markdown styling.
    (should (derived-mode-p 'markdown-mode))))

(ert-deftest faltoo-all-popup-types-share-markdown-popup-base ()
  "Scenario: Ask, comment, and response popups share Markdown popup styling."
  ;; Given each popup type has a mode.
  (dolist (mode '(faltoo-popup-mode faltoo-ask-mode faltoo-comment-mode))

    ;; Then each one derives from the same Markdown popup base.
    (with-current-buffer (faltoo-popup-buffer (format "*Faltoo %s Test*" mode) mode)
      (should (derived-mode-p 'faltoo-popup-mode))
      (should (derived-mode-p 'markdown-mode)))))

(ert-deftest faltoo-popup-sections-are-compact-markdown-blocks ()
  "Scenario: A section's rule and heading are adjacent, apart from text before and after."
  (pcase-dolist (`(,before ,after ,expected)
                  '(("" "" "---\n## Question\n\n")
                    ("typed prompt" "" "typed prompt\n\n---\n## Question\n\n")
                    ("" "typed prompt" "---\n## Question\n\ntyped prompt")))
    (with-temp-buffer
      (insert before)
      (faltoo-compose-insert-section "Question")
      (insert after)
      (should (equal (buffer-string) expected)))))

(ert-deftest faltoo-popup-stream-preserves-reader-position ()
  "Scenario: Streaming popup text does not drag the reader to the bottom."
  (let ((buf (faltoo-popup-buffer "*Faltoo Popup Scroll Test*" #'faltoo-popup-mode)))
    (unwind-protect
        (progn
          ;; Given the reader is looking at the top of a visible popup.
          (with-current-buffer buf
            (insert "# Ask Faltoo\n\nold answer\nline 2\nline 3\nline 4")
            (goto-char (point-min)))
          (let ((window (display-buffer buf)))
            (set-window-point window (point-min))
            (set-window-start window (point-min))

            ;; When answer stream text is appended to the popup.
            (faltoo-popup-append-stream buf "new streamed text")

            ;; Then the reader's point and scroll position stay where they were.
            (should (= (window-point window) (point-min)))
            (should (= (window-start window) (point-min)))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest faltoo-popup-mode-does-not-bind-q ()
  "Scenario: Popup text editing keeps q available for typing."
  ;; Given Faltoo popup keybindings are active.

  ;; Then q is not a close shortcut; it remains normal text input.
  (should-not (lookup-key faltoo-popup-mode-map (kbd "q"))))

(ert-deftest faltoo-popup-show-makes-cursor-visible-in-popup ()
  "Scenario: Faltoo popups show a visible cursor in the editable posframe."
  (let ((popup (faltoo-popup-buffer "*Faltoo Cursor Popup Test*" #'faltoo-popup-mode))
        captured-args)
    ;; Given posframe-show is observed instead of displaying a real child frame.
    (cl-letf (((symbol-function 'posframe-show)
               (lambda (&rest args)
                 (setq captured-args args)
                 (selected-frame)))
              ((symbol-function 'select-frame-set-input-focus) (lambda (&rest _args) nil)))

      ;; When showing a Faltoo popup.
      (faltoo-popup-show popup 80 20))

    ;; Then posframe is explicitly told to render the cursor at buffer point.
    (should (eq (plist-get (cdr captured-args) :cursor) 'box))
    (should (plist-get (cdr captured-args) :tty-non-selected-cursor))
    (with-current-buffer popup
      (should (eq (plist-get (cdr captured-args) :window-point) (point))))))

(ert-deftest faltoo-popup-show-creates-focusable-bordered-posframe ()
  "Scenario: Faltoo popups are focusable and visibly bordered."
  (let (captured-args)
    ;; Given posframe-show is observed instead of displaying a real child frame.
    (cl-letf (((symbol-function 'posframe-show)
               (lambda (&rest args)
                 (setq captured-args args)
                 (selected-frame)))
              ((symbol-function 'select-frame-set-input-focus) (lambda (&rest _args) nil)))

      ;; When showing a Faltoo popup.
      (faltoo-popup-show (get-buffer-create "*Faltoo Popup Test*") 80 20))

    ;; Then the posframe is focusable, bordered, and padded inside the box.
    (should (plist-get (cdr captured-args) :accept-focus))
    (should (> (plist-get (cdr captured-args) :border-width) 0))
    (should (plist-get (cdr captured-args) :border-color))
    (should (>= (plist-get (cdr captured-args) :internal-border-width) 16))
    (should (equal (plist-get (cdr captured-args) :internal-border-color)
                   (plist-get (cdr captured-args) :background-color)))
    (should (>= (plist-get (cdr captured-args) :left-fringe) 16))
    (should (>= (plist-get (cdr captured-args) :right-fringe) 16))
    (should (member '(left-fringe . 16)
                    (plist-get (cdr captured-args) :override-parameters)))
    (should (member '(right-fringe . 16)
                    (plist-get (cdr captured-args) :override-parameters)))))

(ert-deftest faltoo-popup-show-opens-centered-and-remembers-return-window ()
  "Scenario: Faltoo popups open centered and remember where focus came from."
  (let ((popup (get-buffer-create "*Faltoo Centered Popup Test*"))
        (source-window (selected-window))
        captured-args)
    ;; Given posframe-show is observed and window switching is suppressed.
    (cl-letf (((symbol-function 'posframe-show)
               (lambda (&rest args)
                 (setq captured-args args)
                 (selected-frame)))
              ((symbol-function 'select-frame-set-input-focus) (lambda (&rest _args) nil))
              ((symbol-function 'select-window) (lambda (&rest _args) nil))
              ((symbol-function 'switch-to-buffer) (lambda (&rest _args) nil)))

      ;; When showing a Faltoo popup.
      (faltoo-popup-show popup 80 20))

    ;; Then it uses the frame-center poshandler and stores the source window.
    (should (eq (plist-get (cdr captured-args) :poshandler)
                #'posframe-poshandler-frame-center))
    (should-not (plist-member (cdr captured-args) :position))
    (with-current-buffer popup
      (should (eq faltoo-popup-return-window source-window)))))

(ert-deftest faltoo-rendering-leaves-markdown-fontification-to-emacs ()
  "Scenario: Transcript and popup edits do not force synchronous font-lock refreshes."
  (let ((buf (faltoo-chat-render '(((role . "user") (text . "prompt"))
                                   ((role . "assistant") (text . "old answer")))))
        calls)
    ;; Given font-lock refreshes are observable.
    (cl-letf (((symbol-function 'font-lock-flush)
               (lambda (&rest args) (push (cons 'flush args) calls)))
              ((symbol-function 'font-lock-ensure)
               (lambda (&rest args) (push (cons 'ensure args) calls))))

      ;; When streaming text, finishing the stream, and adding popup follow-up UI.
      (with-current-buffer buf
        (faltoo-chat-start-stream "Assistant · answering")
        (faltoo-chat-append-stream "```text
hello
```")
        (faltoo-chat-finish-stream nil 1.2 nil))
      (let ((popup (faltoo-popup-buffer "*Faltoo No Manual Fontify Test*" #'faltoo-popup-mode)))
        (faltoo-popup-append popup "```text
hello
```" t))

      ;; Then rendering leaves Markdown fontification to normal Emacs redisplay.
      (should-not calls)
      (should-not (fboundp 'faltoo-ui-fontify-markdown)))))

(ert-deftest faltoo-popup-close-restores-previous-source-window ()
  "Scenario: Closing a popup returns focus to the buffer that opened it."
  (let ((source (get-buffer-create "*Faltoo Popup Source Test*"))
        (popup (get-buffer-create "*Faltoo Popup Close Test*")))
    ;; Given a source window opened a popup in another window.
    (delete-other-windows)
    (switch-to-buffer source)
    (let ((source-window (selected-window))
          (popup-window (split-window-right)))
      (with-current-buffer popup
        (setq faltoo-popup-return-window source-window))
      (select-window popup-window)
      (switch-to-buffer popup)

      ;; When closing the popup.
      (cl-letf (((symbol-function 'posframe-hide) (lambda (&rest _args) nil))
                ((symbol-function 'select-frame-set-input-focus) (lambda (&rest _args) nil)))
        (faltoo-popup-close))

      ;; Then focus returns to the original source buffer.
      (should (eq (selected-window) source-window))
      (should (eq (current-buffer) source)))
    (delete-other-windows)
    (kill-buffer source)
    (kill-buffer popup)))

(ert-deftest faltoo-quoted-changes-keep-syntax-colors-on-review-backgrounds ()
  "Scenario: Changed rows quoted by a comment or Ask show review's backgrounds under their syntax colors."
  (let ((code "-def old():\n+def new():\n+\n     return 1")
        (workspace (file-name-as-directory (file-truename (make-temp-file "faltoo-diff" t)))))
    (cl-flet ((faces (text offset)
                (goto-char (point-min))
                (search-forward text)
                (ensure-list (get-text-property (+ (match-beginning 0) offset) 'face)))
              (row (type) (faltoo-review--line-background-face type nil)))
      (unwind-protect
          (pcase-dolist
              (`(,name ,text ,quoted)
               `(("comment" ,(faltoo-comments--prompt
                              (list (make-faltoo-comment :file "a.py" :start 1 :end 4 :code code
                                                         :language "python" :text "why?")))
                  t)
                 ("Ask" ,(faltoo-ask--message (list :file "a.py" :start 1 :end 4 :code code :language "python") "why?") t)
                 ("popup" ,(with-temp-buffer
                             (faltoo-compose-insert-section "Code")
                             (faltoo-compose-insert-code code "python")
                             (buffer-string))
                  t)
                 ("any other block" ,(format "- item\n\n```python\n%s\n```" code) nil)))
            (ert-info (name)
              (with-current-buffer (faltoo-chat-render `(((role . "user") (text . ,text))) workspace)
                (font-lock-ensure)
                (should (memq 'font-lock-keyword-face (faces "-def old" 1)))
                ;; Changed rows are colored through their newline, blank ones too.
                (pcase-dolist (`(,text ,type) '(("-def old" delete) ("+def new" insert) ("+\n" insert)))
                  (should (eq (and (member (row type) (faces text 1)) t) quoted)))
                (should-not (member (row 'insert) (faces "return" 0))))))
        (kill-buffer (faltoo-chat-buffer-name-for workspace))
        (delete-directory workspace t)))))

;;; faltoo-ui-test.el ends here
