;;; magit-repotool.el --- Magit integration for Google's repo tool  -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;; Author: Abdelhak Bougouffa
;; Version: 0.1.0
;; Package-Requires: ((emacs "28.1") (magit "4.0.0") (magit-section "4.0.0") (transient "0.7.0") (with-editor "3.3.0"))
;; Keywords: git, tools, vc
;; URL: https://github.com/abougouffa/magit-repotool
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; This package integrates repo, the multiple Git repository tool
;; (https://gerrit.googlesource.com/git-repo/), with Magit.
;;
;; Entry points:
;;
;;   `magit-repotool-status'    Overview of a repo client checkout:
;;                              projects with local changes or topic
;;                              branches, and all manifest projects.
;;   `magit-repotool-dispatch'  Transient menu with all repo commands.
;;   `magit-repotool-integration-mode'
;;                              Global minor mode adding a "Repo:" header
;;                              to `magit-status' and "@" to `magit-dispatch'.
;;
;; Most commands act on a *scope*: the project at point, the projects
;; selected by the region in the overview buffer, or the current
;; project when invoked from a Magit buffer.  Without such a selection
;; they act on all projects.  Inside every transient, "=" toggles
;; between the selection and all projects.
;;
;; Long-running commands (sync, upload, init, ...) run asynchronously
;; in a comint buffer, so interactive prompts (for example the
;; confirmation asked by "repo upload") can be answered there.  The
;; editor that "repo upload" may open is handled by `with-editor'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'comint)
(require 'magit)
(require 'magit-section)
(require 'transient)
(require 'with-editor)

(declare-function grep-mode "grep" ())
(declare-function nxml-mode "nxml-mode" ())

;;; Options

(defgroup magit-repotool nil
  "Magit integration for the repo multiple repository tool."
  :group 'magit-extensions
  :prefix "magit-repotool-")

(defcustom magit-repotool-executable "repo"
  "The repo executable."
  :type 'string)

(defcustom magit-repotool-global-arguments '("--no-pager")
  "Global arguments passed to repo before the subcommand."
  :type '(repeat string))

(defcustom magit-repotool-overview-sections-hook
  '(magit-repotool-insert-overview-headers
    magit-repotool-insert-changed-projects
    magit-repotool-insert-all-projects)
  "Hook run to insert the sections of the repo overview buffer."
  :type 'hook
  :options '(magit-repotool-insert-overview-headers
             magit-repotool-insert-changed-projects
             magit-repotool-insert-all-projects))

(defcustom magit-repotool-overview-show-status t
  "Whether the overview runs \"repo status\" to show local changes.
On very large clients this may take a few seconds per refresh."
  :type 'boolean)

(defcustom magit-repotool-status-jobs nil
  "Number of parallel jobs for \"repo status\", or nil for repo's default."
  :type '(choice (const :tag "Default" nil) integer))

(defcustom magit-repotool-display-process-buffer t
  "Whether to display the process buffer when an async command starts.
Some commands (for example upload without --yes) require answering
prompts in that buffer."
  :type 'boolean)

(defcustom magit-repotool-refresh-after-process t
  "Whether to refresh overview and Magit status buffers after a command."
  :type 'boolean)

(defcustom magit-repotool-dispatch-key "@"
  "Key for the repo menu in `magit-dispatch'.
`magit-repotool-integration-mode' adds the menu under this key.
Changes take effect when the mode is re-enabled."
  :type 'string)

;;; Faces

(defface magit-repotool-path '((t :inherit magit-filename))
  "Face for project paths.")

(defface magit-repotool-name '((t :inherit magit-dimmed))
  "Face for project names when they differ from the path.")

(defface magit-repotool-branch '((t :inherit magit-branch-local))
  "Face for topic branches.")

(defface magit-repotool-no-branch '((t :inherit magit-dimmed :slant italic))
  "Face for projects that are not on a branch.")

(defface magit-repotool-warning '((t :inherit warning))
  "Face for warnings such as missing projects.")

(defface magit-repotool-index-status '((t :inherit magit-diffstat-added))
  "Face for the index (staged) column of a file status.")

(defface magit-repotool-worktree-status '((t :inherit magit-diffstat-removed))
  "Face for the worktree column of a file status.")

;;; Variables

(defvar-local magit-repotool--root nil
  "Root directory of the repo client associated with the current buffer.")
(put 'magit-repotool--root 'permanent-local t)

(defvar-local magit-repotool--projects nil
  "Hash table from project path to `magit-repotool-project' (overview).")

(defvar-local magit-repotool--path-width 0
  "Column width used to align project paths in the overview.")

(defvar-local magit-repotool--branch-width 0
  "Column width used to align branch descriptions in the overview.")

(defvar magit-repotool--project-cache (make-hash-table :test #'equal)
  "Cache of \"repo list\" results, keyed by client root.")

(defvar magit-repotool--context nil
  "Plist (:root ROOT :projects PATHS :captured PATHS) for the active transient.")

;;; Utilities

(defun magit-repotool--face (string face)
  "Return STRING with both `face' and `font-lock-face' set to FACE."
  (propertize string 'face face 'font-lock-face face))

(defun magit-repotool-toplevel (&optional directory)
  "Return the root of the repo client containing DIRECTORY, or nil.
The root is the directory containing \".repo/manifests\"."
  (when-let ((dir (locate-dominating-file
                   (expand-file-name (or directory default-directory))
                   (lambda (d)
                     (file-directory-p (expand-file-name ".repo/manifests" d))))))
    (file-name-as-directory (expand-file-name dir))))

(defun magit-repotool--root-or-error ()
  "Return the repo client root for the current buffer or signal an error."
  (or magit-repotool--root
      (magit-repotool-toplevel)
      (user-error "Not inside a repo client checkout")))

(defun magit-repotool--read-root ()
  "Return the current client root, asking for a directory if there is none."
  (or magit-repotool--root
      (magit-repotool-toplevel)
      (let ((dir (read-directory-name "Repo client: ")))
        (or (magit-repotool-toplevel dir)
            (user-error "%s is not inside a repo client checkout" dir)))))

(defun magit-repotool--argv (args &optional color)
  "Return the full repo argument list for ARGS.
COLOR is the value passed to --color (default \"never\")."
  (append magit-repotool-global-arguments
          (list (concat "--color=" (or color "never")))
          (flatten-tree args)))

(defun magit-repotool--environment ()
  "Return `process-environment' extended for running repo."
  (append '("TERM=dumb" "GIT_PAGER=cat" "PAGER=cat") process-environment))

(defun magit-repotool--call (root &rest args)
  "Run repo synchronously in ROOT with ARGS and return its standard output.
Signal an error, including repo's error output, if it fails."
  (let ((default-directory root)
        (process-environment (magit-repotool--environment))
        (argv (magit-repotool--argv args))
        (errfile (make-temp-file "magit-repotool")))
    (unwind-protect
        (with-temp-buffer
          (let ((exit (apply #'process-file magit-repotool-executable
                             nil (list t errfile) nil argv)))
            (unless (eq exit 0)
              (error "Command `repo %s' failed (%s): %s"
                     (string-join argv " ") exit
                     (string-trim
                      (with-temp-buffer
                        (insert-file-contents errfile)
                        (buffer-string)))))
            (buffer-string)))
      (delete-file errfile))))

(defun magit-repotool--lines (root &rest args)
  "Run repo in ROOT with ARGS and return its non-empty output lines."
  (split-string (apply #'magit-repotool--call root args) "\n" t))

;;; Projects

(cl-defstruct (magit-repotool-project
               (:constructor magit-repotool-project-create)
               (:copier nil))
  "A project of a repo client.
FILES is a list of (INDEX-STATUS WORKTREE-STATUS FILE) as printed
by \"repo status\"."
  path name branch nobranch ahead behind rebase missing files)

(defun magit-repotool--parse-list (output)
  "Parse OUTPUT of \"repo list\" into an alist (PATH . NAME)."
  (let (result)
    (dolist (line (split-string output "\n" t))
      (when (string-match "\\`\\(.+?\\) : \\(.+\\)\\'" line)
        (push (cons (match-string 1 line) (match-string 2 line)) result)))
    (nreverse result)))

(defun magit-repotool--parse-status (output)
  "Parse OUTPUT of \"repo status\" into a list of `magit-repotool-project'."
  (let (result current)
    (dolist (line (split-string output "\n"))
      (cond
       ((string-match "\\`project \\(.*?\\)/\\(?: +\\(.*?\\)\\)? *\\'" line)
        (let ((rest (match-string 2 line)))
          (setq current (magit-repotool-project-create
                         :path (match-string 1 line)))
          (push current result)
          (when rest
            (cond
             ((string-match-p "NO BRANCH" rest)
              (setf (magit-repotool-project-nobranch current) t))
             ((string-match "\\`branch \\(\\S-+\\)" rest)
              (setf (magit-repotool-project-branch current)
                    (match-string 1 rest))
              (when (string-match "ahead \\([0-9]+\\)" rest)
                (setf (magit-repotool-project-ahead current)
                      (string-to-number (match-string 1 rest))))
              (when (string-match "behind \\([0-9]+\\)" rest)
                (setf (magit-repotool-project-behind current)
                      (string-to-number (match-string 1 rest)))))))))
       ((null current))
       ((string-match "\\` \\([-A-Z]\\)\\([-a-z]\\)\t\\(.+\\)\\'" line)
        (setf (magit-repotool-project-files current)
              (nconc (magit-repotool-project-files current)
                     (list (list (match-string 1 line)
                                 (match-string 2 line)
                                 (match-string 3 line))))))
       ((string-match-p "\\`  missing " line)
        (setf (magit-repotool-project-missing current) t))
       ((string-match-p "rebase still in progress" line)
        (setf (magit-repotool-project-rebase current) t))))
    (nreverse result)))

(defun magit-repotool--parse-branches (output)
  "Parse OUTPUT of \"repo branches\" into a list of branch names."
  (let (result)
    (dolist (line (split-string output "\n" t))
      (when (string-match "\\`[ *][ pP] \\(\\S-+\\) +|" line)
        (push (match-string 1 line) result)))
    (nreverse result)))

(defun magit-repotool--cache-key (root)
  "Return a value that is modified whenever the manifest of ROOT is."
  (mapcar (lambda (file)
            (file-attribute-modification-time
             (file-attributes (expand-file-name file root))))
          '(".repo/manifest.xml" ".repo/project.list"
            ".repo/local_manifests" ".repo/manifests/.git/HEAD")))

(defun magit-repotool-project-alist (root &optional force)
  "Return the projects of ROOT as an alist (PATH . NAME).
The result of \"repo list\" is cached until the manifest changes or
FORCE is non-nil."
  (let ((key (magit-repotool--cache-key root))
        (cached (gethash root magit-repotool--project-cache)))
    (if (and cached (not force) (equal (car cached) key))
        (cdr cached)
      (let ((alist (magit-repotool--parse-list
                    (magit-repotool--call root "list"))))
        (puthash root (cons key alist) magit-repotool--project-cache)
        alist))))

(defun magit-repotool--status (root &optional projects)
  "Run \"repo status\" in ROOT (restricted to PROJECTS) and parse it."
  (magit-repotool--parse-status
   (magit-repotool--call root "status"
                         (and magit-repotool-status-jobs
                              (format "--jobs=%d" magit-repotool-status-jobs))
                         projects)))

(defun magit-repotool--collect-projects (root)
  "Return a hash table of all projects of ROOT with their status."
  (let ((table (make-hash-table :test #'equal)))
    (when magit-repotool-overview-show-status
      (dolist (p (magit-repotool--status root))
        (puthash (magit-repotool-project-path p) p table)))
    (pcase-dolist (`(,path . ,name) (magit-repotool-project-alist root))
      (let ((p (or (gethash path table)
                   (puthash path (magit-repotool-project-create :path path)
                            table))))
        (setf (magit-repotool-project-name p) name)))
    table))

(defun magit-repotool--project-interesting-p (project)
  "Return non-nil if PROJECT is modified, on a branch or has problems."
  (or (magit-repotool-project-files project)
      (magit-repotool-project-branch project)
      (magit-repotool-project-rebase project)
      (magit-repotool-project-missing project)))

(defun magit-repotool--project-path-for-directory (root &optional directory)
  "Return the path, relative to ROOT, of the project containing DIRECTORY."
  (when-let ((top (magit-toplevel directory)))
    (let ((rel (directory-file-name
                (file-relative-name (expand-file-name top) root))))
      (and (assoc rel (magit-repotool-project-alist root)) rel))))

(defun magit-repotool--read-project (root prompt &optional default)
  "Read a project path of ROOT with PROMPT, defaulting to DEFAULT."
  (let ((paths (mapcar #'car (magit-repotool-project-alist root))))
    (completing-read (if default (format "%s (default %s): " prompt default)
                       (concat prompt ": "))
                     paths nil t nil nil default)))

;;; Scope

(defun magit-repotool--section-project-path (section)
  "Return the project path of SECTION or of its enclosing project section."
  (while (and section (not (eq (oref section type) 'repotool-project)))
    (setq section (oref section parent)))
  (and section (oref section value)))

(defun magit-repotool--scope-at-point (root)
  "Return the project paths of ROOT selected at point, or nil for all."
  (cond
   ((derived-mode-p 'magit-repotool-mode)
    (or (delete-dups
         (delq nil (mapcar #'magit-repotool--section-project-path
                           (magit-region-sections
                            '(repotool-project repotool-file) t))))
        (when-let ((path (magit-repotool--section-project-path
                          (magit-current-section))))
          (list path))))
   ((derived-mode-p 'magit-repotool-process-mode 'magit-repotool-output-mode)
    nil)
   (t
    (when-let ((path (ignore-errors
                       (magit-repotool--project-path-for-directory root))))
      (list path)))))

(defun magit-repotool--capture-context ()
  "Remember root and scope for the transient being invoked."
  (unless (and magit-repotool--context
               transient-current-prefix
               (string-prefix-p
                "magit-repotool-"
                (symbol-name (oref transient-current-prefix command))))
    (let* ((root (magit-repotool--root-or-error))
           (projects (magit-repotool--scope-at-point root)))
      (setq magit-repotool--context
            (list :root root :projects projects :captured projects)))))

(defun magit-repotool--context ()
  "Return the context plist for the command being executed."
  (if (and transient-current-prefix magit-repotool--context)
      magit-repotool--context
    (let* ((root (magit-repotool--root-or-error))
           (projects (magit-repotool--scope-at-point root)))
      (list :root root :projects projects :captured projects))))

(defun magit-repotool--scope-description ()
  "Return a description of the current scope for transient headers."
  (let ((projects (plist-get magit-repotool--context :projects)))
    (concat (propertize "Scope: " 'face 'transient-heading)
            (cond ((null projects)
                   (propertize "all projects" 'face 'magit-repotool-branch))
                  ((<= (length projects) 3)
                   (propertize (string-join projects ", ")
                               'face 'magit-repotool-path))
                  (t (propertize (format "%d selected projects"
                                         (length projects))
                                 'face 'magit-repotool-path))))))

(transient-define-suffix magit-repotool-toggle-scope ()
  "Toggle between the selected projects and all projects."
  :transient t
  :description (lambda ()
                 (if (plist-get magit-repotool--context :projects)
                     "Act on all projects"
                   "Act on selected projects"))
  :inapt-if-not (lambda () (plist-get magit-repotool--context :captured))
  (interactive)
  (let ((ctx magit-repotool--context))
    (setq magit-repotool--context
          (plist-put ctx :projects
                     (if (plist-get ctx :projects)
                         nil
                       (plist-get ctx :captured))))))

;;; Process buffer (async commands)

(defvar magit-repotool-process-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map comint-mode-map)
    (define-key map (kbd "C-c C-k") #'magit-repotool-process-kill)
    map)
  "Keymap for `magit-repotool-process-mode'.")

(define-derived-mode magit-repotool-process-mode comint-mode "Repo-Process"
  "Major mode for buffers showing the output of repo commands.
Type input at the end of the buffer to answer prompts.

\\{magit-repotool-process-mode-map}"
  :group 'magit-repotool
  (setq-local comint-prompt-read-only nil)
  (add-hook 'comint-preoutput-filter-functions
            #'magit-repotool--strip-control-sequences nil t)
  (add-hook 'comint-output-filter-functions
            #'magit-repotool--carriage-motion nil t))

(defun magit-repotool--strip-control-sequences (string)
  "Remove terminal control sequences other than colors from STRING.
repo's progress meter uses erase-line sequences when run in a pty."
  (replace-regexp-in-string "\e\\[[0-9;?]*[ABCDJKhl]" "" string))

(defun magit-repotool--carriage-motion (_string)
  "Handle carriage-return characters in the last output like a terminal.
This makes repo's progress meter update in place."
  (when-let ((proc (get-buffer-process (current-buffer))))
    (comint-carriage-motion comint-last-output-start (process-mark proc))))

(defun magit-repotool--process-buffer (root &optional create)
  "Return the process buffer for ROOT, creating it if CREATE is non-nil."
  (let ((name (format "*magit-repotool-process: %s*"
                      (abbreviate-file-name (directory-file-name root)))))
    (if create (get-buffer-create name) (get-buffer name))))

(defun magit-repotool-process-buffer ()
  "Display the process buffer of the current repo client."
  (interactive)
  (let ((root (magit-repotool--root-or-error)))
    (pop-to-buffer (or (magit-repotool--process-buffer root)
                       (user-error "No repo commands have been run yet")))))

(defun magit-repotool-process-kill ()
  "Kill the repo process running in the current buffer."
  (interactive)
  (if-let ((proc (get-buffer-process (current-buffer))))
      (when (yes-or-no-p "Kill the running repo process? ")
        (interrupt-process proc))
    (user-error "No running process")))

(cl-defun magit-repotool--start (root args &key on-success (display t))
  "Run repo with ARGS asynchronously in ROOT.
Output goes to the process buffer of ROOT.  ON-SUCCESS is called
without arguments if the process exits with status 0.  If DISPLAY is
non-nil and `magit-repotool-display-process-buffer' too, show the
process buffer."
  (setq root (file-name-as-directory (expand-file-name root)))
  (let* ((buf (magit-repotool--process-buffer root t))
         (argv (magit-repotool--argv args "always")))
    (when (process-live-p (get-buffer-process buf))
      (user-error "A repo process is already running for %s (see %s)"
                  (abbreviate-file-name root) (buffer-name buf)))
    (with-current-buffer buf
      (unless (derived-mode-p 'magit-repotool-process-mode)
        (magit-repotool-process-mode))
      (setq default-directory root)
      (setq magit-repotool--root root)
      (let ((inhibit-read-only t))
        (goto-char (point-max))
        (unless (bobp) (insert "\n"))
        (insert (magit-repotool--face
                 (format "$ %s %s\n" magit-repotool-executable
                         (combine-and-quote-strings argv))
                 'magit-section-heading))))
    (let* ((default-directory root)
           (process-environment (magit-repotool--environment))
           (proc (with-editor* "GIT_EDITOR"
                   (make-process
                    :name (format "repo %s" (or (car args) ""))
                    :buffer buf
                    :command (cons magit-repotool-executable argv)
                    :connection-type 'pty
                    :file-handler t
                    :filter #'comint-output-filter
                    :sentinel #'magit-repotool--sentinel))))
      (set-marker (process-mark proc) (with-current-buffer buf (point-max)) buf)
      (process-put proc 'magit-repotool-root root)
      (process-put proc 'magit-repotool-on-success on-success)
      (process-put proc 'magit-repotool-command (car args))
      (when (and display magit-repotool-display-process-buffer)
        (display-buffer buf))
      (message "Running repo %s..." (car args))
      proc)))

(defun magit-repotool--sentinel (proc _event)
  "Sentinel for PROC started by `magit-repotool--start'."
  (when (memq (process-status proc) '(exit signal))
    (let* ((buf (process-buffer proc))
           (root (process-get proc 'magit-repotool-root))
           (command (process-get proc 'magit-repotool-command))
           (code (process-exit-status proc))
           (success (and (eq (process-status proc) 'exit) (zerop code))))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (save-excursion
              (goto-char (point-max))
              (insert (magit-repotool--face
                       (if success
                           (format "\n[repo %s finished]\n" command)
                         (format "\n[repo %s exited with status %s]\n"
                                 command code))
                       (if success 'success 'error)))))))
      (if success
          (message "repo %s finished" command)
        (message "repo %s failed (status %s), see %s"
                 command code (if (buffer-live-p buf) (buffer-name buf) "")))
      (when success
        (when-let ((fn (process-get proc 'magit-repotool-on-success)))
          (funcall fn)))
      (when magit-repotool-refresh-after-process
        (magit-repotool--refresh-buffers root)))))

(defun magit-repotool--refresh-buffers (root)
  "Refresh overview and Magit status buffers belonging to ROOT."
  (remhash root magit-repotool--project-cache)
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf) ; Refreshing a buffer can kill other ones (e.g. of finished processes)
      (with-current-buffer buf
        (cond
         ((and (derived-mode-p 'magit-repotool-mode)
               (equal magit-repotool--root root))
          (magit-repotool-refresh))
         ((and (derived-mode-p 'magit-status-mode)
               (string-prefix-p root (expand-file-name default-directory)))
          (ignore-errors (magit-refresh-buffer))))))))

;;; Output buffers (read-only results)

(defvar-local magit-repotool--output-spec nil
  "List (ROOT ARGS MODE) used to regenerate an output buffer.")
(put 'magit-repotool--output-spec 'permanent-local t)

(define-derived-mode magit-repotool-output-mode special-mode "Repo-Output"
  "Major mode for read-only output of repo commands."
  :group 'magit-repotool)

(defun magit-repotool--output-revert (&rest _)
  "Re-run the command that produced the current output buffer."
  (apply #'magit-repotool--show-output magit-repotool--output-spec))

(defun magit-repotool--show-output (root args &optional mode)
  "Run repo ARGS in ROOT and show the output in a dedicated buffer.
MODE is the major mode enabled once the command has finished."
  (let* ((name (format "*magit-repotool-%s: %s*" (car args)
                       (abbreviate-file-name (directory-file-name root))))
         (buf (get-buffer-create name))
         (default-directory root)
         (process-environment (magit-repotool--environment)))
    (when-let ((old (get-buffer-process buf)))
      (delete-process old))
    (with-current-buffer buf
      (magit-repotool-output-mode)
      (setq default-directory root)
      (setq magit-repotool--root root)
      (setq magit-repotool--output-spec (list root args mode))
      (let ((inhibit-read-only t))
        (erase-buffer)))
    (make-process
     :name (format "repo %s" (car args))
     :buffer buf
     :command (cons magit-repotool-executable (magit-repotool--argv args))
     :connection-type 'pipe
     :file-handler t
     :noquery t
     :filter (lambda (proc string)
               (when (buffer-live-p (process-buffer proc))
                 (with-current-buffer (process-buffer proc)
                   (let ((inhibit-read-only t))
                     (save-excursion
                       (goto-char (process-mark proc))
                       (insert string)
                       (set-marker (process-mark proc) (point)))))))
     :sentinel (lambda (proc _event)
                 (when (and (memq (process-status proc) '(exit signal))
                            (buffer-live-p (process-buffer proc)))
                   (with-current-buffer (process-buffer proc)
                     (when (and mode (not (eq mode 'magit-repotool-output-mode)))
                       (let ((inhibit-read-only t))
                         (funcall mode))
                       (read-only-mode 1))
                     (setq-local revert-buffer-function
                                 #'magit-repotool--output-revert)
                     (goto-char (point-min)))
                   (unless (zerop (process-exit-status proc))
                     (message "repo %s exited with status %s"
                              (car args) (process-exit-status proc))))))
    (display-buffer buf)))

;;; Overview buffer

(defvar magit-repotool-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map magit-section-mode-map)
    (define-key map (kbd "g") #'magit-repotool-refresh)
    (define-key map (kbd "RET") #'magit-repotool-visit)
    (define-key map (kbd "?") #'magit-repotool-dispatch)
    (define-key map (kbd "h") #'magit-repotool-dispatch)
    (define-key map (kbd "$") #'magit-repotool-process-buffer)
    (define-key map (kbd "I") #'magit-repotool-init)
    (define-key map (kbd "F") #'magit-repotool-sync)
    (define-key map (kbd "P") #'magit-repotool-upload)
    (define-key map (kbd "d") #'magit-repotool-download)
    (define-key map (kbd "b") #'magit-repotool-branch)
    (define-key map (kbd "r") #'magit-repotool-rebase)
    (define-key map (kbd "!") #'magit-repotool-forall)
    (define-key map (kbd "i") #'magit-repotool-info)
    (define-key map (kbd "o") #'magit-repotool-overview)
    (define-key map (kbd "D") #'magit-repotool-diff)
    (define-key map (kbd "m") #'magit-repotool-manifest)
    (define-key map (kbd "G") #'magit-repotool-grep)
    (define-key map (kbd "x") #'magit-repotool-prune)
    map)
  "Keymap for `magit-repotool-mode'.")

(define-derived-mode magit-repotool-mode magit-section-mode "Repo"
  "Major mode for the overview of a repo client checkout.

\\{magit-repotool-mode-map}"
  :group 'magit-repotool
  (setq-local revert-buffer-function
              (lambda (&rest _) (magit-repotool-refresh)))
  (setq-local magit-section-initial-visibility-alist
              '((repotool-projects . hide))))

(defun magit-repotool--overview-buffer (root)
  "Return the overview buffer for ROOT, creating it if needed."
  (let ((name (format "magit-repotool: %s"
                      (abbreviate-file-name (directory-file-name root)))))
    (or (get-buffer name)
        (with-current-buffer (get-buffer-create name)
          (magit-repotool-mode)
          (setq default-directory root)
          (setq magit-repotool--root root)
          (current-buffer)))))

;;;###autoload
(defun magit-repotool-status (&optional directory)
  "Show the overview of the repo client containing DIRECTORY.
Interactively, use the current directory, asking for one if it is
not inside a repo client or if a prefix argument is given."
  (interactive
   (list (and (or current-prefix-arg
                  (not (or magit-repotool--root (magit-repotool-toplevel))))
              (read-directory-name "Repo client: "))))
  (let* ((root (if directory
                   (or (magit-repotool-toplevel directory)
                       (user-error "%s is not inside a repo client" directory))
                 (magit-repotool--root-or-error)))
         (buf (magit-repotool--overview-buffer root)))
    (with-current-buffer buf (magit-repotool-refresh))
    (pop-to-buffer-same-window buf)))

(defun magit-repotool-refresh ()
  "Refresh the current repo overview buffer."
  (interactive)
  (unless (derived-mode-p 'magit-repotool-mode)
    (user-error "Not in a repo overview buffer"))
  (let* ((root magit-repotool--root)
         (default-directory root)
         (section (magit-current-section))
         (ident (and section (magit-section-ident section)))
         (line (and section (count-lines (oref section start) (point))))
         (projects (magit-repotool--collect-projects root))
         (inhibit-read-only t))
    (setq magit-repotool--projects projects)
    (setq magit-repotool--path-width
          (let ((w 0))
            (maphash (lambda (path _) (setq w (max w (length path))))
                     projects)
            w))
    (setq magit-repotool--branch-width
          (let ((w 0))
            (maphash (lambda (_ p)
                       (setq w (max w (length (magit-repotool--branch-string p)))))
                     projects)
            w))
    (erase-buffer)
    (magit-insert-section (repotool-root)
      (magit-run-section-hook 'magit-repotool-overview-sections-hook))
    (if-let ((s (and ident (magit-get-section ident))))
        (progn (goto-char (oref s start))
               (forward-line (or line 0)))
      (goto-char (point-min)))
    (when (fboundp 'magit-section-update-highlight)
      (magit-section-update-highlight))))

(defun magit-repotool--sorted-projects (&optional predicate)
  "Return the overview projects sorted by path, filtered by PREDICATE."
  (let (result)
    (maphash (lambda (_ p)
               (when (or (null predicate) (funcall predicate p))
                 (push p result)))
             magit-repotool--projects)
    (sort result (lambda (a b) (string< (magit-repotool-project-path a)
                                        (magit-repotool-project-path b))))))

(defun magit-repotool--manifest-info (root)
  "Return (URL . BRANCH) of the manifest repository of ROOT."
  (let ((default-directory (expand-file-name ".repo/manifests/" root)))
    (ignore-errors
      (let* ((remote (or (magit-get "branch.default.remote") "origin"))
             (url (magit-get "remote" remote "url"))
             (merge (magit-get "branch.default.merge")))
        (cons url (and merge (string-remove-prefix "refs/heads/" merge)))))))

(defun magit-repotool-insert-overview-headers ()
  "Insert header lines describing the repo client."
  (let* ((root magit-repotool--root)
         (manifest (magit-repotool--manifest-info root))
         (all (magit-repotool--sorted-projects))
         (dirty (cl-count-if #'magit-repotool-project-files all))
         (branched (cl-count-if #'magit-repotool-project-branch all)))
    (magit-insert-section (repotool-headers)
      (insert (format "%-11s%s\n" "Client:"
                      (magit-repotool--face (abbreviate-file-name root)
                                            'magit-repotool-path)))
      (when (car manifest)
        (insert (format "%-11s%s%s\n" "Manifest:" (car manifest)
                        (if (cdr manifest)
                            (concat " " (magit-repotool--face
                                         (cdr manifest) 'magit-branch-remote))
                          ""))))
      (insert (format "%-11s%d" "Projects:" (length all)))
      (when magit-repotool-overview-show-status
        (insert (format ", %d with local changes, %d on topic branches"
                        dirty branched)))
      (insert "\n\n"))))

(defun magit-repotool--branch-string (project)
  "Return a short description of the branch state of PROJECT."
  (let ((branch (magit-repotool-project-branch project))
        (ahead (magit-repotool-project-ahead project))
        (behind (magit-repotool-project-behind project)))
    (cond
     ((magit-repotool-project-missing project)
      (magit-repotool--face "missing (run repo sync)" 'magit-repotool-warning))
     (branch
      (concat (magit-repotool--face branch 'magit-repotool-branch)
              (cond ((and ahead behind) (format " [ahead %d, behind %d]" ahead behind))
                    (ahead (format " [ahead %d]" ahead))
                    (behind (format " [behind %d]" behind))
                    (t ""))))
     ((magit-repotool-project-nobranch project)
      (magit-repotool--face "(no branch)" 'magit-repotool-no-branch))
     (t ""))))

(defun magit-repotool--insert-project (project)
  "Insert a section for PROJECT."
  (let* ((path (magit-repotool-project-path project))
         (name (magit-repotool-project-name project))
         (files (magit-repotool-project-files project))
         (dir (expand-file-name path magit-repotool--root)))
    (magit-insert-section (repotool-project path)
      (magit-insert-heading
        (concat (magit-repotool--face (string-pad path magit-repotool--path-width)
                                      'magit-repotool-path)
                "  "
                (string-pad (magit-repotool--branch-string project)
                            magit-repotool--branch-width)
                (if (and name (not (equal name path)))
                    (concat "  " (magit-repotool--face name 'magit-repotool-name))
                  "")
                (if files
                    (magit-repotool--face (format "  (%d %s)" (length files)
                                                  (if (cdr files) "changes" "change"))
                                          'magit-dimmed)
                  "")))
      (when (magit-repotool-project-rebase project)
        (insert (magit-repotool--face
                 "    prior sync failed; rebase still in progress\n"
                 'magit-repotool-warning)))
      (pcase-dolist (`(,index ,worktree ,file) files)
        (let ((target (if (string-match " => \\(.*\\) ([0-9]+%)\\'" file)
                          (match-string 1 file)
                        file)))
          (magit-insert-section (repotool-file (expand-file-name target dir))
            (insert "    "
                    (magit-repotool--face index 'magit-repotool-index-status)
                    (magit-repotool--face worktree 'magit-repotool-worktree-status)
                    "  "
                    (magit-repotool--face file 'magit-filename)
                    "\n")))))))

(defun magit-repotool-insert-changed-projects ()
  "Insert projects that are modified, on topic branches or broken."
  (when-let ((projects (magit-repotool--sorted-projects
                        #'magit-repotool--project-interesting-p)))
    (magit-insert-section (repotool-changed)
      (magit-insert-heading t "Projects with changes or branches")
      (mapc #'magit-repotool--insert-project projects)
      (insert "\n"))))

(defun magit-repotool-insert-all-projects ()
  "Insert all projects of the manifest (collapsed by default)."
  (let ((projects (magit-repotool--sorted-projects)))
    (magit-insert-section (repotool-projects)
      (magit-insert-heading (format "All projects (%d)" (length projects)))
      (magit-insert-section-body
        (mapc #'magit-repotool--insert-project projects)
        (insert "\n")))))

(defun magit-repotool--visit-project (path)
  "Show the Magit status buffer of project PATH."
  (magit-status-setup-buffer
   (file-name-as-directory (expand-file-name path magit-repotool--root))))

(defun magit-repotool-visit ()
  "Visit the file or project at point."
  (interactive)
  (magit-section-case
    (repotool-file (find-file (oref it value)))
    (repotool-project (magit-repotool--visit-project (oref it value)))
    (t (user-error "Nothing to visit here"))))

;;; Commands: sync

(transient-define-prefix magit-repotool-sync ()
  "Synchronize projects with the manifest (repo sync)."
  :man-page "repo-sync"
  [:description magit-repotool--scope-description
                ("=" magit-repotool-toggle-scope)]
  ["Arguments"
   ("-c" "Fetch current branch only" "--current-branch")
   ("-d" "Detach projects to manifest revision" "--detach")
   ("-l" "Local only (no fetch)" "--local-only")
   ("-n" "Network only (no checkout)" "--network-only")
   ("-r" "Rebase local commits" "--rebase")
   ("-t" "Do not fetch tags" "--no-tags")
   ("-p" "Prune deleted remote refs" "--prune")
   ("-o" "Only fetch when revision changed" "--optimized-fetch")
   ("-F" "Stop at first error" "--fail-fast")
   ("-s" "Force sync (overwrite git dirs)" "--force-sync")
   ("-R" "Remove dirty obsolete projects" "--force-remove-dirty")
   ("-S" "Smart sync from manifest server" "--smart-sync")
   ("-j" "Jobs" "--jobs=" :reader transient-read-number-N+)
   ("-g" "Groups" "--groups=")
   ("-m" "Manifest file" "--manifest-name=")
   ("-x" "Retry fetches" "--retry-fetches=" :reader transient-read-number-N+)]
  ["Sync"
   ("F" "Sync" magit-repotool-sync-run)]
  (interactive)
  (magit-repotool--capture-context)
  (transient-setup 'magit-repotool-sync))

(defun magit-repotool-sync-run (args)
  "Run \"repo sync\" with ARGS on the current scope."
  (interactive (list (transient-args 'magit-repotool-sync)))
  (let ((ctx (magit-repotool--context)))
    (magit-repotool--start (plist-get ctx :root)
                           (list "sync" args (plist-get ctx :projects)))))

;;; Commands: upload

(transient-define-prefix magit-repotool-upload ()
  "Upload changes for code review (repo upload)."
  :man-page "repo-upload"
  [:description magit-repotool--scope-description
                ("=" magit-repotool-toggle-scope)]
  ["Arguments"
   ("-c" "Current branch only" "--cbr")
   ("-n" "Dry run" "--dry-run")
   ("-y" "Answer yes to all prompts" "--yes")
   ("-w" "Work in progress" "--wip")
   ("-r" "Ready for review" "--ready")
   ("-p" "Private" "--private")
   ("-B" "Use branch name as topic" "-t")
   ("-e" "Do not send emails" "--no-emails")
   ("-V" "Skip pre-upload hooks" "--no-verify")
   ("-i" "Ignore untracked files" "--ignore-untracked-files")]
  ["Options"
   ("-t" "Topic" "--topic=")
   ("-h" "Hashtags" "--hashtag=")
   ("-l" "Labels" "--label=")
   ("-R" "Reviewers" "--reviewers=")
   ("-C" "CC" "--cc=")
   ("-d" "Destination branch" "--dest=")
   ("-b" "Upload branch" "--branch=")
   ("-o" "Push option" "--push-option=")
   ("-D" "Patchset description" "--patchset-description=")]
  ["Upload"
   ("P" "Upload" magit-repotool-upload-run)]
  (interactive)
  (magit-repotool--capture-context)
  (transient-setup 'magit-repotool-upload))

(defun magit-repotool-upload-run (args)
  "Run \"repo upload\" with ARGS on the current scope."
  (interactive (list (transient-args 'magit-repotool-upload)))
  (let ((ctx (magit-repotool--context)))
    (magit-repotool--start (plist-get ctx :root)
                           (list "upload" args (plist-get ctx :projects)))))

;;; Commands: branches

(transient-define-prefix magit-repotool-branch ()
  "Start, abandon and inspect topic branches."
  [:description magit-repotool--scope-description
                ("=" magit-repotool-toggle-scope)]
  ["Arguments for start"
   ("-r" "Start from revision" "--rev=")
   ("-H" "Start from HEAD" "--head")]
  [["Branch"
    ("s" "Start branch" magit-repotool-start)
    ("c" "Checkout branch" magit-repotool-checkout)]
   ["Remove"
    ("k" "Abandon branch" magit-repotool-abandon)
    ("K" "Abandon all branches" magit-repotool-abandon-all)
    ("x" "Prune merged branches" magit-repotool-prune)]
   ["Show"
    ("b" "Branches" magit-repotool-branches)
    ("o" "Overview of unmerged branches" magit-repotool-overview)]]
  (interactive)
  (magit-repotool--capture-context)
  (transient-setup 'magit-repotool-branch))

(defun magit-repotool--branch-names (root projects)
  "Return the topic branch names of PROJECTS (all if nil) in ROOT."
  (magit-repotool--parse-branches
   (magit-repotool--call root "branches" projects)))

(defun magit-repotool--read-branch (prompt root projects)
  "Read an existing topic branch of PROJECTS in ROOT with PROMPT."
  (let ((branches (magit-repotool--branch-names root projects)))
    (unless branches
      (user-error "No topic branches in %s"
                  (if projects (string-join projects ", ") "this client")))
    (completing-read prompt branches nil t nil nil (car branches))))

(defun magit-repotool-start (branch args)
  "Start topic BRANCH on the current scope, with ARGS."
  (interactive
   (list (magit-read-string-ns "Start branch")
         (transient-args 'magit-repotool-branch)))
  (let* ((ctx (magit-repotool--context))
         (projects (plist-get ctx :projects)))
    (magit-repotool--start (plist-get ctx :root)
                           (list "start" branch
                                 (cl-remove-if-not
                                  (lambda (a) (string-match-p "\\`--\\(rev\\|head\\)" a))
                                  args)
                                 (or projects "--all"))
                           :display nil)))

(defun magit-repotool-checkout (branch)
  "Checkout topic BRANCH in the current scope."
  (interactive
   (let ((ctx (magit-repotool--context)))
     (list (magit-repotool--read-branch "Checkout branch: "
                                        (plist-get ctx :root)
                                        (plist-get ctx :projects)))))
  (let ((ctx (magit-repotool--context)))
    (magit-repotool--start (plist-get ctx :root)
                           (list "checkout" branch (plist-get ctx :projects))
                           :display nil)))

(defun magit-repotool-abandon (branch)
  "Abandon (delete) topic BRANCH in the current scope."
  (interactive
   (let ((ctx (magit-repotool--context)))
     (list (magit-repotool--read-branch "Abandon branch: "
                                        (plist-get ctx :root)
                                        (plist-get ctx :projects)))))
  (let ((ctx (magit-repotool--context)))
    (when (yes-or-no-p (format "Abandon branch %s in %s? " branch
                               (or (plist-get ctx :projects) "all projects")))
      (magit-repotool--start (plist-get ctx :root)
                             (list "abandon" branch (plist-get ctx :projects))
                             :display nil))))

(defun magit-repotool-abandon-all ()
  "Abandon all topic branches in the current scope."
  (interactive)
  (let ((ctx (magit-repotool--context)))
    (when (yes-or-no-p (format "Abandon ALL branches in %s? "
                               (or (plist-get ctx :projects) "all projects")))
      (magit-repotool--start (plist-get ctx :root)
                             (list "abandon" "--all" (plist-get ctx :projects))
                             :display nil))))

(defun magit-repotool-prune ()
  "Prune (delete) already merged topic branches in the current scope."
  (interactive)
  (let ((ctx (magit-repotool--context)))
    (magit-repotool--start (plist-get ctx :root)
                           (list "prune" (plist-get ctx :projects)))))

(defun magit-repotool-branches ()
  "Show the topic branches of the current scope."
  (interactive)
  (let ((ctx (magit-repotool--context)))
    (magit-repotool--show-output (plist-get ctx :root)
                                 (list "branches" (plist-get ctx :projects)))))

(defun magit-repotool-overview ()
  "Show an overview of unmerged topic branches (repo overview)."
  (interactive)
  (let ((ctx (magit-repotool--context)))
    (magit-repotool--show-output (plist-get ctx :root)
                                 (list "overview" (plist-get ctx :projects)))))

;;; Commands: rebase

(transient-define-prefix magit-repotool-rebase ()
  "Rebase topic branches onto their upstream (repo rebase)."
  :man-page "repo-rebase"
  [:description magit-repotool--scope-description
                ("=" magit-repotool-toggle-scope)]
  ["Arguments"
   ("-i" "Interactive (single project only)" "--interactive")
   ("-f" "Force rebase" "--force-rebase")
   ("-n" "No fast-forward" "--no-ff")
   ("-a" "Autosquash" "--autosquash")
   ("-s" "Auto stash" "--auto-stash")
   ("-m" "Rebase onto manifest revision" "--onto-manifest")
   ("-F" "Stop at first error" "--fail-fast")]
  ["Rebase"
   ("r" "Rebase" magit-repotool-rebase-run)]
  (interactive)
  (magit-repotool--capture-context)
  (transient-setup 'magit-repotool-rebase))

(defun magit-repotool-rebase-run (args)
  "Run \"repo rebase\" with ARGS on the current scope."
  (interactive (list (transient-args 'magit-repotool-rebase)))
  (let ((ctx (magit-repotool--context)))
    (when (and (member "--interactive" args)
               (/= (length (plist-get ctx :projects)) 1))
      (user-error "Interactive rebase requires exactly one project"))
    (magit-repotool--start (plist-get ctx :root)
                           (list "rebase" args (plist-get ctx :projects)))))

;;; Commands: download

(transient-define-prefix magit-repotool-download ()
  "Download a change from the review server (repo download)."
  :man-page "repo-download"
  ["Arguments"
   ("-c" "Cherry-pick instead of checkout" "--cherry-pick")
   ("-x" "Record origin when cherry-picking" "--record-origin")
   ("-r" "Revert instead of checkout" "--revert")
   ("-f" "Fast-forward only" "--ff-only")
   ("-b" "Create new branch" "--branch=")]
  ["Download"
   ("d" "Download change" magit-repotool-download-run)]
  (interactive)
  (magit-repotool--capture-context)
  (transient-setup 'magit-repotool-download))

(defun magit-repotool-download-run (project change args)
  "Download CHANGE (NUMBER[/PATCHSET]) into PROJECT with ARGS."
  (interactive
   (let* ((ctx (magit-repotool--context))
          (projects (plist-get ctx :projects)))
     (list (if (= (length projects) 1)
               (car projects)
             (magit-repotool--read-project (plist-get ctx :root) "Project"
                                           (car projects)))
           (let ((c (read-string "Change number[/patchset]: ")))
             (unless (string-match-p "\\`[0-9]+\\(/[0-9]+\\)?\\'" c)
               (user-error "Invalid change: %s" c))
             c)
           (transient-args 'magit-repotool-download))))
  (magit-repotool--start (plist-get (magit-repotool--context) :root)
                         (list "download" args project change)))

;;; Commands: forall

(transient-define-prefix magit-repotool-forall ()
  "Run a shell command in each project (repo forall)."
  :man-page "repo-forall"
  [:description magit-repotool--scope-description
                ("=" magit-repotool-toggle-scope)]
  ["Arguments"
   ("-p" "Show project headers" "-p")
   ("-e" "Abort on errors" "--abort-on-errors")
   ("-m" "Ignore missing checkouts" "--ignore-missing")
   ("-v" "Verbose (show stderr)" "--verbose")
   ("-g" "Groups" "--groups=")]
  ["Run"
   ("!" "Shell command" magit-repotool-forall-run)
   ("g" "Git command" magit-repotool-forall-git)]
  (interactive)
  (magit-repotool--capture-context)
  (transient-setup 'magit-repotool-forall))

(defun magit-repotool-forall-run (command args)
  "Run shell COMMAND with ARGS in each project of the current scope.
The environment variables REPO_PROJECT, REPO_PATH, REPO_REMOTE,
REPO_LREV and REPO_RREV are available to COMMAND."
  (interactive (list (read-shell-command "repo forall -c: ")
                     (transient-args 'magit-repotool-forall)))
  (let ((ctx (magit-repotool--context)))
    (magit-repotool--start (plist-get ctx :root)
                           (list "forall" (plist-get ctx :projects) args
                                 "-c" command))))

(defun magit-repotool-forall-git (command args)
  "Run git COMMAND with ARGS in each project of the current scope."
  (interactive (list (concat "git " (read-string "repo forall -c git "))
                     (transient-args 'magit-repotool-forall)))
  (magit-repotool-forall-run command args))

;;; Commands: info, diff, manifest, grep

(defun magit-repotool-info ()
  "Show manifest branch, revisions and local branches (repo info)."
  (interactive)
  (let ((ctx (magit-repotool--context)))
    (magit-repotool--show-output (plist-get ctx :root)
                                 (list "info" (plist-get ctx :projects)))))

(defun magit-repotool-diff ()
  "Show the working tree diff of the current scope in `diff-mode'.
This runs \"repo diff --absolute\" so file names are relative to the
client root."
  (interactive)
  (let ((ctx (magit-repotool--context)))
    (magit-repotool--show-output (plist-get ctx :root)
                                 (list "diff" "--absolute"
                                       (plist-get ctx :projects))
                                 #'diff-mode)))

(transient-define-prefix magit-repotool-manifest ()
  "Show or save the manifest (repo manifest)."
  :man-page "repo-manifest"
  ["Arguments"
   ("-u" "Suppress upstream revision" "--suppress-upstream-revision")
   ("-d" "Suppress destination branch" "--suppress-dest-branch")
   ("-L" "Ignore local manifests" "--no-local-manifests")]
  ["Manifest"
   ("m" "Show manifest" magit-repotool-manifest-show)
   ("r" "Show manifest pinned to HEAD" magit-repotool-manifest-show-pinned)
   ("w" "Save pinned manifest to file" magit-repotool-manifest-save)]
  (interactive)
  (magit-repotool--capture-context)
  (transient-setup 'magit-repotool-manifest))

(defun magit-repotool-manifest-show (args)
  "Show the manifest, with ARGS."
  (interactive (list (transient-args 'magit-repotool-manifest)))
  (magit-repotool--show-output (plist-get (magit-repotool--context) :root)
                               (list "manifest" args) #'nxml-mode))

(defun magit-repotool-manifest-show-pinned (args)
  "Show the manifest with revisions pinned to each project's HEAD, with ARGS."
  (interactive (list (transient-args 'magit-repotool-manifest)))
  (magit-repotool--show-output (plist-get (magit-repotool--context) :root)
                               (list "manifest" "--revision-as-HEAD" args)
                               #'nxml-mode))

(defun magit-repotool-manifest-save (file args)
  "Write a manifest pinned to each project's HEAD to FILE, with ARGS."
  (interactive (list (expand-file-name
                      (read-file-name "Save snapshot manifest to: " nil nil nil
                                      "snapshot.xml"))
                     (transient-args 'magit-repotool-manifest)))
  (magit-repotool--start (plist-get (magit-repotool--context) :root)
                         (list "manifest" "--revision-as-HEAD"
                               (concat "--output-file="
                                       (file-local-name file))
                               args)
                         :display nil))

(defun magit-repotool-grep (pattern)
  "Search for PATTERN across the projects of the current scope (repo grep)."
  (interactive (list (read-string "repo grep: " (thing-at-point 'symbol t))))
  (require 'grep)
  (let* ((ctx (magit-repotool--context))
         (default-directory (plist-get ctx :root))
         (command (mapconcat #'shell-quote-argument
                             (cons magit-repotool-executable
                                   (magit-repotool--argv
                                    (list "grep" "-n" "-e" pattern
                                          (plist-get ctx :projects))))
                             " ")))
    (compilation-start command #'grep-mode)))

;;; Commands: init

(transient-define-prefix magit-repotool-init ()
  "Initialize a repo client (repo init)."
  :man-page "repo-init"
  ["Manifest"
   ("-u" "Manifest URL" "--manifest-url=")
   ("-b" "Manifest branch" "--manifest-branch=")
   ("-m" "Manifest file" "--manifest-name=")
   ("-g" "Groups" "--groups=")
   ("-S" "Standalone manifest" "--standalone-manifest")]
  ["Checkout"
   ("-c" "Fetch current branch only" "--current-branch")
   ("-t" "Do not fetch tags" "--no-tags")
   ("-P" "Partial clone" "--partial-clone")
   ("-B" "No clone bundles" "--no-clone-bundle")
   ("-l" "Enable Git LFS" "--git-lfs")
   ("-s" "Use superproject" "--use-superproject")
   ("-M" "Create a mirror" "--mirror")
   ("-a" "Archive (no working trees)" "--archive")
   ("-w" "Use git worktrees" "--worktree")
   ("=d" "Clone depth" "--depth=" :reader transient-read-number-N+)
   ("=D" "Manifest depth" "--manifest-depth=" :reader transient-read-number-N+)
   ("=f" "Clone filter" "--clone-filter=")
   ("=r" "Reference mirror" "--reference=")]
  ["repo itself"
   ("=R" "repo URL" "--repo-url=")
   ("=V" "repo revision" "--repo-rev=")]
  ["Initialize"
   ("I" "Initialize new client in directory..." magit-repotool-init-run)
   ("r" "Re-initialize current client" magit-repotool-reinit)])

(defun magit-repotool-init-run (directory args)
  "Run \"repo init\" with ARGS in DIRECTORY and show the result."
  (interactive
   (list (read-directory-name "Initialize repo client in: ")
         (transient-args 'magit-repotool-init)))
  (let ((dir (file-name-as-directory (expand-file-name directory))))
    (when-let ((existing (magit-repotool-toplevel dir)))
      (unless (yes-or-no-p (format "%s is inside the client %s; continue? "
                                   dir existing))
        (user-error "Aborted")))
    (unless (cl-some (lambda (a) (string-prefix-p "--manifest-url=" a)) args)
      (setq args (cons (concat "--manifest-url="
                               (read-string "Manifest URL: "))
                       args)))
    (make-directory dir t)
    (magit-repotool--start dir (list "init" args)
                           :on-success (lambda () (magit-repotool-status dir)))))

(defun magit-repotool-reinit (args)
  "Re-run \"repo init\" with ARGS in the current client.
Use this, for example, to switch to another manifest branch."
  (interactive (list (transient-args 'magit-repotool-init)))
  (magit-repotool--start (magit-repotool--root-or-error) (list "init" args)))

;;; Dispatch

;;;###autoload (autoload 'magit-repotool-dispatch "magit-repotool" nil t)
(transient-define-prefix magit-repotool-dispatch ()
  "Invoke a repo command."
  [:description magit-repotool--scope-description
                ("=" magit-repotool-toggle-scope)]
  [["Client"
    ("I" "Init" magit-repotool-init)
    ("F" "Sync" magit-repotool-sync)
    ("x" "Prune merged branches" magit-repotool-prune)]
   ["Changes"
    ("b" "Branch" magit-repotool-branch)
    ("r" "Rebase" magit-repotool-rebase)
    ("P" "Upload" magit-repotool-upload)
    ("d" "Download" magit-repotool-download)]
   ["Inspect"
    ("i" "Info" magit-repotool-info)
    ("o" "Overview" magit-repotool-overview)
    ("D" "Diff" magit-repotool-diff)
    ("m" "Manifest" magit-repotool-manifest)
    ("G" "Grep" magit-repotool-grep)]
   ["Run"
    ("!" "Forall" magit-repotool-forall)
    ("s" "Status buffer" magit-repotool-status)
    ("$" "Process buffer" magit-repotool-process-buffer)]]
  (interactive)
  (if (or magit-repotool--root (magit-repotool-toplevel))
      (magit-repotool--capture-context)
    (setq magit-repotool--context nil))
  (transient-setup 'magit-repotool-dispatch))

;;; Magit integration

(defvar magit-repotool-header-section-map
  (let ((map (make-sparse-keymap)))
    (define-key map [remap magit-visit-thing] #'magit-repotool-status)
    map)
  "Keymap for the repo header in `magit-status' buffers.")

(defun magit-repotool-insert-status-header ()
  "Insert a header line naming the repo project of the current repository."
  (when-let* ((top (magit-toplevel))
              (root (magit-repotool-toplevel top))
              (path (ignore-errors
                      (magit-repotool--project-path-for-directory root top)))
              (name (cdr (assoc path (magit-repotool-project-alist root)))))
    (magit-insert-section (repotool-header root)
      (insert (format "%-10s%s %s\n" "Repo:"
                      (magit-repotool--face name 'magit-branch-remote)
                      (magit-repotool--face
                       (format "in %s" (abbreviate-file-name root))
                       'magit-dimmed))))))

;;;###autoload
(define-minor-mode magit-repotool-integration-mode
  "Integrate repo with Magit.
Adds a \"Repo:\" header to `magit-status' buffers of projects that
belong to a repo client and the repo menu to `magit-dispatch'."
  :global t
  :group 'magit-repotool
  (if magit-repotool-integration-mode
      (progn
        (add-hook 'magit-status-headers-hook
                  #'magit-repotool-insert-status-header t)
        (unless (ignore-errors (transient-get-suffix
                                'magit-dispatch 'magit-repotool-dispatch))
          (transient-append-suffix 'magit-dispatch "!"
            `(,magit-repotool-dispatch-key "Repo" magit-repotool-dispatch))))
    (remove-hook 'magit-status-headers-hook
                 #'magit-repotool-insert-status-header)
    (ignore-errors
      (transient-remove-suffix 'magit-dispatch 'magit-repotool-dispatch))))

(provide 'magit-repotool)
;;; magit-repotool.el ends here
