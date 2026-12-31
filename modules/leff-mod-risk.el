;;; leff-mod-risk.el --- Extensible risk assessment engine for LEFF -*- lexical-binding: t; -*-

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

;; Extensible on-the-fly risk assessment engine for LEFF.
;;
;; Evaluates live financial, calendar, behavioral, and counterparty signals
;; across five canonical risk buckets:
;;
;;   1. `time'         - overdue/imminent deadlines (< 3 working days) and
;;                       collisions with consecutive non-working day streaks.
;;   2. `money'        - cashflow deficit/gap risk, budget limit utilization,
;;                       and liquid reserve cushion coverage.
;;   3. `debt'         - liabilities-to-assets leverage and debt-to-income load.
;;   4. `behavior'     - impulse spending (`; impulse:yes') share and anomalous
;;                       single-transaction spending outliers.
;;   5. `counterparty' - financial ratio warning flags from `leff-mod-reports'
;;                       and income concentration on a single client (`; client:').
;;
;; All calculations are performed on the fly using exact `leff-math' arithmetic
;; (no floating-point numbers) without duplicating historical snapshots on disk.
;; The in-memory evaluation cache is invalidated automatically on `leff-bus'
;; events `:tx-added', `:tx-updated', `:report-updated', `:calendar-updated',
;; `:settings-changed', and `:vault-locked'.
;;
;; Each triggered rule produces a plain-language recommendation containing real
;; formatted figures and dates together with clickable buttons opening relevant
;; legal references via `leff-mod-law-open-reference'.
;;
;; Targets GNU Emacs 27.2+ (GUI, TTY, and Android) with zero external
;; dependencies.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'leff-bus)
(require 'leff-charts)
(require 'leff-hledger-parser)
(require 'leff-hledger-writer)
(require 'leff-i18n)
(require 'leff-math)
(require 'leff-mod-law)
(require 'leff-time)
(require 'leff-ui)
(require 'leff-vault)

(require 'leff-mod-calendar nil t)
(require 'leff-mod-reports nil t)

(declare-function leff-mod-calendar-read-org "leff-mod-calendar" (logical-path))
(declare-function leff-mod-reports-load-counterparties "leff-mod-reports" ())
(declare-function leff-mod-reports-analyze "leff-mod-reports" (report))

(defvar leff-mod-calendar-tasks-path)
(defvar leff-mod-calendar-deadlines-path)

;; ============================================================================
;; Localization
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((risk-title                    . "Risk Assessment")
   (risk-overall-header           . "Overall Risk Index")
   (risk-overall-line             . "Composite Risk Index: ")
   (risk-period-label             . "Period: %s (%s .. %s)")
   (risk-alerts-summary           . "Active signals: %d (high: %d, medium: %d, low: %d)")
   (risk-buckets-header           . "Risk Buckets")
   (risk-chart-buckets-title      . "Risk Score by Bucket (%)")
   (risk-bucket-time              . "Time & Deadlines")
   (risk-bucket-money             . "Money & Liquidity")
   (risk-bucket-debt              . "Debt & Obligations")
   (risk-bucket-behavior          . "Spending Behavior")
   (risk-bucket-counterparty      . "Counterparties")
   (risk-bucket-all               . "All")
   (risk-bucket-signals-count     . "%d active")
   (risk-filter-label             . "Filter:")
   (risk-period-day               . "Day")
   (risk-period-week              . "Week")
   (risk-period-month             . "Month")
   (risk-period-quarter           . "Quarter")
   (risk-period-year              . "Year")
   (risk-btn-prev                 . "Prev")
   (risk-btn-next                 . "Next")
   (risk-btn-today                . "Today")
   (risk-btn-refresh              . "Recalculate")
   (risk-btn-show-all             . "Show all rules")
   (risk-btn-show-active          . "Active only")
   (risk-btn-law-lib              . "Law Library")
   (risk-rules-header             . "Triggered Rules & Recommendations")
   (risk-rules-header-all         . "All Registered Rules & Recommendations")
   (risk-no-active-rules          . "No elevated risks detected for this period and filter.")
   (risk-law-refs-label           . "Legal references:")
   (risk-law-ref-btn-hint         . "Law [%s]: %s")
   (risk-law-ref-btn-any          . "Law: %s")
   (risk-rule-error               . "LEFF Risk: rule %s evaluation failed: %s")
   (risk-err-invalid-spec         . "LEFF Risk: invalid rule specification: %S")
   (risk-err-invalid-bucket       . "LEFF Risk: unknown risk bucket %S (expected one of %S)")
   (risk-untitled-expense         . "(untitled expense)")
   (risk-untitled-deadline        . "(untitled deadline)")
   (risk-untitled-counterparty    . "(unnamed counterparty)")

   ;; Built-in rule titles
   (risk-rule-time-deadlines-title   . "Overdue & Imminent Deadlines")
   (risk-rule-time-holiday-title     . "Deadline vs Non-Working Day Streak")
   (risk-rule-money-cashflow-title   . "Cashflow Deficit & Gap Risk")
   (risk-rule-money-budget-title     . "Budget Limit Utilization")
   (risk-rule-money-liquidity-title  . "Liquid Reserve Cushion")
   (risk-rule-debt-assets-title      . "Debt-to-Assets Leverage")
   (risk-rule-debt-income-title      . "Debt-to-Income Load")
   (risk-rule-behavior-impulse-title . "Impulse Spending (; impulse:yes)")
   (risk-rule-behavior-outlier-title . "Anomalous Single Expense")
   (risk-rule-cp-reports-title       . "Counterparty Financial Flags")
   (risk-rule-cp-conc-title          . "Revenue Concentration (; client:)")

   ;; Built-in rule explanations
   (risk-explain-time-overdue
    . "You have %s overdue deadline(s) and %s imminent deadline(s) within %s working day(s). Most urgent: \"%s\" (due %s, overdue by %s calendar day(s)). Address past-due obligations immediately and verify applicable extension or penalty rules.")
   (risk-explain-time-urgent
    . "You have %s deadline(s) approaching within %s working day(s). Nearest item: \"%s\" due on %s (%s working day(s) left). Prepare filings and payments ahead of time to avoid late penalties.")
   (risk-explain-time-ok
    . "No overdue deadlines and no items due within the next %s working day(s).")

   (risk-explain-time-holiday
    . "%s upcoming deadline(s) coincide with non-working days or a %s-day consecutive holiday streak. Example: \"%s\" on %s (status: %s). Nearest working day before: %s; after: %s. Plan submissions and bank transfers earlier to account for settlement delays.")
   (risk-explain-time-holiday-ok
    . "Upcoming deadlines do not collide with non-working days or extended holiday streaks.")

   (risk-explain-money-deficit
    . "Expenses (%s) exceed income (%s) by %s during this period (expense-to-income ratio: %s%%). Current liquid reserves stand at %s. Cut discretionary outlays or accelerate inflows to close the cashflow gap.")
   (risk-explain-money-tight
    . "Expenses (%s) absorb %s%% of period income (%s), leaving a narrow surplus of %s (liquid reserves: %s). Track upcoming bills closely to avoid slipping into deficit.")
   (risk-explain-money-no-income
    . "Expenses of %s were recorded with zero income in this period (liquid reserves: %s). Verify whether expected invoices or inflows are delayed.")
   (risk-explain-money-ok
    . "Period cashflow is positive: income %s covers expenses %s with a net surplus of %s.")

   (risk-explain-money-budget-over
    . "Period spending (%s) has exceeded the configured budget limit (%s) by %s (%s%% used). At the current pace, projected period spending is %s.")
   (risk-explain-money-budget-warn
    . "Period spending (%s) has reached %s%% of the budget limit (%s), leaving %s available. Projected end-of-period spend at the current pace is %s.")
   (risk-explain-money-budget-ok
    . "Period spending (%s) stands at %s%% of the budget limit (%s), within target bounds.")
   (risk-explain-money-budget-unset
    . "No budget limit is configured. Set `leff-risk-monthly-budget-limit' or profile setting `:budget-limit' to monitor budget pressure.")

   (risk-explain-money-liquidity-low
    . "Liquid assets (%s) cover approximately %s month(s) of estimated monthly expenses (%s), below the target cushion of %s month(s). Prioritize rebuilding liquid cash reserves.")
   (risk-explain-money-liquidity-ok
    . "Liquid assets (%s) cover approximately %s month(s) of estimated monthly expenses (%s), meeting the %s-month target cushion.")
   (risk-explain-money-liquidity-nodata
    . "No expense baseline recorded for this period to estimate liquid reserve coverage.")

   (risk-explain-debt-assets-insolvent
    . "Total liabilities (%s) exceed recorded assets (%s), resulting in negative net worth (%s). Review debt restructuring options and creditor obligations promptly.")
   (risk-explain-debt-assets-warn
    . "Total liabilities (%s) equal %s%% of total assets (%s), with net worth of %s (caution threshold: %s%%). Avoid additional borrowing until leverage declines.")
   (risk-explain-debt-assets-ok
    . "Total liabilities (%s) represent %s%% of total assets (%s), within manageable leverage limits.")

   (risk-explain-debt-income-no-inc
    . "Outstanding liabilities stand at %s while recorded period income is %s. Servicing debt without active inflows carries elevated default risk.")
   (risk-explain-debt-income-warn
    . "Total liabilities (%s) equal %s%% of period income (%s), above the %s%% caution threshold. Review repayment schedules, interest rates, and covenant terms.")
   (risk-explain-debt-income-ok
    . "Total liabilities (%s) equal %s%% of period income (%s).")

   (risk-explain-behavior-impulse-warn
    . "Impulse expenses tagged `impulse:yes' total %s across %s transaction(s), representing %s%% of period expenses (%s). Consider introducing a mandatory cooling-off wait before discretionary purchases.")
   (risk-explain-behavior-impulse-ok
    . "Impulse spending is low: tagged `impulse:yes' transactions total %s (%s%% of period expenses).")

   (risk-explain-behavior-outlier-warn
    . "Largest single expense \"%s\" on %s was %s, which is %s%% (%sx) of the period average expense (%s across %s transactions; %s outlier(s) above %s%%). Confirm this outlay was intentional and check return or warranty protections.")
   (risk-explain-behavior-outlier-ok
    . "No anomalous single expense exceeds the outlier threshold (average expense: %s across %s transactions).")

   (risk-explain-cp-reports-warn
    . "Counterparty statement analysis flagged %s red indicator(s) and %s yellow indicator(s) across %s counterparty(ies): %s. Tighten payment terms, require prepayments, or verify contractual remedies before increasing exposure.")
   (risk-explain-cp-reports-ok
    . "No red or yellow financial flags detected across %s analyzed counterparty(ies).")
   (risk-explain-cp-reports-nodata
    . "No counterparty financial reports are currently recorded in `leff-mod-reports'.")

   (risk-explain-cp-conc-warn
    . "Top client \"%s\" generated %s out of %s total income (%s%% across %s tagged client(s)). Relying heavily on a single counterparty amplifies non-payment and contract termination risk; diversify revenue and review notice clauses.")
   (risk-explain-cp-conc-ok
    . "Client revenue concentration is diversified (top client share: %s%% across %s tagged client(s)).")
   (risk-explain-cp-conc-nodata
    . "No income transactions tagged with `; client:' were found in this period.")

   ;; Help
   (risk-help-title  . "Risk Assessment Help")
   (risk-help-body-1 . "Switch analysis periods with [1] Day, [2] Week, [3] Month, [4] Quarter, [5] Year, and step with [[] / []] or [t] Today.")
   (risk-help-body-2 . "Filter rules by risk bucket using [0] All, [T] Time, [F] Money, [D] Debt, [B] Behavior, and [C] Counterparties.")
   (risk-help-body-3 . "Press [a] to toggle between triggered rules only and all registered rules, and [r] to force immediate recalculation.")
   (risk-help-body-4 . "Activate any Legal Reference button under a recommendation to jump straight to that topic in ~/leff/law/ (or EWW fallback).")
   (risk-help-body-5 . "Extend the engine programmatically via `(leff-risk-register-rule SPEC)' with custom rules for any of the 5 buckets.")))

