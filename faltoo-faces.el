;;; faltoo-faces.el --- Faces for Faltoo -*- lexical-binding: t; -*-

(defface faltoo-popup-meta-face
  '((t :inherit font-lock-comment-face))
  "Face for Faltoo popup metadata.")

(defface faltoo-popup-code-face
  '((t :inherit fixed-pitch))
  "Face for Faltoo popup code context.")

(defface faltoo-review-comment-face
  '((t :extend t :background "#3a2f00"))
  "Face for pending Faltoo review comment lines.")

(defface faltoo-chat-user-face
  '((t :inherit (font-lock-builtin-face region) :weight bold :extend t))
  "Theme-aware highlighted face for user headings in the transcript.")

(defface faltoo-chat-assistant-face
  '((t :inherit (success region) :weight bold :extend t))
  "Theme-aware highlighted face for assistant headings in the transcript.")

(defface faltoo-chat-background-face
  '((t :inherit warning :weight bold))
  "Theme-aware face for background-update headings in the transcript.")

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
  "Theme-aware face for truncated tool blocks in the Faltoo transcript.")

(defface faltoo-chat-hook-feedback-face
  '((t :inherit font-lock-constant-face :foreground "#a67555"))
  "Muted orange face for post-response hook feedback blocks.")

(set-face-attribute 'faltoo-chat-hook-feedback-face nil
                    :inherit 'font-lock-constant-face
                    :foreground "#a67555")

(defface faltoo-chat-error-face
  '((t :inherit error))
  "Theme-aware face for Faltoo stream errors in the transcript.")

(provide 'faltoo-faces)
;;; faltoo-faces.el ends here
