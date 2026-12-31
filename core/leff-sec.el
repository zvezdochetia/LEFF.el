;;; leff-sec.el --- Runtime security and memory hygiene for LEFF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 LEFF Contributors
;;
;; This file is part of LEFF.
;;
;; LEFF is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; LEFF is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with LEFF.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Runtime security, buffer/memory hygiene, key-cache policy management,
;; and Network Security Manager (NSM) enforcement for LEFF.
;;
;; Targets GNU Emacs 27.2+ with zero external dependencies.
;;
;; Provides:
;; - `leff-sec-harden-buffer': disables backups, auto-save, lockfiles,
;;   undo history, local variable evaluation, and kill-ring/clipboard
;;   leakage in a buffer.
;; - `leff-sec-with-temp-secret-buffer': runs body in a hardened hidden
;;   temporary buffer (multibyte or unibyte) and overwrites its backing
;;   storage with NUL bytes before killing it.
;; - `leff-sec-wipe-buffer': overwrites a buffer's backing memory with
;;   zero bytes and erases it.
;; - `leff-sec-wipe-string': safely clears mutable strings via
;;   `clear-string'.
;; - `leff-sec-read-password': reads a passphrase via `read-passwd'
;;   without leaving traces in minibuffer history.
;; - Key cache policy (`leff-sec-key-cache-policy',
;;   `leff-sec-key-timeout-minutes'), idle auto-lock timer, lock hook
;;   registration (`leff-sec-register-lock-hook'), and manual lock
;;   command (`leff-sec-lock-now').
;; - `leff-sec-ensure-nsm': guarantees `network-security-level' is at
;;   least `medium' (or higher per `leff-sec-min-nsm-level') prior to
;;   network requests.

;;; Code:

(require 'nsm)
(require 'leff-i18n)

;; Forward declarations for variables that may be absent on Emacs 27.2
;; or live in unloaded built-in libraries.
(defvar kill-transform-function)
(defvar desktop-save-buffer)
(defvar org-confirm-babel-evaluate)

;; ============================================================================
;; Localization Keys
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((sec-nsm-raised        . "LEFF: Network security level raised from %s to %s.")
   (sec-nsm-invalid-level . "Invalid NSM security level: %s")
   (sec-invalid-policy    . "Invalid key cache policy: %s")
   (sec-invalid-timeout   . "Key cache timeout must be a positive integer (minutes): %s")
   (sec-lock-hook-error   . "LEFF: Error in security lock hook %s: %s")
   (sec-kill-blocked      . "Copying from a protected LEFF buffer is disabled.")
   (sec-policy-per-action . "Ask every action")
   (sec-policy-timeout    . "Auto-lock after idle timeout")
   (sec-policy-session    . "Keep for entire session")))

(leff-i18n-register-dict
 'ru
 '((sec-nsm-raised        . "LEFF: уровень сетевой безопасности (NSM) повышен с %s до %s.")
   (sec-nsm-invalid-level . "Недопустимый уровень сетевой безопасности NSM: %s")
   (sec-invalid-policy    . "Недопустимая политика кэширования ключа: %s")
   (sec-invalid-timeout   . "Таймаут кэширования ключа должен быть положительным целым числом (в минутах): %s")
   (sec-lock-hook-error   . "LEFF: ошибка в обработчике блокировки %s: %s")
   (sec-kill-blocked      . "Копирование из защищённого буфера LEFF запрещено.")
   (sec-policy-per-action . "Запрашивать при каждом действии")
   (sec-policy-timeout    . "Автоблокировка по простою")
   (sec-policy-session    . "Хранить в течение всей сессии")))

;; ============================================================================
;; Customization & Internal State
;; ============================================================================

(defgroup leff-sec nil
  "Security, memory hygiene, and network hardening settings for LEFF."
  :group 'leff
  :prefix "leff-sec-")

(defvar leff-sec--lock-hooks nil
  "List of zero-argument callback functions invoked when LEFF locks.")

(defvar leff-sec--idle-timer nil
  "Idle timer object used for automatic vault locking.")

(defvar-local leff-sec--hardened-buffer nil
  "Non-nil when the current buffer has been hardened by `leff-sec-harden-buffer'.")

(defvar leff-sec--kill-advice-installed nil
  "Non-nil once kill-ring interception advice has been installed.")

(defcustom leff-sec-key-cache-policy 'timeout
  "Policy controlling how long LEFF may cache the master key in memory.
Supported values:
- `per-action': never cache; prompt for the passphrase on each action.
- `timeout': cache in memory and lock automatically after
  `leff-sec-key-timeout-minutes' of Emacs idle time.
- `session': cache until `leff-sec-lock-now' is invoked or Emacs exits."
  :type '(choice (const :tag "Ask every action" per-action)
                 (const :tag "Auto-lock after idle timeout" timeout)
                 (const :tag "Keep for entire Emacs session" session))
  :set (lambda (sym val)
         (unless (memq val '(per-action timeout session))
           (user-error "%s" (leff-t 'sec-invalid-policy val)))
         (set-default sym val)
         (when (fboundp 'leff-sec-arm-lock-timer)
           (leff-sec-arm-lock-timer)))
  :group 'leff-sec)

(defcustom leff-sec-key-timeout-minutes 15
  "Idle time in minutes before auto-locking when policy is `timeout'.
Must be a positive integer."
  :type 'integer
  :set (lambda (sym val)
         (unless (and (integerp val) (> val 0))
           (user-error "%s" (leff-t 'sec-invalid-timeout val)))
         (set-default sym val)
         (when (fboundp 'leff-sec-arm-lock-timer)
           (leff-sec-arm-lock-timer)))
  :group 'leff-sec)

(defcustom leff-sec-min-nsm-level 'medium
  "Minimum `network-security-level' enforced by `leff-sec-ensure-nsm'.
Must be `medium', `high', or `paranoid'."
  :type '(choice (const :tag "Medium" medium)
                 (const :tag "High" high)
                 (const :tag "Paranoid" paranoid))
  :group 'leff-sec)

;; ============================================================================
;; Kill-Ring & Clipboard Leakage Guards
;; ============================================================================

(defun leff-sec--block-kill-transform (_string)
  "Reject saving strings to `kill-ring' from hardened buffers.
Used as buffer-local `kill-transform-function' on Emacs 28+."
  nil)

(defun leff-sec--guard-kill-new (orig-fn string &optional replace)
  "Around advice for `kill-new' blocking leakage from hardened buffers.
Calls ORIG-FN with STRING and REPLACE only when the current buffer is
not hardened."
  (if leff-sec--hardened-buffer
      (progn
        (unless (string-prefix-p " " (buffer-name))
          (message "%s" (leff-t 'sec-kill-blocked)))
        nil)
    (funcall orig-fn string replace)))

(defun leff-sec--guard-kill-append (orig-fn string before-p)
  "Around advice for `kill-append' blocking leakage from hardened buffers.
Calls ORIG-FN with STRING and BEFORE-P only when the current buffer is
not hardened."
  (if leff-sec--hardened-buffer
      (progn
        (unless (string-prefix-p " " (buffer-name))
          (message "%s" (leff-t 'sec-kill-blocked)))
        nil)
    (funcall orig-fn string before-p)))

(defun leff-sec--install-kill-guards ()
  "Ensure `kill-new' and `kill-append' advice is installed."
  (unless leff-sec--kill-advice-installed
    (advice-add 'kill-new :around #'leff-sec--guard-kill-new)
    (advice-add 'kill-append :around #'leff-sec--guard-kill-append)
    (setq leff-sec--kill-advice-installed t)))

;; ============================================================================
;; Buffer & Memory Hygiene
;; ============================================================================

(defun leff-sec-buffer-hardened-p (&optional buffer)
  "Return non-nil if BUFFER (default current buffer) is hardened."
  (let ((buf (if buffer (get-buffer buffer) (current-buffer))))
    (and (buffer-live-p buf)
         (buffer-local-value 'leff-sec--hardened-buffer buf))))

;;;###autoload
(defun leff-sec-harden-buffer (&optional buffer)
  "Apply runtime security hardening to BUFFER (defaults to current buffer).
Locally disables auto-saving, backup files, lockfiles, undo recording
\(including `undo-tree-mode' if active), file-local variables, and
file-local evaluation, and prevents buffer contents from leaking into
`kill-ring' or system clipboards.

Returns the hardened buffer."
  (let ((buf (if buffer (get-buffer buffer) (current-buffer))))
    (unless (buffer-live-p buf)
      (error "%s" (leff-t 'err-not-found)))
    (leff-sec--install-kill-guards)
    (with-current-buffer buf
      ;; Disable auto-saving and clear any active auto-save file name.
      (when (fboundp 'auto-save-mode)
        (auto-save-mode -1))
      (setq-local auto-save-default nil)
      (setq-local buffer-auto-save-file-name nil)

      ;; Disable backups, lockfiles, desktop persistence, and VC hooks.
      (setq-local make-backup-files nil)
      (setq-local backup-inhibited t)
      (setq-local create-lockfiles nil)
      (setq-local desktop-save-buffer nil)
      (setq-local vc-handled-backends nil)

      ;; Disable undo-tree (if installed and active) and standard undo.
      (when (and (boundp 'undo-tree-mode)
                 (symbol-value 'undo-tree-mode)
                 (fboundp 'undo-tree-mode))
        (funcall 'undo-tree-mode -1))
      (buffer-disable-undo buf)
      (setq-local buffer-undo-list t)

      ;; Prohibit local variable and code evaluation.
      (setq-local enable-local-variables nil)
      (setq-local enable-local-eval nil)
      (setq-local org-confirm-babel-evaluate t)

      ;; Prevent leakage into kill-ring and OS clipboard/primary selections.
      (setq-local kill-transform-function #'leff-sec--block-kill-transform)
      (setq-local interprogram-cut-function nil)
      (setq-local select-enable-clipboard nil)
      (setq-local select-enable-primary nil)
      (setq-local select-active-regions nil)

      (setq-local leff-sec--hardened-buffer t))
    buf))

(defun leff-sec-wipe-buffer (&optional buffer)
  "Overwrite the contents and gap memory of BUFFER with NUL bytes, then erase.
If BUFFER is nil, operate on the current buffer.  Safely handles
narrowed and read-only buffers without creating undo records.
Returns nil."
  (let ((buf (if buffer (get-buffer buffer) (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let ((inhibit-read-only t)
              (inhibit-modification-hooks t)
              (buffer-undo-list t))
          (widen)
          (set-buffer-multibyte nil)
          (let ((orig-bytes (buffer-size)))
            (delete-region (point-min) (point-max))
            (let* ((raw-gap (if (fboundp 'gap-size) (gap-size) orig-bytes))
                   (remaining (max orig-bytes raw-gap)))
              (when (> remaining 0)
                (let* ((chunk-size (min remaining 65536))
                       (zeros (make-string chunk-size 0)))
                  (goto-char (point-min))
                  (while (> remaining 0)
                    (if (>= remaining chunk-size)
                        (progn
                          (insert zeros)
                          (setq remaining (- remaining chunk-size)))
                      (insert (substring zeros 0 remaining))
                      (setq remaining 0)))))))
          (erase-buffer)
          (set-buffer-modified-p nil))))
    nil))

(defmacro leff-sec-with-temp-secret-buffer (&rest body)
  "Evaluate BODY inside a hardened temporary buffer, wiping it on exit.
Creates a hidden temporary buffer, applies `leff-sec-harden-buffer',
and evaluates BODY with that buffer current.  In an `unwind-protect'
cleanup form, overwrites the buffer's contents with NUL bytes via
`leff-sec-wipe-buffer' before killing it.

An optional leading keyword pair may select buffer representation:
  :unibyte FORM   - if FORM evaluates to non-nil, make the buffer unibyte;
                    otherwise multibyte.
  :multibyte FORM - if FORM evaluates to nil, make the buffer unibyte;
                    otherwise multibyte.

Without a leading keyword pair, the buffer starts in default multibyte
mode and BODY may call `set-buffer-multibyte' explicitly."
  (declare (indent 0) (debug t))
  (let ((mode-setup nil)
        (forms body))
    (cond
     ((and (>= (length forms) 2) (eq (car forms) :unibyte))
      (setq mode-setup `((set-buffer-multibyte (not ,(cadr forms))))
            forms (cddr forms)))
     ((and (>= (length forms) 2) (eq (car forms) :multibyte))
      (setq mode-setup `((set-buffer-multibyte (and ,(cadr forms) t)))
            forms (cddr forms))))
    (let ((buf-sym (make-symbol "leff-sec-temp-buf")))
      `(let ((,buf-sym (generate-new-buffer " *leff-secret*")))
         (unwind-protect
             (with-current-buffer ,buf-sym
               ,@mode-setup
               (leff-sec-harden-buffer ,buf-sym)
               ,@forms)
           (when (buffer-live-p ,buf-sym)
             (leff-sec-wipe-buffer ,buf-sym)
             (let ((kill-buffer-query-functions nil))
               (kill-buffer ,buf-sym))))))))

(defun leff-sec-wipe-string (str)
  "Securely zero out string STR in place via `clear-string'.
Does nothing if STR is nil, not a string, empty, or read-only/constant.
Always returns nil so callers may write `(setq s (leff-sec-wipe-string s))'."
  (when (and (stringp str) (> (length str) 0))
    (condition-case nil
        (progn
          (set-text-properties 0 (length str) nil str)
          (clear-string str))
      (error nil)))
  nil)

(defun leff-sec-read-password (prompt &optional confirm default)
  "Read a password using PROMPT without recording minibuffer history.
If PROMPT is nil, uses the localized default vault passphrase prompt.
Optional CONFIRM and DEFAULT are forwarded to `read-passwd'.

Callers should wipe the returned string with `leff-sec-wipe-string'
once it is no longer needed."
  (let ((effective-prompt (or prompt (leff-t 'sec-passphrase-prompt)))
        (history-add-new-input nil)
        (minibuffer-history nil)
        (enable-recursive-minibuffers nil))
    (unwind-protect
        (read-passwd effective-prompt confirm default)
      (clear-this-command-keys t))))

;; ============================================================================
;; Key Cache Policy & Auto-Lock Management
;; ============================================================================

(defun leff-sec-should-cache-key-p ()
  "Return non-nil if `leff-sec-key-cache-policy' allows caching keys."
  (and (memq leff-sec-key-cache-policy '(timeout session)) t))

(defun leff-sec-cancel-lock-timer ()
  "Cancel the active LEFF auto-lock idle timer, if any."
  (when (timerp leff-sec--idle-timer)
    (cancel-timer leff-sec--idle-timer))
  (setq leff-sec--idle-timer nil))

(defun leff-sec--run-lock-hooks ()
  "Invoke all registered lock hooks safely.
Returns non-nil if at least one hook returned a non-nil value."
  (let ((locked-any nil))
    (dolist (fn (copy-sequence leff-sec--lock-hooks))
      (condition-case err
          (when (funcall fn)
            (setq locked-any t))
        (error
         (message "%s" (leff-t 'sec-lock-hook-error
                               fn
                               (error-message-string err))))))
    locked-any))

(defun leff-sec--idle-lock-handler ()
  "Idle timer callback that runs registered lock hooks on inactivity."
  (when (and (eq leff-sec-key-cache-policy 'timeout)
             leff-sec--lock-hooks)
    (when (leff-sec--run-lock-hooks)
      (message "%s" (leff-t 'sec-auto-lock)))))

(defun leff-sec-arm-lock-timer ()
  "Start or refresh the idle auto-lock timer according to current policy.
When `leff-sec-key-cache-policy' is `timeout' and at least one lock
hook is registered, schedules a repeating idle timer via
`run-with-idle-timer' using `leff-sec-key-timeout-minutes'.
Otherwise cancels any active timer.

Returns the active timer object, or nil."
  (leff-sec-cancel-lock-timer)
  (when (and (eq leff-sec-key-cache-policy 'timeout)
             leff-sec--lock-hooks
             (integerp leff-sec-key-timeout-minutes)
             (> leff-sec-key-timeout-minutes 0))
    (setq leff-sec--idle-timer
          (run-with-idle-timer (* leff-sec-key-timeout-minutes 60)
                               t
                               #'leff-sec--idle-lock-handler)))
  leff-sec--idle-timer)

(defun leff-sec-register-lock-hook (fn)
  "Register zero-argument callback FN to be invoked on vault lock.
FN should wipe any cached keys or secrets held by its subsystem and
return non-nil if an active session/key was cleared (used to avoid
redundant idle-lock notifications when already locked).

Updates the idle auto-lock timer if needed and returns FN."
  (unless (or (functionp fn) (symbolp fn))
    (signal 'wrong-type-argument (list 'functionp fn)))
  (unless (member fn leff-sec--lock-hooks)
    (setq leff-sec--lock-hooks (append leff-sec--lock-hooks (list fn))))
  (leff-sec-arm-lock-timer)
  fn)

(defun leff-sec-unregister-lock-hook (fn)
  "Unregister previously registered lock callback FN."
  (setq leff-sec--lock-hooks (delete fn leff-sec--lock-hooks))
  (leff-sec-arm-lock-timer)
  nil)

(defun leff-sec-set-key-cache-policy (policy &optional timeout-minutes)
  "Set key cache POLICY (`per-action', `timeout', or `session').
When optional TIMEOUT-MINUTES is non-nil, also update
`leff-sec-key-timeout-minutes'.  If switching to `per-action',
immediately locks any currently cached secrets."
  (unless (memq policy '(per-action timeout session))
    (user-error "%s" (leff-t 'sec-invalid-policy policy)))
  (when timeout-minutes
    (unless (and (integerp timeout-minutes) (> timeout-minutes 0))
      (user-error "%s" (leff-t 'sec-invalid-timeout timeout-minutes)))
    (setq leff-sec-key-timeout-minutes timeout-minutes))
  (setq leff-sec-key-cache-policy policy)
  (when (eq policy 'per-action)
    (leff-sec-lock-now t))
  (leff-sec-arm-lock-timer)
  policy)

;;;###autoload
(defun leff-sec-lock-now (&optional silent)
  "Immediately lock LEFF by running all registered lock hooks.
Unless SILENT is non-nil, displays a localized confirmation message.
Returns t."
  (interactive)
  (leff-sec--run-lock-hooks)
  (clear-this-command-keys t)
  (unless silent
    (message "%s" (leff-t 'sec-vault-locked)))
  t)

(defun leff-sec--on-kill-emacs ()
  "Silently wipe cached secrets and cancel timers before Emacs exits."
  (leff-sec-cancel-lock-timer)
  (leff-sec-lock-now t))

(add-hook 'kill-emacs-hook #'leff-sec--on-kill-emacs)

;; ============================================================================
;; Network Security Manager (NSM) Enforcement
;; ============================================================================

(defun leff-sec--nsm-level-rank (level)
  "Return numeric rank for NSM security LEVEL, or -1 if unrecognized."
  (cond
   ((eq level 'low) 0)
   ((eq level 'medium) 1)
   ((eq level 'high) 2)
   ((eq level 'paranoid) 3)
   (t -1)))

;;;###autoload
(defun leff-sec-ensure-nsm (&optional min-level)
  "Ensure Emacs Network Security Manager enforces at least MIN-LEVEL.
MIN-LEVEL defaults to `leff-sec-min-nsm-level' and is never permitted
to drop below `medium'.  If `network-security-level' is currently
weaker than required, raises it and logs a localized notice.

Returns the active `network-security-level'."
  (require 'nsm)
  (let* ((requested (or min-level leff-sec-min-nsm-level 'medium))
         (req-rank (leff-sec--nsm-level-rank requested))
         (medium-rank (leff-sec--nsm-level-rank 'medium)))
    (when (< req-rank 0)
      (error "%s" (leff-t 'sec-nsm-invalid-level requested)))
    (when (< req-rank medium-rank)
      (setq requested 'medium
            req-rank medium-rank))
    (let* ((current (if (boundp 'network-security-level)
                        network-security-level
                      nil))
           (cur-rank (leff-sec--nsm-level-rank current)))
      (when (< cur-rank req-rank)
        (setq network-security-level requested)
        (message "%s" (leff-t 'sec-nsm-raised
                              (or current 'unset)
                              requested))))
    network-security-level))

(provide 'leff-sec)

;;; leff-sec.el ends here
