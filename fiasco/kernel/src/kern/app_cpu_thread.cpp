// Modified by erXos: a CPU's start ends in its admission to the stop of the
// machine (docs/design-debugger.md, "Stopping every CPU"); and a test kernel's
// seeded panic on CPU 2 (ERX_TEST_MACHINE_STOP, tools/lib/erx/native_machine_stop.rb),
// with CPU 3 holding the printf lock and CPU 1 waiting for it under
// ERX_TEST_MACHINE_STOP_LOCK_HELD, or the same with a spinlock of its own
// under ERX_TEST_MACHINE_STOP_SPIN_HELD, and CPU 2's reset then waiting for
// that lock under ERX_TEST_MACHINE_STOP_LEADER_WAIT, which no other kernel
// builds.
INTERFACE [mp]:

#include "kernel_thread.h"

class App_cpu_thread : public Kernel_thread
{
private:
  [[noreturn]] void bootstrap(Mword resume) asm ("call_ap_bootstrap")
         FIASCO_FASTCALL;
};

IMPLEMENTATION [mp]:

#include "erx_machine_stop.h"
#include "panic.h"
#include "timer.h"
#include <libc_backend.h>

#include <cstdlib>
#include <cstdio>

#include "config.h"
#include "delayloop.h"
#include "fpu.h"
#include "globals.h"
#include "helping_lock.h"
#include "kernel_task.h"
#include "processor.h"
#include "rcupdate.h"
#include "scheduler.h"
#include "task.h"
#include "thread.h"
#include "thread_state.h"
#include "timer.h"
#include "timer_tick.h"
#include "spin_lock.h"
#include "warn.h"

#ifdef ERX_TEST_MACHINE_STOP_SPIN_HELD
// The spin-held test kernel only: the spinlock CPU 3 holds for good, whose
// address CPU 1's entry must give, by this name in the kernel's symbols.
Spin_lock<Mword> erx_test_stop_spin_lock asm("erx_test_stop_spin_lock");
#endif

#ifdef ERX_TEST_MACHINE_STOP_LEADER_WAIT
#include "pm.h"

// The leader-wait test kernels only: CPU 2's shutdown hook, which the stop's
// reset runs, prints through printf as a reset that fails does, or under
// ERX_TEST_MACHINE_STOP_SPIN_HELD takes the spinlock, as platform_reset_dt's
// mapping takes one, while CPU 3 holds that lock for good, so the leader's
// end waits on it.
struct Erx_test_reset_line : Cpu_pm_callbacks
{
  void pm_on_suspend(Cpu_number) override {}
  void pm_on_resume(Cpu_number) override {}
  void pm_on_shutdown(Cpu_number cpu) override
  {
#ifdef ERX_TEST_MACHINE_STOP_SPIN_HELD
    // Declared here too: Fiasco's preprocess puts this class ahead of the
    // lock's definition.
    extern Spin_lock<Mword> erx_test_stop_spin_lock asm("erx_test_stop_spin_lock");
    (void)cpu;
    (void)erx_test_stop_spin_lock.test_and_set();
#else
    printf("erx: machine stop seed: the reset's line on cpu %u\n", cxx::int_value<Cpu_number>(cpu));
#endif
  }
};

static Erx_test_reset_line erx_test_reset_line;
#endif

PUBLIC explicit inline
App_cpu_thread::App_cpu_thread(Ram_quota *q)
: Kernel_thread(q)
{}

PUBLIC static
Kernel_thread *
App_cpu_thread::may_be_create(Cpu_number cpu, bool cpu_never_seen_before)
{
  if (!cpu_never_seen_before)
    {
      kernel_context(cpu)->reset_kernel_sp();
      return static_cast<Kernel_thread *>(kernel_context(cpu));
    }

  Kernel_thread *t = Thread_object::create<App_cpu_thread>(Ram_quota::root);
  assert (t);

  t->set_home_cpu(cpu);
  t->set_current_cpu(cpu);
  t->kbind(Kernel_task::kernel_task());
  return t;
}


