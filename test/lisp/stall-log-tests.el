;;; stall-log-tests.el --- tests for stall-log.el  -*- lexical-binding: t; -*-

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
(require 'stall-log)

(defun stall-log-tests--slow () (sleep-for 0.12))
(defun stall-log-tests--command () (interactive) (stall-log-tests--slow))
(defun stall-log-tests--quick () (interactive))

(defmacro stall-log-tests--with-mode (&rest body)
  `(let ((stall-log-functions '(stall-log-tests--slow))
         (stall-log-entries nil))
     (unwind-protect (progn (stall-log-mode 1) ,@body)
       (stall-log-mode -1))))

(defun stall-log-tests--run (command)
  (let ((this-command command))
    (run-hooks 'pre-command-hook)
    (call-interactively command)
    (run-hooks 'post-command-hook)))

(ert-deftest stall-log-command ()
  (stall-log-tests--with-mode
   (stall-log-tests--run #'stall-log-tests--quick)
   (should-not stall-log-entries)
   (stall-log-tests--run #'stall-log-tests--command)
   (should (= (length stall-log-entries) 1))
   (let ((entry (car stall-log-entries)))
     (should (equal (plist-get entry :what)
                    '(command stall-log-tests--command)))
     (should (<= 0.12 (plist-get entry :seconds) 1))
     (should (assq 'stall-log-tests--slow (plist-get entry :parts))))
   (save-window-excursion (stall-log-report))
   (with-current-buffer "*Stalls*"
     (should (search-forward "command stall-log-tests--command" nil t))
     (should (search-forward "in stall-log-tests--slow" nil t)))))

(ert-deftest stall-log-timer ()
  (stall-log-tests--with-mode
   (run-at-time 0 nil #'stall-log-tests--slow)
   (sleep-for 0.2)
   (should (equal (plist-get (car stall-log-entries) :what)
                  '(timer stall-log-tests--slow)))))

(ert-deftest stall-log-off ()
  "Turning the mode off removes everything it added."
  (stall-log-tests--with-mode nil)
  (stall-log-tests--slow)
  (should-not (advice-member-p 'stall-log--around-stall-log-tests--slow
                               'stall-log-tests--slow))
  (should-not (memq #'stall-log--pre-command pre-command-hook))
  (should-not (advice-member-p #'stall-log--around-timer
                               'timer-event-handler)))

(provide 'stall-log-tests)

;;; stall-log-tests.el ends here
