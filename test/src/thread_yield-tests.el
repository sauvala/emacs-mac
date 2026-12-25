;;; thread_yield-tests.el --- tests for src/thread_yield.c  -*- lexical-binding: t; -*-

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

;; A preemptible Lisp thread gives way when the main thread needs the
;; global lock; see `docs/background-threads.md'.

;;; Code:

(require 'ert)
(require 'cl-lib)

(declare-function make-thread "thread.c"
                  (function &optional name buffer-disposition))
(declare-function thread-join "thread.c" (thread))
(declare-function thread-signal "thread.c" (thread error-symbol data))
(declare-function thread-live-p "thread.c" (thread))
(declare-function thread-set-preemptible "thread_yield.c" (thread flag))
(declare-function thread-preemptible-p "thread_yield.c" (thread))
(defvar main-thread)
(defvar inhibit-thread-preemption)

(defvar thread-yield-tests--stop nil)
(defvar thread-yield-tests--special 'global)

(defun thread-yield-tests--thread (function)
  "Run FUNCTION in a new preemptible thread and return the thread."
  (let ((thread (make-thread function)))
    (thread-set-preemptible thread t)
    thread))

(defun thread-yield-tests--spin ()
  "Compute until the main thread says stop; return non-nil if it did.
Give up after 5 seconds."
  (let ((end (+ (float-time) 5)))
    (while (and (not thread-yield-tests--stop) (< (float-time) end)))
    thread-yield-tests--stop))

(defun thread-yield-tests--stopped-by-main-p (function)
  "Return non-nil if the main thread can stop a thread that runs FUNCTION."
  (setq thread-yield-tests--stop nil)
  (let ((thread (thread-yield-tests--thread function)))
    (accept-process-output nil 0.05)
    (setq thread-yield-tests--stop t)
    (thread-join thread)))

(ert-deftest thread-yield-interpreted ()
  "An interpreted loop gives way to the main thread."
  (skip-unless (featurep 'threads))
  (should (thread-yield-tests--stopped-by-main-p
           (eval '(lambda ()
                    (let ((end (+ (float-time) 5)))
                      (while (and (not thread-yield-tests--stop)
                                  (< (float-time) end)))
                      thread-yield-tests--stop))
                 t))))

(ert-deftest thread-yield-compiled ()
  "Compiled code gives way, also in a loop that calls no function."
  (skip-unless (featurep 'threads))
  (should (thread-yield-tests--stopped-by-main-p
           (byte-compile #'thread-yield-tests--spin)))
  (should (thread-yield-tests--stopped-by-main-p
           (byte-compile
            '(lambda ()
               (let ((n 0))
                 (while (and (not thread-yield-tests--stop)
                             (< n 1000000000))
                   (setq n (1+ n)))
                 thread-yield-tests--stop))))))

(ert-deftest thread-yield-opt-in ()
  "Other threads, and code that inhibits preemption, do not give way."
  (skip-unless (featurep 'threads))
  (dolist (preemptible '(nil t))
    (let* ((finished nil)
           (thread (make-thread
                    (lambda ()
                      (let ((inhibit-thread-preemption preemptible)
                            (end (+ (float-time) 0.3)))
                        (while (< (float-time) end))
                        (setq finished t))))))
      (thread-set-preemptible thread preemptible)
      (should (eq (thread-preemptible-p thread) preemptible))
      (accept-process-output nil 0.01)
      (should finished)
      (thread-join thread))))

(ert-deftest thread-yield-main-thread ()
  (skip-unless (featurep 'threads))
  (should-error (thread-set-preemptible main-thread t))
  (should-not (thread-preemptible-p main-thread)))

(ert-deftest thread-yield-state ()
  "Dynamic bindings, match data and the current buffer stay per thread."
  (skip-unless (featurep 'threads))
  (setq thread-yield-tests--stop nil)
  (let* ((switches 0)
         (thread
          (thread-yield-tests--thread
           (lambda ()
             (with-temp-buffer
               (insert "background")
               (let ((thread-yield-tests--special 'background)
                     (buffer (current-buffer))
                     (ok t)
                     (end (+ (float-time) 10)))
                 (while (and ok (not thread-yield-tests--stop)
                             (< (float-time) end))
                   (string-match "b+" "aabbb")
                   (dotimes (_ 10) (identity nil))
                   (setq ok (and (eq thread-yield-tests--special 'background)
                                 (eq (current-buffer) buffer)
                                 (equal (match-data) '(2 5))
                                 (equal (buffer-string) "background"))))
                 ok))))))
    (with-temp-buffer
      (let ((buffer (current-buffer)))
        (dotimes (_ 100)
          (accept-process-output nil 0.001)
          (cl-incf switches)
          (should (eq thread-yield-tests--special 'global))
          (should (eq (current-buffer) buffer))
          (string-match "c" "abc")
          (insert "x")
          (when (zerop (% switches 25)) (garbage-collect)))))
    (setq thread-yield-tests--stop t)
    (should (eq (thread-join thread) t))))

(ert-deftest thread-yield-call-process ()
  "The main thread runs while a background `call-process' waits."
  (skip-unless (and (featurep 'threads) (executable-find "sh")))
  (dolist (destination '(t nil))
    (let* ((ticks 0)
           (thread
            (thread-yield-tests--thread
             (lambda ()
               (with-temp-buffer
                 (list (call-process "sh" nil destination nil "-c"
                                     "echo a; sleep 0.5; echo b; exit 3")
                       (buffer-string)))))))
      (while (thread-live-p thread)
        (accept-process-output nil 0.01)
        (cl-incf ticks))
      (should (equal (thread-join thread)
                     (list 3 (if destination "a\nb\n" ""))))
      (should (> ticks 10)))))

(ert-deftest thread-yield-call-process-concurrent ()
  "Several threads can be in `call-process' at once."
  (skip-unless (and (featurep 'threads) (executable-find "sh")))
  (cl-flet ((run (n)
              (with-temp-buffer
                (list (call-process "sh" nil t nil "-c"
                                    (format "sleep 0.2; echo %d; exit %d" n n))
                      (buffer-string)))))
    (let ((threads (mapcar (lambda (n)
                             (thread-yield-tests--thread (lambda () (run n))))
                           '(1 2 3 4))))
      (accept-process-output nil 0.05)
      (should (equal (run 5) '(5 "5\n")))
      (should (equal (mapcar #'thread-join threads)
                     '((1 "1\n") (2 "2\n") (3 "3\n") (4 "4\n")))))))

(ert-deftest thread-yield-call-process-signal ()
  "`thread-signal' ends a background `call-process'."
  (skip-unless (and (featurep 'threads) (executable-find "sleep")))
  (let ((start (float-time))
        (thread (thread-yield-tests--thread
                 (lambda ()
                   (condition-case nil
                       (call-process "sleep" nil t nil "10")
                     (file-error 'cancelled))))))
    (accept-process-output nil 0.1)
    (thread-signal thread 'file-error '("Cancelled"))
    (while (and (thread-live-p thread) (< (- (float-time) start) 8))
      (accept-process-output nil 0.05))
    (should (eq (thread-join thread) 'cancelled))
    (should (< (- (float-time) start) 5))
    ;; The cleanup must leave `call-process' usable.
    (should (eql (call-process "sleep" nil nil nil "0") 0))))

(provide 'thread_yield-tests)

;;; thread_yield-tests.el ends here
