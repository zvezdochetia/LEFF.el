;;; leff-time.el --- Date, period and production calendar engine for LEFF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 LEFF Contributors

;; Author: LEFF Project
;; Version: 1.0.0
;; Package-Requires: ((emacs "27.2"))
;; Keywords: calendar, time, finance, tools
;; License: GPL-3.0-or-later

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

;; Core date arithmetic, accounting period boundaries, and international
;; production calendar engine for LEFF.
;;
;; Date representation:
;;   All date-accepting functions accept either a canonical `(YEAR MONTH DAY)'
;;   list of integers or an ISO 8601 string `"YYYY-MM-DD"'.
;;   All date-returning functions return canonical `(YEAR MONTH DAY)' lists;
;;   use `leff-time-format-date' to format them as `"YYYY-MM-DD"'.
;;
;; Day status precedence (highest to lowest):
;;   1. Manual user overrides (`holiday', `workday', `short').
;;   2. Imported calendar packs (`.eld' and simple `.ics' with DTSTART/SUMMARY).
;;   3. Built-in Emacs `holidays' (`calendar-check-holidays'), when enabled.
;;   4. Configurable base weekend days (default Saturday/Sunday, supports
;;      Friday/Saturday and any other weekly schedule).
;;   5. Default `workday'.
;;
;; Persistence:
;;   This Layer-0 module performs no direct disk I/O.  Higher layers persist
;;   and restore state via `leff-vault' using `leff-time-serialize-state' /
;;   `leff-time-deserialize-state', and pass `.eld' / `.ics' file contents
;;   to `leff-time-import-eld-string' / `leff-time-import-ics-string'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'calendar)
(require 'holidays)
(require 'leff-i18n)
(require 'leff-bus)

(defvar calendar-holidays)

;; ============================================================================
;; 1. Localization
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((time-status-workday . "Workday")
   (time-status-weekend . "Weekend")
   (time-status-holiday . "Holiday")
   (time-status-short . "Short workday")
   (time-period-day . "Day")
   (time-period-week . "Week")
   (time-period-month . "Month")
   (time-period-quarter . "Quarter")
   (time-period-year . "Year")
   (time-dow-0 . "Sunday")
   (time-dow-1 . "Monday")
   (time-dow-2 . "Tuesday")
   (time-dow-3 . "Wednesday")
   (time-dow-4 . "Thursday")
   (time-dow-5 . "Friday")
   (time-dow-6 . "Saturday")
   (time-dow-short-0 . "Sun")
   (time-dow-short-1 . "Mon")
   (time-dow-short-2 . "Tue")
   (time-dow-short-3 . "Wed")
   (time-dow-short-4 . "Thu")
   (time-dow-short-5 . "Fri")
   (time-dow-short-6 . "Sat")
   (time-month-1 . "January")
   (time-month-2 . "February")
   (time-month-3 . "March")
   (time-month-4 . "April")
   (time-month-5 . "May")
   (time-month-6 . "June")
   (time-month-7 . "July")
   (time-month-8 . "August")
   (time-month-9 . "September")
   (time-month-10 . "October")
   (time-month-11 . "November")
   (time-month-12 . "December")
   (time-err-invalid-date . "Invalid date: %S")
   (time-err-invalid-status . "Invalid day status: %S")
   (time-err-invalid-period . "Invalid period: %S")
   (time-err-invalid-direction . "Invalid shift direction: %S")
   (time-err-invalid-weekday . "Invalid weekday: %S")
   (time-err-all-weekends . "Weekend days cannot include all 7 days of the week")
   (time-err-no-workday . "Could not find a workday within %d days of %s")
   (time-err-invalid-eld . "Invalid .eld calendar data: %s")
   (time-err-invalid-ics . "Invalid .ics calendar data: %s")
   (time-err-invalid-state . "Invalid calendar state: %s")
   (time-default-pack-name . "Imported calendar")))

(leff-i18n-register-dict
 'ru
 '((time-status-workday . "Рабочий день")
   (time-status-weekend . "Выходной")
   (time-status-holiday . "Праздничный день")
   (time-status-short . "Сокращённый день")
   (time-period-day . "День")
   (time-period-week . "Неделя")
   (time-period-month . "Месяц")
   (time-period-quarter . "Квартал")
   (time-period-year . "Год")
   (time-dow-0 . "Воскресенье")
   (time-dow-1 . "Понедельник")
   (time-dow-2 . "Вторник")
   (time-dow-3 . "Среда")
   (time-dow-4 . "Четверг")
   (time-dow-5 . "Пятница")
   (time-dow-6 . "Суббота")
   (time-dow-short-0 . "Вс")
   (time-dow-short-1 . "Пн")
   (time-dow-short-2 . "Вт")
   (time-dow-short-3 . "Ср")
   (time-dow-short-4 . "Чт")
   (time-dow-short-5 . "Пт")
   (time-dow-short-6 . "Сб")
   (time-month-1 . "Январь")
   (time-month-2 . "Февраль")
   (time-month-3 . "Март")
   (time-month-4 . "Апрель")
   (time-month-5 . "Май")
   (time-month-6 . "Июнь")
   (time-month-7 . "Июль")
   (time-month-8 . "Август")
   (time-month-9 . "Сентябрь")
   (time-month-10 . "Октябрь")
   (time-month-11 . "Ноябрь")
   (time-month-12 . "Декабрь")
   (time-err-invalid-date . "Некорректная дата: %S")
   (time-err-invalid-status . "Некорректный статус дня: %S")
   (time-err-invalid-period . "Некорректный период: %S")
   (time-err-invalid-direction . "Некорректное направление переноса: %S")
   (time-err-invalid-weekday . "Некорректный день недели: %S")
   (time-err-all-weekends . "Список выходных не может включать все 7 дней недели")
   (time-err-no-workday . "Не удалось найти рабочий день в пределах %d дн. от %s")
   (time-err-invalid-eld . "Некорректные данные календаря .eld: %s")
   (time-err-invalid-ics . "Некорректные данные календаря .ics: %s")
   (time-err-invalid-state . "Некорректное состояние календаря: %s")
   (time-default-pack-name . "Импортированный календарь")))

;; ============================================================================
;; 2. Customization and Internal State
;; ============================================================================

(defgroup leff-time nil
  "Date, period, and production calendar settings for LEFF."
  :group 'leff
  :prefix "leff-time-")

(defcustom leff-time-weekend-days '(6 0)
  "List of base weekly non-working days.
Days follow Emacs `calendar-day-of-week' numbering:
0 = Sunday, 1 = Monday, 2 = Tuesday, 3 = Wednesday,
4 = Thursday, 5 = Friday, 6 = Saturday.
For example, use `(6 0)' for Saturday/Sunday or `(5 6)' for Friday/Saturday."
  :type '(repeat (choice (const :tag "Sunday" 0)
                         (const :tag "Monday" 1)
                         (const :tag "Tuesday" 2)
                         (const :tag "Wednesday" 3)
                         (const :tag "Thursday" 4)
                         (const :tag "Friday" 5)
                         (const :tag "Saturday" 6)))
  :group 'leff-time)

