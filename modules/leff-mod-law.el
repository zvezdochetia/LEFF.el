;;; leff-mod-law.el --- Local law library and reference viewer for LEFF -*- lexical-binding: t; -*-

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

;; Local legal and normative text library for LEFF.
;;
;; Searches and displays user-maintained plain-text legal reference files
;; (`.txt', `.org', `.md') stored under `leff-law-directory' (default
;; `~/leff/law/'), provides direct programmatic jump-to-article links for
;; other modules such as `leff-mod-risk', and offers a configurable
;; international fallback to external legal portals via `eww' with
;; `leff-sec-ensure-nsm' enforcement.
;;
;; Targets GNU Emacs 27.2+ (GUI, TTY, and Android) with zero external
;; dependencies.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'url-util)
(require 'eww)
(require 'leff-i18n)
(require 'leff-sec)
(require 'leff-ui)

;; ============================================================================
;; Localization Keys
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((law-title                . "Law Library")
   (law-search-btn           . "Search: %s")
   (law-search-placeholder   . "<press / to search>")
   (law-search-prompt        . "Search law library: ")
   (law-clear-btn            . "Clear")
   (law-refresh-btn          . "Refresh")
   (law-folders-label        . "Folders:")
   (law-types-label          . "Types:")
   (law-root-label           . "law/")
   (law-results-header       . "Matches found in %d file(s) for \"%s\":")
   (law-match-count-line     . "line %d, %d match(es)")
   (law-no-results           . "No matches found in selected folders and file types.")
   (law-browse-folder        . "Folder: %s")
   (law-folder-empty         . "(no matching files)")
   (law-library-empty-hint   . "Place .txt, .org, or .md reference texts in %s to search them offline.")
   (law-external-header      . "External legal search (via EWW):")
   (law-no-engines           . "No external search engines configured in `leff-law-search-engines'.")
   (law-external-search-btn  . "Search \"%s\" in %s")
   (law-ref-not-found-title  . "Reference Not Found")
   (law-ref-not-found-header . "No local reference matched your request")
   (law-ref-not-found-file   . "File hint: %s")
   (law-ref-not-found-term   . "Search term: %s")
   (law-ref-not-found-dir    . "Searched library: %s")
   (law-ref-not-found-any    . "(any file)")
   (law-ref-open-external    . "Search online via EWW (%s)")
   (law-back-btn             . "Back to Law Library")
   (law-view-header-matches  . "%s | match %d/%d for \"%s\" | [n/p] next/prev  [/] find  [w] web  [q] back")
   (law-view-header-plain    . "%s (read-only) | [/] find  [w] web  [q] back")
   (law-view-no-term         . "No active search term in this buffer.")
   (law-view-no-matches      . "No matches for \"%s\" in this file.")
   (law-view-search-prompt   . "Find in document: ")
   (law-view-wrapped         . "Wrapped around document.")
   (law-ref-prompt-file      . "File name hint (optional): ")
   (law-ref-prompt-term      . "Search term: ")
   (law-err-read-file        . "LEFF Law: Could not read file %s: %s")
   (law-err-no-engine        . "No external search engine configured.")
   (law-help-title           . "Law Library Help")
   (law-help-body-1          . "Press [/] to search across selected folders and file types (.txt, .org, .md).")
   (law-help-body-2          . "Toggle [X]/[ ] buttons to include or exclude subdirectories of ~/leff/law/ and file extensions.")
   (law-help-body-3          . "Activate any search result to open the document in read-only mode directly at the matched passage.")
   (law-help-body-4          . "In the document viewer use [n]/[p] to move between matches, [/] to search inside the file, [w] for EWW, and [q] to return.")
   (law-help-body-5          . "Press [1]..[9] to query configured external legal portals in EWW (with NSM verification).")))

