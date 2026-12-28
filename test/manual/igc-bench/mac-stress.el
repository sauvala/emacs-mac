;;; mac-stress.el --- move objects that the mac port refers to  -*- lexical-binding: t -*-

;; Create and delete frames, scroll bars, menu-bar menus and tooltips
;; for 45 seconds, with garbage and a full collection at each step.
;; Prints a summary, and exits with 1 on Lisp errors.  A reference that
;; igc does not know usually shows as a crash.
;;
;;   EMACS_IGC_GENS="1000 0.5" APP/Contents/MacOS/Emacs -Q -l mac-stress.el

;;; Code:

(require 'cl-lib)
(require 'tooltip)

(defvar mac-stress-seconds 45)
(defvar mac-stress--end nil)
(defvar mac-stress--steps 0)
(defvar mac-stress--errors nil)
(defvar mac-stress--frames nil)
(defvar mac-stress--garbage nil)

(defun mac-stress--make-garbage ()
  (setq mac-stress--garbage
	(cl-loop repeat 200 collect
		 (cons (make-string 500 ?x) (make-list 200 (float 1))))))

(defun mac-stress--change-menu ()
  (let ((map (make-sparse-keymap "Stress")))
    (dotimes (i 20)
      (define-key map (vector (intern (format "item-%d" i)))
		  `(menu-item ,(format "Item %d %d" mac-stress--steps i) ignore
			      :help ,(format "Help %d" i))))
    (define-key global-map [menu-bar stress] (cons "Stress" map))
    (force-mode-line-update t)))

(defun mac-stress--add-frame ()
  (when (> (length mac-stress--frames) 4)
    (delete-frame (pop mac-stress--frames) t))
  (let ((frame (make-frame '((width . 60) (height . 20)
			     (vertical-scroll-bars . right)))))
    (setq mac-stress--frames (append mac-stress--frames (list frame)))
    (with-selected-frame frame
      (switch-to-buffer (get-buffer-create "*stress*"))
      (when (zerop (buffer-size))
	(dotimes (i 5000) (insert (format "(defun f%d (x) \"doc\" x)\n" i)))
	(emacs-lisp-mode))
      (split-window)
      (split-window-right)
      (goto-char (1+ (random (point-max))))
      (recenter))))

(defun mac-stress--step ()
  (condition-case err
      (progn
	(cl-incf mac-stress--steps)
	(mac-stress--make-garbage)
	(mac-stress--change-menu)
	(mac-stress--add-frame)
	(redisplay t)
	(igc-collect)
	(dolist (frame mac-stress--frames)
	  (set-frame-size frame (+ 50 (random 30)) (+ 15 (random 10)))
	  (with-selected-frame frame
	    (ignore-errors (scroll-up 5))
	    (redisplay t)))
	(tooltip-show (format "tip %d" mac-stress--steps))
	(mac-stress--make-garbage)
	(sit-for 0.02)
	(tooltip-hide))
    (error (push (error-message-string err) mac-stress--errors)))
  (if (< (float-time) mac-stress--end)
      (run-with-timer 0.01 nil #'mac-stress--step)
    (princ (format "%d steps, %d errors %S\n" mac-stress--steps
		   (length mac-stress--errors)
		   (delete-dups mac-stress--errors))
	   #'external-debugging-output)
    (kill-emacs (if mac-stress--errors 1 0))))

(run-with-timer 0.5 nil
		(lambda ()
		  (setq mac-stress--end (+ (float-time) mac-stress-seconds))
		  (mac-stress--step)))

;;; mac-stress.el ends here
