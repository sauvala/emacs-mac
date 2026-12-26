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

(defun stall-log-tests--read ()
  (interactive)
  (read-from-minibuffer "Text: ")
  (stall-log-tests--slow))

(defun stall-log-tests--argument (_text)
  (interactive "sText: ")
  (stall-log-tests--slow))

(defun stall-log-tests--exit ()
  (interactive)
  (exit-minibuffer))

(defun stall-log-tests--causes (keys)
  "Return the causes of the stalls while KEYS are typed."
  (stall-log-tests--with-mode
   (let ((old-map (current-global-map))
         (global-map (copy-keymap global-map))
         (minibuffer-local-map (copy-keymap minibuffer-local-map))
         (minibuffer-local-must-match-map
          (copy-keymap minibuffer-local-must-match-map)))
     (use-global-map global-map)
     (unwind-protect
         (progn
           (keymap-set global-map "<f5>" #'stall-log-tests--read)
           (keymap-set global-map "<f6>" #'stall-log-tests--argument)
           (dolist (map (list minibuffer-local-map
                              minibuffer-local-must-match-map))
             (keymap-set map "RET" #'stall-log-tests--exit))
           (execute-kbd-macro (kbd keys)))
       (use-global-map old-map)))
   (mapcar (lambda (entry) (plist-get entry :what)) stall-log-entries)))

(ert-deftest stall-log-minibuffer ()
  "Stalls after the minibuffer belong to the command that used it."
  (should (equal (stall-log-tests--causes
                  "M-x stall-log-tests--command RET")
                 '((command stall-log-tests--command))))
  (should (equal (stall-log-tests--causes "<f5> a RET")
                 '((command stall-log-tests--read))))
  (should (equal (stall-log-tests--causes "<f6> a RET")
                 '((command stall-log-tests--argument)))))

(defun stall-log-tests--set-timer (function &rest args)
  (apply #'run-at-time 0 nil function args))

(defun stall-log-tests--caller (function)
  (funcall function))

(ert-deftest stall-log-anonymous-timer ()
  "A timer without a named function is known by who set it."
  (stall-log-tests--with-mode
   (stall-log-tests--set-timer (lambda () (stall-log-tests--slow)))
   (sleep-for 0.2)
   (let ((what (plist-get (car stall-log-entries) :what)))
     (should (equal (take 3 what)
                    '(timer anonymous-function stall-log-tests--set-timer)))
     (should (string-prefix-p
              "timer anonymous-function from stall-log-tests--set-timer"
              (stall-log--describe what)))))
  ;; A timer that such a timer sets.
  (stall-log-tests--with-mode
   (stall-log-tests--set-timer
    (lambda () (run-at-time 0 nil (lambda () (stall-log-tests--slow)))))
   ;; On macOS, the second timer runs only in the next wait.
   (sleep-for 0.1)
   (sleep-for 0.2)
   (should (equal (take 3 (plist-get (car stall-log-entries) :what))
                  '(timer anonymous-function stall-log-tests--set-timer)))))

(defun stall-log-tests--wait () (interactive) (read-event nil nil 0.3))
(defun stall-log-tests--wait-and-work ()
  (interactive)
  (read-event nil nil 0.3)
  (stall-log-tests--slow))

(ert-deftest stall-log-wait-for-input ()
  "Waiting for input is not a stall, but other work around it is."
  (stall-log-tests--with-mode
   (stall-log-tests--run #'stall-log-tests--wait)
   (run-at-time 0 nil #'stall-log-tests--wait)
   (sleep-for 0.05)
   (should-not stall-log-entries)
   (stall-log-tests--run #'stall-log-tests--wait-and-work)
   (let ((entry (car stall-log-entries)))
     (should (equal (plist-get entry :what)
                    '(command stall-log-tests--wait-and-work)))
     (should (< 0.1 (plist-get entry :seconds) 0.25)))
   ;; A timer that runs during the wait is a stall of its own.
   (setq stall-log-entries nil)
   (run-at-time 0.05 nil #'stall-log-tests--slow)
   (stall-log-tests--run #'stall-log-tests--wait)
   (should (equal (mapcar (lambda (entry) (plist-get entry :what))
                          stall-log-entries)
                  '((timer stall-log-tests--slow))))))

(ert-deftest stall-log-function-caller ()
  "A slow function outside commands is recorded with its callers."
  (stall-log-tests--with-mode
   (stall-log-tests--caller (lambda () (stall-log-tests--slow)))
   (should (equal (take 3 (plist-get (car stall-log-entries) :what))
                  '(function stall-log-tests--slow
                             stall-log-tests--caller)))))

(ert-deftest stall-log-other-thread ()
  "Work in another thread does not count."
  (skip-unless (featurep 'threads))
  (stall-log-tests--with-mode
   ;; The binding of `stall-log-entries' above is not seen by the thread.
   (should-not (thread-join
                (make-thread (lambda ()
                               (let ((stall-log-entries nil))
                                 (stall-log-tests--slow)
                                 stall-log-entries)))))))

(ert-deftest stall-log-off ()
  "Turning the mode off removes everything it added."
  (stall-log-tests--with-mode nil)
  (stall-log-tests--slow)
  (should-not (advice-member-p 'stall-log--around-stall-log-tests--slow
                               'stall-log-tests--slow))
  (should-not (memq #'stall-log--pre-command pre-command-hook))
  (should-not (advice-member-p #'stall-log--around-timer
                               'timer-event-handler))
  (should-not (advice-member-p #'stall-log--note-timer
                               'timer-set-function))
  (should-not (advice-member-p #'stall-log--around-wait 'read-event)))

(provide 'stall-log-tests)

;;; stall-log-tests.el ends here
