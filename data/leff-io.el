;;; leff-io.el --- Unified import/export pipeline and format registry for LEFF -*- lexical-binding: t; -*-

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

;; Unified import and export pipeline for LEFF with a pluggable format
;; registry (`leff-io-register-format').
;;
;; Built-in first-tier formats (zero external dependencies):
;;   - `csv'      : RFC 4180 compliant parser/emitter with configurable `,`/`;`
;;                  delimiters and bank statement column mapping.
;;   - `tsv'      : Tab-separated values parser/emitter.
;;   - `hledger'  : Native `.journal' import/export backed by
;;                  `leff-hledger-parser' and `leff-hledger-writer'.
;;   - `org'      : Org-mode tables and headline/property trees.
;;   - `markdown' : GitHub Flavored Markdown (GFM) tables.
;;   - `json'     : Built-in `json.el' structured table and transaction I/O.
;;
;; Extensible external-converter formats (seamlessly registered):
;;   - `odt', `ods', `pdf' via Org's `org-odt-convert' / LibreOffice / Pandoc
;;     when installed on the host system.
;;
;; All monetary arithmetic uses exact `leff-math' (Calc) numbers without
;; native Emacs Lisp binary floating-point calculations.  All vault storage
;; helpers operate strictly through `leff-vault'.  All user-facing strings
;; are localized via `leff-i18n'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)
(require 'org)
(require 'leff-i18n)
(require 'leff-math)
(require 'leff-time)
(require 'leff-sec)
(require 'leff-vault)
(require 'leff-hledger-parser)
(require 'leff-hledger-writer)

(declare-function org-odt-export-to-odt "ox-odt"
                  (&optional async subtreep visible-only ext-plist))
(declare-function org-odt-convert "ox-odt"
                  (&optional in-file out-fmt open))

;;; Localization

(leff-i18n-register-dict
 'en
 '((io-err-unknown-format . "LEFF I/O: unknown format \"%s\"")
   (io-err-no-import . "LEFF I/O: format \"%s\" does not support import")
   (io-err-no-export . "LEFF I/O: format \"%s\" does not support export")
   (io-err-invalid-format-sym . "LEFF I/O: format identifier must be a non-nil symbol: %S")
   (io-err-invalid-handler . "LEFF I/O: format handler must be a function or nil: %S")
   (io-err-invalid-json . "LEFF I/O: failed to parse JSON: %s")
   (io-err-invalid-table . "LEFF I/O: invalid table structure for export")
   (io-err-invalid-date . "LEFF I/O: invalid date value \"%s\"")
   (io-err-invalid-amount . "LEFF I/O: invalid numeric amount \"%s\"")
   (io-err-no-converter . "LEFF I/O: no external converter (LibreOffice/org-odt-convert or Pandoc) available for format \"%s\"")
   (io-err-converter-failed . "LEFF I/O: external converter failed for format \"%s\": %s")
   (io-err-vault-not-found . "LEFF I/O: vault file not found: %s")
   (io-fmt-csv . "CSV (Comma/Semicolon Separated)")
   (io-fmt-tsv . "TSV (Tab Separated)")
   (io-fmt-hledger . "hledger Journal (.journal)")
   (io-fmt-org . "Org Mode (Tables & Trees)")
   (io-fmt-markdown . "Markdown (GFM Table)")
   (io-fmt-json . "JSON")
   (io-fmt-odt . "OpenDocument Text (.odt)")
   (io-fmt-ods . "OpenDocument Spreadsheet (.ods)")
   (io-fmt-pdf . "PDF Document (.pdf)")
   (io-col-date . "Date")
   (io-col-date2 . "Date2")
   (io-col-status . "Status")
   (io-col-code . "Code")
   (io-col-description . "Description")
   (io-col-account . "Account")
   (io-col-amount . "Amount")
   (io-col-commodity . "Commodity")
   (io-col-comment . "Comment")
   (io-col-tags . "Tags")))

(leff-i18n-register-dict
 'ru
 '((io-err-unknown-format . "LEFF I/O: неизвестный формат «%s»")
   (io-err-no-import . "LEFF I/O: формат «%s» не поддерживает импорт")
   (io-err-no-export . "LEFF I/O: формат «%s» не поддерживает экспорт")
   (io-err-invalid-format-sym . "LEFF I/O: идентификатор формата должен быть символом: %S")
   (io-err-invalid-handler . "LEFF I/O: обработчик формата должен быть функцией или nil: %S")
   (io-err-invalid-json . "LEFF I/O: ошибка разбора JSON: %s")
   (io-err-invalid-table . "LEFF I/O: некорректная структура таблицы для экспорта")
   (io-err-invalid-date . "LEFF I/O: некорректная дата «%s»")
   (io-err-invalid-amount . "LEFF I/O: некорректная сумма «%s»")
   (io-err-no-converter . "LEFF I/O: отсутствует внешний конвертер (LibreOffice/org-odt-convert или Pandoc) для формата «%s»")
   (io-err-converter-failed . "LEFF I/O: сбой внешнего конвертера для формата «%s»: %s")
   (io-err-vault-not-found . "LEFF I/O: файл не найден в хранилище: %s")
   (io-fmt-csv . "CSV (разделитель , или ;)")
   (io-fmt-tsv . "TSV (разделитель табуляция)")
   (io-fmt-hledger . "Журнал hledger (.journal)")
   (io-fmt-org . "Org Mode (таблицы и деревья)")
   (io-fmt-markdown . "Markdown (таблицы GFM)")
   (io-fmt-json . "JSON")
   (io-fmt-odt . "Документ OpenDocument (.odt)")
   (io-fmt-ods . "Таблица OpenDocument (.ods)")
   (io-fmt-pdf . "Документ PDF (.pdf)")
   (io-col-date . "Дата")
   (io-col-date2 . "Дата 2")
   (io-col-status . "Статус")
   (io-col-code . "Код")
   (io-col-description . "Описание")
   (io-col-account . "Счёт")
   (io-col-amount . "Сумма")
   (io-col-commodity . "Валюта")
   (io-col-comment . "Комментарий")
   (io-col-tags . "Теги")))

;;; Errors

(define-error 'leff-io-error
  "LEFF I/O error")

(define-error 'leff-io-format-error
  "LEFF I/O format error"
  'leff-io-error)

(define-error 'leff-io-parse-error
  "LEFF I/O parse error"
  'leff-io-error)

(define-error 'leff-io-converter-error
  "LEFF I/O external converter error"
  'leff-io-error)

;;; Customization

(defgroup leff-io nil
  "Unified import/export pipeline for LEFF."
  :group 'leff
  :prefix "leff-io-")

(defcustom leff-io-csv-delimiter ","
  "Default field delimiter used for CSV export (typically \",\" or \";\")."
  :type '(choice (const :tag "Comma (,)" ",")
                 (const :tag "Semicolon (;)" ";")
                 (string :tag "Custom single-char delimiter"))
  :group 'leff-io)

(defcustom leff-io-csv-crlf nil
  "When non-nil, use RFC 4180 CRLF line endings when exporting CSV."
  :type 'boolean
  :group 'leff-io)

(defcustom leff-io-default-bank-account "Assets:Bank"
  "Default primary account assigned to imported bank statement rows."
  :type 'string
  :group 'leff-io)

(defcustom leff-io-default-expense-account "Expenses:Uncategorized"
  "Default offset account for negative (outflow) imported bank rows."
  :type 'string
  :group 'leff-io)

(defcustom leff-io-default-income-account "Income:Uncategorized"
  "Default offset account for positive (inflow) imported bank rows."
  :type 'string
  :group 'leff-io)

(defcustom leff-io-libreoffice-program nil
  "Optional explicit path to LibreOffice (`soffice' / `libreoffice').
When nil, `leff-io' searches `exec-path' automatically."
  :type '(choice (const :tag "Auto-detect" nil)
                 (file :tag "Executable path"))
  :group 'leff-io)

(defcustom leff-io-pandoc-program nil
  "Optional explicit path to the `pandoc' executable.
When nil, `leff-io' searches `exec-path' automatically."
  :type '(choice (const :tag "Auto-detect" nil)
                 (file :tag "Executable path"))
  :group 'leff-io)

;;; Format Registry

(defvar leff-io--formats (make-hash-table :test 'eq)
  "Registry mapping format symbols to specification plists.
Each entry is a plist with keys:
  `:symbol'    - format symbol (e.g. `csv', `tsv', `org', `json')
  `:import-fn' - function `(text &optional options)' or nil
  `:export-fn' - function `(data &optional options)' or nil
  `:meta'      - optional metadata plist (extensions, label key, etc.).")

(defun leff-io--normalize-format-sym (format)
  "Normalize FORMAT symbol or string into a lowercase symbol."
  (cond
   ((and (symbolp format) (not (memq format '(nil t))))
    (intern (downcase (symbol-name format))))
   ((and (stringp format) (not (string-empty-p (string-trim format))))
    (intern (downcase (string-trim format))))
   (t
    (signal 'leff-io-format-error
            (list (leff-t 'io-err-invalid-format-sym format))))))

(defun leff-io-register-format (sym import-fn export-fn &optional meta)
  "Register I/O format SYM in the LEFF format registry.
IMPORT-FN is a function `(TEXT &optional OPTIONS)' (or nil if import is
not supported).  EXPORT-FN is a function `(DATA &optional OPTIONS)' (or
nil if export is not supported).  Optional META is a plist of metadata
such as `:extensions', `:label-key', `:tx-import-fn', `:tx-export-fn',
and `:external-p'.

Returns the registered format specification plist."
  (let ((canon (leff-io--normalize-format-sym sym)))
    (unless (or (null import-fn) (functionp import-fn))
      (signal 'leff-io-format-error
              (list (leff-t 'io-err-invalid-handler import-fn))))
    (unless (or (null export-fn) (functionp export-fn))
      (signal 'leff-io-format-error
              (list (leff-t 'io-err-invalid-handler export-fn))))
    (let ((spec (list :symbol canon
                      :import-fn import-fn
                      :export-fn export-fn
                      :meta (copy-sequence (or meta nil)))))
      (puthash canon spec leff-io--formats)
      spec)))

(defun leff-io-unregister-format (sym)
  "Remove format SYM from the LEFF format registry."
  (remhash (leff-io--normalize-format-sym sym) leff-io--formats))

(defun leff-io-get-format (sym)
  "Return the registered format specification plist for SYM, or nil."
  (gethash (leff-io--normalize-format-sym sym) leff-io--formats))

(defun leff-io-format-supported-p (sym)
  "Return non-nil if format SYM is registered in `leff-io'."
  (not (null (leff-io-get-format sym))))

(defun leff-io-list-formats ()
  "Return a sorted list of registered format symbols."
  (sort (hash-table-keys leff-io--formats)
        (lambda (a b) (string< (symbol-name a) (symbol-name b)))))

(defun leff-io-format-label (sym)
  "Return a localized human-readable label for format SYM."
  (let* ((spec (leff-io-get-format sym))
         (meta (plist-get spec :meta))
         (key (plist-get meta :label-key)))
    (if key
        (leff-t key)
      (upcase (symbol-name (leff-io--normalize-format-sym sym))))))

