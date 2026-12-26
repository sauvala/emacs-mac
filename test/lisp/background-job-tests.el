;;; background-job-tests.el --- tests for background-job.el  -*- lexical-binding: t; -*-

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

;;; Code:

(require 'ert)
(require 'background-job)

(defun background-job-tests--wait (job &optional seconds)
  "Wait until JOB is no longer running, and return its status."
  (let ((end (+ (float-time) (or seconds 10))))
    (while (and (eq (background-job-status job) 'running)
                (< (float-time) end))
      (accept-process-output nil 0.01))
    (background-job-status job)))

(defun background-job-tests--spin (seconds)
  (let ((end (+ (float-time) seconds)))
    (while (< (float-time) end))))

(defmacro background-job-tests--with-text (text &rest body)
  (declare (indent 1))
  `(progn
     (skip-unless (fboundp 'thread-set-preemptible))
     (with-temp-buffer (insert ,text) ,@body)))

(ert-deftest background-job-value ()
  "The function sees a copy; the callback runs in the original buffer."
  (background-job-tests--with-text "one two räksmörgås"
    (let* ((buffer (current-buffer)) result where thread
           (job (background-job-start
                 (lambda ()
                   (prog1 (list (buffer-string) (point)
                                (eq (current-buffer) buffer)
                                (eq (current-thread) main-thread))
                     (erase-buffer)))
                 :then (lambda (value)
                         (setq result value where (current-buffer)
                               thread (current-thread))))))
      (should (eq (background-job-tests--wait job) 'done))
      (should (equal result '("one two räksmörgås" 1 nil nil)))
      (should (eq where buffer))
      (should (eq thread main-thread))
      (should (equal (buffer-string) "one two räksmörgås")))))

(ert-deftest background-job-region ()
  (background-job-tests--with-text "0123456789"
    (let* (result
           (job (background-job-start #'buffer-string :beg 3 :end 6
                                      :then (lambda (v) (setq result v)))))
      (background-job-tests--wait job)
      (should (equal result "234")))))

(ert-deftest background-job-responsive ()
  "The main thread keeps running, and is woken when the job is done."
  (background-job-tests--with-text "x"
    (let* ((ticks 0) done
           (job (background-job-start
                 (lambda () (background-job-tests--spin 0.5))
                 :then (lambda (_) (setq done (float-time))))))
      (while (< ticks 20)
        (accept-process-output nil 0.005)
        (setq ticks (1+ ticks)))
      (should (eq (background-job-status job) 'running))
      ;; The end of the job must interrupt this wait to run the callback.
      (let ((start (float-time)))
        (sleep-for 2)
        (should done)
        (should (< (- done start) 1.5))))))

(ert-deftest background-job-stale ()
  "A result for text that has changed is dropped."
  (background-job-tests--with-text "abc"
    (let* (applied stale
           (job (background-job-start
                 (lambda () (background-job-tests--spin 0.1))
                 :then (lambda (_) (setq applied t))
                 :stale (lambda () (setq stale t)))))
      (accept-process-output nil 0.01)
      (insert "d")
      (should (eq (background-job-tests--wait job) 'stale))
      (should stale)
      (should-not applied))))

(ert-deftest background-job-killed-buffer ()
  (skip-unless (fboundp 'thread-set-preemptible))
  (let* (called job)
    (with-temp-buffer
      (setq job (background-job-start
                 (lambda () (background-job-tests--spin 0.1))
                 :then (lambda (_) (setq called t))
                 :stale (lambda () (setq called t))))
      (accept-process-output nil 0.01))
    (should (eq (background-job-tests--wait job) 'stale))
    (should-not called)))

(ert-deftest background-job-error ()
  (background-job-tests--with-text ""
    (let* (caught
           (job (background-job-start (lambda () (error "Oops"))
                                      :error (lambda (e) (setq caught e)))))
      (should (eq (background-job-tests--wait job) 'failed))
      (should (equal caught '(error "Oops"))))))

(ert-deftest background-job-replace ()
  "A new job with the same key cancels the old one and its thread."
  (background-job-tests--with-text ""
    (let* (results
           (start (lambda (n seconds key)
                    (background-job-start
                     (lambda () (background-job-tests--spin seconds) n)
                     :key key :then (lambda (v) (push v results)))))
           (old (funcall start 1 5 'lint))
           (other (funcall start 2 0 'other)))
      (accept-process-output nil 0.02)
      (let ((new (funcall start 3 0 'lint)))
        (should (eq (background-job-status old) 'cancelled))
        (should (eq (background-job-tests--wait new) 'done))
        (should (eq (background-job-tests--wait other) 'done))
        (should (equal (sort results #'<) '(2 3)))
        (let ((end (+ (float-time) 2)))
          (while (and (thread-live-p (background-job-thread old))
                      (< (float-time) end))
            (accept-process-output nil 0.01)))
        (should-not (thread-live-p (background-job-thread old)))
        (should-not background-job--running)))))

(ert-deftest background-job-work-buffer ()
  "A job can fill a buffer of its own, which is always killed."
  (background-job-tests--with-text "old"
    (let ((buffer (current-buffer)))
      (dolist (outcome '(done failed cancelled))
        (let* ((work (generate-new-buffer " *work*" t))
               result
               (job (background-job-start
                     (lambda ()
                       (insert "new")
                       (when (eq outcome 'cancelled)
                         (background-job-tests--spin 5))
                       (when (eq outcome 'failed) (error "Oops"))
                       'value)
                     :work-buffer work
                     :then (lambda (value)
                             (setq result
                                   (list value (current-buffer)
                                         (with-current-buffer work
                                           (buffer-string)))))
                     :error (lambda (_) (setq result 'error)))))
          ;; This does not make the job stale.
          (insert "x")
          (when (eq outcome 'cancelled)
            (accept-process-output nil 0.05)
            (background-job-cancel job))
          (should (eq (background-job-tests--wait job) outcome))
          (should (equal result (pcase outcome
                                  ('done (list 'value buffer "new"))
                                  ('failed 'error))))
          (let ((end (+ (float-time) 10)))
            (while (and (buffer-live-p work) (< (float-time) end))
              (accept-process-output nil 0.01)))
          (should-not (buffer-live-p work)))))))

(provide 'background-job-tests)

;;; background-job-tests.el ends here
