# The runtimes: ERTS and native code in user mode

A runtime is the second level of erXos's scheduling: the code in a domain
that runs lightweight processes on the executors its group's grant pays
for ([design-scheduler.md](design-scheduler.md)). ERTS is the runtime.
Its source, OTP 29.1.2, lives in erXos's tree as erXos's own code, and
erXos takes it apart and recombines it around the kernel's mechanisms:
ERTS keeps its scheduler of Erlang processes, its collector, its loader,
its JIT, its port layer and its distribution layer, and loses every layer
that only adapts it to a hosted operating system. Every ERTS domain runs
in user mode on one of three runtime images, linked from ERTS's two
builds: the system image, which the system domain alone runs and which
holds no OpenSSL; the interpreter image, which command domains and
deterministic mode run; and the BeamAsm image, which ordinary domains
run ([design-crypto.md](design-crypto.md#three-runtime-images-and-openssl-in-two-of-them)).
Native code, the programs of a session and the native shims of
drivers, runs in sub-spaces of an ERTS domain and uses `liberx`, the
library through which all code reaches the kernel. The architecture is
in [design.md](design.md); the kernel in
[design-kernel.md](design-kernel.md); domains, connections, frames and
exports in [design-domains.md](design-domains.md).

In short: ERTS keeps its scheduler of Erlang processes and the kernel
schedules ERTS's threads, through a small adapter at the edges
([Scheduling](#scheduling)); what ERTS assumes of a host never constrains
the design ([The inventory](#the-inventory)); every domain is an Erlang
node and each connection is a stock distribution entry over lanes, with
authority in the export table ([Connections in ERTS](#connections-in-erts));
a program is a port of its session ([Programs as ports](#programs-as-ports));
drivers are Erlang processes over the device NIF
([The device NIF](#the-device-nif)); no NIF blocks an executor
([NIFs and blocking](#nifs-and-blocking)); `liberx` is the only way to the
kernel and hands it values, never addresses ([liberx](#liberx)); musl is the
C library of every runtime and program
([The C library seam](#the-c-library-seam)); and ERTS's build machinery
stays behind one entry point ([The build](#the-build)).

## Context

ERTS was built for one node on a host operating system. It multiplexes
millions of processes over one scheduler thread per CPU, waits for input
in a poll set over file descriptors, drives ports through port tasks,
speaks to other nodes through distribution entries whose controllers are
ports or processes, and asks its host for threads, memory, time and
signals ([research](research-erts-host.md)). On erXos the host is the
kernel, the boundary between domains is a connection, and a program is a
sub-space the runtime created. The scheduler design asks runtimes to
follow a short contract: executors that park, events taken at safe points,
executors that never wait outside their domain, and optional hints
([design-scheduler.md](design-scheduler.md#the-runtime-contract)). This
document is how ERTS meets that contract, how its host requirements are
met, how its distribution and port layers carry connections and programs, and
what native code links against.

ERTS already has the shape the contract wants. Its schedulers sleep with a
compare-and-swap protocol on per-scheduler flags followed by a wait on a
thread event, so a park that checks an epoch maps onto it directly
([research](research-erts-internals.md#scheduler-sleep-and-wake)). Its
scheduling point, `erts_schedule`, runs between processes on the
scheduler's own stack with no lock held, and every 4,000 reductions at most
([research](research-erts-internals.md#the-scheduler-loop-and-run-queues)):
the natural safe point. Its dirty schedulers already separate work that may
take long or block from work that must not. Its distribution layer already
has one queue per peer, a busy state that suspends senders, and lazy
decoding of a message in its receiver; its port layer already links a port
to an owner, serialises a port's work, and reports an exit status.

ERTS stays out of the kernel. Every runtime runs in user mode, so the kernel
stays generic and a second runtime needs nothing from it that ERTS does
not also use ([Alternatives considered](#alternatives-considered)).

## Requirements

Functional requirements:

1. **Run OTP 29.1.2 applications** inside a domain with Erlang's semantics
   for processes, messages, links, monitors, code loading, ETS and timers,
   checked against stock OTP 29.1.2 on the development host.
2. **Meet the runtime contract** of
   [design-scheduler.md](design-scheduler.md#the-runtime-contract).
3. **Use the cooperation features when enabled**: published urgency,
   deferred preemption and status words, each switchable by the group's
   flags.
4. **Adapt to capacity**: change the number of active schedulers at a safe
   point when the group's capacity changes.
5. **Two execution flavours, three images**: the system image in the
   system domain, in every mode; the interpreter image in command domains
   and, in deterministic mode, in every other domain; the BeamAsm image by
   default in every other ERTS domain, the interpreter image where a
   domain's specification asks for it.
6. **Connections**: every cross-domain signal of Erlang's semantics (send,
   alias send, link, monitor, exit, spawn) over the domain's
   lanes, through the funnel, against the domain's export table, with stock
   Erlang's behaviour toward a process that does not exist for an
   operation the domain did not authorise
   ([design-domains.md](design-domains.md#exports)).
7. **Programs as ports**: a session's runtime starts, serves, signals and
   ends the native programs of its session as ports, within its own budget
   and group ([design-programs.md](design-programs.md#a-program-is-a-port)).
8. **Drivers in Erlang**: a driver process reaches its device through the
   device NIF alone, and no device can corrupt the runtime's memory through
   it ([design-system.md](design-system.md#drivers)).
9. **The root task**: `liberx` starts the system domain from the root
   capabilities, and the system domain creates, inspects and ends every
   other domain through the domain library
   ([design-system.md](design-system.md#the-root-task)).
10. **Hosted mode**: the runtime, its system services and native programs
    run as macOS processes on `liberx`'s hosted backend, under ASan, UBSan
    and `lldb`.
11. **Files through the namespace**: `prim_file` resolves every path
    through the domain's namespace ([design-files.md](design-files.md)).
12. **Code loaded by hash**: a module is named by the SHA-256 of its
    bytes, and a fetch from the code service checks it
    ([design-live.md](design-live.md#the-code-store)).

Non-functional requirements:

* **Speed.** Message passing, spawn and process switches inside an
  ordinary domain within 1.2 times stock ERTS in the same flavour on the
  same host CPU, because these local paths never enter the kernel (a
  target; [plan.md](plan.md) measures it under HVF against the host's
  stock OTP). A cross-domain message costs one copy into a lane, one copy
  out, and a decode in its receiver, with at most one kernel call per
  batch at each end ([Performance](#performance)).
* **Idle cost.** An idle domain consumes no CPU: every executor parks
  without spinning, with its next timer as its deadline.
* **Size.** The memory of a minimal ERTS domain is a budget that
  [plan.md](plan.md) sets from the host baseline
  ([research](research-baselines.md#erts-node-baselines-host-otp-2842));
  each runtime image is mapped from the boot image and shared by the
  domains that run it.
* **Compatibility checked, not assumed.** Every difference from stock OTP
  is documented with a test
  ([Erlang-visible behaviour](#erlang-visible-behaviour)).

Non-goals:

* POSIX as the base. POSIX is an optional personality for programs:
  nothing above the kernel interface depends on it, and Erlang code never
  sees it ([design-programs.md](design-programs.md)).
* Ports over operating-system processes or file descriptors: the port
  layer stays for erXos's own linked-in drivers, the lane driver and the
  program driver, and for nothing else.
* Distribution over TCP between erXos domains: domains reach each other
  through connections. TCP distribution to machines outside belongs to a
  network service ([design.md](design.md#networking)).
* A second runtime. The contract does not preclude one, and the funnel
  and lane code are a library any runtime can link, but none is designed
  without a user.

## Overview

```text
  one ERTS domain (user mode)
  +---------------------------------------------------------------------------+
  | Erlang code: OTP kernel, stdlib, the application; drivers; services       |
  |---------------------------------------------------------------------------|
  | ERTS (otp/): processes, signals, GC, ETS, loader, BeamAsm or interpreter  |
  |   scheduler: run queues, priorities, reductions, stealing, dirty pools    |
  |   distribution: one entry per connection, its controller a lane port      |
  |   ports: the lane driver, the program driver                              |
  |---------------------------------------------------------------------------|
  | adapter (otp/erts/emulator/sys/erxos/): park and wake, the event table,   |
  |   capacity, urgency, defer, memory, time, files, debug log; the export    |
  |   table; the lane and program drivers; the device, pipe and domain NIFs   |
  |---------------------------------------------------------------------------|
  | musl (threads, malloc, strings, libm) | libc++ (BeamAsm image) | liberx   |
  +---------------------------------------------------------------------------+
     executors: normal and dirty CPU schedulers    workers: dirty I/O, helpers,
          |  erx_park, lanes, memory, umtx          |  the gate worker; may block
          v                                         v
                        kernel (design-kernel.md)
       sub-spaces of the domain: its programs and native shims, each on a
       channel to a port of the runtime
```

**The life of a message.** A process sends to a process of its own domain:
ERTS copies the message into the receiver's queue and, if the receiver
waits, makes it runnable on a run queue; if that run queue's scheduler is
parked, the adapter wakes it with `erx_executor_wake`. No kernel call is
made unless a scheduler must be woken. A process sends to a process of
another domain: ERTS's distribution layer encodes a frame onto the connection's
distribution entry, whose controller is the lane port; the lane driver
copies the frame into the connection's outbound lane and, if its store of
the write position crosses the position the peer published in its reader
page, rings the peer's bell. In the peer, the
bell lists itself on the group's ready list and wakes a parked
executor; at the next safe point an executor takes the ready list, finds the
connection's label, and schedules the lane port's input task; the
scheduler that runs it copies each frame out of the ring once, runs the funnel against the export
table, and hands each accepted frame to `erts_net_message`, which queues
the still-encoded message to its receiver, where it is decoded when
received ([design-domains.md](design-domains.md#the-peer)).

**What changes in ERTS.** The adapter's edits to ERTS's own files are
confined to seams, listed by purpose in
[The edits outside `sys/erxos`](#the-edits-outside-syserxos); the sys
layer is `sys/erxos`. Everything else in ERTS, its node table and
distribution entries included, is unchanged or deleted.

## The inventory

Where ERTS and erXos each have a mechanism for the same job, erXos keeps
one: the better of the two, or a redesign. The measure is elegance and
simplicity first, speed second. Paths are relative to `otp/`; `beam/` is
`erts/emulator/beam/`.

### One mechanism per job

| Job | ERTS's mechanism | erXos's mechanism | End state | Why |
| --- | --- | --- | --- | --- |
| Choosing which process runs | per-scheduler run queues, four priorities, reductions, stealing, balancing, dirty run queues (`erl_process.c`) | none: the kernel schedules threads | **kept**, as the second level; sleep and wake, binding and `schedulers_online` adapted ([Scheduling](#scheduling)) | ERTS's scheduler is proven and fast, and switches without entering the kernel |
| Choosing which thread runs | the host's thread scheduler | the kernel's group scheduler | **the kernel's** | one CPU-time authority |
| Waiting for work | spin, then a thread event or the poll set (`scheduler_wait`) | `erx_park` with epochs | **redone** over `erx_park`; spinning short or off | no lost wakeup by construction; no budget burnt spinning |
| Readiness | the poll set over file descriptors, poll threads (`erl_poll.c`, `erl_check_io.c`), `enif_select` | IRQ objects bound to the group, taken from the ready list | **redone**: the event table replaces `erts_check_io`; a label names a port or a process ([The event table](#the-event-table)) | there are no file descriptors |
| Timeouts | per-scheduler timer wheels (`time.c`, `erl_hl_timer.c`) | park deadlines | **kept**: ERTS's wheels; a parking executor's deadline is its wheel's next expiry | the wheels are O(1) and per scheduler; the kernel needs only one deadline per park |
| Deferred reclamation | thread progress (`erl_thr_progress.c`) | none needed in the kernel | **kept** inside the runtime; a parked executor counts as asleep | proven, and the code barrier rides on it |
| Long-running C work | dirty CPU and I/O schedulers | executors and workers | **kept**: dirty CPU schedulers are executors, dirty I/O schedulers workers | the classes match what each pool may do |
| Memory | allocators over carriers from `erl_mmap` and `erl_mseg` over `mmap` | reserve, commit, decommit, release in the kernel, charged to the domain's budget | **kept** inside carriers; the primitives are kernel calls ([Memory](#memory)) | the domain budget protects other domains; inside a domain, `max_heap_size` is the bound |
| Threads, locks, thread data | ethread over pthreads; futexes on Linux | `liberx` threads and umtx | **kept**: ethread over the C library's pthreads, musl's on `liberx` natively and libSystem's hosted, with its events over umtx in every build ([Threads and synchronisation](#threads-and-synchronisation)) | the least change; umtx waits on private memory are allowed to executors |
| Messages inside a domain | signal queues | none | **kept** | Erlang's semantics are the system's |
| Messages between domains | distribution: node tables, entries, controllers, control messages, lazy decode (`dist.c`, `erl_node_tables.c`, `external.c`) | lanes, the funnel, the export table | **merged**: every domain is a node `<id>@<host>` with its domain id as creation, and each connection is one stock distribution entry, its controller a port whose driver speaks the lane; the funnel validates each frame before `erts_net_message`; the export table answers authority ([Connections in ERTS](#connections-in-erts)) | ERTS already routes every remote operation through one path, keeps flow control per entry, and decodes lazily in the receiver; a node per domain keeps its node table, `net_kernel` and its tools stock |
| References | per-scheduler counters (`erl_bif_unique.c`) | none | **redone**: AES-128 of a nonrepeating counter forms every reference; a local registry of the active aliases resolves them ([Unguessable references](#unguessable-references)) | identity is unique by construction; guessing an undisclosed reply tag has an explicit cryptographic bound |
| Ports | ports, port tasks, linked-in drivers, spawn drivers, `fd` ports (`io.c`, `erl_port_task.c`) | sub-spaces and lanes | **kept** for three linked-in drivers: the lane driver, the program driver and `ram_file_drv`, which `file:open(Bin, [ram])` needs and which reaches no operating system; spawn and `fd` ports, the forker and `erl_child_setup` dropped ([Programs as ports](#programs-as-ports)) | a port already has an owner, a link, serialised work, busy flow control and an exit status |
| Device drivers | linked-in drivers | Erlang processes over the device NIF | **redone**: a driver is an Erlang process; the C under it is the device NIF, parsing nothing ([The device NIF](#the-device-nif)) | a device that lies corrupts no memory |
| Operating-system adaptation | the UNIX sys layer, UNIX signals, dynamic loading | `liberx` | **dropped**; `sys/erxos` implements the little that remains (time, float conversion, the C path for standard output and error, `prim_file`'s platform layer, crash output, the adapter) | nothing to adapt to |
| Time | the time supervisor's correction over OS clocks (`erl_time_sup.c`) | the counter and the time page | **redone**: one clock; correction for imperfect clocks deleted; Erlang's monotonic and system time semantics kept | the counter is exact |
| Code from storage | `erl_prim_loader` through `prim_file` | boot-image slices mapped read-only | **kept**, with whole-file reads returning binaries over the slice's pages, without a copy, and an EROFS image's files read by the EROFS reader, preloaded Erlang, from blocks the hash-checking reader, `erx_verity`, returned; the code server checks the hash of every blob it fetches from the code service ([Code in the system domain](#code-in-the-system-domain)) | `init` and boot scripts need no change, and a slice's files are covered by the boot image's validation |
| Executing Erlang code | the interpreter and BeamAsm, one per build | memory objects mapped writable at one address and executable at another | **both kept**, as three runtime images: the system image, of the interpreter build without OpenSSL, for the system domain; the interpreter image, the same build with OpenSSL, for command domains and deterministic mode; the BeamAsm image for other domains ([BeamAsm](#beamasm), [design-crypto.md](design-crypto.md#three-runtime-images-and-openssl-in-two-of-them)) | the interpreter keeps generated code, JIT objects and C++ out of the trusted base and is deterministic; BeamAsm is up to four times faster; OpenSSL's constructor would run in any domain that maps it, so only an image without it keeps it out of the trusted base |
| Crash diagnostics | crash dumps to a file | a crash area handed out at domain creation | **redone**: the dump goes to the crash area, and the domain stops itself ([Crash handling](#crash-handling)) | one diagnostic path, read by the system domain |
| Tracing | trace sessions and tracers | the kernel trace ring | **both kept, one viewer** ([design-live.md](design-live.md#tracing)) | they observe different layers |
| Third-party code inside OTP's tree | asmjit (Zlib), PCRE2 (BSD-3-Clause WITH PCRE2-exception), zlib (Zlib), zstd (BSD-3-Clause, or GPL-2.0-only, used under BSD), Ryu (Apache-2.0 or BSL-1.0) | none | **kept**, each under its license; asmjit only in the BeamAsm image | they serve kept features |

### Everything else

Kept from ERTS: processes and their heaps, garbage collection and copying,
terms, maps, bignums and Unicode; the loader and the interpreter, with the
Perl generators; BIFs, less those of sockets and operating-system
processes, plus `erx`'s own; the port BIFs for erXos's drivers; the NIF
interface for statically linked NIFs, without `enif_select`; ETS,
persistent terms, atomics and counters; the external term format; atoms,
exports, funs, modules and records; links, monitors and aliases; ERTS's
process locks; tracing; and both execution flavours, one per image.

Kept from OTP's Erlang code: the preloaded modules less `prim_socket`,
`socket_registry` and `prim_net`, plus erXos's `erx_erofs`, the EROFS
reader, and `erx_file_remote`, the client of every file server
([design-files.md](design-files.md#erlang-clients-prim_file-and-erx_file_remote)); `kernel`, with `os:type/0` returning `{unix, erxos}`, `os:cmd/1`
raising `badarg`, `heart` and `erl_boot_server` not started, and
`net_kernel` started in every domain under the domain's node name with
erXos's carrier, and otherwise stock but for the edits listed below, the
hooks that start erXos's watchdog and console among them; `stdlib`
unchanged; `compiler` and `runtime_tools`, the latter without its trace
port drivers and its `dyntrace` NIF, both loaded and not started: the
release file gives each the start type `load`, so the boot script loads
its `.app` and puts it on the code path, the shell has `c:c` and `dbg`,
and nothing of either runs at boot, `runtime_tools`' `ttb_autostart`
included; `sasl` and `tools` where a
release asks for them. Each shipped application ships its beams, its
`.app` and its `include/*.hrl` headers, so code compiled on erXos finds
them through `include_lib` as on stock, and no `.appup`, since an update
replaces a whole slot; `public_key` also ships the image's trust store,
`priv/cacerts.pem` ([design-crypto.md](design-crypto.md#the-trust-store)). Every beam the emulator embeds or a release ships, the
preloaded modules included, is compiled from source by the runtime build with
`+deterministic`, the preloaded modules again by every build, since make's
rule for a beam names only its source and not the generated headers it
includes; `otp/` tracks no application's `ebin`, prebuilt beam or boot script,
only the fixtures of OTP's test suites and examples.
erXos's own Erlang code is applications of its own
under `erlang/apps/` ([design.md](design.md#repository-layout)), listed
after OTP's applications in the release file: `erx`, the runtime's
services (the carrier between domains, `erx_dist`, and its connection
agent, `erx_connections`; the log sink's handler, `erx_log_h`;
`erx_program`, `erx_device`, `erx_watchdog`, the console, the kernel log
and the namespace); `erx_files`, the Erlang file servers; one driver
application per device class, `erx_uart` and `erx_blk`, of which
`erx_uart` also holds the services on the system domain's UARTs, the host
link and the line service; `erx_shell`, the
command shell; and the system services and their clients: `erx_domain`,
the domain service, which only the system release ships; `erx_code`, the
code service; `erx_net`, the TCP/IP stack;
`erx_net_client`, its socket backends; `erx_web_line`, a session's line to
the web domain, which only the domain release ships; `erx_desk`, the
desktop programs, which the client script boots; and `erx_session`,
a session's domain. Every domain release ships at the least the base every
domain boots (`ReleaseFiles::DOMAIN_BASE`, `tools/lib/erx/release_files.rb`).

`erx`, `erx_files`, `erx_uart` and `erx_shell` have no application
callback. What of theirs must run, `kernel` starts. Its hooks start the
watchdog, the log service, the namespace's writer, `/tmp`, `/proc`, the
log's store writer and the console, the log service before the console
([design-log.md](design-log.md#the-kernels-records));
`net_kernel` starts the carrier that `-proto_dist erx` names; and
`logger` adds `erx_log_h` as its default handler and, outside the
system domain, the report filter `erx_report` (edit 57). The boot
script's code path names every application of the release before
`kernel` starts, so the code server finds each of these modules on its
first call, and `kernel` itself holds none of erXos's modules: its
`.app` file and its `Makefile` keep OTP's bytes. `kernel` therefore
needs `erx` and `erx_files` at run time without declaring them, so
every boot script on erXos names both: a release erXos builds always
does, and an embedded-mode boot of a release without them fails as
`kernel` starts. The other applications start through callbacks of
their own, under the start types the release file gives them: `erx_net`
with start type `temporary`, so that a crash loop in the stack ends the
stack and not the system domain, and `erx_session` with start type
`load` in the system release, so that it runs only in a domain whose
release holds it, where the session template's `-eval` starts it once
the domain holds its facets; `erx_web_line` starts from the session's
boot script, before the session reports ready, since the ready report
names the line as the mint of its facet.
`crypto`, `asn1`, `public_key`, `ssh`, `ssl` and `inets` ship in the
releases that ask for them, never in the system release, and the NIFs of
the first two are linked into the interpreter and BeamAsm images alone,
with OpenSSL 3.5; `inets` ships for its HTTP client, `httpc`
([design-crypto.md](design-crypto.md#otps-applications),
[HTTPS clients](design-crypto.md#https-clients)); a release only loads them, but a
release script may start an application the release otherwise only loads, declared
per script, as the Bluetooth domain's `bt` starts `crypto`
([design-bluetooth.md](design-bluetooth.md#the-bluetooth-domain)). The rest are
outside the shipped set.

NIF libraries: `socket` and `net` dropped; `prim_file` kept with erXos's
platform layer; `zlib`, `zstd`, `erl_tracer` and `prim_buffer` kept;
`prim_tty`'s NIF dropped, since a shell's driver renders in
`prim_tty`'s terminal-less mode over its tty (edit 38); and
erXos's own added: the per-byte primitives, the device NIF, the pipe NIF,
the domain library's NIFs and the watchdog NIF
([Per-byte primitives](#per-byte-primitives),
[The device NIF](#the-device-nif),
[The root-task entry](#the-root-task-entry)); and `crypto` and
`asn1rt_nif` kept in the interpreter and BeamAsm images alone. The
classification names, for each NIF, the images it is linked into. The
build derives this classification from ERTS's static NIF list (`erts/emulator/Makefile.in`),
so a NIF added upstream is neither kept nor dropped silently: the build
fails until the list names it.

### The edits outside `sys/erxos`

Everything the adapter adds lives in `sys/erxos`, the drivers and NIFs
included. The edits to ERTS's own files and to OTP's Erlang libraries are
these, grouped by purpose. Each number names one change of behaviour, however
many lines it touches, and is the name the code, the tests and other
documents use for it; which files and lines it touches is in the code and its
history.

**Scheduling** ([Scheduling](#scheduling), [NIFs and blocking](#nifs-and-blocking)).
1\. `scheduler_wait` parks with `erx_park` instead of the thread event or the
poll set. 2. `wake_scheduler` and the enqueue paths wake with
`erx_executor_wake`. 3. The safe point in `erts_schedule` runs the adapter's
plan: the ready list, capacity and urgency. 4. The pick of the next process
reads its job tag. 5. Schedulers are created as executors, pinned to the run,
and `+S` is derived from the grant. 6. A process carries a job tag, its
parent's or, under `erx_job:spawn/1`, a new one; `erx_job:tag/0` reads it and
`erx_job:mark/2` sets a tag's mark. 7. `defer` is raised and lowered around
the scheduler's and the allocators' critical sections, under
`ERX_GROUP_DEFER`. 68. A dirty scheduler charges every call its elapsed time
in reductions, on the dirty I/O pool as on the dirty CPU pool, where stock
charges one reduction a call; an interval the clock ran backwards is charged
the one-reduction minimum. 69. `erts_debug`'s dirty test BIFs run
`busy_wait` on either pool, so a test can charge a busy dirty I/O call.
70. No reduction counter of a dirty run queue can wrap under those charges: a
dirty charge leaves alone the balance counters, which only normal queues
read and which stock lets grow until they wrap, and the wakeup-other check, a
pure function, sums in 64 bits, since the schedulers sharing a dirty queue may each add
a charge before one of them looks, clamps the sum to `INT_MAX`, and keeps
its count within its limit on every queue kind, a dirty queue's holding at
the limit, so a backlog keeps waking a waiting dirty scheduler. `+swt low`
and `very_low` divide the decay by their power of two, as stock's mask
means; stock shifts by a negative count, which is undefined.

**Threads, CPUs, memory and time** ([Threads and synchronisation](#threads-and-synchronisation),
[Memory](#memory), [Time](#time), [What ERTS imports](#what-erts-imports)).
19\. Reserve, commit, decommit and release are kernel calls; `erl_mseg.c` and
the allocators sit above them unchanged. 20. The time supervisor's correction
over operating-system clocks is deleted: the counter and the time page are
the clock. 29. `ethr_thr_opts` takes `executor`, which creates the thread
with `erx_pthread_create_executor`. 30. The monotonic clock is
`erx_clock_ns`, without stock's `uname` check, which reads its buffer whether
or not the call succeeded. 31. ethread's events are the futex variant in
every build, over `erx_umtx_wait` and `erx_umtx_wake`. 32. The CPU count is
the boot information page's `cpuset`, in place of `sysconf` and
`sched_getaffinity`. 33. `statistics(runtime)` reads the group's usage from
`erx_group_info`, and fails with `notsup` where that is `unsupported`.
36. `__erxos__`, which every erXos build defines, turns off each block keyed
on `__APPLE__` or `__DARWIN__`, so a hosted build compiles what a native
build compiles. 40. The page size is `getpagesize()`, in place of `sysconf`.

**Starting and stopping a runtime** ([Starting a runtime](#starting-a-runtime),
[Configuration](#configuration)). 25. The environment and the node name come
from the boot information page, and the arguments arrive as the `argv` that
`erx_runtime_main` builds from it, the flags of the page's limits and grant
first; `erx_runtime_settings_check` then refuses a process table, atom table
or scheduler count above those flags. 41. `kernel_sup` starts `erx_watchdog`
as soon as a module with a NIF can load and `erx_syslog_sup` right after it,
before `user` ([design-log.md](design-log.md#the-kernels-records));
`kernel_safe_sup` makes the domain's file version counter and starts
`erx_ramfs_sup`, the domain's `/tmp`, as its last child
([design-tmp.md](design-tmp.md#starting-and-mounting)); `kernel_sup` starts
`erx_code_agent`, the domain's code server, as a `permanent` child after
`kernel_safe_sup`, in every domain but the system domain, so its end is
the domain's end and, in a domain of a supervised specification, the
domain's overlay is in place before any other application starts
([design-live.md](design-live.md#the-code-server)); and
`start_distribution false` leaves out only `net_sup` and `dist_ac`, so `rex`,
`global_name_server` and `global_group` start as on a stock node that is not
distributed. 65. Once the boot script has started every application, and
before any `-s`, `-run` or `-eval`, `init` sends the domain pid that
`erx_dist:boot/0` names its ready report,
`{erx_ready, #{connections => Agent, inspect => InspectAgent, provides => Provides}}`,
a key left out when no such agent is registered, and `Provides` naming
each mint by its name's text, a binary, which edit 9's safe decode takes
without making an atom, on which
`erx_domain:create/1` returns
([design-domains.md](design-domains.md#messages-between-the-domain-service-and-a-runtime));
edit 8 hands both agents to the system domain with `send` as the frame is
encoded, and `erx_facet:provide/2` refuses a mint after the report
([design-system.md](design-system.md#facets-a-configured-domain-serves)).
`init` then waits at most five seconds for the domain's facets by name, which
the connection agent, the one writer of the domain's facet registry (`erx_facets`),
keeps there before `-eval`, `-s` and `-run` look for them; a domain whose
answer is late boots on without it, and the system domain and a runtime that
is no node report nothing and wait for nothing. 68. Once its shutdown is
done, `init:reboot/0` ends with `erx_domain_lib:end_commit(reset)` and
`init:stop/0` with `erx_domain_lib:end_commit(off)`, which in the system
domain end the machine and elsewhere answer a refusal, after which the node
halts as stock's does
([design-system.md](design-system.md#shutting-down)); a reboot leaves its
code loaded, as a stop does, so the module is still there to call. 84. The application
controller keeps `init` as its group leader once `kernel` has started, so
every application master's group leader is `init`, which finds `user` by
name for each request, and a restarted console's `user` serves every
application.

**Connections and authority** ([Connections in ERTS](#connections-in-erts),
[design-domains.md](design-domains.md#the-peer)). 8. Encoding one of the
domain's own pids or aliases for a connection, a control term's sender
included, gives the peer `send` on it where it holds nothing yet; past the
table's bound it writes nothing and counts the failure for
`erx_dist:exports_refused/0`. 9. The distribution decoder takes a safe mode,
set in the system domain, which creates no atom and reports a refused atom
apart from a malformed term; `erx_dist:atoms_refused/0` counts the payloads it
refused for an atom. A control term refused for an atom ends the connection with
a log line naming the peer; no frame the funnel accepts names such an atom. 10. In the system domain, a message to a peer
whose entry's queue, the frames of `async_dist` senders included, is past the
manifest's `system_queue` is dropped and counted on the receiver instead of
suspending the sender, and any other signal that does not fit ends the
connection. 11. An entry counts toward `peer_held` each link and monitor a
peer's process holds with a local one and each signal ERTS queues for the
peer on behalf of no process, answers a new `LINK` or `MONITOR_P` past it
with `system_limit`, and ends the connection when a signal does not fit.
12. `erts_net_message` drops and counts a message whose decoded size, as the
funnel measured it, is past its target's `max_request`, the request limit a
facet sets on itself. 13. A process's exit clears its export holders, a
field of its own record. 14. An alias's registry entry, which holds its
export holders, exists exactly while its origin monitor is in a monitor tree
with an alias state: every insert of that monitor adds it, and every removal,
the exit path's and `unalias/1`'s included, removes it with its holders.
15. A process counts the bytes of its queued undecoded frames from other
domains, from the drain's queueing of a frame until its decode or the
process's exit, toward its queue quota and toward the size `max_heap_size`
limits. The drain leaves in the lane an authorised frame whose target is at
its quota and takes nothing more from that lane until the count falls below
it, and the decode or exit that brings it below schedules the lane port's
input again; a process about to wait in `receive` at its quota first decodes
every frame queued on it, which from then on counts toward its
`max_heap_size` alone, so no waiting process holds a lane paused, a
`gen_server:call` that skips older messages included. 16. Every message from
another domain, sent to a pid or to an alias, is delivered as
`{erx_origin, D, Msg}`, `D` the creation of the entry it arrived on, the
peer's domain id; nothing turns it off and no signal is wrapped. A spawn's
argument list, which ERTS passes to the child as its first message, arrives
wrapped and `erts_internal:dist_spawn_init/1` takes it out. The BIF
`erx_dist:owner/1`, behind `erx:owner/1`, returns the creation a pid,
reference or port carries, for the libraries of edit 59 that cannot call the
`erx` application. 18. A node's identity costs one edit at two sites
([Identity](#connections-in-erts)): the channel-number macros print the
creation of the node a term itself carries, so pids, ports and references
print their owner's domain id, and a pid of an ended domain still prints that
domain's id after a later domain of its name has connected, while
`dist_entry_channel_no`, which only the crash dump's node lines and
`erts_debug`'s `channel_number` read, stays stock; and
`list_to_pid`, `list_to_port` and `list_to_ref` map a number to this node's
entry or to the one connected entry with that creation, and answer `badarg`
for any other number, one two connected entries share, or one past its
field's width. 27. On a connection to another domain, the sender keeps every
operation the peer's funnel would refuse as malformed to itself, those on
its registered names and a spawn into the system domain: a send to
`{Name, Node}` is dropped in the one encoder of a send and counted for
`erx_dist:names_dropped/0`, a send toward a domain whose connection is not
up yet included; a monitor by name gets a local `DOWN` with
`noproc`, or `noconnection` at once toward a domain not connected;
`demonitor` sends nothing for a monitor never carried; and a spawn toward
the system domain's node, the node the boot page's system connection
names, which serves none, fails at once with `noconnection`, so stock code writes no
frame the receiving funnel refuses
([design-domains.md](design-domains.md#frames)). A peer is another domain
when its node name is at this node's host name, the rule of
`erx_dist:select/1`. 56. A distribution entry that goes down with a reason
`{domain_down, D, Info}`, `D` exactly the creation the entry had, fires every
link, monitor and pending spawn it held with that reason, where stock fires
`noconnection`; every other reason fires `noconnection` as stock does. The
reason is copied once into the connection's record of links and monitors,
which every one of them holds, so it outlives the cleanup's yielding passes.
A `DOWN` still travels with the immediate `noconnection`, since a `DOWN`
with any other reason is a message the peer could have sent, and its receiver
substitutes the record's reason. The reason reaches
`net_kernel:monitor_nodes/2`'s `nodedown_reason` from the cleanup's own
copy, as stock passes it, and a record made dead with no connection, as
`link/1` and `monitor/2` make on a connection already down, fires
`noconnection`. `Info` is small, a tag or a tag and a
status, and only a process of this domain that can end the entry's port
chooses it. 66. On an up connection to another domain, `link` and `monitor`
of a pid of the peer's node name with a creation that is not the
connection's, an ended domain's pid or a forgery, are answered locally as
stock answers a pid of an earlier run of this node, and send no frame: the
peer could answer only in that pid's name, which the asker's funnel refuses
by the sender rule (D6 of [design-domains.md](design-domains.md#the-funnel)).
`erts_dist_other_run()` decides, under the entry's lock, from the entry's
state and creation alone, and the link is decided again as it would be
sent, so a connection replaced in between gives a process that does not
trap exits the exit stock gives it for a dead remote pid.
67. `erlang:send/3` takes the option `notify` beside `nosuspend`: a sender
the busy check refuses gets exactly one `{erx_lane_ready, Node}`, where a
suspended sender would resume ([Connections in ERTS](#connections-in-erts)).
84\. `net_kernel` gives an accepted connection to a node the `erx` carrier
selects the node's entry pending under a setup process, ending that process
with `remarked`, whatever the two node names; stock compares them and may
refuse the accepted connection with `nok_pending` instead. Two domains have
one connection, made by one party, the system domain, so there is no
second handshake to choose against, and the accepted connection is the one
`erx_dist:setup/5`'s process asked for or one made at the same moment for
another reason; the entry keeps its connection id and its waiters
([design-root-session.md](design-root-session.md#connections-on-demand-the-carrier-asks)).
A node of another carrier keeps stock's arbitration.
83\. No group leader crosses a domain. A child spawned by a
`SPAWN_REQUEST` from another domain of this machine takes this domain's
`init` as its group leader, whatever the request names, in `dist.c`'s
spawn-serving code; toward another domain the sender writes its own `From`,
the calling process, in the request's `GroupLeader` slot, so the caller's
group leader is never encoded into a frame and never exported. In `bif.c`,
`group_leader(GL, Pid)` fails with `badarg` in the caller's runtime, and
writes no frame, when `GL` or `Pid` is a process of another domain of this
machine, and `erts_set_group_leader`, which every change to an existing process's group leader reaches (`erts_internal:group_leader/3` and a `GROUP_LEADER` from another machine included), refuses a leader of another domain; a spawn request from another machine that names one also gets `init`. The io protocol has the server apply code its client names
(`io:format`'s request carries a module, function and arguments that `group`
applies), so a leader in another domain would let any domain that can
message a group run its chosen code in the terminal's domain; refusing
rather than dropping reports no success that did not happen, and the
refusal depends on the pids' nodes alone. A node of another machine keeps
stock behaviour. The `system_domain` suite's `group_leader_cross`
checkpoint tests the spawn, `group_leader/2` and, through
`erts_internal:group_leader/3`, the setter, and the funnel refuses `GROUP_LEADER`
([design-domains.md](design-domains.md#frames)).

**Libraries that take the envelope** ([design-domains.md](design-domains.md#the-peer)).
58\. Every receive of a call's reply in `gen`, `do_call` and the
`send_request` family, also takes `{erx_origin, D, {Tag, Reply}}`; `Tag`
holds the call's own alias, which only the callee's domain was handed, so the
reply's domain needs no check. 59. `gen_server` and `gen_statem` take the
start option `{erx_serve, any}` or `{erx_serve, own}`, the default: under
`any`, `{erx_origin, D, {'$gen_call', {Pid, Tag}, Req}}` is a call when
`erx_dist:owner/1` gives `D` for `Pid` and for the alias in `Tag` when it
holds one, and is dropped otherwise, and an enveloped `'$gen_cast'` is a
cast; every other message, and every one under `own`, reaches `handle_info`
or the info event as it arrived, `{system, _, _}` in its envelope included.
64. The library calls that turn a connection's
`noconnection` into a node-level result do the same for edit 56's
`{domain_down, D, Info}`: the spawn calls whose spawn gets it as its error
reply return a pid that exits with `noconnection`, `gen:call` exits
`{nodedown, Node}`, and `erpc` raises `{erpc, noconnection}`, so `rpc`
answers `{badrpc, nodedown}` and `rpc:multicall` counts a bad node. Raw
links, monitors and `spawn_request` replies keep the reason. Each matches the
shape alone, and any process can make a monitored process exit with it, as
with `noconnection`, so the result tells a caller no more than stock's does.
28. `net_adm:ping/1` toward a node at this machine's host name calls
`net_kernel:connect_node/1`, which asks the system domain for an
introduction when the two are not connected, then answers `pong` when the
node is `node()` or a member of `nodes()` and `pang` otherwise, and never
calls the peer's `net_kernel` or disconnects the node as stock does after a
failure: a connection between domains exists only by introduction, so a
ping has nothing to try beyond asking for one. `pong` says the two domains
are connected, not that the caller may spawn in the peer
([design-root-session.md](design-root-session.md#connections-on-demand-the-carrier-asks)).
A ping of another machine's node is stock's.

**References** ([Unguessable references](#unguessable-references)).
17\. A reference's identity is four words from `erx_ref_permute`, from one
source per thread; creation, comparison, hashing, text and encoding keep all
four, and an alias's owner pid and a resource's pointer are local metadata
beside them. The decoder takes exactly four words for a reference of this
node, resolves an alias through the registry, and resolves a resource
reference only outside a connection; the timer service finds a timer's
scheduler by deciphering its reference.

**Code loading and the JIT** ([BeamAsm](#beamasm),
[Code in the system domain](#code-in-the-system-domain)). 21. In the system
domain, `prepare_loading` accepts only bytes in installed storage.
23\. Executable memory is a JIT object mapped twice. 24. The translator's
error paths fail a load instead of ignoring an error. 86. A `select_val`
whose failure falls through to the next instruction, the small-integer half
that `split_values` makes of a select that also matches bignums, takes a
search and never a jump table, whose gaps need a failure label, as in the
interpreter. 48. The generated `erl_parse` has no `-file` line naming the
machine that generated it, since `stdlib` would not rebuild after a source
edit with one. 49. `erlang:system_info(compile_info)` answers `N/A` for the
flags and `config.h`, which name host paths, on erXos's targets.
76\. `erts_internal:prepare_loading/2`, which parses a module and builds its
code in one call that never yields, runs on a dirty CPU scheduler, as stock
already runs a large `integer_to_binary/1`, so a normal scheduler keeps
running processes while a module is prepared. Stock prepares on the calling
normal scheduler, which runs nothing else until the call returns, so on a
slow machine with one normal scheduler a large module would hold the system
domain's watchdog pet past its deadline
([design-fiasco.md](design-fiasco.md#the-watchdog)). A dirty call's shadow
process carries its caller's group leader, so the loader reports a refused
module to the caller's group leader, as on a normal scheduler. A load shows
as a dirty call does: edit 68 charges it its elapsed time in reductions,
where stock charges one, and a trace of running processes sees the caller
scheduled out and in around it.
`test/integration/runtime_prepare_loading_test.rb` pins it.
77\. `prim_eval:'receive'/2`, which runs erl_eval's match of an interpreted
receive on each queued message, hands the match a copy of the message on the
heap, made by `erts_internal:msgq_hand_out/1` (edit 78). Stock hands it the
message where it lies, often a fragment still attached to the queue, and
relies on `loop_rec`'s delay of collection; but the match is Erlang code, and
its first binary pattern loads `eval_bits` through the code server, whose
receive ends the delay, after which `code:ensure_loaded/1` collects the heap
and moves the queued message's terms out of its fragment, an upstream bug
that corrupts the message and faults the emulator.
`test/integration/runtime_eval_receive_test.rb` pins it.
78\. `prim_eval:'receive'/2` removes exactly the message its match accepted,
whatever the match runs, or removes nothing. The match is Erlang code that can
run receives of its own (a module load through the code server, a guard call
through erl_eval's function handler), so the receive in progress is suspended
while it runs: `erts_internal:msgq_hand_out/1` holds the message at the save
pointer in a frame of a per-process stack of at most eight, with the receive's
timer and the address its timeout resumes at, returns a heap copy, and leaves
the queue as a receive finds it on entry, the save pointer at the first
message, collection not delayed and no timer, so a nested receive sees every
message. `msgq_finish/2` takes the held message when the match accepted it and
otherwise moves past it, restoring the timer with the time it had left; when a
removal took the message meanwhile, the receive scans again from the first
message. `msgq_release/1`, in a `try` around the match, abandons the receive on
any exception, and `hibernate/3` drops the frames with the stack that held
them. Every unlink of a message from the queue goes through
`erts_msgq_count_removed`, which keeps the queue length and clears the frames
holding that message before it can be freed, so a set frame names a message
still queued; the source check's `msgq-length` rule refuses a line of ERTS's C
or C++ that lowers the length outside that function and the two
initializations of an empty queue. Only the frame on top answers to its token,
a small integer, and
a ninth nesting raises `system_limit` and takes no message. Stock keeps its
place in the save pointer across the match, so a nested receive starts there,
skipping earlier messages, and moves it to the first message, after which the
match's `remove_message` takes the queue's first message instead of the one
matched; an exception out of the match leaves the save pointer mid-queue and
collection delayed; and a timer that fires while the match runs resumes the
process at the receive's timeout instruction on the match's frame, which
faults the emulator. `remove_message`'s body is one function,
`erts_msgq_take_msg`, for the interpreter, the JIT and `msgq_finish/2`, and a
timeout ends any collection delay. Moving back to a held message walks from
the first message, so an interpreted scan of a long queue costs time
quadratic in its length ([todo-performance.md](todo-performance.md)).
`test/integration/runtime_eval_receive_test.rb` pins it.

**Ports, NIFs and drivers** ([Programs as ports](#programs-as-ports),
[The event table](#the-event-table)). 22. `enif_select` is removed; the
device and pipe NIFs register events through the event table. 26. `open_port`
accepts only erXos's linked-in drivers; the spawn, `fd` and forker paths are
deleted. 71. A driver may set `ERL_DRV_FLAG_ERX_NO_CONNECT`, and every
connect to its ports is then refused as one of the wrong form is:
`port_connect/2` raises `badarg`, and a `{Pid, {connect, NewPid}}` port
message sends the owner `badsig`. The program driver sets it, so a program
port's owner is always the process that opened it.

**The console and the terminal** ([The console and standard I/O](#the-console-and-standard-io),
[design-shell.md](design-shell.md#the-terminal-relays-protocol)).
34\. The crash dump goes to the sink of [Crash handling](#crash-handling),
with no `open`, `fdopen` or thread suspension. 35. `display_string/2`'s
standard-input branch, which feeds a terminal through `TIOCSTI`, is compiled
out; its write loop adds to the offset only what a write wrote, retrying an
interrupted or blocked write at the same offset, where stock adds the -1 too;
`display/1` formats into a temporary buffer and goes on as `display_string/2`
does; and while another process holds `erx_tty_owner`, both trap to
`erx_output:write/2`. 37. Each `write` is `erx_output_write`, under the same
signature, and the retry loops around it stay, since natively it never
answers blocked. 38. `prim_tty`'s `isprint/1` is the ASCII printable test and
`wcwidth/1` answers from `erx_width`, the system's one width table
([The C library seam](#the-c-library-seam)), so terminal-less rendering
reaches no NIF and counts the columns the terminal and musl count; `isatty/1`
answers `false` and the terminfo calls answer that no capability exists, which is what
`io_ansi` reads when a terminal has no terminfo.
79\. `prim_tty` shows a C0 control character other than tab, newline, return and escape as `^` and the character
with bit 6 set, caret notation (NUL as `^@`, Ctrl-A as `^A`, US as `^_`; DEL stays
`^?`), and counts the two columns as one character of the line, so the editor's one step
over it moves over or erases both. Stock sets bit 5 instead and shows NUL as `^ ` and Ctrl-A as
`^!`, and counts two characters, so deleting the character leaves its `^`: upstream bugs.
`test/host/prim_tty_caret_test.rb` and `test/integration/runtime_console_test.rb` pin it.
80\. `edlin`'s editing calls take the read's damage and return it,
`edlin:edit_line(Input, Cont, Damage)`, and `edlin` takes a loss of input as it takes the
end of input, as an input of its own, `lost`, which `group` passes for an ask answered
`{read, Ref, lost}` ([design-live.md](design-live.md#lost-input)): it drops any escape
sequence under way, rings the bell and damages the read. An inserted character that edit
73's bounds refuse damages the read too, since it is input lost. A NUL is an ordinary
byte: `edlin_key` reads it as stock does, a key bound to nothing, and after a CSI digit
it ends the sequence and is read again, by edit 73's rule, where stock crashes. 81\. Every
line `edlin` finishes leaves it through one function, whether on Enter, at the end of
input, or on an accepted history search, which `group` hands back to `edlin` to finish
rather than finishing it itself. While the read is damaged no line is finished: the bell
rings and editing goes on, and at the end of input the line is dropped and `edlin` hands
the end of input on, which `group` gives the reader in place of a line, so the read ends
rather than waiting for an end the console sends only once. The damage ends only when an
explicit discard, or an edit that removes text, empties the whole edited buffer, every
line of a multi-line edit together, or when `Ctrl-C` or the end of input ends the read; a key that leaves an empty
buffer empty, a history move and a search keep it, and while the read is damaged a history move
keeps no line to come back to, so a damaged line never returns once emptying a recalled line has ended
the damage. Text keeps the damage of the read it came from: the kill buffer holds it beside the text, so
a yank of text killed in a damaged read damages the read it lands in, the same request or a later one.
A refused Enter drops the rest of the delivery that carried it, with its one bell, so what that delivery
carried after the Enter, a password meant for a later read with echo off among it, is not echoed into
the line; a later delivery edits the line, damaged still. `group` keeps the damage in each input
request's state, and a loss damages every unfinished request, the current one
and each one set aside, since the group's one ask may be answered to a request
other than the one the lost bytes were meant for, and a request starts damaged while
any unfinished request of the group is damaged, the group's damage being that derived
fact and stored nowhere; the damage is saved and restored with its request when
`group` sets the request aside for a nested read and resumes it, and gone with its
answer, and passes it into every `edlin` call, so no line state `group` rebuilds can lose
it, and the end of one request clears only its own. A damaged request that ends
with an error, rather than by `Ctrl-C` or at the end of input, leaves its loss held
for the group's next ask, beside the ask, so the next request takes it first: every request ends
through `pop_state/2`, which takes how it ended and holds the loss at every ending but those two;
input an error drops with its request is held the same way, and an answer to no outstanding ask, a
loss or characters the group cannot place, damages every unfinished request and is held as well. In dumb mode a damaged read returns no line
until `Ctrl-C` or the end of input ends it, and `erx_console` puts no group in raw mode. So
every character a group takes after a loss lands in a damaged request until the user
discards one, and no shell that edits with `edlin`, the Erlang shell
or `erx_shell`, runs a line that lost bytes; the user empties the buffer to go on. Stock
has no loss event. `test/host/edlin_lost_test.rb` pins both, through `edlin` and through a
group, nested reads among them. 82\. `group` watches the process that asked for input
while its request is unfinished: it monitors the requester when the request starts and
drops the monitor when the request ends through `pop_state/2`. A requester that ends,
local or of another domain alike, abandons its request, which ends as an error, so it
gets no reply and holds the loss of a damaged read as edit 81 does, in xterm erases the
line shown as a request set aside does, and leaves the typed input for the next
request; a request set aside whose requester ends is dropped, and a request from a
process of the node that ended before the group read it is dropped at once and takes no
line the group holds. Stock leaves a dead reader's request in the group, which takes the
next line typed and gives it to nobody, and the shell's job leader had to guard against
that by dropping the requests of its dead local processes, which it cannot do for a
remote pid. `test/host/edlin_lost_test.rb` pins it, each case with a seeded fault
([design-live.md](design-live.md#lost-input)).
39\. `standard_error` calls no `prim_tty`: its encoding is `unicode`, and it
writes with `erlang:display_string(stderr, Bytes)`, which waits as any
process's write does. 42. While another process holds `erx_tty_owner`,
`halt/2` with `{flush, true}` traps to `erx_output:halt/2`, which drains the
tty before it halts. 43. `logger_simple_h` builds each event's text on one
line, a format string applied to its arguments, and prints its
`erx_text:escape_line/1` and a CR-LF in one `erlang:display_string/2` ([design-live.md](design-live.md#the-console)).
44\. `shell:prompt_width/1` asks no group when `erx_console` calls it.
45\. `user_sup` starts `erx_console_sup` in place of `user` when the flags
hold `-user erx_console`, whatever `-noshell`, `-noinput` and their kin say,
since `erx_console` reads those itself; that supervisor starts the console
again whenever it ends, and each start registers a new `user`.
46\. `user_drv:whereis_group/0` reads the group from `erx_console`'s process
when `user_drv` is not running: the current group while the Erlang shell
runs, and `undefined` while a command shell has the input. 47. The break menu
prints no clear-screen sequence, so it asks no terminal whether to.
55\. The driver's `suspend`, which `erx_console` sends for `Ctrl-Z`, reaches
the group's shell as `{Group, suspend}`, as an interrupt reaches it as an exit
signal, so the command shell can stop its foreground job
([design-shell.md](design-shell.md#job-control)). 72. A group has at most one
ask for input outstanding: every point at which its line editor waits for
more sends the driver `{self(), read, Ref}` only when no ask is outstanding,
and keeps `Ref` outside the input state a nested request pushes and pops. The
answer `{Drv, {read, Ref, Chars}}` ends the ask and is taken as stock takes
`{Drv, {data, Chars}}`; the driver never answers an end of file, since the
line's end comes as `erx_console_eof`. A session's console reads its tty only
for an outstanding ask, one byte at a time, so the group is never handed a
byte past the key that ends its line, and the system console reads its own tty
the same way ([design-live.md](design-live.md#lost-input)). No stock driver minds the ask's
new shape: `ssh_cli` matches it with none of its clauses but the last,
which ignores it (`ssh_cli.erl:280-338`), and `user_drv`, the one driver
that reads stock's count (`user_drv.erl:501-505`), does not run where
`erx_console` does. 74. A group started with
`{readers, shell}` takes an input request and a `setopts` only from the
process it started as its shell, and answers any other process
`{error, enotsup}`, changing nothing; `erx_console` starts every shell's group
but the Erlang shell's so, and the default, `{readers, any}`, is stock's. In
every group, the output dispatcher answers a request that is not output
`{error, request}`; stock's fallback there crashes the group and ends its
shell, an upstream bug. So no job's process can take a key meant for the
shell or change its echo or encoding. 73. The line editor's answer for a key
depends on the key's characters alone, never on where its input was cut, and
what it holds for one line is bounded however much is typed:

* The end of its input only makes it wait, wherever one more character can
  still continue a sequence. A digit or semicolon continues a CSI sequence
  only while the sequence holds fewer than 15 characters, so the editor holds
  at most 15 characters of an unfinished key and a complete key has at most
  16; stock accumulates every digit, so `ESC [` and an endless run of digits
  would grow the group with no line ever ending.
* A character that cannot continue a sequence ends it as an invalid key and
  is read again from scratch, so a NL ends the line; a digit past the CSI
  bound is read again as text. Stock takes it into the invalid key, so `ESC O` and
  then NL never ends the line, or has no clause for it, so `ESC [ 3` and a NL
  arriving together crash its parser.
* A complete key ends at its last character, where stock takes one more `~`
  into it; a `shell_keymap` entry that is not exactly one key is refused.
* An escape prefix keeps the `tab_expand` mode, and a key that a mode hands
  to another is read there again from its first character.
* `new_line` adds its redraw after the requests gathered before it, in their
  order, where stock reverses them.
* A line holds at most 65,536 codepoints, all its lines together, and a
  grapheme cluster at most 32, which bounds the cost of merging a combining
  character into its cluster. An operation whose result would hold more is
  answered as `beep` is, leaving the line as it was. A received character
  the bound refuses is dropped with a bell, as FreeBSD's `ttydisc_rint` drops
  a byte that finds the input queue full and rings the bell under `IMAXBEL`
  (`sys/kern/tty_ttydisc.c:1220-1236`), and is input lost, so it damages the
  read as a loss does (edit 80, [design-live.md](design-live.md#lost-input));
  any other operation the bound refuses, a yank, a history recall or a
  format, changes neither the line nor the damage. The count is kept beside
  the line, so an insert costs the same however long the line is, and both
  bounds are checked around the one function that applies every operation,
  so no operation is listed. A heap limit on the group would bound it too,
  but would end the session's console, and every shell on it, at a paste. A
  line the editor cut is damaged, so it never runs, whatever rc's own 4 KiB
  bound ([design-shell.md](design-shell.md#failure-handling-diagnostics-and-debuggability)).

So `edlin` gives a key the same action in every mode whether its characters
arrive in one call or one per call, as libedit's `read_getcmd` reads on while
what it has read leads a bound sequence (`contrib/libedit/read.c:255-270`, at
FreeBSD commit `95719d8a`). `group`'s clauses for a history key and for the
end of a search still drop what follows the key in the same call; a session's
console hands its group one character per answer, so they have nothing to
drop unless a `shell_keymap` binds one of those keys to a character from
U+0080 to U+00FF.

**Shell and tracing tools** ([design-live.md](design-live.md#erlang-in-every-domain),
[design-live.md](design-live.md#tracing)). 50. `shell_default` exports
erXos's shortcuts (`ps/0`, `i/1`, `domains/0`, `source/1`, `trace/1`,
`trace_stop/1` and `attach/1`), each a one-line call of its `erx` function,
and lists them in its `erx_shortcuts` attribute. 51. `erx_trace_ring:read/3`
and `clocks/0` are BIFs. 52. The spawn option `{erx_untraced, true}` keeps a
process out of every trace session for its whole life, whenever the session
opened: it takes no session's flags at creation, its parent's `set_on_spawn`
included, and the call-trace, meta-trace and return-to paths skip it as they
skip a `sensitive` process. `process_flag(sensitive, _)` leaves it set. Unlike `sensitive`, it hides
nothing from
`process_info` or crash dumps and leaves `save_calls` and `seq_trace` alone.
`erx_trace` spawns its own processes so. 53. A function defined at the prompt
has each of its calls resolved, and is itself refused, by name and arity: a
shortcut listed in `erx_shortcuts` answers `shell_default` at its own arity
only, and every other call gets stock's answer by name; a call of a quoted
name resolves by its atom, where stock's shell dies of a `case_clause` on
`'Foo'(X)` and sends `'self%x'(X)` to `erlang`.

**Network** ([design-network-stack.md](design-network-stack.md#the-backend),
[name resolution](design-network-stack.md#name-resolution)). 54. `inet_backend`
takes a third value, `erx`, the default, for which `gen_tcp` and `gen_udp`
use `erx_gen_tcp` and `erx_gen_udp`, whose sockets are `{'$inet', Module, Pid}`
terms that `gen_tcp`, `gen_udp` and `inet` already dispatch on; `getifaddrs/0`
and `gethostname/0` ask the domain's network grant. 62. `inet_dns` keeps raw
the data of every record type it has no format for, the types OTP names
without one included, and A, AAAA and WKS of a class other than IN; stock fails the whole decode with `function_clause` on
such a reply, which any host on the path can forge, and crashes the
resolver's caller, an upstream bug. 63. Where `crypto` is not loaded,
`inet_db` draws its random ranges from `erx_bytes:entropy/1`, so resolver
query IDs and the backend's random ports come from the kernel's generator in
a domain without `crypto`, as the network domain is, and not from a counter
an off-path host could guess (RFC 5452). Where `erx_bytes` is not loaded, as
on stock OTP, the counter stays; a failed read raises in the resolver's
caller rather than fall back to it.

**Logs and reports** ([design-log.md](design-log.md#reports-carry-no-term)).
57\. `erx_log_h` is the `default` handler where nothing configures one and the
logger's type is a standard device, so every domain's events go to the log
sink; `error_logger:tty/1` switches it as it does `logger_std_h` and never adds
a second handler on `standard_io`
([design-live.md](design-live.md#the-console)); and outside the system
domain the report filter `erx_report` runs ahead of the configured primary
filters, before any application starts a process. 75. A process keeps the
terms it holds out of its reports when the module that speaks for it, its
initial module or the callback module `gen_statem` last changed to, exports
`format_status/1`: its crash report passes the reason through that function,
shows the mailbox and dictionary empty, as stock shows a `sensitive`
process's, its `sys:get_status` shows the dictionary empty too, and the crash and terminate reports show each stack frame with its
arity alone. A process that does not hide its terms is reported as stock
reports it, except when its `format_status/2` crashes: then `gen_statem`'s
terminate report shows `gen`'s text for its state, data and reason, and
`gen_server`'s an empty sys log, where stock shows them raw. `group`'s
`format_status/1` hides the shell history, the line being typed, the driver's
waiting input, the sys log and `edlin`'s kill buffer, which the group keeps in its state; stock's crashes on every call. The
`gen_statem` and `group` failures are upstream bugs. Hiding is for reports, which leave the domain:
`process_info/2`, `sys:get_state/1`, `sys:trace/2`, `sys:log/2` and tracing are not reports and show a
process's terms whole, to its own domain's code only, since the domain is the trust boundary and a `sys`
call from another domain arrives in the `erx_origin` envelope and is never answered; the trace facet that
leaves the domain carries only its fixed flags ([design-live.md](design-live.md#tracing)), none of which
shows a term.

Nothing changes in `erl_ptab.c`: processes take their pids as stock ERTS
allocates them. Nothing changes in the node table's keys, the decoder's test
for the own node, channel creation or `do_send`: every domain is a node of its
own name, so a pid of another domain belongs to another node exactly as on a
stock node. The interpreter build, and so the system and interpreter images,
is built without the JIT's edits: 23, 24 and the `select_val` one.

### What ERTS needs and what the adapter adds

ERTS needs only part of the adapter to run at all: the sys layer over
`liberx`, threads, memory, time, the debug log and files, and scheduler
sleep over `erx_park`. Every cooperation feature, urgency, deferral and
status words, sits behind its group flag, so ERTS also runs with all of
them off, the baseline each is measured against; [plan.md](plan.md) orders
the work. ERTS's Erlang-visible behaviour is checked against stock OTP
29.1.2 on the host throughout
([Verification and testing](#verification-and-testing)).

## Invariants

| Invariant | Why it holds | What would break it | How it is checked |
| --- | --- | --- | --- |
| **R1.** No kernel event re-enters ERTS | the kernel never transfers control to a runtime ([design-scheduler.md](design-scheduler.md#invariants), S1); the adapter reads events only in `erts_schedule` and before parking, where the scheduler holds no lock | an adapter hook called from a signal-like path, or event handling inside a critical section | a source check that the adapter's event functions are called only from `erts_schedule` and the park path; the deterministic-mode test of [design-scheduler.md](design-scheduler.md#invariants) S1 run under ERTS |
| **R2.** A scheduler never misses work it was woken for | the adapter reads the group and slot epochs before it checks its run queue, the ready count and its aux work, and parks with those epochs; every enqueue that targets a parked scheduler calls `erx_executor_wake`; ERTS's sleep flags keep their compare-and-swap protocol | a park with epochs read after the checks; an enqueue that skips the wake | the park protocol's exhaustive model with ERTS's sleep flags added; a storm test of cross-scheduler wakes and doorbells, every message delivered |
| **R3.** No executor waits outside its domain | ERTS's normal and dirty CPU schedulers are created as executors, so the kernel refuses their blocking calls (S3); the adapter's own waits are `erx_park` and umtx waits on private memory; the gate worker, which waits on the domain's fault gate, is a worker; no lock an executor takes is held across a worker's blocking call in ERTS's or the adapter's code, so a umtx wait never waits on another domain | a scheduler created as a worker; an adapter path that waits on an IRQ object or an IPC gate; a lock held across a blocking call, which a NIF can still do, as it can stall a scheduler on a host, bounded by that call's deadline | the thread-creation code checks the class it passes; E-S10 counts refusals over OTP's suites |
| **R4.** Code is executed only from memory mapped executable, never writable in the same mapping, and only after its runtime made it coherent | BeamAsm writes through the writable mapping of a JIT object and publishes through ERTS's code barrier, which makes every scheduler execute an instruction barrier before the code is reachable; the kernel refuses writable and executable together (K8) | publishing before the barrier completes | ERTS's code-loading tests under BeamAsm on four CPUs, with reloads in a loop |
| **R5.** A domain's runtime spends only its own budget and grant | every page it uses is committed in its own space and charged to its budget; every thread is in its own group or a child of it | none within the runtime: both are kernel-enforced | the kernel's tests; a test domain that exhausts its budget and its grant |
| **R6.** A frame reaches ERTS's distribution code only after the funnel accepted it against the export table on the lane it arrived on | the lane port's input task, which ERTS runs under the port's lock, is the only caller of `erts_net_message`, and it calls it only with a frame the funnel returned as accepted, or to have ERTS send the answer or deliver the over-limit exit the funnel chose for a frame it judged; the funnel is the only reader of a lane's ring; the peer's identity is the lane's, never a field of the frame | a second caller of `erts_net_message`; a read of a ring outside the funnel; a frame handed on after a refusal | source checks for both chokepoints, each with a seeded violation; the hostile-peer corpus of [design-domains.md](design-domains.md#the-funnel) replayed into a lane |
| **R7.** The export table is written at exactly three sites, each an act of the name's owner, and a holder ends with its process or alias | the holders are a field of the name's own record; the writes are the encoder's (edit 8), which adds a peer with `send` alone and only where it holds nothing yet, the spawn-into path's, which gives the spawner every right on its child, and `erx:export/3`'s, which a process of the owning domain calls to set a peer's rights on one of its own names exactly, and which `setnode/3` makes for the domain's name from the spawn grant of the lane port it connects; the only clears are at process exit (edit 13), at an alias's end (edit 14), when its origin monitor leaves its monitor tree or `unalias/1` clears it, which are the one exit path ERTS has and the monitor tree's own functions, and at a connection's end | a fourth writer; an encode that widens a holder's rights; a write on a name the domain does not own; an exit path that skips the clear | a source check that only the three functions write holders, with a seeded fourth; a test that a pid encoded for a peer gives it `send` alone, and that one exported narrowly with `erx:export/3` and encoded again keeps the narrow rights; a test that a frame to an exited pid is answered as to a dead process |
| **R8.** No device address the runtime gives a device names memory the domain does not hold, and none is reused while the device may still hold it | the device NIF builds every address from the record's memory object and an offset, checked against the object, and alone writes one: a register the SVD source marks `ownedByNif` refuses `write/3` and `write_field/4`, and every address in what `post/4` writes is one the NIF computed, since it takes only bytes, lengths, which segments the device writes and regions of the record, never an address, a descriptor field or a flag. A request's own bytes are the driver's: a device whose requests carry addresses, as virtio-gpu's do, reads where those bytes point, and only the device's DMA window bounds that, so a confined device reads only memory the domain holds. A chain's buffer is its head descriptor's, so no two chains in flight share one. Pools and queues are state of the device's record in the NIF for the boot, never of a process, so a driver's crash frees nothing; a posted buffer returns to its pool only through the device's completion or at `negotiate/2`, and after a driver's exit the NIF posts nothing on the device until `negotiate/2`; an unconfined device's memory is the system domain's for the boot and never freed, and a confined device's is freed only after the kernel unbinds it from the device's window | a raw address or offset accepted from Erlang; an address register or an addressing flag written from Erlang; a pool or queue freed with the process that made it; a posted buffer returned to its pool before its completion or a reset; a post after a driver's exit and before `negotiate/2` | the NIF's property tests over post, complete, crash and reset sequences on the hosted backend; a seeded return of a posted buffer before its completion, a seeded post before `negotiate/2`, a seeded write of an owned register and a seeded pool owned by a process each fail the test |
| **R9.** No binary aliases memory a device can write | `complete/2` copies each buffer's returned bytes into a fresh binary and returns the buffer to its pool, and the NIF makes no binary over a pool | a resource binary over a pool buffer | a model device on the hosted backend that rewrites a buffer after its completion, after which the binary `complete/2` returned is unchanged |
| **R10.** The system domain holds no generated machine code, no JIT object, no C++ and no OpenSSL | it runs the system image, of the interpreter build, built without BeamAsm, asmjit, libc++ and libc++abi and linked without `libcrypto`, whose manifest carries no `ERX_IMAGE_JIT`, so its space allows no JIT object and the kernel refuses it one (K8; [design-kernel.md](design-kernel.md#image-manifests)) | a symbol of BeamAsm, asmjit, libc++ or `libcrypto` linked into the system image; a root image marked `ERX_IMAGE_JIT` | the build check on the system image's symbols, which a seeded asmjit object fails, and for `libcrypto` the system image's link list, which names its own static NIF table and none of OpenSSL's or `crypto`'s, so a second table fails its link ([design-crypto.md](design-crypto.md#verification)); the same check of BeamAsm, asmjit and libc++ on the interpreter image; the packer's refusal of a root image marked for JIT, which a seeded manifest exercises; a boot test in which a NIF of the system domain asks for a JIT object and gets the kernel's refusal |
| **R11.** No call stub hands the kernel an address to read or write | every stub is generated from the ABI file, whose argument kinds are register values, UTCB fields and memory windows (a memory object's capability with an offset and a length), and the generator refuses a pointer parameter; only `liberx` issues kernel calls | a hand-written stub; an argument kind the kernel reads through | the generator's test, in which a seeded pointer argument in a test ABI file fails generation; the chokepoint check that only `liberx`'s generated stubs trap, which a seeded hand-written trap fails |

## Data model

**The boot information page.** A domain's runtime starts with one
read-only page that the domain library writes when it creates the domain,
and that the root-task entry writes for the system domain
([design-system.md](design-system.md#creating-a-domain),
[The root-task entry](#the-root-task-entry)). Its layout,
`erx_boot_info` in the ABI file, carries the page's version and the ABI
version; the domain id, which is its node's creation and is never reused;
the flags `ERX_BOOT_DET`, `ERX_BOOT_INSTALLED_ONLY` and `ERX_BOOT_ROOT`;
the checked boot-image build flags, `pack_flags`; the capabilities of the
domain's budget (`ALLOC`, and with `SPACES` also `SPACES`, `CARVE`, `DUP`
and `GIVE`), its own space (`THREADS`, `SPACES`), its group (`ATTACH`,
`SIGNAL`, and `CONFIGURE` on its children) and the group's shared areas,
its sub-space group when the domain holds `SPACES` (`CONFIGURE`, `ATTACH`,
`SIGNAL`, `DUP`, `GIVE`), the time page, the slice of its release's files
with the read-only address it is mapped at, and the crash area, if it has
one; the read-only address of the sealing page for the release the boot
image marks with `ERX_ENTRY_SEAL`, zero otherwise or without a device
secret; the system connection (the domain's own side with `READ`, `WRITE`
and `MAP`, the system domain's side with `READ` and `MAP` and its bell with
`TRIGGER`, its own bell's label, bound to its group, the system domain's id
and node name, the data areas of the lanes it writes and reads, the slots
of its control table, which are its connections quota, and the domain
pid's number and serial as in `NEW_PID_EXT`), all zero in the system
domain; the CPUs its group may use and its initial capacity; its node name,
arguments and environment, at most `ERX_BOOT_STRINGS_MAX` (2,048) bytes of
strings in all; the CPU feature words; and the runtime limits.

The domain pid's two words name a pid
with the system connection's peer node and id, so a domain knows one
process of the system domain from its start, the one it reports to and
the one its connection agent answers
([design-domains.md](design-domains.md#domain-lifecycle)). The kernel supplies `pack_flags` from the
validated boot-image header; the root entry preserves that value and
compares its development bit with the system manifest's development bit
before applying any configuration. Either mismatch is an invalid boot.
The build selects one build kind for both artifacts, and conflicting
source flags fail packing. The domain library copies the checked value
into each child boot page; a runtime does not infer build kind from its
own manifest text or compile-time defaults.

`erx_runtime_limits_t` is the ABI's fixed 64-byte startup projection:
`max_frame`, `max_message_heap`, `funnel_depth`, `exports`, `tmp`,
`overlay`, `atoms`, `foreign_atoms`, `processes`, `peer_held` and
`peer_held_total`, with widths and offsets declared in
`abi/erx_abi.txt` and its projection in
[Runtime-limit projection](design-abi.md#runtime-limit-projection).
It carries values only for this runtime, with no principal table, facet
scope or reference into the system manifest. The domain library copies
it from the validated creation plan; the root entry constructs the same
record from the system's checked manifest fields.

Startup validates and installs the complete record before initializing
the node's atom/process bounds, accepting a peer, enabling a lane drain
or decoding an untrusted frame. The funnel receives one immutable limit
value, so a missing field cannot be replaced by a library default and no
caller must install several limits in a particular order. Command-line
options can lower the resulting runtime settings where their documented
interface permits it, but cannot raise them. Invalid or unsupported
records end startup with a diagnostic; they do not start a partly bounded
runtime. The system runtime follows this same path before serving any
domain, including when its peer set is initially empty.

Every capability in it is already in the domain's table; the page only tells
the runtime where. The node name is the domain service's choice, written
by the domain library, never an argument the specification sets
([Connections in ERTS](#connections-in-erts)), and the page names the
system connection's peer by its node name and id as well, as
`connection_up` names every later peer, and with them the domain's domain
pid, the system domain's process that admits the domain and that the
domain reports to, which exported itself to the domain with `send` before
the domain started ([Connections in ERTS](#connections-in-erts)).
With `ERX_BOOT_ROOT`, the page continues at `ERX_BOOT_INFO_SIZE`
with the **root extension**, `erx_boot_root_extension_t`, which the ABI
generator derives from the ABI file's `cap` lines, so that nothing is copied by
hand: one capability value for each root slot, in slot order, and `ERX_CAP_NULL` in an optional slot the boot
left empty ([The root-task entry](#the-root-task-entry)). The strings the
page's offsets name lie past it. The entry's close of the device-secret page
leaves that field's value stale, so it names nothing from then on (K1).
Every later connection,
every device and every grant reaches the runtime as a message from the
system domain over the system connection, naming slots the domain library
installed in the domain's table.

**The adapter's per-executor record**, `struct erx_rt_exec`, beside ERTS's per-scheduler data,
holds the executor's slot in the group, its control and status lines, the
urgency it last published and its own mirror of the control line's
`defer`. An executor is the only writer of its control line, so the adapter
stores into it without atomic read-modify-write, and only when a value
changes.

**The connection table** is `erx_connections`'s, an Erlang process of
`erx` in every domain: for each peer domain, its node name and id, the
lane port, the distribution entry it controls, and the slots of the
connection's objects.
It is Erlang state; the hot path never consults it, since a frame's entry
is found by ERTS's node table and its port by the event table.

**The export table** is not a structure of its own: a name's **holders**,
the peers given the name and the rights each holds, are an `erx_exports_t`
field of the name's own record, a pid's on its process, an alias's on the
alias's local state and the domain's name on the runtime's record of the
domain, in the layout and with the rights the domains design defines
([design-domains.md](design-domains.md#exports)): `send` covers messages,
alias sends and monitors; `link` covers links; `exit` covers `exit/2`,
`kill` included; no right covers `group_leader/2`, which never crosses a
domain (edit 83); `spawn` is a right on the domain
itself; `introduce`, which only an explicit export writes, means something
only on a domain pid, where the domain service reads it before it
introduces that pid's domain. The funnel reaches a target's holders
through the record ERTS already looks up to deliver to it, and the field
is freed with that record, so a process's exit or an alias's deactivation
clears its holders at the transition that ends it, and no holder has to be
found and removed. The table holds at most `exports` entries, one per peer
and name.

**The event table** is C in `sys/erxos`: a label, the 32-bit value the
kernel returns with each IRQ object taken from the ready list, maps to a
**sink**: a connection, whose lane port gets an input task, a port,
which gets an input task, or a process with a term, which gets a message.
The ABI splits every group's label space in two at `ERX_LABEL_SPLIT`
(2^31). The system domain assigns the labels below it, from a per-domain
counter it keeps, for the doorbells it binds into the domain's group
(connection lanes), and tells the domain each in `connection_up`. The
labels at or above it are the runtime's own, allocated by the adapter for
the doorbells it binds itself (channels, pipes, devices). A label is free
again once the object bound with it is unbound, and every sink treats a
delivery as a hint to look, never as an event in itself
([design-domains.md](design-domains.md#connections)). An entry is removed
when its connection closes, its port closes or its process exits, which
the sink's owner monitors. The connections' bells, the program ports,
the device NIF's interrupts and the pipe NIF's ends are all entries of
it, so the runtime has one readiness mechanism and no scan of its
sources ([The event table](#the-event-table)).

**The crash area** is a memory object the domain library creates for each
domain and hands it writable through the boot information page, which the
domain's runtime maps at start-up, charged to the domain's **outer
budget**, which the domain library carves beside the domain's own: the own
budget pays for what the domain alone maps and is destroyed at once when
the domain ends, and the outer budget pays for what another domain also
maps: through a child budget for each connection, the lanes the domain
reads, both lanes of its connection to the system domain included, and
directly the crash area. Only the system domain destroys them: a
connection's child once both parties have let go of it, and the outer
budget once no child remains and the crash record is read
([design-system.md](design-system.md#ending-a-domain)). So the area
survives the domain's end, and the domain service reads it afterwards. It
starts with a header, `erx_dump_header` in the ABI file: a magic that marks
a complete dump, a version, an `ERX_DUMP_TRUNCATED` flag for a dump that
did not fit, a zero `pad`, the `length` of the text stored after it, and
ERTS's one-line reason as a NUL-terminated slogan of 232 bytes.

The domain writes the text first and the magic last, with a release store.
`length` counts only the bytes stored, so a dump that fills the area
exactly is complete, and a dump cut at the area's end says so with
`ERX_DUMP_TRUNCATED`, never with its length. Whoever reads it treats it
as untrusted input: the magic and version must match, `flags` may hold no
other bit and `pad` must be zero, `length` must fit in the area after the
header and the trace section, the slogan must hold a NUL within its 232
bytes, and every byte reaches a terminal or the log only through that
sink's escaping function. The **trace section**, the ABI file's
`erx_device_trace`, lies between the header and the dump text: the
device NIF writes it while the domain runs, and the dump starts after it
([The device access trace](#the-device-access-trace)).

## Algorithms and behavior

### Starting a runtime

The domain library maps the domain's runtime image, the system image for
the system domain and for every other domain the BeamAsm image or the
interpreter image as its specification and the boot's mode choose, a
file of the boot
image that every domain may map, and the domain's release slice, creates
the domain's first thread as a worker with the boot information page's
address as its argument, and starts it
([design-system.md](design-system.md#creating-a-domain)). That thread is
ERTS's main thread: it maps the group's shared areas, the system connection's
pages and the time page, creates the domain's fault gate for the
sub-spaces it will create and the gate worker that waits on it, reads its
arguments, and runs ERTS's start-up, which creates the schedulers through
the adapter. Processes take their pids as stock ERTS allocates them, on
the node the page names, `<id>@<host>` with the domain id as its
creation, so every pid names its domain
([design-domains.md](design-domains.md#domain-ids-pids-and-references)).
The schedulers are the page's pool, which [CPUs and
threads](#cpus-and-threads) derives from the domain's effective grant:
`S` normal and `S` dirty CPU schedulers, all of them online, so ERTS's
`+S` comes from the grant as this machine honours it, never from the
hardware alone or from the grant as declared. The
process table is the startup limits' `processes` and the atom table their
`atoms`, not ERTS's host defaults. One function, `erx_boot_argv_plan` in
`liberx/backend/core/boot_info.c`, derives all of them from the page and
writes them as the vector's first flags, `+P`, `+Q 1024`, `+t`, `+S S:S`,
`+SDcpu S:S` and `+SDio 2`, so ERTS's own parser checks each against its
ranges and a specification's flag after them lowers a setting. The
allocator flags of [Memory](#memory) follow them, the same in every
runtime; they are defaults, which a specification's flag after them may
change either way, at its own budget's cost. Once the
arguments are read, `erx_runtime_settings_check` compares the process
table, the atom table and both scheduler counts with what the plan
derived and ends the start with a diagnostic if any argument, `+SP`
percentages included, raised one; a limit ERTS cannot keep, `processes`
not a power of two (ERTS rounds its table up to one) or below ERTS's
1,024, or `atoms` below ERTS's 8,192, ends it the
same way. The ports and dirty I/O counts are the adapter's defaults,
which a specification may change: neither is a startup limit, and what
either costs is charged to the domain's own budget, and on Fiasco every
thread it adds to the domain's thread limit ([CPUs and
threads](#cpus-and-threads)). The
main thread then becomes ERTS's system thread as on a host, or exits.
`kernel` starts `net_kernel` under the page's node name with `erx_dist`
as its carrier, and `erx_connections`, the carrier's acceptor, opens the
system connection's lane port and connects its distribution entry before
any application runs, so the first frame a domain sends, its report to
the process its arguments name, travels as every later one does.

### CPUs and threads

A runtime's CPUs, the threads it starts and where they run rest on four
facts. Each is decided once, by one function, from the facts beneath it,
and every other reader copies the result; nothing clips a cpuset, counts
a pool or narrows a mask anywhere else.

| Fact | Decided by | From | Read by |
| --- | --- | --- | --- |
| the machine's CPUs | the kernel, at boot; none comes or goes after it, since neither kernel supports CPU hotplug ([design-kernel.md](design-kernel.md#requirements), [design-scheduler.md](design-scheduler.md#requirements)) | the CPUs that came up | the machine record's `cpus_online`, a CPU set; the domain library's bring-up, once |
| a domain's effective grant | `erx_grant_effective`, in the domain library's pure core, `liberx/system/dom_core.c` | the domain's grant and the machine's CPUs | the domain's group, its domain row on Fiasco and its boot information page; the system domain's page through the same function |
| the runtime's pool | `erx_boot_pool_plan`, in `liberx/backend/core/boot_info.c`, for the defaults; `erx_runtime_settings_check`, for the counts ERTS starts with | the page's `rate_mcpu`, then ERTS's parsed settings | ERTS's leading flags, the runtime's executor line and the counting tests |
| where each thread runs | `erx_seat_cpu`, a C17 core in `kernel/core/seat.c`, called by whoever starts the thread: the root on Fiasco, erXos's kernel itself | the group's run, the thread's slot and its affinity | the kernel |

**The effective grant.** A grant names CPUs of the platform its
manifest was built for, and the machine that boots may have fewer: a
QEMU guest started with one CPU on the `virt` platform's four, a board
whose firmware brought up only some. `erx_grant_effective` takes a grant
and the machine's CPUs and returns the grant as this machine can honour
it: its cpuset narrowed to the machine's CPUs, its quota lowered to what
that set can spend in a period (the period times its CPU count), and
everything else unchanged. A grant that meets no CPU of the machine has
no effective grant: the function refuses it with the diagnostic
`the grant's CPU set 0x10 names no CPU this machine has (0xf)`, which
the plan prefixes with the domain's name, and the plan refuses the
domain before it creates anything. The function returns a single-member
struct, `erx_grant_effective_t`, that only it fills, and the three places
a grant leaves the domain library take that type: the group's
configuration, the domain row of the Fiasco backend's root-only space
create, and the boot information page's builder. A path that hands any
of them the grant as declared does not build, and a test keeps that
attempt as a build that must fail. The system domain's page, which the
root's entry builds rather than the domain library, takes the system
share through the same function, so the system domain has no rule of its
own.

Admission does not read the effective grant. A grant is admitted
against its parent share's grant as declared (containment, rate and
ceiling, `dom_grant_rate`), which depends on the manifest alone, so what
the domain service admits is the same on every machine the manifest
boots on. On a machine with fewer CPUs than its platform declares, the
shares are therefore admitted for CPUs that are absent, and the
effective grants together may ask for more time than the machine has;
on erXos's kernel each domain still runs within its own effective
grant's quota, and the kernel's scheduling decides between them. Fiasco
enforces no quota (FD15 of
[design-fiasco.md](design-fiasco.md#downsides-against-erxoss-kernel)):
there the effective grant bounds a domain's CPUs, its pool and, through
the root, its band and its thread count, not its CPU time, so one
scheduler of a 0.9-CPU grant can take a whole CPU and its workers more,
and an inspector field the kernel would report, the group's usage and
throttling, is shown as unsupported rather than as a figure. The root's first lines name the machine's CPUs and,
when they differ, the platform's declared ones, from the CPU set the
packer copies from the platform record into the manifest's machine
record, as it copies the MSI frame, so a boot on fewer CPUs says so.

**What the page carries.** `cpuset` is the effective grant's cpuset,
never empty. `rate_mcpu` is the effective grant's rate: the quota over
the period, or a thousand per CPU for an uncapped grant, in thousandths
of a CPU, never more than a thousand per CPU of `cpuset`, and never
zero, because `erx_grant_effective` refuses a grant whose quota is zero
before the plan creates anything, with the diagnostic `the grant's quota
is 0: its runtime could never run`. A zero quota is a valid grant for a
group ([design-abi.md](design-abi.md#types-limits-and-references)), but
not for a domain, whose runtime needs CPU time to start; a domain to be
held without CPU is paused, by the whole-space pause, not given a zero
quota. One function, `erx_rate_mcpu` in the same core as `erx_seat_cpu`,
turns a quota and a period into thousandths of a CPU, rounding up, and
divided first so that it needs no bound on the quota; `dom_grant_rate`
and the kernel's capacity clamp (`quota_mcpu`, `kernel/sched/sched.c`,
which rounds down) both call it. Under two rules a quota of 1.0000001 CPU
would give a rate of 1,001, so `S` 2, and a capacity of at most 1,000, so a
scheduler pair that never came online; with one, the run is never
longer than the pool. The rate takes the place of the
grant's capacity on the page. Capacity is the policy's advice within the
rate, which only erXos's kernel publishes, in the group's capacity word
([design-scheduler.md](design-scheduler.md#status-words-and-capacity)),
and which the kernel clamps to the group's effective cpuset and its
quota per period, so it never exceeds the rate.

**The pool.** `erx_boot_pool_plan` derives every count ERTS starts with
from the page. `S`, the rate rounded up to whole CPUs and at most half of
`group_executors_max`, which `boot_info.h` derives rather than states, is
the number of normal schedulers and of dirty CPU schedulers, all created
and all online; dirty I/O schedulers are 2. `S` never exceeds the
cpuset's CPU count, since the rate never exceeds a thousand per CPU. No
scheduler is created suspended: the most capacity any kernel can advise
a group is its rate, so `S` schedulers are all a runtime can ever have
online, and a scheduler past them would have no consumer. These are the
defaults the leading flags carry. A specification's flags after them may
lower `S` and change the dirty I/O and async counts, so the counts a
runtime starts with are ERTS's own once its arguments are parsed:
`erx_runtime_settings_check`, which already runs at that point, takes
them from ERTS's parsed settings (`erts_no_schedulers`,
`erts_no_dirty_cpu_schedulers`, `erts_no_dirty_io_schedulers`,
`erts_async_max_threads`, `erts_no_aux_work_threads`) and from the
helpers the adapter starts, returns the runtime's thread total, and the
runtime's executor line reports it with the two scheduler counts. `T`,
the threads the runtime's space holds once its start is done, is that
total for the default flags, the plan's figure for a domain whose
specification changes none:

| Threads | Count | Source |
| --- | --- | --- |
| normal and dirty CPU schedulers | 2`S` | `erts_start_schedulers` (`erl_process.c:8813-8862`) |
| dirty I/O schedulers | 2 | `+SDio 2` |
| the main thread, which stays as ERTS's system thread | 1 | [Starting a runtime](#starting-a-runtime) |
| the aux thread | 1 | `erl_process.c:6059-6064`, with no dirty allocator instances |
| the system-message dispatcher | 1 | `erl_trace.c` |
| the async pool | 1 | ERTS's default `+A 1` (`erl_init.c:800`) |
| the backend's own threads in each space, on Fiasco the reaper and the dispatcher | 2 | `liberx/backend/fiasco/task_start.c:88` |
| the gate worker, in a domain that creates sub-spaces | 1 | `sys/erxos/erx_gate.c:137-145` |
| the urgent scheduler, in a runtime that starts one | 1 | [Scheduling](#scheduling) |

So `T` is `2S + 8`, one more in a domain whose page names a sub-space
group, and one more in a runtime that starts the urgent scheduler, which
on Fiasco is one of the root or driver band and only if
[design-fiasco.md](design-fiasco.md#open-decisions) builds it; the
figures below count none. The system domain runs in the root task, which adds the
root service, its watchdog and its fault worker. No erXos driver calls
`driver_async`, so the async thread serves only OTP's driver tests;
`+A 0` would save one thread per domain at the cost of a documented
difference in `erlang:system_info(thread_pool_size)`, and the pool keeps
stock's one.

**After the start.** `erlang:system_flag(schedulers_online, N)` with `N`
above `S` is `badarg`, as in stock ERTS, because there are no more
schedulers to bring online (`erts_set_schedulers_online`,
`erl_process.c:8069-8087`), so Erlang code cannot take a runtime's pool
past `S` and no erXos code guards it. That bounds the schedulers, not
the time they spend: on erXos's kernel the quota bounds that, and on
Fiasco nothing does (FD15). On erXos's kernel the capacity word
moves the number online within `S` at safe points
([Scheduling](#scheduling)); on Fiasco no group publishes one (FD16 of
[design-fiasco.md](design-fiasco.md#downsides-against-erxoss-kernel)),
so all `S` stay online unless Erlang code lowers them. A specification's
`+S` or `+SDcpu` may lower `S`; one that raises it ends the start
through `erx_runtime_settings_check`.

**Seats.** No runtime names a CPU. Every thread of a group has a seat,
a position in the group's run, and runs on the CPU at that position:

* The **run** is the group's CPUs in order from the one at position
  `capacity_first` of its effective cpuset, wrapping around, as many as
  its capacity rounded up and at least one
  ([design-scheduler.md](design-scheduler.md#status-words-and-capacity)).
  On erXos's kernel the capacity is what the policy last published. On
  Fiasco, which publishes none (FD16), a group is advised its whole
  rate, so its run is its rate rounded up, from the effective grant's
  `capacity_first`: `S` CPUs, the pool's own size, on any machine whose
  rate the executor bound does not cap.
* An executor's **seat** is its slot modulo the run's length; a worker,
  which has no slot, sits at seat 0, the run's first CPU. The slot stays
  the executor's identity, the name the park protocol, the status words
  and `erx_executor_wake` use for its life; the seat is only where that
  slot runs while the run is what it is, and two executors may share
  one.
* `erx_seat_cpu(run, slot, allowed)` gives the CPU: the seat's, if
  `allowed`, the thread's affinity within its group's effective cpuset,
  holds it, and otherwise the lowest CPU of `allowed`, which is never
  empty. It is a pure function of three values in `kernel/core/seat.c`,
  behind `include/erx/core/seat.h`, which erXos's kernel builds, Fiasco links
  through `erx_cores.a`, and the root links too, as it does the console
  ring's core. Whoever starts a thread calls it: erXos's kernel in
  `erx_thread_create`, where it assigns the slot, and the root on
  Fiasco, in `service_sched_param` (`liberx/backend/fiasco/service.c`),
  which then hands Fiasco a one-CPU mask, so Fiasco's own choice within
  a mask never applies.

The modulo makes the mapping total: every slot of every pool lands on a
CPU of the run, and no executor is unplaced however many a runtime
creates or the run holds. It also gives ERTS's two pools one CPU each.
Both kernels give an executor the lowest free slot of its group
(`erx_thread_create` in
[design-scheduler.md](design-scheduler.md#kernel-calls); on Fiasco
`erx_backend_park_claim`, `liberx/backend/core/park_table.c:91-97`), and
ERTS creates its `S` normal schedulers before its `S` dirty CPU ones
and no other executor (`erl_process.c:8815-8836`; the dirty I/O
schedulers and every helper are workers), so normal scheduler `i` holds
slot `i` and dirty CPU scheduler `i` slot `S + i`. ERTS ends no
scheduler while it runs, so the slots stay as they are for the runtime's
life. With `k` of either pool online, as ERTS keeps its lowest-numbered
ones online, their seats are `k` consecutive slots modulo the run's
length, which are `k` different seats whenever `k` is at most that
length: on Fiasco, where the run is `S` long, each CPU of the run holds
one normal and one dirty CPU scheduler, and on erXos's kernel, where
ERTS keeps as many of each online as the capacity, each CPU of the run
holds one of each online. A runtime whose executors end and are created
again, a program's event executor or the kernel suite's test runtime,
reuses the lowest free slot and so takes the seat its predecessor left.

On Fiasco the slot is the task's: a task claims it from its own park
table before it asks the root to create the thread
(`liberx/backend/fiasco/thread.c:225-230`), so the create request,
`erx_fiasco_thread_create_request` in `abi/erx_abi.txt`, carries it in a
`slot` field, `ERX_SLOT_NONE` for a worker, and the root records it in
the thread's row beside its `affinity`. The root checks nothing about
it: any value is a seat of the run, so a task that names a wrong slot
only crowds its own CPUs. On erXos's kernel the kernel assigns the slot
itself, at the same call.

A seat follows its run. On erXos's kernel, `erx_group_configure`, which
already walks the group's members to refresh them ([design-scheduler.md](design-scheduler.md#urgency-resolution)),
sets each one's home to `erx_seat_cpu` of the new run, and a thread
whose home is not the CPU it is on moves at its next decision, the move
the kernel already makes for a thread whose CPU leaves its set. ERTS
changes only how many it keeps online. On Fiasco the run is fixed for
the runtime's life ([Lifetime](#cpus-and-threads), below), so a seat
never moves, and the root, which started each thread on one CPU, knows
every thread's CPU from its start. ERTS's own binding stays compiled out
(`HAVE_SCHED_xETAFFINITY` undefined,
`otp/erts/lib_src/common/erl_misc_utils.c:40-41`), and
`scheduler_bind_type` answers as on a host without binding.

The inspector shows where threads run from facts the kernel already
holds: a group's `cpuset` and `capacity_mcpu` with `capacity_first`
beside them in `abi/inspection.txt`'s `group` kind, from which its run
follows, and a thread's `cpu`, a new attribute of the `thread` kind,
the CPU it is on, which on Fiasco the root knows from the one-CPU mask
it started the thread with and on erXos's kernel the thread's home
holds. A count is never shown as a set of CPUs.

**Affinity.** `erx_thread_set_affinity` stays, as the narrowing a POSIX
program's `sched_setaffinity` and the tests ask for; no runtime calls
it. It has one contract on both kernels: a mask that meets no CPU of the
thread's ceiling, its group's effective cpuset on erXos's kernel and its
domain's on Fiasco, where a group below a domain places no thread
(FD15), is `ERX_EINVAL` and changes nothing; any other mask is recorded,
and the thread runs on `erx_seat_cpu` of its run, its seat and the mask
within the ceiling, from its next decision on erXos's kernel and at once
on Fiasco. A mask that met its ceiling when it was set and later meets
none, because a session narrowed the group of a program whose thread had
set it, leaves the thread on its seat within the group's set, and the
mask, kept, applies again once the set meets it; refusing the session's
narrowing instead would let a program hold its session's configuration.
On Fiasco this case does not arise, since a domain's set does not change
while its threads live. Nothing is refused by band: an app's program
keeps `sched_setaffinity`, which on Fiasco, with no balancer, is the one
way it spreads its threads over its CPUs; that an affinity change
refills a thread's quantum on Fiasco, so an app's thread that asks for
one every slice keeps its CPU from the other threads of the app level,
is part of the accepted FD15 row
([design-fiasco.md](design-fiasco.md#scheduling)).

**Lifetime.** What a runtime was sized from lives as long as the
runtime; what only the kernel enforces may move while it runs. A
running domain's CPU set, its page and its pool are fixed by the plan
that started it until the domain ends, and a different set takes a
different start. The groups above a domain's own, `system`, `users` and
a principal's, keep the manifest's grants for the boot, so admission's
containment makes the kernel's narrowing down the path
(`erx_sched_group_cpuset`, `kernel/sched/sched.c:293-313`) equal to the
effective grant's cpuset for every domain group, and its fallback to a
parent's set on an empty intersection never fires for one. So the
page's `cpuset`, ERTS's `logical_processors`, the Fiasco domain row's
set and the kernel's narrowing name the same CPUs for the runtime's
whole life, and nothing has to bring any of them up to date.

Two things move without a restart. Capacity moves within the grant on
erXos's kernel, and the seats follow it. And the system domain's
resource policy may change a running domain's quota and period, as it
does when it sizes a shared service's grant to the shares it admits
([design-system.md](design-system.md#resource-policy),
[design-scheduler.md](design-scheduler.md#service-work)): a **live
adjustment**, which reaches the running group through the same
`erx_group_configure` that configured it at its start. A live
adjustment is held to two rules, both checked by
`erx_dom_plan_adjust`, a pure entry of the domain library's core
(`liberx/system/dom_core.c`) beside the plan's use of
`erx_grant_effective` (`include/erx/grant.h`):

* **The set stays.** The adjusted grant's declared cpuset must equal the
  running grant's. The machine's CPUs are fixed for the boot, so equal
  declared sets give equal effective sets. A change of set is refused
  with `ERX_EINVAL`.
* **The rate stays within the pool.** The adjusted grant's effective
  rate in whole CPUs, rounded up from `erx_rate_mcpu`, must not exceed
  the start's effective rate in whole CPUs, which the domain record
  keeps from the plan that started the domain (`start_cpus`, written
  once by `erx_dom_plan_record`). That is the `S` the pool was sized
  from before the executor bound or a specification's flags lower it. A
  rate past it is refused with `ERX_ELIMIT`: the domain would hold CPU
  time it has no scheduler to spend, while its capacity, which the
  kernel clamps to the group's quota per period
  (`kernel/sched/sched.c:343-344`), could advise more schedulers online
  than exist. More parallelism takes a deliberate restart or a larger
  grant in the manifest. A raise from 0.9 to 1.0 CPUs applies in place;
  one from 0.9 to 1.1 is refused.

The entry then runs the checks any domain grant has: it fits the CPU
parent derived from the domain's origin, it passes the system reserve
when that parent is `system`, and the sub-space group's grant still fits
under it ([design-system.md](design-system.md#the-domain-library)), each
refused with `ERX_EINVAL`. It answers the adjusted grant's effective
form. The effect side, in `liberx/system/dom_apply.c`, hands that to the
group's configuration, the one way a grant reaches a group
(`group_configure`), and only once the configure succeeds stores the
declared grant in the domain record, under the view's lock, so the
reserve counts the grant the group has. A refused adjustment changes no
grant, and the resource policy answers it `{error, quota}`, as it
answers a refused reserve check.

On erXos's kernel the configure replaces the group's quota and period
and leaves its set, and so its threads' homes, where they are. On
Fiasco, which keeps no grant of a domain's group and enforces no quota
(FD15), the adjustment changes only the record the reserve counts, and
the run stays the start's. Neither kernel nor ERTS gains anything for
it. The answers this rule was chosen over are under
[Alternatives considered](#alternatives-considered), "A grant's
lifetime".

**Threads.** On Fiasco every thread a domain holds, across its tasks and
its sub-spaces', counts against the `threads` of its limits record,
which the root checks at every create, answering `ERX_ELIMIT` past it,
and which the manifest check shares out of the root's slot pool
([design-fiasco.md](design-fiasco.md#threads-bands-and-stops),
[design-abi.md](design-abi.md#principal-domain-and-limit-records)). A
record's `threads` holds its runtime's `T` and room for the domain's other
threads, a session's programs and a NIF's own. A specification flag that
raises `T` past the limit, `+SDio 200` for one, ends ERTS's start at the
create the root refuses, with ERTS's own diagnostic naming the thread it
could not create, before any Erlang code runs. A task holds at most
`fiasco_task_threads` threads, an ABI limit from which the root's task
table, `liberx`'s thread handles and the inspector's thread listing take
their size. On erXos's kernel each thread's kernel memory is charged to
the domain's budget, which bounds them, and the record has no `threads`.

**CPUs are named, not counted.** A CPU is a number and a group of them a
set: the machine record's `cpus_online` is the set of online CPUs, a
`cpu_mask`, and every count is that set's size. `/proc`'s CPU listing
reads one record for each CPU of the set, so a machine whose online CPUs
are not `0` to `N-1` lists each, and `erx:trace` reads one kernel ring
for each CPU of the same set. No reader takes a domain's CPU count for the
machine's: ERTS's `logical_processors`, `_online` and `_available` are
the size of the domain's effective cpuset and serve ERTS's own sizing
alone ([Erlang-visible behaviour](#erlang-visible-behaviour)), and a
native program's `hw.ncpu` and `sysconf(_SC_NPROCESSORS_ONLN)` are the
size of the machine's set, read through `/proc`
([design-live.md](design-live.md#system-values-one-tree-many-views)).

**Build and boot.** The packer checks a manifest against the CPUs its
platform record declares, and the boot applies it to the CPUs that came
up, by the one rule: a share or grant whose cpuset meets no CPU of the
set is refused, at build time naming the record, at boot naming the
domain, and never replaced by its parent's CPUs. What depends on the
machine at build time (every cpuset within the platform's, the shares'
rates within its CPUs) is checked against the declared set alone,
since the booted set exists only at boot.

**Costs.** Threads each domain's space holds, from the table above, and
the schedulers created and online, with the development manifests'
grants (`config/manifest/development.txt`): the system share four CPUs
and 3.1 CPUs of quota, the users share four CPUs and 0.9, and the small
services' shares one CPU and at most one CPU of quota. The Raspberry
Pi 4's manifest gives its domains the same shares, and its four CPUs
give the four-CPU column.

| Domain | 1 CPU: `S`, `T` | 4 CPUs and the Pi 4: `S`, `T` | a pool sized from the cpuset's CPUs, created:online, `T`, on 1 CPU and on 4 |
| --- | --- | --- | --- |
| system | 1, 13 | 4, 19 | 1:1, 13; 4:4, 19 |
| storage, network, each | 1, 10 | 1, 10 | 4:1, 16; 4:1, 16 |
| display, PCIe, USB, media, and web on QEMU or Bluetooth on the Pi 4, each | 1, 10 | 1, 10 | 1:1, 10; 1:1, 10 |
| each session | 1, 11 | 1, 11 | 1:1, 11; 1:1, 11 |

The system domain's `T` counts the root task's three threads beside its
runtime's. `+A 0` would take one more from every row.

A pool sized from the cpuset gave the storage and network domains six
threads each that never ran. Their memory showed it: the storage domain
held 7,635 pool pages, 29.8 MiB, with four schedulers and four dirty CPU
schedulers, against 5,629, 22.0 MiB, with one of each, measured at rest
with BeamAsm on the `block_device` suite's medium boot (HVF, one guest
CPU, an Apple M3 Max host, QEMU 11.1.3, Homebrew clang 23.1.3;
`config/manifest/qemu-virt-development.txt`). The two domains' memory
walls are re-measured with the rate-sized pool. Deciding the effective
grant costs one intersection and one comparison per domain creation,
the pool plan a few integer operations per runtime start, and neither
makes a call into the kernel beyond the one read of the machine's CPUs at
the root's bring-up, which the machine record then holds. A seat costs
one call of `erx_seat_cpu`, a few integer operations, per thread start,
and on erXos's kernel one per member at a configure that moves the run,
inside the walk that configure already makes; it adds no call into the
kernel and no message, since the slot rides in the create request a task
already sends. Workers sit at seat 0, so a busy dirty I/O NIF takes
turns with normal scheduler 1 on the run's first CPU; that cost is on
[the performance watch list](todo-performance.md).

**Tests.** Each passing case is paired with the fault that breaks it:

* `test/host/dom_core_test.rb`, the effective grant: the users share
  (`0xf`, 0.9 CPUs) on one online CPU gives cpuset `0x1` and rate 900;
  the system share (`0xf`, 3.1 CPUs) on one gives `0x1` and rate 1,000,
  and on four `0xf` and 3,100; a grant of `0x10` on `0xf` is refused with
  its diagnostic; narrowing never widens a set. Seeded faults: the
  intersection dropped, under which the users share on one CPU keeps
  `0xf`; and the quota left unlowered, under which the system share on
  one CPU has a quota its set cannot spend and the plan refuses it.
* The must-fail build: a domain library path that passes an
  `erx_grant_t` to the page builder, the domain row or the group's
  configuration does not compile; the same file passing the effective
  grant does.
* `test/host/boot_info_test.rb`, the pool: rate 900 on `0xf` gives
  `S` 1 and `T` 10; rate 3,100 on `0xf` gives 4 and 16; rate 64,000 on a
  full set gives 32; the flags are `+S S:S` and `+SDcpu S:S`. Seeded
  fault: `S` from the cpuset's CPU count, under which rate 900 on `0xf`
  gives 4.
* The production image suite's one-CPU and four-CPU cells, the counting
  test: each runtime's executor line names its `S` and its thread total,
  and the root's count of each live domain's threads equals that total,
  which is `T` in every domain of the image, whose specifications change
  no count; the system domain on four CPUs reports 4, storage and
  network 1 on either cell. The root's count is the one its thread limit
  checks, every row of the domain's tasks' thread tables that is not
  `ABSENT`, plus the threads the root did not create: in the root task,
  its first thread, which keeps the kernel-given index 0, and its service
  thread, which holds no index (`liberx/backend/fiasco/service.c:227-229`)
  and takes no pair (`service_task.c:276-279`). The test reads it through
  the test hooks the `native_task` suite reads the slot pool through,
  once, when every domain the image starts has sent its start report:
  every thread of `T` is created before its runtime's first Erlang code
  runs, the gate worker and the backend's two before ERTS's start-up and
  the rest within it. Through the same hooks it reads the root's count of
  `l4_scheduler_info` calls, which is 1 after the boot and still 1 after
  the suite's affinity calls. Seeded faults: the pool sized from the
  cpuset, under which the storage domain reports 4 and 16 threads on the
  four-CPU cell; the root service thread left out of the count, under
  which the system domain's count is one short of its total; and the
  affinity path reading the online CPUs for each call
  (`service_cpus_online`), under which the call count grows with the
  suite's affinity calls.
* `test/host/seat_test.rb`, `seat`: `erx_seat_cpu` over every slot from 0
  to `group_executors_max - 1` and `ERX_SLOT_NONE`, every non-empty set
  of a four-CPU machine as the cpuset, every `capacity_first` and run
  length, and every affinity within the set: the CPU is in `allowed`, it
  is the run's CPU at the slot modulo the run's length when `allowed`
  holds that, and the lowest of `allowed` otherwise; a worker gets the
  run's first CPU; and for each `S` from 1 to 4 with a run of `S`, slots
  0 to `2S - 1` put one of slots 0 to `S - 1` and one of slots `S` to
  `2S - 1` on each CPU of the run. Seeded fault: the modulo dropped,
  under which the dirty CPU scheduler of a one-CPU run, slot 1, has no
  CPU of its run.
* `erx_rate_mcpu`, in the same host test: 10,000,001 ns over
  10,000,000 is 1,001, and `dom_grant_rate` and the kernel's capacity
  clamp of a group advised more than its quota both give it. Seeded
  fault: the clamp's own rounding down kept, under which the clamp gives
  1,000 and the pool's `S` of 2 outgrows every run the kernel can
  publish.
* `test/host/dom_core_test.rb`, the zero quota: a domain grant with quota
  0 is refused with its diagnostic and the plan holds no step. Seeded
  fault: the refusal removed, under which the plan goes on and the page
  carries rate 0.
* The four-CPU cell, the seats: the root's record of each thread's CPU,
  known from its start, puts the system domain's four normal schedulers
  on CPUs 0 to 3, one each, and its four dirty CPU schedulers likewise;
  with `erx.trace` on, each of the four CPUs' kernel trace rings holds
  `switch` records of a system domain scheduler, the per-CPU check the
  `native_trace` suite waits for
  ([todo-fiasco.md](todo-fiasco.md)). Seeded fault: the root starting a
  thread with no mask, under which all eight share the root service's
  CPU and three rings record no switch.
* Affinity, on both kernels: the scheduler's host test and the
  `native_threads` guest (`test/guest/native_threads/guest.c`) set a
  mask disjoint from the thread's ceiling, which answers `ERX_EINVAL`
  and leaves the thread on its CPU, then a mask within it, which moves
  the thread. On erXos's kernel, a session's narrowing of its program's
  group below a thread's mask leaves the thread on its seat within the
  group's set, and widening the set again returns it to its mask.
  Seeded faults: the request checked by the kernel's run-time fallback
  (`erx_sched_thread_cpus`), under which the disjoint mask is accepted
  and the thread runs on its whole set; and the mask cleared at the
  narrowing, under which widening leaves the thread off its mask.
* The lifetime and the live adjustment, in `test/host/dom_core_test.rb`
  on a four-CPU view: for a domain started at 0.9 CPUs on `0xf`
  (`start_cpus` 1), `erx_dom_plan_adjust` to 0.5 and then back to 1.0
  answers the effective grant each time, and the record's grant after
  the effect is the adjusted one; to 1.1, `ERX_ELIMIT`; the same rate
  on `0x3`, `ERX_EINVAL`; a raise the system reserve cannot hold,
  `ERX_EINVAL`; and after each refusal the record's grant is unchanged.
  On a one-CPU view a domain declared on `0xf` at 3.1 CPUs starts with
  `start_cpus` 1, and its adjustment to 2.5 applies with the effective
  rate 1.0, since both sides of the comparison are effective rates. In
  the scheduler's host test, every
  domain group's `erx_sched_group_cpuset` equals its effective grant's
  cpuset for every grant and machine set of a four-CPU machine, and
  stays equal after a configure of the domain group that changes only
  quota and period, since the ancestor groups keep their sets for the
  boot. Seeded faults: the whole-CPU comparison made against the
  adjusted grant's own `S` instead of `start_cpus`, under which 1.1 is
  accepted; the declared rate compared in place of the effective one,
  under which 2.5 on the one-CPU view is refused; the set comparison dropped, under which `0x3` is accepted
  and the kernel's set no longer equals the page's; the record written
  before the configure, under which a configure the backend refuses
  leaves the reserve counting a grant the group does not have; and a
  domain group created outside its parent's set, under which the
  kernel's set falls back to the parent's and differs from the page.
* The hosted runtime, the online bound: in a domain whose page gives
  rate 900 on `0xf`, `erlang:system_flag(schedulers_online, 2)` raises
  `badarg` and `system_info(schedulers)` is 1. Seeded fault: the leading
  flag written `+S 4:1`, under which the call succeeds.
* `erx_kernel_records` and `erx_trace` on a sparse machine: a fake
  report of online set `0x5` lists CPUs 0 and 2 as `ok`, and the trace
  request names rings 0 and 2. Seeded faults: the listing ending at the
  first absent CPU, under which CPU 2 is missing and the listing still
  reports `ok`; and rings taken from `logical_processors`, under which
  the narrow image's system domain on CPUs 0 and 1 of four reads rings 0
  and 1 only.
* `test/host/manifest_test.rb`, build and boot alike: a share naming
  only CPU 4 on a platform of CPUs 0 to 3 is refused with the record's
  name. Seeded fault: the parent's CPUs put in its place, under which the
  manifest packs.

### Scheduling

ERTS's scheduler is the second level, kept whole except at these points:

* **Executors.** Each normal scheduler and each dirty CPU scheduler is
  created with `erx_pthread_create_executor` as an executor of the domain's group,
  `S` of each ([CPUs and threads](#cpus-and-threads)).
  Each runs at its seat, its slot modulo the length of its group's run,
  which whoever starts it computes; the adapter names no CPU, so ERTS's
  own work stealing balances processes between schedulers that each
  have a CPU, as `+sbt` binding has them on a host. Dirty I/O schedulers,
  ERTS's helper threads (the aux thread and the system-message
  dispatcher) and the gate worker are workers in the same group, at
  seat 0, the run's first CPU.
* **Sleep.** `scheduler_wait` keeps ERTS's flag protocol and its aux-work
  loop. Where it called `erts_tse_twait` or `erts_check_io`, it reads the
  two epochs, takes the group's ready list when the status area's `ready`
  is not zero and dispatches it through the event table, runs any work
  that produced, and otherwise calls `erx_park` with the epochs and the
  timer wheel's next expiry as the deadline
  ([design-scheduler.md](design-scheduler.md#park-and-wake)). Thread progress's
  `prepare_wait` and `finalize_wait` bracket the park exactly as they
  bracket ERTS's sleep, so a parked executor counts as asleep and the
  deferred instruction barrier of code loading is issued on wake. The
  executor reads the epochs before it sets `ERTS_SSI_FLG_PARK_SLEEPING`, and a
  waker clears the flags before it calls `erx_executor_wake`, so a wake is
  seen in the flags or in an epoch. A dirty I/O scheduler is a worker and keeps
  its thread event, as every scheduler does in the two waits that are not for
  work, a suspended scheduler's and a thread blocking thread progress: an event
  is a umtx wait, which an executor may make, and each bit of the flags a waker
  cleared names a primitive to wake, more than one when a returned park is
  followed by a wait for a block of thread progress. No scheduler waits on a
  poll set.
* **Wake.** `wake_scheduler` and the paths that notify a scheduler after an
  enqueue call `erx_executor_wake` with the target's slot when the target's
  sleep flags show it parked, instead of setting its thread event or
  writing the poll set's pipe.
* **Spinning.** ERTS spins 10,000 iterations before an event sleep. A spin
  burns the group's quota, so the adapter's default is ERTS's
  `+sbwt none`, with `very_short` selectable; E-S1 measures both. On
  Fiasco `none` is the only setting, since a spinning executor there
  hears of its work later than a parked one
  ([design-fiasco.md](design-fiasco.md#scheduling)).
* **The safe point.** At each entry to `erts_schedule`, between processes,
  the adapter does, in this order: if the status area's `ready` is not
  zero, take the group's ready list and dispatch each label through the
  event table; if the capacity sequence changed, adjust
  `schedulers_online` and `dirty_cpu_schedulers_online` through ERTS's own
  machinery for changing them, which suspends and resumes schedulers
  within the `S` it has, while the kernel moves each executor to its seat
  in the run the word names; publish this executor's
  urgency if it changed. The same runs when the scheduler has no work,
  before it parks and as it leaves the sleep step, so no executor leaves
  that step with a label pending. A dirty CPU scheduler dispatches in its
  sleep step alone: a fire while its job runs wakes another executor.
* **Urgency.** With `ERX_GROUP_HINTS`, an executor publishes the urgency of
  the most urgent work it holds: the higher of the running process's
  priority and the highest priority queued on its run queue, mapped into
  the group's band (`low` and `normal` to the group's base, `high` to base
  plus one, `max` to the ceiling). It republishes when either changes,
  which ERTS knows at enqueue and at schedule-in. A hint is sampled only
  at the executor's own transitions, so it does not reach an executor
  that is ready and not running
  ([design-scheduler.md](design-scheduler.md#urgency-resolution)).
* **The urgent scheduler.** Without hints, as on Fiasco, no executor's
  level moves, and urgent work has a scheduler of its own. Where the
  boot information gives the runtime's group a ceiling above its base
  (`urgency_ceiling`, `urgency_base`), the adapter starts one more
  scheduler thread, of the worker class and outside `schedulers` and
  `schedulers_online`, which sets its own base to the ceiling once with
  `erx_thread_set_urgency` and, a worker, sits at seat 0, the run's first
  CPU, above the normal scheduler that shares it.
  Inside ERTS it is the last normal scheduler, left out of the counts
  Erlang reads, of capacity changes, of balancing and stealing, of
  `process_flag(scheduler, N)` and of a new port's run queue. ERTS's
  enqueue sends every unbound process whose own priority is `high` to
  its run queue and no other process there, and `max`, which OTP keeps
  for the runtime's own processes, stays on the normal schedulers; a system task's
  raise of the priority a process is enqueued at does not move it. With
  nothing to run it waits in `erx_ipc_wait` for the IRQ objects bound
  to it: the device lines, which `erx_device` binds to it in place of
  the group, and its wake bell, a doorbell the adapter binds to it and
  other schedulers trigger when they queue it a process. At each safe
  point it takes the deliveries already queued with waits whose deadline
  is zero, so a line waits for the running process's slice and not for
  the queue to empty. A `multi_scheduling` block suspends and evacuates
  its queue with the others, and the suspended scheduler goes on taking
  its lines and dispatching them as aux work, running no process. So a
  line's delivery and the `high` process it wakes never pass through a
  thread at the group's base, and wait neither for the base level's
  turn nor for an ordinary process's slice of reductions. Every
  process the runtime runs at `high` is on its urgent roster,
  with the bound on what one message costs it. Where the ceiling is the base the
  adapter starts none, and `high` processes run on the normal
  schedulers as in stock ERTS
  ([design-fiasco.md](design-fiasco.md#urgency)).
* **Deferral.** With `ERX_GROUP_DEFER`, the adapter raises the control
  line's `defer` count around the scheduler's run-queue locks, process
  locks taken by the scheduler, and the allocator's carrier locks, and when
  the count returns to zero with `yield_req` set, calls `erx_yield`
  ([design-scheduler.md](design-scheduler.md#deferred-preemption)). E-S3
  measures how long each holds `defer` raised.
* **Status words.** With `ERX_GROUP_STATUS`, `try_steal_task` tries first
  the run queues of executors whose status line reads `READY` (preempted),
  whose queued processes would otherwise wait for their executor's next
  turn on a CPU.
* **Job tags.** Every process carries a job tag, which it takes from the
  process that spawns it, at its creation, and never changes, except
  that `erx_job:spawn(Fun)`, a BIF, starts its process under a new tag
  and returns `{Pid, Tag}`: the runtime makes the tag from a 64-bit
  counter of its own that never repeats, so only the new process and
  the processes it spawns ever carry it. The shell starts each job this way
  ([design-shell.md](design-shell.md#job-control)) and program mode each
  run ([Native programs](#native-programs)). A process reads its own tag
  with `erx_job:tag/0`, a BIF, which is how
  `erx_prog_handler:start/1` names its caller's job
  ([design-programs.md](design-programs.md#the-handler)), and no call
  reads another process's. `erx_job:mark(Tag, Mark)`, `Mark` being
  `running`, `stopped` or `{ending, Reason}`, sets the tag's mark: the
  session marks its jobs' tags, and program mode's run server its
  runs'. The one place where a
  scheduler picks the next process to run reads the picked process's
  tag: a process of a stopped job goes onto its tag's set-aside list,
  linked through the process structure, instead of running, and a
  process of an ending job exits there with the job's reason. Clearing a
  stop puts the set-aside processes back on their run queues. A process
  running when its tag is marked runs at most to the end of its slice,
  and ending a job also wakes each of its members found among the
  runtime's processes, while each spawn checks its tag after the new
  process exists, so no process escapes its job's stop or end and no
  list of members is kept. A pick costs one more load and compare.

These retain ERTS's process state protocol, priorities' meaning, reduction
counting and balancing. With all group flags off, the adapter does only
the first five, besides job tags, which act only on the processes of a
stopped or ending job, and ERTS behaves as it does on a host with bound
schedulers and no busy waiting.

### The event table

The group's ready list is the runtime's one source of readiness: every IRQ
object the domain binds to its group, or that the system domain bound
there for it, lands on the list when it fires, and `erx_group_take_ready`
returns their labels, each once
([design-kernel.md](design-kernel.md#messages-gates-and-irq-objects)). The
adapter dispatches each label through the event table:

* **A connection sink** gets the lane port's input task scheduled, as
  [Connections in ERTS](#connections-in-erts) describes: a connection's
  bell says only "look at this connection", and the port's input task
  answers it on a normal scheduler, under the port's lock.
* **A port sink** gets an input task scheduled on its port, ERTS's own
  `ERTS_PORT_TASK_INPUT`, which a scheduler runs under the port's lock at
  its next turn. The program driver's ports are port sinks: the channel's
  doorbell and the record the gate worker deposits for a sub-space arrive
  this way, so each port's work is serialised by ERTS as every port's is.
* **A process sink** gets a message, the term registered with the entry,
  sent to the process with `enif_send`, with no caller, from the dispatching
  executor. The device NIF's interrupts (`{erx_irq, Device, Line}`) and
  the pipe NIF's ends are process sinks.

A label whose entry is gone, because its port closed or its process
exited after the object fired, is dropped, as the contract allows
([design-scheduler.md](design-scheduler.md#the-runtime-contract)). The
table is read on every dispatch and written when a sink registers or
goes, under a read-write lock; a dispatch allocates one short-lived
environment per delivery to a process sink, on top of the message itself.

**Which executor dispatches.** A trigger wakes whichever executor the
kernel chooses, and dirty CPU schedulers are executors, so a dirty CPU
scheduler dispatches too. A delivery therefore stays on what ERTS allows on
a thread thread progress does not manage: `enif_send` with no caller takes
its non-scheduler path, looking the process up with `erts_pid2proc_opt`
and a reference rather than the scheduler's raw lookup, and
`erts_port_task_schedule` opens with `erts_thr_progress_unmanaged_delay`
and allocates the task from a thread-preferred pool that falls back to
`erts_alloc`. A normal scheduler makes itself active for thread progress
before it dispatches from its sleep step. Dirty I/O schedulers have no
executor slot and never dispatch.

**A delivery is a hint.** Every sink treats a delivery as a reason to
look at its source, never as an event in itself: a connection's executor
reads both lanes' positions, a program port's input task reads its
channel's ring and the records the gate worker deposited, a pipe end
reads its ring, and a driver given `{erx_irq, Device, Line}` reads its
device's status registers. What the sink acts on is what it finds there.
So the adapter reuses one of its labels once it has unbound the object
bound with it, and the system domain reuses its own likewise
([design-domains.md](design-domains.md#connections)): a delivery that
reaches a later sink of the same label costs that sink one look, which
finds nothing or what its next look would have found, and neither half
of the label space runs out.

**The gate worker** is the one thread of the domain that waits in IPC: a
worker in an open wait on the domain's fault gate, which every space the
domain creates names at creation, so every exit and fault record of a
sub-space arrives there; a domain's own records go to the domain
library's fault thread in the system domain
([design-kernel.md](design-kernel.md#creating-spaces),
[design-system.md](design-system.md#ending-a-domain)). A port that
creates spaces registers the labels they carry, one per space that the
port allocates and never reuses, with its own IRQ object, which the port created with every right and
bound into the group, before it creates the first of them, and ends the
registration before it closes the object. For
each record the worker finds the port that registered the record's
label, keeps the record in the port's slot after those the port has not
taken, and dispatches the port as the ready list would: it triggers the
port's IRQ object. A record whose label no port holds, because its port
closed first, is dropped and counted, as the event table drops a label
whose entry is gone. A full slot drops the newest record and counts it
for the port; a port that finds a count above zero cannot know its
program's status, so it ends the program as a close of the port does and
reports no status it did not read. It parses nothing:
a record is a fixed layout the kernel wrote, copied once and checked by
`liberx`.

### Connections in ERTS

A connection between this domain and a peer is two sides, each one memory
object that one party writes, holding the ring of the lane it writes and
the reader page of the lane it reads, and two bells, created by the
system domain when it introduces the pair
([design-domains.md](design-domains.md#connections)). In ERTS a
connection is a **distribution entry** whose controller is a **lane
port**, and its inbound lane is drained under the connection's **drain
word**. Everything else is stock distribution.

**Identity.** Every domain is an Erlang node named `<id>@<host>`: its
identifier ([design-system.md](design-system.md#identifiers)) at the
machine's host name, such as `web@erxos` or `system@erxos`, with its
domain id as its creation, both from the boot information page. ERTS's
node table, its distribution entries and the decoder's test for the own
node are stock: an entry is keyed by its peer's node name, a pid's node
is its domain's name and
creation, and a pid of this domain's own name is local exactly as on a
stock node. `node()` returns the domain's name,
`erlang:system_info(creation)` its domain id, and `nodes()` the domains
it is connected to, each a visible connection. Domain ids are never
reused within a boot, so a creation names one domain of the machine, and
they start at 4, the system domain's id, because stock
`erlang:setnode/2` raises a creation below 4 to 4
([design-domains.md](design-domains.md#domain-ids-pids-and-references)).

**A pid's text** is the one documented difference. Stock ERTS prints a
pid as `<C.N.S>`, with `C` the node's channel number: 0 for the own node,
from `internal_channel_no`, and for another the index of the node name's
atom, from `external_channel_no` through the node's distribution entry.
erXos prints the creation of the node the term carries there (edit 18),
so a pid prints as `<D.N.S>` with its owner's domain id, local pids
included, a port as `#Port<D.N>` and a reference as `#Ref<D.a.b.c.d>`.
The number is read from the term's own node, not from the distribution
entry, so a pid of an ended domain prints that domain's id even after a
later domain of the same name has connected and the entry carries the
later creation. The parsing BIFs, `list_to_pid`, `list_to_port` and
`list_to_ref`, resolve `D` through `erts_channel_no_to_dist_entry`: `D`
names this node when it is the domain's own id and otherwise the
connected entry whose creation is `D`, and a `D` that no connected
domain has is `badarg`, as an unknown channel number is in stock ERTS. A
domain exposed to other machines reaches them
over the network service under the same name; a node of another machine
prints with its own creation, which can equal a domain id of this
machine, and `list_to_pid` then resolves the number to this machine's
domain ([Risks and open questions](#risks-and-open-questions)).

**Opening.** `net_kernel` runs in every domain, started by `kernel`
under the domain's node name with `erx_dist` as its distribution
protocol, OTP's documented interface for an alternative carrier.
`erx_dist:listen/2` returns the domain id as the node's creation, read
from the boot information page through `erx_dist:boot/0`, a BIF of the
lane driver's file, and registers with no port mapper, and `erx_dist:select/1` claims every node
name at this machine's host name; names of other machines belong to the
network service's carrier. `erx_connections`, the connection agent, is
the carrier's acceptor, registered in its own domain under its module's
name. When the system domain introduces this domain to a peer, the
domain's **domain pid**, its correspondent in the system domain, tells
the agent, in `connection_up` over the system connection: the peer's id
and node name, the slots of the domain's own side, the peer's side and
the peer's bell, the label the system domain bound this domain's bell
with, and the two data areas' sizes
([design-domains.md](design-domains.md#messages-between-the-domain-service-and-a-runtime)).
Every message from another domain arrives in its envelope (edit 16), and
the agent acts only on a record that arrives as `{erx_origin, 4,
Record}`, from the system connection, so a peer that was handed the
agent's pid can reach it but not steer it; it drops and counts every
other message but a call from its own domain, and
`erx_connections:dropped/0` reads the count.
It answers the domain pid, which the boot information page names and
`erx_dist:boot/0` returns with the system connection's other values. It
opens a port on
the lane driver with those values; the driver's open maps the two sides,
since Erlang cannot map memory, and registers the label as the
connection's sink in the event table. Each capability the record names has one
owner from then on, which closes it on every path: the port's open takes
the three once their words parse, whatever it answers, and
`erx_area:map/4` the pixel area's slot, whatever it answers. Each owner
decides alone what it takes, so the agent does both whatever the other
answers, and ends the port when the area is refused. The agent hands the port to
`net_kernel` as an accepted connection. `erx_dist:accept_connection/5`
runs no handshake: the peer's name, creation and flags are the
introduction's, and no cookie is asked, since the lane itself names the
peer. It connects a distribution entry for the peer's node name, with
the port as its controller, through `erlang:setnode/3` with the fixed
flag set and the peer's id as creation, as `dist_util` does at the end
of a handshake; for a lane port, `setnode/3` takes the creation from the
port itself, which opened with the introduction's peer id, so the
entry's creation, edit 16's `D` and the funnel's sender id have the one
source, and gives the port the connection's serial. It reports the node up to `net_kernel` as `dist_util`
reports it; the agent then answers `connection_mapped`. The flag set is
the frames' ([design-domains.md](design-domains.md#the-funnel)): OTP 29's
mandatory flags plus `PUBLISHED`, `DIST_MONITOR`, `DIST_MONITOR_NAME`,
`EXIT_PAYLOAD`, `SEND_SENDER`, `SPAWN`, `ALIAS`, `UNICODE_IO` and
`NATIVE_RECORDS`, and no atom cache and no fragments. `PUBLISHED` makes
the connection visible, so `nodes()` lists it; ERTS sends a process
monitor, its removal and its `DOWN` across an entry only when both
`DIST_MONITOR` and `DIST_MONITOR_NAME` are set, so both are. Operations
on the peer's registered names never cross: the sender drops them
(edit 27), and the receiving funnel refuses such a frame as malformed.
Nor does a link or monitor of a pid of an ended domain of the peer's
name: the sender answers it with `noproc` (edit 66).
The system connection is opened the same
way at start, from the boot information page, which names the system
domain's node, `system@<host>`: the agent opens the port as `erx_lane
system`, whose open reads every value from the page, and the system domain
holds `spawn` on the domain from its first frame. A send, link, monitor or
spawn toward a domain this domain has no connection with is one toward a
node that is not connected: ERTS asks `net_kernel` to connect, and
`erx_dist:setup/5`'s process asks the domain's agent to request an
introduction from the system domain, since only the system domain makes
connections. The system domain makes it for a domain the requester may
load code into; the connection reaches `net_kernel` on the accepted
path like every other, and `net_kernel` gives it the pending entry
(edit 84), so what ERTS queued on that entry goes out on it; otherwise
ERTS answers
`noconnection`, drops the message, or fails the spawn, exactly as for a
node it cannot reach
([design-root-session.md](design-root-session.md#connections-on-demand-the-carrier-asks)).

**The system domain is a node like the others.** Its runtime runs
`net_kernel` over `erx_dist` from its release's arguments
([Configuration](#configuration)), as the node `system@<host>` with
creation 4, the domain id the root-task entry writes on its page.
`kernel` starts `net_sup` before any application, so the system domain is
alive before the domain service starts, and every pid it hands out, the
domain pids included, names its node. Its page has no system connection,
so its agent opens no port at start. The agent opens the system domain's
side of each domain's system connection when the domain service asks,
with the values the domain library returned for that side and the
domain's domain pid, before the domain's first thread runs, and at the
domain's end finishes it and closes it with the reason the domain
service gives (**Closing**, below); it serves these two requests as calls
from the domain service and takes no record from a lane, since the
system domain is a party of no connection but the system connections.
The agent's answer to the open call names the port, which the domain
service hands to the domain pid. The open command of that side is
`erx_lane table` and its words, the system domain's own side first, then
the domain's side, the domain's bell, the label, the data areas of the
lanes the port writes and reads, the domain's id, the number and serial
of the domain pid, the one process whose records the port writes, the
control table's slots, and the domain's node; the domain library's
created map carries every one of them (`ctl_slots`,
`domain_pid_number` and `domain_pid_serial` beside the sides, the bell,
the label and the sizes). A domain's own port for its system connection
opens as `erx_lane system`, from its boot page, whose system connection
names the table's `ctl_slots` too.

**Control records.** The system domain's side of each domain's system
connection ends in the domain's control table
([design-domains.md](design-domains.md#connections)), and the port the
agent opens on that side is the only port that writes one. The domain pid
writes each connection-control record with the lane driver's control
command 3, `erlang:port_control(Port, 3, [<<Slot:32>>, Ctl, Payload])`,
`Ctl` being `term_to_binary({22, self(), Agent})`, the `SEND_SENDER`
control term from the domain pid to the domain's connection agent, and
`Payload` being `term_to_binary(Record)`. These are the bytes the entry's
encoder would write for the same send, since `term_to_binary/1` and the
distribution encoder are the same `enc_term` and the fixed flags use no
atom cache and no distribution header. `term_to_binary/1` writes no
export, and none is needed: a record's payload names no process, and its
control term names the domain pid, which exports itself to the domain
before the domain starts, and the agent, which init's ready report
exported to the system domain. The driver writes the frame and its length
into the slot through `erx_lane_ctl_put`, the table's one writer, stores
the slot's `seq` plus one with release order, rings the domain's bell,
and returns once the record is published. The call runs under the port's
lock, so the table has one writer at a time, and it touches neither the
ring nor the entry's queue: a full ring, a paused port, a busy entry and
`system_queue` (edit 10) never apply to a record, which is why the port
may pause its output for ordinary frames.

The driver refuses the command from any process but that domain pid, on
any port that has no table to write, for a slot past the table's last,
for a control term that does not end within `ERX_CTL_MAX` bytes and for
a frame longer than `ERX_LANE_CTL_SLOT`. Each refusal writes nothing and
raises `badarg` in the caller, which no correct caller meets; a domain
pid that meets one does not catch it and dies, so the domain service
stops the domain ([design-domains.md](design-domains.md#domains)).

**The agent and `net_kernel` live as long as their domain.** The agent
is linked to `net_kernel`, as every carrier's acceptor is, and in every
domain the end of either halts the runtime with status 69: a domain's
domain pid keeps the agent's pid for the domain's life, so a domain
whose agent ended could take no connection-control record again, and
the domain's connections end with `net_kernel`; in the system domain
every system side ends with them, and no domain could learn of it,
since a lane has no close. The one exception is `net_kernel` ending
with `shutdown`, which only its supervisor gives it: in the runtime's
own ordered end, or after a sibling's crash in `net_sup` or
`kernel_sup`. Both supervisors are `one_for_all` with intensity 0, so
after a crash `kernel_sup` gives up and the runtime ends as well. The
agent then ends quietly, and so does the system connection's owner,
which is linked to `net_kernel` too, so an ordered end ends as it was
told, `init` halting the runtime with its own status. `net_kernel`'s
end also ends every connection's port with `net_kernel_terminated`,
which can reach the owner before `net_kernel`'s own exit; the owner
then awaits that exit and decides on its reason. Either counts only
once `net_kernel` is exiting or gone, so an `'EXIT'` message a live
process sends in its name ends the connection like any other end. A
later start of `net_kernel` halts at its first accept, since the
carrier starts one agent per runtime. This rests on that supervision
tree: only a local `supervisor:terminate_child` with no restart would
leave a runtime running without its agent and without its system
connection.
Neither can be ended or steered from another domain, whoever hands its
pid out. Edit 8 gives a peer only `send` on a pid it encodes, so no peer
can link to either or send it an exit, and edit 16 wraps every message
from another domain, so one reaches either only as `{erx_origin, D,
Msg}`. The agent acts on it as above; `net_kernel` is a `gen_server`
started without `{erx_serve, any}` (edit 59), so a call from another
domain reaches its `handle_info`, whose catch-all logs and drops it, and
no domain reaches its calls, among them `{spawn, M, F, A, Gleader}`,
which would run code in its domain, and `{disconnect, Node}`, which
would end a connection. `erx_dist`'s connection owner acts on
`{Kernel, disconnect}`, which names `net_kernel` by a pid any peer can
write; from another domain that message arrives wrapped and falls to the
owner's catch-all.

**No ticks.** A connection between domains has no tick supervision. The
carrier reports no ticks: the connection's owner process, which
`erx_dist` starts and `net_kernel` sends its `tick` and `aux_tick` to,
ignores both, writes no tick into a lane and never ends a connection for
silence, so `net_kernel`'s tick timer and `net_ticktime` do not apply to
these connections. A silent peer is only silent, and a domain starved of
CPU must not be disconnected: losing its connection to the system domain
ends it. A peer's end reaches the domain as the system domain's
`connection_down`, which needs nothing from the peer
([design-domains.md](design-domains.md#introduction-and-connection-down)).

**Sending.** `erts_dsig_send` encodes the frame onto the entry's queue as
stock ERTS does; the entry's output goes to the lane port's `outputv`,
which writes the frame into the outbound lane's ring as one record, a
long one in parts as room returns, and, when its store of the write
position crosses the position the peer published in its reader page,
rings the peer's bell ([design-domains.md](design-domains.md#the-peer)).
The ring is single-producer by construction: ERTS runs a port's
callbacks under the port's lock. When the ring lacks room, the driver
publishes the position it waits for, leaves the rest at the head of the
entry's queue and pauses the port's output; the peer, once its read
position crosses that position, rings this domain's bell, and the lane port's input task, which that bell schedules, resumes the
output. Frames for a full
lane therefore wait in the entry's queue, in this domain's memory.
Connection-control records never enter that queue (**Control records**,
above), so neither the pause nor edit 10 ever applies to them. The
entry is **busy** once that queue passes ERTS's busy limit, 1 MiB
(`ERTS_DE_BUSY_LIMIT`), and ERTS suspends a process that sends on a busy
entry, as it suspends senders to any busy distribution connection;
`erlang:send/3` with `nosuspend` returns `nosuspend`, and processes
sending to other domains carry on. So a `gen_server:call` to a stalled
peer blocks the caller and nobody else. The system domain suspends no
sender: a message past the manifest's `system_queue` is dropped and
counted on the receiver, and any other signal that does not fit ends the
connection (edit 10). A frame larger than `ERX_FRAME_MAX`, which no lane carries,
takes ERTS's own too-large path, `ERTS_DSIG_SEND_TOO_LRG`: the sender
gets `system_limit`.

**Senders that are refused, and told.** A process that must never
suspend, the network stack's socket process for one
([design-network-stack.md](design-network-stack.md#the-socket-process)),
sends with `erlang:send/3` and `[nosuspend, notify]`
([design-domains.md](design-domains.md#flow-control) gives the rule).
The refusal is stock: a `nosuspend` send to a busy entry returns
`nosuspend` without encoding anything (`dist.c:3417-3419`,
`bif.c:2489-2491`). The busy check takes no lock and the send's last
phase queues a `nosuspend` frame whole, so the queue can pass the busy
limit by one frame of each process caught between the two; a plain sender
adds fragments only while the queue is under the limit and then
suspends. Edit 67 adds the notification:

1. **Enlisting.** The refusal records the entry's `connection_id` under
   the lock the busy check holds. A refused send with `notify` then
   enlists the process on the entry's `notify` list, beside `suspended`,
   only while the entry still has that connection and, read again under
   `qlock` as the suspend path reads it, is still busy; otherwise it sends
   the notification at once, since the queue drained or the refusing
   connection ended. So each refusal is followed by exactly one
   notification, none is lost between the check and the lock, and no
   sender joins the list of a connection that did not refuse it.
2. **Telling.** Every site that resumes suspended senders, the output
   path under the limit, the controller's data path and a connection's
   end, gets them from the one function `get_suspended_on_de` under
   `qlock`, which also takes the `notify` list and returns neither list
   while the entry's exit is scheduled, so the end's own call takes both; its callers send
   `{erx_lane_ready, Node}` to each enlisted process once they have
   dropped the lock. A refused sender is told exactly where a suspended
   one would resume, and no site can be forgotten.
3. **The option.** `erlang:send/3` takes `notify` only with `nosuspend`
   and a destination on another node; elsewhere it is `badarg`.

A process enlisted twice is told twice; the socket process sends nothing
between a refusal and its notification, so it is enlisted at most once.
The message is a local one, made by the runtime, which only a process of
the domain itself could forge, and a forged one costs its receiver one
refused attempt. Its cost against a stock-ERTS bell process per
destination is on the watch list
([todo-performance.md](todo-performance.md)).

ERTS's own `async_dist` flag keeps its stock meaning, with no edit: a
flagged process's frames go onto the queue whatever its size and count
toward the queue's total but not toward `qsize`, which alone decides
**busy**, so the process is never suspended and a `nosuspend` send from
it is never refused (`dist.c:3412-3419`). A runtime's default for new
processes is the emulator flag `+pad`, which a domain's specification may
set, so a process that relies on being refused clears the flag at its
spawn: the socket process is spawned with `{async_dist, false}`
([design-network-stack.md](design-network-stack.md#the-socket-process)).
A process that sets the flag grows only its own domain's memory. Two
counts must therefore not read the total as something else: edit 10, in
the system domain, measures against `system_queue` the bytes every process
queued, flagged or not; and the answers a connection holds are counted at
their source, by edit 11, never as the queue's total beyond `qsize`.

**Receiving.** A connection is a port sink like any other. Its bell
schedules the lane port's input task; ERTS runs that task on a normal
scheduler under the port's lock, so the lane has one consumer by
construction and no executor drains a lane directly. The input task runs
the funnel's steps up to its allowance, `-erx lane_batch` frames,
resumes paused output if the peer's read position has crossed the
published wait, and reschedules itself when it reached its allowance;
otherwise it returns with its take armed, so the peer's next write rings
the bell. `erx_dist` schedules the task once
after `setnode/3`, so frames that arrived before the port controlled the
entry are drained without a bell. A dirty scheduler that dispatches a
bell only schedules the task. The bell schedules the task through one of
two reusable task handles, since ERTS clears an input task's handle only
after the task returns: a bell during a run schedules the next run on
the other handle, and a bell that finds both set schedules nothing, since
one of the two runs has not started and reads what the bell announced. A
port that ends inside its own input task holds that task's handle until
the task returns, so a slot goes to a new connection only once both its
handles are clear. Input never waits on output: the task takes frames whether
or not the entry is busy, so two domains streaming to each other cannot
hold each other's lanes. The funnel's answers, and ERTS's own to a
`LINK`, `MONITOR_P`, `UNLINK_ID` or spawn request, go on the entry's
queue as sends with no sending process, which ignore the busy limit and
count only toward the queue's total (`total_qsize` beyond `qsize`).
Only a frame that can produce such an answer is bounded: each answer
counts toward the entry's `peer_held` (edit 11),
and a connection whose answers do not fit ends, since a peer that asks
and never reads its answers has stopped working. The current
implementation measures the answers the entry holds unsent, the queue's
total beyond `qsize`, against `ERX_LANE_ANSWERS_MAX`, 1 MiB: the task
takes such a frame only while they stay under it, and past it ends the
port with `erx_lane_answers_unread`.
The input task reads the lane as its consumer
([design-domains.md](design-domains.md#the-peer)): when its store of the read position crosses the
position the producer published in the ring's header, it rings the
peer's bell. Each step copies one record out of the ring, through
`liberx`'s `erx_lane_take`, the only reader of a ring, into a private
buffer that grows as the record's bytes arrive and is never allocated
whole on its header's word, so a record past the domain's `max_frame` is
dropped as it passes and never held; in the system domain `max_frame` is
the largest `max_request` a grant may name, so what a domain can make it
buffer is one request ([design-domains.md](design-domains.md#flow-control)).
The step then runs the funnel on the copy, with the lane's peer as the
sender and the export table as the authority
([design-domains.md](design-domains.md#the-funnel)), and hands an
accepted frame to `erts_net_message` on the connection's entry, which
keeps order per connection, or queues the funnel's own answer on that
same entry. The message in an accepted frame stays encoded until its
receiver takes it, which is ERTS's lazy distribution decode; in the
system domain that decode runs in safe mode (edit 9), so the system
domain never learns an atom from another domain (D5), and a reason
refused for an atom arrives as `{erx_foreign_reason, Bin}`, its bytes
opaque and unchecked past the refusal, so no exit is lost. The receiver's queued undecoded frames count toward
its **queue quota**: when an authorised frame's target has
reached it, the drain leaves that frame in the lane and takes nothing
more from that lane until the target's decodes bring the count below the
quota ([design-domains.md](design-domains.md#flow-control)). In the
system domain a process's quota is its facet's or the manifest's
`system_queue`, so a facet process that never reads holds at most its
quota and one frame, and its grantee's lane, which then fills, holds the
rest in the grantee's own runtime; elsewhere it is `-erx queue_quota`,
none by default, as in stock OTP. The same bytes count toward the
receiver's `max_heap_size`, which is what the process sees, and a
process about to wait in `receive` at its quota first decodes what is
queued on it, so no wait sits behind a pause of its own making.

**The control table.** On the system connection each run of the input
task first takes the control table, outside its allowance, since the
table holds at most `ctl_slots` records: for each control slot whose
`seq`, acquire-loaded, differs from the copy the task keeps,
`erx_lane_ctl_take`, the table's one
reader, copies `len` and `zero` once, checks that `len` lies from 8 to
`ERX_LANE_CTL_SLOT` and `zero` is zero, and copies the frame once into a
buffer of one slot's size, apart from the buffer of the ring's open
record, so a long record half read holds no record back. It then
runs the funnel on the copy and hands it to `erts_net_message` as it does
a ring's frame, and the task keeps the `seq` it took. A `len` or `zero`
out of range is malformed, which ends the system connection and so halts
the domain, as a malformed record of its ring does; a frame whose target
is at its queue quota stays in its slot, its `seq` not kept, until the
count falls; a `seq` that moved by more than one since the copy is
counted as a rewritten slot, and every record taken is counted, both
among the counts that control command 0 returns. The record's bell rings
after its `seq` is stored, and the run that bell schedules loads `seq`
after it, so no record waits for a later bell. A domain's lane ports for
its other connections have no table.

**Authority.** The funnel's verdict for an operation that needs a right
the peer does not hold on the target is **unheld**. The driver then does
what stock ERTS does for the same operation on a process that does not
exist, through the entry's own queue, so the answer is in order with what
the target sent before (D9): a message, alias send or exit signal
is dropped and counted; a link gets an exit of reason
`noproc` and a monitor a `DOWN` of reason `noproc`, each queued with
ERTS's own `erts_dsig_send_exit` and `erts_dsig_send_m_exit`; a spawn
request without the spawn right gets a `SPAWN_REPLY` of `noconnection`.
Nothing of this reaches ERTS's link, monitor or spawn code, and neither
the outcome nor its timing tells the peer whether the target lives.

**The export table's three writers**, each an act of the name's owner
([design-domains.md](design-domains.md#exports)):

1. **Handing out a name.** When the external encoder puts one of this
   domain's own pids, or one of its active aliases, into a frame for a
   peer, in the control term or the payload, and the peer holds nothing
   on the name yet (edit 8), it adds the peer with `send` alone, which
   covers messages, alias sends and monitors; the sender of every control
   term is handed out this way, never with more. So a peer can message,
   call and monitor a process whose name it was handed, and cannot link
   to it or kill it. A name encoded again toward a
   peer that already holds it changes nothing. The encoder knows the
   entry it encodes for, as it knows it for the atom cache, so the write
   costs one look at the name's holders.
2. **A spawn into the domain.** When `erts_net_message` creates a process
   for a `SPAWN_REQUEST` from a connection, the runtime adds the spawner
   to the child's holders with `send`, `link` and `exit` before the child
   runs, so a parent keeps over a child in another domain what ERTS gives
   it over any child, and `spawn_link` and `spawn_monitor` keep their
   meaning.
3. **`erx:export/3`.** A process of the domain sets what a peer holds on
   one of the domain's own names, a pid or alias of the domain or the
   domain itself, to exactly the rights it names:
   `erx:export(Name, Rights, Peer)`, widening or narrowing. Only the
   owner grants: no other site writes a holder, and no frame from a peer
   does. A domain's runtime exports `init` with `send` and the domain's
   name with `spawn` to the system domain, named in its boot information,
   before it reads its first frame, which is how stock `spawn_opt/5` and
   `spawn_request` with the domain's node name reach every domain the
   system domain created; it exports `init` with `send` to the domain's
   spawner, also named there; and it gives the domain's name `spawn` to
   each peer whose `erx_connection_up` carries the spawn grant, the
   spawner's among them, which is how a spawner reaches the domain it
   asked for. That hold is written by `setnode/3`: the agent opens the
   connection's lane port with the grant among the open's words, and
   `setnode/3`, as it gives the port the connection's serial and takes the
   creation from it, writes the peer's hold with that serial before the entry is
   connected and before the port controls it, so the funnel never reads
   a frame of the peer's without it. The agent sets the hold again on
   each `erx_spawn_grant` the system domain sends for a connection that
   is up
   ([design-root-session.md](design-root-session.md#spawn-follows-load-authority)).
   No other peer holds `spawn` unless the release's boot script says so.

Holders end with their name: a process's exit clears its holders (edit
13), an alias's deactivation, under OTP's own alias rules, clears the
alias's (edit 14), and a connection's end ends every holder toward its
peer. Each holder is written for one connection: its **serial**, a
number the peer's distribution entry takes with ERTS's connection id
when the connection goes pending, and no other connection of the boot
has, is stored with the holder. The encoder reads it with the connection
id when it prepares a frame, the spawn-into path only while the
request's connection is the entry's, and `erx:export/3` from the peer's
connection that is up; `setnode/3` gives it to the lane port, whose
funnel's lookup compares a holder's serial with its own. So a holder of a
connection that has ended holds nothing on any later one: two domains
introduced again start with no holder of the earlier connection, by
construction, with no walk over the names. Serials grow, so a write
finds the peer's holder of an earlier connection, which it drops before
it goes on as for a peer that held nothing, or of a later one, when the
writer is an encode that ran across a reintroduction, whose frame is
dropped too, and then it writes nothing. `erx:exports/1` lists only
holders on a connection that is up, and `erx:export/3` granting to a
peer that has no connection with the domain returns
`{error, noconnection}`. A frame that arrives for a name its peer holds nothing on is
unheld, and gets what a dead process gets, so a stale pid names nothing
(D1). A pid export therefore lasts as long as the process, and the
revocable name is an alias, as in stock OTP.

**Closing.** A connection closes from this side when the funnel refuses a
frame as malformed, when the lane's ring or reader page fails its checks,
when a signal does not fit the connection's `peer_held`, when a process
of the domain calls `erlang:disconnect_node/1` on the peer, or when the
system domain says the connection is down. When the system domain says
so, in `connection_down`, the agent first has the port **finish**: the
lane driver's control command 2, beside 0 for the counts, 1 for one
run of the input task and 3 for a control record (**Control records**,
above), reads the lane's write position once and has the input task
take every whole record before it, through the funnel as
always, waiting on nothing the peer would have to do. A dead peer's
position is final, so the frames it published before it ended are
delivered, and a live peer's frames after that position are lost with the
connection. While it finishes, the port writes nothing more into the
other lane, so the bound on unsent answers does not stop the input task,
since what remains is at most one data area, and a frame whose only
effect would be an answer (a noproc exit or `DOWN`, a spawn's error
reply, a conditional `LINK` the target does not keep) is dropped and
counted, so what the finish queues is bounded by
what it takes; a port that controls no entry yet takes every whole
record before the position and drops and counts each; a process at its queue
quota pauses it as at any time, which waits on a process of this domain
and never on the peer; a record that the position cuts short is
dropped and counted, and a
malformed one ends the port as a malformed record always does. When the
last record is taken the driver sends the agent `{Port, erx_lane_finished}`,
and the agent ends the port with `exit(Port, Reason)`, `Reason` being
the one `connection_down` gave. In every other case the port ends with
the driver's own reason, an atom such as `erx_lane_malformed`, or with
`net_kernel`'s. ERTS then runs `erts_do_net_exits` on the entry with the
port's reason, which fires every link, monitor and pending spawn the
domain holds across it with `{domain_down, D, Info}` when that is the
reason and `D` is the peer's id, and with `noconnection` for every other
reason (edit 56), so a peer's death reaches its links and monitors as
`{domain_down, D, Info}`, the same reason its domain pid exits with. The
reason is advisory: a process that can send an exit or end a monitored
process can send the same shape, a peer's own process included, so what a
domain's end is, is the domain pid's exit and the death record, both the
system domain's own. The library calls built on links and monitors keep stock's results
for a node gone down (edit 64): a remote spawn returns a pid that exits
with `noconnection`, `gen:call` exits `{nodedown, Node}`, `erpc` raises
`{erpc, noconnection}` and `rpc:call` returns `{badrpc, nodedown}`. ERTS sends `nodedown` to the node's monitors as on a stock
node, and the lane driver's stop unmaps both sides and closes its three
capabilities, which the port's open took, so a connection that ends leaves
no entry in the domain's handle table; a pixel area's capability is closed
by the area's destructor once it has unmapped the area
([design-display.md](design-display.md#the-pixel-area)). `erx_connections` then answers `connection_unmapped`, or, when this side ended
the connection, tells the domain pid `connection_lost` with the reason. The system
domain deletes the connection's objects only once both parties have
unmapped them or ended, never on a timer while a party lives
([design-domains.md](design-domains.md#introduction-and-connection-down)).
The system connection is never closed from this side while the domain
runs: a malformed frame or a failed check on it, or any other end of its
port or its owner, halts the domain instead, with status 69
(`EX_UNAVAILABLE`), since the domain has no services without that
connection and could tell no one. The one exception is a `shutdown`
of `net_kernel`, which only its supervisor gives it, as in the
runtime's ordered end: the owner follows it, as the agent does (above). When the system domain ends the connection, the
domain service stops the domain
([design-system.md](design-system.md#ending-a-domain)). The
system domain's side closes the same way: at a domain's end the domain
service has its agent finish that side and end its port with
`{domain_down, D, Info}`, so every system-domain process linked to or
monitoring a process of the domain gets that reason, behind everything
the domain published.

**Facets** are processes of the system domain that act only for their
grantee; a facet sees frames only from its grantee's lane, since the
funnel marks nothing and the drain names the entry; each message from
another domain arrives as `{erx_origin, D, Msg}` with `D` the lane's peer
(edit 16), and a message whose decoded size is past the facet's
`max_request` is dropped and counted before it is queued (edit 12)
([design-domains.md](design-domains.md#facets)).

### Programs as ports

A native program of a session is a port of the session's runtime: owned by
a process, linked to it, closed with it, spoken to by messages, and
reporting `{exit_status, N}`. Its program side, the spaces it runs in,
the channel protocol, the handler's duties and the personality are
[design-programs.md](design-programs.md#a-program-is-a-port); the port
driver, `erx_program`, is the runtime's side and makes every kernel call
about a program.

**Starting.** `erx_program:start(Spec)` opens a port on the driver; the
driver's `start` is a plan validated whole before any effect, then
applied in this order, each step undoing the ones before it on failure:

1. **Validate.** The spec names the image, a program of the boot image
   by its path in the session's release (`image => <<"bin/NAME">>`) or a
   code object the session holds through an `rx` grant by its value in
   the session's table (`image => {object, Cap}`); the handler, a
   process of the session (the owner by default); the parent of the
   program's anchor; the pipe ends and descriptors the program inherits,
   a window's buffer among them as `{mem, Lease, Pages}`, the number
   of a lease its caller holds, in which case the handler is the owner
   and no other process
   ([design-display.md](design-display.md#the-pixel-area));
   what its startup message carries, which `erx_program:start/1` checks
   with the program protocol's generated grammar before it opens the
   port, with the longest encoding of each capability value standing in
   for the values the install makes; the size of its data area; and the
   guarantee and cap of its budget and the limits of its group, which lie
   within the session's pool for programs and the session's grant.
   Once the spec is valid and names a buffer, the start takes its lease
   with `erx_area_lease_take`, which answers it only to the port of the
   lease's holder; the take is the start's first effect, so its undo,
   the lease's return, is the last. A pipe end the program inherits is an
   entry `{N, {pipe_hand, Number, Descriptor}}`, the pipe server's
   [hand-off](design-pipes.md#hand-offs) to the handler, in whose
   `Descriptor` each capability value is written `{hand, I}`;
   `erx_program:start/1` checks that a descriptor's `I` run from 1 to
   their count, each once, and that `Number` is from 1 to 2^64 - 1, refusing
   anything else with `badarg` before it opens the port, and writes each
   number into the open command as a decimal word, as it writes the
   lease's. With the lease, the start takes each hand-off with
   `erx_pipe_hand_take`, naming the program by the pid of its open
   command, which answers it only when the hand-off is for that program
   and the process opening the port, which `driver_connected` names while
   the start runs, is its owner, so a start whose handler is not the
   hand-off's owner, or that names another program's hand-off, fails with
   `einval`; the first take also takes the port's hold on the program's
   holder entry, which the driver, if it took the hold, lets go with
   `erx_pipe_holder_release` after it releases the anchor, just before it
   returns the lease, so the pipe server reads the program's gone only
   once no image of it runs, and after which no take for the program
   succeeds. A start whose take fails after an earlier one succeeded
   fails whole with `einval` and lets go every hand-off it took. The
   image's capability table is the largest the backend takes
   (`erx_space_cap_limit_max()`: `caps_max` on erXos's kernel, less on
   Fiasco), so it takes the fixed installs, every copy the
   hand-offs hold and those `erx_program:install/2` passes while the
   program runs; the anchor's holds `program_cap_limit`
   (`abi/erx_abi.txt`).
2. **Create the channel and the data area**: two sides and two
   doorbells, in the side layout of a connection, each side written by
   one party and mapped read-only by the other
   ([design-domains.md](design-domains.md#connections)), from the
   session's budget, with the session's mappings of the two sides; the
   session's doorbell bound to the session's group under the port's
   label, registered as the port's sink in the event table; and the
   program's data area, from the session's budget as the channel is
   ([design-programs.md](design-programs.md#the-channel)), with the
   session's read-write mapping of it. They come
   first, before the program's budget, so the undo, last step first,
   deletes them only after that budget is destroyed, and the program
   never faults on its own channel.
3. **Create the program's spaces** as
   [design-programs.md](design-programs.md#a-program-is-a-port) lays them
   out: carve the program's budget from the session's pool for programs; create its group,
   a child of the session's programs group with the limits the spec
   gives; create its **anchor**, a space with no thread whose parent is
   its starter's anchor, or the session's space for a program the shell
   starts, with the session's fault gate and a label of its own; and
   create its **image**, the space its threads run in, below the anchor,
   with another label. The port allocates each label and never reuses
   it, so a record's label says which program's space, and which of its
   two spaces, the record is about, whatever order the records come in. So the kernel ends the program with its starter and its
   session, ends the program's children with it, and keeps it within the
   session's budget and grant
   ([design-system.md](design-system.md#sub-spaces)). Before the anchor,
   the driver registers the anchor's and the image's labels with the gate
   worker under the session's doorbell of step 2, so no record of the program's spaces
   arrives before a port listens for it
   ([The event table](#the-event-table)).
4. **Map the image.** A window's buffer the port took a lease of is
   mapped first, its pages read-write at the buffer place, with
   `erx_area_lease_map`; the port keeps the lease until the release has
   destroyed the anchor, which ends the mapping, and then returns it. A program of the boot image is mapped from its
   slices with `erx_image_map`, its code shared with every program that
   runs it; an executable file runs the boot image's loader, `erx_exec`,
   the release's entry at `loader_path` (`libexec/erx_exec`), mapped the
   same way, with the code object installed beside it, which once it
   runs in the image checks the file
   with `erx_elf_plan` and maps its code from the file object, never
   writable and executable at once
   ([design-programs.md](design-programs.md#what-a-program-can-start)).
   The three chokepoints stay the only readers of headers, copiers of
   code and mappers of code ([design.md](design.md#chokepoint-checks)).
5. **Install** into the image's table the budget, the group, the
   channel's objects, the data area, the copies of each hand-off, in
   its list's order, and the code object of an executable file; bind the
   program's doorbell to the program's group with the channel's fixed
   label, `prog_channel_label` (1), and each hand-off's doorbell with
   its end's label, `(Pipe << 32) | End`, which never equals it
   ([design-pipes.md](design-pipes.md#waiting-and-doorbells)); let each
   hand-off go;
   and create the image's first thread, stopped, with the values of the
   budget, the group, the channel's two sides and the session's doorbell,
   then the session's own CPU feature words, in its argument registers.
   The driver's start ends here: the port is open and its owner, linked
   to it as ERTS links every port, reads the start's answer, which carries
   the values the install made that the startup message names, each
   hand-off's in its list's order, which `erx_program:start/1` puts
   where each `{hand, I}` stands; an answer with another count of
   values for a hand-off fails the start with `einval`.
6. **Write the startup message** as the first frame of the image's
   inbound lane, in the form the programs design defines: the program's
   process ids, arguments, environment, working directory, signal state,
   data area and the values of its descriptors in its table, and no
   Erlang pid
   ([design-programs.md](design-programs.md#the-startup-message)). The
   owner builds the frame with those values and hands it to the driver's
   send command, the path a later frame to the program takes too; the
   driver bounds its size, writes what fits and the rest as the program
   frees room, and keeps at most one frame. The program checks the frame
   whole, and a program that breaks the lane's checks while it is written
   ends as a fault ends it, with `SIGSYS`.
7. **Start the first thread** with the driver's run command, which
   carries no frame and starts the thread once, pausing the image first
   when the spec says the program's job is stopped
   ([design-programs.md](design-programs.md#job-control)). The thread may
   start while the frame is still being written: the program reads the
   message as it is published and runs nothing of its own before the
   whole message is checked. `erx_program:start/1` runs steps 6 and 7
   after the start's answer, and closes the port when the driver refuses
   either, which kills the program.

**Serving.** The session's doorbell schedules the port's input task; the
task copies each frame out of the outbound lane once through
`erx_lane_take`, runs the funnel in its channel mode, structure alone,
since a channel carries no name with authority, and decodes the request
in safe mode, since every atom of the protocol is in every runtime image
and a program creates none; it then delivers each request and notice to
the handler as `{erx_channel, Port, Request}`, within the program's
**credit**, which the driver keeps from the frames it writes and reads: a
reply slot is busy from the request the driver delivers on it until it
takes the reply on it with `send/2`; a `{closed}` notice is due once for
each pipe end that a frame it wrote gave the program; and a `{drained}`
notice once for each frame it wrote that names a writer gone to a read
end. The driver never parses the frames it writes: `send/2` encodes the
term into the frame's bytes and, from the same term, names the pipe ends
the frame grants and the gone writers it names, and the driver counts
those. One encoder builds the bytes and the lists from the same term, so
they cannot diverge. A request on a busy slot, or a notice that is not due, is a frame
outside the grammar and ends the program with `SIGSYS`
([design-programs.md](design-programs.md#the-program-protocol)), so the
handler receives at most one message of a program for each credit,
whatever the program writes. The program driver answers every `port_control` command only from
the process that opened the port, the handler, and refuses any other
caller `einval` before it reads the command, since ERTS lets any
process call `port_control` on a port it names. A program port refuses
`port_connect/2`: the driver sets `ERL_DRV_FLAG_ERX_NO_CONNECT`, which
`set_port_connected` checks (edit 71), so the port's owner, the process
every message of the port reaches, is always the process that opened
it, and nothing has to track the two apart. The handler acts with the session's
authority after checking the program's own table, and installs
what the program's table gains with `erx_program:install(Port, Caps)`,
which goes through the session's capability to the image the port
serves and fails with `ERX_EDEAD` once that image has stopped; for a
pipe end `Caps` is a hand-off, `{pipe_hand, Number, Term}`, which the
driver takes only for the handler when it is also the hand-off's owner,
and installs and binds as the start does, answering
`{ok, Term}` with each `{hand, I}` replaced by its value
([design-programs.md](design-programs.md#the-handler)). File data never
crosses the channel per byte: it moves through the program's data area,
which the handler fills and drains with `erx_program:data_write/3` and
`data_read/3`, each a copy into or out of one slot through the session's
mapping, which the driver takes only within
the slot it names and the program's `slots`
([design-programs.md](design-programs.md#descriptors-and-files)). A
program's shared mapping of a file is the session's memory object for
that file, which the handler fills with ordinary reads, installs into the
program's table with `install/2` for the program to map, and writes back
with ordinary writes ([design-files.md](design-files.md#shared-mappings)).

**Writing to the program.** `erx_program:send(Port, Term)` encodes one
frame onto the inbound lane, a reply or a report, a signal's included,
and never suspends the handler, since no process of the session waits on
a program (P3 of [design-programs.md](design-programs.md#invariants)). It
returns `ok` once the driver has taken the frame, writing what the lane
has room for at once and the rest as the program frees room, and `busy`
while the driver still holds part of an earlier frame; the handler then
keeps the frame as **owed**, writes nothing newer before it, and sends
it again when the driver tells it, with `{erx_channel_room, Port}`, that
the program's event executor has freed room and rung the session's
doorbell.

**Signals.** The driver keeps no signal state and triggers no IRQ object
of the program's. A signal the program may catch is a report the handler
sends with `send/2`, in order with every other frame on the lane, so a
child's exit report precedes its `SIGCHLD`; the program's own event
executor applies it, raises the signal in `liberx`, and triggers the
signal IRQ object of the thread that takes it, which that thread's vCPU
state area turns into an upcall
([design-programs.md](design-programs.md#signals-in-liberx)). The session
therefore holds no capability to the signal IRQ object of any of the
program's threads, only to the doorbells it made itself, its channel's
and its pipe ends', and none of its capabilities has to follow the
program's threads across a `fork` or an `exec`. What needs no
cooperation from the program is the
driver's: `SIGKILL` is `erx_program:stop(Port, anchor, Status)`, which
stops the program's anchor with the kernel's stop call, `erx_space_stop`,
and with it the program's whole tree; `SIGSTOP` and `SIGCONT` are
`erx_program:pause(Port)` and `erx_program:resume(Port)`, which call
`erx_space_pause` and `erx_space_resume` on the image as job control does,
the handler reporting `SIGCONT` after a resume whether the program
catches, ignores or blocks it, since the session never sees the program's
dispositions ([design-programs.md](design-programs.md#job-control)).

**Fork.** `erx_program:fork(Port, Spec)` makes a child of the program:
its channel and data area, as step 2 does, then its budget, its group
and its anchor below the parent's anchor, as step 3 does, and its image,
empty; pauses the parent's image with
`erx_space_pause` and has a **copier**, a worker of the session's space
in the parent's group, wait for its threads to finish their calls with
`erx_space_quiesce` under that hold and copy it into the child's with
`erx_space_copy` under it, calls a sub-space's creator may make, so the
copy runs on the parent's grant, and resumes the hold by its ticket
with `erx_space_resume` when the copier reports, or earlier to give the
fork up, which ends the copier's quiesce or copy with `ERX_EBUSY` and
touches no other hold on the parent; and completes the child as steps 5
to 7 do, with the fork message as its startup message and its first
thread at `liberx`'s fork entry. It returns the child's port, owned by
the caller, the child's handler
([design-programs.md](design-programs.md#fork)).

**Exec.** `erx_program:exec(Port, Spec)` builds the program's next image
below the same anchor, mapped as step 4 does, with a channel of its own
and its first thread stopped, while the old image runs on. Once it has
taken the old image's `{exec_commit}`, the handler stops the old image
with `erx_program:stop(Port, image, Status)`, and the old image's exit
record ends nothing: it is the **switch**, at which the driver hands the
handler the signal reports among the frames the old image had not read
to their end, since it keeps each frame it writes until the program's
read position passes the frame's end; deletes the old channel's objects;
makes the next image the one the port serves; and gives it a fresh data
area. The handler installs into it, with `install/2`, the code object and
fresh copies of the kept pipe ends, and writes with `send/2` its startup
message, then the signal reports handed back, then those it still owed
the old image (P13); the driver then starts the first thread. So the
port, its owner, the anchor, the budget, the group
and the program's children are unchanged
([design-programs.md](design-programs.md#exec)).

**Ending.** The gate worker deposits each exit or fault record of the
program's spaces, each under the label the port gave that space,
with the port, and triggers the port's object; the input task reads it.
A fault record of one of the image's threads ends the program: the
driver stops the anchor with `ERX_EXIT_SIGNAL` plus the signal the ABI
file's fault table gives the fault's kind, and keeps the record for the
shell. The image's exit record, unless it is an exec's switch, reaches
the port's owner, the process that opened it,
as `{Port, {exit_status, N}}`, as the program's frames and the room notice
do, with `N` the status the image
stopped with: a halt's status, or `ERX_EXIT_SIGNAL` plus a signal for a
signal's default action and for a fault, as `erx_prog:status/1` reads it
([design-programs.md](design-programs.md#a-programs-end)). The handler
then stops the anchor with the same status, which ends the program's
children and their trees. When the anchor's exit record arrives, which
the kernel posts only after every space below it has ended, the handler
has the driver destroy the anchor, which deletes the tree whatever
capabilities its spaces hold to each other, and close the session's
capabilities to the image, the budget and the group, and close the port, which releases the channel, the data area
and the program's memory to the session's budget. Closing the port from
the Erlang side, by `port_close/1` or the owner's exit, stops the anchor
with `ERX_EXIT_SIGNAL` plus `SIGKILL`, and the command server reaps the
records that follow
([design-programs.md](design-programs.md#failure-handling-diagnostics-and-debuggability)).
`{exit_status, N}` is the one message a program's end produces; links and
monitors on the port behave as on any port.

**A native shim**, any native driver code other than the device NIF, a
row of the driver table
([design-system.md](design-system.md#the-driver-table)), is the same
port with device capabilities: a driver domain starts it as a sub-space
port, installs into the sub-space the device's register windows, IRQ
objects and DMA window or contiguous memory that the domain holds, and
speaks to it over the channel in buffer ids, offsets and lengths, never
in pids ([The device NIF](#the-device-nif)). For a confined device its
bugs reach its own sub-space and the device, never the Erlang heap; for an
unconfined device the shim, like the device and the domain that holds it,
is in the trusted base, since the device's DMA reaches all memory.

**Command domains.** An Erlang command a program starts still needs an
ERTS domain, which the system domain creates and introduces to the
session; the command runtime is the interpreter image in program mode
([Native programs](#native-programs)).

### Unguessable references

Every reference, ordinary and alias alike, has four 32-bit identity words:
all 128 bits of `AES-128(domain_key, source_ordinal || counter)`. The
source ordinal is 32 bits and its counter 96 bits; all fields use the
byte order generated from the ABI. Each reference-producing thread gets a
source ordinal that the runtime never reuses, and one counter shared by
every kind of reference it creates. Allocating another source or
advancing a counter past its range fails before any value repeats:
`erx_ref_source_open` and `erx_ref_make` return `ERX_ELIMIT`. ERTS opens one source per scheduler thread, and
one shared by its other threads, at start, and refuses to start without
them; it stops rather than reuse a counter value. A counter's 2^96
values outlast any runtime (at 10^9 references a second, over 10^12
years), and none of ERTS's many reference makers has a failure path,
so a `system_limit` error would be a path no caller could take. Each
scheduler finds its source by its thread number at each use. Thus
reference creation needs no shared counter on its hot path.
The runtime draws a fresh 128-bit key from `erx_entropy_read` at start
and refuses to start if it cannot obtain it; the key is used only for
references.

**Identity.** AES is a permutation on 128-bit blocks, so distinct inputs
have distinct outputs within a domain, and the domain id as creation
distinguishes domains
([design-domains.md](design-domains.md#domain-ids-pids-and-references)).
These are structural uniqueness properties; they do not depend on the
probability that two fresh keys differ. This uniqueness is scoped to one
boot; persistent protocols do not treat a saved reference as authority
after a reboot.

**Representation and aliases.** OTP 29.1.2's
[external term format](https://www.erlang.org/doc/apps/erts/erl_ext_dist.html#newer_reference_ext)
allows up to five uninterpreted ID words in `NEWER_REFERENCE_EXT`; erXos
uses four. ERTS's local reference representation, constructors,
comparison, hashing, text and external encoding preserve all four words
(edit 17). Each local kind, an ordinary reference, an alias and a resource
reference, has a size of its own, so a reference's header alone tells them
apart. An alias's owner pid and a resource's native pointer are local
metadata beside the four words: they are never encoded, compared, hashed or
printed, so an alias and an ordinary reference of the same identity are
equal, and every reference of an erXos domain is printed
`#Ref<D.a.b.c.d>`. Nothing a decoder reads is a pointer or a kind: a
reference of this domain's node decodes only with exactly four words, since
no runtime of the domain makes any other, a reference received over a
connection is plain data, the decoder never promotes a matching identity
through the magic-resource table, and native resource APIs require locally
created resource metadata. Promotion is a decision of the decoder's
caller, not of the words: a decoder over a connection never promotes,
and a local decode, `binary_to_term/1` with no connection, promotes a
matching identity to the live table or resource, as stock ERTS does, so
`binary_to_term(term_to_binary(Tid))` names the table. A peer that
echoes such an identity inside a binary therefore reaches the table
only if local code decodes that binary itself, a residual recorded in
`TODO.md`.

ERTS routes a timer's cancel and read to the scheduler that made its
reference. The runtime finds that scheduler by deciphering the four words:
a thread's source ordinal is its ERTS thread number, and the inverse
permutation is accepted only when it gives an ordinal the runtime handed
out and a counter value below the last, which no reference takes. A
guessed reference deciphers to nothing, or to a source with no timer of
that identity, since the lookup that follows compares all four words.

An alias send, and the decoder, resolve the exact identity in the
runtime's **alias registry**, a hash table from the four words to the owner
pid and the holders of the alias as a name of the export table (edit 14);
inactive or unknown identities name no alias. An entry exists exactly while
an origin monitor keyed by the alias, with an alias state set, is in a
monitor tree: its owner's, or the tree the exit path moves it to while
its owner ends. The tree's own insert adds it, the tree's delete and
its foreach-delete walks, the exit path's among them, remove it, and
`unalias/1`, which clears the state in place, removes it. No other code adds
one, so a reference made without a monitor, as by a monitor of the process
itself or a spawn that fails, leaves nothing behind, and a peer, which
reaches no monitor tree, adds nothing. The registry therefore holds no more
than the domain's own live aliases, each counted in its owner's monitor
memory, as a stock alias's monitor is. It has no count cap of its own: a
cap would let one local process, by holding aliases, make every other
process's `gen_server:call` fail, while the domain's own memory budget
already bounds what its processes hold. The export table is another
matter: an alias handed out to a peer takes one of its entries, and pids
and aliases share its `exports` bound (16,384 by default,
[design-domains.md](design-domains.md#exports)), under the rule pids
follow: an alias handed out past that bound gives the peer no entry, the
failure is counted, and the send goes, so the peer's reply to the alias
reaches no one and a `gen_server:call` to another domain times out. A
failed write leaves nothing behind: the alias's registry entry is the
alias's own, made with its monitor and not by the hand-out, and no holder
is written. An ordinary reference used as a
request tag needs no registration. Deactivation follows the alias's OTP
mode, with ordinary aliases remaining active across repeated sends. A
reference of another machine's node, which only an exposed domain receives,
keeps the words it arrived with, as stock ERTS decodes it.


**Guessing and replay.** Uniqueness is exact; secrecy is computational.
For one domain's ideal 128-bit permutation, after observing `q` outputs,
`g` guesses against `L` distinct, unexposed live identities succeed with
probability at most `g * L / (2^128 - q)`, capped at one, plus the
advantage of distinguishing AES-128 from that permutation. For example,
`q <= 2^32`, `g <= 2^32` and `L <= 2^20` give an ideal-permutation term
below `2^-75`. These are illustrative exposure bounds, not a limit the
runtime enforces or a proof of AES security. A disclosed reference can be
replayed; call state and OTP alias deactivation decide whether a reply is
still accepted. A reference's occurrence in a payload grants no messaging
authority; a process's own alias, encoded for a peer, exports it with
`send`, as a pid is ([Connections in ERTS](#connections-in-erts)).

**Primitive.** `erx_ref_permute` is a small standalone AES-128 block
primitive conforming to [FIPS
197](https://doi.org/10.6028/NIST.FIPS.197-upd1), with a constant-time
portable C implementation and a matching hardware path where available.
The portable implementation is the reviewed, dependency-free MIT
[`ctaes`](https://github.com/bitcoin-core/ctaes) module, in the tree as
erXos's code at a pinned commit (`ctaes/ORIGIN.md`); FIPS 197's known
answers and agreement with OpenSSL test it, and the hardware path must
agree with it. It links no OpenSSL into the
system domain and defines no custom cipher. Its complete output is used,
without truncation. `tools/erx bench erts-local` measures the portable and
hardware paths against stock `make_ref/0`; on a CPU without the AES
instructions the portable path is on the hottest local path, and the
local-operation target is checked on it separately
([Performance](#performance), [Risks and open
questions](#risks-and-open-questions)).

### Threads and synchronisation

ERTS's ethread library keeps its pthread backend, over the C library's
pthreads: natively musl's, which erXos reshapes to run on `liberx`, and
in [hosted mode](#hosted-mode) libSystem's.

* `pthread_create` creates a worker. Natively it uses `erx_thread_create`,
  whose initial registers it writes into the caller's UTCB, in the
  domain's group, a stack from committed private memory with a reserved
  guard page below it, and the thread pointer set to musl's thread
  descriptor.
* `erx_pthread_create_executor` creates an executor, below.
* musl's futex calls (`__wait`, `__wake` and its `futex` system calls)
  are `liberx`'s umtx calls, so ethread's mutexes and condition variables
  wait on words in private memory, which executors may do. Where an
  interface beyond waiting and waking is needed, it follows FreeBSD's
  `_umtx_op` rather than Linux's futex extensions
  ([design-kernel.md](design-kernel.md#umtx)).
* **ethread's events are the futex variant in every build** (edit 31),
  with `ETHR_FUTEX__` over `erx_umtx_wait` and `erx_umtx_wake`. The events' word
  protocol stays stock's, and the macro keeps its answer, 0 or a positive errno
  (`ethr_event_set__` and `wait__`). A wake answers 0 for any
  count, since `erx_umtx_wake` returns how many it woke. A wait with no timeout
  has the deadline `ERX_WAIT_FOREVER`; a relative one has `erx_clock_ns()` plus
  the timeout, and a sum that overflows is `ERX_WAIT_FOREVER`. `ERX_OK`, which includes a
  word that already differs, is 0; `ERX_ETIMEDOUT` is `ETIMEDOUT`; `ERX_EINTR` is
  `EINTR`; any other status, a wake's negative result included, is `EINVAL`,
  which stock's fatal branch ends. Left to itself, configure
  finds no `linux/futex.h` on either C library, and `ethr_event.c` then falls
  to its other form, which keeps a pipe in each event for timed waits
  (`setup_nonblocking_pipe`, `select`, `read`, `write`). Over umtx there is
  one form, which runs under `lldb` and the sanitizers as it runs natively.
* Thread exit is `erx_thread_exit`; joining is a umtx wait on the thread's
  descriptor.

**Making an executor.** A thread's class is fixed when it is created, on
every backend, and invariant R3 rests on that. ERTS's threads are pthreads,
so what it needs is `pthread_create` for an executor:

```c
int erx_pthread_create_executor(pthread_t *thread, const pthread_attr_t *attr,
    void *(*start)(void *), void *arg);
```

The arguments, the result and the thread are `pthread_create`'s, and the new
thread is an executor from its first instruction, which reads its slot with
`erx_executor_slot`. The call is declared in `liberx/pthread_executor.h`, apart
from `liberx/backend/api.h` because the root's freestanding code includes that
header with no `pthread.h` to include. Its body is the one place the backends
differ:

* **Natively** it lives in musl's tree (`src/thread/erxos/`): it copies the
  attribute, sets a field only it writes and calls `__pthread_create`, which
  passes `ERX_CLONE_EXECUTOR` in `__clone`'s flags, and `__clone` passes
  `ERX_THREAD_CLASS_EXECUTOR` to `erx_thread_create`. erXos's kernel changes none
  of it.
* **Hosted** it lives in `liberx/backend/hosted/thread.c`. libSystem's
  attribute has no room for a class, so a start wrapper does the work: the
  caller claims a thread record and a slot, and the new thread sets
  `thread_self` to the record, pushes a cleanup handler and calls `start`.
  The handler gives back the slot and the record whether the thread returns
  or calls `pthread_exit`, and `erx_thread_exit` on such a thread is
  `pthread_exit`.

`ethr_thr_opts` gains `executor` (edit 29), `ethr_thr_create` alone calls the
function, and `erts_start_schedulers` alone sets the option, for normal and
dirty CPU schedulers (edit 5). Both rules are build checks. A slot is claimed by the
creating thread, so no free slot is that call's `EAGAIN`, never a surprise in
the new thread. `+S` and `+SDcpu` are at most half of `group_executors_max` each, so both fit a group's slots,
so a run of ERTS meets `EAGAIN` only when another caller has spent slots;
`ethr_thr_create` returns it and ERTS's start ends with its own diagnostic,
`Failed to create scheduler thread` (`erts_start_schedulers`). A call
that turns the running thread into an executor would be simpler hosted, but
it needs a kernel call that exists for no other reason, and it would make class
a state that changes.

No thread of a runtime serves another domain's page faults: a fault on
memory a runtime mapped resolves from the memory object or ends the
faulting thread, and a session serves its programs' shared mappings of
files from objects of its own
([design-files.md](design-files.md#shared-mappings)).

### Memory

ERTS's allocators keep their algorithms inside carriers. `erl_mmap` keeps
its reserve-and-commit structure with its four primitives as kernel calls:
reserving address space is `erx_vm_reserve`, committing is `erx_vm_commit`
(restarted until done), decommitting is `erx_vm_decommit`, releasing is
`erx_vm_release`. Every page is charged to the domain's budget, whose cap
equals its guarantee, so a commit fails only at the domain's own size,
never because another domain or a program took memory first
([design-kernel.md](design-kernel.md#budgets)); a commit the
budget cannot cover fails, and ERTS reports an allocation failure in the
usual way, which ends only that domain. The literal range is one
reservation made at start-up, which costs its record and nothing more
until it is committed. musl's `malloc` draws pages through the same
calls from one reserved range. A runtime that wants warning before a
commit is refused arms `erx_budget_watch` on its budget with a software
IRQ object bound to its group, and trims its carriers at the notice.

**Carriers sized for committed memory.** A host commits a carrier's
pages as they are first touched; erXos commits them when the carrier is
made, and charges them all to the domain's budget. ERTS's host sizes
(multiblock carriers growing up to 10 MiB, ten freed carriers cached by
`mseg_alloc`) therefore cost a domain memory it never touches. Every
runtime starts with `+MMmcs 2 +Mulmbcs 1024 +Musmbcs 128`, the last
words of the flags `erx_boot_argv_plan` writes ([Starting a
runtime](#starting-a-runtime)): the multiblock carriers of every
allocator `+Mu` reaches grow from 128 KiB to at most 1 MiB, and
`mseg_alloc` caches two freed carriers. erXos keeps a cache because a
process whose heap outgrows the single-block threshold gives back a
carrier and takes a new one at every collection: without a cache, each
carrier given back is unmapped and the next one mapped again, each a
call through `liberx`, which makes such work markedly slower. Two cached
carriers win back most of that. A domain at rest holds a few dozen pages
more with them than with none, and one that has just worked a few
hundred more until the cache ages its carriers out; ERTS's ten hold
hundreds of pages more again in a busy domain. The cache bounds how many
freed carriers each of `mseg_alloc`'s per-scheduler instances keeps, not
their size: a freed single-block carrier of several MiB stays committed
and charged to the domain's budget until the cache ages it out, so a
domain near its budget can be refused a carrier while its own freed ones
sit in a cache. That costs only the domain itself, since budgets are
walls. `+Mu` does not reach `literal_alloc` or `temp_alloc`, which keep
ERTS's sizes, the literal allocator inside its literal range; main
carriers and the single-block threshold keep ERTS's sizes too. ERTS's
super carrier (`+MMscs`) is left off: with ERTS's `+MMscrpm true` it
would commit its whole size at start-up, and with `false` it commits per
carrier as `mseg_alloc` does, so it saves no page and only caps a
domain's carrier space.

**No allocator of its own.** The system domain's system image keeps
ERTS's allocators as every image has them, with no bookkeeping of memory
per client inside the allocators. What the system domain holds
for one domain is a sum fixed when the domain is admitted, which the
domain service reserves from the system domain's budget
([design-system.md](design-system.md#resource-policy)), and each term of
it is a bound the runtime enforces:

* the **facet process's queue quota**, its grant's or the manifest's
  `system_queue`, for the frames queued on it and not yet decoded, past
  which the drain leaves the grantee's next frame for it in the
  grantee's lane, so a facet that stops reading holds its quota
  and one frame, and its grantee waits on its own full lane;
* the **facet process's `max_heap_size`**, with `include_shared_binaries`,
  which counts the binaries a request's terms refer to and the queued
  frames too, so a facet whose decoded requests outgrow it is killed and
  restarted by its supervisor instead of growing;
* the **lane** the system domain reads from the domain, sized at
  admission by the system domain's `system_lane` and charged to the
  domain's outer budget; it fills once the system domain stops taking
  frames and then holds the domain's senders back in the domain's own
  runtime;
* the **open record** it is reading from that lane, in a buffer that
  grows as the record's bytes arrive, up to the system domain's
  `max_frame`, the largest `max_request` a grant may name ([Connections
  in ERTS](#connections-in-erts)), and the funnel's scratch for judging
  it, at least 65 KiB, which grows to twice the largest record with
  `funnel_depth` stack frames and keeps that size; a scratch growth the
  system domain cannot allocate ends the connection with `no_memory`, as a record buffer does
  ([design-domains.md](design-domains.md#the-funnel));
* its **queue** to the domain, up to the manifest's `system_queue`, past
  which a message is dropped and any other signal ends the connection (edit 10);
* what it holds because of the domain's processes, their links and
  monitors with system processes and the signals queued for them, up to
  its own **`peer_held`** (edit 11);
* **lazy decode**, ERTS's own: a frame's message is decoded only when its
  receiver takes it, so an unread message costs its encoded size and no
  heap;
* **one commit funnel** for shared state: a service's shared tables and
  registries change only through their owner's commit, so no request
  writes shared state directly
  ([design-domains.md](design-domains.md#facets)).

A service runs on its own capped grant and does bounded control; work
that grows with a client's input runs in the client's domain or in the
service's domain within that grant
([design-system.md](design-system.md#resource-policy)). ERTS's
allocation-failure behaviour is the same in every domain: a budget the
domain exhausts ends the domain, and in the system domain that is a
machine reset ([Crash handling](#crash-handling)); the bound that keeps
one domain from reaching it is that sum.

### Time

The monotonic clock is the counter, converted with the time page's
multiplier and shift; system time adds the time page's wall offset. Both
are read without a kernel call. ERTS's correction machinery for imperfect
operating-system clocks is deleted, because the counter is the clock;
Erlang's semantics of monotonic time, system time and their offset stay.
ERTS's timer wheels keep their 1 ms ticks; a parking executor's deadline is
a nanosecond value.

### Files

`prim_file`'s Erlang interface and NIF stay; its platform layer, the
`efile_*` functions, is erXos's `erx_prim_file.c`. `prim_file`'s Erlang
side resolves every path through the domain's namespace with
`erx_path`, preloaded Erlang, in the calling process; a path on a file
server goes to `erx_file_remote`, preloaded with it, which speaks the
file protocol, 9P2000.L's operations carried as Erlang terms, in the calling
process over the domain's connection to the server, or by local messages
to a server in the domain itself
([design-files.md](design-files.md#erlang-clients-prim_file-and-erx_file_remote)).
It has two local providers, both read-only, and every domain runs one file
server of its own:

* **the release file system**, read-only: the files of the domain's release
  slice, listed by the boot image's index and mounted at `/`. Reading a
  whole file returns a binary over the slice's pages, without a copy;
* **EROFS images**, read-only, read from files: a package, mounted with
  the file mount of
  [design-files.md](design-files.md#building-binding-and-mounting). For a
  path on it the NIF returns `{erofs, Image, Names}`,
  and the EROFS reader, `erx_erofs`, Erlang preloaded in every runtime image,
  serves the operation in the calling process from blocks it reads from
  the image's file through the domain's grant and
  hands to the hash-checking reader, `erx_verity`, which checks them against the
  image's dm-verity tree, whose root comes from a header the system
  domain's file check authenticated, or, for the system partition, from
  the manifest the boot image holds, and returns only blocks that
  matched; the reader parses no block that `erx_verity` did not return
  ([design-storage.md](design-storage.md#invariants) E1);
* **a RAM file system** per domain at `/tmp`, an `erx_fs` server,
  `erx_ramfs`, that runs in the domain and is mounted as a grant like any
  other ([design-tmp.md](design-tmp.md)): in the domain's memory and
  charged to its budget, with a cap of its own, the spec's `tmp` (an
  eighth of `memory` by default), beyond which a write fails with
  `{error, enospc}`, so filling it, by the session's programs or
  directly, stops at the cap with nothing of the refused request done. The
  cap bounds what `/tmp` stores, not the runtime's memory: ERTS's own
  overhead for what it stores comes on top, and an allocation failure
  past the domain's budget is fatal for the domain, as any ERTS
  allocation failure is ([design-tmp.md](design-tmp.md#data-model)). A
  session's programs reach its `/tmp` through fids on the session's grant
  of it, as they reach any grant, and
  their shared mappings of its files are the session's, as of any file:
  the session keeps one memory object per file its programs map shared,
  fills it with ordinary reads and writes it back with ordinary writes
  ([design-files.md](design-files.md#shared-mappings)).

Opening, reading, positioned reads, seeking, file information, directory
listing and the working directory work on all three; writing, renaming,
deleting and creating directories work on the RAM file system and return
`{error, erofs}` on the read-only local providers; anything else returns
`{error, enotsup}`. Paths are UTF-8 with POSIX syntax, at most 4,096 bytes,
resolved one name at a time by the machine of
[design-files.md](design-files.md#resolving-a-path), with `.` and `..` taken
physically, so `f/.` answers `enotdir` and `missing/../x` `enoent`, as stock's
`stat` does. A name over the limit is refused
before any walk, so `missing/` and a 256-byte name is `enametoolong` where stock
answers `enoent`, and macOS's own limit of 1,024 bytes on a path does not apply.
`erl_prim_loader` reads code through `prim_file` unchanged. Persistent
storage is a file server, mounted in the namespace through the domain's
facet ([design-storage.md](design-storage.md)).

**The release file system is a view of a sorted list of paths.** A release is
the archive's entries whose paths start with its prefix, `system/` for the
system release and `domains/erxos/` for the domain release; the index is sorted, so
they form one run, and a file's path in the namespace is its entry's path
without that prefix. An entry is a file or an empty directory, which a release
holds at each mount point of [A facet's mount](design-files.md#building-binding-and-mounting),
`data`, so a domain with nothing mounted there finds an empty directory. The packer
and `erx_pack_open` both refuse an entry that is a prefix of another path, so a
directory with anything in it needs no record of its own: `d` is a directory
exactly when it is an empty directory's entry or some path starts `d/`, and `/`
always is. The provider's core
is pure and builds for the host: given the names an `erx_path` action holds, a
binary search answers file, directory, not found, or a file used as a directory,
and listing a directory walks its range and yields each next name once. An empty
directory exists only as its own entry, and nothing can disagree with the index.

| `prim_file` call | Result |
| --- | --- |
| `read_file`, `open` for reading, `read`, `pread`, `position` | a file's bytes, from `release_addr` plus the entry's offset; a file's position is its handle's, under `prim_file`'s own per-file state; opening a directory is `eisdir`, and opening a file with `directory` `enotdir` |
| `open` of a directory with `[read, directory]` | a handle whose `read_handle_info` answers the directory's information and whose reads answer `eisdir`, as a read of a directory descriptor does on stock |
| `list_dir` | the next names, without `.` and `..` |
| `close` | `ok`: it ends the handle and releases its NIF resource, as stock's `efile_close` does (`unix_prim_file.c:257`); `read_file` closes through it too (`prim_file_nif.c:1380`) |
| `read_file_info`, `read_link_info`, `read_handle_info` | the same for all three: `read_handle_info`, which `read_file` asks first, answers for the handle's entry; `regular` mode `0444` or `directory` mode `0555`, carrying the type's bits as stock's `st_mode` does, `read` access, size, 0 for a directory, one link, owner, group and times 0, since an archive records none and a build is reproducible |
| `read_link` | `einval`, as stock for a path that is not a link: the provider has no links |
| `get_cwd`, `set_cwd` | starts at `/`; set takes a directory that exists, stored as design-files.md's working directory is |
| `open` in any write mode | in the order of `open(2)` with `O_CREAT`: `enoent` or `enotdir` on the way to the last name, `eexist` for an exclusive open of a name that exists, `eisdir` for a directory, and `erofs` for a file or a missing name whose directory exists |
| `make_dir`, `delete`, `del_dir`, `rename`, `make_link`, `make_symlink`, `write_file_info` | `erofs` |
| `advise` | `ok` once `prim_file_nif.c` has checked its arguments, as stock's `efile_advise` answers without `posix_fadvise` |
| `efile_from_fd`, `efile_dup_handle`, `allocate`, `altname` and anything else | `enotsup` |
| a path over the limits, or not UTF-8 | as [design-files.md](design-files.md#resolving-a-path) says: `enametoolong`, `einval` |
| a missing name; a file used as a directory | `enoent`; `enotdir` |
| `read_file` or `open` of a file whose bytes fail their hash | `eio`, with the check's name on standard error; `read_file_info` still answers, from the index, which has its own hash |

Those are the calls of `erl_prim_loader` (`read_file`, `list_dir`,
`read_file_info`, `read_link_info`, `get_cwd`, `read_link`) and more; its
archive branches run only for a path inside a `.ez` file, and stay dormant.
`efile_data_t` here holds an entry and a position, and no file descriptor exists
anywhere in the layer. The table of names is built once when the `prim_file` NIF
loads, by `erx_release_fs_build` from `erx_release_entry(index, &entry)`, which
alone reads the names, and is immutable afterwards, so readers take no lock.
The build is one pass: for a release of N entries it makes N + 1 calls of
`erx_release_entry`, the last the `ERX_ERANGE` that ends the table, and copies
each path once into an array that doubles as it fills. In a task each call is
one request to the root per `utcb_bytes_max` bytes of the path, so a start costs
at least N + 1 round trips; the least the table needs is one transfer of the
release's names, or a mapping of them. Any other refusal of an entry is no end
of the table: it, and a table that cannot be allocated, end the start with a
diagnostic. The first open of each file passes
`erx_release_check(index, &reason)`, which runs `erx_pack_file_check` over it; a
flag per file beside the table, guarding no data, spares later opens the hash,
and two opens that race hash twice.

Two seams keep the rest of the system out of this. New kinds of file are new
rows of the namespace, and every path already passes `erx_path`: a
domain's namespace may have the single row `/`, and an EROFS image or a
file server, `/tmp`'s among them, add rows without moving a caller of `prim_file`. How the index is
read is `erx_release_entry`, a `liberx` call: over `erx_pack_entry_at` and
`erx_pack_path_at` on Phase 1's backends, hosted included
([design-fiasco.md](design-fiasco.md#boot-information)), and over
`erx_object_info(release, ERX_INFO_IMAGE_ENTRY, ...)` on erXos's kernel, which
keeps the index unmapped ([design-kernel.md](design-kernel.md#the-boot-image)).
There the kernel's first use of a file holds the hash's verdict, and
`erx_release_check` answers from it.
Whether a read copies or returns a binary over the pages is the provider's own
affair, and no caller can tell.

### The console and standard I/O

The machine's console is a device like any other, and its UART belongs
to the system domain in every manifest: the console's driver, an Erlang
process over the device NIF in the system domain, reads and writes the
UART ([design-system.md](design-system.md#drivers)), and the kernel keeps
only its early console for its own log. A session's standard I/O goes
through Erlang's I/O protocol to its group, in its own domain, and from
there to its tty ([design-live.md](design-live.md#the-tty)), whose bytes
reach its master: the console line, the UART or the host link, at which
that tty is connected, if any, or a terminal on a display
([design-display.md](design-display.md#the-terminal)). `standard_error` writes
with `erlang:display_string/2` (edit 39).

**The console service is a program with its own line editor on a raw terminal,
as on UNIX.** The device carries bytes; `edlin` and `group`, stock OTP in user
mode, edit the line and keep its history. `erx_console`, in the system domain,
sits between them and the console's driver, exchanging ordinary messages with no
connection: input bytes go to the group as `{self(), {data, Chars}}`, and each
request from the group goes through `prim_tty:handle_request/2` to become bytes
for the driver. A session in another domain does the same beside its own
tty ([design-live.md](design-live.md#the-tty)). `-user erx_console`
([Configuration](#configuration)) makes `user_sup` start `erx_console_sup`, which
starts the console (`erx_console:start_link/0`) and starts it again whenever it
ends. The console starts the driver and two groups, as `user_drv` does: the shell's,
which runs the command shell (`{erx_shell, console, []}`) and gets the input, and
a group with no shell registered as `user`, since `shell:prompt_width/1` calls
`io:getopts(user)` from inside the shell's group and a group cannot answer itself.
The command shell is the console's first shell, as a UNIX console's login shell is.
When it ends, by `exit` or a crash, while input may still come, the console
starts a fresh one, as getty starts another login; once the input has ended, its
end ends the runtime, with status 0 if it ended normally and 1 if not, as stock's
shell halts at the end of its input. With `-noshell` or `-noinput` there is no shell.

The first shell needs no more than this. Its `erx_console`, group and terminal-less
`prim_tty` over a raw-byte driver are the system shell's permanent path, not a
stand-in: the system shell's tty stays raw with every flag clear, so nothing lies
between `prim_tty` and the driver ([design-live.md](design-live.md#the-tty)).
Input bytes reach the group unchanged, and `prim_tty`'s bytes the driver unchanged.

**A shell started from a shell takes the console on a group of its own.** In Phase 1
the command shell runs in the system domain on its console
([design-shell.md](design-shell.md)): its `erl` command runs the Erlang shell, and
`erx_shell:start()`, typed at that Erlang shell, starts another command shell.
Each calls `erx_console:run_shell/1`, which starts a group for the shell, as `user_drv`'s
`s` and `c` start a shell and connect to it, and gives that group the input; when
its shell ends, the input goes back to the group below and the caller gets its
answer; such shells may end in any order, and once the input has ended each group
that gets the input is told so. `q()` typed at an Erlang shell started this way ends
that shell, not the runtime, a documented difference from stock OTP. As `user_drv` shows only its current group, the
groups below are not shown: their output is acknowledged and dropped, and their
questions answered; `user`, which carries the logger's output, is always shown.
`Ctrl-C` interrupts the command shell, which ends its running line and reads on. A line's output is bytes: it reaches the driver through
`erx_console:write/1`, past `prim_tty`, and through the console's own tty, whose
`OPOST` and `ONLCR` send each newline as CR-LF on a person's terminal, as a cooked
tty sends it, and leave every other byte, and a pipe's every byte, unchanged. A
session's console hands a command's bytes to its terminal relay instead, as a
program's write ([design-shell.md](design-shell.md#the-terminal-relays-protocol)).

`prim_tty` stays because the group's requests (insert, move, delete, redraw) carry
edit state across wrapped lines, so a console without it would be a larger
renderer of its own, while a cooked line discipline and `-oldshell` give no arrow
keys or history, which the first shell's demo needs. Its state comes from
`init_ssh/3`, which needs neither a terminal descriptor nor terminfo. This path
calls two helpers of the removed NIF, `isprint/1` for each ASCII character
(`prim_tty.erl:1280`) and `wcwidth/1` for each column count, a prompt's included
(`:1139`). Edit 38 makes both pure: `wcwidth/1` returns the width from
`erx_width`, a generated module of the `erx` application, so a combining
mark counts as no column and a wide character as two, as the terminal
emulator `erx_vt` and musl's `wcwidth` count them.

**A runtime's own output is raw, and has two paths, by whether the caller can
wait.** Nothing in ERTS or `sys/erxos` escapes or filters what a process writes.

**A process waits on its tty's owner.** `erlang:display_string/2`,
`erlang:display/1` and `standard_error` run in a process, which can wait without
holding an executor. While another process holds the registered name
`erx_tty_owner`, the two functions trap (edit 35) to `erx_output:write/2`, in
`kernel`, which monitors the owner, sends it `{tty_write, From, Ref, Bytes}` and
waits in `receive` for the answer, the shape of `standard_error`'s `put_chars`
over `prim_tty:write/3` (`standard_error.erl:200`, `prim_tty.erl:544`). The
owner holds no other registered name, since a process can hold only one
(`register.c:216-218`), and its other callers reach it by this name or by its
pid. The owner depends on the domain:

| The domain | `erx_tty_owner` | What it does with the bytes |
| --- | --- | --- |
| a session's | the terminal relay of the domain's line, the session's console tty; the relays of its other ttys hold no name | writes them to the session's tty, as any writer does, and answers when they are all in the tty ([design-live.md](design-live.md#the-tty)) |
| the system domain | `erx_console` | writes them to the UART's driver unchanged, as UNIX writes to `/dev/console`, and answers when the driver has written them, so a service never waits on a shell's or a session's tty, nor on any other console line ([design-live.md](design-live.md#the-console)) |
| any other, which has no terminal | the logger proxy | sends them as log records through its log facet, under its name, which the log service escapes ([design-log.md](design-log.md#writing)), and answers at once: a UNIX daemon's rule, that with no terminal its output goes to a log under its name |

**C output never waits.** `erts_printf` and stdio to descriptors 1 and 2 have no
process to yield and no way to wait on what their own executor must run, and the
same goes for a process with no owner to write to: before one starts, the owner
itself, and a caller whose owner has gone. All of them use
`erx_output_write(fd, bytes, length)`, whose meaning differs by build:

* Hosted, it is `write` on the process's own descriptor, whose reader is outside
  the runtime.
* In Phase 1 natively, in every domain's runtime, the system domain's root
  included, it has the form it has on erXos's kernel, below: each thread gathers a
  line (`liberx/backend/core/line_gather.c`) and logs it with `erx_debug_log`, so a
  line reaches the console whole, as a record of the domain's space, through the
  console's one sink ([design-fiasco.md](design-fiasco.md#the-console)).
* On erXos's kernel, it gathers a line in a buffer of the calling thread, as long
  as a debug log record, and calls `erx_debug_log` at each newline or when the
  buffer fills. That is the kernel's own labelled, escaped and rate-limited log,
  which drops and counts past its rate and never waits.

It always answers `length` natively, so it never reports a blocked write, and what
calls it has no retry to spin in. `erl_printf.c`'s two loops, which retry
immediately on `EAGAIN` (`erl_printf.c:95-96`, `:110-112`), and the loop in
`display_string/2` finish on their first pass. musl's `__stdio_write`, which repeats
on a short count and on a negative one sets `F_ERR` and discards its buffer
(`musl/src/stdio/__stdio_write.c`), reaches the same path through the seam's
`writev` and sees every byte taken, so `ferror(stderr)` stays clear. No executor
can spin on its own drain, because there is no drain.

What takes the kernel's log this way is ERTS's own diagnostic text, shown under the
name of the space that wrote it, and so attributed text, which is escaped as all
such text is ([design-live.md](design-live.md#attributed-text)); no process's
output takes it while an owner lives. The same log serves `liberx`'s lines and the
crash path.

**A normal halt leaves no accepted byte behind.** A tty in the same domain as its
writer stops with it, and it can hold bytes it has answered for. So `erlang:halt/2`
with `{flush, true}`, stock's default, traps while another process holds
`erx_tty_owner` (edit 42) to `erx_output:halt/2`, which sends the owner
`{tty_drain, From, Ref}` and waits up to `flush_timeout`, or 5 s where that is
`infinity`. The owner answers once the master has answered every byte it holds, or
at once when the tty is stopped, since nothing would take them and a hang-up on UNIX
discards them too; `erx_console` and the logger proxy hold nothing they have
answered for. It then gives up the name, so the second call of `erlang:halt/2` goes
straight on. `erlang:halt/1` with a string is the crash path, which stays bounded and
waits for no process ([Crash handling](#crash-handling)). A runtime with no owner has
nothing to drain: its bytes are with the kernel, the host or the UART already.

**`erx_stdio`, hosted mode's console driver.** `erx_console` is one program in
every build, and the driver is the one process that differs, since a hosted
process has no UART to map (`erx_mem_create_physical` and `ERX_IRQ_LINE` are
refused there). A driver is a module with `start_link(Console) -> {ok, Pid, Terminal}`,
where `Terminal` says whether a person's terminal is on the line, which it always
is for a UART. With none, as `user_drv` does, the shell's group is `dumb` and
`prim_tty`'s output raw, so a pipe gets bytes with no editing or echo. Both drivers
speak these messages:

| Message | Direction | Meaning |
| --- | --- | --- |
| `{erx_console_output, From, Bytes}` | to the driver | write these bytes, whole and in order; `From` is opaque to the driver |
| `{erx_console_written, From}` | to `erx_console` | those bytes are written or the line is gone; every output message gets this answer |
| `erx_console_taken` | to the driver | `erx_console` has taken the last input message: at once on a person's terminal, and on a pipe once its tty has room for another drain; a driver sends its next input message only after it, a UART's driver draining meanwhile into a store of one drain and reading no more than it holds, the rest waiting in the FIFO ([design-live.md](design-live.md#lost-input)) |
| `{erx_console_input, Bytes}` | to `erx_console` | bytes as read, in order, cut anywhere |
| `{erx_console_size, Rows, Columns}` | to `erx_console` | the line's size is known or has changed, rows first as in `struct winsize`; `erx_console` ignores a side outside 1 to 65,535 (`console_side_max`) |
| `erx_console_eof` | to `erx_console` | input has ended, after every byte read before it |
| `erx_console_lost` | to `erx_console` | input was lost here, after the bytes read before the loss and before those read after it; only a console UART's driver sends it ([design-live.md](design-live.md#lost-input)) |

They send input as it arrives, one message outstanding at a time
([design-live.md](design-live.md#lost-input)), and `erx_console` takes it into
a tty of its own, for its input and a command's output, with a terminal's settings or a pipe's as
`Terminal` says, which its groups read on demand as a session's console reads
its relay, so what waits for a group is bounded by that tty. A session's terminal
relay is the line driver of a console of the session role for output and
size alone: that console reads its input from the tty through an open of
the relay, as every reader of the tty does, one byte at a time and only
for its current group's outstanding ask (edit 72), each read's answer
taken as a message in order with the relay's events, and it answers the
ask with the characters the bytes read complete, holding the bytes of a
character not yet complete for the group they were read for, so the
relay sends it no `erx_console_input`. The relay sends it
`erx_console_eof` once, at the line's hangup, whether or not an ask is
outstanding, and the console ends every shell on the line at it. It names its current group
to the relay at its start and at each change, with `{console_group,
Group}`, so that the relay's events name the group they were made for.
The system console answers its groups' asks from its own tty in the same way
([design-shell.md](design-shell.md#the-terminal-relays-protocol)).

`-user erx_console` holds against `-noshell` and `-noinput`, which `erx_console`
reads: it starts no shell's group and gives `user` the input. A console whose driver
or shell's group ends prints why and halts with status 1, since nothing would read
the terminal again.

`erx_console` answers a `put_chars_sync` only on `erx_console_written`, so
`io:format` returns when its bytes are out, as `write` on a UNIX terminal does.
It assumes 80 by 24 until a driver reports a size, and a UART driver reports none.
`-erx_record console PERIPHERAL`, an ordinary argument of the boot information page,
names the console's peripheral, and `erx_console` starts that peripheral's driver: the
root writes the console UART's record from the device entry `machine.console` names, and
the hosted entry writes `-erx_record console stdio`, which names `erx_stdio`
([design-fiasco.md](design-fiasco.md#the-console)). The console refuses a peripheral it
has no driver for, and the boot fails with the reason, so no record word becomes an atom.

**Which input bytes mean something.** On a person's terminal `erx_console` takes
one byte out of the stream: a typed `Ctrl-G` opens the console's menu, where `erx_console_keys` tells
a typed `Ctrl-G` from the BEL that ends a terminal's string reply
([design-live.md](design-live.md#the-console)). The rest goes into the tty that
holds the input of the system console's groups ([design-live.md](design-live.md#lost-input)),
whose `ISIG`, on a person's terminal, makes `Ctrl-C` an `interrupt` and `Ctrl-Z` a `suspend` of the current
group and `Ctrl-\` a `quit` that does nothing at the prompt, as for a session's
console below; on a pipe there is no menu and every byte, BEL included, is data; the groups' asks are answered with UTF-8, with a character cut
across two reads held until its end arrives and a byte that belongs to no
character read as latin-1, as `prim_tty`'s reader does. A console of the session
role takes no byte out, since the master keeps `Ctrl-G`: its tty's `ISIG`
makes `Ctrl-C` and `Ctrl-Z` the line discipline's signals, which the relay
sends it as `{erx_tty_event, Group, interrupt}` and `{erx_tty_event,
Group, suspend}`, `Group` being the group it had named when the key was
typed. It acts on those as the system console acts on its own tty's, but for
`Group` rather than its current group, and drops one whose group has ended. The bytes
of a cut character it holds belong to the group they were read for,
across that group's asks; every signal for that group drops them,
since the signal flushed the input typed with them, and so do the
group's end of file and its end; it has no menu ([design-shell.md](design-shell.md#the-terminal-relays-protocol)).

`erx_stdio` is an Erlang process of `erx` over `erx_stdio_nif`. A worker
thread of the NIF, blocked in `poll`, reads standard input into a buffer and
triggers a software IRQ object bound to the group, whose label the event table
registers to `erx_stdio`, so input travels the same path as a device's interrupt
and every executor can park while the terminal is idle. A terminal on standard
input is raw from the driver's start until the runtime's exit path, whose
`sys_tty_reset` restores it; a fatal signal does not take that path. `SIGWINCH` writes
to a pipe the same thread polls, and the size travels in the same event.
Output is `write` on standard output from a dirty I/O NIF.
End of file is an input event in order: `erx_stdio` sends
`erx_console_eof` after every byte read before it, and `erx_console` hands the
group `{self(), eof}`, the stock message. `group` holds a driver's messages until a
reader asks (`group.erl:253`), so the shell evaluates each command ahead of the
end, then reads `eof` and halts with status 0, its own stock branch
(`shell.erl:384-392`). The shell's last line before `halt()` is a synchronous
write, so all earlier output is out when it halts. The UART driver never sends
the message. A read error prints its reason
on standard error and is `halt(1)`. `erx_stdio_nif.c` is the one source in
the runtime that touches a host file descriptor. Only the hosted image's static
NIF list names it, and natively the module is present and never started. It
stays as long as hosted mode does: it is hosted mode's device, not a step toward
the UART driver, which is a process over [the device NIF](#the-device-nif).

**Pipes in a runtime.** A session's domain is the home of its pipes: its
pipe server, a process of the session, creates and keeps every
pipe's rings and pages, makes every end and every doorbell, and installs
the ends into its programs' sub-spaces through the program driver
([design-pipes.md](design-pipes.md#making-a-pipe)). The session's own
processes hold ends too: the near ends of its programs' standard streams,
which its terminal relay reads and writes, and the ends of Erlang commands
that meet programs in a pipeline
([design-shell.md](design-shell.md#pipelines)). The pipe NIF reads and
writes their rings exactly as `liberx` does but never waits, so executors
may call it: where a program's call would wait, for data or room, it
publishes the same position and returns `would_block`, and the process
waits for a message. Each end's doorbell is bound to the domain's group
with a label the event table registers to the end's process, so a ring
wakes exactly the process that waits on it, with no scan of the others
([design-pipes.md](design-pipes.md#waiting-and-doorbells)). An end is a
NIF resource owned by one process, the command or relay that uses it,
which the resource monitors: the pipe server learns at once when that
process exits, not when a collection happens to free the resource, and
the pipe's other ends see the end of the stream as soon as the command
ends.

### NIFs and blocking

A NIF or BIF that runs on a normal or dirty CPU scheduler runs on an
executor. If it makes a kernel call that would wait (an IPC call, an open
wait for IRQ objects, a umtx wait on shared memory), the call fails with
`ERX_EWOULDBLOCK`
([design-scheduler.md](design-scheduler.md#executor-class-enforcement)).
The C library's blocking functions that reach such calls return an error
with `errno` set to `EWOULDBLOCK`. ERTS's own NIFs need no change: file
operations already run on dirty I/O schedulers, and the pipe and device
NIFs and the lane driver never wait. A NIF that must block declares
itself dirty I/O, as OTP already requires for well-behaved NIFs, and runs
on a worker. A blocking NIF on a normal scheduler, which on a host stalls
the scheduler silently, fails loudly on erXos; this is a documented
difference, and E-S10 counts where OTP's own NIFs meet it.

A dirty call is charged its elapsed time in reductions, four a
microsecond through `erts_time2reds`, on a dirty I/O scheduler as on a
dirty CPU one (edit 68). The time runs from the moment the dirty
scheduler takes the process to the moment it hands it back, so a call
that sleeps in the kernel counts as spent, and the time the scheduler sat
idle before it does not. Stock OTP charges a dirty I/O call one
reduction, whatever it took, which would make a service's work on a
dirty I/O worker free to the facet that admits its client by measured
reductions ([design-scheduler.md](design-scheduler.md#service-work)):
the board sensors' firmware worker makes long
dirty I/O calls. The difference shows in a process's `reductions` from
`process_info/2` and in `statistics(reductions)` after a dirty I/O call;
`test/integration/runtime_dirty_io_reductions_test.rb` pins it, and the
decision is recorded in [design.md](design.md#decisions).

### The device NIF

A driver is an Erlang process under a supervisor, in a domain that holds
its device's capabilities ([design-system.md](design-system.md#drivers)).
The C under it is `erx_device`, one module that exposes `liberx`'s
DMA envelope and parses nothing a device wrote. Its register accesses are
BIFs in ERTS, because a driver makes them one at a time and a BIF costs
less than a NIF's entry and exit, and so are its FIFO runs, a block of a
data port's accesses in one call, and `erx_device:irq_ack/2`, made once per interrupt; the rest of the module
is a NIF. Its pure decisions are `erx_device_core` and, for its queues, the DMA ledger, rules and sequencer (`erx_device_ledger`, `erx_device_rules`, `erx_device_sequencer`) under each form's core (`erx_device_virtio_core` for the split ring); its effects are `erx_device.c`, in plain C, under both. A device's record reaches
the driver from the device service over the system connection: the slots
of its register windows, IRQ objects and DMA window or contiguous memory,
for each line whether another device of its unit names it too, which
makes the line shared
([design-shared-devices.md](design-shared-devices.md#lines-inside-a-domain)),
its peripheral's name in the CMSIS-SVD source, its device-tree path,
the name its driver gives it and the NIF does not read
([design-fiasco.md](design-fiasco.md#device-records)), whether it is
coherent, and which descriptor forms of the ABI file it uses
([design-device-dma.md](design-device-dma.md#device-addresses-and-reach)).
A PCIe function's record carries a register window for each placed
memory BAR, each with its BAR's hardware size, and, for an MSI-X route,
the table's BAR, offset and size and entry 0's doorbell and data where
entry 0 is its assigned message; a part of a function carries its own
entry, trigger and message instead. The NIF writes every entry of the
table, each of the function's assigned messages live and every other
entry masked, and reads the last assigned entry back
([design-pcie.md](design-pcie.md#the-choice), the assigned messages).

**What the NIF keeps.** The NIF keeps one record for each device the
domain holds, a small integer its driver names it by, for the boot, since the manifest gives each device one
holder ([design-system.md](design-system.md#devices)): its register
mappings, the binding of each of its lines, and every pool and queue
made for it. Pools and queues are state of that record, never resources
of a process: a driver process names them, and when it exits or crashes
they stay as they are, posted buffers included, so nothing the device
may still hold is given out again. Pool memory is never freed while the
device can reach it: an unconfined device's is its one contiguous
memory object, kept for the whole boot and never freed, and a confined device's is freed only
after the kernel has unbound it from the device's window.

**Windows smaller than a page.** A device's register window may be
smaller than a page and start anywhere in one, as each 0x200-byte
virtio-mmio slot of QEMU `virt` does, while the kernel maps device
memory in whole pages only. A record's mapping is therefore the pages
that hold its window, its first page through its last and nothing
beyond them (`erx_device_window_pages`, a pure function of the window's
base and size), and the register table's offsets apply from the
window's base inside that mapping. The windows of other devices that
share those pages lie inside the mapping too, but no name in any table
reaches them: every access is a register of the record's own
peripheral, at an offset below its window's size. Every device of a
shared page belongs to one domain, since devices whose registers share a
page form one unit ([design-platforms.md](design-platforms.md#invariants),
PL2), so the mapping reaches no other domain's device. Records whose
windows share a page share that page's one mapping: a record names the
run of pages its unit's windows cover around its own, as the window
object a give made for the run, which the domain library installs under
one handle, or for a physical record as the run's base and length; the
NIF maps a run at the first open of any record in it and keeps the
mapping for the boot, and each later record of the run takes its window
at its offset there. A record whose run meets a mapped run without being
it is `{error, ebusy}`: its writer and the unit disagree
([design-shared-devices.md](design-shared-devices.md#pages-inside-a-domain)).

**Registers by name.** `erx_device:read(Dev, Reg)` and
`erx_device:write(Dev, Reg, Value)`, with `erx_device:read_field/3` and
`erx_device:write_field/4` for a field of a register, all four BIFs, take a register's
name, an atom, or `{Name, Index}` for a register array, and nothing else:
the generated accessor table for the peripheral, produced from the SVD
file by the one generator that produces every register accessor, maps the
name to its window, offset, width, access and field masks, and a name the
table lacks is `badarg`. No raw address or offset exists in the interface,
so the one-source rule holds in Erlang as in C
([design.md](design.md#one-source-for-the-abi-and-the-hardware)). Each read
and write is one access of the register's declared width, 8, 16, 32 or 64
bits. A virtio device's configuration space is registers of its kind's
peripheral, each declared at its field's width and access, read and written by
name like every other register: the kind's peripheral copies the transport's
registers and adds the configuration fields its driver uses
([design-generation.md](design-generation.md#register-inputs)),
and the device kinds table names that peripheral for the kind's records, which the NIF opens as that peripheral and no other. A field
the peripheral does not declare cannot be reached, and a read-only one cannot be
written, so the input driver can write only `select` and `subsel`, each one
byte, as virtio 1.2 sections 4.2.2.2 and 5.8.5.1 require. A cluster whose base
the controller reports, as xHCI's operational, runtime and doorbell registers
are, is marked in the SVD source with the register and field its base comes
from, and a cluster of an extended capability with the capability's ID, its base
the entry of that ID on the list whose head the peripheral names; at open the
NIF reads each base and count once, follows the controller's extended-capability
list once, at most 64 entries, each forward of the last, checks that every
element of every register lies wholly inside the window at an offset aligned to
its width and that no cluster lies over another or over the registers at fixed
offsets, and refuses the record with `{error, {einval, {layout, Why, Read,
Entries}}}` otherwise, so every name then resolves to a fixed offset
([design-usb.md](design-usb.md#registers-at-offsets-the-controller-reports)).
A PCIe function's record has a window for each BAR its registers or its
MSI-X table lie in, and a cluster its record places, as virtio-pci's
structures are, binds at its region's offset in its region's window, each
register held to its region as to its window
([design-virtio-pci.md](design-virtio-pci.md#placing-the-clusters)).
`Why` names the rule that failed and the numbers it compared, `Read` maps each
register the walk read its bases and counts from to the word it read, and
`Entries` lists the extended-capability entries it followed, `{Offset, Id}` in
list order, so one failed open on a board says which value refused it. An open
fails with a reason of the same shape, the status first, wherever more than one
step could give that status: `{error, {einval, spec}}` for a record whose window
is smaller than its peripheral's, misaligned for it or not a whole run of pages,
and `{error, {Status, {map, window}}}` or `{error, {Status, {map, memory}}}` when
the kernel refuses to map the window or the DMA memory; any other step's status
is bare. A driver that matches the status alone matches `{error, {einval, _}}`.
The decision is a pure state machine in `erx_device_core`, which asks for one
read at a time and which the open runs to its end. An array whose live length
the device reports takes an index below that length, and a capability's
registers are reached only where the walk found its entry, each instance of one
that may occur more than once as `{Name, Index}` in list order;
`erx_device:elements(Dev, Name)` says how many elements of a register the record
has. A PCIe bridge's configuration window is not registers but a configuration
space of its peripheral, blocks of one function's configuration space each
([design-generation.md](design-generation.md#register-inputs)):
`erx_device:config_read(Dev, {Space, Index}, Offset, Width)` and `config_write/5`
make one access of 1, 2 or 4 bytes at an offset of that width inside one block,
and are badarg, before any access, for an offset or width outside the block and
for a block that does not lie wholly inside the record's window, which
`elements/2` counts; on ECAM the index is a function's routing ID from the
bridge's first bus, so a bus the window does not cover is never reached. Every
register of a peripheral the NIF drives carries a mark in the SVD source,
`ownedByNif`, saying whether the NIF owns it, and the generator refuses a
register without the mark. The NIF owns every register through which a
driver could aim the device at memory or change what the device expects
of the rings: for virtio-mmio the status, the feature selectors and the
driver's features, the queue selector, size, ready bit and doorbell, and
the rings' base addresses. The mark may instead sit on single fields of a
register, and then `write/3` and `write_field/4` refuse, `badarg`, a write
that would change an owned field from what the register holds; the
rule, and GENET's and SDHCI's owned registers and fields, are in
[design-device-dma.md](design-device-dma.md#register-ownership). `write/3` and `write_field/4` refuse an owned
register with `badarg`, so only the NIF's own sequences write one
(`negotiate/2`, `post/4` and `command/2`), with values and addresses it
built itself; a driver may still read one. Every `write/3`, `write_field/4`,
`write_fifo/3` and `command/2` takes the device lock that the queue calls
hold, so no driver write, a reset included, lands inside one of those sequences
([design-device-dma.md](design-device-dma.md#register-ownership)).
Only `erx_device.c` holds the raw accessors, so
nothing else in C can store to an owned register either; its sequences
name owned registers by the index `tools/gen_hw.rb` gives each in
`erx/hw/device_owned.h`, which a chokepoint keeps in that file. A read or write is one
volatile access through the window's mapping and never waits; a device
that hangs a bus is the platform's residual, not the runtime's.
`write_field/4` on an ordinary field is that read and that write, allowed only
where the read has no side effect and every writable field means replacement; on a
one-to-clear field it is the write alone, and elsewhere `badarg`, so the
register is written whole with `write/3`.
`erx_device:field(Dev, Reg, Field, Word)`, also a BIF, is pure: it cuts a field out of a
word the driver already read, without touching the device, and is `badarg` for a field the
register does not let it read. A driver reads `dr` once, which pops a byte, and decodes
the data and the error bits of that one word with it. A driver clears the interrupts it
handled with `write(Dev, icr, read(Dev, mis))`, which needs no mask.

**FIFO runs.** A data port, a register that each access fills or drains
by one word, as the SD host controller's `data` is (Host Controller,
section 2.2.8, p.49) and a UART's `dr` is, is accessed many times in a row with
nothing decided between the accesses: once the SD controller reports a
block ready, the whole block is read without checking again (Host
Controller, section 1.7.1, item 8), 128 accesses of `data` for 512 bytes. A
driver makes such a run in one call.
`erx_device:read_fifo(Dev, Reg, Count, Acc)` makes `Count` reads of
register `Reg`, each one access of its declared width, and returns `Acc`
with each value appended in access order, little-endian at that width,
so the first byte the port gives is the low byte of the first word, as
the SD controller's data port orders a block
([research-sdhci-bcm2711.md](research-sdhci-bcm2711.md), "PIO data
transfer"). `erx_device:write_fifo(Dev, Reg, Binary)` makes one write
of `Reg` per width of `Binary`, in order, each that many bytes read
little-endian. Both are BIFs and both are the single accesses' rules
applied once to the whole run: the register is named as `read/2` names
it; `read_fifo/4` needs a readable register and `write_fifo/3` a
writable one of which the NIF owns no field, so no value of the run
needs the owned-field check a `write/3` makes, a run reaches nothing a
single access could not, and it grants nothing new; `Count` is 1 to 512 and
`Binary` a whole number of accesses, 1 to 512 of them; anything else is
`badarg` before any access, and so is an `Acc` of more than 64 KiB.
Together the bounds fix the most one call does: 512 accesses, which
cover the SD controller's largest block, 2,048 bytes (Host Controller,
section 2.2.2, p.37), at 32 bits, and a copy of at most 64 KiB of `Acc`
when the append must move it, which covers an SD request of 16 sectors
eight times over.
`read_fifo/4` appends through ERTS's own binary append (`erl_bits.c`,
the path `<<Acc/binary, ...>>` takes), and makes the room for the run
before its first access, so an append that fails consumes no word of
the port. The append extends a writable binary, reallocating it at twice
its used size when it is full (`GROW_PROC_BIN_SIZE`, `erl_bits.c:72`),
and copies `Acc` whole when it is not writable, charging reductions for
what it moves as every append does. A device process that passes the
request's binary back each time therefore stores each byte once from
the port, and the reallocations move fewer bytes in all than twice the
request holds, at most 11,264 for a request of 16 sectors; the
request's answer is that binary with no join, where joining the blocks
would copy every byte once more. `write_fifo/3` takes the device lock
once for the run, as `write/3` takes it for its one access, and makes
the store wait after the run's last store; under `erx.devsync=1` every
store of the run waits, as every other store does
([The device access trace](#the-device-access-trace)). The run's loads
and stores are one function of `erx_device.c`, `erx_device_fifo`, which
moves each word between the register and the binary and interprets
none, so the NIF still holds no parser
([Chokepoints](#the-device-nif), below). A run's cost is its accesses
and one call: an SD block is 128 accesses and one BIF call, where one
BIF per word would decode the device and look the register up 128 times.

**Queues and their pools.** `erx_device:queue_create(Dev, Queue, Size, BufferSize)`
adds to the device's record its queue `Queue`, of `Size` entries in the
layout the device uses, and the queue's pool of `Size` buffers of
`BufferSize` bytes. The rings and the pool are each memory the record
holds: for a confined device a memory object from the domain's budget,
mapped into the domain and into the device's DMA window with
`erx_dma_map`; for an unconfined one, pages of the device's one
contiguous memory object, the `memory => {object, Memory, Bytes}` the
domain was given with the device, which is the device's for the whole
boot. Each queue takes its rings at the first page no earlier queue
took and its pool at the page after them, so no two queues share a
page and no queue makes memory of its own. For a device that is not
coherent, each ring part one side writes starts on a cache-writeback
granule and the buffers lie at a stride of `BufferSize` rounded up to
it, so no cache line holds bytes of two writers; a descriptor form whose
rings are the device's registers takes no ring memory
([design-device-dma.md](design-device-dma.md#the-construction-handoffs-of-granules)).
A `BufferSize` above `device_buffer_max`, 1 MiB, a limit of the ABI
file and the largest buffer SDHCI's ADMA2 table describes
([design-device-dma.md](design-device-dma.md#the-descriptor-forms)), is
`{error, erange}`, so no post writes more than that into one buffer.
A queue past the object's end, or one with a device address its
descriptor form cannot hold, is `{error, erange}`, taking nothing. It returns `{ok, Q}`, the queue's name in
that record; the same queue again is that queue again, posted buffers
and all, so a restarted driver finds it. Every buffer the device ever
addresses is a range of a pool or a region, and every device address is built by the
NIF from the memory object and an offset, through `erx_dma_map`'s I/O
address or `erx_mem_dma_addr`, and never given to Erlang. A queue is on
the device only once `negotiate/2` has installed it: the device's
owned registers then hold the rings' base addresses and the size, with
whatever else the layout's sequence names to make the device take the
queue, such as virtio's ready bit.

A pool belongs to one queue and its buffers to the queue's descriptors:
buffer *i* is the buffer of the chain whose head is descriptor *i*. The
queue's own bookkeeping, the ledger (`erx_device_ledger`), hands out heads only from
its free records, so no two chains in flight share a buffer and no buffer is
handed out but by a post: the property needs no record of its own.

**Regions.** `erx_device:region(Dev, Index, Bytes)` takes, for the
record's region `Index`, `Bytes` rounded up to whole pages of the memory
the record holds, by the rule queues use: at the first page nothing
earlier took. Queues and regions thus share one allocator, and a
restarted driver that repeats its calls gets the same region. It returns
`{ok, R}`, the region's name in that record. A region is kept for the
boot and never posted: no transfer hands it over, and the device reads
it whenever a request names it, as a virtio-gpu resource's backing is
read ([design-display.md](design-display.md#the-display-device)). The
same `Index` again with the same `Bytes` is that region again, and with
different `Bytes` `badarg`; a region past the object's end is
`{error, erange}`, taking nothing. On a device that is not coherent the
call is `{error, enotsup}`: since no transfer names the region, nothing
would clean it before the device reads it
([design-device-dma.md](design-device-dma.md#the-construction-handoffs-of-granules)).
Erlang writes a region only through `erx_memdraw:wrap/4`, which makes an
image over it, and no address or offset of it reaches Erlang; a request
names it by the `out` segment `{region, R}` (Posting, below).

**The framebuffer.** `erx_device:framebuffer()` maps the domain's own
framebuffer. The NIF takes no argument: it reads the window of the
domain's framebuffer record, `-erx_record framebuffer WINDOW_H OFFSET SIZE ...`,
from the boot information page itself (`erx_boot_framebuffer` in
`liberx/backend/core/boot_info.c`, over the words after the first
`--`), the root's object over the pages of the memory a board's
firmware set up, which its display hardware scans out
([design-device-tree.md](design-device-tree.md#facts-into-records)).
So no handle Erlang names is ever mapped as a framebuffer: the only
object the call maps is the one the root wrote into the domain's
record. `erx_device_record:framebuffers/0` reads the same record for
the geometry and format the driver checks. The NIF maps the object from
its first page through the page holding the framebuffer's last byte,
read and write, as the object's device memory, and returns `{ok, Fb}`,
the framebuffer's name. A domain holds at most one framebuffer row, so
a second call is that framebuffer again, the mapping kept for the boot,
and a restarted driver gets it back. A page with no record, a malformed
one or more than one answers `{error, enoent}`, an `OFFSET` past the
first page or a `SIZE` of zero `{error, einval}`. A hosted runtime's
page has no record, so it answers `{error, enoent}`, and the hosted
backend, which has no devices, `{error, enotsup}` for a page given one.
Erlang writes the framebuffer only through
`erx_memdraw:store/4`, which copies rectangles of an image in ordinary
memory into it with aligned 32-bit stores, the one access device
memory takes from every copy alike; no image is made over it, so no
drawing operation reaches device memory, and no address of it reaches
Erlang ([design-display.md](design-display.md#the-display-device)).

**Posting.** `erx_device:post(Dev, Q, Tag, Segments)`, where `Segments`
is a list of one to four `{out, Binary}`, `{out, {region, R}}` and `{in, Length}`, every `out`
before every `in`, makes one request in one call: the NIF lays the
segments end to end in the buffer of the next free head, copies each
`out`'s bytes in, the one per-byte copy of a transmit path, zeroes every
other byte of the buffer, so what a completion copies is the device's
bytes or zeros, and has
`erx_device_sequencer` and the form core decide the descriptors, whose layout the ABI file
fixes. An `out` of `{region, R}`, where `R` is a region of the same
record and otherwise `badarg`, is written as the record's region entry:
the region's device address and length in the layout the record names,
as it names its descriptor forms, from a closed set whose one member is
`erx_virtio_gpu_mem_entry` of `abi/formats/virtio.txt`; so a request
names a region's memory and no address or offset reaches Erlang. Each descriptor's address, length and link, and every flag that
makes the device fetch an address, such as virtio's `NEXT` and
`INDIRECT`, are the NIF's alone; the driver chooses only which segments
the device writes, so no descriptor can aim the device at a table, a
chain or a buffer the NIF did not build. The NIF then writes the plan
whole, since the queue counts it made once decided: the descriptors, the
available entry, the available index and the queue's doorbell register
by name, with the cache maintenance and barriers the envelope's
sequencer derives from the plan for the record: for a device that is not
coherent every region handed to the device cleaned, then a barrier
before the available index, which is itself cleaned, and another before
the doorbell; for a coherent device the barriers alone
([design-device-dma.md](design-device-dma.md#calls-observations-and-plans)). No step after the decision can fail. A driver never
holds a buffer: there is nothing to take, fill and post in turn, so no
order of calls can leave a buffer taken and not posted. `Tag`, below
2^64, comes back with the completion. A queue with too few free
descriptors is `{error, full}`, and the driver waits for a completion;
segments longer than a buffer, empty or out of order are `badarg`. An
`out` is a binary, never an iolist, so the NIF knows its size before it
copies or flattens anything.

**Posting many.** `erx_device:post(Dev, Q, Requests)`, where `Requests`
is a proper list of `{Tag, Segments}`, each as `post/4` takes them,
posts them from the first in one **publication**: one chain per
request, each with its own holding and its own completion, and one
activation and one doorbell after them all, as virtio lets a driver add
many chains and then raise the available index by their number and
notify once (Virtio 1.2, section 2.7.13, steps 3, 5 and 7). The NIF
checks the whole list before any effect; then, under the device lock,
it decides each request in turn against the ledger as the requests
before it left it, so each takes a buffer and records no other holding
holds, and writes its memory; and it activates once, so the device
reads none of it until the available index passes them all. `post/4` is
the same call with one request, answering `ok` for `{ok, 1}`, so one
path posts on a split ring and its refusals come in one order. The
answer is `{ok, Posted}`, the number of requests posted from the first,
fewer than the list holds when the queue has room for fewer; `badarg`,
with nothing posted, when the list is improper or any request is one
`post/4` refuses, whatever the queue's state, since the whole list is
checked before any request is decided; then `{error, broken}` as
`post/4` answers it; then `{error, full}` with nothing posted. A
decision the DMA check refuses is a bug in the core, not an input
([design-device-dma.md](design-device-dma.md#the-check)): the call is
`badarg` with nothing published, and since the requests before it are
decided, the queue is broken, `{error, broken}` until `negotiate/2`,
whose reset takes them back.

**The call's bounds.** What a post's fixed scratch holds, and what bounds
its time, are the records its publication describes and the bytes it
writes into buffers, so those are what a call is bounded by, once, for
`post/3`, `post/4` and `post_frame/4,5` alike. The NIF walks at most
`device_post_records` entries of the list, 64, a limit of the ABI file
from which the scratch takes its size, and refuses a longer list with
`badarg` before it reads any entry, since every request takes at least
one record; it checks every entry and every length, with checked sums,
before any effect. A post writes each buffer it hands over whole, its
`out` bytes and the zeros of the rest, so the bytes a request writes
are its buffers' size, known before any effect. The NIF then posts
requests from the first while their records fit in 64, the queue has
room for them, and the bytes they write total at most 64 KiB, the bound
a completion has; the first request is posted whatever its size, so a
queue whose buffer passes 64 KiB posts one request a call. A call
therefore writes at most 64 KiB, or one buffer when one buffer is
larger, and never more than `device_buffer_max`. A request is a
`post/3` entry or, for `post_frame`, one frame, so a run is posted in
part at a frame. The room is each form's own: a queue whose pool has one
buffer, as SDHCI's ADMA2 queue has, posts one, and the TRB form's
command ring, which holds one command at a time, posts one command, with
no rule of the call's own. A driver that refills a receive queue posts
its empty buffers in one call; a virtio network device's 64 receive
buffers, each a device header, an Ethernet header and 1,500 bytes, are two calls and two doorbells, where one post
each would be 64 of both, and each doorbell on QEMU is an exit to the
host.

**Prior art.** FreeBSD's `bus_space_read_multi_N` and
`bus_space_write_multi_N` move *count* items from or to one location in
bus space, "each successive data item ... read from the same location"
(`bus_space(9)`, `share/man/man9/bus_space.9:1605-1625`;
`sys/arm64/include/bus.h:362, 417`), the drivers' call for a data port;
a FIFO run is that call with the register named rather than given by
offset. FreeBSD's virtio network driver fills its receive queue with as
many buffers as the ring takes and notifies once after the loop
(`vtnet_rxq_populate`, `sys/dev/virtio/network/if_vtnet.c:1494-1515`),
replaces each buffer a receive pass took and notifies once at its end
(`vtnet_rxq_eof`, `if_vtnet.c:2103-2211`), and on transmit enqueues frames and notifies
once if any were enqueued (`vtnet_start_locked`, `if_vtnet.c:2660-2700`).
All at FreeBSD `release/15.1.0`; SHA-256 of `bus_space.9`
`a6af1245247ebb9a60484081ee72ca9da7f96c3a6e0bd9e912ea8a7c16c1e128`, of
`bus.h` `a452cd9c4d363a18b803365f6bc2748cf60681c4ea4212f431a57611ac5b870b`
and of `if_vtnet.c`
`9debb6851053a254e04af0c0ed0e6b4cd0ab27cc8aeacaac7b03a69dae17284d`.

The network's form of posting, `erx_device:post_frame(Dev, Q, Tag,
Prefix, Frame)`, puts `Prefix`, the transport's device header, before
each frame it posts, one request per frame. `Frame` is a frame as iodata
of at most 64 binaries, which the NIF walks once to bound and size
before it copies anything; a delayed frame, `{csum, Start, Field,
Iodata}`, both offsets even and the field inside the frame, whose bytes
from `Start` on the NIF copies through the network's
`erx_inet_copy_sum` and whose field at `Start + Field` it then sets to
the complement of that sum, in network byte order
([design-network-stack.md](design-network-stack.md#checksums-in-the-copy));
or a run of TCP segments, which the network's
cut core, `erx_tcp_cut.c`, linked into the NIF, plans and checks whole
first and then cuts into its frames as the NIF copies them, summing each
frame's checksums in the same pass
([design-network-stack.md](design-network-stack.md#each-transports-cut)).
`erx_device:post_frame(Dev, Q, Prefix, Requests)` posts a list of
`{Tag, Frame}`, each a frame, a delayed frame or a run as
`post_frame/5` takes it, in one publication with one activation and one
doorbell, within the call's bounds, as `post/3` does: a transmit burst is one call, and on GENET's
register ring one status store per frame and one producer index write.
Frame *i* of a run is posted with its entry's `Tag + i`, modulo 2^64.
The answer is `{ok, Posted}`, the frames posted from the first, so a run
or a list that finds fewer free heads than it has frames is posted in part;
`{error, full}` with nothing posted; and `{error, broken}` as `post/4`
answers it. The cut reads only what the sender passed, the stack's own
header template and payload, never memory a device can write.

**Issuing an SD command.** An SD host controller issues a command when
its command register, `cmdtm` at `0x0C`, the transfer-mode and command
halves of one word, is written, so the SVD source marks that register
`ownedByNif` and `erx_device:command(Dev, Word)`, a BIF, is the one way
to write it: one 32-bit write of `Word` to the register, `ok`, and
`badarg` on a record whose peripheral is not `sdhci` or for a word whose
transfer mode enables DMA (`SDHCI_TRNS_DMA`, bit 0) unless the record's
ADMA2 queue is armed, the word matches what was posted and the
controller's fields the transfer relies on read back as installed and
posted, which it checks under the device lock, and while that queue is
armed or in flight it issues no other word
([design-device-dma.md](design-device-dma.md#the-descriptor-forms)),
so no command starts a DMA transfer the NIF did not set up. Which
module may call it is the block driver's write-path rule
([design-storage.md](design-storage.md#data-model), U4).

**Completing.** `erx_device:complete(Dev, Q)` reads the used ring's index
once and each entry's two fields once, from the slot `erx_device_virtio_core`
names, which checks the index against what is in flight, the entry's
descriptor against its own table and its length against what the chain
let the device write. It copies the bytes the device wrote, in the
order of the chain's `in` segments and cut at the length it reported,
into a fresh binary, returns the buffer to its pool, and returns
`{ok, [{Tag, Bytes}]}` for as many completions as are ready, at most 32,
so one call's plan fits the NIF's fixed scratch, stopping
after the one that brings what it copied to 64 KiB, so a call copies
less than 64 KiB and one buffer and stays within a reduction slice; the
driver calls again until it gets `{ok, []}`. That copy is the one per-byte copy of a receive path,
per-byte C like the post's: a device can write a buffer again after its
completion, and ERTS assumes a binary never changes, so no binary ever
aliases memory a device can reach (R9). The driver parses the bytes in
Erlang, with binary pattern matching in its own supervised process, so a
malicious device corrupts no memory and a malformed frame kills at most
the process that parsed it. Anything else a device writes, an index
ahead of the chains in flight, an entry naming no posted head or a
length beyond the chain, breaks the queue: the entries before it are
still returned, and from then on `post/4` and `complete/2` on it are
`{error, broken}` until `negotiate/2`, so a malformed completion never
frees a buffer the device may still write. For a device that is not
coherent, the NIF cleans and invalidates what the device wrote before it
reads it: the used index first, then the entries and each buffer's bytes
it copies, once the index says they are done; GENET's register ring and SDHCI's
ADMA2 table complete in their own forms, with the same answers
([design-device-dma.md](design-device-dma.md#the-descriptor-forms)).
The xHCI controllers' TRB ring form takes requests of its own through
`post/4`, a transfer on an endpoint's queue or a command to the
controller, and `complete/2` answers each with its completion
([design-usb.md](design-usb.md#the-trb-ring-form)).

**The reset rule.** A posted buffer belongs to its queue until the
device returns it: it goes back to its pool only through `complete/2` or
when the NIF itself resets the device, in `erx_device:negotiate(Dev,
Wanted)`, which for every descriptor form is the form's reset, the
device's report that it holds no descriptor, then the install
([design-device-dma.md](design-device-dma.md#the-descriptor-forms));
virtio's is described here. That one call runs virtio's initialisation (section 3.1.1 of
the specification) whole, so no driver orders its steps. It marks every
queue of the device not ready, so from then on nothing is posted on it or
completed from it; writes 0 to the status and reads it back as 0, else
`{error, ebusy}`; sets ACKNOWLEDGE and DRIVER; reads the 64 feature bits
the device offers and accepts those of `Wanted` that the device type
defines, VERSION_1 always, `ACCESS_PLATFORM` whenever the device offers it,
since every address the NIF gives is the device's own view of memory, and
no other bit of the range that extends the queues and the negotiation
(`INDIRECT_DESC`, `EVENT_IDX`, `RING_PACKED`, `IN_ORDER`, `NOTIFICATION_DATA`,
`RING_RESET` among them, numbered in `abi/formats/virtio.txt`), since the
NIF drives the split ring alone and a device running another format would
misread it; writes them, sets FEATURES_OK and reads it back, else
`{error, enotsup}`, as for a device that offers no VERSION_1; installs
every queue of the device as one plan; and sets DRIVER_OK, returning
`{ok, Accepted}`. The install checks that the device has let each queue
go (virtio's ready bit reads 0, as the reset makes it) and offers its
size, and only once every queue passes returns every posted buffer to its
pool, zeroes the rings, and writes the size, the base addresses and,
last, the ready bit; the zeroed rings pass to the device through the
DMA sequencer, which cleans them before those writes on a device that
is not coherent
([design-device-dma.md](design-device-dma.md#calls-observations-and-plans)).
A queue the device still holds is `{error, ebusy}`
and one larger than the device offers `{error, erange}`, each with
nothing of any queue installed. A failure after the reset sets FAILED and
leaves every queue of the device `{error, broken}` until a later
`negotiate/2` succeeds. The NIF owns the status, the features and the
queue registers, so no driver can clear a ready bit without a reset, move
the selector between the NIF's steps, size a queue past its rings or
choose a ring format: a pool's addresses are given out again only after
a reset the NIF made has made the device forget every old descriptor, and
a device that still holds one never writes into memory a later buffer
took ([design-kernel.md](design-kernel.md#dma-and-the-iommu)). Once a
driver process that used the device exits, the NIF refuses `post/4` on
the device until `negotiate/2`. The queues and their memory stay in the
device's record, so a driver's start and its restart are one sequence:
`open/1`; `queue_create/4` for each queue, which finds a queue its
predecessor made; `negotiate/2`; then the line's attach through
`erx_irq_line` and the reads of the
device's configuration. GENET's driver, which resets its controller
itself, puts `stop_register_ring/1` and its resets between the queues and
`negotiate/2`: `stop_register_ring/1` is the register ring's reset and idle report
without the install: it marks the queues not ready and hands no
buffer back
([design-device-dma.md](design-device-dma.md#the-descriptor-forms)).
A queue created after `negotiate/2` is not on the
device until the next one. The queue's size is the driver's bound on what
the device may hold at once.

A holder's restart opens a new record over the kept memory, which the
former driver and the device wrote. The reset that makes it safe is
`negotiate/2`'s, not `open/1`'s: `open/1` and `queue_create/4` read
nothing from the memory, and the install writes each queue's rings
whole and starts its bookkeeping from nothing only after the device has
read back status 0. So no index or descriptor the former record left is
ever read, and the device is given no address of the new record before
it has let the old ones go; what it writes into the memory before then
nothing reads.

**Interrupts.** `erx_device:irq_bind(Dev, Line)`, whose `Line` indexes
the lines of the device's record, binds the line's IRQ
object, which the domain holds with `BIND` and `ACK`, to the domain's
group under a label the event table registers to the calling
process, the lowest free one, so a hint already taken under a label just given up can reach this sink, records the label as the line's binding in the device's record,
and acknowledges the line once, with the same acknowledge
`irq_ack/2` makes, so a line that a former driver left
masked is unmasked for the new one, and a level still asserted fires at
once. The NIF keeps one entry per line of the domain, its IRQ object and
its one binding, and records that name the same line, by its object's
handle or by its number, share that entry. A bind through the record the
line is bound through moves the line to the caller; through another
record of a bound line it is `{error, ebusy}`, so a line has one binder.
The entry carries the record's mark of whether the line is shared:
`irq_bind/2` binds only a direct line and is `{error, shared}` on a shared
one, and `erx_device:irq_bind_owner(Dev, Line)`, which binds the same way,
binds only a shared line, for its owner, and is `{error, direct}` on a
direct one, so a shared line's binder is always its owner.
`erx_device:irq_holder(Dev, Line)` names the binder. Drivers bind and
acknowledge only through `erx_irq_line`, which binds a direct line in its
driver and a shared line once, in the line's owner, which tells each
driver joined to it of each firing
([design-shared-devices.md](design-shared-devices.md#lines-inside-a-domain)). The process receives `{erx_irq, Dev, Line}` at the next safe point
after the line fires; it services the device and calls
`erx_device:irq_ack(Dev, Line)`, which unmasks the line as its kind
requires
([design-kernel.md](design-kernel.md#messages-gates-and-irq-objects));
for a part of RP1 whose entry is level it first writes that entry's
`IACK` in the function's MSI-X configuration, which the NIF derives from
the part's entry ([design-rp1.md](design-rp1.md#interrupts)). A
level-sensitive line stays masked until the acknowledgement, so no device
can storm the runtime. A process's exit unbinds each line still bound
under its own label and no other, so the late exit of a driver that
crashed never undoes its successor's binding. No dirty scheduler waits
for an interrupt: the delivery is an event like any other, and its
latency passes through the runtime's scheduler, which is why gate G9
decides batching per device class
([design-system.md](design-system.md#the-driver-table)).

**Chokepoints.** Only `erx_device` calls `erx_mem_create_physical`, `erx_vm_map`, `erx_dma_map`, `erx_mem_dma_addr`
and the user-mode cache maintenance in a runtime, but for the lane port driver's `erx_vm_map` of a connection's two lane sides, so nothing else in a runtime has a mapping of device memory; only its generated
accessors, called only by its BIFs and its NIF, touch a register window, and no runtime source includes a peripheral header that `tools/gen_hw.rb` generates or names one of its accessors, which the kernel platform layer alone uses ([design-generation.md](design-generation.md#hardware-and-terminal-sources)); a record's window is private to the source that holds them; only `erx_device.c` stores to a register the NIF owns, and within it only its one address function writes a ring's address
or a descriptor's address fields and addressing flags;
and the NIF holds no parser: a source check fails the build on a loop
over device-written bytes in the NIF, whose copy at completion is one
call of the bulk copy, or for `complete/3` one call of the network's
`erx_inet_copy_sum`, which stores and adds each word it loads and
interprets none, and which the check names as the second call allowed
there, and `erx_device_fifo`, a FIFO run's loads and stores, the third.
The network's cut core, linked in for
`post_frame/5`, reads only bytes a sender passed and writes them into
pool buffers, so the rule holds over it as well.
Only the driver's modules reference the device NIF: ERTS binds a static NIF
only to the module of its name, and the register BIFs are that module's, so
Erlang reaches a device only by naming `erx_device`, and a source check
(`tools/lib/erx/chokepoint_rules/device.rb`, in `make check`) fails the build when any
Erlang source under `otp/` or `erlang/` other than `erx_device` itself,
the modules of the driver applications `erx_blk` and `erx_fb`, and the UART
drivers of `erx_uart`, `erx_pl011` and `erx_mini_uart`, names it, in a
call, an apply, a quoted atom or a string, so the host link and the line
trees, which parse the bytes a UART carries, touch no device's registers
themselves (which UART a driver drives is its starter's choice, which no
check constrains), with a seeded violation in
`test/host/device_callers_test.rb`. It reads text, so it catches a slip,
not code that spells the atom with escapes or builds it from pieces; what
keeps a device from every other domain is that its capabilities are
installed only in its driver's domain. `erx_irq_line`, beside `erx_device` in `erx`, is the one other
module the check allows, and the only caller of `irq_bind/2`,
`irq_bind_owner/2` and `irq_ack/2`: the same source check fails the build
on any other module naming them, with seeded drivers that bind or
acknowledge their line directly; a pass over the driver applications'
BEAM files with the compiler's call graph is the target
([design-shared-devices.md](design-shared-devices.md#invariants), SD3).

### The device access trace

An access that upsets a device on one board only, as GENET's start on a
Raspberry Pi 4 ends the network domain with an asynchronous error a few
register accesses in, is reported after the store that caused it, so the
fault record's program counter is only presumed to be the thread's
([design-kernel.md](design-kernel.md#interrupts-time-and-entropy)). In a
development build the device NIF therefore records every register access
in memory that outlives the domain, so one boot shows the accesses that
led to the end, and a boot word makes each store complete before the
next access is issued.

**Where it lives.** The trace is the trace section of the domain's crash
area ([Data model](#data-model)), so it needs no object, mapping or step
of its own: the domain writes it as it runs, and after any end, a fault
included, where the runtime writes nothing, the domain service finds it
in the copy of the area it already takes
([design-system.md](design-system.md#ending-a-domain)). The section,
`erx_device_trace` of the ABI file, is 6,176 bytes in every domain: a
32-byte header of `magic` (`ERXT`), `version`, `next`, the sequence
number the next access takes, and for each of the NIF's `ERX_DEVICE_MAX`
records (a limit of the ABI file, from which the NIF's table takes its
size too) its peripheral's index in the generated peripheral table plus
one, zero for a record not opened; then 256 entries of 24 bytes, entry
`n mod 256` holding access `n`: `seq` (`n + 1`, zero for never written),
`value` (the word stored, or for a read the word loaded), `offset` in
the record's window, `device` (the record) and `op` (read or write,
width, `done`). There is one trace per domain. A domain without a crash
area keeps none: the vault, so its TPM's data register is never
recorded, and the system domain, whose UART drivers' fault ends the
machine with the kernel's crash record.

**One access at a time.** Every access the NIF makes passes `load` or
`store` in `erx_device.c`: the register BIFs, both halves of a field
update, `command/2` and each register step of a DMA plan, doorbells
included. The record is made there alone, under the **trace lock**, a
mutex of `erx_device.c` that is taken nowhere else and under which no
other lock is taken. Holding it, the NIF takes `n` from `next`, writes
entry `n mod 256` with `seq` zero first and `n + 1` last, sets `next` to
`n + 1`, makes the access (on the hosted stand-in, its model's response
included), stores the word loaded for a read, sets
`done`, and lets the lock go. `done` means only that the accessor and,
for a store, its store wait (under `erx.devsync=1` the synchronous
barrier) returned. Because the lock covers the
access, the sequence numbers order every access of the domain, whichever
scheduler made it; only the newest entry can lack `done`; and no writer
ever completes into an entry another has since reused, which a writer
paused between claim and completion would do once others wrap the ring.
The stores keep program order under a compiler fence, since the domain
can end between any two instructions: an end leaves each entry whole,
with `seq` zero, with `seq` above `next`, or without `done`, and the
decoder reads each of these correctly. A call the NIF refuses
(`badarg`), such as a write to a register its table marks read-only,
makes no access and records nothing. A FIFO run is one entry, claimed
before its first access and done after its last, whose `op` marks it a
run and whose `value` is its number of accesses: the words of a data
port are payload, like a DMA buffer's bytes, and a 4 KiB read would
otherwise push 1,024 entries through a ring of 256 and leave none of
the control accesses that led to an end. Rings, buffers and regions, the
memory a device reaches by DMA, are never recorded, and neither are the
hosted stand-in's model's own settings of its registers through
`store_width`. The 257th access overwrites the oldest.

**Development builds only.** The NIF reads `ERX_PACK_DEVELOPMENT` once
at load, and a release build takes no lock and writes nothing, its
section left zero: a register's value can be data the domain holds, such
as a key typed at a UART, and a release keeps nothing a domain held past
its end, as the brief crash record keeps nothing of the system domain
([design-system.md](design-system.md#the-crash-record)). On, it costs
each access a lock round trip and five stores to cached memory beside an
uncached device access, and it makes a domain's schedulers take turns at
their devices' registers, an estimate on the
[watch list](todo-performance.md); off, one predicted branch.

**Synchronous stores.** `erx.devsync=1`, which a release build refuses
as it refuses `erx.det=1`, sets `ERX_BOOT_DEVSYNC` in the root's boot
information, and the domain library sets it in every domain's. With or
without the flag, every store in `store` is followed by the
architecture layer's store wait, `erx_dma_store_wait` beside the DMA
barriers in `erx_dma_arch.c`, which waits until the store is
acknowledged, so an error it raises is pending before the store's call
returns. The NIF reads the flag once at load and then uses the
synchronous store barrier in the wait's place, which also synchronises
the instruction stream before the NIF sets `done` and issues the next
access; a load needs neither, since its value returns only once it
completed. What the
acknowledgement covers, and when the CPU takes the pending error, are
the architecture's
([design-arch-aarch64.md](design-arch-aarch64.md#asynchronous-errors)).
The report depends on neither, because it names no access as the cause
of an end: an error may come from any earlier store, and an end may fall
before, during or after the newest access. An entry without `done` is
shown as `completion unrecorded`, and a read's value without `done` as
`unknown`.

**Readers.** Only integers enter the section, and every reader treats
them as untrusted. One pure decoder, `erx_device_trace_decode` in
`erx_device_core`, which the device NIF calls for the live snapshot and
the domain library's NIF for the domain service, checks `magic` and
`version`, keeps each entry whose `seq` satisfies
`max(0, next - 256) < seq <= next` and whose slot is `(seq - 1) mod 256`,
and names it from the system's own generated tables: the peripheral from
the record's index, the register and element from the offset, which a
register's offset, stride and count must cover. An index or offset that
names nothing is shown as its number, marked `unknown`; a missing or
mismatched entry is a gap in the sequence numbers, as in
`[kernel, log]`; a value is a number in hexadecimal. No text the domain
wrote reaches a sink, and a domain can falsify only its own trace, which
every reader marks as the domain's report. A section that fails the
checks is `unknown` and leaves the rest of the death record as it is.
Whether a trace exists is the reader's own build's to say, never the
section's: a release build shows `unsupported` whatever the section
holds. Register values are the domain's data, so they are shown only
where the dump is, to principals that may inspect the domain
([Security](#security)):

* `[devices, Name, trace]` is a snapshot, the device's entries among the
  256 newest, which the runtime of the driver's domain copies under the
  trace lock and decodes at the device service's request, as it reports
  `registers`, in scope `all` alone
  ([design-live.md](design-live.md#paths)).
* `[domains, Id, crash]` shows the trace of the domain's last end from
  its death record, within the scope that reads the dump.
* The log line that reports a domain's end
  ([design-system.md](design-system.md#ending-a-domain)), in a
  development build and when the trace holds entries, adds the path that
  shows them, `/proc/domains/Id/crash`, and no entry, since the log is
  read with `varlog` alone ([design-log.md](design-log.md#the-store)).

The trace rings of [design-live.md](design-live.md#tracing) would not
serve: they record on request and die with the domain.

**Chokepoints.** `device-register-access` keeps the raw accessors in
`erx_device.c`; a callers check of the existing kind keeps their calls
there to `load`, `store_width` and the stand-in's model, and the calls of
`store_width` to `store` and that model, so no access escapes the record.
Its seed is a raw store in `erx_device_command`.

**Tests.** On the hosted stand-in, virtio and GENET, a known sequence of
accesses appears in order, the ring keeps the newest 256 and shows the rest
as a gap, and a refused write records nothing; a host test holds one
thread's store inside its access while another wraps the ring; the
decoder, `erx_device_trace_decode`, is a fuzz target that gives `unknown`
and gaps, never a name, for anything malformed, and names no access as a
cause; the host architecture layer counts one synchronous store wait per
store under `erx.devsync=1`, plan steps included, and a release build
refuses the flag and decodes no section; and under QEMU a driver domain's
`/proc` trace and its death record show the same entries. Seeds: the record
made outside `store`, which loses the doorbell; the record made before the
refusal; the window's upper bound off by one; the lock released between
the entry and its completion; the decoder's offset bound dropped, or a
read's value shown without `done`; the barrier in `erx_device_write`,
which misses a plan's steps; the release refusal removed, the development flag ignored, or the release
reader decoding the section; the domain service dropping the section from
the death record; and the domain's end line in the log carrying the newest
entry.

### Per-byte primitives

System code is Erlang, drivers included
([design.md](design.md#decisions)), and the work it does once per byte is
not: a small set of C primitives in every runtime image does it, each with
a fuzz target and a differential test against a reference on the host. The
primitives of `erx_bytes` are BIFs of erXos's ERTS, registered in its
`bif.tab`; the device copies and the pipe copy are NIFs. The hash check
of EROFS images is no primitive: `erx_verity` is Erlang, preloaded,
running in the calling process over the SHA-256 built-ins
([design-storage.md](design-storage.md#reading-erofs-images)).
Erlang does everything done once per packet, per block and per file
around them.

| Primitive | Does | Used by | Reference |
| --- | --- | --- | --- |
| `erx_bytes:sha256/1`, with `sha256_init/0`, `sha256_update/2` and `sha256_final/1` for streams | SHA-256 (FIPS 180-4) | the code server's blob checks, `erx_verity`'s hash check, the update service | the specification's test vectors; OTP's `crypto:hash/2` on the host |
| `erx_bytes:ed25519_verify/3` | checks an Ed25519 signature (RFC 8032, with SHA-512) of a message by a public key under the acceptance rules of [design-ssh.md](design-ssh.md#logging-in): `erx_ed25519.c` refuses a key or an `R` that is not the canonical encoding of its point, then Monocypher's `crypto_ed25519_check` refuses a point not on the curve and a scalar not below the group's order and checks the cofactored group equation; its time depends only on its inputs, which are public | the package process's check of an installed package's seal ([design-packaging.md](design-packaging.md#the-package)), the update service | RFC 8032's test vectors; OpenSSL on the host; signatures over non-canonical and small-order points built by the host test |
| `erx_bytes:crc32c/2` | CRC-32C, continuing from a given value | the EROFS reader's superblock check | RFC 3720's test values; a table-driven model in Erlang |
| `erx_bytes:inet_csum/2` and `inet_csum_update/3` | the Internet checksum of RFC 1071 over iodata, as the folded 16-bit sum, continuing from the sum of bytes before it of even length; and RFC 1624's incremental update (its equation 3) of a checksum field when an even-aligned run of bytes changes | the network stack | RFC 1071's and RFC 1624's examples; a straightforward Erlang model |
| `erx_bytes:siphash24/2` | SipHash-2-4 with a 16-byte key over iodata, as a 64-bit integer | the network stack: initial sequence numbers, timestamp offsets, SYN cookies and the stream of its random generator, `erx_net_rand` ([design-network-stack.md](design-network-stack.md#where-c-is-used-and-what-is-measured)) | the SipHash paper's test vectors; an Erlang model |
| `erx_bytes:tcp_merge/1`, with `tcp_merge_limit/0` | the merge of a batch of received Ethernet frames, FreeBSD's large receive offload rule: in-order TCP segments of one flow with right checksums become one unit of their first and last frames and payloads, and every frame leaves with its network sum | the network stack's interface, before it classifies ([design-network-stack.md](design-network-stack.md#the-merge)) | an Erlang model, `erx_tcp_merge_model`, over random batches; its fuzz target's oracle |
| `erlang:crc32/2`, ERTS's own | CRC-32, through ERTS's bundled zlib | F2FS's checksums | the host's stock OTP |
| `erx_device:post/4`'s copy | copies a request's `out` bytes into its pool buffer ([The device NIF](#the-device-nif)) | drivers | a byte-for-byte comparison |
| `erx_device:complete/2`'s copy, and `complete/3`'s | copies a completed buffer's returned bytes into a fresh binary ([The device NIF](#the-device-nif)); `complete/3`, given an even offset, also returns the Internet checksum's one's-complement sum of each binary from that offset, computed over the bytes stored, each word loaded once, as `{ok, [{Tag, Bytes, Sum}]}` ([design-network-stack.md](design-network-stack.md#checksums-in-the-copy)) | drivers; `complete/3` the network's | a byte-for-byte comparison; for the sum, `erx_bytes:inet_csum/2` over the binary |
| `erx_device:post_frame/5`'s copy | copies a frame's binaries into a pool buffer, finishing a delayed Internet checksum in the same pass through the network's `erx_inet_copy_sum` ([design-network-stack.md](design-network-stack.md#checksums-in-the-copy)), or cuts a run of TCP segments into frames as it copies them, summing each frame's checksums ([The device NIF](#the-device-nif)) | the network's virtio transport | the bytes of the same frame encoded with its checksum complete, and `erx_net_frame:cut/1`, byte for byte ([design-network-stack.md](design-network-stack.md#tests)) |
| `erx_bytes:tcp_merge/1`, with `tcp_merge_limit/0` | groups a batch of received Ethernet frames, at most 256 frames with less than 64 KiB before the last, the limit `tcp_merge_limit/0` answers and the network driver cuts every batch to, into merged TCP segments by FreeBSD's LRO rule, returning sub-binaries of the frames, and sums each frame that came without its network sum | the network stack's interface process ([design-network-stack.md](design-network-stack.md#the-merge)) | `erx_tcp_merge_model`, an Erlang model of the rule |
| the pipe NIF's record copy | copies a record between a pipe's ring and a binary | the session's pipe ends | the pipe tests |

* **Bounded.** A call works on at most 64 KiB of hashing or checksumming
  or 16 blocks, so it stays within a reduction slice and runs on a normal
  scheduler; the caller streams longer inputs. A BIF of `erx_bytes` checks
  its own arguments and is charged reductions for the work it does, its
  bytes in proportion and one reduction per 64 cells of an iodata list.
  `inet_csum/2` and `siphash24/2` take iodata of at most 65536 bytes in
  lists of at most 131072 cells in all, which one walk in C reads, with
  its stack of nested lists on the heap and bounded by the cell limit, so
  no depth of list makes C recurse; a list past the limits, or an improper
  one, raises `badarg`. `ed25519_verify/3` takes a message of at most
  64 KiB and is charged for its fixed curve work besides. The SHA-256 calls take a binary of any size: `sha256_update/2` traps to itself between pieces of
  64 KiB, as ERTS's `md5_update/2` does, each charged reductions for its
  bytes, so a blob is checked in one call and the process is still
  preempted between its pieces; a state of `sha256_init/0` and
  `sha256_update/2` is an immutable value, so the same state may be
  extended or finished more than once, within the runtime that made it.
* **Never blocking.** No primitive waits; every event a driver or a pipe
  end waits for is a message through the event table.
* **The entropy entry.** `erx_bytes:entropy(N)` is not per-byte work,
  but it lives beside the primitives as Erlang's entry to the kernel's
  generator ([design.md](design.md#decisions)). It is a synchronous
  kernel call, on Fiasco a request to the root's generator service,
  so the never-blocking rule above does not cover it. For an
  integer `N` from 1 to 256 (`entropy_bytes_max` of the ABI file) it
  returns exactly `N` bytes from one `erx_entropy_take`; any other `N`
  raises `badarg`. A read the kernel or the backend does not complete
  raises `erlang:error({entropy, Status})`, `Status` being the returned
  status's name in the ABI file as an atom (its integer for a value no
  status names), and the call
  never returns fewer bytes, zeros, or bytes from `rand`, the clock or
  any other source. On erXos's kernel the read fails only on a length
  that `badarg` already refuses, since the generator is seeded before any
  domain runs; on Fiasco it also fails when the backend cannot
  reach its generator service
  ([design-fiasco.md](design-fiasco.md#the-call-table)). How good the
  seed is belongs to the machine, not to a call: `entropy_quality` in the
  machine information and the boot banner report it, a release build
  refuses a weak seed at boot, and Fiasco's banner names the seeds it
  mixed (`/chosen`'s seeds or, on the Raspberry Pi 4, the RNG200), or says
  its seed comes from the counter alone
  ([design-kernel.md](design-kernel.md#interrupts-time-and-entropy)). Any
  process in any domain may call it, as any thread may call
  `erx_entropy_read`. Its users are the network stack's generator keys
  and stack-wide secrets
  ([design-network-stack.md](design-network-stack.md#one-owner-one-step))
  and the host link's session identifiers. A host test over a stand-in
  backend checks every length, the `badarg` cases and that a failed read
  raises.
* **Only checked blocks reach the reader.** The EROFS reader takes blocks
  from `erx_verity:read/3` alone, whose check, Erlang in the calling
  process, runs over the private copy it fetched, so no Erlang code parses an unchecked block of an
  image ([design-storage.md](design-storage.md#invariants), E1).
* **The CPU's instructions.** The hash and checksum primitives use the
  CPU's CRC and SHA-256 instructions behind the architecture layer where
  the CPU has them, beside portable C, which is their oracle in the same
  test; `erlang:crc32/2` gains them only if `tools/erx bench fs` asks.
* **One copy of the network's C.** The checksum and SipHash cores and
  their NIF functions live in `erx_net`'s `c_src/`, and the runtime's
  build compiles them from there, so `erx_net` used outside erXos loads
  the same C as a NIF library
  ([design-network-stack.md](design-network-stack.md#two-places-four-seams)).
* **Provenance.** The primitives are erXos's own code, except that the
  portable SHA-256 is FreeBSD's, BSD-2-Clause, imported once as erXos's
  code into `kernel/crypto/sha2/` with an `ORIGIN.md`, and built by the kernel's
  entropy generator as well
  ([design-kernel.md](design-kernel.md#interrupts-time-and-entropy)).
  LZ4's decompressor, BSD-2-Clause, joins them only if EROFS images need
  compression
  ([design-storage.md](design-storage.md#data-model)).

### BeamAsm

BeamAsm runs in the BeamAsm image, which every ERTS domain other than the
system domain runs unless its specification chooses the interpreter
image. The system domain runs the system image, of the interpreter
build, built without BeamAsm, asmjit, libc++ and libc++abi and linked
without OpenSSL, so the trusted base holds no generated machine code, no
JIT object, no writable view of code, no C++ and no code of OpenSSL; the
system domain does bounded control only, so the interpreter's speed
suffices there ([design-system.md](design-system.md#the-root-task)). The
interpreter image is the same build linked a second time with OTP's
`crypto` and `asn1rt_nif` NIFs and OpenSSL
([design-crypto.md](design-crypto.md#three-runtime-images-and-openssl-in-two-of-them)).
Command domains run the interpreter image, so they make no code, as no
program does ([Native programs](#native-programs)), and under
`erx.det=1` every domain but the system domain runs the interpreter
image, whatever its specification names, because BeamAsm's output
depends on addresses and hash order
([research](research-erts-internals.md#beamasm-on-aarch64)). Which image
a domain runs follows from whether it is the system domain, one field of
its specification and the boot's mode, and which image may make code
follows from the image's manifest, so no domain decides its flavour at
run time.

* **Executable memory.** asmjit's `VirtMem` gets an erXos backend: a block
  is a memory object created with `ERX_MEM_JIT`, mapped twice into the
  domain, once readable and executable and once readable and writable. The
  kernel allows this only for JIT objects and only in spaces created with
  `ERX_SPACE_JIT`, which the domain library gives every domain that runs
  the BeamAsm image, the one image whose manifest is marked
  `ERX_IMAGE_JIT`; the system and interpreter images' manifests carry no
  such mark, so neither the system domain nor a command domain gets a space that
  allows JIT objects. No mapping is ever writable and executable (K8).
* **Cache maintenance.** The kernel lets user mode read the cache geometry
  and clean and invalidate caches by address, so BeamAsm's maintenance
  sequences run unchanged in a domain
  ([design-arch-aarch64.md](design-arch-aarch64.md#cache-maintenance)).
  ERTS's code barrier makes every scheduler issue an instruction barrier
  through aux work before new code is published; a parked executor issues
  it in `finalize_wait` when it wakes, so it never holds the barrier back.
* **Branch protection.** Pages of generated code are mapped without the
  guarded-page attribute, because BeamAsm emits no landing pads; the
  runtime's own code is built with branch protection and its pages are
  guarded.
* **C++ runtime and errors.** libc++ and libc++abi, without exceptions,
  RTTI or localisation, linked into the BeamAsm image alone;
  static-initialisation guards use umtx waits. ERTS's error paths in the
  JIT are repaired so that an encoding error or an exhausted code region
  fails the load with an error instead of being ignored.
* **Diagnostics.** The `perf` map and `jitdump` outputs stay off; the
  inspector's source navigation uses ERTS's line tables, which BeamAsm
  keeps.

### Running Erlang code: the options

Four ways to run a domain's Erlang code, kept with their trade-offs so the
choice can be revisited. Option 1 is the design for the system domain,
and option 2 for every other domain.

| Option | How it works | Gains | Costs |
| --- | --- | --- | --- |
| **1. Interpreter only** (the design for the system domain) | ERTS's interpreter; loading writes threaded code, which is data | no generated machine code; no C++ runtime; deterministic | the slowest: BeamAsm is "anything from no difference to up to four times as fast" (OTP 29.1.2's `erts/emulator/internal_doc/BeamAsm.md`) |
| **2. JIT in each domain** (the design for every other domain) | BeamAsm translates each module once at load into a JIT object | up to four times faster; hot loading unchanged | the translator and asmjit and a C++ runtime in the BeamAsm image; a writable alias of each domain's code, inside that domain |
| **3. Ahead-of-time translation on the host** | the host runs BeamAsm's translator over a release's modules; the boot image ships native code | no translator in the domain; boot translates nothing; reproducible native images; native speed in a domain whose space allows no JIT objects | BeamAsm's output must become relocatable (it embeds absolute addresses, atom numbers and a dispatch table keyed by code pointers, `beam/jit/arm/beam_asm.hpp`); a native-code loader; a hot load needs a translation first |
| **4. An ahead-of-time image with hot-loaded code interpreted** | the boot image's modules are native; a module loaded after boot runs on the interpreter until the next image | no code generation at run time; hot loading still works | native and interpreted modules must call each other, which ERTS lost when HiPE was removed in OTP 24 (`erts/doc/notes.md`, Erts 12.0) |

Triggers for re-evaluating:

* a measurement showing that the interpreter limits a service of the
  system domain, which points to option 4, then option 3, for the system
  domain alone;
* boot time, since ahead-of-time translation avoids translating every
  module at each boot, which [plan.md](plan.md) measures;
* reproducible images that must include native code;
* mixed native and interpreted execution getting built for another reason,
  which makes option 4 cheap.

### Code in the system domain

The system domain runs trusted services, so it must never run code that a
service merely received. Its runtime starts with `ERX_BOOT_INSTALLED_ONLY`,
and ERTS's `prepare_loading` then accepts a module only if its bytes lie in
**installed storage**: the pages of the system release's slice, or the
**install arena**, a region of the system domain whose binaries only
`erx_code:install_beam/2` creates, a NIF that refuses every caller but the
`erx_code` process. Any other binary fails to load with
`{error, not_installed}`. The check is by address range against the two
regions, so it holds however the binary travelled inside the domain, and
the install facet is the one way in from outside
([design-live.md](design-live.md#code-from-the-host)). Every other domain
loads any code it is given.

**Every fetch names a hash.** Code reaches a domain from three places.
Its release's files come from its slice of the boot image, whose index the
kernel validated at boot, or from an EROFS image whose blocks the
hash-checking reader, `erx_verity`, checks against the image's verity tree
([Files](#files)). Hot-loaded code comes from the code service, and the
code server ([design-live.md](design-live.md#the-code-server)) fetches each blob as `{Module, Hash}`, the SHA-256 of the
module's file, and checks the bytes against the hash before ERTS's loader
reads them, so a store, a medium or a transfer that changed a byte fails
the load with `{error, hash_mismatch}` instead of loading it
([design-live.md](design-live.md#the-code-store)). A domain's own code may
also load bytes it made itself, with `code:load_binary/3`, as on stock
OTP, outside the system domain, which refuses them (above); the code
server records the SHA-256 of whatever it loads. The hash is the module's
version for erXos: the inspector shows it, and a domain's history of the
hashes it loaded is what a rollback chooses from. ERTS's own MD5
of a module's code chunks (`module_info(md5)`) stays as stock OTP computes
it. The check uses `erx_bytes:sha256/1`, the SHA-256 primitive that the
hash-checking reader, `erx_verity`, also uses
([Per-byte primitives](#per-byte-primitives)), so checking a blob needs
no OpenSSL in any domain, the system domain included
([design.md](design.md#dependencies)).

### Crash handling

Every fatal path of ERTS in a domain (`erts_exit` with a dump, a failed
assertion, an allocation failure, an exhausted atom or code table) runs
ERTS's exit path, which writes the crash dump, truncated to the crash
area's size (1 MiB by default) and then marked `ERX_DUMP_TRUNCATED`, into
the crash area the boot information page names, completes its header
([Data model](#data-model)), and stops its own space with
`erx_space_stop(ERX_CAP_SELF, ERX_EXIT_CRASH)`, a negative status the ABI
file defines. The slogan goes into the header on every such path before
any dump is attempted, so an exit before ERTS has finished starting,
which writes no dump, still names its reason. A domain created without a
crash area, as the vault's is
([design-system.md](design-system.md#the-vault)), writes no dump and
stops with the same status. A deliberate `erlang:halt/1` stops the space
with its status, a non-negative number, and writes no dump. Either way the
kernel posts an exit record with the status to the space's fault gate,
where the domain library's fault thread takes it; the status tells a crash
from a halt, and the domain service reads the header and the dump for the
inspector and fires `{domain_down, D, Info}` on the domain pid
([design-system.md](design-system.md#ending-a-domain)). Only that domain
ends. A domain that faults instead (a wild pointer in a NIF, a stack
overflow into a guard page) stops with a fault record and no dump; the
inspector shows its registers and backtrace from the stopped threads.

A domain can fake either kind of end, but it gains nothing by it: it could
equally crash or halt for real, and its end affects no other domain.

**The system domain.** The same path in the system domain, in a
development build, writes its slogan and the start of its dump to the
kernel log, which the kernel's full crash record carries, and then stops
its space; in a release build it writes no slogan and no dump, since the
brief record a release build writes carries no text, and only stops its
space ([design-system.md](design-system.md#the-crash-record)). The
kernel treats the root task's stop outside an ordered shutdown as a fault
and ends the machine by `erx.panic`
([design-kernel.md](design-kernel.md#the-root-task)). In the system
domain, `init:stop/0`, `init:reboot/0` and every deliberate
`erlang:halt/0,1` with a non-negative number, `halt(0)` and `halt(3)`
alike, ask for an ordered shutdown: the system release passes a numeric
halt to the coordinator's one entry as a request for `off`
([design-system.md](design-system.md#shutting-down)). A halt with a
string or `abort` and ERTS's exit on a fatal error take the crash path
above, as OTP tells a numeric halt from the others
(`erts/emulator/beam/bif.c`, `halt_2`). There is nothing to recover:
every domain is a child of the system domain's space and ends with it.

### The C library seam

musl 1.2.6, in erXos's tree as erXos's code, is the C library of every
runtime and native program. It reaches the kernel only through `liberx`:

| musl's need | In erXos |
| --- | --- |
| pages for `malloc` | `erx_vm_reserve` and `erx_vm_commit` on one reserved range |
| threads | `erx_thread_create`, `erx_thread_exit`, umtx; the descriptor found from the thread pointer |
| locks | umtx waits on private memory |
| clocks | the time page |
| entropy (`getrandom`, and `AT_RANDOM`'s 16 bytes, read at start, for musl's stack guard and mallocng's secret) | `erx_entropy_take` |
| standard output and error | descriptors 1 and 2: in a runtime, `erx_output_write`, for C output and for a process with no tty owner, which waits on that owner otherwise ([The console](#the-console-and-standard-io)); in a program, the opens it was started with |
| files and descriptors (`open`, `read`, `write`, `stat`, `getdents`, `getcwd`, `chdir`, `mkdir`, `unlink`, `rename`) | in a program, the descriptor table over pipes and files, each operation a request on the channel to the handler and its bytes in the program's data area ([design-programs.md](design-programs.md#descriptors-and-files)) |
| arguments, environment and working directory | in a runtime, the boot information page; in a program, the startup message |
| `posix_spawn`, `wait`, `kill`, `poll`, pipes, `sigaction`, `mmap` | in a program, the POSIX-lite personality: requests to the handler over the channel, `liberx`'s pipes ([design-pipes.md](design-pipes.md)), the event executor, `liberx`'s signals over vCPU upcalls, and memory objects ([The POSIX-lite personality](design-programs.md#the-posix-lite-personality)) |
| `fork`, the `exec` family, the dynamic linker | in a program, the personality's second tier: `fork` as the session's copy of the sub-space, `exec` as the session replacing the image, and musl's dynamic linker adapted into the loader `erx_exec` to map file objects ([The second tier](design-programs.md#the-second-tier)) |
| abort and exit | `erx_space_stop(ERX_CAP_SELF, status)` after the crash path |
| CPU features (`getauxval` for `AT_HWCAP`, `AT_HWCAP2`) | the boot information page, or a program's argument registers |

musl's Linux system-call layer (`__syscallN` and its 341 `SYS_` numbers) is
deleted, so no Linux system-call number exists in erXos. musl's `fork`
and `exec` over Linux's calls are deleted; the second tier's are written
for erXos over `liberx`, and musl's dynamic linker lives on as the loader,
which maps code only from file objects. Runtimes use no other descriptor than
standard output and error; programs get the POSIX-lite personality's
descriptors, spawn, pipes, `poll` and signals, written for erXos over
`liberx` in musl's tree. String, memory, character, conversion and
formatting functions, mallocng and `libm` stay as upstream
([research](research-c-library.md#musl-126)), apart from the width
tables. Float conversion is not the
C library's: `sys/erxos` owns exact string-to-double and double-to-string
conversion, so float text never depends on which C library is linked.

**One width table.** musl's `wcwidth` reads two tables,
`src/ctype/nonspacing.h` and `src/ctype/wide.h`, which the build
generates instead of keeping musl's copies: the terminal generator
writes them from the width rule of `abi/terminal.txt` and the Unicode
data OTP 29.1.2 carries, Unicode 17.0.0, as it writes the terminal
emulator's table and `erx_width`, which `prim_tty:wcwidth/1` answers from
(edit 38). A character is 0 columns if its general category is `Mn`,
`Me` or `Cf` other than U+00AD, 2 if its East Asian Width is `W` or `F`,
and 1 otherwise ([design-display.md](design-display.md#cells-and-the-grid-state));
a control keeps musl's answer, -1. So a program, the shell's line editor
and the terminal agree on every column by construction. A `libc-test`
case that expects the widths of musl's older Unicode data is a
documented difference, with a test.

**Thread cancellation.** `pthread_cancel` sets the target's cancel flag. On
Linux musl then sends the target `SIGCANCEL`; on erXos the canceller instead
stops the target with `erx_thread_stop`, reads its program counter with
`erx_thread_read`, and, if the target's cancel type is asynchronous or its
program counter lies in `[__cp_begin, __cp_end)`, sets the program counter
to `__cp_cancel` with `erx_thread_write`; it then runs the target again with
`erx_thread_start`. This is musl's own `cancel_handler`
(`musl/src/thread/pthread_cancel.c`) run from the canceller's side, with
the stopped thread's registers standing in for the signal's saved context.
The canceller holds `CONTROL` on its sibling threads, which share its space.
A target asleep in a umtx wait is woken by the stop and the call returns
`ERX_EINTR` ([design-kernel.md](design-kernel.md#execution-model-and-locking)),
which musl's `__syscall_cp_c` turns into cancellation. No futex or umtx
operation of its own is added for this: the stop already ends any blocked
call, and it also reaches a target that spins in an asynchronous cancel
window. A spurious `ERX_EINTR` from a wait outside a cancellation point is
what musl already tolerates from Linux signals: `__wait` re-tests its word
and sleeps again; `__timedwait` is retried by the mutex, read-write lock,
condition variable and `pthread_join` loops; `sem_timedwait` and
`aio_suspend` return `EINTR` to their caller, which POSIX allows for both.
`__timedwait` itself turns `EINTR` into 0 until a signal handler has been
installed. ERTS never calls `pthread_cancel`. The Fiasco backend refuses
`erx_thread_stop` and its siblings with `ERX_ENOTSUP`
(`liberx/backend/core/refused.c`), so on Phase 1 a cancel acts at the
target's next cancellation point, as
[design-fiasco.md](design-fiasco.md) states.

### What ERTS imports

**One list of imports, checked at both links, is what makes the two C libraries
interchangeable under ERTS.** The objects of ERTS, `sys/erxos` and ethread
included, may import from outside themselves only the names in
`sys/erxos/imports.txt`:

* the `liberx` calls ERTS makes, each by name, so that a backend's internal name
  fails the check though the same library defines it;
* ISO C's memory, string, character, conversion, `math.h`, `malloc` family, `abort`
  and `exit`; `gmtime_r`, `localtime_r`, `mktime` and `tzset`; `getpagesize`;
* output through `stdout` and `stderr`;
* the pthreads calls for threads, attributes, mutexes, condition variables,
  read-write locks and keys, and `sched_yield`;
* a short section for each C library of the names its compile emits, such as
  `__errno_location` for musl and `__error` for libSystem.

A name check cannot read an argument, so the list holds no call that is safe only
for some arguments. stdio can name only `stdout` and `stderr`, since `fopen` and
`fdopen` are not listed. `erx_output_write(fd, bytes, length)`, in
`sys/erxos/erx_output.c`, has `write`'s signature and answers `EBADF` for any
descriptor but 1 and 2, and its object alone imports `write` (edit 37). `sysconf` is
off the list: the page size is `getpagesize()`, which takes no argument (edit 40),
`ethr_aux.c:231` is not compiled because both C libraries define
`PTHREAD_STACK_MIN` (`:226`), and edits 30 and 32 and the deleted `erl_poll.c` remove
the rest. A `sysconf(_SC_NPROCESSORS_ONLN)`, which musl answers with 1 where the
seam refuses the affinity call and libSystem with the host's count, fails the check.

`open`, `read`, `close`, `pipe`, `fcntl`, `socket`, `poll`, `select`, `sigaction`,
`fork`, `uname` and `getrusage` are not on it, so `sys/erxos` cannot assume a file
descriptor exists. Stock ERTS assumes it early: `erts_sys_pre_init` spins on
`open("/dev/null")` until it gets a descriptor above 2
(`sys/unix/sys.c:396-398`), which is forever where `open` fails with `ENOSYS`,
and it is where a stock interpreter image stops under the Phase 1 seam. The check
turns that class of stop into a build failure, on a Mac, before anything boots.

`make check-runtime-seam` reads the undefined symbols of the objects with `nm`
before each link, and fails on a name not on the list, naming the object. Then
"what libSystem answers and musl refuses" has no members: neither is asked. The
same check reads the native image's calls to `__erx_syscall` and fails on a
number the seam refuses, except a closed list of pairs of number and musl function
that musl copes with, each with its reason: `mremap` in `realloc`, `__map_file`'s
calls, `exit`'s `ppoll` and `clock_gettime`'s `gettimeofday`. A number the disassembly
cannot read is closed by the name check. An object with an `only_<object>` section of
`imports.txt` is read against that list as well, so a name one object needs, such as
`write` for `erx_output.c` or the `poll` of `erx_stdio_nif.c`'s console device,
reaches no other.

**How each refused call ends.** A probe linked an unmodified interpreter
`beam.smp` against the Phase 1 seam: 60 refused call names, plus an `unknown`
row. That row hides musl's cancellation points, whose number travels through
`__syscall_cp`: `read`, `write`, `close`, `openat`, `pread`, `pwrite`, `connect`,
`accept`, `recv` and `send` and their kin, `ppoll`, `pselect`, `epoll_pwait` and
`nanosleep`, some of which the 60 also name by another route. So the 60 are a
floor. The callers below come from the image's disassembly (direct calls only),
and each verdict from reading the caller. No group needs a new row of the seam.

| Group | Who calls them | `sys/erxos` | Sure? |
| --- | --- | --- | --- |
| **Files**, 24: `chdir`, `close`, `dup`, `dup3`, `faccessat`, `fadvise64`, `fchmodat`, `fchownat`, `fcntl`, `fstat`, `ftruncate`, `getcwd`, `getdents64`, `linkat`, `lseek`, `mkdirat`, `newfstatat`, `openat`, `read`, `readlinkat`, `renameat`, `symlinkat`, `unlinkat`, `utimensat` | `efile_*`; `fd_start`, `spawn_start`, `forker_*`; `erts_poll_*`; `inet_*`, `essio_*`, `esock_*`; `erl_crash_dump_v`, `erts_sys_pre_init`, `sys_tty_reset`; `display_string_2` | **Replaced** for `efile_*`, by `erx_prim_file.c`. **Deleted** with their callers for the rest (edits 26, 34, 35). musl's own: `__map_file` from `tzset` gets `ENOSYS` and musl uses UTC, and the hosted entry sets `TZ=UTC` so both builds agree; the stdio reads and seeks are unreached with no input stream | High |
| **Sockets**, 10: `bind`, `getpeername`, `getsockname`, `getsockopt`, `listen`, `setns`, `setsockopt`, `shutdown`, `socket`, `socketpair` | `inet_drv.c`, `prim_socket_nif.c`, `unix_socket_syncio.c`, `prim_net_nif.c`, `forker_start`; musl's resolver, reached only from those | **Deleted**: the `socket` and `net` NIFs and every driver but erXos's two (edit 26). `prim_inet:open` catches the refused port as `{error, eprotonosupport}` (`prim_inet.erl:103`, `:120`), and `inet_config` then takes the host name `nohost` (`inet_config.erl:223-241`) | High for the C. Medium that `kernel` boots with no socket driver: that path is read, the rest of its start is not |
| **Spawn**, 4: `clone`, `execve`, `pipe2`, `setsid` | `forker_start`, `spawn_start`; `pipe2` also from `erl_sys_args`, `erts_poll_create_pollset`, `erts_sys_is_area_readable` and ethread's `setup_nonblocking_pipe` | **Deleted**, ethread's by edit 31. `erts_sys_is_area_readable`, which only the crash dump asks, answers 0, so a dump leaves out the stacks it cannot prove readable | High |
| **Poll**, 6: `epoll_create1`, `epoll_ctl`, `ppoll`, `timerfd_create`, `timerfd_gettime`, `timerfd_settime` | `erts_poll_*`; musl's `__init_libc`, only for a secure start, which the start block does not ask for; musl's `exit`, whose second caller loops on it until the first ends the machine | **Deleted**, for the event table (edits 3, 22). `select` in `erts_sys_main_thread` and `erts_milli_sleep` is **replaced** by an unbounded and a timed umtx wait on a private word | High. The second `exit` caller spins instead of sleeping, for a moment, on the way to the end |
| **Signals**, 2: `rt_sigaction`, `setitimer` | `sys_signal`, `erts_set_signal`, `init_break_handler`, `sys_init_suspend_handler`, `erts_sys_unix_later_init`; `alarm` in the crash path | **Deleted**. `os:set_signal/2` is `badarg`; only `prim_tty_sighandler`, on the terminal path erXos does not take, calls it (`prim_tty_sighandler.erl:29-30`) | High |
| **Memory**, 3: `madvise`, `mlockall`, `mremap` | `erts_mem_discard` from `abandon_carrier` and `mbc_free`; `erts_alloc_init`; `erts_mremap` and mallocng's `realloc` | **Deleted**: the cross-compile file pins `HAVE_MADVISE` and `HAVE_MLOCKALL` off, which leaves `erts_mem_discard` empty and `+Mlp` refused; edit 19 removes `os_mremap`, so `erts_mremap` shrinks in place or moves a segment by copying it. mallocng copies when `mremap` fails (`realloc.c:33-35`) | High. Discarded carrier pages stay committed: a memory cost, not a fault |
| **Information**, 11: `clock_getres`, `getpriority`, `getrlimit`, `getrusage`, `gettimeofday`, `prlimit64`, `sched_getaffinity`, `sched_setscheduler`, `setpriority`, `sysinfo`, `uname` | `sys_init_time`; `nice` in the crash path; `sysconf` for limits from `erts_poll_init` and `inet_drv`; `erts_runtime_elapsed_both`; `clock_gettime`'s own fallback; `erts_cpu_info_update`; `pthread_create` with an explicit policy, which ethread never sets; `init_get_monotonic_time`, `os_flavor`, `os_version` | **Replaced**: time by the time page (edit 20), CPU counts by the page (edit 32), CPU time by the group's usage (edit 33), the clock check gone (edit 30), `os_flavor` and `os_version` by `abi/erx_abi.txt`'s name and release, the ones `uname(1)` writes. **Unreached**: `gettimeofday`, `sched_setscheduler`, `sysinfo`, and the limits once their callers are gone | High, with two traps closed by name: stock `erts_runtime_elapsed_both` ends the runtime when `getrusage` fails (`erl_time_sup.c:1434`), and `sysconf(_SC_NPROCESSORS_ONLN)` silently answers 1 when `sched_getaffinity` is refused (`musl/src/conf/sysconf.c:204-209`) |

What a read cannot settle, and what settles it:

* **A call through a function pointer** is invisible to the disassembly above. The
  import check closes it by name at link, and any remaining number shows at the `default:` of `__erx_syscall`, which a
  temporary trace there shows.
* **Which of OTP's suites need `statistics(runtime)`.** Of `kernel` and `stdlib`,
  `dist_util` alone calls it, and the suites are unread. Of the `compiler` suites, only `inline_SUITE`'s
  `smith` calls it, to time itself, and fails with `notsup` on the hosted runtime. A `notsup` that the oracle comparison shows to
  matter gets a body in the Fiasco backend, from `l4_thread_stats_time`.
* **The contents of `imports.txt`.** The categories above come from reading ERTS;
  the names come from the first link.

### liberx

`liberx` is the library through which every runtime and native program
reaches the kernel, and the only code that may issue a kernel call
([design-kernel.md](design-kernel.md#chokepoint-checks)). It has five
layers:

* **Calls**, generated from `abi/erx_abi.txt`: one C function per kernel
  call, and per backend an implementation. Every argument of a call is a
  value, in one of three places: a capability, number or flag in the
  call's registers; a field of a request with more fields than the
  registers carry, in the calling thread's UTCB, which the caller fills
  through the generated UTCB accessors before the call; or a request
  larger than the UTCB, in a **memory window**, a capability to a memory
  object the caller holds and fills, with an offset and a length, which
  the kernel reads and writes through its own mapping of the object
  (`erx_window_read`, `erx_window_write`). Results come back
  in the result registers and the UTCB. An address a call reserves or maps
  is a number the kernel writes into page tables, never one it reads
  through, so no stub takes or passes a pointer for the kernel to
  dereference, and the kernel never reads or writes a domain's memory at
  an address the domain supplied
  ([design-kernel.md](design-kernel.md#calling-convention-and-status-codes)).
  The `erx` backend is a trap stub per call, in the system-call
  convention of the architecture's `abi/arch/<arch>.txt`.
  The `fiasco` backend maps each call onto the near-stock Fiasco's
  invocations from user mode, and refuses what Fiasco cannot offer
  ([design-fiasco.md](design-fiasco.md)).
  The `hosted` backend implements the interface inside a macOS process:
  spaces are the process, threads are pthreads, memory objects are
  `mmap`ped regions, umtx waits are `os_sync_wait_on_address`, groups and
  parking are condition variables with the same epoch protocol, and
  quotas are accounted but enforced only by a watchdog thread.
* **Lanes and the funnel**: `erx_lane`, the producer's and consumer's
  sides of a lane over its ring and reader page, with `erx_lane_take` as the only reader of a ring, and
  `erx_funnel_asm`, the pure assembly of a frame from the parts a take
  returns; a lane has one consumer by construction, the lane port's
  input task, however many executors answer its bell
  ([design-domains.md](design-domains.md#the-peer)); `erx_funnel`, the
  structural and authority validation of a frame against a lane's peer
  and an export lookup the
  caller supplies, in a frame mode for connections and a channel mode for
  programs; and `erx_etf`, an encoder and decoder of the frame grammar
  with the funnel's limits, for native code on a channel
  ([design-domains.md](design-domains.md#the-funnel)). The funnel is one
  C17 library, linked by ERTS and by every program and shim, fuzzed and
  checked differentially against `binary_to_term/1`.
* **Devices**: the DMA envelope, which sequences registers, cache
  maintenance, descriptors and interrupt acknowledgement in their one
  valid order with a device's generated register accessors, and whose
  Erlang face is the device NIF ([The device NIF](#the-device-nif)).
* **The system layer**: the root-task entry and the domain library,
  linked only into the system image, which the system domain runs,
  C17 under the kernel-construction rules
  ([The root-task entry](#the-root-task-entry)).
* **Programs**: the loader (`erx_elf_plan`, `erx_exec`), the channel
  client, the descriptor table and its objects, the startup message, the
  event executor, the signal machine, and the POSIX-lite personality
  ([Native programs](design-programs.md)).

### The root-task entry

The kernel starts one user-mode task, the system domain, on the root
entry point of the system image for a full boot or the native C17
root-entry image for a development partial boot, with the root capabilities at
well-known slots of its table and the machine page mapped
([design-kernel.md](design-kernel.md#the-root-task)). The entry is
`liberx`'s `erx_root_main`, in the system layer. Everything it does
before ERTS starts, the sealing secret's derivation and the end of the
device secret among it, is the system domain's bootstrap, which
[design-system.md](design-system.md#the-root-task) defines, in order,
with its tests.

What the runtime sees of it is a domain's start like any other. The
entry's own thread becomes ERTS's main thread on a boot information page
in the layout every domain receives ([Data model](#data-model)), flagged
`ERX_BOOT_ROOT`, with domain id 4, the node name `system@<host>` and
`system` as its runtime group, and
continued by the root capabilities in the page's root extension, which
only this page has; by then the system domain's space maps neither the
device-secret page nor the sealing page. So ERTS's start-up is one code
path in every domain. The first worker belongs to `system` from creation;
the root entry's fault worker and every executor and worker ERTS creates,
including the executors running the watchdog, belong to that same group. The root
capabilities name that group for resource policy; runtime startup never
migrates a thread between groups. There is no separate runtime quota
beneath the aggregate system grant.
ERTS boots the system release: the domain service,
the device service, the drivers, storage, the network, the vault, the
console, login.

**The domain library** is the C that creates, inspects and ends domains,
called from the domain service through the `erx_domain_lib` NIFs; its
entries, each a plan validated whole before anything is applied, and
the rules they keep are
[design-system.md](design-system.md#the-domain-library)'s. What the
runtime sees of it: the NIFs are dirty CPU NIFs, long, since a creation
makes many kernel calls, but never waiting, so they run on executors and
block no scheduler; and a domain's faults and ends arrive at the
library's fault thread, which serves the fault gate every domain names
and reports `{domain_ended, Id, End, Record}` to the domain service
([design-system.md](design-system.md#ending-a-domain)), while the
runtime's gate worker serves only the fault gate of the system domain's
own sub-spaces, as in every domain ([The event table](#the-event-table)).

**The watchdog.** The kernel keeps one watchdog, configured by
`erx.watchdog=P,D,B`, which it arms with the boot deadline `B` when it
starts the root task and which the system domain pets with
`erx_watchdog_pet`, each pet setting the deadline `D` ahead; a missed
deadline ends the machine as a fault would, by `erx.panic`
([design-kernel.md](design-kernel.md#the-watchdog)). `erx_watchdog`, a
process at priority `max` of the system release's `kernel`, makes a
liveness call each period `P` to every service the system configuration
lists for it, the domain service and the device service at least, and
calls the watchdog NIF from a normal scheduler only once each has
answered within the period, so a pet proves that ERTS's schedulers run,
its timers fire and those services serve. A service that does not answer
is killed, its supervisor restarts it, and the pet follows its first
answer; a runtime that cannot run the watchdog process, or a service
that never answers again, misses the deadline
([design-system.md](design-system.md#boot)). In a partial boot, which a
development manifest asks for in a field the root-task entry reads, no
ERTS runs, and the root-task entry pets the watchdog from its own thread
at the period `P`. In deterministic mode the watchdog is off and the
process is not started.

### Native programs

A native program runs in a sub-space of its session's domain, with musl
and `liberx`'s POSIX-lite personality as its C library; how programs
start, inherit, signal one another and end, and the personality itself,
are [design-programs.md](design-programs.md). The runtime takes part in
three places: the program driver ([Programs as ports](#programs-as-ports)),
the pipe NIF ([The console and standard I/O](#the-console-and-standard-io)),
and the **command image**, the interpreter image in **program mode**,
running the command shell's release in a command domain that the system
domain creates for the session and introduces to it
([design-programs.md](design-programs.md#what-a-program-can-start)).
In program mode the runtime boots no system services and no shell of its
own. Its one permanent process, the **run server**, serves the command
domain until the domain ends, which happens when the program's handler
exits ([design-programs.md](design-programs.md#what-a-program-can-start));
the runtime never halts by itself, and a crash of the run server halts it
and so ends the domain. Every message the run server acts on comes from
the session's domain, the domain of the handler its arguments name, so it
takes the envelope `{erx_origin, D, Msg}` off only when `D` is that
domain, and only for its own two shapes, which the program protocol's ABI
file declares beside the startup message and the generated validator
checks ([design-domains.md](design-domains.md#the-peer), D18); any other
message reaches it as an unknown one and is dropped:

* `{erx_start, 1, Start, Relay}`, which the stream relay `Relay` sends for
  each Erlang command or `rc` script the program starts. `Start` is the
  program's startup message
  ([design-programs.md](design-programs.md#the-startup-message)) with its
  streams relayed: each descriptor is `{relayed, read}`, `{relayed,
  write}`, `{relayed, read_write}`, `{relayed, write, tty}` or `null`,
  the mode the stream relay's own end or open allows, and `tty` when
  that open is of the session's terminal, which the ABI file declares
  beside the startup message and the validator checks
  ([design-programs.md](design-programs.md#the-startup-message)). `Relay` must be a pid of `D` by
  `erx:owner/1`, since the answers go to it. The server makes a new alias for the run,
  spawns the run with `erx_job:spawn/1`, so under a new tag that neither
  the server nor any other run carries ([Scheduling](#scheduling)),
  monitors it, and answers `Relay` `{erx_run, Alias, Run}`, `Run` the
  run's pid. The run builds the namespace, facets and standard streams
  `Start` names and runs either `rc` with a script or one Erlang command
  with exactly those capabilities in its context, and exits with its
  status as its reason: the command's result or `rc`'s `$status`. A
  read of a stream named `write` never leaves the domain: `erx_cmd`
  answers it itself and ends the command with status `ebadf`, which is
  how a command there that reads a terminal on its standard input ends,
  the stream relay's open of the terminal being a write-only one
  ([design-programs.md](design-programs.md#what-a-program-can-start)). A
  stream named `{relayed, write, tty}` is the terminal to
  `erx_cmd:isatty/2`, so a command there that shows names, as `ls`
  does, hides the characters that do not print as it does at the
  session's own terminal and sends no file name's escape sequences to
  the operator's terminal; `erx_cmd:columns/1` and `erx_cmd:rows/1` there
  answer `COLUMNS` and `LINES` from `Start`'s environment, else
  `unknown`, and the terminal calls `erx_cmd:tty/2` and `watch/1` answer
  `{error, enotty}`, since no terminal call reaches the terminal from a
  command domain. A
  `Start` the validator refuses, which only a bug in the session can
  produce, is answered `{erx_run_refused, Reason}` and runs nothing.
* `{erx_job, Action}`, taken only at a run's alias, so only from the one
  process that alias was handed to, that run's relay, and only for that
  run: `pause` marks the run's tag `stopped`, `resume` marks it
  `running`, and `{signal, S}` with an ending signal marks it `{ending,
  S}`, so the run exits with `S`'s name as its reason. At any other name
  `erx_job` is an unknown message.

The relay monitors `Run` and makes the reason of its `'DOWN'` the
command's exit status, so a run that a crash of the run server cuts
short gives the reason the domain's end gave its `'DOWN'`. When a run ends, the server marks its tag `{ending,
run_ended}`, so no process the run spawned outlives it, and drops its
alias, after which a late `erx_job` for it is an unknown message. Runs
are independent: two `popen`s of one program give two runs at once, each
under its own tag and alias, so a job action for one never reaches the
other. The
interpreter image keeps a command domain out of the JIT spaces, so a
command domain makes no code, as no program does.

### Hosted mode

Every runtime image, the system services and native programs build for
macOS against `liberx`'s hosted backend, as one process per domain or
all domains in one process. They run under ASan, UBSan and TSan and under `lldb`, with
OTP's suites and erXos's own, for fast iteration. QEMU remains
authoritative: a test that passes only hosted is not a pass.

**A hosted runtime links macOS's libSystem, not musl.** A macOS process owns its
thread pointer register and needs libSystem for `pthread_create` and the
sanitizers, and musl finds its thread descriptor through that register, so a
second C library in the process is not on offer. musl's seam is under ERTS only
natively. `sys/erxos` sits directly on `liberx` on both backends.

**Nothing in `sys/erxos` differs between backends.** It is the same list of
files with no conditional on the backend, and a source check fails on one naming
`__APPLE__`, `__DARWIN__`, `__linux__` or a backend. What must differ lies below
or beside it, in a closed set of places, and anything else that differs is a bug:

| What differs | Where | Why it stays there |
| --- | --- | --- |
| Who fills the boot information page and calls `erx_runtime_main` | the entry: `liberx/backend/fiasco/runtime_entry.c` and `runtime_main.c`, `liberx/backend/hosted/start.c` | ERTS's start reads only the page ([design-fiasco.md](design-fiasco.md#boot-information)) |
| The bodies of `liberx`'s calls | `liberx/backend/fiasco`, `liberx/backend/hosted` | one function API, one test set, the differences listed in [The hosted backend](design-fiasco.md#the-hosted-backend) |
| The C library under the import list | musl, libSystem | [What ERTS imports](#what-erts-imports) checks both links against one list |
| The console's driver process and its NIF | `erx_stdio_nif`, in the hosted image's static NIF list | [The console and standard I/O](#the-console-and-standard-io) |
| Compile and link lines, and configure's answers about the C library | one cross-compile file per target | below |

**The hosted build is a second cross target.** Configure runs in cross mode on both,
for `aarch64-unknown-erxos` and for `aarch64-hosted-erxos`, whose compiler targets
macOS, so `host_os` is `erxos` in both and none of `erts/configure.ac`'s `darwin*`
cases apply; `ERLANG_OSTYPE` is `erxos` from one new case at `configure.ac:911-913`.
Each target's cross-compile file gives the compiler, flags and libraries and pins
the same answers. `make check-runtime-seam` compares the two `config.h` and
`ethread_header_config.h` files, and fails on a difference outside a short list,
each entry with its reason.

Cross mode means configure runs no test program, so each answer it cannot find
by linking comes from an `erl_xcomp_` value in the cross-compile file. On the
hosted target `otp/xcomp/erl-xcomp-aarch64-hosted-erxos.conf` names the compiler,
the SDK as the system root and the hosted `liberx` archive in `LIBS`, and selects
OTP's built-in zlib, so both targets build the same zlib.

### The build

The top-level `Makefile` and `tools/erx` are erXos's build. They invoke
ERTS's machinery through one entry point per build, `tools/erx build
runtime` for the interpreter build, which links the system image and the
interpreter image, and `tools/erx build jit-runtime` for the BeamAsm
image, each of which runs OTP's `configure` with the
`aarch64-unknown-erxos` target and the build's cross-compilation file,
the JIT disabled for the interpreter build and enabled for the BeamAsm
build, then OTP's `make`. The interpreter build makes the emulator, the
preloaded modules and the applications erXos ships; the BeamAsm build
makes only its emulator, `FLAVOR=jit`, with the preloaded modules it
embeds, in a private copy of its own, and takes musl, `liberx` and the
release's beams, which are the same bytes for both images, from the
interpreter build. Before it, libc++ and
libc++abi are built with CMake from the pinned llvm-project source, of
which the fetch extracts only the directories its runtimes build reads,
against the same musl headers, and BeamAsm's C++ compiles with their
headers first. ERTS's Perl generators run as part of both. The outputs
are the three runtime images, each a static position-independent
executable that the packer turns into a boot-image entry with a
manifest, the BeamAsm image's alone marked `ERX_IMAGE_JIT`, and the
hosted executables. The system image and the interpreter image differ
only by their static NIF tables and the objects those NIFs pull in
([design-crypto.md](design-crypto.md#three-runtime-images-and-openssl-in-two-of-them)).
An image that carries no domain release carries no
BeamAsm image and does not build it. A build check fails when the
system or interpreter image links a symbol of BeamAsm, asmjit, libc++ or
libc++abi, and when the BeamAsm image links neither BeamAsm nor asmjit.
The system image's link list names no `libcrypto` and no table or
archive of `crypto`'s NIFs, and each image's link names its one static
NIF table, since `libbeam.a` holds none.
Erlang code
is compiled with the host OTP's `erlc` of the same release, built from the
pinned tarball ([design.md](design.md#build-and-toolchain)), which is also where
OTP's cross build finds `yielding_c_fun`. The build runs in a private copy under
`build/runtime`, because OTP's make writes into its source tree.

It builds `erts/emulator` and each application directly, not through OTP's
top-level `emulator`, `libs` and `start_scripts` targets. Those reach parts the
import leaves out: every program of `erts/etc`, `erlexec` included, includes `ei.h`
from `lib/erl_interface`, `lib/tools` includes `public_key.hrl`, and
`erts/start_scripts` reads `lib/os_mon/vsn.mk`. The runtime is started without
`erlexec`. On the hosted target the emulator is `bin/aarch64-hosted-erxos/beam.emu`.

## Interfaces

### The adapter

The adapter lives in `otp/erts/emulator/sys/erxos/` and is the only part of
ERTS that includes a `liberx` header. Its safe-point logic is a pure
function, built and tested on the host; the scheduler calls a thin effect
layer around it:

```c
/* What an executor saw at a safe point. */
typedef struct erx_rt_seen {
	uint32_t	ready;		/* IRQ objects on the group's ready list */
	uint32_t	cap_seq;	/* capacity sequence in the status area */
	uint32_t	cap_mcpu;	/* capacity in milli-CPUs */
	uint32_t	acted_seq;	/* capacity sequence last acted on */
	uint32_t	online;		/* normal schedulers online */
	uint32_t	limit;		/* schedulers_online as Erlang code set it */
	uint32_t	total;		/* normal schedulers created */
	erx_urgency_t	published;	/* urgency in this executor's control line */
	erx_urgency_t	wanted;		/* urgency of the most urgent work it holds */
} erx_rt_seen_t;

/* What to do about it, in the order listed. */
typedef struct erx_rt_plan {
	bool		take_ready;	/* take the group's ready list and dispatch
					 * each label through the event table */
	bool		set_online;
	uint32_t	online;		/* if set_online: in 1 .. min(limit, total) */
	uint32_t	acted_seq;	/* the sequence this plan acts on */
	bool		publish;
	erx_urgency_t	urgency;	/* if publish */
} erx_rt_plan_t;

erx_rt_plan_t	erx_rt_decide(const erx_rt_seen_t *seen);

void		erx_rt_safe_point(struct erx_rt_exec *x);
erx_status_t	erx_rt_park(struct erx_rt_exec *x, erx_time_t deadline);
void		erx_rt_wake(uint8_t slot);
void		erx_rt_defer_enter(struct erx_rt_exec *x);
void		erx_rt_defer_leave(struct erx_rt_exec *x);

/* The event table. */
typedef enum erx_sink_kind { ERX_SINK_PORT = 1, ERX_SINK_PROCESS } erx_sink_kind_t;
uint32_t	erx_event_register_port(Eterm port_id);
uint32_t	erx_event_register_process(Eterm pid, Eterm message);
void		erx_event_unregister(uint32_t label);
```

* `erx_rt_decide` reads nothing but its argument. It takes the ready list
  when `ready` is not zero; its plan's `online` is the capacity rounded up
  to whole CPUs, clamped to `1 .. min(limit, total)`; it publishes when
  `wanted` differs from `published`. It is total over its input.
* `erx_rt_safe_point` gathers an `erx_rt_seen_t` with one load of each
  status field, calls `erx_rt_decide`, and applies the plan. It is called
  only from `erts_schedule` and before parking, with no lock held (R1).
* `erx_rt_park` returns `ERX_OK` when woken or when an epoch had moved, and
  `ERX_ETIMEDOUT` at the deadline. The caller has already run thread
  progress's `prepare_wait` and runs `finalize_wait` after it.
* `erx_rt_wake` is `erx_executor_wake` for a slot of the caller's own group;
  it is called only when the target's sleep flags say it is parked or
  about to park.
* `erx_rt_defer_enter` and `erx_rt_defer_leave` nest; `leave` at depth zero
  checks `yield_req` and yields if set. Both are inline stores into the
  caller's own control line, and do nothing when the group lacks
  `ERX_GROUP_DEFER`.
* The event table's registration returns the label to bind an IRQ object
  with; a port's entry goes when the port closes and a process's when the
  process exits, which the table monitors, and `erx_event_unregister`
  removes one early.

### The liberx interface

`liberx` is a static library in `liberx/`, linked into every program that
runs on erXos. Its interface:

* **Kernel calls**, generated from `abi/erx_abi.txt`: `erx_<call>(...)`,
  one function per call, taking values alone, with a request larger than
  the registers in the caller's UTCB, filled through the generated UTCB
  accessors, or in a memory window named by capability, offset and
  length. A call without results returns its `erx_status_t`; a call with
  results returns them by value, in a structure the generator defines for
  the call, whose first field is the status, read from the result
  registers and the caller's UTCB. A generated stub never takes a pointer
  parameter, which the generator checks. They keep no state, allocate
  nothing, set no `errno`, and may be called from any thread. Contextual
  error translation is generated for the program/service consumers that
  need it, outside these raw stubs
  ([design-generation.md](design-generation.md#inspection-and-diagnostics)). The
  generated header also defines every status code, right, flag, limit and
  shared layout, the UTCB's included.
* **Boot information**: `const erx_boot_info_t *erx_boot_info(void)`,
  validated once at start-up (version, ABI version, offsets and lengths
  inside the page); a page that fails ends the program with a diagnostic
  on the debug log. ERTS reads this page and never `argv` or `environ`:
  `erx_runtime_main`, `sys/erxos`'s entry on every backend, takes no
  arguments.
* **Shared memory access**: `erx_shared_load_u8`, `erx_shared_load_u32`,
  `erx_shared_load_u64` and their store counterparts for the group's
  shared areas and the UTCB, the same accessors the kernel uses on memory
  user mode can write, and `erx_shm_copy` for a lane's or pipe's pages.
* **Lanes**: `erx_lane_put(writer, item, &put)`, which writes what fits
  of one record, its header and as much of its body as the room past the
  item's reserve holds, and the rest on later calls, and reports it done
  or short; `erx_lane_take(reader, buf, max, &part)`, which copies the
  next part of a record out or reports none. Each, after its store of its
  own position, executes a full fence, reads once the position the peer
  published, `wake` in its reader page or `need` in its ring header, and
  reports in `ring` that its store crossed it, so the caller rings the
  peer's bell. `erx_lane_put_armed` and `erx_lane_take_armed` first
  publish the position the caller waits for, in its own page alone, then
  fence and look once more, so a short or empty answer from them means
  the peer will ring
  ([design-domains.md](design-domains.md#connections)).
* **The funnel**: `erx_funnel_check(frame, len, peer, mode, lookup, ctx,
  &verdict)`, pure over the copied frame and the lookups it makes; the
  verdict is accepted, unheld with the operation and target, or malformed
  with a reason code. `erx_etf` encodes and decodes terms of the grammar.
* **Devices**: the DMA envelope and generated register accessors
  ([design-system.md](design-system.md#devices)).
* **The system layer**: `erx_root_main`, the root-task entry, and the
  domain library's entries, each a plan then an application
  ([design-system.md](design-system.md#the-domain-library)).
* **Programs**: the POSIX-lite personality under musl, the channel client,
  the loader, the event executor and the signal machine
  ([Native programs](design-programs.md)), and the
  descriptor table's file objects ([design-files.md](design-files.md)).

### Erlang-visible behaviour

Everything not listed behaves as stock OTP 29.1.2.

| Function | In erXos |
| --- | --- |
| `os:type/0` | `{unix, erxos}`, so `filename` and every module that keys on the OS family treat paths as POSIX |
| `os:version/0` | erXos's version as `{Major, Minor, Release}` |
| `os:getpid/0` | the domain id, as a decimal string |
| `erlang:pid_to_list/1`, `erlang:port_to_list/1`, `erlang:ref_to_list/1`, `list_to_pid/1`, `list_to_port/1`, `list_to_ref/1`, and pids, ports and references printed by `io` and `io_lib` | `<D.N.S>`, `#Port<D.N>` and `#Ref<D.a.b.c.d>` with the owner's domain id, the creation of its node, local ones included, where stock OTP prints 0 for its own node and the node name's atom index for another; the one documented difference in a node's identity ([Connections in ERTS](#connections-in-erts), [design-domains.md](design-domains.md#domain-ids-pids-and-references)) |
| `os:cmd/1`, `open_port({spawn, _}, _)`, `open_port({spawn_executable, _}, _)`, `open_port({fd, _, _}, _)` | `badarg`, which `os:cmd` raises with the cause `{open_port, badarg}`: ports wrap no operating-system process or descriptor; a program is a port a session's command server opens through `erx_program` ([Programs as ports](#programs-as-ports)) |
| `open_port({spawn_driver, Name}, _)` | only the linked-in drivers: `erx_lane` and `erx_program`, which `erx_connections` and `erx_program` open, and `ram_file_drv`, which `ram_file` opens; any other name is `badarg` |
| `os:getenv/0,1`, `os:putenv/2` | an environment per domain, initialised from the domain's specification |
| `os:set_signal/2` | `badarg`; there are no UNIX signals |
| `erlang:system_info(emu_flavor)` | `emu` in a domain that runs the system or interpreter image, the system domain and command domains among them; `jit` in one that runs the BeamAsm image |
| `erlang:system_info(schedulers)` | the normal schedulers created: the domain's effective grant's rate in whole CPUs, rounded up, at most 32 ([CPUs and threads](#cpus-and-threads)) |
| `erlang:system_info(schedulers_online)` | on erXos's kernel follows the group's capacity, rounded up, within the limit Erlang code set; on Fiasco, which publishes no capacity, every scheduler unless Erlang code lowered the limit |
| `erlang:system_flag(schedulers_online, N)` | sets the limit and returns the previous value online; the value online is then the lower of the limit and the capacity; an `N` above `schedulers` is `badarg`, as in stock ERTS |
| `erlang:system_info(logical_processors)`, `logical_processors_online`, `logical_processors_available` | each the CPU count of the domain's effective cpuset, where stock ERTS gives the machine's for the first two; the machine's CPUs are `/proc`'s ([CPUs and threads](#cpus-and-threads)) |
| `erlang:system_flag(scheduler_bind_type, _)` | raises `notsup`, as ERTS does where binding is unsupported; each executor runs at its seat ([CPUs and threads](#cpus-and-threads)) |
| `erlang:halt/0,1` with a number | the domain stops itself with the status; in the system domain, the machine shuts down by an ordered end, whatever the status ([Crash handling](#crash-handling)) |
| `erlang:halt/1` with a string or `abort` | a crash dump with that slogan, then the domain stops; in the system domain, the crash path ([Crash handling](#crash-handling)) |
| `erlang:load_nif/2`, `erl_ddll` | only NIFs linked into the domain's runtime image; any other load is refused by `erl_erxos_sys_ddll.c`, which reaches no dynamic linker, with `{error, {load_failed, Text}}` and `{error, no_ddll_available}` |
| `code:load_binary/3`, `erlang:load_module/2` in the system domain | `{error, not_installed}` unless the module is installed storage ([Code in the system domain](#code-in-the-system-domain)) |
| `file`, `prim_file` | the release file system read-only at `/`, EROFS images read-only where a release mounts them, a RAM file system at `/tmp` ([Files](#files)) |
| `gen_tcp`, `gen_udp`, `inet`, `socket`, `net` | served by the network service through the domain's grant of it ([design-network-stack.md](design-network-stack.md#the-interface-towards-erlang-programs)): `gen_tcp`, `gen_udp` and `inet` reach it through the `erx` socket backend, `erx_gen_tcp` and `erx_gen_udp`, which is the default `inet_backend` (edit 54); `socket` and `net` through an Erlang `prim_socket` speaking the same protocol, and until that lands `socket:open` answers `{error, enotsup}`, a documented difference with a test; without a grant, `{error, eacces}`, as POSIX's `socket` answers a refused protocol; where stock's result depends on Linux beneath it, FreeBSD's, each a documented difference with a test |
| `gen_sctp` | `{error, enotsup}`: the network stack has no SCTP |
| `io:get_line`, `io:get_chars`, `io:get_password`, `io:read`, `io:fread` and every other input request, and `io:setopts`, sent to a command shell's group, the group leader of the commands it runs, by any process but that shell | `{error, enotsup}`, where stock's group would read the terminal: a command reads its standard input through `erx_cmd` (edit 74, [design-shell.md](design-shell.md#compatibility-and-migration)); in the Erlang shell, `erl`, they read as on stock |
| `{requests, Reqs}` sent to any group, `Reqs` holding an input request or a `setopts` | `{error, request}`, where stock's group exits with `case_clause` and takes its shell with it (edit 74) |
| `node/0`, `node/1`, `nodes/0,1`, `erlang:system_info(creation)` | stock semantics: the domain is the node `<id>@<host>` with its domain id as creation, a pid's node is its domain's, and `nodes()` lists the domains this domain is connected to ([Connections in ERTS](#connections-in-erts)) |
| distribution | `net_kernel` runs in every domain with the `erx` carrier, no port mapper and no cookie; a send, link, monitor or spawn toward a domain this domain has no connection with asks the system domain for an introduction, which it makes for a domain the caller may load code into, and otherwise behaves as toward a node that cannot be reached, since `erx_dist` makes no connection of its own ([design-root-session.md](design-root-session.md#connections-on-demand-the-carrier-asks)); `monitor_node/2`, `net_kernel:monitor_nodes/1` and `erlang:disconnect_node/1` keep their stock semantics; an exposed domain reaches other machines over the network service under the same name ([design-domains.md](design-domains.md#domain-ids-pids-and-references)) |
| `net_ticktime`, `net_kernel:set_net_ticktime/1,2`, the `net_tick_timeout` reason | a connection between domains has no tick supervision: the carrier reports no ticks, `net_kernel`'s tick timer does not apply to it, and a peer silent past `net_ticktime`, or starved of CPU that long, stays connected ([Connections in ERTS](#connections-in-erts)); the settings keep their stock meaning for the connections of other carriers |
| `rpc:call/4,5`, `rpc:cast/4`, `rpc:multicall`, `rpc:async_call/4`, `erpc` | work toward a domain where the caller may spawn, since they run through `spawn_request`, which the frame grammar carries; toward any other domain the call fails as a spawn into it does, with `noconnection` |
| `net_adm:ping/1` toward a node of the machine | after `net_kernel:connect_node/1`, `pong` when the node is `node()` or in `nodes()`, `pang` otherwise, from that list alone: no call to the peer's `net_kernel` and no disconnect, and `pong` grants no spawn (edit 28). `erlang:disconnect_node/1` of the system domain's node keeps its meaning: the domain's system connection ends, and with it the domain |
| `rpc:block_call/4,5`, `rpc:abcast/2,3`, `rpc:sbcast/2,3`, `rpc:server_call/4`, `rpc:multi_server_call/2,3` toward another domain | they address a registered name (`rex` or the caller's), which never crosses a domain: `block_call` returns `{badrpc, {'EXIT', {noproc, _}}}`; `abcast` writes no frame; `sbcast` and `multi_server_call` list the domain among the bad nodes; `server_call` returns `{error, nodedown}` ([design-domains.md](design-domains.md#compatibility-and-migration)) |
| `global`, `pg` | see only the local node: neither spans domains, by design. A name registry shared across domains would let any domain register or join any name, so a send to a registered name (`REG_SEND`) is outside the frame grammar ([design-domains.md](design-domains.md#the-funnel)): `{Name, Node} ! Msg` toward another domain is dropped at the sender, and `monitor(process, {Name, Node})` gets a `DOWN` with reason `noproc` at once. A name one domain offers another is an export its owner's runtime writes ([design-domains.md](design-domains.md#exports)). `kernel`'s `connect_all` is `false` in every erXos release, so `global` attempts no fully connected network and disconnects no node |
| a message larger than the connection's lane allows | `system_limit` from the send, ERTS's own too-large path |
| `erlang:send/3` with `[nosuspend, notify]` | added: the option `notify`, valid only with `nosuspend` toward another node; a send refused as busy returns `nosuspend` as stock does, and the sender then receives `{erx_lane_ready, Node}` once, when the queue stops being busy or the connection ends (edit 67, [Connections in ERTS](#connections-in-erts)) |
| `erx:export/3` | added: `erx:export(Name, Rights, Peer)` sets what a peer holds on one of the calling domain's own names, a pid or alias of the domain or the domain itself, to exactly `Rights`, widening or narrowing; only the owner grants, and an encode gives a peer `send` alone ([Connections in ERTS](#connections-in-erts)) |
| a message from another domain | arrives as `{erx_origin, D, Msg}`, `D` the lane's peer, in every process (edit 16); `gen` takes call replies in their envelopes (edit 58); io sends no request or reply to another domain of this machine on its own, since no group leader is of another domain of this machine (edit 83); an io message sent there explicitly arrives enveloped, which stock io does not accept; and `sys` takes nothing apart ([design-domains.md](design-domains.md#the-peer)) |
| `erx:owner/1` | added: the domain id a pid, reference or port carries, its creation ([design-domains.md](design-domains.md#erlang-interface)) |
| `erx:limits/0` | added: the `max_frame`, `max_message_heap` and `funnel_depth` the calling domain's runtime enforces, from the limit record it installed at its start, read through the BIF `erx_dist:limits/0` ([design-domains.md](design-domains.md#erlang-interface)) |
| `erx_dist:supervised/0` | added: `true` when the boot page carries the `supervised` flag, which the domain library sets from the plan's restart, for a configured domain whose row allows a restart or a created domain whose specification's restart is `permanent` or `transient`, and `false` otherwise; the code server reads it to decide whether to wait for its start load ([design-live.md](design-live.md#the-code-server)) |
| `erx_dist:data_format/0` | added: `true` when the boot page carries the `data_format` flag, which the root sets under `erx.data=format` and the domain library passes to every domain, and `false` otherwise; only the data partition's mount step reads it, and then formats a partition whose volume its checks refuse ([design-storage.md](design-storage.md#the-first-boot)) |
| `{erx_serve, any}` | added: a start option of `gen_server` and `gen_statem`, `{erx_serve, own}` the default; with `any` the server takes calls and casts from other domains (edit 59) ([design-domains.md](design-domains.md#erlang-interface)) |
| `erx_program:start/1`, `send/2`, `install/2`, `pause/1`, `resume/1`, `stop/3`, `fork/2`, `exec/2`, and `{Port, {exit_status, N}}`, `{erx_channel, Port, Request}`, `{erx_channel_room, Port}` | added: the program driver's interface ([Programs as ports](#programs-as-ports)) |
| `erx_device` | added: the device NIF ([The device NIF](#the-device-nif)) |
| a NIF that blocks on a normal or dirty CPU scheduler | the blocking call fails with `ERX_EWOULDBLOCK`, which the NIF reports as an error ([NIFs and blocking](#nifs-and-blocking)) |

### Configuration

A domain's runtime takes its arguments from its specification through the
boot information page, as `erl_start` reads them: emulator flags, `--`, then
`init`'s arguments. There is no `erlexec`. Its conversion (`+` rewritten to `-`
and emulator flags gathered ahead of the `--`, `erlexec.c:943-965`; `-root`,
`-bindir` and `-progname` placed after it, `:1151-1161`) serves people typing at a
shell, and here would be a table of flags and a second grammar in `sys/erxos`,
when a specification is written once and can say `-S 2:2`. A word in the wrong
form stops in `erts_usage`: `+S` fails the test at `erl_init.c:1357`, and `-root`
ahead of the `--` is taken as `-r` (`:2293`) and its path then fails that test.
`erx_runtime_main` builds the vector:
`argv[0]` is `beam`, which only the usage message prints (`erl_init.c:826`); the
words are copied to writable memory, since the page may be read-only and
`erl_start` edits its vector (`-M` flags are removed from it); and the page's node
name follows them, as `-name` under a dotted host and `-sname` otherwise.

The system release's arguments are:

```
-- -root / -bindir /bin -progname erl -home / -boot /bin/start
-user erx_console -nocookie -no_epmd -proto_dist erx
```

`init` exits without `-bindir` (`init.erl:1235`), though nothing is read from it.
`-home` answers `filename:basedir` and `c`, as no `HOME` exists. `-user` replaces
`user_drv`, which loads the removed NIF (`user_drv.erl:182`), with `erx_console`,
and `user_sup` starts its supervisor, whose start returns once the console has
registered `user`.
`-no_epmd -proto_dist erx` makes the runtime a node over the `erx` carrier with
no port mapper, as every domain's release does, so the system domain is
`system@<host>` from `kernel`'s start
([Connections in ERTS](#connections-in-erts)); `-nocookie` then spares `auth`
from reading or creating a cookie, which a read-only release with no `HOME`
cannot satisfy and whose mode `0444` it refuses (`auth.erl:347-374`, `:513`). A
release that runs with no carrier says `-kernel start_distribution false`
instead, and is no node.

`kernel_sup` then starts these, in stock's order with `erx_watchdog` added right after `on_load` and `erx_syslog_sup` right after it (edit 41):

| Child | In erXos |
| --- | --- |
| `code_server`, `file_server_2`, `on_load` | stock: the first two over `erl_prim_loader` and the release file system |
| `erx_watchdog` | [design-fiasco.md](design-fiasco.md#the-watchdog) |
| `erx_syslog_sup` | the system log's service, temporary as `user` is, in the system domain alone; it makes the kernel log's first take before `user` starts the console's driver ([design-log.md](design-log.md#service-lifetime-and-restart)) |
| `inet_db`, `erl_signal_server`, `logger_sup`, `kernel_config`, `kernel_refc`, `kernel_safe_sup` | stock: `inet_db`'s lookup is `file`, its hosts table, then `dns` once the domain holds a network grant, through `inet_res` over `gen_udp` with the name servers and search list from the grant's `resolver` operation ([design-network-stack.md](design-network-stack.md#name-resolution)); with no grant there is no resolver and no `inet_gethost`, `inet_gethost_native` answering `{error, notsup}` for a well-formed lookup, `localhost` too when this module is asked directly, since none ran, where stock answers `{error, notfound}` for a name its resolver does not know; `inet`'s calls read any error as not found and still answer `nxdomain`, and the difference is `inet_SUITE:t_gethostnative`'s, which accepts neither; and `inet_config` finding no UDP port names the host `nohost` |
| `standard_error` | stock's I/O protocol over descriptor 2 (edit 39) |
| `user` | `user_sup`, then `erx_console` and the group it registers |
| `rex`, `global_name_server`, `global_group` | stock, with or without a carrier, as on a stock node that is not distributed: a name `global` registers without a carrier is known on this node alone (edit 41) |
| `net_sup` | with a carrier only: `net_sup` holds `auth` and `net_kernel` over `erx_dist`, with no `erl_epmd`; `-kernel start_distribution false` leaves it and `dist_ac` out (edit 41) |
| `erx_code_agent` | the domain's code server, `permanent`, after `kernel_safe_sup`: it checks its runtime's limits against the `code` protocol's floors, reports itself to the domain pid, and returns from its start at once, or, in a domain whose boot information carries `supervised`, once it has loaded the domain's start load and the code service has confirmed it; `ignore` in the system domain ([design-live.md](design-live.md#the-code-server), edit 41) |

The adapter's defaults and limits follow, in `erl`'s familiar spelling; a
specification writes each `+` as `-`:

| Flag | In erXos |
| --- | --- |
| `+P N` | lowers the process table; the startup limits' `processes` by default, and a larger value ends the start ([Starting a runtime](#starting-a-runtime)) |
| `+t N` | lowers the atom table; the startup limits' `atoms` by default, and a larger value ends the start |
| `+Q N` | the port table; 1,024 by default, not a startup limit |
| `+S N:M`, `+SP N:M` | lowers the schedulers created and the limit online; the grant's by default, and a larger value ends the start |
| `+SDcpu N:M` | lowers the dirty CPU schedulers; never above the normal schedulers |
| `+SDio N` | dirty I/O schedulers, workers; 2 by default |
| `+MMmcs N`, `+Mulmbcs N`, `+Musmbcs N` | `2`, `1024` and `128` by default, in every runtime ([Memory](#memory)); a specification may change them, and what its carriers hold is charged to the domain's own budget |
| `+sbt TYPE` | ignored with a warning: the runtime names no CPU, and each executor runs at its seat ([CPUs and threads](#cpus-and-threads)) |
| `+sbwt`, `+sbwtdcpu`, `+sbwtdio`: `none` (default) or `very_short` | busy waiting before parking, which spends the group's quota; longer settings are clamped to `very_short`, and on Fiasco every setting to `none` |
| `+JPperf`, `+JMsingle` | ignored with a warning: there is no `perf`, and a mapping is never writable and executable at once |
| `-erx lane_batch N` | frames one run of a connection port's input task takes before it reschedules itself |
| `-erx test_lane_hold` | a test's switch, off by default: a process of the domain may then hold the ring of one of its own lane ports with the lane driver's control command 4, `port_control(Port, 4, <<1>>)`, which the input task obeys by taking only the control table, if the port has one, until `<<0>>` or the port's finish releases it; without the flag the command answers `badarg`. It reaches only the domain's own port, so no other domain |
| `-erx queue_quota N` | the queue quota of each process of a domain outside the system domain: the bytes of undecoded frames from other domains queued on it past which the drain leaves the next frame for it in the lane; unset by default, so a process's queue grows until its `max_heap_size`, as in stock OTP; the system domain ignores it and takes each process's quota from its facet's grant or the manifest's `system_queue` ([design-domains.md](design-domains.md#flow-control)) |

## Compatibility and migration

The same `.beam` files run on the host and in erXos: code compiled by the
host's OTP 29.1.2 `erlc` loads in both images, and the loader checks the
BEAM format as ERTS does. Everything an application observes beyond the
table above is ERTS's behaviour, checked against stock OTP by OTP's own
suites.

Nothing a runtime writes outlives the boot, so there is no state to
migrate. The boot information page and the crash header carry versions,
and each runtime image's manifest records the ABI version it was built
against; the domain library refuses an image whose ABI version differs
from the kernel's ([design-kernel.md](design-kernel.md#image-manifests)),
since the kernel, `liberx` and every runtime are built from one tree.
Until a release promises compatibility, a change to one of these layouts
replaces it outright: no runtime reads an earlier version, and a version
field serves only to make a mismatch fail loudly. The two kernel
backends of `liberx` expose the same calls, so each runtime image runs on
Fiasco and on erXos's kernel unchanged; a runtime that compares results
across them is the conformance suite.

## Failure handling, diagnostics and debuggability

| Failure | Detection | What remains | Who cleans up | What the user sees |
| --- | --- | --- | --- | --- |
| ERTS fatal error in a domain | `erts_exit`, an assertion, an exhausted table | the dump in the crash area; an exit record | the domain service, through the domain library | links, monitors and the domain pid fire with `{domain_down, D, crash}`; the slogan in the death record and the dump in the inspector |
| A domain faults (a NIF's wild pointer, a stack overflow into a guard page) | the kernel's fault classifier | the domain's threads, stopped; a fault record | the domain service ends the domain or keeps it for inspection | the fault record, registers and backtrace in the inspector |
| The system domain's runtime faults or halts outside an ordered shutdown | the kernel | the crash record, brief in a release build and full in a development build | the kernel ends the machine by `erx.panic`, a reset in release builds | the crash record on the UART, or in the surviving region at the next boot, which the inspector shows only to the system shell |
| The domain's budget is exhausted | `erx_vm_commit` returns `ERX_ENOMEM` | nothing committed | ERTS's allocation-failure path, which is fatal | as an ERTS fatal error, with the allocator named in the slogan |
| A facet exceeds its `max_heap_size` | ERTS's heap limit, queued frames counted | the facet killed; its lane holding what it did not take | the facet's supervisor restarts it | the grantee's calls fail with the facet's exit; a log line |
| The group's quota is exhausted | the kernel throttles | nothing fails | none needed | slower progress; throttling counters in the inspector |
| A blocking call from an executor | `ERX_EWOULDBLOCK` | nothing changed | none needed | the NIF's error; a trace event naming the call, which the inspector counts per call site |
| A lane's positions or a frame fail their checks | `erx_lane_take`'s checks; the funnel | the ring unread past the bad record | the lane driver closes the port; `erx_connections` reports it; the system domain takes the connection down for both | `noconnection` on everything across the connection in both domains; a log line naming the peer and the reason; the peer is a bug suspect |
| A peer stops taking frames | the lane is full | the frames in the ring, and the rest in the entry's queue | none needed | once the entry's queue passes ERTS's busy limit, the senders to that peer are suspended, as toward a busy distribution connection, and a `nosuspend` send is refused, its sender told when to try again if it asked with `notify`; in the system domain no sender is suspended, a message past the manifest's `system_queue` is dropped and counted, and any other signal ends the connection |
| A process stops taking its messages from other domains | its queue quota, where it has one | its undecoded frames up to the quota and one more, then the frame for it and those behind it in the lane they share | none needed | the drain takes nothing more from that lane until the process takes its messages, so the lane's sender waits on a full lane; without a quota, the process's `max_heap_size` ends it, as in stock OTP |
| A program's channel record is malformed, or a frame on it is beyond the program's credit, a request on a busy slot or a notice that is not due | the funnel in channel mode; the driver's count of the program's credit | the record discarded | the driver ends the program as a fault ends it, and the process that opened the port gets `{exit_status, N}` with `ERX_EXIT_SIGNAL` plus `SIGSYS` ([design-programs.md](design-programs.md#the-channel)) | the handler sees the port close; the shell reports the program's end |
| A device returns a used index, descriptor index or length out of range | `erx_device_virtio_core`'s check in `complete/2` | the queue broken: entries before it returned, every buffer still posted, `post/4` and `complete/2` `{error, broken}` | the driver calls `negotiate/2`, whose reset returns every buffer to its pool; a block driver instead ends, since its windows are each bound to one device process's life ([design-storage.md](design-storage.md#failure-handling-diagnostics-and-debuggability)): a reset by any route breaks the volumes over the device, which remount through their own restart | the driver's log line naming the device; the driver's supervisor may restart it |
| Capacity changes faster than ERTS adjusts | `acted_seq` behind `cap_seq` | none | none needed | ERTS acts on the latest value; intermediate values are skipped, as level-valued events allow |
| The JIT's code space is exhausted | the JIT object cannot grow | the module unloaded | the loader | `{error, system_limit}` from the load; a counter in the inspector |
| An encoding error in the translator | the repaired error path | the translation discarded | the loader | `{error, badfile}`; a log line naming the module |
| A write to the release file system or an EROFS image | `erx_prim_file` | nothing | none needed | `{error, erofs}` |
| An EROFS block fails its hash check | the hash-checking reader, `erx_verity`, under the EROFS reader | the mount, read-only | none needed | `{error, eio}` for the read, and a log line naming the image and the block |
| The RAM file system reaches its cap | the cap's check in `erx_ramfs`, which refuses the whole request of at most 64 KiB ([design-tmp.md](design-tmp.md#failure-handling)) | the file as before the refused request; a larger write keeps the requests before it, as after a short write ([design-files.md](design-files.md#open-files-and-offsets)) | none needed | `{error, enospc}`, and `ENOSPC` in a program writing through its session's grant or at the write-back of its shared mapping |
| The crash dump exceeds the crash area | the dump writer's bound | the dump cut at the area's end, with its stored length and `ERX_DUMP_TRUNCATED` in the header | none needed | the inspector marks the dump truncated |
| The console's driver has no free transmit buffer | `{error, empty}` from its pool | the unwritten bytes in the console service | the console service, once the driver reports room | output delayed, never reordered or dropped |

**Diagnostics.** The inspector shows, per domain, every executor's state,
CPU, time run and preemptions (from the status area), ERTS's own scheduler
statistics, allocator and atom-table usage, each connection's frames sent,
taken, refused and unheld and its busy time, each program port's state,
each device's posted and completed buffers and interrupts, and the last
crash dump ([design-live.md](design-live.md#inspection)). The adapter
emits trace events for capacity changes, yield requests honoured,
refusals, connection closes and unheld frames. Parks and wakes are
recorded by the layer that carries them out: the kernel trace ring, which
also shows the executors' dispatches, or on Fiasco the backend's
ring, where the adapter emits none of its own. One viewer lines them up
by time ([design-live.md](design-live.md#tracing)).
Hosted mode adds `lldb` and the sanitizers.

## Security

A domain's runtime is untrusted by every other party: the kernel and other
domains depend on nothing it does. Which processes may message a domain's
processes depends on the kernel and on that domain's own runtime, and on
nothing else: the system domain makes the connections, and the receiving
runtime's funnel and export table decide what crosses them. The system
domain's runtime runs the trusted services, in user mode, so a bug in it
cannot corrupt the kernel; a fault in it ends the machine by `erx.panic`.

**What a runtime reads from outside itself.**

| Input | Source | Validation |
| --- | --- | --- |
| a lane's ring and reader page | the connection's peer | every position copied once through `erx_shm_copy` and checked before use; a record copied out once before the funnel reads it; the funnel's grammar and the export table ([design-domains.md](design-domains.md#the-funnel)); ERTS's decoder, in safe mode in the system domain, completes the funnel |
| a channel's ring | the session's program | the same, in channel mode, decoded in safe mode in every domain |
| the boot information page | the domain library, or the root-task entry | version, ABI version, and every offset and length inside the page, once at start-up |
| a message from the system domain naming slots | the system domain | the slots must hold objects of the expected type and rights, checked through `erx_object_info` before use |
| the release slice | the boot image, verified by the kernel at boot | the index's bounds, by the kernel; ERTS checks the BEAM format of each module it loads |
| status areas | the kernel | one load per field per decision; values clamped where they size anything (capacity to the executor count) |
| exit and fault records | the kernel, through the fault gate | a fixed layout, copied once and checked by `liberx` |
| console input (system domain only) | the UART, through the console's driver in the system domain | bytes the driver copied out at completion, parsed by the console service's Erlang code |
| another domain's crash area (system domain only) | that domain | the header rules of [Data model](#data-model) |
| `prim_file` paths | the domain's own code | `erx_path`, with its fuzz target ([design-files.md](design-files.md#resolving-a-path)) |
| file protocol replies | file servers, over connections | the funnel's grammar, then the protocol's ([design-files.md](design-files.md#the-file-protocol)) |
| pipe rings and pages | whoever holds the pipe's other ends | every field copied once through `erx_shm_copy` and checked before use; the bytes are data ([design-pipes.md](design-pipes.md#security)) |
| a device's completion entries and buffers | the device | fixed fields read once through generated accessors and bounds-checked in the NIF; the bytes copied once out of the pool into a fresh binary at completion and parsed in Erlang in the driver's own process ([The device NIF](#the-device-nif)) |
| EROFS blocks | the storage domain's block service | the dm-verity tree, on a private copy, before the EROFS reader parses them ([Files](#files)) |
| code blobs | its release slice, the code service | the SHA-256 the load names, before ERTS's loader reads them ([design-live.md](design-live.md#the-code-store)) |

**Code.** A domain loads any code it is given: ERTS has no bytecode
verifier ([research](research-erts-internals.md#loader-trust)), and the
hardware isolates the domain instead. BeamAsm's writable alias of each JIT
object stays inside the domain; generated code is not guarded by branch
protection, which weakens the domain's own defences against its own inputs
and nothing else. The system domain, the most trusted runtime, runs the
system image, so it holds no generated code, no writable view of
code, no C++ and no OpenSSL, and its runtime's code is all built with branch
protection; it loads only installed code, and the missing bytecode
verifier is the residual risk recorded in
[design.md](design.md#residual-risks).

**Isolation of executors.** No executor waits on anything another domain
controls (R3). A hostile peer can fill the lane this domain writes and
make this domain's senders wait, which is what a stalled receiver does
in stock distribution; it can fill the lane this domain reads, and this
domain spends its own CPU validating what it drains, bounded by its own
drain rate and batch size. A facet process is bounded by its own
`max_heap_size` and its grantee's lane ([Memory](#memory)).

**Leaks.** Crash dumps hold the domain's data; the system domain shows a
crash area only to principals that may inspect the domain
([design-live.md](design-live.md#inspection)). A group's status area
shows the kernel's view of that group alone. A domain's standard I/O
reaches a terminal only through its session's tty, unfiltered
([design-live.md](design-live.md#security)), and a domain with no terminal
reaches none. A frame's unheld outcome is the dead-process outcome,
so no peer learns whether an unexported process exists.

**Residual risks accepted.** The system domain's runtime loads only
installed code but has no bytecode verifier (above). A NIF can hold a
lock across a blocking call and stall its own domain's schedulers, as it
can on a host, for at most that call's deadline (R3). A driver domain
that holds an unconfined device is in the trusted base, as the manifest
says, and so is the one domain that holds PCIe configuration space
([design-system.md](design-system.md#drivers)). What a runtime publishes
about its own processes (urgency, capacity use) is believed only about its
own domain, so a runtime that lies harms only itself.

## Verification and testing

Each check below names what it guards; where a seeded fault proves the check
runs, it is named. The individual cases live with the tests.

* **The oracle.** OTP's `emulator`, `kernel`, `stdlib` and `compiler`
  suites run in a test domain under QEMU with HVF, on both runtime images,
  and on the development host on stock OTP 29.1.2; a Ruby tool compares them
  case by case (`make check-oracle`). Every difference is a bug, a documented
  difference with a test (the table of
  [Erlang-visible behaviour](#erlang-visible-behaviour)), or an upstream bug
  recorded as such. Checked-in rules map each class of case that differs to
  its explanation, or to the reason it cannot run yet, which the run must
  show; the comparison fails on a difference no rule explains and on a rule
  that matches no case. Suites run in the system domain from a test release,
  which alone may load code outside the install arena, since the suites
  compile and load modules.
* **The C library.** musl's `libc-test` runs in a test domain, also under
  `make check-oracle`.
* **The per-byte primitives.** Each has a fuzz target and a differential
  test against its reference on the host, the CPU-instruction path against
  the portable one included
  ([Per-byte primitives](#per-byte-primitives)); the EROFS reader runs over
  images that fsimg writes, on the host's stock OTP and in a domain.
* **The adapter's core.** `erx_rt_decide` is tested exhaustively on the
  host over small ranges of every field, with properties: `online` is in
  `1 .. min(limit, total)`; a plan acts on the latest sequence; the ready
  list is taken whenever `ready` was not zero; nothing is published twice.
* **Park and ERTS's sleep flags.** The park protocol's exhaustive host model
  of [design-scheduler.md](design-scheduler.md#verification-and-testing)
  gains ERTS's flag transitions for two schedulers, one external signaller
  and one internal waker; no interleaving leaves a scheduler parked with
  work on its queue (R2).
* **Scheduling under load.** A wake storm across run queues and a peer's
  bell fails if an executor stays parked while its run queue or a lane holds
  work; a policy that moves a domain's capacity every 10 ms while the
  `emulator` suite runs keeps `schedulers_online` equal to the capacity; in
  deterministic mode a yield request raised under `defer` yields when it
  returns to zero, and a lock held past the grace is an overrun.
* **Node identity and names.** Two connected domains check `node()`,
  `creation`, `nodes()` and node monitors, the text of pids, ports and
  references and its parsing back, an ended peer's pids, and that `global`
  names, `pg` groups and operations on registered names stay inside their
  domain; `rpc`, `erpc` and `net_adm:ping/1` give their documented answers
  and write no frame where none is due; a domain starved of CPU for twice
  `net_ticktime` keeps its connections. Seeded failures: stock
  `internal_channel_no`, an `external_channel_no` that reads the
  distribution entry's creation instead of the term's own node, stock
  `erts_channel_no_to_dist_entry` (edit 18), an `erx_dist:select/1` that
  refuses this host's names, a runtime without edit 27, a flag set without
  `DIST_MONITOR_NAME`, stock `ping/1`, a connection owner that acts on ticks,
  and a release that sets `connect_all` to `true`, which the release build
  refuses.
* **Connections.** Two domains run OTP's distribution-level tests of send,
  link, monitor, exit, spawn and alias reply across a
  connection and against stock OTP over TCP on the host, case by case. They
  check the rights an encode and a spawn export (R7), that a spawned
  child's group leader is its own domain's `init` and `group_leader/2`
  across domains is `badarg` (edit 83, the `system_domain` suite's
  `group_leader_cross` checkpoint), that a frame to an
  exited process, a deactivated alias and an unexported pid get the same
  dead-process outcome in order (D9), that a peer that stops reading suspends
  exactly its senders, and that `[nosuspend, notify]` senders are told once
  per refusal and never wait past a deadline. Seeded failures for edit 67:
  enlisting without the second look at the busy flag under `qlock`, without
  the comparison of `connection_id`, and a `get_suspended_on_de` that leaves
  the notify list for the end. The hostile-peer corpus of
  [design-domains.md](design-domains.md#the-funnel) is replayed into a lane,
  hosted under ASan and UBSan; a seeded skip of the funnel fails the
  chokepoint check (R6).
* **The system node and closing.** The system domain is the node
  `system@<host>` with creation 4 before the domain service starts (seeded:
  `start_distribution false`). A domain that halts in the middle of a burst
  delivers the whole burst and then every link, monitor and pending spawn
  with `{domain_down, D, Info}` (D17); seeded failures: a build without
  edit 56, edit 56 without its creation check, an agent that ends the port
  without the finish, and finishes that take a cut record as malformed or
  keep the answers bound, and one that acts on an answer-only frame. The
  port's finish is one pure function
  (`erx_lane_core.c`), tested on the host over every state, event and fact
  it reads against a model of [Connections in ERTS](#connections-in-erts).
  A domain handed `net_kernel`'s pid cannot make the system domain spawn or
  disconnect (seeded: an edit 16 that delivers raw), and a domain whose agent
  is killed halts with status 69 (seeded: an agent restarted without opening
  the system connection again).
* **The export table.** A source check lists the callers of its insert and
  fails on a fourth, with a seeded violation; a property test over sequences
  of encode, export, exit and deactivate keeps every entry's rights monotone
  and ends it with its name.
* **Lazy decode and heap limits.** A grantee that floods its facet with
  messages, small or of large binaries, gets the facet killed at its
  `max_heap_size` with the queued frames counted, its own senders suspended,
  and the system domain's memory within the facet's limit plus the lane.
* **Programs as ports.** A session starts, pauses, forks, execs and ends
  programs through `erx_program`; exit statuses, report order, the end of
  the program's tree with its port, and the ending of a program that breaks
  the channel protocol with `SIGSYS` are checked. The driver's decisions are
  a pure core (`erx_program_core.c`), tested on the host against a model:
  a start failing at each step undoes exactly the steps before it, last
  first, and each status is reported at most once; seeded failures: a
  skipped undo, two steps swapped, and a fault's status lost to the image's
  exit record. The programs design's own suites run over the driver
  ([design-programs.md](design-programs.md#verification-and-testing)).
* **The device NIF.** On the hosted backend a model device completes, skips
  and misreports descriptors, and the NIF's guarantees are checked against
  it: addresses within the chain's head buffer, no shared buffers in flight,
  refused posts that write nothing, `negotiate/2`'s refusals, a returned
  binary unchanged by a later device write (R9), nothing reused before
  `negotiate/2` after a driver's death (R8), owned registers refused, and a
  restarted driver's interrupt binding. Seeded failures: a posted buffer
  returned on collection, a post before `negotiate/2`, a raw-offset accessor,
  a register without its `ownedByNif` mark, and an owned register named
  outside `erx_device.c`. Under QEMU the virtio block and network drivers run
  their device tests through the NIF, under HVF.
* **The event table.** Labels fire while their sinks close and are reused at
  once: every delivery reaches a live sink or is dropped, and a stale one
  makes the later sink act on nothing it did not find; under TSan hosted.
  Seeded failure: a connection sink that counts a delivery as a frame.
* **The root-task entry.** The hosted backend starts the interpreter image
  through `erx_root_main` with a model machine page and boots the system
  release; a corrupted slot ends the task with a diagnostic. The domain
  library's plans are tested on the host at every limit with failure
  injection at every kernel call, and leave nothing created on failure.
* **The watchdog.** A system release that stops petting ends the machine
  within the deadline; a domain service that stops answering is restarted
  and the pets go on; a partial boot is kept alive by the root-task entry's
  pets (seeded: the entry's petting removed); deterministic mode never ends
  the machine.
* **Reference identities.** All reference kinds are created concurrently
  from every thread kind over a reduced-width host model that reaches every
  source and counter exhaustion: no identity repeats and exhaustion refuses
  before wrap. All four words survive comparison, hashing, text and the
  external format, locally and through stock OTP; a reference received over
  a connection never becomes a resource; every way an alias ends ends its
  export. AES known-answer vectors and portable-against-hardware tests use
  the primitive that ships; key setup, entropy failure and exhaustion have
  failure tests.
* **Blocking.** A test NIF's `erx_ipc_wait` gets `ERX_EWOULDBLOCK` on a
  normal scheduler and waits on a dirty I/O one; E-S10 counts refusals
  across OTP's suites.
* **BeamAsm and the three images.** A module reloaded in a loop on four
  CPUs while every scheduler calls it (R4); a page-table walk after every
  test finds no writable and executable mapping; a space without
  `ERX_SPACE_JIT` cannot map a JIT object. The build finds no symbol of
  BeamAsm, asmjit or libc++ in the system and interpreter images and none of
  `libcrypto` in the system image, seeded with an asmjit object and with
  `crypto` in the system image's NIF table; the packer refuses a root image
  marked `ERX_IMAGE_JIT`; and the kernel refuses a JIT object to the system
  domain (R10).
* **Call stubs.** The generator refuses a test ABI file that gives a call a
  pointer argument (R11). Every call that takes a memory window is called at
  and past the object's end, with an overflowing offset and length, and
  without the right it needs, on the `erx` and hosted backends, which must
  return the same status; a hosted backend with its range check removed fails
  the comparison.
* **Crash handling.** Halts with a slogan and with a status give the right
  exit reason, death record and dump; a small crash area gives a truncated
  dump marked as such; the reader's boundary and malformed-header cases; and
  a crashing system domain ends the machine, with its slogan in the crash
  record only in a development build.
* **The port's seams.** Each seam has a passing case paired with the seeded
  failure that shows it ran; hosted cases run under ASan once per batch, and
  the native ones are listed in
  [design-fiasco.md](design-fiasco.md#verification). `make check-runtime-seam`
  is seeded with an `open` in `sys/erxos`, a `uname` in a native-only object,
  a `HAVE_` answer changed in one target, `#ifdef __APPLE__` in `sys/erxos`,
  and a `sysconf` or a `write` outside `erx_output.c`. The output path
  ([The console and standard I/O](#the-console-and-standard-io)) is seeded
  with stock's `written += res`, an escaping step, the tty owner's trap
  removed, a tty's `output/3` added, an `erx_output_write` that answers
  `EAGAIN` past the debug log's rate, and a `tty_drain` that waits on a
  stopped tty. Further seeds: the output path's descriptor check removed, so bytes
  arrive on descriptor 3; the tty owner's self-test or its monitor removed;
  the startup vector's words not copied, and `--`, `-user erx_console` or
  `-nocookie` removed from the boot's arguments; in the pty test of the
  hosted image, the input NIF's `erx_irq_trigger` or the terminal-mode
  restore removed, or `isprint/1` returned to its NIF stub; at end of input,
  `erx_stdio` halting, `erx_console_eof` dropped, or `put_chars_sync`
  answered before the write; `erx_pthread_create_executor` delegating to
  plain `pthread_create`, or its slot cleanup removed; `ETHR_FUTEX__`'s wake
  dropped or returning the woken count, or `ERX_ETIMEDOUT` passed through
  untranslated; in the release file system compared against stock
  `prim_file` over a corpus of paths, a binary search off by one, a listing
  that yields a name twice, and a resolver that folds `.` and `..` on the
  text; `close` answering `enotsup`, a handle never released, or
  `read_handle_info` answering size 0; the name-list decoder's name-length
  or count check removed, which its fuzz seeds of a 256-byte name and of 257
  names catch; and `start.boot` removed from the archive, or an index byte
  flipped, for the hosted boot from the archive alone.
* **Fuzz targets.** `prim_file`'s path resolution (`erx_path`, in Erlang),
  the file protocol's decoder, the crash header's reader, `liberx`'s
  validation of the boot information page, the funnel in both modes, the
  lane's position checks, the device NIF's completion reader with a hostile
  model device, the exit and fault record reader, and the release file
  system's decoder of name lists, built from the same sources for the host
  (`make check-fuzz`); the programs' own targets are in
  [design-programs.md](design-programs.md#verification-and-testing).
* **Code by hash.** A module whose bytes differ by one bit from its hash
  fails to load in every domain, the system domain included.
* **Hosted mode.** The same suites run hosted under ASan and UBSan, and the
  storm, capacity, event-table and connection tests under TSan.
* **Determinism.** The system and interpreter images in deterministic mode
  boot to a shell and run a scripted session with a byte-identical
  transcript.
* **Floats.** A differential test of `float_to_list/1,2`, `list_to_float/1`
  and the float term format over millions of random doubles against the
  host.

## Performance

**Cost model.** Inside a domain, a process switch, a message send, a spawn
and a receive are ERTS's own operations and enter the kernel only to wake
a parked executor. The adapter adds, per pass through `erts_schedule`, a
few loads of words in shared memory, the ready count, the capacity
sequence and the status fields, against a scheduling pass of hundreds of
nanoseconds; per critical section with deferral, two stores and one load.
A wake costs one kernel call and, when the target's CPU is another, an
interrupt to it; a park costs a call and a context switch. Between
domains, a message costs its encoding onto the entry's queue, one copy
into the lane, at most one bell ring per batch when the peer
sleeps, one copy out of the lane, the funnel's pass over the bytes, one
look at the target's holders per name the funnel checks, a drain step,
and the decode in its receiver; the sender pays one export lookup per
local pid or alias it
encodes. The system domain's facets pay the same; nothing in the system
domain enters the kernel per client. The system domain runs its own
Erlang code on the interpreter, up to four times slower than BeamAsm on
the same code; its services do bounded control per request, so a
request's cost there is small beside the client's own work. An interrupt
costs a group wake and a safe-point dispatch before the driver's process
runs, so a driver's latency is the runtime's scheduling latency; G9
measures it per device class.

**Budgets and targets.**

| Quantity | Target | How it is checked |
| --- | --- | --- |
| ordinary-domain messaging, spawn and switch | within 1.2 times stock OTP 29.1.2 in the same flavour | `erts-local` under HVF against the host's stock OTP |
| a cross-domain message, sender's encode to receiver's receive | one copy in, one copy out, one decode; at most one kernel call per batch at each end | E-D1 on both lane sizes in hosted mode and under HVF |
| idle domain | 0% CPU | by construction: no spinning, parks with a deadline |
| minimal ERTS domain | the budget [plan.md](plan.md) sets from the host baseline | measured in a domain under HVF |
| BeamAsm over the interpreter | 1x to 4x | cited: OTP 29.1.2's `erts/emulator/internal_doc/BeamAsm.md` |
| a reference's AES-128 permutation | the local-operation target holds on the portable path as well as the hardware path | `erts-local` reports `make_ref/0`, alias creation, comparison, hashing and term round trips for both paths |
| interrupt to driver process | per device class, set by G9 | the driver tests report it under HVF |

**Benchmarks.** `tools/erx bench erts-local` runs the ring, spawn, switch
and `make_ref/0` benchmarks of
[research-baselines.md](research-baselines.md) in a domain under HVF and
on the host's stock OTP natively, on the same Apple Silicon host, with the
compiler, flags and QEMU version recorded;
`tools/erx bench xdomain-pingpong`, `xdomain-throughput` and
`xdomain-stall` run the cross-domain ring and a `gen_server:call` round
trip between two domains; the scheduler experiments E-S1 to E-S10
([design-scheduler.md](design-scheduler.md#performance)) cover wakes,
capacity and deferral. TCG numbers are reported separately and never
compared with HVF or native ones.

## Portability

The system image is C and Erlang above `liberx`; the interpreter image
adds OpenSSL's C and assembly, and the BeamAsm image adds BeamAsm's C++
to that. Architecture-specific parts sit in known places: the
thread pointer in
musl's architecture layer, BeamAsm's back end for the architecture,
`liberx`'s trap stubs, the device NIF's cache maintenance, and user-mode
cache maintenance, which the kernel enables where the architecture allows
it ([design-arch-aarch64.md](design-arch-aarch64.md#cache-maintenance)).
The device NIF's register tables are generated per board from its SVD
files, so a port adds files and no code. `liberx`'s hosted backend
isolates the host: `mmap` for memory, pthreads for threads, and
`os_sync_wait_on_address` on macOS or `futex` on Linux for umtx waits, in
one file each.

## Dependencies

No dependency beyond those in [design.md](design.md#dependencies): OTP
29.1.2 (Apache-2.0) and musl 1.2.6 (MIT) in the tree as erXos's code, LLVM
libc++ and libc++abi 23.1.x (Apache-2.0 WITH LLVM-exception) built out of
tree from pinned source and linked into the BeamAsm image alone, the
libraries OTP bundles under their own
licenses ([The inventory](#the-inventory)), and toybox 0.8.15 with `wak`
(0BSD), in the tree as erXos's code. The Open POSIX Test Suite is a test
tool, fetched and built out of tree, never part of an image.
The reference primitive is `ctaes` (MIT), reviewed and pinned in the
tree, as [Unguessable references](#unguessable-references) requires. sDDF is a
model and an oracle for drivers, nothing imported
([design.md](design.md#dependencies)).

## Alternatives considered

**ERTS in the kernel as the machine's scheduler.** An ERTS in kernel mode
would be the machine's scheduler. It loses to the two-level design: the kernel
would carry a runtime's code and its failure modes, a second runtime would
have no place, and the kernel could account CPU time to nothing but Erlang
processes. erXos chose generic two-level scheduling.

**A bulk copy of a data port by window and offset.** A per-byte
primitive of the C kind, given a window and an offset, would move a
block as FIFO runs do, but an offset in the interface breaks the rule
that Erlang names registers only ([The device NIF](#the-device-nif)),
and it would need its own checks of width, access and ownership, which
a run takes from the register's name.

**A device-NIF call that moves a whole SD request.** One call could wait
for each buffer-ready itself and move every block, a call a request,
but it would run the controller's transfer protocol in C, with its
waits, errors and deadlines, which `erx_blk_sd_host` keeps as a pure
state machine in Erlang. A run a block costs one call a block, *n* for
*n* sectors, beside *n* interrupts the protocol takes anyway.

**A post without its doorbell and a call that rings it.** A driver
could post one chain at a time and ring once at the end, but the result
would depend on the caller's order of calls, and a driver that crashed
between them would leave chains live and unannounced. `post/3` checks
the whole list, decides each request in turn and rings once, so no order of calls leaves a chain
posted and not rung.

**A kernel thread per Erlang process.** Each process would be a kernel
thread, scheduled and accounted by the kernel directly. It loses on cost
and size: every spawn, switch and receive enters the kernel, and every
process holds a kernel object, against ERTS's switches without a kernel
entry and its processes of a few hundred words
(`system/doc/efficiency_guide/eff_guide_processes.md`). Experiment E-S2
measures the gap on the same kernel
([design-scheduler.md](design-scheduler.md#performance)).

**A byte ring between C output and a drain process.** Copying descriptors 1 and 2
into a ring that an Erlang process empties would keep C output raw on erXos's
kernel. It would also make normal Erlang output inherit native loss and retry: a
full ring needs a trap for `display_string/2`, a drop count for `erts_printf`, a way
for `erl_printf.c`'s and musl's loops not to spin on a drain their own executor must
run, a drain at halt for a queue that dies with its producer, and a rule for bytes
written before the drain starts. A process waits on its tty's owner in `receive`
instead, which needs none of these, and C's own diagnostic text goes to the log that
already never waits. UNIX's own console log has the same shape: a kernel `printk`
does not wait for the terminal, and a process's `write` does.

**Upcalls into ERTS.** Scheduler activations would tell ERTS when an
executor blocks or is preempted, by running ERTS code in a fresh context.
It loses on correctness: ERTS would need to be re-entrant at arbitrary
points, which the systems that tried it found to be the hard part
([research](research-hierarchical-scheduling.md#negative-evidence)).
Executors never block, so the only event an upcall would carry is
preemption, which ERTS does not need to know about.

**A POSIX layer under ERTS.** A file-descriptor and `poll` emulation would
let ERTS's UNIX sys layer run unchanged. It loses on simplicity: erXos
would maintain an emulation of a model it does not have, and the poll set
would still be a second readiness mechanism beside the IRQ objects bound
to groups. The POSIX-lite personality serves programs only, and ERTS
never runs on it.

**ERTS's run queues visible to the kernel.** The kernel would see ERTS's
run queues and pick processes itself, as delegated schedulers do. It
loses: it moves ERTS's proven scheduling policy across a protection
boundary and adds a kernel call or a shared structure per scheduling
decision, which is what the two-level design avoids.

**A router beneath distribution.** A trusted third domain would read every
domain's outbound ring, validate each frame, hold every domain's imports,
and write the frame into the receiver's inbound ring. It gives O(1) ring
memory per domain against two lanes per introduced pair, and a parser
crash in the third party instead of in the receiving runtime. erXos does
not take it: three copies and up to three thread hops per frame against
one copy in and one out; a trusted base for messaging outside the domain,
where the receiver's funnel is the same C either way; a star whose one
process's deadline is a machine-wide net split; and no flow in the design
that grants a name its granter does not own, which was the third party's
one distinctive power
([design-domains.md](design-domains.md#alternatives-considered)).

**A carrier with a controller process.** Stock OTP's alternative-carrier
interface drives a distribution entry from an Erlang process through
`dist_ctrl_get_data` and `dist_ctrl_put_data`. A lane carrier in Erlang
with a ring NIF would need no C driver, but every frame would cross the
entry's queue, the controller's heap and the ring, with a process switch
on each side, and busy flow control would be the controller's to
implement. The port controller is the other stock shape: a linked-in
driver gets the encoded frame as an iovec, copies it once, and inherits
the owner link and serialised output, while the entry's own busy rule
holds as for any controller.

**Per-client allocation accounts in the system domain.** The system
domain's image would carry allocation accounts, an account-aware
allocator and a build check that every allocation names an account, so
that one client's work could never allocate beyond its reserved share.
It loses: accounts reach every allocation of ERTS, so the system
domain's allocators would part from every other image's, and the bound
they give is already given by the facet's `max_heap_size`, the lane and
lazy decode, which cost no edit to the allocators ([Memory](#memory)).

**One image for every domain, BeamAsm in the system domain.** The system
domain would run the BeamAsm image like every other domain. It buys one
image exercised by every domain and faster system services. erXos does
not take it: it puts BeamAsm's translator, asmjit, a C++ runtime, JIT
objects and a writable view of the most trusted runtime's code into the
trusted base, for speed that bounded control does not need. The
interpreter build is exercised in every test boot by the system domain
itself, command domains and deterministic mode, and the oracle runs
every suite on both builds.

**One node name for the machine.** Every runtime would run as the
machine's node, with its domain id as creation, each domain another
incarnation of one node. It buys one name for the whole machine and
pids that compare as one node's. erXos does not take it: stock ERTS
assumes one creation per node name, so it costs edits at five sites (a
node table keyed by creation, the decoder's test for the own node,
channel creation's refusal of the own name, the old-incarnation handling
of `do_send` and the entry's channel number), connections that `nodes()`
cannot list, and `net_kernel`, `monitor_node/2` and the tools above them
unusable between domains
([research](research-architecture.md)).

**Call stubs that pass pointers.** A stub would hand the kernel the
address of a request or result buffer in the caller's space, and the
kernel would copy through user-copy functions. It buys requests of any
size without a memory object. erXos does not take it: the kernel would
need a copy funnel, a validation of user addresses, a copy window or the
architecture's protection against stray accesses to user memory, and a
fault path inside its own copies, each a place where a domain's address
reaches kernel code ([design-kernel.md](design-kernel.md#l4-lineage)).

**Native drivers in domains of their own.** A driver would be a native
process with a fiber runtime, speaking to its clients over rings. It
loses to Erlang drivers: a parser in C in a domain that holds a device is
the one place where a device's lie becomes memory corruption; a driver
process in Erlang parses in a supervised process and corrupts nothing; and
the fiber runtime, a second implementation of the contract, has no other
user. Where a measurement shows an Erlang driver misses a device's
timing, a native shim runs as a sub-space port, single-threaded C under
`liberx` with no runtime of its own
([design-system.md](design-system.md#the-driver-table)).

**Zero-copy receive.** `complete/2` would return a resource binary over
the pool buffer, saving the receive path's one copy. A device can write a
buffer again after its completion, so the binary would change under code
that assumes it cannot: a decoder that sizes a term and then decodes it,
and the hash-checking reader, which would check bytes that change after
the check. It is safe only when nothing the device holds reaches the
buffer once it completes, which needs the NIF to unmap each buffer from
the device's DMA window at completion and to map it again at its next
post, possible only for a confined device. It is a candidate for gate G9,
which measures it per device class against the copy
([design-system.md](design-system.md#the-driver-table)); receive copies
(R9).

**Programs as domains.** Each native program would be a domain with a
domain id, a node identity, an export table and connections of its own.
It loses: every program start would cost a domain's creation through the
system domain, per-image pid ranges and the restarts of a peer, and
every program request would be a cross-domain frame; a sub-space port
costs the session a budget carve, a group, two space creations, a
channel, a data area, pipe ends and one thread, within the session's own
budget, and its requests are frames on a channel its session alone reads
([design-programs.md](design-programs.md#the-cost-of-a-program)).

**A separate native root task.** A small native program would receive the
root capabilities, start the system domain's runtime, and restart it on a
fault while keeping configured domains alive. It buys services that ride
through a fault of the system runtime; it costs two system-domain
instances overlapping in one budget, identity and re-grant rules in every
configured registry, device reconciliation, and a second trusted program
with its own protocol, ring and fuzz target. erXos takes the reset, as
OTP's `heart` does, with the domain library behind one C interface, so a
separate root task remains a change behind that seam
([design-system.md](design-system.md#the-root-task)).

**A grant's lifetime.** A running domain's grant could follow a live
adjustment in two other ways. A restart under every adjusted grant
keeps one lifetime for everything, but the consumer, the resource
policy's sizing of a shared service, would restart the service a client
was just admitted to: every client's connection ends, a storage
domain's open files answer `eio` and unflushed writes may be lost
([design-recovery.md](design-recovery.md)). It is also not the restart a
configured domain has, which starts again from its immutable manifest
row ([design-system.md](design-system.md#the-domain-library)); it would
need an override grant in the record and a rule for which grant a crash
restart takes. A group changed in place without limits gives a raise
past `S` no parallelism unless the pool is sized for the largest grant
it may ever reach, the cpuset-sized pool this design removes, 2,006
pages, 7.8 MiB, more in the storage domain alone; the page's `cpuset`
and ERTS's `logical_processors` go stale at a set change; and on
Fiasco a set change needs the root to re-place every thread of the
domain, on a kernel where no thread otherwise moves. erXos takes the
[lifetime rule](#cpus-and-threads): the set fixed for the runtime's
life, quota and period live within the start's whole CPUs, so the
consumer gets its in-place change and nothing the runtime was sized
from moves. FreeBSD changes a running process's set in place
(`cpuset(2)` of FreeBSD 14.3, which names no notice to the process, so
a program keeps its start-time sizing); erXos keeps
that shape only where nothing was sized from the set, a session
narrowing its program's group.

## Risks and open questions

| Risk | Likelihood | Impact | Mitigation |
| --- | --- | --- | --- |
| ERTS's sleep protocol and `erx_park` interact so that a wake is lost | low | high | the exhaustive model with ERTS's flags; the storm test |
| Changing `schedulers_online` is too slow to follow capacity | medium | medium | E-S9 measures it; the policy changes capacity with hysteresis |
| No busy waiting raises wake latency inside a domain | medium | medium | E-S1 compares `none` and `very_short` |
| NIFs in OTP's applications block on normal schedulers | medium | low | E-S10 counts them; each moves to a dirty I/O scheduler |
| An OTP application expects `global` or `pg` to span the machine's domains | medium | low | the Erlang-visible table states that they see only the local node; the oracle's distribution cases across connections list each case that depends on them |
| The interpreter build runs in fewer domains than the BeamAsm image, so its bugs surface later, and one in the system domain resets the machine | medium | high | every suite runs on both builds; the system domain, command domains and deterministic mode run it in every test boot |
| A pid of another machine's node prints with a creation equal to a domain id of this machine | low | low | the open question below |
| An export lookup per encoded local pid shows on the cross-domain hot path | low | low | `tools/erx bench xdomain-pingpong` measures it; a per-entry cache of the sender's own pid is the fallback |
| One connection's head-of-line blocking stalls unrelated processes of a domain toward one peer | medium | low | it is stock distribution's behaviour toward a busy distribution connection; the system domain's facets are per grantee, so no grantee stalls another's |
| AES per reference on a CPU without the instructions threatens the local target | medium | medium | `erts-local` on the portable path; a per-domain switch to a cheaper permutation for references that never leave the domain is the fallback, recorded in `TODO.md` |
| Interrupt latency through the runtime's scheduler misses a device's timing | medium | medium | G9 measures per device class; a native shim as a sub-space port is the exception path |
| libc++ or asmjit assume a host facility musl lacks | low | medium | found at the first BeamAsm build; fixed in the tree |

Open questions, each with its recommended answer:

* **Default busy waiting.** Recommended: `none` until E-S1 shows
  `very_short` pays for its spent quota.
* **Lane batch size.** Recommended: a batch that keeps one drain within
  a scheduler's reduction slice, with `-erx lane_batch` for experiments,
  until E-D1 measures the best fixed batch.
* **The text of other machines' pids.** An exposed domain's pids of
  another machine's nodes print with that node's creation, which can
  equal one of this machine's domain ids. Recommended: keep the one rule,
  the creation for every node, resolve `list_to_pid` to this machine's
  domain on a collision, and have the inspector show a pid's node name
  beside its text.

## References

* Erlang/OTP 29.1.2 source: `erts/emulator/beam/erl_process.c`
  (scheduler sleep and wake), `beam/code_ix.c` (the code barrier),
  `beam/dist.c`, `beam/erl_node_tables.c`,
  `beam/erl_node_container_utils.h` and `beam/bif.c` (distribution
  entries, creation, channel numbers, `list_to_pid`),
  `beam/io.c` and `beam/erl_port_task.c` (ports and port tasks),
  `beam/jit/arm/beam_asm.hpp`, `erts/emulator/internal_doc/BeamAsm.md`,
  `erts/doc/notes.md` (Erts 12.0: "The experimental HiPE application has
  been removed"); `beam/erl_bif_unique.h` (a reference's words from a
  64-bit per-scheduler counter); `erts/preloaded/src/erlang.erl`
  (`setnode/3`), `lib/kernel/src/dist_util.erl` (the end of a handshake
  and its `nodeup` report, and the connection loop's `send_tick`, which
  ends a silent connection with `net_tick_timeout`),
  `lib/kernel/src/net_kernel.erl` (accepting through a carrier module,
  `select/1`, and the ticker's `tick` to every connection owner),
  `lib/kernel/src/inet_tcp_dist.erl` (a carrier's `listen` returning its
  creation), `lib/kernel/src/global.erl` (`connect_all` and overlapping
  partitions), `lib/kernel/src/rpc.erl` and `lib/kernel/src/net_adm.erl`
  (which calls go through `erpc`'s `spawn_request` and which to the
  registered `rex` and `net_kernel`, and `ping/1`'s disconnect after a
  failure), and
  `erts/doc/guides/alt_dist.md`, titled "How to Implement an Alternative Carrier
  for the Erlang Distribution"; read 2026-10-29, 2026-10-30 and
  2026-11-01.
* NIST, [FIPS 197, Advanced Encryption Standard](https://doi.org/10.6028/NIST.FIPS.197-upd1),
  2023 update; [OTP 29.1.2 external term format](https://www.erlang.org/doc/apps/erts/erl_ext_dist.html#newer_reference_ext),
  `NEWER_REFERENCE_EXT`; [bitcoin-core/ctaes](https://github.com/bitcoin-core/ctaes),
  standalone constant-time AES candidate and its linked review.
* musl 1.2.6, <https://musl.libc.org/>, and
  [research-c-library.md](research-c-library.md).
* [research-erts-internals.md](research-erts-internals.md),
  [research-erts-host.md](research-erts-host.md),
  [research-baselines.md](research-baselines.md),
  [research-hierarchical-scheduling.md](research-hierarchical-scheduling.md),
  [research-architecture.md](research-architecture.md).
* T. E. Anderson et al., "Scheduler Activations", SOSP 1991; details in
  [research-hierarchical-scheduling.md](research-hierarchical-scheduling.md#negative-evidence).
* Apple, `os_sync_wait_on_address(3)`, macOS 14.4 and later.
