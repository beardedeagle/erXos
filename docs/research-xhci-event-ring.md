# xHCI event-ring passes in other systems: a survey (clean room)

A point-in-time research record, written on 2026-11-28 on the Apple
Silicon macOS development host. It surveys how other operating systems'
xHCI drivers end an event-handling pass, to settle one open question of
erXos's USB design: after a pass stops at its bound with events left on
the ring, does the controller interrupt again?

Clean room: only permissively licensed sources were read (BSD, ISC, MIT,
BSD-2-Clause-Patent). No GPL, LGPL, AGPL or CDDL source was read: not
Linux, QEMU, U-Boot, Genode, illumos, coreboot, GRUB or SeaBIOS, and no
Fuchsia or Zircon. Every file's license header was checked before it
was read; none had to be skipped. Microsoft's USB 3.0 driver
documentation was not consulted: this pass found no public text of it
that describes the event ring's dequeue writes, so Windows is absent
from the table rather than guessed at.

Statements marked **inference** are this record's reading of the cited
text, not something a source states. Statements marked **unverified**
are supported by no source read here.

## The question

erXos's controller process (branch `usb-2`:
`otp/erts/emulator/nifs/erxos/erx_device.c`, `trb_ring_dequeue`;
`erlang/apps/erx_usb/src/erx_xhci_core.erl`, `drained/2`;
`abi/formats/xhci.txt`, `xhci_events_per_interrupt`) reads at most 32
events per native call, writes the Event Ring Dequeue Pointer register
(ERDP) with its Event Handler Busy bit (EHB) set after each batch,
which clears EHB, and ends a pass after 1024 events, two wraps of its
512-entry ring, so the process returns to its mailbox. If events remain
at that point, the pass acknowledges the line and leaves them.

The xHCI 1.2 text reads two ways:

* **Reading 1**, section 4.17.2 (p. 290, Figure 4-22 p. 291): the
  interrupter asserts whenever its moderation counter (IMODC) is 0,
  Interrupt Pending Enable (IPE) is 1 and EHB is 0. These are
  conditions, so clearing EHB with events left asserts again.
* **Reading 2**, section 4.17.5 (p. 296): Interrupt Pending (IP) is set
  only "when IPE transitions to 1" or "when IMODC transitions to 0".
  Clearing EHB is not on the list, so leftovers wait for the next edge,
  and on an idle bus there may be none.

## Sources

Each file was fetched over HTTPS at the pinned commit into
`/Users/stas/erxos-scratch/survey-xhci/<project>/`, whose `SHA256` file
lists the URL of each. FreeBSD and Haiku came from their official GitHub
mirrors (`freebsd/freebsd-src`, `haiku/haiku`) because their own web
front ends refused the automated fetch (HTTP 429 and 403).

