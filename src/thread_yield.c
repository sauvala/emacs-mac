/* Background Lisp threads that give way to the main thread.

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

/* Fork-local; see docs/background-threads.md.  thread.c and the Lisp
   evaluators call into this file through a few narrow hooks, so that
   syncs with GNU master touch little of them.

   Lisp threads share the global lock, and a thread that computes keeps
   it until it waits for something.  A long computation in any thread
   therefore blocks the command loop.  A thread marked with
   thread-set-preemptible instead hands the lock over at its next Lisp
   function call or loop iteration, whenever the main thread waits for
   it.  Other threads keep the cooperative behavior.  */

#include <config.h>

#include <errno.h>
#include <fcntl.h>
#include <sys/wait.h>

#include "lisp.h"
#include "blockinput.h"
#include "keyboard.h"
#include "process.h"
#include "syssignal.h"
#include "systime.h"
#include "sysselect.h"
#include "thread.h"

#ifdef THREADS_ENABLED

/* True while the main thread waits for the global lock.  */
int thread_main_wants_lock;

/* Whether the thread that took the global lock last is preemptible.
   Atomic, because the GUI thread of the mac port reads it without the
   lock.  */
static bool holder_preemptible;

/* A thread that has given way waits here until the main thread has the
   lock.  Without the handoff it could take the lock right back, since
   system mutexes are not fair.  */
static sys_mutex_t handoff_mutex;
static sys_cond_t handoff_cond;

/* Main thread: announce that it is about to wait for the global lock,
   and that it has got it.  */

void
thread_yield_request_lock (void)
{
  __atomic_store_n (&thread_main_wants_lock, 1, __ATOMIC_RELEASE);
}

void
thread_yield_got_lock (void)
{
  sys_mutex_lock (&handoff_mutex);
  __atomic_store_n (&thread_main_wants_lock, 0, __ATOMIC_RELEASE);
  sys_cond_broadcast (&handoff_cond);
  sys_mutex_unlock (&handoff_mutex);
}

/* SELF has just taken the global lock.  */

void
thread_yield_note_switch (struct thread_state *self)
{
  self->preempted = false;
  __atomic_store_n (&holder_preemptible, self->preemptible,
		    __ATOMIC_RELEASE);
}

/* Any thread: whether a preemptible thread took the global lock last.
   Without the lock, the answer may be out of date.  */

bool
thread_yield_holder_preemptible_p (void)
{
  return __atomic_load_n (&holder_preemptible, __ATOMIC_ACQUIRE);
}

static void
give_way_callback (void *ignore)
{
  struct thread_state *self = current_thread;

  self->preempted = true;
  release_global_lock ();

  sys_mutex_lock (&handoff_mutex);
  while (__atomic_load_n (&thread_main_wants_lock, __ATOMIC_ACQUIRE))
    sys_cond_wait (&handoff_cond, &handoff_mutex);
  sys_mutex_unlock (&handoff_mutex);

  /* This clears the preempted flag, and it may signal an error that
     another thread sent.  */
  acquire_global_lock (self);
}

/* The main thread wants the global lock.  Give it up if the current
   thread is preemptible and this is a safe point.  Called only where
   arbitrary Lisp could run, so that anything that could change under
   the caller could also have been changed by a called function.  */

void
thread_yield_give_way (void)
{
  struct thread_state *self = current_thread;

  if (!self->preemptible
#ifdef HAVE_MACGUI
      /* The GUI thread borrows Lisp access from the current thread.  */
      || mac_gui_thread_p ()
#endif
      || !NILP (Vinhibit_thread_preemption)
      || redisplaying_p || gc_in_progress || garbage_collection_inhibited
      || input_blocked_p ())
    return;

  flush_stack_call_func (give_way_callback, NULL);
}

/* Whether call-process may release the global lock while it waits.  */

static bool
may_wait_unlocked_p (void)
{
  return (current_thread->preemptible
	  && NILP (Vinhibit_thread_preemption)
	  && !redisplaying_p && !input_blocked_p ());
}

/* Longest wait in nanoseconds before a waiting thread looks for an error
   sent with thread-signal.  */
enum { SIGNAL_CHECK_NS = 200 * 1000 * 1000 };

/* If the current thread is preemptible, wait without the global lock
   until FD is readable.  Otherwise return at once, and let the caller
   block in its read.  */

void
thread_yield_wait_readable (int fd)
{
  if (!may_wait_unlocked_p () || fd < 0 || FD_SETSIZE <= fd)
    return;

  int n;
  do
    {
      fd_set rfds;
      struct timespec timeout = make_timespec (0, SIGNAL_CHECK_NS);
      FD_ZERO (&rfds);
      FD_SET (fd, &rfds);
      n = thread_select (pselect, fd + 1, &rfds, NULL, NULL, &timeout, NULL);
    }
  while (n == 0 || (n < 0 && errno == EINTR));
}

/* Likewise, wait until the child process PID has terminated, without
   reaping it.  */

