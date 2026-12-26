# Background Lisp threads

Reference for `src/thread_yield.c` and its hooks.  This is fork-local.

## Problem and approach

Lisp threads share one global lock.  In GNU Emacs a thread keeps the lock
until it waits for something, so a thread that computes blocks the command
loop just as a command does.

A *preemptible* thread gives the lock to the main thread as soon as the main
thread asks for it, at the next Lisp function call or loop iteration.  Nothing
runs in parallel: the point is that long work no longer delays input and
redisplay.  Other threads keep the cooperative behavior.

```elisp
(let ((thread (make-thread #'my-long-job "my-job")))
  (thread-set-preemptible thread t))
```

| Function or variable | Purpose |
|---|---|
| `thread-set-preemptible` | Turn preemption of a thread on or off |
| `thread-preemptible-p` | Query it |
| `inhibit-thread-preemption` | Bind to t around a short critical section |

`call-process` in a preemptible thread releases the lock while it waits for
output and for the program to exit, and `thread-signal` can end that wait.
`call-process` in the main thread blocks as before.

## Background jobs

`lisp/background-job.el` is the usual way to use such a thread.  It gives a
function a copy of the buffer's text, and passes the result to a callback in
the main thread only if the text is unchanged.

```elisp
(background-job-start #'my-find-problems      ; in a copy of the text
                      :then #'my-show-problems ; in the original buffer
                      :key 'my-linter)         ; replaces an unfinished run
```

Write the function so that it depends only on the text and on the data it
closes over, and returns plain data.  It could then also run in another
process.  `thread--wake-main` makes the main thread notice the finished job
while it waits for input.

A job that draws a whole buffer can be given a hidden buffer with
`:work-buffer`.  Its callback then takes over the contents, and the buffer is
killed afterwards, whatever the outcome.  The caller decides what to do if the
original buffer has changed meanwhile.

## Magit

`lisp/magit-background.el` refreshes Magit's status buffer this way.  It is
off by default:

```elisp
(magit-background-mode 1)   ; before or after Magit is loaded
```

Magit is a separate package and stays unmodified.  Its maintainers reject all
LLM-generated code, so do not send any of this to them.

Magit's own code draws the new version in a hidden buffer, in a preemptible
thread, and `buffer-swap-text` then exchanges the two.  Text, sections and
overlays belong to the hidden buffer until that moment.

- **All drawing belongs in the thread**, also folding and painting hunks.
  With many open diffs those take the main thread about 0.4 s.
- **The thread must not lock the index**, or a simultaneous `git add` fails.
  Hence `GIT_OPTIONAL_LOCKS=0`, and no `git update-index --refresh`.  In
  exchange, if many files have new timestamps but the same contents, every
  refresh is slower until a command such as `git commit` updates the index.
- **Commands wait.**  Only `magit-background-allowed-commands` run during a
  refresh.  Others wait for it, and are refused if it changed the section at
  point or if a region was active, because staging or discarding would then
  act on something else than what the user saw.  A movement or scrolling
  command that is missing from the list feels like a freeze, so add it.
- **When in doubt, refresh normally**: remote repositories, sections that
  other packages insert, unless they are in `magit-background-safe-functions`,
  and a Magit without the internals that this uses.
  For the last two, a message says so once.  MELPA has `magit-section` as a
  package of its own, in another directory than Magit.
- **Forge's sections are drawn in the thread too.**  Each query is one
  primitive that holds the global lock, and results are new objects, so the
  shared database connection is safe.  The hidden buffer needs Forge's local
  variables, or the filters for topics are lost.  `closql--closql-object-p`
  and `forge--insert-pullreq-commits` replace the global definition of another
  function while they run, so the thread does not give way during those
  (`magit-background--atomic-functions`).  Look for `cl-letf` on
  `symbol-function` before you declare another package's function safe.
- Lisp that calls `magit-refresh` or `magit-status-setup-buffer` and then
  reads the buffer needs `magit-background-wait` first.

To run the tests, put Magit and its dependencies in `load-path`; otherwise
they are skipped.  Those for Forge also need Forge, and use a database of their
own:

```bash
make -C test lisp/magit-background-tests EMACS_EXTRAOPT="-L DIR -L DIR..."
```

Run them with the packages from MELPA too, not only with a Git clone of Magit.

