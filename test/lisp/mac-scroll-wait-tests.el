;;; mac-scroll-wait-tests.el --- Tests for mac-scroll-wait.el  -*- lexical-binding: t; -*-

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

;; The recording needs the mac port; see test/manual/scroll-wait and the
;; `busy-scroll' scenario in test/manual/mac-app-loop.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'mac-scroll-wait)

(defvar mac-log-scroll-waits)

(defun mac-scroll-wait-tests--report (data)
  (save-window-excursion
    (cl-letf (((symbol-function 'mac-scroll-wait-data)
               (lambda (&optional _reset) data)))
      (mac-scroll-wait-report))
    (with-current-buffer "*Scroll waits*"
      (prog1 (buffer-string) (kill-buffer)))))

(ert-deftest mac-scroll-wait-report ()
  (let ((report (mac-scroll-wait-tests--report
                 '((90 6 1 1 1 1) (0.06 1 -10.0 800) (2.5 40 -1600.0 800)
                   (0.2 5 800.0 800) (0.5 9 100.0 800)))))
    (should (string-search "waited for Lisp 100 times, 4 of them over 50 ms (4.0%)"
                           report))
    (should (string-match-p "^up to 16 ms +90 +90\\.0$" report))
    (should (string-search "In 3 of the latest 4 waits" report))
    ;; Longest first.
    (should (string-match-p
             "heights\n +2500 +40 +1600 +2\\.0\n +500 " report))))

(ert-deftest mac-scroll-wait-report-empty ()
  (should (string-search "0 times, 0 of them over 50 ms (0.0%)"
                         (mac-scroll-wait-tests--report '((0 0 0 0 0 0))))))

(ert-deftest mac-scroll-wait-mode-unsupported ()
  "Without the C support, the mode reports an error and stays off."
  (skip-when (fboundp 'mac-scroll-wait-data))
  (should-error (mac-scroll-wait-mode 1) :type 'user-error)
  (should-not mac-scroll-wait-mode))

(ert-deftest mac-scroll-wait-mode-toggle ()
  (let ((mac-log-scroll-waits nil) (mac-scroll-wait-mode nil))
    (cl-letf (((symbol-function 'mac-scroll-wait-data) #'ignore))
      (mac-scroll-wait-mode 1)
      (should mac-log-scroll-waits)
      (mac-scroll-wait-mode -1)
      (should-not mac-log-scroll-waits))))

(provide 'mac-scroll-wait-tests)

;;; mac-scroll-wait-tests.el ends here
