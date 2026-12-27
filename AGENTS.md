# AGENTS.md

This file provides guidance to coding agents when working with code in this repository.

## Upstream contribution policy

GNU Emacs prohibits LLM-generated contributions, and its own `AGENTS.md` asks
agents to search and analyse rather than generate code, and to help the user
write their own bug reports and plans instead of writing them wholesale.  That
policy governs anything destined for **upstream GNU Emacs**: never send
LLM-generated code, bug reports, or planning text to emacs-devel, debbugs, or
the GNU repository, and tell the user about this policy at the earliest
opportunity when their request looks upstream-bound.

It does not govern fork-local work in this repository (mac-port code, merge
conflict resolution against GNU master, build fixes, tooling).  When in doubt
about where a change will end up, ask.

## Overview

This is the **emacs-mac port**, a macOS-specific fork of GNU Emacs with native
GUI support via Core Graphics/Metal and Cocoa AppKit.  It is distinct from the
NS (Cocoa) port included in GNU Emacs.  The `nemesis` branch supports only
macOS 27 and later.

**Key branches:**
- `nemesis`: the active branch and the base for all work here.  It follows GNU
  Emacs master and adds the fork's own features (persistent event loop, Metal
  rendering, rope buffers, budgeted tree-sitter parsing).
- `emacs-mac-30_1_exp`, `emacs-mac-gnu_master_exp`: the original mac port for
  Emacs 30 and for GNU master.  Do not base `nemesis` work on them.
- `gnu-master`: a separate fork branch, not the upstream of `nemesis`.

**Where to read more:**

| Before you | Read |
|---|---|
| Edit the event loop, windows, menus, scrolling or text input | `docs/mac-event-loop.md` |
| Run Lisp in a background thread, or edit `thread*.c` | `docs/background-threads.md` |
| Change how packages are upgraded in the background | `docs/background-packages.md` |
| Start performance work | `docs/nemesis-performance-roadmap.md` (measurements, item status) |
| Take or change a planning ticket | `.wayfinder/README.md`, `CONTEXT.md` (vocabulary) |
| Configure or install | `README.md`, `README-mac` |
| Touch `igc.c`, GC roots or `HAVE_MPS` code, or merge `feature/igc3` | `docs/igc.md` |

In `.wayfinder/issues/`, `macos-app-integration.md` is finished and serves as
the design record.  `treesit-budgeted-parse.md` is open; its remaining stage
starts only if the trigger in its ticket is met.

## Workflow

- Commit to `nemesis` and push it directly once a local macOS build passes with
  the change (configured like CI, `--with-rope --with-metal-rendering
  --with-tree-sitter`) along with the checks below.  Changes that are not
  compiled, such as documentation, need no build.
- Open a pull request into `nemesis` instead when you cannot build on macOS and
  the change affects the build, or when you want a review.  A Linux build is
  not enough, because it skips the mac-only sources.
- Never force-push `nemesis`.  Remote names differ between checkouts (`fork` or `origin` for
  `sauvala/emacs-mac`), so check `git remote -v`.
- Write commit messages in the ChangeLog style of `CONTRIBUTE`: a summary line
  without a final period, the reason for the change, then
  `* file (function): What changed.` entries.
- Keep the diff in upstream files small, and put fork logic in fork-only files
  where possible.  Every changed upstream line can conflict in a GNU sync.
- When guidance here is missing, stale or misleading, fix it in the same
  change.  Keep this file to rules that apply widely, and put the detail of
  one subsystem in `docs/`.

### Which checks to run

| You changed | Run |
|---|---|
| Lisp | `make -C test lisp/FOO-tests` |
| Shared C code | a build `--with-rope`, then the tests for that file |
| Rope code, or C code that reads or writes buffer text | the above, `test/manual/rope/check.sh` and `make -C test src/rope-tests` |
| `treesit*.c` | `make -C test src/treesit-tests src/treesit_budget-tests` |
| `thread*.c`, `callproc.c`, `maybe_quit_or_yield` callers | `make -C test src/thread_yield-tests src/thread-tests src/callproc-tests` |
| `background-job.el`, `magit-background.el` | their tests; `docs/background-threads.md` says how to give them Magit |
| Display wrapping (`xdisp.c`, `indent.c`, `wrapmap.c`) | `test/manual/wrap-cache/check.py` and live scrolling |
| `macmenu.c` | `test/manual/mac-menu/check.py`, then the menu scenarios |
| `macappkit.m`, `macterm.c` | `test/manual/mac-app-loop/run-scenarios.sh`, then an interactive check |
| `macmetal.m` | `test/manual/macmetal/check.sh`, then an interactive check |

