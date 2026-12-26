# Persistent AppKit event loop

Reference for changes to the event loop, windows, menus, scrolling, text
input and accessibility in `src/macappkit.m`, `src/macterm.c` and
`src/macmenu.c`.  `AGENTS.md` holds the short list of rules; this file holds
the reasons and the details.  Design decisions and acceptance evidence are in
`.wayfinder/issues/macos-app-integration.md` and
`test/manual/mac-app-loop/evidence/`; labels such as D3 and D15 refer to
`.wayfinder/comments/menu-callbacks/2026-09-23-discussion.md`.

## What was removed

The persistent loop is the only event loop.  These were removed (wayfinder
S8) and must not come back:

- the old loop and its launch selector (`EMACS_MAC_PERSISTENT_LOOP`,
  `--enable-mac-persistent-loop`);
- the native-menu experiments (`EMACS_MAC_NATIVE_MENUS`,
  `EMACS_MAC_WORKER_MENUS`, `--enable-mac-native-menus`);
- the undocumented AppKit preferences `NSEventConcurrentProcessingEnabled`,
  `NSApplicationUpdateCycleEnabled`, `NSWindowResizeNeedsTrackingLoop` and
  `NSControlPrefersGestureRecognizerTracking`.

## Threads and Lisp access

`-[NSApplication run]` runs on the GUI thread for the process lifetime, and
Lisp runs on its own thread.  The GUI thread may touch Lisp or redisplay
state only with Lisp access, which it has in two cases:

- it is executing a request, so the requesting Lisp thread is parked;
- it holds the global lock, taken by try-lock while Lisp waits for input.

Choose the guard for a new AppKit callback by what the callback does:

| The callback | Start it with |
|---|---|
| Reads or builds Lisp state | `MAC_LOOP_CALLBACK_NEEDS_LISP` |
| Does so and returns a value | `MAC_LOOP_QUERY_NEEDS_LISP` |
| Only syncs AppKit window state to Lisp | `MAC_LOOP_STATE_CALLBACK_NEEDS_LISP`, which replaces a pending deferred callback of the same kind |
| Reads buffer text or glyph matrices (text input, accessibility) | `mac_try_content_access` or `MAC_LOOP_CONTENT_QUERY` |

The content guards allow only a safe point (Lisp in its input wait), not
access borrowed from a Lisp request.  Without a safe point, answer from the
text snapshot that `mac_publish_text_snapshot` stores at the end of
redisplay, or report the value as unavailable.  Do not add GUI-thread
snapshots that read the window tree or faces without Lisp access.

A GUI-thread crash in GC or allocation usually means a guard is missing.
View event handlers need guards too.  `mac_loop_send_event` takes access only
for events whose hit test lands in the content view, but AppKit routes
mouse-moved, drag and up events to the first responder or to the view of the
down event.  Under a transparent titlebar they therefore reach
`EmacsMainView` without access.

## Scrolling

- Scroll-wheel events that find Lisp busy are always dispatched to AppKit at
  once, to be deferred by `-[EmacsMainView scrollWheel:]`.  AppKit drops
  momentum events replayed later through `-[NSWindow sendEvent:]`.
- `mac_loop_defer_scroll_event` merges a deferred precise scroll event in the
  middle of a scroll or momentum phase with the previous one (summed deltas,
  newest event) when window, view, modifiers and phases match.  Phase
  boundaries never merge.

`M-x mac-scroll-wait-mode` records how long the text stands still because
Lisp is busy, for any scroll command, and `M-x mac-scroll-wait-report` shows
the result.  A wait runs from the timestamp of the first scroll event until
redisplay shows the window at another position, or Lisp waits for input with
none left.  Only vertical scroll events without modifiers count.  The code is
in `src/macscrollwait.h`, `macterm.c` (`mac_scroll_wait_*`) and
`lisp/mac-scroll-wait.el`.

## Live resize

- While Lisp is busy, a growing window shows the last Metal drawable anchored
  top-left over the frame background, which is the layer's `backgroundColor`.
