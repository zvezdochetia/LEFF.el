;;; leff-charts.el --- Visual chart and KPI engine for LEFF -*- lexical-binding: t; -*-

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

;; Visual rendering engine for LEFF charts, KPI cards, and risk badges.
;;
;; Supports graphical Emacs (desktop GUI and Android) via built-in `svg.el'
;; and terminal Emacs (TTY) via colored `(space :width ...)' display bars.
;; Uses zero Unicode box-drawing or block-element pseudographics, resolves
;; all colors dynamically from the active Emacs theme, and performs all
;; numeric and percentage calculations via `leff-math' (without floats).

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'seq)
(require 'subr-x)
(require 'svg nil t)
(require 'leff-i18n)
(require 'leff-math)

(declare-function image-type-available-p "image" (type))
(declare-function svg-create "svg" (width height &rest args))
(declare-function svg-rectangle "svg" (svg x y width height &rest args))
(declare-function svg-line "svg" (svg x1 y1 x2 y2 &rest args))
(declare-function svg-circle "svg" (svg x y radius &rest args))
(declare-function svg-text "svg" (svg text &rest args))
(declare-function svg-insert-image "svg" (svg))

;;; Customization

(defgroup leff-charts nil
  "Visual chart, KPI card, and risk gauge engine for LEFF."
  :group 'leff
  :prefix "leff-charts-")

(defcustom leff-charts-prefer-svg t
  "When non-nil, render SVG graphics if supported by the current display.
Set to nil to force the text and `space-bar' fallback even in GUI."
  :type 'boolean
  :group 'leff-charts)

