# TODO: Bluetooth

Open work on the Bluetooth host and controller, GATT and the security manager. The index, with the rules for items, is [TODO.md](../TODO.md):
each item has a `[Severity]` tag and a component pointer, and a closed item is deleted.

## Bugs by subsystem

* [Low] Bluetooth, `abi/formats/bluetooth.txt` and `erx_bt_adv`: `bt_ad_flags_octets` is declared
  by hand rather than derived from the Flags structure `erx_bt_adv` builds, and `erx_bt_adv` does
  not use it, so the manifest check's count and the builder agree only by the group test.
* [Low] Bluetooth, `erlang/apps/erx_bt_client/src/erx_gatt.erl`: the attribute value bound is the
  literal 512 rather than an ABI limit; the client fuzz target's third seeded fault is anchored on
  that text and moves with it.
* [Low] fuzz drivers (`tools/fuzz/*.rb`): about ten drivers each declare their own `Fault` record;
  one shared definition would do.
* [Medium] bluetooth, a facet that ends during the attach wait skips the successor wait
  (`erlang/apps/erx_bt_client/src/erx_gatt_service.erl`, `handle_continue`): the attach runs before the facet
  monitor's `DOWN` can be read, so a facet that ends while attach asks again exits the handler with the call's
  exit, not through `erx_facets:await(ble, Facet, infinity)`; if `await` then answers the dead facet, restarts can
  spin to the supervisor's intensity (inferred from the code, not run). Fix: on the call's exit, take the
  monitor's `DOWN` and wait for the successor as `handle_info` does, with a host case whose facet ends mid-wait.
* [Medium] Bluetooth client, `erx_gatt_service` (`erlang/apps/erx_bt_client/src/erx_gatt_service.erl`
  `handle_continue/2`): an attach the facet answers `{error, unavailable}`, as `erx_ble_facet` does while
  the domain has no registry (`forward/4`), stops the handler, and its supervisor's restarts, each
  refused the same way within milliseconds, spend its intensity and end the app. That is a give-up under
  docs/design-recovery.md ("Every reset is paced, never counted to a give-up"): `erx_bt_sup` starts the
  registry first, so a running stack answers, but a facet asked before `erx_bt_sup` starts, or after
  its registry ends and before the domain does, still answers `unavailable`.
  Retry an `unavailable` attach, paced, until the facet's end.
* [Medium] Bluetooth, `erx_bt_line_tx` and `erx_bt_host_sup` (`erlang/apps/erx_bt/src/`): the line's
  writer ends at its first failed write of `data` or `ctl` within milliseconds of its start, and nothing
  holds it, so a controller that never answers, as on QEMU's `raspi4b` model, which has no Bluetooth chip
  behind UART0, spends the host group's 5 restarts in 60 s in about half a second and ends the domain at
  each start. docs/design-recovery.md, "A driver lives at least its hold" and the Bluetooth table, asks
  for the group's restart to be held; give the controller group a hold, as `erx_net_driver` has, and
  derive the supervisor's intensity from it.
* [Medium] bleuart, `erx_bleuart` (`erlang/apps/erx_bleuart/src/erx_bleuart.erl:10-12`) and the start
  rows (`erlang/apps/erx_starter/src/erx_starter_row.erl:29-33`): `erx_gatt_serial`'s attach answered
  `unavailable` while the Bluetooth domain restarts ends `nus`'s handler, which ends the permanent
  application and its session, and the start row past its intensity is a row that is down
  (`erx_starter_sup.erl:38-40`). docs/design-recovery.md, "Services that listen", has a facet's client follow
  the facet's successor; either the handler waits for the registry or start rows are paced as configured
  domains are (`erx_domain_core:restart/5`).
* [Low] Bluetooth tests, `erx_bt_group_test.rb` (test/erlang/erx_bt_group_tests.erl): the seeded fault for
  `a_link_held_at_its_start_is_cut_at_its_backlog_test` once passed instead of failing under a host loaded by parallel
  QEMU runs, then failed as expected when rerun alone, so the case depends on timing.
  The step that depends on timing has not been found; fix it so the seed fails on any host.

