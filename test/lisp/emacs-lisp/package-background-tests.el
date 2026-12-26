;;; package-background-tests.el --- Tests for package-background.el  -*- lexical-binding: t -*-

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

;; Each test makes a small package archive in a temporary directory and
;; upgrades from it with real worker processes.

;;; Code:

(require 'ert)
(require 'ert-x)
(require 'package-background)

(declare-function pbt-b-value "pbt-b" ())

(defvar pbt-archive nil "Directory of the package archive of a test.")
(defvar pbt-contents nil "Contents of that archive.")

(defun pbt-publish (name version reqs &rest body)
  "Put a package NAME with VERSION, REQS and the forms BODY in the archive."
  (let ((version-list (version-to-list version)))
    (with-temp-file (expand-file-name (format "%s-%s.el" name version)
                                      pbt-archive)
      (insert (format ";;; %s.el --- Test  -*- lexical-binding: t -*-\n" name)
              (format ";; Version: %s\n;; Package-Requires: %S\n;;; Code:\n"
                      version reqs))
      (dolist (form body)
        (if (stringp form) (insert form "\n") (prin1 form (current-buffer)))
        (insert "\n"))
      (insert (format "(provide '%s)\n;;; %s.el ends here\n" name name)))
    (setf (alist-get name pbt-contents)
          (vector version-list
                  (mapcar (lambda (req)
                            (list (car req) (version-to-list (cadr req))))
                          reqs)
                  "Test" 'single nil))
    (with-temp-file (expand-file-name "archive-contents" pbt-archive)
      (prin1 (cons 1 pbt-contents) (current-buffer)))))

(defmacro pbt-with-packages (&rest body)
  "Evaluate BODY with an empty archive and an empty package directory."
  (declare (indent 0) (debug t))
  `(ert-with-temp-directory root
     (let* ((pbt-archive (file-name-as-directory
                          (expand-file-name "archive" root)))
            (pbt-contents nil)
            (package-user-dir (expand-file-name "elpa" root))
            (user-emacs-directory (file-name-as-directory root))
            (package-directory-list nil)
            (package-gnupghome-dir (expand-file-name "gnupg" root))
            (package-quickstart-file (expand-file-name "quickstart.el" root))
            (package-quickstart nil)
            (package-archives `(("test" . ,pbt-archive)))
            (package-check-signature nil)
            (package-review-policy nil)
            (package-retention-policy nil)
            (package-selected-packages nil)
            (package-archive-contents nil)
            (package--initialized nil)
            (package-alist nil)
            (package-activated-list nil)
            (custom-file (expand-file-name "custom.el" root))
            (load-path load-path)
            (load-history load-history)
            (inhibit-message t))
       (make-directory pbt-archive)
       (make-directory package-user-dir)
       (unwind-protect
           (progn ,@body)
         (when package-background--current
           (package-background-cancel))
         ;; Let the next test load its own version.
         (dolist (feature '(pbt-a pbt-b pbt-c))
           (setq features (delq feature features)))))))

(defun pbt-install (&rest names)
  "Install the packages NAMES in the foreground."
  (package-initialize)
  (package-refresh-contents)
  (dolist (name names)
    (package-install name 'dont-select)))

(defun pbt-wait ()
  "Wait until the background transaction has ended."
  (with-timeout (60 (ert-fail "Background transaction did not end"))
    (while package-background--current
      (accept-process-output nil 0.02))))

(defun pbt-upgrade-all ()
  (package-background-upgrade-all t)
  (should package-background--current)
  (pbt-wait))

(defun pbt-installed ()
  "Return the sorted names of the directories of installed packages."
  (sort (cl-remove-if-not
         (lambda (file)
           (file-directory-p (expand-file-name file package-user-dir)))
         (directory-files package-user-dir nil "\\`[a-z.]*pbt-\\|\\`\\.back"))
        #'string<))

(defun pbt-log ()
  (with-current-buffer package-background--log-buffer (buffer-string)))

(ert-deftest package-background-upgrade-all ()
  "New versions replace old ones, also in the running Emacs."
  (pbt-with-packages
    (pbt-publish 'pbt-a "1.0" nil
                 '(defmacro pbt-a-value () 1))
    (pbt-publish 'pbt-b "1.0" '((pbt-a "1.0"))
                 '(require 'pbt-a)
                 '(defun pbt-b-value () (pbt-a-value)))
    (pbt-install 'pbt-b)
    (require 'pbt-b)
    (should (equal (pbt-b-value) 1))
    (pbt-publish 'pbt-a "2.0" nil
                 '(defmacro pbt-a-value () 2))
    ;; This also needs a package that was not installed.
    (pbt-publish 'pbt-c "1.0" nil '(defmacro pbt-c-value () 10))
    (pbt-publish 'pbt-b "2.0" '((pbt-a "2.0") (pbt-c "1.0"))
                 '(require 'pbt-a) '(require 'pbt-c)
                 '(defun pbt-b-value () (+ (pbt-c-value) (pbt-a-value))))
    (pbt-upgrade-all)
    (should (equal (pbt-installed) '("pbt-a-2.0" "pbt-b-2.0" "pbt-c-1.0")))
    (should (equal (pbt-b-value) 12))
    (should (file-exists-p (expand-file-name "pbt-b-2.0/pbt-b.elc"
                                             package-user-dir)))
    (should (equal (package-desc-version
                    (package-get-descriptor 'pbt-b 'installed))
                   '(2 0)))
    (should-not (memq 'package-background--mode-line global-mode-string))
    ;; Now there is nothing left to do.
    (pbt-upgrade-all)
    (should (equal (pbt-installed) '("pbt-a-2.0" "pbt-b-2.0" "pbt-c-1.0")))))

(ert-deftest package-background-failed-download ()
  "A failure keeps the old version, and that of packages that need it."
  (pbt-with-packages
    (pbt-publish 'pbt-a "1.0" nil)
    (pbt-publish 'pbt-b "1.0" '((pbt-a "1.0")))
    (pbt-publish 'pbt-c "1.0" '((pbt-a "1.0")))
    (pbt-install 'pbt-b 'pbt-c)
    (pbt-publish 'pbt-a "2.0" nil)
    (pbt-publish 'pbt-b "2.0" '((pbt-a "2.0")))
    (pbt-publish 'pbt-c "2.0" '((pbt-a "1.0")))
    (delete-file (expand-file-name "pbt-a-2.0.el" pbt-archive))
    (pbt-upgrade-all)
    (should (equal (pbt-installed) '("pbt-a-1.0" "pbt-b-1.0" "pbt-c-2.0")))
    (should (string-search "pbt-b: It needs `pbt-a'" (pbt-log)))))

(ert-deftest package-background-failed-refresh ()
  (pbt-with-packages
    (pbt-publish 'pbt-a "1.0" nil)
    (pbt-install 'pbt-a)
    (delete-file (expand-file-name "archive-contents" pbt-archive))
    (pbt-upgrade-all)
    (should (string-search "Could not download" (pbt-log)))
    ;; The old contents are still there.
    (should (file-exists-p (expand-file-name "archives/test/archive-contents"
                                             package-user-dir)))
    (should (equal (pbt-installed) '("pbt-a-1.0")))))

(ert-deftest package-background-bad-signature ()
  "Do not install a package whose signature is wrong."
  (skip-unless (executable-find "gpg"))
  (pbt-with-packages
    (let* ((resources (expand-file-name "package-resources/"
                                        (file-name-directory
                                         (directory-file-name
                                          (ert-resource-directory)))))
           (package-archives
            `(("test" . ,(expand-file-name "signed/" resources))))
           (package-check-signature 'allow-unsigned))
      (package-initialize)
      (package-import-keyring (expand-file-name "key.pub" resources))
      (package-refresh-contents)
      (package-background--start
       (list (package-get-descriptor 'signed-good 'archive)
             (package-get-descriptor 'signed-bad 'archive))
       nil nil)
      (pbt-wait)
      (should (package-desc-signed
               (package-get-descriptor 'signed-good 'installed)))
      (should-not (package-installed-p 'signed-bad)))))

(ert-deftest package-background-cancel ()
  "Cancelling before the installation leaves everything as it was."
  (pbt-with-packages
    (pbt-publish 'pbt-a "1.0" nil)
    (pbt-install 'pbt-a)
    (pbt-publish 'pbt-a "2.0" nil '(eval-when-compile (sleep-for 60)))
    (package-background-upgrade-all t)
    (should-error (package-background-upgrade-all t) :type 'user-error)
    (with-timeout (30 (ert-fail "Compilation did not start"))
      (while (not (string-search "pbt-a: compiling" (pbt-log)))
        (accept-process-output nil 0.02)))
    (let ((processes (package-background--run-processes
                      package-background--current)))
      (should processes)
      (package-background-cancel)
      (should-not (cl-some #'process-live-p processes)))
    (should-not package-background--current)
    (should (equal (pbt-installed) '("pbt-a-1.0")))))

(ert-deftest package-background-timeout ()
  "A worker that does not end does not keep others from being installed."
  (pbt-with-packages
    (pbt-publish 'pbt-a "1.0" nil)
    (pbt-publish 'pbt-b "1.0" nil)
    (pbt-install 'pbt-a 'pbt-b)
    (pbt-publish 'pbt-a "2.0" nil '(eval-when-compile (sleep-for 60)))
    (pbt-publish 'pbt-b "2.0" nil)
    (let ((package-background-worker-timeout 5))
      (pbt-upgrade-all))
    (should (equal (pbt-installed) '("pbt-a-1.0" "pbt-b-2.0")))
    (should (string-search "took too long" (pbt-log)))))

(ert-deftest package-background-question ()
  "A question in a worker fails instead of waiting for an answer."
  (pbt-with-packages
    (pbt-publish 'pbt-a "1.0" nil)
    (pbt-install 'pbt-a)
    (pbt-publish 'pbt-a "2.0" nil '(eval-when-compile (y-or-n-p "Well? ")))
    (pbt-upgrade-all)
    ;; As in package.el, a file that does not compile is still installed.
    (should (equal (pbt-installed) '("pbt-a-2.0")))
    (should (string-search "could not compile pbt-a.el" (pbt-log)))))

(ert-deftest package-background-changed-meanwhile ()
  "Do not install over a version that appeared while the workers ran."
  (pbt-with-packages
    (pbt-publish 'pbt-a "1.0" nil)
    (pbt-install 'pbt-a)
    (pbt-publish 'pbt-a "2.0" nil)
    (cl-letf* ((install (symbol-function
                         'package-background--start-installing))
               ((symbol-function 'package-background--start-installing)
                (lambda (run)
                  (package-delete (package-get-descriptor 'pbt-a 'installed)
                                  'force)
                  (funcall install run))))
      (pbt-upgrade-all))
    (should-not (pbt-installed))
    (should (string-search "changed in the meantime" (pbt-log)))))

(ert-deftest package-background-staging-directory-in-code ()
  "The staging directory does not remain in compiled files."
  (pbt-with-packages
    (pbt-publish 'pbt-a "1.0" nil)
    (pbt-install 'pbt-a)
    (pbt-publish 'pbt-a "2.0" nil
                 '(defconst pbt-a-directory
                    (eval-when-compile
                      (file-name-directory (macroexp-file-name)))))
    (pbt-upgrade-all)
    (should (file-exists-p (expand-file-name "pbt-a-2.0/pbt-a.elc"
                                             package-user-dir)))
    (load (expand-file-name "pbt-a-2.0/pbt-a.elc" package-user-dir) nil t)
    (should (file-equal-p (symbol-value 'pbt-a-directory)
                          (expand-file-name "pbt-a-2.0" package-user-dir)))))

(ert-deftest package-background-dependency-cycle ()
  (pbt-with-packages
    (pbt-publish 'pbt-a "1.0" nil)
    (pbt-publish 'pbt-b "1.0" nil)
    (pbt-install 'pbt-a 'pbt-b)
    (pbt-publish 'pbt-a "2.0" '((pbt-b "1.0")))
    (pbt-publish 'pbt-b "2.0" '((pbt-a "1.0")))
    (pbt-upgrade-all)
    (should (equal (pbt-installed) '("pbt-a-2.0" "pbt-b-2.0")))))

(ert-deftest package-background-review-policy ()
  "Leave packages alone that the user wants to review."
  (pbt-with-packages
    (pbt-publish 'pbt-a "1.0" nil)
    (pbt-publish 'pbt-b "1.0" nil)
    (pbt-install 'pbt-a 'pbt-b)
    (pbt-publish 'pbt-a "2.0" nil)
    (pbt-publish 'pbt-b "2.0" nil)
    (let ((package-review-policy '((package . pbt-a))))
      (pbt-upgrade-all))
    (should (equal (pbt-installed) '("pbt-a-1.0" "pbt-b-2.0")))))

(ert-deftest package-background-quickstart ()
  "The quickstart file names the new versions."
  (pbt-with-packages
    (pbt-publish 'pbt-a "1.0" nil)
    (pbt-install 'pbt-a)
    (pbt-publish 'pbt-a "2.0" nil)
    (let ((package-quickstart t))
      (pbt-upgrade-all))
    (should (file-exists-p (concat package-quickstart-file "c")))
    (with-temp-buffer
      (insert-file-contents package-quickstart-file)
      (should (search-forward "pbt-a-2.0" nil t))
      (goto-char (point-min))
      (should-not (search-forward "pbt-a-1.0" nil t)))))

(ert-deftest package-background-mode ()
  "The mode redirects the menu, but not calls from Lisp."
  (pbt-with-packages
    (pbt-publish 'pbt-a "1.0" nil)
    (pbt-publish 'pbt-b "1.0" nil)
    ;; Upgrading a package that another one needs must not ask anything.
    (pbt-publish 'pbt-c "1.0" '((pbt-a "1.0")))
    (pbt-install 'pbt-a 'pbt-b 'pbt-c)
    (pbt-publish 'pbt-a "2.0" nil)
    (unwind-protect
        (progn
          (package-background-mode)
          (package-refresh-contents)
          (save-window-excursion
            (package-show-package-list)
            (package-menu-mark-upgrades)
            (goto-char (point-min))
            (while (not (equal (package-desc-name (tabulated-list-get-id))
                               'pbt-b))
              (forward-line))
            (package-menu-mark-delete)
            (package-menu-execute 'noquery))
          (should package-background--current)
          (pbt-wait)
          (should (equal (pbt-installed) '("pbt-a-2.0" "pbt-c-1.0")))
          (pbt-publish 'pbt-a "3.0" nil)
          (package-upgrade-all)
          (should-not package-background--current)
          (should (equal (pbt-installed) '("pbt-a-3.0" "pbt-c-1.0"))))
      (package-background-mode -1)
      (when (get-buffer "*Packages*")
        (kill-buffer "*Packages*")))
    (should-not (advice-member-p #'package-background--around-upgrade-all
                                 'package-upgrade-all))))

(provide 'package-background-tests)

;;; package-background-tests.el ends here
