;;; faltoo-connector.el --- The interface to coding CLIs -*- lexical-binding: t; -*-

;; The core talks to a CLI only through these four functions, dispatched on
;; the workspace's connector symbol. Everything else about a CLI lives in its
;; connector under connectors/.

(require 'cl-lib)

(defcustom faltoo-connector 'claude
  "Connector workspaces use unless one was chosen for them."
  :type 'symbol
  :group 'faltoo)

(defvar faltoo-connectors nil
  "Loaded connectors as (SYMBOL . NAME); each connector file adds itself.
NAME is how the connector choice and the mode line show it.")

;;; Workspace settings
;; Saved per workspace across restarts: its connector, and what connectors keep.

(defvar faltoo-workspaces-file (expand-file-name "faltoo/workspaces.eld" user-emacs-directory))

(defun faltoo-read-workspace-settings ()
  "Return the saved settings, ((WORKSPACE . PLIST) ...)."
  (and (file-exists-p faltoo-workspaces-file)
       (with-temp-buffer
         (insert-file-contents faltoo-workspaces-file)
         (read (current-buffer)))))

(defvar faltoo-workspace-settings (faltoo-read-workspace-settings)
  "Each workspace's settings, read once since the mode line asks constantly.")

(defun faltoo-workspace-setting (workspace key)
  (plist-get (alist-get workspace faltoo-workspace-settings nil nil #'equal) key))

(defun faltoo-set-workspace-setting (workspace key value)
  "Save WORKSPACE's setting KEY as VALUE."
  (setf (alist-get workspace faltoo-workspace-settings nil nil #'equal)
        (plist-put (copy-sequence (alist-get workspace faltoo-workspace-settings nil nil #'equal)) key value))
  (make-directory (file-name-directory faltoo-workspaces-file) t)
  (with-temp-file faltoo-workspaces-file
    (let ((print-length nil) (print-level nil))
      (prin1 faltoo-workspace-settings (current-buffer)))))

(defun faltoo-linked-workspace (repo)
  "Return the workspace whose session REPO is linked to, or REPO itself."
  (or (faltoo-workspace-setting repo 'linked-to) repo))

(defun faltoo-linked-repos (workspace)
  "Return the other repositories linked to WORKSPACE's session."
  (cl-loop for (repo . settings) in faltoo-workspace-settings
           when (equal (plist-get settings 'linked-to) workspace) collect repo))

(defun faltoo-connector (workspace)
  "Return WORKSPACE's chosen connector, else `faltoo-connector'."
  (or (faltoo-workspace-setting workspace 'connector) faltoo-connector))

;;; For connectors

(defun faltoo-connector-read-lines (process chunk handle)
  "Call HANDLE, in PROCESS's buffer, with each complete JSON line of CHUNK.
Tool results arrive as single lines of megabytes, so only new text is scanned."
  (with-current-buffer (process-buffer process)
    (goto-char (point-max))
    (let ((scan (point)))
      (insert chunk)
      (goto-char scan)
      (while (search-forward "\n" nil t)
        (let ((line (buffer-substring-no-properties (point-min) (1- (point)))))
          (delete-region (point-min) (point))
          (unless (string-blank-p line)
            (funcall handle (json-parse-string line :object-type 'alist :array-type 'list
                                               :null-object nil :false-object nil))))))))

(defun faltoo-connector-tool-line (name detail workspace path)
  "Return a one-line summary of tool NAME with DETAIL, or NAME alone without one.
When PATH, DETAIL is a file path, shown relative inside WORKSPACE."
  (when (and path (string-prefix-p (file-name-as-directory workspace) detail))
    (setq detail (file-relative-name detail workspace)))
  ;; Commands can span lines and run long; a summary stays one short line.
  (setq detail (truncate-string-to-width (string-join (split-string (or detail "")) " ") 200))
  (if (string-empty-p detail) name (format "%s: %s" name detail)))

(defun faltoo-connector-last-turns (messages turns)
  "Return MESSAGES from the TURNS-th last user message on, or all of them."
  (let ((users (cl-loop for message in messages for index from 0
                        when (equal (alist-get 'role message) "user") collect index)))
    (if (and turns (>= (length users) turns))
        (nthcdr (nth (- (length users) turns) users) messages)
      messages)))

;;; The interface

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
