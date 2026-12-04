;;; faltoo-ui.el --- Posframe UI helpers for Faltoo -*- lexical-binding: t; -*-

(require 'posframe)
(require 'markdown-mode)

(declare-function posframe-poshandler-frame-center "posframe")
(declare-function markdown-table-align "markdown-mode")
(declare-function markdown-table-at-point-p "markdown-mode")
(declare-function markdown-table-end "markdown-mode")
(defvar markdown-table-line-regexp)

(defvar faltoo-popup-buffer "*Faltoo Popup*")

(defvar-local faltoo-popup-return-window nil)
(defvar-local faltoo-ui-stream-after-block nil
  "Non-nil when a stream's last output was a quoted block.")

(defun faltoo-ui-enable-pretty-markdown ()
  "Use Markdown mode as a lightweight rendered view while keeping text editable."
  (setq-local markdown-hide-markup t)
  (setq-local markdown-fontify-code-blocks-natively t)
  (setq-local markdown-fontify-whole-heading-line t)
  (setq-local markdown-header-scaling t)
  (dolist (face-spec '((markdown-header-delimiter-face :inherit shadow)
                       (markdown-header-face-1 :inherit outline-1 :weight bold)
                       (markdown-header-face-2 :inherit outline-2 :weight bold)
                       (markdown-header-face-3 :inherit outline-3 :weight bold)
                       (markdown-blockquote-face :inherit font-lock-doc-face :slant italic)))
    (apply #'face-remap-add-relative face-spec)))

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

(defvar faltoo-popup-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-k") #'faltoo-popup-close)
    (define-key map (kbd "C-g") #'faltoo-popup-close)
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
            (set-window-start window start)))))))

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


(provide 'faltoo-ui)
;;; faltoo-ui.el ends here