| Project | Version | File | SHA-256 |
| --- | --- | --- | --- |
| FreeBSD | `release/15.1.0`, commit `96841ea08dcfa84b954a32dc5ae1a26c28966cf4` | `sys/dev/usb/controller/xhci.c` | `572b55dedf2fbab549ecbaeb8b51f67e5729c7ccba46df52b360688c2c979b12` |
| | | `sys/dev/usb/controller/xhci.h` | `da0cf72e76e914d33be091df552b997e38059dfb12c324fe059b2213859225eb` |
| | | `sys/dev/usb/controller/xhcireg.h` | `aa6a4db443f69c08e708a45e754f5259cfc6cf8260aef1bd18239af69a25a13d` |
| | | `sys/dev/usb/controller/xhci_pci.c` | `d13585891d30fd9171c4c75929a2aa3e48a1bcf7dad6f791871247fbc02a779a` |
| OpenBSD | `openbsd/src` commit `cc9be489904b4df0dc8e2f05671bb310eaf11c77` | `sys/dev/usb/xhci.c` | `5f396abff02f253342b5cdc09b31df3c343dd57620e42f377e13676e266a0966` |
| | | `sys/dev/usb/xhcireg.h` | `77930be5805a0fabe22d09e4dfaf3bc396b504b95391f94ce183bcdc891ef4c3` |
| | | `sys/dev/usb/xhcivar.h` | `12a0b6de70f851a5cbdf5a8ef47d0de52eb4bba1227e8f3c10982f4a6eb7c43a` |
| NetBSD | `NetBSD/src` commit `39e07532b61c56b464cfc4ff7873910199f08537` (`xhci.c` 1.193) | `sys/dev/usb/xhci.c` | `148f4a6e3e2bd428f0e65d2d5ae177e8b77493ebc53278b52178e2b9ebcd10f8` |
| | | `sys/dev/usb/xhcireg.h` | `5ec82fb70e233ade716ca4e6b7f65427f27fd0fcd8193f416667f853bfba0a80` |
| | | `sys/dev/usb/xhcivar.h` | `851c4652c052308230e211ef59fdd3ae770c62f5ff905d6d6f5b320639aadb23` |
| DragonFly BSD | commit `10adf1d1de25fed9c64cdb7026dd6b780afe0d9c` | `sys/bus/u4b/controller/xhci.c` | `b8a987dae13a9cd5e3a31635e060fc9c30c1f3349a05304c513c390b00fba86c` |
| Haiku | commit `1200d7580c88cad19c29845e0e89f461d9979dba` | `src/add-ons/kernel/busses/usb/xhci.cpp` | `cdac3b1e7070e1fa2ae5b5e6abc37a07e77a68920d2ed6165a7bac3048bde956` |
| | | `src/add-ons/kernel/busses/usb/xhci.h` | `08a697edbf4a2ed6c43cf533e0f2ef9f2d4c979e8e06b26a9d207589f1265600` |
| | | `src/add-ons/kernel/busses/usb/xhci_hardware.h` | `96250f9a09950251747ca2091b72bbbd6121e300bb8ecf68aeb076d71b9ba7b4` |
| Redox OS | `redox-os/drivers` commit `20ffe4d7f4a85b7cc1f59495d7e6e355fed4cb06` | `usb/xhcid/src/xhci/irq_reactor.rs` | `7ffa67bf12c32c1de813ad2a01cc8f80ac9ef1ee636d0f776d9ed0da66530fd5` |
| | | `usb/xhcid/src/xhci/mod.rs` | `aef16af81eabb45fc84f96bea648ba6a862b3a7aff6bb06934715b694ed354b3` |
| | | `usb/xhcid/src/xhci/runtime.rs` | `a4f129b35caa5811d1cc09ce6e7e44fdc49b38cd535c3d73e874c4ecbd1ad326` |
| | | `LICENSE` (MIT) | `cb46b697c3fd9d27d7bfe1b1ad48f8a58a284984504c6eb215ae2164538df7cb` |
| TianoCore EDK II | commit `cd6f70671097dcccc9b70a4dfcd2d037a51f453c` | `MdeModulePkg/Bus/Pci/XhciDxe/XhciSched.c` | `2d3940b7770a590d67504b1f727a49d5a838e756d6954d9075f2741953940330` |
| | | `MdeModulePkg/Bus/Pci/XhciDxe/Xhci.c` | `fe324763a008855d4cf9917609e1627f74157f3c6aaa9150937728b40a5749c3` |
| | | `MdeModulePkg/Bus/Pci/XhciDxe/XhciReg.c` | `154b7d6ad152e17b3d9a13c1c4eeab7bddd388f5f03b61a6fa33e0eb0425146c` |

The FreeBSD `xhci.c` is byte-identical to the copy the USB design cites
(`/Users/stas/erxos-scratch/freebsd-95719d8a-usb2/xhci.c`), so its line
numbers agree. The specification is Intel's xHCI 1.2 as text at
`/Users/stas/erxos-scratch/spec-xhci-text/xhci.txt`; page numbers are
the document's own.

Short paths below: `FB:` = FreeBSD `sys/dev/usb/controller/`, `DF:` =
DragonFly `sys/bus/u4b/controller/`, `OB:` and `NB:` = OpenBSD and
NetBSD `sys/dev/usb/`, `HK:` = Haiku `src/add-ons/kernel/busses/usb/`,
`RX:` = Redox `usb/xhcid/src/xhci/`, `EK:` = EDK II
`MdeModulePkg/Bus/Pci/XhciDxe/`.

