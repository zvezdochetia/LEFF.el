;;; leff-test-data.el --- ERT tests for LEFF math, time, hledger, and I/O -*- lexical-binding: t; -*-

;; Copyright (C) 2026 LEFF Project
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Automated ERT test suite covering LEFF's core computation, calendar,
;; hledger parsing/writing, and multi-format I/O subsystems:
;;
;; - `leff-math': exact decimal arithmetic without binary float drift,
;;   division-by-zero guards, safe financial ratios, and Calc depreciation
;;   (`sln', `syd', `ddb').
;; - `leff-time': configurable weekend schedules (Sat-Sun and Fri-Sat),
;;   manual override precedence over holiday packs, deadline shifting
;;   (`next' / `prev'), workday counting, and period boundaries.
;; - `leff-hledger-parser' & `leff-hledger-writer': full journal syntax
;;   (secondary dates, statuses, codes, multicurrency `@'/`@@'/`{}',
;;   amount elision, balance assertions `=', virtual postings, `alias',
;;   `P' price directives, soft tags), monthly splitting in an isolated
;;   `leff-vault', and balance cache recalculation on backdated inserts.
;; - `leff-io': round-trip serialization of tables and transactions for
;;   CSV (with embedded commas and quotes), TSV, JSON, Org, and Markdown.

;;; Code:

(eval-when-compile
  (let* ((this-file (or load-file-name
                        (bound-and-true-p byte-compile-current-file)
                        buffer-file-name))
         (root-dir (and this-file
                        (expand-file-name ".." (file-name-directory this-file)))))
    (when root-dir
      (dolist (sub '("core" "crypto" "data"))
        (let ((dir (expand-file-name sub root-dir)))
          (when (file-directory-p dir)
            (add-to-list 'load-path dir)))))))

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(require 'leff-bus)
(require 'leff-math)
(require 'leff-time)
(require 'leff-vault)
(require 'leff-hledger-parser)
(require 'leff-hledger-writer)
(require 'leff-io)

;; ============================================================================
;; Shared Test Isolation Macros and Helpers
;; ============================================================================

(defmacro leff-test-data--with-clean-time (&rest body)
  "Execute BODY with an isolated `leff-time' state and temporary `leff-bus'."
  (declare (indent 0) (debug t))
  `(let ((saved-state (leff-time-export-state)))
     (leff-bus-with-temp-bus
       (unwind-protect
           (progn
             (leff-time-reset)
             ,@body)
         (leff-time-import-state saved-state)))))

(defmacro leff-test-data--with-temp-vault (&rest body)
  "Execute BODY with an isolated temporary `leff-vault' directory and bus."
  (declare (indent 0) (debug t))
  `(let* ((temp-dir (make-temp-file "leff-test-data-vault-" t))
          (leff-vault-directory temp-dir)
          (leff-vault-encrypt-p nil)
          (leff-vault-obfuscate-names-p nil))
     (leff-bus-with-temp-bus
       (unwind-protect
           (progn ,@body)
         (leff-vault-lock 'test-cleanup)
         (when (file-directory-p temp-dir)
           (delete-directory temp-dir t))))))

(defun leff-test-data--balance-get (balances account commodity)
  "Lookup exact Calc balance for ACCOUNT and COMMODITY in BALANCES.
Supports both sorted alists `(ACCOUNT . ((COMMODITY . NUM) ...))' and
hash tables.  Returns 0 when the account or commodity is absent."
  (let* ((acc-entry (cond
                     ((hash-table-p balances) (gethash account balances))
                     ((listp balances) (cdr (assoc account balances)))
                     (t nil)))
         (val (cond
               ((hash-table-p acc-entry) (gethash commodity acc-entry))
               ((listp acc-entry) (cdr (assoc commodity acc-entry)))
               (t nil))))
    (or val 0)))

(defun leff-test-data--extract-price-spec (spec)
  "Extract `(AMOUNT . COMMODITY)' from a posting price or assertion SPEC.
Handles cons `(AMOUNT . COMMODITY)' and plist `(:amount ... :commodity ...)'."
  (cond
   ((null spec) nil)
   ((and (listp spec) (keywordp (car spec)))
    (cons (plist-get spec :amount) (plist-get spec :commodity)))
   ((consp spec)
    (cons (car spec) (cdr spec)))
   (t nil)))

(defun leff-test-data--sample-transactions ()
  "Return two balanced sample `leff-tx' structs for `leff-io' round-trip tests."
  (list
   (make-leff-tx
    :date "2026-03-10"
    :status 'cleared
    :description "Acme, Inc. \"Supply\""
    :postings (list
               (make-leff-posting
                :account "Expenses:Supplies"
                :amount (leff-math-parse "125.50")
                :commodity "EUR")
               (make-leff-posting
                :account "Assets:Bank"
                :amount (leff-math-parse "-125.50")
                :commodity "EUR")))
   (make-leff-tx
    :date "2026-03-15"
    :status 'cleared
    :description "Nordic Consulting"
    :postings (list
               (make-leff-posting
                :account "Assets:Bank"
                :amount (leff-math-parse "2500.00")
                :commodity "EUR")
               (make-leff-posting
                :account "Income:Consulting"
                :amount (leff-math-parse "-2500.00")
                :commodity "EUR")))))

(defun leff-test-data--tx-has-abs-amount-p (tx expected-amount commodity)
  "Return non-nil if TX has a posting matching ABS(EXPECTED-AMOUNT) in COMMODITY."
  (let ((target (leff-math-abs (leff-math-parse expected-amount)))
        (matched nil))
    (dolist (p (leff-tx-postings tx) matched)
      (when (and (leff-posting-amount p)
                 (not (floatp (leff-posting-amount p)))
                 (leff-math-equal-p (leff-math-abs (leff-posting-amount p)) target)
                 (or (null commodity)
                     (string-empty-p (or (leff-posting-commodity p) ""))
                     (string= (leff-posting-commodity p) commodity)))
        (setq matched t)))))

;; ============================================================================
;; 1. `leff-math' Tests
;; ============================================================================

(ert-deftest leff-test-data-math-parse-and-format ()
  "Verify locale-aware parsing, fixed-point formatting, and float rejection."
  (should (leff-math-equal-p (leff-math-parse "-1 250,50")
                             (leff-math-parse "-1250.50")))
  (should (leff-math-equal-p (leff-math-parse "1,250.50")
                             (leff-math-parse "1.250,50")))
  (should (leff-math-equal-p (leff-math-parse "\u22129 876,54")
                             (leff-math-parse "-9876.54")))
  (should (string= (leff-math-format (leff-math-parse "-0.0001") 2) "0.00"))
  (should (string= (leff-math-format (leff-math-parse "1234567.89") 2 " " ",")
                   "1 234 567,89"))
  ;; Native Emacs Lisp floats must be rejected.
  (should-error (leff-math-parse 1.25))
  (should-not (leff-math-parse 1.25 t))
  (should-error (leff-math-add 0.1 0.2))
  (should-not (leff-math-number-p 0.5)))

(ert-deftest leff-test-data-math-big-sums-no-float-drift ()
  "Verify exact addition and subtraction of large monetary sums with cents."
  ;; Classic IEEE-754 binary float failure: 0.1 + 0.2 != 0.3
  (let ((sum-small (leff-math-add "0.1" "0.2")))
    (should-not (floatp sum-small))
    (should (leff-math-equal-p sum-small "0.3"))
    (should (string= (leff-math-format sum-small 2) "0.30")))
  ;; 100 x 0.01 must equal 1.00 exactly.
  (let ((pennies (make-list 100 "0.01")))
    (should (leff-math-equal-p (leff-math-sum pennies) "1.00")))
  ;; 17-digit amounts with cents (beyond IEEE-754 53-bit significand precision).
  (let* ((big-a "123456789012345.67")
         (big-b "876543210987654.33")
         (total (leff-math-add big-a big-b))
         (diff (leff-math-sub big-a "123456789012345.00")))
    (should-not (floatp total))
    (should (string= (leff-math-format total 2) "1000000000000000.00"))
    (should (string= (leff-math-format diff 2) "0.67"))
    (should (leff-math-equal-p (leff-math-sub total big-b) big-a))
    (should (= (leff-math-cmp total big-a) 1))
    (should (= (leff-math-cmp big-a total) -1))
    (should (= (leff-math-cmp diff "0.67") 0))))

(ert-deftest leff-test-data-math-div-by-zero-and-ratios ()
  "Verify division-by-zero protection, percentages, and safe financial ratios."
  (should (null (leff-math-div "100.00" "0")))
  (should (eq (leff-math-div "100.00" "0.00" 'na) 'na))
  (should (leff-math-equal-p (leff-math-div "100.00" "4") "25.00"))
  ;; Percentages
  (should (null (leff-math-percent "50" "0")))
  (should (eq (leff-math-percent "50" "0" :undef) :undef))
  (should (leff-math-equal-p (leff-math-percent "25" "200") "12.5"))
  (should (leff-math-equal-p (leff-math-percent-of "1200" "15") "180"))
  (should (null (leff-math-percent-change "0" "100")))
  (should (leff-math-equal-p (leff-math-percent-change "80" "100") "25"))
  ;; Safe ratios
  (should (null (leff-math-ratio "100" "0")))
  (should (eq (leff-math-ratio nil "100" 'missing) 'missing))
  (should (eq (leff-math-ratio "bad" "100" 'invalid) 'invalid))
  (should (string= (leff-math-format (leff-math-ratio "1" "3" nil 4) 4)
                   "0.3333")))

(ert-deftest leff-test-data-math-depreciation-sln ()
  "Verify straight-line (`sln') depreciation across asset life."
  (let ((p0 (leff-math-depreciation "10000" "1000" 5 0 'sln))
        (p1 (leff-math-depreciation "10000" "1000" 5 1 'straight-line))
        (p3 (leff-math-depreciation "10000" "1000" 5 3 'sln))
        (p5 (leff-math-depreciation "10000" "1000" 5 5 'sln))
        (p6 (leff-math-depreciation "10000" "1000" 5 6 'sln)))
    (should (eq (plist-get p1 :method) 'straight-line))
    (should (leff-math-zero-p (plist-get p0 :depreciation)))
    (should (leff-math-equal-p (plist-get p0 :book-value) "10000"))
    (should (leff-math-equal-p (plist-get p1 :depreciation) "1800"))
    (should (leff-math-equal-p (plist-get p1 :book-value) "8200"))
    (should (leff-math-equal-p (plist-get p3 :accumulated) "5400"))
    (should (leff-math-equal-p (plist-get p3 :book-value) "4600"))
    (should (leff-math-equal-p (plist-get p5 :accumulated) "9000"))
    (should (leff-math-equal-p (plist-get p5 :book-value) "1000"))
    (should (leff-math-zero-p (plist-get p6 :depreciation)))
    (should (leff-math-equal-p (plist-get p6 :book-value) "1000"))))

(ert-deftest leff-test-data-math-depreciation-syd ()
  "Verify sum-of-years'-digits (`syd') depreciation."
  (let ((p1 (leff-math-depreciation "10000" "1000" 5 1 'syd))
        (p2 (leff-math-depreciation "10000" "1000" 5 2 'sum-of-years))
        (p5 (leff-math-depreciation "10000" "1000" 5 5 'syd)))
    (should (eq (plist-get p1 :method) 'sum-of-years))
    (should (leff-math-equal-p (plist-get p1 :depreciation) "3000"))
    (should (leff-math-equal-p (plist-get p1 :book-value) "7000"))
    (should (leff-math-equal-p (plist-get p2 :depreciation) "2400"))
    (should (leff-math-equal-p (plist-get p2 :accumulated) "5400"))
    (should (leff-math-equal-p (plist-get p2 :book-value) "4600"))
    (should (leff-math-equal-p (plist-get p5 :depreciation) "600"))
    (should (leff-math-equal-p (plist-get p5 :accumulated) "9000"))
    (should (leff-math-equal-p (plist-get p5 :book-value) "1000"))))

(ert-deftest leff-test-data-math-depreciation-ddb ()
  "Verify double-declining balance (`ddb') depreciation and salvage floor."
  (let ((p1 (leff-math-depreciation "10000" "1000" 5 1 'ddb))
        (p2 (leff-math-depreciation "10000" "1000" 5 2 'declining))
        (p3 (leff-math-depreciation "10000" "1000" 5 3 'ddb))
        (p5 (leff-math-depreciation "10000" "1000" 5 5 'ddb)))
    (should (eq (plist-get p1 :method) 'declining))
    (should (leff-math-equal-p (plist-get p1 :depreciation) "4000"))
    (should (leff-math-equal-p (plist-get p1 :book-value) "6000"))
    (should (leff-math-equal-p (plist-get p2 :depreciation) "2400"))
    (should (leff-math-equal-p (plist-get p2 :accumulated) "6400"))
    (should (leff-math-equal-p (plist-get p2 :book-value) "3600"))
    (should (leff-math-equal-p (plist-get p3 :depreciation) "1440"))
    (should (leff-math-equal-p (plist-get p3 :book-value) "2160"))
    ;; Book value must never drop below salvage value.
    (should (>= (leff-math-cmp (plist-get p5 :book-value) "1000") 0))
    (should (<= (leff-math-cmp (plist-get p5 :accumulated) "9000") 0))))

(ert-deftest leff-test-data-math-depreciation-errors ()
  "Verify validation errors on invalid depreciation parameters."
  (should-error (leff-math-depreciation "1000" "2000" 5 1 'sln))
  (should-error (leff-math-depreciation "1000" "100" 5 1 'unknown-method))
  (should-error (leff-math-depreciation "1000" "100" 0 1 'sln))
  (should-error (leff-math-depreciation "1000" "100" 5 "1.5" 'sln)))

;; ============================================================================
;; 2. `leff-time' Tests
;; ============================================================================

(ert-deftest leff-test-data-time-weekend-schedules ()
  "Verify configurable weekend schedules for Sat-Sun and Fri-Sat countries."
  (leff-test-data--with-clean-time
    ;; 2026-03-05 Thu, 2026-03-06 Fri, 2026-03-07 Sat, 2026-03-08 Sun, 2026-03-09 Mon
    (leff-time-set-weekend-days '(6 0))
    (should (eq (leff-time-day-status "2026-03-06") 'workday))
    (should (eq (leff-time-day-status "2026-03-07") 'weekend))
    (should (eq (leff-time-day-status "2026-03-08") 'weekend))
    (should (eq (leff-time-day-status "2026-03-09") 'workday))
    ;; Switch to Friday-Saturday weekend (e.g. Middle East schedule)
    (leff-time-set-weekend-days '(5 6))
    (should (eq (leff-time-day-status "2026-03-05") 'workday))
    (should (eq (leff-time-day-status "2026-03-06") 'weekend))
    (should (eq (leff-time-day-status "2026-03-07") 'weekend))
    (should (eq (leff-time-day-status "2026-03-08") 'workday))
    (should (leff-time-workday-p "2026-03-08"))
    (should-not (leff-time-workday-p "2026-03-06"))))

(ert-deftest leff-test-data-time-manual-override-priority ()
  "Verify manual `workday' override takes precedence over imported holidays."
  (leff-test-data--with-clean-time
    ;; Import an .eld pack marking Monday 2026-03-09 as a holiday
    (leff-time-import-eld-data
     '(:id test-eld
       :name "Test ELD Pack"
       :dates (("2026-03-09" . (holiday "Spring Holiday")))))
    ;; Import an .ics pack marking Tuesday 2026-03-10 as a holiday
    (leff-time-import-ics-string
     (concat "BEGIN:VCALENDAR\r\n"
             "VERSION:2.0\r\n"
             "BEGIN:VEVENT\r\n"
             "DTSTART;VALUE=DATE:20260310\r\n"
             "SUMMARY:Regional Holiday\r\n"
             "END:VEVENT\r\n"
             "END:VCALENDAR\r\n")
     'test-ics "Test ICS Pack")
    (should (eq (leff-time-day-status "2026-03-09") 'holiday))
    (should (eq (leff-time-day-status "2026-03-10") 'holiday))
    (should-not (leff-time-workday-p "2026-03-09"))
    ;; Manual `workday' override must beat the holiday pack.
    (leff-time-set-override "2026-03-09" 'workday "Transferred workday")
    (should (eq (leff-time-day-status "2026-03-09") 'workday))
    (should (leff-time-workday-p "2026-03-09"))
    (should (eq (plist-get (leff-time-day-info "2026-03-09") :source) 'manual))
    ;; Manual `short' override on a Saturday is also a working day.
    (leff-time-set-override "2026-03-07" 'short "Short working Saturday")
    (should (eq (leff-time-day-status "2026-03-07") 'short))
    (should (leff-time-workday-p "2026-03-07"))
    ;; Removing override restores the underlying holiday.
    (should (leff-time-remove-override "2026-03-09"))
    (should (eq (leff-time-day-status "2026-03-09") 'holiday))))

(ert-deftest leff-test-data-time-shift-deadline ()
  "Verify deadline shifting in `next' and `prev' directions."
  (leff-test-data--with-clean-time
    (leff-time-set-weekend-days '(6 0))
    ;; Make Monday 2026-03-09 a holiday -> non-working streak Sat 07..Mon 09
    (leff-time-set-override "2026-03-09" 'holiday "Public holiday")
    ;; Workday deadline stays unchanged
    (should (equal (leff-time-shift-deadline "2026-03-06" 'next) '(2026 3 6)))
    (should (equal (leff-time-shift-deadline "2026-03-06" 'prev) '(2026 3 6)))
    ;; Weekend deadline shifts past Monday holiday to Tuesday 2026-03-10
    (should (equal (leff-time-shift-deadline "2026-03-07" 'next) '(2026 3 10)))
    (should (equal (leff-time-shift-deadline "2026-03-07") '(2026 3 10)))
    ;; `prev' shifts back to Friday 2026-03-06
    (should (equal (leff-time-shift-deadline "2026-03-07" 'prev) '(2026 3 6)))
    (should (equal (leff-time-shift-deadline "2026-03-09" 'prev) '(2026 3 6)))
    ;; `next-workday' and `prev-workday' always move strictly forward/backward
    (should (equal (leff-time-next-workday "2026-03-06") '(2026 3 10)))
    (should (equal (leff-time-prev-workday "2026-03-10") '(2026 3 6)))))

(ert-deftest leff-test-data-time-workdays-between ()
  "Verify inclusive workday counting with holidays and manual overrides."
  (leff-test-data--with-clean-time
    (leff-time-set-weekend-days '(6 0))
    ;; Full Mon-Sun week: 2026-03-02..2026-03-08 -> 5 workdays
    (should (= (leff-time-workdays-between "2026-03-02" "2026-03-08") 5))
    ;; Add Wednesday holiday -> 4 workdays
    (leff-time-set-override "2026-03-04" 'holiday "Midweek holiday")
    (should (= (leff-time-workdays-between "2026-03-02" "2026-03-08") 4))
    ;; Make Saturday a working day and Friday a short day -> 5 workdays
    (leff-time-set-override "2026-03-07" 'workday "Makeup Saturday")
    (leff-time-set-override "2026-03-06" 'short "Pre-holiday short day")
    (should (= (leff-time-workdays-between "2026-03-02" "2026-03-08") 5))
    ;; Inverted range returns 0
    (should (= (leff-time-workdays-between "2026-03-10" "2026-03-02") 0))))

(ert-deftest leff-test-data-time-period-bounds-and-months ()
  "Verify `week', `month', `quarter', `year' bounds and month range listing."
  (leff-test-data--with-clean-time
    (leff-time-set-week-start-day 1)
    ;; Reference: Wednesday 2026-03-04
    (should (equal (leff-time-period-bounds 'week "2026-03-04")
                   '((2026 3 2) . (2026 3 8))))
    (should (equal (leff-time-period-bounds 'month "2026-03-04")
                   '((2026 3 1) . (2026 3 31))))
    (should (equal (leff-time-period-bounds 'quarter "2026-03-04")
                   '((2026 1 1) . (2026 3 31))))
    (should (equal (leff-time-period-bounds 'quarter "2026-08-15")
                   '((2026 7 1) . (2026 9 30))))
    (should (equal (leff-time-period-bounds 'year "2026-03-04")
                   '((2026 1 1) . (2026 12 31))))
    ;; Leap year February
    (should (equal (leff-time-period-bounds 'month "2024-02-10")
                   '((2024 2 1) . (2024 2 29))))
    ;; Cross-year month listing
    (should (equal (leff-time-months-in-range "2025-11-20" "2026-02-05")
                   '((2025 . 11) (2025 . 12) (2026 . 1) (2026 . 2))))))

;; ============================================================================
;; 3. `leff-hledger-parser' and `leff-hledger-writer' Tests
;; ============================================================================

(ert-deftest leff-test-data-hledger-parse-complex-journal ()
  "Verify parsing and evaluation of complex `hledger' journal constructs."
  (let* ((journal-text
          (concat
           "alias bank = Assets:Bank:Main\n"
           "P 2026-01-15 USD 0.92 EUR\n"
           "\n"
           "2026-01-01 * (OPEN-1) Opening Balance  ; client:internal\n"
           "    bank                                  1000.00 EUR\n"
           "    Equity:OpeningBalances\n"
           "\n"
           "2026-01-10=2026-01-12 ! (FX-42) Currency Exchange | Spot deal  ; client:acme, project:alpha\n"
           "    Assets:Cash:USD                        100.00 USD @ 0.90 EUR  ; desk:fx\n"
           "    bank                                   -90.00 EUR = 910.00 EUR\n"
           "    (Budget:Travel)                         50.00 EUR\n"
           "    [Reserve:FX]                            10.00 EUR\n"
           "    [Reserve:Equity]                       -10.00 EUR\n"
           "\n"
           "2026-01-15 * (FX-43) Total Price Conversion\n"
           "    Assets:Cash:GBP                         50.00 GBP @@ 60.00 EUR\n"
           "    bank\n"
           "\n"
           "2026-01-20 * (LOT-1) Commodity Lot Purchase\n"
           "    Assets:Gold                              2.00 XAU {50.00 EUR}\n"
           "    bank                                  -100.00 EUR = 750.00 EUR\n"))
         (journal (leff-hledger-parse-and-evaluate journal-text))
         (txs (leff-journal-transactions journal))
         (prices (leff-journal-prices journal))
         (real-bals (leff-hledger-journal-balances journal nil))
         (all-bals (leff-hledger-journal-balances journal t)))
    ;; Four transactions and one P price directive
    (should (= (length txs) 4))
    (should (= (length prices) 1))
    (let ((p0 (car prices)))
      (should (string= (leff-time-format-date (leff-price-date p0)) "2026-01-15"))
      (should (string= (leff-price-commodity p0) "USD"))
      (should (leff-math-equal-p (leff-price-price-amount p0) "0.92"))
      (should (string= (leff-price-price-commodity p0) "EUR")))
    ;; Verify tx1: alias expansion + amount elision
    (let* ((tx1 (nth 0 txs))
           (p1 (nth 0 (leff-tx-postings tx1)))
           (p2 (nth 1 (leff-tx-postings tx1))))
      (should (string= (leff-posting-account p1) "Assets:Bank:Main"))
      (should (leff-math-equal-p (leff-posting-amount p2) "-1000.00"))
      (should (string= (leff-posting-commodity p2) "EUR"))
      (should (string= (leff-tx-code tx1) "OPEN-1"))
      (should (eq (leff-tx-status tx1) 'cleared)))
    ;; Verify tx2: double date, `!` status, code, payee|note, `@`, `=`, virtuals, tags
    (let* ((tx2 (nth 1 txs))
           (postings (leff-tx-postings tx2))
           (p-usd (nth 0 postings))
           (p-bank (nth 1 postings))
           (p-unbal (nth 2 postings))
           (p-bal (nth 3 postings))
           (tx2-tags (leff-tx-tags tx2))
           (usd-price (leff-test-data--extract-price-spec
                       (leff-posting-unit-price p-usd)))
           (bank-assert (leff-test-data--extract-price-spec
                         (leff-posting-assertion p-bank))))
      (should (string= (leff-time-format-date (leff-tx-date tx2)) "2026-01-10"))
      (should (string= (leff-time-format-date (leff-tx-date2 tx2)) "2026-01-12"))
      (should (eq (leff-tx-status tx2) 'pending))
      (should (string= (leff-tx-code tx2) "FX-42"))
      (should (string= (leff-hledger-tx-payee tx2) "Currency Exchange"))
      (should (string= (leff-hledger-tx-note tx2) "Spot deal"))
      (should (equal (cdr (assoc "client" tx2-tags)) "acme"))
      (should (equal (cdr (assoc "project" tx2-tags)) "alpha"))
      (should (equal (cdr (assoc "desk" (leff-posting-tags p-usd))) "fx"))
      ;; Unit price `@ 0.90 EUR'
      (should usd-price)
      (should (leff-math-equal-p (car usd-price) "0.90"))
      (should (string= (cdr usd-price) "EUR"))
      ;; Balance assertion `= 910.00 EUR'
      (should bank-assert)
      (should (leff-math-equal-p (car bank-assert) "910.00"))
      ;; Virtual postings distinguished from real postings
      (should-not (leff-posting-virtual-type p-bank))
      (should (eq (leff-posting-virtual-type p-unbal) 'unbalanced))
      (should (eq (leff-posting-virtual-type p-bal) 'balanced)))
    ;; Verify tx3: total price `@@ 60.00 EUR' and elided counter-posting (-60.00 EUR)
    (let* ((tx3 (nth 2 txs))
           (p-gbp (nth 0 (leff-tx-postings tx3)))
           (p-bank (nth 1 (leff-tx-postings tx3)))
           (tot-price (leff-test-data--extract-price-spec
                       (leff-posting-total-price p-gbp))))
      (should tot-price)
      (should (leff-math-equal-p (car tot-price) "60.00"))
      (should (string= (cdr tot-price) "EUR"))
      (should (leff-math-equal-p (leff-posting-amount p-bank) "-60.00")))
    ;; Verify tx4: lot price `{50.00 EUR}'
    (let* ((tx4 (nth 3 txs))
           (p-gold (nth 0 (leff-tx-postings tx4)))
           (lot (leff-test-data--extract-price-spec
                 (leff-posting-lot-price p-gold))))
      (should lot)
      (should (leff-math-equal-p (car lot) "50.00"))
      (should (string= (cdr lot) "EUR")))
    ;; Verify evaluated balances: real vs virtual
    (should (leff-math-equal-p
             (leff-test-data--balance-get real-bals "Assets:Bank:Main" "EUR")
             "750.00"))
    (should (leff-math-equal-p
             (leff-test-data--balance-get real-bals "Assets:Cash:USD" "USD")
             "100.00"))
    (should (leff-math-zero-p
             (leff-test-data--balance-get real-bals "Budget:Travel" "EUR")))
    (should (leff-math-equal-p
             (leff-test-data--balance-get all-bals "Budget:Travel" "EUR")
             "50.00"))
    ;; No assertion or balance warnings on valid journal
    (should (null (leff-journal-warnings journal)))))

(ert-deftest leff-test-data-hledger-balance-assertion-mismatch ()
  "Verify that a failing `=' balance assertion reports a diagnostic warning."
  (let* ((bad-journal
          (concat
           "2026-01-01 * Opening\n"
           "    Assets:Bank       100.00 EUR = 999.00 EUR\n"
           "    Equity:Opening   -100.00 EUR\n"))
         (evaluated (leff-hledger-parse-and-evaluate bad-journal)))
    (should (consp (leff-journal-warnings evaluated)))))

(ert-deftest leff-test-data-hledger-writer-monthly-split-and-backdated-cache ()
  "Verify monthly vault files and cache recalculation on backdated insertion."
  (leff-test-data--with-temp-vault
    (let ((events nil))
      (leff-bus-subscribe :tx-added (lambda (tx) (push tx events)))
      ;; 1. Append January and March transactions (skipping February initially)
      (leff-hledger-append-tx
       (make-leff-tx
        :date "2026-01-15"
        :status 'cleared
        :description "January Funding"
        :postings (list
                   (make-leff-posting :account "Assets:Bank"
                                      :amount (leff-math-parse "1000.00")
                                      :commodity "EUR")
                   (make-leff-posting :account "Income:Salary"
                                      :amount (leff-math-parse "-1000.00")
                                      :commodity "EUR"))))
      (leff-hledger-append-tx
       (make-leff-tx
        :date "2026-03-10"
        :status 'cleared
        :description "March Rent"
        :postings (list
                   (make-leff-posting :account "Expenses:Rent"
                                      :amount (leff-math-parse "300.00")
                                      :commodity "EUR")
                   (make-leff-posting :account "Assets:Bank"
                                      :amount (leff-math-parse "-300.00")
                                      :commodity "EUR"))))
      ;; Verify monthly split in leff-vault and cache creation
      (should (leff-vault-exists-p (leff-hledger-month-path "2026-01")))
      (should-not (leff-vault-exists-p (leff-hledger-month-path "2026-02")))
      (should (leff-vault-exists-p (leff-hledger-month-path "2026-03")))
      (should (leff-vault-exists-p leff-hledger-balances-path))
      (should (equal (leff-hledger-list-months) '("2026-01" "2026-03")))
      (should (= (length events) 2))
      ;; Before backdated insert: March closing balance is 1000 - 300 = 700 EUR
      (should (leff-math-equal-p
               (leff-test-data--balance-get
                (leff-hledger-balances-as-of "2026-03-31")
                "Assets:Bank" "EUR")
               "700.00"))
      ;; 2. Insert a backdated February transaction (-150.00 EUR)
      (leff-hledger-append-tx
       (make-leff-tx
        :date "2026-02-12"
        :status 'cleared
        :description "Backdated February Utilities"
        :postings (list
                   (make-leff-posting :account "Expenses:Utilities"
                                      :amount (leff-math-parse "150.00")
                                      :commodity "EUR")
                   (make-leff-posting :account "Assets:Bank"
                                      :amount (leff-math-parse "-150.00")
                                      :commodity "EUR"))))
      (should (leff-vault-exists-p (leff-hledger-month-path "2026-02")))
      (should (equal (leff-hledger-list-months) '("2026-01" "2026-02" "2026-03")))
      ;; January unchanged (1000), February updated (850), March recalculated (550)
      (should (leff-math-equal-p
               (leff-test-data--balance-get
                (leff-hledger-balances-as-of "2026-01-31")
                "Assets:Bank" "EUR")
               "1000.00"))
      (should (leff-math-equal-p
               (leff-test-data--balance-get
                (leff-hledger-balances-as-of "2026-02-28")
                "Assets:Bank" "EUR")
               "850.00"))
      (should (leff-math-equal-p
               (leff-test-data--balance-get
                (leff-hledger-balances-as-of "2026-03-31")
                "Assets:Bank" "EUR")
               "550.00"))
      ;; Verify `leff-hledger-load-period' for March uses recalculated opening balance
      (let ((mar (leff-hledger-load-period 'month "2026-03-15")))
        (should (leff-math-equal-p
                 (leff-test-data--balance-get
                  (plist-get mar :opening-balances) "Assets:Bank" "EUR")
                 "850.00"))
        (should (leff-math-equal-p
                 (leff-test-data--balance-get
                  (plist-get mar :period-changes) "Assets:Bank" "EUR")
                 "-300.00"))
        (should (leff-math-equal-p
                 (leff-test-data--balance-get
                  (plist-get mar :closing-balances) "Assets:Bank" "EUR")
                 "550.00"))
        (should (= (length (plist-get mar :transactions)) 1))))))

(ert-deftest leff-test-data-hledger-writer-prices ()
  "Verify recording and querying historical `P' prices via `leff-vault'."
  (leff-test-data--with-temp-vault
    (leff-hledger-record-price "2026-01-10" "USD" "0.91" "EUR")
    (leff-hledger-record-price "2026-02-10" "USD" "0.93" "EUR")
    (should (leff-vault-exists-p leff-hledger-prices-path))
    (should (= (length (leff-hledger-list-prices "USD" "EUR")) 2))
    (let ((latest (leff-hledger-latest-price "USD" "EUR")))
      (should latest)
      (should (string= (plist-get latest :date) "2026-02-10"))
      (should (leff-math-equal-p (plist-get latest :amount) "0.93")))))

;; ============================================================================
;; 4. `leff-io' Tests
;; ============================================================================

(ert-deftest leff-test-data-io-table-roundtrip-csv ()
  "Verify CSV table round-trip with commas and double quotes inside fields."
  (let* ((headers '("Date" "Counterparty" "Note" "Amount"))
         (rows '(("2026-03-01" "Acme, Inc." "Quote \"A\", item 1" "1250.50")
                 ("2026-03-02" "Nordic \"North\", Ltd." "Simple note" "-42.00")))
         (csv-text (leff-io-export-table 'csv headers rows))
         (imported (leff-io-import-table 'csv csv-text)))
    (should (string-match-p "\"Acme, Inc\\.\"" csv-text))
    (should (string-match-p "\"\"A\"\"" csv-text))
    (should (equal (plist-get imported :headers) headers))
    (should (equal (plist-get imported :rows) rows))))

(ert-deftest leff-test-data-io-table-roundtrip-all-formats ()
  "Verify table round-trip for TSV, JSON, Org, and Markdown."
  (let ((headers '("Code" "Name" "Amount"))
        (rows '(("A1" "Alpha Item" "100.25")
                ("B2" "Beta Item" "-55.75"))))
    (dolist (fmt '(tsv json org markdown))
      (let* ((serialized (leff-io-export-table fmt headers rows))
             (imported (leff-io-import-table fmt serialized)))
        (should (stringp serialized))
        (should (equal (plist-get imported :headers) headers))
        (should (equal (plist-get imported :rows) rows))))))

(ert-deftest leff-test-data-io-transactions-roundtrip-structured ()
  "Verify lossless multi-posting transaction round-trip for JSON, Org, and hledger."
  (let ((txs (leff-test-data--sample-transactions)))
    (dolist (fmt '(json org hledger))
      (let* ((serialized (leff-io-export-transactions fmt txs))
             (imported (leff-io-import-transactions fmt serialized)))
        (should (stringp serialized))
        (should (= (length imported) 2))
        (let ((tx1 (nth 0 imported))
              (tx2 (nth 1 imported)))
          (should (leff-tx-p tx1))
          (should (leff-tx-p tx2))
          (should (string= (leff-time-format-date (leff-tx-date tx1)) "2026-03-10"))
          (should (string= (leff-tx-description tx1) "Acme, Inc. \"Supply\""))
          (should (leff-test-data--tx-has-abs-amount-p tx1 "125.50" "EUR"))
          (should (string= (leff-time-format-date (leff-tx-date tx2)) "2026-03-15"))
          (should (string= (leff-tx-description tx2) "Nordic Consulting"))
          (should (leff-test-data--tx-has-abs-amount-p tx2 "2500.00" "EUR")))))))

(ert-deftest leff-test-data-io-transactions-bank-statement-csv ()
  "Verify CSV bank statement import with embedded commas and double quotes."
  (let* ((headers '("Date" "Description" "Amount" "Currency" "Category"))
         (rows '(("2026-03-10" "Acme, Inc. \"Supply\"" "-125.50" "EUR" "Expenses:Supplies")
                 ("2026-03-15" "Nordic Consulting" "2500.00" "EUR" "Income:Consulting")))
         (csv-text (leff-io-export-table 'csv headers rows))
         (imported (leff-io-import-transactions 'csv csv-text)))
    (should (string-match-p "\"Acme, Inc\\. \"\"Supply\"\"\"" csv-text))
    (should (= (length imported) 2))
    (let ((tx1 (nth 0 imported))
          (tx2 (nth 1 imported)))
      (should (leff-tx-p tx1))
      (should (leff-tx-p tx2))
      (should (string= (leff-time-format-date (leff-tx-date tx1)) "2026-03-10"))
      (should (string= (leff-tx-description tx1) "Acme, Inc. \"Supply\""))
      (should (leff-test-data--tx-has-abs-amount-p tx1 "125.50" "EUR"))
      (should (string= (leff-time-format-date (leff-tx-date tx2)) "2026-03-15"))
      (should (string= (leff-tx-description tx2) "Nordic Consulting"))
      (should (leff-test-data--tx-has-abs-amount-p tx2 "2500.00" "EUR")))))

(ert-deftest leff-test-data-io-transactions-tabular-formats ()
  "Verify transaction export/import across tabular formats (CSV, TSV, Markdown)."
  (let* ((stmt-headers '("Date" "Description" "Amount" "Currency"))
         (stmt-rows '(("2026-03-10" "Office Supplies" "-125.50" "EUR")
                      ("2026-03-15" "Consulting Fee" "2500.00" "EUR")))
         (txs (leff-test-data--sample-transactions)))
    ;; 1. Bank statement tabular import: 2 rows -> 2 balanced `leff-tx'.
    (dolist (fmt '(csv tsv markdown org json))
      (let* ((serialized (leff-io-export-table fmt stmt-headers stmt-rows))
             (imported (leff-io-import-transactions fmt serialized)))
        (should (= (length imported) 2))
        (should (leff-test-data--tx-has-abs-amount-p (nth 0 imported) "125.50" "EUR"))
        (should (leff-test-data--tx-has-abs-amount-p (nth 1 imported) "2500.00" "EUR"))))
    ;; 2. Flat posting-level export of 2 two-posting transactions -> 4 table rows.
    (dolist (fmt '(csv tsv markdown))
      (let* ((serialized (leff-io-export-transactions fmt txs))
             (tbl (leff-io-import-table fmt serialized)))
        (should (= (length (plist-get tbl :rows)) 4))))))

(ert-deftest leff-test-data-io-vault-roundtrip ()
  "Verify `leff-io' export and import directly through `leff-vault'."
  (leff-test-data--with-temp-vault
    (let ((txs (leff-test-data--sample-transactions)))
      (leff-io-export-to-vault "exports/sample.json" 'json txs)
      (should (leff-vault-exists-p "exports/sample.json"))
      (let ((imported (leff-io-import-transactions-from-vault "exports/sample.json")))
        (should (= (length imported) 2))
        (should (string= (leff-time-format-date (leff-tx-date (nth 0 imported)))
                         "2026-03-10"))
        (should (leff-test-data--tx-has-abs-amount-p (nth 0 imported) "125.50" "EUR"))))))

(provide 'leff-test-data)

;;; leff-test-data.el ends here
