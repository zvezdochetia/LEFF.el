;;; leff-mod-calendar.el --- Task, deadline and production calendar module for LEFF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 LEFF Contributors
;;
;; This file is part of LEFF (Personal Cross-Platform ERP System).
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

;; Org Mode task and deadline organizer built on top of LEFF's
;; international production calendar engine (`leff-time') and encrypted
;; vault (`leff-vault').
;;
;; Targets GNU Emacs 27.2+ (desktop GUI/TTY and Android) with zero
;; external dependencies and zero Unicode pseudographics.
;;
;; Key features:
;; - Encrypted `.org' storage inside `leff-vault' (`org/tasks.org' and
;;   `org/deadlines.org') without ever writing plaintext to disk.
;; - Hardened in-memory Org editor `leff-calendar-edit-org' with
;;   `leff-sec-harden-buffer' and a buffer-local `write-contents-functions'
;;   hook that saves directly back to `leff-vault' on `C-x C-s'.
;; - Quick task/deadline creation and DONE toggling via hardened widget
;;   forms.
;; - Main dashboard showing today's production calendar status,
;;   remaining workdays in the current month and quarter, and upcoming
;;   deadlines with automatic workday shifting via `leff-time-shift-deadline'.
;; - Production calendar management screen for base weekend days,
;;   built-in Emacs `holidays' toggle, `.ics'/`.eld' holiday pack import,
;;   and manual date overrides (`holiday', `workday', `short') with
;;   `:calendar-updated' publication on `leff-bus'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'widget)
(require 'wid-edit)
(require 'org)
(require 'calendar)
(require 'holidays)
(require 'leff-i18n)
(require 'leff-time)
(require 'leff-sec)
(require 'leff-vault)
(require 'leff-bus)
(require 'leff-ui)
(require 'leff-forms)

;; ============================================================================
;; 1. Localization
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((cal-title                    . "Calendar and Tasks")
   (cal-prod-title               . "Production Calendar")
   (cal-form-add-title           . "New Task / Deadline")
   (cal-form-override-title      . "Manual Date Override")
   (cal-form-import-title        . "Import Holiday Calendar (.ics / .eld)")
   (cal-sec-today                . "Today and Workday Counters")
   (cal-sec-deadlines            . "Upcoming Deadlines and Tasks")
   (cal-sec-actions              . "Actions")
   (cal-sec-weekends             . "Base Weekly Weekend Days")
   (cal-sec-emacs-holidays       . "Built-in Emacs Holidays")
   (cal-sec-packs                . "Imported Calendar Packs")
   (cal-sec-overrides            . "Manual Date Overrides")
   (cal-today-label              . "Today:")
   (cal-status-label             . "Day status:")
   (cal-note-label               . "Note:")
   (cal-rem-month                . "Remaining workdays (month):")
   (cal-rem-quarter              . "Remaining workdays (quarter):")
   (cal-shift-dir-label          . "Deadline shift:")
   (cal-shift-next               . "Next workday")
   (cal-shift-prev               . "Prev workday")
   (cal-btn-add                  . "+ Task/Deadline")
   (cal-btn-open-tasks           . "Open tasks.org")
   (cal-btn-open-deadlines       . "Open deadlines.org")
   (cal-btn-production           . "Production Calendar")
   (cal-btn-emacs-cal            . "Emacs Calendar")
   (cal-btn-back                 . "Back to Calendar")
   (cal-btn-save                 . "Save")
   (cal-btn-cancel               . "Cancel")
   (cal-btn-done                 . "Done")
   (cal-btn-reopen               . "Reopen")
   (cal-btn-import               . "Import .ics / .eld")
   (cal-btn-add-override         . "+ Manual Override")
   (cal-btn-remove               . "Remove")
   (cal-btn-toggle-emacs-hols    . "Use Emacs holidays:")
   (cal-btn-preset-sat-sun       . "Sat + Sun")
   (cal-btn-preset-fri-sat       . "Fri + Sat")
   (cal-on                       . "ON")
   (cal-off                      . "OFF")
   (cal-no-deadlines             . "No active tasks or deadlines found.")
   (cal-overdue-tag              . "OVERDUE")
   (cal-today-tag                . "TODAY")
   (cal-in-days                  . "in %d d.")
   (cal-days-ago                 . "%d d. ago")
   (cal-shifted-to               . "-> workday %s")
   (cal-show-done-label          . "Completed items:")
   (cal-show-done-on             . "Shown")
   (cal-show-done-off            . "Hidden")
   (cal-field-target             . "Target file:")
   (cal-target-deadlines         . "deadlines.org")
   (cal-target-tasks             . "tasks.org")
   (cal-field-title              . "Title:")
   (cal-field-date               . "Date (YYYY-MM-DD):")
   (cal-field-date-kind          . "Date type:")
   (cal-kind-deadline            . "DEADLINE")
   (cal-kind-scheduled           . "SCHEDULED")
   (cal-kind-none                . "No date")
   (cal-field-priority           . "Priority:")
   (cal-prio-none                . "None")
   (cal-field-tags               . "Tags (colon-sep):")
   (cal-field-notes              . "Notes:")
   (cal-field-status             . "Day status:")
   (cal-field-override-note      . "Explanation:")
   (cal-field-format             . "Format:")
   (cal-field-source             . "Source:")
   (cal-source-vault             . "Vault path")
   (cal-source-file              . "Local file")
   (cal-field-path               . "Path:")
   (cal-field-pack-name          . "Pack name (optional):")
   (cal-hint-date                . "Format YYYY-MM-DD, e.g. %s")
   (cal-hint-org-editor          . "LEFF Vault Org: C-x C-s saves encrypted to %s (no plaintext on disk)")
   (cal-msg-saved-org            . "Saved encrypted Org buffer to vault: %s")
   (cal-msg-task-added           . "Added entry to %s.")
   (cal-msg-task-toggled         . "Updated task state in %s.")
   (cal-msg-override-saved       . "Saved manual override for %s (%s).")
   (cal-msg-override-removed     . "Removed override for %s.")
   (cal-msg-pack-imported        . "Imported calendar pack: %s")
   (cal-msg-pack-removed         . "Removed calendar pack: %s")
   (cal-msg-no-packs             . "No external calendar packs imported yet.")
   (cal-msg-no-overrides         . "No manual date overrides configured.")
   (cal-pack-meta                . "[%s] %d dates, %d rules")
   (cal-err-title-required       . "Title is required.")
   (cal-err-date-invalid         . "Invalid date (expected YYYY-MM-DD): %s")
   (cal-err-path-required        . "File or vault path is required.")
   (cal-err-file-not-found       . "File not found: %s")
   (cal-err-vault-read           . "Could not read %s from vault: %s")
   (cal-err-vault-write          . "Could not write %s to vault: %s")
   (cal-err-weekend-toggle       . "Cannot update weekend days: %s")
   (cal-help-main                . "Manage encrypted Org tasks and deadlines with production calendar awareness. Deadlines falling on weekends or holidays automatically display their shifted working date. Press [1] to add a task or deadline, [2]/[3] to edit Org files safely in memory (C-x C-s saves directly to the encrypted vault), [4] to configure the production calendar, or [5] to open Emacs Calendar.")
   (cal-help-prod                . "Configure base weekly weekend days, toggle Emacs built-in holidays, import external .ics or .eld holiday packs, and set manual date overrides (holiday, workday, short). All changes are persisted in the encrypted vault and broadcast via :calendar-updated.")))

(leff-i18n-register-dict
 'ru
 '((cal-title                    . "Календарь и задачи")
   (cal-prod-title               . "Производственный календарь")
   (cal-form-add-title           . "Новая задача / срок")
   (cal-form-override-title      . "Ручная правка даты")
   (cal-form-import-title        . "Импорт календаря праздников (.ics / .eld)")
   (cal-sec-today                . "Сегодня и рабочие дни")
   (cal-sec-deadlines            . "Ближайшие дедлайны и задачи")
   (cal-sec-actions              . "Действия")
   (cal-sec-weekends             . "Базовые выходные дни недели")
   (cal-sec-emacs-holidays       . "Стандартные праздники Emacs")
   (cal-sec-packs                . "Импортированные календари")
   (cal-sec-overrides            . "Ручные правки дат")
   (cal-today-label              . "Сегодня:")
   (cal-status-label             . "Статус дня:")
   (cal-note-label               . "Пояснение:")
   (cal-rem-month                . "Осталось рабочих дней (месяц):")
   (cal-rem-quarter              . "Осталось рабочих дней (квартал):")
   (cal-shift-dir-label          . "Перенос срока:")
   (cal-shift-next               . "На след. рабочий")
   (cal-shift-prev               . "На пред. рабочий")
   (cal-btn-add                  . "+ Задача/Срок")
   (cal-btn-open-tasks           . "Открыть tasks.org")
   (cal-btn-open-deadlines       . "Открыть deadlines.org")
   (cal-btn-production           . "Производственный календарь")
   (cal-btn-emacs-cal            . "Календарь Emacs")
   (cal-btn-back                 . "Назад в Календарь")
   (cal-btn-save                 . "Сохранить")
   (cal-btn-cancel               . "Отмена")
   (cal-btn-done                 . "Готово")
   (cal-btn-reopen               . "Вернуть")
   (cal-btn-import               . "Импорт .ics / .eld")
   (cal-btn-add-override         . "+ Правка даты")
   (cal-btn-remove               . "Удалить")
   (cal-btn-toggle-emacs-hols    . "Праздники Emacs (holidays):")
   (cal-btn-preset-sat-sun       . "Сб + Вс")
   (cal-btn-preset-fri-sat       . "Пт + Сб")
   (cal-on                       . "ВКЛ")
   (cal-off                      . "ВЫКЛ")
   (cal-no-deadlines             . "Активных задач и дедлайнов пока нет.")
   (cal-overdue-tag              . "ПРОСРОЧЕНО")
   (cal-today-tag                . "СЕГОДНЯ")
   (cal-in-days                  . "через %d дн.")
   (cal-days-ago                 . "%d дн. назад")
   (cal-shifted-to               . "-> раб. день %s")
   (cal-show-done-label          . "Завершённые:")
   (cal-show-done-on             . "Показаны")
   (cal-show-done-off            . "Скрыты")
   (cal-field-target             . "Файл назначения:")
   (cal-target-deadlines         . "deadlines.org")
   (cal-target-tasks             . "tasks.org")
   (cal-field-title              . "Заголовок:")
   (cal-field-date               . "Дата (YYYY-MM-DD):")
   (cal-field-date-kind          . "Тип даты:")
   (cal-kind-deadline            . "DEADLINE")
   (cal-kind-scheduled           . "SCHEDULED")
   (cal-kind-none                . "Без даты")
   (cal-field-priority           . "Приоритет:")
   (cal-prio-none                . "Нет")
   (cal-field-tags               . "Теги (через двоеточие):")
   (cal-field-notes              . "Заметки:")
   (cal-field-status             . "Статус дня:")
   (cal-field-override-note      . "Пояснение:")
   (cal-field-format             . "Формат:")
   (cal-field-source             . "Источник:")
   (cal-source-vault             . "Путь в сейфе")
   (cal-source-file              . "Локальный файл")
   (cal-field-path               . "Путь:")
   (cal-field-pack-name          . "Название пакета (необяз.):")
   (cal-hint-date                . "Формат YYYY-MM-DD, например %s")
   (cal-hint-org-editor          . "LEFF Сейф Org: C-x C-s шифрует и сохраняет в %s (без записи на диск в открытом виде)")
   (cal-msg-saved-org            . "Зашифрованный Org-буфер сохранён в сейф: %s")
   (cal-msg-task-added           . "Запись добавлена в %s.")
   (cal-msg-task-toggled         . "Статус задачи обновлён в %s.")
   (cal-msg-override-saved       . "Правка для даты %s (%s) сохранена.")
   (cal-msg-override-removed     . "Правка для даты %s удалена.")
   (cal-msg-pack-imported        . "Импортирован календарь: %s")
   (cal-msg-pack-removed         . "Удалён календарь: %s")
   (cal-msg-no-packs             . "Внешние календари праздников ещё не импортированы.")
   (cal-msg-no-overrides         . "Ручные правки дат не заданы.")
   (cal-pack-meta                . "[%s] дат: %d, правил: %d")
   (cal-err-title-required       . "Необходимо указать заголовок.")
   (cal-err-date-invalid         . "Некорректная дата (ожидается YYYY-MM-DD): %s")
   (cal-err-path-required        . "Необходимо указать путь к файлу или в сейфе.")
   (cal-err-file-not-found       . "Файл не найден: %s")
   (cal-err-vault-read           . "Не удалось прочитать %s из сейфа: %s")
   (cal-err-vault-write          . "Не удалось записать %s в сейф: %s")
   (cal-err-weekend-toggle       . "Не удалось изменить выходные дни: %s")
   (cal-help-main                . "Органайзер зашифрованных Org-задач и дедлайнов с учётом производственного календаря. Если срок попадает на выходной или праздник, рядом автоматически показывается перенесённый рабочий день. Нажмите [1] для добавления задачи/срока, [2]/[3] для безопасного редактирования Org-файлов в памяти (C-x C-s сохраняет напрямую в сейф), [4] для настройки производственного календаря или [5] для открытия календаря Emacs.")
   (cal-help-prod                . "Настройка базовых выходных дней недели, включение/отключение стандартных праздников Emacs, импорт внешних календарей (.ics или .eld) и ручные правки дат (праздник, рабочий, сокращённый). Все изменения сохраняются в зашифрованном сейфе и публикуют событие :calendar-updated.")))

;; ============================================================================
;; 2. Customization and Internal State
;; ============================================================================

(defgroup leff-mod-calendar nil
  "Org Mode task, deadline, and production calendar settings for LEFF."
  :group 'leff
  :prefix "leff-mod-calendar-")

(defcustom leff-mod-calendar-tasks-path "org/tasks.org"
  "Logical vault path for the tasks Org file."
  :type 'string
  :group 'leff-mod-calendar)

(defcustom leff-mod-calendar-deadlines-path "org/deadlines.org"
  "Logical vault path for the deadlines Org file."
  :type 'string
  :group 'leff-mod-calendar)

(defcustom leff-mod-calendar-state-path "calendar/state.eld"
  "Logical vault path for persisted `leff-time' production calendar state."
  :type 'string
  :group 'leff-mod-calendar)

(defcustom leff-mod-calendar-shift-direction 'next
  "Default direction for shifting non-working deadlines (`next' or `prev')."
  :type '(choice (const :tag "Next workday" next)
                 (const :tag "Previous workday" prev))
  :group 'leff-mod-calendar)

(defcustom leff-mod-calendar-max-items 20
  "Maximum number of upcoming tasks/deadlines shown on the main screen."
  :type 'integer
  :group 'leff-mod-calendar)

(defvar leff-mod-calendar--show-done-p nil
  "When non-nil, include DONE items in the main calendar list.")

(defvar leff-mod-calendar--state-loaded-p nil
  "Non-nil once persisted production calendar state has been loaded.")

(defvar leff-mod-calendar--open-org-buffers nil
  "List of live hardened Org buffers opened via `leff-calendar-edit-org'.")

(defvar-local leff-mod-calendar--vault-path nil
  "Logical vault path associated with an in-memory encrypted Org buffer.")

;; ============================================================================
;; 3. Vault Persistence for Production Calendar State & Org Files
;; ============================================================================

(defun leff-mod-calendar--default-org-content (logical-path)
  "Return initial Org header content for a newly created LOGICAL-PATH."
  (let ((title (if (string= logical-path leff-mod-calendar-deadlines-path)
                   "LEFF Deadlines"
                 "LEFF Tasks")))
    (format "#+TITLE: %s\n#+TODO: TODO | DONE\n\n" title)))

(defun leff-mod-calendar-read-org (logical-path)
  "Read Org file LOGICAL-PATH from `leff-vault', or return default header."
  (condition-case err
      (if (leff-vault-exists-p logical-path)
          (leff-vault-read-string logical-path)
        (leff-mod-calendar--default-org-content logical-path))
    (error
     (message "%s" (leff-t 'cal-err-vault-read
                           logical-path
                           (error-message-string err)))
     "")))

(defun leff-mod-calendar-write-org (logical-path content)
  "Write Org CONTENT to LOGICAL-PATH in `leff-vault' and publish bus event."
  (condition-case err
      (progn
        (leff-vault-write-string logical-path content)
        (leff-bus-publish :calendar-updated
                          :reason :org-saved
                          :path logical-path)
        t)
    (error
     (message "%s" (leff-t 'cal-err-vault-write
                           logical-path
                           (error-message-string err)))
     nil)))

(defun leff-mod-calendar-load-state (&optional force)
  "Load production calendar state from `leff-vault' into `leff-time'.
Does nothing if already loaded unless FORCE is non-nil."
  (when (or force (not leff-mod-calendar--state-loaded-p))
    (condition-case nil
        (when (leff-vault-exists-p leff-mod-calendar-state-path)
          (let ((raw (leff-vault-read-string leff-mod-calendar-state-path)))
            (when (and (stringp raw) (not (string-empty-p (string-trim raw))))
              (leff-time-deserialize-state raw))))
      (error nil))
    (setq leff-mod-calendar--state-loaded-p t)))

(defun leff-mod-calendar-save-state ()
  "Persist current `leff-time' production calendar state to `leff-vault'."
  (condition-case err
      (progn
        (leff-vault-write-string leff-mod-calendar-state-path
                                 (leff-time-serialize-state))
        t)
    (error
     (message "%s" (leff-t 'cal-err-vault-write
                           leff-mod-calendar-state-path
                           (error-message-string err)))
     nil)))

;; ============================================================================
;; 4. Hardened In-Memory Org Editor (`leff-calendar-edit-org')
;; ============================================================================

(defun leff-mod-calendar--org-buffer-name (logical-path)
  "Return the buffer name for editing LOGICAL-PATH in memory."
  (format "*LEFF Org: %s*" logical-path))

(defun leff-mod-calendar--write-org-buffer-to-vault ()
  "Buffer-local `write-contents-functions' hook saving to `leff-vault'.
Returns t so Emacs never writes plaintext to disk."
  (when leff-mod-calendar--vault-path
    (let ((path leff-mod-calendar--vault-path)
          (content (buffer-substring-no-properties (point-min) (point-max))))
      (when (leff-mod-calendar-write-org path content)
        (set-buffer-modified-p nil)
        (message "%s" (leff-t 'cal-msg-saved-org path))))
    t))

(defun leff-mod-calendar--on-org-buffer-kill ()
  "Wipe decrypted Org buffer contents from memory when killed."
  (setq leff-mod-calendar--open-org-buffers
        (delq (current-buffer) leff-mod-calendar--open-org-buffers))
  (leff-sec-wipe-buffer (current-buffer)))

(defun leff-mod-calendar--wipe-all-org-buffers (&rest _args)
  "Wipe and kill all open decrypted Org buffers on vault lock."
  (dolist (buf (copy-sequence leff-mod-calendar--open-org-buffers))
    (when (buffer-live-p buf)
      (leff-sec-wipe-buffer buf)
      (let ((kill-buffer-query-functions nil))
        (kill-buffer buf))))
  (setq leff-mod-calendar--open-org-buffers nil)
  (setq leff-mod-calendar--state-loaded-p nil)
  t)

;;;###autoload
(defun leff-calendar-edit-org (logical-path)
  "Open encrypted Org file LOGICAL-PATH in a hardened `org-mode' buffer.
Applies `leff-sec-harden-buffer' and installs a buffer-local
`write-contents-functions' hook so `C-x C-s' encrypts and saves directly
back via `leff-vault-write-string' without creating a plaintext file on disk."
  (interactive
   (list (completing-read "Vault Org path: "
                          (list leff-mod-calendar-tasks-path
                                leff-mod-calendar-deadlines-path)
                          nil nil leff-mod-calendar-tasks-path)))
  (let* ((buf-name (leff-mod-calendar--org-buffer-name logical-path))
         (existing (get-buffer buf-name)))
    (if (buffer-live-p existing)
        (switch-to-buffer existing)
      (let ((content (leff-mod-calendar-read-org logical-path))
            (buf (get-buffer-create buf-name)))
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert content))
          (org-mode)
          (leff-sec-harden-buffer buf)
          (setq-local buffer-file-name nil)
          (setq-local leff-mod-calendar--vault-path logical-path)
          (setq-local header-line-format
                      (propertize (leff-t 'cal-hint-org-editor logical-path)
                                  'face 'bold))
          (add-hook 'write-contents-functions
                    #'leff-mod-calendar--write-org-buffer-to-vault nil t)
          (add-hook 'kill-buffer-hook
                    #'leff-mod-calendar--on-org-buffer-kill nil t)
          (set-buffer-modified-p nil)
          (goto-char (point-min)))
        (cl-pushnew buf leff-mod-calendar--open-org-buffers)
        (switch-to-buffer buf)
        buf))))

;; ============================================================================
;; 5. Org Parsing, Formatting, and Task Toggling (In-Memory Only)
;; ============================================================================

(defun leff-mod-calendar--parse-org-entries (text logical-path)
  "Parse Org headlines with optional DEADLINE/SCHEDULED dates from TEXT.
Returns a list of plists with keys `:path', `:line', `:level', `:todo',
`:done-p', `:priority', `:title', `:tags', `:date', `:date-kind'."
  (let ((entries nil))
    (when (and (stringp text) (not (string-empty-p text)))
      (leff-sec-with-temp-secret-buffer
        (insert text)
        (goto-char (point-min))
        (let ((lines (split-string text "\n"))
              (line-no 0)
              (current nil))
          (dolist (line lines)
            (setq line-no (1+ line-no))
            (cond
             ;; Org headline: "* TODO [#A] Title :tag1:tag2:"
             ((string-match
               "^\\(\\*+\\)[ \t]+\\(?:\\(TODO\\|DONE\\|NEXT\\|WAITING\\|CANCELLED\\)[ \t]+\\)?\\(?:\\(\\[#[A-Z]\\]\\)[ \t]+\\)?\\(.*?\\)\\(?:[ \t]+\\(:[[:alnum:]_@#%:]+:\\)\\)?[ \t]*$"
               line)
              (when current
                (push current entries))
              (let* ((stars (match-string 1 line))
                     (todo (match-string 2 line))
                     (prio (match-string 3 line))
                     (title (string-trim (or (match-string 4 line) "")))
                     (tags (match-string 5 line))
                     (done-p (and todo (member todo '("DONE" "CANCELLED")))))
                (setq current (list :path logical-path
                                    :line line-no
                                    :level (length stars)
                                    :todo todo
                                    :done-p (not (null done-p))
                                    :priority prio
                                    :title title
                                    :tags tags
                                    :date nil
                                    :date-kind nil))))
             ;; Planning line with DEADLINE or SCHEDULED
             ((and current
                   (null (plist-get current :date))
                   (string-match
                    "\\(DEADLINE\\|SCHEDULED\\):[ \t]*<\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)"
                    line))
              (let ((kind (match-string 1 line))
                    (iso (match-string 2 line)))
                (when (leff-time-parse-date iso t)
                  (setq current (plist-put current :date iso))
                  (setq current (plist-put current :date-kind
                                           (if (string= kind "DEADLINE")
                                               'deadline
                                             'scheduled))))))))
          (when current
            (push current entries)))))
    (nreverse entries)))

(defun leff-mod-calendar--load-all-entries ()
  "Load and sort entries from `deadlines.org' and `tasks.org'."
  (let* ((d-text (leff-mod-calendar-read-org leff-mod-calendar-deadlines-path))
         (t-text (leff-mod-calendar-read-org leff-mod-calendar-tasks-path))
         (all (append (leff-mod-calendar--parse-org-entries
                       d-text leff-mod-calendar-deadlines-path)
                      (leff-mod-calendar--parse-org-entries
                       t-text leff-mod-calendar-tasks-path)))
         (filtered (if leff-mod-calendar--show-done-p
                       all
                     (cl-remove-if (lambda (e) (plist-get e :done-p)) all))))
    (sort filtered
          (lambda (a b)
            (let ((da (plist-get a :date))
                  (db (plist-get b :date))
                  (done-a (plist-get a :done-p))
                  (done-b (plist-get b :done-p)))
              (cond
               ((and (not done-a) done-b) t)
               ((and done-a (not done-b)) nil)
               ((and da db) (string< da db))
               ((and da (not db)) t)
               ((and (not da) db) nil)
               (t (string< (or (plist-get a :title) "")
                           (or (plist-get b :title) "")))))))))

(defun leff-mod-calendar--format-org-entry (title &optional date date-kind priority tags notes)
  "Format a single Org entry string from its fields."
  (let* ((prio-part (if (and (stringp priority)
                             (not (string-empty-p (string-trim priority))))
                        (format "[#%s] " (upcase (string-trim priority)))
                      ""))
         (clean-tags (when (and (stringp tags)
                                (not (string-empty-p (string-trim tags))))
                       (let* ((raw (string-trim tags))
                              (parts (split-string raw "[: ,]+" t)))
                         (when parts
                           (concat " :" (string-join parts ":") ":")))))
         (headline (format "* TODO %s%s%s\n"
                           prio-part
                           (string-trim title)
                           (or clean-tags "")))
         (planning
          (when (and (stringp date)
                     (leff-time-parse-date date t)
                     (memq date-kind '(deadline scheduled)))
            (let* ((iso (leff-time-format-date date))
                   (dow (leff-time-day-of-week iso))
                   (dow-short (leff-time-weekday-name dow t))
                   (kw (if (eq date-kind 'deadline) "DEADLINE" "SCHEDULED")))
              (format "  %s: <%s %s>\n" kw iso dow-short))))
         (body (when (and (stringp notes)
                          (not (string-empty-p (string-trim notes))))
                 (concat "  "
                         (replace-regexp-in-string
                          "\n" "\n  " (string-trim notes))
                         "\n"))))
    (concat headline (or planning "") (or body ""))))

(defun leff-mod-calendar-append-entry (logical-path title &optional date date-kind priority tags notes)
  "Append a new Org task/deadline entry to LOGICAL-PATH in `leff-vault'."
  (let* ((existing (leff-mod-calendar-read-org logical-path))
         (entry (leff-mod-calendar--format-org-entry
                 title date date-kind priority tags notes))
         (sep (if (or (string-empty-p existing)
                      (string-suffix-p "\n" existing))
                  ""
                "\n"))
         (updated (concat existing sep entry)))
    (when (leff-mod-calendar-write-org logical-path updated)
      (message "%s" (leff-t 'cal-msg-task-added logical-path))
      t)))

(defun leff-mod-calendar-toggle-entry-done (logical-path line-no)
  "Toggle TODO/DONE state of headline at LINE-NO in LOGICAL-PATH."
  (let* ((text (leff-mod-calendar-read-org logical-path))
         (lines (split-string text "\n"))
         (idx (1- line-no)))
    (when (and (>= idx 0) (< idx (length lines)))
      (let* ((line (nth idx lines))
             (new-line
              (cond
               ((string-match "^\\(\\*+[ \t]+\\)TODO\\([ \t]+\\)" line)
                (replace-match "\\1DONE\\2" t nil line))
               ((string-match "^\\(\\*+[ \t]+\\)DONE\\([ \t]+\\)" line)
                (replace-match "\\1TODO\\2" t nil line))
               ((string-match "^\\(\\*+[ \t]+\\)" line)
                (replace-match "\\1DONE " t nil line))
               (t line))))
        (setf (nth idx lines) new-line)
        (when (leff-mod-calendar-write-org logical-path
                                           (string-join lines "\n"))
          (message "%s" (leff-t 'cal-msg-task-toggled logical-path))
          (leff-ui-refresh)
          t)))))

;; ============================================================================
;; 6. Hardened Forms (Add Task/Deadline, Manual Override, Import Pack)
;; ============================================================================

(defun leff-mod-calendar--insert-form-field (label default &optional size keymap required-p hint)
  "Insert a labeled editable widget field and return the widget."
  (insert leff-ui-indent
          (propertize (format "%-22s" label) 'face 'leff-forms-label-face)
          (if required-p
              (propertize "* " 'face 'leff-forms-required-face)
            "  "))
  (let ((w (widget-create 'editable-field
                          :size (or size 28)
                          :keymap (or keymap leff-forms-field-keymap)
                          (or default ""))))
    (insert "\n")
    (when (and (stringp hint) (not (string-empty-p hint)))
      (insert leff-ui-indent
              (make-string 24 ?\s)
              (propertize hint 'face 'leff-forms-hint-face)
              "\n"))
    w))

(defun leff-mod-calendar-open-add-form (&optional initial-target)
  "Open a hardened form to add a new task or deadline to `leff-vault'."
  (interactive)
  (let ((target (or initial-target leff-mod-calendar-deadlines-path))
        (date-kind 'deadline)
        (priority "")
        (w-title nil)
        (w-date nil)
        (w-tags nil)
        (w-notes nil)
        (err-msg nil))
    (cl-labels
        ((render-form
          ()
          (leff-ui-render
           'calendar-add-form
           (leff-t 'cal-form-add-title)
           (lambda ()
             (leff-ui-section-header (leff-t 'cal-form-add-title))
             (when err-msg
               (insert leff-ui-indent
                       (propertize err-msg 'face 'leff-forms-error-face)
                       "\n\n"))
             ;; Target file selector
             (insert leff-ui-indent
                     (propertize (format "%-22s  " (leff-t 'cal-field-target))
                                 'face 'leff-forms-label-face))
             (leff-ui-action-button
              nil (leff-t 'cal-target-deadlines)
              (lambda ()
                (setq target leff-mod-calendar-deadlines-path)
                (render-form))
              (string= target leff-mod-calendar-deadlines-path))
             (insert " ")
             (leff-ui-action-button
              nil (leff-t 'cal-target-tasks)
              (lambda ()
                (setq target leff-mod-calendar-tasks-path)
                (render-form))
              (string= target leff-mod-calendar-tasks-path))
             (insert "\n\n")

             ;; Date kind selector
             (insert leff-ui-indent
                     (propertize (format "%-22s  " (leff-t 'cal-field-date-kind))
                                 'face 'leff-forms-label-face))
             (leff-ui-action-button
              nil (leff-t 'cal-kind-deadline)
              (lambda () (setq date-kind 'deadline) (render-form))
              (eq date-kind 'deadline))
             (insert " ")
             (leff-ui-action-button
              nil (leff-t 'cal-kind-scheduled)
              (lambda () (setq date-kind 'scheduled) (render-form))
              (eq date-kind 'scheduled))
             (insert " ")
             (leff-ui-action-button
              nil (leff-t 'cal-kind-none)
              (lambda () (setq date-kind 'none) (render-form))
              (eq date-kind 'none))
             (insert "\n\n")

             ;; Priority selector
             (insert leff-ui-indent
                     (propertize (format "%-22s  " (leff-t 'cal-field-priority))
                                 'face 'leff-forms-label-face))
             (dolist (p '("" "A" "B" "C"))
               (let ((val p))
                 (leff-ui-action-button
                  nil (if (string-empty-p val)
                          (leff-t 'cal-prio-none)
                        (format "[#%s]" val))
                  (lambda () (setq priority val) (render-form))
                  (string= priority val))
                 (insert " ")))
             (insert "\n\n")

             ;; Editable fields
             (setq w-title
                   (leff-mod-calendar--insert-form-field
                    (leff-t 'cal-field-title) "" 36 nil t))
             (insert "\n")
             (setq w-date
                   (leff-mod-calendar--insert-form-field
                    (leff-t 'cal-field-date)
                    (if (eq date-kind 'none) "" (leff-time-today-iso))
                    14 leff-forms-date-field-keymap nil
                    (leff-t 'cal-hint-date (leff-time-today-iso))))
             (insert "\n")
             (setq w-tags
                   (leff-mod-calendar--insert-form-field
                    (leff-t 'cal-field-tags) "" 28))
             (insert "\n")
             (setq w-notes
                   (leff-mod-calendar--insert-form-field
                    (leff-t 'cal-field-notes) "" 40))
             (insert "\n" leff-ui-indent)
             (leff-ui-action-button
              nil (leff-t 'cal-btn-save)
              (lambda ()
                (let ((title (string-trim (or (widget-value w-title) "")))
                      (date-str (string-trim (or (widget-value w-date) "")))
                      (tags-str (string-trim (or (widget-value w-tags) "")))
                      (notes-str (string-trim (or (widget-value w-notes) ""))))
                  (cond
                   ((string-empty-p title)
                    (setq err-msg (leff-t 'cal-err-title-required))
                    (render-form))
                   ((and (not (eq date-kind 'none))
                         (not (string-empty-p date-str))
                         (not (leff-time-parse-date date-str t)))
                    (setq err-msg (leff-t 'cal-err-date-invalid date-str))
                    (render-form))
                   (t
                    (leff-mod-calendar-append-entry
                     target title
                     (if (or (eq date-kind 'none) (string-empty-p date-str))
                         nil
                       date-str)
                     date-kind priority tags-str notes-str)
                    (leff-mod-calendar-open)))))
              t)
             (insert "  ")
             (leff-ui-action-button
              nil (leff-t 'cal-btn-cancel)
              #'leff-mod-calendar-open)
             (insert "\n")))))
      (render-form))))

(defun leff-mod-calendar-open-override-form (&optional initial-date)
  "Open a hardened form to add or edit a manual production calendar override."
  (interactive)
  (let ((status 'holiday)
        (w-date nil)
        (w-note nil)
        (err-msg nil))
    (cl-labels
        ((render-form
          ()
          (leff-ui-render
           'calendar-override-form
           (leff-t 'cal-form-override-title)
           (lambda ()
             (leff-ui-section-header (leff-t 'cal-form-override-title))
             (when err-msg
               (insert leff-ui-indent
                       (propertize err-msg 'face 'leff-forms-error-face)
                       "\n\n"))
             (setq w-date
                   (leff-mod-calendar--insert-form-field
                    (leff-t 'cal-field-date)
                    (or initial-date (leff-time-today-iso))
                    14 leff-forms-date-field-keymap t
                    (leff-t 'cal-hint-date (leff-time-today-iso))))
             (insert "\n")
             (insert leff-ui-indent
                     (propertize (format "%-22s  " (leff-t 'cal-field-status))
                                 'face 'leff-forms-label-face))
             (dolist (st '(holiday workday short))
               (let ((sym st))
                 (leff-ui-action-button
                  nil (leff-time-status-label sym)
                  (lambda () (setq status sym) (render-form))
                  (eq status sym))
                 (insert " ")))
             (insert "\n\n")
             (setq w-note
                   (leff-mod-calendar--insert-form-field
                    (leff-t 'cal-field-override-note) "" 36))
             (insert "\n" leff-ui-indent)
             (leff-ui-action-button
              nil (leff-t 'cal-btn-save)
              (lambda ()
                (let ((date-str (string-trim (or (widget-value w-date) "")))
                      (note-str (string-trim (or (widget-value w-note) ""))))
                  (if (not (leff-time-parse-date date-str t))
                      (progn
                        (setq err-msg (leff-t 'cal-err-date-invalid date-str))
                        (render-form))
                    (let ((iso (leff-time-format-date date-str)))
                      (leff-time-set-override iso status note-str)
                      (leff-mod-calendar-save-state)
                      (leff-bus-publish :calendar-updated
                                        :reason :manual-override
                                        :date iso
                                        :status status)
                      (message "%s" (leff-t 'cal-msg-override-saved
                                            iso
                                            (leff-time-status-label status)))
                      (leff-mod-calendar-open-production)))))
              t)
             (insert "  ")
             (leff-ui-action-button
              nil (leff-t 'cal-btn-cancel)
              #'leff-mod-calendar-open-production)
             (insert "\n")))))
      (render-form))))

(defun leff-mod-calendar-open-import-form ()
  "Open a hardened form to import an `.ics' or `.eld' holiday calendar pack."
  (interactive)
  (let ((fmt 'ics)
        (source 'vault)
        (w-path nil)
        (w-name nil)
        (err-msg nil))
    (cl-labels
        ((render-form
          ()
          (leff-ui-render
           'calendar-import-form
           (leff-t 'cal-form-import-title)
           (lambda ()
             (leff-ui-section-header (leff-t 'cal-form-import-title))
             (when err-msg
               (insert leff-ui-indent
                       (propertize err-msg 'face 'leff-forms-error-face)
                       "\n\n"))
             ;; Format selector
             (insert leff-ui-indent
                     (propertize (format "%-22s  " (leff-t 'cal-field-format))
                                 'face 'leff-forms-label-face))
             (leff-ui-action-button
              nil ".ics (iCalendar)"
              (lambda () (setq fmt 'ics) (render-form))
              (eq fmt 'ics))
             (insert " ")
             (leff-ui-action-button
              nil ".eld (Emacs Lisp)"
              (lambda () (setq fmt 'eld) (render-form))
              (eq fmt 'eld))
             (insert "\n\n")

             ;; Source selector
             (insert leff-ui-indent
                     (propertize (format "%-22s  " (leff-t 'cal-field-source))
                                 'face 'leff-forms-label-face))
             (leff-ui-action-button
              nil (leff-t 'cal-source-vault)
              (lambda () (setq source 'vault) (render-form))
              (eq source 'vault))
             (insert " ")
             (leff-ui-action-button
              nil (leff-t 'cal-source-file)
              (lambda () (setq source 'file) (render-form))
              (eq source 'file))
             (insert "\n\n")

             (setq w-path
                   (leff-mod-calendar--insert-form-field
                    (leff-t 'cal-field-path) "" 38 nil t))
             (insert "\n")
             (setq w-name
                   (leff-mod-calendar--insert-form-field
                    (leff-t 'cal-field-pack-name) "" 30))
             (insert "\n" leff-ui-indent)
             (leff-ui-action-button
              nil (leff-t 'cal-btn-save)
              (lambda ()
                (let ((path (string-trim (or (widget-value w-path) "")))
                      (pname (string-trim (or (widget-value w-name) ""))))
                  (if (string-empty-p path)
                      (progn
                        (setq err-msg (leff-t 'cal-err-path-required))
                        (render-form))
                    (condition-case err
                        (let* ((content
                                (if (eq source 'vault)
                                    (leff-vault-read-string path)
                                  (let ((expanded (expand-file-name path)))
                                    (unless (file-readable-p expanded)
                                      (error "%s" (leff-t 'cal-err-file-not-found
                                                          expanded)))
                                    (leff-sec-with-temp-secret-buffer
                                      (insert-file-contents expanded)
                                      (buffer-substring-no-properties
                                       (point-min) (point-max))))))
                               (eff-name (if (string-empty-p pname) nil pname))
                               (pack-id
                                (if (eq fmt 'ics)
                                    (leff-time-import-ics-string
                                     content nil eff-name)
                                  (leff-time-import-eld-string
                                   content nil eff-name))))
                          (leff-mod-calendar-save-state)
                          (message "%s" (leff-t 'cal-msg-pack-imported pack-id))
                          (leff-mod-calendar-open-production))
                      (error
                       (setq err-msg (error-message-string err))
                       (render-form))))))
              t)
             (insert "  ")
             (leff-ui-action-button
              nil (leff-t 'cal-btn-cancel)
              #'leff-mod-calendar-open-production)
             (insert "\n")))))
      (render-form))))

;; ============================================================================
;; 7. Production Calendar Management Screen
;; ============================================================================

(defun leff-mod-calendar--toggle-weekend-day (dow)
  "Toggle weekday DOW (0..6) in `leff-time-weekend-days' and persist."
  (condition-case err
      (let* ((cur (copy-sequence leff-time-weekend-days))
             (next (if (memq dow cur)
                       (delq dow cur)
                     (append cur (list dow)))))
        (leff-time-set-weekend-days next)
        (leff-mod-calendar-save-state)
        (leff-ui-refresh))
    (error
     (message "%s" (leff-t 'cal-err-weekend-toggle
                           (error-message-string err))))))

(defun leff-mod-calendar--apply-weekend-preset (days)
  "Apply weekend preset DAYS, persist state, and refresh."
  (leff-time-set-weekend-days days)
  (leff-mod-calendar-save-state)
  (leff-ui-refresh))

(defun leff-mod-calendar--toggle-emacs-holidays ()
  "Toggle `leff-time-use-emacs-holidays', persist state, and refresh."
  (leff-time-set-use-emacs-holidays (not leff-time-use-emacs-holidays))
  (leff-mod-calendar-save-state)
  (leff-ui-refresh))

(defun leff-mod-calendar--remove-pack (pack-id)
  "Remove imported calendar pack PACK-ID, persist state, and refresh."
  (when (leff-time-remove-pack pack-id)
    (leff-mod-calendar-save-state)
    (message "%s" (leff-t 'cal-msg-pack-removed pack-id))
    (leff-ui-refresh)))

(defun leff-mod-calendar--remove-override (iso)
  "Remove manual override for ISO date, persist state, and refresh."
  (when (leff-time-remove-override iso)
    (leff-mod-calendar-save-state)
    (message "%s" (leff-t 'cal-msg-override-removed iso))
    (leff-ui-refresh)))

;;;###autoload
(defun leff-mod-calendar-open-production ()
  "Open the LEFF Production Calendar management screen."
  (interactive)
  (leff-mod-calendar-load-state)
  (leff-ui-render
   'calendar-production
   (leff-t 'cal-prod-title)
   (lambda ()
     ;; 1. Base Weekly Weekend Days
     (leff-ui-section-header (leff-t 'cal-sec-weekends))
     (insert leff-ui-indent)
     (dolist (dow '(1 2 3 4 5 6 0))
       (let ((day dow)
             (is-wknd (not (null (memq dow leff-time-weekend-days)))))
         (leff-ui-action-button nil
                                (leff-time-weekday-name day t)
                                (lambda ()
                                  (leff-mod-calendar--toggle-weekend-day day))
                                is-wknd)
         (insert " ")))
     (insert "\n\n" leff-ui-indent)
     (leff-ui-action-button nil (leff-t 'cal-btn-preset-sat-sun)
                            (lambda ()
                              (leff-mod-calendar--apply-weekend-preset '(6 0))))
     (insert " ")
     (leff-ui-action-button nil (leff-t 'cal-btn-preset-fri-sat)
                            (lambda ()
                              (leff-mod-calendar--apply-weekend-preset '(5 6))))
     (insert "\n\n")

     ;; 2. Built-in Emacs Holidays
     (leff-ui-section-header (leff-t 'cal-sec-emacs-holidays))
     (insert leff-ui-indent
             (propertize (leff-t 'cal-btn-toggle-emacs-hols) 'face 'bold)
             "  ")
     (leff-ui-action-button "1"
                            (if leff-time-use-emacs-holidays
                                (leff-t 'cal-on)
                              (leff-t 'cal-off))
                            #'leff-mod-calendar--toggle-emacs-holidays
                            leff-time-use-emacs-holidays)
     (insert "\n\n")

     ;; 3. Imported Calendar Packs (.ics / .eld)
     (leff-ui-section-header (leff-t 'cal-sec-packs))
     (insert leff-ui-indent)
     (leff-ui-action-button "2" (leff-t 'cal-btn-import)
                            #'leff-mod-calendar-open-import-form)
     (insert "\n\n")
     (let ((packs (leff-time-list-packs)))
       (if (null packs)
           (insert leff-ui-indent
                   (propertize (leff-t 'cal-msg-no-packs) 'face 'shadow)
                   "\n\n")
         (dolist (p packs)
           (let ((pid (plist-get p :id))
                 (pname (plist-get p :name))
                 (pfmt (plist-get p :format))
                 (ecnt (plist-get p :entries-count))
                 (rcnt (plist-get p :rules-count)))
             (insert leff-ui-indent
                     (propertize (format "%s" pname) 'face 'bold)
                     "  "
                     (propertize (leff-t 'cal-pack-meta pfmt ecnt rcnt)
                                 'face 'shadow)
                     "  ")
             (leff-ui-action-button nil (leff-t 'cal-btn-remove)
                                    (lambda ()
                                      (leff-mod-calendar--remove-pack pid)))
             (insert "\n")))
         (insert "\n")))

     ;; 4. Manual Date Overrides
     (leff-ui-section-header (leff-t 'cal-sec-overrides))
     (insert leff-ui-indent)
     (leff-ui-action-button "3" (leff-t 'cal-btn-add-override)
                            #'leff-mod-calendar-open-override-form)
     (insert "\n\n")
     (let ((overrides (leff-time-list-overrides)))
       (if (null overrides)
           (insert leff-ui-indent
                   (propertize (leff-t 'cal-msg-no-overrides) 'face 'shadow)
                   "\n\n")
         (dolist (pair overrides)
           (let* ((iso (car pair))
                  (plist (cdr pair))
                  (st (plist-get plist :status))
                  (note (plist-get plist :note)))
             (insert leff-ui-indent
                     (propertize iso 'face 'font-lock-constant-face)
                     "  "
                     (propertize (leff-time-status-label st) 'face 'bold)
                     (if (and (stringp note) (not (string-empty-p note)))
                         (concat "  " (propertize note 'face 'shadow))
                       "")
                     "  ")
             (leff-ui-action-button nil (leff-t 'cal-btn-remove)
                                    (lambda ()
                                      (leff-mod-calendar--remove-override iso)))
             (insert "\n")))
         (insert "\n")))

     (insert leff-ui-indent)
     (leff-ui-action-button "b" (leff-t 'cal-btn-back)
                            #'leff-mod-calendar-open)
     (insert "\n"))
   (list (cons "1" #'leff-mod-calendar--toggle-emacs-holidays)
         (cons "2" #'leff-mod-calendar-open-import-form)
         (cons "3" #'leff-mod-calendar-open-override-form)
         (cons "b" #'leff-mod-calendar-open))))

;; ============================================================================
;; 8. Main Calendar & Tasks Screen
;; ============================================================================

(defun leff-mod-calendar--status-face (status)
  "Return a theme-adaptive face for production calendar STATUS."
  (cond
   ((eq status 'workday) 'success)
   ((eq status 'short) 'warning)
   ((eq status 'holiday) 'error)
   ((eq status 'weekend) 'shadow)
   (t 'default)))

(defun leff-mod-calendar--toggle-shift-direction ()
  "Toggle deadline shift direction between `next' and `prev' workday."
  (setq leff-mod-calendar-shift-direction
        (if (eq leff-mod-calendar-shift-direction 'next) 'prev 'next))
  (leff-ui-refresh))

(defun leff-mod-calendar--toggle-show-done ()
  "Toggle visibility of completed tasks on the main calendar screen."
  (setq leff-mod-calendar--show-done-p (not leff-mod-calendar--show-done-p))
  (leff-ui-refresh))

(defun leff-mod-calendar--open-emacs-calendar ()
  "Open built-in Emacs `calendar'."
  (interactive)
  (calendar))

(defun leff-mod-calendar--render-entry-row (entry today)
  "Insert a formatted row for task/deadline ENTRY relative to TODAY."
  (let* ((path (plist-get entry :path))
         (line (plist-get entry :line))
         (title (plist-get entry :title))
         (done-p (plist-get entry :done-p))
         (prio (plist-get entry :priority))
         (iso (plist-get entry :date))
         (kind (plist-get entry :date-kind))
         (diff (when iso (leff-time-days-between today iso)))
         (workday-p (if iso (leff-time-workday-p iso) t))
         (shifted (when (and iso (not workday-p))
                    (leff-time-format-date
                     (leff-time-shift-deadline
                      iso leff-mod-calendar-shift-direction))))
         (date-face (cond
                     (done-p 'shadow)
                     ((and diff (< diff 0)) 'error)
                     ((and diff (= diff 0)) 'warning)
                     (t 'font-lock-constant-face)))
         (rel-str (cond
                   ((null diff) "")
                   ((< diff 0)
                    (format " [%s: %s]"
                            (leff-t 'cal-overdue-tag)
                            (leff-t 'cal-days-ago (abs diff))))
                   ((= diff 0)
                    (format " [%s]" (leff-t 'cal-today-tag)))
                   (t
                    (format " (%s)" (leff-t 'cal-in-days diff))))))
    (insert leff-ui-indent)
    (leff-ui-action-button nil
                           (if done-p (leff-t 'cal-btn-reopen) (leff-t 'cal-btn-done))
                           (lambda ()
                             (leff-mod-calendar-toggle-entry-done path line))
                           done-p)
    (insert " ")
    (when iso
      (insert (propertize iso 'face date-face)
              (if (eq kind 'deadline) " " " [S] ")))
    (when prio
      (insert (propertize (concat prio " ") 'face 'warning)))
    (insert (propertize title 'face (if done-p 'shadow 'bold)))
    (when (not (string-empty-p rel-str))
      (insert (propertize rel-str 'face date-face)))
    (when (and shifted (not done-p))
      (insert "  "
              (propertize (leff-t 'cal-shifted-to shifted) 'face 'warning)))
    (insert "\n")))

;;;###autoload
(defun leff-mod-calendar-open ()
  "Open the main LEFF Calendar and Tasks screen in `*LEFF*'."
  (interactive)
  (leff-mod-calendar-load-state)
  (let* ((today (leff-time-today))
         (info (leff-time-day-info today))
         (status (plist-get info :status))
         (descs (plist-get info :descriptions))
         (rem-month (leff-time-remaining-workdays 'month today))
         (rem-quarter (leff-time-remaining-workdays 'quarter today))
         (entries (seq-take (leff-mod-calendar--load-all-entries)
                            leff-mod-calendar-max-items)))
    (leff-ui-render
     'calendar
     (leff-t 'cal-title)
     (lambda ()
       ;; 1. Today's status & workday counters
       (leff-ui-section-header (leff-t 'cal-sec-today))
       (insert leff-ui-indent
               (propertize (leff-t 'cal-today-label) 'face 'bold)
               " "
               (propertize (format "%s (%s)"
                                   (plist-get info :iso)
                                   (leff-time-weekday-name
                                    (plist-get info :weekday)))
                           'face 'font-lock-constant-face)
               "   "
               (propertize (leff-t 'cal-status-label) 'face 'bold)
               " "
               (propertize (leff-time-status-label status)
                           'face (leff-mod-calendar--status-face status))
               "\n")
       (when descs
         (insert leff-ui-indent
                 (propertize (leff-t 'cal-note-label) 'face 'bold)
                 " "
                 (propertize (string-join descs "; ") 'face 'shadow)
                 "\n"))
       (insert leff-ui-indent
               (propertize (leff-t 'cal-rem-month) 'face 'bold)
               " "
               (propertize (number-to-string rem-month)
                           'face 'font-lock-constant-face)
               "   "
               (propertize (leff-t 'cal-rem-quarter) 'face 'bold)
               " "
               (propertize (number-to-string rem-quarter)
                           'face 'font-lock-constant-face)
               "\n\n")

       ;; 2. Action buttons [1..5]
       (leff-ui-section-header (leff-t 'cal-sec-actions))
       (insert leff-ui-indent)
       (leff-ui-action-button "1" (leff-t 'cal-btn-add)
                              #'leff-mod-calendar-open-add-form)
       (insert " ")
       (leff-ui-action-button "2" (leff-t 'cal-btn-open-tasks)
                              (lambda ()
                                (leff-calendar-edit-org
                                 leff-mod-calendar-tasks-path)))
       (insert " ")
       (leff-ui-action-button "3" (leff-t 'cal-btn-open-deadlines)
                              (lambda ()
                                (leff-calendar-edit-org
                                 leff-mod-calendar-deadlines-path)))
       (insert "\n\n" leff-ui-indent)
       (leff-ui-action-button "4" (leff-t 'cal-btn-production)
                              #'leff-mod-calendar-open-production)
       (insert " ")
       (leff-ui-action-button "5" (leff-t 'cal-btn-emacs-cal)
                              #'leff-mod-calendar--open-emacs-calendar)
       (insert "\n\n")

       ;; 3. Upcoming deadlines and tasks
       (leff-ui-section-header (leff-t 'cal-sec-deadlines))
       (insert leff-ui-indent
               (propertize (leff-t 'cal-shift-dir-label) 'face 'shadow)
               " ")
       (leff-ui-action-button nil
                              (if (eq leff-mod-calendar-shift-direction 'next)
                                  (leff-t 'cal-shift-next)
                                (leff-t 'cal-shift-prev))
                              #'leff-mod-calendar--toggle-shift-direction)
       (insert "   "
               (propertize (leff-t 'cal-show-done-label) 'face 'shadow)
               " ")
       (leff-ui-action-button nil
                              (if leff-mod-calendar--show-done-p
                                  (leff-t 'cal-show-done-on)
                                (leff-t 'cal-show-done-off))
                              #'leff-mod-calendar--toggle-show-done
                              leff-mod-calendar--show-done-p)
       (insert "\n\n")
       (if (null entries)
           (insert leff-ui-indent
                   (propertize (leff-t 'cal-no-deadlines) 'face 'shadow)
                   "\n")
         (dolist (entry entries)
           (leff-mod-calendar--render-entry-row entry today))))
     (list (cons "1" #'leff-mod-calendar-open-add-form)
           (cons "2" (lambda ()
                       (leff-calendar-edit-org leff-mod-calendar-tasks-path)))
           (cons "3" (lambda ()
                       (leff-calendar-edit-org leff-mod-calendar-deadlines-path)))
           (cons "4" #'leff-mod-calendar-open-production)
           (cons "5" #'leff-mod-calendar--open-emacs-calendar)))))

;; ============================================================================
;; 9. Registration (Help, Bus, Security Lock Hook)
;; ============================================================================

(leff-ui-register-help 'calendar (lambda () (leff-t 'cal-help-main)))
(leff-ui-register-help 'calendar-production (lambda () (leff-t 'cal-help-prod)))

(leff-bus-subscribe :vault-locked #'leff-mod-calendar--wipe-all-org-buffers)
(leff-sec-register-lock-hook #'leff-mod-calendar--wipe-all-org-buffers)

(provide 'leff-mod-calendar)

;;; leff-mod-calendar.el ends here
