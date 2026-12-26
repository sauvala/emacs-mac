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
;; "from A < B" after a cause names the functions that led to it, the
;; nearest first: those that set a timer without a name of its own, or
;; those that called a function outside commands and timers, for example
;; from a process filter.
;;
;; Not covered: process filters and sentinels that are not listed in
;; `stall-log-functions', and redisplay.  Work in other Lisp threads is
;; left out on purpose, and so is the time spent waiting for input.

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
an alist of slow functions called and their seconds, and :time.
:what is a list (KIND NAME . CALLERS), where KIND is `command', `timer'
or `function', and CALLERS is as `stall-log--callers' returns it.")

(defconst stall-log--max-entries 5000)

(defvar stall-log--parts nil
  "Slow functions found so far inside the current outermost probe.")
(defvar stall-log--depth 0 "Number of active probes.")
(defvar stall-log--commands nil
  "States of the commands that have not finished, innermost first.
Each is a list (DEPTH COMMAND START GC CPU EVENTS WAITED).  DEPTH is the
recursion depth, which is greater for commands in the minibuffer.")
(defvar stall-log--waited 0
  "Seconds spent so far in `stall-log--wait-functions'.")
(defvar stall-log--waiting nil
  "Non-nil in one of `stall-log--wait-functions'.
A timer that runs meanwhile is a stall of its own.")
(defconst stall-log--wait-functions
  '(read-event read-char read-char-exclusive)
  "Primitives that wait for input, which does not block the user.
`sit-for' uses `read-event', and its redisplay does count.")
(defvar stall-log--timer-callers
  (make-hash-table :test #'eq :weakness 'key)
  "The functions that set each timer whose function has no useful name.")
(defvar stall-log--current-callers nil
  "The functions that set the running timer.")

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

(defun stall-log--callers (&optional except)
  "Return the names of the Lisp functions being called.
These are the three nearest and the outermost, nearest first, with the
symbol `...' where some are left out.  Omit EXCEPT, primitives, macros,
anonymous functions and this library, and stop at a timer."
  (let ((callers nil))
    (catch 'done
      (mapbacktrace
       (lambda (_evald function _args _flags)
         (when (eq function 'timer-event-handler)
           (throw 'done nil))
         (when (and (symbolp function)
                    (not (memq function
                               (list except (car callers)
                                     'run-at-time 'run-with-timer
                                     'run-with-idle-timer
                                     'timer-set-function)))
                    (not (string-prefix-p "stall-log--"
                                          (symbol-name function)))
                    (let ((definition (indirect-function function)))
                      (not (or (subr-primitive-p definition)
                               (special-form-p definition)
                               (macrop definition)))))
           (push function callers)))))
    (setq callers (nreverse callers))
    (if (length> callers 4)
        (append (take 3 callers) '(...) (last callers))
      callers)))

(defun stall-log--note-timer (timer function &rest _)
  "Remember which functions gave TIMER a FUNCTION without a useful name."
  (when (or (not (symbolp function)) (memq function '(apply funcall)))
    (puthash timer
             (or (stall-log--callers) stall-log--current-callers)
             stall-log--timer-callers)))

(defun stall-log--main-thread-p ()
  (or (not (fboundp 'current-thread))
      (eq (current-thread) (bound-and-true-p main-thread))))

(defun stall-log--around-wait (function &rest args)
  "Apply FUNCTION, which waits for input, to ARGS.
Do not count the time as a stall of the caller."
  (if (not (stall-log--main-thread-p))
      (apply function args)
    (let ((start (float-time))
          (waited stall-log--waited))
      (unwind-protect
          (let ((stall-log--waiting t)
                (stall-log--depth 0)
                (stall-log--parts nil))
            (apply function args))
        ;; Not an increment: this includes any waiting inside FUNCTION.
        (setq stall-log--waited (+ waited (- (float-time) start)))))))

(defun stall-log--seconds (start cpu events waited)
  "Return for how long the main thread has been busy since START.
CPU, EVENTS and WAITED are the values of `stall-log--cpu',
`num-nonmacro-input-events' and `stall-log--waited' at that time."
  ;; If the user typed meanwhile, count only the CPU time.
  (if (= events num-nonmacro-input-events)
      (- (float-time) start (- stall-log--waited waited))
    (- (stall-log--cpu) cpu)))

(defun stall-log--time (what function args)
  "Apply FUNCTION to ARGS, recording a stall under the name WHAT.
Other threads than the main one do not count."
  (if (stall-log--main-thread-p)
      (stall-log--time-1 what function args)
    (apply function args)))

(defun stall-log--time-1 (what function args)
  (let ((start (float-time))
        (gc gc-elapsed)
        (cpu (stall-log--cpu))
        (events num-nonmacro-input-events)
        (waited stall-log--waited)
        (outer (and (zerop stall-log--depth)
                    ;; While the minibuffer waits for input, the command
                    ;; that uses it does not count as running.
                    (or stall-log--waiting
                        (not (assq (recursion-depth)
                                   stall-log--commands)))))
        (stall-log--waiting nil))
    (when outer (setq stall-log--parts nil))
    (cl-incf stall-log--depth)
    (unwind-protect (apply function args)
      (cl-decf stall-log--depth)
      (let ((seconds (stall-log--seconds start cpu events waited)))
        (when (>= seconds stall-log-threshold)
          (if outer
              (stall-log--add (if (consp what) what
                                (cons 'function
                                      (cons what (stall-log--callers what))))
                              seconds (- gc-elapsed gc) stall-log--parts)
            (cl-incf (alist-get what stall-log--parts 0) seconds)))))))

(defun stall-log--around-timer (function timer)
  (let ((stall-log--current-callers
         (gethash timer stall-log--timer-callers)))
    (stall-log--time (cons 'timer
                           (cons (stall-log--name (timer--function timer))
                                 stall-log--current-callers))
                     function (list timer))))

(defun stall-log--pre-command ()
  (let ((depth (recursion-depth)))
    ;; Forget commands that ended without `post-command-hook'.
    (while (and stall-log--commands (>= (caar stall-log--commands) depth))
      (pop stall-log--commands))
    (setq stall-log--parts nil)
    (push (list depth this-command (float-time) gc-elapsed
                (stall-log--cpu) num-nonmacro-input-events
                stall-log--waited)
          stall-log--commands)))

(defun stall-log--post-command ()
  (let ((depth (recursion-depth))
        (inner nil))
    ;; A command that leaves the minibuffer, such as `exit-minibuffer',
    ;; does not run this hook.  What follows is the work of the command
    ;; that used the minibuffer, and counting starts there, because the
    ;; time before includes the user's typing.
    (while (and stall-log--commands (> (caar stall-log--commands) depth))
      (setq inner (pop stall-log--commands)))
    (when (eql (caar stall-log--commands) depth)
      (pcase-let* ((outer (pop stall-log--commands))
                   (`(,_ ,_ ,start ,gc ,cpu ,events ,waited)
                    (or inner outer))
                   (seconds (stall-log--seconds start cpu events waited)))
        (when (>= seconds stall-log-threshold)
          (stall-log--add
           (list 'command
                 ;; `execute-extended-command' sets `this-command' to the
                 ;; command that it runs.
                 (stall-log--name
                  (if (and inner this-command
                           (not (eq this-command (nth 1 inner))))
                      this-command
                    (nth 1 outer))))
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
    (setq stall-log--depth 0 stall-log--commands nil)
    (add-hook 'pre-command-hook #'stall-log--pre-command -100)
    (add-hook 'post-command-hook #'stall-log--post-command 100)
    (advice-add 'timer-event-handler :around #'stall-log--around-timer)
    (advice-add 'timer-set-function :after #'stall-log--note-timer)
    (dolist (function stall-log--wait-functions)
      (advice-add function :around #'stall-log--around-wait))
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
    (advice-remove 'timer-set-function #'stall-log--note-timer)
    (dolist (function stall-log--wait-functions)
      (advice-remove function #'stall-log--around-wait))
    (clrhash stall-log--timer-callers)
    (dolist (function stall-log--advised)
      (advice-remove function (stall-log--advice function)))
    (setq stall-log--advised nil))))

(defun stall-log-clear ()
  "Forget all recorded stalls."
  (interactive)
  (setq stall-log-entries nil))

(defun stall-log--describe (what)
  "Return a line of text for WHAT, the :what of an entry."
  (pcase-let ((`(,kind ,name . ,callers) what))
    (concat (format "%s %s" kind name)
            (and callers
                 (concat " from " (mapconcat #'symbol-name callers " < "))))))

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
                            (stall-log--describe what)))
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
