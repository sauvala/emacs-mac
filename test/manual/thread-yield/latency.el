;;; latency.el --- main-thread delay under a busy thread  -*- lexical-binding: t; -*-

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

;; Run with: src/emacs -Q --batch -l test/manual/thread-yield/latency.el
;; The main thread waits 5 ms at a time while a background thread works
;; for 4 seconds.  Each line shows how much longer than 5 ms it waited.
;; Compare with the "idle" line, which has no background thread.  Set
;; COOPERATIVE=1 in the environment to see threads that do not give way.

;;; Code:

(require 'cl-lib)
(require 'cc-mode)

(defvar latency-seconds 4)
(defvar latency-done nil)
(defvar latency-text
  (with-temp-buffer
    (insert-file-contents (expand-file-name "src/xdisp.c" source-directory))
    (buffer-string)))
(defvar latency-json
  (json-serialize
   (vconcat (cl-loop for i below 20000
                     collect `(:uri ,(format "file:///a/b/%d.c" i)
                               :line ,i :message "unused variable")))))

(defun latency-lisp ()
  (let ((table (make-hash-table :test 'equal)))
    (dotimes (i 20000) (puthash (format "k%d" i) (list i) table))))
(defun latency-search ()
  (with-temp-buffer
    (insert latency-text)
    (goto-char (point-min))
    (while (re-search-forward "\\([a-z_]+\\) *(\\([^)]*\\))" nil t))))
(defun latency-font-lock ()
  (with-temp-buffer
    (insert (substring latency-text 0 200000))
    (delay-mode-hooks (c-mode))
    (font-lock-ensure)))
(defun latency-parse-json ()
  (json-parse-string latency-json :object-type 'plist))

(defun latency-run (name function)
  (setq latency-done nil)
  (garbage-collect)
  (let* ((delays nil)
         (thread
          (when function
            (make-thread
             (lambda ()
               (let ((end (+ (float-time) latency-seconds)))
                 (unwind-protect
                     (while (< (float-time) end) (funcall function))
                   (setq latency-done t))))))))
    (if thread
        (unless (getenv "COOPERATIVE") (thread-set-preemptible thread t))
      (run-at-time latency-seconds nil (lambda () (setq latency-done t))))
    (while (not latency-done)
      (let ((start (float-time)))
        (accept-process-output nil 0.005)
        (push (* 1000 (- (float-time) start 0.005)) delays)))
    (when thread (thread-join thread))
    (setq delays (sort delays #'<))
    (cl-flet ((at (p) (nth (floor (* p (1- (length delays)))) delays)))
      (message "%-10s %4d waits, ms late: median %.1f p95 %.1f max %.1f"
               name (length delays) (at 0.5) (at 0.95) (at 1)))))

(dolist (function '(latency-lisp latency-search latency-font-lock
                    latency-parse-json))
  (byte-compile function))
(latency-run "idle" nil)
(latency-run "lisp" #'latency-lisp)
(latency-run "search" #'latency-search)
(latency-run "font-lock" #'latency-font-lock)
(latency-run "json" #'latency-parse-json)

;;; latency.el ends here
