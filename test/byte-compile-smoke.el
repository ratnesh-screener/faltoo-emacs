;;; byte-compile-smoke.el -*- lexical-binding: t; -*-
(add-to-list 'load-path default-directory)
(add-to-list 'load-path (expand-file-name "lisp"))
(add-to-list 'load-path (expand-file-name "connectors"))
(require 'package)
(package-initialize)
(require 'magit)

(define-derived-mode markdown-mode text-mode "Markdown")
(provide 'markdown-mode)

(defun posframe-show (&rest _args))
(defun posframe-hide-all ())
(defun posframe-hide (&rest _args))
(provide 'posframe)
(setq byte-compile-error-on-warn nil)
(dolist (file (append (directory-files "lisp" t "\\.el\\'") (directory-files "connectors" t "\\.el\\'") '("faltoo.el")))
  (byte-compile-file file))
(princ "compiled\n")
