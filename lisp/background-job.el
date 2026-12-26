;;; background-job.el --- Run work on a copy of a buffer's text  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;; This file is part of GNU Emacs.

;; GNU Emacs is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; GNU Emacs is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with GNU Emacs.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Fork-local; see docs/background-threads.md.
;;
;; `background-job-start' copies the text of a buffer and calls a
;; function on the copy in a background thread, which gives way whenever
;; the main thread has something to do.  The main thread then passes the
;; result to a callback, but only if the buffer has not changed:
;;
;;   (background-job-start
;;    #'my-find-problems                 ; runs in a copy of the text
;;    :then #'my-show-problems           ; runs in the original buffer
;;    :key 'my-linter)                   ; replaces an unfinished run
;;
;; The function must depend only on the copy and on the data it closes
;; over, and must return plain data such as positions and strings, not
;; markers or overlays.  Only the callbacks may change live buffers.  A
;; job written like this could also run in another process.
;;
;; A job that draws a whole buffer can instead be given a hidden buffer
;; of its own with `:work-buffer'.  Its callback then takes over the
;; contents, for example with `buffer-swap-text'.

;;; Code:

(require 'cl-lib)

(declare-function make-thread "thread.c"
                  (function &optional name buffer-disposition))
(declare-function thread-signal "thread.c" (thread error-symbol data))
(declare-function thread-live-p "thread.c" (thread))
(declare-function thread-set-preemptible "thread_yield.c" (thread flag))
(declare-function thread--wake-main "thread_yield.c" ())
(defvar inhibit-thread-preemption)

(define-error 'background-job-cancelled "Background job cancelled")

(cl-defstruct (background-job (:constructor background-job--make)
                              (:copier nil))
  "A job started by `background-job-start'."
  (status 'running :documentation "\
One of `running', `done', `stale', `failed' and `cancelled'.")
  (key nil :read-only t)
  (buffer nil :read-only t)
  (tick nil :read-only t)
  (then nil :read-only t)
  (stale nil :read-only t)
  (error nil :read-only t)
  (work-buffer nil :read-only t)
  (thread nil))

(defvar background-job--running nil
  "Unfinished jobs.  Only the main thread changes this.")

(defvar background-job--finished nil
  "Outcomes for the main thread, latest first.
Each element is (JOB KIND VALUE), where KIND is `value', `error' or
`cancelled'.")

(defun background-job--finish (job kind value)
  "In a background thread, hand the outcome of JOB to the main thread."
  (let ((inhibit-thread-preemption t))
    (push (list job kind value) background-job--finished)
    (run-at-time 0 nil #'background-job--deliver-all)
    (thread--wake-main)))

(defun background-job--deliver-all ()
  "Deliver every outcome that background threads have handed over."
  (let ((finished (nreverse background-job--finished)))
    (setq background-job--finished nil)
    (dolist (outcome finished)
      (with-demoted-errors "Background job callback: %S"
        (unwind-protect
            (apply #'background-job--deliver outcome)
          (background-job--kill-work-buffer (car outcome)))))))

(defun background-job--kill-work-buffer (job)
  "Kill the work buffer of JOB, if any, without running its hooks."
  (let ((buffer (background-job-work-buffer job)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let (kill-buffer-hook kill-buffer-query-functions)
          (kill-buffer))))))

(defun background-job--deliver (job kind value)
  "Pass the outcome of JOB, a VALUE of KIND, to the right callback."
  (setq background-job--running (delq job background-job--running))
  (when (eq (background-job-status job) 'running)
    (let* ((buffer (background-job-buffer job))
           (live (buffer-live-p buffer))
           (status (cond ((eq kind 'error) 'failed)
                         ((and live
                               (or (background-job-work-buffer job)
                                   (eql (buffer-chars-modified-tick buffer)
                                        (background-job-tick job))))
                          'done)
                         (t 'stale)))
           (callback (pcase status
                       ('done (background-job-then job))
                       ('stale (background-job-stale job))
                       ('failed (background-job-error job)))))
      (setf (background-job-status job) status)
      (cond
       ((not live))
       (callback
        (with-current-buffer buffer
          (if (eq status 'stale) (funcall callback) (funcall callback value))))
       ((eq status 'failed)
        (message "Background job failed: %s"
                 (error-message-string value)))))))

;;;###autoload
(cl-defun background-job-start (function &key then stale error key
                                         beg end name work-buffer)
  "Call FUNCTION in a background thread, on a copy of the buffer's text.
FUNCTION takes no arguments.  It runs in a temporary buffer in
Fundamental mode that holds the text between BEG and END, by default the
accessible portion, without text properties.  Position 1 there
corresponds to BEG.

When FUNCTION returns, the main thread calls one of these functions in
the original buffer, unless that has been killed:

THEN, with the value, if the text of the buffer has not changed.
STALE, without arguments, if it has.  The value is discarded.
ERROR, with an error object, if FUNCTION signaled an error.  By default,
  show a message.

If KEY is non-nil, first cancel any unfinished job with an `equal' KEY
in the same buffer.  NAME names the thread.

If WORK-BUFFER is non-nil, FUNCTION runs in that buffer instead of a copy
of the text, and BEG, END and STALE have no effect: THEN is called even
if the original buffer has changed.  THEN may take over the contents of
WORK-BUFFER, which is killed afterwards, also if the job fails or is
cancelled.  Nothing else may use WORK-BUFFER meanwhile.

Return a `background-job' object.  Call this in the main thread."
  (unless (fboundp 'thread-set-preemptible)
    (error "This Emacs has no preemptible threads"))
  (unless (eq (current-thread) main-thread)
    (error "Background jobs must be started in the main thread"))
  ;; Set up the wakeup that `background-job--finish' relies on.
  (thread--wake-main)
  (when key
    (dolist (job background-job--running)
      (when (and (eq (background-job-buffer job) (current-buffer))
                 (equal (background-job-key job) key))
        (background-job-cancel job))))
  (let* ((text (unless work-buffer
                 (buffer-substring-no-properties (or beg (point-min))
                                                 (or end (point-max)))))
         (multibyte enable-multibyte-characters)
         (job (background-job--make
               :key key :buffer (current-buffer)
               :tick (buffer-chars-modified-tick)
               :then then :stale stale :error error
               :work-buffer work-buffer))
         (thread
          ;; The thread must not start in the user's buffer, which would
          ;; get it an error when that buffer is killed.
          (with-current-buffer (get-buffer-create " *background-job*" t)
            (make-thread
             (lambda ()
               (condition-case err
                   (background-job--finish
                    job 'value
                    (if work-buffer
                        (with-current-buffer work-buffer (funcall function))
                      (with-temp-buffer
                        (set-buffer-multibyte multibyte)
                        (insert text)
                        (goto-char (point-min))
                        (funcall function))))
                 (background-job-cancelled
                  ;; Let the main thread clean up.
                  (when work-buffer
                    (background-job--finish job 'cancelled nil)))
                 ((error quit) (background-job--finish job 'error err))))
             (or name "background-job") 'silently))))
    (thread-set-preemptible thread t)
    (setf (background-job-thread job) thread)
    (push job background-job--running)
    job))

(defun background-job-cancel (job)
  "Cancel JOB, so that none of its callbacks runs.
Do nothing if it has finished already."
  (when (eq (background-job-status job) 'running)
    (setf (background-job-status job) 'cancelled)
    (setq background-job--running (delq job background-job--running))
    (let ((thread (background-job-thread job)))
      (when (thread-live-p thread)
        (thread-signal thread 'background-job-cancelled nil)))))

(provide 'background-job)

;;; background-job.el ends here
