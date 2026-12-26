;;; magit-background.el --- Refresh Magit status in the background  -*- lexical-binding: t; -*-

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

;; Fork-local; see "Magit" in docs/background-threads.md.
;;
;; Magit runs a few dozen Git commands to refresh a status buffer, and
;; Emacs waits for each of them.  `magit-background-mode' lets Magit draw
;; the new version of the buffer in a hidden buffer, in a background
;; thread, and then swaps the text in.  The old version stays usable
;; until then.  Magit itself, which is a separate package, is unchanged:
;;
;;   (magit-background-mode 1)
;;
;; - Moving, scrolling and folding work during a refresh.  Any other
;;   command in the status buffer first waits for the refresh, so that it
;;   never acts on an outdated diff.
;; - The background Git commands do not lock the repository's index.
;; - Whatever is not known to be safe is refreshed as usual: buffers other
;;   than the status buffer, remote repositories, sections inserted by
;;   packages other than Forge, and versions of Magit that lack what this
;;   file needs.  For the last two, a message says so once.

;;; Code:

(require 'cl-lib)
(require 'eieio)
(require 'background-job)

(defgroup magit-background nil
  "Refresh Magit status buffers in the background."
  :group 'tools)

(defcustom magit-background-allowed-commands
  '( digit-argument ignore negative-argument recenter recenter-top-bottom
     universal-argument universal-argument-more keyboard-quit
     next-line previous-line forward-line forward-char backward-char
     left-char right-char forward-word backward-word left-word right-word
     move-beginning-of-line move-end-of-line beginning-of-visual-line
     end-of-visual-line beginning-of-line end-of-line back-to-indentation
     beginning-of-buffer end-of-buffer forward-paragraph backward-paragraph
     move-to-window-line move-to-window-line-top-bottom
     mouse-set-point mouse-drag-region mouse-movement magit-mouse-set-point
     scroll-up-command scroll-down-command scroll-up-line scroll-down-line
     scroll-up scroll-down mwheel-scroll pixel-scroll-precision
     pixel-scroll-start-momentum ultra-scroll ultra-scroll-mac
     mac-mwheel-scroll scroll-bar-toolkit-scroll
     scroll-other-window scroll-other-window-down
     handle-switch-frame handle-select-window handle-focus-in
     handle-focus-out other-window other-frame switch-to-buffer next-buffer
     previous-buffer delete-other-windows delete-window split-window-below
     split-window-right windmove-left windmove-right windmove-up
     windmove-down mouse-select-window mouse-drag-mode-line
     mouse-drag-header-line mouse-drag-vertical-line
     mac-previous-buffer mac-next-buffer mac-next-tab mac-previous-tab
     mac-next-tab-or-toggle-tab-bar mac-previous-tab-or-toggle-tab-bar
     mac-toggle-tab-bar mac-toggle-tab-group-overview
     toggle-frame-fullscreen mac-toggle-frame-fullscreen
     mac-mouse-turn-on-fullscreen mac-mouse-turn-off-fullscreen
     text-scale-adjust text-scale-increase text-scale-decrease
     text-scale-pinch mouse-wheel-text-scale mouse-wheel-global-text-scale
     mac-mouse-wheel-text-scale mac-magnify-text-scale
     mac-magnify-text-scale-or-overview-tab-group
     magit-next-line magit-previous-line
     magit-section-forward magit-section-backward magit-section-up
     magit-section-forward-sibling magit-section-backward-sibling
     magit-section-toggle magit-section-show magit-section-hide
     magit-section-toggle-children magit-section-show-children
     magit-section-hide-children magit-section-show-headings
     magit-section-cycle magit-section-cycle-global
     magit-section-cycle-diffs
     magit-section-show-level-1 magit-section-show-level-2
     magit-section-show-level-3 magit-section-show-level-4
     magit-section-show-level-1-all magit-section-show-level-2-all
     magit-section-show-level-3-all magit-section-show-level-4-all
     magit-mouse-toggle-section
     magit-mode-bury-buffer magit-refresh magit-refresh-all)
  "Commands that do not wait for a background refresh of the buffer.
Any other command first waits until the refresh is done.  Only add
commands that do not act on what the buffer shows."
  :type '(repeat function)
  :version "32.1")

(defcustom magit-background-safe-functions
  '(forge-insert-pullreqs forge-insert-issues forge-insert-discussions)
  "Functions of other packages that may draw parts of a status buffer.
Magit refreshes a status buffer in the background only if every function
on hooks such as `magit-status-sections-hook' is part of Magit or listed
here.

