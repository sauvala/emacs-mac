;;; background-package.el --- Let packages work in background threads  -*- lexical-binding: t; -*-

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
;; This is the run-time part of the `:background' keyword of
;; `use-package':
;;
;;   (use-package magit
;;     :background t)
;;
;; turns on the background support that this Emacs has for a package,
;; and
;;
;;   (use-package my-linter
;;     :hook (after-save . my-linter-check)
;;     :background (my-linter-check . my-linter-show))
;;
;; makes each call of `my-linter-check' a background job (see
;; background-job.el), whose value `my-linter-show' then receives.

;;; Code:

(require 'background-job)
(require 'nadvice)

(declare-function current-thread "thread.c" ())

(defvar background-package-modes
  '((magit . magit-background-mode))
  "Alist of packages that have background support in this Emacs.
Each element is (PACKAGE . FUNCTION).  Calling FUNCTION, usually a
global minor mode, with the argument 1 must turn the support on, and
must work before PACKAGE is loaded.")

;;;###autoload
(defun background-package-enable (package)
  "Turn on the background support for PACKAGE, a symbol.
If there is none, show a warning; the package then runs as usual."
  (let ((function (alist-get package background-package-modes)))
    (if (and function (fboundp function))
        (funcall function 1)
      (display-warning
       'use-package
       (format-message
        "No background support for `%s' in this Emacs; it runs as usual"
        package)))))

(defvar background-package--direct nil
  "Non-nil means that wrapped functions run as if they were not wrapped.")

;;;###autoload
(defun background-package-wrap (function then)
  "Make each call of the symbol FUNCTION from the main thread a background job.
The call returns nil at once.  FUNCTION runs with the same arguments in
a copy of the whole text of the current buffer, with point at its start.
The copy is in Fundamental mode and has no text properties or
buffer-local variables of the original.  FUNCTION must only read the
text and return plain data, such as positions and strings.

THEN is called with that value in the original buffer, in the main
thread, unless the text has changed or the buffer was killed.  A new
call replaces an unfinished one in the same buffer.

Calls from other threads run FUNCTION directly and return its value.
Without preemptible threads, FUNCTION and THEN run one after the other.

To undo this, use (advice-remove FUNCTION \\='background-package)."
  (advice-add function :around
              (lambda (original &rest args)
                (background-package--call function original then args))
              '((name . background-package))))

(defun background-package--call (function original then args)
  "Run ORIGINAL, the definition of FUNCTION, on ARGS as a background job.
Pass its value to THEN."
  (let ((threads (fboundp 'thread-set-preemptible)))
    (cond
     ;; Advice makes even an undefined function `fboundp'.
     ((null original) (signal 'void-function (list function)))
     ((or background-package--direct
          (and threads (not (eq (current-thread) main-thread))))
      (apply original args))
     ;; Load the package here, not in the background thread.
     ((autoloadp original)
      (autoload-do-load original function)
      (when (autoloadp (advice--cd*r (symbol-function function)))
        (error "Autoloading failed to define function %s" function))
      (apply function args))
     (threads
      (save-restriction
        ;; Copy all of the text, so that positions in the copy are also
        ;; positions in the buffer.
        (widen)
        (background-job-start
         (lambda () (apply original args))
         :then then
         :error (lambda (err)
                  (message "Background job %s failed: %s"
                           function (error-message-string err)))
         :key (list 'background-package function)
         :name (symbol-name function)))
      nil)
     (t
      (funcall then
               (let ((background-package--direct t))
                 (save-excursion
                   (save-restriction
                     (widen)
                     (goto-char (point-min))
                     (apply original args)))))
      nil))))

(provide 'background-package)

;;; background-package.el ends here
