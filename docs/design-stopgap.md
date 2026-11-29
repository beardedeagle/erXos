# Stopgaps no other design carries

Each component here is a stopgap: the roadmap replaces it, and CLAUDE.md's rule for what a
stopgap promises binds it. No release ships littlefs, which erXos's F2FS replaces before 0.2
([No release ships littlefs](#no-release-ships-littlefs)); no drive serves it
([littlefs on a drive](#littlefs-on-a-drive)), and a release ships no stopgap of this document. The kernel the first release runs on,
Fiasco, and `liberx`'s backend over it are [design-fiasco.md](design-fiasco.md)'s, and the
sections of that backend named below are there.

## littlefs in the storage domain

**The NIF form.** Until F2FS replaces it, littlefs runs as a NIF behind the `erx_fs` callback module, the seam the design names, in the
domain that holds the data window: the storage domain, which the development manifest configures as an interpreter service
domain with the `block` unit and runs `erx_blk` and `erx_storage` (`erx_blk_sup` and `erx_storage_data` under `erx_storage_sup`). The system
release ships neither application, so a manifest that leaves the `block` unit with the system domain runs no block
driver and serves no `/data`. The Erlang side is the
port's, and only the glue below differs. The storage domain serves the tree as the `data` service, of the `files`
interface, whose facets the manifest grants to the system domain and to root's session template: each grant is
read-write over the whole of `/data`, so every session of root's principal reads and writes all of it, which a
development build's trusted code allows and no release runs (property 16 of [design-system.md](design-system.md) holds both ends to the
protocol's frame floor).

A process running a dirty NIF cannot run its receive loop, so two share the work. The **owner** takes clients' requests, one at a time, and never
blocks. The **worker**, linked to it, alone calls the littlefs NIF, on a dirty I/O scheduler, one operation at a time.

littlefs reads and programs whole sectors. Its `erase` returns success with no request, since a block device erases nothing. **One block request**,
from a read, program or sync callback:

1. The callback allocates a NIF resource holding a state word, starting *pending*, a result and a buffer. A program copies its bytes into the buffer.
2. It posts `{erx_lfs_block, Op, Sector, Count, Ref}` to the owner with `enif_send`, where `Ref` is the resource term and `Sector` is `(Block * BlockSize + Off)
   / SectorSize`. If `enif_send` reports the owner dead, it fails at once.
3. It waits on the request's condition variable, under its mutex, until the state leaves *pending* or the deadline passes;
   the mutex and condition variable are musl's, over `erx_umtx_wait` and `erx_umtx_wake`.
4. The owner translates `Op` into the [block service's request](design-storage.md#interfaces): `{read, Sector, Count}`; `{write, Sector, Bytes}`, with
   `Bytes = payload(Ref)`, a short NIF returning the buffer as a binary; or `flush`. It sends with a monitor and a reply tag, remembers the one
   outstanding `{Tag, Ref}`, and returns to its receive. The resource stays private to the owner.
5. On the answer it calls `complete(Ref, Result)`, a short NIF that copies any read bytes into the buffer, stores `ok` or `error`, under the mutex moves the state from
   *pending* to *done*, and signals the condition variable.
6. The callback, on *done*, copies a read's bytes into littlefs's buffer and returns 0, or `LFS_ERR_IO` for `error`.

**No dirty-scheduler deadlock.** Steps 4 and 5 and `erx_device` run on normal schedulers, and interrupts arrive by the dispatcher. One operation holds
one dirty thread, and nothing it waits for needs a second. To keep that true, the owner makes no synchronous call; the owner and driver use no file
operation, and no `logger` handler writes to `/data`; `complete` and `payload` are not dirty NIFs.

**Failure has one answer: the storage domain ends.** Any block failure (an error answer, a request the owner refuses, or a deadline: the callback
moves the state from *pending* to *ended*, and a lost swap means the request is done) breaks the NIF's volume, so the operation and every later one
answer `{error, eio}`. The NIF's flag is the one record of it: the worker reads it (`broken/1`) after each operation and ends when it is set. The
worker's end, the window's, or a mount that fails ends the owner. `erx_storage_data` and `erx_storage_sup` restart nothing (their children are permanent
and their restart intensity is 0), so the end escalates to `erx_storage`, a permanent application, and ends the node and the domain. Every queued
request answers `{error, eio}`, and nothing in the domain replays or remounts. The block driver recovers under the mounted volume as [design-recovery.md](design-recovery.md#storage) gives every block device: its core
resets the device in place, and its supervisor, with the service ahead of the device process, restarts that process after its hold, so a
reset or a restart alone does not end the domain. What a reset may have lost does: nothing promises that a reset keeps writes the device's
volatile cache holds and has already answered `ok`. So each window of the block service (`erx_blk_window`) keeps whether it holds a write
answered `ok` that no flush it sent since has covered; the device process tells it of every reset in the stream of its answers, and the
process's end is a reset the window sees through its monitor. At a reset a window with no such write carries on, sending its next request to
the next device process, and a window with one ends, so the windows the volume mounted on never vouch for a write across a reset. A request
outstanding when the device process ends answers `{error, eio}`. A stop, start or restart through `storage_ctl` is the system domain's, and the
supervisor counts no restart for it; to the windows it is a device process's end like any other. So a reset or restart while littlefs has
nothing outstanding and has synced every write is not seen by littlefs, and one that may have lost an answered write breaks the volume at its
next block request, which ends the domain.
The domain service restarts the domain, at most its row's intensity (`restarts 5`, `restart_period_s 600`) in a period, holding a
restart past it until the oldest leaves the period ([design-system.md](design-system.md)): creation gives it the device again, the driver resets it, and littlefs mounts the volume afresh. The owner
answers its start only once the volume has mounted, so `/data` is mounted, and the domain reports ready, only over a mounted volume, and a mount that
fails fails the domain's boot. A delayed old write cannot race a newer one, since none outlives the domain that issued it, and littlefs's power-loss
design handles the cut. A late `complete` loses its swap and does nothing; the term keeps the buffer alive. `design-storage.md`'s rule, which remounts
once every outstanding request is answered, belongs to the port.

**`/data` for other domains.** The volume is also the files service `data`, which the manifest grants to the system domain and to root's session
([design-files.md](design-files.md)). Its mint, an `erx_fs_mint`, the module of every files service mint of the storage domain, is the third child of `erx_storage_data`, after the volume and the local grant, and names
itself the service's mint before the domain reports ready. It takes only a mint request in the system domain's envelope and drops anything else. For
each one it starts an `erx_fs` grant of the volume's tree, read-write, whose client is the grantee's domain id, so the grant takes frames only in that
domain's envelope and with that domain's names. The grant exports itself to the grantee, with `send` alone, before its start returns, so no answer
names a grant the grantee cannot reach; a refused export is the mint's answer, and no grant is left. A grant for any domain but the system domain
monitors this domain's connection to the grantee (`erx_connections:connection/1`) before the export and ends with it: a grantee's restart is a new
domain id over a new connection, and no grant of the old incarnation remains to take its frames. The system domain's grant lives as long as the
storage domain. The grants are temporary children of a supervisor linked to the mint, so a grant's end, by its connection or its heap bound, ends
nothing else, while the volume's end ends the mint and every grant, and the domain's restart answers new mint requests over the new volume. Of the
facet row's limits a grant applies three: `in_flight`, the most requests it holds at once (at most `erx_fs_grant`'s 64); `max_request`, the largest
message size it agrees to at `version`, which it advertises but does not check against each frame (at most 9P's 65,560; a row below 9P's least, 4,096, is refused with `{error, einval}`); and `max_heap_size`,
its process's heap bound in words, shared binaries included. `reductions` and `period_ns` bind no grant, as they bind no facet yet. The grantee's
namespace reads its `data` grant at each lookup, so the mint keeps no record of what it handed out. The volume's `packages/` directory is
the files service `packages` ([design-packaging.md](design-packaging.md#where-a-package-lies)), with a mint of its own beside `data`'s that
works the same way: each of its grants roots at `packages/`, or at `packages/installed/` when its row states `tree installed`, as the
app template's does (`erx_storage_data`'s rule, which `erx_lfs:subtree/3` applies), and takes no `.` or `..` as a name, which the grammar refuses in every walk, so it reaches nothing else
of the volume, and the mount makes both directories when the volume lacks them. Only a domain the manifest grants `data`
mounts its `data` facet at `/data`, read-write and on the tree `data`, with `erx_ns:mount_facets/1` ([design-files.md](design-files.md), "A
facet's mount"): the system domain's domain service once it has read the manifest, and a session domain as `erx_session` starts
(`erx_session_app`), from the names of its granted facets its ready answer carries. The mount names the facet, never a grant, so every lookup
under `/data` goes to the grant the domain's facet registry holds for `data` at that moment. Before the first grant arrives and while the storage
domain is down, `/data` answers `eio`; once the restarted storage domain's mint has installed a new grant, the next open reaches the volume
again, while a descriptor opened before the restart keeps failing with `eio` and its writer opens the file again. A domain the manifest grants
no `data`, such as every domain of a board with no storage driver, has no `/data` mount, and finds the root's empty, read-only `/data`
directory there.

## Verification

| Case | Seeded failure, and what it shows |
| --- | --- |
| **littlefs**: a file operation under `+SDio 1` with a block read in the callback completes | `complete` made a dirty NIF: the deadline fires |
| littlefs: an injected block error fails that operation as unknown, and the next is `{error, eio}`; the driver killed under load: no later writes reach it, and after a reboot a file synced earlier is there; a littlefs worker killed ends the storage domain, whose restart mounts `/data` afresh with a file written earlier (the driver_domains suite); a block device process killed while littlefs is idle and synced is restarted after its hold and littlefs's next request succeeds, and one killed with a write answered and not synced ends its window and so the storage domain (`erx_driver_ctl_tests`, on the host) | the error swallowed: success claimed. The owner resends: a later write is counted. Sync skipped: the file is lost. The window kept across a reset that found it holding an unflushed write: a flush answers `ok` over a write the stand-in's volatile part dropped |

## No release ships littlefs

erXos's F2FS replaces littlefs on the data partition and the vault's
partition before 0.2, the first release
([plan.md](plan.md#m13-erxoss-f2fs)), and `littlefs/`, its NIF and
its host formatter are deleted then
([design-f2fs.md](design-f2fs.md#replacing-littlefs)). Until then it is
the current implementation behind `erx_fs`, and only CLAUDE.md's rule
for a stopgap binds it, for the trusted workloads a development build
runs. What a release commits to for the data partition belongs to what
serves it there: each grant of the partition's services rooted at one
client's tree ([design-files.md](design-files.md#building-binding-and-mounting)),
and the mount, failure and durability rules of
[design-storage.md](design-storage.md#read-write-storage) and
[design-f2fs.md](design-f2fs.md), under erXos's F2FS.

## littlefs on a drive

No drive serves littlefs. The media domain's probe names a littlefs
volume and refuses it as not served
([design-drives.md](design-drives.md#littlefs-named-and-refused)), in
every build. littlefs's C would need a sub-space of its own for each
volume to keep a crafted stick from ending the media domain, and a
mechanism built only for a stopgap that F2FS replaces at M13's switch
has no consumer. littlefs serves the data partition alone, as the NIF
form above, in development builds, until that switch.
