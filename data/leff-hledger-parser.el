;;; leff-hledger-parser.el --- Full hledger journal parser and evaluator for LEFF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 LEFF Contributors
;;
;; This file is part of LEFF.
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

;; Complete Plain Text Accounting (`hledger') parser and normalizer for LEFF.
;;
;; Implements a two-stage pipeline:
;;
;; 1. Parsing (`leff-hledger-parse-string'):
;;    Parses any valid `.journal' string into structured `cl-defstruct'
;;    records (`leff-journal', `leff-tx', `leff-posting', `leff-price')
;;    without performing direct file I/O.  Supports:
;;    - Regular transactions with primary and secondary dates
;;      (`YYYY-MM-DD=YYYY-MM-DD', `-', `/', `.' separators, and yearless
;;      dates under `Y'/`year' directives), statuses (`*' and `!'),
;;      codes (`(CODE)'), descriptions, multi-line `;' comments,
;;      key:value tags, and posting-level `; date:...' / `[date]'.
;;    - Amounts with prefix or suffix commodities (including quoted
;;      commodities such as `"US Dollar"'), thousands separators,
;;      `decimal-mark', and `commodity' format declarations.  All numeric
;;      quantities are exact Calc values via `leff-math' (never floats).
;;    - Unit prices (`@'), total prices (`@@'), lot prices (`{}', `{{}}',
;;      lot dates `[...]', lot notes `(...)'), balance assertions and
;;      assignments (`=', `==', `=*', `==*', `:=', `:=='), and virtual
;;      postings (`(Account)' unbalanced and `[Account]' balanced).
;;    - Directives: `account', `commodity', `D', `decimal-mark', `Y'/`year',
;;      `alias' (prefix and `/regex/'), `end aliases', `apply account',
;;      `end apply account', `apply tag', `end apply tag', `P' (historical
;;      market prices), `include', `comment'/`end comment', `payee', `tag',
;;      periodic transaction rules (`~'), and auto-posting rules (`=').
;;
;; 2. Evaluation (`leff-hledger-evaluate'):
;;    Produces a normalized copy of a `leff-journal':
;;    - Expands scoped `alias' rules (respecting `end aliases').
;;    - Resolves balance assignments (`= AMOUNT' with elided amount).
;;    - Infers one elided posting amount per transaction (and per balanced
;;      virtual group) using exact `leff-math' arithmetic, including
;;      multi-commodity elision.
;;    - Applies `auto-rules' (`= QUERY') with multiplier (`*FACTOR') or
;;      fixed postings.
;;    - Verifies transaction balance (including explicit `@`/`@@`/`{}`
;;      conversions and implicit 2-commodity conversions) and checks all
;;      balance assertions (`=', `==', `=*', `==*') in chronological order.
;;    - Collects localized diagnostic warnings in `(leff-journal-warnings)'
;;      without failing on soft tag references (e.g. `; client:acme').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'leff-i18n)
(require 'leff-math)
(require 'leff-time)

(declare-function leff-vault-read-string "leff-vault" (logical-path))
(declare-function leff-vault-exists-p "leff-vault" (logical-path))

;;; Localization

(leff-i18n-register-dict
 'en
 '((hledger-err-invalid-date
    . "Line %d: invalid date \"%s\"")
   (hledger-err-invalid-date2
    . "Line %d: invalid secondary date \"%s\"")
   (hledger-err-invalid-amount
    . "Line %d: invalid amount \"%s\"")
   (hledger-err-invalid-price
    . "Line %d: invalid price expression \"%s\"")
   (hledger-err-invalid-lot
    . "Line %d: invalid lot specification \"%s\"")
   (hledger-err-invalid-assertion
    . "Line %d: invalid balance assertion \"%s\"")
   (hledger-err-invalid-price-directive
    . "Line %d: invalid P price directive \"%s\"")
   (hledger-err-invalid-alias
    . "Line %d: invalid alias directive \"%s\"")
   (hledger-err-invalid-regex
    . "Line %d: invalid regular expression \"%s\": %s")
   (hledger-err-invalid-decimal-mark
    . "Line %d: invalid decimal-mark \"%s\" (expected \".\" or \",\")")
   (hledger-err-invalid-year
    . "Line %d: invalid year directive \"%s\"")
   (hledger-err-missing-year
    . "Line %d: yearless date \"%s\" without prior Y/year directive; assuming %d")
   (hledger-err-unexpected-posting
    . "Line %d: indented line outside transaction or directive")
   (hledger-err-unrecognized-line
    . "Line %d: unrecognized journal line \"%s\"")
   (hledger-err-empty-account
    . "Line %d: posting has an empty account name")
   (hledger-err-multiple-elided
    . "Line %d: transaction \"%s\" has %d postings with elided amounts (at most 1 allowed)")
   (hledger-err-unbalanced-tx
    . "Line %d: transaction \"%s\" (%s) does not balance (residual: %s)")
   (hledger-err-unbalanced-virtual
    . "Line %d: balanced virtual postings in transaction \"%s\" (%s) do not balance (residual: %s)")
   (hledger-err-assertion-failed
    . "Line %d: balance assertion failed for account \"%s\" on %s (expected %s, actual %s)")
   (hledger-err-assertion-extra-commodity
    . "Line %d: total balance assertion failed for account \"%s\" on %s (unexpected non-zero balance %s)")
   (hledger-err-include-cycle
    . "Include cycle detected: %s")
   (hledger-err-include-not-found
    . "Included journal not found or unreadable: %s")
   (hledger-err-no-loader
    . "No vault or loader available to read included journal: %s")))

(leff-i18n-register-dict
 'ru
 '((hledger-err-invalid-date
    . "Строка %d: некорректная дата «%s»")
   (hledger-err-invalid-date2
    . "Строка %d: некорректная вторичная дата «%s»")
   (hledger-err-invalid-amount
    . "Строка %d: некорректная сумма «%s»")
   (hledger-err-invalid-price
    . "Строка %d: некорректное выражение цены «%s»")
   (hledger-err-invalid-lot
    . "Строка %d: некорректная спецификация партии «%s»")
   (hledger-err-invalid-assertion
    . "Строка %d: некорректная проверка остатка «%s»")
   (hledger-err-invalid-price-directive
    . "Строка %d: некорректная директива цены P «%s»")
   (hledger-err-invalid-alias
    . "Строка %d: некорректная директива alias «%s»")
   (hledger-err-invalid-regex
    . "Строка %d: некорректное регулярное выражение «%s»: %s")
   (hledger-err-invalid-decimal-mark
    . "Строка %d: некорректный разделитель decimal-mark «%s» (ожидается «.» или «,»)")
   (hledger-err-invalid-year
    . "Строка %d: некорректная директива года «%s»")
   (hledger-err-missing-year
    . "Строка %d: дата без года «%s» без предварительной директивы Y/year; используется %d")
   (hledger-err-unexpected-posting
    . "Строка %d: строка с отступом вне транзакции или директивы")
   (hledger-err-unrecognized-line
    . "Строка %d: нераспознанная строка журнала «%s»")
   (hledger-err-empty-account
    . "Строка %d: пустое имя счёта в проводке")
   (hledger-err-multiple-elided
    . "Строка %d: в транзакции «%s» %d проводок без суммы (допускается не более 1)")
   (hledger-err-unbalanced-tx
    . "Строка %d: транзакция «%s» (%s) не сходится (остаток: %s)")
   (hledger-err-unbalanced-virtual
    . "Строка %d: сбалансированные виртуальные проводки в транзакции «%s» (%s) не сходятся (остаток: %s)")
   (hledger-err-assertion-failed
    . "Строка %d: не сошлась проверка остатка для счёта «%s» на %s (ожидалось %s, фактически %s)")
   (hledger-err-assertion-extra-commodity
    . "Строка %d: полная проверка остатка для счёта «%s» на %s не пройдена (ненулевой остаток %s)")
   (hledger-err-include-cycle
    . "Обнаружен цикл подключений include: %s")
   (hledger-err-include-not-found
    . "Подключаемый журнал не найден или недоступен для чтения: %s")
   (hledger-err-no-loader
    . "Отсутствует загрузчик или хранилище для чтения подключаемого журнала: %s")))

;;; Data Structures

(cl-defstruct leff-tx
  "A single `hledger' financial transaction."
  (date nil)
  (date2 nil)
  (status nil)
  (code nil)
  (description "")
  (comment nil)
  (tags nil)
  (postings nil)
  (line nil))

(cl-defstruct leff-posting
  "A single posting line inside a `leff-tx', periodic rule, or auto rule."
  (account "")
  (amount nil)
  (commodity "")
  (unit-price nil)
  (total-price nil)
  (lot-price nil)
  (assertion nil)
  (assertion-type nil)
  (virtual-type nil)
  (comment nil)
  (tags nil)
  (date nil)
  (date2 nil)
  (status nil)
  (lot-date nil)
  (lot-note nil)
  (lot-total-p nil)
  (multiplier nil)
  (generated-p nil)
  (line nil))

(cl-defstruct leff-price
  "A historical market price declaration from a `P' directive."
  (date nil)
  (commodity "")
  (price-amount nil)
  (price-commodity "")
  (comment nil)
  (line nil))

(cl-defstruct leff-journal
  "Parsed or evaluated representation of an `hledger' journal."
  (transactions nil)
  (prices nil)
  (accounts nil)
  (aliases nil)
  (commodities nil)
  (periodic-rules nil)
  (auto-rules nil)
  (includes nil)
  (warnings nil)
  (balances nil)
  (base-dir nil))

;;; Internal Diagnostic Helpers

(defun leff-hledger--make-warning (code line message &optional level context)
  "Create a structured diagnostic plist for parser/evaluator issues."
  (list :level (or level 'warning)
        :code code
        :line (or line 0)
        :message message
        :context context))

(defun leff-hledger--format-amount-pair (amt comm)
  "Format Calc amount AMT and commodity COMM for diagnostic messages."
  (let ((num-str (if (null amt) "0" (leff-math-format amt 2))))
    (if (and comm (not (string-empty-p comm)))
        (concat num-str " " comm)
      num-str)))

(defun leff-hledger--format-balance-alist (bal-alist)
  "Format a non-zero `(COMMODITY . CALC-AMOUNT)' alist for diagnostics."
  (let ((parts nil))
    (dolist (pair bal-alist)
      (unless (leff-math-zero-p (cdr pair))
        (push (leff-hledger--format-amount-pair (cdr pair) (car pair)) parts)))
    (if parts
        (mapconcat #'identity (nreverse parts) ", ")
      "0")))

;;; String, Comment, Tag, and Path Helpers

(defun leff-hledger--normalize-newlines (text)
  "Strip optional UTF-8 BOM and normalize CRLF/CR line endings in TEXT."
  (let ((clean (if (and (> (length text) 0) (= (aref text 0) #xfeff))
                   (substring text 1)
                 text)))
    (replace-regexp-in-string "\r\n?" "\n" clean)))

(defun leff-hledger--unescape-quoted (str)
  "Unescape backslash-escaped characters inside a double-quoted string STR."
  (let ((len (length str))
        (i 0)
        (out nil))
    (while (< i len)
      (let ((ch (aref str i)))
        (if (and (= ch ?\\) (< (1+ i) len))
            (progn
              (push (aref str (1+ i)) out)
              (setq i (+ i 2)))
          (push ch out)
          (setq i (1+ i)))))
    (apply #'string (nreverse out))))

(defun leff-hledger--split-comment (line)
  "Split LINE into `(CONTENT . COMMENT)' at the first unquoted `;'.
COMMENT is nil if no unquoted semicolon is present; otherwise it is the
trimmed text following `;'.  CONTENT has trailing whitespace removed."
  (let ((len (length line))
        (i 0)
        (in-quote nil)
        (escaped nil)
        (semi-pos nil))
    (while (and (< i len) (null semi-pos))
      (let ((ch (aref line i)))
        (cond
         (escaped
          (setq escaped nil))
         ((and in-quote (= ch ?\\))
          (setq escaped t))
         ((= ch ?\")
          (setq in-quote (not in-quote)))
         ((and (not in-quote) (= ch ?\;))
          (setq semi-pos i))))
      (setq i (1+ i)))
    (if semi-pos
        (cons (string-trim-right (substring line 0 semi-pos))
              (string-trim (substring line (1+ semi-pos))))
      (cons (string-trim-right line) nil))))

(defun leff-hledger--append-comment (existing addition)
  "Join EXISTING comment string and ADDITION with a newline if both non-empty."
  (cond
   ((or (null addition) (string-empty-p addition)) existing)
   ((or (null existing) (string-empty-p existing)) addition)
   (t (concat existing "\n" addition))))

(defun leff-hledger-parse-tags (comment)
  "Extract an alist of `(TAG . VALUE)' string pairs from COMMENT.
Follows `hledger' tag rules: `tagname:value' separated by commas.
URLs (such as `https://...') and pure clock times (such as `12:30') are
not mistaken for tags."
  (when (and (stringp comment) (not (string-empty-p comment)))
    (let ((tags nil))
      (dolist (line (split-string comment "\n" t))
        (let ((pos 0)
              (len (length line)))
          (while (< pos len)
            (if (string-match
                 "\\(?:\\`\\|[ \t,]\\)\\([^ \t,:]+\\):\\([^,\n]*\\)"
                 line pos)
                (let* ((key (match-string 1 line))
                       (raw-val (match-string 2 line))
                       (val (string-trim raw-val))
                       (next-pos (match-end 0)))
                  (setq pos (if (> next-pos pos) next-pos (1+ pos)))
                  ;; Reject URL schemes (http://...) and pure digit keys (12:30).
                  (unless (or (string-prefix-p "//" raw-val)
                              (string-match-p "\\`[0-9]+\\'" key))
                    (push (cons key val) tags)))
              (setq pos len)))))
      (nreverse tags))))

(defun leff-hledger--extract-comment-dates (comment tags default-year)
  "Extract posting `(DATE . DATE2)' overrides from COMMENT and TAGS.
Recognizes `date:...' / `date2:...' tags as well as bracketed
Ledger-style `[DATE]', `[=DATE2]', and `[DATE=DATE2]' annotations."
  (let ((d1 nil)
        (d2 nil))
    (dolist (pair tags)
      (cond
       ((and (string= (car pair) "date") (null d1))
        (setq d1 (leff-hledger--parse-date (cdr pair) default-year)))
       ((and (string= (car pair) "date2") (null d2))
        (setq d2 (leff-hledger--parse-date (cdr pair) default-year)))))
    (when (and (stringp comment)
               (or (null d1) (null d2))
               (string-match
                "\\[\\([0-9./-]*\\)\\(?:=\\([0-9./-]+\\)\\)?\\]"
                comment))
      (let ((raw1 (match-string 1 comment))
            (raw2 (match-string 2 comment)))
        (when (and (null d1) raw1 (not (string-empty-p raw1)))
          (setq d1 (leff-hledger--parse-date raw1 default-year)))
        (when (and (null d2) raw2 (not (string-empty-p raw2)))
          (setq d2 (leff-hledger--parse-date raw2 default-year)))))
    (cons d1 d2)))

(defun leff-hledger--normalize-logical-path (path &optional base-dir)
  "Normalize include PATH relative to optional BASE-DIR without disk I/O.
Resolves `.' and `..' segments using POSIX-style `/` separators suitable
for logical vault paths."
  (let* ((clean-path (replace-regexp-in-string "\\\\" "/" (string-trim path)))
         (combined
          (cond
           ((or (null base-dir)
                (string-empty-p base-dir)
                (string-prefix-p "/" clean-path)
                (string-match-p "\\`[A-Za-z]:/" clean-path))
            clean-path)
           (t
            (concat (string-remove-suffix
                     "/" (replace-regexp-in-string "\\\\" "/" base-dir))
                    "/" clean-path))))
         (leading-slash (string-prefix-p "/" combined))
         (parts (split-string combined "/" t))
         (stack nil))
    (dolist (seg parts)
      (cond
       ((string= seg ".") nil)
       ((string= seg "..")
        (if (and stack (not (string= (car stack) "..")))
            (pop stack)
          (unless leading-slash
            (push seg stack))))
       (t
        (push seg stack))))
    (let ((joined (mapconcat #'identity (nreverse stack) "/")))
      (if leading-slash
          (concat "/" joined)
        joined))))

(defun leff-hledger--logical-dirname (logical-path)
  "Return the directory portion of LOGICAL-PATH, or nil if at root."
  (let* ((norm (replace-regexp-in-string "\\\\" "/" logical-path))
         (slash nil)
         (i (1- (length norm))))
    (while (and (>= i 0) (null slash))
      (when (= (aref norm i) ?/)
        (setq slash i))
      (setq i (1- i)))
    (when (and slash (> slash 0))
      (substring norm 0 slash))))

;;; Date Parsing

(defun leff-hledger--parse-date (str &optional default-year)
  "Parse an `hledger' date STR into a canonical `YYYY-MM-DD' string.
Accepts `-', `/', or `.' separators and 1- or 2-digit month/day fields.
If STR omits the year (`MM-DD'), uses DEFAULT-YEAR when supplied.
Validates the date against the real calendar via `leff-time-parse-date'.
Returns nil if STR is not a valid calendar date."
  (when (stringp str)
    (let ((s (string-trim str)))
      (cond
       ((string-match
         "\\`\\([0-9]\\{4\\}\\)[-/.]\\([0-9]\\{1,2\\}\\)[-/.]\\([0-9]\\{1,2\\}\\)\\'"
         s)
        (let* ((y (string-to-number (match-string 1 s)))
               (m (string-to-number (match-string 2 s)))
               (d (string-to-number (match-string 3 s)))
               (iso (format "%04d-%02d-%02d" y m d))
               (parsed (leff-time-parse-date iso t)))
          (when parsed
            (leff-time-format-date parsed))))
       ((and default-year
             (string-match
              "\\`\\([0-9]\\{1,2\\}\\)[-/.]\\([0-9]\\{1,2\\}\\)\\'"
              s))
        (let* ((m (string-to-number (match-string 1 s)))
               (d (string-to-number (match-string 2 s)))
               (iso (format "%04d-%02d-%02d" default-year m d))
               (parsed (leff-time-parse-date iso t)))
          (when parsed
            (leff-time-format-date parsed))))
       (t nil)))))

(defun leff-hledger--yearless-date-p (str)
  "Return non-nil if STR looks like a yearless `MM-DD' date."
  (and (stringp str)
       (string-match-p "\\`[0-9]\\{1,2\\}[-/.][0-9]\\{1,2\\}\\'"
                       (string-trim str))))

;;; Number & Amount Parsing

(defconst leff-hledger--num-re
  "\\(?:[0-9]+\\(?:[., _'\u00a0\u202f\u2009]+[0-9]+\\)*\\|[.,][0-9]+\\)\\(?:[eE][+-]?[0-9]+\\)?"
  "Regular expression matching a formatted `hledger' numeric quantity.")

(defun leff-hledger--valid-unquoted-commodity-p (str)
  "Return non-nil if STR is a valid unquoted `hledger' commodity symbol."
  (and (stringp str)
       (> (length str) 0)
       (not (string-match-p "[0-9 \t\r\n;@={}()\\[\\]\"]" str))
       (not (string-match-p "\\`[+-.,]+\\'" str))))

(defun leff-hledger--count-char (str ch)
  "Count occurrences of character CH in STR."
  (let ((count 0)
        (len (length str))
        (i 0))
    (while (< i len)
      (when (= (aref str i) ch)
        (setq count (1+ count)))
      (setq i (1+ i)))
    count))

(defun leff-hledger--parse-number-with-mark (num-str sign decimal-mark)
  "Parse formatted NUM-STR with optional SIGN (`+' or `-') into a Calc number.
DECIMAL-MARK, when non-nil (`\".\"' or `\",\"'), disambiguates grouping
versus decimal separators.  Returns nil if NUM-STR cannot be parsed."
  (let* ((cleaned (replace-regexp-in-string
                   "[ \t\u00a0\u202f\u2009_']" "" (string-trim num-str)))
         (prepared cleaned))
    (cond
     ((string= decimal-mark ".")
      ;; Comma is strictly a thousands separator.
      (setq prepared (replace-regexp-in-string "," "" cleaned)))
     ((string= decimal-mark ",")
      ;; Dot is strictly a thousands separator; comma is decimal.
      (setq prepared (replace-regexp-in-string "\\." "" cleaned)))
     (t
      ;; Heuristic when no decimal-mark is declared:
      ;; A single comma with 1-3 leading non-zero digits and exactly 3 trailing
      ;; digits (e.g. "1,000", "25,500") is standard thousands grouping.
      (let ((dots (leff-hledger--count-char cleaned ?.))
            (commas (leff-hledger--count-char cleaned ?,)))
        (when (and (= dots 0)
                   (= commas 1)
                   (not (string-match-p "[ \t\u00a0\u202f\u2009]" num-str))
                   (string-match-p
                    "\\`[1-9][0-9]?[0-9]?,[0-9][0-9][0-9]\\'"
                    cleaned))
          (setq prepared (replace-regexp-in-string "," "" cleaned))))))
    (let ((with-sign (if (and sign (string= sign "-"))
                         (concat "-" prepared)
                       prepared)))
      (leff-math-parse with-sign t))))

(defun leff-hledger--effective-decimal-mark (commodity default-mark commodity-table)
  "Determine active decimal mark for COMMODITY from COMMODITY-TABLE or DEFAULT-MARK."
  (let ((spec (and commodity-table
                   (hash-table-p commodity-table)
                   (gethash commodity commodity-table))))
    (or (and spec (plist-get spec :decimal-mark))
        default-mark)))

(defun leff-hledger-parse-amount (str &optional decimal-mark commodity-table)
  "Parse an `hledger' amount string STR into `(CALC-AMOUNT . COMMODITY)'.
Supports prefix and suffix commodities (unquoted or double-quoted),
leading or post-commodity signs, thousands separators, and scientific
notation.  Optional DECIMAL-MARK (`\".\"' or `\",\"') and COMMODITY-TABLE
(hash table of commodity format plists) guide number disambiguation.
Returns nil if STR is not a valid amount."
  (when (stringp str)
    (let ((s (replace-regexp-in-string "\u2212" "-" (string-trim str))))
      (when (> (length s) 0)
        (let ((num-str nil)
              (sign nil)
              (comm "")
              (matched nil))
          (cond
           ;; Form 1: [sign] "Quoted Commodity" [sign] number
           ((string-match
             (concat "\\`\\([+-]\\)?[ \t]*\"\\(\\(?:\\\\.\\|[^\"\\\\]\\)*\\)\""
                     "[ \t]*\\([+-]\\)?[ \t]*\\(" leff-hledger--num-re "\\)\\'")
             s)
            (let ((s1 (match-string 1 s))
                  (qcomm (match-string 2 s))
                  (s2 (match-string 3 s))
                  (num (match-string 4 s)))
              (unless (and s1 s2)
                (setq sign (or s1 s2)
                      comm (leff-hledger--unescape-quoted qcomm)
                      num-str num
                      matched t))))
           ;; Form 2: [sign] number "Quoted Commodity"
           ((string-match
             (concat "\\`\\([+-]\\)?[ \t]*\\(" leff-hledger--num-re "\\)"
                     "[ \t]*\"\\(\\(?:\\\\.\\|[^\"\\\\]\\)*\\)\"\\'")
             s)
            (setq sign (match-string 1 s)
                  num-str (match-string 2 s)
                  comm (leff-hledger--unescape-quoted (match-string 3 s))
                  matched t))
           ;; Form 3: [sign] number [unquoted suffix commodity]
           ((string-match
             (concat "\\`\\([+-]\\)?[ \t]*\\(" leff-hledger--num-re "\\)"
                     "[ \t]*\\([^ \t\r\n]*\\)\\'")
             s)
            (let ((s1 (match-string 1 s))
                  (num (match-string 2 s))
                  (suf (match-string 3 s)))
              (when (or (string-empty-p suf)
                        (leff-hledger--valid-unquoted-commodity-p suf))
                (setq sign s1
                      num-str num
                      comm suf
                      matched t))))
           ;; Form 4: [sign] unquoted-prefix-commodity [sign] number
           ((string-match
             (concat "\\`\\([+-]\\)?[ \t]*"
                     "\\([^0-9 \t\r\n+-.,;@={}()\\[\\]\"]+\\)"
                     "[ \t]*\\([+-]\\)?[ \t]*\\(" leff-hledger--num-re "\\)\\'")
             s)
            (let ((s1 (match-string 1 s))
                  (pref (match-string 2 s))
                  (s2 (match-string 3 s))
                  (num (match-string 4 s)))
              (when (and (not (and s1 s2))
                         (leff-hledger--valid-unquoted-commodity-p pref))
                (setq sign (or s1 s2)
                      comm pref
                      num-str num
                      matched t)))))
          (when matched
            (let* ((eff-mark (leff-hledger--effective-decimal-mark
                              comm decimal-mark commodity-table))
                   (val (leff-hledger--parse-number-with-mark
                         num-str sign eff-mark)))
              (when val
                (cons val comm)))))))))

;;; Posting Value Expression Scanner (Lots, Prices, Assertions)

(defun leff-hledger--find-top-level-assertion (str)
  "Find the first top-level balance assertion operator in STR.
Ignores operators inside quotes or brackets/braces/parentheses.
Returns a plist `(:pos INDEX :op STRING :type SYMBOL :assignment-p BOOL)'
or nil if none is found."
  (let ((len (length str))
        (i 0)
        (in-quote nil)
        (escaped nil)
        (brace-depth 0)
        (bracket-depth 0)
        (paren-depth 0)
        (found nil))
    (while (and (< i len) (null found))
      (let ((ch (aref str i)))
        (cond
         (escaped
          (setq escaped nil))
         ((and in-quote (= ch ?\\))
          (setq escaped t))
         ((= ch ?\")
          (setq in-quote (not in-quote)))
         (in-quote nil)
         ((= ch ?\{) (setq brace-depth (1+ brace-depth)))
         ((= ch ?\}) (setq brace-depth (max 0 (1- brace-depth))))
         ((= ch ?\[) (setq bracket-depth (1+ bracket-depth)))
         ((= ch ?\]) (setq bracket-depth (max 0 (1- bracket-depth))))
         ((= ch ?\() (setq paren-depth (1+ paren-depth)))
         ((= ch ?\)) (setq paren-depth (max 0 (1- paren-depth))))
         ((and (= brace-depth 0) (= bracket-depth 0) (= paren-depth 0))
          (cond
           ((and (= ch ?:) (< (1+ i) len) (= (aref str (1+ i)) ?=))
            (let* ((rest (substring str i))
                   (op (cond
                        ((string-prefix-p ":==*" rest) ":==*")
                        ((string-prefix-p ":==" rest) ":==")
                        ((string-prefix-p ":=*" rest) ":=*")
                        (t ":=")))
                   (atype (cond
                           ((string= op ":==*") 'inclusive-total)
                           ((string= op ":==") 'total)
                           ((string= op ":=*") 'inclusive-single)
                           (t 'single))))
              (setq found (list :pos i :op op :type atype :assignment-p t))))
           ((= ch ?=)
            (let* ((rest (substring str i))
                   (op (cond
                        ((string-prefix-p "==*" rest) "==*")
                        ((string-prefix-p "==" rest) "==")
                        ((string-prefix-p "=*" rest) "=*")
                        (t "=")))
                   (atype (cond
                           ((string= op "==*") 'inclusive-total)
                           ((string= op "==") 'total)
                           ((string= op "=*") 'inclusive-single)
                           (t 'single))))
              (setq found (list :pos i :op op :type atype :assignment-p nil))))))))
      (setq i (1+ i)))
    found))

(defun leff-hledger--find-top-level-price (str)
  "Find the first top-level `@' or `@@' price operator in STR.
Ignores `@' inside quotes or braces/brackets/parentheses.
Returns `(POS . KIND)' where KIND is `'unit' or `'total', or nil."
  (let ((len (length str))
        (i 0)
        (in-quote nil)
        (escaped nil)
        (brace-depth 0)
        (bracket-depth 0)
        (paren-depth 0)
        (found nil))
    (while (and (< i len) (null found))
      (let ((ch (aref str i)))
        (cond
         (escaped
          (setq escaped nil))
         ((and in-quote (= ch ?\\))
          (setq escaped t))
         ((= ch ?\")
          (setq in-quote (not in-quote)))
         (in-quote nil)
         ((= ch ?\{) (setq brace-depth (1+ brace-depth)))
         ((= ch ?\}) (setq brace-depth (max 0 (1- brace-depth))))
         ((= ch ?\[) (setq bracket-depth (1+ bracket-depth)))
         ((= ch ?\]) (setq bracket-depth (max 0 (1- bracket-depth))))
         ((= ch ?\() (setq paren-depth (1+ paren-depth)))
         ((= ch ?\)) (setq paren-depth (max 0 (1- paren-depth))))
         ((and (= ch ?@)
               (= brace-depth 0)
               (= bracket-depth 0)
               (= paren-depth 0))
          (if (and (< (1+ i) len) (= (aref str (1+ i)) ?@))
              (setq found (cons i 'total))
            (setq found (cons i 'unit))))))
      (setq i (1+ i)))
    found))

(defun leff-hledger--find-matching-delim (str start open-ch close-ch)
  "Find matching CLOSE-CH for OPEN-CH at START in STR, respecting quotes."
  (let ((len (length str))
        (i (1+ start))
        (depth 1)
        (in-quote nil)
        (escaped nil)
        (found nil))
    (while (and (< i len) (null found))
      (let ((ch (aref str i)))
        (cond
         (escaped
          (setq escaped nil))
         ((and in-quote (= ch ?\\))
          (setq escaped t))
         ((= ch ?\")
          (setq in-quote (not in-quote)))
         (in-quote nil)
         ((= ch open-ch)
          (setq depth (1+ depth)))
         ((= ch close-ch)
          (setq depth (1- depth))
          (when (= depth 0)
            (setq found i)))))
      (setq i (1+ i)))
    found))

(defun leff-hledger--extract-lot-annotations (str default-year decimal-mark commodity-table line warnings-ref)
  "Extract `{lot}', `{{lot}}', `[date]', and `(note)' from amount string STR.
Returns a plist:
  `:amount-str'  — remaining amount string without lot annotations
  `:lot-price'   — `(CALC-NUM . COMM)' or nil
  `:lot-total-p' — non-nil when `{{...}}' total lot price was used
  `:lot-date'    — ISO date string or nil
  `:lot-note'    — string or nil
Appends any diagnostics into WARNINGS-REF (a cons cell whose car is the list)."
  (let ((len (length str))
        (i 0)
        (in-quote nil)
        (escaped nil)
        (amount-chars nil)
        (lot-price nil)
        (lot-total-p nil)
        (lot-date nil)
        (lot-note nil))
    (while (< i len)
      (let ((ch (aref str i)))
        (cond
         (escaped
          (push ch amount-chars)
          (setq escaped nil
                i (1+ i)))
         ((and in-quote (= ch ?\\))
          (push ch amount-chars)
          (setq escaped t
                i (1+ i)))
         ((= ch ?\")
          (push ch amount-chars)
          (setq in-quote (not in-quote)
                i (1+ i)))
         (in-quote
          (push ch amount-chars)
          (setq i (1+ i)))
         ((= ch ?\{)
          (let* ((double-p (and (< (1+ i) len) (= (aref str (1+ i)) ?\{)))
                 (end (leff-hledger--find-matching-delim str i ?\{ ?\})))
            (if (null end)
                (progn
                  (push (leff-hledger--make-warning
                         'invalid-lot line
                         (leff-t 'hledger-err-invalid-lot (substring str i)))
                        (car warnings-ref))
                  (setq i len))
              (let* ((inner-raw
                      (if (and double-p
                               (> end (+ i 2))
                               (= (aref str (1- end)) ?\}))
                          (substring str (+ i 2) (1- end))
                        (progn
                          (setq double-p nil)
                          (substring str (1+ i) end))))
                     (inner (string-trim inner-raw)))
                ;; Strip optional fixed-lot prefix `=' inside `{=100 USD}'.
                (when (string-prefix-p "=" inner)
                  (setq inner (string-trim (substring inner 1))))
                (unless (string-empty-p inner)
                  (let ((parsed (leff-hledger-parse-amount
                                 inner decimal-mark commodity-table)))
                    (if parsed
                        (setq lot-price parsed
                              lot-total-p double-p)
                      (push (leff-hledger--make-warning
                             'invalid-lot line
                             (leff-t 'hledger-err-invalid-lot inner-raw))
                            (car warnings-ref)))))
                (setq i (1+ end))))))
         ((= ch ?\[)
          (let ((end (leff-hledger--find-matching-delim str i ?\[ ?\])))
            (if (null end)
                (progn
                  (push (leff-hledger--make-warning
                         'invalid-lot line
                         (leff-hledger--make-lot-err-msg (substring str i)))
                        (car warnings-ref))
                  (setq i len))
              (let* ((inner (string-trim (substring str (1+ i) end)))
                     (parsed-date (leff-hledger--parse-date inner default-year)))
                (if parsed-date
                    (setq lot-date parsed-date)
                  (push (leff-hledger--make-warning
                         'invalid-lot line
                         (leff-t 'hledger-err-invalid-lot inner))
                        (car warnings-ref)))
                (setq i (1+ end))))))
         ((= ch ?\()
          (let ((end (leff-hledger--find-matching-delim str i ?\( ?\))))
            (if (null end)
                (progn
                  (push (leff-hledger--make-warning
                         'invalid-lot line
                         (leff-t 'hledger-err-invalid-lot (substring str i)))
                        (car warnings-ref))
                  (setq i len))
              (setq lot-note (string-trim (substring str (1+ i) end))
                    i (1+ end)))))
         (t
          (push ch amount-chars)
          (setq i (1+ i))))))
    (list :amount-str (string-trim (apply #'string (nreverse amount-chars)))
          :lot-price lot-price
          :lot-total-p lot-total-p
          :lot-date lot-date
          :lot-note lot-note)))

(defun leff-hledger--make-lot-err-msg (raw)
  "Return localized lot error message for RAW."
  (leff-t 'hledger-err-invalid-lot raw))

;;; Commodity Format Parsing

(defun leff-hledger--parse-commodity-directive (arg)
  "Parse the argument of a `commodity' or `D' directive into a metadata plist.
Handles both bare symbols (`USD', `\"US Dollar\"') and formatted examples
such as `$1,000.00' or `1.000,00 EUR'."
  (let ((s (string-trim arg)))
    (when (> (length s) 0)
      (cond
       ;; Bare quoted commodity with no digits.
       ((string-match "\\`\"\\(\\(?:\\\\.\\|[^\"\\\\]\\)*\\)\"\\'" s)
        (list :symbol (leff-hledger--unescape-quoted (match-string 1 s))
              :format nil
              :decimal-mark nil
              :group-sep nil
              :decimals nil
              :side nil
              :spaced-p nil))
       ;; Bare unquoted commodity with no digits.
       ((and (not (string-match-p "[0-9]" s))
             (leff-hledger--valid-unquoted-commodity-p s))
        (list :symbol s
              :format nil
              :decimal-mark nil
              :group-sep nil
              :decimals nil
              :side nil
              :spaced-p nil))
       ;; Formatted sample amount (e.g. "$1,000.00" or "1.000,00 EUR").
       (t
        (let ((side nil)
              (spaced-p nil)
              (sym nil)
              (num-part nil))
          (cond
           ;; Quoted prefix + number
           ((string-match
             (concat "\\`[+-]?\"\\(\\(?:\\\\.\\|[^\"\\\\]\\)*\\)\"\\([ \t]*\\)"
                     "[+-]?\\(" leff-hledger--num-re "\\)\\'")
             s)
            (setq sym (leff-hledger--unescape-quoted (match-string 1 s))
                  spaced-p (> (length (match-string 2 s)) 0)
                  num-part (match-string 3 s)
                  side 'left))
           ;; Number + quoted suffix
           ((string-match
             (concat "\\`[+-]?\\(" leff-hledger--num-re "\\)\\([ \t]*\\)"
                     "\"\\(\\(?:\\\\.\\|[^\"\\\\]\\)*\\)\"\\'")
             s)
            (setq num-part (match-string 1 s)
                  spaced-p (> (length (match-string 2 s)) 0)
                  sym (leff-hledger--unescape-quoted (match-string 3 s))
                  side 'right))
           ;; Number + unquoted suffix
           ((string-match
             (concat "\\`[+-]?\\(" leff-hledger--num-re "\\)\\([ \t]*\\)"
                     "\\([^ \t\r\n]+\\)\\'")
             s)
            (setq num-part (match-string 1 s)
                  spaced-p (> (length (match-string 2 s)) 0)
                  sym (match-string 3 s)
                  side 'right))
           ;; Unquoted prefix + number
           ((string-match
             (concat "\\`[+-]?\\([^0-9 \t\r\n+-.,;@={}()\\[\\]\"]+\\)\\([ \t]*\\)"
                     "[+-]?\\(" leff-hledger--num-re "\\)\\'")
             s)
            (setq sym (match-string 1 s)
                  spaced-p (> (length (match-string 2 s)) 0)
                  num-part (match-string 3 s)
                  side 'left))
           ;; Pure number format (for `D 1,000.00' without symbol)
           ((string-match (concat "\\`[+-]?\\(" leff-hledger--num-re "\\)\\'") s)
            (setq sym ""
                  num-part (match-string 1 s))))
          (when sym
            (let* ((fmt-info (leff-hledger--analyze-number-format num-part)))
              (list :symbol sym
                    :format s
                    :decimal-mark (plist-get fmt-info :decimal-mark)
                    :group-sep (plist-get fmt-info :group-sep)
                    :decimals (plist-get fmt-info :decimals)
                    :side side
                    :spaced-p spaced-p)))))))))

(defun leff-hledger--analyze-number-format (num-part)
  "Infer `:decimal-mark', `:group-sep', and `:decimals' from sample NUM-PART."
  (when (stringp num-part)
    (let* ((dots (leff-hledger--count-char num-part ?.))
           (commas (leff-hledger--count-char num-part ?,))
           (has-space (string-match-p "[ \t\u00a0\u202f\u2009]" num-part))
           (has-apos (string-match-p "'" num-part))
           (dec-mark nil)
           (grp-sep nil)
           (decimals 0))
      (cond
       ((and (> dots 0) (> commas 0))
        (let ((last-dot (cl-position ?. num-part :from-end t))
              (last-comma (cl-position ?, num-part :from-end t)))
          (if (> last-dot last-comma)
              (setq dec-mark "."
                    grp-sep ","
                    decimals (- (length num-part) last-dot 1))
            (setq dec-mark ","
                  grp-sep "."
                  decimals (- (length num-part) last-comma 1)))))
       ((= dots 1)
        (let ((pos (cl-position ?. num-part)))
          (setq dec-mark "."
                decimals (- (length num-part) pos 1)
                grp-sep (cond (has-space " ") (has-apos "'") (t nil)))))
       ((= commas 1)
        (let* ((pos (cl-position ?, num-part))
               (after (- (length num-part) pos 1)))
          (if (and (= after 3)
                   (not has-space)
                   (string-match-p "\\`[1-9][0-9]?[0-9]?,[0-9]\\{3\\}\\'" num-part))
              (setq dec-mark nil grp-sep "," decimals 0)
            (setq dec-mark ","
                  decimals after
                  grp-sep (cond (has-space " ") (has-apos "'") (t nil))))))
       ((> commas 1)
        (setq grp-sep "," decimals 0))
       ((> dots 1)
        (setq grp-sep "." decimals 0))
       (has-space
        (setq grp-sep " " decimals 0))
       (has-apos
        (setq grp-sep "'" decimals 0)))
      (list :decimal-mark dec-mark
            :group-sep grp-sep
            :decimals decimals))))

;;; Posting Line Parser

(defun leff-hledger--split-account-and-rest (body)
  "Split posting BODY into `(ACCOUNT-RAW . VALUE-REST)'.
Account names may contain single spaces; two or more spaces or a tab
separate the account name from the value/assertion part."
  (if (string-match "\\`\\(.*?\\)\\(?:  +\\|\t+\\)[ \t]*\\(.*\\)\\'" body)
      (cons (string-trim (match-string 1 body))
            (string-trim (match-string 2 body)))
    (cons (string-trim body) "")))

(defun leff-hledger--unwrap-account (raw-acct account-prefixes)
  "Unwrap virtual delimiters on RAW-ACCT and prepend active ACCOUNT-PREFIXES.
Returns `(ACCOUNT-NAME . VIRTUAL-TYPE)' where VIRTUAL-TYPE is nil,
`'unbalanced', or `'balanced'."
  (let ((vtype nil)
        (name raw-acct))
    (cond
     ((and (>= (length raw-acct) 2)
           (string-prefix-p "(" raw-acct)
           (string-suffix-p ")" raw-acct))
      (setq vtype 'unbalanced
            name (string-trim (substring raw-acct 1 (1- (length raw-acct))))))
     ((and (>= (length raw-acct) 2)
           (string-prefix-p "[" raw-acct)
           (string-suffix-p "]" raw-acct))
      (setq vtype 'balanced
            name (string-trim (substring raw-acct 1 (1- (length raw-acct)))))))
    (when (and account-prefixes (not (string-empty-p name)))
      (setq name (concat (mapconcat #'identity (reverse account-prefixes) ":")
                         ":" name)))
    (cons name vtype)))

(defun leff-hledger--parse-posting-line (raw-line line-num state warnings-ref &optional allow-multiplier)
  "Parse an indented posting RAW-LINE at LINE-NUM using parser STATE.
Appends diagnostics into WARNINGS-REF.  When ALLOW-MULTIPLIER is non-nil
(inside auto-posting `=' rules), accepts `*FACTOR [COMMODITY]' amounts.
Returns a `leff-posting' struct or nil if line is invalid."
  (let* ((split (leff-hledger--split-comment (string-trim-left raw-line)))
         (content (car split))
         (comment (cdr split))
         (tags (leff-hledger-parse-tags comment))
         (default-year (plist-get state :year))
         (decimal-mark (plist-get state :decimal-mark))
         (comm-table (plist-get state :commodity-table))
         (acct-prefixes (plist-get state :account-prefixes))
         (p-status nil)
         (body content))
    ;; Optional per-posting status marker `* ' or `! '.
    (cond
     ((string-match "\\`\\*[ \t]+\\(.*\\)\\'" body)
      (setq p-status 'cleared
            body (match-string 1 body)))
     ((string-match "\\`![ \t]+\\(.*\\)\\'" body)
      (setq p-status 'pending
            body (match-string 1 body))))
    (let* ((acct-rest (leff-hledger--split-account-and-rest body))
           (unwrapped (leff-hledger--unwrap-account (car acct-rest) acct-prefixes))
           (account (car unwrapped))
           (vtype (cdr unwrapped))
           (val-rest (cdr acct-rest))
           (dates (leff-hledger--extract-comment-dates comment tags default-year))
           (amount nil)
           (commodity "")
           (multiplier nil)
           (unit-price nil)
           (total-price nil)
           (lot-price nil)
           (lot-date nil)
           (lot-note nil)
           (lot-total-p nil)
           (assertion nil)
           (assertion-type nil))
      (when (string-empty-p account)
        (push (leff-hledger--make-warning
               'empty-account line-num
               (leff-t 'hledger-err-empty-account line-num))
              (car warnings-ref)))
      (unless (string-empty-p val-rest)
        ;; 1. Split off balance assertion (=, ==, =*, ==*, :=, :==).
        (let* ((assert-info (leff-hledger--find-top-level-assertion val-rest))
               (before-assert (if assert-info
                                  (string-trim
                                   (substring val-rest 0 (plist-get assert-info :pos)))
                                val-rest))
               (assert-str (when assert-info
                             (string-trim
                              (substring val-rest
                                         (+ (plist-get assert-info :pos)
                                            (length (plist-get assert-info :op))))))))
          (when assert-info
            (setq assertion-type (plist-get assert-info :type))
            (let ((parsed-assert (leff-hledger-parse-amount
                                  assert-str decimal-mark comm-table)))
              (if parsed-assert
                  (setq assertion parsed-assert)
                (push (leff-hledger--make-warning
                       'invalid-assertion line-num
                       (leff-t 'hledger-err-invalid-assertion line-num assert-str))
                      (car warnings-ref)))))
          ;; 2. Split off transaction price (@ or @@).
          (unless (string-empty-p before-assert)
            (let* ((price-info (leff-hledger--find-top-level-price before-assert))
                   (amt-lot-str (if price-info
                                    (string-trim
                                     (substring before-assert 0 (car price-info)))
                                  before-assert))
                   (price-str (when price-info
                                (string-trim
                                 (substring before-assert
                                            (+ (car price-info)
                                               (if (eq (cdr price-info) 'total) 2 1)))))))
              (when price-info
                (let ((parsed-price (leff-hledger-parse-amount
                                     price-str decimal-mark comm-table)))
                  (if parsed-price
                      (if (eq (cdr price-info) 'total)
                          (setq total-price parsed-price)
                        (setq unit-price parsed-price))
                    (push (leff-hledger--make-warning
                           'invalid-price line-num
                           (leff-t 'hledger-err-invalid-price line-num price-str))
                          (car warnings-ref)))))
              ;; 3. Extract lot annotations ({}, {{}}, [date], (note)) and parse amount.
              (let* ((lot-info (leff-hledger--extract-lot-annotations
                                amt-lot-str default-year decimal-mark
                                comm-table line-num warnings-ref))
                     (pure-amt (plist-get lot-info :amount-str)))
                (setq lot-price (plist-get lot-info :lot-price)
                      lot-total-p (plist-get lot-info :lot-total-p)
                      lot-date (plist-get lot-info :lot-date)
                      lot-note (plist-get lot-info :lot-note))
                (unless (string-empty-p pure-amt)
                  (if (and allow-multiplier (string-prefix-p "*" pure-amt))
                      (let* ((mult-body (string-trim (substring pure-amt 1)))
                             (parsed-mult (leff-hledger-parse-amount
                                           mult-body decimal-mark comm-table)))
                        (if parsed-mult
                            (setq multiplier (car parsed-mult)
                                  commodity (cdr parsed-mult))
                          (push (leff-hledger--make-warning
                                 'invalid-amount line-num
                                 (leff-t 'hledger-err-invalid-amount line-num pure-amt))
                                (car warnings-ref))))
                    (let ((parsed-amt (leff-hledger-parse-amount
                                       pure-amt decimal-mark comm-table)))
                      (if parsed-amt
                          (setq amount (car parsed-amt)
                                commodity (cdr parsed-amt))
                        (push (leff-hledger--make-warning
                               'invalid-amount line-num
                               (leff-t 'hledger-err-invalid-amount line-num pure-amt))
                              (car warnings-ref)))))))))))
      (make-leff-posting
       :account account
       :amount amount
       :commodity commodity
       :unit-price unit-price
       :total-price total-price
       :lot-price lot-price
       :assertion assertion
       :assertion-type assertion-type
       :virtual-type vtype
       :comment comment
       :tags tags
       :date (car dates)
       :date2 (cdr dates)
       :status p-status
       :lot-date lot-date
       :lot-note lot-note
       :lot-total-p lot-total-p
       :multiplier multiplier
       :generated-p nil
       :line line-num))))

;;; Transaction Header Parser

(defun leff-hledger--parse-tx-header (line line-num state warnings-ref)
  "Parse transaction header LINE at LINE-NUM using parser STATE.
Returns a `leff-tx' struct or nil if LINE does not begin with a date."
  (when (string-match
         "\\`\\([0-9]\\{1,4\\}[-/.][0-9]\\{1,2\\}\\(?:[-/.][0-9]\\{1,2\\}\\)?\\)\\(?:=\\([0-9]\\{1,4\\}[-/.][0-9]\\{1,2\\}\\(?:[-/.][0-9]\\{1,2\\}\\)?\\)\\)?\\(?:[ \t]+\\(.*\\)\\)?\\'"
         line)
    (let* ((raw-d1 (match-string 1 line))
           (raw-d2 (match-string 2 line))
           (tail (or (match-string 3 line) ""))
           (cur-year (plist-get state :year))
           (eff-year (or cur-year (nth 0 (leff-time-today)))))
      (when (and (null cur-year) (leff-hledger--yearless-date-p raw-d1))
        (push (leff-hledger--make-warning
               'missing-year line-num
               (leff-t 'hledger-err-missing-year line-num raw-d1 eff-year))
              (car warnings-ref)))
      (let ((d1 (leff-hledger--parse-date raw-d1 eff-year))
            (d2 (when raw-d2 (leff-hledger--parse-date raw-d2 eff-year))))
        (unless d1
          (push (leff-hledger--make-warning
                 'invalid-date line-num
                 (leff-t 'hledger-err-invalid-date line-num raw-d1))
                (car warnings-ref)))
        (when (and raw-d2 (null d2))
          (push (leff-hledger--make-warning
                 'invalid-date2 line-num
                 (leff-t 'hledger-err-invalid-date2 line-num raw-d2))
                (car warnings-ref)))
        (let* ((split (leff-hledger--split-comment tail))
               (rest (string-trim (car split)))
               (comment (cdr split))
               (status nil)
               (code nil))
          ;; Optional status `*` or `!`
          (cond
           ((string-match "\\`\\*\\(?:[ \t]+\\(.*\\)\\|\\'\\)" rest)
            (setq status 'cleared
                  rest (string-trim (or (match-string 1 rest) ""))))
           ((string-match "\\`!\\(?:[ \t]+\\(.*\\)\\|\\'\\)" rest)
            (setq status 'pending
                  rest (string-trim (or (match-string 1 rest) "")))))
          ;; Optional code `(CODE)`
          (when (string-match "\\`(\\([^)\n]*\\))\\(?:[ \t]+\\(.*\\)\\|\\'\\)" rest)
            (setq code (string-trim (match-string 1 rest))
                  rest (string-trim (or (match-string 2 rest) ""))))
          (let* ((header-tags (leff-hledger-parse-tags comment))
                 (applied-tags (plist-get state :applied-tags))
                 (all-tags (append (reverse applied-tags) header-tags)))
            (make-leff-tx
             :date d1
             :date2 d2
             :status status
             :code code
             :description rest
             :comment comment
             :tags all-tags
             :postings nil
             :line line-num)))))))

;;; Directive Parsers

(defun leff-hledger--parse-price-directive (arg line-num state warnings-ref)
  "Parse a `P DATE [TIME] COMMODITY PRICE' directive ARG at LINE-NUM.
Returns a `leff-price' struct or nil."
  (let* ((split (leff-hledger--split-comment arg))
         (body (string-trim (car split)))
         (comment (cdr split))
         (default-year (or (plist-get state :year) (nth 0 (leff-time-today))))
         (decimal-mark (plist-get state :decimal-mark))
         (comm-table (plist-get state :commodity-table)))
    (if (string-match
         "\\`\\([0-9]\\{1,4\\}[-/.][0-9]\\{1,2\\}\\(?:[-/.][0-9]\\{1,2\\}\\)?\\)[ \t]+\\(?:[0-9]\\{1,2\\}:[0-9]\\{2\\}\\(?::[0-9]\\{2\\}\\)?\\(?:[+-][0-9]\\{2,4\\}\\|Z\\)?[ \t]+\\)?\\(.*\\)\\'"
         body)
        (let* ((raw-date (match-string 1 body))
               (after-date (string-trim (match-string 2 body)))
               (date (leff-hledger--parse-date raw-date default-year))
               (comm nil)
               (price-str nil))
          (cond
           ((string-match
             "\\`\"\\(\\(?:\\\\.\\|[^\"\\\\]\\)*\\)\"[ \t]+\\(.+\\)\\'"
             after-date)
            (setq comm (leff-hledger--unescape-quoted (match-string 1 after-date))
                  price-str (string-trim (match-string 2 after-date))))
           ((string-match "\\`\\([^ \t]+\\)[ \t]+\\(.+\\)\\'" after-date)
            (setq comm (match-string 1 after-date)
                  price-str (string-trim (match-string 2 after-date)))))
          (let ((parsed-price (and price-str
                                   (leff-hledger-parse-amount
                                    price-str decimal-mark comm-table))))
            (cond
             ((null date)
              (push (leff-hledger--make-warning
                     'invalid-date line-num
                     (leff-t 'hledger-err-invalid-date line-num raw-date))
                    (car warnings-ref))
              nil)
             ((or (null comm) (null parsed-price))
              (push (leff-hledger--make-warning
                     'invalid-price-directive line-num
                     (leff-t 'hledger-err-invalid-price-directive line-num arg))
                    (car warnings-ref))
              nil)
             (t
              (make-leff-price
               :date date
               :commodity comm
               :price-amount (car parsed-price)
               :price-commodity (cdr parsed-price)
               :comment comment
               :line line-num)))))
      (push (leff-hledger--make-warning
             'invalid-price-directive line-num
             (leff-t 'hledger-err-invalid-price-directive line-num arg))
            (car warnings-ref))
      nil)))

(defun leff-hledger--parse-alias-directive (arg line-num warnings-ref)
  "Parse an `alias OLD = NEW' or `alias /REGEX/ = REPL' directive ARG.
Returns an alias plist or nil."
  (let* ((split (leff-hledger--split-comment arg))
         (body (string-trim (car split))))
    (cond
     ;; Regex alias: /REGEX/ = REPLACEMENT
     ((string-match "\\`/\\(\\(?:\\\\.\\|[^/]\\)*\\)/[ \t]*=[ \t]*\\(.*\\)\\'" body)
      (let ((pattern (match-string 1 body))
            (replacement (string-trim (match-string 2 body))))
        ;; Validate regex syntax early.
        (condition-case err
            (progn
              (string-match-p pattern "")
              (list :kind 'regex
                    :pattern pattern
                    :replacement replacement
                    :start-line line-num
                    :end-line nil))
          (invalid-regexp
           (push (leff-hledger--make-warning
                  'invalid-regex line-num
                  (leff-t 'hledger-err-invalid-regex
                          line-num pattern (error-message-string err)))
                 (car warnings-ref))
           nil))))
     ;; Basic prefix alias: OLD = NEW
     ((string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" body)
      (let ((pattern (string-trim (match-string 1 body)))
            (replacement (string-trim (match-string 2 body))))
        (if (string-empty-p pattern)
            (progn
              (push (leff-hledger--make-warning
                     'invalid-alias line-num
                     (leff-t 'hledger-err-invalid-alias line-num arg))
                    (car warnings-ref))
              nil)
          (list :kind 'basic
                :pattern pattern
                :replacement replacement
                :start-line line-num
                :end-line nil))))
     (t
      (push (leff-hledger--make-warning
             'invalid-alias line-num
             (leff-t 'hledger-err-invalid-alias line-num arg))
            (car warnings-ref))
      nil))))

(defun leff-hledger--parse-apply-tag (arg)
  "Parse an `apply tag TAG[:VALUE]' argument into a `(KEY . VAL)' cons cell."
  (let* ((split (leff-hledger--split-comment arg))
         (body (string-trim (car split))))
    (cond
     ((string-match "\\`\\([^: \t]+\\):\\(.*\\)\\'" body)
      (cons (match-string 1 body) (string-trim (match-string 2 body))))
     ((not (string-empty-p body))
      (cons body ""))
     (t nil))))

;;; Stage 1: String Parser

(defun leff-hledger--finalize-block (block acc)
  "Finalize currently open parse BLOCK and store it into accumulator ACC."
  (when block
    (let ((kind (plist-get block :kind))
          (obj (plist-get block :obj)))
      (cond
       ((eq kind 'tx)
        (setf (leff-tx-postings obj) (nreverse (leff-tx-postings obj)))
        (push obj (plist-get acc :transactions)))
       ((eq kind 'periodic)
        (plist-put obj :postings (nreverse (plist-get obj :postings)))
        (push obj (plist-get acc :periodic-rules)))
       ((eq kind 'auto)
        (plist-put obj :postings (nreverse (plist-get obj :postings)))
        (push obj (plist-get acc :auto-rules)))
       ((eq kind 'account)
        (push obj (plist-get acc :accounts)))
       ((eq kind 'commodity)
        (push obj (plist-get acc :commodities)))))))

(defun leff-hledger-parse-string (text &optional base-dir)
  "Parse `hledger' journal string TEXT into a `leff-journal' struct.
Optional BASE-DIR is used to normalize relative `include' directive paths
without touching the filesystem.

Performs Stage 1 syntax parsing only: aliases are recorded with their
line scopes, elided amounts remain nil, and all parsed transactions,
prices, directives, periodic rules, auto rules, and parse diagnostics
are preserved in the returned `leff-journal'."
  (let* ((normalized (leff-hledger--normalize-newlines (or text "")))
         (lines (split-string normalized "\n"))
         (warnings-ref (list nil))
         (comm-table (make-hash-table :test 'equal))
         (state (list :year nil
                      :year-stack nil
                      :decimal-mark nil
                      :account-prefixes nil
                      :applied-tags nil
                      :commodity-table comm-table
                      :in-comment-block nil))
         (acc (list :transactions nil
                    :prices nil
                    :accounts nil
                    :aliases nil
                    :commodities nil
                    :periodic-rules nil
                    :auto-rules nil
                    :includes nil))
         (active-aliases nil)
         (current-block nil)
         (line-num 0))
    (dolist (raw-line lines)
      (setq line-num (1+ line-num))
      (let ((trimmed (string-trim raw-line)))
        (cond
         ;; Inside a `comment ... end comment' block.
         ((plist-get state :in-comment-block)
          (when (string-match-p "\\`end[ \t]+comment\\'" trimmed)
            (plist-put state :in-comment-block nil)))

         ;; Blank line ends any open transaction/rule/directive block.
         ((string-empty-p trimmed)
          (leff-hledger--finalize-block current-block acc)
          (setq current-block nil))

         ;; Indented line: continuation of current transaction, rule, or directive.
         ((string-match-p "\\`[ \t]" raw-line)
          (cond
           ((null current-block)
            ;; Indented standalone comment is harmless; anything else warns.
            (unless (string-prefix-p ";" trimmed)
              (push (leff-hledger--make-warning
                     'unexpected-posting line-num
                     (leff-t 'hledger-err-unexpected-posting line-num))
                    (car warnings-ref))))

           ;; Inside a transaction block.
           ((eq (plist-get current-block :kind) 'tx)
            (let ((tx (plist-get current-block :obj)))
              (if (string-prefix-p ";" trimmed)
                  (let* ((ctext (string-trim (substring trimmed 1)))
                         (ctags (leff-hledger-parse-tags ctext))
                         (postings (leff-tx-postings tx)))
                    (if (null postings)
                        ;; Transaction-level comment line.
                        (progn
                          (setf (leff-tx-comment tx)
                                (leff-hledger--append-comment
                                 (leff-tx-comment tx) ctext))
                          (when ctags
                            (setf (leff-tx-tags tx)
                                  (append (leff-tx-tags tx) ctags))))
                      ;; Comment attached to the most recent posting.
                      (let* ((last-p (car postings))
                             (p-dates (leff-hledger--extract-comment-dates
                                       ctext ctags (plist-get state :year))))
                        (setf (leff-posting-comment last-p)
                              (leff-hledger--append-comment
                               (leff-posting-comment last-p) ctext))
                        (when ctags
                          (setf (leff-posting-tags last-p)
                                (append (leff-posting-tags last-p) ctags)))
                        (when (and (car p-dates) (null (leff-posting-date last-p)))
                          (setf (leff-posting-date last-p) (car p-dates)))
                        (when (and (cdr p-dates) (null (leff-posting-date2 last-p)))
                          (setf (leff-posting-date2 last-p) (cdr p-dates))))))
                (let ((p (leff-hledger--parse-posting-line
                          raw-line line-num state warnings-ref nil)))
                  (when p
                    (push p (leff-tx-postings tx)))))))

           ;; Inside a periodic transaction (`~') block.
           ((eq (plist-get current-block :kind) 'periodic)
            (let ((rule (plist-get current-block :obj)))
              (if (string-prefix-p ";" trimmed)
                  (let* ((ctext (string-trim (substring trimmed 1)))
                         (ctags (leff-hledger-parse-tags ctext))
                         (postings (plist-get rule :postings)))
                    (if (null postings)
                        (progn
                          (plist-put rule :comment
                                     (leff-hledger--append-comment
                                      (plist-get rule :comment) ctext))
                          (when ctags
                            (plist-put rule :tags
                                       (append (plist-get rule :tags) ctags))))
                      (let ((last-p (car postings)))
                        (setf (leff-posting-comment last-p)
                              (leff-hledger--append-comment
                               (leff-posting-comment last-p) ctext))
                        (when ctags
                          (setf (leff-posting-tags last-p)
                                (append (leff-posting-tags last-p) ctags))))))
                (let ((p (leff-hledger--parse-posting-line
                          raw-line line-num state warnings-ref nil)))
                  (when p
                    (plist-put rule :postings
                               (cons p (plist-get rule :postings))))))))

           ;; Inside an auto-posting (`=') rule block.
           ((eq (plist-get current-block :kind) 'auto)
            (let ((rule (plist-get current-block :obj)))
              (if (string-prefix-p ";" trimmed)
                  (let* ((ctext (string-trim (substring trimmed 1)))
                         (ctags (leff-hledger-parse-tags ctext))
                         (postings (plist-get rule :postings)))
                    (if (null postings)
                        (progn
                          (plist-put rule :comment
                                     (leff-hledger--append-comment
                                      (plist-get rule :comment) ctext))
                          (when ctags
                            (plist-put rule :tags
                                       (append (plist-get rule :tags) ctags))))
                      (let ((last-p (car postings)))
                        (setf (leff-posting-comment last-p)
                              (leff-hledger--append-comment
                               (leff-posting-comment last-p) ctext))
                        (when ctags
                          (setf (leff-posting-tags last-p)
                                (append (leff-posting-tags last-p) ctags))))))
                (let ((p (leff-hledger--parse-posting-line
                          raw-line line-num state warnings-ref t)))
                  (when p
                    (plist-put rule :postings
                               (cons p (plist-get rule :postings))))))))

           ;; Subdirectives of `account'.
           ((eq (plist-get current-block :kind) 'account)
            (let ((acct (plist-get current-block :obj)))
              (cond
               ((string-prefix-p ";" trimmed)
                (let* ((ctext (string-trim (substring trimmed 1)))
                       (ctags (leff-hledger-parse-tags ctext)))
                  (plist-put acct :comment
                             (leff-hledger--append-comment
                              (plist-get acct :comment) ctext))
                  (when ctags
                    (plist-put acct :tags (append (plist-get acct :tags) ctags))
                    (let ((type-pair (assoc "type" ctags)))
                      (when type-pair
                        (plist-put acct :type (intern (downcase (cdr type-pair)))))))))
               ((string-match "\\`note[ \t]+\\(.+\\)\\'" trimmed)
                (plist-put acct :comment
                           (leff-hledger--append-comment
                            (plist-get acct :comment)
                            (string-trim (match-string 1 trimmed)))))
               ((string-match "\\`type[ \t]+\\(.+\\)\\'" trimmed)
                (plist-put acct :type
                           (intern (downcase (string-trim (match-string 1 trimmed)))))))))

           ;; Subdirectives of `commodity'.
           ((eq (plist-get current-block :kind) 'commodity)
            (let ((cmd (plist-get current-block :obj)))
              (when (string-match "\\`format[ \t]+\\(.+\\)\\'" trimmed)
                (let ((fmt-spec (leff-hledger--parse-commodity-directive
                                 (match-string 1 trimmed))))
                  (when fmt-spec
                    (plist-put cmd :format (plist-get fmt-spec :format))
                    (plist-put cmd :decimal-mark (plist-get fmt-spec :decimal-mark))
                    (plist-put cmd :group-sep (plist-get fmt-spec :group-sep))
                    (plist-put cmd :decimals (plist-get fmt-spec :decimals))
                    (plist-put cmd :side (plist-get fmt-spec :side))
                    (plist-put cmd :spaced-p (plist-get fmt-spec :spaced-p))
                    (puthash (plist-get cmd :symbol) cmd comm-table))))))

           ;; Ignored subdirectives for `payee'/`tag'.
           ((eq (plist-get current-block :kind) 'ignored-directive)
            nil)))

         ;; Top-level line (column 0): close any previous block first.
         (t
          (leff-hledger--finalize-block current-block acc)
          (setq current-block nil)
          (cond
           ;; Top-level comment (`;', `#', or Org heading `*').
           ((string-match-p "\\`[;#*]" raw-line)
            nil)

           ;; Block comment start.
           ((string-match-p "\\`comment\\'" trimmed)
            (plist-put state :in-comment-block t))

           ;; Transaction header starting with a digit.
           ((string-match-p "\\`[0-9]" raw-line)
            (let ((tx (leff-hledger--parse-tx-header
                       raw-line line-num state warnings-ref)))
              (if tx
                  (setq current-block (list :kind 'tx :obj tx))
                (push (leff-hledger--make-warning
                       'unrecognized-line line-num
                       (leff-t 'hledger-err-unrecognized-line line-num trimmed))
                      (car warnings-ref)))))

           ;; Periodic transaction rule (`~').
           ((string-match "\\`~[ \t]+\\(.+\\)\\'" raw-line)
            (let* ((split (leff-hledger--split-comment (match-string 1 raw-line)))
                   (body (string-trim (car split)))
                   (comment (cdr split))
                   (parts (leff-hledger--split-account-and-rest body))
                   (rule (list :period-expr (car parts)
                               :description (cdr parts)
                               :comment comment
                               :tags (leff-hledger-parse-tags comment)
                               :postings nil
                               :line line-num)))
              (setq current-block (list :kind 'periodic :obj rule))))

           ;; Auto-posting rule (`=').
           ((string-match "\\`=[ \t]+\\(.+\\)\\'" raw-line)
            (let* ((split (leff-hledger--split-comment (match-string 1 raw-line)))
                   (query (string-trim (car split)))
                   (comment (cdr split))
                   (rule (list :query query
                               :comment comment
                               :tags (leff-hledger-parse-tags comment)
                               :postings nil
                               :line line-num)))
              (setq current-block (list :kind 'auto :obj rule))))

           ;; Historical market price (`P').
           ((string-match "\\`P[ \t]+\\(.+\\)\\'" raw-line)
            (let ((price (leff-hledger--parse-price-directive
                          (match-string 1 raw-line) line-num state warnings-ref)))
              (when price
                (push price (plist-get acc :prices)))))

           ;; `account' directive.
           ((string-match "\\`account[ \t]+\\(.+\\)\\'" raw-line)
            (let* ((split (leff-hledger--split-comment (match-string 1 raw-line)))
                   (name (string-trim (car split)))
                   (comment (cdr split))
                   (tags (leff-hledger-parse-tags comment))
                   (type-pair (assoc "type" tags))
                   (acct (list :name name
                               :comment comment
                               :tags tags
                               :type (when type-pair
                                       (intern (downcase (cdr type-pair))))
                               :line line-num)))
              (setq current-block (list :kind 'account :obj acct))))

           ;; `commodity' directive.
           ((string-match "\\`commodity[ \t]+\\(.+\\)\\'" raw-line)
            (let* ((split (leff-hledger--split-comment (match-string 1 raw-line)))
                   (spec (leff-hledger--parse-commodity-directive (car split))))
              (when spec
                (plist-put spec :line line-num)
                (puthash (plist-get spec :symbol) spec comm-table)
                (setq current-block (list :kind 'commodity :obj spec)))))

           ;; `D' default commodity directive.
           ((string-match "\\`D[ \t]+\\(.+\\)\\'" raw-line)
            (let* ((split (leff-hledger--split-comment (match-string 1 raw-line)))
                   (spec (leff-hledger--parse-commodity-directive (car split))))
              (when spec
                (plist-put spec :line line-num)
                (plist-put spec :default-p t)
                (puthash (plist-get spec :symbol) spec comm-table)
                (push spec (plist-get acc :commodities)))))

           ;; `decimal-mark' directive.
           ((string-match "\\`decimal-mark[ \t]+\\(.+\\)\\'" raw-line)
            (let* ((split (leff-hledger--split-comment (match-string 1 raw-line)))
                   (mark (string-trim (car split))))
              (if (or (string= mark ".") (string= mark ","))
                  (plist-put state :decimal-mark mark)
                (push (leff-hledger--make-warning
                       'invalid-decimal-mark line-num
                       (leff-t 'hledger-err-invalid-decimal-mark line-num mark))
                      (car warnings-ref)))))

           ;; `Y' / `year' / `apply year' directive.
           ((string-match "\\`\\(?:apply[ \t]+\\)?\\(?:Y\\|year\\)[ \t]+\\(.+\\)\\'" raw-line)
            (let* ((split (leff-hledger--split-comment (match-string 1 raw-line)))
                   (ystr (string-trim (car split))))
              (if (string-match-p "\\`[0-9]\\{4\\}\\'" ystr)
                  (progn
                    (when (string-prefix-p "apply" raw-line)
                      (plist-put state :year-stack
                                 (cons (plist-get state :year)
                                       (plist-get state :year-stack))))
                    (plist-put state :year (string-to-number ystr)))
                (push (leff-hledger--make-warning
                       'invalid-year line-num
                       (leff-t 'hledger-err-invalid-year line-num ystr))
                      (car warnings-ref)))))

           ;; `end apply year' directive.
           ((string-match-p "\\`end[ \t]+apply[ \t]+year\\'" trimmed)
            (let ((stack (plist-get state :year-stack)))
              (plist-put state :year (car stack))
              (plist-put state :year-stack (cdr stack))))

           ;; `alias' directive.
           ((string-match "\\`alias[ \t]+\\(.+\\)\\'" raw-line)
            (let ((alias (leff-hledger--parse-alias-directive
                          (match-string 1 raw-line) line-num warnings-ref)))
              (when alias
                (push alias active-aliases)
                (push alias (plist-get acc :aliases)))))

           ;; `end aliases' directive.
           ((string-match-p "\\`end[ \t]+aliases\\'" trimmed)
            (dolist (alias active-aliases)
              (plist-put alias :end-line line-num))
            (setq active-aliases nil))

           ;; `apply account' / `end apply account'.
           ((string-match "\\`apply[ \t]+account[ \t]+\\(.+\\)\\'" raw-line)
            (let* ((split (leff-hledger--split-comment (match-string 1 raw-line)))
                   (prefix (string-trim (car split))))
              (unless (string-empty-p prefix)
                (plist-put state :account-prefixes
                           (cons prefix (plist-get state :account-prefixes))))))
           ((string-match-p "\\`end[ \t]+apply[ \t]+account\\'" trimmed)
            (plist-put state :account-prefixes
                       (cdr (plist-get state :account-prefixes))))

           ;; `apply tag' / `end apply tag'.
           ((string-match "\\`apply[ \t]+tag[ \t]+\\(.+\\)\\'" raw-line)
            (let ((tag (leff-hledger--parse-apply-tag (match-string 1 raw-line))))
              (when tag
                (plist-put state :applied-tags
                           (cons tag (plist-get state :applied-tags))))))
           ((string-match-p "\\`end[ \t]+apply[ \t]+tag\\'" trimmed)
            (plist-put state :applied-tags
                       (cdr (plist-get state :applied-tags))))

           ;; `include' directive.
           ((string-match "\\`include[ \t]+\\(.+\\)\\'" raw-line)
            (let* ((split (leff-hledger--split-comment (match-string 1 raw-line)))
                   (inc-path (string-trim (car split))))
              (unless (string-empty-p inc-path)
                (push (leff-hledger--normalize-logical-path inc-path base-dir)
                      (plist-get acc :includes)))))

           ;; `payee' and `tag' declarations.
           ((string-match-p "\\`\\(?:payee\\|tag\\)[ \t]+" raw-line)
            (setq current-block (list :kind 'ignored-directive :obj nil)))

           ;; Anything else at top level.
           (t
            (push (leff-hledger--make-warning
                   'unrecognized-line line-num
                   (leff-t 'hledger-err-unrecognized-line line-num trimmed))
                  (car warnings-ref))))))))
    ;; Finalize last open block.
    (leff-hledger--finalize-block current-block acc)
    (make-leff-journal
     :transactions (nreverse (plist-get acc :transactions))
     :prices (nreverse (plist-get acc :prices))
     :accounts (nreverse (plist-get acc :accounts))
     :aliases (nreverse (plist-get acc :aliases))
     :commodities (nreverse (plist-get acc :commodities))
     :periodic-rules (nreverse (plist-get acc :periodic-rules))
     :auto-rules (nreverse (plist-get acc :auto-rules))
     :includes (nreverse (plist-get acc :includes))
     :warnings (nreverse (car warnings-ref))
     :balances nil
     :base-dir base-dir)))

;;; Alias Expansion

(defun leff-hledger--convert-replacement (repl)
  "Convert `$1'..`$9' backreferences in REPL to Emacs `\\1'..`\\9'."
  (replace-regexp-in-string "\\$\\([0-9]\\)" "\\\\\\1" repl))

(defun leff-hledger--alias-active-p (alias line)
  "Return non-nil if ALIAS applies at source LINE.
When LINE is nil (e.g. programmatically constructed transactions), all
unclosed aliases apply."
  (let ((start (plist-get alias :start-line))
        (end (plist-get alias :end-line)))
    (if (null line)
        (null end)
      (and (or (null start) (<= start line))
           (or (null end) (< line end))))))

(defun leff-hledger-expand-account (account aliases &optional line)
  "Expand ACCOUNT name sequentially using all ALIASES active at LINE."
  (let ((result account))
    (dolist (alias aliases)
      (when (leff-hledger--alias-active-p alias line)
        (let ((kind (plist-get alias :kind))
              (pat (plist-get alias :pattern))
              (repl (plist-get alias :replacement)))
          (cond
           ((eq kind 'basic)
            (cond
             ((string= result pat)
              (setq result repl))
             ((string-prefix-p (concat pat ":") result)
              (setq result (concat repl (substring result (length pat)))))))
           ((eq kind 'regex)
            (condition-case nil
                (setq result
                      (replace-regexp-in-string
                       pat
                       (leff-hledger--convert-replacement repl)
                       result t))
              (invalid-regexp nil)))))))
    result))

;;; Auto-Posting Query Matcher

(defun leff-hledger--match-query-term-p (term tx posting)
  "Return non-nil if single query TERM matches TX and POSTING."
  (let ((case-fold-search t))
    (cond
     ((string-prefix-p "not:" term)
      (not (leff-hledger--match-query-term-p (substring term 4) tx posting)))
     ((string-prefix-p "acct:" term)
      (let ((re (substring term 5)))
        (condition-case nil
            (not (null (string-match-p re (leff-posting-account posting))))
          (invalid-regexp nil))))
     ((string-prefix-p "desc:" term)
      (let ((re (substring term 5)))
        (condition-case nil
            (not (null (string-match-p re (or (leff-tx-description tx) ""))))
          (invalid-regexp nil))))
     ((string-prefix-p "cur:" term)
      (let ((re (substring term 4)))
        (condition-case nil
            (not (null (string-match-p re (or (leff-posting-commodity posting) ""))))
          (invalid-regexp nil))))
     ((string-prefix-p "tag:" term)
      (let* ((spec (substring term 4))
             (eq-pos (cl-position ?= spec))
             (key-re (if eq-pos (substring spec 0 eq-pos) spec))
             (val-re (when eq-pos (substring spec (1+ eq-pos))))
             (all-tags (append (leff-tx-tags tx) (leff-posting-tags posting))))
        (condition-case nil
            (cl-some
             (lambda (pair)
               (and (string-match-p key-re (car pair))
                    (or (null val-re)
                        (string-match-p val-re (cdr pair)))))
             all-tags)
          (invalid-regexp nil))))
     (t
      ;; Bare regex matches posting account name.
      (condition-case nil
          (not (null (string-match-p term (leff-posting-account posting))))
        (invalid-regexp nil))))))

(defun leff-hledger--auto-rule-matches-p (query tx posting)
  "Return non-nil if auto-posting QUERY matches TX and POSTING."
  (let ((terms (split-string (string-trim (or query "")) "[ \t]+" t)))
    (and terms
         (cl-every (lambda (term)
                     (leff-hledger--match-query-term-p term tx posting))
                   terms))))

;;; Deep Copy Helpers

(defun leff-hledger--copy-posting (p)
  "Return a fresh copy of `leff-posting' P."
  (let ((cp (copy-leff-posting p)))
    (when (consp (leff-posting-unit-price cp))
      (setf (leff-posting-unit-price cp)
            (cons (car (leff-posting-unit-price cp))
                  (cdr (leff-posting-unit-price cp)))))
    (when (consp (leff-posting-total-price cp))
      (setf (leff-posting-total-price cp)
            (cons (car (leff-posting-total-price cp))
                  (cdr (leff-posting-total-price cp)))))
    (when (consp (leff-posting-lot-price cp))
      (setf (leff-posting-lot-price cp)
            (cons (car (leff-posting-lot-price cp))
                  (cdr (leff-posting-lot-price cp)))))
    (when (consp (leff-posting-assertion cp))
      (setf (leff-posting-assertion cp)
            (cons (car (leff-posting-assertion cp))
                  (cdr (leff-posting-assertion cp)))))
    (setf (leff-posting-tags cp) (copy-alist (leff-posting-tags cp)))
    cp))

(defun leff-hledger--copy-tx (tx)
  "Return a deep copy of `leff-tx' TX."
  (let ((ctx (copy-leff-tx tx)))
    (setf (leff-tx-tags ctx) (copy-alist (leff-tx-tags ctx)))
    (setf (leff-tx-postings ctx)
          (mapcar #'leff-hledger--copy-posting (leff-tx-postings ctx)))
    ctx))

;;; Balance Table and Cost-Basis Arithmetic Helpers

(defun leff-hledger--balance-add-alist (alist comm amt)
  "Return ALIST updated by adding Calc AMT to commodity COMM."
  (let ((cell (assoc comm alist)))
    (if cell
        (progn
          (setcdr cell (leff-math-add (cdr cell) amt))
          alist)
      (append alist (list (cons comm amt))))))

(defun leff-hledger--balance-table-add (table account comm amt)
  "Add Calc AMT of COMMODITY to ACCOUNT in balance hash TABLE."
  (let ((cur (gethash account table)))
    (puthash account (leff-hledger--balance-add-alist cur comm amt) table)))

(defun leff-hledger--balance-table-get-alist (table account inclusive-p)
  "Return `(COMM . CALC-AMT)' alist for ACCOUNT in TABLE.
When INCLUSIVE-P is non-nil, sums ACCOUNT and all its subaccounts."
  (if (not inclusive-p)
      (copy-alist (gethash account table))
    (let ((prefix (concat account ":"))
          (merged nil))
      (maphash
       (lambda (acct bal-alist)
         (when (or (string= acct account)
                   (string-prefix-p prefix acct))
           (dolist (pair bal-alist)
             (setq merged (leff-hledger--balance-add-alist
                           merged (car pair) (cdr pair))))))
       table)
      merged)))

(defun leff-hledger--balance-table-get-commodity (table account comm inclusive-p)
  "Return the Calc balance of COMM for ACCOUNT in TABLE (default 0)."
  (let* ((alist (leff-hledger--balance-table-get-alist table account inclusive-p))
         (cell (assoc comm alist)))
    (if cell (cdr cell) 0)))

(defun leff-hledger--clone-initial-balances (initial)
  "Build a fresh balance hash table from INITIAL (hash-table or alist)."
  (let ((tbl (make-hash-table :test 'equal)))
    (cond
     ((hash-table-p initial)
      (maphash
       (lambda (acct bal-alist)
         (let ((copied nil))
           (dolist (pair bal-alist)
             (setq copied (leff-hledger--balance-add-alist
                           copied (car pair) (leff-math-parse (cdr pair)))))
           (puthash acct copied tbl)))
       initial))
     ((listp initial)
      (dolist (entry initial)
        (when (consp entry)
          (let ((acct (car entry))
                (copied nil))
            (dolist (pair (cdr entry))
              (setq copied (leff-hledger--balance-add-alist
                            copied (car pair) (leff-math-parse (cdr pair)))))
            (puthash acct copied tbl))))))
    tbl))

(defun leff-hledger--posting-balance-contribution (p)
  "Return `(CALC-AMOUNT . COMMODITY)' representing P's contribution to tx balance.
Applies `@' unit price, `@@' total price, or `{}' / `{{}}' lot price when
present; otherwise returns P's native amount and commodity.
Returns nil if P has no amount."
  (let ((amt (leff-posting-amount p)))
    (when amt
      (let ((up (leff-posting-unit-price p))
            (tp (leff-posting-total-price p))
            (lp (leff-posting-lot-price p))
            (ltot (leff-posting-lot-total-p p)))
        (cond
         (up
          (cons (leff-math-mul amt (car up)) (cdr up)))
         (tp
          (let ((mag (leff-math-abs (car tp))))
            (cons (cond
                   ((leff-math-zero-p amt) 0)
                   ((leff-math-neg-p amt) (leff-math-neg mag))
                   (t mag))
                  (cdr tp))))
         (lp
          (if ltot
              (let ((mag (leff-math-abs (car lp))))
                (cons (cond
                       ((leff-math-zero-p amt) 0)
                       ((leff-math-neg-p amt) (leff-math-neg mag))
                       (t mag))
                      (cdr lp)))
            (cons (leff-math-mul amt (car lp)) (cdr lp))))
         (t
          (cons amt (or (leff-posting-commodity p) ""))))))))

(defun leff-hledger--sum-postings-by-commodity (postings)
  "Sum balance contributions of POSTINGS into a `(COMM . CALC-AMT)' alist."
  (let ((sums nil))
    (dolist (p postings)
      (let ((contrib (leff-hledger--posting-balance-contribution p)))
        (when contrib
          (setq sums (leff-hledger--balance-add-alist
                      sums (cdr contrib) (car contrib))))))
    sums))

(defun leff-hledger--elide-group (tx postings-subset warnings-ref)
  "Compute elided amount for POSTINGS-SUBSET of TX.
Returns a list of additional split postings created if multi-commodity
elision occurred, or nil."
  (let ((elided (cl-remove-if-not (lambda (p) (null (leff-posting-amount p)))
                                  postings-subset))
        (extra-postings nil))
    (cond
     ((= (length elided) 0) nil)
     ((> (length elided) 1)
      (push (leff-hledger--make-warning
             'multiple-elided
             (leff-tx-line tx)
             (leff-t 'hledger-err-multiple-elided
                     (or (leff-tx-line tx) 0)
                     (or (leff-tx-description tx) "")
                     (length elided)))
            (car warnings-ref))
      nil)
     (t
      (let* ((target (car elided))
             (known (cl-remove-if (lambda (p) (null (leff-posting-amount p)))
                                  postings-subset))
             (sums (leff-hledger--sum-postings-by-commodity known))
             (non-zero (cl-remove-if (lambda (pair) (leff-math-zero-p (cdr pair)))
                                     sums)))
        (cond
         ((null non-zero)
          (let ((fallback-comm (if known
                                   (or (leff-posting-commodity (car known)) "")
                                 "")))
            (setf (leff-posting-amount target) 0)
            (setf (leff-posting-commodity target) fallback-comm)))
         ((= (length non-zero) 1)
          (let ((pair (car non-zero)))
            (setf (leff-posting-amount target) (leff-math-neg (cdr pair)))
            (setf (leff-posting-commodity target) (car pair))))
         (t
          ;; Multi-commodity elision: fill target with first commodity and
          ;; synthesize additional postings for the remaining commodities.
          (let ((first-pair (car non-zero)))
            (setf (leff-posting-amount target) (leff-math-neg (cdr first-pair)))
            (setf (leff-posting-commodity target) (car first-pair)))
          (dolist (pair (cdr non-zero))
            (let ((clone (leff-hledger--copy-posting target)))
              (setf (leff-posting-amount clone) (leff-math-neg (cdr pair)))
              (setf (leff-posting-commodity clone) (car pair))
              (setf (leff-posting-assertion clone) nil)
              (setf (leff-posting-assertion-type clone) nil)
              (push clone extra-postings))))))
      (nreverse extra-postings)))))

(defun leff-hledger--group-balanced-p (postings)
  "Return non-nil if POSTINGS balance under `hledger' rules.
Allows exact zero sum across all commodities, as well as implicit
2-commodity conversions with opposite signs when no explicit prices
are present."
  (let* ((sums (leff-hledger--sum-postings-by-commodity postings))
         (non-zero (cl-remove-if (lambda (pair) (leff-math-zero-p (cdr pair)))
                                 sums))
         (has-explicit-price
          (cl-some (lambda (p)
                     (or (leff-posting-unit-price p)
                         (leff-posting-total-price p)
                         (leff-posting-lot-price p)))
                   postings)))
    (cond
     ((null non-zero) t)
     ((and (not has-explicit-price)
           (= (length non-zero) 2))
      (let ((a (cdr (nth 0 non-zero)))
            (b (cdr (nth 1 non-zero))))
        (or (and (leff-math-pos-p a) (leff-math-neg-p b))
            (and (leff-math-neg-p a) (leff-math-pos-p b)))))
     (t nil))))

;;; Stage 2: Journal Evaluator

(defun leff-hledger-evaluate (journal &optional options)
  "Evaluate and normalize parsed `leff-journal' JOURNAL.
Returns a new `leff-journal' struct with:
- Scoped `alias' rules expanded across all postings.
- Balance assignments (`= AMOUNT' without explicit amount) computed.
- Elided posting amounts inferred via `leff-math'.
- Auto-posting rules (`= QUERY') applied.
- Transaction balances and balance assertions (`=', `==', `=*', `==*')
  verified in chronological order.
- Final running balances stored in `(leff-journal-balances)' and all
  parse/evaluation warnings collected in `(leff-journal-warnings)'
  without failing on soft tag references.

Optional OPTIONS plist keys:
  `:expand-aliases'   — boolean (default t)
  `:elide-amounts'    — boolean (default t)
  `:apply-auto-rules' — boolean (default t)
  `:check-balance'    — boolean (default t)
  `:check-assertions' — boolean (default t)
  `:initial-balances' — optional hash-table or alist of starting account
                        balances `((ACCOUNT (COMM . AMT) ...) ...)'."
  (let* ((opt-aliases (if (plist-member options :expand-aliases)
                          (plist-get options :expand-aliases) t))
         (opt-elide (if (plist-member options :elide-amounts)
                        (plist-get options :elide-amounts) t))
         (opt-auto (if (plist-member options :apply-auto-rules)
                       (plist-get options :apply-auto-rules) t))
         (opt-balance (if (plist-member options :check-balance)
                          (plist-get options :check-balance) t))
         (opt-assert (if (plist-member options :check-assertions)
                         (plist-get options :check-assertions) t))
         (init-bal (plist-get options :initial-balances))
         (aliases (leff-journal-aliases journal))
         (auto-rules (leff-journal-auto-rules journal))
         (warnings-ref (list (reverse (copy-sequence (leff-journal-warnings journal)))))
         (eval-txs (mapcar #'leff-hledger--copy-tx (leff-journal-transactions journal)))
         (real-balances (leff-hledger--clone-initial-balances init-bal))
         (all-balances (leff-hledger--clone-initial-balances init-bal)))

    ;; Step 1: Expand aliases on all postings while preserving original order.
    (when (and opt-aliases aliases)
      (dolist (tx eval-txs)
        (let ((tx-line (leff-tx-line tx)))
          (dolist (p (leff-tx-postings tx))
            (setf (leff-posting-account p)
                  (leff-hledger-expand-account
                   (leff-posting-account p) aliases tx-line))))))

    ;; Build a stable chronological index list so balance assignments and
    ;; assertions run in date order (preserving file order within a date).
    (let* ((indexed
            (let ((idx 0)
                  (pairs nil))
              (dolist (tx eval-txs)
                (push (cons idx tx) pairs)
                (setq idx (1+ idx)))
              (nreverse pairs)))
           (chrono-pairs
            (sort (copy-sequence indexed)
                  (lambda (a b)
                    (let ((da (or (leff-tx-date (cdr a)) ""))
                          (db (or (leff-tx-date (cdr b)) "")))
                      (if (string= da db)
                          (< (car a) (car b))
                        (string< da db)))))))

      ;; Step 2..5: Evaluate each transaction in chronological order.
      (dolist (pair chrono-pairs)
        (let* ((tx (cdr pair))
               (tx-line (leff-tx-line tx))
               (tx-date (or (leff-tx-date tx) ""))
               (tx-desc (or (leff-tx-description tx) "")))

          ;; 2a. Balance assignments: posting with assertion and elided amount.
          (when opt-elide
            (dolist (p (leff-tx-postings tx))
              (when (and (null (leff-posting-amount p))
                         (leff-posting-assertion p))
                (let* ((assert-pair (leff-posting-assertion p))
                       (target-amt (car assert-pair))
                       (target-comm (cdr assert-pair))
                       (atype (leff-posting-assertion-type p))
                       (inclusive-p (memq atype '(inclusive-single inclusive-total)))
                       (bal-tbl (if (null (leff-posting-virtual-type p))
                                    real-balances
                                  all-balances))
                       (cur-amt (leff-hledger--balance-table-get-commodity
                                 bal-tbl (leff-posting-account p)
                                 target-comm inclusive-p)))
                  (setf (leff-posting-amount p)
                        (leff-math-sub target-amt cur-amt))
                  (setf (leff-posting-commodity p) target-comm)))))

          ;; 2b. Elide at most one missing amount in real postings and in
          ;; balanced virtual postings.
          (when opt-elide
            (let* ((real-posts (cl-remove-if
                                (lambda (p) (leff-posting-virtual-type p))
                                (leff-tx-postings tx)))
                   (bvirt-posts (cl-remove-if-not
                                 (lambda (p)
                                   (eq (leff-posting-virtual-type p) 'balanced))
                                 (leff-tx-postings tx)))
                   (extra-real (leff-hledger--elide-group tx real-posts warnings-ref))
                   (extra-bvirt (leff-hledger--elide-group tx bvirt-posts warnings-ref)))
              (when (or extra-real extra-bvirt)
                (setf (leff-tx-postings tx)
                      (append (leff-tx-postings tx) extra-real extra-bvirt)))))

          ;; 2c. Apply auto-posting rules (`= QUERY').
          (when (and opt-auto auto-rules)
            (let ((snapshot (copy-sequence (leff-tx-postings tx)))
                  (generated nil))
              (dolist (rule auto-rules)
                (let ((query (plist-get rule :query))
                      (templates (plist-get rule :postings)))
                  (dolist (src-p snapshot)
                    (when (and (leff-posting-amount src-p)
                               (leff-hledger--auto-rule-matches-p query tx src-p))
                      (dolist (tpl templates)
                        (let ((new-p (leff-hledger--copy-posting tpl)))
                          (when (leff-posting-multiplier tpl)
                            (setf (leff-posting-amount new-p)
                                  (leff-math-mul (leff-posting-amount src-p)
                                                 (leff-posting-multiplier tpl)))
                            (when (string-empty-p (or (leff-posting-commodity new-p) ""))
                              (setf (leff-posting-commodity new-p)
                                    (or (leff-posting-commodity src-p) ""))))
                          (when (and opt-aliases aliases)
                            (setf (leff-posting-account new-p)
                                  (leff-hledger-expand-account
                                   (leff-posting-account new-p) aliases tx-line)))
                          (setf (leff-posting-multiplier new-p) nil)
                          (setf (leff-posting-generated-p new-p) t)
                          (setf (leff-posting-line new-p) tx-line)
                          (push new-p generated)))))))
              (when generated
                (setf (leff-tx-postings tx)
                      (append (leff-tx-postings tx) (nreverse generated))))))

          ;; 2d. Check transaction balance (real and balanced virtual groups).
          (when opt-balance
            (let ((real-posts (cl-remove-if
                               (lambda (p) (leff-posting-virtual-type p))
                               (leff-tx-postings tx)))
                  (bvirt-posts (cl-remove-if-not
                                (lambda (p)
                                  (eq (leff-posting-virtual-type p) 'balanced))
                                (leff-tx-postings tx))))
              (when (and real-posts
                         (cl-every (lambda (p) (leff-posting-amount p)) real-posts)
                         (not (leff-hledger--group-balanced-p real-posts)))
                (let ((sums (leff-hledger--sum-postings-by-commodity real-posts)))
                  (push (leff-hledger--make-warning
                         'unbalanced-transaction
                         tx-line
                         (leff-t 'hledger-err-unbalanced-tx
                                 (or tx-line 0)
                                 tx-desc
                                 tx-date
                                 (leff-hledger--format-balance-alist sums))
                         'error
                         (list :tx-date tx-date :residual sums))
                        (car warnings-ref))))
              (when (and bvirt-posts
                         (cl-every (lambda (p) (leff-posting-amount p)) bvirt-posts)
                         (not (leff-hledger--group-balanced-p bvirt-posts)))
                (let ((sums (leff-hledger--sum-postings-by-commodity bvirt-posts)))
                  (push (leff-hledger--make-warning
                         'unbalanced-virtual-transaction
                         tx-line
                         (leff-t 'hledger-err-unbalanced-virtual
                                 (or tx-line 0)
                                 tx-desc
                                 tx-date
                                 (leff-hledger--format-balance-alist sums))
                         'error
                         (list :tx-date tx-date :residual sums))
                        (car warnings-ref))))))

          ;; 2e. Update running balances and verify balance assertions.
          (dolist (p (leff-tx-postings tx))
            (let ((amt (leff-posting-amount p))
                  (comm (or (leff-posting-commodity p) ""))
                  (acct (leff-posting-account p))
                  (vtype (leff-posting-virtual-type p)))
              (when amt
                (leff-hledger--balance-table-add all-balances acct comm amt)
                (when (null vtype)
                  (leff-hledger--balance-table-add real-balances acct comm amt)))
              (when (and opt-assert (leff-posting-assertion p))
                (let* ((assert-pair (leff-posting-assertion p))
                       (exp-amt (car assert-pair))
                       (exp-comm (cdr assert-pair))
                       (atype (leff-posting-assertion-type p))
                       (inclusive-p (memq atype '(inclusive-single inclusive-total)))
                       (total-p (memq atype '(total inclusive-total)))
                       (bal-tbl (if (null vtype) real-balances all-balances))
                       (acct-alist (leff-hledger--balance-table-get-alist
                                    bal-tbl acct inclusive-p))
                       (actual-amt (let ((cell (assoc exp-comm acct-alist)))
                                     (if cell (cdr cell) 0)))
                       (p-line (or (leff-posting-line p) tx-line 0))
                       (p-date (or (leff-posting-date p) tx-date)))
                  (unless (leff-math-equal-p actual-amt exp-amt)
                    (push (leff-hledger--make-warning
                           'assertion-failed
                           p-line
                           (leff-t 'hledger-err-assertion-failed
                                   p-line acct p-date
                                   (leff-hledger--format-amount-pair exp-amt exp-comm)
                                   (leff-hledger--format-amount-pair actual-amt exp-comm))
                           'error
                           (list :account acct :date p-date
                                 :expected assert-pair
                                 :actual (cons actual-amt exp-comm)))
                          (car warnings-ref)))
                  (when total-p
                    (dolist (bal-pair acct-alist)
                      (when (and (not (string= (car bal-pair) exp-comm))
                                 (not (leff-math-zero-p (cdr bal-pair))))
                        (push (leff-hledger--make-warning
                               'assertion-extra-commodity
                               p-line
                               (leff-t 'hledger-err-assertion-extra-commodity
                                       p-line acct p-date
                                       (leff-hledger--format-amount-pair
                                        (cdr bal-pair) (car bal-pair)))
                               'error
                               (list :account acct :date p-date
                                     :unexpected bal-pair))
                              (car warnings-ref))))))))))))

    (make-leff-journal
     :transactions eval-txs
     :prices (copy-sequence (leff-journal-prices journal))
     :accounts (copy-sequence (leff-journal-accounts journal))
     :aliases (copy-sequence aliases)
     :commodities (copy-sequence (leff-journal-commodities journal))
     :periodic-rules (copy-sequence (leff-journal-periodic-rules journal))
     :auto-rules (copy-sequence auto-rules)
     :includes (copy-sequence (leff-journal-includes journal))
     :warnings (nreverse (car warnings-ref))
     :balances real-balances
     :base-dir (leff-journal-base-dir journal))))

;;; Convenience & Include Resolution API

(defun leff-hledger-parse-and-evaluate (text &optional base-dir options)
  "Parse TEXT with `leff-hledger-parse-string' and run `leff-hledger-evaluate'.
Optional BASE-DIR and OPTIONS are forwarded to each stage respectively."
  (leff-hledger-evaluate (leff-hledger-parse-string text base-dir) options))

(defun leff-hledger-load-with-includes (logical-path &optional loader-fn)
  "Load and parse LOGICAL-PATH recursively resolving `include' directives.
LOADER-FN is a function taking a logical path and returning its UTF-8
string content (or nil/error if missing).  When omitted, uses
`leff-vault-read-string' if available; never performs direct raw file I/O.
Detects include cycles and records missing includes as warnings."
  (let* ((reader (or loader-fn
                     (when (fboundp 'leff-vault-read-string)
                       #'leff-vault-read-string)))
         (visited (make-hash-table :test 'equal))
         (merged-txs nil)
         (merged-prices nil)
         (merged-accounts nil)
         (merged-aliases nil)
         (merged-comms nil)
         (merged-periodic nil)
         (merged-auto nil)
         (merged-includes nil)
         (merged-warnings nil))
    (cl-labels
        ((load-one (path)
           (let ((norm (leff-hledger--normalize-logical-path path nil)))
             (cond
              ((gethash norm visited)
               (push (leff-hledger--make-warning
                      'include-cycle 0
                      (leff-t 'hledger-err-include-cycle norm))
                     merged-warnings))
              ((null reader)
               (push (leff-hledger--make-warning
                      'no-loader 0
                      (leff-t 'hledger-err-no-loader norm))
                     merged-warnings))
              (t
               (puthash norm t visited)
               (let ((content
                      (condition-case nil
                          (funcall reader norm)
                        (error nil))))
                 (if (not (stringp content))
                     (push (leff-hledger--make-warning
                            'include-not-found 0
                            (leff-t 'hledger-err-include-not-found norm))
                           merged-warnings)
                   (let* ((dir (leff-hledger--logical-dirname norm))
                          (j (leff-hledger-parse-string content dir)))
                     (dolist (inc (leff-journal-includes j))
                       (push inc merged-includes)
                       (load-one inc))
                     (setq merged-txs (append merged-txs (leff-journal-transactions j)))
                     (setq merged-prices (append merged-prices (leff-journal-prices j)))
                     (setq merged-accounts (append merged-accounts (leff-journal-accounts j)))
                     (setq merged-aliases (append merged-aliases (leff-journal-aliases j)))
                     (setq merged-comms (append merged-comms (leff-journal-commodities j)))
                     (setq merged-periodic (append merged-periodic (leff-journal-periodic-rules j)))
                     (setq merged-auto (append merged-auto (leff-journal-auto-rules j)))
                     (setq merged-warnings
                           (append merged-warnings (leff-journal-warnings j)))))))))))
      (load-one logical-path)
      (make-leff-journal
       :transactions merged-txs
       :prices merged-prices
       :accounts merged-accounts
       :aliases merged-aliases
       :commodities merged-comms
       :periodic-rules merged-periodic
       :auto-rules merged-auto
       :includes (nreverse merged-includes)
       :warnings merged-warnings
       :balances nil
       :base-dir (leff-hledger--logical-dirname logical-path)))))

;;; Inspection Helpers

(defun leff-hledger-tx-payee (tx)
  "Return the payee portion of `leff-tx' TX description (before `|')."
  (let ((desc (or (leff-tx-description tx) "")))
    (if (string-match "\\`\\([^|]*\\)|" desc)
        (string-trim (match-string 1 desc))
      desc)))

(defun leff-hledger-tx-note (tx)
  "Return the note portion of `leff-tx' TX description (after `|'), or nil."
  (let ((desc (or (leff-tx-description tx) "")))
    (when (string-match "|\\(.*\\)\\'" desc)
      (string-trim (match-string 1 desc)))))

(defun leff-hledger-journal-balances (journal &optional include-virtual)
  "Compute a fresh account balance hash table for JOURNAL using `leff-math'.
Keys are account name strings; values are alists of `(COMMODITY . CALC-AMOUNT)'.
When INCLUDE-VIRTUAL is non-nil, includes virtual postings as well."
  (let ((tbl (make-hash-table :test 'equal)))
    (dolist (tx (leff-journal-transactions journal))
      (dolist (p (leff-tx-postings tx))
        (when (and (leff-posting-amount p)
                   (or include-virtual
                       (null (leff-posting-virtual-type p))))
          (leff-hledger--balance-table-add
           tbl
           (leff-posting-account p)
           (or (leff-posting-commodity p) "")
           (leff-posting-amount p)))))
    tbl))

(provide 'leff-hledger-parser)

;;; leff-hledger-parser.el ends here