* [Low] bluetooth, one line keeper by construction (`erlang/apps/erx_uart/src/erx_uart_sup.erl` `members/0`):
  `erx_facet:serve/2` replaces an earlier name, so two line keepers would silently leave `line` to the last started. `members/0`
  refuses two line records of one peripheral but takes a pl011 and a virtio_mmio line record together; only `check_line_grants`'
  one-grant limit, the root's record for the granted device alone and `check_serial_devices` keep it to one. Refuse more than one
  line record across both peripherals.
* [Low] bluetooth suite, the domain's memory (`tools/lib/erx/bt_domain.rb` `MEMORY`): 32 MiB is unmeasured. Measure it at rest as
  `PcieDomain`'s memory note does (`MediumBoot::Footprint`) and size the row from that.
* [Low] bluetooth suite, the two unverified QEMU facts (docs/design-bluetooth.md, "Sources"): whether bytes arriving with no
  receive buffer posted are held or dropped, and whether a device reset drops what the chardev holds. A stand-in controller that
  writes before the driver's start and across a `reset` settles them.
* [Low] bluetooth suite, the controllers' log has no size bound (`BtDomain::Controllers`): the DEBUG log records every HCI
  packet until the deadline.

* [Low] bluetooth suite, the app cell (`BtDomain::Run#app_boot`): a third copy of the medium boot of
  `Kiosk::Run#boot` and `MediumBoot::Run`, without the boot value's checkpoint those insert
  (`MediumBoot.boot_value_checkpoint`); fold the three into one MediumBoot helper. Also: nothing at the landing
  gate packs `examples/echo` through the SDK (`erx_app_build_test.rb` packs the dashboard alone), so a call the
  SDK does not make public fails only in this suite; the design's two-package rows (`echo_a`, `echo_b`, the `cp`
  install) wait for the run-time install; `Manifest::Edit.offering` writes `gatt` for any service, though only
  `ble` takes one; design-packaging.md "Examples" does not list the echo.
* [Medium] bluetooth, the serial service's send path (`erlang/apps/erx_bt_client/src/erx_gatt_serial.erl`; review
  of bt-nus): `send/2` runs in the handler, so a write waits behind a send's busy retries (every 5 ms, up to
  `bt_handler_timeout_ms`, against design-system.md's rule that no waiter looks again on a timer), and a write
  the registry already answered Unlikely Error is still handed to the owner when read; a partial send does not
  say how much was sent; the piece size `Mtu - 3` is not bounded by `tx`'s declared maximum (equal today, 244,
  by coincidence of `bt_acl_rx_max`), since `erx_gatt_service` drops the attach table. Settle in the design: the
  link holding a notification until its queue has room, a deferred write answer in `erx_gatt_service`, and
  `send/2` answering what it left unsent.
* [Medium] bluetooth, a handler started while its session holds a dead `ble` facet (`erx_gatt_service`):
  `erx_facets:await(ble, none, infinity)` answers the dead facet at once, and the attach fails `noproc`.
* [Medium] bluetooth, `forget all` over a newest file that cannot be opened or read (`erx_bt_state_file:get/1`,
  `erx_bt_store` `forget_all/1`): `get` answers `unavailable`, so `forget all` answers `eio` and the store
  recovers, paced, for as long as the file fails; a file that fails for good (a bad block, a planted
  directory) leaves pairing refused until the file is removed by hand. `get` could carry the listing's
  generation with `unavailable` so `forget all` writes above it.
* [Medium] bluetooth, the store's recovery reads run in the store process (`erx_bt_store` `recover/2`):
  against storage that is installed but silent each paced read holds the store up to `bt_store_timeout_ms`,
  so a link that starts then may meet `resolve/1`'s 5 s and end (the phone reconnects), and a request
  queued behind it waits that read too. Take the recovery read's answer in `handle_info` instead.
* [Low] bluetooth, every unanswered recovery read logs `bt_state_unavailable` (`erx_bt_store` `read/2`):
  at the 30 s cap about 2,900 records a day while storage is down. Log at the start of a recovery and at
  its end only.
* [Low] bluetooth, the release store's grant name (`erx_bt_store:start_link/0`): the store awaits the
  `bt_state` facet; the release store over the vault's `{state, "bt"}` facet needs the name it awaits.


## Security residuals

