# TODO: USB

Open work on the USB stack and its class drivers. The index, with the rules for items, is [TODO.md](../TODO.md):
each item has a `[Severity]` tag and a component pointer, and a closed item is deleted.

## Bugs by subsystem

* [High] USB on the Raspberry Pi 4, a write to a Bulk-Only stick lands the wrong bytes and never completes
  (`erx_xhci` and the VL805, the bulk-out data phase): the
  stick, high speed behind the board's USB 2 hub, takes every CBW and every read, but not a write's data.
  The stick drops the first data packet of every write: a 4 KiB write of eight labelled
  blocks to sector 500000 left blocks 1 to 7 at offsets 0 to 3583 and, at 3584, the CBW of
  the write resent after reset recovery. So the stick acknowledged block 0 and discarded
  it as a repeat, as a device does a packet with the data toggle it last took (USB 2.0,
  data toggle synchronization), waited for 512 more bytes, never gave the CSW, and took the next CBW and the
  start of the resent data as the rest. The hardware writes right: the same stick on the
  same port under Linux netbooted on the board writes and reads back 512 B, 4 KiB, 64 KiB
  and 1 MiB. Every completion on the bulk-OUT ring reports success with the full length
  (CBWs 31, data 512 or 4096), and the first write of a boot fails with no pipe reset in
  the step trace before it. Ruled out: cache maintenance of the bulk-out buffer; the bulk
  endpoint context's Max ESIT Payload (0, as FreeBSD writes it, xhci.c:2525-2537, fails the
  same way); a race with the CBW's handshake (the data TD posted 20 ms after the CBW's
  completion fails the same way); the data TRB and its buffer (a dump right before the
  doorbell shows the TRB naming the filled buffer with the right length, and block 0 at its
  start); the Normal TRB's ISP on an OUT TRB, which FreeBSD sets only on IN
  (xhci.c:1960-1966; cleared, the write fails the same way); the order of the TRB's writes
  (written whole with the live cycle bit, instead of with the other bit and then flipped,
  fails the same way); and the bulk endpoint context's Average TRB Length (3072, the
  initial value xHCI 1.2, 4.14.1.1, suggests for bulk, fails the same way). Only the first
  write of a boot shows this; after the stick's port reset and re-attach every write's data
  TD STALLs within a few milliseconds whatever is varied, and the stick is gone after one or
  two of them, so the STALLs seen with TDs queued together were that state, not effects of
  the queueing. The one good write: the same 4096-byte write posted as a 4608-byte TD that
  sends block 0 twice, first, completes with a good CSW in 18 ms, so the stick takes one
  packet fewer than the TD sends, at the start of the data phase; the next CBW then STALLs,
  which fits all nine packets arriving and the first being consumed before the data phase
  rather than dropped as a toggle repeat (unconfirmed: the stick was lost before a
  readback). Also not the cause, each on a first write: a read of the doorbell register
  before and after its store (what the Raspberry Pi's Linux does on its non-coherent
  PCIe, so that TRBs and data are visible before the doorbell arrives) together with the
  data in another pool buffer than the CBW's; the SYNCHRONIZE CACHE that the raw window's
  flush sends before the write (TEST UNIT READY in its place fails the same way); and the
  TD's place in the 16-TRB ring (every earlier first write had its CBW at index 1, just
  past the link; with the CBW at index 7 it fails the same way). The controller reports
  the data TD done, 4096 bytes, within 1 ms of the CBW's completion. VL805 overfetch past
  a segment's link and a Set TR Dequeue Pointer onto a link cannot reach a first write
  whose TRBs sit mid-ring with no dequeue command before it. A second doorbell is still
  untried on a first write. A host test of the TRB form can pin the cause once found.
  Board logs: `~/erxos-history/pi-stick-2026-11-27`,
  `~/erxos-history/pi-stick-write-2026-11-27`, `~/erxos-history/pi-stick-toggle-2026-11-27`,
  `~/erxos-history/pi-stick-fix-2026-11-27`, `~/erxos-history/pi-stick-trb-2026-11-27` and
  `~/erxos-history/pi-stick-db-2026-11-27`.