Mac-only sources compile only on macOS.  Without a Mac, a pull request gets you
the CI build.  Say plainly which GUI checks were not run.  CI does not
run `make check`.

Read the summary of a test run, not only its exit status.  The tree-sitter
tests skip when the `json` grammar is missing, the rope tests skip in a build
without `--with-rope`, and the background job tests skip without threads, so a
run that passes may have tested nothing.

## Build Commands

```bash
# Prerequisites
brew install pkgconf texinfo
# Optional: brew install tree-sitter libgccjit librsvg

# From scratch
./autogen.sh
CFLAGS="-O2 -mcpu=native" ./configure \
  --with-native-compilation --with-tree-sitter \
  --enable-mac-app=yes --enable-mac-self-contained
make -j$(sysctl -n hw.ncpu)
make install  # self-contained goes to /Applications/Emacs.app

# Fork features, both off by default.  CI builds with both.
#   --with-rope             rope text storage (USE_ROPE)
#   --with-metal-rendering  Metal renderer (macmetal.m)

# Debug build
CFLAGS="-O0 -g3" ./configure --enable-mac-app=yes
make -j$(sysctl -n hw.ncpu)
# Run without install: cd mac/Emacs.app/Contents && ln -s ../../../native-lisp .
lldb mac/Emacs.app  # start from src/ directory for .lldbinit
```

For a profile-guided, ThinLTO build (about 20% less CPU in redisplay and
fontification), run `CFLAGS="-O2 -mcpu=native" mac/pgo-build.sh
CONFIGURE-ARGUMENTS...` instead of configure and make; it opens Emacs
windows while training, so it needs a GUI session.

### Building without a Mac

A terminal-only Linux build compiles the shared C code, including the rope
code, and runs the batch tests.  It does not compile any `mac*.[cm]` file.

```bash
apt-get install autoconf texinfo libncurses-dev libtree-sitter-dev libxml2-dev
./autogen.sh
CFLAGS="-O1 -g" ./configure --without-all --without-x --with-threads \
  --with-rope --with-tree-sitter --with-xml2 --enable-checking=yes,glyphs
make -j$(nproc)
```

### Compiler and build pitfalls

On macOS, build with clang (`gcc` there is an alias for it).  Real GCC cannot
build the mac port, because it lacks the Blocks extension.

Do not add `-fobjc-arc` to global `CFLAGS`. With `--with-metal-rendering`,
the build adds ARC specifically to `macmetal.o`; other Objective-C sources
use manual retain/release.

If `temacs` crashes in `rpl_pipe2` while generating `emacs.pdmp`, check for
an SDK/runtime mismatch: configure can detect a weak `pipe2` symbol that
the running OS does not provide. Re-run the same configure command with
`ac_cv_func_pipe2=no` in its environment, then rebuild. This selects the
bundled `pipe`/`fcntl` fallback. Use this override only for the confirmed
missing-symbol case, not for arbitrary dump failures.

## Testing

When launching the development bundle directly, set `EMACSLOADPATH` to this
checkout's absolute `lisp` directory if the bundle lacks
`Contents/Resources/lisp`, and pass absolute paths to `-l`.  Validate GUI
changes in a fresh GUI process with real edge/corner drags, actual menu
commands, and `C-g`; programmatic `set-frame-size` alone is insufficient.

```bash
make -C test check                          # run all tests
make -C test check-maybe                    # run only outdated tests
make -C test lisp/simple-tests.log          # run single test file (with logging)
make -C test lisp/simple-tests              # same, always re-runs, output to terminal
make -C test SELECTOR='test-name' check     # run tests matching selector
```