(leff-i18n-register-dict
 'ru
 '((risk-title                    . "Оценка рисков")
   (risk-overall-header           . "Общий индекс риска")
   (risk-overall-line             . "Сводный индекс риска: ")
   (risk-period-label             . "Период: %s (%s .. %s)")
   (risk-alerts-summary           . "Активных сигналов: %d (высоких: %d, средних: %d, низких: %d)")
   (risk-buckets-header           . "Корзины рисков")
   (risk-chart-buckets-title      . "Уровень риска по корзинам (%)")
   (risk-bucket-time              . "Время и сроки")
   (risk-bucket-money             . "Деньги и ликвидность")
   (risk-bucket-debt              . "Долги и обязательства")
   (risk-bucket-behavior          . "Поведение и траты")
   (risk-bucket-counterparty      . "Контрагенты")
   (risk-bucket-all               . "Все")
   (risk-bucket-signals-count     . "активных: %d")
   (risk-filter-label             . "Фильтр:")
   (risk-period-day               . "День")
   (risk-period-week              . "Неделя")
   (risk-period-month             . "Месяц")
   (risk-period-quarter           . "Квартал")
   (risk-period-year              . "Год")
   (risk-btn-prev                 . "Пред.")
   (risk-btn-next                 . "След.")
   (risk-btn-today                . "Сегодня")
   (risk-btn-refresh              . "Пересчитать")
   (risk-btn-show-all             . "Все правила")
   (risk-btn-show-active          . "Только активные")
   (risk-btn-law-lib              . "Библиотека законов")
   (risk-rules-header             . "Сработавшие правила и рекомендации")
   (risk-rules-header-all         . "Все правила и рекомендации")
   (risk-no-active-rules          . "Для выбранного периода и фильтра повышенных рисков не выявлено.")
   (risk-law-refs-label           . "Нормативные ссылки:")
   (risk-law-ref-btn-hint         . "Закон [%s]: %s")
   (risk-law-ref-btn-any          . "Закон: %s")
   (risk-rule-error               . "LEFF Риски: ошибка расчёта правила %s: %s")
   (risk-err-invalid-spec         . "LEFF Риски: некорректная спецификация правила: %S")
   (risk-err-invalid-bucket       . "LEFF Риски: неизвестная корзина %S (ожидалась одна из %S)")
   (risk-untitled-expense         . "(расход без описания)")
   (risk-untitled-deadline        . "(дедлайн без названия)")
   (risk-untitled-counterparty    . "(контрагент без названия)")

   ;; Built-in rule titles
   (risk-rule-time-deadlines-title   . "Просроченные и близкие дедлайны")
   (risk-rule-time-holiday-title     . "Совпадение дедлайна с чередой выходных")
   (risk-rule-money-cashflow-title   . "Риск кассового разрыва и дефицита")
   (risk-rule-money-budget-title     . "Нагрузка на лимит бюджета")
   (risk-rule-money-liquidity-title  . "Ликвидная подушка безопасности")
   (risk-rule-debt-assets-title      . "Доля обязательств к активам")
   (risk-rule-debt-income-title      . "Отношение заимствований к доходам")
   (risk-rule-behavior-impulse-title . "Импульсивные траты (; impulse:yes)")
   (risk-rule-behavior-outlier-title . "Аномально крупная разовая трата")
   (risk-rule-cp-reports-title       . "Флаги отчётности контрагентов")
   (risk-rule-cp-conc-title          . "Концентрация доходов (; client:)")

   ;; Built-in rule explanations
   (risk-explain-time-overdue
    . "Обнаружено просроченных дедлайнов: %s, близких (менее %s раб. дн.): %s. Самый срочный: \"%s\" (срок %s, просрочка %s кал. дн.). Закройте просроченные обязательства в приоритетном порядке и проверьте нормы о пенях и переносе сроков.")
   (risk-explain-time-urgent
    . "В ближайшие %s раб. дн. истекает дедлайнов: %s. Ближайший: \"%s\" со сроком %s (осталось %s раб. дн.). Подготовьте документы и платежи заранее, чтобы избежать просрочки.")
   (risk-explain-time-ok
    . "Просроченных дедлайнов и сроков ближе %s раб. дн. нет.")

   (risk-explain-time-holiday
    . "Предстоящих дедлайнов, попадающих на нерабочие дни или череду из %s и более выходных: %s. Пример: \"%s\" на дату %s (статус дня: %s). Ближайший рабочий день до: %s, после: %s. Запланируйте расчёты и подачу документов заранее с учётом банковских задержек.")
   (risk-explain-time-holiday-ok
    . "Ближайшие дедлайны не пересекаются с нерабочими днями и длинными сериями выходных.")

   (risk-explain-money-deficit
    . "Расходы (%s) превысили доходы (%s) на %s за выбранный период (отношение расходов к доходам: %s%%). Текущая ликвидная подушка: %s. Сократите необязательные траты или ускорьте поступления, чтобы избежать кассового разрыва.")
   (risk-explain-money-tight
    . "Расходы (%s) составили %s%% от доходов периода (%s), оставив небольшой профицит %s (ликвидные активы: %s). Контролируйте предстоящие обязательные платежи.")
   (risk-explain-money-no-income
    . "За период зафиксированы расходы %s при нулевых доходах (ликвидные активы: %s). Проверьте, не задержались ли ожидаемые поступления.")
   (risk-explain-money-ok
    . "Денежный поток положителен: доходы %s перекрывают расходы %s с профицитом %s.")

   (risk-explain-money-budget-over
    . "Расходы за период (%s) превысили лимит бюджета (%s) на %s (использовано %s%%). При текущем темпе прогнозируемый расход за весь период составит %s.")
   (risk-explain-money-budget-warn
    . "Расходы за период (%s) достигли %s%% от лимита бюджета (%s), остаток лимита: %s. Прогноз расхода к концу периода при текущем темпе: %s.")
   (risk-explain-money-budget-ok
    . "Расходы за период (%s) составляют %s%% от лимита бюджета (%s) и находятся в безопасной зоне.")
   (risk-explain-money-budget-unset
    . "Лимит бюджета не задан. Установите `leff-risk-monthly-budget-limit' или настройку `:budget-limit' для контроля нагрузки на бюджет.")

   (risk-explain-money-liquidity-low
    . "Ликвидные активы (%s) покрывают примерно %s мес. расчётных месячных расходов (%s), что ниже целевой подушки в %s мес. Приоритетно пополните ликвидный резерв.")
   (risk-explain-money-liquidity-ok
    . "Ликвидные активы (%s) покрывают примерно %s мес. расчётных месячных расходов (%s), что соответствует целевой подушке (%s мес.).")
   (risk-explain-money-liquidity-nodata
    . "Недостаточно данных о расходах за период для расчёта запаса ликвидности.")

   (risk-explain-debt-assets-insolvent
    . "Обязательства (%s) превышают учтённые активы (%s), чистый капитал отрицательный (%s). Срочно проверьте условия договоров и варианты реструктуризации.")
   (risk-explain-debt-assets-warn
    . "Обязательства (%s) составляют %s%% от активов (%s), чистый капитал: %s (порог предупреждения: %s%%). Воздержитесь от новых заимствований до снижения долговой нагрузки.")
   (risk-explain-debt-assets-ok
    . "Обязательства (%s) составляют %s%% от активов (%s) и находятся в допустимых пределах.")

   (risk-explain-debt-income-no-inc
    . "Объём обязательств составляет %s при доходах за период %s. Обслуживание долга без текущих поступлений создаёт высокий риск дефолта.")
   (risk-explain-debt-income-warn
    . "Обязательства (%s) равны %s%% от доходов периода (%s), что выше порога %s%%. Проверьте график платежей, процентные ставки и условия досрочного погашения.")
   (risk-explain-debt-income-ok
    . "Обязательства (%s) составляют %s%% от доходов периода (%s).")

   (risk-explain-behavior-impulse-warn
    . "Импульсивные траты с тегом `impulse:yes' составили %s по %s операц., или %s%% от всех расходов периода (%s). Полезно ввести обязательную паузу перед необязательными покупками.")
   (risk-explain-behavior-impulse-ok
    . "Импульсивные траты незначительны: с тегом `impulse:yes' учтено %s (%s%% от расходов периода).")

   (risk-explain-behavior-outlier-warn
    . "Крупнейшая разовая трата \"%s\" от %s составила %s — это %s%% (%sx) от среднего расхода за период (%s по %s операц.; выбросов выше %s%%: %s). Проверьте обоснованность расхода и условия возврата/гарантии.")
   (risk-explain-behavior-outlier-ok
    . "Аномально крупных разовых трат не обнаружено (средний расход: %s по %s операц.).")

   (risk-explain-cp-reports-warn
    . "По отчётности контрагентов выявлено красных флагов: %s, жёлтых флагов: %s по %s контрагент(ам): %s. Пересмотрите лимиты отсрочки, условия предоплаты и защитные оговорки в договорах.")
   (risk-explain-cp-reports-ok
    . "По %s проанализированным контрагентам красных и жёлтых флагов финансовой отчётности не обнаружено.")
   (risk-explain-cp-reports-nodata
    . "В модуле отчётности контрагентов (`leff-mod-reports') пока нет загруженных отчётов.")

   (risk-explain-cp-conc-warn
    . "Крупнейший клиент \"%s\" обеспечил %s из %s совокупных доходов (%s%% среди %s клиентов с тегом `client:'). Высокая зависимость от одного заказчика усиливает риск неплатежа и разрыва договора; диверсифицируйте выручку и проверьте сроки уведомления о расторжении.")
   (risk-explain-cp-conc-ok
    . "Концентрация выручки сбалансирована (доля крупнейшего клиента: %s%% среди %s клиентов).")
   (risk-explain-cp-conc-nodata
    . "За выбранный период не найдено доходных операций с тегом `; client:'.")

   ;; Help
   (risk-help-title  . "Справка: Оценка рисков")
   (risk-help-body-1 . "Выбирайте период клавишами [1] День, [2] Неделя, [3] Месяц, [4] Квартал, [5] Год; сдвигайте окно [[] / []] или [t] Сегодня.")
   (risk-help-body-2 . "Фильтруйте по корзинам рисков: [0] Все, [T] Время, [F] Деньги, [D] Долги, [B] Поведение, [C] Контрагенты.")
   (risk-help-body-3 . "Нажмите [a] для переключения между активными и всеми правилами, [r] для принудительного пересчёта без кэша.")
   (risk-help-body-4 . "Нажмите на любую кнопку-ссылку под рекомендацией, чтобы открыть нужную статью в ~/leff/law/ (или найти через EWW).")
   (risk-help-body-5 . "Новые правила подключаются программно через `(leff-risk-register-rule SPEC)' для любой из 5 корзин.")))

;; ============================================================================
;; Customization & Constants
;; ============================================================================

(defgroup leff-mod-risk nil
  "Extensible risk assessment engine for LEFF."
  :group 'leff
  :prefix "leff-risk-")

(defconst leff-risk-buckets '(time money debt behavior counterparty)
  "Ordered list of the five canonical LEFF risk buckets.")

(defcustom leff-risk-default-period 'month
  "Default reporting period used when opening the Risk Assessment section."
  :type '(choice (const :tag "Day" day)
                 (const :tag "Week" week)
                 (const :tag "Month" month)
                 (const :tag "Quarter" quarter)
                 (const :tag "Year" year))
  :group 'leff-mod-risk)

