# magit-repotool

Magit integration for [repo](https://gerrit.googlesource.com/git-repo/), the
multiple Git repository tool used by Android, ChromiumOS and other projects
built from a manifest of many Git repositories.

The package is named `magit-repotool` rather than `magit-repo` to avoid
confusion with Magit's own `magit-repos.el` (`magit-list-repositories`).

## Features

**Overview buffer** (`M-x magit-repotool-status`). This is a Magit-style section
buffer for the whole client. It shows:

- the client root, the manifest URL and branch, and project counts;
- the projects that have local changes, a topic branch, a missing checkout or an
  unfinished rebase, each expandable to its changed files (parsed from `repo
  status`);
- all manifest projects, collapsed and inserted lazily.

In the overview, `RET` opens `magit-status` for a project or visits a file, and
`g` refreshes while preserving which sections are expanded.

**Scope.** Commands act on the project at point, or on several projects if you
select them with the region. When invoked from a Magit buffer or from a file,
they act on that project. With nothing selected they act on every project. Each
menu shows the current scope, and `=` toggles between the selection and all
projects.

**Transient menus**, with arguments taken from repo's source (v2.74):

|Menu                     |Key in overview    |Commands                                                                                                         |
|-------------------------|-------------------|-----------------------------------------------------------------------------------------------------------------|
|`magit-repotool-dispatch`|`?` / `h`          |entry point to everything below                                                                                  |
|`magit-repotool-init`    |`I`                |`repo init` in a new directory, or re-init the current client                                                    |
|`magit-repotool-sync`    |`F`                |`repo sync` (`-c -d -l -n --rebase --no-tags --prune -j …`)                                                      |
|`magit-repotool-upload`  |`P`                |`repo upload` (`--cbr --dry-run -y --wip --topic --re --cc -D …`)                                                |
|`magit-repotool-download`|`d`                |`repo download PROJECT CHANGE[/PS]` (checkout, cherry-pick, revert, ff-only)                                     |
|`magit-repotool-branch`  |`b`                |`start`, `checkout`, `abandon` / `abandon --all`, `prune`, `branches`, `overview`                                |
|`magit-repotool-rebase`  |`r`                |`repo rebase` (`--auto-stash --autosquash --onto-manifest …`)                                                    |
|`magit-repotool-forall`  |`!`                |`repo forall -c` with a shell or git command (`REPO_PROJECT`, `REPO_PATH`, … are set)                            |
|`magit-repotool-manifest`|`m`                |show the manifest, show it pinned to HEAD (`-r`), or save a snapshot                                             |
|commands                 |`i` `o` `D` `G` `x`|`repo info`, `repo overview`, `repo diff --absolute` (in `diff-mode`), `repo grep` (in `grep-mode`), `repo prune`|

**Process buffer** (`$`). Long commands run asynchronously in a comint buffer
that uses a pty. It renders repo's colours and updates the progress meter in
place.

- You can answer interactive prompts in that buffer, such as the `(y/N)`
  confirmation from `repo upload` or ssh passphrases.
- The editor that `repo upload` opens to choose branches is handled by
  `with-editor`.
- `C-c C-k` interrupts the running command.
- When the command finishes, the overview and the related Magit status buffers
  are refreshed.

**Magit integration** (`magit-repotool-integration-mode`):

- adds a `Repo: <project-name> in <client>` header to `magit-status` for
  projects that belong to a client (`RET` on it opens the overview);
- adds `@ Repo` to `magit-dispatch` (the key is configurable through
  `magit-repotool-dispatch-key`).

TRAMP clients work, because every process is started with the remote-aware APIs.

## Requirements

- Emacs 28.1 or later
- Magit 4.0 or later (with `magit-section`, `transient` and `with-editor`)
- `repo` on your `PATH`, or set `magit-repotool-executable`

## Installation

With `use-package` and `package-vc` (Emacs 29 or later):

```elisp
(use-package magit-repotool
  :vc (:url "https://github.com/example/magit-repotool")
  :after magit
  :config
  (magit-repotool-integration-mode 1))
```

To install manually, put `magit-repotool.el` on your `load-path` and add:

```elisp
(with-eval-after-load 'magit
  (require 'magit-repotool)
  (magit-repotool-integration-mode 1))
```

## Customization

|Variable                               |Default              |Purpose                                                 |
|---------------------------------------|---------------------|--------------------------------------------------------|
|`magit-repotool-executable`            |`"repo"`             |the repo program                                        |
|`magit-repotool-global-arguments`      |`("--no-pager")`     |arguments placed before the subcommand                  |
|`magit-repotool-overview-show-status`  |`t`                  |run `repo status` on refresh (turn off for huge clients)|
|`magit-repotool-status-jobs`           |`nil`                |`--jobs` for `repo status`                              |
|`magit-repotool-overview-sections-hook`|headers, changed, all|sections shown in the overview                          |
|`magit-repotool-display-process-buffer`|`t`                  |show the process buffer when a command starts           |
|`magit-repotool-refresh-after-process` |`t`                  |refresh buffers when a command finishes                 |
|`magit-repotool-dispatch-key`          |`"@"`                |key in `magit-dispatch`                                 |

## Development

```sh
make LOAD_PATH="-L ~/src/magit/lisp -L ~/src/transient/lisp -L ~/src/with-editor/lisp -L ~/src/compat -L ~/src/llama -L ~/src/cond-let"
# The integration test needs a synced client:
MAGIT_REPOTOOL_TEST_CLIENT=~/aosp make test LOAD_PATH=...
```

`make compile` treats byte-compiler warnings as errors.

The package has been tested with Emacs 29.3, Magit 4.7.2, Transient 0.13.9 and
repo v2.74.1. The tests used a local three-project client and covered the
overview, region scope, start, sync, forall, diff, grep, manifest, upload error
reporting, every transient menu, and the `magit-status` and `magit-dispatch`
integration.

## Limitations and ideas

- `repo status` runs synchronously on each refresh. On very large clients, set
  `magit-repotool-overview-show-status` to nil.
- Upload was only exercised up to repo's own validation, because no Gerrit
  server was available. Against a real Gerrit server the behaviour depends on
  repo.
- Possible additions: `repo diffmanifests`, `repo smartsync`, `repo stage`, and
  a per-project file-status section using Magit's hunk machinery.
