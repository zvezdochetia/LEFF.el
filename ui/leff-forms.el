;;; leff-forms.el --- Declarative widget-based form builder for LEFF -*- lexical-binding: t; -*-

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

;; Declarative form-buffer builder on top of Emacs's built-in `widget'
;; and `wid-edit' libraries, designed for predictable operation across
;; desktop GUI, terminal (TTY), and Android builds of GNU Emacs 27.2+.
;;
;; Key features:
;; - Declarative field specifications:
;;   * `:text'         - single-line or multi-line (`:multiline t') text input.
;;   * `:number'       - exact decimal input validated via `leff-math-parse'
;;                       (no binary floats), supporting `:min', `:max',
;;                       `:positive', `:non-negative', and `:decimals'.
;;   * `:date'         - strict ISO 8601 `YYYY-MM-DD' date input validated via
;;                       `leff-time-parse-date', defaulting to today, with a
;;                       `[Today]' button and `C-SPC' quick presets.
;;   * `:choice'       - selection from a list via `completing-read' (or
;;                       `radio-button-choice' when `:style radio').
;;   * `:checkbox'     - boolean toggle (`t' / `nil').
;;   * `:autocomplete' - editable text field backed by a static list or
;;                       candidate generator function, with an adjacent
;;                       `[...]' button plus `C-SPC' (`C-@') and `TAB' inside
;;                       the field invoking `completing-read' (avoiding OS
;;                       `M-TAB' conflicts).
;;   * `:repeat'       - dynamic list of rows with `[+]' / `[-]' controls,
;;                       supporting both composite multi-field rows (e.g.,
;;                       `hledger' postings) and scalar item rows.
;; - Collapsible sections (`:collapsible t') so everyday forms stay compact
;;   while advanced fields expand in one click or keystroke.
;; - Inline validation errors highlighted directly next to problematic fields
;;   without mutating widget text boundaries; collapsed sections containing
;;   errors expand automatically on submit.
;; - Runtime security hardening via `leff-sec-harden-buffer' and automatic
;;   memory wiping via `leff-sec-wipe-buffer' when `:secret-p' is non-nil.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'widget)
(require 'wid-edit)
(require 'leff-sec)
(require 'leff-i18n)
(require 'leff-math)
(require 'leff-time)

;; Forward declarations for internal `wid-edit' buffer-local tracking lists.
(defvar widget-field-list)
(defvar widget-field-new)
(defvar widget-field-was)

;; ============================================================================
;; 1. Localization
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((forms-btn-save             . "Save")
   (forms-btn-cancel           . "Cancel")
   (forms-btn-add              . "Add")
   (forms-btn-remove           . "Remove")
   (forms-btn-choose           . "Choose...")
   (forms-btn-today            . "Today")
   (forms-choice-none          . "-- None --")
   (forms-protected-badge      . "[Protected]")
   (forms-advanced-section     . "Advanced")
   (forms-section-count        . "%d field(s)")
   (forms-repeat-empty         . "(no items)")
   (forms-repeat-item-header   . "#%d")
   (forms-hint-date            . "YYYY-MM-DD")
   (forms-hint-keys            . "C-c C-c: Save | C-c C-k / q: Cancel | TAB / C-SPC: Complete | S-TAB: Prev")
   (forms-prompt-complete      . "%s: ")
   (forms-prompt-choice        . "Select %s: ")
   (forms-prompt-date          . "Date (%s): ")
   (forms-date-today           . "Today")
   (forms-date-yesterday       . "Yesterday")
   (forms-date-tomorrow        . "Tomorrow")
   (forms-no-candidates        . "No completions available for %s.")
   (forms-no-options           . "No options available for %s.")
   (forms-not-in-autocomplete  . "Point is not in an autocomplete field.")
   (forms-err-required         . "Field is required")
   (forms-err-invalid-number   . "Invalid number: %s")
   (forms-err-number-positive  . "Value must be greater than zero")
   (forms-err-number-non-neg   . "Value must be zero or greater")
   (forms-err-number-min       . "Value must be at least %s")
   (forms-err-number-max       . "Value must be at most %s")
   (forms-err-invalid-date     . "Invalid date (expected YYYY-MM-DD): %s")
   (forms-err-invalid-choice   . "Invalid selection: %s")
   (forms-err-must-match       . "Value must match an allowed candidate: %s")
   (forms-err-min-items        . "At least %d item(s) required")
   (forms-err-max-items        . "At most %d item(s) allowed")
   (forms-err-validation-sum   . "Validation failed (%d error(s)). Check highlighted fields.")
   (forms-err-not-form-buffer  . "Current buffer is not a LEFF form.")
   (forms-err-missing-name     . "Form field specification is missing :name: %S")
   (forms-err-unknown-type     . "Unknown form field type: %S")
   (forms-msg-saved            . "Form submitted.")
   (forms-msg-cancelled        . "Form cancelled.")))

(leff-i18n-register-dict
 'ru
 '((forms-btn-save             . "Сохранить")
   (forms-btn-cancel           . "Отмена")
   (forms-btn-add              . "Добавить")
   (forms-btn-remove           . "Удалить")
   (forms-btn-choose           . "Выбрать...")
   (forms-btn-today            . "Сегодня")
   (forms-choice-none          . "-- Не выбрано --")
   (forms-protected-badge      . "[Защищено]")
   (forms-advanced-section     . "Дополнительно")
   (forms-section-count        . "полей: %d")
   (forms-repeat-empty         . "(нет записей)")
   (forms-repeat-item-header   . "#%d")
   (forms-hint-date            . "ГГГГ-ММ-ДД")
   (forms-hint-keys            . "C-c C-c: Сохранить | C-c C-k / q: Отмена | TAB / C-SPC: Выбор | S-TAB: Назад")
   (forms-prompt-complete      . "%s: ")
   (forms-prompt-choice        . "Выберите (%s): ")
   (forms-prompt-date          . "Дата (%s): ")
   (forms-date-today           . "Сегодня")
   (forms-date-yesterday       . "Вчера")
   (forms-date-tomorrow        . "Завтра")
   (forms-no-candidates        . "Нет вариантов автодополнения для поля «%s».")
   (forms-no-options           . "Нет доступных вариантов для поля «%s».")
   (forms-not-in-autocomplete  . "Курсор не находится в поле с автодополнением.")
   (forms-err-required         . "Обязательное поле")
   (forms-err-invalid-number   . "Некорректное число: %s")
   (forms-err-number-positive  . "Значение должно быть больше нуля")
   (forms-err-number-non-neg   . "Значение не может быть отрицательным")
   (forms-err-number-min       . "Значение должно быть не меньше %s")
   (forms-err-number-max       . "Значение должно быть не больше %s")
   (forms-err-invalid-date     . "Некорректная дата (ожидается ГГГГ-ММ-ДД): %s")
   (forms-err-invalid-choice   . "Недопустимый вариант: %s")
   (forms-err-must-match       . "Значение должно быть из допустимого списка: %s")
   (forms-err-min-items        . "Требуется минимум записей: %d")
   (forms-err-max-items        . "Допускается максимум записей: %d")
   (forms-err-validation-sum   . "Ошибки проверки (%d). Проверьте подсвеченные поля.")
   (forms-err-not-form-buffer  . "Текущий буфер не является формой LEFF.")
   (forms-err-missing-name     . "В спецификации поля формы отсутствует :name: %S")
   (forms-err-unknown-type     . "Неизвестный тип поля формы: %S")
   (forms-msg-saved            . "Форма сохранена.")
   (forms-msg-cancelled        . "Форма отменена.")))

;; ============================================================================
;; 2. Customization & Faces
;; ============================================================================

(defgroup leff-forms nil
  "Declarative widget-based form buffers for LEFF."
  :group 'leff
  :prefix "leff-forms-")

(defcustom leff-forms-default-field-size 28
  "Default visible width in characters for single-line editable fields."
  :type 'integer
  :group 'leff-forms)

(defcustom leff-forms-number-field-size 18
  "Default visible width in characters for `:number' fields."
  :type 'integer
  :group 'leff-forms)

(defcustom leff-forms-date-field-size 12
  "Default visible width in characters for `:date' fields."
  :type 'integer
  :group 'leff-forms)

(defcustom leff-forms-max-label-width 22
  "Maximum aligned label column width in characters."
  :type 'integer
  :group 'leff-forms)

(defcustom leff-forms-separator-width 60
  "Default width of ASCII section divider lines."
  :type 'integer
  :group 'leff-forms)

(defface leff-forms-title-face
  '((t :inherit bold :height 1.15))
  "Face for the form title."
  :group 'leff-forms)

(defface leff-forms-description-face
  '((t :inherit shadow))
  "Face for optional form description text."
  :group 'leff-forms)

(defface leff-forms-label-face
  '((t :inherit bold))
  "Face for field labels."
  :group 'leff-forms)

(defface leff-forms-required-face
  '((t :inherit error :weight bold))
  "Face for the required-field indicator asterisk."
  :group 'leff-forms)

(defface leff-forms-hint-face
  '((t :inherit shadow))
  "Face for field hints and footer keybinding instructions."
  :group 'leff-forms)

(defface leff-forms-section-face
  '((t :inherit font-lock-function-name-face :weight bold))
  "Face for section headers."
  :group 'leff-forms)

(defface leff-forms-error-face
  '((t :inherit error :weight bold))
  "Face for inline field validation errors."
  :group 'leff-forms)

(defface leff-forms-secret-badge-face
  '((t :inherit warning :weight bold))
  "Face for the protected-buffer badge shown when `:secret-p' is non-nil."
  :group 'leff-forms)

(defface leff-forms-separator-face
  '((t :inherit shadow))
  "Face for ASCII horizontal divider lines."
  :group 'leff-forms)

;; ============================================================================
;; 3. Internal Data Structures & Constants
;; ============================================================================

(defconst leff-forms--valid-types
  '(:text :number :date :choice :checkbox :autocomplete :repeat :section)
  "List of supported field specification `:type' keywords.")

(cl-defstruct (leff-forms--state
               (:constructor leff-forms--make-state))
  "Buffer-local runtime state of an open LEFF form."
  title
  description
  nodes
  values
  collapsed
  widgets
  error-overlays
  form-error-marker
  on-submit
  on-cancel
  validate
  secret-p
  result-format
  submit-label
  cancel-label
  prev-buffer
  label-width)

(defvar-local leff-forms--state nil
  "Buffer-local `leff-forms--state' instance for the active LEFF form.")

;; ============================================================================
;; 4. Keymaps & Major Mode
;; ============================================================================

(defvar leff-forms-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map widget-keymap)
    (define-key map (kbd "C-c C-c") #'leff-forms-submit)
    (define-key map (kbd "C-c C-k") #'leff-forms-cancel)
    (define-key map (kbd "C-c C-e") #'leff-forms-toggle-all-sections)
    (define-key map (kbd "q")       #'leff-forms-quit-or-self-insert)
    (define-key map (kbd "M-n")     #'widget-forward)
    (define-key map (kbd "M-p")     #'widget-backward)
    map)
  "Keymap active in `leff-forms-mode' outside editable text fields.")

(defvar leff-forms-field-keymap
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map widget-field-keymap)
    (define-key map (kbd "C-c C-c")   #'leff-forms-submit)
    (define-key map (kbd "C-c C-k")   #'leff-forms-cancel)
    (define-key map (kbd "C-c C-e")   #'leff-forms-toggle-all-sections)
    (define-key map (kbd "RET")       #'leff-forms-field-next)
    (define-key map (kbd "C-m")       #'leff-forms-field-next)
    (define-key map (kbd "M-n")       #'widget-forward)
    (define-key map (kbd "M-p")       #'widget-backward)
    (define-key map (kbd "<backtab>") #'widget-backward)
    (define-key map (kbd "S-TAB")     #'widget-backward)
    map)
  "Keymap active inside single-line LEFF editable fields.")

(defvar leff-forms-multiline-field-keymap
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map widget-text-keymap)
    (define-key map (kbd "C-c C-c")   #'leff-forms-submit)
    (define-key map (kbd "C-c C-k")   #'leff-forms-cancel)
    (define-key map (kbd "C-c C-e")   #'leff-forms-toggle-all-sections)
    (define-key map (kbd "M-n")       #'widget-forward)
    (define-key map (kbd "M-p")       #'widget-backward)
    (define-key map (kbd "<backtab>") #'widget-backward)
    (define-key map (kbd "S-TAB")     #'widget-backward)
    map)
  "Keymap active inside multi-line `:text' fields.")

(defvar leff-forms-autocomplete-field-keymap
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map leff-forms-field-keymap)
    (define-key map (kbd "C-SPC") #'leff-forms-autocomplete-at-point)
    (define-key map (kbd "C-@")   #'leff-forms-autocomplete-at-point)
    (define-key map (kbd "TAB")   #'leff-forms-autocomplete-at-point)
    (define-key map (kbd "<tab>") #'leff-forms-autocomplete-at-point)
    (define-key map (kbd "M-TAB") #'leff-forms-autocomplete-at-point)
    (define-key map (kbd "C-M-i") #'leff-forms-autocomplete-at-point)
    map)
  "Keymap active inside `:autocomplete' fields.
Binds `C-SPC' (`C-@') and `TAB' to `completing-read' completion so
completion works reliably on desktop GUI, TTY, and Android without
conflicting with window-manager `M-TAB'.")

(defvar leff-forms-date-field-keymap
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map leff-forms-field-keymap)
    (define-key map (kbd "C-SPC") #'leff-forms-date-quick-pick-at-point)
    (define-key map (kbd "C-@")   #'leff-forms-date-quick-pick-at-point)
    map)
  "Keymap active inside `:date' fields.")

(define-derived-mode leff-forms-mode special-mode "LEFF-Form"
  "Major mode for declarative LEFF widget forms.
\\{leff-forms-mode-map}"
  (setq-local truncate-lines nil)
  (setq-local word-wrap t)
  (setq-local widget-push-button-prefix "[")
  (setq-local widget-push-button-suffix "]")
  (setq-local widget-link-prefix "[")
  (setq-local widget-link-suffix "]")
  (setq-local widget-skip-inactive t)
  ;; `special-mode' sets `buffer-read-only' to t; `widget.el' manages
  ;; read-only regions via text properties so editable fields stay writable.
  (setq buffer-read-only nil))

;; ============================================================================
;; 5. General Helpers
;; ============================================================================

(defun leff-forms--resolve-text (val)
  "Resolve VAL into a display string.
If VAL is a symbol registered in `leff-i18n', translates it via `leff-t'."
  (cond
   ((null val) "")
   ((stringp val) val)
   ((and (symbolp val) (leff-i18n-has-key-p val))
    (leff-t val))
   ((keywordp val)
    (capitalize (substring (symbol-name val) 1)))
   ((symbolp val)
    (capitalize (symbol-name val)))
   (t (format "%s" val))))

(defun leff-forms--field-label (spec)
  "Return the human-readable label string for field SPEC."
  (let ((lbl (or (plist-get spec :label) (plist-get spec :title))))
    (if lbl
        (leff-forms--resolve-text lbl)
      (leff-forms--resolve-text (plist-get spec :name)))))

(defun leff-forms--separator-string ()
  "Return an ASCII horizontal divider line matching current window width."
  (let* ((win-w (max 24 (- (window-body-width) 4)))
         (width (min leff-forms-separator-width win-w)))
    (propertize (make-string width ?-) 'face 'leff-forms-separator-face)))

(defun leff-forms--effective-field-size (spec default-size)
  "Return visible character width for editable field SPEC."
  (let* ((req (or (plist-get spec :size) default-size))
         (win-w (max 16 (- (window-body-width) 12))))
    (max 4 (min req win-w))))

(defun leff-forms--lookup-initial (initial name)
  "Look up field NAME in INITIAL (alist, plist, or hash-table).
Returns a cons cell `(FOUND-P . VALUE)'."
  (cond
   ((null initial) (cons nil nil))
   ((hash-table-p initial)
    (let* ((missing (make-symbol "missing"))
           (val (gethash name initial missing)))
      (if (not (eq val missing))
          (cons t val)
        (let ((alt (leff-forms--alternate-name name)))
          (if alt
              (let ((val2 (gethash alt initial missing)))
                (if (not (eq val2 missing))
                    (cons t val2)
                  (cons nil nil)))
            (cons nil nil))))))
   ;; Alist: ((key . val) ...)
   ((and (consp initial) (consp (car initial)))
    (let ((pair (assoc name initial)))
      (if pair
          (cons t (cdr pair))
        (let* ((alt (leff-forms--alternate-name name))
               (pair2 (and alt (assoc alt initial))))
          (if pair2
              (cons t (cdr pair2))
            (cons nil nil))))))
   ;; Plist: (:key val ...)
   ((listp initial)
    (let ((cell (plist-member initial name)))
      (if cell
          (cons t (cadr cell))
        (let* ((alt (leff-forms--alternate-name name))
               (cell2 (and alt (plist-member initial alt))))
          (if cell2
              (cons t (cadr cell2))
            (cons nil nil))))))
   (t (cons nil nil))))

(defun leff-forms--alternate-name (name)
  "Return keyword/symbol counterpart of NAME for flexible initial-value lookup."
  (cond
   ((keywordp name) (intern (substring (symbol-name name) 1)))
   ((and (symbolp name) (not (null name)))
    (intern (concat ":" (symbol-name name))))
   (t nil)))

(defun leff-forms--format-calc-for-field (val &optional decimals)
  "Format Calc number VAL into a plain decimal string without precision loss.
When DECIMALS is a non-negative integer, formats with exact DECIMALS places.
Otherwise keeps integers without decimals, uses 2 decimals if exact at 2,
or trims trailing zeros from an 8-decimal expansion."
  (cond
   ((and (integerp decimals) (>= decimals 0))
    (leff-math-format val decimals))
   ((leff-math-equal-p val (leff-math-round val 0))
    (leff-math-format val 0))
   ((leff-math-equal-p val (leff-math-round val 2))
    (leff-math-format val 2))
   (t
    (let ((s (leff-math-format val 8)))
      (if (string-match-p "\\." s)
          (replace-regexp-in-string "\\.?0+\\'" "" s)
        s)))))

(defun leff-forms--eval-default (spec)
  "Evaluate `:default' property of SPEC if present.
Returns `(HAS-DEFAULT-P . VALUE)'."
  (if (plist-member spec :default)
      (let ((raw (plist-get spec :default)))
        (cons t (if (functionp raw) (funcall raw) raw)))
    (cons nil nil)))

(defun leff-forms--resolve-options (spec)
  "Resolve `:options' of a `:choice' field SPEC into `((VALUE . LABEL) ...)'."
  (let* ((source (plist-get spec :options))
         (raw-list (if (functionp source) (funcall source) source))
         (result nil))
    (dolist (item raw-list)
      (cond
       ((stringp item)
        (push (cons item item) result))
       ((and (listp item) (keywordp (car item)))
        (let* ((val (plist-get item :value))
               (lbl (or (plist-get item :label) (plist-get item :tag) val)))
          (push (cons val (leff-forms--resolve-text lbl)) result)))
       ((consp item)
        (push (cons (car item) (leff-forms--resolve-text (cdr item))) result))
       (t
        (push (cons item (leff-forms--resolve-text item)) result))))
    (nreverse result)))

(defun leff-forms--resolve-candidates (spec current-text)
  "Resolve `:candidates' of an `:autocomplete' SPEC into a list of strings.
Supports a static list, a 0-argument function, or a 1-argument function
receiving CURRENT-TEXT."
  (let* ((source (plist-get spec :candidates))
         (raw
          (cond
           ((functionp source)
            (let* ((arity (func-arity source))
                   (max-args (cdr arity)))
              (if (or (eq max-args 'many)
                      (and (integerp max-args) (>= max-args 1)))
                  (funcall source (or current-text ""))
                (funcall source))))
           ((listp source) source)
           (t nil)))
         (out nil))
    (dolist (item raw)
      (cond
       ((stringp item) (push item out))
       ((symbolp item) (push (symbol-name item) out))
       ((not (null item)) (push (format "%s" item) out))))
    (delete-dups (nreverse out))))

(defun leff-forms--field-end (w)
  "Return the buffer end position of editable widget W."
  (or (ignore-errors (widget-field-end w))
      (let ((to (widget-get w :to)))
        (if (markerp to) (marker-position to) to))
      (point)))

(defun leff-forms--field-start (w)
  "Return the buffer start position of editable widget W."
  (or (ignore-errors (widget-field-start w))
      (let ((from (widget-get w :from)))
        (if (markerp from) (marker-position from) from))
      (point)))

(defun leff-forms--make-result-map (pairs result-format)
  "Convert alist PAIRS `((KEY . VAL) ...)' into RESULT-FORMAT (`alist' or `plist')."
  (if (eq result-format 'plist)
      (let ((pl nil))
        (dolist (pair pairs)
          (setq pl (plist-put pl (car pair) (cdr pair))))
        pl)
    pairs))

;; ============================================================================
;; 6. Schema Normalization & Value Initialization
;; ============================================================================

(defun leff-forms--section-spec-p (spec)
  "Return non-nil if SPEC describes a section container rather than a field."
  (and (listp spec)
       (or (eq (plist-get spec :type) :section)
           (and (plist-member spec :fields)
                (not (eq (plist-get spec :type) :repeat))))))

(defun leff-forms--normalize-field-spec (spec)
  "Validate and normalize a single field specification plist SPEC."
  (let* ((ftype (or (plist-get spec :type) :text))
         (name (plist-get spec :name)))
    (unless name
      (error "%s" (leff-t 'forms-err-missing-name spec)))
    (unless (memq ftype leff-forms--valid-types)
      (error "%s" (leff-t 'forms-err-unknown-type ftype)))
    (let ((copy (copy-sequence spec)))
      (setq copy (plist-put copy :type ftype))
      (when (eq ftype :repeat)
        (let ((sub-fields (plist-get copy :fields)))
          (if sub-fields
              (setq copy (plist-put copy :fields
                                    (mapcar #'leff-forms--normalize-field-spec
                                            sub-fields)))
            (let* ((item-spec (copy-sequence (or (plist-get copy :item-spec)
                                                 (list :type (or (plist-get copy :item-type)
                                                                 :text)))))
                   (itype (or (plist-get item-spec :type) :text)))
              (unless (memq itype leff-forms--valid-types)
                (error "%s" (leff-t 'forms-err-unknown-type itype)))
              (setq item-spec (plist-put item-spec :type itype))
              (unless (plist-get item-spec :name)
                (setq item-spec (plist-put item-spec :name :item)))
              (setq copy (plist-put copy :item-spec item-spec))))))
      copy)))

(defun leff-forms--normalize-nodes (fields)
  "Normalize top-level FIELDS into a list of field and section nodes.
Consecutive top-level fields with `:collapsible t' are automatically grouped
into a collapsible section."
  (let ((nodes nil)
        (sec-counter 0)
        (pending-group-label nil)
        (pending-group-fields nil))
    (cl-flet ((flush-pending ()
                (when pending-group-fields
                  (setq sec-counter (1+ sec-counter))
                  (push (list :type :section
                              :section-id (intern (format "section-%d" sec-counter))
                              :label (or pending-group-label
                                         (leff-t 'forms-advanced-section))
                              :collapsible t
                              :collapsed t
                              :fields (nreverse pending-group-fields))
                        nodes)
                  (setq pending-group-label nil
                        pending-group-fields nil))))
      (dolist (raw fields)
        (cond
         ((leff-forms--section-spec-p raw)
          (flush-pending)
          (setq sec-counter (1+ sec-counter))
          (let* ((sec-id (or (plist-get raw :name)
                             (plist-get raw :id)
                             (intern (format "section-%d" sec-counter))))
                 (collapsible (not (null (plist-get raw :collapsible))))
                 (collapsed (if (plist-member raw :collapsed)
                                (not (null (plist-get raw :collapsed)))
                              collapsible))
                 (lbl (or (plist-get raw :label)
                          (plist-get raw :title)
                          (leff-t 'forms-advanced-section)))
                 (children (mapcar #'leff-forms--normalize-field-spec
                                   (plist-get raw :fields))))
            (push (list :type :section
                        :section-id sec-id
                        :label (leff-forms--resolve-text lbl)
                        :collapsible collapsible
                        :collapsed collapsed
                        :fields children)
                  nodes)))
         ((plist-get raw :collapsible)
          (let* ((norm (leff-forms--normalize-field-spec raw))
                 (sec-lbl (let ((s (plist-get raw :section)))
                            (when s (leff-forms--resolve-text s)))))
            (when (and pending-group-fields
                       (not (equal sec-lbl pending-group-label)))
              (flush-pending))
            (setq pending-group-label sec-lbl)
            (push norm pending-group-fields)))
         (t
          (flush-pending)
          (push (leff-forms--normalize-field-spec raw) nodes))))
      (flush-pending))
    (nreverse nodes)))

(defun leff-forms--to-raw-value (spec val)
  "Convert an initial or default value VAL into the live raw form value for SPEC."
  (let ((ftype (plist-get spec :type)))
    (cond
     ((eq ftype :checkbox)
      (not (null val)))
     ((eq ftype :choice)
      val)
     ((eq ftype :number)
      (cond
       ((or (null val) (and (stringp val) (string-empty-p val))) "")
       ((stringp val) val)
       ((integerp val)
        (if (plist-member spec :decimals)
            (leff-math-format val (plist-get spec :decimals))
          (number-to-string val)))
       ((leff-math-number-p val)
        (leff-forms--format-calc-for-field val (plist-get spec :decimals)))
       (t (format "%s" val))))
     ((eq ftype :date)
      (cond
       ((or (null val) (and (stringp val) (string-empty-p val))) "")
       ((leff-time-date-list-p val) (leff-time-format-date val))
       ((stringp val) val)
       (t (format "%s" val))))
     ((eq ftype :repeat)
      (let* ((sub-fields (plist-get spec :fields))
             (item-spec (plist-get spec :item-spec))
             (rows (if (listp val) val nil))
             (min-items (or (plist-get spec :min-items)
                            (if (plist-get spec :required) 1 0)))
             (def-items (or (plist-get spec :default-items) 0))
             (target-min (max min-items def-items))
             (out nil))
        (dolist (row rows)
          (if sub-fields
              (push (leff-forms--make-repeat-composite-row sub-fields row) out)
            (push (leff-forms--to-raw-value item-spec row) out)))
        (setq out (nreverse out))
        (while (< (length out) target-min)
          (setq out (append out (list (leff-forms--new-repeat-row spec)))))
        out))
     (t
      (if (null val) "" (format "%s" val))))))

(defun leff-forms--default-raw-value (spec)
  "Compute the default raw form value for SPEC when no initial value exists."
  (let* ((ftype (plist-get spec :type))
         (def-pair (leff-forms--eval-default spec)))
    (if (car def-pair)
        (leff-forms--to-raw-value spec (cdr def-pair))
      (cond
       ((eq ftype :checkbox) nil)
       ((eq ftype :date)
        (if (and (plist-member spec :default-today)
                 (null (plist-get spec :default-today)))
            ""
          (leff-time-today-iso)))
       ((eq ftype :choice)
        (if (plist-get spec :allow-empty)
            nil
          (let ((opts (leff-forms--resolve-options spec)))
            (if opts (caar opts) nil))))
       ((eq ftype :repeat)
        (leff-forms--to-raw-value spec nil))
       (t "")))))

(defun leff-forms--make-repeat-composite-row (sub-fields row-initial)
  "Build a hash-table of raw sub-field values for one composite `:repeat' row."
  (let ((tbl (make-hash-table :test 'equal)))
    (dolist (sf sub-fields)
      (let* ((sname (plist-get sf :name))
             (lookup (leff-forms--lookup-initial row-initial sname))
             (raw (if (car lookup)
                      (leff-forms--to-raw-value sf (cdr lookup))
                    (leff-forms--default-raw-value sf))))
        (puthash sname raw tbl)))
    tbl))

(defun leff-forms--new-repeat-row (spec)
  "Create a fresh default raw row for `:repeat' field SPEC."
  (let ((sub-fields (plist-get spec :fields)))
    (if sub-fields
        (leff-forms--make-repeat-composite-row sub-fields nil)
      (leff-forms--default-raw-value (plist-get spec :item-spec)))))

(defun leff-forms--init-state-values (nodes initial)
  "Populate initial raw values hash-table and collapsed map for NODES."
  (let ((values (make-hash-table :test 'equal))
        (collapsed (make-hash-table :test 'equal)))
    (cl-labels ((init-field (spec)
                  (let* ((name (plist-get spec :name))
                         (lookup (leff-forms--lookup-initial initial name))
                         (raw (if (car lookup)
                                  (leff-forms--to-raw-value spec (cdr lookup))
                                (leff-forms--default-raw-value spec))))
                    (puthash name raw values))))
      (dolist (node nodes)
        (if (eq (plist-get node :type) :section)
            (progn
              (puthash (plist-get node :section-id)
                       (not (null (plist-get node :collapsed)))
                       collapsed)
              (dolist (child (plist-get node :fields))
                (init-field child)))
          (init-field node))))
    (cons values collapsed)))

(defun leff-forms--compute-label-width (nodes)
  "Compute aligned label column width for NODES."
  (let ((max-w 8))
    (cl-labels ((scan (spec)
                  (let* ((lbl (leff-forms--field-label spec))
                         (extra (if (plist-get spec :required) 2 0))
                         (w (+ (length lbl) extra 2)))
                    (when (> w max-w)
                      (setq max-w w)))
                  (when (eq (plist-get spec :type) :repeat)
                    (dolist (sf (plist-get spec :fields))
                      (scan sf)))))
      (dolist (node nodes)
        (if (eq (plist-get node :type) :section)
            (dolist (child (plist-get node :fields))
              (scan child))
          (scan node))))
    (min max-w leff-forms-max-label-width)))

;; ============================================================================
;; 7. Live Widget Snapshot & Error Overlays
;; ============================================================================

(defun leff-forms--read-widget-raw (entry)
  "Read the current raw value from widget registry ENTRY."
  (let* ((w (plist-get entry :widget))
         (spec (plist-get entry :spec))
         (ftype (plist-get spec :type)))
    (cond
     ((null w) nil)
     ((and (eq ftype :choice) (not (eq (plist-get spec :style) 'radio)))
      (widget-get w :leff-choice-value))
     (t
      (widget-value w)))))

(defun leff-forms--snapshot-widgets (state)
  "Capture live values of rendered field widgets into STATE's value store."
  (let ((values (leff-forms--state-values state))
        (widgets (leff-forms--state-widgets state)))
    (maphash
     (lambda (key entry)
       (when (plist-get entry :widget)
         (cond
          ;; Skip non-field UI buttons such as (:section id) and (rname :add-button)
          ((and (listp key)
                (or (eq (car key) :section)
                    (eq (cadr key) :add-button)))
           nil)
          ;; Composite repeat sub-field: (repeat-name row-index sub-name)
          ((and (listp key) (= (length key) 3) (integerp (nth 1 key)))
           (let* ((raw (leff-forms--read-widget-raw entry))
                  (rname (nth 0 key))
                  (idx (nth 1 key))
                  (sname (nth 2 key))
                  (rows (gethash rname values))
                  (row (nth idx rows)))
             (when (hash-table-p row)
               (puthash sname raw row))))
          ;; Scalar repeat item: (repeat-name row-index)
          ((and (listp key) (= (length key) 2) (integerp (nth 1 key)))
           (let* ((raw (leff-forms--read-widget-raw entry))
                  (rname (nth 0 key))
                  (idx (nth 1 key))
                  (rows (gethash rname values)))
             (when (and (listp rows) (< idx (length rows)))
               (setf (nth idx rows) raw))))
          ;; Regular top-level or section field
          ((not (listp key))
           (puthash key (leff-forms--read-widget-raw entry) values)))))
     widgets)))

(defun leff-forms--clear-errors (state)
  "Remove all inline validation error overlays recorded in STATE."
  (dolist (ov (leff-forms--state-error-overlays state))
    (when (overlayp ov)
      (delete-overlay ov)))
  (setf (leff-forms--state-error-overlays state) nil))

(defun leff-forms--clear-error-for-key (state key)
  "Remove any inline validation error overlay associated with field KEY."
  (let ((kept nil))
    (dolist (ov (leff-forms--state-error-overlays state))
      (if (and (overlayp ov) (equal (overlay-get ov 'leff-error-key) key))
          (delete-overlay ov)
        (when (overlayp ov)
          (push ov kept))))
    (setf (leff-forms--state-error-overlays state) (nreverse kept))))

(defun leff-forms--show-error-overlay (state key marker indent msg)
  "Display inline error MSG at MARKER with INDENT spaces and register in STATE."
  (when (and (markerp marker) (marker-position marker))
    (let* ((pos (marker-position marker))
           (ov (make-overlay pos pos nil t nil))
           (text (concat (make-string (max 0 indent) ?\s)
                         "! " msg "\n")))
      (overlay-put ov 'leff-error-key key)
      (overlay-put ov 'before-string
                   (propertize text 'face 'leff-forms-error-face))
      (push ov (leff-forms--state-error-overlays state)))))

(defun leff-forms--focus-key (state key &optional at-end)
  "Move point to the widget registered under KEY in STATE.
If AT-END is non-nil and the widget is an editable field, place point at the
end of its text."
  (let ((entry (gethash key (leff-forms--state-widgets state))))
    (if entry
        (let ((w (plist-get entry :widget)))
          (cond
           ((and w (memq (widget-type w) '(editable-field text)))
            (goto-char (if at-end
                           (leff-forms--field-end w)
                         (leff-forms--field-start w))))
           ((and w (markerp (widget-get w :from)))
            (goto-char (marker-position (widget-get w :from))))
           ((plist-get entry :field-pos)
            (goto-char (plist-get entry :field-pos)))))
      (goto-char (point-min))
      (ignore-errors (widget-forward 1)))))

;; ============================================================================
;; 8. Autocomplete, Date Quick-Pick & Choice Handlers
;; ============================================================================

(defun leff-forms--run-autocomplete (w)
  "Invoke `completing-read' for `:autocomplete' widget W and update its value."
  (let* ((spec (widget-get w :leff-field-spec))
         (key (widget-get w :leff-widget-key))
         (label (leff-forms--field-label spec))
         (current (or (widget-value w) ""))
         (trimmed (string-trim current))
         (candidates (leff-forms--resolve-candidates spec trimmed))
         (must-match (not (null (plist-get spec :must-match)))))
    (if (null candidates)
        (message "%s" (leff-t 'forms-no-candidates label))
      (let* ((exact-p (and (not (string-empty-p trimmed))
                           (member trimmed candidates)))
             (init-input (if (or (string-empty-p trimmed) exact-p)
                             nil
                           trimmed))
             (default-val (if exact-p trimmed nil))
             (prompt (leff-t 'forms-prompt-complete label))
             (chosen (completing-read prompt candidates nil must-match
                                      init-input nil default-val)))
        (when (stringp chosen)
          (let ((inhibit-read-only t))
            (widget-value-set w chosen)
            (widget-setup))
          (when leff-forms--state
            (leff-forms--clear-error-for-key leff-forms--state key)
            (leff-forms--snapshot-widgets leff-forms--state))
          (goto-char (leff-forms--field-end w)))))))

(defun leff-forms--run-date-quick-pick (w)
  "Prompt for a quick relative date (Today/Yesterday/Tomorrow) for date widget W."
  (let* ((spec (widget-get w :leff-field-spec))
         (key (widget-get w :leff-widget-key))
         (label (leff-forms--field-label spec))
         (today (leff-time-today))
         (iso-today (leff-time-format-date today))
         (iso-yest (leff-time-format-date (leff-time-add-days today -1)))
         (iso-tom (leff-time-format-date (leff-time-add-days today 1)))
         (choices (list (cons (format "%s (%s)" (leff-t 'forms-date-today) iso-today)
                              iso-today)
                        (cons (format "%s (%s)" (leff-t 'forms-date-yesterday) iso-yest)
                              iso-yest)
                        (cons (format "%s (%s)" (leff-t 'forms-date-tomorrow) iso-tom)
                              iso-tom)))
         (picked (completing-read (leff-t 'forms-prompt-date label)
                                  (mapcar #'car choices) nil t))
         (iso (cdr (assoc picked choices))))
    (when iso
      (let ((inhibit-read-only t))
        (widget-value-set w iso)
        (widget-setup))
      (when leff-forms--state
        (leff-forms--clear-error-for-key leff-forms--state key)
        (leff-forms--snapshot-widgets leff-forms--state))
      (goto-char (leff-forms--field-end w)))))

(defun leff-forms--run-choice-pick (w)
  "Prompt via `completing-read' for `:choice' button widget W and update form."
  (let* ((spec (widget-get w :leff-field-spec))
         (key (widget-get w :leff-widget-key))
         (label (leff-forms--field-label spec))
         (opts (leff-forms--resolve-options spec))
         (allow-empty (not (null (plist-get spec :allow-empty))))
         (full-opts (if allow-empty
                        (cons (cons nil (leff-t 'forms-choice-none)) opts)
                      opts)))
    (if (null full-opts)
        (message "%s" (leff-t 'forms-no-options label))
      (let* ((cur-val (widget-get w :leff-choice-value))
             (cur-lbl (cdr (assoc cur-val full-opts)))
             (labels (mapcar #'cdr full-opts))
             (picked (completing-read (leff-t 'forms-prompt-choice label)
                                      labels nil t nil nil cur-lbl))
             (matched (seq-find (lambda (pair) (equal (cdr pair) picked))
                                full-opts)))
        (when matched
          (widget-put w :leff-choice-value (car matched))
          (when leff-forms--state
            (leff-forms--snapshot-widgets leff-forms--state)
            (leff-forms--render leff-forms--state key)))))))

;; ============================================================================
;; 9. Rendering Engine
;; ============================================================================

(defun leff-forms--insert-label (spec indent label-width)
  "Insert formatted field label for SPEC at INDENT padded to LABEL-WIDTH."
  (let* ((lbl (leff-forms--field-label spec))
         (req (plist-get spec :required))
         (raw-len (+ (length lbl) (if req 2 0) 1))
         (pad (max 1 (- label-width raw-len))))
    (widget-insert (make-string indent ?\s))
    (widget-insert (propertize lbl 'face 'leff-forms-label-face))
    (when req
      (widget-insert " ")
      (widget-insert (propertize "*" 'face 'leff-forms-required-face)))
    (widget-insert (propertize ":" 'face 'leff-forms-label-face))
    (widget-insert (make-string pad ?\s))))

(defun leff-forms--insert-hint (spec)
  "Insert optional inline hint for SPEC."
  (let ((hint (or (plist-get spec :hint) (plist-get spec :help))))
    (when hint
      (widget-insert " ")
      (widget-insert (propertize (concat "(" (leff-forms--resolve-text hint) ")")
                                 'face 'leff-forms-hint-face)))))

(defun leff-forms--render-scalar-widget (state spec key raw-val indent label-width
                                               &optional inline-no-label)
  "Render a non-repeat widget for SPEC with KEY and RAW-VAL in STATE.
INDENT is leading spaces, LABEL-WIDTH is label column width.  When
INLINE-NO-LABEL is non-nil, omits the label (used for scalar `:repeat' rows)."
  (let* ((ftype (plist-get spec :type))
         (help-echo (let ((h (or (plist-get spec :help) (plist-get spec :hint))))
                      (when h (leff-forms--resolve-text h))))
         (err-indent (if inline-no-label (+ indent 4) (+ indent label-width)))
         (field-pos nil)
         (w nil))
    (unless inline-no-label
      (leff-forms--insert-label spec indent label-width))
    (setq field-pos (point))
    (cond
     ;; :text
     ((eq ftype :text)
      (if (plist-get spec :multiline)
          (progn
            (unless inline-no-label
              (widget-insert "\n")
              (setq field-pos (point)))
            (setq w (widget-create 'text
                                   :format "%v"
                                   :keymap leff-forms-multiline-field-keymap
                                   :help-echo help-echo
                                   :value (if (stringp raw-val) raw-val ""))))
        (let ((sz (leff-forms--effective-field-size spec leff-forms-default-field-size)))
          (setq w (widget-create 'editable-field
                                 :size sz
                                 :format "%v "
                                 :keymap leff-forms-field-keymap
                                 :help-echo help-echo
                                 :value (if (stringp raw-val) raw-val "")))
          (leff-forms--insert-hint spec))))

     ;; :number
     ((eq ftype :number)
      (let ((sz (leff-forms--effective-field-size spec leff-forms-number-field-size)))
        (setq w (widget-create 'editable-field
                               :size sz
                               :format "%v "
                               :keymap leff-forms-field-keymap
                               :help-echo help-echo
                               :value (if (stringp raw-val) raw-val "")))
        (leff-forms--insert-hint spec)))

     ;; :date
     ((eq ftype :date)
      (let ((sz (leff-forms--effective-field-size spec leff-forms-date-field-size)))
        (setq w (widget-create 'editable-field
                               :size sz
                               :format "%v "
                               :keymap leff-forms-date-field-keymap
                               :help-echo (or help-echo (leff-t 'forms-hint-date))
                               :value (if (stringp raw-val) raw-val "")))
        (let* ((date-widget w)
               (today-btn
                (widget-create
                 'push-button
                 :help-echo (leff-t 'forms-date-today)
                 :notify (lambda (&rest _ignore)
                           (let ((iso (leff-time-today-iso))
                                 (inhibit-read-only t))
                             (widget-value-set date-widget iso)
                             (widget-setup))
                           (when leff-forms--state
                             (leff-forms--clear-error-for-key leff-forms--state key)
                             (leff-forms--snapshot-widgets leff-forms--state))
                           (goto-char (leff-forms--field-end date-widget)))
                 (leff-t 'forms-btn-today))))
          (widget-put today-btn :leff-helper-button t))
        (if (or (plist-get spec :hint) (plist-get spec :help))
            (leff-forms--insert-hint spec)
          (widget-insert " ")
          (widget-insert (propertize (concat "(" (leff-t 'forms-hint-date) ")")
                                     'face 'leff-forms-hint-face)))))

     ;; :checkbox
     ((eq ftype :checkbox)
      (setq w (widget-create 'checkbox
                             :help-echo help-echo
                             :value (not (null raw-val))))
      (leff-forms--insert-hint spec))

     ;; :choice
     ((eq ftype :choice)
      (let ((opts (leff-forms--resolve-options spec)))
        (if (eq (plist-get spec :style) 'radio)
            (let ((children (mapcar (lambda (pair)
                                      (list 'item
                                            :tag (cdr pair)
                                            :value (car pair)))
                                    opts)))
              (unless inline-no-label
                (widget-insert "\n")
                (setq field-pos (point)))
              (setq w (apply #'widget-create
                             'radio-button-choice
                             :value raw-val
                             :indent (+ indent 2)
                             :help-echo help-echo
                             children)))
          (let* ((cur-pair (assoc raw-val opts))
                 (btn-label (cond
                             (cur-pair (cdr cur-pair))
                             ((null raw-val) (leff-t 'forms-choice-none))
                             (t (format "%s" raw-val)))))
            (setq w (widget-create
                     'push-button
                     :help-echo (or help-echo (leff-t 'forms-btn-choose))
                     :notify (lambda (btn &rest _ignore)
                               (leff-forms--run-choice-pick btn))
                     btn-label))
            (widget-put w :leff-choice-value raw-val)
            (leff-forms--insert-hint spec)))))

     ;; :autocomplete
     ((eq ftype :autocomplete)
      (let ((sz (leff-forms--effective-field-size spec leff-forms-default-field-size)))
        (setq w (widget-create 'editable-field
                               :size sz
                               :format "%v "
                               :keymap leff-forms-autocomplete-field-keymap
                               :help-echo (or help-echo (leff-t 'forms-btn-choose))
                               :value (if (stringp raw-val) raw-val "")))
        (let* ((ac-widget w)
               (pick-btn
                (widget-create
                 'push-button
                 :help-echo (leff-t 'forms-btn-choose)
                 :notify (lambda (&rest _ignore)
                           (leff-forms--run-autocomplete ac-widget))
                 "...")))
          (widget-put pick-btn :leff-helper-button t))
        (leff-forms--insert-hint spec))))

    (when w
      (widget-put w :leff-field-spec spec)
      (widget-put w :leff-widget-key key))
    (widget-insert "\n")
    (let ((err-marker (copy-marker (point) nil)))
      (puthash key
               (list :widget w
                     :spec spec
                     :error-marker err-marker
                     :error-indent err-indent
                     :field-pos field-pos)
               (leff-forms--state-widgets state)))))

(defun leff-forms--render-repeat-field (state spec indent label-width)
  "Render a `:repeat' field SPEC with dynamic `[+]' / `[-]' rows in STATE."
  (let* ((rname (plist-get spec :name))
         (sub-fields (plist-get spec :fields))
         (item-spec (plist-get spec :item-spec))
         (rows (gethash rname (leff-forms--state-values state)))
         (add-lbl (let ((custom (plist-get spec :add-label)))
                    (if custom
                        (leff-forms--resolve-text custom)
                      (leff-t 'forms-btn-add))))
         (header-pos (point)))
    ;; Repeat label header
    (widget-insert (make-string indent ?\s))
    (widget-insert (propertize (leff-forms--field-label spec)
                               'face 'leff-forms-label-face))
    (when (plist-get spec :required)
      (widget-insert " ")
      (widget-insert (propertize "*" 'face 'leff-forms-required-face)))
    (widget-insert (propertize ":" 'face 'leff-forms-label-face))
    (leff-forms--insert-hint spec)
    (widget-insert "\n")
    (let ((container-err-marker (copy-marker (point) nil)))
      (puthash rname
               (list :widget nil
                     :spec spec
                     :error-marker container-err-marker
                     :error-indent (+ indent 2)
                     :field-pos header-pos)
               (leff-forms--state-widgets state)))
    ;; Rows
    (if (null rows)
        (progn
          (widget-insert (make-string (+ indent 2) ?\s))
          (widget-insert (propertize (leff-t 'forms-repeat-empty)
                                     'face 'leff-forms-hint-face))
          (widget-insert "\n"))
      (let ((idx 0))
        (dolist (row rows)
          (let ((row-idx idx))
            (if sub-fields
                ;; Composite multi-field row
                (progn
                  (widget-insert (make-string (+ indent 2) ?\s))
                  (widget-insert
                   (propertize (leff-t 'forms-repeat-item-header (1+ row-idx))
                               'face 'leff-forms-section-face))
                  (widget-insert " ")
                  (widget-create
                   'push-button
                   :help-echo (leff-t 'forms-btn-remove)
                   :notify (lambda (&rest _ignore)
                             (leff-forms-remove-repeat-row rname row-idx))
                   "-")
                  (widget-insert "\n")
                  (dolist (sf sub-fields)
                    (let* ((sname (plist-get sf :name))
                           (sub-key (list rname row-idx sname))
                           (sub-val (if (hash-table-p row)
                                        (gethash sname row)
                                      (leff-forms--default-raw-value sf))))
                      (leff-forms--render-scalar-widget
                       state sf sub-key sub-val (+ indent 4) label-width nil))))
              ;; Scalar single-value row
              (widget-insert (make-string (+ indent 2) ?\s))
              (widget-create
               'push-button
               :help-echo (leff-t 'forms-btn-remove)
               :notify (lambda (&rest _ignore)
                         (leff-forms-remove-repeat-row rname row-idx))
               "-")
              (widget-insert " ")
              (leff-forms--render-scalar-widget
               state item-spec (list rname row-idx) row (+ indent 2) label-width t)))
          (setq idx (1+ idx)))))
    ;; [+] Add button
    (let ((max-items (plist-get spec :max-items)))
      (when (or (null max-items) (< (length rows) max-items))
        (widget-insert (make-string (+ indent 2) ?\s))
        (let ((add-btn
               (widget-create
                'push-button
                :help-echo add-lbl
                :notify (lambda (&rest _ignore)
                          (leff-forms-add-repeat-row rname))
                (concat "+ " add-lbl))))
          (puthash (list rname :add-button)
                   (list :widget add-btn :spec spec :field-pos (point))
                   (leff-forms--state-widgets state)))
        (widget-insert "\n")))))

(defun leff-forms--render-field (state spec indent label-width)
  "Render field SPEC at INDENT inside STATE's form buffer."
  (if (eq (plist-get spec :type) :repeat)
      (leff-forms--render-repeat-field state spec indent label-width)
    (let* ((name (plist-get spec :name))
           (raw-val (gethash name (leff-forms--state-values state))))
      (leff-forms--render-scalar-widget state spec name raw-val indent label-width nil))))

(defun leff-forms--render-section (state section label-width)
  "Render SECTION node (possibly collapsible) in STATE's form buffer."
  (let* ((sec-id (plist-get section :section-id))
         (sec-label (plist-get section :label))
         (collapsible (plist-get section :collapsible))
         (collapsed (and collapsible
                         (gethash sec-id (leff-forms--state-collapsed state))))
         (children (plist-get section :fields)))
    (widget-insert "\n")
    (if collapsible
        (let* ((marker-str (if collapsed ">" "v"))
               (suffix (if collapsed
                           (format " (%s)" (leff-t 'forms-section-count (length children)))
                         ""))
               (btn-pos (point))
               (toggle-btn
                (widget-create
                 'push-button
                 :button-face 'leff-forms-section-face
                 :notify (lambda (&rest _ignore)
                           (leff-forms-toggle-section sec-id))
                 (concat marker-str " " sec-label))))
          (puthash (list :section sec-id)
                   (list :widget toggle-btn :spec section :field-pos btn-pos)
                   (leff-forms--state-widgets state))
          (when (not (string-empty-p suffix))
            (widget-insert (propertize suffix 'face 'leff-forms-hint-face)))
          (widget-insert "\n"))
      (widget-insert (propertize (concat "  " sec-label) 'face 'leff-forms-section-face))
      (widget-insert "\n"))
    (unless collapsed
      (widget-insert "  ")
      (widget-insert (leff-forms--separator-string))
      (widget-insert "\n")
      (dolist (child children)
        (leff-forms--render-field state child 2 label-width)))))

(defun leff-forms--render (state &optional focus-key)
  "Render (or re-render) STATE into the current buffer.
Optional FOCUS-KEY identifies the widget key to receive point after setup."
  (let ((inhibit-read-only t)
        (label-width (leff-forms--state-label-width state)))
    (leff-forms--clear-errors state)
    (remove-hook 'before-change-functions #'widget-before-change t)
    (remove-hook 'after-change-functions #'widget-after-change t)
    (setq-local widget-field-list nil)
    (setq-local widget-field-new nil)
    (setq-local widget-field-was nil)
    (let ((inhibit-modification-hooks t))
      (remove-overlays (point-min) (point-max))
      (erase-buffer))
    (clrhash (leff-forms--state-widgets state))

    ;; Title header
    (widget-insert "\n  ")
    (widget-insert (propertize (leff-forms--state-title state)
                               'face 'leff-forms-title-face))
    (when (leff-forms--state-secret-p state)
      (widget-insert "  ")
      (widget-insert (propertize (leff-t 'forms-protected-badge)
                                 'face 'leff-forms-secret-badge-face)))
    (widget-insert "\n")
    (when (leff-forms--state-description state)
      (widget-insert "  ")
      (widget-insert (propertize (leff-forms--state-description state)
                                 'face 'leff-forms-description-face))
      (widget-insert "\n"))
    (widget-insert "  ")
    (widget-insert (leff-forms--separator-string))
    (widget-insert "\n\n")

    ;; Body nodes (top-level fields and sections)
    (dolist (node (leff-forms--state-nodes state))
      (if (eq (plist-get node :type) :section)
          (leff-forms--render-section state node label-width)
        (leff-forms--render-field state node 2 label-width)))

    ;; Form-level error anchor and footer buttons
    (widget-insert "\n")
    (setf (leff-forms--state-form-error-marker state) (copy-marker (point) nil))
    (widget-insert "  ")
    (widget-insert (leff-forms--separator-string))
    (widget-insert "\n  ")
    (widget-create
     'push-button
     :notify (lambda (&rest _ignore) (leff-forms-submit))
     (or (leff-forms--state-submit-label state) (leff-t 'forms-btn-save)))
    (widget-insert "  ")
    (widget-create
     'push-button
     :notify (lambda (&rest _ignore) (leff-forms-cancel))
     (or (leff-forms--state-cancel-label state) (leff-t 'forms-btn-cancel)))
    (widget-insert "\n\n  ")
    (widget-insert (propertize (leff-t 'forms-hint-keys)
                               'face 'leff-forms-hint-face))
    (widget-insert "\n")

    (use-local-map leff-forms-mode-map)
    (widget-setup)
    (when (leff-forms--state-secret-p state)
      (leff-sec-harden-buffer (current-buffer)))
    (if focus-key
        (leff-forms--focus-key state focus-key)
      (goto-char (point-min))
      (ignore-errors (widget-forward 1)))))

;; ============================================================================
;; 10. Validation & Value Extraction
;; ============================================================================

(defun leff-forms--validate-scalar (spec key section-id raw-val errors-cell)
  "Validate single scalar field SPEC with RAW-VAL.
Appends any error plist to ERRORS-CELL and returns the parsed/typed value."
  (let* ((ftype (plist-get spec :type))
         (required (not (null (plist-get spec :required))))
         (validator (plist-get spec :validate))
         (parsed-val nil)
         (had-error nil))
    (cl-flet ((add-err (msg)
                (setq had-error t)
                (push (list :key key :section-id section-id :message msg)
                      (car errors-cell))))
      (cond
       ;; :text
       ((eq ftype :text)
        (let* ((str (if (stringp raw-val) raw-val ""))
               (trimmed (string-trim str)))
          (if (string-empty-p trimmed)
              (if required
                  (add-err (leff-t 'forms-err-required))
                (setq parsed-val ""))
            (setq parsed-val (if (plist-get spec :trim) trimmed str)))))

       ;; :number (strictly via `leff-math-parse', no binary floats)
       ((eq ftype :number)
        (let* ((str (if (stringp raw-val) raw-val ""))
               (trimmed (string-trim str)))
          (if (string-empty-p trimmed)
              (if required
                  (add-err (leff-t 'forms-err-required))
                (setq parsed-val nil))
            (let ((num (leff-math-parse trimmed t)))
              (if (null num)
                  (add-err (leff-t 'forms-err-invalid-number trimmed))
                (cond
                 ((and (plist-get spec :positive) (not (leff-math-pos-p num)))
                  (add-err (leff-t 'forms-err-number-positive)))
                 ((and (plist-get spec :non-negative) (leff-math-neg-p num))
                  (add-err (leff-t 'forms-err-number-non-neg)))
                 ((and (plist-member spec :min)
                       (not (null (plist-get spec :min)))
                       (< (leff-math-cmp num (leff-math-parse (plist-get spec :min))) 0))
                  (add-err (leff-t 'forms-err-number-min
                                   (leff-forms--format-calc-for-field
                                    (leff-math-parse (plist-get spec :min))
                                    (plist-get spec :decimals)))))
                 ((and (plist-member spec :max)
                       (not (null (plist-get spec :max)))
                       (> (leff-math-cmp num (leff-math-parse (plist-get spec :max))) 0))
                  (add-err (leff-t 'forms-err-number-max
                                   (leff-forms--format-calc-for-field
                                    (leff-math-parse (plist-get spec :max))
                                    (plist-get spec :decimals)))))
                 (t
                  (setq parsed-val
                        (if (plist-get spec :return-string)
                            (leff-forms--format-calc-for-field
                             num (plist-get spec :decimals))
                          num)))))))))

       ;; :date (strict YYYY-MM-DD + valid Gregorian date via `leff-time-parse-date')
       ((eq ftype :date)
        (let* ((str (if (stringp raw-val) raw-val ""))
               (trimmed (string-trim str)))
          (if (string-empty-p trimmed)
              (if required
                  (add-err (leff-t 'forms-err-required))
                (setq parsed-val nil))
            (let ((parsed-date
                   (and (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'" trimmed)
                        (leff-time-parse-date trimmed t))))
              (if (null parsed-date)
                  (add-err (leff-t 'forms-err-invalid-date trimmed))
                (setq parsed-val
                      (if (plist-get spec :return-list)
                          parsed-date
                        trimmed)))))))

       ;; :choice
       ((eq ftype :choice)
        (let ((opts (leff-forms--resolve-options spec)))
          (if (or (null raw-val)
                  (and (stringp raw-val)
                       (string-empty-p raw-val)
                       (not (assoc "" opts))))
              (if required
                  (add-err (leff-t 'forms-err-required))
                (setq parsed-val nil))
            (if (assoc raw-val opts)
                (setq parsed-val raw-val)
              (add-err (leff-t 'forms-err-invalid-choice (format "%s" raw-val)))))))

       ;; :checkbox
       ((eq ftype :checkbox)
        (let ((flag (not (null raw-val))))
          (if (and required (not flag))
              (add-err (leff-t 'forms-err-required))
            (setq parsed-val flag))))

       ;; :autocomplete
       ((eq ftype :autocomplete)
        (let* ((str (if (stringp raw-val) raw-val ""))
               (trimmed (string-trim str)))
          (if (string-empty-p trimmed)
              (if required
                  (add-err (leff-t 'forms-err-required))
                (setq parsed-val ""))
            (if (and (plist-get spec :must-match)
                     (not (member trimmed
                                  (leff-forms--resolve-candidates spec trimmed))))
                (add-err (leff-t 'forms-err-must-match trimmed))
              (setq parsed-val (if (plist-get spec :trim) trimmed str)))))))

      ;; Custom per-field validator
      (when (and (not had-error) (functionp validator))
        (let ((custom-err (funcall validator parsed-val)))
          (when (and (stringp custom-err) (not (string-empty-p custom-err)))
            (add-err custom-err)))))
    parsed-val))

(defun leff-forms--validate-repeat (spec section-id raw-rows result-format errors-cell)
  "Validate `:repeat' field SPEC against RAW-ROWS.
Appends any errors to ERRORS-CELL and returns the list of extracted rows."
  (let* ((rname (plist-get spec :name))
         (sub-fields (plist-get spec :fields))
         (item-spec (plist-get spec :item-spec))
         (rows (if (listp raw-rows) raw-rows nil))
         (min-items (or (plist-get spec :min-items)
                        (if (plist-get spec :required) 1 0)))
         (max-items (plist-get spec :max-items))
         (before-count (length (car errors-cell)))
         (extracted nil))
    (when (and (integerp min-items) (< (length rows) min-items))
      (push (list :key rname
                  :section-id section-id
                  :message (leff-t 'forms-err-min-items min-items))
            (car errors-cell)))
    (when (and (integerp max-items) (> (length rows) max-items))
      (push (list :key rname
                  :section-id section-id
                  :message (leff-t 'forms-err-max-items max-items))
            (car errors-cell)))
    (let ((idx 0))
      (dolist (row rows)
        (if sub-fields
            (let ((row-pairs nil))
              (dolist (sf sub-fields)
                (let* ((sname (plist-get sf :name))
                       (skey (list rname idx sname))
                       (sraw (if (hash-table-p row) (gethash sname row) nil))
                       (sval (leff-forms--validate-scalar
                              sf skey section-id sraw errors-cell)))
                  (push (cons sname sval) row-pairs)))
              (push (leff-forms--make-result-map (nreverse row-pairs) result-format)
                    extracted))
          (let ((ival (leff-forms--validate-scalar
                       item-spec (list rname idx) section-id row errors-cell)))
            (push ival extracted)))
        (setq idx (1+ idx))))
    (setq extracted (nreverse extracted))
    ;; Custom repeat-level validator runs if item-level validation succeeded
    (let ((validator (plist-get spec :validate)))
      (when (and (functionp validator)
                 (= (length (car errors-cell)) before-count))
        (let ((custom-err (funcall validator extracted)))
          (when (and (stringp custom-err) (not (string-empty-p custom-err)))
            (push (list :key rname :section-id section-id :message custom-err)
                  (car errors-cell))))))
    extracted))

(defun leff-forms--validate-state (state)
  "Snapshot and validate all fields in STATE.
Returns a plist `(:ok BOOL :values VALUES :errors ERROR-LIST)'."
  (leff-forms--snapshot-widgets state)
  (let* ((values-ht (leff-forms--state-values state))
         (result-format (leff-forms--state-result-format state))
         (errors-cell (list nil))
         (pairs nil)
         (field-sections (make-hash-table :test 'equal)))
    (cl-flet ((check-field (spec section-id)
                (let* ((name (plist-get spec :name))
                       (raw (gethash name values-ht)))
                  (puthash name section-id field-sections)
                  (let ((val (if (eq (plist-get spec :type) :repeat)
                                 (leff-forms--validate-repeat
                                  spec section-id raw result-format errors-cell)
                               (leff-forms--validate-scalar
                                spec name section-id raw errors-cell))))
                    (push (cons name val) pairs)))))
      (dolist (node (leff-forms--state-nodes state))
        (if (eq (plist-get node :type) :section)
            (let ((sid (plist-get node :section-id)))
              (dolist (child (plist-get node :fields))
                (check-field child sid)))
          (check-field node nil))))
    (let* ((result-values (leff-forms--make-result-map (nreverse pairs) result-format))
           (form-validator (leff-forms--state-validate state)))
      ;; Form-level cross-field validation runs once individual fields are valid.
      (when (and (null (car errors-cell)) (functionp form-validator))
        (let ((res (funcall form-validator result-values)))
          (cond
           ((and (stringp res) (not (string-empty-p res)))
            (push (list :key :form :section-id nil :message res)
                  (car errors-cell)))
           ((and (listp res) (consp (car res)))
            (dolist (pair res)
              (when (and (consp pair) (stringp (cdr pair)))
                (push (list :key (car pair)
                            :section-id (gethash (car pair) field-sections)
                            :message (cdr pair))
                      (car errors-cell))))))))
      (let ((errors (nreverse (car errors-cell))))
        (list :ok (null errors)
              :values result-values
              :errors errors)))))

(defun leff-forms--apply-validation-errors (state errors)
  "Display inline ERRORS in STATE's buffer, expanding collapsed sections if needed."
  (let ((expanded-any nil)
        (collapsed-ht (leff-forms--state-collapsed state)))
    ;; Auto-expand any collapsed section that contains a validation error.
    (dolist (err errors)
      (let ((sid (plist-get err :section-id)))
        (when (and sid (gethash sid collapsed-ht))
          (puthash sid nil collapsed-ht)
          (setq expanded-any t))))
    (when expanded-any
      (leff-forms--render state))
    (leff-forms--clear-errors state)
    (dolist (err errors)
      (let* ((key (plist-get err :key))
             (msg (plist-get err :message))
             (entry (gethash key (leff-forms--state-widgets state))))
        (if entry
            (leff-forms--show-error-overlay
             state key
             (plist-get entry :error-marker)
             (or (plist-get entry :error-indent) 2)
             msg)
          (leff-forms--show-error-overlay
           state key
           (leff-forms--state-form-error-marker state)
           2
           msg))))
    ;; Jump cursor to the first invalid field.
    (let ((first-key (plist-get (car errors) :key)))
      (when (and first-key (not (eq first-key :form)))
        (leff-forms--focus-key state first-key)))
    (message "%s" (leff-t 'forms-err-validation-sum (length errors)))))

;; ============================================================================
;; 11. Security Cleanup & Lifecycle Helpers
;; ============================================================================

(defun leff-forms--wipe-raw-value (val)
  "Recursively wipe mutable strings inside VAL via `leff-sec-wipe-string'."
  (cond
   ((stringp val) (leff-sec-wipe-string val))
   ((hash-table-p val)
    (maphash (lambda (_k v) (leff-forms--wipe-raw-value v)) val)
    (clrhash val))
   ((listp val)
    (dolist (item val)
      (leff-forms--wipe-raw-value item)))))

(defun leff-forms--on-kill-buffer ()
  "Buffer-local `kill-buffer-hook' wiping sensitive data for secret forms."
  (when (and leff-forms--state (leff-forms--state-secret-p leff-forms--state))
    (leff-forms--wipe-raw-value (leff-forms--state-values leff-forms--state))
    (leff-sec-wipe-buffer (current-buffer))))

(defun leff-forms--close-buffer (buf prev-buf secret-p)
  "Close form buffer BUF, wiping it if SECRET-P, and restore PREV-BUF."
  (when (buffer-live-p buf)
    (let ((was-current (eq (current-buffer) buf))
          (was-shown (get-buffer-window buf)))
      (when secret-p
        (with-current-buffer buf
          (when leff-forms--state
            (leff-forms--wipe-raw-value (leff-forms--state-values leff-forms--state)))
          (leff-sec-wipe-buffer buf)))
      (cond
       ((and was-current (buffer-live-p prev-buf) (not (eq prev-buf buf)))
        (switch-to-buffer prev-buf)
        (let ((kill-buffer-query-functions nil))
          (kill-buffer buf)))
       (was-shown
        (with-selected-window was-shown
          (let ((kill-buffer-query-functions nil))
            (quit-window t))))
       (t
        (let ((kill-buffer-query-functions nil))
          (kill-buffer buf)))))))

(defun leff-forms--require-state (&optional buffer)
  "Return `leff-forms--state' for BUFFER (default current), or signal an error."
  (let* ((buf (or buffer (current-buffer)))
         (st (and (buffer-live-p buf)
                  (buffer-local-value 'leff-forms--state buf))))
    (unless st
      (user-error "%s" (leff-t 'forms-err-not-form-buffer)))
    st))

;; ============================================================================
;; 12. Interactive Commands
;; ============================================================================

(defun leff-forms-field-next ()
  "Advance point from an editable field to the next primary form widget.
Skips adjacent helper buttons such as `[...]' and `[Today]'."
  (interactive)
  (let ((steps 0)
        (moved t))
    (while (and moved (< steps 4))
      (setq moved nil)
      (widget-forward 1)
      (let ((w (widget-at (point))))
        (when (and w (widget-get w :leff-helper-button))
          (setq moved t
                steps (1+ steps)))))))

(defun leff-forms-autocomplete-at-point ()
  "Invoke `completing-read' for the `:autocomplete' field at point."
  (interactive)
  (let ((w (or (widget-field-at (point))
               (and (> (point) (point-min))
                    (widget-field-at (1- (point)))))))
    (if (and w (eq (plist-get (widget-get w :leff-field-spec) :type) :autocomplete))
        (leff-forms--run-autocomplete w)
      (message "%s" (leff-t 'forms-not-in-autocomplete)))))

(defun leff-forms-date-quick-pick-at-point ()
  "Invoke quick date selection (`Today'/`Yesterday'/`Tomorrow') at point."
  (interactive)
  (let ((w (or (widget-field-at (point))
               (and (> (point) (point-min))
                    (widget-field-at (1- (point)))))))
    (when (and w (eq (plist-get (widget-get w :leff-field-spec) :type) :date))
      (leff-forms--run-date-quick-pick w))))

(defun leff-forms-quit-or-self-insert ()
  "Cancel the form when outside editable fields, or insert `q' inside a field."
  (interactive)
  (if (widget-field-at (point))
      (call-interactively #'self-insert-command)
    (leff-forms-cancel)))

(defun leff-forms-toggle-section (section-id &optional buffer)
  "Toggle collapsed state of collapsible section SECTION-ID in BUFFER."
  (with-current-buffer (or buffer (current-buffer))
    (let* ((state (leff-forms--require-state))
           (collapsed-ht (leff-forms--state-collapsed state)))
      (leff-forms--snapshot-widgets state)
      (puthash section-id (not (gethash section-id collapsed-ht)) collapsed-ht)
      (leff-forms--render state (list :section section-id)))))

(defun leff-forms-toggle-all-sections ()
  "Expand all collapsible sections if any are collapsed; otherwise collapse all."
  (interactive)
  (let* ((state (leff-forms--require-state))
         (collapsed-ht (leff-forms--state-collapsed state))
         (any-collapsed nil))
    (maphash (lambda (_k v) (when v (setq any-collapsed t))) collapsed-ht)
    (leff-forms--snapshot-widgets state)
    (let ((target (not any-collapsed)))
      (dolist (node (leff-forms--state-nodes state))
        (when (and (eq (plist-get node :type) :section)
                   (plist-get node :collapsible))
          (puthash (plist-get node :section-id) target collapsed-ht))))
    (leff-forms--render state)))

(defun leff-forms-add-repeat-row (repeat-name &optional buffer)
  "Append a new default row to `:repeat' field REPEAT-NAME in BUFFER."
  (with-current-buffer (or buffer (current-buffer))
    (let* ((state (leff-forms--require-state))
           (spec (leff-forms--find-field-spec state repeat-name))
           (values-ht (leff-forms--state-values state))
           (max-items (and spec (plist-get spec :max-items))))
      (when spec
        (leff-forms--snapshot-widgets state)
        (let ((rows (gethash repeat-name values-ht)))
          (if (and (integerp max-items) (>= (length rows) max-items))
              (message "%s" (leff-t 'forms-err-max-items max-items))
            (let* ((new-idx (length rows))
                   (new-row (leff-forms--new-repeat-row spec))
                   (sub-fields (plist-get spec :fields))
                   (focus (if sub-fields
                              (list repeat-name new-idx (plist-get (car sub-fields) :name))
                            (list repeat-name new-idx))))
              (puthash repeat-name (append rows (list new-row)) values-ht)
              (leff-forms--render state focus))))))))

(defun leff-forms-remove-repeat-row (repeat-name index &optional buffer)
  "Remove row at INDEX from `:repeat' field REPEAT-NAME in BUFFER."
  (with-current-buffer (or buffer (current-buffer))
    (let* ((state (leff-forms--require-state))
           (spec (leff-forms--find-field-spec state repeat-name))
           (values-ht (leff-forms--state-values state))
           (min-items (and spec
                           (or (plist-get spec :min-items)
                               (if (plist-get spec :required) 1 0)))))
      (when spec
        (leff-forms--snapshot-widgets state)
        (let ((rows (gethash repeat-name values-ht)))
          (if (and (integerp min-items) (<= (length rows) min-items))
              (message "%s" (leff-t 'forms-err-min-items min-items))
            (let ((new-rows nil)
                  (i 0))
              (dolist (row rows)
                (unless (= i index)
                  (push row new-rows))
                (setq i (1+ i)))
              (setq new-rows (nreverse new-rows))
              (puthash repeat-name new-rows values-ht)
              (let* ((sub-fields (plist-get spec :fields))
                     (focus (cond
                             ((null new-rows) (list repeat-name :add-button))
                             (sub-fields
                              (list repeat-name
                                    (min index (1- (length new-rows)))
                                    (plist-get (car sub-fields) :name)))
                             (t
                              (list repeat-name (min index (1- (length new-rows))))))))
                (leff-forms--render state focus)))))))))

(defun leff-forms--find-field-spec (state field-name)
  "Find normalized field specification named FIELD-NAME inside STATE."
  (let ((found nil))
    (dolist (node (leff-forms--state-nodes state))
      (unless found
        (if (eq (plist-get node :type) :section)
            (dolist (child (plist-get node :fields))
              (when (equal (plist-get child :name) field-name)
                (setq found child)))
          (when (equal (plist-get node :name) field-name)
            (setq found node)))))
    found))

(defun leff-forms-validate (&optional buffer)
  "Validate all fields in form BUFFER (default current buffer).
Highlights any errors inline and returns `(:ok BOOL :values VALS :errors ERRS)'."
  (with-current-buffer (or buffer (current-buffer))
    (let* ((state (leff-forms--require-state))
           (res (leff-forms--validate-state state)))
      (if (plist-get res :ok)
          (leff-forms--clear-errors state)
        (leff-forms--apply-validation-errors state (plist-get res :errors)))
      res)))

(defun leff-forms-submit ()
  "Validate the current form, invoke `:on-submit', and close on success."
  (interactive)
  (let* ((buf (current-buffer))
         (state (leff-forms--require-state buf))
         (res (leff-forms-validate buf)))
    (when (plist-get res :ok)
      (let ((values (plist-get res :values))
            (on-submit (leff-forms--state-on-submit state))
            (prev-buf (leff-forms--state-prev-buffer state))
            (secret-p (leff-forms--state-secret-p state)))
        ;; Invoke callback first so if it signals a `user-error', the form
        ;; remains open and the user keeps their input.
        (when (functionp on-submit)
          (funcall on-submit values))
        (leff-forms--close-buffer buf prev-buf secret-p)
        (message "%s" (leff-t 'forms-msg-saved))
        values))))

(defun leff-forms-cancel ()
  "Cancel the form, wipe if secret, restore buffer, and call `:on-cancel'."
  (interactive)
  (let* ((buf (current-buffer))
         (state (leff-forms--require-state buf))
         (on-cancel (leff-forms--state-on-cancel state))
         (prev-buf (leff-forms--state-prev-buffer state))
         (secret-p (leff-forms--state-secret-p state)))
    (leff-forms--close-buffer buf prev-buf secret-p)
    (when (functionp on-cancel)
      (funcall on-cancel))
    (message "%s" (leff-t 'forms-msg-cancelled))
    nil))

;; ============================================================================
;; 13. Public API
;; ============================================================================

(defun leff-forms-get (values key &optional default)
  "Extract value for KEY from form result VALUES (alist or plist).
Returns DEFAULT when KEY is not present."
  (let ((found (leff-forms--lookup-initial values key)))
    (if (car found) (cdr found) default)))

(defun leff-forms-get-values (&optional buffer)
  "Return the current raw values of form BUFFER without running validation."
  (with-current-buffer (or buffer (current-buffer))
    (let* ((state (leff-forms--require-state))
           (values-ht (leff-forms--state-values state))
           (result-format (leff-forms--state-result-format state))
           (pairs nil))
      (leff-forms--snapshot-widgets state)
      (cl-flet ((collect (spec)
                  (let* ((name (plist-get spec :name))
                         (raw (gethash name values-ht)))
                    (if (and (eq (plist-get spec :type) :repeat)
                             (plist-get spec :fields))
                        (let ((rows-out nil))
                          (dolist (row raw)
                            (let ((rpairs nil))
                              (dolist (sf (plist-get spec :fields))
                                (let ((sname (plist-get sf :name)))
                                  (push (cons sname
                                              (if (hash-table-p row)
                                                  (gethash sname row)
                                                nil))
                                        rpairs)))
                              (push (leff-forms--make-result-map
                                     (nreverse rpairs) result-format)
                                    rows-out)))
                          (push (cons name (nreverse rows-out)) pairs))
                      (push (cons name (if (listp raw) (copy-sequence raw) raw))
                            pairs)))))
        (dolist (node (leff-forms--state-nodes state))
          (if (eq (plist-get node :type) :section)
              (dolist (child (plist-get node :fields))
                (collect child))
            (collect node))))
      (leff-forms--make-result-map (nreverse pairs) result-format))))

(defun leff-forms-set-value (key value &optional buffer)
  "Programmatically set field KEY to VALUE in form BUFFER and refresh display."
  (with-current-buffer (or buffer (current-buffer))
    (let* ((state (leff-forms--require-state))
           (spec (leff-forms--find-field-spec state key)))
      (when spec
        (leff-forms--snapshot-widgets state)
        (puthash key (leff-forms--to-raw-value spec value)
                 (leff-forms--state-values state))
        (leff-forms--render state key)))))

;;;###autoload
(cl-defun leff-forms-open (title fields &key initial on-submit on-cancel secret-p
                                 buffer-name submit-label cancel-label
                                 description validate result-format)
  "Open a declarative LEFF widget form buffer titled TITLE with FIELDS.

FIELDS is a list of field or section specification plists.
Supported field `:type' values:
  `:text'         Single-line or `:multiline t' text field.
  `:number'       Exact decimal input validated via `leff-math-parse';
                  returns a Calc number (or nil if empty & optional).
                  Options: `:min', `:max', `:positive', `:non-negative',
                  `:decimals', `:return-string'.
  `:date'         ISO `YYYY-MM-DD' date validated via `leff-time-parse-date',
                  defaulting to today (`:default-today nil' disables).
  `:choice'       Option list (`:options'), selected via `completing-read'
                  or radio buttons (`:style radio').
  `:checkbox'     Boolean checkbox (`t' or `nil').
  `:autocomplete' Text field with `:candidates' (list or 0/1-arg function),
                  an adjacent `[...]' button, and `C-SPC' / `TAB' inside the
                  field invoking `completing-read'.  Optional `:must-match t'.
  `:repeat'       Dynamic list of rows with `[+]' / `[-]' controls.  Provide
                  `:fields' for composite multi-field rows, or `:item-spec' /
                  `:item-type' for scalar rows.  Options: `:min-items',
                  `:max-items', `:default-items', `:add-label'.
  `:section'      Groups `:fields' under a heading; add `:collapsible t'
                  (and optional `:collapsed nil') for expandable sections.
                  Top-level fields with `:collapsible t' are also grouped
                  automatically.

Keyword arguments:
  `:initial'       Initial values as an alist, plist, or hash-table.
  `:on-submit'     Callback `(lambda (values) ...)' invoked after all
                   validations pass.  VALUES is an alist `((NAME . VAL) ...)'
                   by default (or a plist when `:result-format' is `plist').
  `:on-cancel'     Zero-argument callback invoked when the form is cancelled.
  `:secret-p'      When non-nil, hardens the buffer with
                   `leff-sec-harden-buffer' and wipes it via
                   `leff-sec-wipe-buffer' on close or kill.
  `:buffer-name'   Optional explicit buffer name.
  `:submit-label'  Custom label for the submit button.
  `:cancel-label'  Custom label for the cancel button.
  `:description'   Optional introductory text displayed under TITLE.
  `:validate'      Optional form-level validator `(lambda (values) ...)'
                   returning nil when valid, an error string, or an alist of
                   `(FIELD-NAME . ERROR-STRING)' entries.
  `:result-format' `alist' (default) or `plist'.

Returns the newly opened form buffer."
  (let* ((resolved-title (leff-forms--resolve-text title))
         (resolved-desc (when description (leff-forms--resolve-text description)))
         (resolved-submit (when submit-label (leff-forms--resolve-text submit-label)))
         (resolved-cancel (when cancel-label (leff-forms--resolve-text cancel-label)))
         (nodes (leff-forms--normalize-nodes fields))
         (init-pair (leff-forms--init-state-values nodes initial))
         (prev-buf (current-buffer))
         (buf-name (or buffer-name (format "*LEFF Form: %s*" resolved-title)))
         (existing (get-buffer buf-name)))
    ;; If reusing an existing hardened buffer, wipe it before switching.
    (when (and existing (leff-sec-buffer-hardened-p existing))
      (leff-sec-wipe-buffer existing))
    (let ((buf (get-buffer-create buf-name)))
      (switch-to-buffer buf)
      (leff-forms-mode)
      (when secret-p
        (leff-sec-harden-buffer buf)
        (add-hook 'kill-buffer-hook #'leff-forms--on-kill-buffer nil t))
      (let ((state (leff-forms--make-state
                    :title resolved-title
                    :description resolved-desc
                    :nodes nodes
                    :values (car init-pair)
                    :collapsed (cdr init-pair)
                    :widgets (make-hash-table :test 'equal)
                    :error-overlays nil
                    :form-error-marker nil
                    :on-submit on-submit
                    :on-cancel on-cancel
                    :validate validate
                    :secret-p (not (null secret-p))
                    :result-format (if (eq result-format 'plist) 'plist 'alist)
                    :submit-label resolved-submit
                    :cancel-label resolved-cancel
                    :prev-buffer prev-buf
                    :label-width (leff-forms--compute-label-width nodes))))
        (setq-local leff-forms--state state)
        (leff-forms--render state))
      buf)))

(provide 'leff-forms)

;;; leff-forms.el ends here
