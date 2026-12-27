# Upgrading packages in the background

Reference for `lisp/emacs-lisp/package-background.el`.  This is fork-local,
and changes no upstream file.

## Use

| Command | Purpose |
|---|---|
| `package-background-upgrade-all` | Refresh the archives and upgrade everything |
| `package-background-upgrade` | Upgrade one package |
| `package-background-cancel` | Stop; packages not yet installed keep their old version |
| `package-background-show-log` | Show the output of the worker processes |
| `package-background-mode` | Make `M-x package-upgrade-all` and `x` in the package menu work this way |

The mode is off by default.  It does not affect Lisp programs that call
`package-upgrade-all` or `package-install`, which expect the packages to be
installed when the call returns.  The mode line shows the progress.

`package-background-max-workers` sets the number of processes.  The default is
one less than the number of processors.

## Design

package.el does everything in the main thread.  Here batch Emacs processes do
the slow part, and the main thread only makes the result live:

1. **Refresh** (one worker).  Download the archive contents, check their
   signatures, and find out what to install.  The worker also writes the parsed
   contents in small pieces, which the main process reads one per timer.
2. **Fetch** (one worker for each package, in parallel).  Calls
   `package-install-from-archive`, with activation turned off, on a staging
   directory.  Downloads and signature checks are thus those of package.el.
3. **Compile** (one worker for each package, in parallel).  Starts when the
   dependencies are compiled, and activates them first.
4. **Install** (main thread).  When all workers are done, move one package into
   place, activate it, and let input and redisplay go first before the next.
   Each step waits for a pause of `package-background-idle-delay` seconds, but
   at most `package-background-max-wait`.  Old versions are deleted after that.

The staging directory is `.background-PID-XXXXXX` in `package-user-dir`:
package.el ignores names with a leading dot, and a package gets into place with
one rename.  It is deleted at the end, on cancel, and when Emacs exits.  One
left by a crash is deleted by a later upgrade after a day.

Things to keep when changing this code:

- **Workers must not change live state.**  They write to the staging directory
  and, after a complete download, to `archives/`.  The exception is the last
  phase, which writes the quickstart file and compiles some packages again.
- **Check again before installing.**  The user can install or delete packages
  while the workers run, so a package whose installed version changed is
  skipped.
- **A failure is local.**  The old version stays, and so do the old versions of
  packages that need the new one.  Others are installed.
- **Compiled files must not name the staging directory.**  A macro or inline
  function can put its file name into compiled code (Helm and lsp-mode do this).
  Such `.elc` files are deleted, and compiled again in the final directory.
- **No questions.**  Standard input of a worker is closed, so a question fails.
  Packages that `package-review-policy` selects are left to package.el.
- A setting that affects downloads or signatures must be in
  `package-background--settings`, or the workers use its default.  Changes made
  by the init file with advice or hooks do not reach the workers.

## What still blocks

If files of the old version are loaded, `package-activate-1` loads the new ones
in the main thread.  This is one step for each package, as a package that is
half old and half new would not work.

Measured on Linux with 4 processors (3 workers), upgrading 42 packages with
Magit, Helm and lsp-mode loaded:

| | package.el | in the background |
|---|---|---|
| Longest time without a response, batch | 21 s | 0.2 s |
| Longest time without a response, terminal | not measured | 0.3 s (lsp-mode) |
| Total time, batch | 21 s | 18 s |

The total improves little with 3 workers, because each starts from nothing and
loads the dependencies again.  With 1 worker it is 35 s.

### Loading native code

Emacs compiles updated packages to native code in worker processes, and loads
each finished `.eln` file in the main thread.  macOS checks the code signature
of a file when a process first maps it.  On an M-series Mac with macOS 27.3 that
took about 150 ms for each new file, and under 1 ms once any process had done
it.  So the compiling process opens the finished file before it exits
(`comp--preopen-eln`, called by `comp--final1`).

The result belongs to the file on disk: a copy is checked again.  Batch
compilation, such as the Emacs build, skips the step, as no session waits for
those files.  In a GNU sync, keep the call at the end of `comp--final1`.

## Differences from package.el

- `package-upgrade-all` asks after the refresh, and names a number of packages.
  The background command asks once, before it.
- Each package is compiled in a fresh Emacs.  In package.el a package can change
  how later ones are compiled: Treemacs turns off the safety checks of
  `cl-defstruct` accessors for all packages compiled after it.
- Old versions of dependencies are deleted too, if they were upgradeable.

## Tests

`make -C test lisp/emacs-lisp/package-background-tests` runs real workers on
small archives.  In a GUI, also check that typing stays smooth during an
upgrade, and that the workers show no icon in the Dock.
