;;; package-background.el --- Upgrade packages in worker processes  -*- lexical-binding: t -*-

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

;; This file is specific to the emacs-mac fork.
;;
;; package.el downloads, unpacks and byte-compiles in the main thread, so
;; Emacs is frozen while it upgrades packages.  The commands here do that
;; work in batch Emacs processes, several at a time:
;;
;;   M-x package-background-upgrade-all   upgrade everything
;;   M-x package-background-upgrade       upgrade one package
;;   M-x package-background-cancel        stop
;;   M-x package-background-show-log      see the output of the workers
;;
;; `package-background-mode' makes `package-upgrade-all' and the `x' key
;; of the package menu work this way too.
;;
;; The workers write only to a staging directory in `package-user-dir'
;; (and, after a refresh, to its "archives" directory).  When all of them
;; are done, the main thread moves the new packages into place and
;; activates them, one package at a time, when the user pauses.  See
;; docs/background-packages.md for the design.

;;; Code:

(require 'cl-lib)
(require 'package)

(defgroup package-background nil
  "Upgrade packages in worker processes."
  :group 'package)

(defcustom package-background-max-workers nil
  "Number of worker processes that may run at the same time.
If nil, use one less than the number of processors."
  :type '(choice (const :tag "One less than the number of processors" nil)
                 (natnum :tag "Number of processes")))

(defcustom package-background-worker-timeout 600
  "Number of seconds after which a worker process is killed.
The package that it was working on is then not upgraded."
  :type 'natnum)

(defcustom package-background-idle-delay 0.5
  "Seconds without input to wait for before installing the next package.
Activating a package runs in the main thread and can block for a moment
when files of the old version are loaded, because they are loaded again."
  :type 'number)

(defcustom package-background-max-wait 20
  "Install the next package after this many seconds even without a pause.
See `package-background-idle-delay'."
  :type 'number)


;;; State

(cl-defstruct (package-background--item
               (:constructor package-background--make-item)
               (:copier nil))
  "One package of a run."
  desc            ; The `package-desc' to install, from an archive.
  old             ; The `package-desc' that it replaces, or nil.
  delete-old      ; Non-nil to delete OLD afterwards.
  select          ; Non-nil to add it to `package-selected-packages'.
  (state 'waiting) ; `waiting', `fetching', `fetched', `compiling',
                   ; `compiled', `installed' or `failed'.
  used            ; Items that were loaded to compile this one.
  recompile       ; Non-nil to compile again in the final directory.
  uncompiled      ; Files that did not compile.
  reason)         ; Why it failed, a string.

(cl-defstruct (package-background--run
               (:constructor package-background--make-run)
               (:copier nil))
  "One background transaction."
  staging         ; Private directory, a directory name.
  items           ; List of items, dependencies first.
  (processes nil) ; Live worker processes.
  delete          ; Descriptors to delete after installing.
  warnings        ; Strings to report at the end.
  phase           ; Symbol, for the mode line.
  timer           ; Timer of the installing phase.
  (job-count 0))

(defvar package-background--current nil
  "The `package-background--run' in progress, or nil.")

(defvar package-background-finished-hook nil
  "Hook run when a background transaction has ended, for any reason.")

(defvar package-background--mode-line nil)
(put 'package-background--mode-line 'risky-local-variable t)

(defconst package-background--log-buffer "*Package Background*")

(defconst package-background--file
  (file-name-sans-extension
   (or (macroexp-file-name) (locate-library "package-background")))
  "Absolute name of this library, which the workers load, sans extension.")

(defun package-background--name (item)
  (package-desc-name (package-background--item-desc item)))

