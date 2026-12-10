;;; byte-compile-smoke.el -*- lexical-binding: t; -*-
(add-to-list 'load-path default-directory)
(add-to-list 'load-path (expand-file-name "lisp"))
(add-to-list 'load-path (expand-file-name "connectors"))
(require 'package)
(package-initialize)
(dolist (file (append (directory-files "lisp" t "\\.el\\'") (directory-files "connectors" t "\\.el\\'") '("faltoo.el")))
  (byte-compile-file file))
(princ "compiled\n")
