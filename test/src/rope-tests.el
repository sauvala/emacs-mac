;;; rope-tests.el --- Tests for rope buffer integration  -*- lexical-binding: t; -*-

;;; Commentary:
;; Tests for the rope text storage backend.
;; All tests are guarded with `(fboundp 'buffer-enable-rope)' so they
;; are no-ops when Emacs is built without --with-rope.

;;; Code:
(require 'ert)
(require 'cl-lib)

(ert-deftest rope-test-buffer-enable ()
  "Test enabling rope on an empty buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (should (eq (buffer-using-rope-p) nil))
    (buffer-enable-rope)
    (should (eq (buffer-using-rope-p) t))))

(ert-deftest rope-test-basic-insert-delete ()
  "Test basic insert and delete operations on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (should (eq (buffer-using-rope-p) t))
    ;; Insert text.
    (insert "Hello, world!")
    (should (string= (buffer-string) "Hello, world!"))
    (should (= (point-max) 14))
    ;; Delete some text.
    (goto-char (point-min))
    (delete-char 7)
    (should (string= (buffer-string) "world!"))
    ;; Insert at beginning.
    (goto-char (point-min))
    (insert "Goodbye, ")
    (should (string= (buffer-string) "Goodbye, world!"))
    ;; Replace range.
    (goto-char (point-min))
    (delete-char 8)
    (insert "Hi")
    (should (string= (buffer-string) "Hi world!"))))

(ert-deftest rope-test-multibyte ()
  "Test multibyte character handling in rope buffers."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    ;; Insert multibyte text.
    (insert "café")
    (should (string= (buffer-string) "café"))
    (should (= (point-max) 5))  ; 4 chars + 1 for BEG
    ;; Verify byte length is correct (é is 2 bytes in UTF-8).
    (should (= (position-bytes (point-max)) 6))  ; 5 bytes + 1 for BEG_BYTE
    ;; Insert more multibyte.
    (goto-char (point-max))
    (insert " naïve")
    (should (string= (buffer-string) "café naïve"))
    ;; Delete across multibyte boundary.
    (goto-char (point-min))
    (delete-char 4)  ; delete "café"
    (should (string= (buffer-string) " naïve"))))

(ert-deftest rope-test-position-conversion ()
  "Test char/byte position conversion in rope buffers."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    ;; Pure ASCII: charpos == bytepos.
    (insert "abcdef")
    (should (= (position-bytes 1) 1))
    (should (= (position-bytes 4) 4))
    (should (= (position-bytes 7) 7))
    ;; With multibyte: positions diverge.
    (erase-buffer)
    (insert "aéb")  ; a(1) é(2 bytes) b(1) = 4 bytes total
    (should (= (position-bytes 1) 1))   ; before 'a'
    (should (= (position-bytes 2) 2))   ; before 'é'
    (should (= (position-bytes 3) 4))   ; before 'b' (after 2-byte é)
    (should (= (position-bytes 4) 5)))) ; after 'b'

(ert-deftest rope-test-set-buffer-multibyte ()
  "Test toggling multibyte mode on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    ;; Start multibyte, insert ASCII.
    (insert "hello")
    (should (string= (buffer-string) "hello"))
    ;; Switch to unibyte.
    (set-buffer-multibyte nil)
    (should (string= (buffer-string) "hello"))
    ;; Switch back to multibyte.
    (set-buffer-multibyte t)
    (should (string= (buffer-string) "hello"))))

(ert-deftest rope-test-search-forward ()
  "Test search-forward on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "hello world hello")
    (goto-char (point-min))
    (should (search-forward "world" nil t))
    (should (= (point) 12))))

(ert-deftest rope-test-search-backward ()
  "Test search-backward on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "hello world hello")
    (goto-char (point-max))
    (should (search-backward "world" nil t))
    (should (= (point) 7))))

(ert-deftest rope-test-re-search ()
  "Test re-search-forward on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "foo123bar456")
    (goto-char (point-min))
    (should (re-search-forward "[0-9]+" nil t))
    (should (string= (match-string 0) "123"))))

(ert-deftest rope-test-looking-at ()
  "Test looking-at on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "hello")
    (goto-char (point-min))
    (should (looking-at "hel"))
    (should (not (looking-at "world")))))

(ert-deftest rope-test-find-newline ()
  "Test newline scanning on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "line1\nline2\nline3\n")
    (goto-char (point-min))
    ;; Forward search for newlines.
    (should (search-forward "\n" nil t))
    (should (= (point) 7))
    ;; Count lines.
    (should (= (count-lines (point-min) (point-max)) 3))))

(ert-deftest rope-test-line-number ()
  "Test line-number-at-pos on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "line1\nline2\nline3\n")
    (goto-char (point-min))
    (should (= (line-number-at-pos) 1))
    (forward-line 2)
    (should (= (line-number-at-pos) 3))))

(ert-deftest rope-test-current-column ()
  "Test current-column on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "hello world")
    (goto-char 7)
    (should (= (current-column) 6))))

(ert-deftest rope-test-display-count-lines ()
  "Test count-lines via display engine on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "a\nb\nc\nd\ne\n")
    (should (= (count-lines (point-min) (point-max)) 5))))

(ert-deftest rope-test-replace-regexp ()
  "Test replace-regexp-in-string equivalent via re-search + replace-match."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "cat dog cat")
    (goto-char (point-min))
    (while (re-search-forward "cat" nil t)
      (replace-match "bird"))
    (should (string= (buffer-string) "bird dog bird"))))

(ert-deftest rope-test-syntax-ppss ()
  "Test syntax-ppss on a rope buffer with Emacs Lisp."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (emacs-lisp-mode)
    (insert "(defun foo ()\n  \"docstring\"\n  (+ 1 2))")
    (goto-char (point-max))
    (let ((state (syntax-ppss)))
      (should (= (nth 0 state) 0)))))

(ert-deftest rope-test-skip-chars ()
  "Test skip-chars-forward/backward on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "abc123def")
    (goto-char (point-min))
    (should (= (skip-chars-forward "a-z") 3))
    (should (= (point) 4))
    (should (= (skip-chars-forward "0-9") 3))
    (should (= (point) 7))
    (goto-char (point-max))
    (should (= (skip-chars-backward "a-z") -3))
    (should (= (point) 7))))

(ert-deftest rope-test-skip-syntax ()
  "Test skip-syntax-forward/backward on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "hello world")
    (goto-char (point-min))
    (should (= (skip-syntax-forward "w") 5))
    (should (= (point) 6))))

;; A rope hands out its text in chunks of at most 128 bytes, and skipping
;; must not depend on where they end.
(ert-deftest rope-test-skip-syntax-properties ()
  "Test that skipping by syntax with text properties matches a gap buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (dolist (lookup '(t nil))
    (cl-flet ((skips (rope)
                (with-temp-buffer
                  (when rope (buffer-enable-rope))
                  (dotimes (_ 60) (insert "abc  d\u00e9f "))
                  (setq-local parse-sexp-lookup-properties lookup)
                  (let (result)
                    (dolist (pos (number-sequence 1 500 7))
                      (put-text-property pos (+ pos 2) 'syntax-table
                                         (if (cl-evenp pos) '(1) '(2))))
                    (dolist (fn '(skip-syntax-forward skip-syntax-backward))
                      (dolist (syntax '("w_" "^w" "-."))
                        (dotimes (i (buffer-size))
                          (goto-char (1+ i))
                          (push (list fn syntax i (funcall fn syntax))
                                result))))
                    result))))
      (should (equal (skips t) (skips nil))))))

(ert-deftest rope-test-insert-file-contents ()
  "Test insert-file-contents on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (let ((tmpfile (make-temp-file "rope-test")))
    (unwind-protect
        (progn
          (with-temp-file tmpfile
            (insert "test content\nline 2\n"))
          (with-temp-buffer
            (buffer-enable-rope)
            (insert-file-contents tmpfile)
            (should (string= (buffer-string) "test content\nline 2\n"))))
      (delete-file tmpfile))))

(ert-deftest rope-test-write-region ()
  "Test write-region on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (let ((tmpfile (make-temp-file "rope-test")))
    (unwind-protect
        (progn
          (with-temp-buffer
            (buffer-enable-rope)
            (insert "rope output\n")
            (write-region (point-min) (point-max) tmpfile))
          (with-temp-buffer
            (insert-file-contents tmpfile)
            (should (string= (buffer-string) "rope output\n"))))
      (delete-file tmpfile))))

(ert-deftest rope-test-upcase-region ()
  "Test upcase-region on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "hello")
    (upcase-region (point-min) (point-max))
    (should (string= (buffer-string) "HELLO"))))

(ert-deftest rope-test-downcase-region ()
  "Test downcase-region on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "HELLO WORLD")
    (downcase-region (point-min) (point-max))
    (should (string= (buffer-string) "hello world"))))

(ert-deftest rope-test-buffer-hash ()
  "Test buffer-hash on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "test content")
    (should (stringp (buffer-hash)))))

(ert-deftest rope-test-buffer-hash-consistency ()
  "Test that buffer-hash gives the same result for rope and gap buffers."
  (skip-unless (fboundp 'buffer-enable-rope))
  (let ((text "The quick brown fox jumps over the lazy dog.\n")
        hash-gap hash-rope)
    (with-temp-buffer
      (insert text)
      (setq hash-gap (buffer-hash)))
    (with-temp-buffer
      (buffer-enable-rope)
      (insert text)
      (setq hash-rope (buffer-hash)))
    (should (string= hash-gap hash-rope))))

(ert-deftest rope-test-buffer-line-statistics ()
  "Test buffer-line-statistics on a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "line1\nline2\nline3\n")
    (let ((stats (buffer-line-statistics)))
      ;; Should have 3 lines (3 newlines).
      (should (= (car stats) 3)))))

(ert-deftest rope-test-multibyte-conversion-preserves-state ()
  "Changing representation must preserve markers, overlays and properties."
  (skip-unless (fboundp 'buffer-enable-rope))
  (dolist (text '("hello" "aé😀z"))
    (let (results)
      (dolist (rope '(nil t))
        (with-temp-buffer
          (when rope (buffer-enable-rope))
          (insert text)
          (put-text-property 2 3 'test-property 'value)
          (goto-char 3)
          (let ((marker (copy-marker 3))
                (overlay (make-overlay 2 4)))
            (set-buffer-multibyte nil)
            (push (list (buffer-string) (point) (marker-position marker)
                        (overlay-start overlay) (overlay-end overlay)) results)
            (set-buffer-multibyte t)
            (push (list (buffer-string) (point) (marker-position marker)
                        (overlay-start overlay) (overlay-end overlay)) results))))
      (should (equal (nth 0 results) (nth 2 results)))
      (should (equal (nth 1 results) (nth 3 results))))))

(ert-deftest rope-test-unibyte-conversion-allows-binary-data ()
  "A converted rope buffer must accept arbitrary unibyte data."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "hello")
    (set-buffer-multibyte nil)
    (insert (unibyte-string #xff))
    (should (equal (buffer-string) (concat "hello" (unibyte-string #xff))))))

(ert-deftest rope-test-search-quit-restores-rope-state ()
  "Plain string search must restore rope state after a quit."
  (skip-unless (fboundp 'buffer-enable-rope))
  (let ((program (expand-file-name invocation-name invocation-directory))
        (code
         (prin1-to-string
          '(with-temp-buffer
             (buffer-enable-rope)
             (insert (make-string 200000 ?a))
             (goto-char (point-min))
             (unwind-protect
                 (let ((inhibit-quit nil))
                   (setq quit-flag t)
                   (search-forward "z" nil nil))
               (setq quit-flag nil)
               (princ (format "%S %S %S"
                              (buffer-using-rope-p)
                              (buffer-size)
                              (buffer-substring-no-properties
                               (point-min) (+ 11 (point-min))))))))))
    (with-temp-buffer
      (let ((status (call-process program nil t nil "--batch" "-Q"
                                  "--eval" code)))
        (should (= status 255))
        (should (string-match-p "t 200000 \"aaaaaaaaaaa\""
                                (buffer-string)))))))

(ert-deftest rope-test-regexp-search-after-narrowing ()
  "Regexp searches must read the current narrowing, not a stale copy."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (buffer-enable-rope)
    (insert "aaaa bbbb äöäö")
    (save-restriction
      (narrow-to-region 1 5)
      (goto-char (point-min))
      (should (looking-at "[a]")))
    ;; Same size, other region: the regexp path must not reuse "aaaa".
    (save-restriction
      (narrow-to-region 6 10)
      (goto-char (point-min))
      (should (looking-at "[b]"))
      (should (= (re-search-forward "[b]+" nil t) 10))
      (goto-char (point-min))
      (should-not (re-search-forward "[a]" nil t)))
    ;; Wider region that fits in the earlier allocation.
    (save-restriction
      (narrow-to-region 1 3)
      (goto-char (point-min))
      (should (re-search-forward "[a]" nil t)))
    (save-restriction
      (narrow-to-region 1 10)
      (goto-char (point-min))
      (should (= (re-search-forward "[b]+" nil t) 10)))
    ;; Multibyte text after an ASCII region of the same byte size.
    (save-restriction
      (narrow-to-region 11 13)
      (goto-char (point-min))
      (should (= (re-search-forward "^[äö]+" nil t) 13)))))

(provide 'rope-tests)
;;; rope-tests.el ends here

(ert-deftest rope-test-emacs-internal-characters ()
  "Ropes must accept Emacs characters outside standard UTF-8."
  (skip-unless (fboundp 'buffer-enable-rope))
  (let ((text (apply #'string '(#x80 #xff #xd800 #xffff #x10000 #x10ffff
                               #x110000 #x1fffff #x200000 #x3fff7f
                               #x3fff80 #x3fffff))))
    (with-temp-buffer
      (buffer-enable-rope)
      ;; Cross chunk boundaries as well as exercising each encoding.
      (dotimes (_ 40) (insert text))
      (should (equal (buffer-string) (apply #'concat (make-list 40 text))))
      (dotimes (i (length text))
        (should (= (char-after (+ 1 i)) (aref text i)))
        (should (= (position-bytes (+ 1 i))
                   (1+ (string-bytes (substring text 0 i))))))
      (delete-region 2 (+ 2 (length text)))
      (should (= (buffer-size) (* 39 (length text)))))))

(ert-deftest rope-test-enable-on-unibyte-buffer ()
  "Unibyte buffers should retain byte-oriented gap storage."
  (skip-unless (fboundp 'buffer-enable-rope))
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (should-not (buffer-enable-rope))
    (insert (unibyte-string #x80 #xff #xc3 #xa9))
    (should (= (buffer-size) 4))
    (should (= (char-after 4) #xa9))))

(defun rope-tests--gap-vs-rope (init fn)
  "Run FN in a gap buffer and in a rope buffer, both holding INIT.
Assert that both end in the same observable state."
  (let (states)
    (dolist (rope '(nil t))
      (with-temp-buffer
        (when rope (should (buffer-enable-rope)))
        (insert init)
        (set-buffer-modified-p nil)
        (funcall fn)
        (should (eq (buffer-using-rope-p) rope))
        (push (list (buffer-string) (buffer-size)
                    (position-bytes (point-max)) (point)
                    (buffer-modified-p))
              states)))
    (should (equal (car states) (cadr states)))))

(defconst rope-tests--table "aaa\n| a × b | c |\n|---|---|\n| −1 | Δ |\nzzz\n"
  "Multibyte pipe table between two plain lines.")

(defconst rope-tests--table-aligned "aaa\n|a×b|c|\n|---|---|\n|−1|Δ|\nzzz\n"
  "`rope-tests--table' with the cell padding removed.")

