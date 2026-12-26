;;; background-package-tests.el --- tests for :background  -*- lexical-binding: t; -*-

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
(require 'ert-x)
(require 'cl-lib)
(require 'background-package)
(require 'use-package)

(declare-function current-thread "thread.c" ())

(defvar background-package-tests--shown nil)
(defvar bp-tests-hook nil)

(defun background-package-tests--show (value)
  (push (list value (current-buffer)
              (or (not (fboundp 'current-thread))
                  (eq (current-thread) main-thread)))
        background-package-tests--shown))

(defun background-package-tests--wait ()
  "Wait until no background job runs."
  (let ((end (+ (float-time) 10)))
    (while (and background-job--running (< (float-time) end))
      (accept-process-output nil 0.01))
    (should-not background-job--running)))

(defmacro background-package-tests--with-function (definition &rest body)
  "Run BODY with `background-package-tests--check' wrapped.
DEFINITION is its unwrapped definition, or nil if it has none."
  (declare (indent 1))
  `(let ((background-package-tests--shown nil))
     (unwind-protect
         (progn
           (fset 'background-package-tests--check ,definition)
           (background-package-wrap 'background-package-tests--check
                                    #'background-package-tests--show)
           ,@body)
       (advice-remove 'background-package-tests--check 'background-package)
       (fmakunbound 'background-package-tests--check))))

(declare-function background-package-tests--check nil)

(ert-deftest background-package-wrap-value ()
  "Arguments, text and positions are right, also in a narrowed buffer."
  (skip-unless (fboundp 'thread-set-preemptible))
  (background-package-tests--with-function
      (lambda (regexp)
        (list (eq (current-thread) main-thread)
              (re-search-forward regexp) (buffer-string)))
    (with-temp-buffer
      (insert "one two three")
      (narrow-to-region 5 8)
      (should-not (background-package-tests--check "three"))
      (should (equal (buffer-string) "two"))
      (background-package-tests--wait)
      (should (equal background-package-tests--shown
                     `(((nil 14 "one two three") ,(current-buffer) t)))))))

(ert-deftest background-package-wrap-stale ()
  (skip-unless (fboundp 'thread-set-preemptible))
  (background-package-tests--with-function #'buffer-string
    (with-temp-buffer
      (background-package-tests--check)
      (insert "x")
      (background-package-tests--wait)
      (should-not background-package-tests--shown)
      ;; Only the last of several calls counts.
      (background-package-tests--check)
      (background-package-tests--check)
      (background-package-tests--wait)
      (should (equal (mapcar #'car background-package-tests--shown)
                     '("x"))))))

(ert-deftest background-package-wrap-twice ()
  "Evaluating a declaration again replaces the wrapper."
  (background-package-tests--with-function #'buffer-string
    (let (other)
      (background-package-wrap 'background-package-tests--check
                               (lambda (value) (setq other value)))
      (with-temp-buffer
        (insert "x")
        (background-package-tests--check)
        (background-package-tests--wait))
      (should (equal other "x"))
      (should-not background-package-tests--shown))
    (advice-remove 'background-package-tests--check 'background-package)
    (should (eq (symbol-function 'background-package-tests--check)
                #'buffer-string))))

(ert-deftest background-package-wrap-nested ()
  "A wrapped function that calls itself gets a value, not nil."
  (dolist (threads '(t nil))
    (when (or (not threads) (fboundp 'thread-set-preemptible))
      (background-package-tests--with-function
          (lambda (n)
            (if (= n 0) 0 (1+ (background-package-tests--check (1- n)))))
        (with-temp-buffer
          (if threads
              (background-package-tests--check 3)
            (cl-letf (((symbol-function 'thread-set-preemptible) nil))
              (should-not (background-package-tests--check 3))))
          (background-package-tests--wait)
          (should (equal background-package-tests--shown
                         `((3 ,(current-buffer) t)))))))))

(ert-deftest background-package-wrap-undefined ()
  (background-package-tests--with-function nil
    (should-error (background-package-tests--check) :type 'void-function)))

(ert-deftest background-package-enable ()
  (let* (calls warnings
         (background-package-modes
          '((bp-known . background-package-tests--mode)
            (bp-missing . background-package-tests--no-such-mode))))
    (cl-letf (((symbol-function 'background-package-tests--mode)
               (lambda (arg) (push arg calls)))
              ((symbol-function 'display-warning)
               (lambda (_type message &rest _) (push message warnings))))
      (background-package-enable 'bp-known)
      (should (equal calls '(1)))
      (should-not warnings)
      (background-package-enable 'bp-missing)
      (background-package-enable 'bp-unknown)
      (should (equal calls '(1)))
      (should (= (length warnings) 2)))))

(ert-deftest background-package-normalize ()
  (cl-flet ((norm (&rest args)
              (use-package-normalize/:background 'foo :background args)))
    (should (equal (norm) '(t)))
    (should (equal (norm t) '(t)))
    (should (equal (norm nil) nil))
    (should (equal (norm '(a . b)) '((a . b))))
    (should (equal (norm '(a . #'b)) '((a . b))))
    (should (equal (norm '(a . (lambda (x) x))) '((a . (lambda (x) x)))))
    (should (equal (norm '((a . b) (c . d))) '((a . b) (c . d))))
    (should (equal (norm t '(a . b)) '(t (a . b))))
    (should (equal (norm '(t (a . b))) '(t (a . b))))
    (dolist (bad '(a (a) (a b) "a" #'a (a . "b")))
      (should-error (norm bad)))))

(ert-deftest background-package-use-package ()
  "A deferred package loads in the main thread at the first call."
  (skip-unless (fboundp 'thread-set-preemptible))
  (ert-with-temp-directory dir
    (with-temp-file (expand-file-name "bp-tests-linter.el" dir)
      (insert ";;; -*- lexical-binding: t; -*-
\(defvar bp-tests-linter-thread (current-thread))
\(defun bp-tests-linter-check () (buffer-size))
\(provide 'bp-tests-linter)\n"))
    (let ((load-path (cons dir load-path))
          (background-package-tests--shown nil)
          (bp-tests-hook nil))
      (unwind-protect
          (progn
            (eval '(use-package bp-tests-linter
                     :hook (bp-tests . bp-tests-linter-check)
                     :background (bp-tests-linter-check
                                  . background-package-tests--show))
                  t)
            (should-not (featurep 'bp-tests-linter))
            (with-temp-buffer
              (insert "four")
              (run-hooks 'bp-tests-hook)
              (should (featurep 'bp-tests-linter))
              (should (eq (symbol-value 'bp-tests-linter-thread) main-thread))
              (background-package-tests--wait)
              (should (equal background-package-tests--shown
                             `((4 ,(current-buffer) t))))))
        (advice-remove 'bp-tests-linter-check 'background-package)
        (when (featurep 'bp-tests-linter)
          (unload-feature 'bp-tests-linter t))))))

(ert-deftest background-package-use-package-demand ()
  "The keyword alone does not defer loading, and :disabled wins."
  (should (equal (let ((use-package-expand-minimally t)
                       (use-package-verbose 'errors))
                   (macroexpand-1 '(use-package foo :background t)))
                 '(progn (background-package-enable 'foo)
                         (require 'foo nil nil))))
  (should-not (macroexpand-1 '(use-package foo :disabled :background t))))

(provide 'background-package-tests)

;;; background-package-tests.el ends here
