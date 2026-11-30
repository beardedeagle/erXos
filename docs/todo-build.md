# TODO: Build, tooling and tests

Open work on the build, the host tools, the test harnesses and the gates. The index, with the rules for items, is [TODO.md](../TODO.md):
each item has a `[Severity]` tag and a component pointer, and a closed item is deleted.

## Major initiatives

* [Medium] architecture: evaluate the remaining
  [simplification candidates](todo-simplification.md), recording for
  each the mechanism it removes, its cost and the evidence needed to adopt
  it: isolated parsing frontends, causal explanations in the inspector,
  and the open proposal
  on the scheduler's target configuration.
  Scheduled experiments live in the roadmap; these proposals do not
  silently replace established design decisions.
* [Medium] performance: measure the suspected costs on the
  [performance watch list](todo-performance.md), each with the
  workload it names, and remove each item once a recorded number settles
  it: the kernel's portable-code hash of large boot image files at first
  use, the eager FP switch, and Phase 1's one service thread.
* [Medium] benchmarks (`tools/erx bench g3`, [research-g3-baseline.md](research-g3-baseline.md)):
  repeat the G3 run for HVF and TCG on a quiet host, since the first run was
  taken at a load average of 44 to 55, and find why stock OTP on the host
  is slower than the guest at the same four operations under HVF.