* [Medium] bluetooth, a link's events reach every app's handler (`erlang/apps/erx_bt/src/erx_gatt_registry.erl`,
  `to_handlers/2` and the replay at `attach`; docs/design-bluetooth.md "A service belongs to its handler"): every
  attached handler, of every service and so of every app the manifest grants `ble`, hears each link's
  `connected`, with the phone's address and whether it is bonded, its `mtu` and its `disconnected`, so an app learns
  which phones come and go, and when, though they never use its service: an information flow across apps the
  grants do not state. The design should deliver a link's events only to the handlers of the services that link
  uses, a link using a service from its first request that reaches one of the service's attributes (a read, a
  write, a subscription), with `connected` and the MTU replayed to that handler then, so a handler hears only the
  phones that talk to it.
* [Medium] bluetooth, ACL packets on the line at a disconnection (`erlang/apps/erx_bt/src/erx_bt_hci_core.erl`,
  the Disconnection Complete clause of `event/2`; docs/design-bluetooth.md "Commands and data credits"): a
  Disconnection Complete drops the handle's packets still waiting for the writer and its disconnect, but the packet
  the writer holds, and packets written that the controller has not yet read, are already on the line; if the
  controller has given the handle to a new peer by the time it reads them, they reach the new link. (A disconnect
  handed to the writer and unanswered cannot: a connection on its handle ends the controller process.) The link
  slice cannot narrow it: the link's envelope already ties every request to its connection inside the host, and
  below the core an ACL packet carries only its Connection_Handle and flags (Core 6.3 Vol 4 Part E, 5.4.2). The
  window rests on the controller: Part E 5.3 asks it to give a new connection an unused handle, or the least
  recently used, and not to reuse one while anything tied to it may still exist. Narrowing it on the host needs a
  mechanism the design does not name, such as a fence: on H4, where commands and ACL packets share one byte stream,
  the answer to the first command written after a handle's last packet would show the controller has read the packet
  (unverified: HCI orders neither path against the other; a probe settles it), and a connection on the handle before
  that answer ends the controller process. Even that cannot close it, since the controller may give the handle a new
  peer before it reports the connection. Question for the design: rely on Part E 5.3 and check the board's
  controller's handle reuse with a probe, or add such a fence. A cheap narrowing for host-initiated disconnects
  alone: refuse a link's packets once its handle's disconnect is asked.
* [Medium] bluetooth, what makes a domain the Bluetooth domain (`tools/lib/erx/manifest.rb`,
  `check_bluetooth_domains`; docs/design-bluetooth.md "The Bluetooth domain"): the manifest check holds a domain to
  the Bluetooth allow-list, and a grant of its control tree to its store, only where the domain serves a `ble`
  service, so a manifest whose Bluetooth domain drops its `ble` rows (the service, its grants and `bt_state`) keeps
  the controller's line, its `bluetooth` tree and any other facet, and a grant of that tree passes without a store.
  The role needs a mark the domain cannot drop: the release it runs, the `bluetooth` tree it serves under a
  well-known name, or the `line` grant if the line interface stays the controller's alone (it is not today: the
  boot manifest tests grant a line to a domain that holds a window).
* [Low] bluetooth, a forgotten bond's keys can stay on the development store's medium (`erx_bt_state_file`):
  until the next successful put, a late put that landed below the newest, or a lower file a deletion missed,
  keeps a forgotten bond's keys on the medium (the store asks 0600 in a 0700 directory, which F2FS keeps through `setattr`), though never read.
* [High] bluetooth, security residual that blocks the release store: the vault's state slot takes no generation
  (docs/design-system.md "State slots"; docs/design-bluetooth.md "Bonds and the store"): the store's seam is
  `put(Generation, Blob)` and `get() -> {ok, Generation, Blob | none}`, so a put cut off by its deadline that
  completes after a later one never wins, but the state slot's `put(Blob)` replaces the blob whatever arrives last,
  which brings a forgotten bond back. Give the slot a generation in design-system.md: a put not strictly above the
  kept generation is refused, and a get reflects every put the domain sent before it.
* [Low] bluetooth, a late put after a store restart rests on the worker's blocking (`erx_bt_store`'s backend
  worker; docs/design-bluetooth.md "Bonds and the store"): that a dying store's worker sends at most one more
  request once the store's exit signal is in its queue holds because the BEAM handles the kill at the worker's next
  receive and its file calls block one at a time, not by construction; an old worker's create and rename both
  after the new store's listing would land above it.