(defun leff-io-detect-format (filename-or-text)
  "Guess a registered format symbol from FILENAME-OR-TEXT.
Checks known file extensions first, then falls back to lightweight content
inspection.  Returns a format symbol or nil if unrecognized."
  (when (and (stringp filename-or-text)
             (not (string-empty-p (string-trim filename-or-text))))
    (let* ((raw (string-trim filename-or-text))
           (has-newline (string-match-p "\n" raw))
           (ext (unless has-newline
                  (let ((e (file-name-extension raw)))
                    (when e (downcase e)))))
           (found nil))
      (when ext
        (maphash
         (lambda (sym spec)
           (unless found
             (let ((exts (plist-get (plist-get spec :meta) :extensions)))
               (when (member ext exts)
                 (setq found sym)))))
         leff-io--formats))
      (or found
          (cond
           ((string-match-p "\\`[ \t\r\n]*[\\[{]" raw) 'json)
           ((string-match-p "\\`[0-9]\\{4\\}[-/.][0-9]\\{1,2\\}[-/.][0-9]\\{1,2\\}" raw)
            'hledger)
           ((or (string-match-p "^[ \t]*|[ \t]*-+[+|-]*|[ \t]*$" raw)
                (string-match-p "^\\*+[ \t]+" raw))
            'org)
           ((string-match-p "^|?[ \t]*:?---+:?[ \t]*|" raw) 'markdown)
           ((string-match-p "\t" (car (split-string raw "\r?\n"))) 'tsv)
           ((string-match-p "[,;]" (car (split-string raw "\r?\n"))) 'csv)
           (t nil))))))

;;; Generic Helpers (Strings, Values, Dates, Amounts)

(defun leff-io--normalize-newlines (text)
  "Strip optional UTF-8 BOM and normalize CRLF/CR newlines in TEXT."
  (let* ((s (or text ""))
         (clean (if (and (> (length s) 0) (= (aref s 0) #xfeff))
                    (substring s 1)
                  s)))
    (replace-regexp-in-string "\r\n?" "\n" clean)))

(defun leff-io--cell-to-string (val)
  "Convert table cell VAL into a clean UTF-8 string without binary floats."
  (cond
   ((null val) "")
   ((eq val :json-false) "false")
   ((eq val t) "true")
   ((stringp val) val)
   ((integerp val) (number-to-string val))
   ((leff-math-number-p val)
    (leff-io--calc-to-plain-string val))
   ((floatp val)
    ;; External data safeguard: convert via exact shortest decimal string
    ;; and normalize through `leff-math' rather than keeping a float.
    (leff-io--calc-to-plain-string
     (leff-math-parse (number-to-string val))))
   ((symbolp val) (symbol-name val))
   (t (format "%s" val))))

(defun leff-io--calc-to-plain-string (calc-val &optional min-decimals)
  "Format Calc number CALC-VAL as a plain decimal string without loss."
  (let* ((num (if (leff-math-zero-p calc-val)
                  (leff-math-parse "0")
                calc-val))
         (min-dec (if (integerp min-decimals) (max 0 min-decimals) 0))
         (raw
          (cond
           ((or (integerp num)
                (and (consp num) (memq (car num) '(bigpos bigneg))))
            (leff-math-format num min-dec "" "."))
           ((and (consp num) (eq (car num) 'float))
            (let* ((exp (nth 2 num))
                   (raw-dec (if (< exp 0) (- exp) 0)))
              (leff-math-format num (max raw-dec min-dec) "" ".")))
           (t
            (leff-math-format num (max 6 min-dec) "" ".")))))
    (if (not (string-match "\\`\\(-?[0-9]+\\)\\.\\([0-9]+\\)\\'" raw))
        raw
      (let ((int-part (match-string 1 raw))
            (frac-part (match-string 2 raw)))
        (while (and (> (length frac-part) min-dec)
                    (string-suffix-p "0" frac-part))
          (setq frac-part (substring frac-part 0 (1- (length frac-part)))))
        (if (string-empty-p frac-part)
            int-part
          (concat int-part "." frac-part))))))

(defun leff-io--value-to-calc (val &optional decimal-mark)
  "Coerce VAL (string, integer, Calc number, or JSON number) to a Calc number.
Returns nil if VAL is empty or cannot be parsed."
  (cond
   ((null val) nil)
   ((leff-math-number-p val) val)
   ((integerp val) (leff-math-parse val))
   ((floatp val) (leff-math-parse (number-to-string val) t))
   ((stringp val)
    (let ((s (string-trim val)))
      (unless (string-empty-p s)
        (let ((parsed-amt (leff-hledger-parse-amount s decimal-mark)))
          (if parsed-amt
              (car parsed-amt)
            (leff-math-parse s t))))))
   (t nil)))

(defun leff-io--parse-amount-and-commodity (val &optional decimal-mark)
  "Parse VAL into `(CALC-AMOUNT . COMMODITY)', or nil if invalid."
  (cond
   ((null val) nil)
   ((leff-math-number-p val) (cons val ""))
   ((integerp val) (cons (leff-math-parse val) ""))
   ((floatp val)
    (let ((c (leff-math-parse (number-to-string val) t)))
      (when c (cons c ""))))
   ((stringp val)
    (let ((s (replace-regexp-in-string "\u2212" "-" (string-trim val))))
      (unless (string-empty-p s)
        ;; Handle accounting negative parentheses like "(125.50)" or "($125.50)".
        (let ((paren-neg nil))
          (when (and (>= (length s) 3)
                     (= (aref s 0) ?\()
                     (= (aref s (1- (length s))) ?\)))
            (setq paren-neg t
                  s (string-trim (substring s 1 (1- (length s))))))
          (let ((parsed (leff-hledger-parse-amount s decimal-mark)))
            (unless parsed
              (let ((c (leff-math-parse s t)))
                (when c
                  (setq parsed (cons c "")))))
            (when parsed
              (if paren-neg
                  (cons (leff-math-neg (leff-math-abs (car parsed))) (cdr parsed))
                parsed)))))))
   (t nil)))

(defun leff-io--parse-flexible-date (raw &optional date-format)
  "Parse bank/table date string RAW into canonical ISO \"YYYY-MM-DD\", or nil.
Supports:
  - ISO: `YYYY-MM-DD', `YYYY/MM/DD', `YYYY.MM.DD', `YYYY-MM-DDTHH:MM:SS...'
  - Compact: `YYYYMMDD'
  - Day-first (`dmy', default for ambiguous): `DD.MM.YYYY', `DD/MM/YYYY', `DD-MM-YYYY'
  - Month-first (`mdy'): `MM/DD/YYYY', `MM-DD-YYYY', `MM.DD.YYYY'.
Optional DATE-FORMAT may be `iso', `dmy', `mdy', or nil (auto)."
  (cond
   ((null raw) nil)
   ((leff-time-valid-date-p raw)
    (leff-time-format-date raw))
   ((stringp raw)
    (let ((s (string-trim raw)))
      ;; Strip trailing time component if present (e.g. "2026-03-10T14:22:00Z"
      ;; or "10.03.2026 09:15:00").
      (when (string-match "\\`\\([^T \t]+\\)[T \t]+[0-9]\\{1,2\\}:[0-9]\\{2\\}" s)
        (setq s (match-string 1 s)))
      (let ((y nil) (m nil) (d nil))
        (cond
         ;; YYYY-MM-DD / YYYY/MM/DD / YYYY.MM.DD
         ((string-match
           "\\`\\([0-9]\\{4\\}\\)[-/.]\\([0-9]\\{1,2\\}\\)[-/.]\\([0-9]\\{1,2\\}\\)\\'"
           s)
          (setq y (string-to-number (match-string 1 s))
                m (string-to-number (match-string 2 s))
                d (string-to-number (match-string 3 s))))
         ;; YYYYMMDD
         ((string-match
           "\\`\\([0-9]\\{4\\}\\)\\([0-9]\\{2\\}\\)\\([0-9]\\{2\\}\\)\\'"
           s)
          (setq y (string-to-number (match-string 1 s))
                m (string-to-number (match-string 2 s))
                d (string-to-number (match-string 3 s))))
         ;; DD.MM.YYYY or MM/DD/YYYY
         ((string-match
           "\\`\\([0-9]\\{1,2\\}\\)[-/.]\\([0-9]\\{1,2\\}\\)[-/.]\\([0-9]\\{4\\}\\)\\'"
           s)
          (let ((a (string-to-number (match-string 1 s)))
                (b (string-to-number (match-string 2 s)))
                (yr (string-to-number (match-string 3 s))))
            (setq y yr)
            (cond
             ((eq date-format 'mdy)
              (setq m a d b))
             ((eq date-format 'dmy)
              (setq d a m b))
             ((> a 12)
              (setq d a m b))
             ((> b 12)
              (setq m a d b))
             (t
              ;; Default to DMY when ambiguous unless MDY was requested.
              (setq d a m b))))))
        (when (and y m d)
          (let ((parsed (leff-time-parse-date (format "%04d-%02d-%02d" y m d) t)))
            (when (and parsed (leff-time-valid-date-p parsed))
              (leff-time-format-date parsed)))))))
   (t nil)))

(defun leff-io--extract-table-parts (data)
  "Extract `(HEADERS . ROWS)' from DATA.
DATA may be a plist `(:headers H :rows R)', an alist `((headers . H) (rows . R))',
or a list of rows (first row treated as headers when `:headers' is absent)."
  (cond
   ((and (listp data) (plist-member data :headers))
    (cons (plist-get data :headers) (plist-get data :rows)))
   ((and (listp data) (consp (car-safe data)) (assq 'headers data))
    (cons (cdr (assq 'headers data)) (cdr (assq 'rows data))))
   ((and (listp data) (consp data) (listp (car data)))
    (cons (car data) (cdr data)))
   (t
    (signal 'leff-io-format-error
            (list (leff-t 'io-err-invalid-table))))))

(defun leff-io--tx-list-p (data)
  "Return non-nil if DATA is a `leff-journal' or non-empty list of `leff-tx'."
  (or (leff-journal-p data)
      (and (listp data)
           (consp data)
           (cl-every #'leff-tx-p data))))

(defun leff-io--normalize-tx-list (data)
  "Extract a list of `leff-tx' structs from DATA (`leff-journal' or list)."
  (cond
   ((leff-journal-p data) (leff-journal-transactions data))
   ((leff-tx-p data) (list data))
   ((listp data) data)
   (t nil)))

(defun leff-io--format-tags-string (tags)
  "Format tag alist TAGS into a comma-separated `key:val' string."
  (let ((parts nil))
    (dolist (pair tags)
      (when (consp pair)
        (let ((k (format "%s" (car pair)))
              (v (cdr pair)))
          (push (if (and v (not (string-empty-p (format "%s" v))))
                    (format "%s:%s" k v)
                  (format "%s:" k))
                parts))))
    (mapconcat #'identity (nreverse parts) ", ")))

;;; CSV (RFC 4180) Parser & Exporter

(defun leff-io--resolve-csv-delimiter-char (delimiter text)
  "Resolve DELIMITER option (char, string, nil, or `auto') to a character.
When DELIMITER is `auto', inspects the first non-empty line of TEXT to
choose between `,' and `;'."
  (cond
   ((characterp delimiter) delimiter)
   ((and (stringp delimiter) (> (length delimiter) 0))
    (aref delimiter 0))
   ((eq delimiter 'auto)
    (let* ((norm (leff-io--normalize-newlines text))
           (lines (split-string norm "\n" t))
           (first-line (or (car lines) ""))
           (commas 0)
           (semis 0)
           (in-q nil)
           (len (length first-line))
           (i 0))
      (while (< i len)
        (let ((ch (aref first-line i)))
          (cond
           ((= ch ?\") (setq in-q (not in-q)))
           ((and (not in-q) (= ch ?,)) (setq commas (1+ commas)))
           ((and (not in-q) (= ch ?\;)) (setq semis (1+ semis)))))
        (setq i (1+ i)))
      (if (and (> semis 0) (> semis commas)) ?\; ?,)))
   ((and (stringp leff-io-csv-delimiter) (> (length leff-io-csv-delimiter) 0))
    (aref leff-io-csv-delimiter 0))
   (t ?,)))

(defun leff-io-parse-csv (text &optional delimiter)
  "Parse RFC 4180 CSV string TEXT into a list of rows (lists of strings).
DELIMITER may be a character, single-character string (`\",\"' or `\";\"'),
symbol `auto' (auto-detect `,` vs `;` from header line), or nil (uses
`leff-io-csv-delimiter').

Properly handles quoted fields containing delimiters, embedded newlines,
and escaped double quotes (`\"\"')."
  (let* ((s (leff-io--normalize-newlines text))
         (delim-ch (leff-io--resolve-csv-delimiter-char delimiter s))
         (len (length s))
         (i 0)
         (rows nil)
         (current-row nil)
         (cell-chars nil)
         (in-quote nil)
         (field-started nil))
    (while (< i len)
      (let ((ch (aref s i)))
        (cond
         (in-quote
          (if (= ch ?\")
              (if (and (< (1+ i) len) (= (aref s (1+ i)) ?\"))
                  (progn
                    (push ?\" cell-chars)
                    (setq i (+ i 2)))
                (setq in-quote nil
                      i (1+ i)))
            (push ch cell-chars)
            (setq i (1+ i))))
         ((and (= ch ?\") (null cell-chars) (not field-started))
          (setq in-quote t
                field-started t
                i (1+ i)))
         ((= ch delim-ch)
          (push (apply #'string (nreverse cell-chars)) current-row)
          (setq cell-chars nil
                field-started nil
                i (1+ i))
          ;; If delimiter is immediately followed by newline or EOF, record
          ;; the trailing empty field on row termination.
          (when (or (= i len) (= (aref s i) ?\n))
            (setq field-started t)))
         ((= ch ?\n)
          (when (or current-row cell-chars field-started)
            (push (apply #'string (nreverse cell-chars)) current-row)
            (push (nreverse current-row) rows))
          (setq current-row nil
                cell-chars nil
                field-started nil
                i (1+ i)))
         (t
          (push ch cell-chars)
          (setq field-started t
                i (1+ i))))))
    (when (or current-row cell-chars field-started)
      (push (apply #'string (nreverse cell-chars)) current-row)
      (push (nreverse current-row) rows))
    (nreverse rows)))

(defun leff-io--csv-escape-field (str delim-str)
  "Escape STR according to RFC 4180 for DELIM-STR."
  (if (or (string-match-p (regexp-quote delim-str) str)
          (string-match-p "[\"\r\n]" str))
      (concat "\"" (replace-regexp-in-string "\"" "\"\"" str t t) "\"")
    str))

(defun leff-io-format-csv (headers rows &optional options)
  "Format HEADERS and ROWS into an RFC 4180 CSV string.
Optional OPTIONS plist keys:
  `:delimiter' - field delimiter string or char (default `leff-io-csv-delimiter')
  `:crlf'      - non-nil to emit CRLF line endings (default `leff-io-csv-crlf')."
  (let* ((delim-opt (plist-get options :delimiter))
         (delim-str (cond
                     ((characterp delim-opt) (char-to-string delim-opt))
                     ((and (stringp delim-opt) (> (length delim-opt) 0))
                      (substring delim-opt 0 1))
                     (t leff-io-csv-delimiter)))
         (eol (if (if (plist-member options :crlf)
                      (plist-get options :crlf)
                    leff-io-csv-crlf)
                  "\r\n"
                "\n"))
         (all-rows (if headers (cons headers rows) rows))
         (formatted-lines nil))
    (dolist (row all-rows)
      (let ((cells (mapcar (lambda (c)
                             (leff-io--csv-escape-field
                              (leff-io--cell-to-string c) delim-str))
                           row)))
        (push (mapconcat #'identity cells delim-str) formatted-lines)))
    (if formatted-lines
        (concat (mapconcat #'identity (nreverse formatted-lines) eol) eol)
      "")))

(defun leff-io--rows-to-table (raw-rows &optional options)
  "Convert RAW-ROWS list into a canonical `(:headers H :rows R)' table plist.
Respects OPTIONS `:skip-lines' (integer) and `:has-header' (default t)."
  (let* ((skip (or (plist-get options :skip-lines) 0))
         (trimmed-rows (if (> skip 0) (nthcdr skip raw-rows) raw-rows))
         (has-header (if (plist-member options :has-header)
                         (plist-get options :has-header)
                       t)))
    (cond
     ((null trimmed-rows)
      (list :headers nil :rows nil))
     (has-header
      (list :headers (mapcar #'string-trim (car trimmed-rows))
            :rows (cdr trimmed-rows)))
     (t
      (let* ((width (apply #'max (mapcar #'length trimmed-rows)))
             (auto-headers (cl-loop for idx from 0 below width
                                    collect (format "col%d" idx))))
        (list :headers auto-headers :rows trimmed-rows))))))

(defun leff-io--import-csv (text &optional options)
  "Format handler: import CSV TEXT into a canonical table plist."
  (let* ((delim (if (plist-member options :delimiter)
                    (plist-get options :delimiter)
                  'auto))
         (rows (leff-io-parse-csv text delim)))
    (leff-io--rows-to-table rows options)))

(defun leff-io--export-csv (data &optional options)
  "Format handler: export table or transactions DATA to CSV."
  (if (leff-io--tx-list-p data)
      (let ((tbl (leff-io--txs-to-table (leff-io--normalize-tx-list data) options)))
        (leff-io-format-csv (plist-get tbl :headers) (plist-get tbl :rows) options))
    (let ((parts (leff-io--extract-table-parts data)))
      (leff-io-format-csv (car parts) (cdr parts) options))))

;;; TSV (Tab-Separated Values) Parser & Exporter

(defun leff-io--unquote-tsv-cell (cell)
  "Remove surrounding RFC-style quotes from CELL if cleanly wrapped."
  (if (and (>= (length cell) 2)
           (= (aref cell 0) ?\")
           (= (aref cell (1- (length cell))) ?\"))
      (let* ((inner (substring cell 1 (1- (length cell))))
             (len (length inner))
             (i 0)
             (valid t)
             (out nil))
        (while (and (< i len) valid)
          (let ((ch (aref inner i)))
            (if (= ch ?\")
                (if (and (< (1+ i) len) (= (aref inner (1+ i)) ?\"))
                    (progn
                      (push ?\" out)
                      (setq i (+ i 2)))
                  (setq valid nil))
              (push ch out)
              (setq i (1+ i)))))
        (if valid (apply #'string (nreverse out)) cell))
    cell))

(defun leff-io-parse-tsv (text &optional options)
  "Parse TSV string TEXT into a list of rows (lists of strings).
When OPTIONS contains `:rfc-quotes t', uses full RFC 4180 quote parsing
with tab delimiter; otherwise splits strictly on tab characters while
safely unquoting cleanly wrapped fields."
  (if (plist-get options :rfc-quotes)
      (leff-io-parse-csv text ?\t)
    (let* ((s (leff-io--normalize-newlines text))
           (lines (split-string s "\n"))
           (rows nil))
      (dolist (line lines)
        (unless (string-empty-p line)
          (let ((cells (mapcar #'leff-io--unquote-tsv-cell
                               (split-string line "\t" nil))))
            (push cells rows))))
      (nreverse rows))))

(defun leff-io-format-tsv (headers rows &optional options)
  "Format HEADERS and ROWS into a TSV string.
When OPTIONS contains `:quote t', uses RFC 4180 quoting; otherwise
replaces embedded tabs and newlines with spaces."
  (if (plist-get options :quote)
      (leff-io-format-csv headers rows (plist-put (copy-sequence options) :delimiter "\t"))
    (let ((all-rows (if headers (cons headers rows) rows))
          (lines nil))
      (dolist (row all-rows)
        (let ((cells (mapcar
                      (lambda (c)
                        (replace-regexp-in-string
                         "[\t\r\n]+" " " (leff-io--cell-to-string c)))
                      row)))
          (push (mapconcat #'identity cells "\t") lines)))
      (if lines
          (concat (mapconcat #'identity (nreverse lines) "\n") "\n")
        ""))))

(defun leff-io--import-tsv (text &optional options)
  "Format handler: import TSV TEXT into a canonical table plist."
  (leff-io--rows-to-table (leff-io-parse-tsv text options) options))

(defun leff-io--export-tsv (data &optional options)
  "Format handler: export table or transactions DATA to TSV."
  (if (leff-io--tx-list-p data)
      (let ((tbl (leff-io--txs-to-table (leff-io--normalize-tx-list data) options)))
        (leff-io-format-tsv (plist-get tbl :headers) (plist-get tbl :rows) options))
    (let ((parts (leff-io--extract-table-parts data)))
      (leff-io-format-tsv (car parts) (cdr parts) options))))

;;; Org Mode (Tables & Trees) Parser & Exporter

(defun leff-io--org-escape-cell (str)
  "Escape STR for safe placement inside an Org table cell."
  (let ((single-line (replace-regexp-in-string "[\r\n]+" " " str)))
    (replace-regexp-in-string "|" "\\\\vert{}" single-line t t)))

(defun leff-io--org-unescape-cell (str)
  "Unescape Org table cell STR back to plain text."
  (replace-regexp-in-string "\\\\vert{}" "|" (string-trim str) t t))

(defun leff-io--numeric-cell-p (val)
  "Return non-nil if cell VAL represents a numeric quantity for alignment."
  (or (integerp val)
      (leff-math-number-p val)
      (and (stringp val)
           (not (string-empty-p (string-trim val)))
           (not (null (string-match-p
                       "\\`[+-]?[0-9][0-9 ,._']*\\(?:[.,][0-9]+\\)?\\'"
                       (string-trim val)))))))

(defun leff-io-format-org-table (headers rows &optional options)
  "Format HEADERS and ROWS as an aligned ASCII Org-mode table string.
Optional OPTIONS plist keys:
  `:title'   - optional `#+TITLE:' header line
  `:name'    - optional `#+NAME:' line above the table."
  (let* ((num-cols (max (length headers)
                        (if rows (apply #'max (mapcar #'length rows)) 0)))
         (norm-headers (cl-loop for i from 0 below num-cols
                                collect (leff-io--org-escape-cell
                                         (leff-io--cell-to-string (nth i headers)))))
         (norm-rows (mapcar
                     (lambda (r)
                       (cl-loop for i from 0 below num-cols
                                collect (leff-io--org-escape-cell
                                         (leff-io--cell-to-string (nth i r)))))
                     rows))
         (widths (make-vector num-cols 1))
         (numeric-cols (make-vector num-cols t)))
    (dotimes (i num-cols)
      (aset widths i (max 1 (string-width (nth i norm-headers)))))
    (if (null rows)
        (dotimes (i num-cols) (aset numeric-cols i nil))
      (dolist (raw-r rows)
        (dotimes (i num-cols)
          (let ((raw-v (nth i raw-r)))
            (unless (or (null raw-v)
                        (and (stringp raw-v) (string-empty-p (string-trim raw-v)))
                        (leff-io--numeric-cell-p raw-v))
              (aset numeric-cols i nil)))))
      (dolist (r norm-rows)
        (dotimes (i num-cols)
          (aset widths i (max (aref widths i) (string-width (nth i r)))))))
    (cl-labels
        ((pad-cell (text width right-p)
           (let ((pad (max 0 (- width (string-width text)))))
             (if right-p
                 (concat (make-string pad ?\s) text)
               (concat text (make-string pad ?\s)))))
         (format-row (cells allow-right)
           (let ((parts nil))
             (dotimes (i num-cols)
               (push (concat " "
                             (pad-cell (nth i cells)
                                       (aref widths i)
                                       (and allow-right (aref numeric-cols i)))
                             " ")
                     parts))
             (concat "|" (mapconcat #'identity (nreverse parts) "|") "|"))))
      (let ((lines nil)
            (title (plist-get options :title))
            (tbl-name (plist-get options :name))
            (hline (concat "|"
                           (mapconcat
                            (lambda (i)
                              (make-string (+ (aref widths i) 2) ?-))
                            (number-sequence 0 (1- num-cols))
                            "+")
                           "|")))
        (when (and (stringp title) (not (string-empty-p title)))
          (push (concat "#+TITLE: " title) lines)
          (push "" lines))
        (when (and (stringp tbl-name) (not (string-empty-p tbl-name)))
          (push (concat "#+NAME: " tbl-name) lines))
        (when (> num-cols 0)
          (when headers
            (push (format-row norm-headers nil) lines)
            (push hline lines))
          (dolist (r norm-rows)
            (push (format-row r t) lines)))
        (if lines
            (concat (mapconcat #'identity (nreverse lines) "\n") "\n")
          "")))))

(defun leff-io--org-property-key (name)
  "Sanitize column or field NAME into a valid Org property drawer key."
  (let* ((clean (replace-regexp-in-string
                 "[^[:alnum:]_-]+" "_"
                 (upcase (string-trim (leff-io--cell-to-string name)))))
         (trimmed (replace-regexp-in-string "\\`_\\+|_+\\'" "" clean)))
    (if (string-empty-p trimmed) "FIELD" trimmed)))

(defun leff-io--org-sanitize-tag (tag)
  "Sanitize TAG string into an Org-mode headline tag token."
  (replace-regexp-in-string "[^[:alnum:]_@#%]+" "_" tag))

(defun leff-io-format-org-tree (data &optional options)
  "Format transactions or table DATA as an Org-mode headline tree.
Optional OPTIONS plist keys:
  `:title'       - optional `#+TITLE:' line
  `:level'       - starting headline star level (default 1)
  `:postings-as' - `table' (default) or `subheadings' for `leff-tx' postings."
  (let ((base-level (max 1 (or (plist-get options :level) 1)))
        (title (plist-get options :title))
        (postings-as (or (plist-get options :postings-as) 'table))
        (lines nil))
    (when (and (stringp title) (not (string-empty-p title)))
      (push (concat "#+TITLE: " title) lines)
      (push "" lines))
    (let ((stars (make-string base-level ?*))
          (sub-stars (make-string (1+ base-level) ?*)))
      (if (leff-io--tx-list-p data)
          (dolist (tx (leff-io--normalize-tx-list data))
            (let* ((date (or (leff-tx-date tx) ""))
                   (desc (or (leff-tx-description tx) ""))
                   (status (leff-tx-status tx))
                   (code (leff-tx-code tx))
                   (tx-tags (leff-tx-tags tx))
                   (org-tags (delq nil
                                   (mapcar (lambda (pair)
                                             (let ((tk (leff-io--org-sanitize-tag
                                                        (format "%s" (car pair)))))
                                               (unless (string-empty-p tk) tk)))
                                           tx-tags)))
                   (tag-suffix (if org-tags
                                   (concat "  :" (mapconcat #'identity org-tags ":") ":")
                                 ""))
                   (heading (string-trim (concat date " " desc))))
              (push (concat stars " " heading tag-suffix) lines)
              (push ":PROPERTIES:" lines)
              (when (not (string-empty-p date))
                (push (concat ":DATE: " date) lines))
              (when (leff-tx-date2 tx)
                (push (concat ":DATE2: " (leff-tx-date2 tx)) lines))
              (when status
                (push (concat ":STATUS: " (symbol-name status)) lines))
              (when (and code (not (string-empty-p code)))
                (push (concat ":CODE: " code) lines))
              (when tx-tags
                (push (concat ":TAGS: " (leff-io--format-tags-string tx-tags)) lines))
              (push ":END:" lines)
              (when (and (leff-tx-comment tx) (not (string-empty-p (leff-tx-comment tx))))
                (push (leff-tx-comment tx) lines))
              (let ((postings (leff-tx-postings tx)))
                (if (eq postings-as 'subheadings)
                    (dolist (p postings)
                      (push (concat sub-stars " " (leff-posting-account p)) lines)
                      (push ":PROPERTIES:" lines)
                      (push (concat ":ACCOUNT: " (leff-posting-account p)) lines)
                      (when (leff-posting-amount p)
                        (push (concat ":AMOUNT: "
                                      (leff-io--calc-to-plain-string (leff-posting-amount p)))
                              lines))
                      (when (and (leff-posting-commodity p)
                                 (not (string-empty-p (leff-posting-commodity p))))
                        (push (concat ":COMMODITY: " (leff-posting-commodity p)) lines))
                      (when (leff-posting-comment p)
                        (push (concat ":COMMENT: " (leff-posting-comment p)) lines))
                      (push ":END:" lines))
                  (when postings
                    (let ((p-headers '("Account" "Amount" "Commodity" "Comment"))
                          (p-rows (mapcar
                                   (lambda (p)
                                     (list (leff-posting-account p)
                                           (if (leff-posting-amount p)
                                               (leff-io--calc-to-plain-string
                                                (leff-posting-amount p))
                                             "")
                                           (or (leff-posting-commodity p) "")
                                           (or (leff-posting-comment p) "")))
                                   postings)))
                      (push (string-trim-right
                             (leff-io-format-org-table p-headers p-rows))
                            lines)))))
              (push "" lines)))
        ;; Generic table -> Org headline tree
        (let* ((parts (leff-io--extract-table-parts data))
               (headers (car parts))
               (rows (cdr parts)))
          (dolist (row rows)
            (let ((heading (or (cl-find-if
                                (lambda (c)
                                  (not (string-empty-p
                                        (string-trim (leff-io--cell-to-string c)))))
                                row)
                               "Entry")))
              (push (concat stars " " (leff-io--cell-to-string heading)) lines)
              (push ":PROPERTIES:" lines)
              (cl-loop for i from 0 below (max (length headers) (length row)) do
                       (let ((k (leff-io--org-property-key
                                 (or (nth i headers) (format "COL_%d" i))))
                             (v (replace-regexp-in-string
                                 "[\r\n]+" " "
                                 (leff-io--cell-to-string (nth i row)))))
                         (push (format ":%s: %s" k v) lines)))
              (push ":END:" lines)
              (push "" lines))))))
    (if lines
        (concat (string-trim-right (mapconcat #'identity (nreverse lines) "\n")) "\n")
      "")))

(defun leff-io--org-hline-p (line)
  "Return non-nil if trimmed Org table LINE is a horizontal rule (`|---+---|')."
  (not (null (string-match-p "\\`|[ \t]*[-+]+|[ \t]*\\'" line))))

(defun leff-io--split-org-table-line (line)
  "Split a single trimmed Org table LINE into a list of unescaped cells."
  (let* ((inner (string-remove-suffix "|" (string-remove-prefix "|" line)))
         (raw-cells (split-string inner "|" nil)))
    (mapcar #'leff-io--org-unescape-cell raw-cells)))

(defun leff-io-parse-org-table (text &optional options)
  "Parse the first Org-mode table in TEXT into `(:headers H :rows R)'.
Returns nil if no Org table is found in TEXT."
  (let* ((s (leff-io--normalize-newlines text))
         (lines (split-string s "\n"))
         (in-table nil)
         (table-done nil)
         (first-row nil)
         (saw-header-hline nil)
         (body-rows nil))
    (dolist (raw-line lines)
      (unless table-done
        (let ((trimmed (string-trim raw-line)))
          (cond
           ((string-prefix-p "|" trimmed)
            (setq in-table t)
            (cond
             ((leff-io--org-hline-p trimmed)
              (when (and first-row (null body-rows))
                (setq saw-header-hline t)))
             ((null first-row)
              (setq first-row (leff-io--split-org-table-line trimmed)))
             (t
              (push (leff-io--split-org-table-line trimmed) body-rows))))
           (in-table
            (setq table-done t))))))
    (when first-row
      (let* ((has-header (if (plist-member options :has-header)
                             (plist-get options :has-header)
                           (or saw-header-hline t)))
             (ordered-body (nreverse body-rows)))
        (if has-header
            (list :headers first-row :rows ordered-body)
          (let* ((all-rows (cons first-row ordered-body))
                 (width (apply #'max (mapcar #'length all-rows)))
                 (auto-h (cl-loop for i from 0 below width
                                  collect (format "col%d" i))))
            (list :headers auto-h :rows all-rows)))))))

(defun leff-io--parse-org-headline-tags (raw-title)
  "Split RAW-TITLE into `(CLEAN-TITLE . TAGS-LIST)'."
  (if (string-match "\\`\\(.*?\\)[ \t]+:\\([^ \t:]+\\(?::[^ \t:]+\\)*\\):[ \t]*\\'"
                    raw-title)
      (cons (string-trim (match-string 1 raw-title))
            (split-string (match-string 2 raw-title) ":" t))
    (cons (string-trim raw-title) nil)))

(defun leff-io-parse-org-tree (text)
  "Parse Org-mode headlines, `:PROPERTIES:' drawers, and tables from TEXT.
Returns a list of top-level node plists with keys:
  `:level', `:title', `:tags', `:properties', `:table', `:body', `:children'."
  (let* ((s (leff-io--normalize-newlines text))
         (lines (split-string s "\n"))
         (roots nil)
         (stack nil)
         (in-props nil))
    (cl-labels
        ((finalize-node (node)
           (let ((body-lines (nreverse (plist-get node :body-lines))))
             (plist-put node :body-lines nil)
             (let* ((body-text (mapconcat #'identity body-lines "\n"))
                    (tbl (leff-io-parse-org-table body-text)))
               (plist-put node :table tbl)
               (plist-put node :body (string-trim body-text)))
             (plist-put node :properties (nreverse (plist-get node :properties)))
             (plist-put node :children (nreverse (plist-get node :children)))
             (dolist (ch (plist-get node :children))
               (finalize-node ch)))))
      (dolist (line lines)
        (let ((trimmed (string-trim line)))
          (cond
           ((string-match "\\`\\(\\*+\\)[ \t]+\\(.*\\)\\'" line)
            (setq in-props nil)
            (let* ((lvl (length (match-string 1 line)))
                   (title-and-tags (leff-io--parse-org-headline-tags
                                    (match-string 2 line)))
                   (node (list :level lvl
                               :title (car title-and-tags)
                               :tags (cdr title-and-tags)
                               :properties nil
                               :table nil
                               :body ""
                               :body-lines nil
                               :children nil)))
              (while (and stack (>= (plist-get (car stack) :level) lvl))
                (pop stack))
              (if stack
                  (plist-put (car stack) :children
                             (cons node (plist-get (car stack) :children)))
                (push node roots))
              (push node stack)))
           ((and stack (string-match-p "\\`:PROPERTIES:\\'" (upcase trimmed)))
            (setq in-props t))
           ((and stack in-props (string-match-p "\\`:END:\\'" (upcase trimmed)))
            (setq in-props nil))
           ((and stack in-props
                 (string-match "\\`:\\([^: \t]+\\):[ \t]*\\(.*\\)\\'" trimmed))
            (let ((k (upcase (match-string 1 trimmed)))
                  (v (string-trim (match-string 2 trimmed))))
              (plist-put (car stack) :properties
                         (cons (cons k v) (plist-get (car stack) :properties)))))
           (stack
            (plist-put (car stack) :body-lines
                       (cons line (plist-get (car stack) :body-lines)))))))
      (setq roots (nreverse roots))
      (dolist (r roots)
        (finalize-node r))
      roots)))

(defun leff-io--org-tree-to-table (nodes)
  "Convert parsed Org tree NODES into a canonical `(:headers H :rows R)' plist."
  (let ((prop-keys nil))
    (dolist (n nodes)
      (dolist (pair (plist-get n :properties))
        (unless (member (car pair) prop-keys)
          (push (car pair) prop-keys))))
    (setq prop-keys (nreverse prop-keys))
    (let* ((headers (cons "Title" prop-keys))
           (rows (mapcar
                  (lambda (n)
                    (let ((props (plist-get n :properties)))
                      (cons (plist-get n :title)
                            (mapcar (lambda (k) (or (cdr (assoc k props)) ""))
                                    prop-keys))))
                  nodes)))
      (list :headers headers :rows rows))))

(defun leff-io--import-org (text &optional options)
  "Format handler: import Org table or Org headline tree from TEXT."
  (let ((style (plist-get options :style)))
    (cond
     ((eq style 'tree)
      (leff-io-parse-org-tree text))
     ((eq style 'table)
      (or (leff-io-parse-org-table text options)
          (list :headers nil :rows nil)))
     (t
      (or (leff-io-parse-org-table text options)
          (let ((tree (leff-io-parse-org-tree text)))
            (if tree
                (leff-io--org-tree-to-table tree)
              (list :headers nil :rows nil))))))))

(defun leff-io--export-org (data &optional options)
  "Format handler: export table or transactions DATA to Org table or tree."
  (let ((style (plist-get options :style)))
    (cond
     ((eq style 'tree)
      (leff-io-format-org-tree data options))
     ((leff-io--tx-list-p data)
      (if (eq style 'table)
          (let ((tbl (leff-io--txs-to-table (leff-io--normalize-tx-list data) options)))
            (leff-io-format-org-table (plist-get tbl :headers)
                                      (plist-get tbl :rows)
                                      options))
        (leff-io-format-org-tree data options)))
     (t
      (let ((parts (leff-io--extract-table-parts data)))
        (leff-io-format-org-table (car parts) (cdr parts) options))))))

;;; Markdown (GFM Tables) Parser & Exporter

(defun leff-io--md-escape-cell (str)
  "Escape STR for safe placement inside a GFM Markdown table cell."
  (let ((single (replace-regexp-in-string "\r?\n" " " str)))
    (replace-regexp-in-string "|" "\\\\|" single t t)))

(defun leff-io--md-split-row (line)
  "Split a GFM Markdown table LINE on unescaped `|' characters."
  (let* ((trimmed (string-trim line))
         (len (length trimmed))
         (start (if (and (> len 0) (= (aref trimmed 0) ?|)) 1 0))
         (end (if (and (> len start)
                       (= (aref trimmed (1- len)) ?|)
                       (not (and (>= len 2) (= (aref trimmed (- len 2)) ?\\))))
                  (1- len)
                len))
         (i start)
         (cells nil)
         (buf nil))
    (while (< i end)
      (let ((ch (aref trimmed i)))
        (cond
         ((and (= ch ?\\) (< (1+ i) end) (= (aref trimmed (1+ i)) ?|))
          (push ?| buf)
          (setq i (+ i 2)))
         ((= ch ?|)
          (push (string-trim (apply #'string (nreverse buf))) cells)
          (setq buf nil
                i (1+ i)))
         (t
          (push ch buf)
          (setq i (1+ i))))))
    (push (string-trim (apply #'string (nreverse buf))) cells)
    (mapcar (lambda (c)
              (replace-regexp-in-string "<br\\s-*/?>" "\n" c t))
            (nreverse cells))))

(defun leff-io--md-separator-row-p (line)
  "Return non-nil if LINE is a GFM Markdown table alignment separator row."
  (let ((trimmed (string-trim line)))
    (and (string-match-p "|" trimmed)
         (let ((cells (leff-io--md-split-row trimmed)))
           (and cells
                (cl-every (lambda (c)
                            (string-match-p "\\`:?---+:?\\'" c))
                          cells))))))

(defun leff-io-parse-markdown-table (text &optional _options)
  "Parse the first GitHub Flavored Markdown table in TEXT.
Returns `(:headers H :rows R)' or nil if no GFM table is found."
  (let* ((s (leff-io--normalize-newlines text))
         (lines (split-string s "\n"))
         (n (length lines))
         (idx 0)
         (headers nil)
         (rows nil))
    (while (and (< (1+ idx) n) (null headers))
      (let ((l1 (string-trim (nth idx lines)))
            (l2 (string-trim (nth (1+ idx) lines))))
        (if (and (string-match-p "|" l1)
                 (leff-io--md-separator-row-p l2))
            (progn
              (setq headers (leff-io--md-split-row l1)
                    idx (+ idx 2))
              (while (and (< idx n)
                          (let ((cur (string-trim (nth idx lines))))
                            (and (not (string-empty-p cur))
                                 (string-match-p "|" cur))))
                (push (leff-io--md-split-row (nth idx lines)) rows)
                (setq idx (1+ idx))))
          (setq idx (1+ idx)))))
    (when headers
      (list :headers headers :rows (nreverse rows)))))

(defun leff-io-format-markdown-table (headers rows &optional options)
  "Format HEADERS and ROWS as an aligned GitHub Flavored Markdown table.
Optional OPTIONS plist key `:alignments' may be a list of symbols
\(`left', `center', `right') matching each column."
  (let* ((num-cols (max (length headers)
                        (if rows (apply #'max (mapcar #'length rows)) 0)))
         (explicit-aligns (plist-get options :alignments))
         (norm-headers (cl-loop for i from 0 below num-cols
                                collect (leff-io--md-escape-cell
                                         (leff-io--cell-to-string (nth i headers)))))
         (norm-rows (mapcar
                     (lambda (r)
                       (cl-loop for i from 0 below num-cols
                                collect (leff-io--md-escape-cell
                                         (leff-io--cell-to-string (nth i r)))))
                     rows))
         (widths (make-vector num-cols 3))
         (aligns (make-vector num-cols 'left)))
    (dotimes (i num-cols)
      (aset widths i (max 3 (string-width (nth i norm-headers))))
      (let ((a (nth i explicit-aligns)))
        (cond
         (a (aset aligns i a))
         ((and rows
               (cl-every (lambda (raw-r)
                           (let ((v (nth i raw-r)))
                             (or (null v)
                                 (and (stringp v) (string-empty-p (string-trim v)))
                                 (leff-io--numeric-cell-p v))))
                         rows))
          (aset aligns i 'right)))))
    (dolist (r norm-rows)
      (dotimes (i num-cols)
        (aset widths i (max (aref widths i) (string-width (nth i r))))))
    (cl-labels
        ((pad-cell (text width align)
           (let ((pad (max 0 (- width (string-width text)))))
             (cond
              ((eq align 'right)
               (concat (make-string pad ?\s) text))
              ((eq align 'center)
               (let ((lpad (/ pad 2)))
                 (concat (make-string lpad ?\s) text (make-string (- pad lpad) ?\s))))
              (t
               (concat text (make-string pad ?\s))))))
         (sep-cell (width align)
           (cond
            ((eq align 'right)
             (concat (make-string (max 2 (1- width)) ?-) ":"))
            ((eq align 'center)
             (concat ":" (make-string (max 1 (- width 2)) ?-) ":"))
            (t
             (make-string (max 3 width) ?-))))
         (format-row (cells use-align)
           (let ((parts nil))
             (dotimes (i num-cols)
               (push (pad-cell (nth i cells)
                               (aref widths i)
                               (if use-align (aref aligns i) 'left))
                     parts))
             (concat "| " (mapconcat #'identity (nreverse parts) " | ") " |"))))
      (if (= num-cols 0)
          ""
        (let ((lines nil)
              (sep (concat "| "
                           (mapconcat
                            (lambda (i) (sep-cell (aref widths i) (aref aligns i)))
                            (number-sequence 0 (1- num-cols))
                            " | ")
                           " |")))
          (push (format-row norm-headers nil) lines)
          (push sep lines)
          (dolist (r norm-rows)
            (push (format-row r t) lines))
          (concat (mapconcat #'identity (nreverse lines) "\n") "\n"))))))

(defun leff-io--import-markdown (text &optional options)
  "Format handler: import GFM Markdown table from TEXT."
  (or (leff-io-parse-markdown-table text options)
      (list :headers nil :rows nil)))

(defun leff-io--export-markdown (data &optional options)
  "Format handler: export table or transactions DATA to GFM Markdown."
  (if (leff-io--tx-list-p data)
      (let ((tbl (leff-io--txs-to-table (leff-io--normalize-tx-list data) options)))
        (leff-io-format-markdown-table (plist-get tbl :headers)
                                       (plist-get tbl :rows)
                                       options))
    (let ((parts (leff-io--extract-table-parts data)))
      (leff-io-format-markdown-table (car parts) (cdr parts) options))))

;;; JSON Parser & Exporter (Built-in `json.el')

(defun leff-io--json-prepare-value (val)
  "Convert VAL into a JSON-encodable Lisp object without binary floats."
  (cond
   ((null val) nil)
   ((eq val :json-false) :json-false)
   ((eq val t) t)
   ((stringp val) val)
   ((integerp val) val)
   ((leff-math-number-p val)
    (leff-io--calc-to-plain-string val))
   ((floatp val)
    (leff-io--calc-to-plain-string (leff-math-parse (number-to-string val))))
   ((symbolp val) (symbol-name val))
   ((vectorp val)
    (vconcat (mapcar #'leff-io--json-prepare-value (append val nil))))
   ((and (listp val) (consp (car-safe val)))
    (mapcar (lambda (pair)
              (cons (if (symbolp (car pair))
                        (symbol-name (car pair))
                      (format "%s" (car pair)))
                    (leff-io--json-prepare-value (cdr pair))))
            val))
   ((listp val)
    (vconcat (mapcar #'leff-io--json-prepare-value val)))
   (t (format "%s" val))))

(defun leff-io--json-encode-string (obj &optional pretty)
  "Encode OBJ to a JSON string using built-in `json.el'.
When PRETTY is non-nil, pretty-prints inside a hardened temporary buffer."
  (let* ((json-encoding-pretty-print nil)
         (raw (json-encode obj)))
    (if (not pretty)
        (concat raw "\n")
      (leff-sec-with-temp-secret-buffer
        (insert raw)
        (json-pretty-print-buffer)
        (concat (string-trim-right (buffer-string)) "\n")))))

(defun leff-io--tx-to-json-alist (tx)
  "Convert `leff-tx' struct TX to a JSON-encodable alist."
  (let ((pairs (list (cons "date" (or (leff-tx-date tx) ""))
                     (cons "description" (or (leff-tx-description tx) "")))))
    (when (leff-tx-date2 tx)
      (setq pairs (append pairs (list (cons "date2" (leff-tx-date2 tx))))))
    (when (leff-tx-status tx)
      (setq pairs (append pairs (list (cons "status" (symbol-name (leff-tx-status tx)))))))
    (when (and (leff-tx-code tx) (not (string-empty-p (leff-tx-code tx))))
      (setq pairs (append pairs (list (cons "code" (leff-tx-code tx))))))
    (when (and (leff-tx-comment tx) (not (string-empty-p (leff-tx-comment tx))))
      (setq pairs (append pairs (list (cons "comment" (leff-tx-comment tx))))))
    (when (leff-tx-tags tx)
      (setq pairs (append pairs
                          (list (cons "tags"
                                      (mapcar (lambda (tg)
                                                (cons (format "%s" (car tg))
                                                      (or (cdr tg) "")))
                                              (leff-tx-tags tx)))))))
    (let ((postings-vec
           (vconcat
            (mapcar
             (lambda (p)
               (let ((pp (list (cons "account" (leff-posting-account p)))))
                 (when (leff-posting-amount p)
                   (setq pp (append pp
                                    (list (cons "amount"
                                                (leff-io--calc-to-plain-string
                                                 (leff-posting-amount p)))))))
                 (when (and (leff-posting-commodity p)
                            (not (string-empty-p (leff-posting-commodity p))))
                   (setq pp (append pp (list (cons "commodity" (leff-posting-commodity p))))))
                 (when (leff-posting-unit-price p)
                   (let ((up (leff-posting-unit-price p)))
                     (setq pp (append pp
                                      (list (cons "unit_price"
                                                  (list (cons "amount"
                                                              (leff-io--calc-to-plain-string (car up)))
                                                        (cons "commodity" (or (cdr up) "")))))))))
                 (when (leff-posting-total-price p)
                   (let ((tp (leff-posting-total-price p)))
                     (setq pp (append pp
                                      (list (cons "total_price"
                                                  (list (cons "amount"
                                                              (leff-io--calc-to-plain-string (car tp)))
                                                        (cons "commodity" (or (cdr tp) "")))))))))
                 (when (leff-posting-virtual-type p)
                   (setq pp (append pp (list (cons "virtual_type"
                                                   (symbol-name (leff-posting-virtual-type p)))))))
                 (when (leff-posting-status p)
                   (setq pp (append pp (list (cons "status"
                                                   (symbol-name (leff-posting-status p)))))))
                 (when (leff-posting-date p)
                   (setq pp (append pp (list (cons "date" (leff-posting-date p))))))
                 (when (leff-posting-date2 p)
                   (setq pp (append pp (list (cons "date2" (leff-posting-date2 p))))))
                 (when (and (leff-posting-comment p)
                            (not (string-empty-p (leff-posting-comment p))))
                   (setq pp (append pp (list (cons "comment" (leff-posting-comment p))))))
                 (when (leff-posting-tags p)
                   (setq pp (append pp
                                    (list (cons "tags"
                                                (mapcar (lambda (tg)
                                                          (cons (format "%s" (car tg))
                                                                (or (cdr tg) "")))
                                                        (leff-posting-tags p)))))))
                 pp))
             (leff-tx-postings tx)))))
      (append pairs (list (cons "postings" postings-vec))))))

(defun leff-io-format-json-table (headers rows &optional options)
  "Format HEADERS and ROWS as a JSON string.
Optional OPTIONS plist keys:
  `:json-shape' - `objects' (default, array of objects) or `table'
                  (`{\"headers\": [...], \"rows\": [[...]]}')
  `:pretty'     - non-nil for indented pretty-printed JSON (default t)."
  (let* ((shape (or (plist-get options :json-shape) 'objects))
         (pretty (if (plist-member options :pretty)
                     (plist-get options :pretty)
                   t))
         (str-headers (mapcar #'leff-io--cell-to-string headers))
         (payload
          (if (eq shape 'table)
              (list (cons "headers" (vconcat str-headers))
                    (cons "rows"
                          (vconcat
                           (mapcar (lambda (r)
                                     (vconcat (mapcar #'leff-io--json-prepare-value r)))
                                   rows))))
            (vconcat
             (mapcar
              (lambda (r)
                (let ((obj nil))
                  (cl-loop for i from 0 below (length str-headers) do
                           (push (cons (nth i str-headers)
                                       (leff-io--json-prepare-value (nth i r)))
                                 obj))
                  (nreverse obj)))
              rows)))))
    (leff-io--json-encode-string payload pretty)))

(defun leff-io-parse-json (text)
  "Parse JSON string TEXT via built-in `json.el'.
Returns Lisp data using alists with string keys and lists for JSON arrays."
  (let ((json-object-type 'alist)
        (json-array-type 'list)
        (json-key-type 'string)
        (json-false :json-false)
        (json-null nil))
    (condition-case err
        (json-read-from-string (leff-io--normalize-newlines text))
      (error
       (signal 'leff-io-parse-error
               (list (leff-t 'io-err-invalid-json
                             (error-message-string err))))))))

(defun leff-io--json-alist-p (obj)
  "Return non-nil if OBJ is a parsed JSON object (alist with string keys)."
  (and (listp obj)
       (consp obj)
       (consp (car obj))
       (stringp (caar obj))))

(defun leff-io--json-objects-to-table (objects)
  "Convert a list of parsed JSON object alists OBJECTS into a table plist."
  (let ((keys nil))
    (dolist (obj objects)
      (when (leff-io--json-alist-p obj)
        (dolist (pair obj)
          (unless (member (car pair) keys)
            (push (car pair) keys)))))
    (setq keys (nreverse keys))
    (let ((rows (mapcar
                 (lambda (obj)
                   (mapcar (lambda (k)
                             (leff-io--cell-to-string (cdr (assoc k obj))))
                           keys))
                 objects)))
      (list :headers keys :rows rows))))

(defun leff-io--import-json (text &optional _options)
  "Format handler: import JSON TEXT into a canonical table or raw list."
  (let ((parsed (leff-io-parse-json text)))
    (cond
     ;; Canonical table object: {"headers": [...], "rows": [[...]]}
     ((and (leff-io--json-alist-p parsed)
           (assoc "headers" parsed)
           (assoc "rows" parsed))
      (list :headers (mapcar #'leff-io--cell-to-string (cdr (assoc "headers" parsed)))
            :rows (mapcar (lambda (r) (mapcar #'leff-io--cell-to-string r))
                          (cdr (assoc "rows" parsed)))))
     ;; Wrapper object: {"transactions": [...]} / {"data": [...]} / {"items": [...]} / {"rows": [...]}
     ((leff-io--json-alist-p parsed)
      (let ((inner (or (cdr (assoc "transactions" parsed))
                       (cdr (assoc "data" parsed))
                       (cdr (assoc "items" parsed))
                       (cdr (assoc "rows" parsed)))))
        (cond
         ((and (listp inner) (cl-every #'leff-io--json-alist-p inner))
          (leff-io--json-objects-to-table inner))
         ((and (listp inner) (consp inner) (listp (car inner)))
          (leff-io--rows-to-table
           (mapcar (lambda (r) (mapcar #'leff-io--cell-to-string r)) inner)))
         (t
          (leff-io--json-objects-to-table (list parsed))))))
     ;; Array of objects
     ((and (listp parsed) (consp parsed) (leff-io--json-alist-p (car parsed)))
      (leff-io--json-objects-to-table parsed))
     ;; Array of arrays (table rows)
     ((and (listp parsed) (consp parsed) (listp (car parsed)))
      (leff-io--rows-to-table
       (mapcar (lambda (r) (mapcar #'leff-io--cell-to-string r)) parsed)))
     (t
      (list :headers nil :rows nil)))))

(defun leff-io--export-json (data &optional options)
  "Format handler: export table or transactions DATA to JSON."
  (let ((pretty (if (plist-member options :pretty)
                    (plist-get options :pretty)
                  t)))
    (if (leff-io--tx-list-p data)
        (leff-io--json-encode-string
         (vconcat (mapcar #'leff-io--tx-to-json-alist
                          (leff-io--normalize-tx-list data)))
         pretty)
      (let ((parts (leff-io--extract-table-parts data)))
        (leff-io-format-json-table (car parts) (cdr parts) options)))))

;;; Hledger Adapter (Bridge Between `leff-hledger-parser' & `leff-hledger-writer')

(defun leff-io--assertion-type-to-op (atype)
  "Convert `leff-posting' assertion-type symbol ATYPE to hledger operator string."
  (cond
   ((eq atype 'inclusive-total) "==*")
   ((eq atype 'total) "==")
   ((eq atype 'inclusive-single) "=*")
   (t "=")))

(defun leff-io--posting-to-writer-plist (posting)
  "Convert `leff-posting' struct POSTING into a plist compatible with `leff-hledger-format-tx'.
Preserves commodity, unit/total prices, balance assertions, virtual flags,
posting-level dates, comments, and tags."
  (let* ((amt (leff-posting-amount posting))
         (comm (or (leff-posting-commodity posting) ""))
         (amt-plist (when amt
                      (list :quantity amt :commodity comm)))
         (tp (leff-posting-total-price posting))
         (up (leff-posting-unit-price posting))
         (cost-plist (cond
                      (tp (list :type 'total
                                :amount (list :quantity (car tp)
                                              :commodity (or (cdr tp) ""))))
                      (up (list :type 'unit
                                :amount (list :quantity (car up)
                                              :commodity (or (cdr up) ""))))
                      (t nil)))
         (ass (leff-posting-assertion posting))
         (ass-plist (when ass
                      (list :operator (leff-io--assertion-type-to-op
                                       (leff-posting-assertion-type posting))
                            :amount (list :quantity (car ass)
                                          :commodity (or (cdr ass) ""))))))
    (list :account (leff-posting-account posting)
          :virtual-type (leff-posting-virtual-type posting)
          :status (leff-posting-status posting)
          :amount amt-plist
          :cost cost-plist
          :assertion ass-plist
          :comment (leff-posting-comment posting)
          :tags (leff-posting-tags posting)
          :date (leff-posting-date posting)
          :date2 (leff-posting-date2 posting))))

(defun leff-io--tx-to-writer-plist (tx)
  "Convert `leff-tx' struct TX to a plist accepted by `leff-hledger-format-tx'."
  (if (not (leff-tx-p tx))
      tx
    (list :date (leff-tx-date tx)
          :date2 (leff-tx-date2 tx)
          :status (leff-tx-status tx)
          :code (leff-tx-code tx)
          :description (leff-tx-description tx)
          :comment (leff-tx-comment tx)
          :tags (leff-tx-tags tx)
          :postings (mapcar #'leff-io--posting-to-writer-plist
                            (leff-tx-postings tx)))))

(defun leff-io--txs-to-table (txs &optional options)
  "Convert a list of `leff-tx' structs TXS into a flat table plist.
When OPTIONS contains `:localized-headers t', header labels are localized
via `leff-t'; otherwise canonical English column names are used for
lossless round-trip compatibility."
  (let* ((loc-p (plist-get options :localized-headers))
         (headers (if loc-p
                      (list (leff-t 'io-col-date)
                            (leff-t 'io-col-date2)
                            (leff-t 'io-col-status)
                            (leff-t 'io-col-code)
                            (leff-t 'io-col-description)
                            (leff-t 'io-col-account)
                            (leff-t 'io-col-amount)
                            (leff-t 'io-col-commodity)
                            (leff-t 'io-col-comment)
                            (leff-t 'io-col-tags))
                    '("Date" "Date2" "Status" "Code" "Description"
                      "Account" "Amount" "Commodity" "Comment" "Tags")))
         (rows nil))
    (dolist (tx txs)
      (let* ((d1 (or (leff-tx-date tx) ""))
             (d2 (or (leff-tx-date2 tx) ""))
             (st (cond ((eq (leff-tx-status tx) 'cleared) "*")
                       ((eq (leff-tx-status tx) 'pending) "!")
                       (t "")))
             (cd (or (leff-tx-code tx) ""))
             (desc (or (leff-tx-description tx) ""))
             (tx-comm (or (leff-tx-comment tx) ""))
             (tx-tags (leff-tx-tags tx)))
        (dolist (p (leff-tx-postings tx))
          (let* ((p-amt (if (leff-posting-amount p)
                            (leff-io--calc-to-plain-string (leff-posting-amount p) 2)
                          ""))
                 (p-comm (or (leff-posting-commodity p) ""))
                 (combined-comment (cond
                                    ((and (leff-posting-comment p)
                                          (not (string-empty-p (leff-posting-comment p))))
                                     (leff-posting-comment p))
                                    (t tx-comm)))
                 (combined-tags (append tx-tags (leff-posting-tags p))))
            (push (list (or (leff-posting-date p) d1)
                        (or (leff-posting-date2 p) d2)
                        st
                        cd
                        desc
                        (leff-posting-account p)
                        p-amt
                        p-comm
                        combined-comment
                        (leff-io--format-tags-string combined-tags))
                  rows)))))
    (list :headers headers :rows (nreverse rows))))

(defun leff-io--import-hledger (text &optional options)
  "Format handler: parse and evaluate hledger journal TEXT.
Returns a `leff-journal' struct by default, or a flat table plist when
OPTIONS contains `:as-table t'."
  (let* ((base-dir (plist-get options :base-dir))
         (eval-p (if (plist-member options :evaluate)
                     (plist-get options :evaluate)
                   t))
         (parsed (leff-hledger-parse-string text base-dir))
         (journal (if eval-p
                      (leff-hledger-evaluate parsed (plist-get options :eval-options))
                    parsed)))
    (if (plist-get options :as-table)
        (leff-io--txs-to-table (leff-journal-transactions journal) options)
      journal)))

(defun leff-io--export-hledger (data &optional options)
  "Format handler: export transactions or mapped table DATA to `.journal' text."
  (let ((txs (if (leff-io--tx-list-p data)
                 (leff-io--normalize-tx-list data)
               (let ((parts (leff-io--extract-table-parts data)))
                 (leff-io--table-to-transactions
                  (car parts) (cdr parts) (plist-get options :mapping))))))
    (if (null txs)
        ""
      (let ((blocks (mapcar (lambda (tx)
                              (string-trim-right
                               (leff-hledger-format-tx
                                (leff-io--tx-to-writer-plist tx))))
                            txs)))
        (concat (mapconcat #'identity blocks "\n\n") "\n")))))

;;; Transaction Import Pipeline (Bank Statements CSV/TSV/JSON/Org/MD -> `leff-tx')

(defun leff-io--mapping-get (mapping key &optional default)
  "Retrieve KEY from MAPPING (which may be a plist or an alist)."
  (cond
   ((null mapping) default)
   ((and (consp mapping) (keywordp (car mapping)))
    (let ((tail (plist-member mapping key)))
      (if tail (cadr tail) default)))
   ((and (listp mapping) (consp (car-safe mapping)))
    (let* ((sym (if (keywordp key) (intern (substring (symbol-name key) 1)) key))
           (cell (or (assq key mapping) (assq sym mapping))))
      (if cell (cdr cell) default)))
   (t default)))

(defun leff-io--find-column-index (headers spec &optional aliases)
  "Resolve column SPEC against HEADERS list into a 0-based index, or nil.
SPEC may be an integer index, a column name string, or a symbol.
When SPEC is nil, searches HEADERS case-insensitively against ALIASES."
  (let ((norm-headers (mapcar (lambda (h) (downcase (string-trim (leff-io--cell-to-string h))))
                              headers)))
    (cond
     ((integerp spec)
      (when (and (>= spec 0) (< spec (length headers)))
        spec))
     ((or (stringp spec) (and (symbolp spec) (not (null spec))))
      (let ((target (downcase (string-trim (if (symbolp spec) (symbol-name spec) spec)))))
        (or (cl-position target norm-headers :test #'string=)
            (cl-position-if (lambda (h) (string-match-p (regexp-quote target) h))
                            norm-headers))))
     ((and (null spec) aliases)
      (let ((found nil))
        ;; Pass 1: exact case-insensitive match.
        (dolist (al aliases)
          (unless found
            (setq found (cl-position al norm-headers :test #'string=))))
        ;; Pass 2: substring match if no exact hit.
        (unless found
          (dolist (al aliases)
            (unless found
              (setq found (cl-position-if
                           (lambda (h) (string-match-p (regexp-quote al) h))
                           norm-headers)))))
        found))
     (t nil))))

(defun leff-io--row-cell (row idx)
  "Safely return trimmed string at 0-based IDX in ROW, or nil."
  (when (and (integerp idx) (>= idx 0) (< idx (length row)))
    (let ((val (string-trim (leff-io--cell-to-string (nth idx row)))))
      (unless (string-empty-p val) val))))

(defun leff-io--parse-status-token (raw)
  "Parse status marker RAW into `cleared', `pending', or nil."
  (when (and (stringp raw) (not (string-empty-p raw)))
    (let ((s (downcase (string-trim raw))))
      (cond
       ((member s '("*" "cleared" "posted" "completed" "settled" "ok" "done"))
        'cleared)
       ((member s '("!" "pending" "hold" "authorized" "unconfirmed"))
        'pending)
       (t nil)))))

(defun leff-io--resolve-category-account (desc cat-val amt-calc mapping)
  "Determine offset account for imported transaction using MAPPING and CAT-VAL."
  (let* ((cat-map (leff-io--mapping-get mapping :category-map))
         (matched-acct nil)
         (haystack (string-trim (concat (or desc "") " " (or cat-val "")))))
    (when (and cat-map (not (string-empty-p haystack)))
      (let ((case-fold-search t))
        (dolist (rule cat-map)
          (when (and (null matched-acct) (consp rule) (stringp (car rule)))
            (when (condition-case nil
                      (string-match-p (car rule) haystack)
                    (invalid-regexp nil))
              (setq matched-acct (cdr rule)))))))
    (cond
     (matched-acct matched-acct)
     ((and cat-val (string-match-p ":" cat-val))
      cat-val)
     ((and cat-val (not (string-empty-p cat-val)))
      (let ((prefix (if (leff-math-neg-p amt-calc)
                        (or (leff-io--mapping-get mapping :expense-prefix) "Expenses")
                      (or (leff-io--mapping-get mapping :income-prefix) "Income"))))
        (concat prefix ":" cat-val)))
     ((leff-io--mapping-get mapping :counter-account)
      (leff-io--mapping-get mapping :counter-account))
     ((leff-io--mapping-get mapping :offset-account)
      (leff-io--mapping-get mapping :offset-account))
     ((leff-math-neg-p amt-calc)
      (or (leff-io--mapping-get mapping :expense-account)
          leff-io-default-expense-account))
     (t
      (or (leff-io--mapping-get mapping :income-account)
          leff-io-default-income-account)))))

(defun leff-io--table-to-transactions (headers rows &optional mapping)
  "Convert tabular HEADERS and ROWS into a list of balanced `leff-tx' structs.

Optional MAPPING plist/alist configures bank-statement column mapping:
  `:date'              - column index/name for primary date
  `:date2'             - column index/name for secondary/value date
  `:date-format'       - `iso', `dmy', `mdy', or nil (auto)
  `:amount'            - column index/name for signed amount
  `:debit'             - column index/name for debit/outflow amount
  `:credit'            - column index/name for credit/inflow amount
  `:direction'         - column index/name for DR/CR indicator
  `:debit-values'      - list of strings treated as outflows
  `:decimal-mark'      - `\".\"' or `\",\"' for amount disambiguation
  `:negate-amount'     - non-nil to invert sign (e.g. credit card CSVs)
  `:commodity' / `:currency' - column index/name for currency/commodity
  `:default-commodity' - fallback commodity string (default \"\")
  `:description'       - column index/name for description
  `:payee'             - column index/name for payee
  `:memo' / `:note'    - column index/name for memo/note
  `:account'           - primary account name string or column index/name
  `:counter-account' / `:offset-account' - explicit counter account
  `:category'          - column index/name for category or offset account
  `:category-map'      - alist of `(REGEXP . ACCOUNT)' auto-categorization rules
  `:income-account'    - fallback account for positive rows
  `:expense-account'   - fallback account for negative rows
  `:status'            - column index/name or symbol (`cleared', `pending')
  `:code'              - column index/name for transaction code/reference
  `:comment'           - column index/name for comment
  `:tags'              - column index/name or alist `((TAG . COL-SPEC) ...)'
  `:skip-zero'         - non-nil to skip zero-amount rows
  `:skip-invalid'      - non-nil (default t) to skip footer/non-date rows."
  (let* ((date-idx (leff-io--find-column-index
                    headers (leff-io--mapping-get mapping :date)
                    '("date" "booking date" "transaction date" "operation date"
                      "posted date" "дата" "дата операции")))
         (date2-idx (leff-io--find-column-index
                     headers (leff-io--mapping-get mapping :date2)
                     '("date2" "value date" "effective date" "дата валютирования" "дата 2")))
         (amt-idx (leff-io--find-column-index
                   headers (leff-io--mapping-get mapping :amount)
                   '("amount" "sum" "value" "total" "сумма" "сумма операции")))
         (debit-idx (leff-io--find-column-index
                     headers (leff-io--mapping-get mapping :debit)
                     '("debit" "outflow" "withdrawal" "расход" "дебет" "списание")))
         (credit-idx (leff-io--find-column-index
                      headers (leff-io--mapping-get mapping :credit)
                      '("credit" "inflow" "deposit" "доход" "кредит" "зачисление")))
         (dir-idx (leff-io--find-column-index
                   headers (leff-io--mapping-get mapping :direction)
                   '("direction" "type" "dr/cr" "тип")))
         (comm-idx (leff-io--find-column-index
                    headers (or (leff-io--mapping-get mapping :commodity)
                                (leff-io--mapping-get mapping :currency))
                    '("commodity" "currency" "ccy" "curr" "валюта")))
         (desc-idx (leff-io--find-column-index
                    headers (leff-io--mapping-get mapping :description)
                    '("description" "details" "narrative" "purpose" "описание" "назначение")))
         (payee-idx (leff-io--find-column-index
                     headers (leff-io--mapping-get mapping :payee)
                     '("payee" "merchant" "counterparty" "beneficiary" "контрагент")))
         (memo-idx (leff-io--find-column-index
                    headers (or (leff-io--mapping-get mapping :memo)
                                (leff-io--mapping-get mapping :note))
                    '("memo" "note" "reference text" "примечание")))
         (acct-spec (leff-io--mapping-get mapping :account))
         (acct-idx (cond
                    ((integerp acct-spec) acct-spec)
                    ((and (stringp acct-spec) (not (string-match-p ":" acct-spec)))
                     (leff-io--find-column-index headers acct-spec))
                    ((null acct-spec)
                     (leff-io--find-column-index headers nil '("account" "счёт" "счет")))
                    (t nil)))
         (acct-fixed (cond
                      ((and (stringp acct-spec) (null acct-idx)) acct-spec)
                      (t leff-io-default-bank-account)))
         (cat-idx (leff-io--find-column-index
                   headers (or (leff-io--mapping-get mapping :category)
                               (leff-io--mapping-get mapping :offset-column))
                   '("category" "offset" "offset account" "counter account"
                     "категория" "корр. счёт")))
         (status-spec (leff-io--mapping-get mapping :status))
         (status-idx (if (memq status-spec '(cleared pending))
                         nil
                       (leff-io--find-column-index
                        headers status-spec '("status" "статус"))))
         (status-fixed (when (memq status-spec '(cleared pending)) status-spec))
         (code-idx (leff-io--find-column-index
                    headers (leff-io--mapping-get mapping :code)
                    '("code" "reference" "ref" "doc" "number" "код" "номер")))
         (comment-idx (leff-io--find-column-index
                       headers (leff-io--mapping-get mapping :comment)
                       '("comment" "комментарий")))
         (tags-spec (leff-io--mapping-get mapping :tags))
         (tags-idx (when (or (null tags-spec) (integerp tags-spec) (stringp tags-spec))
                     (leff-io--find-column-index headers tags-spec '("tags" "теги"))))
         (date-fmt (leff-io--mapping-get mapping :date-format))
         (dec-mark (leff-io--mapping-get mapping :decimal-mark))
         (def-comm (or (leff-io--mapping-get mapping :default-commodity) ""))
         (negate-p (leff-io--mapping-get mapping :negate-amount))
         (skip-zero (leff-io--mapping-get mapping :skip-zero))
         (skip-invalid (if (and (consp mapping) (keywordp (car mapping))
                                (plist-member mapping :skip-invalid))
                           (plist-get mapping :skip-invalid)
                         t))
         (debit-vals (mapcar #'downcase
                             (or (leff-io--mapping-get mapping :debit-values)
                                 '("dr" "debit" "out" "outflow" "withdrawal"
                                   "expense" "d" "расход" "дебет" "списание"))))
         (result nil)
         (row-num 0))
    (dolist (row rows)
      (setq row-num (1+ row-num))
      (let* ((raw-date (leff-io--row-cell row date-idx))
             (date-iso (leff-io--parse-flexible-date raw-date date-fmt))
             (date2-iso (leff-io--parse-flexible-date
                         (leff-io--row-cell row date2-idx) date-fmt))
             (amt-pair nil))
        ;; Determine signed amount and embedded commodity.
        (cond
         ;; Single signed amount column.
         ((and amt-idx (leff-io--row-cell row amt-idx))
          (setq amt-pair (leff-io--parse-amount-and-commodity
                          (leff-io--row-cell row amt-idx) dec-mark))
          (when (and amt-pair dir-idx)
            (let ((dir-val (leff-io--row-cell row dir-idx)))
              (when (and dir-val (member (downcase dir-val) debit-vals))
                (setq amt-pair (cons (leff-math-neg (leff-math-abs (car amt-pair)))
                                     (cdr amt-pair)))))))
         ;; Split debit / credit columns.
         ((or debit-idx credit-idx)
          (let* ((raw-dr (leff-io--row-cell row debit-idx))
                 (raw-cr (leff-io--row-cell row credit-idx))
                 (p-dr (when raw-dr (leff-io--parse-amount-and-commodity raw-dr dec-mark)))
                 (p-cr (when raw-cr (leff-io--parse-amount-and-commodity raw-cr dec-mark))))
            (cond
             ((and p-dr p-cr)
              (let ((net (leff-math-sub (leff-math-abs (car p-cr))
                                        (leff-math-abs (car p-dr)))))
                (setq amt-pair (cons net (if (not (string-empty-p (cdr p-cr)))
                                             (cdr p-cr)
                                           (cdr p-dr))))))
             (p-dr
              (setq amt-pair (cons (leff-math-neg (leff-math-abs (car p-dr)))
                                   (cdr p-dr))))
             (p-cr
              (setq amt-pair (cons (leff-math-abs (car p-cr))
                                   (cdr p-cr))))))))
        (cond
         ((or (null date-iso) (null amt-pair))
          (unless skip-invalid
            (if (null date-iso)
                (signal 'leff-io-parse-error
                        (list (leff-t 'io-err-invalid-date (or raw-date ""))))
              (signal 'leff-io-parse-error
                      (list (leff-t 'io-err-invalid-amount
                                    (or (leff-io--row-cell row amt-idx) "")))))))
         (t
          (let* ((qty (if negate-p
                          (leff-math-neg (car amt-pair))
                        (car amt-pair)))
                 (comm-col (leff-io--row-cell row comm-idx))
                 (commodity (cond
                             ((and comm-col (not (string-empty-p comm-col))) comm-col)
                             ((and (cdr amt-pair) (not (string-empty-p (cdr amt-pair))))
                              (cdr amt-pair))
                             (t def-comm))))
            (unless (and skip-zero (leff-math-zero-p qty))
              (let* ((desc-val (leff-io--row-cell row desc-idx))
                     (payee-val (leff-io--row-cell row payee-idx))
                     (memo-val (leff-io--row-cell row memo-idx))
                     (description (cond
                                   ((and payee-val memo-val)
                                    (concat payee-val " | " memo-val))
                                   ((and payee-val desc-val
                                         (not (string= payee-val desc-val)))
                                    (concat payee-val " | " desc-val))
                                   (desc-val desc-val)
                                   (payee-val payee-val)
                                   (memo-val memo-val)
                                   (t "")))
                     (primary-acct (or (leff-io--row-cell row acct-idx) acct-fixed))
                     (cat-val (leff-io--row-cell row cat-idx))
                     (offset-acct (leff-io--resolve-category-account
                                   description cat-val qty mapping))
                     (status (or (leff-io--parse-status-token
                                  (leff-io--row-cell row status-idx))
                                 status-fixed))
                     (code (leff-io--row-cell row code-idx))
                     (comment (leff-io--row-cell row comment-idx))
                     (tags nil))
                ;; Parse tags from tags column or explicit tag->column mapping alist.
                (when tags-idx
                  (let ((raw-tags (leff-io--row-cell row tags-idx)))
                    (when raw-tags
                      (setq tags (append tags (leff-hledger-parse-tags raw-tags))))))
                (when (and (listp tags-spec) (consp (car-safe tags-spec)))
                  (dolist (pair tags-spec)
                    (let* ((t-name (format "%s" (car pair)))
                           (t-idx (leff-io--find-column-index headers (cdr pair)))
                           (t-val (leff-io--row-cell row t-idx)))
                      (when t-val
                        (setq tags (append tags (list (cons t-name t-val))))))))
                (when (and comment (not (string-empty-p comment)))
                  (let ((comment-tags (leff-hledger-parse-tags comment)))
                    (dolist (ct comment-tags)
                      (unless (assoc (car ct) tags)
                        (setq tags (append tags (list ct)))))))
                (let ((p1 (make-leff-posting
                           :account primary-acct
                           :amount qty
                           :commodity commodity
                           :line row-num))
                      (p2 (make-leff-posting
                           :account offset-acct
                           :amount (leff-math-neg qty)
                           :commodity commodity
                           :line row-num)))
                  (push (make-leff-tx
                         :date date-iso
                         :date2 date2-iso
                         :status status
                         :code code
                         :description description
                         :comment comment
                         :tags tags
                         :postings (list p1 p2)
                         :line row-num)
                        result)))))))))
    (nreverse result)))

(defun leff-io--json-object-to-tx (obj &optional mapping)
  "Convert a native LEFF JSON transaction object alist OBJ into a `leff-tx'."
  (let* ((date-fmt (leff-io--mapping-get mapping :date-format))
         (dec-mark (leff-io--mapping-get mapping :decimal-mark))
         (date-iso (leff-io--parse-flexible-date (cdr (assoc "date" obj)) date-fmt))
         (date2-iso (leff-io--parse-flexible-date (cdr (assoc "date2" obj)) date-fmt))
         (status (leff-io--parse-status-token (cdr (assoc "status" obj))))
         (code (cdr (assoc "code" obj)))
         (desc (or (cdr (assoc "description" obj)) ""))
         (comment (cdr (assoc "comment" obj)))
         (raw-tags (cdr (assoc "tags" obj)))
         (tags (cond
                ((leff-io--json-alist-p raw-tags)
                 (mapcar (lambda (p) (cons (car p) (leff-io--cell-to-string (cdr p))))
                         raw-tags))
                ((stringp raw-tags) (leff-hledger-parse-tags raw-tags))
                (t nil)))
         (raw-postings (cdr (assoc "postings" obj)))
         (postings nil))
    (dolist (pobj raw-postings)
      (when (leff-io--json-alist-p pobj)
        (let* ((acct (or (cdr (assoc "account" pobj)) ""))
               (amt-val (cdr (assoc "amount" pobj)))
               (comm-val (cdr (assoc "commodity" pobj)))
               (parsed-amt (when (not (null amt-val))
                             (leff-io--parse-amount-and-commodity amt-val dec-mark)))
               (calc-amt (when parsed-amt (car parsed-amt)))
               (comm (cond
                      ((and (stringp comm-val) (not (string-empty-p comm-val))) comm-val)
                      (parsed-amt (cdr parsed-amt))
                      (t "")))
               (up-raw (cdr (assoc "unit_price" pobj)))
               (tp-raw (cdr (assoc "total_price" pobj)))
               (up (when (leff-io--json-alist-p up-raw)
                     (let ((u-amt (leff-io--value-to-calc (cdr (assoc "amount" up-raw)) dec-mark)))
                       (when u-amt (cons u-amt (or (cdr (assoc "commodity" up-raw)) ""))))))
               (tp (when (leff-io--json-alist-p tp-raw)
                     (let ((t-amt (leff-io--value-to-calc (cdr (assoc "amount" tp-raw)) dec-mark)))
                       (when t-amt (cons t-amt (or (cdr (assoc "commodity" tp-raw)) ""))))))
               (vtype-str (cdr (assoc "virtual_type" pobj)))
               (vtype (cond
                       ((equal vtype-str "balanced") 'balanced)
                       ((equal vtype-str "unbalanced") 'unbalanced)
                       (t nil)))
               (p-tags-raw (cdr (assoc "tags" pobj)))
               (p-tags (cond
                        ((leff-io--json-alist-p p-tags-raw)
                         (mapcar (lambda (pair)
                                   (cons (car pair) (leff-io--cell-to-string (cdr pair))))
                                 p-tags-raw))
                        ((stringp p-tags-raw) (leff-hledger-parse-tags p-tags-raw))
                        (t nil))))
          (push (make-leff-posting
                 :account acct
                 :amount calc-amt
                 :commodity comm
                 :unit-price up
                 :total-price tp
                 :virtual-type vtype
                 :status (leff-io--parse-status-token (cdr (assoc "status" pobj)))
                 :date (leff-io--parse-flexible-date (cdr (assoc "date" pobj)) date-fmt)
                 :date2 (leff-io--parse-flexible-date (cdr (assoc "date2" pobj)) date-fmt)
                 :comment (cdr (assoc "comment" pobj))
                 :tags p-tags)
                postings))))
    (when (and date-iso postings)
      (make-leff-tx
       :date date-iso
       :date2 date2-iso
       :status status
       :code (when (and (stringp code) (not (string-empty-p code))) code)
       :description (leff-io--cell-to-string desc)
       :comment (when (and (stringp comment) (not (string-empty-p comment))) comment)
       :tags tags
       :postings (nreverse postings)))))

(defun leff-io--org-node-to-tx (node &optional mapping)
  "Convert a parsed Org headline NODE with postings/properties into a `leff-tx'."
  (let* ((props (plist-get node :properties))
         (title (or (plist-get node :title) ""))
         (date-fmt (leff-io--mapping-get mapping :date-format))
         (dec-mark (leff-io--mapping-get mapping :decimal-mark))
         (def-comm (or (leff-io--mapping-get mapping :default-commodity) ""))
         (prop-date (cdr (assoc "DATE" props)))
         (date-iso (or (leff-io--parse-flexible-date prop-date date-fmt)
                       (when (string-match "\\`\\([0-9]\\{4\\}[-/.][0-9]\\{1,2\\}[-/.][0-9]\\{1,2\\}\\)[ \t]*\\(.*\\)\\'"
                                           title)
                         (leff-io--parse-flexible-date (match-string 1 title) date-fmt))))
         (desc (if (and (string-match "\\`[0-9]\\{4\\}[-/.][0-9]\\{1,2\\}[-/.][0-9]\\{1,2\\}[ \t]+\\(.*\\)\\'"
                                      title))
                   (string-trim (match-string 1 title))
                 title))
         (date2-iso (leff-io--parse-flexible-date (cdr (assoc "DATE2" props)) date-fmt))
         (status (leff-io--parse-status-token (cdr (assoc "STATUS" props))))
         (code (cdr (assoc "CODE" props)))
         (tags (append (mapcar (lambda (tg) (cons tg "")) (plist-get node :tags))
                       (leff-hledger-parse-tags (cdr (assoc "TAGS" props)))))
         (tbl (plist-get node :table))
         (children (plist-get node :children))
         (postings nil))
    (when date-iso
      (cond
       ;; Case 1: Postings stored in an Org table inside the headline body.
       (tbl
        (let* ((th (plist-get tbl :headers))
               (tr (plist-get tbl :rows))
               (a-idx (leff-io--find-column-index th nil '("account" "счёт" "счет")))
               (v-idx (leff-io--find-column-index th nil '("amount" "сумма")))
               (c-idx (leff-io--find-column-index th nil '("commodity" "currency" "валюта")))
               (m-idx (leff-io--find-column-index th nil '("comment" "комментарий"))))
          (dolist (r tr)
            (let ((acct (leff-io--row-cell r (or a-idx 0)))
                  (raw-v (leff-io--row-cell r (or v-idx 1)))
                  (raw-c (leff-io--row-cell r c-idx))
                  (raw-m (leff-io--row-cell r m-idx)))
              (when acct
                (let ((parsed-v (when raw-v
                                  (leff-io--parse-amount-and-commodity raw-v dec-mark))))
                  (push (make-leff-posting
                         :account acct
                         :amount (when parsed-v (car parsed-v))
                         :commodity (or raw-c (and parsed-v (cdr parsed-v)) def-comm)
                         :comment raw-m)
                        postings)))))))
       ;; Case 2: Postings stored as child headlines `** Account'.
       (children
        (dolist (ch children)
          (let* ((cprops (plist-get ch :properties))
                 (acct (or (cdr (assoc "ACCOUNT" cprops)) (plist-get ch :title)))
                 (raw-v (cdr (assoc "AMOUNT" cprops)))
                 (raw-c (or (cdr (assoc "COMMODITY" cprops)) (cdr (assoc "CURRENCY" cprops))))
                 (parsed-v (when raw-v
                             (leff-io--parse-amount-and-commodity raw-v dec-mark))))
            (when (and acct (not (string-empty-p acct)))
              (push (make-leff-posting
                     :account acct
                     :amount (when parsed-v (car parsed-v))
                     :commodity (or raw-c (and parsed-v (cdr parsed-v)) def-comm)
                     :comment (cdr (assoc "COMMENT" cprops)))
                    postings)))))
       ;; Case 3: Single-entry headline with `:AMOUNT:' property.
       ((cdr (assoc "AMOUNT" props))
        (let* ((parsed-v (leff-io--parse-amount-and-commodity
                          (cdr (assoc "AMOUNT" props)) dec-mark)))
          (when parsed-v
            (let* ((qty (car parsed-v))
                   (comm (or (cdr (assoc "COMMODITY" props))
                             (cdr (assoc "CURRENCY" props))
                             (and (not (string-empty-p (cdr parsed-v))) (cdr parsed-v))
                             def-comm))
                   (acct (or (cdr (assoc "ACCOUNT" props))
                             (leff-io--mapping-get mapping :account)
                             leff-io-default-bank-account))
                   (offset (or (cdr (assoc "OFFSET_ACCOUNT" props))
                               (cdr (assoc "COUNTER_ACCOUNT" props))
                               (leff-io--resolve-category-account
                                desc (cdr (assoc "CATEGORY" props)) qty mapping))))
              (push (make-leff-posting :account acct :amount qty :commodity comm) postings)
              (push (make-leff-posting :account offset :amount (leff-math-neg qty)
                                       :commodity comm)
                    postings))))))
      (when postings
        (make-leff-tx
         :date date-iso
         :date2 date2-iso
         :status status
         :code code
         :description desc
         :tags tags
         :postings (nreverse postings))))))

;;; External Converter Bridge (`org-odt-convert' / LibreOffice / Pandoc)

(defun leff-io--find-libreoffice ()
  "Return path to LibreOffice executable (`soffice' / `libreoffice'), or nil."
  (or (and (stringp leff-io-libreoffice-program)
           (file-executable-p leff-io-libreoffice-program)
           leff-io-libreoffice-program)
      (executable-find "soffice")
      (executable-find "libreoffice")))

(defun leff-io--find-pandoc ()
  "Return path to Pandoc executable, or nil."
  (or (and (stringp leff-io-pandoc-program)
           (file-executable-p leff-io-pandoc-program)
           leff-io-pandoc-program)
      (executable-find "pandoc")))

(defun leff-io-converter-capabilities ()
  "Return a plist describing available external document converters.
Keys: `:org-odt-convert', `:libreoffice', `:pandoc'."
  (let ((ox-ok (and (require 'ox-odt nil t)
                    (fboundp 'org-odt-convert)
                    (fboundp 'org-odt-export-to-odt)))
        (lo (leff-io--find-libreoffice))
        (pd (leff-io--find-pandoc)))
    (list :org-odt-convert (and ox-ok (not (null lo)))
          :libreoffice lo
          :pandoc pd)))

(defun leff-io-convert-org-document (org-text target-format output-file)
  "Convert Org document string ORG-TEXT to TARGET-FORMAT at OUTPUT-FILE.
TARGET-FORMAT is a symbol or string such as `odt', `ods', or `pdf'.
Uses Org's `org-odt-export-to-odt' / `org-odt-convert' when LibreOffice
is installed, or falls back to `pandoc' (or `soffice --headless') if
available.  Cleans up all temporary work files in `unwind-protect'.
Returns OUTPUT-FILE on success."
  (let* ((fmt-str (downcase (if (symbolp target-format)
                                (symbol-name target-format)
                              target-format)))
         (caps (leff-io-converter-capabilities))
         (lo (plist-get caps :libreoffice))
         (pd (plist-get caps :pandoc))
         (ox-ready (plist-get caps :org-odt-convert))
         (out-abs (expand-file-name output-file))
         (tmp-dir (make-temp-file "leff-io-conv-" t)))
    (set-file-modes tmp-dir #o700)
    (unwind-protect
        (let ((org-file (expand-file-name "document.org" tmp-dir)))
          (let ((coding-system-for-write 'utf-8))
            (with-temp-file org-file
              (insert org-text))
            (set-file-modes org-file #o600))
          (cond
           ;; Path 1: Built-in Org ODT exporter + `org-odt-convert' (LibreOffice).
           ((and ox-ready (member fmt-str '("odt" "pdf" "doc" "docx" "rtf")))
            (let ((default-directory tmp-dir)
                  (odt-file nil))
              (with-temp-buffer
                (insert org-text)
                (setq buffer-file-name org-file)
                (set-buffer-modified-p nil)
                (org-mode)
                (setq odt-file (org-odt-export-to-odt)))
              (unless (and (stringp odt-file) (file-exists-p odt-file))
                (signal 'leff-io-converter-error
                        (list (leff-t 'io-err-converter-failed fmt-str "org-odt-export-to-odt"))))
              (if (string= fmt-str "odt")
                  (copy-file odt-file out-abs t)
                (let ((converted (org-odt-convert odt-file fmt-str nil)))
                  (let ((candidate (or (and (stringp converted)
                                            (file-exists-p converted)
                                            converted)
                                       (expand-file-name
                                        (concat (file-name-base odt-file) "." fmt-str)
                                        tmp-dir))))
                    (unless (file-exists-p candidate)
                      (signal 'leff-io-converter-error
                              (list (leff-t 'io-err-converter-failed
                                            fmt-str "org-odt-convert"))))
                    (copy-file candidate out-abs t))))))
           ;; Path 2: LibreOffice headless (handles `ods', `pdf', `odt' from CSV/Org).
           (lo
            (let* ((err-buf (generate-new-buffer " *leff-io-conv*"))
                   (status (unwind-protect
                               (call-process lo nil err-buf nil
                                             "--headless"
                                             "--convert-to" fmt-str
                                             "--outdir" tmp-dir
                                             org-file)
                             nil))
                   (err-msg (with-current-buffer err-buf (string-trim (buffer-string)))))
              (kill-buffer err-buf)
              (let ((produced (expand-file-name (concat "document." fmt-str) tmp-dir)))
                (unless (and (eql status 0) (file-exists-p produced))
                  (signal 'leff-io-converter-error
                          (list (leff-t 'io-err-converter-failed fmt-str err-msg))))
                (copy-file produced out-abs t))))
           ;; Path 3: Pandoc fallback.
           ((and pd (member fmt-str '("odt" "pdf" "docx" "html" "rtf")))
            (let* ((err-buf (generate-new-buffer " *leff-io-pandoc*"))
                   (status (call-process pd nil err-buf nil
                                         "-f" "org"
                                         "-o" out-abs
                                         org-file))
                   (err-msg (with-current-buffer err-buf (string-trim (buffer-string)))))
              (kill-buffer err-buf)
              (unless (and (eql status 0) (file-exists-p out-abs))
                (signal 'leff-io-converter-error
                        (list (leff-t 'io-err-converter-failed fmt-str err-msg))))))
           (t
            (signal 'leff-io-converter-error
                    (list (leff-t 'io-err-no-converter fmt-str)))))
          out-abs)
      (when (file-directory-p tmp-dir)
        (ignore-errors (delete-directory tmp-dir t))))))

(defun leff-io--make-external-exporter (target-format)
  "Create a registry export handler targeting external format TARGET-FORMAT."
  (lambda (data &optional options)
    (let* ((fmt-str (symbol-name target-format))
           (out-file (or (plist-get options :output-file)
                         (make-temp-file (concat "leff-export-") nil
                                         (concat "." fmt-str))))
           (org-text (leff-io--export-org data options)))
      (leff-io-convert-org-document org-text target-format out-file))))

;;; Universal Public Pipeline API

(defun leff-io-export (format data &optional options)
  "Export DATA using registered FORMAT and optional OPTIONS plist."
  (let* ((canon (leff-io--normalize-format-sym format))
         (spec (leff-io-get-format canon)))
    (unless spec
      (signal 'leff-io-format-error
              (list (leff-t 'io-err-unknown-format (symbol-name canon)))))
    (let ((fn (plist-get spec :export-fn)))
      (unless fn
        (signal 'leff-io-format-error
                (list (leff-t 'io-err-no-export (symbol-name canon)))))
      (funcall fn data options))))

(defun leff-io-import (format text &optional options)
  "Import TEXT using registered FORMAT and optional OPTIONS plist."
  (let* ((canon (leff-io--normalize-format-sym format))
         (spec (leff-io-get-format canon)))
    (unless spec
      (signal 'leff-io-format-error
              (list (leff-t 'io-err-unknown-format (symbol-name canon)))))
    (let ((fn (plist-get spec :import-fn)))
      (unless fn
        (signal 'leff-io-format-error
                (list (leff-t 'io-err-no-import (symbol-name canon)))))
      (funcall fn text options))))

(defun leff-io-export-table (format headers rows &optional options)
  "Export tabular data HEADERS and ROWS to FORMAT.
FORMAT is any registered format symbol (`csv', `tsv', `org', `markdown',
`json', `hledger', or an external format like `odt', `ods', `pdf').
Returns a UTF-8 string (or output file path for external binary formats)."
  (leff-io-export format (list :headers headers :rows rows) options))

(defun leff-io-import-table (format text &optional options)
  "Import TEXT in FORMAT as a canonical table plist `(:headers H :rows R)'."
  (let ((canon (leff-io--normalize-format-sym format)))
    (if (eq canon 'hledger)
        (leff-io-import canon text (plist-put (copy-sequence options) :as-table t))
      (leff-io-import canon text options))))

(defun leff-io-export-transactions (format transactions &optional options)
  "Export TRANSACTIONS (list of `leff-tx' or `leff-journal') to FORMAT."
  (leff-io-export format (leff-io--normalize-tx-list transactions) options))

(defun leff-io-import-transactions (format text &optional mapping)
  "Import financial transactions from TEXT in FORMAT into a list of `leff-tx'.
Supports `csv', `tsv', `json', `org' (both Org tables and Org trees),
`markdown', `hledger', and any custom format registered with `:tx-import-fn'.

Optional MAPPING is a plist or alist configuring column mapping, date
parsing, delimiter, currency defaults, and account categorization rules."
  (let* ((canon (leff-io--normalize-format-sym format))
         (spec (leff-io-get-format canon)))
    (unless spec
      (signal 'leff-io-format-error
              (list (leff-t 'io-err-unknown-format (symbol-name canon)))))
    (let ((custom-tx-fn (plist-get (plist-get spec :meta) :tx-import-fn)))
      (cond
       (custom-tx-fn
        (funcall custom-tx-fn text mapping))
       ((eq canon 'hledger)
        (let ((journal (leff-io--import-hledger text mapping)))
          (leff-journal-transactions journal)))
       ((eq canon 'json)
        (let* ((parsed (leff-io-parse-json text))
               (items (cond
                       ((and (leff-io--json-alist-p parsed)
                             (assoc "transactions" parsed))
                        (cdr (assoc "transactions" parsed)))
                       ((and (leff-io--json-alist-p parsed)
                             (assoc "data" parsed))
                        (cdr (assoc "data" parsed)))
                       ((and (leff-io--json-alist-p parsed)
                             (assoc "items" parsed))
                        (cdr (assoc "items" parsed)))
                       ((and (listp parsed) (consp parsed)
                             (leff-io--json-alist-p (car parsed)))
                        parsed)
                       (t nil))))
          (if (and items
                   (cl-some (lambda (obj)
                              (and (leff-io--json-alist-p obj)
                                   (assoc "postings" obj)))
                            items))
              (delq nil (mapcar (lambda (obj)
                                  (leff-io--json-object-to-tx obj mapping))
                                items))
            (let ((tbl (leff-io--import-json text mapping)))
              (leff-io--table-to-transactions
               (plist-get tbl :headers) (plist-get tbl :rows) mapping)))))
       ((eq canon 'org)
        (let* ((tree (leff-io-parse-org-tree text))
               (tree-txs (when tree
                           (delq nil (mapcar (lambda (n)
                                               (leff-io--org-node-to-tx n mapping))
                                             tree)))))
          (if tree-txs
              tree-txs
            (let ((tbl (leff-io--import-org text mapping)))
              (leff-io--table-to-transactions
               (plist-get tbl :headers) (plist-get tbl :rows) mapping)))))
       (t
        (let ((imported (leff-io-import canon text mapping)))
          (if (leff-io--tx-list-p imported)
              (leff-io--normalize-tx-list imported)
            (let ((parts (leff-io--extract-table-parts imported)))
              (leff-io--table-to-transactions
               (car parts) (cdr parts) mapping)))))))))

;;; Vault Integration (Strict `leff-vault' Persistence)

(defun leff-io-export-to-vault (logical-path format data &optional options)
  "Export DATA in FORMAT and write the UTF-8 output to LOGICAL-PATH via `leff-vault'.
Returns LOGICAL-PATH."
  (let ((serialized (leff-io-export format data options)))
    (leff-vault-write-string logical-path serialized)
    logical-path))

(defun leff-io-import-from-vault (logical-path &optional format options)
  "Read LOGICAL-PATH from `leff-vault' and import it in FORMAT.
When FORMAT is nil, detects the format automatically from LOGICAL-PATH
and its content."
  (unless (leff-vault-exists-p logical-path)
    (signal 'leff-io-error
            (list (leff-t 'io-err-vault-not-found logical-path))))
  (let* ((text (leff-vault-read-string logical-path))
         (fmt (or format
                  (leff-io-detect-format logical-path)
                  (leff-io-detect-format text))))
    (unless fmt
      (signal 'leff-io-format-error
              (list (leff-t 'io-err-unknown-format logical-path))))
    (leff-io-import fmt text options)))

(defun leff-io-import-transactions-from-vault (logical-path &optional format mapping)
  "Read LOGICAL-PATH from `leff-vault' and import it as a list of `leff-tx'.
When FORMAT is nil, auto-detects the format from LOGICAL-PATH and content."
  (unless (leff-vault-exists-p logical-path)
    (signal 'leff-io-error
            (list (leff-t 'io-err-vault-not-found logical-path))))
  (let* ((text (leff-vault-read-string logical-path))
         (fmt (or format
                  (leff-io-detect-format logical-path)
                  (leff-io-detect-format text))))
    (unless fmt
      (signal 'leff-io-format-error
              (list (leff-t 'io-err-unknown-format logical-path))))
    (leff-io-import-transactions fmt text mapping)))

;;; Register Built-in Formats

(leff-io-register-format
 'csv
 #'leff-io--import-csv
 #'leff-io--export-csv
 '(:extensions ("csv") :label-key io-fmt-csv :kind table))

(leff-io-register-format
 'tsv
 #'leff-io--import-tsv
 #'leff-io--export-tsv
 '(:extensions ("tsv" "tab") :label-key io-fmt-tsv :kind table))

(leff-io-register-format
 'hledger
 #'leff-io--import-hledger
 #'leff-io--export-hledger
 '(:extensions ("journal" "hledger" "ledger") :label-key io-fmt-hledger :kind journal))

(leff-io-register-format
 'org
 #'leff-io--import-org
 #'leff-io--export-org
 '(:extensions ("org") :label-key io-fmt-org :kind document))

(leff-io-register-format
 'markdown
 #'leff-io--import-markdown
 #'leff-io--export-markdown
 '(:extensions ("md" "markdown") :label-key io-fmt-markdown :kind table))

(leff-io-register-format
 'json
 #'leff-io--import-json
 #'leff-io--export-json
 '(:extensions ("json") :label-key io-fmt-json :kind structured))

(leff-io-register-format
 'odt
 nil
 (leff-io--make-external-exporter 'odt)
 '(:extensions ("odt") :label-key io-fmt-odt :kind document :external-p t))

(leff-io-register-format
 'ods
 nil
 (leff-io--make-external-exporter 'ods)
 '(:extensions ("ods") :label-key io-fmt-ods :kind spreadsheet :external-p t))

(leff-io-register-format
 'pdf
 nil
 (leff-io--make-external-exporter 'pdf)
 '(:extensions ("pdf") :label-key io-fmt-pdf :kind document :external-p t))

(provide 'leff-io)

;;; leff-io.el ends here
