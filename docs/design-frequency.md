# CPU frequency: clocks, bounds, and the cheapest level that is fast enough

How fast a CPU runs decides how much work a slice of CPU time does, and
on most machines software must ask for it. This document says which code
decides how fast each CPU runs, how a platform's levels are described,
how the wishes of several parties combine, what the platform may still
do by itself, where the result is shown (`/proc/cpufreq`), how an
operator limits a clock (`/svc/cpufreq/ctl`), and how all of it is
checked. It then designs how erXos runs on as little energy as the work
needs, for the first battery-powered board. The first platform whose
clock erXos sets is the Raspberry Pi 4, through the firmware request of
[design-kernel.md](design-kernel.md#firmware-requests) and the rows of
[design-board-sensors.md](design-board-sensors.md#the-construction-the-firmwares-requests-are-rows-of-the-platform-record).

The document has two parts. Everything up to [Benchmarks](#benchmarks)
is the contract of the first three packages: a clock held at the level
its bounds give, the platform's delivery read back, and the operator's
limit. They run on either kernel and are ready to build.
[Where demand comes from](#where-demand-comes-from) and the four
sections after it design the energy-efficient operation. They fix its
seams and leave its constants to the measurements of the board that
first needs it. The sections from [The scheduler](#the-scheduler) on
cover both parts.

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
  is asked for the low end. What erXos asked, what the platform says it
  put in force and what it delivered are three values, each shown with
  its own status. The service holds the platform to what the platform
  said, never to the request, and the platform keeps the last word: it
  may hold a clock lower for heat or a weak supply, and the service
  shows that and does not fight it.
* **With no other bound a clock stands at its sustained level**,
  wherever the platform follows no load by itself and its record does
  not say what its levels cost. That is every board erXos runs on first,
  the Raspberry Pi 4 and 5 among them.
* **Where the record says what levels cost, the service's floor is the
  cheapest level that is fast enough.** The kernel measures each CPU's
  work and chooses how deep an idle CPU sleeps; an Erlang service
  decides the level. The kernel chooses no level, and quotas, slices and
  timers stay times on a counter whose rate never follows the CPU's
  clock.
* **State is read at `/proc/cpufreq`; a limit is written to
  `/svc/cpufreq/ctl`.** There is no `sysctl` and no `powerd`. Root's
  limit lasts until reboot.

## Context

Context is evidence and background. The contract starts at
[Requirements](#requirements).

### The slowdown this design removes

On a Raspberry Pi 4 booted from a normal erXos card, CPU-bound work takes
2.5 times as long from a minute after boot as it does before. Probes of
2026-11-29, one-off readings and not recorded measurements, on a
Raspberry Pi 4 Model B with a development build whose commit and
compiler the logs do not record, timed `crypto:hash(sha256, B)` over a
4 MiB binary with `timer:tc/3`. One hash took 31.3 ms at 20 s of uptime
and a median of 78.2 ms at 1148 s. A run sampled every 3 s stepped up
between 60.4 s and 66.8 s of uptime and stayed there under load. The
same image with `force_turbo=1` added to `config.txt` took a median of
31.2 ms at 3, 6 and 19 minutes. The ratio of the medians is 2.51, and
1500 MHz over 600 MHz is 2.5; the step falls at 60 s, the firmware's
`initial_turbo` default. So the board runs at the top of its clock for
its first minute and at the bottom from then on, because nothing on a
normal card asks the firmware for a clock. Those probes took no reading
of the clock itself; the logs are listed under
[References](#references).

Probe F1 ([Verification](#verification)) read it. The firmware reports
600 MHz as the ARM clock's set rate from boot, runs the clock at
1500 MHz until about a minute after the boot image loads, and then
applies the 600. A set to 1500 MHz made before that point holds through
it, and one made after it holds too: the probe measured 1500 MHz past
60 s and past 150 s of uptime under three busy cores, and to six
minutes. The firmware never dropped a rate it acknowledged, so a set at
boot keeps the level, and no check of the measured rate is needed for
it.

### What the Raspberry Pi's firmware offers

The facts are from the firmware wiki's "Mailbox property interface" page
(wiki), Raspberry Pi's `config.txt` documentation (`overclocking.adoc`)
and FreeBSD's driver, each pinned under [References](#references).

**The clocks.** The firmware names its clocks by id: ARM is 3, CORE 4,
V3D 5 and SDRAM 8 (wiki 236-250). On the Pi 4 the CPU, the GPU core, the
SDRAM and the GPU each have a PLL of their own (`overclocking.adoc:349`).
The four ARM cores share the one ARM clock.

**Setting a rate.** Tag `0x00038002`, set clock rate, takes 12 bytes, a
clock id, a rate in hertz and a word "skip setting turbo", and answers 8
bytes, the id and the rate (wiki 377-389). "The clock rate may be clamped
to the supported range", and "a rate of 0 is returned if the clock does
not exist" (wiki 391). "By default when setting arm freq above default,
other turbo settings will be enabled (e.g. voltage, sdram and gpu
frequencies)", which a "skip setting turbo" of 1 disables (wiki 393).

**Who is expected to set it.** `initial_turbo` "enables turbo mode from
boot for the given value in seconds, or until `cpufreq` sets a
frequency"; its maximum is 60, and the November 2024 firmware made 60 the
default (`overclocking.adoc:62-66`). After that "the on-demand CPU
frequency driver will raise clocks to their maximum frequencies when the
Arm cores are busy, and will lower them to the minimum frequencies when
the Arm cores are idle" (`overclocking.adoc:341`); with no such driver
the clock goes to the bottom and stays there. `arm_freq`, the top, is
1500 MHz on the Pi 4 Model B, or 1800 MHz on its revision 1.4 with
`arm_boost=1`, and 2400 MHz on the Pi 5; `arm_freq_min`, the bottom, is
600 MHz on the Pi 4 and 1500 MHz on the Pi 5
(`overclocking.adoc:113-127, 199-211`). `force_turbo=1` "forces maximum
frequencies even when the Arm cores are not busy"
(`overclocking.adoc:343`), and `core_freq_fixed=1` keeps the core clock,
which the UARTs, I2C and SPI divide, at one rate
(`overclocking.adoc:104-105`).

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
and waits 1000 microseconds after every set (`:70, :1385-1387`). Its
request for the tag is 8 bytes, the id and the rate, with no third word
(`bcm2835_firmware.h:61-70`; `bcm2835_cpufreq.c:280-298`), in a zeroed
buffer whose end tag, a word of 0, follows the rate
(`bcm2835_firmware.c:126-135`). The wiki and FreeBSD therefore disagree
on the request's length, and no source read says what the firmware does
with a set whose third word is 1.

**What probe F1 found** ([Verification](#verification)). The firmware
answers FreeBSD's 8-byte request as it answers the wiki's 12-byte
request with a third word of 0: the rate set, and the measured rate
follows within the same second. A set whose third word is 1 leaves a
floor at the rate it answered for the rest of the boot: every later set
below it, in either form and with either word, answers the floor. The
core voltage (`0x00030003`, id 1) reads 837500 microvolts at every rate
and with either word, so the probe cannot show whether a set moves the
ARM cores' supply; that the firmware raises it with the rate remains the
interface's statement, not a measurement. A rate between the levels is
set exactly (1000 MHz, measured 1000.27), one above the top answers the
top (2000 MHz answers 1500), the CORE clock reads 500 MHz throughout,
and the ARM clock's lowest and highest rates read 600 and 1500 MHz,
unchanged by any set.

### What other systems do

The survey is the research record
`~/erxos-scratch/research-frequency-control-2026-11-29.md` (SHA-256
`ccb2b9c5...b629eaba`), which read FreeBSD, OpenBSD and NetBSD in source,
and Linux, Windows, macOS and iOS, Android and QNX in their published
documentation only, and holds the table of what each does. What this
design takes from it:

* **Bounds, not settings.** FreeBSD's `cpufreq(4)` keeps one level in
  force: every set carries a priority, a higher one saves the level
  beneath it on a stack, and a lower one is refused with `EPERM`
  (`cpu.h:128-143`; `kern_cpu.c:282-289, 383-402`). Floors combined by
  maximum and caps by minimum need no stack and no restore, and they are
  what SCMI and CPPC take as input.
* **A bound lives as long as its holder.** Linux ties a latency request
  to an open file; nothing has to remember to withdraw it.
* **The cap is applied last.** Every system lets heat and power win over
  demand. Where Linux combines per-task ceilings by maximum on a run
  queue, an uncapped task lifts a capped one's cap. Here a cap belongs
  to the clock.
* **The platform has the last word, and says so.** Firmware and hardware
  throttle by themselves on the Pi, under CPPC and under SCMI, and each
  reports it.
* **Performance when in doubt.** OpenBSD holds the top on mains power
  (`sched_bsd.c:553-554, 580-653`) and Linux distributions ship
  `performance`. FreeBSD's default, the Pi at its lowest rate until
  `powerd` is enabled (`rc.conf:55`; `bcm2835_cpufreq.c:1151-1171`), is
  the behaviour this design exists to remove.
* **The scheduler's own account is the load signal.** A daemon that
  samples load from outside, as `powerd` does every 250 ms, lags every
  burst by its period and keeps a second account of what the scheduler
  already charges; Linux's `schedutil` exists because of that.
* **A model decides between racing and slowing down.** Whether finishing
  fast and idling beats running slowly depends on what the board draws
  busy and idle at each level. SCMI gives a power cost per level and
  CPPC names the most efficient level, so the answer is computed from
  the board's figures and never assumed.
* **Intent comes with the work.** Apple and Windows class every thread
  and give each class its own limits. erXos's scheduler already carries
  the intent as urgency.
* **Deadlines are the best demand signal.** Apple's work intervals and
  Android's hint sessions report each cycle's target and actual time for
  a unit larger than a thread.
* **Idle depth is chosen by residency and wake latency**, as ACPI
  describes an idle state, and Linux combines latency requests by
  minimum.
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
| Its own limits | throttle flags | a limits-changed notification (4.5.4.1) | Guaranteed Performance, "the current maximum sustained performance level ... taking into account all known external constraints", and a sticky Performance Limited register for short events (8.4.6.1.1.6, 8.4.6.1.3.2) |
| Power | none stated | a power cost per level, 0 when not reported (4.5.1.1, 4.5.3.5) | none; frequencies are offered for display only and "should not be used for functional decision making" (8.4.6.1.1.7) |
| Pacing | 1000 microseconds, FreeBSD's wait | a minimum time between requests and a worst-case transition latency per level (4.5.3.4, 4.5.3.5) | none stated |

ACPI describes an idle state by its minimum residency, the "time in
microseconds after which a state becomes more energy efficient than any
shallower state", and its worst-case wakeup latency, "from a wake
interrupt being asserted to the return to a running state", with states
listed from the shallowest to the deepest by power; "generally, minimum
residency and worst case wakeup latency will be larger for deeper
states, however this may not always be the case" (8.4.3.3, 8.4.3.3.3).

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
  thread runs to its group, in one charge function, and reports each
  CPU's idle time. Every thread runs at an urgency from 0 to 63, between
  its group's base and ceiling, which the resource policy sets
  ([design-scheduler.md](design-scheduler.md#urgency-resolution)).
* **Surfaces.** What the system observes is an inspection path shown at
  `/proc`; what someone commands is a `ctl` file of a tree at
  `/svc/NAME`; a request another domain makes is an operation of a
  declared facet; there is no `sysctl`
  ([design-live.md](design-live.md#system-values-one-tree-many-views)).

### What the code does today

* **The card.** `tools/lib/erx/boot_partition.rb:207-213` writes
  `arm_freq` and `force_turbo=1` only for a card whose settings hold a
  clock, and `card_settings` (`:525-527`) gives one to a bench set alone.
  A normal card's `config.txt` has no line for the ARM clock.
* **The rows.** `abi/formats/vc_property.txt:73-75` declares two tags,
  and a row carries two words (`:88`). `config/platforms/raspi4b.json`
  has those rows and a key `arm_clock_hz`, 1500 MHz, which only the card
  writer reads (`tools/lib/erx/platform.rb:155`).
* **The call.** Fiasco's root backend sends a row and returns its answer
  (`liberx/backend/fiasco/vc_mbox.c:108`). The domain library's two
  firmware entries drop the answer (`liberx/system/dom_apply.c:1462-1495`),
  and the device service offers the bridge's notification and `power/2`
  alone (`erlang/apps/erx_domain/src/erx_devices.erl:58-60`).
* **Readings and frequency.** The sensor driver is designed and not
  built, and no module, inspection path or control names a CPU's level.
* **Idle.** On Fiasco a CPU's record reports no idle time
  ([design-fiasco.md](design-fiasco.md#reporting-kernel-objects)), and
  Fiasco's idle thread stops the CPU until its next interrupt and enters
  no deeper state by default
  (`fiasco/kernel/src/kern/kernel_thread.cpp:259-276`); whether a
  platform of the fork replaces that default was not searched for.

## Requirements

Each names the consumer that needs it. The first ten are the contract of
packages 1 to 3.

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
   can bound a clock at once, and a party's end removes its bound.
4. **An upper bound wins over any demand, and survives the service's
   restart.** The consumer is whoever caps a clock to protect something:
   a supply, an enclosure, a battery.
5. **The platform's own limits and its clamps are respected and shown.**
   The consumer is the operator who asks why a board is slow.
6. **Never fabricate.** A value the platform did not report is not
   shown, and a machine with no control shows none.
7. **PL2 and the closed sets hold.** No caller chooses what the firmware
   is asked.
8. **Only root limits a clock.**
9. **Benchmarks keep one known clock** for every system compared.
10. **A failing platform interface costs one retry per retry period**,
    shows as a status, and stops no other service.

For the first battery-powered board:

11. **No more energy than the work needs, where the board says what
    levels cost.** The clock runs at the cheapest level that keeps up
    with the work, and an idle CPU sleeps as deep as its wake limit
    allows.
12. **Following costs nothing the user sees.** A burst of foreground
    work on a resting clock reaches the sustained level after a bounded
    stretch of work, and no timer fires late because a CPU slept deep.
13. **A resting machine stays at rest.** While no clock has work to
    follow, the frequency service runs no timer and makes no kernel
    call.
14. **What a domain can make the machine spend is bounded and
    declared**: its own draw by its quota, and what it adds by raising a
    shared clock by the sustained level and by every cap.

Non-goals, each for want of a consumer or because another design owns
it: clocks of devices, which their drivers' designs own; voltages and
overclocking; suspending the whole machine to memory or disk; a
temperature controller for a board whose platform does not throttle by
itself, which that board's port designs on the cap this design gives it;
the energy of displays, radios and other devices; a limit that outlives
a boot; a level chosen per thread.

## The construction: bounds, and the cheapest level that is fast enough

The terms that carry the design:

* A **CPU clock** is the CPUs that share one control of how fast they
  run, together with that control. Arm SCMI calls it a performance
  domain, "a set of devices that always have to run at the same
  performance level" (SCMI 4.5); erXos keeps "domain" for its unit of
  isolation.
* A **level** is a number on the clock's scale. The scale is linear: a
  level twice another does about twice the work in the same time. A
  clock's levels are a **list**, a short ascending one, or a **range**,
  every whole number between two ends. Three are named on every clock:
  the **lowest**, the **highest**, and the **sustained** level, the
  highest that every clock of the machine can hold at once under normal
  conditions.
* A **bound** is a floor or a cap on one clock. A **floor** asks for at
  least a level and a **cap** for at most one. Every bound has a
  **holder** and ends when the holder does.
* The **service's floor** is the one floor the frequency service holds
  for itself on every clock.

`erx_cpufreq_core:resolve/2`, a pure function, turns a clock's levels
and the bounds held on it into a range:

```
high = the lowest level any cap names, or the highest level if no cap is held
low  = the lower of high and the highest level any floor names
```

The service's floor is:

```
the lowest level,
    if the platform chooses its own level inside the range;
the sustained level,
    if the record states no cost for the clock's levels,
    or the kernel reports no busy time for its CPUs;
otherwise the cheapest level that is fast enough for the work measured.
```

The last line is [Where demand comes from](#where-demand-comes-from);
every board of packages 1 to 3 takes the second. The service hands the
driver a **request**, the range `low..high` for a platform that chooses
its own level and `low..low` for one that does not. Each requirement
then follows:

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
  bound. The maximum of floors and the minimum of caps do not depend on
  order, so no holder saves, restores or learns another's bound.
* **A cap wins** because `low` is computed after `high` and never
  exceeds it. A floor above a cap is not an error; it has no effect
  while the cap is held and takes effect when the cap goes.
* **Nothing to restore, and no modes.** When a bound ends, the rule runs
  over the bounds that remain. FreeBSD's stack of saved levels and its
  `EPERM` have no counterpart, and `powerd`'s modes are positions of the
  bounds: `maximum` is the service's floor on a clock with no stated
  cost, `minimum` is a cap at the lowest level, and `adaptive` is the
  floor on a clock whose cost is stated.
* **The platform's limits and clamps** are outside the rule on purpose.
  What the platform puts in force and delivers is read back, and a
  difference the platform explains is shown, not corrected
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
| `cpus` | a mask, for a clock that covers only some CPUs; without it the clock covers the platform's `cpuset` |

QEMU `virt`'s record has no `cpu_clocks`. The Pi 4's two levels are the
firmware's documented bottom and top for the board, the two FreeBSD's
driver offers; a rate between them has no consumer, and a record gains a
level when one does. The keys that say what a level costs are those
of [The cost of a level](#the-cost-of-a-level).

The record's `arm_clock_hz` goes. The clock a bench set's `config.txt`
holds is the sustained level of the clock whose control is the
firmware's `arm`
([design-bench.md](design-bench.md#the-boards-arm-clock)), so the board's
rate is stated once.

**What the generator checks**, each for the failure it prevents:

| Refused | The failure |
| --- | --- |
| a level list that is empty, not ascending or has a level twice | "lowest" and "highest" would not be the list's ends, and the rule orders levels |
| a `sustained` that is not one of the levels | the service's floor would name no level |
| a CPU outside the platform's `cpuset`, or in two clocks | two levels in force for one CPU |
| a `firmware_clock` outside `fw_cpu_clock` | a row could set a clock that devices divide |
| for a firmware clock, a level above 4294 | the request's rate is one word of hertz |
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
declaration. A set with 1 leaves a floor at its rate for the rest of the
boot ([What probe F1 found](#what-the-raspberry-pis-firmware-offers)), so
a later set to a lower level would answer the floor; no row sends 1.
With 0 the firmware raises the voltage with the rate, as its interface
describes for a client that sets the ARM clock above its default; the
probe's core-voltage reading does not move with the rate, so that rests
on the interface's statement.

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
first level and its level count, the position of its sustained level and
the index of its first row among the machine's rows; and `cpu_levels`,
each row a level, its frequency in hertz and the two powers of
[The cost of a level](#the-cost-of-a-level), both 0 where the record
states none. `abi/formats/cpufreq.txt`
holds their bounds, `cpu_clocks_max` and `cpu_levels_max`, and the
service's constants. The domain library's boot view reads the tables as
it reads the placed devices, and `erx_devices:cpu_clocks/0` returns them.

## Bounds

A bound is a kind, `floor` or `cap`, a clock, a level and a holder.

| Holder | Bound | Lives until |
| --- | --- | --- |
| the service itself | its floor | the service ends, and its next incarnation holds it again |
| `operator`, the service on root's behalf | the cap of the last `limit` command | `limit CLOCK none`, or reboot |
| a process of the system domain | the floor or cap it asked for with `erx_cpufreq:hold/3` | `erx_cpufreq:release/1`, or the process's end, which the service's monitor reports |

The third kind has no consumer on the first boards. It is the shape
every further party inside the system domain takes, and it is built with
the first of them
([Caps for heat, power and the battery](#caps-for-heat-power-and-the-battery)).

A party states a level as a number on the clock's scale. A cap is held
at the highest level not above the number, so a cap of 1000 on the Pi 4
is a cap at 600 and never one at 1500, and a number below the lowest
level is refused. A floor is held at the lowest level not below the
number, and at the highest for a number above it. On a range every whole
number in it is a level.

**What outlives the service process.** The bounds, and each channel's
pacing state ([Setting a level](#setting-a-level)), are kept in one table
that `erx_cpufreq_keeper` holds whenever no service process does: the
table's heir is the keeper, the service takes the table at its start and
the keeper takes it back at the service's end. The keeper has no other
job and reads no input, so no call, cast or message that a platform, a
session or a domain sends can end it. It is never restarted: it is a significant child of
the system release's supervisor, as the domain service is
([design-system.md](design-system.md#system-services)), so its end ends
the runtime and the machine. A table lost under processes that go on
running would be a cap its holder still believes held, and no holder is
ever asked to hold again. A restarted service finds every bound that was held,
monitors each process holder again, and drops the bound of a holder that
ended meanwhile. So a cap someone holds to protect a supply or an
enclosure is in force again with the service's first request, an
operator's limit lasts until `none` or reboot, and a service that
restarts owes the platform the same wait before its next set, and the
same retry time before it sets a clock whose set failed, as one that
did not.

Whenever a clock's bounds change, the service runs `resolve/2` and, if
the request changed, sets the clock.

## Setting a level

**The driver seam.** The service reaches a platform's control through a
driver module, a behaviour of three calls. Each returns at once.

* `describe(Clock)` starts reading the clock's scale. The result reaches
  the service as a message: the levels, as a list or a range; the
  sustained level; each level's frequency where the platform gives one;
  whether the platform chooses its own level; the clock's **channel**,
  the one path its sets share with other clocks' sets; the least time
  the platform wants between two sets; its **deadline**, the longest a
  set may go unanswered; and its **transition time**, the
  longest the platform takes to put a set in force after acknowledging
  it. A platform whose record lists the levels answers from the
  manifest's tables without asking anything.
* `set(Clock, Min, Max)` starts a set of a request. Its result is the
  platform's acknowledgement and nothing more: `ok`; `{ok, Applied}`
  where the acknowledgement itself says what the platform put in force;
  `unsupported`; `{timeout, Ms}`; or `{error, Reason}`.
* `read(Clock)` returns the platform's latest reading of the clock
  without asking the platform: when it was taken; `applied`, the range
  the platform says is in force; `delivered`, the level its CPUs ran at
  over the reading's span; `frequency`, their rate in hertz; `limited`,
  whether the platform reports that it holds the clock down; and
  `available`, the highest level the platform says it can hold at
  present. Each is a value or a status. The driver tells the service
  when a reading has changed.

So an acknowledgement, the controls in force and the performance
delivered are three things a platform may give separately, late or not
at all, and the service assumes none of them from another. The manifest's
control names the driver. The seam is where a port's code goes, and it
is what the service's tests stand a model in for.

**The Raspberry Pi's driver**, `erx_cpufreq_vc`, describes its clock
from the manifest: a list, the service chooses the level, the channel is
the device service's firmware worker, and the transition time is 0,
since the firmware's answer is the result. A request is one level, and
the driver sets that level's row. It asks the device service with
`erx_devices:cpu_clock(Clock, Level)`, and the device service's firmware
worker makes the request through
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

A set that timed out is not withdrawn: its request stays queued in the
device service's `firmware` queue until the worker reaches it, and the
answer is dropped. The channel's pacing bounds what such requests cost:
the next set waits `cpufreq_retry_ms` after the deadline, so at most one
abandoned request per retry period joins the queue.

**One set at a time, and a tenth of the worker's time.**
`erx_cpufreq_core:step/3` is the state machine of one channel and the
clocks whose sets it carries: it takes an event and the time and returns
the next state and at most one set to send. Its rules:

* A channel has at most one set in flight. The state that waits for an
  acknowledgement holds its deadline, `erx_firmware_worker:deadline/0`
  on the Pi, and `next_deadline/1` reports it.
* A clock's request that changes while it cannot be sent is remembered,
  and the latest wins; no queue forms. When several clocks of a channel
  want a set, the one that has waited longest goes first.
* The next set on a channel starts no sooner after the last one ended,
  by its acknowledgement or its failure, than the longest of three
  times: `cpufreq_set_gap_ms`, 10 ms; nine times what the last set
  took; and the least time the platform's description asks for. So
  over any stretch, a channel's sets hold its worker for at most one
  set's time, which its deadline bounds, and a tenth of the rest,
  whatever causes them and however many clocks share the worker. That
  is the bound on the firmware work any party can induce, and it needs
  no account of who asked.
* A set its deadline ended is followed by `cpufreq_retry_ms`, 5 s, or
  the platform's least time if that is longer, in place of nine times
  what it took. The platform did not answer, so how long the set held
  the worker is not known: the deadline counts the time the set queued
  behind other callers too. On the Pi the set itself holds the worker
  for at most the mailbox's 1 s, so the channel's sets hold the worker
  for at most a sixth of any stretch, and a platform that does not
  answer is asked once a retry period, as one whose sets fail is.
* When the channel's last set was sent, when it ended, whether its
  deadline ended it, and the retry time of each clock whose last set
  failed are kept in the keeper's table, so a restarted service owes
  what the ended one did: it waits for a set it finds unanswered until
  that set's deadline, it owes the same wait after it, and it sets a
  clock whose set failed no sooner than that clock's retry time.
* An acknowledgement past the deadline belongs to a retired attempt and
  is dropped by its reference.
* `unsupported` is a verdict for the life of the service: nothing more
  is sent for that clock.
* Any other failure is tried again `cpufreq_retry_ms`, 5 s, after it,
  never sooner ([What the platform delivers](#what-the-platform-delivers)).

**At start.** The service's `init/1` takes the keeper's table and the
clocks' names and returns; it sends nothing. The descriptions and the
first sets go out from the first message it handles, so no answer of a
platform can fail or delay its start
([design-recovery.md](design-recovery.md#restarts-are-paced)). The
service depends on no configured domain, so it runs wherever the system
domain's services do, the rescue configuration included.

**Log lines** go through `logger` to the system log. Each is fixed text
around integers and the driver seam's atoms, so nothing the firmware
wrote is printed. `erx_cpufreq_core` decides which lines an attempt's
end or a reading calls for, as notes; the service prints them. A run of
failed sets ends with an acknowledged set, and a run of lost settings
with a reading that agrees with the setting.

| Event | Level | Line |
| --- | --- | --- |
| a set acknowledged for a request that differs from the last acknowledged one | notice | `erx_cpufreq: arm: 1500`, or `erx_cpufreq: arm: 600 to 1500` for a range |
| the platform says it put in force a range that is not the request | warning | `erx_cpufreq: arm: asked for 1500, the platform set 1200` |
| the verdict | warning | `erx_cpufreq: arm: the platform does not set this clock` |
| the first failure of a run of failed sets | error | `erx_cpufreq: arm: set failed (timeout); trying again every 5 s` |
| the first success after failures | notice | `erx_cpufreq: arm: 1500 after 3 failed sets` |
| the first of a run of lost settings | warning | `erx_cpufreq: arm: running at 600, not the 1500 set; setting it again` |

## What the platform delivers

**What a set leaves behind.** The service holds a platform to what the
platform itself said it put in force, never to the request. Those are
the clock's **settled controls**: the range the acknowledgement carries,
where it carries one; and otherwise the first `applied` that a reading
reports once the set has **settled**, that is, once the platform's
transition time has passed since the acknowledgement. Until a set has
settled and its controls are known, nothing is compared. For a platform
that never says what it put in force that is always, and its record
shows what it delivers.

So a clamp is settled from the start. A platform asked for 1500 that
acknowledges 1200 has 1200 as its settled controls: that is shown as
`applied`, logged once, and never asked for again while the request
stands. A transition the platform acknowledged and has not finished is
not a lost setting either: readings taken before the set settled are
passed over.

**The check.** The service checks a clock when its driver reports a
reading and when a failed set's retry time comes. No timer runs for a
clock whose last set succeeded. `erx_cpufreq_core:verdict/2` decides by
the first row that applies:

| The clock's state at a check | Decision |
| --- | --- |
| the verdict is `unsupported` | nothing |
| a set is in flight, or the channel's wait has not passed | nothing |
| the last set failed | send the request again if its retry time has come, and nothing before it |
| the reading was taken before the last set settled | nothing: the transition may be under way |
| no settled controls yet, and the reading's `applied` is a value | they become the settled controls; nothing is sent |
| the reading's `limited` is anything but a known `false` | nothing: the platform's limit, or doubt about it, authorizes no set |
| the reading's `applied` is a value and is not the settled controls | the platform lost the setting: send the request again |
| the service chooses the level, and the reading's `delivered` is a value more than `cpufreq_tolerance`, 2 percent, from the settled level | the platform lost the setting: send the request again |
| otherwise | nothing |

The table tests the contract the platform has, not one remembered
frequency. A platform that holds a level is expected to deliver the
level it said it set. A platform that chooses its own level moves
anywhere in the range it was given and may leave it for reasons of its
own, as CPPC allows above the maximum "in the event it is necessitated
by internal package optimization" (8.4.6.1.2.1), so its `delivered`
never causes a set; only its controls reading back as other than the
settled ones does.

`limited` in the record is the platform's own report, kept as the
reading gives it and never derived from the comparison. A clock capped
at its lowest level on a board whose supply is weak reads `limited`
true although its rate is the rate asked.

So the service distinguishes four things a slower clock can mean. The
platform clamped in its answer: shown, and left. The platform has not
finished: waited for. The platform holds the clock for heat or supply:
shown as `limited`, and left, since a set would be refused or would work
against the board's own protection. The platform dropped what it had put
in force without saying: set again, once a check, and the answer to that
set settles the controls afresh.

**On the Pi** the reading is the sensor driver's snapshot, read locally
when the sensor driver says a poll has ended: `arm_clock`, the measured
rate of the firmware clock the member of `fw_cpu_clock` names, gives
`delivered` and `frequency`; the throttle flags give `limited`, true
when `under_voltage`, `arm_capped`, `throttled` or `soft_temp_limit` is
set and a status when the flags' reading has none; `applied` is what the
last acknowledgement said; and `available` is `unsupported`. The
acknowledgement carries the rate set, so the settled controls are known
at once, and only the measured rate can show a loss. The generator finds
the reading for a clock by its tag and id; no declaration pairs them by
hand. A check sends no request to the platform unless it decides to set.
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

## The inspection record

The inspection schema gains the kind `cpu_clock` at the paths `[cpufreq,
Clock]`, listed at `[cpufreq]`, reported by `service`, shown as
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
| `selects` | `service` or `platform` | who chooses the level inside the request |
| `floor` | level | the highest floor held, the service's own among them |
| `cap` | level | the lowest cap held, the highest level when none is |
| `low`, `high` | level | the range the bounds give, from which the request follows |
| `applied` | two levels | the range the platform says is in force |
| `delivered` | level | the level the platform reports its CPUs ran at |
| `frequency` | rate, unit `Hz` | the rate the platform reports them running at |
| `limited` | boolean | whether the platform reports that it holds the clock down |
| `available` | level | the highest level the platform says it can hold at present |
| `sets` | count | sets sent since the service started |
| `set_duration` | `duration` | how long the last acknowledged set took |

`floor`, `cap`, `low` and `high` are the service's own decisions and,
with the first five attributes, are values once every clock is
described; before that each is `unknown`, and `sets` is 0. `applied`, `delivered`, `frequency`, `limited`, `available`
and `set_duration` are what the platform said, and each is a value or a
status: `unknown` before the first answer or reading, `unsupported`
where the platform gives none, `{timeout, Ms}` and `{error, _}` as a
set's result gives them. They render as `[unknown]`, `[unsupported]`,
`[timeout 1000]` and `[error]`, as every `/proc` value does. A level is
a number without a unit; a reader who wants hertz reads `frequency`.

`Hz` is a unit of the schema, shared with `/proc/sensors`. The collector
`erx_cpufreq_records` turns the service's state into the record, checked
by `erx_schema:validate_record/1`. A runtime with no frequency service
answers the paths `{error, unsupported}`, and a service that does not
answer `{error, failed}`. On a machine with no CPU clock, `[cpufreq]`
lists nothing and `/proc/cpufreq` holds only its `status` file, which is the
true report. No attribute of a CPU's own record repeats the level; a
reader finds a CPU's clock by `cpus`.

**What every session learns from it.** The attributes above are `visible
any`, because in a release build no session has machine-wide scope,
root's included ([design-live.md](design-live.md#inspection), "Scopes"),
so the session that limits a clock could not otherwise read what its
limit did. A program can measure the rate of the CPU it runs on by
timing itself, but the record says more than that, and all of it reaches
every session: the board's levels; that a cap or a floor is held and at
what level, though not by whom; what the platform put in force, and that
it holds the clock down, which says the board is hot or its supply weak;
how many sets were sent and how long the last took; and, on a clock that
follows the load, through `floor`, when demand moved the level. That
last is the activity of other domains at the grain of the service's
looks. A CPU's idle time, already `visible any`, gives every session
each CPU's total busy share finer and sooner, so the record opens no
channel that is not open. No attribute names a domain, a process or a
user.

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
may cause is the service's own work, bounded for the channel whoever
causes it ([Setting a level](#setting-a-level)): a session that
alternates two limits without pause gets at most the sets that fit in a
tenth of the worker's time, and the last limit written is the one in
force.

The grammar is `erx_cpufreq_ctl:parse/1`, a pure function with a fuzz
target, since the line is untrusted input to the service. There is no
`status` file: a clock's state is state the system observes, which
belongs at `/proc`, and a second copy in the tree would be one fact with
two sources.

### What a FreeBSD user finds

| On FreeBSD | On erXos | The difference |
| --- | --- | --- |
| `sysctl dev.cpu.0.freq` | `cat /proc/cpufreq/arm/status`, `frequency` | hertz, with a status when the platform reports none; one record per clock, not per CPU |
| `sysctl dev.cpu.0.freq_levels` | `levels` in the same record | levels on the platform's scale, megahertz on the Pi |
| `sysctl dev.cpu.0.freq=600` | `service cpufreq limit arm 600` | a cap, not a setting: it cannot raise the clock, and it lasts until `none` or reboot. FreeBSD sets the nearest level (`kern_cpu.c:977-987`) and another setter may override it |
| `powerd`, `powerd_enable`, `-a maximum`, `-a adaptive` | nothing to run or choose | no daemon samples load, and no mode is set |
| `powerd -M 600` | `service cpufreq limit arm 600` | the same meaning |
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
probe within 2 percent of the measured rate.

## Where demand comes from

Packages 1 to 3 need nothing of this section or of the four after it. On
their boards the record states no cost, the service's floor is the
sustained level, and demand is not measured. On a platform that chooses
its own level the hardware measures it, inside the range the bounds
give.

These sections design what erXos does on the clocks that remain, those
whose record or platform says what levels cost, for the first
battery-powered board. They fix the seams: what a record says about
cost, what the kernel measures, what the service decides, and what a
domain may ask. Every constant here is an estimate that the first such
board's measurements set, and where a schedule is tuning, only its
contract is stated.

### The cost of a level

A record that knows what its levels cost adds two keys to a clock,
`busy_uw` and `idle_uw`, one figure per level, in microwatts: what one
CPU of the clock draws while it runs at the level, and while it waits
for an interrupt at it. The generator refuses lists of other than one
figure per level, one key without the other, and a level whose `busy_uw`
is below its `idle_uw`. A platform may report the figures itself, in its
driver's description: SCMI gives a power per level and nothing for idle,
so `idle` is 0 there. A platform that names only an efficient level, as
CPPC's Lowest Nonlinear does, orders its levels without figures: from
the efficient level up a level's cost is taken to be the level itself,
and a level below the efficient one is taken to cost more than it. The
Pi 4's record gains the keys only if a recorded measurement shows its
clock would then rest below 1500 MHz ([Performance](#performance)).

For a clock of `N` CPUs, the cost of carrying work `W` at level `L` is

```
cost(L, W) = N * idle(L) + W * (busy(L) - idle(L)) / L
```

`W` is the foreground work the clock's CPUs did over the span measured,
in units of the scale: a CPU that was busy a fraction `f` of the span
while the clock delivered level `D` did `f * D`. The first term is what
the CPUs draw doing nothing at the level, and the second what the work
adds. `erx_cpufreq_core:cost/3` is this function, and
`erx_cpufreq_core:want/3` answers which level a clock runs at:

```
want(Clock, Work, Floor) =
    Floor, if it is fast enough for Work and no level that is fast enough
           costs less by more than cpufreq_margin, 50 thousandths;
    otherwise the cheapest level, from the lowest to the sustained,
           that is fast enough, the fastest of several that cost the same;
    the sustained level if none is fast enough.
```

A CPU is **fast enough** at level `L` when its foreground work fits in
`cpufreq_target`, 800 thousandths, of its time there. A CPU busy for
more than `cpufreq_saturated`, 950 thousandths, of the span may have had
more work than it showed, so only the sustained level is fast enough for
it.

Racing to idle and slowing down are the two ends of the answer, and
nothing chooses between them but the board's figures. Where idle power
is the same at every level and the work's added cost per unit falls as
the level rises, the cheapest level is the sustained one and the clock
stands. Where a lower level adds less per unit of work, the clock comes
to rest there. The margin keeps the floor where it is across a tie and
across small swings around a crossover, so the floor never moves for
nothing. The standing floor is this function with nothing to compare: a
record without figures says no level is cheaper than another, so the
fastest level the platform sustains is the answer for any work.

### What the kernel measures

The frequency service keeps no account of load. The kernel's charge
function is the one account of CPU time, and erXos's kernel gives the
service two things from it. The report is read through the root
resource and the watch needs `POWER` on it, the right that ends the
machine, so only the system domain uses either.

* **Each CPU's background time.** The CPU report of `erx_object_info`
  gains, beside the idle time it has, the time the CPU ran **background
  work**, threads at an urgency below `ERX_URGENCY_BACKGROUND`, 16.
  Foreground time is the rest of a span: what is neither idle nor
  background.
* **A watch.** `erx_cpu_watch(res (POWER), cpus, irq (TRIGGER) or
  ERX_CAP_NULL, rate, depth_ns)` arms one notice for a set of CPUs. Each
  keeps a **fill**, a time that starts at 0: it rises by the length of
  every stretch of foreground work the CPU runs, and falls, never below
  0, by `rate` thousandths of all the time that passes. When a CPU's
  fill reaches `depth_ns` the kernel triggers the IRQ object once and
  disarms the watch. A CPU that works without pause rings after
  `depth_ns * 1000 / (1000 - rate)`, and one that works at or below the
  rate never does. The crossing is found as a quota's exhaustion is: a
  running CPU's one-shot timer is armed no later than the moment its
  fill would reach the depth, and the trigger is an effect the charge
  returns. An idle CPU's fill only falls, so a watch arms no timer on an
  idle CPU and wakes none.

Three rules keep a watch whole. A watch is one IRQ object and the CPUs
that ring it. The call checks its whole CPU mask before it changes
anything, every CPU one the machine has and none in the watch of another
IRQ object, and a refused call changes nothing. Arming an IRQ object
that is already a watch replaces the watch's CPUs and figures together,
and each CPU starts its fill at 0 at its first charge under them, so no
fill is counted against figures it did not start under. CPUs that cross
together ring once: the ring disarms the whole watch in one step that
only one of them wins. And the watch and its IRQ object are attached and
detached as a budget's watch and its IRQ object are
([design-kernel.md](design-kernel.md#budgets), "Watching"): by the arm,
by the disarm, which is the call with `ERX_CAP_NULL` and ends every
watch that has a CPU of the mask, and by the IRQ object's own end.

The kernel decides nothing about a level. It reads no model and no
bound, and makes no request to a platform. The calls and the watch's
record are in [design-kernel.md](design-kernel.md#per-cpu-state), "Idle
and power".

### The follower's contract

`erx_cpufreq_core:follow/3` is the pure state machine of the service's
floor on one clock. Its inputs are a notice and a **look**, a reading of
each of the clock's CPUs' times; its outputs are the floor, a watch to
arm and whether to look again. A span in which the clock's busiest CPU
did less than `cpufreq_quiet`, 10 thousandths, of foreground work counts
as no work. What the machine must keep:

1. **After a look, the floor is `want/3` of the look's span.** Before
   the first look it is the sustained level.
2. **A full CPU is answered within the patience.** Whenever the floor is
   below the sustained level, a watch is armed at the target's rate or
   below, with a depth that a CPU working without pause fills in
   `cpufreq_patience_ms`, 4 ms. A notice from a watch at the target's
   rate raises the floor to the sustained level before anything is read:
   a CPU that fills its level may be at the start of any amount of work,
   and when in doubt the answer is performance.
3. **Nothing goes unnoticed at rest.** While no looks run, any work that
   would make `want/3` move the floor, to a faster level or to a slower
   one, rings the watch. The watch's rate is therefore no higher than
   the least share one CPU must reach for such work to exist: the work
   spread over all the clock's CPUs, and at least the quiet share. A
   notice from a watch below the target's rate starts the looks, and
   where the floor is below the sustained level the watch is armed again
   at the target's rate.
4. **Looks run while there is work to follow.** They run every
   `cpufreq_look_ms`, 200 ms, from the service's start and from every
   notice, until a look finds no work. That look is the last.
5. **At rest nothing runs.** A resting clock has at most one armed
   watch: no timer and no call. Where no amount of work would move the
   floor, as on every standing clock, it has no watch either.

So the floor rises on an event and falls on a slow look. A burst on a
resting clock runs at the resting level for at most two patiences and
the time two notices and a set take, which the first board measures. The
third rule is what makes a resting clock safe whatever the board's
figures are: where a slower level is cheaper for moderate work than the
level the clock rests at, the watch stands at that work's rate, and its
notice starts the looks that move the floor. The five rules are the
contract. The constants, and any schedule of looks that keeps the rules,
are tuning for the first board that follows.

A clock that follows shows one more attribute in its record: `load`, the
share of foreground work of its busiest CPU over the last look's span.
It is `visible all`, as a CPU's background time is
([Security](#security)).

### Background work

Work at an urgency below `ERX_URGENCY_BACKGROUND` is background work. It
counts as no demand: the watch does not count it and `want/3` does not
see it, so it runs at whatever level foreground work or rest gives the
clock. The line is below every group's default base urgency
([design-system.md](design-system.md#resource-policy)), so no work is
background until something places it there: the resource policy, by a
group's base and ceiling, for a domain whose row says its work can wait;
or a runtime, by the urgency it runs an executor at while the executor
holds only work its programmer marked as able to wait, where its group's
range reaches below the line. Which rows and which runtime priorities
map there is their consumer's to state.

This is what Apple's background class and Windows's "Eco" level do, with
no class beside the scheduler's own ordering: the urgency that says a
thread runs after others also says its work is worth no extra power.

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
`erx_pace`, is its runtime's one reporter: it takes the tightest of the
cycles its processes pace, and sends a report when a cycle overran its
target, when the ratio of the two times moved by more than an eighth
since the last report, or when half of `pace_lease_ms` has passed with
cycles running.

**What a report earns is measured, not claimed.** The service keeps, for
each group that reports, when its last report came and what the kernel
had charged the group by then. For a report it takes `E`, the time since
that last report, and `U`, the CPU time the kernel charged the group
over it. `C` is `U / Count`, and `S`, the part of a cycle a faster clock
shortens, is `C`, or `Actual` where `C` is the longer, as for a cycle
that ran on several CPUs at once. `erx_cpufreq_core:earned/4` decides by
the first row that applies:

| The report | Earns |
| --- | --- |
| the group's first | nothing, `unbacked`: it starts the count |
| the group may run only background work, its urgency ceiling being below the line | nothing, `background`: a report does not undo what the policy declared |
| `U` is under `pace_backing`, 125 thousandths, of `E` | nothing, `unbacked`: by the kernel's own count the group did not keep an eighth of a CPU busy over the time it reports on |
| the cycle's waiting, `Actual - S`, is `Target` or more | nothing, `unreachable`: no level meets the target |
| otherwise | a floor at `D * S / (Target - (Actual - S))`, `D` the level delivered over `E`, or the settled level where the platform reports none, held at the lowest level not below it and at most the sustained level |

An earned floor is held on each clock the group runs on, from the report
for eight times `U` and for at most `pace_lease_ms`, 500 ms. It takes
the place of the group's earlier floor at once, and never ends sooner
than that floor would have. Every nanosecond the kernel charges is
counted in exactly one report, so whatever a group reports and however
often, its floors last at most eight times the CPU time it was charged.
A report that earns nothing leaves a running floor as it is.

The answer is `earned`; `capped`, when a cap, the platform's own limit
or the sustained level holds the clock below what the cycle needs;
`unreachable`; `background`; or `unbacked`. A caller told `capped` or
`unreachable` cannot be helped by the clock and lowers what it asks of
itself, a frame's detail or a buffer's length.

**What the grant confers.** `Target`, `Actual` and `Count` are the
caller's words, and no check can tell a true ratio from a false one. So
the authority of a `pace` grant is stated as what a false report could
get: its holder may keep the clocks it runs on at up to their sustained
level for at most eight times the CPU time the kernel charges its group.
Its foreground work gets it the same kind of raise without the facet,
since a CPU that fills its level raises a following clock to the
sustained level within the patience and keeps it there until a look
finds less; what the facet adds is the level a deadline needs before a
CPU has to fill. The manifest's facet rows grant it, and an app holds it
only if its sealed declaration asks for it and the board's row offers
it, as for any service. No report earns a level above the sustained one,
a cap still wins, and the facet admits a group's reports within its
share and one in flight, as every facet does
([design-scheduler.md](design-scheduler.md#service-work)). A report can
only raise a clock; lowering it when cycles have room to spare is
`want/3`'s work.

## Idle states

A CPU with nothing to run waits for an interrupt. That wait is the
shallowest **idle state**, the only one every platform has and the only
one a record does not list. A record lists the deeper states its
platform offers under `idle_states`, from the shallowest to the deepest
by the power they draw, as ACPI lists its own:

| Key | Meaning |
| --- | --- |
| `name` | the state's name on every surface |
| `wake_us` | the worst-case time from an interrupt to the CPU running again |
| `residency_us` | the time after which the state has saved more than it cost to enter and leave |
| `enter` | the platform's own word for entering it, which the architecture's layer passes on ([design-arch-aarch64.md](design-arch-aarch64.md#idle-states)) |
| `loses_state` | present when the CPU's registers do not survive the state, what ACPI's context loss flags say (8.4.3.3.5): the CPU then comes back through its architecture's start path, which restores them |
| `shared` | present when the state powers down more than the one CPU: the platform enters it only when every CPU sharing it has asked for it |

Nothing assumes that a deeper state wakes slower or pays later than a
shallower one; ACPI says it "may not always be the case". A record lists
only states from which every interrupt erXos uses still wakes the CPU;
one that powers down what an interrupt needs is left out, the duty ACPI
states for its own tables (8.4.3.3.7). The generator refuses a list
longer than `idle_states_max`, 8.

**The kernel chooses.** The idle thread of
[design-kernel.md](design-kernel.md#per-cpu-state) asks one pure
function before it waits:

```
erx_idle_pick(states, limit, until, typical) =
    the deepest state S with
        S.wake      <= limit,
        S.wake      <= until, and
        S.residency <= the shorter of (until - S.wake) and typical;
    the plain wait if none
```

`limit` is the CPU's wake limit. `until` is the time to the CPU's next
armed deadline, which its timer wheel knows exactly, and `typical` is
the median of the CPU's last eight idle stretches, which stands for the
interrupts nobody can predict. The function reads no hardware, builds
for the host and is tested there.

**No timer is late because a CPU slept deep.** The idle thread arms the
CPU's wake for the state's `wake_us` before its next deadline, which is
why the pick counts a state's residency against what is left of the
time after that. So only what cannot be predicted pays for depth, a
device's interrupt and a wake from another CPU, and the wake limit
bounds that.

**The wake limit is a third kind of bound**, a time in microseconds. It
combines by minimum and ends with its holder, as a cap does, and
`resolve/2` returns it with the range. The service itself holds one at
the record's `wake_limit_us` on every clock. That key is 0 where the
record has none, so a board sleeps no deeper than the plain wait until
its record says what wake time its users accept. Other holders can only
shorten it: the device service holds a device's `wake_limit_us`, a key
of its manifest row, on the clocks its driver's group may run on while
the device is placed, for a device whose buffer overruns sooner than a
deep state wakes. That holder is built with the idle states themselves,
since a record that lists a deep state is safe only with it. The service
hands each clock's limit to the kernel with `erx_cpu_wake_limit(res
(POWER), cpus, wake_ns)`, which checks its whole mask before it changes
anything. A longer limit takes effect at each CPU's next pick, and a
shorter one is in force when the call returns: a CPU asleep in a state
the new limit does not allow is woken to pick again.

A clock's record shows the wake limit in force as `wake_limit`, a
duration. The kernel reports each CPU's time in each state and the
number of times it entered it; they divide the idle time that is already
`visible any` and are shown with it.

## More than one clock

On a machine whose CPUs share one clock, as the Pi 4's do, a level
changes every group's work by the same factor and no share between
groups moves. A machine with fast CPUs and slow ones has a clock for
each kind, and where a group runs then matters as much as how fast.
What this design fixes for such a machine is one seam:

**Concurrency and speed are two quantities.** A group's capacity stays
what [design-scheduler.md](design-scheduler.md#status-words-and-capacity)
defines: how many CPUs of concurrency it can expect, from which a
runtime takes its count of executors. Four slow CPUs are four CPUs. A
CPU's **speed**, the work it does against the machine's fastest CPU, is
a second quantity that only placement reads. Nothing multiplies a
capacity by a speed.

The intended construction is that the resource policy places each
group's run by `cost/3`, starting it on the cheapest clock that carries
the group's measured work. A run is the cpuset's CPUs in order from a
first position, and ERTS keeps its load on the first schedulers of its
run (`otp/erts/emulator/beam/erl_process.c:5023-5040`), so light work
stays on the cheap CPUs and only work that needs them reaches the fast
ones, with no decision per wake-up and no load balancing in the kernel.
The policy's rule, the record's keys for speed and the tests are
designed with the first machine that has two clocks, from its
measurements.

## Caps for heat, power and the battery

A cap is the one way anything holds a clock down, and the lowest cap
wins over every floor. Three kinds of party hold one:

| Holder | Cap |
| --- | --- |
| root, by `limit` | a level the operator names |
| a process that watches a temperature, on a board whose platform does not throttle by itself | the level its control loop allows, a loop that board's port designs |
| the service that owns a battery's state | the level the battery's state allows: the draw a low charge permits, or a saving the user asked for |

**A power budget is a cap computed for the worst case.** A holder may
state its cap as a power: `erx_cpufreq:hold(Clock, power, Microwatts)`.
`erx_cpufreq_core:cap_for/2` turns it into the highest level at which
all the clock's CPUs, every one busy, draw within the budget: `N *
busy(L)` is at most the budget. It reads no measurement of load, so
background work and a burst that no look has seen are inside it. Where
even the lowest level draws more, the cap is held at the lowest level
and the holder is answered `infeasible`: a clock can do no more, and a
budget below that needs CPU time withheld, which is a quota's work and
not a clock's. On a clock whose levels have no power figures the call
answers `{error, unsupported}`.

So the cost function finds the cheapest level for the work, and a
ceiling never rests on an estimate of the work. A cap may name a level
below the efficient one; ACPI notes such a level "may actually cause an
efficiency penalty, but should reduce the instantaneous power
consumption" (8.4.6.1.1.5), which is what a ceiling is for.

The platform's own limits are not bounds. The firmware's throttle on the
Pi, CPPC's guaranteed level and a limit SCMI's platform sets are read
back as `limited` and `available`, shown, and left.

## Energy as a budget

**What a domain can make the machine spend** has two parts, and each has
its bound.

* **Its own draw** is at most its CPU quota times the busy power of the
  highest level of the clocks it runs on, whatever it reports and whatever
  raised the clock. The kernel's enforcement of the quota is the whole
  mechanism.
* **What it adds by raising a shared clock.** A domain whose foreground
  work, or whose `pace` reports, raise a clock makes every CPU of the
  clock draw more while idle and makes other groups' work cost more per
  unit, and none of that is charged to it. It is bounded by the clock:
  at most the difference between the clock's cost at its sustained level
  and at rest, for as long as the domain keeps working, and never past a
  cap. A machine-wide budget is therefore a cap
  ([Caps for heat, power and the battery](#caps-for-heat-power-and-the-battery)),
  which no domain's work or report passes.

**An energy allowance is a tighter quota.** A row may state an energy
allowance for a domain or a principal, in milliwatts over the policy's
period. The policy turns it into CPU time at the worst case: the
allowance divided by the busy power of the highest level of the clocks
the group runs on, and the group's quota is the lower of that and the
quota its row gives. The allowance is then a wall in every period by the quota's own
enforcement, with no account of energy and no second quota in the
kernel. The conversion is conservative: a group that runs at a lower
level draws less than it was allowed. Whether a finer conversion is
worth a mechanism, and the row's syntax, are decided with the first
board that states an allowance.

**Attribution is deferred.** Showing what each group's work drew needs
energy counted where time is charged, and a count made from the level
the service last heard of is a model: a platform that changes its level
by itself is not seen by it. Such a count joins this design with its
first consumer, labelled as modelled energy, once that consumer says how
exact it must be.

## The scheduler

CPU time has one authority, the kernel, and this design leaves it so.
The frequency service grants no time and changes no grant.

* **Quotas and slices are times.** A group's quota per period, a slice
  and every deadline are measured on the architecture's counter, whose
  rate does not follow the CPU's clock. A lower level makes a slice do
  less work; it does not change who runs, for how long or when.
* **One clock scales every group alike.** On a machine whose CPUs share
  one clock, the resource policy has nothing to learn from a level or a
  limit.
* **Capacity is concurrency.** No level and no speed changes a group's
  capacity or its count of executors.
* **What the kernel adds** for the first battery-powered board is
  measurement and sleep: a counter and a watch's fill on each CPU, and
  the choice of an idle state. Each is a pure function over plain data
  in the kernel's functional core.
* **No level is chosen per slice.** A scheduler that picks a level at
  every dispatch needs a control it can write in the dispatch path. The
  Pi's is a firmware request that a thread waits for, bounded at 1 s;
  the model and the bounds the choice reads live in an Erlang service;
  and the watch already removes the lag a sampling governor has
  ([Alternatives considered](#alternatives-considered)).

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
  cost and a worst-case latency, the greatest of which is the clock's
  transition time; its sustained level is the domain's
  `sustained_perf_level`, and a level's frequency is its value times
  `sustained_freq` over that (4.5.3.4, 4.5.3.5). The service chooses the
  level: `set` is `PERFORMANCE_LEVEL_SET` of the request's low end, with
  `PERFORMANCE_LIMITS_SET` where another agent can move the domain
  (4.5.3.6, 4.5.3.8). The acknowledgement says only that the command was
  accepted, so `set` answers `ok`, and the settled controls are what the
  platform's notification or `PERFORMANCE_LEVEL_GET` reports once the
  transition time has passed. A limits-changed notification gives
  `limited` and `available`. The domain's `rate_limit` is the least time
  between sets, and the clocks of one SCMI transport share a channel.
* **ACPI CPPC, and x86 hardware-managed states.** A clock's scale is a
  range, from Lowest to Highest, with Nominal the sustained level and
  Lowest Nonlinear the efficient one; no level is assumed to be a
  frequency, and `frequency` is `unsupported` unless the platform offers
  its optional mapping, which is then shown and never used to decide.
  Where the hardware chooses its own level, the request's two ends are
  the Minimum and Maximum registers, the service's floor is the lowest
  level, and the hardware's energy preference is a figure of the record
  that the driver writes once. Where it does not, the service chooses
  and writes the Desired register. The reference and delivered counters
  give `delivered`; Guaranteed gives `available`; the Performance
  Limited register, or a Guaranteed below Nominal, gives `limited`.

How an SCMI or CPPC driver reaches its platform, a kernel call or a
device's registers, is its port's design. The rule, the bounds, the
record and the surfaces do not change.

## Concurrency and failure

* **One process owns the bounds.** `erx_cpufreq` is a `gen_server` in the
  system domain, started after the device service and after
  `erx_cpufreq_keeper`. A crash of the service restarts the service
  alone; the keeper is never restarted, and its end ends the machine
  ([Bounds](#bounds)). Every bound, every
  decision and every set of a clock passes through the service, in the
  order its messages arrive.
* **One request at a time at the firmware.** The device service's
  firmware worker sends one request at a time
  ([design-board-sensors.md](design-board-sensors.md#concurrency-and-failure)).
  The frequency service is one more caller inside the system domain,
  behind no facet, and holds at most one request per channel there. On
  the Pi a set waits behind at most one request of each other caller, a
  reading, a power step and the VL805's notification, each at most 1 s,
  which is inside the worker's 5 s deadline.
* **A set and a reading.** A reading taken before a set has settled may
  show the old rate. The check passes over it, so a level change never
  causes a second set by itself.
* **A mailbox that stops answering.** The first request to meet it waits
  1 s; every later request of the boot answers `etimedout` at once. The
  clock stays at the level it had, the record shows `[timeout 1000]`,
  the log has one error line, and the service goes on asking once a
  retry period at no cost.
* **A firmware that ignores the tag, or has no such clock.** The verdict
  is `unsupported`, logged once. The clock runs as the firmware leaves
  it, and `limit` is refused with `enotsup`.
* **A firmware that clamps or throttles.** The clamp is the settled
  controls; `limited` reads true under a throttle, and the sensors'
  warnings reach the console
  ([design-board-sensors.md](design-board-sensors.md#the-sensor-driver)).
  Nothing is sent for either.
* **The device service's restart** fails the set in flight with
  `{error, failed}`; the retry sends it to the new one.
* **The sensor driver's crash** makes the reading `unknown` until its
  first poll ends; the check waits, and doubt sends nothing.
* **The frequency service's crash.** Its supervisor restarts it under
  the rule of every system service
  ([design-system.md](design-system.md#system-services)). The clock
  stays at the last request while it is down. The restarted service
  takes the table from the keeper, holds its own floor again, waits out
  what the channel is owed and sets the request the surviving bounds
  give, so a cap is never lost. A service that cannot stay up ends the
  system release's supervisor, and so the machine, as any system service
  does. Its keeper is never restarted on the way. No platform can cause that,
  since every answer of one is a value to the core and no step of the
  start waits on one.
* **A process of the system domain that ends** loses its bound at the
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
| a write to `/svc/cpufreq/ctl` | success | the bound is recorded |
| | `einval` | not a line of the grammar; a `LEVEL` below the clock's lowest level, which no level satisfies |
| | `enxio` | no clock of that name, every name on a machine with none |
| | `enotsup` | the platform does not set this clock |
| | `eio` | the service ended before it answered |
| an open of `/svc/cpufreq/ctl` for reading | `eacces` | the file is write-only |
| `[cpufreq]`, `[cpufreq, Clock]` | `{error, unsupported}` | no frequency service in this runtime |
| | `{error, failed}` | a frequency service that does not answer |
| `/proc/cpufreq/CLOCK/status` | `enoent` | no such clock |
| `erx_cpufreq:hold(Clock, power, Microwatts)` | `ok`, `infeasible` | as [Caps for heat, power and the battery](#caps-for-heat-power-and-the-battery) gives them |
| | `{error, unsupported}` | the clock's levels have no power figures |
| `erx_cpu_watch`, `erx_cpu_wake_limit` | `ERX_ERIGHTS` | a resource without `POWER` |
| | `ERX_EINVAL` | a CPU the machine lacks; a rate of 1000 or more, or a depth of 0 |
| | `ERX_EBUSY` | a CPU in the watch of another IRQ object, or an IRQ object that is a budget's watch |
| | `ERX_ENOTSUP` | on Fiasco and in hosted mode, where the service then treats every clock as one whose busy time is not reported |
| a `pace` request, `{cycle, Target, Actual, Count}` | `earned`, `capped`, `unreachable`, `background`, `unbacked` | as [The pace facet](#the-pace-facet) gives them |
| | `{error, badarg}` | a `Target` or `Count` of 0, or a value past its limit, which `erx_pace_facet:decode/1` refuses |
| | `{error, unsupported}` | the kernel reports no CPU time for the caller's group, as on Fiasco |
| | `{error, busy}` | a report sent while one is in flight |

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
to the board's own default range, which probe F1 confirms, and its
answer shows the clamp. A bench set's card has no such second bound,
since the card writer derives its `arm_freq` from the same record; it
never writes `over_voltage`, with which alone the documentation says the
warranty bit is set.

**Who may lower a clock.** A session that holds the `cpufreq` grant,
which the manifest gives to root's sessions alone. A cap can slow the
machine to its lowest level, on the Pi 4 the rate the board runs at when
nothing sets its clock, and cannot stop it. The right is the grant, as
for the `machine` tree, whose holder can already end the machine.

**Who may raise one.** Inside the system domain, the service's own floor
and the processes that hold a bound. On a clock that stands, nothing
outside it: the level is already the sustained one. On a clock that
follows the load, two things, and neither passes a cap or the sustained
level: a domain's own foreground work, for as long as it runs; and a
`pace` report, whose authority is what its grant confers
([The pace facet](#the-pace-facet)). What either can make the machine
spend is stated in [Energy as a budget](#energy-as-a-budget). On Fiasco
a domain's CPU time is bounded by a band and a thread limit and not by a
quota (FD15), no clock follows, and a manifest that states an energy
allowance is refused for a Fiasco build, since nothing there would
enforce it (FD35,
[design-fiasco.md](design-fiasco.md#downsides-against-erxoss-kernel)).

**What the firmware worker can be made to do.** At most one set in
flight per channel, and sets that take at most one set's time and a
tenth of the rest, a sixth after a set the platform never answered,
whoever asks and across the service's restarts
([Setting a level](#setting-a-level)).

**What the record shows** is stated with the record
([The inspection record](#the-inspection-record)). Two values that
following the load adds are `visible all`, and so reach no session of a
release build: a clock's `load` and a CPU's background time. Every
session can still compute a CPU's total busy share from its idle time,
as it can without this design. The split of that share into foreground
and background, which says what the policy thinks of other domains'
work, is not shown; a session can infer its rough shape, since a clock
that stays low while its CPUs are busy is carrying background work, and
any program can time the level it runs at. A shared clock is in that way
a channel: one domain's work changes the level another domain's code
runs at. This design does not make the channel, which sharing a CPU
already opens, and does not close it.

**Input.** The firmware's answer is device-written memory: the kernel
copies at most the tag's 8-byte window from fixed offsets, and the
decoder is a pure function with a fuzz target that returns a level or a
status for any bytes. The `ctl` line is a session's input: one bounded
line through a fuzzed grammar. A `pace` report is three numbers through
the facet's decoder, and what it earns rests on the kernel's count of
its group's CPU time, which no report states. Log lines hold only
numbers the service computed.

**The firmware** itself is the board's closed binary and inside the
trusted base ([design.md](design.md#residual-risks)); nothing here
defends against it.

## On Fiasco

The service, its core, the keeper, the driver and the tree are Erlang in
the system domain, the same code on either kernel. The one path to the
hardware is the firmware request, which on Fiasco the root backend makes
in user mode with the mailbox mapped into the root task (FD29,
[design-fiasco.md](design-fiasco.md#the-firmware-request)), and on
erXos's kernel is `erx_firmware_request`. The domain library gains a
third firmware entry beside the bridge's and the power line's, which
resolves a clock and a level to a row of the view and returns the row's
answer; the build check that only the library's firmware entries call
the backend covers it as it stands.

Packages 1 to 3 are complete on Fiasco, and they are all a mains-powered
board needs and all that 0.2 ships. What erXos's kernel adds for the
first battery-powered board, Fiasco does not have (FD35):

| erXos's kernel | On Fiasco | What follows |
| --- | --- | --- |
| each CPU's idle and background time; the watch | no CPU reports idle time, and no watch | the service's floor is the sustained level on every clock whose level the service chooses, whatever its record states: every such clock stands |
| idle states chosen within a wake limit | the plain wait | an idle CPU sleeps no deeper |
| a group's CPU time and quota | neither (FD15) | `pace` answers `{error, unsupported}`, and a manifest with an energy allowance does not build |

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
| a clock at rest that follows | at most one watch armed; no timer, no kernel call | none while nothing happens | with no notice delivered, the model kernel sees 0 calls after the arm and the service has no timer |
| a notice | one CPU report per CPU of the clock, which starts the first look's span; at most one set and one `erx_cpu_watch` | the same: the span must start somewhere | one notice on a 4-CPU clock causes 4 report calls, at most one `set` and one arm |
| a clock that follows, while its CPUs do foreground work | one look every 200 ms, of one CPU report per CPU; no set while the answer holds | a notice at each change of the answer alone, which would have the kernel wake idle CPUs to report that work fell | 10 s of steady work at 300 thousandths cause at most 51 looks and 0 sets after the first look's |
| a cycle of paced work | nothing leaves the domain unless the cycle overran, the ratio moved or half the lease passed | a report when something changed | 1,000 steady cycles of 16.7 ms send at most 67 reports, 4 a second, and 1,000 that end send 0 after the last |
| a `pace` report | one facet round trip, one group report and at most one set | one round trip | the model kernel sees one group report per `cycle` |
| a CPU going idle | one `erx_idle_pick` over at most 8 states and a median of 8; no call | the pick | the pick's host test counts at most 8 states examined per call |
| a charge, for the watch and the counter | one comparison and two additions | the same | read off the charge core; the scheduler's decision-cost bench covers it |

## Verification

Each passing case is paired with a seeded fault that makes it fail. The
cases of packages 1 to 3 come first and are complete; those of the later
packages name what each core must keep, and their figures are set with
their constants.

**Host tests of the generator and the record:**

| Case | Seeded fault |
| --- | --- |
| the Pi 4's record yields, after its reading rows, the machine rows `arm_600` and `arm_1500`, each `set_clock_rate` with words 3, the rate in hertz and 0, and one `cpu_clocks` row of CPUs 0 to 3, two levels, the second sustained | the levels written in the record's order without the ascending check: a record that lists 1500 before 600 builds, and level 0 is the top |
| each refusal of [the table above](#cpu-clocks-and-levels), one record each | the record reader passing a `set_clock_rate` row through as a device row's: a row with clock id 4 builds |
| QEMU `virt`'s record yields no clock and no level row | a default clock written for a record with none |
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
| `resolve/2`, exhaustively over every list of up to four levels, every range of up to eight, and every set of up to three bounds: `low` never exceeds `high`; `high` is the lowest cap; `low` is the highest floor unless `high` is lower; adding a cap raises neither end; adding a floor lowers neither end and never moves `high`; removing a bound gives the result of the set without it | floors applied after caps, under which a floor above a cap lifts the clock past it; the lowest floor taken for the highest |
| a bound's level: on levels 600 and 1500 a cap of 1400 is held at 600, a floor of 700 at 1500, and a cap of 500 is refused; on a range every whole number is its own level | the nearest level chosen: the cap is 1500 |
| the request: `low..low` where the service chooses, `low..high` where the platform does | the range sent to a platform that holds one level: the model driver is asked for two ends |
| `step/3`, exhaustively over every sequence of up to eight events of its closed set on a channel of two clocks of two levels each: never two sets in flight on the channel; no set for a clock after its `unsupported`; at most one set per retry period for a clock whose sets fail; no set on the channel sooner than the wait after the last, and with a last set of 100 ms none sooner than 900 ms; a clock that has waited longest goes first; once idle after a success, each clock's acknowledged request is the request wanted; an acknowledgement of a retired attempt changes nothing; a state rebuilt from the keeper's table owes the same wait, and waits for a set it finds unanswered until that set's deadline | the in-flight guard kept per clock: two clocks' sets overlap on one worker; the retry sent at the failure; the wait taken from the constant alone, under which sets of 100 ms follow each other every 10 ms; the request that changed in flight forgotten; the deadline removed, under which one unanswered set blocks every later one; the pacing state left out of the table: a restarted service sets at once |
| each row of `verdict/2`'s table, one state each, and the seven it must not confuse: asked for 1500 and acknowledged 1200, a reading of `applied` 1200 and `delivered` 1200 sends nothing; an acknowledgement of `ok` and a reading of the old controls taken before the transition time sends nothing; the first `applied` after it becomes the settled controls and sends nothing; a reading whose `limited` is `true` with `delivered` at the settled level keeps `limited` true and sends nothing; one whose `limited` is `unknown` with `delivered` far off sends nothing; a platform that chooses its own level with `delivered` anywhere in or out of the range sends nothing; after a failed set, a reading that shows the setting lost sends nothing before the retry time | the reading compared with the request: the first causes a set at every reading; the transition time ignored: the second causes a set; `limited` derived from the comparison: the fourth reads false; doubt treated as no limit: the fifth causes a set; the delivered test applied to a platform that chooses: the sixth causes a set at every check; the retry time left to the timer's event alone: the seventh sets again at the reading |
| `erx_cpufreq_vc:answer/2`, each row of its table, one reply each | the id echo dropped: an answer for another clock reads as a level; a rate of 0 read as `{ok, 0}` |
| `erx_cpufreq_ctl:parse/1`, each line of the grammar and each refusal | `LEVEL` read without its bound |

**Fuzz targets**, landing with the code: `erx_cpufreq_vc:answer/2` over
arbitrary replies, which returns a level or a status and never crashes
(seeded fault: an answer longer than 8 bytes matched by its first 8);
and `erx_cpufreq_ctl:parse/1` over arbitrary lines (seeded fault:
`LEVEL` read without its bound, which yields a number past 32 bits that
the type refuses). `erx_pace_facet:decode/1` gets its target with the
facet (seeded fault: a `Count` of 0 admitted, which `earned/4` would
divide by).

**The service, in hosted mode**, against a model driver that records
every call and can acknowledge with or without an applied range, clamp,
delay a transition, refuse, fail, or never answer, as
[design-recovery.md](design-recovery.md#fault-injection-and-tests)
requires of every stack's stand-in:

| Case | Seeded fault |
| --- | --- |
| each row of [Costs](#costs) for a standing clock, a bound and a reading, at its count | the fault that row's cost would hide: a timer kept on a standing clock; a set for a bound that changed nothing |
| after its start returns, each clock gets exactly one set, of its sustained level | no floor of the service's own: the set names the lowest level |
| a model that clamps 1500 to 1200 in its acknowledgement and then reads back 1200 for 1,000 readings: 0 sets after the first, `applied` reads 1200, and the log has one warning | the settled controls taken from the request: `sets` grows with every reading |
| a model that acknowledges with `ok`, reads back the old level until its transition time and the new one after, as SCMI may: 0 sets after the first, and `applied` reads `[unknown]` and then the range | the acknowledgement taken for the applied range: `applied` shows the request before the platform said so |
| `limit arm 600` causes one set of the lowest level and `limit arm none` one of the sustained | `none` leaving the cap in place |
| the service is killed while `limit arm 600` is held: the restarted one's first set is of 600, `cap` reads 600, and the set waits out what the channel is owed | the table owned by the service alone: the first set is of 1500 |
| the keeper is killed: the system release's supervisor shuts down, and no second keeper starts | a keeper restarted as an ordinary child: its service starts on an empty table and sets a clock with no cap held |
| the service is killed past its supervisor's restarts: the supervisor shuts down, and no second keeper starts on the way | the keeper and the service under a supervisor of their own, restarted with it on an empty table |
| a call the keeper does not know: it answers `{error, refused}` and stays | the call unanswered by any clause: the keeper ends, and the machine with it |
| a model that never answers: at the deadline the record reads `[timeout 5000]`, and the retry sends again | the deadline removed: no second set is seen |
| a model that fails three sets and acknowledges the fourth: the sets are one retry period apart, and the log has one failure line and one recovery line | the retry sent on the failure: four sets inside one period |
| a model that answers `unsupported`: no further set, and `limit` answers `enotsup` | the verdict not kept: a set at every check |
| a model that chooses its own level and delivers anywhere in its range for 1,000 readings: 0 sets after the first | the delivered test applied to it: a set at every reading |
| a reading that drops to the lowest level with `limited` false causes one set per reading until it returns; with `limited` true, none, and `sets` does not grow | the driver's report of a limit not passed to the core: `sets` grows under the limit |
| the collector renders `unknown`, `unsupported`, `{timeout, 1000}` and `{error, _}` for each of the platform's attributes | a status rendered as 0 |

**The firmware worker**, in the hosted test of
[design-board-sensors.md](design-board-sensors.md#verification) with the
library call that takes its full second: a set of a clock running beside
a sensor poll, a power cycle and the bridge's notification never
overlaps another call, and a session that writes `limit arm 600` and
`limit arm none` in a loop for 30 s holds the worker for at most one
set's time and 3 s of them. Seeded faults: the driver calling
`erx_domain_lib:firmware/2` itself; the wait's nine-times rule removed,
under which the worker is held nearly throughout.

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

**Probe F1, on the board**, before the first row is sent, from a lab
build of erXos whose system domain sends the tags in place of Raspberry
Pi OS's `vcmailbox`, so no other frequency driver runs and the probe
records what holds over time as well as the answers and the rates
measured straight after them:

* the answer to a set of the ARM clock at 600 MHz and at 1500 MHz, with
  the third word 0 and 1, and in FreeBSD's 8-byte form;
* the answer to a rate between the levels, 1000 MHz, and to one above
  the top, 2000 MHz;
* before and after each set, the measured ARM and CORE rates
  (`0x00030047`, ids 3 and 4) and the core voltage (`0x00030003`, id 1);
* the ARM clock's lowest and highest rates (`0x00030007`, `0x00030004`);
* the measured ARM rate over six minutes with no set, with a set at boot
  and with one after the firmware's own change at a minute, idle and
  under three busy cores.

What it found is stated where it bears: in
[What the Raspberry Pi's firmware offers](#what-the-raspberry-pis-firmware-offers),
in [The slowdown this design removes](#the-slowdown-this-design-removes)
and at the third word of the rows.

**The board pass**, steps added to the boot of the
[Raspberry Pi 4 guide](guide/raspberry-pi-4.md#first-boot) on a normal
card, once per change to the frequency service, its rows or the mailbox
core:

1. In the first minute of uptime, time the hash of
   [The slowdown this design removes](#the-slowdown-this-design-removes)
   in a session, since the system domain has no `crypto`. Then run a
   CPU-bound loop on three of the four cores for 120 s, and time the
   hash again while it runs, past 150 s of uptime. The two times agree
   within 5 percent, and `/proc/cpufreq/arm/status` shows `applied` at
   1500. Probe F1 found that the firmware keeps a rate it acknowledged,
   so the first package sets the clock at boot and checks no measured
   rate; a second time 2.5 times the first fails this step. Seeded
   fault: a card whose record has no clock, which is the image the
   probes above were taken on; its second time is 2.5 times its first.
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

**The later packages' cores**, each a pure function tested on the host:

| Core | What its tests hold it to | Seeded fault |
| --- | --- | --- |
| `cost/3` and `want/3` | on records of three levels: no powers gives the sustained level with no report read; equal idle power and a falling added cost give the sustained level for any work; both rising give the lowest level fast enough; a CPU at 950 thousandths gives the sustained level; a level cheaper by less than the margin does not move the floor, and one cheaper by more does | the idle term dropped; the margin dropped, under which work that swings across a crossover moves the floor at every look; the target read as 1000 thousandths |
| `follow/3` | exhaustively over sequences of notices and looks on small models, the contract's five rules; the second and third on every reachable state and every amount of work on a grid: if the floor is below the sustained level, a watch is armed at the target's rate or below; and if no looks run and `want/3` of that work is not the floor, the watch's rate is at or below the share that work needs of one CPU. One model is levels 1 and 2 with idle powers 1 and 1 and busy powers 2 and 5, where a clock resting at level 2 must watch for the work that level 1 carries cheaper | the watch armed only for work that needs a faster level: on that model work of 0.4 is never looked at; the watch left at its low rate after its notice: a burst then waits for the next look; a watch armed on a record with no powers; looks kept at rest: `next_deadline/1` is never `infinity` |
| the charge core | a thread below `ERX_URGENCY_BACKGROUND` adds to the CPU's background time and one at it does not; a watched CPU's fill rises with foreground work alone and falls by the rate, never below 0; the watch rings once, at the charge that brings a fill to the depth, and not again until armed; a refused arm changes no CPU | the fill raised by background work; the fill let below 0, under which a burst after a long idle stretch does not ring; the watch left armed after it rings |
| `erx_idle_pick` | over every list of up to four states in any order of wake and residency, and limits and times on a grid: the state returned wakes within the limit and within the time to the deadline, pays within what is left after its wake and within the typical stretch, and no deeper state does all four. A state of residency 100 us and wake 50 us is not picked for a deadline 100 us away | residency compared with the whole time to the deadline: that state is picked; the limit compared with residency |
| `cap_for/2` | the level returned draws within the budget with every CPU busy and the next one up does not; a budget below the lowest level's draw answers `infeasible` with the lowest level | the budget compared with the work last measured: a clock at rest is given a cap its background work then breaks; `infeasible` answered as `ok` |
| `earned/4` | each row of its table, and: a group that reports one 10 us cycle against a 1 us target every 250 ms, with nothing else charged to it, earns nothing; one that reports twice a millisecond apart every half second, with 125 us of work between the two and nothing else, earns 1 ms each time; over every sequence of reports on a grid of times and charges, the floors last at most eight times the CPU time charged; a later report never shortens a running floor; a cycle that ran on four CPUs at once earns `D * Actual / Target`; a level above the sustained one is held there and answered `capped`; a group whose ceiling is below the line earns nothing | backing compared with `Target`: the first group holds the clock at its sustained level; a lease of fixed length: the second holds it there with 125 us of work every half second; the count not moved on at a report: the next one counts the same nanoseconds again; `S` taken as `C` alone; the ceiling dropped; the background row dropped |

## Performance

**What changes.** A normal Pi 4 card should run CPU-bound work 2.5 times
faster from its second minute on: the probe's hash in 31.2 ms where it
takes 78.2 ms. The probes give that figure with the firmware holding the
clock; the board pass's first step measured it with the service holding
it, on the lab's Pi 4 (bootloader `13c4219f`, HTTP boot, cpufreq-1 at
26b7405c4, root's session, one scheduler): a median of 31.1 ms at 56 s of
uptime, 31.05 ms at 65 s and 31.04 ms at 174 s, idle, with `applied` at
1500 and one set, against 78.2 ms on a card with no service
([References](#references), the board pass record). No recorded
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
  that would give the Pi 4's record its `busy_uw` and `idle_uw`, and so
  says whether its clock would rest below 1500 MHz.
* on the first board that follows: the time from a notice to the level
  taking effect, with which the bound of requirement 12 is stated; the
  watch's patience, the look's period and the margin against the energy
  and the completion time of an interactive burst; and the wake time
  each idle state adds, against the record's figures. The packages that
  change the scheduler's charge and the idle path come with before and
  after numbers from `tools/erx bench`, as every change to them does.

## Order of work

Each package is the final form of what it builds; none is replaced by a
later one. The first three are what a mains-powered board needs, run on
either kernel, and are ready. The fourth is a measurement. The rest are
built for the first battery-powered board, or for the Pi 4 if the
measurement shows its clock would rest lower; they need erXos's kernel,
and each starts by setting its constants from that board's measurements.

1. **The standing floor on the Pi 4.** The tag, `fw_cpu_clock` and the
   three-word row in the ABI; `cpu_clocks` in the Pi 4's record in place
   of `arm_clock_hz`, the manifest's two tables and the derived rows;
   the library's entry and `erx_devices:cpu_clock/2`; `erx_cpufreq` with
   `resolve/2`, the request, `step/3` with its wait, `verdict/2` and a
   floor at the sustained level; the keeper with the pacing state; the
   driver seam and `erx_cpufreq_vc`, whose `read/1` answers
   `unsupported`; the inspection kind and paths. Probes F1 and F2 come
   first. Its tests are the generator's, the mailbox core's, the pure
   core's, the hosted service's without readings, the `virt` and
   `raspi4b` cells and the board pass's first step. This package removes
   the slowdown.
2. **Readings.** With the sensor driver: `read/1` from its snapshot, the
   check's rows that read one, and `limited`; the board pass's second
   and fourth steps.
3. **The control tree.** The `cpufreq` service and facet rows, the tree,
   the grammar and its fuzz target, and the operator's cap in the
   keeper's table; the board pass's third step.
4. **The measurement** of the Pi 4's power and temperature at each
   level, which decides whether its record gains powers.
5. **Following.** The record's powers; a CPU's background time,
   `erx_cpu_watch` and the charge core's cases; `cost/3`, `want/3` and
   `follow/3`; `load` in the record.
6. **Idle states.** `idle_states` and `wake_limit_us` in the record,
   `erx_idle_pick`, the idle thread's use of it, the architecture's
   entry, the wake limit as a bound, `erx_cpu_wake_limit`, the device
   service's holder of a device's wake limit, and the CPU record's state
   times.
7. **With their first consumers, in any order:** `hold/3` and
   `release/1` for a process of the system domain, with `cap_for/2`,
   first for a battery's or a temperature's cap; the `pace` facet, first
   for the display's frame; background work's rows; an energy
   allowance's row; placement for the first machine with two clocks; the
   Pi 5's record; an SCMI or CPPC driver.

## Alternatives considered

* **`force_turbo=1` on every card.** It removes the slowdown with one
  line and is how the probes above were confirmed. It is a setting of
  one vendor's firmware, so each later board needs its own; erXos could
  then neither lower the clock nor show what it asked for; and a card
  written by other tools would be slow again. Bench sets keep the line,
  for the reason [Benchmarks](#benchmarks) gives.
* **A governor in the kernel's scheduler**, as Linux's `schedutil` and
  OpenBSD's. It reacts within a dispatch, where a notice takes a wake of
  the system domain and a message. It needs a control the dispatch path
  can write, which the first boards lack; it puts the model, the bounds
  and the platform's quirks in the kernel or copies them there; and on
  Fiasco the scheduler has no load figure to compute from. A selector in
  the kernel stays possible behind the driver seam for a platform whose
  control is a register write, if the first such board's measurement of
  the notice's delay shows it pays.
* **A daemon that samples load, on by default**, as `powerd` in adaptive
  mode. It lags every burst by its period at the lowest level, keeps a
  second account of load beside the scheduler's, and wakes on a timer
  while the machine is idle.
* **FreeBSD's priority stack.** One level in force, each setter
  overriding the one below and restoring it afterwards. It needs a
  stack, a priority order that every further party must be placed in,
  and a correct restore from each setter.
* **Modes** (`maximum`, `minimum`, `adaptive`), power plans and
  profiles. Each is a combination of bounds, and a list of modes grows
  with every policy; the bounds do not.
* **Holding the platform to the request.** A check that compares what
  the platform reads back with what was asked sets again at every
  reading under a clamp the platform already acknowledged. The settled
  controls are what the platform said.
* **A quality-of-service class per thread**, as Apple and Windows have.
  It is a second ordering of work beside urgency that the two would have
  to keep in step. Urgency already says which work can wait.
* **A level floor or cap in a group's grant**, or a clamp per task.
  Per-group bounds on one shared clock combine by maximum, under which
  one uncapped group lifts every capped one. A cap belongs to the clock,
  and a group's demand is its measured work.
* **A power cap computed from the work last measured.** It is tighter
  than the worst case while the estimate holds, and it breaks when
  background work or a burst that no look has seen runs. A ceiling that
  protects a supply cannot rest on an estimate.
* **An energy allowance sized from measured energy.** The quota of each
  period would follow the power of the one before, so a group that
  alternates a cheap period with a costly one draws several times its
  allowance for ever. Making that a wall needs an energy debt carried
  across periods, a second quota; the worst-case conversion is a wall
  with none.
* **Backing a `pace` report by its own target, or a lease of fixed
  length.** A caller that names a tiny target and reports one tiny
  cycle, or one that works only in the moment before each report, would
  hold a clock up for almost no work. What backs a report is the CPU
  time the kernel charged since the last one, and the floor lasts eight
  times it.
* **Weighing a group's capacity by its CPUs' speed.** Capacity is the
  count of CPUs a runtime sizes its executors by; four slow CPUs
  reported as two would leave two of them without an executor.
* **A wake limit on each IRQ object**, so that a device's need travelled
  with its line. It would put a policy value in a kernel object and
  leave the bounds in two places.
* **A rate as an argument of the firmware request.** It would let the
  caller, and so a defect in the system domain's Erlang, ask the
  firmware for any rate of any clock. Rows keep the choice at build
  time.
* **Asking the firmware for its lowest and highest rates at boot**, as
  FreeBSD does, in place of levels in the record. Two more tags, two
  more answers to distrust, and a level list that depends on what
  `config.txt` held.
* **Moving the CORE and SDRAM clocks with the ARM**, as FreeBSD does.
  The console and the header's buses divide the core clock, which the
  card fixes; the Pi 4 supports no other SDRAM rate.
* **A kernel call of its own for setting a clock**, or **a driver with
  the mailbox in a domain of its own.** The first would share the
  firmware request's routine, authority, buffer, deadline and results;
  the second breaks PL2, as
  [design-board-sensors.md](design-board-sensors.md#alternatives-considered)
  says of the sensors.
* **Megahertz as the unit of every level.** CPPC's scale has no unit,
  its optional frequencies are for display, and its counters measure
  delivered performance, so a megahertz model would show numbers the
  platform never gave.
* **A set at every check, whether or not anything changed.** Whether the
  firmware treats a repeated set as nothing or moves the clock's PLL
  again is unknown, and it would hide a platform that drops settings in
  place of reporting it.
* **A write to `ctl` that waits for the platform**, so that the session's
  facet could be charged the set's time. A write that failed because the
  firmware timed out would leave the cap held and the writer told it was
  not; the bound on sets holds without it.
* **A `status` file in the control tree**, and **keeping an operator's
  limit across boots.** The first is a second source for what `/proc`
  shows; the second needs a stored setting that the system domain reads
  before the first set, for a consumer that does not exist.

## Open decisions

None of these blocks packages 1 to 3. Each states this design's
recommendation and that of its external review.

* **The kernel's part.** erXos's kernel gains a CPU's background time,
  the watch (`erx_cpu_watch`), and idle states chosen within a wake
  limit (`erx_idle_pick`, `erx_cpu_wake_limit`), and chooses no level.
  Recommendation: accept. The review recommends accepting the counter,
  the watch and the idle machinery once the calls say what a change of
  the CPU mask and the end of an IRQ object do, which
  [What the kernel measures](#what-the-kernel-measures) and
  [design-kernel.md](design-kernel.md#per-cpu-state) state; and it
  recommends that the kernel count no energy until a consumer says how
  exact the count must be. This design agrees on both and counts none
  ([Energy as a budget](#energy-as-a-budget)). The alternative to the
  whole is a governor in the scheduler
  ([Alternatives considered](#alternatives-considered)).
* **Urgency below 16 is background work.** It gives a range of urgency a
  second meaning: work there runs after everything else and is also
  worth no extra power. Recommendation: accept as policy, with the rows
  and runtime priorities that map there stated by their first consumer.
  The review recommends the same, provided a `pace` report cannot undo
  the declaration; it cannot, since a group that may run only background
  work earns nothing.
* **A domain's work raises a clock that follows, and a `pace` grant
  gives its holder the level a deadline needs.** On a standing clock
  nothing outside the system domain raises anything. This design and its
  review agree on the first half: accept that foreground work is
  followed. On `pace` the review withholds its agreement until what a
  report earns is bounded by the caller's spending and not by the
  figures it reports. The rule of [The pace facet](#the-pace-facet) is
  that bound, and the review has not checked it: a group's floors last
  at most eight times the CPU time the kernel charged it, at up to the
  sustained level, which is the kind of raise its foreground work
  already gets. Recommendation: accept the facet with that bound, to be
  built only with its first consumer. What remains to decide is whether
  the manifest may grant it to an app.
* **FD35, power on Fiasco.** A row of
  [design-fiasco.md](design-fiasco.md#downsides-against-erxoss-kernel):
  on Fiasco every clock stands and an idle CPU sleeps no deeper than the
  plain wait. Recommendation: accept it as a published downside of 0.2,
  which ships for mains-powered boards whose records state no cost,
  where it changes nothing. The review recommends the same, with a
  configuration Fiasco cannot honour refused and not ignored; a manifest
  with an energy allowance does not build for Fiasco.
* **An energy allowance is a row's quantity, enforced as CPU quota.**
  Recommendation: accept the conversion at the worst-case power, which
  is a wall in every period with no mechanism beyond the quota. The
  review prefers this conversion to any that sizes the quota from
  measured energy, which is not a wall; this design agrees and has no
  other. The row's syntax comes with its first consumer.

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
* Probe F1 and the board pass of the first package: the record
  `measurements/cpufreq-pi4-2026-11-29/` of the history repository
  (`~/erxos-history`) at commit `ae6893f`: `f1-probe.md` with its raw
  logs `f1/`, and `README.md` with `board-pass/`.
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
  for the CPU suspend call's states and their coordination, which
  [design-arch-aarch64.md](design-arch-aarch64.md#idle-states) cites.
  Arm's own specification of that interface was not read.
* OTP 29.1.2 in the tree, `otp/erts/emulator/beam/erl_process.c`, for
  the balancer's active run queues.
* The Linux, Windows, Apple, Android and QNX documentation, as the
  research record read and cites it; none was read again for this
  design.
* No Linux, Android, U-Boot, QEMU, Fuchsia or XNU source was read for
  this design or for the research record. What QEMU's model answers is
  left to probe F2.
