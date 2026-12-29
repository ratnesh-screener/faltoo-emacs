;;; faltoo-ui.el --- Posframe UI helpers for Faltoo -*- lexical-binding: t; -*-

(require 'posframe)
(require 'markdown-mode)
(require 'subr-x)
(require 'faltoo-core)

(declare-function posframe-poshandler-frame-center "posframe")
(declare-function faltoo-insert-file-reference "faltoo-prompts")
(declare-function faltoo-paste-image "faltoo-prompts")
(declare-function faltoo-insert-prompt-template "faltoo-prompts")
(declare-function faltoo-review--line-background-face "faltoo-review")
(declare-function markdown-table-align "markdown-mode")
(declare-function markdown-table-at-point-p "markdown-mode")
(declare-function markdown-table-end "markdown-mode")
(defvar markdown-table-line-regexp)

;;; Faces

(defface faltoo-popup-meta-face
  '((t :inherit font-lock-comment-face))
  "Face for Faltoo popup metadata."
  :group 'faltoo)

(defface faltoo-popup-code-face
  '((t :inherit fixed-pitch))
  "Face for Faltoo popup code context."
  :group 'faltoo)

(defface faltoo-review-comment-face
  '((t :extend t :background "#3a2f00"))
  "Face for pending Faltoo review comment lines."
  :group 'faltoo)

(defface faltoo-chat-user-face
  '((t :inherit (font-lock-builtin-face region) :weight bold :extend t))
  "Theme-aware highlighted face for user headings in the transcript."
  :group 'faltoo)

(defface faltoo-chat-assistant-face
  '((t :inherit (success region) :weight bold :extend t))
  "Theme-aware highlighted face for assistant headings in the transcript."
  :group 'faltoo)

(defface faltoo-chat-background-face
  '((t :inherit warning :weight bold))
  "Theme-aware face for background-update headings in the transcript."
  :group 'faltoo)

(defun faltoo-chat-apply-theme-faces (&rest _)
  "Keep transcript heading colors visible over Markdown heading faces."
  (let ((heading-background (face-background 'region nil t)))
    (dolist (faces `((faltoo-chat-user-face font-lock-builtin-face
                     (font-lock-builtin-face region) ,heading-background)
                    (faltoo-chat-assistant-face success
                     (success region)
                     ,heading-background)
                    (faltoo-chat-background-face warning warning nil)))
      (set-face-attribute (car faces) nil
                          :inherit (nth 2 faces)
                          :foreground (face-foreground (cadr faces) nil t)
                          :background (or (nth 3 faces) 'unspecified)
                          :weight 'bold :extend t))))

(add-hook 'enable-theme-functions #'faltoo-chat-apply-theme-faces)
(faltoo-chat-apply-theme-faces)

(defface faltoo-chat-tool-face
  '((t :inherit font-lock-comment-face))
  "Theme-aware face for truncated tool blocks in the Faltoo transcript."
  :group 'faltoo)

(defface faltoo-chat-error-face
  '((t :inherit error))
  "Theme-aware face for Faltoo stream errors in the transcript."
  :group 'faltoo)

;;; Popups

(defvar-local faltoo-popup-return-window nil)
(defvar-local faltoo-ui-stream-after-block nil
  "Non-nil when a stream's last output was a quoted block.")

(defun faltoo-ui-enable-pretty-markdown ()
  "Use Markdown mode as a lightweight rendered view while keeping text editable."
  (setq-local markdown-hide-markup t)
  ;; Fold long link targets, e.g. file:// URLs, into one character. Only
  ;; that: markup hiding stays off in effect, as markdown-mode enables it
  ;; before our modes set it, so fences, backticks, and emphasis show.
  (setq-local markdown-hide-urls t)
  (setq-local markdown-fontify-code-blocks-natively t)
  (setq-local markdown-fontify-whole-heading-line t)
  (setq-local markdown-header-scaling t)
  (dolist (face-spec '((markdown-header-delimiter-face :inherit shadow)
                       (markdown-header-face-1 :inherit outline-1 :weight bold)
                       (markdown-header-face-2 :inherit outline-2 :weight bold)
                       (markdown-header-face-3 :inherit outline-3 :weight bold)
                       (markdown-blockquote-face :inherit font-lock-doc-face :slant italic)))
    (apply #'face-remap-add-relative face-spec))
  ;; Last, to run after Markdown has colored the code. Set as defaults since
  ;; `font-lock-add-keywords' would start font-lock while the mode is set up.
  (setq-local font-lock-defaults
              (cons (append markdown-mode-font-lock-keywords
                            '(("^[-+].*\n?" 0 (faltoo-ui--diff-row-face) prepend)))
                    (cdr font-lock-defaults))))

(defun faltoo-ui--diff-row-face ()
  "Return review's background for the matched +/- row of code quoted by Faltoo.
Only blocks under the headings Ask and comments write have one, so list items
and the code in answers stay plain."
  (let ((row (match-beginning 0)))
    (save-excursion
      (save-match-data
        (when-let* ((block (markdown-code-block-at-pos row)))
          (goto-char (car block))
          ;; The heading is above the fence, past a blank line.
          (forward-line -2)
          (when (looking-at-p "\\(?:## \\)?Code:?$\\|About `.*` lines [0-9]+-[0-9]+:$")
            (faltoo-review--line-background-face
             (if (eq (char-after row) ?+) 'insert 'delete) nil)))))))

(defun faltoo-ui-align-tables (start end)
  "Pad the Markdown tables between START and END so their columns line up.
Claude writes tables unpadded; tables inside code blocks stay as written."
  (save-excursion
    (let ((end (copy-marker end)))
      (goto-char start)
      (while (re-search-forward markdown-table-line-regexp end t)
        ;; The line can sit in a code block, which is not a table.
        (when (markdown-table-at-point-p)
          (markdown-table-align)
          (goto-char (markdown-table-end))))
      (set-marker end nil))))

(declare-function faltoo-run-session-command "faltoo-session")

(defun faltoo-ui-bind-input-keys (map)
  "Bind in MAP the keys every Faltoo text input shares."
  (define-key map (kbd "C-c C-f") #'faltoo-insert-file-reference)
  (define-key map (kbd "C-c C-v") #'faltoo-paste-image)
  (define-key map (kbd "C-c p") #'faltoo-insert-prompt-template)
  (define-key map (kbd "C-c /") #'faltoo-run-session-command))

(defvar faltoo-popup-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-k") #'faltoo-popup-close)
    (define-key map (kbd "C-g") #'faltoo-popup-close)
    (faltoo-ui-bind-input-keys map)
    map))

(define-derived-mode faltoo-popup-mode markdown-mode "Faltoo-Popup"
  "Mode for Faltoo popup buffers."
  (faltoo-ui-enable-pretty-markdown)
  (setq-local mode-line-format nil)
  (setq-local truncate-lines nil))

(defun faltoo-popup-deactivate-return-mark ()
  "Deactivate the selected region in the popup return buffer."
  (when (window-live-p faltoo-popup-return-window)
    (with-current-buffer (window-buffer faltoo-popup-return-window)
      (deactivate-mark))))

(defun faltoo-popup-close ()
  "Close the active Faltoo posframe and return focus to the source window."
  (interactive)
  (let ((return-window faltoo-popup-return-window))
    (posframe-hide (current-buffer))
    (when (window-live-p return-window)
      (select-frame-set-input-focus (window-frame return-window))
      (select-window return-window))))

(defun faltoo-popup-buffer (name mode)
  "Return popup buffer NAME in MODE."
  (let ((buf (get-buffer-create name)))
    (with-current-buffer buf
      (setq buffer-read-only nil)
      (erase-buffer)
      (funcall mode))
    buf))

(defun faltoo-popup-show (buffer &optional width height)
  "Show BUFFER in a centered, focusable, bordered posframe."
  (let ((return-window (selected-window)))
    (with-current-buffer buffer
      (setq faltoo-popup-return-window return-window))
    (let* ((background (face-attribute 'default :background nil t))
           (frame (posframe-show buffer
                                 :poshandler #'posframe-poshandler-frame-center
                                 :width (or width 100)
                                 :height (or height 24)
                                 :cursor 'box
                                 :tty-non-selected-cursor t
                                 :window-point (with-current-buffer buffer (point))
                                 :border-width 2
                                 :border-color "#888888"
                                 :internal-border-width 16
                                 :internal-border-color background
                                 :background-color background
                                 :left-fringe 16
                                 :right-fringe 16
                                 :override-parameters '((left-fringe . 16)
                                                        (right-fringe . 16))
                                 :respect-header-line t
                                 :accept-focus t)))
      (select-frame-set-input-focus frame)
      (with-selected-frame frame
        (select-window (frame-selected-window frame))
        (switch-to-buffer buffer)))))

(defun faltoo-popup-append (buffer text &optional preserve-reader-position)
  "Append TEXT to BUFFER.
When PRESERVE-READER-POSITION is non-nil, keep existing window scroll and point."
  (let ((window-state (mapcar (lambda (window)
                              (list window (window-point window) (window-start window)))
                            (get-buffer-window-list buffer nil t)))
        (buffer-point nil))
    (with-current-buffer buffer
      (setq buffer-point (point))
      (let ((inhibit-read-only t)
            (start (point-max)))
        (goto-char (point-max))
        (insert text)
        (add-text-properties start (point) '(rear-nonsticky t))
        (if preserve-reader-position
            (goto-char buffer-point)
          (goto-char (point-max)))))
    (when preserve-reader-position
      (dolist (state window-state)
        (pcase-let ((`(,window ,point ,start) state))
          (when (window-live-p window)
            (set-window-point window point)
            ;; Not forced: text appended in the same command as a submit sees
            ;; the start from before it, and forcing that start makes
            ;; redisplay pull point back into the old view.
            (set-window-start window start t)))))))

(defun faltoo-ui-highlight (start end face)
  "Highlight START..END with FACE, tagged so its buffer can clear them."
  (let ((overlay (make-overlay start end nil nil nil)))
    (overlay-put overlay 'face face)
    (overlay-put overlay 'priority 10)
    (overlay-put overlay 'faltoo-highlight t)))

;; Popups and transcripts stream answers the same way: answer text and
;; quoted blocks (tools, status, errors), with a blank line between them.

(defun faltoo-popup-start-stream (buffer)
  "Reset the stream state of BUFFER, whose text ends in a blank line."
  (with-current-buffer buffer
    (setq faltoo-ui-stream-after-block nil)))

(defun faltoo-popup-append-stream (buffer text)
  "Append answer TEXT to BUFFER's stream."
  (let ((prefix (with-current-buffer buffer
                  (prog1 (if faltoo-ui-stream-after-block "\n" "")
                    (setq faltoo-ui-stream-after-block nil)))))
    (faltoo-popup-append buffer (concat prefix text) t)))

(defun faltoo-popup-append-stream-block (buffer text &optional face)
  "Append TEXT to BUFFER's stream as a quoted block, highlighted with FACE."
  (with-current-buffer buffer
    (let* ((end (point-max))
           ;; Start the block on its own line, after one blank line.
           (prefix (cond
                    ;; Consecutive blocks stay together.
                    (faltoo-ui-stream-after-block "")
                    ((= end (point-min)) "")
                    ((/= (char-before end) ?\n) "\n\n")
                    ((and (> end (1+ (point-min))) (= (char-before (1- end)) ?\n)) "")
                    (t "\n")))
           (start (+ end (length prefix))))
      (setq faltoo-ui-stream-after-block t)
      (faltoo-popup-append
       buffer
       (concat prefix "> " (mapconcat #'identity (split-string (string-trim-right text) "\n") "\n> ") "\n")
       t)
      (when face
        (faltoo-ui-highlight start (point-max) face)))))


;;; Popup building blocks and the input popup

(defun faltoo-compose-insert-title (title)
  "Insert Markdown popup TITLE."
  (insert "# " title "\n"))

(defun faltoo-compose-insert-meta (label value)
  "Insert metadata LABEL with VALUE."
  (insert (propertize (format "%s: " label) 'face 'faltoo-popup-meta-face)
          (propertize (format "%s" value) 'face 'faltoo-popup-meta-face)
          "\n"))

(defun faltoo-compose-insert-section (title)
  "Insert Markdown section TITLE with a proper rule boundary."
  (let ((start (point)))
    (unless (bobp)
      (cond
       ((looking-back "\n\n" nil))
       ((looking-back "\n" nil) (insert "\n"))
       (t (insert "\n\n"))))
    (insert "---\n## " title "\n\n")
    (add-text-properties start (point) '(rear-nonsticky t))))

(defun faltoo-compose-insert-code (code &optional language)
  "Insert CODE as a Markdown code block for LANGUAGE."
  (insert "```" (or language "text") "\n")
  (let ((start (point)))
    (insert code)
    (add-text-properties start (point) '(face faltoo-popup-code-face)))
  (insert "\n```\n"))

(defun faltoo-compose-insert-help (text)
  "Insert dim help TEXT."
  (insert "\n" (propertize text 'face 'faltoo-popup-meta-face) "\n"))

(defvar-local faltoo-input-text-marker nil)

(defvar-local faltoo-input-on-submit nil)

(defvar-local faltoo-input-allow-empty nil)

(defvar faltoo-input-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map faltoo-popup-mode-map)
    (define-key map (kbd "C-c C-c") #'faltoo-input-submit)
    map))

(define-derived-mode faltoo-input-mode faltoo-popup-mode "Faltoo-Input"
  "Editable popup that hands its text to a callback on submit.")

(defun faltoo-popup-read (title workspace on-submit &optional allow-empty)
  "Read text for WORKSPACE in a popup titled TITLE.
\\[faltoo-input-submit] closes it and calls ON-SUBMIT with the trimmed text;
empty text is refused unless ALLOW-EMPTY."
  (let ((buf (faltoo-popup-buffer "*Faltoo Input*" #'faltoo-input-mode)))
    (with-current-buffer buf
      (setq default-directory workspace
            faltoo-buffer-workspace workspace
            faltoo-input-on-submit on-submit
            faltoo-input-allow-empty allow-empty)
      (faltoo-compose-insert-title title)
      (faltoo-compose-insert-help "C-c C-c send · C-c C-k/C-g close · C-c C-f file")
      (insert "\n")
      (setq faltoo-input-text-marker (point-marker)))
    (faltoo-popup-show buf 80 12)))

(defun faltoo-input-submit ()
  "Close the input popup and hand its text to its callback."
  (interactive)
  (let ((text (string-trim (buffer-substring-no-properties faltoo-input-text-marker (point-max))))
        (on-submit faltoo-input-on-submit))
    (when (and (string-empty-p text) (not faltoo-input-allow-empty))
      (user-error "Nothing to send"))
    (faltoo-popup-close)
    (funcall on-submit text)))

(provide 'faltoo-ui)
;;; faltoo-ui.el ends here
