;;; leff-bus.el --- Internal publish/subscribe event bus for LEFF -*- lexical-binding: t; -*-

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

;; Internal publish/subscribe event bus for LEFF.
;;
;; Application modules communicate exclusively through this bus so they do
;; not need direct compile-time or runtime dependencies on one another.
;;
;; Subscribers are stored per event symbol in `leff-bus--subscribers' as
;; lists of `(PRIORITY . FN)' pairs sorted in ascending numeric priority
;; order (lower integer values run first; default priority is 0).  Within
;; the same priority level, subscribers run in registration order.
;;
;; Standard event registry (`leff-bus-standard-events'):
;;
;;   :tx-added         - A new financial transaction was added.
;;                       Payload: (TX)
;;   :tx-updated       - An existing transaction was modified or deleted.
;;                       Payload: (TX &optional OLD-TX)
;;   :asset-changed    - An inventory item or asset changed state.
;;                       Payload: (ASSET &optional ACTION)
;;   :report-updated   - An analytical or financial report was recalculated.
;;                       Payload: (REPORT-ID &optional SUMMARY)
;;   :calendar-updated - Calendar entries, tasks, or workdays changed.
;;                       Payload: (&optional INFO)
;;   :feeds-updated    - External data feeds (rates, quotes, news) updated.
;;                       Payload: (&optional INFO)
;;   :settings-changed - Application or profile settings changed.
;;                       Payload: (KEY NEW-VALUE &optional OLD-VALUE)
;;   :vault-locked     - Encrypted vault was locked and secrets were wiped.
;;                       Payload: (&optional REASON)

;;; Code:

(require 'cl-lib)
(require 'leff-i18n)

;;; Localization

(leff-i18n-register-dict
 'en
 '((bus-invalid-event . "LEFF bus: invalid event symbol: %S")
   (bus-invalid-handler . "LEFF bus: subscriber must be a function: %S")
   (bus-invalid-priority . "LEFF bus: priority must be an integer: %S")
   (bus-handler-error . "LEFF bus: error in subscriber %S for event %S: %s")
   (bus-max-depth-exceeded
    . "LEFF bus: maximum publish depth (%d) exceeded for event %S")))

(leff-i18n-register-dict
 'ru
 '((bus-invalid-event . "Шина LEFF: недопустимый символ события: %S")
   (bus-invalid-handler . "Шина LEFF: подписчик должен быть функцией: %S")
   (bus-invalid-priority . "Шина LEFF: приоритет должен быть целым числом: %S")
   (bus-handler-error
    . "Шина LEFF: ошибка в обработчике %S для события %S: %s")
   (bus-max-depth-exceeded
    . "Шина LEFF: превышена максимальная глубина публикации (%d) для события %S")))

;;; Customization

(defgroup leff-bus nil
  "Internal publish/subscribe event bus for LEFF."
  :group 'leff
  :prefix "leff-bus-")

(defcustom leff-bus-default-priority 0
  "Default integer priority assigned to event subscribers.
Lower numeric values execute earlier; negative values run before
default subscribers and positive values run after."
  :type 'integer
  :group 'leff-bus)

(defcustom leff-bus-max-errors 200
  "Maximum number of error entries retained in `leff-bus--errors'.
When nil, all error records are retained without truncation."
  :type '(choice (integer :tag "Max entries")
                 (const :tag "Unlimited" nil))
  :group 'leff-bus)