void
thread_yield_wait_child (pid_t pid)
{
  if (!may_wait_unlocked_p ())
    return;

  /* Most callers have read end-of-file from the child, so it is about
     to exit.  Start with short waits and back off.  */
  for (int ns = 500 * 1000; ; ns = min (2 * ns, 20 * 1000 * 1000))
    {
      siginfo_t info;
      info.si_pid = 0;
      if (waitid (P_PID, pid, &info, WEXITED | WNOHANG | WNOWAIT) != 0)
	{
	  if (errno != EINTR)
	    return;
	}
      else if (info.si_pid == pid)
	return;

      struct timespec timeout = make_timespec (0, ns);
      thread_select (pselect, 0, NULL, NULL, NULL, &timeout, NULL);
    }
}

DEFUN ("thread-set-preemptible", Fthread_set_preemptible,
       Sthread_set_preemptible, 2, 2, 0,
       doc: /* Make THREAD give way to the main thread if FLAG is non-nil.
A preemptible thread hands control to the main thread at its next Lisp
function call or loop iteration, whenever the main thread has something
to do, such as handling input.  `call-process' in such a thread lets
other threads run while it waits for the program.

The main thread can therefore run between any two function calls of
THREAD, and can change or kill any buffer meanwhile.  Conversely, it sees
what THREAD changed for a moment, such as the narrowing of a buffer or
the selected window.  Let THREAD work in buffers of its own, and bind
`inhibit-thread-preemption' around code that must not be interrupted.

A single long-running primitive, such as a slow regexp search or a
garbage collection, still runs to its end.

THREAD cannot be the main thread.  Return FLAG.  */)
  (Lisp_Object thread, Lisp_Object flag)
{
  CHECK_THREAD (thread);
  struct thread_state *tstate = XTHREAD (thread);

  if (main_thread_p (tstate))
    error ("The main thread cannot be preemptible");
  tstate->preemptible = !NILP (flag);
  if (tstate == current_thread)
    thread_yield_note_switch (tstate);
  return flag;
}

DEFUN ("thread-preemptible-p", Fthread_preemptible_p,
       Sthread_preemptible_p, 1, 1, 0,
       doc: /* Return t if THREAD gives way to the main thread.
See `thread-set-preemptible'.  */)
  (Lisp_Object thread)
{
  CHECK_THREAD (thread);
  return XTHREAD (thread)->preemptible ? Qt : Qnil;
}

/* Pipe that ends an input wait of the main thread.  */
static int wake_fds[2] = { -1, -1 };

static void
wake_main_callback (int fd, void *data)
{
  char buf[64];
  while (emacs_read (fd, buf, sizeof buf) == sizeof buf)
    continue;
}

DEFUN ("thread--wake-main", Fthread__wake_main, Sthread__wake_main, 0, 0, 0,
       doc: /* Make the main thread look for due timers.
A thread calls this after it has added a timer, which the main thread
would otherwise not notice before its current wait for input ends.

The first call must be in the main thread, to set this up.  Further
calls there do nothing.  */)
  (void)
{
  if (main_thread_p (current_thread))
    {
      if (wake_fds[0] < 0)
	{
	  int fds[2];
	  if (emacs_pipe (fds) != 0)
	    report_file_error ("Creating pipe", Qnil);
	  if (FD_SETSIZE <= fds[0]
	      || fcntl (fds[0], F_SETFL, O_NONBLOCK) != 0
	      || fcntl (fds[1], F_SETFL, O_NONBLOCK) != 0)
	    {
	      emacs_close (fds[0]);
	      emacs_close (fds[1]);
	      error ("Cannot set up the pipe that wakes the main thread");
	    }
	  add_main_thread_read_fd (fds[0], wake_main_callback);
	  wake_fds[0] = fds[0];
	  wake_fds[1] = fds[1];
	}
    }
  else if (wake_fds[1] < 0)
    error ("thread--wake-main was not set up in the main thread");
  else
    {
      /* If the pipe is full, a wakeup is pending already.  */
      char c = 0;
      emacs_write (wake_fds[1], &c, 1);
    }
  return Qnil;
}

void
init_thread_yield (void)
{
  sys_mutex_init (&handoff_mutex);
  sys_cond_init (&handoff_cond);
}

void
syms_of_thread_yield (void)
{
  defsubr (&Sthread_set_preemptible);
  defsubr (&Sthread_preemptible_p);
  defsubr (&Sthread__wake_main);

  DEFVAR_LISP ("inhibit-thread-preemption", Vinhibit_thread_preemption,
    doc: /* Non-nil means that a preemptible thread does not give way.
Bind this with `let' around code during which the main thread must not
run.  Keep such code short, because it blocks the user interface.
The thread still lets other threads run when it waits for input, for a
process, or for another thread.  See `thread-set-preemptible'.  */);
  Vinhibit_thread_preemption = Qnil;
}

#endif /* THREADS_ENABLED */
