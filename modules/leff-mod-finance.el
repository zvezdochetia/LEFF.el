;;; leff-mod-finance.el --- Unified Finance module for LEFF -*- lexical-binding: t; -*-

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

;; Unified Finance module for LEFF built on top of `leff-ui', `leff-forms',
;; `leff-charts', `leff-hledger-writer', `leff-io', `leff-math', `leff-time',
;; and `leff-bus'.
;;
;; Features:
;; - Single unified transaction entry form for all monetary postings (no
;;   artificial split between personal and business forms), with collapsible
;;   advanced fields (split postings via `:repeat', secondary date, status,
;;   document code, `@'/`@@' exchange rates, soft tags, and `=' balance
;;   assertions), persisted strictly via `leff-hledger-append-tx'.
;; - Interactive analysis period selector (`week', `month', `quarter', `year')
;;   with `<' / `>' navigation and instant return to today.
;; - Main dashboard with KPI cards (Income, Expenses, Net Cashflow, Total
;;   Assets converted to base currency via `prices.journal'), expense
;;   structure bar chart, cashflow dynamics line chart, and recent
;;   transactions table.
;; - Full transaction journal with text/account/tag filtering, account
;;   balance sheet view, `leff-io' import/export hub (strictly via
;;   `leff-vault'), and market prices (`P') management screen.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'leff-i18n)
(require 'leff-math)
(require 'leff-time)
(require 'leff-bus)
(require 'leff-vault)
(require 'leff-hledger-parser)
(require 'leff-hledger-writer)
(require 'leff-io)
(require 'leff-charts)
(require 'leff-forms)
(require 'leff-ui)

;; ============================================================================
;; 1. Customization
;; ============================================================================

(defgroup leff-mod-finance nil
  "Unified Finance module for LEFF."
  :group 'leff
  :prefix "leff-mod-finance-")

(defcustom leff-mod-finance-default-period 'month
  "Default analysis period on the Finance screen."
  :type '(choice (const :tag "Week" week)
                 (const :tag "Month" month)
                 (const :tag "Quarter" quarter)
                 (const :tag "Year" year))
  :group 'leff-mod-finance)

(defcustom leff-mod-finance-recent-limit 10
  "Number of recent transactions shown on the Finance overview screen."
  :type 'integer
  :group 'leff-mod-finance)

(defcustom leff-mod-finance-max-expense-categories 8
  "Maximum number of expense categories displayed in the bar chart.
Remaining categories are aggregated into a single Other bar."
  :type 'integer
  :group 'leff-mod-finance)

(defcustom leff-mod-finance-asset-prefixes '("Assets" "Asset")
  "Top-level account prefixes classified as Assets (case-insensitive)."
  :type '(repeat string)
  :group 'leff-mod-finance)

(defcustom leff-mod-finance-liability-prefixes '("Liabilities" "Liability")
  "Top-level account prefixes classified as Liabilities (case-insensitive)."
  :type '(repeat string)
  :group 'leff-mod-finance)

(defcustom leff-mod-finance-equity-prefixes '("Equity")
  "Top-level account prefixes classified as Equity (case-insensitive)."
  :type '(repeat string)
  :group 'leff-mod-finance)

(defcustom leff-mod-finance-income-prefixes '("Income" "Revenues" "Revenue")
  "Top-level account prefixes classified as Income (case-insensitive)."
  :type '(repeat string)
  :group 'leff-mod-finance)

(defcustom leff-mod-finance-expense-prefixes '("Expenses" "Expense")
  "Top-level account prefixes classified as Expenses (case-insensitive)."
  :type '(repeat string)
  :group 'leff-mod-finance)

(defcustom leff-mod-finance-default-export-dir "exports/"
  "Default logical vault directory prefix for financial exports."
  :type 'string
  :group 'leff-mod-finance)

;; ============================================================================
;; 2. Localization
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((finance-title                  . "Finance")
   (finance-journal-title          . "Finance - Full Journal")
   (finance-balances-title         . "Finance - Account Balances")
   (finance-io-title               . "Finance - Import / Export")
   (finance-prices-title           . "Finance - Market Prices (P)")
   (finance-period-label           . "Period")
   (finance-period-prev            . "<")
   (finance-period-next            . ">")
   (finance-period-today           . "Today")
   (finance-kpi-income             . "Income")
   (finance-kpi-expense            . "Expenses")
   (finance-kpi-net                . "Net Flow")
   (finance-kpi-assets             . "Total Assets")
   (finance-kpi-expense-ratio      . "%s%% of income")
   (finance-kpi-savings-rate       . "Savings: %s%%")
   (finance-kpi-unpriced-note      . "+%d unpriced")
   (finance-kpi-tx-count           . "%d op(s)")
   (finance-chart-expenses         . "Expense Structure")
   (finance-chart-cashflow         . "Cashflow Dynamics")
   (finance-chart-other            . "Other")
   (finance-section-recent         . "Recent Transactions (%d of %d)")
   (finance-section-actions        . "Actions")
   (finance-section-journal        . "Transactions (%d)")
   (finance-section-balances       . "Account Balances as of %s")
   (finance-section-net-worth      . "Summary in Base Currency")
   (finance-section-prices         . "Historical Market Prices (P)")
   (finance-section-latest-rates   . "Latest Rates vs %s")
   (finance-section-io-export      . "Export Period Data")
   (finance-section-io-import      . "Import Transactions")
   (finance-section-io-formats     . "Registered Formats")
   (finance-btn-new-tx             . "New Entry")
   (finance-btn-journal            . "Full Journal")
   (finance-btn-balances           . "Account Balances")
   (finance-btn-io                 . "Import / Export")
   (finance-btn-prices             . "Rates (P)")
   (finance-btn-back               . "Back to Finance")
   (finance-btn-filter             . "Filter")
   (finance-btn-clear-filter       . "Clear Filter")
   (finance-btn-toggle-real        . "Real Only: %s")
   (finance-btn-add-price          . "Add / Update Rate")
   (finance-btn-export-vault       . "Export to Vault")
   (finance-btn-export-preview     . "Preview Export")
   (finance-btn-import-vault       . "Import from Vault File")
   (finance-btn-import-text        . "Import from Text")
   (finance-yes                    . "Yes")
   (finance-no                     . "No")
   (finance-col-date               . "Date")
   (finance-col-status             . "St")
   (finance-col-description        . "Description")
   (finance-col-accounts           . "Accounts")
   (finance-col-amount             . "Amount")
   (finance-col-tags               . "Tags")
   (finance-col-account            . "Account")
   (finance-col-period-change      . "Period Change")
   (finance-col-balance            . "Closing Balance")
   (finance-col-base-equiv         . "Base Equiv.")
   (finance-col-commodity          . "Commodity")
   (finance-col-rate               . "Price")
   (finance-col-target             . "Quote Currency")
   (finance-empty-txs              . "No transactions recorded for this period.")
   (finance-empty-balances         . "No non-zero account balances as of this date.")
   (finance-empty-prices           . "No market prices recorded in ledger/prices.journal yet.")
   (finance-filter-active          . "Active filter: %s")
   (finance-filter-prompt          . "Filter (text, account, or tag:value): ")
   (finance-group-assets           . "Assets")
   (finance-group-liabilities      . "Liabilities")
   (finance-group-equity           . "Equity")
   (finance-group-income           . "Income")
   (finance-group-expenses         . "Expenses")
   (finance-group-other            . "Other")
   (finance-net-worth-label        . "Net Worth (Assets - Liabilities)")
   (finance-unconverted-warning    . "Note: %d commodity balance(s) lack a price in %s and are excluded from base totals.")
   ;; Unified Transaction Form
   (finance-form-tx-title          . "New Financial Transaction")
   (finance-form-tx-desc           . "Unified entry form for all monetary operations. Expand Advanced Fields for splits, FX rates, tags, and balance assertions.")
   (finance-field-date             . "Date")
   (finance-field-description      . "Description")
   (finance-field-from-account     . "From Account")
   (finance-field-to-account       . "To Account")
   (finance-field-amount           . "Amount")
   (finance-field-currency         . "Currency")
   (finance-field-advanced         . "Advanced Fields")
   (finance-field-extra-postings   . "Additional Split Postings")
   (finance-field-extra-hint       . "From Account is credited (-Amount); extra rows use signed amounts (+debit / -credit); To Account receives the remainder.")
   (finance-field-add-posting      . "Add Posting")
   (finance-field-posting-account  . "Account")
   (finance-field-posting-amount   . "Signed Amount")
   (finance-field-posting-currency . "Currency")
   (finance-field-posting-comment  . "Comment / Tags")
   (finance-field-date2            . "Secondary Date (=)")
   (finance-field-status           . "Status")
   (finance-status-none            . "Unmarked")
   (finance-status-cleared         . "* Cleared")
   (finance-status-pending         . "! Pending")
   (finance-field-code             . "Document Code (CODE)")
   (finance-field-cost-type        . "Exchange Rate Mode")
   (finance-cost-none              . "None")
   (finance-cost-unit              . "@ Unit Price")
   (finance-cost-total             . "@@ Total Price")
   (finance-field-cost-amount      . "Exchange Rate / Total")
   (finance-field-cost-currency    . "Rate Currency")
   (finance-field-tag-client       . "Tag: client")
   (finance-field-tag-asset        . "Tag: asset")
   (finance-field-tag-impulse      . "Tag: impulse:yes")
   (finance-field-tag-extra        . "Additional Tags / Note")
   (finance-field-assert-amount    . "Balance Assertion (=)")
   (finance-field-assert-currency  . "Assertion Currency")
   (finance-field-assert-hint      . "Expected balance on From Account after this transaction.")
   (finance-err-same-account       . "From Account and To Account must differ.")
   (finance-err-cost-incomplete    . "Specify both exchange rate amount and rate currency.")
   (finance-err-cost-mode-missing  . "Select @ or @@ exchange rate mode when entering a rate.")
   (finance-err-split-multi-empty  . "At most one split posting may omit its amount.")
   (finance-err-split-zero-rem     . "Split rows already consume the full amount; reduce a split row or raise total amount.")
   (finance-err-parse-failed       . "Transaction could not be parsed as valid hledger: %s")
   (finance-err-save-failed        . "Failed to save transaction: %s")
   (finance-msg-tx-saved           . "Transaction saved to journal (%s).")
   ;; Prices form
   (finance-form-price-title       . "Add / Update Market Price (P)")
   (finance-form-price-desc        . "Records a historical P directive in ledger/prices.journal via leff-vault.")
   (finance-field-price-commodity  . "Commodity / Currency")
   (finance-field-price-amount     . "Price per 1 Unit")
   (finance-field-price-target     . "Target Currency")
   (finance-err-price-same-comm    . "Commodity and Target Currency must differ.")
   (finance-msg-price-saved        . "Recorded price: 1 %s = %s %s (%s).")
   ;; IO forms
   (finance-form-export-title      . "Export Period Transactions")
   (finance-form-import-v-title    . "Import Transactions from Vault")
   (finance-form-import-t-title    . "Import Transactions from Text")
   (finance-field-io-format        . "Format")
   (finance-field-io-format-auto   . "Auto-detect")
   (finance-field-io-vault-path    . "Vault File Path")
   (finance-field-io-delimiter     . "CSV Delimiter")
   (finance-field-io-bank-acc      . "Default Bank Account")
   (finance-field-io-exp-acc       . "Default Expense Account")
   (finance-field-io-inc-acc       . "Default Income Account")
   (finance-field-io-text          . "Source Data")
   (finance-msg-exported-vault     . "Exported %d transaction(s) to vault: %s")
   (finance-msg-imported-summary   . "Imported %d transaction(s) (%d skipped).")
   (finance-err-io-failed          . "Import/Export error: %s")
   (finance-err-vault-file-missing . "Vault file not found: %s")
   (finance-export-preview-buf     . "*LEFF Finance Export*")
   (finance-export-preview-hint    . "Press q to close preview.")
   ;; Help
   (finance-help-title             . "Finance Module Help")
   (finance-help-body              . "Keys in Finance:\n  1  New transaction (unified form with expandable Advanced Fields)\n  2  Full transaction journal with filtering\n  3  Account balances & net worth in base currency\n  4  Import and Export via leff-io and leff-vault\n  5  Market prices (P directives in ledger/prices.journal)\n  < / >  Previous / next analysis period\n  w / M / Q / Y  Switch period (Week / Month / Quarter / Year)\n  0  Return to current period\n  b  Return to Finance overview from sub-screens")))

(leff-i18n-register-dict
 'ru
 '((finance-title                  . "Финансы")
   (finance-journal-title          . "Финансы - Полный журнал")
   (finance-balances-title         . "Финансы - Баланс по счетам")
   (finance-io-title               . "Финансы - Импорт / Экспорт")
   (finance-prices-title           . "Финансы - Курсы (P)")
   (finance-period-label           . "Период")
   (finance-period-prev            . "<")
   (finance-period-next            . ">")
   (finance-period-today           . "Сегодня")
   (finance-kpi-income             . "Доходы")
   (finance-kpi-expense            . "Расходы")
   (finance-kpi-net                . "Чистый поток")
   (finance-kpi-assets             . "Итог активов")
   (finance-kpi-expense-ratio      . "%s%% от доходов")
   (finance-kpi-savings-rate       . "Сбережения: %s%%")
   (finance-kpi-unpriced-note      . "+%d без курса")
   (finance-kpi-tx-count           . "%d опер.")
   (finance-chart-expenses         . "Структура расходов")
   (finance-chart-cashflow         . "Динамика потока")
   (finance-chart-other            . "Прочее")
   (finance-section-recent         . "Последние операции (%d из %d)")
   (finance-section-actions        . "Действия")
   (finance-section-journal        . "Операции (%d)")
   (finance-section-balances       . "Остатки по счетам на %s")
   (finance-section-net-worth      . "Сводка в базовой валюте")
   (finance-section-prices         . "История рыночных курсов (P)")
   (finance-section-latest-rates   . "Актуальные курсы к %s")
   (finance-section-io-export      . "Экспорт данных за период")
   (finance-section-io-import      . "Импорт проводок")
   (finance-section-io-formats     . "Зарегистрированные форматы")
   (finance-btn-new-tx             . "Новая проводка")
   (finance-btn-journal            . "Полный журнал")
   (finance-btn-balances           . "Баланс по счетам")
   (finance-btn-io                 . "Импорт/Экспорт")
   (finance-btn-prices             . "Курсы (P)")
   (finance-btn-back               . "Назад в Финансы")
   (finance-btn-filter             . "Фильтр")
   (finance-btn-clear-filter       . "Сбросить фильтр")
   (finance-btn-toggle-real        . "Только реальные: %s")
   (finance-btn-add-price          . "Добавить / обновить курс")
   (finance-btn-export-vault       . "Экспорт в хранилище")
   (finance-btn-export-preview     . "Предпросмотр экспорта")
   (finance-btn-import-vault       . "Импорт из файла хранилища")
   (finance-btn-import-text        . "Импорт из текста")
   (finance-yes                    . "Да")
   (finance-no                     . "Нет")
   (finance-col-date               . "Дата")
   (finance-col-status             . "Ст")
   (finance-col-description        . "Описание")
   (finance-col-accounts           . "Счета")
   (finance-col-amount             . "Сумма")
   (finance-col-tags               . "Теги")
   (finance-col-account            . "Счёт")
   (finance-col-period-change      . "Оборот за период")
   (finance-col-balance            . "Остаток на конец")
   (finance-col-base-equiv         . "В базовой")
   (finance-col-commodity          . "Валюта / Актив")
   (finance-col-rate               . "Курс")
   (finance-col-target             . "Валюта котировки")
   (finance-empty-txs              . "За выбранный период проводок нет.")
   (finance-empty-balances         . "На эту дату ненулевых остатков по счетам нет.")
   (finance-empty-prices           . "В ledger/prices.journal пока не записано ни одного курса.")
   (finance-filter-active          . "Активный фильтр: %s")
   (finance-filter-prompt          . "Фильтр (текст, счёт или тег:значение): ")
   (finance-group-assets           . "Активы")
   (finance-group-liabilities      . "Обязательства")
   (finance-group-equity           . "Капитал")
   (finance-group-income           . "Доходы")
   (finance-group-expenses         . "Расходы")
   (finance-group-other            . "Прочее")
   (finance-net-worth-label        . "Чистые активы (Активы - Обязательства)")
   (finance-unconverted-warning    . "Внимание: для %d остатков нет курса в %s, они не включены в итог.")
   ;; Единая форма проводки
   (finance-form-tx-title          . "Новая финансовая проводка")
   (finance-form-tx-desc           . "Единая форма для всех денежных операций. Раскройте «Расширенные поля» для сплитов, курсов обмена, тегов и проверки остатка.")
   (finance-field-date             . "Дата")
   (finance-field-description      . "Описание")
   (finance-field-from-account     . "Счёт списания")
   (finance-field-to-account       . "Счёт зачисления")
   (finance-field-amount           . "Сумма")
   (finance-field-currency         . "Валюта")
   (finance-field-advanced         . "Расширенные поля")
   (finance-field-extra-postings   . "Дополнительные строки проводки")
   (finance-field-extra-hint       . "Счёт списания получает -Сумму; доп. строки используют сумму со знаком (+зачисление / -списание); Счёт зачисления получает остаток.")
   (finance-field-add-posting      . "Добавить строку")
   (finance-field-posting-account  . "Счёт")
   (finance-field-posting-amount   . "Сумма со знаком")
   (finance-field-posting-currency . "Валюта")
   (finance-field-posting-comment  . "Комментарий / Теги")
   (finance-field-date2            . "Вторичная дата (=)")
   (finance-field-status           . "Статус")
   (finance-status-none            . "Без отметки")
   (finance-status-cleared         . "* Проведено")
   (finance-status-pending         . "! В обработке")
   (finance-field-code             . "Номер документа (CODE)")
   (finance-field-cost-type        . "Режим курса обмена")
   (finance-cost-none              . "Без конвертации")
   (finance-cost-unit              . "@ За единицу")
   (finance-cost-total             . "@@ За всю сумму")
   (finance-field-cost-amount      . "Курс / итоговая сумма")
   (finance-field-cost-currency    . "Валюта курса")
   (finance-field-tag-client       . "Тег: client")
   (finance-field-tag-asset        . "Тег: asset")
   (finance-field-tag-impulse      . "Тег: impulse:yes")
   (finance-field-tag-extra        . "Доп. теги / заметка")
   (finance-field-assert-amount    . "Проверка остатка (=)")
   (finance-field-assert-currency  . "Валюта проверки остатка")
   (finance-field-assert-hint      . "Ожидаемый остаток на счёте списания после этой проводки.")
   (finance-err-same-account       . "Счёт списания и счёт зачисления не должны совпадать.")
   (finance-err-cost-incomplete    . "Укажите и величину курса обмена, и валюту курса.")
   (finance-err-cost-mode-missing  . "Выберите режим курса (@ или @@) при указании курса обмена.")
   (finance-err-split-multi-empty  . "Пустую сумму можно оставить не более чем в одной доп. строке.")
   (finance-err-split-zero-rem     . "Доп. строки уже покрывают всю сумму; уменьшите строку или увеличьте общую сумму.")
   (finance-err-parse-failed       . "Не удалось разобрать проводку в формате hledger: %s")
   (finance-err-save-failed        . "Ошибка сохранения проводки: %s")
   (finance-msg-tx-saved           . "Проводка сохранена в журнал (%s).")
   ;; Форма курсов
   (finance-form-price-title       . "Добавить / обновить курс (P)")
   (finance-form-price-desc        . "Записывает историческую директиву P в ledger/prices.journal через leff-vault.")
   (finance-field-price-commodity  . "Валюта / Актив")
   (finance-field-price-amount     . "Цена за 1 единицу")
   (finance-field-price-target     . "Валюта котировки")
   (finance-err-price-same-comm    . "Валюта и валюта котировки должны различаться.")
   (finance-msg-price-saved        . "Записан курс: 1 %s = %s %s (%s).")
   ;; Формы импорта/экспорта
   (finance-form-export-title      . "Экспорт проводок за период")
   (finance-form-import-v-title    . "Импорт проводок из хранилища")
   (finance-form-import-t-title    . "Импорт проводок из текста")
   (finance-field-io-format        . "Формат")
   (finance-field-io-format-auto   . "Автоопределение")
   (finance-field-io-vault-path    . "Путь файла в хранилище")
   (finance-field-io-delimiter     . "Разделитель CSV")
   (finance-field-io-bank-acc      . "Счёт банка по умолчанию")
   (finance-field-io-exp-acc       . "Счёт расходов по умолчанию")
   (finance-field-io-inc-acc       . "Счёт доходов по умолчанию")
   (finance-field-io-text          . "Исходные данные")
   (finance-msg-exported-vault     . "Экспортировано проводок: %d -> хранилище: %s")
   (finance-msg-imported-summary   . "Импортировано проводок: %d (пропущено: %d).")
   (finance-err-io-failed          . "Ошибка импорта/экспорта: %s")
   (finance-err-vault-file-missing . "Файл в хранилище не найден: %s")
   (finance-export-preview-buf     . "*LEFF Экспорт финансов*")
   (finance-export-preview-hint    . "Нажмите q, чтобы закрыть предпросмотр.")
   ;; Справка
   (finance-help-title             . "Справка по разделу «Финансы»")
   (finance-help-body              . "Клавиши в разделе «Финансы»:\n  1  Новая проводка (единая форма с раскрываемыми расширенными полями)\n  2  Полный журнал операций с фильтрацией\n  3  Баланс по счетам и чистые активы в базовой валюте\n  4  Импорт и экспорт через leff-io и leff-vault\n  5  Рыночные курсы (директивы P в ledger/prices.journal)\n  < / >  Предыдущий / следующий период анализа\n  w / M / Q / Y  Выбор периода (Неделя / Месяц / Квартал / Год)\n  0  Вернуться к текущему периоду\n  b  Назад на главный экран раздела «Финансы»")))

;; ============================================================================
;; 3. Module State
;; ============================================================================

(defconst leff-mod-finance--valid-periods '(week month quarter year)
  "Ordered list of analysis periods supported by the Finance screen.")

(defconst leff-mod-finance--views
  '(finance finance-journal finance-balances finance-io finance-prices)
  "View symbols managed by `leff-mod-finance'.")

(defvar leff-mod-finance--period leff-mod-finance-default-period
  "Currently selected analysis period (`week', `month', `quarter', `year').")

(defvar leff-mod-finance--ref-date nil
  "Reference ISO date string `YYYY-MM-DD' for the active period, or nil for today.")

(defvar leff-mod-finance--journal-filter nil
  "Active search/tag filter string for the Full Journal sub-view, or nil.")

(defvar leff-mod-finance--balances-real-only nil
  "When non-nil, the Account Balances view excludes virtual postings.")

(defvar leff-mod-finance--bus-subscribed-p nil
  "Non-nil once `leff-mod-finance' has subscribed to `leff-bus' events.")

;; ============================================================================
;; 4. Date, Period, and Formatting Helpers
;; ============================================================================

(defun leff-mod-finance--date-to-iso (date)
  "Convert DATE (list `(Y M D)' or ISO string) into `YYYY-MM-DD' string."
  (cond
   ((null date) (leff-time-today-iso))
   ((stringp date) (string-trim date))
   ((listp date) (leff-time-format-date date))
   (t (leff-time-today-iso))))

(defun leff-mod-finance--date-to-list (date)
  "Convert DATE (list `(Y M D)' or ISO string) into `(YEAR MONTH DAY)'."
  (cond
   ((null date) (leff-time-today))
   ((and (listp date) (= (length date) 3)) date)
   ((stringp date) (or (leff-time-parse-date date t) (leff-time-today)))
   (t (leff-time-today))))

(defun leff-mod-finance--active-ref-date ()
  "Return the active reference ISO date string (`YYYY-MM-DD')."
  (or leff-mod-finance--ref-date (leff-time-today-iso)))

(defun leff-mod-finance--add-months (date-list delta-months)
  "Shift DATE-LIST `(Y M D)' by integer DELTA-MONTHS, clamping day of month."
  (let* ((y (nth 0 date-list))
         (m (nth 1 date-list))
         (d (nth 2 date-list))
         (total (+ (* y 12) (1- m) delta-months))
         (new-y (floor total 12))
         (new-m (1+ (mod total 12)))
         (max-d (leff-time-days-in-month new-y new-m)))
    (list new-y new-m (min d max-d))))

(defun leff-mod-finance-set-period (period &optional ref-date no-refresh)
  "Set active Finance analysis PERIOD and optional REF-DATE.
Publishes `:period-changed' on `leff-bus' and refreshes the active Finance
view unless NO-REFRESH is non-nil."
  (when (memq period leff-mod-finance--valid-periods)
    (setq leff-mod-finance--period period))
  (when ref-date
    (setq leff-mod-finance--ref-date
          (if (eq ref-date 'today)
              nil
            (leff-mod-finance--date-to-iso ref-date))))
  (leff-bus-publish :period-changed
                    (list :period leff-mod-finance--period
                          :ref-date (leff-mod-finance--active-ref-date)))
  (unless no-refresh
    (when (memq (leff-ui-current-view) leff-mod-finance--views)
      (leff-ui-refresh))))

(defun leff-mod-finance-shift-period (delta)
  "Shift the active Finance period backward (DELTA < 0) or forward (DELTA > 0)."
  (let* ((cur (leff-mod-finance--date-to-list
               (leff-mod-finance--active-ref-date)))
         (next-date
          (cond
           ((eq leff-mod-finance--period 'week)
            (leff-time-add-days cur (* delta 7)))
           ((eq leff-mod-finance--period 'month)
            (leff-mod-finance--add-months (list (nth 0 cur) (nth 1 cur) 1) delta))
           ((eq leff-mod-finance--period 'quarter)
            (leff-mod-finance--add-months (list (nth 0 cur) (nth 1 cur) 1)
                                          (* delta 3)))
           ((eq leff-mod-finance--period 'year)
            (leff-mod-finance--add-months cur (* delta 12)))
           (t cur))))
    (leff-mod-finance-set-period leff-mod-finance--period
                                 (leff-mod-finance--date-to-iso next-date))))

(defun leff-mod-finance--period-is-current-p ()
  "Return non-nil when the active period contains today's date."
  (let* ((today (leff-time-today-iso))
         (bounds (leff-time-period-bounds leff-mod-finance--period
                                          (leff-mod-finance--active-ref-date)))
         (start (leff-mod-finance--date-to-iso (car bounds)))
         (end (leff-mod-finance--date-to-iso (cdr bounds))))
    (and (not (string< today start))
         (not (string< end today)))))

(defun leff-mod-finance--truncate (str max-len)
  "Truncate STR to MAX-LEN characters using ASCII ellipsis."
  (let ((s (if (stringp str) str (format "%s" (or str "")))))
    (cond
     ((<= (length s) max-len) s)
     ((> max-len 3) (concat (substring s 0 (- max-len 3)) "..."))
     ((> max-len 0) (substring s 0 max-len))
     (t ""))))

(defun leff-mod-finance--format-money (amount &optional currency signed-p)
  "Format Calc number AMOUNT with optional CURRENCY via `leff-math'.
When SIGNED-P is non-nil, prepend `+' to strictly positive amounts."
  (let* ((val (if (leff-math-number-p amount) amount (or (leff-math-parse amount t) 0)))
         (prefix (if (and signed-p (leff-math-pos-p val)) "+" ""))
         (num-str (leff-math-format val 2 " " "."))
         (cur (when (and (stringp currency) (not (string-empty-p (string-trim currency))))
                (string-trim currency))))
    (if cur
        (concat prefix num-str " " cur)
      (concat prefix num-str))))

(defun leff-mod-finance--format-exact-number (val)
  "Format Calc number VAL cleanly for hledger journal output without floats."
  (let ((m (if (leff-math-number-p val) val (leff-math-parse val))))
    (if (leff-math-equal-p m (leff-math-round m 2))
        (leff-math-format m 2 "" ".")
      (let ((s (leff-math-format m 8 "" ".")))
        (if (string-match-p "\\." s)
            (let ((trimmed (replace-regexp-in-string "0+\\'" "" s)))
              (if (string-suffix-p "." trimmed)
                  (concat trimmed "00")
                trimmed))
          s)))))

(defun leff-mod-finance--format-hledger-commodity (currency)
  "Format CURRENCY symbol for valid hledger journal syntax."
  (let ((c (string-trim (or currency ""))))
    (cond
     ((string-empty-p c) "")
     ((string-match-p "[[:space:]0-9.,;:@=\"]" c)
      (format "\"%s\"" (replace-regexp-in-string "\"" "" c)))
     (t c))))

(defun leff-mod-finance--format-hledger-amount (amount currency)
  "Format exact Calc AMOUNT and CURRENCY as an hledger amount token."
  (let ((num (leff-mod-finance--format-exact-number amount))
        (comm (leff-mod-finance--format-hledger-commodity currency)))
    (if (string-empty-p comm)
        num
      (concat num " " comm))))

;; ============================================================================
;; 5. Account Classification, Posting Extraction & Currency Conversion
;; ============================================================================

(defun leff-mod-finance--account-top-segment (account)
  "Return the top-level colon-delimited segment of ACCOUNT."
  (let ((trimmed (string-trim (or account ""))))
    (if (string-match "\\`\\([^:]+\\)" trimmed)
        (match-string 1 trimmed)
      trimmed)))

(defun leff-mod-finance--account-category (account)
  "Return a 2-level display category label for ACCOUNT."
  (let* ((parts (split-string (string-trim (or account "")) ":" t)))
    (cond
     ((>= (length parts) 2) (nth 1 parts))
     ((= (length parts) 1) (nth 0 parts))
     (t (leff-t 'finance-chart-other)))))

(defun leff-mod-finance--prefix-match-p (top prefixes)
  "Return non-nil if string TOP matches any item in PREFIXES case-insensitively."
  (let ((down (downcase (or top ""))))
    (cl-some (lambda (p) (string= down (downcase p))) prefixes)))

(defun leff-mod-finance--classify-account (account)
  "Classify ACCOUNT into a top-level accounting category symbol.
Returns one of `assets', `liabilities', `equity', `income', `expenses',
or `other'."
  (let ((top (leff-mod-finance--account-top-segment account)))
    (cond
     ((leff-mod-finance--prefix-match-p top leff-mod-finance-asset-prefixes) 'assets)
     ((leff-mod-finance--prefix-match-p top leff-mod-finance-liability-prefixes) 'liabilities)
     ((leff-mod-finance--prefix-match-p top leff-mod-finance-equity-prefixes) 'equity)
     ((leff-mod-finance--prefix-match-p top leff-mod-finance-income-prefixes) 'income)
     ((leff-mod-finance--prefix-match-p top leff-mod-finance-expense-prefixes) 'expenses)
     (t 'other))))

(defun leff-mod-finance--posting-account (p)
  "Extract account string from posting P (`leff-posting' struct or plist)."
  (cond
   ((leff-posting-p p) (or (leff-posting-account p) ""))
   ((and (listp p) (keywordp (car p))) (or (plist-get p :account) ""))
   ((listp p) (or (cdr (assq :account p)) (cdr (assq 'account p)) ""))
   (t "")))

(defun leff-mod-finance--posting-amount-pair (p)
  "Extract `(CALC-NUMBER . COMMODITY-STRING)' from posting P, or nil if absent."
  (let* ((raw-amt (cond
                   ((leff-posting-p p) (leff-posting-amount p))
                   ((and (listp p) (keywordp (car p))) (plist-get p :amount))
                   ((listp p) (or (cdr (assq :amount p)) (cdr (assq 'amount p))))
                   (t nil)))
         (raw-comm (cond
                    ((leff-posting-p p) (leff-posting-commodity p))
                    ((and (listp p) (keywordp (car p))) (plist-get p :commodity))
                    ((listp p) (or (cdr (assq :commodity p)) (cdr (assq 'commodity p))))
                    (t ""))))
    (cond
     ((null raw-amt) nil)
     ((leff-math-number-p raw-amt)
      (cons raw-amt (string-trim (or raw-comm ""))))
     ((stringp raw-amt)
      (let ((n (leff-math-parse raw-amt t)))
        (when n (cons n (string-trim (or raw-comm ""))))))
     ((and (listp raw-amt) (keywordp (car raw-amt)))
      (let ((q (or (plist-get raw-amt :quantity) (plist-get raw-amt :amount)))
            (c (or (plist-get raw-amt :commodity) raw-comm "")))
        (when q
          (let ((n (if (leff-math-number-p q) q (leff-math-parse q t))))
            (when n (cons n (string-trim (or c ""))))))))
     ((consp raw-amt)
      (let ((n (if (leff-math-number-p (car raw-amt))
                   (car raw-amt)
                 (leff-math-parse (car raw-amt) t))))
        (when n
          (cons n (string-trim (or (and (stringp (cdr raw-amt)) (cdr raw-amt))
                                   raw-comm ""))))))
     (t nil))))

(defun leff-mod-finance--posting-virtual-p (p)
  "Return non-nil if posting P is virtual."
  (cond
   ((leff-posting-p p) (not (null (leff-posting-virtual-type p))))
   ((and (listp p) (keywordp (car p)))
    (not (null (or (plist-get p :virtual-type) (plist-get p :virtual)))))
   (t nil)))

(defun leff-mod-finance--tx-tags-list (tx)
  "Return normalized list of `key:val' or `tag' strings for TX."
  (let* ((tx-tags (when (leff-tx-p tx) (leff-tx-tags tx)))
         (comment-tags (when (and (leff-tx-p tx) (stringp (leff-tx-comment tx)))
                         (leff-hledger-parse-tags (leff-tx-comment tx))))
         (post-tags nil)
         (seen (make-hash-table :test 'equal))
         (out nil))
    (when (leff-tx-p tx)
      (dolist (p (leff-tx-postings tx))
        (when (leff-posting-p p)
          (dolist (tg (leff-posting-tags p))
            (push tg post-tags)))))
    (dolist (item (append tx-tags comment-tags (nreverse post-tags)))
      (let ((s (cond
                ((stringp item) (string-trim item))
                ((consp item)
                 (let ((k (string-trim (format "%s" (car item))))
                       (v (string-trim (format "%s" (or (cdr item) "")))))
                   (if (string-empty-p v) k (concat k ":" v))))
                (t ""))))
        (when (and (not (string-empty-p s)) (not (gethash s seen)))
          (puthash s t seen)
          (push s out))))
    (nreverse out)))

(defun leff-mod-finance--base-currency (&optional period-data)
  "Determine the active base currency without hardcoding any default country.
Prefers `:currency' from `leff-settings', then falls back to the first
commodity found in PERIOD-DATA or recorded market prices."
  (let ((configured (string-trim (or (leff-ui-get-setting :currency "") ""))))
    (if (not (string-empty-p configured))
        configured
      (let ((found nil))
        (when period-data
          (dolist (acc-entry (or (plist-get period-data :closing-balances)
                                 (plist-get period-data :period-changes)))
            (unless found
              (dolist (comm-entry (cdr acc-entry))
                (when (and (null found)
                           (stringp (car comm-entry))
                           (not (string-empty-p (string-trim (car comm-entry)))))
                  (setq found (string-trim (car comm-entry))))))))
        (unless found
          (let ((prices (ignore-errors (leff-hledger-list-prices))))
            (when prices
              (setq found (plist-get (car (last prices)) :price-commodity)))))
        (or found "")))))

(defun leff-mod-finance--known-currencies ()
  "Collect known currencies from settings, balances, and `prices.journal'."
  (let ((seen (make-hash-table :test 'equal))
        (out nil))
    (cl-labels ((add-cur (c)
                  (when (stringp c)
                    (let ((s (string-trim c)))
                      (when (and (not (string-empty-p s))
                                 (not (gethash s seen)))
                        (puthash s t seen)
                        (push s out))))))
      (add-cur (leff-ui-get-setting :currency ""))
      (dolist (p (or (ignore-errors (leff-hledger-list-prices)) nil))
        (add-cur (plist-get p :commodity))
        (add-cur (plist-get p :price-commodity)))
      (dolist (acc-entry (or (ignore-errors
                               (leff-hledger-balances-as-of (leff-time-today-iso)))
                             nil))
        (dolist (comm-entry (cdr acc-entry))
          (add-cur (car comm-entry)))))
    (nreverse out)))

(defun leff-mod-finance--known-accounts ()
  "Collect account candidates from ledger journals and IO defaults."
  (let ((seen (make-hash-table :test 'equal))
        (out nil))
    (cl-labels ((add-acc (a)
                  (when (stringp a)
                    (let ((s (string-trim a)))
                      (when (and (not (string-empty-p s))
                                 (not (gethash s seen)))
                        (puthash s t seen)
                        (push s out))))))
      (dolist (a (or (ignore-errors (leff-hledger-list-accounts)) nil))
        (add-acc a))
      (add-acc leff-io-default-bank-account)
      (add-acc leff-io-default-expense-account)
      (add-acc leff-io-default-income-account))
    (sort out #'string<)))

(defun leff-mod-finance--price-rate-cache (base-currency)
  "Build a hash table mapping commodity string -> exact Calc rate to BASE-CURRENCY.
Uses `leff-hledger-latest-price' (direct and inverse quotes) and performs
one transitive hop through intermediate currencies recorded in `prices.journal'."
  (let ((rates (make-hash-table :test 'equal))
        (base (string-trim (or base-currency ""))))
    (unless (string-empty-p base)
      (puthash base (leff-math-parse "1") rates)
      (let* ((all-prices (or (ignore-errors (leff-hledger-list-prices)) nil))
             (commodities (make-hash-table :test 'equal)))
        (dolist (p all-prices)
          (puthash (plist-get p :commodity) t commodities)
          (puthash (plist-get p :price-commodity) t commodities))
        ;; Direct / inverse lookup via leff-hledger-latest-price
        (maphash
         (lambda (comm _)
           (unless (gethash comm rates)
             (let ((quote (ignore-errors (leff-hledger-latest-price comm base))))
               (when (and quote (plist-get quote :amount))
                 (puthash comm (plist-get quote :amount) rates)))))
         commodities)
        ;; One-hop transitive bridge: comm -> mid -> base
        (maphash
         (lambda (comm _)
           (unless (gethash comm rates)
             (let ((resolved nil))
               (maphash
                (lambda (mid mid-to-base)
                  (when (and (null resolved)
                             (not (string= mid comm))
                             (not (string= mid base)))
                    (let ((hop (ignore-errors (leff-hledger-latest-price comm mid))))
                      (when (and hop (plist-get hop :amount))
                        (setq resolved
                              (leff-math-mul (plist-get hop :amount) mid-to-base))))))
                rates)
               (when resolved
                 (puthash comm resolved rates)))))
         commodities)))
    rates))

(defun leff-mod-finance--convert-to-base (amount commodity base-currency rate-cache)
  "Convert AMOUNT in COMMODITY to BASE-CURRENCY using RATE-CACHE.
Returns exact Calc number, or nil if no conversion rate is available."
  (let ((comm (string-trim (or commodity "")))
        (base (string-trim (or base-currency ""))))
    (cond
     ((leff-math-zero-p amount) 0)
     ((or (string-empty-p base) (string-empty-p comm) (string= comm base))
      amount)
     (t
      (let ((rate (or (gethash comm rate-cache)
                      (let ((q (ignore-errors (leff-hledger-latest-price comm base))))
                        (when (and q (plist-get q :amount))
                          (puthash comm (plist-get q :amount) rate-cache)
                          (plist-get q :amount))))))
        (when rate
          (leff-math-mul amount rate)))))))

(defun leff-mod-finance--sum-comm-alist-to-base (comm-alist base-currency rate-cache)
  "Convert COMM-ALIST `((COMMODITY . CALC-NUM) ...)' to BASE-CURRENCY.
Returns a cons `(TOTAL-CALC . UNCONVERTED-COUNT)'."
  (let ((total 0)
        (unconverted 0))
    (dolist (entry comm-alist)
      (let* ((comm (car entry))
             (amt (cdr entry))
             (conv (leff-mod-finance--convert-to-base
                    amt comm base-currency rate-cache)))
        (if conv
            (setq total (leff-math-add total conv))
          (unless (leff-math-zero-p amt)
            (setq unconverted (1+ unconverted))))))
    (cons total unconverted)))

;; ============================================================================
;; 6. Analytics Computation (KPIs, Categories, Cashflow Buckets)
;; ============================================================================

(defun leff-mod-finance--compute-buckets (period start-iso end-iso)
  "Compute chronological chart buckets for PERIOD in [START-ISO, END-ISO].
Returns a list of plists `(:label STR :start ISO :end ISO)'."
  (cond
   ((eq period 'week)
    (let ((cur (leff-mod-finance--date-to-list start-iso))
          (buckets nil))
      (dotimes (_ 7)
        (let ((iso (leff-mod-finance--date-to-iso cur)))
          (push (list :label (substring iso 5 10) :start iso :end iso) buckets)
          (setq cur (leff-time-add-days cur 1))))
      (nreverse buckets)))
   ((eq period 'month)
    (let* ((s-list (leff-mod-finance--date-to-list start-iso))
           (y (nth 0 s-list))
           (m (nth 1 s-list))
           (last-day (leff-time-days-in-month y m))
           (ranges (list (cons 1 7)
                         (cons 8 14)
                         (cons 15 21)
                         (cons 22 last-day)))
           (buckets nil))
      (dolist (r ranges)
        (let* ((d1 (car r))
               (d2 (cdr r))
               (s (format "%04d-%02d-%02d" y m d1))
               (e (format "%04d-%02d-%02d" y m d2))
               (lbl (format "%02d-%02d" d1 d2)))
          (push (list :label lbl :start s :end e) buckets)))
      (nreverse buckets)))
   ((or (eq period 'quarter) (eq period 'year))
    (let ((months (leff-time-months-in-range start-iso end-iso))
          (buckets nil))
      (dolist (ym months)
        (let* ((y (if (consp ym) (car ym)
                    (string-to-number (substring ym 0 4))))
               (m (if (consp ym) (cdr ym)
                    (string-to-number (substring ym 5 7))))
               (last-d (leff-time-days-in-month y m))
               (s (format "%04d-%02d-%02d" y m 1))
               (e (format "%04d-%02d-%02d" y m last-d))
               (lbl (if (eq period 'quarter)
                        (leff-mod-finance--truncate (leff-time-month-name m) 9)
                      (format "%02d" m))))
          (push (list :label lbl :start s :end e) buckets)))
      (nreverse buckets)))
   (t
    (list (list :label (substring start-iso 5 10)
                :start start-iso
                :end end-iso)))))

(defun leff-mod-finance--tx-flow-contributions (tx base-currency rate-cache)
  "Return `(INCOME-CALC . EXPENSE-CALC)' contributed by TX in BASE-CURRENCY.
Follows standard double-entry conventions: Income postings are negated
into positive revenue, Expense postings are accumulated positively."
  (let ((inc 0)
        (exp 0))
    (when (leff-tx-p tx)
      (dolist (p (leff-tx-postings tx))
        (unless (leff-mod-finance--posting-virtual-p p)
          (let* ((acc (leff-mod-finance--posting-account p))
                 (cls (leff-mod-finance--classify-account acc))
                 (pair (leff-mod-finance--posting-amount-pair p)))
            (when pair
              (let ((conv (leff-mod-finance--convert-to-base
                           (car pair) (cdr pair) base-currency rate-cache)))
                (when conv
                  (cond
                   ((eq cls 'income)
                    (setq inc (leff-math-add inc (leff-math-neg conv))))
                   ((eq cls 'expenses)
                    (setq exp (leff-math-add exp conv)))))))))))
    (cons inc exp)))

(defun leff-mod-finance-period-summary (&optional period ref-date)
  "Compute a full financial summary plist for PERIOD and REF-DATE.
Safe to call from other LEFF modules (such as dashboard or risk).
Returns a plist with `:period', `:start', `:end', `:base-currency',
`:income', `:expense', `:net', `:assets', `:liabilities', `:net-worth',
`:unconverted-assets', `:expense-categories', `:cashflow-labels',
`:cashflow-income', `:cashflow-expense', `:transactions', and `:raw'."
  (let* ((eff-period (or period leff-mod-finance--period))
         (eff-ref (or ref-date (leff-mod-finance--active-ref-date)))
         (data (condition-case nil
                   (leff-hledger-load-period eff-period eff-ref)
                 (error
                  (let ((b (leff-time-period-bounds eff-period eff-ref)))
                    (list :period eff-period
                          :start (leff-mod-finance--date-to-iso (car b))
                          :end (leff-mod-finance--date-to-iso (cdr b))
                          :opening-balances nil
                          :period-changes nil
                          :closing-balances nil
                          :transactions nil)))))
         (start-iso (plist-get data :start))
         (end-iso (plist-get data :end))
         (base-cur (leff-mod-finance--base-currency data))
         (rate-cache (leff-mod-finance--price-rate-cache base-cur))
         (changes (plist-get data :period-changes))
         (closing (plist-get data :closing-balances))
         (txs (plist-get data :transactions))
         (income-total 0)
         (expense-total 0)
         (assets-total 0)
         (liabilities-total 0)
         (unconverted-assets 0)
         (cat-ht (make-hash-table :test 'equal)))
    ;; Period income, expenses, and expense breakdown by category
    (dolist (acc-entry changes)
      (let* ((acc (car acc-entry))
             (cls (leff-mod-finance--classify-account acc))
             (res (leff-mod-finance--sum-comm-alist-to-base
                   (cdr acc-entry) base-cur rate-cache))
             (val (car res)))
        (cond
         ((eq cls 'income)
          (setq income-total (leff-math-add income-total (leff-math-neg val))))
         ((eq cls 'expenses)
          (setq expense-total (leff-math-add expense-total val))
          (when (leff-math-pos-p val)
            (let* ((cat (leff-mod-finance--account-category acc))
                   (prev (or (gethash cat cat-ht) 0)))
              (puthash cat (leff-math-add prev val) cat-ht)))))))
    ;; Closing Assets & Liabilities in base currency
    (dolist (acc-entry closing)
      (let* ((acc (car acc-entry))
             (cls (leff-mod-finance--classify-account acc))
             (res (leff-mod-finance--sum-comm-alist-to-base
                   (cdr acc-entry) base-cur rate-cache)))
        (cond
         ((eq cls 'assets)
          (setq assets-total (leff-math-add assets-total (car res)))
          (setq unconverted-assets (+ unconverted-assets (cdr res))))
         ((eq cls 'liabilities)
          (setq liabilities-total (leff-math-add liabilities-total (car res)))))))
    ;; Build sorted expense category pairs with tail grouping
    (let ((cat-pairs nil))
      (maphash (lambda (k v)
                 (when (leff-math-pos-p v)
                   (push (cons k v) cat-pairs)))
               cat-ht)
      (setq cat-pairs
            (sort cat-pairs
                  (lambda (a b) (> (leff-math-cmp (cdr a) (cdr b)) 0))))
      (when (> (length cat-pairs) leff-mod-finance-max-expense-categories)
        (let* ((keep-n (max 1 (1- leff-mod-finance-max-expense-categories)))
               (head (seq-take cat-pairs keep-n))
               (tail (seq-drop cat-pairs keep-n))
               (other-sum (leff-math-sum (mapcar #'cdr tail))))
          (setq cat-pairs
                (append head
                        (list (cons (leff-t 'finance-chart-other) other-sum))))))
      ;; Build cashflow dynamics buckets
      (let* ((buckets (leff-mod-finance--compute-buckets eff-period start-iso end-iso))
             (b-count (length buckets))
             (b-inc (make-vector b-count 0))
             (b-exp (make-vector b-count 0)))
        (dolist (tx txs)
          (let* ((d-iso (leff-mod-finance--date-to-iso (leff-tx-date tx)))
                 (flow (leff-mod-finance--tx-flow-contributions
                        tx base-cur rate-cache))
                 (idx 0)
                 (placed nil))
            (while (and (< idx b-count) (not placed))
              (let ((b (nth idx buckets)))
                (when (and (not (string< d-iso (plist-get b :start)))
                           (not (string< (plist-get b :end) d-iso)))
                  (aset b-inc idx (leff-math-add (aref b-inc idx) (car flow)))
                  (aset b-exp idx (leff-math-add (aref b-exp idx) (cdr flow)))
                  (setq placed t)))
              (setq idx (1+ idx)))))
        (list :period eff-period
              :start start-iso
              :end end-iso
              :base-currency base-cur
              :income income-total
              :expense expense-total
              :net (leff-math-sub income-total expense-total)
              :assets assets-total
              :liabilities liabilities-total
              :net-worth (leff-math-add assets-total liabilities-total)
              :unconverted-assets unconverted-assets
              :expense-categories cat-pairs
              :cashflow-labels (mapcar (lambda (b) (plist-get b :label)) buckets)
              :cashflow-income (append b-inc nil)
              :cashflow-expense (append b-exp nil)
              :transactions txs
              :raw data)))))

;; ============================================================================
;; 7. UI Rendering Helpers (Period Bar & Transaction Rows)
;; ============================================================================

(defun leff-mod-finance--period-bindings ()
  "Return standard keybindings alist for period switching."
  (list (cons "<" (lambda () (interactive) (leff-mod-finance-shift-period -1)))
        (cons ">" (lambda () (interactive) (leff-mod-finance-shift-period 1)))
        (cons "w" (lambda () (interactive) (leff-mod-finance-set-period 'week)))
        (cons "M" (lambda () (interactive) (leff-mod-finance-set-period 'month)))
        (cons "Q" (lambda () (interactive) (leff-mod-finance-set-period 'quarter)))
        (cons "Y" (lambda () (interactive) (leff-mod-finance-set-period 'year)))
        (cons "0" (lambda () (interactive)
                    (leff-mod-finance-set-period leff-mod-finance--period 'today)))))

(defun leff-mod-finance--render-period-bar (start-iso end-iso)
  "Insert the interactive period selector bar for [START-ISO, END-ISO]."
  (insert leff-ui-indent
          (propertize (concat (leff-t 'finance-period-label) ": ") 'face 'bold))
  (leff-ui-action-button nil (leff-t 'finance-period-prev)
                         (lambda () (leff-mod-finance-shift-period -1)))
  (insert " ")
  (dolist (spec (list (list 'week "w")
                      (list 'month "M")
                      (list 'quarter "Q")
                      (list 'year "Y")))
    (let ((p (nth 0 spec))
          (k (nth 1 spec)))
      (leff-ui-action-button k (leff-time-period-label p)
                             (lambda () (leff-mod-finance-set-period p))
                             (eq leff-mod-finance--period p))
      (insert " ")))
  (leff-ui-action-button nil (leff-t 'finance-period-next)
                         (lambda () (leff-mod-finance-shift-period 1)))
  (unless (leff-mod-finance--period-is-current-p)
    (insert " ")
    (leff-ui-action-button "0" (leff-t 'finance-period-today)
                           (lambda ()
                             (leff-mod-finance-set-period
                              leff-mod-finance--period 'today))))
  (insert "\n"
          leff-ui-indent
          (propertize (format "%s .. %s" start-iso end-iso) 'face 'shadow)
          "\n\n"))

(defun leff-mod-finance--tx-summary-fields (tx)
  "Extract compact display fields from transaction TX.
Returns plist `(:date :status :desc :accounts :amount-str :amount-face :tags)'."
  (let* ((date-iso (leff-mod-finance--date-to-iso (leff-tx-date tx)))
         (st (leff-tx-status tx))
         (st-str (cond
                  ((or (eq st 'cleared) (equal st "*")) "*")
                  ((or (eq st 'pending) (equal st "!")) "!")
                  (t " ")))
         (code (leff-tx-code tx))
         (desc-base (or (leff-tx-description tx) ""))
         (desc (if (and (stringp code) (not (string-empty-p (string-trim code))))
                   (format "(%s) %s" (string-trim code) desc-base)
                 desc-base))
         (postings (leff-tx-postings tx))
         (from-accs nil)
         (to-accs nil)
         (primary-amt nil)
         (primary-cur "")
         (amt-face 'default)
         (has-income nil)
         (has-expense nil))
    (dolist (p postings)
      (let* ((acc (leff-mod-finance--posting-account p))
             (cls (leff-mod-finance--classify-account acc))
             (pair (leff-mod-finance--posting-amount-pair p)))
        (when (eq cls 'income) (setq has-income t))
        (when (eq cls 'expenses) (setq has-expense t))
        (cond
         ((and pair (leff-math-neg-p (car pair)))
          (push acc from-accs))
         ((and pair (leff-math-pos-p (car pair)))
          (push acc to-accs)
          (unless primary-amt
            (setq primary-amt (car pair)
                  primary-cur (cdr pair))))
         (t
          (push acc to-accs)))))
    ;; Fallback primary amount from first posting with any amount
    (unless primary-amt
      (dolist (p postings)
        (unless primary-amt
          (let ((pair (leff-mod-finance--posting-amount-pair p)))
            (when pair
              (setq primary-amt (leff-math-abs (car pair))
                    primary-cur (cdr pair)))))))
    (cond
     ((and has-income (not has-expense))
      (setq amt-face 'success))
     ((and has-expense (not has-income))
      (setq amt-face 'error))
     (t
      (setq amt-face 'font-lock-keyword-face)))
    (let* ((from-str (if from-accs (car (last from-accs)) ""))
           (to-str (if to-accs (car (last to-accs)) ""))
           (acc-summary
            (cond
             ((and (not (string-empty-p from-str))
                   (not (string-empty-p to-str)))
              (format "%s -> %s%s"
                      (leff-mod-finance--truncate from-str 14)
                      (leff-mod-finance--truncate to-str 14)
                      (if (> (length postings) 2)
                          (format " (+%d)" (- (length postings) 2))
                        "")))
             ((not (string-empty-p to-str)) to-str)
             ((not (string-empty-p from-str)) from-str)
             (t "")))
           (amt-str (if primary-amt
                        (concat (cond
                                 ((eq amt-face 'success) "+")
                                 ((eq amt-face 'error) "-")
                                 (t ""))
                                (leff-mod-finance--format-money primary-amt primary-cur))
                      ""))
           (tags (mapconcat #'identity (leff-mod-finance--tx-tags-list tx) ", ")))
      (list :date date-iso
            :status st-str
            :desc desc
            :accounts acc-summary
            :amount-str amt-str
            :amount-face amt-face
            :tags tags))))

(defun leff-mod-finance--render-tx-table (txs &optional show-postings-p)
  "Insert a formatted table of transactions TXS into the current buffer.
When SHOW-POSTINGS-P is non-nil, render each transaction's individual
posting lines underneath its header row."
  (if (null txs)
      (insert leff-ui-indent
              (propertize (leff-t 'finance-empty-txs) 'face 'shadow)
              "\n\n")
    (insert leff-ui-indent
            (propertize
             (format "%-10s %-2s %-22s %-30s %16s  %s"
                     (leff-t 'finance-col-date)
                     (leff-t 'finance-col-status)
                     (leff-t 'finance-col-description)
                     (leff-t 'finance-col-accounts)
                     (leff-t 'finance-col-amount)
                     (leff-t 'finance-col-tags))
             'face 'bold)
            "\n")
    (leff-ui-separator 96)
    (dolist (tx txs)
      (let ((f (leff-mod-finance--tx-summary-fields tx)))
        (insert leff-ui-indent
                (format "%-10s %-2s %-22s %-30s "
                        (plist-get f :date)
                        (plist-get f :status)
                        (leff-mod-finance--truncate (plist-get f :desc) 22)
                        (leff-mod-finance--truncate (plist-get f :accounts) 30))
                (propertize (format "%16s" (leff-mod-finance--truncate
                                            (plist-get f :amount-str) 16))
                            'face (plist-get f :amount-face)))
        (unless (string-empty-p (plist-get f :tags))
          (insert "  "
                  (propertize (leff-mod-finance--truncate (plist-get f :tags) 28)
                              'face 'shadow)))
        (insert "\n")
        (when show-postings-p
          (when (and (leff-tx-p tx) (leff-tx-date2 tx))
            (insert leff-ui-indent "    "
                    (propertize (format "=%s"
                                        (leff-mod-finance--date-to-iso
                                         (leff-tx-date2 tx)))
                                'face 'shadow)
                    "\n"))
          (dolist (p (leff-tx-postings tx))
            (let* ((acc (leff-mod-finance--posting-account p))
                   (pair (leff-mod-finance--posting-amount-pair p))
                   (amt-s (if pair
                              (leff-mod-finance--format-money (car pair) (cdr pair) t)
                            ""))
                   (p-com (when (leff-posting-p p) (leff-posting-comment p))))
              (insert leff-ui-indent "    "
                      (propertize (format "%-42s %18s"
                                          (leff-mod-finance--truncate acc 42)
                                          amt-s)
                                  'face 'shadow))
              (when (and (stringp p-com) (not (string-empty-p (string-trim p-com))))
                (insert "  " (propertize (concat "; " (string-trim p-com)) 'face 'shadow)))
              (insert "\n"))))))
    (insert "\n")))

;; ============================================================================
;; 8. Main Finance Overview Screen
;; ============================================================================

;;;###autoload
(defun leff-mod-finance-open ()
  "Open the main Finance screen inside `*LEFF*'."
  (interactive)
  (leff-mod-finance--ensure-subscriptions)
  (let ((summary (leff-mod-finance-period-summary)))
    (leff-ui-render
     'finance
     (leff-t 'finance-title)
     (lambda ()
       (let* ((start-iso (plist-get summary :start))
              (end-iso (plist-get summary :end))
              (base-cur (plist-get summary :base-currency))
              (income (plist-get summary :income))
              (expense (plist-get summary :expense))
              (net (plist-get summary :net))
              (assets (plist-get summary :assets))
              (unpriced (plist-get summary :unconverted-assets))
              (txs (plist-get summary :transactions))
              (cat-pairs (plist-get summary :expense-categories))
              (cf-labels (plist-get summary :cashflow-labels))
              (cf-inc (plist-get summary :cashflow-income))
              (cf-exp (plist-get summary :cashflow-expense))
              (exp-pct (if (leff-math-pos-p income)
                           (leff-math-percent expense income 0)
                         (if (leff-math-pos-p expense) 100 0)))
              (sav-pct (if (leff-math-pos-p income)
                           (leff-math-max 0 (leff-math-percent net income 0))
                         0))
              (net-face (cond
                         ((leff-math-pos-p net) 'success)
                         ((leff-math-neg-p net) 'error)
                         (t 'font-lock-keyword-face)))
              (exp-face (cond
                         ((> (leff-math-cmp exp-pct 90) 0) 'error)
                         ((> (leff-math-cmp exp-pct 70) 0) 'warning)
                         (t 'success)))
              (recent (seq-take (reverse txs)
                                (max 1 leff-mod-finance-recent-limit))))
         ;; 1. Period Switcher
         (leff-mod-finance--render-period-bar start-iso end-iso)

         ;; 2. KPI Cards
         (leff-charts-kpi-cards
          (list
           (list :title (leff-t 'finance-kpi-income)
                 :value (leff-mod-finance--format-money income base-cur)
                 :percent (if (leff-math-pos-p income) 100 0)
                 :face 'success
                 :subtitle (leff-t 'finance-kpi-tx-count (length txs)))
           (list :title (leff-t 'finance-kpi-expense)
                 :value (leff-mod-finance--format-money expense base-cur)
                 :percent exp-pct
                 :face exp-face
                 :subtitle (when (leff-math-pos-p income)
                             (leff-t 'finance-kpi-expense-ratio
                                     (leff-math-format exp-pct 0 "" "."))))
           (list :title (leff-t 'finance-kpi-net)
                 :value (leff-mod-finance--format-money net base-cur t)
                 :percent sav-pct
                 :face net-face
                 :subtitle (when (leff-math-pos-p income)
                             (leff-t 'finance-kpi-savings-rate
                                     (leff-math-format sav-pct 0 "" "."))))
           (list :title (leff-t 'finance-kpi-assets)
                 :value (leff-mod-finance--format-money assets base-cur)
                 :percent (if (leff-math-pos-p assets) 100 0)
                 :face 'font-lock-keyword-face
                 :subtitle (when (> unpriced 0)
                             (leff-t 'finance-kpi-unpriced-note unpriced)))))

         ;; 3. Action Buttons Bar
         (insert leff-ui-indent)
         (leff-ui-action-button "1" (leff-t 'finance-btn-new-tx)
                                #'leff-mod-finance-new-tx)
         (insert " ")
         (leff-ui-action-button "2" (leff-t 'finance-btn-journal)
                                #'leff-mod-finance-open-journal)
         (insert " ")
         (leff-ui-action-button "3" (leff-t 'finance-btn-balances)
                                #'leff-mod-finance-open-balances)
         (insert " ")
         (leff-ui-action-button "4" (leff-t 'finance-btn-io)
                                #'leff-mod-finance-open-io)
         (insert " ")
         (leff-ui-action-button "5" (leff-t 'finance-btn-prices)
                                #'leff-mod-finance-open-prices)
         (insert "\n\n")

         ;; 4. Charts: Expense Structure + Cashflow Dynamics
         (leff-charts-bar-chart
          (mapcar (lambda (pair)
                    (list :label (car pair)
                          :value (cdr pair)
                          :face 'warning
                          :unit base-cur))
                  cat-pairs)
          (leff-t 'finance-chart-expenses)
          nil nil 'horizontal)

         (leff-charts-line-chart
          (when txs
            (list (list :name (leff-t 'finance-kpi-income)
                        :values cf-inc
                        :face 'success
                        :unit base-cur)
                  (list :name (leff-t 'finance-kpi-expense)
                        :values cf-exp
                        :face 'error
                        :unit base-cur)))
          cf-labels
          (leff-t 'finance-chart-cashflow))

         ;; 5. Recent Transactions Table
         (leff-ui-section-header
          (leff-t 'finance-section-recent (length recent) (length txs)))
         (leff-mod-finance--render-tx-table recent nil)))
     (append
      (list (cons "1" #'leff-mod-finance-new-tx)
            (cons "2" #'leff-mod-finance-open-journal)
            (cons "3" #'leff-mod-finance-open-balances)
            (cons "4" #'leff-mod-finance-open-io)
            (cons "5" #'leff-mod-finance-open-prices))
      (leff-mod-finance--period-bindings)))))

;; ============================================================================
;; 9. Unified Transaction Entry Form (`leff-forms' + `leff-hledger-append-tx')
;; ============================================================================

(defun leff-mod-finance--build-tx-tags (values)
  "Build combined hledger comment/tags string from form VALUES, or nil."
  (let ((parts nil)
        (client (string-trim (or (leff-forms-get values 'tag-client "") "")))
        (asset (string-trim (or (leff-forms-get values 'tag-asset "") "")))
        (impulse (leff-forms-get values 'tag-impulse nil))
        (extra (string-trim (or (leff-forms-get values 'tag-extra "") ""))))
    (unless (string-empty-p client)
      (push (concat "client:" (replace-regexp-in-string "[\r\n,]+" " " client)) parts))
    (unless (string-empty-p asset)
      (push (concat "asset:" (replace-regexp-in-string "[\r\n,]+" " " asset)) parts))
    (when impulse
      (push "impulse:yes" parts))
    (unless (string-empty-p extra)
      (push (replace-regexp-in-string "[\r\n]+" " " extra) parts))
    (when parts
      (mapconcat #'identity (nreverse parts) ", "))))

(defun leff-mod-finance--build-hledger-text (values)
  "Build a canonical hledger journal block string from form VALUES.
Returns a plist `(:text STR)' on success, or `(:errors ALIST)' if
domain validation fails."
  (let* ((date (string-trim (or (leff-forms-get values 'date "") "")))
         (date2 (string-trim (or (leff-forms-get values 'date2 "") "")))
         (status (leff-forms-get values 'status 'none))
         (code (string-trim (or (leff-forms-get values 'code "") "")))
         (desc (string-trim (or (leff-forms-get values 'description "") "")))
         (from-acc (string-trim (or (leff-forms-get values 'from-account "") "")))
         (to-acc (string-trim (or (leff-forms-get values 'to-account "") "")))
         (amount (leff-forms-get values 'amount))
         (currency (string-trim (or (leff-forms-get values 'currency "") "")))
         (cost-type (leff-forms-get values 'cost-type 'none))
         (cost-amt (leff-forms-get values 'cost-amount))
         (cost-cur (string-trim (or (leff-forms-get values 'cost-currency "") "")))
         (assert-amt (leff-forms-get values 'assertion-amount))
         (assert-cur (string-trim (or (leff-forms-get values 'assertion-currency "") "")))
         (extra-rows (leff-forms-get values 'extra-postings nil))
         (tags-str (leff-mod-finance--build-tx-tags values))
         (errors nil))
    ;; Validate account distinctness on simple 2-leg entry
    (when (and (null extra-rows) (string= from-acc to-acc))
      (push (cons 'to-account (leff-t 'finance-err-same-account)) errors))
    ;; Validate exchange rate fields consistency
    (cond
     ((memq cost-type '(unit total))
      (when (or (null cost-amt) (string-empty-p cost-cur))
        (push (cons 'cost-amount (leff-t 'finance-err-cost-incomplete)) errors)))
     ((or cost-amt (not (string-empty-p cost-cur)))
      (push (cons 'cost-type (leff-t 'finance-err-cost-mode-missing)) errors)))
    ;; Validate split postings
    (let ((empty-rows 0)
          (same-cur-p t)
          (extra-sum 0))
      (dolist (row extra-rows)
        (let* ((r-amt (leff-forms-get row 'amount))
               (r-cur (string-trim (or (leff-forms-get row 'currency "") "")))
               (eff-cur (if (string-empty-p r-cur) currency r-cur)))
          (if (null r-amt)
              (setq empty-rows (1+ empty-rows))
            (if (string= eff-cur currency)
                (setq extra-sum (leff-math-add extra-sum r-amt))
              (setq same-cur-p nil)))))
      (when (> empty-rows 1)
        (push (cons 'extra-postings (leff-t 'finance-err-split-multi-empty)) errors))
      (when (and extra-rows (= empty-rows 0) same-cur-p (eq cost-type 'none))
        (let ((rem (leff-math-sub amount extra-sum)))
          (when (leff-math-zero-p rem)
            (push (cons 'extra-postings (leff-t 'finance-err-split-zero-rem))
                  errors))))
      (if errors
          (list :errors (nreverse errors))
        (let* ((st-tok (cond
                        ((eq status 'cleared) " *")
                        ((eq status 'pending) " !")
                        (t "")))
               (clean-code (replace-regexp-in-string "[\r\n)]+" " " code))
               (code-tok (if (string-empty-p clean-code)
                             ""
                           (concat " (" clean-code ")")))
               (clean-desc (replace-regexp-in-string "[\r\n]+" " " desc))
               (header (concat date
                               (if (string-empty-p date2) "" (concat "=" date2))
                               st-tok
                               code-tok
                               (if (string-empty-p clean-desc)
                                   ""
                                 (concat " " clean-desc))
                               (if tags-str (concat "  ; " tags-str) "")))
               (cost-tok
                (cond
                 ((eq cost-type 'unit)
                  (concat " @ "
                          (leff-mod-finance--format-hledger-amount cost-amt cost-cur)))
                 ((eq cost-type 'total)
                  (concat " @@ "
                          (leff-mod-finance--format-hledger-amount cost-amt cost-cur)))
                 (t "")))
               (eff-assert-cur
                (cond
                 ((not (string-empty-p assert-cur)) assert-cur)
                 ((memq cost-type '(unit total)) cost-cur)
                 (t currency)))
               (assert-tok
                (if assert-amt
                    (concat " = "
                            (leff-mod-finance--format-hledger-amount
                             assert-amt eff-assert-cur))
                  ""))
               (from-amt (cond
                          ((eq cost-type 'unit)
                           (leff-math-neg (leff-math-mul amount cost-amt)))
                          ((eq cost-type 'total)
                           (leff-math-neg cost-amt))
                          (t (leff-math-neg amount))))
               (from-cur (if (memq cost-type '(unit total)) cost-cur currency))
               (lines (list header)))
          ;; Assemble postings
          (cond
           ;; Case 1: Standard 2-posting transaction
           ((null extra-rows)
            (push (format "    %s  %s%s"
                          to-acc
                          (leff-mod-finance--format-hledger-amount amount currency)
                          cost-tok)
                  lines)
            (push (format "    %s  %s%s"
                          from-acc
                          (leff-mod-finance--format-hledger-amount from-amt from-cur)
                          assert-tok)
                  lines))
           ;; Case 2: Split transaction, single currency, no cost, all extra rows valued
           ((and (= empty-rows 0) same-cur-p (eq cost-type 'none))
            (let ((rem (leff-math-sub amount extra-sum)))
              (push (format "    %s  %s"
                            to-acc
                            (leff-mod-finance--format-hledger-amount rem currency))
                    lines)
              (dolist (row extra-rows)
                (let* ((r-acc (string-trim (or (leff-forms-get row 'account "") "")))
                       (r-amt (leff-forms-get row 'amount))
                       (r-cur (string-trim (or (leff-forms-get row 'currency "") "")))
                       (r-com (string-trim (or (leff-forms-get row 'comment "") "")))
                       (eff-cur (if (string-empty-p r-cur) currency r-cur)))
                  (push (format "    %s  %s%s"
                                r-acc
                                (leff-mod-finance--format-hledger-amount r-amt eff-cur)
                                (if (string-empty-p r-com)
                                    ""
                                  (concat "  ; " (replace-regexp-in-string
                                                  "[\r\n]+" " " r-com))))
                        lines)))
              (push (format "    %s  %s%s"
                            from-acc
                            (leff-mod-finance--format-hledger-amount from-amt from-cur)
                            assert-tok)
                    lines)))
           ;; Case 3: Split transaction with one elided extra row
           ((= empty-rows 1)
            (push (format "    %s  %s%s"
                          to-acc
                          (leff-mod-finance--format-hledger-amount amount currency)
                          cost-tok)
                  lines)
            (push (format "    %s  %s%s"
                          from-acc
                          (leff-mod-finance--format-hledger-amount from-amt from-cur)
                          assert-tok)
                  lines)
            (dolist (row extra-rows)
              (let* ((r-acc (string-trim (or (leff-forms-get row 'account "") "")))
                     (r-amt (leff-forms-get row 'amount))
                     (r-cur (string-trim (or (leff-forms-get row 'currency "") "")))
                     (r-com (string-trim (or (leff-forms-get row 'comment "") "")))
                     (eff-cur (if (string-empty-p r-cur) currency r-cur)))
                (push (format "    %s%s%s"
                              r-acc
                              (if r-amt
                                  (concat "  "
                                          (leff-mod-finance--format-hledger-amount
                                           r-amt eff-cur))
                                "")
                              (if (string-empty-p r-com)
                                  ""
                                (concat "  ; " (replace-regexp-in-string
                                                "[\r\n]+" " " r-com))))
                      lines))))
           ;; Case 4: Multi-currency or FX split where To Account balances automatically
           (t
            (push (format "    %s" to-acc) lines)
            (dolist (row extra-rows)
              (let* ((r-acc (string-trim (or (leff-forms-get row 'account "") "")))
                     (r-amt (leff-forms-get row 'amount))
                     (r-cur (string-trim (or (leff-forms-get row 'currency "") "")))
                     (r-com (string-trim (or (leff-forms-get row 'comment "") "")))
                     (eff-cur (if (string-empty-p r-cur) currency r-cur)))
                (push (format "    %s  %s%s"
                              r-acc
                              (leff-mod-finance--format-hledger-amount r-amt eff-cur)
                              (if (string-empty-p r-com)
                                  ""
                                (concat "  ; " (replace-regexp-in-string
                                                "[\r\n]+" " " r-com))))
                      lines)))
            (push (format "    %s  %s%s"
                          from-acc
                          (leff-mod-finance--format-hledger-amount from-amt from-cur)
                          assert-tok)
                  lines)))
          (list :text (concat (mapconcat #'identity (nreverse lines) "\n") "\n")))))))

(defun leff-mod-finance--parse-form-tx (values)
  "Validate form VALUES and parse them into a `leff-tx' struct.
Returns `(:tx TX)' on success or `(:errors ALIST-OR-STRING)' on failure."
  (let ((built (leff-mod-finance--build-hledger-text values)))
    (if (plist-get built :errors)
        built
      (let ((raw-text (plist-get built :text)))
        (condition-case err
            (let* ((journal (leff-hledger-parse-string raw-text))
                   (txs (leff-journal-transactions journal))
                   (err-warn (cl-find-if
                              (lambda (w) (eq (plist-get w :level) 'error))
                              (leff-journal-warnings journal))))
              (cond
               (err-warn
                (list :errors (leff-t 'finance-err-parse-failed
                                      (or (plist-get err-warn :message)
                                          (format "%S" err-warn)))))
               ((null txs)
                (list :errors (leff-t 'finance-err-parse-failed raw-text)))
               (t
                (list :tx (car txs)))))
          (error
           (list :errors (leff-t 'finance-err-parse-failed
                                 (error-message-string err)))))))))

;;;###autoload
(defun leff-mod-finance-new-tx (&optional initial)
  "Open the unified transaction entry form via `leff-forms'.
Optional INITIAL is an alist or plist of pre-populated field values."
  (interactive)
  (let* ((base-cur (leff-mod-finance--base-currency))
         (acc-fn #'leff-mod-finance--known-accounts)
         (cur-fn #'leff-mod-finance--known-currencies)
         (init-vals (append
                     (when (and (listp initial) initial) initial)
                     (list (cons 'date (leff-time-today-iso))
                           (cons 'currency base-cur)
                           (cons 'status 'none)
                           (cons 'cost-type 'none)))))
    (leff-forms-open
     (leff-t 'finance-form-tx-title)
     (list
      ;; Base visible fields
      (list :type :date
            :name 'date
            :label (leff-t 'finance-field-date)
            :required t)
      (list :type :text
            :name 'description
            :label (leff-t 'finance-field-description)
            :required t
            :size 36)
      (list :type :autocomplete
            :name 'from-account
            :label (leff-t 'finance-field-from-account)
            :candidates acc-fn
            :required t)
      (list :type :autocomplete
            :name 'to-account
            :label (leff-t 'finance-field-to-account)
            :candidates acc-fn
            :required t)
      (list :type :number
            :name 'amount
            :label (leff-t 'finance-field-amount)
            :positive t
            :required t)
      (list :type :autocomplete
            :name 'currency
            :label (leff-t 'finance-field-currency)
            :candidates cur-fn
            :required t)
      ;; Collapsible Advanced Fields section
      (list :type :section
            :name 'advanced
            :label (leff-t 'finance-field-advanced)
            :collapsible t
            :collapsed t
            :fields
            (list
             (list :type :repeat
                   :name 'extra-postings
                   :label (leff-t 'finance-field-extra-postings)
                   :hint (leff-t 'finance-field-extra-hint)
                   :add-label (leff-t 'finance-field-add-posting)
                   :fields
                   (list
                    (list :type :autocomplete
                          :name 'account
                          :label (leff-t 'finance-field-posting-account)
                          :candidates acc-fn
                          :required t)
                    (list :type :number
                          :name 'amount
                          :label (leff-t 'finance-field-posting-amount))
                    (list :type :autocomplete
                          :name 'currency
                          :label (leff-t 'finance-field-posting-currency)
                          :candidates cur-fn)
                    (list :type :text
                          :name 'comment
                          :label (leff-t 'finance-field-posting-comment))))
             (list :type :date
                   :name 'date2
                   :label (leff-t 'finance-field-date2)
                   :default-today nil)
             (list :type :choice
                   :name 'status
                   :label (leff-t 'finance-field-status)
                   :options (list (cons 'none (leff-t 'finance-status-none))
                                  (cons 'cleared (leff-t 'finance-status-cleared))
                                  (cons 'pending (leff-t 'finance-status-pending))))
             (list :type :text
                   :name 'code
                   :label (leff-t 'finance-field-code)
                   :size 20)
             (list :type :choice
                   :name 'cost-type
                   :label (leff-t 'finance-field-cost-type)
                   :options (list (cons 'none (leff-t 'finance-cost-none))
                                  (cons 'unit (leff-t 'finance-cost-unit))
                                  (cons 'total (leff-t 'finance-cost-total))))
             (list :type :number
                   :name 'cost-amount
                   :label (leff-t 'finance-field-cost-amount)
                   :positive t)
             (list :type :autocomplete
                   :name 'cost-currency
                   :label (leff-t 'finance-field-cost-currency)
                   :candidates cur-fn)
             (list :type :text
                   :name 'tag-client
                   :label (leff-t 'finance-field-tag-client)
                   :size 24)
             (list :type :text
                   :name 'tag-asset
                   :label (leff-t 'finance-field-tag-asset)
                   :size 24)
             (list :type :checkbox
                   :name 'tag-impulse
                   :label (leff-t 'finance-field-tag-impulse))
             (list :type :text
                   :name 'tag-extra
                   :label (leff-t 'finance-field-tag-extra)
                   :size 32)
             (list :type :number
                   :name 'assertion-amount
                   :label (leff-t 'finance-field-assert-amount)
                   :hint (leff-t 'finance-field-assert-hint))
             (list :type :autocomplete
                   :name 'assertion-currency
                   :label (leff-t 'finance-field-assert-currency)
                   :candidates cur-fn))))
     :description (leff-t 'finance-form-tx-desc)
     :initial init-vals
     :validate (lambda (values)
                 (let ((res (leff-mod-finance--parse-form-tx values)))
                   (plist-get res :errors)))
     :on-submit (lambda (values)
                  (let ((res (leff-mod-finance--parse-form-tx values)))
                    (if (plist-get res :errors)
                        (message "%s" (leff-t 'finance-err-save-failed
                                              (plist-get res :errors)))
                      (condition-case err
                          (let ((tx (plist-get res :tx)))
                            (leff-hledger-append-tx tx)
                            (message "%s" (leff-t 'finance-msg-tx-saved
                                                  (leff-mod-finance--date-to-iso
                                                   (leff-tx-date tx))))
                            (leff-mod-finance-open))
                        (error
                         (message "%s" (leff-t 'finance-err-save-failed
                                               (error-message-string err))))))))
     :on-cancel (lambda ()
                  (when (memq (leff-ui-current-view) leff-mod-finance--views)
                    (leff-ui-refresh))))))

;; ============================================================================
;; 10. Full Journal Sub-View
;; ============================================================================

(defun leff-mod-finance--tx-matches-filter-p (tx query)
  "Return non-nil if transaction TX matches search QUERY (case-insensitive)."
  (if (or (null query) (string-empty-p (string-trim query)))
      t
    (let* ((q (downcase (string-trim query)))
           (desc (downcase (or (leff-tx-description tx) "")))
           (code (downcase (or (leff-tx-code tx) "")))
           (comment (downcase (or (leff-tx-comment tx) "")))
           (tags (mapcar #'downcase (leff-mod-finance--tx-tags-list tx)))
           (postings (leff-tx-postings tx)))
      (or (string-match-p (regexp-quote q) desc)
          (string-match-p (regexp-quote q) code)
          (string-match-p (regexp-quote q) comment)
          (cl-some (lambda (tg) (string-match-p (regexp-quote q) tg)) tags)
          (cl-some (lambda (p)
                     (let ((acc (downcase (leff-mod-finance--posting-account p)))
                           (pcom (downcase (or (and (leff-posting-p p)
                                                    (leff-posting-comment p))
                                               ""))))
                       (or (string-match-p (regexp-quote q) acc)
                           (string-match-p (regexp-quote q) pcom))))
                   postings)))))

(defun leff-mod-finance-prompt-journal-filter ()
  "Prompt for a text, account, or tag filter in the Full Journal view."
  (interactive)
  (let ((input (string-trim
                (read-string (leff-t 'finance-filter-prompt)
                             (or leff-mod-finance--journal-filter "")))))
    (setq leff-mod-finance--journal-filter
          (if (string-empty-p input) nil input))
    (leff-mod-finance-open-journal)))

(defun leff-mod-finance-clear-journal-filter ()
  "Clear the active Full Journal filter and refresh."
  (interactive)
  (setq leff-mod-finance--journal-filter nil)
  (leff-mod-finance-open-journal))

;;;###autoload
(defun leff-mod-finance-open-journal (&optional filter)
  "Open the Full Transaction Journal sub-view in `*LEFF*'.
When FILTER is a non-empty string, apply it immediately (for example,
\"client:acme\" when jumping from another module)."
  (interactive)
  (leff-mod-finance--ensure-subscriptions)
  (when (stringp filter)
    (setq leff-mod-finance--journal-filter
          (if (string-empty-p (string-trim filter)) nil (string-trim filter))))
  (let* ((summary (leff-mod-finance-period-summary))
         (start-iso (plist-get summary :start))
         (end-iso (plist-get summary :end))
         (all-txs (reverse (plist-get summary :transactions)))
         (filtered (seq-filter
                    (lambda (tx)
                      (leff-mod-finance--tx-matches-filter-p
                       tx leff-mod-finance--journal-filter))
                    all-txs)))
    (leff-ui-render
     'finance-journal
     (leff-t 'finance-journal-title)
     (lambda ()
       (leff-mod-finance--render-period-bar start-iso end-iso)
       (insert leff-ui-indent)
       (leff-ui-action-button "b" (leff-t 'finance-btn-back)
                              #'leff-mod-finance-open)
       (insert " ")
       (leff-ui-action-button "1" (leff-t 'finance-btn-new-tx)
                              #'leff-mod-finance-new-tx)
       (insert " ")
       (leff-ui-action-button "f" (leff-t 'finance-btn-filter)
                              #'leff-mod-finance-prompt-journal-filter
                              (not (null leff-mod-finance--journal-filter)))
       (when leff-mod-finance--journal-filter
         (insert " ")
         (leff-ui-action-button "c" (leff-t 'finance-btn-clear-filter)
                                #'leff-mod-finance-clear-journal-filter))
       (insert "\n\n")
       (when leff-mod-finance--journal-filter
         (insert leff-ui-indent
                 (propertize (leff-t 'finance-filter-active
                                     leff-mod-finance--journal-filter)
                             'face 'warning)
                 "\n\n"))
       (leff-ui-section-header
        (leff-t 'finance-section-journal (length filtered)))
       (leff-mod-finance--render-tx-table filtered t))
     (append
      (list (cons "b" #'leff-mod-finance-open)
            (cons "1" #'leff-mod-finance-new-tx)
            (cons "f" #'leff-mod-finance-prompt-journal-filter)
            (cons "/" #'leff-mod-finance-prompt-journal-filter)
            (cons "c" #'leff-mod-finance-clear-journal-filter))
      (leff-mod-finance--period-bindings)))))

;; ============================================================================
;; 11. Account Balances Sub-View
;; ============================================================================

(defun leff-mod-finance--format-comm-alist (comm-alist &optional signed-p)
  "Format multi-currency alist `((COMM . CALC) ...)' into a readable string."
  (if (null comm-alist)
      "0.00"
    (mapconcat (lambda (pair)
                 (leff-mod-finance--format-money (cdr pair) (car pair) signed-p))
               comm-alist
               ", ")))

(defun leff-mod-finance--group-title (cls)
  "Return localized section label for account class CLS."
  (cond
   ((eq cls 'assets) (leff-t 'finance-group-assets))
   ((eq cls 'liabilities) (leff-t 'finance-group-liabilities))
   ((eq cls 'equity) (leff-t 'finance-group-equity))
   ((eq cls 'income) (leff-t 'finance-group-income))
   ((eq cls 'expenses) (leff-t 'finance-group-expenses))
   (t (leff-t 'finance-group-other))))

(defun leff-mod-finance-toggle-balances-real-only ()
  "Toggle whether Account Balances exclude virtual postings."
  (interactive)
  (setq leff-mod-finance--balances-real-only
        (not leff-mod-finance--balances-real-only))
  (leff-mod-finance-open-balances))

;;;###autoload
(defun leff-mod-finance-open-balances ()
  "Open the Account Balances sub-view in `*LEFF*'."
  (interactive)
  (leff-mod-finance--ensure-subscriptions)
  (let* ((summary (leff-mod-finance-period-summary))
         (start-iso (plist-get summary :start))
         (end-iso (plist-get summary :end))
         (base-cur (plist-get summary :base-currency))
         (rate-cache (leff-mod-finance--price-rate-cache base-cur))
         (raw (plist-get summary :raw))
         (changes-alist (plist-get raw :period-changes))
         (balances (condition-case nil
                       (leff-hledger-balances-as-of
                        end-iso leff-mod-finance--balances-real-only)
                     (error (plist-get raw :closing-balances))))
         (groups (list 'assets 'liabilities 'equity 'income 'expenses 'other))
         (grouped (make-hash-table :test 'eq))
         (total-unconverted 0))
    (dolist (entry balances)
      (let ((cls (leff-mod-finance--classify-account (car entry))))
        (puthash cls (append (gethash cls grouped) (list entry)) grouped)))
    (leff-ui-render
     'finance-balances
     (leff-t 'finance-balances-title)
     (lambda ()
       (leff-mod-finance--render-period-bar start-iso end-iso)
       (insert leff-ui-indent)
       (leff-ui-action-button "b" (leff-t 'finance-btn-back)
                              #'leff-mod-finance-open)
       (insert " ")
       (leff-ui-action-button "1" (leff-t 'finance-btn-new-tx)
                              #'leff-mod-finance-new-tx)
       (insert " ")
       (leff-ui-action-button
        "r" (leff-t 'finance-btn-toggle-real
                    (if leff-mod-finance--balances-real-only
                        (leff-t 'finance-yes)
                      (leff-t 'finance-no)))
        #'leff-mod-finance-toggle-balances-real-only
        leff-mod-finance--balances-real-only)
       (insert "\n\n")
       (leff-ui-section-header (leff-t 'finance-section-balances end-iso))
       (if (null balances)
           (insert leff-ui-indent
                   (propertize (leff-t 'finance-empty-balances) 'face 'shadow)
                   "\n\n")
         (let ((assets-sum 0)
               (liab-sum 0))
           (dolist (cls groups)
             (let ((entries (gethash cls grouped)))
               (when entries
                 (insert leff-ui-indent
                         (propertize (leff-mod-finance--group-title cls)
                                     'face 'font-lock-keyword-face)
                         "\n")
                 (insert leff-ui-indent
                         (propertize
                          (format "%-32s %22s %22s %18s"
                                  (leff-t 'finance-col-account)
                                  (leff-t 'finance-col-period-change)
                                  (leff-t 'finance-col-balance)
                                  (leff-t 'finance-col-base-equiv))
                          'face 'bold)
                         "\n")
                 (leff-ui-separator 96)
                 (let ((grp-base 0))
                   (dolist (entry entries)
                     (let* ((acc (car entry))
                            (comm-alist (cdr entry))
                            (chg (cdr (assoc acc changes-alist)))
                            (conv-res (leff-mod-finance--sum-comm-alist-to-base
                                       comm-alist base-cur rate-cache))
                            (base-val (car conv-res))
                            (unconv (cdr conv-res)))
                       (setq grp-base (leff-math-add grp-base base-val))
                       (setq total-unconverted (+ total-unconverted unconv))
                       (insert leff-ui-indent
                               (format "%-32s %22s %22s %18s\n"
                                       (leff-mod-finance--truncate acc 32)
                                       (leff-mod-finance--truncate
                                        (if chg
                                            (leff-mod-finance--format-comm-alist chg t)
                                          "-")
                                        22)
                                       (leff-mod-finance--truncate
                                        (leff-mod-finance--format-comm-alist comm-alist)
                                        22)
                                       (leff-mod-finance--truncate
                                        (leff-mod-finance--format-money base-val base-cur)
                                        18)))))
                   (when (eq cls 'assets) (setq assets-sum grp-base))
                   (when (eq cls 'liabilities) (setq liab-sum grp-base))
                   (insert leff-ui-indent
                           (propertize
                            (format "%-78s %18s"
                                    (leff-mod-finance--group-title cls)
                                    (leff-mod-finance--format-money grp-base base-cur))
                            'face 'bold)
                           "\n\n")))))
           ;; Net worth summary
           (leff-ui-section-header (leff-t 'finance-section-net-worth))
           (let ((nw (leff-math-add assets-sum liab-sum)))
             (insert leff-ui-indent
                     (propertize (concat (leff-t 'finance-net-worth-label) ": ")
                                 'face 'bold)
                     (propertize (leff-mod-finance--format-money nw base-cur)
                                 'face (if (leff-math-neg-p nw) 'error 'success))
                     "\n"))
           (when (> total-unconverted 0)
             (insert leff-ui-indent
                     (propertize (leff-t 'finance-unconverted-warning
                                         total-unconverted base-cur)
                                 'face 'warning)
                     "\n"))
           (insert "\n"))))
     (append
      (list (cons "b" #'leff-mod-finance-open)
            (cons "1" #'leff-mod-finance-new-tx)
            (cons "r" #'leff-mod-finance-toggle-balances-real-only))
      (leff-mod-finance--period-bindings)))))

;; ============================================================================
;; 12. Market Prices (P Directives) Sub-View
;; ============================================================================

;;;###autoload
(defun leff-mod-finance-add-price ()
  "Open a `leff-forms' dialog to record a `P' market price in `prices.journal'."
  (interactive)
  (let ((base-cur (leff-mod-finance--base-currency))
        (cur-fn #'leff-mod-finance--known-currencies))
    (leff-forms-open
     (leff-t 'finance-form-price-title)
     (list
      (list :type :date
            :name 'date
            :label (leff-t 'finance-field-date)
            :required t)
      (list :type :autocomplete
            :name 'commodity
            :label (leff-t 'finance-field-price-commodity)
            :candidates cur-fn
            :required t)
      (list :type :number
            :name 'amount
            :label (leff-t 'finance-field-price-amount)
            :positive t
            :required t)
      (list :type :autocomplete
            :name 'price-commodity
            :label (leff-t 'finance-field-price-target)
            :candidates cur-fn
            :required t))
     :description (leff-t 'finance-form-price-desc)
     :initial (list (cons 'date (leff-time-today-iso))
                    (cons 'price-commodity base-cur))
     :validate (lambda (values)
                 (let ((c1 (string-trim (or (leff-forms-get values 'commodity "") "")))
                       (c2 (string-trim (or (leff-forms-get values 'price-commodity "") ""))))
                   (when (string= c1 c2)
                     (list (cons 'price-commodity
                                 (leff-t 'finance-err-price-same-comm))))))
     :on-submit (lambda (values)
                  (let* ((d (leff-forms-get values 'date))
                         (c (string-trim (leff-forms-get values 'commodity)))
                         (a (leff-forms-get values 'amount))
                         (pc (string-trim (leff-forms-get values 'price-commodity)))
                         (rec (leff-hledger-record-price d c a pc)))
                    (leff-bus-publish :price-updated rec)
                    (message "%s" (leff-t 'finance-msg-price-saved
                                          c
                                          (leff-mod-finance--format-exact-number a)
                                          pc
                                          d))
                    (leff-mod-finance-open-prices)))
     :on-cancel (lambda ()
                  (when (memq (leff-ui-current-view) leff-mod-finance--views)
                    (leff-ui-refresh))))))

;;;###autoload
(defun leff-mod-finance-open-prices ()
  "Open the Market Prices (`P' directives) sub-view in `*LEFF*'."
  (interactive)
  (leff-mod-finance--ensure-subscriptions)
  (let* ((base-cur (leff-mod-finance--base-currency))
         (prices (reverse (or (ignore-errors (leff-hledger-list-prices)) nil)))
         (rate-cache (leff-mod-finance--price-rate-cache base-cur)))
    (leff-ui-render
     'finance-prices
     (leff-t 'finance-prices-title)
     (lambda ()
       (insert leff-ui-indent)
       (leff-ui-action-button "b" (leff-t 'finance-btn-back)
                              #'leff-mod-finance-open)
       (insert " ")
       (leff-ui-action-button "a" (leff-t 'finance-btn-add-price)
                              #'leff-mod-finance-add-price)
       (insert "\n\n")
       ;; Latest rates summary vs base currency
       (when (and (not (string-empty-p base-cur)) (> (hash-table-count rate-cache) 1))
         (leff-ui-section-header (leff-t 'finance-section-latest-rates base-cur))
         (let ((pairs nil))
           (maphash (lambda (comm rate)
                      (unless (string= comm base-cur)
                        (push (cons comm rate) pairs)))
                    rate-cache)
           (setq pairs (sort pairs (lambda (a b) (string< (car a) (car b)))))
           (dolist (pair pairs)
             (insert leff-ui-indent
                     (format "1 %-12s = %s %s\n"
                             (car pair)
                             (leff-mod-finance--format-exact-number (cdr pair))
                             base-cur)))
           (insert "\n")))
       ;; Full price history table
       (leff-ui-section-header (leff-t 'finance-section-prices))
       (if (null prices)
           (insert leff-ui-indent
                   (propertize (leff-t 'finance-empty-prices) 'face 'shadow)
                   "\n\n")
         (insert leff-ui-indent
                 (propertize (format "%-12s %-16s %18s  %s"
                                     (leff-t 'finance-col-date)
                                     (leff-t 'finance-col-commodity)
                                     (leff-t 'finance-col-rate)
                                     (leff-t 'finance-col-target))
                             'face 'bold)
                 "\n")
         (leff-ui-separator 68)
         (dolist (p prices)
           (insert leff-ui-indent
                   (format "%-12s %-16s %18s  %s\n"
                           (or (plist-get p :date) "")
                           (leff-mod-finance--truncate (plist-get p :commodity) 16)
                           (leff-mod-finance--format-exact-number
                            (plist-get p :amount))
                           (or (plist-get p :price-commodity) ""))))
         (insert "\n")))
     (list (cons "b" #'leff-mod-finance-open)
           (cons "a" #'leff-mod-finance-add-price)
           (cons "1" #'leff-mod-finance-add-price)))))

;; ============================================================================
;; 13. Import / Export Sub-View (`leff-io' + `leff-vault')
;; ============================================================================

(defun leff-mod-finance--text-io-formats ()
  "Return list of text-serializable `leff-io' formats supported for transactions."
  (let ((preferred '(hledger csv tsv json org markdown))
        (available (leff-io-list-formats))
        (out nil))
    (dolist (fmt preferred)
      (when (memq fmt available)
        (push fmt out)))
    (nreverse out)))

(defun leff-mod-finance--io-format-options (&optional allow-auto-p)
  "Build `:choice' options alist for `leff-io' transaction formats."
  (let ((opts (mapcar (lambda (sym)
                        (cons sym (leff-io-format-label sym)))
                      (leff-mod-finance--text-io-formats))))
    (if allow-auto-p
        (cons (cons 'auto (leff-t 'finance-field-io-format-auto)) opts)
      opts)))

(defun leff-mod-finance--format-extension (fmt)
  "Return default filename extension for `leff-io' format symbol FMT."
  (cond
   ((eq fmt 'hledger) "journal")
   ((eq fmt 'markdown) "md")
   (t (symbol-name fmt))))

(defun leff-mod-finance--append-imported-txs (txs)
  "Append a list of imported `leff-tx' structs via `leff-hledger-append-tx'.
Returns a cons `(IMPORTED-COUNT . SKIPPED-COUNT)'."
  (let ((ok 0)
        (skipped 0))
    (dolist (tx txs)
      (condition-case nil
          (progn
            (leff-hledger-append-tx tx)
            (setq ok (1+ ok)))
        (error
         (setq skipped (1+ skipped)))))
    (cons ok skipped)))

(defun leff-mod-finance-export-form (&optional preview-only-p)
  "Open a `leff-forms' dialog to export active period transactions via `leff-io'.
When PREVIEW-ONLY-P is non-nil, displays output in a read-only preview
buffer instead of writing to `leff-vault'."
  (interactive)
  (let* ((summary (leff-mod-finance-period-summary))
         (start-iso (plist-get summary :start))
         (end-iso (plist-get summary :end))
         (txs (plist-get summary :transactions))
         (default-path (format "%sfinance-%s-to-%s.csv"
                               leff-mod-finance-default-export-dir
                               start-iso end-iso))
         (fields (delq
                  nil
                  (list
                   (list :type :choice
                         :name 'format
                         :label (leff-t 'finance-field-io-format)
                         :options (leff-mod-finance--io-format-options nil)
                         :required t)
                   (unless preview-only-p
                     (list :type :text
                           :name 'vault-path
                           :label (leff-t 'finance-field-io-vault-path)
                           :required t
                           :size 40))
                   (list :type :text
                         :name 'delimiter
                         :label (leff-t 'finance-field-io-delimiter)
                         :size 4)))))
    (leff-forms-open
     (leff-t 'finance-form-export-title)
     fields
     :initial (list (cons 'format 'csv)
                    (cons 'vault-path default-path)
                    (cons 'delimiter leff-io-csv-delimiter))
     :on-submit
     (lambda (values)
       (condition-case err
           (let* ((fmt (leff-forms-get values 'format 'csv))
                  (delim (let ((d (leff-forms-get values 'delimiter ",")))
                           (if (string-empty-p d) "," d)))
                  (opts (list :delimiter delim))
                  (output (leff-io-export-transactions fmt txs opts)))
             (if preview-only-p
                 (let ((buf (get-buffer-create (leff-t 'finance-export-preview-buf))))
                   (with-current-buffer buf
                     (let ((inhibit-read-only t))
                       (erase-buffer)
                       (insert output)
                       (goto-char (point-min)))
                     (special-mode))
                   (switch-to-buffer buf)
                   (message "%s" (leff-t 'finance-export-preview-hint)))
               (let* ((raw-path (string-trim (leff-forms-get values 'vault-path "")))
                      (ext (leff-mod-finance--format-extension fmt))
                      (path (if (string-match-p "\\.[^./]+\\'" raw-path)
                                raw-path
                              (concat raw-path "." ext))))
                 (leff-vault-write-string path output)
                 (message "%s" (leff-t 'finance-msg-exported-vault
                                       (length txs) path))
                 (leff-mod-finance-open-io))))
         (error
          (message "%s" (leff-t 'finance-err-io-failed
                                (error-message-string err))))))
     :on-cancel (lambda ()
                  (when (memq (leff-ui-current-view) leff-mod-finance--views)
                    (leff-ui-refresh))))))

(defun leff-mod-finance-import-vault-form ()
  "Open a `leff-forms' dialog to import transactions from a file in `leff-vault'."
  (interactive)
  (let ((acc-fn #'leff-mod-finance--known-accounts)
        (cur-fn #'leff-mod-finance--known-currencies)
        (base-cur (leff-mod-finance--base-currency)))
    (leff-forms-open
     (leff-t 'finance-form-import-v-title)
     (list
      (list :type :autocomplete
            :name 'vault-path
            :label (leff-t 'finance-field-io-vault-path)
            :candidates (lambda () (or (ignore-errors (leff-vault-list-files)) nil))
            :required t)
      (list :type :choice
            :name 'format
            :label (leff-t 'finance-field-io-format)
            :options (leff-mod-finance--io-format-options t))
      (list :type :text
            :name 'delimiter
            :label (leff-t 'finance-field-io-delimiter)
            :size 4)
      (list :type :autocomplete
            :name 'currency
            :label (leff-t 'finance-field-currency)
            :candidates cur-fn)
      (list :type :autocomplete
            :name 'bank-account
            :label (leff-t 'finance-field-io-bank-acc)
            :candidates acc-fn)
      (list :type :autocomplete
            :name 'expense-account
            :label (leff-t 'finance-field-io-exp-acc)
            :candidates acc-fn)
      (list :type :autocomplete
            :name 'income-account
            :label (leff-t 'finance-field-io-inc-acc)
            :candidates acc-fn))
     :initial (list (cons 'format 'auto)
                    (cons 'delimiter leff-io-csv-delimiter)
                    (cons 'currency base-cur)
                    (cons 'bank-account leff-io-default-bank-account)
                    (cons 'expense-account leff-io-default-expense-account)
                    (cons 'income-account leff-io-default-income-account))
     :validate (lambda (values)
                 (let ((path (string-trim (or (leff-forms-get values 'vault-path "") ""))))
                   (unless (ignore-errors (leff-vault-exists-p path))
                     (list (cons 'vault-path
                                 (leff-t 'finance-err-vault-file-missing path))))))
     :on-submit
     (lambda (values)
       (condition-case err
           (let* ((path (string-trim (leff-forms-get values 'vault-path)))
                  (fmt-raw (leff-forms-get values 'format 'auto))
                  (fmt (if (eq fmt-raw 'auto) nil fmt-raw))
                  (mapping (list :delimiter (or (leff-forms-get values 'delimiter ",") ",")
                                 :currency (string-trim
                                            (or (leff-forms-get values 'currency "") ""))
                                 :bank-account (string-trim
                                                (or (leff-forms-get values 'bank-account "")
                                                    leff-io-default-bank-account))
                                 :expense-account (string-trim
                                                   (or (leff-forms-get values 'expense-account "")
                                                       leff-io-default-expense-account))
                                 :income-account (string-trim
                                                  (or (leff-forms-get values 'income-account "")
                                                      leff-io-default-income-account))))
                  (txs (leff-io-import-transactions-from-vault path fmt mapping))
                  (counts (leff-mod-finance--append-imported-txs txs)))
             (message "%s" (leff-t 'finance-msg-imported-summary
                                   (car counts) (cdr counts)))
             (leff-mod-finance-open))
         (error
          (message "%s" (leff-t 'finance-err-io-failed
                                (error-message-string err))))))
     :on-cancel (lambda ()
                  (when (memq (leff-ui-current-view) leff-mod-finance--views)
                    (leff-ui-refresh))))))

(defun leff-mod-finance-import-text-form ()
  "Open a `leff-forms' dialog to import transactions from pasted text."
  (interactive)
  (let ((acc-fn #'leff-mod-finance--known-accounts)
        (cur-fn #'leff-mod-finance--known-currencies)
        (base-cur (leff-mod-finance--base-currency)))
    (leff-forms-open
     (leff-t 'finance-form-import-t-title)
     (list
      (list :type :choice
            :name 'format
            :label (leff-t 'finance-field-io-format)
            :options (leff-mod-finance--io-format-options nil)
            :required t)
      (list :type :text
            :name 'delimiter
            :label (leff-t 'finance-field-io-delimiter)
            :size 4)
      (list :type :autocomplete
            :name 'currency
            :label (leff-t 'finance-field-currency)
            :candidates cur-fn)
      (list :type :autocomplete
            :name 'bank-account
            :label (leff-t 'finance-field-io-bank-acc)
            :candidates acc-fn)
      (list :type :autocomplete
            :name 'expense-account
            :label (leff-t 'finance-field-io-exp-acc)
            :candidates acc-fn)
      (list :type :autocomplete
            :name 'income-account
            :label (leff-t 'finance-field-io-inc-acc)
            :candidates acc-fn)
      (list :type :text
            :name 'source-text
            :label (leff-t 'finance-field-io-text)
            :multiline t
            :required t))
     :initial (list (cons 'format 'csv)
                    (cons 'delimiter leff-io-csv-delimiter)
                    (cons 'currency base-cur)
                    (cons 'bank-account leff-io-default-bank-account)
                    (cons 'expense-account leff-io-default-expense-account)
                    (cons 'income-account leff-io-default-income-account))
     :on-submit
     (lambda (values)
       (condition-case err
           (let* ((fmt (leff-forms-get values 'format 'csv))
                  (text (leff-forms-get values 'source-text ""))
                  (mapping (list :delimiter (or (leff-forms-get values 'delimiter ",") ",")
                                 :currency (string-trim
                                            (or (leff-forms-get values 'currency "") ""))
                                 :bank-account (string-trim
                                                (or (leff-forms-get values 'bank-account "")
                                                    leff-io-default-bank-account))
                                 :expense-account (string-trim
                                                   (or (leff-forms-get values 'expense-account "")
                                                       leff-io-default-expense-account))
                                 :income-account (string-trim
                                                  (or (leff-forms-get values 'income-account "")
                                                      leff-io-default-income-account))))
                  (txs (leff-io-import-transactions fmt text mapping))
                  (counts (leff-mod-finance--append-imported-txs txs)))
             (message "%s" (leff-t 'finance-msg-imported-summary
                                   (car counts) (cdr counts)))
             (leff-mod-finance-open))
         (error
          (message "%s" (leff-t 'finance-err-io-failed
                                (error-message-string err))))))
     :on-cancel (lambda ()
                  (when (memq (leff-ui-current-view) leff-mod-finance--views)
                    (leff-ui-refresh))))))

;;;###autoload
(defun leff-mod-finance-open-io ()
  "Open the Import / Export hub sub-view in `*LEFF*'."
  (interactive)
  (leff-mod-finance--ensure-subscriptions)
  (let* ((summary (leff-mod-finance-period-summary))
         (start-iso (plist-get summary :start))
         (end-iso (plist-get summary :end))
         (formats (leff-io-list-formats)))
    (leff-ui-render
     'finance-io
     (leff-t 'finance-io-title)
     (lambda ()
       (leff-mod-finance--render-period-bar start-iso end-iso)
       (insert leff-ui-indent)
       (leff-ui-action-button "b" (leff-t 'finance-btn-back)
                              #'leff-mod-finance-open)
       (insert "\n\n")
       ;; Export section
       (leff-ui-section-header (leff-t 'finance-section-io-export))
       (insert leff-ui-indent)
       (leff-ui-action-button "e" (leff-t 'finance-btn-export-vault)
                              (lambda () (leff-mod-finance-export-form nil)))
       (insert " ")
       (leff-ui-action-button "p" (leff-t 'finance-btn-export-preview)
                              (lambda () (leff-mod-finance-export-form t)))
       (insert "\n\n")
       ;; Import section
       (leff-ui-section-header (leff-t 'finance-section-io-import))
       (insert leff-ui-indent)
       (leff-ui-action-button "i" (leff-t 'finance-btn-import-vault)
                              #'leff-mod-finance-import-vault-form)
       (insert " ")
       (leff-ui-action-button "t" (leff-t 'finance-btn-import-text)
                              #'leff-mod-finance-import-text-form)
       (insert "\n\n")
       ;; Registered formats overview
       (leff-ui-section-header (leff-t 'finance-section-io-formats))
       (insert leff-ui-indent
               (propertize
                (mapconcat (lambda (sym)
                             (format "%s (%s)" (leff-io-format-label sym) sym))
                           formats ", ")
                'face 'shadow)
               "\n\n"))
     (append
      (list (cons "b" #'leff-mod-finance-open)
            (cons "e" (lambda () (interactive) (leff-mod-finance-export-form nil)))
            (cons "p" (lambda () (interactive) (leff-mod-finance-export-form t)))
            (cons "i" #'leff-mod-finance-import-vault-form)
            (cons "t" #'leff-mod-finance-import-text-form))
      (leff-mod-finance--period-bindings)))))

;; ============================================================================
;; 14. Bus Subscriptions & Contextual Help Registration
;; ============================================================================

(defun leff-mod-finance--on-data-changed (&rest _payload)
  "Refresh `*LEFF*' if it currently displays a Finance view."
  (when (memq (leff-ui-current-view) leff-mod-finance--views)
    (leff-ui-refresh)))

(defun leff-mod-finance--ensure-subscriptions ()
  "Subscribe `leff-mod-finance' to relevant `leff-bus' events once."
  (unless leff-mod-finance--bus-subscribed-p
    (setq leff-mod-finance--bus-subscribed-p t)
    (leff-bus-subscribe :tx-added #'leff-mod-finance--on-data-changed)
    (leff-bus-subscribe :tx-edited #'leff-mod-finance--on-data-changed)
    (leff-bus-subscribe :price-updated #'leff-mod-finance--on-data-changed)
    (leff-bus-subscribe :settings-changed #'leff-mod-finance--on-data-changed)))

(defun leff-mod-finance--render-help ()
  "Insert contextual help for the Finance module."
  (leff-ui-section-header (leff-t 'finance-help-title))
  (dolist (line (split-string (leff-t 'finance-help-body) "\n"))
    (insert leff-ui-indent line "\n"))
  (insert "\n"))

(dolist (view leff-mod-finance--views)
  (leff-ui-register-help view #'leff-mod-finance--render-help))

(leff-mod-finance--ensure-subscriptions)

(provide 'leff-mod-finance)

;;; leff-mod-finance.el ends here
