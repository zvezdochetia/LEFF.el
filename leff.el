;;; leff.el --- Personal cross-platform ERP system for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 LEFF Contributors
;;
;; Author: LEFF Contributors
;; Version: 1.0.0
;; Package-Requires: ((emacs "27.2"))
;; Keywords: finance, calendar, outlines, tools, convenience
;; URL: https://github.com/zvezdochetia/LEFF.el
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

;; Root entry point for LEFF, a personal cross-platform ERP system written
;; purely in Emacs Lisp for GNU Emacs 27.2+ (desktop GUI, terminal TTY, and
;; Android) with zero external dependencies.
;;
;; Responsibilities:
;; - Automatically adds `core/', `crypto/', `data/', `ui/', and `modules/'
;;   subdirectories relative to `leff.el' to `load-path' (at both compile
;;   time and load time).
;; - Loads all LEFF subsystems in strict dependency order:
;;   `core/' -> `crypto/' (hashes, ciphers, registry, vault) ->
;;   `data/' -> `ui/' -> `modules/'.
;; - Manages the non-sensitive bootstrap configuration file
;;   `~/leff/config/settings.eld' (never storing passphrases or keys).
;; - Provides the `;;;###autoload' interactive command `leff', which creates
;;   `~/leff/{config,vault,calendars,law,cache}', launches `leff-wizard-start'
;;   on first run, or opens the main dashboard `leff-main-menu' in `*LEFF*'.
;; - Renders `leff-main-menu' with:
;;   * KPI cards (`leff-charts-kpi-cards'): Balance, Period Net Flow, and
;;     Overall Risk indicator (`leff-mod-risk'), computed strictly via
;;     `leff-math'.
;;   * Large section buttons 1..7 with `[?]' spoilers: Finance, Warehouse,
;;     Counterparties & Reports, Law, Tasks & Calendar, Risks, Feeds & Markets.
;;   * Optional compact feed/chart widget at the bottom of the dashboard
;;     when enabled in settings.

;;; Code:

;; ============================================================================
;; 1. Load-Path Setup & Subsystem Loading (Strict Dependency Order)
;; ============================================================================

(eval-and-compile
  (defconst leff-load-subdirectories
    '("core" "crypto" "data" "ui" "modules")
    "Ordered LEFF source subdirectories added to `load-path'.")

  (defun leff--resolve-root-directory ()
    "Resolve the directory containing `leff.el' at load or compile time."
    (let ((src (or load-file-name
                   (and (boundp 'byte-compile-current-file)
                        byte-compile-current-file)
                   buffer-file-name)))
      (if src
          (file-name-directory (expand-file-name src))
        default-directory)))

  (defvar leff-root-directory (leff--resolve-root-directory)
    "Directory where the LEFF package source files reside.")

  (defun leff-setup-load-path (&optional root-dir)
    "Add LEFF subdirectories under ROOT-DIR to `load-path'.
Returns the normalized root directory."
    (let ((root (file-name-as-directory
                 (expand-file-name (or root-dir leff-root-directory)))))
      (add-to-list 'load-path (directory-file-name root))
      (dolist (sub leff-load-subdirectories)
        (let ((dir (expand-file-name sub root)))
          (when (file-directory-p dir)
            (add-to-list 'load-path dir))))
      root))

  (leff-setup-load-path leff-root-directory))

;; Built-in Emacs libraries (GNU Emacs 27.2+)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)

;; Layer 0: Core (core/)
(require 'leff-i18n)
(require 'leff-bus)
(require 'leff-math)
(require 'leff-sec)
(require 'leff-time)

;; Layer 1: Cryptography (crypto/) — hashes, ciphers, registry, vault
(require 'leff-hash-sha3)
(require 'leff-hash-blake3)
(require 'leff-hash-streebog)
(require 'leff-cipher-aes)
(require 'leff-cipher-chacha20)
(require 'leff-cipher-camellia)
(require 'leff-cipher-kuznyechik)
(require 'leff-cipher-threefish)
(require 'leff-crypto)
(require 'leff-vault)

;; Layer 2: Data & Exchange (data/)
(require 'leff-hledger-parser)
(require 'leff-hledger-writer)
(require 'leff-io)

;; Layer 3: User Interface (ui/)
(require 'leff-ui)
(require 'leff-charts)
(require 'leff-forms)
(require 'leff-wizard)

;; Layer 4: Functional Modules (modules/)
(require 'leff-mod-calendar)
(require 'leff-mod-law)
(require 'leff-mod-finance)
(require 'leff-mod-warehouse)
(require 'leff-mod-reports)
(require 'leff-mod-feeds)
(require 'leff-mod-risk)

;; ============================================================================
;; 2. Customization & Constants
;; ============================================================================

(defgroup leff nil
  "LEFF personal cross-platform ERP system."
  :group 'applications
  :prefix "leff-")

(defcustom leff-directory (expand-file-name "~/leff")
  "Root workspace directory for LEFF configuration, vault, and caches."
  :type 'directory
  :group 'leff)

(defcustom leff-settings-file
  (expand-file-name "~/leff/config/settings.eld")
  "Path to the non-sensitive LEFF bootstrap configuration file (`settings.eld').
Never stores passphrases, derived keys, or secret keyfile contents."
  :type 'file
  :group 'leff)

(defcustom leff-dashboard-period 'month
  "Default reporting period for dashboard Net Flow and Risk KPI cards."
  :type '(choice (const :tag "Week" week)
                 (const :tag "Month" month)
                 (const :tag "Quarter" quarter)
                 (const :tag "Year" year))
  :group 'leff)

(defcustom leff-dashboard-show-feed-widget nil
  "When non-nil, render a compact feed/chart widget at the bottom of the dashboard."
  :type 'boolean
  :group 'leff)

(defcustom leff-dashboard-feed-provider-id nil
  "Identifier of the feed provider shown in the optional dashboard widget.
When nil, LEFF selects the first enabled provider that has cached data."
  :type '(choice (const :tag "Automatic" nil)
                 (symbol :tag "Provider ID")
                 (string :tag "Provider ID (string)"))
  :group 'leff)

(defcustom leff-dashboard-feed-max-items 5
  "Maximum number of feed items or bars displayed in the dashboard widget."
  :type 'integer
  :group 'leff)

(defcustom leff-dashboard-chart-width 500
  "Width in pixels for the optional compact chart widget on the dashboard."
  :type 'integer
  :group 'leff)

(defcustom leff-dashboard-chart-height 130
  "Height in pixels for the optional compact chart widget on the dashboard."
  :type 'integer
  :group 'leff)

(defconst leff-version "1.0.0"
  "Current LEFF package version string.")

(defconst leff-base-subdirectories
  '("config" "vault" "calendars" "law" "cache")
  "Base directories created under `leff-directory' on startup.")

(defconst leff--dashboard-periods '(week month quarter year)
  "Ordered list of dashboard KPI periods for quick cycling.")

(defconst leff--forbidden-settings-keys
  '(:passphrase :password :secret :key :master-key :session-key
                :keyfile-bytes :raw-key :derived-key :token :api-key)
  "Property list keys that must never be written to `settings.eld'.")

(defvar leff--saving-settings-p nil
  "Guard flag to prevent recursive saves from settings bus hooks.")

;; ============================================================================
;; 3. Localization (`en' and `ru')
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((leff-main-title             . "Main Menu")
   (leff-status-currency        . "Currency: %s")
   (leff-status-currency-unset  . "not set")
   (leff-status-period          . "Period: %s")
   (leff-status-vault-unlocked  . "Vault: encrypted (unlocked)")
   (leff-status-vault-locked    . "Vault: encrypted (LOCKED)")
   (leff-status-vault-plain     . "Vault: plaintext")
   (leff-btn-period             . "Period: %s")
   (leff-btn-new-tx             . "New transaction")
   (leff-btn-unlock             . "Unlock vault")
   (leff-btn-widget-on          . "Widget: ON")
   (leff-btn-widget-off         . "Widget: OFF")
   (leff-btn-widget-pick        . "Select feed")
   (leff-btn-widget-refresh     . "Refresh feed")
   (leff-btn-open-feeds         . "Open Feeds & Markets")
   ;; KPI cards
   (leff-kpi-balance            . "Balance")
   (leff-kpi-net-flow           . "Net Flow")
   (leff-kpi-risk               . "Overall Risk")
   (leff-kpi-locked             . "Locked")
   (leff-kpi-locked-sub         . "Press [u] to unlock")
   (leff-kpi-no-data            . "No data")
   (leff-kpi-as-of              . "As of %s")
   (leff-kpi-assets-debt        . "A: %s  L: %s")
   (leff-kpi-in-out             . "+%s / -%s")
   (leff-kpi-period-sub         . "%s")
   (leff-kpi-risk-alerts        . "Alerts: %d (%s)")
   (leff-kpi-risk-clean         . "No active alerts (%s)")
   (leff-risk-low               . "Low")
   (leff-risk-medium            . "Medium")
   (leff-risk-high              . "High")
   (leff-risk-unknown           . "Unknown")
   ;; Sections 1..7
   (leff-sections-header        . "Workspace Sections")
   (leff-sec-finance            . "Finance")
   (leff-sec-finance-desc       . "Double-entry ledger, period budgets, account balances, price history, and data import/export.")
   (leff-sec-warehouse          . "Warehouse")
   (leff-sec-warehouse-desc     . "Inventory and property records, customizable schema, valuation, depreciation, and balance posting.")
   (leff-sec-reports            . "Counterparties & Reports")
   (leff-sec-reports-desc       . "Counterparty directory, multi-standard financial statements, ratio analysis, and linked transactions.")
   (leff-sec-law                . "Law")
   (leff-sec-law-desc           . "Local legal document search with folder/type filters, context highlights, and external lookup.")
   (leff-sec-calendar           . "Tasks & Calendar")
   (leff-sec-calendar-desc      . "Org tasks and deadlines, production calendar, workday deadline shifts, and holiday pack imports.")
   (leff-sec-risk               . "Risks")
   (leff-sec-risk-desc          . "Multi-bucket risk scoring (time, money, debt, behavior, counterparty) with actionable alerts.")
   (leff-sec-feeds              . "Feeds & Markets")
   (leff-sec-feeds-desc         . "Configurable asynchronous feeds (FX rates, quotes, weather, RSS/Atom) with local caching.")
   ;; Feed widget
   (leff-widget-header          . "Feed Widget: %s")
   (leff-widget-header-empty    . "Feed Widget")
   (leff-widget-updated         . "Cached: %s")
   (leff-widget-no-providers    . "No enabled feed providers configured yet.")
   (leff-widget-no-cache        . "No cached data for this feed yet. Press [r] to refresh.")
   (leff-widget-pick-prompt     . "Select feed for dashboard widget: ")
   (leff-widget-pick-auto       . "(Automatic - first cached feed)")
   (leff-widget-fetching        . "Refreshing feed '%s'...")
   (leff-widget-refreshed       . "Feed '%s' updated.")
   (leff-widget-untitled        . "(Untitled)")
   ;; Messages & Help
   (leff-msg-vault-unlocked     . "Vault unlocked.")
   (leff-msg-unlock-failed      . "Could not unlock vault: %s")
   (leff-msg-settings-saved     . "Settings saved to %s")
   (leff-help-dashboard         . "Navigate sections with keys [1]-[7] or TAB/RET on buttons. Press [?] on any section row to toggle its description. Use [p] to switch the KPI period, [+] to add a transaction, [u] to unlock an encrypted vault, [w] to toggle the bottom feed widget, [s] for Settings, [L] to lock the vault, and [q] to quit.")))

(leff-i18n-register-dict
 'ru
 '((leff-main-title             . "Главное меню")
   (leff-status-currency        . "Валюта: %s")
   (leff-status-currency-unset  . "не задана")
   (leff-status-period          . "Период: %s")
   (leff-status-vault-unlocked  . "Сейф: шифрование (открыт)")
   (leff-status-vault-locked    . "Сейф: шифрование (ЗАБЛОКИРОВАН)")
   (leff-status-vault-plain     . "Сейф: открытый режим")
   (leff-btn-period             . "Период: %s")
   (leff-btn-new-tx             . "Новая проводка")
   (leff-btn-unlock             . "Разблокировать сейф")
   (leff-btn-widget-on          . "Виджет: ВКЛ")
   (leff-btn-widget-off         . "Виджет: ВЫКЛ")
   (leff-btn-widget-pick        . "Выбрать ленту")
   (leff-btn-widget-refresh     . "Обновить ленту")
   (leff-btn-open-feeds         . "Открыть Ленты и рынки")
   ;; KPI cards
   (leff-kpi-balance            . "Баланс")
   (leff-kpi-net-flow           . "Чистый поток")
   (leff-kpi-risk               . "Общий риск")
   (leff-kpi-locked             . "Заблокирован")
   (leff-kpi-locked-sub         . "Нажмите [u] для открытия")
   (leff-kpi-no-data            . "Нет данных")
   (leff-kpi-as-of              . "На %s")
   (leff-kpi-assets-debt        . "А: %s  О: %s")
   (leff-kpi-in-out             . "+%s / -%s")
   (leff-kpi-period-sub         . "%s")
   (leff-kpi-risk-alerts        . "Сигналов: %d (%s)")
   (leff-kpi-risk-clean         . "Угроз не выявлено (%s)")
   (leff-risk-low               . "Низкий")
   (leff-risk-medium            . "Средний")
   (leff-risk-high              . "Высокий")
   (leff-risk-unknown           . "Неизвестно")
   ;; Sections 1..7
   (leff-sections-header        . "Разделы системы")
   (leff-sec-finance            . "Финансы")
   (leff-sec-finance-desc       . "Двойная запись hledger, бюджеты по периодам, остатки по счетам, курсы и импорт/экспорт.")
   (leff-sec-warehouse          . "Склад")
   (leff-sec-warehouse-desc     . "Учёт имущества и запасов, настраиваемая схема, оценка, амортизация и постановка на баланс.")
   (leff-sec-reports            . "Контрагенты и отчётность")
   (leff-sec-reports-desc       . "Справочник контрагентов, финансовая отчётность разных стандартов, коэффициенты и проводки.")
   (leff-sec-law                . "Законы")
   (leff-sec-law-desc           . "Поиск по локальной правовой базе с фильтрами папок и форматов, подсветкой и внешним поиском.")
   (leff-sec-calendar           . "Дела и календарь")
   (leff-sec-calendar-desc      . "Задачи и дедлайны Org, производственный календарь, перенос сроков на рабочие дни и праздники.")
   (leff-sec-risk               . "Риски")
   (leff-sec-risk-desc          . "Многофакторная оценка рисков (время, деньги, долги, поведение, контрагенты) и рекомендации.")
   (leff-sec-feeds              . "Ленты и рынки")
   (leff-sec-feeds-desc         . "Настраиваемые асинхронные ленты (курсы валют, котировки, погода, RSS/Atom) с локальным кэшем.")
   ;; Feed widget
   (leff-widget-header          . "Виджет ленты: %s")
   (leff-widget-header-empty    . "Виджет ленты")
   (leff-widget-updated         . "Кэш: %s")
   (leff-widget-no-providers    . "Активных источников лент пока нет.")
   (leff-widget-no-cache        . "Кэш для выбранной ленты ещё пуст. Нажмите [r] для обновления.")
   (leff-widget-pick-prompt     . "Выберите ленту для виджета на главной: ")
   (leff-widget-pick-auto       . "(Автоматически - первая кэшированная лента)")
   (leff-widget-fetching        . "Обновление ленты «%s»...")
   (leff-widget-refreshed       . "Лента «%s» обновлена.")
   (leff-widget-untitled        . "(Без заголовка)")
   ;; Messages & Help
   (leff-msg-vault-unlocked     . "Хранилище разблокировано.")
   (leff-msg-unlock-failed      . "Не удалось открыть хранилище: %s")
   (leff-msg-settings-saved     . "Настройки сохранены в %s")
   (leff-help-dashboard         . "Открывайте разделы клавишами [1]-[7] или TAB/RET по кнопкам. Кнопка [?] рядом с разделом раскрывает описание. Клавиша [p] меняет период KPI, [+] создаёт проводку, [u] разблокирует зашифрованный сейф, [w] включает/выключает виджет ленты, [s] открывает Настройки, [L] блокирует сейф, [q] закрывает LEFF.")))

;; ============================================================================
;; 4. Directory Layout & Bootstrap Configuration (`~/leff/config/settings.eld')
;; ============================================================================

(defun leff--settings-path (&optional file)
  "Return expanded path to the bootstrap settings file.
Uses FILE if provided, otherwise `leff-settings-file'."
  (expand-file-name
   (or file
       leff-settings-file
       (expand-file-name "config/settings.eld" leff-directory))))

(defun leff-ensure-directories (&optional base-dir)
  "Create base LEFF directories under BASE-DIR (`leff-directory').
Creates `config', `vault', `calendars', `law', and `cache' subdirectories
and applies restrictive permissions on `config' and `vault'."
  (let* ((root (expand-file-name (or base-dir leff-directory)))
         (vault-dir (expand-file-name leff-vault-directory))
         (law-dir (expand-file-name leff-law-directory))
         (feeds-cache-dir (expand-file-name leff-mod-feeds-cache-directory)))
    (unless (file-directory-p root)
      (make-directory root t))
    (dolist (sub leff-base-subdirectories)
      (let ((dir (expand-file-name sub root)))
        (unless (file-directory-p dir)
          (make-directory dir t))
        (when (member sub '("config" "vault"))
          (ignore-errors (set-file-modes dir leff-vault-dir-modes)))))
    (unless (file-directory-p vault-dir)
      (make-directory vault-dir t))
    (ignore-errors (set-file-modes vault-dir leff-vault-dir-modes))
    (unless (file-directory-p law-dir)
      (make-directory law-dir t))
    (unless (file-directory-p feeds-cache-dir)
      (make-directory feeds-cache-dir t))
    root))

(defun leff-default-settings ()
  "Return a fresh property list of default non-sensitive LEFF settings."
  (list :version 1
        :wizard-completed-p nil
        :initialized-on nil
        :language 'en
        :currency ""
        :button-scale leff-ui-default-button-scale
        :encrypt-p t
        :obfuscate-names-p nil
        :hash leff-crypto-default-hash
        :ciphers (list leff-crypto-default-cipher)
        :crypto-ignore-gnutls nil
        :key-cache-policy 'timeout
        :key-timeout-minutes 15
        :keyfile-path nil
        :warehouse-link-balance-p t
        :weekend-days '(6 0)
        :week-start-day 1
        :use-emacs-holidays nil
        :accounts-preset 'minimal
        :vault-directory (expand-file-name leff-vault-directory)
        :dashboard-period leff-dashboard-period
        :dashboard-show-feed-widget leff-dashboard-show-feed-widget
        :dashboard-feed-provider-id leff-dashboard-feed-provider-id))

(defun leff--sanitize-settings (plist)
  "Return a copy of PLIST stripped of any secret or credential keys."
  (let ((clean nil)
        (tail plist))
    (while tail
      (let ((k (car tail))
            (v (cadr tail)))
        (when (and (keywordp k)
                   (not (memq k leff--forbidden-settings-keys)))
          (setq clean (plist-put clean k v))))
      (setq tail (cddr tail)))
    clean))

(defun leff--merge-plists (base override)
  "Merge OVERRIDE plist entries onto a copy of BASE plist."
  (let ((out (copy-sequence base))
        (tail override))
    (while tail
      (let ((k (car tail))
            (v (cadr tail)))
        (when (keywordp k)
          (setq out (plist-put out k v))))
      (setq tail (cddr tail)))
    out))

(defun leff--read-settings-raw (&optional file)
  "Safely parse settings plist from FILE without evaluating code.
Returns nil if FILE does not exist, is unreadable, or is invalid."
  (let ((path (leff--settings-path file)))
    (when (and (file-exists-p path) (file-readable-p path))
      (condition-case nil
          (with-temp-buffer
            (insert-file-contents path)
            (let* ((read-circle nil)
                   (data (car (read-from-string (buffer-string)))))
              (when (and (listp data)
                         (or (null data) (keywordp (car data))))
                (leff--sanitize-settings data))))
        (error nil)))))

(defun leff-apply-settings (plist)
  "Apply non-sensitive settings PLIST to all live LEFF subsystems.
Returns the sanitized settings plist."
  (let ((cfg (leff--sanitize-settings
              (leff--merge-plists (leff-default-settings) plist))))
    ;; Language
    (let ((lang (plist-get cfg :language)))
      (when (memq lang (leff-i18n-available-languages))
        (leff-i18n-set-language lang)
        (leff-ui-set-setting :language lang t)))
    ;; Currency
    (let ((curr (plist-get cfg :currency)))
      (leff-ui-set-setting :currency (if (stringp curr) curr "") t))
    ;; Button scale
    (let ((scale (plist-get cfg :button-scale)))
      (when (and (numberp scale) (>= scale 0.8) (<= scale 3.0))
        (leff-ui-set-setting :button-scale scale t)
        (leff-ui-set-button-scale scale)))
    ;; Encryption & filename obfuscation
    (let ((enc-p (not (null (plist-get cfg :encrypt-p))))
          (uuid-p (not (null (plist-get cfg :obfuscate-names-p)))))
      (setq leff-vault-encrypt-p enc-p
            leff-vault-obfuscate-names-p uuid-p)
      (leff-ui-set-setting :encrypt-p enc-p t)
      (leff-ui-set-setting :obfuscate-names-p uuid-p t))
    ;; Hash, cipher cascade, GnuTLS ignore flag
    (let ((hash (plist-get cfg :hash))
          (ciphers (plist-get cfg :ciphers))
          (ignore-gnutls (not (null (plist-get cfg :crypto-ignore-gnutls)))))
      (when (symbolp hash)
        (setq leff-vault-hash hash)
        (leff-ui-set-setting :hash hash t))
      (when (and (listp ciphers) ciphers)
        (setq leff-vault-ciphers (copy-sequence ciphers))
        (leff-ui-set-setting :ciphers leff-vault-ciphers t))
      (setq leff-crypto-ignore-gnutls ignore-gnutls)
      (leff-ui-set-setting :crypto-ignore-gnutls ignore-gnutls t))
    ;; Key cache policy and optional keyfile path
    (let* ((policy (plist-get cfg :key-cache-policy))
           (mins (plist-get cfg :key-timeout-minutes))
           (keyfile (plist-get cfg :keyfile-path)))
      (when (memq policy '(per-action timeout session))
        (let ((valid-mins (if (and (integerp mins) (> mins 0))
                              mins
                            leff-sec-key-timeout-minutes)))
          (leff-sec-set-key-cache-policy policy valid-mins)
          (leff-ui-set-setting :key-cache-policy policy t)
          (leff-ui-set-setting :key-timeout-minutes valid-mins t)))
      (setq leff-vault-keyfile-path (and (stringp keyfile)
                                         (not (string-empty-p keyfile))
                                         keyfile))
      (leff-ui-set-setting :keyfile-path leff-vault-keyfile-path t))
    ;; Warehouse balance link flag
    (let ((link-p (not (null (plist-get cfg :warehouse-link-balance-p)))))
      (setq leff-warehouse-link-balance-p link-p)
      (leff-ui-set-setting :warehouse-link-balance-p link-p t))
    ;; Production calendar parameters
    (when (plist-member cfg :weekend-days)
      (let ((days (plist-get cfg :weekend-days)))
        (ignore-errors (leff-time-set-weekend-days days))
        (leff-ui-set-setting :weekend-days days t)))
    (when (plist-member cfg :week-start-day)
      (let ((day (plist-get cfg :week-start-day)))
        (ignore-errors (leff-time-set-week-start-day day))
        (leff-ui-set-setting :week-start-day day t)))
    (when (plist-member cfg :use-emacs-holidays)
      (let ((hols (not (null (plist-get cfg :use-emacs-holidays)))))
        (leff-time-set-use-emacs-holidays hols)
        (leff-ui-set-setting :use-emacs-holidays hols t)))
    ;; Accounts preset & wizard status
    (when (plist-member cfg :accounts-preset)
      (leff-ui-set-setting :accounts-preset (plist-get cfg :accounts-preset) t))
    (leff-ui-set-setting :wizard-completed-p
                         (not (null (plist-get cfg :wizard-completed-p))) t)
    ;; Dashboard period & feed widget settings
    (let ((period (plist-get cfg :dashboard-period))
          (show-w (not (null (plist-get cfg :dashboard-show-feed-widget))))
          (feed-id (plist-get cfg :dashboard-feed-provider-id)))
      (when (memq period leff--dashboard-periods)
        (setq leff-dashboard-period period)
        (leff-ui-set-setting :dashboard-period period t))
      (setq leff-dashboard-show-feed-widget show-w
            leff-dashboard-feed-provider-id feed-id)
      (leff-ui-set-setting :dashboard-show-feed-widget show-w t)
      (leff-ui-set-setting :dashboard-feed-provider-id feed-id t))
    cfg))

(defun leff-load-settings (&optional file)
  "Load LEFF settings from FILE (`~/leff/config/settings.eld') and apply them.
Missing keys are filled from `leff-default-settings'.  Returns the active
settings plist."
  (let* ((raw (leff--read-settings-raw file))
         (merged (leff--merge-plists (leff-default-settings) raw)))
    (leff-apply-settings merged)))

(defun leff--collect-live-settings (&optional existing)
  "Collect current live non-sensitive settings into a canonical plist.
Preserves metadata keys from EXISTING if provided."
  (let* ((base (leff--merge-plists (leff-default-settings) existing))
         (live
          (list :version 1
                :wizard-completed-p
                (not (null (or (leff-ui-get-setting :wizard-completed-p nil)
                               (plist-get base :wizard-completed-p))))
                :initialized-on (plist-get base :initialized-on)
                :language (or (leff-ui-get-setting :language leff-language)
                              leff-language)
                :currency (or (leff-ui-get-setting :currency "") "")
                :button-scale (or (leff-ui-get-setting
                                   :button-scale
                                   leff-ui-default-button-scale)
                                  leff-ui-default-button-scale)
                :encrypt-p (not (null leff-vault-encrypt-p))
                :obfuscate-names-p (not (null leff-vault-obfuscate-names-p))
                :hash (or leff-vault-hash leff-crypto-default-hash)
                :ciphers (copy-sequence
                          (or (and (listp leff-vault-ciphers) leff-vault-ciphers)
                              (list leff-crypto-default-cipher)))
                :crypto-ignore-gnutls (not (null leff-crypto-ignore-gnutls))
                :key-cache-policy (or leff-sec-key-cache-policy 'timeout)
                :key-timeout-minutes (or leff-sec-key-timeout-minutes 15)
                :keyfile-path (and (stringp leff-vault-keyfile-path)
                                   (not (string-empty-p leff-vault-keyfile-path))
                                   leff-vault-keyfile-path)
                :warehouse-link-balance-p
                (not (null leff-warehouse-link-balance-p))
                :weekend-days (copy-sequence (or leff-time-weekend-days '(6 0)))
                :week-start-day (or leff-time-week-start-day 1)
                :use-emacs-holidays (not (null leff-time-use-emacs-holidays))
                :accounts-preset (or (leff-ui-get-setting :accounts-preset nil)
                                     (plist-get base :accounts-preset)
                                     'minimal)
                :vault-directory (expand-file-name leff-vault-directory)
                :dashboard-period (or (leff-ui-get-setting
                                       :dashboard-period
                                       leff-dashboard-period)
                                      leff-dashboard-period)
                :dashboard-show-feed-widget
                (not (null (leff-ui-get-setting
                            :dashboard-show-feed-widget
                            leff-dashboard-show-feed-widget)))
                :dashboard-feed-provider-id
                (leff-ui-get-setting :dashboard-feed-provider-id
                                     leff-dashboard-feed-provider-id))))
    (leff--sanitize-settings (leff--merge-plists base live))))

(defun leff-save-settings (&optional plist file)
  "Atomically save non-sensitive LEFF settings PLIST to FILE.
When PLIST is nil, collects current live settings.  Strips any password
or secret keys before writing.  Returns the written file path."
  (let* ((path (leff--settings-path file))
         (dir (file-name-directory path))
         (existing (leff--read-settings-raw path))
         (payload (if plist
                      (leff--sanitize-settings
                       (leff--merge-plists
                        (leff--collect-live-settings existing)
                        plist))
                    (leff--collect-live-settings existing)))
         (serialized (let ((print-length nil)
                           (print-level nil)
                           (print-circle nil))
                       (concat ";; LEFF bootstrap configuration (non-sensitive)\n"
                               (prin1-to-string payload)
                               "\n")))
         (tmp (make-temp-name (expand-file-name ".settings.tmp-" dir))))
    (unless (file-directory-p dir)
      (make-directory dir t)
      (ignore-errors (set-file-modes dir leff-vault-dir-modes)))
    (let ((leff--saving-settings-p t))
      (unwind-protect
          (progn
            (let ((coding-system-for-write 'utf-8-unix))
              (with-temp-file tmp
                (insert serialized)))
            (ignore-errors (set-file-modes tmp leff-vault-file-modes))
            (rename-file tmp path t))
        (when (file-exists-p tmp)
          (ignore-errors (delete-file tmp)))))
    path))

(defun leff--on-settings-event (&rest _payload)
  "Persist updated settings to `leff-settings-file' on settings bus events."
  (when (and (not leff--saving-settings-p)
             (file-exists-p (leff--settings-path)))
    (ignore-errors (leff-save-settings))))

(defun leff--on-wizard-completed (&rest payload)
  "Synchronize bootstrap settings after wizard completion."
  (unless leff--saving-settings-p
    (let ((wiz-settings (plist-get payload :settings)))
      (when (listp wiz-settings)
        (leff-apply-settings wiz-settings))
      (ignore-errors
        (leff-save-settings
         (leff--merge-plists
          (leff--collect-live-settings wiz-settings)
          (list :wizard-completed-p t)))))))

;; ============================================================================
;; 5. Dashboard KPI Calculation (Strictly via `leff-math')
;; ============================================================================

(defun leff--vault-locked-p ()
  "Return non-nil if vault encryption is active and the vault is locked."
  (and leff-vault-encrypt-p
       (not (leff-vault-unlocked-p))))

(defun leff--base-currency ()
  "Return the configured base currency string, or empty string if unset."
  (let ((c (leff-ui-get-setting :currency "")))
    (if (stringp c) (string-trim c) "")))

(defun leff--to-math (val)
  "Convert VAL to a `leff-math' number if possible, or return nil."
  (cond
   ((null val) nil)
   ((leff-math-number-p val) val)
   ((integerp val) (leff-math-parse (number-to-string val) t))
   ((numberp val) (leff-math-parse (format "%s" val) t))
   ((stringp val) (leff-math-parse (string-trim val) t))
   (t nil)))

(defun leff--math-to-percent-int (val)
  "Convert `leff-math' percentage VAL to an integer clamped to 0..100."
  (let ((m (leff--to-math val)))
    (if (null m)
        0
      (let* ((rounded (leff-math-round m 0))
             (str (leff-math-format rounded 0 "" "."))
             (num (truncate (string-to-number str))))
        (max 0 (min 100 num))))))

(defun leff--format-money (val currency &optional signed-p)
  "Format `leff-math' amount VAL with CURRENCY.
When SIGNED-P is non-nil, prepend `+' to strictly positive values."
  (let* ((m (or (leff--to-math val) (leff-math-parse "0")))
         (decimals (if (and (integerp leff-hledger-default-decimals)
                            (>= leff-hledger-default-decimals 0))
                       leff-hledger-default-decimals
                     2))
         (formatted (leff-math-format m decimals " " "."))
         (with-sign (if (and signed-p (leff-math-pos-p m))
                        (concat "+" formatted)
                      formatted))
         (curr (if (stringp currency) (string-trim currency) "")))
    (if (string-empty-p curr)
        with-sign
      (format "%s %s" with-sign curr))))

(defun leff--extract-commodity-map-amount (obj currency)
  "Extract a `(MATH-VAL . CURRENCY)' cons from scalar, alist, or hash-table OBJ."
  (cond
   ((null obj) nil)
   ((leff--to-math obj)
    (cons (leff--to-math obj) currency))
   ((hash-table-p obj)
    (let ((direct (and (not (string-empty-p currency))
                       (gethash currency obj)))
          (chosen nil))
      (if (leff--to-math direct)
          (cons (leff--to-math direct) currency)
        (maphash (lambda (k v)
                   (when (and (null chosen) (leff--to-math v))
                     (setq chosen (cons (leff--to-math v)
                                        (if (stringp k) k (format "%s" k))))))
                 obj)
        chosen)))
   ((and (listp obj) (consp (car obj)))
    (let ((hit (and (not (string-empty-p currency))
                    (assoc currency obj))))
      (if (and hit (leff--to-math (cdr hit)))
          (cons (leff--to-math (cdr hit)) currency)
        (let ((first-valid nil))
          (dolist (pair obj)
            (when (and (null first-valid) (consp pair) (leff--to-math (cdr pair)))
              (setq first-valid
                    (cons (leff--to-math (cdr pair))
                          (if (stringp (car pair))
                              (car pair)
                            (format "%s" (car pair)))))))
          first-valid))))
   (t nil)))

(defun leff--plist-pick-math (plist keys currency)
  "Return `(MATH-VAL . CURRENCY)' for the first matching key in KEYS from PLIST."
  (let ((found nil))
    (when (and (listp plist) (keywordp (car plist)))
      (dolist (k keys)
        (when (and (null found) (plist-member plist k))
          (let ((res (leff--extract-commodity-map-amount
                      (plist-get plist k) currency)))
            (when res
              (setq found res))))))
    found))

(defun leff--account-matches-prefixes-p (account prefixes)
  "Return non-nil if ACCOUNT string matches any prefix in PREFIXES."
  (and (stringp account)
       (cl-some (lambda (pfx)
                  (and (stringp pfx)
                       (or (string= account pfx)
                           (string-prefix-p (concat pfx ":") account))))
                prefixes)))

(defun leff--convert-to-currency (amount from-comm to-comm)
  "Convert `leff-math' AMOUNT from FROM-COMM to TO-COMM using price history.
Returns converted `leff-math' value, or nil if no conversion rate exists."
  (cond
   ((or (string-empty-p to-comm) (string= from-comm to-comm))
    amount)
   (t
    (let ((price (ignore-errors (leff-hledger-latest-price from-comm to-comm))))
      (let ((rate (cond
                   ((leff--to-math price) (leff--to-math price))
                   ((and (listp price) (keywordp (car price)))
                    (or (leff--to-math (plist-get price :amount))
                        (leff--to-math (plist-get price :rate))
                        (leff--to-math (plist-get price :price))))
                   ((and (consp price) (leff--to-math (car price)))
                    (leff--to-math (car price)))
                   (t nil))))
        (when rate
          (leff-math-mul amount rate)))))))

(defun leff--sum-account-balances-by-prefix (raw-balances prefixes currency)
  "Sum balances from RAW-BALANCES for accounts matching PREFIXES into CURRENCY.
Returns `(MATH-TOTAL . RESOLVED-CURRENCY)' or nil if no matching entries."
  (let ((pairs nil)
        (zero (leff-math-parse "0"))
        (total nil)
        (resolved-curr currency))
    ;; Normalize hash-table or alist of account -> commodity balances
    (cond
     ((hash-table-p raw-balances)
      (maphash (lambda (acct val) (push (cons acct val) pairs)) raw-balances))
     ((listp raw-balances)
      (setq pairs raw-balances)))
    (dolist (entry pairs)
      (when (consp entry)
        (let ((acct (car entry))
              (val (cdr entry)))
          (when (leff--account-matches-prefixes-p acct prefixes)
            (cond
             ((leff--to-math val)
              (setq total (leff-math-add (or total zero) (leff--to-math val))))
             ((hash-table-p val)
              (maphash
               (lambda (comm amt)
                 (let ((m (leff--to-math amt))
                       (c (if (stringp comm) comm (format "%s" comm))))
                   (when m
                     (when (string-empty-p resolved-curr)
                       (setq resolved-curr c))
                     (let ((conv (leff--convert-to-currency m c resolved-curr)))
                       (when conv
                         (setq total (leff-math-add (or total zero) conv)))))))
               val))
             ((and (listp val) (consp (car val)))
              (dolist (cpair val)
                (when (consp cpair)
                  (let ((m (leff--to-math (cdr cpair)))
                        (c (if (stringp (car cpair))
                               (car cpair)
                             (format "%s" (car cpair)))))
                    (when m
                      (when (string-empty-p resolved-curr)
                        (setq resolved-curr c))
                      (let ((conv (leff--convert-to-currency m c resolved-curr)))
                        (when conv
                          (setq total (leff-math-add (or total zero) conv))))))))))))))
    (when total
      (cons total resolved-curr))))

(defun leff--build-finance-kpis (period today)
  "Compute Balance and Net Flow KPI card plists for PERIOD as of TODAY.
Returns a list of two card plists: `(BALANCE-CARD NET-FLOW-CARD)'."
  (let* ((base-curr (leff--base-currency))
         (period-lbl (leff-time-period-label period))
         (summary (condition-case nil
                      (leff-mod-finance-period-summary period today)
                    (error nil)))
         (summary-curr (or (and (listp summary)
                                (keywordp (car summary))
                                (or (plist-get summary :currency)
                                    (plist-get summary :base-currency)))
                           base-curr))
         (curr (if (and (stringp summary-curr) (not (string-empty-p summary-curr)))
                   summary-curr
                 base-curr))
         ;; Balance / Assets / Liabilities
         (bal-pair (leff--plist-pick-math
                    summary '(:net-worth :balance :total-balance) curr))
         (assets-pair (leff--plist-pick-math
                       summary '(:assets :total-assets :assets-total) curr))
         (liab-pair (leff--plist-pick-math
                     summary '(:liabilities :total-liabilities :liabilities-total)
                     curr))
         ;; Income / Expenses / Net Flow
         (inc-pair (leff--plist-pick-math
                    summary '(:income :total-income :inflow :income-total) curr))
         (exp-pair (leff--plist-pick-math
                    summary '(:expenses :expense :total-expenses :outflow
                                        :expenses-total)
                    curr))
         (net-pair (leff--plist-pick-math
                    summary '(:net-flow :net :cash-flow :cashflow :surplus
                                        :period-net)
                    curr)))
    ;; Fallback to hledger balances-as-of when summary lacks net worth
    (when (null bal-pair)
      (let ((raw-bal (condition-case nil
                         (leff-hledger-balances-as-of today t)
                       (error nil))))
        (when raw-bal
          (let ((a (or assets-pair
                       (leff--sum-account-balances-by-prefix
                        raw-bal leff-mod-finance-asset-prefixes curr)))
                (l (or liab-pair
                       (leff--sum-account-balances-by-prefix
                        raw-bal leff-mod-finance-liability-prefixes curr))))
            (setq assets-pair a
                  liab-pair l)
            (when (or a l)
              (let* ((zero (leff-math-parse "0"))
                     (a-val (if a (car a) zero))
                     (l-val (if l (car l) zero))
                     (c (or (and a (cdr a)) (and l (cdr l)) curr)))
                (setq bal-pair (cons (leff-math-add a-val l-val) c))))))))
    ;; Derive net flow from income - expenses if not directly provided
    (when (and (null net-pair) (or inc-pair exp-pair))
      (let* ((zero (leff-math-parse "0"))
             (i-val (if inc-pair (car inc-pair) zero))
             (e-val (if exp-pair (car exp-pair) zero))
             (e-abs (leff-math-abs e-val))
             (c (or (and inc-pair (cdr inc-pair))
                    (and exp-pair (cdr exp-pair))
                    curr)))
        (setq net-pair (cons (leff-math-sub i-val e-abs) c))))
    ;; Build Balance KPI card
    (let* ((bal-card
            (if (null bal-pair)
                (list :title (leff-t 'leff-kpi-balance)
                      :value (leff-t 'leff-kpi-no-data)
                      :percent 0
                      :face 'shadow
                      :subtitle (leff-t 'leff-kpi-as-of
                                        (leff-time-format-date today)))
              (let* ((bal-val (car bal-pair))
                     (bal-curr (or (cdr bal-pair) curr))
                     (zero (leff-math-parse "0"))
                     (a-val (if assets-pair (leff-math-abs (car assets-pair)) nil))
                     (l-val (if liab-pair (leff-math-abs (car liab-pair)) nil))
                     (pct (cond
                           ((and a-val l-val)
                            (let ((denom (leff-math-add a-val l-val)))
                              (if (leff-math-zero-p denom)
                                  (if (leff-math-neg-p bal-val) 0 100)
                                (leff--math-to-percent-int
                                 (leff-math-percent a-val denom zero)))))
                           ((leff-math-pos-p bal-val) 100)
                           ((leff-math-zero-p bal-val) 50)
                           (t 0)))
                     (face (cond
                            ((leff-math-pos-p bal-val) 'success)
                            ((leff-math-neg-p bal-val) 'error)
                            (t 'warning)))
                     (sub (if (and a-val l-val)
                              (leff-t 'leff-kpi-assets-debt
                                      (leff--format-money a-val "")
                                      (leff--format-money l-val ""))
                            (leff-t 'leff-kpi-as-of
                                    (leff-time-format-date today)))))
                (list :title (leff-t 'leff-kpi-balance)
                      :value (leff--format-money bal-val bal-curr)
                      :percent pct
                      :face face
                      :subtitle sub))))
           ;; Build Net Flow KPI card
           (flow-card
            (if (null net-pair)
                (list :title (leff-t 'leff-kpi-net-flow)
                      :value (leff-t 'leff-kpi-no-data)
                      :percent 0
                      :face 'shadow
                      :subtitle (leff-t 'leff-kpi-period-sub period-lbl))
              (let* ((net-val (car net-pair))
                     (net-curr (or (cdr net-pair) curr))
                     (zero (leff-math-parse "0"))
                     (i-val (if inc-pair (leff-math-abs (car inc-pair)) zero))
                     (e-val (if exp-pair (leff-math-abs (car exp-pair)) zero))
                     (pct (cond
                           ((and (leff-math-pos-p net-val)
                                 (leff-math-pos-p i-val))
                            (leff--math-to-percent-int
                             (leff-math-percent net-val i-val zero)))
                           ((leff-math-pos-p net-val) 100)
                           ((leff-math-zero-p net-val) 50)
                           (t 0)))
                     (face (cond
                            ((leff-math-pos-p net-val) 'success)
                            ((leff-math-neg-p net-val) 'error)
                            (t 'warning)))
                     (sub (if (or inc-pair exp-pair)
                              (leff-t 'leff-kpi-in-out
                                      (leff--format-money i-val "")
                                      (leff--format-money e-val ""))
                            (leff-t 'leff-kpi-period-sub period-lbl))))
                (list :title (leff-t 'leff-kpi-net-flow)
                      :value (leff--format-money net-val net-curr t)
                      :percent pct
                      :face face
                      :subtitle sub)))))
      (list bal-card flow-card))))

(defun leff--risk-level-face-and-label (level score-int)
  "Return `(FACE . LABEL)' for risk LEVEL symbol and SCORE-INT."
  (let ((eff (or level
                 (cond
                  ((<= score-int leff-charts-risk-low-threshold) 'low)
                  ((<= score-int leff-charts-risk-medium-threshold) 'medium)
                  (t 'high)))))
    (cond
     ((memq eff '(low ok green minimal safe))
      (cons 'success (leff-t 'leff-risk-low)))
     ((memq eff '(medium moderate warn warning yellow elevated))
      (cons 'warning (leff-t 'leff-risk-medium)))
     ((memq eff '(high critical danger red severe))
      (cons 'error (leff-t 'leff-risk-high)))
     (t
      (cons 'shadow (leff-t 'leff-risk-unknown))))))

(defun leff--count-active-risk-findings (report)
  "Count active risk findings in REPORT plist."
  (let ((items (and (listp report)
                    (keywordp (car report))
                    (or (plist-get report :findings)
                        (plist-get report :alerts)
                        (plist-get report :triggered)
                        (plist-get report :results))))
        (count 0))
    (when (listp items)
      (dolist (item items)
        (cond
         ((and (listp item) (keywordp (car item)))
          (let ((sc (or (leff--to-math (plist-get item :score))
                        (leff--to-math (plist-get item :risk))))
                (triggered (plist-get item :triggered)))
            (when (or triggered (and sc (leff-math-pos-p sc)))
              (setq count (1+ count)))))
         (item
          (setq count (1+ count))))))
    count))

(defun leff--build-risk-kpi (period today)
  "Compute Overall Risk KPI card plist via `leff-risk-evaluate'."
  (let* ((period-lbl (leff-time-period-label period))
         (report (condition-case nil
                     (leff-risk-evaluate period today)
                   (error nil)))
         (raw-score
          (cond
           ((null report) nil)
           ((leff--to-math report) (leff--to-math report))
           ((and (listp report) (keywordp (car report)))
            (or (leff--to-math (plist-get report :overall-score))
                (leff--to-math (plist-get report :score))
                (leff--to-math (plist-get report :total-score))
                (leff--to-math (plist-get report :risk-score))
                (leff--to-math (plist-get report :aggregate-score))))
           (t nil))))
    (if (null raw-score)
        (list :title (leff-t 'leff-kpi-risk)
              :value (leff-t 'leff-kpi-no-data)
              :percent 0
              :face 'shadow
              :subtitle (leff-t 'leff-kpi-period-sub period-lbl))
      (let* ((score-int (leff--math-to-percent-int raw-score))
             (level (or (and (listp report)
                             (keywordp (car report))
                             (or (plist-get report :overall-level)
                                 (plist-get report :level)))
                        (ignore-errors (leff-risk-score-level score-int))))
             (fl (leff--risk-level-face-and-label level score-int))
             (alerts (leff--count-active-risk-findings report))
             (sub (if (> alerts 0)
                      (leff-t 'leff-kpi-risk-alerts alerts period-lbl)
                    (leff-t 'leff-kpi-risk-clean period-lbl))))
        (list :title (leff-t 'leff-kpi-risk)
              :value (format "%s (%d%%)" (cdr fl) score-int)
              :percent score-int
              :face (car fl)
              :subtitle sub)))))

(defun leff--build-dashboard-kpis ()
  "Build the list of 3 KPI cards for `leff-main-menu'."
  (if (leff--vault-locked-p)
      (list
       (list :title (leff-t 'leff-kpi-balance)
             :value (leff-t 'leff-kpi-locked)
             :percent 0
             :face 'shadow
             :subtitle (leff-t 'leff-kpi-locked-sub))
       (list :title (leff-t 'leff-kpi-net-flow)
             :value (leff-t 'leff-kpi-locked)
             :percent 0
             :face 'shadow
             :subtitle (leff-t 'leff-kpi-locked-sub))
       (list :title (leff-t 'leff-kpi-risk)
             :value (leff-t 'leff-kpi-locked)
             :percent 0
             :face 'shadow
             :subtitle (leff-t 'leff-kpi-locked-sub)))
    (ignore-errors (leff-mod-calendar-load-state))
    (let* ((period (or (leff-ui-get-setting :dashboard-period leff-dashboard-period)
                       'month))
           (today (leff-time-today))
           (fin-cards (leff--build-finance-kpis period today))
           (risk-card (leff--build-risk-kpi period today)))
      (append fin-cards (list risk-card)))))

;; ============================================================================
;; 6. Optional Compact Dashboard Feed / Chart Widget
;; ============================================================================

(defun leff--feed-provider-attr (provider key fn-sym &optional default)
  "Safely read attribute KEY or struct slot FN-SYM from feed PROVIDER."
  (cond
   ((null provider) default)
   ((and (fboundp fn-sym)
         (not (and (listp provider) (keywordp (car provider)))))
    (condition-case nil
        (let ((val (funcall fn-sym provider)))
          (if (null val) default val))
      (error default)))
   ((and (listp provider) (keywordp (car provider)))
    (if (plist-member provider key)
        (plist-get provider key)
      default))
   (t default)))

(defun leff--feed-provider-id (provider)
  "Return identifier of feed PROVIDER."
  (leff--feed-provider-attr provider :id 'leff-feed-provider-id))

(defun leff--feed-provider-name (provider)
  "Return human-readable name of feed PROVIDER."
  (let ((name (leff--feed-provider-attr provider :name 'leff-feed-provider-name))
        (id (leff--feed-provider-id provider)))
    (cond
     ((and (stringp name) (not (string-empty-p name))) name)
     ((symbolp id) (symbol-name id))
     ((stringp id) id)
     (t (leff-t 'leff-widget-untitled)))))

(defun leff--feed-provider-unit (provider)
  "Return display unit string for feed PROVIDER, or empty string."
  (let ((u (leff--feed-provider-attr provider :unit 'leff-feed-provider-unit "")))
    (if (stringp u) u "")))

(defun leff--resolve-widget-provider ()
  "Resolve the feed provider to display in the optional dashboard widget.
Returns a provider object, or nil if none are available."
  (let* ((wanted (leff-ui-get-setting :dashboard-feed-provider-id
                                      leff-dashboard-feed-provider-id))
         (direct (when wanted
                   (ignore-errors (leff-mod-feeds-get-provider wanted)))))
    (or direct
        (let ((enabled (ignore-errors (leff-mod-feeds-list-providers nil t)))
              (cached-first nil))
          (dolist (p enabled)
            (when (and (null cached-first)
                       (leff--feed-provider-id p)
                       (ignore-errors
                         (leff-mod-feeds-read-cache (leff--feed-provider-id p))))
              (setq cached-first p)))
          (or cached-first (car enabled))))))

(defun leff--extract-series-from-cache (cache)
  "Extract `(LABELS VALUES UNIT)' from feed CACHE history/points if available."
  (let ((pts (and (listp cache)
                  (keywordp (car cache))
                  (or (plist-get cache :history)
                      (plist-get cache :points)
                      (plist-get cache :series))))
        (unit (and (listp cache)
                   (keywordp (car cache))
                   (or (plist-get cache :unit) "")))
        (labels nil)
        (values nil))
    (when (and (listp pts) (>= (length pts) 2))
      (let ((tail (if (> (length pts) 14)
                      (last pts 14)
                    pts)))
        (dolist (pt tail)
          (cond
           ((and (listp pt) (keywordp (car pt)))
            (let ((lbl (or (plist-get pt :label)
                           (plist-get pt :date)
                           (plist-get pt :time)
                           (plist-get pt :x)
                           ""))
                  (val (or (leff--to-math (plist-get pt :value))
                           (leff--to-math (plist-get pt :rate))
                           (leff--to-math (plist-get pt :y))
                           (leff--to-math (plist-get pt :temp)))))
              (when val
                (push (format "%s" lbl) labels)
                (push val values))))
           ((and (consp pt) (leff--to-math (cdr pt)))
            (push (format "%s" (car pt)) labels)
            (push (leff--to-math (cdr pt)) values))))))
    (when (>= (length values) 2)
      (list (nreverse labels) (nreverse values) (if (stringp unit) unit "")))))

(defun leff--extract-bar-pairs-from-cache (cache)
  "Extract up to `leff-dashboard-feed-max-items' `(LABEL . VALUE)' pairs from CACHE."
  (let ((src (and (listp cache)
                  (keywordp (car cache))
                  (or (plist-get cache :rates)
                      (plist-get cache :quotes)
                      (plist-get cache :values))))
        (pairs nil)
        (limit (max 1 leff-dashboard-feed-max-items)))
    (cond
     ((hash-table-p src)
      (maphash (lambda (k v)
                 (when (and (< (length pairs) limit) (leff--to-math v))
                   (push (cons (format "%s" k) (leff--to-math v)) pairs)))
               src))
     ((listp src)
      (dolist (el src)
        (when (< (length pairs) limit)
          (cond
           ((and (listp el) (keywordp (car el)))
            (let ((lbl (or (plist-get el :label)
                           (plist-get el :code)
                           (plist-get el :name)
                           (plist-get el :symbol)))
                  (val (or (leff--to-math (plist-get el :value))
                           (leff--to-math (plist-get el :rate))
                           (leff--to-math (plist-get el :price)))))
              (when (and lbl val)
                (push (cons (format "%s" lbl) val) pairs))))
           ((and (consp el) (leff--to-math (cdr el)))
            (push (cons (format "%s" (car el)) (leff--to-math (cdr el)))
                  pairs)))))))
    (nreverse pairs)))

(defun leff--extract-feed-items-from-cache (cache)
  "Extract list of RSS/Atom item plists from CACHE."
  (let ((items (and (listp cache)
                    (keywordp (car cache))
                    (or (plist-get cache :items)
                        (plist-get cache :entries)
                        (plist-get cache :articles))))
        (out nil)
        (limit (max 1 leff-dashboard-feed-max-items)))
    (when (listp items)
      (dolist (it items)
        (when (and (< (length out) limit) (listp it) (keywordp (car it)))
          (let ((title (or (plist-get it :title) (plist-get it :name)))
                (url (or (plist-get it :link) (plist-get it :url)))
                (date (or (plist-get it :date) (plist-get it :published))))
            (when (and (stringp title) (not (string-empty-p title)))
              (push (list :title title :url url :date date) out))))))
    (nreverse out)))

(defun leff--cache-timestamp-label (cache)
  "Extract a human-readable update timestamp string from feed CACHE, or nil."
  (let ((ts (and (listp cache)
                 (keywordp (car cache))
                 (or (plist-get cache :updated-at)
                     (plist-get cache :fetched-at)
                     (plist-get cache :date)
                     (plist-get cache :timestamp)))))
    (cond
     ((and (stringp ts) (not (string-empty-p ts))) ts)
     ((numberp ts) (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time ts)))
     (t nil))))

(defun leff--render-feed-widget ()
  "Render the optional compact feed/chart widget at the bottom of the dashboard."
  (let* ((provider (leff--resolve-widget-provider))
         (pid (and provider (leff--feed-provider-id provider)))
         (pname (and provider (leff--feed-provider-name provider)))
         (cache (and pid (ignore-errors (leff-mod-feeds-read-cache pid)))))
    (insert "\n")
    (leff-ui-separator)
    (leff-ui-section-header
     (if pname
         (leff-t 'leff-widget-header pname)
       (leff-t 'leff-widget-header-empty)))
    (cond
     ((null provider)
      (insert leff-ui-indent
              (propertize (leff-t 'leff-widget-no-providers) 'face 'shadow)
              "\n\n" leff-ui-indent)
      (leff-ui-action-button nil (leff-t 'leff-btn-open-feeds)
                             #'leff-mod-feeds-open)
      (insert "\n"))
     ((null cache)
      (insert leff-ui-indent
              (propertize (leff-t 'leff-widget-no-cache) 'face 'shadow)
              "\n\n" leff-ui-indent)
      (leff-ui-action-button "r" (leff-t 'leff-btn-widget-refresh)
                             #'leff-refresh-dashboard-feed)
      (insert "  ")
      (leff-ui-action-button "f" (leff-t 'leff-btn-widget-pick)
                             #'leff-select-dashboard-feed)
      (insert "\n"))
     (t
      (let* ((updated (leff--cache-timestamp-label cache))
             (series (leff--extract-series-from-cache cache))
             (bars (unless series (leff--extract-bar-pairs-from-cache cache)))
             (articles (unless (or series bars)
                         (leff--extract-feed-items-from-cache cache)))
             (unit (or (and series (nth 2 series))
                       (leff--feed-provider-unit provider)
                       ""))
             (chart-title (if updated
                              (format "%s (%s)" pname updated)
                            pname)))
        (cond
         (series
          (leff-charts-line-chart
           (list (list :name pname
                       :values (nth 1 series)
                       :face 'font-lock-keyword-face
                       :unit unit))
           (nth 0 series)
           chart-title
           leff-dashboard-chart-width
           leff-dashboard-chart-height))
         (bars
          (leff-charts-bar-chart
           bars
           chart-title
           leff-dashboard-chart-width
           leff-dashboard-chart-height
           'horizontal))
         (articles
          (when updated
            (insert leff-ui-indent
                    (propertize (leff-t 'leff-widget-updated updated) 'face 'shadow)
                    "\n"))
          (dolist (art articles)
            (let ((title (plist-get art :title))
                  (url (plist-get art :url))
                  (date (plist-get art :date)))
              (insert leff-ui-indent "* ")
              (if (and (stringp url) (not (string-empty-p url)))
                  (leff-ui-action-button
                   nil title
                   (lambda () (leff-mod-feeds-open-article url title)))
                (insert title))
              (when (and (stringp date) (not (string-empty-p date)))
                (insert " " (propertize (format "(%s)" date) 'face 'shadow)))
              (insert "\n")))
          (insert "\n"))
         (t
          (let ((summary (or (and (listp cache) (keywordp (car cache))
                                  (or (plist-get cache :summary)
                                      (plist-get cache :value)
                                      (plist-get cache :text)))
                             (ignore-errors (leff-mod-feeds-latest-summary)))))
            (insert leff-ui-indent
                    (if (stringp summary)
                        summary
                      (format "%s" (or summary (leff-t 'leff-kpi-no-data))))
                    "\n")
            (when updated
              (insert leff-ui-indent
                      (propertize (leff-t 'leff-widget-updated updated)
                                  'face 'shadow)
                      "\n"))
            (insert "\n"))))
        (insert leff-ui-indent)
        (leff-ui-action-button "r" (leff-t 'leff-btn-widget-refresh)
                               #'leff-refresh-dashboard-feed)
        (insert "  ")
        (leff-ui-action-button "f" (leff-t 'leff-btn-widget-pick)
                               #'leff-select-dashboard-feed)
        (insert "\n"))))))

;; ============================================================================
;; 7. Interactive Dashboard Actions
;; ============================================================================

(defun leff-cycle-dashboard-period ()
  "Cycle the dashboard KPI reporting period and refresh `*LEFF*'."
  (interactive)
  (let* ((cur (or (leff-ui-get-setting :dashboard-period leff-dashboard-period)
                  'month))
         (tail (memq cur leff--dashboard-periods))
         (next (or (cadr tail) (car leff--dashboard-periods))))
    (setq leff-dashboard-period next)
    (leff-ui-set-setting :dashboard-period next t)
    (ignore-errors (leff-save-settings))
    (leff-main-menu)))

(defun leff-toggle-dashboard-widget ()
  "Toggle visibility of the optional bottom feed widget and save settings."
  (interactive)
  (let ((new-val (not (leff-ui-get-setting :dashboard-show-feed-widget
                                           leff-dashboard-show-feed-widget))))
    (setq leff-dashboard-show-feed-widget new-val)
    (leff-ui-set-setting :dashboard-show-feed-widget new-val t)
    (ignore-errors (leff-save-settings))
    (leff-main-menu)))

(defun leff-select-dashboard-feed ()
  "Interactively choose which feed provider to display in the dashboard widget."
  (interactive)
  (let* ((providers (ignore-errors (leff-mod-feeds-list-providers nil nil)))
         (auto-label (leff-t 'leff-widget-pick-auto))
         (choices (cons (cons auto-label nil)
                        (mapcar (lambda (p)
                                  (cons (leff--feed-provider-name p)
                                        (leff--feed-provider-id p)))
                                providers)))
         (picked (completing-read (leff-t 'leff-widget-pick-prompt)
                                  (mapcar #'car choices) nil t))
         (pid (cdr (assoc picked choices))))
    (setq leff-dashboard-feed-provider-id pid
          leff-dashboard-show-feed-widget t)
    (leff-ui-set-setting :dashboard-feed-provider-id pid t)
    (leff-ui-set-setting :dashboard-show-feed-widget t t)
    (ignore-errors (leff-save-settings))
    (leff-main-menu)))

(defun leff-refresh-dashboard-feed ()
  "Asynchronously refresh the feed selected for the dashboard widget."
  (interactive)
  (let* ((provider (leff--resolve-widget-provider))
         (pid (and provider (leff--feed-provider-id provider)))
         (pname (and provider (leff--feed-provider-name provider))))
    (if (null pid)
        (leff-mod-feeds-open)
      (message "%s" (leff-t 'leff-widget-fetching pname))
      (leff-mod-feeds-fetch
       pid t
       (lambda (&rest _res)
         (message "%s" (leff-t 'leff-widget-refreshed pname))
         (when (eq (leff-ui-current-view) 'dashboard)
           (leff-main-menu)))))))

(defun leff-dashboard-unlock-vault ()
  "Unlock the encrypted LEFF vault and refresh the main dashboard."
  (interactive)
  (condition-case err
      (progn
        (leff-vault-unlock)
        (message "%s" (leff-t 'leff-msg-vault-unlocked))
        (leff-main-menu))
    (error
     (message "%s" (leff-t 'leff-msg-unlock-failed (error-message-string err))))))

;; ============================================================================
;; 8. Main Dashboard (`leff-main-menu')
;; ============================================================================

(defun leff--render-status-bar ()
  "Insert compact status line and quick controls at the top of the dashboard."
  (let* ((curr (leff--base-currency))
         (period (or (leff-ui-get-setting :dashboard-period leff-dashboard-period)
                     'month))
         (period-lbl (leff-time-period-label period))
         (locked-p (leff--vault-locked-p))
         (widget-on (not (null (leff-ui-get-setting
                                :dashboard-show-feed-widget
                                leff-dashboard-show-feed-widget))))
         (vault-str (cond
                     ((not leff-vault-encrypt-p)
                      (propertize (leff-t 'leff-status-vault-plain)
                                  'face 'warning))
                     (locked-p
                      (propertize (leff-t 'leff-status-vault-locked)
                                  'face 'error))
                     (t
                      (propertize (leff-t 'leff-status-vault-unlocked)
                                  'face 'success)))))
    (insert leff-ui-indent
            (propertize
             (leff-t 'leff-status-currency
                     (if (string-empty-p curr)
                         (leff-t 'leff-status-currency-unset)
                       curr))
             'face 'bold)
            "  |  "
            (propertize (leff-t 'leff-status-period period-lbl) 'face 'shadow)
            "  |  "
            vault-str
            "\n\n"
            leff-ui-indent)
    (leff-ui-action-button "p" (leff-t 'leff-btn-period period-lbl)
                           #'leff-cycle-dashboard-period)
    (insert "  ")
    (leff-ui-action-button "+" (leff-t 'leff-btn-new-tx)
                           #'leff-mod-finance-new-tx)
    (insert "  ")
    (leff-ui-action-button "w"
                           (if widget-on
                               (leff-t 'leff-btn-widget-on)
                             (leff-t 'leff-btn-widget-off))
                           #'leff-toggle-dashboard-widget
                           widget-on)
    (when locked-p
      (insert "  ")
      (leff-ui-action-button "u" (leff-t 'leff-btn-unlock)
                             #'leff-dashboard-unlock-vault t))
    (insert "\n\n")))

(defun leff--render-sections ()
  "Insert large section buttons 1..7 with `[?]' spoilers."
  (leff-ui-section-header (leff-t 'leff-sections-header))
  (leff-ui-section-button "1" (leff-t 'leff-sec-finance)
                          #'leff-mod-finance-open 'sp-leff-finance
                          (leff-t 'leff-sec-finance-desc))
  (leff-ui-section-button "2" (leff-t 'leff-sec-warehouse)
                          #'leff-mod-warehouse-open 'sp-leff-warehouse
                          (leff-t 'leff-sec-warehouse-desc))
  (leff-ui-section-button "3" (leff-t 'leff-sec-reports)
                          #'leff-mod-reports-open 'sp-leff-reports
                          (leff-t 'leff-sec-reports-desc))
  (leff-ui-section-button "4" (leff-t 'leff-sec-law)
                          #'leff-mod-law-open 'sp-leff-law
                          (leff-t 'leff-sec-law-desc))
  (leff-ui-section-button "5" (leff-t 'leff-sec-calendar)
                          #'leff-mod-calendar-open 'sp-leff-calendar
                          (leff-t 'leff-sec-calendar-desc))
  (leff-ui-section-button "6" (leff-t 'leff-sec-risk)
                          #'leff-mod-risk-open 'sp-leff-risk
                          (leff-t 'leff-sec-risk-desc))
  (leff-ui-section-button "7" (leff-t 'leff-sec-feeds)
                          #'leff-mod-feeds-open 'sp-leff-feeds
                          (leff-t 'leff-sec-feeds-desc)))

;;;###autoload
(defun leff-main-menu ()
  "Open and render the LEFF main dashboard inside `*LEFF*'."
  (interactive)
  (let* ((widget-on (not (null (leff-ui-get-setting
                                :dashboard-show-feed-widget
                                leff-dashboard-show-feed-widget))))
         (bindings
          (append
           (list (cons "1" #'leff-mod-finance-open)
                 (cons "2" #'leff-mod-warehouse-open)
                 (cons "3" #'leff-mod-reports-open)
                 (cons "4" #'leff-mod-law-open)
                 (cons "5" #'leff-mod-calendar-open)
                 (cons "6" #'leff-mod-risk-open)
                 (cons "7" #'leff-mod-feeds-open)
                 (cons "p" #'leff-cycle-dashboard-period)
                 (cons "+" #'leff-mod-finance-new-tx)
                 (cons "w" #'leff-toggle-dashboard-widget)
                 (cons "f" #'leff-select-dashboard-feed))
           (when (leff--vault-locked-p)
             (list (cons "u" #'leff-dashboard-unlock-vault)))
           (when widget-on
             (list (cons "r" #'leff-refresh-dashboard-feed))))))
    (leff-ui-render
     'dashboard
     (leff-t 'leff-main-title)
     (lambda ()
       (leff--render-status-bar)
       (leff-charts-kpi-cards (leff--build-dashboard-kpis))
       (leff--render-sections)
       (when widget-on
         (leff--render-feed-widget)))
     bindings)))

(defun leff--render-dashboard-help ()
  "Return localized contextual help text for the `dashboard' view."
  (leff-t 'leff-help-dashboard))

;; ============================================================================
;; 9. Public Entry Point & Registrations
;; ============================================================================

;;;###autoload
(defun leff ()
  "Start LEFF personal cross-platform ERP system.
Creates base directories `~/leff/{config,vault,calendars,law,cache}',
loads bootstrap settings from `~/leff/config/settings.eld', enforces
network security policy, and launches `leff-wizard-start' on first run
or `leff-main-menu' in `*LEFF*' once initialized."
  (interactive)
  (leff-ensure-directories)
  (leff-sec-ensure-nsm)
  (leff-ui-register-dashboard #'leff-main-menu)
  (let* ((settings-path (leff--settings-path))
         (cfg (leff-load-settings settings-path)))
    (setq leff-wizard-base-directory (expand-file-name leff-directory)
          leff-wizard-settings-file settings-path)
    (if (and (plist-get cfg :wizard-completed-p)
             (leff-wizard-initialized-p settings-path))
        (leff-main-menu)
      (leff-wizard-start t))))

;; Register main dashboard, contextual help, and settings persistence hooks.
(leff-ui-register-dashboard #'leff-main-menu)
(leff-ui-register-help 'dashboard #'leff--render-dashboard-help)
(leff-bus-subscribe :wizard-completed #'leff--on-wizard-completed)
(leff-bus-subscribe :settings-changed #'leff--on-settings-event)
(leff-bus-subscribe :setting-changed #'leff--on-settings-event)

(provide 'leff)

;;; leff.el ends here
