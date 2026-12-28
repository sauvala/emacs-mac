# Incremental garbage collector (igc)

`nemesis` carries the code of GNU's `feature/igc3` branch: a garbage
collector built on the Memory Pool System (MPS, in `mps/`).  It is **off by
default**, and then Emacs uses the old collector.  `README-IGC` is the
upstream introduction.

## Building

| Target | Configure options |
|---|---|
| Mac port (experimental) | `--with-mps=yes --with-metal-rendering` |
| macOS GUI | `--without-mac --with-ns --with-mps=yes` (the NS port) |
| Terminal | `--with-mps=yes`, and on macOS `--without-mac --without-ns` |

`(featurep 'mps)` tells which collector runs.  `--with-rope` and
`--with-tree-sitter` work with it.

    CC=clang CFLAGS="-O2 -mcpu=native" ./configure --without-mac --with-ns \
      --with-mps=yes --with-rope --with-tree-sitter
    make -j$(sysctl -n hw.ncpu)
    open nextstep/Emacs.app

## Using it

- `gc-cons-threshold` and packages such as gcmh have no effect.
- `(garbage-collect)` does not free memory.  Use `M-x igc-collect`.
- `EMACS_IGC_GENS="32000 0.5"` in the environment sets the generation size in
  kB and its expected mortality, without a rebuild.

## What the fork changes

Keep this list current; these are the lines to re-apply after a merge.

| Place | Change |
|---|---|
| `autogen.sh` | placeholder `mps/aclocal.m4`, so that building needs no automake |
| `configure.ac` | with the mac port, `--with-mps` requires `--with-metal-rendering` |
| `igc.c`: `igc_mac_*` | GUI thread and roots of the mac port, see below |
| `buffer.c`: `overlays-at`, `overlays-in` | vector on the stack, instead of a GC root made and destroyed on each call |
| `igc.c`: `make_pool_with_class` | 64 kB segments (`IGC_AMC_SEGMENT_SIZE`) instead of 8 kB |
| `igc.c`: `make_arena` | default generation of 64 MB instead of 16 MB |
| `igc.c`: `fix_array` | prefetches object headers |
| `igc.c`: `fix_window` | fixes `wrap_cache.buffer` |
| `search.c`: `syms_of_search` | `linearize_cache_owner` is a root |
| `pdumper.c`: `dump_cold_buffer` | writes rope text as an igc object |
| `pdumper.c`: `dump_igc_start_obj` | reserves the header of buffer text; without this the first 8 bytes are overwritten (an upstream bug) |

## Measurements

Linux x86-64, GCC 13, `-O2`, batch mode, 2026-12-25.  Total ms / longest step
in ms.  Nothing has been measured with a GUI.  **On macOS the pauses are
longer:** on a GitHub runner on 2026-12-26 the changed igc took 64 / 315 for
conses and 47 / 171 for stores into old objects.  The macOS igc workflow
compares generation sizes there.

`test/manual/igc-bench/igc-bench.el`, 500,000 live lists:

| Case | Old collector | igc3 | igc with the changes above |
|---|---|---|---|
| conses | 61 / 28 | 94 / 25 | 63 / 86 |
| floats | 224 / 32 | 263 / 8 | 198 / 9 |
| strings | 18 / 34 | 26 / 7 | 17 / 8 |
| `eq` hash lookup | 32 / 0 | 31 / 0 | 31 / 0 |
| `overlays-at` | 179 / 33 | 539 / 10 | 168 / 9 |
| stores into old objects | 44 / 38 | 154 / 104 | 54 / 37 |

`test/manual/igc-bench/large-heap.el`, about 6.5 million live lists, all three
builds running at once:

| | Total | Longest step |
|---|---|---|
| Old collector | 2.7 s | 241 ms |
| igc3 | 15.7 s | 1578 ms |
| igc with the changes above | 6.9 s | 85 ms |

So with a large heap and many stores into old objects, igc still costs 2.5
times the total time of the old collector.  It spreads that over many short
steps: about 200 steps over 5 ms, where the old collector had one.

The generation size is a compromise.  The longest step of the conses case
grows with it (23, 47 and 85 ms for 16, 32 and 64 MB), but at 32 and 48 MB the
large-heap case had pauses of 1.3 to 2.5 s.

## Taking more upstream changes

1. Fetch `feature/igc3` and merge it into a branch from `nemesis`, in a clone
   with full history.  A shallow clone reports conflicts that do not exist.
2. Check the table above, and drop a change that upstream has made itself.
3. Build with `--with-mps=yes --enable-checking=yes,structs`.  The struct check
   stops with an error for each structure that differs from upstream's.
   Compare the fork's fields with the matching `fix_*` function in `igc.c`.
   At the first merge, `buffer_text`, `frame`, `window`, `thread_state`,
   `terminal`, `image`, `face`, `Lisp_TS_Parser`, `xwidget` and
   `xwidget_view` differed and were checked for shared code; only `window`
   needed a change.
4. Run the tests with and without `--with-mps`.  The
   `igc-tests-find-largest-*` tests need more than 16 GB of memory.

The weekly sync of GNU master can conflict in lines that igc3 also changed.
Keep the `HAVE_MPS` side.

## The mac port

The collector moves objects, and frees those it cannot reach from a known
root.  An *ambiguous* root pins what it refers to, so the mac port registers
its references that way and keeps using plain pointers.  This is experimental:
a reference that was missed shows up as a rare crash.

| Reference | How igc knows it |
|---|---|
| Stack of the GUI thread | `igc_mac_add_gui_thread`, at the first request |
| Instance variables of `EmacsController`, `EmacsFrameController`, `EmacsMainView`, `EmacsScroller`, `EmacsWeakLispObject` | `mac_gc_protect_object`: a root that dies with the object |
| Lisp captured by a queued block | `mac_loop_copy_block` |
| Queued input event | `EmacsLoopInputEvent` |
| `__block` variable of a `mac_within_gui` block | the block is not copied, so the variable stays on the stack |
| `one_mac_display_info`, focus and drag-and-drop frames | `MAC_GC_PROTECT_STATIC` |

Rules for new code:

- An Objective-C object with a Lisp object or a `struct frame`, `window` or
  `scroll_bar` pointer in it calls `mac_gc_protect_object (self)` first.
- Queue blocks with `mac_loop_copy_block`, not `[block copy]`.  It does not see
  what blocks inside the block captured.
- Do not touch Lisp data in a GCD worker thread or in a completion handler that
  runs on one.  Such threads are not registered with MPS, so a read of a
  protected page crashes.  The Core Graphics renderer does this, hence
  `--with-mps` requires `--with-metal-rendering`.

A collection step can make the GUI thread wait, both because MPS suspends it
and because it may need the lock of the arena.

Test with `test/manual/igc-bench/mac-stress.el` and
`test/manual/mac-app-loop/run-scenarios.sh`.