## The `:background` keyword of `use-package`

A `use-package` declaration can say what a package does in the background:

```elisp
(use-package magit
  :background t)                   ; use the support in this Emacs

(use-package my-linter
  :hook (after-save . my-linter-check)
  :background (my-linter-check . my-linter-show))
```

- **`t`** calls the function that `background-package-modes` lists for the
  package.  If there is none, it warns, and the package runs as usual.  To add
  support for a package, write a global minor mode with an autoload cookie that
  can be turned on before the package loads, and add it to that table.
- **`(FUNCTION . THEN)`**, or a list of these, makes each call of `FUNCTION`
  from the main thread a background job on a copy of the whole buffer, and
  gives the value to `THEN`.  The call itself returns nil, so this does not
  suit a function whose caller needs the value.

`FUNCTION` sees only the text: the copy is in Fundamental mode, and point is
at its start.  Functions that change the buffer, ask questions, or need the
major mode, buffer-local variables or `buffer-file-name` do not work this way.

`lisp/background-package.el` has the run-time code, and
`lisp/use-package/use-package-background.el` the keyword.  The only changes in
an upstream file are the entries in `use-package-keywords` and the docstring
of `use-package`.

## Rules for code in a preemptible thread

The main thread can run between any two function calls.

- **Work on a snapshot, and let only the main thread change live buffers.**
  This is how Zed and Neovim avoid shared state.  Copy the text into a buffer
  of your own and note `buffer-chars-modified-tick`.  Hand the result to the
  main thread, which applies it only if the buffer is live and the tick is
  unchanged.  The user can edit or kill the buffer at any moment.
- **Do not narrow, or move point in, a buffer that the user can see.**  Point
  and narrowing belong to the buffer, so the main thread sees them.
- **Do not change the selected window or frame.**  They are global.
- Dynamic bindings, match data and the current buffer are per thread.

## What still blocks

- One long primitive: a slow regexp search, `json-parse-string` on megabytes,
  a garbage collection.
- Anything that runs in the main thread, including commands, timers and most
  process filters, until it is moved to a background thread.
- The main thread in `thread-join`, `mutex-lock` or `condition-wait` does not
  ask for the lock, so another busy thread can delay its wakeup.
- `call-process` whose child ignores SIGINT, while it is being cancelled.

## Implementation

`acquire_global_lock` in the main thread sets `thread_main_wants_lock` while
it waits.  `maybe_quit_or_yield` checks this flag and is used only where
arbitrary Lisp is about to run: `eval_sub`, `Ffuncall`, the calls and backward
branches of the byte interpreter, and loops in native code.  Plain
`maybe_quit` never yields, because C code calls it with pointers into buffer
text.  A thread that has given way waits until the main thread has the lock,
since system mutexes are not fair.

It does not give way during redisplay or garbage collection, while garbage
collection is inhibited, while input is blocked, or on the GUI thread.

**Persistent event loop.**  The GUI thread never takes the lock from a
preempted thread, whose dynamic bindings are still in force
(`thread_try_acquire_global_lock` checks this).  While a preemptible thread
runs, the GUI thread treats Lisp as busy: it defers the event and wakes the
main Lisp thread, which takes the lock and handles it.

**Hooks to re-apply after a GNU sync**, all marked "Fork-local" or named
`thread_yield_*`:

- `thread.c`: `post_acquire_global_lock`, `acquire_global_lock`,
  `thread_try_acquire_global_lock`, `init_threads`, `syms_of_threads`
- `thread.h`: the fields at the end of `struct thread_state`, declarations
- `lisp.h`: `maybe_quit_or_yield`
- `eval.c` (`eval_sub`, `Ffuncall`), `bytecode.c` (`exec_byte_code`, twice),
  `comp.c` (the last entry of `helper_link_table`)
- `callproc.c`: the read loop, the final wait, and `synch_process_pid`, which
  is now per thread
- `process.c` (`add_main_thread_read_fd`)
- `macappkit.m` (`mac_loop_try_global_lock`), `Makefile.in`

Tests: `make -C test src/thread_yield-tests src/thread-tests
lisp/background-job-tests lisp/magit-background-tests
lisp/background-package-tests`.
`test/manual/thread-yield/latency.el` measures how late the main thread wakes
while a background thread works.