## The table

| Driver | Bound on a pass | Events left at the bound | Where events are handled | ERDP and EHB write | Interrupt moderation |
| --- | --- | --- | --- | --- | --- |
| FreeBSD | two wraps of a 232-entry ring (`FB:xhci.c:1138`, `:1169-1176`; `FB:xhci.h:35`); unreachable on a conforming controller, see finding 1 | none in practice; the stop returns from the handler and writes ERDP as for an empty ring (`FB:xhci.c:1179-1196`) | interrupt thread: `bus_setup_intr` with no filter (`FB:xhci_pci.c:429-431`), under the bus lock (`FB:xhci.c:1691`) | once, at the end of the pass, EHB set (`FB:xhci.c:1192-1196`) | 0x1F4, 125 us, 8000/s (`FB:xhcireg.h:176`, `FB:xhci.c:622-624`, `:369`); 0x3F8 on six Intel chipsets (`FB:xhci_pci.c:327-338`) |
| DragonFly BSD | the same two-wrap guard, inherited from FreeBSD (`DF:xhci.c:1090`, `:1127`) | as FreeBSD | as FreeBSD (`DF:xhci.c:1640`) | once, at the end, EHB set (`DF:xhci.c:1146`) | `XHCI_IMOD_DEFAULT` (`DF:xhci.c:480-484`) |
| OpenBSD | none: reads until the cycle bit says empty (`OB:xhci.c:763`) | none | soft interrupt: the hard handler clears `USBSTS` and `IMAN.IP` and schedules it (`OB:xhci.c:724-729`, `:744-754`) | once, at the end, EHB set (`OB:xhci.c:792-794`) | 0x1F4 (`OB:xhci.c:488`, `OB:xhcireg.h:211`) |
| NetBSD | none: reads until empty (`NB:xhci.c:2726-2742`) | none | soft interrupt, scheduled by the hard handler after it clears `USBSTS` and then `IMAN.IP` (`NB:xhci.c:1764-1771`, `:1794-1810`, `:2695`) | once, at the end, EHB set (`NB:xhci.c:2747-2748`) | 0, except Intel controllers at 0x3F8 (`NB:xhci.c:1389-1394`) |
| Haiku | the FreeBSD two-wrap guard over a 208-entry ring (`HK:xhci.cpp:3117`, `:3144-3150`; `HK:xhci_hardware.h:315`) | as FreeBSD | kernel thread woken by a semaphore the interrupt handler releases (`HK:xhci.cpp:2601`, `:3087-3101`) | once, at the end, EHB set (`HK:xhci.cpp:3156-3158`) | 0x1F4; 0x3F8 on five Intel chipsets (`HK:xhci.cpp:794-803`) |
| Redox OS | none: reads until empty (`RX:irq_reactor.rs:259-312`) | none | user-mode driver thread on an interrupt file (`RX:irq_reactor.rs:207-251`) | after every event, EHB not written (the address alone, `RX:irq_reactor.rs:308`, `:355-372`); `IMAN.IE` masked for the whole pass (`:247`, `:268`) | 0 (`RX:mod.rs:558-559`) |
| EDK II (firmware) | none | none | polled from a periodic timer (`EK:Xhci.c:2112`); no interrupt handler | when a transfer is checked, EHB set (`EK:XhciSched.c:1288-1309`) | not written, so the reset default (1 ms, xHCI 5.5.2.2 p. 426) |
| erXos (`usb-2`) | 1024 events, two wraps of a 512-entry ring (`abi/formats/xhci.txt:74-78`) | left; the pass acknowledges the line and relies on reassertion | the controller process, an Erlang process, one native call per 32 events | after every batch of at most 32, EHB set | IMODI 125 us, IMODC 0 (`erx_device.c:2416-2423`) |

## What the sources show

