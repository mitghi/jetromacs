;;; jetromacs.el --- Interactive split-pane Jetro client for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Mike Taghavi
;; Author: Mike Taghavi <mitghi@me.com>
;; URL: https://github.com/mitghi/jetromacs
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: data, tools, json, jetro

;; This file is not part of GNU Emacs.

;;; Commentary:

;; jetromacs is an Emacs port of the jetrocli split-pane TUI: a JSON
;; pane on the left, a Jetro expression pane on the upper right, and a
;; result pane on the lower right.  Evaluation shells out to the
;; `jetrocli' binary in batch mode (stdin = JSON, argv = expr) and
;; streams the result back asynchronously.
;;
;; Quick start:
;;
;;   M-x jetromacs                  ;; open the 3-pane layout
;;   M-x jetromacs-load-json FILE   ;; load JSON into the left pane
;;   C-c C-c                        ;; eval current expression
;;   C-c C-l                        ;; toggle live re-eval (debounced)
;;   C-c C-f                        ;; pretty-print JSON in current pane
;;   C-c C-o                        ;; cycle focus across panes
;;   C-c C-q                        ;; tear down layout, kill buffers
;;
;; Customize `jetromacs-cli-program' if `jetrocli' is not on PATH.

;;; Code:

(require 'subr-x)
(require 'json)
(require 'cl-lib)
(require 'jetromacs-builtins)

;;;; Customization ---------------------------------------------------

(defgroup jetromacs nil
  "Split-pane Jetro client for Emacs."
  :group 'tools
  :prefix "jetromacs-")

(defcustom jetromacs-cli-program "jetrocli"
  "Path to the `jetrocli' executable."
  :type 'string
  :group 'jetromacs)

(defcustom jetromacs-debounce-seconds 0.4
  "Idle delay before re-evaluating in live mode."
  :type 'number
  :group 'jetromacs)

(defcustom jetromacs-pretty-print-on-load t
  "If non-nil, pretty-print JSON files when loading them into the input pane."
  :type 'boolean
  :group 'jetromacs)

(defcustom jetromacs-result-mode-hook nil
  "Hook run inside the result buffer after creation."
  :type 'hook
  :group 'jetromacs)

(defcustom jetromacs-json-mode-hook nil
  "Hook run inside the JSON input buffer after creation."
  :type 'hook
  :group 'jetromacs)

;;;; Faces -----------------------------------------------------------

(defface jetromacs-error-face
  '((t :inherit error))
  "Face for evaluation error output."
  :group 'jetromacs)

(defface jetromacs-sigil-face
  '((t :inherit font-lock-constant-face :weight bold))
  "Face for the Jetro `$' root sigil and `..' descendant."
  :group 'jetromacs)

(defface jetromacs-builtin-face
  '((t :inherit font-lock-function-name-face))
  "Face for known Jetro builtin method names."
  :group 'jetromacs)

;;;; Constants -------------------------------------------------------

(defconst jetromacs--buf-json   "*jetromacs:json*")
(defconst jetromacs--buf-expr   "*jetromacs:expr*")
(defconst jetromacs--buf-result "*jetromacs:result*")
(defconst jetromacs--buf-stderr "*jetromacs:stderr*")

;; Builtin name list + per-name docs come from `jetromacs-builtins.el',
;; auto-generated from jetrocli/src/completion.rs.  Variables in scope
;; from that file: `jetromacs-builtins' (alist) and
;; `jetromacs-builtin-names' (just the keys).

;;;; State -----------------------------------------------------------

(defvar jetromacs--proc nil
  "In-flight evaluation process, if any.")

(defvar jetromacs--debounce-timer nil
  "Active debounce timer for live mode.")

(defvar jetromacs-live-mode nil
  "When non-nil, expression edits trigger debounced re-evaluation.")

(defvar jetromacs--last-status ""
  "Short status string shown in the result mode line.")

;;;; Keymaps ---------------------------------------------------------

(defvar jetromacs-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "C-c C-c") #'jetromacs-eval)
    (define-key m (kbd "C-c C-l") #'jetromacs-toggle-live)
    (define-key m (kbd "C-c C-f") #'jetromacs-format-json)
    (define-key m (kbd "C-c C-o") #'jetromacs-cycle-focus)
    (define-key m (kbd "C-c C-q") #'jetromacs-quit)
    (define-key m (kbd "C-c C-i") #'jetromacs-load-json)
    m)
  "Shared keymap installed in every jetromacs pane.")

;;;; Major modes -----------------------------------------------------

(defvar jetromacs-expr-font-lock-keywords
  `((,(regexp-opt jetromacs-builtin-names 'symbols) . 'jetromacs-builtin-face)
    ("\\(\\$\\|\\.\\.\\)" . 'jetromacs-sigil-face)
    ("\"\\(?:[^\"\\\\]\\|\\\\.\\)*\"" . font-lock-string-face)
    ("-?\\<[0-9]+\\(\\.[0-9]+\\)?\\>" . font-lock-constant-face))
  "Minimal font-lock for Jetro expressions.")

(define-derived-mode jetromacs-expr-mode prog-mode "Jetro/Expr"
  "Editing mode for the Jetro expression pane."
  (setq-local font-lock-defaults '(jetromacs-expr-font-lock-keywords))
  (setq-local comment-start "# ")
  (setq-local comment-end "")
  (setq buffer-read-only nil)
  (setq-local default-directory (jetromacs--safe-cwd))
  ;; Disable globally-enabled completion minor modes that don't
  ;; cooperate with capf in tiny scratch buffers (auto-complete.el's
  ;; `ac-update-greedy' explodes on `obarray' values).
  (when (bound-and-true-p auto-complete-mode)
    (auto-complete-mode -1))
  (add-hook 'completion-at-point-functions
            #'jetromacs-completion-at-point nil t)
  ;; Force prefix-only matching in this buffer so "fil" doesn't match
  ;; `unflatten_keys' or `find_index' via flex/substring styles.
  (setq-local completion-styles '(basic))
  (setq-local completion-category-defaults nil)
  (setq-local completion-category-overrides nil)
  (when (boundp 'eldoc-documentation-functions)
    (add-hook 'eldoc-documentation-functions
              #'jetromacs--eldoc-function nil t)
    (eldoc-mode 1))
  ;; If company is installed, enable it locally with sane defaults so the
  ;; popup fires automatically without the user touching their global
  ;; config.  We set values *after* `company-mode' turns on so any global
  ;; hooks toggling them back to nil don't win the race.
  (when (fboundp 'company-mode)
    (company-mode 1)
    (setq-local company-backends '(company-capf))
    (setq-local company-idle-delay 0.1)
    (setq-local company-minimum-prefix-length 1)
    (setq-local company-tooltip-idle-delay 0.1)
    (setq-local company-require-match nil)
    (setq-local company-frontends '(company-pseudo-tooltip-frontend
                                    company-echo-metadata-frontend))
    (setq-local company-transformers nil)
    ;; Re-assert after every company command — guards against global
    ;; `(setq company-idle-delay nil)' in the user's init.
    (add-hook 'post-command-hook
              (lambda ()
                (setq-local company-idle-delay 0.1)
                (setq-local company-minimum-prefix-length 1))
              nil t))
  (use-local-map jetromacs-mode-map))

(defun jetromacs--apply-keymap ()
  "Layer the shared jetromacs keymap on top of the current local map."
  (let ((m (copy-keymap jetromacs-mode-map)))
    (set-keymap-parent m (current-local-map))
    (use-local-map m)))

(defun jetromacs-json-mode ()
  "Activate `js-mode' (when available) and layer jetromacs keys on top.
Provides JSON font-lock and indentation in the input pane without
fighting `define-derived-mode' macro limitations."
  (interactive)
  (kill-all-local-variables)
  (if (fboundp 'js-mode) (js-mode) (fundamental-mode))
  (setq major-mode 'jetromacs-json-mode
        mode-name  "Jetro/Json"
        buffer-read-only nil)
  (setq-local default-directory (jetromacs--safe-cwd))
  (when (bound-and-true-p auto-complete-mode) (auto-complete-mode -1))
  (jetromacs--apply-keymap))

(defun jetromacs-result-mode ()
  "Like `jetromacs-json-mode' but read-only, for the result pane."
  (interactive)
  (kill-all-local-variables)
  (if (fboundp 'js-mode) (js-mode) (fundamental-mode))
  (setq major-mode 'jetromacs-result-mode
        mode-name  "Jetro/Result"
        buffer-read-only t)
  (setq-local default-directory (jetromacs--safe-cwd))
  (when (bound-and-true-p auto-complete-mode) (auto-complete-mode -1))
  (jetromacs--apply-keymap))

;;;; Buffer + window setup ------------------------------------------

(defun jetromacs--safe-cwd ()
  "Return a guaranteed-existing directory for use as `default-directory'.
Avoids `make-process' choking when the calling buffer's
`default-directory' has been deleted (common with stale project
buffers, magit `with-editor' advice on `make-process', etc)."
  (or (and (stringp default-directory)
           (file-directory-p default-directory)
           default-directory)
      (and (stringp (getenv "HOME"))
           (file-name-as-directory (getenv "HOME")))
      temporary-file-directory))

(defun jetromacs--ensure-buffer (name init-fn)
  "Return buffer NAME, creating it and running INIT-FN if absent."
  (or (get-buffer name)
      (let ((buf (get-buffer-create name)))
        (with-current-buffer buf
          (funcall init-fn))
        buf)))

(defun jetromacs--init-json ()
  (jetromacs-json-mode)
  (run-hooks 'jetromacs-json-mode-hook)
  (when (zerop (buffer-size))
    (insert "{\n  \n}\n")
    (goto-char (point-min))))

(defun jetromacs--init-expr ()
  (jetromacs-expr-mode)
  (when (zerop (buffer-size))
    (insert "$"))
  (add-hook 'after-change-functions
            #'jetromacs--on-expr-change nil t))

(defun jetromacs--init-result ()
  (jetromacs-result-mode)
  (run-hooks 'jetromacs-result-mode-hook))

(defun jetromacs--layout ()
  "Build the three-pane window layout in the selected frame."
  (delete-other-windows)
  (let* ((json   (jetromacs--ensure-buffer jetromacs--buf-json   #'jetromacs--init-json))
         (expr   (jetromacs--ensure-buffer jetromacs--buf-expr   #'jetromacs--init-expr))
         (result (jetromacs--ensure-buffer jetromacs--buf-result #'jetromacs--init-result)))
    (switch-to-buffer json)
    (let ((right (split-window-right)))
      (select-window right)
      (switch-to-buffer expr)
      (let ((bot (split-window-below)))
        (select-window bot)
        (switch-to-buffer result)))
    ;; Land on the expression pane — the typical edit target.
    (select-window (get-buffer-window expr))))

;;;; Public commands ------------------------------------------------

;;;###autoload
(defun jetromacs ()
  "Open the jetromacs split-pane Jetro client."
  (interactive)
  (unless (executable-find jetromacs-cli-program)
    (user-error "jetromacs: cannot find `%s' on PATH; set `jetromacs-cli-program'"
                jetromacs-cli-program))
  (jetromacs--layout)
  (jetromacs--set-status "ready"))

(defun jetromacs-quit ()
  "Tear down the jetromacs layout and kill its buffers."
  (interactive)
  (jetromacs--cancel-debounce)
  (jetromacs--kill-proc)
  (dolist (name (list jetromacs--buf-json
                      jetromacs--buf-expr
                      jetromacs--buf-result
                      jetromacs--buf-stderr))
    (when (get-buffer name)
      (kill-buffer name)))
  (setq jetromacs-live-mode nil)
  (delete-other-windows))

(defun jetromacs-load-json (file)
  "Load FILE into the JSON input buffer."
  (interactive "fLoad JSON file: ")
  (let ((buf (jetromacs--ensure-buffer jetromacs--buf-json #'jetromacs--init-json)))
    (with-current-buffer buf
      (erase-buffer)
      (insert-file-contents file)
      (when jetromacs-pretty-print-on-load
        (jetromacs--pretty-print-buffer)))
    (display-buffer buf)))

(defun jetromacs-format-json ()
  "Pretty-print JSON in the current buffer."
  (interactive)
  (jetromacs--pretty-print-buffer))

(defun jetromacs-cycle-focus ()
  "Cycle focus through the three jetromacs panes."
  (interactive)
  (let* ((order (list jetromacs--buf-json
                      jetromacs--buf-expr
                      jetromacs--buf-result))
         (current (buffer-name (current-buffer)))
         (idx (or (cl-position current order :test #'string=) -1))
         (next (nth (mod (1+ idx) 3) order))
         (win (get-buffer-window next)))
    (when win (select-window win))))

(defun jetromacs-debug-completion ()
  "Dump completion-related state for the expr buffer to *Messages*.
Use when the auto-popup won't appear — paste output to a bug report."
  (interactive)
  (let ((buf (get-buffer jetromacs--buf-expr)))
    (unless buf (user-error "jetromacs: layout not open"))
    (with-current-buffer buf
      (let ((report
             (format
              (concat
               "--- jetromacs completion debug ---\n"
               "major-mode: %S\n"
               "buffer-read-only: %S\n"
               "completion-at-point-functions: %S\n"
               "company-feature: %s\n"
               "company-mode: %S\n"
               "company-backends (local): %S\n"
               "company-idle-delay: %S\n"
               "company-minimum-prefix-length: %S\n"
               "company-frontends: %S\n"
               "global-company-mode: %S\n"
               "corfu-mode: %S\n"
               "lsp-mode: %S\n"
               "eglot--managed-mode: %S\n"
               "auto-complete-mode: %S\n"
               "jetromacs-builtin-names count: %d\n"
               "capf at point => %s\n"
               "----------------------------------")
              major-mode
              buffer-read-only
              completion-at-point-functions
              (featurep 'company)
              (and (boundp 'company-mode) company-mode)
              (and (boundp 'company-backends) company-backends)
              (and (boundp 'company-idle-delay) company-idle-delay)
              (and (boundp 'company-minimum-prefix-length)
                   company-minimum-prefix-length)
              (and (boundp 'company-frontends) company-frontends)
              (and (boundp 'global-company-mode) global-company-mode)
              (and (boundp 'corfu-mode) corfu-mode)
              (and (boundp 'lsp-mode) lsp-mode)
              (and (boundp 'eglot--managed-mode) eglot--managed-mode)
              (and (boundp 'auto-complete-mode) auto-complete-mode)
              (length jetromacs-builtin-names)
              (condition-case err
                  (let ((res (jetromacs-completion-at-point)))
                    (if res
                        (format "OK start=%s end=%s n-cands=%d"
                                (nth 0 res) (nth 1 res)
                                (length (all-completions
                                         "" (nth 2 res))))
                      "nil (no symbol at point — type a few letters first)"))
                (error (format "ERROR %S" err))))))
        (message "%s" report)
        (with-current-buffer (get-buffer-create "*jetromacs-debug*")
          (let ((inhibit-read-only t))
            (erase-buffer) (insert report)))
        (display-buffer "*jetromacs-debug*")))))

(defun jetromacs-toggle-live ()
  "Toggle automatic re-evaluation on expression changes."
  (interactive)
  (setq jetromacs-live-mode (not jetromacs-live-mode))
  (jetromacs--cancel-debounce)
  (jetromacs--set-status (if jetromacs-live-mode "live ON" "live OFF"))
  (message "jetromacs live mode: %s" (if jetromacs-live-mode "on" "off")))

(defun jetromacs-eval ()
  "Evaluate the current expression against the current JSON buffer."
  (interactive)
  (let ((expr-buf (get-buffer jetromacs--buf-expr))
        (json-buf (get-buffer jetromacs--buf-json)))
    (unless (and expr-buf json-buf)
      (user-error "jetromacs: layout not open; run M-x jetromacs"))
    (let ((expr (with-current-buffer expr-buf
                  (string-trim (buffer-substring-no-properties
                                (point-min) (point-max)))))
          (json (with-current-buffer json-buf
                  (buffer-substring-no-properties (point-min) (point-max)))))
      (when (string-empty-p expr)
        (user-error "jetromacs: expression is empty"))
      (when (string-empty-p (string-trim json))
        (user-error "jetromacs: JSON input is empty"))
      (jetromacs--start-eval expr json))))

;;;; Eval engine ---------------------------------------------------

(defun jetromacs--kill-proc ()
  "Kill the in-flight eval process, if any."
  (when (and jetromacs--proc (process-live-p jetromacs--proc))
    (set-process-sentinel jetromacs--proc #'ignore)
    (set-process-filter   jetromacs--proc #'ignore)
    (delete-process jetromacs--proc))
  (setq jetromacs--proc nil))

(defun jetromacs--cancel-debounce ()
  (when jetromacs--debounce-timer
    (cancel-timer jetromacs--debounce-timer)
    (setq jetromacs--debounce-timer nil)))

(defun jetromacs--on-expr-change (&rest _)
  "Schedule a debounced re-eval when live mode is on."
  (when jetromacs-live-mode
    (jetromacs--cancel-debounce)
    (setq jetromacs--debounce-timer
          (run-with-idle-timer jetromacs-debounce-seconds nil
                               #'jetromacs--debounced-eval))))

(defun jetromacs--debounced-eval ()
  (setq jetromacs--debounce-timer nil)
  (when (and jetromacs-live-mode
             (get-buffer jetromacs--buf-expr)
             (get-buffer jetromacs--buf-json))
    (ignore-errors (jetromacs-eval))))

(defun jetromacs--set-status (s)
  (setq jetromacs--last-status s)
  (let ((buf (get-buffer jetromacs--buf-result)))
    (when buf
      (with-current-buffer buf
        (setq mode-line-process (format " [%s]" s))
        (force-mode-line-update)))))

(defun jetromacs--write-result (text &optional error-p)
  (let ((buf (get-buffer jetromacs--buf-result)))
    (unless buf
      (setq buf (jetromacs--ensure-buffer jetromacs--buf-result
                                          #'jetromacs--init-result)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text)
        (when error-p
          (add-text-properties (point-min) (point-max)
                               '(face jetromacs-error-face)))))))

(defun jetromacs--start-eval (expr json)
  "Spawn `jetrocli' with EXPR, sending JSON on stdin."
  (jetromacs--kill-proc)
  (let* ((stderr (jetromacs--ensure-buffer jetromacs--buf-stderr
                                           (lambda () (special-mode))))
         (start-time (current-time))
         ;; Force NO_COLOR — jetrocli only emits ANSI on a TTY, but be
         ;; explicit so result text is always clean.
         (process-environment (cons "NO_COLOR=1" process-environment))
         ;; `make-process' inherits `default-directory'; magit's
         ;; `with-editor' advice errors if it points at a deleted dir.
         (default-directory (jetromacs--safe-cwd))
         (proc (make-process
                :name "jetromacs-eval"
                :buffer (get-buffer-create " *jetromacs-stdout*")
                :command (list jetromacs-cli-program expr)
                :connection-type 'pipe
                :noquery t
                :stderr stderr
                :sentinel
                (lambda (p _event)
                  (when (memq (process-status p) '(exit signal))
                    (jetromacs--finish-eval p start-time))))))
    (with-current-buffer (process-buffer proc)
      (let ((inhibit-read-only t)) (erase-buffer)))
    (with-current-buffer stderr
      (let ((inhibit-read-only t)) (erase-buffer)))
    (setq jetromacs--proc proc)
    (process-send-string proc json)
    (process-send-eof proc)
    (jetromacs--set-status "evaluating…")))

(defun jetromacs--finish-eval (proc start-time)
  (let* ((status   (process-exit-status proc))
         (stdout   (with-current-buffer (process-buffer proc)
                     (buffer-string)))
         (stderr   (let ((b (get-buffer jetromacs--buf-stderr)))
                     (if b (with-current-buffer b (buffer-string)) "")))
         (elapsed  (float-time (time-since start-time))))
    (kill-buffer (process-buffer proc))
    (setq jetromacs--proc nil)
    (cond
     ((zerop status)
      (jetromacs--write-result (or (and (not (string-empty-p stdout)) stdout)
                                   "null\n"))
      (jetromacs--set-status (format "ok %.0fms" (* 1000 elapsed))))
     (t
      (jetromacs--write-result
       (concat (if (string-empty-p stderr) "<no stderr>\n" stderr)
               (format "\n[exit %d, %.0fms]\n" status (* 1000 elapsed)))
       t)
      (jetromacs--set-status (format "err exit=%d" status))))))

;;;; Helpers --------------------------------------------------------

(defun jetromacs--pretty-print-buffer ()
  "Reformat current buffer as pretty JSON; no-op on parse failure."
  (let ((src (buffer-substring-no-properties (point-min) (point-max))))
    (condition-case err
        (let* ((parsed (json-parse-string src
                                          :object-type 'alist
                                          :array-type 'list
                                          :null-object :null
                                          :false-object :false))
               (json-encoding-pretty-print t)
               (json-encoding-default-indentation "  ")
               (out (json-encode parsed)))
          (erase-buffer)
          (insert out)
          (goto-char (point-min)))
      (error (message "jetromacs: JSON parse failed: %s"
                      (error-message-string err))))))

(defun jetromacs--builtin-entry (name)
  "Return the catalog entry for NAME or nil."
  (assoc name jetromacs-builtins))

(defun jetromacs--annotate (name)
  "Annotation: short signature shown right of NAME in the popup."
  (let ((e (jetromacs--builtin-entry name)))
    (when e (concat "  " (nth 1 e)))))

(defun jetromacs--doc-string (name)
  "Full doc for NAME: signature + summary + example.  Used by company/eldoc."
  (let ((e (jetromacs--builtin-entry name)))
    (when e
      (let ((sig (nth 1 e)) (sum (nth 2 e)) (ex (nth 3 e)))
        (concat sig "\n\n" sum
                (if (and ex (not (string-empty-p ex)))
                    (concat "\n\nExample:\n  " ex)
                  ""))))))

(defun jetromacs--doc-buffer (name)
  "Return a buffer holding the full doc for NAME (company-mode protocol)."
  (let ((doc (jetromacs--doc-string name)))
    (when doc
      (with-current-buffer (get-buffer-create " *jetromacs-doc*")
        (let ((inhibit-read-only t))
          (erase-buffer) (insert doc))
        (current-buffer)))))

(defun jetromacs--symbol-bounds ()
  "Return (START . END) of the identifier ending at point, or nil.
Avoids `looking-back' (returns shortest match → wrong prefix)."
  (let* ((end   (point))
         (start (save-excursion
                  (skip-chars-backward "A-Za-z0-9_")
                  (point))))
    (when (and (> end start)
               (let ((c (char-after start)))
                 (or (and (>= c ?A) (<= c ?Z))
                     (and (>= c ?a) (<= c ?z))
                     (= c ?_))))
      (cons start end))))

(defun jetromacs-completion-at-point ()
  "Completion source over the full jetro builtin catalog.

Provides `:annotation-function' for inline signatures and
`:company-doc-buffer' for the full doc popup (compatible with
company-mode and corfu's `corfu-info-documentation')."
  (when-let* ((bounds (jetromacs--symbol-bounds)))
    (let* ((start  (car bounds))
           (end    (cdr bounds))
           (prefix (buffer-substring-no-properties start end))
           (cands  (cl-remove-if-not
                    (lambda (n) (string-prefix-p prefix n))
                    jetromacs-builtin-names)))
      (list start end cands
            :exclusive           'yes
            :annotation-function #'jetromacs--annotate
            :company-doc-buffer  #'jetromacs--doc-buffer
            :company-docsig      (lambda (n)
                                   (let ((e (jetromacs--builtin-entry n)))
                                     (when e (nth 1 e))))))))

;;;; eldoc -----------------------------------------------------------

(defun jetromacs--eldoc-function (callback &rest _ignored)
  "Echo signature + summary of the builtin under point in the echo area.
Conforms to the modern `eldoc-documentation-functions' contract."
  (when-let* ((sym (thing-at-point 'symbol t))
              (entry (jetromacs--builtin-entry sym)))
    (funcall callback (concat (nth 1 entry) "  —  " (nth 2 entry))
             :thing sym :face 'font-lock-function-name-face)
    t))

(provide 'jetromacs)

;;; jetromacs.el ends here