(defcustom leff-time-week-start-day 1
  "First day of the week used by `leff-time-period-bounds' for `week'.
0 = Sunday, 1 = Monday (ISO 8601 default), 6 = Saturday, etc."
  :type '(choice (const :tag "Sunday" 0)
                 (const :tag "Monday" 1)
                 (const :tag "Tuesday" 2)
                 (const :tag "Wednesday" 3)
                 (const :tag "Thursday" 4)
                 (const :tag "Friday" 5)
                 (const :tag "Saturday" 6))
  :group 'leff-time)

(defcustom leff-time-use-emacs-holidays nil
  "When non-nil, consult Emacs built-in `holidays' via `calendar-check-holidays'.
Defaults to nil because Emacs default `calendar-holidays' are US-centric;
enable this after configuring `calendar-holidays' or when US/Emacs holidays
are desired."
  :type 'boolean
  :group 'leff-time)

(defcustom leff-time-max-search-days 3660
  "Maximum number of calendar days to scan when searching for a workday."
  :type 'integer
  :group 'leff-time)

(defconst leff-time-valid-statuses '(workday weekend holiday short)
  "All valid day status symbols returned by `leff-time-day-status'.")

(defconst leff-time-override-statuses '(holiday workday short)
  "Valid status symbols for manual overrides and calendar pack entries.")

(defconst leff-time--ics-max-event-span 366
  "Safety limit on how many days a single multi-day ICS VEVENT may expand.")

(defvar leff-time--manual-overrides (make-hash-table :test 'equal)
  "Manual user date overrides.
Maps ISO date string \"YYYY-MM-DD\" to plist `(:status SYM :note STR)'.")

(defvar leff-time--imported-packs nil
  "Ordered alist of imported calendar packs: `(PACK-ID . PACK-PLIST)'.
Earlier packs in the list take precedence over later ones.
Each PACK-PLIST contains `:id', `:name', `:format', `:entries' (hash table
mapping ISO date string to `(:status SYM :summary STR)'), and `:rules'
(list of recurring rule plists).")

(defvar leff-time--emacs-holidays-cache (make-hash-table :test 'equal)
  "Memoization cache for `calendar-check-holidays'.
Maps ISO date string to either a list of strings or the sentinel `:none'.")

(defvar leff-time--emacs-holidays-snapshot nil
  "Snapshot of `calendar-holidays' used to invalidate the holiday cache.")

(defvar leff-time--pack-counter 0
  "Monotonic counter used to generate default pack IDs.")

;; ============================================================================
;; 3. Core Date Conversion and Arithmetic
;; ============================================================================

(defun leff-time--to-cal (date)
  "Convert LEFF DATE `(YEAR MONTH DAY)' to Emacs calendar `(MONTH DAY YEAR)'."
  (list (nth 1 date) (nth 2 date) (nth 0 date)))

(defun leff-time--from-cal (cal-date)
  "Convert Emacs calendar CAL-DATE `(MONTH DAY YEAR)' to `(YEAR MONTH DAY)'."
  (list (nth 2 cal-date) (nth 0 cal-date) (nth 1 cal-date)))

(defun leff-time-leap-year-p (year)
  "Return non-nil if Gregorian YEAR is a leap year."
  (and (integerp year)
       (calendar-leap-year-p year)))

(defun leff-time-days-in-month (year month)
  "Return number of days in MONTH (1..12) of YEAR."
  (unless (and (integerp year) (>= year 1)
               (integerp month) (<= 1 month) (<= month 12))
    (error "%s" (leff-t 'time-err-invalid-date (list year month 1))))
  (calendar-last-day-of-month month year))

(defun leff-time-date-list-p (obj)
  "Return non-nil if OBJ is a valid `(YEAR MONTH DAY)' date list."
  (and (listp obj)
       (= (length obj) 3)
       (let ((y (nth 0 obj))
             (m (nth 1 obj))
             (d (nth 2 obj)))
         (and (integerp y) (>= y 1)
              (integerp m) (<= 1 m) (<= m 12)
              (integerp d) (<= 1 d)
              (<= d (calendar-last-day-of-month m y))))))

(defun leff-time-parse-date (s &optional noerror)
  "Parse S into a canonical `(YEAR MONTH DAY)' date list.
S may be an ISO 8601 string \"YYYY-MM-DD\" or an existing `(YEAR MONTH DAY)'
list.  If S is invalid, signal an error unless NOERROR is non-nil, in which
case return nil."
  (let ((result
         (cond
          ((leff-time-date-list-p s)
           (list (nth 0 s) (nth 1 s) (nth 2 s)))
          ((and (stringp s)
                (string-match
                 "\\`[ \t]*\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)[ \t]*\\'"
                 s))
           (let ((y (string-to-number (match-string 1 s)))
                 (m (string-to-number (match-string 2 s)))
                 (d (string-to-number (match-string 3 s))))
             (when (and (>= y 1)
                        (<= 1 m) (<= m 12)
                        (<= 1 d) (<= d (calendar-last-day-of-month m y)))
               (list y m d))))
          (t nil))))
    (or result
        (if noerror
            nil
          (error "%s" (leff-t 'time-err-invalid-date s))))))

(defun leff-time-valid-date-p (date)
  "Return non-nil if DATE is a valid `(YEAR MONTH DAY)' list or ISO string."
  (not (null (leff-time-parse-date date t))))

(defun leff-time-format-date (d)
  "Format date D (list `(YEAR MONTH DAY)' or ISO string) as \"YYYY-MM-DD\"."
  (let ((parsed (leff-time-parse-date d)))
    (format "%04d-%02d-%02d"
            (nth 0 parsed) (nth 1 parsed) (nth 2 parsed))))

(defun leff-time-today ()
  "Return today's local date as `(YEAR MONTH DAY)'."
  (leff-time--from-cal (calendar-current-date)))

(defun leff-time-today-iso ()
  "Return today's local date as an ISO 8601 string \"YYYY-MM-DD\"."
  (leff-time-format-date (leff-time-today)))

(defun leff-time-to-absolute (date)
  "Convert DATE to an absolute Gregorian day number."
  (calendar-absolute-from-gregorian
   (leff-time--to-cal (leff-time-parse-date date))))

(defun leff-time-from-absolute (abs-day)
  "Convert absolute Gregorian day number ABS-DAY to `(YEAR MONTH DAY)'."
  (leff-time--from-cal (calendar-gregorian-from-absolute abs-day)))

(defun leff-time-day-of-week (date)
  "Return day of week for DATE as an integer: 0 (Sunday) through 6 (Saturday)."
  (calendar-day-of-week
   (leff-time--to-cal (leff-time-parse-date date))))

(defun leff-time-add-days (date n)
  "Return DATE shifted by N calendar days as `(YEAR MONTH DAY)'."
  (leff-time-from-absolute (+ (leff-time-to-absolute date) n)))

(defun leff-time-days-between (start end)
  "Return signed number of calendar days from START to END."
  (- (leff-time-to-absolute end) (leff-time-to-absolute start)))

(defun leff-time-compare (d1 d2)
  "Compare dates D1 and D2.
Return -1 if D1 < D2, 0 if equal, or 1 if D1 > D2."
  (let ((a1 (leff-time-to-absolute d1))
        (a2 (leff-time-to-absolute d2)))
    (cond ((< a1 a2) -1)
          ((> a1 a2) 1)
          (t 0))))

(defun leff-time-date-equal-p (d1 d2)
  "Return non-nil if D1 and D2 represent the same calendar date."
  (= (leff-time-compare d1 d2) 0))

(defun leff-time-date-before-p (d1 d2)
  "Return non-nil if D1 is strictly earlier than D2."
  (< (leff-time-compare d1 d2) 0))

(defun leff-time-date-after-p (d1 d2)
  "Return non-nil if D1 is strictly later than D2."
  (> (leff-time-compare d1 d2) 0))

;; ============================================================================
;; 4. Internal Helpers: Validation, Caching, Recurring Rules, Events
;; ============================================================================

(defun leff-time--normalize-weekday (day)
  "Normalize weekday DAY (integer 0..6 or symbol) into integer 0..6."
  (cond
   ((and (integerp day) (<= 0 day) (<= day 6))
    day)
   ((memq day '(sun sunday)) 0)
   ((memq day '(mon monday)) 1)
   ((memq day '(tue tuesday)) 2)
   ((memq day '(wed wednesday)) 3)
   ((memq day '(thu thursday)) 4)
   ((memq day '(fri friday)) 5)
   ((memq day '(sat saturday)) 6)
   (t
    (error "%s" (leff-t 'time-err-invalid-weekday day)))))

(defun leff-time--normalize-override-status (status &optional noerror)
  "Normalize STATUS to one of `holiday', `workday', or `short'.
Accepts symbols or case-insensitive strings.  If invalid, signals an error
unless NOERROR is non-nil."
  (let* ((sym (cond
               ((symbolp status) status)
               ((stringp status)
                (intern (downcase (string-trim status))))
               (t nil))))
    (cond
     ((memq sym leff-time-override-statuses) sym)
     (noerror nil)
     (t (error "%s" (leff-t 'time-err-invalid-status status))))))

(defun leff-time--publish-updated (reason &optional detail)
  "Publish `:calendar-updated' event on `leff-bus' with REASON and DETAIL."
  (leff-bus-publish :calendar-updated :reason reason :detail detail))

(defun leff-time-clear-cache ()
  "Clear internal memoization caches for holiday lookups."
  (clrhash leff-time--emacs-holidays-cache)
  (setq leff-time--emacs-holidays-snapshot nil))

(defun leff-time--emacs-holidays-for-date (parsed-date iso)
  "Return list of Emacs holiday descriptions for PARSED-DATE (ISO), or nil."
  (when leff-time-use-emacs-holidays
    (unless (eq leff-time--emacs-holidays-snapshot calendar-holidays)
      (clrhash leff-time--emacs-holidays-cache)
      (setq leff-time--emacs-holidays-snapshot calendar-holidays))
    (let ((cached (gethash iso leff-time--emacs-holidays-cache)))
      (cond
       ((eq cached :none) nil)
       (cached cached)
       (t
        (let ((found (calendar-check-holidays (leff-time--to-cal parsed-date))))
          (puthash iso (or found :none) leff-time--emacs-holidays-cache)
          found))))))

(defun leff-time--floating-day-in-month (year month weekday nth)
  "Return day of month for NTH occurrence of WEEKDAY (0..6) in YEAR/MONTH.
Positive NTH counts from the start of the month (1 = first).
Negative NTH counts from the end of the month (-1 = last).
Return nil if no such day exists."
  (when (and (integerp nth) (not (= nth 0)))
    (let ((last-day (calendar-last-day-of-month month year)))
      (if (> nth 0)
          (let* ((first-dow (calendar-day-of-week (list month 1 year)))
                 (offset (mod (- weekday first-dow) 7))
                 (day (+ 1 offset (* 7 (1- nth)))))
            (when (<= day last-day) day))
        (let* ((last-dow (calendar-day-of-week (list month last-day year)))
               (offset (mod (- last-dow weekday) 7))
               (day (- last-day offset (* 7 (1- (abs nth))))))
          (when (>= day 1) day))))))

(defun leff-time--rule-matches-p (rule parsed-date)
  "Return non-nil if recurring RULE plist matches PARSED-DATE `(YEAR MONTH DAY)'."
  (let ((y (nth 0 parsed-date))
        (m (nth 1 parsed-date))
        (d (nth 2 parsed-date))
        (from-year (plist-get rule :from-year))
        (until-year (plist-get rule :until-year))
        (rtype (plist-get rule :type)))
    (and (or (null from-year) (>= y from-year))
         (or (null until-year) (<= y until-year))
         (cond
          ((eq rtype 'fixed)
           (and (= m (plist-get rule :month))
                (= d (plist-get rule :day))))
          ((eq rtype 'float)
           (and (= m (plist-get rule :month))
                (let ((target (leff-time--floating-day-in-month
                               y m
                               (plist-get rule :weekday)
                               (plist-get rule :nth))))
                  (and target (= d target)))))
          (t nil)))))

(defun leff-time--lookup-in-packs (parsed-date iso)
  "Search `leff-time--imported-packs' for PARSED-DATE (ISO).
Return plist `(:status SYM :summary STR :pack ID)' for the highest-priority
matching pack entry, or nil."
  (let ((found nil)
        (packs leff-time--imported-packs))
    (while (and packs (not found))
      (let* ((pair (car packs))
             (pack-id (car pair))
             (pack (cdr pair))
             (entries (plist-get pack :entries))
             (entry (and (hash-table-p entries) (gethash iso entries))))
        (cond
         (entry
          (setq found (list :status (plist-get entry :status)
                            :summary (plist-get entry :summary)
                            :pack pack-id)))
         (t
          (let ((rules (plist-get pack :rules)))
            (while (and rules (not found))
              (let ((rule (car rules)))
                (when (leff-time--rule-matches-p rule parsed-date)
                  (setq found (list :status (plist-get rule :status)
                                    :summary (plist-get rule :summary)
                                    :pack pack-id))))
              (setq rules (cdr rules)))))))
      (setq packs (cdr packs)))
    found))

;; ============================================================================
;; 5. Production Calendar Query API
;; ============================================================================

(defun leff-time-day-info (date)
  "Return detailed production calendar info for DATE as a plist.
Keys:
  `:date'         Canonical `(YEAR MONTH DAY)' list.
  `:iso'          ISO string \"YYYY-MM-DD\".
  `:weekday'      Day of week integer (0 = Sunday .. 6 = Saturday).
  `:status'       One of `workday', `weekend', `holiday', `short'.
  `:workday-p'    Non-nil if the day is a working day (`workday' or `short').
  `:source'       Origin of status: `manual', `pack', `emacs-holidays',
                  `weekend', or `default'.
  `:pack'         Pack ID if `:source' is `pack', otherwise nil.
  `:descriptions' List of human-readable notes or holiday names."
  (let* ((parsed (leff-time-parse-date date))
         (iso (leff-time-format-date parsed))
         (dow (leff-time-day-of-week parsed))
         (manual (gethash iso leff-time--manual-overrides))
         (pack-hit (unless manual (leff-time--lookup-in-packs parsed iso)))
         (emacs-hols (unless (or manual pack-hit)
                       (leff-time--emacs-holidays-for-date parsed iso)))
         (weekend-p (and (not manual) (not pack-hit) (not emacs-hols)
                         (memq dow leff-time-weekend-days)))
         (status (cond
                  (manual (plist-get manual :status))
                  (pack-hit (plist-get pack-hit :status))
                  (emacs-hols 'holiday)
                  (weekend-p 'weekend)
                  (t 'workday)))
         (source (cond
                  (manual 'manual)
                  (pack-hit 'pack)
                  (emacs-hols 'emacs-holidays)
                  (weekend-p 'weekend)
                  (t 'default)))
         (descriptions
          (cond
           (manual
            (let ((note (plist-get manual :note)))
              (if (and (stringp note) (not (string-empty-p note)))
                  (list note)
                nil)))
           (pack-hit
            (let ((sum (plist-get pack-hit :summary)))
              (if (and (stringp sum) (not (string-empty-p sum)))
                  (list sum)
                nil)))
           (emacs-hols emacs-hols)
           (t nil))))
    (list :date parsed
          :iso iso
          :weekday dow
          :status status
          :workday-p (not (null (memq status '(workday short))))
          :source source
          :pack (and pack-hit (plist-get pack-hit :pack))
          :descriptions descriptions)))

(defun leff-time-day-status (date)
  "Return production calendar status of DATE.
Returns one of the symbols `workday', `weekend', `holiday', or `short'.
DATE may be `(YEAR MONTH DAY)' or an ISO string \"YYYY-MM-DD\"."
  (plist-get (leff-time-day-info date) :status))

(defun leff-time-workday-p (date)
  "Return non-nil if DATE is a working day (`workday' or `short')."
  (not (null (memq (leff-time-day-status date) '(workday short)))))

(defun leff-time-next-workday (date)
  "Return the first working day strictly after DATE as `(YEAR MONTH DAY)'."
  (let* ((parsed (leff-time-parse-date date))
         (base-abs (leff-time-to-absolute parsed))
         (step 1)
         (found nil))
    (while (and (<= step leff-time-max-search-days) (not found))
      (let ((cand (leff-time-from-absolute (+ base-abs step))))
        (if (leff-time-workday-p cand)
            (setq found cand)
          (setq step (1+ step)))))
    (or found
        (error "%s" (leff-t 'time-err-no-workday
                            leff-time-max-search-days
                            (leff-time-format-date parsed))))))

(defun leff-time-prev-workday (date)
  "Return the nearest working day strictly before DATE as `(YEAR MONTH DAY)'."
  (let* ((parsed (leff-time-parse-date date))
         (base-abs (leff-time-to-absolute parsed))
         (step 1)
         (found nil))
    (while (and (<= step leff-time-max-search-days) (not found))
      (let ((cand (leff-time-from-absolute (- base-abs step))))
        (if (leff-time-workday-p cand)
            (setq found cand)
          (setq step (1+ step)))))
    (or found
        (error "%s" (leff-t 'time-err-no-workday
                            leff-time-max-search-days
                            (leff-time-format-date parsed))))))

(defun leff-time-shift-deadline (date &optional direction)
  "Shift deadline DATE to a working day if it falls on a non-working day.
If DATE is already a workday (`workday' or `short'), return DATE normalized
as `(YEAR MONTH DAY)'.
Otherwise, move to the nearest working day according to DIRECTION:
  `next' (default, or nil) — next working day after DATE;
  `prev'                   — previous working day before DATE."
  (let ((parsed (leff-time-parse-date date))
        (dir (or direction 'next)))
    (unless (memq dir '(next prev))
      (error "%s" (leff-t 'time-err-invalid-direction dir)))
    (if (leff-time-workday-p parsed)
        parsed
      (if (eq dir 'next)
          (leff-time-next-workday parsed)
        (leff-time-prev-workday parsed)))))

(defun leff-time-add-workdays (date n)
  "Return DATE shifted by N working days as `(YEAR MONTH DAY)'.
When N is 0, return DATE normalized without shifting.
When N > 0, advance N working days; when N < 0, step back |N| working days."
  (let ((cur (leff-time-parse-date date))
        (remaining (abs n))
        (step-fn (if (>= n 0) #'leff-time-next-workday #'leff-time-prev-workday)))
    (while (> remaining 0)
      (setq cur (funcall step-fn cur)
            remaining (1- remaining)))
    cur))

(defun leff-time-workdays-between (start end)
  "Return the number of working days in the inclusive range [START, END].
Both `workday' and `short' days are counted as working days.
Return 0 if START is strictly after END."
  (let ((a-start (leff-time-to-absolute start))
        (a-end (leff-time-to-absolute end))
        (count 0))
    (if (> a-start a-end)
        0
      (let ((cur a-start))
        (while (<= cur a-end)
          (when (leff-time-workday-p (leff-time-from-absolute cur))
            (setq count (1+ count)))
          (setq cur (1+ cur))))
      count)))

;; ============================================================================
;; 6. Period Boundaries and Month Ranges
;; ============================================================================

(defun leff-time-period-bounds (period &optional ref-date)
  "Return `(START-DATE . END-DATE)' for PERIOD containing REF-DATE.
PERIOD must be one of `week', `month', `quarter', `year' (or `day').
REF-DATE defaults to `leff-time-today' and may be `(YEAR MONTH DAY)' or
an ISO string \"YYYY-MM-DD\".
START-DATE and END-DATE are returned as canonical `(YEAR MONTH DAY)' lists."
  (let* ((d (if ref-date (leff-time-parse-date ref-date) (leff-time-today)))
         (year (nth 0 d))
         (month (nth 1 d)))
    (cond
     ((eq period 'day)
      (cons d d))
     ((eq period 'week)
      (let* ((dow (leff-time-day-of-week d))
             (week-start (leff-time--normalize-weekday leff-time-week-start-day))
             (back (mod (- dow week-start) 7))
             (start-abs (- (leff-time-to-absolute d) back)))
        (cons (leff-time-from-absolute start-abs)
              (leff-time-from-absolute (+ start-abs 6)))))
     ((eq period 'month)
      (cons (list year month 1)
            (list year month (calendar-last-day-of-month month year))))
     ((eq period 'quarter)
      (let* ((q-start-month (+ 1 (* 3 (/ (1- month) 3))))
             (q-end-month (+ q-start-month 2)))
        (cons (list year q-start-month 1)
              (list year q-end-month
                    (calendar-last-day-of-month q-end-month year)))))
     ((eq period 'year)
      (cons (list year 1 1)
            (list year 12 31)))
     (t
      (error "%s" (leff-t 'time-err-invalid-period period))))))

(defun leff-time-remaining-workdays (period &optional ref-date)
  "Return remaining working days from REF-DATE (inclusive) to end of PERIOD.
PERIOD is one of `day', `week', `month', `quarter', or `year'.
REF-DATE defaults to `leff-time-today'."
  (let* ((d (if ref-date (leff-time-parse-date ref-date) (leff-time-today)))
         (bounds (leff-time-period-bounds period d)))
    (leff-time-workdays-between d (cdr bounds))))

(defun leff-time-months-in-range (start end)
  "Return list of `(YEAR . MONTH)' pairs covering range [START, END].
Useful for loading the required monthly `hledger' journal files.
Return nil if START is strictly after END."
  (let* ((d-start (leff-time-parse-date start))
         (d-end (leff-time-parse-date end)))
    (if (leff-time-date-after-p d-start d-end)
        nil
      (let ((y (nth 0 d-start))
            (m (nth 1 d-start))
            (end-y (nth 0 d-end))
            (end-m (nth 1 d-end))
            (acc nil))
        (while (or (< y end-y) (and (= y end-y) (<= m end-m)))
          (push (cons y m) acc)
          (if (= m 12)
              (setq y (1+ y) m 1)
            (setq m (1+ m))))
        (nreverse acc)))))

;; ============================================================================
;; 7. Configuration and Manual Overrides API
;; ============================================================================

(defun leff-time-set-weekend-days (days)
  "Set base weekly weekend DAYS (list of integers 0..6 or weekday symbols).
Signals an error if DAYS is not a valid list or covers all 7 weekdays."
  (unless (listp days)
    (error "%s" (leff-t 'time-err-invalid-weekday days)))
  (let ((normalized (delete-dups (mapcar #'leff-time--normalize-weekday days))))
    (when (>= (length normalized) 7)
      (error "%s" (leff-t 'time-err-all-weekends)))
    (setq leff-time-weekend-days normalized)
    (leff-time--publish-updated :weekend-days normalized)
    normalized))

(defun leff-time-set-week-start-day (day)
  "Set first day of week to DAY (0..6 or weekday symbol)."
  (let ((norm (leff-time--normalize-weekday day)))
    (setq leff-time-week-start-day norm)
    (leff-time--publish-updated :week-start-day norm)
    norm))

(defun leff-time-set-use-emacs-holidays (enabled)
  "Enable or disable built-in Emacs `holidays' according to ENABLED."
  (let ((flag (not (null enabled))))
    (setq leff-time-use-emacs-holidays flag)
    (leff-time-clear-cache)
    (leff-time--publish-updated :use-emacs-holidays flag)
    flag))

(defun leff-time-set-override (date status &optional note)
  "Set manual override for DATE to STATUS (`holiday', `workday', or `short').
Optional NOTE is a descriptive string explaining the override.
Manual overrides always have the highest priority."
  (let* ((iso (leff-time-format-date date))
         (norm-status (leff-time--normalize-override-status status))
         (entry (list :status norm-status
                      :note (if (stringp note) (string-trim note) ""))))
    (puthash iso entry leff-time--manual-overrides)
    (leff-time--publish-updated :override-set (cons iso entry))
    entry))

(defun leff-time-remove-override (date)
  "Remove manual override for DATE, returning non-nil if one existed."
  (let* ((iso (leff-time-format-date date))
         (existed (not (null (gethash iso leff-time--manual-overrides)))))
    (when existed
      (remhash iso leff-time--manual-overrides)
      (leff-time--publish-updated :override-removed iso))
    existed))

(defun leff-time-get-override (date)
  "Return manual override plist for DATE, or nil if not overridden."
  (let ((entry (gethash (leff-time-format-date date) leff-time--manual-overrides)))
    (when entry (copy-sequence entry))))

(defun leff-time-list-overrides ()
  "Return sorted alist of all manual overrides: `((ISO . PLIST) ...)'."
  (let ((items nil))
    (maphash (lambda (k v)
               (push (cons k (copy-sequence v)) items))
             leff-time--manual-overrides)
    (sort items (lambda (a b) (string< (car a) (car b))))))

(defun leff-time-clear-overrides ()
  "Remove all manual date overrides."
  (clrhash leff-time--manual-overrides)
  (leff-time--publish-updated :overrides-cleared nil))

;; ============================================================================
;; 8. Calendar Pack Importers (.eld and .ics)
;; ============================================================================

(defun leff-time--generate-pack-id (prefix)
  "Generate a unique symbol pack ID starting with PREFIX."
  (setq leff-time--pack-counter (1+ leff-time--pack-counter))
  (intern (format "%s-%d" prefix leff-time--pack-counter)))

(defun leff-time--normalize-pack-id (pack-id prefix)
  "Normalize PACK-ID to a symbol, or generate one with PREFIX if nil."
  (cond
   ((symbolp pack-id) (if pack-id pack-id (leff-time--generate-pack-id prefix)))
   ((stringp pack-id)
    (let ((trimmed (string-trim pack-id)))
      (if (string-empty-p trimmed)
          (leff-time--generate-pack-id prefix)
        (intern trimmed))))
   (t (leff-time--generate-pack-id prefix))))

(defun leff-time--normalize-rule (rule)
  "Validate and normalize a recurring calendar RULE plist."
  (unless (and (listp rule) (keywordp (car rule)))
    (error "%s" (leff-t 'time-err-invalid-eld (format "%S" rule))))
  (let* ((rtype (plist-get rule :type))
         (month (plist-get rule :month))
         (status (leff-time--normalize-override-status
                  (or (plist-get rule :status) 'holiday)))
         (summary (or (plist-get rule :summary) ""))
         (from-year (plist-get rule :from-year))
         (until-year (plist-get rule :until-year)))
    (unless (and (integerp month) (<= 1 month) (<= month 12))
      (error "%s" (leff-t 'time-err-invalid-eld (format "month in %S" rule))))
    (cond
     ((eq rtype 'fixed)
      (let ((day (plist-get rule :day)))
        (unless (and (integerp day) (<= 1 day) (<= day 31))
          (error "%s" (leff-t 'time-err-invalid-eld (format "day in %S" rule))))
        (list :type 'fixed
              :month month
              :day day
              :status status
              :summary (if (stringp summary) summary "")
              :from-year (and (integerp from-year) from-year)
              :until-year (and (integerp until-year) until-year))))
     ((eq rtype 'float)
      (let ((weekday (leff-time--normalize-weekday (plist-get rule :weekday)))
            (nth (plist-get rule :nth)))
        (unless (and (integerp nth) (not (= nth 0)) (<= -5 nth) (<= nth 5))
          (error "%s" (leff-t 'time-err-invalid-eld (format "nth in %S" rule))))
        (list :type 'float
              :month month
              :weekday weekday
              :nth nth
              :status status
              :summary (if (stringp summary) summary "")
              :from-year (and (integerp from-year) from-year)
              :until-year (and (integerp until-year) until-year))))
     (t
      (error "%s" (leff-t 'time-err-invalid-eld (format "rule type %S" rtype)))))))

(defun leff-time--parse-eld-date-item (item)
  "Parse a single date entry ITEM from an `.eld' calendar pack.
Returns `(ISO . (:status SYM :summary STR))'."
  (cond
   ;; Bare date string or (Y M D) list -> holiday with empty summary
   ((or (stringp item) (leff-time-date-list-p item))
    (cons (leff-time-format-date item)
          (list :status 'holiday :summary "")))
   ;; Pair or list starting with date
   ((and (consp item) (leff-time-valid-date-p (car item)))
    (let ((iso (leff-time-format-date (car item)))
          (spec (cdr item)))
      (cond
       ((null spec)
        (cons iso (list :status 'holiday :summary "")))
       ((symbolp spec)
        (cons iso (list :status (leff-time--normalize-override-status spec)
                        :summary "")))
       ((stringp spec)
        (cons iso (list :status 'holiday :summary (string-trim spec))))
       ;; Plist: (:status holiday :summary "...")
       ((and (listp spec) (keywordp (car spec)))
        (let ((st (leff-time--normalize-override-status
                   (or (plist-get spec :status) 'holiday)))
              (sum (or (plist-get spec :summary)
                       (plist-get spec :note)
                       "")))
          (cons iso (list :status st
                          :summary (if (stringp sum) (string-trim sum) "")))))
       ;; Cons (STATUS . SUMMARY) or list (STATUS SUMMARY)
       ((consp spec)
        (let* ((st (leff-time--normalize-override-status (car spec)))
               (rest (cdr spec))
               (sum (cond ((stringp rest) rest)
                          ((and (consp rest) (stringp (car rest))) (car rest))
                          (t ""))))
          (cons iso (list :status st :summary (string-trim sum)))))
       (t
        (error "%s" (leff-t 'time-err-invalid-eld (format "%S" item)))))))
   (t
    (error "%s" (leff-t 'time-err-invalid-eld (format "%S" item))))))

(defun leff-time-parse-eld-data (data &optional pack-id pack-name)
  "Parse Emacs Lisp calendar pack DATA without evaluating it.
DATA may be:
  - A plist with keys `:id', `:name', `:dates' (or `:entries'), and `:rules';
  - An alist mapping dates to status/summary specs;
  - A list of ISO date strings or `(YEAR MONTH DAY)' lists.
Return a normalized pack plist ready for registration."
  (unless (listp data)
    (error "%s" (leff-t 'time-err-invalid-eld (format "%S" data))))
  (let* ((is-plist (and (consp data) (keywordp (car data))))
         (raw-id (or pack-id (and is-plist (plist-get data :id))))
         (id (leff-time--normalize-pack-id raw-id "eld"))
         (name (or pack-name
                   (and is-plist (plist-get data :name))
                   (symbol-name id)))
         (raw-dates (if is-plist
                        (or (plist-get data :dates) (plist-get data :entries))
                      data))
         (raw-rules (and is-plist (plist-get data :rules)))
         (table (make-hash-table :test 'equal))
         (rules nil))
    (dolist (item raw-dates)
      (let ((parsed (leff-time--parse-eld-date-item item)))
        (puthash (car parsed) (cdr parsed) table)))
    (dolist (rule raw-rules)
      (push (leff-time--normalize-rule rule) rules))
    (list :id id
          :name (if (stringp name) name (format "%s" name))
          :format 'eld
          :entries table
          :rules (nreverse rules))))

(defun leff-time-parse-eld-string (content &optional pack-id pack-name)
  "Safely read and parse `.eld' calendar pack CONTENT string.
Does not evaluate any Lisp expressions."
  (unless (stringp content)
    (error "%s" (leff-t 'time-err-invalid-eld "non-string input")))
  (let ((data
         (condition-case err
             (let ((read-circle nil))
               (car (read-from-string content)))
           (error
            (error "%s" (leff-t 'time-err-invalid-eld
                                (error-message-string err)))))))
    (leff-time-parse-eld-data data pack-id pack-name)))

(defun leff-time--ics-unescape (str)
  "Unescape RFC 5545 text escapes in STR."
  (replace-regexp-in-string
   "\\\\\\([\\\\,;nN]\\)"
   (lambda (m)
     (let ((ch (substring m 1 2)))
       (cond
        ((string= ch "\\") "\\")
        ((string= ch ",") ",")
        ((string= ch ";") ";")
        (t " "))))
   str t t))

(defun leff-time--ics-parse-date-value (val)
  "Parse an ICS DTSTART/DTEND value VAL.
Return `(PARSED-DATE . HAS-NONZERO-TIME-P)' or nil if unrecognized."
  (let ((trimmed (string-trim val)))
    (when (string-match
           "\\`\\([0-9]\\{4\\}\\)-?\\([0-9]\\{2\\}\\)-?\\([0-9]\\{2\\}\\)\\(?:T\\([0-9]\\{2\\}\\):?\\([0-9]\\{2\\}\\):?\\([0-9]\\{2\\}\\)?\\)?"
           trimmed)
      (let* ((y (string-to-number (match-string 1 trimmed)))
             (m (string-to-number (match-string 2 trimmed)))
             (d (string-to-number (match-string 3 trimmed)))
             (hh (match-string 4 trimmed))
             (mm (match-string 5 trimmed))
             (ss (match-string 6 trimmed))
             (parsed (leff-time-parse-date (list y m d) t))
             (nonzero-time
              (and hh
                   (or (/= (string-to-number hh) 0)
                       (and mm (/= (string-to-number mm) 0))
                       (and ss (/= (string-to-number ss) 0))))))
        (when parsed
          (cons parsed nonzero-time))))))

(defun leff-time--ics-parse-yearly-rrule (rrule)
  "Check if RRULE is a simple yearly recurrence.
Return `(:yearly t :until-year YEAR-OR-NIL)' or nil."
  (when (and (stringp rrule) (not (string-empty-p rrule)))
    (let* ((parts (split-string (upcase (string-trim rrule)) ";" t))
           (freq nil)
           (interval 1)
           (until-year nil)
           (complex nil))
      (dolist (part parts)
        (let* ((kv (split-string part "="))
               (k (car kv))
               (v (cadr kv)))
          (cond
           ((string= k "FREQ") (setq freq v))
           ((string= k "INTERVAL") (setq interval (string-to-number (or v "1"))))
           ((string= k "UNTIL")
            (when (and v (string-match "\\`\\([0-9]\\{4\\}\\)" v))
              (setq until-year (string-to-number (match-string 1 v)))))
           ((member k '("BYDAY" "BYMONTHDAY" "BYSETPOS" "BYWEEKNO" "BYYEARDAY" "COUNT"))
            (setq complex t)))))
      (when (and (string= freq "YEARLY") (= interval 1) (not complex))
        (list :yearly t :until-year until-year)))))

(defun leff-time--ics-commit-event (ev default-status table rules-cell)
  "Store parsed VEVENT plist EV into TABLE and/or RULES-CELL."
  (let* ((dtstart-raw (plist-get ev :dtstart))
         (start-info (and dtstart-raw (leff-time--ics-parse-date-value dtstart-raw))))
    (when start-info
      (let* ((start-date (car start-info))
             (dtend-raw (plist-get ev :dtend))
             (end-info (and dtend-raw (leff-time--ics-parse-date-value dtend-raw)))
             (start-abs (leff-time-to-absolute start-date))
             (end-abs
              (if (null end-info)
                  start-abs
                (let* ((end-date (car end-info))
                       (end-nonzero (cdr end-info))
                       (raw-end-abs (leff-time-to-absolute end-date)))
                  (cond
                   ((<= raw-end-abs start-abs) start-abs)
                   ;; RFC 5545: VALUE=DATE and midnight DTEND are exclusive.
                   ((not end-nonzero) (max start-abs (1- raw-end-abs)))
                   (t raw-end-abs)))))
             (clamped-end (min end-abs (+ start-abs (1- leff-time--ics-max-event-span))))
             (summary (or (plist-get ev :summary) ""))
             (status (or (let ((xst (plist-get ev :status)))
                           (and xst (leff-time--normalize-override-status xst t)))
                         default-status))
             (rrule-info (leff-time--ics-parse-yearly-rrule (plist-get ev :rrule))))
        (if rrule-info
            (let ((cur start-abs))
              (while (<= cur clamped-end)
                (let ((d (leff-time-from-absolute cur)))
                  (push (list :type 'fixed
                              :month (nth 1 d)
                              :day (nth 2 d)
                              :status status
                              :summary summary
                              :from-year (nth 0 d)
                              :until-year (plist-get rrule-info :until-year))
                        (car rules-cell)))
                (setq cur (1+ cur))))
          (let ((cur start-abs))
            (while (<= cur clamped-end)
              (let ((iso (leff-time-format-date (leff-time-from-absolute cur))))
                (puthash iso (list :status status :summary summary) table))
              (setq cur (1+ cur)))))))))

(defun leff-time-parse-ics-string (content &optional pack-id pack-name default-status)
  "Parse simple iCalendar (`.ics') CONTENT with `DTSTART' and `SUMMARY'.
Supports RFC 5545 line unfolding, `DTSTART', optional `DTEND' (multi-day
all-day spans), `SUMMARY', optional `X-LEFF-STATUS', `X-WR-CALNAME', and
simple `RRULE:FREQ=YEARLY'.
DEFAULT-STATUS defaults to `holiday'.
Return a normalized pack plist ready for registration."
  (unless (stringp content)
    (error "%s" (leff-t 'time-err-invalid-ics "non-string input")))
  (let* ((status (leff-time--normalize-override-status (or default-status 'holiday)))
         (unix (replace-regexp-in-string "\r\n" "\n" content t t))
         (unix (replace-regexp-in-string "\r" "\n" unix t t))
         (unfolded (replace-regexp-in-string "\n[ \t]" "" unix t t))
         (lines (split-string unfolded "\n"))
         (table (make-hash-table :test 'equal))
         (rules-cell (list nil))
         (cal-name nil)
         (in-event nil)
         (cur-event nil)
         (has-vcal nil))
    (dolist (line lines)
      (let ((trimmed (string-trim-right line)))
        (when (not (string-empty-p trimmed))
          (let ((colon (string-match ":" trimmed)))
            (when colon
              (let* ((left (substring trimmed 0 colon))
                     (val (substring trimmed (1+ colon)))
                     (prop (upcase (car (split-string left ";")))))
                (cond
                 ((and (string= prop "BEGIN") (string= (upcase (string-trim val)) "VCALENDAR"))
                  (setq has-vcal t))
                 ((and (string= prop "BEGIN") (string= (upcase (string-trim val)) "VEVENT"))
                  (setq in-event t
                        cur-event nil))
                 ((and (string= prop "END") (string= (upcase (string-trim val)) "VEVENT"))
                  (when in-event
                    (leff-time--ics-commit-event cur-event status table rules-cell))
                  (setq in-event nil
                        cur-event nil))
                 ((and (not in-event) (string= prop "X-WR-CALNAME"))
                  (setq cal-name (string-trim (leff-time--ics-unescape val))))
                 (in-event
                  (cond
                   ((string= prop "DTSTART")
                    (setq cur-event (plist-put cur-event :dtstart val)))
                   ((string= prop "DTEND")
                    (setq cur-event (plist-put cur-event :dtend val)))
                   ((string= prop "SUMMARY")
                    (setq cur-event
                          (plist-put cur-event :summary
                                     (string-trim (leff-time--ics-unescape val)))))
                   ((string= prop "RRULE")
                    (setq cur-event (plist-put cur-event :rrule val)))
                   ((string= prop "X-LEFF-STATUS")
                    (setq cur-event (plist-put cur-event :status val))))))))))))
    (when (and (not has-vcal) (= (hash-table-count table) 0) (null (car rules-cell)))
      (error "%s" (leff-t 'time-err-invalid-ics "no VCALENDAR or VEVENT entries found")))
    (let ((id (leff-time--normalize-pack-id pack-id "ics")))
      (list :id id
            :name (or pack-name cal-name (leff-t 'time-default-pack-name))
            :format 'ics
            :entries table
            :rules (nreverse (car rules-cell))))))

(defun leff-time--register-pack (pack)
  "Insert or replace PACK at the head of `leff-time--imported-packs'."
  (let ((id (plist-get pack :id)))
    (setq leff-time--imported-packs
          (cons (cons id pack)
                (assq-delete-all id leff-time--imported-packs)))
    (leff-time--publish-updated :pack-imported id)
    id))

(defun leff-time-import-eld-data (data &optional pack-id pack-name)
  "Import a calendar pack from Emacs Lisp DATA and return its pack ID."
  (leff-time--register-pack (leff-time-parse-eld-data data pack-id pack-name)))

(defun leff-time-import-eld-string (content &optional pack-id pack-name)
  "Import an `.eld' calendar pack from string CONTENT and return its pack ID."
  (leff-time--register-pack (leff-time-parse-eld-string content pack-id pack-name)))

(defun leff-time-import-ics-string (content &optional pack-id pack-name default-status)
  "Import an `.ics' calendar pack from string CONTENT and return its pack ID.
DEFAULT-STATUS defaults to `holiday'."
  (leff-time--register-pack
   (leff-time-parse-ics-string content pack-id pack-name default-status)))

(defun leff-time-remove-pack (pack-id)
  "Remove imported calendar pack with PACK-ID.
Return non-nil if a pack was removed."
  (let* ((id (if (stringp pack-id) (intern pack-id) pack-id))
         (existed (not (null (assq id leff-time--imported-packs)))))
    (when existed
      (setq leff-time--imported-packs
            (assq-delete-all id leff-time--imported-packs))
      (leff-time--publish-updated :pack-removed id))
    existed))

(defun leff-time-list-packs ()
  "Return metadata summaries for all imported calendar packs."
  (mapcar (lambda (pair)
            (let* ((pack (cdr pair))
                   (entries (plist-get pack :entries))
                   (rules (plist-get pack :rules)))
              (list :id (plist-get pack :id)
                    :name (plist-get pack :name)
                    :format (plist-get pack :format)
                    :entries-count (if (hash-table-p entries)
                                       (hash-table-count entries)
                                     0)
                    :rules-count (length rules))))
          leff-time--imported-packs))

(defun leff-time-clear-packs ()
  "Remove all imported calendar packs."
  (setq leff-time--imported-packs nil)
  (leff-time--publish-updated :packs-cleared nil))

;; ============================================================================
;; 9. State Serialization (for Persistence via `leff-vault')
;; ============================================================================

(defun leff-time-export-state ()
  "Export complete production calendar state as a pure printable plist.
Intended for serialization and encrypted storage via `leff-vault'."
  (let ((packs-out
         (mapcar
          (lambda (pair)
            (let* ((pack (cdr pair))
                   (entries (plist-get pack :entries))
                   (dates nil))
              (when (hash-table-p entries)
                (maphash (lambda (k v)
                           (push (cons k (copy-sequence v)) dates))
                         entries))
              (setq dates (sort dates (lambda (a b) (string< (car a) (car b)))))
              (list :id (plist-get pack :id)
                    :name (plist-get pack :name)
                    :format (plist-get pack :format)
                    :dates dates
                    :rules (mapcar #'copy-sequence (plist-get pack :rules)))))
          leff-time--imported-packs)))
    (list :version 1
          :weekend-days (copy-sequence leff-time-weekend-days)
          :week-start-day leff-time-week-start-day
          :use-emacs-holidays (not (null leff-time-use-emacs-holidays))
          :manual-overrides (leff-time-list-overrides)
          :imported-packs packs-out)))

(defun leff-time-import-state (state)
  "Restore production calendar configuration and data from STATE plist.
Validates all entries before mutating live state."
  (unless (and (listp state) (keywordp (car state)))
    (error "%s" (leff-t 'time-err-invalid-state (format "%S" state))))
  (let* ((raw-weekends (if (plist-member state :weekend-days)
                           (plist-get state :weekend-days)
                         '(6 0)))
         (weekends (delete-dups (mapcar #'leff-time--normalize-weekday raw-weekends)))
         (week-start (leff-time--normalize-weekday
                      (if (plist-member state :week-start-day)
                          (plist-get state :week-start-day)
                        1)))
         (use-emacs (not (null (plist-get state :use-emacs-holidays))))
         (new-overrides (make-hash-table :test 'equal))
         (new-packs nil))
    (when (>= (length weekends) 7)
      (error "%s" (leff-t 'time-err-all-weekends)))
    (dolist (pair (plist-get state :manual-overrides))
      (unless (consp pair)
        (error "%s" (leff-t 'time-err-invalid-state (format "%S" pair))))
      (let* ((iso (leff-time-format-date (car pair)))
             (val (cdr pair))
             (st (leff-time--normalize-override-status (plist-get val :status)))
             (note (or (plist-get val :note) "")))
        (puthash iso (list :status st :note (if (stringp note) note "")) new-overrides)))
    (dolist (p (plist-get state :imported-packs))
      (let* ((parsed (leff-time-parse-eld-data p (plist-get p :id) (plist-get p :name)))
             (fmt (or (plist-get p :format) 'eld)))
        (setq parsed (plist-put parsed :format (if (memq fmt '(eld ics)) fmt 'eld)))
        (push (cons (plist-get parsed :id) parsed) new-packs)))
    (setq leff-time-weekend-days weekends
          leff-time-week-start-day week-start
          leff-time-use-emacs-holidays use-emacs
          leff-time--manual-overrides new-overrides
          leff-time--imported-packs (nreverse new-packs))
    (leff-time-clear-cache)
    (leff-time--publish-updated :state-imported nil)
    t))

(defun leff-time-serialize-state ()
  "Serialize current production calendar state to a Lisp-readable string."
  (let ((print-length nil)
        (print-level nil)
        (print-circle nil))
    (prin1-to-string (leff-time-export-state))))

(defun leff-time-deserialize-state (str)
  "Safely parse STR and restore production calendar state."
  (unless (stringp str)
    (error "%s" (leff-t 'time-err-invalid-state "non-string input")))
  (let ((state
         (condition-case err
             (let ((read-circle nil))
               (car (read-from-string str)))
           (error
            (error "%s" (leff-t 'time-err-invalid-state
                                (error-message-string err)))))))
    (leff-time-import-state state)))

(defun leff-time-reset ()
  "Reset production calendar settings, overrides, imported packs, and caches."
  (setq leff-time-weekend-days '(6 0)
        leff-time-week-start-day 1
        leff-time-use-emacs-holidays nil
        leff-time--imported-packs nil
        leff-time--pack-counter 0)
  (clrhash leff-time--manual-overrides)
  (leff-time-clear-cache)
  (leff-time--publish-updated :reset nil))

;; ============================================================================
;; 10. Localized Presentation Helpers
;; ============================================================================

(defun leff-time-status-label (status)
  "Return localized display label for day STATUS symbol."
  (cond
   ((eq status 'workday) (leff-t 'time-status-workday))
   ((eq status 'weekend) (leff-t 'time-status-weekend))
   ((eq status 'holiday) (leff-t 'time-status-holiday))
   ((eq status 'short) (leff-t 'time-status-short))
   (t (error "%s" (leff-t 'time-err-invalid-status status)))))

(defun leff-time-period-label (period)
  "Return localized display label for PERIOD symbol."
  (cond
   ((eq period 'day) (leff-t 'time-period-day))
   ((eq period 'week) (leff-t 'time-period-week))
   ((eq period 'month) (leff-t 'time-period-month))
   ((eq period 'quarter) (leff-t 'time-period-quarter))
   ((eq period 'year) (leff-t 'time-period-year))
   (t (error "%s" (leff-t 'time-err-invalid-period period)))))

(defun leff-time-weekday-name (weekday &optional short)
  "Return localized name for WEEKDAY (0 = Sunday .. 6 = Saturday).
When SHORT is non-nil, return the abbreviated weekday name."
  (let ((d (leff-time--normalize-weekday weekday)))
    (leff-t (intern (format (if short "time-dow-short-%d" "time-dow-%d") d)))))

(defun leff-time-month-name (month)
  "Return localized name for MONTH (1..12)."
  (unless (and (integerp month) (<= 1 month) (<= month 12))
    (error "%s" (leff-t 'time-err-invalid-date (list 2000 month 1))))
  (leff-t (intern (format "time-month-%d" month))))

(provide 'leff-time)
;;; leff-time.el ends here