(defun package-background--find (run name)
  "Return the item of RUN for the package NAME, or nil."
  (cl-find name (package-background--run-items run)
           :key #'package-background--name))

(defun package-background--stage-dir (run item)
  "Return the directory where the workers of RUN prepare ITEM."
  (expand-file-name (package-desc-full-name (package-background--item-desc item))
                    (package-background--run-staging run)))

(defun package-background--log (format &rest args)
  "Add a line made from FORMAT and ARGS to the log."
  (with-current-buffer (get-buffer-create package-background--log-buffer)
    (let ((inhibit-read-only t))
      (save-excursion
        (goto-char (point-max))
        (unless (bolp) (insert "\n"))
        (insert (format-time-string "%T ") (apply #'format format args)
                "\n")))))

(defun package-background--update-mode-line (run)
  "Show the progress of RUN, or nothing if RUN is nil."
  (setq package-background--mode-line
        (when run
          (let* ((items (package-background--run-items run))
                 (done (cl-count-if
                        (lambda (item)
                          (memq (package-background--item-state item)
                                (if (eq (package-background--run-phase run)
                                        'install)
                                    '(installed failed)
                                  '(compiled failed))))
                        items)))
            (propertize
             (pcase (package-background--run-phase run)
               ('refresh " Pkg:refresh")
               ('finish " Pkg:finish")
               ('install (format " Pkg:install %d/%d" done (length items)))
               (_ (format " Pkg:%d/%d" done (length items))))
             'help-echo "Packages are being upgraded in the background"))))
  (if run
      (progn
        (or global-mode-string (setq global-mode-string '("")))
        (add-to-list 'global-mode-string 'package-background--mode-line t))
    (when (consp global-mode-string)
      (setq global-mode-string
            (delq 'package-background--mode-line global-mode-string))))
  (force-mode-line-update t))


;;; Worker side.  These functions run in a batch Emacs.

(defconst package-background--settings
  '(package-archives package-archive-priorities package-check-signature
    package-unsigned-archives package-user-dir package-directory-list
    package-gnupghome-dir package-load-list package-pinned-packages
    package-install-upgrade-built-in package-quickstart-file
    user-emacs-directory exec-path epg-gpg-program epg-gpg-home-directory
    url-proxy-services url-privacy-level url-configuration-directory
    network-security-level network-security-protocol-checks
    nsm-settings-file nsm-trust-local-network gnutls-algorithm-priority
    gnutls-verify-error gnutls-trustfiles gnutls-min-prime-bits
    gnutls-crlfiles)
  "Variables whose values the workers take from the main process.")

(defun package-background--read (file)
  "Return the Lisp object that FILE contains."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-emacs-unix))
      (insert-file-contents file))
    (read (current-buffer))))

(defun package-background--write (object file)
  "Write OBJECT to FILE, so that a reader never sees a part of it."
  (let ((coding-system-for-write 'utf-8-emacs-unix)
        (print-length nil) (print-level nil) (print-circle nil)
        (print-quoted t) (print-escape-newlines t)
        (temp (concat file ".tmp")))
    (with-temp-buffer
      (prin1 object (current-buffer))
      (write-region nil nil temp nil 'silent))
    (rename-file temp file t)))

(defun package-background--worker ()
  "Do the job in the file named by the next command line argument.
Write (ok . RESULT) or (error . MESSAGE) to that file plus \".out\"."
  (let* ((file (pop command-line-args-left))
         (job (package-background--read file)))
    (pcase-dolist (`(,var . ,value) (plist-get job :settings))
      (set var value))
    (package-background--write
     (condition-case err
         (cons 'ok (funcall (plist-get job :function) job))
       (error (cons 'error (error-message-string err))))
     (concat file ".out"))))

(defun package-background--work-refresh (job)
  "Refresh the archives and find out what can be upgraded.
JOB is a plist with the key :staging."
  (let ((staging (plist-get job :staging))
        (missing nil))
    (package-load-all-descriptors)
    (setq package--initialized t)
    ;; Download into the staging directory, so that a reader never sees
    ;; half a file and a failure leaves the old contents alone.
    (let ((package-user-dir staging))
      (package-refresh-contents))
    (dolist (archive (mapcar #'car package-archives))
      (let* ((name (format "archives/%s/archive-contents" archive))
             (from (expand-file-name name staging))
             (to (expand-file-name name package-user-dir)))
        (if (not (file-exists-p from))
            (push archive missing)
          (make-directory (file-name-directory to) t)
          (rename-file from to t)
          (if (file-exists-p (concat from ".signed"))
              (rename-file (concat from ".signed") (concat to ".signed") t)
            (delete-file (concat to ".signed"))))))
    (when (length= missing (length package-archives))
      (error "Could not download any package archive"))
    (package-read-all-archive-contents)
    (nconc (list :missing (nreverse missing)
                 :chunks (package-background--write-contents staging))
           (package-background--plan
            (package--upgradeable-packages
             package-install-upgrade-built-in)))))

(defun package-background--write-contents (staging)
  "Write `package-archive-contents' to files in STAGING; return their names.
Each is small enough for the main process to read without a pause that
the user could notice."
  (let ((n 0))
    (mapcar (lambda (chunk)
              (let ((file (expand-file-name (format "contents-%d" (cl-incf n))
                                            staging)))
                (package-background--write chunk file)
                file))
            (seq-partition package-archive-contents 300))))

(defun package-background--plan (names)
  "Find what to install in order to upgrade the packages NAMES.
Return a plist with the keys :upgrade, the names that can be upgraded,
:install, the `package-desc' objects to install for that, and :errors, an
alist of names and messages."
  (let (upgrade install errors)
    (dolist (name names)
      (condition-case err
          (let ((new (package-get-descriptor name 'archive)))
            (dolist (desc (package-compute-transaction
                           (list new) (package-desc-reqs new)))
              (let ((other (cl-find (package-desc-name desc) install
                                    :key #'package-desc-name)))
                (cond
                 ((null other) (push desc install))
                 ((version-list-< (package-desc-version other)
                                  (package-desc-version desc))
                  (setq install (cons desc (delq other install)))))))
            (push name upgrade))
        (error (push (cons name (error-message-string err)) errors))))
    (list :upgrade upgrade :install install :errors errors)))

(defun package-background--work-fetch (job)
  "Download, verify and unpack a package into the staging directory.
JOB is a plist with the keys :staging and :desc."
  (setq package--initialized t
        package-user-dir (plist-get job :staging)
        ;; The main process does not send packages that need a review.
        package-review-policy nil)
  ;; `package-unpack' skips the compilation if activation fails.  Compile
  ;; later, when the dependencies are there too.
  (advice-add 'package-activate-1 :override #'ignore)
  (package-install-from-archive (plist-get job :desc))
  nil)

(defun package-background--work-compile (job)
  "Byte-compile a package.
JOB is a plist with the keys :directory, :dependencies (directories of
the packages to activate first, in that order), :load-path, and :marker,
a string that must not get into compiled files, or nil.
Return a plist with the keys :uncompiled, the files that did not compile,
and :recompile, non-nil if the package must be compiled again in its
final directory."
  (setq load-path (plist-get job :load-path)
        load-prefer-newer t)
  (let ((directory (plist-get job :directory))
        (marker (plist-get job :marker))
        desc uncompiled recompile)
    (dolist (dir (append (plist-get job :dependencies) (list directory)))
      (setq package-alist nil)
      (when (setq desc (package-load-descriptor dir))
        ;; Load anew what is already loaded in the worker, such as a
        ;; built-in library that has a newer version in a package.
        (package-activate-1 desc 'reload)))
    (advice-add 'byte-compile-file :around
                (lambda (compile file &rest args)
                  (or (apply compile file args)
                      (progn (push (file-relative-name file directory)
                                   uncompiled)
                             nil))))
    (package--compile desc)
    ;; A macro can put the name of its directory into the compiled code.
    (when marker
      (dolist (file (directory-files-recursively directory "\\.elc\\'"))
        (when (with-temp-buffer
                (set-buffer-multibyte nil)
                (insert-file-contents-literally file)
                (search-forward marker nil t))
          (setq recompile t)
          (delete-file file))))
    (list :uncompiled (nreverse uncompiled) :recompile recompile)))

(defun package-background--work-quickstart (_job)
  "Write `package-quickstart-file'."
  (package-quickstart-refresh)
  nil)


;;; Worker processes, seen from the main process

(defun package-background--max-workers ()
  (max 1 (or package-background-max-workers (1- (num-processors)))))

(defun package-background--start-worker (run function job callback)
  "Start a worker process for RUN that calls FUNCTION with the plist JOB.
When it has ended, call CALLBACK with (ok . RESULT) or (error . MESSAGE),
unless RUN was cancelled."
  (let* ((staging (package-background--run-staging run))
         (file (expand-file-name
                (format "job-%d" (cl-incf (package-background--run-job-count
                                           run)))
                staging))
         (default-directory staging)
         (timer nil)
         (timed-out nil)
         process)
    (package-background--write
     (cl-list* :function function
               :staging staging
               :settings (cl-loop for var in package-background--settings
                                  when (boundp var)
                                  collect (cons var (symbol-value var)))
               job)
     file)
    (setq process
          (make-process
           :name "package-background"
           :buffer (get-buffer-create package-background--log-buffer)
           :command (list (expand-file-name invocation-name
                                            invocation-directory)
                          "-Q" "--batch"
                          "--eval" "(setq native-comp-jit-compilation nil)"
                          "-l" package-background--file
                          "-f" "package-background--worker" file)
           :connection-type 'pipe
           :noquery t
           :sentinel
           (lambda (process _event)
             (unless (process-live-p process)
               (when timer (cancel-timer timer))
               (cl-callf2 delq process
                          (package-background--run-processes run))
               (when (eq run package-background--current)
                 (let* ((out (concat file ".out"))
                        (result
                         (cond
                          (timed-out '(error . "The worker took too long"))
                          ((file-exists-p out)
                           (condition-case err
                               (package-background--read out)
                             (error (cons 'error (error-message-string err)))))
                          (t (cons 'error
                                   (format "The worker ended with status %s"
                                           (process-exit-status process)))))))
                   (package-background--protect run
                     (lambda () (funcall callback result)))))))))
    (push process (package-background--run-processes run))
    ;; Make a question in the worker fail instead of waiting forever.
    (ignore-errors (process-send-eof process))
    (setq timer (run-with-timer package-background-worker-timeout nil
                                (lambda ()
                                  (setq timed-out t)
                                  (delete-process process))))
    process))

(defun package-background--protect (run function)
  "Call FUNCTION, and end RUN if that signals an error."
  (condition-case err
      (funcall function)
    ((error quit)
     (package-background--end run)
     (package-background--log "Internal error: %S" err)
     (message "Background package upgrade stopped: %s"
              (error-message-string err)))))


;;; Preparing the packages

(defun package-background--check-idle ()
  (when package-background--current
    (user-error "Packages are already being upgraded in the background")))

(defun package-background--begin ()
  "Create a run and its staging directory."
  (package-background--check-idle)
  (make-directory package-user-dir t)
  (package-background--delete-stale)
  (let* ((user-dir (file-name-as-directory (expand-file-name package-user-dir)))
         ;; package.el ignores directories whose name starts with a dot.
         ;; The staging directory is there, rather than in a temporary
         ;; directory, so that a rename moves a package into place.
         (run (package-background--make-run
               :staging (file-name-as-directory
                         (make-temp-file
                          (expand-file-name (format ".background-%d-" (emacs-pid))
                                            user-dir)
                          t)))))
    (setq package-background--current run)
    (with-current-buffer (get-buffer-create package-background--log-buffer)
      (let ((inhibit-read-only t))
        (erase-buffer))
      (special-mode))
    (add-hook 'kill-emacs-hook #'package-background--kill-emacs)
    run))

(defun package-background--delete-stale ()
  "Delete staging directories that an earlier Emacs left behind."
  (dolist (dir (directory-files package-user-dir t
                                "\\`\\.background-[0-9]+-"))
    (when (and (string-match "/\\.background-\\([0-9]+\\)-[^/]*\\'" dir)
               (not (process-attributes
                     (string-to-number (match-string 1 dir))))
               ;; Be careful if several machines share the directory.
               (time-less-p (days-to-time 1)
                            (time-since (file-attribute-modification-time
                                         (file-attributes dir)))))
      (ignore-errors (delete-directory dir t)))))

(defun package-background--set-items (run install upgrade)
  "Make items in RUN for the `package-desc' objects INSTALL.
UPGRADE is a list of the names whose old version is to be deleted."
  (let (items)
    (dolist (desc install)
      (let* ((name (package-desc-name desc))
             (old (cadr (assq name (package--alist))))
             (item (package-background--make-item
                    :desc desc :old old
                    :delete-old (and old (memq name upgrade))
                    ;; A built-in package has never been selected before.
                    :select (and (null old) (memq name upgrade)))))
        (cond
         ((and old (package-vc-p old))
          (package-background--fail
           item "It is a VC package, use `package-vc-upgrade'"))
         ((package--review-p desc)
          (package-background--fail
           item "It needs your review, use `package-upgrade'")))
        (push item items)))
    (setf (package-background--run-items run)
          (package-background--sort (nreverse items)))))

(defun package-background--sort (items)
  "Return ITEMS with dependencies before the packages that need them."
  (let (seen sorted)
    (cl-labels ((visit (item)
                  (unless (memq item seen)
                    (push item seen)
                    (dolist (req (package-desc-reqs
                                  (package-background--item-desc item)))
                      (when-let* ((dep (cl-find (car req) items
                                                :key #'package-background--name)))
                        (visit dep)))
                    (push item sorted))))
      (mapc #'visit items))
    (nreverse sorted)))

(defun package-background--fail (item reason)
  "Record that ITEM cannot be installed because of REASON."
  (setf (package-background--item-state item) 'failed
        (package-background--item-reason item) reason)
  (package-background--log "%s: %s" (package-background--name item) reason))

(defun package-background--missing-dependency (run item)
  "Return the name of a package that ITEM needs but that failed in RUN.
A failure does not matter if the installed version is new enough."
  (cl-loop for (name version) in (package-desc-reqs
                                  (package-background--item-desc item))
           for dep = (package-background--find run name)
           when (and dep
                     (eq (package-background--item-state dep) 'failed)
                     (not (package-installed-p name version)))
           return name))

(defun package-background--pump (run)
  "Start the workers of RUN that can start now, or go on to installing."
  (let ((items (package-background--run-items run))
        (progress t))
    ;; Dependencies come first, so that one pass finds all failures
    ;; except those in a dependency cycle.
    (while progress
      (setq progress nil)
      (dolist (item items)
        (when (memq (package-background--item-state item) '(waiting fetched))
          (when-let* ((name (package-background--missing-dependency run item)))
            (package-background--fail item (format "It needs `%s'" name))
            (setq progress t)))))
    (while-let (((length< (package-background--run-processes run)
                          (package-background--max-workers)))
                (item (package-background--next run)))
      (if (eq (package-background--item-state item) 'waiting)
          (package-background--fetch run item)
        (package-background--compile run item)))
    (package-background--update-mode-line run)
    (when (cl-every (lambda (item)
                      (memq (package-background--item-state item)
                            '(compiled failed)))
                    items)
      (package-background--start-installing run))))

(defun package-background--next (run)
  "Return the item of RUN to work on next, or nil."
  (let ((items (package-background--run-items run)))
    (cl-flet ((in-state (state)
                (lambda (item) (eq (package-background--item-state item) state))))
      (or
       ;; Compile a package when its dependencies are compiled.
       (cl-find-if
        (lambda (item)
          (and (eq (package-background--item-state item) 'fetched)
               (cl-loop for (name) in (package-desc-reqs
                                       (package-background--item-desc item))
                        for dep = (package-background--find run name)
                        always (or (null dep)
                                   (memq (package-background--item-state dep)
                                         '(compiled failed))))))
        items)
       (cl-find-if (in-state 'waiting) items)
       ;; What is left depends on itself.
       (and (null (package-background--run-processes run))
            (cl-find-if (in-state 'fetched) items))))))

(defun package-background--fetch (run item)
  "Start a worker of RUN that downloads and unpacks ITEM."
  (setf (package-background--item-state item) 'fetching)
  (package-background--log "%s: downloading" (package-background--name item))
  (package-background--start-worker
   run 'package-background--work-fetch
   (list :desc (package-background--item-desc item))
   (lambda (result)
     (if (eq (car result) 'ok)
         (setf (package-background--item-state item) 'fetched)
       (package-background--fail item (cdr result)))
     (package-background--pump run))))

(defun package-background--dependencies (run item)
  "Return the packages to activate before ITEM is compiled.
The value is a list of items of RUN and, for packages that RUN does not
change, `package-desc' objects.  Dependencies come first."
  (let (seen result)
    (cl-labels
        ((visit (desc)
           (pcase-dolist (`(,name) (package-desc-reqs desc))
             (unless (memq name seen)
               (push name seen)
               (let* ((dep (package-background--find run name))
                      (staged (and dep (memq (package-background--item-state dep)
                                             '(fetched compiled installed))))
                      (installed (unless staged
                                   (package--get-activatable-pkg name))))
                 (cond
                  (staged (visit (package-background--item-desc dep))
                          (push dep result))
                  (installed (visit installed)
                             (push installed result))))))))
      (push (package-background--name item) seen)
      (visit (package-background--item-desc item)))
    (nreverse result)))

(defun package-background--compile (run item)
  "Start a worker of RUN that compiles ITEM in the staging directory."
  (let* ((dependencies (package-background--dependencies run item))
         (used (cl-remove-if-not #'package-background--item-p dependencies))
         ;; The worker must not find the versions that are being replaced.
         (replaced
          (cl-loop for i in (cons item used)
                   for old = (package-background--item-old i)
                   when (and old (stringp (package-desc-dir old)))
                   collect (file-name-as-directory
                            (expand-file-name (package-desc-dir old))))))
    (setf (package-background--item-state item) 'compiling
          (package-background--item-used item) used)
    (package-background--log "%s: compiling" (package-background--name item))
    (package-background--start-worker
     run 'package-background--work-compile
     (list :directory (package-background--stage-dir run item)
           :dependencies
           (mapcar (lambda (dep)
                     (if (package-background--item-p dep)
                         (package-background--stage-dir run dep)
                       (package-desc-dir dep)))
                   dependencies)
           :load-path (package-background--load-path replaced)
           :marker (file-name-nondirectory
                    (directory-file-name (package-background--run-staging run))))
     (lambda (result)
       (if (eq (car result) 'error)
           (package-background--fail item (cdr result))
         (package-background--log "%s: ready"
                                  (package-background--name item))
         (setf (package-background--item-state item) 'compiled
               (package-background--item-recompile item)
               (plist-get (cdr result) :recompile)
               (package-background--item-uncompiled item)
               (plist-get (cdr result) :uncompiled)))
       (package-background--pump run)))))

(defun package-background--load-path (replaced)
  "Return a `load-path' for a worker, without the directories REPLACED."
  (cl-loop for dir in load-path
           for name = (and dir (file-name-as-directory (expand-file-name dir)))
           when (and name (not (cl-some (lambda (old) (string-prefix-p old name))
                                        replaced)))
           collect (directory-file-name name)))


;;; Installing.  This part changes the state of the running Emacs.

(defconst package-background--gc-threshold (* 64 1024 1024)
  "Value of `gc-cons-threshold' during one step of the installation.")

(defun package-background--when-idle (run function)
  "Call FUNCTION at the next pause of the user, unless RUN is cancelled."
  (let ((deadline (time-add nil package-background-max-wait)))
    (cl-labels
        ((check ()
           (when (eq run package-background--current)
             (let ((idle (current-idle-time)))
               (if (or noninteractive
                       (time-less-p deadline nil)
                       (and idle
                            (not (time-less-p idle
                                              package-background-idle-delay))
                            ;; Do not change things during a question.
                            (zerop (minibuffer-depth))))
                   ;; Loading files makes much garbage.  Collect it
                   ;; once after the step, not several times during it.
                   (let ((gc-cons-threshold
                          (max gc-cons-threshold
                               package-background--gc-threshold)))
                     (package-background--protect run function))
                 (wait 0.1)))))
         (wait (delay)
           (setf (package-background--run-timer run)
                 (run-with-timer delay nil #'check))))
      ;; Even without a wait, let other events and redisplay go first.
      (wait 0.01))))

(defun package-background--start-installing (run)
  (setf (package-background--run-phase run) 'install)
  (package-background--when-idle
   run (lambda () (package-background--install-next run))))

(defun package-background--install-next (run)
  "Install one prepared package of RUN and schedule the next step."
  (let ((item (cl-find 'compiled (package-background--run-items run)
                       :key #'package-background--item-state)))
    (cond
     (item
      (condition-case err
          (package-background--install run item)
        (error (package-background--fail item (error-message-string err))))
      (package-background--update-mode-line run)
      (package-background--when-idle
       run (lambda () (package-background--install-next run))))
     (t (package-background--delete-next
         run
         (append
          (cl-loop for item in (package-background--run-items run)
                   when (and (eq (package-background--item-state item)
                                 'installed)
                             (package-background--item-delete-old item))
                   collect (package-background--item-old item))
          (package-background--to-delete run)))))))

(defun package-background--install (run item)
  "Move ITEM of RUN from the staging directory into place and activate it."
  (let* ((desc (package-background--item-desc item))
         (old (package-background--item-old item))
         (name (package-desc-name desc))
         (from (package-background--stage-dir run item))
         (to (expand-file-name (package-desc-full-name desc) package-user-dir))
         (inhibit-message t))
    ;; The user may have changed things while the workers ran.
    (unless (equal (and old (package-desc-full-name old))
                   (when-let* ((now (cadr (assq name (package--alist)))))
                     (package-desc-full-name now)))
      (error "The installed version changed in the meantime"))
    (when (file-exists-p to)
      (error "Directory `%s' already exists" to))
    (when-let* ((dep (cl-find 'failed (package-background--item-used item)
                              :key #'package-background--item-state)))
      (error "It was compiled with `%s', which was not installed"
             (package-background--name dep)))
    (rename-file from to)
    (when (file-exists-p (concat from ".signed"))
      (rename-file (concat from ".signed") (concat to ".signed") t))
    (let ((new (package-load-descriptor to)))
      ;; From here on the new version is installed, even if activating it
      ;; signals an error.
      (setf (package-background--item-state item) 'installed)
      (condition-case err
          (progn
            (package-activate-1 new 'reload 'deps)
            (when (bound-and-true-p package-native-compile)
              (package--native-compile-async new))
            (when (and (package-background--item-select item)
                       (not (package--user-selected-p name)))
              (package--save-selected-packages
               (cons name package-selected-packages))))
        (error
         (package-background--warn run "%s: %s" name
                                   (error-message-string err)))))
    (package-background--log "%s: installed %s" name
                             (package-version-join
                              (package-desc-version desc)))))

(defun package-background--to-delete (run)
  "Return the packages that the user marked for deletion in RUN.
Leave out a package if its new version could not be installed."
  (package--sort-by-dependence
   (cl-remove-if
    (lambda (desc)
      (when-let* ((item (package-background--find
                         run (package-desc-name desc))))
        (eq (package-background--item-state item) 'failed)))
    (package-background--run-delete run))))

(defun package-background--delete-next (run descs)
  "Delete the first of DESCS and schedule the next step of RUN."
  (if (null descs)
      (package-background--finish run)
    (let ((desc (car descs)))
      (condition-case err
          (package-background--delete run desc)
        (error (package-background--warn run "%s"
                                         (error-message-string err)))))
    (package-background--when-idle
     run (lambda () (package-background--delete-next run (cdr descs))))))

(defun package-background--delete (run desc)
  "Delete DESC, a replaced version or a package marked for deletion in RUN."
  (let ((marked (memq desc (package-background--run-delete run)))
        (replaced (package-background--find run (package-desc-name desc)))
        ;; The quickstart file is written once, at the end.
        (package-quickstart nil)
        (inhibit-message t))
    (when (or marked
              ;; Leave system packages alone, and what the user wants to keep.
              (and (file-in-directory-p (package-desc-dir desc)
                                        package-user-dir)
                   (not (package-matches-selector-p package-retention-policy
                                                    desc))))
      ;; Without FORCE, `package-delete' refuses to delete a dependency
      ;; or asks about it, although its new version is there.
      (package-delete desc (and (or replaced (not marked)) 'force) 'nosave))))

(defun package-background--warn (run format &rest args)
  (let ((text (apply #'format format args)))
    (push text (package-background--run-warnings run))
    (package-background--log "%s" text)))

(defun package-background--finish (run)
  "Do the work of RUN that needs the packages in their final place."
  (setf (package-background--run-phase run) 'finish)
  (package-background--update-mode-line run)
  (let ((pending 1))
    (cl-flet* ((done ()
                 (when (zerop (cl-decf pending))
                   (package-background--report run)))
               (start (function job what)
                 (cl-incf pending)
                 (package-background--start-worker
                  run function job
                  (lambda (result)
                    (when (eq (car result) 'error)
                      (package-background--warn run "%s: %s" what (cdr result)))
                    (done)))))
      (dolist (item (package-background--run-items run))
        (when (and (eq (package-background--item-state item) 'installed)
                   (package-background--item-recompile item))
          (when-let* ((desc (package-get-descriptor
                             (package-background--name item) 'installed)))
            (start 'package-background--work-compile
                   (list :directory (package-desc-dir desc)
                         :dependencies
                         (mapcar (lambda (dep)
                                   (package-desc-dir
                                    (if (package-background--item-p dep)
                                        (package-get-descriptor
                                         (package-background--name dep)
                                         'installed)
                                      dep)))
                                 (package-background--dependencies run item))
                         :load-path (package-background--load-path nil))
                   (package-desc-name desc)))))
      (when (or (cl-find 'installed (package-background--run-items run)
                         :key #'package-background--item-state)
                (package-background--run-delete run))
        ;; The old file names directories that may be gone.
        (let ((package-quickstart nil))
          (package--quickstart-maybe-refresh))
        (when package-quickstart
          (start 'package-background--work-quickstart nil "Quickstart file")))
      (done))))


;;; Ending

(defun package-background--report (run)
  "End RUN and tell the user what it did."
  (let ((items (package-background--run-items run))
        (warnings (package-background--run-warnings run))
        installed failed)
    (dolist (item items)
      (if (eq (package-background--item-state item) 'installed)
          (push item installed)
        (push item failed))
      (when-let* ((files (package-background--item-uncompiled item)))
        (package-background--log "%s: could not compile %s"
                                 (package-background--name item)
                                 (string-join files ", "))))
    (package-background--end run)
    (cl-flet ((names (items)
                (mapconcat (lambda (item)
                             (symbol-name (package-background--name item)))
                           (reverse items) ", ")))
      (message "%s%s%s"
               (if installed
                   (format "Installed in the background: %s." (names installed))
                 "No packages were installed.")
               (if failed (format "  Not installed: %s." (names failed)) "")
               (if (or failed warnings)
                   (format "  See %s." package-background--log-buffer)
                 "")))))

(defun package-background--end (run)
  "Stop the processes of RUN, and clean up."
  (when (eq run package-background--current)
    (setq package-background--current nil)
    (when (package-background--run-timer run)
      (cancel-timer (package-background--run-timer run)))
    (mapc #'delete-process (package-background--run-processes run))
    (ignore-errors
      (delete-directory (package-background--run-staging run) t))
    (remove-hook 'kill-emacs-hook #'package-background--kill-emacs)
    (package-background--update-mode-line nil)
    (run-hooks 'package-background-finished-hook)
    ;; Update the package menu, if there is one.
    (add-hook 'post-command-hook #'package-menu--post-refresh)))

(defun package-background--kill-emacs ()
  (when package-background--current
    (package-background--end package-background--current)))


;;; Refreshing

(defun package-background--refresh (run)
  "Refresh the archives in a worker of RUN, then upgrade all packages."
  (setf (package-background--run-phase run) 'refresh)
  (package-background--log "Refreshing the package archives")
  (package-background--update-mode-line run)
  (package-background--start-worker
   run 'package-background--work-refresh nil
   (lambda (result)
     (if (eq (car result) 'error)
         (progn
           (package-background--end run)
           (package-background--log "%s" (cdr result))
           (message "Cannot upgrade packages: %s" (cdr result)))
       (let ((plan (cdr result)))
         (dolist (archive (plist-get plan :missing))
           (package-background--warn
            run "Could not download archive `%s'" archive))
         (pcase-dolist (`(,name . ,reason) (plist-get plan :errors))
           (package-background--warn run "%s: %s" name reason))
         (package-background--read-contents
          run (plist-get plan :chunks) nil
          (lambda ()
            (if (null (plist-get plan :install))
                (let ((warnings (package-background--run-warnings run)))
                  (package-background--end run)
                  (message "No packages to upgrade%s"
                           (if warnings
                               (format ".  See %s."
                                       package-background--log-buffer)
                             "")))
              (package-background--set-items run (plist-get plan :install)
                                             (plist-get plan :upgrade))
              (setf (package-background--run-phase run) 'prepare)
              (package-background--pump run)))))))))

(defun package-background--read-contents (run files contents callback)
  "Set `package-archive-contents' from FILES, one file at a time.
CONTENTS is what was read so far.  Then call CALLBACK, unless RUN was
cancelled."
  (if files
      (let ((contents (nconc (package-background--read (car files)) contents)))
        (setf (package-background--run-timer run)
              (run-with-timer
               0.001 nil
               (lambda ()
                 (when (eq run package-background--current)
                   (package-background--protect
                    run
                    (lambda ()
                      (package-background--read-contents
                       run (cdr files) contents callback))))))))
    (setq package--old-archive-priorities package-archive-priorities
          package-archive-contents contents)
    (funcall callback)))


;;; Commands

(defun package-background--initialize ()
  (unless package--initialized
    (package-initialize t)))

;;;###autoload
(defun package-background-upgrade-all (&optional noconfirm)
  "Refresh the package archives and upgrade all packages in the background.
Other Emacs processes download, verify and compile the packages.  When
all are ready, they are installed one at a time when you pause.

Ask for confirmation first, unless NOCONFIRM is non-nil, and not again
when the upgradeable packages are known.  Packages that
`package-review-policy' wants you to review are left alone, and so are VC
packages.  See also `package-upgrade-all'."
  (interactive)
  (package-background--check-idle)
  (when (or noconfirm
            (y-or-n-p "Refresh and upgrade all packages in the background? "))
    (package-background--initialize)
    (let ((run (package-background--begin)))
      (package-background--protect
       run (lambda ()
             (package-background--refresh run)
             (message "Upgrading packages in the background..."))))))

(defun package-background--start (install upgrade delete)
  "Install the `package-desc' objects INSTALL in the background.
UPGRADE is a list of names whose old version is to be deleted, and DELETE
is a list of `package-desc' objects to delete at the end."
  (let ((run (package-background--begin)))
    (package-background--protect
     run (lambda ()
           (setf (package-background--run-delete run) delete
                 (package-background--run-phase run) 'prepare)
           (package-background--set-items run install upgrade)
           (package-background--pump run)
           (message "Installing packages in the background...")))))

;;;###autoload
(defun package-background-upgrade (name)
  "Upgrade the package NAME, a symbol, in the background.
This uses the archive contents that Emacs already has, as
`package-upgrade' does."
  (interactive
   (progn
     (package-background--check-idle)
     (list (intern (completing-read "Upgrade package in the background: "
                                    (package--upgradeable-packages t) nil t)))))
  (package-background--check-idle)
  (package-background--initialize)
  (let ((old (package-get-descriptor name 'installed))
        (new (package-get-descriptor name 'archive)))
    (when (and old (package-vc-p old))
      (user-error "Use `package-vc-upgrade' for VC packages"))
    (when (or (null new)
              (and old (not (version-list-< (package-desc-version old)
                                            (package-desc-version new)))))
      (user-error "Cannot upgrade `%s'" name))
    (package-background--start
     (package-compute-transaction (list new) (package-desc-reqs new))
     (list name) nil)))

(defun package-background-cancel ()
  "Stop upgrading packages in the background.
Packages that are already installed stay installed.  The others keep
their old version."
  (interactive)
  (unless package-background--current
    (user-error "No packages are being upgraded in the background"))
  (package-background--log "Cancelled")
  (package-background--end package-background--current)
  (message "Background package upgrade cancelled"))

(defun package-background-show-log ()
  "Show the output of the processes that upgrade packages."
  (interactive)
  (display-buffer (get-buffer-create package-background--log-buffer)))


;;; Use by the commands of package.el

(defun package-background--around-upgrade-all (upgrade-all &optional query)
  "Upgrade in the background if QUERY, else call UPGRADE-ALL.
QUERY is non-nil in interactive calls.  A Lisp program that calls
`package-upgrade-all' expects the packages to be there afterwards."
  (if query
      (package-background-upgrade-all)
    (funcall upgrade-all query)))

(defun package-background--around-transaction (perform install delete)
  "Do the menu transaction INSTALL and DELETE in the background.
Call PERFORM instead if there is nothing to install, or if the user wants
to review a package first."
  (package-background--check-idle)
  (let (transaction)
    (dolist (desc install)
      (unless (package-installed-p desc)
        (dolist (new (package-compute-transaction (list desc)
                                                  (package-desc-reqs desc)))
          (cl-pushnew new transaction :key #'package-desc-name))))
    (if (or (null transaction)
            (cl-some #'package--review-p transaction))
        (funcall perform install delete)
      (remove-overlays (point-min) (point-max) 'pkg-menu-ov t)
      (package-background--start transaction nil delete)
      ;; Keep the caller from saying that the operation is finished.
      t)))

;;;###autoload
(define-minor-mode package-background-mode
  "Make package commands do their work in the background.
This applies to \\[package-upgrade-all] and to
\\<package-menu-mode-map>\\[package-menu-execute] in the package menu.
Lisp programs that call these functions are not affected."
  :global t
  (if package-background-mode
      (progn
        (advice-add 'package-upgrade-all :around
                    #'package-background--around-upgrade-all)
        (advice-add 'package-menu--perform-transaction :around
                    #'package-background--around-transaction))
    (advice-remove 'package-upgrade-all
                   #'package-background--around-upgrade-all)
    (advice-remove 'package-menu--perform-transaction
                   #'package-background--around-transaction)))

(provide 'package-background)

;;; package-background.el ends here
