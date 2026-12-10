;;; faltoo-connector.el --- The interface to coding CLIs -*- lexical-binding: t; -*-

;; The core talks to a CLI only through these four functions, dispatched on
;; the workspace's connector symbol. Everything else about a CLI lives in its
;; connector under connectors/.

(require 'cl-lib)

(defcustom faltoo-connector 'claude
  "Connector workspaces use."
  :type 'symbol
  :group 'faltoo)

(defun faltoo-connector (_workspace)
  "Return the connector for WORKSPACE."
  faltoo-connector)

(cl-defgeneric faltoo-connector-send (connector workspace text on-event on-done)
  "Send prompt TEXT to CONNECTOR in WORKSPACE.
Call ON-EVENT with each event of the answer, an alist with `classes' (answer,
tool, status, error, or rate-limit) and `text', then ON-DONE with t or nil.")

(cl-defgeneric faltoo-connector-cancel (connector workspace)
  "Cancel CONNECTOR's running answer in WORKSPACE; its ON-DONE still runs.")

(cl-defgeneric faltoo-connector-history (connector workspace turns)
  "Return CONNECTOR's current session in WORKSPACE as messages.
Each is an alist with `role' (user, assistant, or tool) and `text'. With
TURNS, only the last TURNS user turns.")

(cl-defgeneric faltoo-connector-commands (_connector _workspace)
  "Return CONNECTOR's commands for WORKSPACE as ((NAME . FUNCTION) ...).
`C-c /' offers them; each FUNCTION's first docstring line describes it."
  nil)

(provide 'faltoo-connector)
;;; faltoo-connector.el ends here
