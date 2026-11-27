# Root's session: administering the machine from a session domain

Root administers an erXos machine from a shell at a console line: the
UART, the host link's `console` line, and in a development build an SSH
login of stage 1. This document says where that shell runs, what it
holds, how stock OTP's calls into other domains (`erpc`, `rpc` and the
`gen` calls run through them) work from it, what the console line shows
from boot until root's session has it, and what the line offers when
root's session cannot start. Its one new rule is that **a session may
spawn into exactly the domains it may load code into**; everything else
reuses what [design-live.md](design-live.md#the-console),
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
* **Root's session already may run code in other domains, by loading
  it.** A code facet loads modules into the domains of its scope, which
  one pure function fixes when the domain service mints the facet:
  `all`, every domain but the system domain, for a system-shell
  principal in a development build, and otherwise `{principal, P}`, the
  principal's own domains, resolved at each use
  ([design-live.md](design-live.md#one-load-three-routes), V11). The
  inspect facet's scope is built the same way
  (`erx_domain_core:inspect_scope/3`,
  `erlang/apps/erx_domain/src/erx_domain_core.erl:442-458`); the code
  facet's `code_scope/3` is designed and not built, and the development
  manifests grant root's session the install facet, whose scope is the
  system domain alone, but no code facet yet.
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
4. **No new authority.** A session spawns only where it could already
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

### Spawn follows the code scope

**The construction.** Running code in a domain is one right with two
routes: loading a module into it through a code facet, and spawning a
process in it. The domain service decides both with one pure function,
the code facet's scope. When the domain service introduces two domains,
for whatever reason, it gives each side `spawn` on the other exactly when
the other is in its code facet's scope; a domain that holds no code
facet spawns into no domain but those it created. Nothing else decides
who may spawn where.

`erx_domain_core:spawn_granted(Holder, Target, State) -> boolean()` is
that decision: `true` when `Holder` holds a code facet and `Target` is in
its scope, which is `code_scope/3`'s answer resolved against the domain
service's records at the moment of the introduction; `false` otherwise,
and always `false` for the system domain as `Target`, since no code
facet's scope holds it (V11). It reads only its arguments.

The consequences, each without a rule of its own:

* **Every introduction carries it.** The four cases of
  [Introduction and connection down](design-domains.md#introduction-and-connection-down)
  stay four. Whether the connection was made for a facet (root's session
  and the storage domain, for `data`), at a domain's creation, by an
  explicit introduction, or by the carrier's request below, the domain
  service evaluates `spawn_granted/3` both ways and tells each side in
  its `erx_connection_up`. So the storage domain, already connected to
  root's session for `data`, exports `spawn` to it, and no list of "which
  connections grant spawn" exists to fall out of date.
* **The owner writes the export.** The target's connection agent, a
  process of the target's own runtime, reads the grant in
  `erx_connection_up` and calls `erx:export({domain, Self}, [spawn],
  Peer)` before it hands the connection to `net_kernel`, so the export
  exists before the first frame from the peer is read. This is R7's
  third site, at the word of the domain's correspondent, exactly as the
  export to the spawner is written at the word of the boot information
  the system domain wrote ([design-runtime.md](design-runtime.md#connections-in-erts)).
  No fourth writer appears and D4 holds as stated. A runtime that does
  not write it denies only spawns into itself.
* **The export ends with the connection.** Holders end at a
  connection's end (R7), so when either domain ends, or the target is
  restarted under its row, the right goes, and the next introduction
  decides again against the new incarnation.
* **Scopes follow principals.** In a development build root's session's
  scope is `all`: every configured domain, every app's session and
  root's other sessions. Elsewhere a session's scope is its principal's
  own domains, which for the system principal are the configured
  domains. Whichever scope a manifest gives a session's code facet, it
  gives the same for spawn.

The development manifests grant root's session template a code facet,
as [design-live.md](design-live.md#one-load-three-routes) designs; that
grant is the allow-list entry that turns the rule on for root.

### Connections on demand: the carrier asks

Stock OTP connects on first use: a send, link, monitor or spawn toward
an unconnected node, `net_kernel:connect_node/1` and `net_adm:ping/1`
all reach the carrier's `setup/5` through `net_kernel`. erXos keeps that
one funnel and changes only what `erx_dist:setup/5` does:

1. Its process sends the domain's domain pid, over the system
   connection, `{erx_introduce, Name}`, `Name` the node's name as a
   binary, never an atom, so neither the request nor its refusal makes an
   atom in the system domain (D5).
2. The domain pid passes it to the domain service with the requester's
   domain id, which it knows as the domain's correspondent; the request
   carries no identity of its own. The domain service finds the live
   domain bound to `Name` among the names it has bound, without making
   an atom, and introduces the two when `spawn_granted(Requester,
   Target, State)` holds. That is the introduction table's existing case
   of a spawn right granted by the domain service's own policy, so the
   table keeps its four cases and the request needs no `introduce`
   export.
3. Otherwise it answers `{erx_introduce_refused, Name}`: for a name no
   live domain holds, the system domain's node, a target outside the
   scope, and either side at its `connections` limit alike, so the
   answer tells the requester nothing its inspect facet does not.
4. On the introduction, the requester's agent hands the new connection to
   the waiting setup process, which completes it as `accept_connection/5`
   completes one the acceptor received, so the signals ERTS queued on
   the pending connection, the spawn that triggered it among them, go out
   on it. On a refusal, or after `net_kernel`'s setup time, the process
   ends as it does today, and ERTS answers what waited as for a node it
   cannot reach.

`net_adm:ping/1` answers from `nodes()` after `net_kernel:connect_node/1`,
so a node it may be introduced to answers `pong`, as on stock OTP, and
every other node `pang`. In the system domain every live domain is
already connected, so its `setup/5` has nothing to ask and fails at once.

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
| `code` | loads into the domains of its scope, and with it spawn into them | `load -d`, `erpc`, `rpc` |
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
| **RS1.** A domain spawns into another only where it may load code, or into a domain it created | `spawn` toward a domain is exported only to the system domain, the spawner, and a peer whose connection the domain service introduced with the grant, which it gives only when `spawn_granted/3` holds | a grant decided anywhere but `spawn_granted/3`; an export written from a frame; a grant kept across a connection's end | `spawn_granted/3` over every combination of holder (session with and without a code facet, configured domain, app session), principal, development flag and target (the system domain, own principal, another principal); the QEMU refusal case below |
| **RS2.** No prompt of the system domain appears at a console line unless asked for from the menu or given as the rescue | the console starts the system domain's command shell only from the menu's `s` and from the rescue rule | a console that starts its first shell at boot again | the boot-order case below |
| **RS3.** The rescue shell appears only at a login that holds the system-shell facet | the rescue rule reads the login's facet | a rescue given to every login | the rescue cases below |

## Concurrency and failure

* **Two calls toward one node.** `net_kernel` keeps one pending
  connection per node, so one `setup/5` runs and the other calls wait on
  it, as on stock OTP.
* **A connection made for another reason while `setup/5` waits.** A
  facet granted at that moment can introduce the same two domains. The
  domain service makes one connection for both, since a connection that
  already joins two domains is reused, and the agent hands it to the
  waiting setup process, the one `net_kernel` is waiting on for that
  node, rather than to the acceptor.
* **The target ends during the introduction.** The plan fails whole
  ([design-domains.md](design-domains.md#introduction-and-connection-down)),
  the domain service answers `{erx_introduce_refused, Name}`, and the
  call fails as toward an unreachable node.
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
| `erpc:call(N, ...)`, `rpc:call(N, ...)` from a session, `N` outside its code scope, unbound, ended, the system domain's node, or at a `connections` limit | `erpc` raises `{erpc, noconnection}`, `rpc` returns `{badrpc, nodedown}`, `net_kernel:connect_node/1` returns `false`, `net_adm:ping/1` `pang`; no child runs |
| a spawn into a connected domain outside the scope | `SPAWN_REPLY` with `noconnection`, as today |
| `erpc` or `rpc` from the system domain whose result names an atom the system domain lacks | `exit({signal, {erx_foreign_reason, Bin}})` from `erpc`, `{badrpc, {'EXIT', {erx_foreign_reason, Bin}}}` from `rpc` ([design-domains.md](design-domains.md#compatibility-and-migration)) |
| `gen_server:call({Name, N}, ...)` toward another domain | exits with `noproc` at once: a registered name never crosses |
| input typed at a console line before root's session has it | dropped, with one line saying so |
| root's session cannot start, at a login without the system-shell facet | one line saying why, then the login prompt |

## Security

* **What leaves the system domain's reach.** No code moves; what shrinks
  is the system domain's interactive exposure. No prompt with the system
  domain's authority appears at a console line unless the operator asks
  for it from the menu, or as the rescue at a login that already holds
  the system-shell facet (RS2, RS3). Root's calls into other domains run
  from the session, so the system domain decodes none of their results.
* **What the console keeps.** The UART's driver and its emergency
  writers, the line, the menu, the logins, the master's end of each
  session's tty, and the system-shell facet and its tty (V6).
* **What root's session gains.** `spawn` into the domains of its code
  facet's scope and the connections to reach them. A code facet already
  loads arbitrary modules into those domains, whose `on_load` runs at
  load, so spawn adds no authority to a session that holds one (RS1);
  a session without a code facet gains nothing. In a development build
  that is every domain but the system domain; outside development, a
  session's own principal's domains.
* **What the system domain is asked to hold.** Each `{erx_introduce,
  Name}` is one message on the system connection, within `system_lane`,
  carrying a binary; the domain service makes no atom of it (D5). An
  introduction builds a connection charged as every connection is (D16),
  within both domains' `connections` limits.
* **What a target is exposed to.** The connected session's frames, under
  the target's own funnel limits (D12), and spawns, which run the
  session's chosen code with the target's authority. That is what the
  code facet already allowed.

## Verification

QEMU cases in the `session_domain` suite, on QEMU `virt`; each passing
case is paired with a seeded failure that makes it fail:

1. **`erpc` from root's session.** In `root_1`'s `erl`,
   `erpc:call(storage@erxos, erx_blk, info, [])` returns the driver's
   term, and `rpc:call` the same.
   Seeded: the storage domain's agent writes no export on the grant;
   the call raises `{erpc, noconnection}`.
2. **The first call makes the connection.** Toward a domain `root_1` is
   not connected to (the USB domain), `lists:member(N, nodes())` is
   `false`, the first `erpc:call(N, erlang, node, [])` returns `N`, and
   `N` is then in `nodes()`.
   Seeded: a `setup/5` that ends once the node is up instead of owning
   the connection; the first call fails with `noconnection` and only the
   second succeeds.
3. **A gen call through `erpc`.** `erpc:call(storage@erxos, gen_server,
   call, [Name, Request])` to a registered server of the storage domain
   answers.
   Seeded: as in case 1.
4. **The scope refuses.** From an app's session, which holds no code
   facet whose scope holds the storage domain,
   `erpc:call(storage@erxos, erlang, node, [])` raises
   `{erpc, noconnection}` and `nodes()` stays without `storage@erxos`.
   Seeded: a `spawn_granted/3` that answers `true` for every session; the
   call succeeds.
5. **Boot order.** At boot the first answer to `node().` typed in `erl`
   at the UART's first prompt is `root_1@erxos`.
   Seeded: a console that starts its first shell at boot; the answer is
   `system@erxos`.
6. **Rescue.** With the session template's release made unbootable, the
   UART shows the reason line and the system domain's command shell.
   Seeded: the rescue rule disabled; no prompt appears and the case times
   out at its checkpoint.
7. **No rescue without the facet.** With the UART's `secure` flag
   cleared in a development manifest, the same failure shows the reason
   line and no system shell.
   Seeded: a rescue given regardless of the facet; the system's prompt
   appears.

A host test runs `spawn_granted/3` over the combinations RS1 names,
seeded with a scope that holds the system domain, under which the test
fails.

The QEMU harness's production checkpoints change once: their shell
checkpoint becomes root's session's prompt, and a suite that types into
the system shell takes it from the menu's `s`, as
`tools/lib/erx/apps.rb` already does after root's session.

## Interfaces

| Interface | Shape |
| --- | --- |
| `erx_domain_core:spawn_granted(Holder, Target, State) -> boolean()` | the one decision of RS1 |
| `{erx_introduce, Name}` | runtime's setup process to its domain pid; `Name` a binary |
| `{erx_introduce_refused, Name}` | domain pid to the setup process |
| `{erx_connection_up, ..., Area, Spawn}` | the existing record of [design-domains.md](design-domains.md#messages-between-the-domain-service-and-a-runtime), with `Spawn`, a boolean, last |
| `erx_dist:setup/5` | asks for an introduction and completes the connection it makes |

## Alternatives considered

* **The system domain decodes results unsafely for `erpc`.** It would
  let any domain grow the system domain's atom table, which D5 exists to
  prevent.
* **A `spawn` right declared per pair in the manifest.** A second list
  beside the code facets' scopes that must agree with them; the code
  scope already says where a session may run code.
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

1. **Spawn follows the code scope.** It gives root's session in a
   development build `erpc` into every domain but the system domain, the
   driver domains included, and outside development a session's own
   principal's domains. Recommendation: accept, since it is the
   authority the code facet's scope already gives, and grant root's
   session template the code facet in the development manifests.
2. **No system prompt at boot.** The console line shows no shell until
   root's session has it, and input typed before is dropped. It costs
   one change to the harness's shared checkpoints. Recommendation:
   accept.
3. **The rescue shell only at a login that holds the system-shell
   facet.** [design-live.md](design-live.md#the-console) gives the line
   to the system domain's command shell after any login whose session
   cannot start; this narrows it. Recommendation: accept, since
   otherwise a failed session at a line that is not secure would reach
   the system domain's authority.
4. **Direct cross-domain `gen` calls stay as D18 makes them.** `gen`
   calls into a domain run through `erpc`; direct calls reach only served
   servers by pid. Recommendation: keep D18; widening it is a security
   change.
5. **The console's size from root's session.** `erx:console_size/2`
   works only in the system domain. Recommendation: `stty rows R columns
   C` in root's session sets its tty's size, as on FreeBSD, and the
   console's value stays for its own shells; settle it with the tty
   design rather than here.

## Sources

Read for this design, in this tree: `erlang/apps/erx/src/erx_console.erl`,
`erlang/apps/erx/src/erx_dist.erl`,
`erlang/apps/erx_domain/src/erx_domain_app.erl`,
`erlang/apps/erx_domain/src/erx_domain_core.erl`,
`erlang/apps/erx_shell/src/` (the command modules),
`config/manifest/development.txt`,
`config/manifest/raspi4b-development.txt`,
`otp/lib/kernel/src/erpc.erl`, `otp/lib/kernel/src/rpc.erl`,
`otp/erts/emulator/beam/erl_proc_sig_queue.c`, `tools/lib/erx/apps.rb`.
Unverified, and checked by verification case 2: that a `setup/5`
process can own a connection the acceptor did not receive and release
the signals `net_kernel` queued on the pending connection.
