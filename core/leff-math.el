;;; leff-math.el --- Exact decimal and financial arithmetic for LEFF -*- lexical-binding: t; -*-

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

;; Core exact decimal and financial arithmetic engine for LEFF built on top
;; of Emacs's built-in `calc-ext` and `calc-fin` libraries.
;;
;; All monetary values, rates, percentages, and financial ratios are
;; represented strictly in Calc's internal numeric formats (integers,
;; Calc bigints, exact fractions, and base-10 Calc floats with at least
;; 18 significant digits — 24 by default).  Native Emacs Lisp binary
;; floating-point numbers (`floatp') are never used and are rejected on
;; entry to prevent binary rounding drift.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'calc)
(require 'calc-ext)
(require 'calc-aent)
(require 'calc-fin)
(require 'leff-i18n)

;;; Calc Dynamic Variables and External Declarations

(defvar calc-internal-prec)
(defvar calc-prefer-frac)
(defvar calc-symbolic-mode)
(defvar calc-infinite-mode)
(defvar calc-simplify-mode)
(defvar calc-number-radix)
(defvar calc-point-char)
(defvar calc-group-digits)
(defvar calc-group-char)
(defvar calc-leading-zeros)
(defvar calc-float-format)
(defvar calc-language)
(defvar calc-eval-error)

(declare-function math-read-number "calc-aent" (s &optional whole))
(declare-function math-compare "calc-ext" (a b))
(declare-function math-round "calc-misc" (a &optional prec))
(declare-function math-trunc "calc-misc" (a &optional prec))
(declare-function math-pow "calc-misc" (a b))
(declare-function math-min "calc-arith" (a b))
(declare-function math-max "calc-arith" (a b))
(declare-function calcFunc-sln "calc-fin" (cost salv life))
(declare-function calcFunc-syd "calc-fin" (cost salv life per))
(declare-function calcFunc-ddb "calc-fin" (cost salv life per))

;;; Localization

(leff-i18n-register-dict
 'en
 '((math-err-elisp-float
    . "Native Emacs Lisp floats are not allowed in leff-math; use a string, integer, or Calc number")
   (math-err-invalid-number
    . "Invalid numeric value: %s")
   (math-err-invalid-decimals
    . "Decimal places must be a non-negative integer: %s")
   (math-err-compare-undefined
    . "Cannot compare non-real or indeterminate values")
   (math-err-invalid-depreciation
    . "Invalid depreciation parameters (cost=%s, salvage=%s, life=%s, period=%s)")
   (math-err-salvage-exceeds-cost
    . "Salvage value (%s) cannot exceed asset cost (%s)")
   (math-err-unknown-depreciation-method
    . "Unknown depreciation method: %s")
   (math-err-non-integer-period
    . "Depreciation life and period must be exact integers: %s")
   (math-err-depreciation-eval-failed
    . "Calc could not numerically evaluate depreciation")))

(leff-i18n-register-dict
 'ru
 '((math-err-elisp-float
    . "Нативные float Emacs Lisp запрещены в leff-math; используйте строку, целое или число Calc")
   (math-err-invalid-number
    . "Некорректное числовое значение: %s")
   (math-err-invalid-decimals
    . "Количество знаков после запятой должно быть неотрицательным целым: %s")
   (math-err-compare-undefined
    . "Невозможно сравнить невещественные или неопределённые значения")
   (math-err-invalid-depreciation
    . "Некорректные параметры амортизации (стоимость=%s, остаточная=%s, срок=%s, период=%s)")
   (math-err-salvage-exceeds-cost
    . "Ликвидационная стоимость (%s) не может превышать первоначальную (%s)")
   (math-err-unknown-depreciation-method
    . "Неизвестный метод амортизации: %s")
   (math-err-non-integer-period
    . "Срок службы и период амортизации должны быть целыми числами: %s")
   (math-err-depreciation-eval-failed
    . "Calc не смог численно вычислить амортизацию")))

;;; Customization

(defgroup leff-math nil
  "Exact decimal and financial arithmetic for LEFF."
  :group 'leff
  :prefix "leff-math-")

(defcustom leff-math-precision 24
  "Significant decimal digits used for internal Calc calculations.
Values below 18 are automatically raised to 18."
  :type 'integer
  :group 'leff-math)

(defconst leff-math--min-precision 18
  "Minimum enforced decimal precision for LEFF arithmetic.")

(defconst leff-math--guard-digits 6
  "Extra decimal guard digits used during compound calculations.")

;;; Internal Calc Environment Helpers

(defun leff-math--effective-precision ()
  "Return the active Calc internal precision, guaranteed to be >= 18."
  (max leff-math--min-precision
       (if (integerp leff-math-precision)
           leff-math-precision
         24)))

(defmacro leff-math--with-calc-env (&rest body)
  "Execute BODY with deterministic Calc settings isolated from user modes."
  (declare (indent 0) (debug t))
  `(let ((calc-internal-prec (leff-math--effective-precision))
         (calc-prefer-frac nil)
         (calc-symbolic-mode nil)
         (calc-infinite-mode nil)
         (calc-simplify-mode nil)
         (calc-number-radix 10)
         (calc-point-char ".")
         (calc-group-digits nil)
         (calc-group-char ",")
         (calc-leading-zeros nil)
         (calc-float-format '(float 0))
         (calc-language nil)
         (calc-eval-error t))
     ,@body))

(defun leff-math-number-p (val)
  "Return non-nil if VAL is a real number in Calc internal representation.
Returns nil for native Emacs Lisp floats (`floatp') and non-numeric types."
  (or (integerp val)
      (and (consp val)
           (memq (car val) '(bigpos bigneg frac float))
           (not (null (math-realp val))))))

(defun leff-math--int-to-calc (n)
  "Convert Emacs Lisp integer N to a properly normalized Calc integer.
Handles integers outside Calc's small-integer range safely on both
32-bit and 64-bit Emacs builds."
  (if (and (>= n -999999) (<= n 999999))
      n
    (let ((s (number-to-string n)))
      (if (string-prefix-p "-" s)
          (math-normalize (math-neg (math-read-number (substring s 1))))
        (math-normalize (math-read-number s))))))

(defun leff-math--count-char (str ch)
  "Count occurrences of character CH in string STR."
  (let ((count 0)
        (len (length str))
        (i 0))
    (while (< i len)
      (when (= (aref str i) ch)
        (setq count (1+ count)))
      (setq i (1+ i)))
    count))

(defun leff-math--last-char-pos (str ch)
  "Return the index of the last occurrence of CH in STR, or nil."
  (let ((i (1- (length str)))
        (found nil))
    (while (and (>= i 0) (not found))
      (when (= (aref str i) ch)
        (setq found i))
      (setq i (1- i)))
    found))

(defun leff-math--valid-grouped-part-p (str sep)
  "Return non-nil if STR is a valid digit sequence grouped by SEP.
Does not hardcode 3-digit grouping so international formats (such as
Indian lakh/crore grouping) remain valid, while rejecting leading,
trailing, or consecutive separators."
  (let ((sep-str (char-to-string sep)))
    (and (> (length str) 0)
         (not (string-prefix-p sep-str str))
         (not (string-suffix-p sep-str str))
         (not (string-match-p (regexp-quote (concat sep-str sep-str)) str))
         (string-match-p
          (concat "\\`[0-9" (regexp-quote sep-str) "]+\\'")
          str))))

