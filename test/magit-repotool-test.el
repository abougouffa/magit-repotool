;;; magit-repotool-test.el --- Tests for magit-repotool  -*- lexical-binding: t; -*-

;;; Commentary:

;; Unit tests use output captured from repo v2.74.  Integration tests
;; run only when the environment variable MAGIT_REPOTOOL_TEST_CLIENT
;; points to an initialized and synced repo client.

;;; Code:

(require 'ert)
(require 'magit-repotool)

(ert-deftest magit-repotool-test-parse-list ()
  (should (equal (magit-repotool--parse-list
                  "apps/bar : apps/bar\nlibfoo : core/libfoo\ntools/baz : tools/baz\n")
                 '(("apps/bar" . "apps/bar")
                   ("libfoo" . "core/libfoo")
                   ("tools/baz" . "tools/baz")))))

(ert-deftest magit-repotool-test-parse-status ()
  (let* ((out (concat
               "project apps/bar/                               branch topic-x\n"
               " A-\ta.c\n"
               "project libfoo/                                 branch topic-x [ahead 2, behind 1]\n"
               " -m\tREADME\n"
               " --\tnew.txt\n"
               " R-\told.c => new.c (95%)\n"
               "project tools/baz/                              (*** NO BRANCH ***)\n"
               " -m\tREADME\n"
               "\n"
               "project gone/\n"
               "  missing (run \"repo sync\")\n"))
         (ps (magit-repotool--parse-status out))
         (bar (nth 0 ps)) (foo (nth 1 ps)) (baz (nth 2 ps)) (gone (nth 3 ps)))
    (should (= (length ps) 4))
    (should (equal (magit-repotool-project-path bar) "apps/bar"))
    (should (equal (magit-repotool-project-branch bar) "topic-x"))
    (should (equal (magit-repotool-project-files bar) '(("A" "-" "a.c"))))
    (should (equal (magit-repotool-project-ahead foo) 2))
    (should (equal (magit-repotool-project-behind foo) 1))
    (should (= (length (magit-repotool-project-files foo)) 3))
    (should (equal (car (last (magit-repotool-project-files foo)))
                   '("R" "-" "old.c => new.c (95%)")))
    (should (magit-repotool-project-nobranch baz))
    (should-not (magit-repotool-project-branch baz))
    (should (magit-repotool-project-missing gone))))

(ert-deftest magit-repotool-test-parse-status-clean ()
  (should-not (magit-repotool--parse-status
               "nothing to commit (working directory clean)\n")))

(ert-deftest magit-repotool-test-parse-branches ()
  (should (equal (magit-repotool--parse-branches
                  (concat "*  topic-x                   | not in tools/baz\n"
                          " P feature/y                 | in:\n"
                          "                               libfoo\n"
                          "                               apps/bar\n"))
                 '("topic-x" "feature/y"))))

(ert-deftest magit-repotool-test-toplevel ()
  (let* ((root (make-temp-file "repotool" t))
         (sub (expand-file-name "a/b/" root)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".repo/manifests" root) t)
          (make-directory sub t)
          (should (equal (magit-repotool-toplevel sub)
                         (file-name-as-directory root)))
          (should-not (magit-repotool-toplevel temporary-file-directory)))
      (delete-directory root t))))

(ert-deftest magit-repotool-test-integration-overview ()
  (let ((client (getenv "MAGIT_REPOTOOL_TEST_CLIENT")))
    (skip-unless (and client (file-directory-p client)))
    (magit-repotool-status client)
    (should (derived-mode-p 'magit-repotool-mode))
    (should (> (hash-table-count magit-repotool--projects) 0))
    (should (string-match-p "Projects with changes or branches"
                            (buffer-string)))))

(provide 'magit-repotool-test)
;;; magit-repotool-test.el ends here