(defcustom leff-risk-asset-prefixes
  '("Assets" "Asset" "Активы" "Актив")
  "Top-level account prefixes treated as assets."
  :type '(repeat string)
  :group 'leff-mod-risk)

(defcustom leff-risk-liquid-asset-prefixes
  '("Assets:Cash" "Assets:Bank" "Assets:Checking" "Assets:Savings"
    "Assets:Wallet" "Assets:Liquid"
    "Активы:Наличные" "Активы:Банк" "Активы:Счет" "Активы:Счёт"
    "Активы:Карта" "Активы:Кошелек" "Активы:Кошелёк")
  "Account prefixes treated as liquid cash or near-cash reserves."
  :type '(repeat string)
  :group 'leff-mod-risk)

(defcustom leff-risk-liability-prefixes
  '("Liabilities" "Liability" "Обязательства" "Обязательство" "Долги" "Кредиты")
  "Top-level account prefixes treated as debt or liabilities."
  :type '(repeat string)
  :group 'leff-mod-risk)

(defcustom leff-risk-income-prefixes
  '("Income" "Revenues" "Revenue" "Доходы" "Доход" "Выручка")
  "Top-level account prefixes treated as income or revenue."
  :type '(repeat string)
  :group 'leff-mod-risk)

(defcustom leff-risk-expense-prefixes
  '("Expenses" "Expense" "Расходы" "Расход")
  "Top-level account prefixes treated as expenses."
  :type '(repeat string)
  :group 'leff-mod-risk)

(defcustom leff-risk-deadline-warn-workdays 3
  "Minimum working days before a deadline before an urgency alert fires."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-holiday-lookahead-days 14
  "Calendar day horizon checked for deadline vs non-working day collisions."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-holiday-streak-days 3
  "Consecutive non-working days constituting a holiday streak around a deadline."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-monthly-budget-limit nil
  "Optional monthly expense budget limit (number or numeric string).
When nil, the engine also checks `(leff-ui-get-setting :budget-limit)'
and `(leff-ui-get-setting :monthly-budget)'."
  :type '(choice (const :tag "Not configured" nil)
                 (string :tag "Exact amount string")
                 (integer :tag "Integer amount"))
  :group 'leff-mod-risk)

(defcustom leff-risk-budget-warn-percent 80
  "Budget utilization percentage threshold that triggers a warning."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-liquidity-target-months 3
  "Target number of months of expenses covered by liquid reserves."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-debt-to-assets-warn-percent 40
  "Debt-to-assets percentage threshold for medium leverage warning."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-debt-to-assets-high-percent 70
  "Debt-to-assets percentage threshold for high leverage alert."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-debt-to-income-warn-percent 50
  "Debt-to-income percentage threshold for medium warning."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-debt-to-income-high-percent 100
  "Debt-to-income percentage threshold for high alert."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-impulse-warn-percent 10
  "Impulse spending share (%) of period expenses triggering a medium warning."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-impulse-high-percent 25
  "Impulse spending share (%) of period expenses triggering a high alert."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-outlier-multiplier-percent 250
  "Single-expense percentage of period average expense considered an outlier.
For example, 250 means 2.5x the average expense."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-client-concentration-warn-percent 40
  "Single-client income share (%) triggering a medium concentration warning."
  :type 'integer
  :group 'leff-mod-risk)

(defcustom leff-risk-client-concentration-high-percent 65
  "Single-client income share (%) triggering a high concentration alert."
  :type 'integer
  :group 'leff-mod-risk)

;; ============================================================================
;; Internal State & Cache
;; ============================================================================

(defvar leff-mod-risk--rules nil
  "Ordered list of registered risk rule specification plists.")

(defvar leff-mod-risk--cache (make-hash-table :test 'equal)
  "In-memory cache mapping `(PERIOD . REF-DATE-ISO)' to evaluated summary plists.
Never persisted to disk; cleared automatically on relevant `leff-bus' events.")

(defvar leff-mod-risk--current-period nil
  "Active reporting period symbol in the Risk Assessment UI.")

(defvar leff-mod-risk--current-ref-date nil
  "Active reference date `(YEAR MONTH DAY)' in the Risk Assessment UI.")

(defvar leff-mod-risk--filter-bucket nil
  "Currently selected bucket filter symbol, or nil for all buckets.")

(defvar leff-mod-risk--show-all-rules nil
  "When non-nil, display all registered rules including zero-score rules.")

;; ============================================================================
;; Exact Math & Formatting Helpers (No Floats)
;; ============================================================================

(defun leff-mod-risk--to-math (val)
  "Convert VAL into an exact `leff-math' number without floating-point math."
  (cond
   ((null val) 0)
   ((leff-math-number-p val) val)
   ((integerp val) val)
   ((stringp val) (or (leff-math-parse val t) 0))
   (t 0)))

(defun leff-mod-risk--to-int (val)
  "Round exact `leff-math' value VAL to the nearest Emacs Lisp integer."
  (let* ((m (leff-mod-risk--to-math val))
         (rounded (leff-math-round m 0))
         (str (leff-math-format rounded 0 "" ".")))
    (truncate (string-to-number str))))

(defun leff-mod-risk--clamp-score (val)
  "Clamp score VAL into an integer in the closed range [0, 100]."
  (let* ((m (leff-mod-risk--to-math val))
         (clamped (leff-math-max 0 (leff-math-min 100 m))))
    (leff-mod-risk--to-int clamped)))

(defun leff-mod-risk--scale-linear (val low-bound high-bound score-min score-max)
  "Map VAL linearly from [LOW-BOUND, HIGH-BOUND] to [SCORE-MIN, SCORE-MAX].
Performs all interpolation strictly via `leff-math' and returns an integer."
  (let* ((v (leff-mod-risk--to-math val))
         (lo (leff-mod-risk--to-math low-bound))
         (hi (leff-mod-risk--to-math high-bound))
         (smin (leff-mod-risk--to-math score-min))
         (smax (leff-mod-risk--to-math score-max))
         (span (leff-math-sub hi lo)))
    (cond
     ((<= (leff-math-cmp v lo) 0) (leff-mod-risk--clamp-score smin))
     ((>= (leff-math-cmp v hi) 0) (leff-mod-risk--clamp-score smax))
     ((not (leff-math-pos-p span)) (leff-mod-risk--clamp-score smax))
     (t
      (let* ((delta (leff-math-sub v lo))
             (sdelta (leff-math-sub smax smin))
             (scaled (leff-math-add smin
                                    (leff-math-div (leff-math-mul delta sdelta)
                                                   span 0))))
        (leff-mod-risk--clamp-score scaled))))))

(defun leff-risk-score-level (score)
  "Return severity symbol (`low', `medium', or `high') for numeric SCORE."
  (let ((s (leff-mod-risk--clamp-score score)))
    (cond
     ((<= s leff-charts-risk-low-threshold) 'low)
     ((<= s leff-charts-risk-medium-threshold) 'medium)
     (t 'high))))

(defun leff-mod-risk--level-face (level)
  "Return standard Emacs face symbol for risk LEVEL."
  (cond
   ((eq level 'high) 'error)
   ((eq level 'medium) 'warning)
   (t 'success)))

(defun leff-mod-risk--fmt-money (amount &optional currency)
  "Format monetary AMOUNT via `leff-math-format' with optional CURRENCY."
  (let* ((m (leff-mod-risk--to-math amount))
         (num-str (leff-math-format m 2 " " "."))
         (cur (and (stringp currency) (string-trim currency))))
    (if (and cur (not (string-empty-p cur)))
        (concat num-str " " cur)
      num-str)))

(defun leff-mod-risk--fmt-pct (val &optional decimals)
  "Format percentage VAL via `leff-math-format'."
  (leff-math-format (leff-mod-risk--to-math val) (or decimals 1) "" "."))

(defun leff-mod-risk--fmt-int (val)
  "Format integer or exact count VAL via `leff-math-format'."
  (leff-math-format (leff-mod-risk--to-math val) 0 "" "."))

(defun leff-mod-risk--bucket-label (bucket)
  "Return localized display label for risk BUCKET symbol."
  (cond
   ((eq bucket 'time) (leff-t 'risk-bucket-time))
   ((eq bucket 'money) (leff-t 'risk-bucket-money))
   ((eq bucket 'debt) (leff-t 'risk-bucket-debt))
   ((eq bucket 'behavior) (leff-t 'risk-bucket-behavior))
   ((eq bucket 'counterparty) (leff-t 'risk-bucket-counterparty))
   (t (symbol-name bucket))))

;; ============================================================================
;; Rule Registry Public API
;; ============================================================================

(defun leff-risk-register-rule (spec)
  "Register or update a risk rule described by plist SPEC.

SPEC must be a plist containing:
  :id         - unique non-nil rule identifier symbol.
  :bucket     - one of `time', `money', `debt', `behavior', `counterparty'.
  :eval-fn    - function `(lambda (context) ...)' returning a plist
                `(:score 0..100 :level low|medium|high :facts (...))' or nil.
  :explain-fn - function returning a human-readable recommendation paragraph
                formatted with real sums/dates via `leff-math-format'.
                Accepts `(result context)' or `(result)'.
  :law-refs   - optional list of `(FILE-HINT . SEARCH-TERM)' pairs, or a
                function `(lambda (result context) ...)' returning such pairs.

Optional keys in SPEC:
  :title      - string or i18n key symbol shown as the rule heading.
  :enabled    - boolean (defaults to t).

If a rule with the same `:id' already exists, it is replaced in place.
Invalidates the in-memory risk summary cache and returns the stored SPEC."
  (unless (and (listp spec) (keywordp (car spec)))
    (error "%s" (leff-t 'risk-err-invalid-spec spec)))
  (let ((id (plist-get spec :id))
        (bucket (plist-get spec :bucket))
        (eval-fn (plist-get spec :eval-fn))
        (explain-fn (plist-get spec :explain-fn))
        (law-refs (plist-get spec :law-refs))
        (title (plist-get spec :title))
        (enabled (if (plist-member spec :enabled)
                     (plist-get spec :enabled)
                   t)))
    (unless (and (symbolp id) (not (memq id '(nil t))))
      (error "%s" (leff-t 'risk-err-invalid-spec spec)))
    (unless (memq bucket leff-risk-buckets)
      (error "%s" (leff-t 'risk-err-invalid-bucket bucket leff-risk-buckets)))
    (unless (and (functionp eval-fn) (functionp explain-fn))
      (error "%s" (leff-t 'risk-err-invalid-spec spec)))
    (unless (or (null law-refs) (listp law-refs) (functionp law-refs))
      (error "%s" (leff-t 'risk-err-invalid-spec spec)))
    (let ((normalized (list :id id
                            :bucket bucket
                            :title (or title (symbol-name id))
                            :eval-fn eval-fn
                            :explain-fn explain-fn
                            :law-refs law-refs
                            :enabled (not (null enabled))))
          (replaced nil)
          (updated nil))
      (dolist (existing leff-mod-risk--rules)
        (if (eq (plist-get existing :id) id)
            (progn
              (push normalized updated)
              (setq replaced t))
          (push existing updated)))
      (unless replaced
        (push normalized updated))
      (setq leff-mod-risk--rules (nreverse updated))
      (leff-risk-invalidate-cache)
      normalized)))

(defun leff-risk-unregister-rule (id)
  "Remove the risk rule with symbol ID from the registry.
Returns non-nil if a rule was removed, or nil otherwise."
  (let ((before (length leff-mod-risk--rules)))
    (setq leff-mod-risk--rules
          (cl-remove-if (lambda (r) (eq (plist-get r :id) id))
                        leff-mod-risk--rules))
    (when (< (length leff-mod-risk--rules) before)
      (leff-risk-invalidate-cache)
      t)))

(defun leff-risk-get-rule (id)
  "Return the registered rule specification plist for ID, or nil."
  (cl-find id leff-mod-risk--rules :key (lambda (r) (plist-get r :id))))

(defun leff-risk-list-rules (&optional bucket)
  "Return a list of registered risk rule specs, optionally filtered by BUCKET."
  (if bucket
      (seq-filter (lambda (r) (eq (plist-get r :bucket) bucket))
                  leff-mod-risk--rules)
    (copy-sequence leff-mod-risk--rules)))

;; ============================================================================
;; Cache Management & Event Bus Subscriptions
;; ============================================================================

(defun leff-risk-invalidate-cache (&rest _args)
  "Clear the in-memory risk summary cache.
Attached to `leff-bus' events so recalculation always uses live data."
  (if (hash-table-p leff-mod-risk--cache)
      (clrhash leff-mod-risk--cache)
    (setq leff-mod-risk--cache (make-hash-table :test 'equal)))
  nil)

(dolist (evt '(:tx-added :tx-updated :report-updated :calendar-updated
               :settings-changed :vault-locked))
  (leff-bus-subscribe evt #'leff-risk-invalidate-cache -10))

;; ============================================================================
;; Resilient Data Access Helpers (Ledger, Org Deadlines, Reports)
;; ============================================================================

(defun leff-mod-risk--account-matches-prefixes-p (account prefixes)
  "Return non-nil if ACCOUNT matches any prefix in PREFIXES (case-insensitive)."
  (when (and (stringp account) prefixes)
    (let ((acc-down (downcase (string-trim account)))
          (matched nil))
      (dolist (pref prefixes)
        (when (and (not matched) (stringp pref) (not (string-empty-p pref)))
          (let ((p-down (downcase pref)))
            (when (or (string= acc-down p-down)
                      (string-prefix-p (concat p-down ":") acc-down))
              (setq matched t)))))
      matched)))

(defun leff-mod-risk--normalize-balances (raw)
  "Normalize RAW ledger balances into an alist `(ACCOUNT . ((COMM . AMT) ...))'."
  (let ((out nil))
    (cond
     ((hash-table-p raw)
      (maphash
       (lambda (acc val)
         (let ((comm-alist nil))
           (cond
            ((hash-table-p val)
             (maphash (lambda (c amt)
                        (push (cons (or c "") (leff-mod-risk--to-math amt))
                              comm-alist))
                      val))
            ((and (listp val) (consp (car val)))
             (dolist (pair val)
               (push (cons (or (car pair) "") (leff-mod-risk--to-math (cdr pair)))
                     comm-alist)))
            (t
             (push (cons "" (leff-mod-risk--to-math val)) comm-alist)))
           (push (cons (format "%s" acc) (nreverse comm-alist)) out)))
       raw))
     ((listp raw)
      (dolist (entry raw)
        (when (consp entry)
          (let ((acc (format "%s" (car entry)))
                (val (cdr entry))
                (comm-alist nil))
            (cond
             ((hash-table-p val)
              (maphash (lambda (c amt)
                         (push (cons (or c "") (leff-mod-risk--to-math amt))
                               comm-alist))
                       val))
             ((and (listp val) (consp (car val)))
              (dolist (pair val)
                (push (cons (or (car pair) "") (leff-mod-risk--to-math (cdr pair)))
                      comm-alist)))
             (t
              (push (cons "" (leff-mod-risk--to-math val)) comm-alist)))
            (push (cons acc (nreverse comm-alist)) out))))))
    (nreverse out)))

(defun leff-mod-risk--extract-price-amount (price-obj)
  "Extract numeric conversion rate from PRICE-OBJ (`leff-price' or plist)."
  (cond
   ((null price-obj) nil)
   ((and (fboundp 'leff-price-p) (funcall 'leff-price-p price-obj))
    (when (fboundp 'leff-price-price-amount)
      (funcall 'leff-price-price-amount price-obj)))
   ((and (listp price-obj) (keywordp (car price-obj)))
    (or (plist-get price-obj :price-amount)
        (plist-get price-obj :amount)
        (plist-get price-obj :rate)))
   ((leff-math-number-p price-obj) price-obj)
   ((integerp price-obj) price-obj)
   ((stringp price-obj) (leff-math-parse price-obj t))
   (t nil)))

(defun leff-mod-risk--convert-amount (amount commodity target-currency price-cache)
  "Convert AMOUNT from COMMODITY to TARGET-CURRENCY using PRICE-CACHE."
  (let* ((amt (leff-mod-risk--to-math amount))
         (src (if (stringp commodity) (string-trim commodity) ""))
         (dst (if (stringp target-currency) (string-trim target-currency) "")))
    (cond
     ((leff-math-zero-p amt) 0)
     ((or (string-empty-p src) (string-empty-p dst)
          (string= (upcase src) (upcase dst)))
      amt)
     (t
      (let* ((cache-key (cons (upcase src) (upcase dst)))
             (cached (gethash cache-key price-cache 'miss))
             (rate
              (if (not (eq cached 'miss))
                  cached
                (let* ((direct (condition-case nil
                                   (leff-mod-risk--extract-price-amount
                                    (leff-hledger-latest-price src dst))
                                 (error nil)))
                       (r (cond
                           ((and direct (leff-math-pos-p (leff-mod-risk--to-math direct)))
                            (leff-mod-risk--to-math direct))
                           (t
                            (let ((inv (condition-case nil
                                           (leff-mod-risk--extract-price-amount
                                            (leff-hledger-latest-price dst src))
                                         (error nil))))
                              (when (and inv (leff-math-pos-p (leff-mod-risk--to-math inv)))
                                (leff-math-div 1 (leff-mod-risk--to-math inv) nil)))))))
                  (puthash cache-key r price-cache)
                  r))))
        (if rate
            (leff-math-mul amt rate)
          0))))))

(defun leff-mod-risk--sum-balances (bal-alist prefixes target-currency price-cache)
  "Sum balances in BAL-ALIST whose account matches PREFIXES in TARGET-CURRENCY."
  (let ((total 0))
    (dolist (entry bal-alist)
      (when (leff-mod-risk--account-matches-prefixes-p (car entry) prefixes)
        (dolist (pair (cdr entry))
          (setq total
                (leff-math-add
                 total
                 (leff-mod-risk--convert-amount
                  (cdr pair) (car pair) target-currency price-cache))))))
    total))

(defun leff-mod-risk--infer-currency (bal-alist txs)
  "Infer primary display currency from settings, BAL-ALIST, or TXS."
  (let ((configured (leff-ui-get-setting :currency nil)))
    (if (and (stringp configured) (not (string-empty-p (string-trim configured))))
        (string-trim configured)
      (let ((counts (make-hash-table :test 'equal))
            (best "")
            (best-n 0))
        (dolist (entry bal-alist)
          (dolist (pair (cdr entry))
            (let ((c (and (stringp (car pair)) (string-trim (car pair)))))
              (when (and c (not (string-empty-p c)))
                (puthash c (1+ (gethash c counts 0)) counts)))))
        (dolist (tx txs)
          (dolist (p (leff-mod-risk--tx-postings tx))
            (let ((c (leff-mod-risk--posting-commodity p)))
              (when (and (stringp c) (not (string-empty-p (string-trim c))))
                (let ((ct (string-trim c)))
                  (puthash ct (1+ (gethash ct counts 0)) counts))))))
        (maphash (lambda (c n)
                   (when (> n best-n)
                     (setq best c best-n n)))
                 counts)
        best))))

;; Resilient Transaction & Posting Accessors (Struct or Plist)

(defun leff-mod-risk--tx-get (tx struct-fn plist-key)
  "Read field from TX using STRUCT-FN if `leff-tx', else PLIST-KEY."
  (cond
   ((and (fboundp 'leff-tx-p) (funcall 'leff-tx-p tx) (fboundp struct-fn))
    (funcall struct-fn tx))
   ((and (listp tx) (keywordp (car tx)))
    (plist-get tx plist-key))
   (t nil)))

(defun leff-mod-risk--tx-date (tx)
  "Return ISO date string for transaction TX."
  (let ((d (leff-mod-risk--tx-get tx 'leff-tx-date :date)))
    (cond
     ((stringp d) d)
     ((leff-time-date-list-p d) (leff-time-format-date d))
     (t ""))))

(defun leff-mod-risk--tx-description (tx)
  "Return human-readable description or payee for transaction TX."
  (or (let ((d (leff-mod-risk--tx-get tx 'leff-tx-description :description)))
        (when (and (stringp d) (not (string-empty-p (string-trim d))))
          (string-trim d)))
      (condition-case nil
          (when (and (fboundp 'leff-tx-p) (funcall 'leff-tx-p tx))
            (let ((payee (leff-hledger-tx-payee tx)))
              (when (and (stringp payee) (not (string-empty-p (string-trim payee))))
                (string-trim payee))))
        (error nil))
      (let ((p (leff-mod-risk--tx-get tx 'leff-tx-payee :payee)))
        (when (and (stringp p) (not (string-empty-p (string-trim p))))
          (string-trim p)))
      ""))

(defun leff-mod-risk--tx-comment (tx)
  "Return comment string for transaction TX, or empty string."
  (or (leff-mod-risk--tx-get tx 'leff-tx-comment :comment) ""))

(defun leff-mod-risk--tx-tags (tx)
  "Return combined `(KEY . VALUE)' tag alist for transaction TX."
  (let ((raw-tags (leff-mod-risk--tx-get tx 'leff-tx-tags :tags))
        (comment (leff-mod-risk--tx-comment tx)))
    (append (when (listp raw-tags) raw-tags)
            (when (and (stringp comment) (not (string-empty-p comment)))
              (condition-case nil
                  (leff-hledger-parse-tags comment)
                (error nil))))))

(defun leff-mod-risk--tx-postings (tx)
  "Return list of postings inside transaction TX."
  (or (leff-mod-risk--tx-get tx 'leff-tx-postings :postings) nil))

(defun leff-mod-risk--posting-account (p)
  "Return account name string of posting P."
  (cond
   ((leff-posting-p p) (or (leff-posting-account p) ""))
   ((and (listp p) (keywordp (car p))) (or (plist-get p :account) ""))
   (t "")))

(defun leff-mod-risk--posting-amount (p)
  "Return exact `leff-math' amount of posting P."
  (let ((raw (cond
              ((leff-posting-p p) (leff-posting-amount p))
              ((and (listp p) (keywordp (car p))) (plist-get p :amount))
              (t nil))))
    (leff-mod-risk--to-math raw)))

(defun leff-mod-risk--posting-commodity (p)
  "Return commodity string of posting P."
  (cond
   ((leff-posting-p p) (or (leff-posting-commodity p) ""))
   ((and (listp p) (keywordp (car p))) (or (plist-get p :commodity) ""))
   (t "")))

(defun leff-mod-risk--posting-comment (p)
  "Return comment string of posting P."
  (cond
   ((leff-posting-p p) (or (leff-posting-comment p) ""))
   ((and (listp p) (keywordp (car p))) (or (plist-get p :comment) ""))
   (t "")))

(defun leff-mod-risk--posting-tags (p)
  "Return combined `(KEY . VALUE)' tag alist for posting P."
  (let ((raw (cond
              ((leff-posting-p p) (leff-posting-tags p))
              ((and (listp p) (keywordp (car p))) (plist-get p :tags))
              (t nil)))
        (comment (leff-mod-risk--posting-comment p)))
    (append (when (listp raw) raw)
            (when (and (stringp comment) (not (string-empty-p comment)))
              (condition-case nil
                  (leff-hledger-parse-tags comment)
                (error nil))))))

(defun leff-mod-risk--tag-value (tags key)
  "Find case-insensitive tag KEY in TAGS alist and return its trimmed string value."
  (let ((target (downcase key))
        (found nil))
    (dolist (pair tags)
      (when (and (null found) (consp pair) (car pair))
        (let ((k (downcase (string-trim (format "%s" (car pair))))))
          (when (string= k target)
            (setq found (string-trim (format "%s" (or (cdr pair) ""))))))))
    found))

(defun leff-mod-risk--impulse-tag-p (tags)
  "Return non-nil if TAGS contain an affirmative `impulse:yes' marker."
  (let ((val (leff-mod-risk--tag-value tags "impulse")))
    (and val
         (member (downcase val) '("yes" "true" "1" "y" "да")))))

;; Org Deadline Reader (strictly through `leff-vault')

(defun leff-mod-risk--read-vault-org (logical-path)
  "Read Org file LOGICAL-PATH strictly via `leff-mod-calendar' or `leff-vault'."
  (condition-case nil
      (cond
       ((fboundp 'leff-mod-calendar-read-org)
        (or (leff-mod-calendar-read-org logical-path) ""))
       ((leff-vault-exists-p logical-path)
        (or (leff-vault-read-string logical-path) ""))
       (t ""))
    (error "")))

(defun leff-mod-risk--parse-org-deadlines (text source)
  "Parse active (non-DONE) Org entries with dates from TEXT.
Returns a list of plists `(:title STR :date (Y M D) :date-iso STR :kind SYM :source STR)'."
  (let ((items nil)
        (done-states '("DONE" "CANCELED" "CANCELLED" "CLOSED")))
    (when (and (stringp text) (not (string-empty-p text)))
      (with-temp-buffer
        (insert text)
        (goto-char (point-min))
        (let ((cur-title nil)
              (cur-done nil)
              (cur-has-date nil))
          (while (not (eobp))
            (let ((line (buffer-substring-no-properties
                         (line-beginning-position) (line-end-position))))
              (cond
               ;; Heading line
               ((string-match
                 "^\\*+[ \t]+\\(?:\\(TODO\\|NEXT\\|WAIT\\|WAITING\\|HOLD\\|DONE\\|CANCELED\\|CANCELLED\\|CLOSED\\)[ \t]+\\)?\\(?:\\[#[A-Za-z0-9]\\][ \t]+\\)?\\(.*\\)$"
                 line)
                (let* ((state (match-string 1 line))
                       (raw-title (string-trim (match-string 2 line)))
                       (clean-title (string-trim
                                     (replace-regexp-in-string
                                      "[ \t]+:[[:alnum:]_@#%:]+:[ \t]*$" "" raw-title))))
                  (setq cur-title (if (string-empty-p clean-title)
                                      (leff-t 'risk-untitled-deadline)
                                    clean-title)
                        cur-done (and state (member (upcase state) done-states))
                        cur-has-date nil)
                  ;; Check for an inline active timestamp on the heading itself
                  (when (and (not cur-done)
                             (string-match "<\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)[^>]*>"
                                           raw-title))
                    (let* ((iso (match-string 1 raw-title))
                           (dt (leff-time-parse-date iso t)))
                      (when dt
                        (setq cur-has-date t)
                        (push (list :title cur-title
                                    :date dt
                                    :date-iso iso
                                    :kind 'deadline
                                    :source source)
                              items))))))
               ;; Planning line (DEADLINE / SCHEDULED)
               ((and cur-title (not cur-done)
                     (string-match
                      "\\(DEADLINE\\|SCHEDULED\\):[ \t]*<\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)[^>]*>"
                      line))
                (let* ((kw (upcase (match-string 1 line)))
                       (iso (match-string 2 line))
                       (dt (leff-time-parse-date iso t)))
                  (when dt
                    (setq cur-has-date t)
                    (push (list :title cur-title
                                :date dt
                                :date-iso iso
                                :kind (if (string= kw "DEADLINE") 'deadline 'scheduled)
                                :source source)
                          items))))
               ;; Bare active timestamp in body under a heading if none recorded yet
               ((and cur-title (not cur-done) (not cur-has-date)
                     (string-match "<\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)[^>]*>"
                                   line))
                (let* ((iso (match-string 1 line))
                       (dt (leff-time-parse-date iso t)))
                  (when dt
                    (setq cur-has-date t)
                    (push (list :title cur-title
                                :date dt
                                :date-iso iso
                                :kind 'timestamp
                                :source source)
                          items))))))
            (forward-line 1)))))
    (nreverse items)))

(defun leff-mod-risk--load-deadlines ()
  "Load active deadlines from vault Org files (`deadlines.org' and `tasks.org')."
  (let* ((deadlines-path (if (boundp 'leff-mod-calendar-deadlines-path)
                             leff-mod-calendar-deadlines-path
                           "org/deadlines.org"))
         (tasks-path (if (boundp 'leff-mod-calendar-tasks-path)
                         leff-mod-calendar-tasks-path
                       "org/tasks.org"))
         (d-items (leff-mod-risk--parse-org-deadlines
                   (leff-mod-risk--read-vault-org deadlines-path) deadlines-path))
         (t-items (leff-mod-risk--parse-org-deadlines
                   (leff-mod-risk--read-vault-org tasks-path) tasks-path)))
    ;; Keep all items from deadlines.org, and explicit DEADLINE entries from tasks.org
    (let ((combined (append d-items
                            (seq-filter (lambda (it)
                                          (eq (plist-get it :kind) 'deadline))
                                        t-items))))
      (sort combined
            (lambda (a b)
              (< (leff-time-compare (plist-get a :date) (plist-get b :date)) 0))))))

(defun leff-mod-risk--nonworking-streak-length (date)
  "Return length of the consecutive non-working day cluster touching DATE.
Checks DATE itself and adjacent days (DATE-1 and DATE+1) so a workday
deadline immediately after or before a long holiday cluster is detected."
  (let ((probe (cond
                ((not (leff-time-workday-p date)) date)
                ((not (leff-time-workday-p (leff-time-add-days date -1)))
                 (leff-time-add-days date -1))
                ((not (leff-time-workday-p (leff-time-add-days date 1)))
                 (leff-time-add-days date 1))
                (t nil))))
    (if (null probe)
        0
      (let ((start probe)
            (end probe)
            (guard 0))
        (while (and (< guard 30)
                    (not (leff-time-workday-p (leff-time-add-days start -1))))
          (setq start (leff-time-add-days start -1)
                guard (1+ guard)))
        (setq guard 0)
        (while (and (< guard 30)
                    (not (leff-time-workday-p (leff-time-add-days end 1))))
          (setq end (leff-time-add-days end 1)
                guard (1+ guard)))
        (1+ (leff-time-days-between start end))))))

;; Counterparty Report Flag Inspector

(defun leff-mod-risk--classify-flag-symbol (val)
  "Classify status/flag VAL into `red', `yellow', or nil."
  (when val
    (let ((s (downcase (if (symbolp val) (symbol-name val) (format "%s" val)))))
      (cond
       ((member s '("red" "high" "error" "danger" "critical" "bad" "alert")) 'red)
       ((member s '("yellow" "amber" "medium" "warn" "warning" "caution")) 'yellow)
       (t nil)))))

(defun leff-mod-risk--extract-report-flags (analysis)
  "Extract red and yellow ratio flags from `leff-mod-reports-analyze' ANALYSIS.
Returns a plist `(:red LIST :yellow LIST)'."
  (let ((red nil)
        (yellow nil)
        (entries
         (cond
          ((null analysis) nil)
          ((and (listp analysis) (keywordp (car analysis)))
           (or (plist-get analysis :ratios)
               (plist-get analysis :metrics)
               (plist-get analysis :indicators)
               (plist-get analysis :flags)
               (plist-get analysis :items)))
          ((listp analysis) analysis)
          (t nil))))
    (dolist (item entries)
      (when (and (listp item) (keywordp (car item)))
        (let* ((flag (or (leff-mod-risk--classify-flag-symbol (plist-get item :flag))
                         (leff-mod-risk--classify-flag-symbol (plist-get item :status))
                         (leff-mod-risk--classify-flag-symbol (plist-get item :level))
                         (leff-mod-risk--classify-flag-symbol (plist-get item :severity))
                         (leff-mod-risk--classify-flag-symbol (plist-get item :rating))))
               (label (or (plist-get item :label)
                          (plist-get item :name)
                          (let ((id (plist-get item :id)))
                            (when id (format "%s" id)))
                          "metric"))
               (val (plist-get item :value))
               (desc (if val
                         (format "%s=%s" label
                                 (if (or (leff-math-number-p val) (integerp val))
                                     (leff-math-format val 2 "" ".")
                                   (format "%s" val)))
                       (format "%s" label))))
          (cond
           ((eq flag 'red) (push desc red))
           ((eq flag 'yellow) (push desc yellow))))))
    ;; Also check top-level flag lists if present on an analysis plist
    (when (and (listp analysis) (keywordp (car analysis)))
      (let ((top-red (plist-get analysis :red-flags))
            (top-yellow (plist-get analysis :yellow-flags)))
        (when (listp top-red)
          (dolist (r top-red)
            (push (format "%s" r) red)))
        (when (listp top-yellow)
          (dolist (y top-yellow)
            (push (format "%s" y) yellow)))))
    (list :red (nreverse red) :yellow (nreverse yellow))))

(defun leff-mod-risk--latest-cp-report (cp)
  "Return the most recent report plist from counterparty CP, or nil."
  (let ((reports (plist-get cp :reports)))
    (when (and (listp reports) reports)
      (car (sort (copy-sequence reports)
                 (lambda (a b)
                   (string> (format "%s" (or (plist-get a :period) ""))
                            (format "%s" (or (plist-get b :period) "")))))))))

(defun leff-mod-risk--collect-counterparty-analyses ()
  "Load and analyze counterparties from `leff-mod-reports' when available."
  (when (and (fboundp 'leff-mod-reports-load-counterparties)
             (fboundp 'leff-mod-reports-analyze))
    (condition-case nil
        (let ((cps (leff-mod-reports-load-counterparties))
              (results nil))
          (dolist (cp cps)
            (let* ((name (or (plist-get cp :name)
                             (plist-get cp :id)
                             (leff-t 'risk-untitled-counterparty)))
                   (latest (leff-mod-risk--latest-cp-report cp)))
              (when latest
                (let* ((analysis (leff-mod-reports-analyze latest))
                       (flags (leff-mod-risk--extract-report-flags analysis)))
                  (push (list :id (plist-get cp :id)
                              :name name
                              :period (or (plist-get latest :period) "")
                              :red (plist-get flags :red)
                              :yellow (plist-get flags :yellow))
                        results)))))
          (nreverse results))
      (error nil))))

;; ============================================================================
;; Evaluation Context Builder (Metrics Engine)
;; ============================================================================

(defun leff-mod-risk--resolve-budget-limit (period-days)
  "Resolve effective budget limit scaled to PERIOD-DAYS via `leff-math', or nil."
  (let* ((raw (or leff-risk-monthly-budget-limit
                  (leff-ui-get-setting :budget-limit nil)
                  (leff-ui-get-setting :monthly-budget nil)))
         (monthly (when raw
                    (let ((m (leff-mod-risk--to-math raw)))
                      (when (leff-math-pos-p m) m)))))
    (when monthly
      (if (and (integerp period-days) (> period-days 0) (/= period-days 30))
          ;; Scale monthly limit proportionally to period length (month = 30 days)
          (leff-math-div (leff-math-mul monthly period-days) 30 monthly)
        monthly))))

(defun leff-risk-build-context (&optional period ref-date)
  "Gather live metrics and facts for PERIOD around REF-DATE.
All data is computed on the fly from `leff-hledger-writer', `leff-time',
`leff-vault', and `leff-mod-reports' without touching disk caches for risk."
  (let* ((eff-period (or period leff-mod-risk--current-period leff-risk-default-period))
         (eff-ref (cond
                   ((leff-time-date-list-p ref-date) ref-date)
                   ((stringp ref-date) (or (leff-time-parse-date ref-date t)
                                           (leff-time-today)))
                   (t (or leff-mod-risk--current-ref-date (leff-time-today)))))
         (ref-iso (leff-time-format-date eff-ref))
         (bounds (leff-time-period-bounds eff-period eff-ref))
         (start-date (car bounds))
         (end-date (cdr bounds))
         (start-iso (leff-time-format-date start-date))
         (end-iso (leff-time-format-date end-date))
         (period-days (max 1 (1+ (leff-time-days-between start-date end-date))))
         (elapsed-days (max 1 (min period-days
                                   (1+ (leff-time-days-between start-date eff-ref)))))
         (period-data (condition-case nil
                          (leff-hledger-load-period eff-period eff-ref)
                        (error nil)))
         (txs (or (plist-get period-data :transactions) nil))
         (period-changes (leff-mod-risk--normalize-balances
                          (plist-get period-data :period-changes)))
         (closing-balances
          (leff-mod-risk--normalize-balances
           (or (plist-get period-data :closing-balances)
               (condition-case nil
                   (leff-hledger-balances-as-of end-iso)
                 (error nil)))))
         (price-cache (make-hash-table :test 'equal))
         (currency (leff-mod-risk--infer-currency closing-balances txs))
         ;; Aggregate balance sheet & cashflow totals via `leff-math'
         (raw-income-change (leff-mod-risk--sum-balances
                             period-changes leff-risk-income-prefixes
                             currency price-cache))
         (raw-expense-change (leff-mod-risk--sum-balances
                              period-changes leff-risk-expense-prefixes
                              currency price-cache))
         (income-total (leff-math-max 0 (leff-math-neg raw-income-change)))
         (expense-total (leff-math-max 0 raw-expense-change))
         (net-cashflow (leff-math-sub income-total expense-total))
         (assets-total (leff-math-max
                        0
                        (leff-mod-risk--sum-balances
                         closing-balances leff-risk-asset-prefixes
                         currency price-cache)))
         (liquid-assets-total (leff-math-max
                               0
                               (leff-mod-risk--sum-balances
                                closing-balances leff-risk-liquid-asset-prefixes
                                currency price-cache)))
         (raw-liab-bal (leff-mod-risk--sum-balances
                        closing-balances leff-risk-liability-prefixes
                        currency price-cache))
         (liabilities-total (leff-math-max 0 (leff-math-neg raw-liab-bal)))
         (monthly-expense-est (if (leff-math-pos-p expense-total)
                                  (leff-math-div (leff-math-mul expense-total 30)
                                                 period-days 0)
                                0))
         (budget-limit (leff-mod-risk--resolve-budget-limit period-days))
         ;; Transaction-level behavioral & client concentration metrics
         (expense-items nil)
         (impulse-total 0)
         (impulse-count 0)
         (client-ht (make-hash-table :test 'equal)))
    ;; Inspect individual transactions for behavioral and client signals
    (dolist (tx txs)
      (let* ((tx-date (leff-mod-risk--tx-date tx))
             (tx-desc (leff-mod-risk--tx-description tx))
             (tx-tags (leff-mod-risk--tx-tags tx))
             (tx-impulse (leff-mod-risk--impulse-tag-p tx-tags))
             (tx-client (leff-mod-risk--tag-value tx-tags "client"))
             (tx-exp-amt 0)
             (tx-exp-impulse nil))
        (dolist (p (leff-mod-risk--tx-postings tx))
          (let* ((acc (leff-mod-risk--posting-account p))
                 (amt (leff-mod-risk--convert-amount
                       (leff-mod-risk--posting-amount p)
                       (leff-mod-risk--posting-commodity p)
                       currency price-cache))
                 (p-tags (leff-mod-risk--posting-tags p)))
            ;; Expense posting
            (when (and (leff-mod-risk--account-matches-prefixes-p
                        acc leff-risk-expense-prefixes)
                       (leff-math-pos-p amt))
              (setq tx-exp-amt (leff-math-add tx-exp-amt amt))
              (when (or tx-impulse (leff-mod-risk--impulse-tag-p p-tags))
                (setq tx-exp-impulse t)))
            ;; Income posting with `; client:' tag
            (when (and (leff-mod-risk--account-matches-prefixes-p
                        acc leff-risk-income-prefixes)
                       (leff-math-neg-p amt))
              (let ((cl-name (or (leff-mod-risk--tag-value p-tags "client")
                                 tx-client)))
                (when (and cl-name (not (string-empty-p cl-name)))
                  (let ((earned (leff-math-neg amt)))
                    (puthash cl-name
                             (leff-math-add (gethash cl-name client-ht 0) earned)
                             client-ht)))))))
        (when (leff-math-pos-p tx-exp-amt)
          (push (list :date tx-date
                      :description (if (string-empty-p tx-desc)
                                       (leff-t 'risk-untitled-expense)
                                     tx-desc)
                      :amount tx-exp-amt
                      :impulse-p tx-exp-impulse)
                expense-items)
          (when tx-exp-impulse
            (setq impulse-total (leff-math-add impulse-total tx-exp-amt)
                  impulse-count (1+ impulse-count))))))
    ;; Build sorted client revenue alist
    (let ((income-by-client nil))
      (maphash (lambda (k v)
                 (push (cons k v) income-by-client))
               client-ht)
      (setq income-by-client
            (sort income-by-client
                  (lambda (a b)
                    (> (leff-math-cmp (cdr a) (cdr b)) 0))))
      (list :period eff-period
            :ref-date eff-ref
            :ref-date-iso ref-iso
            :start-date start-date
            :end-date end-date
            :start-iso start-iso
            :end-iso end-iso
            :period-days period-days
            :elapsed-days elapsed-days
            :currency currency
            :income-total income-total
            :expense-total expense-total
            :net-cashflow net-cashflow
            :assets-total assets-total
            :liquid-assets-total liquid-assets-total
            :liabilities-total liabilities-total
            :monthly-expense-est monthly-expense-est
            :budget-limit budget-limit
            :expense-items (nreverse expense-items)
            :impulse-total impulse-total
            :impulse-count impulse-count
            :income-by-client income-by-client
            :deadlines (leff-mod-risk--load-deadlines)
            :counterparty-analyses (leff-mod-risk--collect-counterparty-analyses)))))

;; ============================================================================
;; Built-in Rules: 1. Time Bucket
;; ============================================================================

(defun leff-mod-risk--eval-time-deadlines (ctx)
  "Evaluate overdue and imminent (< 3 working days) deadlines in CTX."
  (let* ((ref-date (plist-get ctx :ref-date))
         (deadlines (plist-get ctx :deadlines))
         (warn-wd (max 1 leff-risk-deadline-warn-workdays))
         (overdue nil)
         (urgent nil))
    (dolist (item deadlines)
      (let* ((d (plist-get item :date))
             (cal-diff (leff-time-days-between ref-date d)))
        (cond
         ((< cal-diff 0)
          (push (list :title (plist-get item :title)
                      :date-iso (plist-get item :date-iso)
                      :overdue-days (- cal-diff)
                      :workdays 0)
                overdue))
         (t
          (let ((wd (if (= cal-diff 0)
                        0
                      (leff-time-workdays-between ref-date d))))
            (when (< wd warn-wd)
              (push (list :title (plist-get item :title)
                          :date-iso (plist-get item :date-iso)
                          :overdue-days 0
                          :workdays wd)
                    urgent)))))))
    (setq overdue (nreverse overdue)
          urgent (nreverse urgent))
    (let* ((overdue-cnt (length overdue))
           (urgent-cnt (length urgent))
           (score
            (cond
             ((> overdue-cnt 0)
              (leff-mod-risk--clamp-score (+ 75 (* (1- overdue-cnt) 10) (* urgent-cnt 5))))
             ((> urgent-cnt 0)
              (let ((min-wd (apply #'min (mapcar (lambda (x) (plist-get x :workdays))
                                                 urgent))))
                (leff-mod-risk--clamp-score
                 (+ (cond
                     ((<= min-wd 0) 70)
                     ((= min-wd 1) 55)
                     (t 40))
                    (* (1- urgent-cnt) 8)))))
             (t 0)))
           (primary (or (car overdue) (car urgent))))
      (list :score score
            :level (leff-risk-score-level score)
            :facts (list :overdue-count overdue-cnt
                         :urgent-count urgent-cnt
                         :warn-workdays warn-wd
                         :primary primary
                         :overdue overdue
                         :urgent urgent)))))

(defun leff-mod-risk--explain-time-deadlines (res _ctx)
  "Build explanation paragraph for `time-urgent-deadlines' from RES."
  (let* ((facts (plist-get res :facts))
         (overdue-cnt (plist-get facts :overdue-count))
         (urgent-cnt (plist-get facts :urgent-count))
         (warn-wd (plist-get facts :warn-workdays))
         (primary (plist-get facts :primary)))
    (cond
     ((> overdue-cnt 0)
      (leff-t 'risk-explain-time-overdue
              (leff-mod-risk--fmt-int overdue-cnt)
              (leff-mod-risk--fmt-int urgent-cnt)
              (leff-mod-risk--fmt-int warn-wd)
              (plist-get primary :title)
              (plist-get primary :date-iso)
              (leff-mod-risk--fmt-int (plist-get primary :overdue-days))))
     ((> urgent-cnt 0)
      (leff-t 'risk-explain-time-urgent
              (leff-mod-risk--fmt-int urgent-cnt)
              (leff-mod-risk--fmt-int warn-wd)
              (plist-get primary :title)
              (plist-get primary :date-iso)
              (leff-mod-risk--fmt-int (plist-get primary :workdays))))
     (t
      (leff-t 'risk-explain-time-ok (leff-mod-risk--fmt-int warn-wd))))))

(defun leff-mod-risk--eval-time-holiday-collision (ctx)
  "Evaluate upcoming deadlines colliding with non-working days or holiday streaks."
  (let* ((ref-date (plist-get ctx :ref-date))
         (deadlines (plist-get ctx :deadlines))
         (horizon (max 1 leff-risk-holiday-lookahead-days))
         (min-streak (max 2 leff-risk-holiday-streak-days))
         (collisions nil))
    (dolist (item deadlines)
      (let* ((d (plist-get item :date))
             (diff (leff-time-days-between ref-date d)))
        (when (and (>= diff 0) (<= diff horizon))
          (let* ((status (leff-time-day-status d))
                 (non-work (not (leff-time-workday-p d)))
                 (streak (leff-mod-risk--nonworking-streak-length d)))
            (when (or non-work (>= streak min-streak))
              (let ((prev-wd (leff-time-format-date
                              (leff-time-shift-deadline d 'prev)))
                    (next-wd (leff-time-format-date
                              (leff-time-shift-deadline d 'next))))
                (push (list :title (plist-get item :title)
                            :date-iso (plist-get item :date-iso)
                            :status status
                            :non-work non-work
                            :streak streak
                            :prev-workday prev-wd
                            :next-workday next-wd)
                      collisions)))))))
    (setq collisions (nreverse collisions))
    (let* ((cnt (length collisions))
           (max-streak (if collisions
                           (apply #'max (mapcar (lambda (c) (plist-get c :streak))
                                                collisions))
                         0))
           (has-direct-hit (seq-some (lambda (c) (plist-get c :non-work)) collisions))
           (score (cond
                   ((= cnt 0) 0)
                   ((and has-direct-hit (>= max-streak min-streak))
                    (leff-mod-risk--clamp-score (+ 65 (* (1- cnt) 10))))
                   (has-direct-hit
                    (leff-mod-risk--clamp-score (+ 45 (* (1- cnt) 10))))
                   (t
                    (leff-mod-risk--clamp-score (+ 35 (* (1- cnt) 8)))))))
      (list :score score
            :level (leff-risk-score-level score)
            :facts (list :count cnt
                         :min-streak min-streak
                         :max-streak max-streak
                         :collisions collisions)))))

(defun leff-mod-risk--explain-time-holiday-collision (res _ctx)
  "Build explanation paragraph for `time-holiday-collision' from RES."
  (let* ((facts (plist-get res :facts))
         (cnt (plist-get facts :count))
         (collisions (plist-get facts :collisions))
         (first-hit (car collisions)))
    (if (> cnt 0)
        (leff-t 'risk-explain-time-holiday
                (leff-mod-risk--fmt-int cnt)
                (leff-mod-risk--fmt-int (max (plist-get facts :min-streak)
                                             (plist-get first-hit :streak)))
                (plist-get first-hit :title)
                (plist-get first-hit :date-iso)
                (leff-time-status-label (plist-get first-hit :status))
                (plist-get first-hit :prev-workday)
                (plist-get first-hit :next-workday))
      (leff-t 'risk-explain-time-holiday-ok))))

;; ============================================================================
;; Built-in Rules: 2. Money Bucket
;; ============================================================================

(defun leff-mod-risk--eval-money-cashflow (ctx)
  "Evaluate cashflow deficit and gap risk for the selected period."
  (let* ((inc (plist-get ctx :income-total))
         (exp (plist-get ctx :expense-total))
         (net (plist-get ctx :net-cashflow))
         (liq (plist-get ctx :liquid-assets-total))
         (has-inc (leff-math-pos-p inc))
         (has-exp (leff-math-pos-p exp))
         (ratio (if has-inc (leff-math-percent exp inc 0) 0))
         (deficit (if (leff-math-neg-p net) (leff-math-neg net) 0))
         (mode 'ok)
         (score 0))
    (cond
     ((and (not has-inc) has-exp)
      (setq mode 'no-income
            score (if (leff-math-cmp liq exp)
                      (if (< (leff-math-cmp liq exp) 0) 85 55)
                    55)))
     ((and has-inc (leff-math-pos-p deficit))
      (setq mode 'deficit)
      (let* ((base (leff-mod-risk--scale-linear ratio 100 160 68 95))
             (gap-penalty (if (< (leff-math-cmp liq deficit) 0) 15 0)))
        (setq score (leff-mod-risk--clamp-score (+ base gap-penalty)))))
     ((and has-inc (>= (leff-math-cmp ratio 85) 0))
      (setq mode 'tight
            score (leff-mod-risk--scale-linear ratio 85 100 35 64)))
     (t
      (setq mode 'ok score 0)))
    (list :score score
          :level (leff-risk-score-level score)
          :facts (list :mode mode
                       :income inc
                       :expense exp
                       :net net
                       :deficit deficit
                       :ratio ratio
                       :liquid liq))))

(defun leff-mod-risk--explain-money-cashflow (res ctx)
  "Build explanation paragraph for `money-cashflow-gap' from RES and CTX."
  (let* ((facts (plist-get res :facts))
         (cur (plist-get ctx :currency))
         (mode (plist-get facts :mode))
         (inc (leff-mod-risk--fmt-money (plist-get facts :income) cur))
         (exp (leff-mod-risk--fmt-money (plist-get facts :expense) cur))
         (net (leff-mod-risk--fmt-money (plist-get facts :net) cur))
         (def (leff-mod-risk--fmt-money (plist-get facts :deficit) cur))
         (liq (leff-mod-risk--fmt-money (plist-get facts :liquid) cur))
         (rat (leff-mod-risk--fmt-pct (plist-get facts :ratio) 1)))
    (cond
     ((eq mode 'deficit)
      (leff-t 'risk-explain-money-deficit exp inc def rat liq))
     ((eq mode 'tight)
      (leff-t 'risk-explain-money-tight exp rat inc net liq))
     ((eq mode 'no-income)
      (leff-t 'risk-explain-money-no-income exp liq))
     (t
      (leff-t 'risk-explain-money-ok inc exp net)))))

(defun leff-mod-risk--eval-money-budget (ctx)
  "Evaluate budget limit utilization and projected spend pace."
  (let* ((limit (plist-get ctx :budget-limit))
         (exp (plist-get ctx :expense-total))
         (period-days (plist-get ctx :period-days))
         (elapsed-days (plist-get ctx :elapsed-days))
         (warn-pct (max 1 leff-risk-budget-warn-percent)))
    (if (or (null limit) (not (leff-math-pos-p limit)))
        (list :score 0
              :level 'low
              :facts (list :configured nil))
      (let* ((util-pct (leff-math-percent exp limit 0))
             (remaining (leff-math-sub limit exp))
             (overspend (if (leff-math-neg-p remaining) (leff-math-neg remaining) 0))
             (projected (leff-math-div (leff-math-mul exp period-days)
                                       (max 1 elapsed-days) exp))
             (proj-pct (leff-math-percent projected limit 0))
             (score
              (cond
               ((>= (leff-math-cmp util-pct 100) 0)
                (leff-mod-risk--scale-linear util-pct 100 150 75 100))
               ((>= (leff-math-cmp util-pct warn-pct) 0)
                (leff-mod-risk--scale-linear util-pct warn-pct 100 45 74))
               ((and (> elapsed-days 2)
                     (>= (leff-math-cmp proj-pct 105) 0))
                (leff-mod-risk--scale-linear proj-pct 105 160 35 65))
               (t 0))))
        (list :score score
              :level (leff-risk-score-level score)
              :facts (list :configured t
                           :expense exp
                           :limit limit
                           :util-pct util-pct
                           :remaining remaining
                           :overspend overspend
                           :projected projected
                           :proj-pct proj-pct))))))

(defun leff-mod-risk--explain-money-budget (res ctx)
  "Build explanation paragraph for `money-budget-load' from RES and CTX."
  (let* ((facts (plist-get res :facts))
         (cur (plist-get ctx :currency)))
    (if (not (plist-get facts :configured))
        (leff-t 'risk-explain-money-budget-unset)
      (let ((exp (leff-mod-risk--fmt-money (plist-get facts :expense) cur))
            (lim (leff-mod-risk--fmt-money (plist-get facts :limit) cur))
            (rem (leff-mod-risk--fmt-money (plist-get facts :remaining) cur))
            (over (leff-mod-risk--fmt-money (plist-get facts :overspend) cur))
            (proj (leff-mod-risk--fmt-money (plist-get facts :projected) cur))
            (pct (leff-mod-risk--fmt-pct (plist-get facts :util-pct) 1)))
        (cond
         ((leff-math-pos-p (plist-get facts :overspend))
          (leff-t 'risk-explain-money-budget-over exp lim over pct proj))
         ((> (plist-get res :score) 0)
          (leff-t 'risk-explain-money-budget-warn exp pct lim rem proj))
         (t
          (leff-t 'risk-explain-money-budget-ok exp pct lim)))))))

(defun leff-mod-risk--eval-money-liquidity (ctx)
  "Evaluate liquid reserve coverage in months of estimated expenses."
  (let* ((liq (plist-get ctx :liquid-assets-total))
         (monthly-exp (plist-get ctx :monthly-expense-est))
         (target (max 1 leff-risk-liquidity-target-months)))
    (if (not (leff-math-pos-p monthly-exp))
        (list :score 0
              :level 'low
              :facts (list :has-data nil :liquid liq :monthly-exp monthly-exp :target target))
      (let* ((months (leff-math-div liq monthly-exp 0))
             (score
              (cond
               ((<= (leff-math-cmp months 0) 0) 90)
               ((< (leff-math-cmp months 1) 0)
                (leff-mod-risk--scale-linear (leff-math-sub 1 months) 0 1 68 90))
               ((< (leff-math-cmp months target) 0)
                (leff-mod-risk--scale-linear (leff-math-sub target months)
                                             0 (max 1 (1- target)) 32 67))
               (t 0))))
        (list :score score
              :level (leff-risk-score-level score)
              :facts (list :has-data t
                           :liquid liq
                           :monthly-exp monthly-exp
                           :months months
                           :target target))))))

(defun leff-mod-risk--explain-money-liquidity (res ctx)
  "Build explanation paragraph for `money-liquidity-cushion' from RES and CTX."
  (let* ((facts (plist-get res :facts))
         (cur (plist-get ctx :currency)))
    (if (not (plist-get facts :has-data))
        (leff-t 'risk-explain-money-liquidity-nodata)
      (let ((liq (leff-mod-risk--fmt-money (plist-get facts :liquid) cur))
            (mexp (leff-mod-risk--fmt-money (plist-get facts :monthly-exp) cur))
            (mos (leff-math-format (plist-get facts :months) 1 "" "."))
            (tgt (leff-mod-risk--fmt-int (plist-get facts :target))))
        (if (> (plist-get res :score) 0)
            (leff-t 'risk-explain-money-liquidity-low liq mos mexp tgt)
          (leff-t 'risk-explain-money-liquidity-ok liq mos mexp tgt))))))

;; ============================================================================
;; Built-in Rules: 3. Debt Bucket
;; ============================================================================

(defun leff-mod-risk--eval-debt-to-assets (ctx)
  "Evaluate liabilities-to-assets leverage ratio."
  (let* ((liab (plist-get ctx :liabilities-total))
         (assets (plist-get ctx :assets-total))
         (net-worth (leff-math-sub assets liab))
         (warn-pct (max 1 leff-risk-debt-to-assets-warn-percent))
         (high-pct (max (1+ warn-pct) leff-risk-debt-to-assets-high-percent)))
    (cond
     ((not (leff-math-pos-p liab))
      (list :score 0
            :level 'low
            :facts (list :insolvent nil :liab 0 :assets assets :net-worth net-worth
                         :ratio 0 :warn-pct warn-pct)))
     ((or (not (leff-math-pos-p assets))
          (leff-math-neg-p net-worth))
      (list :score 95
            :level 'high
            :facts (list :insolvent t :liab liab :assets assets :net-worth net-worth
                         :ratio (if (leff-math-pos-p assets)
                                    (leff-math-percent liab assets 100)
                                  100)
                         :warn-pct warn-pct)))
     (t
      (let* ((ratio (leff-math-percent liab assets 0))
             (score
              (cond
               ((>= (leff-math-cmp ratio high-pct) 0)
                (leff-mod-risk--scale-linear ratio high-pct 100 70 95))
               ((>= (leff-math-cmp ratio warn-pct) 0)
                (leff-mod-risk--scale-linear ratio warn-pct high-pct 35 69))
               (t 0))))
        (list :score score
              :level (leff-risk-score-level score)
              :facts (list :insolvent nil
                           :liab liab
                           :assets assets
                           :net-worth net-worth
                           :ratio ratio
                           :warn-pct warn-pct)))))))

(defun leff-mod-risk--explain-debt-to-assets (res ctx)
  "Build explanation paragraph for `debt-to-assets' from RES and CTX."
  (let* ((facts (plist-get res :facts))
         (cur (plist-get ctx :currency))
         (liab (leff-mod-risk--fmt-money (plist-get facts :liab) cur))
         (assets (leff-mod-risk--fmt-money (plist-get facts :assets) cur))
         (nw (leff-mod-risk--fmt-money (plist-get facts :net-worth) cur))
         (ratio (leff-mod-risk--fmt-pct (plist-get facts :ratio) 1))
         (warn (leff-mod-risk--fmt-int (plist-get facts :warn-pct))))
    (cond
     ((plist-get facts :insolvent)
      (leff-t 'risk-explain-debt-assets-insolvent liab assets nw))
     ((> (plist-get res :score) 0)
      (leff-t 'risk-explain-debt-assets-warn liab ratio assets nw warn))
     (t
      (leff-t 'risk-explain-debt-assets-ok liab ratio assets)))))

(defun leff-mod-risk--eval-debt-to-income (ctx)
  "Evaluate liabilities relative to period income."
  (let* ((liab (plist-get ctx :liabilities-total))
         (inc (plist-get ctx :income-total))
         (warn-pct (max 1 leff-risk-debt-to-income-warn-percent))
         (high-pct (max (1+ warn-pct) leff-risk-debt-to-income-high-percent)))
    (cond
     ((not (leff-math-pos-p liab))
      (list :score 0
            :level 'low
            :facts (list :no-income nil :liab 0 :income inc :ratio 0 :warn-pct warn-pct)))
     ((not (leff-math-pos-p inc))
      (list :score 80
            :level 'high
            :facts (list :no-income t :liab liab :income 0 :ratio 0 :warn-pct warn-pct)))
     (t
      (let* ((ratio (leff-math-percent liab inc 0))
             (score
              (cond
               ((>= (leff-math-cmp ratio high-pct) 0)
                (leff-mod-risk--scale-linear ratio high-pct (* high-pct 3) 70 95))
               ((>= (leff-math-cmp ratio warn-pct) 0)
                (leff-mod-risk--scale-linear ratio warn-pct high-pct 35 69))
               (t 0))))
        (list :score score
              :level (leff-risk-score-level score)
              :facts (list :no-income nil
                           :liab liab
                           :income inc
                           :ratio ratio
                           :warn-pct warn-pct)))))))

(defun leff-mod-risk--explain-debt-to-income (res ctx)
  "Build explanation paragraph for `debt-to-income' from RES and CTX."
  (let* ((facts (plist-get res :facts))
         (cur (plist-get ctx :currency))
         (liab (leff-mod-risk--fmt-money (plist-get facts :liab) cur))
         (inc (leff-mod-risk--fmt-money (plist-get facts :income) cur))
         (ratio (leff-mod-risk--fmt-pct (plist-get facts :ratio) 1))
         (warn (leff-mod-risk--fmt-int (plist-get facts :warn-pct))))
    (cond
     ((plist-get facts :no-income)
      (leff-t 'risk-explain-debt-income-no-inc liab inc))
     ((> (plist-get res :score) 0)
      (leff-t 'risk-explain-debt-income-warn liab ratio inc warn))
     (t
      (leff-t 'risk-explain-debt-income-ok liab ratio inc)))))

;; ============================================================================
;; Built-in Rules: 4. Behavior Bucket
;; ============================================================================

(defun leff-mod-risk--eval-behavior-impulse (ctx)
  "Evaluate total and share of expenses tagged `; impulse:yes'."
  (let* ((imp-total (plist-get ctx :impulse-total))
         (imp-cnt (plist-get ctx :impulse-count))
         (exp-total (plist-get ctx :expense-total))
         (warn-pct (max 1 leff-risk-impulse-warn-percent))
         (high-pct (max (1+ warn-pct) leff-risk-impulse-high-percent))
         (share (if (leff-math-pos-p exp-total)
                    (leff-math-percent imp-total exp-total 0)
                  0))
         (score
          (cond
           ((or (= imp-cnt 0) (not (leff-math-pos-p imp-total))) 0)
           ((>= (leff-math-cmp share high-pct) 0)
            (leff-mod-risk--scale-linear share high-pct 60 70 95))
           ((>= (leff-math-cmp share warn-pct) 0)
            (leff-mod-risk--scale-linear share warn-pct high-pct 35 69))
           (t
            (leff-mod-risk--scale-linear share 1 warn-pct 12 30)))))
    (list :score score
          :level (leff-risk-score-level score)
          :facts (list :impulse-total imp-total
                       :impulse-count imp-cnt
                       :expense-total exp-total
                       :share share))))

(defun leff-mod-risk--explain-behavior-impulse (res ctx)
  "Build explanation paragraph for `behavior-impulse-spending' from RES and CTX."
  (let* ((facts (plist-get res :facts))
         (cur (plist-get ctx :currency))
         (imp (leff-mod-risk--fmt-money (plist-get facts :impulse-total) cur))
         (exp (leff-mod-risk--fmt-money (plist-get facts :expense-total) cur))
         (cnt (leff-mod-risk--fmt-int (plist-get facts :impulse-count)))
         (share (leff-mod-risk--fmt-pct (plist-get facts :share) 1)))
    (if (> (plist-get res :score) 0)
        (leff-t 'risk-explain-behavior-impulse-warn imp cnt share exp)
      (leff-t 'risk-explain-behavior-impulse-ok imp share))))

(defun leff-mod-risk--eval-behavior-outlier (ctx)
  "Evaluate anomalously large single expense relative to period average."
  (let* ((items (plist-get ctx :expense-items))
         (cnt (length items))
         (threshold (max 150 leff-risk-outlier-multiplier-percent)))
    (if (< cnt 3)
        (list :score 0
              :level 'low
              :facts (list :count cnt :avg 0 :outlier-count 0 :threshold threshold))
      (let* ((sum-amt (seq-reduce (lambda (acc it)
                                    (leff-math-add acc (plist-get it :amount)))
                                  items 0))
             (avg (leff-math-div sum-amt cnt 0))
             (largest nil)
             (outlier-cnt 0))
        (dolist (it items)
          (let* ((amt (plist-get it :amount))
                 (pct (if (leff-math-pos-p avg)
                          (leff-math-percent amt avg 0)
                        0)))
            (when (or (null largest)
                      (> (leff-math-cmp amt (plist-get largest :amount)) 0))
              (setq largest it))
            (when (>= (leff-math-cmp pct threshold) 0)
              (setq outlier-cnt (1+ outlier-cnt)))))
        (let* ((max-amt (if largest (plist-get largest :amount) 0))
               (ratio-pct (if (leff-math-pos-p avg)
                              (leff-math-percent max-amt avg 0)
                            0))
               (mult (if (leff-math-pos-p avg)
                         (leff-math-div max-amt avg 0)
                       0))
               (score (if (> outlier-cnt 0)
                          (leff-mod-risk--scale-linear ratio-pct threshold (* threshold 2) 40 90)
                        0)))
          (list :score score
                :level (leff-risk-score-level score)
                :facts (list :count cnt
                             :avg avg
                             :largest largest
                             :ratio-pct ratio-pct
                             :multiplier mult
                             :outlier-count outlier-cnt
                             :threshold threshold)))))))

(defun leff-mod-risk--explain-behavior-outlier (res ctx)
  "Build explanation paragraph for `behavior-spending-outlier' from RES and CTX."
  (let* ((facts (plist-get res :facts))
         (cur (plist-get ctx :currency))
         (avg (leff-mod-risk--fmt-money (plist-get facts :avg) cur))
         (cnt (leff-mod-risk--fmt-int (plist-get facts :count)))
         (largest (plist-get facts :largest)))
    (if (and (> (plist-get res :score) 0) largest)
        (leff-t 'risk-explain-behavior-outlier-warn
                (plist-get largest :description)
                (plist-get largest :date)
                (leff-mod-risk--fmt-money (plist-get largest :amount) cur)
                (leff-mod-risk--fmt-pct (plist-get facts :ratio-pct) 0)
                (leff-math-format (plist-get facts :multiplier) 1 "" ".")
                avg
                cnt
                (leff-mod-risk--fmt-int (plist-get facts :outlier-count))
                (leff-mod-risk--fmt-int (plist-get facts :threshold)))
      (leff-t 'risk-explain-behavior-outlier-ok avg cnt))))

;; ============================================================================
;; Built-in Rules: 5. Counterparty Bucket
;; ============================================================================

(defun leff-mod-risk--eval-counterparty-reports (ctx)
  "Evaluate red and yellow financial statement flags from `leff-mod-reports'."
  (let* ((analyses (plist-get ctx :counterparty-analyses))
         (total-cps (length analyses))
         (red-total 0)
         (yellow-total 0)
         (flagged nil))
    (dolist (a analyses)
      (let ((rc (length (plist-get a :red)))
            (yc (length (plist-get a :yellow))))
        (setq red-total (+ red-total rc)
              yellow-total (+ yellow-total yc))
        (when (or (> rc 0) (> yc 0))
          (push a flagged))))
    (setq flagged (nreverse flagged))
    (let ((score
           (cond
            ((> red-total 0)
             (leff-mod-risk--clamp-score
              (+ 70 (* (1- red-total) 10) (* yellow-total 4))))
            ((> yellow-total 0)
             (leff-mod-risk--clamp-score
              (min 65 (+ 35 (* (1- yellow-total) 10)))))
            (t 0))))
      (list :score score
            :level (leff-risk-score-level score)
            :facts (list :analyzed-count total-cps
                         :red-count red-total
                         :yellow-count yellow-total
                         :flagged flagged)))))

(defun leff-mod-risk--explain-counterparty-reports (res _ctx)
  "Build explanation paragraph for `counterparty-report-flags' from RES."
  (let* ((facts (plist-get res :facts))
         (analyzed (plist-get facts :analyzed-count))
         (red-cnt (plist-get facts :red-count))
         (yellow-cnt (plist-get facts :yellow-count))
         (flagged (plist-get facts :flagged)))
    (cond
     ((= analyzed 0)
      (leff-t 'risk-explain-cp-reports-nodata))
     ((or (> red-cnt 0) (> yellow-cnt 0))
      (let ((summary-str
             (mapconcat
              (lambda (cp)
                (let ((items (append (plist-get cp :red) (plist-get cp :yellow)))
                      (per (plist-get cp :period)))
                  (format "%s%s (%s)"
                          (plist-get cp :name)
                          (if (and (stringp per) (not (string-empty-p per)))
                              (format " [%s]" per)
                            "")
                          (mapconcat #'identity (seq-take items 3) ", "))))
              (seq-take flagged 3)
              "; ")))
        (leff-t 'risk-explain-cp-reports-warn
                (leff-mod-risk--fmt-int red-cnt)
                (leff-mod-risk--fmt-int yellow-cnt)
                (leff-mod-risk--fmt-int (length flagged))
                summary-str)))
     (t
      (leff-t 'risk-explain-cp-reports-ok (leff-mod-risk--fmt-int analyzed))))))

(defun leff-mod-risk--eval-counterparty-concentration (ctx)
  "Evaluate income concentration on a single counterparty tagged `; client:'."
  (let* ((clients (plist-get ctx :income-by-client))
         (client-cnt (length clients))
         (total-inc (plist-get ctx :income-total))
         (warn-pct (max 1 leff-risk-client-concentration-warn-percent))
         (high-pct (max (1+ warn-pct) leff-risk-client-concentration-high-percent)))
    (if (or (= client-cnt 0) (not (leff-math-pos-p total-inc)))
        (list :score 0
              :level 'low
              :facts (list :has-data nil :client-count 0 :total-income total-inc))
      (let* ((top (car clients))
             (top-name (car top))
             (top-amt (cdr top))
             (share (leff-math-percent top-amt total-inc 0))
             (score
              (cond
               ((>= (leff-math-cmp share high-pct) 0)
                (leff-mod-risk--scale-linear share high-pct 100 70 95))
               ((>= (leff-math-cmp share warn-pct) 0)
                (leff-mod-risk--scale-linear share warn-pct high-pct 35 69))
               (t 0))))
        (list :score score
              :level (leff-risk-score-level score)
              :facts (list :has-data t
                           :top-client top-name
                           :top-amount top-amt
                           :total-income total-inc
                           :share share
                           :client-count client-cnt))))))

(defun leff-mod-risk--explain-counterparty-concentration (res ctx)
  "Build explanation paragraph for `counterparty-income-concentration'."
  (let* ((facts (plist-get res :facts))
         (cur (plist-get ctx :currency)))
    (if (not (plist-get facts :has-data))
        (leff-t 'risk-explain-cp-conc-nodata)
      (let ((share (leff-mod-risk--fmt-pct (plist-get facts :share) 1))
            (cnt (leff-mod-risk--fmt-int (plist-get facts :client-count))))
        (if (> (plist-get res :score) 0)
            (leff-t 'risk-explain-cp-conc-warn
                    (plist-get facts :top-client)
                    (leff-mod-risk--fmt-money (plist-get facts :top-amount) cur)
                    (leff-mod-risk--fmt-money (plist-get facts :total-income) cur)
                    share
                    cnt)
          (leff-t 'risk-explain-cp-conc-ok share cnt))))))

;; ============================================================================
;; Register Built-in Starter Rules (All 5 Buckets, Internationally Neutral)
;; ============================================================================

(defun leff-mod-risk--register-default-rules ()
  "Register the built-in starter rule set across all five risk buckets."
  ;; 1. Time
  (leff-risk-register-rule
   (list :id 'time-urgent-deadlines
         :bucket 'time
         :title 'risk-rule-time-deadlines-title
         :eval-fn #'leff-mod-risk--eval-time-deadlines
         :explain-fn #'leff-mod-risk--explain-time-deadlines
         :law-refs '(("tax" . "filing deadline")
                     ("contract" . "late payment penalty"))))
  (leff-risk-register-rule
   (list :id 'time-holiday-collision
         :bucket 'time
         :title 'risk-rule-time-holiday-title
         :eval-fn #'leff-mod-risk--eval-time-holiday-collision
         :explain-fn #'leff-mod-risk--explain-time-holiday-collision
         :law-refs '(("calendar" . "non-working day")
                     (nil . "deadline extension"))))

  ;; 2. Money
  (leff-risk-register-rule
   (list :id 'money-cashflow-gap
         :bucket 'money
         :title 'risk-rule-money-cashflow-title
         :eval-fn #'leff-mod-risk--eval-money-cashflow
         :explain-fn #'leff-mod-risk--explain-money-cashflow
         :law-refs '(("finance" . "insolvency")
                     ("contract" . "payment deferment"))))
  (leff-risk-register-rule
   (list :id 'money-budget-load
         :bucket 'money
         :title 'risk-rule-money-budget-title
         :eval-fn #'leff-mod-risk--eval-money-budget
         :explain-fn #'leff-mod-risk--explain-money-budget
         :law-refs '((nil . "tax deduction")
                     ("finance" . "expense allowance"))))
  (leff-risk-register-rule
   (list :id 'money-liquidity-cushion
         :bucket 'money
         :title 'risk-rule-money-liquidity-title
         :eval-fn #'leff-mod-risk--eval-money-liquidity
         :explain-fn #'leff-mod-risk--explain-money-liquidity
         :law-refs '(("banking" . "deposit insurance")
                     ("finance" . "reserve fund"))))

  ;; 3. Debt
  (leff-risk-register-rule
   (list :id 'debt-to-assets
         :bucket 'debt
         :title 'risk-rule-debt-assets-title
         :eval-fn #'leff-mod-risk--eval-debt-to-assets
         :explain-fn #'leff-mod-risk--explain-debt-to-assets
         :law-refs '(("credit" . "debt restructuring")
                     (nil . "bankruptcy protection"))))
  (leff-risk-register-rule
   (list :id 'debt-to-income
         :bucket 'debt
         :title 'risk-rule-debt-income-title
         :eval-fn #'leff-mod-risk--eval-debt-to-income
         :explain-fn #'leff-mod-risk--explain-debt-to-income
         :law-refs '(("credit" . "early repayment")
                     ("credit" . "interest rate cap"))))

  ;; 4. Behavior
  (leff-risk-register-rule
   (list :id 'behavior-impulse-spending
         :bucket 'behavior
         :title 'risk-rule-behavior-impulse-title
         :eval-fn #'leff-mod-risk--eval-behavior-impulse
         :explain-fn #'leff-mod-risk--explain-behavior-impulse
         :law-refs '(("consumer" . "right of withdrawal")
                     ("consumer" . "return policy"))))
  (leff-risk-register-rule
   (list :id 'behavior-spending-outlier
         :bucket 'behavior
         :title 'risk-rule-behavior-outlier-title
         :eval-fn #'leff-mod-risk--eval-behavior-outlier
         :explain-fn #'leff-mod-risk--explain-behavior-outlier
         :law-refs '(("consumer" . "warranty")
                     ("consumer" . "dispute charge"))))

  ;; 5. Counterparty
  (leff-risk-register-rule
   (list :id 'counterparty-report-flags
         :bucket 'counterparty
         :title 'risk-rule-cp-reports-title
         :eval-fn #'leff-mod-risk--eval-counterparty-reports
         :explain-fn #'leff-mod-risk--explain-counterparty-reports
         :law-refs '(("contract" . "due diligence")
                     ("contract" . "prepayment security"))))
  (leff-risk-register-rule
   (list :id 'counterparty-income-concentration
         :bucket 'counterparty
         :title 'risk-rule-cp-conc-title
         :eval-fn #'leff-mod-risk--eval-counterparty-concentration
         :explain-fn #'leff-mod-risk--explain-counterparty-concentration
         :law-refs '(("contract" . "termination notice")
                     ("contract" . "late payment interest")))))

(leff-mod-risk--register-default-rules)

;; ============================================================================
;; Evaluation Engine
;; ============================================================================

(defun leff-mod-risk--call-explain (explain-fn result ctx)
  "Invoke EXPLAIN-FN with `(RESULT CTX)' or `(RESULT)' according to its arity."
  (let* ((arity (condition-case nil (func-arity explain-fn) (error '(1 . 2))))
         (max-args (cdr arity)))
    (if (and (integerp max-args) (= max-args 1))
        (funcall explain-fn result)
      (funcall explain-fn result ctx))))

(defun leff-mod-risk--resolve-law-refs (law-refs result ctx)
  "Resolve LAW-REFS spec into a clean list of `(FILE-HINT . SEARCH-TERM)' pairs."
  (let ((raw (if (functionp law-refs)
                 (condition-case nil
                     (funcall law-refs result ctx)
                   (error nil))
               law-refs))
        (clean nil))
    (dolist (pair raw)
      (when (and (consp pair)
                 (stringp (cdr pair))
                 (not (string-empty-p (string-trim (cdr pair)))))
        (let ((fh (car pair))
              (st (string-trim (cdr pair))))
          (push (cons (if (and (stringp fh) (not (string-empty-p (string-trim fh))))
                          (string-trim fh)
                        nil)
                      st)
                clean))))
    (nreverse clean)))

(defun leff-mod-risk--resolve-rule-title (rule)
  "Return localized string title for RULE."
  (let ((raw (plist-get rule :title)))
    (cond
     ((stringp raw) raw)
     ((and (symbolp raw) (leff-i18n-has-key-p raw)) (leff-t raw))
     ((symbolp raw) (symbol-name raw))
     (t (symbol-name (plist-get rule :id))))))

(defun leff-mod-risk--evaluate-single-rule (rule ctx)
  "Evaluate RULE against CTX safely and return a structured result plist."
  (let ((id (plist-get rule :id))
        (bucket (plist-get rule :bucket))
        (title (leff-mod-risk--resolve-rule-title rule))
        (eval-fn (plist-get rule :eval-fn))
        (explain-fn (plist-get rule :explain-fn)))
    (condition-case err
        (let ((raw (funcall eval-fn ctx)))
          (when raw
            (let* ((score (leff-mod-risk--clamp-score (or (plist-get raw :score) 0)))
                   (level (or (let ((lv (plist-get raw :level)))
                                (when (memq lv '(low medium high)) lv))
                              (leff-risk-score-level score)))
                   (facts (plist-get raw :facts))
                   (res-plist (list :score score :level level :facts facts))
                   (explanation (or (leff-mod-risk--call-explain
                                     explain-fn res-plist ctx)
                                    ""))
                   (refs (leff-mod-risk--resolve-law-refs
                          (plist-get rule :law-refs) res-plist ctx)))
              (list :id id
                    :bucket bucket
                    :title title
                    :score score
                    :level level
                    :facts facts
                    :explanation explanation
                    :law-refs refs))))
      (error
       (message "%s" (leff-t 'risk-rule-error id (error-message-string err)))
       nil))))

(defun leff-risk-evaluate (&optional period ref-date force)
  "Evaluate all enabled risk rules for PERIOD around REF-DATE.
Results are cached in memory per `(PERIOD . REF-DATE-ISO)' until
invalidated by `leff-bus' events or FORCE is non-nil.

Returns a summary plist with keys:
  :period        - period symbol
  :ref-date      - `(YEAR MONTH DAY)'
  :start-iso     - inclusive start date \"YYYY-MM-DD\"
  :end-iso       - inclusive end date \"YYYY-MM-DD\"
  :currency      - inferred or configured display currency
  :overall-score - integer 0..100
  :overall-level - `low', `medium', or `high'
  :buckets       - list of 5 bucket plists
                   `(:bucket SYM :score INT :level SYM :active-count INT :rules LIST)'
  :results       - all evaluated rule plists sorted by descending `:score'
  :active        - triggered rules (`:score' > 0) sorted by descending `:score'
  :counts        - plist `(:active N :high N :medium N :low N)'."
  (let* ((eff-period (or period leff-mod-risk--current-period leff-risk-default-period))
         (eff-ref (cond
                   ((leff-time-date-list-p ref-date) ref-date)
                   ((stringp ref-date) (or (leff-time-parse-date ref-date t)
                                           (leff-time-today)))
                   (t (or leff-mod-risk--current-ref-date (leff-time-today)))))
         (cache-key (cons eff-period (leff-time-format-date eff-ref)))
         (cached (unless force (gethash cache-key leff-mod-risk--cache))))
    (or cached
        (let* ((ctx (leff-risk-build-context eff-period eff-ref))
               (all-results nil)
               (bucket-summaries nil)
               (bucket-scores nil)
               (peak-score 0))
          (dolist (rule leff-mod-risk--rules)
            (when (plist-get rule :enabled)
              (let ((res (leff-mod-risk--evaluate-single-rule rule ctx)))
                (when res
                  (push res all-results)))))
          (setq all-results
                (sort (nreverse all-results)
                      (lambda (a b)
                        (> (plist-get a :score) (plist-get b :score)))))
          ;; Aggregate each of the 5 buckets
          (dolist (b leff-risk-buckets)
            (let* ((b-rules (seq-filter (lambda (r) (eq (plist-get r :bucket) b))
                                        all-results))
                   (b-active (seq-filter (lambda (r) (> (plist-get r :score) 0))
                                         b-rules))
                   (b-score (if b-rules
                                (apply #'max (mapcar (lambda (r) (plist-get r :score))
                                                     b-rules))
                              0)))
              (setq peak-score (max peak-score b-score))
              (push b-score bucket-scores)
              (push (list :bucket b
                          :score b-score
                          :level (leff-risk-score-level b-score)
                          :active-count (length b-active)
                          :rules b-rules)
                    bucket-summaries)))
          (setq bucket-summaries (nreverse bucket-summaries))
          ;; Composite index = 60% average of 5 buckets + 40% peak bucket (via `leff-math')
          (let* ((avg-bucket (if bucket-scores
                                 (leff-math-div (leff-math-sum bucket-scores)
                                                (length bucket-scores) 0)
                               0))
                 (overall-score
                  (if (= peak-score 0)
                      0
                    (leff-mod-risk--clamp-score
                     (leff-math-div
                      (leff-math-add (leff-math-mul 6 avg-bucket)
                                     (leff-math-mul 4 peak-score))
                      10 0))))
                 (active (seq-filter (lambda (r) (> (plist-get r :score) 0))
                                     all-results))
                 (high-cnt (length (seq-filter
                                    (lambda (r) (eq (plist-get r :level) 'high))
                                    active)))
                 (med-cnt (length (seq-filter
                                   (lambda (r) (eq (plist-get r :level) 'medium))
                                   active)))
                 (low-cnt (length (seq-filter
                                   (lambda (r) (eq (plist-get r :level) 'low))
                                   active)))
                 (summary (list :period eff-period
                                :ref-date eff-ref
                                :start-iso (plist-get ctx :start-iso)
                                :end-iso (plist-get ctx :end-iso)
                                :currency (plist-get ctx :currency)
                                :overall-score overall-score
                                :overall-level (leff-risk-score-level overall-score)
                                :buckets bucket-summaries
                                :results all-results
                                :active active
                                :counts (list :active (length active)
                                              :high high-cnt
                                              :medium med-cnt
                                              :low low-cnt))))
            (puthash cache-key summary leff-mod-risk--cache)
            summary)))))

(defun leff-risk-summary-paragraphs (&optional period ref-date limit)
  "Return up to LIMIT explanation paragraphs for active risks.
Useful for embedding live textual risk summaries into other LEFF views."
  (let* ((summary (leff-risk-evaluate period ref-date))
         (active (plist-get summary :active))
         (slice (if (and (integerp limit) (> limit 0))
                    (seq-take active limit)
                  active)))
    (mapcar (lambda (r)
              (list :id (plist-get r :id)
                    :bucket (plist-get r :bucket)
                    :title (plist-get r :title)
                    :score (plist-get r :score)
                    :level (plist-get r :level)
                    :explanation (plist-get r :explanation)
                    :law-refs (plist-get r :law-refs)))
            slice)))

;; ============================================================================
;; Interactive Navigation & UI Controls
;; ============================================================================

(defun leff-mod-risk--ensure-ui-state ()
  "Ensure active UI period and reference date are initialized."
  (unless leff-mod-risk--current-period
    (setq leff-mod-risk--current-period leff-risk-default-period))
  (unless (leff-time-date-list-p leff-mod-risk--current-ref-date)
    (setq leff-mod-risk--current-ref-date (leff-time-today))))

(defun leff-mod-risk-set-period (period)
  "Switch the Risk Assessment view to PERIOD and redraw."
  (interactive)
  (setq leff-mod-risk--current-period period)
  (leff-mod-risk-open))

(defun leff-mod-risk-shift-period (delta)
  "Shift the active Risk Assessment reference date by DELTA periods."
  (interactive)
  (leff-mod-risk--ensure-ui-state)
  (let* ((p leff-mod-risk--current-period)
         (ref leff-mod-risk--current-ref-date)
         (step (cond
                ((eq p 'day) delta)
                ((eq p 'week) (* delta 7))
                ((eq p 'month) (* delta 30))
                ((eq p 'quarter) (* delta 91))
                ((eq p 'year) (* delta 365))
                (t (* delta 30)))))
    (setq leff-mod-risk--current-ref-date (leff-time-add-days ref step))
    (leff-mod-risk-open)))

(defun leff-mod-risk-reset-today ()
  "Reset the Risk Assessment reference date to today and redraw."
  (interactive)
  (setq leff-mod-risk--current-ref-date (leff-time-today))
  (leff-mod-risk-open))

(defun leff-mod-risk-set-bucket-filter (bucket)
  "Filter displayed rules to BUCKET (or nil for all buckets) and redraw."
  (interactive)
  (setq leff-mod-risk--filter-bucket bucket)
  (leff-mod-risk-open))

(defun leff-mod-risk-toggle-show-all ()
  "Toggle between showing only active risks and all registered rules."
  (interactive)
  (setq leff-mod-risk--show-all-rules (not leff-mod-risk--show-all-rules))
  (leff-mod-risk-open))

(defun leff-mod-risk-recalculate ()
  "Clear the risk summary cache and recalculate immediately."
  (interactive)
  (leff-risk-invalidate-cache)
  (leff-mod-risk-open))

;; ============================================================================
;; Section Rendering
;; ============================================================================

(defun leff-mod-risk--insert-wrapped-paragraph (text)
  "Insert TEXT wrapped cleanly with `leff-ui-indent' prefix."
  (let* ((indent (concat leff-ui-indent "  "))
         (width (max 44 (- (min (window-width) 84) (length indent))))
         (start (point)))
    (insert indent (string-trim (or text "")) "\n")
    (let ((fill-column width)
          (fill-prefix indent))
      (save-restriction
        (narrow-to-region start (point))
        (fill-region (point-min) (point-max))))))

(defun leff-mod-risk--render-period-bar ()
  "Render period selection and navigation controls."
  (let ((cur leff-mod-risk--current-period))
    (insert leff-ui-indent)
    (leff-ui-action-button "1" (leff-t 'risk-period-day)
                           (lambda () (leff-mod-risk-set-period 'day))
                           (eq cur 'day))
    (insert " ")
    (leff-ui-action-button "2" (leff-t 'risk-period-week)
                           (lambda () (leff-mod-risk-set-period 'week))
                           (eq cur 'week))
    (insert " ")
    (leff-ui-action-button "3" (leff-t 'risk-period-month)
                           (lambda () (leff-mod-risk-set-period 'month))
                           (eq cur 'month))
    (insert " ")
    (leff-ui-action-button "4" (leff-t 'risk-period-quarter)
                           (lambda () (leff-mod-risk-set-period 'quarter))
                           (eq cur 'quarter))
    (insert " ")
    (leff-ui-action-button "5" (leff-t 'risk-period-year)
                           (lambda () (leff-mod-risk-set-period 'year))
                           (eq cur 'year))
    (insert "  ")
    (leff-ui-action-button "[" (leff-t 'risk-btn-prev)
                           (lambda () (leff-mod-risk-shift-period -1)))
    (insert " ")
    (leff-ui-action-button "t" (leff-t 'risk-btn-today)
                           #'leff-mod-risk-reset-today)
    (insert " ")
    (leff-ui-action-button "]" (leff-t 'risk-btn-next)
                           (lambda () (leff-mod-risk-shift-period 1)))
    (insert "\n")
    (insert leff-ui-indent)
    (leff-ui-action-button "r" (leff-t 'risk-btn-refresh)
                           #'leff-mod-risk-recalculate)
    (insert " ")
    (leff-ui-action-button "a"
                           (if leff-mod-risk--show-all-rules
                               (leff-t 'risk-btn-show-active)
                             (leff-t 'risk-btn-show-all))
                           #'leff-mod-risk-toggle-show-all
                           leff-mod-risk--show-all-rules)
    (insert " ")
    (leff-ui-action-button "l" (leff-t 'risk-btn-law-lib)
                           #'leff-mod-law-open)
    (insert "\n\n")))

(defun leff-mod-risk--render-overview (summary)
  "Render the Overall Risk Index and 5-bucket visual summary from SUMMARY."
  (let* ((overall (plist-get summary :overall-score))
         (counts (plist-get summary :counts))
         (period-lbl (leff-time-period-label (plist-get summary :period)))
         (start-iso (plist-get summary :start-iso))
         (end-iso (plist-get summary :end-iso))
         (buckets (plist-get summary :buckets))
         (chart-pairs nil))
    (leff-ui-section-header (leff-t 'risk-overall-header))
    (insert leff-ui-indent
            (propertize (leff-t 'risk-overall-line) 'face 'bold))
    (leff-charts-risk-badge overall 14 t)
    (insert "\n"
            leff-ui-indent
            (propertize (leff-t 'risk-period-label period-lbl start-iso end-iso)
                        'face 'shadow)
            "\n"
            leff-ui-indent
            (leff-t 'risk-alerts-summary
                    (plist-get counts :active)
                    (plist-get counts :high)
                    (plist-get counts :medium)
                    (plist-get counts :low))
            "\n\n")

    ;; 5-bucket breakdown with risk badges and bar chart
    (leff-ui-section-header (leff-t 'risk-buckets-header))
    (dolist (b buckets)
      (let* ((bsym (plist-get b :bucket))
             (blabel (leff-mod-risk--bucket-label bsym))
             (bscore (plist-get b :score))
             (blevel (plist-get b :level))
             (bact (plist-get b :active-count))
             (bface (leff-mod-risk--level-face blevel))
             (selected (eq leff-mod-risk--filter-bucket bsym)))
        (insert (format "%s%-24s "
                        leff-ui-indent
                        (propertize blabel 'face (if selected 'leff-tab-active-face 'bold))))
        (leff-charts-risk-badge bscore 10 t)
        (insert "  "
                (propertize (format "(%s)" (leff-t 'risk-bucket-signals-count bact))
                            'face 'shadow)
                "\n")
        (push (list :label blabel
                    :value bscore
                    :face bface
                    :unit "%")
              chart-pairs)))
    (insert "\n")
    (leff-charts-bar-chart (nreverse chart-pairs)
                           (leff-t 'risk-chart-buckets-title)
                           nil nil 'horizontal)))

(defun leff-mod-risk--render-bucket-filter-bar ()
  "Render single-key filter buttons for the 5 risk buckets."
  (let ((cur leff-mod-risk--filter-bucket)
        (specs (list (list "0" nil (leff-t 'risk-bucket-all))
                     (list "T" 'time (leff-t 'risk-bucket-time))
                     (list "F" 'money (leff-t 'risk-bucket-money))
                     (list "D" 'debt (leff-t 'risk-bucket-debt))
                     (list "B" 'behavior (leff-t 'risk-bucket-behavior))
                     (list "C" 'counterparty (leff-t 'risk-bucket-counterparty)))))
    (insert leff-ui-indent
            (propertize (leff-t 'risk-filter-label) 'face 'bold)
            " ")
    (dolist (sp specs)
      (let ((key (nth 0 sp))
            (bsym (nth 1 sp))
            (lbl (nth 2 sp)))
        (leff-ui-action-button key lbl
                               (lambda () (leff-mod-risk-set-bucket-filter bsym))
                               (eq cur bsym))
        (insert " ")))
    (insert "\n\n")))

(defun leff-mod-risk--render-rule-card (res)
  "Render one evaluated rule RES with badge, explanation, and law buttons."
  (let* ((title (plist-get res :title))
         (bucket-lbl (leff-mod-risk--bucket-label (plist-get res :bucket)))
         (score (plist-get res :score))
         (explanation (plist-get res :explanation))
         (law-refs (plist-get res :law-refs)))
    (insert leff-ui-indent
            (propertize title 'face 'leff-header-face)
            " "
            (propertize (format "[%s]" bucket-lbl) 'face 'shadow)
            "  ")
    (leff-charts-risk-badge score 8 t)
    (insert "\n")
    (when (and (stringp explanation) (not (string-empty-p (string-trim explanation))))
      (leff-mod-risk--insert-wrapped-paragraph explanation))
    (when law-refs
      (insert leff-ui-indent "  "
              (propertize (leff-t 'risk-law-refs-label) 'face 'shadow)
              " ")
      (dolist (ref law-refs)
        (let* ((fh (car ref))
               (st (cdr ref))
               (btn-lbl (if fh
                            (leff-t 'risk-law-ref-btn-hint fh st)
                          (leff-t 'risk-law-ref-btn-any st))))
          (leff-ui-action-button
           nil btn-lbl
           (lambda () (leff-mod-law-open-reference fh st)))
          (insert " ")))
      (insert "\n"))
    (insert "\n")))

(defun leff-mod-risk--render-rules (summary)
  "Render triggered (or all) rule explanations and legal links from SUMMARY."
  (let* ((base (if leff-mod-risk--show-all-rules
                   (plist-get summary :results)
                 (plist-get summary :active)))
         (filtered (if leff-mod-risk--filter-bucket
                       (seq-filter (lambda (r)
                                     (eq (plist-get r :bucket)
                                         leff-mod-risk--filter-bucket))
                                   base)
                     base)))
    (leff-ui-section-header
     (if leff-mod-risk--show-all-rules
         (leff-t 'risk-rules-header-all)
       (leff-t 'risk-rules-header)))
    (leff-mod-risk--render-bucket-filter-bar)
    (if (null filtered)
        (insert leff-ui-indent
                (propertize (leff-t 'risk-no-active-rules) 'face 'shadow)
                "\n\n")
      (dolist (res filtered)
        (leff-mod-risk--render-rule-card res)))))

(defun leff-mod-risk--render-help ()
  "Render context-sensitive help for the Risk Assessment section."
  (leff-ui-section-header (leff-t 'risk-help-title))
  (dolist (key '(risk-help-body-1
                 risk-help-body-2
                 risk-help-body-3
                 risk-help-body-4
                 risk-help-body-5))
    (insert leff-ui-indent "- " (leff-t key) "\n")))

(leff-ui-register-help 'risk #'leff-mod-risk--render-help)

;;;###autoload
(defun leff-mod-risk-open ()
  "Open the Risk Assessment section in `*LEFF*'."
  (interactive)
  (leff-mod-risk--ensure-ui-state)
  (let ((summary (leff-risk-evaluate leff-mod-risk--current-period
                                     leff-mod-risk--current-ref-date))
        (bindings
         (list (cons "1" (lambda () (interactive) (leff-mod-risk-set-period 'day)))
               (cons "2" (lambda () (interactive) (leff-mod-risk-set-period 'week)))
               (cons "3" (lambda () (interactive) (leff-mod-risk-set-period 'month)))
               (cons "4" (lambda () (interactive) (leff-mod-risk-set-period 'quarter)))
               (cons "5" (lambda () (interactive) (leff-mod-risk-set-period 'year)))
               (cons "[" (lambda () (interactive) (leff-mod-risk-shift-period -1)))
               (cons "]" (lambda () (interactive) (leff-mod-risk-shift-period 1)))
               (cons "t" #'leff-mod-risk-reset-today)
               (cons "r" #'leff-mod-risk-recalculate)
               (cons "a" #'leff-mod-risk-toggle-show-all)
               (cons "l" #'leff-mod-law-open)
               (cons "0" (lambda () (interactive) (leff-mod-risk-set-bucket-filter nil)))
               (cons "T" (lambda () (interactive) (leff-mod-risk-set-bucket-filter 'time)))
               (cons "F" (lambda () (interactive) (leff-mod-risk-set-bucket-filter 'money)))
               (cons "D" (lambda () (interactive) (leff-mod-risk-set-bucket-filter 'debt)))
               (cons "B" (lambda () (interactive) (leff-mod-risk-set-bucket-filter 'behavior)))
               (cons "C" (lambda () (interactive) (leff-mod-risk-set-bucket-filter 'counterparty))))))
    (leff-ui-render
     'risk
     (leff-t 'risk-title)
     (lambda ()
       (leff-mod-risk--render-period-bar)
       (leff-ui-separator)
       (insert "\n")
       (leff-mod-risk--render-overview summary)
       (leff-ui-separator)
       (insert "\n")
       (leff-mod-risk--render-rules summary))
     bindings)))

(provide 'leff-mod-risk)

;;; leff-mod-risk.el ends here
