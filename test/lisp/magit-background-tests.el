;;; magit-background-tests.el --- tests for magit-background.el  -*- lexical-binding: t; -*-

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

;; Magit is not part of Emacs, so these tests are skipped unless it is in
;; `load-path', with the packages that it needs:
;;
;;   make -C test lisp/magit-background-tests \
;;     EMACS_EXTRAOPT="-L .../magit/lisp -L .../transient/lisp ..."
;;
;; Also run them with packages from MELPA, which has magit-section in a
;; directory of its own.
;;
;; The test of Forge is skipped unless Forge and its dependencies are in
;; `load-path' too.  All tests use an empty Forge database of their own,
;; never that of the user.

;;; Code:

(require 'ert)
(require 'ert-x)
(require 'magit-background)
(require 'magit nil t)
(require 'forge nil t)

(defvar forge--buffer-topics-spec)
(defvar forge-database-file)
(defvar magit-create-buffer-hook)
(defvar magit-display-buffer-noselect)
(defvar magit-section-highlight-overlays)
(defvar magit-status-sections-hook)
(declare-function closql-insert "ext:closql" (db obj &optional replace))
(declare-function emacsql-close "ext:emacsql" (connection))
(declare-function forge--identify-repo "ext:forge-client"
                  (class host owner name))
(declare-function forge--object-id "ext:forge-core" (class &rest args))
(declare-function forge--topics-spec "ext:forge-topic" (&rest slots))
(declare-function forge-db "ext:forge-db" (&optional livep))
(declare-function forge-github-repository "ext:forge-github" (&rest slots))
(declare-function forge-sql "ext:forge-db" (sql &rest args))
(declare-function magit-get-mode-buffer "ext:magit-mode" (mode))
(declare-function magit-refresh "ext:magit-mode" ())
(declare-function magit-section-toggle "ext:magit-section" (section))
(declare-function magit-stage "ext:magit-apply" ())
(declare-function magit-status-setup-buffer "ext:magit-status"
                  (&optional directory))

(defun magit-background-tests--git (&rest args)
  (with-temp-buffer
    (unless (zerop (apply #'call-process "git" nil t nil args))
      (error "git %S: %s" args (buffer-string)))
    (buffer-string)))

(defun magit-background-tests--write (file &rest lines)
  (with-temp-file file
    (dolist (line lines) (insert line "\n"))))

(defun magit-background-tests--change ()
  "Make staged and unstaged changes and an untracked file."
  (magit-background-tests--write "a" "one" "two" "three räksmörgås" "four")
  (magit-background-tests--write "b" "1" "2" "new" "3")
  (magit-background-tests--git "add" "b")
  (magit-background-tests--write "untracked" "x"))

(defun magit-background-tests--forge-close ()
  "Close the database of Forge if it is open."
  (when-let* ((db (forge-db t)))
    (emacsql-close db)))

(defmacro magit-background-tests--with-repository (&rest body)
  "Run BODY in a new repository, with the mode turned on."
  (declare (indent 0) (debug t))
  `(progn
     (skip-unless (and (featurep 'magit) (executable-find "git")
                       (fboundp 'thread-set-preemptible)))
     (ert-with-temp-directory directory
       (let ((default-directory (file-truename directory))
             (process-environment
              (append '("GIT_AUTHOR_NAME=A" "GIT_AUTHOR_EMAIL=a@example.com"
                        "GIT_COMMITTER_NAME=A"
                        "GIT_COMMITTER_EMAIL=a@example.com"
                        ;; So that ages do not change during a test.
                        "GIT_AUTHOR_DATE=2020-01-01T00:00:00Z"
                        "GIT_COMMITTER_DATE=2020-01-01T00:00:00Z"
                        "GIT_CONFIG_GLOBAL=/dev/null")
                      process-environment)))
         (magit-background-tests--git "init" "-q")
         (magit-background-tests--write "a" "one" "two" "three")
         (magit-background-tests--write "b" "1" "2" "3")
         (magit-background-tests--git "add" ".")
         (magit-background-tests--git "commit" "-qm" "First commit")
         (when (featurep 'forge)
           (magit-background-tests--forge-close)
           (setq forge-database-file
                 (expand-file-name ".git/forge.sqlite")))
         (magit-background-mode 1)
         (unwind-protect
             (ert-with-message-capture messages
               (save-window-excursion ,@body)
               ;; Errors after the text was swapped in end up here.
               (should-not (string-search "Background job callback"
                                          messages)))
           (magit-background-mode -1)
           (when (featurep 'forge)
             (magit-background-tests--forge-close))
           (dolist (buffer (buffer-list))
             (when (with-current-buffer buffer (derived-mode-p 'magit-mode))
               (kill-buffer buffer))))))))

(defun magit-background-tests--open ()
  "Open the status buffer, wait until it is drawn, and select it."
  (magit-status-setup-buffer default-directory)
  (switch-to-buffer (magit-get-mode-buffer 'magit-status-mode))
  (should (magit-background-wait)))

(defun magit-background-tests--section (type &optional section)
  "Return the first section of TYPE."
  (let ((section (or section magit-root-section)))
    (if (eq (slot-value section 'type) type)
        section
      (seq-some (lambda (child) (magit-background-tests--section type child))
                (slot-value section 'children)))))

(defun magit-background-tests--state ()
  "Return all that a refresh produces in the current buffer."
  (let (sections)
    (named-let walk ((section magit-root-section))
      (push (list (magit-section-ident section)
                  (slot-value section 'hidden)
                  (mapcar (lambda (slot)
                            (let ((marker (slot-value section slot)))
                              (when (markerp marker)
                                (should (eq (marker-buffer marker)
                                            (current-buffer)))
                                (marker-position marker))))
                          '(start content end)))
            sections)
      (mapc #'walk (slot-value section 'children)))
    (list (magit-background-tests--text)
          sections
          (sort (mapcar (lambda (overlay)
                          (format "%S" (list (overlay-start overlay)
                                             (overlay-end overlay)
                                             (overlay-properties overlay))))
                        (overlays-in (point-min) (point-max)))
                #'string<)
          (point))))

(defun magit-background-tests--text ()
  "Return the text and its properties, except those that are objects."
  (let (runs (position (point-min)))
    (while (< position (point-max))
      (let* ((next (next-property-change position nil (point-max)))
             (properties (text-properties-at position)))
        (push (list (buffer-substring-no-properties position next)
                    (cl-loop for (name value) on properties by #'cddr
                             unless (eq name 'magit-section)
                             collect (cons name (format "%S" value))))
              runs)
        (setq position next)))
    (nreverse runs)))

(defun magit-background-tests--compare ()
  "Check that a background refresh produces what a normal one does."
  (let (normal)
    (let ((magit-background--foreground t)) (magit-refresh))
    (setq normal (magit-background-tests--state))
    (magit-refresh)
    (should magit-background--job)
    (should (magit-background-wait))
    (should (equal (magit-background-tests--state) normal))))

(ert-deftest magit-background-same-result ()
  "Both ways to refresh give the same text, sections and overlays."
  (magit-background-tests--with-repository
    (magit-background-tests--open)
    (magit-background-tests--compare)
    (magit-background-tests--change)
    (magit-background-tests--compare)
    ;; With a hunk that has to be painted, and point in it.
    (dolist (type '(file unstaged staged))
      (magit-section-show (magit-background-tests--section type)))
    (dolist (file (slot-value (magit-background-tests--section 'staged)
                              'children))
      (magit-section-show file))
    (magit-background-tests--compare)
    (goto-char (slot-value (magit-background-tests--section 'hunk) 'start))
    (forward-line 2)
    (magit-background-tests--compare)
    (magit-background-tests--git "commit" "-qm" "Second commit")
    (magit-background-tests--compare)))

(ert-deftest magit-background-first-time ()
  "A new buffer is drawn in the background too."
  (magit-background-tests--with-repository
    (magit-background-tests--change)
    (let ((repository default-directory) normal)
      (let ((magit-background--foreground t))
        (magit-background-tests--open)
        (setq normal (magit-background-tests--state))
        (kill-buffer))
      (magit-status-setup-buffer repository)
      (switch-to-buffer (magit-get-mode-buffer 'magit-status-mode))
      (should magit-background--job)
      (should-not magit-root-section)
      ;; This replaces the first refresh, but has to do what it would do.
      (magit-refresh)
      (should (magit-background-wait))
      (should (equal (magit-background-tests--state) normal)))
    (should (equal (length (seq-filter
                            (lambda (buffer)
                              (with-current-buffer buffer
                                (derived-mode-p 'magit-status-mode)))
                            (buffer-list)))
                   1))))

(ert-deftest magit-background-folds ()
  "Folds that the user changes during a refresh are kept."
  (magit-background-tests--with-repository
    (magit-background-tests--change)
    (magit-background-tests--open)
    (let ((hidden (slot-value (magit-background-tests--section 'unstaged)
                              'hidden)))
      (dotimes (_ 2)
        (magit-refresh)
        (magit-section-toggle (magit-background-tests--section 'unstaged))
        (setq hidden (not hidden))
        (should magit-background--job)
        (should (magit-background-wait))
        (should (eq (and (slot-value
                          (magit-background-tests--section 'unstaged)
                          'hidden)
                         t)
                    (and hidden t)))))))

(defvar magit-background-tests--ran nil)

(defun magit-background-tests--command ()
  (interactive)
  (setq magit-background-tests--ran (and (not magit-background--job) t)))

(defun magit-background-tests--run (command)
  "Run COMMAND as the command loop does."
  (let ((this-command command) (inhibit-quit t))
    (run-hooks 'pre-command-hook)
    (setq command this-command))
  (command-execute command))

(ert-deftest magit-background-commands ()
  "Moving does not wait for a refresh, other commands do."
  (magit-background-tests--with-repository
    (magit-background-tests--change)
    (magit-background-tests--open)
    ;; From the blank line above it to the heading.
    (goto-char (slot-value (magit-background-tests--section 'unstaged)
                           'start))
    (forward-line -1)
    (magit-refresh)
    (magit-background-tests--run 'next-line)
    (should magit-background--job)
    (setq magit-background-tests--ran nil)
    (magit-background-tests--run 'magit-background-tests--command)
    (should magit-background-tests--ran)
    (should (= (point) (slot-value (magit-background-tests--section
                                    'unstaged)
                                   'start)))
    ;; The blank line below the headers belongs to no section, and a
    ;; refresh leaves it.  A command that asks first may go on.
    (goto-char (point-min))
    (forward-line 1)
    (magit-refresh)
    (should-error (magit-background-tests--run
                   'magit-background-tests--command)
                  :type 'user-error)
    (goto-char (point-min))
    (forward-line 1)
    (magit-refresh)
    (put 'magit-background-tests--command 'transient--prefix t)
    (setq magit-background-tests--ran nil)
    (unwind-protect
        (magit-background-tests--run 'magit-background-tests--command)
      (put 'magit-background-tests--command 'transient--prefix nil))
    (should magit-background-tests--ran)))

(ert-deftest magit-background-movement-keys ()
  "The usual keys to move, scroll and fold do not wait."
  (magit-background-tests--with-repository
    (magit-background-tests--open)
    (dolist (key '( "n" "p" "M-n" "M-p" "^" "TAB" "C-n" "C-p" "<down>" "<up>"
                    "C-v" "M-v" "<next>" "<prior>" "M-<" "M->" "C-l"
                    "1" "2" "3" "4" "M-1"))
      (ert-info (key :prefix "Key: ")
        (should (memq (key-binding (kbd key))
                      magit-background-allowed-commands))))))

;; The Mac port binds these in a file that only its GUI loads, so read
;; the bindings from the source.
(ert-deftest magit-background-mac-gestures ()
  "The Mac port's wheel and trackpad commands do not wait."
  (skip-unless (locate-library "term/mac-win.el"))
  (let (commands)
    (with-temp-buffer
      (insert-file-contents (locate-library "term/mac-win.el"))
      (while (re-search-forward
              (rx bol "(global-set-key [" (* (not "]"))
                  (or "swipe-" "magnify-" "rotate-") (* (not "]"))
                  "] '" (group (+ (not ")"))))
              nil t)
        (push (intern (match-string 1)) commands))
      (goto-char (point-min))
      (while (re-search-forward
              (rx "(mouse-wheel--add-binding " (+ (not "'"))
                  "'" (group (+ (not ")"))))
              nil t)
        (push (intern (match-string 1)) commands)))
    (should (memq 'mac-mwheel-scroll commands))
    (should (memq 'mac-next-buffer commands))
    (dolist (command (delete-dups commands))
      (ert-info ((symbol-name command) :prefix "Command: ")
        (should (memq command magit-background-allowed-commands))))))

(ert-deftest magit-background-changed-hunk ()
  "A command does not act on a hunk that it did not see."
  (magit-background-tests--with-repository
    (magit-background-tests--change)
    (magit-background-tests--open)
    (let ((file (magit-background-tests--section
                 'file (magit-background-tests--section 'unstaged))))
      (magit-section-show file)
      (goto-char (slot-value (magit-background-tests--section 'hunk file)
                             'start)))
    (magit-background-tests--write "a" "one" "two" "three" "other")
    (magit-refresh)
    (should-error (magit-background-tests--run 'magit-stage)
                  :type 'user-error)
    (should (string-search "+other" (buffer-string)))
    (should-not (string-search "other"
                               (magit-background-tests--git
                                "diff" "--cached")))
    ;; Nor on a whole hunk when only some lines were selected.
    (magit-refresh)
    (let ((transient-mark-mode t))
      (goto-char (slot-value (magit-background-tests--section
                              'hunk (magit-background-tests--section
                                     'unstaged))
                             'content))
      (push-mark (pos-eol) t t)
      (should-error (magit-background-tests--run 'magit-stage)
                    :type 'user-error))
    ;; Now it is up to date.
    (deactivate-mark)
    (magit-refresh)
    (magit-background-tests--run 'magit-stage)
    (should (string-search "+other" (magit-background-tests--git
                                     "diff" "--cached")))
    (should (magit-background-wait))
    (should-not (magit-background-tests--section 'unstaged))))

(ert-deftest magit-background-replace-and-kill ()
  "A new refresh replaces the old one, and killing the buffer ends it."
  (magit-background-tests--with-repository
    (magit-background-tests--change)
    (magit-background-tests--open)
    (let ((buffer (current-buffer)) jobs)
      (dotimes (_ 5)
        (magit-refresh)
        (push magit-background--job jobs)
        (accept-process-output nil 0.01))
      (should (magit-background-wait))
      (should (eq (background-job-status (car jobs)) 'done))
      (dolist (job (cdr jobs))
        (should (memq (background-job-status job) '(done cancelled))))
      (magit-refresh)
      (push magit-background--job jobs)
      (kill-buffer buffer)
      (should (eq (background-job-status (car jobs)) 'cancelled))
      (let ((end (+ (float-time) 10)))
        (while (and (seq-some (lambda (job)
                                (buffer-live-p
                                 (background-job-work-buffer job)))
                              jobs)
                    (< (float-time) end))
          (accept-process-output nil 0.01)))
      (dolist (job jobs)
        (should-not (buffer-live-p (background-job-work-buffer job))))
      (should-not (file-exists-p ".git/index.lock")))))

(ert-deftest magit-background-lock ()
  "A refresh works, and leaves the index alone, while Git has it locked."
  (magit-background-tests--with-repository
    (magit-background-tests--change)
    (magit-background-tests--open)
    (let ((modified (lambda () (file-attribute-modification-time
                                (file-attributes ".git/index")))))
      ;; Make the index out of date, so that Git would like to write it.
      (set-file-times "a" 1000000000)
      (let ((before (funcall modified)))
        (magit-refresh)
        (should (magit-background-wait))
        (should (equal before (funcall modified)))))))

(ert-deftest magit-background-package-layouts ()
  "Magit is recognized in one directory, and in two as MELPA has it."
  (skip-unless (featurep 'magit))
  (let ((files (cl-loop for (file . _) in load-history
                        when (stringp file)
                        when (string-match-p "/magit-section\\.elc?\\'" file)
                        collect file))
        (symbol-file (symbol-function 'symbol-file)))
    (should files)
    (dolist (directory '("/elpa/magit-1/" "/elpa/magit-section-1/"))
      (cl-letf (((symbol-function 'symbol-file)
                 (lambda (symbol &rest args)
                   (when-let* ((file (apply symbol-file symbol args)))
                     (cond ((member file files)
                            (concat directory "magit-section.el"))
                           ((string-search "/magit" file)
                            (concat "/elpa/magit-1/"
                                    (file-name-nondirectory file)))
                           (t file))))))
        (dolist (hook '( magit-status-sections-hook
                         magit-status-headers-hook
                         magit-section-set-visibility-hook))
          (should-not (magit-background--foreign-function hook)))
        (let ((magit-status-sections-hook '(ignore)))
          (should (eq (magit-background--foreign-function
                       'magit-status-sections-hook)
                      'ignore)))))))

(defun magit-background-tests--fail ()
  (when magit-background--drawing
    (error "Only fails in the background"))
  (insert "Drawn normally\n"))

(ert-deftest magit-background-fall-back ()
  "Unknown sections, and errors, lead to a normal refresh."
  (magit-background-tests--with-repository
    (magit-background-tests--open)
    (let ((magit-status-sections-hook
           (append magit-status-sections-hook
                   '(magit-background-tests--fail))))
      (setq magit-background--reported nil)
      (ert-with-message-capture messages
        (dotimes (_ 2)
          (magit-refresh)
          (should-not magit-background--job)
          (should (string-search "Drawn normally" (buffer-string))))
        ;; The user is told why, once.
        (should (= (length (seq-filter
                            (lambda (line)
                              (string-search "magit-background-tests--fail"
                                             line))
                            (split-string messages "\n")))
                   1))))
    (let ((buffer (current-buffer)) (hook magit-status-sections-hook))
      (unwind-protect
          (cl-letf (((symbol-function
                      'magit-background--foreign-function)
                     #'ignore))
            ;; The thread does not see a `let' binding.
            (set-default-toplevel-value
             'magit-status-sections-hook
             (append hook '(magit-background-tests--fail)))
            (magit-refresh)
            (should magit-background--job)
            (should (magit-background-wait buffer))
            (should (string-search "Drawn normally" (buffer-string))))
        (set-default-toplevel-value 'magit-status-sections-hook hook)))))

;;; Forge

(defun magit-background-tests--forge-topics (count)
  "Let Forge track the current repository, with COUNT topics of each kind."
  (magit-background-tests--git "remote" "add" "origin"
                               "https://github.com/owner/name.git")
  (let* ((db (forge-db))
         (id (car (forge--identify-repo :stub "github.com" "owner" "name")))
         (repository (forge-github-repository
                      :id id :forge "github.com" :owner "owner" :name "name"
                      :apihost "api.github.com" :githost "github.com"
                      :remote "origin")))
    (closql-insert db repository)
    (eieio-oset repository 'condition :tracked)
    (eieio-oset repository 'discussions-p t)
    (forge-sql [:insert-into label :values $v1]
               (vector id "L" "bug" "d73a4a" "Broken"))
    (cl-loop
     for (class labels . slots) in
     '((forge-issue issue-label)
       (forge-pullreq pullreq-label :merged nil :base-ref "main"
                      :base-repo "owner/name" :head-ref "topic"
                      :head-repo "other/name" :draft-p nil)
       (forge-discussion discussion-label :category nil :answer nil))
     for offset from 1
     do (dotimes (i count)
          (let* ((number (+ (* 3 i) offset))
                 (topic (forge--object-id class repository number)))
            (closql-insert
             db (apply class :id topic :repository id :number number
                       :state 'open :status 'unread :author "someone"
                       :title (format "Räksmörgås %d" number)
                       :slug (format "#%d" number)
                       :created "2020-01-01T00:00:00Z"
                       :updated "2020-01-01T00:00:00Z"
                       :closed nil :locked-p nil :body "Text" slots))
            (forge-sql [:insert-into $i1 :values $v2]
                       labels (vector topic "L")))))))

(ert-deftest magit-background-forge ()
  "The sections of Forge are drawn in the background."
  (skip-unless (and (featurep 'forge) (sqlite-available-p)))
  (magit-background-tests--with-repository
    (magit-background-tests--forge-topics 20)
    (magit-background-tests--git "update-ref" "refs/remotes/origin/main"
                                 "HEAD")
    (magit-background-tests--change)
    (magit-background-tests--git "commit" "-qm" "Proposed change")
    ;; The commits of the newest pull request.
    (magit-background-tests--git "update-ref" "refs/pullreqs/59" "HEAD")
    (magit-background-tests--open)
    (magit-background-tests--compare)
    ;; Open the lists after a refresh in the background, which has put off
    ;; to draw their contents.
    (dolist (type '(pullreqs issues discussions))
      (let ((list (magit-background-tests--section type)))
        (should list)
        (magit-section-show list)
        (should (= (length (slot-value list 'children)) 20))))
    (should (string-search "Räksmörgås 59 bug" (buffer-string)))
    (magit-background-tests--compare)
    (let ((pullreq (magit-background-tests--section 'pullreq)))
      (magit-section-show pullreq)
      (should (magit-background-tests--section 'commit pullreq)))
    (magit-background-tests--compare)
    (should (magit-background-tests--section
             'commit (magit-background-tests--section 'pullreq)))
    ;; The filters are local to the buffer.
    (setq forge--buffer-topics-spec (forge--topics-spec :type 'issue :limit 5))
    (magit-background-tests--compare)
    (should-not (magit-background-tests--section 'pullreqs))
    (should (= (length (slot-value (magit-background-tests--section 'issues)
                                   'children))
               5))))

(ert-deftest magit-background-forge-redefinitions ()
  "The main thread does not see functions that Forge replaces for a moment."
  (skip-unless (and (featurep 'forge) (sqlite-available-p)))
  (magit-background-tests--with-repository
    (magit-background-tests--forge-topics 20)
    (magit-background-tests--open)
    (dolist (type '(pullreqs issues discussions))
      (magit-section-show (magit-background-tests--section type)))
    (let* ((functions '(eieio--full-class-object magit-cancel-section))
           (definitions (mapcar #'symbol-function functions))
           (count 0))
      (magit-refresh)
      (should magit-background--job)
      (while magit-background--job
        (accept-process-output nil 0.0001)
        (cl-incf count)
        (should (equal (mapcar #'symbol-function functions) definitions)))
      (should (> count 10)))))

(provide 'magit-background-tests)

;;; magit-background-tests.el ends here