(leff-i18n-register-dict
 'ru
 '((law-title                . "Библиотека законов")
   (law-search-btn           . "Поиск: %s")
   (law-search-placeholder   . "<нажмите / для ввода>")
   (law-search-prompt        . "Поиск по законам: ")
   (law-clear-btn            . "Сброс")
   (law-refresh-btn          . "Обновить")
   (law-folders-label        . "Папки:")
   (law-types-label          . "Типы:")
   (law-root-label           . "law/")
   (law-results-header       . "Найдено совпадений в %d файл(ах) по запросу \"%s\":")
   (law-match-count-line     . "строка %d, совпадений: %d")
   (law-no-results           . "Совпадений в выбранных папках и типах файлов не найдено.")
   (law-browse-folder        . "Папка: %s")
   (law-folder-empty         . "(нет подходящих файлов)")
   (law-library-empty-hint   . "Поместите текстовые файлы .txt, .org или .md в %s для локального поиска.")
   (law-external-header      . "Внешний поиск в интернете (через EWW):")
   (law-no-engines           . "Внешние поисковики не настроены в `leff-law-search-engines'.")
   (law-external-search-btn  . "Искать \"%s\" в %s")
   (law-ref-not-found-title  . "Ссылка не найдена")
   (law-ref-not-found-header . "Локальное совпадение не найдено")
   (law-ref-not-found-file   . "Файл (подсказка): %s")
   (law-ref-not-found-term   . "Искомая фраза: %s")
   (law-ref-not-found-dir    . "Папка библиотеки: %s")
   (law-ref-not-found-any    . "(любой файл)")
   (law-ref-open-external    . "Найти в интернете через EWW (%s)")
   (law-back-btn             . "Назад к законам")
   (law-view-header-matches  . "%s | совп. %d/%d для \"%s\" | [n/p] след/пред  [/] поиск  [w] веб  [q] назад")
   (law-view-header-plain    . "%s (только чтение) | [/] поиск  [w] веб  [q] назад")
   (law-view-no-term         . "В этом буфере нет активного поискового запроса.")
   (law-view-no-matches      . "Совпадений для \"%s\" в этом файле не найдено.")
   (law-view-search-prompt   . "Найти в документе: ")
   (law-view-wrapped         . "Поиск продолжен с начала/конца документа.")
   (law-ref-prompt-file      . "Подсказка имени файла (необязательно): ")
   (law-ref-prompt-term      . "Искомый текст / статья: ")
   (law-err-read-file        . "LEFF Законы: не удалось прочитать файл %s: %s")
   (law-err-no-engine        . "Не настроен ни один внешний поисковик.")
   (law-help-title           . "Справка: Библиотека законов")
   (law-help-body-1          . "Нажмите [/] для поиска по выбранным папкам и типам файлов (.txt, .org, .md).")
   (law-help-body-2          . "Переключайте кнопки [X]/[ ] для фильтрации подпапок ~/leff/law/ и расширений.")
   (law-help-body-3          . "Нажмите на любой результат поиска, чтобы открыть текст в режиме чтения прямо на найденном месте.")
   (law-help-body-4          . "В режиме просмотра используйте [n]/[p] для перехода по совпадениям, [/] для поиска по документу, [w] для EWW и [q] для возврата.")
   (law-help-body-5          . "Нажмите [1]..[9] для поиска в настроенных внешних правовых порталах через EWW (с проверкой NSM).")))

;; ============================================================================
;; Customization
;; ============================================================================

(defgroup leff-mod-law nil
  "Local legal reference library and search settings for LEFF."
  :group 'leff
  :prefix "leff-law-")