(defun rope-tests--replace-table (source-fn)
  "Replace the table in the current buffer via `replace-region-contents'.
SOURCE-FN receives a buffer holding the new table text and returns the
SOURCE argument to pass."
  (let ((beg 5) (end (- (point-max) 4))
        (src (generate-new-buffer "rope-tests-src")))
    (unwind-protect
        (progn
          (with-current-buffer src
            (insert (substring rope-tests--table-aligned 4 -4)))
          (goto-char end)
          (replace-region-contents beg end (funcall source-fn src))
          (should (equal (buffer-string) rope-tests--table-aligned)))
      (kill-buffer src))))

(ert-deftest rope-test-replace-region-contents-buffer-source ()
  "`replace-region-contents' with a buffer source must edit the rope."
  (skip-unless (fboundp 'buffer-enable-rope))
  (rope-tests--gap-vs-rope
   rope-tests--table
   (lambda () (rope-tests--replace-table #'identity))))

(ert-deftest rope-test-replace-region-contents-vector-source ()
  "`replace-region-contents' with a [BUFFER BEG END] source."
  (skip-unless (fboundp 'buffer-enable-rope))
  (rope-tests--gap-vs-rope
   rope-tests--table
   (lambda ()
     (rope-tests--replace-table
      (lambda (src)
        (with-current-buffer src
          (goto-char (point-min))
          (insert "xx")
          (goto-char (point-max))
          (insert "yy")
          (vector src 3 (- (point-max) 2))))))))

(ert-deftest rope-test-replace-region-contents-string-source ()
  "`replace-region-contents' with a string source."
  (skip-unless (fboundp 'buffer-enable-rope))
  (rope-tests--gap-vs-rope
   rope-tests--table
   (lambda ()
     (rope-tests--replace-table
      (lambda (src) (with-current-buffer src (buffer-string)))))))

(ert-deftest rope-test-replace-region-contents-rope-source ()
  "A gap buffer must be able to take its replacement from a rope buffer."
  (skip-unless (fboundp 'buffer-enable-rope))
  (rope-tests--gap-vs-rope
   rope-tests--table
   (lambda ()
     (let ((src (generate-new-buffer "rope-tests-src")))
       (unwind-protect
           (progn
             (with-current-buffer src
               (should (buffer-enable-rope))
               (insert (substring rope-tests--table-aligned 4 -4)))
             (replace-region-contents 5 (- (point-max) 4) src)
             (should (equal (buffer-string) rope-tests--table-aligned)))
         (kill-buffer src))))))

(ert-deftest rope-test-replace-match-unibyte-string ()
  "Replacing with a unibyte string must store raw bytes as characters."
  (skip-unless (fboundp 'buffer-enable-rope))
  (rope-tests--gap-vs-rope
   "a b é c"
   (lambda ()
     (goto-char (point-min))
     (re-search-forward "b")
     (replace-match (unibyte-string #x80 #xff) t t)
     (should (= (char-before) #x3fffff)))))

(ert-deftest rope-test-replace-region-contents-tree-sitter ()
  "Tree-sitter must see edits made by `replace-region-contents'."
  (skip-unless (and (fboundp 'buffer-enable-rope)
                    (treesit-available-p)
                    (treesit-language-available-p 'json)))
  (let (trees)
    (dolist (rope '(nil t))
      (with-temp-buffer
        (when rope (should (buffer-enable-rope)))
        (insert "[1, 2, {\"a\": 3}]")
        (let ((parser (treesit-parser-create 'json)))
          (treesit-parser-root-node parser)
          (let ((src (generate-new-buffer "rope-tests-src")))
            (unwind-protect
                (progn
                  (with-current-buffer src (insert "[1,2,{\"a\":3},4]"))
                  (replace-region-contents (point-min) (point-max) src))
              (kill-buffer src)))
          (let ((root (treesit-parser-root-node parser)))
            (should (= (treesit-node-end root) (point-max)))
            (push (treesit-node-string root) trees)))))
    (should (equal (car trees) (cadr trees)))
    (should-not (string-match-p "ERROR\\|MISSING" (car trees)))))
