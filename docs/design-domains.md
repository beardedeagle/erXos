# Domains, processes and messages

A protection domain is a wall around some processes. Inside the wall, the
domain's runtime (ERTS, or `liberx` for native code) runs its processes and
passes messages among them exactly as ERTS always has, without the kernel.
Across the wall, one pid space, one message system and one set of failure
semantics span every domain. This document specifies how: a pid names its
owner domain by construction, so no registry is consulted to spawn; two
domains that have been introduced share a **connection**, two one-way lanes
of shared memory on which every signal between them travels, with no third
party in between; each runtime validates what arrives with one **funnel**
and checks it against its own **export table**, which says which of its
processes each peer may signal; links, monitors and exits keep Erlang's
semantics across domains with no record per process outside the owning
runtime; and every page of a connection is paid for by the domain that
reads it, or on a domain's system connection by the domain. The
architecture is in [design.md](design.md); runtimes and the ERTS adapter in
[design-runtime.md](design-runtime.md); the kernel's objects in
[design-kernel.md](design-kernel.md); CPU groups and grants in
[design-scheduler.md](design-scheduler.md); the system domain, the domain
library and domain creation in [design-system.md](design-system.md); the
inspector and the console in [design-live.md](design-live.md).

Four transports share this one model. Messages inside a runtime never
leave it; messages between domains are frames on connections, and only
frames carry pids; native code that needs no Erlang semantics calls
through the kernel's IPC gates, within one domain and its sub-spaces,
since no domain holds a gate of another; and a program's channel and its
pipes are rings of the same layout as a lane, between a session and its
sub-spaces ([design-programs.md](design-programs.md#the-channel),
[design-pipes.md](design-pipes.md#the-ring)). Every wake-up between
spaces is an IRQ object, bound to the side that waits and rung by the
other. A sub-space a domain builds belongs to that domain: it has no
domain id, pid, export table, facet or connection, and what runs in it
is paid for by its domain and ends with it
([Sub-spaces and programs](#sub-spaces-and-programs)).

The properties every reader needs are the invariants
([Invariants](#invariants)); who may act on whose processes is
[Exports](#exports) and [Authority](#authority); and the closed list of
what differs from stock nodes is
[Compatibility and migration](#compatibility-and-migration).

## Context

The architecture runs every runtime in user mode in a domain of its own,
with the system services in the system domain, also in user mode
([design.md](design.md)). The kernel schedules threads within groups'
grants, and each runtime schedules its own processes
([design-scheduler.md](design-scheduler.md)). The architecture still
promises one process space, one message system and one view of identity,
supervision and inspection, with no kernel thread, kernel object or kernel
call per process and no system call between processes of one domain. And
it makes every domain an Erlang node of its own, so an application placed
across domains behaves as one placed across connected nodes.

ERTS was not written for this. Nearly every naming and identity space in it
is node-global: atoms, loaded code, exports and funs, registered names, ETS
names, persistent terms and the process table, several of them limited
tables whose exhaustion stops the emulator
([research](research-erts-internals.md#census-of-node-global-state)). A
local pid is forgeable from bare numbers and is the only credential that
`exit/2`, `process_info/2`, `suspend_process/1` and their kind check
([research](research-erts-internals.md#inspecting-and-controlling-another-process)).
Loaded code is trusted completely
([research](research-erts-internals.md#loader-trust)). A domain is therefore
the unit of trust, and its boundary must sit where ERTS's global state
cannot leak across.

Three facts of ERTS shape that boundary. ERTS has no single local enqueue
funnel: messages, non-message signals, NIF sends and timers reach a
receiver's queue through different functions
([research](research-erts-internals.md#sending-and-copying)). By contrast,
every operation on a remote pid, port or alias already goes through one
function, `erts_dsig_send` in `dist.c`, as a control tuple whose first
element names one of a closed set of operations
([research](research-erts-internals.md#distribution)), and every byte a
remote node sends enters through one function, `erts_net_message`. And ERTS
already gives every pid, reference and port a node and a creation, and
decides locality by comparing them with its own
([research](research-erts-internals.md#pids)). erXos puts the domain
boundary where ERTS already has one, puts domain identity where ERTS already
keeps node identity, and puts a lane where ERTS has a socket.

Prior systems bound the choices. Safe Erlang made pids into capabilities
with rights and gave each subnode its own tables; KaffeOS charged each
process for the kernel memory used on its behalf; Zircon removed ambient
authority; Singularity measured crossing costs that make a chatty boundary
expensive ([research](research-prior-art.md#lessons)). The proposal this
design follows asks for a process registry in trusted services, "without a
kernel TCB or syscall for every lightweight spawn", with "PID ranges and
lifecycle events ... delegated and batched"
([research](research-hierarchical-scheduling.md#identity-and-lifecycle)):
here the range is a whole domain id, delegated once at creation, and a
domain's death is one event per connection.

## Requirements

Functional requirements:

1. **One pid space.** Any process can hold the pid of any other process. A
   pid prints, compares, hashes and orders identically in every domain, and
   never names a second process.
2. **Every domain is a node.** `node()` is the domain's own node name,
   `nodes()` lists the domains it is connected to, and `monitor_node/2`,
   `erpc` and the `rpc` calls that spawn behave as between connected
   stock nodes, within the authority the domains export to each other.
3. **Erlang message semantics across domains.** Sends are asynchronous and
   never fail at the sender. Signals from one process to another arrive in
   the order sent. Selective receive, aliases and `receive ... after` work
   unchanged inside each domain.
4. **Erlang failure semantics across domains.** Links, monitors, exit
   signals, `trap_exit`, `exit/2` and `kill` behave as between two connected
   nodes, with exit reasons preserved.
5. **Spawning into another domain**, with `link` and `monitor` established
   atomically with the spawn, as ERTS's distributed spawn promises.
6. **Domain lifecycle.** A principal creates domains within its quotas and
   stops them. When a domain dies for any reason, every link and monitor to
   its processes fires with `{domain_down, D, Info}`, and its resources
   return to the budget that funded them.
7. **Per-domain runtime state.** Each domain has its own atoms, loaded code,
   ETS tables, registered names, persistent terms and unique integers;
   nothing a domain does to them is visible in another domain.
8. **Capability discipline.** Authority over another domain's process comes
   only from that domain's own runtime, by spawning, by handing out a name,
   or by an explicit export, and never grows in transit.
9. **Inspection.** The system domain can inspect every domain; other domains
   inspect what their facets allow. A session inspects its principal's own
   domains, except that in a development build `root`'s session inspects
   every domain, as the host link does; in a release build machine-wide
   inspection is the system shell's, at a secure line
   ([design-live.md](design-live.md#inspection)).
10. **Accounting.** Memory, CPU time, exports and queued frames are bounded
    per domain and charged to principals' budgets.
11. **Native domains** take part in sends, links, monitors and exits without
    an Erlang heap, through the same lanes and the same funnel.

Non-functional requirements:

* **Same-domain cost is stock ERTS's.** A message between two processes of
  one domain involves no one but the runtime, apart from waking a parked
  executor.
* **Cross-domain cost is one copy, one hop and at most one kernel call.** A
  frame is written once into a lane and copied out once; it crosses one
  thread boundary, from the sender's executor to the receiver's; and it
  costs a kernel call only when the receiver is waiting for it. The budgets
  in [Performance](#performance) are targets that experiments E-D1 to E-D4
  confirm or revise.
* **No peer's input can crash, wedge or exhaust a runtime beyond what that
  runtime allowed.** Every frame is validated with bounded work and bounded
  memory in the receiver, the memory it holds for a peer is bounded by its
  own limits, and a malformed frame costs the receiver nothing but the
  connection.
* **No receiver can hold up a sender's traffic to other receivers.** A full
  lane stalls only the senders to that lane.
* **Compatibility.** OTP applications run unmodified inside one domain, and
  an application placed across domains behaves as one placed across
  connected nodes. The differences visible across domains form a closed,
  tested list ([Compatibility](#compatibility-and-migration)).

Non-goals:

* Distribution to other machines, which builds on the network service: a
  domain that other machines reach keeps its node name on the network,
  under the rules of [An exposed domain](#domain-ids-pids-and-references),
  and [design-network-stack.md](design-network-stack.md#distribution-to-other-machines)
  defines the carrier that serves those connections, OTP's TLS carrier
  in release builds ([design.md](design.md#networking)).
* Moving a live process between domains.
* Sharing ETS tables, persistent terms or reference-counted binaries across
  domains. Cross-domain data, bulk data included, is copied through
  connections; no domain maps another's memory but a connection's.
* Confidentiality between processes of one domain. Mutually distrusting code
  belongs in separate domains, because no boundary inside one address space
  survives speculative side channels
  ([research](research-prior-art.md#other-systems)).
* Per-process enforcement inside a domain by anyone but its runtime. A
  domain's processes are as trustworthy as its runtime.

## Overview

```text
  domain "web", node web@erxos, id 7                 domain "db", node db@erxos, id 9
 +-------------------------------+                          +-------------------------------+
 | ERTS                          |   connection 7 <-> 9     | ERTS                          |
 |  Q <7.300.0>:  R ! Msg        |                          |  R <9.41.0>:  receive Msg     |
 |  R is remote: the peer        |   lane 7 -> 9            |                               |
 |  encodes {22, Q, R} and Msg   |  web's ring ------------>|  funnel: copy once, grammar,  |
 |  into web's ring, stores      |  (db pays for it)        |  sender rule, db's exports,   |
 |  wpos, rings db's bell only   |  ---- bell(db) ------->  |  decoded size; then           |
 |  if db said it waits          |                          |  erts_net_message, queued on R|
 |                               |   lane 9 -> 7            |                               |
 |  funnel <---------------------|<------------ db's ring   |  db's peer writes replies,    |
 |  (web pays for it)            |  <------ bell(web) ----  |  exits and DOWNs here         |
 +-------------------------------+                          +-------------------------------+
     the system domain made the connection, holds its delete right, and carries none of its frames
```

A message from Q in domain `web` to R in domain `db`:

1. Q executes `R ! Msg`. R's pid carries node `db@erxos`, not `web`'s own
   name, so ERTS takes its remote path: `erts_dsig_send` builds the
   control tuple `{SEND_SENDER, Q, R}` on `web`'s distribution entry for
   `db@erxos`, whose controller is the connection. The peer encodes it and
   `Msg` into a frame in `web`'s ring of the lane to `db`, publishes it by
   storing the ring's write position, and rings `db`'s bell only if
   `db`'s reader page says `db` is waiting for that position. Encoding Q,
   a pid of `web`'s own, into the frame writes an export of Q toward `db`
   with `send` in `web`'s export table, so R can answer and monitor Q, and
   nothing more. Without room in the lane, the frame waits in the entry's
   queue in `web`'s runtime, and Q is suspended as a sender to a busy
   connection only when that queue is long.
2. The bell schedules the input task of `db`'s lane port, which copies
   the frame out of the lane once, into `db`'s private memory, and runs the
   funnel on the copy: the lane's positions and the record's header, the
   control grammar, the sender rule (Q carries `web@erxos` and 7, the
   lane's domain), the target (R is a process of `db`, and `db`'s export
   table gives `web` the send right on R, or R was never exported and the
   frame is dropped as for a dead process), and the payload's structure
   and decoded size against `db`'s limits.
3. The funnel hands the frame to ERTS's distribution input,
   `erts_net_message`, on the connection's entry, which queues it on R
   encoded. R completes the funnel's semantic stage, including exact map-key
   checks, when its `receive` reaches the payload and decodes it.
4. `db` stores the lane's read position past the frame, which returns the
   room to `web`, and rings `web`'s bell only if `web`'s ring header says
   `web` is waiting for that much room.

A message between two processes of one domain never leaves the runtime; if
the receiver's scheduler is parked, the runtime wakes it with one kernel
call ([design-runtime.md](design-runtime.md#liberx)).

## Invariants

| Invariant | Why it holds | What would break it | How it is checked |
| --- | --- | --- | --- |
| **D1.** A pid never names two processes | a pid is (node name, creation, number, serial), and a domain's node has its domain id as creation, which the domain service never reuses within a boot; within a domain, ERTS's process table never hands out a live (number, serial) twice ([Domain ids, pids and references](#domain-ids-pids-and-references)) | a domain id reused; a domain's node started with a creation other than its id; a runtime that reuses its own pids, which confuses only that domain's own correspondents about that domain's own processes | a test that creates and destroys domains in a loop and checks that ids increase and that each domain's `erlang:system_info(creation)` is its id; ERTS's own process-table tests |
| **D2.** A node name at the machine's host name belongs to one live domain at a time and is reached only through that domain's connection; a runtime treats a pid or reference as its own exactly when it carries the runtime's node name and creation | the domain service gives a name to no domain while a live domain holds it; the connection agent alone serves node names at the machine's host, and makes an entry for one only from the system domain's `connection_up`; the sender rule requires every sending pid on a lane to carry the lane's node name and domain id; the network carrier refuses a remote node that presents a name at the machine's host ([An exposed domain](#domain-ids-pids-and-references)); ERTS's decoder and constructors already compare both name and creation with the local node's | two live domains with one name; an entry for a name at the machine's host made from anything but `connection_up`; a remote node admitted under such a name; a constructor that ignores creation | a property test: for random pids and references of other domains, `list_to_pid(pid_to_list(P)) =:= P` and `list_to_ref(ref_to_list(R)) =:= R` in every domain, and both stay remote; a test that creating a domain under a live domain's name fails, and that a later domain of an ended domain's name gets a new creation, under which the earlier pids behave as dead; the network service's test that a remote node presenting a name at the machine's host is refused |
| **D3.** Every frame a runtime accepts passed its funnel | a runtime reads the ring of a lane that carries frames, a connection's or a program channel's, only through the funnel's reader, `erx_lane_take`, and a control table only through `erx_lane_ctl_take`, each of which copies a frame out once before anything looks at it, and every path into ERTS's distribution input or a native domain's mailboxes is a return from the funnel's check; a pipe's lanes carry no frames: `erx_ring_check` accepts only the pipe record kinds, so no pipe step sees a frame record ([design-pipes.md](design-pipes.md#the-pipe-core)) | a second reader of a lane's ring; a path that queues a frame the funnel did not return | a build check that a lane's layouts are named only in `erx_lane.c`, so a connection's or a program channel's lane is read only by `erx_lane_take` and `erx_lane_ctl_take`, and in the pipe's files, which name only the ring header and record, with a negative fixture, and one that only the lane driver calls `erts_net_message`, with a seeded violation; for a pipe lane, the row on `erx_ring_check` in [design.md](design.md#chokepoint-checks), with the frame kind admitted by the pipe check as its seeded fault; the fuzz target drives the funnel with every record and term shape |
| **D4.** A name alone conveys no authority | an operation on a process is authorised by the target domain's own export table, which its runtime alone writes, in three cases, each an act of the owner: encoding its own name into a frame for that peer, which gives `send` alone; a spawn into it, which gives the spawner every right on the child; and an explicit export, the only source of `link` and `exit` otherwise and of `introduce` on a domain pid ([Exports](#exports)); a registered name is never exported, and the sender's runtime keeps every operation on another node's registered name to itself ([Frames](#frames)); nothing a peer does widens what it holds; a missing export gets dead-process semantics; a name a third domain passes on exports nothing; a privileged service's helpers take only handles its facet minted from its own scope ([Authority](#authority)) | an export written by anyone but the owning runtime, or from a name in a received frame; an encoding that gives more than `send`; an operation that takes a raw pid as authority; a helper that acts on a request's name | the three writers of the export table are the only callers of its insert, which a build check enforces; hostile-runtime tests that forward names, forge senders, name unexported pids, and link to and exit pids they were handed in replies; a build check that service callbacks reach authority-consuming effects only through generated helpers, with a negative fixture |
| **D5.** The system domain's atom table grows only within bounds its own policy sets: no frame creates an atom, and the domain service makes an atom only of a domain's node name, within the creating principal's `names` quota | the grammar for frames to the system domain has no fun or export tag, and the system domain's peer decodes every frame in ERTS's safe mode, which never creates an atom; the domain service binds a name to one principal for the boot, counts it against that principal's `names` before it makes the atom, and reuses the atom for every later domain of that name ([Domain ids, pids and references](#domain-ids-pids-and-references)) | a decode of another domain's bytes in the system domain outside the peer, or without safe mode; a service that turns request data into atoms, a name made into an atom before its quota check included | a test that a frame with a fresh atom leaves the system domain's atom count unchanged; the fuzz target checks the count after every input; a test that a principal past its `names` creates no domain under a fresh name and leaves the count unchanged; a build check that system-domain code calls atom-creating functions only from an allowlist |
| **D6.** A domain reports deaths only of its own processes | the receiver knows the sender by the lane; the sender rule requires every frame's sending pid to carry the lane's node name and domain id; a receiving runtime acts on a link exit or `DOWN` only for a link or monitor it holds, which ERTS already checks | a frame accepted with another domain's sending pid | hostile-runtime tests that forge exits and `DOWN`s for other domains' processes and for processes they are not linked to |
| **D7.** Stopping a domain never needs its runtime (on Fiasco: [FD20](design-fiasco.md#downsides-against-erxoss-kernel)) | the kernel's `erx_space_stop` stops every thread of a space at once, and the spaces below it stop with it ([design-kernel.md](design-kernel.md#creating-spaces)); a holder of the exit right on the domain pid stops the domain through the system domain, which needs nothing from the domain | a stop path that waits for the runtime | tests that stop a domain whose runtime never returns, runs a long NIF, or never drains its lanes |
| **D9.** Signals from one process to another arrive in the order sent, but for a domain pid's connection-control records about different peer node names | a runtime writes each sending process's frames for one peer into one lane in send order; a domain pid's records travel in its domain's control table, outside the lane, and at most one per peer node name is outstanding ([Connections](#connections)); a lane is a single-producer, single-consumer ring, read in order; `erts_net_message` keeps order per connection; every answer about a process comes from its own runtime, on the same lane behind what it sent before | a path that reorders one pair's frames; an answer about a process written by anyone but its runtime | a property test that interleaves sends, links, monitors of dead and unexported processes, links to processes held without `link`, and exits between three domains and checks per-pair order |
| **D12.** What a peer can make a runtime hold is bounded by the runtime's own limits, and what a domain can make the system domain hold is a sum fixed when the domain is admitted (on Fiasco: [FD14, FD25](design-fiasco.md#downsides-against-erxoss-kernel)) | the lane a receiver reads is sized by its own `lane`; an open record's private buffer grows as its bytes arrive, up to the receiver's own `max_frame`, never allocated whole on a header's word; a decoded term by its `max_message_heap`, or by the target process's own request limit; what its processes keep queued and undecoded by their queue quotas, past which the funnel leaves the next frame for them in the lane, and, for a process without one, by its own `max_heap_size`; the links and monitors it holds with a peer's processes, and the signals it queues for them, by its `peer_held`, past which it ends the connection; its queue to a peer that does not drain by ERTS's busy limit, past which its senders wait or, sending with `nosuspend`, are refused and told when to try again, plus one frame for each process caught between the busy check and its enqueue ([Flow control](#flow-control)), and in the system domain by `system_queue`, past which a message is dropped and any other signal ends the connection; a process with stock OTP's `async_dist` set queues past the busy limit in its own domain's memory, so a process that must be refused is spawned with the flag cleared; its export table by its `exports`; atoms, funs and exports by its `foreign_atoms`; the system domain's sum per domain is [Flow control](#flow-control)'s | a delivery path that skips a check; a buffer the receiver allocates on a peer's say-so without a bound of its own; a queue in the system domain that grows while a domain does not drain; a funnel that queues a frame on a process at its quota | floods past every limit from many peers at once, and records whose bytes trickle in; the receiver's memory stays within its budget, and the system domain's within the sum per admitted domain |
| **D13.** A stale export costs nothing to find | an export's holders live on its name's own record, the process or the active alias, and go with it, at the transition that ends the process or deactivates the alias; a peer's holders end when the connection goes down; a pid names its process by number and serial, so a lookup that finds no live record finds no holder | holders kept anywhere but on their name's own record; an entry keyed in a way a later process can match | a soak test of a million alias exports and deactivations from one live process, with every OTP alias mode, and of pids handed out by processes that then exit; the export table stays at its live names |
| **D16.** Every page of a connection has one writer, is charged to a child budget of an outer budget, one child per connection, that the system domain destroys only once both parties have let go: the reader's outer budget for a connection between domains, the domain's for its system connection; and only the system domain deletes it (on Fiasco: [FD5, FD25](design-fiasco.md#downsides-against-erxoss-kernel)) | each memory object of a connection is written by one party and mapped read-only by the other: each party's side, and the pixel area of a connection that has one; the system domain carves the connection's children and creates both sides, both bells and the area from them, and gives each party its capabilities without `DESTROY` ([Connections](#connections)); it deletes a connection's objects and destroys its children only once each party has unmapped them or ended, never on a timer while a party lives, and destroys an ended domain's outer budget only once none of its children remains, keeping it meanwhile as the domain's remains, charged to its principal, while the domain itself is released at its end | a page both parties write; a capability with the delete right in a party's table; a lane charged to its writer, to the budget its reader alone maps, to the system domain's own budget, or to an outer budget directly; a deletion while a party that has not answered still maps it | a test that each party's table holds no delete right on a connection's objects; budgets return to their baselines after every test; a hostile peer that rewrites its pages while the other reads them disturbs nothing but its own frames; a survivor that never answers `connection_down` keeps the connection's objects, counted against its own `connections`, never faults on them, and keeps of the ended domain's outer budget only that connection's child, which a test that reads the budget's charge after the end checks, while the ended domain, a configured one, restarts at once; seeded failure: a connection charged to the outer budget directly, under which the survivor keeps the whole outer budget |
| **D17.** A domain's end reaches each peer behind everything the domain published on their lane (on Fiasco: [FD20](design-fiasco.md#downsides-against-erxoss-kernel)) | the kernel posts a space's exit record only when no thread of it can run, so the dead domain's write position is final; a runtime told that a connection is down first drains that lane to the position it reads then, waiting on nothing the dead domain would have to do, and only then fires its links and monitors with the peer's processes | a runtime that acts on a connection down before draining; a stop reported while a thread can still run | a test that kills a domain mid-burst on every CPU and checks that each peer sees the burst, then the death |
| **D18.** No process acts on a message from another domain that the owner of its protocol did not admit | the peer delivers every message from another domain, to a pid or to an alias, as `{erx_origin, D, Msg}`, `D` the domain of the lane it arrived on, with no flag and no exception (edit 16 of [design-runtime.md](design-runtime.md#the-edits-outside-syserxos)), so such a message never has the shape of one from the receiver's own domain; only the owner of a protocol that crosses domains takes the envelope off, in its own receive and only for its own shapes: `erts_internal` for a spawn's argument list, which ERTS queues as the child's first message, `gen` for call replies, `erx_file_remote` for a file server's replies, `gen_server` and `gen_statem` for calls and casts to a server started with `{erx_serve, any}`, and a command domain's run server for `erx_start` and `erx_job` from its session's domain, the second only at a run's alias; each unwrap of a request admits it only when the names its reply goes to are of `D`, and an unwrap of a reply takes it at the request's own alias whatever `D` ([The peer](#the-peer)); everything else reaches its process as an unknown message that carries its origin, and `sys` takes nothing apart; and a group leader never crosses between two domains of this machine: a spawn request's child takes its own domain's `init`, `group_leader/2` refuses a leader or member of another domain, `erts_set_group_leader` refuses a leader of another domain, and the funnel's grammar has no `GROUP_LEADER`, so no process's group leader is a process of another domain of this machine and io sends no request or reply to one on its own; an io message sent there explicitly arrives enveloped, and no stock io server or client accepts it ([Spawning](#spawning)) | a delivery path that skips the wrap; a child of a spawn request that keeps the requester's group leader; a setter that takes a leader of another domain; a `GROUP_LEADER` frame delivered; an OTP module outside the list that matches the envelope, `sys` or `proc_lib` above all; a served unwrap without the check of `From` | the source check of [design.md](design.md#chokepoint-checks) on OTP's modules, with a seeded extra site; every `sys` call from another domain on a `gen_server`, a `gen_statem`, a `gen_event` and a plain `sys` loop times out, the process runs on and its state is unchanged, with the seeded failure of edit 16 delivering raw; the `system_domain` suite's `group_leader_cross` checkpoint and the funnel's refusal of `GROUP_LEADER`, each with a seeded failure ([Verification and testing](#verification-and-testing)) |

## On Fiasco

Until erXos's kernel is written, domains and their connections run on the
Fiasco behind the same kernel interface
([design-fiasco.md](design-fiasco.md)). Everything this document
specifies above `liberx` is the same code on both: the domain service, the
funnel, the peer, exports, introductions, the wake handshake and the
domain library's creation plan. What stands behind the kernel calls is a
row of [Fiasco's call table](design-fiasco.md#the-call-table) each:

* a connection's sides are memory objects of the root task's pool, which
  the domain library creates and passes; each party's `liberx` maps its
  own side writable and the peer's read-only, a request the root service
  performs at the rights asked for, and destroying a side revokes it in
  every task that maps it
  ([Sharing memory between tasks](design-fiasco.md#sharing-memory-between-tasks));
* a bell is an IRQ object that the domain library creates and binds to
  the consumer's group, whose deliveries reach the consumer task's
  readiness dispatcher, and any holder triggers it
  ([Interrupts and readiness](design-fiasco.md#interrupts-and-readiness));
* the domain library installs a connection's objects into both parties
  with `erx_cap_pass` from its own table into a space it created
  ([Passing a handle](design-fiasco.md#passing-a-handle)); passing at an
  IPC rendezvous stays refused, and no connection needs it;
* a domain's space is a Fiasco task that the root service creates with its
  parent recorded and ends with its sub-spaces, children first; its exit
  record carries the exit status, or `crash`
  ([Spaces, parents and exit records](design-fiasco.md#spaces-parents-and-exit-records));
* budgets and groups are records with nothing charged or enforced, and
  every field of a domain's budgets, `used` included, reports `unsupported`
  ([Budgets and groups as records](design-fiasco.md#budgets-and-groups-as-records)).

D1 to D7, D9, D13 and D17 hold on Fiasco for every domain whose
runtime goes through `liberx`. D1 to D6, D9 and D13 rest on user-mode code.
D7 and D17 rest on the stop, which the root service carries out without
the runtime: it deletes every thread of the space and of the spaces below
it, and posts the exit record only after the last deletion has returned,
so a dead domain's write position is final when its end is reported. What
Fiasco lacks there is a bound on how long a stop takes, since the one
service thread carries it out among every other request (K18); that bound
and the tests under hostile load are erXos's kernel's
([Downsides against erXos's kernel](design-fiasco.md#downsides-against-erxoss-kernel)). D12's
limits are the runtime's own and hold, but the memory they bound is
charged to budgets that are records, so D12's assertions about budgets
report `unsupported`. D16 holds in part: each side has one writer because
the reader's `liberx` maps it read-only, and only the system domain
deletes a connection's objects, since only an object's creator may destroy
it; its charging to child budgets is recorded, not enforced. Nothing on
Fiasco holds a domain that bypasses `liberx` and calls Fiasco itself, or
maps a side writable it should only read; development builds run trusted
code only.

The tests of [Verification and testing](#verification-and-testing) run on
Fiasco with three limits. The hostile runtimes run, and their verdicts
on frames (what the funnel accepts, refuses and decodes, and what a forged
sender or name gets) count; their bounds on memory charged to a budget, on
CPU grants and on an innocent peer's latency report `unsupported` and are
checked on erXos's kernel. The check that no party can delete a
connection's objects passes through the creator-only destroy, since no
pass on Fiasco conveys `DESTROY`; it proves the root service's
rule, not a kernel's. Lane and wake timings are provisional: a bell on
Phase 1's backend is an IRQ object behind the root service, which serves the whole
machine on one thread, so no code above `liberx` may depend on a bell's
latency, and no decision is taken from those numbers. The hosted backend
carries the rows between tasks too, each domain a macOS process, so the
lane, connection and funnel tests also run there under the sanitizers
([design-runtime.md](design-runtime.md#hosted-mode)).

A release on Fiasco ([design-fiasco.md](design-fiasco.md)) changes four
of these rows and nothing above `liberx`. A bell's trigger is the
ringer's own Fiasco invocation, with no right to bind, so a bell's
latency no longer passes through the root service. Budgets are walls, a
Fiasco factory for each domain's kernel memory and the root's record for
its user pages, so D12's budget assertions and the hostile runtimes'
memory bounds run. A handle is a Fiasco slot with rights the root records
and Fiasco's capability rights enforce. No task writes its own page
tables or object space, so a domain that bypasses `liberx` still reaches
only what the root placed in it and maps nothing itself, and D16's one
writer per side holds whatever its runtime does. The bound on a stop,
the CPU grants and an innocent peer's latency within one band stay
`unsupported`, as the downsides of design-fiasco.md list (FD20, FD15
and FD31).

## Data model

### Domain ids, pids and references

A **domain id** is a 32-bit number, never reused within a boot. Ids start
at 4, because a domain's id is its node's creation and stock ERTS gives
no node a creation below 4 (`erlang:setnode/2`): the system domain is 4,
every other domain takes the next unused id from the domain service, and
creating a domain after the last id fails with `system_limit`
([design-system.md](design-system.md#creating-a-domain)). Programs take
no id: a program is a sub-space of its session
([design-programs.md](design-programs.md#a-program-is-a-port)), so ids are
spent only by domains, which a principal's quota bounds.

**Every domain is a node.** A domain's **node name** is its name, an
identifier ([design-system.md](design-system.md#identifiers)), at the
machine's host name: `web@erxos`, `system@erxos`. Its node's
**creation**, the 32-bit field that ERTS and the external term format use
to tell one run of a node from the next, is its domain id. The runtime
starts its node under that name and creation, both from its boot
information, before it reads its first frame, so `node()` is the domain's
own name from the start and `erlang:system_info(creation)` its id.
Domain identity therefore is ERTS's own node identity, used as stock
ERTS uses it:

* **Names.** At most one live domain holds a name at a time. A name
  belongs to the principal whose domain first takes it, for the rest of
  the boot: only that principal's domains take it again, one at a time,
  and each later domain of the name is a new run of the same node, with a
  new creation. The configured domains are created first at boot, so they
  hold their names before any principal can take one. Sessions and command
  domains take numbered names from their principal's pool instead,
  `<principal>_<n>@<host>`, free again at each domain's end
  ([design-system.md](design-system.md#identifiers)). Each principal binds
  at most `names` names in a boot ([Principals, sessions and
  quotas](#principals-sessions-and-quotas)), which bounds the atoms the
  system domain makes for node names (D5): the domain service makes a
  name's atom once, when the name is first bound, and every later domain
  of the name reuses it.
* **Pids.** A pid is ERTS's: a number and a serial, with a node name and a
  creation ([research](research-erts-internals.md#pids)). Its node is its
  owner domain's node, and its creation its owner's domain id. A
  runtime's own pids are ERTS internal pids; every other pid is an
  external pid of another node. ERTS orders pids by serial, number, node
  name and creation, and hashes them by number alone in `phash/2` and
  `phash2/1`, so order and hashes agree in every domain. A pid of an
  ended domain carries that domain's id, which no later domain of the
  same name has, so it names no process of the later one: a message or an
  exit signal to it reaches the later domain's funnel, which finds its
  target dead ([The funnel](#the-funnel), step 4), and a link or monitor
  of it is never sent: the asking runtime answers it itself, with the
  exit or `DOWN` of reason `noproc`, as stock ERTS answers one of a pid of
  an earlier run of its own node. The later domain could answer it only
  in the dead pid's name, which the sender rule refuses (D6).
* **References.** A reference carries its creator's node name and
  creation in the same way, so references of different domains never
  collide, and a runtime recognises its own. Every reference has four
  opaque 32-bit words, drawn so that no domain can guess another's
  ([design-runtime.md](design-runtime.md#unguessable-references)). An
  alias has the same representation as an ordinary reference; only its
  owner's local metadata associates it with a process, and only its
  owner's export table says who may send through it.
* **Text.** The one difference in how identity looks, and the user's
  decision: pids print as `<D.N.S>`, references as `#Ref<D.a.b.c.d>` and
  ports as `#Port<D.N>`, with `D` the owner's domain id, its node's
  creation, in every domain, where stock ERTS prints 0 for its own node
  and an index of the node name for another. A pid therefore reads the
  same wherever it is printed and names its owner. `list_to_pid/1`,
  `list_to_ref/1` and `list_to_port/1` read the same forms: `D` names the
  domain's own node when it is its own id, and otherwise the node of a
  connection whose creation is `D`; a `D` that is neither is `badarg`, as
  stock ERTS answers a number that names no connected node. `D` is the
  creation of the node the term itself carries, so a pid of an ended
  domain keeps printing that domain's id after a later domain of its name
  has connected. In ERTS that is the channel-number macros and the parsing
  BIFs ([design-runtime.md](design-runtime.md#connections-in-erts)); it is
  a documented difference from stock OTP, with a test, and the oracle's
  comparison accounts for it.
* **No magic reference crosses a domain.** ERTS calls a reference to an ETS
  table, a NIF resource or prepared code a magic reference. Every runtime
  decodes a reference from a frame as a plain reference, so outside its
  domain it is only a number, even when it comes back. The rule is the
  decoder's: a decode over a connection never promotes a reference to a
  table or resource, and a local `binary_to_term/1` does, as in stock
  OTP ([design-runtime.md](design-runtime.md#unguessable-references)).

**An exposed domain.** A domain that other machines reach keeps its node
name and creation on the network ([design.md](design.md#networking));
[design-network-stack.md](design-network-stack.md#distribution-to-other-machines)
defines the carrier that serves those connections, OTP's TLS carrier in
release builds, and the port mapper that resolves the domain's name
there. Three rules hold whatever
it chooses:

* a node name at the machine's host name is reached only through a lane:
  the connection agent alone serves those names, and only for connections
  the system domain made, and the network carrier refuses a remote node
  that presents one, so no other machine stands in for a domain of this
  one (D2);
* a pid, reference or alias of another machine never crosses a lane: the
  funnel's grammar admits only node names at the machine's host, so a
  frame that carries one is malformed, and an exposed domain that hands
  another domain work for a remote process stands a local process in for
  it. Lanes therefore carry one shape of name, whose references all have
  four words, and a domain that is not exposed never holds a name it
  cannot reach;
* a domain's id is the creation of its lane alone: a message from a node
  of another machine never arrives in an envelope whose `D` is a domain's
  id, and the names such a node builds never carry one as their creation
  to `erx_dist:owner/1`, so a check of `D` or of a name's owner against a
  domain's id, an `erx_fs` grant's or a served `gen_server`'s, admits
  only that domain (edit 16).

A runtime needs no permission to create a process: its pid space is its
node's creation, delegated once when the domain is created.

### Connections

A **connection** joins two domains that the system domain has introduced. It
is two **lanes**, one in each direction, and, between a display and a
client of it, the client's **pixel area** (below), and nothing else: no record of it
exists anywhere but in the system domain, which made it, and in the two
runtimes, which use it.

A connection is all two domains share, and no capability passes between
two domains. The kernel lets spaces that share an IPC gate pass
capabilities at a rendezvous, within each type's pass set
([design-kernel.md](design-kernel.md#passing-capabilities)), and within a
domain's tree, a domain and its sub-spaces or a session and its programs,
that is the ordinary way to hand one over. Between domains no gate is
shared: the domain library, the one installer of capabilities into a
domain, installs connections, resources and the sealing page, and never a
gate of another domain
([design-system.md](design-system.md#the-domain-library)), and no system
manifest introduces a gate that two domains share. So every cross-domain
signal is a frame on a connection, and every page two domains both map is
an object the system domain created and charged to an outer budget.

**A lane** carries frames from its producer to its consumer. It has:

* a **ring**: a header page and a data area, in memory the producer alone
  writes and the consumer maps read-only;
* a **reader page**, in memory the consumer alone writes and the producer
  maps read-only;
* a **bell**: an IRQ object that the system domain binds to the consumer's
  group, with a label it tells the consumer, and that the producer holds
  with `TRIGGER` alone, which is exactly what the IRQ object's pass set
  conveys ([design-kernel.md](design-kernel.md#passing-capabilities)).
  `BIND` never passes (K24), so the consumer holds no capability to its own
  bell and needs none: it takes the bell's deliveries from its group's ready
  list.

**A group's labels.** The ABI splits every group's label space in two at
`ERX_LABEL_SPLIT` (2^31). Labels below it are the system domain's: it
assigns a bell's label from a per-domain counter it keeps, for the
doorbells it binds into the domain's group (a connection's lanes), and
tells the domain the label in `connection_up`. Labels at or above it are
the domain's own runtime's, for the doorbells it binds itself (channels,
pipes and devices). The halves never meet, so the system domain and the
runtime choose labels without asking each other, and the consumer keys
its connection records by the label it was told, so a delivery from its
group's ready list names the connection exactly
([design-scheduler.md](design-scheduler.md#park-and-wake)).

**A delivery is a hint to look.** Every sink treats a delivery as a reason
to read its source, never as an event in itself: a bell's ring makes the
runtime read the connection's lanes, a doorbell of a channel or a pipe
makes it read that ring, and an interrupt makes a driver read its device's
status. What the sink acts on is what it finds. So a label is free again
once the object bound with it is unbound: a delivery that reaches a later
sink of the same label costs one look, which finds nothing or what the
sink's next look would have found. The system domain reuses a connection's
label once the connection's objects are deleted, the runtime reuses its
own once it has unbound the object, and neither half runs out
([design-runtime.md](design-runtime.md#the-event-table)).

The two lanes of a connection share their memory objects pairwise, so that
the lanes are two objects, of which each party writes one and reads the
other. Party X's
**side** of a connection is one memory object:

```text
side of X on the connection X <-> Y: X writes it, Y maps it read-only, Y pays for it
  page 0        ring header of the lane X -> Y          erx_lane_hdr_t
  page 1        reader page of the lane Y -> X          erx_lane_rpage_t
  pages 2 ..    data area of the lane X -> Y            Y's `lane` bytes
  then          on the system domain's side of a        Y's `connections` slots
                domain's system connection alone:
                the control table
```

Every page of a connection is therefore written by one party and read by
the other. It is charged to a **child budget** for that connection, carved
from the **outer budget** of the party that reads it (D16). A domain's
outer budget is the part of its budget for what another domain maps, the
crash area charged to it directly; the domain holds no capability to it or
to any of its children, and only the system domain charges to them and
destroys them ([design-system.md](design-system.md#ending-a-domain)). It
destroys a connection's child only once both parties have let go of the
connection, and an ended domain's outer budget only once no child
remains, so an object never vanishes under a peer that still maps it
([Introduction and connection down](#introduction-and-connection-down)).
X's side is created from Y's child and sized
by Y's `lane` limit, since Y is who reads the ring in it; and the bell
bound to X's group is created from X's child, since X is who waits on it.
Per object:

| Object | Its pages | Written by | Read by | Charged to |
| --- | --- | --- | --- | --- |
| X's side | ring header and data area of X -> Y; reader page of Y -> X | X | Y | Y's child for the connection |
| Y's side | ring header and data area of Y -> X; reader page of X -> Y | Y | X | X's child for the connection |
| X's bell | none: an IRQ object bound to X's group | rung by Y | taken by X | X's child for the connection |
| Y's bell | none: an IRQ object bound to Y's group | rung by X | taken by Y | Y's child for the connection |
| the pixel area, where the connection has one | the pixels of the client's windows | the client | the display | the display's child for the connection |

**A pixel area** is a connection's fifth object, on the connection
between a display and a domain granted its window tree: one memory
object of the size the manifest gives that grant, which the client alone
writes and the display maps read-only, charged as every page of a
connection is to its reader's child, and created and deleted with the
connection's other objects
([design-display.md](design-display.md#the-pixel-area)). It carries
pixels and no frame: nothing in it is a length, an offset, a pid or a
capability that its reader acts on, the funnel never reads it, and so
the lanes stay the only way a signal crosses. No call makes, grows or
shrinks one after its connection is made.

A domain's connection to the system domain is the one exception to
charging the reader: both sides and both bells are charged to the domain's
child for that connection, so no object of a domain's connection is
charged to the system domain's budget, and the lane it reads from the
domain, which its own `system_lane` sizes, is the domain's to pay for
([Flow control](#flow-control)), as is the control table on the system
domain's side (**The control table**, below).

The system domain carves a connection's children and creates every
object of a connection, two sides, two bells and its pixel area where it
has one, with `ALLOC` on the
children, from the two domains' outer budgets, which it holds as their
creator; binds each bell to its consumer's group, on which it holds
`SIGNAL` as the group's creator; and gives each party three capabilities:
its own side with `READ`, `WRITE` and `MAP`; the peer's side with `READ`
and `MAP`; the peer's bell with `TRIGGER`. A pixel area adds one to
each: `READ`, `WRITE` and `MAP` for the client, `READ` and `MAP` for the
display. No capability it gives carries
`DESTROY`, which no pass conveys anyway
([design-kernel.md](design-kernel.md#passing-capabilities)), so neither
party can delete anything of the connection and neither can make the other
fault on a mapping; the system domain alone deletes a connection's
objects, and only once each party has unmapped them or ended, never on a
timer while a party lives ([Introduction and connection
down](#introduction-and-connection-down)). This is the kernel's rule for
servers, that a space never maps memory another space can delete
([design-kernel.md](design-kernel.md#closing-and-deleting)), applied to
two equals.

The ring header (`erx_lane_hdr`), the reader page (`erx_lane_rpage`)
and the record header (`erx_lane_rec`) are layouts of
[abi/erx_abi.txt](../abi/erx_abi.txt), which names each field's writer
and memory order. The producer alone writes the ring header: `wpos`, the
bytes published since the lane was created, and `need`, the consumer's
position it waits for. The consumer alone writes the reader page: `rpos`,
the bytes consumed, and `wake`, the producer's position it waits for.
Each page is zeros after its fields up to 4 KiB. A record is a 16-byte
header, `len` (the body's bytes), `kind` (`ERX_REC_FRAME` on a connection
or a channel) and a `zero` word, then the body padded to 16. Each party
copies each field of the other's page once and validates the copy before
it uses it.

Positions count bytes since the lane was created and never wrap in practice
(2^64 bytes); a position's offset in the data area is the position masked by
the area's size, a power of two from `ERX_LANE_MIN` (4 KiB) to
`ERX_LANE_MAX` (16 MiB). Positions, record headers and the area are
multiples of 16, so a header never straddles the end of the area, and only a
body continues at offset 0; the funnel's copy of a body handles the wrap,
since it copies the body out before it looks at it. A ring has no padding:
its free room is exactly its size less its unread bytes. Each party takes
the data area's size from the system domain's word when the connection comes
up, never from a page the other party writes.

**A record is read as it is published.** A record's body may be longer than
the room its producer has when it starts writing it, and longer than the
whole lane. The producer writes the header, then as much of the body as
fits, publishes that by storing `wpos`, and writes the rest as room returns;
the consumer reads the header as soon as it is published, validates it, and
copies the body out as its bytes arrive, advancing `rpos` behind what it has
copied so the room returns at once. So a lane of 64 KiB carries a frame of 1
MiB, in as many turns as the lane's size divides it, and no frame is ever
split into pieces that need reassembling: there is one record, read from one
place, in order. The only state either party keeps for an open record is
where it is in that one record, in its own memory.

**Publishing is a release, reading an acquire.** Each party publishes its
position with a release store and reads the other's with an acquire load:
the consumer acquire-loads the producer's `wpos`, and the producer
acquire-loads the consumer's `rpos`. Each release store pairs with the
acquire load that reads it, so every byte a producer wrote below the `wpos`
it published is visible to a consumer that has read that `wpos`, and a
consumer has finished copying every byte below the `rpos` it published
before a producer that has read that `rpos` writes over them. Every other
load from the other party's pages, of a record's header and body and of
`wake` and `need`, is a relaxed atomic load: what is copied is validated
before it is used, and the wake handshake below orders its own loads with
its fences.

**The wake handshake.** Each party waits only on its own bell, and each bell
says one thing: look at this connection, both lanes. A party that has
nothing to do on a connection publishes the position it waits for and parks
on its group; the other party rings when its own position reaches it:

| Party | Waits for | Publishes | The other rings when |
| --- | --- | --- | --- |
| the consumer, with nothing to read | the next record | `wake = rpos + 1` in its reader page | its store of `wpos` moves from below `wake` to `wake` or past it |
| the producer, with a frame that does not fit | room for the rest of the record, or for a quarter of the lane, whichever is less | `need = wpos + bytes - size` in its ring header | its store of `rpos` moves from below `need` to `need` or past it |

Each follows one pattern: the waiter stores the position it waits for,
executes a full fence, reads the other's position once more and waits only
if it is still short; the mover stores its position, executes a full fence,
reads the waited-for position and rings only if its store crossed it. The
two fences close the window in which each side reads the other's old value:
at least one of them sees the other's store, so no wait is lost. A party
that moves its position without crossing the published value rings nothing,
so a busy lane costs no kernel call at all; a party that publishes a
position already crossed is never rung and is not waiting. Setting up
a reader publishes `wake = 1`, as an armed take at position 0 does, so a
consumer set up before its producer runs is rung at the first record
without having taken first; one whose producer may already have
published takes once before it first waits. Triggers that
come before a wait count once, and a trigger never waits
([design-kernel.md](design-kernel.md#messages-gates-and-irq-objects)), so a
peer that rings needlessly costs the waiter at most one wake for each of its
waits and costs itself one kernel call for each ring. A delivery names the
bell's label, so a runtime with many connections learns exactly which rang
from its group's ready list, without polling any of them
([design-scheduler.md](design-scheduler.md#park-and-wake)).

**Lane sizes.** A domain's `lane` limit sizes the data area of every lane
it reads ([Principals, sessions and
quotas](#principals-sessions-and-quotas)), 64 KiB by default: enough that
a sender of small frames and a receiver that drains at each bell
rarely meet a full lane, and small enough that a domain's connections cost
it tens of kilobytes each. The system domain sizes the lane it reads from
each domain by its own `system_lane` (16 KiB by default) when it admits
the domain, and charges it to the domain's child for the system connection
([Connections](#connections)): that lane carries requests to facets, spawn
replies, log records and console output, each small. The system domain's
mappings of that lane are one term of a fixed sum, which is everything one
domain can make the system domain hold ([Flow control](#flow-control)). A
domain that wants more throughput from a peer raises its own `lane` within
its principal's ceiling, at its own cost. Experiment E-D1 sets both
defaults.

**The control table.** The records of the connection protocol,
`connection_up` and `connection_down` ([Messages between the domain
service and a
runtime](#messages-between-the-domain-service-and-a-runtime)), travel in
no ring. The system domain's side of a domain's system connection ends in
a **control table**: one **control slot** for each connection the
domain's `connections` quota allows, each holding at most one
connection-control record, a frame in the format of [Frames](#frames) of
at most `ERX_LANE_CTL_SLOT` bytes, the bound the longest record fixes,
which is the `connection_up` naming a peer of the longest node name. The
system domain alone writes the table, and the domain maps it read-only
with the rest of that side, which the domain pays for. A slot is not in
the ring, so no ordinary frame can take one, a record waits neither for
room in the ring nor behind anything queued for it, and the ring's data
area is the domain's `lane` alone.

The table begins where the data area ends, at `ERX_LANE_SIDE_DATA` plus
the domain's `lane`: an index of one entry per slot, then the slots'
frames, slot `i`'s at `16 * connections + i * ERX_LANE_CTL_SLOT` from the
table's start, the whole rounded up to a page. `ERX_LANE_CTL_SLOT` is a
multiple of 16.

An index entry (`erx_lane_ctl` in [abi/erx_abi.txt](../abi/erx_abi.txt))
holds `seq`, the records written into the slot since the table was
created, stored with release order after `len` and the frame and loaded
by the domain with acquire order; `len`, the bytes of the slot's frame, 8
to `ERX_LANE_CTL_SLOT`; and a zero word. The system domain alone writes
the entry, and the domain copies each field once and validates the copy
before it uses it.

The system domain writes a record into a slot by writing the frame and
`len`, then storing `seq` plus one with release order, and then ringing
the domain's bell; a record costs one ring, whatever the domain waits
for. The domain keeps in its own memory the `seq` it last took from each
slot, and at each look at its system connection takes every slot whose
`seq` differs from its copy: it copies `len` and `zero` once, checks
that `len` lies in range and `zero` is zero, copies the frame once and
runs it through the funnel as it does a frame from the ring, which
delivers it as a message from its sender, the domain pid
([design-runtime.md](design-runtime.md#connections-in-erts)). Which slot
a record goes in is the domain service's choice: each record takes the
lowest slot no other connection of the domain holds, and its connection
holds that slot until the domain gives the answer the record waits for
(`connection_mapped` or `connection_lost` to a `connection_up`,
`connection_unmapped` to a `connection_down`), or has ended. A
connection has at most one record unanswered and counts against
`connections` for at least that long, so every connection the domain
service may make finds a free slot.

**A slot is rewritten only after its last record is answered.** A slot
passes to another record only once the domain has answered the one
written into it, and within one connection the domain service
writes `connection_down` only once the domain has answered the
connection's `connection_up`. The domain answers a record only after it
has taken it, so no write overlaps the domain's copy and no record is
overwritten before it is taken. A `seq` that moved by anything but one says
the system domain broke that rule; the domain counts it as a rewritten
slot and takes the newest record.

The domain service also sends a domain the control records about one
peer node name one at a time, through its domain pid, each once the
domain has answered the last: the `connection_up` of a later domain of
the same name waits for the answer to the earlier connection's
`connection_down`. So at most one record per peer name is ever
outstanding, the records about one peer name arrive in the order sent,
and a runtime never sees a connection come up for a node name whose entry
is still up. Records about different peer names may arrive in another
order than the domain pid wrote them, since the domain takes slots in
index order; the agent handles each on its own and depends on no order
between them, which makes this the one exception to D9. The domain pid
sends its domain nothing else but, at its end, the `DOWN`s of the
domain's monitors on it, which travel in the ring and may pass a record
still in its slot; the domain pid and its domain end together
([Domains](#domains)), so such a record is about a domain that is
stopping.

### Frames

A **frame** is one signal crossing a domain boundary, the body of one lane
record:

```text
frame
  u32  ctl_len      bytes of the control term, at most ERX_CTL_MAX (4 KiB)
  u32  payload_len  bytes of the payload term, 0 when the operation has none
  ctl_len bytes      control term: external term format, version byte 131
  payload_len bytes  payload term: external term format, version byte 131
```

The control term is the control tuple of OTP 29.1.2's distribution protocol
for the operation (OTP 29.1.2's `erts/doc/guides/erl_dist_protocol.md`), and the payload
is the message, exit reason or argument list that the protocol sends after
it. Frames are encoded with the **peer's flags**: the mandatory set of OTP
29 (`DFLAG_DIST_MANDATORY`) plus `DIST_MONITOR`, `DIST_MONITOR_NAME`,
`EXIT_PAYLOAD`, `SEND_SENDER`, `SPAWN`, `ALIAS`, `UNICODE_IO` and
`NATIVE_RECORDS`, with `PUBLISHED`, so every connection is visible
([The peer](#the-peer)), and none of the atom caches,
`FRAGMENTS`, `ALTACT_SIG` or `BIG_SEQTRACE_LABELS`. ERTS sends
`MONITOR_P`, `DEMONITOR_P` and the monitor exits only to a peer that has
both `DIST_MONITOR` and `DIST_MONITOR_NAME`; without both it reduces every
monitor of a remote process to a watch on the connection
(`beam/dist.c:1504`, `:1533`, `:1559`), so the flag set carries both.
ERTS encodes a native record as `RECORD_EXT` whatever the peer's flags
(`erts/emulator/beam/external.c:4006-4025`), so the grammar admits it.
Two consequences of the flag set are deliberate:

* **Trace tokens.** ERTS still sends a sequential-trace token with a small
  label to a peer without `BIG_SEQTRACE_LABELS` (`beam/dist.c:1573-1589`).
  The peer strips tokens, so no `_TT` operation appears and a traced
  process's cross-domain sends arrive untraced.
* **No alternate actions.** Without `ALTACT_SIG`, a priority send to another
  domain arrives as an ordinary message, and an exit signal sent to an alias
  of another domain's process has no effect (`beam/dist.c:1646`,
  `:1809-1813`).

The operations a domain may send, with the right the receiver's export table
must give the sender on the target:

| Operation (number) | Target | Right needed |
| --- | --- | --- |
| `SEND_SENDER` (22), payload message | `ToPid` | send |
| `ALIAS_SEND` (33), payload message | `Alias` | send on the alias |
| `LINK` (1) | `ToPid` | link, or none when `ToPid` already holds a link with `FromPid`, which the frame then creates nothing |
| `UNLINK_ID` (35), `UNLINK_ID_ACK` (36) | `ToPid` | none |
| `MONITOR_P` (19) | `ToProc`, a pid | send |
| `DEMONITOR_P` (20) | `ToProc`, a pid | none |
| `PAYLOAD_MONITOR_P_EXIT` (28), payload reason | `ToPid` | none |
| `PAYLOAD_EXIT` (24), payload reason | `ToPid` | none |
| `PAYLOAD_EXIT2` (26), payload reason | `ToPid` | exit |
| `SPAWN_REQUEST` (29), payload arguments | the receiving domain | spawn, on the domain's name; malformed into the system domain |
| `SPAWN_REPLY` (31) | `To` | none: must match a pending spawn of `To` |

OTP's `GROUP_LEADER` (7) is outside the grammar, and a frame that carries
it is malformed. A group leader is the process that serves its members'
io, and the io protocol has the server apply code its client names
(`io:format`'s request carries a module, a function and arguments that
`group` applies), so a leader in another domain would run code chosen by
that domain. No group leader therefore crosses a domain: the caller's
runtime refuses `group_leader/2` on a process of another domain, and a
spawn request's child takes its own domain's `init` as its leader
([Spawning](#spawning)).

**Registered names stay inside their domain.** A registered name is a
name anyone can guess, not one its owner handed out, so no export covers
it, and a name registry that spans domains would let one domain register
or join names in another; names across domains are the exports the
owner's runtime writes. The sender's peer therefore never writes the two
operations that address a registered name of another node: `{Name, Node}
! Msg`, OTP's `REG_SEND`, is dropped and counted in the sender's runtime,
as a message to a name not registered there, and
`monitor(process, {Name, Node})`, a `MONITOR_P` of a name, is answered at
once by the sender's runtime with `DOWN` and reason `noproc`, as for a
name not registered (toward a domain whose connection is not up, with
`noconnection`, as stock answers for a node it cannot reach). A frame
that carries either anyway is malformed.
`global` and `pg` therefore stay within each domain, and `rpc` and `erpc`,
which spawn their calls, reach a domain that exports `spawn` to the
caller's.

**The system domain serves no spawn.** What runs there is the system's
own code, started by its own policy, and a domain reaches a system
service through its facet. The system domain exports `spawn` to no
domain: its runtime answers `erx:export` of `spawn` on its own name with
`{error, badarg}`, so its export table never holds it. A spawn request
names its module, function and options by atoms, and the system domain's
safe decode refuses one it lacks ([The funnel](#the-funnel)) in a
control term by ending the connection, so a request it would refuse
anyway could end the connection of a domain that did nothing wrong. As for a registered name, the sender's peer therefore never
writes one: a spawn toward the system domain's node, the node the boot
page's system connection names, fails at once in the sender's runtime
with `noconnection`, what an unauthorised spawn gets, and writes
nothing. A `SPAWN_REQUEST` on a lane into the system domain is malformed
whatever the export table holds, so none reaches the system domain's
decoder.

**A control term names only atoms its receiver holds.** Besides a spawn
request's module, function and options, the atoms a control term of the
grammar names are the node names of its pids and references and a spawn
reply's error. The error is one of the closed set ERTS's spawn-serving
code writes (`beam/dist.c`, `erts_net_message`'s `DOP_SPAWN_REQUEST`):
`badopt` for an option list it refuses, `noconnection` for a spawn
answered as unauthorised or toward a dead target, and `system_limit`
for one over a limit or a process it could not create. Every runtime
holds these three, and a reply with any other error is malformed on
every lane. So a control term into the system domain names no atom but
its two ends' node names and these three, and its safe decode refuses
none; were one refused, ERTS would log the refusal, naming the peer and
not the term, and end the connection.

**Signals that need no right.** An unlink, its acknowledgement, a demonitor,
a link exit and a `DOWN` each change only a relation between their target
and the sending process, which the sender rule makes the sender's own, and
none produces anything the sender could observe: the receiving runtime acts
on a link exit or a `DOWN` only for a link or monitor it holds, and ERTS
acknowledges an unlink whether or not its target lives or holds the
connection (`beam/erl_proc_sig_queue.c:2707-2729`, `:6663-6694`). Asking a
right for them would let a full export table leave a link or a monitor that
can never be answered; needing none, they convey nothing either. Names in
their reasons remain inert data. A `LINK` to a process that already holds a
link with its sender changes nothing and needs no right either: `link`
guards making a link, and a runtime answers a `LINK` with `noproc` only
when its process holds no link with the sender, so a `noproc` never ends a
link whose other half exists, as in stock OTP, where only a process that
does not exist, and so holds no links, answers one. Creating nothing, such
a `LINK` takes no room within `peer_held` and is never answered with a
`system_limit` exit ([The peer](#the-peer)); that limit applies only to a
`LINK` that creates a link.

A `SPAWN_REQUEST` is OTP's own, `{29, ReqId, From, GroupLeader, {Module,
Function, Arity}, OptList}`; the lane names the domain it is for, so the
term needs no domain field, and the target runtime serves it with ERTS's own
spawn code. Every other operation, including `SEND` without a sender,
`REG_SEND`, a `MONITOR_P` or `DEMONITOR_P` of a registered name, `EXIT`,
`EXIT2` and `MONITOR_P_EXIT` without payloads, the `_TT` forms and
`ALTACT_SIG_SEND`, is outside the grammar.

### Exports

A domain's **export table** says which of its names each peer may act on. It
is private to the domain's runtime, which alone reads and writes it; no
other domain and no service maps it. It is not a structure of its own: a
name's **holders**, the peers given the name and what each holds on it,
live on the name's own record in the runtime, a pid's on its process, an
alias's on the alias's local state, and the domain's name on the runtime's
record of the domain. The rights are the `right` flags of
[abi/erx_abi.txt](../abi/erx_abi.txt): `send` (messages, alias sends,
monitors), `link`, `exit` (`exit/2`, `kill` included), `spawn` (on the domain's name: spawn into the domain)
and `introduce` (on a domain pid: introduce its domain). A name's holders
are a list of (peer domain, rights) in one field of the record that owns
the name, freed with that record, and marked closed once the name has
ended, after which nothing writes it again.

An export therefore exists only while its name does: a process's exit and
an alias's end clear the field at the transition that ends the process or
the alias, so no holder outlives what it names, and none has to be found
and removed. An alias's field is in its entry of the runtime's alias
registry, which exists exactly while the alias's origin monitor is in its
monitor tree ([design-runtime.md](design-runtime.md#unguessable-references)). The funnel reaches a target's holders
through the record ERTS already looks up to deliver to it, and a name with
no live record has none; a peer that was never given a name finds nothing.
The runtime writes holders in exactly three cases, each an act of the
domain that owns the name (D4):

1. **Handing out a name.** When the peer's encoder puts one of the domain's
   own pids, or one of its own active aliases, into a frame bound for peer
   P, in the control term or the payload, and P holds nothing on the name
   yet, it adds P with `send` alone, which covers messages, alias sends
   and monitors. The sender of every control term is a name handed out
   this way, never with more. So a peer can message and monitor a process
   whose name it was handed, which is what answering a call and
   `gen_server:call/3`'s monitor need, and cannot link to it or kill it.
   `send` is the right to put a message into the
   process's mailbox inside its envelope; what the message then does is
   decided by the owner of the protocol it belongs to ([The
   peer](#the-peer)), so the peer can call the process only when it is a
   server started to serve other domains. A name encoded again toward a
   peer that already holds it changes nothing.
2. **A spawn into the domain.** When a peer's `SPAWN_REQUEST` makes a
   process, the runtime adds the spawner to the child's holders with
   `send`, `link` and `exit` before the child runs, so a parent keeps over
   a child in another domain, a sandbox included, what ERTS gives it over
   any child: it can message and monitor the child, link to it and kill
   it, and `spawn_link` and `spawn_monitor` keep their meaning.
3. **An explicit export.** `erx:export(Name, Rights, Peer)`, called by a
   process of the domain, sets what `Peer` holds on one of the domain's
   own names to exactly `Rights`, widening or narrowing what it held. It
   is how a peer comes to hold `link` or `exit` on a name other than a
   child it spawned. `Name` may be the domain's own name, `{domain, Id}`,
   with `spawn`, which is how a domain lets a peer spawn into it, and so
   call it with `rpc` and `erpc`. It is also the only source of
   `introduce`, which means something only on a domain pid: the domain
   service, which owns every domain pid, has the domain pid write it. So neither an encoded
   domain pid nor a
   `connection_up`, which names the peer by its id, carries the authority
   to introduce that domain.

Holders end on the path that ends what they name (D13): a pid's when the
process exits, in ERTS's exit path, before the exit signals go out; an
alias's when the alias is deactivated, when its origin monitor leaves its
monitor tree or `unalias/1` clears its state, under OTP's own rules (`unalias/1`, process exit, the first
reply through a `reply` alias, the removal of a `demonitor` alias's
monitor); a holder of any name when `erx:export/3` sets its rights to none;
and every holder toward a peer when the connection with that peer goes
down. A pid export therefore lasts as long as the process: the revocable
name is an alias, as in stock OTP. An **entry** is one peer's hold on one
name, and the table holds at most `exports` entries (16,384 by default),
every one of them live. Handing out a name past that, a pid or an alias,
writes no entry and counts the failure in the one counter
`erx_dist:exports_refused/0` reads, and so does a spawn whose child the
table has no room for. The send itself goes, and the name behaves at the
peer as a dead process: a reply to an alias handed out past the bound
reaches no one, so a `gen_server:call` that handed it out times out, as one
to a process that never answers does
([design-runtime.md](design-runtime.md#unguessable-references)). An explicit
export past the bound fails with `system_limit`. A domain that fills
its own table hurts only its own correspondence.

The table answers two questions. The funnel asks whether a peer holds a
right on a target, one bounded lookup per frame, in the receiver's own
memory. A service asks what it has exported, with `erx:exports(Name)`, which
returns the peers and rights of one of its own names; the domain service
uses it to check that a caller holds a domain pid before it acts on the
caller's word ([Authority](#authority)). Nothing else reads the table: in
particular, a sender keeps no record of what it may do. It sends, and an
operation on a name it was never given comes back as an operation on a dead
process.

### Domains

The system domain's record of a domain is Erlang state of the domain
service, sized for what Erlang needs; the C that creates and ends the domain
is the domain library, which keeps the kernel capabilities
([design-system.md](design-system.md#the-domain-library)). The domain
service keeps, for each domain, its id (its node's creation), its node
name, its principal, its domain pid, its specification and limits, the
domain library's handle on it, its connections by peer domain id, its
facet grants and its state (`booting`, `running` or `ending`); and for
each connection, its two domains, the domain library's handle on its
objects, and its state, `up` or closing with the parties still to unmap.

A runtime's record of a connection is in `liberx`, one for each connection
the domain has, indexed by the label its bell was bound with. It holds
the peer's id; the domain's three capabilities (its own side with `READ`,
`WRITE` and `MAP`, the peer's side with `READ` and `MAP`, the peer's bell
with `TRIGGER`); the mappings of both sides; the two data areas' sizes,
from the system domain's word; its own write and read positions, the one
copy of each that is ever stored to its pages; the peer's positions as it
last validated them; the record it is writing and the one it is reading,
with the header, the bytes copied and the private buffer or discard mode;
the funnel's explicit stack; ERTS's distribution entry or the native
mailbox binding; its state, up or down with its reason; and its counters
of frames, bytes and drops by reason.

Every value a runtime reads from the peer's pages is validated against its
own copy before use: the peer's `wpos` must satisfy `rpos <= wpos <= rpos +
in_size` and be a multiple of 16, and its `rpos` must satisfy `rpos_seen <=
rpos <= wpos` and be a multiple of 16. A value outside its bounds is
malformed input, and the runtime ends the connection ([The
funnel](#the-funnel)). A party keeps its own positions in private memory and
only ever stores them, so nothing the peer writes moves them.

The **domain pid** stands for a domain in Erlang: an ordinary process in
the system domain, created by the domain service with the domain and
linked to the domain service, which traps exits. The domain and its domain
pid end together. Monitoring the pid watches the domain; an exit signal
from a holder of the exit right stops the domain; the domain service ends
the pid with the domain's exit reason when the domain dies; and when the
pid dies first, by an exit signal that it cannot trap, a `kill`, or by a
fault of its own, the domain service takes the connection's exit as a stop
and stops the domain ([Domain lifecycle](#domain-lifecycle)). The domain
service's own end is the system domain's: the domain service is the
system release's significant child, so its end ends the system domain
and with it every domain and every domain pid
([design-system.md](design-system.md#system-services)). The domain pid is
a proxy built from ordinary processes, so nothing in the kernel knows
about it, and it exports itself, as the domain service directs, to the
domain's creator with `send`, `link`, `exit` and `introduce`; any other
domain the system domain hands it to holds `send` on it, enough to
monitor the domain and nothing more, and gets `introduce` only from an
explicit export by the domain service's policy.

The domain pid is also its domain's **correspondent**: the one process of
the system domain the domain knows from its start, since its boot
information names it and it exports itself to the domain with `send`
before the domain's first thread runs. Init reports ready to it, naming
the domain's agents, with `{erx_ready, #{connections => Agent, inspect =>
InspectAgent, provides => Provides}}` (edit 65
of [design-runtime.md](design-runtime.md#the-edits-outside-syserxos)),
once its boot script has started every application and before any `-eval`;
the domain pid keeps the connection agent's pid from
that report for the domain's life, which is the agent's life too
([design-runtime.md](design-runtime.md#connections-in-erts)), keeps the
inspection agent ([design-live.md](design-live.md#the-runtime-agent)) only
when its node is the domain's node and its creation the domain's id, and passes
the report on to the domain service. From then on it relays the
connection protocol: it writes each connection-control record the
domain service hands it, addressed to the agent, into the record's slot
of its domain's control table, through the system domain's port for the
domain's system connection, which the domain service hands it once its
agent has opened that port ([Connections](#connections)), and passes each
of the agent's answers to the domain service ([Messages between the domain service and a
runtime](#messages-between-the-domain-service-and-a-runtime)). It keeps
no state about any connection: the domain service alone keeps each
connection's state and decides when each record goes. Every message from
another domain reaches it as `{erx_origin, D, Msg}` ([The
peer](#the-peer)), and it acts on one only when `D` is its own domain, so
the creator and every other holder of `send` on it can message it but not
speak for the domain.

## Algorithms and behavior

### The funnel

The funnel is the one reader of a lane's ring and the one path by which a
frame from another domain reaches a runtime (D3). It is a C17 library in
`liberx`, `erx_funnel`, linked by ERTS and by native runtimes alike, built
for the host, fuzzed, and checked differentially against `binary_to_term/1`.
It has two parts and a driver. `erx_lane_take` is the reader: it copies the
next record, or the part of it that is published, out of the lane into
private memory, and is the only function that loads from a lane's pages.
It lives in `erx_lane.c`, the one file that names a lane's shared layouts,
apart from the check and the driver in `erx_funnel.c`, so the build check
that keeps every other file off a lane's pages also keeps them out of the
pure check.
`erx_funnel_check` is pure: given the copied frame, the receiver's limits
and its export table, it returns the verdict (deliver, drop with a reason,
answer as for a dead process, or malformed) and reads no shared memory, so
it builds for the host and is fuzzed and explored there.
`erx_funnel_step(connection, allowance)` drives both: it consumes records up
to an allowance of bytes and records and returns, so the lane port's input
task reschedules itself instead of looping under an arrival flood. The funnel
runs in that task, on a scheduler of the receiving domain and its own grant:
a receiver spends its own CPU validating what it drains, bounded by its own
drain rate, as every network stack does. Its work is linear in the bytes it
reads, plus the sorting of each native record's field names.

Two outcomes are distinguished throughout. **Malformed** is what no correct
runtime writes: a position out of bounds, a header that does not add up, an
unknown tag, a sending pid of another domain. It ends the connection
([Introduction and connection down](#introduction-and-connection-down)).
**Over a limit** is what the receiver's own policy declines, which a correct
sender cannot know in advance: a frame past `max_frame`, a term past
`max_message_heap` or a facet's request limit, nesting past `funnel_depth`,
an atom past `foreign_atoms`. It is dropped and counted; ERTS likewise drops a message whose term does not
decode (`beam/erl_proc_sig_queue.c:5524-5580`), though it does not count it, with the substitutions below for signals
that must not vanish.

For each record between the lane's `rpos` and the `wpos` it read once:

1. **Positions.** Copy the peer's `wpos` once, with an acquire load that
   pairs with the producer's release store
   ([Connections](#connections)), and check it: a multiple of 16, at
   least `rpos`, at most `rpos + size`. Every later load from the lane is
   made by `erx_lane_take` with relaxed atomic loads into private memory,
   so a peer that writes concurrently can change what is copied but never
   makes the copy undefined behaviour, and the acquire makes every byte a
   correct producer wrote below that `wpos` visible to those loads; a
   pipe's reader follows the same rule
   ([design-pipes.md](design-pipes.md#the-ring)). A build
   check requires that `erx_lane_take` is the only reader of a lane's pages,
   and `erx_lane_ctl_take`, beside it in `erx_lane.c`, of a control
   table's ([Connections](#connections)), with a negative fixture.
2. **Record header.** Copy the 16-byte record header and check it: `kind` is
   `ERX_REC_FRAME`, `zero` is zero, `len` is at least 8 and at most
   `ERX_FRAME_MAX` (16 MiB), and `len` rounded up to 16 is what the body
   occupies. Then copy the frame's 8-byte header and check, with checked
   arithmetic, that `8 + ctl_len + payload_len == len`, that `ctl_len` is at
   least 2 and at most `ERX_CTL_MAX`, and that each term starts with the
   version byte 131. A body longer than what is published is read as its
   bytes arrive ([Connections](#connections)); the header and the control
   term are complete before anything below runs.
3. **Payload size.** A `payload_len` past the receiver's `max_frame` puts
   the record in **discard mode**: the funnel still reads the control term, skips the
   payload's bytes as they arrive, advancing `rpos` behind them, and
   performs step 7's substitution. The buffer for a payload within the limit
   is the receiver's own and grows as the payload's bytes arrive, never
   allocated whole on the header's word, so a sender that publishes a
   header and trickles the bytes makes the receiver hold what it has sent
   and no more; a growth the receiver cannot allocate ends the connection with
   `no_memory`, as the scratch's does below, since a record dropped for the
   receiver's shortage would lose a send or an exit unseen. Step 3 decides only how the payload is read;
   whether a frame is over a limit counts only once step 5 has found it
   authorised.
4. **Control term.** The control grammar admits only the operations of
   [Frames](#frames), each with its exact arity and element types: pids are
   `NEW_PID_EXT` and references `NEWER_REFERENCE_EXT` of four words, each
   with a node name at the machine's host; unlink identifiers are
   integers from 1 to 2^64 - 1; a spawn request's arity is an integer
   of ERTS's small range and a spawn reply's flags an integer below
   2^27, as ERTS's distribution input reads them; a spawn reply's error
   is `badopt`, `noconnection` or `system_limit`, the closed set ERTS's
   spawn writes ([Frames](#frames), A control term names only atoms its
   receiver holds); spawn options are a
   proper list of options in the shape of every option ERTS's spawn
   takes, an atom or `{Atom, Value}` with `Value` an atom, an integer
   or a map from atoms to atoms and integers, so no option names a pid,
   a reference or a fun, and ERTS's spawn in a domain that receives
   spawns answers a well-shaped option it does not know with `badopt`.
   Stock ERTS's sender passes any other
   option through, so the sender's peer checks a spawn request's control
   term with the funnel's own grammar before writing it, as it does for
   `REG_SEND`: an option of another shape is answered at once with
   `badopt`, and a control term past `ERX_CTL_MAX` with `system_limit`,
   by the sender's runtime. The control term is read whole, within
   `ERX_CTL_MAX`, so it also gets the semantic stage below: an accepted
   control term is one ERTS's distribution input decodes to the same
   term, except for the receiving domain's own pids and references,
   which ERTS rebuilds as local ones, so the target rule also bounds a
   target pid's number and serial to ERTS's internal range. Every
   refusal of a control term is malformed, since its limits are the
   grammar's own and the sender's peer keeps them; so is a
   `SPAWN_REQUEST` on a lane into the system domain, which no sender's
   peer writes ([Frames](#frames), The system domain serves no spawn). **The target rule:** every target pid
   or reference, the receiver's own (`ToPid`, `ToProc`, `To`, the alias
   of `ALIAS_SEND`, the reference of `PAYLOAD_MONITOR_P_EXIT` and the
   request identifier of `SPAWN_REPLY`), carries the receiving domain's node name, since a lane
   carries frames for its consumer and no one else; one whose creation is
   not the receiving domain's id names a process of an ended domain of
   the same name, which no longer exists, and goes to step 7 as a frame
   whose target is dead. A link or monitor of such a pid is never sent,
   since the asking runtime answers it itself ([Domain ids, pids and
   references](#domain-ids-pids-and-references), Pids): the answer would
   name the dead pid as its sender, which fails the sender rule at the
   asker's funnel, so a runtime that sends one anyway ends its own
   connection. **The sender rule:** every pid of the sender's
   own in a control term carries the lane's node name and domain id:
   `FromPid`, `FromProc`, `From` of a `SPAWN_REQUEST`,
   and the child in a successful `SPAWN_REPLY`; so does every reference the sender creates in a
   control term: the reference of `MONITOR_P` and `DEMONITOR_P` and the
   request identifier of `SPAWN_REQUEST`. Every pid a control term
   carries is therefore its target, which the target rule checks, the
   sender's own, which the sender rule checks, or the `GroupLeader` of a
   spawn request, which stays data as a pid in a payload does: OTP's wire
   shape has the slot, the sender writes its own `From` there, so the
   caller's group leader is never encoded into a frame and so never
   handed out, and the receiver ignores it. The
   receiver knows the sender by the lane; the frame only has to agree
   (D6).
5. **Authority.** An operation that needs a right is **authorised** when the
   export table holds the target's name toward the lane's domain with
   that right; an operation that needs none always is. Apart from the
   one case below, nothing else is consulted: neither whether the target process lives nor anything the
   frame says about who asks, so neither the outcome nor its timing
   reveals whether a process the sender was never given exists. A
   `LINK` without `link` is the one case decided past the table: the
   receiving runtime accepts it when its process already holds a link with
   the sender, which reveals nothing the sender's domain was not told when
   that link was asked for (Signals that need no right, in
   [Frames](#frames)). The target process decides it, when it handles
   the `LINK` in order with the signals the sender sent before it; the
   funnel only returns such a `LINK` for it to judge. Judged when the
   funnel reads the frame, a link that an `UNLINK_ID` from the same
   sender, still queued at the target, is about to remove would let the
   `LINK` make a link without the right. Nor is the answer's timing new information: the
   sender's own runtime holds the half that the target's earlier `LINK`
   created, which the lane delivers ahead of any answer, so the answer
   reveals only a relation the sender's side already knows of. An
   unauthorised operation is handled in step 7 exactly as one on a
   process that does not exist, whatever its size: authority is decided before limits, and only an
   authorised frame is measured against them, so an `exit/2` without the
   exit right has no effect even when its reason is over a limit.
6. **Payload.** First the **queue quota** ([Flow control](#flow-control)):
   when an authorised frame's target process has reached its quota of
   queued undecoded frames, the step stops here and the funnel takes
   nothing more from the lane until that count falls below the quota. The
   frame stays in the lane, the connection's open record keeps only its
   header and control term, and the lane fills behind it and holds back
   its sender. The runtime keeps the count per process: ERTS in the
   process (edit 15 of
   [design-runtime.md](design-runtime.md#the-edits-outside-syserxos)),
   a native runtime in its mailbox. An unauthorised frame never waits
   here, so the pause reveals nothing of a process the sender holds no
   right on. The payload grammar is chosen by the receiving domain: the
   system grammar for the system domain, the domain grammar otherwise; both
   are below. The pass is iterative, with an explicit stack in the
   connection's funnel state of at most `funnel_depth` entries. A term that
   ends a tuple, list, map or record (its last element, or a list's tail)
   takes no stack entry, so long lists and right-nested tuples cost nothing;
   only nesting in other positions does, and inside a map key every
   container takes an entry until it ends, since the receiver's semantic
   stage computes a key's identity from all of it. Every pid and reference remains
   byte-for-byte unchanged and grants nothing. The pass computes the term's
   decoded heap size exactly as ERTS's decoder does
   ([research](research-erts-internals.md#external-term-format)). A term
   past `max_message_heap`, or past the request limit of the target process
   when it has one ([Facets](#facets)), or nested past `funnel_depth`, is
   over a limit; a tag outside the grammar is malformed. This stage checks
   wire structure and size; semantic acceptance is completed by the
   receiving decoder, below.
7. **Act.** For an authorised, in-limit frame: hand the control term and the
   payload to ERTS's distribution input, `erts_net_message`, on the
   connection's entry, or to the native mailbox, which queues a message
   encoded on its target until a `receive` examines it. For a
   `SPAWN_REQUEST`, write the child's export toward the lane's domain before
   the child runs ([Spawning](#spawning)). Otherwise, as the receiving
   runtime itself and in order with what it sent before (D9):

   | The frame | Unauthorised, or its target is dead | Over a limit |
   | --- | --- | --- |
   | a message or an alias send | dropped and counted, as ERTS drops a message to a dead process | dropped and counted |
   | a link or a monitor | answered with the exit or `DOWN` of reason `noproc` that ERTS sends for a process that does not exist, on this lane's reverse, behind everything sent earlier | not applicable: no payload |
   | an exit signal | dropped: a dead process receives none | delivered with reason `{erx_reason_too_large, Bytes}`, `Bytes` the payload's length, or `{erx_foreign_reason, Bin}` ([Links, monitors and exits](#links-monitors-and-exits)) |
   | `exit/2` | no effect | an `exit/2` reason over the limit: delivered as `{erx_reason_too_large, Bytes}` |
   | a spawn request | answered with `SPAWN_REPLY` of `noconnection`, what a spawn into a domain that has died gets | answered with `SPAWN_REPLY` of `system_limit` |
   | a spawn reply | dropped if it matches no pending spawn, as ERTS drops a stale reply (`beam/erl_proc_sig_queue.c:5708-5724`) | not applicable |

   A frame both unauthorised and over a limit takes the first column
   (step 5).

8. **Release.** Store `rpos` past the record with release order, execute a
   full fence, read the peer's `need`, and ring the peer's bell if the store
   crossed it ([Connections](#connections)). For a long record the store and
   the check happen after each copied part, so the room returns as the body
   is read.

**Malformed input.** A frame or a position that fails steps 1, 2 or 4, a tag
outside the grammar in step 6, or a term the semantic stage below refuses,
ends the connection from the receiver's side: the runtime stops reading the
lane, counts and logs the reason once, and takes the connection down as
[Introduction and connection down](#introduction-and-connection-down) says.
A domain has no services without its connection to the system domain
([Domain lifecycle](#domain-lifecycle)), so that connection's end is the
domain's end. A runtime whose funnel finds a malformed frame on its
connection to the system domain can tell no one, so it halts its own
domain, and the end reaches the system domain's fault gate like any
other. A domain whose system connection ends for any other reason, a
malformed frame that the system domain's runtime found and the system
domain's `peer_held_total` among them, is ended by the system domain.
Three cases are not malformed:

* a well-formed frame is never malformed because of its target;
* a frame to a process the sender was never given is dropped or answered as
  for a process that does not exist, so a domain cannot probe which pids are
  alive;
* a frame over any of the receiver's limits is dropped and counted.

**The grammars**, as a positive list; any tag not listed is refused:

```text
term      = integer / float / atom / binary / bitstring / tuple / list / map
          / record / pid / reference / fun / export   ; fun, export: domain grammar only;
                                                       pid, reference: not the host grammar
integer   = SMALL_INTEGER_EXT (97) / INTEGER_EXT (98)
          / SMALL_BIG_EXT (110) / LARGE_BIG_EXT (111), at most ERTS's
            BIG_ARITY_MAX digits
float     = NEW_FLOAT_EXT (70), finite
atom      = SMALL_ATOM_UTF8_EXT (119) / ATOM_UTF8_EXT (118), valid UTF-8,
            at most 255 characters
binary    = BINARY_EXT (109)
bitstring = BIT_BINARY_EXT (77), trailing bits 1 to 8
tuple     = SMALL_TUPLE_EXT (104) / LARGE_TUPLE_EXT (105), arity below 2^24
list      = NIL_EXT (106) / STRING_EXT (107) / LIST_EXT (108), any tail
map       = MAP_EXT (116)
record    = RECORD_EXT (67): at most 65,535 fields, flags byte 0 or 1,
            module, name and field-name atoms, field names distinct, then
            one term per field
pid       = NEW_PID_EXT (88): node atom is an identifier, "@" and the
            machine's host name; any creation, which the sender and
            target rules fix in a control term
reference = NEWER_REFERENCE_EXT (90), exactly 4 opaque words;
            node atom and creation as for pids
fun       = NEW_FUN_EXT (112), at most 255 free variables; the old index
            and old uniqueness fields are integers; the creator is a pid
export    = EXPORT_EXT (113): module and function atoms, an integer arity
```

Excluded by construction: ports of every format, old pid, reference, fun and
float formats, `LOCAL_EXT`, compressed terms, distribution headers,
atom-cache references and ERTS's internal tags. The system grammar also
excludes `fun` and `export`, and the system domain's peer decodes atoms
without creating them, which is invariant D5. The host grammar, the host
link's and a program's channel's, excludes `pid` and `reference` as well.
Fixing the integer fields of `fun` and `export` as integers keeps ERTS's
decoder, which reads each of them with a nested call, one level deep. The funnel checks that a record's
field names are distinct by sorting an index of them, at most 65,535 entries
of 4 bytes, in the connection's scratch, as ERTS's decoder refuses
duplicates (`beam/external.c:5338-5348`).

The connection's scratch holds the check's explicit stack and its entries,
those field-name indexes and the map-key digests below, and its size
follows the bytes judged, never `max_message_heap`. Each stack frame is an
open container, which takes at least 2 bytes but for an export, whose 1
byte the version byte pays for, as it is only ever the top frame; so a
term of `n` bytes opens at most `n / 2` frames, and never more than
`funnel_depth`. A field name is an atom of at least 2 bytes, so the
structural pass keeps at most 2 bytes of entries a byte. The control
term's check, which also refuses repeated map keys, keeps a 16-byte digest
of each key, and of its value beside it in a map inside a key: 32 bytes for
a pair's two items, so at most 16 bytes a byte, the one pair still waiting
for its value charged to the version byte. The scratch starts at what the
longest control term needs, 65 KiB, so a control term is always judged
whole, and grows to what each record judged needs, 2 bytes a byte and up to
`funnel_depth` frames; like the record buffer, it keeps its largest size
for the connection's life. A growth the receiver cannot allocate
ends the connection with `no_memory`, as a record buffer that cannot grow
does: the shortage is the receiver's, so the frame is neither judged against
a scratch too small for it nor blamed on the peer as over a limit.

**Semantic acceptance.** The funnel's structural pass is the first stage; an
encoded queue entry is pending validation, never an accepted term. At the
receiver, ERTS's decoder, or the native `erx_etf` decoder, completes the
funnel before exposing a term to application code: it checks every remaining
semantic constraint, including map-key uniqueness under Erlang exact
equality and complete consumption of the payload bytes. Equal keys with
different permitted encodings are duplicates too; comparing wire bytes is
insufficient, and nested maps and compound keys use the same rule. The
native decoder finds equal keys by a digest of each key's canonical form,
built as the key is read, so equal keys always share a digest and two
different keys share one only by a collision of the hash, which can make
it refuse a term but never accept a repeated key. It judges pids and
references as a node other than theirs does; ERTS reads its own node's
references by three of their four words, so ERTS's decoder alone refuses
a map whose keys are two such references differing in the fourth. Every
accepted term equals the term `binary_to_term/1` decodes from the same bytes
on the pinned stock OTP. Decoding is lazy, at the receive that first
examines the message (`erts_proc_sig_decode_dist`,
`beam/erl_proc_sig_queue.c:5551`), so a message nobody reads costs the
receiver its encoded bytes and nothing more. A semantically malformed term
is malformed input: the runtime counts and diagnoses it and ends the
connection, so a malformed exit or `DOWN` reason never silently loses the
relation's terminal signal; the relation ends with `noconnection`. An atom
the system domain lacks is a safe-mode refusal, not a malformed term: a
message is dropped and counted, and an exit reason becomes
`{erx_foreign_reason, Bin}`. A payload whose safe decode refuses an atom
is refused for that atom whatever else is wrong with it: ERTS checks a
map's keys for uniqueness only once the whole term is read
(`dec_term`'s map fix-up in `beam/external.c`), and the refusal ends the read before
then, so a repeated key in such a payload is never judged and the frame
is not malformed. No decoder failure may panic the runtime or
enter an unchecked allocator failure path.

**Channel mode.** A program's channel
([design-programs.md](design-programs.md#the-channel)) is a pair of lanes
too, and the session's port driver reads it through `erx_lane_take`, but
it carries no distribution: each record is one term of the program
protocol, version byte first, with no frame header and no control term,
since a channel carries no name with authority. The funnel judges such a
record in its channel mode, `erx_funnel_channel`. A record longer than
`ERX_PROG_FRAME_MAX` bytes, the program protocol's frame bound
(`prog_frame_max` in `abi/protocols/prog.txt`), is over a limit before a
byte of it is read. The rest is step 6's structural pass, with the
receiving domain's word limit and `funnel_depth`, in the host grammar
whatever the receiving domain: no `fun`, `export`, `pid` or `reference`.
The program protocol carries none of them, and ERTS's safe decode of them
reaches past the receiving process. A fun adds a fun-table entry that only
a module purge frees, and a pid or reference of another node adds a
node-table entry. A record is decoded with no connection, so a reference
of the session's own node whose words match a live one becomes that
alias, table or resource, its shared count raised; reference numbers
are counters, not secrets, so a program could forge one, and the host grammar is
what stops it. With them refused, decoding a record the funnel accepts
changes nothing outside the receiving process, since the safe decode
makes no atom and a record only looks its definition up. The channel's
scratch is fixed for the domain, what the longest record needs. A program
has no connection to end: a record the channel mode refuses, malformed or
over a limit, ends the program with `SIGSYS`
([design-programs.md](design-programs.md#the-channel)).

### The peer

The peer is the runtime's side of the boundary: for ERTS, a distribution
layer in `sys/erxos` that gives each connection its own distribution entry,
with the peer's flags, and the lane as the carrier beneath it
([design-runtime.md](design-runtime.md#connections-in-erts)); for a native
domain, `liberx`'s lane writer and funnel used directly ([Native processes
and drivers](#native-processes-and-drivers)).

* **Connections.** A runtime starts with one connection, to the system
  domain, whose capabilities, label, sizes, node name and id are in its
  boot information. Every other connection arrives as a `connection_up`
  message from its domain pid on the system connection ([Messages
  between the domain service and a
  runtime](#messages-between-the-domain-service-and-a-runtime)). The
  domain's node runs `net_kernel` with `erx_dist` as its distribution
  carrier for every node name at the machine's host, OTP's interface for
  an alternative carrier; the network service's carrier serves the names
  of other machines in an exposed domain. In ERTS the **connection agent**
  is `erx_connections`, a process of the domain's `erx` application and the
  carrier's acceptor: it maps the two sides, records the label the system
  domain bound the domain's bell with, opens a port on the `erx_lane`
  linked-in driver for the connection, and hands the port to `net_kernel`
  as an accepted connection to the peer's node name, with the peer's
  domain id as creation and the peer's flags, and no handshake and no
  cookie, since the introduction names the peer
  ([design-runtime.md](design-runtime.md#connections-in-erts)). ERTS's
  node table, its distribution entries and its send path are stock's: one
  entry per peer node name, connected while the connection is up, so
  `monitor_node/2` and `net_kernel:monitor_nodes/1` report the peer up and
  down. Every connection is visible, the system domain's included, so
  `nodes()` lists every domain the domain is connected to. erXos's
  releases set `kernel`'s `connect_all` to `false`, since the machine's
  domains form no fully connected network, and `global` and `pg` stay
  within each domain, since registered names never cross one
  ([Frames](#frames)). The carrier sets up no connection of its own:
  `net_kernel:connect_node/1` and ERTS's automatic connection toward a
  node of the machine succeed only for a connection the system domain
  made, either before or at the carrier's request, which the system
  domain grants for a domain the requester may load code into
  ([design-root-session.md](design-root-session.md#connections-on-demand-the-carrier-asks)),
  and otherwise fail, so a pid of a node the runtime has no
  connection with behaves as a pid of a node that cannot be reached.
  `erlang:disconnect_node/1` ends a connection from the domain's side, as
  a malformed frame does. No tick supervises a connection: `erx_dist`
  reports no ticks, and `net_kernel`'s tick timer does not apply to its
  connections, since a silent peer is only silent and a domain starved of
  CPU must not be disconnected and so ended; a peer's end arrives as
  `connection_down` ([Introduction and connection
  down](#introduction-and-connection-down)).
* **Output.** `erts_dsig_send` encodes each signal into the entry's queue
  and strips trace tokens; as it encodes, it writes an export with `send`
  for every pid and active alias of the domain's own that the control term
  or the payload contains and the peer does not hold yet
  ([Exports](#exports)). The peer moves queued frames into the lane
  as room allows, each as one record, a long one in parts, and publishes
  each part by storing `wpos` with release order; after each store it
  executes a full fence, reads the peer's `wake` and rings the peer's bell
  if the store crossed it. When a frame does not fit, it stores `need`,
  fences, reads `rpos` once more and, if still short, leaves the frame at
  the head of the queue and goes on with other connections. A frame longer
  than `ERX_FRAME_MAX` is never written: the send fails with `system_limit`
  in the sender, since no lane carries it.
* **Busy.** A sender whose lane is full keeps the frames for it in the
  entry's queue in its own runtime, in its own memory. ERTS suspends a
  process that sends on an entry whose queue exceeds its busy limit, 1 MiB
  (`ERTS_DE_BUSY_LIMIT`, `beam/dist.h:215`), as it suspends senders to any
  busy distribution connection; `erlang:send/3` with `nosuspend` returns
  `nosuspend`, and with `notify` as well the sender is told when to try
  again; processes sending to other domains carry on. That is the whole
  of flow control ([Flow control](#flow-control)).
* **Input.** A lane has one consumer by construction: the lane port's
  input task, which the connection's bell schedules and ERTS runs on a
  normal scheduler under the port's lock
  ([design-runtime.md](design-runtime.md#connections-in-erts)); no
  executor drains a lane directly. The task runs `erx_funnel_step` up to
  its allowance and reschedules itself when it reached the allowance or
  the peer's `wpos` moved since its last read, unless the lane is paused
  at a queue quota; a paused lane's task is scheduled again by the
  decode or exit that ends its pause ([Flow
  control](#flow-control)). Each step is `erx_lane_take`, then
  `erx_funnel_check`, then `erts_net_message` on the connection's entry,
  which keeps order per connection, or the funnel's own answer, queued on
  that same entry so it keeps its place behind what the runtime sent
  before ([The funnel](#the-funnel)). An executor learns which connections rang from its group's ready list,
  each once, and schedules their ports' input tasks.
* **Origins.** The peer delivers every message from another domain, sent
  to a process's pid or to an alias of it, as `{erx_origin, D, Msg}`, with
  `D` the domain of the lane the message arrived on, so no sender chooses
  it. No process asks for the envelope and none can refuse it, and no
  signal is wrapped (edit 16 of
  [design-runtime.md](design-runtime.md#the-edits-outside-syserxos)). An
  alias gets no exception: a peer that holds a reply alias could
  otherwise send its owner any message bare, `{system, From, Req}`
  included, and the owner's loop would take it for its own domain's. A tuple a sender builds to look like the envelope arrives wrapped
  once more, as `{erx_origin, D, {erx_origin, D2, Msg}}`, so a process
  cannot be fooled by one; a message without an envelope comes from a
  process of the receiver's own domain, or from its own runtime when a
  signal makes one (`'DOWN'`, `'EXIT'`, a spawn reply). Only the owner of
  a protocol takes the envelope off, in its own receive and only for its
  own shapes:
  * `gen` takes a call's reply wrapped as well as bare, in `gen:call` and
    in `send_request`'s `wait_response`, `receive_response` and
    `check_response`; the reply comes to the call's own alias, which only
    the callee's domain was handed;
  * `erx_file_remote`, the preloaded client of the file protocol, takes
    a file server's reply at its request's alias
    ([design-files.md](design-files.md#erlang-clients-prim_file-and-erx_file_remote));
    a reply is taken at the alias whatever `D`, since the alias reached
    only the callee, and whoever answers at it answers for the callee;
  * `erts_internal:dist_spawn_init/1` takes a spawn's argument list, which
    ERTS passes to the new process as its first message, so no message of
    a sender's stands in front of it;
  * a `gen_server` or `gen_statem` started with `{erx_serve, any}` takes
    `{'$gen_call', {Pid, Tag}, Req}` as a call when `Pid`, and the alias in
    `Tag` when it holds one, are of `D` by `erx:owner/1`, since its reply
    goes to those names, and drops it otherwise; it takes `{'$gen_cast',
    Msg}` as a cast. A server started without the option, as every server
    is by default, serves its own domain only;
  * a command domain's run server takes `{erx_start, 1, Start, Relay}`
    when `D` is the domain of the session that asked for the command
    domain and `Relay`, to which its answers go, is of `D`, and takes
    `{erx_job, Action}` only at the alias it made for that run and
    handed to `Relay` alone, with `D` the same domain
    ([design-runtime.md](design-runtime.md#native-programs)).

  Everything else, `{system, From, Req}` among it, reaches its process as
  it arrived: in a `gen_server`'s `handle_info`, a `gen_statem`'s info
  event, the `handle_info` of a `gen_event`'s handlers, or a loop's
  catch-all, as an unknown message that carries its origin. `sys` takes
  nothing apart, so no process of another domain terminates, suspends,
  reads or replaces the state of a process through `sys`, whatever it
  holds on it (D18). erXos's own protocols take the envelope whole: a
  facet and a socket of the network service check `D` against their
  grantee; a file server's grant checks `D` against its client
  ([design-files.md](design-files.md#who-a-grant-is-for)); a socket process in the client's domain, the owner of the
  socket protocol on that side, checks `D` against the domain its socket
  was opened against and gives its owner `gen_tcp`'s and `gen_udp`'s
  stock messages, bare
  ([design-network-stack.md](design-network-stack.md#the-socket-process));
  the connection agent checks `D` against the system domain, the domain
  pid against its own domain.
* **What it holds for other domains.** A runtime also holds state because of
  another domain's processes: the links and monitors they hold with its
  processes, and the signals ERTS queues for them on behalf of no running
  process, link exits, `DOWN`s and unlink acknowledgements, which ERTS
  queues whatever the busy state (`beam/dist.c:3224-3228`). The runtime
  counts each link or monitor as 256 bytes and each queued signal as its
  bytes, and keeps the sum within `peer_held` (4 MiB) per connection and
  `peer_held_total` (64 MiB) in all. Past `peer_held`, it answers a new
  `MONITOR_P`, or a `LINK` that would create a link, from that domain at once
  with a `DOWN` or an exit of reason `system_limit`, and ends the connection
  when a signal does not fit. A `LINK` to a process that already holds a
  link with its sender creates nothing, takes no room and is never refused
  for the limit, so the limit never ends a link whose other half exists.
  Past `peer_held_total`, it ends the connection that holds the most. The
  bound counts what the other domain caused and the end never waits, so no
  domain, and no set of domains, can make a runtime hold more, and the
  domains that hold little are the last an end reaches.
* **The system domain's peer** decodes in ERTS's safe mode, distinguishes a
  safe-atom refusal from a semantically malformed encoding, turns an exit
  reason refused for an atom into `{erx_foreign_reason, Bin}`, where
  `Bin` is the reason's bytes, opaque and unchecked past the refusal
  ([Links, monitors and exits](#links-monitors-and-exits)), so exits are never lost, and sets no busy
  limit on its own senders that a domain could exploit: a message from the
  system domain to a domain whose lane from the system domain is full waits
  in the system domain's queue up to `system_queue` (16 KiB by default)
  for that connection, and past it the system domain's peer drops the
  message and counts it on the receiver rather than suspend a system
  process. Any other signal that does not fit, a link exit, a `DOWN` or an
  exit among them, ends the connection instead, since none may vanish, and
  so stops the domain ([The funnel](#the-funnel)). A connection-control
  record never enters that queue and never waits for room: it goes into
  its slot of the domain's control table ([Connections](#connections)). A
  domain that never drains what the system domain sends it loses the
  system domain's messages, and holds no more of the system domain than
  `system_queue`. No system process holds a socket: the system domain
  holds no `net` grant ([design-system.md](design-system.md#the-manifest),
  property 15), so no stream of a socket ever waits in that queue.

### Flow control

Flow control is the ring. A frame is written only into room the lane has,
room returns as the receiver copies the frame out, and a sender with no room
waits in its own runtime, in its own memory, for its own lane alone. There
is no credit, no allowance and no exemption; the lane the receiver sized is
the whole of what a sender can place in it, and nothing in a lane is set
aside: connection-control records from the system domain travel outside
every ring, in each domain's control table ([Connections](#connections)).

What a sender's full lane does, from the sender's side, is ERTS's busy rule:
processes that send to that domain are suspended once the entry's queue is
long, or refused if they sent with `nosuspend`, and then told when to try
again if they asked (below); processes sending to other domains carry on.
What it does from the receiver's side is nothing: a receiver that stops
reading a lane holds back only the senders writing to it.

**Senders that are refused, and told.** A process that must never
suspend sends to another domain with `erlang:send/3` and the options
`[nosuspend, notify]`. While the domain's queue is busy the send queues
nothing and returns `nosuspend`, as stock ERTS refuses a `nosuspend`
send (`beam/dist.c:3417-3419`); with `notify`, the runtime also enlists
the process on the connection and sends it `{erx_lane_ready, Node}`,
once, when the queue stops being busy, at the moment it would resume a
suspended sender, or when the connection ends (edit 67 of
[design-runtime.md](design-runtime.md#connections-in-erts)). The sender
keeps what was refused where it already keeps what it has not sent, and
tries again at the notification. Nothing therefore waits for the lane
but in the queue the busy limit bounds, and a process that never
suspends adds to that queue no more than any other sender.

* **What bounds the queue.** The busy limit, plus one frame for each
  process caught between the busy check and its enqueue. The check reads
  the busy flag without the queue's lock, and the enqueue takes the lock
  later and queues a `nosuspend` send's frame whole, whatever the queue
  then holds (`beam/dist.c:3418`, `:3765-3771`, `:3786`); a send can
  yield between the two while it encodes, so the bound counts processes,
  not schedulers. The receiver holds nothing more, since the lane it
  sized is the whole of what a sender can place in it.
* **Order.** A refused send makes no frame, so it leaves no gap in what
  the process sent before it; what the process sends after a refusal is
  its own to order, and every frame that is sent keeps its place in the
  one queue for the lane (D9).
* **A notification is a hint.** It says only that the queue stopped
  being busy; the next send may be refused again, which enlists the
  process again. Only a process of the receiver's own domain can send it
  bare, so a false one costs one refused attempt and nothing else.
* **Links and monitors.** `link/1`, `monitor/2` and `demonitor/1` towards
  a busy domain queue their signal and then suspend the caller as a
  plain send does, and take no `nosuspend` (`beam/bif.c:334`, `:909`,
  `:607`; `beam/dist.c:3824-3842`). A process that must never suspend
  makes none towards another domain: the other domain links to it, with
  the `link` right it exported for the purpose ([Exports](#exports)), as
  the network stack's socket process does
  ([design-network-stack.md](design-network-stack.md#the-socket-process)).
  An exiting process sends its exit signals to other domains only after
  its local links and monitors have fired, so an exit held at a busy
  queue holds no local waiter.
* **The system domain.** It suspends no sender, so no option or flag
  changes anything there: a message past `system_queue` is dropped and
  counted whatever its sender's options and flags, the frames of
  `async_dist` senders count toward the queue that `system_queue`
  measures, and any other signal ends the connection (edit 10 of
  [design-runtime.md](design-runtime.md#the-edits-outside-syserxos)).
  No system process needs a send that is refused and told: the system
  domain holds no `net` grant
  ([design-system.md](design-system.md#the-manifest), property 15), so
  it holds no socket and has no stream to keep whole across a full
  queue.
* **`async_dist`.** Stock OTP's process flag keeps its stock meaning: a
  flagged process is never suspended, its `nosuspend` sends are never
  refused, and its frames go onto the queue past the busy limit,
  counting toward the queue's total but not toward the limit, in its own
  domain's memory and bounded by nothing but its budget. A runtime's
  default for new processes is the emulator flag `+pad`, which a
  domain's specification may set, so a process that relies on being
  refused clears the flag when it is spawned: the socket process is
  spawned with `{async_dist, false}`
  ([design-network-stack.md](design-network-stack.md#the-socket-process)).

**The queue quota** bounds what the funnel moves into one process. The
funnel keeps, for each process of its runtime, the bytes of the frames it
has queued on that process and the process has not yet decoded; the count
falls as the process's receive takes or examines them, which decodes them,
and when the process exits. When an authorised frame's target has reached
its quota, the funnel leaves that frame in the lane and takes nothing more
from it until the count falls below the quota (step 6 of [The
funnel](#the-funnel)): the lane fills and holds its sender back in the
sender's own runtime by the busy rule above, and nothing is held past the
quota but the one frame that crossed it. The decode or exit that brings
the count below the quota schedules the paused lane's drain again, so a
paused lane costs no polling. In the system domain every process has a
quota: the one its facet's grant names, or the manifest's `system_queue`
([Facets](#facets)). Elsewhere a process has the quota its runtime's
`-erx queue_quota` sets, none by default
([design-runtime.md](design-runtime.md#configuration)), and a target
without one queues, as in stock OTP, until its own `max_heap_size`, with
off-heap binaries counted, ends it, and the domain's budget bounds the
rest. Queued frames count toward `max_heap_size` too, which is what the
process sees. A paused lane holds back every frame behind the one it
holds, whatever process it is for; only that lane's sender waits, as when
a receiver stops reading a lane.

**No process waits at its quota.** Before a process waits in `receive`
while its count is at its quota, its runtime decodes every frame queued
on it. They are its own messages, and from then on they count toward its
`max_heap_size` alone, so the count falls and the paused lane drains on.
So a process never waits behind a pause its own backlog made, a call
whose `receive` skips the messages older than its reference, as
`gen_server:call` does, included: its reply cannot be stuck behind
frames it skipped.

So each frame meets one of six defined outcomes, and none waits anywhere
but in its sender or its lane:

* **delivered**: copied out of the lane into its target's queue, in order,
  where it stays encoded until taken; an exit signal whose reason is over
  a limit is delivered with the reason substituted, and an authorised
  spawn request starts its child ([The funnel](#the-funnel), step 7);
* **answered as for a dead process**: a link, a monitor or a spawn request
  that the receiver does not authorise, or whose target is dead, is
  answered by the receiving runtime on the reverse lane, behind everything
  it sent before, and a spawn request over a limit is answered with
  `system_limit`; a spawn request toward the system domain is answered
  instead by the sender's own runtime, which writes none ([Frames](#frames));
* **waits in its sender's queue**, in the sender's own memory, until the
  lane has room, its process suspended as ERTS suspends a sender to a busy
  distribution connection (a send with `nosuspend` to a busy queue makes
  no frame, returns `nosuspend` and, with `notify`, is told when to try
  again); or in the lane, while the
  process it is for, or the process of a frame ahead of it, is at its
  queue quota; a connection-control record from the system domain is in
  no sender's queue and no lane, and waits in its control slot only while
  the connection agent is at its queue quota
  ([Connections](#connections));
* **dropped and counted**, as ERTS drops a distribution message whose term
  does not decode: at the receiver, a frame over its `max_frame`, a message past
  its `max_message_heap` or the target's request limit, a message to the
  system domain with an atom it lacks, a spawn reply that matches no
  pending spawn, and a message, a link exit or an `exit/2` that the
  sender holds no right for or whose target is dead; at the system domain as a sender, a message past
  `system_queue`;
* **refused at its sender**: a frame longer than `ERX_FRAME_MAX`, which no
  lane carries, is never written, and the send fails with `system_limit`;
* **lost with its connection**, with `noconnection` at both ends: a
  malformed frame, a signal past `peer_held`, a signal of the system
  domain's other than a message past `system_queue`,
  `erlang:disconnect_node/1`, or a domain's end take the connection down,
  and what the lane still held of the dead side is discarded, except what
  a dead domain published,
  which its peer drains first (D17).

**What a domain can make the system domain hold.** The system domain is
the one receiver every domain reaches, so what one domain can make it hold
is a sum fixed when the domain is admitted, with these terms per domain:

| Term | Bound |
| --- | --- |
| its mappings of the domain's system connection and the capability slots that name its objects, whose pages are charged to the domain's child for that connection | the mappings and capability slots alone, and the writer's copy of each control slot's `seq`, 8 bytes per slot: the lane it reads, `system_lane` bytes with its ring header and reader page, and the control table it writes are the domain's to pay for ([Connections](#connections)) |
| the one record it is reading from that lane, in a private buffer that grows as the record's bytes arrive and is never allocated whole on the header's word, and the funnel's scratch for judging it ([The funnel](#the-funnel)) | the system domain's `max_frame`, which is the largest `max_request` a grant may name ([Principals, sessions and quotas](#principals-sessions-and-quotas)), and of scratch the larger of 65 KiB and twice the record with `funnel_depth` stack frames |
| its queue to the domain while the domain's lane from it is full | `system_queue`: past it a message is dropped and counted, and any other signal ends the connection instead |
| what it holds because of the domain's processes: their links and monitors with system processes, and the signals queued for them | its own `peer_held` |
| each facet granted to the domain, with the requests queued on it and the processes it starts for the domain | that facet's queue quota for the requests queued on it undecoded, plus the one frame that crossed it, and its `max_heap_size` for what it decodes and keeps; and for the processes a facet starts to act for the domain, the grant's limit on them times the `max_heap_size` each runs with, which counts the frames queued on it ([Facets](#facets), "Processes a facet starts"), as an `inspect` facet's query workers ([design-live.md](design-live.md#the-inspect-service)) |
| its frames queued undecoded on system processes that are not its facets, such as the domain service | each such process's quota, `system_queue`, plus one frame; every domain that reaches such a process shares that quota, so the system domain reserves it once per process, in its baseline, and not per domain |

The domain service reserves that sum in the system domain's own budget
when it admits a domain, and admits it only when the budget holds the sum
for every admitted domain, the new one included
([design-system.md](design-system.md#resource-policy)), so no admitted
domain, and no set of them, can make the system domain hold more than it
reserved. No kernel object of a domain's is charged to the system domain's
budget: the terms are the system domain's runtime's own memory.
Connection-control records add no term: each goes into its slot of the
domain's control table, which the domain pays for, through a call that
queues nothing.

Nothing reorders what Erlang orders: links, monitors, exits and `DOWN`s are
frames of their lane, in send order (D9). The guarantee is the one
distribution gives: a frame arrives or fails at a defined point, and no
unrelated traffic stops its lane. It proves nothing about deadlocks between
applications: a server that leaves a peer's casts untaken while it waits for
that peer's answer to its own call stalls only if the peer's lane to it is
full of those casts, since the server's runtime drains the lane into the
server's queue whatever the server takes; a peer that fills a lane while it
answers has made the choice stock Erlang lets it make.

### Introduction and connection down

**Making a connection.** The system domain introduces two domains in four
cases, and every connection exists because of one of them; this is the
one list of when connections are made:

| Case | Who asks | What the domain service checks |
| --- | --- | --- |
| a domain's creation | `erx_domain:create/1` from a process of domain A | A's principal and quotas ([Domain lifecycle](#domain-lifecycle)); the new domain B gets a connection to the system domain and a connection to A, its creator |
| a configured domain's introduction in the system manifest | the domain service at boot, as it creates the configured domains in the manifest's boot order ([design-system.md](design-system.md#the-manifest)) | nothing at run time: the manifest's build check proved the introduction, and the domain service makes it once both domains exist |
| a spawn right or a facet of one domain granted to another | the domain service's own policy: a session's facet granted to a domain it starts, a facet of a service in domain S granted to G where the facet runs in S ([Facets](#facets)), and a domain's carrier asking, from `erx_dist:setup/5`, for a domain it may load code into ([design-root-session.md](design-root-session.md#connections-on-demand-the-carrier-asks)) | the grant's record, or for a carrier's request `erx_domain_core:spawn_granted/3`; the connection joins the two domains |
| an explicit introduction | `erx_domain:introduce(D1, D2)`, or `introduce(D)` for the caller's own domain and `D` | the caller's domain holds `introduce` on each domain pid named, which `erx:exports/1` on each answers from the domain service's own export table ([Domains](#domains)) |

A facet in the system domain needs no new connection: its grantee reaches it
on the system connection, and the facet reaches its service on the system
domain's connection with the service's domain. A connection that already
joins the two domains is reused; a domain at its `connections` limit refuses
the introduction with `system_limit`, and so does a domain whose outer
budget cannot fund its child for the connection.

The domain library builds a connection as one plan validated whole before
anything is applied
([design-system.md](design-system.md#the-domain-library)): it carves the
connection's children, creates its objects from them and binds its bells
with labels below `ERX_LABEL_SPLIT`, as [Connections](#connections)
says, and gives each party its capabilities, without `DESTROY`; and only
then the domain service records the
connection and tells each party `connection_up`, through the party's
domain pid, naming the peer's id and node name, the slots, the label,
the two sizes and the pixel area if any, in the order of **The control table**
([Connections](#connections)) for that party and peer name, in the slot
the domain service gives the connection. It tells a domain nothing before the domain's init has
reported ready, since only that report gives the domain pid the agent's
pid, so a connection made with the domain, its creator's included, waits
in the domain service's record until then; a domain's system connection
needs no record on the
domain's side, which opens it from its boot information, and on the
system domain's side the domain service has its own agent open it before
the domain's first thread runs. Each runtime's connection agent maps,
opens its port and answers `connection_mapped`, and the connection is up
when both have answered; frames written before the peer has mapped simply
wait in the lane. A failure anywhere in the plan undoes what was built,
so no half connection exists.

**Connection down.** A connection goes down for one of three reasons, and
all three end the same way:

* **a runtime ends it**: it found a malformed frame or position ([The
  funnel](#the-funnel)), a signal past `peer_held`, or its policy called
  `erlang:disconnect_node/1`;
* **the system domain ends it**: a domain's end ([Domain
  lifecycle](#domain-lifecycle)), or a policy decision;
* **a peer stops cooperating**: the other cases cover it, since nothing a
  peer does or omits needs an answer. A peer that never drains stalls its
  senders and no one else; a peer that never writes is silent.

The sequence, with D17 and the one-writer rule as its only ordering
constraints:

1. **The runtime that ends it** marks the connection down, stops reading its
   lane and writing the other, takes the distribution entry down as stock
   ERTS takes down a lost connection, which fires every link and monitor
   it holds with the peer's processes with `noconnection`, fails its
   pending spawns there, discards the entry's output queue and reports
   `nodedown`, ends every export toward the peer, unmaps both sides,
   closes its three capabilities to the connection's objects, and its
   pixel area's, if it has one, once nothing maps the area, and tells
   its domain pid `connection_lost` with the reason. The system
   connection is the exception: a runtime that finds it malformed halts
   its own domain, and the domain service learns of the end through the
   fault gate. Messages the funnel already queued on its processes stay,
   as ERTS keeps what a connection delivered before it went down.
2. **The domain service**, on `connection_lost` from either party or on a
   domain's end, marks the connection closing and tells the other party
   `connection_down` through that party's domain pid, with `{domain_down,
   D, Info}` as the reason when the peer ended and `noconnection`
   otherwise. It sends it once the party has answered the connection's
   `connection_up`, so the
   party has at most one control record about that peer name outstanding,
   which the connection's slot of the party's control table holds
   ([Connections](#connections)); the record waits for no room and behind
   no other frame. When the other party is the system domain,
   at a domain's end, the domain service asks its own agent instead.
3. **The other party**, on `connection_down`, first has the port finish:
   it takes every whole record before the `wpos` it reads then, through
   the funnel as always, waiting on nothing the peer would have to do; a
   dead peer's position is final, and a live peer's frames after that
   position are lost with the connection
   ([design-runtime.md](design-runtime.md#connections-in-erts)). Then it
   ends the port with the reason it was given, and the entry goes down as
   in step 1, except that a reason `{domain_down, D, Info}` naming the peer
   fires its links, monitors and pending spawns with that reason in place
   of `noconnection` (edit 56 of
   [design-runtime.md](design-runtime.md#the-edits-outside-syserxos)); it
   answers `connection_unmapped`.
4. **The domain service deletes the four objects** once each party has
   unmapped them or ended, and never on a timer while a party lives, by
   destroying the connection's children; the memory returns to the outer
   budgets they were carved from. Then it removes the connection from both
   domains' records. A party that answered `connection_unmapped` while it
   still maps an object faults on its next access, in its own domain and
   nowhere else.

A dead domain never answers step 3; its lanes are deleted after its
surviving peers have drained and unmapped them. The side the dead domain
read is charged to its child for that connection, which the system domain
destroys only once the survivor has let go, and the dead domain's outer
budget outlives every child
([design-system.md](design-system.md#ending-a-domain)), so a side never
vanishes under the survivor that writes it. A survivor that never answers
keeps the connection's objects as they were charged, and with them that
one child of the dead domain's outer budget and the outer budget itself,
as the dead domain's remains, but no other connection's child, nor the
dead domain's record, name, place in its principal's quota or restart;
the connection counts against the survivor's own `connections` until it unmaps
or ends, so what a survivor that never lets go can keep of another's
memory is bounded by its own quota, and the inspector shows each such
connection as closing, with the party that holds it. A frame a domain
writes for a peer after the peer has ended waits in the lane until the
writer learns of the end, and is lost with the connection, as a message to
a dead node is. No frame is re-sent or acknowledged, and no epoch
distinguishes one life of a connection from another: a connection that
goes down is gone, and two domains introduced again get a connection of
fresh objects, which start empty.

### Links, monitors and exits

Each runtime keeps its own processes' links and monitors with remote
processes, as ERTS keeps them for any distribution connection. Nobody else
keeps any.

* **A process exits.** Its runtime's exit path removes the process's
  exports, then sends `PAYLOAD_EXIT` to each linked remote process and
  `PAYLOAD_MONITOR_P_EXIT` to each remote monitor, on the same lanes and
  after every frame the process sent earlier, so its last messages arrive
  before its exit signal. These need no right, so a full export table never
  leaves a link or monitor unanswered ([Frames](#frames)).
* **Nobody else can report it.** The sender rule admits a link exit or a
  `DOWN` only from the lane's own domain's processes, and the receiving
  runtime ignores a link exit for a link it does not hold and a `DOWN` for a
  monitor it does not hold, as ERTS already does. A runtime can therefore
  lie only about the deaths of its own processes, which it can cause anyway
  (D6).
* **Exit reasons have bounded failure outcomes.** An exit signal whose
  reason is longer than the receiver's `max_frame`, or decodes past its
  `max_message_heap`, is delivered with the reason `{erx_reason_too_large,
  Bytes}`, where `Bytes` is the payload's length; the funnel reads the
  control term, which names the relation, and skips the reason's bytes. An
  exit reason the system domain cannot decode without creating an atom is
  delivered there as `{erx_foreign_reason, Bin}`, whatever else is wrong
  with it, since the refusal ends the decode before ERTS judges a map's
  keys ([The funnel](#the-funnel), the semantic stage). `Bin` is the
  reason's bytes and is opaque: they passed the funnel's structural pass
  and nothing past the refused atom, so system code that looks inside
  decodes them only with `binary_to_term(Bin, [safe])` and handles its
  `badarg`. A reason that fails the
  grammar or the semantic stage, and names no atom the receiver lacks
  before the fault, is malformed input and ends the connection,
  so the relation ends with `noconnection`; no unaccepted reason becomes an
  application term, and no relation's terminal signal is silently lost.
* **A domain dies.** The system domain learns of the end through the fault
  gate ([Domain lifecycle](#domain-lifecycle)) and takes each of the
  domain's connections down with `{domain_down, D, Info}` as the reason.
  Each peer drains the dead domain's lane to its final position, so every
  frame the domain published arrives, and then fires every link and monitor
  it holds with a process of that domain with `{domain_down, D, Info}`,
  fails its pending spawn requests there, and unmaps (D17). A frame for the
  dead domain written before its peer learnt of the end is lost with the
  connection.

`Info` is `{halt, Status}`, `crash`, `{fault, Kind}` or `stopped`, its
`Status` and `Kind` each a 64-bit integer, so a `connection_down` is
bounded and shorter than the longest `connection_up`, which alone fixes
`ERX_LANE_CTL_SLOT`. The
domain pid exits with the same `{domain_down, D, Info}`; the detail behind
it, such as a crash slogan, a fault record or the reason a policy stopped
the domain, is in the domain's crash area
([design-system.md](design-system.md#ending-a-domain)).

The exit reaches a linked process behind every message the dead domain's
process sent it, as ERTS orders signals from one sender, but an exit with
a reason other than `normal` kills a linked process that does not trap
exits at once, with those messages still unread in its queue. So a
process that must act on what a domain sent last, the console facet with
the domain's last log records and console output among them, traps exits
or monitors the domain's processes instead of linking without trapping;
then the exit or `DOWN` arrives as a message behind the tail and is taken
after it. Every facet monitors the processes its grant ends with, as the
`erx_facet` behaviour does ([Facets](#facets)), so a facet gets the
domain's tail whole before its `DOWN`.

### Killing a process

`exit(Pid, kill)` from another domain needs the exit right and reaches the
target's runtime as `PAYLOAD_EXIT2` with reason `kill`. ERTS kills the
process at once, unless it is running a NIF, in which case it dies when the
NIF returns. Nothing watches a kill from outside the runtime: a runtime that
does not comply is either broken or hostile, and a runtime that lied about a
kill, clearing the process while its work went on, could equally carry on
that work under another pid, so no mechanism outside the runtime could tell
the difference. The enforcement that depends on nothing the domain says is
stopping the domain, which the kernel does whatever the runtime does (D7),
through the exit right on the domain pid. A caller that needs a process gone
for certain holds that right, or holds nothing worth waiting for.

### Spawning

**Within a domain**, a spawn is ERTS's own and involves no one else: the
domain's pid space is its own.

**Into another domain**, a spawn is ERTS's distributed spawn toward the
domain's node: `spawn_opt(Node, M, F, A, Opts)`, `spawn_request/5`, and
`erpc` and `rpc`, which run each call as a process they spawn there:

1. The caller's runtime starts ERTS's spawn request on its entry for the
   target node, whose controller is their connection; with no connection,
   the request fails as toward a node that cannot be reached, with
   `noconnection`, and so does a request toward the system domain's node.
   The peer
   encodes OTP's `SPAWN_REQUEST`, and encoding the parent, a pid of the
   caller's domain, exports it toward the target with `send`, as handing
   out any name does, so the child can message and monitor its parent,
   and nothing more. The request's `GroupLeader` slot carries the parent
   again, never the caller's group leader, so that leader is never handed
   out ([Frames](#frames), the sender rule).
2. The target's funnel checks that its export table gives the caller's
   domain `spawn` on the domain's name. A domain's runtime exports that
   right to the system domain at its start, before it reads its first
   frame ([Domain lifecycle](#domain-lifecycle)), and to each peer whose
   `erx_connection_up` carries the spawn grant, which the domain service
   gives exactly as `erx_domain_core:spawn_granted/3` answers: to the
   domain's creator, and to a peer whose code facet may load code into
   the domain
   ([design-root-session.md](design-root-session.md#spawn-follows-load-authority)).
   `setnode/3` writes that hold from the lane port's open as it connects
   the peer's entry, so it is in place before the funnel reads the peer's
   first frame, and the agent sets it again from each
   `erx_spawn_grant`, so it follows the peer's grants for the
   connection's life. A domain's own code gives it to anyone else by
   `erx:export({domain, Id}, [spawn], Peer)`; the system domain gives it
   to no domain, and a spawn toward it fails in step 1, in the caller's
   runtime ([Frames](#frames), The system domain serves no spawn). Without it, the funnel answers
   `SPAWN_REPLY` with `noconnection`, what a spawn into a domain that has
   died gets, and starts nothing.
3. The target runtime spawns the child with ERTS's spawn-serving code, which
   sets up the child's half of the link or monitor before the child runs;
   before the child runs it also writes the child's export toward the
   caller's domain with every right ([Exports](#exports)). The child's
   group leader is the target domain's own `init`, whatever the request
   names, so its io goes to its own domain's `user` (edit 84 of
   [design-runtime.md](design-runtime.md#the-edits-outside-syserxos)) and
   never to a process of the caller's: a group leader serves io by
   applying code its client names, which across domains would run one
   domain's chosen code in another (edit 83 of design-runtime.md). It
   answers `SPAWN_REPLY`
   to the parent on the same lane.
4. The parent's runtime matches the reply to the pending spawn, as ERTS
   does, and completes the request, creating its own half of the link or
   monitor.

Spawn and link are therefore atomic as ERTS promises across nodes. If the
target domain dies first, its end fails the request with `{domain_down, D,
Info}`; if the connection goes down for any other reason, with
`noconnection` (`beam/erl_proc_sig_queue.c:4864-4870`). A request the target
leaves unanswered waits as it would at a connected node that does not
answer; `spawn_request/5` with a monitor and `receive ... after`, or
`spawn_request_abandon/1`, are the caller's timeout, as in stock OTP. A
target whose export table cannot take the child's entry answers
`system_limit` and starts no child, so no child is ever linked to or
monitored by a name that reaches no process. A pid among the arguments
remains unchanged data to the child's domain, since it is a pid of the
caller's domain, which exported it by encoding it, or of a third domain,
which did not; a child that needs authority on a third domain's process gets
it only from that process's own domain.

### Domain lifecycle

**Create.** `erx_domain:create(Spec)` asks the domain service in the system
domain, which checks the caller's principal and quotas and the spec's
name ([Domain ids, pids and references](#domain-ids-pids-and-references)),
and has the domain library build the domain as one plan: its budget,
space and group, its crash area, its runtime image and release mapped
from the boot image, its connection to the system domain, and its
connection to the caller's domain
([design-system.md](design-system.md#creating-a-domain)). The boot
information names the domain's node name and id, the system domain's
node name, id and connection, the domain's domain pid, which the domain
service created before the plan and ends if the plan fails, and the
creator's domain as `spawner`. The domain service then has its own agent
open the system domain's side of the system connection and hands the
port the agent opened to the domain pid, and the domain
pid exports itself to the new domain with `send` and to the caller's
domain with `send`, `link` and `exit`. Only then does the library start
the domain's first thread.

The runtime boots, starts its node under its name and id, and spawns the
domain's init process, and before it reads its first frame it exports
init with `send` and the domain's name with `spawn` to the system domain
and to its spawner, both named in its boot information, so no frame
either sends from the start is dropped as one to a name never exported. Init then runs the domain's boot
script: a small release with the base every domain boots
(`ReleaseFiles::DOMAIN_BASE`) at the least, with `erx`'s `erx_connections` as the connection agent and
`erx_inspect_agent` as the inspection agent
([design-live.md](design-live.md#the-runtime-agent)); its code server
loads modules as [Atoms, code, ETS and names](#atoms-code-ets-and-names)
says, and its `user` and logger proxy are those of
[design-runtime.md](design-runtime.md#the-console-and-standard-io) and
[design-live.md](design-live.md#the-console).
While `kernel` starts, the domain's code server checks the domain's
limits against the `code` protocol's floors and names itself to the
domain pid; in a domain of a supervised specification, which its boot
information's `supervised` flag marks, it then loads the domain's start
load, its published overlay, before any other application starts
([design-live.md](design-live.md#the-code-server)).
Init reports ready to the domain pid, naming the agents and the mints its
services provide, in `{erx_ready, #{connections => Agent, inspect =>
InspectAgent, provides => Provides}}`, which leaves `inspect` out when no
agent is registered and which other agents join as they come to exist;
the message exports them to the system domain. The domain pid keeps the
connection agent's pid, and the domain service the inspection agent's,
each only when the reporting incarnation owns it, node and creation both,
by the check a provider's mint passes
([design-system.md](design-system.md#facets-a-configured-domain-serves)),
and from then on the domain service sends the domain, through the domain
pid, the connection-control records its connections need, the
`connection_up` of its creator's connection first.
The domain service answers init with the facets the spec's `facets`
names, minted for this domain, which that message exports to it, and
`erx:cap(Name)` returns them: the domain pid sends the answer to the
connection agent, which hands it to init, and init waits for it before
`-eval`, `-s` and `-run`, so the domain holds its facets before any of them runs; the
applications of its boot script, which start before the report, hold none yet. The spec's `env` is
the domain's environment, which `os:getenv/1` reads. `create/1` returns
`{ok, Domain}` when init has reported ready, or `{error, Reason}` if the
runtime fails or the spec's boot timeout passes first; in every error case
nothing of the domain remains.

**Stop.** A holder of the exit right on the domain pid stops the domain with
`erx_domain:stop(Domain, Reason)`, which is `exit(DomainPid, Reason)`: the
domain pid traps exits and asks the domain service to stop the domain. A
`kill`, which no process can trap, ends the domain pid at once with reason
`killed`, and the domain service, which links to every domain pid and traps
exits, takes the death of a domain pid whose domain still runs as a stop; so
`stop(Domain, kill)`, a supervisor's brutal kill of a domain pid and a fault
in one all stop the domain ([Domains](#domains)). A domain also ends when
its runtime halts or crashes, when a thread faults and the domain's policy
ends it, and when its connection to the system domain ends. A runtime
whose funnel finds a malformed frame on that connection halts its own
domain, an end like any other that reaches the system domain's fault
gate; the system domain takes any other end of the connection as a stop
([The funnel](#the-funnel)).

**Death.** Every domain's space names the system domain's fault gate at
its creation, so the domain library learns of every end from that gate
([design-kernel.md](design-kernel.md#creating-spaces)); the domain's
sub-spaces stop with it, since their spaces lie below its space. The
domain service classifies the end as `{halt, Status}`, `crash` (the crash
status), `{fault, Kind}` or `stopped`, and then, in this order: takes each
of the domain's connections down, which delivers the end to each peer
behind what the domain published ([Introduction and connection
down](#introduction-and-connection-down)); ends the domain pid with
`{domain_down, D, Detail}`; records the death (the last 16 per principal,
with fault records and crash dumps); and destroys the domain: its own
budget at once, with every object charged to it, each child of its outer
budget once both parties of that connection have let go, and the outer
budget once no child remains and the crash record is read
([design-system.md](design-system.md#ending-a-domain)). The lanes the dead
domain read are deleted after its peers have drained and unmapped them, so
nothing of the dead domain lingers but what a peer that never unmaps
keeps, within that peer's own `connections`. The domain's node name stays
bound to its principal, and a later domain of that name is a new run of
the node, with a new creation.

### Sub-spaces and programs

A domain that holds `SPACES` may build **sub-spaces**, address spaces of its
own that it fills and runs
([design-system.md](design-system.md#sub-spaces)). The protocols of this
document never see them:

* **No identity.** A sub-space has no domain id, no pids, no node identity,
  no export table, no facet and no connection. It reaches nothing but the
  memory its creator mapped into it and the channel its creator gave it, a
  ring pair of the same layout as a connection's lanes
  ([design-programs.md](design-programs.md#the-channel)). Everything a
  sub-space asks of the world is a message on its channel to a process of
  its creator, which acts with the creator's authority after checking its
  own records for that sub-space.
* **Paid for by its domain.** Its memory, threads and objects are charged to
  budgets the domain holds, and its threads run in groups the domain holds,
  within the domain's grants.
* **Ended with its domain.** Its parent is its creator's space or one of
  that space's sub-spaces, so it stops when the domain stops. Its faults go
  to a gate its creator serves, so a fault in it ends only what the creator
  decides, and the system domain sees none of its records.
* **Seen inside its domain.** The inspector shows sub-spaces nested under
  their domain's path, and the domain's accounting includes them
  ([Accounting](#accounting)).

A **program** is a sub-space of its session's domain and a port of the
session's runtime: owned by a process, linked, closed with its owner, spoken
to by messages, reporting `{exit_status, N}`. Its handler, an Erlang process
of the session, is its process table, namespace, file server and signal
source ([design-programs.md](design-programs.md#the-handler)). A program
holds exactly what its starter handed it, which is confinement by
construction: it cannot message any domain, because it has no lane to one,
and it cannot be a confused deputy for a file server, because it never holds
a grant's pid. Programs appear in the inspector under their session as
ports, never as domains.

An Erlang command that a program or a shell starts narrowed, or within
another principal's authority, needs a runtime of its own, so `within` and a
narrowed command start a **command domain**: an ordinary domain created
through `erx_domain:create/1` by the session, with the facets the starter
names, attenuated for it, and ended with the command
([design-shell.md](design-shell.md#invariants)). For a program's command
domain the system domain monitors the program's handler, since a port
cannot cross a domain boundary and the handler owns the program's port and
exits when it closes, and it ends the command domain when the handler
exits. It is the one way a program's tree ever contains a domain.

### Authority

Authority over another domain's process is a right in that domain's export
table, and it moves in exactly the ways [Exports](#exports) lists: the
owning runtime hands a name out by encoding it, writes a child's export at a
spawn, or exports a name explicitly. Three consequences hold by
construction, and they are the whole of the authority model (D4):

* **Only the owner grants.** The rights a peer holds on a name are those
  the owner's runtime wrote: `send` for a name it handed out, every right
  on a child the peer spawned, or exactly what an explicit export set. No
  operation on the wire adds a right; a peer that passes a name on gives
  the third party nothing, since the third party's frames arrive on a lane
  the owner never exported the name toward. So no flow in the system grants
  a name its granter does not own: delegation of a process is the owner
  handing its name out, and delegation of a service is a facet.
* **A pid export lasts as long as its process.** It cannot be revoked,
  because revoking it would make a live pid behave dead to some and alive to
  others. The revocable name is an alias, which its owner deactivates under
  OTP's rules, and the revocable service is a facet, which exits.
* **A missing right is a dead process.** The target's own runtime answers an
  operation it does not authorise exactly as it answers one on a process
  that does not exist, behind everything it sent before, so a domain can
  neither probe for processes it was never given nor tell a refusal from a
  death.

**What a creator holds.** `erx_domain:create/1` gives the caller's domain
`send`, `link`, `exit` and `introduce` on the domain pid, exported
explicitly by the domain service; `spawn` on the domain's name and `send`
on its init, exported by the new domain's runtime to its spawner and to
the system domain before it reads its first frame; and `send` on the
facets the spec names, exported by the frame that delivers them. A domain
that holds `introduce` on two domain pids may introduce their domains to
each other ([Introduction and connection
down](#introduction-and-connection-down)); holding a domain pid with
`send` alone, as anyone it was handed to does, introduces nothing. Nothing
else is ambient: the system domain holds no right on a domain's processes
beyond what that domain's runtime exports to it, and its power over a
domain is the kernel's, to stop it, and the domain service's, to take its
connections down.

**Services and facets.** A service is reached through a facet, a process
bound to one grantee, and the facet is the one admission boundary: it checks
who asks by the lane, never by what a request says, and admits only the
operations and arguments the grant allows, and only within the grantee's
share of measured reductions per period ([Facets](#facets)). A privileged
service helper, one that acts on a process, a file, a device or a domain
with the service's authority, takes a **handle**, a runtime-owned object
that cannot be serialised, bound to the facet's grant, the target and the
right. The facet mints a handle only from its own scope: an inspect facet
whose grant covers all processes may authorise inspection of a pid a request
names, because the scope supplies the authority, not the pid. A facet whose
scope does not cover the target mints nothing, and a callback that records a
pid as data acquires no handle for it. The build generates the admission
functions and the privileged helpers from one operation schema per service,
which states each operation's source of authority, its input bounds and its
result bound; a build check rejects any other caller of an
authority-consuming effect, with a seeded violation as its fixture, so a
service callback cannot act on a bare request name even by mistake.
Narrowing a handle is an intersection; a service cannot recover a right by
looking up a request's pid anywhere.

Each service's operation schema is an included `abi/services/<name>.txt`
fragment. It generates client stubs in C and Erlang, Ruby stubs for the
host-exposed operations, server behaviour declarations and dispatch,
request/reply validators and scoped-handle helpers. The generated serving
path is the facet's admission path below; it calls handwritten scope and
resource policy before invoking a handler. Clients grant no authority and
a timeout never implies an automatic retry. Generated replies are held
to the request's variant and declared bounds. Reference tables and fuzz
scaffolding come from the same declarations, with independent hostile
fixtures checking origin, scope and reply mismatches
([design-generation.md](design-generation.md#service-interfaces)).

### Facets

A facet is a process that stands for one grant of one service to one grantee
domain. The grantee is introduced to the facet and never to the service. The
facet admits only the operations and arguments the grant allows, within the
grant's limits, and forwards them. Most facets are processes of the system
domain, in front of its services and of services in other domains; a session
serves facets of its own from its own domain. Every facet, wherever it runs,
is an instance of the one `erx_facet` behaviour, bound to its grantee when
it is minted, so the rules below hold for each by construction. Revoking the
grant is the facet's exit; attenuating a grant is a facet in front of a
facet, except for a file tree, whose grants are derived at the server, each
rooted and restricted there
([design-files.md](design-files.md#the-file-protocol)).

**What a facet costs its domain.** A facet runs on its own domain's grant,
the system domain's for a system facet, which policy caps and sizes for the
domains it serves ([design-scheduler.md](design-scheduler.md#service-work)).
A grant names `max_request`, the largest decoded request the facet takes,
past which the funnel drops a request before it is queued; its limit of
requests in flight; the grantee's **share** of reductions per period;
the facet's heap limit; and,
where it needs another than the manifest's `system_queue`, the facet's
queue quota.

* **Admission by measured reductions.** The facet accounts, per period,
  the reductions spent on its grantee's requests, read from the runtime:
  its own, and those the service's processes spend serving each request it
  forwarded, which the service's generated serving path reads around the
  request and returns with the reply, and those of the processes it
  starts to act for the grantee (below). A call one of the service's
  processes makes on a dirty I/O scheduler counts at its elapsed time, as
  the runtime charges it
  ([design-runtime.md](design-runtime.md#nifs-and-blocking)), and a
  request one of them hands to another process of the service, as the
  device service hands a firmware request to its worker, is charged that
  process's reductions too, which it returns with its answer
  ([design-board-sensors.md](design-board-sensors.md#concurrency-and-failure)). While the share lasts, the facet
  takes the grantee's requests; once it is spent, the facet takes none
  until the next period, and the rest wait in the facet's queue and then
  in the grantee's lane. A request's cost reaches the account only with
  its reply, and the facet may take up to the grant's limit in flight
  before any reply returns, so a grantee overruns its share by at most the
  cost of the requests in flight when the share ran out, that limit times
  the costliest of them; the facet carries the overrun into the next
  period as a debt. A single request's cost is finite because
  the generated decoder bounds its input; what the grantee's requests add
  up to is bounded by the share, however their cost grows with state the
  grantee built in the service. When a service's grant is spent even so,
  every client of that service slows together
  ([design-scheduler.md](design-scheduler.md#service-work)).
* **Memory.** What the system domain holds because of one grantee is the
  sum of [Flow control](#flow-control), and the facet's part of it is its
  queue quota and its `max_heap_size`. The frames copied out of the lane
  and not yet decoded are held to the queue quota, past which the funnel
  leaves the grantee's next frame for the facet in the grantee's lane, so
  a facet that stops taking requests, its share spent or its loop stuck,
  holds its quota and one frame and its grantee waits on its own full
  lane. Those frames are off-heap binaries that count toward
  `max_heap_size` too, and so does what the facet decodes and keeps, with
  shared binaries counted, so OTP ends a facet whose grantee's requests
  outgrow the grant.
  Lazy decode makes a request cost its encoded bytes until the facet
  examines it, and the funnel checks a message's decoded size against the
  facet's `max_request` (4 KiB by default) before it is queued. One commit
  funnel keeps a facet from ever copying a client's term into a shared
  service process: it decodes and validates in its own heap and hands the
  service a bounded, validated result.

**Processes a facet starts.** A facet may start processes of its own
domain that act for its grantee alone, as the network service's grant
starts a connection, listener or datagram process for each of its
grantee's sockets
([design-network-stack.md](design-network-stack.md#sockets-act-for-one-domain)),
and a drive's facet starts a proxy of the medium's window, through
which the media domain's every sector request passes
([design-drives.md](design-drives.md#how-the-grant-reaches-the-media-domain)).
Such a process runs the facet's generated admission path on every
request, exported toward the grantee with `send` alone, and charges the
facet's account, for work that has no reply as well as for requests:
the account is an `atomics` array the facet hands each such process,
holding the reductions spent in the period and the period's number. The
process adds the reductions of each of its steps as soon as the step
ends, and before it takes its next message compares the account with
the share. While the share is spent it tells the facet it has paused and
takes only the facet's resume message, the exits of its links and the
`'DOWN'` of its monitor on the facet, by a selective receive, until the
period turns, so a facet's end ends a paused process too. At each turn the facet
subtracts the share from the spent count, never below zero, so an
overrun is a debt carried into the next period, and resumes every
process that paused; a pause reported after a turn it missed is resumed
at once. Each process checks before a step and charges after it, so the
account exceeds the share by at most one step per such process, which
the grant's limit on them bounds, and the debt repays it.
Each such process runs with the heap limit its interface declares for
it and ends with the facet, which it monitors, as a session line's
views do ([design-system.md](design-system.md#a-sessions-lines)); in
the system domain the grant's limit on them times that heap limit is a
term of what the grantee can make the system domain hold ([Flow
control](#flow-control)).

**Who asks.**
 A facet acts only for its grantee, and never on a pid only
because a request names it. The behaviour exports the facet's pid toward its
grantee with `send` alone when the facet starts, before the domain service
hands the pid out, so the grantee can message and monitor its facet and
nothing more; and the funnel already drops a frame to the facet from any
domain the facet's pid was never exported toward, which is every domain but
the grantee, since the facet's pid reached the grantee in a frame to the
grantee alone ([Exports](#exports)). The behaviour checks again, from the
envelope: every message from another domain reaches the facet as
`{erx_origin, D, Msg}`, where `D` is the lane's domain ([The
peer](#the-peer)), and a request whose `D` is not the grantee is dropped and
counted, unanswered. A facet's pid is a name like any other, which its grantee can pass
on; a domain that learns it gets nothing from it. The peer wraps every
message from another domain, whether sent to the facet's pid or to an alias
of it, and wraps no signal, so a message without an envelope comes from a
process of the facet's own domain. The `erx_facet` behaviour uses one
generated admission path, derived from the service's operation schema,
before its callback sees a request:

* **a reply to one of its own forwards**: a `{Tag, Reply}` whose tag is the
  alias of a forward still outstanding and which comes from that forward's
  service: wrapped, with the service's domain as its origin, or without an
  envelope when the service is a process of the facet's own domain. The
  behaviour forwards each admitted request itself, with a fresh alias as its
  tag, and a forward stops being outstanding at its reply, so a reply from
  any other party, or a second reply, matches nothing and counts as a
  request. An OTP call that a facet's callback makes is answered inside
  `gen:call`'s own receive, which takes the wrapped reply, so its reply
  never reaches this sort;
* **a signal**: links, monitors and exits are signals, which ERTS handles,
  and the behaviour takes every `'DOWN'` and `'EXIT'` message that ERTS
  makes from one, matches it against the monitors and links the facet set
  up, and drops the rest, so none reaches the callback; the exit of the
  facet behind an attenuating facet ends the attenuating one (Composition,
  below), and the end of a forward's service while the forward is
  outstanding answers the grantee's caller `{error, failed}`, whatever
  the reason: a service's reply precedes its `'DOWN'`, both being its
  own signals, so a forward still outstanding at the `'DOWN'` has
  failed, as when OTP ends an `inspect` facet's query worker at its heap
  limit. A wrapped one is a message some domain sent, and so a request;
* **a request**: every other message. Admission checks the lane's domain
  against the grantee, the operation and argument schema, the scope, the
  request's size, the requests in flight and the grantee's remaining share
  of reductions; for each authority-consuming target
  it mints a handle from the facet's scope, or refuses. The reply target
  must be a name of the grantee's, a pid or an alias the grantee's own
  runtime exported to the facet's domain by encoding it; it names where the
  result goes, never who asks. A request in no call's shape is a
  **message**, for a protocol of plain messages such as a tty's
  ([design-live.md](design-live.md#the-tty)): the grantee's
  origin and its size are checked as a call's, the callback forwards or
  drops it, and the behaviour forwards it as
  `{'$erx_facet_message', ReplyTo, Grantee, Msg}`, which the service answers
  as a call. Every request is forwarded inside a `'$gen_call'`, so no
  request of the grantee's takes that shape: the service learns the grantee
  from the facet and never from the grantee, and nothing of the grantee's
  reaches the service in a shape an OTP module acts on. A service that takes
  only messages stands behind its facets as a process that refuses every
  call, since a facet that admits every request would hand the grantee the
  service's whole call interface. The service's answer
  is dropped, and the forward counts toward the requests in flight, so a
  grantee has at most that many messages in the service's queue; past it a
  message is dropped and counted, since it has no one to answer.

A request that fails the origin check, its lane's domain not the grantee,
the size check or the reply-target check is dropped and counted,
unanswered: an answer would go to the reply target, a name the sender
chose, so answering would let any domain have the facet send to a third
party, and an oversized request is dropped before it is decoded. A request
that passes those and fails any other check is refused with
`{error, badarg}` and counted, except one past the grant's requests in
flight, which is refused with `{error, busy}`, an answer the grantee may
retry, and counted. Either way a
service behind a facet cannot be made a confused deputy: a domain that has
learnt a facet's pid, its grantee's pids and a reply alias of its grantee's
gets nothing from the facet.

**A facet for a service in another domain** forwards the admitted request on
its own domain's connection with the service's domain, as itself, with a
fresh alias as the reply tag; the service answers to the alias, which the
forward exported. The service sees the facet's domain as origin and trusts
it as it trusts that domain. A session's facet runs in the session's domain,
and granting it to another domain introduces the two: the grantee gets a
connection to the session, on which the facet is the only name the session
exported toward it.

**Handing a facet on.** Passing a facet's pid delegates nothing: the facet acts for its grantee alone. A domain hands a
facet to a command domain it starts by naming the facet in the spec; the
domain service mints, as it creates the command domain, a facet granted to
it in front of the starter's, which it accepts only when that facet's
grantee is the starter. The attenuating facet ends with the command domain
and admits no more than the facet behind it.

**Grant records.** The domain service keeps a **grant record** for each
facet it creates: the grantee's domain, the service, for an attenuating
facet the facet behind it, the operations and scope the grant allows, its
limits, and whether it is live.

**Composition.** The domain service mints an attenuating facet only within
the record of the facet behind it, so an attenuated grant is checked once
against its ancestry. Each attenuating facet names the facet behind
it in its `ends_with`, and the behaviour, which monitors it and traps no exits, turns its end into revocation in
one direction alone: a facet whose facet behind ends ends too, so
revoking a grant revokes every grant attenuated from it, and a
facet behind does not monitor an attenuating facet, so a command
domain's end, which ends its facets, leaves its starter's facet running.

**Revocation.** Revoking a grant is its facet's exit. The promise is that no
request is admitted after the exit, since a message to a dead process is
dropped; a revocation does not wait for the requests the facet forwarded
before, which run to their end at the service or fail there, and it undoes
nothing a finished request did. It also reaches only what goes through the
facet: a name the service handed the grantee in a reply, a pid or an alias,
stays as usable as it was, so a service that must take back what it handed
out hands names that it checks against the grant on each use, or aliases
that end with the grant.

**A facet's end carries no terms.** A facet ends with the leading atom
of the reason of what it ended with, `erx_report:reason_name/1`, never
the reason whole, and its grantee's callers and monitors see only that
atom. A service's exit reason can hold what one grantee sent it, a
passphrase or another domain's bytes, and every grantee of every facet
in front of the service would otherwise receive it
([design-login.md](design-login.md#secrets)). A forward whose service
ends before it replies already answers its caller `{error, failed}`. A
crash of the facet's own process, in its callback or in the behaviour,
ends it the same way, with the leading atom of the crash's reason,
which the facet logs with its callback's name and nothing more of the
reason, so the rule holds whatever ends a facet.

**The facet table.** Every facet is an instance of an interface that
`abi/services` declares: the system manifest's service row names the
interface, its server and the name grantees hold it under, and its
facet rows name the grantees, so `data` is an instance of `files`, a
display's tree one of `windows`, and
`storage_ctl` and `network_ctl` are instances of `driver_control`. A
session's line has no manifest row, service or facet: its interface,
marked `served_by session`, names it, every session serves it, and the
domain service grants it only on a request that names its grantee
([design-system.md](design-system.md#a-sessions-lines)), so `web_line`
and `tty_line` are instances of interfaces of those names. A drive's
grant has no service or facet row either: its interface, `drive`,
marked `served_by drive`, names it, and the domain service grants it
for each drive window row of the manifest, from the domain that holds
the drive's device to the window's holder, under `{drive, N}`
([design-system.md](design-system.md#facets-a-configured-domain-serves),
"A drive window as a grant"). The facet table check passes both kinds
of name as it passes a manifest service's. The
build generates from the manifest the table of service names, and the
domain service's one funnel for a domain's facets,
`erx_domain_srv:facets/2`, through which every create spec and every
session start passes, refuses a key the table does not
hold with `{error, {bad_spec, facets}}`. A spec hands a name that has a
grant record ([Grant records](#facets)) on only as the attenuating facet
of [Handing a facet on](#facets), minted within the record of the
starter's facet of that key's service, so no recorded facet the starter
holds reaches the new domain unattenuated. The manifest's facet rows
are checked at build time by the facet table check (FacetNames), so
every facet the system domain serves and every mint stands on a name
the table holds. So a facet enters a domain's
table only as a declared instance, by construction, and a need that
has no interface of its own finds no way in: it is an inspection path,
a file in its owner's tree, or a protocol with a design and an
interface of its own ([design.md](design.md#decisions)).

**The exempt name, a stopgap.** One facet name has no declared
interface: `console`. The facet table check lets it appear only in the
files its exemption lists, beside the TODO.md item that declares or
removes it, and the list only shrinks: the check fails a list whose
length is not its bound (`FacetNames::UNDECLARED`, `EXEMPTIONS_MAX`),
which is lowered with each name that leaves and never raised. It is not
in the facet funnel's table of service names; the funnel hands it on as
a literal of its own, with any process of the system domain, until its
TODO.md item removes it.

The services of the live machine are reached through facets of
interfaces `abi/services` declares: `inspect`
([design-live.md](design-live.md#the-inspect-service)), and the console,
code, domain, trace and install interfaces ([design-live.md](design-live.md)).
The host link's session table opens the same services for the host, as
roots of its own protocol ([design-live.md](design-live.md#the-host-link)).

**Lineage.** Facets come from the object-capability tradition. A facet is a
forwarder that admits part of what its target accepts, which is Redell's
caretaker, revoked by cutting the forwarder, and E's facets and attenuating
forwarders (Miller 2006, sections 6.2 and 9.3); KeyKOS told an object's
facets apart by the data byte that each of its start keys carried (Hardy
1985). In that tradition a facet is a bearer capability, usable by whoever
holds it; an erXos facet is bound to its grantee and acts for no one else,
as a sender-constrained token differs from a bearer token (RFC 9449, section
2), because an Erlang pid is a name that anyone it reaches can pass on.

### Operations on another process

What a process can do to a process of another domain, given what that
domain's runtime has exported to the caller's domain:

| Operation | Exported with the right | Otherwise |
| --- | --- | --- |
| `Pid ! Msg`, a send to an alias | delivered as `{erx_origin, D, Msg}` (send) | dropped, as for a dead process |
| `gen_server:call/2,3`, `gen_statem:call/2,3`, `send_request/2` and their casts | served when the server was started with `{erx_serve, any}` (send) | the call times out, and the server takes it as an unknown message |
| `sys:get_state/1`, `sys:replace_state/2`, `sys:suspend/1`, `sys:terminate/2` and every other `sys` call | times out, whatever the caller holds: the target takes it as an unknown message | times out |
| `monitor(process, Pid)` | `DOWN` on death (send) | `DOWN` with `noproc` at once |
| `{Name, Node} ! Msg`, `monitor(process, {Name, Node})` | never leaves the sender's runtime: no right covers a registered name | dropped, as for a name not registered; `DOWN` with `noproc` at once |
| `link(Pid)` | linked (link) | exit `noproc` to the caller, unless `Pid` already holds a link with it |
| `unlink(Pid)`, `demonitor(Ref)` | delivered: they need no right | delivered |
| `exit(Pid, Reason)` | delivered (exit) | no effect |
| `group_leader(GL, Pid)`, `GL` or `Pid` of another domain | `badarg` in the caller's runtime, which writes no frame: no group leader crosses a domain | `badarg` |
| `spawn_opt(Node, ...)`, `spawn_request(Node, ...)`, `erpc:call/4`, `rpc:call/4` | a child, linked or monitored as asked, or the call run in one (spawn, on the domain) | fails with `noconnection`, as a spawn into a domain that has died; `rpc:call/4` returns `{badrpc, nodedown}` |
| `is_process_alive/1`, `process_info/2`, `suspend_process/1`, `garbage_collect/1`, `register/2`, `erlang:trace/3` | `badarg`, as for a pid of another node | `badarg` |
| `erx:inspect([processes, Pid])` | what the caller's inspect facet allows | refused |

A name handed out in a frame carries `send` alone, so a process can
message and monitor a process of another domain whose pid it was given,
and call it when it is a server started to serve other domains; it links
to it or kills it only when the process's domain exported that right
explicitly, or when it spawned the process. It never sets the process's
group leader, nor makes the process its own: `group_leader/2` fails with
`badarg` when either process is of another domain, whatever the caller
holds. The refusal depends only on the pids' nodes, so it tells the
caller nothing about whether the process exists, and it is stock's own
answer when a group leader cannot be set.

The system domain is no exception: its processes hold on another domain's
processes what that domain exported to it. The inspector reaches a process
through its domain's agent, which the domain exported to the system domain
when it reported ready, and marks those values `reported_by => runtime`
([design-live.md](design-live.md)).

### Atoms, code, ETS and names

Each runtime has its own atom table, sized by the domain's `atoms` limit
(ERTS's `+t`, at least ERTS's 8,192; 262,144 by default).

* **Foreign entries.** Decoding frames may create at most `foreign_atoms`
  atoms over the domain's life (16,384 by default), and frames from any one
  peer at most a sixteenth of that, counted by the lane. Beyond either
  count, a message with an unknown atom is undecodable: the runtime drops it
  at `receive`, as ERTS drops a distribution message whose term does not decode, and
  counts it. The fun and export tables have the same lifetime counts. Atoms
  are never freed, so lifetime counts are what bound what others can make a
  domain hold, and the share per peer keeps one peer from spending what the
  others' frames need.
* **The domain's own atoms.** Its own code can create atoms up to the full
  table; if it exhausts the table, the runtime stops as a node would, and
  only that domain dies.
* **The system domain** creates none from frames (D5); its only atoms
  made from another domain's request are domain node names, within each
  principal's `names`. A message to a system-domain process carrying an
  atom it lacks, a fun or an export is dropped at decode and counted. A domain can learn whether an atom exists
  in the system domain this way; atoms are names, not secrets, and this is
  accepted ([Security](#security)).

Code is per domain: the domain's code server loads its release's modules
from the domain's slice and the modules its code facet delivers, and hot
loading inside a domain is OTP's own. ETS tables, registered names,
persistent terms, unique integers, counters and atomics are per domain.
`register/2` accepts only the domain's own processes, and registered
names never resolve across domains ([Frames](#frames)); a domain finds
its services through `erx:cap/1`.
Every runtime reads the same clock, so monotonic and system time agree
across domains ([design-runtime.md](design-runtime.md#liberx)).

### Accounting

A domain's budget pays for its space and its sub-spaces, every page mapped
into them ([design-kernel.md](design-kernel.md#budgets)), and every object
created because of it:

| Object | Created by | Charged | Released when |
| --- | --- | --- | --- |
| the runtime's memory | the runtime's commits | the pages | decommitted, or the domain ends |
| the peer's side of each of its connections: the ring it reads and the reader page the peer writes | the domain library, at the introduction | pages of its child for the connection, carved from its outer budget: 8 KiB and the domain's `lane`, and on the connection to the system domain the control table besides | the system domain deletes the connection and destroys the child, once each party has unmapped it or ended |
| its bell on each connection | the domain library, at the introduction | the IRQ object's record, in the same child | with the connection |
| on its connection to the system domain, its own side, which the system domain reads, and the system domain's bell | the domain library, at creation | pages and records of its child for that connection: 8 KiB and the system domain's `system_lane`, and the bell | with the connection, at the latest when the outer budget is destroyed |
| its group | the domain library, at creation | the kernel's group record | once its threads are gone ([design-system.md](design-system.md#ending-a-domain)) |
| sub-spaces, with everything in them, a session's programs included | the domain, holding `SPACES` | their translation tables, capability tables, threads and memory, from budgets the domain holds | the domain closes them, or with the domain's budget at its end |
| crash area | the domain library, at creation | its outer budget's pages | at the retire, once the system domain has read the dump ([design-system.md](design-system.md#ending-a-domain)) |
| a frame in transit | its sender's write | its bytes in the lane, which the receiver paid for | the receiver copies it out |
| another domain's message or signal in a receiver's queues | the receiver's funnel | the receiver's memory, within its processes' `max_heap_size` | a process takes or drops it, or handles the signal |
| another domain's links and monitors, and signals queued for it | the receiver's runtime | the receiver's memory, within its `peer_held` | the relation ends, or the signal is sent |
| its export table | its runtime | its memory, within `exports` | entries end with what they name |

Everything is reserved when its object is created, so a charge never fails
in the middle of an operation: a domain that cannot afford the side it reads
is not introduced, and a frame that its lane does not admit waits in its
sender's runtime ([Flow control](#flow-control)).

**CPU time** follows the same principle, with no exception. A domain's
runtime runs in its group; a receiver's work to validate, decode and queue a
frame, and a process's work to handle a signal, run on the receiver's own
grant; a facet's work runs on its own domain's grant, which policy caps
([design-scheduler.md](design-scheduler.md#service-work)). No thread ever
runs on another group's time, so there is nothing to charge across a
connection: a sender buys the receiver's attention only with frames the
receiver agreed to drain, and a receiver spends on a sender at most its own
drain rate.

### Principals, sessions and quotas

A **principal** is an identity known to the system domain's principal
service. It has:

* a name, and an identifier checked once when the principal is created
  ([design-system.md](design-system.md#identifiers));
* in release builds, credentials, which the vault checks; it answers a
  login only with matched, did not match, limited or unavailable
  ([design-system.md](design-system.md#the-vault));
* a budget and a group sized by the administrator;
* quotas: the number of domain slots its domains may hold; `names`, the
  number of domain names it may bind in a boot ([Domain ids, pids and
  references](#domain-ids-pids-and-references)), 64 by default, which the
  administrator sets so that the sum over all principals stays within the
  system domain's atom table; and for each domain the defaults and
  ceilings of its limits.

A **session** is what a principal starts by a login at a console line
(the UART or the host link,
[design-live.md](design-live.md#the-console)), by a login through the web
front end ([design-web.md](design-web.md)), or from the menu of a line
that has the principal; a row of the start table also starts one, with
no login, an app's session and a display's session among them
([design-apps.md](design-apps.md#the-start-table)). A session
is its facets and its session domain, created when it starts, in which
the principal's shells run, at its own line and in its terminals on a
display, and whose sub-spaces are the principal's programs. Each
session's user has a home, `/root` for root and `/home/NAME` for any
other, which the session holds as a grant of its own and its shells
start in ([design-files.md](design-files.md#building-binding-and-mounting),
"A user's home").
The domain service starts it with `erx_domain:start_session(Principal,
Start)`, from the principal's session template alone: the domain library
builds the domain from the template's runtime, release, arguments,
environment and limits record (the origin `ERX_DOM_SESSION`, whose record is
the template's index) and judges it as any domain of the principal, against
its ceilings, share, budget and domain quota, and a template whose limits
lack `SPACES` makes no session. The service chooses only the name and the
facets. The name is the principal's prefix, its name in the manifest or
`root` for the system principal, and the lowest number no living
session of the principal holds (`root_1`, and `root_2` beside it, in a
development build; `clock_1` for a principal `clock`), so a refused or
ended session's name is taken again
and the names a principal binds are bounded by its living sessions; each
new binding counts against the domain service's names quota of 64 per
principal. `Start` is a map: its `console` names the line a login's
session starts at; its `display` or `default_display`, which only
the start service passes, names the display a start row's session
starts on ([design-apps.md](design-apps.md#starting-a-session)); and its
`ends_with`, which only the login service passes, names the processes
the session ends with, as a facet's mint names its own: the service
monitors each as it admits the start, before the domain is made, refuses
the start when one has ended before the domain runs and stops the
session when one ends after, whatever became of whoever asked for it,
so a front end's login has no moment in which its session runs and
nothing watches its owner
([design-login.md](design-login.md#a-session-ends-with-what-it-was-started-for)).
The domain service restarts no session: an ended session's domain is
gone, and whoever started it asks for a new session, with a new id: a
login at a line ([design-live.md](design-live.md#the-console)), or a
start row's keeper
([design-apps.md](design-apps.md#keeping-a-session)).
Every domain belongs to one principal, and its budgets are children of
that principal's budget. A requested domain's CPU group is a child of
its principal's group under `users`; a configured service domain's group
is a child of `system`, from its checked manifest origin. The
domain library derives that placement from the creation source, never
from a requester-selected parent. Each spends only the memory and CPU
its own parent grants
([design-system.md](design-system.md#resource-policy)).

The service takes the manifest's principals, and the system-shell
principals and the development flag its inspect facets' scope is decided
from, from one read and one parse of the system manifest as it starts
(`erx_build:system_facts/0`): one read and one parse is the least three
facts of one file need. `test/host/erx_build_facts_count_test.rb` counts
the reads and parses of that call.

A domain's limits, fixed at creation within its principal's ceilings:

| Limit | Meaning | Enforced by | Default |
| --- | --- | --- | --- |
| `memory` | bytes its budget may hold | the kernel | 256 MiB |
| `cpu` | its group's grant: quota per period, cpuset, ceiling; admitted as declared and applied as its effective grant, the cpuset narrowed to the online CPUs and the quota to what they can spend, which also sizes its runtime's schedulers ([design-runtime.md](design-runtime.md#cpus-and-threads)) | the kernel | the principal's share |
| `lane` | the data area of each lane it reads, a power of two from 4 KiB to 16 MiB ([Connections](#connections)) | the domain library, which sizes the object | 64 KiB |
| `connections` | connections it may have at once, the system connection included, and the slots of its control table ([Connections](#connections)) | the domain service, at an introduction | 256; for the system domain, the manifest's `max_domains` ([design-system.md](design-system.md#the-manifest)) |
| `max_frame` | the largest payload it takes into a buffer of its own, which grows as the bytes arrive; a longer one is dropped as it passes | its own runtime; a protocol's floor, by the client side of that protocol (**Floors from a protocol**, below) | 1 MiB, at most `ERX_FRAME_MAX`; for the system domain, the largest `max_request` its configuration lets a grant name; at least the `net` protocol's floor, which its schema sets, in a domain that holds `net`, `files_max_frame_min` in a domain that serves or holds a facet of an interface served as a tree (`files`, `windows`, `line`), and `inspect_max_frame_min` in a domain that holds an `inspect` facet and in the system domain (property 16 of design-system.md), and the `code` protocol's floors: its load floor in every configured domain and session template and its answer floor in the system domain, which the manifest's check holds them to, its facet floor in each grantee and server of a `code` facet, and the load floor again in a domain's code server at its start ([design-live.md](design-live.md#the-code-server)) |
| `max_message_heap` | the largest decoded message it accepts | its own runtime; a protocol's floor, as for `max_frame` | 8 MiB, at most 256 MiB; at least the socket protocol's floor in a domain that holds `net`, and `inspect_message_heap_min` in a domain that holds an `inspect` facet and in the system domain, and the `code` protocol's floors, as for `max_frame` |
| `funnel_depth` | nesting outside tail positions in a frame it accepts | its own runtime; a protocol's floor, as for `max_frame` | 16,384; at least the socket protocol's floor in a domain that holds `net`, and `inspect_funnel_depth_min` in a domain that holds an `inspect` facet and in the system domain, and the `code` protocol's floors, as for `max_frame` |
| `exports` | entries in its export table | its own runtime | 16,384 |
| `peer_held`, `peer_held_total` | what its runtime holds because of other domains' processes, each link or monitor counted as 256 bytes and each queued signal as its bytes, for one connection and for all; past them it answers `system_limit` and ends the connection | its own runtime | 4 MiB; 64 MiB; for the system domain's own `peer_held`, 64 KiB per connection, the manifest's `peer_held` ([design-system.md](design-system.md#the-manifest)) |
| `tmp` | bytes its RAM file system may hold | its own runtime | an eighth of `memory` |
| `overlay` | bytes of blobs its specification's overlay may name | the code service | 16 MiB |
| `atoms`, `foreign_atoms` | atom table; atoms, funs and exports decoding may create, a sixteenth of them per peer | its own runtime | 262,144; 16,384 |
| `processes` | ERTS's `+P`: a power of two, at least ERTS's 1,024 ([design-runtime.md](design-runtime.md#starting-a-runtime)) | its own runtime | 65,536 |

On Fiasco the record also names `threads`, the threads the domain may
hold across its spaces, with `objects`, `mappings` and `band`, which the
root enforces ([design-abi.md](design-abi.md#principal-domain-and-limit-records)).

**Floors from a protocol.** A protocol whose messages have no reply to
report a loss cannot survive the funnel dropping one, so its operation
schema may set a floor on each of the three limits the funnel applies to
a frame: `max_frame`, `max_message_heap` and `funnel_depth`. The `net`
protocol does: a dropped push strands its credit and hangs its socket
for good, a dropped stream piece loses bytes with no error, and a
dropped reply leaves its caller waiting. Its generator computes the
floors from `abi/services/net.txt`, for each operation the largest
frame, decoded size and nesting of any message it carries either way,
rounded up to a power of two, as constants of the generated admission
modules, and fails the build when a floor passes the limit's default
([design-network-stack.md](design-network-stack.md#message-sizes),
property 14). `abi/services/net.txt` holds one of them,
`net_max_frame_min`, written by hand rather than generated, an open
item of [todo-network.md](todo-network.md) ("the socket protocol's
floors"). The `code` protocol's floors are computed by the ABI
generator from `abi/services/code.txt`'s limits
([design-live.md](design-live.md#the-code-server)).
A floor binds only a domain that receives the protocol: a client that
holds the grant, and the domain that serves it; the system domain holds
no `net` grant ([design-system.md](design-system.md#the-manifest),
property 15). Each is checked by the party whose values they are, before
anything is sent:

* **a client's, by the client, before each call.** The client side of
  the protocol, generated with the floors, compares an operation's
  floors with its own runtime's limits (`erx:limits/0`, which reports
  them as the runtime enforces them, after any option lowered them)
  before it sends the operation's request, and answers a call it could
  not carry `{error, enobufs}` itself, with one line to the domain's log
  naming the operation, the limit, its value and the floor, the first
  time. No request leaves the domain for an operation whose reply or
  pushes its own funnel would drop, so no answer can be lost on the way
  back, the refusal included, and the serving side checks nothing for
  the client: a client that skips the check harms only itself. A domain
  configured below a floor so fails at its first use of what it cannot
  carry, with the reason in its log, never with a silent hang;
* **the serving domain's, at build.** Its three limits, and the
  `max_request` its grants name, are fields of its specification in the
  system manifest, and the manifest's build check compares each with its
  floor, so a server that would drop a correct client's frame does not
  build.

The `code` protocol sets floors too, since a dropped load shows only as
its deadline, which stops a supervised domain. Every domain but the
system domain receives its loads, whatever its configuration, so the
manifest's check holds every configured domain's and session template's
limits to the load floors, the system domain's, which receives the code
servers' answers, to the answer floors, and each grantee and server of a
`code` facet to the facet floors
([design-system.md](design-system.md#the-manifest), property 16). A
domain made from a request runs with the limits its request names,
which no manifest check sees, so every code server checks the load
floors against its own limits at its start and fails the start
below them ([design-live.md](design-live.md#the-code-server)).

Every limit a receiver enforces protects the receiver itself, which is why
its own runtime may enforce it; the limits that protect someone else, a
domain's memory and CPU, are the kernel's. The system domain's own
values are fields of the system manifest
([design-system.md](design-system.md#the-manifest)): `system_lane`
(16 KiB), the size of the lane it reads from each domain, which that
domain pays for; `system_queue` (16 KiB),
what it queues for a domain whose lane from it is full; `peer_held`, what
it holds for one connection; and `max_domains`, the domains it admits,
one connection to each.

A session's programs are its sub-spaces, within quotas the session's handler
and the domain service keep
([design-system.md](design-system.md#resource-policy)): the programs a
session has alive at once, the children of any one program, the pipes its
pipe server keeps and the objects of the files its programs map shared
([design-programs.md](design-programs.md#the-second-tier)), each
charged to the session's budget. Development builds have one principal,
`root`, whose session at the UART holds every facet a session can hold;
the system-shell facet, which no session holds, belongs to `root`'s
login there and at the host link's `console` line. Policy is Erlang in the
system domain; the kernel supplies budgets, groups and capabilities, and
each runtime the limits above.

### Native processes and drivers

A **native domain** is a domain whose runtime is `liberx` alone, with no
Erlang heap. It speaks the same frames as an ERTS domain and is held to the
same rules: `liberx` gives it the lane writer, the funnel and the `erx_etf`
encoder and decoder, which applies the domain grammar and the same limits as
the funnel's semantic stage, and it names its own processes with pids of its
own node name and domain id, so it takes part in sends, links, monitors, exits and domain
deaths exactly as an Erlang domain does, through the same funnel, exports
and budgets. It runs plain threads: one or more executors that take its
group's ready list and drain its lanes, and workers for blocking calls.
Native domains are test domains, which the hostile-runtime suite is made of
([Verification and testing](#verification-and-testing)), and native stopgap
services where the roadmap allows one; drivers and programs are not among
them.

A **driver** is an Erlang process under a supervisor, in a domain that holds
its device's capabilities, over the device NIF
([design-system.md](design-system.md#drivers),
[design-runtime.md](design-runtime.md#the-device-nif)). Which domain holds a
device is configuration: the manifest places each device on exactly one
domain, whose creation gives it, and a driver's messages to its clients are frames on connections
like any other process's. Bulk data between a driver and its clients moves
through memory objects the driver's domain supplies, as a file server's does
([design-files.md](design-files.md#the-file-protocol)): like a pipe, such
memory carries bytes, never pids, and its delete right stays with the system
domain, which created it, so neither party can make the other fault. A
**native shim**, any native driver code other than the device NIF, a
stopgap or third-party driver included, runs as a sub-space port of the
driver's domain, holding the device's capabilities and a channel to its
owner, exactly as a program is a port of its session
([design-system.md](design-system.md#the-driver-table)). For a confined
device its bugs cannot touch the Erlang heap; for an unconfined device it
is in the trusted base, as the device is.

Native code that needs no Erlang semantics, a native shim and its
domain's threads among them, talks through the kernel's IPC gates within
its own domain, each serving thread running on its own group's grant
([design-kernel.md](design-kernel.md#ipc-gates)); no gate crosses a
domain ([Connections](#connections)).

## Interfaces

### Lanes and frames in the ABI

The ring header, reader page, record, control-table entry and frame
header are fixed binary layouts in `abi/erx_abi.txt`, from which
`liberx` and the peer's C code are generated
([design-kernel.md](design-kernel.md#the-abi-file)), pinned with
`_Static_assert`, so every runtime agrees on them by construction. So
are the lane's limits: the range of a data area (`lane_min`, `lane_max`),
the offsets of a side's reader page and data area (`lane_side_rpage`,
`lane_side_data`), the longest record body (`frame_max`), the longest
control term (`ctl_max`), a control slot's room (`lane_ctl_slot`, which a
host test that encodes the longest `connection_up` pins), the frame's
record kind (`rec_frame`) and the split of a group's labels
(`label_split`), each generated as its name in capitals with the prefix
`ERX_` (`lane_side_data` is `ERX_LANE_SIDE_DATA`). The layouts are little-endian, as the machine is, and
terms inside frames are the external term format. The funnel, the lane
writer, the export table and `erx_etf` are portable C17 and build for
the host, where their unit tests, fuzz targets and exhaustive models run.

The same lane layout serves a program's channel, which carries frames as
a connection does ([design-programs.md](design-programs.md#the-channel)),
and a pipe's ring ([design-pipes.md](design-pipes.md#the-ring)). A use
extends the layout in three places and nowhere else: the record's `kind`
carries the kinds the use defines, the record's `zero` word, which a
connection leaves zero, carries what the use defines (a pipe's stamp, the
write order a read end merges several writers' lanes by), and a use may
append fields after those of the reader page, ahead of its zeros (a
pipe's reader page adds its `sleepers` word). The lane's fields, its
checks and its wake handshake do not change.

### Messages between the domain service and a runtime

The domain service decides, and each domain's domain pid relays its
decisions to that domain's connection agent, in plain Erlang messages on
the system connection; nothing of the connection protocol travels on any
other path. Neither side needs an export written for the protocol alone:
the domain pid exports itself to its domain before the domain starts and
the boot information names it, and the agent's pid reaches the domain pid
in init's ready report, whose encoding hands it out with `send` (edit 8 of
[design-runtime.md](design-runtime.md#the-edits-outside-syserxos)). The
domain service sends a domain no record before that report. The system
domain's own agent takes the same two records from the domain service as
calls, for the system domain's side of each system connection, and
answers each as the call's result. It answers the open of a side only
once `erx_dist`'s owner has brought the domain's entry up, as a domain's
agent answers `connection_mapped` only then, so the domain service's
export of the domain pid to the domain, which needs that connection,
follows the answer; a side that ends or is closed before its entry is up
answers `noconnection`.

The protocol also carries the inspector's questions to each domain's
inspection agent, which init's ready report names beside the connection
agent and so exports to the system domain, and the code service's loads
to each domain's code server, which names itself to the domain pid in a
report of its own before the ready report; both travel as ordinary
messages in the system connection's ring, outside the domain pid, which
relays only the code server's report.

| Message | Direction | Meaning |
| --- | --- | --- |
| `{erx_connection_up, Peer, PeerNode, Side, PeerSide, PeerBell, Label, OutSize, InSize, Area, Spawn}` | domain pid to agent | a connection to domain `Peer`, node `PeerNode`, exists: the capability slots of the domain's side, the peer's side and the peer's bell, the label the domain's own bell is bound with, the data areas' sizes, the domain's own lane first, `Area`, which is `none` or `{Slot, Bytes, write | read}` for the connection's pixel area ([design-display.md](design-display.md#the-pixel-area)), and `Spawn`, `true` when `erx_domain_core:spawn_granted/3` lets the peer spawn into the domain ([design-root-session.md](design-root-session.md#spawn-follows-load-authority)); the agent maps the sides and the area, the area read-write when it writes it and read-only when it reads it, opens the port with `Spawn` among its words, so that `setnode/3` writes the peer's spawn hold before the entry is connected, hands the port to `net_kernel` on the accepted path, which gives it any entry pending for `PeerNode`, and answers `connection_mapped` once the entry is up |
| `{erx_spawn_grant, Peer, Spawn}` | domain pid to agent | `spawn_granted/3`'s answer for `Peer` on a connection that is up has changed; the agent sets the peer's hold on the domain's name to exactly `[spawn]` or `[]` with `erx:export/3`, and drops and counts the record for a peer whose connection it does not hold up |
| `{erx_introduce, Name}` | agent to domain pid | the carrier's request, for a setup process of the domain, for a connection to the live domain bound to the node name `Name`, a binary of at most 255 bytes; the domain pid admits one outstanding request of its domain, drops and counts any other, and passes it to the domain service with its own domain's id ([design-root-session.md](design-root-session.md#connections-on-demand-the-carrier-asks)) |
| `{erx_introduce_answer, Result}` | domain pid to agent | the answer to the outstanding `erx_introduce`, once for each request, in order: `introduced` once the connection is up or one already joined the two, `refused` when no live domain holds `Name`, it is the system domain's node or the requester's own, `spawn_granted/3` refuses it, either side is at its `connections` limit, or the introduction's plan fails |
| `{erx_connection_mapped, Peer}` | agent to domain pid | the domain has mapped the connection's objects and its entry is up |
| `{erx_connection_down, Peer, Reason}` | domain pid to agent | the connection is going away, `Reason` being `{domain_down, D, Info}` or `noconnection`; the agent has the port finish at the lane's current position, ends it with `Reason`, which fires its links and monitors with it, unmaps, closes and answers `connection_unmapped`; about a connection the domain has already lost, which it ended from its side while the record was on its way, the agent answers `connection_unmapped` at once, since it has unmapped |
| `{erx_connection_unmapped, Peer}` | agent to domain pid | the domain has unmapped the connection's objects and closed its capabilities |
| `{erx_connection_lost, Peer, Reason}` | agent to domain pid | the domain ended the connection from its side, `Reason` saying how: `malformed` for a malformed frame, position or record from the peer, or a peer that does not read its answers, `no_memory` when the runtime could not allocate for it, `disconnect` after `erlang:disconnect_node/1`, and `noconnection` for any other end, a signal past `peer_held` among them; `{map, refused}` when the open or `net_kernel` refused it, and `{map, R}`, `R` one of the four, when it ended before its entry was up; it has already unmapped |
| `{erx_facets, #{Name => {Interface, Facet}}, Granted}` | domain pid to agent | the domain service's answer to init's ready report: the domain's facets by name, each with its service's interface number, every domain that reported getting one, with no facets too; `Granted`, the facets of configured domains the manifest grants the domain, each `{Name, Interface}`, its name and its service's interface number, which `erx:granted/0` and `erx:granted/1` read ([design-system.md](design-system.md#facets-a-configured-domain-serves)); an ordinary message, in the ring; the agent hands it to init, which keeps it for `erx:cap/1` (edit 65) |
| `{erx_app, App}` | domain pid to agent | in an app's session only, the app's record: its package's place, its header's layout and what it starts, sent once, after the answer to the ready report, once the session's namespace is in place ([design-packaging.md](design-packaging.md#an-apps-session)); an ordinary message in the ring, never suspended, as the answer is; the agent takes it only from its connection to the system domain, keeps it and answers `erx_app`'s question for it (`erx:app/0`), and `erx_ns`'s, which never waits: the record once it has come, `enoent` before (`erx_connections:app_held/0`) |
| `{erx_facets_install, Tag, Name, Interface, Facet}` | domain pid to agent | a facet a configured domain minted for this domain, or one `erx_domain:grant/4` installs, installed under `Name` in the domain's registry with `Interface`, its service's interface number, which the system domain takes from the manifest or the source's grant record and no server sets, replacing an older facet of that name; the agent takes it only from its connection to the system domain, an ordinary message in the ring, and answers `facets_installed` ([design-system.md](design-system.md#facets-a-configured-domain-serves)) |
| `{erx_facets_installed, Tag}` | agent to domain pid | the domain has installed the facet of the install tagged `Tag` |
| `{erx_facet_minted, Tag, Reply}` | a mint of the domain to domain pid | the reply to the mint request tagged `Tag`, `{ok, Facet}` or `refused`, sent with `erx_facet:minted/2` to the domain's own domain pid, which the agent names to the domain at its start ([design-system.md](design-system.md#facets-a-configured-domain-serves)) |
| `{erx_inspect_ask, Alias, Query}` | the system domain's inspector to the domain's inspection agent | a question about the domain's own runtime, `Query` being `{inspect, Path, Options}` or `{entries, Path}` for a path the domain owns; the agent takes it only in the system domain's envelope and answers to `Alias`, which the question exported ([design-live.md](design-live.md#the-runtime-agent)) |
| `{Alias, Answer}` | inspection agent to the inspector | the runtime's attributes for the path, of the inspector's answer types, within `inspect_reply_max`; the inspector validates and marks them `runtime` whatever they claim, and an answer missing after `inspect_agent_wait` is `{timeout, 500}` |
| `{erx_code_agent, Agent}` | code server to domain pid | the domain's code server, sent once from `kernel` before init's ready report; the domain pid takes the first, keeps it only when the reporting incarnation owns it, node and creation both, and passes it to the domain service, which records it and, for a domain of a supervised specification, tells the code service ([design-live.md](design-live.md#the-code-server)) |
| `{erx_code_load, Alias, Manifest}`, `{erx_code_piece, Alias, Hash, Offset, Bytes}`, `{erx_code_published, Alias, Lifeline}` | the code service to the domain's code server | a load, the pieces its code server asked for, and in a supervised domain the word that the load was published, which hands over the code service's lifeline with `send` for a monitor; the code server takes them only in the system domain's envelope ([design-live.md](design-live.md#the-code-server)) |
| `{erx_code_get, Alias, Hash, Offset}`, `{erx_code_loaded, Alias, Result}` | code server to the code service, through `Alias` | a request for the next piece of the load in flight, and the load's outcome; the code service takes each only in the envelope of the domain the load went to, to that load's alias, while it is in flight ([design-live.md](design-live.md#the-code-server)) |

The `erx_connection_up` and `erx_connection_down` messages are the **connection-control records**. The
domain service sends the records about one peer node name one at a time,
each once the agent has answered the last, so at most one per peer name
is outstanding, and every record is answered, which is what frees its
control slot ([Connections](#connections)). It hands each to the domain
pid tagged with the secret the two share, with the slot it gave the
connection, and the domain pid writes it into that slot at once; the
domain pid passes each answer to the domain service tagged with the same
secret, and keeps nothing of either. A record travels in the domain's
control table and never in a ring: the domain pid encodes it as a frame
from itself to the agent and writes it with a synchronous call on the
system domain's port for the domain's system connection, the only port
that writes a control table, which accepts the call from that domain pid
alone; the domain's lane port takes it at its next look, runs it through
the funnel and delivers it to the agent as a message from the domain pid
([design-runtime.md](design-runtime.md#connections-in-erts)). The answers
are ordinary messages, frames in the domain's lane to the system domain.
Every answer is built of atoms the system domain's code already holds, so
the safe decoder creates none. Of its domain's messages the domain pid
passes on only the three answers, the code server's report and init's
ready report, by their shapes, and drops and counts any other; the domain service applies an
answer only to a connection of the domain in the state that expects it,
and drops and counts the rest ([design-system.md](design-system.md#ending-a-domain)).

A runtime that receives a message of this shape from any connection but
the system connection ignores it: the envelope the peer puts on every
message from another domain names the connection, `{erx_origin, 4, Msg}`
for the system domain's (edit 16), whether the frame came from a ring or
from a control slot, and the agent acts only on the system domain's.

### Erlang interface

```erlang
-opaque domain() :: {erx_domain, Id :: pos_integer(), Node :: node(), Pid :: pid()}.
-type right() :: send | link | exit | spawn | introduce.
-type name() :: pid() | reference() | {domain, pos_integer()}.
-type spec() :: #{name := binary(),            % an identifier; the domain's node is
                                               % Name@Host, at most one live domain
                                               % per name
                  release := binary(),         % a boot script in the boot image
                  flavour => jit | emu,        % default jit; deterministic mode forces emu
                  facets => #{atom() => pid() | {pid(), #{max_request => pos_integer(),
                                                          in_flight => pos_integer()}}},
                                               % facets the domain starts with, each
                                               % one the caller holds, attenuated for it,
                                               % with its grant's own limits if named
                  files => #{binary() => atom()},
                                               % mount point => the name of one of
                                               % its facets that serves a tree
                  restart => temporary | transient | permanent,
                                               % default temporary; the others make
                                               % it supervised (design-live.md)
                  env => #{binary() => binary()},
                                               % its environment; with the runtime's
                                               % arguments, at most 2,048 bytes
                  limits => #{atom() => non_neg_integer()},
                                               % within the principal's ceilings
                  boot_timeout => timeout()}.  % default the machine's boot timeout
                                               % (design-system.md, "The manifest")

-spec erx_domain:create(spec()) -> {ok, domain()} | {error, term()}.
-spec erx_domain:stop(domain(), Reason :: term()) -> ok.
-spec erx_domain:grant(domain(), Name :: atom(), SourceFacet :: pid(),
                        Limits :: map()) -> {ok, pid()} | {error, term()}.
-spec erx_domain:introduce(domain(), domain()) -> ok | {error, term()}.
-spec erx_domain:introduce(domain()) -> ok | {error, term()}.
-spec erx_domain:id(domain()) -> pos_integer().
-spec erx_domain:node(domain()) -> node().
-spec erx_domain:pid(domain()) -> pid().
-spec erx:export(name(), [right()], Peer :: pos_integer()) -> ok | {error, term()}.
-spec erx:exports(name()) -> [{Peer :: pos_integer(), [right()]}].
-spec erx:cap(Name :: atom()) -> pid() | undefined.
-spec erx:caps() -> #{atom() => pid()}.
-spec erx:caps(Interface :: pos_integer()) -> #{atom() => pid()}.
-spec erx:owner(pid() | reference() | port()) -> pos_integer().
%% The limits the calling domain's runtime enforces, as it installed them
%% at its start (design-runtime.md, "Data model").
-spec erx:limits() -> #{max_frame := pos_integer(),
                        max_message_heap := pos_integer(),
                        funnel_depth := pos_integer()}.

%% A start option of gen_server:start/3,4, start_link/3,4, start_monitor/3,4
%% and of gen_statem's same functions:
-type serve() :: {erx_serve, own | any}.       % default own
```

* `create/1` returns `{error, quota}` when the principal's domains hold all
  its slots or the name would bind one past its `names`, `{error,
  name_taken}` when a live domain holds the name or another principal has
  bound it, `{error, {limit, Name}}` when a limit exceeds the principal's
  ceiling, `{error, no_memory}` when the principal's budget cannot fund the
  domain, `{error, system_limit}` when domain ids are exhausted or the
  caller's domain is at its `connections`, `{error, bad_identifier}` when
  the name is not an identifier
  ([design-system.md](design-system.md#identifiers)), `{error, {boot,
  Reason}}` when the runtime fails to boot, and `{error, timeout}` when
  `boot_timeout` passes first.
* `release` names a boot script of the boot image's one domain release,
  `bin/<release>.boot` ([design-fiasco.md](design-fiasco.md#the-production-image)),
  whose release file lists the applications the domain boots; the release
  stores each application's files once for every script. The domain
  service binds it: the runtime's init arguments begin with `-boot
  /bin/<release> --`, which nothing in a request sets and which no later
  argument (`-extra`, a final `-S`) can turn into a plain argument that
  leaves init to its default script, so a domain boots only the script its
  request names, as a configured row and a session template boot the one
  their `release @artifact.<name>` names, which the manifest's packer binds
  the same way. On Fiasco the request names the release's run of
  entries by its indexes, `release` and `release_files`, and the script by
  `boot`, and it carries the runtime's own `args`; a request whose `args`
  name `-boot` is refused with `{error, {bad_spec, boot}}`, as the packer
  refuses such a row. The domain library takes the arguments it is given,
  so the system domain's own code calling `erx_domain_lib:create/1`
  directly, which is trusted, names its script itself, and the refusal
  does not cover it.
* `erx_domain:node/1` returns the domain's node name, toward which stock
  calls address it: `spawn_opt/5`, `spawn_request/5`, `erpc`, `rpc`,
  `monitor_node/2`. A missing spawn right, a dead
  domain and a failure in the target reach a spawning caller as ERTS's
  distributed spawn reports them: through the link or monitor the caller
  asked for, and otherwise as a pid that behaves as a dead process.
* `stop/2` is `exit(erx_domain:pid(Domain), Reason)`; it has effect only for
  a holder of the exit right on the domain pid. With `kill` it ends the
  domain pid at once, and the domain service then stops the domain ([Domain
  lifecycle](#domain-lifecycle)).
* `erx:cap/1` returns the facet of that name the domain started with, or
  `undefined` when it holds none; it never waits, since init holds the
  facets before `-eval`, `-s` and `-run`. `erx:caps/0` returns all of
  them by name, for a caller that hands on what the domain holds as a
  whole, as the command shell builds its session's facets
  ([design-shell.md](design-shell.md#interfaces)). `erx:caps/1` returns
  those of one interface, by its number in `abi/services`, from the
  interface numbers the registry keeps (`erx_facets:pids/1`): how the
  system domain, which has no ready answer and so no `erx:granted/1`,
  finds every facet of an interface it holds. Its one consumer is the
  ordered end, which finds each durability facet so
  ([design-system.md](design-system.md#shutting-down)) and asks the
  domain service, through `erx_domain:system_granted/1`, for the names
  of those the manifest grants it, so that one the registry does not
  hold is reported too.
* `erx_domain:grant/4` mints a facet for a running domain, in front of a
  live facet the caller holds, within that facet's scope and `Limits`
  ([Facets](#facets)); `{ok, FacetPid}` means the facet runs and its pid has
  been delivered to the domain, which exported it.
* `introduce/2` makes a connection between two domains whose pids the
  caller's domain holds with `introduce`; `introduce/1` between the
  caller's own domain and one whose pid it holds so. Both return `ok` when
  the connection is up at both ends, `{error, system_limit}` when either
  domain is at its `connections` or cannot fund its side, and `{error,
  badarg}` when the caller does not hold `introduce` on one of the pids,
  which is also the answer for a domain that does not exist, so the call
  reveals nothing. Two domains already joined by a connection that is up
  answer `ok` at once; while their connection is going down, an
  introduction answers `{error, closing}`, since a pair has at most one
  connection, and one whose connection closes before it comes up answers
  `{error, noconnection}`. A caller waits at most ten seconds, then gets
  `{error, timeout}`, as a domain that has not reported ready or never
  answers its `connection_up` would otherwise hold it; the connection is
  left as it is, so a later introduction answers `ok` once it is up. A
  domain ends one of its own connections with
  `erlang:disconnect_node/1`, as a malformed frame would, with
  `noconnection` at both ends; ending its connection to the system domain
  ends the domain.
* `erx:export/3` sets what `Peer` holds on one of the calling domain's own
  names to exactly the rights given, widening or narrowing what it held:
  the owner's act, and the only way a peer comes to hold `link` or `exit`
  on a name other than a child it spawned. With `[]` it leaves the peer
  holding nothing, which is what a peer that was never given the name
  has. What it sets holds on the connection the two domains have, and
  ends with it, as every holder does. It returns `{error, badarg}` for a
  name of another domain, a process that has exited or an inactive
  alias, `{error, noconnection}` for a grant to a `Peer` with no
  connection with the domain (`[]` then answers `ok`), and `{error, system_limit}` when the table is full.
* `erx:exports/1` lists what the calling domain has exported one of its own
  names toward, and is how a service checks that a peer holds a name before
  it acts on the peer's word about it.
* `erx:owner/1` returns the id of the domain that owns a pid, reference or
  port, its creation (D1), local names included. It is how an owner of a
  protocol checks that a name in a message from another domain belongs to
  the message's origin `D`.
* `erx:call_from(D, From, Owner)` is that check for a call:
  `{'$gen_call', From, Req}` in `D`'s envelope is `D`'s own when `From`
  is a caller and a reply alias that `Owner`, `erx:owner/1` or the owner
  function of the caller's export-table module, gives `D` for both, so no
  reply goes to a third domain. A facet, a session's line among them
  ([design-system.md](design-system.md#a-sessions-lines)), asks it of
  each call it takes.
* `{erx_serve, any}` starts a `gen_server` or `gen_statem` that serves
  other domains: it takes their calls and casts as its own domain's, a
  call only when every name its reply goes to is of the caller's domain
  ([The peer](#the-peer)), and `erx:owner(element(1, From))` in
  `handle_call` names that domain. With `own`, the default, other
  domains' calls and casts reach `handle_info` or the info event in their
  envelopes. The option exists in every domain, and outside erXos stock
  OTP ignores it as an unknown option.

A facet implements the `erx_facet` behaviour, which sets its process's
request limit for messages from other domains to the grant's
`max_request` and its heap limit as the grant says, and takes its grantee
from the grant it is minted with. Before it calls `admit/3`, the behaviour sorts what arrives by its tag
first, takes the replies to its own forwards and the messages that signals
make, accounts the reductions each forward's reply reports, enforces the
grant's limit in flight and the grantee's share, and makes the origin check
of [Facets](#facets); it forwards each request `admit/3` admits itself,
tagged with a fresh alias:

```erlang
-callback init(Grant :: map()) -> {ok, State :: term()}.
-callback admit(Request :: term(), From :: pid(), State :: term()) ->
              {forward, Service :: pid(), Request1 :: term(), State1 :: term()}
            | {reply, Reply :: term(), State1 :: term()}
            | {refuse, Reason :: term(), State1 :: term()}.
```

### Interaction with other subsystems

| Subsystem | Interaction |
| --- | --- |
| Kernel | memory objects for the sides of connections, charged to child budgets of their readers' outer budgets, one per connection, mapped writable by their writer and read-only by their reader; IRQ objects as bells, bound to groups and taken from each group's ready list; `erx_space_stop`, the fault gate and exit records for domain ends, the sub-spaces below a domain's space stopping with it ([design-kernel.md](design-kernel.md)) |
| Scheduler | every runtime validates, decodes and queues on its own grant; a facet runs on its domain's grant, capped by policy; wake-ups between domains are IRQ objects on groups ([design-scheduler.md](design-scheduler.md#park-and-wake), [design-scheduler.md](design-scheduler.md#service-work)) |
| Runtimes | every domain is a node, its creation its domain id; the peer in ERTS, with stock distribution, `erx_dist` as the carrier and one distribution entry per peer node whose controller is a port on the `erx_lane` driver, and `liberx`'s lane writer and funnel in a native domain implement the domain side; the funnel is one `liberx` library ([design-runtime.md](design-runtime.md#connections-in-erts)) |
| System domain | the domain library builds and ends domains and connections and serves every domain's fault gate; the domain service, principals and facets are Erlang in the system domain ([design-system.md](design-system.md#the-domain-library)) |
| Programs and pipes | a program's channel and a pipe's ring use the lane's layout between a session and its sub-spaces; the session's handler is the only party a program speaks to ([design-programs.md](design-programs.md#the-channel), [design-pipes.md](design-pipes.md#the-ring)) |
| Live machine | domain agents answer inspection; each runtime's connection counters are read through its agent; `erx:trace/1` with the `frames` flag traces a domain's own frames ([design-live.md](design-live.md)) |

## Compatibility and migration

Inside one domain, OTP applications run unmodified, and code compiled by
the host's OTP 29.1.2 `erlc` loads in every domain. Across domains, a
process sees every other domain as another node, reached through a
connection the system domain made: `node/0,1`, `nodes/0,1`,
`erlang:is_alive/0`, `erlang:system_info(creation)`, `monitor_node/2`,
`net_kernel:monitor_nodes/1` and `erlang:disconnect_node/1` behave as on
stock nodes, and `erpc` and `rpc` wherever the caller may spawn in the
target domain. One difference is in how identity looks, the text of a pid;
one is in naming, since registered names, and with them `global`, `pg` and
the `rpc` calls that address `rex`, stay within each domain; one is in
liveness, since no tick supervises a connection; the others follow from
authority, which a stock node does not have, and from the limits each
receiver sets. They form this closed list, each with a test. They describe
the machine from inside; toward other machines an exposed domain behaves
as a stock node does ([An exposed
domain](#domain-ids-pids-and-references)):

| Behaviour | Across domains |
| --- | --- |
| A pid's, reference's or port's text | `<D.N.S>`, `#Ref<D.a.b.c.d>` and `#Port<D.N>` with the owner's domain id, local ones included, where stock ERTS prints 0 for its own node and an index of the node name for another; `list_to_pid/1` and its kin read `D` the same way, and a `D` that is neither the domain's own nor a connected domain's is `badarg` |
| `net_kernel:connect_node/1`, and a send, link, monitor or spawn toward a node of the machine the domain has no connection with | asks the system domain for an introduction, which it makes for a domain the caller may load code into ([design-root-session.md](design-root-session.md#connections-on-demand-the-carrier-asks)); otherwise fails as toward a node that cannot be reached: only the system domain makes connections, by introduction; no cookie or handshake plays a part |
| A pid, reference or alias of another domain | carries no authority of its own: one the owning domain never exported toward the holder's domain behaves as a dead process |
| A pid a third domain passed on | behaves as a dead process until its own domain hands it out or exports it |
| A pid, reference or alias of another machine in a frame to another domain | the frame is malformed and ends the connection; an exposed domain stands a local process in for a remote one ([An exposed domain](#domain-ids-pids-and-references)) |
| `process_info/2`, `is_process_alive/1`, `suspend_process/1`, `garbage_collect/1`, `register/2`, `erlang:trace/3` on another domain's pid | `badarg`, as for a pid of another node, in every domain the system domain included |
| Registered names | per domain: `{Name, Node} ! Msg` toward another domain is dropped and counted in the sender's runtime, as a message to a name not registered there, and `monitor(process, {Name, Node})` gets `DOWN` with `noproc` at once, or `noconnection` toward a domain whose connection is not up, as stock answers for a node it cannot reach; `global` and `pg` therefore span no two domains |
| A message from another domain, to a pid or to an alias, one sent through a monitor's alias or by `erlang:send_after/3` included | arrives as `{erx_origin, D, Msg}`, `D` the sender's domain; a tuple built to look like the envelope arrives wrapped once more; `gen` takes call replies in their envelopes, so calls, `send_request/2`, `erpc` and `rpc` return what they return on stock; io sends no request or reply to another domain of this machine on its own, since every group leader there is of its own domain, and an io message sent explicitly to another domain arrives enveloped, which no stock io server or client accepts ([The peer](#the-peer)) |
| `gen_server:call/2,3`, `gen_statem:call/2,3` and their `send_request/2` toward a server of another domain not started with `{erx_serve, any}` | exits with `{timeout, _}` after its timeout, and with `infinity` waits until the server ends; the server gets the request, and a `cast/2`, in its envelope in `handle_info` or as an info event; supervisors are never served, so `supervisor:which_children/1` and its kin time out the same way |
| A call to a served server whose `From` names a process or alias of a domain other than the caller's | dropped by the server; the call times out |
| `sys:get_state/1`, `sys:replace_state/2`, `sys:suspend/1`, `sys:change_code/4`, `sys:install/2`, `sys:terminate/2` and every other `sys` call toward a process of another domain, `gen_server:stop/1,3`, `gen_statem:stop/1,3` and `proc_lib:stop/1,3` among them | exits with `{timeout, _}`, or `stop` with `timeout`, after its timeout, and with the `infinity` of `stop/1` waits until the process ends; the target takes the request as an unknown message and runs on, its state unchanged |
| `gen_event:call/3,4`, `sync_notify/2`, `add_handler/3`, `which_handlers/1` and the manager's other calls toward a manager of another domain | time out as above, or with `infinity`, as `add_handler/3` waits, wait until the manager ends; `notify/2` reaches the handlers' `handle_info` in its envelope |
| A process spawned into another domain, by `spawn/4`, `spawn_request`, `erpc` or `rpc` | its group leader is that domain's `init`, which relays io to the domain's `user`, never the caller's group leader; so `erpc:call(N, io, format, ...)` and `rpc:call(N, io, format, ...)` print on `N`'s own standard output, not the caller's, and a shell started on another domain's node, `-remsh` style, does not work. stock `rpc` already runs a call under the target node's `user`, or a proxy for it, when a caller with no io server of its own, a hidden C node, asks for that (`otp/lib/kernel/src/rpc.erl:260-270`, `325-335`) |
| An io request to an io server of another domain, its pid handed across | the server takes the request as an unknown message, and the caller waits until the server ends |
| `rpc:call/4,5`, `rpc:cast/4`, `rpc:multicall`, `rpc:async_call/4` and `erpc` | work through `spawn_request` wherever the caller's domain may spawn in the target, and fail as such a spawn does elsewhere |
| `net_adm:ping/1` toward a node of the machine | answers from `nodes()` after `net_kernel:connect_node/1`: `pong` for `node()` and every connected domain, the one just introduced included, `pang` for any other, with no call to the peer and no disconnect, since a connection exists only by introduction (edit 28 of [design-runtime.md](design-runtime.md#the-edits-outside-syserxos)); `pong` says the two are connected, not that the caller may spawn there; `erlang:disconnect_node/1` of the system domain's node keeps its meaning, and the domain's system connection ends and with it the domain |
| `rpc:block_call/4,5`, `rpc:abcast/2,3`, `rpc:sbcast/2,3`, `rpc:server_call/4` and `rpc:multi_server_call/2,3` toward another domain | each sends to a registered name (`rex` or the caller's), which never crosses: `block_call` returns `{badrpc, {'EXIT', {noproc, _}}}`; `abcast` writes no frame; `sbcast` and `multi_server_call` list the domain among the bad nodes; `server_call` returns `{error, nodedown}` |
| `net_ticktime` and tick supervision | no tick supervises a connection between domains: a peer silent past `net_ticktime`, or starved of CPU that long, stays connected, and no connection ends with `net_tick_timeout` |
| A link, monitor or pending spawn toward a process of a domain that dies | fires, or fails the spawn, with `{domain_down, D, Info}` instead of `noconnection` (edit 56 of [design-runtime.md](design-runtime.md#the-edits-outside-syserxos)) |
| A link or monitor to a process of a domain the holder has no connection with, or that has died | fires with `noconnection`, as toward a node that cannot be reached |
| A link or monitor of a process of another domain that was never exported to the holder, or a link to one exported without `link` that holds no link with the holder | an exit or `DOWN` with reason `noproc` from the target's runtime, as for a process that does not exist |
| `exit/2` on a process of another domain exported to the caller without `exit` | no effect, as on a process that does not exist |
| An exit reason longer than the receiver's `max_frame` or past its `max_message_heap` | `{erx_reason_too_large, Bytes}` |
| An exit reason the system domain cannot decode without creating an atom | system-domain processes see `{erx_foreign_reason, Bin}`; so `erpc:call/4,5` from the system domain into a domain whose result names such an atom exits with `{signal, {erx_foreign_reason, Bin}}`, and `rpc:call/4,5` returns `{badrpc, {'EXIT', {erx_foreign_reason, Bin}}}`, since `erpc` returns a result as its process's exit reason (`otp/lib/kernel/src/erpc.erl:1263-1265`, `1376-1393`); calls into other domains are made from a session ([design-root-session.md](design-root-session.md)) |
| A message to a system-domain process carrying an atom it lacks, a fun or an export | dropped and counted, as ERTS drops a distribution message whose term does not decode; so a `gen` call from the system domain whose reply carries one waits out its timeout |
| A message whose decoding would create atoms, funs or exports beyond the receiving domain's `foreign_atoms` count, in all or for the sender's lane | dropped at `receive` and counted |
| A message carrying pids of the sender's domain | each the receiver does not yet hold is exported toward it with `send`, which covers messages and monitors; `link` and `exit` on it need an explicit export by its owner, where stock Erlang lets a process link to and exit any pid it knows; pids of other domains in it stay data |
| A pid or alias of the sender's domain beyond the sender's `exports` | travels, and behaves at the receiver as a dead process; `erx:export/3` returns `{error, system_limit}` |
| `group_leader(GL, Pid)` with `GL` or `Pid` of another domain | `badarg` in the caller's runtime, whatever it holds, and no frame is written: no group leader crosses a domain |
| A spawn, `erpc` call or `rpc` call into a domain that has not exported `spawn` to the caller's domain, the system domain among them, which exports it to none | fails with `noconnection`, as a spawn into a domain that has died; `rpc:call/4` returns `{badrpc, nodedown}`; no child runs. A domain exports `spawn` to the system domain, to its creator, and to each domain whose code facet may load code into it, and its own code may export it to others ([design-root-session.md](design-root-session.md#spawn-follows-load-authority)) |
| A spawn into a domain whose export table is full | fails with `system_limit`, and no child runs |
| A spawn request the target leaves unanswered | waits, as at a connected node that does not answer; the caller's timeout is `spawn_request/5`'s monitor or `spawn_request_abandon/1` |
| A message larger than `ERX_FRAME_MAX` | the send fails with `system_limit`; larger data goes in chunks or through a memory object |
| A message larger than the receiver's `max_frame` or `max_message_heap` | dropped, as for a dead process, and counted on the receiver |
| A message to a facet past its grant's `max_request` | dropped before it is decoded, and counted |
| A term nested more than the receiver's `funnel_depth` levels outside tail positions | dropped and counted |
| A malformed frame, position or term from a peer | the connection goes down: every link and monitor between the two domains fires with `noconnection`, and the peer's later frames are lost |
| Sequential-trace tokens | stripped at the boundary; a traced process's cross-domain sends arrive untraced |
| A priority message (`erlang:send/3` with `priority`) to another domain | arrives as an ordinary message |
| An exit signal to an alias of another domain's process | no effect |
| A NIF resource, ETS table or prepared-code reference that leaves its domain | a plain reference, even when it returns |
| A sender whose lane to a domain is full | suspended as for a busy connection once its entry's queue exceeds the busy limit, until the receiver drains; senders to other domains carry on |
| `erlang:send/3` with `nosuspend` | returns `nosuspend` when the destination domain is busy for the sender; with `notify` as well, an erXos option, the sender then receives `{erx_lane_ready, Node}` once the queue stops being busy or the connection ends |
| What a runtime holds because of another domain, its links and monitors and the signals queued for it without a sender, past `peer_held` for the connection or `peer_held_total` in all | a link or monitor beyond `peer_held` is answered at once with an exit or `DOWN` with reason `system_limit`; a signal that does not fit, or the total passed, ends a connection: links and monitors between the two domains fire with `noconnection` |
| A message from the system domain to a domain whose lane from it is full past `system_queue` | dropped and counted on the receiver; no system process suspends |
| Any other signal from the system domain to such a domain | the connection ends, and with it the domain |
| A fun from another domain | travels, and runs if the receiving domain has its module loaded, as between nodes |

The lane, record and frame layouts are part of the ABI: the kernel and
every runtime come from one tree, and the domain library refuses a
runtime image built for another ABI version
([design-kernel.md](design-kernel.md#image-manifests)), so a mismatch
fails loudly and a frame carries no version field. Nothing in this
document persists across a boot: export tables, connections and domain
ids live as long as the machine runs.

## Failure handling, diagnostics and debuggability

| Failure | Detection | What remains | Who cleans up | What the user sees |
| --- | --- | --- | --- | --- |
| A malformed frame, position or term from a peer | the receiver's funnel, or its semantic stage at `receive` | messages the funnel had already queued stay; the lane's rest is lost | the receiver ends the connection; the domain service tells the peer and deletes the connection | `noconnection` on every link and monitor between the two domains; a diagnostic with the reason code, logged once per reason; a counter on the receiver |
| A frame over the receiver's `max_frame`, `max_message_heap`, `funnel_depth` or a facet's `max_request` | the funnel | nothing | the funnel | the message is dropped, an exit delivered as `{erx_reason_too_large, Bytes}`, or a spawn answered with `system_limit`; a counter |
| A frame to a dead or unexported process | the funnel's authority step, or the target's runtime | nothing | the target's runtime | messages and exit signals vanish; links and monitors get `noproc` from the target's runtime, as for a dead remote process |
| A frame to a domain that has died | the connection down that follows the death | nothing: the lane is deleted with the connection | the domain service | links and monitors fire with `{domain_down, D, Info}` when the end arrives, or `noconnection` toward a domain already gone |
| A receiver slow to drain | the lane's room | frames waiting in the sender's runtime, in its own memory | the sender's runtime, as room returns | processes sending there are suspended, as for a busy connection |
| A receiver that never drains | nothing: it holds back only its own senders | its senders' queues, in their own memory, up to each entry's busy limit, and in the system domain up to `system_queue` | nobody; the senders' processes wait or use `nosuspend`, and the system domain drops a message it cannot queue and ends the connection, and so the domain, for any other signal | suspended senders; a counter on the system domain |
| What a runtime holds for another domain past `peer_held` or `peer_held_total` | the runtime | nothing: the ended connection's queue is discarded | both runtimes, at the connection down | links and monitors between the two domains fire with `noconnection` |
| An export refused by `exports` | the runtime | the name travels; no entry | nobody | the name behaves as a dead process at the peer; `erx:export/3` returns `{error, system_limit}`; a counter |
| A domain halts, crashes or faults | the fault gate the domain library serves | the domain's crash area, until the system domain has read the dump | the domain service: connections down, the domain pid ended, the domain destroyed | links and monitors fire with `{domain_down, D, Info}`; the domain pid exits with the detail |
| A party that never answers `connection_down` | the domain service, which holds the connection closing | the connection's objects, charged as before, counted against the party's `connections`, and the dead domain's outer budget as its remains; not the dead domain, which is retired and, if configured, restarted | the domain service, once the party unmaps or ends | the inspector shows the connection closing and the party that holds it |
| An introduction's plan fails | the domain library | nothing: the plan is undone | the domain library | `create/1` or `introduce/2` returns an error |
| Domain boot fails or times out | the domain service | the domain, stopping | the domain service | `create/1` returns `{error, {boot, Reason}}` or `{error, timeout}` |

Every domain's inspector record shows its connection counters: for each
connection, frames and bytes sent and received, drops by reason (unexported
target, over a limit, foreign atom), dead-process answers, rings sent and
taken, and the connection's state; and for the domain, connections made and
ended with their reasons, and exports held and refused. `erx:trace/1` with
the `frames` flag shows every cross-domain signal a domain sends or
receives, as `{frame, From, To, Operation, Bytes}`, from the domain's own
runtime, which is the only party that sees them.

## Security

**Trust boundaries.**

| Boundary | Input | Validated by |
| --- | --- | --- |
| peer to receiver | the peer's ring header, data area and reader page | the funnel: positions against the receiver's own copies and the system domain's sizes; one copy of each record into private memory; header arithmetic; the positive grammar; the target rule; the sender rule against the lane; the export table; decoded size |
| peer to receiver | its bell | nothing to validate: a ring puts the bell's label on the receiver's ready list once, however often it is rung, and the receiver's look at the connection finds nothing or finds frames it would have drained anyway |
| peer to receiver | the positions it says it waits for, `need` and `wake` | nothing: a value is compared, never used as an address or a length; a wrong one costs at most one needless ring per crossing |
| system domain to runtime | `connection_up` and `connection_down`, the boot information | the runtime trusts its creator, which built its space and holds its budget; a message of that shape on any other lane is ignored |
| domain to system domain | frames | the system domain's funnel with the system grammar, safe decode, facets' admission, each facet's `max_request`, `max_heap_size` and share of reductions |
| client to a system service | request data | the facet's generated admission: the lane against the grantee, the operation schema, the scope, the rates; handles minted only from the facet's scope |
| sub-space to its domain | whatever its creator shares with it, its channel and its faults | its creator, which built it and serves its fault gate; no lane is ever written for a sub-space |

**Properties that hold by construction.** A pid names its owner, and
owners are never reused (D1). A node name of the machine names one live
domain and is reached only through its lane, so neither another domain nor
another machine can stand in for it (D2). Who may signal a domain's
processes depends on the kernel, which keeps every other domain's hands
off the domain's memory, and on the domain's own runtime, which alone
writes the export table and alone reads the lanes, and on nothing else:
every domain's isolation, memory, CPU and messages alike, depends on the
kernel and itself. A domain cannot tell an unexported process from a dead
one: the funnel consults neither a process's liveness nor anything the
frame says (step 5), the target's runtime answers an unauthorised link or
monitor exactly as for a process that does not exist, and the signals that
need no right produce nothing the sender can observe. Authority never
grows in transit: an export is written only by the name's owner, with
rights only the owner sets, a name handed out in a frame carries `send`
alone, and a name passed on by a third party conveys nothing (D4). The
system domain's atom table never grows from another domain's input (D5). A
domain speaks only for its own processes, because the lane says who it is
(D6). No process acts on a message from another domain that the owner of
its protocol did not admit, because every such message arrives in its
envelope and only a protocol's owner takes the envelope off (D18): a
peer that holds `send` on a process cannot make `sys`, a supervisor or a
server that does not serve other domains act for it. Stopping a domain needs
nothing from it (D7). Every page a domain
shares with a peer has one writer, is paid for by its reader, or on a
domain's system connection by the domain, and can be deleted by neither
(D16). The funnel never recurses: it walks terms with an explicit stack in
the receiver's memory, and its structural work is linear in the frame's
length; ERTS's decoder, which completes acceptance of pending encoded
terms, is iterative apart from one nested call for each integer field of
`NEW_FUN_EXT` and `EXPORT_EXT`, which the grammar fixes as integers.

**What a hostile peer can do, and what it costs.** A hostile peer holds a
connection with the receiver, so it was introduced by the system domain's
policy. It can:

* write any bytes into its ring: the receiver spends CPU validating them,
  bounded by its own drain rate and allowance per step, and a malformed
  record ends the connection at the first bad byte, after which the peer
  costs nothing;
* flood frames at processes the receiver exported to it: each is queued
  encoded on its target until the target's queue quota pauses the lane,
  after which the peer waits on its full lane, or, for a target without a
  quota, until the target's `max_heap_size`, with shared binaries counted,
  ends it, which is OTP's own answer to a process that does not keep up;
  the receiver's drain spends what one funnel step costs per frame, and
  the peer waits whenever the lane is full;
* ring its peer's bell without pause: each ring costs the hostile peer a
  kernel call and the receiver at most one wake per wait, since triggers
  coalesce;
* publish wait positions it does not wait for: at most one needless ring per
  crossing, a kernel call of the receiver's that never waits;
* never drain the lane the receiver writes: the receiver's senders to it
  wait or take `nosuspend`, and no one else notices;
* never unmap after `connection_down`: the connection's objects stay as
  they were charged and count against the peer's own `connections`, so
  what it keeps of another's memory is bounded by its own quota, and the
  inspector shows it;
* message and monitor the receiver's processes whose names the receiver
  handed it in frames, each message arriving in its envelope, and call
  those of them that are servers started to serve other domains;
* lie about its own processes' deaths and exits, which it could cause anyway
  (D6), and rewrite its published bytes while they are copied, which changes
  only its own frames.

It cannot: name another domain's process as a sender or a target; reach a
process the receiver never exported toward it, or learn whether one exists;
link to or kill a process whose name it was only handed in a frame, a
server that answered its call included, unless the receiver exported that
right or the peer spawned the process; set the group leader of any process
of another domain, or make its own process the group leader of one, a
child it spawned included;
terminate, suspend, read the state of or replace the state of any process
through `sys`, or change its code; call a server not started to serve
other domains, or make a served one reply to a name of another domain;
widen a right; make the receiver pay for any page, since the receiver paid
only for the lane it chose to read; make the receiver fault, since it holds
no delete right and writes no page the receiver executes or trusts without a
copy; or make the receiver's decoder see a tag outside the grammar.

**What a hostile runtime costs its peers.** Each peer paid for the lane it
reads from the hostile domain, sized by the peer's own `lane`; each peer
holds, for the hostile domain's processes, at most `peer_held`; each peer's
processes hold what their own `max_heap_size` allows; the system domain
holds for it at most the sum of [Flow control](#flow-control) and spends
on its requests at most its facets' shares; and each peer spends on the
hostile domain's frames at most its own drain rate. A hostile system
domain is the trusted base, as the kernel is.

**Information leaks.**

* A domain learns the node names and ids of the domains it has
  connections with, which it must, and nothing about domains it is not.
  A name refused as taken at creation tells a principal that some
  principal has bound it in this boot.
* A lane's positions reveal that a peer is slow, to a domain already allowed
  to send to it.
* `{erx_foreign_reason, Bin}` exposes only what the exiting process put in
  its reason.
* A domain can learn whether an atom exists in the system domain. Atoms are
  names, not secrets; this is accepted.
* A link or monitor of an unexported process tells the target's runtime that
  the sender knows the pid of one of its processes, and gives it the sending
  process's pid, which it can answer and nothing more.
* References are unguessable
  ([design-runtime.md](design-runtime.md#unguessable-references)), so a
  domain that can send to a process cannot forge a reply to a call that
  process made elsewhere without having been given its reference.

**Residual risks accepted.**

* **A defect in ERTS's decoder** that a well-formed frame reaches
  compromises the receiving domain, or the system domain if it is the
  receiver. The funnel's positive grammar admits only the listed encodings
  before any decoder sees them, the funnel and the decoder are fuzzed
  together, and the funnel is checked against `binary_to_term/1`.
* **A defect in a system service or its facet** acts with the system
  domain's authority. Facets confine every grant, mint handles only from
  their scope, and are tested with hostile clients. A service that passes
  another domain's message on to a facet as its own sends it without an
  envelope, as a request of the system domain, so relaying a message
  unchanged is such a defect.
* **Handing out a pid exports it for sending.** A domain that puts one of
  its pids in a message gives the receiver `send` on it, so the receiver
  can message and monitor the process until it exits, and pass the name on
  to no effect; a domain that wants a name back uses an alias.
* **A receiver that stops draining suspends the processes that send to it**,
  a server's replies to it included, as a busy distribution connection does
  in stock ERTS. Only the lane to that receiver is affected; a service
  shared by distrusting domains replies through facets or with `nosuspend`.
* **A peer can fill a process's queue** until the process's own
  `max_heap_size` ends it, if the process never takes its messages and has
  no queue quota; a domain that admits distrusting peers sets
  `-erx queue_quota` or its processes' limits, as a node that admits
  distrusting nodes must. A process at its quota pauses instead the lane
  its domain reads from that peer, and only that lane: the peer's frames
  to the domain's other processes wait behind it until the process takes
  its messages, while the peer's traffic to every other domain, and every
  other peer's to this one, flows on ([Flow control](#flow-control)).
* **Side channels**: speculative execution between domains sharing a CPU,
  and the timing of a receiver's runs, which reveals that it received
  something.

## Verification and testing

Every check is paired with a seeded failure, a mutation of the code under
test kept beside the test that the check must catch, so a check that
passes proves the code it covers ran. Build checks have a negative fixture
for the same reason. The invariants table names how each invariant is
checked; the seeded failures this section names are those that guard a property
subtle enough to pass unnoticed.

**Host tests**, unit and property tests under ASan and UBSan, cover the
pure parts: the lane's position checks against every out-of-range and
overflowing `wpos` and `rpos`; record and frame header arithmetic; a
record read as it is published, cut at every 16-byte boundary and across
the data area's end, against the same record published whole; the
grammars, the target rule and the sender rule; the decoded-size
computation against ERTS's own size pass; `erx_funnel_check` as a pure
function, each row of its verdict table driven with and without the
right it names; the export table's three writers and every end of a
holder, OTP's alias deactivation modes included; the busy rule and the
system domain's drop and end at `system_queue`; `peer_held`; and the
control table's reader, `erx_lane_ctl_take`. Seeded failure: a control
reader that takes every change of `seq` as one record, under which a
slot written twice before the reader looks goes uncounted.

**Exhaustive exploration.** The lane, the connection's lifetime and
cross-domain links and monitors are pure state machines in `liberx`'s
functional core, explored on the host against independent expected
outcomes, and an independent TLA+/TLC model checks the connection's
lifetime and ordering contract, with every invariant mapped to concrete
implementation checks under
[Protocol verification](design-verification.md). The lane model checks
that no wait is lost, that a record read in parts equals the record
written, that `rpos` never passes `wpos`, and that a party rings only
when its store crossed the published position. The connection model
(a peer that ends, then a later domain of its name introduced to the same
domain) checks D9, D16 and D17 and the control table's rules: every frame
the dead peer published is delivered and nothing after its
`{domain_down, D, Info}`, no object is deleted while a live party that
has not answered maps it, every connection whose parties have let go is
deleted, at most one control record per peer name is outstanding, no
slot is rewritten while its record is unanswered, and the later
`connection_up` never arrives while the entry for the name is up. Seeded
failures: a domain service that sends `connection_down` before the answer
to `connection_up`, under which two records about one peer name are
outstanding; and a finish that reads the write position again after it
starts, under which a live peer's later frame is delivered after the
`connection_down`. The three-domain model checks that every answer about
a process arrives after everything that process sent first.

**Weak memory.** The two wake handshakes and the two publications (a
record before its release store of `wpos`; the consumer's loads before
its release store of `rpos`) are litmus tests checked with herd7 under
the memory model of each architecture erXos runs on, AArch64's first,
and the first publication under RC11 as well; the second publication's relaxed
form is load buffering, which RC11 forbids, so it is checked under each
architecture's model alone. A control slot's publication has the first
publication's shape and is checked by it. Seeded failures: each handshake
without its fences, and each publication with its acquire load made
relaxed, must fail, the latter by showing a stale or overwritten byte.
`make check-litmus` runs them (`test/litmus/`). A host test under
ThreadSanitizer runs a producer and a consumer over one lane while a
third thread rewrites the producer's pages, and checks that the
consumer's copies are whole or refused and that no read races a write;
another rings one connection's bell from every executor of a domain at
once.

**Oracles.** Every payload the complete two-stage funnel accepts decodes
with `binary_to_term(Bin, [used])` to the same term from its unchanged
bytes and uses exactly its length; the corpus includes pid and reference
map keys, compound keys, duplicate keys encoded differently, deep maps
and records at every part boundary of a lane, and structural acceptance
alone never counts as success. Native semantic acceptance and refusal are
compared case by case with the pinned OTP. A scenario suite of sends,
links, monitors, exits with every reason shape, spawns with link and
monitor, aliases and unlink races runs between two domains
on erXos and between two stock OTP 29.1.2 nodes on the host; every
difference outside the compatibility table is a bug. The oracle run
records, case by case, the cases of OTP's `gen_server`, `gen_statem`,
`gen_event`, `sys`, `supervisor`, `proc_lib` and `io` suites that cross
nodes and differ, each tied to its row of the compatibility table; the
list comes from the run, not from this document.

**Fuzz targets** (`make check-fuzz`): the funnel over valid frames and
their mutations, fed whole and in parts at random boundaries, checking
that each verdict is one of the table's and that budgets return to their
baselines; the lane reader over mutated ring headers, record headers,
reader pages and control-table entries; `liberx`'s `erx_etf` decoder; the
system domain's safe decode, checking that its atom count never changes;
and the facets' generated admission over mutated requests.

**Hostile runtimes** under QEMU, with HVF, are native test domains that
hold a connection with the domain under test and attack it: floods at a
facet, at a process that never reads and at many destinations, and
records whose bytes trickle in on many connections (the receiver holds
within each target's quota plus one frame, its `max_heap_size` where it
has no quota, and its budget, and an innocent peer's latency holds);
casts up to a process's quota while that process calls the hostile
domain; forged senders, pids, aliases, references, domain ids, link
exits, `DOWN`s, unlinks and spawn replies; names never exported or passed
on by a third domain (answered as a dead process, in order and with a
dead process's timing); out-of-range positions, bad headers, unknown
tags, duplicate map keys and frames past every limit; pages rewritten
while read; bells rung without pause from every CPU while another domain
ends (the end is handled within a bounded number of the receiver's
steps, and each ring costs the receiver at most one look), and wake
positions published but never waited for; a lane never
drained (senders suspend at the busy limit, `nosuspend` and `notify`
behave as specified, no system process suspends, and every
connection-control record still arrives); answers of the connection
protocol for others' connections or out of turn; an ignored
`connection_down` (the connection stays closing, counted against the
hostile domain, while the dead domain is retired and restarts) and
mappings kept after `connection_unmapped` (a fault in its own domain);
links and monitors until `peer_held` and `peer_held_total` end its own
connection and no innocent one; oversized and costly facet requests from
many domains (each facet within its heap limit and the grantee's share,
and the system domain within [Flow control](#flow-control)'s sum per
admitted domain); links and exits on pids handed out in replies;
`GROUP_LEADER` frames, which end the writer's own connection; `sys` requests and calls to unserved servers;
`net_kernel` and `erx_dist` control messages; forged envelopes; and
spawns into domains that do not export `spawn`, whose table is full, or
that never answer. Seeded failures:

* a funnel that ignores the queue quota, under which a facet's undecoded
  bytes pass its bound before its next collection;
* a runtime that waits at its quota without decoding, under which a call
  whose reply comes behind the casts times out;
* edit 16 delivering raw, under which the first `sys` `terminate` ends its
  target (D18);
* a served unwrap without the check of `From`, under which a third
  domain's process receives the reply.

**Between ERTS domains under QEMU**, each with its seeded failure:

* the control table: a domain whose lane from the system domain is
  paused at a queue quota still gets every connection-control record,
  from the domain pid in the system domain's envelope (seeded: a domain
  pid that sends records as ordinary messages, which then never arrive);
  a system process other than the domain pid that calls the control
  command gets `badarg` and no slot changes (seeded: a lane driver
  without its caller check, under which the stray call writes a slot);
* origins: messages to a pid and to an alias from another domain arrive
  wrapped (seeded: an edit 16 that skips alias targets); a server started
  with `{erx_serve, any}` answers calls and `send_request/2`, and one
  without leaves the call unanswered (seeded: a `gen` without its
  wrapped-reply clause, under which every call times out); a process
  spawned into another domain uses a file handed across; the
  `system_domain` suite's `group_leader_cross` checkpoint spawns
  `erx_echo_test:group_leader_of/1` into the `erts` domain from the
  system domain, gets `badarg` from `group_leader(self(), Child)`, and
  the child reports that its group leader is `erts`'s own `init` at its
  start and after (seeded: a `dist.c` that keeps the request's group
  leader, under which the child reports the system domain's node); it
  then asks a process of the system domain, through
  `erts_internal:group_leader/3`, to take the `erts` child as its leader,
  and gets `badarg` with the leader unchanged (seeded: an
  `erts_set_group_leader` without its check, under which the answer is
  `true` and the leader is the child); the
  funnel check's `test_a_group_leader_change_is_outside_the_grammar`
  finds `GROUP_LEADER` (7) malformed (seeded: a funnel with
  `GROUP_LEADER` in its grammar, which delivers it); the source check on
  OTP's modules fails on a seeded extra module that matches the envelope,
  and `test_an_io_reply_unwrap_fails` finds an io reply unwrap in
  `io.erl` an unlisted site (seeded: `io` listed as an unwrap owner,
  under which it passes);
* node identity: `node()`, `nodes()`, `monitor_node/2` and
  `net_kernel:monitor_nodes/1` track introductions and ends, and
  `net_kernel:connect_node/1` toward an unconnected domain the caller
  may not load code into returns `false` (seeded: a carrier whose
  setup reports success); a monitor of a remote
  process fires with its exit reason while the connection stays up
  (seeded: the flag set without `DIST_MONITOR_NAME`, under which it fires
  only when the connection ends); a later domain of an ended domain's
  name gets a new creation, and frames, monitors and links of the ended
  domain's pids get dead-process answers from the asker's own runtime
  (seeded: a target rule that requires the receiver's creation, and a
  runtime that sends the monitor, each of which ends the connection); a
  name taken or past `names` is refused with the atom count unchanged
  (seeded: a domain service that makes the atom before its quota check);
  operations on registered names of another domain leave no frame and
  give the compatibility table's answers (seeded: a peer that writes the
  `REG_SEND`, under which a correct sender's connection ends, and a
  sender without the drop of registered-name operations, under which
  `block_call`'s request reaches the lane and the receiving funnel ends
  the mutated sender's own connection);
  `net_adm:ping/1` answers from `nodes()` (seeded: stock `ping/1`, under
  which the ping of the system domain's node returns `pang` and ends the
  domain); pid text carries each pid's own domain id (seeded: the stock
  channel-number printing, and printing the distribution entry's
  creation); a domain starved of CPU for twice `net_ticktime` keeps its
  connections (seeded: an `erx_dist` that acts on `net_kernel`'s ticks as
  `dist_util` does, under which the starved domain is stopped);
* connections: a created domain gets exactly two connections and no
  `DESTROY` on their objects; an introduction without `introduce` on both
  domain pids, or naming a domain that does not exist, is refused with
  `badarg` (seeded: a domain service that checks `send`); a disconnect and
  a malformed frame end a connection alike; ending the system connection
  ends the domain; a reintroduced pair gets fresh, empty lanes;
* the connection protocol: a domain whose init delays its ready report
  gets its creator's spawn once it has reported and mapped (seeded: a
  domain service that hands the domain pid the record before the report,
  under which the spawn never runs); a peer handed the domain pid or the
  agent's pid that sends them connection-protocol messages is dropped and
  counted (seeded: a domain pid, and an agent, without its origin check,
  under which the connection goes down);
* domain pids: a `kill`, a supervisor's brutal kill or a fault of a domain
  pid stops its domain, and a holder without the exit right cannot.

**Hostile clients** of each system service name pids they do not hold and
reply targets in other domains, and expect refusals, no answer toward
another domain, and other clients served on time; the cases follow the
facet rules of [Facets](#facets) and [Authority](#authority), among them
a domain that a grantee introduced to its facet asking, with `From` set
to the grantee's pid and alias, for an exit signal the grantee holds the
right for (the facet never receives it, or drops it as not from its
grantee); and a callback that reaches an authority-consuming effect
without a handle fails the build check.

**Soak, transcripts and determinism.** A million cross-domain
`gen_server` calls, from short-lived and long-lived callers with a tenth
timing out, against callees that hand their pid out once and exit, leave
the export table at its live names (D13). Transcript tests cover a
domain's lifecycle from the shell, a spawn with a link into a domain that
then crashes, and a domain that ends with sub-spaces nested three deep
while it carries traffic. A deterministic-mode transcript of a domain's
life is byte-identical across runs.

## Performance

**Cost model.** A message within a domain is an ERTS local send; waking a
parked receiver adds one `erx_executor_wake` call. A message across domains
adds the encode into the lane, one copy out of the lane into the receiver's
private memory with the funnel's linear pass over it, and the decode at the
receive that examines it; it crosses one thread boundary, from the sender's
executor to the receiver's, and costs a kernel call only when the receiver
published a wake position the write crossed, in which case the receiver's
wake adds the kernel's wake latency. A full lane adds the producer's wait
and one ring when room returns. There is no third party, no second copy and
no per-frame bookkeeping anywhere but in the two runtimes.

**Budgets**, targets until E-D1 to E-D4 measure them:

| Measure | Budget | Basis |
| --- | --- | --- |
| Round trip of a small message between two domains, both runtimes busy, HVF | 1 us | two encodes into lanes, two copies of a few hundred bytes, two funnel passes and two decodes, with no kernel call (target) |
| The same with both runtimes parked | 1 us plus two wake latencies | the above, each direction adding one ring and one wake; wake latency is experiment E-S4 (target) |
| Throughput of 512 KiB binaries between two domains, HVF | 2 GB/s | one copy of each byte plus the receiver's structural pass, through a 64 KiB lane refilled as the receiver drains, with one ring per lane's worth when the sender waits (target) |
| Spawn into another domain, round trip, HVF | 10 us | a request frame, ERTS's spawn and a reply frame (target) |
| Domain creation to a ready init process, HVF | 300 ms | an embedded boot of a small release takes 0.13 s on the host and translating a module 0.8 to 2.4 ms (both measured, [research](research-baselines.md)), plus the space, two connections and the first frames (target) |
| Memory of one connection | 2 x (8 KiB + the reader's `lane`), plus two IRQ objects: 144 KiB at the default, 72 KiB paid by each party | arithmetic on the layout and the defaults |
| What the system domain pays per live domain | no kernel object: its mappings of the domain's system connection and the slots that name it, and at most its `max_frame`, `system_queue`, its `peer_held` and the facets' heap limits, which it reserves at admission ([Flow control](#flow-control)) | arithmetic on the layout and the defaults |
| What a domain pays for its connections | 72 KiB each at the default, at most `connections` times that: 18 MiB at 256; and its system connection, both sides: 16 KiB, `system_lane`, its `lane`, and its control table, 16 bytes and `ERX_LANE_CTL_SLOT` bytes for each of its `connections`, rounded up to a page; all from its outer budget, through one child per connection | arithmetic on the layout and the defaults |
| A runtime's export table | `exports` entries of a few dozen bytes each: under 1 MiB at 16,384 with the table's overhead | arithmetic on the layout and the default |

For comparison, on the development host, a same-node ERTS ping-pong measured
410 ns (a second, noisier run gave 1,734 ns) and distribution over TCP
loopback 57 us ([research](research-baselines.md)).

**Experiments.**

| Experiment | Hypothesis | Method | Measurement | Decision it informs |
| --- | --- | --- | --- | --- |
| **E-D1**, messaging cost | small-message round trips meet 1 us busy under HVF, and a 64 KiB lane carries large frames within a factor of two of a lane that holds them whole | `tools/erx bench xdomain-pingpong` and `xdomain-throughput` between two domains, at lane sizes of 16 KiB, 64 KiB and 1 MiB, against same-node and loopback-distribution baselines on the host | round-trip distribution, throughput by frame size and lane size, rings per megabyte, CPU per frame in each runtime | the default `lane` and `system_lane`, the producer's wait rule, and whether ERTS encodes straight into the lane |
| **E-D2**, many connections | a domain with `connections` peers all active drains fairly, and a ring costs the receiver one bounded look | many domains sending small frames to one receiver, with skewed load | latency per peer against load; the receiver's CPU per frame and per ring | the funnel's allowance per step, and whether the ready list's order needs a fairness rule |
| **E-D3**, death | a domain's death reaches every linked process within 1 ms of the stop, and a kill within one reduction slice when the runtime complies | `tools/erx bench domain-lifecycle`: kill domains with many cross-domain links; kill processes busy in Erlang code and in NIFs | time from stop to the last death handled; kill latency | the death path's batching |
| **E-D4**, receivers that stop draining | at the defaults, a sender keeps its throughput and latency to responsive receivers however many of its other receivers stop draining, and a busy domain never falls behind the system domain's queue | `tools/erx bench xdomain-stall`: one sender streams small and 512 KiB frames to N receivers, of which K stop draining; a responsive receiver measures what it gets; domains busy at their quotas receive the system domain's replies and signals | the responsive receiver's throughput and latency against K and frame size; the system domain's queue per domain at its peak | the busy limit's default, `system_queue`, and the facets' `max_request` and heap limits |

Each result records host, accelerator, QEMU version, compiler, flags,
workload and baseline; TCG numbers are never compared with HVF numbers.

## Alternatives considered

**A router between domains.** A native service in a domain of its own would
carry every cross-domain frame: each domain writes into an outbox ring the
router reads, the router validates the frame, checks that the sender was
introduced to its target against tables the router keeps, and writes the
frame into the receiver's inbox ring. It buys two things. Ring memory per
domain is constant, an outbox and an inbox, against two lanes for each pair
of domains that have been introduced; and a parser crash ends the router, a
small program that can be restarted, rather than the receiving runtime.
erXos does not take it, for four reasons. Each frame costs three copies,
outbox to router to inbox and once more into the receiver, and up to three
thread hops with two to four kernel calls, against one copy, one hop and at
most one call on a lane. It puts a trusted base for messaging outside the
domain: a defect in the router delivers a frame to a process its sender was
never given, so every domain's isolation depends on a third party as well as
on the kernel and itself. It is a star: the router's deadline is
machine-wide, so one missed deadline on one control call is a net split that
fires every cross-domain link and monitor on the machine, and everything
that keeps the star honest, status pages, per-direction epochs,
acknowledgements of down events, executor ownership rules, grace-period
reclamation, inbox room reserved per domain, exists only because the star
exists. And its one distinctive power, a third party introducing names on a
sender's behalf, is unused: no flow in the design grants a name its granter
does not own, since delegation of a process is its owner handing the name
out and delegation of a service is a facet. What the router validated at the
sender, the receiver validates anyway, since it must defend its own decoder;
doing it once, at the receiver, deletes the second pass and the service that
ran it. The memory the router saved comes back in a weaker form: lanes are
created only for pairs that are introduced, and sized by the reader, so a
domain with few peers pays for few lanes, and each domain pays for the
small lane the system domain reads from it.

**Domains as stock nodes over stock distribution.** Each domain would
run a whole ERTS node that finds its peers through a port mapper,
authenticates them with cookies and a handshake, and talks to them over
sockets, with every connected node trusted with everything. The user
rejected this as "a glorified container runtime". erXos keeps the node,
its name, its creation and ERTS's own distribution layer, and changes
what lies under and around them: the system domain introduces domains
instead of discovery and handshakes, a lane stands where a socket would,
authority is the export table each domain's own runtime keeps, one CPU
authority schedules every runtime's executors within grants, and
supervision and inspection span domains.

**One node name for every domain, with the domain id as creation.**
Every runtime would run under the machine's one node name, so `node()`
would be the same atom everywhere and a domain would differ from another
only by its creation. It saves a node name per domain and keeps pids of
every domain under one name. erXos does not take it: stock ERTS takes a
pid of its own name and another creation as one of an earlier run of
itself, so the design would need edits to ERTS's node table, to the
same-name handling of its send path and to `create_dist_channel`, which
refuses the own name; and `node()`, `nodes()`, `monitor_node/2`, `rpc`
and `net_kernel` would mean nothing across domains, since every domain
would be the same node.

**Registered names exported across domains.** A domain would export a
registered name as it exports a pid, so `{Name, Node} ! Msg`, monitors
by name, `global` and `pg` would span the domains that export their
names to each other. erXos does not take it: a registered name is one
anyone can guess, not one its owner handed out, and `global` and `pg`
are registries whose members register and join names on each other's
behalf, so a domain that exported their names would let its peers write
its name tables. Names across domains are the exports the owner's
runtime writes, and services are facets.

**Process records in a kernel-resident runtime.** ERTS would run in the
kernel and give every process of every domain a record there holding its
pid, links, monitors and run state. It loses with ERTS as the kernel: the
kernel would carry a runtime, every spawn would create a kernel object, and
the proposal asks for neither.

**A registry of pid blocks.** A service would hand each domain blocks of pid
numbers and keep a table from block to owner. Using the domain id as the
creation gives the same uniqueness with no registry and no table, and it
removes the stale-pid problem of reusing a block after its owner died.

**The funnel in the kernel.** The kernel would parse the external term
format on every cross-domain message. It loses: the kernel would carry a
term grammar and the export tables that only Erlang's semantics need, and
every runtime would pay a kernel entry per message.

**One inbox per domain with many producers.** Every peer would write into
one ring of the receiver's. A ring with several distrusting producers needs
either a kernel call per write to serialise them or a lock they share, which
any one of them can hold forever; and the receiver could not tell its
producers apart or charge them separately. A lane per pair has one producer
by construction, so the sender's identity is the lane and the lane's cost
falls on the party that chose its size.

**Frames as pieces with reassembly.** A frame longer than a record would
travel as fragments with first and last marks, and the receiver would
reassemble them, with an abort record for a frame that failed midway. On a
lane with one producer and one consumer, in order, a record read as it is
published is the same thing with no marks, no abort and no reassembly state
anywhere but the reader's place in the one record.

**Wait flags cleared by the ringer.** A waiter would set a flag and the
party that rings it would clear the flag by an exchange, which is how a
pipe's ends wake each other. That needs the ringer to write a word the
waiter owns, so the two parties would share a page both write. A published
wake position that the mover only compares keeps every page of a connection
with one writer, and gives the mover a rule, ring when the store crossed it,
that cannot ring twice for one wait.

**Lanes that hold the largest frame.** Each lane would be at least as large
as the largest frame a domain may send, so a frame always fits whole. At a
megabyte per lane that is two megabytes per connection and a gigabyte for
the system domain at a thousand domains, most of it empty. Reading a record
as it is published lets a lane be as small as the receiver likes.

**The sender bounding frame sizes.** A sender would learn each receiver's
limits and refuse to send what the receiver would not accept. The receiver
must bound what it buffers anyway, since it cannot trust what a sender
learnt, so the receiver's own `max_frame` is the one bound that matters, and
a frame past it is dropped as a message past `max_message_heap` is, which
stock ERTS does for an undecodable message.

**An ingress allowance per peer.** The receiver would count the bytes of
each peer's frames its processes have not yet taken and stop draining that
peer's lane past one bound per peer. It charges every process's backlog to
the peer, so one slow process holds back the peer's frames to every other
process whatever their own queues hold, and a bound per peer says nothing
of the process whose memory grows. erXos bounds each process instead, by
its queue quota ([Flow control](#flow-control)): the count is charged to
the process that does not keep up, a pause starts only at a frame for that
process, and a process decodes everything queued on it before it waits
at its quota, so it never holds a pause while it waits for a peer's
answer. OTP's own bound alone, each
process's `max_heap_size` with queued frames counted, is not one: OTP
checks it only when the process collects, and a process that does not run
does not collect while the funnel drains into it.

**Imports kept by the sender.** Each domain would keep a table of the names
it holds and refuse at the sender what it does not hold. It would be a copy
of the truth the receiver keeps, drifting from it at every process exit and
alias deactivation, and a hostile sender would ignore it. The receiver's
table is the one that is enforced, so it is the only one.

**Pids that carry authority.** Safe Erlang made pids unforgeable
capabilities. In ERTS, pids are forgeable by design (`list_to_pid/1`),
printed and compared everywhere; exports keep names and authority apart, as
Zircon does with handles.

**Every right on a handed-out pid.** Stock Erlang lets a process link to
and exit any pid it knows, so handing a pid out in a reply would give
`link` and `exit` with it, and a client could kill a server it called, or
redirect its group leader. erXos narrows this on purpose, since a pid is a
name, not an authority: handing a pid out gives `send`, which covers what
answering a call and monitoring a server need, a spawn gives the spawner
what ERTS gives a parent, and every other `link` or `exit` is the owner's
explicit export. The cost is a documented difference: a process that links
to a pid of another domain it was only handed gets `noproc`, so code that
links to its clients across domains monitors them instead, unless that
process has already linked it, in which case the link exists.

**Revocable pid exports.** A domain would withdraw a right it handed out. A
withdrawn pid would behave dead to one peer and alive to another, which no
Erlang program expects; facets give revocation by exiting and aliases by
deactivation, so pid exports stay for the life of the process.

**Synchronous cross-domain calls.** A call primitive would make request and
reply one operation. Erlang's semantics are asynchronous messages with links
and monitors, and native code that wants calls has IPC gates inside its
own domain.

## Risks and open questions

| Risk | Likelihood | Impact | Mitigation |
| --- | --- | --- | --- |
| Cross-domain messaging costs too much for real applications | low | medium | E-D1 before user domains build on it; one copy and no third party leave little to remove; ERTS encoding straight into the lane if E-D1 shows the encode copy matters |
| Small lanes throttle large frames into many turns | medium | low | a record is read as it is published, so a large frame costs turns, not failure; E-D1 sets the default and a domain raises its own `lane` |
| A domain with many connections spends too much on draining and ringing | medium | medium | E-D2; the ready list names only the lanes that rang; the allowance per step bounds each look |
| Code that links to a pid of another domain it was only handed fails with `noproc` | medium | low | the compatibility table states it; OTP's own cross-node calls monitor rather than link; a server that links to its clients monitors them across domains, or its clients' domains export `link` to it |
| Code that calls a server of another domain, or uses `sys` on one, times out | medium | medium | the compatibility table states it; a server meant for other domains is started with `{erx_serve, any}` or stands behind a facet; the oracle records every differing case; `rpc` and `erpc` are unaffected, since their results travel in `DOWN` reasons |
| A busy domain falls behind the system domain's queue and is stopped by a signal past `system_queue` | low | high | the system domain sends a domain few signals; E-D4 sizes `system_queue`; the inspector counts the system domain's queue per domain |
| A peer fills a process's queue until `max_heap_size` ends it | medium | low | stock Erlang's exposure to a connected node; a domain that admits distrusting peers sets `-erx queue_quota` or its processes' limits; the receiver's budget bounds the rest |
| A distribution entry per peer costs a domain with many connections more than its frames do | low | medium | entries are stock ERTS's and exist only for introduced pairs; E-D2 measures |
| Stock tools that assume a fully connected network or names that span nodes, `global`, `pg` and code that sends to `{Name, Node}`, misbehave across domains | medium | medium | `connect_all` is `false` in erXos's releases; a named send leaves no frame and is counted at the sender; the compatibility table states it; services are reached through facets and `erx:cap/1` |
| One principal takes a name before the principal or the configured domain meant to hold it, since names bind by first use | medium | low | configured domains are created first at boot; names confer no authority, since exports are by domain id; the domain service's naming policy may reserve names ([design-system.md](design-system.md#identifiers)) |
| The sum of the principals' `names` outgrows the system domain's atom table | low | high | the administrator sets `names`; the domain service makes an atom only within it, so the system domain's atom growth is a sum fixed by configuration |
| The peer's flag set changes semantics in a way tests miss | medium | medium | the two-node differential suite; a closed compatibility table with a test per entry |
| Printing local pids as `<D.N.S>` breaks code that parses pid text | low | low | OTP's suites find it; each case is a documented difference |
| A frame admitted by the funnel crashes ERTS's decoder | low | high | the positive grammar; fuzzing funnel and decoder together; the differential against `binary_to_term/1` |
| A runtime that never answers `connection_down` keeps a dead peer's lane memory | low | low | bounded by that runtime's own `connections` quota; the inspector shows the connection closing and the party that holds it; it holds one outer budget's size of the dead peer's principal's memory, so a principal at its memory ceiling cannot restart the dead domain until the runtime lets go, while the dead domain's record and its place in its principal's `domains` go at its end |
| The domain service is on the path of every introduction | low | low | introductions happen at creation and at grants, not per message; the domain library's plan is bounded work |

How a principal comes to hold a domain name, bound by first use within
its `names` quota as this design does or assigned by the administrator
in the configuration, is an open question of
[design-system.md](design-system.md#risks-and-open-questions).

How a spawn request whose module or function would be an atom past the
receiver's `foreign_atoms` count
([Atoms, code, ETS and names](#atoms-code-ets-and-names)) reaches its
answer is open. Such a request is over a limit, which step 7 of
[The funnel](#the-funnel) answers with `SPAWN_REPLY` of `system_limit`;
but the funnel reads no atom table, so the atom is refused only when
`erts_net_message` decodes the control term, and a refused atom in a
control term ends the connection. No control grammar can close the
case, since a module may be any atom. The path from that refusal to the
over-limit reply is to be designed once for every domain; the system
domain is the case of a `foreign_atoms` of 0, where the funnel already
refuses every spawn request.

## References

* The research records:
  [research-erts-internals.md](research-erts-internals.md) (sections
  Distribution, Sending and copying, Links and monitors, Pids, Spawn
  atomicity, Mailbox limits and accounting, External term format, Census of
  node-global state, Inspecting and controlling another process, Loader
  trust), [research-prior-art.md](research-prior-art.md) (Lessons, Other
  systems), [research-baselines.md](research-baselines.md) and
  [research-hierarchical-scheduling.md](research-hierarchical-scheduling.md)
  (Identity and lifecycle).
* Erlang/OTP 29.1.2: `erts/doc/guides/erl_dist_protocol.md` (operations and
  flags; `SPAWN_REQUEST`), `erts/doc/guides/erl_ext_dist.md` (`RECORD_EXT`),
  `erts/emulator/beam/external.c:4006-4025` (native record encoding) and
  `:5338-5348` (duplicate record field names refused),
  `erts/emulator/beam/utils.c:1715-1810` (pid order by serial, number and
  node), `erts/emulator/beam/erl_term_hashing.c:273-278` and
  `:1464-1467,1499-1502` (`phash` and `phash2` of pids by number),
  `erts/emulator/beam/erl_node_container_utils.h:100-116` (the channel
  number printed in pids),
  `erts/emulator/beam/erl_proc_sig_queue.c:2707-2729` and `:6663-6694` (an
  unlink acknowledged whatever its target's state), `:4864-4870` (a spawn
  request failed by a connection going down), `:5551` (lazy decode of a
  distributed message) and `:5708-5724` (a stale spawn reply dropped),
  `erts/emulator/beam/dist.c:3224-3228` (signals without a process ignore
  the busy state) and `dist.h:213` (the busy limit),
  `lib/stdlib/src/gen.erl:252-283` and `:549-552` (calls through a monitor
  alias, demonitored when answered or timed out, and replies through the
  alias); read 2026-10-29 and 2026-10-30.
* M. S. Miller, "Robust Composition: Towards a Unified Approach to Access
  Control and Concurrency Control", PhD dissertation, Johns Hopkins
  University, May 2006, sections 2.2 (Attenuating Authority), 6.2
  (Composites and Facets) and 9.3 (Selective Revocation: Redell's Caretaker
  Pattern),
  <https://papers.agoric.com/assets/pdf/papers/robust-composition.pdf>; read
  2026-10-31. Section 9.3 credits the caretaker to D. D. Redell, "Naming and
  Protection in Extensible Operating Systems", PhD thesis, University of
  California, Berkeley, November 1974.
* N. Hardy, "The KeyKOS Architecture", Operating Systems Review, September
  1985; Key Logic's eighth edition, December 1990, section Domain service (a
  start key's data byte, delivered with each message sent through that key),
  <https://pdos.csail.mit.edu/6.828/2008/readings/keykos-osr.pdf>; read
  2026-10-31.
* D. Fett, B. Campbell, J. Bradley, T. Lodderstedt, M. Jones and D. Waite,
  "OAuth 2.0 Demonstrating Proof of Possession (DPoP)", RFC 9449, September
  2023, section 2 (sender-constrained and bearer tokens).
* Safe Erlang (Brown and Sahlin, ICICS 1999), KaffeOS (Back, Hsieh and
  Lepreau, OSDI 2000), Singularity (Hunt and Larus, ACM SIGOPS OSR 41(2),
  2007) and Zircon's handles and rights, as summarised in
  [research-prior-art.md](research-prior-art.md).
* The seL4 Device Driver Framework 0.7.0, as surveyed in
  [research-kernel-bases.md](research-kernel-bases.md#sddf), for the
  single-producer, single-consumer queue between components.