* [Low] bluetooth, the reconnection's Security Request against the specification (`erx_bt_link_core`'s
  `security_request/3`; docs/design-bluetooth.md "Reconnection"): whether sending a Security Request starts the
  Security Manager Timer (Core 6.3 Vol 3 Part H, 3.4) is unread, so the link starts none and a phone that never
  answers is simply left as it is. Read 3.4 and 3.6.7 and pin the request against the Bumble test peer. The
  request is queued droppable, as SMP's other frames are, and never retried, so a queue full of notifications'
  frames at that moment loses it; the design does not say whether it must be kept.
* [Low] bluetooth, the codecs compared with Bumble (`test/host/erx_bt_bumble_test.rb`; docs/design-bluetooth.md
  "Fuzz targets"): the corpus is one hand-written frame per PDU, event and signaling code with its one-octet cut
  and extension, and the 256 ATT opcodes, not the fuzz targets' corpus the design names. The fuzz targets
  (`test/erlang/erx_bt_att_fuzz.erl`, `_smp_`, `_hci_`, `_link_`) make their frames at random inside
  unexported generators and keep no seed files; feeding the comparison from them needs those generators
  exported and seeded the same on both sides.
* [Low] bluetooth, octets past an HCI event's parameters (`erx_hci:event/2`, `return/2`; `test/bt/differences.txt`):
  erx_hci matches each event and bring-up return against its layout whole, so a controller that appends a
  parameter stops the HCI core (`erx_bt_hci_core`) where Bumble ignores it. Core 6.3 Vol 4 Part E, 5.4.4 gives
  each event a specific number of parameters; whether a host must refuse or ignore octets past them was not
  found. Settle it from the specification before the board run, and change erx_hci or the entry's reason.
* [Low] bluetooth, the Bumble environment's packages (`tools/lib/erx/bumble.rb`): pyee, typing_extensions and
  click are pinned; `apps/gatt_dump.py` and `apps/scan.py`, which stages 1 and 2 of the hosted suite name, are
  not yet run by any cell, so their imports beyond these are unchecked until the first of them is.
* [Low] bluetooth, the GATT declarations' smaller gaps (`Erx::GattDecl`, `erx_gatt_db`): the one level of a
  Client Characteristic Configuration rests on the generator's refusal of `notify` and `indicate` at different
  levels, not on `erx_gatt_db:service()`, which could carry one `subscribe` level instead (the registry's
  `limits()` reads the same `access` map); the names `gap` and `gatt` are written both in `erx_gatt_db` and in
  the generator's `RESERVED_NAMES` (naming the table's own services outside the declarations' lower-case
  names would delete the list, but the bond store's `erx_bt_state:name/1` admits only lower-case names); the
  blocks 0x2800-0x28ff and 0x2900-0x29ff the generator refuses as GATT's attribute types are unverified
  against Assigned Numbers; and a
  characteristic may notify at a weaker level than it is read at (`read authenticated notify open`), which the
  design neither refuses nor states.
* [Low] bluetooth, the ATT server's smaller gaps (`erx_gatt_server`, `erx_gatt_db`, `erx_att`): Execute Write
  joins parts from an empty value, so a client rewriting the tail of an existing value gets Invalid Offset (ATT
  3.4.6.3 measures from the current value); a second `indicate` in flight answers `busy`, which the facet's
  table lists only for notifications, so the link must queue indications or the design list `busy` (a
  reconnection's Service Changed in flight makes a handler's first indication `busy` too); the Bluetooth
  Base UUID in `erx_att:uuid128/1` and in the GATT declarations' generator (`Erx::GattDecl::BASE_UUID`) is
  Bumble's, unverified against Vol 3 Part B 2.5.1, and the case that uses it is circular; the bearer exploration checks response counts but not
  which request a response answers, and the ATT fuzz target runs at security `none` and checks at most one
  answer rather than exactly one.

## Planned features

* [Medium] bluetooth, the suite's peers copy one another (`test/bt/peer/{serial,bleuart,gatt}_peer.py`): `Failed`,
  `advertiser` and `Stream` are copied, and `serial_peer.py` hard-codes nus's UUIDs that `gatt_peer.py` takes from
  abi/gatt through the harness. `Bumble::Environment#argv` runs each peer with `-I`, so no shared module under
  `test/bt/peer` can be imported. Fold the serial row into `gatt_peer.py` (exchange already writes and reads back),
  or let the environment import one shared peer module. Also: the reset row (stage 1's scan after the controller
  process is killed) has no seeded fault and shows only a new controller process's bring-up, not that the controller
  itself was reset; a peer that waits for advertising to stop and start again would show it.
