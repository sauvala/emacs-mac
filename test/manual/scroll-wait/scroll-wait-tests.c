/* Tests for macscrollwait.h; run by check.sh.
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

#undef NDEBUG
#include <assert.h>
#include <math.h>
#include <stdio.h>

#include "macscrollwait.h"

static struct scroll_wait_log log_;

static uintmax_t
total (void)
{
  uintmax_t n = 0;
  for (int i = 0; i < SCROLL_WAIT_CLASSES; i++)
    n += log_.counts[i];
  return n;
}

int
main (void)
{
  /* Nothing in progress.  */
  scroll_wait_end (&log_, 5);
  assert (total () == 0);

  /* A short wait is only counted.  */
  scroll_wait_add (&log_, 10, 1, -3, 800);
  scroll_wait_end (&log_, 10.01);
  assert (log_.counts[0] == 1 && log_.nlong == 0 && !log_.active);

  /* Several events make one wait from the first, also when an older one
     is handed over later.  */
  scroll_wait_add (&log_, 20.1, 1, -1, 800);
  scroll_wait_add (&log_, 20, 20, -60, 700);
  scroll_wait_end (&log_, 20.4);
  assert (log_.counts[4] == 1 && log_.nlong == 1);
  struct scroll_wait *w = &log_.entries[0];
  assert (fabs (w->seconds - 0.4) < 1e-9 && w->events == 21
	  && w->pixels == -61 && w->height == 800);

  /* The next wait starts afresh.  */
  scroll_wait_add (&log_, 30, 2, 5, 600);
  scroll_wait_end (&log_, 32);
  w = &log_.entries[1];
  assert (log_.counts[5] == 1 && w->events == 2 && w->pixels == 5
	  && w->height == 600);

  /* A clock that seems to go back counts as no wait.  */
  scroll_wait_add (&log_, 40, 1, 1, 600);
  scroll_wait_end (&log_, 39);
  assert (log_.counts[0] == 2);

  /* The log keeps the latest waits.  */
  for (int i = 0; i < SCROLL_WAIT_LOG_SIZE; i++)
    {
      scroll_wait_add (&log_, 100 + i, 1, i, 600);
      scroll_wait_end (&log_, 100.2 + i);
    }
  assert (log_.nlong == SCROLL_WAIT_LOG_SIZE + 2);
  assert (log_.entries[1].pixels == SCROLL_WAIT_LOG_SIZE - 1);
  assert (log_.entries[2].pixels == 0);
  assert (total () == SCROLL_WAIT_LOG_SIZE + 4);

  puts ("scroll-wait: all checks passed");
  return 0;
}