(defcustom leff-law-directory (expand-file-name "~/leff/law/")
  "Root directory containing user-maintained legal and normative texts."
  :type 'directory
  :group 'leff-mod-law)

(defcustom leff-law-extensions '("txt" "org" "md")
  "List of file extensions (without leading dot) searchable in `leff-law-directory'."
  :type '(repeat string)
  :group 'leff-mod-law)

(defcustom leff-law-context-words 5
  "Number of context words shown before and after a match in search snippets."
  :type 'integer
  :group 'leff-mod-law)

(defcustom leff-law-search-engines
  '(("DuckDuckGo Lite" . "https://lite.duckduckgo.com/lite/?q=%s"))
  "Configurable list of external legal search engines.
Each element is a cons cell `(NAME . URL-TEMPLATE)', where URL-TEMPLATE
contains `%s' as a placeholder for the URL-encoded search query.
Users may add international or regional legal portals (such as EUR-Lex,
Legislation.gov.uk, Cornell LII, or national legal databases)."
  :type '(repeat (cons (string :tag "Engine name")
                       (string :tag "URL template (with %s)")))
  :group 'leff-mod-law)

;; ============================================================================
;; Internal State
;; ============================================================================

(defvar leff-mod-law--query ""
  "Current search query string in the Law Library view.")

(defvar leff-mod-law--selected-dirs nil
  "List of currently selected subdirectories in `leff-law-directory'.")

(defvar leff-mod-law--dirs-initialized nil
  "Non-nil once `leff-mod-law--selected-dirs' has been initialized.")

(defvar leff-mod-law--selected-types nil
  "List of currently selected file extensions (without leading dot).")

(defvar leff-mod-law--types-initialized nil
  "Non-nil once `leff-mod-law--selected-types' has been initialized.")

(defvar leff-mod-law--results nil
  "Cached list of search result plists for `leff-mod-law--query'.")

(defvar-local leff-mod-law--view-file nil
  "Absolute file path displayed in the current read-only law viewer buffer.")

(defvar-local leff-mod-law--view-term nil
  "Active search term highlighted in the current law viewer buffer.")

(defvar-local leff-mod-law--view-overlays nil
  "List of highlight overlays in the current law viewer buffer.")

(defvar-local leff-mod-law--view-match-index 0
  "Zero-based index of the currently focused match in the law viewer buffer.")

;; ============================================================================
;; Directory and File Helpers
;; ============================================================================

(defun leff-mod-law--root-dir ()
  "Return expanded `leff-law-directory' as a directory file name."
  (file-name-as-directory (expand-file-name leff-law-directory)))

(defun leff-mod-law--ensure-dir ()
  "Ensure `leff-law-directory' exists on disk and return its path."
  (let ((dir (leff-mod-law--root-dir)))
    (unless (file-directory-p dir)
      (make-directory dir t))
    dir))

(defun leff-mod-law--list-subdirs ()
  "Return list of filterable folder entries in `leff-law-directory'.
Always starts with `.' representing the root directory itself, followed
by sorted non-hidden immediate subdirectories."
  (let ((root (leff-mod-law--root-dir))
        (subdirs nil))
    (when (file-directory-p root)
      (condition-case nil
          (dolist (entry (directory-files root t "\\`[^.]"))
            (when (file-directory-p entry)
              (push (file-name-nondirectory (directory-file-name entry)) subdirs)))
        (file-error nil)))
    (cons "." (sort subdirs #'string<))))

(defun leff-mod-law--sync-filters ()
  "Initialize or synchronize folder and extension filter states."
  (let ((available-dirs (leff-mod-law--list-subdirs)))
    (if (not leff-mod-law--dirs-initialized)
        (setq leff-mod-law--selected-dirs (copy-sequence available-dirs)
              leff-mod-law--dirs-initialized t)
      (setq leff-mod-law--selected-dirs
            (seq-filter (lambda (d) (member d available-dirs))
                        leff-mod-law--selected-dirs))))
  (if (not leff-mod-law--types-initialized)
      (setq leff-mod-law--selected-types (copy-sequence leff-law-extensions)
            leff-mod-law--types-initialized t)
    (setq leff-mod-law--selected-types
          (seq-filter (lambda (ext) (member ext leff-law-extensions))
                      leff-mod-law--selected-types))))

(defun leff-mod-law--extension-regexp (types)
  "Return a regexp matching file names ending in any extension in TYPES.
Returns nil when TYPES is empty."
  (when types
    (concat "\\." (regexp-opt types t) "\\'")))

(defun leff-mod-law--list-files-recursive (dir ext-rx)
  "Recursively collect regular non-hidden files in DIR matching EXT-RX."
  (let ((case-fold-search t)
        (result nil))
    (when (and ext-rx (file-directory-p dir))
      (condition-case nil
          (dolist (entry (directory-files dir t "\\`[^.]"))
            (cond
             ((file-directory-p entry)
              (setq result (nconc result
                                  (leff-mod-law--list-files-recursive entry ext-rx))))
             ((and (file-regular-p entry)
                   (string-match-p ext-rx entry))
              (push entry result))))
        (file-error nil)))
    (sort result #'string<)))

(defun leff-mod-law--list-files-in-subdir (sub types)
  "Return sorted regular files for folder key SUB matching extensions TYPES.
When SUB is `.', only files directly inside `leff-law-directory' are
returned so subdirectories are not double-counted.  For named
subdirectories, files are collected recursively."
  (let ((ext-rx (leff-mod-law--extension-regexp types))
        (root (leff-mod-law--root-dir))
        (case-fold-search t))
    (when ext-rx
      (if (equal sub ".")
          (let ((files nil))
            (when (file-directory-p root)
              (condition-case nil
                  (dolist (entry (directory-files root t "\\`[^.]"))
                    (when (and (file-regular-p entry)
                               (string-match-p ext-rx entry))
                      (push entry files)))
                (file-error nil)))
            (sort files #'string<))
        (leff-mod-law--list-files-recursive
         (expand-file-name sub root) ext-rx)))))

(defun leff-mod-law--collect-files (dirs types)
  "Return deduplicated sorted list of files across DIRS matching TYPES."
  (let ((all nil))
    (dolist (sub dirs)
      (dolist (f (leff-mod-law--list-files-in-subdir sub types))
        (unless (member f all)
          (push f all))))
    (sort all #'string<)))

(defun leff-mod-law--relative-path (file)
  "Return FILE path relative to `leff-law-directory'."
  (file-relative-name (expand-file-name file) (leff-mod-law--root-dir)))

;; ============================================================================
;; Search Engine & Snippet Extraction
;; ============================================================================

(defun leff-mod-law--extract-snippet (text beg end &optional context-words)
  "Extract a snippet around BEG..END in TEXT with +/- CONTEXT-WORDS words.
BEG and END are 0-based character indices into TEXT.  The matched
substring is propertized with face `match'."
  (let* ((n (max 1 (or context-words leff-law-context-words 5)))
         (pre-raw (substring text 0 beg))
         (matched (replace-regexp-in-string "[ \t\n\r]+" " " (substring text beg end)))
         (post-raw (substring text end))
         (pre-words (split-string pre-raw "[ \t\n\r]+" t))
         (post-words (split-string post-raw "[ \t\n\r]+" t))
         (has-more-pre (> (length pre-words) n))
         (has-more-post (> (length post-words) n))
         (pre-str (mapconcat #'identity (last pre-words n) " "))
         (post-str (mapconcat #'identity (seq-take post-words n) " ")))
    (concat (if has-more-pre "... " "")
            (if (string-empty-p pre-str) "" (concat pre-str " "))
            (propertize matched 'face 'match)
            (if (string-empty-p post-str) "" (concat " " post-str))
            (if has-more-post " ..." ""))))

(defun leff-mod-law--search-file (file query)
  "Perform case-insensitive literal search for QUERY in FILE.
Returns a plist `(:file FILE :pos BEG :end END :line LINE :snippet STR
:count COUNT)' when at least one match is found, or nil otherwise."
  (when (and (stringp query)
             (not (string-empty-p query))
             (file-regular-p file)
             (file-readable-p file))
    (condition-case err
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          (let ((case-fold-search t))
            (when (search-forward query nil t)
              (let* ((first-beg (match-beginning 0))
                     (first-end (match-end 0))
                     (line-no (line-number-at-pos first-beg))
                     (text (buffer-string))
                     (snippet (leff-mod-law--extract-snippet
                               text (1- first-beg) (1- first-end)))
                     (count 1))
                (while (search-forward query nil t)
                  (setq count (1+ count)))
                (list :file file
                      :pos first-beg
                      :end first-end
                      :line line-no
                      :snippet snippet
                      :count count)))))
      (file-error
       (message "%s" (leff-t 'law-err-read-file file (error-message-string err)))
       nil))))

(defun leff-mod-law-search (query &optional dirs types)
  "Search for QUERY across DIRS and file extensions TYPES.
DIRS defaults to `leff-mod-law--selected-dirs' (or all subdirectories).
TYPES defaults to `leff-mod-law--selected-types' (or `leff-law-extensions').
Returns a list of match plists."
  (let* ((q (string-trim (or query "")))
         (use-dirs (or dirs (leff-mod-law--list-subdirs)))
         (use-types (or types leff-law-extensions))
         (hits nil))
    (when (and (not (string-empty-p q)) use-dirs use-types)
      (dolist (file (leff-mod-law--collect-files use-dirs use-types))
        (let ((hit (leff-mod-law--search-file file q)))
          (when hit
            (push hit hits)))))
    (nreverse hits)))

(defun leff-mod-law--run-current-search ()
  "Recompute `leff-mod-law--results' for the current UI query and filters."
  (setq leff-mod-law--results
        (if (or (string-empty-p (string-trim leff-mod-law--query))
                (null leff-mod-law--selected-dirs)
                (null leff-mod-law--selected-types))
            nil
          (leff-mod-law-search leff-mod-law--query
                               leff-mod-law--selected-dirs
                               leff-mod-law--selected-types))))

;; ============================================================================
;; External Search Engines (EWW + NSM)
;; ============================================================================

(defun leff-mod-law-add-search-engine (name url-template)
  "Add or update external legal search engine NAME with URL-TEMPLATE.
URL-TEMPLATE should include `%s' where the URL-encoded query is inserted."
  (unless (and (stringp name) (not (string-empty-p name)))
    (signal 'wrong-type-argument (list 'stringp name)))
  (unless (and (stringp url-template) (not (string-empty-p url-template)))
    (signal 'wrong-type-argument (list 'stringp url-template)))
  (let ((existing (assoc name leff-law-search-engines)))
    (if existing
        (setcdr existing url-template)
      (setq leff-law-search-engines
            (append leff-law-search-engines (list (cons name url-template))))))
  leff-law-search-engines)

(defun leff-mod-law-build-search-url (url-template query)
  "Build an external search URL from URL-TEMPLATE and QUERY.
Replaces literal `%s' in URL-TEMPLATE with URL-encoded QUERY."
  (let* ((q (string-trim (or query "")))
         (encoded (url-hexify-string q)))
    (if (string-match-p "%s" url-template)
        (replace-regexp-in-string "%s" encoded url-template t t)
      url-template)))

(defun leff-mod-law-open-external (query &optional engine-index)
  "Open QUERY in an external legal search engine via `eww'.
ENGINE-INDEX is a zero-based index into `leff-law-search-engines'
\(defaults to 0).  Always enforces `leff-sec-ensure-nsm' before
launching `eww'."
  (interactive
   (list (read-string (leff-t 'law-search-prompt) leff-mod-law--query) 0))
  (let* ((idx (or engine-index 0))
         (engine (or (nth idx leff-law-search-engines)
                     (car leff-law-search-engines))))
    (unless engine
      (user-error "%s" (leff-t 'law-err-no-engine)))
    (leff-sec-ensure-nsm)
    (let ((url (leff-mod-law-build-search-url (cdr engine) query)))
      (eww url)
      url)))

;; ============================================================================
;; Read-Only Law Document Viewer
;; ============================================================================

(defvar leff-mod-law-view-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "n") #'leff-mod-law-view-next-match)
    (define-key map (kbd "p") #'leff-mod-law-view-prev-match)
    (define-key map (kbd "/") #'leff-mod-law-view-search)
    (define-key map (kbd "w") #'leff-mod-law-view-open-external)
    (define-key map (kbd "q") #'leff-mod-law-view-quit)
    map)
  "Keymap for `leff-mod-law-view-mode'.")

(define-derived-mode leff-mod-law-view-mode special-mode "LEFF-Law"
  "Major mode for reading local legal reference documents in LEFF.
\\{leff-mod-law-view-mode-map}"
  (setq-local truncate-lines nil)
  (setq-local word-wrap t)
  (setq-local enable-local-variables nil)
  (setq-local enable-local-eval nil))

(defun leff-mod-law--view-clear-overlays ()
  "Delete all match highlight overlays in the current viewer buffer."
  (dolist (ov leff-mod-law--view-overlays)
    (when (overlayp ov)
      (delete-overlay ov)))
  (setq leff-mod-law--view-overlays nil))

(defun leff-mod-law--view-update-header ()
  "Update `header-line-format' in the current law viewer buffer."
  (let* ((rel (if leff-mod-law--view-file
                  (leff-mod-law--relative-path leff-mod-law--view-file)
                (buffer-name)))
         (total (length leff-mod-law--view-overlays))
         (term leff-mod-law--view-term))
    (setq header-line-format
          (list
           (propertize " LEFF " 'face 'leff-ui-header-badge-face)
           " "
           (if (and term (not (string-empty-p term)) (> total 0))
               (leff-t 'law-view-header-matches
                       rel (1+ leff-mod-law--view-match-index) total term)
             (leff-t 'law-view-header-plain rel))))))

(defun leff-mod-law--view-focus-match (index)
  "Move point to match overlay at INDEX and recenter the window."
  (let ((total (length leff-mod-law--view-overlays)))
    (when (> total 0)
      (let* ((norm-idx (mod index total))
             (ov (nth norm-idx leff-mod-law--view-overlays)))
        (setq leff-mod-law--view-match-index norm-idx)
        (goto-char (overlay-start ov))
        (when (get-buffer-window (current-buffer))
          (recenter))
        (leff-mod-law--view-update-header)))))

(defun leff-mod-law--view-highlight-term (term &optional preferred-pos)
  "Highlight all case-insensitive occurrences of TERM in current buffer.
If PREFERRED-POS is non-nil, focuses the match closest to PREFERRED-POS."
  (leff-mod-law--view-clear-overlays)
  (setq leff-mod-law--view-term (and term (string-trim term)))
  (setq leff-mod-law--view-match-index 0)
  (when (and leff-mod-law--view-term
             (not (string-empty-p leff-mod-law--view-term)))
    (let ((case-fold-search t)
          (overlays nil)
          (target-idx 0)
          (idx 0))
      (save-excursion
        (goto-char (point-min))
        (while (search-forward leff-mod-law--view-term nil t)
          (let* ((beg (match-beginning 0))
                 (end (match-end 0))
                 (ov (make-overlay beg end)))
            (overlay-put ov 'face 'match)
            (overlay-put ov 'leff-law-match t)
            (when (and preferred-pos (= beg preferred-pos))
              (setq target-idx idx))
            (push ov overlays)
            (setq idx (1+ idx)))))
      (setq leff-mod-law--view-overlays (nreverse overlays))
      (if leff-mod-law--view-overlays
          (leff-mod-law--view-focus-match target-idx)
        (goto-char (or preferred-pos (point-min)))
        (leff-mod-law--view-update-header))))
  (unless leff-mod-law--view-overlays
    (leff-mod-law--view-update-header)))

(defun leff-mod-law-view-next-match ()
  "Jump to the next highlighted match in the law viewer buffer."
  (interactive)
  (cond
   ((or (null leff-mod-law--view-term)
        (string-empty-p leff-mod-law--view-term))
    (message "%s" (leff-t 'law-view-no-term)))
   ((null leff-mod-law--view-overlays)
    (message "%s" (leff-t 'law-view-no-matches leff-mod-law--view-term)))
   (t
    (let* ((total (length leff-mod-law--view-overlays))
           (next-idx (1+ leff-mod-law--view-match-index)))
      (when (>= next-idx total)
        (message "%s" (leff-t 'law-view-wrapped)))
      (leff-mod-law--view-focus-match next-idx)))))

(defun leff-mod-law-view-prev-match ()
  "Jump to the previous highlighted match in the law viewer buffer."
  (interactive)
  (cond
   ((or (null leff-mod-law--view-term)
        (string-empty-p leff-mod-law--view-term))
    (message "%s" (leff-t 'law-view-no-term)))
   ((null leff-mod-law--view-overlays)
    (message "%s" (leff-t 'law-view-no-matches leff-mod-law--view-term)))
   (t
    (let ((prev-idx (1- leff-mod-law--view-match-index)))
      (when (< prev-idx 0)
        (message "%s" (leff-t 'law-view-wrapped)))
      (leff-mod-law--view-focus-match prev-idx)))))

(defun leff-mod-law-view-search (term)
  "Search for TERM inside the currently viewed legal document."
  (interactive
   (list (read-string (leff-t 'law-view-search-prompt) leff-mod-law--view-term)))
  (leff-mod-law--view-highlight-term term)
  (when (and (not (string-empty-p (string-trim (or term ""))))
             (null leff-mod-law--view-overlays))
    (message "%s" (leff-t 'law-view-no-matches term))))

(defun leff-mod-law-view-open-external ()
  "Open the current search term in the default external search engine via EWW."
  (interactive)
  (leff-mod-law-open-external (or leff-mod-law--view-term leff-mod-law--query "") 0))

(defun leff-mod-law-view-quit ()
  "Close the law document viewer and return to `*LEFF*' if active."
  (interactive)
  (let ((viewer (current-buffer))
        (leff-buf (get-buffer leff-ui-buffer-name)))
    (when (buffer-live-p viewer)
      (kill-buffer viewer))
    (when (buffer-live-p leff-buf)
      (switch-to-buffer leff-buf)
      (when leff-ui-single-window-p
        (delete-other-windows)))))

(defun leff-mod-law--open-file-at (file &optional search-term pos)
  "Open FILE in a read-only viewer buffer, jumping to SEARCH-TERM or POS.
Returns the viewer buffer."
  (let* ((abs-file (expand-file-name file))
         (rel (leff-mod-law--relative-path abs-file))
         (buf-name (format "*LEFF Law: %s*" rel))
         (buf (get-buffer-create buf-name)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert-file-contents abs-file)
        (goto-char (point-min)))
      (leff-mod-law-view-mode)
      (setq leff-mod-law--view-file abs-file)
      (if (and search-term (not (string-empty-p (string-trim search-term))))
          (leff-mod-law--view-highlight-term search-term pos)
        (leff-mod-law--view-clear-overlays)
        (setq leff-mod-law--view-term nil)
        (goto-char (if (and pos (>= pos (point-min)) (<= pos (point-max)))
                       pos
                     (point-min)))
        (leff-mod-law--view-update-header)))
    (switch-to-buffer buf)
    (when leff-ui-single-window-p
      (delete-other-windows))
    (when (and leff-mod-law--view-overlays (get-buffer-window buf))
      (recenter))
    buf))

;; ============================================================================
;; Public Reference API (for `leff-mod-risk' and other modules)
;; ============================================================================

(defun leff-mod-law--filter-by-file-hint (files file-hint)
  "Filter FILES by case-insensitive substring match on FILE-HINT.
Exact basename matches are placed first.  When FILE-HINT is nil or
empty, returns FILES unchanged."
  (let ((hint (and (stringp file-hint) (string-trim file-hint))))
    (if (or (null hint) (string-empty-p hint))
        files
      (let ((case-fold-search t)
            (rx (regexp-quote hint))
            (exact nil)
            (partial nil))
        (dolist (f files)
          (let ((base (file-name-nondirectory f))
                (rel (leff-mod-law--relative-path f)))
            (cond
             ((string= (downcase base) (downcase hint))
              (push f exact))
             ((or (string-match-p rx base)
                  (string-match-p rx rel))
              (push f partial)))))
        (nconc (nreverse exact) (nreverse partial))))))

(defun leff-mod-law--render-not-found (file-hint search-term)
  "Render a fallback view in `*LEFF*' offering one-click EWW search."
  (let* ((hint-str (if (and (stringp file-hint)
                            (not (string-empty-p (string-trim file-hint))))
                       (string-trim file-hint)
                     (leff-t 'law-ref-not-found-any)))
         (term-str (string-trim (or search-term "")))
         (web-query (if (not (string-empty-p term-str))
                        term-str
                      (or file-hint "")))
         (primary-engine (car leff-law-search-engines))
         (bindings
          (let ((b (list (cons "b" #'leff-mod-law-open))))
            (when primary-engine
              (push (cons "e" (lambda ()
                                (interactive)
                                (leff-mod-law-open-external web-query 0)))
                    b))
            (let ((idx 0))
              (dolist (_eng leff-law-search-engines)
                (when (< idx 9)
                  (let ((engine-idx idx))
                    (push (cons (number-to-string (1+ engine-idx))
                                (lambda ()
                                  (interactive)
                                  (leff-mod-law-open-external web-query engine-idx)))
                          b)))
                (setq idx (1+ idx))))
            (nreverse b))))
    (leff-ui-render
     'law-not-found
     (leff-t 'law-ref-not-found-title)
     (lambda ()
       (leff-ui-section-header (leff-t 'law-ref-not-found-header))
       (insert leff-ui-indent (leff-t 'law-ref-not-found-file hint-str) "\n")
       (when (not (string-empty-p term-str))
         (insert leff-ui-indent (leff-t 'law-ref-not-found-term term-str) "\n"))
       (insert leff-ui-indent (leff-t 'law-ref-not-found-dir (leff-mod-law--root-dir)) "\n\n")
       (if primary-engine
           (progn
             (insert leff-ui-indent)
             (leff-ui-action-button
              "e"
              (leff-t 'law-ref-open-external (car primary-engine))
              (lambda () (leff-mod-law-open-external web-query 0))
              t)
             (insert "\n\n")
             (when (cdr leff-law-search-engines)
               (insert leff-ui-indent
                       (propertize (leff-t 'law-external-header) 'face 'bold)
                       "\n" leff-ui-indent)
               (let ((idx 0))
                 (dolist (eng leff-law-search-engines)
                   (let ((engine-idx idx)
                         (key (when (< idx 9) (number-to-string (1+ idx)))))
                     (leff-ui-action-button
                      key
                      (car eng)
                      (lambda () (leff-mod-law-open-external web-query engine-idx)))
                     (insert " "))
                   (setq idx (1+ idx))))
               (insert "\n\n")))
         (insert leff-ui-indent (leff-t 'law-no-engines) "\n\n"))
       (insert leff-ui-indent)
       (leff-ui-action-button "b" (leff-t 'law-back-btn) #'leff-mod-law-open)
       (insert "\n"))
     bindings)))

;;;###autoload
(defun leff-mod-law-open-reference (file-hint search-term)
  "Jump to SEARCH-TERM inside a local law file matching FILE-HINT.
Searches `leff-law-directory' for files whose name or relative path
matches FILE-HINT (or all files when FILE-HINT is nil or empty).  When a
local match is found, opens the file in read-only mode, moves point
directly to SEARCH-TERM, highlights the match, and returns t.

If no local match is found, displays a screen in `*LEFF*' with a
one-click button to query SEARCH-TERM in an external legal search engine
via `eww' (with `leff-sec-ensure-nsm'), and returns nil."
  (interactive
   (let* ((fh (read-string (leff-t 'law-ref-prompt-file)))
          (st (read-string (leff-t 'law-ref-prompt-term))))
     (list (if (string-empty-p (string-trim fh)) nil fh) st)))
  (leff-mod-law--ensure-dir)
  (let* ((all-files (leff-mod-law--collect-files
                     (leff-mod-law--list-subdirs)
                     leff-law-extensions))
         (candidates (leff-mod-law--filter-by-file-hint all-files file-hint))
         (term (string-trim (or search-term "")))
         (matched-hit nil))
    (cond
     ((and candidates (not (string-empty-p term)))
      (let ((rest candidates))
        (while (and rest (null matched-hit))
          (setq matched-hit (leff-mod-law--search-file (car rest) term))
          (setq rest (cdr rest))))
      (if matched-hit
          (progn
            (leff-mod-law--open-file-at (plist-get matched-hit :file)
                                        term
                                        (plist-get matched-hit :pos))
            t)
        (leff-mod-law--render-not-found file-hint term)
        nil))
     ((and candidates (string-empty-p term))
      (leff-mod-law--open-file-at (car candidates) nil (point-min))
      t)
     (t
      (leff-mod-law--render-not-found file-hint term)
      nil))))

;; ============================================================================
;; Interactive Section Commands & UI
;; ============================================================================

(defun leff-mod-law-prompt-search ()
  "Prompt for a law library search query via the minibuffer and display results."
  (interactive)
  (setq leff-mod-law--query
        (string-trim (read-string (leff-t 'law-search-prompt) leff-mod-law--query)))
  (leff-mod-law--sync-filters)
  (leff-mod-law--run-current-search)
  (leff-mod-law-open))

(defun leff-mod-law-clear-search ()
  "Clear the current search query and results, then refresh the Law Library."
  (interactive)
  (setq leff-mod-law--query ""
        leff-mod-law--results nil)
  (leff-mod-law-open))

(defun leff-mod-law-refresh ()
  "Rescan `leff-law-directory', rerun any active search, and redraw."
  (interactive)
  (leff-mod-law--ensure-dir)
  (leff-mod-law--sync-filters)
  (leff-mod-law--run-current-search)
  (leff-mod-law-open))

(defun leff-mod-law--toggle-dir (dir)
  "Toggle DIR in `leff-mod-law--selected-dirs', rerun search, and redraw."
  (if (member dir leff-mod-law--selected-dirs)
      (setq leff-mod-law--selected-dirs (delete dir leff-mod-law--selected-dirs))
    (push dir leff-mod-law--selected-dirs))
  (leff-mod-law--run-current-search)
  (leff-mod-law-open))

(defun leff-mod-law--toggle-type (ext)
  "Toggle extension EXT in `leff-mod-law--selected-types', rerun search, and redraw."
  (if (member ext leff-mod-law--selected-types)
      (setq leff-mod-law--selected-types (delete ext leff-mod-law--selected-types))
    (push ext leff-mod-law--selected-types))
  (leff-mod-law--run-current-search)
  (leff-mod-law-open))

(defun leff-mod-law--render-results ()
  "Insert search results or directory listing into the `*LEFF*' buffer."
  (let ((query (string-trim leff-mod-law--query)))
    (if (not (string-empty-p query))
        (if leff-mod-law--results
            (let ((idx 1))
              (insert leff-ui-indent
                      (propertize (leff-t 'law-results-header
                                          (length leff-mod-law--results)
                                          query)
                                  'face 'bold)
                      "\n\n")
              (dolist (hit leff-mod-law--results)
                (let* ((file (plist-get hit :file))
                       (pos (plist-get hit :pos))
                       (line (plist-get hit :line))
                       (count (plist-get hit :count))
                       (snippet (plist-get hit :snippet))
                       (rel (leff-mod-law--relative-path file)))
                  (insert (format "%s%d. " leff-ui-indent idx))
                  (leff-ui-action-button
                   nil rel
                   (lambda () (leff-mod-law--open-file-at file query pos)))
                  (insert " "
                          (propertize (format "(%s)"
                                              (leff-t 'law-match-count-line line count))
                                      'face 'shadow)
                          "\n"
                          leff-ui-indent "   " snippet "\n\n")
                  (setq idx (1+ idx)))))
          (insert leff-ui-indent (leff-t 'law-no-results) "\n\n")
          (when (car leff-law-search-engines)
            (insert leff-ui-indent)
            (leff-ui-action-button
             "e"
             (leff-t 'law-external-search-btn query (caar leff-law-search-engines))
             (lambda () (leff-mod-law-open-external query 0))
             t)
            (insert "\n\n")))
      ;; Browse mode when no query is entered.
      (let ((shown-any nil))
        (dolist (sub (leff-mod-law--list-subdirs))
          (when (member sub leff-mod-law--selected-dirs)
            (let* ((label (if (equal sub ".") (leff-t 'law-root-label) sub))
                   (files (leff-mod-law--list-files-in-subdir
                           sub leff-mod-law--selected-types)))
              (insert leff-ui-indent
                      (propertize (leff-t 'law-browse-folder label)
                                  'face 'leff-header-face)
                      "\n")
              (if files
                  (dolist (f files)
                    (setq shown-any t)
                    (let ((target f)
                          (rel (leff-mod-law--relative-path f)))
                      (insert leff-ui-indent "  ")
                      (leff-ui-action-button
                       nil rel
                       (lambda () (leff-mod-law--open-file-at target nil (point-min))))
                      (insert "\n")))
                (insert leff-ui-indent "  "
                        (propertize (leff-t 'law-folder-empty) 'face 'shadow)
                        "\n"))
              (insert "\n"))))
        (unless shown-any
          (insert leff-ui-indent
                  (propertize (leff-t 'law-library-empty-hint (leff-mod-law--root-dir))
                              'face 'shadow)
                  "\n\n"))))))

(defun leff-mod-law--render-external-bar ()
  "Insert external legal search engine buttons into `*LEFF*'."
  (insert leff-ui-indent
          (propertize (leff-t 'law-external-header) 'face 'bold)
          "\n" leff-ui-indent)
  (if leff-law-search-engines
      (let ((idx 0)
            (query leff-mod-law--query))
        (dolist (eng leff-law-search-engines)
          (let ((engine-idx idx)
                (key (when (< idx 9) (number-to-string (1+ idx)))))
            (leff-ui-action-button
             key (car eng)
             (lambda () (leff-mod-law-open-external query engine-idx)))
            (insert " "))
          (setq idx (1+ idx)))
        (insert "\n"))
    (insert (propertize (leff-t 'law-no-engines) 'face 'shadow) "\n")))

(defun leff-mod-law--render-help ()
  "Render context-sensitive help for the Law Library section."
  (leff-ui-section-header (leff-t 'law-help-title))
  (dolist (key '(law-help-body-1
                 law-help-body-2
                 law-help-body-3
                 law-help-body-4
                 law-help-body-5))
    (insert leff-ui-indent "- " (leff-t key) "\n")))

(leff-ui-register-help 'law #'leff-mod-law--render-help)
(leff-ui-register-help 'law-not-found #'leff-mod-law--render-help)

;;;###autoload
(defun leff-mod-law-open ()
  "Open the Law Library section in `*LEFF*'."
  (interactive)
  (leff-mod-law--ensure-dir)
  (leff-mod-law--sync-filters)
  (let* ((query (string-trim leff-mod-law--query))
         (bindings
          (let ((b (list (cons "/" #'leff-mod-law-prompt-search)
                         (cons "c" #'leff-mod-law-clear-search)
                         (cons "r" #'leff-mod-law-refresh))))
            (when (and (not (string-empty-p query))
                       (null leff-mod-law--results)
                       (car leff-law-search-engines))
              (push (cons "e" (lambda ()
                                (interactive)
                                (leff-mod-law-open-external query 0)))
                    b))
            (let ((idx 0))
              (dolist (_eng leff-law-search-engines)
                (when (< idx 9)
                  (let ((engine-idx idx))
                    (push (cons (number-to-string (1+ engine-idx))
                                (lambda ()
                                  (interactive)
                                  (leff-mod-law-open-external leff-mod-law--query
                                                              engine-idx)))
                          b)))
                (setq idx (1+ idx))))
            (nreverse b))))
    (leff-ui-render
     'law
     (leff-t 'law-title)
     (lambda ()
       ;; Search bar
       (insert leff-ui-indent)
       (leff-ui-action-button
        "/"
        (leff-t 'law-search-btn
                (if (string-empty-p query)
                    (leff-t 'law-search-placeholder)
                  query))
        #'leff-mod-law-prompt-search)
       (insert " ")
       (when (not (string-empty-p query))
         (leff-ui-action-button "c" (leff-t 'law-clear-btn) #'leff-mod-law-clear-search)
         (insert " "))
       (leff-ui-action-button "r" (leff-t 'law-refresh-btn) #'leff-mod-law-refresh)
       (insert "\n\n")

       ;; Folder filter toggles
       (insert leff-ui-indent (propertize (leff-t 'law-folders-label) 'face 'bold) " ")
       (dolist (sub (leff-mod-law--list-subdirs))
         (let* ((dir sub)
                (checked (and (member dir leff-mod-law--selected-dirs) t))
                (label (if (equal dir ".") (leff-t 'law-root-label) dir)))
           (leff-ui-action-button
            nil
            (format "%s %s" (if checked "[X]" "[ ]") label)
            (lambda () (leff-mod-law--toggle-dir dir))
            checked)
           (insert " ")))
       (insert "\n")

       ;; Extension filter toggles
       (insert leff-ui-indent (propertize (leff-t 'law-types-label) 'face 'bold) "   ")
       (dolist (ext leff-law-extensions)
         (let* ((e ext)
                (checked (and (member e leff-mod-law--selected-types) t)))
           (leff-ui-action-button
            nil
            (format "%s .%s" (if checked "[X]" "[ ]") e)
            (lambda () (leff-mod-law--toggle-type e))
            checked)
           (insert " ")))
       (insert "\n\n")
       (leff-ui-separator)
       (insert "\n")

       ;; Search results or directory listing
       (leff-mod-law--render-results)

       ;; External search engines
       (leff-ui-separator)
       (insert "\n")
       (leff-mod-law--render-external-bar))
     bindings)))

(provide 'leff-mod-law)

;;; leff-mod-law.el ends here