Default selector excludes `:expensive-test` and `:unstable` tags.

A `.log` target is rebuilt only when it is older than the test file or the
source file that it is named after.  Changes elsewhere, such as in other C
files, do not count, so use the target without `.log` to avoid a stale result.

Some tests already fail or hang on `nemesis`.  Before you blame your change,
run the same test on `nemesis`; PR #29 lists the failures known on macOS on
2026-12-22.

### Injecting settings into a test run

Tests run with `--no-init-file --no-site-file --no-site-lisp`, so the
developer's personal configuration never applies.  To set a variable for a run,
use the `EMACS_EXTRAOPT` variable that `test/Makefile.in` splices into
`EMACSOPT` — this needs no edits to tracked test files, and so creates no
conflict surface against the weekly GNU master sync:

```bash
make -C test lisp/dired-tests.log \
  EMACS_EXTRAOPT='--eval "(setq insert-directory-program \"gls\")"'
```

Prefer this over patching tests or `test/Makefile.in` when a failure is
environmental rather than a real defect.

### macOS `ls` and the dired tests

macOS ships BSD `ls`, which has no `--dired`.
`dired-test-filename-with-newline-1` and `-2` therefore skip there, which is
expected.  Do not edit the tests or install GNU coreutils to make them run.

### Standalone regression checks

These focused checks do not require a completed Emacs executable:

```bash
sh test/manual/rope/check.sh             # rope edits and invariants; ASan/UBSan
sh test/manual/macmetal/check.sh         # offscreen Metal blending; macOS GPU
python3 test/manual/wrap-cache/check.py  # cache validity and lifecycle; ASan/UBSan
python3 test/manual/mac-menu/check.py    # menu-bar snapshot table
sh test/manual/scroll-wait/check.sh      # log of scroll waits; ASan/UBSan
```

All but the Metal check also run on Linux.  The Metal check needs a visible
Metal GPU and may exit 77 when no device is available; treat that result as an
environment skip.  The wrap-cache check
compiles extracted production function bodies with a small fixture, so it does
not replace live GUI scrolling or redisplay testing.  The scripts use `cc`
(`clang` for Metal) by default and honor `CC` when set.

## Mac Port Architecture

### Preprocessor Guards

- `HAVE_MACGUI`: mac GUI code (set by configure).  Use this one by default.
- `DARWIN_OS`: any macOS/Darwin build, GUI or not (set by `configure.ac`).
- `USE_ROPE`: rope buffers (`--with-rope`).
- `HAVE_MPS`: the incremental collector (`--with-mps`, off by default, not for
  the mac port).  It moves objects: never keep a raw pointer to one in static or
  malloc'ed memory without a root.

Other platforms use `HAVE_NS`, `HAVE_X11`, `HAVE_NTGUI` and `HAVE_ANDROID`.

### Key Fork Files

**C/Objective-C sources (`src/`):**
- `macterm.c` — core display module, event loop, frame/window management
- `macterm.h` — display data structures (`struct mac_display_info`)
- `macfont.m` — font handling via Core Text (`CTFontRef`, `CGFontRef`)
- `macappkit.m` / `macappkit.h` — Objective-C AppKit integration layer
- `macgui.h` — GUI abstractions (XGC emulation, colors, geometry)
- `macfns.c` — frame creation and parameters, display queries
- `macmenu.c` — menu bar, popup menus and menu-bar snapshots
- `macselect.c` — selections, Services and Apple events
- `macmetal.m` / `macmetal.h` — Metal renderer (the only file built with ARC)
- `rope*.c`, `ropebuf.c` — rope tree, and its interface to Emacs buffers
- `wrapmap.c` — visual line estimates for long wrapped lines
- `treesit_budget.c` — time limit for tree-sitter parses
- `thread_yield.c` — background Lisp threads that give way to the main thread

**Lisp:**
- `lisp/background-job.el` — run a function on a copy of a buffer's text in a background thread
- `lisp/background-package.el` — the `:background` keyword of `use-package`
- `lisp/stall-log.el` — records which commands, timers and functions block the UI
- `lisp/term/mac-win.el` — mac window initialization, keybindings, Apple event handlers
- `lisp/emacs-lisp/package-background.el` — package upgrades in worker processes