* [Low] bluetooth, the exchange check's indication has no seeded fault (`test/bt/peer/gatt_peer.py` `indication`,
  docs/design-bluetooth.md, "The exchange check"): the stage 2 row's one seeded fault is the queued second request.
  Seed `erx_bt_link_core` answering an indication's caller before the phone's confirmation, with a peer that
  withholds the confirmation for the hold, and confirm the write's answer then fails the stage.
* [Medium] bluetooth suite, the stage 4 rows no cell runs (docs/design-bluetooth.md, "On QEMU against Bumble"): the
  pairing cell runs the display, nodisplay and reconnection rows, the refusal rows (no window open, Secure
  Connections off, already bonded, a wrong passkey then Repeated Attempts) and the forget and copier rows. The bond's
  name row (`erx_gatt_echo_test` logging each `connected`, the peer after its pairing, after the domain's restart, and a
  copier with the first peer's address and an empty key store) and the subscription restored after the domain is
  killed at its Write Response both need the handler of `nus`, `erx_gatt_echo_test`, in the pairing cell, which is a
  medium boot: `ProductionImage#build_medium` carries no test domain's boot script as `build_test_image` does
  (`domains:`), so the cell needs a medium kind that carries one and the pairing manifest the echo domain's rows
  (`BtDomain::ECHO_ROWS`) with room for them. Each runs in the pairing cell's boot, after its rows, with its seeded
  fault.
* [Medium] bluetooth suite, the pairing cell's harness (`tools/lib/erx/bt_pair_peer.rb`, `BtPairPeer::Cells`): the
  hand-off from one row to the next lives in `after:` lambdas passed to `refused`, each finishing the last row's peer
  and starting the next's, and `refused` nearly duplicates `window` (a `waiting` step, a passkey step under display,
  an outcome step). Fix: one window builder that both take, its outcome's check a parameter, and one function that
  owns the sequence of rows and starts and finishes each row's peer, so no row's lambda knows the next row.
* [Low] bluetooth suite, the pairing peer's deadline (`BtPairPeer::SECONDS`, 900 s): the repeat peer stays connected
  across its failed window, the pairing wait and its second window, which a slow run (TCG, a loaded
  host) may stretch close to the deadline. Fix: derive the deadline from the steps the row's peer
  spans, or give a peer that spans several windows a deadline of its own.
* [Medium] bluetooth suite, the forget row's stranger (`BtPairPeer::Cells.forget`, `pair_peer.py --stranger`): it
  holds the forgotten bond's key store but never encrypts, so the row shows only that the address no longer resolves
  to a bond, not that `forget` took the key ("A confirmed `forget` takes the bond, its key and its id"); a key left
  behind after the bond's record goes would pass. Fix: the stranger answers erXos's Security Request with its kept
  key and must be refused, then reads; and the restart's reconnection checks the forgotten bond stays gone.
* [Medium] bluetooth, `bleuart`, root's shell over Nordic's UART service (docs/design-bluetooth.md, "The console";
  docs/design-login.md, build order 7): the `bleuart` release and `erx_bleuart` with its relay test, the login facet's
  `root_line`, `bleuart`'s holder row, the release-manifest refusal and `ble_grant`'s admission of a `start` row's
  template whose principal's `domains` quota is 1, its rows in the Raspberry Pi 4's development manifest and the
  Bluetooth suite's `-bleuart` cell (a scan shows the UART service, a central gets root's `% ` prompt, `echo` answers
  and `ps` lists no system process, `Ctrl-C` interrupts a `top`, a reconnection gets a new prompt and `ps` lists no
  more shells than before, after `service bleuart stop` a scan shows no UART service and after `service bleuart
  start` it shows it again) are built. Left: probe B-P7. bleuart's input is the master core's numbered input, so "a gap
  ends the shell" holds by construction once the tty checks the numbers (todo-shell.md, the input-loss event); until
  then it holds for the drops bleuart and the Bluetooth domain see. erx_gatt_serial drops a `subscribed` while its
  owner is behind, silently: a dropped `notify` leaves bleuart's output held while input still reaches root's shell;
  it should be a `serial_lost` too.
  The unlanded branch `login-8`, the phone console, is superseded and does not land.
