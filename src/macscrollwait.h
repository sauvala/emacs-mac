/* Bookkeeping for how long scroll events wait for Lisp.
   Copyright (C) 2026 Free Software Foundation, Inc.

This file is part of GNU Emacs.

GNU Emacs is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or (at
your option) any later version.

GNU Emacs is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with GNU Emacs.  If not, see <https://www.gnu.org/licenses/>.  */

/* Fork-local.  Kept free of Emacs types so that
   test/manual/scroll-wait/check.sh can test it alone.  The callers are
   in macterm.c.  All of it needs Lisp access.  */

#ifndef EMACS_MACSCROLLWAIT_H
#define EMACS_MACSCROLLWAIT_H

#include <stdbool.h>
#include <stdint.h>

/* Waits longer than this many seconds are also logged one by one.  */
#define SCROLL_WAIT_LONG 0.05

/* Upper limits in seconds of all classes of waits but the last.  */
static const double scroll_wait_limits[] = { 0.016, 0.05, 0.1, 0.25, 1 };

enum
{
  SCROLL_WAIT_CLASSES = (sizeof scroll_wait_limits
			 / sizeof *scroll_wait_limits + 1),
  SCROLL_WAIT_LOG_SIZE = 1000
};

/* One wait: the time from the first of EVENTS scroll events until the
   window moved or Lisp had handled them all.  PIXELS is the sum of
   their deltas, and HEIGHT the text height of the window.  */
struct scroll_wait
{
  double seconds;
  double pixels;
  uintmax_t events;
  int height;
};

struct scroll_wait_log
{
  /* The wait in progress.  `since' is its start.  */
  bool active;
  double since;
  struct scroll_wait current;

  uintmax_t counts[SCROLL_WAIT_CLASSES];
  /* The latest long waits, a ring; number NLONG is at NLONG modulo the
     size.  */
  uintmax_t nlong;
  struct scroll_wait entries[SCROLL_WAIT_LOG_SIZE];
};

/* EVENTS scroll events, the first from time FIRST, were handed to Lisp.  */

static inline void
scroll_wait_add (struct scroll_wait_log *log, double first, uintmax_t events,
		 double pixels, int height)
{
  if (!log->active)
    {
      log->active = true;
      log->since = first;
      log->current = (struct scroll_wait) { .height = height };
    }
  else if (first < log->since)
    log->since = first;
  log->current.events += events;
  log->current.pixels += pixels;
}

/* The wait in progress, if any, ended at time NOW.  */

static inline void
scroll_wait_end (struct scroll_wait_log *log, double now)
{
  if (!log->active)
    return;
  log->active = false;

  double seconds = now > log->since ? now - log->since : 0;
  int class = 0;

  while (class < SCROLL_WAIT_CLASSES - 1
	 && seconds > scroll_wait_limits[class])
    class++;
  log->counts[class]++;
  if (seconds > SCROLL_WAIT_LONG)
    {
      log->current.seconds = seconds;
      log->entries[log->nlong++ % SCROLL_WAIT_LOG_SIZE] = log->current;
    }
}

#endif /* EMACS_MACSCROLLWAIT_H */