* [Low] USB, `erlang/apps/erx_usb/src/erx_usb_bot_core.erl`: a flush sends SYNCHRONIZE CACHE even when nothing was
  written since the last one (the raw window flushes before the first write of a boot); FreeBSD's da driver makes
  such a flush a no-op (sys/cam/scsi/scsi_da.c:3478-3490 at 95719d8a, DA_FLAG_DIRTY). Skip it when the medium is clean.
* [Medium] USB, the Pi 4 stick after a write that is not answered: the bus answers `{shutdown, {reset_port,
  Rung, Reason}}` by resetting the device's port (design-usb.md, "Reattach"), but the stick does not come
  back: addressing after the reset fails with `{address, transaction_error}` and the drive shows `medium
  none` until the board reboots. Whether the stick itself is wedged by the wrong data phase above or the
  reset path is at fault is open until writes are right; re-run then and confirm the stick comes back with
  its function's runs carried over. QEMU's suite plants no fault that needs a port reset; the host tests over
  `erx_usb_fake_stick`'s `wedge` are the only check of the rung until then. The BOT engine's step trace
  shows the rungs it ran.
* [Medium] USB, the final verdict of a device with no usable function (`erlang/apps/erx_usb/src/erx_usb_bus_core.erl:684`): an end as unusable is only recorded; when it was the device's last usable function the bus core does not yet detach the device and disable its port until its connection changes, as design-usb's Failure handling and design-recovery's final verdicts state.
* [Medium] USB, the reset recovery as a break (`erlang/apps/erx_usb/src/erx_usb_bot.erl`,
  `erlang/apps/erx_blk/src/erx_blk_window.erl`): design-usb.md's Recovery says a reset recovery is a
  break the transport tells the medium's window of, so a window holding an unflushed write ends
  (design-recovery.md, "Promises across a break"); the code keeps the medium and every window across a
  reset recovery that succeeds. Tell the window of the break in the stream of the transport's answers.
* [Medium] USB, the bus's give-ups (`erlang/apps/erx_usb/src/erx_usb_bus_core.erl`, `ended/6` and
  `fail_device/3`, the port's `disabled` state; `erlang/apps/erx_usb/src/erx_usb_bus_sup.erl`): the code
  gives a device's port up past `usb_function_restarts_max` ends in the window and after a failed
  enumeration until its connection changes, and the bus group ends for good past
  `usb_bus_restarts_max`, so a stick that keeps failing is dead until replugged and a controller until
  the domain restarts. design-usb.md follows design-recovery.md ("Restarts are paced"): every one of
  these is held until the oldest counted event leaves its window and then tried again, for as long as
  the device stays, and only a final verdict (an unsupported speed, an over-current) keeps a port
  off. Hold instead of failing in `ended/6`, and retry a failed enumeration at the port's paced
  attempts. For the bus group, design-usb.md ("The process tree") gives the controller process a hold,
  `usb_controller_hold_ms` (1 s), which neither `abi/formats/usb.txt` nor the controller process has:
  add the limit, keep the controller alive for its hold in `terminate/2` as `erx_net_driver` does,
  derive `erx_usb_bus_sup`'s intensity from it in place of `usb_bus_restarts_max` (then delete that
  limit), and make the bus group `permanent` under `erx_usb` (`erlang/apps/erx_usb/src/erx_usb.erl`,
  where it is `transient`). The comment on `usb_function_restarts_max` in `abi/formats/usb.txt` still
  says an end past the bound detaches the device.
* [Medium] USB, breaks not admitted (`erlang/apps/erx_usb/src/erx_usb_bus_core.erl`,
  `erlang/apps/erx_usb/src/erx_usb_bot_core.erl`): design-recovery.md ("Every break is admitted") admits
  every break, any rung from `protocol_reset` up, by the window rule over the core's history of that
  device's breaks, which no success clears, so a device that fails, recovers and serves one request in
  a loop still meets its pace. The USB cores keep no such history: the BOT engine bounds its reset recoveries
  per operation (`usb_bot_retries`, its `retries` starting at 0 for each, `erx_usb_bot_core.erl:426`),
  so a device that fails once per operation is reset at every one.
