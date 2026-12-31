;;; leff-hledger-writer.el --- Hledger formatter, monthly vault storage, and balance cache for LEFF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 LEFF Contributors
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

;; Hledger journal writer, monthly vault storage manager, closing balance
;; cache, and market price (P directive) store for LEFF.
;;
;; Storage layout inside `leff-vault':
;;   - `ledger/YYYY-MM.journal' : Monthly hledger journal files.
;;   - `ledger/balances.eld'    : Cached monthly deltas, closing balances,
;;                                accounts, and tags for fast period loading.
;;   - `ledger/prices.journal'  : Historical commodity/currency P directives.
;;
;; All monetary arithmetic uses `leff-math' (exact `calc-ext' decimals without
;; binary floating point).  All persistence goes strictly through `leff-vault'.
;; User-facing strings are localized via `leff-i18n'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'leff-i18n)
(require 'leff-math)
(require 'leff-time)
(require 'leff-vault)
(require 'leff-bus)
(require 'leff-hledger-parser nil t)

(declare-function leff-hledger-parse-string "leff-hledger-parser" (text &rest args))
(declare-function leff-hledger-parse "leff-hledger-parser" (text &rest args))
(declare-function leff-hledger-evaluate "leff-hledger-parser" (journal &rest args))
(declare-function leff-hledger-normalize "leff-hledger-parser" (journal &rest args))

;;; Localization

(leff-i18n-register-dict
 'en
 '((hledger-writer-invalid-tx . "LEFF ledger: invalid transaction object: %S")
   (hledger-writer-missing-date . "LEFF ledger: transaction is missing a valid date")
   (hledger-writer-invalid-date . "LEFF ledger: invalid date: %S")
   (hledger-writer-no-postings . "LEFF ledger: transaction must contain at least one posting")
   (hledger-writer-missing-account . "LEFF ledger: posting is missing an account name")
   (hledger-writer-multiple-inferred . "LEFF ledger: at most one posting per balance group may omit an amount")
   (hledger-writer-unbalanced-tx . "LEFF ledger: transaction does not balance for commodity %s (residual %s)")
   (hledger-writer-invalid-amount . "LEFF ledger: invalid amount value: %S")
   (hledger-writer-invalid-period . "LEFF ledger: invalid period specification: %S")
   (hledger-writer-inverted-period . "LEFF ledger: period end date %s precedes start date %s")
   (hledger-writer-invalid-price . "LEFF ledger: invalid market price entry: %S")
   (hledger-writer-invalid-commodity . "LEFF ledger: commodity must be a non-empty string: %S")
   (hledger-writer-month-header . "; LEFF hledger journal for %s")
   (hledger-writer-prices-header . "; LEFF hledger market prices")
   (hledger-writer-imported-header . "; LEFF imported hledger journal")))

(leff-i18n-register-dict
 'ru
 '((hledger-writer-invalid-tx . "Журнал LEFF: некорректный объект проводки: %S")
   (hledger-writer-missing-date . "Журнал LEFF: у проводки отсутствует корректная дата")
   (hledger-writer-invalid-date . "Журнал LEFF: некорректная дата: %S")
   (hledger-writer-no-postings . "Журнал LEFF: проводка должна содержать хотя бы одну строку")
   (hledger-writer-missing-account . "Журнал LEFF: в строке проводки отсутствует имя счёта")
   (hledger-writer-multiple-inferred . "Журнал LEFF: не более одной строки в группе балансировки может быть без суммы")
   (hledger-writer-unbalanced-tx . "Журнал LEFF: проводка не сходится по валюте %s (остаток %s)")
   (hledger-writer-invalid-amount . "Журнал LEFF: некорректное значение суммы: %S")
   (hledger-writer-invalid-period . "Журнал LEFF: некорректный интервал периода: %S")
   (hledger-writer-inverted-period . "Журнал LEFF: дата конца периода %s раньше даты начала %s")
   (hledger-writer-invalid-price . "Журнал LEFF: некорректная запись курса/цены: %S")
   (hledger-writer-invalid-commodity . "Журнал LEFF: валюта/товар должна быть непустой строкой: %S")
   (hledger-writer-month-header . "; Журнал LEFF (hledger) за %s")
   (hledger-writer-prices-header . "; Исторические курсы и цены LEFF (hledger)")
   (hledger-writer-imported-header . "; Импортированный журнал LEFF (hledger)")))

;;; Errors

(define-error 'leff-hledger-writer-error
  "LEFF hledger writer error")

(define-error 'leff-hledger-validation-error
  "LEFF hledger validation error"
  'leff-hledger-writer-error)

;;; Customization

(defgroup leff-hledger-writer nil
  "Hledger journal formatting, monthly storage, and caching for LEFF."
  :group 'leff
  :prefix "leff-hledger-")

(defcustom leff-hledger-ledger-prefix "ledger/"
  "Logical vault directory prefix for monthly journal files."
  :type 'string
  :group 'leff-hledger-writer)

(defcustom leff-hledger-balances-path "ledger/balances.eld"
  "Logical vault path for the closing balances cache file."
  :type 'string
  :group 'leff-hledger-writer)

(defcustom leff-hledger-prices-path "ledger/prices.journal"
  "Logical vault path for the hledger market prices (P directives) file."
  :type 'string
  :group 'leff-hledger-writer)

(defcustom leff-hledger-imported-path "ledger/imported.journal"
  "Logical vault path used when importing a journal without monthly splitting."
  :type 'string
  :group 'leff-hledger-writer)

(defcustom leff-hledger-indent 4
  "Number of leading spaces used to indent posting lines."
  :type 'integer
  :group 'leff-hledger-writer)

(defcustom leff-hledger-amount-column 52
  "Target right-alignment column for primary posting amounts.
At least two spaces are always kept between the account name and the amount."
  :type 'integer
  :group 'leff-hledger-writer)

(defcustom leff-hledger-default-decimals 2
  "Minimum decimal places formatted for posting amounts.
Additional significant fractional digits are never truncated.
When nil, trailing fractional zeros are stripped."
  :type '(choice (integer :tag "Minimum decimal places")
                 (const :tag "Minimal exact decimals" nil))
  :group 'leff-hledger-writer)

(defconst leff-hledger-cache-version 1
  "Schema version for `ledger/balances.eld'.")

;;; Generic Field Accessors (Struct / Plist / Alist Compatible)

(defun leff-hledger--keyword-to-symbol (key)
  "Convert keyword KEY into a plain symbol."
  (if (keywordp key)
      (intern (substring (symbol-name key) 1))
    key))

(defun leff-hledger--symbol-to-keyword (sym)
  "Convert symbol SYM into a keyword."
  (if (keywordp sym)
      sym
    (intern (concat ":" (symbol-name sym)))))

(defun leff-hledger--struct-slot-lookup (obj slot-sym)
  "Return `(t . VALUE)' if record OBJ has `cl-defstruct' slot SLOT-SYM."
  (when (and (recordp obj) (fboundp 'cl-struct-slot-info))
    (let* ((type (type-of obj))
           (slots (condition-case nil
                      (cl-struct-slot-info type)
                    (error nil)))
           (idx 0)
           (found nil))
      (while (and slots (not found))
        (when (eq (caar slots) slot-sym)
          (setq found (cons t (aref obj idx))))
        (setq slots (cdr slots)
              idx (1+ idx)))
      found)))

(defun leff-hledger--plist-p (obj)
  "Return non-nil if OBJ looks like a keyword property list."
  (and (listp obj) (consp obj) (keywordp (car obj))))

(defun leff-hledger--get (obj &rest keys)
  "Extract the first non-nil field matching KEYS from OBJ.
OBJ may be a `cl-defstruct' record, a keyword plist, or an alist."
  (let ((result nil)
        (found nil))
    (dolist (k keys)
      (unless found
        (let ((kw (leff-hledger--symbol-to-keyword k))
              (sym (leff-hledger--keyword-to-symbol k)))
          (cond
           ((recordp obj)
            (let ((cell (leff-hledger--struct-slot-lookup obj sym)))
              (when (and cell (not (null (cdr cell))))
                (setq result (cdr cell)
                      found t))))
           ((leff-hledger--plist-p obj)
            (let ((tail (plist-member obj kw)))
              (when (and tail (not (null (cadr tail))))
                (setq result (cadr tail)
                      found t))))
           ((and (listp obj) (consp (car-safe obj)))
            (let ((cell (or (assq sym obj) (assq kw obj))))
              (when (and cell (not (null (cdr cell))))
                (setq result (cdr cell)
                      found t))))))))
    result))

;;; Date & Month Helpers

(defun leff-hledger--normalize-date-iso (date)
  "Validate DATE and return its canonical ISO string \"YYYY-MM-DD\".
DATE may be an ISO string (also accepting \"/\" or \".\" separators)
or a date list recognized by `leff-time-format-date'."
  (cond
   ((null date)
    (signal 'leff-hledger-validation-error
            (list (leff-t 'hledger-writer-missing-date))))
   ((stringp date)
    (let* ((cleaned (replace-regexp-in-string
                     "[/.]" "-" (string-trim date)))
           (parsed (leff-time-parse-date cleaned t)))
      (unless (and parsed (leff-time-valid-date-p parsed))
        (signal 'leff-hledger-validation-error
                (list (leff-t 'hledger-writer-invalid-date date))))
      (leff-time-format-date parsed)))
   ((leff-time-valid-date-p date)
    (leff-time-format-date date))
   (t
    (signal 'leff-hledger-validation-error
            (list (leff-t 'hledger-writer-invalid-date date))))))

(defun leff-hledger--date-to-month (date-iso)
  "Return the \"YYYY-MM\" month key for ISO date string DATE-ISO."
  (substring date-iso 0 7))

(defun leff-hledger--month-parts (month-key)
  "Return `(YEAR . MONTH)' integer cons for MONTH-KEY \"YYYY-MM\"."
  (cons (string-to-number (substring month-key 0 4))
        (string-to-number (substring month-key 5 7))))

(defun leff-hledger--date-parts (date-iso)
  "Return `(YEAR MONTH DAY)' integers for ISO date string DATE-ISO."
  (list (string-to-number (substring date-iso 0 4))
        (string-to-number (substring date-iso 5 7))
        (string-to-number (substring date-iso 8 10))))

(defun leff-hledger--normalize-month-key (item)
  "Normalize month representation ITEM from `leff-time' to \"YYYY-MM\"."
  (cond
   ((and (stringp item)
         (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}\\'" item))
    item)
   ((and (stringp item)
         (string-match "\\`\\([0-9]\\{4\\}\\)[-/]\\([0-9]\\{1,2\\}\\)" item))
    (format "%04d-%02d"
            (string-to-number (match-string 1 item))
            (string-to-number (match-string 2 item))))
   ((and (consp item) (integerp (car item)) (integerp (cdr item)))
    (format "%04d-%02d" (car item) (cdr item)))
   ((and (listp item) (integerp (car item)) (integerp (cadr item)))
    (format "%04d-%02d" (car item) (cadr item)))
   (t
    (signal 'leff-hledger-writer-error
            (list (leff-t 'hledger-writer-invalid-period item))))))

(defun leff-hledger-month-path (month-key)
  "Return the logical vault path for MONTH-KEY (\"YYYY-MM\")."
  (let ((prefix (if (string-suffix-p "/" leff-hledger-ledger-prefix)
                    leff-hledger-ledger-prefix
                  (concat leff-hledger-ledger-prefix "/"))))
    (concat prefix month-key ".journal")))

(defun leff-hledger-list-months ()
  "Return a chronologically sorted list of \"YYYY-MM\" keys present in vault."
  (let* ((prefix (if (string-suffix-p "/" leff-hledger-ledger-prefix)
                     leff-hledger-ledger-prefix
                   (concat leff-hledger-ledger-prefix "/")))
         (rx (concat "\\`" (regexp-quote prefix)
                     "\\([0-9]\\{4\\}-[0-9]\\{2\\}\\)\\.journal\\'"))
         (files (leff-vault-list-files prefix))
         (months nil))
    (dolist (path files)
      (when (and (stringp path) (string-match rx path))
        (let ((mk (match-string 1 path)))
          (unless (member mk months)
            (push mk months)))))
    (sort months #'string<)))

;;; Exact Quantity & Commodity Formatting (Strict `leff-math', Zero Float)

(defun leff-hledger--parse-calc-number (val)
  "Convert VAL into a `leff-math' Calc number or signal a validation error."
  (cond
   ((leff-math-number-p val)
    val)
   ((integerp val)
    (leff-math-parse (number-to-string val)))
   ((stringp val)
    (let ((parsed (leff-math-parse (string-trim val) t)))
      (unless parsed
        (signal 'leff-hledger-validation-error
                (list (leff-t 'hledger-writer-invalid-amount val))))
      parsed))
   (t
    (signal 'leff-hledger-validation-error
            (list (leff-t 'hledger-writer-invalid-amount val))))))

(defun leff-hledger--trim-decimal-zeros (num-str min-decimals)
  "Trim trailing fractional zeros from NUM-STR keeping at least MIN-DECIMALS."
  (let ((min-dec (max 0 (or min-decimals 0))))
    (if (not (string-match "\\`\\(-?[0-9]+\\)\\.\\([0-9]+\\)\\'" num-str))
        num-str
      (let ((int-part (match-string 1 num-str))
            (frac-part (match-string 2 num-str)))
        (while (and (> (length frac-part) min-dec)
                    (string-suffix-p "0" frac-part))
          (setq frac-part (substring frac-part 0 (1- (length frac-part)))))
        (if (string-empty-p frac-part)
            int-part
          (concat int-part "." frac-part))))))

(defun leff-hledger--format-quantity (val &optional min-decimals)
  "Format Calc number VAL as a plain decimal string without precision loss.
MIN-DECIMALS specifies the minimum fractional digits to retain (nil means
strip unnecessary trailing zeros).  Never uses binary floating point."
  (let* ((num (leff-hledger--parse-calc-number val))
         (num (if (leff-math-zero-p num) (leff-math-parse "0") num))
         (min-dec (if (integerp min-decimals) (max 0 min-decimals) 0)))
    (cond
     ((or (integerp num)
          (and (consp num) (memq (car num) '(bigpos bigneg))))
      (leff-math-format num min-dec "" "."))
     ((and (consp num) (eq (car num) 'float))
      (let* ((exp (nth 2 num))
             (raw-dec (if (< exp 0) (- exp) 0))
             (target-dec (max raw-dec min-dec))
             (formatted (leff-math-format num target-dec "" ".")))
        (leff-hledger--trim-decimal-zeros formatted min-dec)))
     ((and (consp num) (eq (car num) 'frac))
      (let* ((target-dec (max 8 min-dec))
             (formatted (leff-math-format num target-dec "" ".")))
        (leff-hledger--trim-decimal-zeros formatted min-dec)))
     (t
      (let ((formatted (leff-math-format num (max 6 min-dec) "" ".")))
        (leff-hledger--trim-decimal-zeros formatted min-dec))))))

(defun leff-hledger--commodity-needs-quotes-p (commodity)
  "Return non-nil if COMMODITY requires double quotes in hledger syntax."
  (and (stringp commodity)
       (not (string-empty-p commodity))
       (not (null (string-match-p
                   "[0-9 \t\r\n;+@={}()\\[\\]\"\\\\-]"
                   commodity)))))

(defun leff-hledger--format-commodity (commodity)
  "Format COMMODITY for hledger, quoting it when syntactically required."
  (let ((c (if (stringp commodity) (string-trim commodity) "")))
    (cond
     ((string-empty-p c) "")
     ((leff-hledger--commodity-needs-quotes-p c)
      (concat "\""
              (replace-regexp-in-string
               "\"" "\\\\\""
               (replace-regexp-in-string "\\\\" "\\\\\\\\" c))
              "\""))
     (t c))))

(defun leff-hledger--normalize-amount (amount)
  "Normalize AMOUNT (struct, plist, alist, cons, string, or number) to a plist.
Returns nil when AMOUNT is nil; otherwise returns a plist with keys
`:quantity', `:commodity', `:side', `:spaced', and `:decimals'."
  (cond
   ((null amount) nil)
   ((stringp amount)
    (leff-hledger--parse-amount-string amount))
   ((or (leff-math-number-p amount) (integerp amount))
    (list :quantity (leff-hledger--parse-calc-number amount)
          :commodity ""
          :side 'right
          :spaced t
          :decimals nil))
   ((and (consp amount)
         (not (keywordp (car amount)))
         (or (leff-math-number-p (car amount)) (integerp (car amount)))
         (stringp (cdr amount)))
    (list :quantity (leff-hledger--parse-calc-number (car amount))
          :commodity (string-trim (cdr amount))
          :side 'right
          :spaced t
          :decimals nil))
   (t
    (let* ((raw-qty (leff-hledger--get amount :quantity :value :number :qty :amount))
           (qty (leff-hledger--parse-calc-number raw-qty))
           (comm (or (leff-hledger--get amount :commodity :currency :symbol) ""))
           (style (leff-hledger--get amount :style))
           (side (or (leff-hledger--get amount :side :commodity-side :position)
                     (and style (leff-hledger--get style :side :commodity-side :position))
                     'right))
           (spaced-raw (or (leff-hledger--get amount :spaced :space-p :commodity-spaced)
                           (and style (leff-hledger--get style :spaced :space-p))))
           (spaced (if (null spaced-raw)
                       (if (memq side '(left prefix L)) nil t)
                     (not (null spaced-raw))))
           (decimals (or (leff-hledger--get amount :decimals :precision)
                         (and style (leff-hledger--get style :decimals :precision)))))
      (list :quantity qty
            :commodity (if (stringp comm) (string-trim comm) "")
            :side side
            :spaced spaced
            :decimals decimals)))))

(defun leff-hledger--posting-amount (posting)
  "Extract normalized amount plist from POSTING, preserving separate `:commodity'."
  (let ((amt-raw (leff-hledger--get posting :amount)))
    (when amt-raw
      (let ((norm (leff-hledger--normalize-amount amt-raw))
            (pcomm (leff-hledger--get posting :commodity :currency)))
        (when (and norm
                   (string-empty-p (or (plist-get norm :commodity) ""))
                   (stringp pcomm)
                   (not (string-empty-p (string-trim pcomm))))
          (setq norm (plist-put (copy-sequence norm)
                                :commodity (string-trim pcomm))))
        norm))))

(defun leff-hledger--posting-cost (posting)
  "Extract cost spec from POSTING (`:cost', `:price', `:total-price', or `:unit-price')."
  (or (leff-hledger--get posting :cost :price)
      (let ((tp (leff-hledger--get posting :total-price)))
        (when tp (list :type 'total :amount tp)))
      (let ((up (leff-hledger--get posting :unit-price)))
        (when up (list :type 'unit :amount up)))))


(defun leff-hledger--format-amount (amount &optional override-decimals)
  "Format normalized or raw AMOUNT into valid hledger syntax."
  (let* ((norm (leff-hledger--normalize-amount amount))
         (qty (plist-get norm :quantity))
         (comm (leff-hledger--format-commodity (plist-get norm :commodity)))
         (side (plist-get norm :side))
         (spaced (plist-get norm :spaced))
         (decimals (cond
                    ((integerp override-decimals) override-decimals)
                    ((integerp (plist-get norm :decimals))
                     (plist-get norm :decimals))
                    (t leff-hledger-default-decimals)))
         (neg-p (leff-math-neg-p qty))
         (abs-qty (if neg-p (leff-math-abs qty) qty))
         (abs-str (leff-hledger--format-quantity abs-qty decimals))
         (sign-str (if neg-p "-" ""))
         (sep (if spaced " " "")))
    (cond
     ((string-empty-p comm)
      (concat sign-str abs-str))
     ((memq side '(left prefix L))
      (concat sign-str comm sep abs-str))
     (t
      (concat sign-str abs-str (if (string-empty-p sep) " " sep) comm)))))

;;; Tags & Comments Helpers

(defun leff-hledger--extract-tags-from-comment (comment)
  "Extract an alist of `(TAG . VALUE)' pairs from hledger COMMENT string."
  (let ((tags nil))
    (when (and (stringp comment) (not (string-empty-p comment)))
      (let ((start 0))
        (while (string-match
                "\\(?:\\`\\|[, \t]\\)\\([^ \t\r\n,:;]+\\):\\([^,\r\n]*\\)"
                comment start)
          (let ((k (string-trim (match-string 1 comment)))
                (v (string-trim (match-string 2 comment))))
            (unless (string-empty-p k)
              (push (cons k (if (string-empty-p v) nil v)) tags)))
          (setq start (match-end 0)))))
    (nreverse tags)))

(defun leff-hledger--normalize-tags (tags)
  "Normalize TAGS into a list of `(KEY . VALUE)' string pairs."
  (let ((out nil))
    (dolist (entry tags)
      (cond
       ((consp entry)
        (let* ((raw-k (car entry))
               (raw-v (cdr entry))
               (k (cond ((stringp raw-k) (string-trim raw-k))
                        ((symbolp raw-k) (symbol-name raw-k))
                        (t nil)))
               (v (cond ((null raw-v) nil)
                        ((stringp raw-v) (string-trim raw-v))
                        ((symbolp raw-v) (symbol-name raw-v))
                        (t (format "%s" raw-v)))))
          (when (and k (not (string-empty-p k)))
            (push (cons k (if (and v (string-empty-p v)) nil v)) out))))
       ((stringp entry)
        (let ((trimmed (string-trim entry)))
          (unless (string-empty-p trimmed)
            (push (cons trimmed nil) out))))))
    (nreverse out)))

(defun leff-hledger--format-comment-and-tags (comment tags)
  "Combine COMMENT string and TAGS alist into a single hledger comment text.
Returns nil when both are empty.  Avoids duplicating tags already present
inside COMMENT."
  (let* ((base (if (stringp comment) (string-trim comment) ""))
         (existing-keys (mapcar #'car (leff-hledger--extract-tags-from-comment base)))
         (norm-tags (leff-hledger--normalize-tags tags))
         (extra-parts nil))
    (dolist (pair norm-tags)
      (let ((k (car pair))
            (v (cdr pair)))
        (unless (member k existing-keys)
          (push (if (and v (not (string-empty-p v)))
                    (concat k ":" v)
                  (concat k ":"))
                extra-parts)
          (push k existing-keys))))
    (let ((tags-str (mapconcat #'identity (nreverse extra-parts) ", ")))
      (cond
       ((and (string-empty-p base) (string-empty-p tags-str)) nil)
       ((string-empty-p base) tags-str)
       ((string-empty-p tags-str) base)
       ((string-suffix-p "," base) (concat base " " tags-str))
       (t (concat base ", " tags-str))))))

;;; Transaction Formatting

(defun leff-hledger--format-status (status)
  "Convert STATUS to hledger status string (`\"*\"', `\"!\"', or nil)."
  (cond
   ((or (eq status 'cleared) (eq status '*) (equal status "*")) "*")
   ((or (eq status 'pending) (eq status '!) (equal status "!")) "!")
   (t nil)))

(defun leff-hledger--format-account (account virtual)
  "Format ACCOUNT name applying hledger virtual brackets for VIRTUAL type."
  (let ((acc (string-trim account)))
    (cond
     ((memq virtual '(balanced balanced-virtual brackets))
      (concat "[" acc "]"))
     ((or (memq virtual '(unbalanced virtual parens))
          (eq virtual t))
      (concat "(" acc ")"))
     (t acc))))

(defun leff-hledger--format-cost (cost)
  "Format posting COST (unit `@' or total `@@') into a string or nil."
  (when cost
    (let* ((type (leff-hledger--get cost :type :kind))
           (total-p (or (leff-hledger--get cost :total-p :total)
                        (memq type '(total @@))
                        (equal type "@@")))
           (amt (or (leff-hledger--get cost :amount :price :value) cost))
           (op (if total-p "@@" "@")))
      (concat op " " (leff-hledger--format-amount amt nil)))))

(defun leff-hledger--format-assertion (assertion)
  "Format posting balance ASSERTION into a string or nil."
  (when assertion
    (let* ((op-raw (leff-hledger--get assertion :operator :op :type :kind))
           (strict-p (or (leff-hledger--get assertion :strict-p :total-p :total)
                         (memq op-raw '(== ==* total strict total-inclusive))
                         (member op-raw '("==" "==*"))))
           (incl-p (or (leff-hledger--get assertion :inclusive-p :subaccounts-p :inclusive)
                       (memq op-raw '(=* ==* inclusive total-inclusive))
                       (member op-raw '("=*" "==*"))))
           (op (cond
                ((and strict-p incl-p) "==*")
                (strict-p "==")
                (incl-p "=*")
                (t "=")))
           (amt (or (leff-hledger--get assertion :amount :balance :value) assertion)))
      (concat op " " (leff-hledger--format-amount amt)))))

(defun leff-hledger--posting-comment-text (posting)
  "Build the comment text for POSTING, including posting-level dates and tags."
  (let* ((comment (leff-hledger--get posting :comment))
         (tags (leff-hledger--normalize-tags (leff-hledger--get posting :tags)))
         (pdate (leff-hledger--get posting :date))
         (pdate2 (leff-hledger--get posting :date2 :aux-date :secondary-date)))
    (when pdate
      (let ((iso (leff-hledger--normalize-date-iso pdate)))
        (unless (assoc "date" tags)
          (setq tags (cons (cons "date" iso) tags)))))
    (when pdate2
      (let ((iso2 (leff-hledger--normalize-date-iso pdate2)))
        (unless (assoc "date2" tags)
          (setq tags (cons (cons "date2" iso2) tags)))))
    (leff-hledger--format-comment-and-tags comment tags)))

(defun leff-hledger-format-tx (tx)
  "Format transaction TX into valid, column-aligned hledger journal syntax.
TX may be a `leff-tx' struct (from `leff-hledger-parser'), a plist, or an
alist containing `:date', `:postings', and optional `:date2', `:status',
`:code', `:description' (or `:payee' / `:note'), `:comment', and `:tags'.
Returns a UTF-8 string terminated by a single newline."
  (unless (or (recordp tx) (listp tx))
    (signal 'leff-hledger-validation-error
            (list (leff-t 'hledger-writer-invalid-tx tx))))
  (let* ((date-iso (leff-hledger--normalize-date-iso
                    (leff-hledger--get tx :date)))
         (date2-raw (leff-hledger--get tx :date2 :aux-date :secondary-date))
         (date2-iso (when date2-raw
                      (leff-hledger--normalize-date-iso date2-raw)))
         (status-str (leff-hledger--format-status
                      (leff-hledger--get tx :status)))
         (code-raw (leff-hledger--get tx :code))
         (code-str (when (and (stringp code-raw)
                              (not (string-empty-p (string-trim code-raw))))
                     (replace-regexp-in-string
                      "[\r\n)]+" " " (string-trim code-raw))))
         (desc-raw (leff-hledger--get tx :description))
         (payee-raw (leff-hledger--get tx :payee))
         (note-raw (leff-hledger--get tx :note))
         (desc-str (cond
                    ((and (stringp desc-raw)
                          (not (string-empty-p (string-trim desc-raw))))
                     (replace-regexp-in-string "[\r\n]+" " " (string-trim desc-raw)))
                    ((and (stringp payee-raw) (stringp note-raw)
                          (not (string-empty-p (string-trim payee-raw)))
                          (not (string-empty-p (string-trim note-raw))))
                     (concat (string-trim payee-raw) " | " (string-trim note-raw)))
                    ((and (stringp payee-raw)
                          (not (string-empty-p (string-trim payee-raw))))
                     (string-trim payee-raw))
                    ((and (stringp note-raw)
                          (not (string-empty-p (string-trim note-raw))))
                     (string-trim note-raw))
                    (t "")))
         (comment-text (leff-hledger--format-comment-and-tags
                        (leff-hledger--get tx :comment)
                        (leff-hledger--get tx :tags)))
         (comment-lines (when comment-text
                          (split-string comment-text "\r?\n")))
         (postings (leff-hledger--get tx :postings))
         (indent-str (make-string (max 1 leff-hledger-indent) ?\s))
         (lines nil))
    (unless (and (listp postings) postings)
      (signal 'leff-hledger-validation-error
              (list (leff-t 'hledger-writer-no-postings))))
    ;; Build transaction header line
    (let ((header (concat date-iso
                          (if date2-iso (concat "=" date2-iso) "")
                          (if status-str (concat " " status-str) "")
                          (if code-str (concat " (" code-str ")") "")
                          (if (string-empty-p desc-str) "" (concat " " desc-str))
                          (if (and comment-lines (not (string-empty-p (car comment-lines))))
                              (concat "  ; " (car comment-lines))
                            ""))))
      (push header lines)
      (dolist (extra-line (cdr comment-lines))
        (push (concat indent-str "; " (string-trim extra-line)) lines)))
    ;; Precompute posting pieces for clean column alignment
    (let ((prepared nil)
          (max-left 0)
          (max-amt 0))
      (dolist (p postings)
        (let* ((acc (leff-hledger--get p :account))
               (virt (leff-hledger--get p :virtual :virtual-type :type))
               (pstat (leff-hledger--format-status (leff-hledger--get p :status)))
               (amt-raw (leff-hledger--posting-amount p))
               (cost-raw (leff-hledger--posting-cost p))
               (assert-raw (leff-hledger--get p :assertion :balance-assertion))
               (pcomment (leff-hledger--posting-comment-text p)))
          (unless (and (stringp acc) (not (string-empty-p (string-trim acc))))
            (signal 'leff-hledger-validation-error
                    (list (leff-t 'hledger-writer-missing-account))))
          (let* ((left (concat indent-str
                               (if pstat (concat pstat " ") "")
                               (leff-hledger--format-account acc virt)))
                 (amt-str (when amt-raw (leff-hledger--format-amount amt-raw)))
                 (cost-str (leff-hledger--format-cost cost-raw))
                 (assert-str (leff-hledger--format-assertion assert-raw)))
            (when (or amt-str cost-str assert-str)
              (setq max-left (max max-left (length left)))
              (when amt-str
                (setq max-amt (max max-amt (length amt-str)))))
            (push (list :left left
                        :amt amt-str
                        :cost cost-str
                        :assert assert-str
                        :comment pcomment)
                  prepared))))
      (setq prepared (nreverse prepared))
      (let ((target-col (max leff-hledger-amount-column
                             (+ max-left 2 max-amt))))
        (dolist (item prepared)
          (let* ((left (plist-get item :left))
                 (amt (plist-get item :amt))
                 (cost (plist-get item :cost))
                 (assert-str (plist-get item :assert))
                 (pcomment (plist-get item :comment))
                 (pcomment-lines (when pcomment (split-string pcomment "\r?\n")))
                 (line
                  (cond
                   (amt
                    (let* ((pad (max 2 (- target-col (length left) (length amt))))
                           (body (concat left (make-string pad ?\s) amt
                                         (if cost (concat " " cost) "")
                                         (if assert-str (concat " " assert-str) ""))))
                      (if (and pcomment-lines (not (string-empty-p (car pcomment-lines))))
                          (concat body "  ; " (car pcomment-lines))
                        body)))
                   (assert-str
                    (let* ((pad (max 2 (- target-col (length left) (length assert-str))))
                           (body (concat left (make-string pad ?\s) assert-str)))
                      (if (and pcomment-lines (not (string-empty-p (car pcomment-lines))))
                          (concat body "  ; " (car pcomment-lines))
                        body)))
                   (t
                    (if (and pcomment-lines (not (string-empty-p (car pcomment-lines))))
                        (concat left "  ; " (car pcomment-lines))
                      left)))))
            (push line lines)
            (dolist (extra-comment (cdr pcomment-lines))
              (push (concat indent-str "; " (string-trim extra-comment)) lines))))))
    (concat (mapconcat #'identity (nreverse lines) "\n") "\n")))

;;; Built-in Hledger Parser Fallback & Parser Bridge

(defun leff-hledger--split-comment-outside-quotes (str)
  "Split STR at the first `;' outside double quotes.
Returns `(CODE-PART . COMMENT-PART)' where COMMENT-PART is nil if absent."
  (let ((len (length str))
        (i 0)
        (in-quote nil)
        (escaped nil)
        (semi-pos nil))
    (while (and (< i len) (not semi-pos))
      (let ((ch (aref str i)))
        (cond
         (escaped (setq escaped nil))
         ((and in-quote (= ch ?\\)) (setq escaped t))
         ((= ch ?\") (setq in-quote (not in-quote)))
         ((and (not in-quote) (= ch ?\;))
          (setq semi-pos i))))
      (setq i (1+ i)))
    (if semi-pos
        (cons (string-trim-right (substring str 0 semi-pos))
              (string-trim (substring str (1+ semi-pos))))
      (cons (string-trim-right str) nil))))

(defun leff-hledger--normalize-numeric-string (raw)
  "Normalize a formatted decimal string RAW (handling thousands separators).
Returns a clean ASCII numeric string for `leff-math-parse', or nil."
  (let ((s (replace-regexp-in-string "[ \t_']" "" (string-trim raw))))
    (when (string-match-p "\\`[+-]?[0-9][0-9.,]*\\'" s)
      (let ((has-dot (string-match-p "\\." s))
            (has-comma (string-match-p "," s)))
        (cond
         ((and has-dot has-comma)
          (let ((last-dot (cl-position ?. s :from-end t))
                (last-comma (cl-position ?, s :from-end t)))
            (if (> last-comma last-dot)
                (replace-regexp-in-string
                 "," "."
                 (replace-regexp-in-string "\\." "" s))
              (replace-regexp-in-string "," "" s))))
         (has-comma
          ;; Single comma with 3 trailing digits could be thousands or decimal;
          ;; multiple commas are always thousands separators.
          (let ((comma-count (cl-count ?, s)))
            (if (> comma-count 1)
                (replace-regexp-in-string "," "" s)
              (replace-regexp-in-string "," "." s))))
         (has-dot
          (let ((dot-count (cl-count ?. s)))
            (if (> dot-count 1)
                (replace-regexp-in-string "\\." "" s)
              s)))
         (t s))))))

(defun leff-hledger--unquote-commodity (str)
  "Remove surrounding double quotes and unescape commodity STR if quoted."
  (let ((s (string-trim str)))
    (if (and (>= (length s) 2)
             (= (aref s 0) ?\")
             (= (aref s (1- (length s))) ?\"))
        (replace-regexp-in-string
         "\\\\\\([\"\\\\]\\)" "\\1"
         (substring s 1 (1- (length s))))
      s)))

(defun leff-hledger--parse-amount-string (str)
  "Parse hledger amount string STR into a normalized amount plist.
Returns a plist with `:quantity', `:commodity', `:side', `:spaced', or nil."
  (let ((s (string-trim str)))
    (unless (string-empty-p s)
      (let ((sign nil)
            (comm "")
            (side 'right)
            (spaced t)
            (num-raw nil))
        ;; Extract leading sign if present
        (when (string-match "\\`\\([+-]\\)[ \t]*\\(.*\\)\\'" s)
          (setq sign (match-string 1 s)
                s (match-string 2 s)))
        (cond
         ;; Prefix quoted commodity: "USD" 100.00
         ((string-match
           "\\`\\(\"\\(?:[^\"\\\\]\\|\\\\.\\)*\"\\)\\([ \t]*\\)\\([+-]?[0-9][0-9., ]*\\)\\'"
           s)
          (setq comm (leff-hledger--unquote-commodity (match-string 1 s))
                spaced (not (string-empty-p (match-string 2 s)))
                num-raw (match-string 3 s)
                side 'left))
         ;; Suffix quoted commodity: 100.00 "GOLD 1g"
         ((string-match
           "\\`\\([+-]?[0-9][0-9., ]*\\)\\([ \t]*\\)\\(\"\\(?:[^\"\\\\]\\|\\\\.\\)*\"\\)\\'"
           s)
          (setq num-raw (match-string 1 s)
                spaced (not (string-empty-p (match-string 2 s)))
                comm (leff-hledger--unquote-commodity (match-string 3 s))
                side 'right))
         ;; Suffix plain commodity: 100.00 USD
         ((string-match
           "\\`\\([+-]?[0-9][0-9.,]*\\)\\([ \t]*\\)\\([^0-9 \t\r\n.,+-][^ \t\r\n]*\\)\\'"
           s)
          (setq num-raw (match-string 1 s)
                spaced (not (string-empty-p (match-string 2 s)))
                comm (match-string 3 s)
                side 'right))
         ;; Prefix plain commodity: $100.00 or EUR 100.00 or $-100.00
         ((string-match
           "\\`\\([^0-9 \t\r\n.,+-][^0-9 \t\r\n+-]*\\)\\([ \t]*\\)\\([+-]?[0-9][0-9.,]*\\)\\'"
           s)
          (setq comm (match-string 1 s)
                spaced (not (string-empty-p (match-string 2 s)))
                num-raw (match-string 3 s)
                side 'left))
         ;; Bare numeric amount
         ((string-match "\\`\\([+-]?[0-9][0-9.,]*\\)\\'" s)
          (setq num-raw (match-string 1 s)
                comm ""
                side 'right
                spaced t)))
        (when num-raw
          (let* ((clean-num (leff-hledger--normalize-numeric-string num-raw))
                 (full-num (when clean-num
                             (cond
                              ((null sign) clean-num)
                              ((string-prefix-p "-" clean-num)
                               (if (string= sign "-")
                                   (substring clean-num 1)
                                 clean-num))
                              ((string-prefix-p "+" clean-num)
                               (concat sign (substring clean-num 1)))
                              (t (concat sign clean-num)))))
                 (calc-val (and full-num (leff-math-parse full-num t))))
            (when calc-val
              (list :quantity calc-val
                    :commodity comm
                    :side side
                    :spaced spaced
                    :decimals nil))))))))

(defun leff-hledger--find-operator-outside-quotes (str operators)
  "Find the earliest match in STR of any string in OPERATORS outside quotes.
OPERATORS should be ordered longest-first.  Returns `(POS . OP)' or nil."
  (let ((len (length str))
        (i 0)
        (in-quote nil)
        (escaped nil)
        (found nil))
    (while (and (< i len) (not found))
      (let ((ch (aref str i)))
        (cond
         (escaped (setq escaped nil))
         ((and in-quote (= ch ?\\)) (setq escaped t))
         ((= ch ?\") (setq in-quote (not in-quote)))
         ((not in-quote)
          (let ((ops operators))
            (while (and ops (not found))
              (let* ((op (car ops))
                     (oplen (length op)))
                (when (and (<= (+ i oplen) len)
                           (string= (substring str i (+ i oplen)) op)
                           (or (= i 0) (memq (aref str (1- i)) '(?\s ?\t)))
                           (or (= (+ i oplen) len)
                               (memq (aref str (+ i oplen)) '(?\s ?\t))))
                  (setq found (cons i op))))
              (setq ops (cdr ops)))))))
      (setq i (1+ i)))
    found))

(defun leff-hledger--apply-aliases (account aliases)
  "Apply ALIASES alist `(FROM . TO)' to ACCOUNT name."
  (let ((acc account))
    (dolist (pair aliases)
      (let ((from (car pair))
            (to (cdr pair)))
        (cond
         ((string= acc from)
          (setq acc to))
         ((string-prefix-p (concat from ":") acc)
          (setq acc (concat to (substring acc (length from))))))))
    acc))

(defun leff-hledger--builtin-parse-posting-line (line aliases)
  "Parse an indented posting LINE applying ALIASES.  Returns a posting plist."
  (let* ((split (leff-hledger--split-comment-outside-quotes line))
         (body (string-trim (car split)))
         (comment (cdr split))
         (tags (leff-hledger--extract-tags-from-comment comment))
         (status nil)
         (virtual nil)
         (account nil)
         (rest-str nil)
         (amount nil)
         (cost nil)
         (assertion nil))
    ;; Optional posting-level status
    (when (string-match "\\`\\([*!]\\)[ \t]+\\(.*\\)\\'" body)
      (setq status (if (string= (match-string 1 body) "*") 'cleared 'pending)
            body (match-string 2 body)))
    ;; Split account from amount/assertion on 2+ spaces or TAB
    (if (string-match "\\`\\(.*?\\)\\(?:[ \t]*\t[ \t]*\\|  +\\)\\(.*\\)\\'" body)
        (setq account (string-trim (match-string 1 body))
              rest-str (string-trim (match-string 2 body)))
      (setq account (string-trim body)
            rest-str nil))
    ;; Detect virtual account wrappers
    (cond
     ((and (>= (length account) 2)
           (= (aref account 0) ?\()
           (= (aref account (1- (length account))) ?\)))
      (setq virtual 'unbalanced
            account (string-trim (substring account 1 (1- (length account))))))
     ((and (>= (length account) 2)
           (= (aref account 0) ?\[)
           (= (aref account (1- (length account))) ?\]))
      (setq virtual 'balanced
            account (string-trim (substring account 1 (1- (length account)))))))
    (setq account (leff-hledger--apply-aliases account aliases))
    ;; Parse amount, cost (@ / @@), and balance assertion (= / == / =* / ==*)
    (when (and rest-str (not (string-empty-p rest-str)))
      (let* ((assert-hit (leff-hledger--find-operator-outside-quotes
                          rest-str '("==*" "==" "=*" "=")))
             (before-assert (if assert-hit
                                (string-trim (substring rest-str 0 (car assert-hit)))
                              rest-str))
             (assert-str (when assert-hit
                           (string-trim
                            (substring rest-str (+ (car assert-hit)
                                                   (length (cdr assert-hit))))))))
        (when (and assert-hit assert-str (not (string-empty-p assert-str)))
          (let ((parsed-assert (leff-hledger--parse-amount-string assert-str)))
            (when parsed-assert
              (setq assertion (list :operator (cdr assert-hit)
                                    :amount parsed-assert)))))
        (when (not (string-empty-p before-assert))
          (let* ((cost-hit (leff-hledger--find-operator-outside-quotes
                            before-assert '("@@" "@")))
                 (amt-str (if cost-hit
                              (string-trim (substring before-assert 0 (car cost-hit)))
                            before-assert))
                 (cost-str (when cost-hit
                             (string-trim
                              (substring before-assert (+ (car cost-hit)
                                                          (length (cdr cost-hit))))))))
            (unless (string-empty-p amt-str)
              (setq amount (leff-hledger--parse-amount-string amt-str)))
            (when (and cost-hit cost-str (not (string-empty-p cost-str)))
              (let ((parsed-cost (leff-hledger--parse-amount-string cost-str)))
                (when parsed-cost
                  (setq cost (list :type (if (string= (cdr cost-hit) "@@")
                                             'total
                                           'unit)
                                   :amount parsed-cost)))))))))
    (list :account account
          :status status
          :virtual virtual
          :amount amount
          :cost cost
          :assertion assertion
          :comment comment
          :tags tags)))

(defun leff-hledger--parse-price-line (line)
  "Parse a hledger `P' market price directive LINE.
Returns a plist `(:date :commodity :amount :price-commodity)' or nil."
  (let* ((split (leff-hledger--split-comment-outside-quotes line))
         (body (string-trim (car split))))
    (when (string-match
           "\\`P[ \t]+\\([0-9]\\{4\\}[-/.][0-9]\\{1,2\\}[-/.][0-9]\\{1,2\\}\\)\\(?:[ \t]+[0-9:]+\\)?[ \t]+\\(\"\\(?:[^\"\\\\]\\|\\\\.\\)*\"\\|[^ \t]+\\)[ \t]+\\(.+\\)\\'"
           body)
      (let* ((raw-date (match-string 1 body))
             (raw-comm (leff-hledger--unquote-commodity (match-string 2 body)))
             (raw-price (string-trim (match-string 3 body)))
             (parsed-date (leff-time-parse-date
                           (replace-regexp-in-string "[/.]" "-" raw-date) t))
             (parsed-amt (leff-hledger--parse-amount-string raw-price)))
        (when (and parsed-date
                   (leff-time-valid-date-p parsed-date)
                   (not (string-empty-p raw-comm))
                   parsed-amt
                   (not (string-empty-p (plist-get parsed-amt :commodity))))
          (list :date (leff-time-format-date parsed-date)
                :commodity raw-comm
                :amount (plist-get parsed-amt :quantity)
                :price-commodity (plist-get parsed-amt :commodity)))))))

(defun leff-hledger--builtin-parse-journal (text)
  "Parse hledger journal TEXT using the built-in canonical parser.
Returns a plist `(:transactions TXS :prices PRICES :accounts ACCOUNTS)'."
  (let ((lines (split-string (or text "") "\r?\n"))
        (in-block-comment nil)
        (default-year nil)
        (aliases nil)
        (declared-accounts nil)
        (prices nil)
        (transactions nil)
        (current-tx nil))
    (cl-labels
        ((finish-tx ()
           (when current-tx
             (plist-put current-tx :postings
                        (nreverse (plist-get current-tx :postings)))
             (push current-tx transactions)
             (setq current-tx nil))))
      (dolist (line lines)
        (let ((trimmed (string-trim line)))
          (cond
           (in-block-comment
            (when (string-match-p "\\`end comment\\b" trimmed)
              (setq in-block-comment nil)))
           ((string-match-p "\\`comment\\b" trimmed)
            (finish-tx)
            (setq in-block-comment t))
           ((string-empty-p trimmed)
            (finish-tx))
           ((string-match-p "\\`[;#%*]" trimmed)
            (when (and current-tx (string-match-p "\\`[ \t]+" line))
              ;; Indented comment belonging to current transaction
              (let* ((ctext (string-trim (substring trimmed 1)))
                     (extra-tags (leff-hledger--extract-tags-from-comment ctext))
                     (prev-comment (plist-get current-tx :comment))
                     (prev-tags (plist-get current-tx :tags)))
                (when (not (string-empty-p ctext))
                  (plist-put current-tx :comment
                             (if (and prev-comment (not (string-empty-p prev-comment)))
                                 (concat prev-comment "\n" ctext)
                               ctext)))
                (when extra-tags
                  (plist-put current-tx :tags (append prev-tags extra-tags))))))
           ;; Indented posting line
           ((and current-tx (string-match-p "\\`[ \t]+" line))
            (let ((posting (leff-hledger--builtin-parse-posting-line line aliases)))
              (when (and posting (not (string-empty-p (plist-get posting :account))))
                (plist-put current-tx :postings
                           (cons posting (plist-get current-tx :postings))))))
           ;; Price directive: P DATE COMMODITY PRICE
           ((string-match-p "\\`P[ \t]+" line)
            (finish-tx)
            (let ((p (leff-hledger--parse-price-line line)))
              (when p (push p prices))))
           ;; Default year directive: Y 2026 / year 2026
           ((string-match "\\`\\(?:Y\\|year\\)[ \t]+\\([0-9]\\{4\\}\\)" trimmed)
            (finish-tx)
            (setq default-year (match-string 1 trimmed)))
           ;; Alias directive: alias OLD = NEW
           ((string-match "\\`alias[ \t]+\\([^=]+\\)=\\(.+\\)\\'" trimmed)
            (finish-tx)
            (let ((from (string-trim (match-string 1 trimmed)))
                  (to (string-trim (match-string 2 trimmed))))
              (unless (or (string-empty-p from) (string-empty-p to))
                (push (cons from to) aliases))))
           ;; Account directive: account NAME
           ((string-match "\\`account[ \t]+\\([^;\r\n]+\\)" trimmed)
            (finish-tx)
            (let ((acc (string-trim (match-string 1 trimmed))))
              (unless (string-empty-p acc)
                (push acc declared-accounts))))
           ;; Transaction header: YYYY-MM-DD[=YYYY-MM-DD] ...
           ((string-match
             "\\`\\(\\(?:[0-9]\\{4\\}[-/.]\\)?[0-9]\\{1,2\\}[-/.][0-9]\\{1,2\\}\\)\\(?:=\\(\\(?:[0-9]\\{4\\}[-/.]\\)?[0-9]\\{1,2\\}[-/.][0-9]\\{1,2\\}\\)\\)?\\(?:[ \t]+\\(.*\\)\\)?\\'"
             line)
            (finish-tx)
            (let* ((raw-d1 (match-string 1 line))
                   (raw-d2 (match-string 2 line))
                   (rest (or (match-string 3 line) ""))
                   (full-d1 (if (and default-year
                                     (not (string-match-p "\\`[0-9]\\{4\\}[-/.]" raw-d1)))
                                (concat default-year "-" raw-d1)
                              raw-d1))
                   (full-d2 (when raw-d2
                              (if (and default-year
                                       (not (string-match-p "\\`[0-9]\\{4\\}[-/.]" raw-d2)))
                                  (concat default-year "-" raw-d2)
                                raw-d2)))
                   (parsed-d1 (leff-time-parse-date
                               (replace-regexp-in-string "[/.]" "-" full-d1) t))
                   (parsed-d2 (when full-d2
                                (leff-time-parse-date
                                 (replace-regexp-in-string "[/.]" "-" full-d2) t))))
              (when (and parsed-d1 (leff-time-valid-date-p parsed-d1))
                (let* ((split (leff-hledger--split-comment-outside-quotes rest))
                       (head (string-trim (car split)))
                       (comment (cdr split))
                       (tags (leff-hledger--extract-tags-from-comment comment))
                       (status nil)
                       (code nil))
                  (when (string-match "\\`\\([*!]\\)\\(?:[ \t]+\\(.*\\)\\|\\'\\)" head)
                    (setq status (if (string= (match-string 1 head) "*")
                                     'cleared
                                   'pending)
                          head (string-trim (or (match-string 2 head) ""))))
                  (when (string-match "\\`(\\([^)]*\\))\\(?:[ \t]+\\(.*\\)\\|\\'\\)" head)
                    (setq code (string-trim (match-string 1 head))
                          head (string-trim (or (match-string 2 head) ""))))
                  (setq current-tx
                        (list :date (leff-time-format-date parsed-d1)
                              :date2 (when (and parsed-d2 (leff-time-valid-date-p parsed-d2))
                                       (leff-time-format-date parsed-d2))
                              :status status
                              :code (unless (and code (string-empty-p code)) code)
                              :description head
                              :comment comment
                              :tags tags
                              :postings nil))))))
           (t
            ;; Skip other directives (commodity, D, include, periodic, auto)
            (unless (string-match-p "\\`[ \t]+" line)
              (finish-tx))))))
      (finish-tx))
    (list :transactions (nreverse transactions)
          :prices (nreverse prices)
          :accounts (nreverse declared-accounts))))

(defun leff-hledger--normalize-parsed-price (price)
  "Normalize a parsed price object PRICE to `(:date :commodity :amount :price-commodity)'."
  (let* ((raw-date (leff-hledger--get price :date))
         (comm (leff-hledger--get price :commodity))
         (amt-field (leff-hledger--get price :price-amount :amount :price :rate))
         (pcomm (leff-hledger--get price :price-commodity :target-commodity :currency)))
    (when (and raw-date comm amt-field)
      (let* ((date-iso (leff-hledger--normalize-date-iso raw-date))
             (norm-amt (if (and pcomm (or (leff-math-number-p amt-field)
                                          (integerp amt-field)
                                          (stringp amt-field)))
                           (list :quantity (leff-hledger--parse-calc-number amt-field)
                                 :commodity pcomm)
                         (leff-hledger--normalize-amount amt-field)))
             (qty (plist-get norm-amt :quantity))
             (final-pcomm (or pcomm (plist-get norm-amt :commodity))))
        (when (and qty final-pcomm (not (string-empty-p final-pcomm)))
          (list :date date-iso
                :commodity (string-trim comm)
                :amount qty
                :price-commodity (string-trim final-pcomm)))))))

(defun leff-hledger--parse-journal-text (text)
  "Parse hledger journal TEXT using `leff-hledger-parser' when available.
Falls back to the built-in canonical parser when `leff-hledger-parser' is
not loaded.  Returns `(:transactions TXS :prices PRICES :accounts ACCOUNTS)'."
  (let ((parsed-ext nil))
    (when (or (fboundp 'leff-hledger-parse-string)
              (fboundp 'leff-hledger-parse))
      (setq parsed-ext
            (condition-case nil
                (let* ((raw (if (fboundp 'leff-hledger-parse-string)
                                (leff-hledger-parse-string text)
                              (leff-hledger-parse text)))
                       (evaled (cond
                                ((and raw (fboundp 'leff-hledger-evaluate))
                                 (or (condition-case nil
                                         (leff-hledger-evaluate raw)
                                       (error nil))
                                     raw))
                                ((and raw (fboundp 'leff-hledger-normalize))
                                 (or (condition-case nil
                                         (leff-hledger-normalize raw)
                                       (error nil))
                                     raw))
                                (t raw))))
                  evaled)
              (error nil))))
    (if (and parsed-ext
             (or (recordp parsed-ext) (leff-hledger--plist-p parsed-ext)))
        (let* ((txs (leff-hledger--get parsed-ext :transactions :txs))
               (raw-prices (leff-hledger--get parsed-ext :prices))
               (accs (leff-hledger--get parsed-ext :accounts))
               (norm-prices nil))
          (dolist (p raw-prices)
            (let ((np (leff-hledger--normalize-parsed-price p)))
              (when np (push np norm-prices))))
          (list :transactions (or txs nil)
                :prices (nreverse norm-prices)
                :accounts (or accs nil)))
      (leff-hledger--builtin-parse-journal text))))

;;; Transaction Balancing & Posting Resolution

(defun leff-hledger--posting-balance-group (posting)
  "Return the balance group symbol for POSTING: `real', `balanced', or `unbalanced'."
  (let ((virt (leff-hledger--get posting :virtual :virtual-type :type)))
    (cond
     ((memq virt '(balanced balanced-virtual brackets)) 'balanced)
     ((or (memq virt '(unbalanced virtual parens)) (eq virt t)) 'unbalanced)
     (t 'real))))

(defun leff-hledger--posting-cost-contribution (norm-amt cost)
  "Return `(COMMODITY . CALC-QTY)' representing a posting's balance contribution.
When COST (`@' or `@@') is present, converts NORM-AMT to its cost basis."
  (let ((qty (plist-get norm-amt :quantity))
        (comm (plist-get norm-amt :commodity)))
    (if (null cost)
        (cons comm qty)
      (let* ((type (leff-hledger--get cost :type :kind))
             (total-p (or (leff-hledger--get cost :total-p :total)
                          (memq type '(total @@))
                          (equal type "@@")))
             (cost-amt (leff-hledger--normalize-amount
                        (or (leff-hledger--get cost :amount :price :value) cost)))
             (c-qty (plist-get cost-amt :quantity))
             (c-comm (plist-get cost-amt :commodity)))
        (if total-p
            (let ((abs-c (leff-hledger--parse-calc-number (leff-math-abs c-qty))))
              (cons c-comm (if (leff-math-neg-p qty)
                               (leff-math-neg abs-c)
                             abs-c)))
          (cons c-comm (leff-math-mul qty c-qty)))))))

(defun leff-hledger--add-commodity-sum (alist commodity qty)
  "Return ALIST with QTY added to COMMODITY via `leff-math-add'."
  (let ((cell (assoc commodity alist)))
    (if cell
        (progn
          (setcdr cell (leff-math-add (cdr cell) qty))
          alist)
      (cons (cons commodity qty) alist))))

(defun leff-hledger--resolve-group-postings (group-postings strict-p)
  "Resolve amounts for GROUP-POSTINGS (real or balanced-virtual).
Returns a list of `(ACCOUNT COMMODITY CALC-QTY)' tuples.
When STRICT-P is non-nil, signals `leff-hledger-validation-error' if the
group has multiple elided postings or fails to balance."
  (let ((elided nil)
        (explicit-effects nil)
        (balance-sums nil)
        (commodities-seen nil))
    (dolist (p group-postings)
      (let ((acc (leff-hledger--get p :account))
            (norm-amt (leff-hledger--posting-amount p))
            (cost-raw (leff-hledger--posting-cost p)))
        (unless (and (stringp acc) (not (string-empty-p (string-trim acc))))
          (signal 'leff-hledger-validation-error
                  (list (leff-t 'hledger-writer-missing-account))))
        (if (null norm-amt)
            (push (string-trim acc) elided)
          (let* ((qty (plist-get norm-amt :quantity))
                 (comm (plist-get norm-amt :commodity))
                 (contrib (leff-hledger--posting-cost-contribution norm-amt cost-raw)))
            (push (list (string-trim acc) comm qty) explicit-effects)
            (setq balance-sums (leff-hledger--add-commodity-sum
                                balance-sums (car contrib) (cdr contrib)))
            (unless (member (car contrib) commodities-seen)
              (push (car contrib) commodities-seen))))))
    (cond
     ((> (length elided) 1)
      (when strict-p
        (signal 'leff-hledger-validation-error
                (list (leff-t 'hledger-writer-multiple-inferred))))
      (nreverse explicit-effects))
     ((= (length elided) 1)
      (let ((elided-acc (car elided))
            (effects (nreverse explicit-effects)))
        (dolist (pair balance-sums)
          (unless (leff-math-zero-p (cdr pair))
            (setq effects (append effects
                                  (list (list elided-acc
                                              (car pair)
                                              (leff-math-neg (cdr pair))))))))
        effects))
     (t
      ;; All postings explicit: check balance when strict-p.
      ;; In hledger, exactly 2 commodities with opposite signs represent an
      ;; implicit currency conversion and are valid without explicit `@'.
      (when strict-p
        (let ((non-zero (cl-remove-if (lambda (pair) (leff-math-zero-p (cdr pair)))
                                      balance-sums)))
          (unless (or (null non-zero)
                      (and (= (length non-zero) 2)
                           (or (and (leff-math-pos-p (cdar non-zero))
                                    (leff-math-neg-p (cdadr non-zero)))
                               (and (leff-math-neg-p (cdar non-zero))
                                    (leff-math-pos-p (cdadr non-zero))))))
            (let ((bad (car non-zero)))
              (signal 'leff-hledger-validation-error
                      (list (leff-t 'hledger-writer-unbalanced-tx
                                    (car bad)
                                    (leff-hledger--format-quantity (cdr bad) nil))))))))
      (nreverse explicit-effects)))))

(defun leff-hledger--tx-effects (tx &optional strict-p real-only)
  "Resolve TX into a list of `(ACCOUNT COMMODITY CALC-QTY)' balance effects.
When STRICT-P is non-nil, validate date, postings, and balance constraints.
When REAL-ONLY is non-nil, omit virtual postings."
  (when strict-p
    (leff-hledger--normalize-date-iso (leff-hledger--get tx :date)))
  (let ((postings (leff-hledger--get tx :postings))
        (real-ps nil)
        (bal-virt-ps nil)
        (unbal-virt-ps nil))
    (unless (and (listp postings) postings)
      (if strict-p
          (signal 'leff-hledger-validation-error
                  (list (leff-t 'hledger-writer-no-postings)))
        (setq postings nil)))
    (dolist (p postings)
      (let ((grp (leff-hledger--posting-balance-group p)))
        (cond
         ((eq grp 'real) (push p real-ps))
         ((eq grp 'balanced) (push p bal-virt-ps))
         (t (push p unbal-virt-ps)))))
    (let ((effects (when real-ps
                     (leff-hledger--resolve-group-postings
                      (nreverse real-ps) strict-p))))
      (unless real-only
        (when bal-virt-ps
          (setq effects (append effects
                                (leff-hledger--resolve-group-postings
                                 (nreverse bal-virt-ps) strict-p))))
        (dolist (p (nreverse unbal-virt-ps))
          (let ((acc (leff-hledger--get p :account))
                (norm (leff-hledger--posting-amount p)))
            (when (and (stringp acc) norm)
              (setq effects (append effects
                                    (list (list (string-trim acc)
                                                (plist-get norm :commodity)
                                                (plist-get norm :quantity)))))))))
      effects)))

;;; Balance Map Operations (Exact `leff-math' Arithmetic)

(defun leff-hledger--balance-add-effect (bal-ht account commodity qty)
  "Add QTY of COMMODITY to ACCOUNT inside nested hash table BAL-HT."
  (unless (leff-math-zero-p qty)
    (let ((comm-ht (gethash account bal-ht)))
      (unless comm-ht
        (setq comm-ht (make-hash-table :test 'equal))
        (puthash account comm-ht bal-ht))
      (let* ((prev (gethash commodity comm-ht))
             (next (if prev (leff-math-add prev qty) qty)))
        (if (leff-math-zero-p next)
            (progn
              (remhash commodity comm-ht)
              (when (= (hash-table-count comm-ht) 0)
                (remhash account bal-ht)))
          (puthash commodity next comm-ht))))))

(defun leff-hledger--balance-alist-to-ht (bal-alist)
  "Convert balance alist `(ACCOUNT . ((COMMODITY . CALC-OR-STR) ...))' to hash table."
  (let ((ht (make-hash-table :test 'equal)))
    (dolist (acc-entry bal-alist)
      (let ((acc (car acc-entry)))
        (dolist (comm-entry (cdr acc-entry))
          (leff-hledger--balance-add-effect
           ht acc (car comm-entry)
           (leff-hledger--parse-calc-number (cdr comm-entry))))))
    ht))

(defun leff-hledger--balance-ht-to-alist (bal-ht &optional as-strings-p)
  "Convert balance hash table BAL-HT into a sorted alist.
When AS-STRINGS-P is non-nil, quantities are serialized as exact decimal
strings for storage in `.eld'; otherwise they are exact `leff-math' values."
  (let ((accounts (sort (hash-table-keys bal-ht) #'string<))
        (result nil))
    (dolist (acc accounts)
      (let* ((comm-ht (gethash acc bal-ht))
             (comms (sort (hash-table-keys comm-ht) #'string<))
             (comm-alist nil))
        (dolist (c comms)
          (let ((val (gethash c comm-ht)))
            (unless (leff-math-zero-p val)
              (push (cons c (if as-strings-p
                                (leff-hledger--format-quantity val nil)
                              val))
                    comm-alist))))
        (when comm-alist
          (push (cons acc (nreverse comm-alist)) result))))
    (nreverse result)))

(defun leff-hledger--merge-balance-alists (base-alist delta-alist &optional as-strings-p)
  "Return the exact sum of BASE-ALIST and DELTA-ALIST as a sorted alist."
  (let ((ht (leff-hledger--balance-alist-to-ht base-alist)))
    (dolist (acc-entry delta-alist)
      (let ((acc (car acc-entry)))
        (dolist (comm-entry (cdr acc-entry))
          (leff-hledger--balance-add-effect
           ht acc (car comm-entry)
           (leff-hledger--parse-calc-number (cdr comm-entry))))))
    (leff-hledger--balance-ht-to-alist ht as-strings-p)))

(defun leff-hledger--collect-tx-metadata (tx)
  "Collect `(ACCOUNTS . TAGS)' strings from transaction TX."
  (let ((accounts nil)
        (tags nil))
    (dolist (pair (leff-hledger--normalize-tags (leff-hledger--get tx :tags)))
      (unless (member (car pair) tags)
        (push (car pair) tags)))
    (dolist (pair (leff-hledger--extract-tags-from-comment
                   (leff-hledger--get tx :comment)))
      (unless (member (car pair) tags)
        (push (car pair) tags)))
    (dolist (p (leff-hledger--get tx :postings))
      (let ((acc (leff-hledger--get p :account)))
        (when (and (stringp acc) (not (string-empty-p (string-trim acc))))
          (let ((clean (string-trim acc)))
            (unless (member clean accounts)
              (push clean accounts)))))
      (dolist (pair (leff-hledger--normalize-tags (leff-hledger--get p :tags)))
        (unless (member (car pair) tags)
          (push (car pair) tags)))
      (dolist (pair (leff-hledger--extract-tags-from-comment
                     (leff-hledger--get p :comment)))
        (unless (member (car pair) tags)
          (push (car pair) tags))))
    (cons accounts tags)))

(defun leff-hledger--compute-month-summary (month-key)
  "Read and parse MONTH-KEY from vault and compute its delta and metadata.
Returns a plist `(:delta :accounts :tags :tx-count)' with decimal strings."
  (let* ((path (leff-hledger-month-path month-key))
         (text (if (leff-vault-exists-p path)
                   (leff-vault-read-string path)
                 ""))
         (parsed (leff-hledger--parse-journal-text text))
         (txs (plist-get parsed :transactions))
         (decl-accounts (plist-get parsed :accounts))
         (bal-ht (make-hash-table :test 'equal))
         (acc-ht (make-hash-table :test 'equal))
         (tag-ht (make-hash-table :test 'equal)))
    (dolist (a decl-accounts)
      (when (and (stringp a) (not (string-empty-p (string-trim a))))
        (puthash (string-trim a) t acc-ht)))
    (dolist (tx txs)
      (dolist (eff (leff-hledger--tx-effects tx nil nil))
        (leff-hledger--balance-add-effect
         bal-ht (nth 0 eff) (nth 1 eff) (nth 2 eff)))
      (let ((meta (leff-hledger--collect-tx-metadata tx)))
        (dolist (a (car meta))
          (puthash a t acc-ht))
        (dolist (tg (cdr meta))
          (puthash tg t tag-ht))))
    (list :delta (leff-hledger--balance-ht-to-alist bal-ht t)
          :accounts (sort (hash-table-keys acc-ht) #'string<)
          :tags (sort (hash-table-keys tag-ht) #'string<)
          :tx-count (length txs))))

;;; Closing Balances Cache (`ledger/balances.eld')

(defun leff-hledger--read-cache-raw ()
  "Read and validate `ledger/balances.eld' from vault, or return nil."
  (when (leff-vault-exists-p leff-hledger-balances-path)
    (condition-case nil
        (let* ((content (leff-vault-read-string leff-hledger-balances-path))
               (data (car (read-from-string content))))
          (when (and (leff-hledger--plist-p data)
                     (eql (plist-get data :version) leff-hledger-cache-version)
                     (listp (plist-get data :months)))
            data))
      (error nil))))

(defun leff-hledger--write-cache (cache)
  "Serialize and store CACHE in `ledger/balances.eld' via `leff-vault'."
  (let ((print-length nil)
        (print-level nil))
    (leff-vault-write-string
     leff-hledger-balances-path
     (concat (prin1-to-string cache) "\n")))
  cache)

(defun leff-hledger-rebuild-cache (&optional from-month force-reparse-p)
  "Recalculate and persist `ledger/balances.eld' from FROM-MONTH forward.
Months strictly earlier than FROM-MONTH are preserved from the existing
cache when valid.  For months on or after FROM-MONTH:
- FROM-MONTH itself is always re-parsed from its vault journal file.
- Subsequent months reuse their cached `:delta' unless FORCE-REPARSE-P is
  non-nil or they are absent from the cache.
Returns the updated cache plist."
  (let* ((disk-months (leff-hledger-list-months))
         (existing (unless (and (null from-month) force-reparse-p)
                     (leff-hledger--read-cache-raw)))
         (old-map (make-hash-table :test 'equal))
         (new-entries nil)
         (running-closing nil))
    (when existing
      (dolist (entry (plist-get existing :months))
        (when (and (consp entry) (stringp (car entry)))
          (puthash (car entry) (cdr entry) old-map))))
    (dolist (mk disk-months)
      (let* ((old-entry (gethash mk old-map))
             (before-from-p (and from-month (string< mk from-month)))
             (reuse-closing-p (and before-from-p old-entry))
             (reuse-delta-p (and (not reuse-closing-p)
                                 (not force-reparse-p)
                                 old-entry
                                 (not (and from-month (string= mk from-month))))))
        (cond
         (reuse-closing-p
          (setq running-closing (plist-get old-entry :closing))
          (push (cons mk old-entry) new-entries))
         (reuse-delta-p
          (let* ((delta (plist-get old-entry :delta))
                 (closing (leff-hledger--merge-balance-alists
                           running-closing delta t))
                 (updated (list :delta delta
                                :closing closing
                                :accounts (plist-get old-entry :accounts)
                                :tags (plist-get old-entry :tags)
                                :tx-count (plist-get old-entry :tx-count))))
            (setq running-closing closing)
            (push (cons mk updated) new-entries)))
         (t
          (let* ((summary (leff-hledger--compute-month-summary mk))
                 (delta (plist-get summary :delta))
                 (closing (leff-hledger--merge-balance-alists
                           running-closing delta t))
                 (updated (list :delta delta
                                :closing closing
                                :accounts (plist-get summary :accounts)
                                :tags (plist-get summary :tags)
                                :tx-count (plist-get summary :tx-count))))
            (setq running-closing closing)
            (push (cons mk updated) new-entries))))))
    (let ((cache (list :version leff-hledger-cache-version
                       :months (nreverse new-entries))))
      (leff-hledger--write-cache cache))))

(defun leff-hledger-invalidate-cache (&optional from-month)
  "Invalidate and rebuild balance cache starting at FROM-MONTH.
When FROM-MONTH is nil, forces a complete rebuild of all months."
  (leff-hledger-rebuild-cache from-month (null from-month)))

(defun leff-hledger--ensure-cache ()
  "Return a synchronized balance cache, rebuilding missing/stale months if needed."
  (let* ((disk-months (leff-hledger-list-months))
         (cache (leff-hledger--read-cache-raw))
         (cached-months (when cache (mapcar #'car (plist-get cache :months)))))
    (cond
     ((and cache (equal disk-months cached-months))
      cache)
     ((null disk-months)
      (if cache
          (leff-hledger--write-cache
           (list :version leff-hledger-cache-version :months nil))
        (list :version leff-hledger-cache-version :months nil)))
     ((null cache)
      (leff-hledger-rebuild-cache nil t))
     (t
      ;; Find earliest month where disk and cache diverge
      (let ((a disk-months)
            (b cached-months)
            (first-diff nil))
        (while (and (or a b) (not first-diff))
          (cond
           ((and a b (string= (car a) (car b)))
            (setq a (cdr a) b (cdr b)))
           ((and a b)
            (setq first-diff (if (string< (car a) (car b)) (car a) (car b))))
           (a (setq first-diff (car a)))
           (t (setq first-diff (car b)))))
        (leff-hledger-rebuild-cache first-diff nil))))))

(defun leff-hledger--closing-before-month (cache target-month)
  "Return closing balances alist (as exact `leff-math' numbers) before TARGET-MONTH."
  (let ((latest nil))
    (dolist (entry (plist-get cache :months))
      (when (string< (car entry) target-month)
        (setq latest (plist-get (cdr entry) :closing))))
    (leff-hledger--balance-ht-to-alist
     (leff-hledger--balance-alist-to-ht latest)
     nil)))

;;; Appending Transactions

(defun leff-hledger--append-block-to-journal (existing block month-key)
  "Append formatted hledger BLOCK to EXISTING content for MONTH-KEY."
  (let ((clean-block (concat (string-trim-right block) "\n")))
    (if (or (null existing) (string-empty-p (string-trim existing)))
        (concat (leff-t 'hledger-writer-month-header month-key)
                "\n\n"
                clean-block)
      (concat (string-trim-right existing) "\n\n" clean-block))))

(defun leff-hledger-append-tx (tx)
  "Validate, format, and append transaction TX to its monthly vault journal.
Determines the target file `ledger/YYYY-MM.journal' from TX's date, writes
through `leff-vault', invalidates and recalculates `ledger/balances.eld'
from that month forward, and publishes `:tx-added' on `leff-bus'.
Returns TX."
  (leff-hledger--tx-effects tx t nil)
  (let* ((date-iso (leff-hledger--normalize-date-iso
                    (leff-hledger--get tx :date)))
         (month-key (leff-hledger--date-to-month date-iso))
         (path (leff-hledger-month-path month-key))
         (formatted (leff-hledger-format-tx tx))
         (existing (when (leff-vault-exists-p path)
                     (leff-vault-read-string path)))
         (updated (leff-hledger--append-block-to-journal
                   existing formatted month-key)))
    (leff-vault-write-string path updated)
    (leff-hledger-rebuild-cache month-key nil)
    (leff-bus-publish :tx-added tx)
    tx))

;;; Loading Periods & Calculating Balances

(defun leff-hledger--resolve-period-bounds (period &optional ref-date)
  "Resolve PERIOD and optional REF-DATE into `(START-ISO . END-ISO)'.
PERIOD may be a symbol supported by `leff-time-period-bounds' (such as
`day', `week', `month', `quarter', `year') or a cons `(START . END)'."
  (cond
   ((and (consp period) (not (listp (cdr period))))
    (let ((s (leff-hledger--normalize-date-iso (car period)))
          (e (leff-hledger--normalize-date-iso (cdr period))))
      (when (string< e s)
        (signal 'leff-hledger-writer-error
                (list (leff-t 'hledger-writer-inverted-period e s))))
      (cons s e)))
   ((and (symbolp period) (not (memq period '(nil t))))
    (let ((bounds (condition-case nil
                      (leff-time-period-bounds period ref-date)
                    (error nil))))
      (unless (consp bounds)
        (signal 'leff-hledger-writer-error
                (list (leff-t 'hledger-writer-invalid-period period))))
      (let ((s (leff-hledger--normalize-date-iso (car bounds)))
            (e (leff-hledger--normalize-date-iso (cdr bounds))))
        (cons s e))))
   (t
    (signal 'leff-hledger-writer-error
            (list (leff-t 'hledger-writer-invalid-period period))))))

(defun leff-hledger--months-between-iso (start-iso end-iso)
  "Return a chronologically sorted list of \"YYYY-MM\" strings for [START-ISO, END-ISO]."
  (let* ((d1 (leff-time-parse-date start-iso))
         (d2 (leff-time-parse-date end-iso))
         (raw-months (condition-case nil
                         (leff-time-months-in-range d1 d2)
                       (error nil))))
    (if (and (listp raw-months) raw-months)
        (sort (cl-delete-duplicates
               (mapcar #'leff-hledger--normalize-month-key raw-months)
               :test #'string=)
              #'string<)
      ;; Fallback pure arithmetic month walk
      (let* ((p1 (leff-hledger--month-parts (leff-hledger--date-to-month start-iso)))
             (p2 (leff-hledger--month-parts (leff-hledger--date-to-month end-iso)))
             (y (car p1))
             (m (cdr p1))
             (ey (car p2))
             (em (cdr p2))
             (acc nil))
        (while (or (< y ey) (and (= y ey) (<= m em)))
          (push (format "%04d-%02d" y m) acc)
          (setq m (1+ m))
          (when (> m 12)
            (setq m 1 y (1+ y))))
        (nreverse acc)))))

(defun leff-hledger--tx-date-iso (tx)
  "Return normalized ISO date string for transaction TX."
  (leff-hledger--normalize-date-iso (leff-hledger--get tx :date)))

(defun leff-hledger--sort-txs-by-date (txs)
  "Return a copy of TXS stably sorted in ascending chronological order."
  (let ((indexed nil)
        (idx 0))
    (dolist (tx txs)
      (push (list (leff-hledger--tx-date-iso tx) idx tx) indexed)
      (setq idx (1+ idx)))
    (mapcar #'cl-third
            (sort indexed
                  (lambda (a b)
                    (if (string= (car a) (car b))
                        (< (cadr a) (cadr b))
                      (string< (car a) (car b))))))))

(defun leff-hledger-load-period (period &optional ref-date)
  "Load journal data for PERIOD (relative to optional REF-DATE) via `leff-vault'.
PERIOD may be `week', `month', `quarter', `year', `day', or a cons
`(START . END)' of dates.  Only monthly journal files intersecting the
requested interval are read from `leff-vault'; earlier history is obtained
from the closing balances cache (`ledger/balances.eld').

Returns a plist:
  `:period'           - original PERIOD argument
  `:start'            - inclusive start date \"YYYY-MM-DD\"
  `:end'              - inclusive end date \"YYYY-MM-DD\"
  `:months'           - list of \"YYYY-MM\" keys covered by the interval
  `:opening-balances' - exact `leff-math' balances strictly before `:start'
  `:period-changes'   - exact `leff-math' net changes within [:start, :end]
  `:closing-balances' - exact `leff-math' balances as of `:end'
  `:transactions'     - chronologically sorted transactions in [:start, :end]."
  (let* ((bounds (leff-hledger--resolve-period-bounds period ref-date))
         (start-iso (car bounds))
         (end-iso (cdr bounds))
         (start-month (leff-hledger--date-to-month start-iso))
         (months (leff-hledger--months-between-iso start-iso end-iso))
         (cache (leff-hledger--ensure-cache))
         (opening-ht (leff-hledger--balance-alist-to-ht
                      (leff-hledger--closing-before-month cache start-month)))
         (changes-ht (make-hash-table :test 'equal))
         (period-txs nil))
    (dolist (mk months)
      (let ((path (leff-hledger-month-path mk)))
        (when (leff-vault-exists-p path)
          (let* ((text (leff-vault-read-string path))
                 (parsed (leff-hledger--parse-journal-text text))
                 (txs (plist-get parsed :transactions)))
            (dolist (tx txs)
              (let ((tx-date (leff-hledger--tx-date-iso tx)))
                (cond
                 ;; Earlier part of the opening month contributes to opening balances
                 ((string< tx-date start-iso)
                  (dolist (eff (leff-hledger--tx-effects tx nil nil))
                    (leff-hledger--balance-add-effect
                     opening-ht (nth 0 eff) (nth 1 eff) (nth 2 eff))))
                 ;; Within [start-iso, end-iso]
                 ((not (string< end-iso tx-date))
                  (push tx period-txs)
                  (dolist (eff (leff-hledger--tx-effects tx nil nil))
                    (leff-hledger--balance-add-effect
                     changes-ht (nth 0 eff) (nth 1 eff) (nth 2 eff)))))))))))
    (let* ((opening-alist (leff-hledger--balance-ht-to-alist opening-ht nil))
           (changes-alist (leff-hledger--balance-ht-to-alist changes-ht nil))
           (closing-alist (leff-hledger--merge-balance-alists
                           opening-alist changes-alist nil)))
      (list :period period
            :start start-iso
            :end end-iso
            :months months
            :opening-balances opening-alist
            :period-changes changes-alist
            :closing-balances closing-alist
            :transactions (leff-hledger--sort-txs-by-date (nreverse period-txs))))))

(defun leff-hledger-balances-as-of (date &optional real-only)
  "Compute account balances by commodity up to and including DATE.
Uses `ledger/balances.eld' to avoid scanning earlier months; reads at most
the single monthly file containing DATE (or none at all when DATE is at or
past the end of a cached month and REAL-ONLY is nil).

Returns a sorted alist of `(ACCOUNT . ((COMMODITY . CALC-NUMBER) ...))'
with exact `leff-math' numbers and zero balances omitted."
  (let* ((date-iso (leff-hledger--normalize-date-iso date))
         (target-month (leff-hledger--date-to-month date-iso))
         (parts (leff-hledger--date-parts date-iso))
         (year (nth 0 parts))
         (month (nth 1 parts))
         (day (nth 2 parts))
         (end-of-month-p (>= day (leff-time-days-in-month year month))))
    (if real-only
        ;; Real-only mode filters out virtual postings across months <= target-month
        (let ((bal-ht (make-hash-table :test 'equal)))
          (dolist (mk (leff-hledger-list-months))
            (unless (string< target-month mk)
              (let* ((path (leff-hledger-month-path mk))
                     (text (leff-vault-read-string path))
                     (parsed (leff-hledger--parse-journal-text text)))
                (dolist (tx (plist-get parsed :transactions))
                  (let ((tx-date (leff-hledger--tx-date-iso tx)))
                    (unless (string< date-iso tx-date)
                      (dolist (eff (leff-hledger--tx-effects tx nil t))
                        (leff-hledger--balance-add-effect
                         bal-ht (nth 0 eff) (nth 1 eff) (nth 2 eff)))))))))
          (leff-hledger--balance-ht-to-alist bal-ht nil))
      (let* ((cache (leff-hledger--ensure-cache))
             (month-entry (assoc target-month (plist-get cache :months))))
        (cond
         ;; Exact month closing hit without reading any .journal file
         ((and end-of-month-p month-entry)
          (leff-hledger--balance-ht-to-alist
           (leff-hledger--balance-alist-to-ht
            (plist-get (cdr month-entry) :closing))
           nil))
         ;; Target month has no file in vault: previous closing is exact
         ((null month-entry)
          (leff-hledger--closing-before-month cache target-month))
         ;; Mid-month date: previous closing + partial parse of target month only
         (t
          (let* ((bal-ht (leff-hledger--balance-alist-to-ht
                          (leff-hledger--closing-before-month cache target-month)))
                 (path (leff-hledger-month-path target-month))
                 (text (if (leff-vault-exists-p path)
                           (leff-vault-read-string path)
                         ""))
                 (parsed (leff-hledger--parse-journal-text text)))
            (dolist (tx (plist-get parsed :transactions))
              (let ((tx-date (leff-hledger--tx-date-iso tx)))
                (unless (string< date-iso tx-date)
                  (dolist (eff (leff-hledger--tx-effects tx nil nil))
                    (leff-hledger--balance-add-effect
                     bal-ht (nth 0 eff) (nth 1 eff) (nth 2 eff))))))
            (leff-hledger--balance-ht-to-alist bal-ht nil))))))))

;;; Market Prices (`ledger/prices.journal' — P Directives)

(defun leff-hledger--format-price-directive (date-iso commodity calc-amount price-commodity)
  "Format a single hledger `P' price directive line."
  (format "P %s %s %s %s"
          date-iso
          (leff-hledger--format-commodity commodity)
          (leff-hledger--format-quantity calc-amount nil)
          (leff-hledger--format-commodity price-commodity)))

(defun leff-hledger--read-prices ()
  "Read all `P' price records from `ledger/prices.journal' via `leff-vault'."
  (if (not (leff-vault-exists-p leff-hledger-prices-path))
      nil
    (let* ((text (leff-vault-read-string leff-hledger-prices-path))
           (parsed (leff-hledger--parse-journal-text text))
           (prices (plist-get parsed :prices)))
      (if prices
          prices
        ;; Ensure P lines are parsed even if an external parser omitted them
        (plist-get (leff-hledger--builtin-parse-journal text) :prices)))))

(defun leff-hledger--write-prices (prices)
  "Sort and write PRICES list to `ledger/prices.journal' via `leff-vault'."
  (let* ((sorted (sort (copy-sequence prices)
                       (lambda (a b)
                         (let ((da (plist-get a :date))
                               (db (plist-get b :date)))
                           (if (not (string= da db))
                               (string< da db)
                             (let ((ca (plist-get a :commodity))
                                   (cb (plist-get b :commodity)))
                               (if (not (string= ca cb))
                                   (string< ca cb)
                                 (string< (plist-get a :price-commodity)
                                          (plist-get b :price-commodity)))))))))
         (lines (list (leff-t 'hledger-writer-prices-header) "")))
    (dolist (p sorted)
      (push (leff-hledger--format-price-directive
             (plist-get p :date)
             (plist-get p :commodity)
             (plist-get p :amount)
             (plist-get p :price-commodity))
            lines))
    (leff-vault-write-string
     leff-hledger-prices-path
     (concat (mapconcat #'identity (nreverse lines) "\n") "\n"))))

(defun leff-hledger--merge-price-record (existing new-record)
  "Insert or update NEW-RECORD in EXISTING prices list.
Replaces any existing entry with the same date, commodity, and price-commodity."
  (let ((d (plist-get new-record :date))
        (c (plist-get new-record :commodity))
        (pc (plist-get new-record :price-commodity))
        (replaced nil)
        (out nil))
    (dolist (entry existing)
      (if (and (string= (plist-get entry :date) d)
               (string= (plist-get entry :commodity) c)
               (string= (plist-get entry :price-commodity) pc))
          (progn
            (push new-record out)
            (setq replaced t))
        (push entry out)))
    (unless replaced
      (push new-record out))
    (nreverse out)))

(defun leff-hledger-record-price (date commodity amount price-commodity)
  "Record a market price `P' directive in `ledger/prices.journal' via `leff-vault'.
DATE is normalized to ISO format; COMMODITY and PRICE-COMMODITY are
non-empty commodity strings; AMOUNT is parsed via `leff-math-parse'.
If a price for the same DATE, COMMODITY, and PRICE-COMMODITY already exists,
it is updated in place.  Returns the recorded price plist."
  (unless (and (stringp commodity) (not (string-empty-p (string-trim commodity))))
    (signal 'leff-hledger-validation-error
            (list (leff-t 'hledger-writer-invalid-commodity commodity))))
  (unless (and (stringp price-commodity)
               (not (string-empty-p (string-trim price-commodity))))
    (signal 'leff-hledger-validation-error
            (list (leff-t 'hledger-writer-invalid-commodity price-commodity))))
  (let* ((date-iso (leff-hledger--normalize-date-iso date))
         (calc-amt (leff-hledger--parse-calc-number amount))
         (clean-comm (string-trim commodity))
         (clean-pcomm (string-trim price-commodity))
         (record (list :date date-iso
                       :commodity clean-comm
                       :amount calc-amt
                       :price-commodity clean-pcomm))
         (existing (leff-hledger--read-prices))
         (updated (leff-hledger--merge-price-record existing record)))
    (leff-hledger--write-prices updated)
    record))

(defun leff-hledger-list-prices (&optional commodity target-currency)
  "Return historical price records from `ledger/prices.journal'.
Optionally filter by COMMODITY and/or TARGET-CURRENCY."
  (let ((prices (leff-hledger--read-prices))
        (c-filter (when (and (stringp commodity) (not (string-empty-p commodity)))
                    (string-trim commodity)))
        (t-filter (when (and (stringp target-currency)
                             (not (string-empty-p target-currency)))
                    (string-trim target-currency)))
        (out nil))
    (dolist (p prices)
      (when (and (or (null c-filter) (string= (plist-get p :commodity) c-filter))
                 (or (null t-filter) (string= (plist-get p :price-commodity) t-filter)))
        (push p out)))
    (nreverse out)))

(defun leff-hledger-latest-price (commodity &optional target-currency)
  "Return the latest recorded market price for COMMODITY from `ledger/prices.journal'.
When TARGET-CURRENCY is non-nil, restrict to quotes denominated in
TARGET-CURRENCY (falling back to the exact reciprocal of an inverse quote
when no direct quote is recorded).  Returns a plist with `:date',
`:commodity', `:amount' (exact `leff-math' number), and `:price-commodity',
or nil if no matching quote exists."
  (unless (and (stringp commodity) (not (string-empty-p (string-trim commodity))))
    (signal 'leff-hledger-validation-error
            (list (leff-t 'hledger-writer-invalid-commodity commodity))))
  (let ((clean-comm (string-trim commodity))
        (clean-target (when (and (stringp target-currency)
                                 (not (string-empty-p (string-trim target-currency))))
                        (string-trim target-currency))))
    (if (and clean-target (string= clean-comm clean-target))
        (list :date (leff-time-today-iso)
              :commodity clean-comm
              :amount (leff-math-parse "1")
              :price-commodity clean-target)
      (let ((prices (leff-hledger--read-prices))
            (best-direct nil)
            (best-inverse nil))
        (dolist (p prices)
          (let ((pc (plist-get p :commodity))
                (pp (plist-get p :price-commodity))
                (pd (plist-get p :date)))
            (cond
             ((and (string= pc clean-comm)
                   (or (null clean-target) (string= pp clean-target)))
              (when (or (null best-direct)
                        (not (string< pd (plist-get best-direct :date))))
                (setq best-direct p)))
             ((and clean-target
                   (string= pc clean-target)
                   (string= pp clean-comm)
                   (not (leff-math-zero-p (plist-get p :amount))))
              (when (or (null best-inverse)
                        (not (string< pd (plist-get best-inverse :date))))
                (setq best-inverse p))))))
        (cond
         (best-direct best-direct)
         (best-inverse
          (list :date (plist-get best-inverse :date)
                :commodity clean-comm
                :amount (leff-math-div (leff-math-parse "1")
                                       (plist-get best-inverse :amount))
                :price-commodity clean-target
                :inverted t))
         (t nil))))))

;;; Autocomplete Lists (Accounts & Tags)

(defun leff-hledger-list-accounts ()
  "Return a sorted, deduplicated list of all known account names for forms."
  (let ((cache (leff-hledger--ensure-cache))
        (acc-ht (make-hash-table :test 'equal)))
    (dolist (entry (plist-get cache :months))
      (dolist (acc (plist-get (cdr entry) :accounts))
        (when (and (stringp acc) (not (string-empty-p acc)))
          (puthash acc t acc-ht))))
    (sort (hash-table-keys acc-ht) #'string<)))

(defun leff-hledger-list-tags ()
  "Return a sorted, deduplicated list of all known tag names for forms."
  (let ((cache (leff-hledger--ensure-cache))
        (tag-ht (make-hash-table :test 'equal)))
    (dolist (entry (plist-get cache :months))
      (dolist (tg (plist-get (cdr entry) :tags))
        (when (and (stringp tg) (not (string-empty-p tg)))
          (puthash tg t tag-ht))))
    (sort (hash-table-keys tag-ht) #'string<)))

;;; Importing Arbitrary Hledger Journals

(cl-defun leff-hledger-import-journal (text &optional (split-by-month-p t))
  "Import arbitrary hledger journal TEXT into `leff-vault'.
Parses transactions (expanding aliases when present) and `P' price
directives.

When SPLIT-BY-MONTH-P is non-nil (the default when omitted), transactions
are grouped by month and appended to `ledger/YYYY-MM.journal' files,
`ledger/balances.eld' is recalculated from the earliest affected month
forward, and `:tx-added' is published on `leff-bus' for each imported
transaction.

When SPLIT-BY-MONTH-P is explicitly nil, formatted transactions are stored
together in `leff-hledger-imported-path' without splitting across monthly
files.  Market prices (`P') are always imported into `ledger/prices.journal'.

Returns a summary plist with `:transactions-count', `:prices-count',
`:months', `:files', and `:split-p'."
  (let* ((parsed (leff-hledger--parse-journal-text (or text "")))
         (txs (plist-get parsed :transactions))
         (prices (plist-get parsed :prices))
         (written-files nil)
         (affected-months nil))
    ;; Import market prices in a single vault write when present
    (when prices
      (let ((existing-prices (leff-hledger--read-prices)))
        (dolist (p prices)
          (setq existing-prices
                (leff-hledger--merge-price-record existing-prices p)))
        (leff-hledger--write-prices existing-prices)
        (push leff-hledger-prices-path written-files)))
    (if split-by-month-p
        (let ((by-month (make-hash-table :test 'equal)))
          (dolist (tx txs)
            (let* ((date-iso (leff-hledger--tx-date-iso tx))
                   (mk (leff-hledger--date-to-month date-iso)))
              (puthash mk (cons tx (gethash mk by-month)) by-month)))
          (setq affected-months (sort (hash-table-keys by-month) #'string<))
          (dolist (mk affected-months)
            (let* ((month-txs (leff-hledger--sort-txs-by-date
                               (nreverse (gethash mk by-month))))
                   (blocks (mapcar #'leff-hledger-format-tx month-txs))
                   (combined (mapconcat #'string-trim-right blocks "\n\n"))
                   (path (leff-hledger-month-path mk))
                   (existing (when (leff-vault-exists-p path)
                               (leff-vault-read-string path)))
                   (updated (leff-hledger--append-block-to-journal
                             existing combined mk)))
              (leff-vault-write-string path updated)
              (push path written-files)))
          (when affected-months
            ;; Force re-parse from earliest imported month since multiple months may change
            (leff-hledger-rebuild-cache (car affected-months) t)
            (dolist (tx txs)
              (leff-bus-publish :tx-added tx))))
      ;; Single-file import mode (explicitly split-by-month-p = nil)
      (when txs
        (let* ((sorted-txs (leff-hledger--sort-txs-by-date txs))
               (blocks (mapcar #'leff-hledger-format-tx sorted-txs))
               (combined (concat (mapconcat #'string-trim-right blocks "\n\n") "\n"))
               (existing (when (leff-vault-exists-p leff-hledger-imported-path)
                           (leff-vault-read-string leff-hledger-imported-path)))
               (updated (if (or (null existing)
                                (string-empty-p (string-trim existing)))
                            (concat (leff-t 'hledger-writer-imported-header)
                                    "\n\n"
                                    combined)
                          (concat (string-trim-right existing) "\n\n" combined))))
          (leff-vault-write-string leff-hledger-imported-path updated)
          (push leff-hledger-imported-path written-files))))
    (list :transactions-count (length txs)
          :prices-count (length prices)
          :months affected-months
          :files (nreverse written-files)
          :split-p (not (null split-by-month-p)))))

(provide 'leff-hledger-writer)

;;; leff-hledger-writer.el ends here