(defun leff-math--normalize-numeric-string (raw)
  "Normalize locale-formatted numeric string RAW into a cons cell (NEG . UNSIGNED).
NEG is non-nil when the number is negative.  UNSIGNED is an ASCII decimal
string suitable for `math-read-number' (using `.' as decimal point and no
grouping characters).  Returns nil if RAW is not a valid number string."
  (let ((trimmed (replace-regexp-in-string
                  "\\`[ \t\r\n\u00a0\u202f\u2009]+\\|[ \t\r\n\u00a0\u202f\u2009]+\\'"
                  "" raw)))
    (when (> (length trimmed) 0)
      ;; Normalize Unicode minus sign (U+2212) to ASCII hyphen-minus.
      (setq trimmed (replace-regexp-in-string "\u2212" "-" trimmed))
      (let ((neg nil)
            (rest trimmed))
        (cond
         ((string-prefix-p "-" rest)
          (setq neg t
                rest (substring rest 1)))
         ((string-prefix-p "+" rest)
          (setq rest (substring rest 1))))
        ;; Allow optional whitespace right after leading sign (e.g. "- 1 250,50").
        (setq rest (replace-regexp-in-string
                    "\\`[ \t\u00a0\u202f\u2009]+" "" rest))
        (when (string-match
               "\\`\\([^eE]+\\)\\(?:[eE]\\([+-]?[0-9]+\\)\\)?\\'"
               rest)
          (let* ((mant-raw (match-string 1 rest))
                 (exp-part (match-string 2 rest))
                 ;; Strip spaces, NBSP, narrow/thin spaces, underscores, apostrophes.
                 (mant (replace-regexp-in-string
                        "[ \t\u00a0\u202f\u2009_']" "" mant-raw)))
            (when (and (> (length mant) 0)
                       (string-match-p "\\`[0-9.,]+\\'" mant)
                       (string-match-p "[0-9]" mant))
              (let* ((dots (leff-math--count-char mant ?.))
                     (commas (leff-math--count-char mant ?,))
                     (canonical nil))
                (cond
                 ;; Both dot and comma present: last one is the decimal separator.
                 ((and (> dots 0) (> commas 0))
                  (let ((last-dot (leff-math--last-char-pos mant ?.))
                        (last-comma (leff-math--last-char-pos mant ?,)))
                    (cond
                     ((and (> last-dot last-comma) (= dots 1))
                      (let ((int-part (substring mant 0 last-dot))
                            (frac-part (substring mant (1+ last-dot))))
                        (when (and (leff-math--valid-grouped-part-p int-part ?,)
                                   (string-match-p "\\`[0-9]*\\'" frac-part))
                          (setq canonical
                                (concat (replace-regexp-in-string "," "" int-part)
                                        "."
                                        frac-part)))))
                     ((and (> last-comma last-dot) (= commas 1))
                      (let ((int-part (substring mant 0 last-comma))
                            (frac-part (substring mant (1+ last-comma))))
                        (when (and (leff-math--valid-grouped-part-p int-part ?.)
                                   (string-match-p "\\`[0-9]*\\'" frac-part))
                          (setq canonical
                                (concat (replace-regexp-in-string "\\." "" int-part)
                                        "."
                                        frac-part))))))))
                 ;; Only commas present: single comma = decimal, multiple = grouping.
                 ((> commas 0)
                  (cond
                   ((= commas 1)
                    (setq canonical (replace-regexp-in-string "," "." mant)))
                   ((leff-math--valid-grouped-part-p mant ?,)
                    (setq canonical (replace-regexp-in-string "," "" mant)))))
                 ;; Only dots present: single dot = decimal, multiple = grouping.
                 ((> dots 0)
                  (cond
                   ((= dots 1)
                    (setq canonical mant))
                   ((leff-math--valid-grouped-part-p mant ?.)
                    (setq canonical (replace-regexp-in-string "\\." "" mant)))))
                 ;; Pure integer digits.
                 (t
                  (setq canonical mant)))
                (when canonical
                  ;; Ensure Calc always sees digits on both sides of a decimal point.
                  (when (string-prefix-p "." canonical)
                    (setq canonical (concat "0" canonical)))
                  (when (string-suffix-p "." canonical)
                    (setq canonical (concat canonical "0")))
                  (cons neg
                        (if exp-part
                            (concat canonical "e" exp-part)
                          canonical)))))))))))