**1. No other surveyed driver ends a pass with events left on a
conforming controller.** OpenBSD, NetBSD and Redox read until the ring
is empty. FreeBSD, DragonFly and Haiku have a two-wrap guard, but they
write ERDP only once, at the end of the pass. The controller treats the
ring as full when its enqueue pointer plus one would equal the dequeue
pointer (4.9, p. 167; the Event Ring Full check of Figure 4-12, p. 182),
and during the pass the dequeue pointer it sees is still where the pass
started. So at most one ring's worth less one entry can be waiting.
Reading from index `s`, the first wrap comes after `232 - s` entries
and the second only after `232` more, more than the controller can
write (**inference**, arithmetic on the cited code and text). The guard
stops a pass only if the controller overruns the ring. erXos writes
ERDP every 32 events, so its controller keeps refilling behind the
pass, and its 1024-event bound can stop a pass with events left. The
bound is the same number of wraps as FreeBSD's guard but behaves
differently: erXos is the only driver surveyed whose leftovers depend
on reassertion.

**2. Every interrupt-driven driver still relies on reading 1 in one
narrow window** (**inference**). An event posted after the pass's last
cycle-bit check and before its ERDP write is left on the ring. The ring
was not empty, so IPE stayed 1 and has no edge to give. If the pass
took longer than the moderation interval, IMODC reached 0 while EHB was
still set, so that edge is used up as well. Under reading 2 nothing
would signal the event. NetBSD's non-Intel setting, IMOD 0, gives no
IMODC edge at all. No surveyed source states this reliance, and no
comment in any of them states how a controller behaves when EHB is
cleared. That these drivers work in daily use is consistent with
reading 1, but the window is short, and no source read here measures
how often it is hit, so this is no proof for any one controller
(**unverified**).

The current erXos loop has the same property, except at the bound
(**inference**). Each batch's ERDP write clears EHB, and the pass goes
on until a batch comes back empty. So the write that empties the ring
clears IPE with EHB already 0, and any later event is a clean IPE edge,
which sets IP under either reading.

**3. Backstops exist, but none of them would recover an idle interrupt
endpoint.** FreeBSD polls the ring once when a command times out,
with the comment "In some error cases event interrupts are not
generated. Poll one time to see if the command has completed."
(`FB:xhci.c:1286-1293`; DragonFly `DF:xhci.c:1241`). It also polls once
after starting the controller to "catch any lost interrupts"
(`FB:xhci.c:442-443`), and has a polling mode that runs the handler
every clock tick (`hw.usb.xhci.use_polling`, `FB:xhci_pci.c:260-266`,
`:442-445`). Haiku polls the ring once when a command has not finished
after 50 ms, with the same comment (`HK:xhci.cpp:2865-2869`). Each of
these needs a command in flight, or polling mode switched on.

**4. Moderation.** The usual setting is 0x1F4 (125 us, 8000 interrupts
a second). Intel chipsets of the Panther Point to Wildcat Point
generation get 0x3F8 (about 4000 a second). Haiku's comment says
"Setting IMOD below 0x3F8 on Intel Lynx Point can cause IRQ lockups"
(`HK:xhci.cpp:794`), and NetBSD's says "Intel xhci needs interrupt
rate moderated" (`NB:xhci.c:1391`). Redox and NetBSD's other
controllers run unmoderated. Every driver writes the whole IMOD
register, so IMODC starts at 0.

**5. No source names a reassertion quirk.** No surveyed source mentions
the VL805, any VIA part, Renesas, AMD or QEMU in connection with
interrupt reassertion or EHB. The controller quirks that are named are
unrelated: an ASMedia ASM1042 that stops accepting commands after weeks
of running (`FB:xhci.c:1296-1301`), the Intel moderation lockups above,
and Renesas parts that need longer to resume (`OB:xhci.c:677`).
Commit messages were not surveyed. What the VL805 and QEMU's model do
on an EHB clear is **unverified**.

**6. The specification's own example of a pass that cannot finish
keeps EHB set and reschedules.** Figure 4-24 and its text (pp. 292-293)
describe a deferred procedure that "was not able to empty the Event
Ring the first time it was scheduled ... so it rescheduled itself to
process the remaining events", and only when the ring is empty "clears
the Event Handler Busy (EHB) flag". The ERDP note under Figure 4-12
(p. 182) recommends processing "as many Events as possible before
writing the ERDP", and at least 4 per write. No example in the text
clears EHB with events still on the ring and waits for an interrupt.
Redox's per-event write without EHB, under a masked interrupter, is the
one surveyed driver shaped like that example, although it does not
reschedule.

