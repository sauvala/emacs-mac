;;; stall-log.el --- Record what blocks the user interface  -*- lexical-binding: t; -*-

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

;; Fork-local, but it works in any recent Emacs.
;;
;; `M-x stall-log-mode' records every command, timer and selected
;; function that keeps the main thread busy for `stall-log-threshold'
;; seconds.  `M-x stall-log-report' lists the worst ones by total time.
;; The log holds function names and times, no text, keys or file names,
;; and stays in this Emacs session.
;;
;; Not covered: process filters and sentinels that are not listed in
;; `stall-log-functions', and redisplay.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defgroup stall-log nil "Record what blocks the user interface."
  :group 'development)

(defcustom stall-log-threshold 0.1
  "Shortest time in seconds that counts as a stall."
  :type 'number)

(defcustom stall-log-functions
  '(jsonrpc--process-filter jsonrpc-connection-receive jsonrpc-request
    eglot--connect flymake-start flymake--handle-report
    magit-refresh magit-process-file magit-status-setup-buffer
    call-process call-process-region
    package-initialize package-refresh-contents package-install
    package-upgrade package-upgrade-all package--compile
    vc-refresh-state project-files require load
    comint-output-filter compilation-filter)
  "Functions to time in addition to commands and timers.
Changes take effect when `stall-log-mode' is turned on."
  :type '(repeat function))

(defvar stall-log-entries nil
  "Recorded stalls, latest first.
Each is a plist with :what, :seconds, :gc (seconds of that), :parts,
an alist of slow functions called and their seconds, and :time.")

(defconst stall-log--max-entries 5000)

(defvar stall-log--parts nil
  "Slow functions found so far inside the current outermost probe.")
(defvar stall-log--depth 0 "Number of active probes.")
(defvar stall-log--command nil
  "State of the running command: (COMMAND START GC CPU EVENTS).")

(defvar stall-log--advised nil "Functions that the mode has advised.")

(defun stall-log--cpu ()
  (float-time (current-cpu-time)))

(defun stall-log--add (what seconds gc parts)
  (push (list :what what :seconds seconds :gc gc
              :parts parts :time (current-time))
        stall-log-entries)
  (when (> (length stall-log-entries) stall-log--max-entries)
    (setq stall-log-entries
          (take (/ stall-log--max-entries 2) stall-log-entries))))

(defun stall-log--name (function)
  "Return a printable name of FUNCTION that reveals no data."
  (if (symbolp function) function 'anonymous-function))

(defun stall-log--time (what function args)
  "Apply FUNCTION to ARGS, recording a stall under the name WHAT."
  (let ((start (float-time))
        (gc gc-elapsed)
        (cpu (stall-log--cpu))
        (events num-nonmacro-input-events)
        (outer (and (zerop stall-log--depth) (null stall-log--command))))
    (when outer (setq stall-log--parts nil))
    (cl-incf stall-log--depth)
    (unwind-protect (apply function args)
      (cl-decf stall-log--depth)
      ;; If the user typed meanwhile, count only the CPU time.
      (let ((seconds (if (= events num-nonmacro-input-events)
                         (- (float-time) start)
                       (- (stall-log--cpu) cpu))))
        (when (>= seconds stall-log-threshold)
          (if outer
              (stall-log--add what seconds (- gc-elapsed gc)
                              stall-log--parts)
            (cl-incf (alist-get what stall-log--parts 0) seconds)))))))

(defun stall-log--around-timer (function timer)
  (stall-log--time (list 'timer (stall-log--name (timer--function timer)))
                   function (list timer)))

(defun stall-log--pre-command ()
  (setq stall-log--parts nil
        stall-log--command (list this-command (float-time) gc-elapsed
                                 (stall-log--cpu)
                                 num-nonmacro-input-events)))

(defun stall-log--post-command ()
  (pcase stall-log--command
    (`(,command ,start ,gc ,cpu ,events)
     (setq stall-log--command nil)
     (let ((seconds (if (= events num-nonmacro-input-events)
                        (- (float-time) start)
                      (- (stall-log--cpu) cpu))))
       (when (>= seconds stall-log-threshold)
         (stall-log--add (list 'command (stall-log--name command))
                         seconds (- gc-elapsed gc) stall-log--parts))))))

(defun stall-log--advice (function)
  (intern (format "stall-log--around-%s" function)))

;;;###autoload
(define-minor-mode stall-log-mode
  "Record commands, timers and functions that block the user interface.
See `stall-log-report'."
  :global t
  (cond
   (stall-log-mode
    (setq stall-log--depth 0 stall-log--command nil)
    (add-hook 'pre-command-hook #'stall-log--pre-command -100)
    (add-hook 'post-command-hook #'stall-log--post-command 100)
    (advice-add 'timer-event-handler :around #'stall-log--around-timer)
    (dolist (function stall-log-functions)
      (let ((name (stall-log--advice function)))
        (defalias name
          (lambda (original &rest args)
            (stall-log--time function original args)))
        (advice-add function :around name)
        (cl-pushnew function stall-log--advised))))
   (t
    (remove-hook 'pre-command-hook #'stall-log--pre-command)
    (remove-hook 'post-command-hook #'stall-log--post-command)
    (advice-remove 'timer-event-handler #'stall-log--around-timer)
    (dolist (function stall-log--advised)
      (advice-remove function (stall-log--advice function)))
    (setq stall-log--advised nil))))

(defun stall-log-clear ()
  "Forget all recorded stalls."
  (interactive)
  (setq stall-log-entries nil))

(defun stall-log-report ()
  "Show the recorded stalls, grouped by cause, worst total time first."
  (interactive)
  (let ((groups (make-hash-table :test #'equal)))
    (dolist (entry stall-log-entries)
      (push entry (gethash (plist-get entry :what) groups)))
    (with-current-buffer (get-buffer-create "*Stalls*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "%d stalls of at least %d ms\n\n"
                        (length stall-log-entries)
                        (round (* 1000 stall-log-threshold)))
                "Count  Total ms    Max ms     GC ms  Cause\n")
        (dolist (row (sort (cl-loop
                            for what being the hash-keys of groups
                            using (hash-values entries)
                            for times = (mapcar (lambda (e)
                                                  (plist-get e :seconds))
                                                entries)
                            collect (list what entries
                                          (apply #'+ times)
                                          (apply #'max times)))
                           (lambda (a b) (> (nth 2 a) (nth 2 b)))))
          (pcase-let ((`(,what ,entries ,total ,max) row)
                      (parts nil))
            (insert (format "%5d %9.0f %9.0f %9.0f  %s\n"
                            (length entries) (* 1000 total) (* 1000 max)
                            (* 1000 (cl-loop for e in entries
                                             sum (plist-get e :gc)))
                            (if (consp what)
                                (format "%s %s" (car what) (cadr what))
                              what)))
            (dolist (entry entries)
              (pcase-dolist (`(,part . ,seconds) (plist-get entry :parts))
                (cl-incf (alist-get part parts 0 nil #'equal) seconds)))
            (pcase-dolist (`(,part . ,seconds)
                           (take 5 (sort parts (lambda (a b)
                                                 (> (cdr a) (cdr b))))))
              (insert (format "      %9.0f                        in %s\n"
                              (* 1000 seconds)
                              (if (consp part) (cadr part) part))))))
        (goto-char (point-min)))
      (special-mode)
      (display-buffer (current-buffer)))))

(provide 'stall-log)

;;; stall-log.el ends here