These functions run in a thread, between whose function calls the main
thread can run, and in another buffer than the status buffer.  Only add
a function that does not depend on the selected window, and does not
temporarily change anything global other than variables."
  :type '(repeat function)
  :version "32.1")

(defvar inhibit-thread-preemption)

;; What this file uses of Magit.

(defvar magit--default-directory)
(defvar magit--refresh-cache)
(defvar magit--refreshing-buffer-p)
(defvar magit-diff-wash-diffs-hook)
(defvar magit-git-environment)
(defvar magit-insert-section-hook)
(defvar magit-post-create-buffer-hook)
(defvar magit-root-section)
(defvar magit-section--refreshed-buffers)
(defvar magit-section-cache-visibility)
(defvar magit-section-focused-sections)
(defvar magit-section-highlight-force-update)
(defvar magit-section-highlight-overlays)
(defvar magit-section-highlighted-sections)
(defvar magit-section-pre-command-section)
(defvar magit-section-selection-overlays)
(defvar magit-section-set-visibility-hook)
(defvar magit-status-headers-hook)
(defvar magit-status-sections-hook)

(declare-function magit--refresh-buffer-get-positions "ext:magit-mode" ())
(declare-function magit--refresh-buffer-set-positions "ext:magit-mode"
                  (positions))
(declare-function magit-current-section "ext:magit-section" ())
(declare-function magit-get-section "ext:magit-section"
                  (ident &optional root))
(declare-function magit-refresh-buffer "ext:magit-mode"
                  (&optional created &rest keys))
(declare-function magit-section-hide "ext:magit-section" (section))
(declare-function magit-section-ident "ext:magit-section" (section))
(declare-function magit-section-show "ext:magit-section" (section))
(declare-function magit-section-update-highlight "ext:magit-section"
                  (&optional force))
(declare-function magit-status-refresh-buffer "ext:magit-status" ())

(defconst magit-background--needed-functions
  '( magit--refresh-buffer-get-positions magit--refresh-buffer-set-positions
     magit-current-section magit-get-section magit-git-exit-code
     magit-refresh-buffer magit-section-hide magit-section-ident
     magit-section-show magit-section-update-highlight
     magit-status-refresh-buffer)
  "Functions of Magit that this file calls or advises.")

(defconst magit-background--needed-variables
  '( magit--default-directory magit--refresh-cache magit--refreshing-buffer-p
     magit-git-environment magit-root-section
     magit-section--refreshed-buffers magit-section-cache-visibility
     magit-section-focused-sections magit-section-highlight-overlays
     magit-section-highlighted-sections magit-section-pre-command-section
     magit-section-selection-overlays magit-status-headers-hook
     magit-status-sections-hook)
  "Variables of Magit that this file uses.")

(defvar magit-background--foreground nil
  "Non-nil means refresh as Magit does by itself.")

(defvar magit-background--drawing nil
  "Non-nil in a background thread that draws a buffer.")

(defvar-local magit-background--job nil
  "The unfinished background refresh of this buffer.")

