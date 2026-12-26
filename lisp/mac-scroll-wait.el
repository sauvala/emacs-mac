;;; mac-scroll-wait.el --- Measure how long scrolling waits for Lisp  -*- lexical-binding: t; -*-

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

;; Fork-local, for the mac port.
;;
;; `M-x mac-scroll-wait-mode' records how long the text stands still
;; after a scroll event because Lisp is busy.  `M-x
;; mac-scroll-wait-report' shows the result.  The recording is done in C
;; and does not depend on the command that scrolls, so it covers both
;; `mac-mwheel-scroll' and the ultra-scroll package.
;;
;; The data holds times and distances only, no text or names, and stays
;; in this Emacs session.

;;; Code:

(require 'cl-lib)

(defvar mac-log-scroll-waits)
(declare-function mac-scroll-wait-data "macterm.c" (&optional reset))

(defun mac-scroll-wait--check ()
  (unless (fboundp 'mac-scroll-wait-data)
    (user-error "This Emacs cannot measure scroll waits")))

;;;###autoload
(define-minor-mode mac-scroll-wait-mode
  "Record how long scrolling waits for Lisp.
See `mac-scroll-wait-report'.  Turning the mode off keeps the data;
`mac-scroll-wait-clear' forgets it."
  :global t :group 'mac
  (when mac-scroll-wait-mode
    (unless (fboundp 'mac-scroll-wait-data)
      (setq mac-scroll-wait-mode nil))
    (mac-scroll-wait--check))
  (setq mac-log-scroll-waits mac-scroll-wait-mode))

(defun mac-scroll-wait-clear ()
  "Forget the recorded scroll waits."
  (interactive)
  (mac-scroll-wait--check)
  (mac-scroll-wait-data t))

(defun mac-scroll-wait--percent (n total)
  (if (zerop total) 0 (/ (* 100.0 n) total)))

(defun mac-scroll-wait-report ()
  "Show how long scrolling has waited for Lisp."
  (interactive)
  (mac-scroll-wait--check)
  (pcase-let* ((`(,counts . ,waits) (mac-scroll-wait-data))
               (total (apply #'+ counts))
               (long (apply #'+ (nthcdr 2 counts))))
    (with-current-buffer (get-buffer-create "*Scroll waits*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Scrolling waited for Lisp %d times, " total)
                (format "%d of them over 50 ms (%.1f%%).\n\n"
                        long (mac-scroll-wait--percent long total))
                "Wait              Count      %\n")
        (cl-loop for label in '("up to 16 ms" "up to 50 ms" "up to 100 ms"
                                "up to 250 ms" "up to 1 s" "over 1 s")
                 for n in counts
                 do (insert (format "%-14s %8d %6.1f\n" label n
                                    (mac-scroll-wait--percent n total))))
        (when waits
          ;; What drawing one window height ahead would have covered.
          (let ((covered (cl-count-if
                          (lambda (wait) (<= (abs (nth 2 wait)) (nth 3 wait)))
                          waits)))
            (insert (format "\nIn %d of the latest %d waits over 50 ms, "
                            covered (length waits))
                    "the scroll was at most one\nwindow height.\n"))
          (insert "\nLongest waits\n   Wait ms  Events  Pixels  Window heights\n")
          (pcase-dolist (`(,seconds ,events ,pixels ,height)
                         (take 20 (sort (copy-sequence waits)
                                        (lambda (a b) (> (car a) (car b))))))
            (insert (format "%10.0f %7d %7.0f %15.1f\n"
                            (* 1000 seconds) events (abs pixels)
                            (/ (abs pixels) (float (max 1 height)))))))
        (goto-char (point-min)))
      (special-mode)
      (display-buffer (current-buffer)))))

(provide 'mac-scroll-wait)

;;; mac-scroll-wait.el ends here