(defun leff-math--coerce (val)
  "Coerce VAL (Calc number, integer, or numeric string) into a Calc number.
Signals an error if VAL is a native Emacs Lisp float or cannot be parsed."
  (cond
   ((floatp val)
    (error "%s" (leff-t 'math-err-elisp-float)))
   ((integerp val)
    (leff-math--with-calc-env
      (leff-math--int-to-calc val)))
   ((leff-math-number-p val)
    (leff-math--with-calc-env
      (math-normalize val)))
   ((stringp val)
    (leff-math-parse val))
   (t
    (error "%s" (leff-t 'math-err-invalid-number (format "%S" val))))))

(defun leff-math--group-integer-string (digits sep)
  "Insert grouping separator SEP every 3 digits in DIGITS from right to left."
  (if (or (null sep) (string-empty-p sep) (<= (length digits) 3))
      digits
    (let* ((len (length digits))
           (rem (% len 3))
           (parts nil)
           (idx (if (> rem 0) rem 0)))
      (when (> rem 0)
        (push (substring digits 0 rem) parts))
      (while (< idx len)
        (push (substring digits idx (+ idx 3)) parts)
        (setq idx (+ idx 3)))
      (mapconcat #'identity (nreverse parts) sep))))

(defun leff-math--to-exact-integer (val allow-zero)
  "Convert VAL to an exact Emacs Lisp integer for period/life counts.
Requires value >= 0 when ALLOW-ZERO is non-nil, or >= 1 otherwise."
  (leff-math--with-calc-env
    (let* ((num (leff-math--coerce val))
           (trunc (math-trunc num)))
      (unless (= (math-compare num trunc) 0)
        (error "%s" (leff-t 'math-err-non-integer-period (format "%S" val))))
      (let* ((str (math-format-number trunc))
             (int-val (string-to-number str)))
        (when (or (not (integerp int-val))
                  (if allow-zero (< int-val 0) (<= int-val 0)))
          (error "%s" (leff-t 'math-err-non-integer-period (format "%S" val))))
        int-val))))

;;; Public Parsing and Formatting API

(defun leff-math-parse (str &optional noerror)
  "Parse STR into an exact Calc number.
Accepts standard and locale-formatted strings such as \"-1 250,50\",
\"1250.50\", \"1,250.50\", \"1.250,50\", \"1 000 000\", and scientific
notation like \"1.5e-4\".  Also accepts existing Calc numbers and
integers directly.

Native Emacs Lisp floats are rejected.  If STR cannot be parsed, signals
an error unless NOERROR is non-nil, in which case nil is returned."
  (cond
   ((floatp str)
    (if noerror
        nil
      (error "%s" (leff-t 'math-err-elisp-float))))
   ((integerp str)
    (leff-math--with-calc-env
      (leff-math--int-to-calc str)))
   ((leff-math-number-p str)
    (leff-math--with-calc-env
      (math-normalize str)))
   ((stringp str)
    (let ((parsed (leff-math--normalize-numeric-string str)))
      (if (null parsed)
          (if noerror
              nil
            (error "%s" (leff-t 'math-err-invalid-number str)))
        (leff-math--with-calc-env
          (let* ((neg (car parsed))
                 (unsigned (cdr parsed))
                 (raw-num (math-read-number unsigned)))
            (if (not (leff-math-number-p raw-num))
                (if noerror
                    nil
                  (error "%s" (leff-t 'math-err-invalid-number str)))
              (math-normalize (if neg (math-neg raw-num) raw-num))))))))
   (t
    (if noerror
        nil
      (error "%s" (leff-t 'math-err-invalid-number (format "%S" str)))))))

(defun leff-math-round (val &optional decimals)
  "Round VAL to DECIMALS fractional decimal places (default 2).
Uses half-away-from-zero rounding and returns a normalized Calc number."
  (let ((places (if (null decimals) 2 decimals)))
    (unless (and (integerp places) (>= places 0))
      (error "%s" (leff-t 'math-err-invalid-decimals (format "%S" places))))
    (leff-math--with-calc-env
      (let* ((num (leff-math--coerce val))
             (rounded-int
              (let ((calc-internal-prec
                     (+ calc-internal-prec places leff-math--guard-digits)))
                (if (zerop places)
                    (math-round num)
                  (math-round (math-mul num (math-pow 10 places)))))))
        (if (zerop places)
            (math-normalize rounded-int)
          (math-normalize (math-make-float rounded-int (- places))))))))

(defun leff-math-format (val &optional decimals group-sep decimal-sep)
  "Format VAL as a fixed-point decimal string with DECIMALS places (default 2).
Always produces fixed decimal notation (never scientific notation and
never \"-0.00\").  Optional GROUP-SEP inserts a thousands separator into
the integer part (e.g. \" \" or \",\"), and DECIMAL-SEP overrides the
decimal point character (default \".\")."
  (let ((places (if (null decimals) 2 decimals))
        (dec-sep (or decimal-sep ".")))
    (unless (and (integerp places) (>= places 0))
      (error "%s" (leff-t 'math-err-invalid-decimals (format "%S" places))))
    (leff-math--with-calc-env
      (let* ((num (leff-math--coerce val))
             (rounded-int
              (let ((calc-internal-prec
                     (+ calc-internal-prec places leff-math--guard-digits)))
                (if (zerop places)
                    (math-round num)
                  (math-round (math-mul num (math-pow 10 places))))))
             (neg (and (not (math-zerop rounded-int))
                       (not (null (math-negp rounded-int)))))
             (abs-int (if neg (math-neg rounded-int) rounded-int))
             (digits (math-format-number abs-int)))
        (if (zerop places)
            (concat (if neg "-" "")
                    (leff-math--group-integer-string digits group-sep))
          (when (<= (length digits) places)
            (setq digits (concat (make-string (1+ (- places (length digits))) ?0)
                                 digits)))
          (let* ((split-pos (- (length digits) places))
                 (int-part (leff-math--group-integer-string
                            (substring digits 0 split-pos)
                            group-sep))
                 (frac-part (substring digits split-pos)))
            (concat (if neg "-" "") int-part dec-sep frac-part)))))))

;;; Core Arithmetic Operations

(defun leff-math-add (a b)
  "Return the exact Calc sum of A and B."
  (leff-math--with-calc-env
    (let ((ca (leff-math--coerce a))
          (cb (leff-math--coerce b)))
      (math-normalize
       (let ((calc-internal-prec (+ calc-internal-prec leff-math--guard-digits)))
         (math-add ca cb))))))

(defun leff-math-sub (a b)
  "Return the exact Calc difference A - B."
  (leff-math--with-calc-env
    (let ((ca (leff-math--coerce a))
          (cb (leff-math--coerce b)))
      (math-normalize
       (let ((calc-internal-prec (+ calc-internal-prec leff-math--guard-digits)))
         (math-sub ca cb))))))

(defun leff-math-mul (a b)
  "Return the exact Calc product of A and B."
  (leff-math--with-calc-env
    (let ((ca (leff-math--coerce a))
          (cb (leff-math--coerce b)))
      (math-normalize
       (let ((calc-internal-prec (+ calc-internal-prec leff-math--guard-digits)))
         (math-mul ca cb))))))

(defun leff-math-div (a b &optional default)
  "Return the exact Calc quotient A / B.
If B is zero, return DEFAULT (which defaults to nil) instead of failing."
  (leff-math--with-calc-env
    (let ((ca (leff-math--coerce a))
          (cb (leff-math--coerce b)))
      (if (math-zerop cb)
          default
        (math-normalize
         (let ((calc-internal-prec (+ calc-internal-prec leff-math--guard-digits)))
           (math-div ca cb)))))))

(defun leff-math-sum (list)
  "Return the exact Calc sum of all elements in LIST.
Returns 0 when LIST is empty."
  (leff-math--with-calc-env
    (math-normalize
     (let ((calc-internal-prec (+ calc-internal-prec leff-math--guard-digits))
           (acc 0))
       (dolist (item list acc)
         (setq acc (math-add acc (leff-math--coerce item))))))))

(defun leff-math-abs (a)
  "Return the absolute value of A as a Calc number."
  (leff-math--with-calc-env
    (math-normalize (math-abs (leff-math--coerce a)))))

(defun leff-math-neg (a)
  "Return the arithmetic negation of A as a Calc number."
  (leff-math--with-calc-env
    (math-normalize (math-neg (leff-math--coerce a)))))

(defun leff-math-min (a b)
  "Return the smaller of A and B as a Calc number."
  (leff-math--with-calc-env
    (math-normalize (math-min (leff-math--coerce a)
                              (leff-math--coerce b)))))

(defun leff-math-max (a b)
  "Return the larger of A and B as a Calc number."
  (leff-math--with-calc-env
    (math-normalize (math-max (leff-math--coerce a)
                              (leff-math--coerce b)))))

;;; Comparisons and Predicates

(defun leff-math-cmp (a b)
  "Compare A and B numerically.
Returns -1 if A < B, 0 if A = B, or 1 if A > B."
  (leff-math--with-calc-env
    (let* ((ca (leff-math--coerce a))
           (cb (leff-math--coerce b))
           (res (math-compare ca cb)))
      (unless (memq res '(-1 0 1))
        (error "%s" (leff-t 'math-err-compare-undefined)))
      res)))

(defun leff-math-equal-p (a b)
  "Return non-nil if A and B are numerically equal."
  (= (leff-math-cmp a b) 0))

(defun leff-math-zero-p (a)
  "Return t if A is numerically zero, nil otherwise."
  (leff-math--with-calc-env
    (not (null (math-zerop (leff-math--coerce a))))))

(defun leff-math-neg-p (a)
  "Return t if A is strictly negative (< 0), nil otherwise."
  (leff-math--with-calc-env
    (let ((ca (leff-math--coerce a)))
      (and (not (math-zerop ca))
           (not (null (math-negp ca)))))))

(defun leff-math-pos-p (a)
  "Return t if A is strictly positive (> 0), nil otherwise."
  (leff-math--with-calc-env
    (let ((ca (leff-math--coerce a)))
      (and (not (math-zerop ca))
           (not (null (math-posp ca)))))))

;;; Percentages and Financial Ratios

(defun leff-math-percent (part total &optional default)
  "Compute the exact percentage (PART / TOTAL) * 100 as a Calc number.
Returns DEFAULT (nil if omitted) when TOTAL is zero."
  (leff-math--with-calc-env
    (let ((cpart (leff-math--coerce part))
          (ctotal (leff-math--coerce total)))
      (if (math-zerop ctotal)
          default
        (math-normalize
         (let ((calc-internal-prec (+ calc-internal-prec leff-math--guard-digits)))
           (math-div (math-mul cpart 100) ctotal)))))))

(defun leff-math-percent-of (amount rate)
  "Return RATE percent of AMOUNT, i.e. AMOUNT * RATE / 100."
  (leff-math--with-calc-env
    (let ((camt (leff-math--coerce amount))
          (crate (leff-math--coerce rate)))
      (math-normalize
       (let ((calc-internal-prec (+ calc-internal-prec leff-math--guard-digits)))
         (math-div (math-mul camt crate) 100))))))

(defun leff-math-percent-change (old-val new-val &optional default)
  "Compute exact percentage change ((NEW-VAL - OLD-VAL) / OLD-VAL) * 100.
Returns DEFAULT (nil if omitted) when OLD-VAL is zero."
  (leff-math--with-calc-env
    (let ((cold (leff-math--coerce old-val))
          (cnew (leff-math--coerce new-val)))
      (if (math-zerop cold)
          default
        (math-normalize
         (let ((calc-internal-prec (+ calc-internal-prec leff-math--guard-digits)))
           (math-div (math-mul (math-sub cnew cold) 100) cold)))))))

(defun leff-math-ratio (numerator denominator &optional default decimals)
  "Compute a safe financial reporting ratio NUMERATOR / DENOMINATOR.
Returns DEFAULT (nil if omitted) when either argument is nil, cannot be
parsed, or DENOMINATOR is zero.  When DECIMALS is a non-negative integer,
the resulting Calc number is rounded to DECIMALS fractional digits."
  (if (or (null numerator) (null denominator))
      default
    (let ((cnum (leff-math-parse numerator t))
          (cden (leff-math-parse denominator t)))
      (if (or (null cnum) (null cden) (leff-math-zero-p cden))
          default
        (let ((raw (leff-math-div cnum cden default)))
          (if (null decimals)
              raw
            (leff-math-round raw decimals)))))))

;;; Asset Depreciation via Calc Financial Extensions (`calc-ext` / `calc-fin`)

(defun leff-math--canonical-depreciation-method (method)
  "Normalize depreciation METHOD symbol to its canonical keyword."
  (cond
   ((or (null method) (eq method 'straight-line) (eq method 'sln))
    'straight-line)
   ((or (eq method 'sum-of-years) (eq method 'syd))
    'sum-of-years)
   ((or (eq method 'declining) (eq method 'ddb))
    'declining)
   (t
    (error "%s" (leff-t 'math-err-unknown-depreciation-method
                        (format "%S" method))))))

(defun leff-math-depreciation (cost salvage life period &optional method)
  "Calculate asset depreciation and residual value using Calc (`calc-ext').

Arguments:
  COST    — initial acquisition cost (>= 0).
  SALVAGE — expected salvage value at end of life (0 <= SALVAGE <= COST).
  LIFE    — useful life in periods (positive integer >= 1).
  PERIOD  — period index (integer >= 0; 0 means before depreciation begins,
            values > LIFE return zero period depreciation and fully
            accumulated depreciation).
  METHOD  — depreciation method symbol (default `straight-line'):
            * `straight-line' (or `sln') — Calc `sln' linear depreciation.
            * `sum-of-years'  (or `syd') — Calc `syd' sum-of-years'-digits.
            * `declining'     (or `ddb') — Calc `ddb' double-declining balance.

Returns a plist of exact Calc numbers:
  `:book-value'   — residual book value at the end of PERIOD.
  `:depreciation' — depreciation expense for PERIOD.
  `:accumulated'  — cumulative depreciation from period 1 through PERIOD.
  `:method'       — canonical method symbol used.
  `:period'       — integer period index."
  (let ((canon-method (leff-math--canonical-depreciation-method method))
        (life-int (leff-math--to-exact-integer life nil))
        (period-int (leff-math--to-exact-integer period t)))
    (leff-math--with-calc-env
      (let ((c-cost (leff-math--coerce cost))
            (c-salv (leff-math--coerce salvage)))
        (when (or (math-negp c-cost) (math-negp c-salv))
          (error "%s" (leff-t 'math-err-invalid-depreciation
                              (leff-math-format c-cost)
                              (leff-math-format c-salv)
                              life-int
                              period-int)))
        (when (= (math-compare c-salv c-cost) 1)
          (error "%s" (leff-t 'math-err-salvage-exceeds-cost
                              (leff-math-format c-salv)
                              (leff-math-format c-cost))))
        (let ((period-depr 0)
              (accum 0)
              (book-value c-cost))
          (when (> period-int 0)
            (let ((calc-internal-prec
                   (+ calc-internal-prec leff-math--guard-digits)))
              (let* ((c-life (leff-math--int-to-calc life-int))
                     (base (math-sub c-cost c-salv))
                     (eff-period (min period-int life-int)))
                (cond
                 ((eq canon-method 'straight-line)
                  (let ((annual (calcFunc-sln c-cost c-salv c-life)))
                    (unless (leff-math-number-p annual)
                      (error "%s" (leff-t 'math-err-depreciation-eval-failed)))
                    (setq period-depr (if (<= period-int life-int) annual 0))
                    (setq accum (if (>= period-int life-int)
                                    base
                                  (math-mul annual (leff-math--int-to-calc eff-period))))))
                 ((eq canon-method 'sum-of-years)
                  (let ((p 1))
                    (while (<= p eff-period)
                      (let ((step (calcFunc-syd c-cost c-salv c-life
                                                (leff-math--int-to-calc p))))
                        (unless (leff-math-number-p step)
                          (error "%s" (leff-t 'math-err-depreciation-eval-failed)))
                        (setq accum (math-add accum step))
                        (when (= p period-int)
                          (setq period-depr step)))
                      (setq p (1+ p))))
                  (when (>= period-int life-int)
                    (setq accum base))
                  (when (> period-int life-int)
                    (setq period-depr 0)))
                 ((eq canon-method 'declining)
                  (let ((p 1))
                    (while (<= p eff-period)
                      (let ((step (calcFunc-ddb c-cost c-salv c-life
                                                (leff-math--int-to-calc p))))
                        (unless (leff-math-number-p step)
                          (error "%s" (leff-t 'math-err-depreciation-eval-failed)))
                        (setq accum (math-add accum step))
                        (when (= p period-int)
                          (setq period-depr step)))
                      (setq p (1+ p))))
                  (when (> period-int life-int)
                    (setq period-depr 0))))
                ;; Guard against last-digit rounding pushing book value below salvage.
                (when (= (math-compare accum base) 1)
                  (setq accum base))
                (setq book-value (math-sub c-cost accum))
                (when (= (math-compare book-value c-salv) -1)
                  (setq book-value c-salv)))))
          (list :book-value (math-normalize book-value)
                :depreciation (math-normalize period-depr)
                :accumulated (math-normalize accum)
                :method canon-method
                :period period-int))))))

(provide 'leff-math)

;;; leff-math.el ends here
