;;; leff-wizard.el --- First-run setup wizard for LEFF -*- lexical-binding: t; -*-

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

;; Interactive 4-step first-run setup wizard for new LEFF users.
;;
;; Targets GNU Emacs 27.2+ across desktop GUI, terminal (TTY), and Android
;; with zero external dependencies and zero Unicode pseudographics.
;;
;; Features:
;; - Automatic launch detection via `leff-wizard-initialized-p' and
;;   `leff-wizard-maybe-start' when `~/leff/config/settings.eld' lacks the
;;   `:wizard-completed-p' flag, plus manual re-entry via `leff-wizard-start'
;;   or the `:wizard-open' bus event.
;; - Step 1: UI language (`en'/`ru') with live switch and base currency
;;   selection (free-form input with autocomplete).
;; - Step 2: Production calendar setup (weekly weekend days, week start day,
;;   built-in Emacs holidays toggle, and immediate or deferred `.eld'/`.ics'
;;   holiday calendar import).
;; - Step 3: Privacy and cryptography (independent "Encrypt data" and
;;   "Hide filenames (UUID)" toggles; when encryption is enabled, hash and
;;   cipher/cascade selection defaulting to AES-256 + SHA3-512, master
;;   passphrase with confirmation via `leff-sec-read-password', optional
;;   keyfile, and key cache policy).
;; - Step 4: Starter chart of accounts — Minimal Universal (Assets,
;;   Liabilities, Income, Expenses, Opening Balances) or Extended IFRS —
;;   with live account preview and configuration summary.
;; - On completion: creates the LEFF directory structure, persists
;;   non-sensitive bootstrap settings to `~/leff/config/settings.eld',
;;   initializes (or migrates) user data strictly through `leff-vault',
;;   invalidates the ledger cache, wipes in-memory passphrases, and opens
;;   the main dashboard.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'leff-i18n)
(require 'leff-bus)
(require 'leff-sec)
(require 'leff-time)
(require 'leff-vault)
(require 'leff-hledger-writer)
(require 'leff-ui)
(require 'leff-forms)

(require 'leff-crypto nil t)

;; Forward declarations for optional crypto registry helpers.
(defvar leff-crypto-default-hash)
(defvar leff-crypto-default-cipher)

(declare-function leff-crypto-list-hashes "leff-crypto" ())
(declare-function leff-crypto-hash-spec "leff-crypto" (hash-or-id))
(declare-function leff-crypto-list-ciphers "leff-crypto" ())
(declare-function leff-crypto-cipher-spec "leff-crypto" (cipher-or-id))
(declare-function leff-crypto-random-bytes "leff-crypto" (n))

;; ============================================================================
;; 1. Customization
;; ============================================================================

(defgroup leff-wizard nil
  "First-run setup wizard settings for LEFF."
  :group 'leff
  :prefix "leff-wizard-")

(defcustom leff-wizard-base-directory (expand-file-name "~/leff")
  "Root directory for LEFF configuration, vault, and auxiliary folders."
  :type 'directory
  :group 'leff-wizard)

(defcustom leff-wizard-settings-file
  (expand-file-name "~/leff/config/settings.eld")
  "Path to the non-sensitive bootstrap settings file (`settings.eld').
Contains initialization status and startup parameters required before
the encrypted vault is unlocked.  Never stores passphrases."
  :type 'file
  :group 'leff-wizard)

(defcustom leff-wizard-subdirectories
  '("config" "vault" "law" "exports" "imports")
  "Subdirectories created inside `leff-wizard-base-directory' on setup."
  :type '(repeat string)
  :group 'leff-wizard)

(defcustom leff-wizard-common-currencies
  '("EUR" "USD" "GBP" "CHF" "SEK" "NOK" "DKK" "PLN" "CZK"
    "JPY" "CNY" "CAD" "AUD" "NZD" "SGD" "HKD" "KRW" "INR"
    "BRL" "MXN" "TRY" "AED" "ILS" "ZAR" "KZT" "UAH" "BYN" "RUB")
  "Common ISO 4217 currency codes suggested during currency autocomplete.
Users may always enter any currency or commodity code freely."
  :type '(repeat string)
  :group 'leff-wizard)

(defcustom leff-wizard-quick-currencies
  '("EUR" "USD" "GBP" "CHF" "SEK" "RUB")
  "Short list of currencies shown as one-tap convenience buttons in Step 1."
  :type '(repeat string)
  :group 'leff-wizard)

(defconst leff-wizard-total-steps 4
  "Total number of steps in the LEFF setup wizard.")

(defconst leff-wizard-profile-vault-path "config/profile.eld"
  "Logical vault path for user profile metadata created by the wizard.")

(defconst leff-wizard-calendar-vault-path "calendar/state.eld"
  "Logical vault path for serialized `leff-time' production calendar state.")

;; ============================================================================
;; 2. Localization
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((wizard-title                  . "LEFF Setup Wizard (%d/%d)")
   (wizard-step-1-short           . "1. Language")
   (wizard-step-2-short           . "2. Calendar")
   (wizard-step-3-short           . "3. Privacy")
   (wizard-step-4-short           . "4. Accounts")
   (wizard-step-1-title           . "Step 1 of 4: Interface Language and Base Currency")
   (wizard-step-2-title           . "Step 2 of 4: Production Calendar and Holidays")
   (wizard-step-3-title           . "Step 3 of 4: Privacy and Encryption")
   (wizard-step-4-title           . "Step 4 of 4: Starter Chart of Accounts")
   (wizard-welcome-desc           . "Configure your personal LEFF workspace in four quick steps. You can change any of these settings later in Settings.")
   (wizard-rerun-notice           . "Re-running setup wizard on an existing workspace. Existing settings have been preloaded.")
   (wizard-btn-back               . "Back")
   (wizard-btn-next               . "Next")
   (wizard-btn-finish             . "Finish & Initialize")
   (wizard-btn-cancel             . "Cancel")
   (wizard-btn-clear              . "Clear")
   (wizard-btn-reset-default      . "Reset to default")
   ;; Step 1
   (wizard-s1-lang-label          . "Interface language:")
   (wizard-s1-lang-hint           . "Selecting a language updates the interface immediately.")
   (wizard-s1-curr-label          . "Base currency:")
   (wizard-s1-curr-unset          . "Not set (required)")
   (wizard-s1-curr-btn            . "Enter / pick currency...")
   (wizard-s1-curr-quick          . "Quick pick:")
   (wizard-s1-curr-prompt         . "Base currency code (free input, TAB for suggestions): ")
   (wizard-s1-curr-hint           . "Enter any ISO 4217 code (e.g. EUR, USD, SEK, RUB) or custom commodity without spaces.")
   (wizard-err-curr-empty         . "Please specify a base currency code before continuing.")
   (wizard-err-curr-invalid       . "Currency code must not contain spaces or control characters.")
   ;; Step 2
   (wizard-s2-weekends-label      . "Weekly weekend days:")
   (wizard-s2-weekends-hint       . "Toggle the non-working days of the week (at least one day must remain a workday).")
   (wizard-s2-presets-label       . "Presets:")
   (wizard-s2-preset-sat-sun      . "Sat + Sun")
   (wizard-s2-preset-fri-sat      . "Fri + Sat")
   (wizard-s2-preset-sun          . "Sun only")
   (wizard-s2-week-start-label    . "First day of week:")
   (wizard-s2-emacs-hols-label    . "Built-in Emacs holidays:")
   (wizard-s2-emacs-hols-on       . "[x] Use standard Emacs holidays (holidays.el)")
   (wizard-s2-emacs-hols-off      . "[ ] Use standard Emacs holidays (holidays.el)")
   (wizard-s2-emacs-hols-hint     . "Default Emacs holidays are US-centric unless you customize `calendar-holidays'.")
   (wizard-s2-import-label        . "Holiday calendar file (.eld / .ics):")
   (wizard-s2-import-later        . "Import later")
   (wizard-s2-import-now          . "Import file now...")
   (wizard-s2-import-choose-btn   . "Choose .eld / .ics file...")
   (wizard-s2-import-prompt       . "Select holiday calendar file (.eld or .ics): ")
   (wizard-s2-import-none         . "No file selected yet.")
   (wizard-s2-import-loaded       . "Ready to import: %s (%s, %d dates, %d recurring rules)")
   (wizard-s2-import-hint         . "You can import or update country holiday calendars at any time from the Calendar module.")
   (wizard-err-all-weekends       . "At least one day of the week must remain a working day.")
   (wizard-err-import-missing     . "Choose a holiday file to import, or switch to 'Import later'.")
   (wizard-err-import-unreadable  . "Cannot read file: %s")
   (wizard-err-import-parse       . "Failed to parse holiday file: %s")
   ;; Step 3
   (wizard-s3-encrypt-on          . "[x] Encrypt data")
   (wizard-s3-encrypt-off         . "[ ] Encrypt data")
   (wizard-s3-encrypt-hint        . "Protects vault files with authenticated symmetric encryption and PBKDF2 key derivation.")
   (wizard-s3-uuid-on             . "[x] Hide filenames (UUID)")
   (wizard-s3-uuid-off            . "[ ] Hide filenames (UUID)")
   (wizard-s3-uuid-hint           . "Stores files on disk under random UUIDs with an index instead of readable paths. Independent of encryption.")
   (wizard-s3-plain-warning       . "Encryption is disabled. User files will be stored in plaintext on disk.")
   (wizard-s3-crypto-sec          . "Encryption Parameters")
   (wizard-s3-hash-label          . "Hash / KDF / MAC:")
   (wizard-s3-ciphers-label       . "Cipher / Cascade:")
   (wizard-s3-ciphers-order       . "Active order: %s")
   (wizard-s3-ciphers-min-one     . "At least one cipher must remain selected.")
   (wizard-s3-crypto-unavail      . "Crypto registry is unavailable; defaults will be used.")
   (wizard-s3-pass-label          . "Master passphrase:")
   (wizard-s3-pass-set            . "[SET]")
   (wizard-s3-pass-existing       . "[KEEP EXISTING SESSION KEY]")
   (wizard-s3-pass-unset          . "[REQUIRED - NOT SET]")
   (wizard-s3-pass-btn            . "Set passphrase...")
   (wizard-s3-pass-change-btn     . "Change passphrase...")
   (wizard-s3-pass-prompt         . "Enter master passphrase: ")
   (wizard-s3-pass-hint           . "Passphrase is entered with confirmation and never saved to disk.")
   (wizard-s3-keyfile-label       . "Optional keyfile:")
   (wizard-s3-keyfile-none        . "None (optional)")
   (wizard-s3-keyfile-select      . "Select keyfile...")
   (wizard-s3-keyfile-generate    . "Generate keyfile...")
   (wizard-s3-keyfile-prompt      . "Select existing keyfile: ")
   (wizard-s3-keyfile-gen-prompt  . "Save new 64-byte random keyfile as: ")
   (wizard-s3-keyfile-gen-done    . "Generated 64-byte keyfile: %s")
   (wizard-s3-keyfile-gen-exists  . "File already exists. Overwrite %s? ")
   (wizard-s3-keyfile-hint        . "If set, both passphrase and keyfile are required to unlock the vault.")
   (wizard-s3-policy-label        . "Key cache policy:")
   (wizard-s3-policy-per-action   . "Per action")
   (wizard-s3-policy-timeout      . "Idle timeout")
   (wizard-s3-policy-session      . "Session")
   (wizard-s3-timeout-label       . "Auto-lock timeout:")
   (wizard-s3-timeout-value       . "%d min")
   (wizard-s3-timeout-btn         . "Set timeout...")
   (wizard-s3-timeout-prompt      . "Idle auto-lock timeout in minutes (> 0): ")
   (wizard-err-pass-empty         . "Master passphrase cannot be empty when encryption is enabled.")
   (wizard-err-pass-required      . "Please set a master passphrase before continuing.")
   (wizard-err-keyfile-missing    . "Selected keyfile does not exist or is not readable: %s")
   (wizard-err-timeout-invalid    . "Timeout must be a positive integer.")
   (wizard-err-keyfile-gen        . "Could not create keyfile: %s")
   ;; Step 4
   (wizard-s4-preset-label        . "Starter chart of accounts:")
   (wizard-s4-preset-minimal      . "Minimal Universal")
   (wizard-s4-preset-minimal-desc . "Essential 5-group personal chart: Assets, Liabilities, Income, Expenses, and Opening Balances.")
   (wizard-s4-preset-ifrs         . "Extended IFRS")
   (wizard-s4-preset-ifrs-desc    . "Structured under IFRS (IAS 1): Current/Non-Current Assets & Liabilities, Equity, Operating/Finance Income & Expenses.")
   (wizard-s4-overwrite-on        . "[x] Overwrite existing accounts.journal")
   (wizard-s4-overwrite-off       . "[ ] Keep existing accounts.journal")
   (wizard-s4-preview-header      . "Account Structure Preview (%d accounts)")
   (wizard-s4-cat-assets          . "Assets")
   (wizard-s4-cat-liabilities     . "Liabilities")
   (wizard-s4-cat-equity          . "Equity / Opening Balances")
   (wizard-s4-cat-income          . "Income / Revenue")
   (wizard-s4-cat-expenses        . "Expenses")
   (wizard-s4-summary-header      . "Configuration Summary")
   (wizard-s4-sum-lang-curr       . "Language: %s  |  Base currency: %s")
   (wizard-s4-sum-calendar        . "Weekends: %s  |  Emacs holidays: %s  |  Import: %s")
   (wizard-s4-sum-privacy-enc     . "Encryption: ON (%s / %s)  |  UUID names: %s  |  Key cache: %s")
   (wizard-s4-sum-privacy-plain   . "Encryption: OFF (plaintext)  |  UUID names: %s")
   (wizard-s4-sum-accounts        . "Chart of accounts: %s")
   (wizard-s4-yes                 . "Yes")
   (wizard-s4-no                  . "No")
   (wizard-s4-none                . "None")
   ;; Completion / Help
   (wizard-msg-completed          . "LEFF initialization complete. Welcome!")
   (wizard-msg-cancelled          . "Setup wizard cancelled.")
   (wizard-err-finish-failed      . "Initialization failed: %s")
   (wizard-help-text              . "Complete the four setup steps using [p] Back, [n] Next, and [f] Finish on the final step (or TAB/RET on buttons). All user data is written strictly through the LEFF vault.")))

(leff-i18n-register-dict
 'ru
 '((wizard-title                  . "Мастер настройки LEFF (%d/%d)")
   (wizard-step-1-short           . "1. Язык")
   (wizard-step-2-short           . "2. Календарь")
   (wizard-step-3-short           . "3. Приватность")
   (wizard-step-4-short           . "4. План счетов")
   (wizard-step-1-title           . "Шаг 1 из 4: Язык интерфейса и базовая валюта")
   (wizard-step-2-title           . "Шаг 2 из 4: Календарь и праздники")
   (wizard-step-3-title           . "Шаг 3 из 4: Приватность и шифрование")
   (wizard-step-4-title           . "Шаг 4 из 4: Стартовый план счетов")
   (wizard-welcome-desc           . "Настройте личное рабочее пространство LEFF за четыре коротких шага. Любой параметр можно изменить позже в Настройках.")
   (wizard-rerun-notice           . "Повторный запуск мастера для существующего профиля. Текущие параметры уже подставлены.")
   (wizard-btn-back               . "Назад")
   (wizard-btn-next               . "Далее")
   (wizard-btn-finish             . "Завершить и создать")
   (wizard-btn-cancel             . "Отмена")
   (wizard-btn-clear              . "Очистить")
   (wizard-btn-reset-default      . "Сбросить по умолчанию")
   ;; Step 1
   (wizard-s1-lang-label          . "Язык интерфейса:")
   (wizard-s1-lang-hint           . "Выбор языка сразу переключает отображение интерфейса.")
   (wizard-s1-curr-label          . "Базовая валюта:")
   (wizard-s1-curr-unset          . "Не задана (обязательно)")
   (wizard-s1-curr-btn            . "Ввести / выбрать валюту...")
   (wizard-s1-curr-quick          . "Быстрый выбор:")
   (wizard-s1-curr-prompt         . "Код базовой валюты (свободный ввод, TAB для подсказок): ")
   (wizard-s1-curr-hint           . "Укажите любой код ISO 4217 (например, EUR, USD, SEK, RUB) или свою единицу учёта без пробелов.")
   (wizard-err-curr-empty         . "Укажите код базовой валюты, чтобы продолжить.")
   (wizard-err-curr-invalid       . "Код валюты не должен содержать пробелов и управляющих символов.")
   ;; Step 2
   (wizard-s2-weekends-label      . "Выходные дни недели:")
   (wizard-s2-weekends-hint       . "Отметьте нерабочие дни недели (минимум один день должен оставаться рабочим).")
   (wizard-s2-presets-label       . "Шаблоны:")
   (wizard-s2-preset-sat-sun      . "Сб + Вс")
   (wizard-s2-preset-fri-sat      . "Пт + Сб")
   (wizard-s2-preset-sun          . "Только Вс")
   (wizard-s2-week-start-label    . "Первый день недели:")
   (wizard-s2-emacs-hols-label    . "Стандартные праздники Emacs:")
   (wizard-s2-emacs-hols-on       . "[x] Использовать встроенные праздники Emacs (holidays.el)")
   (wizard-s2-emacs-hols-off      . "[ ] Использовать встроенные праздники Emacs (holidays.el)")
   (wizard-s2-emacs-hols-hint     . "Встроенный список Emacs ориентирован на США, если переменная `calendar-holidays' не настроена отдельно.")
   (wizard-s2-import-label        . "Файл праздников (.eld / .ics):")
   (wizard-s2-import-later        . "Импортировать позже")
   (wizard-s2-import-now          . "Импортировать сейчас...")
   (wizard-s2-import-choose-btn   . "Выбрать файл .eld / .ics...")
   (wizard-s2-import-prompt       . "Выберите файл календаря праздников (.eld или .ics): ")
   (wizard-s2-import-none         . "Файл пока не выбран.")
   (wizard-s2-import-loaded       . "Готово к импорту: %s (%s, дат: %d, правил: %d)")
   (wizard-s2-import-hint         . "Импортировать или обновить производственный календарь можно в любой момент в модуле Календаря.")
   (wizard-err-all-weekends       . "Хотя бы один день недели должен оставаться рабочим.")
   (wizard-err-import-missing     . "Выберите файл праздников для импорта или переключитесь на «Импортировать позже».")
   (wizard-err-import-unreadable  . "Не удалось прочитать файл: %s")
   (wizard-err-import-parse       . "Ошибка разбора файла праздников: %s")
   ;; Step 3
   (wizard-s3-encrypt-on          . "[x] Шифровать данные")
   (wizard-s3-encrypt-off         . "[ ] Шифровать данные")
   (wizard-s3-encrypt-hint        . "Защищает файлы хранилища аутентифицированным симметричным шифрованием и KDF PBKDF2.")
   (wizard-s3-uuid-on             . "[x] Скрывать имена файлов (UUID)")
   (wizard-s3-uuid-off            . "[ ] Скрывать имена файлов (UUID)")
   (wizard-s3-uuid-hint           . "Хранит файлы на диске под случайными UUID с индексом вместо читаемых путей. Независимо от шифрования.")
   (wizard-s3-plain-warning       . "Шифрование отключено. Пользовательские файлы будут храниться на диске в открытом виде.")
   (wizard-s3-crypto-sec          . "Параметры шифрования")
   (wizard-s3-hash-label          . "Хеш / KDF / MAC:")
   (wizard-s3-ciphers-label       . "Шифр / каскад:")
   (wizard-s3-ciphers-order       . "Порядок каскада: %s")
   (wizard-s3-ciphers-min-one     . "Должен быть выбран хотя бы один шифр.")
   (wizard-s3-crypto-unavail      . "Реестр криптографии недоступен; будут использованы алгоритмы по умолчанию.")
   (wizard-s3-pass-label          . "Мастер-пароль:")
   (wizard-s3-pass-set            . "[ЗАДАН]")
   (wizard-s3-pass-existing       . "[ОСТАВИТЬ ТЕКУЩИЙ КЛЮЧ СЕССИИ]")
   (wizard-s3-pass-unset          . "[ОБЯЗАТЕЛЬНО - НЕ ЗАДАН]")
   (wizard-s3-pass-btn            . "Задать мастер-пароль...")
   (wizard-s3-pass-change-btn     . "Изменить мастер-пароль...")
   (wizard-s3-pass-prompt         . "Введите мастер-пароль: ")
   (wizard-s3-pass-hint           . "Пароль вводится с подтверждением и никогда не сохраняется на диск.")
   (wizard-s3-keyfile-label       . "Опциональный keyfile:")
   (wizard-s3-keyfile-none        . "Не используется (опционально)")
   (wizard-s3-keyfile-select      . "Выбрать keyfile...")
   (wizard-s3-keyfile-generate    . "Создать keyfile...")
   (wizard-s3-keyfile-prompt      . "Выберите существующий keyfile: ")
   (wizard-s3-keyfile-gen-prompt  . "Сохранить новый 64-байтный случайный keyfile как: ")
   (wizard-s3-keyfile-gen-done    . "Создан 64-байтный keyfile: %s")
   (wizard-s3-keyfile-gen-exists  . "Файл уже существует. Перезаписать %s? ")
   (wizard-s3-keyfile-hint        . "Если указан keyfile, для открытия сейфа потребуются и мастер-пароль, и этот файл.")
   (wizard-s3-policy-label        . "Режим кэширования ключа:")
   (wizard-s3-policy-per-action   . "Каждый раз")
   (wizard-s3-policy-timeout      . "По простою")
   (wizard-s3-policy-session      . "Вся сессия")
   (wizard-s3-timeout-label       . "Таймаут автоблокировки:")
   (wizard-s3-timeout-value       . "%d мин")
   (wizard-s3-timeout-btn         . "Задать таймаут...")
   (wizard-s3-timeout-prompt      . "Таймаут автоблокировки в минутах (> 0): ")
   (wizard-err-pass-empty         . "Мастер-пароль не может быть пустым при включённом шифровании.")
   (wizard-err-pass-required      . "Задайте мастер-пароль, чтобы продолжить.")
   (wizard-err-keyfile-missing    . "Указанный keyfile не существует или недоступен для чтения: %s")
   (wizard-err-timeout-invalid    . "Таймаут должен быть положительным целым числом.")
   (wizard-err-keyfile-gen        . "Не удалось создать keyfile: %s")
   ;; Step 4
   (wizard-s4-preset-label        . "Стартовый план счетов:")
   (wizard-s4-preset-minimal      . "Минимальный универсальный")
   (wizard-s4-preset-minimal-desc . "Базовые 5 групп для личного учёта: Активы, Обязательства, Доходы, Расходы и Сальдо начальное.")
   (wizard-s4-preset-ifrs         . "Расширенный под МСФО (IFRS)")
   (wizard-s4-preset-ifrs-desc    . "Структура по МСФО (IAS 1): оборотные/внеоборотные активы и обязательства, капитал, операционные и финансовые доходы/расходы.")
   (wizard-s4-overwrite-on        . "[x] Перезаписать существующий accounts.journal")
   (wizard-s4-overwrite-off       . "[ ] Сохранить существующий accounts.journal")
   (wizard-s4-preview-header      . "Предпросмотр плана счетов (счетов: %d)")
   (wizard-s4-cat-assets          . "Активы")
   (wizard-s4-cat-liabilities     . "Обязательства")
   (wizard-s4-cat-equity          . "Капитал / Сальдо начальное")
   (wizard-s4-cat-income          . "Доходы / Выручка")
   (wizard-s4-cat-expenses        . "Расходы")
   (wizard-s4-summary-header      . "Сводка параметров")
   (wizard-s4-sum-lang-curr       . "Язык: %s  |  Базовая валюта: %s")
   (wizard-s4-sum-calendar        . "Выходные: %s  |  Праздники Emacs: %s  |  Импорт: %s")
   (wizard-s4-sum-privacy-enc     . "Шифрование: ВКЛ (%s / %s)  |  UUID-имена: %s  |  Кэш ключа: %s")
   (wizard-s4-sum-privacy-plain   . "Шифрование: ВЫКЛ (открытый вид)  |  UUID-имена: %s")
   (wizard-s4-sum-accounts        . "План счетов: %s")
   (wizard-s4-yes                 . "Да")
   (wizard-s4-no                  . "Нет")
   (wizard-s4-none                . "Нет")
   ;; Completion / Help
   (wizard-msg-completed          . "Инициализация LEFF завершена. Добро пожаловать!")
   (wizard-msg-cancelled          . "Мастер настройки отменён.")
   (wizard-err-finish-failed      . "Ошибка инициализации: %s")
   (wizard-help-text              . "Пройдите четыре шага настройки с помощью клавиш [p] Назад, [n] Далее и [f] Завершить на последнем шаге (или TAB/RET по кнопкам). Все пользовательские данные сохраняются строго через хранилище LEFF.")))

;; ============================================================================
;; 3. Starter Chart of Accounts Presets
;; ============================================================================

(defconst leff-wizard--minimal-accounts
  '((assets
     ("Assets:Cash" . "A")
     ("Assets:Bank" . "A")
     ("Assets:Savings" . "A"))
    (liabilities
     ("Liabilities:CreditCard" . "L")
     ("Liabilities:Loans" . "L"))
    (equity
     ("Equity:OpeningBalances" . "E"))
    (income
     ("Income:Salary" . "R")
     ("Income:Other" . "R")
     ("Income:Uncategorized" . "R"))
    (expenses
     ("Expenses:Housing" . "X")
     ("Expenses:Food" . "X")
     ("Expenses:Transport" . "X")
     ("Expenses:Utilities" . "X")
     ("Expenses:Health" . "X")
     ("Expenses:Other" . "X")
     ("Expenses:Uncategorized" . "X")))
  "Minimal universal chart of accounts grouped by accounting category.")