* [Low] bluetooth, `bleuart` (`erx_bleuart_core`, the `ble` facet): after a loss of input or the shell's end the phone
  stays connected to no tty until it disconnects; a handler's `{disconnect, Conn}` on the `ble` facet would let
  `bleuart` drop the link.
* [Medium] bluetooth, inspection (docs/design-bluetooth.md, "Inspection"): `abi/inspection.txt` declares
  `/proc/bt`, its connections and bonds; `erx_bt_records` answers `[bt]` with its counters and the bonds, but
  `[bt, connections]` and the paths below it answer `{error, unsupported}`: a connection's number, the
  path's `bt_connection_id`, is not defined, since `Conn` is a reference. Define it (one choice: a number
  per incarnation from the counters array, handed to the link beside `Conn` at `link_up`) and collect each
  link's peer, bond, identity, level, MTU and subscriptions through a bounded call to the link.
* [Low] bluetooth, inspection (`abi/inspection.txt`, `bt_pair_failures`): the list's bound, 14, copies the number of
  `bt_pair_reason` members by hand; a fifteenth reason with every reason counted would fail the `[bt]` record
  whole (`{error, failed}`). Let the schema bound a list of an enum's tuples by that enum, or derive the number.
* [Medium] line service, inspection (docs/design-bluetooth.md, "Inspection"): the line service's line at the
  system domain's `/proc` (bytes each way, breaks, resets, `since` in monotonic seconds) is not declared in
  `abi/inspection.txt`; declare it with its prefixes `[devices]` and `[devices, Name]`, whose device record no
  collector gives yet,
  and move counters the line drivers write to the log, such as `erx_mini_uart`'s receive overruns
  (todo-drivers.md), onto it, at `[devices, Name, line]` as design-live.md's Paths table gives it.
* [Medium] bluetooth, the Pi 4's patch (docs/design-bluetooth.md "The bring-up", step 4, and "Decisions", 4):
  the Pi 4's development manifest names no patch, so its controller runs on the ROM alone, because no Pi 4 image
  carries `BCM4345C0.hcd` and the fetch step does not pin it; fetch and pack it into `erx_bt`'s `priv` directory of
  the Pi 4's images, with its license, and add `-erx_bt patch` and `-erx_bt patch_manufacturer` to the Bluetooth
  row of `config/manifest/raspi4b-development.txt`.
* [Medium] bluetooth, the line's service side (docs/design-bluetooth.md "The controller's line"): the keeper, `erx_line`,
  serves its tree's grants as the system domain's `line` service (`erx_facet:serve/2`, with its seeded fault in
  `test/host/erx_line_test.rb`), under the development manifest's `service line`, ungranted; the line grant's device is a
  UART or, on QEMU `virt`, `erx_virtio_console` over the line unit's `/virtio_mmio@a000e00`, and the Bluetooth suite runs the
  domain over it against Bumble. Still open: the one name `line` as a generated fact (`abi/services/line.txt`, as
  `packages_service` is in `abi/manifest.txt`; today a literal in the manifest check, the serve call, the facet-names check,
  `check_line_grants` and the grantee's mount `erx_ns:place/1`);
  the one-grant limit (`check_line_grants` in `tools/lib/erx/manifest.rb`
  accepts at most one `line` facet, since the design leaves open how the one process `erx_facet:serve/2` names reaches the
  tree of each grant when several grants name different UARTs; settle that and lift the limit); the root's names, which still
  say `line_uart` (`boot_manifest.c`) for what is now any line device's row; the driver's played-device cases (add cases over
  `test/erlang/stand_in/erx_device.erl` for input reaching the owner and the buffer posted again, a write answered only after
  its last buffer is back, and a broken queue stopping the driver).
  The Bluetooth domain and its grant stay out of QEMU virt's development manifest (docs/plan.md); the Raspberry Pi 4's
  board part runs the domain on UART0, where it has brought the controller up and advertised to a phone's scan.
  On the board a Mac connects and reconnects, and its log shows an MTU of 185 and GAP and GATT; blew
  (`tools/ble_board_check.rb`) discovers NUS and has a read of NUS RX refused (erxos-history, pi4/2026-11-23-ble-gatt, commit 6de9bf7). Still open on the board: the echo
  through decision 7's planned `bleuart` service (the serial item above); a NUS write
  and its notification answered by it; and pairing, which needs a characteristic that asks for encryption or a
  peer that starts pairing itself (whether macOS starts pairing only at an Insufficient Authentication answer is unverified, and blew has no
  pairing command).
* [Medium] bluetooth, the line device's record (`liberx/backend/core/boot_manifest.c`, `tools/lib/erx/manifest.rb`
  `check_serial_devices`): the `serial` kind row makes the root write a given record for every placed serial device,
  so rule serial-device-granted refuses an ungranted one by exclusion. Choosing the line's record by the grant's index
  from a line-kinds table (the PL011's and the virtio console's rows), as `line_kind` is chosen, would give an
  ungranted serial device no record and delete the rule, and would put the line's device-to-driver facts in one
  table instead of four (`line_kind`, `erx_uart_sup` `members/0` and `driver/2`, `check_line_device`,
  `physical_paths`). Also: `check_line_device` checks the role only, so a serial or UART row of a compatible no
  kind row has passes and gets no line (refuse a pair that is not a kind row); a serial device on a shared
  interrupt line never binds (no owner is started for it) and is not refused; no `boot_manifest_test.rb` case
  asserts the given `line virtio_mmio` record for a serial grant; the root's names still say `line_uart`.
