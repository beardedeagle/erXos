# Root's session: administering the machine from a session domain

Root administers an erXos machine from a shell at a console line: the
UART, the host link's `console` line, and in a development build an SSH
login of stage 1. This document says where that shell runs, what it
holds, how stock OTP's calls into other domains (`erpc`, `rpc` and the
`gen` calls run through them) work from it, what the console line shows
from boot until root's session has it, and what the line offers when
root's session cannot start. Its one new rule is that **a domain may
spawn into exactly the domains it may load code into, and into those it
created**; everything else reuses what
[design-live.md](design-live.md#the-console),
[design-domains.md](design-domains.md#spawning) and
[design-ssh.md](design-ssh.md#stages) already give.

## Context

What the tree does, read from the code and the design documents:

* **Root's console session is a session domain.** The console logs the
  line's principal in once the domain service runs
  (`erx_console:login/0`, called from
  `erlang/apps/erx_domain/src/erx_domain_app.erl:24`); the domain
  service builds the session from the system principal's session
  template, and the session, `root_1`, takes the line once its tty names
  itself (`erlang/apps/erx/src/erx_console.erl:97-107`;
  [design-live.md](design-live.md#the-console), **Logging in**). The
  template is the manifest's `session system`
  (`config/manifest/development.txt:174-182`). SSH's stage 1, the
  daemon `erx_ssh_dev`, runs inside that session and gives each login a
  tty of it ([design-ssh.md](design-ssh.md#stages), stage 1;
  [design-app-model.md](design-app-model.md)).
* **The system domain has a command shell too.** The console's own first
  group runs the command shell in the system domain
  (`erx_console.erl:14-19`), with the system shell, an Erlang shell with
  the system domain's authority, one `erl` away (V6 of
  [design-live.md](design-live.md#invariants)). It has the line at boot
  until root's session takes it, it is the Ctrl-G menu's `s`, and it
  keeps the line when root's session cannot start
  (`erx_console.erl:102-104`). A person who types at the boot prompt
  before root's session is up types into the system domain
  ([todo-build.md](todo-build.md), the G3 benchmark item, records a
  harness caught by this), and the QEMU suites take the system shell on
  purpose, by its boot prompt and by the menu
  (`tools/lib/erx/apps.rb:270-291`).
* **From the system domain, `erpc` reaches a domain but its answer does
  not come back.** Every domain exports `spawn` to the system domain
  ([design-domains.md](design-domains.md#spawning), step 2), so
  `erpc:call(storage@erxos, erx_blk, info, [])` from the system shell
  starts its process in the storage domain. `erpc` returns the result as
  that process's exit reason, `{Ref, return, Result}`
  (`otp/lib/kernel/src/erpc.erl:1263-1265`), and the system domain
  decodes every frame in ERTS's safe mode, so a reason that names an atom
  the system domain lacks arrives as `{erx_foreign_reason, Bin}`
  (`otp/erts/emulator/beam/erl_proc_sig_queue.c:5547-5569`; D5 of
  [design-domains.md](design-domains.md#invariants)). `erpc` turns a
  reason it does not recognise into `exit({signal, Reason})`
  (`erpc.erl:1376-1393`) and `rpc` into `{badrpc, {'EXIT', Reason}}`
  (`otp/lib/kernel/src/rpc.erl:546-547`). That is the failure seen at
  the console. A `gen` call's reply that names such an atom is dropped
  and the call waits out its timeout. Both follow from D5, which this
  document keeps.
* **From root's session, the same call does not start at all.** A
  domain exports `spawn` only to the system domain and to its spawner
  ([design-runtime.md](design-runtime.md#connections-in-erts), R7's
  third site), and a configured domain's spawner is the system domain,
  so the storage domain's funnel answers root's session's
  `SPAWN_REQUEST` with `noconnection` even though the two are connected
  for the `data` facet. Toward a domain the session has no connection
  with, `erx_dist:setup/5` fails at once
  (`erlang/apps/erx/src/erx_dist.erl:175-178`), so `erpc` fails with
  `noconnection` before any frame is written.
* **An export needs a connected entry.** `erx:export/3` answers
  `{error, noconnection}` unless the peer's distribution entry is
  connected (`peer_connection/2`,
  `otp/erts/emulator/sys/erxos/erx_exports.c:313-327`), and `erx_dist`'s
  owner of a connection runs the lane port's input task right after
  `setnode/3` connects the entry
  (`erlang/apps/erx/src/erx_dist.erl:217-218`); from `setnode/3` on, the
  connection's bell can run that task as well, since the port takes
  frames once it controls an entry
  (`otp/erts/emulator/sys/erxos/erx_lane_drv.c:671-680`). So no process
  can write an export for a new connection between the entry's connect
  and the funnel's first read of the peer's frames.
* **A code facet's grant lists its operations.** The `code` interface
  has three operations, `missing`, `put` and `load`
  (`abi/services/code.txt:30-35`), and a facet admits only the
  operations its grant lists, refusing any other with `{error, eperm}`
  (`erlang/apps/erx/src/erx_facet.erl:82-89`). A grant record holds
  those operations, as narrowed, and the facet's scope
  ([design-domains.md](design-domains.md#facets), **Grant records**). A
  code facet with `load` loads modules into the domains of its scope,
  which one pure function fixes when the domain service mints the facet:
  `all`, every domain but the system domain, for a system-shell
  principal in a development build, and otherwise `{principal, P}`, the
  principal's own domains, resolved at each use
  ([design-live.md](design-live.md#one-load-three-routes), V11). The
  inspect facet's scope is built the same way
  (`erx_domain_core:inspect_scope/3`,
  `erlang/apps/erx_domain/src/erx_domain_core.erl:442-458`); the code
  facet's `code_scope/3` is designed and not built, and the development
  manifests grant root's session the install facet, whose scope is the
  system domain alone, but no code facet yet. Every ERTS runtime refuses
  a module with an `-on_load` function
  ([design-live.md](design-live.md#one-load-three-routes)), so a load
  runs none of the module's code by itself.
* **`net_kernel` arbitrates two connections to one node by name.** An
  accepted connection that finds the node's entry pending under a setup
  process either takes the entry over, ending that process with
  `remarked`, or is refused with `nok_pending`, by comparing the two node
  names (`otp/lib/kernel/src/net_kernel.erl:1500-1541`); `erx_dist`'s
  owner already handles `ok_pending`, the takeover's answer
  (`erx_dist.erl:211-215`).
* **Administration already goes through facets and files.** Every
  command of the command shell that acts on the machine reaches it
  through a facet or a tree its session holds, and in the system
  domain's own shell through the same service as `local`
  (`erlang/apps/erx_shell/src/erx_shell_runner.erl:105-116`): `reboot`
  and `halt` write the `machine` tree, `service` writes the start
  service's `ctl`, `date` uses the clock facet, `ifconfig` and `ping`
  the `net` facet, `load` the install or code facet, `ps`, `top` and
  `dmesg` the inspect facet, `btpair` the Bluetooth facet. No command
  calls a system-domain module directly.

## Requirements

Each names the consumer and what breaks without it.

1. **Root types into root's session from boot.** Consumer: root at the
   UART or the host link's `console` line. Without it, the first prompt
   at boot is the system domain's, and what root types there runs with
   the system domain's authority and under its sealed atom table.
2. **`erpc` and `rpc` from root's session into the domains root may load
   code into work as on stock OTP**, the first call included, with no
   preparatory step. Consumer: root inspecting a driver or a service by
   calling its module, as `erpc:call(storage@erxos, erx_blk, info, [])`
   does. Without it, root has to load code to look at a domain.
3. **`gen` calls into those domains work**, run inside the target
   domain by `erpc`. Consumer: the same; most of OTP's state is behind a
   registered `gen_server`.
4. **No new authority.** A domain spawns only where it could already
   run code; the system domain's atom table stays sealed (D5); every
   export is still written by its owner's runtime (D4, R7).
5. **The machine stays reachable when root's session cannot start**, at
   a login that may already reach the system shell. Consumer: the
   operator of a machine whose domain service, session template or
   memory is broken, who needs to read the log and reboot. Without it,
   the console line is dead until a power cycle.

Not required, and not designed: direct `gen_server:call({Name, Node},
...)` to a registered name of another domain (registered names never
cross, D4), and `sys` calls toward another domain (D18). Both run inside
the domain through `erpc` instead (**Gen calls**, below).

## Design

### Spawn follows load authority

**The construction.** Running code in a domain is one right with two
routes: loading a module into it through a code facet, and spawning a
process in it. One pure function of the domain service decides the
first, and the second is defined from it, so the two cannot disagree:

* `erx_domain_core:may_load(Grant, Target, State) -> boolean()` is
  `true` when `Grant` is a live grant record of the `code` service whose
  operations, as the record holds them after every narrowing, include
  `load`, and whose scope, the one `code_scope/3` fixed when the facet
  was minted, holds the domain `Target` in the domain service's records
  `State`. `erx_code` resolves the domain of every load through a code
  facet by asking the domain service, which answers with this function,
  so it is the decision every load gets. For a load the operation test
  always holds, since the facet admitted the request as `load`; the
  function makes it so that a spawn, which no facet admits, gets the
  same answer a load would.
* `erx_domain_core:spawn_granted(Holder, Target, State) -> boolean()` is
  `true` when `Holder` created `Target`, or when `may_load(G, Target,
  State)` holds for a live grant record `G` whose grantee is `Holder`,
  and `false` otherwise. It is always `false` for the system domain as
  `Target`, since no code facet's scope holds it (V11) and no domain
  created it.

The domain service gives each side of every connection `spawn` on the
other exactly as `spawn_granted/3` answers, at the connection's start
and whenever the answer changes, and the target's own runtime writes it.
Nothing else in the system domain decides who may spawn where.

The consequences, each without a rule of its own:

* **A grant that cannot load gives no spawn.** A code facet whose grant
  lists only `missing` and `put`, or whose narrowing dropped `load`,
  loads nothing and spawns nowhere. The install facet is a grant of the
  `install` service, never of `code`, and its scope is the system domain,
  which serves no spawn. A domain with no code facet spawns only into
  the domains it created.
* **Every introduction carries it.** The four cases of
  [Introduction and connection down](design-domains.md#introduction-and-connection-down)
  stay four. Whether the connection was made at a domain's creation, for
  a facet (root's session and the storage domain, for `data`), by an
  explicit introduction, or at the carrier's request below, the domain
  service evaluates `spawn_granted/3` both ways and tells each side in
  its `erx_connection_up`. So the storage domain, connected to root's
  session for `data`, gives it `spawn`, a new domain gives it to its
  creator, and no list of "which connections grant spawn" exists to fall
  out of date.
* **The hold is in place before the first frame.** The agent opens the
  connection's lane port with the record's `Spawn` among the open's
  words, as it opens it with the peer's id. `erlang:setnode/3`, which
  connects the peer's entry with the port as its controller, gives the
  port the connection's serial and takes the creation from it, and in the
  same step writes the peer's hold on the domain's name with that serial,
  `spawn` or nothing, before
  the entry is connected and before the port controls it, so before the
  funnel can read the peer's first frame. This is the export table's
  exact write (R7's third site), the one `erx:export/3` makes, made for a
  process of the owning domain, the connection's owner, at the word of
  the domain's correspondent, as the creation is taken from the port
  ([design-runtime.md](design-runtime.md#connections-in-erts)). No
  fourth writer appears and D4 holds as stated. A hold the table cannot
  take is not written and is counted by `erx_dist:exports_refused/0`, as
  every holder the table cannot write; a spawn into the domain then fails
  with `noconnection`, and the connection itself stands.
* **It follows changes to the grants.** The domain service keeps, for
  each side of each connection that is up, the `Spawn` it last told that
  side. After every change to a domain's grant records (a facet minted
  for it, replaced, or ended, an attenuating facet ending with the facet
  behind it included) and after each of its connections comes up, it
  evaluates `spawn_granted/3` both ways for each of that domain's
  connections that are up, and tells each side whose answer changed
  `{erx_spawn_grant, Peer, Spawn}`. That side's agent sets the hold
  exactly, with `erx:export({domain, Self}, [spawn], Peer)` or
  `erx:export({domain, Self}, [], Peer)`, on a connection that is up, so
  `erx:export/3` finds the entry connected. A code facet granted to a
  running session gives it `spawn` over the connections it already has,
  and a facet revoked takes it away, with no new connection. Nothing
  else changes the answer for a live pair: `all` is fixed,
  `{principal, P}` resolves against the target's principal, fixed when
  the domain was created, and a domain created later is introduced with
  its own decision.
* **The hold ends with the connection.** Holders end at a connection's
  end (R7), so when either domain ends, or the target is restarted under
  its row, the right goes, and the next introduction decides again
  against the new incarnation.
* **Scopes follow principals.** In a development build root's session's
  scope is `all`: every configured domain, every app's session and
  root's other sessions. Elsewhere a session's scope is its principal's
  own domains, which for the system principal are the configured
  domains. Whichever scope and operations a manifest gives a session's
  code facet, the same hold for spawn.
* **A domain's own code may give more.** `erx:export({domain, Id},
  [spawn], Peer)` called by the target's own code still gives `spawn` to
  a connected peer, as D4 allows its owner. That is the target's choice,
  not the domain service's, and it writes the same hold the agent
  writes, so the later of the two writes stands until the next.

The development manifests grant root's session template a code facet
with `missing`, `put` and `load`, as
[design-live.md](design-live.md#one-load-three-routes) designs; that
grant is the allow-list entry that turns the rule on for root.

### Connections on demand: the carrier asks

Stock OTP connects on first use: a send, link, monitor or spawn toward
an unconnected node, `net_kernel:connect_node/1` and `net_adm:ping/1`
all reach the carrier's `setup/5` through `net_kernel`, which keeps one
pending entry per node and the callers waiting on it. erXos keeps that
one funnel. The setup process only asks and waits; the connection, when
the system domain makes it, arrives the way every connection arrives.

1. **The setup process asks its agent.** `erx_dist:setup/5` starts a
   process that sends the domain's connection agent, the registered
   `erx_connections`, `{erx_introduce, self(), Node}` and waits, at most
   the setup time `net_kernel` gave it. The agent monitors it.
2. **The agent asks the system domain, one request at a time.** The
   agent sends its domain pid `{erx_introduce, Name}`, `Name` the node's
   name as a binary of at most 255 bytes, never an atom, so neither the
   request nor its answer makes an atom in the system domain (D5). It
   has at most one request outstanding; the others wait in its queue, in
   its own runtime, one per node since `net_kernel` runs one setup per
   node. The outstanding request is the attempt: the system domain
   answers each request exactly once, in order, so the answer belongs to
   the outstanding request, and the agent knows which waiter, if any
   still lives, that request is for.
3. **The domain pid admits one outstanding request.** It acts on
   `{erx_origin, Id, {erx_introduce, Name}}` only when `Id` is its own
   domain's, as for every message it acts on, `Name` is a binary within
   the bound, and no request of its domain is outstanding; it drops and
   counts any other. It passes the request to the domain service with
   `Id`, so the requester is the domain whose lane carried the request,
   never a value the request states.
4. **The domain service decides.** It reads `Name` with
   `binary_to_existing_atom/2`, which makes no atom, finds the live
   domain bound to that node, and introduces the two when
   `spawn_granted(Requester, Target, State)` holds. That is the
   introduction table's existing case of a spawn right granted by the
   domain service's own policy, so the table keeps its four cases and the
   request needs no `introduce` export. It answers through the domain
   pid `{erx_introduce_answer, introduced}` once the connection is up,
   or one already joined the two, and `{erx_introduce_answer, refused}`
   otherwise: for a name that is no atom or that no live domain holds,
   the system domain's node, the requester's own, a target
   `spawn_granted/3` refuses, either side at its `connections` limit,
   and an introduction whose plan fails, alike, so the answer tells the
   requester nothing its inspect facet does not. The domain pid clears
   the outstanding request as the answer passes.
5. **The connection arrives as every connection does.** Both agents get
   the connection in `erx_connection_up` and hand it to `net_kernel` on
   the accepted path, `erx_dist:accept_connection/5`. On the requester's
   side `net_kernel` finds the node's entry pending under the setup
   process and gives it to the accepted connection's owner, ending the
   setup process with `remarked`, which is the path stock `net_kernel`
   takes when two nodes connect to each other at once. The entry keeps
   its connection id and its waiters, so what ERTS queued on it, the
   spawn that triggered it among them, goes out once the owner's
   `setnode/3` connects it, and `connect_node/1`'s callers get `true` at
   the owner's `nodeup`. Edit 84 of
   [design-runtime.md](design-runtime.md#the-edits-outside-syserxos)
   makes the takeover unconditional for a node the `erx` carrier
   selects, without stock's comparison of the two names: two domains
   have one connection, made by one party, the system domain, so there
   is no second handshake to choose against. It follows that a
   connection made for another reason while the setup process waits, a
   facet granted at that moment, takes the same path and serves the
   waiters, and the agent has no handoff to arbitrate.
6. **A refusal or a timeout ends the attempt.** On `refused` the agent
   tells the outstanding request's waiter, which ends with `{shutdown,
   not_introduced}`; `net_kernel` fails its waiters and ERTS answers what
   waited as for a node it cannot reach. At its setup time the setup
   process ends the same way; the agent's monitor removes it, and the
   answer that comes later for its request goes to no one. On
   `introduced` the agent tells no one, since the waiter ends by
   `net_kernel`'s takeover; ending it on the answer could reach
   `net_kernel` before the accepted connection does and abort the
   pending entry. Either answer lets the agent send its next request.

`net_adm:ping/1` toward a node of the machine calls
`net_kernel:connect_node/1` and then answers from `nodes()`, never
disconnecting (edit 28): a node it may be introduced to answers `pong`,
as on stock OTP, and every other node `pang`. `pong` says the two
domains are connected, not that the caller may spawn there: a domain
connected for a facet answers `pong`, and `erpc` into it still raises
`{erpc, noconnection}` when `spawn_granted/3` does not hold. In the
system domain every live domain is already connected, so its `setup/5`
has nothing to ask and fails at once.

### Gen calls

A `gen` call runs inside the target domain through `erpc`:
`erpc:call(storage@erxos, gen_server, call, [erx_blk, Request])`. The
call, its registered name and its reply are all the storage domain's
own, so it behaves as on stock OTP, and only its result crosses, in root's
session's own atom table, which grows within its `foreign_atoms`. A
direct cross-domain call keeps the existing rows: to a registered name
of another domain it fails at once with `noproc`, and to a server's pid
it works only for a server started with `{erx_serve, any}`
([design-domains.md](design-domains.md#compatibility-and-migration)).

### The console line from boot

The console's own groups have the line from the driver's start until
root's session takes it, and no shell runs on them in that time: the
line shows the banner, the development warning and one line,
`starting root's session`. Bytes typed meanwhile are dropped and the
line says so once, `input before root's session is dropped`; `Ctrl-G`
still opens the menu, whose `s` is the system shell as before. The
command shell of the system domain starts only from the menu or as the
rescue below, never because nothing else has the line yet. The same holds
at the host link's `console` line when the host opens it.

So the first prompt at a console line of a development build is root's
session's, and the system domain's prompt appears only when someone asks
for it. Release builds change in nothing: their lines start with a login
prompt ([design-live.md](design-live.md#the-console)).

The tty belongs to the session, as today. The session's tty and its line
discipline run in root's session; the console is their master through
the session's console facet and copies the session's bytes to the
driver without reading them
([design-live.md](design-live.md#the-console)). The UART's driver, the
menu, the login, the system shell's tty and the emergency writers stay
in the system domain.

### When root's session cannot start

The existing rule stands: a login's session that does not report ready
within the boot timeout is started again up to `start_restarts_default`
times, and a session that has had the line and ends is replaced by a new
login's session ([design-live.md](design-live.md#the-console),
**Logging in**). When root's session cannot start, or still times out
past that intensity, the console writes one line saying why and then:

* **at a login that holds the system-shell facet** (a system-shell
  principal at a secure line, `root` at the UART of a development
  build), gives the line to the system domain's command shell, the
  **rescue shell**;
* **at any other login**, gives the line back to its login prompt.

The rescue shell is the system domain's command shell, unchanged, so it
adds no code. It is needed because root's session depends on the domain
service, its template, its budget and the domains that serve its facets,
and any of them can fail while the system domain still runs; the rescue
shell depends on nothing outside the system domain, so the operator can
read `/var/log`, run `reboot`, and in a development build reach the
system shell with `erl`. It is offered only where the login already
holds the system-shell facet, because it runs with the system domain's
authority: a login that could not reach the system shell through the
menu does not reach it through a failed session.

### What root's session holds

From the development manifests' grants to `@session.system`:

| Facet | What it serves root's session | Used by |
| --- | --- | --- |
| `machine` | the machine's tree: reboot and halt | `reboot`, `halt` |
| `start` | the start service's `ctl` and `status` | `service` |
| `inspect` | the inspector, scope `all` in a development build | `/proc`, `ps`, `top`, `dmesg`, `erx:i/1` |
| `install` | loads into the system domain | `load` |
| `code` | `missing`, `put` and `load` into the domains of its scope, and with `load` spawn into them | `load -d`, `erpc`, `rpc` |
| `root_clock` | setting the clock | `date` |
| `data_session`, `login_keys_session` | `/data`, root's login keys | files, `erx_ssh_dev` |
| `net` | the network stack | `ifconfig`, `ping`, `erx_ssh_dev` |
| `display_root`, `media`, `media_raw`, `bluetooth_root` | the display, media and Bluetooth services | their commands and apps |

The system domain keeps what only it holds: the system-shell facet and
the system shell's records (V6), the driver-control facets
`storage_ctl` and `network_ctl`, the `pcie` facet, its own `data` and
`login_keys` grants, and the console's size (`erx:console_size/2`). None
is reached by a command of root's session.

Two Erlang calls typed in root's session mean what they mean in any
domain: `init:reboot()`, `init:stop()` and `halt()` end the session's own
runtime, after which the console logs root in again; the machine reboots
by `reboot`, which writes the `machine` tree.

### SSH, and when this lands

SSH's stage 1 needs no change: its daemon, its ttys and their shells run
in root's session, so an SSH login of stage 1 gets the same `erpc` reach
as the UART. Stage 2 gives each login a session domain of its principal
([design-ssh.md](design-ssh.md#sessions-ttys-and-shells)), whose reach
follows from its own code facet by the same rule, with nothing added.

So this lands before stage 2, on its own: it depends on the code facet
and the carrier, not on the SSH domain, the login facet or one session
per login. Landing with stage 2 would gain nothing and would leave root's
session without `erpc` for the whole of 0.1. The cost of landing first is
the QEMU harness's change for the console's boot order (**Verification**).

## Invariants

| Invariant | Why it holds | What would break it | How it is checked |
| --- | --- | --- | --- |
| **RS1.** The system domain gives a domain `spawn` on another only where `spawn_granted/3` holds: where the holder may load code there, or created it. Beyond that only the target's own code gives it (D4) | `spawn` toward a domain is held by the system domain from boot, and by a peer only through `setnode/3`'s write from `erx_connection_up`'s `Spawn`, the agent's write from `erx_spawn_grant`, or the target's own `erx:export/3`; the domain service sets both records from `spawn_granted/3` alone, which is defined from `may_load/3`, the function every load is decided by | a grant decided anywhere but `spawn_granted/3`; a spawn decision that reads facet presence or scope without the grant's operations; a load decided other than by `may_load/3`; an export written from a peer's frame | `spawn_granted/3` and `may_load/3` over every combination of holder (session with a code facet listing `load`, with one listing only `missing` and `put`, with one narrowed to drop `load`, with none; configured domain; app session; creator), principal, development flag and target (the system domain, own principal, another principal); the QEMU refusal cases below |
| **RS2.** A peer's spawn hold matches the domain service's current answer, once its last record has reached the target | the domain service compares each up connection's current answer with the one it last told after every change to the holder's grant records and after each connection comes up, and the agent sets the hold exactly | a grant change that does not re-evaluate; an agent that widens or keeps a hold the record withdrew | the grant and revocation case below |
| **RS3.** No prompt of the system domain appears at a console line unless asked for from the menu or given as the rescue | the console starts the system domain's command shell only from the menu's `s` and from the rescue rule | a console that starts its first shell at boot again | the boot-order case below |
| **RS4.** The rescue shell appears only at a login that holds the system-shell facet | the rescue rule reads the login's facet | a rescue given to every login | the rescue cases below |

## Concurrency and failure

* **Two calls toward one node.** `net_kernel` keeps one pending
  connection per node, so one `setup/5` runs and the other calls wait on
  it, as on stock OTP.
* **Calls toward several nodes at once.** Each node has its own setup
  process; the agent sends their requests to the system domain one at a
  time, each when the last is answered.
* **A connection made for another reason while `setup/5` waits.** A
  facet granted at that moment can introduce the same two domains. The
  domain service makes one connection for both, since a connection that
  already joins two domains is reused; it reaches `net_kernel` on the
  accepted path and takes over the pending entry, and the request is
  answered `introduced`.
* **A spawn hold changing while the connection comes up.** The
  `erx_connection_up` record carries the answer at the time it was sent;
  the domain service evaluates again once the connection is up and sends
  `erx_spawn_grant` if the answer has changed meanwhile.
* **A revoked code facet.** The facet's exit ends loads at once
  ([design-domains.md](design-domains.md#facets), **Revocation**); the
  spawn hold goes when the target's agent reads `erx_spawn_grant`, which
  travels on the target's lane from the system domain behind every
  earlier record. A spawn the target's funnel takes before then runs, as
  a load the code server took before the exit finishes. Processes
  already spawned keep running, as modules already loaded stay loaded.
* **An `erx_spawn_grant` for a connection the agent has lost.** The agent
  acts on it only for a peer whose connection it holds up, and drops and
  counts it otherwise; the hold went with the connection.
* **The setup process ends first.** At its setup time, or killed, it
  ends; `net_kernel` aborts the pending entry and ERTS answers what
  waited as for an unreachable node. A connection the system domain
  makes afterwards for its request is an ordinary connection, which the
  next call uses.
* **The target ends during the introduction.** The plan fails whole
  ([design-domains.md](design-domains.md#introduction-and-connection-down)),
  the domain service answers `refused`, and the call fails as toward an
  unreachable node.
* **The target restarts.** Its connection goes down with
  `{domain_down, D, Info}`, which `erpc` reports; the next call asks
  again and reaches the new incarnation, its grant decided afresh.
* **Root's session ends.** Its connections and every export toward it
  end with it (R7, D17).
* **The domain service ends.** The system domain ends with it, and the
  machine with it ([design-system.md](design-system.md#system-services)).

## Refusals and error results

| Case | Result |
| --- | --- |
| `erpc:call(N, ...)`, `rpc:call(N, ...)` from a domain not connected to `N`, where `N` is outside what the caller may load into, unbound, ended, the system domain's node, or at a `connections` limit | `erpc` raises `{erpc, noconnection}`, `rpc` returns `{badrpc, nodedown}`, `net_kernel:connect_node/1` returns `false`, `net_adm:ping/1` `pang`; no child runs |
| a spawn into a connected domain where `spawn_granted/3` does not hold, a code facet without `load` included | `SPAWN_REPLY` with `noconnection`, as today; `net_adm:ping/1` still answers `pong` |
| a spawn into a domain whose export table could not take the peer's hold | `SPAWN_REPLY` with `noconnection`; the target's `erx_dist:exports_refused/0` counts the hold |
| an `{erx_introduce, Name}` from a domain with a request outstanding, or with a `Name` that is no binary of at most 255 bytes | dropped and counted by the domain pid; no answer |
| `erpc` or `rpc` from the system domain whose result names an atom the system domain lacks | `exit({signal, {erx_foreign_reason, Bin}})` from `erpc`, `{badrpc, {'EXIT', {erx_foreign_reason, Bin}}}` from `rpc` ([design-domains.md](design-domains.md#compatibility-and-migration)) |
| `gen_server:call({Name, N}, ...)` toward another domain | exits with `noproc` at once: a registered name never crosses |
| input typed at a console line before root's session has it | dropped, with one line saying so |
| root's session cannot start, at a login without the system-shell facet | one line saying why, then the login prompt |

## Security

* **What leaves the system domain's reach.** No code moves; what shrinks
  is the system domain's interactive exposure. No prompt with the system
  domain's authority appears at a console line unless the operator asks
  for it from the menu, or as the rescue at a login that already holds
  the system-shell facet (RS3, RS4). Root's calls into other domains run
  from the session, so the system domain decodes none of their results.
* **What the console keeps.** The UART's driver and its emergency
  writers, the line, the menu, the logins, the master's end of each
  session's tty, and the system-shell facet and its tty (V6).
* **What a domain gains.** `spawn` into the domains it may load code
  into, and the connections to reach them. A grant that may load into a
  domain can replace any module of the target's own applications that
  the code server accepts, a `gen_server`'s callback module for one, and
  the target's processes run the new code at their next call into it,
  with the target's authority; so whoever may load into a domain can
  already run code of their choosing there, and spawn adds no authority
  (RS1). A grant without `load` loads nothing, and gets no spawn. In a
  development build root's session may spawn into every domain but the
  system domain; outside development a session spawns into its own
  principal's domains where its manifest grants it a code facet with
  `load`, and by default none does.
* **What revocation takes.** Revoking a code facet takes `spawn` with it
  over every connection (RS2); the window between the two is one record
  on the target's lane from the system domain (**Concurrency and
  failure**).
* **What the system domain is asked to hold.** A domain has at most one
  `{erx_introduce, Name}` outstanding at its domain pid, which drops and
  counts any other, so a runtime that bypasses its agent and `net_kernel`
  holds one request in the domain service at a time and can make it
  queue nothing more. Each request is a binary of at most 255 bytes that
  becomes no atom (D5), and the domain service's work for it is one name
  lookup and one `spawn_granted/3` over the requester's grant records.
  A request for a name no live domain holds builds no connection; one
  that is granted builds a connection charged as every connection is
  (D16), within both domains' `connections` limits. A domain that asks
  again as soon as each answer comes spends the domain service's time
  one request after another, as any request on its system lane can; the
  domain service's admission by a domain's share of time is the residual
  [todo-domains.md](todo-domains.md) records for facets.
* **What a target is exposed to.** The connected domain's frames, under
  the target's own funnel limits (D12), and spawns, which run the
  holder's chosen code with the target's authority. That is what the
  holder's code facet already allowed.

## Verification

QEMU cases in the `session_domain` suite, on QEMU `virt`; each passing
case is paired with a seeded failure that makes it fail:

1. **`erpc` from root's session.** In `root_1`'s `erl`,
   `erpc:call(storage@erxos, erx_blk, info, [])` returns the driver's
   term, and `rpc:call` the same; the two were connected at boot for
   `data`, so the hold came from `setnode/3`.
   Seeded: `setnode/3` ignores the port's spawn word; the call raises
   `{erpc, noconnection}`.
2. **The first call makes the connection.** Toward `pcie@erxos`, which
   root's session has no connection with and whose node name sorts
   before `root_1`'s, `lists:member(pcie@erxos, nodes())` is `false`, the
   first `erpc:call(pcie@erxos, erlang, node, [])` returns `pcie@erxos`,
   and it is then in `nodes()`. The suite's manifest gives the PCIe
   domain room for one more connection.
   Seeded: `net_kernel` keeps stock's name comparison for an `erx` node;
   the accepted connection is refused with `nok_pending` and the first
   call raises `{erpc, noconnection}`.
3. **A gen call through `erpc`.** `erpc:call(storage@erxos, gen_server,
   call, [Name, Request])` to a registered server of the storage domain
   answers.
   Seeded: as in case 1.
4. **The scope refuses.** From an app's session, which holds no code
   facet, `erpc:call(storage@erxos, erlang, node, [])` raises
   `{erpc, noconnection}` and `nodes()` stays without `storage@erxos`.
   Seeded: a `spawn_granted/3` that answers `true` for every session; the
   call succeeds.
5. **Grant and revocation follow.** Root's session grants an app's
   session its code facet with `erx_domain:grant/4`, narrowed to
   `missing` and `put`; from the app's session, connected to the storage
   domain once it asks, `erpc:call(storage@erxos, erlang, node, [])`
   raises `{erpc, noconnection}` while `net_adm:ping(storage@erxos)`
   answers `pong`. Root then replaces the grant with one listing `load`:
   the same call answers, over the same connection. Root revokes it: the
   call raises `{erpc, noconnection}` again and `storage@erxos` stays in
   `nodes()`.
   Seeded: a `may_load/3` that ignores the grant's operations, under
   which the first call answers; and a domain service that does not
   re-evaluate on a grant change, under which the second call fails.
6. **Boot order.** At boot the first answer to `node().` typed in `erl`
   at the UART's first prompt is `root_1@erxos`.
   Seeded: a console that starts its first shell at boot; the answer is
   `system@erxos`.
7. **Rescue.** With the session template's release made unbootable, the
   UART shows the reason line and the system domain's command shell.
   Seeded: the rescue rule disabled; no prompt appears and the case times
   out at its checkpoint.
8. **No rescue without the facet.** With the UART's `secure` flag
   cleared in a development manifest, the same failure shows the reason
   line and no system shell.
   Seeded: a rescue given regardless of the facet; the system's prompt
   appears.

Host tests:

* `spawn_granted/3` and `may_load/3` over the combinations RS1 names.
  Seeded: a scope that holds the system domain, and a `may_load/3` that
  ignores the operations; each fails a case.
* The domain pid's admission of `{erx_introduce, Name}`: the first
  request of a domain passes, a second while it is outstanding is
  dropped and counted, and one after the answer passes. Seeded: a domain
  pid that does not clear the outstanding request at the answer; the
  third request is dropped and the case fails.

The QEMU harness's production checkpoints change once: their shell
checkpoint becomes root's session's prompt, and a suite that types into
the system shell takes it from the menu's `s`, as
`tools/lib/erx/apps.rb` already does after root's session.

## Interfaces

| Interface | Shape |
| --- | --- |
| `erx_domain_core:may_load(Grant, Target, State) -> boolean()` | the one decision of a load into another domain, and of spawn through it |
| `erx_domain_core:spawn_granted(Holder, Target, State) -> boolean()` | the one decision of RS1 |
| `{erx_introduce, self(), Node}` | setup process to its agent, a local message |
| `{erx_introduce, Name}` | agent to its domain pid; `Name` a binary of at most 255 bytes; one outstanding per domain |
| `{erx_introduce_answer, introduced \| refused}` | domain pid to agent, once for each request, in order |
| `{erx_connection_up, ..., Area, Spawn}` | the existing record of [design-domains.md](design-domains.md#messages-between-the-domain-service-and-a-runtime), with `Spawn`, a boolean, last; the agent passes it to the lane port's open, and `setnode/3` writes the hold from it |
| `{erx_spawn_grant, Peer, Spawn}` | domain pid to agent, for a connection that is up whose answer changed |
| `erx_dist:setup/5` | asks its agent for an introduction and waits; never owns a connection |
| edit 84 of [design-runtime.md](design-runtime.md#the-edits-outside-syserxos) | `net_kernel` gives an accepted connection to an `erx` node the node's pending entry, whatever the two names |

## Alternatives considered

* **The system domain decodes results unsafely for `erpc`.** It would
  let any domain grow the system domain's atom table, which D5 exists to
  prevent.
* **A `spawn` right declared per pair in the manifest.** A second list
  beside the code facets' grants that must agree with them; the code
  facet's grant already says where a session may run code.
* **Spawn decided from facet presence and scope alone.** A code facet
  that may only ask which modules the store lacks would then run code
  wherever its scope reaches, which its grant forbids.
* **Spawn decided once per connection.** A code facet granted to a
  running session would give no spawn over the connections it already
  has, and a revoked one would leave spawn in place until the
  connection ends: code execution outliving the authority it came from.
* **The setup process owning the connection it asked for.** It needs its
  own copy of the owner's steps, a handoff from the agent, and an
  arbitration between that handoff and a connection reaching the
  acceptor for another reason. Taking every connection on the accepted
  path, with `net_kernel` giving it the pending entry, needs none of the
  three.
* **The agent writing the hold with `erx:export/3` before handing the
  connection to `net_kernel`.** The export needs a connected entry, and
  once the entry is connected the port can read frames; only the call
  that connects the entry can write the hold before the first read.
* **Introduce root's session to every configured domain at its start.**
  It spends a connection on each side whether or not root ever calls,
  and configured domains have few (`connections 6` for the storage
  domain in the development manifest).
* **An explicit `erx_domain:introduce/1` before the first call.** It
  needs an `introduce` export on each domain pid and a step stock OTP
  does not have; the carrier's `setup/5` is the step stock OTP already
  takes.
* **Keep the system domain's command shell at boot.** It leaves the first
  prompt at boot in the system domain, the trap the failed `erpc` came
  from.

## Open decisions

1. **The console's size from root's session.** `erx:console_size/2`
   works only in the system domain. Recommendation: `stty rows R columns
   C` in root's session sets its tty's size, as on FreeBSD, and the
   console's value stays for its own shells; settle it with the tty
   design rather than here.

## Sources

Read for this design, in this tree: `abi/services/code.txt`,
`erlang/apps/erx/src/erx_console.erl`,
`erlang/apps/erx/src/erx_connections.erl`,
`erlang/apps/erx/src/erx_dist.erl`, `erlang/apps/erx/src/erx_facet.erl`,
`erlang/apps/erx_code/src/erx_code_facet.erl`,
`erlang/apps/erx_domain/src/erx_domain_app.erl`,
`erlang/apps/erx_domain/src/erx_domain_core.erl`,
`erlang/apps/erx_domain/src/erx_domain_pid.erl`,
`erlang/apps/erx_shell/src/` (the command modules),
`config/manifest/development.txt`,
`config/manifest/raspi4b-development.txt`,
`otp/erts/emulator/beam/dist.c` (`setnode/3`),
`otp/erts/emulator/sys/erxos/erx_exports.c`,
`otp/erts/emulator/sys/erxos/erx_lane_drv.c`,
`otp/lib/kernel/src/net_kernel.erl`, `otp/lib/kernel/src/erpc.erl`,
`otp/lib/kernel/src/rpc.erl`,
`otp/erts/emulator/beam/erl_proc_sig_queue.c`, `tools/lib/erx/apps.rb`.
Unverified, and checked by verification case 2: that `net_kernel`'s
takeover keeps the connection id ERTS gave the pending entry when it
queued the spawn, so the queued signals go out on the accepted
connection.
