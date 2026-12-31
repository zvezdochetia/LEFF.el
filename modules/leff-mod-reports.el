;;; leff-mod-reports.el --- Counterparties and financial statement analysis for LEFF -*- lexical-binding: t; -*-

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

;; Counterparty cards, manual entry of financial statements under IFRS
;; (default priority), FSBU/RSBU, and any user-registered accounting
;; standard, plus express financial ratio analysis inside `*LEFF*'.
;;
;; Features:
;; - Vault-backed persistence (`reports/counterparties.eld') via `leff-vault'.
;; - Extensible accounting standards registry (`leff-reports-standards' and
;;   `leff-reports-register-standard') mapping any standard to a canonical
;;   financial statement model.
;; - Interactive forms via `leff-forms' with `leff-math-parse' validation.
;; - Import/export of counterparty statements via `leff-io'.
;; - Exact ratio analysis via `leff-math-ratio' and `leff-math-percent'
;;   (zero-division safe, no floating-point arithmetic):
;;   Liquidity, Solvency & Debt, Profitability, and Earnings Quality.
;; - Visual analysis card with `leff-charts-kpi-cards',
;;   `leff-charts-risk-badge', `leff-charts-line-chart', direct navigation
;;   to `; client:<id>' transactions, and `:report-updated' bus events with
;;   alert flags for `leff-mod-risk'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'leff-i18n)
(require 'leff-math)
(require 'leff-vault)
(require 'leff-io)
(require 'leff-bus)
(require 'leff-ui)
(require 'leff-forms)
(require 'leff-charts)

(declare-function leff-forms-open "leff-forms" (&rest args))
(declare-function leff-mod-finance-open-journal "leff-mod-finance" (&optional filter))

;;; Customization

(defgroup leff-mod-reports nil
  "Counterparty cards and financial statement analysis for LEFF."
  :group 'leff
  :prefix "leff-mod-reports-")

(defcustom leff-mod-reports-vault-path "reports/counterparties.eld"
  "Logical `leff-vault' path for storing counterparties and reports."
  :type 'string
  :group 'leff-mod-reports)

(defcustom leff-mod-reports-default-standard 'ifrs
  "Default accounting standard symbol used for new financial statements."
  :type 'symbol
  :group 'leff-mod-reports)

(defcustom leff-mod-reports-default-export-dir "exports/"
  "Default logical `leff-vault' directory for report exports."
  :type 'string
  :group 'leff-mod-reports)

;;; Localization

(leff-i18n-register-dict
 'en
 '((rep-subtitle              . "Counterparty cards, financial statements, and express ratio analysis")
   (rep-empty                 . "No counterparties added yet.")
   (rep-no-reports            . "No financial statements entered for this counterparty yet.")
   (rep-id                    . "Counterparty ID (for ; client:<id>)")
   (rep-id-hint               . "Lowercase Latin letters, digits, hyphens (e.g. acme-corp)")
   (rep-name                  . "Name")
   (rep-contacts              . "Contacts")
   (rep-notes                 . "Notes")
   (rep-period                . "Reporting Period")
   (rep-period-hint           . "e.g. 2025 or 2026-Q3")
   (rep-currency              . "Currency")
   (rep-periods               . "Periods")
   (rep-latest-period         . "Latest")
   (rep-add-report            . "Add Statement")
   (rep-edit-report           . "Edit Statement")
   (rep-delete-report         . "Delete Statement")
   (rep-edit-counterparty     . "Edit Counterparty")
   (rep-delete-counterparty   . "Delete Counterparty")
   (rep-open-transactions     . "Transactions (; client:%s)")
   (rep-export-report         . "Export Statements")
   (rep-import-report         . "Import Statements")
   (rep-confirm-delete-cp     . "Delete counterparty %s and all its statements? ")
   (rep-confirm-delete-rep    . "Delete statement for period %s? ")
   (rep-err-id-required       . "Counterparty ID is required.")
   (rep-err-id-exists         . "Counterparty with ID '%s' already exists.")
   (rep-err-name-required     . "Counterparty name is required.")
   (rep-err-period-required   . "Reporting period is required.")
   (rep-err-unknown-standard  . "Unknown accounting standard: %s")
   (rep-err-finance-missing   . "Finance module is not loaded.")
   (rep-err-import-empty      . "No valid report rows found in the imported file.")
   (rep-std-ifrs              . "IFRS (International Financial Reporting Standards)")
   (rep-std-fsbu              . "FSBU / RSBU (Russian Accounting Standards)")
   (rep-sec-balance           . "Statement of Financial Position (Balance Sheet)")
   (rep-sec-pnl               . "Statement of Profit or Loss")
   (rep-sec-cf                . "Cash Flow")
   (rep-f-non-current-assets  . "Non-Current Assets")
   (rep-f-current-assets      . "Current Assets")
   (rep-f-cash                . "Cash & Cash Equivalents")
   (rep-f-inventory           . "Inventories")
   (rep-f-receivables         . "Trade Receivables")
   (rep-f-equity              . "Total Equity")
   (rep-f-non-current-liab    . "Non-Current Liabilities")
   (rep-f-current-liab        . "Current Liabilities")
   (rep-f-revenue             . "Revenue")
   (rep-f-cogs                . "Cost of Sales (COGS)")
   (rep-f-ebit                . "Operating Profit (EBIT)")
   (rep-f-finance-costs       . "Finance Costs (Interest)")
   (rep-f-net-profit          . "Net Profit / Loss")
   (rep-f-ocf                 . "Operating Cash Flow (OCF)")
   (rep-fsbu-s1               . "Section I. Non-Current Assets (1100)")
   (rep-fsbu-s2               . "Section II. Current Assets (1200)")
   (rep-fsbu-inv              . "Inventories (1210)")
   (rep-fsbu-rec              . "Receivables (1230)")
   (rep-fsbu-cash             . "Cash & Equivalents (1250)")
   (rep-fsbu-s3               . "Section III. Equity & Reserves (1300)")
   (rep-fsbu-s4               . "Section IV. Long-Term Liabilities (1400)")
   (rep-fsbu-s5               . "Section V. Short-Term Liabilities (1500)")
   (rep-fsbu-2110             . "Revenue (2110)")
   (rep-fsbu-2120             . "Cost of Sales (2120)")
   (rep-fsbu-2200             . "Operating Profit / EBIT (2200)")
   (rep-fsbu-2330             . "Interest Payable (2330)")
   (rep-fsbu-2400             . "Net Profit / Loss (2400)")
   (rep-fsbu-4100             . "Operating Cash Flow (4100)")
   (rep-ratios-title          . "Express Financial Analysis")
   (rep-quality               . "Earnings Quality")
   (rep-m-current-ratio       . "Current Ratio")
   (rep-m-quick-ratio         . "Quick Ratio")
   (rep-m-cash-ratio          . "Cash Ratio")
   (rep-m-debt-to-equity      . "Debt-to-Equity")
   (rep-m-autonomy            . "Equity Ratio (Autonomy)")
   (rep-m-interest-cov        . "Interest Coverage (EBIT/Int)")
   (rep-m-gross-margin        . "Gross Margin")
   (rep-m-operating-margin    . "Operating Margin")
   (rep-m-net-margin          . "Net Margin")
   (rep-m-roa                 . "ROA (Return on Assets)")
   (rep-m-roe                 . "ROE (Return on Equity)")
   (rep-m-ocf-to-net          . "OCF / Net Profit")
   (rep-col-metric            . "Indicator")
   (rep-col-value             . "Value")
   (rep-col-risk              . "Risk Indicator")
   (rep-kpi-debt              . "Total Debt")
   (rep-kpi-risk              . "Risk Score")
   (rep-chart-dynamics        . "Revenue, Net Profit & Debt Dynamics")
   (rep-series-revenue        . "Revenue")
   (rep-series-profit         . "Net Profit")
   (rep-series-debt           . "Total Debt")
   (rep-alerts-title          . "Active Risk Alerts")
   (rep-alerts-none           . "No critical risk flags for this period.")
   (rep-alert-low-liquidity   . "Low liquidity (Current Ratio < 1.0)")
   (rep-alert-high-leverage   . "High leverage (Debt-to-Equity > 2.0)")
   (rep-alert-low-autonomy    . "Low financial autonomy (Equity Ratio < 0.30)")
   (rep-alert-weak-coverage   . "Weak interest coverage (EBIT / Finance Costs < 1.5)")
   (rep-alert-net-loss        . "Negative net profit (loss-making period)")
   (rep-alert-negative-ocf    . "Negative operating cash flow (OCF < 0)")
   (rep-alert-negative-equity . "Negative equity (insolvency risk)")
   (rep-alert-low-quality     . "Low earnings quality (OCF / Net Profit < 0.5)")
   (rep-export-path           . "Vault export path")
   (rep-export-format         . "Format")
   (rep-import-path           . "Vault import path")
   (rep-exported-ok           . "Exported statements to %s")
   (rep-imported-ok           . "Imported %d statement(s) for %s")
   (rep-choose-standard       . "Select Accounting Standard")
   (rep-help-body             . "Manage counterparties, enter IFRS/FSBU statements, and inspect automated ratio analysis. Use 'a' to add a counterparty, 'r' to add a statement, 'e' to export, 'i' to import, and 't' to open tagged transactions.")))

(leff-i18n-register-dict
 'ru
 '((rep-subtitle              . "Карточки контрагентов, финансовая отчётность и экспресс-анализ")
   (rep-empty                 . "Контрагенты пока не добавлены.")
   (rep-no-reports            . "Для этого контрагента отчётность ещё не введена.")
   (rep-id                    . "ID контрагента (для ; client:<id>)")
   (rep-id-hint               . "Строчные латинские буквы, цифры, дефис (например, acme-corp)")
   (rep-name                  . "Наименование")
   (rep-contacts              . "Контакты")
   (rep-notes                 . "Заметки")
   (rep-period                . "Отчётный период")
   (rep-period-hint           . "Например: 2025 или 2026-Q3")
   (rep-currency              . "Валюта")
   (rep-periods               . "Периоды")
   (rep-latest-period         . "Последний")
   (rep-add-report            . "Добавить отчёт")
   (rep-edit-report           . "Изменить отчёт")
   (rep-delete-report         . "Удалить отчёт")
   (rep-edit-counterparty     . "Изменить контрагента")
   (rep-delete-counterparty   . "Удалить контрагента")
   (rep-open-transactions     . "Операции (; client:%s)")
   (rep-export-report         . "Экспорт отчётности")
   (rep-import-report         . "Импорт отчётности")
   (rep-confirm-delete-cp     . "Удалить контрагента %s и всю его отчётность? ")
   (rep-confirm-delete-rep    . "Удалить отчёт за период %s? ")
   (rep-err-id-required       . "Требуется указать ID контрагента.")
   (rep-err-id-exists         . "Контрагент с ID '%s' уже существует.")
   (rep-err-name-required     . "Требуется указать наименование контрагента.")
   (rep-err-period-required   . "Требуется указать отчётный период.")
   (rep-err-unknown-standard  . "Неизвестный стандарт отчётности: %s")
   (rep-err-finance-missing   . "Модуль финансов не загружен.")
   (rep-err-import-empty      . "В импортируемом файле не найдено корректных строк отчётности.")
   (rep-std-ifrs              . "МСФО (Международные стандарты финансовой отчётности)")
   (rep-std-fsbu              . "ФСБУ / РСБУ (Российские стандарты бухучёта)")
   (rep-sec-balance           . "Отчёт о финансовом положении (Баланс)")
   (rep-sec-pnl               . "Отчёт о финансовых результатах (ОФР)")
   (rep-sec-cf                . "Денежный поток")
   (rep-f-non-current-assets  . "Внеоборотные активы")
   (rep-f-current-assets      . "Оборотные активы")
   (rep-f-cash                . "Денежные средства")
   (rep-f-inventory           . "Запасы")
   (rep-f-receivables         . "Дебиторская задолженность")
   (rep-f-equity              . "Капитал")
   (rep-f-non-current-liab    . "Долгосрочные обязательства")
   (rep-f-current-liab        . "Краткосрочные обязательства")
   (rep-f-revenue             . "Выручка")
   (rep-f-cogs                . "Себестоимость")
   (rep-f-ebit                . "Операционная прибыль (EBIT)")
   (rep-f-finance-costs       . "Финансовые расходы (Проценты)")
   (rep-f-net-profit          . "Чистая прибыль / убыток")
   (rep-f-ocf                 . "Операционный денежный поток (OCF)")
   (rep-fsbu-s1               . "Раздел I. Внеоборотные активы (1100)")
   (rep-fsbu-s2               . "Раздел II. Оборотные активы (1200)")
   (rep-fsbu-inv              . "Запасы (1210)")
   (rep-fsbu-rec              . "Дебиторская задолженность (1230)")
   (rep-fsbu-cash             . "Денежные средства и эквиваленты (1250)")
   (rep-fsbu-s3               . "Раздел III. Капитал и резервы (1300)")
   (rep-fsbu-s4               . "Раздел IV. Долгосрочные обязательства (1400)")
   (rep-fsbu-s5               . "Раздел V. Краткосрочные обязательства (1500)")
   (rep-fsbu-2110             . "Выручка (2110)")
   (rep-fsbu-2120             . "Себестоимость продаж (2120)")
   (rep-fsbu-2200             . "Прибыль от продаж / EBIT (2200)")
   (rep-fsbu-2330             . "Проценты к уплате (2330)")
   (rep-fsbu-2400             . "Чистая прибыль / убыток (2400)")
   (rep-fsbu-4100             . "Операционный денежный поток (4100)")
   (rep-ratios-title          . "Экспресс-анализ коэффициентов")
   (rep-quality               . "Качество прибыли")
   (rep-m-current-ratio       . "Текущая ликвидность (Current Ratio)")
   (rep-m-quick-ratio         . "Быстрая ликвидность (Quick Ratio)")
   (rep-m-cash-ratio          . "Абсолютная ликвидность (Cash Ratio)")
   (rep-m-debt-to-equity      . "Долг / Капитал (Debt-to-Equity)")
   (rep-m-autonomy            . "Коэффициент автономии")
   (rep-m-interest-cov        . "Покрытие процентов (EBIT / Проценты)")
   (rep-m-gross-margin        . "Валовая рентабельность")
   (rep-m-operating-margin    . "Операционная рентабельность")
   (rep-m-net-margin          . "Чистая рентабельность")
   (rep-m-roa                 . "ROA (Рентабельность активов)")
   (rep-m-roe                 . "ROE (Рентабельность капитала)")
   (rep-m-ocf-to-net          . "OCF / Чистая прибыль")
   (rep-col-metric            . "Показатель")
   (rep-col-value             . "Значение")
   (rep-col-risk              . "Индикатор риска")
   (rep-kpi-debt              . "Общий долг")
   (rep-kpi-risk              . "Уровень риска")
   (rep-chart-dynamics        . "Динамика выручки, прибыли и долга")
   (rep-series-revenue        . "Выручка")
   (rep-series-profit         . "Чистая прибыль")
   (rep-series-debt           . "Общий долг")
   (rep-alerts-title          . "Флаги тревоги")
   (rep-alerts-none           . "Критических флагов риска за выбранный период нет.")
   (rep-alert-low-liquidity   . "Низкая ликвидность (Текущая < 1.0)")
   (rep-alert-high-leverage   . "Высокая долговая нагрузка (Долг/Капитал > 2.0)")
   (rep-alert-low-autonomy    . "Низкая финансовая автономия (< 0.30)")
   (rep-alert-weak-coverage   . "Слабое покрытие процентов (EBIT / Проценты < 1.5)")
   (rep-alert-net-loss        . "Убыточный период (Чистая прибыль < 0)")
   (rep-alert-negative-ocf    . "Отрицательный операционный поток (OCF < 0)")
   (rep-alert-negative-equity . "Отрицательный капитал (риск неплатёжеспособности)")
   (rep-alert-low-quality     . "Низкое качество прибыли (OCF / Чистая прибыль < 0.5)")
   (rep-export-path           . "Путь экспорта в хранилище")
   (rep-export-format         . "Формат")
   (rep-import-path           . "Путь импорта в хранилище")
   (rep-exported-ok           . "Отчётность экспортирована в %s")
   (rep-imported-ok           . "Импортировано отчётов: %d для %s")
   (rep-choose-standard       . "Выберите стандарт отчётности")
   (rep-help-body             . "Управление карточками контрагентов, ввод отчётности по МСФО/ФСБУ и экспресс-анализ. Клавиши: 'a' — добавить контрагента, 'r' — добавить отчёт, 'e' — экспорт, 'i' — импорт, 't' — перейти к операциям с тегом.")))

;;; Internal State

(defvar leff-mod-reports--current-cp-id nil
  "Currently selected counterparty ID in `*LEFF*'.")

(defvar leff-mod-reports--current-period nil
  "Currently selected reporting period string for the active counterparty.")

;;; Canonical Model & Extensible Standards Registry

(defconst leff-reports-canonical-keys
  '(non-current-assets
    current-assets
    cash
    inventory
    receivables
    equity
    non-current-liabilities
    current-liabilities
    revenue
    cogs
    ebit
    finance-costs
    net-profit
    ocf)
  "Ordered list of canonical financial statement field symbols.")