* [Medium] bluetooth, line 153's owner is not held (`erlang/apps/erx/src/erx_irq_line.erl`, `start_owner/2`): the
  host link and the line trees live their hold and their supervisor's intensity is derived from it
  (`erx_uart_sup`), but a line group's owner that fails at every start exhausts the group's 3 restarts in 60 s,
  then `erx_uart_sup`'s, which stops the permanent `erx_uart` and resets the machine. Hold the owner as a driver
  (docs/design-recovery.md, "Restarts are paced") and derive the group's and the top's intensities from it.
* [Medium] recovery, the hold has two copies (`erlang/apps/erx_uart/src/erx_uart_sup.erl` `hold/1` and `starts_within/1`,
  `erlang/apps/erx_net/src/erx_net_driver.erl` `held_in/1` and `starts_within/1`): every held driver of
  docs/design-recovery.md, "Restarts are paced", would copy them again; fold them into one module of `erx` taking the
  hold, or state in the design why `erx_net`, usable outside erXos, keeps its own; `erx_net_driver`'s hold is a
  define, not the `limit` row the design asks for.
* [Low] system domain, `erx_domain_lib:configured/0` raises `badarg` when its NIF cannot allocate
  (`otp/erts/emulator/nifs/erxos/erx_domain_lib_nif.c`, `configured_nif`) instead of answering `{error, enomem}`, so
  `erx_uart_sup`'s one read of the line grants fails `erx_uart`'s start rather than leaving the line without its tree.
* [Medium] bluetooth, `erx_pl011`'s start effects (`run/3`, `discard/2`): `program/1`'s step lists are tested, but no
  test runs the steps over the device stand-in (`test/erlang/stand_in/erx_device.erl`), so a drain that ignores `RXFE`
  or its bound, or a step sent to the wrong register, passes; trace `keep` against the sequence it replaced and the
  drain's two stops. With it, [Low]: between a line driver's end and its fresh start, through a reset's off wait,
  and after a reset that fails, the UART keeps the old driver's `IMSC`, so a controller's bytes raise a line it shares with the host link with no
  driver to clear them; the old driver could mask it as it ends.
* [Medium] bluetooth, the line keeper's edge (`erlang/apps/erx_uart/src/erx_line.erl`): the core (`erx_line_core`)
  still holds the `erx_fs_waits` set, which sends each answer and monitors each grant itself, so the core is not
  pure, its exploration sees answers in the test's mailbox rather than as actions, and a grant's end (the set's
  `dropped`) is never explored; keep the set in the edge, as `erx_bt_fs` does, or give `erx_fs_waits` a form that
  returns its answers as actions. The exploration checks how a reset runs and that a reset's `ok` leaves the
  buffer empty, but not flush answers or the order of writes and resets, which only hand-picked cases cover; the reset waits for the old driver through the link the start makes rather
  than a monitor it takes; a driver's start runs inside the keeper's step, so it blocks the keeper while it programs
  the UART; and the heap bound's slack (`start_link/2`) is a round number, not derived from the grant's largest write.