- While Lisp is idle, each step waits for Lisp to redraw at the new size
  (`EMACS_MAC_RESIZE_WAIT_MS`, default 30; 0 disables).  It presents that
  frame in the step's Core Animation transaction (`presentsWithTransaction`),
  so the window edge and the contents move together.  Redisplay stays on the
  Lisp thread.  Fullscreen transitions skip this.
- Idle steps redraw a garbaged frame.  `mac_update_end` holds the Metal
  presentation of `redraw_frame`'s clear, and implicit frames stay held until
  the redraw, so that no blank frame reaches the screen between steps.
- A held frame never waits for a drawable: it snapshots the backbuffer for a
  pending presentation.

`test/manual/mac-app-loop/resize-band.sh` measures the undrawn band at the
growing edge.

## Menu bar

**Snapshots.**  A menu-bar selection carries the generation of the snapshot
that `set_frame_menubar` published with the installed root menu.  It is
rejected with a message if the frame, selected window or buffer changed, or
if the item's `:enable` no longer holds there.  Publish a new generation
rather than mutating a snapshot that queued actions may reference.
`free_frame_menubar` retracts a deleted frame's snapshots.
`test/manual/mac-menu/check.py` covers the snapshot table.

**Filling.**  The menu bar is filled deeply, but only once Emacs is idle (the
`mac-update-pending-menu-bars` idle timer), since a deep build costs
10-40 ms and holds up the next key.  Redisplay between two keys only notes
that an update is due, until Emacs has been idle for
`mac-menu-bar-update-delay` seconds.  Lisp keeps running while the menu bar
is tracked, so `mac_fill_menubar` refuses to change a tracked root.  The end
of tracking queues a `mac-menu-bar-refresh` special event that applies the
held-back update.

**Open-time refresh (D3).**  When a top-level menu opens while Lisp waits for
input, `menuNeedsUpdate:` asks for that menu alone with a
`mac-menu-bar-open-refresh` special event.  It waits at most 50 ms, running
Lisp requests meanwhile.  The refreshed menu carries its own snapshot
generation, and the root is rebuilt when tracking ends.  A late answer is
never applied to a displayed menu.

**AppKit's own items.**  AppKit adds items to Edit, Window and Help, so never
call `removeAllItems` on a top-level menu.

**Quitting (D15).**  Menu tracking can bypass key-equivalent callbacks, so
`-[EmacsApplication nextEventMatchingMask:...]` lets a quit key cancel
menu-bar tracking without evaluating Lisp.  Cancel the submenus as well as
the root.  F10 shows the menu-bar keymap as a popup.  Repeated close and Quit
requests are dropped until Lisp reaches its next input wait.

## Tracing and scripted scenarios

`EMACS_MAC_TRACE_LOOP=1` traces deferrals to stderr; `2` adds every select.
With it set, `kill -INFO <pid>` prints GUI and Lisp thread backtraces, which
helps where lldb or `sample` hang.

```bash
MallocScribble=1 test/manual/mac-app-loop/run-scenarios.sh [scenario...]
```

This runs scripted scenarios in fresh processes; `summarize.el` summarizes
the results.  `MallocScribble=1` turns manual retain/release use-after-free
bugs into reliable crashes.

The scenarios post real NSEvents and native window operations from GUI-thread
timers (`mac-loop-test-schedule`), so they need no accessibility or
screen-recording permission.  They are not interactive acceptance:

- The app may be unable to become active, and plain typing needs a key
  window, so scenarios use control-key commands.
- Scripted drags are slower than real trackpad drags; use 8 ms steps to
  expose races.

`first-key-quiet` and `first-key-busy` time the first keys of a process,
because `thread-preemptible` once showed about 45 ms for the first key and
2.5 ms or more for later ones.  `:stages` gives `(LATE SEND RUN)` in
milliseconds for each key.  If only the first key of the process is slow,
`LATE` points to the test's own timer, `SEND` to AppKit's event queue, and
`RUN` to AppKit's key handling or Emacs.  If the first key of each busy round
is slow, look at the lock handoff in `thread_yield.c`.  In a Linux terminal
the whole path takes under 1 ms for the first key, with or without a busy
thread.  `:key-window` tells whether Emacs could become active; if not, keys
bypass the menu and the input method.

Pass absolute paths to `-l` when launching the bundle directly.