(defcustom leff-charts-default-width 540
  "Default SVG chart width in pixels."
  :type 'integer
  :group 'leff-charts)

(defcustom leff-charts-default-height 190
  "Default SVG chart height in pixels."
  :type 'integer
  :group 'leff-charts)

(defcustom leff-charts-kpi-card-width 172
  "Default width of a single SVG KPI card in pixels."
  :type 'integer
  :group 'leff-charts)

(defcustom leff-charts-kpi-card-height 78
  "Default height of a single SVG KPI card in pixels."
  :type 'integer
  :group 'leff-charts)

(defcustom leff-charts-kpi-card-gap 12
  "Horizontal gap between adjacent SVG KPI cards in pixels."
  :type 'integer
  :group 'leff-charts)

(defcustom leff-charts-kpi-max-per-row 4
  "Maximum number of SVG KPI cards rendered in a single horizontal row."
  :type 'integer
  :group 'leff-charts)

(defcustom leff-charts-risk-bar-width 8
  "Default character width of the bar inside `leff-charts-risk-badge'."
  :type 'integer
  :group 'leff-charts)

(defcustom leff-charts-tty-bar-width 24
  "Default character width of fallback bars in TTY mode."
  :type 'integer
  :group 'leff-charts)

(defcustom leff-charts-risk-low-threshold 30
  "Upper percentage threshold (inclusive) for low risk."
  :type 'integer
  :group 'leff-charts)

(defcustom leff-charts-risk-medium-threshold 65
  "Upper percentage threshold (inclusive) for medium risk."
  :type 'integer
  :group 'leff-charts)

(defcustom leff-charts-default-bar-orientation 'horizontal
  "Default bar chart orientation: `horizontal', `vertical', or `auto'."
  :type '(choice (const :tag "Horizontal" horizontal)
                 (const :tag "Vertical" vertical)
                 (const :tag "Automatic" auto))
  :group 'leff-charts)

(defcustom leff-charts-indent "  "
  "Leading indentation string inserted before block chart widgets."
  :type 'string
  :group 'leff-charts)

;;; Internationalization

(leff-i18n-register-dict
 'en
 '((charts-no-data . "No data available.")
   (charts-risk-low . "Low")
   (charts-risk-medium . "Medium")
   (charts-risk-high . "High")
   (charts-risk-tooltip . "Risk: %s (%d%%)")
   (charts-series-default . "Series %d")
   (charts-untitled . "Chart")
   (charts-suffix-k . "K")
   (charts-suffix-m . "M")
   (charts-suffix-b . "B")))

(leff-i18n-register-dict
 'ru
 '((charts-no-data . "Нет данных.")
   (charts-risk-low . "Низкий")
   (charts-risk-medium . "Средний")
   (charts-risk-high . "Высокий")
   (charts-risk-tooltip . "Риск: %s (%d%%)")
   (charts-series-default . "Серия %d")
   (charts-untitled . "График")
   (charts-suffix-k . "тыс.")
   (charts-suffix-m . "млн")
   (charts-suffix-b . "млрд")))

;;; Display Capability Detection

(defun leff-charts-svg-available-p ()
  "Return non-nil if SVG rendering is enabled and supported.
Checks `leff-charts-prefer-svg', `display-graphic-p', `svg-create',
and `image-type-available-p' for `svg'."
  (and leff-charts-prefer-svg
       (display-graphic-p)
       (fboundp 'svg-create)
       (fboundp 'svg-insert-image)
       (fboundp 'image-type-available-p)
       (image-type-available-p 'svg)))

;;; Dynamic Theme Color Resolution

(defun leff-charts--dark-theme-p ()
  "Return non-nil if the active frame uses a dark background."
  (let ((mode (frame-parameter nil 'background-mode)))
    (if mode
        (eq mode 'dark)
      t)))

(defun leff-charts--valid-color-string-p (color)
  "Return non-nil when COLOR is a usable non-unspecified color string."
  (and (stringp color)
       (not (string-empty-p color))
       (not (member color '("unspecified" "unspecified-fg" "unspecified-bg")))))

(defun leff-charts--color-to-hex (color fallback)
  "Convert Emacs COLOR string to a 6-digit CSS/SVG hex string.
Return FALLBACK when COLOR cannot be converted."
  (cond
   ((not (leff-charts--valid-color-string-p color))
    fallback)
   ((string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" color)
    color)
   ((string-match-p "\\`#[0-9a-fA-F]\\{3\\}\\'" color)
    (format "#%c%c%c%c%c%c"
            (aref color 1) (aref color 1)
            (aref color 2) (aref color 2)
            (aref color 3) (aref color 3)))
   ((string-match-p "\\`#[0-9a-fA-F]\\{12\\}\\'" color)
    (format "#%s%s%s"
            (substring color 1 3)
            (substring color 5 7)
            (substring color 9 11)))
   (t
    (let ((rgb (condition-case nil
                   (color-name-to-rgb color)
                 (error nil))))
      (if (and rgb (= (length rgb) 3))
          (color-rgb-to-hex (nth 0 rgb) (nth 1 rgb) (nth 2 rgb) 2)
        fallback)))))

(defun leff-charts--face-raw-color (face attribute fallback)
  "Read ATTRIBUTE (`:foreground' or `:background') from FACE dynamically.
Return FALLBACK when FACE is invalid or the attribute is unspecified."
  (let ((raw
         (cond
          ((leff-charts--valid-color-string-p face) face)
          ((and (symbolp face) (facep face))
           (if (eq attribute :background)
               (face-background face nil t)
             (face-foreground face nil t)))
          ((listp face)
           (or (plist-get face attribute)
               (plist-get face :foreground)
               (plist-get face :background)))
          (t nil))))
    (if (leff-charts--valid-color-string-p raw)
        raw
      fallback)))

(defun leff-charts--face-hex-color (face attribute fallback)
  "Read ATTRIBUTE from FACE and return a CSS/SVG `#rrggbb' hex color.
Return FALLBACK when unavailable."
  (leff-charts--color-to-hex
   (leff-charts--face-raw-color face attribute fallback)
   fallback))

(defun leff-charts-theme-palette ()
  "Compute a dynamic color palette from the active Emacs theme faces.
Reads `default', `highlight', `shadow', `font-lock-keyword-face',
`success', `warning', and `error' so charts adapt to light and dark themes."
  (let* ((dark-p (leff-charts--dark-theme-p))
         (fb-fg (if dark-p "#e0e0e0" "#24292e"))
         (fb-bg (if dark-p "#1e1e1e" "#ffffff"))
         (fb-card (if dark-p "#2a2d34" "#f3f4f6"))
         (fb-track (if dark-p "#3a3f4b" "#d8dce3"))
         (fb-muted (if dark-p "#8c92a4" "#6a737d"))
         (fb-accent (if dark-p "#51afef" "#0366d6"))
         (fb-ok (if dark-p "#98be65" "#22863a"))
         (fb-warn (if dark-p "#ecbe7b" "#b08800"))
         (fb-err (if dark-p "#ff6c6b" "#cb2431"))
         (fg (leff-charts--face-hex-color 'default :foreground fb-fg))
         (bg (leff-charts--face-hex-color 'default :background fb-bg))
         (card-bg (leff-charts--face-hex-color 'highlight :background fb-card))
         (track-bg (leff-charts--face-hex-color 'highlight :background fb-track))
         (track-raw (leff-charts--face-raw-color 'highlight :background fb-track))
         (muted (leff-charts--face-hex-color 'shadow :foreground fb-muted))
         (accent (leff-charts--face-hex-color 'font-lock-keyword-face
                                              :foreground fb-accent))
         (ok (leff-charts--face-hex-color 'success :foreground fb-ok))
         (warn (leff-charts--face-hex-color 'warning :foreground fb-warn))
         (err (leff-charts--face-hex-color 'error :foreground fb-err)))
    (list :dark-p dark-p
          :fg fg
          :bg bg
          :card-bg card-bg
          :track-bg track-bg
          :track-raw track-raw
          :muted muted
          :grid muted
          :accent accent
          :success ok
          :warning warn
          :error err)))

;;; Exact Math and Formatting Helpers (via `leff-math', no floats)

(defun leff-charts--to-math (val)
  "Convert VAL into a `leff-math' number without floating-point arithmetic."
  (cond
   ((null val) 0)
   ((floatp val)
    (or (leff-math-parse (number-to-string val) t) 0))
   ((leff-math-number-p val) val)
   ((stringp val)
    (or (leff-math-parse val t) 0))
   ((integerp val) val)
   (t 0)))

(defun leff-charts--to-int (val)
  "Round `leff-math' value VAL to the nearest Emacs Lisp integer."
  (let* ((m (leff-charts--to-math val))
         (rounded (leff-math-round m 0))
         (str (leff-math-format rounded 0 "" ".")))
    (truncate (string-to-number str))))

(defun leff-charts--clamp-percent (val)
  "Clamp VAL to the closed interval [0, 100] using `leff-math'."
  (let ((m (leff-charts--to-math val)))
    (leff-math-max 0 (leff-math-min 100 m))))

(defun leff-charts--format-compact (val)
  "Format numeric VAL compactly for chart axes using `leff-math'."
  (let* ((m (leff-charts--to-math val))
         (abs-m (leff-math-abs m))
         (billion 1000000000)
         (million 1000000)
         (thousand 1000))
    (cond
     ((>= (leff-math-cmp abs-m billion) 0)
      (concat (leff-math-format (leff-math-div m billion 0) 1 "" ".")
              (leff-t 'charts-suffix-b)))
     ((>= (leff-math-cmp abs-m million) 0)
      (concat (leff-math-format (leff-math-div m million 0) 1 "" ".")
              (leff-t 'charts-suffix-m)))
     ((>= (leff-math-cmp abs-m thousand) 0)
      (concat (leff-math-format (leff-math-div m thousand 0) 1 "" ".")
              (leff-t 'charts-suffix-k)))
     ((leff-math-equal-p m (leff-math-round m 0))
      (leff-math-format m 0 "" "."))
     (t
      (leff-math-format m 1 "" ".")))))

(defun leff-charts--format-value (val)
  "Format numeric VAL cleanly for chart value labels via `leff-math'."
  (let ((m (leff-charts--to-math val)))
    (if (leff-math-equal-p m (leff-math-round m 0))
        (leff-math-format m 0 " " ".")
      (leff-math-format m 2 " " "."))))

(defun leff-charts--truncate-text (str max-chars)
  "Truncate STR to at most MAX-CHARS characters using ASCII ellipsis."
  (let ((s (cond
            ((stringp str) str)
            ((null str) "")
            (t (format "%s" str)))))
    (if (and (integerp max-chars) (> max-chars 3) (> (length s) max-chars))
        (concat (substring s 0 (- max-chars 3)) "...")
      (if (and (integerp max-chars) (> max-chars 0) (> (length s) max-chars))
          (substring s 0 max-chars)
        s))))

(defun leff-charts--risk-level (pct)
  "Return risk severity symbol (`low', `medium', or `high') for PCT."
  (let ((clamped (leff-charts--clamp-percent pct)))
    (cond
     ((<= (leff-math-cmp clamped leff-charts-risk-low-threshold) 0) 'low)
     ((<= (leff-math-cmp clamped leff-charts-risk-medium-threshold) 0) 'medium)
     (t 'high))))

(defun leff-charts--risk-face (level)
  "Return the standard Emacs face symbol for risk LEVEL."
  (cond
   ((eq level 'low) 'success)
   ((eq level 'medium) 'warning)
   (t 'error)))

(defun leff-charts--risk-label (level)
  "Return localized human-readable label for risk LEVEL."
  (cond
   ((eq level 'low) (leff-t 'charts-risk-low))
   ((eq level 'medium) (leff-t 'charts-risk-medium))
   (t (leff-t 'charts-risk-high))))

(defun leff-charts--face-or-default-for-pct (face pct)
  "Resolve FACE symbol or pick a semantic risk face from PCT."
  (or face (leff-charts--risk-face (leff-charts--risk-level pct))))

(defun leff-charts--resolve-hex-for-face (face palette &optional fallback-key)
  "Resolve FACE to a CSS/SVG hex color using PALETTE and FALLBACK-KEY."
  (let ((fallback (or (plist-get palette (or fallback-key :accent))
                      (plist-get palette :accent))))
    (cond
     ((null face) fallback)
     ((eq face 'success) (plist-get palette :success))
     ((eq face 'warning) (plist-get palette :warning))
     ((eq face 'error) (plist-get palette :error))
     ((eq face 'font-lock-keyword-face) (plist-get palette :accent))
     ((eq face 'shadow) (plist-get palette :muted))
     ((eq face 'default) (plist-get palette :fg))
     ((eq face 'highlight) (plist-get palette :card-bg))
     (t (leff-charts--face-hex-color face :foreground fallback)))))

(defun leff-charts--resolve-raw-for-face (face palette &optional fallback-key)
  "Resolve FACE to an Emacs color string suitable for face properties."
  (let ((fallback (or (plist-get palette (or fallback-key :accent))
                      (plist-get palette :accent))))
    (if face
        (leff-charts--face-raw-color face :foreground fallback)
      fallback)))

;;; Space-Bar and Risk Badge

(defun leff-charts-space-bar-string (percent width-chars &optional face)
  "Return a propertized color bar string using `(space :width ...)'.
PERCENT is clamped to 0..100 via `leff-math'.  WIDTH-CHARS is the total
bar width in characters.  Optional FACE overrides the automatic color."
  (let* ((palette (leff-charts-theme-palette))
         (width (max 1 (if (integerp width-chars)
                           width-chars
                         (leff-charts--to-int width-chars))))
         (pct (leff-charts--clamp-percent percent))
         (raw-filled (if (leff-math-zero-p pct)
                         0
                       (leff-charts--to-int
                        (leff-math-div (leff-math-mul width pct) 100))))
         (filled (if (leff-math-zero-p pct)
                     0
                   (max 1 (min width raw-filled))))
         (empty (max 0 (- width filled)))
         (eff-face (leff-charts--face-or-default-for-pct face pct))
         (fill-color (leff-charts--resolve-raw-for-face eff-face palette :accent))
         (track-color (plist-get palette :track-raw)))
    (concat
     (when (> filled 0)
       (propertize " "
                   'display (list 'space :width filled)
                   'face (list :background fill-color)))
     (when (> empty 0)
       (propertize " "
                   'display (list 'space :width empty)
                   'face (list :background track-color))))))

(defun leff-charts-space-bar (percent width-chars &optional face)
  "Insert a colored bar for PERCENT of WIDTH-CHARS into the current buffer.
Uses Emacs `(space :width ...)' display properties with no Unicode
pseudographics.  Optional FACE sets the fill color.  Returns the inserted
propertized string."
  (let ((bar (leff-charts-space-bar-string percent width-chars face)))
    (insert bar)
    bar))

(defun leff-charts-risk-badge-string (percent &optional width show-label)
  "Return a propertized risk indicator string for PERCENT (0..100).
Optional WIDTH sets the bar width in characters.  When SHOW-LABEL is
non-nil, append the localized severity label."
  (let* ((pct (leff-charts--clamp-percent percent))
         (pct-int (leff-charts--to-int pct))
         (level (leff-charts--risk-level pct))
         (face (leff-charts--risk-face level))
         (label (leff-charts--risk-label level))
         (bar-w (or width leff-charts-risk-bar-width))
         (bar (leff-charts-space-bar-string pct bar-w face))
         (num-str (propertize (format " %3d%%" pct-int)
                              'face (list :inherit face :weight 'bold)))
         (lbl-str (if show-label
                      (propertize (format " (%s)" label)
                                  'face (list :inherit face))
                    ""))
         (tooltip (leff-t 'charts-risk-tooltip label pct-int)))
    (propertize (concat bar num-str lbl-str) 'help-echo tooltip)))

(defun leff-charts-risk-badge (percent &optional width show-label)
  "Insert a colored 0..100% risk badge into the current buffer.
Optional WIDTH sets the bar width in characters and SHOW-LABEL appends
the localized risk level name.  Returns the inserted string."
  (let ((badge (leff-charts-risk-badge-string percent width show-label)))
    (insert badge)
    badge))

;;; KPI Cards

(defun leff-charts--normalize-card (card)
  "Normalize a KPI CARD specification into a canonical plist.
Accepts either a plist (:title :value :percent :face :subtitle) or a
positional list (TITLE VALUE &optional PERCENT FACE SUBTITLE)."
  (if (and (consp card) (keywordp (car card)))
      (list :title (or (plist-get card :title) "")
            :value (let ((v (plist-get card :value)))
                     (if (stringp v) v (format "%s" (or v ""))))
            :percent (plist-get card :percent)
            :face (plist-get card :face)
            :subtitle (plist-get card :subtitle))
    (list :title (or (nth 0 card) "")
          :value (let ((v (nth 1 card)))
                   (if (stringp v) v (format "%s" (or v ""))))
          :percent (nth 2 card)
          :face (nth 3 card)
          :subtitle (nth 4 card))))

(defun leff-charts--chunk-list (items size)
  "Split ITEMS into consecutive sublists of at most SIZE elements."
  (let ((chunk-size (max 1 size))
        (rest items)
        (chunks nil))
    (while rest
      (push (seq-take rest chunk-size) chunks)
      (setq rest (seq-drop rest chunk-size)))
    (nreverse chunks)))

(defun leff-charts--kpi-value-font-size (value-str)
  "Choose an appropriate SVG font size for KPI VALUE-STR length."
  (let ((len (length value-str)))
    (cond
     ((<= len 11) 16)
     ((<= len 15) 13)
     (t 11))))

(defun leff-charts--render-kpi-row-svg (cards palette)
  "Render one horizontal row of normalized KPI CARDS as an SVG image."
  (let* ((card-w leff-charts-kpi-card-width)
         (card-h leff-charts-kpi-card-height)
         (gap leff-charts-kpi-card-gap)
         (count (length cards))
         (total-w (+ (* count card-w) (* (max 0 (1- count)) gap)))
         (fg (plist-get palette :fg))
         (card-bg (plist-get palette :card-bg))
         (muted (plist-get palette :muted))
         (svg (svg-create total-w card-h))
         (idx 0))
    (dolist (c cards)
      (let* ((x (* idx (+ card-w gap)))
             (pad-x 12)
             (inner-w (- card-w (* 2 pad-x)))
             (title (leff-charts--truncate-text (plist-get c :title) 20))
             (val (leff-charts--truncate-text (plist-get c :value) 20))
             (val-size (leff-charts--kpi-value-font-size val))
             (subtitle (plist-get c :subtitle))
             (raw-pct (plist-get c :percent))
             (has-pct (not (null raw-pct)))
             (pct (if has-pct (leff-charts--clamp-percent raw-pct) 100))
             (bar-w (if (leff-math-zero-p pct)
                        0
                      (max 2 (min inner-w
                                  (leff-charts--to-int
                                   (leff-math-div
                                    (leff-math-mul inner-w pct) 100))))))
             (card-face (plist-get c :face))
             (bar-color (leff-charts--resolve-hex-for-face
                         (or card-face
                             (if has-pct
                                 (leff-charts--risk-face
                                  (leff-charts--risk-level pct))
                               'font-lock-keyword-face))
                         palette :accent))
             (bar-y (- card-h 14)))
        ;; Card panel with subtle border for both light and dark themes
        (svg-rectangle svg x 1 (1- card-w) (- card-h 2)
                       :fill card-bg
                       :stroke muted
                       :stroke-opacity "0.35"
                       :stroke-width 1
                       :rx 8)
        ;; Title
        (svg-text svg title
                  :x (+ x pad-x) :y 20
                  :fill muted
                  :font-size 11)
        ;; Main metric value
        (svg-text svg val
                  :x (+ x pad-x) :y 44
                  :fill fg
                  :font-size val-size
                  :font-weight "bold")
        ;; Optional subtitle when space permits
        (when (and subtitle (stringp subtitle) (not (string-empty-p subtitle)))
          (svg-text svg (leff-charts--truncate-text subtitle 22)
                    :x (+ x pad-x) :y (- bar-y 4)
                    :fill muted
                    :font-size 9))
        ;; Mini progress track and fill
        (when has-pct
          (svg-rectangle svg (+ x pad-x) bar-y inner-w 6
                         :fill muted
                         :fill-opacity "0.25"
                         :rx 3)
          (when (> bar-w 0)
            (svg-rectangle svg (+ x pad-x) bar-y bar-w 6
                           :fill bar-color
                           :rx 3)))
        (setq idx (1+ idx))))
    (insert leff-charts-indent)
    (svg-insert-image svg)
    (insert "\n")))

(defun leff-charts--render-kpi-tty (cards)
  "Render normalized KPI CARDS as clean text with `space-bar' in TTY."
  (let* ((max-title (apply #'max 8 (mapcar (lambda (c)
                                             (min 22 (length (plist-get c :title))))
                                           cards)))
         (max-val (apply #'max 8 (mapcar (lambda (c)
                                           (min 20 (length (plist-get c :value))))
                                         cards)))
         (fmt (format "%%s%%-%ds  %%-%ds" max-title max-val)))
    (dolist (c cards)
      (let* ((title (leff-charts--truncate-text (plist-get c :title) max-title))
             (val (leff-charts--truncate-text (plist-get c :value) max-val))
             (raw-pct (plist-get c :percent))
             (face (plist-get c :face))
             (sub (plist-get c :subtitle)))
        (insert (format fmt
                        leff-charts-indent
                        (propertize title 'face 'shadow)
                        (propertize val 'face 'bold)))
        (when raw-pct
          (let* ((pct (leff-charts--clamp-percent raw-pct))
                 (pct-int (leff-charts--to-int pct)))
            (insert "  ")
            (leff-charts-space-bar pct 10 face)
            (insert (propertize (format " %3d%%" pct-int) 'face 'shadow))))
        (when (and sub (stringp sub) (not (string-empty-p sub)))
          (insert "  " (propertize sub 'face 'shadow)))
        (insert "\n")))))

(defun leff-charts-kpi-cards (cards)
  "Insert a row (or wrapped rows) of KPI CARDS into the current buffer.
Each element of CARDS may be either:
- A plist `(:title STR :value STR :percent NUM :face FACE :subtitle STR)'
- A list `(TITLE VALUE &optional PERCENT FACE SUBTITLE)'

Renders vector SVG cards when `leff-charts-svg-available-p' returns
non-nil, and falls back to aligned text with `space-bar' gauges in TTY."
  (when cards
    (let ((normalized (mapcar #'leff-charts--normalize-card cards)))
      (if (leff-charts-svg-available-p)
          (let ((palette (leff-charts-theme-palette)))
            (dolist (row (leff-charts--chunk-list normalized
                                                  leff-charts-kpi-max-per-row))
              (leff-charts--render-kpi-row-svg row palette)))
        (leff-charts--render-kpi-tty normalized))
      (insert "\n"))))

;;; Line Chart (1-2+ series, SVG with `space-bar' fallback)

(defun leff-charts--scalar-value-p (obj)
  "Return non-nil if OBJ represents a single numeric value or nil gap."
  (or (null obj)
      (numberp obj)
      (leff-math-number-p obj)
      (and (stringp obj) (not (null (leff-math-parse obj t))))))

(defun leff-charts--default-series-face (index)
  "Return the default theme face symbol for line series INDEX."
  (cond
   ((= (% index 4) 0) 'font-lock-keyword-face)
   ((= (% index 4) 1) 'success)
   ((= (% index 4) 2) 'warning)
   (t 'error)))

(defun leff-charts--normalize-series-item (item index)
  "Normalize one line-chart series ITEM at INDEX into a canonical plist."
  (let ((default-face (leff-charts--default-series-face index)))
    (cond
     ;; Plist form: (:name "..." :values (...) :face ... :unit "...")
     ((and (consp item) (keywordp (car item)))
      (list :name (or (plist-get item :name) (plist-get item :label))
            :values (or (plist-get item :values) (plist-get item :data))
            :face (or (plist-get item :face) default-face)
            :unit (plist-get item :unit)))
     ;; String-headed list or cons:
     ;; ("Name" (v1 v2 ...) [face] [unit]) or ("Name" . (v1 v2 ...))
     ((and (consp item) (stringp (car item)) (listp (cdr item)))
      (if (and (consp (cdr item))
               (listp (cadr item))
               (not (leff-math-number-p (cadr item))))
          (list :name (car item)
                :values (nth 1 item)
                :face (or (nth 2 item) default-face)
                :unit (nth 3 item))
        (list :name (car item)
              :values (cdr item)
              :face default-face
              :unit nil)))
     ;; Plain list of values: (v1 v2 ...)
     ((listp item)
      (list :name nil
            :values item
            :face default-face
            :unit nil))
     (t
      (list :name nil :values nil :face default-face :unit nil)))))

(defun leff-charts--normalize-series-list (series-list)
  "Normalize SERIES-LIST into a list of canonical series plists.
Supports 1-2 (or more) series as plists, labeled tuples/conses, nested
value lists, or a single flat list of numeric values."
  (cond
   ((null series-list) nil)
   ((leff-charts--scalar-value-p (car series-list))
    (list (leff-charts--normalize-series-item series-list 0)))
   (t
    (let ((idx 0)
          (result nil))
      (dolist (item series-list)
        (let ((norm (leff-charts--normalize-series-item item idx)))
          (when (plist-get norm :values)
            (push norm result)
            (setq idx (1+ idx)))))
      (nreverse result)))))

(defun leff-charts--series-bounds (series-list)
  "Return `(RAW-MIN RAW-MAX MAX-LEN)' across all numeric points in SERIES-LIST."
  (let ((min-v nil)
        (max-v nil)
        (max-len 0))
    (dolist (s series-list)
      (let ((vals (plist-get s :values)))
        (setq max-len (max max-len (length vals)))
        (dolist (v vals)
          (when (not (null v))
            (let ((m (leff-charts--to-math v)))
              (setq min-v (if (null min-v) m (leff-math-min min-v m)))
              (setq max-v (if (null max-v) m (leff-math-max max-v m))))))))
    (list min-v max-v max-len)))

(defun leff-charts--compute-axis-bounds (raw-min raw-max)
  "Compute padded `(MIN-V MAX-V RANGE)' from RAW-MIN and RAW-MAX via `leff-math'."
  (let* ((span (leff-math-sub raw-max raw-min))
         (pad (if (leff-math-zero-p span)
                  (if (leff-math-zero-p raw-max)
                      1
                    (leff-math-max 1 (leff-math-div (leff-math-abs raw-max) 10 1)))
                (leff-math-div span 10 1)))
         (min-v (leff-math-sub raw-min pad))
         (max-v (leff-math-add raw-max pad))
         (range (leff-math-sub max-v min-v)))
    (list min-v max-v (if (leff-math-zero-p range) 1 range))))

(defun leff-charts--label-step (count max-ticks)
  "Return positive integer stride for showing at most MAX-TICKS out of COUNT."
  (if (or (<= count max-ticks) (<= max-ticks 1))
      1
    (max 1 (/ (+ count (1- max-ticks)) max-ticks))))

(defun leff-charts--last-non-nil (vals)
  "Return the last non-nil element of VALS, or nil."
  (let ((found nil))
    (dolist (v vals)
      (when (not (null v))
        (setq found v)))
    found))

(defun leff-charts--render-line-svg (series labels title width height palette)
  "Render normalized line SERIES into an SVG image in the current buffer."
  (let* ((bounds (leff-charts--series-bounds series))
         (raw-min (nth 0 bounds))
         (raw-max (nth 1 bounds))
         (n-pts (nth 2 bounds))
         (axis (leff-charts--compute-axis-bounds raw-min raw-max))
         (min-v (nth 0 axis))
         (max-v (nth 1 axis))
         (range (nth 2 axis))
         (w (max 240 (or width leff-charts-default-width)))
         (h (max 120 (or height leff-charts-default-height)))
         (multi-p (> (length series) 1))
         (pad-l 62)
         (pad-r 18)
         (pad-t (if multi-p 48 36))
         (pad-b 28)
         (plot-w (max 40 (- w pad-l pad-r)))
         (plot-h (max 40 (- h pad-t pad-b)))
         (fg (plist-get palette :fg))
         (card-bg (plist-get palette :card-bg))
         (muted (plist-get palette :muted))
         (svg (svg-create w h))
         (title-str (leff-charts--truncate-text
                     (or title (leff-t 'charts-untitled)) 42)))
    ;; Background frame
    (svg-rectangle svg 1 1 (- w 2) (- h 2)
                   :fill card-bg
                   :stroke muted
                   :stroke-opacity "0.35"
                   :stroke-width 1
                   :rx 8)
    ;; Title
    (svg-text svg title-str
              :x 14 :y 22
              :fill fg
              :font-size 13
              :font-weight "bold")
    ;; Single-series latest value OR multi-series legend
    (if (not multi-p)
        (let* ((s0 (car series))
               (last-v (leff-charts--last-non-nil (plist-get s0 :values)))
               (unit (plist-get s0 :unit))
               (color (leff-charts--resolve-hex-for-face
                       (plist-get s0 :face) palette :accent))
               (val-text (if last-v
                             (concat (leff-charts--format-value last-v)
                                     (if (and unit (not (string-empty-p unit)))
                                         (concat " " unit)
                                       ""))
                           "")))
          (when (not (string-empty-p val-text))
            (svg-text svg val-text
                      :x (- w 14) :y 22
                      :fill color
                      :font-size 12
                      :font-weight "bold"
                      :text-anchor "end")))
      ;; Legend row for 2+ series
      (let ((lx 14)
            (s-idx 1))
        (dolist (s series)
          (let* ((color (leff-charts--resolve-hex-for-face
                         (plist-get s :face) palette :accent))
                 (name (or (plist-get s :name)
                           (leff-t 'charts-series-default s-idx)))
                 (short-name (leff-charts--truncate-text name 18)))
            (svg-rectangle svg lx 31 12 4 :fill color :rx 2)
            (svg-text svg short-name
                      :x (+ lx 17) :y 37
                      :fill fg
                      :font-size 10)
            (setq lx (+ lx 28 (* 7 (length short-name))))
            (setq s-idx (1+ s-idx))))))
    ;; Horizontal grid lines (4 levels: top, 2/3, 1/3, bottom)
    (let ((grid-steps 3))
      (dotimes (i (1+ grid-steps))
        (let* ((y (+ pad-t (leff-charts--to-int
                            (leff-math-div (leff-math-mul plot-h i)
                                           grid-steps 0))))
               (val (leff-math-sub
                     max-v
                     (leff-math-div (leff-math-mul range i) grid-steps 0)))
               (lbl (leff-charts--format-compact val)))
          (svg-line svg pad-l y (- w pad-r) y
                    :stroke muted
                    :stroke-opacity "0.45"
                    :stroke-dasharray "3,3")
          (svg-text svg lbl
                    :x (- pad-l 6) :y (+ y 3)
                    :fill muted
                    :font-size 10
                    :text-anchor "end"))))
    ;; Emphasized zero baseline if data crosses zero
    (when (and (leff-math-neg-p min-v) (leff-math-pos-p max-v))
      (let* ((zero-off (leff-charts--to-int
                        (leff-math-div
                         (leff-math-mul plot-h (leff-math-sub 0 min-v))
                         range 0)))
             (zero-y (+ pad-t (- plot-h zero-off))))
        (svg-line svg pad-l zero-y (- w pad-r) zero-y
                  :stroke fg
                  :stroke-opacity "0.4"
                  :stroke-width 1)))
    ;; X-axis labels
    (when labels
      (let* ((max-x-labels (max 2 (/ plot-w 68)))
             (stride (leff-charts--label-step n-pts max-x-labels)))
        (dotimes (idx n-pts)
          (when (or (= (% idx stride) 0) (= idx (1- n-pts)))
            (let* ((lbl (nth idx labels))
                   (x (if (<= n-pts 1)
                          (+ pad-l (/ plot-w 2))
                        (+ pad-l (leff-charts--to-int
                                  (leff-math-div (leff-math-mul plot-w idx)
                                                 (1- n-pts) 0)))))
                   (anchor (cond
                            ((= idx 0) "start")
                            ((= idx (1- n-pts)) "end")
                            (t "middle"))))
              (when (and lbl (not (string-empty-p (format "%s" lbl))))
                (svg-text svg (leff-charts--truncate-text lbl 10)
                          :x x :y (- h 8)
                          :fill muted
                          :font-size 10
                          :text-anchor anchor)))))))
    ;; Plot each series
    (let ((s-idx 0))
      (dolist (s series)
        (let* ((vals (plist-get s :values))
               (color (leff-charts--resolve-hex-for-face
                       (plist-get s :face) palette :accent))
               (radius (if (= s-idx 0) 3.5 3))
               (stroke-w (if (= s-idx 0) 2.5 2))
               (prev-x nil)
               (prev-y nil)
               (idx 0))
          (dolist (v vals)
            (if (null v)
                (setq prev-x nil prev-y nil)
              (let* ((m (leff-charts--to-math v))
                     (x (if (<= n-pts 1)
                            (+ pad-l (/ plot-w 2))
                          (+ pad-l (leff-charts--to-int
                                    (leff-math-div (leff-math-mul plot-w idx)
                                                   (1- n-pts) 0)))))
                     (y-off (leff-charts--to-int
                             (leff-math-div
                              (leff-math-mul plot-h (leff-math-sub m min-v))
                              range 0)))
                     (y (+ pad-t (- plot-h y-off))))
                (when prev-x
                  (svg-line svg prev-x prev-y x y
                            :stroke color
                            :stroke-width stroke-w))
                (svg-circle svg x y radius :fill color)
                (setq prev-x x prev-y y)))
            (setq idx (1+ idx))))
        (setq s-idx (1+ s-idx))))
    (insert leff-charts-indent)
    (svg-insert-image svg)
    (insert "\n\n")))

(defun leff-charts--render-line-tty (series labels title width)
  "Render normalized line SERIES in TTY mode using `leff-charts-space-bar'."
  (let* ((bar-w (if (and (integerp width) (> width 0) (<= width 60))
                    width
                  leff-charts-tty-bar-width))
         (max-abs 0))
    (dolist (s series)
      (dolist (v (plist-get s :values))
        (when (not (null v))
          (setq max-abs (leff-math-max max-abs
                                       (leff-math-abs (leff-charts--to-math v)))))))
    (when (and title (not (string-empty-p title)))
      (insert leff-charts-indent (propertize title 'face 'bold) "\n"))
    (let ((s-idx 1)
          (multi-p (> (length series) 1)))
      (dolist (s series)
        (let* ((name (or (plist-get s :name)
                         (when multi-p
                           (leff-t 'charts-series-default s-idx))))
               (vals (plist-get s :values))
               (face (plist-get s :face))
               (unit (plist-get s :unit))
               (idx 0))
          (when name
            (insert leff-charts-indent
                    (propertize (format "[%s]" name)
                                'face (list :inherit face :weight 'bold))
                    "\n"))
          (dolist (v vals)
            (let* ((lbl (leff-charts--truncate-text
                         (or (nth idx labels) (format "#%d" (1+ idx))) 12)))
              (if (null v)
                  (insert (format "%s%-12s  %s\n"
                                  leff-charts-indent lbl
                                  (propertize "-" 'face 'shadow)))
                (let* ((m (leff-charts--to-math v))
                       (pct (if (leff-math-pos-p max-abs)
                                (leff-math-percent (leff-math-abs m) max-abs 0)
                              0))
                       (eff-face (if (leff-math-neg-p m) 'error face))
                       (val-str (leff-charts--format-value m)))
                  (insert (format "%s%-12s  " leff-charts-indent lbl))
                  (leff-charts-space-bar pct bar-w eff-face)
                  (insert (format "  %s%s\n"
                                  val-str
                                  (if (and unit (not (string-empty-p unit)))
                                      (concat " " unit)
                                    "")))))
              (setq idx (1+ idx)))))
        (setq s-idx (1+ s-idx))))
    (insert "\n")))

(defun leff-charts-line-chart (series-list labels title &optional width height)
  "Insert a line chart for SERIES-LIST with LABELS and TITLE into buffer.
Supports 1 or 2 (or more) series.  Each series may be a plist
`(:name STR :values LIST :face FACE :unit STR)', a cons/list
`(NAME . VALUES)' / `(NAME VALUES &optional FACE UNIT)', or a list of
numbers.  Optional WIDTH and HEIGHT specify SVG dimensions in pixels.
Falls back to `leff-charts-space-bar' in TTY."
  (let* ((series (leff-charts--normalize-series-list series-list))
         (bounds (when series (leff-charts--series-bounds series))))
    (if (or (null series) (null (nth 0 bounds)))
        (insert leff-charts-indent
                (propertize (leff-t 'charts-no-data) 'face 'shadow)
                "\n\n")
      (if (leff-charts-svg-available-p)
          (leff-charts--render-line-svg series labels title width height
                                        (leff-charts-theme-palette))
        (leff-charts--render-line-tty series labels title width)))))

;;; Bar Chart (Horizontal & Vertical, SVG with `space-bar' fallback)

(defun leff-charts--normalize-bar-item (item)
  "Normalize one bar-chart category ITEM into a canonical plist.
Accepts `(LABEL . VALUE)', `(LABEL VALUE &optional FACE UNIT)', or a
plist `(:label :value :face :unit)'."
  (cond
   ((and (consp item) (keywordp (car item)))
    (list :label (format "%s" (or (plist-get item :label)
                                  (plist-get item :name)
                                  ""))
          :value (leff-charts--to-math (plist-get item :value))
          :face (plist-get item :face)
          :unit (plist-get item :unit)))
   ((and (consp item) (not (listp (cdr item))))
    (list :label (format "%s" (car item))
          :value (leff-charts--to-math (cdr item))
          :face nil
          :unit nil))
   ((and (consp item) (listp (cdr item)))
    (list :label (format "%s" (or (nth 0 item) ""))
          :value (leff-charts--to-math (nth 1 item))
          :face (nth 2 item)
          :unit (nth 3 item)))
   (t
    (list :label "" :value 0 :face nil :unit nil))))

(defun leff-charts--normalize-bar-pairs (pairs)
  "Normalize bar-chart PAIRS into a list of canonical plists."
  (mapcar #'leff-charts--normalize-bar-item pairs))

(defun leff-charts--bar-effective-orientation (items orientation)
  "Resolve bar chart ORIENTATION (`horizontal', `vertical', or `auto')."
  (let ((mode (or orientation leff-charts-default-bar-orientation)))
    (cond
     ((eq mode 'vertical) 'vertical)
     ((eq mode 'horizontal) 'horizontal)
     (t
      (if (and (<= (length items) 5)
               (seq-every-p (lambda (it)
                              (<= (length (plist-get it :label)) 10))
                            items))
          'vertical
        'horizontal)))))

(defun leff-charts--render-bar-horizontal-svg (items title width height palette)
  "Render horizontal SVG bar chart for ITEMS into the current buffer."
  (let* ((count (length items))
         (row-h 26)
         (pad-t 36)
         (pad-b 14)
         (pad-l 132)
         (pad-r 108)
         (w (max 300 (or width leff-charts-default-width)))
         (min-h (+ pad-t pad-b (* count row-h)))
         (h (if height (max height min-h) min-h))
         (plot-w (max 60 (- w pad-l pad-r)))
         (fg (plist-get palette :fg))
         (card-bg (plist-get palette :card-bg))
         (muted (plist-get palette :muted))
         (vals (mapcar (lambda (it) (plist-get it :value)) items))
         (has-neg (seq-some #'leff-math-neg-p vals))
         (min-v (if has-neg
                    (seq-reduce #'leff-math-min vals 0)
                  0))
         (max-v (seq-reduce #'leff-math-max vals 0))
         (range (leff-math-sub max-v min-v))
         (total-pos (if has-neg 0 (leff-math-sum vals)))
         (zero-x (if (and has-neg (leff-math-pos-p range))
                     (+ pad-l (leff-charts--to-int
                               (leff-math-div
                                (leff-math-mul plot-w (leff-math-neg min-v))
                                range 0)))
                   pad-l))
         (svg (svg-create w h))
         (title-str (leff-charts--truncate-text
                     (or title (leff-t 'charts-untitled)) 46))
         (idx 0))
    ;; Background frame
    (svg-rectangle svg 1 1 (- w 2) (- h 2)
                   :fill card-bg
                   :stroke muted
                   :stroke-opacity "0.35"
                   :stroke-width 1
                   :rx 8)
    ;; Title
    (svg-text svg title-str
              :x 14 :y 22
              :fill fg
              :font-size 13
              :font-weight "bold")
    ;; Zero baseline when negative values are present
    (when has-neg
      (svg-line svg zero-x pad-t zero-x (- h pad-b)
                :stroke muted
                :stroke-opacity "0.6"
                :stroke-width 1))
    ;; Category rows
    (dolist (it items)
      (let* ((y (+ pad-t (* idx row-h)))
             (bar-y (+ y 5))
             (bar-h 14)
             (lbl (leff-charts--truncate-text (plist-get it :label) 17))
             (val (plist-get it :value))
             (unit (plist-get it :unit))
             (neg-p (leff-math-neg-p val))
             (bar-face (or (plist-get it :face)
                           (if neg-p 'error 'font-lock-keyword-face)))
             (bar-color (leff-charts--resolve-hex-for-face
                         bar-face palette :accent))
             (bar-len (if (and (leff-math-pos-p range)
                               (not (leff-math-zero-p val)))
                          (max 2 (leff-charts--to-int
                                  (leff-math-div
                                   (leff-math-mul plot-w (leff-math-abs val))
                                   range 0)))
                        0))
             (bar-x (if neg-p (max pad-l (- zero-x bar-len)) zero-x))
             (share-str (if (and (not has-neg) (leff-math-pos-p total-pos))
                            (format " (%d%%)"
                                    (leff-charts--to-int
                                     (leff-math-percent val total-pos 0)))
                          ""))
             (val-str (concat (leff-charts--format-value val)
                              (if (and unit (not (string-empty-p unit)))
                                  (concat " " unit)
                                "")
                              share-str)))
        ;; Category label
        (svg-text svg lbl
                  :x 14 :y (+ y 16)
                  :fill fg
                  :font-size 11)
        ;; Track background (only when all values non-negative)
        (unless has-neg
          (svg-rectangle svg pad-l bar-y plot-w bar-h
                         :fill muted
                         :fill-opacity "0.18"
                         :rx 3))
        ;; Value bar
        (when (> bar-len 0)
          (svg-rectangle svg bar-x bar-y bar-len bar-h
                         :fill bar-color
                         :rx 3))
        ;; Right-aligned value text
        (svg-text svg (leff-charts--truncate-text val-str 16)
                  :x (- w 12) :y (+ y 16)
                  :fill fg
                  :font-size 10
                  :text-anchor "end")
        (setq idx (1+ idx))))
    (insert leff-charts-indent)
    (svg-insert-image svg)
    (insert "\n\n")))

(defun leff-charts--render-bar-vertical-svg (items title width height palette)
  "Render vertical SVG bar chart for ITEMS into the current buffer."
  (let* ((count (length items))
         (w (max 280 (or width leff-charts-default-width)))
         (h (max 160 (or height leff-charts-default-height)))
         (pad-l 58)
         (pad-r 18)
         (pad-t 38)
         (pad-b 30)
         (plot-w (max 60 (- w pad-l pad-r)))
         (plot-h (max 50 (- h pad-t pad-b)))
         (fg (plist-get palette :fg))
         (card-bg (plist-get palette :card-bg))
         (muted (plist-get palette :muted))
         (vals (mapcar (lambda (it) (plist-get it :value)) items))
         (has-neg (seq-some #'leff-math-neg-p vals))
         (min-v (if has-neg (seq-reduce #'leff-math-min vals 0) 0))
         (max-v (seq-reduce #'leff-math-max vals 0))
         (range (let ((r (leff-math-sub max-v min-v)))
                  (if (leff-math-pos-p r) r 1)))
         (zero-y (+ pad-t (leff-charts--to-int
                           (leff-math-div (leff-math-mul plot-h max-v)
                                          range 0))))
         (slot-w (max 16 (/ plot-w (max 1 count))))
         (bar-w (max 8 (min 48 (/ (* slot-w 3) 5))))
         (svg (svg-create w h))
         (title-str (leff-charts--truncate-text
                     (or title (leff-t 'charts-untitled)) 46))
         (idx 0))
    ;; Background frame
    (svg-rectangle svg 1 1 (- w 2) (- h 2)
                   :fill card-bg
                   :stroke muted
                   :stroke-opacity "0.35"
                   :stroke-width 1
                   :rx 8)
    ;; Title
    (svg-text svg title-str
              :x 14 :y 22
              :fill fg
              :font-size 13
              :font-weight "bold")
    ;; Grid lines (top, middle, bottom)
    (let ((grid-steps 2))
      (dotimes (i (1+ grid-steps))
        (let* ((y (+ pad-t (leff-charts--to-int
                            (leff-math-div (leff-math-mul plot-h i)
                                           grid-steps 0))))
               (val (leff-math-sub
                     max-v
                     (leff-math-div (leff-math-mul range i) grid-steps 0))))
          (svg-line svg pad-l y (- w pad-r) y
                    :stroke muted
                    :stroke-opacity "0.4"
                    :stroke-dasharray "3,3")
          (svg-text svg (leff-charts--format-compact val)
                    :x (- pad-l 6) :y (+ y 3)
                    :fill muted
                    :font-size 10
                    :text-anchor "end"))))
    ;; Baseline
    (svg-line svg pad-l zero-y (- w pad-r) zero-y
              :stroke fg
              :stroke-opacity "0.4"
              :stroke-width 1)
    ;; Vertical columns
    (dolist (it items)
      (let* ((center-x (+ pad-l (* idx slot-w) (/ slot-w 2)))
             (bar-x (- center-x (/ bar-w 2)))
             (val (plist-get it :value))
             (neg-p (leff-math-neg-p val))
             (bar-face (or (plist-get it :face)
                           (if neg-p 'error 'font-lock-keyword-face)))
             (bar-color (leff-charts--resolve-hex-for-face
                         bar-face palette :accent))
             (bar-h (if (leff-math-zero-p val)
                        0
                      (max 2 (leff-charts--to-int
                              (leff-math-div
                               (leff-math-mul plot-h (leff-math-abs val))
                               range 0)))))
             (bar-y (if neg-p zero-y (max pad-t (- zero-y bar-h))))
             (lbl (leff-charts--truncate-text (plist-get it :label) 10)))
        (when (> bar-h 0)
          (svg-rectangle svg bar-x bar-y bar-w bar-h
                         :fill bar-color
                         :rx 3))
        (svg-text svg (leff-charts--format-compact val)
                  :x center-x
                  :y (if neg-p (+ bar-y bar-h 11) (max (+ pad-t 8) (- bar-y 4)))
                  :fill fg
                  :font-size 9
                  :text-anchor "middle")
        (svg-text svg lbl
                  :x center-x :y (- h 8)
                  :fill muted
                  :font-size 10
                  :text-anchor "middle")
        (setq idx (1+ idx))))
    (insert leff-charts-indent)
    (svg-insert-image svg)
    (insert "\n\n")))

(defun leff-charts--render-bar-tty (items title width)
  "Render bar-chart ITEMS in TTY mode using `leff-charts-space-bar'."
  (let* ((bar-w (if (and (integerp width) (> width 0) (<= width 60))
                    width
                  leff-charts-tty-bar-width))
         (vals (mapcar (lambda (it) (plist-get it :value)) items))
         (has-neg (seq-some #'leff-math-neg-p vals))
         (total-pos (if has-neg 0 (leff-math-sum vals)))
         (max-abs (seq-reduce
                   (lambda (acc v)
                     (leff-math-max acc (leff-math-abs v)))
                   vals 0))
         (max-lbl (apply #'max 8 (mapcar (lambda (it)
                                           (min 24 (length (plist-get it :label))))
                                         items)))
         (lbl-fmt (format "%%s%%-%ds  " max-lbl)))
    (when (and title (not (string-empty-p title)))
      (insert leff-charts-indent (propertize title 'face 'bold) "\n"))
    (dolist (it items)
      (let* ((lbl (leff-charts--truncate-text (plist-get it :label) max-lbl))
             (val (plist-get it :value))
             (unit (plist-get it :unit))
             (neg-p (leff-math-neg-p val))
             (pct (if (leff-math-pos-p max-abs)
                      (leff-math-percent (leff-math-abs val) max-abs 0)
                    0))
             (face (or (plist-get it :face)
                       (if neg-p 'error 'font-lock-keyword-face)))
             (share-str (if (and (not has-neg) (leff-math-pos-p total-pos))
                            (format " (%d%%)"
                                    (leff-charts--to-int
                                     (leff-math-percent val total-pos 0)))
                          "")))
        (insert (format lbl-fmt leff-charts-indent lbl))
        (leff-charts-space-bar pct bar-w face)
        (insert (format "  %s%s%s\n"
                        (leff-charts--format-value val)
                        (if (and unit (not (string-empty-p unit)))
                            (concat " " unit)
                          "")
                        (propertize share-str 'face 'shadow)))))
    (insert "\n")))

(defun leff-charts-bar-chart (pairs title &optional width height orientation)
  "Insert a category bar chart for PAIRS with TITLE into the current buffer.
Each element of PAIRS may be `(LABEL . VALUE)', `(LABEL VALUE &optional
FACE UNIT)', or a plist `(:label STR :value NUM :face FACE :unit STR)'.
Optional WIDTH and HEIGHT set SVG dimensions in pixels.  Optional
ORIENTATION may be `horizontal', `vertical', or `auto'.  Falls back to
`leff-charts-space-bar' in TTY."
  (let ((items (leff-charts--normalize-bar-pairs pairs)))
    (if (null items)
        (insert leff-charts-indent
                (propertize (leff-t 'charts-no-data) 'face 'shadow)
                "\n\n")
      (if (leff-charts-svg-available-p)
          (let ((palette (leff-charts-theme-palette))
                (eff-orient (leff-charts--bar-effective-orientation
                             items orientation)))
            (if (eq eff-orient 'vertical)
                (leff-charts--render-bar-vertical-svg
                 items title width height palette)
              (leff-charts--render-bar-horizontal-svg
               items title width height palette)))
        (leff-charts--render-bar-tty items title width)))))

(provide 'leff-charts)

;;; leff-charts.el ends here