// the kernel bootstrap routine
IMPLEMENT
void
App_cpu_thread::bootstrap(Mword resume)
{
  extern Spin_lock<Mword> _tramp_mp_spinlock;

  state_change_dirty(0, Thread_ready);		// Set myself ready
  auto ccpu = current_cpu();

  Fpu::init(ccpu, resume);
  // Note: The FPU state of a kernel idle thread is irrelevant,
  //       so no need to restore it on resume.

  // initialize the current_mem_space function to point to the kernel space
  Kernel_task::kernel_task()->make_current();

  Mem_unit::tlb_flush();

  Cpu::cpus.current().set_present();
    {
      auto guard = lock_guard(_pending_rqq.current().q_lock());
      Cpu::cpus.current().set_online();
    }

  // Release _tramp_mp_spinlock without releasing CPU lock.
  _tramp_mp_spinlock.set(1);

  if (!resume)
    {
      kernel_context(ccpu, this);
      Sched_context::rq.current().set_idle(this->sched());

      Timer_tick::setup(ccpu);
    }

  Rcu::leave_idle(ccpu);
  Mem_space::enable_tlb(ccpu);

  if (!resume)
    // Setup initial timeslice
    Sched_context::rq.current().set_current_sched(sched());

  if (!resume)
    Per_cpu_data::run_late_ctors(ccpu);

  Scheduler::scheduler->trigger_hotplug_event();
  Timer_tick::enable(ccpu);
  Erx_machine_stop::admit();
  cpu_lock.clear();

#ifdef ERX_TEST_MACHINE_STOP
  // The test kernel of tools/lib/erx/native_machine_stop.rb only: CPU 2
  // panics once the boot has had time to start every CPU and the root task,
  // so its run shows the stop asking the others.
  if (!resume && ccpu == Cpu_number(2))
    {
      printf("erx: machine stop seed\n");
#ifdef ERX_TEST_MACHINE_STOP_LEADER_WAIT
      erx_test_reset_line.register_pm(ccpu);
#endif
      while (Timer::system_clock() < 3000000)
        Proc::pause();
      // A tab and an escape sequence, which the report escapes.
      panic("machine stop seed on CPU 2\t\x1b[0m");
    }
#ifdef ERX_TEST_MACHINE_STOP_LOCK_HELD
  // And CPU 3 takes the printf lock just before that panic and never lets go,
  // with interrupts masked, so the stop's take of the lock fails.
  if (!resume && ccpu == Cpu_number(3))
    {
      while (Timer::system_clock() < 2900000)
        Proc::pause();
      (void)__libc_backend_printf_lock();
      for (;;)
        Proc::pause();
    }
  // And CPU 1 then waits for that lock, with interrupts masked, so it
  // answers the stop only from the lock's wait.
  if (!resume && ccpu == Cpu_number(1))
    {
      while (Timer::system_clock() < 2950000)
        Proc::pause();
      (void)__libc_backend_printf_lock();
      for (;;)
        Proc::pause();
    }
#endif
#ifdef ERX_TEST_MACHINE_STOP_SPIN_HELD
  // And CPU 3 takes the test kernel's spinlock just before that panic and
  // never lets go, with interrupts masked, and CPU 1 then waits for it, with
  // interrupts masked, so it answers the stop only from the lock's wait.
  if (!resume && (ccpu == Cpu_number(3) || ccpu == Cpu_number(1)))
    {
      while (Timer::system_clock() < (ccpu == Cpu_number(3) ? 2900000 : 2950000))
        Proc::pause();
      (void)erx_test_stop_spin_lock.test_and_set();
      for (;;)
        Proc::pause();
    }
#endif
#endif

  if (!resume)
    {
      Cpu::cpus.current().print_infos();
      WARNX(Info,"CPU[%u]: goes to idle loop\n",
                 cxx::int_value<Cpu_number>(ccpu));
    }

  init_workload();

  for (;;)
    idle_op();
}

PRIVATE
void
App_cpu_thread::init_workload()
{
  extern void (*_init_workload_app_cpu_table[])();
  for (unsigned i = 0; _init_workload_app_cpu_table[i]; ++i)
    _init_workload_app_cpu_table[i]();
}
