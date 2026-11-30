# CPU frequency: clocks, levels and bounds

The rate a CPU's clock runs at decides how much work a slice of CPU time
does, and on most machines software must ask for it. This document says
which code decides the rate each CPU runs at, how a platform's rates are
described, how the wishes of several parties combine into one rate, what
the platform may still do by itself, where the result is shown
(`/proc/cpufreq`), how an operator limits a clock (`/svc/cpufreq/ctl`),
and how all of it is checked. The first platform whose clock erXos sets
is the Raspberry Pi 4, through the firmware request of
[design-kernel.md](design-kernel.md#firmware-requests) and the rows of
[design-board-sensors.md](design-board-sensors.md#the-construction-the-firmwares-requests-are-rows-of-the-platform-record);
a platform that speaks Arm SCMI or ACPI CPPC fits the same model behind
another driver.

Decisions every reader needs:

* **A CPU clock runs at the highest floor that the lowest cap allows.**
  A CPU clock is one frequency control and the CPUs that always run at
  its rate. A floor asks for at least a level and a cap for at most one;
  each has a holder and ends with it. Floors combine by maximum, caps by
  minimum, and the cap is applied last, so a cap always wins. The rate is
  a function of the bounds held at the moment: nothing is saved when a
  bound arrives and nothing is restored when it goes.
* **With no other bound, a clock stands at its sustained level.** The
  frequency service itself holds one floor at the level the platform can
  sustain, on every clock whose platform does not follow load by itself.
  Nothing in erXos follows load: no measurement shows a saving on a
  mains-powered board, and a follower, when a board needs one, is that
  one floor made to move.
* **An Erlang service decides, the platform delivers, the kernel takes no
  part.** `erx_cpufreq`, in the system domain, owns the bounds and asks
  the platform for a level when a bound changes. The platform keeps the
  last word: it may hold a clock lower for heat or a weak supply, and the
  service reports that and does not fight it. Grants, quotas, slices and
  timers are measured in time from a counter whose rate never follows the
  CPU's clock, so neither kernel's scheduler needs to know the rate.
* **A level is a row.** A platform record lists each CPU clock and its
  levels. On the Raspberry Pi the generator derives one firmware request
  row per level, with the tag `set_clock_rate`, so the frequency service
  chooses a row and never a rate, as every other caller of the firmware
  does.
* **What the platform delivers is read, never assumed.** The level asked
  for, the rate the platform accepted and the rate it reports the CPUs
  running at are three values, each shown with its own status. A machine
  with no clock erXos can set, QEMU `virt` among them, shows no clock.
* **State is read at `/proc/cpufreq`; a limit is written to
  `/svc/cpufreq/ctl`.** There is no `sysctl` and no `powerd`: erXos has
  no writable system values, and no daemon that follows load.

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
documentation only. FreeBSD's, OpenBSD's and SCMI's lines below were read
again for this design.

| System | Who chooses the rate | How several parties combine |
| --- | --- | --- |
| FreeBSD | `powerd(8)`, a daemon that samples CPU load every 250 ms and sets a level through `cpufreq(4)`; it is off by default (`rc.conf:55`), and without it the Pi's driver leaves the clock at the bottom unless the firmware's turbo is on (`bcm2835_cpufreq.c:1151-1171`) | every set carries a priority; a higher one saves the level beneath it on a stack, a later set restores it, and a lower one is refused with `EPERM` (`cpu.h:128-143`; `kern_cpu.c:282-289, 383-402`) |
| OpenBSD | the kernel, every 100 ms, between two levels; on mains power the policy is `high`, the top, and on battery `auto` (`sched_bsd.c:553-554, 580-653`) | one policy variable |
| Linux | a governor per group of CPUs that share a control; `schedutil` computes the rate inside the scheduler, and distributions ship `performance` as the default | floors and ceilings on what the governor sees; a latency request lives as long as its file is held open; where a run queue combines ceilings by maximum, an uncapped task lifts a capped one's cap |
| Windows | the kernel's power engine, from parameter sets chosen by the system's state; or the hardware, when told to choose by itself | each thread's class carries its own limits |
| macOS and iOS | a closed-loop controller beside the scheduler, fed by groups of threads and their deadlines (from a patent, not shipped behaviour) | the highest recommendation among a cluster's active groups; a limiter for temperature and power caps the result |
| Android | the device vendor's code; an app's group of threads reports its target and actual work time each cycle | vendor specific |
| QNX | a user-space manager per chip; one client may own the level | a client's minimum holds "unless high temperature forces otherwise" |
| Arm SCMI, ACPI CPPC | the platform is the final arbiter: an agent owns a domain's level, and others may only ask for limits (SCMI 4.5.1); under CPPC the hardware may choose inside the minimum and maximum it is given | the platform resolves limits; CPPC reports what it could not deliver |

What this design takes from them:

* **Bounds, not settings.** A level that one party sets and another
  overrides needs a stack, priorities and a restore, as FreeBSD's has.
  Floors combined by maximum and caps by minimum need none, and they are
  what SCMI and CPPC take as input.
* **A bound lives as long as its holder.** Linux ties a request to an
  open file; nothing has to remember to withdraw it.
* **The cap is applied last.** Every system lets heat and power win over
  demand. The one recorded failure of that rule, Linux's ceilings
  combined by maximum, is a cap applied before the combination.
* **The platform has the last word, and says so.** Firmware and hardware
  throttle by themselves on the Pi, under CPPC and under SCMI, and each
  reports it. The operating system supplies bounds and reads what it
  got.
* **Performance when in doubt.** OpenBSD holds the top on mains power;
  Linux distributions ship `performance`; the survey's one paper on the
  question found that lowering the clock raised energy use on the newest
  hardware it measured (Le Sueur and Heiser, read in abstract only).
  FreeBSD's default, the Pi at its lowest rate until `powerd` is
  enabled, is the behaviour this design exists to remove.
* **One owner.** QNX and SCMI each name one party that owns a clock's
  level. Here it is the frequency service.

Deadline feedback from groups of threads, as Apple's and Android's
controllers use, is the best input a load follower can have. It is an
input to a follower, and erXos builds no follower
([Where demand comes from](#where-demand-comes-from)).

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
* **Surfaces.** What the system observes is an inspection path shown at
  `/proc`; what someone commands is a `ctl` file of a tree at
  `/svc/NAME`; there is no `sysctl`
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
  clock rate. On Fiasco a CPU's record reports no idle time either
  ([design-fiasco.md](design-fiasco.md#reporting-kernel-objects)).

## Requirements

Each names the consumer that needs it.

1. **Full speed without a setting on the boot medium.** On a platform
   whose CPU clock software must set, the CPUs run at the rate the
   platform sustains, from boot until something asks otherwise. The
   consumer is every CPU-bound workload: the Pi 4's factor of 2.5.
2. **One model for every platform.** The description of clocks and
   levels, the rule that combines bounds and the surfaces are the same
   for a firmware interface, SCMI and CPPC, so a port adds a driver and
   record rows. The consumers are the Pi 5 and the ports after it.
3. **Several parties, none aware of the others.** More than one party
   can bound a clock at once, and a party's end removes its bound. The
   consumers are the operator's limit and the service's own floor, and
   later a thermal cap or a runtime's floor.
4. **An upper bound wins over any demand.** The consumer is whoever caps
   a clock to protect something: a supply, an enclosure, a battery.
5. **The platform's own limits are respected and shown.** The consumer
   is the operator who asks why a board is slow.
6. **Never fabricate.** A rate the platform did not report is not shown,
   and a machine with no control shows none.
7. **PL2 and the closed sets hold.** No caller chooses what the firmware
   is asked, and no row can ask for an overclock or a voltage.
8. **Only root limits a clock, and nothing raises one.** No domain, app
   or session can make the machine run faster or hotter than the
   service's own floor does.
9. **Benchmarks keep one known clock** for every system compared.
10. **A failing platform interface costs a paced retry**, shows as a
    status, and stops no other service.

Non-goals, each for want of a consumer: following load; a thermal policy
in erXos, since the firmware throttles by itself
([design-board-sensors.md](design-board-sensors.md#requirements));
clocks of devices, which their drivers' designs own; voltages and
overclocking; idle states deeper than a CPU waiting for an interrupt;
energy accounting; a limit that outlives a boot; hints from apps.

## The construction: floors, caps and one standing floor

Four terms carry the design.

* A **CPU clock** is one frequency control and the set of CPUs that
  always run at its rate. Arm SCMI calls it a performance domain, "a set
  of devices that always have to run at the same performance level"
  (SCMI 4.5), and ACPI a dependency domain; erXos keeps "domain" for its
  unit of isolation.
* A **level** is one rate a clock can be asked for. A clock's levels are
  a short ascending list. Three have names: the **lowest**, the
  **highest**, and the **sustained** level, the highest the platform can
  hold on every clock at once under normal conditions, as SCMI defines
  it (SCMI 4.5.1, table 12).
* A **bound** is a floor or a cap on one clock: a **floor** asks for at
  least a level, a **cap** for at most one. Every bound has a **holder**
  and ends when the holder does.
* The **standing floor** is the one bound the frequency service holds
  for itself: a floor at the sustained level, on every clock whose
  platform does not follow load by itself.

The rule is one pure function of a clock's levels and the bounds held on
it, `erx_cpufreq_core:range/2`:

```
high = the lowest level any cap names, or the highest level if no cap is held
low  = the lower of high and the highest level any floor names,
       or of high and the lowest level if no floor is held
```

The service hands the pair to the clock's driver. A platform that
follows no load runs the clock at `low`, which is the highest floor that
the lowest cap allows. A platform that follows load by itself is given
both ends and chooses between them. The standing floor makes `low` the
sustained level whenever nothing else is held.

Each requirement then follows:

* **Full speed without a setting** is the standing floor. On the Pi 4 it
  asks the firmware for 1500 MHz once at boot, which is also what ends
  the firmware's first-minute turbo without dropping the clock.
* **One model.** A firmware's rates, SCMI's levels and CPPC's marks are
  all ascending lists with a lowest, a sustained and a highest member,
  and SCMI's limits and CPPC's minimum and maximum are `low` and `high`
  ([Other platforms](#other-platforms)).
* **Parties that do not know each other.** A holder states its own
  bound. The maximum of floors and the minimum of caps do not depend on
  order, so no holder saves, restores or learns another's bound.
* **A cap wins** because `low` is computed after `high` and never
  exceeds it. A floor above a cap is not an error; it has no effect
  while the cap is held and takes effect when the cap goes.
* **Nothing to restore.** When a bound ends, the rule runs over the
  bounds that remain. FreeBSD's stack of saved levels, its priorities
  and its `EPERM` have no counterpart.
* **No modes.** FreeBSD's `powerd` modes are bounds: `maximum` is the
  standing floor, `minimum` is a cap at the lowest level, and `adaptive`
  is the standing floor made to follow the load. No enumeration of modes
  exists to extend.
* **The platform's limits** are outside the rule on purpose. What the
  platform delivers is read back and compared, and a difference the
  platform explains is shown, not corrected
  ([What the platform delivers](#what-the-platform-delivers)).
* **PL2 and the closed sets** hold because a level is a row the build
  derived ([CPU clocks and levels](#cpu-clocks-and-levels)).
* **Only root limits, nothing raises.** The one way to add a bound from
  outside the service is the `ctl` file of a tree only root's sessions
  are granted, and its one command adds a cap
  ([The control tree](#the-control-tree)).

## CPU clocks and levels

**The platform record** lists a platform's CPU clocks under `cpu_clocks`.
The Raspberry Pi 4's, in `config/platforms/raspi4b.json`:

```json
"cpu_clocks": [
  {
    "name": "arm",
    "firmware_clock": "arm",
    "levels": [600000000, 1500000000],
    "sustained": 1500000000
  }
]
```

`name` is the clock's name on every surface, here the firmware's own.
`firmware_clock` names the control, a member of the closed set
`fw_cpu_clock`. `levels` are rates in hertz. `sustained` is one of them.
A clock that covers only some CPUs adds `cpus`, a mask; without it the
clock covers the platform's `cpuset`. QEMU `virt`'s record has no
`cpu_clocks`.

The Pi 4's two levels are the firmware's documented bottom and top for
the board, the two FreeBSD's driver offers. A rate between them has no
consumer; a record gains a level when one does.

The record's `arm_clock_hz` goes. The clock a bench set's `config.txt`
holds is the sustained level of the clock whose control is the
firmware's `arm`
([design-bench.md](design-bench.md#the-boards-arm-clock)), so the board's
rate is stated once.

**What the generator checks**, each for the failure it prevents:

| Refused | The failure |
| --- | --- |
| a level list that is empty, not ascending or has a rate twice | "lowest" and "highest" would not be the list's ends, and the rule orders levels by position |
| a `sustained` that is not one of the levels | the standing floor would name no row |
| a CPU outside the platform's `cpuset`, or in two clocks | two levels in force for one CPU |
| a `firmware_clock` outside `fw_cpu_clock` | a row could set a clock that devices divide |
| for a firmware clock, a level that is not a whole number of megahertz or does not fit 32 bits | `config.txt` takes megahertz and the request's rate is one word |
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
firmware clock, named after the clock and the level's megahertz,
`arm_600` and `arm_1500`, with the tag `set_clock_rate` and the words the
clock's id, the level's rate and 0. It writes them after the machine's
reading rows, each clock's in level order. This is how a power line's two
rows are derived from the line's declaration
([design-bluetooth.md](design-bluetooth.md#the-power-line)): the record
names a member of a closed set, and the words that reach the firmware
come from the ABI's declaration and the record's checked list.

**The manifest** carries two tables beside the firmware requests
([design-abi.md](design-abi.md#devices-and-partition-windows)):
`cpu_clocks`, each row a name, a CPU mask, the control, the index of its
first level, its level count, the position of its sustained level and
the index of its first row among the machine's rows; and `cpu_levels`,
each row a rate in hertz. `abi/formats/cpufreq.txt` holds their bounds,
`cpu_clocks_max` and `cpu_levels_max`, and the service's two constants
below. The domain library's boot view reads the tables as it reads the
placed devices, and `erx_devices:cpu_clocks/0` returns them.

**What a level does not carry.** SCMI and FreeBSD give each level a power
cost and a transition latency, and Linux a relative capacity. No erXos
code reads any of them: the rule orders levels by position alone. A
record states one when a reader exists, the first being the capacity
rule on a machine with two clocks ([The scheduler](#the-scheduler)).

## Bounds

A bound is a kind, `floor` or `cap`, a clock, a level and a holder. The
service keeps each clock's bounds as a list in its own state; nothing
else holds a copy.

Three kinds of holder exist:

| Holder | Bound | Lives until |
| --- | --- | --- |
| `standing`, the service itself | a floor at the sustained level, on a clock whose driver says the platform follows no load | the service ends |
| `operator`, the service on root's behalf | the cap of the last `limit` command | `limit CLOCK none`, or the service's end |
| a process of the system domain | the floor or cap it asked for with `erx_cpufreq:hold/3` | `erx_cpufreq:release/1`, or the process's end, which the service's monitor reports |

The third kind has no caller. It is the shape every further party
takes, a thermal cap or a runtime's floor, and it is built with the
first one ([Order of work](#order-of-work)). A bound from another domain
is the same thing one step out: an open file of the control tree whose
close, or whose opener's end, ends the bound, as a Bluetooth pairing
window is an open file
([design-bluetooth.md](design-bluetooth.md#the-pairing-window)). It too
waits for its first consumer.

A level in a bound is a position in the clock's list. A party that
thinks in megahertz, the operator, is given the highest level not above
its figure for a cap, so a cap of 1000 MHz on the Pi 4 is a cap at
600 MHz and never one at 1500.

Whenever a clock's bounds change, the service runs the rule and, if the
pair changed, sets the clock.

## Setting a level

**The driver seam.** The service reaches a platform's control through a
driver module, a behaviour of two calls:

* `set(Clock, Low, High)` starts a set and returns at once; its result
  reaches the service as a message, `{ok, Hertz}` with the rate the
  platform says it set, `unsupported`, or `{error, Reason}`.
* `read(Clock)` returns the platform's latest reading of the clock at
  once, without asking the platform: the rate the CPUs run at, whether
  the platform reports that it limits the clock, and when the reading
  was taken, each a value or a status.

A driver also says whether its platform follows load by itself. The
manifest's control names the driver. The seam is where a port's code
goes, and it is what the service's tests stand a model in for.

**The Raspberry Pi's driver**, `erx_cpufreq_vc`, sets the row of level
`Low`; the firmware follows no load between two ends, so `High` is not
sent. It asks the device service with `erx_devices:cpu_clock(Clock,
Level)`, and the device service's firmware worker makes the request
through `erx_domain_lib:firmware(machine, {cpu_clock, Clock, Level})`
([design-system.md](design-system.md#devices), "Firmware requests"). The
library resolves the clock and the level to a row of the manifest's
tables, refuses a clock or a level the tables lack with `einval`, and
returns the row's answer, at most the tag's 8 bytes. On erXos's kernel
the same row is a machine row of `erx_firmware_request`; nothing is
added to the call.

**The answer** is decoded by `erx_cpufreq_core:accepted/2`, a pure
function of the clock's firmware id and the reply:

| Reply | `accepted` |
| --- | --- |
| `{ok, <<Id:32/little, Hz:32/little>>}`, `Id` the clock's firmware id, `Hz` above 0 | `{ok, Hz}` |
| the same with `Hz` 0: the firmware has no such clock (wiki 391) | `unsupported` |
| an answer of other than 8 bytes, or whose `Id` is not the clock's | `{error, malformed}` |
| `{error, enotsup}`: the firmware ignored the tag | `unsupported` |
| `{error, eproto}` | `{error, malformed}` |
| `{error, etimedout}` | `{timeout, 1000}` |
| `{error, ebusy}` | `{error, busy}` |
| `{error, failed}`: the device service ended | `{error, failed}` |
| no answer within `erx_firmware_worker:deadline/0` | `{timeout, 5000}` |

An accepted rate that is not the level's is the firmware clamping, which
its interface allows. It is shown as accepted, logged once, and not
asked for again: the platform has said what it gives.

**One set at a time.** `erx_cpufreq_core:step/3` is the state machine of
one clock: it takes an event and the time and returns the next state and
at most one set to send. Its rules:

* A clock has at most one set in flight. The state that waits for an
  answer holds its deadline, `erx_firmware_worker:deadline/0`, and
  `next_deadline/1` reports it.
* A pair that changes while a set is in flight is remembered; when the
  answer arrives and the pair asked for is no longer the pair wanted,
  the service sets again. The latest pair wins, and no queue forms.
* An answer past the deadline belongs to a retired attempt and is
  dropped by its reference.
* `unsupported` is a verdict for the life of the service: nothing more
  is sent for that clock.
* Any other failure is tried again at the next check, never sooner
  ([What the platform delivers](#what-the-platform-delivers)).

**At start.** The service's `init/1` reads the clocks and returns; it
sends nothing. The first sets go out from the first message it handles,
so no answer of a platform can fail or delay its start
([design-recovery.md](design-recovery.md#restarts-are-paced)). The
service depends on no configured domain, so it runs wherever the system
domain's services do, the rescue configuration included, where a board
left at its lowest level would be as slow as on any other boot. Where
the runtime has no sensor driver, it holds the level on the sets'
answers alone.

**Log lines** go through `logger` to the system log. Each is fixed text
around numbers the service computed, so nothing the firmware wrote is
printed.

| Event | Level | Line |
| --- | --- | --- |
| a set accepted for a pair that differs from the last accepted one | notice | `erx_cpufreq: arm: 1500 MHz` |
| an accepted rate that is not the level's | warning | `erx_cpufreq: arm: asked for 1500 MHz, the platform set 1200 MHz` |
| the verdict | warning | `erx_cpufreq: arm: the platform does not set this clock` |
| the first failure of a run of failed sets | error | `erx_cpufreq: arm: set failed (timeout); trying again every 5 s` |
| the first success after failures | notice | `erx_cpufreq: arm: 1500 MHz after 3 failed sets` |
| a setting the platform lost | warning | `erx_cpufreq: arm: running at 600 MHz, not the 1500 MHz set; setting it again` |

## What the platform delivers

Every `cpufreq_check_ms`, 5 s, the sensors' own period, the service
takes each clock's reading from its driver and runs
`erx_cpufreq_core:step/3` with it. On the Pi the reading is the sensor
driver's snapshot, read locally: `arm_clock`, the measured rate of the
firmware clock the member of `fw_cpu_clock` names, and the throttle
flags, of which `under_voltage`, `arm_capped`, `throttled` or
`soft_temp_limit` set means the firmware limits the clock. The generator
finds the reading for a clock by its tag and id; no declaration pairs
them by hand. A check sends no firmware request unless it decides to
set.

The check decides by the first row that applies:

| The clock's state at a check | Decision |
| --- | --- |
| the verdict is `unsupported` | nothing |
| a set is in flight | nothing |
| the last set failed | send the pair again |
| the reading has no rate, or its poll began before the last set was answered | nothing |
| the reading's rate is within `cpufreq_tolerance`, 2 percent, of the accepted rate | `limited` is false |
| it is not, and the platform reports that it limits the clock | `limited` is true; nothing is sent |
| it is not, and the platform reports no limit | the platform lost the setting: send the pair again |

So the service distinguishes three things a slower clock can mean. The
platform said so in its answer: shown, and left. The platform holds the
clock for heat or supply: shown as `limited`, and left, since a set
would be refused or would work against the board's own protection. The
platform dropped the setting without saying: set again, once a check.
When a limit ends, the firmware either returns to the rate it accepted
or the table's last row sends it there.

The tolerance is the one the benchmarks use for the same comparison
([design-bench.md](design-bench.md#the-boards-arm-clock)).

A platform with no reading of a clock, the Pi 4 in a runtime without
the sensor driver among them, answers `unsupported` for the rate: the
check then acts on failed sets alone, and the record shows what was
accepted and no delivered rate.

**Recovery** follows [design-recovery.md](design-recovery.md#the-ladder).
The service talks to one peer, the platform's control, with one
operation, a set. A set is safe to repeat: it names the pair wanted, and
the latest wins, as a display frame does
([design-recovery.md](design-recovery.md#retry)). No rung below a restart
applies, since erXos can neither cancel a request the firmware holds nor
reset the firmware, and the mailbox's state is the kernel's. What
remains is the ladder's paced top: one attempt per check for as long as
sets fail, and no attempt limit. A mailbox that timed out answers every
later request of the boot at once
([design-kernel.md](design-kernel.md#firmware-requests)), so those
attempts cost a call each and touch nothing. The one final verdict is a
platform that says it does not set the clock.

## The inspection record

The inspection schema gains the kind `cpu_clock` at the paths `[cpufreq,
Clock]`, listed at `[cpufreq]`, `visible any`, reported by `service`,
shown as `/proc/cpufreq/CLOCK/status`
([design-live.md](design-live.md#the-proc-tree)) and by
`erx:i([cpufreq, Clock])`, the host tool and the web client like any
path. `Clock` is the clock's name.

Every session reads the record, as every session reads a CPU's idle
time, for two reasons. A program can measure the rate of the CPU it runs
on by timing itself against the monotonic clock, so the record tells a
session nothing it could not learn. And in a release build no session
has machine-wide scope, root's included
([design-live.md](design-live.md#inspection), "Scopes"), so a record
kept to that scope could not be read by the session that limits the
clock.

| Attribute | Type | What it says |
| --- | --- | --- |
| `cpus` | `cpu_mask` | the CPUs that run at this clock's rate |
| `levels` | list of rates, unit `Hz`, ascending | the levels the record lists |
| `sustained` | rate | the sustained level |
| `floor` | rate | the highest floor held, the lowest level when none is |
| `cap` | rate | the lowest cap held, the highest level when none is |
| `level` | rate | the level asked of the platform: the lower of `floor` and `cap` |
| `accepted` | rate | the rate the platform's last answer said it set |
| `frequency` | rate | the rate the platform last reported the CPUs running at |
| `limited` | boolean | whether the platform reports that it holds the clock down |
| `sets` | count | sets sent since the service started |
| `set_duration` | `duration` | how long the last answered set took |

`floor`, `cap` and `level` are the service's own decisions and are
always values. `accepted`, `frequency`, `limited` and `set_duration` are
what the platform said, and each is a value or a status: `unknown`
before the first answer or reading, `unsupported` where the platform
gives none, `{timeout, Ms}` and `{error, _}` as the decoding table
gives them. They render as `[unknown]`, `[unsupported]`, `[timeout
1000]` and `[error]`, as every `/proc` value does.

`Hz` is a unit of the schema, shared with `/proc/sensors`. The collector
`erx_cpufreq_records` turns the service's state into the record, checked
by `erx_schema:validate_record/1`. A runtime with no frequency service
answers the paths `{error, unsupported}`, and a service that does not
answer `{error, failed}`.

On a machine with no CPU clock, `[cpufreq]` lists nothing and
`/proc/cpufreq` is an empty directory. That is the true report: the
machine has no clock erXos sets. No attribute of a CPU's own record
repeats the rate; a reader finds a CPU's clock by `cpus`.

The record has no residency counters and no history. SCMI offers them,
and nothing in erXos reads them.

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
| `limit CLOCK MHZ` | the operator's cap on `CLOCK` becomes the highest level not above `MHZ` megahertz, replacing an earlier one |
| `limit CLOCK none` | the operator's cap on `CLOCK` ends |

`MHZ` is a decimal number from 1 to 4294967295. The write succeeds when
the bound is recorded. It does not wait for the platform: what the
platform then accepted and delivers is state, read at
`/proc/cpufreq/CLOCK/status`. So `service cpufreq limit arm 600` caps the
Pi 4 at 600 MHz, `service cpufreq limit arm none` returns it to 1500, and
`reboot` forgets a limit.

The grammar is `erx_cpufreq_ctl:parse/1`, a pure function with a fuzz
target, since the line is untrusted input to the service.

There is no `status` file. A clock's state is state the system observes,
which belongs at `/proc`, and a second copy in the tree would be one
fact with two sources.

### What a FreeBSD user finds

| On FreeBSD | On erXos | The difference |
| --- | --- | --- |
| `sysctl dev.cpu.0.freq` | `cat /proc/cpufreq/arm/status`, `frequency` | hertz, with a status when the platform reports none; one record per clock, not per CPU |
| `sysctl dev.cpu.0.freq_levels` | `levels` in the same record | rates only; no power figure, which no record states |
| `sysctl dev.cpu.0.freq=600` | `service cpufreq limit arm 600` | a cap, not a setting: it cannot raise the clock, and it lasts until `none` or reboot. FreeBSD sets the nearest level (`kern_cpu.c:977-987`) and another setter may override it |
| `powerd`, `powerd_enable`, `-a maximum` | nothing to run: the standing floor is what `maximum` gives | no daemon follows load |
| `powerd -M 600` | `service cpufreq limit arm 600` | the same meaning |
| `hw.cpufreq.arm_freq`, `voltage_core`, `dev.cpu.0.temperature` on a Pi | `/proc/sensors/status` | read from one poll |

erXos has no `sysctl` command, so none of FreeBSD's names is typed. The
`sysctl(3)` reader for ported programs
([design-live.md](design-live.md#system-values-one-tree-many-views))
gains `dev.cpu.N.freq` when a ported program asks for it. The name
`powerd` is kept free for a follower that takes FreeBSD's modes and
flags; nothing that does less takes the name.

## The scheduler

CPU time has one authority, the kernel, and this design leaves it so.
The frequency service grants no time and changes no grant.

* **Quotas and slices are times.** A group's quota per period, a slice
  and every deadline are measured on the architecture's counter, whose
  rate does not follow the CPU's clock. A lower clock makes a slice do
  less work; it does not change who runs, for how long or when.
* **One clock scales every group alike.** On a machine whose CPUs share
  one clock, as the Pi 4's do, a level changes every group's throughput
  by the same factor. No share between groups moves, so the
  resource policy has nothing to learn from a level or from a limit.
* **Capacity is where two clocks would show.** The policy advises each
  group how many CPUs to expect, placing runs so that the shares on a
  CPU "sum to at most what that CPU can give"
  ([design-scheduler.md](design-scheduler.md#status-words-and-capacity)),
  and its rule takes that as one CPU
  ([design-system.md](design-system.md#resource-policy)). On a machine
  whose CPUs do not share one clock, a CPU held at a lower level gives
  less than another, and `erx_policy:capacity/1` would weigh each CPU by
  its clock's level in force over the machine's fastest. That needs a
  relative performance per level in the record and a message from the
  frequency service to the policy when a level changes. No such machine
  is a target, so neither exists.
* **No rate is chosen per slice.** A scheduler that picks a rate at
  every dispatch needs a control it can write in the dispatch path. The
  Pi's is a firmware request that a thread waits for, bounded at 1 s,
  which FreeBSD's driver gives a millisecond to settle and whose own
  duration is unmeasured; and on Fiasco the scheduler is priorities,
  with no quota or load to compute a rate from
  ([design-fiasco.md](design-fiasco.md#bands)). The decision is taken on
  the scale of seconds, by the service, where capacity is already
  decided.

## Where demand comes from

Under the standing floor the clock is already at the highest rate the
platform sustains, so no party has a reason to ask for more, and no hint
is collected.

Three kinds of demand may come later, and each is a bound:

* **Above the sustained level.** A platform with levels above its
  sustained one, a boost that heat or power ends after a while, gives a
  floor something to ask for. Its holder would be the party that knows
  the need: the resource policy for the urgent band, a runtime for a
  deadline it is missing. None is built, since no supported board has
  such a level.
* **Below it, to save power.** A follower is the standing floor made to
  move: the service's one floor would follow the load between the lowest
  level and the sustained one, where it stands still. Demands and caps
  combine with it as they do with the standing floor, so nothing else
  changes. A follower needs per-CPU busy time, which Fiasco's backend
  does not report, and on the Pi every burst of work would run its first
  sampling period at the lowest level, 2.5 times slower. It is built
  when a measurement of a board's idle power and temperature at each
  level shows what it saves ([Performance](#performance)), or for the
  first battery-powered board.
* **From an app.** An app's declared need, or a session's, is a floor
  held through an open file of the control tree, within what its grant
  allows. It needs a level worth asking for, as the first kind does.

Whatever the source, what a holder can ask for is bounded by the levels
of the record, and a cap still wins.

## Benchmarks

A bench set's `config.txt` keeps `arm_freq` and `force_turbo=1`
([design-bench.md](design-bench.md#the-boards-arm-clock)). The lines
hold the clock in the firmware for every system compared on the board,
erXos, L4Re and Linux, so no system's own frequency code is part of what
a benchmark measures, and erXos's result does not rest on its frequency
service. That service asks for the same rate there, the record's
sustained level, which is the rate the lines name.

A normal card has neither line, and the service is what holds the clock.
An operator's limit does not outlive a boot, so a bench boot starts with
none. The benchmarks' own check of the clock stays: the cycle counter's
probe within 2 percent of the measured rate.

## Other platforms

* **QEMU `virt`** has no control erXos could set. Its record lists no
  clock, `/proc/cpufreq` is empty, and `limit` answers `enxio`.
* **QEMU's `raspi4b` model.** What it answers to `set_clock_rate` is
  unknown until probe F2 runs. Whatever it answers is shown as it is:
  an ignored tag reads `[unsupported]`.
* **The Raspberry Pi 5** has the same firmware interface. Its record
  gains the clock `arm` with levels 1500 MHz and 2400 MHz
  (`overclocking.adoc:113-127, 199-211`) when its port checks the tag on
  its firmware, and nothing else changes.
* **Arm SCMI.** A clock is a performance domain. Its levels are what
  `PERFORMANCE_DESCRIBE_LEVELS` returns, in ascending order, each with a
  power cost and a worst-case latency; its sustained level is the
  domain's `sustained_perf_level`, and a level's rate is its value times
  `sustained_freq` over that (SCMI 4.5.3.4, 4.5.3.5). The driver's `set`
  is `PERFORMANCE_LIMITS_SET` with `low` and `high`, and
  `PERFORMANCE_LEVEL_SET` with `low` where erXos owns the domain's level
  (SCMI 4.5.3.6, 4.5.3.8); its reading is `PERFORMANCE_LEVEL_GET` or the
  platform's notifications. Levels then come from the platform at boot
  and not from the record; the record names the clocks and their CPUs.
* **ACPI CPPC, and x86 hardware-managed states.** A clock is a
  dependency domain. Its levels are the capability marks, Lowest, Lowest
  Nonlinear, Nominal, which is the sustained level, and Highest. `low`
  and `high` are the Minimum and Maximum controls. Where the hardware
  selects by itself, the driver says the platform follows load and the
  service holds no standing floor, so the hardware ranges from Lowest to
  Highest unless a bound narrows it. The delivered counters give
  `frequency`, and the Performance Limited register and a Guaranteed
  level below Nominal give `limited`.

How an SCMI or CPPC driver reaches its platform, a kernel call or a
device's registers, is its port's design. The rule, the bounds, the
record and the surfaces do not change.

## Concurrency and failure

* **One process owns the bounds.** `erx_cpufreq` is a `gen_server` in the
  system domain, a permanent child of `erx_domain_sup` started after the
  device service. Every bound, every decision and every set of a clock
  passes through it, in the order its messages arrive.
* **One request at a time at the firmware.** The device service's
  firmware worker sends one request at a time
  ([design-board-sensors.md](design-board-sensors.md#concurrency-and-failure)).
  The frequency service is one more caller inside the system domain,
  behind no facet, and holds at most one request per clock there. On the
  Pi a set waits behind at most one request of each other caller, a
  reading, a power step and the VL805's notification, each at most 1 s,
  which is inside the worker's 5 s deadline.
* **A set and a poll.** A reading whose poll began before a set's answer
  may show the old rate. The check ignores it and waits for the next
  poll, so a level change never causes a second set by itself.
* **A mailbox that stops answering.** The first request to meet it waits
  1 s; every later request of the boot answers `etimedout` at once. The
  clock stays at the rate it had, `accepted` reads `[timeout 1000]`, the
  log has one error line, and the check goes on asking at no cost.
* **A firmware that ignores the tag, or has no such clock.** The verdict
  is `unsupported`, logged once. The clock runs as the firmware leaves
  it, and `limit` is refused with `enotsup`.
* **A firmware that throttles.** `limited` reads true, the sensors'
  warnings reach the console
  ([design-board-sensors.md](design-board-sensors.md#the-sensor-driver)),
  and nothing is sent until the limit ends.
* **The device service's restart** fails the set in flight with
  `{error, failed}`; the next check sends it to the new one.
* **The sensor driver's crash** makes the reading `unknown` until its
  first poll ends; the check waits.
* **The frequency service's crash.** Its supervisor restarts it under
  the rule of every system service
  ([design-system.md](design-system.md#system-services)). The clock
  stays at the last level asked. The restarted service holds the
  standing floor again and sets it, so an operator's limit is gone,
  which the record's `cap` shows and the supervisor's report logs. The
  firmware's own protection does not depend on the limit. A service that
  cannot stay up ends its supervisor, as any system service does; no
  platform can cause that, since every answer of one is a value to the
  core and no step of the start waits on one.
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
| | `einval` | not a line of the grammar; an `MHZ` below the clock's lowest level, which no level satisfies |
| | `enxio` | no clock of that name, every name on a machine with none |
| | `enotsup` | the platform does not set this clock |
| | `eio` | the service ended before it answered |
| an open of `/svc/cpufreq/ctl` for reading | `eacces` | the file is write-only |
| `[cpufreq]`, `[cpufreq, Clock]` | `{error, unsupported}` | no frequency service in this runtime |
| | `{error, failed}` | a frequency service that does not answer |
| `/proc/cpufreq/CLOCK/status` | `enoent` | outside the reader's inspect scope, or no such clock |

`enxio` is the file protocol's errno for a device that is not there
([design-files.md](design-files.md#errors)), which is what a missing
clock is; `enoent` from a `ctl` write would read as a tree with no `ctl`
([design-app-trees.md](design-app-trees.md#what-the-commands-show)).

## Security

**What the firmware can be asked.** The closed set of tags gains one
that changes the machine. Its reach is bounded three ways. The clock is
a member of `fw_cpu_clock`, which holds the ARM clock alone, so no row
moves a clock a device divides. The rate is a level of the record the
build checked, and the caller chooses only a row. And the firmware
clamps a rate to the range its configuration allows, whose top is
`arm_freq`: the card writer writes that line only on a bench set, at the
record's own sustained level, and never writes `over_voltage`, so no row
overclocks the board or sets the warranty bit. No tag that sets a
voltage, reads the board's key, or reaches the VideoCore's memory or
code joins the set.

**Who may lower a clock.** A session that holds the `cpufreq` grant,
which the manifest gives to root's sessions alone. A cap can slow the
machine to its lowest level, on the Pi 4 the rate the board runs at when
nothing sets its clock, and cannot stop it. The right is the grant, as
for the `machine` tree, whose holder can already end the machine.

**Who may raise one.** Nobody outside the service. The standing floor is
the service's own, no command adds a floor, and no domain or app can
hold a bound. So what an app can make the system spend is unchanged: its
CPU time, at the rate the service holds for everyone. On Fiasco that
time is bounded by a band and a thread limit and not by a quota (FD15,
[design-fiasco.md](design-fiasco.md#downsides-against-erxoss-kernel)),
which this design neither widens nor narrows.

**What the record shows.** `/proc/cpufreq` is `visible any`. It names no
domain, process or user. Its rates are what any program can measure by
timing itself, and `limited` says that the board is hot or its supply
weak, which a program sees the same way, as a rate that fell. Heat is a
channel between domains, since one domain's load can slow another's
CPU; the record does not make it, and a CPU's idle time, already shown
to every session, says more and sooner.

**Input.** The firmware's answer is device-written memory: the kernel
copies at most the tag's 8-byte window from fixed offsets, and the
decoder is a pure function with a fuzz target that returns a rate or a
status for any bytes. The `ctl` line is a session's input: one bounded
line through a fuzzed grammar. Log lines hold only numbers the service
computed.

**The firmware** itself is the board's closed binary and inside the
trusted base ([design.md](design.md#residual-risks)); nothing here
defends against it.

## On Fiasco

Nothing in this design is in a kernel. The service, its core, the driver
and the tree are Erlang in the system domain, the same code on either
kernel. The one path to the hardware is the firmware request, which on
Fiasco the root backend makes in user mode with the mailbox mapped into
the root task (FD29,
[design-fiasco.md](design-fiasco.md#the-firmware-request)), and on
erXos's kernel is `erx_firmware_request`. The domain library gains a
third firmware entry beside the bridge's and the power line's, which
resolves a clock and a level to a row of the view and returns the row's
answer; the build check that only the library's firmware entries call
the backend covers it as it stands.

Fiasco lacks nothing this design needs, so no downside row is added. It
does not report a CPU's idle time, which matters only to a follower, and
is recorded where the follower is.

## Verification

Each passing case is paired with a seeded fault that makes it fail.

**Host tests of the generator and the record:**

| Case | Seeded fault |
| --- | --- |
| the Pi 4's record yields, after its reading rows, the machine rows `arm_600` and `arm_1500`, each `set_clock_rate` with words 3, the rate and 0, and one `cpu_clocks` row of CPUs 0 to 3, two levels, the second sustained | the levels written in the record's order without the ascending check: a record that lists 1500 before 600 builds, and level 0 is the top |
| each refusal of [the table above](#cpu-clocks-and-levels), one record each | the record reader passing a `set_clock_rate` row through as a device row's: a row with clock id 4 builds |
| QEMU `virt`'s record yields no clock and no level row | a default clock written for a record with none |
| a bench set's `arm_freq` is the `arm` clock's sustained level in megahertz | the clock taken from the highest level, against a test record whose sustained level is lower |

**Host tests of the mailbox core**, extending those of
[design-board-sensors.md](design-board-sensors.md#verification):

| Case | Seeded fault |
| --- | --- |
| a level row's buffer is the declared layout word for word: a 12-byte value buffer holding the id, the rate and 0 | the value buffer sized by the window's 8 bytes: the third word is cut off |
| an 8-byte answer returns `n` = 8 and the two words | the least answer taken from the request's 12 bytes: the answer is `ERX_EPROTO` |

**Host tests of the pure core:**

| Case | Seeded fault |
| --- | --- |
| `range/2`, exhaustively over every clock of up to four levels and every set of up to three bounds: `low` never exceeds `high`; `high` is the lowest cap; `low` is the highest floor unless `high` is lower; adding a cap raises neither end; adding a floor lowers neither end and never moves `high`; removing a bound gives the result of the set without it | floors applied after caps, under which a floor above a cap lifts the clock past it; the lowest floor taken for the highest |
| `step/3`, exhaustively over every sequence of up to eight events of its closed set on a clock of two levels: never two sets in flight; no set after `unsupported`; at most one set per check while sets fail; once idle after a success, the pair accepted is the pair wanted; an answer of a retired attempt changes nothing | the in-flight guard dropped; the retry sent at the failure, not at the check; the pair that changed in flight forgotten; the deadline removed, under which one unanswered set blocks every later one |
| each row of the answer's decoding table, one reply each | the id echo dropped: an answer for another clock reads as a rate; a rate of 0 read as `{ok, 0}` |
| each row of the check's table, one state each | the limit test dropped: a throttled reading causes a set at every check; the test of when the poll began dropped: a reading taken before the set causes a second set |
| `erx_cpufreq_ctl:parse/1`, each line of the grammar and each refusal; on levels 600 and 1500, `limit arm 1400` caps at 600 | the nearest level chosen: the cap is 1500 |

**Fuzz targets**, landing with the code: `erx_cpufreq_core:accepted/2`
over arbitrary replies, which returns a rate of the record's type or a
status and never crashes (seeded fault: an answer longer than 8 bytes
matched by its first 8); and `erx_cpufreq_ctl:parse/1` over arbitrary
lines (seeded fault: `MHZ` read without its bound, which yields a number
past 32 bits that the type refuses).

**The service, in hosted mode**, against a model driver that records
every set and can accept, clamp, refuse, fail, or never answer, as
[design-recovery.md](design-recovery.md#fault-injection-and-tests)
requires of every stack's stand-in:

| Case | Seeded fault |
| --- | --- |
| after its start returns, each clock gets exactly one set, of its sustained level | no standing floor: the set names the lowest level |
| `limit arm 600` causes one set of the lowest level and `limit arm none` one of the sustained | `none` leaving the cap in place |
| a model that never answers: at the deadline `accepted` reads `[timeout 5000]`, and the next check sends again | the deadline removed: no second set is seen |
| a model that fails three sets and accepts the fourth: the sets are one check apart, and the log has one failure line and one recovery line | the retry sent on the failure: four sets inside one period |
| a model that answers `unsupported`: no further set, and `limit` answers `enotsup` | the verdict not kept: a set at every check |
| a reading that drops to the lowest rate with no limit reported causes one set per check until it returns; with a limit reported, none, and `sets` does not grow | the driver's report of a limit not passed to the core: `sets` grows under the limit |
| the collector renders `unknown`, `unsupported`, `{timeout, 1000}` and `{error, _}` for each of the platform's four attributes | a status rendered as 0 |

**The firmware worker**, in the hosted test of
[design-board-sensors.md](design-board-sensors.md#verification) with the
library call that takes its full second: a set of a clock running beside
a sensor poll, a power cycle and the bridge's notification never
overlaps another call. Seeded fault: the driver calling
`erx_domain_lib:firmware/2` itself.

**The QEMU `virt` suite** (HVF): the shell cell finds `/proc/cpufreq`
empty, and a `limit` written to `/svc/cpufreq/ctl` fails with `enxio`.
Seeded fault: a service that lists a clock of its own when the manifest
has none.

**Probe F2, QEMU's model**, before the `raspi4b` check is written: one
run of the `raspi4b` suite's shell cell that records
`/proc/cpufreq/arm/status`. The check is then written from the record:
`accepted` reads the rate if the model answers the tag and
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
move, and says what a bench set's firmware answers; this design is
edited to match.

**The board pass**, steps added to the boot of the
[Raspberry Pi 4 guide](guide/raspberry-pi-4.md#first-boot) on a normal
card, once per change to the frequency service, its rows or the mailbox
core:

1. In the first minute of uptime, time the hash of
   [The slowdown this design removes](#the-slowdown-this-design-removes).
   Then run a CPU-bound loop on three of the four cores for 120 s, and
   time the hash again while it runs, past 150 s of uptime. The two
   times agree within 5 percent, and `/proc/cpufreq/arm/status` shows
   `accepted` at 1500 MHz. This step is also the probe of what holds: a
   second time 2.5 times the first means the firmware drops a rate it
   accepted, and the check's last row, with the measured-rate reading,
   must then be part of the first package. Seeded fault: a card whose
   record has no clock, which is the image the readings above were taken
   on; its second time is 2.5 times its first.
2. Once the readings exist: `frequency` is within 2 percent of `level`
   at idle and under the loop, and stays so for ten minutes.
3. Once the tree exists: `service cpufreq limit arm 600`, and the hash
   takes 2.5 times as long within one check; `limit arm none`, and it
   returns. A board on which the limit changes nothing fails this step,
   and shows that the first step passed for another reason, such as a
   `config.txt` that holds the clock.
4. With the bench supply of the sensors' board pass set to the
   under-voltage setting: `limited` reads true, `sets` does not grow,
   and at 5.1 V `limited` reads false and `frequency` returns to
   `level`.

## Performance

**What changes.** A normal Pi 4 card should run CPU-bound work 2.5 times
faster from its second minute on: the probe's hash in 31.2 ms where it
takes 78.2 ms. The probes give that figure with the firmware holding the
clock; the board pass's first step measures it with the service holding
it, and that number is recorded with the first package. No recorded
benchmark moves, because every bench set holds 1500 MHz in its
`config.txt`.

**What it costs.** One firmware request at boot and one per change of a
bound; a timer every 5 s that reads a local snapshot and sends nothing
while the clock is where it was set.

**What is unmeasured**, each on the watch list
([todo-performance.md](todo-performance.md)):

* how long a set takes, and whether the cores stall while the clock
  moves. FreeBSD waits 1000 microseconds after each; no source gives the
  firmware's own figure. `set_duration` reports it on every board.
* the board's idle power and temperature at 600 MHz and at 1500 MHz. It
  is the measurement that says whether holding the sustained level
  costs anything, and so whether a follower would save anything.

## Order of work

Each package is the final form of what it builds; none is replaced by a
later one.

1. **The standing floor on the Pi 4.** The tag, `fw_cpu_clock` and the
   three-word row in the ABI; `cpu_clocks` in the Pi 4's record in place
   of `arm_clock_hz`, the manifest's two tables and the derived rows;
   the library's entry and `erx_devices:cpu_clock/2`; `erx_cpufreq` with
   `range/2`, `step/3`, the decoder and the standing floor;
   `erx_cpufreq_vc`, whose `read/1` answers `unsupported`; the
   inspection kind and paths. Probes F1 and F2 come first. Its tests are
   the generator's, the mailbox core's, the pure core's, the hosted
   service's without readings, the `virt` and `raspi4b` cells and the
   board pass's first step. This package removes the slowdown.
2. **Readings.** With the sensor driver: `read/1` from its snapshot, the
   check's comparison and `limited`; the board pass's second and fourth
   steps.
3. **The control tree.** The `cpufreq` service and facet rows, the tree,
   the grammar and its fuzz target, the operator's cap; the board pass's
   third step.
4. **With their first consumers, in any order:** `hold/3` and
   `release/1` for a process of the system domain; a bound held through
   an open file; a follower; the Pi 5's record; an SCMI or CPPC driver;
   per-clock weights in the capacity rule.

## Alternatives considered

* **`force_turbo=1` on every card.** It removes the slowdown with one
  line and is how the readings above were confirmed. It is a setting of
  one vendor's firmware, so each later board needs its own; erXos could
  then neither lower the clock nor show what it asked for; and a card
  written by other tools would be slow again. Bench sets keep the line,
  for the reason [Benchmarks](#benchmarks) gives.
* **A governor in the kernel's scheduler**, as Linux's `schedutil` and
  OpenBSD's. [The scheduler](#the-scheduler) gives the reasons against
  it on these machines: no control the dispatch path could write, no
  load figure on Fiasco, and no measured saving to gain.
* **A daemon that polls load, on by default**, as `powerd` in adaptive
  mode. It lags every burst by its period at the lowest rate, which is
  the slowdown this design removes, in smaller pieces.
* **FreeBSD's priority stack.** One level in force, each setter
  overriding the one below and restoring it afterwards. It needs a
  stack, a priority order that every new party must be placed in, and a
  correct restore from each setter, and a setter that ends without
  restoring leaves its level in force. Bounds with holders need none of
  the three.
* **Modes** (`maximum`, `minimum`, `adaptive`). Each mode is a
  combination of bounds, and a list of modes grows with every policy;
  the bounds do not.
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
* **A thermal policy of erXos's own on the Pi.** The firmware throttles
  by itself and reports it. A policy for a board whose firmware does not
  would be a process that reads the sensors' snapshot and holds a cap;
  the bounds already give it its place.
* **A frequency floor or cap in a group's grant**, beside its urgency
  ceiling. A grant is the kernel's, and the kernel takes no part here;
  and per-group bounds on one shared clock combine by maximum, under
  which one uncapped group lifts every capped one, the weakness Linux's
  documentation records. A cap belongs to the clock.
* **The names `perf` or `power`.** `perf` is Linux's profiler to its
  users; `power` promises supplies and batteries. `cpufreq` is FreeBSD's
  name for exactly this.
* **One abstract scale in place of rates.** SCMI and CPPC number
  performance on a scale without a unit. A reader of `/proc` and an
  operator think in megahertz, and both interfaces give the rate that a
  level corresponds to; a platform that truly had none would show its
  levels' numbers with no unit.
* **A `frequency` attribute on each CPU's record.** The same fact in as
  many records as the clock has CPUs, which could then disagree.
* **A set at every check, whether or not anything changed.** It needs no
  reading, but whether the firmware treats a repeated set as nothing or
  moves the clock's PLL again is unknown, and it would hide a platform
  that drops settings in place of reporting it.
* **A `status` file in the control tree.** A second source for what
  `/proc` shows.
* **Keeping an operator's limit across boots.** It needs a stored
  setting that the system domain reads before the first set, for a
  consumer that does not exist; a board's standing rates are its
  record's.

## Open decisions

* **The firmware rows' closed set gains a tag that sets a clock.** The
  sensors design excluded every such tag. Recommendation: accept
  `set_clock_rate`, bounded as [Security](#security) says, to the ARM
  clock at the record's levels. The alternative that changes no tag set
  is `force_turbo=1` on every card, which fixes this board and leaves
  erXos without a frequency control.
* **The default is the sustained level, and nothing follows load.**
  Recommendation: accept, and decide a follower from the idle power and
  temperature measurement or at the first battery-powered board. The
  alternative is to build a follower with the first package, on a load
  figure Fiasco's backend does not report.
* **`/proc/cpufreq` is `visible any`.** Recommendation: accept, for the
  reasons [The inspection record](#the-inspection-record) gives. The
  alternative keeps it `visible all`, as `/proc/sensors` is, and lets a
  session that holds the `cpufreq` tree reach the path, as a holder of
  the start table's tree reaches `/proc/svc`: a second exception to the
  scope rule, to hide a rate that any program can measure.
* **The names.** Recommendation: `cpufreq` for the path, the tree and
  the service, "CPU clock" for the unit, and `powerd` kept for a
  follower with FreeBSD's modes. The alternative is to call the service
  `powerd`, the name a FreeBSD user knows, though it follows nothing.
* **An operator's limit lasts until reboot.** Recommendation: accept.
  The alternative is a stored setting applied at each boot, which only
  narrows and so fits the settings' rule, and which a fanless product
  may one day want.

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
  (`44cc40aa3ddf9a2bbedcd4a93eac693fa6842d4664d3877ad8830e078da68ec8`).
* OpenBSD at commit `f4a633bb37caaa9fbaf85344fd1bab1bfd771e48`, ISC and
  BSD: `sys/kern/sched_bsd.c`
  (`64e7fbb34d06ac178beaf85c459059647ab9c6a3cbba1b197949e1fa7fb4e457`).
* Arm, "System Control and Management Interface", DEN0056D, version 3.1,
  section 4.5, SHA-256
  `81d8e8ae56ac86c9468974c07363ecc36b5e2160fbd75245eb4c92ee9a6eeb39`.
* ACPI 6.5, section 8.4.6, and the Linux, Windows, Apple, Android and
  QNX documentation, as the research record read and cites them; none
  was read again for this design.
* No Linux, Android, U-Boot, QEMU, Fuchsia or XNU source was read for
  this design or for the research record. What QEMU's model answers is
  left to probe F2.
