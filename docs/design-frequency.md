# CPU frequency: clocks, bounds, and the cheapest level that is fast enough

How fast a CPU runs decides how much work a slice of CPU time does, and
how deep it sleeps decides what an idle machine draws. On most machines
software must ask for both. This document says which code decides how
fast each CPU runs and how deep it sleeps, how a platform's levels are
described, how the wishes of several parties combine, what the platform
may still do by itself, how erXos runs on as little energy as the work
needs where a board says what its levels cost, where the result is shown
(`/proc/cpufreq`), how an operator limits a clock (`/svc/cpufreq/ctl`),
and how all of it is checked. The first platform whose clock erXos sets
is the Raspberry Pi 4, through the firmware request of
[design-kernel.md](design-kernel.md#firmware-requests) and the rows of
[design-board-sensors.md](design-board-sensors.md#the-construction-the-firmwares-requests-are-rows-of-the-platform-record).
A platform that speaks Arm SCMI or ACPI CPPC, one whose hardware chooses
its own level, and one with fast and slow CPUs fit the same model behind
another driver.

Decisions every reader needs:

* **A CPU clock runs between the highest floor and the lowest cap.** A
  CPU clock is the CPUs that share one control of how fast they run. A
  floor asks for at least a level and a cap for at most one; each has a
  holder and ends with it. Floors combine by maximum, caps by minimum,
  and the cap is applied last, so a cap always wins. The range is a
  function of the bounds held at the moment: nothing is saved when a
  bound arrives and nothing is restored when it goes.
* **A level is a number on the platform's own scale.** A clock's levels
  are a list or a range, with a lowest, a sustained and a highest
  member. A frequency and a power are facts a level may carry and that
  nothing assumes. On the Raspberry Pi a level is a firmware request row
  the build derives, so the service chooses a row and never a rate.
* **The service asks for a range; the platform delivers.** A platform
  that chooses its own level is given both ends, and one that does not
  is asked for the low end. What erXos asked, what the platform says is
  in force and what it delivered are three values, each shown with its
  own status. The platform keeps the last word: it may hold a clock
  lower for heat or a weak supply, and the service shows that and does
  not fight it.
* **With no other bound a clock stands at its sustained level**,
  wherever the platform follows no load by itself and its record does
  not say what its levels cost. That is every board erXos runs on first,
  the Raspberry Pi 4 and 5 among them, and a record gains its costs only
  when a recorded measurement shows that following the load saves
  something on that board.
* **Where the record says what levels cost, the service's floor is the
  cheapest level that is fast enough.** One cost function over the
  record's powers answers three questions: which level a clock runs at,
  on which clock a group's work runs, and what level a power budget
  allows. Whether to race to idle or to slow down is what that function
  returns for the board, not a mode someone chooses.
* **The kernel measures and sleeps; an Erlang service decides.** The
  kernel reports each CPU's busy time, rings a notice when a CPU's work
  passes a rate, chooses how deep an idle CPU sleeps within a wake
  limit, and charges energy where it charges time. `erx_cpufreq`, in the
  system domain, owns the bounds, the model and every request to the
  platform. CPU time keeps its one authority, and quotas, slices and
  timers stay times on a counter whose rate never follows the CPU's
  clock.
* **Intent travels with the work.** Work below the background urgency
  never raises a clock, and a domain with deadlines reports its work
  cycles through the `pace` facet. There are no quality-of-service
  classes, no modes and no profiles to keep in step with the scheduler.
* **Caps for heat, power and the battery are bounds, and what an app can
  make the machine spend is bounded by its grant.** A power budget
  becomes a cap through the cost function, an energy allowance becomes a
  quota, and the energy each group's work drew is charged to it and
  shown.
* **State is read at `/proc/cpufreq`; a limit is written to
  `/svc/cpufreq/ctl`.** There is no `sysctl` and no `powerd`. Root's
  limit lasts until reboot.

## Context

### The slowdown this design removes

On a Raspberry Pi 4 booted from a normal erXos card, CPU-bound work takes
2.5 times as long from a minute after boot as it does before. The
readings below are probes, one-off readings and not recorded
measurements: taken on 2026-11-29 on a Raspberry Pi 4 Model B, native,
with a development build of that day whose commit and compiler the logs
do not record. The workload is `crypto:hash(sha256, B)` over a 4 MiB
binary, timed with `timer:tc/3` in `erl` of root's SSH session. The logs
are under `~/erxos-scratch/uk-pi/`, each named with the first eight
digits of its SHA-256.

| Card | When | Time for one hash | Log |
| --- | --- | --- | --- |
| normal | 20.1 s of uptime, one sample | 31.3 ms | `diag/s4.log` (`20c11204`) |
| normal, another load running beside it | every 3 s from 23 s to 148 s of uptime | 54 to 69 ms up to 60.4 s, 99 ms at 63.6 s, 148 to 213 ms from 66.8 s on | the same log |
| normal | 1148 s into the session's runtime, eight samples | 77.6 to 79.2 ms, median 78.2 | `turbo/before.log` (`6c1aaeb9`) |
| the same image with `force_turbo=1` added to `config.txt` | about 3, 6 and 19 minutes after its one netboot, by the logs' file times, five samples each | 31.1 to 32.4 ms, median 31.2 | `turbo/s5t.log` (`dd244bde`), `s5u.log` (`c51ef1d0`), `s5v.log` (`7446131a`) |

The ratio of the medians is 2.51, and 1500 MHz over 600 MHz is 2.5. The
step falls at 60 s of uptime, which is the firmware's `initial_turbo`
default, and the slow rate does not rise under load: the second row's
work ran for over a minute at it. So the board runs at the top of its
clock for its first minute and at the bottom from then on, because
nothing on a normal card asks the firmware for a clock. No reading of the
clock itself was taken; the measured-rate reading of
[design-board-sensors.md](design-board-sensors.md#the-requests) is the
one that shows it.

### What the Raspberry Pi's firmware offers

The facts are from the firmware wiki's "Mailbox property interface" page
(wiki), Raspberry Pi's `config.txt` documentation (`overclocking.adoc`)
and FreeBSD's driver, each pinned under [References](#references).

**The clocks.** The firmware names its clocks by id: ARM is 3, CORE 4,
V3D 5 and SDRAM 8 (wiki 236-250). On the Pi 4 the CPU, the GPU core, the
SDRAM and the GPU each have a PLL of their own and may run at unrelated
rates (`overclocking.adoc:349`). The four ARM cores share the one ARM
clock.

**Setting a rate.** Tag `0x00038002`, set clock rate, takes 12 bytes, a
clock id, a rate in hertz and a word "skip setting turbo", and answers 8
bytes, the id and the rate (wiki 377-389). "The clock rate may be clamped
to the supported range", and "a rate of 0 is returned if the clock does
not exist" (wiki 391). "By default when setting arm freq above default,
other turbo settings will be enabled (e.g. voltage, sdram and gpu
frequencies)", which a "skip setting turbo" of 1 disables (wiki 393).
Tags `0x00030004` and `0x00030007` give a clock's highest and lowest
supported rates; the lowest "may be used when idle" (wiki 397-423).

**Who is expected to set it.** `initial_turbo` "enables turbo mode from
boot for the given value in seconds, or until `cpufreq` sets a
frequency"; its maximum is 60, and the November 2024 firmware made 60 the
default (`overclocking.adoc:62-66`). After that, in the documentation's
words, "the on-demand CPU frequency driver will raise clocks to their
maximum frequencies when the Arm cores are busy, and will lower them to
the minimum frequencies when the Arm cores are idle"
(`overclocking.adoc:341`); the readings above show that with no such
driver in the system the clock goes to the bottom and stays there.
`arm_freq`, the top, is 1500 MHz on the Pi 4 Model B, or 1800 MHz on its
revision 1.4 with `arm_boost=1`, and 2400 MHz on the Pi 5;
`arm_freq_min`, the bottom, is 600 MHz on the Pi 4 and 1500 MHz on the
Pi 5 (`overclocking.adoc:113-127, 199-211`), and "reducing this value
below the default does not result in any significant power savings"
(`overclocking.adoc:68-69`). `force_turbo=1` "forces maximum frequencies
even when the Arm cores are not busy" (`overclocking.adoc:343`), and
`core_freq_fixed=1` keeps the core clock, which the UARTs, I2C and SPI
divide, at one rate (`overclocking.adoc:104-105`).

**What the firmware does by itself.** It throttles the ARM cores between
80 and 85 degrees Celsius, the ARM cores and the GPU above 85, and both
below a 4.63 V supply (`overclocking.adoc:370, 380`), and it reports
that in the throttle flags
([design-board-sensors.md](design-board-sensors.md#what-the-firmware-offers)).
The measured-rate tag `0x00030047` gives "the true/actual clock rate ...
which respects clamping, throttling and clock divider limitations" (wiki
363-375).

**What FreeBSD's driver sends.** `bcm2835_cpufreq` offers two levels, the
top rounded down to 100 MHz and the bottom (`bcm2835_cpufreq.c:1481-1519`),
waits 1000 microseconds after every set (`:70, :1385-1387`), and moves
the CORE and SDRAM clocks together with the ARM (`:1392-1429`). Its
request for the tag is 8 bytes, the id and the rate, with no third word
(`bcm2835_firmware.h:61-70`; `bcm2835_cpufreq.c:280-298`), in a zeroed
buffer whose end tag, a word of 0, follows the rate
(`bcm2835_firmware.c:126-135`). The wiki and FreeBSD therefore disagree
on the request's length, and no source read says what the firmware does
with a set whose third word is 1 while the voltage is at its idle value.
Probe F1 records both ([Verification](#verification)).

### What other systems do

The survey is the research record
`~/erxos-scratch/research-frequency-control-2026-11-29.md` (SHA-256
`ccb2b9c5...b629eaba`), which read FreeBSD, OpenBSD and NetBSD in source,
and Linux, Windows, macOS and iOS, Android and QNX in their published
documentation only. FreeBSD's and OpenBSD's lines below, SCMI's and
ACPI's text and OTP's balancing code were read again for this design.

| System | Who chooses the level | What it reads | How several parties combine |
| --- | --- | --- | --- |
| FreeBSD | `powerd(8)`, a daemon that samples CPU load every 250 ms and sets a level through `cpufreq(4)`; it is off by default (`rc.conf:55`), and without it the Pi's driver leaves the clock at the bottom unless the firmware's turbo is on (`bcm2835_cpufreq.c:1151-1171`) | load alone | every set carries a priority; a higher one saves the level beneath it on a stack, a later set restores it, and a lower one is refused with `EPERM` (`cpu.h:128-143`; `kern_cpu.c:282-289, 383-402`) |
| OpenBSD | the kernel, every 100 ms, between two levels; on mains power the policy is `high`, the top, and on battery `auto` (`sched_bsd.c:553-554, 580-653`) | idle ticks | one policy variable |
| Linux | a governor per group of CPUs that share a control; `schedutil` computes the level inside the scheduler from its own utilization figure with a quarter of headroom, and distributions ship `performance` as the default | the scheduler's utilization; on asymmetric machines a power cost table per group of CPUs places each waking task where the estimate of energy is least | floors and ceilings on what the governor sees; a latency request lives as long as its file is held open and requests combine by minimum; where a run queue combines ceilings by maximum, an uncapped task lifts a capped one's cap |
| Windows | the kernel's power engine, from parameter sets chosen by the system's state; or the hardware, when told to choose by itself | a quality-of-service level per thread, classified from window focus and audibility; input events raise the level system-wide | each thread's level carries its own limits |
| macOS and iOS | a closed-loop controller beside the scheduler, fed by groups of threads and their deadlines (from a patent, not shipped behaviour) | quality-of-service classes; work intervals that mark each cycle's start and end | the highest recommendation among a cluster's active groups; a limiter for temperature and power caps the result |
| Android | the device vendor's code | an app's group of threads reports its target and actual work time each cycle; a thermal status and a forecast are offered back | vendor specific |
| QNX | a user-space manager per chip; one client may own the level | load and temperature thresholds per level | a client's minimum holds "unless high temperature forces otherwise" |

What this design takes from them:

* **Bounds, not settings.** A level that one party sets and another
  overrides needs a stack, priorities and a restore, as FreeBSD's has.
  Floors combined by maximum and caps by minimum need none, and they are
  what SCMI and CPPC take as input.
* **A bound lives as long as its holder.** Linux ties a request to an
  open file; nothing has to remember to withdraw it.
* **The cap is applied last.** Every system lets heat and power win over
  demand. The one recorded failure of that rule, Linux's ceilings
  combined by maximum on a run queue, is a cap applied per task before
  the combination. Here a cap belongs to the clock.
* **The platform has the last word, and says so.** Firmware and hardware
  throttle by themselves on the Pi, under CPPC and under SCMI, and each
  reports it. The operating system supplies bounds and reads what it
  got.
* **Performance when in doubt.** OpenBSD holds the top on mains power and
  Linux distributions ship `performance`. FreeBSD's default, the Pi at
  its lowest rate until `powerd` is enabled, is the behaviour this
  design exists to remove.
* **The scheduler's own account is the load signal.** A daemon that
  samples load from outside lags every burst by its period and keeps a
  second account of what the scheduler already charges; `schedutil`
  exists because of that. Here the kernel's charge is the one account,
  and a notice replaces the sampling.
* **A model decides between racing and slowing down.** Whether finishing
  fast and idling beats running slowly depends on what the board draws
  busy and idle at each level: the survey's one paper on the question
  found that lowering the clock raised energy use on the newest hardware
  it measured (Le Sueur and Heiser, read in abstract only), and Linux's
  energy-aware placement reports "no significant savings" on machines
  whose CPUs are alike. SCMI gives a power cost per level and CPPC names
  the most efficient level. So the answer is computed from the board's
  figures and never assumed.
* **Intent comes with the work.** Apple and Windows class every thread
  and give each class its own limits. erXos's scheduler already carries
  the intent as urgency, which the resource policy bounds per group and
  a runtime sets per executor.
* **Deadlines are the best demand signal.** Apple's work intervals and
  Android's hint sessions report each cycle's target and actual time for
  a unit larger than a thread. Here the unit is a domain's group.
* **Idle depth is chosen by residency and wake latency.** ACPI describes
  an idle state by the time after which it pays and its worst-case wake
  latency, and Linux combines latency requests by minimum.
* **One owner.** QNX and SCMI each name one party that owns a clock's
  level. Here it is the frequency service.

### What the platform interfaces say

The model has to fit these, read in Arm's SCMI 3.1 and ACPI 6.5.

| | Raspberry Pi firmware | Arm SCMI | ACPI CPPC |
| --- | --- | --- | --- |
| The scale | a rate in hertz | "an abstract integer performance scale", linear, per domain, over "a discrete set of performance levels" (4.5.1) | "a continuous, abstract, unit-less performance scale", one for every processor of the machine; "OSPM must make no assumption about the exact meaning of the performance values" (8.4.6) |
| Named levels | lowest and highest rate | highest, sustained ("All performance domains should be able to maintain their sustained performance level simultaneously") and lowest (4.5.1, table 12) | Highest, Nominal (sustained by every processor at once), Lowest Nonlinear ("effectively conveys the most efficient performance level") and Lowest (8.4.6.1.1) |
| Who selects | the system, one rate | the agent that owns the domain sets a level; others may only ask for limits, which the platform resolves (4.5.1) | the system writes a desired level, or enables autonomous selection and writes only a minimum, a maximum and an energy preference (8.4.6.1.2, 8.4.6.1.5, 8.4.6.1.7) |
| What a set answers | the rate set, possibly clamped | only that "the platform has accepted the command and scheduled it for processing" (4.5.3.8) | nothing; a register write |
| What it delivers | the measured rate, by another tag | the level, by a get or a notification "when the performance level of the domain is changed by a different agent or entity in the system, including the platform itself" (4.5.4.2) | reference and delivered counters, whose ratio is delivered performance and not a frequency (8.4.6.1.3.1) |
| Its own limits | throttle flags | a limits-changed notification (4.5.4.1) | Guaranteed Performance, "the current maximum sustained performance level ... taking into account all known external constraints", changed at most once a second, and a sticky Performance Limited register for short events (8.4.6.1.1.6, 8.4.6.1.3.2) |
| Power | none stated | a power cost per level, per CPU where the domain holds CPUs, in microwatts, milliwatts or an abstract linear unit, 0 when not reported (4.5.1.1, 4.5.3.5) | none; frequencies are offered for display only and "should not be used for functional decision making" (8.4.6.1.1.7) |
| Pacing | 1000 microseconds, FreeBSD's wait | a minimum time between requests and a worst-case transition latency per level (4.5.3.4, 4.5.3.5) | none stated |

ACPI describes an idle state by its minimum residency, the "time in
microseconds after which a state becomes more energy efficient than any
shallower state", and its worst-case wakeup latency, "from a wake
interrupt being asserted to the return to a running state", with states
listed from the shallowest to the deepest and no power figure, since
"relative power of different states ... and not absolute power, drive
OSPM idle state decisions" (8.4.3.3). On AArch64 a deeper state is
entered through the firmware's CPU suspend call, whose parameter may name
a state for the CPU and for each level of CPUs above it; the firmware
enters a shared state only as deep as the shallowest that the CPUs
sharing it asked for (Trusted Firmware-A, `porting-guide.rst:2641-2648,
2722-2731`; [design-arch-aarch64.md](design-arch-aarch64.md)).

### What the other designs give

* **One route to the firmware.** Every firmware request after boot is a
  row of the platform record, sent by the device service's one firmware
  worker through `erx_firmware_request`; the tags are a closed set, and
  no driver reaches the mailbox (PL2,
  [design-platforms.md](design-platforms.md#invariants)).
* **Readings.** The sensor driver of
  [design-board-sensors.md](design-board-sensors.md#the-sensor-driver)
  polls the ARM clock's measured rate and the throttle flags every 5 s
  and keeps the latest poll as a snapshot.
* **Time that does not follow the clock.** The monotonic clock is the
  architecture's counter at a fixed frequency
  ([design-kernel.md](design-kernel.md#interrupts-time-and-entropy),
  "Time"), and a group's quota, period and slice are times
  ([design-scheduler.md](design-scheduler.md#charging-and-quota)).
* **One account of CPU time.** The kernel charges every nanosecond a
  thread runs to its group and every group above it, in one charge
  function, and reports each CPU's idle time
  ([design-scheduler.md](design-scheduler.md#charging-and-quota),
  [design-kernel.md](design-kernel.md#failure-handling-diagnostics-and-debuggability)).
  An executor with no work parks, so a CPU's busy time is its demand.
* **Urgency.** Every thread runs at an urgency from 0 to 63, between its
  group's base and ceiling, which the resource policy sets
  ([design-scheduler.md](design-scheduler.md#urgency-resolution)).
* **Capacity advice and runs.** The resource policy tells each runtime
  how many CPUs to expect and which, on the scale of seconds, and the
  runtime pins its schedulers to that run
  ([design-scheduler.md](design-scheduler.md#status-words-and-capacity)).
  ERTS keeps its load on its lowest-numbered run queues: its balancer
  marks the queues above the number the load needs inactive and moves
  their work down (`otp/erts/emulator/beam/erl_process.c:5023-5040`, on
  by default, `erl_init.c:797`).
* **A watch.** A budget's watch is one notice through an IRQ object when
  spending crosses a threshold, re-armed by its holder
  ([design-kernel.md](design-kernel.md#budgets), "Watching").
* **Surfaces.** What the system observes is an inspection path shown at
  `/proc`; what someone commands is a `ctl` file of a tree at
  `/svc/NAME`; a request another domain makes is an operation of a
  declared facet; there is no `sysctl`
  ([design-live.md](design-live.md#system-values-one-tree-many-views)).

## What the code does today

* **The card.** `tools/lib/erx/boot_partition.rb:207-213` writes
  `arm_freq` and `force_turbo=1` only for a card whose settings hold a
  clock, and `card_settings` (`:525-527`) gives one to a bench set alone.
  A normal card's `config.txt` fixes the core clock (`core_freq`,
  `core_freq_fixed`) and has no line for the ARM clock; the comment at
  `:142-144` says no system on the board asks the firmware for a clock.
* **The rows.** `abi/formats/vc_property.txt:73-75` declares two tags,
  the VL805's notification and the set of a firmware GPIO, and a row
  carries two words (`:88`). `config/platforms/raspi4b.json` has those
  two rows and a key `arm_clock_hz`, 1500 MHz, which only the card writer
  reads (`tools/lib/erx/platform.rb:155`).
* **The call.** Fiasco's root backend sends a row and returns its answer
  (`liberx/backend/fiasco/vc_mbox.c:108`), and the mailbox core copies a
  tag's answer window (`kernel/core/vc_property.c:85-86`). The domain
  library's two firmware entries drop the answer and return a status
  (`liberx/system/dom_apply.c:1462-1495`), and the device service offers
  the bridge's notification and `power/2` alone
  (`erlang/apps/erx_domain/src/erx_devices.erl:58-60`).
* **The readings.** The sensor driver is designed and not built: no
  reading's tag is declared and nothing polls, so no measured clock rate
  reaches erXos on any board.
* **Frequency.** No module, inspection path or control names a CPU's
  level.
* **Busy time and idle.** On Fiasco a CPU's record reports no idle time
  ([design-fiasco.md](design-fiasco.md#reporting-kernel-objects)) and a
  group's CPU time is `unsupported` (FD15). Fiasco's idle thread stops
  the CPU until its next interrupt and enters no deeper state by default
  (`fiasco/kernel/src/kern/kernel_thread.cpp:259-276`); whether a
  platform of the fork replaces that default was not searched for.

## Requirements

Each names the consumer that needs it.

1. **Full speed without a setting on the boot medium.** On a platform
   whose CPU level software must set, the CPUs run at the level the
   platform sustains, from boot until something asks otherwise. The
   consumer is every CPU-bound workload: the Pi 4's factor of 2.5.
2. **One model for every platform.** A list of levels, a range in which
   the hardware chooses, levels with a power each, and a machine with
   more than one clock are described the same way, combined by the same
   rule and shown on the same surfaces, so a port adds a driver and
   record rows. The consumers are the Pi 5 and the ports after it.
3. **Several parties, none aware of the others.** More than one party
   can bound a clock at once, and a party's end removes its bound. The
   consumers are the operator's limit and the service's own floor, then
   a cap for heat or the battery and a domain's deadline.
4. **An upper bound wins over any demand, and survives the service's
   restart.** The consumer is whoever caps a clock to protect something:
   a supply, an enclosure, a battery.
5. **The platform's own limits are respected and shown.** The consumer
   is the operator who asks why a board is slow.
6. **Never fabricate.** A value the platform did not report is not
   shown, and a machine with no control shows none.
7. **PL2 and the closed sets hold.** No caller chooses what the firmware
   is asked.
8. **Only root limits a clock, and a domain raises one only by its own
   work.** A domain's work, within its grant, and the deadline reports
   its facet row allows are the only things outside the system domain
   that raise a clock, and neither passes a cap.
9. **Benchmarks keep one known clock** for every system compared.
10. **A failing platform interface costs one retry per retry period**,
    shows as a status, and stops no other service.
11. **No more energy than the work needs, where the board says what
    levels cost.** The clock runs at the cheapest level that keeps up
    with the work, and an idle CPU sleeps as deep as its wake limit
    allows. The consumer is the first battery-powered board.
12. **Following costs nothing the user sees.** A burst of foreground
    work on a resting clock reaches the sustained level after a bounded
    stretch of work, and no timer fires late because a CPU slept deep.
13. **A resting machine stays at rest.** While no clock has work to
    follow, the frequency service runs no timer and makes no kernel
    call.
14. **What an app can make the machine spend is bounded and shown.** The
    consumer is the user of a battery-powered device, and the security
    commitment that one domain's spending is bounded and declared.

Non-goals, each for want of a consumer or because another design owns
it: clocks of devices, which their drivers' designs own; voltages and
overclocking; suspending the whole machine to memory or disk, which is a
design of its own; a temperature controller for a board whose platform
does not throttle by itself, which that board's port designs on the cap
this design gives it; the energy of displays, radios and other devices;
a limit that outlives a boot; a level chosen per thread.

## The construction: bounds, and the cheapest level that is fast enough

The terms that carry the design:

* A **CPU clock** is the CPUs that share one control of how fast they
  run, together with that control. Arm SCMI calls it a performance
  domain, "a set of devices that always have to run at the same
  performance level" (SCMI 4.5), and ACPI a dependency domain; erXos
  keeps "domain" for its unit of isolation. The control is a clock's
  rate on the first boards and whatever the platform makes of a level on
  others.
* A **level** is a number on the clock's scale. The scale is linear: a
  level twice another does about twice the work in the same time. A
  clock's levels are a **list**, a short ascending one, or a **range**,
  every whole number between two ends. Three levels are named on every
  clock: the **lowest**, the **highest**, and the **sustained** level,
  the highest that every clock of the machine can hold at once under
  normal conditions. A fourth, the **efficient** level, is named where
  the platform or the record tells it: the level at which a unit of work
  costs the least energy.
* A **bound** is a floor, a cap or a wake limit on one clock. A
  **floor** asks for at least a level, a **cap** for at most one, and a
  **wake limit** for idle states that wake within a time
  ([Idle states](#idle-states)). Every bound has a **holder** and ends
  when the holder does.
* The **service's floor** is the one floor the frequency service holds
  for itself on every clock.
* The **cost** of a level is what the clock's CPUs draw carrying a given
  amount of work at it, by the record's figures
  ([Where demand comes from](#where-demand-comes-from)).

Two pure functions of `erx_cpufreq_core` carry the rule.

`resolve/2` turns a clock's levels and the bounds held on it into a
range and a limit:

```
high = the lowest level any cap names, or the highest level if no cap is held
low  = the lower of high and the highest level any floor names
wake = the shortest wake limit held
```

`want/3` gives the service's floor:

```
the lowest level,
    if the platform chooses its own level inside the range;
the sustained level,
    if the record states no cost for the clock's levels,
    or the kernel reports no busy time for its CPUs;
otherwise the cheapest level, from the lowest to the sustained,
    that is fast enough for the foreground work its CPUs did,
    and the sustained level if none is.
```

The service hands the driver a **request**, the range `low..high` for a
platform that chooses its own level and `low..low` for one that does
not. Each requirement then follows:

* **Full speed without a setting.** On a clock whose record states no
  cost, the service's floor is the sustained level, so the clock stands
  there whenever nothing else is held. On the Pi 4 that asks the firmware
  for 1500 MHz once at boot, which is also what ends the firmware's
  first-minute turbo without dropping the clock.
* **One model.** A firmware's rates and SCMI's levels are lists, CPPC's
  scale is a range, and each has a lowest, a sustained and a highest
  member. SCMI's limits and CPPC's minimum and maximum are `low` and
  `high`. Nothing in the rule reads a frequency
  ([Other platforms](#other-platforms)).
* **Parties that do not know each other.** A holder states its own
  bound. The maximum of floors and the minimum of caps and of wake
  limits do not depend on order, so no holder saves, restores or learns
  another's bound.
* **A cap wins** because `low` is computed after `high` and never
  exceeds it. A floor above a cap is not an error; it has no effect
  while the cap is held and takes effect when the cap goes.
* **Nothing to restore.** When a bound ends, the rule runs over the
  bounds that remain. FreeBSD's stack of saved levels, its priorities
  and its `EPERM` have no counterpart.
* **No modes.** FreeBSD's `powerd` modes are positions of the service's
  floor: `maximum` is that floor on a clock with no stated cost,
  `minimum` is a cap at the lowest level, and `adaptive` is the floor on
  a clock whose cost is stated. A battery saver is a cap, and a
  preference for speed is a floor. No enumeration of modes exists to
  extend.
* **Standing is following with nothing to compare.** A record without
  figures says no level is cheaper than another, so the fastest level
  the platform sustains is the answer for any work, and nothing is
  measured to find it. The same function gives every other board its
  level; no switch selects a governor.
* **The platform's limits** are outside the rule on purpose. What the
  platform delivers is read back, and a difference the platform explains
  is shown, not corrected
  ([What the platform delivers](#what-the-platform-delivers)).
* **PL2 and the closed sets** hold because on a firmware clock a level
  is a row the build derived ([CPU clocks and levels](#cpu-clocks-and-levels)).

## CPU clocks and levels

**The platform record** lists a platform's CPU clocks under `cpu_clocks`.
The Raspberry Pi 4's, in `config/platforms/raspi4b.json`:

```json
"cpu_clocks": [
  {
    "name": "arm",
    "firmware_clock": "arm",
    "levels": [600, 1500],
    "sustained": 1500
  }
]
```

| Key | Meaning |
| --- | --- |
| `name` | the clock's name on every surface, here the firmware's own |
| `firmware_clock` | the control: a member of the closed set `fw_cpu_clock`. A clock with another kind of control names that instead, and its levels may come from the platform at boot ([Other platforms](#other-platforms)) |
| `levels` | the list, ascending. On a firmware clock a level is the rate in megahertz, so a level's frequency is the level times 1,000,000 Hz and is not written |
| `sustained` | one of the levels |
| `efficient` | one of the levels at or below `sustained`; absent where neither the board's maker nor a measurement names one |
| `busy_uw`, `idle_uw` | one figure per level, in microwatts: what one CPU of the clock draws while it runs at the level, and while it waits for an interrupt at it. Absent on a board whose levels' cost is not recorded, the Pi 4 among them |
| `cpus` | a mask, for a clock that covers only some CPUs; without it the clock covers the platform's `cpuset` |
| `speed` | on a machine with more than one clock, the work one CPU of this clock does at its highest level, in thousandths of the machine's fastest CPU at its highest ([More than one clock](#more-than-one-clock)) |

A record also lists the board's idle states and its wake limit, under
`idle_states` and `wake_limit_us` ([Idle states](#idle-states)). QEMU
`virt`'s record has neither key and no `cpu_clocks`.

The Pi 4's two levels are the firmware's documented bottom and top for
the board, the two FreeBSD's driver offers. A rate between them has no
consumer; a record gains a level when one does. It gains `busy_uw` and
`idle_uw` when a recorded measurement of the board at each level shows
that the service's floor would then come to rest below the sustained
level ([Performance](#performance)); the figures are that measurement's.

The record's `arm_clock_hz` goes. The clock a bench set's `config.txt`
holds is the sustained level of the clock whose control is the
firmware's `arm`
([design-bench.md](design-bench.md#the-boards-arm-clock)), so the board's
rate is stated once.

**What the generator checks**, each for the failure it prevents:

| Refused | The failure |
| --- | --- |
| a level list that is empty, not ascending or has a level twice | "lowest" and "highest" would not be the list's ends, and the rule orders levels |
| a `sustained` or an `efficient` that is not one of the levels, or an `efficient` above `sustained` | the service's floor would name no level, or rest above what the board sustains |
| a CPU outside the platform's `cpuset`, or in two clocks | two levels in force for one CPU |
| a `firmware_clock` outside `fw_cpu_clock` | a row could set a clock that devices divide |
| for a firmware clock, a level above 4294 | the request's rate is one word of hertz |
| `busy_uw` or `idle_uw` with other than one figure per level, one without the other, or a level whose `busy_uw` is below its `idle_uw` | a level's cost would be undefined, or work would cost less than none |
| more than one clock whose levels the record lists and one of them without `speed`, or a lone clock with it | the policy would compare CPUs it has no ratio for |
| clocks that, taken from the slowest to the fastest, are not the CPUs' own order from some position | no run could go from cheap CPUs to fast ones ([More than one clock](#more-than-one-clock)) |
| a record row that names `set_clock_rate` itself | a row with a clock id and a rate of the record's choosing |

**The tag.** `abi/formats/vc_property.txt` gains one member of the closed
set of tags, beside those of
[design-board-sensors.md](design-board-sensors.md#the-requests):

| Tag name | Tag | Belongs to | Request | Window | Least answer | Decoded as |
| --- | --- | --- | --- | --- | --- | --- |
| `set_clock_rate` | `0x00038002` | machine | 12 bytes: the clock's id, the rate in hertz, and the "skip setting turbo" word, 0 | 8 | 8 | `id_value` |

and the closed set `fw_cpu_clock`, whose one member is `arm`, the
firmware's clock id 3. CORE, SDRAM and V3D are not members: the UARTs and
buses divide the core clock, which `config.txt` fixes, the Pi 4 does not
support another SDRAM rate (`overclocking.adoc:42`), and the V3D clock
belongs to the GPU driver's design. A row carries up to three words, so
`vc_row_words` is 3.

The third word is 0 in every row, a fact of the tag written once in its
declaration. With 0 the firmware raises the voltage with the rate, as its
interface describes for a client that sets the ARM clock above its
default; with 1 it would raise the rate alone. In FreeBSD's 8-byte
request the word after the rate is the buffer's end tag, 0, which is
where a firmware that reads a third word would find it, so FreeBSD's
sets would ask for the same. Both statements are inferences until probe
F1 records the core voltage before and after a set, and a finding
against them comes back to this design before a row is sent.

**The rows.** The generator derives one machine row per level of each
firmware clock, named after the clock and the level, `arm_600` and
`arm_1500`, with the tag `set_clock_rate` and the words the clock's id,
the level's rate in hertz and 0. It writes them after the machine's
reading rows, each clock's in level order. This is how a power line's two
rows are derived from the line's declaration
([design-bluetooth.md](design-bluetooth.md#the-power-line)): the record
names a member of a closed set, and the words that reach the firmware
come from the ABI's declaration and the record's checked list.

**The manifest** carries two tables beside the firmware requests
([design-abi.md](design-abi.md#devices-and-partition-windows)):
`cpu_clocks`, each row a name, a CPU mask, the control, the index of its
first level and its level count, the positions of its sustained and
efficient levels, its speed and the index of its first row among the
machine's rows; and `cpu_levels`, each row a level, its frequency in
hertz and its two powers, each 0 where the record states none.
`abi/formats/cpufreq.txt` holds their bounds, `cpu_clocks_max` and
`cpu_levels_max`, and the service's constants named below, each an
estimate for its measurement to confirm or replace. The domain library's
boot view reads the tables as it reads the placed devices, and
`erx_devices:cpu_clocks/0` returns them.

## Bounds

A bound is a kind, `floor`, `cap` or `wake`, a clock, a value and a
holder. A floor's or a cap's value is a level of the clock, and a wake
limit's is a time in microseconds.

| Holder | Bound | Lives until |
| --- | --- | --- |
| the service itself | its floor, at the level `want/3` gives; and a wake limit at the record's `wake_limit_us` | the service ends, and its next incarnation holds them again |
| `operator`, the service on root's behalf | the cap of the last `limit` command | `limit CLOCK none`, or reboot |
| a process of the system domain | the floor, cap or wake limit it asked for with `erx_cpufreq:hold/3` | `erx_cpufreq:release/1`, or the process's end, which the service's monitor reports |
| a domain's `pace` report | the floor the report earned ([The pace facet](#the-pace-facet)) | the report's lease, 500 ms, unless a later report renews it; the domain's end |

The third kind is the shape every further party inside the system
domain takes: a cap for heat or the battery
([Caps for heat, power and the battery](#caps-for-heat-power-and-the-battery)),
or a device's wake limit ([Idle states](#idle-states)).

A party states a level as a number on the clock's scale. A cap is held
at the highest level not above the number, so a cap of 1000 on the Pi 4
is a cap at 600 and never one at 1500, and a number below the lowest
level is refused. A floor is held at the lowest level not below the
number, and at the highest for a number above it. On a range every whole
number in it is a level.

**The bounds outlive the service process.** They are kept in one table
that `erx_cpufreq_keeper` holds whenever no service process does: the
table's heir is the keeper, the service takes the table at its start and
the keeper takes it back at the service's end. The keeper has no other
job and reads no input, so nothing a platform, a session or a domain
sends can end it. A restarted service finds every bound that was held,
monitors each process holder again, and drops the bound of a holder that
ended meanwhile. So a cap someone holds to protect a supply or an
enclosure is in force again with the service's first request and is
never forgotten by a crash, and an operator's limit lasts until `none`
or reboot.

Whenever a clock's bounds change, the service runs `resolve/2` and, if
the request changed, sets the clock
([Setting a level](#setting-a-level)); if the wake limit changed, it
hands the limit to the kernel ([Idle states](#idle-states)).

## Setting a level

**The driver seam.** The service reaches a platform's control through a
driver module, a behaviour of three calls. Each returns at once.

* `describe(Clock)` starts reading the clock's scale. The result reaches
  the service as a message: the levels, as a list or a range; the
  sustained level and the efficient one if the platform names it; each
  level's frequency and powers where the platform gives them; whether
  the platform chooses its own level; and the least time the platform
  wants between two sets. A platform whose record lists the levels
  answers from the manifest's tables without asking anything.
* `set(Clock, Min, Max)` starts a set of a request. Its result is the
  platform's acknowledgement and nothing more: `ok`; `{ok, Applied}`
  where the acknowledgement itself says what the platform put in force;
  `unsupported`; or `{error, Reason}`.
* `read(Clock)` returns the platform's latest reading of the clock
  without asking the platform: when it was taken; `applied`, the range
  the platform says is in force; `delivered`, the level its CPUs ran at
  over the reading's span; `frequency`, their rate in hertz;
  `limited`, whether the platform reports that it holds the clock down;
  and `available`, the highest level the platform says it can hold at
  present. Each is a value or a status. The driver tells the service
  when a reading has changed.

So an acknowledgement, the controls in force and the performance
delivered are three things a platform may give separately, late or not
at all, and the service assumes none of them from another. The manifest's
control names the driver. The seam is where a port's code goes, and it
is what the service's tests stand a model in for.

**The Raspberry Pi's driver**, `erx_cpufreq_vc`, describes its clock
from the manifest: a list, the service chooses the level, and each
level's frequency is its megahertz. A request is one level, since the
service chooses, and the driver sets that level's row. It asks the
device service with `erx_devices:cpu_clock(Clock, Level)`, and the
device service's firmware worker makes the request through
`erx_domain_lib:firmware(machine, {cpu_clock, Clock, Level})`
([design-system.md](design-system.md#devices), "Firmware requests"). The
library resolves the clock and the level to a row of the manifest's
tables, refuses a clock or a level the tables lack with `einval`, and
returns the row's answer, at most the tag's 8 bytes. On erXos's kernel
the same row is a machine row of `erx_firmware_request`; nothing is
added to the call.

**The firmware's answer** is decoded by `erx_cpufreq_vc:answer/2`, a
pure function of the clock's firmware id and the reply:

| Reply | Result of the set |
| --- | --- |
| `{ok, <<Id:32/little, Hz:32/little>>}`, `Id` the clock's firmware id, `Hz` above 0 | `{ok, Applied}`, `Applied` the rate to the nearest megahertz |
| the same with `Hz` 0: the firmware has no such clock (wiki 391) | `unsupported` |
| an answer of other than 8 bytes, or whose `Id` is not the clock's | `{error, malformed}` |
| `{error, enotsup}`: the firmware ignored the tag | `unsupported` |
| `{error, eproto}` | `{error, malformed}` |
| `{error, etimedout}` | `{timeout, 1000}` |
| `{error, ebusy}` | `{error, busy}` |
| `{error, failed}`: the device service ended | `{error, failed}` |
| no answer within `erx_firmware_worker:deadline/0` | `{timeout, 5000}` |

An applied level that is not the level asked is the firmware clamping,
which its interface allows. It is shown as applied, logged once, and not
asked for again: the platform has said what it gives.

**One set at a time, and a tenth of the time.**
`erx_cpufreq_core:step/3` is the state machine of one clock: it takes an
event and the time and returns the next state and at most one set to
send. Its rules:

* A clock has at most one set in flight. The state that waits for an
  acknowledgement holds its deadline, `erx_firmware_worker:deadline/0`
  on the Pi, and `next_deadline/1` reports it.
* A request that changes while a set is in flight is remembered; when
  the acknowledgement arrives and the request sent is not the request
  wanted, the service sets again. The latest request wins, and no queue
  forms.
* The next set of a clock starts no sooner after the last one's
  acknowledgement than the longest of three times: `cpufreq_set_gap_ms`,
  10 ms; nine times what the last set took; and the least time the
  platform's description asks for. So the sets of one clock hold the
  platform's worker for at most a tenth of the time, whatever causes
  them: an operator's writes, a domain's reports and the service's own
  floor together. That is the bound on the firmware work any party can
  induce, and it needs no account of who asked.
* An acknowledgement past the deadline belongs to a retired attempt and
  is dropped by its reference.
* `unsupported` is a verdict for the life of the service: nothing more
  is sent for that clock.
* Any other failure is tried again `cpufreq_retry_ms`, 5 s, after it,
  never sooner ([What the platform delivers](#what-the-platform-delivers)).

**At start.** The service's `init/1` takes the bounds table and the
clocks' names and returns; it sends nothing. The descriptions and the
first sets go out from the first message it handles, so no answer of a
platform can fail or delay its start
([design-recovery.md](design-recovery.md#restarts-are-paced)). The
service depends on no configured domain, so it runs wherever the system
domain's services do, the rescue configuration included, where a board
left at its lowest level would be as slow as on any other boot.

**Log lines** go through `logger` to the system log. Each is fixed text
around numbers the service computed, so nothing the firmware wrote is
printed.

| Event | Level | Line |
| --- | --- | --- |
| a set acknowledged for a request that differs from the last acknowledged one | notice | `erx_cpufreq: arm: 1500`, or `erx_cpufreq: arm: 600 to 1500` for a range |
| an applied level that is not the level asked | warning | `erx_cpufreq: arm: asked for 1500, the platform set 1200` |
| the verdict | warning | `erx_cpufreq: arm: the platform does not set this clock` |
| the first failure of a run of failed sets | error | `erx_cpufreq: arm: set failed (timeout); trying again every 5 s` |
| the first success after failures | notice | `erx_cpufreq: arm: 1500 after 3 failed sets` |
| a setting the platform lost | warning | `erx_cpufreq: arm: running at 600, not the 1500 set; setting it again` |

On a clock that follows the load, the first line is written for a change
of the range the bounds allow and not for each move of the service's
floor, which `/proc/cpufreq` shows.

## What the platform delivers

The service checks a clock when its driver reports a reading and when a
failed set's retry time comes. No timer runs for a clock whose last set
succeeded. On the Pi the reading is the sensor driver's snapshot, read
locally when the sensor driver says a poll has ended: `arm_clock`, the
measured rate of the firmware clock the member of `fw_cpu_clock` names,
gives `delivered` and `frequency`; the throttle flags give `limited`,
true when `under_voltage`, `arm_capped`, `throttled` or
`soft_temp_limit` is set and a status when the flags' reading has none;
`applied` is what the last acknowledgement said; and `available` is
`unsupported`. The generator finds the reading for a clock by its tag and
id; no declaration pairs them by hand. A check sends no request to the
platform unless it decides to set.

`erx_cpufreq_core:verdict/2` decides by the first row that applies:

| The clock's state at a check | Decision |
| --- | --- |
| the verdict is `unsupported` | nothing |
| a set is in flight, or the time between sets has not passed | nothing |
| the last set failed and its retry time has come | send the request again |
| the reading was taken before the last acknowledgement | nothing |
| the reading's `limited` is anything but a known `false` | nothing: the platform's limit, or doubt about it, authorizes no set |
| the reading's `applied` is a value and is not the request | the platform lost the setting: send the request again |
| the service chooses the level, and the reading's `delivered` is a value more than `cpufreq_tolerance`, 2 percent, from it | the platform lost the setting: send the request again |
| otherwise | nothing |

The table tests the contract the platform has, not one remembered
frequency. A platform that holds the level asked is expected to deliver
it. A platform that chooses its own level moves anywhere in the range it
was given and may leave it for reasons of its own, as CPPC allows above
the maximum "in the event it is necessitated by internal package
optimization" (8.4.6.1.2.1), so its `delivered` never causes a set; only
its controls reading back as other than the request does.

`limited` in the record is the platform's own report, kept as the
reading gives it and never derived from the comparison. A clock capped
at its lowest level on a board whose supply is weak reads `limited`
true although its rate is the rate asked.

So the service distinguishes three things a slower clock can mean. The
platform said so in its acknowledgement: shown, and left. The platform
holds the clock for heat or supply: shown as `limited`, and left, since
a set would be refused or would work against the board's own protection.
The platform dropped the setting without saying: set again, once a
check. When a limit ends, the platform either returns to the request by
itself or the next check finds the difference and sets it.

The tolerance is the one the benchmarks use for the same comparison
([design-bench.md](design-bench.md#the-boards-arm-clock)).

A platform with no reading of a clock, the Pi 4 in a runtime without the
sensor driver among them, answers `unsupported` for each: the check then
acts on failed sets alone, and the record shows what was applied and
nothing delivered.

**Recovery** follows [design-recovery.md](design-recovery.md#the-ladder).
The service talks to one peer, the platform's control, with one
operation, a set. A set is safe to repeat: it names the request wanted,
and the latest wins, as a display frame does
([design-recovery.md](design-recovery.md#retry)). No rung below a restart
applies, since erXos can neither cancel a request the firmware holds nor
reset the firmware, and the mailbox's state is the kernel's. What
remains is the ladder's paced top: one attempt per retry period for as
long as sets fail, and no attempt limit. A mailbox that timed out answers
every later request of the boot at once
([design-kernel.md](design-kernel.md#firmware-requests)), so those
attempts cost a call each and touch nothing. The one final verdict is a
platform that says it does not set the clock.

## Where demand comes from

On a clock whose record states no cost, demand is not measured: the
service's floor is the sustained level, the highest the platform holds,
so nothing a party could ask for within it is missing. On a platform
that chooses its own level the hardware measures it, inside the range
the bounds give. This section is what the service does on the clocks
that remain: those whose record states `busy_uw` and `idle_uw`, or whose
platform reports powers or an efficient level, and leaves the choice to
the service.

### The cost of a level

For a clock of `N` CPUs, the cost of carrying work `W` at level `L` is

```
cost(L, W) = N * idle(L) + W * (busy(L) - idle(L)) / L
```

`W` is the foreground work the clock's CPUs did over the span measured,
in units of the scale: a CPU that was busy a fraction `f` of the span
while the clock delivered level `D` did `f * D`. The first term is what
the CPUs draw doing nothing at the level, and the second what the work
adds, since at level `L` the work keeps a CPU busy for `W / L` of the
time. `erx_cpufreq_core:cost/3` is this function. Where a platform
reports a power per level and nothing for idle, as SCMI does, `idle` is
0 at every level. Where it names only an efficient level, as CPPC does,
levels are ordered without figures: a level at or above the efficient
one costs more the higher it is, and a level below it is taken to cost
more than the efficient one.

The function is asked three questions:

| Question | Answer |
| --- | --- |
| which level a clock runs at | `want/3`: the level of least cost among those fast enough; of several that cost the same, the one it answered last, and otherwise the fastest, so the floor never moves for nothing |
| on which clock a group's work runs | the clock where the work costs least and fits ([More than one clock](#more-than-one-clock)) |
| what level a power budget allows | `cap_for/3`: the highest level whose cost for the work measured is within the budget ([Caps for heat, power and the battery](#caps-for-heat-power-and-the-battery)) |

Racing to idle and slowing down are the two ends of the first answer.
Where idle power is the same at every level and the work's added cost
per unit falls as the level rises, the cheapest level is the sustained
one and the clock stands. Where a lower level adds less per unit of
work, the clock comes to rest there. Nothing chooses between the two but
the board's figures.

### What the kernel measures

The frequency service keeps no account of load. The kernel's charge
function is the one account of CPU time, and it gives the service three
things, each used only on a clock that follows:

* **Each CPU's times.** The CPU report of `erx_object_info` carries, with
  the idle time it has, the time the CPU ran **background work**, threads
  at an urgency below `ERX_URGENCY_BACKGROUND`, 16. The charge function
  adds a stretch to that time when the running thread's urgency is below
  the line. Foreground time is the rest of a span: what is neither idle
  nor background.
* **A notice.** `erx_cpu_watch(res (POWER), cpus, irq (TRIGGER) or
  ERX_CAP_NULL, rate, depth_ns)` arms one notice. Each CPU of `cpus`
  keeps a **fill**, a time that starts at 0: it rises by the length of
  every stretch of foreground work the CPU runs, and falls, never below
  0, by `rate` thousandths of all the time that passes. When a CPU's
  fill reaches `depth_ns` the kernel triggers the IRQ object once and
  disarms the watch. A notice therefore says that over some stretch
  since the arming a CPU ran foreground work for `depth_ns` longer than
  `rate` thousandths of the stretch: a CPU that works without pause
  rings after `depth_ns * 1000 / (1000 - rate)`, and one that works at
  or below the rate never does. The call has the shape of a budget's
  watch ([design-kernel.md](design-kernel.md#budgets), "Watching"):
  arming again starts the fills afresh with other figures,
  `ERX_CAP_NULL` disarms, and a CPU is in at most one watch, a second
  being `ERX_EBUSY`. The crossing is found as a quota's exhaustion is:
  while a watched CPU runs foreground work, its one-shot timer is armed
  no later than the moment its fill would reach the depth, and the
  trigger is an effect the charge returns. An idle CPU's fill only
  falls, so a watch arms no timer on an idle CPU and wakes none.
* **What the work cost.** `erx_cpu_configure(res (POWER), cpus, power_uw,
  wake_ns)` gives each CPU of `cpus` the power its running time is
  charged at and the wake limit of its idle states
  ([Energy as a budget](#energy-as-a-budget), [Idle states](#idle-states)).

The kernel decides nothing about a level. It reads no model and no
bound, and makes no request to a platform.

### The service's floor follows

`erx_cpufreq_core:follow/3` is the pure state machine of the service's
floor on one clock. Its inputs are a notice and a look; its outputs are
the floor, a watch to arm and whether to look again.

* **A CPU is fast enough at level `L`** when its foreground work fits in
  `cpufreq_target`, 800 thousandths, of its time there: `f * D` is at
  most 0.8 `L`. A CPU busy for more than `cpufreq_saturated`, 950
  thousandths, of the span may have had more work than it showed, so
  only the sustained level is fast enough for it. Where the driver reads
  no delivered level, `D` is the level asked.
* **A look sets the floor to `want/3` of the span since the last look.**
  It reads each CPU's times once. Looks run every `cpufreq_look_ms`,
  200 ms, from a notice until a look finds the clock **at rest**: its
  busiest CPU under `cpufreq_quiet`, 10 thousandths, of foreground work.
  That look sets the floor to `want/3` of no work and is the last.
* **A watch stands at the lowest rate of work for which `want/3` would
  give a faster level than the floor**, and nowhere when no rate would.
  On a board where the lowest level that is fast enough is always the
  cheapest, that rate is the target. On one where a faster level is
  cheaper for moderate work, it is lower while the clock rests.
* **A notice starts the looks, if none run.** A notice at the target
  rate first raises the floor to the sustained level, before anything is
  read: a CPU that fills its level may be at the start of any amount of
  work, and when in doubt the answer is performance. A notice at a lower
  rate leaves the floor to the first look.
* **A watch's depth** is `cpufreq_patience_ms`, 4 ms, less the watched
  rate's share of it, so a CPU that works without pause rings after 4 ms
  whatever the rate, and shorter work never rings by itself.

So the floor rises on an event and falls on a slow look, and a clock at
rest has a watch armed and nothing else: no timer and no call. A burst
that starts on a resting clock runs at the resting level for at most
4 ms of work and the time the notice and the set take, which the first
board measures ([Performance](#performance)). Steady work below the
target is fast enough where it runs and is left there.

The rule for a standing clock is this one with nothing to do. Its floor
is the answer for any work, so no rate of work would change it: no watch
is armed, no notice comes and no look runs. A board whose figures make
the sustained level the cheapest for every amount of work stands the
same way. On a platform that chooses its own level the floor is the
lowest level and the hardware follows the load inside the range; no
watch is armed there either.

### Background work

Work at an urgency below `ERX_URGENCY_BACKGROUND` is background work. It
counts as no demand: the watch does not count it and `want/3` does not
see it, so it runs at whatever level foreground work or rest gives the
clock, and on a machine with more than one clock the policy gives it the
cheapest CPUs. The line is below every group's default base urgency
([design-system.md](design-system.md#resource-policy)), so no work is
background until something places it there:

* the resource policy, by a group's base and ceiling, for a domain whose
  row says its work can wait;
* a runtime, by the urgency it runs an executor at while the executor
  holds only work its programmer marked as able to wait, where its
  group's range reaches below the line.

This is what Apple's background class and Windows's "Eco" level do, with
no class beside the scheduler's own ordering: the urgency that says a
thread runs after others also says its work is worth no extra power.
Which rows and which Erlang priorities map below the line is the
policy's and the runtime's to state when the first such work exists
([Order of work](#order-of-work)).

### The pace facet

A domain that does its work in cycles against a deadline, a frame every
16.7 ms or a buffer of sound every 10, knows something the kernel does
not: how long a cycle took and how long it may take. It says so through
the `pace` facet. `abi/services/pace.txt` declares `service pace` with
one operation, `cycle`, and the limits `pace_ns_max`, 10 s, and
`pace_count_max`, 65535; the manifest serves it from the system domain
as messages, as it serves `clock`
([design-time.md](design-time.md#the-clock-facet)), and the frequency
service answers it. A request is

```erlang
{cycle, Target, Actual, Count}
%% Target :: 1..?ERX_PACE_NS_MAX     the time a cycle may take, ns
%% Actual :: 0..?ERX_PACE_NS_MAX     the longest cycle since the last report, ns
%% Count  :: 1..?ERX_PACE_COUNT_MAX  the cycles since the last report
```

`erx_pace_facet:decode/1` answers the request or `{error, badarg}` for
anything else; it creates no atom and never raises. The client library,
`erx_pace`, takes every cycle's two times and sends a report when a
cycle overran its target, when the ratio of the two moved by more than
an eighth since the last report, or when half the lease has passed with
cycles running. A steady pipeline therefore sends four reports a second,
and one that stops sends none.

The service works out what the report earns with
`erx_cpufreq_core:earned/4`, from the report, the level `D` the clock
delivered since the caller's last report, and `C`, the CPU time the
kernel charged the caller's group over that span divided by `Count`.
`S` is the part of a cycle that a faster clock shortens: `C`, or
`Actual` where `C` is the longer, as it is for a cycle that ran on
several CPUs at once.

| The report | Earns |
| --- | --- |
| `C` is under `pace_backing`, 125 thousandths, of `Target` | nothing, `unbacked`: by the kernel's own count the cycle was less than an eighth CPU work, so a faster clock would not shorten it |
| the cycle's waiting, `Actual - S`, is `Target` or more | nothing, `unreachable`: no level meets the target |
| otherwise | a floor at `D * S / (Target - (Actual - S))`, the level at which the cycle's work fits in what its waiting leaves of the target, held at the lowest level not below it |

The floor is held for `pace_lease_ms`, 500 ms, on each clock the
caller's group runs on, and a later report replaces it. The service
keeps what a report earned as a speed
([More than one clock](#more-than-one-clock)) and gives each clock its
level of that speed, so when the policy moves the group's run to
another clock the floor moves with it at the next report. The answer
tells the caller what it got: `earned`; `capped`, when a cap, the
platform's own limit or the sustained level holds the clock below what
the cycle needs; `unreachable`; or `unbacked`. A caller told `capped` or `unreachable` cannot be helped by
the clock and lowers what it asks of itself, a frame's detail or a
buffer's length.

What bounds a report:

* **Who may send one.** The manifest's facet rows grant `pace`, and an
  app holds it only if its sealed declaration asks for it and the
  board's row offers it, as for any service.
* **How high it reaches.** No report earns a level above the sustained
  one, the ceiling the service's own floor has. A level above it is
  reached only where the platform chooses its own level inside the
  range, or where a process of the system domain holds a floor there.
* **For how long.** A floor lapses with its lease, and a report earns
  one only for cycles the kernel saw the caller's group work in. A
  domain that holds a clock up must keep spending its own CPU time to
  do it, and that time is its grant's
  ([Energy as a budget](#energy-as-a-budget)).
* **How often.** The facet admits a caller's reports within its share
  and one in flight, as every facet does
  ([design-scheduler.md](design-scheduler.md#service-work)).
* **A cap still wins.**

A report can only raise a clock. Lowering it when cycles have room to
spare is `want/3`'s work, from the same CPUs' busy time.

## Idle states

A CPU with nothing to run waits for an interrupt. That wait is the
shallowest **idle state**, the only one every platform has and the only
one a record does not list. A record lists the deeper states its
platform offers under `idle_states`, shallowest first:

| Key | Meaning |
| --- | --- |
| `name` | the state's name on every surface |
| `wake_us` | the worst-case time from an interrupt to the CPU running again, ACPI's worst-case wakeup latency |
| `residency_us` | the time after which the state has saved more than it cost to enter and leave, ACPI's minimum residency |
| `enter` | the platform's own word for entering it, which the architecture's layer passes on ([design-arch-aarch64.md](design-arch-aarch64.md#idle-states)) |
| `loses_state` | present when the CPU's registers do not survive the state, what ACPI's context loss flags say (8.4.3.3.5): the CPU then comes back through its architecture's start path, which restores them |
| `shared` | present when the state powers down more than the one CPU: the platform enters it only when every CPU sharing it has asked for it |

The generator refuses a list whose `wake_us` or `residency_us` does not
rise from each state to the next, since "deeper" would then not mean
slower to wake and longer to pay, and one longer than `idle_states_max`,
8. A record lists only states from which every interrupt erXos uses
still wakes the CPU; one that powers down what an interrupt needs is
left out, the duty ACPI states for its own tables (8.4.3.3.7). What
wakes a CPU from a state in which its own timer does not run is the
architecture binding's to state, with the first board whose record
lists such a state. The list reaches the kernel as the record's firmware
rows do, checked by the build, and nothing writes it after boot.

**The kernel chooses.** The idle thread of
[design-kernel.md](design-kernel.md#per-cpu-state) asks one pure
function before it waits:

```
erx_idle_pick(states, wake, sleep) =
    the deepest state whose wake time is within wake
    and whose residency is within sleep; the plain wait if none
```

`wake` is the CPU's wake limit. `sleep` is the shorter of two times: the
time to the CPU's next armed deadline, which its timer wheel knows
exactly, and the median of the CPU's last eight idle stretches, which
stands for the interrupts nobody can predict. The function reads no
hardware, builds for the host and is tested there.

**No timer is late because a CPU slept deep.** The idle thread arms the
CPU's wake for the state's `wake_us` before its next deadline. So only
what cannot be predicted pays for depth, a device's interrupt and a wake
from another CPU, and the wake limit bounds that.

**The wake limit is a bound.** It combines by minimum and ends with its
holder, as a cap does. The service itself holds one at the record's
`wake_limit_us` on every clock. That key is 0 where the record has none,
so a board sleeps no deeper than the plain wait until its record says
what wake time its users accept, and the scheduler's wake-latency figure
([design-scheduler.md](design-scheduler.md#requirements)) holds as it
stands on every board that does not. Other holders can only shorten it:
the device service holds a device's `wake_limit_us`, a key of its
manifest row, on the clocks its driver's group may run on while the
device is placed, for a device whose buffer overruns sooner than a deep
state wakes. The service hands each clock's limit to the kernel with
`erx_cpu_configure` when it changes.

The kernel reports each CPU's time in each state and the number of times
it entered it, and `/proc` shows them
([The inspection record](#the-inspection-record)).

## More than one clock

On a machine whose CPUs share one clock, as the Pi 4's do, a level
changes every group's work by the same factor and no share between
groups moves. A machine with fast CPUs and slow ones has a clock for
each kind, and where a group runs then matters as much as how fast.

**Concurrency and speed are two quantities.** A group's capacity stays
what [design-scheduler.md](design-scheduler.md#status-words-and-capacity)
defines: how many CPUs of concurrency it can expect, from which a
runtime takes its count of executors. Four slow CPUs are four CPUs. The
second quantity is a CPU's **speed**: the work it does, in thousandths
of the machine's fastest CPU at its highest level. A clock's speed at a
level is its record's `speed` times the level over its highest level;
where the platform's scale is one for the whole machine, as CPPC's is,
the driver derives each clock's `speed` from the highest levels it reads.
Nothing multiplies a capacity by a speed.

**The policy places a group's run by cost.** The capacity rule of
[design-system.md](design-system.md#resource-policy) chooses each group's
run among the CPUs its cpuset allows. On a machine with more than one
clock it chooses first the clock: the one where the group's measured
work, its CPU time per period at the speed of the CPUs it ran on, costs
least by `cost/3` and fits within `cpufreq_target` of the CPUs it would
get, and for a background group the cheapest clock whether the work fits
or not. A run is the cpuset's CPUs in order from a first position,
wrapping around, so a run that does not fit one clock starts at the
cheaper clock's first CPU and continues onto the faster clock's. ERTS
keeps its load on the first schedulers of its run
(`otp/erts/emulator/beam/erl_process.c:5023-5040`), so light work stays
on the cheap CPUs and only work that needs them reaches the fast ones,
with no decision per wake-up. The kernel balances no load and learns no
speed. The generator refuses a record whose clocks, taken from the
slowest to the fastest, are not the CPUs' own order from some position,
since no run could then go from cheap to fast.

**The policy hears when a speed changes.** On such a machine the
frequency service tells the resource policy each clock's speed in
force, the speed at the lower of its cap and what the platform says is
available, when it moves by more than a tenth and at most once a
second. That is how a cap for heat reaches the placement: the policy
places the next run with the capped clock at the speed it has. A domain
that paces itself hears the same thing in its report's answer.

## Caps for heat, power and the battery

A cap is the one way anything holds a clock down, and the lowest cap
wins over every floor. Three kinds of party hold one:

| Holder | Cap |
| --- | --- |
| root, by `limit` | a level the operator names |
| a process that watches a temperature, on a board whose platform does not throttle by itself | `cap_for/3` of the power its control loop allows, a loop that board's port designs |
| the service that owns a battery's state | `cap_for/3` of the power the battery's state allows: the draw a low charge permits, or a saving the user asked for |

`erx_cpufreq_core:cap_for/3` turns a power into a level: the highest
level whose cost, for the work the clock's last look measured, is within
the budget, and the lowest level when none is. A holder asks again as
the work changes, at most once a look. So a budget in watts needs no
mechanism of its own: it is a cap whose level the cost function gives.
A cap may name a level below the efficient one; ACPI notes such a level
"may actually cause an efficiency penalty, but should reduce the
instantaneous power consumption" (8.4.6.1.1.5), which is what a budget
is for.

The platform's own limits are not bounds. The firmware's throttle on the
Pi, CPPC's guaranteed level and a limit SCMI's platform sets are read
back as `limited` and `available`, shown, and left
([What the platform delivers](#what-the-platform-delivers)).

## Energy as a budget

**The kernel charges energy where it charges time.** The frequency
service gives the kernel each CPU's present power with
`erx_cpu_configure`: the `busy_uw` of the level in force, the level
acknowledged or, where the platform chooses its own, the level last
delivered. The charge function, the one writer of a group's usage
([design-scheduler.md](design-scheduler.md#invariants), S6), adds to
every group on the running thread's path, beside the time, the time
multiplied by that power. The sum is kept in nanojoules, and what a
charge's division leaves over is carried on the CPU to its next charge,
so nothing is lost to rounding. A group's report carries the sum as
`energy`. Idle power is charged to no group. On a clock whose record
states no cost the power stays 0, nothing is added, and a group's
`energy` is shown as `unsupported`.

**An allowance becomes a quota.** A row may state an energy allowance
for a domain or a principal, in milliwatts averaged over the policy's
period. The policy turns it into the group's CPU quota: the allowance
divided by the power the group's work draws per second of CPU time,
which is the busy power of the highest level in its clock's range until
the group has run, and its measured `energy` over its CPU time after.
The kernel enforces the quota as it enforces every quota, and the policy
corrects it each period from what the kernel charged.

So the limit on what a domain can make the machine spend has one
mechanism, the grant: within a period a domain's energy is at most its
quota times the busy power of the highest level in range, whatever it
reports and whatever raised the clock. An allowance is a tighter quota,
and energy is the measurement that sizes it. Sized from measurement, an
allowance holds over the policy's periods and not within one, since the
clock may run higher in the next period than it did in the last. The
kernel has no second quota.

## The scheduler

CPU time has one authority, the kernel, and this design leaves it so.
The frequency service grants no time and changes no grant.

* **Quotas and slices are times.** A group's quota per period, a slice
  and every deadline are measured on the architecture's counter, whose
  rate does not follow the CPU's clock. A lower level makes a slice do
  less work; it does not change who runs, for how long or when.
* **One clock scales every group alike.** On a machine whose CPUs share
  one clock, a level changes every group's work by the same factor, so
  the resource policy has nothing to learn from a level or a limit.
* **Capacity is concurrency.** No level and no speed changes a group's
  capacity or its count of executors
  ([More than one clock](#more-than-one-clock)).
* **What the kernel adds** is measurement and sleep: a counter and a
  watch's fill on each CPU, an energy sum beside each time sum, and the
  choice of an idle state. Each is a pure function over plain data in
  the kernel's functional core. The kernel chooses no level.
* **No level is chosen per slice.** A scheduler that picks a level at
  every dispatch needs a control it can write in the dispatch path. The
  Pi's is a firmware request that a thread waits for, bounded at 1 s;
  the model and the bounds the choice reads live in an Erlang service;
  and the notice already removes the lag a sampling governor has. A
  selector inside the kernel, for a platform whose control is a register
  write, is a measured alternative
  ([Alternatives considered](#alternatives-considered)).

## The inspection record

The inspection schema gains the kind `cpu_clock` at the paths `[cpufreq,
Clock]`, listed at `[cpufreq]`, `visible any` but for its `load` and
`power`, which are `visible all`, reported by `service`, shown as
`/proc/cpufreq/CLOCK/status`
([design-live.md](design-live.md#the-proc-tree)) and by
`erx:i([cpufreq, Clock])`, the host tool and the web client like any
path. `Clock` is the clock's name.

| Attribute | Type | What it says |
| --- | --- | --- |
| `cpus` | `cpu_mask` | the CPUs that run at this clock's level |
| `scale` | `list` or `range` | whether `levels` names every level or the two ends of a range |
| `levels` | list of levels, ascending | the clock's levels |
| `sustained` | level | the sustained level |
| `efficient` | level | the efficient level |
| `selects` | `service` or `platform` | who chooses the level inside the request |
| `speed` | thousandths | the clock's CPUs at its highest level against the machine's fastest CPU |
| `floor` | level | the highest floor held, the service's own among them |
| `cap` | level | the lowest cap held, the highest level when none is |
| `wake_limit` | time, unit `us` | the shortest wake limit held |
| `low`, `high` | level | the range the bounds give, from which the request follows |
| `applied` | two levels | the range the platform says is in force |
| `delivered` | level | the level the platform reports its CPUs ran at |
| `frequency` | rate, unit `Hz` | the rate the platform reports them running at |
| `limited` | boolean | whether the platform reports that it holds the clock down |
| `available` | level | the highest level the platform says it can hold at present |
| `load` | thousandths | the busiest CPU's share of foreground time over the last look |
| `power` | power, unit `uW` | the cost of the last look's work at the level in force |
| `sets` | count | sets sent since the service started |
| `set_duration` | `duration` | how long the last acknowledged set took |

`floor`, `cap`, `wake_limit`, `low` and `high` are the service's own
decisions and are always values, as are the first seven attributes once
the clock is described. `applied`, `delivered`, `frequency`, `limited`,
`available` and `set_duration` are what the platform said, and each is a
value or a status: `unknown` before the first answer or reading,
`unsupported` where the platform gives none, `{timeout, Ms}` and
`{error, _}` as a set's result gives them. `efficient`, `load` and
`power` are `unsupported` on a clock whose record states no cost, where
nothing is measured. They render as `[unknown]`, `[unsupported]`,
`[timeout 1000]` and `[error]`, as every `/proc` value does. A level is
a number without a unit; a reader who wants hertz reads `frequency`.

The kernel's kinds gain what the kernel counts: a CPU's record its
`background_time` and, per idle state, the time spent in it and the
times it was entered, `visible any` as its idle time is; a group's
record its `energy`, unit `nJ`, `visible owner` as its CPU time is.

`Hz` is a unit of the schema, shared with `/proc/sensors`. The collector
`erx_cpufreq_records` turns the service's state into the record, checked
by `erx_schema:validate_record/1`. A runtime with no frequency service
answers the paths `{error, unsupported}`, and a service that does not
answer `{error, failed}`.

On a machine with no CPU clock, `[cpufreq]` lists nothing and
`/proc/cpufreq` is an empty directory. That is the true report: the
machine has no clock erXos sets. No attribute of a CPU's own record
repeats the level; a reader finds a CPU's clock by `cpus`.

**What every session learns from it.** The record is `visible any`
because in a release build no session has machine-wide scope, root's
included ([design-live.md](design-live.md#inspection), "Scopes"), so the
session that limits a clock could not otherwise read what its limit did.
A program can measure the rate of the CPU it runs on by timing itself,
but the record says more than that, and all of it reaches every session:
the board's levels; that a cap or a floor is held and at what level,
though not by whom; what the platform acknowledged, and that it holds
the clock down, which says the board is hot or its supply weak; how many
sets were sent and how long the last took; and on a clock that follows
the load, through `floor`, when demand moved the level. That last is
the activity of other domains at the grain of a look. A CPU's idle time
and ready counts, already `visible any`, give the same activity finer
and sooner, so the record opens no channel that is not open. Two
attributes state that activity as numbers, `load` and `power`; they are
`visible all`, so no session of a release build reads them. No
attribute names a domain, a process or a user.

## The control tree

The frequency service serves a tree of the `svc` interface
([design-app-trees.md](design-app-trees.md#the-tree)), mounted at
`/svc/cpufreq`, with one file, `ctl`. The manifest declares the service
`cpufreq`, served by the system domain, and grants it to root's
sessions, as it grants `machine`
([design-system.md](design-system.md#a-sessions-request)). Holding the
grant is the right to limit a clock; the tree checks nothing else. The
system domain mounts its own grant of the tree at the same path, so the
system shell reaches it as a session does
([design-app-trees.md](design-app-trees.md#the-namespace-entry)).

`ctl` is write-only. A write is one command, one line of at most
`svc_ctl_max` bytes
([design-app-trees.md](design-app-trees.md#commanding-ctl)):

| Line | Effect |
| --- | --- |
| `limit CLOCK LEVEL` | the operator's cap on `CLOCK` becomes the highest level not above `LEVEL`, replacing an earlier one |
| `limit CLOCK none` | the operator's cap on `CLOCK` ends |

`LEVEL` is a decimal number from 1 to 4294967295 on the clock's own
scale, as `levels` in `/proc/cpufreq/CLOCK/status` shows it; on the Pi
that is megahertz. The write succeeds when the bound is recorded. It
does not wait for the platform: what the platform then applied and
delivers is state, read at `/proc/cpufreq/CLOCK/status`. So `service
cpufreq limit arm 600` caps the Pi 4 at 600 MHz, `service cpufreq limit
arm none` returns it to 1500, and `reboot` forgets a limit.

A write is charged to its session's facet as any write to a tree is
([design-scheduler.md](design-scheduler.md#service-work)). The set it
may cause is the service's own work, bounded for the clock whoever
causes it ([Setting a level](#setting-a-level)): a session that
alternates two limits without pause gets at most the sets that fit in a
tenth of the worker's time, and the last limit written is the one in
force.

The grammar is `erx_cpufreq_ctl:parse/1`, a pure function with a fuzz
target, since the line is untrusted input to the service.

There is no `status` file. A clock's state is state the system observes,
which belongs at `/proc`, and a second copy in the tree would be one
fact with two sources. The `pace` facet is not in the tree either: a
domain that reports cycles holds a grant of its own, which carries no
right to limit a clock.

### What a FreeBSD user finds

| On FreeBSD | On erXos | The difference |
| --- | --- | --- |
| `sysctl dev.cpu.0.freq` | `cat /proc/cpufreq/arm/status`, `frequency` | hertz, with a status when the platform reports none; one record per clock, not per CPU |
| `sysctl dev.cpu.0.freq_levels` | `levels` in the same record | levels on the platform's scale, megahertz on the Pi; a power figure only where the board's record states one |
| `sysctl dev.cpu.0.freq=600` | `service cpufreq limit arm 600` | a cap, not a setting: it cannot raise the clock, and it lasts until `none` or reboot. FreeBSD sets the nearest level (`kern_cpu.c:977-987`) and another setter may override it |
| `powerd`, `powerd_enable`, `-a maximum`, `-a adaptive` | nothing to run or choose: the service's floor stands at the sustained level on a board whose record states no cost and follows the load on one that does | no daemon samples load, and no mode is set |
| `powerd -M 600` | `service cpufreq limit arm 600` | the same meaning |
| `sysctl dev.hwpstate_intel.0.epp` | nothing | where the hardware chooses its own level, erXos gives it a range; the hardware's preference is its driver's, set from the record |
| `sysctl dev.cpu.0.cx_lowest`, `cx_usage` | the record's `wake_limit`; a CPU's idle states in `/proc/cpus/N/status` | a time the states must wake within, not a state's name |
| `hw.cpufreq.arm_freq`, `voltage_core`, `dev.cpu.0.temperature` on a Pi | `/proc/sensors/status` | read from one poll |

erXos has no `sysctl` command, so none of FreeBSD's names is typed. The
`sysctl(3)` reader for ported programs
([design-live.md](design-live.md#system-values-one-tree-many-views))
gains `dev.cpu.N.freq` when a ported program asks for it. The name
`powerd` is kept free: nothing in erXos takes FreeBSD's modes and flags,
so nothing takes its name.

## Benchmarks

A bench set's `config.txt` keeps `arm_freq` and `force_turbo=1`
([design-bench.md](design-bench.md#the-boards-arm-clock)). The lines
hold the clock in the firmware for every system compared on the board,
erXos, L4Re and Linux, so no system's own frequency code is part of what
a benchmark measures, and erXos's result does not rest on its frequency
service. That service asks for the same level there, the record's
sustained level, which is the rate the lines name.

A normal card has neither line, and the service is what holds the clock.
An operator's limit does not outlive a boot, so a bench boot starts with
none. The benchmarks' own check of the clock stays: the cycle counter's
probe within 2 percent of the measured rate. A board whose record states
costs is benchmarked with its clock held the same way, in its firmware
where the platform has such a setting.

## Other platforms

* **QEMU `virt`** has no control erXos could set and no idle state but
  the plain wait. Its record lists no clock, `/proc/cpufreq` is empty,
  and `limit` answers `enxio`.
* **QEMU's `raspi4b` model.** What it answers to `set_clock_rate` is
  unknown until probe F2 runs. Whatever it answers is shown as it is:
  an ignored tag reads `[unsupported]`.
* **The Raspberry Pi 5** has the same firmware interface. Its record
  gains the clock `arm` with levels 1500 and 2400
  (`overclocking.adoc:113-127, 199-211`) when its port checks the tag on
  its firmware, and nothing else changes.
* **Arm SCMI.** A clock is a performance domain, and the record names
  the clocks and their CPUs. Its levels are a list the driver's
  `describe` reads with `PERFORMANCE_DESCRIBE_LEVELS`, each with a power
  cost, which is `busy_uw` where it is in watts, and a worst-case
  latency; its sustained level is the domain's `sustained_perf_level`,
  and a level's frequency is its value times `sustained_freq` over that
  (4.5.3.4, 4.5.3.5). The service chooses the level: `set` is
  `PERFORMANCE_LEVEL_SET` of the request's low end, with
  `PERFORMANCE_LIMITS_SET` where another agent can move the domain
  (4.5.3.6, 4.5.3.8). The acknowledgement says only that the command was
  accepted, so `set` answers `ok`, and `applied` and `delivered` come
  from the platform's notifications or `PERFORMANCE_LEVEL_GET`, when the
  transition has happened. A limits-changed notification gives `limited`
  and `available`. The domain's `rate_limit` is the least time between
  sets.
* **ACPI CPPC, and x86 hardware-managed states.** A clock is a
  dependency domain and its scale is a range, from Lowest to Highest,
  with Nominal the sustained level and Lowest Nonlinear the efficient
  one; no level is assumed to be a frequency, and `frequency` is
  `unsupported` unless the platform offers its optional mapping, which
  is then shown and never used to decide. Where the hardware chooses its
  own level, the request's two ends are the Minimum and Maximum
  registers, the service's floor is the lowest level, and the hardware's
  energy preference is a figure of the record that the driver writes
  once. Where it does not, the service chooses and writes the Desired
  register. The reference and delivered counters give `delivered`;
  Guaranteed gives `available`; the Performance Limited register, or a
  Guaranteed below Nominal, gives `limited`. The scale is one for the
  whole machine, so each clock's `speed` is its Highest over the
  machine's greatest.

How an SCMI or CPPC driver reaches its platform, a kernel call or a
device's registers, is its port's design. The rule, the bounds, the
record and the surfaces do not change.

## Concurrency and failure

* **One process owns the bounds.** `erx_cpufreq` is a `gen_server` in the
  system domain, started after the device service and after
  `erx_cpufreq_keeper`, under one supervisor that restarts the service
  alone when it ends and both when the keeper does. Every bound, every
  decision and every set of a clock passes through the service, in the
  order its messages arrive.
* **One request at a time at the firmware.** The device service's
  firmware worker sends one request at a time
  ([design-board-sensors.md](design-board-sensors.md#concurrency-and-failure)).
  The frequency service is one more caller inside the system domain,
  behind no facet, and holds at most one request per clock there. On the
  Pi a set waits behind at most one request of each other caller, a
  reading, a power step and the VL805's notification, each at most 1 s,
  which is inside the worker's 5 s deadline.
* **A set and a reading.** A reading taken before a set's
  acknowledgement may show the old rate. The check ignores it and waits
  for the next one, so a level change never causes a second set by
  itself.
* **A notice and a look.** A notice that arrives while a look's set is
  in flight raises the floor, and the request that follows the
  acknowledgement is the latest. A notice is one-shot, so a CPU that
  stays busy rings once; the service arms the next watch only after it
  has acted on the last.
* **A mailbox that stops answering.** The first request to meet it waits
  1 s; every later request of the boot answers `etimedout` at once. The
  clock stays at the level it had, the record shows `[timeout 1000]`,
  the log has one error line, and the service goes on asking once a
  retry period at no cost.
* **A firmware that ignores the tag, or has no such clock.** The verdict
  is `unsupported`, logged once. The clock runs as the firmware leaves
  it, and `limit` is refused with `enotsup`.
* **A firmware that throttles.** `limited` reads true, the sensors'
  warnings reach the console
  ([design-board-sensors.md](design-board-sensors.md#the-sensor-driver)),
  and nothing is sent until the limit ends.
* **The device service's restart** fails the set in flight with
  `{error, failed}`; the retry sends it to the new one.
* **The sensor driver's crash** makes the reading `unknown` until its
  first poll ends; the check waits, and doubt sends nothing.
* **The frequency service's crash.** Its supervisor restarts it under
  the rule of every system service
  ([design-system.md](design-system.md#system-services)). The clock
  stays at the last request while it is down. The restarted service
  takes the bounds table from the keeper, holds its own floor again and
  sets the request the surviving bounds give, so a cap is never lost and
  a clock is never above one for longer than the restart. A watch the
  dead process armed still rings its IRQ object, which the new one
  disarms and arms afresh. A service that cannot stay up ends its
  supervisor, as any system service does; no platform can cause that,
  since every answer of one is a value to the core and no step of the
  start waits on one.
* **A domain that ends** loses its `pace` floor with its facet, and a
  process of the system domain that ends loses its bound at the
  monitor's report.
* **The service is not on the watchdog's list**
  ([design-system.md](design-system.md#boot), "The watchdog"): a
  frequency service that stops answering slows no other service and
  must not reset the machine.

## Refusals and error results

| Call | Result | When |
| --- | --- | --- |
| `erx_firmware_request` for a level's row | as [design-board-sensors.md](design-board-sensors.md#refusals-and-error-results) lists for every row | |
| `erx_devices:cpu_clock(Clock, Level)` | `{ok, Answer}` or `{error, Status}` | the kernel call's result; `{error, einval}` for a clock or a level the manifest's tables lack |
| `erx_cpu_watch`, `erx_cpu_configure` | `ERX_ERIGHTS` | a resource without `POWER` |
| | `ERX_EINVAL` | a CPU the machine lacks; a rate of 1000 or more, or a depth of 0 |
| | `ERX_EBUSY` | a CPU already in another watch |
| | `ERX_ENOTSUP` | on Fiasco and in hosted mode, where the service then treats every clock as one whose busy time is not reported |
| a write to `/svc/cpufreq/ctl` | success | the bound is recorded |
| | `einval` | not a line of the grammar; a `LEVEL` below the clock's lowest level, which no level satisfies |
| | `enxio` | no clock of that name, every name on a machine with none |
| | `enotsup` | the platform does not set this clock |
| | `eio` | the service ended before it answered |
| an open of `/svc/cpufreq/ctl` for reading | `eacces` | the file is write-only |
| a `pace` request, `{cycle, Target, Actual, Count}` | `earned`, `capped`, `unreachable`, `unbacked` | as [The pace facet](#the-pace-facet) gives them |
| | `{error, badarg}` | a `Target` or `Count` of 0, or a value past its limit, which `erx_pace_facet:decode/1` refuses |
| | `{error, unsupported}` | the kernel reports no CPU time for the caller's group, as on Fiasco |
| | `{error, busy}` | a report sent while one is in flight |
| `[cpufreq]`, `[cpufreq, Clock]` | `{error, unsupported}` | no frequency service in this runtime |
| | `{error, failed}` | a frequency service that does not answer |
| `/proc/cpufreq/CLOCK/status` | `enoent` | no such clock |

`enxio` is the file protocol's errno for a device that is not there
([design-files.md](design-files.md#errors)), which is what a missing
clock is; `enoent` from a `ctl` write would read as a tree with no `ctl`
([design-app-trees.md](design-app-trees.md#what-the-commands-show)).

## Security

**What the firmware can be asked.** The closed set of tags gains one
that changes the machine. No caller chooses a rate: the clock is a
member of `fw_cpu_clock`, which holds the ARM clock alone, so no row
moves a clock a device divides, and the rate is a level of the record
the build read, of which the caller chooses only a row. No tag that sets
a voltage, reads the board's key, or reaches the VideoCore's memory or
code joins the set.

That the rates themselves are safe rests on the record: its levels are
the board maker's documented bottom and top, and a reviewer checks a
change to them against the documentation the record cites. The build
cannot check it. One thing bounds a wrong record on a normal card: the
card's `config.txt` names no `arm_freq`, so the firmware clamps a level
to the board's own default range, and its answer shows the clamp. A
bench set's card has no such second bound, since the card writer derives
its `arm_freq` from the same record; it never writes `over_voltage`,
with which alone the documentation says the warranty bit is set.

**Who may lower a clock.** A session that holds the `cpufreq` grant,
which the manifest gives to root's sessions alone. A cap can slow the
machine to its lowest level, on the Pi 4 the rate the board runs at when
nothing sets its clock, and cannot stop it. The right is the grant, as
for the `machine` tree, whose holder can already end the machine.

**Who may raise one.** Inside the system domain, the service's own floor
and the processes that hold a bound. Outside it, two things, and neither
passes a cap or the highest level:

* a domain's own foreground work, which on a clock that follows raises
  the level to at most the sustained one for as long as the work runs;
* a `pace` report, for a domain whose facet row grants it, to at most
  the sustained level, for cycles the kernel saw the domain work in, for
  one lease.

On a clock that stands, neither changes anything, since the level is
already the sustained one.

**What a domain can make the machine spend.** Its CPU time, at no more
than the busy power of the highest level in range: its quota per period
times that power, by the kernel's enforcement of the quota alone
([Energy as a budget](#energy-as-a-budget)). A domain that raises the
clock also makes other domains' work cost more per unit while it does;
that reaches only as far as the clock's highest level and lasts only
while the domain spends its own quota. On Fiasco a domain's CPU time is
bounded by a band and a thread limit and not by a quota (FD15), so its
energy is bounded only so (FD35,
[design-fiasco.md](design-fiasco.md#downsides-against-erxoss-kernel)).

**What the firmware worker can be made to do.** At most one set per
clock in flight, and sets that fill at most a tenth of the worker's
time, whoever asks ([Setting a level](#setting-a-level)).

**What the record shows** is stated with the record
([The inspection record](#the-inspection-record)). A shared clock is
also a channel: one domain's work changes the level another domain's
code runs at, which that code can time. This design does not make the
channel, which sharing a CPU already opens, and does not close it.

**Input.** The firmware's answer is device-written memory: the kernel
copies at most the tag's 8-byte window from fixed offsets, and the
decoder is a pure function with a fuzz target that returns a level or a
status for any bytes. The `ctl` line is a session's input: one bounded
line through a fuzzed grammar. A `pace` report is three numbers through
the facet's decoder, and its effect is bounded by the kernel's
count of the caller's CPU time, which no report states. What the kernel
reports of a CPU and a group is the kernel's. Log lines hold only
numbers the service computed.

**The firmware** itself is the board's closed binary and inside the
trusted base ([design.md](design.md#residual-risks)); nothing here
defends against it.

## On Fiasco

The service, its core, the keeper, the driver, the tree and the facet
are Erlang in the system domain, the same code on either kernel. The one
path to the hardware is the firmware request, which on Fiasco the root
backend makes in user mode with the mailbox mapped into the root task
(FD29, [design-fiasco.md](design-fiasco.md#the-firmware-request)), and
on erXos's kernel is `erx_firmware_request`. The domain library gains a
third firmware entry beside the bridge's and the power line's, which
resolves a clock and a level to a row of the view and returns the row's
answer; the build check that only the library's firmware entries call
the backend covers it as it stands.

What the kernel adds in this design, Fiasco does not have (FD35):

| erXos's kernel | On Fiasco | What follows |
| --- | --- | --- |
| each CPU's idle and background time; the notice | no CPU reports idle time, and no notice | `want/3` is the sustained level on every clock whose level the service chooses, whatever its record states: every such clock stands |
| idle states chosen within a wake limit | the plain wait | an idle CPU sleeps no deeper |
| energy charged to groups, and a group's CPU time | neither (FD15) | `energy` reads `unsupported`, an allowance sizes no quota, and `pace` answers `{error, unsupported}` |

So on Fiasco the design is its first three packages: clocks held at
their sustained level, the platform's delivery read back, and the
operator's limit. That is all a mains-powered board needs, and it is
what 0.2 ships. A battery-powered board on Fiasco would draw more than
on erXos's kernel, which the row records.

## Costs

Each common operation's cost, against the least it could take, with the
test that counts it. The counts are of requests to the platform, kernel
calls and timers, read from the model driver and the model kernel the
hosted tests stand in ([Verification](#verification)).

| Operation | Cost | The least possible | Counting test |
| --- | --- | --- | --- |
| a boot | one description and one set per clock; on the Pi one firmware request | one request: the firmware must be told once | after the service's first message, the model driver has seen exactly one `set` per clock |
| a standing clock, for as long as nothing changes | no request, no kernel call, no timer | none | over 1,000 readings delivered to the service, `set` is called 0 more times, the model kernel sees 0 calls, and `next_deadline/1` is `infinity` |
| a bound that changes the request | one `resolve/2` and one set | one set | a `limit` that changes the range causes exactly one `set` |
| a bound that leaves the request as it was | one `resolve/2`, no set | none | a cap above the range, and a floor below it, cause 0 sets |
| a reading | no request: the driver hands over what the platform already gave | none | 0 firmware requests from 1,000 readings |
| a read of `/proc/cpufreq/CLOCK/status` | one call to the service; no request and no kernel call | one call | the model driver sees 0 calls from 100 reads |
| a clock at rest that follows | one watch armed; no timer, no kernel call | none while nothing happens | with no notice delivered, the model kernel sees 0 calls after the arm and the service has no timer |
| a notice | one CPU report per CPU of the clock, which starts the first look's span; at most one set and one `erx_cpu_watch` | the same: the span must start somewhere | one notice on a 4-CPU clock causes 4 report calls, at most one `set` and one arm |
| a look | one CPU report per CPU of the clock, one `want/3`, at most one set and one arm | the reports: the look is the measurement | a look on a 4-CPU clock makes 4 report calls and at most one `set` |
| a clock that follows, while its CPUs do foreground work | one look every 200 ms, and no set while the answer holds | a notice at each change of the answer alone, which would have the kernel wake idle CPUs to report that work fell | 10 s of steady work at 300 thousandths cause at most 51 looks and 0 sets after the first look's |
| a cycle of paced work | nothing leaves the domain unless the cycle overran, the ratio moved or half the lease passed | a report when something changed | 1,000 steady cycles of 16.7 ms send at most 67 reports, 4 a second, and 1,000 that end send 0 after the last |
| a `pace` report | one facet round trip, one group report and at most one set | one round trip | the model kernel sees one group report per `cycle` |
| a CPU going idle | one `erx_idle_pick` over at most 8 states and a median of 8; no call | the pick | the pick's host test counts at most 8 comparisons of states per call |
| a charge | one multiplication and one division by a constant, and one addition per group on the path | the same | read off the charge core; the scheduler's decision-cost bench covers it |

## Verification

Each passing case is paired with a seeded fault that makes it fail. The
cases for the kernel's part, the follower and the facet land with their
packages ([Order of work](#order-of-work)).

**Host tests of the generator and the record:**

| Case | Seeded fault |
| --- | --- |
| the Pi 4's record yields, after its reading rows, the machine rows `arm_600` and `arm_1500`, each `set_clock_rate` with words 3, the rate in hertz and 0, and one `cpu_clocks` row of CPUs 0 to 3, two levels, the second sustained, no efficient level and no powers | the levels written in the record's order without the ascending check: a record that lists 1500 before 600 builds, and level 0 is the top |
| each refusal of [the table above](#cpu-clocks-and-levels), and each of the idle states' two, one record each | the record reader passing a `set_clock_rate` row through as a device row's: a row with clock id 4 builds |
| QEMU `virt`'s record yields no clock, no level row and no idle state | a default clock written for a record with none |
| a bench set's `arm_freq` is the `arm` clock's sustained level | the clock taken from the highest level, against a test record whose sustained level is lower |

**Host tests of the mailbox core**, extending those of
[design-board-sensors.md](design-board-sensors.md#verification):

| Case | Seeded fault |
| --- | --- |
| a level row's buffer is the declared layout word for word: a 12-byte value buffer holding the id, the rate and 0 | the value buffer sized by the window's 8 bytes: the third word is cut off |
| an 8-byte answer returns `n` = 8 and the two words | the least answer taken from the request's 12 bytes: the answer is `ERX_EPROTO` |

**Host tests of the pure core:**

| Case | Seeded fault |
| --- | --- |
| `resolve/2`, exhaustively over every list of up to four levels, every range of up to eight, and every set of up to three bounds: `low` never exceeds `high`; `high` is the lowest cap; `low` is the highest floor unless `high` is lower; `wake` is the shortest limit; adding a cap raises neither end; adding a floor lowers neither end and never moves `high`; removing a bound gives the result of the set without it | floors applied after caps, under which a floor above a cap lifts the clock past it; the lowest floor taken for the highest; wake limits combined by maximum |
| a bound's level: on levels 600 and 1500 a cap of 1400 is held at 600, a floor of 700 at 1500, and a cap of 500 is refused; on a range every whole number is its own level | the nearest level chosen: the cap is 1500 |
| the request: `low..low` where the service chooses, `low..high` where the platform does | the range sent to a platform that holds one level: the model driver is asked for two ends |
| `step/3`, exhaustively over every sequence of up to eight events of its closed set on a clock of two levels: never two sets in flight; no set after `unsupported`; at most one set per retry period while sets fail; no set sooner than the gap after the last, and with a last set of 100 ms none sooner than 900 ms; once idle after a success, the request acknowledged is the request wanted; an acknowledgement of a retired attempt changes nothing | the in-flight guard dropped; the retry sent at the failure; the gap taken from the constant alone, under which sets of 100 ms follow each other every 10 ms; the request that changed in flight forgotten; the deadline removed, under which one unanswered set blocks every later one |
| each row of `verdict/2`'s table, one state each, and the four it must not confuse: a reading whose `limited` is `true` with `delivered` at the level asked keeps `limited` true and sends nothing; one whose `limited` is `true` and whose `applied` is not the request sends nothing; one whose `limited` is `unknown` with `delivered` far off sends nothing; a platform that chooses its own level with `delivered` anywhere in or out of the range sends nothing | `limited` derived from the comparison: the first reads false; the applied test made before the limit test: the second causes a set at every reading under the platform's limit; doubt treated as no limit: the third causes a set; the delivered test applied to a platform that chooses: the fourth causes a set at every check |
| `erx_cpufreq_vc:answer/2`, each row of its table, one reply each | the id echo dropped: an answer for another clock reads as a level; a rate of 0 read as `{ok, 0}` |
| `erx_cpufreq_ctl:parse/1`, each line of the grammar and each refusal | `LEVEL` read without its bound |
| `cost/3` and `want/3` on four records of three levels: one with no powers, where `want/3` is the sustained level with no report read; one whose idle power is the same at every level and whose added cost per unit of work falls as the level rises, where it is the sustained level for any work; one where both rise with the level, where it is the lowest level fast enough; and one whose idle power rises while the added cost falls, where it is the lowest level for no work and the middle one for moderate work that the lowest would still carry. With a CPU at 950 thousandths busy it is the sustained level on all four. On the second record, whose levels cost the same with no work, the answer for no work is the last answer given, and the sustained level when there is none | the idle term dropped: the fourth record runs no work at its lowest level; ties given to the fastest whatever was answered last: the second record's floor moves when its work stops; the target read as 1000 thousandths: a CPU at 900 keeps its level |
| `follow/3`, exhaustively over sequences of up to six notices and looks on each of the four records: a look sets the floor to `want/3` of its span; looks run from a notice until one finds the busiest CPU under the quiet rate; the watch stands at the lowest rate for which `want/3` would give a faster level than the floor, and nothing is armed where there is no such rate; a notice at the target rate sets the floor before any report is read, and one at a lower rate leaves it to the first look; a watch's depth makes unbroken work ring after the patience at any rate | the resting watch armed at the target on the fourth record: steady work at 500 thousandths is never looked at; a watch armed on the first record: the model kernel sees an arm on a standing clock; looks kept at rest: `next_deadline/1` is never `infinity` |
| `cap_for/3`: the level returned costs within the budget and the next one up does not, and a budget below every level's cost gives the lowest | the budget compared with `busy` alone, without the work: a clock at rest is capped as if it were busy |
| `earned/4`, each row of its table, and three more: a cycle whose CPU time is a tenth of its target earns nothing whatever its `Actual`; a level above the sustained one is held there and answered `capped`; a cycle that ran on four CPUs at once, its `C` four times its `Actual`, earns `D * Actual / Target` | the backing test dropped: a domain that reports misses while parked holds the clock up; the ceiling dropped: a report earns the highest level; `S` taken as `C` alone: the four-CPU cycle earns less than the level that meets its target |

**Host tests of the kernel's cores**, with the scheduler's:

| Case | Seeded fault |
| --- | --- |
| `erx_idle_pick` over every list of up to four states, wake limits and sleeps on a grid: the state returned wakes within the limit and pays within the sleep, and no deeper state does both | the limit compared with residency: a state that wakes in 2 ms is entered under a limit of 100 us |
| the charge core: a thread below `ERX_URGENCY_BACKGROUND` adds to the CPU's background time and one at it does not; a watched CPU's fill rises with foreground work alone and falls by the rate, never below 0; the watch rings once, at the charge that brings a fill to the depth, and not again until armed; unbroken work rings after `depth_ns * 1000 / (1000 - rate)` and work at the rate never does; each group on the path gains the time times the CPU's power, and 1,000 charges of 1 ns lose nothing to rounding | the fill raised by background work: a background thread rings; the fill let below 0: a burst after a long idle stretch does not ring; the watch left armed after it rings: one burst rings at every charge; the energy added to the thread's own group alone; the division's remainder dropped: the 1,000 charges add 0 |

**Fuzz targets**, landing with the code: `erx_cpufreq_vc:answer/2` over
arbitrary replies, which returns a level or a status and never crashes
(seeded fault: an answer longer than 8 bytes matched by its first 8);
`erx_cpufreq_ctl:parse/1` over arbitrary lines (seeded fault: `LEVEL`
read without its bound, which yields a number past 32 bits that the type
refuses); and `erx_pace_facet:decode/1` over arbitrary terms (seeded
fault: a `Count` of 0 admitted, which `earned/4` would divide by).

**The service, in hosted mode**, against a model driver that records
every call and can acknowledge with or without an applied range, clamp,
refuse, fail, or never answer, as
[design-recovery.md](design-recovery.md#fault-injection-and-tests)
requires of every stack's stand-in, and against a model kernel that
records every call and delivers notices and CPU reports:

| Case | Seeded fault |
| --- | --- |
| each row of [Costs](#costs) that names the model driver or the model kernel, at its count | the fault that row's cost would hide: a timer kept on a standing clock; a look kept at rest; a set for a bound that changed nothing |
| after its start returns, each clock gets exactly one set, of its sustained level | no floor of the service's own: the set names the lowest level |
| `limit arm 600` causes one set of the lowest level and `limit arm none` one of the sustained | `none` leaving the cap in place |
| the service is killed while `limit arm 600` is held: the restarted one's first set is of 600, and `cap` reads 600 | the table owned by the service alone: the first set is of 1500 |
| a model that never answers: at the deadline the record reads `[timeout 5000]`, and the retry sends again | the deadline removed: no second set is seen |
| a model that fails three sets and acknowledges the fourth: the sets are one retry period apart, and the log has one failure line and one recovery line | the retry sent on the failure: four sets inside one period |
| a model that answers `unsupported`: no further set, and `limit` answers `enotsup` | the verdict not kept: a set at every check |
| a model that acknowledges with `ok` and reports `applied` later, as SCMI does: the record reads `applied` `[unknown]` and then the range, with one set | the acknowledgement taken for the applied range: `applied` shows the request before the platform said so |
| a model that chooses its own level and delivers anywhere in its range for 1,000 readings: 0 sets after the first | the delivered test applied to it: a set at every reading |
| a reading that drops to the lowest level with `limited` false causes one set per reading until it returns; with `limited` true, none, and `sets` does not grow | the driver's report of a limit not passed to the core: `sets` grows under the limit |
| the collector renders `unknown`, `unsupported`, `{timeout, 1000}` and `{error, _}` for each of the platform's attributes | a status rendered as 0 |

**The firmware worker**, in the hosted test of
[design-board-sensors.md](design-board-sensors.md#verification) with the
library call that takes its full second: a set of a clock running beside
a sensor poll, a power cycle and the bridge's notification never
overlaps another call, and a session that writes `limit arm 600` and
`limit arm none` in a loop for 30 s holds the worker for at most 3 s of
them. Seeded faults: the driver calling `erx_domain_lib:firmware/2`
itself; the gap's duty rule removed, under which the worker is held
nearly throughout.

**The QEMU `virt` suite** (HVF): the shell cell finds `/proc/cpufreq`
empty, and a `limit` written to `/svc/cpufreq/ctl` fails with `enxio`.
Seeded fault: a service that lists a clock of its own when the manifest
has none.

**Probe F2, QEMU's model**, before the `raspi4b` check is written: one
run of the `raspi4b` suite's shell cell that records
`/proc/cpufreq/arm/status`. The check is then written from the record:
`applied` reads the level if the model answers the tag and
`[unsupported]` if it ignores it. Seeded fault: the record's clock
removed, under which the path does not exist.

**Probe F1, on the board**, before the first row is sent, with Raspberry
Pi OS's `vcmailbox` as probe S1 uses it. Raspberry Pi OS runs a
frequency driver of its own, so the probe records answers and the rates
measured straight after them, and not what holds over time:

* the answer to a set of the ARM clock at 600 MHz and at 1500 MHz, with
  the third word 0 and 1, and in FreeBSD's 8-byte form;
* the answer to a rate between the levels, 1000 MHz, and to one above
  the top, 2000 MHz;
* before and after each set, the measured ARM and CORE rates
  (`0x00030047`, ids 3 and 4) and the core voltage (`0x00030003`, id 1);
* the ARM clock's lowest and highest rates (`0x00030007`, `0x00030004`),
  with and without `force_turbo=1` in `config.txt`, and the answer to a
  set of 600 MHz with it.

The record fixes the third word, confirms that the core clock does not
move, shows that a rate above the top is clamped, and says what a bench
set's firmware answers; this design is edited to match.

**The board pass**, steps added to the boot of the
[Raspberry Pi 4 guide](guide/raspberry-pi-4.md#first-boot) on a normal
card, once per change to the frequency service, its rows or the mailbox
core:

1. In the first minute of uptime, time the hash of
   [The slowdown this design removes](#the-slowdown-this-design-removes).
   Then run a CPU-bound loop on three of the four cores for 120 s, and
   time the hash again while it runs, past 150 s of uptime. The two
   times agree within 5 percent, and `/proc/cpufreq/arm/status` shows
   `applied` at 1500. This step is also the probe of what holds: a
   second time 2.5 times the first means the firmware drops a rate it
   acknowledged, and the check, with the measured-rate reading, must
   then be part of the first package. Seeded fault: a card whose record
   has no clock, which is the image the readings above were taken on;
   its second time is 2.5 times its first.
2. Once the readings exist: `delivered` is within 2 percent of `low` at
   idle and under the loop, and stays so for ten minutes.
3. Once the tree exists: `service cpufreq limit arm 600`, and the hash
   takes 2.5 times as long within one reading; `limit arm none`, and it
   returns. A board on which the limit changes nothing fails this step,
   and shows that the first step passed for another reason, such as a
   `config.txt` that holds the clock.
4. With the bench supply of the sensors' board pass set to the
   under-voltage setting: `limited` reads true, `sets` does not grow,
   and at 5.1 V `limited` reads false and `delivered` returns to `low`.

## Performance

**What changes.** A normal Pi 4 card should run CPU-bound work 2.5 times
faster from its second minute on: the probe's hash in 31.2 ms where it
takes 78.2 ms. The probes give that figure with the firmware holding the
clock; the board pass's first step measures it with the service holding
it, and that number is recorded with the first package. No recorded
benchmark moves, because every bench set holds 1500 MHz in its
`config.txt`.

**What it costs** is in [Costs](#costs): on a standing clock, one
firmware request at boot and one per change of a bound.

**What is unmeasured**, each on the watch list
([todo-performance.md](todo-performance.md)):

* how long a set takes, and whether the cores stall while the clock
  moves. FreeBSD waits 1000 microseconds after each; no source gives the
  firmware's own figure. `set_duration` reports it on every board.
* the board's idle power and temperature at 600 MHz and at 1500 MHz, and
  the energy a fixed piece of work takes at each. It is the measurement
  that gives the Pi 4's record its `busy_uw` and `idle_uw`, and so says
  whether its clock would rest below 1500 MHz.
* on the first board that follows: the time from a notice to the level
  taking effect, with which the bound of requirement 12 is stated; the
  watch's patience and the look's period against the energy and the
  completion time of an interactive burst; and the wake latency each
  idle state adds, against the record's figures. The packages that
  change the scheduler's charge and the idle path come with before and
  after numbers from `tools/erx bench`, as every change to them does.

## Order of work

Each package is the final form of what it builds; none is replaced by a
later one. The first three are what a mains-powered board needs and run
on either kernel. The fourth is a measurement. The rest are built for
the first battery-powered board, or for the Pi 4 if the measurement
shows its clock would rest lower, in the order given; they need erXos's
kernel, or its three additions on Fiasco (FD35).

1. **The standing floor on the Pi 4.** The tag, `fw_cpu_clock` and the
   three-word row in the ABI; `cpu_clocks` in the Pi 4's record in place
   of `arm_clock_hz`, the manifest's two tables and the derived rows;
   the library's entry and `erx_devices:cpu_clock/2`; `erx_cpufreq` with
   `resolve/2`, the request, `step/3` with its gap, `verdict/2` and a
   floor at the sustained level; the driver seam and `erx_cpufreq_vc`,
   whose `read/1` answers `unsupported`; the inspection kind and paths.
   Probes F1 and F2 come first. Its tests are the generator's, the
   mailbox core's, the pure core's for those functions, the hosted
   service's without readings, the `virt` and `raspi4b` cells and the
   board pass's first step. This package removes the slowdown.
2. **Readings.** With the sensor driver: `read/1` from its snapshot, the
   check's rows that read one, and `limited`; the board pass's second
   and fourth steps.
3. **The control tree.** The `cpufreq` service and facet rows, the tree,
   the grammar and its fuzz target, the operator's cap, and the keeper;
   the board pass's third step.
4. **The measurement** of the Pi 4's power and temperature at each
   level, which decides whether its record gains powers.
5. **Following.** A CPU's background time, `erx_cpu_watch` and the
   charge core's cases; `cost/3`, `want/3` and `follow/3`; the model
   kernel of the hosted tests; `load` and `power` in the record.
6. **Idle states.** `idle_states` and `wake_limit_us` in the record,
   `erx_idle_pick`, the idle thread's use of it, the architecture's
   entry, the wake bound, `erx_cpu_configure`, and the CPU record's
   state times.
7. **Energy.** The charge core's energy sum, `energy` in a group's
   report, and the policy's quota from an allowance.
8. **With their first consumers, in any order:** `hold/3` and
   `release/1` for a process of the system domain, first a battery's or
   a temperature's cap; the `pace` facet, first for the display's frame;
   background work's rows; speed and placement for the first machine
   with two clocks; the Pi 5's record; an SCMI or CPPC driver.

## Alternatives considered

* **`force_turbo=1` on every card.** It removes the slowdown with one
  line and is how the readings above were confirmed. It is a setting of
  one vendor's firmware, so each later board needs its own; erXos could
  then neither lower the clock nor show what it asked for; and a card
  written by other tools would be slow again. Bench sets keep the line,
  for the reason [Benchmarks](#benchmarks) gives.
* **A governor in the kernel's scheduler**, as Linux's `schedutil` and
  OpenBSD's. It reacts within a dispatch, where a notice takes a wake of
  the system domain and a message. It needs a control the dispatch path
  can write, which the first boards lack; it puts the model, the bounds
  and the platform's quirks in the kernel or copies them there; and on
  Fiasco the scheduler has no load figure to compute from. The notice
  gives the service the scheduler's own account without those costs. A
  selector in the kernel stays possible behind the driver seam for a
  platform whose control is a register write, if the first such board's
  measurement of the notice's delay shows it pays.
* **A daemon that samples load, on by default**, as `powerd` in adaptive
  mode. It lags every burst by its period at the lowest level, keeps a
  second account of load beside the scheduler's, and wakes on a timer
  while the machine is idle.
* **FreeBSD's priority stack.** One level in force, each setter
  overriding the one below and restoring it afterwards. It needs a
  stack, a priority order that every further party must be placed in,
  and a correct restore from each setter, and a setter that ends without
  restoring leaves its level in force. Bounds with holders need none of
  the three.
* **Modes** (`maximum`, `minimum`, `adaptive`), power plans and
  profiles. Each is a combination of bounds, and a list of modes grows
  with every policy; the bounds do not.
* **A quality-of-service class per thread**, as Apple and Windows have.
  It is a second ordering of work beside urgency that the two would have
  to keep in step, classified by heuristics the scheduler does not need.
  Urgency already says which work can wait.
* **A level floor or cap in a group's grant**, beside its urgency
  ceiling, or a clamp per task. Per-group bounds on one shared clock
  combine by maximum, under which one uncapped group lifts every capped
  one, the weakness Linux's documentation records. A cap belongs to the
  clock, and a group's demand is its measured work.
* **An energy quota in the kernel**, a second pool beside the time
  quota. It doubles the pool, the draws and the debts for a bound the
  time quota already gives once the policy sizes it from the energy the
  kernel charged.
* **Energy estimated outside the kernel**, from each group's CPU time
  and the clock's mean power between two looks. It charges a group that
  ran only while the clock was low as much per second as the one that
  raised it. The charge function has the level's power at the moment of
  every charge for one multiplication.
* **Weighing a group's capacity by its CPUs' speed.** Capacity is the
  count of CPUs a runtime sizes its executors by; four slow CPUs
  reported as two would leave two of them without an executor. Speed is
  a second quantity that only the placement reads.
* **Choosing a CPU by energy at every wake-up**, as Linux's energy-aware
  placement does. erXos's kernel balances no load and places a thread
  only by its affinity; the policy orders a group's run once and the
  runtime's own balancing keeps light work at its start.
* **Deadline reports through shared memory**, three stores a cycle read
  by the service on a timer. A report would cost nothing, but the
  service would poll every reporting group to find a miss, and a group
  that is not polled would not be heard. A facet message when something
  changed is heard at once and costs four messages a second.
* **A wake limit on each IRQ object**, so that a device's need travelled
  with its line. It would put a policy value in a kernel object and
  leave the bounds in two places; the device service knows which driver
  holds a device and holds the limit for it.
* **An energy preference as part of every request**, as the hardware's
  0-to-255 preference is. erXos states urgency through the range's low
  end and energy through the cost function; a platform's own preference
  register is set once by its driver.
* **A rate as an argument of the firmware request.** It would let the
  caller, and so a defect in the system domain's Erlang, ask the
  firmware for any rate of any clock. Rows keep the choice at build
  time.
* **Asking the firmware for its lowest and highest rates at boot**, as
  FreeBSD does, in place of levels in the record. Two more tags, two
  more answers to distrust, and a level list that depends on what
  `config.txt` held; the record states the board's rates once, and the
  firmware clamps a level it does not give.
* **Moving the CORE and SDRAM clocks with the ARM**, as FreeBSD does.
  The console and the header's buses divide the core clock, which the
  card fixes; the Pi 4 supports no other SDRAM rate.
* **A kernel call of its own for setting a clock.** It would share the
  firmware request's routine, authority, buffer, deadline and results,
  and exist only on boards with this firmware.
* **A driver with the mailbox in a domain of its own.** It breaks PL2,
  as [design-board-sensors.md](design-board-sensors.md#alternatives-considered)
  says of the sensors.
* **Megahertz as the unit of every level.** A reader of `/proc` and an
  operator think in megahertz, and the Pi's levels are megahertz. But
  CPPC's scale has no unit, its optional frequencies are for display and
  "should not be used for functional decision making", and its counters
  measure delivered performance, so a megahertz model would show numbers
  the platform never gave. A level is the platform's number, and
  `frequency` is shown where the platform reports one.
* **A `frequency` attribute on each CPU's record.** The same fact in as
  many records as the clock has CPUs, which could then disagree.
* **A set at every check, whether or not anything changed.** It needs no
  reading, but whether the firmware treats a repeated set as nothing or
  moves the clock's PLL again is unknown, and it would hide a platform
  that drops settings in place of reporting it.
* **A write to `ctl` that waits for the platform**, so that the session's
  facet could be charged the set's time. A write that failed because the
  firmware timed out would leave the cap held and the writer told it was
  not; the bound on sets holds without it.
* **A `status` file in the control tree.** A second source for what
  `/proc` shows.
* **Keeping an operator's limit across boots.** It needs a stored
  setting that the system domain reads before the first set, for a
  consumer that does not exist; a board's standing levels are its
  record's.

## Open decisions

* **The kernel's part.** This design gives erXos's kernel a counter and
  a watch's fill on each CPU, two calls (`erx_cpu_watch`,
  `erx_cpu_configure`), an energy sum in the charge function and the
  choice of an idle state, and keeps the choice of a level out of it.
  [design-kernel.md](design-kernel.md) and
  [design-scheduler.md](design-scheduler.md) state them as this design
  does. Recommendation: accept, built with packages 5 to 7. The three
  parts stand apart: following needs the counter and the watch, a
  battery needs the idle states, and the energy sum is the one part
  with a substitute outside the kernel, an estimate from CPU time and
  the clock's mean power. The alternative to the whole is a governor in
  the scheduler. [Alternatives considered](#alternatives-considered)
  weighs both.
* **Urgency below 16 is background work.** It gives a range of urgency a
  second meaning: work there runs after everything else and is also
  worth no extra power. Recommendation: accept; nothing runs there
  today, and the rows and runtime priorities that map there come with
  their first consumer.
* **A domain's work raises a clock that follows, and a `pace` report may
  raise it further.** On a standing clock nothing outside the system
  domain raises anything. Recommendation: accept, bounded as
  [Security](#security) says: by the domain's own quota, a lease, the
  sustained level and every cap. The alternative, a clock that follows
  only what the system domain's own policy asks, leaves a frame's
  deadline unknown to the one party that could meet it.
* **FD35, power on Fiasco.** A row of
  [design-fiasco.md](design-fiasco.md#downsides-against-erxoss-kernel):
  on Fiasco every clock stands, an idle CPU sleeps no deeper than the
  plain wait, and no energy is charged. Recommendation: accept it as a
  published downside of 0.2, which ships for mains-powered boards whose
  records state no cost, where it changes nothing.
* **An energy allowance is a row's quantity, enforced as CPU quota.**
  A row may bound what a domain or a principal draws, and the policy
  turns the bound into the group's quota. Recommendation: accept, built
  with package 7; the alternative, a second quota in the kernel, is
  weighed in [Alternatives considered](#alternatives-considered). The
  row's syntax comes with that package.

Decided, and applied above:

* **The firmware rows' closed set gains `set_clock_rate`**, for the ARM
  clock alone, at the record's levels.
* **On a board whose platform follows no load and whose record states no
  cost, the clock stands at its sustained level.** The standing floor
  stays the default on mains boards until a recorded measurement of
  idle power and temperature shows that following saves something.
* **`/proc/cpufreq` is `visible any`.**
* **The names**: `cpufreq` for the path, the tree and the service, "CPU
  clock" for the unit, and `powerd` kept free.
* **An operator's limit lasts until reboot.**

## References

* The research record,
  `~/erxos-scratch/research-frequency-control-2026-11-29.md`, SHA-256
  `ccb2b9c59c2470e1442c73134207f2a09dec6b5e06f4516a955aebdfb629eaba`,
  with the pages and files it lists; and the probe logs under
  `~/erxos-scratch/uk-pi/`, SHA-256 `diag/s4.log`
  `20c11204e60255a863ff5b4a2abece80035c4b6b38e51dcd939f0bf6f3e4c64d`,
  `turbo/before.log`
  `6c1aaeb99e0fd6d5eaa153199070f6038384b12cb0450918633969de35a2606b`,
  `turbo/s5t.log`
  `dd244bdef92ccd574e0efbea5ff2875ba87f3fdaa15d86d1cce4ddbc911d50e0`,
  `turbo/s5u.log`
  `c51ef1d04805efaaa3993a3e1a17c253ed82c1b9e9a4558c6e8e617bb59e762f`,
  `turbo/s5v.log`
  `7446131a9dd2084f8d9d678c64443b5713fe80b5736df8c574238f214386e707`.
* Raspberry Pi firmware wiki, "Mailbox property interface", the copy
  [design-board-sensors.md](design-board-sensors.md#references) pins,
  SHA-256
  `1197d7f52ae2ce6b731bb1ea8e1fce93df4395983629994069e71d498160dd8b`.
* Raspberry Pi documentation,
  `documentation/asciidoc/computers/config_txt/overclocking.adoc`,
  SHA-256
  `b19ff813e00b3b422b3a200b9d3ed1b3acffd272dcc20bf4eda8fa8a676a5b9c`,
  the file [design-bench.md](design-bench.md#the-boards-arm-clock) and
  design-board-sensors.md cite.
* FreeBSD at `release/15.1.0`, BSD-2-Clause:
  `sys/arm/broadcom/bcm2835/bcm2835_cpufreq.c`
  (`1855d5f013d9569da39ec0e560539f590c35b2139578af0551d6ded6db558738`),
  `bcm2835_firmware.h`
  (`9dfeb72a9a56556531afab024d80d45baaba40bc07351b970f651325b3d339a7`),
  `bcm2835_firmware.c`
  (`7473dfefa39b16de0fe86e03bfbd6fab79fbb905330e0de1fc857adfeb321bc7`),
  `sys/kern/kern_cpu.c`
  (`59a1141be976ab163f426972312dbf3ecac75c453a9ba8da1417452fe82bd57c`),
  `sys/sys/cpu.h`
  (`c57311d9eeb760df4569f36d8dace2fd5db57a208e7af1a9759fb4ecc5a519ad`),
  `share/man/man4/cpufreq.4`
  (`b67aedb510849eefc9ff27de8de7341615115a9a81072ad0a89338aca7efb858`),
  `usr.sbin/powerd/powerd.8`
  (`52fa9f9284c5ecb4d8c16c395a7500998e65c6232bfec8d02b1b5f23b5360d13`),
  `libexec/rc/rc.conf`
  (`44cc40aa3ddf9a2bbedcd4a93eac693fa6842d4664d3877ad8830e078da68ec8`),
  `sys/dev/psci/psci.h`
  (`697169684d5f6954fa1f11a003a079fb3d3ddc077bc8f5dc67368ab5fd871116`).
* OpenBSD at commit `f4a633bb37caaa9fbaf85344fd1bab1bfd771e48`, ISC and
  BSD: `sys/kern/sched_bsd.c`
  (`64e7fbb34d06ac178beaf85c459059647ab9c6a3cbba1b197949e1fa7fb4e457`).
* Arm, "System Control and Management Interface", DEN0056D, version 3.1,
  section 4.5, SHA-256
  `81d8e8ae56ac86c9468974c07363ecc36b5e2160fbd75245eb4c92ee9a6eeb39`.
* UEFI Forum, ACPI 6.5, chapter 8, "Processor Configuration and
  Control", sections 8.4.3.3 and 8.4.6, the page
  `uefi.org/specs/ACPI/6.5/08_Processor_Configuration_and_Control.html`
  as fetched on 2026-11-29 to
  `~/erxos-scratch/sources-freq-design-2026-11-29/acpi/`, SHA-256
  `76bfbc827768e03a98427908f0716a076bc3ac8a6b14fe8b669f9cfb39985d5d`.
* Trusted Firmware-A at `v2.12.0`, BSD-3-Clause, `docs/porting-guide.rst`
  (`0c74e466ea37db12ad97dbe384e9b0771d3c12459202f927c1578c888e3e2a28`),
  for the CPU suspend call's states and their coordination. Arm's own
  specification of that interface was not read.
* OTP 29.1.2 in the tree, `otp/erts/emulator/beam/erl_process.c` and
  `erl_init.c`, for the balancer's active run queues.
* The Linux, Windows, Apple, Android and QNX documentation, as the
  research record read and cites it; none was read again for this
  design.
* No Linux, Android, U-Boot, QEMU, Fuchsia or XNU source was read for
  this design or for the research record. What QEMU's model answers is
  left to probe F2.