(defvar leff-reports-standards nil
  "Registry alist of accounting standards: `((SYM . SPEC) ...)'.
Each SPEC is a plist with keys:
- `:name'   — i18n key symbol or display string.
- `:fields' — list of field plists `(:key SYM :label KEY-OR-STR :section SYM)'.
- `:map-fn' — function `(RAW-ALIST) -> CANONICAL-ALIST' mapping raw field
              values (strings or Calc numbers) to canonical keys.")

(defun leff-reports-register-standard (sym spec)
  "Register or update accounting standard SYM with specification SPEC.
SYM must be a non-nil symbol (for example `ifrs' or `fsbu').
SPEC must be a plist containing `:name', `:fields', and `:map-fn'.
Returns SYM."
  (unless (and (symbolp sym) (not (memq sym '(nil t))))
    (signal 'wrong-type-argument (list 'symbolp sym)))
  (unless (and (listp spec) (plist-get spec :fields))
    (signal 'wrong-type-argument (list 'plistp spec)))
  (let ((existing (assq sym leff-reports-standards)))
    (if existing
        (setcdr existing spec)
      (setq leff-reports-standards
            (append leff-reports-standards (list (cons sym spec))))))
  sym)

(defun leff-reports-get-standard (sym)
  "Return the specification plist for accounting standard SYM, or nil."
  (cdr (assq sym leff-reports-standards)))

(defun leff-reports-list-standards ()
  "Return the list of registered accounting standard symbols."
  (mapcar #'car leff-reports-standards))

(defun leff-reports-standard-label (sym)
  "Return the localized display label for accounting standard SYM."
  (let* ((spec (leff-reports-get-standard sym))
         (name (plist-get spec :name)))
    (cond
     ((symbolp name) (leff-t name))
     ((stringp name) name)
     (t (upcase (symbol-name sym))))))

(defun leff-reports--resolve-label (label)
  "Resolve LABEL (i18n symbol or string) to a localized string."
  (cond
   ((symbolp label) (leff-t label))
   ((stringp label) label)
   (t "")))

(defun leff-reports--raw-get-num (raw key)
  "Fetch KEY from RAW alist and parse it into a Calc number, or 0."
  (let ((val (cdr (assq key raw))))
    (cond
     ((null val) 0)
     ((and (stringp val) (string-empty-p (string-trim val))) 0)
     (t (or (leff-math-parse val t) 0)))))

(defun leff-reports--num-to-string (val)
  "Format Calc number VAL into a lossless plain decimal string for storage."
  (let ((n (or (leff-math-parse val t) 0)))
    (if (leff-math-equal-p n (leff-math-round n 0))
        (leff-math-format n 0 "" ".")
      (leff-math-format n 2 "" "."))))

(defun leff-reports--map-ifrs (raw)
  "Map IFRS RAW alist to canonical financial statement alist."
  (mapcar (lambda (k)
            (cons k (leff-reports--num-to-string
                     (leff-reports--raw-get-num raw k))))
          leff-reports-canonical-keys))

(defun leff-reports--map-fsbu (raw)
  "Map FSBU/RSBU RAW alist (sections I-V, P&L 2110-2400) to canonical alist."
  (let ((mapping '((non-current-assets      . s1-non-current-assets)
                   (current-assets          . s2-current-assets)
                   (cash                    . s2-cash)
                   (inventory               . s2-inventory)
                   (receivables             . s2-receivables)
                   (equity                  . s3-equity)
                   (non-current-liabilities . s4-long-term-liabilities)
                   (current-liabilities     . s5-short-term-liabilities)
                   (revenue                 . l2110-revenue)
                   (cogs                    . l2120-cogs)
                   (ebit                    . l2200-ebit)
                   (finance-costs           . l2330-interest)
                   (net-profit              . l2400-net-profit)
                   (ocf                     . l4100-ocf))))
    (mapcar (lambda (pair)
              (cons (car pair)
                    (leff-reports--num-to-string
                     (leff-reports--raw-get-num raw (cdr pair)))))
            mapping)))

;; Register built-in IFRS standard (default priority)
(leff-reports-register-standard
 'ifrs
 (list :name 'rep-std-ifrs
       :fields '((:key non-current-assets      :label rep-f-non-current-assets :section balance)
                 (:key current-assets          :label rep-f-current-assets     :section balance)
                 (:key cash                    :label rep-f-cash               :section balance)
                 (:key inventory               :label rep-f-inventory          :section balance)
                 (:key receivables             :label rep-f-receivables        :section balance)
                 (:key equity                  :label rep-f-equity             :section balance)
                 (:key non-current-liabilities :label rep-f-non-current-liab   :section balance)
                 (:key current-liabilities     :label rep-f-current-liab       :section balance)
                 (:key revenue                 :label rep-f-revenue            :section pnl)
                 (:key cogs                    :label rep-f-cogs               :section pnl)
                 (:key ebit                    :label rep-f-ebit               :section pnl)
                 (:key finance-costs           :label rep-f-finance-costs      :section pnl)
                 (:key net-profit              :label rep-f-net-profit         :section pnl)
                 (:key ocf                     :label rep-f-ocf                :section cf))
       :map-fn #'leff-reports--map-ifrs))

;; Register built-in FSBU/RSBU standard
(leff-reports-register-standard
 'fsbu
 (list :name 'rep-std-fsbu
       :fields '((:key s1-non-current-assets     :label rep-fsbu-s1   :section balance)
                 (:key s2-current-assets         :label rep-fsbu-s2   :section balance)
                 (:key s2-inventory              :label rep-fsbu-inv  :section balance)
                 (:key s2-receivables            :label rep-fsbu-rec  :section balance)
                 (:key s2-cash                   :label rep-fsbu-cash :section balance)
                 (:key s3-equity                 :label rep-fsbu-s3   :section balance)
                 (:key s4-long-term-liabilities  :label rep-fsbu-s4   :section balance)
                 (:key s5-short-term-liabilities :label rep-fsbu-s5   :section balance)
                 (:key l2110-revenue             :label rep-fsbu-2110 :section pnl)
                 (:key l2120-cogs                :label rep-fsbu-2120 :section pnl)
                 (:key l2200-ebit                :label rep-fsbu-2200 :section pnl)
                 (:key l2330-interest            :label rep-fsbu-2330 :section pnl)
                 (:key l2400-net-profit          :label rep-fsbu-2400 :section pnl)
                 (:key l4100-ocf                 :label rep-fsbu-4100 :section cf))
       :map-fn #'leff-reports--map-fsbu))

(defun leff-reports-canonicalize (standard raw-alist)
  "Convert RAW-ALIST under accounting STANDARD to a canonical alist.
Signals an error if STANDARD is not registered."
  (let ((spec (leff-reports-get-standard standard)))
    (unless spec
      (error "%s" (leff-t 'rep-err-unknown-standard standard)))
    (let ((map-fn (plist-get spec :map-fn)))
      (if (functionp map-fn)
          (funcall map-fn raw-alist)
        (leff-reports--map-ifrs raw-alist)))))

;;; Vault Persistence (`reports/counterparties.eld')

(defun leff-mod-reports--slugify-id (str)
  "Normalize STR into a safe counterparty ID slug for `; client:<id>'."
  (let* ((trimmed (string-trim (downcase (or str ""))))
         (clean (replace-regexp-in-string "[^a-z0-9_-]+" "-" trimmed))
         (collapsed (replace-regexp-in-string "-+" "-" clean)))
    (replace-regexp-in-string "\\`-\\|-\\'" "" collapsed)))

(defun leff-mod-reports-load-counterparties ()
  "Load the list of counterparties from `leff-mod-reports-vault-path'."
  (if (not (leff-vault-exists-p leff-mod-reports-vault-path))
      nil
    (let* ((text (leff-vault-read-string leff-mod-reports-vault-path))
           (trimmed (string-trim (or text ""))))
      (if (string-empty-p trimmed)
          nil
        (let ((data (car (read-from-string trimmed))))
          (cond
           ((and (listp data) (plist-get data :counterparties))
            (plist-get data :counterparties))
           ((listp data) data)
           (t nil)))))))

(defun leff-mod-reports-save-counterparties (counterparties)
  "Persist COUNTERPARTIES list to `leff-mod-reports-vault-path' via `leff-vault'."
  (let* ((payload (list :version 1 :counterparties counterparties))
         (print-length nil)
         (print-level nil)
         (serialized (concat ";; LEFF Counterparties & Financial Statements\n"
                             (prin1-to-string payload)
                             "\n")))
    (leff-vault-write-string leff-mod-reports-vault-path serialized)
    counterparties))

(defun leff-mod-reports-get-counterparty (cp-id &optional counterparties)
  "Find counterparty plist with `:id' equal to CP-ID."
  (let ((list (or counterparties (leff-mod-reports-load-counterparties))))
    (cl-find cp-id list :key (lambda (cp) (plist-get cp :id)) :test #'equal)))

(defun leff-mod-reports--sort-reports (reports)
  "Return REPORTS sorted ascending by `:period' string."
  (sort (copy-sequence reports)
        (lambda (a b)
          (string< (or (plist-get a :period) "")
                   (or (plist-get b :period) "")))))

(defun leff-mod-reports-upsert-counterparty (cp-plist)
  "Insert or update CP-PLIST in vault storage.  Returns updated CP-PLIST."
  (let* ((cps (leff-mod-reports-load-counterparties))
         (id (plist-get cp-plist :id))
         (replaced nil)
         (updated
          (mapcar (lambda (item)
                    (if (equal (plist-get item :id) id)
                        (progn (setq replaced t) cp-plist)
                      item))
                  cps)))
    (unless replaced
      (setq updated (append updated (list cp-plist))))
    (leff-mod-reports-save-counterparties updated)
    cp-plist))

(defun leff-mod-reports-delete-counterparty (cp-id)
  "Delete counterparty CP-ID from vault storage."
  (let* ((cps (leff-mod-reports-load-counterparties))
         (filtered (cl-remove-if (lambda (cp) (equal (plist-get cp :id) cp-id))
                                 cps)))
    (leff-mod-reports-save-counterparties filtered)
    (when (equal leff-mod-reports--current-cp-id cp-id)
      (setq leff-mod-reports--current-cp-id nil
            leff-mod-reports--current-period nil))
    filtered))

(defun leff-mod-reports-upsert-report (cp-id report-plist)
  "Insert or replace REPORT-PLIST (matched by `:period') for counterparty CP-ID.
Publishes `:report-updated' on `leff-bus' with analysis summary and alert flags."
  (let* ((cps (leff-mod-reports-load-counterparties))
         (cp (leff-mod-reports-get-counterparty cp-id cps)))
    (unless cp
      (error "%s" (leff-t 'err-not-found)))
    (let* ((period (plist-get report-plist :period))
           (existing (plist-get cp :reports))
           (others (cl-remove-if (lambda (r) (equal (plist-get r :period) period))
                                 existing))
           (sorted (leff-mod-reports--sort-reports (cons report-plist others)))
           (new-cp (plist-put (copy-sequence cp) :reports sorted)))
      (leff-mod-reports-upsert-counterparty new-cp)
      (leff-mod-reports--publish-update new-cp report-plist)
      new-cp)))

(defun leff-mod-reports-delete-report (cp-id period)
  "Delete statement for PERIOD from counterparty CP-ID."
  (let* ((cps (leff-mod-reports-load-counterparties))
         (cp (leff-mod-reports-get-counterparty cp-id cps)))
    (when cp
      (let* ((remaining (cl-remove-if
                         (lambda (r) (equal (plist-get r :period) period))
                         (plist-get cp :reports)))
             (new-cp (plist-put (copy-sequence cp) :reports remaining)))
        (leff-mod-reports-upsert-counterparty new-cp)
        (when (equal leff-mod-reports--current-period period)
          (setq leff-mod-reports--current-period
                (when remaining
                  (plist-get (car (last remaining)) :period))))
        (when remaining
          (leff-mod-reports--publish-update new-cp (car (last remaining))))
        new-cp))))

;;; Express Financial Analysis Engine (strictly via `leff-math', no floats)

(defun leff-mod-reports--canon-num (canon key)
  "Read canonical numeric field KEY from CANON alist as a Calc number."
  (let ((v (cdr (assq key canon))))
    (if (null v) 0 (or (leff-math-parse v t) 0))))

(defun leff-mod-reports--risk-higher-is-better (val good-min warn-min)
  "Map metric VAL (higher is healthier) to a 0..100 risk score via `leff-math'."
  (cond
   ((null val) 50)
   ((>= (leff-math-cmp val good-min) 0) 15)
   ((>= (leff-math-cmp val warn-min) 0) 50)
   (t 85)))

(defun leff-mod-reports--risk-lower-is-better (val good-max warn-max)
  "Map metric VAL (lower is healthier) to a 0..100 risk score via `leff-math'."
  (cond
   ((null val) 50)
   ((leff-math-neg-p val) 90)
   ((<= (leff-math-cmp val good-max) 0) 15)
   ((<= (leff-math-cmp val warn-max) 0) 50)
   (t 85)))

(defun leff-mod-reports-analyze (report)
  "Perform express financial ratio analysis on REPORT plist.
Uses `leff-math-ratio' and `leff-math-percent' exclusively without floats
and never fails on zero denominators.

Returns a plist containing:
- `:totals'     — derived totals (`total-assets', `total-liabilities', `gross-profit').
- `:metrics'    — alist of `(KEY . (:value CALC-OR-NIL :kind ratio|percent :risk INT))'.
- `:alerts'     — list of triggered alert flag symbols for `leff-mod-risk'.
- `:risk-score' — aggregate integer risk score in 0..100."
  (let* ((canon (or (plist-get report :canonical)
                    (leff-reports-canonicalize
                     (or (plist-get report :standard) 'ifrs)
                     (plist-get report :raw))))
         (nca (leff-mod-reports--canon-num canon 'non-current-assets))
         (ca (leff-mod-reports--canon-num canon 'current-assets))
         (cash (leff-mod-reports--canon-num canon 'cash))
         (inv (leff-mod-reports--canon-num canon 'inventory))
         (rec (leff-mod-reports--canon-num canon 'receivables))
         (eq (leff-mod-reports--canon-num canon 'equity))
         (ncl (leff-mod-reports--canon-num canon 'non-current-liabilities))
         (cl (leff-mod-reports--canon-num canon 'current-liabilities))
         (rev (leff-mod-reports--canon-num canon 'revenue))
         (cogs (leff-math-abs (leff-mod-reports--canon-num canon 'cogs)))
         (ebit (leff-mod-reports--canon-num canon 'ebit))
         (fin-cost (leff-math-abs (leff-mod-reports--canon-num canon 'finance-costs)))
         (net (leff-mod-reports--canon-num canon 'net-profit))
         (ocf (leff-mod-reports--canon-num canon 'ocf))
         ;; Derived totals
         (total-assets (leff-math-add nca ca))
         (total-liab (leff-math-add ncl cl))
         (gross-profit (leff-math-sub rev cogs))
         (quick-assets (if (leff-math-pos-p ca)
                           (leff-math-sub ca inv)
                         (leff-math-add cash rec)))
         ;; Liquidity ratios
         (current-ratio (leff-math-ratio ca cl nil 2))
         (quick-ratio (leff-math-ratio quick-assets cl nil 2))
         (cash-ratio (leff-math-ratio cash cl nil 2))
         ;; Solvency & debt ratios
         (debt-to-equity (leff-math-ratio total-liab eq nil 2))
         (autonomy (leff-math-ratio eq total-assets nil 2))
         (interest-cov (leff-math-ratio ebit fin-cost nil 2))
         ;; Profitability (%)
         (gross-margin (leff-math-percent gross-profit rev nil))
         (op-margin (leff-math-percent ebit rev nil))
         (net-margin (leff-math-percent net rev nil))
         (roa (leff-math-percent net total-assets nil))
         (roe (leff-math-percent net eq nil))
         ;; Earnings quality
         (ocf-to-net (leff-math-ratio ocf net nil 2))
         ;; Risk scores per metric
         (r-cur (leff-mod-reports--risk-higher-is-better
                 current-ratio (leff-math-parse "1.5") (leff-math-parse "1.0")))
         (r-qck (leff-mod-reports--risk-higher-is-better
                 quick-ratio (leff-math-parse "1.0") (leff-math-parse "0.7")))
         (r-csh (leff-mod-reports--risk-higher-is-better
                 cash-ratio (leff-math-parse "0.2") (leff-math-parse "0.1")))
         (r-dte (leff-mod-reports--risk-lower-is-better
                 debt-to-equity (leff-math-parse "1.0") (leff-math-parse "2.0")))
         (r-aut (leff-mod-reports--risk-higher-is-better
                 autonomy (leff-math-parse "0.5") (leff-math-parse "0.3")))
         (r-icv (if (leff-math-zero-p fin-cost)
                    15
                  (leff-mod-reports--risk-higher-is-better
                   interest-cov (leff-math-parse "3.0") (leff-math-parse "1.5"))))
         (r-gm (leff-mod-reports--risk-higher-is-better
                gross-margin (leff-math-parse "25") (leff-math-parse "10")))
         (r-om (leff-mod-reports--risk-higher-is-better
                op-margin (leff-math-parse "12") (leff-math-parse "4")))
         (r-nm (leff-mod-reports--risk-higher-is-better
                net-margin (leff-math-parse "8") (leff-math-parse "2")))
         (r-roa (leff-mod-reports--risk-higher-is-better
                 roa (leff-math-parse "5") (leff-math-parse "1")))
         (r-roe (leff-mod-reports--risk-higher-is-better
                 roe (leff-math-parse "12") (leff-math-parse "5")))
         (r-ocf (cond
                 ((leff-math-neg-p ocf) 85)
                 ((and ocf-to-net (leff-math-pos-p net))
                  (leff-mod-reports--risk-higher-is-better
                   ocf-to-net (leff-math-parse "0.9") (leff-math-parse "0.5")))
                 (t 50)))
         ;; Alert flags for `leff-mod-risk'
         (alerts nil))
    (when (and current-ratio
               (< (leff-math-cmp current-ratio (leff-math-parse "1.0")) 0))
      (push :low-liquidity alerts))
    (when (and debt-to-equity
               (or (leff-math-neg-p debt-to-equity)
                   (> (leff-math-cmp debt-to-equity (leff-math-parse "2.0")) 0)))
      (push :high-leverage alerts))
    (when (and autonomy
               (< (leff-math-cmp autonomy (leff-math-parse "0.30")) 0))
      (push :low-autonomy alerts))
    (when (and (leff-math-pos-p fin-cost)
               interest-cov
               (< (leff-math-cmp interest-cov (leff-math-parse "1.5")) 0))
      (push :weak-interest-coverage alerts))
    (when (leff-math-neg-p net)
      (push :net-loss alerts))
    (when (leff-math-neg-p ocf)
      (push :negative-ocf alerts))
    (when (leff-math-neg-p eq)
      (push :negative-equity alerts))
    (when (and (leff-math-pos-p net)
               ocf-to-net
               (< (leff-math-cmp ocf-to-net (leff-math-parse "0.5")) 0))
      (push :low-earnings-quality alerts))
    (let* ((scores (list r-cur r-qck r-csh r-dte r-aut r-icv
                         r-gm r-om r-nm r-roa r-roe r-ocf))
           (avg-calc (leff-math-div (leff-math-sum scores) (length scores) 0))
           (avg-int (string-to-number
                     (leff-math-format (leff-math-round avg-calc 0) 0 "" "."))))
      (list :totals (list :total-assets total-assets
                          :total-liabilities total-liab
                          :gross-profit gross-profit
                          :revenue rev
                          :net-profit net
                          :equity eq
                          :ocf ocf)
            :metrics (list
                      (cons 'current-ratio    (list :value current-ratio  :kind 'ratio   :risk r-cur))
                      (cons 'quick-ratio      (list :value quick-ratio    :kind 'ratio   :risk r-qck))
                      (cons 'cash-ratio       (list :value cash-ratio     :kind 'ratio   :risk r-csh))
                      (cons 'debt-to-equity   (list :value debt-to-equity :kind 'ratio   :risk r-dte))
                      (cons 'autonomy         (list :value autonomy       :kind 'ratio   :risk r-aut))
                      (cons 'interest-cov     (list :value interest-cov   :kind 'ratio   :risk r-icv))
                      (cons 'gross-margin     (list :value gross-margin   :kind 'percent :risk r-gm))
                      (cons 'operating-margin (list :value op-margin      :kind 'percent :risk r-om))
                      (cons 'net-margin       (list :value net-margin     :kind 'percent :risk r-nm))
                      (cons 'roa              (list :value roa            :kind 'percent :risk r-roa))
                      (cons 'roe              (list :value roe            :kind 'percent :risk r-roe))
                      (cons 'ocf-to-net       (list :value ocf-to-net     :kind 'ratio   :risk r-ocf)))
            :alerts (nreverse alerts)
            :risk-score avg-int))))

(defun leff-mod-reports--publish-update (cp report)
  "Publish `:report-updated' event on `leff-bus' for CP and REPORT."
  (let* ((cp-id (plist-get cp :id))
         (analysis (leff-mod-reports-analyze report))
         (alerts (plist-get analysis :alerts))
         (summary (list :counterparty-id cp-id
                        :counterparty-name (plist-get cp :name)
                        :period (plist-get report :period)
                        :standard (plist-get report :standard)
                        :currency (plist-get report :currency)
                        :risk-score (plist-get analysis :risk-score)
                        :alerts alerts
                        :alert-p (not (null alerts))
                        :metrics (plist-get analysis :metrics))))
    (leff-bus-publish :report-updated (intern cp-id) summary)))

;;; Import / Export via `leff-io'

(defun leff-mod-reports--reports-to-table (cp)
  "Convert all statements of counterparty CP to `(HEADERS . ROWS)' for `leff-io'."
  (let ((headers (append (list "period" "standard" "currency")
                         (mapcar #'symbol-name leff-reports-canonical-keys)))
        (rows nil))
    (dolist (rep (plist-get cp :reports))
      (let ((canon (or (plist-get rep :canonical)
                       (leff-reports-canonicalize
                        (or (plist-get rep :standard) 'ifrs)
                        (plist-get rep :raw)))))
        (push (append
               (list (or (plist-get rep :period) "")
                     (symbol-name (or (plist-get rep :standard) 'ifrs))
                     (or (plist-get rep :currency) ""))
               (mapcar (lambda (k)
                         (or (cdr (assq k canon)) "0"))
                       leff-reports-canonical-keys))
              rows)))
    (cons headers (nreverse rows))))

(defun leff-mod-reports-export-counterparty (cp-id logical-path format)
  "Export statements of counterparty CP-ID to LOGICAL-PATH in FORMAT via `leff-io'."
  (let ((cp (leff-mod-reports-get-counterparty cp-id)))
    (unless cp
      (error "%s" (leff-t 'err-not-found)))
    (let* ((tbl (leff-mod-reports--reports-to-table cp))
           (data (list :headers (car tbl) :rows (cdr tbl))))
      (leff-io-export-to-vault logical-path format data)
      (message "%s" (leff-t 'rep-exported-ok logical-path))
      logical-path)))

(defun leff-mod-reports-import-counterparty (cp-id logical-path &optional format)
  "Import statements for counterparty CP-ID from LOGICAL-PATH via `leff-io'."
  (let ((cp (leff-mod-reports-get-counterparty cp-id)))
    (unless cp
      (error "%s" (leff-t 'err-not-found)))
    (let* ((imported (leff-io-import-from-vault logical-path format '(:as-table t)))
           (headers (mapcar (lambda (h) (downcase (string-trim (format "%s" h))))
                            (plist-get imported :headers)))
           (rows (plist-get imported :rows))
           (count 0))
      (dolist (row rows)
        (let* ((alist (cl-mapcar #'cons headers row))
               (period (string-trim (or (cdr (assoc "period" alist)) "")))
               (std-str (downcase (string-trim (or (cdr (assoc "standard" alist)) "ifrs"))))
               (std (if (leff-reports-get-standard (intern std-str))
                        (intern std-str)
                      'ifrs))
               (currency (string-trim (or (cdr (assoc "currency" alist))
                                          (leff-ui-get-setting :currency "EUR"))))
               (canon nil))
          (unless (string-empty-p period)
            (dolist (k leff-reports-canonical-keys)
              (let* ((raw-v (cdr (assoc (symbol-name k) alist)))
                     (parsed (or (leff-math-parse raw-v t) 0)))
                (push (cons k (leff-reports--num-to-string parsed)) canon)))
            (setq canon (nreverse canon))
            (let ((rep (list :period period
                             :standard std
                             :currency currency
                             :raw canon
                             :canonical canon
                             :updated-at (format-time-string "%Y-%m-%d"))))
              (leff-mod-reports-upsert-report cp-id rep)
              (setq count (1+ count))))))
      (when (zerop count)
        (error "%s" (leff-t 'rep-err-import-empty)))
      (message "%s" (leff-t 'rep-imported-ok count (plist-get cp :name)))
      count)))

;;; Forms (`leff-forms')

(defun leff-mod-reports-counterparty-form (&optional cp)
  "Open `leff-forms' buffer to create or edit counterparty CP."
  (let* ((edit-p (not (null cp)))
         (title (if edit-p
                    (leff-t 'rep-edit-counterparty)
                  (leff-t 'rep-add-counterparty)))
         (fields (list
                  (list :name :id
                        :type :string
                        :label (leff-t 'rep-id)
                        :hint (leff-t 'rep-id-hint)
                        :required t)
                  (list :name :name
                        :type :string
                        :label (leff-t 'rep-name)
                        :required t)
                  (list :name :contacts
                        :type :string
                        :label (leff-t 'rep-contacts))
                  (list :name :notes
                        :type :multiline
                        :label (leff-t 'rep-notes))))
         (initial (when cp
                    (list :id (plist-get cp :id)
                          :name (plist-get cp :name)
                          :contacts (or (plist-get cp :contacts) "")
                          :notes (or (plist-get cp :notes) "")))))
    (leff-forms-open
     :title title
     :fields fields
     :initial initial
     :on-submit
     (lambda (values)
       (let* ((raw-id (leff-forms-get values :id ""))
              (id (leff-mod-reports--slugify-id raw-id))
              (name (string-trim (leff-forms-get values :name "")))
              (contacts (string-trim (leff-forms-get values :contacts "")))
              (notes (string-trim (leff-forms-get values :notes ""))))
         (when (string-empty-p id)
           (error "%s" (leff-t 'rep-err-id-required)))
         (when (string-empty-p name)
           (error "%s" (leff-t 'rep-err-name-required)))
         (when (and (not edit-p) (leff-mod-reports-get-counterparty id))
           (error "%s" (leff-t 'rep-err-id-exists id)))
         (let ((new-cp (list :id id
                             :name name
                             :contacts contacts
                             :notes notes
                             :reports (if cp (plist-get cp :reports) nil))))
           (leff-mod-reports-upsert-counterparty new-cp)
           (setq leff-mod-reports--current-cp-id id)
           (message "%s" (leff-t 'status-saved))
           (leff-mod-reports-open-counterparty id))))
     :on-cancel
     (lambda ()
       (if leff-mod-reports--current-cp-id
           (leff-mod-reports-open-counterparty leff-mod-reports--current-cp-id)
         (leff-mod-reports-open))))))

(defun leff-mod-reports--validate-math-field (val)
  "Validator for `leff-forms' numeric fields using `leff-math-parse'."
  (let ((s (string-trim (format "%s" (or val "")))))
    (if (or (string-empty-p s) (leff-math-parse s t))
        nil
      (leff-t 'err-invalid-number))))

(defun leff-mod-reports-statement-form (cp-id &optional standard report)
  "Open `leff-forms' buffer to enter or edit a statement for CP-ID.
STANDARD defaults to REPORT's standard or `leff-mod-reports-default-standard'."
  (let* ((std (or standard
                  (and report (plist-get report :standard))
                  leff-mod-reports-default-standard))
         (spec (leff-reports-get-standard std)))
    (unless spec
      (error "%s" (leff-t 'rep-err-unknown-standard std)))
    (let* ((default-curr (or (and report (plist-get report :currency))
                             (leff-ui-get-setting :currency "EUR")))
           (std-fields (plist-get spec :fields))
           (form-fields
            (append
             (list
              (list :name :period
                    :type :string
                    :label (leff-t 'rep-period)
                    :hint (leff-t 'rep-period-hint)
                    :default (or (and report (plist-get report :period))
                                 (format-time-string "%Y"))
                    :required t)
              (list :name :currency
                    :type :string
                    :label (leff-t 'rep-currency)
                    :default default-curr
                    :required t))
             (mapcar (lambda (f)
                       (list :name (plist-get f :key)
                             :type :number
                             :label (leff-reports--resolve-label (plist-get f :label))
                             :default "0"
                             :validator #'leff-mod-reports--validate-math-field))
                     std-fields)))
           (raw-init (and report (plist-get report :raw)))
           (initial
            (when report
              (let ((plist (list :period (plist-get report :period)
                                 :currency default-curr)))
                (dolist (f std-fields)
                  (let* ((k (plist-get f :key))
                         (v (cdr (assq k raw-init))))
                    (setq plist (plist-put plist k (or v "0")))))
                plist))))
      (leff-forms-open
       :title (format "%s — %s"
                      (if report (leff-t 'rep-edit-report) (leff-t 'rep-add-report))
                      (leff-reports-standard-label std))
       :fields form-fields
       :initial initial
       :on-submit
       (lambda (values)
         (let ((period (string-trim (leff-forms-get values :period "")))
               (currency (upcase (string-trim (leff-forms-get values :currency default-curr))))
               (raw nil))
           (when (string-empty-p period)
             (error "%s" (leff-t 'rep-err-period-required)))
           (dolist (f std-fields)
             (let* ((k (plist-get f :key))
                    (v (leff-forms-get values k "0"))
                    (parsed (leff-math-parse (if (and (stringp v) (string-empty-p (string-trim v)))
                                                 "0"
                                               v))))
               (push (cons k (leff-reports--num-to-string parsed)) raw)))
           (setq raw (nreverse raw))
           (let* ((canon (leff-reports-canonicalize std raw))
                  (new-rep (list :period period
                                 :standard std
                                 :currency currency
                                 :raw raw
                                 :canonical canon
                                 :updated-at (format-time-string "%Y-%m-%d"))))
             (leff-mod-reports-upsert-report cp-id new-rep)
             (setq leff-mod-reports--current-cp-id cp-id
                   leff-mod-reports--current-period period)
             (message "%s" (leff-t 'status-saved))
             (leff-mod-reports-open-counterparty cp-id period))))
       :on-cancel
       (lambda ()
         (leff-mod-reports-open-counterparty cp-id leff-mod-reports--current-period))))))

(defun leff-mod-reports-pick-standard-and-add (cp-id)
  "Prompt for an accounting standard and open the statement form for CP-ID."
  (let* ((stds (leff-reports-list-standards))
         (choices (mapcar (lambda (s)
                            (cons (leff-reports-standard-label s) s))
                          stds))
         (picked (completing-read (concat (leff-t 'rep-choose-standard) ": ")
                                  (mapcar #'car choices) nil t nil nil
                                  (leff-reports-standard-label
                                   leff-mod-reports-default-standard)))
         (std (or (cdr (assoc picked choices)) leff-mod-reports-default-standard)))
    (leff-mod-reports-statement-form cp-id std nil)))

(defun leff-mod-reports-export-form (cp-id)
  "Open `leff-forms' dialog to export statements of CP-ID via `leff-io'."
  (let ((default-path (format "%sreport-%s.csv" leff-mod-reports-default-export-dir cp-id)))
    (leff-forms-open
     :title (leff-t 'rep-export-report)
     :fields (list
              (list :name :format
                    :type :choice
                    :label (leff-t 'rep-export-format)
                    :options '((csv . "CSV") (tsv . "TSV") (json . "JSON") (org . "Org Table"))
                    :default 'csv)
              (list :name :path
                    :type :string
                    :label (leff-t 'rep-export-path)
                    :default default-path
                    :required t))
     :on-submit
     (lambda (values)
       (let ((fmt (leff-forms-get values :format 'csv))
             (path (string-trim (leff-forms-get values :path default-path))))
         (leff-mod-reports-export-counterparty cp-id path fmt)
         (leff-mod-reports-open-counterparty cp-id leff-mod-reports--current-period)))
     :on-cancel
     (lambda ()
       (leff-mod-reports-open-counterparty cp-id leff-mod-reports--current-period)))))

(defun leff-mod-reports-import-form (cp-id)
  "Open `leff-forms' dialog to import statements for CP-ID via `leff-io'."
  (let ((default-path (format "%sreport-%s.csv" leff-mod-reports-default-export-dir cp-id)))
    (leff-forms-open
     :title (leff-t 'rep-import-report)
     :fields (list
              (list :name :path
                    :type :string
                    :label (leff-t 'rep-import-path)
                    :default default-path
                    :required t))
     :on-submit
     (lambda (values)
       (let ((path (string-trim (leff-forms-get values :path default-path))))
         (leff-mod-reports-import-counterparty cp-id path)
         (leff-mod-reports-open-counterparty cp-id)))
     :on-cancel
     (lambda ()
       (leff-mod-reports-open-counterparty cp-id leff-mod-reports--current-period)))))

;;; Navigation to Finance Transactions

(defun leff-mod-reports-open-transactions (cp-id)
  "Open finance journal filtered by `; client:<CP-ID>'."
  (if (or (fboundp 'leff-mod-finance-open-journal)
          (require 'leff-mod-finance nil t))
      (leff-mod-finance-open-journal (format "client:%s" cp-id))
    (message "%s" (leff-t 'rep-err-finance-missing))))

;;; Rendering Helpers in `*LEFF*'

(defun leff-mod-reports--format-metric-val (entry)
  "Format metric ENTRY plist (`:value', `:kind') for display."
  (let ((val (plist-get entry :value))
        (kind (plist-get entry :kind)))
    (cond
     ((null val) "N/A")
     ((eq kind 'percent)
      (concat (leff-math-format val 1 " " ".") "%"))
     (t
      (leff-math-format val 2 " " ".")))))

(defun leff-mod-reports--alert-label (flag)
  "Return localized alert description for FLAG symbol."
  (cond
   ((eq flag :low-liquidity)         (leff-t 'rep-alert-low-liquidity))
   ((eq flag :high-leverage)         (leff-t 'rep-alert-high-leverage))
   ((eq flag :low-autonomy)          (leff-t 'rep-alert-low-autonomy))
   ((eq flag :weak-interest-coverage)(leff-t 'rep-alert-weak-coverage))
   ((eq flag :net-loss)              (leff-t 'rep-alert-net-loss))
   ((eq flag :negative-ocf)          (leff-t 'rep-alert-negative-ocf))
   ((eq flag :negative-equity)       (leff-t 'rep-alert-negative-equity))
   ((eq flag :low-earnings-quality)  (leff-t 'rep-alert-low-quality))
   (t (symbol-name flag))))

(defun leff-mod-reports--render-ratio-group (group-title items metrics)
  "Insert a ratio group table for GROUP-TITLE and ITEMS using METRICS."
  (insert leff-ui-indent (propertize group-title 'face 'bold) "\n")
  (dolist (item items)
    (let* ((key (car item))
           (label (leff-t (cdr item)))
           (entry (cdr (assq key metrics)))
           (val-str (leff-mod-reports--format-metric-val entry))
           (risk (or (plist-get entry :risk) 50)))
      (insert (format "%s  %-38s %10s   " leff-ui-indent label val-str))
      (leff-charts-risk-badge risk 8 t)
      (insert "\n")))
  (insert "\n"))

(defun leff-mod-reports--render-dynamics-chart (reports currency)
  "Insert a multi-period line chart of Revenue, Net Profit, and Total Debt."
  (let ((labels nil)
        (rev-vals nil)
        (net-vals nil)
        (debt-vals nil))
    (dolist (rep reports)
      (let* ((analysis (leff-mod-reports-analyze rep))
             (totals (plist-get analysis :totals)))
        (push (or (plist-get rep :period) "?") labels)
        (push (plist-get totals :revenue) rev-vals)
        (push (plist-get totals :net-profit) net-vals)
        (push (plist-get totals :total-liabilities) debt-vals)))
    (leff-charts-line-chart
     (list (list :name (leff-t 'rep-series-revenue)
                 :values (nreverse rev-vals)
                 :face 'font-lock-keyword-face
                 :unit currency)
           (list :name (leff-t 'rep-series-profit)
                 :values (nreverse net-vals)
                 :face 'success
                 :unit currency)
           (list :name (leff-t 'rep-series-debt)
                 :values (nreverse debt-vals)
                 :face 'warning
                 :unit currency))
     (nreverse labels)
     (leff-t 'rep-chart-dynamics))))

;;; Views

;;;###autoload
(defun leff-mod-reports-open ()
  "Open the Counterparties & Financial Reports main screen in `*LEFF*'."
  (interactive)
  (setq leff-mod-reports--current-cp-id nil
        leff-mod-reports--current-period nil)
  (let* ((cps (leff-mod-reports-load-counterparties))
         (bindings
          (list
           (cons "a" (lambda () (interactive)
                       (leff-mod-reports-counterparty-form nil))))))
    (leff-ui-render
     'reports
     (leff-t 'rep-title)
     (lambda ()
       (insert leff-ui-indent
               (propertize (leff-t 'rep-subtitle) 'face 'shadow)
               "\n\n")
       (insert leff-ui-indent)
       (leff-ui-action-button "a" (leff-t 'rep-add-counterparty)
                              (lambda () (leff-mod-reports-counterparty-form nil)))
       (insert "\n\n")
       (leff-ui-section-header (leff-t 'rep-counterparties))
       (if (null cps)
           (insert leff-ui-indent
                   (propertize (leff-t 'rep-empty) 'face 'shadow)
                   "\n")
         (let ((idx 1))
           (dolist (cp cps)
             (let* ((cp-id (plist-get cp :id))
                    (name (plist-get cp :name))
                    (reports (plist-get cp :reports))
                    (latest (car (last reports)))
                    (latest-period (if latest (plist-get latest :period) "-"))
                    (analysis (when latest (leff-mod-reports-analyze latest)))
                    (risk (when analysis (plist-get analysis :risk-score)))
                    (key-str (if (<= idx 9) (number-to-string idx) nil)))
               (insert leff-ui-indent)
               (leff-ui-action-button
                key-str
                (format "%s [client:%s]" name cp-id)
                (let ((target-id cp-id))
                  (lambda () (leff-mod-reports-open-counterparty target-id))))
               (insert (format "  %s: %s  "
                               (propertize (leff-t 'rep-latest-period) 'face 'shadow)
                               latest-period))
               (if risk
                   (leff-charts-risk-badge risk 8 t)
                 (insert (propertize (leff-t 'status-no-data) 'face 'shadow)))
               (insert "\n")
               (setq idx (1+ idx)))))))
     (append
      bindings
      (let ((num-binds nil)
            (idx 1))
        (dolist (cp cps)
          (when (<= idx 9)
            (let ((target-id (plist-get cp :id)))
              (push (cons (number-to-string idx)
                          (lambda () (interactive)
                            (leff-mod-reports-open-counterparty target-id)))
                    num-binds)))
          (setq idx (1+ idx)))
        (nreverse num-binds))))))

;;;###autoload
(defun leff-mod-reports-open-counterparty (cp-id &optional period)
  "Open the financial analysis card for counterparty CP-ID in `*LEFF*'.
Optional PERIOD selects a specific reporting period."
  (interactive)
  (let ((cp (leff-mod-reports-get-counterparty cp-id)))
    (if (null cp)
        (progn
          (message "%s" (leff-t 'err-not-found))
          (leff-mod-reports-open))
      (let* ((reports (leff-mod-reports--sort-reports (plist-get cp :reports)))
             (active-rep
              (or (and period
                       (cl-find period reports
                                :key (lambda (r) (plist-get r :period))
                                :test #'equal))
                  (car (last reports))))
             (active-period (and active-rep (plist-get active-rep :period))))
        (setq leff-mod-reports--current-cp-id cp-id
              leff-mod-reports--current-period active-period)
        (leff-ui-render
         'reports-card
         (format "%s: %s" (leff-t 'rep-counterparty) (plist-get cp :name))
         (lambda ()
           ;; Counterparty metadata
           (insert leff-ui-indent
                   (propertize (format "; client:%s" cp-id) 'face 'font-lock-keyword-face))
           (when (and (plist-get cp :contacts)
                      (not (string-empty-p (plist-get cp :contacts))))
             (insert "  |  " (propertize (plist-get cp :contacts) 'face 'shadow)))
           (insert "\n")
           (when (and (plist-get cp :notes)
                      (not (string-empty-p (plist-get cp :notes))))
             (insert leff-ui-indent (propertize (plist-get cp :notes) 'face 'shadow) "\n"))
           (insert "\n")
           ;; Action bar
           (insert leff-ui-indent)
           (leff-ui-action-button "b" (leff-t 'btn-back) #'leff-mod-reports-open)
           (insert " ")
           (leff-ui-action-button "r" (leff-t 'rep-add-report)
                                  (lambda () (leff-mod-reports-pick-standard-and-add cp-id)))
           (insert " ")
           (leff-ui-action-button "t" (leff-t 'rep-open-transactions cp-id)
                                  (lambda () (leff-mod-reports-open-transactions cp-id)))
           (insert "\n" leff-ui-indent)
           (leff-ui-action-button "e" (leff-t 'rep-export-report)
                                  (lambda () (leff-mod-reports-export-form cp-id)))
           (insert " ")
           (leff-ui-action-button "i" (leff-t 'rep-import-report)
                                  (lambda () (leff-mod-reports-import-form cp-id)))
           (insert " ")
           (leff-ui-action-button "c" (leff-t 'rep-edit-counterparty)
                                  (lambda () (leff-mod-reports-counterparty-form cp)))
           (insert " ")
           (leff-ui-action-button
            "D" (leff-t 'rep-delete-counterparty)
            (lambda ()
              (when (y-or-n-p (leff-t 'rep-confirm-delete-cp (plist-get cp :name)))
                (leff-mod-reports-delete-counterparty cp-id)
                (message "%s" (leff-t 'status-deleted))
                (leff-mod-reports-open))))
           (insert "\n\n")
           ;; Period selector
           (if (null reports)
               (insert leff-ui-indent
                       (propertize (leff-t 'rep-no-reports) 'face 'shadow)
                       "\n")
             (insert leff-ui-indent (propertize (concat (leff-t 'rep-periods) ": ") 'face 'bold))
             (dolist (rep reports)
               (let ((p (plist-get rep :period)))
                 (leff-ui-action-button
                  nil p
                  (lambda () (leff-mod-reports-open-counterparty cp-id p))
                  (equal p active-period))
                 (insert " ")))
             (insert "\n\n")
             ;; Active period controls & KPI cards
             (when active-rep
               (let* ((analysis (leff-mod-reports-analyze active-rep))
                      (totals (plist-get analysis :totals))
                      (metrics (plist-get analysis :metrics))
                      (alerts (plist-get analysis :alerts))
                      (risk-score (plist-get analysis :risk-score))
                      (curr (or (plist-get active-rep :currency) ""))
                      (std (or (plist-get active-rep :standard) 'ifrs)))
                 (insert leff-ui-indent
                         (propertize (format "%s: %s  |  %s: %s"
                                             (leff-t 'rep-standard)
                                             (leff-reports-standard-label std)
                                             (leff-t 'rep-currency)
                                             curr)
                                     'face 'shadow)
                         "\n" leff-ui-indent)
                 (leff-ui-action-button
                  "E" (leff-t 'rep-edit-report)
                  (lambda () (leff-mod-reports-statement-form cp-id std active-rep)))
                 (insert " ")
                 (leff-ui-action-button
                  "X" (leff-t 'rep-delete-report)
                  (lambda ()
                    (when (y-or-n-p (leff-t 'rep-confirm-delete-rep active-period))
                      (leff-mod-reports-delete-report cp-id active-period)
                      (message "%s" (leff-t 'status-deleted))
                      (leff-mod-reports-open-counterparty cp-id))))
                 (insert "\n\n")
                 ;; KPI cards
                 (leff-charts-kpi-cards
                  (list
                   (list :title (leff-t 'rep-revenue)
                         :value (format "%s %s"
                                        (leff-math-format (plist-get totals :revenue) 0 " " ".")
                                        curr)
                         :face 'font-lock-keyword-face)
                   (list :title (leff-t 'rep-net-profit)
                         :value (format "%s %s"
                                        (leff-math-format (plist-get totals :net-profit) 0 " " ".")
                                        curr)
                         :face (if (leff-math-neg-p (plist-get totals :net-profit))
                                   'error
                                 'success))
                   (list :title (leff-t 'rep-kpi-debt)
                         :value (format "%s %s"
                                        (leff-math-format (plist-get totals :total-liabilities) 0 " " ".")
                                        curr)
                         :face 'warning)
                   (list :title (leff-t 'rep-kpi-risk)
                         :value (format "%d%%" risk-score)
                         :percent risk-score)))
                 ;; Express analysis ratio table
                 (leff-ui-section-header (leff-t 'rep-ratios-title))
                 (leff-mod-reports--render-ratio-group
                  (leff-t 'rep-liquidity)
                  '((current-ratio . rep-m-current-ratio)
                    (quick-ratio   . rep-m-quick-ratio)
                    (cash-ratio    . rep-m-cash-ratio))
                  metrics)
                 (leff-mod-reports--render-ratio-group
                  (leff-t 'rep-solvency)
                  '((debt-to-equity . rep-m-debt-to-equity)
                    (autonomy       . rep-m-autonomy)
                    (interest-cov   . rep-m-interest-cov))
                  metrics)
                 (leff-mod-reports--render-ratio-group
                  (leff-t 'rep-profitability)
                  '((gross-margin     . rep-m-gross-margin)
                    (operating-margin . rep-m-operating-margin)
                    (net-margin       . rep-m-net-margin)
                    (roa              . rep-m-roa)
                    (roe              . rep-m-roe))
                  metrics)
                 (leff-mod-reports--render-ratio-group
                  (leff-t 'rep-quality)
                  '((ocf-to-net . rep-m-ocf-to-net))
                  metrics)
                 ;; Active alerts section
                 (leff-ui-section-header (leff-t 'rep-alerts-title))
                 (if (null alerts)
                     (insert leff-ui-indent
                             (propertize (leff-t 'rep-alerts-none) 'face 'success)
                             "\n\n")
                   (dolist (flag alerts)
                     (insert leff-ui-indent
                             (propertize (concat "! " (leff-mod-reports--alert-label flag))
                                         'face 'error)
                             "\n"))
                   (insert "\n"))
                 ;; Dynamics line chart across periods
                 (leff-mod-reports--render-dynamics-chart reports curr)))))
         (list
          (cons "b" (lambda () (interactive) (leff-mod-reports-open)))
          (cons "r" (lambda () (interactive) (leff-mod-reports-pick-standard-and-add cp-id)))
          (cons "t" (lambda () (interactive) (leff-mod-reports-open-transactions cp-id)))
          (cons "e" (lambda () (interactive) (leff-mod-reports-export-form cp-id)))
          (cons "i" (lambda () (interactive) (leff-mod-reports-import-form cp-id)))
          (cons "c" (lambda () (interactive) (leff-mod-reports-counterparty-form cp)))
          (cons "E" (lambda () (interactive)
                      (when active-rep
                        (leff-mod-reports-statement-form
                         cp-id (plist-get active-rep :standard) active-rep))))))))))

;;; Contextual Help Registration

(leff-ui-register-help
 'reports
 (lambda ()
   (insert leff-ui-indent (leff-t 'rep-help-body) "\n")))

(leff-ui-register-help
 'reports-card
 (lambda ()
   (insert leff-ui-indent (leff-t 'rep-help-body) "\n")))

(provide 'leff-mod-reports)

;;; leff-mod-reports.el ends here