(defcustom leff-bus-max-depth 16
  "Maximum allowed nesting depth for re-entrant `leff-bus-publish' calls.
Prevents infinite event cascades when subscribers publish further events."
  :type 'integer
  :group 'leff-bus)

(defcustom leff-bus-log-errors t
  "When non-nil, emit a message when a subscriber signals an error.
Errors are always recorded in `leff-bus--errors' regardless of this option."
  :type 'boolean
  :group 'leff-bus)

;;; Standard Event Registry

(defconst leff-bus-standard-events
  '((:tx-added
     :description "A new financial transaction has been added to the journal."
     :payload "(TX) where TX is the transaction plist.")
    (:tx-updated
     :description "An existing financial transaction has been modified or deleted."
     :payload "(TX &optional OLD-TX) where TX is the updated plist (or nil if deleted).")
    (:asset-changed
     :description "An inventory item or asset was created, modified, or removed."
     :payload "(ASSET &optional ACTION) where ACTION is a symbol such as created, updated, or removed.")
    (:report-updated
     :description "A financial or analytical report has been recalculated."
     :payload "(REPORT-ID &optional SUMMARY) where REPORT-ID is a symbol and SUMMARY is a plist.")
    (:calendar-updated
     :description "Calendar events, deadlines, or workday tables have been updated."
     :payload "(&optional INFO) where INFO is a plist describing affected dates or sources.")
    (:feeds-updated
     :description "External data feeds such as exchange rates or news have been refreshed."
     :payload "(&optional INFO) where INFO is a plist with source and update metadata.")
    (:settings-changed
     :description "A user or profile configuration setting has changed."
     :payload "(KEY NEW-VALUE &optional OLD-VALUE).")
    (:vault-locked
     :description "The encrypted vault has been locked and secrets wiped from memory."
     :payload "(&optional REASON) where REASON is a symbol such as manual, timeout, or shutdown."))
  "Registry of standard LEFF event bus symbols and their payload contracts.
Each element has the form `(EVENT :description STRING :payload STRING)'.")

;;; Internal State

(defvar leff-bus--subscribers (make-hash-table :test 'eq)
  "Hash table mapping event symbols to priority-sorted lists of `(PRIORITY . FN)'.")

(defvar leff-bus--errors nil
  "Log of subscriber errors captured during `leff-bus-publish', newest first.
Each entry is a plist with keys `:time', `:event', `:fn', `:error',
and `:message'.")

(defvar leff-bus--publish-depth 0
  "Current dynamic nesting depth of active `leff-bus-publish' calls.")

;;; Internal Helpers

(defun leff-bus--validate-event (event)
  "Signal an error unless EVENT is a valid event symbol."
  (unless (and (symbolp event) (not (memq event '(nil t))))
    (error "%s" (leff-t 'bus-invalid-event event))))

(defun leff-bus--validate-handler (fn)
  "Signal an error unless FN is a callable function."
  (unless (functionp fn)
    (error "%s" (leff-t 'bus-invalid-handler fn))))

(defun leff-bus--validate-priority (priority)
  "Signal an error unless PRIORITY is an integer."
  (unless (integerp priority)
    (error "%s" (leff-t 'bus-invalid-priority priority))))

(defun leff-bus--insert-subscriber (entries fn priority)
  "Return a new list inserting `(PRIORITY . FN)' into ENTRIES in sorted order.
Any previous entry for FN (compared with `equal') is removed first so
duplicates never occur.  Entries with equal priority preserve their
existing registration order."
  (let ((filtered (cl-remove-if (lambda (pair) (equal (cdr pair) fn)) entries))
        (new-pair (cons priority fn))
        (result nil)
        (inserted nil))
    (dolist (pair filtered)
      (when (and (not inserted) (< priority (car pair)))
        (push new-pair result)
        (setq inserted t))
      (push pair result))
    (unless inserted
      (push new-pair result))
    (nreverse result)))

(defun leff-bus--record-error (event fn err formatted-message)
  "Append an error record for EVENT and FN to `leff-bus--errors'.
ERR is the raw error object captured by `condition-case', and
FORMATTED-MESSAGE is the localized diagnostic string."
  (let ((record (list :time (current-time)
                      :event event
                      :fn fn
                      :error err
                      :message formatted-message)))
    (push record leff-bus--errors)
    (when (and (integerp leff-bus-max-errors)
               (> leff-bus-max-errors 0)
               (> (length leff-bus--errors) leff-bus-max-errors))
      (setcdr (nthcdr (1- leff-bus-max-errors) leff-bus--errors) nil))
    (when leff-bus-log-errors
      (message "%s" formatted-message))
    record))

;;; Public API

(defun leff-bus-subscribe (event fn &optional priority)
  "Subscribe function FN to EVENT with optional integer PRIORITY.
Lower numeric PRIORITY values run earlier; when PRIORITY is omitted or
nil, `leff-bus-default-priority' (0 by default) is used.

Duplicate subscriptions of the same FN to EVENT are prevented:
- If FN is already subscribed with the same PRIORITY, its existing
  position is kept unchanged.
- If FN is already subscribed with a different PRIORITY, its priority
  is updated and it is repositioned accordingly.

Returns the `(PRIORITY . FN)' registration pair."
  (leff-bus--validate-event event)
  (leff-bus--validate-handler fn)
  (let ((prio (if (null priority) leff-bus-default-priority priority)))
    (leff-bus--validate-priority prio)
    (let* ((entries (gethash event leff-bus--subscribers))
           (existing (cl-find fn entries :key #'cdr :test #'equal)))
      (if (and existing (= (car existing) prio))
          existing
        (let ((updated (leff-bus--insert-subscriber entries fn prio)))
          (puthash event updated leff-bus--subscribers)
          (cons prio fn))))))

(defun leff-bus-subscribe-once (event fn &optional priority)
  "Subscribe FN to EVENT so that it executes at most once.
Optional PRIORITY has the same meaning as in `leff-bus-subscribe'.
The wrapper unsubscribes itself immediately before invoking FN.
Returns the internal wrapper function, which may be passed to
`leff-bus-unsubscribe' to cancel before the event fires."
  (leff-bus--validate-event event)
  (leff-bus--validate-handler fn)
  (let (wrapper)
    (setq wrapper
          (lambda (&rest payload)
            (leff-bus-unsubscribe event wrapper)
            (apply fn payload)))
    (leff-bus-subscribe event wrapper priority)
    wrapper))

(defun leff-bus-unsubscribe (event fn)
  "Remove function FN from the subscribers of EVENT.
Returns non-nil if FN was subscribed and removed, or nil otherwise."
  (leff-bus--validate-event event)
  (let ((entries (gethash event leff-bus--subscribers))
        (found nil)
        (remaining nil))
    (dolist (pair entries)
      (if (equal (cdr pair) fn)
          (setq found t)
        (push pair remaining)))
    (when found
      (if remaining
          (puthash event (nreverse remaining) leff-bus--subscribers)
        (remhash event leff-bus--subscribers)))
    found))

(defun leff-bus-unsubscribe-all (event)
  "Remove all subscribers registered for EVENT.
Returns the number of subscribers that were removed."
  (leff-bus--validate-event event)
  (let ((count (length (gethash event leff-bus--subscribers))))
    (remhash event leff-bus--subscribers)
    count))

(defun leff-bus-publish (event &rest payload)
  "Publish EVENT with PAYLOAD arguments to all registered subscribers.
Subscribers are invoked sequentially in ascending priority order on a
snapshot of the current subscriber list, so handlers may safely
subscribe or unsubscribe during dispatch.

Each handler runs inside `condition-case'; errors do not abort delivery
to subsequent subscribers and are recorded in `leff-bus--errors'.
Returns the number of subscribers that completed without error."
  (leff-bus--validate-event event)
  (if (>= leff-bus--publish-depth leff-bus-max-depth)
      (progn
        (leff-bus--record-error
         event nil
         (list 'leff-bus-max-depth leff-bus-max-depth)
         (leff-t 'bus-max-depth-exceeded leff-bus-max-depth event))
        0)
    (let ((snapshot (copy-sequence (gethash event leff-bus--subscribers)))
          (success-count 0)
          (leff-bus--publish-depth (1+ leff-bus--publish-depth)))
      (dolist (entry snapshot)
        (let ((fn (cdr entry)))
          (condition-case err
              (progn
                (apply fn payload)
                (setq success-count (1+ success-count)))
            (error
             (leff-bus--record-error
              event fn err
              (leff-t 'bus-handler-error fn event
                      (error-message-string err)))))))
      success-count)))

(defun leff-bus-subscribers (event)
  "Return a shallow copy of the `(PRIORITY . FN)' subscriber list for EVENT."
  (leff-bus--validate-event event)
  (copy-sequence (gethash event leff-bus--subscribers)))

(defun leff-bus-has-subscribers-p (event)
  "Return non-nil if EVENT currently has at least one subscriber."
  (leff-bus--validate-event event)
  (not (null (gethash event leff-bus--subscribers))))

(defun leff-bus-list-events ()
  "Return a list of event symbols that currently have subscribers."
  (let ((events nil))
    (maphash (lambda (event entries)
               (when entries
                 (push event events)))
             leff-bus--subscribers)
    events))

(defun leff-bus-standard-event-p (event)
  "Return non-nil if EVENT is listed in `leff-bus-standard-events'."
  (not (null (assq event leff-bus-standard-events))))

(defun leff-bus-errors ()
  "Return a shallow copy of the error log `leff-bus--errors', newest first."
  (copy-sequence leff-bus--errors))

(defun leff-bus-clear-errors ()
  "Clear all recorded error entries from `leff-bus--errors'."
  (setq leff-bus--errors nil))

(defun leff-bus-reset ()
  "Reset the LEFF event bus to an empty initial state.
Clears `leff-bus--subscribers', `leff-bus--errors', and the publish
recursion depth counter.  Intended for ERT test suites and clean restarts."
  (if (hash-table-p leff-bus--subscribers)
      (clrhash leff-bus--subscribers)
    (setq leff-bus--subscribers (make-hash-table :test 'eq)))
  (setq leff-bus--errors nil
        leff-bus--publish-depth 0)
  nil)

(defmacro leff-bus-with-temp-bus (&rest body)
  "Execute BODY with an isolated, empty event bus state.
Restores the previous subscribers and error log upon exit.  Useful in
ERT tests to avoid interfering with global subscriptions."
  (declare (indent 0) (debug t))
  `(let ((leff-bus--subscribers (make-hash-table :test 'eq))
         (leff-bus--errors nil)
         (leff-bus--publish-depth 0))
     ,@body))

(provide 'leff-bus)

;;; leff-bus.el ends here