## Reading 1 or reading 2

The specification states reading 1 (4.17.2) and lists only edges
(4.17.5) without saying the list is complete. The drivers give
indirect support for reading 1 through the narrow window of finding 2.
None of them depends on it the way an erXos pass held at its bound
does, where the leftovers routinely amount to a batch or more on a
busy bus. No source settles which reading QEMU's model or the VL805
follows.

## Options (a) and (d)

**(a) Rely on reading 1 and measure later.** With this, erXos stands
alone among the surveyed drivers. If a controller follows reading 2,
the leftovers wait for the next event. An idle HID device sends none,
and the 5 s command deadline is armed only while a command is in
flight, so they can wait indefinitely. That failure hides itself: it
shows up only after a burst of more than 1024 events.

**(d) At the bound, continue through the mailbox.** At the bound the
core sends the process a continue message instead of acknowledging the
line. The process returns to its mailbox, handles what is waiting
there, then runs the next part of the pass. This is the
specification's own Figure 4-24 pattern ("it rescheduled itself") and
keeps the reason the bound exists: one bounded turn of the controller
process between mailbox reads. It is correct under either reading and
needs no timer or poll. The line is acknowledged only when a batch
comes back empty, as it is now.

Under reading 1, a controller whose EHB was cleared by the bound's last
batch may also interrupt while the continue message is queued. The
design text has to say what an interrupt does while a pass is held,
for example that it is absorbed into the held pass, so that passes
still never overlap and no second acknowledgement is owed. A variant
that writes ERDP without EHB during a pass and sets EHB only on the
emptying write, as Figure 4-24 does, would prevent that interrupt, but
it gives up the end-of-pass property of finding 2. It is not
recommended.

**Recommendation: (d).** The bound stays, the dependence on an
unverified controller behaviour goes, and the change is one message
kind in the controller process plus a sentence in design-usb.md's
"Events" section, which must name the message before the code changes
(CLAUDE.md, "No new mechanism without a design that names it"). Two
statements on `usb-2` should be corrected at the same time:

* "where FreeBSD stops" (`abi/formats/xhci.txt:74-78`, design-usb.md
  "Events", `erx_xhci_core.erl:155-158`): FreeBSD's guard never stops
  a pass on a conforming controller (finding 1).
* the Medium item's "until the 5 s command deadline restarts it"
  (`docs/todo-usb.md`): with no command in flight, the wait has no
  bound.

## The probe that settles reassertion

The probe is not needed for (d), but it is worth running once on QEMU
and on the Pi 4's VL805, because it tells whether the narrow window of
finding 2 is safe on the hardware erXos runs on.

Setup, in a test build of the controller process:

1. Write IMOD with IMODI 500 (125 us) and IMODC 0, as now. Repeat the
   run with IMODI 0.
2. With no device attached, so no other events arrive, queue 8 No Op
   commands (6.4.3.1, p. 488; `erx_xhci_trb_noop_command` in
   `abi/formats/xhci.txt`) and ring the command doorbell once. That
   gives 8 Command Completion Events and no more.
3. On the interrupt, clear `USBSTS.EINT` and `IMAN.IP`, read 2 events,
   then wait 2 ms, more than 10 moderation intervals, so IMODC has
   reached 0 while EHB is set. Then write ERDP past those 2 events
   with EHB set, leaving 6 on the ring.
4. Do not acknowledge anything else or ring any doorbell for 1 s.

What to observe, with times relative to the ERDP write:

* whether an interrupt arrives: the MSI-X message on QEMU, the INTx line
  on the Pi 4, as the interrupt count or the line's pending state;
* `IMAN.IP` and `ERDP.EHB` read back at 10 us, 1 ms and 100 ms;
* after the 1 s, one more No Op, to show the interrupter still works.

Reading 1 predicts an interrupt within one moderation interval of the
write, with IP and EHB read back as 1. Reading 2 predicts no interrupt
and IP 0 until the extra No Op. The control run reads all 8 events
before the write and expects no interrupt. A pass that reads all 8
without the 2 ms delay does not settle the question, because then the
IMODC edge can still come after EHB clears.
