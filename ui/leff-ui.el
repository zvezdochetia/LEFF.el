;;; leff-ui.el --- Single-window UI framework for LEFF -*- lexical-binding: t; -*-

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

;; Single-window interactive UI framework for LEFF (`*LEFF*` buffer).
;;
;; Targets GNU Emacs 27.2+ across desktop GUI, terminal (TTY), and Android
;; with zero external dependencies and zero Unicode pseudographics.
;;
;; Provides:
;; - Theme-adaptive inheritable faces (`leff-header-face',
;;   `leff-big-button-face', `leff-action-button-face',
;;   `leff-tab-active-face', `leff-spoiler-face', `leff-key-face').
;; - Automatic `*LEFF*' redraw when the active Emacs theme changes.
;; - Unified single-window renderer `leff-ui-render' with hardened buffer
;;   hygiene (`leff-sec-harden-buffer'), pinned `header-line-format',
;;   footer navigation bar, and single-key bindings (`m', `s', `h', `L',
;;   `q', `g', `1..9').
;; - Scalable section buttons with inline `[?]' spoilers
;;   (`leff-ui-section-button') and leak-free action/tab/filter buttons
;;   (`leff-ui-action-button').
;; - Contextual help registry (`leff-ui-register-help', `leff-ui-open-help')
;;   with live face and risk-indicator previews.
;; - Interactive settings screen (`leff-ui-open-settings') covering
;;   language, base currency, button scale, key cache policy, cipher/cascade
;;   and hash selection, GnuTLS toggle, vault encryption and UUID filename
;;   migration via `leff-vault-migrate', and warehouse-balance linkage.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'widget)
(require 'wid-edit)
(require 'leff-i18n)
(require 'leff-sec)
(require 'leff-charts)
(require 'leff-bus)

;; Optional subsystem requires (loaded before ui/ in normal startup,
;; guarded here so `ui/leff-ui.el' also byte-compiles cleanly standalone).
(require 'leff-crypto nil t)
(require 'leff-vault nil t)

;; Forward declarations for optional theme hooks and sibling modules.
(defvar enable-theme-functions)
(defvar disable-theme-functions)
(defvar after-load-theme-hook)
(defvar leff-crypto-ignore-gnutls)
(defvar leff-crypto-default-hash)
(defvar leff-crypto-default-cipher)
(defvar leff-vault-encrypt-p)
(defvar leff-vault-obfuscate-names-p)
(defvar leff-vault-hash)
(defvar leff-vault-ciphers)
(defvar leff-vault-directory)

(declare-function leff-main-menu "leff" ())
(declare-function leff-crypto-list-hashes "leff-crypto" ())
(declare-function leff-crypto-hash-spec "leff-crypto" (hash-or-id))
(declare-function leff-crypto-list-ciphers "leff-crypto" ())
(declare-function leff-crypto-cipher-spec "leff-crypto" (cipher-or-id))
(declare-function leff-crypto-gnutls-available-p "leff-crypto" ())
(declare-function leff-crypto-backend-info "leff-crypto" ())
(declare-function leff-vault-unlocked-p "leff-vault" ())
(declare-function leff-vault-lock "leff-vault" (&optional reason))
(declare-function leff-vault-unlock "leff-vault" (&optional passphrase))
(declare-function leff-vault-migrate "leff-vault" (new-config))

;;; Customization & Shared Settings

(defgroup leff-ui nil
  "Single-window user interface settings for LEFF."
  :group 'leff
  :prefix "leff-ui-")

(defcustom leff-ui-buffer-name "*LEFF*"
  "Name of the single interactive buffer used by LEFF."
  :type 'string
  :group 'leff-ui)

(defcustom leff-ui-single-window-p t
  "When non-nil, `leff-ui-render' deletes other windows in the frame."
  :type 'boolean
  :group 'leff-ui)

(defcustom leff-ui-default-button-scale 1.25
  "Default height scale applied to `leff-big-button-face'."
  :type 'number
  :group 'leff-ui)

(defcustom leff-ui-separator-width 64
  "Character width of horizontal ASCII divider lines in `*LEFF*'."
  :type 'integer
  :group 'leff-ui)

(defcustom leff-ui-indent "  "
  "Standard left-margin indentation string used in `*LEFF*'."
  :type 'string
  :group 'leff-ui)

(defcustom leff-warehouse-link-balance-p t
  "When non-nil, link warehouse asset valuation into balance calculations."
  :type 'boolean
  :group 'leff-ui)

(defvar leff-settings
  (list :language leff-language
        :currency ""
        :button-scale leff-ui-default-button-scale
        :warehouse-link-balance-p leff-warehouse-link-balance-p)
  "Runtime plist of user-configurable LEFF settings.
Synchronized with customization variables and persisted by `leff.el'
via `:settings-changed' events on `leff-bus'.")

(defconst leff-ui-button-scale-presets '(1.0 1.1 1.25 1.45 1.65)
  "Ordered list of height scale presets for `leff-big-button-face'.")

(defconst leff-ui-global-keys '("m" "s" "h" "L" "q" "g")
  "Reserved single-key global navigation shortcuts in `*LEFF*'.")

;;; Internationalization

(leff-i18n-register-dict
 'en
 '((ui-app-badge              . "LEFF")
   (ui-nav-dashboard          . "Dashboard")
   (ui-nav-settings           . "Settings")
   (ui-nav-help               . "Help")
   (ui-nav-lock               . "Lock")
   (ui-nav-quit               . "Quit")
   (ui-nav-back               . "Back")
   (ui-nav-refresh            . "Refresh")
   (ui-header-hints           . "[m] Dashboard  [s] Settings  [h] Help  [L] Lock  [q] Quit")
   (ui-status-unlocked        . "[UNLOCKED]")
   (ui-status-locked          . "[LOCKED]")
   (ui-status-plain           . "[PLAIN]")
   (ui-spoiler-open-label     . "[?]")
   (ui-spoiler-close-label    . "[-]")
   (ui-spoiler-tooltip        . "Show or hide section description")
   (ui-button-hotkey-tip      . "Press [%s]")
   (ui-dashboard-unavailable  . "Main dashboard handler is not registered yet.")
   (ui-vault-locked-msg       . "Vault locked.")
   (ui-vault-unlocked-msg     . "Vault unlocked.")
   (ui-vault-unavailable      . "Vault subsystem is not loaded.")
   (ui-help-title             . "Help (%s)")
   (ui-help-section-visuals   . "Visual Elements and Button Faces")
   (ui-help-sample-big-btn    . " [1] Section Button ")
   (ui-help-sample-big-desc   . "leff-big-button-face: primary section button (scalable in Settings).")
   (ui-help-sample-spoiler-desc . "leff-spoiler-face: expands or collapses inline descriptions.")
   (ui-help-sample-action-btn . " Action / Filter ")
   (ui-help-sample-active-tab . " Active Tab ")
   (ui-help-sample-action-desc . "leff-action-button-face and leff-tab-active-face: actions, tabs, and filters.")
   (ui-help-sample-risk-label . "Risk indicators:")
   (ui-help-display-mode      . "Chart renderer: %s")
   (ui-help-display-svg       . "SVG vector graphics (GUI/Android)")
   (ui-help-display-tty       . "Space-bar fallback (TTY)")
   (ui-help-section-keys      . "Navigation Hotkeys")
   (ui-help-key-digits        . "Open numbered section or local action")
   (ui-help-key-tab           . "Move between buttons and controls")
   (ui-help-key-ret           . "Activate focused button")
   (ui-help-key-m             . "Return to main dashboard")
   (ui-help-key-s             . "Open system settings")
   (ui-help-key-h             . "Open contextual help for current view")
   (ui-help-key-L             . "Immediately lock vault and wipe cached key")
   (ui-help-key-g             . "Refresh current screen")
   (ui-help-key-q             . "Close LEFF window")
   (ui-help-section-context   . "Contextual Help: %s")
   (ui-help-context-default   . "Use single-key shortcuts or TAB/RET to navigate. All faces and charts adapt dynamically to your active Emacs theme.")
   (ui-help-context-settings  . "Configure language, base currency, button scale for desktop or Android, key cache policy, cipher cascade and hash, GnuTLS acceleration, vault storage modes, and ERP integrations. Vault storage changes are staged and applied atomically via migration.")
   (ui-help-context-help      . "Help adapts to the section you opened it from and previews active theme faces and risk gauges.")
   (ui-settings-title         . "Settings")
   (ui-settings-sec-interface . "Interface and Localization")
   (ui-settings-language      . "Language:")
   (ui-settings-currency      . "Base currency:")
   (ui-settings-currency-unset . "Not set")
   (ui-settings-currency-change . "Set currency")
   (ui-settings-currency-prompt . "Base currency code (e.g. ISO 4217): ")
   (ui-settings-currency-updated . "Base currency updated to %s.")
   (ui-settings-currency-empty . "Currency code cannot be empty.")
   (ui-settings-button-scale  . "Button scale:")
   (ui-settings-scale-cycle   . "Next scale")
   (ui-settings-scale-compact . "1.0x Compact")
   (ui-settings-scale-normal  . "1.1x Normal")
   (ui-settings-scale-large   . "1.25x Large")
   (ui-settings-scale-touch   . "1.45x Touch")
   (ui-settings-scale-xl      . "1.65x XL")
   (ui-settings-sec-security  . "Security and Key Caching")
   (ui-settings-key-policy    . "Key cache policy:")
   (ui-settings-policy-per-action . "Per action")
   (ui-settings-policy-timeout . "Idle timeout")
   (ui-settings-policy-session . "Session")
   (ui-settings-timeout-label . "Idle lock timeout:")
   (ui-settings-timeout-value . "%d min")
   (ui-settings-timeout-change . "Set timeout")
   (ui-settings-timeout-prompt . "Idle auto-lock timeout in minutes (> 0): ")
   (ui-settings-timeout-invalid . "Timeout must be a positive integer.")
   (ui-settings-vault-session . "Vault state:")
   (ui-settings-vault-lock-btn . "Lock now")
   (ui-settings-vault-unlock-btn . "Unlock")
   (ui-settings-sec-crypto    . "Cryptography and Vault Storage")
   (ui-settings-gnutls-label  . "GnuTLS acceleration:")
   (ui-settings-gnutls-enabled . "Enabled (auto)")
   (ui-settings-gnutls-disabled . "Disabled (Pure ELisp)")
   (ui-settings-gnutls-avail  . "available")
   (ui-settings-gnutls-unavail . "unavailable in this Emacs")
   (ui-settings-backend-label . "Active backend:")
   (ui-settings-encrypt-label . "Vault encryption:")
   (ui-settings-encrypt-on    . "Encrypted")
   (ui-settings-encrypt-off   . "Plaintext")
   (ui-settings-uuid-label    . "Filename mode:")
   (ui-settings-uuid-on       . "UUID names")
   (ui-settings-uuid-off      . "Readable paths")
   (ui-settings-hash-label    . "Hash / KDF / MAC:")
   (ui-settings-ciphers-label . "Cipher / Cascade:")
   (ui-settings-ciphers-order . "Cascade order: %s")
   (ui-settings-ciphers-reset . "Reset to default")
   (ui-settings-ciphers-min-one . "At least one cipher must remain selected.")
   (ui-settings-crypto-unavailable . "Crypto subsystem is not loaded.")
   (ui-settings-migrate-pending . "Pending vault migration: %s")
   (ui-settings-migrate-synced . "Vault storage matches active configuration.")
   (ui-settings-migrate-apply . "Apply & Migrate Vault")
   (ui-settings-migrate-discard . "Discard changes")
   (ui-settings-migrate-confirm . "Migrate vault storage with the new configuration now? ")
   (ui-settings-migrate-done  . "Vault migration completed successfully.")
   (ui-settings-migrate-failed . "Vault migration failed: %s")
   (ui-settings-sec-modules   . "ERP Module Links")
   (ui-settings-warehouse-link . "Link warehouse valuation to balance:")
   (ui-settings-on            . "ON")
   (ui-settings-off           . "OFF")))

(leff-i18n-register-dict
 'ru
 '((ui-app-badge              . "LEFF")
   (ui-nav-dashboard          . "Дашборд")
   (ui-nav-settings           . "Настройки")
   (ui-nav-help               . "Помощь")
   (ui-nav-lock               . "Заблокировать")
   (ui-nav-quit               . "Выход")
   (ui-nav-back               . "Назад")
   (ui-nav-refresh            . "Обновить")
   (ui-header-hints           . "[m] Дашборд  [s] Настройки  [h] Помощь  [L] Сейф  [q] Выход")
   (ui-status-unlocked        . "[ОТКРЫТ]")
   (ui-status-locked          . "[ЗАБЛОКИРОВАН]")
   (ui-status-plain           . "[БЕЗ ШИФР.]")
   (ui-spoiler-open-label     . "[?]")
   (ui-spoiler-close-label    . "[-]")
   (ui-spoiler-tooltip        . "Показать или скрыть описание раздела")
   (ui-button-hotkey-tip      . "Нажмите [%s]")
   (ui-dashboard-unavailable  . "Обработчик главного дашборда ещё не зарегистрирован.")
   (ui-vault-locked-msg       . "Сейф заблокирован.")
   (ui-vault-unlocked-msg     . "Сейф разблокирован.")
   (ui-vault-unavailable      . "Подсистема хранилища не загружена.")
   (ui-help-title             . "Справка (%s)")
   (ui-help-section-visuals   . "Визуальные элементы и фейсы кнопок")
   (ui-help-sample-big-btn    . " [1] Кнопка раздела ")
   (ui-help-sample-big-desc   . "leff-big-button-face: крупная кнопка раздела (масштаб меняется в Настройках).")
   (ui-help-sample-spoiler-desc . "leff-spoiler-face: раскрывает или скрывает встроенное описание.")
   (ui-help-sample-action-btn . " Действие / Фильтр ")
   (ui-help-sample-active-tab . " Активная вкладка ")
   (ui-help-sample-action-desc . "leff-action-button-face и leff-tab-active-face: действия, вкладки и фильтры.")
   (ui-help-sample-risk-label . "Индикаторы риска:")
   (ui-help-display-mode      . "Движок графиков: %s")
   (ui-help-display-svg       . "Векторная графика SVG (GUI/Android)")
   (ui-help-display-tty       . "Текстовый фолбэк space-bar (TTY)")
   (ui-help-section-keys      . "Горячие клавиши навигации")
   (ui-help-key-digits        . "Открыть раздел или локальное действие по номеру")
   (ui-help-key-tab           . "Перемещение между кнопками и элементами")
   (ui-help-key-ret           . "Активировать выбранную кнопку")
   (ui-help-key-m             . "Вернуться на главный дашборд")
   (ui-help-key-s             . "Открыть настройки системы")
   (ui-help-key-h             . "Открыть контекстную справку для текущего экрана")
   (ui-help-key-L             . "Немедленно заблокировать сейф и очистить ключ")
   (ui-help-key-g             . "Обновить текущий экран")
   (ui-help-key-q             . "Закрыть окно LEFF")
   (ui-help-section-context   . "Контекстная справка: %s")
   (ui-help-context-default   . "Используйте одноклавишные сокращения или TAB/RET для навигации. Все фейсы и графики динамически подстраиваются под текущую тему Emacs.")
   (ui-help-context-settings  . "Настраивайте язык, основную валюту, масштаб кнопок для ПК или Android, политику кэширования ключа, выбор шифра/каскада и хеша, ускорение GnuTLS, режимы шифрования и UUID-имён, а также связки модулей ERP. Изменения режима хранилища применяются атомарно через миграцию.")
   (ui-help-context-help      . "Справка подстраивается под раздел, из которого была открыта, и показывает фейсы текущей темы и индикаторы риска.")
   (ui-settings-title         . "Настройки")
   (ui-settings-sec-interface . "Интерфейс и локализация")
   (ui-settings-language      . "Язык:")
   (ui-settings-currency      . "Основная валюта:")
   (ui-settings-currency-unset . "Не задана")
   (ui-settings-currency-change . "Задать валюту")
   (ui-settings-currency-prompt . "Код основной валюты (например, ISO 4217): ")
   (ui-settings-currency-updated . "Основная валюта изменена на %s.")
   (ui-settings-currency-empty . "Код валюты не может быть пустым.")
   (ui-settings-button-scale  . "Масштаб кнопок:")
   (ui-settings-scale-cycle   . "Следующий масштаб")
   (ui-settings-scale-compact . "1.0x Компакт.")
   (ui-settings-scale-normal  . "1.1x Обычн.")
   (ui-settings-scale-large   . "1.25x Крупн.")
   (ui-settings-scale-touch   . "1.45x Touch")
   (ui-settings-scale-xl      . "1.65x XL")
   (ui-settings-sec-security  . "Безопасность и кэш ключа")
   (ui-settings-key-policy    . "Политика кэширования ключа:")
   (ui-settings-policy-per-action . "Каждый раз")
   (ui-settings-policy-timeout . "По простою")
   (ui-settings-policy-session . "Вся сессия")
   (ui-settings-timeout-label . "Таймаут автоблокировки:")
   (ui-settings-timeout-value . "%d мин")
   (ui-settings-timeout-change . "Задать таймаут")
   (ui-settings-timeout-prompt . "Таймаут автоблокировки в минутах (> 0): ")
   (ui-settings-timeout-invalid . "Таймаут должен быть положительным целым числом.")
   (ui-settings-vault-session . "Состояние сейфа:")
   (ui-settings-vault-lock-btn . "Заблокировать")
   (ui-settings-vault-unlock-btn . "Разблокировать")
   (ui-settings-sec-crypto    . "Криптография и хранилище")
   (ui-settings-gnutls-label  . "Ускорение GnuTLS:")
   (ui-settings-gnutls-enabled . "Включено (авто)")
   (ui-settings-gnutls-disabled . "Отключено (чистый ELisp)")
   (ui-settings-gnutls-avail  . "доступен")
   (ui-settings-gnutls-unavail . "недоступен в этой сборке Emacs")
   (ui-settings-backend-label . "Активный бэкенд:")
   (ui-settings-encrypt-label . "Шифрование сейфа:")
   (ui-settings-encrypt-on    . "Включено")
   (ui-settings-encrypt-off   . "Открытый вид")
   (ui-settings-uuid-label    . "Имена файлов:")
   (ui-settings-uuid-on       . "UUID-имена")
   (ui-settings-uuid-off      . "Обычные пути")
   (ui-settings-hash-label    . "Хеш / KDF / MAC:")
   (ui-settings-ciphers-label . "Шифр / каскад:")
   (ui-settings-ciphers-order . "Порядок каскада: %s")
   (ui-settings-ciphers-reset . "Сбросить по умолчанию")
   (ui-settings-ciphers-min-one . "Должен быть выбран хотя бы один шифр.")
   (ui-settings-crypto-unavailable . "Подсистема криптографии не загружена.")
   (ui-settings-migrate-pending . "Ожидает миграция хранилища: %s")
   (ui-settings-migrate-synced . "Хранилище соответствует текущей конфигурации.")
   (ui-settings-migrate-apply . "Применить и мигрировать сейф")
   (ui-settings-migrate-discard . "Отменить изменения")
   (ui-settings-migrate-confirm . "Выполнить миграцию хранилища с новой конфигурацией сейчас? ")
   (ui-settings-migrate-done  . "Миграция хранилища успешно завершена.")
   (ui-settings-migrate-failed . "Ошибка миграции хранилища: %s")
   (ui-settings-sec-modules   . "Связки модулей ERP")
   (ui-settings-warehouse-link . "Связка стоимости склада с балансом:")
   (ui-settings-on            . "ВКЛ")
   (ui-settings-off           . "ВЫКЛ")))

;;; Theme-Adaptive Faces

(defface leff-header-face
  '((t :inherit font-lock-keyword-face :height 1.2 :weight bold))
  "Face for section headings in `*LEFF*'."
  :group 'leff-ui)

(defface leff-big-button-face
  '((t :inherit custom-button
       :height 1.25
       :weight bold
       :box (:line-width 3 :style released-button)))
  "Face for large scalable section buttons (desktop and Android touch)."
  :group 'leff-ui)

(defface leff-action-button-face
  '((t :inherit custom-button
       :weight bold
       :box (:line-width 2 :style released-button)))
  "Face for action, toolbar, and inactive tab/filter buttons."
  :group 'leff-ui)

(defface leff-tab-active-face
  '((t :inherit highlight
       :weight bold
       :box (:line-width 2 :style pressed-button)))
  "Face for active tabs and selected filter toggles."
  :group 'leff-ui)

(defface leff-spoiler-face
  '((t :inherit shadow
       :box (:line-width 1 :style released-button)))
  "Face for compact inline spoiler toggle buttons `[?]'."
  :group 'leff-ui)

(defface leff-key-face
  '((t :inherit font-lock-constant-face
       :weight bold
       :box (:line-width 1 :style released-button)))
  "Face for keycap indicators in help and navigation legends."
  :group 'leff-ui)

(defface leff-ui-header-badge-face
  '((t :inherit font-lock-keyword-face :weight bold :inverse-video t))
  "Face for the LEFF application badge in `header-line-format'."
  :group 'leff-ui)

(defface leff-ui-spoiler-body-face
  '((t :inherit shadow :slant italic))
  "Face for expanded spoiler descriptions beneath section buttons."
  :group 'leff-ui)

(defun leff-ui--apply-platform-face-boxes ()
  "Apply spacious rectangular box padding on Emacs 28+ (including Android).
On Emacs 27.2, retains integer `:line-width' values for compatibility."
  (when (>= emacs-major-version 28)
    (set-face-attribute 'leff-big-button-face nil
                        :box '(:line-width (12 . 7) :style released-button))
    (set-face-attribute 'leff-action-button-face nil
                        :box '(:line-width (6 . 4) :style released-button))
    (set-face-attribute 'leff-tab-active-face nil
                        :box '(:line-width (6 . 4) :style pressed-button))
    (set-face-attribute 'leff-spoiler-face nil
                        :box '(:line-width (3 . 2) :style released-button))
    (set-face-attribute 'leff-key-face nil
                        :box '(:line-width (2 . 1) :style released-button))))

;;; Internal State

(defvar leff-ui--current-view nil
  "Symbol identifying the screen currently rendered in `*LEFF*'.")

(defvar leff-ui--last-render nil
  "Plist `(:view :title :body-fn :bindings)' of the most recent render.")

(defvar leff-ui--return-render nil
  "Saved render plist used by Back navigation from Help or Settings.")

(defvar leff-ui--help-context nil
  "View symbol for which contextual help is currently displayed.")

(defvar leff-ui--dashboard-fn nil
  "Optional zero-argument function invoked by hotkey `m' (Dashboard).")

(defvar leff-ui--help-registry (make-hash-table :test 'eq)
  "Registry mapping view symbols to contextual help render functions.")

(defvar leff-ui--expanded-spoilers (make-hash-table :test 'equal)
  "Hash table of currently expanded spoiler IDs.")

(defvar leff-ui--collected-bindings nil
  "Dynamic list of `(KEY . FN)' pairs gathered while rendering buttons.")

(defvar leff-ui--pending-vault-config nil
  "Staged vault migration plist edited on the Settings screen.")

(defvar leff-ui--theme-refresh-timer nil
  "Debounce timer for redrawing `*LEFF*' after Emacs theme changes.")

;;; Settings Accessors & Safe Button Scaling (using `cond', no float `pcase')

(defun leff-ui-get-setting (key &optional default)
  "Return setting KEY from `leff-settings', or DEFAULT when absent."
  (if (plist-member leff-settings key)
      (plist-get leff-settings key)
    default))

(defun leff-ui-set-setting (key value &optional silent)
  "Set KEY to VALUE in `leff-settings' and publish `:settings-changed'.
When SILENT is non-nil, skip publishing the bus event."
  (setq leff-settings (plist-put leff-settings key value))
  (unless silent
    (leff-bus-publish :settings-changed
                      :key key
                      :value value
                      :settings leff-settings))
  value)

(defun leff-ui--scale-equal-p (a b)
  "Return non-nil if numeric button scales A and B match within tolerance."
  (and (numberp a)
       (numberp b)
       (<= (abs (- a b)) 0.01)))

(defun leff-ui--next-button-scale (scale)
  "Return the next button scale preset after SCALE using `cond'.
Never uses floating-point literals in `pcase' patterns."
  (let ((s (if (numberp scale) scale leff-ui-default-button-scale)))
    (cond
     ((<= s 1.01) 1.1)
     ((<= s 1.11) 1.25)
     ((<= s 1.26) 1.45)
     ((<= s 1.46) 1.65)
     (t 1.0))))

(defun leff-ui--scale-label-key (scale)
  "Return the localization key for button SCALE using `cond'."
  (let ((s (if (numberp scale) scale leff-ui-default-button-scale)))
    (cond
     ((<= s 1.01) 'ui-settings-scale-compact)
     ((<= s 1.11) 'ui-settings-scale-normal)
     ((<= s 1.26) 'ui-settings-scale-large)
     ((<= s 1.46) 'ui-settings-scale-touch)
     (t 'ui-settings-scale-xl))))

(defun leff-ui-update-button-scale ()
  "Apply `:button-scale' from `leff-settings' to `leff-big-button-face'."
  (let ((scale (leff-ui-get-setting :button-scale leff-ui-default-button-scale)))
    (unless (and (numberp scale) (>= scale 0.8) (<= scale 3.0))
      (setq scale leff-ui-default-button-scale))
    (set-face-attribute 'leff-big-button-face nil :height scale)
    scale))

(defun leff-ui-set-button-scale (scale)
  "Set `:button-scale' to SCALE, update `leff-big-button-face', and refresh."
  (let ((eff (if (and (numberp scale) (>= scale 0.8) (<= scale 3.0))
                 scale
               leff-ui-default-button-scale)))
    (leff-ui-set-setting :button-scale eff)
    (leff-ui-update-button-scale)
    (leff-ui-refresh)
    eff))

(defun leff-ui--cycle-button-scale ()
  "Cycle `:button-scale' to the next preset using `cond'."
  (let* ((current (leff-ui-get-setting :button-scale
                                       leff-ui-default-button-scale))
         (next (leff-ui--next-button-scale current)))
    (leff-ui-set-button-scale next)))

;;; Public Navigation & Utility Helpers

(defun leff-ui-current-view ()
  "Return the symbol of the currently active LEFF view."
  leff-ui--current-view)

(defun leff-ui-register-dashboard (fn)
  "Register zero-argument function FN as the main dashboard handler."
  (setq leff-ui--dashboard-fn fn))

(defun leff-ui-open-dashboard ()
  "Open the registered main dashboard screen."
  (interactive)
  (cond
   ((functionp leff-ui--dashboard-fn)
    (funcall leff-ui--dashboard-fn))
   ((fboundp 'leff-main-menu)
    (leff-main-menu))
   (t
    (message "%s" (leff-t 'ui-dashboard-unavailable)))))

(defun leff-ui-lock-vault ()
  "Immediately lock the LEFF vault and refresh `*LEFF*'."
  (interactive)
  (leff-sec-lock-now t)
  (when (and (fboundp 'leff-vault-unlocked-p)
             (fboundp 'leff-vault-lock)
             (leff-vault-unlocked-p))
    (leff-vault-lock 'manual))
  (leff-bus-publish :vault-locked :reason 'manual)
  (message "%s" (leff-t 'ui-vault-locked-msg))
  (leff-ui-refresh))

(defun leff-ui-quit ()
  "Close the `*LEFF*' window cleanly."
  (interactive)
  (deactivate-mark t)
  (let ((buf (get-buffer leff-ui-buffer-name)))
    (when (buffer-live-p buf)
      (if (eq (current-buffer) buf)
          (quit-window nil)
        (let ((win (get-buffer-window buf)))
          (when (window-live-p win)
            (quit-window nil win)))))))

(defun leff-ui-section-header (title)
  "Insert a themed section heading TITLE with an ASCII divider."
  (insert leff-ui-indent
          (propertize (format "%s" title) 'face 'leff-header-face)
          "\n")
  (leff-ui-separator)
  (insert "\n"))

(defun leff-ui-separator (&optional width)
  "Insert an ASCII horizontal separator line of WIDTH characters."
  (let ((w (max 16 (or width leff-ui-separator-width))))
    (insert leff-ui-indent
            (propertize (make-string w ?-) 'face 'shadow)
            "\n")))

;;; Spoiler State & Components

(defun leff-ui-spoiler-expanded-p (spoiler-id)
  "Return non-nil if spoiler SPOILER-ID is currently expanded."
  (and spoiler-id (gethash spoiler-id leff-ui--expanded-spoilers)))

(defun leff-ui-toggle-spoiler (spoiler-id)
  "Toggle visibility of spoiler SPOILER-ID and refresh `*LEFF*'."
  (when spoiler-id
    (if (gethash spoiler-id leff-ui--expanded-spoilers)
        (remhash spoiler-id leff-ui--expanded-spoilers)
      (puthash spoiler-id t leff-ui--expanded-spoilers))
    (leff-ui-refresh)))

(defun leff-ui--normalize-key (key)
  "Convert hotkey KEY (string, integer, or nil) to a non-empty string or nil."
  (cond
   ((null key) nil)
   ((integerp key) (number-to-string key))
   ((and (stringp key) (not (string-empty-p (string-trim key))))
    (string-trim key))
   (t nil)))

(defun leff-ui--make-notify (fn)
  "Wrap callback FN in a widget `:notify' handler preventing selection leaks."
  (lambda (&rest _)
    (deactivate-mark t)
    (when (functionp fn)
      (funcall fn))
    (deactivate-mark t)))

(defun leff-ui--make-command (fn)
  "Wrap FN in an interactive command suitable for local keymaps."
  (cond
   ((null fn) nil)
   ((commandp fn)
    (lambda ()
      (interactive)
      (deactivate-mark t)
      (call-interactively fn)
      (deactivate-mark t)))
   ((functionp fn)
    (lambda ()
      (interactive)
      (deactivate-mark t)
      (funcall fn)
      (deactivate-mark t)))
   (t nil)))

(defun leff-ui--record-binding (key-str fn)
  "Record KEY-STR -> FN in `leff-ui--collected-bindings' when rendering."
  (when (and key-str
             (functionp fn)
             (not (member key-str leff-ui-global-keys)))
    (push (cons key-str fn) leff-ui--collected-bindings)))

(defun leff-ui--insert-wrapped-text (text indent face width)
  "Insert TEXT wrapped to WIDTH columns with INDENT prefix and FACE."
  (let* ((max-w (max 24 (or width 62)))
         (lines (split-string (format "%s" text) "\n")))
    (dolist (para lines)
      (let ((words (split-string (string-trim para) "[ \t]+" t))
            (current ""))
        (if (null words)
            (insert "\n")
          (dolist (w words)
            (if (string-empty-p current)
                (setq current w)
              (if (<= (+ (length current) 1 (length w)) max-w)
                  (setq current (concat current " " w))
                (insert indent (propertize current 'face face) "\n")
                (setq current w))))
          (when (not (string-empty-p current))
            (insert indent (propertize current 'face face) "\n")))))))

(defun leff-ui-section-button (key title fn spoiler-id desc)
  "Insert a large scalable section button with an inline `[?]' spoiler.
KEY is an optional single-key shortcut (string or integer).
TITLE is the button label text.
FN is the zero-argument callback invoked on activation.
SPOILER-ID uniquely identifies the collapsible description state.
DESC is an optional description string revealed when SPOILER-ID is toggled."
  (let* ((key-str (leff-ui--normalize-key key))
         (btn-label (if key-str
                        (format " [%s] %s " key-str title)
                      (format " %s " title)))
         (tip (if key-str
                  (leff-t 'ui-button-hotkey-tip key-str)
                title))
         (has-desc (and (stringp desc) (not (string-empty-p desc))))
         (sid (or spoiler-id (when has-desc (format "spoiler:%s:%s"
                                                    (or key-str "") title))))
         (expanded-p (and has-desc (leff-ui-spoiler-expanded-p sid))))
    (leff-ui--record-binding key-str fn)
    (insert leff-ui-indent)
    (widget-create 'push-button
                   :notify (leff-ui--make-notify fn)
                   :button-face 'leff-big-button-face
                   :pressed-face 'leff-tab-active-face
                   :button-prefix ""
                   :button-suffix ""
                   :help-echo tip
                   btn-label)
    (when has-desc
      (insert "  ")
      (widget-create 'push-button
                     :notify (leff-ui--make-notify
                              (lambda () (leff-ui-toggle-spoiler sid)))
                     :button-face 'leff-spoiler-face
                     :pressed-face 'leff-tab-active-face
                     :button-prefix ""
                     :button-suffix ""
                     :help-echo (leff-t 'ui-spoiler-tooltip)
                     (if expanded-p
                         (leff-t 'ui-spoiler-close-label)
                       (leff-t 'ui-spoiler-open-label))))
    (insert "\n")
    (when expanded-p
      (leff-ui--insert-wrapped-text desc
                                    (concat leff-ui-indent "  ")
                                    'leff-ui-spoiler-body-face
                                    leff-ui-separator-width))
    (insert "\n")))

(defun leff-ui-action-button (key label fn &optional active-p)
  "Insert an action, tab, or filter button without region selection leakage.
KEY is an optional shortcut string or integer (or nil).
LABEL is the visible button text.
FN is the zero-argument callback invoked when activated.
When ACTIVE-P is non-nil, renders with `leff-tab-active-face'; otherwise
renders with `leff-action-button-face'."
  (let* ((key-str (leff-ui--normalize-key key))
         (btn-label (if key-str
                        (format " [%s] %s " key-str label)
                      (format " %s " label)))
         (face (if active-p 'leff-tab-active-face 'leff-action-button-face))
         (tip (if key-str
                  (leff-t 'ui-button-hotkey-tip key-str)
                label)))
    (leff-ui--record-binding key-str fn)
    (widget-create 'push-button
                   :notify (leff-ui--make-notify fn)
                   :button-face face
                   :pressed-face 'leff-tab-active-face
                   :button-prefix ""
                   :button-suffix ""
                   :help-echo tip
                   btn-label)))

;;; Core Single-Window Renderer

(defun leff-ui--vault-status-badge ()
  "Return a propertized vault lock status indicator for `header-line-format'."
  (cond
   ((and (boundp 'leff-vault-encrypt-p) (not leff-vault-encrypt-p))
    (propertize (leff-t 'ui-status-plain) 'face 'warning))
   ((and (fboundp 'leff-vault-unlocked-p) (leff-vault-unlocked-p))
    (propertize (leff-t 'ui-status-unlocked) 'face 'success))
   (t
    (propertize (leff-t 'ui-status-locked) 'face 'shadow))))

(defun leff-ui--build-header-line (title)
  "Construct the pinned `header-line-format' list for TITLE."
  (list
   (propertize (format " %s " (leff-t 'ui-app-badge))
               'face 'leff-ui-header-badge-face)
   " "
   (propertize (format "%s" title) 'face 'bold)
   "  "
   (leff-ui--vault-status-badge)
   "   "
   (propertize (leff-t 'ui-header-hints) 'face 'shadow)))

(defun leff-ui--insert-footer ()
  "Insert the persistent bottom navigation bar into `*LEFF*'."
  (insert "\n")
  (leff-ui-separator)
  (insert leff-ui-indent)
  (leff-ui-action-button "m" (leff-t 'ui-nav-dashboard)
                         #'leff-ui-open-dashboard
                         (eq leff-ui--current-view 'main))
  (insert " ")
  (leff-ui-action-button "s" (leff-t 'ui-nav-settings)
                         #'leff-ui-open-settings
                         (eq leff-ui--current-view 'settings))
  (insert " ")
  (leff-ui-action-button "h" (leff-t 'ui-nav-help)
                         #'leff-ui-open-help
                         (eq leff-ui--current-view 'help))
  (insert " ")
  (leff-ui-action-button "L" (leff-t 'ui-nav-lock)
                         #'leff-ui-lock-vault)
  (insert " ")
  (leff-ui-action-button "q" (leff-t 'ui-nav-quit)
                         #'leff-ui-quit)
  (insert "\n"))

(defun leff-ui--build-keymap (collected-bindings explicit-bindings)
  "Construct a buffer-local keymap for `*LEFF*'.
Combines `widget-keymap', global LEFF shortcuts, auto-collected button
keys COLLECTED-BINDINGS, and EXPLICIT-BINDINGS (highest precedence)."
  (let ((map (copy-keymap widget-keymap)))
    ;; Global navigation shortcuts
    (define-key map (kbd "m") #'leff-ui-open-dashboard)
    (define-key map (kbd "s") #'leff-ui-open-settings)
    (define-key map (kbd "h") #'leff-ui-open-help)
    (define-key map (kbd "L") #'leff-ui-lock-vault)
    (define-key map (kbd "g") #'leff-ui-refresh)
    (define-key map (kbd "q") #'leff-ui-quit)
    ;; Auto-collected button keys (older entries first so earlier buttons win)
    (dolist (pair (nreverse (copy-sequence collected-bindings)))
      (let* ((key (car pair))
             (cmd (leff-ui--make-command (cdr pair))))
        (when (and (stringp key) (not (string-empty-p key)) cmd)
          (define-key map (kbd key) cmd))))
    ;; Explicit bindings supplied to `leff-ui-render' take precedence
    (dolist (pair explicit-bindings)
      (let* ((key (leff-ui--normalize-key (car pair)))
             (fn (if (consp (cdr pair)) (cadr pair) (cdr pair)))
             (cmd (leff-ui--make-command fn)))
        (when (and key cmd)
          (define-key map (kbd key) cmd))))
    map))

(defun leff-ui--suppress-mark-leak ()
  "Buffer-local `post-command-hook' keeping mark inactive in `*LEFF*'."
  (when mark-active
    (deactivate-mark t)))

(defun leff-ui--render-into-buffer (buf view-sym title body-fn bindings
                                        &optional preserve-pos)
  "Render VIEW-SYM with TITLE, BODY-FN, and BINDINGS inside buffer BUF.
When PRESERVE-POS is non-nil, keep the previous cursor line and column."
  (leff-ui--apply-platform-face-boxes)
  (leff-ui-update-button-scale)
  (with-current-buffer buf
    (let ((saved-line (when preserve-pos (line-number-at-pos)))
          (saved-col (when preserve-pos (current-column)))
          (inhibit-read-only t)
          (leff-ui--collected-bindings nil))
      (deactivate-mark t)
      (erase-buffer)
      (kill-all-local-variables)
      (leff-sec-harden-buffer buf)
      (setq-local transient-mark-mode nil)
      (setq-local mark-active nil)
      (setq-local cursor-in-non-selected-windows nil)
      (setq-local truncate-lines nil)
      (setq-local word-wrap t)
      (setq-local header-line-format (leff-ui--build-header-line title))
      (add-hook 'post-command-hook #'leff-ui--suppress-mark-leak nil t)
      (setq leff-ui--current-view view-sym)
      (insert "\n")
      (when (functionp body-fn)
        (funcall body-fn))
      (leff-ui--insert-footer)
      (use-local-map (leff-ui--build-keymap leff-ui--collected-bindings
                                            bindings))
      (widget-setup)
      (setq buffer-read-only t)
      (deactivate-mark t)
      (if (and preserve-pos saved-line)
          (progn
            (goto-char (point-min))
            (forward-line (max 0 (1- saved-line)))
            (move-to-column (max 0 (or saved-col 0))))
        (goto-char (point-min)))))
  buf)

(defun leff-ui-render (view-sym title body-fn &optional bindings)
  "Render a screen in the single `*LEFF*' buffer.
VIEW-SYM identifies the logical view (used by contextual help and tabs).
TITLE is displayed in the pinned `header-line-format'.
BODY-FN is a zero-argument function that inserts the screen contents.
Optional BINDINGS is an alist of `(KEY . FN)' local hotkeys (e.g. `1..9')."
  (when (and leff-ui--last-render
             (not (memq (plist-get leff-ui--last-render :view) '(help settings)))
             (memq view-sym '(help settings)))
    (setq leff-ui--return-render leff-ui--last-render))
  (setq leff-ui--last-render
        (list :view view-sym
              :title title
              :body-fn body-fn
              :bindings bindings))
  (let ((buf (get-buffer-create leff-ui-buffer-name)))
    (switch-to-buffer buf)
    (when leff-ui-single-window-p
      (delete-other-windows))
    (leff-ui--render-into-buffer buf view-sym title body-fn bindings nil)
    (leff-bus-publish :ui-view-changed :view view-sym :title title)
    buf))

(defun leff-ui-refresh ()
  "Re-render the active `*LEFF*' view in place without stealing window focus."
  (interactive)
  (let ((buf (get-buffer leff-ui-buffer-name)))
    (when (and (buffer-live-p buf) leff-ui--last-render)
      (leff-ui--render-into-buffer
       buf
       (plist-get leff-ui--last-render :view)
       (plist-get leff-ui--last-render :title)
       (plist-get leff-ui--last-render :body-fn)
       (plist-get leff-ui--last-render :bindings)
       t))))

(defun leff-ui--return-to-previous-view ()
  "Return to the view saved prior to opening Help or Settings."
  (if leff-ui--return-render
      (let ((spec leff-ui--return-render))
        (leff-ui-render (plist-get spec :view)
                        (plist-get spec :title)
                        (plist-get spec :body-fn)
                        (plist-get spec :bindings)))
    (leff-ui-open-dashboard)))

;;; Automatic Redraw on Emacs Theme Change

(defun leff-ui--run-theme-refresh ()
  "Apply updated theme faces and redraw `*LEFF*' if alive."
  (setq leff-ui--theme-refresh-timer nil)
  (leff-ui--apply-platform-face-boxes)
  (leff-ui-update-button-scale)
  (when (and (get-buffer leff-ui-buffer-name) leff-ui--last-render)
    (leff-ui-refresh)))

(defun leff-ui--schedule-theme-refresh (&rest _args)
  "Schedule a debounced redraw of `*LEFF*' when an Emacs theme changes."
  (when (get-buffer leff-ui-buffer-name)
    (when (timerp leff-ui--theme-refresh-timer)
      (cancel-timer leff-ui--theme-refresh-timer))
    (setq leff-ui--theme-refresh-timer
          (run-at-time 0 nil #'leff-ui--run-theme-refresh))))

(defun leff-ui--install-theme-hooks ()
  "Register theme-change hooks compatible with GNU Emacs 27.2+."
  (let ((hook-installed nil))
    (when (boundp 'enable-theme-functions)
      (add-hook 'enable-theme-functions #'leff-ui--schedule-theme-refresh)
      (setq hook-installed t))
    (when (boundp 'disable-theme-functions)
      (add-hook 'disable-theme-functions #'leff-ui--schedule-theme-refresh))
    (when (boundp 'after-load-theme-hook)
      (add-hook 'after-load-theme-hook #'leff-ui--schedule-theme-refresh)
      (setq hook-installed t))
    (unless hook-installed
      (advice-add 'enable-theme :after #'leff-ui--schedule-theme-refresh)
      (advice-add 'disable-theme :after #'leff-ui--schedule-theme-refresh))))

;;; Contextual Help System

(defun leff-ui-register-help (view-sym help-fn)
  "Register contextual help provider HELP-FN for screen VIEW-SYM.
HELP-FN is a zero-argument function that inserts contextual help into
the current buffer (or returns a help string)."
  (unless (symbolp view-sym)
    (signal 'wrong-type-argument (list 'symbolp view-sym)))
  (unless (functionp help-fn)
    (signal 'wrong-type-argument (list 'functionp help-fn)))
  (puthash view-sym help-fn leff-ui--help-registry)
  view-sym)

(defun leff-ui--insert-key-row (key1 desc1 &optional key2 desc2)
  "Insert one formatted hotkey legend row with `leff-key-face' badges."
  (insert leff-ui-indent
          (propertize (format " %-6s " key1) 'face 'leff-key-face)
          " "
          (format "%-34s" desc1))
  (when key2
    (insert "  "
            (propertize (format " %-6s " key2) 'face 'leff-key-face)
            " "
            (or desc2 "")))
  (insert "\n"))

(defun leff-ui--render-context-help (ctx)
  "Insert contextual help for view symbol CTX."
  (let ((registered (gethash ctx leff-ui--help-registry)))
    (cond
     ((functionp registered)
      (let* ((before (point))
             (ret (funcall registered)))
        (when (and (= (point) before) (stringp ret) (not (string-empty-p ret)))
          (leff-ui--insert-wrapped-text ret leff-ui-indent 'default
                                        leff-ui-separator-width))))
     ((eq ctx 'settings)
      (leff-ui--insert-wrapped-text (leff-t 'ui-help-context-settings)
                                    leff-ui-indent 'default
                                    leff-ui-separator-width))
     ((eq ctx 'help)
      (leff-ui--insert-wrapped-text (leff-t 'ui-help-context-help)
                                    leff-ui-indent 'default
                                    leff-ui-separator-width))
     (t
      (leff-ui--insert-wrapped-text (leff-t 'ui-help-context-default)
                                    leff-ui-indent 'default
                                    leff-ui-separator-width)))))

(defun leff-ui-open-help ()
  "Open contextual help for the current LEFF section.
Displays live previews of LEFF button faces, risk indicators, global
navigation hotkeys, and contextual guidance for the active section."
  (interactive)
  (let ((ctx (if (eq leff-ui--current-view 'help)
                 (or leff-ui--help-context 'main)
               (or leff-ui--current-view 'main))))
    (setq leff-ui--help-context ctx)
    (leff-ui-render
     'help
     (leff-t 'ui-help-title (symbol-name ctx))
     (lambda ()
       ;; 1. Visual elements and faces preview
       (leff-ui-section-header (leff-t 'ui-help-section-visuals))
       (insert leff-ui-indent
               (propertize (leff-t 'ui-help-sample-big-btn)
                           'face 'leff-big-button-face)
               "  "
               (propertize (leff-t 'ui-help-sample-big-desc) 'face 'shadow)
               "\n\n")
       (insert leff-ui-indent
               (propertize (leff-t 'ui-spoiler-open-label)
                           'face 'leff-spoiler-face)
               "  "
               (propertize (leff-t 'ui-help-sample-spoiler-desc) 'face 'shadow)
               "\n\n")
       (insert leff-ui-indent
               (propertize (leff-t 'ui-help-sample-action-btn)
                           'face 'leff-action-button-face)
               "  "
               (propertize (leff-t 'ui-help-sample-active-tab)
                           'face 'leff-tab-active-face)
               "  "
               (propertize (leff-t 'ui-help-sample-action-desc) 'face 'shadow)
               "\n\n")
       (insert leff-ui-indent
               (propertize (leff-t 'ui-help-sample-risk-label) 'face 'bold)
               "  ")
       (leff-charts-risk-badge 15 nil t)
       (insert "   ")
       (leff-charts-risk-badge 50 nil t)
       (insert "   ")
       (leff-charts-risk-badge 85 nil t)
       (insert "\n\n")
       (insert leff-ui-indent
               (propertize
                (leff-t 'ui-help-display-mode
                        (if (leff-charts-svg-available-p)
                            (leff-t 'ui-help-display-svg)
                          (leff-t 'ui-help-display-tty)))
                'face 'shadow)
               "\n\n")

       ;; 2. Navigation hotkeys
       (leff-ui-section-header (leff-t 'ui-help-section-keys))
       (leff-ui--insert-key-row "1..9" (leff-t 'ui-help-key-digits))
       (leff-ui--insert-key-row "TAB" (leff-t 'ui-help-key-tab))
       (leff-ui--insert-key-row "RET" (leff-t 'ui-help-key-ret))
       (leff-ui--insert-key-row "m" (leff-t 'ui-help-key-m))
       (leff-ui--insert-key-row "s" (leff-t 'ui-help-key-s))
       (leff-ui--insert-key-row "h" (leff-t 'ui-help-key-h))
       (leff-ui--insert-key-row "L" (leff-t 'ui-help-key-L))
       (leff-ui--insert-key-row "g" (leff-t 'ui-help-key-g))
       (leff-ui--insert-key-row "q" (leff-t 'ui-help-key-q))
       (insert "\n")

       ;; 3. Contextual help for active section
       (leff-ui-section-header
        (leff-t 'ui-help-section-context (symbol-name ctx)))
       (leff-ui--render-context-help ctx)
       (when leff-ui--return-render
         (insert "\n" leff-ui-indent)
         (leff-ui-action-button "b" (leff-t 'ui-nav-back)
                                #'leff-ui--return-to-previous-view)
         (insert "\n")))
     (when leff-ui--return-render
       (list (cons "b" #'leff-ui--return-to-previous-view))))))

;;; Settings Screen & Vault Migration Controls

(defun leff-ui--live-vault-config ()
  "Return the currently active vault storage configuration plist."
  (list :encrypt-p (if (boundp 'leff-vault-encrypt-p)
                       (and leff-vault-encrypt-p t)
                     t)
        :obfuscate-names-p (if (boundp 'leff-vault-obfuscate-names-p)
                               (and leff-vault-obfuscate-names-p t)
                             nil)
        :hash (cond
               ((boundp 'leff-vault-hash) leff-vault-hash)
               ((boundp 'leff-crypto-default-hash) leff-crypto-default-hash)
               (t 'sha3-512))
        :ciphers (cond
                  ((and (boundp 'leff-vault-ciphers) leff-vault-ciphers)
                   (copy-sequence leff-vault-ciphers))
                  ((boundp 'leff-crypto-default-cipher)
                   (list leff-crypto-default-cipher))
                  (t '(aes-256-ctr)))))

(defun leff-ui--effective-vault-config ()
  "Return the staged vault config overlaid onto the live vault config."
  (let ((live (leff-ui--live-vault-config))
        (pend leff-ui--pending-vault-config))
    (list :encrypt-p
          (if (plist-member pend :encrypt-p)
              (plist-get pend :encrypt-p)
            (plist-get live :encrypt-p))
          :obfuscate-names-p
          (if (plist-member pend :obfuscate-names-p)
              (plist-get pend :obfuscate-names-p)
            (plist-get live :obfuscate-names-p))
          :hash
          (if (plist-member pend :hash)
              (plist-get pend :hash)
            (plist-get live :hash))
          :ciphers
          (if (plist-member pend :ciphers)
              (copy-sequence (plist-get pend :ciphers))
            (plist-get live :ciphers)))))

(defun leff-ui--vault-config-diff-summary ()
  "Return a human-readable diff summary if staged vault settings differ."
  (let ((live (leff-ui--live-vault-config))
        (eff (leff-ui--effective-vault-config))
        (parts nil))
    (unless (eq (and (plist-get live :encrypt-p) t)
                (and (plist-get eff :encrypt-p) t))
      (push (format "%s -> %s"
                    (if (plist-get live :encrypt-p)
                        (leff-t 'ui-settings-encrypt-on)
                      (leff-t 'ui-settings-encrypt-off))
                    (if (plist-get eff :encrypt-p)
                        (leff-t 'ui-settings-encrypt-on)
                      (leff-t 'ui-settings-encrypt-off)))
            parts))
    (unless (eq (and (plist-get live :obfuscate-names-p) t)
                (and (plist-get eff :obfuscate-names-p) t))
      (push (format "%s -> %s"
                    (if (plist-get live :obfuscate-names-p)
                        (leff-t 'ui-settings-uuid-on)
                      (leff-t 'ui-settings-uuid-off))
                    (if (plist-get eff :obfuscate-names-p)
                        (leff-t 'ui-settings-uuid-on)
                      (leff-t 'ui-settings-uuid-off)))
            parts))
    (unless (eq (plist-get live :hash) (plist-get eff :hash))
      (push (format "%s -> %s"
                    (plist-get live :hash)
                    (plist-get eff :hash))
            parts))
    (unless (equal (plist-get live :ciphers) (plist-get eff :ciphers))
      (push (format "%s -> %s"
                    (mapconcat #'symbol-name (plist-get live :ciphers) "+")
                    (mapconcat #'symbol-name (plist-get eff :ciphers) "+"))
            parts))
    (when parts
      (string-join (nreverse parts) "; "))))

(defun leff-ui--stage-vault-field (key value)
  "Stage KEY = VALUE in `leff-ui--pending-vault-config' and refresh."
  (let ((eff (leff-ui--effective-vault-config)))
    (setq eff (plist-put eff key value))
    (setq leff-ui--pending-vault-config eff)
    (unless (leff-ui--vault-config-diff-summary)
      (setq leff-ui--pending-vault-config nil)))
  (leff-ui-refresh))

(defun leff-ui--toggle-staged-cipher (cipher-sym)
  "Toggle CIPHER-SYM in the staged vault cipher cascade."
  (let* ((eff (leff-ui--effective-vault-config))
         (ciphers (copy-sequence (plist-get eff :ciphers))))
    (if (memq cipher-sym ciphers)
        (if (<= (length ciphers) 1)
            (message "%s" (leff-t 'ui-settings-ciphers-min-one))
          (leff-ui--stage-vault-field :ciphers (delq cipher-sym ciphers)))
      (leff-ui--stage-vault-field
       :ciphers (append ciphers (list cipher-sym))))))

(defun leff-ui--reset-staged-ciphers ()
  "Reset staged cipher cascade to the single default cipher."
  (let ((default-cipher (if (boundp 'leff-crypto-default-cipher)
                            leff-crypto-default-cipher
                          'aes-256-ctr)))
    (leff-ui--stage-vault-field :ciphers (list default-cipher))))

(defun leff-ui--discard-vault-changes ()
  "Discard any staged vault storage changes."
  (setq leff-ui--pending-vault-config nil)
  (leff-ui-refresh))

(defun leff-ui--apply-vault-migration ()
  "Apply staged vault storage settings via `leff-vault-migrate'."
  (cond
   ((not (leff-ui--vault-config-diff-summary))
    (message "%s" (leff-t 'ui-settings-migrate-synced)))
   ((not (fboundp 'leff-vault-migrate))
    (message "%s" (leff-t 'ui-vault-unavailable)))
   ((yes-or-no-p (leff-t 'ui-settings-migrate-confirm))
    (let ((new-cfg (leff-ui--effective-vault-config)))
      (condition-case err
          (progn
            (leff-vault-migrate new-cfg)
            (setq leff-ui--pending-vault-config nil)
            (leff-ui-set-setting :encrypt-p (plist-get new-cfg :encrypt-p) t)
            (leff-ui-set-setting :obfuscate-names-p
                                 (plist-get new-cfg :obfuscate-names-p) t)
            (leff-ui-set-setting :hash (plist-get new-cfg :hash) t)
            (leff-ui-set-setting :ciphers (plist-get new-cfg :ciphers))
            (leff-bus-publish :vault-migrated :config new-cfg)
            (message "%s" (leff-t 'ui-settings-migrate-done))
            (leff-ui-open-settings))
        (error
         (message "%s" (leff-t 'ui-settings-migrate-failed
                               (error-message-string err)))
         (leff-ui-refresh)))))))

(defun leff-ui--algo-symbol (entry)
  "Extract the algorithm symbol from registry ENTRY."
  (if (consp entry) (car entry) entry))

(defun leff-ui--algo-label (sym spec)
  "Return a display label for algorithm SYM given optional SPEC."
  (let ((name (and (listp spec)
                   (or (plist-get spec :name)
                       (plist-get spec :label)))))
    (if (and (stringp name) (not (string-empty-p name)))
        name
      (symbol-name sym))))

(defun leff-ui--format-backend-info ()
  "Return a compact one-line summary of the active crypto backend."
  (if (not (fboundp 'leff-crypto-backend-info))
      (leff-t 'ui-settings-crypto-unavailable)
    (let ((info (condition-case nil
                    (leff-crypto-backend-info)
                  (error nil))))
      (cond
       ((stringp info) info)
       ((and (listp info) (keywordp (car info)))
        (let ((parts nil))
          (while info
            (let ((k (pop info))
                  (v (pop info)))
              (push (format "%s=%s" (substring (symbol-name k) 1) v) parts)))
          (string-join (nreverse parts) ", ")))
       (info (format "%S" info))
       (t "elisp")))))

(defun leff-ui--prompt-currency ()
  "Interactively prompt for and update the base currency code."
  (let* ((cur (or (leff-ui-get-setting :currency "") ""))
         (raw (read-string (leff-t 'ui-settings-currency-prompt) cur))
         (trimmed (upcase (string-trim raw))))
    (if (string-empty-p trimmed)
        (message "%s" (leff-t 'ui-settings-currency-empty))
      (leff-ui-set-setting :currency trimmed)
      (message "%s" (leff-t 'ui-settings-currency-updated trimmed))
      (leff-ui-refresh))))

(defun leff-ui--prompt-key-timeout ()
  "Interactively prompt for idle auto-lock timeout in minutes."
  (let* ((raw (read-number (leff-t 'ui-settings-timeout-prompt)
                           leff-sec-key-timeout-minutes))
         (mins (truncate raw)))
    (if (and (integerp mins) (> mins 0))
        (progn
          (leff-sec-set-key-cache-policy 'timeout mins)
          (leff-ui-set-setting :key-cache-policy 'timeout t)
          (leff-ui-set-setting :key-timeout-minutes mins)
          (leff-ui-refresh))
      (message "%s" (leff-t 'ui-settings-timeout-invalid)))))

(defun leff-ui--set-key-policy (policy)
  "Apply key cache POLICY via `leff-sec-set-key-cache-policy' and refresh."
  (leff-sec-set-key-cache-policy policy)
  (leff-ui-set-setting :key-cache-policy policy)
  (leff-ui-refresh))

(defun leff-ui--toggle-gnutls ()
  "Toggle `leff-crypto-ignore-gnutls' and refresh Settings."
  (if (not (boundp 'leff-crypto-ignore-gnutls))
      (message "%s" (leff-t 'ui-settings-crypto-unavailable))
    (let ((new-val (not leff-crypto-ignore-gnutls)))
      (setq leff-crypto-ignore-gnutls new-val)
      (leff-ui-set-setting :ignore-gnutls new-val)
      (leff-ui-refresh))))

(defun leff-ui--toggle-warehouse-link ()
  "Toggle `leff-warehouse-link-balance-p' and refresh Settings."
  (let ((new-val (not leff-warehouse-link-balance-p)))
    (setq leff-warehouse-link-balance-p new-val)
    (leff-ui-set-setting :warehouse-link-balance-p new-val)
    (leff-ui-refresh)))

(defun leff-ui--unlock-vault-interactive ()
  "Unlock the vault interactively and refresh `*LEFF*'."
  (if (not (fboundp 'leff-vault-unlock))
      (message "%s" (leff-t 'ui-vault-unavailable))
    (condition-case err
        (progn
          (leff-vault-unlock)
          (message "%s" (leff-t 'ui-vault-unlocked-msg))
          (leff-ui-refresh))
      (error
       (message "%s" (error-message-string err))))))

(defun leff-ui--select-language (lang)
  "Switch active UI language to LANG and redraw Settings."
  (leff-i18n-set-language lang)
  (leff-ui-set-setting :language lang)
  (leff-ui-open-settings))

(defun leff-ui-open-settings ()
  "Open the LEFF interactive Settings screen in `*LEFF*'.
Provides controls for language, base currency, button scale, key cache
policy, cipher/cascade and hash selection, GnuTLS acceleration toggle,
vault encryption and UUID filename migration (`leff-vault-migrate'),
and warehouse-to-balance linkage."
  (interactive)
  (leff-ui-render
   'settings
   (leff-t 'ui-settings-title)
   (lambda ()
     ;; --------------------------------------------------------------------
     ;; 1. Interface and Localization
     ;; --------------------------------------------------------------------
     (leff-ui-section-header (leff-t 'ui-settings-sec-interface))

     ;; Language selector
     (insert leff-ui-indent
             (propertize (leff-t 'ui-settings-language) 'face 'bold)
             "  ")
     (dolist (lang (leff-i18n-available-languages))
       (let ((target-lang lang))
         (leff-ui-action-button nil
                                (leff-i18n-language-name target-lang)
                                (lambda ()
                                  (leff-ui--select-language target-lang))
                                (eq leff-language target-lang))
         (insert " ")))
     (insert "\n\n")

     ;; Base currency
     (let ((cur (leff-ui-get-setting :currency "")))
       (insert leff-ui-indent
               (propertize (leff-t 'ui-settings-currency) 'face 'bold)
               "  "
               (propertize (if (and (stringp cur) (not (string-empty-p cur)))
                               cur
                             (leff-t 'ui-settings-currency-unset))
                           'face (if (and (stringp cur)
                                          (not (string-empty-p cur)))
                                     'success
                                   'warning))
               "  ")
       (leff-ui-action-button "1" (leff-t 'ui-settings-currency-change)
                              #'leff-ui--prompt-currency)
       (insert "\n\n"))

     ;; Button scale (safe `cond' switching, Android-friendly presets)
     (let ((scale (leff-ui-get-setting :button-scale
                                       leff-ui-default-button-scale)))
       (insert leff-ui-indent
               (propertize (leff-t 'ui-settings-button-scale) 'face 'bold)
               "  "
               (propertize (format "%.2fx" scale) 'face 'font-lock-constant-face)
               "  ")
       (leff-ui-action-button "2" (leff-t 'ui-settings-scale-cycle)
                              #'leff-ui--cycle-button-scale)
       (insert "\n" leff-ui-indent "  ")
       (dolist (preset leff-ui-button-scale-presets)
         (let ((target-scale preset))
           (leff-ui-action-button nil
                                  (leff-t (leff-ui--scale-label-key
                                           target-scale))
                                  (lambda ()
                                    (leff-ui-set-button-scale target-scale))
                                  (leff-ui--scale-equal-p scale target-scale))
           (insert " ")))
       (insert "\n\n"))

     ;; --------------------------------------------------------------------
     ;; 2. Security and Key Caching
     ;; --------------------------------------------------------------------
     (leff-ui-section-header (leff-t 'ui-settings-sec-security))

     (insert leff-ui-indent
             (propertize (leff-t 'ui-settings-key-policy) 'face 'bold)
             "  ")
     (leff-ui-action-button nil
                            (leff-t 'ui-settings-policy-per-action)
                            (lambda () (leff-ui--set-key-policy 'per-action))
                            (eq leff-sec-key-cache-policy 'per-action))
     (insert " ")
     (leff-ui-action-button nil
                            (leff-t 'ui-settings-policy-timeout)
                            (lambda () (leff-ui--set-key-policy 'timeout))
                            (eq leff-sec-key-cache-policy 'timeout))
     (insert " ")
     (leff-ui-action-button nil
                            (leff-t 'ui-settings-policy-session)
                            (lambda () (leff-ui--set-key-policy 'session))
                            (eq leff-sec-key-cache-policy 'session))
     (insert "\n\n")

     (insert leff-ui-indent
             (propertize (leff-t 'ui-settings-timeout-label) 'face 'bold)
             "  "
             (propertize (leff-t 'ui-settings-timeout-value
                                 leff-sec-key-timeout-minutes)
                         'face (if (eq leff-sec-key-cache-policy 'timeout)
                                   'font-lock-constant-face
                                 'shadow))
             "  ")
     (leff-ui-action-button "3" (leff-t 'ui-settings-timeout-change)
                            #'leff-ui--prompt-key-timeout)
     (insert "\n\n")

     (insert leff-ui-indent
             (propertize (leff-t 'ui-settings-vault-session) 'face 'bold)
             "  "
             (leff-ui--vault-status-badge)
             "  ")
     (if (and (fboundp 'leff-vault-unlocked-p) (leff-vault-unlocked-p))
         (leff-ui-action-button nil (leff-t 'ui-settings-vault-lock-btn)
                                #'leff-ui-lock-vault)
       (leff-ui-action-button nil (leff-t 'ui-settings-vault-unlock-btn)
                              #'leff-ui--unlock-vault-interactive))
     (insert "\n\n")

     ;; --------------------------------------------------------------------
     ;; 3. Cryptography and Vault Storage
     ;; --------------------------------------------------------------------
     (leff-ui-section-header (leff-t 'ui-settings-sec-crypto))

     ;; GnuTLS toggle
     (let* ((gnutls-avail (and (fboundp 'leff-crypto-gnutls-available-p)
                               (leff-crypto-gnutls-available-p)))
            (ignore-gnutls (and (boundp 'leff-crypto-ignore-gnutls)
                                leff-crypto-ignore-gnutls)))
       (insert leff-ui-indent
               (propertize (leff-t 'ui-settings-gnutls-label) 'face 'bold)
               "  ")
       (leff-ui-action-button "4"
                              (if ignore-gnutls
                                  (leff-t 'ui-settings-gnutls-disabled)
                                (leff-t 'ui-settings-gnutls-enabled))
                              #'leff-ui--toggle-gnutls
                              (not ignore-gnutls))
       (insert "  "
               (propertize (format "(%s)"
                                   (if gnutls-avail
                                       (leff-t 'ui-settings-gnutls-avail)
                                     (leff-t 'ui-settings-gnutls-unavail)))
                           'face 'shadow)
               "\n")
       (insert leff-ui-indent
               (propertize (leff-t 'ui-settings-backend-label) 'face 'shadow)
               " "
               (propertize (leff-ui--format-backend-info) 'face 'shadow)
               "\n\n"))

     ;; Vault encryption, UUID filenames, hash, and cipher cascade
     (let* ((eff (leff-ui--effective-vault-config))
            (enc-p (plist-get eff :encrypt-p))
            (uuid-p (plist-get eff :obfuscate-names-p))
            (cur-hash (plist-get eff :hash))
            (cur-ciphers (plist-get eff :ciphers))
            (diff-summary (leff-ui--vault-config-diff-summary)))

       ;; Encryption toggle
       (insert leff-ui-indent
               (propertize (leff-t 'ui-settings-encrypt-label) 'face 'bold)
               "  ")
       (leff-ui-action-button nil (leff-t 'ui-settings-encrypt-on)
                              (lambda ()
                                (leff-ui--stage-vault-field :encrypt-p t))
                              enc-p)
       (insert " ")
       (leff-ui-action-button nil (leff-t 'ui-settings-encrypt-off)
                              (lambda ()
                                (leff-ui--stage-vault-field :encrypt-p nil))
                              (not enc-p))
       (insert "\n\n")

       ;; UUID filename obfuscation toggle
       (insert leff-ui-indent
               (propertize (leff-t 'ui-settings-uuid-label) 'face 'bold)
               "  ")
       (leff-ui-action-button nil (leff-t 'ui-settings-uuid-on)
                              (lambda ()
                                (leff-ui--stage-vault-field
                                 :obfuscate-names-p t))
                              uuid-p)
       (insert " ")
       (leff-ui-action-button nil (leff-t 'ui-settings-uuid-off)
                              (lambda ()
                                (leff-ui--stage-vault-field
                                 :obfuscate-names-p nil))
                              (not uuid-p))
       (insert "\n\n")

       ;; Hash algorithm selector
       (insert leff-ui-indent
               (propertize (leff-t 'ui-settings-hash-label) 'face 'bold)
               "\n" leff-ui-indent "  ")
       (if (fboundp 'leff-crypto-list-hashes)
           (dolist (entry (leff-crypto-list-hashes))
             (let* ((sym (leff-ui--algo-symbol entry))
                    (spec (and (fboundp 'leff-crypto-hash-spec)
                               (leff-crypto-hash-spec sym)))
                    (lbl (leff-ui--algo-label sym spec)))
               (leff-ui-action-button nil lbl
                                      (lambda ()
                                        (leff-ui--stage-vault-field :hash sym))
                                      (eq cur-hash sym))
               (insert " ")))
         (insert (propertize (leff-t 'ui-settings-crypto-unavailable)
                             'face 'shadow)))
       (insert "\n\n")

       ;; Cipher / Cascade selector
       (insert leff-ui-indent
               (propertize (leff-t 'ui-settings-ciphers-label) 'face 'bold)
               "  "
               (propertize
                (leff-t 'ui-settings-ciphers-order
                        (mapconcat #'symbol-name cur-ciphers " -> "))
                'face 'font-lock-constant-face)
               "\n" leff-ui-indent "  ")
       (if (fboundp 'leff-crypto-list-ciphers)
           (progn
             (dolist (entry (leff-crypto-list-ciphers))
               (let* ((sym (leff-ui--algo-symbol entry))
                      (spec (and (fboundp 'leff-crypto-cipher-spec)
                                 (leff-crypto-cipher-spec sym)))
                      (pos (cl-position sym cur-ciphers :test #'eq))
                      (base-lbl (leff-ui--algo-label sym spec))
                      (lbl (if pos
                               (format "%d.%s" (1+ pos) base-lbl)
                             base-lbl)))
                 (leff-ui-action-button nil lbl
                                        (lambda ()
                                          (leff-ui--toggle-staged-cipher sym))
                                        (not (null pos)))
                 (insert " ")))
             (leff-ui-action-button nil (leff-t 'ui-settings-ciphers-reset)
                                    #'leff-ui--reset-staged-ciphers))
         (insert (propertize (leff-t 'ui-settings-crypto-unavailable)
                             'face 'shadow)))
       (insert "\n\n")

       ;; Migration bar
       (if diff-summary
           (progn
             (insert leff-ui-indent
                     (propertize (leff-t 'ui-settings-migrate-pending
                                         diff-summary)
                                 'face 'warning)
                     "\n" leff-ui-indent)
             (leff-ui-action-button "5" (leff-t 'ui-settings-migrate-apply)
                                    #'leff-ui--apply-vault-migration t)
             (insert "  ")
             (leff-ui-action-button "6" (leff-t 'ui-settings-migrate-discard)
                                    #'leff-ui--discard-vault-changes)
             (insert "\n\n"))
         (insert leff-ui-indent
                 (propertize (leff-t 'ui-settings-migrate-synced)
                             'face 'success)
                 "\n\n")))

     ;; --------------------------------------------------------------------
     ;; 4. ERP Module Links
     ;; --------------------------------------------------------------------
     (leff-ui-section-header (leff-t 'ui-settings-sec-modules))

     (insert leff-ui-indent
             (propertize (leff-t 'ui-settings-warehouse-link) 'face 'bold)
             "  ")
     (leff-ui-action-button "7"
                            (if leff-warehouse-link-balance-p
                                (leff-t 'ui-settings-on)
                              (leff-t 'ui-settings-off))
                            #'leff-ui--toggle-warehouse-link
                            leff-warehouse-link-balance-p)
     (insert "\n")
     (when leff-ui--return-render
       (insert "\n" leff-ui-indent)
       (leff-ui-action-button "b" (leff-t 'ui-nav-back)
                              #'leff-ui--return-to-previous-view)
       (insert "\n")))
   (append
    (list (cons "1" #'leff-ui--prompt-currency)
          (cons "2" #'leff-ui--cycle-button-scale)
          (cons "3" #'leff-ui--prompt-key-timeout)
          (cons "4" #'leff-ui--toggle-gnutls)
          (cons "5" #'leff-ui--apply-vault-migration)
          (cons "6" #'leff-ui--discard-vault-changes)
          (cons "7" #'leff-ui--toggle-warehouse-link))
    (when leff-ui--return-render
      (list (cons "b" #'leff-ui--return-to-previous-view))))))

;;; Initialization

(leff-ui--apply-platform-face-boxes)
(leff-ui-update-button-scale)
(leff-ui--install-theme-hooks)

(provide 'leff-ui)

;;; leff-ui.el ends here