(defconst leff-wizard--ifrs-accounts
  '((assets
     ("Assets:NonCurrent:PropertyPlantEquipment" . "A")
     ("Assets:NonCurrent:IntangibleAssets" . "A")
     ("Assets:NonCurrent:RightOfUseAssets" . "A")
     ("Assets:NonCurrent:LongTermInvestments" . "A")
     ("Assets:NonCurrent:AccumulatedDepreciation" . "A")
     ("Assets:Current:Cash" . "A")
     ("Assets:Current:Bank" . "A")
     ("Assets:Bank" . "A")
     ("Assets:Current:ShortTermInvestments" . "A")
     ("Assets:Current:AccountsReceivable" . "A")
     ("Assets:Current:Inventory" . "A")
     ("Assets:Current:PrepaidExpenses" . "A"))
    (liabilities
     ("Liabilities:NonCurrent:LongTermDebt" . "L")
     ("Liabilities:NonCurrent:LeaseLiabilities" . "L")
     ("Liabilities:NonCurrent:DeferredTaxLiabilities" . "L")
     ("Liabilities:NonCurrent:Provisions" . "L")
     ("Liabilities:Current:AccountsPayable" . "L")
     ("Liabilities:Current:ShortTermDebt" . "L")
     ("Liabilities:Current:CreditCard" . "L")
     ("Liabilities:Current:AccruedExpenses" . "L")
     ("Liabilities:Current:CurrentTaxPayable" . "L")
     ("Liabilities:Current:DeferredRevenue" . "L"))
    (equity
     ("Equity:OpeningBalances" . "E")
     ("Equity:ShareCapital" . "E")
     ("Equity:RetainedEarnings" . "E")
     ("Equity:OtherComprehensiveIncome" . "E")
     ("Equity:RevaluationReserve" . "E"))
    (income
     ("Income:Operating:Revenue" . "R")
     ("Income:Operating:ServiceRevenue" . "R")
     ("Income:Operating:Salary" . "R")
     ("Income:Finance:InterestIncome" . "R")
     ("Income:Finance:DividendIncome" . "R")
     ("Income:Other:ForeignExchangeGain" . "R")
     ("Income:Other:AssetDisposalGain" . "R")
     ("Income:Uncategorized" . "R"))
    (expenses
     ("Expenses:CostOfSales" . "X")
     ("Expenses:Operating:Payroll" . "X")
     ("Expenses:Operating:RentAndOccupancy" . "X")
     ("Expenses:Operating:Utilities" . "X")
     ("Expenses:Operating:DepreciationAndAmortization" . "X")
     ("Expenses:Operating:SuppliesAndServices" . "X")
     ("Expenses:Operating:TransportAndTravel" . "X")
     ("Expenses:Operating:Insurance" . "X")
     ("Expenses:Operating:ITAndSoftware" . "X")
     ("Expenses:Finance:InterestExpense" . "X")
     ("Expenses:Finance:BankFees" . "X")
     ("Expenses:Other:ForeignExchangeLoss" . "X")
     ("Expenses:Tax:IncomeTaxExpense" . "X")
     ("Expenses:Uncategorized" . "X")))
  "Extended IFRS (IAS 1) chart of accounts grouped by accounting category.")

