;;; leff-mod-warehouse.el --- Warehouse and asset inventory module for LEFF -*- lexical-binding: t; -*-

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
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Warehouse, property, and stock inventory module for LEFF.
;;
;; Key capabilities:
;; - Human-readable `Key: Value' block storage at `warehouse/items.rec'
;;   read and written strictly through `leff-vault'; empty fields are
;;   omitted automatically and multi-line values use `+ ' continuations.
;; - Customizable field schema stored in `leff-settings' (and mirrored
;;   to `warehouse/schema.eld' in the vault), allowing users to add,
;;   reorder, or remove fields while keeping built-in semantic roles
;;   (item name, quantity, purchase price, currency, purchase date,
;;   useful life in months, depreciation method, etc.) portable across
;;   languages and custom schemas.
;; - Exact decimal valuation and depreciation via `leff-math' and
;;   `leff-math-depreciation' (`straight-line', `sum-of-years',
;;   `declining'), with capitalization share gauges and charts rendered
;;   via `leff-charts' (SVG in GUI/Android, `space-bar' in TTY).
;; - Form-based Boolean search constructor (`leff-forms-open') with an
;;   arbitrary number of `(Field, Operator, Value, NOT)' conditions
;;   combined with logical AND / OR.
;; - Optional balance integration controlled by
;;   `leff-warehouse-link-balance-p' (default t): adding an item can
;;   automatically post a balanced `hledger' transaction via
;;   `leff-hledger-append-tx' against either a payment account or an
;;   opening-balance account, tagged with `; asset:<id>'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'leff-i18n)
(require 'leff-math)
(require 'leff-time)
(require 'leff-bus)
(require 'leff-vault)
(require 'leff-hledger-writer)
(require 'leff-charts)
(require 'leff-forms)
(require 'leff-ui)

;;; Customization

(defgroup leff-mod-warehouse nil
  "Warehouse, stock, and asset inventory module for LEFF."
  :group 'leff
  :prefix "leff-mod-warehouse-")

(defcustom leff-mod-warehouse-items-path "warehouse/items.rec"
  "Logical vault path for the `Key: Value' inventory file."
  :type 'string
  :group 'leff-mod-warehouse)

(defcustom leff-mod-warehouse-schema-path "warehouse/schema.eld"
  "Logical vault path for persisting the custom field schema."
  :type 'string
  :group 'leff-mod-warehouse)

(defcustom leff-mod-warehouse-default-asset-account "Assets:Property"
  "Default `hledger' asset account for warehouse balance entries."
  :type 'string
  :group 'leff-mod-warehouse)

(defcustom leff-mod-warehouse-default-payment-account "Assets:Cash"
  "Default `hledger' payment account used for purchased items."
  :type 'string
  :group 'leff-mod-warehouse)

(defcustom leff-mod-warehouse-default-opening-account "Equity:OpeningBalances"
  "Default `hledger' equity account for initial inventory entries."
  :type 'string
  :group 'leff-mod-warehouse)

(defcustom leff-mod-warehouse-max-chart-items 8
  "Maximum number of categories or items shown individually in charts."
  :type 'integer
  :group 'leff-mod-warehouse)

(defcustom leff-mod-warehouse-bar-width 10
  "Character width of inline capitalization gauges in item rows."
  :type 'integer
  :group 'leff-mod-warehouse)

;;; Localization

(leff-i18n-register-dict
 'en
 '((wh-title                    . "Warehouse & Inventory")
   (wh-item-title               . "Item Card: %s")
   (wh-schema-title             . "Warehouse Field Schema")
   (wh-search-title             . "Boolean Inventory Search")
   (wh-add-title                . "Add Warehouse Item")
   (wh-edit-title               . "Edit Warehouse Item")
   (wh-post-balance-title       . "Reflect Item in Balance")
   (wh-add-field-title          . "Add Custom Field")
   ;; Default field names
   (wh-field-id                 . "ID")
   (wh-field-name               . "Item")
   (wh-field-type               . "Type")
   (wh-field-kind               . "Kind")
   (wh-field-quantity           . "Quantity")
   (wh-field-unit               . "Unit")
   (wh-field-location           . "Location")
   (wh-field-purchase-price     . "PurchasePrice")
   (wh-field-currency           . "Currency")
   (wh-field-purchase-date      . "PurchaseDate")
   (wh-field-useful-life        . "UsefulLife")
   (wh-field-depr-method        . "DepreciationMethod")
   (wh-field-description        . "Description")
   (wh-field-notes              . "Notes")
   ;; Field hints & types
   (wh-hint-useful-life         . "Months (integer >= 1, leave blank if non-depreciating)")
   (wh-hint-unit-price          . "Price per unit (total = price x quantity)")
   (wh-hint-asset-account       . "Asset account debited for this item")
   (wh-hint-contra-account      . "Leave blank to use default for chosen mode")
   (wh-ftype-text               . "Single-line text")
   (wh-ftype-multiline          . "Multi-line text")
   (wh-ftype-number             . "Exact number")
   (wh-ftype-date               . "Date (YYYY-MM-DD)")
   (wh-ftype-autocomplete       . "Text with autocomplete")
   (wh-ftype-choice             . "Choice")
   ;; Depreciation methods
   (wh-depr-none                . "None")
   (wh-depr-sln                 . "Straight-line (SLN)")
   (wh-depr-syd                 . "Sum-of-years' digits (SYD)")
   (wh-depr-ddb                 . "Double-declining balance (DDB)")
   ;; Actions & buttons
   (wh-btn-add                  . "Add item")
   (wh-btn-search               . "Search")
   (wh-btn-clear-search         . "Clear filter")
   (wh-btn-schema               . "Fields")
   (wh-btn-sort                 . "Sort: %s")
   (wh-btn-balance-link         . "Balance link: %s")
   (wh-btn-edit                 . "Edit")
   (wh-btn-delete               . "Delete")
   (wh-btn-post-balance         . "Post to balance")
   (wh-btn-back                 . "Back to warehouse")
   (wh-btn-unlock               . "Unlock vault")
   (wh-btn-add-field            . "Add field")
   (wh-btn-reset-schema         . "Reset defaults")
   (wh-btn-up                   . "Up")
   (wh-btn-down                 . "Down")
   (wh-btn-remove               . "Remove")
   (wh-btn-apply-search         . "Apply search")
   (wh-btn-add-condition        . "Add condition")
   (wh-on                       . "ON")
   (wh-off                      . "OFF")
   ;; Chart modes & sorting
   (wh-chart-mode-items         . "By items")
   (wh-chart-mode-type          . "By type")
   (wh-chart-mode-location      . "By location")
   (wh-chart-title-items        . "Capitalization Share (Top Items)")
   (wh-chart-title-type         . "Capitalization by Type")
   (wh-chart-title-location     . "Capitalization by Location")
   (wh-chart-other              . "Other")
   (wh-uncategorized            . "Unspecified")
   (wh-sort-value-desc          . "Value")
   (wh-sort-name-asc            . "Name")
   (wh-sort-date-desc           . "Date")
   (wh-sort-life-asc            . "Life left")
   ;; KPI & sections
   (wh-kpi-current-val          . "Current value")
   (wh-kpi-gross-val            . "Purchase cost")
   (wh-kpi-depreciation         . "Depreciation")
   (wh-kpi-items                . "Items")
   (wh-kpi-cap-share            . "Cap. share")
   (wh-kpi-remaining-life       . "Remaining life")
   (wh-kpi-of-total             . "of %d total")
   (wh-kpi-multi-currency       . "%d currencies")
   (wh-kpi-months-left          . "%d / %d mo")
   (wh-kpi-no-depr              . "No depreciation")
   (wh-sec-inventory            . "Inventory Register (%d)")
   (wh-sec-capitalization       . "Capitalization Structure")
   (wh-sec-currency-totals      . "Totals by Currency")
   (wh-sec-item-fields          . "Record Fields (Key: Value)")
   (wh-sec-valuation            . "Valuation & Depreciation")
   (wh-sec-balance-link         . "Balance Integration (hledger)")
   (wh-sec-main-fields          . "Item Details")
   (wh-sec-extra-fields         . "Additional Fields")
   (wh-sec-schema-fields        . "Active Fields (%d)")
   ;; Balance link form
   (wh-balance-checkbox         . "Reflect in balance (create hledger entry)")
   (wh-balance-contra-mode      . "Entry mode")
   (wh-balance-mode-payment     . "Purchase (payment account)")
   (wh-balance-mode-opening     . "Initial inventory (Opening Balances)")
   (wh-balance-asset-acct       . "Asset account")
   (wh-balance-contra-acct      . "Corresponding account")
   (wh-balance-tx-desc          . "Inventory: %s")
   (wh-balance-tx-desc-qty      . "Inventory: %s (%s %s)")
   ;; Search form
   (wh-search-desc              . "Add any number of conditions and choose how they combine (AND / OR).")
   (wh-search-combinator        . "Combine conditions")
   (wh-search-comb-and          . "AND (all conditions must match)")
   (wh-search-comb-or           . "OR (at least one condition must match)")
   (wh-search-conditions        . "Conditions")
   (wh-search-field             . "Field")
   (wh-search-op                . "Operation")
   (wh-search-value             . "Value")
   (wh-search-negate            . "NOT (invert match)")
   (wh-search-any-field         . "* Any field *")
   (wh-search-calc-current      . "= Current value (computed)")
   (wh-search-calc-gross        . "= Purchase cost (computed)")
   (wh-search-calc-depr         . "= Depreciation (computed)")
   (wh-search-calc-rem-months   . "= Remaining life in months (computed)")
   (wh-op-contains              . "Contains")
   (wh-op-equals                . "Equals")
   (wh-op-gt                    . "Greater than (>)")
   (wh-op-lt                    . "Less than (<)")
   (wh-op-gte                   . "Greater or equal (>=)")
   (wh-op-lte                   . "Less or equal (<=)")
   (wh-op-empty                 . "Is empty")
   (wh-filter-banner            . "Active filter [%s]: showing %d of %d item(s)")
   (wh-filter-not-prefix        . "NOT ")
   ;; Schema form
   (wh-schema-desc              . "Fields are stored as human-readable `Key: Value' lines in warehouse/items.rec. Empty fields are omitted.")
   (wh-schema-col-key           . "Field key")
   (wh-schema-col-type          . "Type")
   (wh-schema-col-role          . "Role")
   (wh-schema-required-tag      . "[required]")
   (wh-schema-custom-tag        . "custom")
   (wh-schema-new-key           . "Field key (e.g. SerialNumber, Warranty)")
   (wh-schema-new-type          . "Field type")
   (wh-schema-new-required      . "Required field")
   ;; Detail lines & empty states
   (wh-lbl-soft-tag             . "Soft link tag (hledger)")
   (wh-lbl-gross-cost           . "Gross acquisition cost")
   (wh-lbl-current-val          . "Current book value")
   (wh-lbl-accum-depr           . "Accumulated depreciation")
   (wh-lbl-period-depr          . "Current month depreciation")
   (wh-lbl-elapsed-months       . "Elapsed periods")
   (wh-lbl-remaining-months     . "Remaining useful life")
   (wh-lbl-method               . "Method")
   (wh-months-fmt               . "%d month(s)")
   (wh-empty-warehouse          . "No items recorded yet. Press [a] to add your first item.")
   (wh-empty-search             . "No items match the active search filter. Press [f] to edit or [x] to clear.")
   (wh-vault-locked             . "Vault is locked. Unlock it to view and manage warehouse inventory.")
   ;; Messages & validation
   (wh-msg-item-added           . "Item saved: %s")
   (wh-msg-item-added-linked    . "Item saved and posted to hledger (; asset:%s): %s")
   (wh-msg-item-updated         . "Item updated: %s")
   (wh-msg-item-deleted         . "Item deleted: %s")
   (wh-msg-tx-posted            . "hledger entry recorded with tag ; asset:%s")
   (wh-msg-field-added          . "Field added to schema: %s")
   (wh-msg-field-removed        . "Field removed from schema: %s")
   (wh-msg-schema-reset         . "Warehouse field schema reset to defaults.")
   (wh-msg-search-applied       . "Search filter applied: %d match(es).")
   (wh-msg-search-cleared       . "Search filter cleared.")
   (wh-confirm-delete-item      . "Delete item \"%s\" from warehouse? ")
   (wh-confirm-delete-field     . "Remove field \"%s\" from schema? Existing values in items.rec are kept. ")
   (wh-confirm-reset-schema     . "Reset field schema to defaults? ")
   (wh-err-price-for-balance    . "Positive purchase price is required to reflect item in balance")
   (wh-err-asset-acct-required  . "Asset account is required when reflecting item in balance")
   (wh-err-tx-failed            . "Item saved, but hledger transaction failed: %s")
   (wh-err-invalid-field-key    . "Field key cannot be empty or contain ':' or newlines")
   (wh-err-duplicate-field-key  . "Field with key \"%s\" already exists in schema")
   (wh-err-cannot-delete-req    . "The primary Item name field cannot be removed.")
   (wh-err-item-not-found       . "Item not found.")
   (wh-err-vault-locked         . "Vault must be unlocked first.")
   ;; Help
   (wh-help-title               . "Warehouse & Inventory Help")
   (wh-help-body                . "Manage physical items, equipment, and stock in human-readable Key: Value blocks (warehouse/items.rec) encrypted inside your vault.\n\nKey shortcuts:\n  [a]  Add a new item (with optional hledger balance entry)\n  [f]  Open Boolean search constructor (AND / OR / NOT)\n  [x]  Clear active search filter\n  [c]  Configure custom field schema (add/remove/reorder fields)\n  [v]  Switch capitalization chart grouping (Items / Type / Location)\n  [o]  Cycle sorting (Value / Name / Date / Life left)\n  [B]  Toggle default balance link setting\n  [1-9] Open item card directly\n\nDepreciation uses exact Calc formulas (SLN, SYD, DDB) over UsefulLife in months.\nWhen balance linking is enabled, an hledger entry is appended with soft tag `; asset:<id>'.")))

(leff-i18n-register-dict
 'ru
 '((wh-title                    . "Склад и имущество")
   (wh-item-title               . "Карточка вещи: %s")
   (wh-schema-title             . "Схема полей склада")
   (wh-search-title             . "Конструктор булева поиска")
   (wh-add-title                . "Добавить позицию на склад")
   (wh-edit-title               . "Редактировать позицию")
   (wh-post-balance-title       . "Отразить позицию в балансе")
   (wh-add-field-title          . "Добавить пользовательское поле")
   ;; Default field names
   (wh-field-id                 . "ИД")
   (wh-field-name               . "Вещь")
   (wh-field-type               . "Тип")
   (wh-field-kind               . "Вид")
   (wh-field-quantity           . "Количество")
   (wh-field-unit               . "Единица")
   (wh-field-location           . "Место")
   (wh-field-purchase-price     . "ЦенаПокупки")
   (wh-field-currency           . "Валюта")
   (wh-field-purchase-date      . "ДатаПокупки")
   (wh-field-useful-life        . "СрокПолезногоИспользования")
   (wh-field-depr-method        . "МетодАмортизации")
   (wh-field-description        . "Описание")
   (wh-field-notes              . "Примечания")
   ;; Field hints & types
   (wh-hint-useful-life         . "В месяцах (целое >= 1; пусто, если без амортизации)")
   (wh-hint-unit-price          . "Цена за единицу (итого = цена x количество)")
   (wh-hint-asset-account       . "Счёт актива (имущества), на который приходуется вещь")
   (wh-hint-contra-account      . "Оставьте пустым для счёта по умолчанию")
   (wh-ftype-text               . "Строка")
   (wh-ftype-multiline          . "Многострочный текст")
   (wh-ftype-number             . "Точное число")
   (wh-ftype-date               . "Дата (ГГГГ-ММ-ДД)")
   (wh-ftype-autocomplete       . "Текст с автодополнением")
   (wh-ftype-choice             . "Выбор из списка")
   ;; Depreciation methods
   (wh-depr-none                . "Без амортизации")
   (wh-depr-sln                 . "Линейный (SLN)")
   (wh-depr-syd                 . "Сумма чисел лет (SYD)")
   (wh-depr-ddb                 . "Уменьшаемого остатка (DDB)")
   ;; Actions & buttons
   (wh-btn-add                  . "Добавить")
   (wh-btn-search               . "Поиск")
   (wh-btn-clear-search         . "Сброс фильтра")
   (wh-btn-schema               . "Поля")
   (wh-btn-sort                 . "Сорт: %s")
   (wh-btn-balance-link         . "Связь с балансом: %s")
   (wh-btn-edit                 . "Изменить")
   (wh-btn-delete               . "Удалить")
   (wh-btn-post-balance         . "Провести в баланс")
   (wh-btn-back                 . "К списку склада")
   (wh-btn-unlock               . "Разблокировать хранилище")
   (wh-btn-add-field            . "Добавить поле")
   (wh-btn-reset-schema         . "Сбросить по умолчанию")
   (wh-btn-up                   . "Вверх")
   (wh-btn-down                 . "Вниз")
   (wh-btn-remove               . "Удалить")
   (wh-btn-apply-search         . "Искать")
   (wh-btn-add-condition        . "Добавить условие")
   (wh-on                       . "ВКЛ")
   (wh-off                      . "ВЫКЛ")
   ;; Chart modes & sorting
   (wh-chart-mode-items         . "По вещам")
   (wh-chart-mode-type          . "По типам")
   (wh-chart-mode-location      . "По местам")
   (wh-chart-title-items        . "Доля в капитализации (топ позиций)")
   (wh-chart-title-type         . "Капитализация по типам")
   (wh-chart-title-location     . "Капитализация по местам хранения")
   (wh-chart-other              . "Прочее")
   (wh-uncategorized            . "Не указано")
   (wh-sort-value-desc          . "Стоимость")
   (wh-sort-name-asc            . "Название")
   (wh-sort-date-desc           . "Дата")
   (wh-sort-life-asc            . "Остаток срока")
   ;; KPI & sections
   (wh-kpi-current-val          . "Текущая стоимость")
   (wh-kpi-gross-val            . "Цена покупки")
   (wh-kpi-depreciation         . "Износ")
   (wh-kpi-items                . "Позиции")
   (wh-kpi-cap-share            . "Доля капитала")
   (wh-kpi-remaining-life       . "Остаток ресурса")
   (wh-kpi-of-total             . "из %d всего")
   (wh-kpi-multi-currency       . "%d валют(ы)")
   (wh-kpi-months-left          . "%d / %d мес.")
   (wh-kpi-no-depr              . "Без амортизации")
   (wh-sec-inventory            . "Реестр имущества и запасов (%d)")
   (wh-sec-capitalization       . "Структура капитализации")
   (wh-sec-currency-totals      . "Итоги по валютам")
   (wh-sec-item-fields          . "Поля записи (Ключ: Значение)")
   (wh-sec-valuation            . "Оценка стоимости и амортизация")
   (wh-sec-balance-link         . "Отражение в балансе (hledger)")
   (wh-sec-main-fields          . "Основные поля")
   (wh-sec-extra-fields         . "Дополнительные поля")
   (wh-sec-schema-fields        . "Активные поля (%d)")
   ;; Balance link form
   (wh-balance-checkbox         . "Отразить в балансе (создать проводку hledger)")
   (wh-balance-contra-mode      . "Корреспонденция")
   (wh-balance-mode-payment     . "Покупка (счёт оплаты)")
   (wh-balance-mode-opening     . "Первичная инвентаризация (Сальдо начальное)")
   (wh-balance-asset-acct       . "Счёт актива (имущества)")
   (wh-balance-contra-acct      . "Корреспондирующий счёт")
   (wh-balance-tx-desc          . "Склад: %s")
   (wh-balance-tx-desc-qty      . "Склад: %s (%s %s)")
   ;; Search form
   (wh-search-desc              . "Добавьте произвольное число условий и выберите способ их объединения (И / ИЛИ).")
   (wh-search-combinator        . "Объединение условий")
   (wh-search-comb-and          . "И (выполняются все условия)")
   (wh-search-comb-or           . "ИЛИ (выполняется хотя бы одно условие)")
   (wh-search-conditions        . "Условия поиска")
   (wh-search-field             . "Поле")
   (wh-search-op                . "Операция")
   (wh-search-value             . "Значение")
   (wh-search-negate            . "НЕ (отрицание)")
   (wh-search-any-field         . "* Любое поле *")
   (wh-search-calc-current      . "= Текущая стоимость (расчёт)")
   (wh-search-calc-gross        . "= Стоимость покупки (расчёт)")
   (wh-search-calc-depr         . "= Накопленный износ (расчёт)")
   (wh-search-calc-rem-months   . "= Остаток срока в мес. (расчёт)")
   (wh-op-contains              . "Содержит")
   (wh-op-equals                . "Равно")
   (wh-op-gt                    . "Больше (>)")
   (wh-op-lt                    . "Меньше (<)")
   (wh-op-gte                   . "Больше или равно (>=)")
   (wh-op-lte                   . "Меньше или равно (<=)")
   (wh-op-empty                 . "Пустое поле")
   (wh-filter-banner            . "Активный фильтр [%s]: показано %d из %d поз.")
   (wh-filter-not-prefix        . "НЕ ")
   ;; Schema form
   (wh-schema-desc              . "Поля хранятся в читаемом виде `Ключ: Значение' в warehouse/items.rec. Пустые поля не записываются.")
   (wh-schema-col-key           . "Ключ поля")
   (wh-schema-col-type          . "Тип")
   (wh-schema-col-role          . "Роль")
   (wh-schema-required-tag      . "[обязательное]")
   (wh-schema-custom-tag        . "польз.")
   (wh-schema-new-key           . "Ключ поля (напр. СерийныйНомер, Гарантия)")
   (wh-schema-new-type          . "Тип поля")
   (wh-schema-new-required      . "Обязательное поле")
   ;; Detail lines & empty states
   (wh-lbl-soft-tag             . "Мягкий тег связи (hledger)")
   (wh-lbl-gross-cost           . "Первоначальная стоимость")
   (wh-lbl-current-val          . "Текущая остаточная стоимость")
   (wh-lbl-accum-depr           . "Накопленная амортизация")
   (wh-lbl-period-depr          . "Амортизация за текущий мес.")
   (wh-lbl-elapsed-months       . "Прошло периодов")
   (wh-lbl-remaining-months     . "Остаток полезного срока")
   (wh-lbl-method               . "Метод амортизации")
   (wh-months-fmt               . "%d мес.")
   (wh-empty-warehouse          . "На складе пока нет записей. Нажмите [a], чтобы добавить первую позицию.")
   (wh-empty-search             . "По заданным условиям ничего не найдено. Нажмите [f] для изменения или [x] для сброса.")
   (wh-vault-locked             . "Хранилище заблокировано. Разблокируйте его для работы со складом.")
   ;; Messages & validation
   (wh-msg-item-added           . "Позиция сохранена: %s")
   (wh-msg-item-added-linked    . "Позиция сохранена и отражена в hledger (; asset:%s): %s")
   (wh-msg-item-updated         . "Позиция обновлена: %s")
   (wh-msg-item-deleted         . "Позиция удалена: %s")
   (wh-msg-tx-posted            . "Проводка hledger записана с тегом ; asset:%s")
   (wh-msg-field-added          . "Поле добавлено в схему: %s")
   (wh-msg-field-removed        . "Поле удалено из схемы: %s")
   (wh-msg-schema-reset         . "Схема полей склада сброшена к значениям по умолчанию.")
   (wh-msg-search-applied       . "Фильтр применён: найдено %d поз.")
   (wh-msg-search-cleared       . "Фильтр поиска сброшен.")
   (wh-confirm-delete-item      . "Удалить позицию «%s» со склада? ")
   (wh-confirm-delete-field     . "Удалить поле «%s» из схемы? Существующие данные в items.rec сохранятся. ")
   (wh-confirm-reset-schema     . "Сбросить схему полей к значениям по умолчанию? ")
   (wh-err-price-for-balance    . "Для отражения в балансе укажите положительную цену покупки")
   (wh-err-asset-acct-required  . "Укажите счёт актива для отражения в балансе")
   (wh-err-tx-failed            . "Позиция сохранена, но не удалось записать проводку hledger: %s")
   (wh-err-invalid-field-key    . "Ключ поля не может быть пустым или содержать ':' и переносы строк")
   (wh-err-duplicate-field-key  . "Поле с ключом «%s» уже существует в схеме")
   (wh-err-cannot-delete-req    . "Основное поле названия вещи нельзя удалить.")
   (wh-err-item-not-found       . "Позиция не найдена.")
   (wh-err-vault-locked         . "Сначала разблокируйте хранилище.")
   ;; Help
   (wh-help-title               . "Справка: Склад и имущество")
   (wh-help-body                . "Учёт вещей, имущества и запасов в человекочитаемом текстовом формате Ключ: Значение (warehouse/items.rec) внутри зашифрованного хранилища.\n\nГорячие клавиши:\n  [a]  Добавить позицию (с опциональной проводкой в баланс)\n  [f]  Конструктор булева поиска (И / ИЛИ / НЕ)\n  [x]  Сбросить активный фильтр поиска\n  [c]  Настроить схему полей (добавление, удаление, порядок)\n  [v]  Переключить диаграмму капитализации (Вещи / Типы / Места)\n  [o]  Переключить сортировку (Стоимость / Название / Дата / Срок)\n  [B]  Переключить авто-связь с балансом по умолчанию\n  [1-9] Открыть карточку позиции из списка\n\nАмортизация рассчитывается точно через Calc (SLN, SYD, DDB) по сроку службы в месяцах.\nПри включённой связи с балансом создаётся проводка hledger с мягким тегом `; asset:<id>'.")))

;;; Internal Module State

(defvar leff-mod-warehouse--active-query nil
  "Currently active Boolean search query plist, or nil when unfiltered.")

(defvar leff-mod-warehouse--chart-mode 'items
  "Active capitalization chart grouping: `items', `type', or `location'.")

(defvar leff-mod-warehouse--sort-mode 'value-desc
  "Active sort order: `value-desc', `name-asc', `date-desc', or `life-asc'.")

(defvar leff-mod-warehouse--current-item-id nil
  "Item ID currently displayed in the item card view.")

(defvar leff-mod-warehouse--id-counter 0
  "Monotonic session counter used to guarantee unique item IDs.")

(defconst leff-mod-warehouse--id-aliases
  '("ID" "Id" "id" "ИД" "Ид")
  "Recognized `Key: Value' aliases for the stable item identifier.")

(defconst leff-mod-warehouse--builtin-field-defs
  '((:role name
     :label-key wh-field-name
     :type text
     :required t
     :aliases ("Item" "Name" "Вещь" "Название"))
    (:role type
     :label-key wh-field-type
     :type autocomplete
     :required nil
     :aliases ("Type" "Category" "Тип" "ТипВещи"))
    (:role kind
     :label-key wh-field-kind
     :type autocomplete
     :required nil
     :aliases ("Kind" "Subtype" "Вид" "ВидВещи"))
    (:role quantity
     :label-key wh-field-quantity
     :type number
     :required nil
     :aliases ("Quantity" "Qty" "Количество" "Кол-во"))
    (:role unit
     :label-key wh-field-unit
     :type autocomplete
     :required nil
     :aliases ("Unit" "Единица" "Ед"))
    (:role location
     :label-key wh-field-location
     :type autocomplete
     :required nil
     :aliases ("Location" "Place" "Место" "МестоВещи" "МестоХранения"))
    (:role purchase-price
     :label-key wh-field-purchase-price
     :type number
     :required nil
     :aliases ("PurchasePrice" "Price" "ЦенаПокупки" "Цена"))
    (:role currency
     :label-key wh-field-currency
     :type autocomplete
     :required nil
     :aliases ("Currency" "Валюта"))
    (:role purchase-date
     :label-key wh-field-purchase-date
     :type date
     :required nil
     :aliases ("PurchaseDate" "Date" "ДатаПокупки" "Дата"))
    (:role useful-life
     :label-key wh-field-useful-life
     :type number
     :required nil
     :aliases ("UsefulLife" "Life" "LifeMonths" "СрокПолезногоИспользования" "СрокМес"))
    (:role depreciation-method
     :label-key wh-field-depr-method
     :type choice
     :required nil
     :aliases ("DepreciationMethod" "Depreciation" "МетодАмортизации" "Амортизация"))
    (:role description
     :label-key wh-field-description
     :type multiline
     :required nil
     :aliases ("Description" "Описание"))
    (:role notes
     :label-key wh-field-notes
     :type multiline
     :required nil
     :aliases ("Notes" "Note" "Примечания" "Примечание")))
  "Built-in default field specifications for warehouse records.")

;;; Field Schema Management

(defun leff-mod-warehouse-default-schema ()
  "Return a fresh copy of the default warehouse field schema."
  (mapcar #'copy-sequence leff-mod-warehouse--builtin-field-defs))

(defun leff-mod-warehouse--field-key (field)
  "Return the active human-readable `Key' string for schema FIELD."
  (let ((explicit (plist-get field :key))
        (lbl-key (plist-get field :label-key)))
    (cond
     ((and (stringp explicit) (not (string-empty-p (string-trim explicit))))
      (string-trim explicit))
     (lbl-key (leff-t lbl-key))
     ((plist-get field :role) (symbol-name (plist-get field :role)))
     (t "Field"))))

(defun leff-mod-warehouse--field-aliases (field)
  "Return all recognized key names for schema FIELD."
  (let ((primary (leff-mod-warehouse--field-key field))
        (aliases (plist-get field :aliases))
        (role (plist-get field :role))
        (out nil))
    (push primary out)
    (dolist (a aliases)
      (when (and (stringp a) (not (member a out)))
        (push a out)))
    (when role
      (let ((builtin (cl-find role leff-mod-warehouse--builtin-field-defs
                              :key (lambda (f) (plist-get f :role)))))
        (when builtin
          (dolist (a (plist-get builtin :aliases))
            (when (and (stringp a) (not (member a out)))
              (push a out))))))
    (nreverse out)))

(defun leff-mod-warehouse--schema-valid-p (obj)
  "Return non-nil if OBJ is a non-empty list of field spec plists."
  (and (listp obj)
       (consp obj)
       (seq-every-p (lambda (f)
                      (and (listp f)
                           (or (stringp (plist-get f :key))
                               (symbolp (plist-get f :label-key))
                               (symbolp (plist-get f :role)))))
                    obj)))

(defun leff-mod-warehouse--read-schema-from-vault ()
  "Read persisted warehouse field schema from `leff-vault', or nil."
  (when (and (leff-vault-unlocked-p)
             (leff-vault-exists-p leff-mod-warehouse-schema-path))
    (condition-case nil
        (let* ((raw (leff-vault-read-string leff-mod-warehouse-schema-path))
               (data (when (and (stringp raw)
                                (not (string-empty-p (string-trim raw))))
                       (car (read-from-string raw)))))
          (when (leff-mod-warehouse--schema-valid-p data)
            data))
      (error nil))))

(defun leff-mod-warehouse-get-schema ()
  "Return the active warehouse field schema list.
Reads from `leff-settings' (`:warehouse-schema'), falling back to
`warehouse/schema.eld' in `leff-vault' and then to defaults."
  (let ((from-settings (leff-ui-get-setting :warehouse-schema nil)))
    (cond
     ((leff-mod-warehouse--schema-valid-p from-settings)
      from-settings)
     (t
      (let ((from-vault (leff-mod-warehouse--read-schema-from-vault)))
        (if from-vault
            (progn
              (leff-ui-set-setting :warehouse-schema from-vault t)
              from-vault)
          (leff-mod-warehouse-default-schema)))))))

(defun leff-mod-warehouse-save-schema (schema)
  "Save SCHEMA to `leff-settings' and persist it via `leff-vault'."
  (unless (leff-mod-warehouse--schema-valid-p schema)
    (error "%s" (leff-t 'wh-err-invalid-field-key)))
  (leff-ui-set-setting :warehouse-schema schema)
  (when (leff-vault-unlocked-p)
    (let ((print-length nil)
          (print-level nil))
      (leff-vault-write-string
       leff-mod-warehouse-schema-path
       (concat ";; LEFF Warehouse Field Schema\n"
               (prin1-to-string schema)
               "\n"))))
  (leff-bus-publish :asset-changed (list :action 'schema-updated))
  schema)

(defun leff-mod-warehouse--find-field-by-role (role &optional schema)
  "Find field spec with semantic ROLE in SCHEMA."
  (cl-find role (or schema (leff-mod-warehouse-get-schema))
           :key (lambda (f) (plist-get f :role))))

(defun leff-mod-warehouse--find-field-by-key (key &optional schema)
  "Find field spec matching KEY (case-insensitive) in SCHEMA."
  (let ((needle (downcase (string-trim (format "%s" (or key "")))))
        (fields (or schema (leff-mod-warehouse-get-schema))))
    (cl-find-if
     (lambda (f)
       (cl-some (lambda (alias)
                  (string= (downcase alias) needle))
                (leff-mod-warehouse--field-aliases f)))
     fields)))

(defun leff-mod-warehouse--key-is-id-p (key)
  "Return non-nil if KEY is one of the recognized item ID keys."
  (let ((low (downcase (string-trim (or key "")))))
    (cl-some (lambda (a) (string= (downcase a) low))
             leff-mod-warehouse--id-aliases)))

(defun leff-mod-warehouse--validate-field-key (key)
  "Validate custom field KEY string and return trimmed string or nil."
  (when (stringp key)
    (let ((trimmed (string-trim key)))
      (when (and (not (string-empty-p trimmed))
                 (not (string-match-p "[:\r\n]" trimmed))
                 (not (leff-mod-warehouse--key-is-id-p trimmed)))
        trimmed))))

(defun leff-mod-warehouse-add-schema-field (key type &optional required)
  "Add a custom field with KEY, TYPE, and optional REQUIRED flag."
  (let ((clean-key (leff-mod-warehouse--validate-field-key key)))
    (unless clean-key
      (error "%s" (leff-t 'wh-err-invalid-field-key)))
    (let ((schema (copy-sequence (leff-mod-warehouse-get-schema))))
      (when (leff-mod-warehouse--find-field-by-key clean-key schema)
        (error "%s" (leff-t 'wh-err-duplicate-field-key clean-key)))
      (let* ((eff-type (if (memq type '(text multiline number date autocomplete))
                           type
                         'text))
             (spec (list :key clean-key
                         :role nil
                         :type eff-type
                         :required (not (null required))
                         :aliases (list clean-key))))
        (setq schema (append schema (list spec)))
        (leff-mod-warehouse-save-schema schema)))))

(defun leff-mod-warehouse-remove-schema-field (key)
  "Remove field matching KEY from the warehouse field schema."
  (let* ((schema (leff-mod-warehouse-get-schema))
         (target (leff-mod-warehouse--find-field-by-key key schema)))
    (when target
      (when (eq (plist-get target :role) 'name)
        (error "%s" (leff-t 'wh-err-cannot-delete-req)))
      (let ((updated (cl-remove target schema :test #'eq)))
        (leff-mod-warehouse-save-schema updated)))))

(defun leff-mod-warehouse--move-schema-field (index delta)
  "Move schema field at INDEX by DELTA (-1 or +1) and persist."
  (let* ((schema (copy-sequence (leff-mod-warehouse-get-schema)))
         (len (length schema))
         (target (+ index delta)))
    (when (and (>= index 0) (< index len)
               (>= target 0) (< target len))
      (let ((a (nth index schema))
            (b (nth target schema)))
        (setf (nth index schema) b)
        (setf (nth target schema) a)
        (leff-mod-warehouse-save-schema schema)))))

;;; Human-Readable `Key: Value' Record Parser and Serializer

(defun leff-mod-warehouse--generate-id (name existing-ids)
  "Generate a unique ASCII item ID suitable for `; asset:<id>'."
  (let* ((date-part (replace-regexp-in-string "-" "" (leff-time-today-iso)))
         (slug-raw (downcase (replace-regexp-in-string
                              "[^a-zA-Z0-9]+" "-" (or name ""))))
         (slug (replace-regexp-in-string "\\`-\\|-\\'" "" slug-raw))
         (short-slug (if (> (length slug) 14) (substring slug 0 14) slug))
         (prefix (if (string-empty-p short-slug)
                     (format "wh-%s" date-part)
                   (format "wh-%s-%s" date-part short-slug)))
         (candidate nil))
    (while (or (null candidate) (member candidate existing-ids))
      (setq leff-mod-warehouse--id-counter (1+ leff-mod-warehouse--id-counter))
      (setq candidate (format "%s-%03d" prefix leff-mod-warehouse--id-counter)))
    candidate))

(defun leff-mod-warehouse--deterministic-fallback-id (fields index)
  "Compute a stable fallback ASCII ID for records lacking `ID:'."
  (let* ((seed (mapconcat (lambda (pair)
                            (concat (car pair) "=" (cdr pair)))
                          fields "|"))
         (hash (substring (secure-hash 'sha256 seed) 0 8)))
    (format "wh-%03d-%s" (1+ index) hash)))

(defun leff-mod-warehouse-parse-rec (text)
  "Parse `Key: Value' block TEXT into a list of item plists.
Records are separated by one or more blank lines.  Comment lines
starting with `#' are ignored.  Multi-line values may continue on
subsequent lines prefixed with `+ ' (or `+' for a blank line) or
leading spaces.

Each returned item is a plist `(:id STRING :fields ((KEY . VAL) ...))'."
  (if (or (null text) (not (stringp text)) (string-empty-p (string-trim text)))
      nil
    (let* ((normalized (replace-regexp-in-string "\r\n?" "\n" text))
           (lines (split-string normalized "\n"))
           (records nil)
           (cur-fields nil)
           (cur-id nil)
           (flush-record
            (lambda ()
              (when (or cur-fields cur-id)
                (let* ((ordered (nreverse cur-fields))
                       (eff-id (or cur-id
                                   (leff-mod-warehouse--deterministic-fallback-id
                                    ordered (length records)))))
                  (push (list :id eff-id :fields ordered) records))
                (setq cur-fields nil
                      cur-id nil)))))
      (dolist (line lines)
        (cond
         ;; Blank line separates blocks
         ((string-match-p "\\`[ \t]*\\'" line)
          (funcall flush-record))
         ;; Top-level comment line
         ((and (null cur-fields) (null cur-id)
               (string-match-p "\\`[ \t]*#" line))
          nil)
         ;; Continuation line: `+ text', bare `+', or indented continuation
         ((and cur-fields
               (or (string-prefix-p "+ " line)
                   (string= line "+")
                   (string-match-p "\\`[ \t]+[^ \t]" line)))
          (let* ((cont (cond
                        ((string= line "+") "")
                        ((string-prefix-p "+ " line) (substring line 2))
                        (t (string-trim-left line))))
                 (prev (car cur-fields)))
            (setcdr prev (concat (cdr prev) "\n" cont))))
         ;; Standard `Key: Value' line (split on first colon)
         ((string-match "\\`\\([^:]+\\):[ \t]*\\(.*\\)\\'" line)
          (let ((k (string-trim (match-string 1 line)))
                (v (string-trim-right (match-string 2 line))))
            (unless (or (string-empty-p k) (string-empty-p (string-trim v)))
              (if (leff-mod-warehouse--key-is-id-p k)
                  (setq cur-id (string-trim v))
                (let ((existing (assoc k cur-fields)))
                  (if existing
                      (setcdr existing (concat (cdr existing) "\n" v))
                    (push (cons k v) cur-fields)))))))
         ;; Ignore comments inside blocks
         ((string-match-p "\\`[ \t]*#" line)
          nil)))
      (funcall flush-record)
      (nreverse records))))

(defun leff-mod-warehouse--format-field-line (key value)
  "Format non-empty KEY and VALUE as `Key: Value' with continuations."
  (let* ((clean-key (replace-regexp-in-string "[:\r\n]+" " " (string-trim key)))
         (norm-val (replace-regexp-in-string "\r\n?" "\n" value))
         (trimmed-val (string-trim norm-val)))
    (unless (or (string-empty-p clean-key) (string-empty-p trimmed-val))
      (let ((val-lines (split-string trimmed-val "\n")))
        (concat clean-key ": " (car val-lines)
                (mapconcat (lambda (extra)
                             (if (string-empty-p extra)
                                 "\n+"
                               (concat "\n+ " extra)))
                           (cdr val-lines)
                           ""))))))

(defun leff-mod-warehouse-format-rec (items &optional schema)
  "Serialize ITEMS into `Key: Value' blocks separated by blank lines.
Empty fields are never written.  Fields present in SCHEMA are ordered
first, followed by any preserved extra custom fields."
  (let ((active-schema (or schema (leff-mod-warehouse-get-schema)))
        (blocks nil))
    (dolist (item items)
      (let* ((id (plist-get item :id))
             (fields (plist-get item :fields))
             (consumed (make-hash-table :test 'equal))
             (lines nil))
        ;; Write stable ID first when present
        (when (and (stringp id) (not (string-empty-p (string-trim id))))
          (let ((id-line (leff-mod-warehouse--format-field-line "ID" id)))
            (when id-line (push id-line lines))))
        ;; Write fields matching schema order
        (dolist (fspec active-schema)
          (let* ((aliases (leff-mod-warehouse--field-aliases fspec))
                 (matched (cl-find-if
                           (lambda (pair)
                             (and (not (gethash (car pair) consumed))
                                  (cl-some (lambda (a)
                                             (string= (downcase a)
                                                      (downcase (car pair))))
                                           aliases)))
                           fields)))
            (when matched
              (puthash (car matched) t consumed)
              (let ((line (leff-mod-warehouse--format-field-line
                           (car matched) (cdr matched))))
                (when line (push line lines))))))
        ;; Preserve any extra/custom fields not currently in schema
        (dolist (pair fields)
          (unless (gethash (car pair) consumed)
            (let ((line (leff-mod-warehouse--format-field-line
                         (car pair) (cdr pair))))
              (when line (push line lines)))))
        (when lines
          (push (mapconcat #'identity (nreverse lines) "\n") blocks))))
    (if blocks
        (concat (mapconcat #'identity (nreverse blocks) "\n\n") "\n")
      "")))

;;; Vault Persistence (Strictly via `leff-vault')

(defun leff-mod-warehouse-load-items ()
  "Load all warehouse items from vault via `leff-vault'.
Returns a list of item plists, or nil if the file does not yet exist."
  (unless (leff-vault-unlocked-p)
    (error "%s" (leff-t 'wh-err-vault-locked)))
  (if (leff-vault-exists-p leff-mod-warehouse-items-path)
      (leff-mod-warehouse-parse-rec
       (leff-vault-read-string leff-mod-warehouse-items-path))
    nil))

(defun leff-mod-warehouse-save-items (items &optional action item-id)
  "Persist ITEMS to `leff-mod-warehouse-items-path' via `leff-vault'.
Publishes `:asset-changed' on `leff-bus' with ACTION and ITEM-ID."
  (unless (leff-vault-unlocked-p)
    (error "%s" (leff-t 'wh-err-vault-locked)))
  (let ((serialized (leff-mod-warehouse-format-rec
                     items (leff-mod-warehouse-get-schema))))
    (leff-vault-write-string leff-mod-warehouse-items-path serialized)
    (leff-bus-publish :asset-changed
                      (list :action (or action 'saved)
                            :id item-id
                            :count (length items)))
    items))

;;; Item Field Accessors

(defun leff-mod-warehouse-item-field (item key-or-role &optional schema)
  "Get string value of KEY-OR-ROLE from ITEM, or nil if absent.
KEY-OR-ROLE may be a semantic role symbol (such as `name', `quantity',
`purchase-price', `location') or a field key string.  SCHEMA overrides
the active warehouse field schema."
  (cond
   ((or (eq key-or-role 'id)
        (and (stringp key-or-role) (leff-mod-warehouse--key-is-id-p key-or-role)))
    (plist-get item :id))
   (t
    (let* ((fields (plist-get item :fields))
           (active-schema (or schema (leff-mod-warehouse-get-schema)))
           (fspec (cond
                   ((symbolp key-or-role)
                    (or (leff-mod-warehouse--find-field-by-role
                         key-or-role active-schema)
                        (cl-find key-or-role leff-mod-warehouse--builtin-field-defs
                                 :key (lambda (f) (plist-get f :role)))))
                   ((stringp key-or-role)
                    (leff-mod-warehouse--find-field-by-key
                     key-or-role active-schema))
                   (t nil)))
           (candidates (if fspec
                           (leff-mod-warehouse--field-aliases fspec)
                         (list (format "%s" key-or-role))))
           (found (cl-find-if
                   (lambda (pair)
                     (cl-some (lambda (alias)
                                (string= (downcase alias)
                                         (downcase (car pair))))
                              candidates))
                   fields)))
      (when (and found (stringp (cdr found))
                 (not (string-empty-p (string-trim (cdr found)))))
        (string-trim (cdr found)))))))

(defun leff-mod-warehouse--collect-field-values (items role-or-key &optional schema)
  "Collect sorted unique non-empty values for ROLE-OR-KEY across ITEMS."
  (let ((vals nil))
    (dolist (it items)
      (let ((v (leff-mod-warehouse-item-field it role-or-key schema)))
        (when (and v (not (string-empty-p v)) (not (member v vals)))
          (push v vals))))
    (sort vals #'string<)))

;;; Exact Valuation, Depreciation, and Capitalization Engine

(defun leff-mod-warehouse--normalize-depr-method (raw)
  "Normalize depreciation method RAW string or symbol.
Returns `straight-line', `sum-of-years', `declining', `none', or nil."
  (cond
   ((null raw) nil)
   ((memq raw '(straight-line sln)) 'straight-line)
   ((memq raw '(sum-of-years syd)) 'sum-of-years)
   ((memq raw '(declining ddb)) 'declining)
   ((eq raw 'none) 'none)
   ((stringp raw)
    (let ((s (downcase (string-trim raw))))
      (cond
       ((string-empty-p s) nil)
       ((member s '("none" "no" "нет" "без амортизации" "0")) 'none)
       ((or (member s '("straight-line" "sln" "linear" "линейный"))
            (string-match-p "sln\\|straight\\|линейн" s))
        'straight-line)
       ((or (member s '("sum-of-years" "syd" "сумма чисел лет"))
            (string-match-p "syd\\|sum-of-years\\|сумм" s))
        'sum-of-years)
       ((or (member s '("declining" "ddb" "double-declining" "уменьшаемого остатка"))
            (string-match-p "ddb\\|declin\\|уменьш" s))
        'declining)
       (t nil))))
   (t nil)))

(defun leff-mod-warehouse--depr-method-label (method)
  "Return localized human-readable label for depreciation METHOD."
  (cond
   ((eq method 'straight-line) (leff-t 'wh-depr-sln))
   ((eq method 'sum-of-years) (leff-t 'wh-depr-syd))
   ((eq method 'declining) (leff-t 'wh-depr-ddb))
   (t (leff-t 'wh-depr-none))))

(defun leff-mod-warehouse--elapsed-months (start-date end-date)
  "Return full months elapsed between START-DATE and END-DATE (>= 0).
Both dates are `(YEAR MONTH DAY)' lists from `leff-time-parse-date'."
  (if (or (null start-date) (null end-date))
      0
    (let* ((y1 (nth 0 start-date))
           (m1 (nth 1 start-date))
           (d1 (nth 2 start-date))
           (y2 (nth 0 end-date))
           (m2 (nth 1 end-date))
           (d2 (nth 2 end-date))
           (raw (+ (* (- y2 y1) 12)
                   (- m2 m1)
                   (if (< d2 d1) -1 0))))
      (max 0 raw))))

(defun leff-mod-warehouse--parse-positive-int (raw)
  "Parse RAW into an exact positive integer via `leff-math', or nil."
  (when raw
    (let ((num (leff-math-parse raw t)))
      (when (and num
                 (leff-math-pos-p num)
                 (leff-math-equal-p num (leff-math-round num 0)))
        (let ((n (string-to-number (leff-math-format num 0 "" "."))))
          (when (and (integerp n) (> n 0))
            n))))))

(defun leff-mod-warehouse--calc-to-storage-string (val)
  "Format Calc number VAL as a compact string without trailing zeros."
  (cond
   ((null val) nil)
   ((stringp val) (string-trim val))
   ((leff-math-number-p val)
    (cond
     ((leff-math-equal-p val (leff-math-round val 0))
      (leff-math-format val 0 "" "."))
     ((leff-math-equal-p val (leff-math-round val 2))
      (leff-math-format val 2 "" "."))
     (t
      (let ((s (leff-math-format val 6 "" ".")))
        (if (string-match-p "\\." s)
            (replace-regexp-in-string "\\.?0+\\'" "" s)
          s)))))
   (t (format "%s" val))))

(defun leff-mod-warehouse--format-money (val &optional currency)
  "Format exact Calc number VAL with optional CURRENCY suffix."
  (let* ((num-str (if val (leff-math-format val 2 " " ".") "0.00"))
         (curr (when (stringp currency) (string-trim currency))))
    (if (and curr (not (string-empty-p curr)))
        (concat num-str " " curr)
      num-str)))

(defun leff-mod-warehouse--convert-currency (amount from-curr to-curr)
  "Convert AMOUNT from FROM-CURR to TO-CURR via `leff-hledger-latest-price'.
Returns an exact Calc number or nil when no exchange rate is recorded."
  (let ((from (string-trim (or from-curr "")))
        (to (string-trim (or to-curr ""))))
    (cond
     ((leff-math-zero-p amount) 0)
     ((or (string-empty-p to) (string= from to)) amount)
     ((string-empty-p from) amount)
     (t
      (let ((quote (condition-case nil
                       (leff-hledger-latest-price from to)
                     (error nil))))
        (when quote
          (let ((rate (plist-get quote :amount)))
            (when (and rate (leff-math-pos-p rate))
              (leff-math-mul amount rate)))))))))

(defun leff-mod-warehouse-evaluate-item (item &optional as-of-date target-currency schema)
  "Compute exact valuation and depreciation metrics for ITEM.
AS-OF-DATE defaults to today (`leff-time-today').  TARGET-CURRENCY is
used to compute `:base-current-value' and `:base-gross-value', and
SCHEMA overrides the active field schema.  All arithmetic uses
`leff-math' and `leff-math-depreciation' without native floats."
  (let* ((active-schema (or schema (leff-mod-warehouse-get-schema)))
         (ref-date (cond
                    ((null as-of-date) (leff-time-today))
                    ((stringp as-of-date)
                     (or (leff-time-parse-date as-of-date t) (leff-time-today)))
                    (t as-of-date)))
         (id (plist-get item :id))
         (name (or (leff-mod-warehouse-item-field item 'name active-schema)
                   id ""))
         (itype (leff-mod-warehouse-item-field item 'type active-schema))
         (ikind (leff-mod-warehouse-item-field item 'kind active-schema))
         (loc (leff-mod-warehouse-item-field item 'location active-schema))
         (unit (leff-mod-warehouse-item-field item 'unit active-schema))
         (qty-raw (leff-mod-warehouse-item-field item 'quantity active-schema))
         (qty-parsed (when qty-raw (leff-math-parse qty-raw t)))
         (qty (if (and qty-parsed (not (leff-math-neg-p qty-parsed)))
                  qty-parsed
                1))
         (price-raw (leff-mod-warehouse-item-field item 'purchase-price active-schema))
         (unit-price (when price-raw
                       (let ((p (leff-math-parse price-raw t)))
                         (when (and p (not (leff-math-neg-p p))) p))))
         (default-curr (string-trim (or (leff-ui-get-setting :currency "") "")))
         (currency (or (leff-mod-warehouse-item-field item 'currency active-schema)
                       default-curr))
         (pdate-raw (leff-mod-warehouse-item-field item 'purchase-date active-schema))
         (pdate (when pdate-raw (leff-time-parse-date pdate-raw t)))
         (life-raw (leff-mod-warehouse-item-field item 'useful-life active-schema))
         (life-months (leff-mod-warehouse--parse-positive-int life-raw))
         (method-raw (leff-mod-warehouse-item-field item 'depreciation-method active-schema))
         (parsed-method (leff-mod-warehouse--normalize-depr-method method-raw))
         (eff-method (cond
                      ((eq parsed-method 'none) 'none)
                      (parsed-method parsed-method)
                      (life-months 'straight-line)
                      (t 'none)))
         (gross-value (if unit-price (leff-math-mul unit-price qty) 0))
         (elapsed (if pdate (leff-mod-warehouse--elapsed-months pdate ref-date) 0))
         (current-value gross-value)
         (accum-depr 0)
         (period-depr 0)
         (rem-months (when life-months (max 0 (- life-months elapsed))))
         (rem-pct (when life-months
                    (leff-math-percent rem-months life-months 0))))
    (when (and unit-price
               (leff-math-pos-p gross-value)
               life-months
               (> life-months 0)
               (memq eff-method '(straight-line sum-of-years declining)))
      (let ((depr (leff-math-depreciation
                   gross-value 0 life-months elapsed eff-method)))
        (setq current-value (plist-get depr :book-value)
              accum-depr (plist-get depr :accumulated)
              period-depr (plist-get depr :depreciation))))
    (let* ((depr-pct (if (leff-math-pos-p gross-value)
                         (leff-math-percent accum-depr gross-value 0)
                       0))
           (eff-target (or target-currency default-curr))
           (base-curr-val (leff-mod-warehouse--convert-currency
                           current-value currency eff-target))
           (base-gross-val (leff-mod-warehouse--convert-currency
                            gross-value currency eff-target)))
      (list :item item
            :id id
            :name name
            :type itype
            :kind ikind
            :location loc
            :quantity qty
            :unit unit
            :currency currency
            :unit-price unit-price
            :gross-value gross-value
            :current-value current-value
            :accumulated-depreciation accum-depr
            :period-depreciation period-depr
            :depreciation-pct depr-pct
            :useful-life life-months
            :elapsed-months elapsed
            :remaining-months rem-months
            :remaining-pct rem-pct
            :depreciation-method eff-method
            :purchase-date pdate-raw
            :base-current-value base-curr-val
            :base-gross-value base-gross-val
            :cap-share 0))))

(defun leff-mod-warehouse--detect-primary-currency (evals)
  "Determine primary reporting currency for evaluated items EVALS."
  (let ((setting-curr (string-trim (or (leff-ui-get-setting :currency "") ""))))
    (if (not (string-empty-p setting-curr))
        setting-curr
      (let ((found nil))
        (dolist (ev evals)
          (let ((c (string-trim (or (plist-get ev :currency) ""))))
            (when (and (null found) (not (string-empty-p c)))
              (setq found c))))
        (or found "")))))

(defun leff-mod-warehouse-portfolio-summary (items &optional as-of-date target-currency schema)
  "Compute capitalization summary and per-item shares for ITEMS.
Optional AS-OF-DATE, TARGET-CURRENCY, and SCHEMA override defaults.
Uses `leff-math' for all sums, depreciation, and share percentages."
  (let* ((active-schema (or schema (leff-mod-warehouse-get-schema)))
         (raw-evals (mapcar (lambda (it)
                              (leff-mod-warehouse-evaluate-item
                               it as-of-date target-currency active-schema))
                            items))
         (primary-curr (or (and (stringp target-currency)
                                (not (string-empty-p (string-trim target-currency)))
                                (string-trim target-currency))
                           (leff-mod-warehouse--detect-primary-currency raw-evals)))
         ;; Re-evaluate base values if primary-curr was inferred from items
         (evals (if (and (null target-currency)
                         (not (string-empty-p primary-curr))
                         (string-empty-p
                          (string-trim (or (leff-ui-get-setting :currency "") ""))))
                    (mapcar (lambda (it)
                              (leff-mod-warehouse-evaluate-item
                               it as-of-date primary-curr active-schema))
                            items)
                  raw-evals))
         (curr-totals (make-hash-table :test 'equal))
         (total-current 0)
         (total-gross 0)
         (total-depr 0)
         (unconverted-count 0)
         (by-type (make-hash-table :test 'equal))
         (by-loc (make-hash-table :test 'equal)))
    ;; Aggregate currency totals and base-currency totals
    (dolist (ev evals)
      (let* ((c (string-trim (or (plist-get ev :currency) "")))
             (cval (plist-get ev :current-value))
             (bcur (plist-get ev :base-current-value))
             (bgross (plist-get ev :base-gross-value)))
        (puthash c (leff-math-add (gethash c curr-totals 0) cval) curr-totals)
        (if (and bcur bgross)
            (let ((bdepr (leff-math-sub bgross bcur))
                  (tkey (or (plist-get ev :type) (leff-t 'wh-uncategorized)))
                  (lkey (or (plist-get ev :location) (leff-t 'wh-uncategorized))))
              (setq total-current (leff-math-add total-current bcur)
                    total-gross (leff-math-add total-gross bgross)
                    total-depr (leff-math-add total-depr (leff-math-max 0 bdepr)))
              (puthash tkey (leff-math-add (gethash tkey by-type 0) bcur) by-type)
              (puthash lkey (leff-math-add (gethash lkey by-loc 0) bcur) by-loc))
          (setq unconverted-count (1+ unconverted-count)))))
    ;; Attach exact capitalization share percentage to each evaluated item
    (dolist (ev evals)
      (let* ((bcur (plist-get ev :base-current-value))
             (c (string-trim (or (plist-get ev :currency) "")))
             (cval (plist-get ev :current-value))
             (share (cond
                     ((and bcur (leff-math-pos-p total-current))
                      (leff-math-percent bcur total-current 0))
                     ((leff-math-pos-p (gethash c curr-totals 0))
                      (leff-math-percent cval (gethash c curr-totals 0) 0))
                     (t 0))))
        (plist-put ev :cap-share share)))
    (let ((curr-alist nil)
          (type-alist nil)
          (loc-alist nil)
          (depr-pct (if (leff-math-pos-p total-gross)
                        (leff-math-percent total-depr total-gross 0)
                      0)))
      (maphash (lambda (k v) (push (cons k v) curr-alist)) curr-totals)
      (maphash (lambda (k v)
                 (when (leff-math-pos-p v)
                   (push (cons k v) type-alist)))
               by-type)
      (maphash (lambda (k v)
                 (when (leff-math-pos-p v)
                   (push (cons k v) loc-alist)))
               by-loc)
      (setq curr-alist (sort curr-alist
                             (lambda (a b) (string< (car a) (car b))))
            type-alist (sort type-alist
                             (lambda (a b) (> (leff-math-cmp (cdr a) (cdr b)) 0)))
            loc-alist (sort loc-alist
                            (lambda (a b) (> (leff-math-cmp (cdr a) (cdr b)) 0))))
      (list :items evals
            :count (length evals)
            :currency primary-curr
            :total-current total-current
            :total-gross total-gross
            :total-depreciation total-depr
            :depreciation-pct depr-pct
            :unconverted-count unconverted-count
            :currency-totals curr-alist
            :by-type type-alist
            :by-location loc-alist))))

;;; Boolean Search Engine

(defun leff-mod-warehouse--compare-values (op actual expected)
  "Compare ACTUAL and EXPECTED using operator OP.
Numeric comparisons use `leff-math-cmp'; ISO dates use
`leff-time-compare'; textual operations ignore case."
  (let ((act-str (cond
                  ((null actual) "")
                  ((leff-math-number-p actual)
                   (leff-mod-warehouse--calc-to-storage-string actual))
                  (t (string-trim (format "%s" actual)))))
        (exp-str (string-trim (format "%s" (or expected "")))))
    (cond
     ((eq op 'empty)
      (string-empty-p act-str))
     ((eq op 'contains)
      (if (string-empty-p exp-str)
          t
        (not (null (string-match-p (regexp-quote (downcase exp-str))
                                   (downcase act-str))))))
     ((eq op 'equals)
      (let ((na (leff-math-parse actual t))
            (ne (leff-math-parse exp-str t)))
        (if (and na ne)
            (leff-math-equal-p na ne)
          (string= (downcase act-str) (downcase exp-str)))))
     ((memq op '(gt lt gte lte))
      (let ((na (leff-math-parse actual t))
            (ne (leff-math-parse exp-str t)))
        (cond
         ((and na ne)
          (let ((cmp (leff-math-cmp na ne)))
            (cond
             ((eq op 'gt) (> cmp 0))
             ((eq op 'lt) (< cmp 0))
             ((eq op 'gte) (>= cmp 0))
             ((eq op 'lte) (<= cmp 0)))))
         ((and (leff-time-parse-date act-str t)
               (leff-time-parse-date exp-str t))
          (let ((cmp (leff-time-compare
                      (leff-time-parse-date act-str t)
                      (leff-time-parse-date exp-str t))))
            (cond
             ((eq op 'gt) (> cmp 0))
             ((eq op 'lt) (< cmp 0))
             ((eq op 'gte) (>= cmp 0))
             ((eq op 'lte) (<= cmp 0)))))
         ((and (not (string-empty-p act-str))
               (not (string-empty-p exp-str)))
          (let ((la (downcase act-str))
                (le (downcase exp-str)))
            (cond
             ((eq op 'gt) (string< le la))
             ((eq op 'lt) (string< la le))
             ((eq op 'gte) (not (string< la le)))
             ((eq op 'lte) (not (string< le la))))))
         (t nil))))
     (t nil))))

(defun leff-mod-warehouse-match-condition-p (eval-item cond-spec &optional schema)
  "Return non-nil if evaluated EVAL-ITEM satisfies COND-SPEC.
COND-SPEC is `(:field FIELD :op OP :value VAL :negate BOOL)'.
Optional SCHEMA overrides the active warehouse field schema."
  (let* ((item (plist-get eval-item :item))
         (field (plist-get cond-spec :field))
         (op (or (plist-get cond-spec :op) 'contains))
         (val (or (plist-get cond-spec :value) ""))
         (negate (not (null (plist-get cond-spec :negate))))
         (active-schema (or schema (leff-mod-warehouse-get-schema)))
         (matched
          (cond
           ((or (eq field '__any__) (equal field "__any__"))
            (let ((all-vals (cons (plist-get item :id)
                                  (mapcar #'cdr (plist-get item :fields)))))
              (if (eq op 'empty)
                  (seq-every-p (lambda (v)
                                 (string-empty-p (string-trim (or v ""))))
                               all-vals)
                (cl-some (lambda (v)
                           (leff-mod-warehouse--compare-values op v val))
                         all-vals))))
           ((or (eq field '__current_value__) (equal field "__current_value__"))
            (leff-mod-warehouse--compare-values
             op (plist-get eval-item :current-value) val))
           ((or (eq field '__gross_value__) (equal field "__gross_value__"))
            (leff-mod-warehouse--compare-values
             op (plist-get eval-item :gross-value) val))
           ((or (eq field '__depreciation__) (equal field "__depreciation__"))
            (leff-mod-warehouse--compare-values
             op (plist-get eval-item :accumulated-depreciation) val))
           ((or (eq field '__remaining_months__) (equal field "__remaining_months__"))
            (leff-mod-warehouse--compare-values
             op (plist-get eval-item :remaining-months) val))
           (t
            (let ((actual (leff-mod-warehouse-item-field
                           item field active-schema)))
              (leff-mod-warehouse--compare-values op actual val))))))
    (if negate (not matched) (not (null matched)))))

(defun leff-mod-warehouse-match-query-p (eval-item query &optional schema)
  "Return non-nil if EVAL-ITEM matches Boolean search QUERY.
QUERY is a plist `(:combinator and|or :conditions (COND ...))'."
  (let ((conditions (plist-get query :conditions))
        (comb (or (plist-get query :combinator) 'and)))
    (if (null conditions)
        t
      (if (eq comb 'or)
          (cl-some (lambda (c)
                     (leff-mod-warehouse-match-condition-p
                      eval-item c schema))
                   conditions)
        (seq-every-p (lambda (c)
                       (leff-mod-warehouse-match-condition-p
                        eval-item c schema))
                     conditions)))))

(defun leff-mod-warehouse-filter-items (eval-items query &optional schema)
  "Filter evaluated warehouse items EVAL-ITEMS using Boolean QUERY."
  (if (or (null query) (null (plist-get query :conditions)))
      eval-items
    (seq-filter (lambda (ev)
                  (leff-mod-warehouse-match-query-p ev query schema))
                eval-items)))

(defun leff-mod-warehouse--op-label (op)
  "Return localized label for search operator OP."
  (cond
   ((eq op 'contains) (leff-t 'wh-op-contains))
   ((eq op 'equals) (leff-t 'wh-op-equals))
   ((eq op 'gt) (leff-t 'wh-op-gt))
   ((eq op 'lt) (leff-t 'wh-op-lt))
   ((eq op 'gte) (leff-t 'wh-op-gte))
   ((eq op 'lte) (leff-t 'wh-op-lte))
   ((eq op 'empty) (leff-t 'wh-op-empty))
   (t (format "%s" op))))

(defun leff-mod-warehouse--search-field-label (field schema)
  "Return localized display label for search FIELD using SCHEMA."
  (cond
   ((or (eq field '__any__) (equal field "__any__"))
    (leff-t 'wh-search-any-field))
   ((or (eq field '__current_value__) (equal field "__current_value__"))
    (leff-t 'wh-search-calc-current))
   ((or (eq field '__gross_value__) (equal field "__gross_value__"))
    (leff-t 'wh-search-calc-gross))
   ((or (eq field '__depreciation__) (equal field "__depreciation__"))
    (leff-t 'wh-search-calc-depr))
   ((or (eq field '__remaining_months__) (equal field "__remaining_months__"))
    (leff-t 'wh-search-calc-rem-months))
   (t
    (let ((spec (if (symbolp field)
                    (leff-mod-warehouse--find-field-by-role field schema)
                  (leff-mod-warehouse--find-field-by-key field schema))))
      (if spec (leff-mod-warehouse--field-key spec) (format "%s" field))))))

(defun leff-mod-warehouse--format-query-summary (query schema)
  "Format active Boolean QUERY into a concise summary using SCHEMA."
  (let* ((comb (or (plist-get query :combinator) 'and))
         (joiner (if (eq comb 'or) " OR " " AND "))
         (parts
          (mapcar
           (lambda (c)
             (let ((neg (when (plist-get c :negate)
                          (leff-t 'wh-filter-not-prefix)))
                   (flbl (leff-mod-warehouse--search-field-label
                          (plist-get c :field) schema))
                   (op (plist-get c :op))
                   (val (or (plist-get c :value) "")))
               (if (eq op 'empty)
                   (format "%s(%s %s)" (or neg "") flbl
                           (leff-mod-warehouse--op-label op))
                 (format "%s(%s %s \"%s\")"
                         (or neg "") flbl
                         (leff-mod-warehouse--op-label op) val))))
           (plist-get query :conditions))))
    (mapconcat #'identity parts joiner)))

;;; Balance Integration (`hledger' via `leff-hledger-writer')

(defun leff-mod-warehouse--link-balance-enabled-p ()
  "Return non-nil when warehouse balance link is enabled by default."
  (not (null (leff-ui-get-setting :warehouse-link-balance-p
                                  leff-warehouse-link-balance-p))))

(defun leff-mod-warehouse--toggle-link-balance ()
  "Toggle global `leff-warehouse-link-balance-p' and refresh view."
  (let ((next (not (leff-mod-warehouse--link-balance-enabled-p))))
    (setq leff-warehouse-link-balance-p next)
    (leff-ui-set-setting :warehouse-link-balance-p next)
    (leff-ui-refresh)))

(defun leff-mod-warehouse--asset-account-candidates ()
  "Return autocomplete account candidates for asset accounts."
  (let ((existing (condition-case nil
                      (leff-hledger-list-accounts)
                    (error nil)))
        (out (list leff-mod-warehouse-default-asset-account)))
    (dolist (acct existing)
      (when (and (stringp acct) (not (member acct out)))
        (push acct out)))
    (sort out #'string<)))

(defun leff-mod-warehouse--contra-account-candidates ()
  "Return autocomplete candidates for payment or opening accounts."
  (let ((existing (condition-case nil
                      (leff-hledger-list-accounts)
                    (error nil)))
        (out (list leff-mod-warehouse-default-payment-account
                   leff-mod-warehouse-default-opening-account)))
    (dolist (acct existing)
      (when (and (stringp acct) (not (member acct out)))
        (push acct out)))
    (sort out #'string<)))

(defun leff-mod-warehouse--make-hledger-amount (calc-num currency)
  "Build an `hledger-writer' amount plist from CALC-NUM and CURRENCY."
  (let ((curr (string-trim (or currency ""))))
    (list :quantity calc-num
          :commodity curr
          :side 'right
          :spaced t)))

(defun leff-mod-warehouse--build-balance-tx (item asset-account contra-account &optional schema)
  "Build a balanced `hledger' entry plist for ITEM with `; asset:<id>'.
ASSET-ACCOUNT is debited by gross acquisition cost and CONTRA-ACCOUNT
is credited by the exact negated amount.  SCHEMA overrides defaults."
  (let* ((active-schema (or schema (leff-mod-warehouse-get-schema)))
         (ev (leff-mod-warehouse-evaluate-item item nil nil active-schema))
         (id (plist-get ev :id))
         (name (plist-get ev :name))
         (qty (plist-get ev :quantity))
         (unit (plist-get ev :unit))
         (gross (plist-get ev :gross-value))
         (currency (plist-get ev :currency))
         (date-iso (let ((pdate (plist-get ev :purchase-date)))
                     (if (and pdate (leff-time-parse-date pdate t))
                         (leff-time-format-date (leff-time-parse-date pdate t))
                       (leff-time-today-iso))))
         (desc (if (and unit (not (string-empty-p unit)))
                   (leff-t 'wh-balance-tx-desc-qty
                           name
                           (leff-mod-warehouse--calc-to-storage-string qty)
                           unit)
                 (leff-t 'wh-balance-tx-desc name)))
         (pos-amt (leff-mod-warehouse--make-hledger-amount gross currency))
         (neg-amt (leff-mod-warehouse--make-hledger-amount
                   (leff-math-neg gross) currency))
         (tx (list :date date-iso
                   :description desc
                   :comment (format "asset:%s" id)
                   :postings (list (list :account (string-trim asset-account)
                                         :amount pos-amt)
                                   (list :account (string-trim contra-account)
                                         :amount neg-amt)))))
    ;; Verify syntax with `leff-hledger-format-tx' before returning
    (leff-hledger-format-tx tx)
    tx))

(defun leff-mod-warehouse--post-balance-tx (item asset-account contra-account &optional schema)
  "Create and append an `hledger' entry via `leff-hledger-append-tx'.
Debits ASSET-ACCOUNT and credits CONTRA-ACCOUNT for ITEM using SCHEMA."
  (let ((tx (leff-mod-warehouse--build-balance-tx
             item asset-account contra-account schema)))
    (leff-hledger-append-tx tx)))

;;; Sorting & Chart Aggregation Helpers

(defun leff-mod-warehouse--sort-label (mode)
  "Return localized label for sort MODE."
  (cond
   ((eq mode 'name-asc) (leff-t 'wh-sort-name-asc))
   ((eq mode 'date-desc) (leff-t 'wh-sort-date-desc))
   ((eq mode 'life-asc) (leff-t 'wh-sort-life-asc))
   (t (leff-t 'wh-sort-value-desc))))

(defun leff-mod-warehouse--cycle-sort ()
  "Cycle through warehouse item sort modes and refresh."
  (setq leff-mod-warehouse--sort-mode
        (cond
         ((eq leff-mod-warehouse--sort-mode 'value-desc) 'name-asc)
         ((eq leff-mod-warehouse--sort-mode 'name-asc) 'date-desc)
         ((eq leff-mod-warehouse--sort-mode 'date-desc) 'life-asc)
         (t 'value-desc)))
  (leff-ui-refresh))

(defun leff-mod-warehouse--cycle-chart-mode ()
  "Cycle capitalization chart grouping (`items', `type', `location')."
  (setq leff-mod-warehouse--chart-mode
        (cond
         ((eq leff-mod-warehouse--chart-mode 'items) 'type)
         ((eq leff-mod-warehouse--chart-mode 'type) 'location)
         (t 'items)))
  (leff-ui-refresh))

(defun leff-mod-warehouse--set-chart-mode (mode)
  "Set capitalization chart grouping to MODE and refresh."
  (setq leff-mod-warehouse--chart-mode mode)
  (leff-ui-refresh))

(defun leff-mod-warehouse--sort-evals (evals)
  "Return a sorted copy of evaluated items EVALS per active sort mode."
  (let ((copy (copy-sequence evals)))
    (cond
     ((eq leff-mod-warehouse--sort-mode 'name-asc)
      (sort copy (lambda (a b)
                   (string< (downcase (or (plist-get a :name) ""))
                            (downcase (or (plist-get b :name) ""))))))
     ((eq leff-mod-warehouse--sort-mode 'date-desc)
      (sort copy (lambda (a b)
                   (string< (or (plist-get b :purchase-date) "")
                            (or (plist-get a :purchase-date) "")))))
     ((eq leff-mod-warehouse--sort-mode 'life-asc)
      (sort copy (lambda (a b)
                   (let ((la (plist-get a :remaining-months))
                         (lb (plist-get b :remaining-months)))
                     (cond
                      ((and la lb) (< la lb))
                      (la t)
                      (t nil))))))
     (t
      (sort copy (lambda (a b)
                   (let ((va (or (plist-get a :base-current-value)
                                 (plist-get a :current-value) 0))
                         (vb (or (plist-get b :base-current-value)
                                 (plist-get b :current-value) 0)))
                     (> (leff-math-cmp va vb) 0))))))))

(defun leff-mod-warehouse--truncate (str max-len)
  "Truncate STR to MAX-LEN characters with ASCII ellipsis."
  (let ((s (or str "")))
    (if (and (> max-len 3) (> (length s) max-len))
        (concat (substring s 0 (- max-len 3)) "...")
      s)))

(defun leff-mod-warehouse--build-chart-pairs (summary filtered-evals)
  "Build `leff-charts-bar-chart' pairs from SUMMARY and FILTERED-EVALS."
  (let* ((curr (plist-get summary :currency))
         (max-n (max 2 leff-mod-warehouse-max-chart-items))
         (raw-pairs
          (cond
           ((eq leff-mod-warehouse--chart-mode 'type)
            (plist-get summary :by-type))
           ((eq leff-mod-warehouse--chart-mode 'location)
            (plist-get summary :by-location))
           (t
            (let ((list-out nil))
              (dolist (ev filtered-evals)
                (let ((v (or (plist-get ev :base-current-value)
                             (plist-get ev :current-value) 0)))
                  (when (leff-math-pos-p v)
                    (push (cons (plist-get ev :name) v) list-out))))
              (sort list-out
                    (lambda (a b)
                      (> (leff-math-cmp (cdr a) (cdr b)) 0)))))))
         (top (if (> (length raw-pairs) max-n)
                  (seq-take raw-pairs (1- max-n))
                raw-pairs))
         (rest (when (> (length raw-pairs) max-n)
                 (seq-drop raw-pairs (1- max-n))))
         (pairs nil))
    (dolist (p top)
      (push (list :label (car p)
                  :value (cdr p)
                  :face 'font-lock-keyword-face
                  :unit curr)
            pairs))
    (when rest
      (let ((other-sum (leff-math-sum (mapcar #'cdr rest))))
        (when (leff-math-pos-p other-sum)
          (push (list :label (leff-t 'wh-chart-other)
                      :value other-sum
                      :face 'shadow
                      :unit curr)
                pairs))))
    (nreverse pairs)))

;;; Interactive Forms (`leff-forms')

(defun leff-mod-warehouse--depr-method-options ()
  "Return `:choice' options list for the depreciation method field."
  (list (cons "none" (leff-t 'wh-depr-none))
        (cons "straight-line" (leff-t 'wh-depr-sln))
        (cons "sum-of-years" (leff-t 'wh-depr-syd))
        (cons "declining" (leff-t 'wh-depr-ddb))))

(defun leff-mod-warehouse--schema-field-to-form-spec (fspec sym items schema)
  "Convert schema FSPEC into a `leff-forms' field spec named SYM.
ITEMS and SCHEMA are used to populate autocomplete candidates."
  (let* ((key (leff-mod-warehouse--field-key fspec))
         (role (plist-get fspec :role))
         (ftype (or (plist-get fspec :type) 'text))
         (req (not (null (plist-get fspec :required)))))
    (cond
     ((eq role 'depreciation-method)
      (list :name sym
            :label key
            :type :choice
            :required req
            :options (leff-mod-warehouse--depr-method-options)))
     ((eq ftype 'number)
      (let ((hint (cond
                   ((eq role 'useful-life) (leff-t 'wh-hint-useful-life))
                   ((eq role 'purchase-price) (leff-t 'wh-hint-unit-price))
                   (t nil))))
        (append (list :name sym
                      :label key
                      :type :number
                      :non-negative t
                      :required req)
                (when hint (list :hint hint)))))
     ((eq ftype 'date)
      (list :name sym
            :label key
            :type :date
            :default-today nil
            :required req))
     ((eq ftype 'multiline)
      (list :name sym
            :label key
            :type :text
            :multiline t
            :required req))
     ((eq ftype 'autocomplete)
      (let ((cands (leff-mod-warehouse--collect-field-values
                    items (or role key) schema)))
        (when (eq role 'currency)
          (let ((def-c (string-trim (or (leff-ui-get-setting :currency "") ""))))
            (when (and (not (string-empty-p def-c)) (not (member def-c cands)))
              (push def-c cands))))
        (list :name sym
              :label key
              :type :autocomplete
              :candidates cands
              :required req)))
     (t
      (list :name sym
            :label key
            :type :text
            :required req)))))

(defun leff-mod-warehouse--open-item-form (&optional existing-item)
  "Open a `leff-forms' buffer to add an item or edit EXISTING-ITEM."
  (unless (leff-vault-unlocked-p)
    (user-error "%s" (leff-t 'wh-err-vault-locked)))
  (let* ((edit-p (not (null existing-item)))
         (items (leff-mod-warehouse-load-items))
         (schema (leff-mod-warehouse-get-schema))
         (field-map nil)
         (main-specs nil)
         (extra-specs nil)
         (initial nil)
         (price-sym nil)
         (qty-sym nil)
         (idx 0))
    (dolist (fspec schema)
      (let* ((sym (intern (format "wh-f-%d" idx)))
             (role (plist-get fspec :role))
             (key (leff-mod-warehouse--field-key fspec))
             (spec (leff-mod-warehouse--schema-field-to-form-spec
                    fspec sym items schema))
             (init-val
              (if edit-p
                  (let ((raw (leff-mod-warehouse-item-field
                              existing-item (or role key) schema)))
                    (if (eq role 'depreciation-method)
                        (let ((m (leff-mod-warehouse--normalize-depr-method raw)))
                          (if m (symbol-name m) "none"))
                      raw))
                ;; Defaults for new item
                (cond
                 ((eq role 'quantity) "1")
                 ((eq role 'currency)
                  (let ((c (string-trim (or (leff-ui-get-setting :currency "") ""))))
                    (unless (string-empty-p c) c)))
                 ((eq role 'purchase-date) (leff-time-today-iso))
                 ((eq role 'depreciation-method) "none")
                 (t nil)))))
        (push (cons sym fspec) field-map)
        (when (eq role 'purchase-price) (setq price-sym sym))
        (when (eq role 'quantity) (setq qty-sym sym))
        (when init-val
          (push (cons sym init-val) initial))
        (if (memq role '(name type kind quantity unit location
                              purchase-price currency purchase-date))
            (push spec main-specs)
          (push spec extra-specs))
        (setq idx (1+ idx))))
    (setq field-map (nreverse field-map)
          main-specs (nreverse main-specs)
          extra-specs (nreverse extra-specs))
    ;; Balance link defaults for new item
    (unless edit-p
      (let ((link-def (leff-mod-warehouse--link-balance-enabled-p)))
        (push (cons :link-balance link-def) initial)
        (push (cons :contra-mode 'payment) initial)
        (push (cons :asset-account leff-mod-warehouse-default-asset-account) initial)
        (push (cons :contra-account "") initial)))
    (let* ((sections
            (append
             (list (list :type :section
                         :name 'main-fields
                         :label (leff-t 'wh-sec-main-fields)
                         :fields main-specs))
             (when extra-specs
               (list (list :type :section
                           :name 'extra-fields
                           :label (leff-t 'wh-sec-extra-fields)
                           :collapsible t
                           :collapsed nil
                           :fields extra-specs)))
             (unless edit-p
               (list (list :type :section
                           :name 'balance-link
                           :label (leff-t 'wh-sec-balance-link)
                           :collapsible t
                           :collapsed (not (leff-mod-warehouse--link-balance-enabled-p))
                           :fields
                           (list
                            (list :name :link-balance
                                  :label (leff-t 'wh-balance-checkbox)
                                  :type :checkbox)
                            (list :name :contra-mode
                                  :label (leff-t 'wh-balance-contra-mode)
                                  :type :choice
                                  :style 'radio
                                  :options
                                  (list (cons 'payment (leff-t 'wh-balance-mode-payment))
                                        (cons 'opening (leff-t 'wh-balance-mode-opening))))
                            (list :name :asset-account
                                  :label (leff-t 'wh-balance-asset-acct)
                                  :type :autocomplete
                                  :candidates #'leff-mod-warehouse--asset-account-candidates
                                  :hint (leff-t 'wh-hint-asset-account))
                            (list :name :contra-account
                                  :label (leff-t 'wh-balance-contra-acct)
                                  :type :autocomplete
                                  :candidates #'leff-mod-warehouse--contra-account-candidates
                                  :hint (leff-t 'wh-hint-contra-account))))))))
           (validator
            (lambda (vals)
              (when (and (not edit-p) (leff-forms-get vals :link-balance))
                (let ((errs nil)
                      (raw-price (when price-sym (leff-forms-get vals price-sym)))
                      (raw-qty (when qty-sym (leff-forms-get vals qty-sym)))
                      (asset-acct (string-trim
                                   (or (leff-forms-get vals :asset-account "") ""))))
                  (let* ((p (if raw-price (leff-math-parse raw-price t) nil))
                         (q (if raw-qty (leff-math-parse raw-qty t) 1))
                         (gross (if (and p q) (leff-math-mul p q) 0)))
                    (unless (and p (leff-math-pos-p gross))
                      (push (cons (or price-sym :link-balance)
                                  (leff-t 'wh-err-price-for-balance))
                            errs)))
                  (when (string-empty-p asset-acct)
                    (push (cons :asset-account
                                (leff-t 'wh-err-asset-acct-required))
                          errs))
                  (nreverse errs))))))
      (leff-forms-open
       (if edit-p (leff-t 'wh-edit-title) (leff-t 'wh-add-title))
       sections
       :initial initial
       :validate validator
       :on-submit
       (lambda (vals)
         (let* ((current-items (leff-mod-warehouse-load-items))
                (new-fields nil)
                (handled-keys (make-hash-table :test 'equal)))
           (dolist (pair field-map)
             (let* ((sym (car pair))
                    (fspec (cdr pair))
                    (key (leff-mod-warehouse--field-key fspec))
                    (role (plist-get fspec :role))
                    (raw (leff-forms-get vals sym))
                    (str-val
                     (cond
                      ((null raw) nil)
                      ((leff-math-number-p raw)
                       (leff-mod-warehouse--calc-to-storage-string raw))
                      ((stringp raw)
                       (let ((tr (string-trim raw)))
                         (unless (string-empty-p tr) tr)))
                      (t (format "%s" raw)))))
               ;; Mark all aliases of this schema field as handled
               (dolist (al (leff-mod-warehouse--field-aliases fspec))
                 (puthash (downcase al) t handled-keys))
               ;; Omit default `none' depreciation method to keep records clean
               (when (and (eq role 'depreciation-method)
                          (member (downcase (or str-val "")) '("none" "")))
                 (setq str-val nil))
               (when (and str-val (not (string-empty-p str-val)))
                 (push (cons key str-val) new-fields))))
           ;; Preserve any extra non-schema fields when editing
           (when edit-p
             (dolist (old-pair (plist-get existing-item :fields))
               (unless (gethash (downcase (car old-pair)) handled-keys)
                 (push old-pair new-fields))))
           (setq new-fields (nreverse new-fields))
           (let* ((item-name (or (cdr (assoc (leff-mod-warehouse--field-key
                                              (leff-mod-warehouse--find-field-by-role
                                               'name schema))
                                             new-fields))
                                 ""))
                  (existing-ids (mapcar (lambda (it) (plist-get it :id))
                                        current-items))
                  (item-id (if edit-p
                               (plist-get existing-item :id)
                             (leff-mod-warehouse--generate-id
                              item-name existing-ids)))
                  (record (list :id item-id :fields new-fields))
                  (updated-items
                   (if edit-p
                       (mapcar (lambda (it)
                                 (if (equal (plist-get it :id) item-id)
                                     record
                                   it))
                               current-items)
                     (append current-items (list record)))))
             (leff-mod-warehouse-save-items
              updated-items (if edit-p 'updated 'added) item-id)
             ;; Optional hledger balance entry on add
             (if (and (not edit-p) (leff-forms-get vals :link-balance))
                 (let* ((mode (or (leff-forms-get vals :contra-mode) 'payment))
                        (asset-acct (string-trim
                                     (or (leff-forms-get vals :asset-account "")
                                         leff-mod-warehouse-default-asset-account)))
                        (raw-contra (string-trim
                                     (or (leff-forms-get vals :contra-account "") "")))
                        (contra-acct
                         (if (not (string-empty-p raw-contra))
                             raw-contra
                           (if (eq mode 'opening)
                               leff-mod-warehouse-default-opening-account
                             leff-mod-warehouse-default-payment-account))))
                   (condition-case err
                       (progn
                         (leff-mod-warehouse--post-balance-tx
                          record asset-acct contra-acct schema)
                         (message "%s"
                                  (leff-t 'wh-msg-item-added-linked
                                          item-id item-name)))
                     (error
                      (message "%s"
                               (leff-t 'wh-err-tx-failed
                                       (error-message-string err))))))
               (message "%s"
                        (leff-t (if edit-p 'wh-msg-item-updated 'wh-msg-item-added)
                                item-name)))
             (if edit-p
                 (leff-mod-warehouse-open-item item-id)
               (leff-mod-warehouse-open)))))
       :on-cancel
       (lambda ()
         (if edit-p
             (leff-mod-warehouse-open-item (plist-get existing-item :id))
           (leff-mod-warehouse-open)))))))

;;;###autoload
(defun leff-mod-warehouse-add-item ()
  "Open the form to add a new warehouse item."
  (interactive)
  (leff-mod-warehouse--open-item-form nil))

;;;###autoload
(defun leff-mod-warehouse-edit-item (item-id)
  "Open the form to edit warehouse item with ITEM-ID."
  (interactive "sItem ID: ")
  (let* ((items (leff-mod-warehouse-load-items))
         (found (cl-find item-id items
                         :key (lambda (it) (plist-get it :id))
                         :test #'equal)))
    (unless found
      (user-error "%s" (leff-t 'wh-err-item-not-found)))
    (leff-mod-warehouse--open-item-form found)))

(defun leff-mod-warehouse-delete-item (item-id)
  "Delete warehouse item with ITEM-ID after user confirmation."
  (let* ((items (leff-mod-warehouse-load-items))
         (schema (leff-mod-warehouse-get-schema))
         (found (cl-find item-id items
                         :key (lambda (it) (plist-get it :id))
                         :test #'equal)))
    (unless found
      (user-error "%s" (leff-t 'wh-err-item-not-found)))
    (let ((name (or (leff-mod-warehouse-item-field found 'name schema) item-id)))
      (when (y-or-n-p (leff-t 'wh-confirm-delete-item name))
        (let ((remaining (cl-remove item-id items
                                    :key (lambda (it) (plist-get it :id))
                                    :test #'equal)))
          (leff-mod-warehouse-save-items remaining 'deleted item-id)
          (message "%s" (leff-t 'wh-msg-item-deleted name))
          (leff-mod-warehouse-open))))))

(defun leff-mod-warehouse-post-item-to-balance (item-id)
  "Open a form to post an `hledger' balance entry for ITEM-ID."
  (let* ((items (leff-mod-warehouse-load-items))
         (schema (leff-mod-warehouse-get-schema))
         (found (cl-find item-id items
                         :key (lambda (it) (plist-get it :id))
                         :test #'equal)))
    (unless found
      (user-error "%s" (leff-t 'wh-err-item-not-found)))
    (let* ((ev (leff-mod-warehouse-evaluate-item found nil nil schema))
           (gross (plist-get ev :gross-value)))
      (unless (leff-math-pos-p gross)
        (user-error "%s" (leff-t 'wh-err-price-for-balance)))
      (leff-forms-open
       (leff-t 'wh-post-balance-title)
       (list
        (list :name :contra-mode
              :label (leff-t 'wh-balance-contra-mode)
              :type :choice
              :style 'radio
              :options (list (cons 'payment (leff-t 'wh-balance-mode-payment))
                             (cons 'opening (leff-t 'wh-balance-mode-opening))))
        (list :name :asset-account
              :label (leff-t 'wh-balance-asset-acct)
              :type :autocomplete
              :required t
              :candidates #'leff-mod-warehouse--asset-account-candidates
              :hint (leff-t 'wh-hint-asset-account))
        (list :name :contra-account
              :label (leff-t 'wh-balance-contra-acct)
              :type :autocomplete
              :candidates #'leff-mod-warehouse--contra-account-candidates
              :hint (leff-t 'wh-hint-contra-account)))
       :description (format "%s — %s  (; asset:%s)"
                            (plist-get ev :name)
                            (leff-mod-warehouse--format-money
                             gross (plist-get ev :currency))
                            item-id)
       :initial (list (cons :contra-mode 'opening)
                      (cons :asset-account leff-mod-warehouse-default-asset-account)
                      (cons :contra-account ""))
       :on-submit
       (lambda (vals)
         (let* ((mode (or (leff-forms-get vals :contra-mode) 'opening))
                (asset-acct (string-trim (leff-forms-get vals :asset-account "")))
                (raw-contra (string-trim (or (leff-forms-get vals :contra-account "") "")))
                (contra-acct (if (not (string-empty-p raw-contra))
                                 raw-contra
                               (if (eq mode 'opening)
                                   leff-mod-warehouse-default-opening-account
                                 leff-mod-warehouse-default-payment-account))))
           (leff-mod-warehouse--post-balance-tx found asset-acct contra-acct schema)
           (message "%s" (leff-t 'wh-msg-tx-posted item-id))
           (leff-mod-warehouse-open-item item-id)))
       :on-cancel
       (lambda ()
         (leff-mod-warehouse-open-item item-id))))))

;;; Boolean Search Constructor Form

(defun leff-mod-warehouse--search-field-options (schema)
  "Build `:choice' options for the search field selector from SCHEMA."
  (append
   (list (cons '__any__ (leff-t 'wh-search-any-field)))
   (mapcar (lambda (fspec)
             (let ((key (leff-mod-warehouse--field-key fspec)))
               (cons (or (plist-get fspec :role) key) key)))
           schema)
   (list (cons '__current_value__ (leff-t 'wh-search-calc-current))
         (cons '__gross_value__ (leff-t 'wh-search-calc-gross))
         (cons '__depreciation__ (leff-t 'wh-search-calc-depr))
         (cons '__remaining_months__ (leff-t 'wh-search-calc-rem-months)))))

(defun leff-mod-warehouse--search-op-options ()
  "Build `:choice' options for search comparison operators."
  (list (cons 'contains (leff-t 'wh-op-contains))
        (cons 'equals (leff-t 'wh-op-equals))
        (cons 'gt (leff-t 'wh-op-gt))
        (cons 'lt (leff-t 'wh-op-lt))
        (cons 'gte (leff-t 'wh-op-gte))
        (cons 'lte (leff-t 'wh-op-lte))
        (cons 'empty (leff-t 'wh-op-empty))))

;;;###autoload
(defun leff-mod-warehouse-open-search ()
  "Open the Boolean search constructor form for warehouse inventory."
  (interactive)
  (let* ((schema (leff-mod-warehouse-get-schema))
         (cur-q leff-mod-warehouse--active-query)
         (cur-comb (or (plist-get cur-q :combinator) 'and))
         (cur-conds (or (plist-get cur-q :conditions)
                        (list (list :field '__any__
                                    :op 'contains
                                    :value ""
                                    :negate nil))))
         (init-rows (mapcar (lambda (c)
                              (list (cons :field (or (plist-get c :field) '__any__))
                                    (cons :op (or (plist-get c :op) 'contains))
                                    (cons :value (or (plist-get c :value) ""))
                                    (cons :negate (not (null (plist-get c :negate))))))
                            cur-conds)))
    (leff-forms-open
     (leff-t 'wh-search-title)
     (list
      (list :name :combinator
            :label (leff-t 'wh-search-combinator)
            :type :choice
            :style 'radio
            :options (list (cons 'and (leff-t 'wh-search-comb-and))
                           (cons 'or (leff-t 'wh-search-comb-or))))
      (list :name :conditions
            :label (leff-t 'wh-search-conditions)
            :type :repeat
            :min-items 0
            :add-label (leff-t 'wh-btn-add-condition)
            :fields
            (list
             (list :name :field
                   :label (leff-t 'wh-search-field)
                   :type :choice
                   :options (leff-mod-warehouse--search-field-options schema))
             (list :name :op
                   :label (leff-t 'wh-search-op)
                   :type :choice
                   :options (leff-mod-warehouse--search-op-options))
             (list :name :value
                   :label (leff-t 'wh-search-value)
                   :type :text)
             (list :name :negate
                   :label (leff-t 'wh-search-negate)
                   :type :checkbox))))
     :description (leff-t 'wh-search-desc)
     :submit-label (leff-t 'wh-btn-apply-search)
     :initial (list (cons :combinator cur-comb)
                    (cons :conditions init-rows))
     :on-submit
     (lambda (vals)
       (let* ((comb (or (leff-forms-get vals :combinator) 'and))
              (raw-rows (leff-forms-get vals :conditions))
              (clean-conds nil))
         (dolist (row raw-rows)
           (let* ((f (or (leff-forms-get row :field) '__any__))
                  (op (or (leff-forms-get row :op) 'contains))
                  (val (string-trim (or (leff-forms-get row :value "") "")))
                  (neg (not (null (leff-forms-get row :negate)))))
             (when (or (eq op 'empty) (not (string-empty-p val)))
               (push (list :field f :op op :value val :negate neg)
                     clean-conds))))
         (setq clean-conds (nreverse clean-conds))
         (if (null clean-conds)
             (progn
               (setq leff-mod-warehouse--active-query nil)
               (message "%s" (leff-t 'wh-msg-search-cleared)))
           (setq leff-mod-warehouse--active-query
                 (list :combinator comb :conditions clean-conds))
           (when (leff-vault-unlocked-p)
             (let* ((items (leff-mod-warehouse-load-items))
                    (summary (leff-mod-warehouse-portfolio-summary items nil nil schema))
                    (matched (leff-mod-warehouse-filter-items
                              (plist-get summary :items)
                              leff-mod-warehouse--active-query
                              schema)))
               (message "%s" (leff-t 'wh-msg-search-applied (length matched))))))
         (leff-mod-warehouse-open)))
     :on-cancel #'leff-mod-warehouse-open)))

;;;###autoload
(defun leff-mod-warehouse-clear-search ()
  "Clear the active Boolean search filter and refresh the view."
  (interactive)
  (setq leff-mod-warehouse--active-query nil)
  (message "%s" (leff-t 'wh-msg-search-cleared))
  (leff-mod-warehouse-open))

;;; Schema Configuration Form & View

(defun leff-mod-warehouse--field-type-label (ftype)
  "Return localized label for schema field type FTYPE."
  (cond
   ((eq ftype 'multiline) (leff-t 'wh-ftype-multiline))
   ((eq ftype 'number) (leff-t 'wh-ftype-number))
   ((eq ftype 'date) (leff-t 'wh-ftype-date))
   ((eq ftype 'autocomplete) (leff-t 'wh-ftype-autocomplete))
   ((eq ftype 'choice) (leff-t 'wh-ftype-choice))
   (t (leff-t 'wh-ftype-text))))

(defun leff-mod-warehouse--open-add-field-form ()
  "Open a `leff-forms' dialog to add a custom field to the schema."
  (let ((schema (leff-mod-warehouse-get-schema)))
    (leff-forms-open
     (leff-t 'wh-add-field-title)
     (list
      (list :name :key
            :label (leff-t 'wh-schema-new-key)
            :type :text
            :required t)
      (list :name :type
            :label (leff-t 'wh-schema-new-type)
            :type :choice
            :options (list (cons 'text (leff-t 'wh-ftype-text))
                           (cons 'autocomplete (leff-t 'wh-ftype-autocomplete))
                           (cons 'number (leff-t 'wh-ftype-number))
                           (cons 'date (leff-t 'wh-ftype-date))
                           (cons 'multiline (leff-t 'wh-ftype-multiline))))
      (list :name :required
            :label (leff-t 'wh-schema-new-required)
            :type :checkbox))
     :initial (list (cons :type 'text) (cons :required nil))
     :validate
     (lambda (vals)
       (let* ((raw-key (leff-forms-get vals :key ""))
              (valid-key (leff-mod-warehouse--validate-field-key raw-key)))
         (cond
          ((null valid-key)
           (list (cons :key (leff-t 'wh-err-invalid-field-key))))
          ((leff-mod-warehouse--find-field-by-key valid-key schema)
           (list (cons :key (leff-t 'wh-err-duplicate-field-key valid-key))))
          (t nil))))
     :on-submit
     (lambda (vals)
       (let ((k (string-trim (leff-forms-get vals :key)))
             (tp (or (leff-forms-get vals :type) 'text))
             (req (not (null (leff-forms-get vals :required)))))
         (leff-mod-warehouse-add-schema-field k tp req)
         (message "%s" (leff-t 'wh-msg-field-added k))
         (leff-mod-warehouse-open-schema)))
     :on-cancel #'leff-mod-warehouse-open-schema)))

(defun leff-mod-warehouse--reset-schema ()
  "Reset warehouse field schema to defaults after confirmation."
  (when (y-or-n-p (leff-t 'wh-confirm-reset-schema))
    (leff-mod-warehouse-save-schema (leff-mod-warehouse-default-schema))
    (message "%s" (leff-t 'wh-msg-schema-reset))
    (leff-mod-warehouse-open-schema)))

;;;###autoload
(defun leff-mod-warehouse-open-schema ()
  "Render the warehouse field schema manager inside `*LEFF*'."
  (interactive)
  (let ((bindings (list (cons "a" #'leff-mod-warehouse--open-add-field-form)
                        (cons "r" #'leff-mod-warehouse--reset-schema)
                        (cons "b" #'leff-mod-warehouse-open))))
    (leff-ui-render
     'warehouse-schema
     (leff-t 'wh-schema-title)
     (lambda ()
       (let* ((schema (leff-mod-warehouse-get-schema))
              (len (length schema))
              (idx 0))
         (insert leff-ui-indent)
         (leff-ui-action-button "a" (leff-t 'wh-btn-add-field)
                                #'leff-mod-warehouse--open-add-field-form)
         (insert " ")
         (leff-ui-action-button "r" (leff-t 'wh-btn-reset-schema)
                                #'leff-mod-warehouse--reset-schema)
         (insert " ")
         (leff-ui-action-button "b" (leff-t 'wh-btn-back)
                                #'leff-mod-warehouse-open)
         (insert "\n\n")
         (insert leff-ui-indent
                 (propertize (leff-t 'wh-schema-desc) 'face 'shadow)
                 "\n\n")
         (leff-ui-section-header (leff-t 'wh-sec-schema-fields len))
         (dolist (fspec schema)
           (let* ((cur-idx idx)
                  (key (leff-mod-warehouse--field-key fspec))
                  (role (plist-get fspec :role))
                  (ftype (leff-mod-warehouse--field-type-label
                          (plist-get fspec :type)))
                  (req (plist-get fspec :required))
                  (can-del (not (eq role 'name))))
             (insert (format "%s%2d. %-26s %-22s "
                             leff-ui-indent
                             (1+ cur-idx)
                             (propertize (leff-mod-warehouse--truncate key 25)
                                         'face 'bold)
                             (propertize (leff-mod-warehouse--truncate ftype 21)
                                         'face 'shadow)))
             (if req
                 (insert (propertize (leff-t 'wh-schema-required-tag)
                                     'face 'font-lock-keyword-face)
                         " ")
               (when (null role)
                 (insert (propertize (format "[%s]" (leff-t 'wh-schema-custom-tag))
                                     'face 'success)
                         " ")))
             (when (> cur-idx 0)
               (leff-ui-action-button
                nil (leff-t 'wh-btn-up)
                (lambda ()
                  (leff-mod-warehouse--move-schema-field cur-idx -1)
                  (leff-mod-warehouse-open-schema)))
               (insert " "))
             (when (< cur-idx (1- len))
               (leff-ui-action-button
                nil (leff-t 'wh-btn-down)
                (lambda ()
                  (leff-mod-warehouse--move-schema-field cur-idx 1)
                  (leff-mod-warehouse-open-schema)))
               (insert " "))
             (when can-del
               (leff-ui-action-button
                nil (leff-t 'wh-btn-remove)
                (lambda ()
                  (when (y-or-n-p (leff-t 'wh-confirm-delete-field key))
                    (leff-mod-warehouse-remove-schema-field key)
                    (message "%s" (leff-t 'wh-msg-field-removed key))
                    (leff-mod-warehouse-open-schema)))))
             (insert "\n")
             (setq idx (1+ idx))))
         (insert "\n")))
     bindings)))

;;; Item Detail Card View

(defun leff-mod-warehouse--render-locked ()
  "Render locked-vault notice with quick unlock button."
  (insert leff-ui-indent
          (propertize (leff-t 'wh-vault-locked) 'face 'warning)
          "\n\n")
  (insert leff-ui-indent)
  (leff-ui-action-button
   "u" (leff-t 'wh-btn-unlock)
   (lambda ()
     (leff-vault-unlock)
     (leff-mod-warehouse-open)))
  (insert "\n"))

;;;###autoload
(defun leff-mod-warehouse-open-item (item-id)
  "Render detailed item card for ITEM-ID inside `*LEFF*'."
  (interactive "sItem ID: ")
  (setq leff-mod-warehouse--current-item-id item-id)
  (if (not (leff-vault-unlocked-p))
      (leff-ui-render
       'warehouse-item
       (leff-t 'wh-title)
       #'leff-mod-warehouse--render-locked
       (list (cons "u" (lambda ()
                         (leff-vault-unlock)
                         (leff-mod-warehouse-open-item item-id)))))
    (let* ((items (leff-mod-warehouse-load-items))
           (schema (leff-mod-warehouse-get-schema))
           (summary (when items
                      (leff-mod-warehouse-portfolio-summary items nil nil schema)))
           (ev (when summary
                 (cl-find item-id (plist-get summary :items)
                          :key (lambda (e) (plist-get e :id))
                          :test #'equal)))
           (title (if ev
                      (leff-t 'wh-item-title (plist-get ev :name))
                    (leff-t 'wh-title)))
           (bindings (list (cons "e" (lambda ()
                                       (leff-mod-warehouse-edit-item item-id)))
                           (cons "d" (lambda ()
                                       (leff-mod-warehouse-delete-item item-id)))
                           (cons "p" (lambda ()
                                       (leff-mod-warehouse-post-item-to-balance item-id)))
                           (cons "b" #'leff-mod-warehouse-open))))
      (leff-ui-render
       'warehouse-item
       title
       (lambda ()
         (if (null ev)
             (progn
               (insert leff-ui-indent
                       (propertize (leff-t 'wh-err-item-not-found) 'face 'error)
                       "\n\n")
               (insert leff-ui-indent)
               (leff-ui-action-button "b" (leff-t 'wh-btn-back)
                                      #'leff-mod-warehouse-open)
               (insert "\n"))
           (let* ((item (plist-get ev :item))
                  (curr (plist-get ev :currency))
                  (gross (plist-get ev :gross-value))
                  (cur-val (plist-get ev :current-value))
                  (acc-depr (plist-get ev :accumulated-depreciation))
                  (per-depr (plist-get ev :period-depreciation))
                  (depr-pct (plist-get ev :depreciation-pct))
                  (cap-share (plist-get ev :cap-share))
                  (life (plist-get ev :useful-life))
                  (elapsed (plist-get ev :elapsed-months))
                  (rem (plist-get ev :remaining-months))
                  (rem-pct (plist-get ev :remaining-pct))
                  (method (plist-get ev :depreciation-method)))
             ;; Action bar
             (insert leff-ui-indent)
             (leff-ui-action-button "e" (leff-t 'wh-btn-edit)
                                    (lambda ()
                                      (leff-mod-warehouse-edit-item item-id)))
             (insert " ")
             (when (leff-math-pos-p gross)
               (leff-ui-action-button "p" (leff-t 'wh-btn-post-balance)
                                      (lambda ()
                                        (leff-mod-warehouse-post-item-to-balance item-id)))
               (insert " "))
             (leff-ui-action-button "d" (leff-t 'wh-btn-delete)
                                    (lambda ()
                                      (leff-mod-warehouse-delete-item item-id)))
             (insert " ")
             (leff-ui-action-button "b" (leff-t 'wh-btn-back)
                                    #'leff-mod-warehouse-open)
             (insert "\n\n")
             ;; KPI Cards
             (leff-charts-kpi-cards
              (list
               (list :title (leff-t 'wh-kpi-current-val)
                     :value (leff-mod-warehouse--format-money cur-val curr)
                     :percent (if (leff-math-pos-p gross)
                                  (leff-math-percent cur-val gross 100)
                                100)
                     :face 'success)
               (list :title (leff-t 'wh-kpi-gross-val)
                     :value (leff-mod-warehouse--format-money gross curr)
                     :face 'font-lock-keyword-face)
               (list :title (leff-t 'wh-kpi-cap-share)
                     :value (format "%s%%" (leff-math-format cap-share 1 "" "."))
                     :percent cap-share
                     :face 'font-lock-keyword-face)
               (list :title (leff-t 'wh-kpi-remaining-life)
                     :value (if life
                                (leff-t 'wh-kpi-months-left rem life)
                              (leff-t 'wh-kpi-no-depr))
                     :percent rem-pct
                     :face (cond
                            ((null rem-pct) 'shadow)
                            ((<= (leff-math-cmp rem-pct 20) 0) 'error)
                            ((<= (leff-math-cmp rem-pct 50) 0) 'warning)
                            (t 'success)))))
             ;; Valuation & Depreciation section
             (leff-ui-section-header (leff-t 'wh-sec-valuation))
             (insert (format "%s%-28s %s\n"
                             leff-ui-indent
                             (propertize (leff-t 'wh-lbl-gross-cost) 'face 'shadow)
                             (leff-mod-warehouse--format-money gross curr)))
             (insert (format "%s%-28s %s\n"
                             leff-ui-indent
                             (propertize (leff-t 'wh-lbl-current-val) 'face 'shadow)
                             (propertize (leff-mod-warehouse--format-money cur-val curr)
                                         'face 'bold)))
             (insert (format "%s%-28s %s (%s%%)\n"
                             leff-ui-indent
                             (propertize (leff-t 'wh-lbl-accum-depr) 'face 'shadow)
                             (leff-mod-warehouse--format-money acc-depr curr)
                             (leff-math-format depr-pct 1 "" ".")))
             (when (and life (not (eq method 'none)))
               (insert (format "%s%-28s %s\n"
                               leff-ui-indent
                               (propertize (leff-t 'wh-lbl-method) 'face 'shadow)
                               (leff-mod-warehouse--depr-method-label method)))
               (insert (format "%s%-28s %s\n"
                               leff-ui-indent
                               (propertize (leff-t 'wh-lbl-period-depr) 'face 'shadow)
                               (leff-mod-warehouse--format-money per-depr curr)))
               (insert (format "%s%-28s %s\n"
                               leff-ui-indent
                               (propertize (leff-t 'wh-lbl-elapsed-months) 'face 'shadow)
                               (leff-t 'wh-months-fmt elapsed)))
               (insert (format "%s%-28s %s\n"
                               leff-ui-indent
                               (propertize (leff-t 'wh-lbl-remaining-months) 'face 'shadow)
                               (leff-t 'wh-months-fmt rem))))
             (insert (format "%s%-28s %s\n\n"
                             leff-ui-indent
                             (propertize (leff-t 'wh-lbl-soft-tag) 'face 'shadow)
                             (propertize (format "; asset:%s" item-id)
                                         'face 'font-lock-keyword-face)))
             ;; Key: Value fields section
             (leff-ui-section-header (leff-t 'wh-sec-item-fields))
             (insert (format "%s%-24s %s\n"
                             leff-ui-indent
                             (propertize "ID:" 'face 'shadow)
                             item-id))
             (dolist (pair (plist-get item :fields))
               (let* ((k (car pair))
                      (v (cdr pair))
                      (v-lines (split-string v "\n")))
                 (insert (format "%s%-24s %s\n"
                                 leff-ui-indent
                                 (propertize (concat k ":") 'face 'font-lock-keyword-face)
                                 (car v-lines)))
                 (dolist (extra (cdr v-lines))
                   (insert (format "%s%-24s %s\n" leff-ui-indent "" extra)))))
             (insert "\n"))))
       bindings))))

;;; Main Warehouse View

(defun leff-mod-warehouse--render-item-row (ev index)
  "Render one inventory row for evaluated item EV at 1-based INDEX."
  (let* ((id (plist-get ev :id))
         (name (plist-get ev :name))
         (qty (plist-get ev :quantity))
         (unit (or (plist-get ev :unit) ""))
         (loc (or (plist-get ev :location) "-"))
         (curr (plist-get ev :currency))
         (cur-val (plist-get ev :current-value))
         (cap-share (or (plist-get ev :cap-share) 0))
         (life (plist-get ev :useful-life))
         (rem (plist-get ev :remaining-months))
         (qty-str (string-trim
                   (concat (leff-mod-warehouse--calc-to-storage-string qty)
                           (if (string-empty-p unit) "" (concat " " unit)))))
         (val-str (leff-mod-warehouse--format-money cur-val curr))
         (share-str (format "%5s%%" (leff-math-format cap-share 1 "" ".")))
         (key-str (when (<= index 9) (number-to-string index)))
         (bar-face (cond
                    ((>= (leff-math-cmp cap-share 35) 0) 'font-lock-keyword-face)
                    ((>= (leff-math-cmp cap-share 10) 0) 'success)
                    (t 'shadow))))
    (insert leff-ui-indent)
    (leff-ui-action-button
     key-str
     (format "%-22s" (leff-mod-warehouse--truncate name 22))
     (lambda () (leff-mod-warehouse-open-item id)))
    (insert (format " %-10s %-14s %14s  "
                    (leff-mod-warehouse--truncate qty-str 10)
                    (propertize (leff-mod-warehouse--truncate loc 14) 'face 'shadow)
                    (propertize val-str 'face 'bold)))
    (leff-charts-space-bar cap-share leff-mod-warehouse-bar-width bar-face)
    (insert (propertize (concat " " share-str) 'face 'shadow))
    (when life
      (insert "  "
              (propertize (leff-t 'wh-kpi-months-left rem life)
                          'face (if (<= rem 3) 'warning 'shadow))))
    (insert "  ")
    (leff-ui-action-button
     nil (leff-t 'wh-btn-edit)
     (lambda () (leff-mod-warehouse-edit-item id)))
    (insert " ")
    (leff-ui-action-button
     nil (leff-t 'wh-btn-delete)
     (lambda () (leff-mod-warehouse-delete-item id)))
    (insert "\n")))

;;;###autoload
(defun leff-mod-warehouse-open ()
  "Open the Warehouse & Inventory dashboard view inside `*LEFF*'."
  (interactive)
  (if (not (leff-vault-unlocked-p))
      (leff-ui-render
       'warehouse
       (leff-t 'wh-title)
       #'leff-mod-warehouse--render-locked
       (list (cons "u" (lambda ()
                         (leff-vault-unlock)
                         (leff-mod-warehouse-open)))))
    (let* ((schema (leff-mod-warehouse-get-schema))
           (all-items (leff-mod-warehouse-load-items))
           (summary (leff-mod-warehouse-portfolio-summary
                     all-items nil nil schema))
           (all-evals (plist-get summary :items))
           (filter-active (and leff-mod-warehouse--active-query
                               (plist-get leff-mod-warehouse--active-query :conditions)))
           (filtered-evals (if filter-active
                               (leff-mod-warehouse-filter-items
                                all-evals leff-mod-warehouse--active-query schema)
                             all-evals))
           (sorted-evals (leff-mod-warehouse--sort-evals filtered-evals))
           (bindings
            (list (cons "a" #'leff-mod-warehouse-add-item)
                  (cons "f" #'leff-mod-warehouse-open-search)
                  (cons "x" #'leff-mod-warehouse-clear-search)
                  (cons "c" #'leff-mod-warehouse-open-schema)
                  (cons "v" #'leff-mod-warehouse--cycle-chart-mode)
                  (cons "o" #'leff-mod-warehouse--cycle-sort)
                  (cons "B" #'leff-mod-warehouse--toggle-link-balance))))
      ;; Bind keys 1..9 to the first 9 displayed items
      (let ((k 1))
        (dolist (ev (seq-take sorted-evals 9))
          (let ((item-id (plist-get ev :id)))
            (push (cons (number-to-string k)
                        (lambda () (leff-mod-warehouse-open-item item-id)))
                  bindings))
          (setq k (1+ k))))
      (leff-ui-render
       'warehouse
       (leff-t 'wh-title)
       (lambda ()
         ;; Top toolbar
         (insert leff-ui-indent)
         (leff-ui-action-button "a" (leff-t 'wh-btn-add)
                                #'leff-mod-warehouse-add-item)
         (insert " ")
         (leff-ui-action-button "f" (leff-t 'wh-btn-search)
                                #'leff-mod-warehouse-open-search
                                filter-active)
         (when filter-active
           (insert " ")
           (leff-ui-action-button "x" (leff-t 'wh-btn-clear-search)
                                  #'leff-mod-warehouse-clear-search))
         (insert " ")
         (leff-ui-action-button "c" (leff-t 'wh-btn-schema)
                                #'leff-mod-warehouse-open-schema)
         (insert " ")
         (leff-ui-action-button
          "o" (leff-t 'wh-btn-sort
                      (leff-mod-warehouse--sort-label
                       leff-mod-warehouse--sort-mode))
          #'leff-mod-warehouse--cycle-sort)
         (insert " ")
         (leff-ui-action-button
          "B" (leff-t 'wh-btn-balance-link
                      (if (leff-mod-warehouse--link-balance-enabled-p)
                          (leff-t 'wh-on)
                        (leff-t 'wh-off)))
          #'leff-mod-warehouse--toggle-link-balance
          (leff-mod-warehouse--link-balance-enabled-p))
         (insert "\n\n")
         ;; Active search filter banner
         (when filter-active
           (let ((comb-label (if (eq (plist-get leff-mod-warehouse--active-query
                                                :combinator)
                                     'or)
                                 "OR"
                               "AND")))
             (insert leff-ui-indent
                     (propertize
                      (leff-t 'wh-filter-banner
                              comb-label
                              (length sorted-evals)
                              (length all-evals))
                      'face 'font-lock-keyword-face)
                     "\n"
                     leff-ui-indent
                     (propertize
                      (leff-mod-warehouse--format-query-summary
                       leff-mod-warehouse--active-query schema)
                      'face 'shadow)
                     "\n\n")))
         ;; KPI Cards
         (let* ((view-summary (if filter-active
                                  (leff-mod-warehouse-portfolio-summary
                                   (mapcar (lambda (e) (plist-get e :item))
                                           sorted-evals)
                                   nil (plist-get summary :currency) schema)
                                summary))
                (curr (plist-get view-summary :currency))
                (tot-cur (plist-get view-summary :total-current))
                (tot-gross (plist-get view-summary :total-gross))
                (tot-depr (plist-get view-summary :total-depreciation))
                (depr-pct (plist-get view-summary :depreciation-pct))
                (curr-totals (plist-get view-summary :currency-totals))
                (multi-curr-sub (when (> (length curr-totals) 1)
                                  (leff-t 'wh-kpi-multi-currency
                                          (length curr-totals)))))
           (leff-charts-kpi-cards
            (list
             (list :title (leff-t 'wh-kpi-current-val)
                   :value (leff-mod-warehouse--format-money tot-cur curr)
                   :percent (if (leff-math-pos-p tot-gross)
                                (leff-math-percent tot-cur tot-gross 100)
                              100)
                   :face 'success
                   :subtitle multi-curr-sub)
             (list :title (leff-t 'wh-kpi-gross-val)
                   :value (leff-mod-warehouse--format-money tot-gross curr)
                   :face 'font-lock-keyword-face)
             (list :title (leff-t 'wh-kpi-depreciation)
                   :value (leff-mod-warehouse--format-money tot-depr curr)
                   :percent depr-pct
                   :face (if (>= (leff-math-cmp depr-pct 50) 0)
                             'warning
                           'success)
                   :subtitle (format "%s%%" (leff-math-format depr-pct 1 "" ".")))
             (list :title (leff-t 'wh-kpi-items)
                   :value (number-to-string (length sorted-evals))
                   :percent (if (> (length all-evals) 0)
                                (leff-math-percent (length sorted-evals)
                                                   (length all-evals) 100)
                              0)
                   :face 'font-lock-keyword-face
                   :subtitle (when filter-active
                               (leff-t 'wh-kpi-of-total (length all-evals))))))
           ;; Per-currency summary when multiple currencies exist
           (when (> (length curr-totals) 1)
             (leff-ui-section-header (leff-t 'wh-sec-currency-totals))
             (dolist (cp curr-totals)
               (insert (format "%s%-8s %s\n"
                               leff-ui-indent
                               (propertize (if (string-empty-p (car cp))
                                               "-"
                                             (car cp))
                                           'face 'font-lock-keyword-face)
                               (leff-mod-warehouse--format-money
                                (cdr cp) (car cp)))))
             (insert "\n"))
           ;; Capitalization chart
           (when sorted-evals
             (leff-ui-section-header (leff-t 'wh-sec-capitalization))
             (insert leff-ui-indent)
             (leff-ui-action-button
              nil (leff-t 'wh-chart-mode-items)
              (lambda () (leff-mod-warehouse--set-chart-mode 'items))
              (eq leff-mod-warehouse--chart-mode 'items))
             (insert " ")
             (leff-ui-action-button
              nil (leff-t 'wh-chart-mode-type)
              (lambda () (leff-mod-warehouse--set-chart-mode 'type))
              (eq leff-mod-warehouse--chart-mode 'type))
             (insert " ")
             (leff-ui-action-button
              nil (leff-t 'wh-chart-mode-location)
              (lambda () (leff-mod-warehouse--set-chart-mode 'location))
              (eq leff-mod-warehouse--chart-mode 'location))
             (insert "\n\n")
             (let ((chart-title
                    (cond
                     ((eq leff-mod-warehouse--chart-mode 'type)
                      (leff-t 'wh-chart-title-type))
                     ((eq leff-mod-warehouse--chart-mode 'location)
                      (leff-t 'wh-chart-title-location))
                     (t (leff-t 'wh-chart-title-items))))
                   (chart-pairs (leff-mod-warehouse--build-chart-pairs
                                 view-summary sorted-evals)))
               (leff-charts-bar-chart chart-pairs chart-title))))
         ;; Inventory register
         (leff-ui-section-header
          (leff-t 'wh-sec-inventory (length sorted-evals)))
         (if (null sorted-evals)
             (insert leff-ui-indent
                     (propertize (if filter-active
                                     (leff-t 'wh-empty-search)
                                   (leff-t 'wh-empty-warehouse))
                                 'face 'shadow)
                     "\n\n")
           (let ((idx 1))
             (dolist (ev sorted-evals)
               (leff-mod-warehouse--render-item-row ev idx)
               (setq idx (1+ idx)))
             (insert "\n"))))
       bindings))))

;;; Contextual Help & Event Bus Integration

(defun leff-mod-warehouse--render-help ()
  "Insert contextual help text for warehouse views into `*LEFF*'."
  (leff-ui-section-header (leff-t 'wh-help-title))
  (dolist (line (split-string (leff-t 'wh-help-body) "\n"))
    (insert leff-ui-indent line "\n"))
  (insert "\n"))

(leff-ui-register-help 'warehouse #'leff-mod-warehouse--render-help)
(leff-ui-register-help 'warehouse-item #'leff-mod-warehouse--render-help)
(leff-ui-register-help 'warehouse-schema #'leff-mod-warehouse--render-help)

(defun leff-mod-warehouse--on-settings-changed (&rest _args)
  "Synchronize local state when `:settings-changed' fires on `leff-bus'."
  (let ((link-val (leff-ui-get-setting :warehouse-link-balance-p
                                       leff-warehouse-link-balance-p)))
    (setq leff-warehouse-link-balance-p (not (null link-val)))))

(leff-bus-subscribe :settings-changed #'leff-mod-warehouse--on-settings-changed)

(provide 'leff-mod-warehouse)

;;; leff-mod-warehouse.el ends here