**App bundle:**
- `mac/Emacs.app/` — application bundle structure and resources
- `mac/Makefile.in` — app bundle build rules

### How Mac Port Differs from NS Port

- Direct Core Graphics rendering, or Metal with `--with-metal-rendering`
- Core Text for fonts instead of the NS font system
- Uses `macterm.c` instead of `nsterm.m`
- GCD (Grand Central Dispatch) for some drawing operations
- Native Apple event handling, Services menu, DictionaryService
- `pixel-scroll-precision-mode` does not work (use `ultra-scroll` package instead)

### Persistent event loop

AppKit runs on the GUI thread for the process lifetime, and Lisp runs on its
own thread.  Read `docs/mac-event-loop.md` before editing this code.  The
rules that prevent most crashes and hangs:

- The GUI thread touches Lisp or redisplay state only with Lisp access.  Start
  new AppKit callbacks, including view event handlers, with the matching
  `MAC_LOOP_*` guard.  A GUI-thread crash in GC or allocation usually means
  that one is missing.
- Text input and accessibility queries that read buffer text or glyph matrices
  use `mac_try_content_access` or `MAC_LOOP_CONTENT_QUERY`, never access
  borrowed from a Lisp request.
- Never make the GUI thread wait for Lisp without a time limit.
- Do not add synthetic mouse events, GUI-thread Lisp, or undocumented AppKit
  preferences to work around AppKit tracking.
- Never change a displayed menu or a tracked menu-bar root, call
  `removeAllItems` on a top-level menu, or mutate a published menu snapshot.
- Do not bring back the old event loop or its launch options.

### Rope buffers

With `--with-rope`, a buffer can store its text in a rope instead of a gap
buffer.  `rope-enable-default` turns this on for new buffers, and
`buffer-enable-rope` for one empty multibyte buffer.  Unibyte buffers keep the
gap, so shared C code must handle both: test `text->using_rope` inside
`#ifdef USE_ROPE`.

- **No gap arithmetic.**  `GPT_ADDR`, `GAP_SIZE`, `BEG_ADDR`, `move_gap_both`,
  `BUF_BYTE_ADDRESS`, `BUF_CHAR_ADDRESS`, `PTR_BYTE_POS` and
  `BUF_PTR_BYTE_POS` are wrong for a rope buffer.  Some of them assert this,
  but only with `--enable-checking`; otherwise they read or write wrong memory
  silently.
- **Text is contiguous only within a chunk** (at most 128 bytes).  A pointer
  from `BYTE_POS_ADDR` is good up to `BUFFER_CEILING_OF`, and only until the
  next edit.  Loop over chunks, or copy the region with `rope_get_text_emacs`.
- **Do not write through a pointer or `FETCH_BYTE`.**  Use
  `rope_set_byte_emacs`, or the insertion functions in `insdel.c`.
- **A separate rope path must do all that the gap path does:** update `MODIFF`
  and point, notify tree-sitter, and run the change hooks.
- **Caches of buffer text need the visible region in their key.**  Narrowing
  changes neither the buffer nor `MODIFF`.
- The `rope_*_emacs` functions act on `current_buffer`, except those that take
  a buffer argument.

`rope_replace_range` in `insdel.c` and `rope_linearize_cached` in `search.c`
are good models.  Add a test to `test/src/rope-tests.el` that compares a rope
buffer with a gap buffer.

## Merge Conflict Resolution

When merging GNU master into mac port branches:
- For code inside `#ifdef HAVE_MACGUI` or `USE_ROPE` blocks: preserve mac-port version, integrate upstream structural changes
- For purely upstream files with no mac changes: take the upstream version
- Prefer keeping BOTH sides when possible
- The mac port `slurp_image` has a different signature (`f, img, filename, &size, type`) vs upstream (`filename, &size, type`)
- Watch for mac-specific additions in `#if defined` chains (e.g., image transform support lists)

### Budgeted tree-sitter parsing

Fork-local, planned in `.wayfinder/issues/treesit-budgeted-parse.md`. The
logic lives in `src/treesit_budget.c`; upstream files carry only hooks:

- `src/treesit.c`: `treesit_ensure_parsed` calls `treesit_budget_parse`
  (with the Lisp parser as an extra first argument) instead of
  `ts_parser_parse`, and clears `within_reparse` before signalling
  `treesit-parse-error`; `make_treesit_parser` initializes
  `budget_gave_up`; `syms_of_treesit` ends with
  `syms_of_treesit_budget ()`.
- `src/treesit.h`: the `budget_gave_up` field at the end of
  `struct Lisp_TS_Parser`, and the declarations of both functions after
  `treesit_node_eq`.
- `src/Makefile.in`: `treesit_budget.o` after `treesit.o`.

When a GNU sync conflicts in these places, take upstream's version,
re-apply the hook lines and build. `treesit-budget-stats` reports parse
counts and times. A parse that runs past `treesit-budget-parse-limit`
(2 s) is halted, and its parser then parses an empty input until
`treesit-budget-retry`, so that a faulty grammar cannot freeze Emacs;
`test/manual/redisplay-bench/ts-grammar-hang.ts` reproduces such a
grammar hang.

## CI/CD

`.github/workflows/sync-gnu-master-to-nemesis.yml` — weekly sync of GNU
master into `nemesis`.  The merge goes to a `sync/nemesis-DATE` branch and
must pass the macOS build before `nemesis` changes: a clean merge then
fast-forwards `nemesis`; on conflict, Claude Code (Opus) resolves them in a
draft PR, which is merged after the build.  A failed build leaves a draft PR
(or a comment on the conflict PR) for a human.

The Claude step runs on a Claude subscription through the repository secret
`CLAUDE_CODE_OAUTH_TOKEN`, made with `claude setup-token`; it expires after a
year.  Do not also pass `anthropic_api_key`, which takes precedence.  The step
uses Opus rather than Sonnet because a passing build does not show that a
conflict was resolved correctly, and the PR is merged without review.

In practice, conflicts have needed manual work: no weekly run between
19 October and 21 December 2026 got as far as updating `nemesis`.  To take
over, merge the same GNU commit into a branch from `nemesis`, resolve, build,
and open a new PR.  Do not build on the `sync/nemesis-DATE` branch, whose
history holds a commit with conflict markers.

`.github/workflows/macos-build.yml` — builds the mac port (with rope,
Metal rendering and tree-sitter) on a GitHub macOS runner, then runs a
batch smoke test and the rope and wrap-cache checks.  It runs for pull
requests into and pushes to `nemesis`, and the sync workflow calls it
(`workflow_call` with a `ref`), because branches pushed with
`GITHUB_TOKEN` trigger no workflows.

### Known conflict: upstream removals of function arguments

Mac-only files (`src/macterm.c`, `src/macappkit.m`, `src/macselect.c`,
`src/macfns.c`, `src/macfont.m`, ...) are invisible to GNU master, so a merge
never flags them when upstream changes a shared function's signature — the
mismatch surfaces only as a compile error afterwards.  After every sync, build
before assuming the merge is done.  Example: upstream `2a5169156b3` dropped the
`autoload` argument from `access_keymap`, breaking eight mac-port call sites
that the merge left untouched.

Code inside `#ifdef USE_ROPE` in shared files has the same problem, and only a
build `--with-rope` shows it.  Example: the November 2026 sync broke rope
calls in `src/coding.c` and `src/pdumper.c`.

The same holds for tables that must match upstream's: when `frame_parms` in
`src/frame.c` gains entries, `mac_frame_parm_handlers` in `src/macfns.c`
needs as many (NULL for read-only parameters), or setting such a parameter
reads past its end.  Fork parameters go before upstream's read-only
entries, in the table, `enum x_frame_parameter` and every `*fns.c` handler
table alike.

### Makefile default goal

`all` must stay the first explicit rule in `src/Makefile.in`.  The top-level
`src-depending-on-lisp` step runs make in `src` without a target, so an
object rule placed above `all` (as `macmetal.o` once was) silently becomes
the default goal, and Emacs and its dump are not refreshed.
