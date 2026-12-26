;;; use-package-background.el --- Support for the :background keyword  -*- lexical-binding: t; -*-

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

;; Fork-local.  Provides support for the :background keyword, which lets
;; a package work in background threads.  The code that it expands to is
;; in background-package.el.

;;; Code:

(require 'use-package-core)

(defun use-package-background--pair-p (arg)
  "Return non-nil if ARG has the form (FUNCTION . THEN)."
  (and (consp arg)
       (use-package-non-nil-symbolp (car arg))
       (not (memq (car arg) '(t quote function lambda)))
       (cdr arg)
       (use-package-recognize-function (cdr arg))))

(defun use-package-background--normalize (arg)
  "Return a list of the normalized elements of ARG."
  (cond
   ((null arg) nil)
   ((eq arg t) (list t))
   ((use-package-background--pair-p arg)
    (list (cons (car arg) (use-package-normalize-function (cdr arg)))))
   ((and (proper-list-p arg)
         (not (memq (car arg) '(quote function lambda))))
    (mapcan #'use-package-background--normalize arg))
   (t
    (use-package-error
     (format ":background wants t, (FUNCTION . THEN) or a list of these, not %S"
             arg)))))

;;;###autoload
(defun use-package-normalize/:background (_name _keyword args)
  "Normalize ARGS to a list of t and (FUNCTION . THEN) elements."
  (if args
      (use-package-background--normalize args)
    (list t)))

;;;###autoload
(defun use-package-handler/:background (name _keyword args rest state)
  "Generate the code for the :background keyword."
  (use-package-concat
   (mapcan
    (lambda (arg)
      (if (eq arg t)
          `((background-package-enable ',(use-package-as-symbol name)))
        (let ((function (car arg))
              (then (cdr arg)))
          (append
           ;; The advice makes FUNCTION `fboundp', so a later autoload
           ;; for it would have no effect.
           (unless (plist-get state :demand)
             `((unless (fboundp ',function)
                 (autoload ',function ,(use-package-as-string name)))))
           `((background-package-wrap
              ',function ,(if (symbolp then) `',then `#',then)))))))
    (delete-dups (copy-sequence args)))
   (use-package-process-keywords name rest state)))

(provide 'use-package-background)

;;; use-package-background.el ends here