* [High] benchmarks, the record and the comparison (`tools/lib/erx/bench*.rb`,
  [design-bench.md](design-bench.md#the-construction)): `Erx::BenchRecord` with its one writer and
  `Erx::BenchCompare` with its band and verdicts exist; still to build are the side-by-side table, FD32's
  predicate, the existing runners moved into declarations in `tools/lib/erx/benches/` and the chain of name tests
  in `tools/erx` deleted; and
  the three fixes of [Fixing the existing tools](design-bench.md#fixing-the-existing-tools) (`g3`'s TCG ratio,
  `otp-switch`'s observed switches, every runner's output under `build/bench`), with the guide's table in
  `docs/guide/tracing.md` brought to match. Tests: the remaining tool rows of design-bench.md's Verification,
  each with its seed. Open review point of the first slice: `slower` and `faster` are not yet held to a paired run.
* [High] benchmarks, `wake` ([design-bench.md](design-bench.md#1-wake-how-late-a-waiting-thread-runs)): the
  guest library of `test/guest/bench/` and the native bench guest `test/guest/native_bench/` with its runner
  `tools/lib/erx/native_bench.rb` exist: its root times `park-deadline`, the two wake handshakes and
  `trigger-take` on two executors of its group and prints their `BENCH` lines and the `CLOCK` line, and its
  build with `ERX_BENCH_SEED_LOST_WAKE` skips one wake; the `bench` suite boots and records the first, and
  `make check-native-seeds` fails unless the second loses its wake; `bench/erx_wake_bench.erl` times `erlang-timer` in the
  `xdomain` bench image. Still to build: the load cells, whose
  spinners are `native_task`'s program in new modes, which the landing matrix does not run yet.
* [Medium] benchmarks, the landing run's record (`tools/lib/erx/native_bench.rb` `Landing`,
  `tools/lib/erx/bench_record.rb`): a `not_run` or `rejected` cell the host makes carries zero counts and batch 1,
  which nobody observed, because `BenchRecord::Cell` requires both; the format should let such a cell carry none. The
  subject holds the compiler's path and the root's `-D` flags, not the compiler's version and the complete compile
  and link flags; the environment's `host_os` is Ruby's build target, not the host's OS version; a boot without a
  valid `CLOCK` line records `clock: {}`; the record has no `boot-1.qemu.log`; a replayed boot's `reused_from`
  names the gate store's log, not the history run that recorded it. `Landing#call` and the suite's notes have no
  test (a stub `Run` would cover the replay and the escaping), and the line fuzz
  target does not reach `BenchMeasurement.boot`. The pair `[0, cpus - 1]` is stated in `NativeBench.asked` and in
  the guest's choice of executor CPU; `tools/lib/erx/bench.rb`'s load average is a third reader beside
  `QemuGate.one_minute_load`.
* [Medium] benchmarks, the native bench guest's handshake (`test/guest/native_bench/guest.c`): any `ERX_OK` from
  B's park is taken as A's poke, which holds only while nothing else moves the group's epochs; A should
  publish the poke's number and B re-park until it sees it. The executors run fixed scripts that must match the
  root's order, so a lost wake in `wake-same-cpu` leaves `trigger-take` not run; the root should name each
  phase. The root polls every 100 us on CPU 0 during `park-deadline`; a cross-CPU sample corrected below
  minus its uncertainty is clamped to 0 instead of making the cell unsupported; and that the root runs on
  CPU 0, which `same-cpu` and the pair assume, is unverified.
* [Medium] benchmarks, a native boot's deadline (`tools/lib/erx/native_bench.rb` `Run#boot`): a native boot
  that reaches its QEMU deadline raises, so its benchmark's suite cell is `failed` with no record, where the
  xdomain boot records its unreported cells `timed_out`. A native boot at its deadline should record
  `timed_out` as the xdomain boot does.
* [Medium] benchmarks, `blk` on QEMU's virt (`tools/lib/erx/blk_bench.rb` `Run#typed_boot`,
  [design-bench.md](design-bench.md#the-system-set)): the board and QEMU's `raspi4b` run `blk` as a system set,
  started by `erx_bench_boot` from the command line, but virt still types its two modules as byte lists and
  one run line at the system Erlang shell (`BlkBench.exchanges`), since virt boots a release medium and
  `ProductionImage` builds no test medium. A test medium, or virt's boot of the test image beside a data
  medium as `BlockDevice` boots it, lets virt boot the system set too and deletes the exchanges, the run line
  and the load answers matched by shape alone.
* [Medium] benchmarks, the system set's remaining tests and shape (`tools/lib/erx/system_bench.rb`,
  [design-bench.md](design-bench.md#the-system-sets-tests)): the design's row "a log line beside a 64 KiB
  line" (`erx_console:write/1` against a stand-in driver while a log batch arrives) has no case; the set's
  refusal is tested at `SystemBench.check_set`, not at `bench_board`'s seam, so dropping the call fails
  nothing; the QEMU row's seeded faults (a plan of `seq-read` alone, a starter that writes a fixed name) are
  not automated. Whether a benchmark is a system one is decided at several sites (`tools/erx`'s
  `bench_board`, `BoardRecord.set`, `BlkBench::Run`): one resolved set kind (asked, details, deadline, set
  check, builder) would make a second system benchmark one declaration. `SystemBench::Sets#entry` and
  `#compile` copy `BlockDevice::Run#test_image`'s compiled-entry builder. `erx_bench_boot` writes the
  storage domain's answered lines unchecked; only the host's strict readers stand between a malformed
  line and a forged naming line.
* [Medium] benchmarks, the `vm` guest (`test/guest/native_bench/vm_task.c`, `vm.c`): a failed prepare or act skips every undo,
  so a later cell can fail on pages an earlier one left committed; `ERX_ENOTSUP` from a prepare or undo step marks
  the timed operation unsupported; the root's 100 us polls fall inside the timed loops on CPU 0; `record_wait` is a
  copy of `native_space`'s, and the histogram reset is written three times.
* [Low] benchmarks, reasons the host writes itself (`timed_out`, `not_run`, a `rejected` cell's reason from
  `BenchMeasurement.boot`): `BenchRecord::Cell` holds every reason to `BenchRecord::REASON`, but a refusal's
  message, which embeds `JsonInput`'s reason and path names from the history destination, has no character-set
  check of its own before it reaches the terminal; give the refusal messages the console line escaper or a test
  that every refusal's text is plain.
* [Low] benchmarks, the native bench guest's setup failure (`tools/lib/erx/native_bench.rb` `NativeBench.judge`):
  it raises with a guest serial line quoted through `inspect`, not the console line escaper, and its pattern is not
  bounded in length; escape the quoted text and bound the match.
* [Low] benchmarks, the `BENCH` line fuzz target (`tools/fuzz/bench_line.rb`): its seeded fault, the
  validator's check that a histogram holds the line's sample count removed, is run by hand and kept nowhere;
  make it a test that runs a fixed number of inputs from a fixed seed against the faulted validator, so the
  target's one invariant is shown to catch what it guards.
* [Medium] benchmarks, `sched` ([design-bench.md](design-bench.md#2-sched-how-a-cpu-is-shared)): the native bench
  guest runs `share-equal`'s landing cell, `native_task`'s `MODE_SHARE` writing its `WINDOW` lines. Still to build:
  `share-tasks` (task B in `MODE_SPIN` taking its CPU), `band-work`, the full matrix's cells, and the quantum case's
  seed as a sensitivity run of the `bench` suite. Three facts are written twice and should be derived: the root's
  `THREADS` and `WINDOW_MS` (`test/guest/native_bench/sched.c`) against the landing cell of
  `tools/lib/erx/benches/sched.rb`, which the host refuses when they differ, and `MODE_SHARE`'s `SHARE_WARMUP_MS`
  against the sustained profile's warm-up, which `SHARE_ARGUMENT` has no field for. `NativeBench.asked` asks every
  boot of more than one CPU for the pair of CPU 0 and the last, so the sched root calibrates a pair its one-CPU cell
does not read across; the pairs should follow from the cells that time across two CPUs. From the review of the
sustained cell: a lost turn's ticks count whole in one window, not split over the windows it spans, so a thread
starved across a window's end shows a share of 0 in one window and near 1 in the next (`bench_window.c`); the fuzz
target exercises the WINDOW validator but not a sustained BENCH line with its windows through `BenchMeasurement.boot`;
a failed cell's reason does not name the task's status (`sched.c`); a failed task that wrote some WINDOW lines is
rejected, not failed with the windows before its end; the detail has two shapes chosen by the profile in several
places, guest and host; the task reads the root's slice from `ERX_FIASCO_ROOT_SLICE_US`, not from what its root
configured; and `NativeBench` builds native_task's program beside `NativeTask`'s own builder.
* [Medium] benchmarks, `nullcall` ([design-bench.md](design-bench.md#3-nullcall-the-decoder-refusal-round-trip)):
  the `kernel` cell as the act L4Re's `syscallbench` times, its thread-control operation read from
  Fiasco's source; then FD32's ten runs of a build on the Raspberry Pi 4, judged by its own predicate.
* [Medium] benchmarks, `vm` ([design-bench.md](design-bench.md#4-vm-what-memory-costs)): the reserve, commit,
  touch, protect, decommit, release, map and child operations: the native landing cells time one page of the first
  six from the benchmark's test task; the 64- and 512-page sizes, `map`, `mem-child` and `commit-touch` are not
  built.
* [Medium] benchmarks, the landing matrix's deterministic boot ([design-bench.md](design-bench.md#the-gates)): not
  built. That the native guests boot in deterministic mode as the production image does is unverified; until the
  native bench image does, `tools/erx check-qemu --suite bench` runs no deterministic cell, rather than expecting one
  and not running it.
* [Medium] benchmarks, `xdomain` ([design-bench.md](design-bench.md#5-xdomain-one-message-one-domain-to-another)):
  `local-rtt` and `xdomain-pingpong` run in the xdomain bench image (`tools/lib/erx/xdomain_bench.rb`). Open: the
  measured map both landing runners pass `BenchLanding` is an untyped hash (`measured.slice` drops a misspelled key);
  `LANDING_PROFILES`, `profiles`, `wanted` and `guest_lines` are shared bench facts still owned by `NativeBench`; a
  timed-out native boot still raises out of `BenchSuite.run`, as the xdomain boot no longer does; a missing echo
  facet reports `failed` though it is a setup failure; `XdomainBench.arguments` knows each guest module's argument
  map by benchmark name; `XdomainBench::Run#call`'s rescue of a checkpoint timeout, which reads `Qemu#run`'s
  `report.json`, has no test (the suite's test stubs the whole run); `BenchMeasurement.boot` passes asked cells as
  positional `[wanted, declared]` pairs, which a named value would read better as; a boot that timed out before
  its `CLOCK` line also notes that line's absence as a refusal; `test/host/erx_bench_hist_test.rb` writes its own `erx` stand-in beside
  `test/erlang/stand_in/erx.erl`. `xdomain-throughput` and `xdomain-stall` wait for their own design with G5's runs.
* [Medium] benchmarks, the typed walk's console reboot after a dropped session
  (`tools/lib/erx/board_walk.rb`, `RebootFailed`;
  [design-bench.md](design-bench.md#the-program-rows-on-the-board)): when the board takes
  the reboot and its ssh session drops before the exit status (ssh exits 255, with
  `ServerAliveInterval` within about 15 s), no banner has come yet, so the walk types
  `Ctrl-C`, `reboot` into a resetting board. Whether the bytes survive into the next boot's
  console is unverified; if they do, the next entry is rebooted and recorded
  `ended_unseen` or `not_run`. Tell "never reached the board" (connect timeout, refusal,
  authentication) from "dropped after the command was sent", or type the console's reboot
  only after a boot's worth of silence with no banner.
* [Medium] benchmarks, the cycle probe on the board (`test/guest/native_bench/cycles.c`,
  [design-bench.md](design-bench.md#the-cycle-counter)): the probe runs on every image, QEMU's included; its
  board test is not run: the count times the counter's frequency within 2% of `/proc/sensors`'s `arm_clock`,
  seeded with the system counter read twice, and whether the firmware's levels above the kernel leave the
  read untrapped there. The probe takes any fault of kind `undefined` as the read refused (the backend maps every
  exception but SError to it, `arch/aarch64/exception.c`); tying it to the read by the record's syndrome, and
  whether Fiasco forwards a trapped read from user mode as an exception at all, are open. From review: the
  disposable task's gate, start, stop and join are written twice (`cycles.c`, `vm.c`'s `protect_faults`) and
  want one helper in `guest.c`; the fault branch has no seed (a trapping read in `MODE_CYCLES`), nor does the
  design's "system counter read twice" seed run on QEMU, where it would give exactly 1.000.
* [Low] benchmarks, the typed set's accelerator (`SystemBench::TypedSets`, `tools/erx`'s `board_deadline`,
  [design-bench.md](design-bench.md#the-program-rows-on-the-board)): `TypedSets#call` takes the accelerator that
  sets both the program's compiled run deadline and the laid set's, but a set handed to the walk with `--set DIR`
  records neither, so `board_deadline` gives every typed set `BoardRun::ACCEL`'s deadline; a set laid for TCG and
  walked that way is held to 300 s while its program waits 900 s. The laid set should carry its deadline for
  `--set` to read. The design's "the typed set under QEMU" row has no driver in the tree: it is walked by hand
  with a scratch driver over a serial bridge, so nothing runs it on demand or at the milestone gate.
* [Low] benchmarks, a paired board walk's comparison ([design-bench.md](design-bench.md#the-record-of-a-board-run)):
  a walk writes one record per set (`BoardRecord`), but not the comparison the design puts beside a paired walk's
  records, and no command compares two run directories by hand.
* [Medium] benchmarks, the board record's reader (`BoardLog.read`, `BoardWalk`): the walk counts a boot's bytes
  its own way, while the reader cuts slices by naming lines, so one boot that floods the console past its bound
  (an unnamed last entry takes everything after the previous one's last naming line) refuses the whole log and no
  set gets a record; the walk and the reader should count one way, or the reader keep an oversized slice cut to
  the bound with its cells marked.
* [Low] benchmarks, the board record (`BoardRecord`, from review): a failed write of a paired walk's second set
  leaves the first's run directory, so an import then refuses as "already exists"; an import works only until
  the next walk of the benchmark replaces `build/bench-board/<benchmark>/`'s build record (copying the record into
  the walk's directory would keep it); the refused lines' reasons are not printed as `bench_session` prints them;
  the board environment (`pi4`, four CPUs, 4,096 MiB) is written in `BoardRun::ENVIRONMENT`, `BoardRecord` and the
  fuzz target's `BOARD_SET`; the fuzz target builds records but never serializes one; and every QEMU boot's
  serial log is read into memory when its `Booted` is made, replayed boots' included.
* [Low] tooling, the HTTP form's read-back (`NetbootEntry.check`, `FatVolume`): `FatVolume` reads no long name
  and no subdirectory, so an entry's `boot.img` is checked by a reader independent of fsimg only for `kernel8.img`'s
  placement and its root files with short names; the device tree, `overlays/` and other long-named files are checked
  only by the test's extraction with fsimg itself. A long-name and subdirectory walk in `FatVolume` closes it.
* [Medium] benchmarks, the board walk (`BoardWalk`, `BoardConsole`, `BoardRun`,
  [design-bench.md](design-bench.md#the-walk)): the walk, the console, the ssh calls and `tools/erx bench NAME
  --env pi4-4gb-erxos` walk the desk's board end to end with the console as a serial device. The walk also reads the Glasgow UART
  applet's TCP port directly (`--console tcp:HOST:PORT`); that form has not been walked on the board. What remains
  is (1) the full form (`--profile full`) is not built: `NativeBench::BoardSets` builds only the landing form, and the command takes no `--profile`; (2) the ssh calls do not check the board's host key, since its development host key is new on every boot
  (a security residual in `TODO.md`; the fix is a per-boot known-hosts entry from the image's key, as `DevKey` keeps
  for QEMU guests); a reboot ssh ran but reports as failed (exit
  255 as the board drops the connection, or the 30 s deadline) is typed again on the console, so the walk then types
  only on a failure before ssh connected; (3) a bad `--http` link is refused only under the lock, after
  the set is built, though the command's comment says every refusal comes before the build.
* [Medium] benchmarks, the desk Pi 4's SD card holds a build without a working Ethernet, so a board that falls
  back to its card cannot be reached over ssh. The card boots `0.1.0 n2027-76462641d06e` (built 2026-11-22 02:16
  UTC from commit `76462641d`), which predates `erx_genet_core`'s fix that holds the MAC until link-up
  (`ddfddec61`): before it, on this board, transmit put frames on the wire 5 or 6 bytes short and receive delivered
  each frame some 30 times. On the card's boot `ifconfig` shows `genet0` up and `status: active` with no address,
  so the DHCP exchange fails; that the short frames are the cause is inferred, not traced. Its `/proc` has no
  `sensors` either, so a walk's sensor readings from the card are `unknown`. A netbooted current build binds
  `genet0` by DHCP on the same board and cable (`dhcp: genet0 bound to`, the walks' return boots). The walks
  survive it (they type `reboot` on the console when ssh fails); the fix is writing a current image to the card.
* [Medium] benchmarks, re-run `wake`'s `park-deadline` cell on the Pi 4 over the TCP console: its `BENCH` line
  was `rejected` because it ended after exactly 1,023 bytes, joined to the next, as `nullcall`'s two `other-cpu`
  cells' lines were (record
  `~/erxos-history/bench/pi4-4gb-erxos/20261125T200107Z-af9b3afc3c2c-dirty-8206ee98ebba`). Those cells' lines arrive
  whole with `--console tcp:HOST:PORT`, so the cut came from the relay outside the tree that gave the walk a pty
  from the Glasgow applet's port, which dropped what a write to the pty's master did not take. A `park-deadline` line
  that still arrives cut over TCP points at `erx_fiasco_console_write` (`liberx/backend/fiasco/console.c`), which
  returns at the first `l4_vcon_write` that fails and drops the rest of the write unreported.
* [Medium] benchmarks, the other systems on the Raspberry Pi 4
  ([design-bench.md](design-bench.md#other-systems-on-the-same-raspberry-pi-4)): `tools/erx bench import` for the
other systems' logs, with the image's build record as `--subject`, and the analyser's captures; a build of `bench/peer/erx_peer_bench.c` in a
landing gate, so a change to the guests' line library that breaks it fails there; which operations have a Linux counterpart is
written in four places (the design's table, the `linux` counterparts of `benches/*.rb`, which `vm` and `sched` do not
declare though the program measures them, while `xdomain`'s are stock OTP's on Linux's Erlang guest and the
program still times a UNIX-domain socket pair for them (`xdomain_run`, `PeerBench::BOOTS`, its fixture), a row the
design does not have, to be deleted so no side-by-side table can show it under stock OTP's heading, the program's unsupported lines, and
  `peer_bench_test.rb`'s list), where the test should derive its list from the declarations; whether its `park-deadline` sets Linux's timer slack (unverified default 50 us);
  the reader's closed clock set has no name for its `CLOCK_MONOTONIC` fallback, which the design says is
  recorded as such; its fast-run, sweep-print and spinner loops moved into `test/guest/bench` beside
  the cell summary, so they are one implementation with the native guest's;
  the L4Re and Linux images and L4Re's IPC benchmark pinned in the fetch step; the two GPIO responders.
  Includes the development-only Fiasco patch that stamps the interrupt entry
  ([design-bench.md](design-bench.md#the-interrupt-entrys-stamp)), the check of the Glasgow's stock applets for the
  stimulus ([design-bench.md](design-bench.md#the-analysers-stimulus)) and GPIO 20 and 21 as the two pins.
  L4Re's board guest ([design-bench.md](design-bench.md#l4re-on-the-board)): `tools/erx bench NAME --env pi4-4gb-l4re`
  lays out `build/l4re-raspi4b/bootstrap.raw` as a one-CPU bench set, netboots it, types the debugger's reboot and imports
  the log (`tools/erx bench import NAME --env pi4-4gb-l4re --subject FILE LOG`). Its first board run reached `Benchmarks
  done.` on one CPU and ESC and `^` reached the debugger, which then asked for Return; what remains is a run that shows the
  typed Return reboots the board back to erXos without help, and a host-side time stamp for bootstrap to `Benchmarks done.`
  (the console log carries none).
* [Medium] benchmarks, L4Re's board run (`tools/lib/erx/l4re_board.rb`): its served-link lifecycle (lock, queue left
  check, prepare, point, point back or remove, the restore message) repeats `BoardRun`'s and has drifted from it: a
  failed point-back is not part of the run's outcome, and an interrupt ends with no ending said. One funnel both runs
  use would own it. The run also holds its log to no byte limit, as `BoardWalk` does (a flooding TCP console writes
  until the deadlines), and does not compare the returned banner with the found target's identity.
* [Low] benchmarks, L4Re's import (`L4ReBoard.import`): the one-CPU check passes a log with no `CPU0: ID_PFR` line,
  and a line that starts with a CR is not matched; `BoardTree.boot_cpu_only` leaves phandle references to the removed
  CPU nodes (`cpu-map`, a PMU's `interrupt-affinity`, `__symbols__`); `bench NAME` picks L4Re's run by scanning argv
  for `--env pi4-4gb-l4re`, so an abbreviated `--en` takes erXos's path and is refused there.
* [Low] benchmarks, the comparison session's gaps (`tools/lib/erx/bench_session.rb`,
  [design-bench.md](design-bench.md#a-comparison-session)): the full form is not built: every guest is built
  with the landing profiles only and a session boots one round, so the full form (three rounds at the full
  profiles' sizes) waits for guests built with those sizes; and a boot whose guest raises (a QEMU or transcript timeout) is a note and no record, where the design's
  `timed_out` status would record its unreported cells, which needs `BenchMeasurement.boot` to mark them
  `timed_out` from a partial serial log.
* [Medium] benchmarks, Linux's guest under HVF ([design-bench.md](design-bench.md#linuxs-guest)),
  `tools/lib/erx/linux_guest.rb`, `bench/peer/erx_peer_bench.c`: the guest boots in a session; what remains is
  that no seeded hang shows `/init`'s deadline killing the program and powering off, and nothing in `make check`
  compiles `bench/linux/init.c` (it builds only with the fetched lock); that `NewcArchive.member` builds the header from positional fields; whether `shm_open` under `/dev/shm` needs no
  mount and what `panic=-1` does are still unverified. From the review: the record's `flags` are the compile
  step's alone, with `MUSL_DEV` standing for the package's path, and miss the link step and `ld.lld`'s version;
  the guest's refusal does not name `ERX_CLANG`, `ERX_LLD` or the compiler-rt pin its build needs; the QEMU
  environment map, the per-boot directory name and the compiler's version line are each written by more than
  one guest (`linux_guest.rb`, `l4re_bench.rb`, `bench_landing.rb`, `bench_g3.rb`, `bench_g5.rb`).
* [Medium] benchmarks, the common OS benchmarks' operations ([design-bench.md](design-bench.md#the-common-os-benchmarks-operations)):
  the `rate` profile, its `WINDOW` lines, score and placement `unbound`; the `rate` and `erl-rate`
  benchmarks (`tools/lib/erx/benches/rate.rb`, `erl_rate.rb`), the program's copy mode, start and
  `exec-loop` mode in `bench/peer/erx_peer_bench.c`, and the Erlang module (`bench/erx_erl_bench.erl`,
  not yet written); `PeerBench.run_deadline` derived from a run's rate cells; `-DERX_PEER_NO_FORK` and
  `-DERX_PEER_NO_EXECVE` from the `llvm-nm` listing of the `libc.a` each static build links; the shell
  script, its input and expected output from the generator, and toybox's `sort`, `sed` and `sh` in
  Linux's initramfs; every cell removing its own files, and `erl` and `erl-rate` at root's session's Erlang shell; the index in
  `Erx::BenchSideBySide`; and the other suites' rows
  ([design-bench.md](design-bench.md#the-other-suites-operations)) are designed and not built.
* [Low] benchmarks, FreeBSD as a compared system ([design-bench.md](design-bench.md#the-common-benchmarks-rows)):
  a design of its own once the common benchmarks' rows run on Linux, in QEMU under HVF first and on the
  Raspberry Pi 4 only if FreeBSD's support for the board holds: its boot on QEMU's `virt`, the program's
  build against its C library and a pinned sysroot, its `/init`, and its rows in the side-by-side tables.
* [Medium] benchmarks, the `posix` program table's cell parameters (`tools/lib/erx/benches/posix.rb`,
  `bench/peer/erx_peer_bench.c` `posix_cells`): each cell's operation, placement and parameters (the byte
  counts, the 16 MiB files, the pipe and poll peers) are written in both, and a change to one shows only as a
  cell the boot asks and the program never prints, or the reverse. A header generated from the declarations
  into the build tree, as `PeerBench.flags` passes the profiles' sizes, should make `posix.rb` the one source.
* [Medium] benchmarks, the `posix` program's checks (`bench/peer/erx_peer_bench.c`, from the review of its first
  slice): `page_blank` reads only a page's first and last 8 bytes where the row says every page reads zero, and
  `page_zero` already scans the whole page (a recycled page with old data elsewhere passes as `measured`); the
  `write` cells write the pattern the file already holds into a buffer that already holds it, so a `pwrite` that
  writes nothing passes (write a distinct pattern and clear the buffer before the check's read); a `begin` that
  fails with an errno other than `ENOSYS` or `ENOTSUP` (`ENOSPC` from a too-small `/tmp`) is reported "wrong
  result", blaming the system, where its reason should name the call and errno; `pipe-stream`'s timed interval
  includes B's checksum of all 64 MiB through `memcpy` calls that `-ffreestanding` keeps out of line, so the
  row may time the checksum more than the pipe (unmeasured); `munmap` is declared "same act" while erXos frees
  64 committed pages and Linux unmaps pages never touched (fault them in during prepare, or call it the nearest
  counterpart); and the non-erXos build opens fixed `/tmp` names with `O_CREAT|O_TRUNC`, so on a shared host a
  planted symlink is truncated and written (`mkdtemp` one directory per run).
* [Medium] benchmarks, L4Re's guest under HVF ([design-bench.md](design-bench.md#l4res-guest)): the build
  (`tools/erx build l4re --docker-context NAME` on an arm64 engine), the importer and the session run, and
  `tools/erx bench nullcall --systems erxos,l4re` measures all three of L4Re's 1-CPU rows, at upstream Fiasco
  `07ea18e1`, the fork's revision. Remaining: the lock is re-pinned by hand (bare blobless clones, each commit
  resolved at the Fiasco revision's commit date, each archive hashed), so the next move of the fork's revision
  repeats that; a `tools/erx fetch --l4re --repin` step that derives the lock from `fiasco/kernel/ORIGIN.md`
  would make it one command; what
  ipcbench's cycle counter counts under HVF, the core's cycles or QEMU's model of them, is unverified (every
  total read so far is a multiple of 64), and the image's identity is taken from the engine's cache by its
  pinned reference without the oracle's `image inspect` check of platform and digests; L4Re's build is not
  reproducible (two builds of the same pins gave different `bootstrap.elf` hashes); the engine's architecture is
  neither checked nor recorded (`--platform linux/arm64` on an x86-64 engine would emulate). From review:
  `GuestBuild.check_container`, which also guards Genode's uid 0 unpack container, checks fewer fields than
  the oracle's `verify_container` (log driver, restart, health check, resources, command), so the two checks of `OracleContainer::CONFINEMENT` should
  become one predicate beside it; each docker command applies the `--host` endpoint and
  `Dependencies::DOCKER_ENVIRONMENT` itself while `OracleContainer#prepare_context` keeps a third local-socket
  check, so one connection value should run every docker command; `Dependencies#stale` and `#pinned` name
  deps.lock and `build/third_party` for L4Re's lock too; `local_docker_connection` refuses a context name with `+`.
* [Medium] gates, `tools/lib/erx/dialyzer.rb`: the PLT cache is its own digest, partial file and
  stale-file deletion beside `BuildMemo`, which already keys a step by its inputs and tools
  (`program_identity`), writes atomically and locks; the PLT should be a `BuildMemo` step keyed by
  the files `dependencies` reads from `erlc -M`. `BuildMemo` reuses no record off macOS, so the move
  has to keep the PLT cached on the FreeBSD host `make check` runs on.
  `ASN1_FLAGS`, `PLT_DEFINES`, the moduli step and the PLT's include list copy facts of OTP's
  Makefiles (lib/public_key/asn1/Makefile, lib/public_key/src/Makefile, crypto's and compiler's
  `-D` flags); and `analysis_set` turns `ErlangApps.include_flags` back into directories by
  position, where an `ErlangApps.include_dirs` would serve both.
* [Low] erlang: four modules spell gen's call protocol by hand, each with its improper
  `[alias | Ref]` reply tag under a `-dialyzer({no_improper_lists, ...})` attribute:
  `erx_facet:forward/4`, `erx_blk_drive_proxy:grant_answer/2`, `erx_cmd_load:call/3` and
  the preloaded `erx_verity:call/2`. One function for a call that keeps its own reply alias
  would hold the protocol and the one suppression.
* [Low] gates, `make check` time: `erx_abi_packed` (`PackedEmitter`) decodes a nested layout through one recursive
  `decode/2`, which Dialyzer's analysis time grows with as it did for `erx_abi_layout`'s
  `record/2` (101 s and 9.8 GB of a 142 s run before each layout got its own decoder);
  cheap at its few layouts today.

## Stopgap replacements

* [Medium] tooling, `tools/lib/erx/system_domain_regrant.rb` and `session_domain.rb`: the regrant judge does not
  read the end line, so a root fault that powered off would pass; the session suite's halt boot could require `erx: end off`, which
  init's halt after a refused commit, now a reset, no longer prints. The crash and watchdog suites check the end line.
* [Low] tooling, `tools/lib/erx/native_crash.rb`: the pc check asks only that the pc is at or
  above RAM's start, with no upper bound and nothing tying it to the crash root's image,
  whose range the guest could print beside its address; and `test/guest/native_threads`'s `QUEUE_SETTLE_NS` trusts a 50 ms sleep to order
  waiters, which a starved vCPU can break.
* [Low] `test/fixtures/erx_device_dma_harness.c`: nothing shows that `open` and `queue_create` read nothing from kept memory (`mprotect` it `PROT_NONE` until `negotiate` in `next_record`), and the harness's `erx_vm_map` takes offset 0 only, so a given window at a nonzero page of its object is not exercised.
* [Medium] `tools/lib/erx/release_medium.rb`, `system_partition`: its refusal of an image and tree larger than
  the system partition has no test, because reaching it takes an image near the partition's 63 MiB
  (`medium_system_sectors`), which the function reads whole and hashes. Take the partition's size from
  `MediumImage` once and pass it through `system_partition`, `image_extent` and `image_extents`, which each read
  it today, and test the refusal on a small partition.
* [Medium] The `apps` QEMU suite (`tools/lib/erx/apps.rb`) has no reboot cells yet: `service clock disable` and a
  reboot of the same disk leave the row stopped, and `service clock enable` survives a reboot
  (docs/design-apps.md, "Verification and testing"; docs/plan.md, Track A's demo). Its boots each take a fresh
  copy of the release medium; the reboot cells boot one copy twice.
* [Medium] `test/host/erx_web_proto_test.rb`, [Web protocol](design-abi.md#web-protocol): no test encodes a
  term one past each bound in both languages; every encoded term is in bounds or came from a decoder, so an
  encoder that stopped refusing an over-bound list, text or integer would pass. Erlang's encoder refuses
  over-long bytes and texts as `too_long` and over-count lists as `too_many`, as both decoders do, which
  `erx_web_conn` relies on to end a view `too_large`; the TypeScript encoder still answers `bad_term` there. Make
  it match, then a table-driven case over `type/1` and `TYPES` expecting the same reason from both closes it.
* [Medium] `test/host/web_browser_test.rb`, [Verification and testing](design-web.md#verification-and-testing):
  `deps.lock` pins Playwright's Chromium for macOS on arm64 only, as Playwright builds none for FreeBSD, so the
  browser tests are not run on the FreeBSD x86-64 check host that runs the landing gate's `make check`; run them
  in the gate's local step on macOS, or pin a FreeBSD Chromium (the `www/chromium` package) by its SHA-256.
* [Medium] `test/host/erx_ui_wire_test.rb`, [Widget format](design-abi.md#widget-format): no test encodes
  each kind's largest `insert`, every property at its bound, and compares its size with the generator's
  `insert_max` (`tools/lib/erx/abi_ui.rb`'s sizes and the encoder's layout are two descriptions of one form).
* [Low] `test/fixtures/erx_draw_codec_harness.c` and `tools/fuzz/draw_codec_target.rb`, the draw codec's C twin,
  [Draw messages](design-display.md#draw-messages): the twin still frames a `Y` with the stand-in
  `erx_draw_cload_frame`, so the differential test of the codec against it compares `erx_draw_image` with the
  stand-in, not with 9front's decoder. Link `display/libmemdraw/cload.c` behind it and delete the stand-in.
  `cloadmemimage`'s `badrect` bounds are narrower than the stand-in's, so keep the harness's rectangles within them.
* [Low] `tools/lib/erx/`: git is run from many call sites, each of which must pass `GitEnvironment.isolated` and `-c core.fsmonitor=false` itself (`checks.rb`, `submodule.rb`, `source_revision.rb` do; `dependencies.rb` `export_commit` and `net_bench_freebsd.rb` `tree_state` do not). One git funnel with a chokepoint check would make the isolation hold by construction.
* [Low] `tools/lib/erx/lvgl.rb`, `Lvgl::Program::LICENSE`: the archive's license expression is hand-kept against
  `display/lvgl/lv_conf.h` and LVGL's sources, so an option turned on there (an image decoder, another font) or a
  third-party file no option guards (as FrogFS's `decomp_raw.c`, which the Makefile leaves out) is not attributed
  until the expression is edited too. Per-file attribution would read blob hashes from the submodule's tree at the
  gitlink with a small path-to-license map, or check the archive's defining members (`llvm-nm --defined-only`)
  against such a map. `src/misc/lv_lru.c` cites willcannings/C-LRU-Cache with no notice of its own; its upstream
  license is unverified.
* [Medium] `test/host/display_domain_test.rb`: the suite has no cell under `rio`: keys typed at a clicked window
  keep reaching it while a second client makes, raises, hides and shows a window, with a seeded policy that picks
  each new window ([Verification and testing](design-display.md#verification-and-testing), the window
  system). The same sequence runs on the host in `test/erlang/erx_winfs_tests.erl`'s click case, and the
  policy's own exhaustive run is in `test/erlang/erx_wm_rio_tests.erl`.
* [Low] `test/fixtures/erx_device_genet_harness.c` (erx_device_queue_test.rb) plays GENET's controller itself at the access seam: its DMA status, stop reads and both engines, beside `erx_device_genet_model`. Running the model there, with the harness keeping its own checks (ring registers written only while both engines are stopped, both rings installed before a start, receive started first) and a stop count per direction (the transmit engine stops later), would leave one GENET controller model.
* [Low] build checks, `contiguous-create-callers` (`tools/lib/erx/chokepoint_rules/fiasco_seam.rb`): the rule
  limits which files call `erx_mem_create_contiguous`, not where the range comes from, so a hand-built
  `erx_mem_dma_range_t` in `runtime_entry.c` or `dom_apply.c` would pass, and `erx_boot_dma_range` is the one
  builder by convention. Forbid the type's initialisers outside `boot_manifest.c`, the backends and the guests.
* [Medium] tooling, the pinned host builds `tools/lib/erx/fsimg.rb`,
  `tools/lib/erx/rc_oracle.rb` and `tools/lib/erx/herd.rb` each repeat the
  same protocol: the lock record, the build record of pin and recipe,
  `locate` with its MissingBuild and StaleBuild, and `publish`. fsimg's and
  rc_oracle's `publish` lose the previous build when the final rename fails
  (two builds racing), which herd.rb's moves back. Extract one owner of the
  protocol, parameterised by source id, required files and recipe file, so a
  fix lands once. No test of the race.
* [Medium] tooling, `tools/lib/erx/oracle_guest.rb`: nothing automatic runs
  `test/host/json_input_test.rb` inside the oracle's pinned image, which hid a two-day
  break under its older `json`. The oracle's `probe` operation should exercise a
  duplicate-key refusal there.
* [Medium] tooling, `tools/lib/erx/oracle_hosted.rb`: its hosted release (tree, placeholder
  root, pack rows, `PackWire`, runtime environment) is a second copy of
  `test/integration/runtime_prim_file_test.rb`'s. Extract one hosted-release builder that both use.
* [Low] tests, `test/host/erx_hostlink_session_test.rb`: the EUnit run takes 295 s alone on an Apple Silicon host
  and once passed its own 600 s deadline under `make check`'s parallel load, failing the check with every case
  shown passing. Find the slow case and bound it, or give the run a deadline that fits the load.
* [Low] tests, `test/integration/runtime_prim_file_test.rb`, `test_a_changed_byte_is_refused_at_open`: it
  compares the damaged image's lines with the intact run's and drops only a supervisor report's header
  line, so the report's `supervisor:` and `offender: [{pid,...}` lines fail it whenever the two runs
  number their processes differently (seen as `<0.77.0>` and `<0.78.0>` on two runs of one tree). Drop
  or normalize the whole report.
* [Low] tests, `test/integration/runtime_hosted_smoke_test.rb`,
  `test_a_module_reloaded_in_a_loop_on_four_schedulers_never_runs_stale_code`: its 60 s wait for the
  next prompt fails at a host load average near 80. Give the wait a deadline that fits the load.
* [Low] tooling, `tools/build_site.rb`: v64's Makefile runs Closure Compiler with the `java` on PATH, and macOS's
  `/usr/bin/java` stub fails with "Unable to locate a Java Runtime" when no JDK is registered. Find Homebrew's
  `openjdk` (or take `ERX_JAVA`) and pass it to the build, failing with a diagnostic naming it.
* [Low] tooling, `make check-reproducible`: both builds of OTP and musl run at one path, so a path
  of theirs that reached the image would not show.
* [Medium] tooling, `tools/lib/erx/oracle_qemu.rb`: the suites' events reach the host on the
  console's serial line, which the kernel, the root and ERTS's C output also write, at any
  byte. No process holds `erx_tty_owner`, so `display_string` writes straight to the console, and
  `liberx/backend/fiasco/console.c` hands the kernel at most 488 bytes
  (`L4_VCON_WRITE_SIZE`) per call, so another thread's write can land inside an event line
  longer than that: a stdlib run on one CPU lost a peer_SUITE case start this way. The frame's
  length and CRC-32 then reject it, its sequence number's gap shows it lost, and the run is
  read as far as it can be and reports itself incomplete; a case whose start was lost is
  unknown, and so is every run of a case either side ran more than once, since the lost start
  would number its later runs one too low. Move the events to the host
  link (`/pl011@9040000`, M4), which only the host link's own sink writes.
* [Medium] tooling, `tools/lib/erx/pack.rb`, `pack_wire.rb`: `ERX_PACK_TEST_CODE` is set only
  by `ProductionImage#build_test_image`; other packers that carry test code (`BootImage#build`
  for libc-test and the native task suites, `OracleHosted#pack`) leave it clear, since
  `test_code:` defaults to false. The by-construction fix is to derive the header bit from
  per-entry test flags in the packer (ORed into the header, checked against the entries by
  `erx_index_check`); every packer then marks its test image, and the lexical
  `test-image-builder` check (`Checks::TEST_IMAGE_BUILDERS`) can go.
* [Medium] build, `tools/lib/erx/import_notices.rb` and `tools/lib/erx/pack_provenance.rb` (`attribute`): a
  license grant with no text in `config/provenance/import-notices.json` fails only for L4Re's user libraries
  (`Fiasco.user_license_notices`); an imported file under a package that lists notices, and every other
  external archive, passes with the package's notices alone, and an archive's notices are hashed from the live
  file, not held to the profile's pin. Make "every selected grant has a document" part of `ImportNotices.select`
  and route archive notices through it. The copyright extraction for the user libraries
  (`Fiasco.copyright_comment`) is a second leading-comment parser beside `PackProvenance#leading_notice`, and
  its source directories are listed by hand; one parser, and the file set from the build's dependency files,
  would keep each fact once.
* [Medium] tooling, `tools/lib/erx/production_image.rb`: the device-path check dumps unversioned `virt`
  on `cortex-a72` with two serial ports, not the `virt-11.1` machine the harness boots. Build the dump
  from `QemuPlan`'s machine and CPU.
* [Low] tooling, `tools/lib/erx/pack_provenance.rb`: `attribute` takes a file with no inventory row at
  the audit's word and as `permanent`, whatever the audit's status, and `resolve_fiasco` picks out
  erXos's additions by their evidence text. The audit should emit each one's status and notices.
* [Medium] tooling, `tools/lib/erx/qemu.rb`, `Transcript#consume_lines`: a serial line past 64 KiB ends the boot, and a task's `write` can
  send one with no newline, so that test reads unknown and the rest of its batch not run. Skip an overlong line instead of raising.
* [Medium] release comparison, `test/integration/runtime_release_test.rb`: the comparison of the hosted and production archives skips unless both were built from the same sources, and no gate builds both.
* [Low] test, CPU feature words of programs (`test/guest/programs/bigargs.c`): the programs suite checks that a
  program's `AT_HWCAP` has FP and Advanced SIMD and no refused bit and equals its registers, not that it equals its
  session's words, since no Erlang call reads the boot information page's `hwcap`; a driver writing a constant would
  pass. Compare against the session's words once an inspection path (`/proc`) shows them.
* [Medium] test, CPU feature words (`test/guest/native_musl/guest.c` `case_auxv`): the guest checks that `AT_HWCAP`
  has FP and Advanced SIMD and no refused bit, but runs no claimed instruction, so a feature the kernel or a
  hypervisor traps (EL0 `DC CVAP` under HVF is unchecked) would pass. For each claimed bit that is set, run one
  instruction of it (`dc cvap`, `cfinv`, `ldapr`, `ldaddal`, `crc32x`, `aese`, `pmull`, `sha512h`, `eor3`, `sm4e`,
  `sdot`, `fcmla`, `fjcvtzs`, a half-precision `fadd`) under TCG and HVF; and tie each claim to the Fiasco fact
  behind it (`Sctlr_uci` in `Sctlr_el1_generic`, `CONFIG_FPU` required) in the host test.
  domain at load (`docs/design-crypto.md`, K4).
* [Low] tooling, `tools/lib/erx/qemu.rb`'s `machine_end` cannot tell a power-off
  from a reset under `-no-reboot`, and ignores lines after the last checkpoint.
  Settle both with the `erx_machine_end` case.
* [Medium] tooling, `tools/lib/erx/qemu.rb`, `Qemu#run`: QEMU stopped by a signal from outside the run exits 0, so it is
  checked for only when the transcript is incomplete. With `machine_end:` a signal after the transcript is whole reads as a
  pass, and a stopped run raises a plain `Erx::Error`, which `OracleQemu.state_of` counts as an erXos crash instead of an
  unknown result. Check `SIGNAL_STOP_LINE` whenever QEMU exited by itself, and raise a subclass that reports read `cancelled`.
* [Low] tooling, `tools/lib/erx/production_image.rb` (`device_path_problems`): the check of a platform record
  against a device tree reads QEMU virt's tree shape only, and runs only in the production image suite's
  device-path step, so a wrong `ram_first` or PL011 clock in a Raspberry Pi record is never checked against
  the board's tree. 1b-I's stage (a) writes `config.txt`'s `init_uart_clock` from the record; check the Pi's
  record against its device tree (nodes under `/soc`, the firmware's clocks) there.
* [Medium] tooling, `tools/lib/erx/fiasco_provenance.rb` (`image_objects`, `MAPS`): the provenance audit
  covers the main build's bootstrap only and skips `build/fiasco/users-*`, so the Raspberry Pi 4's bootstrap
  (`Fiasco#build_board_bootstrap`) and the 16550 and BCM2835 UART drivers it links have no build record. Make the
  audit take a users directory and run it once per bootstrap build, its object lookup scoped to that directory.
* [Low] tooling, the Raspberry Pi 4's medium (`BootPartition.boot_partition_medium?`, `Fiasco::BOARD_BOOTSTRAPS`,
  `BoardTree::BOARDS`, `QemuPlan::MACHINES`): a board's facts sit in three tables keyed by platform name, and the
  medium is chosen by membership of one of them, so a board added to the others but not to
  `BoardTree::BOARDS` gets QEMU's release medium. Declare the medium, the load address and the board's tree in the
  platform record, checked when it loads, so a board without a medium is refused.
* [Medium] tooling, plan.md 1b-I (e), with the I2C driver (docs/design-header-io.md, "Placement: units and domains"):
  the devices domain on the Pi's development manifest, holding `i2c` and `spi`, its memory from a footprint measured
  with `erx_i2c` loaded, with the raspi4b suite's line for it.
* [Low] tooling, the header map reader (`tools/lib/erx/header_map.rb`): `controller?` matches a device to a pin
  table controller by its path's unit address alone, parsing it apart from `unit_address`, so a driven device whose
  path's address is unreadable (`@07e804000`, upper case) skips the rows rule, and the parent bus is ignored. Let
  the pin table's controller rows name their kind (or compatible string), so a bus device follows from what it is.
  The platform record fuzz target (`tools/fuzz/platform_record.rb`) has neither the `i2c` and `spi` role words nor
  their compatible strings in its values, and does not assert that every device row names a driven device and
  every driven device at a controller has rows.
* [Medium] tooling, the header map reader (`tools/lib/erx/header_map.rb`): the core clock is taken from the devices
  a map names that are not UARTs (`core_clock`), a rule by exclusion that a PWM row with its own clock would break;
  derive it from what the device is (its kind, or a clock column of the pin table's controller rows). The reader
  also reads `hw/pins` from the code tree, not the root `Platform.load` was given (pass the table in); some
  refusals do not name the row (`alternate`'s and `fetch_controller`'s, a decimal address); a record whose
  console or hostlink is no device path skips the UART rule; an overlay whose device the map gives no pins is not
  refused; `Row#device?` and the reader decide a device row two ways; a JSON null passes as an absent key.
* [Low] tooling, `tools/erx pack` and the raspi4b suite share `build/production-image/raspi4b/`, cleared before
  each build: a suite run replaces the card last packed, two packs of one platform at once remove each other's
  files, and a failed pack leaves the directory partial. Build into a sibling directory and rename it into place.
* [Medium] QEMU harness, the raspi4b suite's firmware framebuffer stand-in (`tools/lib/erx/raspi4b_firmware_fb.rb`,
  `test/raspi4b/firmware_fb.c`): the program writes the model's screen at cell addresses compiled in from the tree,
  so only the order of `Raspi4bShell#boot`'s steps keeps a later edit of the tree from moving the cells, and a
  moved cell has the program write over the tree, so bootstrap prints nothing. Have the program find its unique
  placeholder words in the loaded tree instead, so no edit can move them.
* [Low] QEMU harness, `Raspi4bShell#boot_tree` (`tools/lib/erx/raspi4b_shell.rb`): every raspi4b boot copies and
  edits the one `build/raspi4b-stub/model-boot.dtb`, so two runs at once can boot each other's command line or a
  half-written tree. Write it into the boot's own directory.
* [Medium] QEMU harness, `QemuPlan::MACHINES['raspi4b']` (`tools/lib/erx/qemu.rb`): the loader's
  addresses for BL31 (0) and the bootable file (0x200000) are not checked against the builds that
  fix them (TF-A's BL31 base, bootstrap's `DEFAULT_RELOC_arm64-arm_gen`); a change there hangs the
  model's boot with no diagnostic. Check them in `Raspi4bShell#build_inputs`, or derive them.
* [Low] tooling, the native harnesses' `MEMORY_MIB = 512`, `tools/lib/erx/medium_boot.rb` (the block
  device's window, `virt.dtb`, the `qemu-virt/development` patterns), `tools/lib/erx/qemu.rb` (`cortex-a76`,
  the virtio-mmio bus arguments) and `ProductionImage::Run#check_device_paths` (`-cpu cortex-a72`) still hold
  QEMU virt's values. QEMU's `raspi4b` takes only its own 2 GiB and has no virtio-mmio; move each into the
  platform record or `QemuPlan::MACHINES` when 1b-I's stage (a) runs a suite on the model.
* [Low] tooling, `tools/lib/erx/native_root.rb` (`build_system_receipted`): the
  root's linked receipt does not name its place, the `--defsym` of
  `erx_fiasco_image_start` that `place_flags` adds, and nothing it binds by
  hash shows it. Record it, which needs a field in `PackProvenance`'s
  `linked` schema (`exact_keys`), or bind the place as a link input.
* [Medium] build, document links: no `make check` step resolves the `file.md#anchor` links of the design
  documents, `TODO.md`, `README.md`, `CLAUDE.md` and the comments of `tools/`, `test/` and the sources, so
  a section that moves or is renamed leaves dangling anchors that nothing reports. Add a check that reads each
  document's headings, forms each anchor as the viewer does, and fails on a link whose file or anchor does not
  exist, with a seeded dangling anchor; a rule that links go through a constant, as `chokepoint_rules.rb`'s
  `design:` fields do, needs the same check over the interpolated strings.
* [Low] build, document links (`tools/lib/erx/doc_links.rb`): four citation forms are not read. A
  `TODO.md` item cited by its words (`TODO.md, "/etc/rc.conf"`) names no section, so a citation of a closed
  item dangles unreported; checking it needs the words to be found in an item. A section of the citing
  document named without its file (`(below, "A facet's mount")`, or a name after a link to the
  document's own anchor, 36 sites), a second name after the first (`/dev/tty` in
  `design-programs.md ("The terminal", "/dev/tty")`) and a possessive (`design-tmp.md's "Core"
  item`, which can also introduce a quoted phrase) are not read either; each needs the citation's
  grammar to say which document a name belongs to. In the Fiasco design, two bold lead-ins, "A
  page's identity is its window address" and "Thread handles" (which a Fiasco backend item cites in
  the possessive), start no paragraph: each follows its previous line with no blank line between,
  so it renders inside that paragraph and a citation of it would fail once the form is read.

## Bugs by subsystem

* [Medium] nested deadlines in host tests, `test/host/*_test.rb`, `test/integration/*_test.rb` and
  `tools/lib/erx` (`fat_second_opinion.rb`, `memdraw_build.rb`): about 200 files run a command as
  `Open3.capture2e('gtimeout', ...)` directly rather than through `ErlangBuild.capture_eunit`. gtimeout
  leads a process group of its own, so when the gate's per-file deadline stops the test file, the
  command is not stopped with it: Open3 waits it out until the gate's KILL, and the command outlives
  the file to its own deadline. One helper that spawns the command as a group leader and ends the
  group when the capture does not finish, as `capture_eunit` does, should run them all.
  `fat_second_opinion.rb` also reads a checker gtimeout KILLed as a finding (status nil), not as stopped.
* [Medium] seeded-fault runs boot one erl each, `test/host/erx_media_volume_test.rb` and the files
  built the same way: its 34 faults cost about 2.5 s each on the development Mac (the file about
  140 s), and on a loaded FreeBSD host the file took 780 to 900 s of its 900 s deadline in four of
  eight recent gates (180 to 240 s in the rest), with no one case slow. Running a file's faults in one
  erl, loading each faulted module and restoring the original between cases, would take the boots
  from 35 to 2.
* [Low] host-test runners, `test/host/*_test.rb`: each runner lists by hand the EUnit modules it
  compiles, so a module a tested module starts calling is missed until the runner fails with `undef`
  (`erx_cmd_newfs_msdos_test.rb` lacked `erx_fault_plan` once `erx_ram_window` called it). The list is a
  derived fact: compute each runner's modules from the calls of the modules it tests, or from one
  table the runners share.
* [Low] Test machines sized by hand, `tools/lib/erx/medium_boot.rb` (`MediumBoot.machine`, 768 MiB) and
  `tools/lib/erx/system_domain.rb` (`SystemDomain.machine`, 896 MiB): each RAM is a fixed number, not the development
  machine's RAM plus the room its manifest needs (as `PosixBench.machine` derives its own), so a growth of QEMU virt's
  record can make a "larger" machine equal or smaller than the development one; on 768 MiB the medium machine equals it.
  Derive each from `Machine.development(platform)` and the medium manifest's need, checking the raspi4b callers.
* [Medium] Board principals sized by hand, `config/manifest/raspi4b-development.txt` (`principal ntpd`,
  `principal bleuart`): each principal's memory is written as one session of `limits session` and 1 MiB more,
  a derived fact declared by hand, so any change that grows `limits session` (development.txt, or a harness's
  edit) makes the domain library refuse their start rows' sessions with `nomem` on the board. The manifest
  check catches it at build time. Derive those principals' memory from the limits their template names.
* [Low] Side locks' stale-tree refusal, `Dependencies#stale` (`tools/lib/erx/dependencies.rb`): a side lock's
  stale tree (`fetch --l4re`, `--linux`, `--genode`) is reported as `build/third_party/ID` not holding
  `deps.lock`'s pin, while the tree is under the guest's workspace (`build/genode-sources/build/third_party/ID`)
  and the pin is the side lock's, so "remove it" names the wrong path. Build the path from `destination_of`
  relative to the root and name the lock it reads.
* [Low] Side locks' exact-source rules, `SideLock` (`tools/lib/erx/side_lock.rb`): `L4ReFetch.lock` and
  `GenodeFetch.lock` compare only the sources of the running host, so a source pinned for another host
  (`host:`) passes their refusal unseen; nothing is fetched for it. Refuse any host-bound entry in a side lock.
* [Medium] Genode's guest, its container build (`bench/genode/deps.lock`, docs/design-bench.md "Genode's
  guest"): not built. Every input is pinned: an offline probe at the pinned release, with only `libc`'s port
  prepared and the tool packages extracted into the container, built `core`, `init`, `timer`, `lib/ld`,
  `lib/libc`, `lib/libm`, `lib/vfs` and `lib/posix` for `base-hw` on `virt_qemu_arm_v8a`, the binary archives
  of `base-hw-virt_qemu_arm_v8a`, `init`, `libc`, `vfs` and `posix`, and `erx_peer_bench` against Genode's C
  library. `tools/erx build genode` (`GenodeBuild`) runs the build on the x86-64 host's engine: it writes the
  run script, unpacks the pinned tool archives in a first container, offline and as uid 0
  with no capabilities, then builds offline as the non-root user, and brings back `image.elf`, the configuration and the build record; which file the run tool names the boot
  image, and whether init takes the documented configuration, are settled by its first run. Still to do: run the
  TCG session (`tools/erx bench posix --systems erxos,genode-hw`) once and import its records; the image is
  built for `GenodeBuild::MACHINE`'s four CPUs with its program unpinned.
* [Low] Board records and thread placement, `BoardRecord`, `L4ReBoard` and `LinuxBoard`
  (`tools/lib/erx/board_record.rb`, `l4re_board.rb`, `linux_board.rb`): a session's records state
  `pinned` in their environment details and `BenchSideBySide.session_tables` refuses a session run that does not,
  but the board's records do not state it, so the board's tables (`board_tables`, erXos's four-CPU run beside
  L4Re's one-CPU run) mark no entry unpinned and set ratios whatever erXos's placement was. Have each board record state whether its guest
  pinned its threads, from what the guest's benchmark program does, and apply the refusal to the board's
  tables too.
* [Low] Source ids and run names, `Dependencies` (`tools/lib/erx/dependencies.rb`) and `Runner::COMMAND_NAME`: a
  lock accepts an id with a capital letter, which the fetch then refuses as a run name ("invalid command name").
  No lock has one; give ids and run names one pattern.
* [Low] Large pinned files, `Dependencies` fetch deadline (`tools/lib/erx/dependencies.rb`): `fetch --genode`
  downloaded FreeBSD's 160 MB `src.txz` in about 170 s of its 200 s deadline, so a slower link fails the fetch.
  Scale the deadline with the file's size, or give a pin its own.
* [Low] Oracle image fetch, `Dependencies#fetch_image` (`tools/lib/erx/dependencies.rb`): `make fetch` pulls
  every OCI image `deps.lock` pins, so a host pulls the oracle toolchain of each platform although its engine
  runs only its own. Fetch only the image whose platform is the local engine's architecture
  (`DependencySchema::OCI_PLATFORMS`), unless `--source` names another.
* [Medium] check-fuzz, seeded faults (`tools/fuzz/erx_device_record.rb`, `erx_media_table.rb`): on seeds 1..20 a
  seeded fault is not caught on some seeds (`erx_device_record`: a hardware address read as 64 bits wide
  on 4 seeds, a drive number kept twice on 6, a space taken in a path and a line read as 64 bits wide on 1 each; `erx_media_table`: the
  `gpt_metadata` check removed on seed 6), so the target's inputs reach the guarded check on only part of the
  seeds. Steer or add rounds until each fault fails on every seed of 1..20, as `erx_login_facet` and the
  Bluetooth targets do.
* [Medium] Test media harnesses, `tools/lib/erx/native_console_ring.rb` and `tools/lib/erx/kiosk.rb`:
  both build a test program over musl's libc.a as a medium's `Added` (`program`,
  `Kiosk::Run#front_program`), splice the boot value's checkpoint after the image's identity
  (`checkpoints`), and boot a medium through its boot record and firmware tree (`boot`), each
  copied. One `ProductionImage` or `MediumBoot` helper for each would leave one place to change.
* [Medium] check-fuzz, Ruby drivers (`tools/lib/erx/fuzz_drivers.rb`): a driver can leave the gate by declaring
  itself `# erx-gate: fuzz helper`, and `make check` stays green unless the driver is one of the floor in
  `test/host/gate_baseline_test.rb`. Move the four helpers (`tools/fuzz/run_pack.rb`, `manifest_seeds.rb`,
  `package_seeds.rb`, `test/fuzz/abi_corpus.rb`) out of the driver directories and delete the `helper` kind, so
  every `*.rb` there but a native `KIND_target.rb` is a driver by construction; about ten `require_relative` and
  path edits follow, each failing loudly when missed.
* [Medium] check-fuzz, Ruby drivers (`FuzzDrivers.target_names`): a driver with `targets=` is loaded into the
  planning process (`tools/erx check-fuzz`, `tools/erx gates`, `make check`) to read its table, so a driver whose
  main program loses its `$PROGRAM_NAME` guard runs inside the gate and can end it with its own exit status. Ask
  the driver in a subprocess under a deadline instead (for example `ruby FILE --list-targets`, answered from its
  own table), which keeps the table the one source. The `targets=` floor also checks only paths, not how many
  targets a driver keeps.
* [Low] fuzz, `tools/fuzz/device_trb_form_fuzz.c` (`parameters`): the slot context's fields are each read with
  `take` inside one compound literal, whose initializers C17 leaves indeterminately sequenced (6.7.9p23), so
  which script byte feeds which field is the compiler's choice and a corpus means different commands under
  another compiler. Read the bytes into locals in order first. The seeds' `command` sidesteps it by writing
  every parameter byte as 1.
* [Low] QEMU harness, console record patterns: `Erx::Transcript` (`tools/lib/erx/qemu.rb`) reads a line that ends in
  a console log line as the log line and its head, rejoined with what follows (`LOG_LINE_END`), but the suites keep
  their own copies of the record format (`NativeRoot::DOMAIN_RECORD`, `NativeTask::LOG_RECORD`,
  `debug_log_probe.rb`'s `RECORD`) and two workarounds the split makes needless: `ProductionImage::Run.beside_report`
  with its `REPORT_LINE`, which allows a report line between any two characters, and the unanchored start of
  `Raspi4bShell.memory_fault_restart`. Fold the record patterns into `LOG_LINE_END` and delete the workarounds. A log
  line that lands inside a program line which itself looks like a log record (`dmesg`'s output) is not split off:
  the leftmost record start is the program's, so the program's fragment and the log line go on as one line and the
  fragment does not join the rest of its line; the format cannot tell the two apart.
* [Low] ABI, the boot records' word layouts (`-erx_record given` and `device`, and `function` in part): each form's
  words are written separately in four places, the C writer (`liberx/backend/core/boot_manifest.c`,
  `erx_boot_device_words` and its neighbours), the C comment and word maxima of `include/erx/boot_words.h`, the
  Erlang reader (`erlang/apps/erx/src/erx_device_record.erl`, `spec/2`) and the image packer's word counts
  (`tools/lib/erx/production_image.rb`, `GIVEN_RECORD_WORDS` and `DEVICE_RECORD_WORDS`), so a word added to a form,
  as the device record's power times were, is four edits kept in step by hand. Declare each form's words once in
  the ABI and generate the readers' layouts and the counts. Cost: about 40 to 60 agent calls.
* [Low] ABI, power lines (`abi/formats/vc_property.txt`, `fw_power_line`): a line's pin and its off and on states
  are three separately named limits (`vc_bt_power_pin`, `vc_bt_power_off`, `vc_bt_power_on`) that the manifest
  generator (`tools/lib/erx/manifest.rb`, the power row's firmware rows) finds by names it builds from the line's
  and each phase's, so a line's facts are a naming convention rather than one row. The ABI language has no
  construct for rows of constants (`abi/manifest.txt`'s `table` locates records in a binary manifest, and
  `translation` maps one enum to another, with no numbers), so one would be needed: one row per line with its pin
  and its state for each phase. Cost not judged.
* [Medium] `test/host/book_test.rb`: the design's tool tests "The whole book builds" and "Same bytes" are missing; no test runs cmark-gfm (two builds of the whole book were compared by hand and were identical).
* [Low] `tools/build_book.rb`: `--out build/site` replaces a built site with a book-only tree (both write the site's marker); two concurrent builds into one directory can fail with a bare `Errno` rather than `Erx::Error`.
* [Low] build, the native-jit copy's stamp (`tools/lib/erx/native_jit_runtime.rb`, `otp/erts/emulator/Makefile.in`
  `$(ASMJIT_PCH_OBJ)`): the stamp has no compiler version or clang resource-header identity, so after an LLVM
  upgrade moves the resource directory clang may refuse the old asmjit PCH and nothing restarts the copy
  (inferred, not checked against clang's source). Fix by construction: a PCH-inputs stamp file the PCH rule
  depends on, so OTP's make rebuilds the PCH itself.
* [Medium] tests, `test/host/erx_net_effect_test.rb:250` (`test_seeded_fault_fails_credit_counts_segments`)
  is timing-dependent: on a loaded host (a 610 s run) `erx_net_driver_tests` failed
  `dhcp_starts_when_the_link_comes_up_test` (line 383, `dhcp_sent(300)` saw `discover`) and timed out in
  `far_end_end_restarts_the_link` (`wait_gone/1`, line 427) before the seed's own failure, so the seed's
  expected name never appeared. The same tree passed in 456 s. The driver tests' fixed waits want to wait
  on the event, not a time.
* [Medium] build, the manifest checker's release artifacts (`tools/lib/erx/release_files.rb`
  `domain_artifacts`, `ProductionImage` `assemble`, `Release#build`): the archive's boot scripts
  and the `started` lists the checker reads agree only because both callers pass the same boots
  to both, and `domain_artifacts` compares only the scripts' names. Have the domain release's
  parts return their own artifacts, so what property 18's display client clause reads is what
  the archive boots by construction.
* [Low] build, property 18 (`tools/lib/erx/manifest.rb` `check_display_grants`): the converse of
  the display client clause, docs/design-display.md's "the display domain's release does not
  hold" `erx_win`, is checked nowhere; with `started` in the checker's context it is a few lines
  and a seeded test.
* [Low] build, property 18 (`tools/lib/erx/manifest.rb` `check_display_grants`): the check counts
  root's template's display grant once per slot of the system principal's `domains` quota, but the
  principal's configured domains take slots of that quota too, so each configured domain costs the
  display's outer budget a pixel area and a lane no session can use (QEMU virt's media domain, 8 MiB
  and 4 KiB of root_memory on each board; about 56 MiB over all the configured domains' slots). Count
  the quota less the principal's configured domains.
* [Medium] build, the media domain's rows (`config/manifest/qemu-virt-development.txt`,
  `config/manifest/raspi4b-development.txt`): its runtime limits, share, limits, domain, service and
  `media` facet are copied word for word in both board parts, kept in step by a comment; only the
  drive windows are a board's own. Move the six rows to the common part, `development.txt`, as the
  PCIe domain's are, and keep each board's `window diskN` rows in its part.
* [Low] build, `Manifest::Edit.without_domain` (`tools/lib/erx/manifest_edit.rb`, the drive windows'
  holders): `joined` is a flat list of both holders of each drive window, the removed domain
  included, which only the later `- [reference_of(domain)]` drops and only `.uniq` deduplicates
  against the windows on its units, and the "Given back" comment is one long sentence. A
  `drive_peer(window, domain)` that returns the other configured domain or nil, and the comment as a
  list, would read directly.
* [Low] tests, the manifest edits of the domain tests (`test/fixtures/manifest_context.rb`, `DOMAIN_ROWS`
  and `SESSION_FACETS`; `test/host/manifest_check_test.rb`, `dom_planner_test.rb` and
  `boot_manifest_test.rb`, their login_keys rows): each test removes the development manifest's
  configured domains and session grants through its own hand-written list of record patterns, so a new
  service or grant must be added to every list, and a list that files a row under the wrong kind fails
  only in the test that feeds it the other kind of source. Derive the removals from the manifest's
  structure instead, as `Manifest::Edit.without_sessions` already does for session grants: drop a
  configured domain with the services it serves and every facet granting them.
* [Medium] host tools, one build scaffold (`tools/lib/erx/raster.rb`, `rc_oracle.rb`, `fsimg.rb`): `source_record`,
  `locate` and its build record, `source_tree`, `compiler_identity` and `publish` are the same code three times.
  Fold them into one module that takes a source id and an output directory.
* [Medium] tests, the medium boot's device catalogue (`tools/lib/erx/medium_boot.rb` `DlDevices` and
  `DlDeviceView`): the expected devices are a hand-written copy of the site manifest's units, so a unit added to the
  QEMU `virt` platform breaks the `medium_boot` suite at whatever landing next runs it rather than in the change
  that added it. Derive the expected rows from the manifest compiler's normalized units and holders
  (`tools/lib/erx/manifest.rb` `unit_devices`, `unit_holder`), keeping literal only the ids and register window the
  suite sets up.
* [Low] development manifests (`tools/lib/erx/platform.rb` `manifest_source`, `config/manifest/`): a reader error in
  a board's composed manifest names the line of the joined text (`config/manifest:403`), not the file and line of
  `development.txt` or the board's part; pass the parts to `ABI::Syntax.parse` with their paths. The network
  domain's row is still written in each board's part because its `-erx_net interfaces` driver differs, a fact the
  platform record's net unit already states; deriving the driver would move the row to the common part. The
  measurements behind the common part's figures are in QEMU virt's part's comment, beside records it no longer holds.
* [Low] native_domain suite, the connection case (`test/guest/native_domain/guest.c`): its eval sits a few bytes under
  the boot page's 2,048-byte string limit (`boot_strings_max`), because every record's room is reserved at its
  longest; the `-erx_record` flag and the PATH word took it to the edge, and its names were shortened to fit. The next
  growth of boot words refuses its create with `EINVAL`. Move the eval's body into a module the guest loads, so the
  boot page carries only a call.
* [Medium] release slice, an empty `/data` (`include/erx/release_fs.h`, `liberx/release_fs.c`, `liberx/release.c`,
  `tools/lib/erx/pack.rb`, `tools/lib/erx/release_files.rb`): a domain the manifest grants no `data` facet has
  no `/data` mount and should find the root's empty, read-only `/data` directory there (design-files.md, "A
  facet's mount"), but the release slice cannot hold an empty directory: a directory is one only when some file
  path is below it, and a pack entry is a file or an image. So `/data` answers `enoent` and `ls /` does not show
  it. Give the pack index an entry kind for an empty directory (no data, prefix of no other path, which the open
  check already refuses), have the release file system's walk, lookup and listing answer it as a directory,
  extend the boot-image fuzz target and its corpus, and have the release write `system/data`.
* [Low] host tests, EUnit runs (`test/host/*_test.rb`): each test file starts `erl` for `eunit:test` on its
  own, and a logger report a case provokes can split EUnit's verbose line for that case on standard output.
  `erx_inspector_test.rb` sends the logger to standard error and matches verdicts on standard output alone;
  `erx_fs_test.rb`, `erx_ramfs_test.rb`, `erx_bt_group_test.rb`, `erx_line_test.rb`,
  `erx_console_reads_test.rb` and `erx_win_test.rb` silence the logger instead; the rest do neither. Give the host tests one EUnit runner that keeps the logger on standard error and returns the two
  streams apart, and move every suite onto it.
* [Low] tests, `test/fixtures/prog_profile_mutations.rb`: the rule helpers pass `[rule, value, reason]`
  triples and `places` passes `[kind, value, path]` triples; name them with `Data.define`.
* [Low] tests, EUnit cases under `test/erlang/` of this shape: after `monitor(process, P)` the
  case sends a third process a message or exit signal, with no signal to P, no other monitor and
  no blocking receive between, and then asserts P's exit reason. As in `erx_hostlink_tests`, P
  can end before the held monitor reaches it, and the case sees `noproc`. Candidates:
  `erx_console_master_tests.erl` (around line 330), `erx_domain_tests.erl` (around lines 179
  and 338). Wait for the monitor first, as `erx_hostlink_tests:monitor_in_effect/1` does; move
  that helper to a shared test module if more than one module needs it.
* [Low] tooling, `tools/lib/erx/erlang_apps.rb` (`check_modules`): an application's `.app.src`
  module list is compared with its `src/` only when a release is built, so `make check` passes a
  module added without its `.app.src` entry and every QEMU suite and `make check-boot-image`
  then fail. Run the same comparison for every application in `make check`, without building.
* [Medium] oracle log tree test (`test/integration/oracle_log_tree_test.rb`, `tools/lib/erx/oracle_hosted.rb`): the
  test assumes a /tmp cap of 160 MiB (`TMP_CAP`), but the hosted oracle takes the system
  domain's cap from the development manifest, 4 MiB, and runs its suites in /tmp/ct on it. Give the
  oracle's work directory a tree of its own, or derive `TMP_CAP` from the manifest.
* [Medium] benchmarks, `tools/lib/erx/bench_guest.rb` (`exchanges`, `transcript`):
  `tools/erx bench g3` times out at its `footprint` checkpoint on the development image,
  whose console starts root's session at boot. The `erl` line typed at the development
  warning starts the system domain's Erlang shell, then root's session takes the UART and
  its command shell reads the footprint expression (`rc: syntax error`). G3 has to say
  whose shell it measures (the system domain's, or the session's `erl`) and wait for that
  prompt before typing.
* [Low] host tests on FreeBSD, `tools/lib/erx/runner.rb`: the seeded-fault (mutant) binaries
  that abort by design dump core into the tree root (`mutant-*.core`, `page.core`,
  `object.core`; FreeBSD's `kern.corefile` is `%N.core` in the working directory), 17 files
  per `make check`. Test commands should run with `RLIMIT_CORE` 0.
* [Medium] build, the Raspberry Pi 4's card (`tools/lib/erx/boot_partition.rb`, `tools/lib/erx/bl31.rb`):
  `LICENSE.tf-a` is TF-A's `docs/license.rst` alone, whose BSD-3-Clause text carries only TF-A's placeholder
  copyright, and none of the notices of the third-party code BL31 links (TF-A's libc, libfdt, compiler-rt's
  builtins). The website offers the card, so BL31's link closure needs its notices beside the armstub, as
  the packer gathers them for the boot image (`NOTICES`).
* [Medium] build, the Raspberry Pi 4's card (`tools/lib/erx/boot_partition.rb`): `docs/design.md` ("Licenses
  and notices") says the same `NOTICES` sits beside the boot image in each slot's boot partition, but the
  card's layout has none beside `kernel8.img`; the production image's `NOTICES` is only inside the image
  (`system/NOTICES`). Write it into the boot partition, from the packer's notices, and have the card's test
  check it.
* [Low] build, `tools/lib/erx/source_revision.rb`, `tools/lib/erx/boot_partition.rb`: the `dirty` flag reads the
  tree by git's ignore rules, so a file that the checkout's `.git/info/exclude` hides but the build globs is not
  counted, and the card's record and the image's build facts read the revision at two times of one pack, so a
  file removed between them can leave a clean record. Derive the flag from the pack's own input catalog, read
  once per pack.
* [Low] build, the website (`.github/workflows/site.yml`, `tools/lib/erx/site.rb`): the card's record is checked
  against the commit the page links, but the demo image is not, though it carries the Fiasco kernel's GPL-2.0
  files; check the image's receipt against that commit the same way.
* [Low] build, `tools/lib/erx/boot_partition.rb` (`lay_out`) and `tools/lib/erx/build_facts.rb`: the card's record
  and the image's build facts each read the source revision, so a commit or stash during a pack can leave them
  naming different revisions. Read it once in `ProductionImage` and pass it to both.
* [Medium] build, the packer's `NOTICES` and `docs/design.md` ("Licenses and notices"): a file of
  erXos's counts as third-party for its notice when its SPDX line names a third-party license, but
  `erx_tcp_cc`, `erx_tcp_cc_newreno` and `erx_tcp_cc_cubic` translate BSD-2-Clause FreeBSD files, so
  their SPDX line is erXos's own `BSD-2-Clause` and their FreeBSD copyright headers may be left out
  of `NOTICES`. Classify erx_net modules by their `%% FreeBSD:` header lines (or NOTICE-freebsd)
  instead, and say so in the design; check what the packer does today first.
* [Medium] tests, a program's window (docs/design-files.md, Verification, "A program's window" and the
  cases after it): `test/erlang/erx_win_dev_tests.erl` covers the display's side over a real `erx_winfs`
  with the test as the tree's 9P client: the corpus as plain-name walks, a window removed and remade (its
  label checked, not its rectangle), a resize read through `ctl`, a killed connection, and the clipboard's
  fids. Still open: the corpus through a test program and the handler's resolver (`/dev/kbd/../ctl`,
  `/dev/./wctl`, `mkdir /dev/w1`), a `d` drawn after a resize and its present at the new size, the seeded
  trees that relay any name to the window's directory or walk each relayed open by name, the descriptor
  case, the refused-rectangle resize and the child case.
* [Medium] tests, `tools/lib/erx/programs.rb` (`pipe_hand`, `install`): no program in the programs
  suite waits on a pipe, so dropping the doorbell's bind from an install would leave every case
  passing, and only a refused bind (`install_refused`) is injected: a pass refused partway and a start's
  or an install's answer that cannot be allocated are not, nor is a check of what holds and copies
  remain after them. The QEMU tests of hand-offs between domains that the `erx_prog_handler` item
  names, with a program reading and writing its ends, establish them.
* [Low] QEMU harness, `tools/lib/erx/programs.rb`: the programs suite shows that `port_close/1` on a
  running program closes its port, reports nothing and gives back the gate worker's registrations,
  but not that the program's spaces stopped, since a close reports nothing to the session. Check
  the anchor's end with status `ERX_EXIT_SIGNAL` + SIGKILL from the session, through kernel trace's
  `space_end` (as `native_trace` reads a task's) or the inspector, once a session may read either.
* [Low] QEMU harness, `tools/lib/erx/programs.rb`: the suite packs its programs as file entries,
  which `erx_fiasco_task_image_map_body` copies into the space. docs/design-runtime.md, "Programs as
  ports", step 3 maps a boot-image program from its slice with its code shared, the image-entry path
  (`task_segment_share`), which no program of a session runs yet. Pack one as an image entry
  inside the domain release and run it.
* [Low] `tools/fuzz/lane_writer_fuzz.c`: the lane writer's fuzz target never puts an item marked
  `whole`; the channel's host test (`test/host/prog_channel_test.rb`) covers the all-or-nothing
  put, the whole-record need and the refusal of a record larger than the area.
* [Low] `test/host/prog_channel_test.rb` (`test_seeded_faults_are_caught`): the planted fault
  "the lock is let go of inside a frame" (`.whole = false`) is caught by case `two` only when its
  threads interleave inside a frame, so under a loaded full `make check` the case can pass on
  the mutant and the test fails. Make case `two` force the interleaving (a barrier between the
  frame's parts) instead of relying on timing.
* [Low] QEMU harness, `tools/lib/erx/programs.rb`: the inbound decision
  (`liberx/program/inbound.c`) is tested on the host only; no `programs` case sends a program a
  malformed later frame (a non-frame record, a nonzero zero word, a report past
  `ERX_PROG_REPORT_MAX` or one the profile refuses) and expects 127. Add one when the session can
  write a raw record to a program, or once `erx_prog_handler` sends reports.
* [Low] QEMU harness, `tools/lib/erx/programs.rb`: no programs case delivers a due notice as
  `{erx_channel, Port, Frame}`, since a frame that makes a notice due names a pipe end, which no
  program holds until `erx_prog_handler` installs one. The note cases cover the decode, the credit's refusals and a
  request's delivery, and the host credit test covers a notice's delivery; add a notice case with
  the first program that holds a pipe end.
* [Medium] tests, `tools/lib/erx/system_domain_regrant.rb`: the re-grant boot's connection room
  has no slack (`MORE_CONNECTIONS = 2`, root_1's session limits `connections 1`). After erts
  halts, each introduced pair row is freed only when its survivor lets go, so erts's next
  incarnation is introduced only because its boot outlasts that release; a slow survivor on a
  loaded multi-CPU cell would leave a grant at `none` and fail the cell. Wait for the old pair
  rows to go (or give the room one row of slack) if the cell flakes.
* [Medium] tests, `test/erlang/erx_domain_tests.erl` and the QEMU suites: design-system.md "A
  session's request" verifies the `machine` mint over `erx_domain_fake_lib` (a template the
  row grants gets one grant started with its principal's name, root's does not) and has a
  `machine_end` suite whose principal `clock` holds no grant. Neither is built: the
  session_domain suite's reboot boot covers root's session, whose grant names root, and a
  session without the grant is covered only by the shell's `no_facet` case in
  `erx_cmd_reboot_tests`.
* [Medium] SH1 check, `tools/lib/erx/command_needs.rb` (`SERVICES`): the hand-kept table lists
  `net`, `apps` and `machine`, the services whose facets commands declare, though
  design-shell.md says the check proves SH1 for every service; a command naming a module of
  `inspect`, `log`, `data`, `display`, `web` or a driver's control service passes, and a new
  service is covered only once someone adds its row. Derive the table instead: the manifest's
  `service` rows name a server domain and an interface, not the modules behind them, so the
  derivation needs one declared fact per service naming its server's modules. `inspect` and
  `log` also need their server modules told apart from the client modules of `erx` that every
  domain runs and the shell calls: `erx_inspector` is called by the commands `top` and
  `service` and by `erx_render` and `erx_shell_runner`, which are no commands, so listing all
  of `erx` under `inspect` would refuse the shell itself.
* [Low] tooling, `tools/lib/erx/erlang_apps.rb` (`APPLICATIONS`) and `release_files.rb`
  (`SYSTEM_APPLICATIONS`): the application order is kept by hand "in dependency order", and
  nothing checks it against the `.app.src` files' `applications`; systools quietly reorders a
  release that breaks it, so an application listed too early pulls its dependencies ahead of
  the applications before it in the system boot (as `erx_shell`, before `erx_code`, would pull
  `erx_domain` and `erx_starter` ahead of `erx_code` and `erx_uart`). Check that the order
  is a topological order of the `.app.src` dependency graph in `make check`.
* [Medium] packer, `tools/lib/erx/production_image.rb` (`build_test_image`): a test
  image's `domains:` is checked against no manifest row, since the test manifest is the
  development one grown. Build test images' domain boot scripts from their manifest's
  rows, as the production image does.
* [Low] test, `test/host/sanitizer_environment_test.rb`: TSan reports nothing for the racing program in about one run
  in five hundred with 16 runs at once, even with the two increments ordered in time and both threads alive; the
  test retries up to three times. Why TSan misses a plain unordered write pair is not known; find out before
  relying on a single TSan run to show a race.
* [Medium] sanitizer environment of host tests, `test/fixtures/sanitizer_environment.rb`: a test run directly with
  `ruby` gets the sanitizer policy and llvm-symbolizer only if it requires that fixture (through `generated_tree.rb`
  or directly) or passes `Erx::SanitizerEnvironment.call` itself. A new test that runs a failing sanitized program
  without either falls back to macOS's `atos`, which can hang until the test's deadline. Load the fixture from one
  place every test loads, or add a check that fails on a test with `-fsanitize` that reaches neither.
* [Medium] build memo, `tools/lib/erx/build_memo.rb`: a warm `check-qemu --suite medium_boot` still runs the native
  runtime builds (OTP make walks, about 25 s of steps: `runtime-emulator`, `runtime-preloaded`, the Erlang apps),
  the pack-time Fiasco audit (70 `fiasco-audit-member` steps) and about 40 s of the orchestrator's own Ruby
  (FiascoInputs hashes all 338 MB of `fiasco/` and its private copy on every build, `Runtime.source_digest` hashes
  `otp/` three times per image build, CompileMemo digests the system header trees once per `compile_all`). Key the
  runtime builds on `Runtime.source_digest`, musl, the sysroot's inputs, the host OTP and the compiler; cache file
  digests by (path, size, mtime, inode) with a racy-time check; run independent steps (the two runtime flavours,
  compiles) in parallel.
* [Low] build memo, `tools/lib/erx/compile_memo.rb`: a quoted include that climbs out of its includer's directory
  (`#include "../x.h"`) and was found through an `-I` directory is not keyed against a file of that name appearing
  above the includer, which would then come first; the native sources use none. Key each quoted include's name
  relative to its includer, or refuse to store a compile whose dependency names `..`.
* [Low] build memo, `tools/lib/erx/build_memo.rb`: `build/memo` grows by one entry per distinct compile and is never
  pruned. Drop entries no build has restored for some number of builds, or keep a bounded number per source.
* [Medium] build memo on Linux hosts, `tools/lib/erx/build_memo.rb` `REUSE`: the operating system's directories
  (`/usr/bin`, `/bin`) are named by the kernel's release, which on Linux does not change with a package upgrade, so
  on Linux the memo reuses nothing and every step runs (its reuse tests then fail). Name those programs by identity
  or by the package database's state, then enable reuse there.
* [Medium] build memo, `tools/lib/erx/build_memo.rb` `program_identity`: a program is named by its own install's
  `lib` directory, not by the libraries it loads from other packages (`cc1` loads Homebrew's isl, mpc, mpfr, gmp,
  zstd), and `/usr/bin`'s Xcode shims (`gcc`, `cc`, `m4`; the Fiasco kconfig's `HOSTCC = gcc`) are named only by
  the macOS release, not by the active developer directory. Key each program's load-command closure (`otool -L`,
  `ldd`) and `xcode-select -p` with its clang, or point the inherited build's host compiler at the keyed clang.
* [Low] build memo, `tools/lib/erx/compile_memo.rb`: clang leaves out of `-MMD` a header included under
  `#pragma GCC system_header` and an `-I` header a system header probes with `__has_include`; the system trees are
  digested once per `compile_all` and a dependency's change during a compile is caught by mtime only; two builds
  storing one key race (`Errno::ENOTEMPTY`). Switch the memo to `-MD`, re-digest before storing, and treat a lost
  rename as success; none of these arise in the tree today.
* [Medium] tests, `test`: the `medium_boot` suite's `release-shell` checkpoint timed out on the first run after a
  fresh tree twice (master ee3bfe47 and branch mb-incr), the 1-CPU boot's serial log showing the shell's banner
  interleaved with the domain ERTS's "hold executor slots" line; the next runs passed. Find whether the checkpoint
  needs a whole line that concurrent console writers can split.
* [Medium] build tree of generated files, `tools/lib/erx/generated.rb`: `tools/erx`'s entry `ensure` releases
  `build/gen.lock` before any compiler runs, so the long readers that follow do not hold it: the hosted liberx
  compiles and OTP's make with `-I$(ERX_GEN)` in `runtime.rb`, the fuzz compiles, the test pool's compilers, the
  Fiasco input capture, and `Checks#generated_sources`, which lists the tree after its `ensure` returned. With a build
  running in one terminal, an edit to a generator's input followed by any `tools/erx` command in another regenerates
  the tree under it, and `swap`'s two renames leave no `build/gen/` between them: a compile fails with `ENOENT`, or,
  silently, the chokepoint listing finds no or few generated files and `Chokepoints.enforce` passes having checked
  less. A translation unit that opened one generated header before the swap and resolves another after it compiles
  against two trees at once, which still builds while the two agree on types. The Ruby loaders
  (`Erx::Generated.require_ruby`) already read under the lock. Fix: have `ensure` return a tree value that the
  libraries take, over versioned, never-rewritten trees (`build/gen.d/<digest>` behind a link replaced by rename,
  each resolved once per build), or have long readers take the lock shared (a `Generated.reading(root:) { |tree| ... }`
  section); and take the chokepoint listing from the stamp's outputs, refusing a missing file.
* [Medium] build tree of generated files, `tools/lib/erx/generated.rb`: whether `build/gen/` is current when a
  compiler reads it rests on the process entry having run `Generated.ensure` (tools/erx before it loads its
  libraries, `test/fixtures/generated_tree.rb` in tests, each standalone script), because `Generated.path` and
  `include_flags` are pure functions of a root. A test or script that skips it compiles against a stale tree. Make it
  hold by construction: ensure returns a tree value (output root, paths, include flags, the stamp's outputs) that
  build libraries take instead of a root, or readers check the stamp (no regeneration) and refuse a stale tree.
* [Low] build tree of generated files, `tools/lib/erx/runtime.rb`, `core_archive.rb`, `test/host/*_test.rb`: the
  generated tree's include directories are spelled out by hand in each FLAGS constant (`-I build/gen -I
  build/gen/include ... -I build/gen/kernel/generated`) and in host tests beside `Generated.include_flags`. No file
  of the tree sits at a generated path (`Generated.ensure` refuses one), so their order decides nothing; derive
  every list from `Generated.include_flags` and drop the repetition.
* [Low] host tooling, `tools/lib/erx/` (QEMU suites and harnesses, e.g. `medium_boot.rb`, `native_irq.rb`,
  `deterministic_transcript.rb`): about a dozen error and verify messages quote guest text with `String#inspect`
  instead of `Erx::Terminal.escape`, the host terminal's one escaping function. `inspect` escapes control bytes, so
  nothing reaches the terminal raw, but the one-escaper-per-sink rule holds only by convention; route them through
  `Terminal.escape` and add a chokepoint check.
* [Low] tooling, `tools/lib/erx/oracle_comparison.rb:104`, `oracle_qemu.rb:203-213,232,239`: the
  oracle comparison's host side has gaps. (1) A repeated sequence number keeps the first copy
  (`frames.compact.uniq(&:first)`), so a stray or forged frame wins over the real one; the CRC is
  integrity, not authentication, and a frame appended after the last real event goes undetected
  by the sequence logic (state it next to the event-frames residual above). (2) `boot_guest`
  catches errors from `qemu.run` only; an unreadable `report.json` (`JsonInput.parse`) or a
  serial log over 256 MiB (`BoundedFile.read`) raises out of `OracleQemu#run` and aborts
  check-oracle mid-loop; map both to a host state, or to `failed` when the guest booted. (3)
  A `CommandError` from `qemu --version` timing out maps to `timed_out`, and a QEMU or HVF crash
  after the bootstrap memory line maps to `failed`, so host problems read as erXos's; the
  `cancelled` branch (line 208) is unreachable from `run_guest`, which passes no `cancelled:`.
* [Low] tooling, `tools/lib/erx/libc_test.rb`: libc-test's tasks link liberx's clock
  (`liberx/backend/fiasco/arch/aarch64/clock.c`) through their own generated Makefile with
  `--strip-all`, not through `NativeRoot#build`, so `CounterReads` never reads them and
  could not name the function in a stripped program. Link them through `NativeRoot`, or
  run the check before stripping.
* [Low] tooling, fetched source paths: `tools/lib/erx/libc_test.rb:24` spells libc-test's
  unpacked directory (`libc-test-63e36e9`) by hand, so a pin bump in `deps.lock` fails it with
  a missing-file error, and it reads the tree without checking its provenance record. Route
  it through `Dependencies#fetched_tree`, which has no other caller until then;
  `RcOracle::Build#source_tree`, `Raster`'s `source_tree`, `MemdrawBuild#ninefront_tree` and
  `SiteV64.fetched` each repeat the same check of `.source.json` by hand.
* [Low] tooling, `tools/lib/erx/libc_test.rb:158,270-279,454-457`, `tools/lib/erx/setup.rb`: (1)
  Every serial line between a test's run and end lines that matches `FILE.c:N: ` is
  attributed to that test, including kernel or root C output; a spurious disagreement, never a
  false pass. Require the `src/` path form `t_error` prints. (2) The libc-test make rules
  depend on sources only, and `forget_programs` deletes only `.elf`, so objects built under old
  `FLAGS` are reused; hash the flags into the rule or delete the objects when they change.
  (3) `setup.rb`: the source steps' `deadline: 300` is never used. (4)
  `leftovers` reads the flavour out of `step.argv`;
  store it on `Step`.
* [Low] `tools/lib/erx/interpreter_image.rb`: the check reads the linked program's symbol table, so a link that
  discards locals (`-x`, hidden visibility turned local) could hide C++ while keeping `erl_start`. The root's link
  strips debug information only. Check the link's input list (LLD's `--trace`) as well, which no stripping changes.
* [Medium] `test/guest/native_irq/guest.c`: the line's unbind and rebind come before the first typed character, so
  nothing checks that a line still fires after it was delivered, acked, detached and attached again. Type a third
  character after the rebind and add its checkpoint to `tools/lib/erx/native_irq.rb`.
* [Low] `test/guest/function_api/cases.c`: the hosted function-API binary exits 0 when a case prints `FAILED`, so only
  `hosted_function_api_test.rb`'s comparison against the expected lines catches a failure. Exit nonzero when any case fails.
* [Low] `tools/fuzz/boot_build_target.rb`: the boot fuzz targets do not require that any input is accepted, so a target that
  refuses everything passes, and the script copies the limits layout by hand rather than from `abi/erx_abi.txt`.
* [Medium] `libc-test` on native Fiasco, `tools/lib/erx/libc_test.rb`:
  `regression/malloc-brk-fail` passes at 4 CPUs and runs past 60 s at 1 CPU
  under TCG, cause not found, so it is out of the canary set, and
  `check-libc-test tcg 1` would fail on it. Every test has a verdict at 4 CPUs
  under TCG (`test/conformance/libc-test-verdicts.txt`; `~/erxos-history`
  `f6d3e4a`, `libc-test/2026-11-05-tcg-4cpu`); runs at 1 CPU and under HVF
  have not been held to the table.
* [Medium] tools, `tools/lib/erx/pack_provenance.rb`: a `compiled` receipt declares its sources and names no `.hrl`; nothing ties a beam to them, and a `release` pack accepts it. Derive them with `erlc -M`, and hold them under a registered import.
* [Medium] tools, `tools/lib/erx/release.rb`: `boot_file` puts paths into an Erlang expression, so a checkout path holding `"` or `\` breaks or changes it. Pass them with `-extra`.
* [Medium] tools, `tools/lib/erx/production_image.rb`, `Run.record_words`: it predicts the root's device records with a second copy of `devices_read` (`liberx/backend/core/boot_manifest.c`), reading `include/erx/device_kinds.h` by pattern, and counts no record for a framebuffer row the system domain holds, whose record depends on the firmware's tree. Take the count from the root's own record walk over the manifest (the host build `boot_manifest_test.rb` runs prints the records) and delete the copy.
* [Low] tools, `tools/lib`: about 75 `FileUtils.mkdir_p` calls make directories without `OutputDirectory`, so a file in the way (on macOS also one whose name differs only in case, as `build/fiasco/NOTICES` for `notices`) fails with a bare `File exists` instead of naming it. Sort them into staging directories inside a `mktmpdir`, which are safe, and build output directories, which go through `OutputDirectory.prepare`; a chokepoint check could then refuse a new direct one.
* [Low] tools, `tools/lib/erx/boot_image.rb`: `BootImage#build` removes its directory before `OutputDirectory.prepare` checks the path, so a `build/` that links out of the tree has the linked directory removed. Clear it through a check first, as `ProductionImage.clear_directory` does, with a test like `production_image_test.rb`'s link test.
* [Medium] tools, `tools/lib/erx/fuzz_drivers.rb` (`target_names`): `tools/erx gates` and `check-fuzz` load every fuzz driver that declares `targets=` into the tool process, and the drivers load test fixtures (`tools/fuzz/host_metadata.rb` loads `test/fixtures/sysreg_fixture.rb`), so a driver that loads `generated_tree` would make those commands need an LLVM clang again, past `check_tool_loads`, which sees only direct loads. Read the target names in a child process or from the driver's `erx-gate:` header, so no driver code enters the tool process; and make `test/fixtures/sanitizer_environment.rb` and `generated_tree.rb` explicit calls rather than effects of being loaded.
* [Low] tests, `test/integration/runtime_console_test.rb` (`make check-runtime-hosted`): the cases that start the Erlang shell wait for `1> ` at the start of a line, but the hosted system domain is a named node and its shell prompts `(system@erxos)1> `, so every `with_erxos` case times out before it begins. Match the prompt with its node name, or make the patterns node-agnostic as the `Ctrl-G` case is.
* [Medium] tooling, configured-domain ids in the QEMU harnesses: `MediumBoot` (`NETWORK_ID`, `STORAGE_ID`, `DOMAIN_IDS`, `FREE_ID` and the catalogue rows of `DlControl` and `DlDevices`), `SystemDomain`, `SessionDomain::FIRST_SESSION`, `Regrant` and `DeviceGive::RESTART_ID` each re-derive by hand that configured domains boot in name order and that each later create spends an id, so adding a configured domain edits six files. Derive every id and row from one helper that sorts the manifest's configured domain names with the cell's added rows.
* [Low] test, `erx_erofs`: the fixtures fsimg writes hold no hard link (fsimg writes none), no chunk-based
  file (incompatible bit 0x4, which the reader refuses) and no regular file in the plain layout with a
  partial last block, so no case reads a shared inode (nlink 2) or checks the chunked refusal or that
  tail; each can be made by patching `compact.img` in the EUnit cases and fixing its superblock checksum.
* [Low] storage, F2FS device numbers (`erlang/apps/erx_f2fs/src/erx_f2fs_request.erl`, `attr/1`): a
  character or block device's getattr leaves `rdev` out of `valid`, since the encodings in its address
  array are Linux's and no source read in the task gives them (open question 7 of the F2FS facts
  record). Settle them from the facts record or the oracle guest, then answer `rdev`.
* [Low] storage, F2FS readdir over a damaged child (`erlang/apps/erx_f2fs/src/erx_f2fs_request.erl`,
  `dirents/3`): an entry whose inode fails a check fails the whole readdir with `eio`, so one damaged
  inode hides its directory's other names. Decide in design-f2fs.md's "Directories" whether such an
  entry is left out, listed with its dentry's type and a qid without the generation, or fails the call.
* [Medium] test, F2FS listing (`test/erlang/erx_f2fs_listing.erl`): cost grows faster than the tree on
  hostile shapes. Each entry of an inode with K names carries its K-path link class, so K names cost
  O(K^2) once the listing is copied or compared (3,000 links to one inode: about 500 MB flattened); a
  class representative (the least stated path) would make it O(N) but changes the decided form. Each
  entry holds its whole path, so a directory chain of depth d costs O(d^2) (depth 4,000: about 640 MB);
  a bound on a path's joined length, refused in the walk, would cap it. A regular file is hashed once
  per name, not per inode, and no listing bounds the bytes it folds, so a sparse file of F2FS's
  largest size, or many links to it, ends only at the test's deadline.
* [Medium] test, F2FS workloads (`test/erlang/erx_f2fs_workload.erl`, `erx_f2fs_interp.erl`,
  [design-f2fs.md](design-f2fs.md#testing-on-the-host)): the host slice runs small geometries and five
  of the six profiles. The near-full profile and the `enospc` margin rule are not built (the cleaner is
  in the volume); until then an `enospc` fails a run. The host runs of `make check-oracle` (the large sparse geometries, the
  Linux-made feature sets, many seeds) have no cells yet; concurrent clients are not built; the trace
  does not place the checkpoint timer's commits as `sync`s, since every test volume runs with a
  day-long period; the slice's time is printed by `test/host/erx_f2fs_workload_test.rb` but not
  checked against its 30 s. The volume tests' reader (`erx_f2fs_volume_tests:volume_reader/2`) never
  forgets the nodes it walks and leaves each directory handle open, so a volume test's listing holds
  every inode it read until the volume or the test's process stops; the volume backend
  (`erx_f2fs_backend_volume.erl`) reads its listings in a process of its own, whose end releases them.
  The backend folds the writes of a short answer into one reply and does not check that a short answer
  ends at the 64-block cap. The `file` backend is a further backend of the same interpreter.
* [Medium] test, F2FS power-cut harness (`test/erlang/erx_f2fs_harness.erl`,
  [design-f2fs.md](design-f2fs.md#the-power-cut-harness)): the host slice runs the stale-block,
  namespace (C15-C17), freed-section and unlinked-room workloads and the format's cut, the host runs add the churn, and the table holds
  five seeded faults. Missing fixed workloads: large truncates and unlinks of large files with
  checkpoints between their steps, and each file extended after the restart, with the seed "the size
  raise without its truncate": the volume checkpoints inside a request only on its timer or a room
  round, so no fixed workload places one between a truncate's steps, and a file of the 65 nodes a
  second step needs spans 265 MiB, which each state's listing would hash; concurrent `fsync`s;
  directory growth past several levels (the slice grows one past its first block); and Linux images
  with chains, which come with replay. The churn (`erx_f2fs_harness_tests:churn/0`) overwrites 8-block
  pieces for three times the 2,048 blocks the small geometry offers, not twice as
  `erx_f2fs_clean_volume_tests:churned/1` does: a fresh volume has 14 free sections, about 7,168
  blocks, so twice fits beside the fill and checkpoints alone free enough sections, and the seed "the
  cleaner never due" passed; at three times it answers `enospc` at request 628. Its payload tags run
  past 255 and `erx_f2fs_workload:payload/3` keeps only the low byte, so a few overwrites of a piece
  write the bytes an earlier one did and the stale-block check cannot see them (keep tags under 256
  or have `payload/3` refuse larger ones). The seed "the pairs installed last first" does not apply: the volume
  answers a write past 64 blocks short and the client writes the rest as writes of its own, so a
  checkpoint between them commits a prefix. The seed "prefree sections freed at the last block's
  write, before its flush" cannot be planted: the volume adopts a commit, and with it the free set,
  only after that flush, in the one process that sends every write, so no write follows the last block
  before its flush is answered; the freed-section workload reaches C1 and C6 without a seed, and
  nothing checks from the journal that its second file's writes land in the freed section. Of the
  fixed workloads the host runs run the stale-block one and the churn, not the namespace,
  freed-section, unlinked-room or format cases. The host runs' part (`erx_f2fs_harness_tests:deep/0`)
  and the churn's seed run only under `ERX_F2FS_DEEP=1` of `test/host/erx_f2fs_harness_test.rb`, not
  from `make check-oracle`; with four seeds of each profile and the churn it took 3,093 s of the
  host runs' 2 h on an Apple Silicon host under stock OTP's JIT emulator, on a loaded machine
  (the churn 21 phases, 103 states; fsync_chains seed 3 alone 74,920 states).
  The backend's request funnel (`erx_f2fs_backend_volume:request/2`) forgets the walk holds the
  volume records for the grant, so a volume that placed a hold on a node it never answered would be
  forgotten for it and pass; recording the nodes `walk` and `make` answer, forgetting those and then
  checking that `erx_f2fs_core:walked/2` is empty would catch that too. `listing/1` relies on the
  volume handling its reader's `DOWN` before the caller's next request, which Erlang orders only per
  sender pair, so an interpreter run after a sync could see an orphan reaped one request late. The recount checks `valid_block_count` against the SIT,
  which the same bookkeeping wrote, and `valid_inode_count` against the tree's inodes; it does not
  count the blocks each inode reaches, so a block a file reaches that the SIT marks free, or one
  marked valid that nothing reaches, passes it, and its equality will refuse a Linux image whose
  `NEW_ADDR` slots the header counts. The harness's journal phases and cut states duplicate the
  narrower `cuts/3` of `erx_f2fs_volume_tests.erl`, which should become a caller of
  `erx_f2fs_harness:states/2`, and its request loop repeats the interpreter's client fold; the
  every-sector family of a phase of two wholly changed blocks is 65,536 states, about 17 minutes. A
  phase that writes one block twice is refused, not modelled, which no write of the volume makes; the
  model has no discards and no `fsync` states, which come with their stages.
* [Medium] test, F2FS corpora (`test/erlang/erx_f2fs_corpus_tests.erl`): the corpus test checks
  features and segments per section, not `-a` or `-e cold`. The codec's fuzz target takes its
  superblock and checkpoint seeds from the corpus images, but not yet their NAT, SIT, summary, inode
  and dentry blocks, which design-f2fs.md's "Reading the medium" asks for and which wait for stage 2's
  walk of each image's trees. The corpus seeds add few shapes: every image's packs are header-only
  and none sets `SB_CHKSUM`, so weighting distinct shapes rather than images would serve better.
* [Low] test, F2FS corpus reader (`test/erlang/erx_f2fs_corpus.erl`): the zstd context sets no
  `windowLogMax`, so a hostile frame can make it allocate zstd's 128 MiB window cap; a file's form is
  derived from its source id's prefix, which a third form would want in its deps.lock row; no case
  covers bytes after a stream's end; and the fuzz runner, unlike the corpus test, does not check
  `fetched?` first, so an unfetched corpus fails as `{file, enoent}` without the fetch command.
* [Low] test, F2FS listing's `file_reader/1`: OTP's file_info holds `st_rdev`, `st_dev` and `st_ino` in
  32 bits (`otp/erts/emulator/nifs/common/prim_file_nif.h` l.87-89), so a device whose major or minor
  needs the high bits of a 64-bit `dev_t` decodes to another number, and on a host file system with
  64-bit inode numbers two inodes equal modulo 2^32 share a link class; trees of F2FS (32-bit nids)
  and devices with small numbers are not affected. The listing module's lines exceed 80 columns.
* [Medium] test, F2FS oracle guest's checks (`tools/lib/erx/f2fs_oracle_guest.rb`,
  [design-f2fs.md](design-f2fs.md#the-linux-oracle-guest)): it runs `fsck.f2fs --dry-run`, an
  `ro,norecovery` mount and its listing, Linux's own fresh formats and the corpus listing comparison;
  it has no `fsck.f2fs -l` field comparison, no recovery mount, no device-mapper snapshot under the
  mount, and no Linux-to-erXos images of its own making. Whether 7.0.0-34-generic loads the
  `snapshot`, `flakey` and `log-writes` targets is unverified. The design's other sections still name
  Linux v7.3.4 as the behaviour matched, which is what the facts records read; the guest's kernel is
  7.0.14, so a fact on which the two differ needs a probe before a check rests on it.
  The target batch of [design-f2fs.md](design-f2fs.md#the-guests-batches) is unbuilt: erXos's F2FS,
  the harness and the generator on the guest's OTP from an EROFS disk, Linux's mounts through a
  device-mapper snapshot, Linux's own churned and `flakey`-cut images, and Linux's own cuts.
  Whether `fsck.f2fs` reports a wrong SIT type in
  erXos's writer with a line other than the controls' `[FSCK] fixing SIT types` is unverified;
  an erXos image with one planted wrong SIT type in the formats batch would settle it.
* [Medium] test, F2FS oracle guest's channel (`test/f2fs/oracle_guest.sh`,
  `tools/lib/erx/f2fs_oracle_guest.rb`): the guest's lines share the serial console with the kernel and
  every command's stray output, so an oops on a hostile image mid-line refuses the whole batch; a
  virtio-serial port of its own would end that by construction. Linux's tree record is read by
  `erx_f2fs_listing:record_reader/1`, whose malformed and mutated records an eunit property covers
  (`erx_f2fs_listing_tests`), not a `check-fuzz` target of its own.
* [Low] test, F2FS oracle guest's reader: the UEFI firmware is QEMU's own beside the
  `qemu-system-aarch64` on `PATH`, not pinned (its SHA-256 is in each history record); the guest test
  re-formats erXos's three images on every run rather than caching them by the format plan's inputs.
* [Medium] test, F2FS guest's root disk
  ([design-f2fs.md](design-f2fs.md#the-guests-batches)): the probe booted Ubuntu 26.04's arm64
  cloud image under Lima; the oracle guest boots it under QEMU (history record
  `notes/f2fs-oracle-2026-11-27`, commit `29fa279`). Settle by probe before building on them: that
  `flakey` drops writes after a chosen point as the Linux cut needs; that Homebrew has no f2fs-tools
  formula and Apple's container kernel has no F2FS, which the design states as unverified; and xfstests'
  `replay-log`: its pinned commit, and that it builds in the guest and replays a `log-writes` log onto a
  snapshot up to a chosen entry.
  makes is unverified.
* [Low] test, `test/integration/runtime_prim_file_test.rb`, `test_seeded_walk_in_place_removes_the_victim`:
  the `walk` seed rewrites every walk to act on its own fid, but the client walks from `NOFID`, which no
  walk may take as its new fid, so the seeded client's mount of `/t` answers `einval`
  (`prim_file_compare:seeded/1`) and the case fails before it reaches the fault. Re-aim the seed at a walk
  the client sends from a fid of its own, or drop it if no path operation sends one.
* [Medium] test, `test/integration/runtime_prim_file_test.rb`: the open-file cases (`OPEN_FILES`) are
  hand-written expectations rather than the same calls run on stock over a local directory, which the
  oracle rule asks for. Known differences from stock: `position(Fd, {bof, 1 bsl 64})` answers `einval`
  where stock answers `badarg`; a `pread` at a negative offset through a write-only descriptor answers
  `ebadf` where Linux answers `einval`; `read_file` of a file whose `getattr` size is 0 answers `<<>>`
  where stock reads to the end.
* [Low] test, `test/host/space_test.rb`: `test_the_drops_of_a_hold_race_under_thread_sanitizer` fails on this host:
  the seeded relaxed drop exits with an error, but its log holds no `ThreadSanitizer: data race` line (the
  assertion reads an empty log). Seen twice in a row on Apple Silicon macOS with Homebrew LLVM 23.1.3, under
  `make check` and alone. Find whether the log path or TSan's report is missing before trusting the seeded race.
* [Low] Oracle, pid text (edit 18): OTP cases that write a local pid as `"<0.N.S>"` get `badarg` in a runtime
  that is alive with a nonzero creation: compiler `core_fold_SUITE:coverage`, emulator `guard_SUITE:guard_bifs`
  and a case of stdlib `qlc_SUITE`. The hosted runtime is not alive, so they agree there; give them rows in
  `test/oracle/hosted_known_differences/` once an oracle run's runtime is a node.
* [Low] Page funnel tests, `test/host/page_test.rb` and
  `tools/fuzz/page_fuzz.c`: the drivers cannot see a reserve's pool chain,
  so they count pooled pages by exclusion and never walk the chain; and
  neither drives a take or release of a reserve while its own backing is
  under way, or a release the reserve cannot cover (refused before the
  core in the fuzz target). `erx_page_release` repeats
  `erx_reserve_refund`'s count checks so that the refund cannot fail after
  the append; one predicate exported by the budget core would keep them
  one.
* [Low] test, `runtime_console_test.rb`'s nested shells rest on a 300 ms
  sleep for which `run_shell` call comes first; under load the inner
  shell may start first and the case checks inner-first ending instead
  of outer-first. Have the first shell's start function tell the
  evaluator it runs before the second starts
  (`test/integration/runtime_console_test.rb`).
* [Low] architecture, security claims: distinguish immutable executable
  memory from the stronger file-source claim: no grant carries `rw` and
  `rx` together, but a program may hold both on one file through two
  grants, so "a program never runs what it could rewrite" holds per grant,
  not per file ([design.md](design.md#trust-placement),
  [design-files.md](design-files.md#invariants)).
* [Low] build, stack proof: confirm that lld's `--emit-relocs` keeps the
  call and jump relocations that the stack proof decodes
  ([design-arch-aarch64.md](design-arch-aarch64.md)).
* [Medium] build, stack proof: LLVM 23 resolves a `bl` to a static
  function in the same section without a relocation, which the proof
  refuses, so the proven C must be compiled with `-ffunction-sections`
  (and no shared `section` attribute). The stack-proof passages of
  [design-kernel.md](design-kernel.md#stack-proof),
  [design-arch-aarch64.md](design-arch-aarch64.md#stack-proof) and
  the cores' build flags in [design-fiasco.md](design-fiasco.md)
  name neither the flag nor that `tools/lib/erx/stack_graph.rb` reads
  relocations from `llvm-readobj`'s JSON listing of each object; the owner
  decides between requiring the flag and accepting a relocation-less
  in-section call whose decoded target is a function start.
* [Medium] build, stack proof: `tools/lib/erx/stack_graph.rb` pairs each
  object with its `.su` file by name, so a stale `.su` left by an earlier
  build gives wrong frames silently. Read frames from the object itself
  (`-fstack-size-section`'s `.stack_sizes`, bound to symbols by
  relocations), or have the build delete the `.su` before each compile.
  The build's own proof (`tools/lib/erx/stack_proof_run.rb`) compiles into
  a fresh directory on every run; other callers are exposed.
* [Medium] build, stack proof: the graph does not record which functions
  have their address taken (non-branch relocations naming a function), so
  `kernel/stack_targets.txt` cannot be checked against the functions an
  indirect call may reach: `tools/lib/erx/stack_proof.rb` takes the listed
  targets as given. Record them, and refuse an address-taken function that
  a listed indirect call could reach but the list omits. The same record
  must make every function whose address leaves the cores (a callback
  handed to Fiasco) an entry: today the proof judges only what the
  exported functions reach, so such a callback's frame and callees go
  unchecked.
* [Low] build, stack proof: declarations that nothing uses are accepted
  silently: a `kernel/stack_targets.txt` line whose function holds no
  indirect site at either level, and a `leaf` of `kernel/stack_fiasco.txt`
  that a core defines itself. Report them after both levels have run.
* [Medium] build, stack proof: the Fiasco proof's entries are every
  exported function of the cores' archive (`tools/lib/erx/core_archive.rb`),
  a superset of the ones the kernel image references
  ([design-fiasco.md](design-fiasco.md)). Read the entries from the
  linked kernel's references to the archive instead, which needs the proof
  to run after the link as well as before it.
* [Medium] build, Fiasco's bootstrap: `kernel/core/pack.c` is left out of
  the kernel's archive (`CoreArchive::BOOTSTRAP_SOURCES`) but is not yet
  linked into `bootstrap`, since nothing there calls it until the boot
  handoff ([design-fiasco.md](design-fiasco.md#boot-handoff)) is
  written. That package builds a second archive of `pack.c`, the image
  planner `liberx/image_plan.c` it checks image entries through, BLAKE3's
  portable C and `liberx/generated/abi_reader.c` for `bootstrap`'s position-independent
  link (`-fPIE`, `-z text` in `fiasco/bootstrap/server/src/Make.rules`),
  adds the seam header `include/erx/core/pack.h` (`erx/pack.h` reaches
  `erx/abi.h`, which is C only), and audits `bootstrap`'s map like the
  kernel's.
* [Medium] build, cores' archive (`tools/lib/erx/core_archive.rb`): the
  compile's argument vector is not recorded beside each object, so the
  Fiasco audit sees a core object's sources (`.NAME.o.d`) but not its
  flags; record it as Fiasco's `.cmd` files do and have the audit compare
  it with `CoreArchive::FLAGS`.
* [Medium] build, Fiasco audit of erXos sources
  (`tools/lib/erx/fiasco_provenance.rb`, `erxos_notice?`): its test is a
  substring in the first eight lines, so `BSD-2-Clause AND GPL-2.0-only`
  is recorded as `BSD-2-Clause`. Use `Attribution.erxos_addition?`, or a
  test of the same strength, once the audit's real inputs can be run
  against it.
* [Low] build, import inventory (`tools/lib/erx/pack_provenance.rb`,
  `PackProvenance#imported_item`): a file captured after its tree's
  `Origin#check` takes its `changes` row's license without comparing the
  row's hash to the captured bytes; one Origin reader that returns a row only
  for the bytes it records would serve this, `FiascoProvenance#attribute` and
  `Glyphs` alike.
* [Medium] build, notice check (`tools/lib/erx/pack_provenance.rb`,
  `attribute`; `tools/lib/erx/import_notices.rb`, `select`): the check that
  a selected import grant has a notice document looks at the whole
  expression, so `<covered> AND <uncovered>` passes with no document for the
  second grant. ChaCha20's `LicenseRef-DJB-public-domain` passes this way,
  rightly, since its notice is the header `leading_notice` keeps; a
  per-grant check must state what a file's own header counts for, and may
  find other imports short of rows.
* [Low] build, notice check (`tools/lib/erx/pack_provenance.rb`,
  `attribute`): a file of erXos's own that declares `BSD-2-Clause AND
  Unicode-3.0` (`build/gen/erlang/apps/erx/src/erx_text_tables.erl`,
  `build/gen/tools/generated/terminal_tables.rb`) takes the non-import branch, which
  attaches only `LICENSE` and the file's header and never reads the notice
  profile, so the checked `Unicode-3.0` document does not reach its notice.
  Unverified that these files reach a packed image's records; if they do,
  look up the profile for the selected grants other than erXos's own.
* [Medium] build, license selection (`tools/lib/erx/license_expression.rb`,
  `PERMISSIVE`; `display/font/fixed/ORIGIN.md`): the fixed fonts' grant,
  `LicenseRef-misc-fixed-public-domain` ("Public domain font.  Share and
  enjoy.", X.Org's `misc-fixed` `COPYING`), is not on the permissive list,
  so the first release that packs `display/font/fixed/6x13.*` (the session
  release of `erx_term`) fails with "license expression has no permitted
  grant". Accepting it, with a case in `test/host/license_expression_test.rb`
  and a notice row if `import_notices.rb` wants one, is a license decision
  to make with that release.
* [Low] build, license selection (`tools/lib/erx/license_expression.rb`,
  `PERMISSIVE`, and `PackProvenance#attribute`): the entries for ChaCha20's
  public-domain statement and public_key's RSA notices are global, so a
  file outside any import that declares `LicenseRef-DJB-public-domain`,
  `LicenseRef-RSA-PKCS3` or `LicenseRef-RSA-PKCS5v2-0` passes a release pack
  with erXos's `LICENSE` as its notice. Refuse them outside an import.
* [Low] build, notices (`tools/lib/erx/pack_provenance.rb`,
  `leading_notice`): `#` counts as a comment leader in every language, so a
  C file's leading `#include` and `#define` lines, and comments after them,
  reach `system/NOTICES`. Choose the leaders by file suffix.
* [Medium] build, Fiasco audit of imported cores
  (`tools/lib/erx/fiasco_provenance.rb`, `erxos_source` and
  `attribute_erxos`): a file under `kernel/` or `include/` is attributed
  as erXos source, `BSD-2-Clause`, whenever its first eight lines carry
  the SPDX line, so FreeBSD's SHA-256 and ChaCha20 in `kernel/crypto/`
  enter the build record without their `ORIGIN.md` files, their recorded
  licenses (ChaCha20's public domain) or Colin Percival's notice, and
  BLAKE3 (`Apache-2.0 WITH LLVM-exception`, no BSD-2-Clause line) blocks
  the record as soon as the Fiasco kernel links it. Attribute
  every file under a directory with an `ORIGIN.md` through that origin's
  inventory, as the fork parts are, never through the header rule, and
  test it with a captured-inputs fixture.
* [Medium] build, compiler identity: several paths that build Fiasco, an
  image or a QEMU guest read `ERX_CLANG` (and `ERX_LLD`) themselves
  instead of taking what `host_environment` resolved: `tools/erx build
  fiasco` and `BootImageCheck` in `tools/erx`, `Fiasco`'s default compiler
  (`tools/lib/erx/fiasco.rb`), `interactive_boot.rb`, `medium_boot.rb` and
  the `native_*.rb` harnesses. Have them take one toolchain value from
  `host_environment` (absolute clang and lld and the LLVM header
  registry) in place of raw `compiler:` and `linker:` strings, so the
  seven `-print-resource-dir` lookups become one. Separately, the
  recorded clang hash is the driver's, not `libclang-cpp` and `libLLVM`,
  which hold the code generator; hash the linked libraries.
* [Low] build, supported compilers: decide which compilers and versions
  erXos supports (LLVM for erXos's code and for Fiasco) and state them
  in README's Host setup. Nothing checks a
  compiler's version until then; release images are built with exactly
  LLVM 23.1.3 (docs/plan.md, M11).
* [Medium] build, glue seam: the glue's include path is a copy of
  `include/erx/core/` under `build/fiasco/cores/seam/`, and the audit
  (`FiascoProvenance#erxos_source`) maps any path below `seam/` back to
  `include/`, wider than the copy. A layout whose seam directory is itself
  captured (for example `include/seam/erx/core/`) would delete the copy and
  the remap; at least restrict the remap to `erx/core/`.
* [Medium] build, tests: the audit's erXos attribution
  (`erxos_source`, `attribute_erxos`, `erxos_addition`), `llvm_registry`,
  `StackProofRun.call(archive:)`'s mismatch refusal, and the archive's
  replacement of an existing output have no host tests; the real build's
  complete audit is their only check. `erxos_notice?` also accepts any
  SPDX expression containing `BSD-2-Clause`; parse it with
  `Attribution`'s parser instead.
* [Medium] build, the glue in Fiasco: the design compiles the glue with
  `-fstack-usage` and checks it (B2, B3, B9, B11);
  `fiasco/kernel/src/erx/erx_handoff.cpp`, the glue, gets only
  `ERX_GLUE_CXXFLAGS` (`fiasco/kernel/src/Makeconf`). The glue checks
  package adds the flag beside the include path.
* [Low] build, configuration check: `tools/lib/erx/fiasco.rb` checks the
  resolved `globalconfig.out` before the kernel make, whose own rules can
  rerun `oldconfig` or `syncconfig` (`fiasco/kernel/src/Makefile`). Today
  a changed source recreates the build directory, so nothing rewrites the
  checked file; check the configuration the built kernel embeds
  (`.debug.fiasco_config`, `Makeconf`) after the make as well.
* [Medium] build, stack proof: `kernel/stack_targets.txt` declares no stack
  use of assembly routines, and the proof checks no declared use against
  the routine's stack-pointer adjustments
  ([design-kernel.md](design-kernel.md#stack-proof)). The cores have no
  assembly; erXos's kernel needs both.
* [Low] build, stack proof: `kernel/stack_fiasco.txt` lists its `tick`
  entries by hand; derive them from the glue's tick hook once the glue
  exists, and have the glue's `static_assert` and the conformance suite's
  watermark check read the allowances from that file.
* [Medium] build, stack proof: frames and tail jumps are taken as the
  compiler made them; inline assembly that writes the stack pointer or the
  link register is not accounted for. The inline-assembly chokepoint must
  also refuse either write in its listed functions.
* [Low] build, stack proof: refusal paths of `stack_graph.rb` with no test
  of their own: an instruction outside every function, overlapping or
  weak function symbols, a relocation into a section where no function
  starts, a section symbol plus addend into a function's middle, SHT_REL
  sections, two relocations at one offset, and duplicate executable
  section names. Most need only hand-made tool output fed to
  `StackGraph.build`.
* [Low] host tooling, the build memo (`tools/lib/erx/build_memo.rb`):
  records are reused only on macOS, whose sealed system volume the
  system release names; on FreeBSD every step runs, so a second Fiasco
  build of an unchanged tree runs its commands again. FreeBSD's base
  programs change with a world install or pkgbase upgrade under the
  same `uname` and `freebsd-version -u` on a -CURRENT host; reuse there
  needs the base programs and their libraries named by content, and the
  helpers a package runs by unversioned path (`/usr/local/lib/perl5`), which `directory_identities` does not name;
  Homebrew's versioned Cellar paths name them by path.
* [Low] host tooling, the Fiasco build (`tools/lib/erx/fiasco.rb`, `memo_key`): a
  perl that is a version-manager shim (plenv, mise) goes on the build's PATH
  as such, so the key names the shim, not the interpreter it picks, and
  switching the global perl leaves a stale hit on macOS.
* [Medium] host tooling, the source check (`tools/lib/erx/checks.rb`):
  `Runner` writes a child's stdout and stderr to one log, so the check
  finds a git warning only because it breaks the NUL-terminated listing.
  That catches every warning git prints, but a git that skipped an
  unreadable directory without a warning would shrink the file set
  silently; git 2.50 warns, and the oldest git that does is unconfirmed.
  Give `Runner` a separate stderr log and require it to be empty, so the
  guarantee holds whatever git version is installed.
* [Low] host tooling, the pack-tool recipe (`tools/lib/erx/pack_tool_recipe.rb`):
  project inputs are refused by private directory name
  (`Erx::PrivateState`). Requiring each to be a file the source check's git
  listing names would make that hold by construction. Compiler metadata
  outside the project is likewise judged by name; checking it against the
  compiler's own roots (SDK path, resource directory) would also refuse
  credential files whose directory is not on the list.
* [Medium] build gates, `test/integration/fiasco_reproducible_test.rb`: it is the
  test that builds the Fiasco kernel twice and compares the results, and
  `make check` skips it as a standalone test, but no make target runs it,
  and `make check-reproducible` builds the kernel once and packs that one
  build twice. Nor does any gate build Fiasco in a second checkout, so a
  checkout path reaching an object (a compile the path maps of
  `Fiasco#kernel_makeconf` and `#user_makeconf` miss) or a timestamp in an
  archive would pass. Give it a gate that builds in two checkouts, or make
  `check-reproducible` rebuild the kernel at another path.
* [Low] Fiasco builds, the build memo of `tools/erx build fiasco`: a change to
  `config/provenance/fiasco-generation.json` alone does not rerun the audit, so
  `build/fiasco/provenance.json` keeps the old profile's report and the next pack
  refuses with "Fiasco build record is stale or incomplete" until the record is
  deleted and the build rerun. Make the profile an input of the memo.
* [Medium] build gates, the published media and the Doom example
  (`ProductionImage::MediumKind.published`): only `tools/erx pack
  --published` (`make pack`) builds the published QEMU medium and the Pi 4
  card with `/bin/doom`; the raspi4b suite and `make check-reproducible`
  build the development kind of those media, on the same machines, the platform records' own
  (`ProductionImage::Machine.development`), but without Doom, so no gate proves that the media as published
  still pack, fit their machine and build reproducibly. Give one gate cell a
  fetched Doom fork and have it pack both published media with Doom.
* [Low] tests, `test/host/erx_starter_test.rb`: the suite takes about 4.5 minutes, most of it seeded fault 0 (the keeper not linking), under which nearly every case waits out EUnit's 5 s timeout. Fail the fault's cases fast instead of by timeout.
* [Low] tests, `liberx/system/dom_args.c` (`args_given_words`): no host test checks the record words written for a framebuffer handed to a domain other than the system domain; placement, the apply steps and `erx_boot_framebuffer_words` itself (`boot_manifest_test.rb`) are tested, and the raspi4b suite's tcg-4cpu cell, one QEMU boot under TCG, checks the display domain's record through its driver's framebuffer line and, for the base and offset, only through its picture.
* [Medium] fuzz, `tools/fuzz/erx_device_record.rb`: the target fails on the module as it is, before
  any mutant runs, with `{too_few_accepted, 159, 648, 482}` at seed 1: its generator
  (`test/erlang/erx_device_record_fuzz.erl`, `entry/0`) finds an accepted device record in 159 of
  20000 rounds, under the floor of 200 (`MIN_ACCEPTED`). The generator's well-formed device entries
  no longer match the record's shape often enough; make them do so, rather than lower the floor.
* [Low] release files, the start-order property where releases are written (`tools/lib/erx/release_files.rb` `release_entry`):
  the check is a host test over `RELEASE_SCRIPTS`, so test images' domain scripts are not covered. Refusing where the release
  file is written would cover every script.
* [Low] qemu, reuse keys a run's inputs in two calls (`tools/lib/erx/qemu.rb` `Qemu#run`, `boot_key`): an input
  `DETERMINED_INPUTS` lists as `:any` must reach both the local `QemuPlan.argv` call and `boot_key`'s keyed one; one passed to
  the first and forgotten in the second replays a stale pass. Build the keyed plan from the hash `run` passes to `argv`, with
  paths by digest, so there is one call to keep.
* [Low] qemu suites, the shared shell helpers: `PcieDomain::WAIT` and `PROMPT` serve the pcie, usb and Bluetooth suites. They
  belong in a shared home.
* [Medium] `tools/lib/erx/medium_boot.rb` `Footprint`: `LoadOnly` is prepended to `ReleaseFiles` as a whole, so the configured
  storage and network domains of the footprint image boot with erx_blk and erx_net only loaded; check whether the storage domain
  fails at boot there (erx_storage needs erx_blk started) and whether the cell's figures assume it.
* [Low] qemu suites, the medium manifest's domain ids (`tools/lib/erx/medium_boot.rb` `NETWORK_ID`, `STORAGE_ID`, and
  the ids `device_give.rb`, `system_domain.rb` and `system_domain_regrant.rb` count from them): hand-kept from the
  rows' name order (erts, network, storage), so a domain the site manifest keeps that sorts before storage moves them.
  Derive them from the manifest each cell boots, as `SessionDomain::Ids` does.
* [Low] notice reader, `tools/lib/erx/origin.rb` (`read_notices`): a file holding a NUL byte is not read, and
  a compressed one (OTP holds 24 `.gz`, `.bz2`, `.xz` and `.zip` files) holds no license mark a scan of its
  bytes can find, so it takes its package rule's license or the default whatever the files inside it say.
  Refuse a compressed file that no reviewed rule names, or read it decompressed.
* [Medium] notice reader, `tools/lib/erx/origin.rb` (`attached`, `spdx`): a `.license` sidecar is read only for
  its first SPDX line, so a second declaration or a restriction in the sidecar is not read, and a file's own
  declaration silently wins over a sidecar that disagrees. OTP holds 10 sidecars. Read a sidecar as a file
  is read (one declaration, every other block plain or listed), and leave the file unrecognised when the
  file and its sidecar both declare and disagree.
* [Medium] notice reader, `tools/lib/erx/origin.rb` (`for_own_file`): an erXos file's prose is read only
  for stock GNU grants, listed notices and the names `COPYLEFT_MARK` lists, so a license that list does not
  name, a permissive third-party notice the SPDX line leaves out, a GNU grant split around a line of code,
  or a restriction beside a grant is not caught; and `within` checks only that the declaration names each
  granted license, so `MIT OR GPL-2.0-or-later` over a GPL grant stands. Read every block of an erXos file
  that holds a copyright line other than erXos's (`ERXOS_COPYRIGHT`) or a grant phrase as an imported
  block, listing in `config/imports/notices.txt` the FreeBSD notices the ported `erx_net` files carry,
  and require each granted license in an AND-joined part of the declaration.
* [Low] notice reader, `tools/lib/erx/origin.rb` (`PATTERN_FLAGS`): without `File::FNM_DOTMATCH` a package
  rule or correction pattern skips dotfiles and dot directories, which take the default instead
  (`.gitignore` files under Fiasco's `tool/kconfig` and `libfdt/lib/contrib`). Add the flag and re-derive.
* [Low] notice table, `config/imports/notices.txt`: a POINTER row's scope is its import, not the package
  rule its example falls under, and nothing checks that a row's example file still exists and holds the
  block: 13 rows name files of the dropped `libstdc++-v3` and `libstdc++-headers`. Scope a pointer to its
  package, and have `--notices` refuse a row whose example is gone.
* [Low] chokepoint check, `tools/lib/erx/chokepoint_rules/shell.rb` (`EVALUATOR_ALLOWED`, :20): the evaluator-spawns rule
  matches call sites by a regex over source text, not by the function they sit in, so a comment or string-like text
  can satisfy or trip it. Match by enclosing function, as the other Erlang chokepoint rules that name a function do.
* [Low] oracle, the stock-OTP `erlc`: an absolute input or output path is mangled when the current directory is a
  string prefix of it (cwd `/Users/x/erxos` turns `/Users/x/erxos-scratch/...` into `-scratch/...`).
  Located: `shorten_filename/1` (`otp/lib/compiler/src/compile.erl:3141`, used at :2320 for the output file and
  at :3105-3135) tests `lists:prefix(Cwd, Name)` without requiring a path separator after the prefix. erXos's tree
  holds the same OTP 29.1.2 source, so this is upstream behavior (an upstream bug, not fixed here); callers run the
  oracle's `erlc` from a directory that is not a string prefix of their paths.
* [Low] seeded-fault tests, `test/host/erx_usb_bus_test.rb:197`, `test/host/erx_bt_hci_test.rb:260`,
  `test/host/erx_domain_test.rb:421`, `test/host/erx_media_volume_test.rb` (its `FAULTS`): each runs only the catching case (`ErlangBuild.eunit_spec(TESTS, only)`) with
  the fault seeded, and takes the failure as the check's catch; nothing checks that the case passes alone, unseeded,
  so a case that fails on its own would pass every seed. Add one unseeded run of each catching case alone.
* [Low] example gate test, `test/host/example_fetch_test.rb:125`: it refuses the Doom fetch text anywhere in the
  Makefile, so a comment trips it, yet accepts a gate recipe that builds the published medium
  (`tools/erx pack --published`), which builds Doom. Narrow it to recipe lines and add `--published`.

## Security residuals

* [Medium] build, a link's input list (`PackProvenance.link_inputs` in
  `tools/lib/erx/pack_provenance.rb`): the list has no end record and names no artifact, so that it
  is whole and belongs to the link the audit reads rests on each of its writers
  (`fiasco/kernel/src/Makerules.KERNEL`, `fiasco/mk/mk/prog.mk`, `NativeRoot#build`) renaming or
  binding it only after a link that succeeded. A list cut at a line boundary passes the reader, for
  instance if LLD exits 0 after a failed write to standard output (inferred, not shown). One link
  wrapper that appends an end line with the output's hash, which the reader requires and the audit
  checks against the artifact, would make the property hold by construction.
* [Low] build, the license audit of Fiasco's links (`FiascoProvenance#audit_executable`): LLD's
  `--trace` names no linker script (`-T`, `INCLUDE`), and a script can put bytes into the output.
  NativeRoot names its script in the receipt's `inputs`; check that Fiasco's audit attributes the
  kernel's, bootstrap's and sigma0's scripts, and add them if it does not.
* [Low] build, git started by host tooling (`tools/lib/erx/submodule.rb`, `source_revision.rb`):
  each site builds its own argv, so "git runs no program a repository names" holds only where someone
  remembered it. One argv constructor in `GitEnvironment` (fsmonitor off, no pager, no lazy
  fetch, the isolated environment) with a build check that no other `'git'` argv exists would make it hold
  for every site.
* [Medium] `tools/erx web --open`, [The host tool's front end](design-web.md#the-host-tools-front-end): not
  built, because handing the URL to the host's opener (`open`, `xdg-open`) puts the token in an argument vector,
  which `ps` shows to every user of the host. A channel that keeps it off the command line is needed first, for
  example an owner-only file whose page forwards to the URL, opened by its path.

* [Medium] tests, the system_domain suite's 4-CPU cell under TCG on the second host
  (`tools/lib/erx/system_domain.rb`): under that host's load (load average about 25) the
  service-kill boot failed at `echo-facet` with the system's Erlang shell ended at 31 s: `group` called
  `shell:prompt_width/1`, which passed `{error, timeout}` from the terminal's options to
  `proplists:get_value/3` (function_clause), so the shell died under the long typed line. The cell
  passes under HVF. Make the shell take an options timeout (stock OTP's `shell.erl` has the same
  code, so check it against stock first).

## Planned features

* [Medium] `test/erlang/erx_fault_plan.erl` (docs/design-recovery.md, layer 2): of the stand-ins the
  design's table names, only the fake USB stick asks the plan. The fake xHCI's own `fail_status_transfer`,
  the SD card model, the Bluetooth line model, the network pipe, the domain library's fake and the display's
  devices still gain their five modes with the ladder package that tests each. The fake stick refuses
  `{late, Ms}`: acting it needs the fake xHCI to hold the transfer and apply the stick's moved state when
  the delay ends, dropping it at an unplug.
* [Low] `erx_ram_window` takes its request faults from erx_fault_plan, but keeps three of its own beside
  them: the `cut` option (every write past a count `eio`), the `flush` option (every flush's answer) and
  `fail_reads/1` (every later read `eio`). Each is a lasting fault, which the plan's one-shot rules do not
  give; fold them in once the plan has a lasting `{error, Reason}` for a kind
  (docs/design-recovery.md, layer 2).

* [Medium] `make check`: no check finds a call to a function no module exports. A removed export with a live
  caller in another application survived to a QEMU run before; the host tests load only the modules they name,
  so a caller outside them compiles and fails only at run time. Add `xref`'s `undefined_function_calls` over
  every application the images ship, compiled as the build compiles them, with OTP's own undefined calls taken
  from the stock oracle's modules, and a seeded fault: an export removed while a caller in another application
  stays.

* [Medium] tools, two copies of the root's physical record selection: `physical_paths` and `held_record_words` in
  `tools/lib/erx/production_image.rb` restate `device_kind` and `line_uart_read` of
  `liberx/backend/core/boot_manifest.c` for `record_words`, so a new physical record kind changes both and only a
  production boot's `erts-start` checkpoint compares them. Count from a host build of `devices_read`.
* [Low] origin check, `tools/lib/erx/origin.rb`: a `removed` entry may name a license or notice file
  (`COPYRIGHT`, `LICENSE*`, `NOTICE*`) or one that rows cite as evidence, which the no-deletion rule protected;
  refuse such a removal.
* [Medium] SDK boundary check (`test/erlang/erx_sdk_boundary.erl`; D1 in
  [design-desktop-programs.md](design-desktop-programs.md#verification-and-testing), and the SDK's boundary row of
  [design-packaging.md](design-packaging.md#verification-and-testing)): a call handed to stock OTP as data, a
  `{Module, Function, Args}` to `proc_lib:spawn/3`, `timer:apply_after/4`, `erpc:call/4`, a child spec's `start`, or
  `erlang:make_fun/3`, reaches neither of `outside/2`'s lists, since xref resolves such triples only for `apply` and
  `spawn`; and a pinned variable call is pinned per caller function and callee shape, so a second call of the same
  shape in that function passes, and a caller may match `{[], _}` and drop the variable half. Close it by
  construction: refuse a literal atom naming a non-public erXos module and the atom-making BIFs, put each pinned call
  alone in a one-call function (the window's worker can dispatch its effect through a local function, which removes
  its `worker/4` pin), and have the check take the reviewed list and answer one list of violations.
* [Medium] tooling, fsimg's append mode (`~/projects/fsimg`, pinned in `deps.lock`;
  [design-ssh.md](design-ssh.md#verification)): fsimg has no mode that adds a file to an existing image
  (its modes are `c`, `x`, `t`, `W` and `i`, `docs/fsimg.1`), which the downloadable-medium row needs to add
  `authorized_keys` as a user's computer does. Add an append mode, as tar's `r`, that adds a file to an
  existing FAT volume, whole or as a partition of an MBR disk, allocating only free clusters and keeping
  every other byte; tests in fsimg's suite: `fsimg W` accepts the result, a second extraction gives every
  earlier file unchanged, and an append to a full root directory is refused. Then repin fsimg in `deps.lock`.
* [Medium] fuzzing, UTCB call decoding: `fuzz/generated/abi.c` decodes
  every shipped call with a UTCB built from the input, but no shipped call
  takes a UTCB parameter yet, so the decoder's word copy, uncovered-byte
  checks and aggregate field checks reach libFuzzer only through the
  host probe of `test/fixtures/abi_call_marshal.txt`. Have `check-fuzz`
  also build the generated harness against that fixture, or land the
  first UTCB call with its fuzz run
  ([design-abi.md](design-abi.md#kernel-calls-and-bindings)).
* [Low] conformance harness details (`tools/lib/erx/conformance.rb`): hash
  and boot one copy of the image, so a rebuild during the matrix cannot
  mix images; show each failed configuration's reasons on the terminal,
  not only in its report; split protocol lines on single spaces exactly.
* [Medium] bench, track K's first guest measurements (`tools/erx bench timer`, `stop`,
  the null call, IPC, park and wake, boot time): they reuse the conformance
  harness's boot, deadline and guest endings, with results kept per
  accelerator ([plan.md](plan.md#track-k-erxoss-kernel)).

* [Low] tools/erx, mounting an erXos server on the Mac: the 9P2000.L
  mount of the machine's namespace needs a FUSE layer on macOS (macFUSE or
  FUSE-T) for Finder, editors and `grep` to reach `/proc` and the
  machine's files ([design-live.md](design-live.md#the-host-link)).