;; Magit's classes are not known when this file is compiled, so
;; `slot-value' with a constant slot would lead to a warning.
(defun magit-background--slot (section slot)
  "Return the value of SLOT in SECTION."
  (slot-value section slot))

;;; What can be refreshed in the background

(defun magit-background--foreign-function (hook)
  "Return a function on HOOK that might not be safe in a thread, or nil.
Those of Magit and `magit-background-safe-functions' are safe."
  (let ((directories
         ;; MELPA has magit-section as a package of its own.
         (mapcar (lambda (function)
                   (file-name-directory (or (symbol-file function 'defun) "")))
                 '(magit-refresh-buffer magit-current-section)))
        (functions (and (boundp hook) (symbol-value hook))))
    (when (functionp functions)
      (setq functions (list functions)))
    (when (memq t functions)
      (setq functions (append (remq t functions) (default-value hook))))
    (seq-find (lambda (function)
                (not (and (symbolp function)
                          (or (memq function magit-background-safe-functions)
                              (when-let* ((file (symbol-file function 'defun)))
                                (member (file-name-directory file)
                                        directories))))))
              functions)))

(defun magit-background--obstacle (created)
  "Return why not to refresh the current buffer in the background.
The value is nil if nothing prevents that, t if it is not meant to be
done, or a string that says what the user might not expect.  CREATED is
non-nil if the buffer is new."
  (cond
   ((or magit-background--foreground
        (not (eq major-mode 'magit-status-mode))
        (not (eq (current-thread) main-thread))
        (file-remote-p default-directory)
        ;; This hook expects to find the finished buffer.
        (and created (bound-and-true-p magit-post-create-buffer-hook)))
    t)
   ((not (fboundp 'thread-set-preemptible))
    "this Emacs has no preemptible threads")
   ((when-let* ((missing (or (seq-find (lambda (function)
                                         (not (fboundp function)))
                                       magit-background--needed-functions)
                             (seq-find (lambda (variable)
                                         (not (boundp variable)))
                                       magit-background--needed-variables))))
      (format "this version of Magit lacks `%s'" missing)))
   ;; These run while the buffer is drawn.
   ((seq-some (lambda (hook)
                (when-let* ((function
                             (magit-background--foreign-function hook)))
                  (format "`%s' contains %s, which is not in \
`magit-background-safe-functions'"
                          hook (if (symbolp function)
                                   (format "`%s'" function)
                                 "a function"))))
              '( magit-status-sections-hook magit-status-headers-hook
                 magit-insert-section-hook magit-diff-wash-diffs-hook
                 magit-section-set-visibility-hook)))))

(defvar magit-background--reported nil
  "The obstacles that the user has been told about.")

(defun magit-background--usable-p (created)
  "Return non-nil if the current buffer can be refreshed in the background.
If the user might not expect that it cannot, say why, but only once.
CREATED is non-nil if the buffer is new."
  (let ((obstacle (magit-background--obstacle created)))
    (when (and (stringp obstacle)
               (not (member obstacle magit-background--reported)))
      (push obstacle magit-background--reported)
      (message "Magit does not refresh in the background because %s"
               obstacle))
    (not obstacle)))

;;; Drawing

(defun magit-background--locals (buffer)
  "Return the local variables of BUFFER that matter for drawing.
The value is an alist."
  (seq-filter (lambda (local)
                (and (consp local)
                     (or (memq (car local) '( process-environment exec-path
                                              header-line-format))
                         ;; Forge keeps the repository and the filters for
                         ;; its lists in such variables.
                         (string-match-p (rx bos (or "magit-" "forge-"))
                                         (symbol-name (car local))))
                     (not (eq (car local) 'magit--default-directory))))
              (buffer-local-variables buffer)))

(defun magit-background--make-twin (buffer locals)
  "Return a new hidden buffer in which to draw a new version of BUFFER.
Give it the variables in the alist LOCALS."
  (let ((mode (buffer-local-value 'major-mode buffer))
        (directory (buffer-local-value 'default-directory buffer))
        (twin (generate-new-buffer " *magit-background*" t)))
    (with-current-buffer twin
      (setq default-directory directory)
      (delay-mode-hooks (funcall mode))
      (pcase-dolist (`(,variable . ,value) locals)
        (set (make-local-variable variable) value))
      ;; Do not let Magit take this for the buffer of the repository.
      (setq magit--default-directory nil)
      (setq buffer-undo-list t))
    twin))

(defun magit-background--draw ()
  "Draw the current buffer.  Run this in a background thread."
  (let ((magit-background--drawing t)
        (magit--refresh-cache (list (cons 0 0)))
        ;; Do not lock the index, or commands that need the lock fail.
        (magit-git-environment (cons "GIT_OPTIONAL_LOCKS=0"
                                     magit-git-environment))
        (inhibit-read-only t)
        ;; Cancelling can lead to "Waiting for process to die...".
        (inhibit-message t))
    (setq magit-section-highlighted-sections nil)
    (setq magit-section-focused-sections nil)
    (let ((magit--refreshing-buffer-p t))
      (save-excursion (magit-status-refresh-buffer)))
    ;; Fold and paint here as well.  In a large buffer this takes longer
    ;; than everything that is left for the main thread.
    (let ((magit-section-cache-visibility nil)
          (magit--refreshing-buffer-p nil))
      (magit-section-show magit-root-section))
    (setq magit-section-focused-sections nil)))

(defun magit-background--git-exit-code (function &rest args)
  "Call FUNCTION with ARGS, but do not refresh the index when drawing.
That locks the index, and `git diff' and `git status' do without it."
  (if (and magit-background--drawing
           (equal (flatten-tree args) '("update-index" "--refresh")))
      0
    (apply function args)))

;; Some functions replace the definition of another function while they
;; run.  The main thread would see that, unlike a variable bound by `let'.
(defconst magit-background--atomic-functions
  '(closql--closql-object-p forge--insert-pullreq-commits)
  "Functions during which a drawing thread does not give way.")

(defun magit-background--atomically (function &rest args)
  "Call FUNCTION with ARGS, without giving way if this thread draws."
  (if magit-background--drawing
      (let ((inhibit-thread-preemption t))
        (apply function args))
    (apply function args)))

;;; Refreshing

(defvar-local magit-background--request nil
  "Arguments of `magit-refresh-buffer' that unfinished refreshes had.")

;; `magit-status' turns on the major mode again in an existing buffer.
(put 'magit-background--job 'permanent-local t)
(put 'magit-background--request 'permanent-local t)

(defun magit-background--refresh-buffer (function &optional created
                                                  &rest keys)
  "Refresh the current Magit buffer in the background if possible.
Otherwise call FUNCTION, which is `magit-refresh-buffer', with CREATED
and KEYS."
  ;; A refresh that replaces the first one of a buffer takes over its
  ;; duties, such as moving to the initial section.
  (when magit-background--request
    (unless created
      (setq created (car magit-background--request)))
    (unless keys
      (setq keys (cdr magit-background--request))))
  (magit-background--cancel)
  (if (magit-background--usable-p created)
      (magit-background--start created keys)
    (apply function created keys)))

(defun magit-background--start (created keys)
  "Start to refresh the current buffer in the background.
CREATED and KEYS are the arguments of `magit-refresh-buffer'."
  (let* ((buffer (current-buffer))
         (twin (magit-background--make-twin
                buffer (magit-background--locals buffer)))
         (locals (magit-background--locals twin))
         (folds (magit-background--folds magit-root-section)))
    (when (and created (= (buffer-size) 0))
      (let ((inhibit-read-only t))
        (insert (propertize "Refreshing...\n" 'face 'shadow)))
      (set-buffer-modified-p nil))
    (setq magit-background--request (cons created keys))
    (setq magit-background--job
          (background-job-start
           #'magit-background--draw
           :name "magit-refresh"
           :key 'magit-refresh
           :work-buffer twin
           :then (lambda (_)
                   (magit-background--clear)
                   (magit-background--swap twin locals folds created keys))
           :error (lambda (_)
                    ;; Let Magit report the error as it usually does.
                    (magit-background--clear)
                    (let ((magit-background--foreground t))
                      (apply #'magit-refresh-buffer created keys)))))
    (add-hook 'pre-command-hook #'magit-background--pre-command -90 t)
    (add-hook 'kill-buffer-hook #'magit-background--cancel nil t)
    (force-mode-line-update)))

(defun magit-background--clear ()
  "Forget the background refresh of the current buffer."
  (setq magit-background--job nil)
  (setq magit-background--request nil)
  (remove-hook 'pre-command-hook #'magit-background--pre-command t)
  (remove-hook 'kill-buffer-hook #'magit-background--cancel t)
  (force-mode-line-update))

(defun magit-background--cancel ()
  "Cancel the background refresh of the current buffer, if any."
  (when-let* ((job magit-background--job))
    (magit-background--clear)
    (background-job-cancel job)))

(defun magit-background--folds (section)
  "Return whether SECTION and those below it are hidden.
The value is a list of elements (SECTION . HIDDEN), parents first."
  (let (folds)
    (named-let walk ((section section))
      (when section
        (push (cons section (magit-background--slot section 'hidden)) folds)
        (mapc #'walk (magit-background--slot section 'children))))
    (nreverse folds)))

(defun magit-background--swap (twin locals folds created keys)
  "Replace the text and sections of the current buffer with those of TWIN.
LOCALS are the local variables that TWIN had before it was drawn, and
FOLDS is the value of `magit-background--folds' at that time.  CREATED
and KEYS are the arguments of `magit-refresh-buffer', of which this does
the last part."
  ;; Do this first.  If the region is active in a hunk, Magit returns
  ;; positions that it cannot restore.
  (deactivate-mark)
  (let* ((window (get-buffer-window nil t))
         (magit--refreshing-buffer-p t)
         (inhibit-read-only t)
         (mark (mark t))
         (positions (unless created (magit--refresh-buffer-get-positions)))
         ;; Folds that the user changed during the refresh.
         (changed (seq-keep
                   (pcase-lambda (`(,section . ,hidden))
                     (let ((now (magit-background--slot section 'hidden)))
                       (unless (eq now hidden)
                         (cons (magit-section-ident section) now))))
                   folds)))
    (mapc #'delete-overlay magit-section-highlight-overlays)
    (mapc #'delete-overlay magit-section-selection-overlays)
    (buffer-swap-text twin)
    ;; Take over what drawing changed.
    (pcase-dolist (`(,variable . ,value) (magit-background--locals twin))
      (unless (or (eq variable 'magit-section-visibility-cache)
                  (let ((old (assq variable locals)))
                    (and old (eq (cdr old) value))))
        (set (make-local-variable variable) value)))
    (setq magit-section-pre-command-section nil)
    (setq magit-section-highlight-overlays nil)
    (setq magit-section-selection-overlays nil)
    (setq magit-section-focused-sections nil)
    (when mark
      (set-marker (mark-marker) (min mark (point-max))))
    (pcase-dolist (`(,ident . ,hidden) changed)
      (when-let* ((section (magit-get-section ident)))
        (if hidden
            (magit-section-hide section)
          (magit-section-show section))))
    (let ((place
           (lambda ()
             (let ((select (plist-get keys :select-section))
                   (initial (plist-get keys :initial-section)))
               (cond ((and select (funcall select)))
                     ((not created)
                      (magit--refresh-buffer-set-positions positions))
                     (t
                      (goto-char (point-min))
                      (when initial (funcall initial))))))))
      ;; Without this, moving point has no effect on the window.
      (if window
          (with-selected-window window (funcall place))
        (funcall place)))
    (run-hooks 'magit-refresh-buffer-hook)
    (magit-section-update-highlight)
    (set-buffer-modified-p nil)
    (push (current-buffer) magit-section--refreshed-buffers)))

;;; Commands during a refresh

(defun magit-background--harmless-p (command)
  "Return non-nil if COMMAND only asks what to do next.
Then the user sees the new buffer before anything happens."
  (or (memq command '( execute-extended-command
                      execute-extended-command-for-buffer))
      (and (symbolp command) (get command 'transient--prefix))))

(defun magit-background--pre-command ()
  "Make most commands wait for the background refresh of this buffer."
  (when (and magit-background--job
             (not (memq this-command magit-background-allowed-commands)))
    (let ((region (region-active-p))
          (before (magit-background--section-state)))
      (cond
       ((not (magit-background-wait))
        (setq this-command #'ignore)
        (message "Quit; Magit is still refreshing"))
       ((magit-background--harmless-p this-command))
       ((or region
            (not (equal before (magit-background--section-state))))
        (setq this-command #'magit-background-changed))))))

(defun magit-background--section-state ()
  "Return what a command would act on: the current section and its text."
  (when-let* ((section (and magit-root-section (magit-current-section))))
    (cons (magit-section-ident section)
          ;; Only for these do commands act on the text.
          (when (memq (magit-background--slot section 'type) '(hunk file))
            (buffer-substring-no-properties
             (magit-background--slot section 'start)
             (magit-background--slot section 'end))))))

(defun magit-background-changed ()
  "Say that a refresh changed what the last command would have acted on."
  (interactive)
  (user-error "Magit has just refreshed this; check it and try again"))

(defun magit-background-wait (&optional buffer)
  "Wait until the background refresh of BUFFER is done, if there is one.
BUFFER defaults to the current buffer.  Return nil if the user quits."
  (with-current-buffer (or buffer (current-buffer))
    ;; `with-local-quit' also works in `pre-command-hook'.
    (prog1 (with-local-quit
             (while magit-background--job
               (accept-process-output nil 0.01))
             t)
      (setq quit-flag nil))))

;;; Mode

;;;###autoload
(define-minor-mode magit-background-mode
  "Refresh Magit status buffers in the background.
You can keep using the old version of a status buffer until the new one
is ready.  Commands other than `magit-background-allowed-commands' wait
for it.

You can turn this on before Magit is loaded."
  :global t
  (cond
   (magit-background-mode
    (advice-add 'magit-refresh-buffer :around
                #'magit-background--refresh-buffer)
    (advice-add 'magit-git-exit-code :around
                #'magit-background--git-exit-code)
    (dolist (function magit-background--atomic-functions)
      (advice-add function :around #'magit-background--atomically)))
   (t
    (dolist (buffer (buffer-list))
      (when (buffer-local-value 'magit-background--job buffer)
        (magit-background-wait buffer)))
    (advice-remove 'magit-refresh-buffer #'magit-background--refresh-buffer)
    (advice-remove 'magit-git-exit-code #'magit-background--git-exit-code)
    (dolist (function magit-background--atomic-functions)
      (advice-remove function #'magit-background--atomically)))))

(setf (alist-get 'magit-background--job minor-mode-alist)
      '(" Refreshing"))

(provide 'magit-background)

;;; magit-background.el ends here