* [Low] USB, `erlang/apps/erx_usb/src/erx_usb_bot_core.erl`: a loose end of the recovery ladder,
  bounded and failing safe. A clear (`reset_pipe` after a failed data phase or CSW) that times out leaves its
  reset running in the controller, so reset recovery's own `reset_pipe in` is answered `{error, resetting}`
  and the function ends naming `reset_2` rather than the clear that timed out.
* [Medium] USB, `test/erlang/erx_usb_bot_core_tests.erl`: the BOT engine's explorer delivers every device
  answer before the next deadline (at the model's time, or one millisecond before a tick), never at or past
  it, so that every event decides the deadlines before anything else (`expire/2` ahead of `on/3`) rests on
  two written traces alone; swapping the two in `step/3` passes the exploration. Offer each pending answer
  also at the deadline, with the model taking a completion that arrives after its cancel as stale, and add
  the swap as a seeded fault.
* [Low] USB, `erlang/apps/erx_usb/src/erx_usb_bot.erl`: a medium whose function ends (a stick unplugged, a crash)
  logs `ready` and never `ended`: the function logs only the ends it sees itself (its transport's and the
  engine's `medium_ended`). Log it where the function ends, probably in the bus.
* [Medium] USB, `erlang/apps/erx_usb/src/erx_usb_bot.erl`: the two medium lines (`ready`, `ended`) are logged
  on every cycle of a removable LUN that answers NOT READY or UNIT ATTENTION and then ready again, about one
  pair per `usb_bot_poll_ms` per LUN, so a device chooses how many lines the domain logs (design-usb.md R6).
  Log a medium once per unit and count repeats in the inspection record, as the diagnostics row does.
* [Medium] USB, the USB domain's figures (`config/manifest/qemu-virt-development.txt` and
  `config/manifest/raspi4b-development.txt`, `limits usb`, `share usb`):
  its memory, 32 MiB with outer 1 MiB, and its grant, 100 mcpu on CPU 0, are not measured. Measure the domain
  with `Footprint` as the PCIe row was (its largest pool use at rest and with a keyboard typing, rounded up
  with 2 MiB of headroom), and its CPU while a keyboard types, then set the row and move the totals it
  counts (the system principal's memory, `root_memory`).
* [Low] USB, the review's open points on the input tree's hand-out: the USB domain's `connections 2` has no
  room for a display incarnation minted before the old connection is unmapped (design-system A3); the places'
  host fixture finds the grants supervisor through the mint's links (`erx_usb_places_prop:mint_grants/1`)
  rather than starting `erx_fs_grants` itself; the regression case
  `the_mint_provides_before_the_report_and_the_controllers_start_after_test` has no seeded fault;
  `Manifest::Edit.without_domain` would lower a limits record two peers share twice; `erx_fs_mint`'s
  moduledoc lists its callers (and misses `login_keys`); and `erx_driver_ctl` and `erx_winfs` each repeat
  `erx_fs_mint:mint_request/3`'s envelope check.
* [Low] USB, the input tree's service name (`erx_usb_places_sup:start_mint/1`,
  [design-usb.md](design-usb.md#hid-reaches-the-display)): every USB domain's mint names its service
  `usb_input`, written at the mint's start, so a manifest with two USB domains that feed one display cannot
  give each its own service row. Name the service from the manifest, as the display's own service name
  reaches the display domain. A domain with two controllers is not affected: it runs one set of places and
  one mint, and its controllers share the eight input numbers.
* [Medium] USB, the boot mouse's transfer length (`erx_hid_core:plan/2`, `erx_usb_hid`;
  [design-usb.md](design-usb.md#from-reports-to-records)): in the boot protocol the transfer is the boot
  layout's 3 bytes; a boot mouse that sends longer boot reports (unverified: whether HID 1.11, Appendix B.2,
  lets bytes from 3 on be device-specific) babbles on the shorter transfer, halts its pipe and ends the
  function. Check B.2 and, if so, size boot transfers to the endpoint's packet size, at most
  `hid_input_report_max`.
* [Low] USB, a HID interface whose report-descriptor read always times out (`erx_usb_hid`,
  `erx_usb_bus_core`): a timeout counts toward `usb_function_restarts_max`, so a non-boot interface that times
  out every time is restarted to the limit and then the whole device is given up, a composite keyboard's
  working interface with it. Fails safe (replugging recovers it). If it shows up, end such an interface
  unusable once past the limit instead of detaching the device.
* [Medium] USB, a BOT function that cannot drive its interface (`erx_usb_bot_core`, the BOT function;
  [design-usb.md](design-usb.md#ports-hubs-and-devices-the-bus-core)): the bus core takes
  `{shutdown, {unusable, Reason}}` as a final end, but the BOT engine stops on a Get Max LUN answer above 15
  (`{error, {max_lun, Max}}`), which the design lists as a refusal like `no usable report`; unless the BOT
  function ends with the unusable shape, the core counts it, restarts it three times and gives up the
  whole device, a composite device's other functions with it. Say in the BOT section which of its stops end
  unusable (`max_lun`, `not direct access`, `block length`) and end the function so when it is built.
* [Medium] USB, the controller core's EP0 rules (`erx_xhci_core`, [design-usb.md](design-usb.md#the-controller-process)):
  three choices the design does not name. EP0's control requests wait in order in the core, one posted at a time, and
  a pipe that leaves `open` answers what waits on it as a post (`set_pipe/3`), so one function's STALL on a composite
  device answers another's queued request, a pipe reset's CLEAR_FEATURE included, `{error, resetting}`, and that
  reset fails; keeping the queue across EP0's own reset would avoid it. When EP0's reset after a halt fails, the halted
  request is answered with its own result and EP0 stays `halted`, against "never a reason the pipe stays unusable"; the
  abort's rule (fail the controller) may fit better. A NIF refusal of a transfer reaches the caller raw as
  `{error, full}`, an answer `erx_usb_pipe` does not list. Decide each in the design and pin it in the cases.
* [Medium] USB, the controller core's exploration (`test/erlang/erx_xhci_core_tests.erl`): at most one caller's post
  per pipe, so a second bulk transfer left on a halted ring is never explored; the `stopped` answers of a restarted
  ring always precede the command's completion, an order the design does not fix; answer contents are not checked
  against what the model delivered; no invariant catches EP0 left halted after a stall (only the trace case does);
  and bus commands never share the command queue with resets.
* [Medium] USB, a queue's state for `reset_pipe` (`erx_xhci_core`, the device NIF;
  [design-usb.md](design-usb.md#the-controller-process)): the core plans a reset from the queue's state as the
  NIF reports it, asking with the action `{queue_state, Pipe}` and taking the answer `{queue_state, Pipe, Report}`
  (`idle`, `busy`, `stopped` or `halted`), but the NIF's interface names no call that reports a queue's state. Add
  one to the device NIF, or derive the state in the core from what it posted and what completed, and say which in
  the design.
* [Medium] USB, a request to a hub's EP0 that is in its own reset (`erx_xhci_core`,
  [design-usb.md](design-usb.md#the-controller-process)): an internal request is posted as any other and
  answered `{error, resetting}` or `{error, halted}` at once, so an abort's CLEAR_TT_BUFFER behind a hub whose EP0 is
  being reset after a stall fails the controller, and a failed address is answered `{error, {tt_clear, resetting}}`,
  which detaches the hub. Waiting for the hub's EP0 to open, within the request's deadline, would avoid both; decide
  it with the EP0 rules above.
* [Medium] USB, the controller core's exploration of slot reuse (`erx_xhci_core`, `test/erlang/erx_xhci_core_tests.erl`):
  the pipe world explores one device and the address world one failed address, neither enabling a freed slot
  again nor detaching the hub, so the interleavings where a slot's old answers meet its next device are covered
  only by single traces (a reset step answered after the slot's reuse, a detached reference left bound). Add a
  second device enabled at the freed slot with the same endpoint, and the hub's detach, as world events.
* [Low] USB, the translator's clear names its hub by slot (`erx_xhci_core`, [design-usb.md](design-usb.md#the-controller-process)):
  a failed address's CLEAR_TT_BUFFER and a reset's are posted on `{HubSlot, EP0}`. That a detached hub's slot is not
  given to another device first rests on the order of the command queue, and in one order (the hub detached while
  the address is in flight, an Enable Slot queued before the address fails) only on the new device's EP0 not yet
  existing when the clear is posted. Naming the hub by its reference, resolved when the clear is posted, would
  make it hold by construction.
* [Medium] USB, the bus core and the controller core (`erx_usb_bus_core`, [design-usb.md](design-usb.md#ports-hubs-and-devices-the-bus-core)):
  the code differs from the design in two places. A detach while Address Device is in flight releases the
  address-zero turn, which the code derives from the port's state alone, before the controller answers the command,
  so the next port's reset can start while the detached device's address is still being set; the design holds the
  turn with the one Address Device sent and not yet answered, set only by the bus core's request-making function
  and cleared only by its answer, which is never dropped as stale, and has the controller answer every Address
  Device (`{error, gone}` when still unposted at the detach) with the failed address's Disable Slot being the
  teardown's. And the code has no case for `{error, {tt_clear, R}}`: `value/1` throws it as any refusal of the
  `addressing` step (`erx_usb_bus_core.erl:337-339`, `:386-388`), giving up the addressed device's own port, where
  the design detaches the translator's hub, whether or not the addressed device is still
  attached ([The controller process](design-usb.md#the-controller-process), "A failed address"). Bring both
  to the design, with the seeded faults its Verification table names.
* [Medium] USB, the bus core's re-read after clears (`erx_usb_bus_core`, [design-usb.md](design-usb.md#hubs)):
  a read that saw changes queues its port again until a read sees none, and `handled` waits for an empty queue, so
  on an external hub a port whose change bits set again faster than one clear and read (a device toggling its
  pull-up) holds back the hub's next report while it lasts: a sibling port's unplug or plug goes unseen until it
  stops, and the hub's EP0 carries reads and clears back to back. The root hub is not affected. Two ways out:
  answer `handled` once every target the report named has been read once since it, re-reads going on in the queue;
  or, as FreeBSD bounds it (`usb_hub.c:616-637`, one clear and one fresh read), leave the changes a re-read sees
  latched at an external hub for its next report.
* [Medium] USB, the bus core's enumeration (`erx_usb_bus_core`, [design-usb.md](design-usb.md#ports-hubs-and-devices-the-bus-core)):
  step 3, the language table and the manufacturer, product and serial strings, is not run, so a device's
  inspection record has no strings, and a reattach ([Reattach](design-usb.md#reattach)) compares the speed and
  the device and configuration descriptors but no serial: a stick of the same model answering a port reset
  with another serial takes its functions' runs and counted ends over, though no medium (each is found
  afresh). A failure there fails nothing, so adding it is a step between `device` and `config_head` with the
  strings kept on the device and the serial added to `identified/3`'s parts.
* [Medium] USB, the bus core's enumeration tests (`test/erlang/erx_usb_bus_core_tests.erl`): no case reaches a
  multi-TT hub (SET_INTERFACE's setup bytes, `multi_tt => true` in Configure Endpoint, `multi => true` in a
  child's translator), a refused `bMaxPacketSize0`, a SuperSpeed hub-class device or a malformed descriptor
  answer; add a multi-TT hub kind and targeted cases, with seeds for the EP0 bound loosened and SET_INTERFACE's
  fields swapped. A full-speed hub gets hub fields and possibly the MTT flag, which FreeBSD
  sets only at high speed (`controller/xhci.c:2662-2690`).
* [Medium] USB, the bus core's exploration reduction (`test/erlang/erx_usb_bus_core_tests.erl`, `taken_alone/2`):
  the answer choices/1 takes alone is chosen from the model's world, and its independence from every other choice is
  argued from what `enumerated/6`, `configured/3` and `settle/3` do, not checked. A step that fails a device on a
  well-formed answer (the refused `bMaxPacketSize0` or malformed-descriptor kinds above) or a deadline on a step after
  the settle would break the argument silently. Check it instead: in `follow/2`, assert for every answer taken alone
  that its actions are only the device's next request, its `start` or its new hub's `power_on`, with the deadline
  unchanged and no detach.
* [Medium] USB, the bus core's seeded depths (`test/host/erx_usb_bus_core_test.rb`): each exploration seed names a
  depth that must lie within one of the test module's `?DEPTHS`, and nothing checks that; export the depths and have
  the host test assert it, so dropping a depth from the module cannot leave a seed caught only by its own run.
* [Low] USB, the bus core's exploration (`test/erlang/erx_usb_bus_core_tests.erl`): the simulated bus never ends a
  reset with the port disabled, never presents a low-speed device or a root port speed the controller cannot run,
  so `{disabled, reset_disabled}` and `unsupported_speed` are reached by no case, and it checks no route or
  translator parameter of Address Device. With one external hub it cannot reach a hub given up while a port below it holds the
  turn and another hub could reset; `a_hub_given_up_keeps_its_childs_turn_test` covers that case alone.
* [Medium] USB, the TRB ring form's contexts, settled from the xHCI specification before the board pass: a non-EP0
  control endpoint takes index
  2n + 1 (xHCI 4.5.1).
* [Low] USB, a USB 3 root port after a disable (`erx_xhci_core`, port_operation/2): writing PORTSC's PED to disable a
  USB 3 port leaves it in the Disabled link state, which leaves only through a PLS write of RxDetect with LWS set
  (xHCI 1.2, 5.4.8, p. 406); the core writes no PLS, so the port stays dead until the controller restarts. Nor does
  the core issue a warm reset (WPR) for a port in SS.Inactive, so such a port also waits for a restart.
* [Medium] USB, events left after a bounded interrupt pass (`erx_xhci_core`, drained/2; design-usb.md, "Completing"):
  a pass that stops at `xhci_events_per_interrupt` acknowledges the line with events still on the ring, which a next
  pass reads only if the controller raises the interrupt again. FreeBSD gets that by writing ERDP with its busy bit
  (EHB) set (xhci.c:1191-1195); the TRB ring form's `complete/2` must publish ERDP the same way, stated in its design
  with the xHCI section that requires it (not yet read) and covered by the model controller's test.
* [Low] USB, the TRB ring form's design text (design-usb.md, "Two rules every ring keeps, on every controller"): it says a transfer that
  continues past the link sets the link's chain bit, but each control stage is a TD of one TRB (xHCI 4.11.2.2), so no
  TD of the form spans the link and the sequencer never sets it. design-device-dma.md's refusals list no answer for a command refused while another is
  in flight or for want of a free block (`ERX_DEVICE_TRB_REFUSE_FULL`), nor for a post on a queue the command in
  flight holds (`ERX_DEVICE_TRB_REFUSE_HALTED`).
* [Medium] USB, the BOT function's test gaps (`erx_usb_bot`, [design-usb.md](design-usb.md#the-bot-engine)): `unit/2` has no host
  test of its own, and the model stick covers no removable medium change, UNIT ATTENTION, READ CAPACITY(16), ILLEGAL REQUEST
  readiness or READ(16).

## Planned features

* [Low] USB, DWC2 on QEMU `raspi4b` ([design-usb.md](design-usb.md#dwc2)): `erx_dwc2`, a
  programmed-I/O host driver for the model's DWC2 beside `erx_xhci` under the same USB core, for low- and
  full-speed devices with control, bulk and interrupt transfers. It serves QEMU `raspi4b` alone, since a real
  Pi 4's DWC2 is the USB-C power connector's, so it comes after Track U's parts
  ([plan.md](plan.md#track-u-usb)); its design keeps the three rules the USB design records.
* [Medium] USB on the Raspberry Pi 4 (`config/manifest/raspi4b-development.txt`,
  [design-usb.md](design-usb.md#who-holds-a-controller); [plan.md](plan.md#track-u-usb), part (c)): a USB keyboard
  works on the board through the BCM2711 bridge driver, the VL805 and `erx_xhci`. Still open: the PCIe domain's
  25 MiB is QEMU virt's measurement and the USB domain's 32 MiB and the media domain's 25 MiB and 50 mcpu are
  measured nowhere, so measure all three on the board; a stick's FAT volume read at `/media/disk0/s1` is not yet
  seen on the board (the scratch stick's FAT32 volume probed as `fat` and mounted read-only for its dirty flag,
  and listing it answered `eio`, its first FAT's sector 0 being wrong as the write item above says; a clean
  volume needs writes that land right, or a stick written on a host); the stick reads at 5.7 MB/s in 1 MiB
  reads and 221 random 4 KiB reads a second (p50 4.5 ms), slow for a USB stick, so look at how a 1 MiB read
  is split into transfers;
  the VL805's line against the bridge's `interrupt-map` is not checked at boot (see "a closed place's line against
  the tree" in [todo-liberx.md](todo-liberx.md)); the controller's level-line handling is host-tested
  (`a_level_line_neither_storms_nor_loses_an_event_test`) and not yet seen under load on the board; the
  stick's check (the `medium LUN L ready` line, which the board shows), and the board checklist of design-usb.md's
  [QEMU suites](design-usb.md#qemu-suites) section, its non-coherent DMA steps among them, are still to be
  added to the guide's Pi 4 checks ([raspberry-pi-4.md](guide/raspberry-pi-4.md)).
* [Low] USB, SuperSpeed hubs ([design-usb.md](design-usb.md#outside-this-design)): the bus core gives up a
  hub at SuperSpeed at its device descriptor (`superspeed_hub`), and no device behind it runs at SuperSpeed. Driving one is a
  design of its own, with the VL805's bulk-out burst quirk for mass storage behind such a hub that the design lists
  beside it.
* [Medium] USB, the `usb` QEMU suite's sector cases (`tools/lib/erx/usb_boot.rb`;
  [design-usb.md](design-usb.md#mass-storage-reaches-the-file-servers)): they read a medium's transport, since
  nothing holds a drive's window before the media domain asks its grant for it (step 4 of the drives item in
  [todo-storage.md](todo-storage.md)). Move them to the media domain's walk of the drive once it serves media,
  and add a case that the medium is named `disk0`.
* [Medium] USB, `abi/inspection.txt` ([design-usb.md](design-usb.md#failure-handling)): no `usb` kind. Declare
  `[usb, Controller]`, `[usb, Controller, ports, Route]`, `[usb, Controller, devices, Route]` and the other paths
  Failure handling lists, shown under `/proc/usb`, with the controller and bus processes that report them. The
  design leaves open the reporter category of a top-level path a configured domain other than the system domain
  reports (the schema's `service` and `runtime` do not fit as declared), the key types of `Controller` and
  `Route`, and the shape of a device's functions, each a kind with an input number or a drive, which the schema's
  types have no alternative for. Without these paths a device that never enumerates leaves no trace: the USB
  domain logs a medium only once it is ready, and nothing for a controller with no ports up or a port whose
  device never answers, so on the Raspberry Pi 4 a dead stick showed only as silence after the PCIe lines and
  `medium none` at `/media/disk0/status`, which a stalled controller, a lost grant or a regression would show
  the same way. The paths must show each controller's state, each port's connect and link state, and each
  device's enumeration result and units, so `cat /proc/usb/...` tells those cases apart.
* [Medium] USB, `docs/design-usb.md` ([The TRB ring form](design-usb.md#the-trb-ring-form)): the design names
  no Erlang call for a queue's state, which `reset_pipe` and `erx_xhci_core` need, nor `complete/2`'s second
  argument or `negotiate/2`'s wanted value and answer for the TRB form. `erx_xhci` assumes
  `erx_device:queue_state(Dev, {Slot, Dci})` answering `idle`, `busy`, `stopped` or `halted`,
  `complete(Dev, events)` and `negotiate(Dev, 0)` answering `{ok, _}`, all in its section "The device NIF's TRB
  ring form"; state the NIF's shapes in the design and make that section match. Neither design document states
  that a register array's `{Name, Index}` counts from 0, which `erx_xhci`'s register mapping assumes.
* [Low] USB, `test/erlang/erx_xhci_tests.erl`: a case that runs past 1 s after its controller's install meets the
  core's status read of `USBSTS` where it expects another call; the cases finish in milliseconds, but a loaded host
  could make one flake. A failed case also leaves its controller waiting on the stand-in.
* [Medium] USB, `tools/lib/erx/chokepoint_rules/device.rb` ([design-usb.md](design-usb.md#the-block-transport)):
  nothing names `erx_blk_write` as the one caller of `erx_usb_pipe:bulk_out/3`. Add it, with a seeded violation.
* [Low] USB, `abi/formats/evdev.txt` ([design-usb.md](design-usb.md#the-usage-table)): the key codes FreeBSD's
  `evdev_usb_scancodes` maps that the file lacks (keypad keys, F13 to F24, `KEY_102ND`, `KEY_COMPOSE` and the others).
  Add them, since the file holds every code erXos reads.
