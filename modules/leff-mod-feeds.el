;;; leff-mod-feeds.el --- Async API & RSS/Atom feed engine for LEFF -*- lexical-binding: t; -*-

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

;; Universal asynchronous pluggable API and RSS/Atom feed engine for LEFF.
;;
;; Targets GNU Emacs 27.2+ (desktop GUI/TTY and Android) with zero
;; external dependencies and zero hardcoded regional services.
;;
;; Features:
;; - Pluggable provider struct `leff-feed-provider' with `:id', `:name',
;;   `:kind' (`fx-api', `numeric-api', `weather-api', `rss'), `:url',
;;   `:interval-hours' (default 24), `:enabled-p', `:parser' (built-in
;;   parser symbol or declarative JSON/XML key path), and `:options'.
;; - Provider configurations are persisted strictly through `leff-vault'
;;   (`feeds/providers.eld').
;; - Built-in universal parsers:
;;   - RSS 2.0 / Atom 1.0 via `xml-parse-region' and `dom'.
;;   - JSON FX currency rates (e.g. optional ECB/Frankfurter preset)
;;     with automatic exact-precision recording to `ledger/prices.journal'
;;     via `leff-hledger-record-price' and `leff-math'.
;;   - Weather forecast parser (optional Open-Meteo preset with
;;     configurable latitude, longitude, and timezone).
;;   - Declarative JSON and XML path extraction for custom APIs.
;; - Strictly asynchronous fetching via `url-retrieve' with mandatory
;;   `leff-sec-ensure-nsm' enforcement prior to every network request
;;   and rate-limiting cache in `~/leff/cache/<id>.eld'.
;; - Interactive `*LEFF*' interface with tabs for Quotes & Charts
;;   (`leff-charts-line-chart'), RSS Feed (opening articles in `eww'),
;;   and Provider Management (`leff-forms' add/edit forms, force refresh,
;;   and `:feeds-updated' event publication on `leff-bus').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'url)
(require 'url-parse)
(require 'xml)
(require 'dom)
(require 'json)

(require 'leff-i18n)
(require 'leff-math)
(require 'leff-time)
(require 'leff-sec)
(require 'leff-bus)
(require 'leff-vault)
(require 'leff-hledger-writer)
(require 'leff-charts)
(require 'leff-forms)
(require 'leff-ui)

;; Forward declarations for built-in dynamic variables and optional `eww'.
(defvar url-http-end-of-headers)
(defvar url-http-response-status)
(defvar url-request-extra-headers)
(defvar url-automatic-caching)
(defvar url-show-status)
(defvar json-object-type)
(defvar json-array-type)
(defvar json-key-type)
(defvar json-false)
(defvar json-null)

(declare-function eww "eww" (url &optional arg buffer))

;;; Customization

(defgroup leff-mod-feeds nil
  "Asynchronous API and RSS/Atom feed engine settings for LEFF."
  :group 'leff
  :prefix "leff-mod-feeds-")

(defcustom leff-mod-feeds-providers-vault-path "feeds/providers.eld"
  "Logical `leff-vault' path storing configured feed providers."
  :type 'string
  :group 'leff-mod-feeds)

(defcustom leff-mod-feeds-cache-directory
  (expand-file-name "~/leff/cache")
  "Directory storing per-provider network response cache files (`<id>.eld')."
  :type 'directory
  :group 'leff-mod-feeds)

(defcustom leff-mod-feeds-default-interval-hours 24
  "Default minimum refresh interval in hours for feed providers."
  :type 'integer
  :group 'leff-mod-feeds)

(defcustom leff-mod-feeds-max-history-points 60
  "Maximum number of historical data points retained per series in cache."
  :type 'integer
  :group 'leff-mod-feeds)

(defcustom leff-mod-feeds-max-rss-items 40
  "Maximum number of RSS/Atom items retained per feed in cache."
  :type 'integer
  :group 'leff-mod-feeds)

(defcustom leff-mod-feeds-rss-summary-length 180
  "Maximum character length of plain-text summaries shown in the RSS tab."
  :type 'integer
  :group 'leff-mod-feeds)

(defcustom leff-mod-feeds-chart-max-points 14
  "Maximum number of points plotted per `leff-charts-line-chart' view."
  :type 'integer
  :group 'leff-mod-feeds)

(defcustom leff-mod-feeds-fallback-currency "EUR"
  "Neutral reference currency used by FX presets when base currency is unset."
  :type 'string
  :group 'leff-mod-feeds)

;;; Constants & Internal State

(defconst leff-mod-feeds-valid-kinds
  '(fx-api numeric-api weather-api rss)
  "Supported provider kinds.")

(defconst leff-mod-feeds-builtin-parsers
  '(rss-atom fx-json open-meteo json-path xml-path)
  "Supported built-in parser symbols.")

(defconst leff-mod-feeds-cache-version 1
  "Schema version tag for cached `.eld' files.")

(defvar leff-mod-feeds--providers-cache nil
  "In-memory list of `leff-feed-provider' loaded from `leff-vault'.")

(defvar leff-mod-feeds--providers-loaded-p nil
  "Non-nil once providers have been loaded from `leff-vault'.")

(defvar leff-mod-feeds--in-flight (make-hash-table :test 'equal)
  "Hash table of provider IDs currently undergoing an async `url-retrieve'.")

(defvar leff-mod-feeds--active-tab 'quotes
  "Currently active UI tab: `quotes', `rss', or `providers'.")

(defvar leff-mod-feeds--selected-quote-provider nil
  "Provider ID selected in the Quotes & Charts tab, or nil for auto.")

(defvar leff-mod-feeds--selected-quote-series nil
  "Series symbol/name selected in the Quotes & Charts tab, or nil for all.")

(defvar leff-mod-feeds--selected-rss-provider nil
  "Provider ID filter in the RSS Feed tab, or nil for all RSS feeds.")

;;; Internationalization

(leff-i18n-register-dict
 'en
 '((feeds-title                . "Feeds, Quotes & RSS")
   (feeds-tab-quotes           . "Quotes & Charts")
   (feeds-tab-rss              . "RSS Feed")
   (feeds-tab-providers        . "Providers")
   (feeds-btn-update-due       . "Update Due")
   (feeds-btn-force-refresh    . "Force Refresh")
   (feeds-btn-add-provider     . "Add Provider")
   (feeds-btn-edit             . "Edit")
   (feeds-btn-delete           . "Delete")
   (feeds-btn-fetch            . "Fetch Now")
   (feeds-btn-enable           . "Enable")
   (feeds-btn-disable          . "Disable")
   (feeds-btn-open-eww         . "Read in EWW")
   (feeds-btn-clear-cache      . "Clear Cache")
   (feeds-btn-install-preset   . "Add Preset")
   (feeds-btn-all              . "All")
   (feeds-kind-fx-api          . "FX Currency API")
   (feeds-kind-numeric-api     . "Numeric / Market API")
   (feeds-kind-weather-api     . "Weather API")
   (feeds-kind-rss             . "RSS / Atom Feed")
   (feeds-status-enabled       . "ENABLED")
   (feeds-status-disabled      . "DISABLED")
   (feeds-status-updating      . "UPDATING...")
   (feeds-status-fresh         . "Fresh (%s)")
   (feeds-status-stale         . "Due (%s)")
   (feeds-status-never         . "Never fetched")
   (feeds-status-error         . "Error: %s")
   (feeds-age-just-now         . "just now")
   (feeds-age-minutes          . "%dm ago")
   (feeds-age-hours            . "%dh ago")
   (feeds-age-days             . "%dd ago")
   (feeds-sec-quotes           . "Market Quotes, Metrics & Weather")
   (feeds-sec-rss              . "RSS & Atom News Feed")
   (feeds-sec-providers        . "Configured Providers")
   (feeds-sec-presets          . "Optional International Presets")
   (feeds-sec-fx-table         . "Latest Quotes")
   (feeds-sec-weather-summary  . "Weather Forecast")
   (feeds-sec-numeric-table    . "Numeric Series")
   (feeds-empty-quotes         . "No FX, numeric, or weather data cached yet. Add a provider or preset in the Providers tab and run Refresh.")
   (feeds-empty-rss            . "No RSS/Atom articles cached yet. Add an RSS provider in the Providers tab and run Refresh.")
   (feeds-empty-providers      . "No feed providers configured yet. Add a custom provider or install an optional preset below.")
   (feeds-label-provider       . "Provider:")
   (feeds-label-series         . "Series:")
   (feeds-label-filter         . "Source:")
   (feeds-label-interval       . "Interval: %dh")
   (feeds-label-parser         . "Parser: %s")
   (feeds-label-url            . "URL: %s")
   (feeds-label-cache          . "Cache: %s")
   (feeds-label-updated        . "Updated: %s")
   (feeds-label-coords         . "Coords: %s, %s (%s)")
   (feeds-label-temp-stats     . "Min: %s%s  |  Avg: %s%s  |  Max: %s%s")
   (feeds-label-price-note     . "Auto-recorded to ledger/prices.journal")
   (feeds-label-price-warn     . "Price journal sync skipped: %s")
   (feeds-col-series           . "Series")
   (feeds-col-latest           . "Latest")
   (feeds-col-change           . "Change")
   (feeds-col-date             . "Date")
   (feeds-col-unit             . "Unit / Pair")
   (feeds-chart-title-fx       . "%s (%s)")
   (feeds-chart-title-weather  . "%s (%s)")
   (feeds-chart-title-numeric  . "%s")
   (feeds-chart-no-history     . "Collect at least 1 data point to plot a chart.")
   (feeds-msg-fetching         . "Fetching %s asynchronously...")
   (feeds-msg-in-flight        . "Provider %s is already updating.")
   (feeds-msg-cached           . "Provider %s is fresh (next update in %s).")
   (feeds-msg-updated          . "Feed updated: %s")
   (feeds-msg-fetch-failed     . "Feed update failed (%s): %s")
   (feeds-msg-update-all-none  . "No enabled providers are due for refresh (use Force Refresh to override interval).")
   (feeds-msg-update-all-start . "Started async update for %d provider(s).")
   (feeds-msg-provider-saved   . "Provider saved: %s")
   (feeds-msg-provider-deleted . "Provider removed: %s")
   (feeds-msg-preset-installed . "Preset installed: %s")
   (feeds-msg-preset-exists    . "Provider with ID %s already exists.")
   (feeds-msg-cache-cleared    . "Cleared cache for %s.")
   (feeds-msg-opening-eww      . "Opening article in EWW: %s")
   (feeds-confirm-delete       . "Delete provider \"%s\" (%s)? ")
   (feeds-err-invalid-url      . "URL must start with http:// or https://: %s")
   (feeds-err-invalid-id       . "Provider ID must contain letters, digits, '-' or '_'.")
   (feeds-err-invalid-kind     . "Unsupported provider kind: %s")
   (feeds-err-invalid-interval . "Interval must be a positive number of hours.")
   (feeds-err-http-status      . "HTTP error %s")
   (feeds-err-empty-body       . "Empty response body")
   (feeds-err-xml-parse        . "Failed to parse XML/RSS/Atom document")
   (feeds-err-json-parse       . "Failed to parse JSON document: %s")
   (feeds-err-no-data          . "Parser extracted no usable data")
   (feeds-err-vault-save       . "Could not save providers to vault: %s")
   (feeds-err-no-link          . "Article has no valid HTTP/HTTPS link.")
   (feeds-form-title-new       . "Add Feed / API Provider")
   (feeds-form-title-edit      . "Edit Provider: %s")
   (feeds-form-desc            . "Configure an external RSS/Atom feed or JSON/XML API provider. Requests are asynchronous, checked by NSM, and cached locally.")
   (feeds-field-id             . "Provider ID")
   (feeds-field-id-hint        . "Slug like fx-ecb or my-rss")
   (feeds-field-name           . "Display Name")
   (feeds-field-kind           . "Provider Kind")
   (feeds-field-url            . "Endpoint URL")
   (feeds-field-url-hint       . "Supports ${base}, ${symbols}, ${latitude}, ${longitude}, ${timezone}")
   (feeds-field-interval       . "Interval (hours)")
   (feeds-field-enabled        . "Enabled")
   (feeds-field-parser         . "Parser / Path")
   (feeds-field-parser-hint    . "rss-atom, fx-json, open-meteo, json-path, xml-path, or path like data.rates.USD")
   (feeds-field-base-currency  . "Base Currency (FX)")
   (feeds-field-symbols        . "Symbols (CSV)")
   (feeds-field-record-prices  . "Record to prices.journal")
   (feeds-field-invert-rates   . "Invert FX Rates (1/rate)")
   (feeds-field-latitude       . "Latitude (Weather)")
   (feeds-field-longitude      . "Longitude (Weather)")
   (feeds-field-timezone       . "Timezone (Weather)")
   (feeds-field-series-name    . "Series Name (Numeric)")
   (feeds-field-unit           . "Unit Label")
   (feeds-opt-yes              . "Yes")
   (feeds-opt-no               . "No")
   (feeds-preset-fx-name       . "ECB / Frankfurter FX")
   (feeds-preset-fx-desc       . "Open ECB reference exchange rates (JSON) with automatic prices.journal recording.")
   (feeds-preset-weather-name  . "Open-Meteo Forecast")
   (feeds-preset-weather-desc  . "Open hourly weather forecast (configure your latitude, longitude, and timezone after adding).")
   (feeds-preset-rss-name      . "Emacs Life Planet (Atom)")
   (feeds-preset-rss-desc      . "International Emacs community Atom feed opened directly in EWW.")
   (feeds-help-body            . "Feeds & APIs is an asynchronous, NSM-protected data engine. Configure any international FX JSON API, numeric JSON/XML endpoint, Open-Meteo weather coordinates, or RSS/Atom feed. Responses are cached under ~/leff/cache/<id>.eld and never re-fetched more often than the provider's interval unless you click Force Refresh. FX quotes can automatically record exact leff-math rates into ledger/prices.journal.")))

(leff-i18n-register-dict
 'ru
 '((feeds-title                . "Ленты, котировки и RSS")
   (feeds-tab-quotes           . "Котировки и графики")
   (feeds-tab-rss              . "Лента RSS")
   (feeds-tab-providers        . "Провайдеры")
   (feeds-btn-update-due       . "Обновить устаревшие")
   (feeds-btn-force-refresh    . "Принудительно обновить")
   (feeds-btn-add-provider     . "Добавить провайдера")
   (feeds-btn-edit             . "Изменить")
   (feeds-btn-delete           . "Удалить")
   (feeds-btn-fetch            . "Обновить")
   (feeds-btn-enable           . "Включить")
   (feeds-btn-disable          . "Отключить")
   (feeds-btn-open-eww         . "Открыть в EWW")
   (feeds-btn-clear-cache      . "Сбросить кэш")
   (feeds-btn-install-preset   . "Добавить пресет")
   (feeds-btn-all              . "Все")
   (feeds-kind-fx-api          . "API курсов валют")
   (feeds-kind-numeric-api     . "Числовой / рыночный API")
   (feeds-kind-weather-api     . "API погоды")
   (feeds-kind-rss             . "Лента RSS / Atom")
   (feeds-status-enabled       . "ВКЛЮЧЁН")
   (feeds-status-disabled      . "ОТКЛЮЧЁН")
   (feeds-status-updating      . "ОБНОВЛЕНИЕ...")
   (feeds-status-fresh         . "Актуален (%s)")
   (feeds-status-stale         . "Устарел (%s)")
   (feeds-status-never         . "Не загружался")
   (feeds-status-error         . "Ошибка: %s")
   (feeds-age-just-now         . "только что")
   (feeds-age-minutes          . "%d мин назад")
   (feeds-age-hours            . "%d ч назад")
   (feeds-age-days             . "%d дн назад")
   (feeds-sec-quotes           . "Котировки, метрики и погода")
   (feeds-sec-rss              . "Новостная лента RSS и Atom")
   (feeds-sec-providers        . "Настроенные провайдеры")
   (feeds-sec-presets          . "Необязательные международные пресеты")
   (feeds-sec-fx-table         . "Актуальные котировки")
   (feeds-sec-weather-summary  . "Прогноз погоды")
   (feeds-sec-numeric-table    . "Числовые ряды")
   (feeds-empty-quotes         . "Нет кэшированных котировок, метрик или прогноза погоды. Добавьте провайдера или пресет во вкладке «Провайдеры» и нажмите «Обновить».")
   (feeds-empty-rss            . "Нет кэшированных статей RSS/Atom. Добавьте RSS-провайдера во вкладке «Провайдеры» и нажмите «Обновить».")
   (feeds-empty-providers      . "Провайдеры пока не настроены. Добавьте собственный API/RSS или выберите необязательный пресет ниже.")
   (feeds-label-provider       . "Провайдер:")
   (feeds-label-series         . "Ряд:")
   (feeds-label-filter         . "Источник:")
   (feeds-label-interval       . "Интервал: %d ч")
   (feeds-label-parser         . "Парсер: %s")
   (feeds-label-url            . "URL: %s")
   (feeds-label-cache          . "Кэш: %s")
   (feeds-label-updated        . "Обновлено: %s")
   (feeds-label-coords         . "Координаты: %s, %s (%s)")
   (feeds-label-temp-stats     . "Мин: %s%s  |  Средн: %s%s  |  Макс: %s%s")
   (feeds-label-price-note     . "Автозапись в ledger/prices.journal")
   (feeds-label-price-warn     . "Запись в prices.journal пропущена: %s")
   (feeds-col-series           . "Инструмент")
   (feeds-col-latest           . "Значение")
   (feeds-col-change           . "Изменение")
   (feeds-col-date             . "Дата")
   (feeds-col-unit             . "Единица / Пара")
   (feeds-chart-title-fx       . "%s (%s)")
   (feeds-chart-title-weather  . "%s (%s)")
   (feeds-chart-title-numeric  . "%s")
   (feeds-chart-no-history     . "Для построения графика нужна хотя бы 1 точка данных.")
   (feeds-msg-fetching         . "Асинхронная загрузка %s...")
   (feeds-msg-in-flight        . "Провайдер %s уже обновляется.")
   (feeds-msg-cached           . "Кэш провайдера %s актуален (следующее обновление через %s).")
   (feeds-msg-updated          . "Источник обновлён: %s")
   (feeds-msg-fetch-failed     . "Ошибка обновления (%s): %s")
   (feeds-msg-update-all-none  . "Нет включённых провайдеров, требующих обновления (используйте принудительное обновление).")
   (feeds-msg-update-all-start . "Запущено асинхронное обновление (%d провайдер(ов)).")
   (feeds-msg-provider-saved   . "Провайдер сохранён: %s")
   (feeds-msg-provider-deleted . "Провайдер удалён: %s")
   (feeds-msg-preset-installed . "Пресет добавлен: %s")
   (feeds-msg-preset-exists    . "Провайдер с ID %s уже существует.")
   (feeds-msg-cache-cleared    . "Кэш очищен для %s.")
   (feeds-msg-opening-eww      . "Открытие статьи в EWW: %s")
   (feeds-confirm-delete       . "Удалить провайдера «%s» (%s)? ")
   (feeds-err-invalid-url      . "URL должен начинаться с http:// или https://: %s")
   (feeds-err-invalid-id       . "ID провайдера может содержать только латинские буквы, цифры, '-' и '_'.")
   (feeds-err-invalid-kind     . "Неподдерживаемый тип провайдера: %s")
   (feeds-err-invalid-interval . "Интервал должен быть положительным числом часов.")
   (feeds-err-http-status      . "Ошибка HTTP %s")
   (feeds-err-empty-body       . "Пустой ответ сервера")
   (feeds-err-xml-parse        . "Не удалось разобрать XML/RSS/Atom-документ")
   (feeds-err-json-parse       . "Не удалось разобрать JSON: %s")
   (feeds-err-no-data          . "Парсер не извлёк пригодных данных")
   (feeds-err-vault-save       . "Не удалось сохранить провайдеров в сейф: %s")
   (feeds-err-no-link          . "У статьи отсутствует корректная HTTP/HTTPS-ссылка.")
   (feeds-form-title-new       . "Добавить провайдера API / RSS")
   (feeds-form-title-edit      . "Редактировать провайдера: %s")
   (feeds-form-desc            . "Настройте внешний источник RSS/Atom или JSON/XML API. Запросы выполняются асинхронно с проверкой NSM и локальным кэшированием.")
   (feeds-field-id             . "ID провайдера")
   (feeds-field-id-hint        . "Латинский идентификатор, например fx-ecb или my-rss")
   (feeds-field-name           . "Название")
   (feeds-field-kind           . "Тип провайдера")
   (feeds-field-url            . "URL источника")
   (feeds-field-url-hint       . "Поддерживает ${base}, ${symbols}, ${latitude}, ${longitude}, ${timezone}")
   (feeds-field-interval       . "Интервал (часов)")
   (feeds-field-enabled        . "Включён")
   (feeds-field-parser         . "Парсер / Путь")
   (feeds-field-parser-hint    . "rss-atom, fx-json, open-meteo, json-path, xml-path или путь вида data.rates.USD")
   (feeds-field-base-currency  . "Базовая валюта (FX)")
   (feeds-field-symbols        . "Валюты / тикеры (через запятую)")
   (feeds-field-record-prices  . "Записывать в prices.journal")
   (feeds-field-invert-rates   . "Обращать курс (1/курс)")
   (feeds-field-latitude       . "Широта (погода)")
   (feeds-field-longitude      . "Долгота (погода)")
   (feeds-field-timezone       . "Часовой пояс (погода)")
   (feeds-field-series-name    . "Название ряда (числовой API)")
   (feeds-field-unit           . "Единица измерения")
   (feeds-opt-yes              . "Да")
   (feeds-opt-no               . "Нет")
   (feeds-preset-fx-name       . "ECB / Frankfurter FX")
   (feeds-preset-fx-desc       . "Открытые справочные курсы валют ЕЦБ (JSON) с автозаписью в ledger/prices.journal.")
   (feeds-preset-weather-name  . "Прогноз Open-Meteo")
   (feeds-preset-weather-desc  . "Открытый почасовой прогноз погоды (после добавления задайте свои широту, долготу и часовой пояс).")
   (feeds-preset-rss-name      . "Emacs Life Planet (Atom)")
   (feeds-preset-rss-desc      . "Международная лента сообщества Emacs в формате Atom с чтением в EWW.")
   (feeds-help-body            . "Раздел «Ленты и котировки» — асинхронный движок внешних API и RSS/Atom с защитой NSM. Подключайте любые международные JSON-курсы валют, числовые JSON/XML API, координаты Open-Meteo или RSS/Atom-ленты. Ответы кэшируются в ~/leff/cache/<id>.eld и не запрашиваются чаще заданного интервала без принудительного обновления. Курсы валют могут автоматически записываться в ledger/prices.journal через точную математику leff-math.")))

;;; Provider Data Structure & Presets

(cl-defstruct (leff-feed-provider
               (:constructor leff-feed-provider-create)
               (:copier leff-feed-provider-copy))
  "Specification of a pluggable external API or RSS/Atom feed provider."
  (id nil)
  (name "")
  (kind 'rss)
  (url "")
  (interval-hours 24)
  (enabled-p t)
  (parser 'rss-atom)
  (options nil))

(defun leff-mod-feeds--sanitize-id (raw)
  "Normalize RAW into a safe ASCII slug containing only `[A-Za-z0-9_-]'."
  (let* ((str (cond
               ((symbolp raw) (symbol-name raw))
               ((stringp raw) raw)
               (t "")))
         (clean (replace-regexp-in-string "[^A-Za-z0-9_-]+" "-" (string-trim str)))
         (trimmed (replace-regexp-in-string "\\`-+\\|-+\\'" "" clean)))
    (downcase trimmed)))

(defun leff-mod-feeds--valid-url-p (url)
  "Return non-nil if URL is a non-empty HTTP or HTTPS URL string."
  (and (stringp url)
       (let ((trimmed (string-trim url)))
         (and (not (string-empty-p trimmed))
              (string-match-p "\\`https?://[^ \t\n\r]+" trimmed)
              t))))

(defun leff-mod-feeds--normalize-kind (kind)
  "Normalize KIND into a symbol from `leff-mod-feeds-valid-kinds'."
  (let ((sym (cond
              ((symbolp kind) kind)
              ((stringp kind) (intern (string-trim kind)))
              (t nil))))
    (unless (memq sym leff-mod-feeds-valid-kinds)
      (user-error "%s" (leff-t 'feeds-err-invalid-kind kind)))
    sym))

(defun leff-mod-feeds--normalize-interval (val)
  "Normalize interval VAL into a positive integer number of hours."
  (let ((n (cond
            ((integerp val) val)
            ((numberp val) (truncate val))
            ((leff-math-number-p val)
             (string-to-number (leff-math-format (leff-math-round val 0) 0)))
            ((and (stringp val) (not (string-empty-p (string-trim val))))
             (let ((parsed (leff-math-parse (string-trim val) t)))
               (if parsed
                   (string-to-number
                    (leff-math-format (leff-math-round parsed 0) 0))
                 0)))
            (t leff-mod-feeds-default-interval-hours))))
    (if (and (integerp n) (> n 0))
        n
      leff-mod-feeds-default-interval-hours)))

(defun leff-mod-feeds--default-parser-for-kind (kind)
  "Return the default built-in parser symbol for provider KIND."
  (cond
   ((eq kind 'fx-api) 'fx-json)
   ((eq kind 'weather-api) 'open-meteo)
   ((eq kind 'numeric-api) 'json-path)
   (t 'rss-atom)))

(defun leff-mod-feeds--parse-parser-spec (raw kind)
  "Convert RAW parser specification into a symbol or declarative path spec.
KIND is used to choose a default parser when RAW is empty."
  (cond
   ((null raw)
    (leff-mod-feeds--default-parser-for-kind kind))
   ((symbolp raw)
    raw)
   ((listp raw)
    raw)
   ((stringp raw)
    (let ((trimmed (string-trim raw)))
      (cond
       ((string-empty-p trimmed)
        (leff-mod-feeds--default-parser-for-kind kind))
       ((member trimmed '("rss-atom" "fx-json" "open-meteo" "json-path" "xml-path"))
        (intern trimmed))
       ((string-prefix-p "xml:" trimmed)
        (let* ((rest (string-trim (substring trimmed 4)))
               (parts (split-string rest "[/.]" t)))
          (list :format 'xml :path (mapcar #'intern parts))))
       ((string-prefix-p "json:" trimmed)
        (let* ((rest (string-trim (substring trimmed 5)))
               (parts (split-string rest "\\." t)))
          (list :format 'json
                :path (mapcar (lambda (seg)
                                (if (string-match-p "\\`[0-9]+\\'" seg)
                                    (string-to-number seg)
                                  seg))
                              parts))))
       ((string-match-p "[/.]" trimmed)
        (let ((parts (split-string trimmed "[/.]" t)))
          (list :format 'json
                :path (mapcar (lambda (seg)
                                (if (string-match-p "\\`[0-9]+\\'" seg)
                                    (string-to-number seg)
                                  seg))
                              parts))))
       (t
        (list :format 'json :path (list trimmed))))))
   (t
    (leff-mod-feeds--default-parser-for-kind kind))))

(defun leff-mod-feeds--format-parser-spec (parser)
  "Format PARSER symbol or declarative spec as a readable string."
  (cond
   ((symbolp parser) (symbol-name parser))
   ((and (listp parser) (keywordp (car parser)))
    (let ((fmt (or (plist-get parser :format) 'json))
          (path (plist-get parser :path)))
      (if path
          (format "%s:%s"
                  (symbol-name fmt)
                  (mapconcat (lambda (x) (format "%s" x)) path "."))
        (format "%S" parser))))
   ((listp parser)
    (mapconcat (lambda (x) (format "%s" x)) parser "."))
   (t (format "%s" parser))))

(defun leff-mod-feeds--ensure-provider (obj)
  "Coerce OBJ (a `leff-feed-provider' struct or plist) into a provider struct."
  (cond
   ((leff-feed-provider-p obj) obj)
   ((and (listp obj) (keywordp (car obj)))
    (let* ((kind (leff-mod-feeds--normalize-kind (or (plist-get obj :kind) 'rss)))
           (id (leff-mod-feeds--sanitize-id (plist-get obj :id)))
           (enabled (if (plist-member obj :enabled-p)
                        (and (plist-get obj :enabled-p) t)
                      t)))
      (leff-feed-provider-create
       :id id
       :name (or (plist-get obj :name) id)
       :kind kind
       :url (string-trim (or (plist-get obj :url) ""))
       :interval-hours (leff-mod-feeds--normalize-interval
                        (plist-get obj :interval-hours))
       :enabled-p enabled
       :parser (leff-mod-feeds--parse-parser-spec (plist-get obj :parser) kind)
       :options (plist-get obj :options))))
   (t
    (error "Invalid feed provider object: %S" obj))))

(defun leff-mod-feeds--provider-to-plist (provider)
  "Serialize `leff-feed-provider' PROVIDER into a portable plist."
  (let ((p (leff-mod-feeds--ensure-provider provider)))
    (list :id (leff-feed-provider-id p)
          :name (leff-feed-provider-name p)
          :kind (leff-feed-provider-kind p)
          :url (leff-feed-provider-url p)
          :interval-hours (leff-feed-provider-interval-hours p)
          :enabled-p (and (leff-feed-provider-enabled-p p) t)
          :parser (leff-feed-provider-parser p)
          :options (leff-feed-provider-options p))))

(defun leff-mod-feeds-presets ()
  "Return the list of optional international example feed presets.
Each entry is a plist with `:provider' (`leff-feed-provider') and
`:description-key' (localization key)."
  (list
   (list
    :provider
    (leff-feed-provider-create
     :id "ecb-frankfurter-fx"
     :name (leff-t 'feeds-preset-fx-name)
     :kind 'fx-api
     :url "https://api.frankfurter.app/latest?from=${base}"
     :interval-hours 24
     :enabled-p t
     :parser 'fx-json
     :options (list :base-currency ""
                    :symbols '("USD" "EUR" "GBP" "CHF" "JPY")
                    :record-prices-p t
                    :invert-p t))
    :description-key 'feeds-preset-fx-desc)
   (list
    :provider
    (leff-feed-provider-create
     :id "open-meteo-weather"
     :name (leff-t 'feeds-preset-weather-name)
     :kind 'weather-api
     :url (concat "https://api.open-meteo.com/v1/forecast"
                  "?latitude=${latitude}&longitude=${longitude}"
                  "&hourly=temperature_2m,precipitation_probability"
                  "&forecast_days=${forecast_days}&timezone=${timezone}")
     :interval-hours 6
     :enabled-p t
     :parser 'open-meteo
     :options (list :latitude "0.0"
                    :longitude "0.0"
                    :timezone "auto"
                    :forecast-days 1
                    :sample-step 3
                    :unit "C"))
    :description-key 'feeds-preset-weather-desc)
   (list
    :provider
    (leff-feed-provider-create
     :id "emacs-planet-atom"
     :name (leff-t 'feeds-preset-rss-name)
     :kind 'rss
     :url "https://planet.emacslife.org/atom.xml"
     :interval-hours 12
     :enabled-p t
     :parser 'rss-atom
     :options nil)
    :description-key 'feeds-preset-rss-desc)))

;;; Vault Persistence for Provider Configuration

(defun leff-mod-feeds--safe-read-lisp (text)
  "Safely read a single Emacs Lisp expression from TEXT without eval."
  (when (and (stringp text) (not (string-empty-p (string-trim text))))
    (condition-case nil
        (let ((read-circle nil))
          (car (read-from-string text)))
      (error nil))))

(defun leff-mod-feeds--on-vault-locked (&rest _args)
  "Clear in-memory provider definitions when the LEFF vault locks."
  (setq leff-mod-feeds--providers-cache nil
        leff-mod-feeds--providers-loaded-p nil))

(leff-bus-subscribe :vault-locked #'leff-mod-feeds--on-vault-locked)

(defun leff-mod-feeds-load-providers (&optional force)
  "Load configured `leff-feed-provider' list strictly via `leff-vault'.
When FORCE is nil and providers were already loaded, returns the cached list."
  (if (and leff-mod-feeds--providers-loaded-p (not force))
      leff-mod-feeds--providers-cache
    (let ((loaded nil))
      (condition-case nil
          (when (leff-vault-exists-p leff-mod-feeds-providers-vault-path)
            (let* ((raw (leff-vault-read-string
                         leff-mod-feeds-providers-vault-path))
                   (data (leff-mod-feeds--safe-read-lisp raw))
                   (entries (cond
                             ((and (listp data) (plist-member data :providers))
                              (plist-get data :providers))
                             ((listp data) data)
                             (t nil))))
              (dolist (entry entries)
                (condition-case nil
                    (push (leff-mod-feeds--ensure-provider entry) loaded)
                  (error nil)))
              (setq loaded (nreverse loaded))))
        (error
         (setq loaded leff-mod-feeds--providers-cache)))
      (setq leff-mod-feeds--providers-cache loaded
            leff-mod-feeds--providers-loaded-p t)
      loaded)))

(defun leff-mod-feeds-save-providers (providers)
  "Persist PROVIDERS list strictly through `leff-vault'.
Returns the normalized list of `leff-feed-provider' structs."
  (let* ((normalized (mapcar #'leff-mod-feeds--ensure-provider providers))
         (payload (list :version 1
                        :providers (mapcar #'leff-mod-feeds--provider-to-plist
                                           normalized)))
         (serialized (with-temp-buffer
                       (let ((print-length nil)
                             (print-level nil))
                         (prin1 payload (current-buffer)))
                       (insert "\n")
                       (buffer-string))))
    (condition-case err
        (progn
          (leff-vault-write-string leff-mod-feeds-providers-vault-path
                                   serialized)
          (setq leff-mod-feeds--providers-cache normalized
                leff-mod-feeds--providers-loaded-p t)
          normalized)
      (error
       (user-error "%s" (leff-t 'feeds-err-vault-save
                                (error-message-string err)))))))

(defun leff-mod-feeds-list-providers (&optional kind only-enabled)
  "Return configured providers, optionally filtered by KIND and ONLY-ENABLED."
  (let ((all (leff-mod-feeds-load-providers)))
    (seq-filter
     (lambda (p)
       (and (or (null kind) (eq (leff-feed-provider-kind p) kind))
            (or (null only-enabled) (leff-feed-provider-enabled-p p))))
     all)))

(defun leff-mod-feeds-get-provider (provider-id)
  "Return the `leff-feed-provider' with ID matching PROVIDER-ID, or nil."
  (let ((target (leff-mod-feeds--sanitize-id provider-id)))
    (seq-find (lambda (p) (string= (leff-feed-provider-id p) target))
              (leff-mod-feeds-load-providers))))

(defun leff-mod-feeds-upsert-provider (provider)
  "Insert or update PROVIDER in `leff-vault' and return it."
  (let* ((p (leff-mod-feeds--ensure-provider provider))
         (id (leff-feed-provider-id p)))
    (when (string-empty-p id)
      (user-error "%s" (leff-t 'feeds-err-invalid-id)))
    (unless (leff-mod-feeds--valid-url-p (leff-feed-provider-url p))
      (user-error "%s" (leff-t 'feeds-err-invalid-url
                               (leff-feed-provider-url p))))
    (let* ((existing (leff-mod-feeds-load-providers))
           (replaced nil)
           (updated
            (mapcar (lambda (item)
                      (if (string= (leff-feed-provider-id item) id)
                          (progn (setq replaced t) p)
                        item))
                    existing)))
      (unless replaced
        (setq updated (append updated (list p))))
      (leff-mod-feeds-save-providers updated)
      p)))

(defun leff-mod-feeds-delete-provider (provider-id)
  "Remove provider with PROVIDER-ID from `leff-vault'."
  (let* ((target (leff-mod-feeds--sanitize-id provider-id))
         (existing (leff-mod-feeds-load-providers))
         (remaining (seq-remove
                     (lambda (p) (string= (leff-feed-provider-id p) target))
                     existing)))
    (leff-mod-feeds-save-providers remaining)
    (leff-mod-feeds-clear-cache target)
    target))

(defun leff-mod-feeds-toggle-provider (provider-id)
  "Toggle `:enabled-p' for provider PROVIDER-ID and persist via `leff-vault'."
  (let ((p (leff-mod-feeds-get-provider provider-id)))
    (when p
      (let ((copy (leff-feed-provider-copy p)))
        (setf (leff-feed-provider-enabled-p copy)
              (not (leff-feed-provider-enabled-p copy)))
        (leff-mod-feeds-upsert-provider copy)))))

(defun leff-mod-feeds-install-preset (preset-id)
  "Install optional example preset matching PRESET-ID if not already present."
  (let* ((entry (seq-find
                 (lambda (it)
                   (string= (leff-feed-provider-id (plist-get it :provider))
                            preset-id))
                 (leff-mod-feeds-presets)))
         (prov (and entry (plist-get entry :provider))))
    (when prov
      (if (leff-mod-feeds-get-provider (leff-feed-provider-id prov))
          (progn
            (message "%s" (leff-t 'feeds-msg-preset-exists
                                  (leff-feed-provider-id prov)))
            nil)
        (leff-mod-feeds-upsert-provider (leff-feed-provider-copy prov))
        (message "%s" (leff-t 'feeds-msg-preset-installed
                              (leff-feed-provider-name prov)))
        prov))))

;;; Local Disk Cache (`~/leff/cache/<id>.eld')

(defun leff-mod-feeds--ensure-cache-dir ()
  "Ensure `leff-mod-feeds-cache-directory' exists with private directory modes."
  (unless (file-directory-p leff-mod-feeds-cache-directory)
    (make-directory leff-mod-feeds-cache-directory t)
    (condition-case nil
        (set-file-modes leff-mod-feeds-cache-directory #o700)
      (error nil)))
  leff-mod-feeds-cache-directory)

(defun leff-mod-feeds-cache-path (provider-id)
  "Return the absolute cache `.eld' file path for PROVIDER-ID."
  (let ((safe-id (leff-mod-feeds--sanitize-id provider-id)))
    (when (string-empty-p safe-id)
      (error "%s" (leff-t 'feeds-err-invalid-id)))
    (expand-file-name (concat safe-id ".eld")
                      leff-mod-feeds-cache-directory)))

(defun leff-mod-feeds-read-cache (provider-id)
  "Read and return the cached plist for PROVIDER-ID, or nil if absent."
  (let ((path (leff-mod-feeds-cache-path provider-id)))
    (when (file-readable-p path)
      (condition-case nil
          (with-temp-buffer
            (insert-file-contents path)
            (leff-mod-feeds--safe-read-lisp (buffer-string)))
        (error nil)))))

(defun leff-mod-feeds-write-cache (provider-id cache-plist)
  "Atomically write CACHE-PLIST to `~/leff/cache/<id>.eld'."
  (leff-mod-feeds--ensure-cache-dir)
  (let* ((path (leff-mod-feeds-cache-path provider-id))
         (tmp (concat path ".tmp")))
    (with-temp-file tmp
      (let ((print-length nil)
            (print-level nil))
        (prin1 cache-plist (current-buffer)))
      (insert "\n"))
    (condition-case nil
        (set-file-modes tmp #o600)
      (error nil))
    (rename-file tmp path t)
    path))

(defun leff-mod-feeds-clear-cache (provider-id)
  "Delete the local cache file for PROVIDER-ID if it exists."
  (let ((path (leff-mod-feeds-cache-path provider-id)))
    (when (file-exists-p path)
      (delete-file path)
      t)))

(defun leff-mod-feeds--now-seconds ()
  "Return current Unix timestamp as an integer number of seconds."
  (truncate (float-time)))

(defun leff-mod-feeds-cache-remaining-seconds (provider &optional cache now-secs)
  "Return seconds remaining before PROVIDER may be fetched again, or 0."
  (let* ((p (leff-mod-feeds--ensure-provider provider))
         (c (or cache (leff-mod-feeds-read-cache (leff-feed-provider-id p))))
         (now (or now-secs (leff-mod-feeds--now-seconds)))
         (fetched-at (and (listp c) (plist-get c :fetched-at)))
         (status (and (listp c) (plist-get c :status)))
         (interval-secs (* (leff-mod-feeds--normalize-interval
                            (leff-feed-provider-interval-hours p))
                           3600)))
    (if (and (eq status 'ok) (integerp fetched-at))
        (max 0 (- (+ fetched-at interval-secs) now))
      0)))

(defun leff-mod-feeds-cache-fresh-p (provider &optional cache now-secs)
  "Return non-nil if PROVIDER has a fresh cache entry within `:interval-hours'."
  (> (leff-mod-feeds-cache-remaining-seconds provider cache now-secs) 0))

(defun leff-mod-feeds--format-duration (seconds)
  "Format positive SECONDS into a compact localized duration string."
  (let ((s (max 0 (truncate seconds))))
    (cond
     ((< s 60) (leff-t 'feeds-age-just-now))
     ((< s 3600) (leff-t 'feeds-age-minutes (max 1 (/ s 60))))
     ((< s 86400) (leff-t 'feeds-age-hours (max 1 (/ s 3600))))
     (t (leff-t 'feeds-age-days (max 1 (/ s 86400)))))))

(defun leff-mod-feeds--format-age (fetched-at)
  "Format elapsed time since integer Unix timestamp FETCHED-AT."
  (if (integerp fetched-at)
      (leff-mod-feeds--format-duration
       (max 0 (- (leff-mod-feeds--now-seconds) fetched-at)))
    (leff-t 'feeds-status-never)))

;;; URL Template Resolution

(defun leff-mod-feeds--effective-base-currency (options)
  "Determine active FX base currency from OPTIONS, settings, or fallback."
  (let ((opt-base (and (listp options) (plist-get options :base-currency)))
        (ui-base (leff-ui-get-setting :currency "")))
    (cond
     ((and (stringp opt-base) (not (string-empty-p (string-trim opt-base))))
      (upcase (string-trim opt-base)))
     ((and (stringp ui-base) (not (string-empty-p (string-trim ui-base))))
      (upcase (string-trim ui-base)))
     (t
      (upcase leff-mod-feeds-fallback-currency)))))

(defun leff-mod-feeds-resolve-url (provider)
  "Resolve `${...}' placeholders in PROVIDER's `:url' using `:options'."
  (let* ((p (leff-mod-feeds--ensure-provider provider))
         (raw-url (leff-feed-provider-url p))
         (opts (leff-feed-provider-options p))
         (base (leff-mod-feeds--effective-base-currency opts))
         (syms (plist-get opts :symbols))
         (syms-str (cond
                    ((listp syms) (string-join (mapcar #'string-trim syms) ","))
                    ((stringp syms) (string-trim syms))
                    (t "")))
         (lat (format "%s" (or (plist-get opts :latitude) "0.0")))
         (lon (format "%s" (or (plist-get opts :longitude) "0.0")))
         (tz (format "%s" (or (plist-get opts :timezone) "UTC")))
         (days (format "%s" (or (plist-get opts :forecast-days) 1))))
    (replace-regexp-in-string
     "\\${\\([A-Za-z0-9_-]+\\)}"
     (lambda (match)
       (let* ((key (match-string 1 match))
              (val (cond
                    ((string= key "base") base)
                    ((string= key "symbols") syms-str)
                    ((string= key "latitude") lat)
                    ((string= key "longitude") lon)
                    ((string= key "timezone") tz)
                    ((string= key "forecast_days") days)
                    (t
                     (let ((kw (intern (concat ":" key))))
                       (format "%s" (or (plist-get opts kw) "")))))))
         (url-hexify-string val)))
     raw-url t t)))

;;; HTML, Date & DOM Parsing Utilities

(defun leff-mod-feeds--decode-html-entities (text)
  "Decode common XML/HTML entities in TEXT."
  (if (not (stringp text))
      ""
    (let ((s text))
      (setq s (replace-regexp-in-string
               "&#x\\([0-9A-Fa-f]+\\);"
               (lambda (m)
                 (let ((code (string-to-number (match-string 1 m) 16)))
                   (if (and (> code 0) (<= code #x10FFFF))
                       (char-to-string code)
                     "")))
               s t t))
      (setq s (replace-regexp-in-string
               "&#\\([0-9]+\\);"
               (lambda (m)
                 (let ((code (string-to-number (match-string 1 m) 10)))
                   (if (and (> code 0) (<= code #x10FFFF))
                       (char-to-string code)
                     "")))
               s t t))
      (setq s (replace-regexp-in-string "&nbsp;" " " s t t))
      (setq s (replace-regexp-in-string "&quot;" "\"" s t t))
      (setq s (replace-regexp-in-string "&apos;" "'" s t t))
      (setq s (replace-regexp-in-string "&lt;" "<" s t t))
      (setq s (replace-regexp-in-string "&gt;" ">" s t t))
      (setq s (replace-regexp-in-string "&amp;" "&" s t t))
      s)))

(defun leff-mod-feeds--strip-html (text &optional max-len)
  "Strip HTML tags and normalize whitespace in TEXT, truncating to MAX-LEN."
  (let ((s (or text "")))
    (setq s (replace-regexp-in-string
             "<script[^>]*>\\(?:.\\|\n\\)*?</script>" " " s))
    (setq s (replace-regexp-in-string
             "<style[^>]*>\\(?:.\\|\n\\)*?</style>" " " s))
    (setq s (replace-regexp-in-string "<[^>]+>" " " s))
    (setq s (leff-mod-feeds--decode-html-entities s))
    (setq s (string-trim (replace-regexp-in-string "[ \t\n\r]+" " " s)))
    (if (and max-len (> (length s) max-len))
        (concat (substring s 0 (max 0 (- max-len 3))) "...")
      s)))

(defun leff-mod-feeds--normalize-date-iso (raw &optional fallback-today)
  "Normalize date string RAW into ISO `YYYY-MM-DD' when possible.
If parsing fails and FALLBACK-TODAY is non-nil, return `leff-time-today-iso'."
  (let ((trimmed (if (stringp raw) (string-trim raw) "")))
    (cond
     ((string-match "\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)" trimmed)
      (let ((candidate (match-string 1 trimmed)))
        (if (leff-time-valid-date-p candidate)
            candidate
          (if fallback-today (leff-time-today-iso) trimmed))))
     ((not (string-empty-p trimmed))
      (or (condition-case nil
              (let ((tm (date-to-time trimmed)))
                (format-time-string "%Y-%m-%d" tm))
            (error nil))
          (if fallback-today (leff-time-today-iso) trimmed)))
     (fallback-today
      (leff-time-today-iso))
     (t ""))))

(defun leff-mod-feeds--dom-local-name (tag)
  "Return lowercase local XML tag name for symbol or string TAG."
  (let* ((s (cond
             ((symbolp tag) (symbol-name tag))
             ((stringp tag) tag)
             (t "")))
         (colon (string-match ":" s)))
    (downcase (if colon (substring s (1+ colon)) s))))

(defun leff-mod-feeds--dom-text (node)
  "Recursively collect plain text inside DOM NODE."
  (cond
   ((null node) "")
   ((stringp node) node)
   ((consp node)
    (mapconcat #'leff-mod-feeds--dom-text (dom-children node) ""))
   (t "")))

(defun leff-mod-feeds--dom-find-by-local-name (node local-name)
  "Return list of descendant DOM nodes matching lowercase LOCAL-NAME."
  (let ((target (downcase local-name))
        (acc nil))
    (cl-labels ((walk (n)
                  (when (and (consp n) (symbolp (car n)))
                    (when (string= (leff-mod-feeds--dom-local-name (dom-tag n))
                                   target)
                      (push n acc))
                    (dolist (child (dom-children n))
                      (walk child)))))
      (walk node))
    (nreverse acc)))

(defun leff-mod-feeds--dom-child-by-local-name (node local-name)
  "Return first direct child element of DOM NODE matching LOCAL-NAME."
  (let ((target (downcase local-name)))
    (seq-find
     (lambda (child)
       (and (consp child)
            (symbolp (car child))
            (string= (leff-mod-feeds--dom-local-name (dom-tag child)) target)))
     (dom-children node))))

(defun leff-mod-feeds--dom-child-text (node &rest local-names)
  "Return trimmed text of the first direct child matching any of LOCAL-NAMES."
  (let ((found nil))
    (dolist (lname local-names)
      (unless found
        (let ((child (leff-mod-feeds--dom-child-by-local-name node lname)))
          (when child
            (let ((txt (string-trim (leff-mod-feeds--dom-text child))))
              (unless (string-empty-p txt)
                (setq found txt)))))))
    (or found "")))

(defun leff-mod-feeds--parse-xml-document (xml-string)
  "Parse XML-STRING using `xml-parse-region' and return root DOM node."
  (when (and (stringp xml-string) (not (string-empty-p (string-trim xml-string))))
    (with-temp-buffer
      (insert xml-string)
      ;; Strip UTF-8 BOM if present.
      (goto-char (point-min))
      (when (eq (char-after) #xfeff)
        (delete-char 1))
      ;; Trim leading whitespace before XML declaration/root.
      (skip-chars-forward " \t\n\r")
      (delete-region (point-min) (point))
      (let* ((trees (condition-case nil
                        (xml-parse-region (point-min) (point-max))
                      (error nil)))
             (root (seq-find (lambda (n) (and (consp n) (symbolp (car n))))
                             trees)))
        root))))

;;; Built-in Parser 1: Universal RSS 2.0 / Atom 1.0

(defun leff-mod-feeds--extract-atom-link (entry)
  "Extract the best article URL from an Atom `<entry>' DOM node."
  (let ((links (seq-filter
                (lambda (c)
                  (and (consp c)
                       (symbolp (car c))
                       (string= (leff-mod-feeds--dom-local-name (dom-tag c))
                                "link")))
                (dom-children entry)))
        (best nil))
    (dolist (lnk links)
      (let ((href (dom-attr lnk 'href))
            (rel (dom-attr lnk 'rel)))
        (when (and (stringp href) (not (string-empty-p (string-trim href))))
          (when (or (null best)
                    (null rel)
                    (string= (downcase rel) "alternate"))
            (setq best (string-trim href))))))
    (or best "")))

(defun leff-mod-feeds-parse-rss-atom (body &optional _provider)
  "Parse RSS 2.0, RSS 1.0 (RDF), or Atom 1.0 XML BODY via `xml' + `dom'.
Returns a plist `(:kind rss :feed-title ... :feed-link ... :items ... :count ...)'."
  (let ((root (leff-mod-feeds--parse-xml-document body)))
    (unless root
      (error "%s" (leff-t 'feeds-err-xml-parse)))
    (let* ((root-name (leff-mod-feeds--dom-local-name (dom-tag root)))
           (atom-p (string= root-name "feed"))
           (channel (if atom-p
                        root
                      (or (leff-mod-feeds--dom-child-by-local-name root "channel")
                          root)))
           (feed-title (leff-mod-feeds--strip-html
                        (leff-mod-feeds--dom-child-text channel "title")))
           (feed-link (if atom-p
                          (leff-mod-feeds--extract-atom-link channel)
                        (leff-mod-feeds--dom-child-text channel "link")))
           (raw-nodes (if atom-p
                          (leff-mod-feeds--dom-find-by-local-name root "entry")
                        (leff-mod-feeds--dom-find-by-local-name root "item")))
           (items nil)
           (count 0))
      (dolist (node raw-nodes)
        (when (< count leff-mod-feeds-max-rss-items)
          (let* ((title (leff-mod-feeds--strip-html
                         (leff-mod-feeds--dom-child-text node "title")))
                 (link (if atom-p
                           (leff-mod-feeds--extract-atom-link node)
                         (let ((l (leff-mod-feeds--dom-child-text node "link"))
                               (g (leff-mod-feeds--dom-child-text node "guid")))
                           (cond
                            ((leff-mod-feeds--valid-url-p l) (string-trim l))
                            ((leff-mod-feeds--valid-url-p g) (string-trim g))
                            (t l)))))
                 (raw-date (if atom-p
                               (leff-mod-feeds--dom-child-text
                                node "updated" "published")
                             (leff-mod-feeds--dom-child-text
                              node "pubdate" "date")))
                 (date-iso (leff-mod-feeds--normalize-date-iso raw-date nil))
                 (author (if atom-p
                             (let ((an (leff-mod-feeds--dom-child-by-local-name
                                        node "author")))
                               (if an
                                   (leff-mod-feeds--dom-child-text an "name")
                                 ""))
                           (leff-mod-feeds--dom-child-text
                            node "creator" "author")))
                 (raw-sum (if atom-p
                              (leff-mod-feeds--dom-child-text
                               node "summary" "content")
                            (leff-mod-feeds--dom-child-text
                             node "description" "encoded")))
                 (summary (leff-mod-feeds--strip-html
                           raw-sum leff-mod-feeds-rss-summary-length))
                 (item-id (let ((id-txt (leff-mod-feeds--dom-child-text
                                         node "id" "guid")))
                            (if (not (string-empty-p id-txt))
                                id-txt
                              (or link title)))))
            (when (or (not (string-empty-p title))
                      (not (string-empty-p link)))
              (push (list :id item-id
                          :title (if (string-empty-p title) link title)
                          :link link
                          :date date-iso
                          :raw-date raw-date
                          :author (leff-mod-feeds--strip-html author 60)
                          :summary summary)
                    items)
              (setq count (1+ count))))))
      (list :kind 'rss
            :feed-title feed-title
            :feed-link feed-link
            :items (nreverse items)
            :count count))))

;;; JSON Utilities & Declarative Path Extraction

(defun leff-mod-feeds--parse-json-string (body)
  "Parse JSON BODY into an alist structure using built-in `json'."
  (condition-case err
      (let ((json-object-type 'alist)
            (json-array-type 'list)
            (json-key-type 'string)
            (json-false :json-false)
            (json-null nil))
        (json-read-from-string body))
    (error
     (error "%s" (leff-t 'feeds-err-json-parse (error-message-string err))))))

(defun leff-mod-feeds--json-get-path (obj path)
  "Traverse JSON object OBJ along PATH (list of string keys or integer indices)."
  (let ((cur obj))
    (dolist (step path)
      (cond
       ((null cur) (setq cur nil))
       ((integerp step)
        (setq cur (if (and (listp cur) (>= step 0) (< step (length cur)))
                      (nth step cur)
                    nil)))
       ((stringp step)
        (setq cur (if (and (listp cur) (consp (car cur)))
                      (cdr (assoc step cur))
                    nil)))
       ((symbolp step)
        (setq cur (if (and (listp cur) (consp (car cur)))
                      (cdr (assoc (symbol-name step) cur))
                    nil)))
       (t (setq cur nil))))
    cur))

(defun leff-mod-feeds--value-to-math-string (val &optional decimals)
  "Convert numeric/string VAL via `leff-math' to an exact canonical string.
Returns nil if VAL cannot be parsed as a number."
  (let* ((raw-str (cond
                   ((null val) nil)
                   ((eq val :json-false) nil)
                   ((stringp val) (string-trim val))
                   ((numberp val) (format "%s" val))
                   ((leff-math-number-p val) (leff-math-format val))
                   (t nil)))
         (parsed (when (and raw-str (not (string-empty-p raw-str)))
                   (leff-math-parse raw-str t))))
    (when parsed
      (let ((rounded (if (integerp decimals)
                         (leff-math-round parsed decimals)
                       parsed)))
        (leff-math-format rounded decimals "" ".")))))

;;; Built-in Parser 2: Universal JSON FX Currency Rates

(defun leff-mod-feeds-parse-fx-json (body &optional provider)
  "Parse JSON FX currency rates from BODY for optional PROVIDER.
Supports standard ECB/Frankfurter (`base', `date', `rates'),
ExchangeRate-API (`base_code', `conversion_rates'), and custom
`:rates-path' / `:base-path' / `:date-path' options.

All rate arithmetic (including optional reciprocal inversion) uses
`leff-math' strictly without floating-point math."
  (let* ((opts (and provider (leff-feed-provider-options
                              (leff-mod-feeds--ensure-provider provider))))
         (json (leff-mod-feeds--parse-json-string body))
         (rates-path (plist-get opts :rates-path))
         (base-path (plist-get opts :base-path))
         (date-path (plist-get opts :date-path))
         (rates-obj (cond
                     (rates-path (leff-mod-feeds--json-get-path json rates-path))
                     ((cdr (assoc "rates" json)))
                     ((cdr (assoc "conversion_rates" json)))
                     ((cdr (assoc "quotes" json)))
                     (t nil)))
         (raw-base (cond
                    (base-path (leff-mod-feeds--json-get-path json base-path))
                    ((cdr (assoc "base" json)))
                    ((cdr (assoc "base_code" json)))
                    ((cdr (assoc "from" json)))
                    (t (leff-mod-feeds--effective-base-currency opts))))
         (base-code (upcase (string-trim (format "%s" (or raw-base "")))))
         (raw-date (cond
                    (date-path (leff-mod-feeds--json-get-path json date-path))
                    ((cdr (assoc "date" json)))
                    ((cdr (assoc "time_last_update_utc" json)))
                    (t nil)))
         (date-iso (leff-mod-feeds--normalize-date-iso raw-date t))
         (sym-filter (let ((s (plist-get opts :symbols)))
                       (cond
                        ((and (listp s) s)
                         (mapcar (lambda (x) (upcase (string-trim (format "%s" x))))
                                 s))
                        ((and (stringp s) (not (string-empty-p (string-trim s))))
                         (mapcar (lambda (x) (upcase (string-trim x)))
                                 (split-string s "[,; \t]+" t)))
                        (t nil))))
         (invert-p (if (plist-member opts :invert-p)
                       (plist-get opts :invert-p)
                     t))
         (quotes nil))
    (unless (and (listp rates-obj) (consp (car rates-obj)))
      (error "%s" (leff-t 'feeds-err-no-data)))
    (dolist (pair rates-obj)
      (when (consp pair)
        (let* ((code (upcase (string-trim (format "%s" (car pair)))))
               (raw-val-str (leff-mod-feeds--value-to-math-string (cdr pair))))
          (when (and raw-val-str
                     (not (string-empty-p code))
                     (not (string= code base-code))
                     (or (null sym-filter) (member code sym-filter)))
            (let* ((raw-num (leff-math-parse raw-val-str))
                   (final-num (if (and invert-p (not (leff-math-zero-p raw-num)))
                                  (leff-math-round
                                   (leff-math-div (leff-math-parse "1") raw-num)
                                   6)
                                (leff-math-round raw-num 6)))
                   (final-str (leff-math-format final-num nil "" "."))
                   (commodity (if invert-p code base-code))
                   (price-comm (if invert-p base-code code)))
              (push (list :symbol code
                          :commodity commodity
                          :price-commodity price-comm
                          :rate final-str
                          :raw-rate raw-val-str
                          :date date-iso)
                    quotes))))))
    (setq quotes (sort quotes
                       (lambda (a b)
                         (string< (plist-get a :symbol)
                                  (plist-get b :symbol)))))
    (unless quotes
      (error "%s" (leff-t 'feeds-err-no-data)))
    (list :kind 'fx-api
          :date date-iso
          :base base-code
          :invert-p (and invert-p t)
          :quotes quotes)))

;;; Built-in Parser 3: Universal Weather Forecast (Open-Meteo)

(defun leff-mod-feeds-parse-weather-open-meteo (body &optional provider)
  "Parse Open-Meteo hourly forecast JSON BODY for optional PROVIDER.
Computes min, max, and average temperatures strictly via `leff-math'."
  (let* ((opts (and provider (leff-feed-provider-options
                              (leff-mod-feeds--ensure-provider provider))))
         (json (leff-mod-feeds--parse-json-string body))
         (hourly (cdr (assoc "hourly" json)))
         (hourly-units (cdr (assoc "hourly_units" json)))
         (times (cdr (assoc "time" hourly)))
         (temps (cdr (assoc "temperature_2m" hourly)))
         (precips (or (cdr (assoc "precipitation_probability" hourly))
                      (cdr (assoc "precipitation" hourly))))
         (step (max 1 (or (and (integerp (plist-get opts :sample-step))
                               (plist-get opts :sample-step))
                          3)))
         (raw-unit (or (cdr (assoc "temperature_2m" hourly-units))
                       (plist-get opts :unit)
                       "C"))
         (unit (replace-regexp-in-string "[^A-Za-z]" "" (format "%s" raw-unit)))
         (lat (format "%s" (or (cdr (assoc "latitude" json))
                               (plist-get opts :latitude)
                               "0.0")))
         (lon (format "%s" (or (cdr (assoc "longitude" json))
                               (plist-get opts :longitude)
                               "0.0")))
         (tz (format "%s" (or (cdr (assoc "timezone" json))
                              (plist-get opts :timezone)
                              "UTC")))
         (date-iso (if (and times (stringp (car times)))
                       (leff-mod-feeds--normalize-date-iso (car times) t)
                     (leff-time-today-iso)))
         (labels nil)
         (values nil)
         (precip-sampled nil)
         (calc-nums nil)
         (len (min (length times) (length temps)))
         (idx 0))
    (unless (> len 0)
      (error "%s" (leff-t 'feeds-err-no-data)))
    (while (< idx len)
      (let* ((t-str (format "%s" (nth idx times)))
             (lbl (if (string-match "T\\([0-9]\\{2\\}:[0-9]\\{2\\}\\)" t-str)
                      (match-string 1 t-str)
                    t-str))
             (val-str (leff-mod-feeds--value-to-math-string (nth idx temps) 1))
             (pr-str (when (and precips (< idx (length precips)))
                       (leff-mod-feeds--value-to-math-string
                        (nth idx precips) 0))))
        (when val-str
          (push lbl labels)
          (push val-str values)
          (push (or pr-str "") precip-sampled)
          (push (leff-math-parse val-str) calc-nums)))
      (setq idx (+ idx step)))
    (unless calc-nums
      (error "%s" (leff-t 'feeds-err-no-data)))
    (setq labels (nreverse labels)
          values (nreverse values)
          precip-sampled (nreverse precip-sampled)
          calc-nums (nreverse calc-nums))
    (let* ((min-v (cl-reduce #'leff-math-min calc-nums))
           (max-v (cl-reduce #'leff-math-max calc-nums))
           (avg-v (leff-math-round
                   (leff-math-div (leff-math-sum calc-nums)
                                  (leff-math-parse (number-to-string
                                                    (length calc-nums))))
                   1)))
      (list :kind 'weather-api
            :date date-iso
            :latitude lat
            :longitude lon
            :timezone tz
            :unit (if (string-empty-p unit) "C" unit)
            :labels labels
            :values values
            :precip precip-sampled
            :min (leff-math-format min-v 1 "" ".")
            :max (leff-math-format max-v 1 "" ".")
            :avg (leff-math-format avg-v 1 "" ".")))))

;;; Built-in Parser 4: Declarative JSON / XML Path Parser

(defun leff-mod-feeds--dom-get-path (root path &optional attr)
  "Traverse DOM ROOT along tag PATH and return text or attribute ATTR."
  (let ((cur root))
    (dolist (step path)
      (when cur
        (let ((lname (leff-mod-feeds--dom-local-name step)))
          (setq cur
                (or (leff-mod-feeds--dom-child-by-local-name cur lname)
                    (car (leff-mod-feeds--dom-find-by-local-name cur lname)))))))
    (when cur
      (if attr
          (dom-attr cur (if (symbolp attr) attr (intern attr)))
        (string-trim (leff-mod-feeds--dom-text cur))))))

(defun leff-mod-feeds-parse-declarative (body provider)
  "Parse BODY using a declarative JSON or XML path specification in PROVIDER."
  (let* ((p (leff-mod-feeds--ensure-provider provider))
         (parser (leff-feed-provider-parser p))
         (opts (leff-feed-provider-options p))
         (fmt (cond
               ((eq parser 'xml-path) 'xml)
               ((eq parser 'json-path) 'json)
               ((and (listp parser) (keywordp (car parser)))
                (or (plist-get parser :format) 'json))
               ((string-prefix-p "<" (string-trim body)) 'xml)
               (t 'json)))
         (path (cond
                ((and (listp parser) (keywordp (car parser)))
                 (plist-get parser :path))
                ((and (listp parser) parser) parser)
                (t (plist-get opts :path))))
         (series-name (or (and (listp parser) (keywordp (car parser))
                               (plist-get parser :series-name))
                          (plist-get opts :series-name)
                          (leff-feed-provider-name p)
                          (leff-feed-provider-id p)))
         (unit (or (and (listp parser) (keywordp (car parser))
                        (plist-get parser :unit))
                   (plist-get opts :unit)
                   ""))
         (date-iso (leff-time-today-iso))
         (points nil))
    (if (eq fmt 'xml)
        (let ((root (leff-mod-feeds--parse-xml-document body)))
          (unless root
            (error "%s" (leff-t 'feeds-err-xml-parse)))
          (let* ((item-tag (or (and (listp parser) (keywordp (car parser))
                                    (plist-get parser :item-tag))
                               (plist-get opts :item-tag)))
                 (key-tag (or (and (listp parser) (keywordp (car parser))
                                   (plist-get parser :key-tag))
                              (plist-get opts :key-tag)))
                 (val-tag (or (and (listp parser) (keywordp (car parser))
                                   (plist-get parser :value-tag))
                              (plist-get opts :value-tag)))
                 (attr (or (and (listp parser) (keywordp (car parser))
                                (plist-get parser :attr))
                           (plist-get opts :attr))))
            (if (and item-tag key-tag val-tag)
                (dolist (it (leff-mod-feeds--dom-find-by-local-name
                             root (leff-mod-feeds--dom-local-name item-tag)))
                  (let* ((k (leff-mod-feeds--dom-child-text
                             it (leff-mod-feeds--dom-local-name key-tag)))
                         (v-raw (leff-mod-feeds--dom-child-text
                                 it (leff-mod-feeds--dom-local-name val-tag)))
                         (v-str (leff-mod-feeds--value-to-math-string v-raw)))
                    (when (and (not (string-empty-p k)) v-str)
                      (push (list :symbol k :value v-str :unit unit :date date-iso)
                            points))))
              (let* ((raw (leff-mod-feeds--dom-get-path root path attr))
                     (v-str (leff-mod-feeds--value-to-math-string raw)))
                (when v-str
                  (push (list :symbol series-name :value v-str :unit unit
                              :date date-iso)
                        points))))))
      ;; JSON declarative extraction
      (let* ((json (leff-mod-feeds--parse-json-string body))
             (extracted (if path
                            (leff-mod-feeds--json-get-path json path)
                          json)))
        (cond
         ;; Key-value map of numeric entries
         ((and (listp extracted) (consp (car extracted))
               (stringp (caar extracted)))
          (dolist (pair extracted)
            (let ((v-str (leff-mod-feeds--value-to-math-string (cdr pair))))
              (when v-str
                (push (list :symbol (format "%s" (car pair))
                            :value v-str
                            :unit unit
                            :date date-iso)
                      points)))))
         ;; Scalar numeric value
         (t
          (let ((v-str (leff-mod-feeds--value-to-math-string extracted)))
            (when v-str
              (push (list :symbol series-name
                          :value v-str
                          :unit unit
                          :date date-iso)
                    points)))))))
    (setq points (nreverse points))
    (unless points
      (error "%s" (leff-t 'feeds-err-no-data)))
    (list :kind 'numeric-api
          :date date-iso
          :unit unit
          :points points)))

(defun leff-mod-feeds-parse-response (provider body)
  "Dispatch response BODY to the parser configured for PROVIDER."
  (let* ((p (leff-mod-feeds--ensure-provider provider))
         (parser (leff-feed-provider-parser p)))
    (cond
     ((eq parser 'rss-atom)
      (leff-mod-feeds-parse-rss-atom body p))
     ((eq parser 'fx-json)
      (leff-mod-feeds-parse-fx-json body p))
     ((eq parser 'open-meteo)
      (leff-mod-feeds-parse-weather-open-meteo body p))
     ((or (memq parser '(json-path xml-path))
          (listp parser)
          (stringp parser))
      (leff-mod-feeds-parse-declarative body p))
     ((functionp parser)
      (funcall parser body p))
     (t
      (leff-mod-feeds-parse-declarative body p)))))

;;; Historical Series Merging & Ledger Price Recording

(defun leff-mod-feeds--append-history-point (series-points label val-str)
  "Append or update (LABEL . VAL-STR) in SERIES-POINTS keeping max length."
  (let ((updated nil)
        (replaced nil))
    (dolist (pt series-points)
      (if (string= (car pt) label)
          (progn
            (push (cons label val-str) updated)
            (setq replaced t))
        (push pt updated)))
    (setq updated (nreverse updated))
    (unless replaced
      (setq updated (append updated (list (cons label val-str)))))
    (let ((excess (- (length updated) leff-mod-feeds-max-history-points)))
      (if (> excess 0)
          (nthcdr excess updated)
        updated))))

(defun leff-mod-feeds--merge-history (old-history parsed-data)
  "Merge newly PARSED-DATA snapshot into OLD-HISTORY alist."
  (let ((history (copy-tree (or old-history nil)))
        (kind (plist-get parsed-data :kind)))
    (cond
     ((eq kind 'fx-api)
      (let ((date (or (plist-get parsed-data :date) (leff-time-today-iso))))
        (dolist (q (plist-get parsed-data :quotes))
          (let* ((sym (plist-get q :symbol))
                 (rate (plist-get q :rate))
                 (entry (assoc sym history)))
            (if entry
                (setcdr entry
                        (leff-mod-feeds--append-history-point
                         (cdr entry) date rate))
              (push (cons sym (list (cons date rate))) history))))))
     ((eq kind 'numeric-api)
      (let ((date (or (plist-get parsed-data :date) (leff-time-today-iso))))
        (dolist (pt (plist-get parsed-data :points))
          (let* ((sym (plist-get pt :symbol))
                 (val (plist-get pt :value))
                 (entry (assoc sym history)))
            (if entry
                (setcdr entry
                        (leff-mod-feeds--append-history-point
                         (cdr entry) date val))
              (push (cons sym (list (cons date val))) history)))))))
    history))

(defun leff-mod-feeds--maybe-record-fx-prices (provider parsed-data)
  "Record FX quotes from PARSED-DATA via `leff-hledger-record-price'.
Returns a plist `(:recorded COUNT :warning MSG-OR-NIL)'."
  (let* ((p (leff-mod-feeds--ensure-provider provider))
         (opts (leff-feed-provider-options p))
         (should-record (if (plist-member opts :record-prices-p)
                            (plist-get opts :record-prices-p)
                          t))
         (recorded 0)
         (warning nil))
    (when (and (eq (plist-get parsed-data :kind) 'fx-api)
               should-record)
      (condition-case err
          (dolist (q (plist-get parsed-data :quotes))
            (let ((date (or (plist-get q :date)
                            (plist-get parsed-data :date)
                            (leff-time-today-iso)))
                  (comm (plist-get q :commodity))
                  (rate (plist-get q :rate))
                  (pcomm (plist-get q :price-commodity)))
              (when (and comm rate pcomm
                         (not (string-empty-p comm))
                         (not (string-empty-p pcomm)))
                (leff-hledger-record-price date comm rate pcomm)
                (setq recorded (1+ recorded)))))
        (error
         (setq warning (error-message-string err)))))
    (list :recorded recorded :warning warning)))

;;; Asynchronous HTTP Retrieval with NSM Enforcement

(defun leff-mod-feeds--extract-http-response (buf)
  "Extract HTTP status code and UTF-8 decoded body from `url-retrieve' BUF.
Returns a plist `(:http-status CODE :body STRING)'."
  (with-current-buffer buf
    (let* ((status-code (and (boundp 'url-http-response-status)
                             url-http-response-status))
           (body-start (and (boundp 'url-http-end-of-headers)
                            url-http-end-of-headers)))
      (goto-char (point-min))
      (unless status-code
        (when (looking-at "HTTP/[0-9.]+[ \t]+\\([0-9]\\{3\\}\\)")
          (setq status-code (string-to-number (match-string 1)))))
      (unless body-start
        (when (re-search-forward "\r?\n\r?\n" nil t)
          (setq body-start (point))))
      (let* ((raw-body (if body-start
                           (buffer-substring-no-properties body-start (point-max))
                         ""))
             (decoded (if (multibyte-string-p raw-body)
                          raw-body
                        (decode-coding-string raw-body 'utf-8))))
        (list :http-status (or status-code 0)
              :body decoded)))))

(defun leff-mod-feeds--refresh-ui-if-visible ()
  "Refresh `*LEFF*' if a feeds screen is currently active."
  (when (memq (leff-ui-current-view)
              '(feeds feeds-quotes feeds-rss feeds-providers))
    (leff-ui-refresh)))

(defun leff-mod-feeds--handle-fetch-result (provider status resp-buf callback)
  "Process async `url-retrieve' completion for PROVIDER."
  (let* ((p (leff-mod-feeds--ensure-provider provider))
         (id (leff-feed-provider-id p))
         (old-cache (leff-mod-feeds-read-cache id))
         (now (leff-mod-feeds--now-seconds))
         (now-iso (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time now)))
         (result-cache nil)
         (err-msg nil))
    (unwind-protect
        (progn
          (let ((url-err (plist-get status :error)))
            (cond
             (url-err
              (setq err-msg (format "%s" (cdr url-err))))
             ((not (buffer-live-p resp-buf))
              (setq err-msg (leff-t 'feeds-err-empty-body)))
             (t
              (let* ((resp (leff-mod-feeds--extract-http-response resp-buf))
                     (http-code (plist-get resp :http-status))
                     (body (plist-get resp :body)))
                (cond
                 ((and (integerp http-code) (>= http-code 400))
                  (setq err-msg (leff-t 'feeds-err-http-status http-code)))
                 ((string-empty-p (string-trim body))
                  (setq err-msg (leff-t 'feeds-err-empty-body)))
                 (t
                  (condition-case parse-err
                      (let* ((parsed (leff-mod-feeds-parse-response p body))
                             (history (leff-mod-feeds--merge-history
                                       (plist-get old-cache :history)
                                       parsed))
                             (price-sync (leff-mod-feeds--maybe-record-fx-prices
                                          p parsed)))
                        (setq result-cache
                              (list :version leff-mod-feeds-cache-version
                                    :id id
                                    :name (leff-feed-provider-name p)
                                    :kind (leff-feed-provider-kind p)
                                    :fetched-at now
                                    :fetched-iso now-iso
                                    :date (or (plist-get parsed :date)
                                              (leff-time-today-iso))
                                    :status 'ok
                                    :error nil
                                    :price-recorded (plist-get price-sync :recorded)
                                    :price-warning (plist-get price-sync :warning)
                                    :data parsed
                                    :history history))
                        (leff-mod-feeds-write-cache id result-cache))
                    (error
                     (setq err-msg (error-message-string parse-err))))))))))
          (when err-msg
            ;; Preserve previously cached data & history on transient failures.
            (setq result-cache
                  (list :version leff-mod-feeds-cache-version
                        :id id
                        :name (leff-feed-provider-name p)
                        :kind (leff-feed-provider-kind p)
                        :fetched-at (plist-get old-cache :fetched-at)
                        :fetched-iso (plist-get old-cache :fetched-iso)
                        :last-attempt-at now
                        :date (or (plist-get old-cache :date)
                                  (leff-time-today-iso))
                        :status (if (plist-get old-cache :data) 'ok 'error)
                        :error err-msg
                        :data (plist-get old-cache :data)
                        :history (plist-get old-cache :history)))
            (leff-mod-feeds-write-cache id result-cache)))
      (remhash id leff-mod-feeds--in-flight)
      (when (buffer-live-p resp-buf)
        (let ((kill-buffer-query-functions nil))
          (kill-buffer resp-buf))))
    (if err-msg
        (message "%s" (leff-t 'feeds-msg-fetch-failed
                              (leff-feed-provider-name p) err-msg))
      (message "%s" (leff-t 'feeds-msg-updated (leff-feed-provider-name p))))
    (leff-bus-publish :feeds-updated
                      :id id
                      :kind (leff-feed-provider-kind p)
                      :status (if err-msg 'error 'ok)
                      :error err-msg
                      :cached-p nil
                      :cache result-cache)
    (when (functionp callback)
      (funcall callback result-cache))
    (leff-mod-feeds--refresh-ui-if-visible)))

(defun leff-mod-feeds-fetch (provider-or-id &optional force callback)
  "Asynchronously fetch data for PROVIDER-OR-ID via `url-retrieve'.
Enforces `leff-sec-ensure-nsm' before issuing any network request.
Unless FORCE is non-nil, skips the network request when cached data in
`~/leff/cache/<id>.eld' is fresher than `:interval-hours'.
Optional CALLBACK receives the resulting cache plist.
Returns `started', `cached', or `in-flight'."
  (let* ((p (if (or (stringp provider-or-id) (symbolp provider-or-id))
                (leff-mod-feeds-get-provider provider-or-id)
              (leff-mod-feeds--ensure-provider provider-or-id))))
    (unless p
      (error "Unknown feed provider: %S" provider-or-id))
    (let* ((id (leff-feed-provider-id p))
           (cached (leff-mod-feeds-read-cache id))
           (remaining (leff-mod-feeds-cache-remaining-seconds p cached)))
      (cond
       ((gethash id leff-mod-feeds--in-flight)
        (message "%s" (leff-t 'feeds-msg-in-flight (leff-feed-provider-name p)))
        'in-flight)
       ((and (not force) (> remaining 0))
        (message "%s" (leff-t 'feeds-msg-cached
                              (leff-feed-provider-name p)
                              (leff-mod-feeds--format-duration remaining)))
        (when (functionp callback)
          (funcall callback cached))
        'cached)
       (t
        (let ((resolved-url (leff-mod-feeds-resolve-url p)))
          (unless (leff-mod-feeds--valid-url-p resolved-url)
            (user-error "%s" (leff-t 'feeds-err-invalid-url resolved-url)))
          ;; Mandatory NSM check prior to every network request.
          (leff-sec-ensure-nsm)
          (puthash id t leff-mod-feeds--in-flight)
          (message "%s" (leff-t 'feeds-msg-fetching (leff-feed-provider-name p)))
          (leff-mod-feeds--refresh-ui-if-visible)
          (let ((url-automatic-caching nil)
                (url-show-status nil)
                (url-request-extra-headers
                 (if (eq (leff-feed-provider-kind p) 'rss)
                     '(("Accept" . "application/atom+xml, application/rss+xml, application/xml, text/xml;q=0.9, */*;q=0.5"))
                   '(("Accept" . "application/json, application/xml;q=0.8, */*;q=0.5")))))
            (condition-case err
                (url-retrieve
                 resolved-url
                 (lambda (status)
                   (leff-mod-feeds--handle-fetch-result
                    p status (current-buffer) callback))
                 nil t t)
              (error
               (remhash id leff-mod-feeds--in-flight)
               (leff-mod-feeds--refresh-ui-if-visible)
               (error "%s" (leff-t 'feeds-msg-fetch-failed
                                   (leff-feed-provider-name p)
                                   (error-message-string err))))))
          'started))))))

(defun leff-mod-feeds-update-all (&optional force)
  "Asynchronously update all enabled providers.
When FORCE is nil, respects each provider's `:interval-hours' cache.
When FORCE is non-nil, forces immediate refresh for every enabled provider."
  (interactive "P")
  (let ((providers (leff-mod-feeds-list-providers nil t))
        (started 0))
    (dolist (p providers)
      (when (eq (leff-mod-feeds-fetch p force) 'started)
        (setq started (1+ started))))
    (if (> started 0)
        (message "%s" (leff-t 'feeds-msg-update-all-start started))
      (message "%s" (leff-t 'feeds-msg-update-all-none)))
    started))

;;; Dashboard & External Read-Only Helpers

(defun leff-mod-feeds-latest-summary ()
  "Return a read-only summary plist of cached FX, weather, and RSS data.
Never triggers network requests; safe for use on the main LEFF dashboard."
  (let ((fx-quotes nil)
        (weather nil)
        (rss-count 0))
    (dolist (p (leff-mod-feeds-list-providers nil t))
      (let* ((cache (leff-mod-feeds-read-cache (leff-feed-provider-id p)))
             (data (and cache (plist-get cache :data)))
             (kind (leff-feed-provider-kind p)))
        (cond
         ((and (eq kind 'fx-api) data)
          (setq fx-quotes (append fx-quotes (plist-get data :quotes))))
         ((and (eq kind 'weather-api) data (null weather))
          (setq weather data))
         ((and (eq kind 'rss) data)
          (setq rss-count (+ rss-count (or (plist-get data :count) 0)))))))
    (list :fx-quotes fx-quotes
          :weather weather
          :rss-count rss-count)))

;;; Opening Articles in EWW

(defun leff-mod-feeds-open-article (url &optional title)
  "Open RSS/Atom article URL inside Emacs's built-in `eww' browser.
Enforces `leff-sec-ensure-nsm' before navigating."
  (unless (leff-mod-feeds--valid-url-p url)
    (user-error "%s" (leff-t 'feeds-err-no-link)))
  (leff-sec-ensure-nsm)
  (require 'eww)
  (message "%s" (leff-t 'feeds-msg-opening-eww (or title url)))
  (eww url))

;;; Chart Rendering & Series Helpers

(defun leff-mod-feeds--last-n (lst n)
  "Return the last N elements of list LST."
  (let ((excess (- (length lst) n)))
    (if (> excess 0) (nthcdr excess lst) lst)))

(defun leff-mod-feeds--short-date-label (label)
  "Shorten ISO date LABEL `YYYY-MM-DD' to `MM-DD' for compact chart axes."
  (if (and (stringp label)
           (string-match "\\`[0-9]\\{4\\}-\\([0-9]\\{2\\}-[0-9]\\{2\\}\\)\\'" label))
      (match-string 1 label)
    (format "%s" label)))

(defun leff-mod-feeds--fx-series-history (provider cache symbol)
  "Collect historical (DATE . RATE-STRING) points for FX SYMBOL.
Combines local feed cache history with `leff-hledger-list-prices' records."
  (let* ((data (and cache (plist-get cache :data)))
         (quote-entry (seq-find (lambda (q) (string= (plist-get q :symbol) symbol))
                                (plist-get data :quotes)))
         (comm (or (plist-get quote-entry :commodity) symbol))
         (pcomm (or (plist-get quote-entry :price-commodity)
                    (plist-get data :base)
                    (leff-mod-feeds--effective-base-currency
                     (leff-feed-provider-options provider))))
         (by-date (make-hash-table :test 'equal)))
    ;; 1. Seed from `ledger/prices.journal' if available.
    (condition-case nil
        (dolist (rec (leff-hledger-list-prices comm pcomm))
          (let ((d (plist-get rec :date))
                (amt (plist-get rec :amount)))
            (when (and d amt)
              (puthash d (leff-math-format amt nil "" ".") by-date))))
      (error nil))
    ;; 2. Overlay feed cache history.
    (let ((cached-pts (cdr (assoc symbol (plist-get cache :history)))))
      (dolist (pt cached-pts)
        (puthash (car pt) (cdr pt) by-date)))
    (let ((pairs nil))
      (maphash (lambda (k v) (push (cons k v) pairs)) by-date)
      (setq pairs (sort pairs (lambda (a b) (string< (car a) (car b)))))
      (leff-mod-feeds--last-n pairs leff-mod-feeds-chart-max-points))))

(defun leff-mod-feeds--insert-line-chart (series-specs labels title)
  "Insert `leff-charts-line-chart' for SERIES-SPECS and LABELS with TITLE.
Each item in SERIES-SPECS is `(:name NAME :values (VAL-STRING ...))'.
Values are parsed via `leff-math-parse' (zero float math)."
  (let* ((calc-series
          (mapcar (lambda (s)
                    (list :name (plist-get s :name)
                          :values (mapcar #'leff-math-parse
                                          (plist-get s :values))))
                  series-specs))
         (start-pos (point))
         (rendered nil))
    (condition-case nil
        (progn
          (leff-charts-line-chart calc-series labels title)
          (when (> (point) start-pos)
            (setq rendered t)))
      (error (setq rendered nil)))
    (unless rendered
      ;; Fallback in case of alternate series representation.
      (let ((alist-series
             (mapcar (lambda (s)
                       (cons (plist-get s :name)
                             (mapcar #'leff-math-parse
                                     (plist-get s :values))))
                     series-specs)))
        (condition-case nil
            (progn
              (leff-charts-line-chart alist-series labels title)
              (when (> (point) start-pos)
                (setq rendered t)))
          (error nil))))
    (unless rendered
      (insert leff-ui-indent
              (propertize (leff-t 'feeds-chart-no-history) 'face 'shadow)
              "\n"))))

(defun leff-mod-feeds--percent-change-str (history-points)
  "Return formatted percentage change between the last two HISTORY-POINTS."
  (if (< (length history-points) 2)
      "--"
    (let* ((prev (cdr (nth (- (length history-points) 2) history-points)))
           (curr (cdr (car (last history-points))))
           (pct (leff-math-percent-change prev curr nil)))
      (if (null pct)
          "--"
        (let* ((rounded (leff-math-round pct 2))
               (formatted (leff-math-format rounded 2 "" "."))
               (sign (if (leff-math-pos-p rounded) "+" "")))
          (format "%s%s%%" sign formatted))))))

;;; UI Rendering: Toolbar & Tabs

(defun leff-mod-feeds--kind-label (kind)
  "Return localized label for provider KIND."
  (cond
   ((eq kind 'fx-api) (leff-t 'feeds-kind-fx-api))
   ((eq kind 'numeric-api) (leff-t 'feeds-kind-numeric-api))
   ((eq kind 'weather-api) (leff-t 'feeds-kind-weather-api))
   ((eq kind 'rss) (leff-t 'feeds-kind-rss))
   (t (format "%s" kind))))

(defun leff-mod-feeds--provider-status-badge (provider &optional cache)
  "Return a propertized cache/network status string for PROVIDER."
  (let* ((p (leff-mod-feeds--ensure-provider provider))
         (id (leff-feed-provider-id p))
         (c (or cache (leff-mod-feeds-read-cache id))))
    (cond
     ((gethash id leff-mod-feeds--in-flight)
      (propertize (leff-t 'feeds-status-updating) 'face 'warning))
     ((and c (plist-get c :error) (not (plist-get c :data)))
      (propertize (leff-t 'feeds-status-error (plist-get c :error))
                  'face 'error))
     ((and c (leff-mod-feeds-cache-fresh-p p c))
      (propertize (leff-t 'feeds-status-fresh
                          (leff-mod-feeds--format-age (plist-get c :fetched-at)))
                  'face 'success))
     ((and c (plist-get c :fetched-at))
      (propertize (leff-t 'feeds-status-stale
                          (leff-mod-feeds--format-age (plist-get c :fetched-at)))
                  'face 'warning))
     (t
      (propertize (leff-t 'feeds-status-never) 'face 'shadow)))))

(defun leff-mod-feeds--insert-toolbar ()
  "Insert the Feeds navigation tabs and action toolbar."
  (insert leff-ui-indent)
  (leff-ui-action-button "1" (leff-t 'feeds-tab-quotes)
                         #'leff-mod-feeds-open-quotes
                         (eq leff-mod-feeds--active-tab 'quotes))
  (insert " ")
  (leff-ui-action-button "2" (leff-t 'feeds-tab-rss)
                         #'leff-mod-feeds-open-rss
                         (eq leff-mod-feeds--active-tab 'rss))
  (insert " ")
  (leff-ui-action-button "3" (leff-t 'feeds-tab-providers)
                         #'leff-mod-feeds-open-providers
                         (eq leff-mod-feeds--active-tab 'providers))
  (insert "\n\n" leff-ui-indent)
  (leff-ui-action-button "u" (leff-t 'feeds-btn-update-due)
                         (lambda () (leff-mod-feeds-update-all nil)))
  (insert " ")
  (leff-ui-action-button "U" (leff-t 'feeds-btn-force-refresh)
                         (lambda () (leff-mod-feeds-update-all t)))
  (insert " ")
  (leff-ui-action-button "a" (leff-t 'feeds-btn-add-provider)
                         #'leff-mod-feeds-provider-form)
  (insert "\n\n"))

;;; UI Tab 1: Quotes, Metrics & Weather Charts

(defun leff-mod-feeds--render-fx-provider (provider cache)
  "Render FX quotes table and `leff-charts-line-chart' for PROVIDER."
  (let* ((data (plist-get cache :data))
         (quotes (plist-get data :quotes))
         (base (plist-get data :base))
         (date (plist-get data :date))
         (selected-sym (or (and leff-mod-feeds--selected-quote-series
                                (seq-find (lambda (q)
                                            (string= (plist-get q :symbol)
                                                     leff-mod-feeds--selected-quote-series))
                                          quotes)
                                leff-mod-feeds--selected-quote-series)
                           (and quotes (plist-get (car quotes) :symbol)))))
    (insert leff-ui-indent
            (propertize (leff-t 'feeds-label-updated
                                (or (plist-get cache :fetched-iso) date))
                        'face 'shadow))
    (when (and (integerp (plist-get cache :price-recorded))
               (> (plist-get cache :price-recorded) 0))
      (insert "  |  "
              (propertize (leff-t 'feeds-label-price-note) 'face 'success)))
    (when (plist-get cache :price-warning)
      (insert "\n" leff-ui-indent
              (propertize (leff-t 'feeds-label-price-warn
                                  (plist-get cache :price-warning))
                          'face 'warning)))
    (insert "\n\n")
    ;; Series selector buttons
    (when quotes
      (insert leff-ui-indent
              (propertize (leff-t 'feeds-label-series) 'face 'bold)
              "  ")
      (dolist (q quotes)
        (let ((sym (plist-get q :symbol)))
          (leff-ui-action-button
           nil sym
           (lambda ()
             (setq leff-mod-feeds--selected-quote-series sym)
             (leff-ui-refresh))
           (string= sym selected-sym))
          (insert " ")))
      (insert "\n\n"))
    ;; Line chart for selected quote series
    (when selected-sym
      (let* ((hist (leff-mod-feeds--fx-series-history provider cache selected-sym))
             (q-obj (seq-find (lambda (q) (string= (plist-get q :symbol)
                                                   selected-sym))
                              quotes))
             (pair-lbl (format "%s/%s"
                               (plist-get q-obj :commodity)
                               (plist-get q-obj :price-commodity))))
        (if hist
            (leff-mod-feeds--insert-line-chart
             (list (list :name pair-lbl
                         :values (mapcar #'cdr hist)))
             (mapcar (lambda (pt)
                       (leff-mod-feeds--short-date-label (car pt)))
                     hist)
             (leff-t 'feeds-chart-title-fx
                     (leff-feed-provider-name provider) pair-lbl))
          (insert leff-ui-indent
                  (propertize (leff-t 'feeds-chart-no-history) 'face 'shadow)
                  "\n"))
        (insert "\n")))
    ;; Summary table (ASCII aligned, no Unicode pseudographics)
    (insert leff-ui-indent
            (propertize (leff-t 'feeds-sec-fx-table) 'face 'bold)
            "  (" (or base "") ")\n")
    (insert leff-ui-indent
            (propertize (format "%-10s %-14s %-12s %-12s %s"
                                (leff-t 'feeds-col-series)
                                (leff-t 'feeds-col-latest)
                                (leff-t 'feeds-col-change)
                                (leff-t 'feeds-col-date)
                                (leff-t 'feeds-col-unit))
                        'face 'shadow)
            "\n")
    (leff-ui-separator)
    (dolist (q quotes)
      (let* ((sym (plist-get q :symbol))
             (rate (plist-get q :rate))
             (hist (leff-mod-feeds--fx-series-history provider cache sym))
             (chg (leff-mod-feeds--percent-change-str hist))
             (chg-face (cond
                        ((string-prefix-p "+" chg) 'success)
                        ((string-prefix-p "-" chg) 'error)
                        (t 'shadow)))
             (pair-str (format "1 %s -> %s"
                               (plist-get q :commodity)
                               (plist-get q :price-commodity))))
        (insert leff-ui-indent
                (propertize (format "%-10s " sym) 'face 'bold)
                (propertize (format "%-14s " rate) 'face 'font-lock-constant-face)
                (propertize (format "%-12s " chg) 'face chg-face)
                (propertize (format "%-12s " (or (plist-get q :date) date))
                            'face 'shadow)
                (propertize pair-str 'face 'shadow)
                "\n")))
    (insert "\n")))

(defun leff-mod-feeds--render-weather-provider (provider cache)
  "Render weather statistics and hourly `leff-charts-line-chart' for PROVIDER."
  (let* ((data (plist-get cache :data))
         (labels (plist-get data :labels))
         (values (plist-get data :values))
         (unit (or (plist-get data :unit) "C"))
         (lat (or (plist-get data :latitude) ""))
         (lon (or (plist-get data :longitude) ""))
         (tz (or (plist-get data :timezone) "UTC")))
    (insert leff-ui-indent
            (propertize (leff-t 'feeds-label-coords lat lon tz) 'face 'shadow)
            "  |  "
            (propertize (leff-t 'feeds-label-updated
                                (or (plist-get cache :fetched-iso)
                                    (plist-get data :date)))
                        'face 'shadow)
            "\n")
    (insert leff-ui-indent
            (propertize (leff-t 'feeds-label-temp-stats
                                (or (plist-get data :min) "--") unit
                                (or (plist-get data :avg) "--") unit
                                (or (plist-get data :max) "--") unit)
                        'face 'bold)
            "\n\n")
    (when (and labels values)
      (leff-mod-feeds--insert-line-chart
       (list (list :name (format "%s (%s)" (leff-feed-provider-name provider) unit)
                   :values values))
       labels
       (leff-t 'feeds-chart-title-weather
               (leff-feed-provider-name provider)
               (or (plist-get data :date) (leff-time-today-iso)))))
    (insert "\n")))

(defun leff-mod-feeds--render-numeric-provider (provider cache)
  "Render numeric API metrics and `leff-charts-line-chart' for PROVIDER."
  (let* ((data (plist-get cache :data))
         (points (plist-get data :points))
         (history (plist-get cache :history))
         (date (plist-get data :date))
         (selected-sym (or (and leff-mod-feeds--selected-quote-series
                                (seq-find (lambda (pt)
                                            (string= (plist-get pt :symbol)
                                                     leff-mod-feeds--selected-quote-series))
                                          points)
                                leff-mod-feeds--selected-quote-series)
                           (and points (plist-get (car points) :symbol)))))
    (insert leff-ui-indent
            (propertize (leff-t 'feeds-label-updated
                                (or (plist-get cache :fetched-iso) date))
                        'face 'shadow)
            "\n\n")
    (when (> (length points) 1)
      (insert leff-ui-indent
              (propertize (leff-t 'feeds-label-series) 'face 'bold)
              "  ")
      (dolist (pt points)
        (let ((sym (plist-get pt :symbol)))
          (leff-ui-action-button
           nil sym
           (lambda ()
             (setq leff-mod-feeds--selected-quote-series sym)
             (leff-ui-refresh))
           (string= sym selected-sym))
          (insert " ")))
      (insert "\n\n"))
    (when selected-sym
      (let ((hist (leff-mod-feeds--last-n
                   (cdr (assoc selected-sym history))
                   leff-mod-feeds-chart-max-points)))
        (when hist
          (leff-mod-feeds--insert-line-chart
           (list (list :name selected-sym
                       :values (mapcar #'cdr hist)))
           (mapcar (lambda (h) (leff-mod-feeds--short-date-label (car h))) hist)
           (leff-t 'feeds-chart-title-numeric
                   (format "%s - %s"
                           (leff-feed-provider-name provider)
                           selected-sym)))
          (insert "\n"))))
    (insert leff-ui-indent
            (propertize (leff-t 'feeds-sec-numeric-table) 'face 'bold)
            "\n")
    (insert leff-ui-indent
            (propertize (format "%-18s %-14s %-12s %-12s %s"
                                (leff-t 'feeds-col-series)
                                (leff-t 'feeds-col-latest)
                                (leff-t 'feeds-col-change)
                                (leff-t 'feeds-col-date)
                                (leff-t 'feeds-col-unit))
                        'face 'shadow)
            "\n")
    (leff-ui-separator)
    (dolist (pt points)
      (let* ((sym (plist-get pt :symbol))
             (val (plist-get pt :value))
             (unit (or (plist-get pt :unit) ""))
             (hist (cdr (assoc sym history)))
             (chg (leff-mod-feeds--percent-change-str hist))
             (chg-face (cond
                        ((string-prefix-p "+" chg) 'success)
                        ((string-prefix-p "-" chg) 'error)
                        (t 'shadow))))
        (insert leff-ui-indent
                (propertize (format "%-18s " sym) 'face 'bold)
                (propertize (format "%-14s " val) 'face 'font-lock-constant-face)
                (propertize (format "%-12s " chg) 'face chg-face)
                (propertize (format "%-12s " (or (plist-get pt :date) date))
                            'face 'shadow)
                (propertize unit 'face 'shadow)
                "\n")))
    (insert "\n")))

(defun leff-mod-feeds--render-quotes-tab ()
  "Render the Quotes & Charts tab body."
  (leff-ui-section-header (leff-t 'feeds-sec-quotes))
  (let* ((data-providers
          (seq-filter (lambda (p)
                        (memq (leff-feed-provider-kind p)
                              '(fx-api numeric-api weather-api)))
                      (leff-mod-feeds-list-providers)))
         (selected (or (and leff-mod-feeds--selected-quote-provider
                            (seq-find
                             (lambda (p)
                               (string= (leff-feed-provider-id p)
                                        leff-mod-feeds--selected-quote-provider))
                             data-providers))
                       (car data-providers))))
    (if (null data-providers)
        (insert leff-ui-indent
                (propertize (leff-t 'feeds-empty-quotes) 'face 'shadow)
                "\n")
      ;; Provider switcher row
      (insert leff-ui-indent
              (propertize (leff-t 'feeds-label-provider) 'face 'bold)
              "  ")
      (dolist (p data-providers)
        (let ((pid (leff-feed-provider-id p)))
          (leff-ui-action-button
           nil (leff-feed-provider-name p)
           (lambda ()
             (setq leff-mod-feeds--selected-quote-provider pid
                   leff-mod-feeds--selected-quote-series nil)
             (leff-ui-refresh))
           (and selected (string= pid (leff-feed-provider-id selected))))
          (insert " ")))
      (insert "\n\n")
      (when selected
        (let* ((pid (leff-feed-provider-id selected))
               (cache (leff-mod-feeds-read-cache pid))
               (data (and cache (plist-get cache :data))))
          (insert leff-ui-indent
                  (propertize (leff-feed-provider-name selected) 'face 'bold)
                  "  "
                  (leff-mod-feeds--provider-status-badge selected cache)
                  "  ")
          (leff-ui-action-button
           nil (leff-t 'feeds-btn-fetch)
           (lambda () (leff-mod-feeds-fetch pid t)))
          (insert "\n")
          (when (and cache (plist-get cache :error))
            (insert leff-ui-indent
                    (propertize (leff-t 'feeds-status-error
                                        (plist-get cache :error))
                                'face 'error)
                    "\n"))
          (insert "\n")
          (cond
           ((null data)
            (insert leff-ui-indent
                    (propertize (leff-t 'feeds-empty-quotes) 'face 'shadow)
                    "\n"))
           ((eq (leff-feed-provider-kind selected) 'fx-api)
            (leff-mod-feeds--render-fx-provider selected cache))
           ((eq (leff-feed-provider-kind selected) 'weather-api)
            (leff-mod-feeds--render-weather-provider selected cache))
           (t
            (leff-mod-feeds--render-numeric-provider selected cache))))))))

;;; UI Tab 2: RSS & Atom Feed

(defun leff-mod-feeds--collect-rss-items (rss-providers &optional filter-id)
  "Collect cached RSS/Atom articles across RSS-PROVIDERS sorted newest-first."
  (let ((entries nil))
    (dolist (p rss-providers)
      (let ((pid (leff-feed-provider-id p)))
        (when (or (null filter-id) (string= pid filter-id))
          (let* ((cache (leff-mod-feeds-read-cache pid))
                 (data (and cache (plist-get cache :data)))
                 (source-name (or (let ((ft (plist-get data :feed-title)))
                                    (and (stringp ft)
                                         (not (string-empty-p ft))
                                         ft))
                                  (leff-feed-provider-name p))))
            (dolist (item (plist-get data :items))
              (push (append (list :provider-id pid
                                  :source source-name)
                            item)
                    entries))))))
    (sort entries
          (lambda (a b)
            (string> (or (plist-get a :date) "")
                     (or (plist-get b :date) ""))))))

(defun leff-mod-feeds--render-rss-tab ()
  "Render the RSS/Atom Feed tab body with `eww' article buttons."
  (leff-ui-section-header (leff-t 'feeds-sec-rss))
  (let* ((rss-providers (leff-mod-feeds-list-providers 'rss))
         (filter-id (when (and leff-mod-feeds--selected-rss-provider
                               (seq-find
                                (lambda (p)
                                  (string= (leff-feed-provider-id p)
                                           leff-mod-feeds--selected-rss-provider))
                                rss-providers))
                      leff-mod-feeds--selected-rss-provider)))
    (when rss-providers
      (insert leff-ui-indent
              (propertize (leff-t 'feeds-label-filter) 'face 'bold)
              "  ")
      (leff-ui-action-button
       nil (leff-t 'feeds-btn-all)
       (lambda ()
         (setq leff-mod-feeds--selected-rss-provider nil)
         (leff-ui-refresh))
       (null filter-id))
      (insert " ")
      (dolist (p rss-providers)
        (let ((pid (leff-feed-provider-id p)))
          (leff-ui-action-button
           nil (leff-feed-provider-name p)
           (lambda ()
             (setq leff-mod-feeds--selected-rss-provider pid)
             (leff-ui-refresh))
           (and filter-id (string= pid filter-id)))
          (insert " ")))
      (insert "\n\n"))
    (let ((items (leff-mod-feeds--collect-rss-items rss-providers filter-id)))
      (if (null items)
          (insert leff-ui-indent
                  (propertize (leff-t 'feeds-empty-rss) 'face 'shadow)
                  "\n")
        (dolist (item (leff-mod-feeds--last-n
                       (nreverse (copy-sequence items))
                       leff-mod-feeds-max-rss-items))
          ;; Restore newest-first order by iterating `seq-take' instead:
          (ignore item))
        (let ((visible (if (> (length items) leff-mod-feeds-max-rss-items)
                           (cl-subseq items 0 leff-mod-feeds-max-rss-items)
                         items)))
          (dolist (item visible)
            (let ((title (or (plist-get item :title) ""))
                  (link (or (plist-get item :link) ""))
                  (date (or (plist-get item :date) ""))
                  (source (or (plist-get item :source) ""))
                  (author (or (plist-get item :author) ""))
                  (summary (or (plist-get item :summary) "")))
              (insert leff-ui-indent
                      (propertize (format "[%s] " (if (string-empty-p date)
                                                      "----"
                                                    date))
                                  'face 'shadow)
                      (propertize (format "%s" title) 'face 'bold)
                      "\n")
              (insert leff-ui-indent "  "
                      (propertize source 'face 'font-lock-constant-face))
              (unless (string-empty-p author)
                (insert (propertize (format " - %s" author) 'face 'shadow)))
              (when (leff-mod-feeds--valid-url-p link)
                (insert "  ")
                (leff-ui-action-button
                 nil (leff-t 'feeds-btn-open-eww)
                 (lambda () (leff-mod-feeds-open-article link title))))
              (insert "\n")
              (unless (string-empty-p summary)
                (insert leff-ui-indent "  "
                        (propertize summary 'face 'shadow)
                        "\n"))
              (insert "\n"))))))))

;;; UI Tab 3: Provider Management & Optional Presets

(defun leff-mod-feeds--confirm-delete-provider (provider)
  "Interactively confirm and delete PROVIDER."
  (let ((id (leff-feed-provider-id provider))
        (name (leff-feed-provider-name provider)))
    (when (yes-or-no-p (leff-t 'feeds-confirm-delete name id))
      (leff-mod-feeds-delete-provider id)
      (message "%s" (leff-t 'feeds-msg-provider-deleted name))
      (leff-ui-refresh))))

(defun leff-mod-feeds--render-providers-tab ()
  "Render the Providers Management tab body."
  (leff-ui-section-header (leff-t 'feeds-sec-providers))
  (let ((providers (leff-mod-feeds-load-providers)))
    (if (null providers)
        (insert leff-ui-indent
                (propertize (leff-t 'feeds-empty-providers) 'face 'shadow)
                "\n\n")
      (dolist (p providers)
        (let* ((pid (leff-feed-provider-id p))
               (enabled (leff-feed-provider-enabled-p p))
               (cache (leff-mod-feeds-read-cache pid)))
          (insert leff-ui-indent
                  (propertize (leff-feed-provider-name p) 'face 'bold)
                  "  "
                  (propertize (format "[%s]" pid) 'face 'shadow)
                  "  "
                  (propertize (if enabled
                                  (leff-t 'feeds-status-enabled)
                                (leff-t 'feeds-status-disabled))
                              'face (if enabled 'success 'shadow))
                  "  "
                  (leff-mod-feeds--provider-status-badge p cache)
                  "\n")
          (insert leff-ui-indent "  "
                  (propertize (leff-mod-feeds--kind-label
                               (leff-feed-provider-kind p))
                              'face 'font-lock-constant-face)
                  "  |  "
                  (propertize (leff-t 'feeds-label-interval
                                      (leff-feed-provider-interval-hours p))
                              'face 'shadow)
                  "  |  "
                  (propertize (leff-t 'feeds-label-parser
                                      (leff-mod-feeds--format-parser-spec
                                       (leff-feed-provider-parser p)))
                              'face 'shadow)
                  "\n")
          (insert leff-ui-indent "  "
                  (propertize (leff-t 'feeds-label-url
                                      (leff-feed-provider-url p))
                              'face 'shadow)
                  "\n")
          (insert leff-ui-indent "  ")
          (leff-ui-action-button
           nil (leff-t 'feeds-btn-fetch)
           (lambda () (leff-mod-feeds-fetch pid t)))
          (insert " ")
          (leff-ui-action-button
           nil (leff-t 'feeds-btn-edit)
           (lambda () (leff-mod-feeds-provider-form p)))
          (insert " ")
          (leff-ui-action-button
           nil (if enabled
                   (leff-t 'feeds-btn-disable)
                 (leff-t 'feeds-btn-enable))
           (lambda ()
             (leff-mod-feeds-toggle-provider pid)
             (leff-ui-refresh)))
          (insert " ")
          (leff-ui-action-button
           nil (leff-t 'feeds-btn-clear-cache)
           (lambda ()
             (leff-mod-feeds-clear-cache pid)
             (message "%s" (leff-t 'feeds-msg-cache-cleared pid))
             (leff-ui-refresh)))
          (insert " ")
          (leff-ui-action-button
           nil (leff-t 'feeds-btn-delete)
           (lambda () (leff-mod-feeds--confirm-delete-provider p)))
          (insert "\n\n")))))

  ;; Optional international example presets
  (leff-ui-section-header (leff-t 'feeds-sec-presets))
  (dolist (preset (leff-mod-feeds-presets))
    (let* ((prov (plist-get preset :provider))
           (pid (leff-feed-provider-id prov))
           (desc (leff-t (plist-get preset :description-key)))
           (installed-p (not (null (leff-mod-feeds-get-provider pid)))))
      (insert leff-ui-indent
              (propertize (leff-feed-provider-name prov) 'face 'bold)
              "  "
              (propertize (format "(%s)" (leff-mod-feeds--kind-label
                                          (leff-feed-provider-kind prov)))
                          'face 'shadow)
              "  ")
      (unless installed-p
        (leff-ui-action-button
         nil (leff-t 'feeds-btn-install-preset)
         (lambda ()
           (leff-mod-feeds-install-preset pid)
           (leff-ui-refresh))))
      (insert "\n" leff-ui-indent "  "
              (propertize desc 'face 'shadow)
              "\n\n"))))

;;; Declarative Provider Add/Edit Form (`leff-forms`)

(defun leff-mod-feeds--yes-no-to-bool (val default)
  "Convert form choice string VAL (`yes'/`no') to boolean with DEFAULT."
  (cond
   ((null val) default)
   ((eq val t) t)
   ((stringp val)
    (let ((s (downcase (string-trim val))))
      (cond
       ((member s '("yes" "true" "1" "t")) t)
       ((member s '("no" "false" "0" "nil")) nil)
       (t default))))
   (t default)))

(defun leff-mod-feeds-provider-form (&optional existing)
  "Open a `leff-forms' declarative form to create or edit a feed provider.
When EXISTING (`leff-feed-provider') is supplied, pre-populates fields."
  (interactive)
  (let* ((p (when existing (leff-mod-feeds--ensure-provider existing)))
         (opts (and p (leff-feed-provider-options p)))
         (syms-str (let ((s (plist-get opts :symbols)))
                     (cond
                      ((listp s) (string-join s ", "))
                      ((stringp s) s)
                      (t ""))))
         (yes-no-options (list (cons "yes" (leff-t 'feeds-opt-yes))
                               (cons "no" (leff-t 'feeds-opt-no))))
         (kind-options (list (cons "fx-api" (leff-t 'feeds-kind-fx-api))
                             (cons "numeric-api" (leff-t 'feeds-kind-numeric-api))
                             (cons "weather-api" (leff-t 'feeds-kind-weather-api))
                             (cons "rss" (leff-t 'feeds-kind-rss))))
         (initial
          (list :id (if p (leff-feed-provider-id p) "")
                :name (if p (leff-feed-provider-name p) "")
                :kind (if p (symbol-name (leff-feed-provider-kind p)) "rss")
                :url (if p (leff-feed-provider-url p) "https://")
                :interval-hours (number-to-string
                                 (if p
                                     (leff-feed-provider-interval-hours p)
                                   leff-mod-feeds-default-interval-hours))
                :enabled (if (or (null p) (leff-feed-provider-enabled-p p))
                             "yes" "no")
                :parser (if p
                            (leff-mod-feeds--format-parser-spec
                             (leff-feed-provider-parser p))
                          "rss-atom")
                :base-currency (or (plist-get opts :base-currency) "")
                :symbols syms-str
                :record-prices (if (or (null opts)
                                       (not (plist-member opts :record-prices-p))
                                       (plist-get opts :record-prices-p))
                                   "yes" "no")
                :invert-rates (if (or (null opts)
                                      (not (plist-member opts :invert-p))
                                      (plist-get opts :invert-p))
                                  "yes" "no")
                :latitude (format "%s" (or (plist-get opts :latitude) ""))
                :longitude (format "%s" (or (plist-get opts :longitude) ""))
                :timezone (format "%s" (or (plist-get opts :timezone) ""))
                :series-name (format "%s" (or (plist-get opts :series-name) ""))
                :unit (format "%s" (or (plist-get opts :unit) ""))))
         (fields
          (list
           (list :name 'id
                 :label (leff-t 'feeds-field-id)
                 :type 'text
                 :required t
                 :hint (leff-t 'feeds-field-id-hint))
           (list :name 'name
                 :label (leff-t 'feeds-field-name)
                 :type 'text
                 :required t)
           (list :name 'kind
                 :label (leff-t 'feeds-field-kind)
                 :type 'choice
                 :required t
                 :options kind-options)
           (list :name 'url
                 :label (leff-t 'feeds-field-url)
                 :type 'text
                 :required t
                 :hint (leff-t 'feeds-field-url-hint))
           (list :name 'interval-hours
                 :label (leff-t 'feeds-field-interval)
                 :type 'number
                 :required t
                 :positive t)
           (list :name 'enabled
                 :label (leff-t 'feeds-field-enabled)
                 :type 'choice
                 :options yes-no-options)
           (list :name 'parser
                 :label (leff-t 'feeds-field-parser)
                 :type 'text
                 :hint (leff-t 'feeds-field-parser-hint))
           (list :name 'base-currency
                 :label (leff-t 'feeds-field-base-currency)
                 :type 'text)
           (list :name 'symbols
                 :label (leff-t 'feeds-field-symbols)
                 :type 'text)
           (list :name 'record-prices
                 :label (leff-t 'feeds-field-record-prices)
                 :type 'choice
                 :options yes-no-options)
           (list :name 'invert-rates
                 :label (leff-t 'feeds-field-invert-rates)
                 :type 'choice
                 :options yes-no-options)
           (list :name 'latitude
                 :label (leff-t 'feeds-field-latitude)
                 :type 'text)
           (list :name 'longitude
                 :label (leff-t 'feeds-field-longitude)
                 :type 'text)
           (list :name 'timezone
                 :label (leff-t 'feeds-field-timezone)
                 :type 'text)
           (list :name 'series-name
                 :label (leff-t 'feeds-field-series-name)
                 :type 'text)
           (list :name 'unit
                 :label (leff-t 'feeds-field-unit)
                 :type 'text))))
    (leff-forms-open
     (if p
         (leff-t 'feeds-form-title-edit (leff-feed-provider-name p))
       (leff-t 'feeds-form-title-new))
     fields
     :initial initial
     :description (leff-t 'feeds-form-desc)
     :validate
     (lambda (values)
       (let ((errs nil)
             (id (leff-mod-feeds--sanitize-id (leff-forms-get values 'id "")))
             (url (string-trim (format "%s" (or (leff-forms-get values 'url "") "")))))
         (when (string-empty-p id)
           (push (cons 'id (leff-t 'feeds-err-invalid-id)) errs))
         (unless (leff-mod-feeds--valid-url-p url)
           (push (cons 'url (leff-t 'feeds-err-invalid-url url)) errs))
         (nreverse errs)))
     :on-submit
     (lambda (values)
       (let* ((id (leff-mod-feeds--sanitize-id (leff-forms-get values 'id "")))
              (name (string-trim (format "%s" (leff-forms-get values 'name id))))
              (kind (leff-mod-feeds--normalize-kind
                     (leff-forms-get values 'kind "rss")))
              (url (string-trim (format "%s" (leff-forms-get values 'url ""))))
              (interval (leff-mod-feeds--normalize-interval
                         (leff-forms-get values 'interval-hours
                                         leff-mod-feeds-default-interval-hours)))
              (enabled (leff-mod-feeds--yes-no-to-bool
                        (leff-forms-get values 'enabled "yes") t))
              (parser (leff-mod-feeds--parse-parser-spec
                       (leff-forms-get values 'parser "") kind))
              (new-opts (copy-tree (or opts nil)))
              (base-cur (string-trim
                         (format "%s" (or (leff-forms-get values 'base-currency "") ""))))
              (raw-syms (string-trim
                         (format "%s" (or (leff-forms-get values 'symbols "") ""))))
              (syms-list (when (not (string-empty-p raw-syms))
                           (mapcar (lambda (s) (upcase (string-trim s)))
                                   (split-string raw-syms "[,; \t]+" t))))
              (rec-p (leff-mod-feeds--yes-no-to-bool
                      (leff-forms-get values 'record-prices "yes") t))
              (inv-p (leff-mod-feeds--yes-no-to-bool
                      (leff-forms-get values 'invert-rates "yes") t))
              (lat (string-trim (format "%s" (or (leff-forms-get values 'latitude "") ""))))
              (lon (string-trim (format "%s" (or (leff-forms-get values 'longitude "") ""))))
              (tz (string-trim (format "%s" (or (leff-forms-get values 'timezone "") ""))))
              (sname (string-trim (format "%s" (or (leff-forms-get values 'series-name "") ""))))
              (unit (string-trim (format "%s" (or (leff-forms-get values 'unit "") "")))))
         (cond
          ((eq kind 'fx-api)
           (setq new-opts (plist-put new-opts :base-currency (upcase base-cur)))
           (setq new-opts (plist-put new-opts :symbols syms-list))
           (setq new-opts (plist-put new-opts :record-prices-p rec-p))
           (setq new-opts (plist-put new-opts :invert-p inv-p)))
          ((eq kind 'weather-api)
           (setq new-opts (plist-put new-opts :latitude
                                     (if (string-empty-p lat) "0.0" lat)))
           (setq new-opts (plist-put new-opts :longitude
                                     (if (string-empty-p lon) "0.0" lon)))
           (setq new-opts (plist-put new-opts :timezone
                                     (if (string-empty-p tz) "auto" tz)))
           (unless (string-empty-p unit)
             (setq new-opts (plist-put new-opts :unit unit))))
          ((eq kind 'numeric-api)
           (unless (string-empty-p sname)
             (setq new-opts (plist-put new-opts :series-name sname)))
           (unless (string-empty-p unit)
             (setq new-opts (plist-put new-opts :unit unit)))))
         (let ((prov (leff-feed-provider-create
                      :id id
                      :name name
                      :kind kind
                      :url url
                      :interval-hours interval
                      :enabled-p enabled
                      :parser parser
                      :options new-opts)))
           (leff-mod-feeds-upsert-provider prov)
           (message "%s" (leff-t 'feeds-msg-provider-saved name))
           (leff-mod-feeds-open-providers))))
     :on-cancel
     (lambda ()
       (leff-mod-feeds-open)))))

;;; Main Screen Entry Points & Contextual Help

(defun leff-mod-feeds--render-screen (tab)
  "Render the LEFF Feeds screen on TAB (`quotes', `rss', or `providers')."
  (setq leff-mod-feeds--active-tab tab)
  (leff-ui-render
   'feeds
   (leff-t 'feeds-title)
   (lambda ()
     (leff-mod-feeds--insert-toolbar)
     (cond
      ((eq leff-mod-feeds--active-tab 'rss)
       (leff-mod-feeds--render-rss-tab))
      ((eq leff-mod-feeds--active-tab 'providers)
       (leff-mod-feeds--render-providers-tab))
      (t
       (leff-mod-feeds--render-quotes-tab))))
   (list (cons "1" #'leff-mod-feeds-open-quotes)
         (cons "2" #'leff-mod-feeds-open-rss)
         (cons "3" #'leff-mod-feeds-open-providers)
         (cons "u" (lambda () (leff-mod-feeds-update-all nil)))
         (cons "U" (lambda () (leff-mod-feeds-update-all t)))
         (cons "a" #'leff-mod-feeds-provider-form))))

;;;###autoload
(defun leff-mod-feeds-open-quotes ()
  "Open the Feeds module on the Quotes & Charts tab."
  (interactive)
  (leff-mod-feeds--render-screen 'quotes))

;;;###autoload
(defun leff-mod-feeds-open-rss ()
  "Open the Feeds module on the RSS Feed tab."
  (interactive)
  (leff-mod-feeds--render-screen 'rss))

;;;###autoload
(defun leff-mod-feeds-open-providers ()
  "Open the Feeds module on the Providers Management tab."
  (interactive)
  (leff-mod-feeds--render-screen 'providers))

;;;###autoload
(defun leff-mod-feeds-open ()
  "Open the LEFF Feeds, Quotes & RSS screen on the active tab."
  (interactive)
  (leff-mod-feeds--render-screen (or leff-mod-feeds--active-tab 'quotes)))

(leff-ui-register-help
 'feeds
 (lambda ()
   (leff-t 'feeds-help-body)))

(provide 'leff-mod-feeds)

;;; leff-mod-feeds.el ends here
