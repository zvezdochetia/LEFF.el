;;; leff-test-modules.el --- Integration tests for LEFF modules and event bus -*- lexical-binding: t; -*-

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

;; Integration ERT test suite for LEFF application modules and `leff-bus':
;; - `leff-bus': priority pub/sub, one-shot subscriptions, error isolation.
;; - `leff-mod-warehouse': `Key: Value' (`Ключ: значение') persistence via
;;   `leff-vault', custom schema fields, Boolean AND/OR/NOT search, and
;;   `hledger' balance integration checkbox (`t' vs `nil').
;; - `leff-mod-reports': IFRS (`ifrs') and FSBU (`fsbu') financial statements,
;;   exact `leff-math' ratios (Current Ratio, D/E, ROE, OCF/NI), risk flags,
;;   and `:report-updated' event publishing.
;; - `leff-mod-law': temporary directory search with subfolder/extension
;;   filters, exact +/-5 words context extraction, and local reference jumps.
;; - `leff-mod-risk': `leff-bus' cache invalidation, triggering all 5 risk
;;   buckets (`time', `money', `debt', `behavior', `counterparty'), numeric
;;   recommendations, and non-empty `:law-refs'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(eval-and-compile
  (let* ((this-file (or load-file-name buffer-file-name))
         (root-dir (when this-file
                     (file-name-directory
                      (directory-file-name (file-name-directory this-file))))))
    (when root-dir
      (dolist (sub '("" "core" "crypto" "data" "ui" "modules"))
        (let ((dir (expand-file-name sub root-dir)))
          (when (file-directory-p dir)
            (add-to-list 'load-path dir)))))))

(require 'leff-bus)
(require 'leff-i18n)
(require 'leff-math)
(require 'leff-sec)
(require 'leff-time)
(require 'leff-vault)
(require 'leff-hledger-parser)
(require 'leff-hledger-writer)
(require 'leff-forms)
(require 'leff-ui)
(require 'leff-mod-calendar)
(require 'leff-mod-warehouse)
(require 'leff-mod-reports)
(require 'leff-mod-law)
(require 'leff-mod-risk)

;;; Test Environment & Helpers

(defmacro leff-test-modules--with-env (&rest body)
  "Execute BODY in an isolated temporary LEFF vault and event bus."
  (declare (indent 0) (debug t))
  `(let* ((temp-root (make-temp-file "leff-test-modules-" t))
          (vault-dir (expand-file-name "vault" temp-root))
          (leff-vault-directory vault-dir)
          (leff-vault-encrypt-p nil)
          (leff-vault-obfuscate-names-p nil)
          (leff-vault-keyfile-path nil)
          (leff-vault-kdf-iterations 100)
          (leff-sec-key-cache-policy 'session)
          (leff-language 'en)
          (leff-ui-single-window-p nil)
          (leff-warehouse-link-balance-p t)
          (leff-settings (list :currency "EUR"
                               :warehouse-link-balance-p t))
          (leff-hledger-ledger-prefix "ledger/")
          (leff-hledger-balances-path "ledger/balances.eld")
          (leff-hledger-prices-path "ledger/prices.journal")
          (leff-mod-warehouse-items-path "warehouse/items.rec")
          (leff-mod-warehouse-schema-path "warehouse/schema.eld")
          (leff-mod-reports-vault-path "reports/counterparties.eld")
          (leff-mod-calendar-tasks-path "org/tasks.org")
          (leff-mod-calendar-deadlines-path "org/deadlines.org")
          (leff-mod-calendar-state-path "calendar/state.eld"))
     (make-directory vault-dir t)
     (unwind-protect
         (progn
           (leff-time-reset)
           (leff-risk-invalidate-cache)
           (leff-bus-with-temp-bus
             (dolist (ev '(:tx-added :tx-updated :report-updated
                                     :calendar-updated :asset-changed
                                     :settings-changed :vault-locked))
               (leff-bus-subscribe ev #'leff-risk-invalidate-cache -10))
             (leff-vault-unlock "leff-test-passphrase")
             (leff-vault-with-passphrase "leff-test-passphrase"
               ,@body)))
       (leff-vault-lock 'test-cleanup)
       (leff-risk-invalidate-cache)
       (leff-time-reset)
       (when (get-buffer leff-ui-buffer-name)
         (kill-buffer leff-ui-buffer-name))
       (when (file-directory-p temp-root)
         (delete-directory temp-root t)))))

(defun leff-test-modules--wh-form-sym (role)
  "Return the `wh-f-N' form field symbol for warehouse ROLE."
  (let ((idx (cl-position role (leff-mod-warehouse-get-schema)
                          :key (lambda (f) (plist-get f :role)))))
    (should (integerp idx))
    (intern (format "wh-f-%d" idx))))

(defun leff-test-modules--make-tx (date desc acct1 amt1 acct2 amt2
                                        &optional currency comment)
  "Construct a balanced `hledger' transaction plist for testing."
  (let ((curr (or currency "EUR")))
    (list :date date
          :description desc
          :comment comment
          :postings
          (list (list :account acct1
                      :amount (list :quantity (leff-math-parse amt1)
                                    :commodity curr
                                    :side 'right
                                    :spaced t))
                (list :account acct2
                      :amount (list :quantity (leff-math-parse amt2)
                                    :commodity curr
                                    :side 'right
                                    :spaced t))))))

(defun leff-test-modules--report-metric (analysis metric-key)
  "Return exact Calc `:value' for METRIC-KEY from report ANALYSIS."
  (let ((entry (cdr (assq metric-key (plist-get analysis :metrics)))))
    (when (listp entry)
      (plist-get entry :value))))

;;; 1. Event Bus (`leff-bus') Tests

(ert-deftest leff-test-bus-pub-sub-and-priority ()
  "Verify `leff-bus' priority, subscribe-once, unsubscribe, and error isolation."
  (leff-bus-with-temp-bus
    (let ((log nil)
          (leff-bus-log-errors nil))
      (let ((fn-low (lambda (payload) (push (cons 'low payload) log)))
            (fn-high (lambda (payload) (push (cons 'high payload) log)))
            (fn-once (lambda (payload) (push (cons 'once payload) log)))
            (fn-err (lambda (_payload) (error "Simulated handler failure"))))
        (leff-bus-subscribe :tx-added fn-low 10)
        (leff-bus-subscribe :tx-added fn-high -10)
        (leff-bus-subscribe-once :tx-added fn-once 0)
        (leff-bus-subscribe :tx-added fn-err 5)
        (leff-bus-publish :tx-added (list :id "tx-1"))
        ;; High priority (-10) runs before once (0) before low (10); error is isolated
        (should (equal (mapcar #'car (nreverse log)) '(high once low)))
        (should (= (length (leff-bus-errors)) 1))
        ;; Second publish: subscribe-once handler must not fire again
        (setq log nil)
        (leff-bus-unsubscribe :tx-added fn-err)
        (leff-bus-clear-errors)
        (leff-bus-publish :tx-added (list :id "tx-2"))
        (should (equal (mapcar #'car (nreverse log)) '(high low)))
        (should (null (leff-bus-errors)))))))

;;; 2. Warehouse (`leff-mod-warehouse') Tests

(ert-deftest leff-test-warehouse-rec-save-and-read ()
  "Verify `Key: Value' (`Ключ: значение') persistence via `leff-vault'."
  (leff-test-modules--with-env
    (let ((bus-events nil))
      (leff-bus-subscribe :asset-changed
                          (lambda (&rest args) (push (car args) bus-events)))
      (let ((items
             (list
              (list :id "wh-001"
                    :fields '(("Вещь" . "Ноутбук ThinkPad")
                              ("Тип" . "Электроника")
                              ("Количество" . "1")
                              ("ЦенаПокупки" . "1200")
                              ("Валюта" . "EUR")
                              ("Место" . "Кабинет")
                              ("Описание" . "Строка 1\nСтрока 2")
                              ("Примечания" . "   ")))
              (list :id "wh-002"
                    :fields '(("Item" . "Cordless Drill")
                              ("Type" . "Tools")
                              ("Quantity" . "2")
                              ("PurchasePrice" . "150")
                              ("Currency" . "EUR")
                              ("Location" . "Garage"))))))
        (leff-mod-warehouse-save-items items 'added "wh-001")
        (should (leff-vault-exists-p leff-mod-warehouse-items-path))
        ;; Verify raw Key: Value text omits empty fields and uses `+ ' continuations
        (let ((raw (leff-vault-read-string leff-mod-warehouse-items-path)))
          (should (string-match-p "Вещь: Ноутбук ThinkPad" raw))
          (should (string-match-p "\\+ Строка 2" raw))
          (should-not (string-match-p "Примечания:" raw))
          (should (string-match-p "Item: Cordless Drill" raw)))
        ;; Reload and verify semantic field access works across Russian and English keys
        (let ((loaded (leff-mod-warehouse-load-items)))
          (should (= (length loaded) 2))
          (should (equal (leff-mod-warehouse-item-field (nth 0 loaded) 'name)
                         "Ноутбук ThinkPad"))
          (should (equal (leff-mod-warehouse-item-field (nth 0 loaded) 'description)
                         "Строка 1\nСтрока 2"))
          (should (equal (leff-mod-warehouse-item-field (nth 1 loaded) 'location)
                         "Garage")))
        ;; Event bus must receive :asset-changed
        (should (= (length bus-events) 1))
        (should (eq (plist-get (car bus-events) :action) 'added))))))

(ert-deftest leff-test-warehouse-custom-fields ()
  "Verify adding, persisting, reading, and removing custom warehouse schema fields."
  (leff-test-modules--with-env
    (let ((initial-len (length (leff-mod-warehouse-get-schema))))
      (leff-mod-warehouse-add-schema-field "SerialNumber" 'text nil)
      (leff-mod-warehouse-add-schema-field "WarrantyUntil" 'date nil)
      (should (= (length (leff-mod-warehouse-get-schema)) (+ initial-len 2)))
      (should (leff-vault-exists-p leff-mod-warehouse-schema-path))
      ;; Duplicate field must signal an error
      (should-error (leff-mod-warehouse-add-schema-field "SerialNumber" 'text nil))
      ;; Save item with custom fields and reload
      (let ((item (list :id "wh-custom-1"
                        :fields '(("Item" . "Oscilloscope")
                                  ("SerialNumber" . "SN-42-ALPHA")
                                  ("WarrantyUntil" . "2028-12-31")))))
        (leff-mod-warehouse-save-items (list item) 'added "wh-custom-1")
        (let ((reloaded (car (leff-mod-warehouse-load-items))))
          (should (equal (leff-mod-warehouse-item-field reloaded "SerialNumber")
                         "SN-42-ALPHA"))
          (should (equal (leff-mod-warehouse-item-field reloaded "WarrantyUntil")
                         "2028-12-31"))))
      ;; Remove custom field; existing values in items.rec remain readable
      (leff-mod-warehouse-remove-schema-field "SerialNumber")
      (should (= (length (leff-mod-warehouse-get-schema)) (+ initial-len 1)))
      (let ((reloaded (car (leff-mod-warehouse-load-items))))
        (should (equal (leff-mod-warehouse-item-field reloaded "SerialNumber")
                       "SN-42-ALPHA"))))))

(ert-deftest leff-test-warehouse-boolean-search ()
  "Verify Boolean search with AND, OR, and NOT combinations."
  (leff-test-modules--with-env
    (leff-mod-warehouse-add-schema-field "Tag" 'text nil)
    (let* ((items
            (list
             (list :id "i1"
                   :fields '(("Item" . "Workstation")
                             ("Type" . "Electronics")
                             ("Location" . "Office")
                             ("Quantity" . "1")
                             ("PurchasePrice" . "2000")
                             ("Currency" . "EUR")
                             ("Tag" . "insured")))
             (list :id "i2"
                   :fields '(("Item" . "Tablet")
                             ("Type" . "Electronics")
                             ("Location" . "Home")
                             ("Quantity" . "1")
                             ("PurchasePrice" . "600")
                             ("Currency" . "EUR")))
             (list :id "i3"
                   :fields '(("Item" . "Generator")
                             ("Type" . "Tools")
                             ("Location" . "Garage")
                             ("Quantity" . "1")
                             ("PurchasePrice" . "1500")
                             ("Currency" . "EUR")
                             ("Tag" . "insured")))))
           (schema (leff-mod-warehouse-get-schema))
           (summary (leff-mod-warehouse-portfolio-summary items nil "EUR" schema))
           (evals (plist-get summary :items)))
      ;; AND: Type = Electronics AND CurrentValue >= 1000 -> only i1
      (let* ((q-and (list :combinator 'and
                          :conditions
                          (list (list :field 'type :op 'equals :value "Electronics" :negate nil)
                                (list :field '__current_value__ :op 'gte :value "1000" :negate nil))))
             (res (leff-mod-warehouse-filter-items evals q-and schema)))
        (should (equal (mapcar (lambda (e) (plist-get e :id)) res) '("i1"))))
      ;; OR: Location = Garage OR Item contains "Tablet" -> i2, i3
      (let* ((q-or (list :combinator 'or
                         :conditions
                         (list (list :field 'location :op 'equals :value "Garage" :negate nil)
                               (list :field 'name :op 'contains :value "tablet" :negate nil))))
             (res (leff-mod-warehouse-filter-items evals q-or schema)))
        (should (equal (mapcar (lambda (e) (plist-get e :id)) res) '("i2" "i3"))))
      ;; AND + NOT: Type = Electronics AND NOT (Location = Office) -> only i2
      (let* ((q-and-not (list :combinator 'and
                              :conditions
                              (list (list :field 'type :op 'equals :value "Electronics" :negate nil)
                                    (list :field 'location :op 'equals :value "Office" :negate t))))
             (res (leff-mod-warehouse-filter-items evals q-and-not schema)))
        (should (equal (mapcar (lambda (e) (plist-get e :id)) res) '("i2"))))
      ;; NOT empty on custom field "Tag" -> i1, i3
      (let* ((q-not-empty (list :combinator 'and
                                :conditions
                                (list (list :field "Tag" :op 'empty :value "" :negate t))))
             (res (leff-mod-warehouse-filter-items evals q-not-empty schema)))
        (should (equal (mapcar (lambda (e) (plist-get e :id)) res) '("i1" "i3")))))))

(ert-deftest leff-test-warehouse-balance-link ()
  "Verify balance link checkbox: `t' posts `; asset:' tx, `nil' does not."
  (leff-test-modules--with-env
    (let ((name-sym (leff-test-modules--wh-form-sym 'name))
          (qty-sym (leff-test-modules--wh-form-sym 'quantity))
          (price-sym (leff-test-modules--wh-form-sym 'purchase-price))
          (curr-sym (leff-test-modules--wh-form-sym 'currency))
          (date-sym (leff-test-modules--wh-form-sym 'purchase-date)))
      ;; 1. Checkbox = t, mode = payment -> debits Assets:Property, credits Assets:Cash
      (leff-mod-warehouse-add-item)
      (leff-forms-set-value name-sym "Camera Body")
      (leff-forms-set-value qty-sym "1")
      (leff-forms-set-value price-sym "1800")
      (leff-forms-set-value curr-sym "EUR")
      (leff-forms-set-value date-sym "2026-03-10")
      (leff-forms-set-value :link-balance t)
      (leff-forms-set-value :contra-mode 'payment)
      (leff-forms-submit)
      (let* ((items (leff-mod-warehouse-load-items))
             (id1 (plist-get (nth 0 items) :id))
             (journal-path (leff-hledger-month-path "2026-03"))
             (journal-text (leff-vault-read-string journal-path)))
        (should (= (length items) 1))
        (should (string-match-p (regexp-quote (format "; asset:%s" id1)) journal-text))
        (should (string-match-p (regexp-quote leff-mod-warehouse-default-asset-account)
                                journal-text))
        (should (string-match-p (regexp-quote leff-mod-warehouse-default-payment-account)
                                journal-text)))
      ;; 2. Checkbox = t, mode = opening -> credits Equity:OpeningBalances
      (leff-mod-warehouse-add-item)
      (leff-forms-set-value name-sym "Standing Desk")
      (leff-forms-set-value qty-sym "2")
      (leff-forms-set-value price-sym "350")
      (leff-forms-set-value curr-sym "EUR")
      (leff-forms-set-value date-sym "2026-03-11")
      (leff-forms-set-value :link-balance t)
      (leff-forms-set-value :contra-mode 'opening)
      (leff-forms-submit)
      (let* ((items (leff-mod-warehouse-load-items))
             (id2 (plist-get (nth 1 items) :id))
             (journal-text (leff-vault-read-string (leff-hledger-month-path "2026-03")))
             (parsed (leff-hledger-parse-and-evaluate journal-text)))
        (should (= (length items) 2))
        (should (= (length (leff-journal-transactions parsed)) 2))
        (should (string-match-p (regexp-quote (format "; asset:%s" id2)) journal-text))
        (should (string-match-p (regexp-quote leff-mod-warehouse-default-opening-account)
                                journal-text)))
      ;; 3. Checkbox = nil -> item is saved, NO hledger transaction is created
      (setq leff-warehouse-link-balance-p nil)
      (leff-ui-set-setting :warehouse-link-balance-p nil t)
      (leff-mod-warehouse-add-item)
      (should-not (leff-forms-get (leff-forms-get-values) :link-balance))
      (leff-forms-set-value name-sym "Cable Pack")
      (leff-forms-set-value qty-sym "5")
      (leff-forms-set-value price-sym "20")
      (leff-forms-set-value curr-sym "EUR")
      (leff-forms-set-value date-sym "2026-03-12")
      (leff-forms-submit)
      (let* ((items (leff-mod-warehouse-load-items))
             (id3 (plist-get (nth 2 items) :id))
             (journal-text (leff-vault-read-string (leff-hledger-month-path "2026-03")))
             (parsed (leff-hledger-parse-and-evaluate journal-text)))
        (should (= (length items) 3))
        (should (= (length (leff-journal-transactions parsed)) 2))
        (should-not (string-match-p (regexp-quote (format "; asset:%s" id3))
                                    journal-text))))))

;;; 3. Counterparty Reports (`leff-mod-reports') Tests

(ert-deftest leff-test-reports-ifrs-and-fsbu-ratios ()
  "Verify IFRS and FSBU statement entry and exact Current Ratio, D/E, ROE, OCF/NI."
  (leff-test-modules--with-env
    (let* ((ifrs-raw '((non-current-assets      . "600")
                       (current-assets          . "400")
                       (cash                    . "100")
                       (inventory               . "100")
                       (receivables             . "200")
                       (equity                  . "500")
                       (non-current-liabilities . "300")
                       (current-liabilities     . "200")
                       (revenue                 . "1000")
                       (cogs                    . "600")
                       (ebit                    . "200")
                       (finance-costs           . "50")
                       (net-profit              . "100")
                       (ocf                     . "120")))
           (fsbu-raw '((s1-non-current-assets     . "600")
                       (s2-current-assets         . "400")
                       (s2-cash                   . "100")
                       (s2-inventory              . "100")
                       (s2-receivables            . "200")
                       (s3-equity                 . "500")
                       (s4-long-term-liabilities  . "300")
                       (s5-short-term-liabilities . "200")
                       (l2110-revenue             . "1000")
                       (l2120-cogs                . "600")
                       (l2200-ebit                . "200")
                       (l2330-interest            . "50")
                       (l2400-net-profit          . "100")
                       (l4100-ocf                 . "120")))
           (ifrs-canon (leff-reports-canonicalize 'ifrs ifrs-raw))
           (fsbu-canon (leff-reports-canonicalize 'fsbu fsbu-raw)))
      ;; IFRS and FSBU must map to the identical canonical model
      (should (equal ifrs-canon fsbu-canon))
      (leff-mod-reports-upsert-counterparty
       (list :id "cp-alpha" :name "Alpha Corp" :notes "Primary supplier"))
      (let* ((ifrs-report (list :period "2025"
                                :standard 'ifrs
                                :currency "EUR"
                                :raw ifrs-raw
                                :canonical ifrs-canon))
             (fsbu-report (list :period "2025-FSBU"
                                :standard 'fsbu
                                :currency "EUR"
                                :raw fsbu-raw
                                :canonical fsbu-canon)))
        (leff-mod-reports-upsert-report "cp-alpha" ifrs-report)
        (leff-mod-reports-upsert-report "cp-alpha" fsbu-report)
        (should (= (length (leff-mod-reports-load-counterparties)) 1))
        ;; Analyze both IFRS and FSBU and verify identical exact ratios
        (dolist (rep (list ifrs-report fsbu-report))
          (let* ((analysis (leff-mod-reports-analyze rep))
                 (cr (leff-test-modules--report-metric analysis 'current-ratio))
                 (de (leff-test-modules--report-metric analysis 'debt-to-equity))
                 (roe (leff-test-modules--report-metric analysis 'roe))
                 (ocf-ni (leff-test-modules--report-metric analysis 'ocf-to-net)))
            ;; Current Ratio = 400 / 200 = 2
            (should cr)
            (should (leff-math-equal-p cr 2))
            ;; Debt-to-Equity = (300 + 200) / 500 = 1
            (should de)
            (should (leff-math-equal-p de 1))
            ;; ROE = 100 / 500 * 100% = 20
            (should roe)
            (should (leff-math-equal-p roe 20))
            ;; OCF / NI = 120 / 100 = 1.2
            (should ocf-ni)
            (should (leff-math-equal-p ocf-ni (leff-math-parse "1.2")))
            ;; Healthy statement triggers no risk alert flags
            (should (null (plist-get analysis :alerts)))))))))

(ert-deftest leff-test-reports-risk-flags-and-bus ()
  "Verify risk flag generation on losses/illiquidity and `:report-updated' event."
  (leff-test-modules--with-env
    (let ((events nil)
          (distressed-raw '((non-current-assets      . "500")
                            (current-assets          . "100")
                            (cash                    . "10")
                            (inventory               . "50")
                            (receivables             . "40")
                            (equity                  . "100")
                            (non-current-liabilities . "300")
                            (current-liabilities     . "200")
                            (revenue                 . "400")
                            (cogs                    . "380")
                            (ebit                    . "-50")
                            (finance-costs           . "40")
                            (net-profit              . "-90")
                            (ocf                     . "-30"))))
      (leff-bus-subscribe :report-updated
                          (lambda (report-id summary)
                            (push (cons report-id summary) events)))
      (leff-mod-reports-upsert-counterparty
       (list :id "cp-distressed" :name "Distressed LLC"))
      (let* ((canon (leff-reports-canonicalize 'ifrs distressed-raw))
             (rep (list :period "2026-Q1"
                        :standard 'ifrs
                        :currency "EUR"
                        :raw distressed-raw
                        :canonical canon))
             (analysis (leff-mod-reports-analyze rep))
             (cr (leff-test-modules--report-metric analysis 'current-ratio))
             (alerts (plist-get analysis :alerts)))
        ;; Current Ratio = 100 / 200 = 0.5 (illiquid)
        (should cr)
        (should (leff-math-equal-p cr (leff-math-parse "0.5")))
        ;; Risk alert flags must be generated for illiquidity, leverage, and losses
        (should (memq :low-liquidity alerts))
        (should (memq :high-leverage alerts))
        (should (memq :net-loss alerts))
        (should (memq :negative-ocf alerts))
        ;; Saving report must publish :report-updated with (REPORT-ID SUMMARY)
        (leff-mod-reports-upsert-report "cp-distressed" rep)
        (should (= (length events) 1))
        (should (eq (caar events) 'cp-distressed))
        (should (equal (plist-get (cdar events) :counterparty-id) "cp-distressed"))
        (should (plist-get (cdar events) :alert-p))))))

;;; 4. Legal Library (`leff-mod-law') Tests

(ert-deftest leff-test-law-search-filters-and-context ()
  "Verify subfolder/extension filters and exact +/-5 words context extraction."
  (let* ((law-dir (make-temp-file "leff-test-law-" t))
         (tax-dir (expand-file-name "tax" law-dir))
         (civil-dir (expand-file-name "civil" law-dir))
         (leff-law-directory law-dir)
         (leff-law-extensions '("txt" "org" "md"))
         (leff-law-context-words 5))
    (unwind-protect
        (progn
          (make-directory tax-dir t)
          (make-directory civil-dir t)
          (with-temp-file (expand-file-name "vat.txt" tax-dir)
            (insert "w1 w2 w3 w4 w5 w6 w7 STATUTEWORD b1 b2 b3 b4 b5 b6 b7\n"))
          (with-temp-file (expand-file-name "contracts.org" civil-dir)
            (insert "* Article 1\nObligations under statuteword apply to all parties.\n"))
          (with-temp-file (expand-file-name "notes.md" civil-dir)
            (insert "# Summary\nReference to StatuteWord in commercial practice.\n"))
          (with-temp-file (expand-file-name "ignored.log" tax-dir)
            (insert "STATUTEWORD should be ignored by extension filter.\n"))
          ;; Unfiltered search: 3 matches across txt/org/md, .log excluded
          (let ((all-res (leff-mod-law-search "statuteword")))
            (should (= (length all-res) 3)))
          ;; Subfolder filter ("tax"): only tax/vat.txt
          (let* ((tax-res (leff-mod-law-search "statuteword" '("tax")))
                 (hit (car tax-res))
                 (snippet (plist-get hit :snippet)))
            (should (= (length tax-res) 1))
            (should (stringp snippet))
            ;; Exact +/-5 words around STATUTEWORD: w3..w7 and b1..b5 present; w2 and b6 absent
            (dolist (w '("w3" "w4" "w5" "w6" "w7" "STATUTEWORD"
                         "b1" "b2" "b3" "b4" "b5"))
              (should (string-match-p (regexp-quote w) snippet)))
            (should-not (string-match-p "\\bw2\\b" snippet))
            (should-not (string-match-p "\\bw1\\b" snippet))
            (should-not (string-match-p "\\bb6\\b" snippet))
            (should-not (string-match-p "\\bb7\\b" snippet)))
          ;; Extension filter ("org"): only civil/contracts.org
          (let ((org-res (leff-mod-law-search "statuteword" nil '("org"))))
            (should (= (length org-res) 1))
            (should (string-suffix-p "contracts.org" (plist-get (car org-res) :file))))
          ;; Combined subfolder + extension filter ("civil" + "md")
          (let ((md-res (leff-mod-law-search "statuteword" '("civil") '("md"))))
            (should (= (length md-res) 1))
            (should (string-suffix-p "notes.md" (plist-get (car md-res) :file)))))
      (when (file-directory-p law-dir)
        (delete-directory law-dir t)))))

(ert-deftest leff-test-law-open-reference ()
  "Verify `leff-mod-law-open-reference' opens local match in a read-only buffer."
  (let* ((law-dir (make-temp-file "leff-test-law-ref-" t))
         (leff-law-directory law-dir)
         (leff-law-extensions '("txt" "org" "md"))
         (opened-buf nil))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "tax-code.txt" law-dir)
            (insert "Section 1: General provisions.\n"
                    "Section 2: Filing deadline is 15 days after quarter end.\n"))
          (leff-mod-law-open-reference "tax-code" "Filing deadline")
          (setq opened-buf (current-buffer))
          (should buffer-read-only)
          (should (string-match-p "Filing deadline"
                                  (buffer-substring-no-properties
                                   (line-beginning-position)
                                   (line-end-position)))))
      (when (and opened-buf (buffer-live-p opened-buf))
        (kill-buffer opened-buf))
      (when (file-directory-p law-dir)
        (delete-directory law-dir t)))))

;;; 5. Risk Engine (`leff-mod-risk') & `leff-bus' Integration Tests

(ert-deftest leff-test-risk-bus-invalidation-and-all-buckets ()
  "Verify `leff-bus' invalidation, 5 risk buckets, numbers, and `:law-refs'."
  (leff-test-modules--with-env
    (let* ((ref-date '(2026 3 16))
           (leff-risk-monthly-budget-limit 1000)
           (leff-risk-deadline-warn-workdays 3)
           (leff-risk-liquidity-target-months 3)
           (leff-risk-debt-to-assets-warn-percent 40)
           (leff-risk-debt-to-income-warn-percent 50)
           (leff-risk-impulse-warn-percent 10)
           (leff-risk-outlier-multiplier-percent 250)
           (leff-risk-client-concentration-warn-percent 40)
           (bus-log nil))
      (dolist (ev '(:tx-added :report-updated :calendar-updated))
        (let ((event-sym ev))
          (leff-bus-subscribe event-sym
                              (lambda (&rest _args) (push event-sym bus-log)))))
      ;; Step 1: Baseline evaluation on empty vault caches clean result
      (let* ((baseline (leff-risk-evaluate 'month ref-date)))
        (should (null (plist-get baseline :active))))
      ;; Step 2: Populate data triggering all 5 buckets
      ;; (a) 'time: overdue & imminent deadlines + holiday streak
      (leff-mod-calendar-append-entry
       leff-mod-calendar-deadlines-path
       "Quarterly Tax Filing" "2026-03-14" 'deadline "A")
      (leff-mod-calendar-append-entry
       leff-mod-calendar-deadlines-path
       "VAT Settlement" "2026-03-20" 'deadline "A")
      (dolist (d '("2026-03-19" "2026-03-20" "2026-03-21" "2026-03-22"))
        (leff-time-set-override d 'holiday "Bank holiday"))
      ;; (b) 'money, 'debt, 'behavior, 'counterparty via hledger transactions
      ;; Low liquid assets, high debt (4000 EUR -> D/A > 100%, D/I = 400%)
      (leff-hledger-append-tx
       (leff-test-modules--make-tx
        "2026-03-01" "Opening cash"
        "Assets:Cash" "500" "Equity:OpeningBalances" "-500"))
      (leff-hledger-append-tx
       (leff-test-modules--make-tx
        "2026-03-02" "Bank loan drawn"
        "Expenses:Equipment" "4000" "Liabilities:Loan" "-4000"))
      ;; Income concentrated 90% in one client (; client:acme)
      (leff-hledger-append-tx
       (leff-test-modules--make-tx
        "2026-03-03" "Retainer invoice"
        "Assets:Bank" "900" "Income:Consulting" "-900"
        "EUR" "client:acme"))
      (leff-hledger-append-tx
       (leff-test-modules--make-tx
        "2026-03-04" "Small gig"
        "Assets:Bank" "100" "Income:Consulting" "-100"
        "EUR" "client:beta"))
      ;; Normal small expenses + large impulse outlier (> budget 1000 & > 250% avg)
      (dolist (day '("2026-03-05" "2026-03-06" "2026-03-07" "2026-03-08"))
        (leff-hledger-append-tx
         (leff-test-modules--make-tx
          day "Groceries"
          "Expenses:Food" "50" "Assets:Bank" "-50")))
      (leff-hledger-append-tx
       (leff-test-modules--make-tx
        "2026-03-12" "Impulse luxury watch"
        "Expenses:Shopping" "900" "Assets:Bank" "-900"
        "EUR" "impulse:yes"))
      ;; Distressed financial report for client `acme'
      (leff-mod-reports-upsert-counterparty
       (list :id "acme" :name "Acme Holdings"))
      (let* ((bad-raw '((non-current-assets      . "400")
                        (current-assets          . "80")
                        (cash                    . "10")
                        (inventory               . "30")
                        (receivables             . "40")
                        (equity                  . "80")
                        (non-current-liabilities . "200")
                        (current-liabilities     . "200")
                        (revenue                 . "300")
                        (cogs                    . "290")
                        (ebit                    . "-40")
                        (finance-costs           . "30")
                        (net-profit              . "-70")
                        (ocf                     . "-25")))
             (canon (leff-reports-canonicalize 'ifrs bad-raw)))
        (leff-mod-reports-upsert-report
         "acme" (list :period "2026-Q1"
                      :standard 'ifrs
                      :currency "EUR"
                      :raw bad-raw
                      :canonical canon)))
      ;; Verify bus events fired across modules with zero subscriber errors
      (should (null (leff-bus-errors)))
      (should (memq :tx-added bus-log))
      (should (memq :report-updated bus-log))
      (should (memq :calendar-updated bus-log))
      ;; Step 3: Evaluate WITHOUT force — cache must have been invalidated by leff-bus
      (let* ((eval-res (leff-risk-evaluate 'month ref-date nil))
             (active (plist-get eval-res :active))
             (paragraphs (leff-risk-summary-paragraphs 'month ref-date)))
        (should (consp active))
        ;; Every one of the 5 risk buckets must have at least one triggered rule
        (dolist (bucket '(time money debt behavior counterparty))
          (let ((bucket-findings
                 (seq-filter (lambda (f) (eq (plist-get f :bucket) bucket))
                             active)))
            (should (consp bucket-findings))
            ;; Recommendations must contain real numeric figures
            (should (cl-some (lambda (f)
                               (let ((txt (plist-get f :explanation)))
                                 (and (stringp txt) (string-match-p "[0-9]+" txt))))
                             bucket-findings))
            ;; Non-empty :law-refs must be present in triggered bucket findings
            (should (cl-some (lambda (f)
                               (consp (plist-get f :law-refs)))
                             bucket-findings))))
        ;; Summary paragraphs must also contain real numbers and law-refs
        (should (consp paragraphs))
        (should (cl-some (lambda (p)
                           (let ((txt (plist-get p :explanation)))
                             (and (stringp txt) (string-match-p "[0-9]+" txt))))
                         paragraphs))))))

(provide 'leff-test-modules)

;;; leff-test-modules.el ends here
