;;; LEFF.el project main interface -*- lexical-binding: t; -*-


(require 'widget)
(require 'eww)


;; =========================================================================
;; Основные пути
;; =========================================================================

(defconst leff-root-directory
  (expand-file-name "~/leff/"))

(defconst leff-fl-directory
  (expand-file-name "~/leff/fl/"))

(defconst leff-mb-directory
  (expand-file-name "~/leff/mb/"))

(defconst leff-law-directory
  (expand-file-name "~/leff/law/"))

(defconst leff-main-buffer-name
  "*LEFF*")


;; =========================================================================
;; Состояние
;; =========================================================================

(defvar leff-current-page nil
  "Current LEFF page.")

(defvar leff-page-functions nil
  "Number-to-function routing table for LEFF.

The same number may intentionally point to the same function.
For example, numbers 3 and 4 are shared by personal users
and small businesses.")


;; =========================================================================
;; Каталоги
;; =========================================================================

(defun leff--ensure-directories ()
  "Create LEFF directories if they do not exist."
  (dolist (directory
           (list leff-root-directory
                 leff-fl-directory
                 leff-mb-directory
                 leff-law-directory))
    (unless (file-directory-p directory)
      (make-directory directory t))))


;; =========================================================================
;; Навигация
;; =========================================================================

(defun leff--install-key (key function)
  "Bind KEY to FUNCTION in the current LEFF buffer."
  (local-set-key (kbd key) function))


(defun leff--install-page-keys ()
  "Install common LEFF keyboard navigation."
  (use-local-map (copy-keymap widget-keymap))

  ;; Выход.
  (leff--install-key "q" #'quit-window)

  ;; Главное меню.
  (leff--install-key "m" #'leff-main-menu)

  ;; Настройки.
  (leff--install-key "s" #'leff-open-settings)

  ;; Помощь.
  (leff--install-key "h" #'leff-open-help))


(defun leff--install-number-keys (table)
  "Install numeric navigation from TABLE.

TABLE is an alist of the form:

  ((1 . FUNCTION)
   (2 . FUNCTION)
   ...)

Only one-digit numbers are used for direct keyboard navigation."
  (dolist (entry table)
    (let ((number (car entry))
          (function (cdr entry)))
      (when (and (integerp number)
                 (>= number 0)
                 (<= number 9))
        (local-set-key
         (kbd (number-to-string number))
         function)))))


;; =========================================================================
;; Общий рендеринг
;; =========================================================================

(defun leff--clear-buffer ()
  "Prepare current buffer for LEFF rendering."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (kill-all-local-variables)))


(defun leff--render (buffer-name renderer &optional number-keys)
  "Render LEFF page in BUFFER-NAME.

RENDERER is a function which inserts the page contents.

NUMBER-KEYS is an optional alist mapping digits to functions."
  (switch-to-buffer (get-buffer-create buffer-name))

  (leff--clear-buffer)

  (funcall renderer)

  (leff--install-page-keys)

  (when number-keys
    (leff--install-number-keys number-keys))

  (widget-setup)
  (goto-char (point-min)))


;; =========================================================================
;; Визуальные элементы
;; =========================================================================

(defun leff--header ()
  "Insert the main LEFF header."
  (insert
   "\n"
   "        ===================\n"
   "        ||    LEFF.el    ||\n"
   "        ===================\n"
   "\n"))


(defun leff--section-title (title)
  "Insert a main section TITLE."
  (insert
   "    "
   (propertize
    title
    'face '(:height 1.25 :weight bold))
   "\n\n"))


(defun leff--main-button (number label function)
  "Create a large main-menu button.

NUMBER is the navigation number.
LABEL is the displayed text.
FUNCTION is called when the button is activated."
  (insert "    [")
  (widget-create
   'push-button
   :notify (lambda (&rest _)
             (funcall function))
   :help-echo (format "Нажмите %d или выберите пункт" number)
   (format "%d. %s" number label))
  (insert "]\n\n"))


(defun leff--button (label function)
  "Create a normal LEFF button."
  (insert "    [")
  (widget-create
   'push-button
   :notify (lambda (&rest _)
             (funcall function))
   label)
  (insert "]\n\n"))


(defun leff--bottom-navigation ()
  "Insert bottom navigation.

These controls are intentionally visually secondary."
  (insert
   "\n"
   "------------------------------------------------\n\n")

  ;; Главное меню.
  ;; (insert "    ")
  (let ((start (point)))
    (widget-create
     'push-button
     :notify (lambda (&rest _)
               (leff-main-menu))
     "Главное меню [m]")
    (add-text-properties
     start (point)
     '(face (:weight normal :height 0.9))))

  ;; Настройки.
  (insert "    ")
  (let ((start (point)))
    (widget-create
     'push-button
     :notify (lambda (&rest _)
               (leff-open-settings))
     "Настройки [s]")
    (add-text-properties
     start (point)
     '(face (:weight normal :height 0.9))))

  ;; Помощь.
  (insert "    ")
  (let ((start (point)))
    (widget-create
     'push-button
     :notify (lambda (&rest _)
               (leff-open-help))
     "Помощь [h]")
    (add-text-properties
     start (point)
     '(face (:weight normal :height 0.9))))

  (insert "\n"))


(defun leff--open-eww (url)
  "Open URL inside Emacs using EWW."
  (eww url))


(defun leff--under-development (title)
  "Show development placeholder for TITLE."
  (leff--render
   (format "*LEFF — %s*" title)

   (lambda ()
     (leff--header)

     (insert
      (propertize
       title
       'face '(:height 1.5 :weight bold))
      "\n\n")

     (insert
      "Раздел находится в разработке.\n\n"
      "Интерфейс раздела уже предусмотрен архитектурой LEFF.el.\n"
      "Функциональность будет добавляться постепенно.\n")

     (leff--bottom-navigation))))


;; =========================================================================
;; Таблица маршрутизации
;; =========================================================================
;;
;; Номера здесь соответствуют номерам пользователя.
;;
;; 3 и 4 намеренно используются повторно:
;;
;;   3 = Законодательство
;;   4 = Поиск в Интернете
;;
;; Они ведут в одно и то же место независимо от категории пользователя.
;;
;; =========================================================================

(setq leff-page-functions
      '((1 . leff-open-personal-budget)
        (2 . leff-open-personal-risk)
        (3 . leff-open-personal-legislation)
        (4 . leff-open-internet)

        (5 . leff-open-business-accounting)
        (6 . leff-open-warehouse)
        (7 . leff-open-management)
        (8 . leff-open-business-risk)
        (9 . leff-open-tax)))


;; =========================================================================
;; Главное меню
;; =========================================================================

;;;###autoload
(defun leff-main-menu ()
  "Display the LEFF main menu."
  (interactive)

  (leff--ensure-directories)

  (leff--render
   leff-main-buffer-name

   (lambda ()

     (leff--header)

     ;; ---------------------------------------------------------------
     ;; Физическим лицам
     ;; ---------------------------------------------------------------

     (leff--section-title "\n  Физическим лицам")

     (leff--main-button
      1
      "Личный бюджет"
      #'leff-open-personal-budget)

     (leff--main-button
      2
      "Оценка рисков"
      #'leff-open-personal-risk)

     (leff--main-button
      3
      "Законодательство"
      #'leff-open-personal-legislation)

     (leff--main-button
      4
      "Поиск в Интернете"
      #'leff-open-internet)


     ;; ---------------------------------------------------------------
     ;; Малому бизнесу
     ;; ---------------------------------------------------------------

     (leff--section-title "\n  Малому бизнесу")

     (leff--main-button
      5
      "Бухгалтерский учёт"
      #'leff-open-business-accounting)

     (leff--main-button
      6
      "Складской учёт"
      #'leff-open-warehouse)

     (leff--main-button
      7
      "Управленческий учёт"
      #'leff-open-management)

     (leff--main-button
      8
      "Оценка рисков"
      #'leff-open-business-risk)

     ;; Общий пункт.
     (leff--main-button
      3
      "Законодательство"
      #'leff-open-personal-legislation)

     (leff--main-button
      9
      "Налоговый учёт"
      #'leff-open-tax)

     ;; Общий пункт.
     (leff--main-button
      4
      "Поиск в Интернете"
      #'leff-open-internet)


     ;; ---------------------------------------------------------------
     ;; Система
     ;; ---------------------------------------------------------------

     ;;(leff--section-title "Система")

     (leff--bottom-navigation))

   ;; Клавиатурные номера главного меню.
   ;;
   ;; 3 и 4 намеренно общие.
   '((1 . leff-open-personal-budget)
     (2 . leff-open-personal-risk)
     (3 . leff-open-personal-legislation)
     (4 . leff-open-internet)
     (5 . leff-open-business-accounting)
     (6 . leff-open-warehouse)
     (7 . leff-open-management)
     (8 . leff-open-business-risk)
     (9 . leff-open-tax))))


;; =========================================================================
;; 1. Личный бюджет
;; =========================================================================

(defun leff-open-personal-budget ()
  "Open personal budget."
  (interactive)

  (leff--render
   "*LEFF — Личный бюджет*"

   (lambda ()

     (leff--header)

     (leff--section-title "Личный бюджет")

     (leff--button
      "1. Запись операций"
      #'leff-personal-budget-operations)

     (leff--button
      "2. Анализ доходов и расходов"
      #'leff-personal-budget-analysis)

     (leff--button
      "3. Планирование"
      #'leff-personal-budget-planning)

     (leff--bottom-navigation))

   '((1 . leff-personal-budget-operations)
     (2 . leff-personal-budget-analysis)
     (3 . leff-personal-budget-planning))))


(defun leff-personal-budget-operations ()
  "Open personal budget operations."
  (interactive)

  (leff--render
   "*LEFF — Запись операций*"

   (lambda ()

     (leff--header)

     (leff--section-title "Запись операций")

     (insert
      "Здесь будет форма записи доходов и расходов.\n\n"
      "На следующем этапе здесь появятся:\n\n"
      "    • тип операции;\n"
      "    • категория;\n"
      "    • сумма;\n"
      "    • дата;\n"
      "    • комментарий;\n"
      "    • сохранение данных в ~/leff/fl/.\n")

     (leff--bottom-navigation))))


(defun leff-personal-budget-analysis ()
  "Open personal budget analysis."
  (interactive)

  (leff--render
   "*LEFF — Анализ доходов и расходов*"

   (lambda ()

     (leff--header)

     (leff--section-title "Анализ доходов и расходов")

     (insert
      "Здесь будет анализ операций.\n\n"
      "Предполагаемые режимы анализа:\n\n"
      "    • день;\n"
      "    • неделя;\n"
      "    • месяц;\n"
      "    • год.\n")

     (leff--bottom-navigation))))


(defun leff-personal-budget-planning ()
  "Open personal budget planning."
  (interactive)

  (leff--render
   "*LEFF — Планирование*"

   (lambda ()

     (leff--header)

     (leff--section-title "Планирование")

     (insert
      "Здесь будет планирование личных доходов и расходов.\n")

     (leff--bottom-navigation))))


;; =========================================================================
;; 2. Оценка рисков — физические лица
;; =========================================================================

(defun leff-open-personal-risk ()
  "Open personal risk assessment."
  (interactive)

  (leff--render
   "*LEFF — Оценка рисков*"

   (lambda ()

     (leff--header)

     (leff--section-title "Оценка рисков")

     (leff--button
      "1. Личный бюджет пока что не вёлся"
      #'leff-personal-risk-no-budget)

     (leff--button
      "2. Графики"
      #'leff-personal-risk-charts)

     (leff--button
      "3. Наиболее рискованные операции"
      #'leff-personal-risk-operations)

     (leff--button
      "4. Текстовая оценка"
      #'leff-personal-risk-text)

     (leff--bottom-navigation))

   '((1 . leff-personal-risk-no-budget)
     (2 . leff-personal-risk-charts)
     (3 . leff-personal-risk-operations)
     (4 . leff-personal-risk-text))))


(defun leff-personal-risk-no-budget ()
  "Show warning when personal budget has not been maintained."
  (interactive)

  (leff--render
   "*LEFF — Оценка рисков*"

   (lambda ()

     (leff--header)

     (leff--section-title "Личный бюджет пока что не вёлся")

     (insert
      "Для полноценной оценки личных финансовых рисков\n"
      "необходимо сначала внести операции в личный бюджет.\n\n"
      "После накопления данных здесь появятся расчёты,\n"
      "графики и текстовая оценка рисков.\n")

     (leff--bottom-navigation))))


(defun leff-personal-risk-charts ()
  "Show personal risk charts placeholder."
  (interactive)

  (leff--render
   "*LEFF — Графики рисков*"

   (lambda ()

     (leff--header)

     (leff--section-title "Графики")

     (insert
      "Здесь будут графики финансовых рисков.\n")

     (leff--bottom-navigation))))


(defun leff-personal-risk-operations ()
  "Show riskiest personal operations."
  (interactive)

  (leff--render
   "*LEFF — Рискованные операции*"

   (lambda ()

     (leff--header)

     (leff--section-title "Наиболее рискованные операции")

     (insert
      "Здесь будет список операций с наибольшим уровнем риска.\n")

     (leff--bottom-navigation))))


(defun leff-personal-risk-text ()
  "Show textual personal risk assessment."
  (interactive)

  (leff--render
   "*LEFF — Текстовая оценка*"

   (lambda ()

     (leff--header)

     (leff--section-title "Текстовая оценка")

     (insert
      "Здесь будет автоматически формироваться\n"
      "краткая текстовая оценка финансовых рисков.\n\n"
      "Планируемый объём — 3–4 абзаца.\n")

     (leff--bottom-navigation))))


;; =========================================================================
;; 3. Законодательство
;; =========================================================================

(defun leff-open-personal-legislation ()
  "Open legislation search."
  (interactive)

  (leff-open-legislation))


(defun leff-open-legislation ()
  "Open common legislation search."
  (interactive)

  (leff--render
   "*LEFF — Законодательство*"

   (lambda ()

     (leff--header)

     (leff--section-title "Законодательство")

     (insert
      "Поиск по законодательным материалам\n"
      "будет выполняться в каталоге:\n\n"
      "    ~/leff/law/\n\n"
      "В дальнейшем здесь появятся:\n\n"
      "    • строка поиска;\n"
      "    • выбор конкретной подпапки;\n"
      "    • регистронезависимый поиск;\n"
      "    • список найденных файлов;\n"
      "    • контекст найденного фрагмента;\n\n")

     (leff--button
      "КонсультантПлюс"
      (lambda ()
        (leff--open-eww
         "https://consultant.ru")))

     (leff--bottom-navigation))))


;; =========================================================================
;; 4. Поиск в Интернете
;; =========================================================================

(defun leff-open-internet ()
  "Open DuckDuckGo Lite inside Emacs."
  (interactive)

  (leff--open-eww
   "https://lite.duckduckgo.com/lite/"))


;; =========================================================================
;; 5. Бухгалтерский учёт
;; =========================================================================

(defun leff-open-business-accounting ()
  "Open business accounting."
  (interactive)

  (leff--under-development
   "Бухгалтерский учёт"))


;; =========================================================================
;; 6. Складской учёт
;; =========================================================================

(defun leff-open-warehouse ()
  "Open warehouse accounting."
  (interactive)

  (leff--under-development
   "Складской учёт"))


;; =========================================================================
;; 7. Управленческий учёт
;; =========================================================================

(defun leff-open-management ()
  "Open management accounting."
  (interactive)

  (leff--under-development
   "Управленческий учёт"))


;; =========================================================================
;; 8. Оценка рисков — малый бизнес
;; =========================================================================

(defun leff-open-business-risk ()
  "Open business risk assessment."
  (interactive)

  (leff--render
   "*LEFF — Оценка рисков*"

   (lambda ()

     (leff--header)

     (leff--section-title "Оценка рисков")

     (leff--button
      "1. Проверка контрагентов"
      #'leff-business-counterparty)

     (leff--button
      "2. Популярные риски"
      #'leff-business-popular-risks)

     (leff--bottom-navigation))

   '((1 . leff-business-counterparty)
     (2 . leff-business-popular-risks))))


(defun leff-business-counterparty ()
  "Open counterparty checking."
  (interactive)

  (leff--render
   "*LEFF — Проверка контрагентов*"

   (lambda ()

     (leff--header)

     (leff--section-title "Проверка контрагентов")

     (insert
      "Проверка контрагентов будет выполняться\n"
      "с использованием внешнего ресурса.\n\n")

     (leff--button
      "Открыть list-org.com"
      (lambda ()
        (leff--open-eww
         "https://list-org.com")))

     (leff--bottom-navigation))))


(defun leff-business-popular-risks ()
  "Show popular business risks."
  (interactive)

  (leff--render
   "*LEFF — Популярные риски*"

   (lambda ()

     (leff--header)

     (leff--section-title "Популярные риски")

     (insert
      "Здесь будет список наиболее распространённых\n"
      "рисков малого бизнеса.\n")

     (leff--bottom-navigation))))


;; =========================================================================
;; 9. Налоговый учёт
;; =========================================================================

(defun leff-open-tax ()
  "Open tax accounting."
  (interactive)

  (leff--render
   "*LEFF — Налоговый учёт*"

   (lambda ()

     (leff--header)

     (leff--section-title "Налоговый учёт")

     (leff--button
      "1. Расчёт налога"
      #'leff-tax-calculation)

     (leff--button
      "2. Налоговый календарь"
      #'leff-tax-calendar)

     (leff--bottom-navigation))

   '((1 . leff-tax-calculation)
     (2 . leff-tax-calendar))))


(defun leff-tax-calculation ()
  "Open tax calculation."
  (interactive)

  (leff--under-development
   "Расчёт налога"))


(defun leff-tax-calendar ()
  "Open tax calendar."
  (interactive)

  (leff--under-development
   "Налоговый календарь"))


;; =========================================================================
;; Настройки
;; =========================================================================

(defun leff-open-settings ()
  "Open LEFF settings."
  (interactive)

  (leff--render
   "*LEFF — Настройки*"

   (lambda ()

     (leff--header)

     (leff--section-title "Настройки")

     (insert
      "Настройки проекта будут добавляться постепенно.\n\n"
      "В будущем здесь можно разместить:\n\n"
      "    • язык интерфейса;\n"
      "    • категории личного бюджета;\n"
      "    • настройки организаций;\n"
      "    • план счетов;\n"
      "    • поля складского учёта;\n"
      "    • показатели управленческого учёта;\n"
      "    • параметры законодательства.\n")

     (leff--bottom-navigation))))


;; =========================================================================
;; Помощь / FAQ
;; =========================================================================

(defun leff-open-help ()
  "Open LEFF help and FAQ."
  (interactive)

  (leff--render
   "*LEFF — Помощь*"

   (lambda ()

     (leff--header)

     (leff--section-title "Помощь")

     (insert
      "Краткое руководство\n"
      "====================\n\n"

      "Tab / Shift+Tab\n"
      "    Перемещение между интерактивными элементами.\n\n"

      "Enter (RET)\n"
      "    Нажатие выбранной кнопки.\n\n"

      "Цифры\n"
      "    Быстрый переход к соответствующему разделу.\n\n"

      "s\n"
      "    Настройки.\n\n"

      "h\n"
      "    Помощь.\n\n"

      "m\n"
      "    Главное меню.\n\n"

      "q\n"
      "    Закрыть текущее окно.\n\n"

      "FAQ\n"
      "===\n\n"

      "В: Где хранятся данные LEFF?\n"
      "О: В каталоге ~/leff/ и его подпапках.\n\n"

      "В: Где находятся материалы законодательства?\n"
      "О: В каталоге ~/leff/law/.\n\n"

      "В: Как открыть Интернет?\n"
      "О: Через пункт «Поиск в Интернете». Страница открывается\n"
      "   внутри Emacs с помощью EWW.\n\n"

      "В: Что означает пункт «раздел находится в разработке»?\n"
      "О: Интерфейс раздела уже существует, но его функциональная\n"
      "   часть ещё не реализована.\n\n"

      "В: Можно ли разрабатывать разделы независимо?\n"
      "О: Да. LEFF рассчитан на разделение функциональности\n"
      "   по отдельным Emacs Lisp-модулям.\n\n"

      "В: Какие клавиши используются для навигации?\n"
      "О: Цифры открывают разделы, m возвращает в главное меню,\n"
      "   s открывает настройки, h — помощь, q закрывает окно.\n")

     (leff--bottom-navigation))))


;; =========================================================================
;; Запуск
;; =========================================================================

(leff--ensure-directories)

(provide 'leff)

(leff-main-menu)

;;; leff.el ends here