* [Medium] bluetooth, `erx_bt_sup`'s restart intensity (`erlang/apps/erx_bt/src/erx_bt_sup.erl`;
  docs/design-bluetooth.md "Concurrency" and "Failure handling"): the design gives none, so OTP's default of
  one restart in 5 s applies; a controller group that exhausts its own 5 restarts in 60 s about every 30 s is
  restarted by `erx_bt_sup` each time, and the domain never ends as the failure table says. On the Raspberry Pi 4's
  development boot a controller that never answers is reset and power-cycled without end, two firmware requests
  each time on the device service's one worker, and a line tree's restart leaves `/line` answering `eio` until
  the next boot, since only a new grant recovers it. Making the group
  `significant` with `auto_shutdown => any_significant`, or a chosen intensity, settles it in the design first.
* [High] bluetooth, the `ble` facet's side in other domains (docs/design-bluetooth.md "The `ble` facet",
  "Declarations: `abi/gatt`"): `erx_ble_facet` admits a grantee's operations and forwards them to the registry,
  and the Bluetooth suite's echo domain uses it for `nus`. Whether the
  registry's monitor of a handler in another domain fires when that handler or its domain ends is unverified.
* [Medium] bluetooth, advertising payloads (docs/design-bluetooth.md "Advertising", "Declarations: `abi/gatt`"):
  designed, not built. `tools/lib/erx/gatt_decl.rb` reads no `data MAX` or `manufacturer COMPANY MAX`, `erx_bt_adv`
  builds no Service Data or Manufacturer Specific Data, and the facet has no `advertise` operation, so
  `check_ble_served` (`tools/lib/erx/manifest.rb`) fits only the Flags and the UUID lists and has no company
  identifier to refuse twice. The design's "advertising data one octet too long" case needs a payload: the Flags and
  UUID lists alone always take an odd count, so the manifest test pins 31 fitting and 33 refused.
* [High] bluetooth and packaging, an installed app's `ble` grant (docs/design-bluetooth.md "The `ble` facet", "Who
  holds `ble`"; docs/design-packaging.md "The `apps` row", "The declaration", "Admission", PK13): designed, partly built.
  Built: the `apps` row's `gatt` field and the app template's derived `ble` row (`tools/lib/erx/manifest.rb`,
  property 19 clause 1), the one template row `check_ble_grants` takes, step 6's refusal of `ble` as a need
  (`erx_pkg_manifest` reads no need of it, the packer refuses `needs ble`), the declaration's `gatt` field
  (`abi/formats/package.txt`, bounded by `service_ble_services_max`, which the generator derives from
  `abi/services/ble.txt`; the SDK packer; `erx_pkg_header`), steps 7 and 8 in the build's run over the
  `package` rows (`check_package_gatt`) and in admission (`erx_app_admit:admit/4`), whose `Held` the recovery
  derives from the packages it committed, in its order (`erx_pkg_plan`), the template's `ble` row as
  `erx_pkg_manifest` reads it, the record's `ble` (`erx_principal`) and the narrowing in
  `erx_domain_core:app_session/4`. Missing: `Held` at a run-time install and update, which wait for those paths
  (`erx_pkg_plan:install/3`); the `EPERM` and `EEXIST` closes;
  the recovery's publication without each app whose record it changes or whose package it no longer admits, before
  it registers (`erx_pkg_plan:recover/2`, PK7); a service's state as its handler's (docs/design-bluetooth.md "A
  service belongs to its handler"): the registry's `{handler, Service, Handler | none}` to every link and the
  values dropped at a handler's end (`erx_gatt_registry`), the handler a link's write carries and the link's reset
  at a change (`erx_bt_link_core`); the client modules' entries in the SDK's `public.txt`; the tests the designs pair with seeded faults,
  the Bluetooth suite's two-package cases among them.
  Unverified: that the end of a handler in another domain reaches the registry within `bt_attach_wait_ms`; the
  suite's removal and restart cases settle it.
* [Medium] bluetooth, what a handler hears (`erx_gatt_registry`; docs/design-bluetooth.md "The `ble` facet"):
  `write` and `subscribed` name the characteristic without its service, though a handler may handle several
  services whose characteristics share a name.
  Settle it in the design: the key in the events, or one service a handler.