(defun leff-wizard--accounts-spec (preset)
  "Return the grouped account specification for PRESET (`minimal' or `ifrs')."
  (if (eq preset 'ifrs)
      leff-wizard--ifrs-accounts
    leff-wizard--minimal-accounts))

(defun leff-wizard--accounts-count (preset)
  "Return total number of accounts in chart PRESET."
  (let ((total 0))
    (dolist (group (leff-wizard--accounts-spec preset))
      (setq total (+ total (length (cdr group)))))
    total))

(defun leff-wizard--category-label (cat)
  "Return localized title for accounting category symbol CAT."
  (cond
   ((eq cat 'assets) (leff-t 'wizard-s4-cat-assets))
   ((eq cat 'liabilities) (leff-t 'wizard-s4-cat-liabilities))
   ((eq cat 'equity) (leff-t 'wizard-s4-cat-equity))
   ((eq cat 'income) (leff-t 'wizard-s4-cat-income))
   ((eq cat 'expenses) (leff-t 'wizard-s4-cat-expenses))
   (t (symbol-name cat))))

(defun leff-wizard-format-accounts-journal (preset currency)
  "Generate a valid hledger `accounts.journal' string for PRESET and CURRENCY."
  (let* ((groups (leff-wizard--accounts-spec preset))
         (preset-name (if (eq preset 'ifrs) "ifrs" "minimal"))
         (today (leff-time-today-iso))
         (lines (list
                 (format "; LEFF Starter Chart of Accounts (%s)" preset-name)
                 (format "; Generated: %s" today)
                 "")))
    (when (and (stringp currency) (not (string-empty-p (string-trim currency))))
      (setq lines (append lines
                          (list (format "commodity %s" (string-trim currency))
                                ""))))
    (dolist (group groups)
      (let ((cat (car group))
            (entries (cdr group)))
        (setq lines (append lines
                            (list (format "; --- %s ---"
                                          (upcase (symbol-name cat))))))
        (dolist (entry entries)
          (let ((acct (car entry))
                (type-code (cdr entry)))
            (setq lines
                  (append lines
                          (list (format "account %-48s ; type:%s"
                                        acct type-code))))))
        (setq lines (append lines (list "")))))
    (concat (string-join lines "\n") "\n")))

;; ============================================================================
;; 4. Bootstrap Configuration (`~/leff/config/settings.eld')
;; ============================================================================

(defun leff-wizard--settings-path (&optional file)
  "Return the expanded path to the LEFF bootstrap settings file."
  (expand-file-name
   (or file
       leff-wizard-settings-file
       (expand-file-name "config/settings.eld" leff-wizard-base-directory))))

(defun leff-wizard--sanitize-bootstrap-plist (plist)
  "Return a copy of PLIST stripped of any secret keys such as `:passphrase'."
  (let ((out nil)
        (tail plist))
    (while tail
      (let ((k (car tail))
            (v (cadr tail)))
        (unless (memq k '(:passphrase :password :secret :key :master-key))
          (setq out (plist-put out k v))))
      (setq tail (cddr tail)))
    out))

(defun leff-wizard-read-settings-file (&optional file)
  "Safely read bootstrap settings plist from FILE (`settings.eld').
Return nil if FILE does not exist or cannot be parsed.  Does not evaluate
any Lisp forms."
  (let ((path (leff-wizard--settings-path file)))
    (when (and (file-exists-p path) (file-readable-p path))
      (condition-case nil
          (with-temp-buffer
            (insert-file-contents path)
            (let* ((read-circle nil)
                   (data (car (read-from-string (buffer-string)))))
              (when (and (listp data) (or (null data) (keywordp (car data))))
                data)))
        (error nil)))))

(defun leff-wizard-save-settings (plist &optional file)
  "Atomically write non-sensitive bootstrap settings PLIST to FILE.
Creates parent directories and applies restrictive file permissions.
Never writes passphrases or secret material."
  (let* ((path (leff-wizard--settings-path file))
         (dir (file-name-directory path))
         (clean (leff-wizard--sanitize-bootstrap-plist plist))
         (serialized (let ((print-length nil)
                           (print-level nil)
                           (print-circle nil))
                       (concat ";; LEFF bootstrap configuration (non-sensitive)\n"
                               (prin1-to-string clean)
                               "\n")))
         (tmp (make-temp-name (expand-file-name ".settings.tmp-" dir))))
    (unless (file-directory-p dir)
      (make-directory dir t)
      (ignore-errors (set-file-modes dir leff-vault-dir-modes)))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file tmp
              (insert serialized)))
          (ignore-errors (set-file-modes tmp leff-vault-file-modes))
          (rename-file tmp path t))
      (when (file-exists-p tmp)
        (ignore-errors (delete-file tmp))))
    path))

(defun leff-wizard-initialized-p (&optional file)
  "Return non-nil if LEFF initialization flag is present in `settings.eld'.
Checks FILE (default `leff-wizard-settings-file') for `:wizard-completed-p'."
  (let ((data (leff-wizard-read-settings-file file)))
    (and (listp data)
         (not (null (plist-get data :wizard-completed-p))))))

(defun leff-wizard-apply-saved-settings (&optional file)
  "Load saved settings from FILE (`settings.eld') into live LEFF variables.
Return the loaded plist, or nil if no settings file exists."
  (let ((data (leff-wizard-read-settings-file file)))
    (when data
      (when (plist-member data :language)
        (let ((lang (plist-get data :language)))
          (when (memq lang (leff-i18n-available-languages))
            (leff-i18n-set-language lang)
            (leff-ui-set-setting :language lang t))))
      (when (plist-member data :currency)
        (leff-ui-set-setting :currency (or (plist-get data :currency) "") t))
      (when (plist-member data :button-scale)
        (let ((sc (plist-get data :button-scale)))
          (when (and (numberp sc) (>= sc 0.8) (<= sc 3.0))
            (leff-ui-set-setting :button-scale sc t))))
      (when (plist-member data :warehouse-link-balance-p)
        (let ((wl (not (null (plist-get data :warehouse-link-balance-p)))))
          (setq leff-warehouse-link-balance-p wl)
          (leff-ui-set-setting :warehouse-link-balance-p wl t)))
      (when (plist-member data :weekend-days)
        (ignore-errors
          (leff-time-set-weekend-days (plist-get data :weekend-days))))
      (when (plist-member data :week-start-day)
        (ignore-errors
          (leff-time-set-week-start-day (plist-get data :week-start-day))))
      (when (plist-member data :use-emacs-holidays)
        (leff-time-set-use-emacs-holidays
         (not (null (plist-get data :use-emacs-holidays)))))
      (when (plist-member data :encrypt-p)
        (setq leff-vault-encrypt-p (not (null (plist-get data :encrypt-p))))
        (leff-ui-set-setting :encrypt-p leff-vault-encrypt-p t))
      (when (plist-member data :obfuscate-names-p)
        (setq leff-vault-obfuscate-names-p
              (not (null (plist-get data :obfuscate-names-p))))
        (leff-ui-set-setting :obfuscate-names-p leff-vault-obfuscate-names-p t))
      (when (plist-member data :hash)
        (setq leff-vault-hash (plist-get data :hash))
        (leff-ui-set-setting :hash leff-vault-hash t))
      (when (plist-member data :ciphers)
        (let ((c (plist-get data :ciphers)))
          (when (and (listp c) c)
            (setq leff-vault-ciphers (copy-sequence c))
            (leff-ui-set-setting :ciphers leff-vault-ciphers t))))
      (when (plist-member data :keyfile-path)
        (setq leff-vault-keyfile-path (plist-get data :keyfile-path))
        (leff-ui-set-setting :keyfile-path leff-vault-keyfile-path t))
      (when (plist-member data :key-cache-policy)
        (let* ((pol (plist-get data :key-cache-policy))
               (mins (or (plist-get data :key-timeout-minutes)
                         leff-sec-key-timeout-minutes)))
          (when (memq pol '(per-action timeout session))
            (leff-sec-set-key-cache-policy pol mins)
            (leff-ui-set-setting :key-cache-policy pol t)
            (leff-ui-set-setting :key-timeout-minutes mins t))))
      (when (plist-member data :accounts-preset)
        (leff-ui-set-setting :accounts-preset
                             (plist-get data :accounts-preset) t)))
    data))

;; ============================================================================
;; 5. Internal Wizard State and Secret Hygiene
;; ============================================================================

(defvar leff-wizard--state nil
  "Plist holding current draft selections across the 4 wizard steps.")

(defun leff-wizard--get (key &optional default)
  "Return value of KEY in `leff-wizard--state', or DEFAULT if absent."
  (if (plist-member leff-wizard--state key)
      (plist-get leff-wizard--state key)
    default))

(defun leff-wizard--set (key value)
  "Set KEY to VALUE in `leff-wizard--state' and return VALUE."
  (setq leff-wizard--state (plist-put leff-wizard--state key value))
  value)

(defun leff-wizard--set-error (msg)
  "Store validation error MSG (or nil) in `leff-wizard--state'."
  (leff-wizard--set :error msg))

(defun leff-wizard--wipe-passphrase ()
  "Securely wipe any master passphrase stored in `leff-wizard--state'."
  (when leff-wizard--state
    (let ((pass (plist-get leff-wizard--state :passphrase)))
      (when (stringp pass)
        (leff-sec-wipe-string pass)))
    (leff-wizard--set :passphrase nil)))

(defun leff-wizard--default-hash ()
  "Return the default hash symbol for new vaults."
  (cond
   ((boundp 'leff-crypto-default-hash) leff-crypto-default-hash)
   ((boundp 'leff-vault-hash) leff-vault-hash)
   (t 'sha3-512)))

(defun leff-wizard--default-cipher ()
  "Return the default symmetric cipher symbol for new vaults."
  (cond
   ((boundp 'leff-crypto-default-cipher) leff-crypto-default-cipher)
   ((and (boundp 'leff-vault-ciphers) leff-vault-ciphers)
    (car leff-vault-ciphers))
   (t 'aes-256-ctr)))

(defun leff-wizard--init-state ()
  "Initialize `leff-wizard--state' from saved/live settings or defaults."
  (leff-wizard--wipe-passphrase)
  (let* ((saved (leff-wizard-read-settings-file))
         (rerun-p (and saved (not (null (plist-get saved :wizard-completed-p)))))
         (lang (or (and saved (plist-get saved :language))
                   (leff-ui-get-setting :language leff-language)
                   'en))
         (currency (or (and saved (plist-get saved :currency))
                       (leff-ui-get-setting :currency "")
                       ""))
         (weekends (copy-sequence
                    (or (and saved (plist-member saved :weekend-days)
                             (plist-get saved :weekend-days))
                        leff-time-weekend-days
                        '(6 0))))
         (week-start (or (and saved (plist-member saved :week-start-day)
                              (plist-get saved :week-start-day))
                         leff-time-week-start-day
                         1))
         (use-emacs (if (and saved (plist-member saved :use-emacs-holidays))
                        (not (null (plist-get saved :use-emacs-holidays)))
                      (not (null leff-time-use-emacs-holidays))))
         (encrypt-p (if (and saved (plist-member saved :encrypt-p))
                        (not (null (plist-get saved :encrypt-p)))
                      (not (null leff-vault-encrypt-p))))
         (uuid-p (if (and saved (plist-member saved :obfuscate-names-p))
                     (not (null (plist-get saved :obfuscate-names-p)))
                   (not (null leff-vault-obfuscate-names-p))))
         (hash (or (and saved (plist-get saved :hash))
                   leff-vault-hash
                   (leff-wizard--default-hash)))
         (ciphers (copy-sequence
                   (or (and saved (plist-get saved :ciphers))
                       (and leff-vault-ciphers leff-vault-ciphers)
                       (list (leff-wizard--default-cipher)))))
         (keyfile (if (and saved (plist-member saved :keyfile-path))
                      (plist-get saved :keyfile-path)
                    leff-vault-keyfile-path))
         (policy (or (and saved (plist-get saved :key-cache-policy))
                     leff-sec-key-cache-policy
                     'timeout))
         (timeout (or (and saved (plist-get saved :key-timeout-minutes))
                      leff-sec-key-timeout-minutes
                      15))
         (preset (or (and saved (plist-get saved :accounts-preset))
                     (leff-ui-get-setting :accounts-preset 'minimal)
                     'minimal)))
    (setq leff-wizard--state
          (list :step 1
                :rerun-p rerun-p
                :language lang
                :currency (if (stringp currency) (upcase (string-trim currency)) "")
                :weekend-days weekends
                :week-start-day week-start
                :use-emacs-holidays use-emacs
                :holiday-import-mode 'later
                :holiday-import-pack nil
                :encrypt-p encrypt-p
                :obfuscate-names-p uuid-p
                :hash hash
                :ciphers ciphers
                :passphrase nil
                :keyfile-path keyfile
                :key-cache-policy policy
                :key-timeout-minutes timeout
                :accounts-preset preset
                :overwrite-accounts-p (not rerun-p)
                :error nil))))

;; ============================================================================
;; 6. Shared Rendering Helpers
;; ============================================================================

(defun leff-wizard--algo-symbol (entry)
  "Extract the algorithm symbol from crypto registry ENTRY."
  (if (consp entry) (car entry) entry))

(defun leff-wizard--algo-label (sym spec)
  "Return display label for algorithm SYM given optional SPEC plist."
  (let ((name (and (listp spec)
                   (or (plist-get spec :name)
                       (plist-get spec :label)))))
    (if (and (stringp name) (not (string-empty-p name)))
        name
      (symbol-name sym))))

(defun leff-wizard--insert-hint (text)
  "Insert wrapped secondary hint TEXT in `leff-forms-hint-face'."
  (insert leff-ui-indent "  "
          (propertize text 'face 'leff-forms-hint-face)
          "\n"))

(defun leff-wizard--insert-progress-bar (step)
  "Insert an ASCII step progress indicator for STEP (1..4)."
  (let ((labels (list (cons 1 (leff-t 'wizard-step-1-short))
                      (cons 2 (leff-t 'wizard-step-2-short))
                      (cons 3 (leff-t 'wizard-step-3-short))
                      (cons 4 (leff-t 'wizard-step-4-short)))))
    (insert leff-ui-indent)
    (dolist (pair labels)
      (let* ((idx (car pair))
             (lbl (cdr pair))
             (face (cond
                    ((= idx step) 'leff-tab-active-face)
                    ((< idx step) 'success)
                    (t 'shadow))))
        (insert (propertize (format " %s " lbl) 'face face))
        (when (< idx leff-wizard-total-steps)
          (insert (propertize " -> " 'face 'shadow)))))
    (insert "\n\n")))

(defun leff-wizard--insert-error-banner ()
  "Insert the active validation error message if present."
  (let ((err (leff-wizard--get :error)))
    (when (and (stringp err) (not (string-empty-p err)))
      (insert leff-ui-indent
              (propertize (format "! %s" err) 'face 'leff-forms-error-face)
              "\n\n"))))

(defun leff-wizard--insert-nav-bar (step)
  "Insert `[Back]' / `[Next]' (or `[Finish]') controls for STEP."
  (insert "\n")
  (leff-ui-separator)
  (insert leff-ui-indent)
  (if (> step 1)
      (progn
        (leff-ui-action-button "p" (leff-t 'wizard-btn-back)
                               #'leff-wizard--go-prev)
        (insert "   "))
    (when (leff-wizard--get :rerun-p)
      (leff-ui-action-button "c" (leff-t 'wizard-btn-cancel)
                             #'leff-wizard--cancel)
      (insert "   ")))
  (if (< step leff-wizard-total-steps)
      (leff-ui-action-button "n" (leff-t 'wizard-btn-next)
                             #'leff-wizard--go-next t)
    (leff-ui-action-button "f" (leff-t 'wizard-btn-finish)
                           #'leff-wizard--finish t))
  (insert "\n"))

;; ============================================================================
;; 7. Step 1: Interface Language & Base Currency
;; ============================================================================

(defun leff-wizard--currency-valid-p (str)
  "Return non-nil if STR is a valid non-empty currency/commodity code."
  (and (stringp str)
       (not (string-empty-p str))
       (not (string-match-p "[[:space:][:cntrl:]]" str))))

(defun leff-wizard--select-language (lang)
  "Switch wizard and live UI language to LANG and re-render."
  (leff-i18n-set-language lang)
  (leff-wizard--set :language lang)
  (leff-wizard--set-error nil)
  (leff-wizard--render))

(defun leff-wizard--set-currency (code)
  "Set base currency to normalized CODE and re-render."
  (let ((norm (upcase (string-trim (or code "")))))
    (cond
     ((string-empty-p norm)
      (leff-wizard--set-error (leff-t 'wizard-err-curr-empty)))
     ((not (leff-wizard--currency-valid-p norm))
      (leff-wizard--set-error (leff-t 'wizard-err-curr-invalid)))
     (t
      (leff-wizard--set :currency norm)
      (leff-wizard--set-error nil))))
  (leff-wizard--render))

(defun leff-wizard--prompt-currency ()
  "Prompt for base currency with autocomplete and free-form input."
  (let* ((current (leff-wizard--get :currency ""))
         (candidates (delete-dups
                      (append (when (not (string-empty-p current))
                                (list current))
                              (copy-sequence leff-wizard-common-currencies))))
         (raw (completing-read (leff-t 'wizard-s1-curr-prompt)
                               candidates nil nil current)))
    (leff-wizard--set-currency raw)))

(defun leff-wizard--validate-step-1 ()
  "Validate Step 1 inputs; return t on success or set error and return nil."
  (let ((curr (leff-wizard--get :currency "")))
    (cond
     ((or (not (stringp curr)) (string-empty-p (string-trim curr)))
      (leff-wizard--set-error (leff-t 'wizard-err-curr-empty))
      nil)
     ((not (leff-wizard--currency-valid-p (string-trim curr)))
      (leff-wizard--set-error (leff-t 'wizard-err-curr-invalid))
      nil)
     (t
      (leff-wizard--set-error nil)
      t))))

(defun leff-wizard--render-step-1 ()
  "Render Step 1 body (Language and Base Currency)."
  (leff-ui-section-header (leff-t 'wizard-step-1-title))
  (insert leff-ui-indent
          (propertize (leff-t 'wizard-welcome-desc)
                      'face 'leff-forms-description-face)
          "\n")
  (when (leff-wizard--get :rerun-p)
    (insert leff-ui-indent
            (propertize (leff-t 'wizard-rerun-notice) 'face 'warning)
            "\n"))
  (insert "\n")

  ;; Language selection
  (let ((cur-lang (leff-wizard--get :language leff-language))
        (idx 1))
    (insert leff-ui-indent
            (propertize (leff-t 'wizard-s1-lang-label) 'face 'leff-forms-label-face)
            "  ")
    (dolist (lang (leff-i18n-available-languages))
      (let ((target lang)
            (key (when (<= idx 2) (number-to-string idx))))
        (leff-ui-action-button key
                               (leff-i18n-language-name target)
                               (lambda () (leff-wizard--select-language target))
                               (eq cur-lang target))
        (insert " ")
        (setq idx (1+ idx))))
    (insert "\n")
    (leff-wizard--insert-hint (leff-t 'wizard-s1-lang-hint))
    (insert "\n"))

  ;; Base currency selection
  (let ((curr (leff-wizard--get :currency "")))
    (insert leff-ui-indent
            (propertize (leff-t 'wizard-s1-curr-label) 'face 'leff-forms-label-face)
            " "
            (if (string-empty-p curr)
                (propertize "*" 'face 'leff-forms-required-face)
              "")
            " "
            (if (string-empty-p curr)
                (propertize (leff-t 'wizard-s1-curr-unset)
                            'face 'leff-forms-required-face)
              (propertize curr 'face 'success))
            "  ")
    (leff-ui-action-button "3" (leff-t 'wizard-s1-curr-btn)
                           #'leff-wizard--prompt-currency)
    (insert "\n\n")
    (insert leff-ui-indent "  "
            (propertize (leff-t 'wizard-s1-curr-quick) 'face 'shadow)
            " ")
    (dolist (code leff-wizard-quick-currencies)
      (let ((target code))
        (leff-ui-action-button nil target
                               (lambda () (leff-wizard--set-currency target))
                               (string= curr target))
        (insert " ")))
    (insert "\n")
    (leff-wizard--insert-hint (leff-t 'wizard-s1-curr-hint))))

;; ============================================================================
;; 8. Step 2: Production Calendar & Holidays
;; ============================================================================

(defun leff-wizard--toggle-weekend-day (dow)
  "Toggle weekday DOW (0..6) in the wizard weekend list."
  (let ((days (copy-sequence (leff-wizard--get :weekend-days '(6 0)))))
    (if (memq dow days)
        (progn
          (leff-wizard--set :weekend-days (delq dow days))
          (leff-wizard--set-error nil))
      (if (>= (length days) 6)
          (leff-wizard--set-error (leff-t 'wizard-err-all-weekends))
        (leff-wizard--set :weekend-days (append days (list dow)))
        (leff-wizard--set-error nil))))
  (leff-wizard--render))

(defun leff-wizard--set-weekend-preset (days)
  "Set wizard weekend days to DAYS preset and re-render."
  (leff-wizard--set :weekend-days (copy-sequence days))
  (leff-wizard--set-error nil)
  (leff-wizard--render))

(defun leff-wizard--set-week-start (dow)
  "Set wizard first day of week to DOW (0..6) and re-render."
  (leff-wizard--set :week-start-day dow)
  (leff-wizard--set-error nil)
  (leff-wizard--render))

(defun leff-wizard--toggle-emacs-holidays ()
  "Toggle built-in Emacs holidays usage in wizard state."
  (leff-wizard--set :use-emacs-holidays
                    (not (leff-wizard--get :use-emacs-holidays nil)))
  (leff-wizard--set-error nil)
  (leff-wizard--render))

(defun leff-wizard--detect-holiday-format (file content)
  "Detect calendar format (`ics' or `eld') for FILE and CONTENT."
  (let ((ext (downcase (or (file-name-extension file) ""))))
    (cond
     ((string= ext "ics") 'ics)
     ((string= ext "eld") 'eld)
     ((string-match-p "BEGIN:VCALENDAR\\|BEGIN:VEVENT" content) 'ics)
     (t 'eld))))

(defun leff-wizard--choose-holiday-file ()
  "Prompt for a `.eld' or `.ics' holiday file, parse and stage it."
  (let* ((file (read-file-name (leff-t 'wizard-s2-import-prompt) nil nil t)))
    (if (not (and (stringp file) (file-regular-p file) (file-readable-p file)))
        (leff-wizard--set-error (leff-t 'wizard-err-import-unreadable file))
      (condition-case err
          (let* ((content (with-temp-buffer
                            (insert-file-contents file)
                            (buffer-string)))
                 (fmt (leff-wizard--detect-holiday-format file content))
                 (base (file-name-nondirectory file))
                 (pack-id (intern (concat "wizard-"
                                          (file-name-sans-extension base))))
                 (parsed (if (eq fmt 'ics)
                             (leff-time-parse-ics-string content pack-id base)
                           (leff-time-parse-eld-string content pack-id base)))
                 (entries (plist-get parsed :entries))
                 (rules (plist-get parsed :rules)))
            (leff-wizard--set :holiday-import-mode 'now)
            (leff-wizard--set :holiday-import-pack
                              (list :file file
                                    :name base
                                    :id pack-id
                                    :format fmt
                                    :content content
                                    :entries-count (if (hash-table-p entries)
                                                       (hash-table-count entries)
                                                     0)
                                    :rules-count (length rules)))
            (leff-wizard--set-error nil))
        (error
         (leff-wizard--set-error
          (leff-t 'wizard-err-import-parse (error-message-string err)))))))
  (leff-wizard--render))

(defun leff-wizard--set-holiday-import-mode (mode)
  "Switch holiday import MODE (`later' or `now')."
  (leff-wizard--set :holiday-import-mode mode)
  (leff-wizard--set-error nil)
  (if (and (eq mode 'now) (null (leff-wizard--get :holiday-import-pack)))
      (leff-wizard--choose-holiday-file)
    (leff-wizard--render)))

(defun leff-wizard--clear-holiday-file ()
  "Clear any staged holiday import file and revert to `later' mode."
  (leff-wizard--set :holiday-import-pack nil)
  (leff-wizard--set :holiday-import-mode 'later)
  (leff-wizard--set-error nil)
  (leff-wizard--render))

(defun leff-wizard--validate-step-2 ()
  "Validate Step 2 inputs; return t on success or set error and return nil."
  (let ((weekends (leff-wizard--get :weekend-days '(6 0)))
        (mode (leff-wizard--get :holiday-import-mode 'later))
        (pack (leff-wizard--get :holiday-import-pack)))
    (cond
     ((>= (length (delete-dups (copy-sequence weekends))) 7)
      (leff-wizard--set-error (leff-t 'wizard-err-all-weekends))
      nil)
     ((and (eq mode 'now) (null pack))
      (leff-wizard--set-error (leff-t 'wizard-err-import-missing))
      nil)
     (t
      (leff-wizard--set-error nil)
      t))))

(defun leff-wizard--render-step-2 ()
  "Render Step 2 body (Production Calendar and Holidays)."
  (leff-ui-section-header (leff-t 'wizard-step-2-title))

  ;; Weekend days toggle row (Mon..Sun mapped to hotkeys 1..7)
  (let ((weekends (leff-wizard--get :weekend-days '(6 0)))
        (ordered-days '(1 2 3 4 5 6 0))
        (idx 1))
    (insert leff-ui-indent
            (propertize (leff-t 'wizard-s2-weekends-label)
                        'face 'leff-forms-label-face)
            "\n" leff-ui-indent "  ")
    (dolist (dow ordered-days)
      (let ((target dow)
            (key (number-to-string idx))
            (lbl (leff-time-weekday-name dow t)))
        (leff-ui-action-button key lbl
                               (lambda () (leff-wizard--toggle-weekend-day target))
                               (not (null (memq target weekends))))
        (insert " ")
        (setq idx (1+ idx))))
    (insert "\n\n" leff-ui-indent "  "
            (propertize (leff-t 'wizard-s2-presets-label) 'face 'shadow)
            " ")
    (leff-ui-action-button nil (leff-t 'wizard-s2-preset-sat-sun)
                           (lambda () (leff-wizard--set-weekend-preset '(6 0)))
                           (and (= (length weekends) 2)
                                (memq 6 weekends) (memq 0 weekends)))
    (insert " ")
    (leff-ui-action-button nil (leff-t 'wizard-s2-preset-fri-sat)
                           (lambda () (leff-wizard--set-weekend-preset '(5 6)))
                           (and (= (length weekends) 2)
                                (memq 5 weekends) (memq 6 weekends)))
    (insert " ")
    (leff-ui-action-button nil (leff-t 'wizard-s2-preset-sun)
                           (lambda () (leff-wizard--set-weekend-preset '(0)))
                           (and (= (length weekends) 1) (memq 0 weekends)))
    (insert "\n")
    (leff-wizard--insert-hint (leff-t 'wizard-s2-weekends-hint))
    (insert "\n"))

  ;; First day of week
  (let ((wstart (leff-wizard--get :week-start-day 1)))
    (insert leff-ui-indent
            (propertize (leff-t 'wizard-s2-week-start-label)
                        'face 'leff-forms-label-face)
            "  ")
    (dolist (dow '(1 0 6))
      (let ((target dow))
        (leff-ui-action-button nil (leff-time-weekday-name target)
                               (lambda () (leff-wizard--set-week-start target))
                               (= wstart target))
        (insert " ")))
    (insert "\n\n"))

  ;; Built-in Emacs holidays toggle
  (let ((use-hols (leff-wizard--get :use-emacs-holidays nil)))
    (insert leff-ui-indent
            (propertize (leff-t 'wizard-s2-emacs-hols-label)
                        'face 'leff-forms-label-face)
            "  ")
    (leff-ui-action-button "8"
                           (if use-hols
                               (leff-t 'wizard-s2-emacs-hols-on)
                             (leff-t 'wizard-s2-emacs-hols-off))
                           #'leff-wizard--toggle-emacs-holidays
                           use-hols)
    (insert "\n")
    (leff-wizard--insert-hint (leff-t 'wizard-s2-emacs-hols-hint))
    (insert "\n"))

  ;; Holiday calendar import (now or later)
  (let ((mode (leff-wizard--get :holiday-import-mode 'later))
        (pack (leff-wizard--get :holiday-import-pack)))
    (insert leff-ui-indent
            (propertize (leff-t 'wizard-s2-import-label)
                        'face 'leff-forms-label-face)
            "\n" leff-ui-indent "  ")
    (leff-ui-action-button nil (leff-t 'wizard-s2-import-later)
                           (lambda ()
                             (leff-wizard--set-holiday-import-mode 'later))
                           (eq mode 'later))
    (insert "  ")
    (leff-ui-action-button "9" (leff-t 'wizard-s2-import-now)
                           (lambda ()
                             (leff-wizard--set-holiday-import-mode 'now))
                           (eq mode 'now))
    (when (eq mode 'now)
      (insert "\n\n" leff-ui-indent "  ")
      (if pack
          (progn
            (insert (propertize
                     (leff-t 'wizard-s2-import-loaded
                             (plist-get pack :name)
                             (upcase (symbol-name (plist-get pack :format)))
                             (plist-get pack :entries-count)
                             (plist-get pack :rules-count))
                     'face 'success)
                    "\n" leff-ui-indent "  ")
            (leff-ui-action-button nil (leff-t 'wizard-s2-import-choose-btn)
                                   #'leff-wizard--choose-holiday-file)
            (insert " ")
            (leff-ui-action-button nil (leff-t 'wizard-btn-clear)
                                   #'leff-wizard--clear-holiday-file))
        (insert (propertize (leff-t 'wizard-s2-import-none) 'face 'warning)
                "  ")
        (leff-ui-action-button nil (leff-t 'wizard-s2-import-choose-btn)
                               #'leff-wizard--choose-holiday-file)))
    (insert "\n")
    (leff-wizard--insert-hint (leff-t 'wizard-s2-import-hint))))

;; ============================================================================
;; 9. Step 3: Privacy and Cryptography
;; ============================================================================

(defun leff-wizard--toggle-encrypt ()
  "Toggle `:encrypt-p' independently of UUID filename obfuscation."
  (let ((new-val (not (leff-wizard--get :encrypt-p t))))
    (leff-wizard--set :encrypt-p new-val)
    (unless new-val
      (leff-wizard--wipe-passphrase))
    (leff-wizard--set-error nil))
  (leff-wizard--render))

(defun leff-wizard--toggle-uuid ()
  "Toggle `:obfuscate-names-p' independently of encryption."
  (leff-wizard--set :obfuscate-names-p
                    (not (leff-wizard--get :obfuscate-names-p nil)))
  (leff-wizard--set-error nil)
  (leff-wizard--render))

(defun leff-wizard--select-hash (hash-sym)
  "Select HASH-SYM in wizard state and re-render."
  (leff-wizard--set :hash hash-sym)
  (leff-wizard--set-error nil)
  (leff-wizard--render))

(defun leff-wizard--toggle-cipher (cipher-sym)
  "Toggle CIPHER-SYM in the wizard cipher cascade."
  (let ((ciphers (copy-sequence (leff-wizard--get :ciphers))))
    (if (memq cipher-sym ciphers)
        (if (<= (length ciphers) 1)
            (leff-wizard--set-error (leff-t 'wizard-s3-ciphers-min-one))
          (leff-wizard--set :ciphers (delq cipher-sym ciphers))
          (leff-wizard--set-error nil))
      (leff-wizard--set :ciphers (append ciphers (list cipher-sym)))
      (leff-wizard--set-error nil)))
  (leff-wizard--render))

(defun leff-wizard--reset-crypto-defaults ()
  "Reset hash and cipher cascade to defaults (AES-256 + SHA3-512)."
  (leff-wizard--set :hash (leff-wizard--default-hash))
  (leff-wizard--set :ciphers (list (leff-wizard--default-cipher)))
  (leff-wizard--set-error nil)
  (leff-wizard--render))

(defun leff-wizard--prompt-passphrase ()
  "Read master passphrase with confirmation via `leff-sec-read-password'."
  (let ((pass (leff-sec-read-password (leff-t 'wizard-s3-pass-prompt) t)))
    (if (or (not (stringp pass)) (string-empty-p pass))
        (progn
          (when (stringp pass)
            (leff-sec-wipe-string pass))
          (leff-wizard--set-error (leff-t 'wizard-err-pass-empty)))
      (leff-wizard--wipe-passphrase)
      (leff-wizard--set :passphrase pass)
      (leff-wizard--set-error nil)))
  (leff-wizard--render))

(defun leff-wizard--clear-passphrase ()
  "Wipe and clear the staged master passphrase."
  (leff-wizard--wipe-passphrase)
  (leff-wizard--set-error nil)
  (leff-wizard--render))

(defun leff-wizard--select-keyfile ()
  "Prompt for an existing optional keyfile path."
  (let ((path (read-file-name (leff-t 'wizard-s3-keyfile-prompt) nil nil t)))
    (if (and (stringp path) (file-regular-p path) (file-readable-p path))
        (progn
          (leff-wizard--set :keyfile-path (expand-file-name path))
          (leff-wizard--set-error nil))
      (leff-wizard--set-error (leff-t 'wizard-err-keyfile-missing path))))
  (leff-wizard--render))

(defun leff-wizard--generate-keyfile ()
  "Generate a 64-byte random keyfile at a user-selected path."
  (let* ((default-path (expand-file-name "leff.key" leff-wizard-base-directory))
         (target (expand-file-name
                  (read-file-name (leff-t 'wizard-s3-keyfile-gen-prompt)
                                  (file-name-directory default-path)
                                  default-path
                                  nil
                                  "leff.key"))))
    (when (or (not (file-exists-p target))
              (yes-or-no-p (leff-t 'wizard-s3-keyfile-gen-exists target)))
      (condition-case err
          (let* ((dir (file-name-directory target))
                 (raw (if (fboundp 'leff-crypto-random-bytes)
                          (leff-crypto-random-bytes 64)
                        (let ((s (make-string 64 0)))
                          (dotimes (i 64)
                            (aset s i (random 256)))
                          s))))
            (unless (file-directory-p dir)
              (make-directory dir t)
              (ignore-errors (set-file-modes dir leff-vault-dir-modes)))
            (unwind-protect
                (leff-sec-with-temp-secret-buffer
                  (set-buffer-multibyte nil)
                  (let ((coding-system-for-write 'no-conversion))
                    (with-temp-file target
                      (set-buffer-multibyte nil)
                      (insert raw)))
                  (ignore-errors (set-file-modes target leff-vault-file-modes)))
              (leff-sec-wipe-string raw))
            (leff-wizard--set :keyfile-path target)
            (leff-wizard--set-error nil)
            (message "%s" (leff-t 'wizard-s3-keyfile-gen-done target)))
        (error
         (leff-wizard--set-error
          (leff-t 'wizard-err-keyfile-gen (error-message-string err)))))))
  (leff-wizard--render))

(defun leff-wizard--clear-keyfile ()
  "Clear optional keyfile selection."
  (leff-wizard--set :keyfile-path nil)
  (leff-wizard--set-error nil)
  (leff-wizard--render))

(defun leff-wizard--set-key-policy (policy)
  "Select key cache POLICY (`per-action', `timeout', or `session')."
  (leff-wizard--set :key-cache-policy policy)
  (leff-wizard--set-error nil)
  (leff-wizard--render))

(defun leff-wizard--prompt-timeout ()
  "Prompt for idle auto-lock timeout in minutes (> 0)."
  (let* ((raw (read-number (leff-t 'wizard-s3-timeout-prompt)
                           (leff-wizard--get :key-timeout-minutes 15)))
         (mins (truncate raw)))
    (if (and (integerp mins) (> mins 0))
        (progn
          (leff-wizard--set :key-cache-policy 'timeout)
          (leff-wizard--set :key-timeout-minutes mins)
          (leff-wizard--set-error nil))
      (leff-wizard--set-error (leff-t 'wizard-err-timeout-invalid))))
  (leff-wizard--render))

(defun leff-wizard--can-reuse-session-key-p ()
  "Return non-nil if an unlocked session key can be reused on wizard re-run."
  (and (leff-wizard--get :rerun-p)
       leff-vault-encrypt-p
       (leff-vault-unlocked-p)))

(defun leff-wizard--validate-step-3 ()
  "Validate Step 3 privacy and encryption settings."
  (let ((enc-p (leff-wizard--get :encrypt-p t))
        (ciphers (leff-wizard--get :ciphers))
        (pass (leff-wizard--get :passphrase))
        (keyfile (leff-wizard--get :keyfile-path))
        (policy (leff-wizard--get :key-cache-policy 'timeout))
        (timeout (leff-wizard--get :key-timeout-minutes 15)))
    (cond
     ((not enc-p)
      (leff-wizard--set-error nil)
      t)
     ((null ciphers)
      (leff-wizard--set-error (leff-t 'wizard-s3-ciphers-min-one))
      nil)
     ((and (or (not (stringp pass)) (string-empty-p pass))
           (not (leff-wizard--can-reuse-session-key-p)))
      (leff-wizard--set-error (leff-t 'wizard-err-pass-required))
      nil)
     ((and (stringp keyfile)
           (not (string-empty-p keyfile))
           (not (and (file-regular-p keyfile) (file-readable-p keyfile))))
      (leff-wizard--set-error (leff-t 'wizard-err-keyfile-missing keyfile))
      nil)
     ((and (eq policy 'timeout) (or (not (integerp timeout)) (<= timeout 0)))
      (leff-wizard--set-error (leff-t 'wizard-err-timeout-invalid))
      nil)
     (t
      (leff-wizard--set-error nil)
      t))))

(defun leff-wizard--render-step-3 ()
  "Render Step 3 body (Privacy and Encryption)."
  (leff-ui-section-header (leff-t 'wizard-step-3-title))

  (let ((enc-p (leff-wizard--get :encrypt-p t))
        (uuid-p (leff-wizard--get :obfuscate-names-p nil)))
    ;; Independent checkbox 1: Encrypt data
    (insert leff-ui-indent)
    (leff-ui-action-button "1"
                           (if enc-p
                               (leff-t 'wizard-s3-encrypt-on)
                             (leff-t 'wizard-s3-encrypt-off))
                           #'leff-wizard--toggle-encrypt
                           enc-p)
    (insert "\n")
    (leff-wizard--insert-hint (leff-t 'wizard-s3-encrypt-hint))
    (insert "\n")

    ;; Independent checkbox 2: Hide filenames (UUID)
    (insert leff-ui-indent)
    (leff-ui-action-button "2"
                           (if uuid-p
                               (leff-t 'wizard-s3-uuid-on)
                             (leff-t 'wizard-s3-uuid-off))
                           #'leff-wizard--toggle-uuid
                           uuid-p)
    (insert "\n")
    (leff-wizard--insert-hint (leff-t 'wizard-s3-uuid-hint))
    (insert "\n")

    (if (not enc-p)
        (insert leff-ui-indent
                (propertize (leff-t 'wizard-s3-plain-warning) 'face 'warning)
                "\n")
      ;; Encryption parameters sub-section
      (let ((cur-hash (leff-wizard--get :hash (leff-wizard--default-hash)))
            (cur-ciphers (leff-wizard--get :ciphers
                                           (list (leff-wizard--default-cipher))))
            (pass (leff-wizard--get :passphrase))
            (keyfile (leff-wizard--get :keyfile-path))
            (policy (leff-wizard--get :key-cache-policy 'timeout))
            (timeout (leff-wizard--get :key-timeout-minutes 15)))
        (insert leff-ui-indent
                (propertize (leff-t 'wizard-s3-crypto-sec)
                            'face 'leff-forms-section-face)
                "\n")
        (leff-ui-separator)

        ;; Hash selector
        (insert leff-ui-indent
                (propertize (leff-t 'wizard-s3-hash-label)
                            'face 'leff-forms-label-face)
                "\n" leff-ui-indent "  ")
        (if (fboundp 'leff-crypto-list-hashes)
            (dolist (entry (leff-crypto-list-hashes))
              (let* ((sym (leff-wizard--algo-symbol entry))
                     (spec (and (fboundp 'leff-crypto-hash-spec)
                                (leff-crypto-hash-spec sym)))
                     (lbl (leff-wizard--algo-label sym spec)))
                (leff-ui-action-button nil lbl
                                       (lambda () (leff-wizard--select-hash sym))
                                       (eq cur-hash sym))
                (insert " ")))
          (insert (propertize (leff-t 'wizard-s3-crypto-unavail) 'face 'shadow)))
        (insert "\n\n")

        ;; Cipher / Cascade selector
        (insert leff-ui-indent
                (propertize (leff-t 'wizard-s3-ciphers-label)
                            'face 'leff-forms-label-face)
                "  "
                (propertize (leff-t 'wizard-s3-ciphers-order
                                    (mapconcat #'symbol-name cur-ciphers " -> "))
                            'face 'font-lock-constant-face)
                "\n" leff-ui-indent "  ")
        (if (fboundp 'leff-crypto-list-ciphers)
            (progn
              (dolist (entry (leff-crypto-list-ciphers))
                (let* ((sym (leff-wizard--algo-symbol entry))
                       (spec (and (fboundp 'leff-crypto-cipher-spec)
                                  (leff-crypto-cipher-spec sym)))
                       (pos (cl-position sym cur-ciphers :test #'eq))
                       (base-lbl (leff-wizard--algo-label sym spec))
                       (lbl (if pos
                                (format "%d.%s" (1+ pos) base-lbl)
                              base-lbl)))
                  (leff-ui-action-button nil lbl
                                         (lambda ()
                                           (leff-wizard--toggle-cipher sym))
                                         (not (null pos)))
                  (insert " ")))
              (leff-ui-action-button nil (leff-t 'wizard-btn-reset-default)
                                     #'leff-wizard--reset-crypto-defaults))
          (insert (propertize (leff-t 'wizard-s3-crypto-unavail) 'face 'shadow)))
        (insert "\n\n")

        ;; Master passphrase (with confirmation)
        (let ((has-pass (and (stringp pass) (not (string-empty-p pass))))
              (reuse-p (leff-wizard--can-reuse-session-key-p)))
          (insert leff-ui-indent
                  (propertize (leff-t 'wizard-s3-pass-label)
                              'face 'leff-forms-label-face)
                  "  "
                  (cond
                   (has-pass
                    (propertize (leff-t 'wizard-s3-pass-set)
                                'face 'leff-forms-secret-badge-face))
                   (reuse-p
                    (propertize (leff-t 'wizard-s3-pass-existing)
                                'face 'success))
                   (t
                    (propertize (leff-t 'wizard-s3-pass-unset)
                                'face 'leff-forms-required-face)))
                  "  ")
          (leff-ui-action-button "3"
                                 (if has-pass
                                     (leff-t 'wizard-s3-pass-change-btn)
                                   (leff-t 'wizard-s3-pass-btn))
                                 #'leff-wizard--prompt-passphrase)
          (when has-pass
            (insert " ")
            (leff-ui-action-button nil (leff-t 'wizard-btn-clear)
                                   #'leff-wizard--clear-passphrase))
          (insert "\n")
          (leff-wizard--insert-hint (leff-t 'wizard-s3-pass-hint))
          (insert "\n"))

        ;; Optional keyfile
        (insert leff-ui-indent
                (propertize (leff-t 'wizard-s3-keyfile-label)
                            'face 'leff-forms-label-face)
                "  "
                (if (and (stringp keyfile) (not (string-empty-p keyfile)))
                    (propertize keyfile 'face 'font-lock-string-face)
                  (propertize (leff-t 'wizard-s3-keyfile-none) 'face 'shadow))
                "\n" leff-ui-indent "  ")
        (leff-ui-action-button "4" (leff-t 'wizard-s3-keyfile-select)
                               #'leff-wizard--select-keyfile)
        (insert " ")
        (leff-ui-action-button "5" (leff-t 'wizard-s3-keyfile-generate)
                               #'leff-wizard--generate-keyfile)
        (when (and (stringp keyfile) (not (string-empty-p keyfile)))
          (insert " ")
          (leff-ui-action-button nil (leff-t 'wizard-btn-clear)
                                 #'leff-wizard--clear-keyfile))
        (insert "\n")
        (leff-wizard--insert-hint (leff-t 'wizard-s3-keyfile-hint))
        (insert "\n")

        ;; Key cache policy
        (insert leff-ui-indent
                (propertize (leff-t 'wizard-s3-policy-label)
                            'face 'leff-forms-label-face)
                "  ")
        (leff-ui-action-button nil (leff-t 'wizard-s3-policy-per-action)
                               (lambda ()
                                 (leff-wizard--set-key-policy 'per-action))
                               (eq policy 'per-action))
        (insert " ")
        (leff-ui-action-button nil (leff-t 'wizard-s3-policy-timeout)
                               (lambda ()
                                 (leff-wizard--set-key-policy 'timeout))
                               (eq policy 'timeout))
        (insert " ")
        (leff-ui-action-button nil (leff-t 'wizard-s3-policy-session)
                               (lambda ()
                                 (leff-wizard--set-key-policy 'session))
                               (eq policy 'session))
        (insert "\n")
        (when (eq policy 'timeout)
          (insert "\n" leff-ui-indent "  "
                  (propertize (leff-t 'wizard-s3-timeout-label) 'face 'bold)
                  " "
                  (propertize (leff-t 'wizard-s3-timeout-value timeout)
                              'face 'font-lock-constant-face)
                  "  ")
          (leff-ui-action-button "6" (leff-t 'wizard-s3-timeout-btn)
                                 #'leff-wizard--prompt-timeout)
          (insert "\n"))))))

;; ============================================================================
;; 10. Step 4: Starter Chart of Accounts & Summary
;; ============================================================================

(defun leff-wizard--select-accounts-preset (preset)
  "Select chart of accounts PRESET (`minimal' or `ifrs') and re-render."
  (leff-wizard--set :accounts-preset preset)
  (leff-wizard--set-error nil)
  (leff-wizard--render))

(defun leff-wizard--toggle-overwrite-accounts ()
  "Toggle overwriting an existing `accounts.journal' when re-running wizard."
  (leff-wizard--set :overwrite-accounts-p
                    (not (leff-wizard--get :overwrite-accounts-p nil)))
  (leff-wizard--render))

(defun leff-wizard--policy-label (policy timeout)
  "Return localized display string for key cache POLICY and TIMEOUT."
  (cond
   ((eq policy 'per-action) (leff-t 'wizard-s3-policy-per-action))
   ((eq policy 'session) (leff-t 'wizard-s3-policy-session))
   (t (format "%s (%s)"
              (leff-t 'wizard-s3-policy-timeout)
              (leff-t 'wizard-s3-timeout-value timeout)))))

(defun leff-wizard--format-weekends-summary (weekends)
  "Format list of weekday integers WEEKENDS into a localized string."
  (if (null weekends)
      (leff-t 'wizard-s4-none)
    (let ((ordered (cl-remove-if-not (lambda (d) (memq d weekends))
                                     '(1 2 3 4 5 6 0))))
      (mapconcat (lambda (d) (leff-time-weekday-name d t)) ordered ", "))))

(defun leff-wizard--render-step-4 ()
  "Render Step 4 body (Starter Chart of Accounts and Configuration Summary)."
  (leff-ui-section-header (leff-t 'wizard-step-4-title))

  (let ((preset (leff-wizard--get :accounts-preset 'minimal))
        (rerun-p (leff-wizard--get :rerun-p)))
    (insert leff-ui-indent
            (propertize (leff-t 'wizard-s4-preset-label)
                        'face 'leff-forms-label-face)
            "\n\n")

    ;; Option 1: Minimal Universal
    (insert leff-ui-indent)
    (leff-ui-action-button "1" (leff-t 'wizard-s4-preset-minimal)
                           (lambda ()
                             (leff-wizard--select-accounts-preset 'minimal))
                           (eq preset 'minimal))
    (insert "\n")
    (leff-wizard--insert-hint (leff-t 'wizard-s4-preset-minimal-desc))
    (insert "\n")

    ;; Option 2: Extended IFRS
    (insert leff-ui-indent)
    (leff-ui-action-button "2" (leff-t 'wizard-s4-preset-ifrs)
                           (lambda ()
                             (leff-wizard--select-accounts-preset 'ifrs))
                           (eq preset 'ifrs))
    (insert "\n")
    (leff-wizard--insert-hint (leff-t 'wizard-s4-preset-ifrs-desc))
    (insert "\n")

    (when rerun-p
      (let ((ow (leff-wizard--get :overwrite-accounts-p nil)))
        (insert leff-ui-indent)
        (leff-ui-action-button "3"
                               (if ow
                                   (leff-t 'wizard-s4-overwrite-on)
                                 (leff-t 'wizard-s4-overwrite-off))
                               #'leff-wizard--toggle-overwrite-accounts
                               ow)
        (insert "\n\n")))

    ;; Preview of selected chart of accounts
    (insert leff-ui-indent
            (propertize (leff-t 'wizard-s4-preview-header
                                (leff-wizard--accounts-count preset))
                        'face 'leff-forms-section-face)
            "\n")
    (leff-ui-separator)
    (dolist (group (leff-wizard--accounts-spec preset))
      (let ((cat (car group))
            (entries (cdr group)))
        (insert leff-ui-indent
                (propertize (format "* %s (%d):"
                                    (leff-wizard--category-label cat)
                                    (length entries))
                            'face 'bold)
                "\n")
        (let ((names (mapcar #'car entries)))
          (insert leff-ui-indent "  "
                  (propertize (string-join names ", ") 'face 'shadow)
                  "\n"))))
    (insert "\n")

    ;; Review summary
    (let* ((lang (leff-wizard--get :language leff-language))
           (curr (leff-wizard--get :currency ""))
           (weekends (leff-wizard--get :weekend-days '(6 0)))
           (use-hols (leff-wizard--get :use-emacs-holidays nil))
           (pack (leff-wizard--get :holiday-import-pack))
           (enc-p (leff-wizard--get :encrypt-p t))
           (uuid-p (leff-wizard--get :obfuscate-names-p nil))
           (hash (leff-wizard--get :hash (leff-wizard--default-hash)))
           (ciphers (leff-wizard--get :ciphers
                                      (list (leff-wizard--default-cipher))))
           (policy (leff-wizard--get :key-cache-policy 'timeout))
           (timeout (leff-wizard--get :key-timeout-minutes 15)))
      (insert leff-ui-indent
              (propertize (leff-t 'wizard-s4-summary-header)
                          'face 'leff-forms-section-face)
              "\n")
      (leff-ui-separator)
      (insert leff-ui-indent
              (leff-t 'wizard-s4-sum-lang-curr
                      (leff-i18n-language-name lang)
                      curr)
              "\n")
      (insert leff-ui-indent
              (leff-t 'wizard-s4-sum-calendar
                      (leff-wizard--format-weekends-summary weekends)
                      (if use-hols (leff-t 'wizard-s4-yes) (leff-t 'wizard-s4-no))
                      (if (and (eq (leff-wizard--get :holiday-import-mode 'later) 'now)
                               pack)
                          (plist-get pack :name)
                        (leff-t 'wizard-s2-import-later)))
              "\n")
      (insert leff-ui-indent
              (if enc-p
                  (leff-t 'wizard-s4-sum-privacy-enc
                          (mapconcat #'symbol-name ciphers "+")
                          (symbol-name hash)
                          (if uuid-p (leff-t 'wizard-s4-yes) (leff-t 'wizard-s4-no))
                          (leff-wizard--policy-label policy timeout))
                (leff-t 'wizard-s4-sum-privacy-plain
                        (if uuid-p (leff-t 'wizard-s4-yes) (leff-t 'wizard-s4-no))))
              "\n")
      (insert leff-ui-indent
              (leff-t 'wizard-s4-sum-accounts
                      (if (eq preset 'ifrs)
                          (leff-t 'wizard-s4-preset-ifrs)
                        (leff-t 'wizard-s4-preset-minimal)))
              "\n"))))

;; ============================================================================
;; 11. Step Navigation, Rendering, and Finalization
;; ============================================================================

(defun leff-wizard--go-prev ()
  "Move to the previous wizard step."
  (let ((step (leff-wizard--get :step 1)))
    (when (> step 1)
      (leff-wizard--set :step (1- step))
      (leff-wizard--set-error nil)
      (leff-wizard--render))))

(defun leff-wizard--go-next ()
  "Validate the current step and advance to the next step."
  (let* ((step (leff-wizard--get :step 1))
         (ok (cond
              ((= step 1) (leff-wizard--validate-step-1))
              ((= step 2) (leff-wizard--validate-step-2))
              ((= step 3) (leff-wizard--validate-step-3))
              (t t))))
    (when (and ok (< step leff-wizard-total-steps))
      (leff-wizard--set :step (1+ step))
      (leff-wizard--set-error nil))
    (leff-wizard--render)))

(defun leff-wizard--cancel ()
  "Cancel the setup wizard, wiping any staged passphrase."
  (leff-wizard--wipe-passphrase)
  (setq leff-wizard--state nil)
  (message "%s" (leff-t 'wizard-msg-cancelled))
  (leff-ui-open-dashboard))

(defun leff-wizard--ensure-directories ()
  "Create LEFF base directory, vault directory, and standard subdirectories."
  (let ((base (expand-file-name leff-wizard-base-directory))
        (vault-dir (expand-file-name leff-vault-directory)))
    (unless (file-directory-p base)
      (make-directory base t))
    (dolist (sub leff-wizard-subdirectories)
      (let ((dir (expand-file-name sub base)))
        (unless (file-directory-p dir)
          (make-directory dir t))
        (when (member sub '("config" "vault"))
          (ignore-errors (set-file-modes dir leff-vault-dir-modes)))))
    (unless (file-directory-p vault-dir)
      (make-directory vault-dir t))
    (ignore-errors (set-file-modes vault-dir leff-vault-dir-modes))))

(defun leff-wizard--vault-config-changed-p (new-cfg)
  "Return non-nil if NEW-CFG differs from live `leff-vault-*' settings."
  (or (not (eq (not (null leff-vault-encrypt-p))
               (not (null (plist-get new-cfg :encrypt-p)))))
      (not (eq (not (null leff-vault-obfuscate-names-p))
               (not (null (plist-get new-cfg :obfuscate-names-p)))))
      (not (eq leff-vault-hash (plist-get new-cfg :hash)))
      (not (equal leff-vault-ciphers (plist-get new-cfg :ciphers)))))

(defun leff-wizard--vault-has-existing-files-p ()
  "Return non-nil if `leff-vault-directory' already contains stored files."
  (let ((vdir (expand-file-name leff-vault-directory)))
    (and (file-directory-p vdir)
         (not (null (cl-remove-if
                     (lambda (name) (member name '("." "..")))
                     (directory-files vdir)))))))

(defun leff-wizard--write-initial-vault-data (currency preset overwrite-accounts)
  "Write starter calendar, accounts, prices, and profile strictly via `leff-vault'."
  (let ((accounts-path (concat leff-hledger-ledger-prefix "accounts.journal"))
        (prices-path leff-hledger-prices-path)
        (profile (list :version 1
                       :currency currency
                       :accounts-preset preset
                       :initialized-on (leff-time-today-iso))))
    ;; 1. Production calendar state
    (leff-vault-write-string leff-wizard-calendar-vault-path
                             (leff-time-serialize-state))
    ;; 2. Starter chart of accounts
    (when (or overwrite-accounts (not (leff-vault-exists-p accounts-path)))
      (leff-vault-write-string
       accounts-path
       (leff-wizard-format-accounts-journal preset currency)))
    ;; 3. Prices journal placeholder (if missing)
    (unless (leff-vault-exists-p prices-path)
      (leff-vault-write-string
       prices-path
       (format "; LEFF Market Prices Journal\n; Initialized: %s\n\n"
               (leff-time-today-iso))))
    ;; 4. Profile metadata inside vault
    (leff-vault-write-string
     leff-wizard-profile-vault-path
     (let ((print-length nil)
           (print-level nil)
           (print-circle nil))
       (concat (prin1-to-string profile) "\n")))
    ;; 5. Invalidate ledger balance cache
    (leff-hledger-invalidate-cache)))

(defun leff-wizard--finish ()
  "Validate all steps, initialize directories/vault/settings, and open dashboard."
  (cond
   ((not (leff-wizard--validate-step-1))
    (leff-wizard--set :step 1)
    (leff-wizard--render))
   ((not (leff-wizard--validate-step-2))
    (leff-wizard--set :step 2)
    (leff-wizard--render))
   ((not (leff-wizard--validate-step-3))
    (leff-wizard--set :step 3)
    (leff-wizard--render))
   (t
    (condition-case err
        (let* ((lang (leff-wizard--get :language leff-language))
               (currency (leff-wizard--get :currency ""))
               (weekends (leff-wizard--get :weekend-days '(6 0)))
               (week-start (leff-wizard--get :week-start-day 1))
               (use-hols (leff-wizard--get :use-emacs-holidays nil))
               (import-mode (leff-wizard--get :holiday-import-mode 'later))
               (import-pack (leff-wizard--get :holiday-import-pack))
               (enc-p (leff-wizard--get :encrypt-p t))
               (uuid-p (leff-wizard--get :obfuscate-names-p nil))
               (hash (leff-wizard--get :hash (leff-wizard--default-hash)))
               (ciphers (copy-sequence
                         (leff-wizard--get :ciphers
                                           (list (leff-wizard--default-cipher)))))
               (pass (leff-wizard--get :passphrase))
               (keyfile (leff-wizard--get :keyfile-path))
               (policy (leff-wizard--get :key-cache-policy 'timeout))
               (timeout (leff-wizard--get :key-timeout-minutes 15))
               (preset (leff-wizard--get :accounts-preset 'minimal))
               (rerun-p (leff-wizard--get :rerun-p))
               (overwrite-accts (leff-wizard--get :overwrite-accounts-p (not rerun-p)))
               (new-vault-cfg (list :encrypt-p enc-p
                                    :obfuscate-names-p uuid-p
                                    :hash hash
                                    :ciphers ciphers))
               (has-existing (leff-wizard--vault-has-existing-files-p)))
          ;; 1. Ensure directory layout exists
          (leff-wizard--ensure-directories)

          ;; 2. Apply language, calendar, and security policy
          (leff-i18n-set-language lang)
          (leff-time-set-weekend-days weekends)
          (leff-time-set-week-start-day week-start)
          (leff-time-set-use-emacs-holidays use-hols)
          (when (and (eq import-mode 'now) import-pack)
            (if (eq (plist-get import-pack :format) 'ics)
                (leff-time-import-ics-string (plist-get import-pack :content)
                                             (plist-get import-pack :id)
                                             (plist-get import-pack :name))
              (leff-time-import-eld-string (plist-get import-pack :content)
                                           (plist-get import-pack :id)
                                           (plist-get import-pack :name))))
          (leff-sec-set-key-cache-policy policy timeout)

          ;; 3. Configure / migrate vault and write initial data via `leff-vault'
          (cond
           ((and rerun-p has-existing (leff-wizard--vault-config-changed-p new-vault-cfg))
            (setq leff-vault-keyfile-path keyfile)
            (leff-vault-migrate new-vault-cfg)
            (if (and enc-p (stringp pass) (not (string-empty-p pass)))
                (leff-vault-with-passphrase pass
                  (leff-wizard--write-initial-vault-data
                   currency preset overwrite-accts))
              (leff-wizard--write-initial-vault-data
               currency preset overwrite-accts)))
           (t
            (setq leff-vault-encrypt-p enc-p
                  leff-vault-obfuscate-names-p uuid-p
                  leff-vault-hash hash
                  leff-vault-ciphers ciphers
                  leff-vault-keyfile-path keyfile)
            (if (not enc-p)
                (leff-wizard--write-initial-vault-data
                 currency preset overwrite-accts)
              (if (and (stringp pass) (not (string-empty-p pass)))
                  (progn
                    (leff-vault-with-passphrase pass
                      (leff-wizard--write-initial-vault-data
                       currency preset overwrite-accts))
                    (when (leff-sec-should-cache-key-p)
                      (leff-vault-unlock pass)))
                (leff-wizard--write-initial-vault-data
                 currency preset overwrite-accts)))))

          ;; 4. Synchronize `leff-settings' and persist bootstrap `settings.eld'
          (let ((bootstrap
                 (list :version 1
                       :wizard-completed-p t
                       :initialized-on (leff-time-today-iso)
                       :language lang
                       :currency currency
                       :button-scale (leff-ui-get-setting
                                      :button-scale
                                      leff-ui-default-button-scale)
                       :warehouse-link-balance-p leff-warehouse-link-balance-p
                       :weekend-days weekends
                       :week-start-day week-start
                       :use-emacs-holidays use-hols
                       :encrypt-p enc-p
                       :obfuscate-names-p uuid-p
                       :hash hash
                       :ciphers ciphers
                       :keyfile-path keyfile
                       :key-cache-policy policy
                       :key-timeout-minutes timeout
                       :accounts-preset preset
                       :vault-directory (expand-file-name leff-vault-directory))))
            (leff-ui-set-setting :language lang t)
            (leff-ui-set-setting :currency currency t)
            (leff-ui-set-setting :weekend-days weekends t)
            (leff-ui-set-setting :week-start-day week-start t)
            (leff-ui-set-setting :use-emacs-holidays use-hols t)
            (leff-ui-set-setting :encrypt-p enc-p t)
            (leff-ui-set-setting :obfuscate-names-p uuid-p t)
            (leff-ui-set-setting :hash hash t)
            (leff-ui-set-setting :ciphers ciphers t)
            (leff-ui-set-setting :keyfile-path keyfile t)
            (leff-ui-set-setting :key-cache-policy policy t)
            (leff-ui-set-setting :key-timeout-minutes timeout t)
            (leff-ui-set-setting :accounts-preset preset t)
            (leff-ui-set-setting :wizard-completed-p t)
            (leff-wizard-save-settings bootstrap)
            (leff-bus-publish :wizard-completed :settings bootstrap))

          ;; 5. Wipe staged passphrase and open main dashboard
          (leff-wizard--wipe-passphrase)
          (setq leff-wizard--state nil)
          (message "%s" (leff-t 'wizard-msg-completed))
          (leff-ui-open-dashboard))
      (error
       (leff-wizard--set-error
        (leff-t 'wizard-err-finish-failed (error-message-string err)))
       (leff-wizard--render))))))

(defun leff-wizard--render ()
  "Render the active wizard step inside `*LEFF*' via `leff-ui-render'."
  (unless leff-wizard--state
    (leff-wizard--init-state))
  (let* ((step (leff-wizard--get :step 1))
         (title (leff-t 'wizard-title step leff-wizard-total-steps))
         (bindings
          (append
           (when (> step 1)
             (list (cons "p" #'leff-wizard--go-prev)))
           (when (and (= step 1) (leff-wizard--get :rerun-p))
             (list (cons "c" #'leff-wizard--cancel)))
           (if (< step leff-wizard-total-steps)
               (list (cons "n" #'leff-wizard--go-next))
             (list (cons "f" #'leff-wizard--finish))))))
    (leff-ui-render
     'wizard
     title
     (lambda ()
       (leff-wizard--insert-progress-bar step)
       (leff-wizard--insert-error-banner)
       (cond
        ((= step 1) (leff-wizard--render-step-1))
        ((= step 2) (leff-wizard--render-step-2))
        ((= step 3) (leff-wizard--render-step-3))
        ((= step 4) (leff-wizard--render-step-4)))
       (leff-wizard--insert-nav-bar step))
     bindings)))

;; ============================================================================
;; 12. Public Entry Points & Integrations
;; ============================================================================

;;;###autoload
(defun leff-wizard-start (&optional force)
  "Launch the 4-step LEFF setup wizard interactively.
When FORCE is non-nil (or called interactively), always opens the wizard
even if LEFF has already been initialized, preloading existing settings."
  (interactive "P")
  (if (or force (called-interactively-p 'any) (not (leff-wizard-initialized-p)))
      (progn
        (leff-wizard--init-state)
        (leff-wizard--render)
        t)
    nil))

;;;###autoload
(defun leff-wizard-open ()
  "Interactive alias for `leff-wizard-start' intended for Settings and `M-x'."
  (interactive)
  (leff-wizard-start t))

;;;###autoload
(defun leff-wizard-maybe-start ()
  "Start the setup wizard automatically if LEFF is not yet initialized.
Checks `~/leff/config/settings.eld' (`leff-wizard-settings-file') for
`:wizard-completed-p'.  Returns non-nil if the wizard was launched;
otherwise applies saved settings and returns nil."
  (if (leff-wizard-initialized-p)
      (progn
        (leff-wizard-apply-saved-settings)
        nil)
    (leff-wizard-start t)
    t))

(defun leff-wizard--render-help ()
  "Render contextual help text for the `wizard' view."
  (leff-t 'wizard-help-text))

;; Register contextual help, bus trigger, and lock-hook passphrase cleanup.
(leff-ui-register-help 'wizard #'leff-wizard--render-help)
(leff-bus-subscribe :wizard-open (lambda (&rest _) (leff-wizard-start t)))
(leff-sec-register-lock-hook #'leff-wizard--wipe-passphrase)

(provide 'leff-wizard)

;;; leff-wizard.el ends here
