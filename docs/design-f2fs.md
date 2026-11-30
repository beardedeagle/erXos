# erXos's F2FS

erXos's main read-write file system is F2FS, Linux's flash file system,
implemented afresh in Erlang and supported at tier 1. It serves the data
partition and the vault's partition behind the `erx_fs` interface that
littlefs serves, and it writes and reads Linux's on-disk format: an
image erXos writes passes `fsck.f2fs` and mounts in Linux, Linux replays
the roll-forward records of the files erXos synced, and erXos mounts what
Linux and `mkfs.f2fs` write, replaying Linux's records in turn. This
document is the design: what erXos writes, reads and refuses, the
processes and their state, the pure core that plans every change before
it is applied, durability and recovery, space and the cleaner, the
interface, the parsers and their fuzz targets, and the tests that check
it all: on the host against a reference model and the corpora, and
against Linux in the oracle guest, power cuts included.
Storage as a whole, the block driver and the partitions are
[design-storage.md](design-storage.md); the file protocol and the
`erx_fs` behaviour are [design-files.md](design-files.md); the ordered
end that freezes storage is [design-system.md](design-system.md#shutting-down).

Decisions every reader of this document needs, each stated in full
where it links:

* **The durable view is never overwritten.** No write lands on a block
  or node id the last committed checkpoint and its roll-forward chain
  reference: a log takes only a free section and appends through it,
  and only a checkpoint's commit frees a section or a node id
  ([The construction](#the-construction)).
* **One process owns a volume, and every decision is a pure step** from
  the volume's state to the next state and a plan of block writes and
  flushes, validated whole before a block is written
  ([One process owns a volume](#one-process-owns-a-volume)).
* **A record's commit block is written over its own pre-image**, so a
  cut leaves one of two whole blocks and erXos, Linux and `fsck.f2fs`
  all read the same record or none ([fsync](#fsync)).
* **A chain never spans a mount.** Recovery is a pure replay in memory;
  a read-write mount commits it with the mount checkpoint before it
  admits a write ([A chain never spans a mount](#a-chain-never-spans-a-mount)).
* **Linux's format, erXos's rules.** The bytes are Linux v7.3.4's
  format, from the clean room's facts records; which features and flags
  erXos reads and writes, when an `fsync` is a record, and what a mount
  refuses are erXos's own rules, each with its consumer
  ([Scope](#scope-features-and-forms)).
* **One representation per kind.** erXos writes files and directories
  as blocks and symlinks inline, and none of Linux's optional forms; it
  reads every form Linux writes by default
  ([Scope](#scope-features-and-forms)), writes an inline inode it
  changes back with its inline bytes, and converts an inline file or
  directory to blocks in the step that first changes its contents
  ([Directories](#directories)).
* **Sections are the logs' unit.** erXos formats every volume with
  one-segment sections, 2 MiB, as `mkfs.f2fs` does by default, and sizes nothing to the card; every log takes whole
  sections, cleaning moves whole sections and the reserves count
  sections, so a volume another writer formatted with any section size
  Linux accepts mounts read-write. Two logs are written on every
  medium, one for nodes and one for data
  ([Sections and logs](#sections-and-logs)).

## Context

### What erXos matches

The behaviour matched is Linux v7.3.4's F2FS driver and f2fs-tools
1.16.0's `mkfs.f2fs` and `fsck.f2fs`, for 4096-byte blocks. Linux ties
the F2FS block size to its page size, and f2fs-tools supports only 4 KiB
blocks ([F 2], [T 85]), so a 4 KiB block is the whole of what any
4 KiB-page Linux mounts. The requirements are that F2FS is the main file
system with tier 1 support, that it supports the Linux format with full
Linux compatibility, roll-forward records written and replayed included,
and that its format facts come only from the sources below.

**The clean room.** Linux's F2FS and f2fs-tools are GPL-2.0, and
f2fs-tools' headers are also LGPL-2.1. None of their code, comments or
structure reaches the design or the implementation. What erXos knows of
them comes from three facts records, written by separate facts writers
who read the GPL sources and recorded interface facts in their own words:

* part 1, the on-disk format, 70 facts
  (`~/erxos-history/notes/research-f2fs-format.md` at history commit `e38149b`, 2026-11-15, SHA-256
  `594e13e7756fc73ece9398c33ea16d764ce98274be7e11810f96e6520c0e1830`),
  cited here as [F n];
* part 2, writing, checkpoints and recovery, 85 facts and 20 crash states
  (`~/erxos-history/notes/research-f2fs-recovery.md` at history commit `e38149b`, SHA-256
  `fe95b138e0d549a57b014a95410b245329691903f5de6d22bc6ba494590f94fb`),
  cited as [R n] and its crash states as [C n];
* part 3, what f2fs-tools makes and checks, 94 facts
  (`~/erxos-history/notes/research-f2fs-tools.md` at history commit `e38149b`, SHA-256
  `f8bbc30276669bfcabe67a3db584ef5aa96dbfe2b41db531f000244599bc3b63`),
  cited as [T n]. This design was written against that file without its
  final Erratum section (SHA-256
  `c58e6dc69876181768cf707c6d573fb754b8351f01cd1bc2adb89d655e4ce9ae`,
  not kept in the history repository); the erratum is the record's only
  change, and it corrects [T 13]: the SIT bitmap leaves the checkpoint
  header at a little over 3 TiB, not 6.4 TiB
  ([Testing on the host](#testing-on-the-host)).

Two other sources are allowed. Fuchsia's Rust read-only library
`src/storage/f2fs_reader`, BSD-licensed (each file's header: "Copyright
2025 The Fuchsia Authors ... BSD-style license"), confirms the CRC
(`superblock.rs` l.17-27), the superblock and checkpoint header layouts
(`superblock.rs` l.29-79, `checkpoint.rs` l.26-51), a reader's own
feature mask (`superblock.rs` l.82-96, l.127) and a reader's bound on
the version bitmaps (`superblock.rs` l.155-174, `checkpoint.rs` l.60-61,
l.106-130); the copies read were fetched at Fuchsia commit
`6478165d12ab3164d09b3e81551ff692427b5038` (SHA-256 of `superblock.rs`
`010e4ceabf9b4dae333e0bb6804ecba48a9d02d1afcd1104269691d01429d4c7`, of
`checkpoint.rs`
`34b8661aff896446c9ade8f3b2c0160e18b9b7734e7ed59065c7f3d0f6416bef`). And
black-box runs of Linux and f2fs-tools in the oracle guest settle what
the records leave open. Fuchsia's C++ `src/storage/f2fs` and `fstool` are
not sources: their structure follows Linux's, and fstool's authors cite
GPL material. Where the f2fs_reader README disagrees with the facts
records, the records win: the second superblock is at byte 1024 of block
1, not at byte 2048 ([F 7], [T 21]), and the NAT journal lives in the hot
data log's summary, not in a node segment ([F 28]).

Everything Linux and f2fs-tools are made to do in the oracle guest is
observed as a black box, and their output is untrusted input to the host.

### The medium under the volume

The block service's window (`erlang/apps/erx_blk/src/erx_blk_window.erl`)
takes `{read, Sector, Count}`, `{write, Sector, Bytes}`, `flush` and
`{discard, Sector, Count}` from its one client and answers one request
at a time, in order. A write is answered once the controller reports it
written; a flush is answered once every write answered before it is
durable on the medium; there is no forced-unit-access write. A discard
tells the medium that the sectors' contents are no longer needed: after
it each sector reads as anything, its old bytes included. The window's
`info` gives two facts of the medium that shape how the volume writes
([design-storage.md](design-storage.md#data-model)): `max_sectors`, the
most one read or write moves, 64 sectors on virtio, eight 4 KiB blocks, and
16 on an SD card, 8 KiB; and `discard`, the most sectors one discard
covers, or `none`, which only the discard stage reads
([Discards](#discards)). The storage design assumes a medium that
writes a sector atomically and honours a flush
([design-storage.md](design-storage.md#invariants)); this design's
correctness rests on those two assumptions and on nothing else about the
medium.

What an SD card asks of a writer is measured, though on cards of 2011: in Bergmann's measurements "the most
common size for these segments is 4MB for drives in the multi-gigabyte
class", and "the drive will never erase any unit smaller than a
segment"; "on many of the better drives, five or more segments can be
open simultaneously", "but some brands can only have one or two
segments open at a time"; on one SDHC card, which kept one open,
"alternating between two segments" slowed writes "to a mere 33KB/s",
and "the smallest efficient block size for reads and writes is 64KB"
([LWN 428584](https://lwn.net/Articles/428584/)). F2FS's own
documentation "expects that the section size would be the same as the
unit size of garbage collection in FTL" (`f2fs.rst` l.785-787, section
Default Block Allocation, in [References](#references)), yet its
formatter does not size a section from the medium: `mkfs.f2fs` makes
one segment a section unless told otherwise ([T 2]), and Android's
formatter is reported never to tell it otherwise (`fs_mgr_format.cpp`,
unverified, in [References](#references)). erXos makes one segment a
section on every medium
([Formatting a volume](#formatting-a-volume)), sizing nothing to a
card, whose report of its unit need not be the one it uses (in the
same article "all cards currently seem to report 4MB segments, even
those that actually use 2MB or 8MB segments internally"). How far current A1 and A2 cards
relax the open-unit limit is unverified; the measurement of
[Performance](#performance) settles it for the Pi's card.

F2FS's records are packed, with a 64-bit `block_count` at offset 36 of
the superblock and 32-bit fields at odd offsets in NAT entries, summary
entries and dentry slots ([F 1]), and the ABI's layout language states
them in its packed storage
([design-abi.md](design-abi.md#packed-layouts)).

## Requirements

* **F2-R1.** Every image erXos writes, and every state a power cut can
  leave, passes `fsck.f2fs` and mounts in Linux v7.3.4 at the state erXos
  promised: the last completed checkpoint with every acknowledged `fsync`.
* **F2-R2.** erXos mounts read-write any image Linux v7.3.4 or
  `mkfs.f2fs` 1.16.0 writes with features and checkpoint flags erXos
  maintains, any number of segments per section (`mkfs.f2fs -s`), a
  main area of more than 16 sections and room for its mount checkpoint,
  and replays Linux's roll-forward records as Linux would, for a chain
  no longer than one erXos's own writer can leave; a longer chain fails
  the mount with a diagnostic saying that one mount in Linux makes the
  volume mountable here ([The walk](#the-walk)). Any other image whose
  features and flags it can read it mounts read-only.
* **F2-R3.** An acknowledged `fsync` survives a power cut at any later
  point, including a cut while a mount recovers it.
* **F2-R4.** No state erXos's own writes can leave shows a file bytes
  that were never written to it: no stale block of another file, no torn
  metadata accepted. An image Linux wrote shows what Linux's own mount of
  it shows, stale or torn data blocks of Linux's included ([C 10-12]).
* **F2-R5.** A read-only mount writes nothing, so a trial boot leaves
  the partition byte for byte as it was.
* **F2-R6.** A crafted image costs at most its own partition and the
  process that parses it: every structure is decoded with checked bounds,
  every traversal and every table a mount loads is bounded by the
  partition, and every reader has a fuzz target.
* **F2-R7.** Parity with littlefs over the file-semantics corpus, every
  difference a bug fixed, a documented improvement with a test, or a bug
  in littlefs recorded as such.
* **F2-R8.** A checkpoint can always be written, so a freeze and an
  `fsync` never fail for want of room, and a full volume answers
  `enospc` rather than failing.

Non-goals: encryption, compression, casefolding, verity, zoned and
multi-device volumes, block sizes other than 4 KiB, per-principal quotas
before M10 ([Quotas](#quotas)), and serving extended attributes; each is
refused or answered as [Scope](#scope-features-and-forms) says.
Converting littlefs volumes is a non-goal too
([Replacing littlefs](#replacing-littlefs)).

## Scope: features and forms

Linux keeps no mask of the features it supports: it accepts any feature
bit it does not refuse specifically ([F 54], [F 56], [T 86]). erXos's
refusal is its own rule, and it has one construction: two sets of
feature bits, **W**, the features erXos maintains when it writes, and
**R**, a superset, the features it can read. A mount is read-write only
if every bit set in the superblock is in W, read-only if every bit is in
R, and refused otherwise, with a diagnostic naming the bits. So no
feature is half supported: a feature erXos does not maintain never meets
erXos's writer.

| Feature ([F 10]) | erXos | Consumer or reason |
| --- | --- | --- |
| `EXTRA_ATTR` | W, set at format | carries the inode checksum's field |
| `INODE_CHKSUM` | W, set at format | detects a corrupt inode block wherever an inode is read |
| `SB_CHKSUM` | W, set at format | detects a corrupt superblock copy, so mount takes the other instead of a wrong geometry |
| `LOST_FOUND` | W, not set at format | a directory with no rule a writer must keep; `fsck.f2fs` reconnects unreachable files into it, which on erXos's own volumes would hide an erXos bug from the oracle ([T 76]) |
| `INODE_CRTIME`, `FLEXIBLE_INLINE_XATTR`, `QUOTA_INO`, `PRJQUOTA` | R only | images Linux distributions and Android tools make. A reader decodes nothing new: the creation time and project id are fields it ignores, the inline xattr size is one input of the inode layout ([Inodes](#inodes)), and quota files are inodes outside the tree. A writer would have to maintain them, so the volume mounts read-only |
| `ENCRYPT`, `COMPRESSION`, `ATOMIC_WRITE` | refused, even read-only | decided in [design-storage.md](design-storage.md#read-write-storage); TODO.md keeps encryption and compression as items |
| `VERITY`, `CASEFOLD` | refused | read-only verified content is EROFS under `erx_verity`; UNIX names are case-sensitive |
| `BLKZONED`, a device list, `DEVICE_ALIAS`, `PACKED_SSA`, `RO` | refused | no zoned or multi-device media; layouts not studied |
| any other bit | refused | unknown |

The sets carry one dependency: `PRJQUOTA`, `INODE_CHKSUM`,
`FLEXIBLE_INLINE_XATTR` and `INODE_CRTIME` each need `EXTRA_ATTR`, as
Linux's inode reads require and `mkfs.f2fs` enforces ([T 8], [T 92]), so
a superblock with one of them and without `EXTRA_ATTR` is refused.

Checkpoint flags follow the same construction: a closed set of flags a
mount accepts, every other flag refused with a diagnostic naming it.

| Flag ([F 25]) | erXos | Why |
| --- | --- | --- |
| `UMOUNT`, `ORPHAN_PRESENT`, `COMPACT_SUM`, `FASTBOOT`, `CRC_RECOVERY`, `NOCRC_RECOVERY`, `NAT_BITS`, `TRIMMED` | read | layout and recovery flags a reader follows ([R 27], [R 50]); erXos writes `CRC_RECOVERY`, `ORPHAN_PRESENT` and `UMOUNT` as [Checkpoints](#checkpoints) says and clears the rest |
| `FSCK`, `QUOTA_NEED_FSCK` | read, and kept in every checkpoint erXos writes | marks that the volume needs `fsck.f2fs`, which do not stop Linux's mount ([F 56], [T 90]); the inspector shows them |
| `ERROR` | refused | Linux refuses it ([F 55]) |
| `LARGE_NAT_BITMAP` | refused | only `mkfs.f2fs -i` makes it ([F 24]), and nothing needs it |
| `DISABLED`, `DISABLED_QUICK` | refused, even read-only | with checkpointing disabled Linux may overwrite blocks its checkpoint references ([R 24]), and it skips roll-forward for such a volume ([R 71], [F 56]); a Linux mount re-enables checkpointing, after which erXos mounts the volume |
| `RESIZEFS` | refused | a resize in progress, which the facts records do not describe |
| any other bit | refused | unknown |

Beyond the feature word and the flags, a mount refuses a block size
other than 4096 bytes and a segment other than 512 blocks ([F 3]), and
mounts read-only a volume whose main area of 16 sections or fewer leaves
erXos's cleaner no room
([The space a volume offers](#the-space-a-volume-offers)). Any number
of segments per section that Linux accepts ([F 54]) mounts read-write,
since every rule below counts sections
([Sections and logs](#sections-and-logs)). A
volume marked as needing a check (`FSCK` or `QUOTA_NEED_FSCK`, or a
non-zero `s_errors` or stop-reason count in the superblock, [F 12])
mounts as Linux mounts it ([F 56]), with the mark kept and shown: erXos
checks every structure where it reads it, so a mark adds no check, and
the repair belongs to `fsck.f2fs` on another machine.

What erXos writes, among the forms Linux allows:

| Choice | erXos writes | erXos reads | Why |
| --- | --- | --- | --- |
| file and directory contents | blocks only; a symlink's target inline; an inline inode's other fields changed, its inline bytes written back | inline data and inline dentries too ([F 48]) | Linux writes inline forms by default, so reading needs them; a writer that also produced them would need the growth path from inline to blocks anyway, so writing blocks only is strictly less. A symlink's target never changes, so it has no growth path: inline, the symlink is one node made in one step, with no data block and no write between its create and its target |
| extended attributes | none; existing ones are carried unchanged | steps over the inline area and the xattr node ([F 62]) | nothing in erXos uses them and littlefs serves none; an inode erXos rewrites keeps its inline xattr bytes and `i_xattr_nid`, and an inode erXos frees frees its xattr node |
| `i_ext`, the largest-extent hint | `len` 0 on every inode written | ignored | Linux seeds its extent cache from `i_ext` without checking it ([F 44]); zero is the one value that is always consistent |
| NAT and SIT journals | empty | read, and their entries written to blocks at the next checkpoint | one rule for where an entry lives |
| data summaries in the pack | normal form, three blocks | compact form too ([F 29]) | one layout; both of Linux's ways of finding normal summaries agree on it ([F 30]) |
| `nat_bits` | never; the flag cleared | ignored | an optimisation Linux uses only with a mount option ([F 27]) |
| logging | appending (LFS) only | threaded (SSR) logs' summaries too | appending is correct on its own; the mount checkpoint moves a log the committed checkpoint marks SSR to a free section ([The mount checkpoint](#read-write-mounts-the-mount-checkpoint)) |
| in-place data updates | never | nothing to read: they leave ordinary blocks | an overwritten block can tear and is visible before any checkpoint ([R 46], [C 11]) |
| superblock | written once, by the format | either valid copy | no run-time superblock write, so no torn superblock and no host-dependent `s_errors` bit order ([F 5]) |
| discards | in the discard stage, every section a checkpoint frees, after its commit, on a medium that takes them ([Discards](#discards)) | - | Linux issues its discards only after the commit that frees the blocks ([R 37], [R 39]); `f2fs.rst`'s `discard` option discards "when a segment is cleaned" |
| logs | six current segments in every checkpoint, two of them written: warm node and warm data | any placement | Linux requires six distinct current segments ([F 55]); the fsync chain must be the warm node log ([R 49]); two is Linux's own smallest mode (`f2fs.rst`, `active_logs`) |

Two logs are written on every medium: every node block to warm node,
which the fsync chain needs, and every data block to warm data, as
Linux's own two-log mode allocates "one for node and the other for data
types" (F2FS paper, section 2.4). The media erXos writes F2FS on are
flash behind a small controller, SD cards and USB drives, some of which
keep only one or two units open at a time
([The medium under the volume](#the-medium-under-the-volume)), and
virtio, which serves the tests; one placement serves them all, so every
test runs the placement the boards run. Linux's two logs are the hot
ones, and it writes a checkpoint at every `fsync` instead of a chain
([R 32]); erXos keeps the chain, so its node log is the warm one, where
every reader's walk starts ([R 49]). Which data log a block lands in
matters to no reader. Whether `fsck.f2fs` and Linux's recovery accept
directory and indirect nodes in the warm node log is the oracle guest's
first check of the checkpoint writer
([Unit and property tests](#unit-and-property-tests)).

## The construction

### The durable view is never overwritten

A power cut returns the volume to what a mount rebuilds from the medium:
the newest valid checkpoint pack, the NAT and SIT copies its version
bitmaps select, the summaries of its segments, and the roll-forward chain
that starts at its warm node log's next block ([R 14-24], [R 49-51]).
Call that the **durable view**. The time between two checkpoint commits
is an **epoch**. A main-area block is **live** when the volume's current
state references it, the in-memory SIT marking it valid. A section is
**free** when none of its blocks was live at the last checkpoint's
commit, no log holds it, and nothing has been allocated in it since.

The allocator never hands out a single block: a log takes a free section
and appends through it in order, and **only a checkpoint's commit** adds
sections to the free set, those with no live block in the state that
checkpoint committed. A block that stops being live therefore stays in
a section that is not free for the rest of the epoch, and a block behind
a log's next block is never handed out again. Every block of the durable
view was live at the checkpoint's commit or appended since, so it lies
in a section that is not free, behind the next block of any log that
holds it. So **no write ever lands on a block the durable view
references**. The durable view changes in two ways only: a checkpoint's
commit replaces it, and a record's commit block extends its chain by a
complete record. A record releases nothing, so the blocks a running
volume freed since the checkpoint, whether their files were synced or
not, stay out of reach until the next checkpoint makes them unnecessary.
Linux keeps the same rule for single blocks, with a second valid map per
segment ([R 38-39]); erXos needs no second map, because it allocates
only whole free sections, and it holds the rule in three more places:

* at mount, the free set is rebuilt from the durable view itself: it
  leaves out every section holding a block the chain walk read or a
  data block the chain's records name, and each log resumes past the
  last block of the durable view in its section, which Linux's allocator does not know
  ([The mount checkpoint](#read-write-mounts-the-mount-checkpoint));
* node ids follow the same rule: a nid whose NAT entry is cleared returns
  to the free pool only at the next checkpoint's commit, as on the path
  the records traced in Linux ([R 25]; whether Linux has another is their
  open question 6);
* summaries are part of the durable view, and an SSA block is written
  only for a segment whose summary the durable view does not read; every
  summary the state changed reaches its SSA block at the next
  checkpoint, unless that checkpoint's pack or footers carry it
  ([Segment summaries](#segment-summaries)).

Four orderings complete the construction, each the plan's to keep, not
a caller's:

1. **An address enters the state only after its block's write is
   answered.** So a block the state references holds what was written to
   it, once the next flush is answered.
2. **A commit block is written only after a flush answered after every
   write it covers.** A checkpoint's last block and a record's commit
   block each follow such a flush, and a flush follows each of them
   before the checkpoint or the `fsync` is reported. A durable commit
   block therefore implies every block it references is durable and
   whole.
3. **A section the epoch empties joins the free set only after the
   flush that follows the next checkpoint's last block is answered.**
   Until then the old durable view may still be the one on the medium.
4. **A record's commit block is written over its own pre-image**, made
   durable by the flush before it, which differs from it only in the
   footer's `cp_ver` ([fsync](#fsync)). Since a sector is written whole
   or not at all, a cut leaves at that address the pre-image or the
   whole commit block, never a block whose footer matches and whose body
   is stale.

### One process owns a volume

The volume's state is one Erlang value held by one process. Every
request is one step of a pure function, `step(State, Request) -> {State1,
Reply, Plan}`, where a plan is a sequence of phases, each a set of block
writes followed by a flush, or a set of block reads. The volume process
carries the plan out: it sends every read and write to the window
itself, asynchronously, contiguous blocks of one phase as one request
([Runs](#sections-and-logs)), collects the answers, and
continues the step that waited for them. Since the window answers one request at a time in
the order it receives them, and the volume process is its only client, a
read the volume issued before a write is answered before that write
lands, whatever the two touch. No other process reads the medium, so no
reader holds an address the allocator may meanwhile reuse.

A step reads blocks only as their decoded forms, from the volume's
metadata cache, `erx_blk_cache`
([design-storage.md](design-storage.md#the-metadata-cache)), whose
entry at an address is what the medium holds there. A step that needs a
block the cache does not hold as the kind it needs answers `{need,
Blocks}`, each an address and a kind; the volume process reads the
addresses whose bytes the cache lacks, admits each block as its kind,
which decodes it once, and runs the step again from the start against
the state and the cache as they are then. The cache never trims while
a step runs, only after it answers its plan or fails, so every block a step was
given stays until then. The core therefore never waits, never sees a
partial read and never decodes a block's bytes, and a step is a function
of its arguments and of the cache's entries, which nothing changes while
it runs; the host tests call it with a cache holding every block it
needs. Every step needs a bounded number of blocks: an
operation that walks a whole node tree (a truncate, the freeing of a
large file, orphan cleanup) runs as a sequence of steps of at most 64
nodes each.

A read-only volume's requests write nothing, so each is a sequence of
such steps with read phases only: `erx_f2fs_request` answers a request as
moves, `{reply, Reply}`, `{then, Step}`, a next step that is a pure
function of the volume's metadata cache, or `{failed, Nid, Failure}`, a check
of the medium node `Nid` broke, which the volume answers `eio`. A request
that crosses several nodes, as a readdir reads each entry's inode, takes
one step per node, so a step holds one node's blocks at a time.

### A chain never spans a mount

A mount replays the chain in memory, through the same core operations a
running volume uses ([Replay](#replay)). A read-only mount stops there and
serves the replayed state. A read-write mount commits the replayed state
with one checkpoint, the **mount checkpoint**, before it admits any
write. Replay leaves every node it replays or changes dirty and adopts
no chain node block, so the mount checkpoint writes them all into new
blocks, like any checkpoint, and its logs append only past every block
of the durable view in their sections and take only free sections,
which leave out every section holding one, so none of those blocks
lands on the walk's footprint or on data the chain names. So:

* a cut during the mount checkpoint leaves the old checkpoint and the
  whole chain exactly as the mount read them, and the next mount
  recovers the same state again (Linux's warm node log resumes at the
  chain's first block, which its recovery checkpoint can overwrite before
  it commits, so a cut there may lose fsynced data in Linux: [R 65], open
  question 1 of part 2);
* every block written after the mount carries the new checkpoint's
  version, so no stale block left by an earlier crash, an unreplayed
  dnode of an inode that never reached the chain, say, can ever be linked
  into a later chain and replayed against a reused nid.

### Sections and logs

A section is `segs_per_sec` consecutive segments of 512 blocks, from
the superblock ([F 54]), and it is the unit in which the logs, the
cleaner and the reserves count space. erXos formats every volume with
one segment a section, 2 MiB, on every medium, and chooses no size per
card ([Formatting a volume](#formatting-a-volume)). A volume another
writer formatted keeps its own section size, any that Linux accepts, and
mounts read-write, as F2-R2 promises, so every rule below holds for any
`segs_per_sec`: only what erXos formats is fixed, not what it reads and
writes. Everything follows from treating the section as the unit:

* **Allocation.** A log takes a free section, one that no log holds and
  whose every block is free, and appends through its segments in order;
  no two logs share a section. This is Linux's own shape: its allocator
  takes a new segment "first within the current section" and skips "a
  section in use by a log" ([R 34]). Each log's writes therefore run in
  address order through a section of their own, one appending stream
  per log, which is the write a card handles best. The format and the allocator
  keep this for every volume erXos writes, but Linux requires only that
  the six current segments differ ([F 55]), and `mkfs.f2fs` puts the hot
  node, warm node, cold node and hot data logs in main segments 0 to 3
  ([T 19]), so on its volumes with two or four segments per section two
  or four logs share a section. erXos accepts such a volume read-write,
  as F2-R2 promises: a read-only mount allocates nothing, and a
  read-write mount's mount checkpoint moves every log whose section
  another log also holds to a free section of its own
  ([The mount checkpoint](#read-write-mounts-the-mount-checkpoint)), so
  from that commit on the invariant holds and erXos's allocation keeps
  it. The sections those logs leave are closed, part written, and the
  cleaner takes them like any other.
* **Cleaning.** A victim is a whole section ([The cleaner](#the-cleaner)).
* **Space.** The reserves and the room rule count sections
  ([Space and the cleaner](#space-and-the-cleaner)).
* **Discard.** In the discard stage, each section a checkpoint's commit
  frees is discarded after the commit ([Discards](#discards)), so the
  card learns of whole free sections.
* **Logs written.** A checkpoint always names six current segments, as
  Linux requires ([F 55]), and the volume writes two of them, with the
  mapping of [Scope](#scope-features-and-forms). The four it does not
  write stay where the format or the mount checkpoint left them, each
  holding its own section, never appended to, so the reserves count six
  sections for the logs; a volume another writer left with partly filled
  logs keeps their free tails idle, at most four sections' worth.
* **Streams at the card.** Two logs per volume are not two streams at
  the card. The card holds two F2FS volumes, the vault's and the data
  partition, each in its own storage domain, so while both write the
  card sees up to four appending streams, and each volume's checkpoints
  add its NAT, SIT, summary and pack blocks in its own metadata area;
  the boot-selection record and the reset count add a sector at a boot.
  The vault keeps small sealed blobs, such as login keys and Bluetooth
  bonds ([design-ssh.md](design-ssh.md), [design-bluetooth.md](design-bluetooth.md)),
  and writes only when one changes; an idle volume writes nothing,
  since a checkpoint runs only while something is dirty
  ([What is durable when](#what-is-durable-when)). So while `/data` is
  busy the card sees its two streams and its checkpoints, and a vault
  write is a short burst of two more streams and one checkpoint. A card
  that keeps two units open closes and reopens units at each such
  burst and at each checkpoint of either volume; whether that stays
  within what the Pi's cards keep open is measured with both volumes
  writing ([Performance](#performance)).
* **Runs.** The volume process sends each phase's writes in address
  order, a run of contiguous blocks as one request of at most the
  window's `max_sectors`, and merges a step's reads the same way. Logs
  append, so a checkpoint's nodes in one log, a record's dnodes with its
  pre-image, and a write's data blocks are each one run. A phase is a set
  of writes before one flush, and the crash model already lets any subset
  of its sectors land ([The power-cut harness](#the-power-cut-harness)):
  a run that lands in part, any of its sectors and not others, is a state
  that model already holds, so runs add no crash state. A run is built
  within one phase and never crosses a flush.

What the two-log mode costs is cleaning. In the F2FS paper's experiment
(section 3.2.3, Figure 6), with two logs over 75 % of dirty segments held
more than 256 of their 512 blocks valid, while six logs gave a bimodal
spread, more segments nearly empty and more nearly full, which is
"improved cleaning efficiency", while "the benefit of four logs over
two logs was rather insignificant". A churned volume on an SD card therefore
moves more blocks per freed section than it would with six logs. What
six logs would cost there is larger: six streams on a card that keeps two
units open make the card close and reopen units, the pattern Bergmann
measured at 33 KB/s. Between checkpoints the card sees two appending
streams; each checkpoint adds its NAT, SIT, summary and pack blocks in
the metadata area. Both costs are measured on the Pi's card
([Performance](#performance)).

### What disappears

Under these rules the following need no mechanism of their own:

* the recovery checkpoint's exposure ([R 65], [C 14]): the mount
  checkpoint writes nothing the walk read, no data block the chain's
  records name and no summary the old view reads;
* stale chains on a reused medium or after a crash: after a mount every
  stale block carries an older version than the epoch's, and before the
  first mount the format zeroes the warm node log's next block, as
  `mkfs.f2fs` zeroes that log's first block ([T 25]);
* a dnode durable before its data ([R 48], [C 10]) and a checkpoint
  covering data still in flight ([R 11], [C 12]): orderings 1 and 2;
* a torn commit block of a record, and with it any dependence on how
  Linux treats a chain inode whose checksum fails (open question 4 of
  part 2): ordering 4;
* torn in-place data ([C 11]): erXos writes in place only its checkpoint
  packs, which alternate, the SSA blocks the durable view does not read,
  and a record's commit block over its pre-image;
* storage or a nid released while the checkpoint still needs it: only a
  checkpoint's commit releases anything;
* a checkpoint that straddles a step: a checkpoint starts only when no
  step of a mutation is in flight, and requests that arrive meanwhile
  wait ([Checkpoints](#checkpoints)).

## Processes and ownership

Each volume is served in the storage domain, under the domain's
supervisor (`erx_storage_data` for the data partition), by two kinds of
process:

* **The volume process**, `erx_f2fs_volume`, owns everything: the
  geometry, the committed checkpoint, the NAT and SIT state, the metadata
  cache, the dirty blocks, the six logs, the free
  sections, the free nid pool, the orphan set, the epoch's facts and
  charge (below), the holds grants place on nodes, and the outstanding
  block requests with the steps waiting on them. It is the data window's
  only client, it runs the checkpoint timer, and it runs the cleaner as
  steps of its own between requests ([Space and the
  cleaner](#space-and-the-cleaner)). It calls no process but its
  window, and waits for each answer under the deadline of a request
  through the window proxy, 40 s, as the FAT volume does: the window
  answers every request within `erx_blk`'s call timeout, `eio` for a
  device that did not answer, and the deadline ends a request the
  proxy, another domain's process, drops unanswered
  ([design-storage.md](design-storage.md#data-model)). A request past
  the deadline ends the volume, never an `eio` it carries on after, so
  no answer of the volume's, a checkpoint included, follows a write still
  on its way; on a drive that ends its medium's mounts
  ([design-drives.md](design-drives.md#time-and-memory)), on the data
  partition the storage domain.
* **The `erx_fs` processes** that run the callback module `erx_f2fs`: one
  grant process per grant, which calls the callbacks itself
  ([design-files.md](design-files.md#serving-the-erx_fs-behaviour)).
  Each callback is one call to the volume process, and keeps nothing in
  the calling process, as the behaviour requires; a read's call returns
  once the window has answered its blocks, so it waits in its grant as a
  read waits for its medium on a local file system. The tree's handle is
  the volume process's pid: only processes of the storage domain reach it,
  since a message from another domain arrives in its envelope, which the
  volume does not take as a request.

A grant's requests reach the volume concurrently with every other
grant's, and the volume makes each request atomic, which design-files.md
leaves to each tree
([design-files.md](design-files.md#open-files-and-offsets)), by running
one complete request at a time: it takes the next request, from any
grant, only once the one under way has answered. Between the steps of
the request under way it takes the window's answers to its block
requests, which arrive as messages, and runs steps of its own, a
checkpoint, cleaning and the NAT scan ([The volume state](#the-volume-state)), as a long truncate's checkpoint and
foreground cleaning need, but no other client's request. So no two requests of the volume ever interleave,
no read sees part of a write, and the volume keeps no order of its own
for a file's requests. Running requests of different files at once is a
measured question ([todo-performance.md](todo-performance.md)).
The volume is linked to its supervisor, which runs at a restart
intensity of 0 as littlefs's does: the end of the volume process, for a
bug, a failed write or a failed flush, ends the storage domain, and the
domain service's restart mounts afresh, which recovers. A failed block
read does not end it: the request that needed the block answers `eio`
and the volume goes on, since a read changes nothing a later checkpoint
could commit wrongly ([The interface](#the-interface), Errors). The
volume monitors its window, and the window's end ends the volume as a
failed write does, so no request is answered from the cache, and no
`fsync` with nothing to commit answers `ok`, once the window has ended
([design-storage.md](design-storage.md#the-metadata-cache) gives the
boundary for the time between the medium reference's end and the
window's).
Every grant fails its pending call with `eio`. A mount starts only once the
window has answered every request of the volume it replaces; in the
default configuration the window ends with the domain, and
[design-storage.md](design-storage.md#read-write-storage) gives the rule
for a driver in another domain.

## The core

The core is the modules below, every one pure, building for the host and
tested there on stock OTP. The volume process and the callback module are
the only effects.

| Module | Owns |
| --- | --- |
| `erx_f2fs_codec` | every on-disk record's decoder and encoder over the generated layouts, the CRC, the dentry hash, the bitmaps' bit orders; the only module that reads or builds block bytes |
| `erx_f2fs_mount` | choosing the superblock copy and the checkpoint pack, the mount checks, loading the SIT, the chain walk and replay; answers the initial state, with the checkpoint's orphans |
| `erx_f2fs_core` | the volume state and every operation on it: lookup, create, write, truncate, link, unlink, rename, setattr, readdir, holds, and the freeing of orphans, the steps orphan cleanup runs too; the NAT's one lookup and the node tree's reads; the allocator, the room rule and the one slot-setting function |
| `erx_f2fs_request` | each request of the callback module as steps over `erx_f2fs_core`, the answer each step gives and every errno; the volume process runs the steps |
| `erx_f2fs_plan` | the checkpoint plan, the mount checkpoint's copies, the `fsync` record plan and the decision between record and checkpoint, and `need/1`, the free sections the next checkpoint takes |
| `erx_f2fs_clean` | victim choice and the move step |
| `erx_f2fs_format` | the format plan of a new volume |

### The volume state

The state is one record that `erx_f2fs_core` alone constructs:

* **geometry**, from the superblock: area addresses and segment counts,
  the NAT capacity, the feature word and whether the mount writes;
* **the committed checkpoint**: its version and CRC, flags, the pack it
  sits in, the version bitmaps, its six logs' positions, and the counts
  it recorded;
* **the SIT**, whole: per main segment its type, its valid map as a
  bitstring and its age ([F 37]); loaded at mount, since allocation and
  cleaning read every segment;
* **the NAT**, by block: the NAT blocks read so far, in the metadata
  cache, and every entry changed since the checkpoint, dirty, each
  `{Ino, Addr, Version}` ([F 33]); a NAT block is fetched when a lookup
  needs it;
* **nodes and dentry blocks**: the clean ones in the metadata cache, and
  the dirty ones, held in the state as their values until a plan writes
  them; a dirty node or dentry block has no address until then;
* **the six logs**: each a section, a segment in it and the next offset
  in that segment, and whether the volume writes it; the log knows its
  next block after every allocation, moving to the next segment of its
  section when its segment fills and to a free section when its section
  fills, because each node footer names that next block ([R 35]);
* **the victim in progress**: the section the cleaner is emptying, if
  any, which no allocation takes ([R 83]);
* **the unpublished summaries**: the whole summary block of each
  segment whose SSA block does not hold its summary. Those are the
  committed checkpoint's six logs, whose summaries come from its pack or
  are rebuilt from their footers at mount, and every segment in which a
  block has become live since the checkpoint, whose entries `set_slot`
  and `set_node` record ([Segment summaries](#segment-summaries));
* **the free sections**, a set a read-write mount builds from the
  durable view ([The mount checkpoint](#read-write-mounts-the-mount-checkpoint))
  and that from then on only a commit adds to and only a log takes from,
  and the count of blocks allocated in the epoch;
* **the free nid pool**: valid nids whose committed NAT entry is empty
  and that no step has taken since the checkpoint ([R 25]), handed out
  lowest first. A nid the scan has passed is in the pool or used; one it
  has not is used or free by its NAT entry alone. When the pool is empty,
  the scan fills it with every free nid of the NAT block at its cursor
  and moves the cursor to the next block, and the NAT's end answers
  `enospc`. **The scan is a step of the volume's own**, never part of
  the step that needs a nid. A step takes the pool's nids lowest first
  as it makes nodes, and one that finds the pool short answers `nids`;
  the volume runs the scan, as it runs a checkpoint or cleaning between
  a request's steps, one run of at most 32 NAT blocks a step, until the
  pool holds one more nid than it held when the step started, the least
  the step can need, or the scan has reached the NAT's end, and then
  runs the step again. The step takes more nids on every run than
  on the one before, and a step makes a bounded number of nodes, so it
  runs again a bounded number of times; it answers `enospc` only when the
  pool is short and the scan has reached the NAT's end.
  Each scan step keeps its progress, the cursor and the pool, in the
  state when it answers, and the cache trims after it, so a scan past
  many full blocks holds at most one run of the NAT at a time, reads
  each NAT block once, and never starts again from where an earlier run
  began. Moving
  the cursor early changes nothing a commit writes: the pool is a list
  of nids the committed NAT already records free and no step has
  taken. **A freed nid is pending until the commit that
  records it free**: a node or an inode that a step frees, by one rule
  for both, leaves its nid out of the pool for the rest of the epoch,
  and the commit adds it to the pool when the scan has passed it, else
  leaves it for the scan, which finds its entry empty. A nid reused
  before that commit would have two owners after a cut: the committed
  checkpoint's NAT still names the freed node at it, and a record
  replayed onto it names the new one; and a nid takes at most one new
  inode an epoch, which the generations below rely on;
* **the freed generations**: for
  each nid whose inode was freed since the mount and that no inode has
  taken since, that inode's `i_generation` ([Inodes](#inodes));
* **the orphans**: inodes with no link whose freeing has not ended,
  because a hold keeps them or because their nodes are being freed in
  steps, so a checkpoint between those steps lists the inode and a mount
  after a cut frees the rest ([R 75]);
* **the epoch's facts**: per inode, what happened to it since the
  checkpoint (created, recorded, renamed or linked, a node freed), which
  decide whether an `fsync` can be a record;
* **the epoch's charge**: the blocks the next checkpoint, or a mount
  after a cut, would write into the logs ([The room rule](#the-room-rule));
* **the counters** `valid_block_count`, `valid_node_count` and
  `valid_inode_count`, changed only by the one slot-setting function and
  the one NAT-setting function, and checked against a recount by a
  property test; `free_segment_count` is never kept but computed from the
  SIT a plan writes.

**What the state holds is admitted against memory.** The mount's
allowance ([Mount](#mount)) admits the SIT; the metadata cache trims to
its share after each step and each written run, its share and headroom
(below) a fixed part of the storage domain's grant beside the dirty
state's; and the epoch's **dirty
state**, its dirty nodes and dentry blocks, dirty NAT entries and
unpublished summaries, is counted in bytes against a fixed share of the
storage domain's grant. Repeated writes can cross many data segments
while the dirty nodes stay few, so the charge alone bounds neither the
summaries nor the NAT entries a large unlink dirties; a step that would
pass the share waits for a checkpoint, which empties it, as a step that
would pass the charge does. The freed generations and the files' versions are the parts a
checkpoint does not empty. The freed generations are admitted entry by entry, and when
they would pass their own share the volume ends after its next commit,
as at the bound of 2^32 epochs ([Inodes](#inodes)), and the restart
begins a new life without them; the files' versions are kept for at most
`f2fs_versions_max` files ([Nodes and identity](#the-interface)).

**Every fact is decoded once.** The metadata cache keeps each metadata
block the volume read or wrote as its bytes and the forms its kinds
decode to, each made once, by the kind's decoder from those bytes, the
first time a step needs the block as that kind
([design-storage.md](design-storage.md#the-metadata-cache)). Its kinds:

| Kind | Kept | Form |
| --- | --- | --- |
| `node` | metadata | the node as its footer makes it: an inode's fields, or a direct or indirect node's footer, with its address or node id words as a part of the block's bytes, read by index; the checks of one block ([F 41], [F 42], [F 43], [F 50]) made when it enters, and the comparison of its footer with the nid, inode and offset a reader expects made at each use |
| `dentry` | metadata | the block's slots, as `erx_f2fs_codec:dentry_block/1` answers them |
| `nat` | metadata | the bytes; a lookup reads its one entry at the entry's offset |
| `summary` | metadata | the bytes; a lookup reads its one entry at the entry's offset |
| `data` | for its step only | the bytes |

A node block the checks of its kind refuse fails every use of it, a use
that needs only its footer among them, with the failure of the structure
its footer names, never that of the structure the reader expected; a
footer that names an inode where a direct or indirect node is expected,
or the reverse, fails the comparison at the use. A NAT or summary lookup
reads and checks its one entry alone, so a malformed neighbour in the
same block fails only the lookups that read it.

A block a plan writes enters as the bytes the window answered `ok`, so
a node a checkpoint wrote is decoded once, at its first use after, from
exactly what the medium holds, never taken from the value the plan
encoded, which the encoder completes with its footer's next block,
normalizes and checksums. A file's data is not kept past the step that
read it, so an ordinary repeated read reaches the medium again; where
file data is kept, by the file's identity and version, is the client's
([design-storage.md](design-storage.md#the-metadata-cache)).

The cache's **headroom**, which the storage domain reserves beside its
share, is the most blocks one step needs: a walk's at most 64 nodes and
the NAT and summary blocks they fall in, a write's data blocks, at most
`p9_io_max` of them, with their nodes, a scan step's one run of 32 NAT
blocks, and a checkpoint plan's NAT and summary blocks, as many as the
dirty state's share allows changed entries to fall in. The peak test of
[design-storage.md](design-storage.md#the-metadata-cache) measures it
over the largest of each.

Three more facts are made once rather than once per use, by the core
alone:

* **a dirty node is read as its value.** The NAT's one lookup answers a
  node the epoch holds dirty as the value the state holds, never encoded
  into a block and decoded again, and with an inode checksum never
  checksummed twice;
* **a write resolves its range in one walk.** The checks of a write's
  slots walk the node tree once for the whole range, each node and
  summary read once, rather than once per block from an empty set of
  decoded nodes;
* **a checkpoint's plan reads the epoch once.** The plan takes what the
  checkpoint writes from one call of `epoch/1`, and allocates each dirty
  node's address from the state directly, so N dirty nodes cost one
  sort of the nodes and one expansion of the summaries, not N.

### Allocation

`allocate(State, Log, N)` returns the log's next N blocks, in order, and
the state with the log past them. It answers `enospc` before changing
anything when the volume's space cannot take them, and `room` when the
room rule refuses them, after which the volume process cleans or
checkpoints, as that rule says, and runs the step again
([Space and the cleaner](#space-and-the-cleaner)). A log whose section
fills takes a section of the free set
([The construction](#the-construction)). A log appends within its
section, and no block of the section from its next block on is live,
which covers what Linux and `fsck.f2fs` require of a checkpoint's logs
within their segments ([F 39], [T 75]).

Every change of a block reference goes through one function,
`set_slot(State, Owner, Index, Address)`, where the owner is a dnode or an
inode's address array and the address one of `NULL_ADDR`, `NEW_ADDR` or
a real address ([F 4]). It clears the old address's valid bit when that
block's summary names the slot, so a crafted slot never frees another
file's block: a block its summary gives another slot stays live, its
owner's. It sets the
new one's, which makes the new block live, records the new block's
summary entry ([F 46]) in its segment's unpublished summary, adjusts
the inode's `i_blocks` by the slots' weights (a real address or
`NEW_ADDR` counts one, `NULL_ADDR` none; [T 61], [T 75]) and
`valid_block_count` by the same, less an old block it left live. A real address that another slot holds, as the block's
summary names it and that slot confirms, is first cleared from that
slot, so a block never has two owners; only replaying a Linux chain
meets that case ([R 57]). Writes, truncates, the cleaner's moves and
replay all call it, so the invariants it keeps are kept everywhere.
Node addresses change only through `set_node(State, Nid, Ino, Address)`,
which keeps the NAT entry, its `ino` included, as Linux's own frees
leave it (the oracle guest's churn checks it), bumps its version when
a node is freed ([F 33]), records a new node block's summary entry, its nid, in its
segment's unpublished summary ([F 46]), and keeps every count a node
block is in. A node that comes into being, an inode or a direct,
indirect or xattr node, adds one to `valid_node_count`, one to
`valid_block_count`, since a node block counts there ([F 21], [T 75]),
and one to its inode's `i_blocks` ([T 61]); an inode, and only an
inode, also adds one to `valid_inode_count`. A freed node takes away
exactly what its coming into being added; a node that only moves to a
new address, as a checkpoint moves every dirty node, changes no count.
The inode whose `i_blocks` changes is dirty, so the charge counts it.
A count never falls below its floor: a live inode's `i_blocks` counts
at least its own block, which the decoder checks; a named directory's
`i_links` counts its own `.` and its parent's entry, two, where only
an orphaned directory has none; and a named inode of any other kind has
a link. A change that would take one below, which only an inode whose
counts understate what it holds can meet, fails that inode's check,
`{inode, blocks}` or `{inode, links}`, and nothing of it is adopted, so
the writer never writes a live inode its decoder refuses or a count
below zero, which its field cannot hold.

### Inodes

One function, `layout(Volume, InodeBlock)`, answers an inode's
geometry: E, the extra attribute words, from `i_extra_isize` when the
inode has `EXTRA_ATTR`; X, the inline xattr words, from
`i_inline_xattr_size` when the volume has `FLEXIBLE_INLINE_XATTR`, else
50 when the inode has `INLINE_XATTR` or `INLINE_DENTRY`, else 0; and from
them the address array, 923 - E - X words, and the inline area ([F 41],
[F 48]). Every reader and writer of an inode asks it, so a flexible
inline xattr size moves the address array and the inline area for every
reader at once. erXos keeps E and X of an existing inode unchanged but
for an inline directory's conversion ([Directories](#directories)):
without `FLEXIBLE_INLINE_XATTR` and `INLINE_XATTR`, only `INLINE_DENTRY`
reserved its X = 50 words, which held no xattr, so clearing the flag
gives them to the address array. It
gives a new inode E = 3 (`i_extra_isize` 12) on a volume with
`INODE_CHKSUM`, E = 1 with `EXTRA_ATTR` alone and E = 0 without, as
`mkfs.f2fs` does ([F 41]), and X = 0.

The inode encoder builds the block from the inode's value, its footer
included, and computes the inode checksum last, over the whole block
with the footer in place ([F 50]): the checksum covers the footer, so a
block whose footer changes after it was sealed cannot be built. It
writes the checksum whenever the volume has `INODE_CHKSUM`, the inode
has `EXTRA_ATTR` and `i_extra_isize` reaches the field, which is when
Linux checks it ([T 92]), and `i_ext` with `len` 0 whatever the value
holds. The core sets `i_name`, `i_namelen` and `i_pino` at a new
inode's link and at every rename of an inode with one name, a directory
or another inode with one link ([F 40]), since `fsck.f2fs` checks a
directory's `..` against its `i_pino`,
and leaves `i_advise`, `i_flags`, `i_gc_failures`,
`i_inline_xattr_size`, the projid and the inline xattr bytes as it found
them: the codec's value of an inode holds every byte of its extra
attributes and of its inline xattr area, and the encoder writes them
back unchanged.

**A new inode's `i_generation`** is one more, modulo 2^32, than the
generation of the last inode freed at its nid since the mount, which the
state's freed generations keep; at a nid that has held no inode since
the mount it is the low 32 bits of the epoch's checkpoint version. A qid
path must name one file while the storage domain lives
([design-storage.md](design-storage.md#read-write-storage)), which is
one mount. A nid takes at most one new inode an epoch, since a freed nid
returns to the pool only at the next commit, so its generations could
repeat only after 2^32 epochs, and **a mount admits requests for fewer
than 2^32 epochs**: the checkpoint whose version is 2^32 above the
mounted one ends the volume after its commit, as a failed write does,
and the storage domain's restart begins a new life. Within a life no two
inodes at one nid share a generation, whichever writer made the first.
The bound is 49 days at a checkpoint every millisecond, and about 680
years at the 5-second timer. The freed generations hold one entry per
free nid that held an inode in this mount, dropped when an inode takes
the nid, and are admitted against memory as
[The volume state](#the-volume-state) says.

File blocks map through the address array, two direct nodes, two
indirect and one double indirect node, with the node offsets of [F 53].
A regular file holds at most 920 + 2 x 1018 + 2 x 1018^2 + 1018^3
blocks with E = 3 and X = 0, 4,329,690,873,856 bytes; a write past that
answers `efbig`.

**Every node is read at its one place.** A nid resolves only through the
core's one NAT lookup, which refuses the nids that name no node, 0 and
the node and meta inodes' 1 and 2 ([F 9], [F 54]), takes the journal's
entry over its NAT block's ([F 35]), and admits an entry only when it is
used, owned by the inode the reader expects, and places its node in the
main area at a block the SIT marks valid, in a segment whose SIT entry
names a node log ([F 21], [F 37]); the mount reads the root through it
too.
The codec then checks the block's footer: its `nid` is the nid asked
for, its `ino` the file's inode, and its node offset the one the node's
place in the file's tree gives, 0 for the inode itself ([F 43],
[F 53]). Every node offset of a file is one place, so a crafted image
cannot name a node from two places, from itself or from another file:
no walk loops or aliases, and a walk to one file block reads at most
one node a level. A slot's address is `NULL_ADDR`, `NEW_ADDR` or a main
area block the SIT marks valid, in a segment whose SIT entry names a
data log; any other fails the read, and both sentinels read as zeros. So
no file reads a node, its own inode included, as its data, and no block a
client's write filled is ever read as a node. A slot's index in an inode
counts after the extra attributes, as the summaries do ([F 46]). The
read path never reads an xattr node.

**A data block is read only through its owner's slot.** A valid data
block's summary entry names its one owner, the node and the index whose
slot holds it ([F 46]), and a read takes the block only when that entry
names the slot it came through, the summary taken where the volume state
holds it ([Segment summaries](#segment-summaries)): one summary block a
segment the read touches. A crafted image may give a second slot to a
block, or a slot to a free block a later write fills; on a read-write
volume either would read another file's bytes, written after the crafted
slot was, as that slot's file. Through the summary each reads nothing,
and fails the read.

### Directories

Names hash with the TEA directory hash of [F 57], "." and ".." to 0,
and directories are the multi-level hash table of [F 58], whose geometry
depends on the inode's `i_dir_level`, d: level n has 2^(n+d) buckets
while n + d is below 31 and 2^30 from there on, each of two blocks
while n is below 31 and of four from there on. A lookup searches
levels 0 to `i_current_depth` - 1, in each only the blocks of the
name's bucket, a level at a time, and ends at the first level whose
bucket starts at or past the directory's end, since no later level's
bucket starts earlier. The end is the directory's `i_size` in blocks,
since no block at or past a size is trusted
([Operations](#operations)), and never past the largest file block of
the paragraph above. With the depth read as at most 63, that cutoff
bounds a lookup's work to 29 levels whatever depth, level and size the
inode claims: at d = 0 it comes by level 28. An entry matches by its stored hash and its name, so a name
outside the bucket its hash requires, or stored with another hash, is
not found, as Linux finds neither. "." and ".." are entries like any
other, found at slots 0 and 1 of block 0 or of the inline area
([F 61]); an entry named "." or ".." anywhere else fails any read of
the block or inline area holding it.

**`readdir`** reads from a position, the slot an entry starts at as the
paragraphs below count it, and answers the entries at or past it and
the position the next call starts from. A call takes at most eight steps
below the directory's end, each a dentry block or a run of empty slots
that one node leaves: NULL_ADDR and NEW_ADDR slots of the address array
or of one direct node, or the span under a node id of 0 together with
the node ids of 0 after it in the same indirect node, each of the
inode's five node ids a step of its own. Its work therefore follows
the blocks and nodes the directory holds, never the size it claims, and
a directory claiming the largest size with no block lists in one call.
The position it answers is always past the one it was given, so a
listing always advances. A call over empty dentry blocks answers no
entries and a next position, which is not the end: the caller reads on.
The volume lists "." with the directory's own qid, never the inode its
slot names, and no walk asks for "." or "..", which the grammar refuses
([design-files.md](design-files.md)). The entries of an inline directory are
answered in one call. The codec
also reads a directory's `i_current_depth` above 63 as 63, as Linux
does ([F 42]), so the depth an insertion grows from is bounded too, and
an inode erXos writes back carries the 63, as Linux rewrites it. An
insertion takes the first level whose bucket has a run of free slots and
grows the depth when it opens a level. erXos keeps d of a block
directory as it finds it, and writes d = 0 on every directory it creates
or converts. A new directory is one dentry block holding "." and ".." in
slots 0 and 1, `i_size` 4096, `i_current_depth` 1, `i_dir_level` 0 and
two links, as the format's root is ([T 22-23]). A long name takes
consecutive slots, with every slot's bitmap bit set and the following
records' `name_len` 0 ([F 60]). An empty dentry block stays allocated;
`i_size` covers the highest block in use.

A Linux inline directory converts to a block directory in the step that
first changes it, and the conversion sets its `i_dir_level` to 0. Level 0
is then one bucket of two blocks, so inline slot k becomes slot k of
block 0: every entry sits in the bucket its hash requires, as
`fsck.f2fs` checks ([T 65]), and keeps its slot, so a `readdir` offset
stays valid across the conversion. An inline directory has no dentry
block, so the level it carried constrains nothing it holds. An inline
regular file converts the same way: its bytes below `i_size` become
block 0, and the rest of the block is zeros. A symlink never converts,
since nothing changes its target. A change that leaves an inline
inode's contents alone, a rename, a link count, a mode or a time, keeps
it inline: the encoder writes its inline area back, the reserved word 0,
an inline file's bytes below `i_size` and zeros after them, and an
inline directory's area as read. A readdir offset is
the slot's position, block index times 214 plus the slot, so entries
never move.

Dentry blocks are file blocks of the directory, held dirty in the volume
and written by the next checkpoint, as Linux does ([R 1]).

### Operations

Every operation is one step, or for a walk of a whole node tree a
sequence of steps, that validates its whole effect before it changes
anything. The namespace operations (create, mkdir, symlink, link,
unlink, rmdir, rename, setattr) change only dirty nodes and dentry
blocks in memory, and become durable at the next checkpoint. A rename is
one step, so a checkpoint sees it whole or not at all.

**A write** is two steps around its I/O. The first computes the blocks
the write covers, needs the old contents of a partial first or last
block, claims new blocks in the warm data log, and answers a plan that
writes the merged blocks. When every write is answered, the second
installs them with `set_slot`, grows `i_size` and sets the times; if the
volume broke meanwhile the claims die with the state. A write whose
blocks would take more than one free section runs as several such
pairs, each taking at most one, so no step takes more. A checkpoint may
run between two pairs, and then commits the pairs installed so far: a
prefix of the write in file order, ending on a block boundary, with the
size it reaches.

What a write reads of the file's old data is the least the merge
needs: the old block of a partial first or last block whose bytes it
keeps, and nothing else. An aligned write of whole blocks reads no old
data block, a write with one partial edge reads that block, one with
two reads both, and one inside a single block reads it once; a kept
edge at or past the size reads as zeros without a read. The blocks it
writes it writes whole, once each. The first step's other reads are the
file's node path to the slots it covers and, for each slot that holds a
block, its segment's summary block unless the state holds that
segment's summaries, which checks that the slot owns the block.
A volume test counts the old data blocks the first step needs for each
of these shapes.

**No byte at or past a file's size is kept or trusted.** A truncate to a
size inside a block it keeps rewrites that block out of place, as a
write does, with zeros from the new size to the block's end, and frees
the slots and nodes past it through the same functions; a truncate to a
block boundary needs no write. A truncate that frees many nodes sets the
size and rewrites that block in its first step, frees at most 64 nodes
in each step after it, and answers after its last, and the volume runs
no other request meanwhile
([Processes and ownership](#processes-and-ownership)). A checkpoint
between its steps commits nodes past the size still mapped, which no
read reaches and `fsck.f2fs` does not check ([T 61]), and a cut there
leaves them mapped. A `setattr` that lowers the size sets its mode and
times in that first step too, the one step that changes the size, mode
or times, so a checkpoint between the steps commits the tree before the
`setattr` or the tree after it, never the new size with the old
attributes.

So erXos relies on nothing past a size, whoever left it there, a cut
truncate of its own or Linux: **a step that raises a file's size over
bytes it does not write first truncates the file to its old size**,
through the same truncate. Such a step is a size raise by `setattr`, or
a write that starts past the block holding the old size; a write that
starts in that block or below it merges zeros, not the old block's
bytes, wherever its block lies at or past the old size. The volume runs
one request at a time, so nothing maps a slot of the file
between the truncate and the raise. Normally nothing lies past the old
size, and the truncate reads only the path to it, which the raise needs
anyway. So an extension shows zeros, after a restart as before one, as
POSIX and the shared mappings of
[design-files.md](design-files.md#shared-mappings) require.

On every image erXos writes, then, the block holding a file's size has
zeros past the size, and no slot past it is mapped unless a cut fell
between a truncate's steps, or the room rule refused a truncate's later
step: that truncate answers `enospc` with the size already set and the
nodes past it still mapped and counted, and the file's next truncate,
once the volume has room, frees them. Whether Linux relies on either when it
extends a file is unverified; the oracle guest checks both
([The Linux oracle guest](#the-linux-oracle-guest)).

**A read** is a lookup step that answers the block addresses of the range
(holes and `NEW_ADDR` read as zeros, [C 12]) and the volume reads them;
the grant's call returns the bytes. The read's addresses come from the
state at its step, and the window answers the read before any write the
volume sends after it.

**An append.** An open or a file make with `O_APPEND` answers a handle
that appends, and every write through it lands at the file's end: its
first step takes the offset from the inode's `i_size` as the step reads
it, never from the request, and the write answers the offset it wrote
at, as erx_ramfs's appending handle does. The volume runs one request
at a time, the write's two steps and its I/O included
([Processes and ownership](#processes-and-ownership)), so no other
write moves the end between the step that reads the size and the
install that grows it: a write through any handle that appends lands
whole, after every write answered before it. A write the volume answers
short, past 64 blocks, is one such write; the client's next
write for the rest is another, at the end as it then is, as POSIX
allows a short write. The offset starts in the block holding the size,
so an append never takes the truncate a write past that block takes.

**A symlink** is made in one step, as a create is: a new inode of mode
`S_IFLNK | 0777` and one link, `i_size` the target's length in bytes,
and the target inline, `INLINE_DATA` and `DATA_EXIST` set ([F 48]),
named in its directory with the symlink file type ([F 59]). The target
leaves at least one zero byte after it in the inline area, so the
longest is `MAX_INLINE_DATA` - 1 bytes of the new inode's layout: 3675
with E = 3 and X = 0. Linux stores a
target that does not fit inline in a data block ([F 48]); erXos makes
none, and answers such a target `enametoolong`, below erx_ramfs's 4095;
a target past 4095 is refused before the directory is looked at, as
erx_ramfs refuses it.
An empty target answers `enoent` and one holding a zero byte `einval`,
as erx_ramfs's do. Whether Linux counts a terminating zero byte in a
symlink's `i_size` is open in the facts record (part 1, open question
4); erXos reads `i_size` bytes, which is what it reads from the
symlinks of the Linux-made corpus, and the zero byte after the target
serves either reading. The oracle guest checks that Linux reads the
target erXos wrote as its `i_size` bytes, a long one and short ones, with
the link counts of hard links ([The Linux oracle guest](#the-linux-oracle-guest)).
The volume never follows a symlink: a walk to one answers its own qid,
`getattr` its own attributes, `readlink` its target and `open` `eloop`;
following one is the namespace's job, as for every tree
([design-files.md](design-files.md)).

**A hard link** adds a name to an inode that has one, in one step. The
request checks the directory as a make does, then refuses a directory
with `eperm` and an inode with no link left with `enoent`, as
erx_ramfs and Linux's `link` do, and the step an inode at the largest
count with `emlink`.
The step inserts the name with the file type of the inode's `i_mode`,
never an entry's, raises `i_links` by one and sets the inode's ctime;
`i_pino` and `i_name` keep naming the name they named: `fsck.f2fs`
checks a file's links against the names that reach it, never a file's
`i_pino` or `i_name` ([T 61], [T 62]), and a file's `i_pino` matters
to Linux only for an inode made since the last checkpoint, whose fsync
replays it (part 3, facts 40 and 44), while erXos's every fsync is a
checkpoint. Whether Linux's own `link` rewrites `i_pino` is unverified. An unlink or a rename over one name drops one link
and keeps the inode's other names; the last name's removal makes it an
orphan, as for any file. A rename of one name of an inode with several
links moves that name alone and leaves `i_pino` as it is; a rename of an
inode left with one link names its parent again.

### Segment summaries

Each segment's summary block lives in the SSA at `ssa_blkaddr` plus its
number ([F 45]). The durable view takes a segment's summary from the
committed pack when the segment is one of the committed checkpoint's data
logs, rebuilds it from the blocks' footers when the segment is one of its
node logs ([F 31], [R 23]), and reads the segment's SSA block otherwise.
Three readers decide by a valid block's summary: replay's stale-owner
check ([R 57]), the cleaner ([R 80]) and `fsck.f2fs` ([T 68]). None of
them decides by the summary of a block that was invalid at the
checkpoint: replay consults a block's summary only while the block is
valid in the replayed state, and a block invalid at the checkpoint
becomes valid only through `set_slot` or `set_node`, which record its
summary in the state. So the durable view reads a segment's SSA block
only when the segment held a valid block at the committed checkpoint and
was not one of its logs, and the summary rule follows:

**An SSA block is written only for a segment that held no valid block at
the committed checkpoint, or was one of its six logs.** Every summary
the state changes lies in such a segment, so the rule costs nothing: a
block becomes live only at an address the allocator gave, in a committed
log's segment or in a free segment a log entered, or at an address
replay adopts, which [Replay](#replay) allows only in the same two
kinds. **Each checkpoint writes the SSA block of every unpublished
summary whose segment is not one of its own logs.** A current data log's
summary goes into the pack instead, and a current node log's into the
pack at an unmount checkpoint, as Linux's rule is; otherwise a mount
rebuilds it from the footers. So after every commit each valid block's
summary is where the new durable view reads it, whether a log left its
segment or replay adopted it in a segment no log enters again
(`fsck.f2fs` checks every one, [T 68]), and only the new checkpoint's
logs keep unpublished summaries.

A mount meets one case the rule refuses: a Linux chain can place a
replayed data block in a segment that held valid blocks at the
checkpoint, a threaded log's ([R 33]), or move a block valid at the
checkpoint to another slot ([R 57]). The mount checkpoint copies such a
block into the warm data log instead of adopting it where it lies
([Replay](#replay)), so the old
segment's SSA block keeps every entry the old checkpoint needs, and the
stale entry it keeps for the block, now invalid, is read by no one.

## Durability

### What is durable when

| Event | Durable at | Through |
| --- | --- | --- |
| a namespace change, a setattr, a write | the next checkpoint, or an `fsync` record of the file when the change is the file's own | the checkpoint's commit; the record's commit block |
| an `fsync` of a regular file that a record can express | its record's commit block | [fsync](#fsync) |
| any other `fsync` | a checkpoint it waits for | [Checkpoints](#checkpoints) |
| a checkpoint on the durability facet, frozen or not | its commit | [The interface](#the-interface) |

An answered `fsync` of a regular file makes durable everything about the
file: its bytes, its size and attributes, and each name it has. A record
carries all of that only when the file's one name is the one a replay
gives it ([fsync](#fsync)); an `fsync` after the file was renamed or
linked, or of a file created in a directory itself new since the
checkpoint, waits for a checkpoint instead, which makes the whole tree
durable as it stands. So `sync; rename(a, b); fsync(b)` leaves `b`, and
no `a`, after any later cut.

A checkpoint runs at least every 5 s while anything is dirty, the period
`f2fs_checkpoint_period_ms` of `abi/formats/f2fs.txt`, when the
epoch's charge or its dirty state reaches its bound, when the cleaner
needs prefree sections
freed, at an `fsync` that a record cannot express, and on the durability
facet. A tick that falls due during a long request is taken before that
request's next step, not after its answer. A write the volume answered is in the next checkpoint whatever its
file's state, since the checkpoint writes every dirty node. So a change
no `fsync` commits is lost to a cut for at most about 5 s, the period of
ZFS's transaction groups and of ext4's metadata commits, where FreeBSD's
syncer leaves about 30 s ([research-close-sync.md](research-close-sync.md));
closing a file commits nothing, there as here. An idle volume writes
nothing, and the period's cost to a light load is in
[Performance](#performance).

**A file replaced by a rename** is durable only with its data. A program
that replaces a file writes a new one, closes it and renames it over the
old name, often with no `fsync`. ext4 orders that case on purpose: with
`auto_da_alloc`, on by default, it forces a new file's data out before a
rename over an existing name commits in its journal, so a cut never
leaves the name on a file of zero length; it promises the order only,
not that the rename is durable
([research-close-sync.md](research-close-sync.md), from ext4's
administration guide). erXos's F2FS gives the same order by
construction, with no mechanism of its own and no write beyond the
checkpoint the rename waits for anyway. A write's data blocks are
written and answered before the state that maps them is adopted, and a
checkpoint's first flush covers them before its last block is written
(ordering 1); a checkpoint commits a prefix of the volume's steps, every
step adopted before it began, so one that commits a rename commits every
write answered before the rename, whole. No record makes any part of a
rename durable ahead of a checkpoint: a file renamed since the
checkpoint takes none, and a record names its file only where the
committed tree has no entry of that name, so its replay removes no
other file's name ([fsync](#fsync)).
So after a cut the replaced name holds the old file whole until the
checkpoint that commits the rename, and the new file whole from it on,
never a name on missing or zeroed data. As on ext4, the rename itself is
durable only at that checkpoint, within the period, or once an `fsync`
of the file or its directory answers. The order rests on the medium's
flushes, so it holds only where they are honoured
([The device flushes](#the-device-flushes)); it covers what reached the
volume before the rename, which for a shared mapping's stores is what
its `msync` or `munmap` wrote ([design-files.md](design-files.md)). A
file replaced by truncating it, an open with `O_TRUNC` and then writes,
is not ordered so, unlike on ext4: a checkpoint between the truncate and
the writes commits the file empty, and a program that must not leave it
so writes a new file and renames it, or calls `fsync`.

### Checkpoints

A checkpoint starts when no step of a mutation is in flight, between two
requests or between two steps of a long one ([Operations](#operations)),
and mutations that arrive meanwhile wait until it commits; reads go on. Its plan, built
whole from the state at its start:

1. **Write the dirty dentry blocks**, allocating each in the warm data
   log and setting the directory's slots, then **the dirty nodes**: direct
   nodes and inodes, then indirect nodes, each allocated in its log with
   its footer completed at allocation: the epoch's `cp_ver` (the
   committed version, with the committed CRC in the upper 32 bits), the
   log's next block, no fsync or dentry mark ([R 35], [R 43]).
2. **Write the NAT blocks** holding a changed entry, each whole, into the
   copy the committed version bitmap does not select, flipping its bit
   ([F 34], [R 3]); **the SIT blocks** the same way ([F 38], [R 4]); and
   **the SSA block of every unpublished summary** whose segment is not
   one of this checkpoint's logs, which the summary rule allows
   ([Segment summaries](#segment-summaries)). The journals are empty, and
   entries the mounted checkpoint kept in its journals are written to
   their blocks here ([F 47]).
3. **Write the pack body** into the pack the committed checkpoint is not
   in: the header block, the payload blocks that continue the SIT version
   bitmap ([F 23]), the orphan blocks when orphans exist ([F 26]), the
   three normal data summaries of the current data logs, and at an
   unmount checkpoint the three node summaries ([F 20]).
4. **Flush.** Then **write the last block**, the header's copy, and
   **flush** again. The checkpoint is committed when that flush is
   answered, and this is the one place anything is released: the
   prefree sections, closed and with no live block, join the free set,
   freed nids join the pool, the unpublished summaries become the new
   logs' alone, the epoch's facts, charge and dirty state clear, the
   count of blocks allocated in the epoch returns to zero, the epoch
   ends, and the checkpoint is reported.

The header carries the new version, one above the committed one, the
counts, the six logs' positions, all `alloc_type` LFS, and the flags:
`CRC_RECOVERY` always, `ORPHAN_PRESENT` exactly when orphan blocks are
written, `UMOUNT` only on an unmount checkpoint, a freeze's or an
unmount's, after which no write follows, `FSCK` once the volume has met a malformed structure, never
cleared ([R 27]), and `FSCK` and `QUOTA_NEED_FSCK` when the mounted
checkpoint had them; erXos sets no other flag. The CRC covers the header
as [F 51] says, with `checksum_offset` 4092. `free_segment_count` is
counted from the SIT the plan writes: segments with no valid block that
are not a log's ([T 74]). The orphan list is bounded as Linux bounds it,
(512 - 8 - `cp_payload`) x 1020 inodes ([R 74]); an unlink that would
pass it answers `enospc`.

A failed write or flush in any phase ends the volume process. Until the
last block's flush is answered nothing the committed checkpoint and its
chain reference is reused, so the medium holds that view whole, and the
new checkpoint too if its last block landed ([C 5], [C 6]); the restart
mounts the newer complete one.

### fsync

An `fsync` of a regular file writes a **record** when the record can
express everything about the file that changed since the checkpoint, and
asks for a checkpoint otherwise. The record is possible when all of these
hold, each a fact the epoch keeps:

* the file has one link and has not been renamed or linked since the
  checkpoint, so its committed entry, or the one recovery recreates from
  its `i_name` and `i_pino`, is its only name ([R 40], [R 56]);
* if the file was created since the checkpoint, its parent directory was
  not, and the committed tree has no entry of its name in that parent, so
  replaying the record's dentry mark removes no name: a file made under a
  name that another file held at the checkpoint, renamed or unlinked
  since, waits for the checkpoint that commits both changes together;
* no node of the file was freed since the checkpoint, since a chain can
  replace a dnode but not remove one;
* the blocks valid at the checkpoint and those allocated in the epoch
  number at most `user_block_count`, so the replayed state fits beside
  the committed one ([R 41]);
* the epoch's charge, with the record's, stays within its bound, so the
  mount checkpoint after a cut fits ([The room rule](#the-room-rule)).

Otherwise the `fsync` waits for a checkpoint. Directories, symlinks and
other kinds always do, as in Linux ([R 40]). A checkpoint is always a
correct answer to an `fsync`, so the record is an optimisation of it: a
volume whose decision answered "checkpoint" every time would keep every
requirement but the records Linux replays
([What erXos matches](#what-erxos-matches)). A record also writes its
commit block twice at one address, the second time over its pre-image,
a backward write inside the unit the warm node log is filling; whether
the Pi's card takes that write well enough for a record to beat a
checkpoint is the card measurement's question
([Performance](#performance)).

**The record's plan** has two phases, both in the warm node log:

1. Every dirty direct node of the file but its inode block, unmarked, and
   at the address the file's **commit block**, its inode block, will
   take, that block's **pre-image**: the commit block exactly as it will
   be written, with the fsync mark, the dentry mark when the file was
   created since the checkpoint and has no record yet in the epoch
   ([R 43-44]), its `next_blkaddr` and its inode checksum, but with every
   bit of the footer's `cp_ver` inverted, so that it matches the epoch
   under none of the three matching rules ([R 50]). Then a **flush**.
2. The commit block, over its pre-image. Then a **flush**, and the
   `fsync` is answered.

Only a file's last block in a record, its commit block, is marked, which
is Linux's atomic form ([R 45]): recovery replays a file's chain blocks up
to its last marked block and none after, and the walk ends at the first
block whose `cp_ver` does not match. So a record is replayed whole or
not at all, and three facts make every reader agree on which:

* every data block the record's dnodes name was written, and answered,
  before the first flush (ordering 1), and every dnode of the record and
  the pre-image were written before it, so a durable commit block means
  durable, whole data and dnodes;
* the commit block and its pre-image differ only in the eight bytes of
  `cp_ver`, bytes 4084 to 4091 of the block, inside its last sector
  ([F 43]). A write the cut interrupts leaves each sector old or new, so
  the block at that address is the pre-image or the commit block. The
  pre-image ends erXos's walk, Linux's ([R 51]) and `fsck.f2fs`'s
  ([T 57]) before the record, and the commit block is whole. The
  pre-image carries the commit block's checksum, which fails against its
  own footer, but no reader reads it as an inode: no NAT entry names it
  and every walk stops at its footer;
* a torn unmarked dnode of the record lies after every earlier marked
  block of its file, so replay passes it over in erXos and in Linux
  ([R 54-55]), and `fsck.f2fs` collects only marked dnodes ([T 57]).

The record therefore needs no inode checksum to check itself, and a
volume without `INODE_CHKSUM` writes records too.

An `fsync` is one request, and the volume runs one request at a time, so
records are written one at a time, and a chain is a sequence of complete
records with at most one incomplete one at its end. Folding the records
of the `fsync`s that wait into one, group commit, is left for a latency
measurement to ask for ([todo-performance.md](todo-performance.md)). An
`fsync` that arrives while a checkpoint is in flight waits for it and is
then planned in the new epoch, so no record straddles a checkpoint.

Indirect nodes are never in a record; recovery builds the path to a
replayed dnode ([R 57]), and the next checkpoint writes the file's
indirect nodes. A record's blocks are live, and the blocks they replace
stay in sections only the next commit can free, so a chain block is
never overwritten before a checkpoint makes it unnecessary.

### The device flushes

The design asks two things of the block service and nothing else: that a
write is answered only once the controller reports it written, and that
a flush is answered only once every write answered before it is durable
on the medium ([design-storage.md](design-storage.md#data-model)). It
needs no forced-unit-access write: where Linux writes a commit block with
a preflush and FUA ([R 8]), erXos writes it after one flush and before
another. Of the medium it assumes what the storage design does: a sector
written whole or not at all, and nothing larger: a run of several blocks
in one request may land in part, and the design needs no more than each
sector, since a run never holds both a block and what must be durable
before it. On media
that do not honour flushes, SD cards among them, no ordering holds,
which [design-storage.md](design-storage.md#invariants) already records
as a residual. Whether an SD card's own cache is on changes none of
this: an answered write is durable only once a flush is answered, on
every transport ([design-storage.md](design-storage.md#the-sd-host-controller)).

### Freezing

A freezing checkpoint ([design-storage.md](design-storage.md#interfaces))
reaches the volume after `erx_fs` has closed mutation admission and every
grant has finished the writes it admitted. The volume writes an unmount
checkpoint, `UMOUNT` set and node summaries in the pack, and from its
commit answers every mutation `erofs`. An unmount writes the same
checkpoint before the volume ends. Both write it whether or not the epoch
changed anything, so the medium a freeze or an unmount leaves always ends
in an unmount checkpoint. A checkpoint without a freeze, the
vault's, is an ordinary checkpoint. Each answers only once its last flush
is answered, so the trial's read-only mount and the next normal mount both
find every write the service acknowledged, with an empty chain. The room
rule keeps a checkpoint possible at every moment, so a freeze never waits
on the cleaner.

### Discards

Discards are a later stage, enabled only once the card measurement
shows they pay ([Performance](#performance)); until then the volume
sends none, and everything else in this design runs and is tested
without them. In the stage, every section a checkpoint's commit frees
is discarded after the commit, when the window's `discard` is not
`none`, in requests of at most that many sectors, as Linux discards
only after the commit that frees the blocks ([R 37], crash state
[C 6]). Freeing the sections and sending their discards are one action
of the volume process, taken in the turn that sees the commit answered
and before any step that can allocate, and the window serves its one
client in order, so every write into a reallocated section reaches the
medium after that section's discard. A discard touches only sections no
durable view references, so whatever a discarded sector reads after it,
or after a cut during it, no reader reads it, and a failed discard is
logged and changes nothing else. The stage adds to the power-cut
harness's model that each sector of a discard sent after the last
answered flush reads as its old bytes, zeros or a fill no write makes,
and adds its tests: exactly the sections each commit freed are
discarded, within the window's `discard`, and none when it is `none`;
each discard precedes the first write into its section (seeded fault:
the sections released to the allocator one step before their discards
are sent); and every workload gives the same trees with discards and
without (seeded fault: a new dentry block written only up to its last
used slot, trusting a discarded section to read as zeros). Whether the
erase of a whole section stalls the requests queued behind it is part of
the measurement that enables the stage.

## Mount and recovery

### Mount

A mount is pure until its last step, and reads in this order, each
check failing the mount with `eintegrity` and a log line naming the
structure and the rule, after writing nothing:

1. **The superblock**: both copies, at byte 1024 of blocks 0 and 1
   ([F 7]); a copy is valid under every rule of [F 54], with the
   checksum when `SB_CHKSUM` is set ([F 13]), and when its `block_count`
   and the main area's end lie within the partition's window, which
   bounds every table the mount loads by the partition itself, when its
   checkpoint area lies after the superblock's two blocks and has the
   two segments the two packs start ([F 19]), and when its SSA has a
   summary block for every main segment ([F 45]), bounds Linux leaves
   out, so no pack reaches past the area or over a superblock copy and
   no summary lies in the main area; the first valid copy wins, and a
   bad copy is logged and left as it is. Then the chosen copy alone
   passes erXos's feature sets and their dependency and names no device
   list, or the mount fails: a copy erXos refuses on these never yields
   to the other copy, which may be older.
2. **The checkpoint pack**: both packs' first and last blocks; a pack is
   valid when both pass their CRC, its total is above 2 and at most 512,
   and both carry the same version; the later version under wrap-around
   comparison wins ([F 22], [R 14-16]); then every check of [F 55] on the
   chosen one, erXos's set of checkpoint flags, and the bitmaps' bounds:
   the SIT and NAT version bitmaps have exactly the sizes the superblock
   implies, and they fit the header or the payload blocks they occupy
   ([F 23]), which Linux does not check and f2fs_reader does
   (`checkpoint.rs` l.106-130).
3. **The pack's contents**: the payload, the orphan blocks (each
   `entry_count` at most 1020, [F 26]), the data summaries in either
   form, the node summaries when the pack has them, the journals within
   their bounds ([F 32]). Linux finds compact summaries from
   `cp_pack_start_sum` and normal ones from the pack's end ([F 30]);
   erXos requires the two to agree, so the data summaries are the blocks
   between `cp_pack_start_sum` and the node summaries, and requires each
   journal to name a nid the NAT holds, or a main segment, at most once,
   so no entry hides another: bounds Linux leaves out.
4. **The SIT**, whole, from the selected copies with the journal over
   them, and its checks: each count equal to its map's set bits and at
   most 512, each type below 6, node valid blocks equal to
   `valid_node_count`, every log's next block free ([F 39]), and every
   log's segment, when it holds a valid block, of the log's own type, so
   the pack's summaries of it and its SIT entry describe blocks of one
   kind: fsck's check that a current log's segment has its log's type
   ([T 75]), limited to a segment that holds a valid block.
5. **The current node logs' summaries**, from the pack, or for a
   read-write mount rebuilt from their segments' footers ([F 31]); a
   read-only mount writes no summary and needs none of them.
6. **The root inode**: a directory with non-zero `i_blocks`, `i_size` and
   links ([F 55]).
7. **The walk**, **orphan cleanup** and **replay**, below.

A read-write mount then writes the mount checkpoint; a read-only mount
serves the state as it is.

**The mount's allowance.** What a mount holds in memory is admitted
against one allowance, a fixed share of the storage domain's memory
grant, counted in bytes. The SIT, whose size the superblock's count of
main segments gives at about 160 bytes a segment, is admitted before
step 4 reads it; the walk admits each block it adds to the footprint,
and replay each block it makes dirty, against what remains. A mount that
would pass the allowance stops there and fails with `enomem`, writing
nothing, with a log line naming the allowance and what passed it. The
storage domain's grant is sized to cover the SIT of each partition it
mounts and a chain erXos writes, whose footprint and replayed nodes the
epoch's charge bounds ([The room rule](#the-room-rule)), so only a Linux
chain, or a medium larger than the grant was sized for, meets the bound.

### The walk

The walk starts at the warm node log's next block of the chosen
checkpoint ([R 49]) and follows each footer's `next_blkaddr`. It ends,
normally, at the first address outside the main area, the first block
whose `cp_ver` does not match the checkpoint, or the first inode block
whose checksum fails on a volume with `INODE_CHKSUM`. A block matches
when its `cp_ver` equals the version with the CRC in the upper 32 bits if
the checkpoint has `CRC_RECOVERY`, the low 32 bits if it has
`NOCRC_RECOVERY`, which `fsck.f2fs` sets, or the plain version otherwise
([R 50], [R 78]).

The checksum rule never meets a chain erXos wrote, whose commit blocks
cannot tear (ordering 4). It meets a chain Linux wrote whose last marked
inode block tore, and there it is erXos's own choice: how Linux treats
such a block was not traced (open question 4 of part 2), and the oracle's
torn-record probes ([The Linux oracle guest](#the-linux-oracle-guest))
record what Linux does. erXos follows Linux where Linux ends the walk or
passes the block over, and keeps ending the walk where Linux would replay
the torn block's addresses, a difference the probes pin as a documented
improvement.

The walk is bounded by what erXos's own writer can leave. Within an
epoch the warm node log receives node blocks from two writers only,
records and a checkpoint (a mount checkpoint's lie past the walk's end,
which still ends the walk:
[The mount checkpoint](#read-write-mounts-the-mount-checkpoint)), and
the epoch's charge
([The room rule](#the-room-rule)) counts every block either writes: a
record's node block three times, and each node a checkpoint writes once,
as the dirty node it was; dentry blocks go to the warm data log, which
the walk never reads. The volume keeps the charge, since the on-disk
format bounds no chain: it runs a checkpoint before any step would carry the charge past 512
([What is durable when](#what-is-durable-when)), so the charge stays
within 512 until a commit clears it. So whatever a cut leaves after the checkpoint, complete records, a
torn one, and the nodes a checkpoint the cut interrupted had written,
which carry the epoch's version and no mark and so extend the chain
without being replayed, the walk meets at most 512 matching blocks and
reads one more, its end. The bound is computed from the charge's
constant, never written down a second time. A walk that reaches the
bound without ending fails the mount with `eintegrity` and a log line
saying that the chain is longer than erXos replays and that one mount
in Linux, which replays it and writes a checkpoint, makes the volume
mountable here; only a Linux chain can be that long, since Linux sets
no limit by default ([R 41]). An address the walk has already read ends
it as a loop, and a chain block valid at the checkpoint ends it too,
each failing the mount, as `fsck.f2fs` treats both ([T 57]). A read
error fails the mount with `eio`. Every block the walk read, its end
included, is the walk's **footprint**, which the mount's allowance
admits as the walk grows it ([Mount](#mount)).

### Orphan cleanup

When the checkpoint has `ORPHAN_PRESENT`, every listed inode is loaded,
must have no link, and has its blocks, nodes and xattr node freed through
`set_slot` and `set_node`, in memory, before replay, as Linux orders it
([R 75]). The freeing is the one an orphan's last hold starts
([The interface](#the-interface)): steps of at most 64 nodes, a node's
children before it, each unlinked from its parent as it goes, so a checkpoint the
room rule forces between two steps still lists the orphan. An orphan
whose inode is not an inode, or has links, or whose freeing fails a check,
fails the mount. A read-write mount whose cleaning cannot make room to
free its orphans mounts read-only: from the checkpoint it mounted when
that cleaning committed nothing, else from a freezing checkpoint of what
its last commit and the moves after it hold, since that commit may have
freed sections the mounted checkpoint names and the moves after it
written over them.

### Replay

Replay runs in two passes over the chain, as Linux's does ([R 54-55]).
The first finds, for each inode, its last marked block and its last
dentry-marked inode block, and creates every inode a dentry mark names
that the checkpoint does not have (its NAT entry empty, or the mount
fails), so the numbers of new inodes are taken before the second pass
allocates any. A chain block of an inode that neither exists nor is
created is passed over. The second pass takes the chain's blocks in
order and replays, for each inode, the blocks up to its last marked
block:

* **an inode block** sets the inode's attributes, the ones [R 55] lists,
  and its inline area or address array;
* **the inode's last dentry-marked block** links its `i_name` into
  `i_pino`, which must exist: an entry already naming the inode is kept,
  and an entry naming another inode is removed first, that inode being
  freed at once if it has no link left, since no grant holds anything at
  mount ([R 56]);
* **a direct node** replaces the dnode at the same node offset of the
  file, whose offset must match the node already there, allocating the
  path's indirect nodes and their nids from the nids still free, and
  every slot of it goes through `set_slot`: a new address that another
  slot holds, by the block's summary confirmed against that slot, is
  cleared from it first, and a new address still valid after that fails
  the mount ([R 57], [R 60]); a recovered address past the end of the
  file raises `i_size` to cover it unless the inode keeps its size
  ([R 57]); an xattr node replaces the inode's xattr node under a new
  nid.

Which inode keeps its size the facts records do not say: `i_advise` has
a keep-size bit, 0x10 ([F 40]), which an inode block's replay carries
over ([R 55]), and whether Linux's recovery tests that bit, or another
condition, is unverified. erXos tests the bit in the inode as replay has
it when the dnode is replayed, and the oracle guest's keep-size probe
([The Linux oracle guest](#the-linux-oracle-guest)) settles the rule.
erXos's own records never meet it: each ends with its inode block,
whose replay sets the size last ([R 55]).

Every rule of [R 60] that fails recovery fails the mount. Replay changes
only the state, and in it the two kinds of block are treated
differently:

* **Nodes are never adopted.** Every node replay sets, creates or
  changes, the replayed dnodes and inodes, the new indirect and xattr
  nodes, and the directories whose entries it changes, is dirty in the
  state with no address, its footer, nid, offset and checksum as the
  state has them, and the mount checkpoint writes each into a new block.
  A chain's node block is never live in the replayed state; it is only in
  the footprint.
* **Data blocks are adopted where the summary rule allows.** A data
  block a replayed slot names is live where it lies when its segment
  held no valid block at the committed checkpoint or was one of its
  logs, as [R 58] adopts it, and its section leaves the mount's free set
  ([The mount checkpoint](#read-write-mounts-the-mount-checkpoint));
  `set_slot` records its summary, and the
  mount checkpoint writes that segment's SSA block unless the segment is
  one of its own logs, whether or not a log ever enters it again
  ([Segment summaries](#segment-summaries)). Otherwise, which only a
  Linux chain can make, the mount checkpoint copies it: the block is
  read, written to the warm data log, and installed with
  `set_slot` once its write is answered, before the checkpoint's first
  phase. Its old address is then invalid, and the old segment's SSA block
  is not written.

erXos's own chains need no copy: their data lies in segments its logs
entered free during the epoch, or in the committed warm data log's, and
the mount checkpoint publishes those segments' summaries, which the
checkpoint the cut prevented would have written.
Replay sees Linux's chains, which may hold inline data, `NEW_ADDR` slots,
several marked blocks per inode and addresses moved between slots, and
erXos's, which hold none of those but the marks; the same functions take
both.

Replay's dirty blocks are admitted against the mount's allowance
([Mount](#mount)), which every chain erXos writes fits; a Linux chain
whose replay would pass it fails the mount with `enomem`, writing
nothing.

**A failed recovery fails the mount.** Linux instead mounts again without
roll-forward, at the checkpoint, and marks the volume for `fsck.f2fs`
([R 62]): that serves a state without fsynced data as if it were the
volume. erXos writes nothing, and the files stay on the medium for a
repair, as every failed mount of a storage domain leaves them
([design-storage.md](design-storage.md#read-write-storage)); presenting
the checkpoint after discarding acknowledged records would break F2-R3
for every program that trusted those `fsync`s.

### Read-only mounts

A read-only mount, a trial's or one that a volume's features, size,
sections or room require, runs every step above in memory and writes nothing: the
volume answers every mutation `erofs`, runs no cleaner and no timer, and
its checkpoint and freeze requests answer at once with nothing to do. It
serves the replayed state, so it shows every acknowledged `fsync`
without writing it. Linux, by contrast, replays and writes even on a
plain `ro` mount of a writable device, and refuses the mount on a
read-only device that has something to replay ([R 69-70]).

**A trial's mount replays in memory**, rather than mounting without
recovery as Linux's `norecovery` does: F2FS has one read-only mount, and
no second mount mode exists to build and test. After the freezing
checkpoint that precedes a trial the chain is empty, so the trial sees
the files a mount without recovery would; after an unordered end it
also shows the acknowledged `fsync`s. It writes nothing, so F2-R5 and
the trial's guarantee hold. Linux's `ro,norecovery` mount ([R 67]) stays
the oracle's check of erXos's checkpoints without their chains
([The Linux oracle guest](#the-linux-oracle-guest)).

### Read-write mounts: the mount checkpoint

A read-write mount, after replay and before anything allocates, takes
its free set and its logs' positions from one set of blocks, the
**durable view's blocks**: every block live at the committed checkpoint,
every block of the walk's footprint, its end block included, and every
data address a replayed slot names, adopted or to be copied. These are
the blocks a cut returns to until the mount checkpoint commits, and the
mount derives from them alone:

* **the free set**: a section is free when none of its blocks is one of
  them and no log of the committed checkpoint holds it, the definition
  of a free section ([The durable view is never overwritten](#the-durable-view-is-never-overwritten))
  applied to the durable view;
* **each log's position**: the block after the last of them in its
  section, over every segment of the section and not only the committed
  one, which is where an appending log may continue. A log takes a free
  section instead when no block remains after that one, when the
  committed checkpoint marks it SSR, since erXos appends only, when
  another log's current segment lies in its section, since no two logs
  share a section
([Sections and logs](#sections-and-logs)),
or when that block lies in another segment of its section that holds a
block live at the checkpoint: that segment's summary is only in its SSA
block and its type may not be the log's, so the log leaves it closed
rather than read the one and rewrite the other. Only a volume another
writer left meets this; a segment past the committed one that holds only
footprint blocks, as a record across a segment boundary leaves, is
resumed in. A log that resumes in a segment of another type, which the
mount allows only of a segment holding no valid block (step 4 of
[Mount](#mount)), enters it as a log enters a free section's first
segment: the SIT gives the segment the log's type, so the blocks the
mount checkpoint writes there count as the log's kind.

A log takes its position this way whether or not the mount checkpoint
writes into it, so no log keeps a position before a block replay made
live, and the running volume after the commit appends past every such
block. The mount checkpoint, its copies included, therefore writes only
past the last of those blocks in a log's section or into a section that
holds none of them, and a cut during it leaves the old checkpoint, the
chain with its end block, and every data block the records name exactly
as the mount read them. Every log of a shared section moves, so the
mount checkpoint writes nothing into a section two logs held. On a
volume erXos last wrote, a log takes a free section only where the
durable view's blocks reach the end of its section, as the epoch's
appends can make them; only a volume another writer left moves logs for
sharing or SSR, at most six sections' worth. The mount checkpoint's node blocks carry the
committed epoch's version, as a checkpoint's do, and lie past the walk's
end block, which stays as the walk read it, so the old view's walk still
stops there and never reaches them.

The mount then writes the mount checkpoint, an ordinary checkpoint of
the replayed state, after the copies of [Replay](#replay). It is written
whether or not anything was replayed, which also closes the unmount
checkpoint's `UMOUNT` and commits orphan cleanup. Only after its commit
does the volume admit a request that changes anything.

What the mount checkpoint writes into the logs is bounded by the epoch's
charge the volume carried before the cut, so the room rule that every
erXos volume keeps leaves it the free sections it needs
([The room rule](#the-room-rule)). A volume another writer left whose
mount checkpoint, copies and moved logs included, does not fit its free
sections mounts
read-only instead, with a log line naming the shortfall.

## Space and the cleaner

### The space a volume offers

The volume's space is the checkpoint's `user_block_count` ([F 21]) or
less: erXos counts at most (M - 16) x B blocks, where M is the main
area's sections, B the 512 x `segs_per_sec` blocks of a section, and 16
the overprovisioning the cleaner's argument below rests on: it needs
more than 10, and the rest raises what each victim gains. **A volume
whose main area has 16 sections or fewer therefore offers erXos no space
and mounts read-only**, with a log line naming M, as a volume with a
feature outside W does ([Scope](#scope-features-and-forms)).
`mkfs.f2fs` makes such a volume with one-segment sections on a device of
44 MiB, its smallest, with 14 main segments ([T 17]), up to just under
50 MiB, by the arithmetic of [T 11-12], and with larger sections on
proportionally larger devices. erXos's format overprovisions at least 16
sections ([Formatting a volume](#formatting-a-volume)), so on its own
volumes the checkpoint's count is never the larger; on a writable volume
`mkfs.f2fs` made with one-segment sections, whose overprovisioning can
be as little as 10 segments ([T 15], [T 18]), erXos answers `enospc` up
to six segments earlier than Linux would. A step that would take `valid_block_count` past the space answers
`enospc` before it changes anything, as does one that needs more nodes
than the NAT has free nids.

### The room rule

Space alone does not make a checkpoint possible: a checkpoint writes its
nodes and dentry blocks into the logs, and a log that fills takes a free
section. Two bounds and one rule keep every checkpoint possible; every
count of segments in them is of sections, the logs' unit:

* **The epoch's charge** counts what a checkpoint would write into the
  logs: the dirty nodes and dentry blocks, and what the mount checkpoint
  would write after a cut, three blocks for each node block of the chain
  (the node and the two indirect nodes a new path can need) and eight for
  each dentry mark in it (the parent's dentry blocks, nodes and inode
  when its directory grows a level, and the entry and inode of a name it
  replaces). The charge stays within 512 blocks: a step that would pass
  it waits for a checkpoint, and an `fsync` whose record would pass it
  takes a checkpoint instead. So any checkpoint, a running one or a
  mount's after a cut, writes at most 512 blocks into the logs, and,
  since a section holds at least 512, no log takes more than one free
  section for them.
* **`need(State)`**, which the checkpoint planner answers, is the larger
  of the free sections the next checkpoint takes, from the written logs'
  free tails and the blocks the charge puts in each, and the free
  sections the mount checkpoint of the durable view would take, which
  the planner finds with the mount's own position rule over the durable
  view's blocks the running volume knows: those live at the checkpoint,
  the chain it wrote with the block after it, and the data its records
  name ([The mount checkpoint](#read-write-mounts-the-mount-checkpoint)).
  The volume writes two logs, so it is at most two.
* **The rule**: every step leaves at least `need` free sections, and
  every step but a cleaning step or a checkpoint leaves at least
  `need + 2`, the two a cleaning step may take: the warm data log's for
  its moves and the warm node log's for the dnodes they dirty. A step
  the rule refuses waits while the volume checkpoints, when a checkpoint
  would free sections, or cleans, and answers `enospc` when neither can
  make room; an `fsync` whose record it refuses takes a checkpoint
  instead.

So a checkpoint always finds its segments, at every moment and after any
cut, since every step leaves `need` and a checkpoint takes at most that,
and a freeze or an `fsync` never fails for
want of room (F2-R8).

### The cleaner

The cleaner is steps of the volume process. When free sections fall
below `need + 6`, the volume runs cleaning steps between requests: after
each request it asks itself for one step, which runs behind the requests
already waiting. When the rule refuses a request's step, the step waits
for rounds of foreground cleaning, each a cleaning step while free
sections are below `need + 6` and a checkpoint of what the epoch holds
when no step can be taken, and answers `enospc` when a round can make no
room or after twice the main area's segments in rounds, about one
cleaning of the whole volume, which bounds the wait on the most
fragmented volume below. A step that passes its victim over makes no
room, so its round goes on with the next victim, and a block read the
window refuses ends the request with `eio`. The cleaner works in sections, whatever their
size, so a volume of another writer with several segments per section
(`mkfs.f2fs -s` makes them, and eight of syzkaller's sixteen seeds have
two) is cleaned as erXos's own are.

* **Victim**: the **closed** section, one that is neither free nor any
  log's, with the fewest valid blocks, whether its log filled it or left
  it part written (greedy, [R 84]). It stays the victim in progress until
  it is empty. A prefree section, closed with no valid block, needs no
  move: a checkpoint frees it.
* **Move**: the step needs the valid blocks of one segment of the victim
  and that segment's summary; a
  data block is live when the dnode its summary names still holds its
  address at the summary's index, and a node block when the NAT still
  maps its nid there ([R 80]). Each live data block is written to the
  warm data log and, once answered, installed with
  `set_slot`, which dirties its dnode; each live node block is marked
  dirty, so the next checkpoint writes it afresh, as Linux's cleaner
  re-dirties nodes ([R 81]). The victim, emptied, becomes prefree, and
  free at the next checkpoint's commit ([R 82]). A valid block that is
  neither live nor a dirty node's waiting for that commit is one no node
  holds, which only a damaged volume has: a victim left with nothing
  else fails the step with a diagnostic, as does one whose step fails
  any other check, and the cleaner passes its section over, choosing no
  victim among the passed sections until that section is free again or
  the volume is mounted again, rather than taking the same failing step
  at every request.
* **Freeing**: when cleaning has emptied sections that are still
  prefree, it asks for a checkpoint.

One step moves the live blocks of one segment of the victim, at most 512
blocks, whatever the section's size, so requests run between steps. Cost-benefit victim choice for background cleaning ([R 84]) is
left for a measurement to ask for ([Performance](#performance)).

**Why a victim exists.** No step but a cleaning step or a checkpoint
takes more than one free section: a write is split so, and a record's
nodes are held within the charge. So when the rule refuses such a step,
fewer than `need + 3` free sections remain, at most four, and the six
logs hold six more, written or not, so at least M - 10 sections are
closed, holding every valid block outside the logs. Valid blocks number
at most (M - 16) x B, fewer than M - 10 full sections hold, so some closed
section has an invalid block, and the greedy victim gains at least one;
the format's 2 % overprovisioning raises that gain to about ten blocks
on large volumes. Each cleaning-and-checkpoint round frees the victim's
section and writes its valid blocks, and the dnodes their moves dirty,
into the logs' free tails, taking a free section only when a tail runs
out, so the rounds gain free sections on balance whenever the victims'
valid blocks and dirtied dnodes average less than a section. That holds
for every pattern but the most fragmented, where each moved data block
dirties a dnode of its own; there the volume answers `enospc` before it
is full, which loses nothing, and the property tests of
[Verification](#unit-and-property-tests) drive every format size to full
churn to measure it.

### Quotas

Per-principal quotas on the data partition are M10's
([plan.md](plan.md#m10-users-without-a-container-runtime),
[design-storage.md](design-storage.md#read-write-storage)), and F2FS
offers nothing for them until then: no principal's usage is counted. The
mechanism, Linux's project quotas or a count rebuilt at each mount, is
chosen once M10's facts record on quota files and its attribution and
reserve contract exist, not here: recounting serves if only erXos
enforces quotas, project quotas if usage must persist across Linux's
mounts. The feature set changes then, and the partitions are created
afresh.

## The interface

F2FS serves the tree littlefs serves, through the same `erx_fs` grants;
nothing above the callback module changes.

* **The callbacks.** `erx_f2fs` implements every callback of `erx_fs`:
  `walk`, `forget`, `getattr`, `open`, `read`, `readdir`, `readlink`,
  `statfs`, `clunk`, `write`, `make`, `setattr`, `unlink`, `rename`,
  `fsync` and `xattr`. `make` keeps files, directories, symlinks and hard
  links, and answers `eperm` for device nodes, as littlefs's does; F2FS
  keeping links and symlinks is a documented improvement over littlefs in
  the parity corpus. `xattr` answers `enotsup`. A device node, FIFO or
  socket Linux made shows in `readdir` and `getattr` and answers `open`
  with `enotsup`; a directory opened for writing answers `eisdir`, and a
  symlink, which the server never follows, `eloop`. An open needs the
  owner's permission bits for its access, by the rule erx_ramfs's opens
  follow too (`erx_fs:open_permitted/3`), and a handle answers
  only the access it was opened for (`eacces` and `ebadf`), as erx_ramfs's
  opens and handles do. A walk through a directory needs its owner's `x`
  bit and answers `eacces` without it, by erx_ramfs's rule too
  (`erx_fs:search_permitted/1`).
* **Nodes and identity.** A node is an inode's nid and its `i_generation`,
  and a handle its node, the access it was opened for and whether it
  appends; only the
  volume's modules build them, from the inode itself, and every request
  that reaches a file resolves the node or handle it names through one
  lookup that reads the inode at the nid and answers `estale` when its
  file was freed: the nid is free, holds another inode's node, or holds
  an inode of another generation. An `fsync` reaches no file and resolves
  nothing. A remove of a node whose name now names another file answers
  `enoent`, as erx_ramfs's does; erx_ramfs, whose nodes are never
  reused, answers `enoent` and `ebadf` where F2FS answers `estale`. The
  generation keeps a node from naming the next file at its nid; it is
  not a secret, so it does not stop a caller in the storage domain from
  naming a file it never walked. A freed inode's nid is handed out again after
  the next commit, so without the generation a released node or handle
  presented again would reach the next file at its nid, past that file's
  permission checks; a hold is kept by node, so a stale `forget` or
  `clunk` releases nothing. A qid's path is the nid in the
  low 32 bits and `i_generation` in the high 32
  ([design-storage.md](design-storage.md#read-write-storage)), unique
  while the domain lives by the generation rule of [Inodes](#inodes), and
  the version is the low 32 bits of the file's `data_version`
  ([design-files.md](design-files.md#identity-and-version)). The volume
  draws one value from the domain's counter at its mount, before it meets
  any file, and every file it has not changed since takes that value; a
  step that changes a file's data or size, a write, a truncate or a
  setattr of the size, or a directory's entries, a make, a link, an unlink
  or a rename, the ".." of a directory that a rename moves to another
  parent among them, draws a new value for that file when the step is
  adopted, which the volume keeps by nid until the file's freeing ends,
  before the nid is handed out again. It keeps such values for at most
  `f2fs_versions_max` files (`abi/formats/f2fs.txt`): a step that would
  keep more makes the value it draws the one every file takes and keeps
  none apart, so every file's version changes, which only makes a client
  read again what it holds, and no value names two states of a file. Which files a step changed is read
  off the inodes, nodes and dentry blocks it makes dirty, as the core
  makes them, never listed beside the step. A read, a rename of the file
  itself and a setattr of its mode or times leave its version. A make
  answers the qid the change leaves, one with `O_TRUNC` the qid the
  truncate leaves.
* **Holds.** `walk` holds the node it answers for the calling grant, in
  the same step, and `forget` and a grant's end release it; an open holds
  its file. An inode that loses its last link becomes an orphan and stays
  one until its freeing ends, which starts when its last hold goes, at
  once if none holds it, so an unlinked open file stays readable and a
  power cut, before the freeing or between its steps, leaves it to
  orphan cleanup ([R 72]).
* **`statfs`** answers the ABI's F2FS type, F2FS's magic `0xF2F52010`
  ([F 9]), block size 4096, the volume's space and its free blocks, and
  the nids free in the NAT. A read-write volume's space is the space it
  offers ([The space a volume offers](#the-space-a-volume-offers)), so
  `df` shows no free blocks where a write answers `enospc`; a read-only
  volume's is the checkpoint's `user_block_count`.
* **Errors.** `enoent`, `eexist`, `enotempty`, `enotdir`, `eisdir`,
  `enametoolong` past 255 bytes, `efbig`, `emlink` at 2^32 - 1 links,
  `enospc` ([Space](#space-and-the-cleaner), the orphan bound), and for
  a truncate whose later step the room rule refuses, with the size
  already set ([Operations](#operations)),
  `erofs` on a read-only or frozen volume, `estale` for a node or handle
  whose file was freed ([Nodes and identity](#the-interface)), `eperm`
  for a device node,
  `enotsup` as above, and `eio` for a block read that failed or a
  structure that failed its checks, with a log line naming the block.
* **The durability facet.** The storage service's handler of
  `checkpoint` and `freeze`
  ([design-storage.md](design-storage.md#interfaces)) calls the volume's
  `checkpoint(Volume, #{freeze := boolean()})`, which answers `ok` once the
  checkpoint's flush is answered, and an error, with the volume ending, if
  a write or flush failed.
* **The inspector.** The volume publishes its state at the storage
  domain's inspection paths: the committed version and flags, the counts,
  free and prefree sections, `need` and the epoch's charge, the orphans,
  and the last mount's recovery: chain length, records replayed, blocks
  copied, orphans freed and the mount checkpoint's version.

## Reading the medium

**One source for the format.** The format's facts are an ABI spec,
`abi/formats/f2fs.txt`: the layouts of the superblock, the checkpoint
header, the orphan block, the NAT and SIT entries, the summary entry and
footer, the journal entries, the inode's fixed part and extra
attributes, the node footer, the dentry slot record and the xattr
header, and the limits: magic, feature bits, checkpoint flags, inline
flags, node offsets, entries per block, sentinels. The Ruby generator
derives every offset and size from the declared widths and checks the
offsets the spec writes against them, as it does for EROFS
(`abi/formats/erofs.txt`). F2FS's records are packed, so the layout
language gains a **packed wire storage**, beside its `wire_le`, `shared`
and `native` storages (`abi_model.rb` l.567), whose fields may sit at any
byte offset and are read and written only by bit-syntax matching in
Erlang. The alignment check stays as it is for every other storage, so a
layout C reads in place can never be packed. Splitting each misaligned
field into byte-aligned pieces, as the EROFS spec splits one 64-bit nid
into two words, would spread hand-made arithmetic over some forty
fields.

**The codec.** `erx_f2fs_codec` alone turns blocks into records and back.
Each decoder takes one block, checks its length, matches the generated
layout and checks every value it reads against its bounds before
anything uses it. Sequences (NAT entries, SIT entries, summary entries,
orphan numbers, dentry slots, xattr entries) are read through a cursor
over the block, never by computed offsets; a count read from the medium
(`entry_count`, the journals' counts, `name_len`, `i_namelen`,
`i_extra_isize`, `cp_pack_total_block_count`, the bitmap sizes) is checked
against the room it claims before the cursor moves. The codec follows
the rules Linux enforces on reads ([F 26], [F 32], [F 42], [F 60],
[F 66] to [F 70], [T 92]) and adds the bounds Linux leaves out: the
version bitmaps' room, `i_namelen` against its field, and an inline file's `i_size` against its
inline area whatever else the inode holds, and a dentry's name against
what a path can name: a name holding a `/` or NUL byte fails the read
of its dentry area, the block or the inline area, as a `name_len` past
255 does, and an empty one is the unused slot of [F 60]. An inline
directory's dentries are read when the directory is listed or searched,
not with its inode, so a bad entry fails the directory's reads and
never its `getattr`. A failed decode is one
module-private `throw` caught at the codec's entry, answered as
`{error, {Structure, Rule}}`.

* **The CRC** is `bnot(erlang:crc32(bnot(Seed), Data))` on 32 bits:
  F2FS's CRC-32 has neither zlib's initial nor its final inversion
  ([F 49]), and `erlang:crc32/2` is the per-byte primitive. Its seed is
  the magic `0xF2F52010` for the superblock and the checkpoint, and for
  the inode checksum the CRC of the volume's UUID from all-ones, continued
  over the footer's `ino`, `i_generation`, and the block with zeros in
  place of the checksum ([F 50]). Open question 1 of part 1, whether
  the kernel's routine is the same as f2fs-tools', is settled by the
  oracle images: the checksums erXos computes over checkpoints and
  inodes the Linux kernel wrote must match theirs.
* **Three bit orders** ([F 5]): the SIT valid maps and the version
  bitmaps are first-bit-most-significant, which is Erlang's own bitstring
  order, and the dentry bitmaps and `nat_bits` are
  first-bit-least-significant. The codec turns every bitmap into a
  bitstring in the first order when it decodes and back when it encodes,
  so the core has one bit order and each field's order is stated once, in
  its codec clause. `s_errors`, set in a host's native order, is read only
  as zero or not zero.
* **Dead checksums.** The orphan block's and the summary footer's
  `check_sum` are neither written nor checked by Linux ([F 26], [F 45],
  [F 52]); erXos writes zero and reads them as nothing.
* **`i_extra_isize`** must be a multiple of 4 between 4 and 36 ([F 41]);
  the checksum is checked when it is at least 12 ([F 50]).

**Fuzz targets** land with the readers, in `tools/fuzz/erx_f2fs.rb`,
running `test/erlang/erx_f2fs_fuzz.erl` on the host's stock OTP, one
entry per reader and one for a whole mount: the superblock, the
checkpoint pack, the NAT block and journal, the SIT block and journal,
the inode with its inline area, the direct and indirect nodes, a file's
slots and bytes read through its node tree, run as the need loop with
every address it asks for checked against the partition and its rounds
bounded by the nodes on the paths, the dentry block and inline dentries,
a directory's lookups and readdirs through the same need loop, with no
readdir answering a position that does not advance,
and a whole mount, through the walk and replay, of an image with one of
the blocks a mount of it reads mutated, under an allowance sometimes too
small for its SIT, run as the mount's need loop: every address it asks
for lies in the partition and was not given before, and the loop ends
within a bounded number of needs; and a whole commit, a read-write
mount carried through the volume state, with its node logs' summaries
rebuilt from their footers where the pack holds none, and a
checkpoint planned of it, of erXos's fresh volume and of the same
volume after a checkpoint of its own, with one block the commit reads
mutated, a node log's allocation, segment or offset among them: each
stage keeps the need loop's rules, the plan writes whole blocks at
distinct addresses inside the partition, from segment 0's first block
on, and over none the old checkpoint keeps (its pack, the current copy
of each NAT and SIT block, the main area blocks its SIT holds valid and
the walk's footprint), and the medium it leaves mounts the other pack
at the next version, with the root the commit read, or, dirty, the one
root block the plan wrote, its body the dirty root's.

Each reader's and the mount's entry
starts from blocks of the corpora's images ([Corpora](#corpora):
syzkaller's seeds, Fuchsia's image and the Linux-made corpus) and of
erXos's own, with the
checksums fixed up for most mutations so the checks behind them are
reached, and each must fail every malformed input with an error and
never crash, loop or read past its block. Each has seeded faults, as
`tools/fuzz/erx_erofs.rb` has, which the target must fail with the
failure named for them:

| Reader | Seeded fault |
| --- | --- |
| superblock | the area-boundary rule of [F 14] dropped |
| checkpoint | the bitmap's room check removed |
| NAT | the journal's count bound off by one |
| SIT | the count's comparison with the map's set bits dropped |
| inode | `i_extra_isize`'s multiple-of-4 rule dropped |
| inode | a directory's `i_current_depth` read past 63 |
| dentry | a long name's run allowed past the last slot |
| dentry | a dentry area's slot count running past its block |
| mount | the walk's footprint check and its bound removed |
| mount | a NAT entry's node allowed outside the main area |
| node tree | a slot's data address allowed outside the main area |
| volume state | the summary rebuild's entries running past its segment's last block |
| volume state | a log resuming in a segment of another type without entering it |
| checkpoint plan | the checkpoint's copy written over the superblock |
| checkpoint plan | the checkpoint's copy written blank, so the mount falls back to the old pack |
| checkpoint plan | a dirty node written over the block before its allocation, the walk's end |
| checkpoint plan | a dirty node written two blocks before its allocation, over a block the SIT holds valid |
| checkpoint plan | a SIT block written over its current copy |
| checkpoint plan | the checkpoint written over its live pack |
| checkpoint plan | a NAT block written over its current copy |
| checkpoint plan | a dirty node's NAT entry left at its old block |

## Formatting a volume

The storage domain formats a partition that the medium names fresh, on
the first boot of an installation, and the data partition whose volume
its mount reader refuses under the recovery option `erx.data=format`
([design-storage.md](design-storage.md#the-first-boot)).
`erx_f2fs_format:plan(Geometry, Options)` answers the blocks of a new
volume, every block that must hold given bytes, zeros included, in the
phases of "Order" below, each ending in a flush, and `format/2` of the callback module
writes them to the window, before any volume process runs on it. The geometry follows from
the window's length, which on the data partition the block driver has
already grown to the medium's end. Host tests run the same plan on the
host's stock OTP, so the format has one implementation and no host step
makes a volume; F2FS in fsimg would be a second, and would need the
clean room's facts too.

* **Section.** One segment per section and one section per zone, on
  every volume and every medium, as `mkfs.f2fs` makes by default
  ([T 2]); `Options` carries no
  section size and nothing about the medium sizes one
  ([The medium under the volume](#the-medium-under-the-volume)). So the
  16 sections the cleaner keeps are 32 MiB on every volume.
* **Geometry.** Blocks of 4096 bytes, segments of 512; segment 0 at the
  first absolute segment boundary of the medium at or past the
  partition's start plus 8 KiB, as F2FS places it at a zone boundary
  of the device, not of the partition ([F 16]), which `mkfs.f2fs`
  itself does not do, since it ignores the partition's offset ([T 11]); so the two
  superblocks fit before it and every segment is a 2 MiB-aligned run
  of the medium, which no aligned power-of-two unit of 2 MiB or more
  splits: on the data partition, which starts at 590 MiB
  ([abi/medium.txt](../abi/medium.txt)), segment 0 is 2 MiB in, at
  592 MiB, and on any partition it lies at most a segment and a block
  in. `Geometry`
  carries the partition's start on the medium for this, which the medium
  writer takes from [abi/medium.txt](../abi/medium.txt), the layout's one
  source. The
  checkpoint area 2 segments; the SIT and NAT copies sized as [T 12]
  gives, the SIT bitmap moving to payload blocks when it passes 3836
  bytes ([F 23]), past 3 TiB, and a partition of more than 2^23 segments,
  16 TiB, refused ([F 54]); the SSA one block per main segment and one more
  ([F 17]); each area whole segments, so the main area starts on an
  absolute segment boundary too, as `mkfs.f2fs`'s padding to a zone of
  one segment leaves it ([T 12]). The
  reserve: `rsvd_segment_count` 8 sections, and overprovisioning of the
  larger of 16 sections and 2 % of the main area
  ([Space](#space-and-the-cleaner));
  `user_block_count` is the main area less the overprovisioned segments.
  These satisfy every check of [F 55] and [T 47-48]. The smallest
  partition the format takes has 20 main sections, so that a volume holds
  at least 8 MiB, as `mkfs.f2fs`'s smallest does ([T 17]): with one-segment
  sections at a start on a 2 MiB boundary, 28 segments with the superblocks
  and the metadata, 56 MiB. The vault's 64 MiB and
  the data partition's 128 MiB at least ([abi/medium.txt](../abi/medium.txt))
  are above it.
* **Contents.** Features `EXTRA_ATTR`, `INODE_CHKSUM` and `SB_CHKSUM`;
  the root directory, nid 3, in the warm node log's first block and its
  dentry block, `.` and `..`, in the warm data log's, the two logs erXos
  writes ([Scope](#scope-features-and-forms)); each of the six logs at the
  first segment of a section of its own, the log of type T in main
  section T, so no two logs share a section; NAT block 0 with nids 1 and 2 at
  address 1, as `fsck.f2fs` requires, and nid 3 ([T 26], [T 73]); the
  SIT's first copy with the two used blocks and the six logs' types; the
  first copy of every other SIT and NAT block, zeros; the warm node log's
  next block, the walk's first, zeros ([T 25]); pack 1 an unmount
  checkpoint with `CRC_RECOVERY`, normal summaries and empty journals, and
  pack 2's header zeros, which fails its CRC. The version is an
  odd 31-bit number the caller passes, random at a first boot and
  fixed for a test; the UUID and the times likewise.
* **Order.** Phase 1 writes the partition stamp, `medium_partition_stamp`
  of [abi/medium.txt](../abi/medium.txt) repeated over 8 KiB, over
  blocks 0 and 1, so no superblock an earlier volume left on the medium
  survives it; phase 2 writes every other block above; phase 3 writes the
  superblock's second copy, in block 1, flushes, and then writes its
  first, in block 0, the format's last write and the only one that
  removes the stamp from block 0. Each phase ends in a flush, so a
  superblock reaches the medium only after everything it describes, and
  a phase starts only when the flush before it is answered. A partition
  is fresh only while its flag is set and its block 0 is the stamp whole
  ("The fresh flags" in
  [design-storage.md](design-storage.md#the-first-boot)), so what a cut
  leaves is one of these, and each either formats again, mounts the
  complete new volume, or fails its mount with `eintegrity` and a log
  line:
  * a cut in phase 1: on a fresh partition block 0 already held the
    stamp, which phase 1 writes again, so the partition is still fresh
    and the next boot formats again, or, if the cut damaged block 0, it
    is not fresh and fails its mount; under the recovery option, an
    earlier volume mounts as it was if the cut left one of its
    superblock copies whole, and otherwise nothing mounts and the option
    formats again;
  * a cut in phase 2, or in phase 3 before the first copy's write: block
    0 is the stamp, so a fresh partition formats again, and under the
    recovery option nothing mounts but the new volume behind its second
    copy once that copy is flushed, a volume no client has written;
  * a cut during the first copy's write: block 0 is no longer the stamp
    whole, so the partition is not fresh, and the mount finds the second
    copy valid and the first valid if the cut kept it whole, a torn copy
    failing its checksum ([F 13]), so the complete new volume mounts;
  * a cut after it: the new volume mounts, and a flag whose clear the cut
    stopped names nothing, its stamp gone.

  No state a cut leaves formats a volume a client has written: a format
  starts only on a fresh partition or under the recovery option over a
  volume the mount reader refused, and a client writes only after the last
  write has removed the stamp. Stale
  blocks of an earlier volume elsewhere on the medium are reached by
  nothing: the second NAT and SIT copies are unselected, both packs are
  written, and the walk ends at the zeroed warm node block.

## Replacing littlefs

The switch makes erXos's F2FS the file system of the data partition and
of the vault's partition, in littlefs's place, and deletes littlefs. 0.2
ships it, in the 0.2 form of [plan.md](plan.md#m13-erxoss-f2fs): every
`fsync` asks for a checkpoint ([fsync](#fsync)), and a mount that meets a
roll-forward chain, which only another writer leaves, refuses the volume
instead of replaying it. Records and their replay follow 0.2 and change
nothing in this section. The switch comes after gate G13 has found
erXos's F2FS at parity with littlefs over the file-semantics corpus
([Verification](#verification)).

### What littlefs does today

* **The storage domain.** `erx_storage_sup` starts `erx_storage_data` as
  its data child (`erlang/apps/erx_storage/src/erx_storage_sup.erl`
  l.59-64). That supervisor, `one_for_all` at intensity 0, starts the
  owner `erx_lfs` on the block service's data window, the grant that
  mounts the `data` tree at `/data`, and a mint for each tree the
  domain's declaration names (`erx_storage_data.erl`, its module
  documentation). Its end ends the storage domain, whose restart mounts
  afresh.
* **The NIF.** `erx_lfs` is the `erx_fs` callback module and the owner;
  a worker calls `erx_littlefs`, the NIF of
  `otp/erts/emulator/nifs/erxos/erx_littlefs_nif.c`, each operation on a
  dirty I/O scheduler, and littlefs's block callbacks reach the window
  through the owner (`erx_lfs.erl`, its module documentation). littlefs
  is built into the emulator's archive with the geometry of
  `erx_littlefs.h` (`otp/erts/emulator/Makefile.in` l.1033), and the
  import list lets that NIF alone wait inside a callback
  (`otp/erts/emulator/sys/erxos/imports.txt` l.156-159).
* **The partition's layout**, which is not littlefs's at all, lives in
  `erx_storage_data`: the trees `data`, `packages`, `home`, `bt_state`
  and `ssh_state` (`trees/0`) and where each lies (`place/1`), the rules
  that root a facet row's tree within them, `installed` within
  `packages` and the grantee's home within `home`, which a grant's
  arguments carry and `erx_lfs:subtree/3` applies, and the directories
  each mount makes (`made/0`), a home being made by
  `erx_storage_data:home/3` inside the subtree rule.
* **The format** is the host's: `Erx::DataVolume.format` builds
  `tools/host/lfs_format.c`, and every medium writer places its blocks
  (`tools/lib/erx/block_device.rb`, `boot_partition.rb`, `pi_medium.rb`,
  `release_medium.rb`, `tools/build_site.rb`).
  `tools/fuzz/lfs_image_fuzz.c` fuzzes images under the NIF's
  configuration.

erXos's F2FS already has what the switch needs of a file system: its
callback module `erx_f2fs`, each callback one call to the volume process
(`erx_f2fs_volume:start_link(Window, #{allowance, mode})`), with one
tree, `data`, at the volume's root; its grant's arguments, `{Volume, Root, Rules}`,
where `subtree/3` applies the rules a facet row's tree is looked up in (a drive's
volume carries none, so every row's tree is refused, as `erx_fs_grants`' default
does for a module without `subtree/3`, [design-drives.md](design-drives.md)); and
`erx_f2fs_format:plan/2`, which `Erx::DataVolume.f2fs` runs on the host's stock OTP
for the tests.

### The switch

The construction is one move: **the data partition's layout belongs to
the storage domain, and the file system is one callback module and one
volume process.** One module of `erx_storage`, `erx_storage_data`,
`erx_storage_sup`'s data child, owns everything the storage domain decides about
the partition: the trees and where each lies, the subtree rule, the directories a mount makes, and
the mount step of [the first boot](design-storage.md#the-first-boot)
(format a fresh window, mount, clear the flag; otherwise mount, and on
failure `eintegrity`, or the recovery option's format). It starts one
`erx_f2fs_volume` on the data window, read-write but on a trial boot,
in `erx_lfs`'s place, and then the grant and the mints as it does for
littlefs, under the
same `one_for_all` at intensity 0, each over `erx_f2fs`.

`erx_f2fs` stays a file system and learns nothing of homes or packages.
A grant's arguments are the volume, the path of the grant's root within it
and the subtree rules the storage domain hands it: a map from a facet row's
tree to a function of the grantee that answers the path the grant roots at,
or `einval`. The switch changes only the child (the volume process in
`erx_lfs`'s place), the mount step and the deletions below. After each
read-write mount the mount step makes every tree's directory that is
absent before the grant starts, as `erx_lfs` does, so the format makes
the root alone and stays the plan it is; a home is made as the layout
list above says. A read-only mount makes nothing.

Everything littlefs needed C for then disappears rather than moving: no
NIF, no worker beside the owner, no dirty scheduler, no deadline on a
callback (`DEADLINE_MS` in `erx_lfs.erl`), since the volume process asks the
window itself, no import-list entry, no host format.
The storage domain runs Erlang alone above the block device's shim. What
a client sees is the same tree with another type: `mount` shows `/data`
as `f2fs`, and `statfs` answers `p9_magic`'s `f2fs` member, so the
`littlefs` member of `abi/protocols/9p.txt` goes, since no server
answers it. The probe of `abi/formats/probe.txt` keeps the name
`littlefs`, since a drive may still carry such a volume, which it names
and refuses ([design-drives.md](design-drives.md)).

The vault's storage domain runs the same mount step on the vault's
window, as [the first boot](design-storage.md#the-first-boot) states.

### A littlefs partition

A data partition that a build before the switch left holds a littlefs
volume, and nothing in the switch reads it. littlefs writes no F2FS
magic at either superblock's place, so `erx_f2fs_mount` refuses the
partition as it refuses any that holds no volume: `eintegrity`, a log
line naming the superblock's magic as the failed check, nothing written,
and the storage domain ended, held after its row's restarts with its
death record ([design-storage.md](design-storage.md#read-write-storage)).
No code recognises littlefs on the data partition or converts its
files; an installation re-creates the partition in one of the two ways
the first boot already has:

* the medium written again, whose packer sets both fresh flags and
  stamps both partitions over the littlefs superblocks, so the next boot
  formats both partitions
  ([design-storage.md](design-storage.md#the-first-boot)); or
* one boot with `erx.data=format`, which formats the data partition
  after its warning line, for a board whose card should keep its other
  partitions, such as one that boots its builds over the network. The
  option is removed again once `/data` mounts.

The storage domain's other trees, `system` and `login_keys`, end with it
while `/data` refuses, as they do for any data partition that fails its
mount; the guide's recovery section says which of the two remedies
applies.

### What littlefs's release contract held

littlefs's release contract bound a C stopgap in a release. erXos's F2FS
is no stopgap, so its commitments are those of this document and of
[design-storage.md](design-storage.md#read-write-storage), and it holds
no release contract of its own. Each commitment littlefs's held lands
here:

| Commitment littlefs held | Under erXos's F2FS |
| --- | --- |
| **Placement**: the NIF in the storage domain's runtime alone; no system release names `erx_storage` | the volume process in the storage domain alone. The release build's check that no system release names the storage domain's applications (`tools/lib/erx/release_files.rb`, its storage line) stays, for its other reason: no system domain parses a volume or holds the block device |
| **Input**: the partition's bytes through littlefs's own checks; `lfs_image_fuzz.c` at its full budget | the codec's bounded decoders and the walk bounded by the geometry ([Security](#security)); `tools/fuzz/erx_f2fs.rb` at its full budget with every seeded fault of [Reading the medium](#reading-the-medium) |
| **Requests**: the NIF's argument decoding bounds every path, size and offset before C sees it | requests reach only Erlang, through the grant processes of `erx_fs`, whose decoding the 9P codec's and the grant's fuzz targets cover (`tools/fuzz/erx_9p.rb`, `erx_fs_grant.rb`), and sequences of operations are the workloads of [Testing on the host](#testing-on-the-host), checked against the reference model. No request reaches memory a defect could corrupt |
| **Failure**: any crash, assertion or failed block request ends the storage domain, restarted within its row's intensity; the window's end ends the owner; a directory cycle fails its request | a crash, a failed write or flush, and the window's end end the storage domain, by the same supervisors and the same row; a failed read answers `eio` for its request and the volume goes on, since a read changes nothing a later checkpoint commits ([Processes and ownership](#processes-and-ownership), [Failure handling](#failure-handling)); no cycle check is needed, since every traversal is bounded by the volume's geometry ([Security](#security)) |
| **Durability**: a file synced before a cut is present after it | every acknowledged `fsync`, each a checkpoint in the 0.2 form, mounts after a cut: the power-cut harness on the host and the power-cut tests of M6 and 1b-I |
| **Grants**: each client one tree, a home only its user's | unchanged: the trees and the rule are `erx_storage_data`'s, the same as `erx_lfs`'s |
| **Keys**: the vault's keys never in the storage domain; a memory defect in littlefs reaches the whole machine through the block device's DMA | the first unchanged. The second disappears: Erlang writes nowhere but its own heap, so a crafted partition or request reaches only the volume's own window |

So one limitation of littlefs's goes for good, a memory error steered by
a crafted partition into every domain's memory, and the others stay as
limitations of the design that the release notes state: a crafted or
corrupt partition, or a request sequence that crashes the volume
process, ends the storage domain, and with it `/data`, `system` and
`login_keys`, until its restart mounts again; a partition that fails
every mount stays unavailable and is formatted only by a fresh flag or
`erx.data=format`; and a failed write or flush ends the domain, while a
failed read fails only its request.

### What the switch deletes

* `littlefs/`, `erx_lfs`, `erx_littlefs`, the NIF and its
  header, their rules in `otp/erts/emulator/Makefile.in` and the
  `[only_erx_littlefs_nif]` entry of the import list;
* `tools/host/lfs_format.c`, its `PackTools` recipe, `Erx::DataVolume`'s
  littlefs format (its `f2fs` plan runner stays, for the host tests,
  `test/host/erx_f2fs_format_test.rb` among them), and every medium
  writer's placement of a volume: each writes the fresh sector and the
  two partitions' stamps instead
  ([design-storage.md](design-storage.md#the-first-boot));
* the tests' and harnesses' littlefs names, each moved to what replaces
  it: the session
  harness's `/data` lines (`tools/lib/erx/session_domain.rb`,
  `MOUNT_DATA_LINE` and `KERNEL_LOG_LINE`), which expect `(littlefs)`
  and `erx_lfs`'s mount line, to `(f2fs)` and the volume's; and the
  block device suite's expectation that the vault's sector 0 holds the
  host's pattern (`tools/lib/erx/block_device.rb`,
  `medium_expected_lines`), which the vault's stamp and first-boot format
  replace, dropped for the vault as it is for the data window;
* `tools/fuzz/lfs_image_fuzz.c` and `lfs_image_target.rb`, and the
  `lfs_image` entry of the gate baseline;
* the littlefs test files: the corpus backend
  `test/erlang/erx_f2fs_backend_littlefs.erl` and its tests
  `erx_f2fs_littlefs_tests.erl`, `test/host/erx_f2fs_littlefs_test.rb`,
  the NIF's host build `test/fixtures/littlefs_nif.rb`,
  `test/fixtures/erx_littlefs_tests.erl` and `test/host/erx_littlefs_test.rb`;
* littlefs's rows: its dependency row in [design.md](design.md), its
  entry in `config/provenance/import-notices.json`, its source tree in
  `tools/lib/erx/runtime.rb` and the checks' lists, and the attribution
  of littlefs's license in the emulator's archive
  (`tools/lib/erx/production_image.rb`);
* littlefs's sections of [design-stopgap.md](design-stopgap.md) and its
  `TODO.md` item, which the switch closes.

### Tests of the switch

| Case | Seeded failure, and what it shows |
| --- | --- |
| On the host, `erx_storage_data` over `erx_f2fs` on a test window: a home grant reaches only its user's home, a session of a second user opening a file of the first user's home gets `enoent`, and a grant at the volume's root through a row's tree is refused (the cases of `erx_littlefs_tests`, moved) | the home rule answering the volume's root: the first case fails |
| On the host, a partition whose blocks 0 and 1 carry littlefs's superblock name at byte 8, the probe's own test image, over a window that fails every write: the mount step answers `eintegrity` and writes nothing, with no fresh flag and no recovery option | a mount step that formats on any failed mount: its first write fails the case |
| On the host, every tree's directory exists after the first mount of a fresh volume, and a second mount makes nothing | the make step run before the mount: the first case fails |
| The driver domains suite: the volume process killed ends the storage domain, whose restart mounts `/data` with a file written earlier | `erx_storage_data` at intensity 1, restarting the volume inside the domain: the suite's incarnation line does not change |
| On the host, `erx_f2fs_volume_tests`: a window that refuses one block read answers `eio` for that request and serves the next; a window ended while the volume is idle ends the volume before an `fsync` with nothing to commit answers | the volume's window monitor removed: the `fsync` answers `ok` and the case fails |
| The block device suite's power cut, on a medium whose fresh flags are set: the first boot formats, the synced file is there after the cut with its digest, and the unsynced one is absent or a prefix | `fsync` answering `ok` before its checkpoint: the synced file is missing |
| The Raspberry Pi 4 shell suite under QEMU: root's file under `/data` is found in the card's data partition, scanned to its grown end | the same seed |
| On the host, `erx_cmd_mount_tests`: the `/data` line of `mount` shows `f2fs`; on the board, the medium boot's `dmesg \| grep` case (`tools/lib/erx/medium_boot.rb`) finds the data partition's mount line | the type's name dropped from `erx_cmd_mount:type_name/1`: the line shows no type |
| `tools/fuzz/erx_f2fs.rb` at its full `check-fuzz` budget, clean, before the release | its seeded faults, each failing it as [Reading the medium](#reading-the-medium) lists |

The first boot's own tests are
[design-storage.md](design-storage.md#verification-and-testing)'s, and
that the storage domain's memory row covers the format of the largest
card is among them.

## Failure handling

| Failure | Detection | What remains | Who cleans up | What the user sees |
| --- | --- | --- | --- | --- |
| power cut at any point | the next mount | the durable view, whole | the mount's replay and mount checkpoint | every acknowledged `fsync` and checkpoint |
| a block write or flush fails | the window's answer | the durable view; claims and dirty state die with the process | the volume ends, the storage domain with it; the domain service restarts it and the mount recovers | `eio` on pending requests; the domain's death record |
| a block read fails | the window's answer | everything | none | `eio` for the operation; a log line |
| a structure fails its checks while serving | the codec | the volume; the operation changed nothing | none; `FSCK` is set in later checkpoints | `eio` for the operation; a log line naming the block |
| the mount's checks or replay fail | `erx_f2fs_mount` | the medium as it was; nothing written | none on erXos; the partition is repaired with `fsck.f2fs`, or mounted once by Linux, elsewhere | `eintegrity`; the storage domain is started again at its paced rate, and the volume formatted only under `erx.data=format` |
| an orphan's freeing or the mount checkpoint fails a check after the reader accepted the medium | `erx_f2fs_core` and `erx_f2fs_plan`, in the volume's start | the medium as the last checkpoint between the reap steps left it | none on erXos; the partition is mounted read-only to copy its files, or repaired elsewhere | `eintegrity`; the storage domain is started again at its paced rate, and the volume is never formatted, `erx.data=format` or not, since the check ran over state erXos's own writer had changed |
| the SIT, the footprint or replay passes the mount's allowance | the mount's admission | the medium as it was; nothing written | none on erXos; the chain is replayed by Linux elsewhere, or the grant is resized | `enomem` and a log line naming the allowance; the storage domain is started again at its paced rate, and the volume never formatted, `erx.data=format` included |
| another writer's volume leaves its mount checkpoint no room, or has a main area of 16 sections or fewer | the mount's room check; the space a volume offers | the medium as it was | none | a read-only mount and a log line naming the shortfall |
| a chain longer than erXos's own writer leaves, which only Linux writes | the walk's bound | the medium as it was; nothing written | none on erXos; one mount in Linux replays the chain and writes a checkpoint | `eintegrity` and a log line saying so and naming that remedy; the storage domain is started again at its paced rate, and the volume formatted only under `erx.data=format` |
| the volume is full | the space check | everything | the cleaner, when invalid blocks can be reclaimed | `enospc` |
| the room rule holds a request back | the step's room check | everything | the cleaner and checkpoints | the request waits; `enospc` only when the space check fails or no victim gains |
| the volume process crashes | its supervisor | the durable view | as for a failed write | as for a failed write |
| a mount reaches 2^32 epochs, the qid paths' bound ([Inodes](#inodes)) | the checkpoint planner | the durable view, just committed | the volume ends after the commit, the storage domain with it, and the restart mounts afresh | as for a failed write |

## Security

A data partition is untrusted input ([design-storage.md](design-storage.md#read-write-storage)):
the codec bounds every read, every count is checked against its room,
the walk and every directory and node-tree traversal are bounded by the
volume's own geometry, never by a value only the image states, and an
iteration over a directory follows its node tree, never its `i_size`, so
a sparse directory of huge size costs only the nodes it has. A crafted
image can make the volume process fail, which ends the storage domain,
can serve wrong data from its own partition or damage it, and nothing
more: Erlang code writes nowhere but its own heap, and the volume reaches
nothing but its own window.

**Resource bounds.** What a mount and a running volume hold is bounded by
the partition, never by the image's claims, and admitted against the
storage domain's memory before it is held: the superblock's geometry
must lie within the window, so the SIT, loaded whole at about 160 bytes a
segment, holds at most one entry per 2 MiB of the window, and the
mount's allowance admits the SIT before it is read, and the footprint
and replay's dirty blocks as they grow ([Mount](#mount)); the metadata
cache is bounded by its share and headroom, trims after each step and
each written run, and keeps a step's blocks for that step alone; and every step needs a bounded number of blocks
([One process owns a volume](#one-process-owns-a-volume)). An image that
fails a check fails the mount with `eintegrity`, and one that passes the
allowance with `enomem`; neither writes anything.

No stale block reaches a client from any state erXos's writes leave
(F2-R4): a data block is read only at an address the state holds, which
holds only addresses whose writes were answered, only a commit frees a
section, so no block is reused while any durable view or queued read can
reach it, a
record's commit block cannot tear into a stale body, and `NEW_ADDR`
slots, holes and bytes past a file's size read as zeros.

The oracle guest runs Linux and f2fs-tools, GPL tools, in QEMU without a network device; `fsck.f2fs` reads an orphan
count without bounding it (open question Q7 of part 3), so it only ever
runs there, on images attached read-only, as snapshots, or behind a
device-mapper snapshot. Everything a guest prints is untrusted: the host
parses it with bounded matching and prints it only through the host
terminal's escaping function. Every corpus image is hostile, whatever
its source, and `fsck.f2fs` and Linux see one only in a guest booted for
its batch and discarded after it, never in a guest that checks an
image erXos made ([Hostile images](#hostile-images)); erXos's own
bounded readers take them on the host.

## Verification

F2FS is tested mostly on the development host. The core and the volume
process are Erlang and need nothing of erXos but a window, so they run on
the host's stock OTP over a test window backed by a file: a volume there
has any size the format admits, a sparse file holds a multi-TiB volume in
only the blocks written, and a host runs one volume per core. What the
host cannot give comes from beside it: Linux's F2FS and f2fs-tools, in
the oracle guest at the exact pinned version; and erXos's own block
path, in the QEMU suites. Every check below that has a
seeded fault applies it to a copy of the source, as the EROFS fuzz target
does ([tools/fuzz/erx_erofs.rb](../tools/fuzz/erx_erofs.rb)), and the run
must fail with the failure named for it; a seed that survives its whole
budget fails the run.

### Testing on the host

**One workload, one listing, every reader.** Every host test is made of
the same three parts:

* A **workload** is a list of operations: the `erx_fs` requests
  ([erx_fs.erl](../erlang/apps/erx_files/src/erx_fs.erl)) and three
  more, `sync` (a checkpoint), `remount` and, in the power-cut harness,
  `cut`. `erx_f2fs_workload` generates one from a seed and a profile,
  and a cell runs it at a geometry; a failure reruns from its seed. A
  profile that fills a volume reads the geometry's size; every other
  workload is the same at every geometry.
* An **interpreter** runs a workload against one of four backends: the
  reference model; erXos's F2FS over the test window; OTP's `file`
  module over a mounted directory, which reaches Linux's F2FS and `tmpfs`
  in the oracle guest; and littlefs, for the file-semantics corpus alone
  (below). Each client is a process of its own that
  reports every request and reply to the run's recorder. A client writes
  as a POSIX client does: a write the backend answers short is followed
  by a write of the rest.
* A **listing** is the canonical, sorted description of a tree, built the
  same way from every reader: the model, erXos's mount read-only or
  read-write, and Linux's mount with recovery or `ro,norecovery`. Each
  name has its kind, mode, link count, link class (the names that share
  an inode), size, symlink target or device number, and the SHA-256 of
  its bytes. Each reader decodes a device number once from its own
  encoding; erXos's decoding of Linux's 16- and 32-bit forms ([F 42]),
  which the facts records leave open (part 1, open question 7), is
  checked by the device nodes of the oracle guest's declared tree. A
  link class is compared only over the paths both listings state without
  an error, so an entry in error changes no other entry. A second depth
  adds the owner and the times, which the model does not predict, so
  only two readers of one image are compared on it; extended attributes
  are compared as bytes by erXos's codec.

A test states which of four **expectations** it checks, kept apart:
**replies** (every reply, its error included, is in the set the model
answers, and every read returns the model's bytes, through a handle held
open across an unlink or rename included; a refused operation changes
nothing); **listings** (the persistent tree at every `sync`, every
`remount` and at the end); **crash rows** (the trees a cut may leave,
below); and **verdicts** (how a reader admits an image, read-write,
read-only or refused with the rule named, and `fsck.f2fs`'s result, each
reader's verdict its own observation, never standing in for another).

An image under test comes from one of five **sources**; a new reader or
source is a row of this table:

| Source | Expectations | Readers |
| --- | --- | --- |
| a workload run on erXos | the replies; the model's listing at every `sync`, `remount` and at the end; `fsck.f2fs`'s pass rule | erXos read-only and read-write; Linux with recovery and `ro,norecovery`; `fsck.f2fs` |
| a cut of such a run | its crash row; `fsck.f2fs`'s pass rule | the same |
| a workload run on Linux | the replies; the model's listing, and Linux's own listing of the image | erXos read-only, then read-write, then Linux again |
| a corpus image | the verdicts and listings of [Corpora](#corpora) | erXos on the host; `fsck.f2fs` and Linux in a hostile-image guest ([Hostile images](#hostile-images)) |
| a mutation of any of them | erXos's verdict, never a crash ([Reading the medium](#reading-the-medium)) | erXos on the host |

**The file-semantics corpus**, over which G13 compares erXos's F2FS with
littlefs (F2-R7, [Replacing littlefs](#replacing-littlefs)), is the
interpreter's fixed workloads and its generated workloads at a fixed set
of seeds, run with the replies and listings expectations on four
backends: the reference model, erXos's F2FS over the test window,
littlefs through `erx_lfs` over the host build of its NIF
(`test/host/erx_f2fs_littlefs_test.rb`), and Linux's F2FS in the oracle
guest. littlefs's documented differences are taken out in one place, its
backend, each with a test that littlefs answers it as documented: links
and symlinks ([The interface](#the-interface)), modes and directories'
link counts, which `erx_lfs` shows as fixed values, and its commit
model, which makes a file's bytes durable and visible to other handles
at that file's own sync, so littlefs's workloads fsync after every
write. Every other difference from the model is handled in that
backend (the model is right and the backend adapts), an improvement
documented with a test, or a bug of `erx_lfs` or littlefs recorded as
such. The comparison
runs before the switch deletes littlefs, and its littlefs backend goes
with it.

**The test window** answers the window's three requests one at a time
and in order, as `erx_blk_window` does, over a map of blocks or a sparse
file, and optionally records every write and flush for the power-cut
harness, so every host test reaches the volume through one window.

**The reference model** is a pure module that knows file semantics and
nothing of F2FS; where POSIX allows more than one error it answers the
set. A directory's size is the file system's own, so the model does not
predict it, and a listing compared with the model's leaves directories'
sizes out. For durability it keeps:

* **the durable trees** D: the trees the last checkpoint erXos
  committed may hold. The volume runs checkpoints of its own as well as
  at `sync` ([What is durable when](#what-is-durable-when)), and a
  checkpoint may run between the steps of a long request
  ([Operations](#operations)), so the recorder notes every commit as it
  happens, with its version and the request under way, from the
  committed version the volume publishes ([The interface](#the-interface)).
  A commit between requests makes D the model's tree at that point, one
  tree. A commit during a request makes D the model's trees with that
  request in each state of progress the model allows it: for a write
  split into pairs, each prefix of it in file order ending on a block
  boundary, and for every other request the tree before it and the tree
  after it. The model computes these from the request alone, never from
  what erXos's mount of an image shows;
* **the current tree** T, every answered operation applied;
* **the `fsync` states**: for each `fsync` of a file since D, requested
  or answered, the file as it was then, its bytes, size, mode and each of
  its names, and whether it was answered.

**The crash rule.** A state after a cut must equal a base, with each
file that has `fsync` states since D either as the base holds it or as
one of those states, and with the latest answered one or a later one
for every file whose `fsync` was answered. The checkpoint erXos's mount
reports chooses the base: D's version means one of D's trees; the next
version, a checkpoint the cut caught after its last block (C5 and C6),
means the tree when that checkpoint started, which is T, or, when it
started between two steps of a request, one of that request's trees as
for D; any other version fails. On the next version's base no `fsync`
state applies, since an `fsync` that arrives during a checkpoint is
planned after it. The `fsync` states carry names, so
`sync; rename(a, b); fsync(b); cut` must leave `b`.

For space the model keeps a lower bound on the blocks its tree occupies;
`enospc` passes only within the profile's stated margin of the volume's
space ([The space a volume offers](#the-space-a-volume-offers)), and
earlier it fails the test. The model is checked as any oracle is: the
oracle guest runs every profile over Linux's F2FS and over
`tmpfs`, and their replies and listings must equal the model's; a
difference is a model bug, a documented Linux difference with a test, or
a Linux bug.

**Geometries, feature sets and profiles.** Geometries are chosen for what
they reach: small volumes a profile may fill (56 MiB, the smallest erXos
formats, and 128 MiB, the data partition's least), and large sparse
volumes never filled that reach the format's boundaries (64 GiB; the
smallest size whose SIT version bitmap leaves the checkpoint header's
3836 bytes for payload blocks ([F 23]) and one segment below it; the
largest size the format plan admits; and one beyond the mount's
allowance, which checks the `enomem` refusal). The format plan computes
each exact size. The bitmap boundary lies a little over 3 TiB, from one
bit per SIT block of a copy ([F 23]) and 55 entries a SIT block
([F 55]), as the facts record's erratum to [T 13] states; the plan's
computation, checked by the mount and by Linux, settles it. Every profile
has a byte budget, the same at every geometry, so a large volume costs
the host only the blocks written and the SIT the mount holds, and the
test sets the mount's allowance to admit it.

Linux-made volumes come from `mkfs.f2fs` with feature sets chosen for
the inode layouts they give ([Inodes](#inodes)): no feature, the default
([T 6]); `EXTRA_ATTR` alone and with each feature that raises
`i_extra_isize` ([T 9]); `FLEXIBLE_INLINE_XATTR` ([F 48]); the set erXos
formats with, with and without `LOST_FOUND`; `QUOTA_INO` alone; and
every R feature together. Each is made at 128 MiB and 64 GiB, the default
also at the sizes on either side of the main-area bound (44, 49 and
50 MiB).

Profiles weight the generator: general; one file, its bytes checked after
every operation (the method of `fsx`, [File-system test tool](#file-system-test-tool));
boundaries of the node tree ([Inodes](#inodes)); one dentry-hash bucket,
with names up to 255 bytes; near full, so the cleaner meets fragmented
segments and `enospc` its bound; and chains of `fsync`s between
checkpoints.

**A fixed list of cells.** A cell is a geometry, a profile and, for a
Linux-made volume, a feature set. Each runner runs every cell of its
list with the cell's fixed seeds; a budget that ends before every cell
ran reports the rest as not run, which fails the gate, never passes it.

**Concurrent clients** work on disjoint subtrees but share the volume's
space, logs, checkpoints and cleaner, so a concurrent run is checked by
what holds under any schedule: each client's replies and subtree
listings follow its own sequence, run alone in the model; each client
stays within a share of the space, so an `enospc` fails the run; and the
image's counters, `fsck.f2fs`'s pass rule and Linux's listing check what
the schedule decides. Crash states need the model's durable tree, which a
schedule makes ambiguous, so the harness's generated workloads are
sequential, and its concurrent `fsync`s are fixed workloads whose
expectations say what each order may give.

**The trace.** Every run records its seed, geometry, profile, starting
image's SHA-256, every request and reply in the order the recorder
received them, the committed version after each reply of a sequential
run and, in the harness, the recorded writes, flushes and each state's
selection of them. A sequential run is reproduced from its seed and its
starting image, the timer's checkpoints placed as `sync`s where the
trace shows them. A concurrent run's failure is rerun from its trace as
a sequential workload in the recorded reply order, and one that passes
there is reported as schedule-dependent, with its trace.

### The crash states as the oracle

Each crash state of part 2 becomes a row erXos must meet, in its own
mount and in Linux's of the same image, and the power-cut harness checks
every state it makes against the row it belongs to. "CP N" is the last
committed checkpoint; "its chain" is the records written since.

| State | Cut during or after | erXos's mount | Linux's mount of the same image | Rests on |
| --- | --- | --- | --- | --- |
| [C 1] | writes, no `fsync` or checkpoint | CP N with its chain: a write lands only in a section free at CP N's commit or past a log's next block, and no section emptied since CP N, across records too, is free again | the same | the free set |
| [C 2] | a checkpoint's node and dentry writes | as C1 | the same | the free set |
| [C 3] | a checkpoint's NAT, SIT and SSA writes | as C1: the new NAT and SIT copies unselected, and no SSA block the durable view reads written | the same | shadow copies ([R 20]); the summary rule |
| [C 4] | the new pack before its last block | CP N with its chain: the last block's version does not match | the same | [R 14] |
| [C 5] | the checkpoint's last block | absent or torn: CP N with its chain; whole: CP N+1, everything before it durable | the same | ordering 2 |
| [C 6] | after the last block, before its flush is answered | either checkpoint, each whole: no block or nid freed since CP N was reused | the same | ordering 3; the free set and the nid rule |
| [C 7] | a record before its second flush is answered | earlier records replayed; this one whole or not at all: its commit block is its pre-image, which ends the walk, or the whole block | the same: the walk ends at a `cp_ver` mismatch ([R 51], [T 57]), and no torn commit block with a matching footer exists, which the torn-record probes check | ordering 4; sector atomicity |
| [C 8] | after a record's `fsync` returned | the record replayed, then the mount checkpoint | the record replayed, then Linux's recovery checkpoint ([R 63]) | orderings 1 and 2 |
| [C 9] | as C8, for a file created in the epoch | its entry recreated from `i_name` and `i_pino` | the same | the dentry mark; its parent was in CP N |
| [C 10] | data not durable before its marked dnode | cannot arise from erXos's writes: every data block a record names was answered and flushed before its commit block | an image Linux wrote can hold it; erXos replays it as Linux does and shows the same block | orderings 1 and 2 |
| [C 11] | an in-place data update | cannot arise from erXos's writes: no data is written in place | a Linux image can show new or torn bytes in CP N's view; erXos reads them as Linux does | no in-place writes |
| [C 12] | a checkpoint covering data in flight | cannot arise from erXos's writes: no slot holds an address before its write is answered, and erXos writes no `NEW_ADDR` | in a Linux image `NEW_ADDR` reads zeros and other slots their old contents, in erXos as in Linux | ordering 1 |
| [C 13] | replay at mount | nothing written; the next mount replays the same | the same | replay is pure |
| [C 14] | the mount checkpoint | before its commit: CP N with the whole chain, recovered the same way again; after it: CP N+1 with no chain | before the commit the image mounts at CP N with its chain: the mount checkpoint wrote nothing the walk read, no data block the records name and no SSA block the old view reads, and its node blocks lie past the walk's end block | the durable view's blocks; the summary rule; the copies |
| [C 15] | orphans listed in CP N | freed at mount, before replay | the same | [R 75] |
| [C 16] | an orphan's freeing before the next checkpoint | freed again from CP N's state, whose blocks and nid stayed out of reach | the same | the free set and the nid rule |
| [C 17] | an unlink not yet checkpointed | the file back, with its records | the same | the free set and the nid rule |
| [C 18] | a superblock write | cannot arise after the format; a cut format leaves the earlier volume as it was, no valid copy, or the complete new volume | an image whose superblock Linux rewrote keeps one copy whole ([R 13]); erXos takes the first valid one | the format's order |
| [C 19] | both packs damaged | the mount refused, nothing written | refused | [R 16] |
| [C 20] | a mount with records present and roll-forward disabled | no such mount: a read-only mount replays in memory and writes nothing, so it shows the records ([Read-only mounts](#read-only-mounts)) | Linux refuses `norecovery` read-write and mounts CP N alone with `ro,norecovery` ([R 67]), which the oracle uses to check erXos's checkpoints without their chains | - |

Two cut points of erXos's own complete the rows:

| Cut during or after | erXos's mount | Linux's mount of the same image |
| --- | --- | --- |
| the cleaner's moves before a checkpoint | CP N with its chain; the victim's old copies intact, prefree until a checkpoint commits | the same |
| the format | in phase 1, the earlier volume as it was or no valid superblock; in phase 2, no valid superblock; in phase 3, no valid superblock or the complete empty volume | the same |

Walked against the construction, every row holds: C1-C9 and C13-C19 hold
in erXos's mount and in Linux's of the same image; C10-C12 cannot arise
from erXos's writes and are Linux's own results for images Linux wrote,
which the oracle guest's edited images check
([The Linux oracle guest](#the-linux-oracle-guest));
C14 is stronger than Linux's own recovery, which a cut may cost records
([R 65]); and C20 is the mount-policy difference of
[Read-only mounts](#read-only-mounts).

### The power-cut harness

The harness runs the core and the volume process over the recording test
window and, for each prefix of a workload's requests, makes the states a
cut can leave. Its model is the medium's, sector by sector: every write
answered before the last answered flush is kept, and each sector of
each later write reads old or new on its own. A state is one choice for
every such sector. The model covers every order and every part in which
the medium may complete a request, runs included: two blocks of one run
each partly written, and any subset of a block's sectors, not only a
prefix. The discard stage adds discards to the model
([Discards](#discards)).

The writes between two flushes are a phase, and a cut before the later
flush is answered keeps everything before the earlier one. For a phase
of at most ten unflushed block writes, four in the host slice, the
harness enumerates these states exhaustively:

* every subset of its block writes, each block kept or lost whole;
* every choice for every sector when the unflushed writes span at most
  16 sectors, two 4 KiB blocks, so every pair of partly written blocks
  with every subset of their sectors;
* for each unflushed block, every subset of its sectors, with every
  other unflushed write kept, and again with every other lost.

Beyond these it samples, in every phase and alone in a larger one:
states drawn from the model, every sector of every unflushed write
chosen on its own, so that every state the model holds can be drawn. Each run reports, per workload, how many states it
enumerated and how many it sampled, and two partly written blocks among
more than 16 unflushed sectors are covered by sampling alone. Each state is mounted
read-only and then read-write and checked against the crash rule: the
tree is a base with `fsync` states, so every block of every file holds
bytes some write put there or zeros (F2-R4); the counters equal a
recount; a second mount after the read-write mount's checkpoint gives
the same tree; and a cut during that mount checkpoint gives the same
tree again (C14). Every read-only mount runs over a device that fails
every write and flush, so a read-only mount that writes fails its state
(F2-R5). A cut of the format runs the format's three phases over the
volume a workload leaves, each state checked against the format's row
above. Its fixed workloads reach every row erXos's own writes
can leave (C1-C9, C13-C18): creates, writes of every size and alignment,
truncates to and from partial blocks, large truncates and unlinks of
large files with checkpoints between their steps, each file extended
after the restart by `setattr` and by a write past a gap, renames,
links, unlinks of open files, `fsync` of new and old files, concurrent
`fsync`s, overwrites of checkpointed files beside `fsync`s of others,
directory growth past several levels, a volume filled until the cleaner
runs, and mounts of Linux-made images with chains, those whose replay
copies blocks included; it also takes the generator's workloads under
the chains and general profiles at the small geometries. A state is made
from the recorded writes and a selection of them, so the record and the
selection reproduce a failing state whatever schedule made the writes.

| Property | Seeded fault the harness must catch |
| --- | --- |
| a record replays whole or not at all | marking every dnode of a record instead of the last |
| no record's dnode durable before its data | the first flush of a record dropped |
| a torn commit block never replays | the pre-image left out, so the commit block is written over the block's old contents |
| a commit block reads as its pre-image or whole, whichever sectors land | the pre-image's first sector taken from the dnode's earlier version, so it differs from the commit block there too, which only a state keeping the last sector and losing the first shows |
| a record releases nothing | freed blocks and nids returned to the pool at a record's second flush |
| a cut during the mount checkpoint loses nothing | the warm node log resumed at the chain's start |
| a cut during the mount checkpoint replays the same again | a replayed block in a segment valid at the checkpoint adopted, and its SSA block rewritten |
| a cut after a large truncate's checkpointed step, then an extension, reads zeros | the size raise without its truncate |
| no stale block after a cut | an address installed before its write is answered |
| freed blocks stay until the commit is durable | prefree sections freed at the last block's write, before its flush |
| a checkpoint between a large write's pairs commits a prefix the model allows | the pairs installed last first, so the checkpoint commits a later part of the write without an earlier one |
| a run never carries a block past the flush it must follow | a record's two phases sent as one run, the commit block with its dnodes |
| no stale chain after a crash and a mount | the mount checkpoint skipped when nothing was replayed |
| a rename made durable by an `fsync` survives a cut, over generated workloads | the record decision's rename fact ignored: the record replays the file under its old name, which no allowed state holds |

The oracle guest runs the harness itself and checks every state of the
fixed workloads, and a sample of the generated ones, in `fsck.f2fs` and
Linux's mount.

### The Linux oracle guest

One guest serves every check against Linux. It runs under QEMU under
HVF, without a network device, with a deadline and its serial log, and
is killed when it stops answering. Its root disk is Ubuntu 26.04.1
LTS's arm64 cloud image and its kernel that release's own,
7.0.0-34-generic (Linux 7.0.14 with 4 KiB pages), booted with its
initrd through QEMU's UEFI firmware; the image, kernel and initrd are
pinned by SHA-256 in `test/f2fs/deps.lock`, and no kernel is built. The
facts records read Linux v7.3.4, so a fact the design rests on that
7.0.14 does not share shows as a failing probe, and another kernel would
need a baseline of its own. Whether that kernel loads the device-mapper
targets `snapshot`, `flakey` and `log-writes` the later checks use is
unverified. Packages the checks run come on the batch disk by package
version, each pinned by SHA-256, and are unpacked in every boot:
f2fs-tools 1.16.0, and for the later checks stock OTP 29.1.2 from the
oracle's pinned archive and xfstests' `replay-log` from a pinned commit,
built in the guest, never on the host; nobody reads `replay-log`'s
source. No boot has a network: a run boots a snapshot of the pinned
disk, which QEMU discards at exit, and fetches nothing. One boot checks
many images, attached read-only or as snapshots, so Linux's writes never
reach the image under test, and holds images of one origin, so a hostile
image that ends the guest takes no verdict on erXos's images with it.

**erXos to Linux.** For each image erXos writes (a fresh format, every
workload's end state and the harness's sampled states):
`fsck.f2fs --dry-run`, answering "n" to every prompt ([T 40]), which
passes only with exit status 0 and no line beginning `[ASSERT]`, `[FIX]`,
`[Fail]` or `[FSCK] fixing` ([T 75]) and no `Reconnect` line, since
`fsck.f2fs` repairs some faults silently in check mode and exits 0
([T 41]), except a line the same boot's control, a fresh image of Linux's
own `mkfs.f2fs` of the same size, printed verbatim: `fsck.f2fs` 1.16.0
prints `[FSCK] fixing SIT types` on those too
(`~/erxos-history/notes/f2fs-oracle-2026-11-27/README.md`), so such a line
says nothing about the image, while one only erXos's image prints fails
it (a fault `fsck.f2fs` reports with a line the control prints too stays
hidden); a mount with recovery whose listing must equal erXos's replayed
tree; an `ro,norecovery` mount whose listing must equal erXos's
checkpoint tree; and `fsck.f2fs -l`, whose superblock and checkpoint
fields must equal erXos's decode ([T 79]). Each must hold on its own,
since `fsck.f2fs` and Linux accept different things ([T 89] to [T 92]).
One image more: a file erXos wrote whole, truncated to one byte and
checkpointed, which Linux extends to a block and must read as zeros past
the first byte.

**Linux to erXos.** The guest formats scratch disks with `mkfs.f2fs`
(the feature sets above, and one 44 MiB disk erXos must mount read-only),
copies in a tree the host declares (inline and block files and
directories, sparse files reaching the double indirect node, hard links,
symlinks of both forms, device nodes, FIFOs, deep hash levels, inline
xattrs beside inline data) and unmounts; erXos must read the tree back
equal. Then the guest writes, `fsync`s and is killed on every image:
erXos's replay of Linux's chain must give the tree Linux's own remount of
a copy gives. Then erXos writes to each writable image and Linux checks
it as above, so every image travels both ways. The images are cached in
the build tree, keyed by the pins and the declaration, never committed.

**Probes.** Each settles a fact the design rests on, on the pinned
kernel, and fails the suite when the fact changes:

* **torn records**: an erXos image whose chain ends at a pre-image, and
  the same with the commit block whole, mount in Linux with the record
  left out and replayed, and pass `fsck.f2fs`; a Linux image whose last
  marked inode block has one stale sector before its footer records how Linux treats a
  chain inode whose checksum fails (part 2, open question 4), and erXos's
  mount is pinned against it ([The walk](#the-walk));
* **checkpoints disabled**: an image Linux leaves with checkpointing
  disabled, killed mid-write, which erXos refuses read-write and
  read-only;
* **a directory level**: a Linux inline directory edited to
  `i_dir_level` 2, which erXos converts by a create and `fsck.f2fs` then
  passes ([T 65]);
* **a stale tail**: a Linux file with non-zero bytes past its size in its
  last block, which erXos extends and reads as zeros;
* **nodes past a size**: an erXos image cut after a checkpoint between a large truncate's
  steps, whose file Linux extends past the nodes still mapped, recording
  whether Linux reads zeros there ([Operations](#operations),
  [Risks](#risks));
* **feature dependencies**: `INODE_CHKSUM` without `EXTRA_ATTR`, which
  erXos refuses;
* **keep size**: a Linux file given blocks past its size by
  `fallocate --keep-size`, written through them past its old end,
  `fsync`ed and killed, records the size Linux's recovery gives, and
  erXos's replay is pinned against it ([Replay](#replay));
* **Linux's unflushed data** (C10 to C12): a Linux image with a chain,
  edited on the host through erXos's codec so a data block a marked dnode
  names holds other bytes (C10), a data block of CP N's view is torn
  (C11), or a checkpointed slot is `NEW_ADDR` (C12); data blocks and
  direct nodes carry no checksum, so each edit leaves the image otherwise
  as Linux wrote it, and erXos's read-only mount must list what Linux's
  lists.

### The guest's batches

A batch is one boot, and the host alone judges it. Its one input is a
read-only batch disk the host writes (`tools/lib/erx/f2fs_oracle_guest.rb`):
the guest script `test/f2fs/oracle_guest.sh` with the batch's calls
appended, f2fs-tools' package and the images, each at a MiB-aligned
offset. The kernel command line has systemd run the script from the
disk's start as its one service and power the machine off at its end.
Each image is a read-only loop device over its extent of that disk, so
nothing the guest runs writes it. Per image the guest runs `fsck.f2fs -f
--dry-run`, answering "n" to every prompt, an `ro,norecovery` mount, a
record of the mounted tree and the kernel's messages; per probe it first
formats a blank image of the asked size with Linux's own `mkfs.f2fs` on
a scratch `tmpfs`, then examines it as erXos's images are.

Its one output is its lines on the serial console, which it shares with
the kernel. Each begins `erx-f2fs: `: a step's output as base64 chunks
followed by a line of its size and SHA-256, each step's exit status, the
kernel's release and a last line `done`. The host's reader refuses the
whole batch on any line with that prefix outside the grammar, the prefix
inside a line, a line after `done`, a name the batch never asked for, a
step or status printed twice, and a step whose chunks do not decode to
the bytes its size line states, so a line the console lost or broke
never passes as a shorter output. The serial log is read up to a bound.

The verdicts are the host's. `fsck.f2fs` passes an image as [The Linux
oracle guest](#the-linux-oracle-guest) states, a failing line passing
only if the same boot's control, Linux's own fresh format of the same
size, printed it verbatim. A tree's record (path, kind, permission bits,
link count, inode, size, and a file's SHA-256 over its first 64 MiB or a
symlink's target) is read by `erx_f2fs_listing:record_reader/1` and
compared with erXos's listing by `erx_f2fs_listing:diff/2`, the
comparison every F2FS test uses ([Testing on the host](#testing-on-the-host)),
link classes included. The boot and the batch each have a deadline, the
batch's growing with the names it holds; a batch that passes one is
reported timed out, never passed.

The host-judged batch above is the current implementation of the
target batch.
In the target batch the guest runs erXos's F2FS, the harness and the generator on its OTP,
so an image is written, checked and read back without leaving it. Its
one input is a read-only EROFS disk of the compiled modules, seeds and
tree declarations; its one output is the serial log, with verdicts,
differing listing entries and failing traces. A failing batch keeps its
snapshot. Linux mounts each image through a device-mapper snapshot over
a read-only loop device, so recovery never writes the image erXos or
the comparison reads. Each case has a deadline, and one that passes it
is reported timed out, never passed.

What the root disk holds was probed
(`~/erxos-history/notes/probe-f2fs-host-2026-11-14/README.md` at history
commit `e38149b`, SHA-256
`e999749a0ec64c7226df1d525602af5639ea4ada400d843bc0d32fef194b4a4f`, with
its logs beside it): Ubuntu 26.04.1 LTS's arm64 cloud image of release
20260927 (SHA-256
`63a93bd5a8d76e33b15ceb5daa3657bd79be804748051ab178e643b0f5da22e7`),
booted under Lima's VZ driver with its own kernel, 7.0.0-34-generic,
ran `mkfs.f2fs`, a loop mount, writes and both `fsck.f2fs` modes from
f2fs-tools 1.16.0-2build1, a package in `universe`. That disk boots
under the harness's QEMU with its own kernel and initrd through QEMU's
UEFI firmware (`~/erxos-history/notes/f2fs-oracle-2026-11-27/README.md`
at history commit `29fa279`). That Homebrew has no f2fs-tools formula and
that Apple's container kernel is built without F2FS are unverified: no probe record checks them; the
tools run only in the guest because f2fs-tools is GPL and runs only as
a black box.

A batch runs erXos's images of the cells and the harness's states
through the checks of [The Linux oracle guest](#the-linux-oracle-guest);
Linux's images of every feature set, grown past their inline forms,
filled and churned until Linux's own cleaner runs, and cut after
`fsync`s with `flakey` (its exact use settled by probe) so each carries
a chain, which erXos must list as Linux lists a copy and, where every
feature is in W, write into for Linux to list equal to the model; and
the model's own check over Linux's F2FS and `tmpfs`.

**Linux's own cuts**, on demand: `log-writes` records Linux's writes and
flushes, and `replay-log`, run only inside the guest as a black box,
replays the log onto a snapshot up to a chosen entry; erXos's read-only
mount of each state must list what Linux's mount lists. A replay keeps
every write before its entry and none after, in the log's order, so it
gives the states a cut of Linux's writes in that order leaves; it never
reorders or tears a write, so it gives no C10 or C11 state, which the
guest's edited images cover. The run names no crash row it reached: its
report gives, for each state, the checkpoint erXos's mount chose and the
records it replayed, as the volume publishes them. erXos has no reader
of the log's format.

### Hostile images

Every image that neither erXos's own writes nor a guest's own Linux
made, from a declared tree or a workload, is hostile, whatever its
source: syzkaller's seeds, whose trees nobody has verified, Fuchsia's
image and its copy with two bits cleared, and any image derived from
one of them,
syzkaller's writable seeds after erXos wrote into them included. A
pinned SHA-256 says which bytes an image is, not that they are safe to
hand a kernel. So `fsck.f2fs` and Linux see a hostile image only in a
**hostile-image guest**: the guest's runner and root disk, booted for
one batch from a fresh snapshot,
given the batch's images as read-only disks, and discarded after it.
Its results are observations of those images alone, kept in the
corpus results: a kernel or `fsck.f2fs` a crafted image subverts can
falsify only its own batch's observations, and never runs in a guest
that certifies an erXos-made image. The guests that check erXos's own
images and the images their own Linux makes boot only from snapshots
no hostile image has reached.

erXos's own parsers meet hostile images on the host, as they are built
to: the codec's bounded decoders, the mount and the fuzz targets run on
the host's stock OTP, under their deadlines and the mount's allowance
([Reading the medium](#reading-the-medium)).

### Corpora

Each corpus is a source in `deps.lock`, fetched by the fetch step into
the build tree by URL and checked by SHA-256, and none is committed: the
redistributable ones are megabytes of binary images the fetch step
provides just as well. The probe record above lists every hash. A
test whose corpus the fetch step has not provided fails, naming the
source, and never passes by skipping it.

| Corpus | Pin | License | What it holds |
| --- | --- | --- | --- |
| syzkaller's F2FS seeds | `sys/linux/test/syz_mount_image_f2fs_0` to `_15` and `fscrypt_f2fs`, syzkaller commit `819ebe34df0f1cb61a2c97ced41d03285824b6c1`; each program embeds its image as base64 of zlib, the decoded image's SHA-256 pinned beside the program's | Apache-2.0, the repository's | 17 `mkfs.f2fs` images, 64 and 128 MiB, with `-e cold`, `-a 0` and `-a 1`, `-s 1` and `-s 2`, and features none, `encrypt`, `extra_attr`, or `extra_attr` with `flexible_inline_xattr`, `inode_checksum`, `inode_crtime` and `project_quota`; their trees unverified |
| Fuchsia's f2fs_reader image | `src/storage/f2fs_reader/testdata/f2fs.img.zst` at the Fuchsia commit of [Context](#what-erxos-matches), 16,947,630 bytes | BSD-2-Clause, the repository's `LICENSE`; the directory has no license of its own | a 256 MiB image made on Linux with `-O encrypt,verity` by `scripts/mk_test_img.sh` (BSD): an inline file, short and 300-byte symlinks, a hard link, a file owned by 999:999, a directory of 2001 entries and one of 2001 made and 2000 removed, a sparse file reaching the double indirect node with xattrs, and encrypted and verity subtrees |
| the Linux-made corpus | made by the oracle guest and cached in the build tree; a batch's images stay inside the guest | erXos's | the oracle guest's feature sets, sizes and declared trees, clean and with chains |

Janus, the file-system fuzzer, ships no F2FS seed image at its commit
`58d9e85df86068f9532f28f45a7e2041b32a165c` (its copies of Linux and
f2fs-tools are GPL and not opened), and no curated corpus of damaged
F2FS images was found.

**Verdicts.** Each corpus image gives three observations, kept apart:
`fsck.f2fs`'s and Linux's, in a hostile-image guest (passed, failed with
its lines, timed out, or a kernel that stopped), and erXos's, on the host
(read-write, read-only, or refused with the rule named, and its listing
when it mounts). `fsck.f2fs` and Linux disagree in both directions
([T 89] to [T 92]): `fsck.f2fs` passes an `i_extra_isize` up to 3692 that
Linux, and erXos's codec, refuse, and fails the inode checksum of an
inode whose `i_extra_isize` stops short of the field, which Linux reads.
So `fsck.f2fs`'s result decides nothing about erXos's and excuses
nothing. erXos's expectations come from its own rules and from Linux's
mount:

| Case | erXos must |
| --- | --- |
| every image | finish its mount within its deadline, without a crash, a loop or an allocation past its allowance, and write nothing when it refuses or mounts read-only |
| any image | admit it as its own rules say: read-write when every feature is in W, read-only when every one is in R, and otherwise refused naming the bits ([Scope](#scope-features-and-forms)), or refused with `eintegrity` naming a structure and a rule of the codec ([Reading the medium](#reading-the-medium)) |
| Linux mounts it and erXos refuses it | name a rule Linux does not apply: a feature or flag outside R or W, a geometry rule of Scope, or one of the bounds the codec adds to Linux's; any other refusal is a bug until explained |
| Linux refuses it and erXos mounts it | a bug until explained: a read rule of Linux's the codec lacks, which is fixed, or a documented difference with a test |
| both mount it | list what Linux lists, entry by entry; an entry may differ only where erXos answers it with an error naming a structure and a rule, on the terms of a refusal above, and then only that entry and what lies beneath it; every other difference fails, whatever `fsck.f2fs` reports |
| Linux times out or its kernel stops | the first two rows alone; the image is recorded as a Linux finding |

**The fixed corpora's expectations** follow from Scope: syzkaller's
seeds with no feature or `extra_attr` alone mount read-write and take the
profiles' workloads; those with the R features mount read-only; those
with `encrypt` are refused naming `ENCRYPT`; the `-s 2` seeds mount
as the others with their features do, cleaned in two-segment sections
([The cleaner](#the-cleaner)). Fuchsia's image is refused naming
`ENCRYPT` and `VERITY`; a copy with those bits cleared, its superblock
checksum fixed if it has one, mounts read-only, and its plain subtrees
must list as the script describes them, which a hand-written listing
in the test states. That check is in the landing
slice, and reaches, in an image Linux wrote, inline data, a large
directory with and without its removed entries, xattrs and the double
indirect node.

### File-system test tool

erXos's own file-system test tool checks file-system semantics through
system calls, running inside erXos under QEMU, through the POSIX layer,
over `/data` on F2FS and on littlefs, so its results are part of F2-R7's
parity: a failure on both belongs to the POSIX layer or `erx_fs`, one on
F2FS alone to F2FS. It does not run on the host, which has no mount of
erXos's F2FS (see [Alternatives considered](#alternatives-considered)).
`fsx` is not used: FreeBSD's copy is under the Apple Public Source
License 2.0, not BSD, and its method is the one-file profile. xfstests
and LTP are GPL and would test only Linux's F2FS.

### Power cuts under QEMU

The block device suite's power cut
([tools/lib/erx/block_device.rb](../tools/lib/erx/block_device.rb)) runs
over F2FS under QEMU: QEMU is killed at a chosen line (between records,
during a checkpoint, during the mount checkpoint), and every file whose
`fsync` returned must be whole after the next boot; the image then goes
to the oracle guest. A kill of QEMU keeps what the host's page cache
holds, so these runs check the path through the block driver and its
flush, and the harness checks the reorderings.

### Where each test runs

The deep runs have no gate of their own: the host runs, the guest's
batch and probes, and the fixed corpora's hostile-image batch are part
of `make check-oracle`, at the milestone gate, and
`make check-f2fs` runs them alone. The budgets are limits the runners
enforce, adjusted to what they measure; the host slice's time is
measured at every run and the slice is cut back when it passes its
budget.

| Test | What it catches | Where | Budget | Seeded fault |
| --- | --- | --- | --- | --- |
| the host slice: the model at the small geometries and over syzkaller's writable seeds; the harness's fixed workloads with up to four unflushed writes; erXos's verdicts of the fixed corpora and Fuchsia's listing | wrong replies, bytes, names, links and sizes; counters off a recount; an early `enospc`; a wrong verdict | `make check`, every landing | 30 s together | a write that spans a direct node's edge maps its second part one slot off; `ENCRYPT` put in R |
| the host runs: every geometry and profile, many seeds; the harness with up to ten unflushed writes and generated workloads | what the slice catches, at sizes and ages it never reaches | `make check-oracle`, in the background | 2 h | the SIT version bitmap kept in the header past its 3836 bytes; the space counting the overprovisioned segments twice; the harness's table |
| the fuzz targets, seeded from every corpus | a crash, loop or overread on a malformed block or image | `make check-fuzz` | its configured budgets | the table of [Reading the medium](#reading-the-medium) |
| the guest's batch | an erXos image Linux or `fsck.f2fs` rejects or reads otherwise; a Linux image erXos reads otherwise; a wrong model | `make check-oracle`, on a host whose QEMU runs the guest; elsewhere reported unsupported, never passed | 3 h | `i_ext` set at a file's first write and never updated, under a workload that then rewrites part of that range (Linux seeds its extent cache from `i_ext` [F 44], and `fsck.f2fs` finds the extent disagreeing [T 61]); the NAT journal's entries ignored at mount; the model allowing a rename onto a non-empty directory |
| the guest's probes | a difference from v7.3.4 in a fact the design rests on | `make check-oracle`, and on demand | 1 h | its probes, each failing when its fact changes |
| the fixed corpora in a hostile-image guest | an erXos verdict or listing the rules of [Corpora](#corpora) refuse | `make check-oracle` | 30 min | an erXos error on one entry allowed to excuse a difference on another |
| Linux's own cuts | a Linux crash state erXos reads otherwise | on demand | 1 h | the walk dropping a chain's last record |
| the file-system test tool over F2FS and littlefs | POSIX semantics broken on F2FS alone | the QEMU suite, on demand and at the milestone gate | 20 min | an unlink that leaves the inode's link count unchanged |
| power cuts under QEMU | the block path's ordering | the QEMU suite | as the suite | the block device suite's own |

### Unit and property tests

Each pure part has host tests against Linux-made values or exhaustive
inputs, each paired with the seeded fault it must catch:

| Property | Seeded fault |
| --- | --- |
| the dentry hash of names of 0 to 255 bytes, against the oracle images' hashes | the state not carried from one 16-byte chunk to the next |
| the inode checksum, against Linux-made inodes | the footer left out of the checksum |
| each encoder decodes back to the value it was given, over generated values and every value the codec's fuzz target reads, and encodes every block of the corpus images that erXos writes in that form back to Linux's bytes, but for the bytes no value holds, which it writes as zeros | the checkpoint CRC taken over the bytes before its checksum alone, which a hand-built header with its checksum short of the block end catches; a node footer's `nid` and `ino` swapped; a dentry block's reserved bytes left nonzero |
| the CRC, against Linux-made superblocks and checkpoints | zlib's inversions kept |
| the inode layout for every E and X of [F 48]'s table, and a flexible inline xattr size | the reserved word before inline data dropped |
| the record decision, over every combination of the epoch's facts | the rename fact ignored |
| a pre-image differs from its commit block only in `cp_ver` and matches under none of the three rules | the low 32 bits of `cp_ver` left unchanged |
| `set_slot` keeps one owner per block and the counters | the stale owner not cleared |
| `set_slot` clears an old block only when its summary names the slot, the pack's or the SSA's | the old block cleared without the summary's confirmation |
| every data block a walk, a lookup or a readdir takes has a summary naming the slot it came through, over the codec fuzz target's mutated files | the owner check dropped |
| replay leaves every node it touched dirty and no chain node block live | a replayed dnode adopted at its chain address |
| an `i_dir_level` 2 inline directory converts with every entry in its hash's bucket | the level kept at conversion |
| truncating to one byte and extending reads zeros | the kept block's tail left as it was |
| a `setattr` raise and a write past a gap read zeros over a stale tail and over nodes past a size | the truncate to the old size skipped for writes past a gap |
| a large file unlinked and checkpointed between its freeing steps is an orphan in that checkpoint, and a mount frees the rest | the inode dropped from the orphans when its last hold goes |
| a new inode at a reused nid gets a new qid path, the freed inode Linux-made with the generation the epoch would give | the generation taken from the epoch alone |
| a volume one checkpoint below its bound of 2^32 epochs ends after that commit | the bound removed |
| the mount refuses each refused checkpoint flag and missing dependency | `DISABLED` accepted |
| the format plan passes the mount checks from 56 MiB to 64 GiB, and every cut of it leaves the earlier volume, no valid superblock or the complete volume | the superblocks written in the second phase |
| `mkfs.f2fs`'s 44 and 49 MiB geometries mount read-only and 50 MiB read-write | the main-area bound removed |
| after every commit, the mount checkpoint's included, each valid block's summary, where the new durable view reads it, names its owner, replay's adopted blocks in segments no log enters included | SSA blocks written only for the segments a log left |
| a SIT, footprint or replay past the mount's allowance fails the mount with `enomem`, writing nothing | the footprint left out of the allowance |
| a read-only mount writes nothing, over a window that fails every write | a read-only mount that writes its mount checkpoint |
| the walk ends at an address it already read, and at its bound, computed from the charge, fails the mount naming the remedy | the footprint check dropped, so a two-block loop runs to the bound |
| a cut of a checkpoint after its nodes landed and before its last block, behind a one-node record and with 200 dirty inodes, mounts and replays the record | the bound counted from the records' node blocks alone, so the walk fails at 170 |
| a record across the boundary of a two-segment section, on a volume re-described with wider sections as below, the warm node log at the first segment's last block: the mount checkpoint resumes past the walk's end block, and every cut of it recovers the record again | the position taken from the committed segment alone, so the mount checkpoint writes over the commit block |
| a record whose data lies in a section free at the checkpoint and held by no log of it: the mount leaves that section out of its free set, and every cut of the mount checkpoint recovers the record again | the free set rebuilt from the footprint alone, so the mount checkpoint's nodes land on the record's data |
| `set_node` keeps `valid_block_count` and each inode's `i_blocks` equal to a recount through creating, moving and freeing direct, indirect and xattr nodes | an indirect node left out of its inode's `i_blocks` |
| replay of a Linux chain whose last marked block is a direct node past the end of the file gives the size Linux's mount gives | the size left as the inode block had it |
| filling and churning at every format size keeps `need` covered and the cleaner freeing segments | victims restricted to full segments |
| repeated mounts of a busy volume keep the room rule | the mount checkpoint moving every log to a free section |
| after every commit the six current segments lie in six sections, through a read-write mount and churn of syzkaller's writable seeds with two segments per section and of erXos-formatted volumes re-described with two and four segments per section, whose logs at main segments 0 to 5 then share sections as `mkfs.f2fs`'s do ([T 19]) | the shared-section test dropped from the mount checkpoint, so the hot node log appends into the section the warm node log holds |
| every plan, for partitions from 56 MiB to 8 GiB at starts to 4 GiB, writes one-segment sections with segment 0 on an absolute segment boundary of the medium | segment 0 placed from the partition's start rather than the medium's |
| filling and churning with sections of 1, 2, 4 and 8 segments, the wider ones erXos's one-segment volumes re-described with S-segment sections in the superblock, the main area trimmed to whole sections, as the mount tests re-describe them, keeps `need` covered and the cleaner freeing sections, no step moving more than 512 blocks | a step that moves the whole victim |
| every block written lands in the warm node or warm data log, and the other four logs keep their positions through every workload | a checkpoint's dirty dentry block placed in the hot data log |
| a phase's runs cover exactly its blocks, each run contiguous, at most `max_sectors` and within one phase | two blocks one block apart merged into a run |
| a workload that crosses many data segments with few dirty nodes, and an unlink of a large file, each take a checkpoint when the epoch's dirty state reaches its share | the unpublished summaries left out of the count |
| freed generations past their share end the volume after its next commit | the share check removed |

The oracle guest settles what the facts records leave open about
sections and logs, and its first check of the checkpoint writer, run
before the operations are built on it, is the two-log placement: an
erXos image with directory and indirect nodes in the warm node log
passes `fsck.f2fs`, Linux mounts and churns it, writing all six logs,
`fsck.f2fs` still passes, and erXos reads the churned tree as Linux
lists it, contents included; once records exist, Linux replays the
records erXos wrote there, since its walk starts at the warm node log
and the record names no condition on the number of logs ([R 49]). A
failure stops the checkpoint writer's package and reopens the
placement. Linux's own two-log output proves none of this: mounted with
`active_logs=2`, Linux writes every node to the hot node log and a
checkpoint at every `fsync` ([R 32], [R 40]), so it leaves no chain;
the guest checks only that erXos mounts and churns the images it
leaves. Beyond that, `mkfs.f2fs -s 2`, `-s 4` and `-s 8` images,
churned by erXos, pass `fsck.f2fs` and Linux's
mount, and Linux churns them in turn; and `mkfs.f2fs -s 2` and `-s 4`
images, fresh from `mkfs.f2fs` before Linux writes them, so that two or
four logs share a section ([T 19]), mount read-write in erXos, whose
mount checkpoint moves those logs, pass `fsck.f2fs`, churn to full, and
mount again in Linux. A seeded fault proves the record check runs: the
chain written to the hot node log, which Linux's replay then misses.

## Performance

What to measure, with `tools/erx bench fs` on QEMU under HVF against
littlefs, and on the Pi 4's SD card at M12; each suspected cost is on the
watch list ([todo-performance.md](todo-performance.md)):

* `fsync` latency: two flushes and one block written twice per record,
  against Linux's one preflush and FUA write;
* small writes without a buffer: a write of less than a block rewrites
  the whole block out of place, so a stream of short appends reads its
  last block from the medium and rewrites it each time, since the
  volume keeps no file data past a step
  ([design-storage.md](design-storage.md#the-metadata-cache)), which on an SD card may cost more than the
  cleaning it causes; whether a bounded per-file buffer of dirty blocks
  ([Alternatives considered](#alternatives-considered)) earns its
  complexity is a question the card measurement settles, with short
  application appends among its workloads;
* the volume process carries every block request and its answer, at 4 KiB
  per request on virtio and 8 KiB on an SD card, each phase's
  contiguous blocks merged into runs;
* on the Pi's card: whether two logs beat six, what each discard
  costs and whether erases stall the requests behind them, the commit
  block's rewrite over its pre-image, a backward write a card's
  controller may handle worst, on which records rest
  ([fsync](#fsync)), and the scattered NAT and
  SIT blocks each checkpoint writes in the metadata area, which journals
  or a per-file write buffer would turn into fewer writes
  ([Alternatives considered](#alternatives-considered)); the card
  profile and the comparison with Linux's F2FS on the same card in
  [todo-performance.md](todo-performance.md) settle the number of logs;
* checkpoint cost: whole NAT and SIT blocks for every changed entry, with
  no journals, a checkpoint per timer tick while anything is dirty, and a
  checkpoint whenever the epoch's charge reaches its 512 blocks;
* mount time: the whole SIT, the current node segments' footers when the
  pack has no node summaries, the walk, orphan cleanup, the mount
  checkpoint's rewrite of every replayed node, and the copies a Linux
  chain can need;
* the cleaner's overhead at high utilisation with greedy choice alone,
  with two logs on an SD card, and the overprovisioning of 16 sections;
* memory: the SIT, about 160 bytes a segment, 5 MiB for 64 GiB, the
  metadata cache's shares and the freed generations.

**The checkpoint period's cost.** A light, steady load pays for the
5 s period in checkpoints, each a fixed set of blocks and two flushes.
Counted on the host, over a fresh volume of the data partition's least
size: one 100-byte write a second to one file for a minute, each
rewriting its block out of place, with a checkpoint each period's worth
of writes, writes 76 blocks and 4 flushes at a 30 s period (60 data
blocks and two checkpoints of 8 blocks) and 156 blocks and 24 flushes at
5 s (twelve checkpoints). So the 5 s period about doubles what such a
load writes, 624 KiB a minute against 304 KiB, near 0.9 GiB a day, and
adds 20 flushes a minute. A load that writes more between ticks pays
less in proportion, since a checkpoint's cost grows with what changed,
not with time, and an idle volume writes nothing. The counting test,
`the_checkpoint_periods_cost_test_` in
`test/erlang/erx_f2fs_volume_tests.erl`, fails above these figures; what
the flushes cost on the Pi 4's card, in time and in wear, is a card
measurement ([todo-performance.md](todo-performance.md)).

The common operations' costs in the volume process, with K accesses to
an unchanged file, B the blocks of one write inside one direct node and
N the epoch's dirty nodes; window requests are the same with and without
the cache for a block's first read, and none for a block the cache holds:

| Operation | Without the cache | With it | Least |
| --- | --- | --- | --- |
| K opens, stats or reads of one inode | K inode decodes, and K decodes of a whole NAT block of 455 entries for an entry outside the journal | one inode decode; each NAT lookup one entry read at its offset | one decode |
| K lookups of one name | K decodes of each bucket's dentry blocks | one decode of each | one |
| a write of B blocks in one direct node | B decodes of the node and of its slots' summaries | one of each, none when cached | one, none warm |
| reading a node the epoch holds dirty | one encode and one decode, and two checksums of an inode | none | none |
| a checkpoint of N dirty nodes | N calls of `epoch/1`, each sorting N nodes and expanding every summary | one | one |
| a node in use while a read of many data blocks or a one-time walk passes | read again after 1,024 other blocks, with one first-in first-out order for every kind | not read while it stays in the protected segment | none |
| a short append into a file's last block | its old bytes found among the last 1,024 blocks read or written | one read of the block from the medium a write | none, with a per-file buffer the card measurement decides |

Each row has a counting test on the host, over a fake window that counts
requests, with call counts (`erlang:trace_pattern/3` with `call_count`)
on the codec's decoders, encoders and checksum and on `epoch/1`, so no
counter is built into the volume. Each test, with the seeded fault that
must fail it:

* 100 opens, stats, reads and lookups of one file of a warm volume: one
  decode of its inode, of its directory's buckets and of nothing else,
  no NAT block decoded whole, and no window request for metadata after
  the first; the reads ask the window for their data blocks each time,
  one request a run, counted apart. Seeded with a cache that keeps only
  bytes and decodes at each use.
* A write of 64 adjacent blocks inside one direct node, cold and warm:
  one walk of the node tree for the range, counted by call counts on the
  core's walk, at most one decode of the node and of each summary block
  cold, none warm. Seeded with the range's slots checked one block at a
  time, which the walk count fails even when every node is cached.
* Lookups, stats and writes of a file whose inode and direct node are
  dirty: no node encoded outside a checkpoint's plan. Seeded with the NAT
  lookup encoding a dirty node.
* Checkpoints with 1, 64 and 512 dirty nodes: one call of `epoch/1`
  each. Seeded with the dirty node's allocation reading the epoch.
* Lookups of one name interleaved with a read of 4,096 data blocks and
  with a walk of 4,096 inodes met once: the name's inode and dentry
  blocks are read once. Seeded with data kept past its step, and with a
  single least-recently-used order.
* After a checkpoint and after a cleaning pass, the nodes they wrote are
  read with no window request, every cache entry's bytes equal the fake
  window's block at its address, and every node's form equals the
  codec's decoding of those bytes. Seeded with the cleaner's moves
  written past the cache, and with a written node entering with the
  value its plan encoded from.
* A volume whose only free nid lies in the NAT's last block, and one
  with none: a create reads each NAT block once, the cache's charge
  never passes the share and one run of 32 NAT blocks, and the second
  answers `enospc`. Seeded with the scan run inside the step that needs
  the nid, whose blocks then stay until it answers.
* A sparse write that makes three nodes, on a volume whose free nids lie
  one each in NAT blocks 0, 40 and 80, and on one with only the first
  two: the first write completes after two more scans, reading each NAT
  block once and running its step at most four times; the second
  answers `enospc` once the scan reaches the NAT's end, having changed
  nothing. Seeded with the step run again as soon as the pool holds one
  nid, which the bound on its runs fails.
* A warm cache meets an alias: a NAT entry, clean and dirty, placing one
  inode's node at the address of another inode's cached node. The
  lookup is refused by the footer's comparison with the expected nid,
  inode and offset, with the hostile image's rule named. Seeded with the
  comparison skipped for a form found in the cache.

## Alternatives considered

* **A cache of clean blocks as bytes, decoded at each use**, one map of
  1,024 blocks in first-in first-out order for every kind. Simple, but
  every access decodes and checks its blocks again, a NAT lookup decodes
  455 entries for one, a stream of data evicts the inodes and
  directories in use, and file data kept by block address in the server
  is a second copy of what a client maps. Rejected for the metadata cache of
  [design-storage.md](design-storage.md#the-metadata-cache), shared with
  the FAT server.
* **Every `fsync` a checkpoint** (the research record's proposal).
  Simpler, but against the requirement that erXos writes roll-forward
  records, and a checkpoint per `fsync` writes NAT, SIT and a pack each
  time.
* **Linux's default `fsync`**, every dnode marked and one flush. Rejected:
  a reordering medium can make a dnode durable before its data
  ([R 48]), and a partly durable record replays partly; the atomic form
  with a flush before the commit block costs one more flush and removes
  both.
* **The inode checksum as the commit block's check**, records allowed
  only on volumes with `INODE_CHKSUM`. Rejected: a tear that keeps the
  new footer over a stale body fails the checksum in erXos, but how Linux
  and `fsck.f2fs` treat that block is unknown, and an end there could
  cost Linux earlier records; the pre-image makes every reader see a
  whole block, for one more block write.
* **Recovery that writes as it replays, as Linux's does after replay,**
  or that adopts the chain's node blocks and rewrites SSA blocks in place,
  as Linux's recovery checkpoint does ([R 58], [R 63]). Rejected: a cut
  then destroys what the next mount needs, the chain or the old owners'
  summaries; rewriting replayed nodes, and copying the rare data block
  whose summary the old checkpoint still needs, makes a cut during
  recovery harmless.
* **Every log moved to a free section at the mount checkpoint.**
  Rejected: the free set and the logs' appending already keep the mount
  checkpoint off the chain, and six moves per mount would strand part-written sections and
  take the free sections the cleaner and later checkpoints need.
* **Sections sized to the card's allocation unit.** Rejected: a cleaned
  section the size of the unit would free whole units, but
  `mkfs.f2fs` does not size sections from the medium ([T 2]),
  a card's report of its unit need not be the unit it uses (Bergmann),
  and every larger section costs reserve, 16 sections of 8 MiB being
  128 MiB. It would take the unit from the transport or a card profile
  through the installation into the format, with section sizes the
  format must halve to fit small partitions, for a gain no measurement
  shows.
* **Six logs, on every medium or where a medium keeps many units
  open.** Rejected for the media erXos writes F2FS on: a card or USB
  drive that keeps two units open closes and reopens them under six
  streams, the pattern Bergmann measured at 33 KB/s, and a second
  placement would be a second configuration for every test, while
  virtio serves only tests. A supported medium that keeps many units
  open, with a measurement showing that two logs cost it cleaning, would
  bring back the placement by kind of [R 30] as its policy.
* **A new inode's generation from the epoch's version alone**, without
  the freed generations. Rejected: an inode that was on the volume at
  the mount, Linux's or one erXos made 2^32 checkpoints earlier, may
  carry the generation a later epoch's version gives, so a nid reused
  for a new file could repeat a qid path the mount already served,
  which [design-storage.md](design-storage.md#read-write-storage)
  forbids, and a crafted image can choose that generation.
* **A touched map per segment**, Linux's second valid map ([R 38-39]).
  Not needed: erXos allocates whole free sections only, so the free set
  that only a commit adds to keeps the durable view out of reach, at a
  fraction of the memory.
* **Merging writes in the block service's window.** Rejected: the window
  would have to hold a request back to wait for its neighbour, and it
  does not know where a flush must fall; the volume's phase is a set
  whose runs it already knows.
* **Medium-specific formats.** Rejected: the number of logs written is the
  writer's policy, not on the medium, so a card's volume moved
  to another medium needs no conversion.
* **A mount mode without roll-forward**, as `norecovery`. Rejected: a
  read-only mount that replays in memory writes nothing either, and shows
  the acknowledged `fsync`s; one mount path serves both, a trial's
  included ([Read-only mounts](#read-only-mounts)).
* **Redistributing a converted inline directory's entries over the
  buckets its `i_dir_level` gives.** Rejected for setting the level to 0:
  entries keep their slots, so `readdir` offsets survive the conversion.
* **Grants that read the window themselves.** Rejected: a read
  issued by another process can reach the window after a write that
  reused its block; with the volume as the only client, the window's order
  is the volume's.
* **A cleaner process.** Rejected: its every action is the volume's
  state and the volume's I/O, so it would be a loop asking the volume to
  clean.
* **Journals and compact summaries in erXos's checkpoints.** They save a
  few block writes per checkpoint and add a second place every entry may
  live; left for a measurement to ask for.
* **Writing inline data and dentries.** A space saving for small files
  with no consumer, and a second form for every writer path.
* **A write buffer per file** in the volume. Left for the measurement of
  small writes; it would hold acknowledged data in memory until a
  checkpoint or `fsync`, which every flush path would then drain.
* **A volatile-cache disk model under QEMU**, a host process serving the
  disk that drops unflushed writes at a cut. The host harness explores
  the same reorderings exhaustively over the same code, and whether
  virtio's flush reaches the medium is the block driver's test.
* **A Lima VM as the guest.** Lima runs the same cloud image
  with less setup of our own (it makes the cloud-init seed and shares
  directories), but it keeps a network link up for its own agent and
  moves images through its own directory sharing. The oracle guest's
  QEMU runner already gives disks, snapshots, deadlines and no network
  device; the probe used Lima only to learn what the image holds.
* **A bridge from the host's kernel to erXos's F2FS**, a FUSE layer on
  macOS, so file-system test suites run on the host. A new mechanism whose consumer
  is the file-system test tool alone, which runs inside erXos instead; the interpreter
  reaches `erx_fs` without one, and the Mac's FUSE layer is a separate
  item of [TODO.md](../TODO.md) for the namespace mount.
* **A reader of `log-writes`' log format**, so the harness enumerates
  subsets of Linux's writes as it does its own. Only Linux's GPL source
  and documentation state the format, so it would need a facts record
  of its own; `replay-log`'s prefixes, run as a black box in the guest,
  and the oracle guest's edited images cover the rows without one.
* **Host and guest splitting the batch**, erXos writing images on the
  host and the guest checking them. Every image would cross into the
  guest as a disk, and Linux's back out as one; running erXos's F2FS
  inside the guest leaves one input disk and the serial log.

## Open decisions

1. **Two logs or three on an SD card.** A third log, cold data for the
   cleaner's moves alone, would keep data that survived cleaning apart
   from new data, the separation the F2FS paper credits for cleaning
   efficiency (section 3.2.3), at the cost of a third open unit while the
   cleaner runs. Recommendation: two, Linux's own smallest mode, until
   the card profile shows the Pi's cards keep three or more units open
   and the comparison shows two logs cleaning measurably more.

## Risks

| Risk | Likelihood | Impact | Mitigation |
| --- | --- | --- | --- |
| A fact in the records is wrong, or differs on the guest's kernel | medium | an image Linux rejects or misreads | every image both ways through the oracle; probes for each open question of the records the design rests on |
| A Linux chain shape the records do not describe | low | a replay that fails the mount | the mount fails safely; the oracle's dirty Linux images exercise replay |
| Linux, extending a file, reads the nodes a cut left mapped past its size | low | after a cut between a large truncate's steps, the file's old bytes in Linux's extension of it | the nodes-past-a-size probe settles it; if Linux reads them, a large truncate frees from the file's end and lowers the size at each step, so no checkpoint commits a slot past a size |
| A medium that tears within a sector | low | a torn commit block or superblock | the storage design's sector assumption; recorded with the block driver's residual |
| A cheap card keeps fewer than two units open, as some of Bergmann's did | medium | two logs alternate, and writes fall to tens of KB/s | the card profile of [todo-performance.md](todo-performance.md) measures the open-unit limit before G13; a card below two is a reason to revisit the file system, recorded with the measurement |
| A card's unit is larger than the 2 MiB section | medium | a cleaned section frees part of a unit, and the card copies the rest | accepted: `mkfs.f2fs`'s default makes the same one-segment sections on such cards ([T 2]); no measurement of section sizes is planned |
| SD cards that ignore flushes | medium | any ordering lost on the Pi | recorded with the block driver's residual; the Pi's half of G13 measures it |
| Two flushes and a pre-image per `fsync` too slow | medium | commit latency at G13 | the measurement decides; group commit across waiting `fsync`s and a forced-unit-access write are the fixes on the table |
| A fragmented volume whose cleaner cannot gain | low | `enospc` before the volume is full | the property tests measure it at every format size; the overprovisioning is the knob |
| The clean room is challenged | low | high | facts only through separate writers; implementers read only this document, the records and permissive sources; a legal review before any distribution, as [design-storage.md](design-storage.md#read-write-storage) requires |
| The reference model is wrong, so the host tests pass a wrong result | medium | a bug every host test agrees on | the model is checked against Linux's F2FS and `tmpfs` over every profile; the guests compare erXos with Linux without the model |
| Records and the replay of Linux's chains cost more than they give | medium | a large part of the write path and its tests: the record plan and pre-images, the walk past its first block, replay, the mount checkpoint's copies, the size rule, crash rows C7 to C9, and the torn-record and keep-size probes | they come last in the plan, after checkpoint-backed `fsync` works ([plan.md](plan.md#m13-erxoss-f2fs)); cutting them, so that every `fsync` takes a checkpoint and a mount that finds a chain fails with the walk's remedy, would save all of that and keep every requirement but the records, an accepted requirement of [design-storage.md](design-storage.md#read-write-storage) that only a change there removes |

## References

* The F2FS facts records, parts 1 to 3, and the research record
  `~/erxos-history/notes/research-f2fs.md` (history commit `e38149b`, 2026-11-14, SHA-256
  `5a2d7523ec6459ffaeaaca8712b5b2c213c1e0fe56c6181ae9f2d6050a536d21`),
  with their sources' versions and hashes.
* Fuchsia `src/storage/f2fs_reader`, commit
  `6478165d12ab3164d09b3e81551ff692427b5038`: `superblock.rs`,
  `checkpoint.rs`, `README.md`, `testdata/f2fs.img.zst`,
  `scripts/mk_test_img.sh`, and the repository's `LICENSE`.
* The host-testing probe record,
  `~/erxos-history/notes/probe-f2fs-host-2026-11-14/README.md` at history commit `e38149b`
  (2026-11-14, SHA-256
  `e999749a0ec64c7226df1d525602af5639ea4ada400d843bc0d32fef194b4a4f`),
  with the Ubuntu image, kernel and package versions, the corpora's
  hashes and the license headers read.
* syzkaller, commit `819ebe34df0f1cb61a2c97ced41d03285824b6c1`:
  `sys/linux/test/syz_mount_image_f2fs_*`, `fscrypt_f2fs`, `LICENSE`.
* FreeBSD, commit `b352368bfbe85aa73840c4b8d161bcffbc242ca3`:
  the header of `tools/regression/fsx/fsx.c`.
* Lee, Sim, Hwang, Cho, "F2FS: A New File System for Flash Storage",
  FAST '15, the model the format serves; its sections 2.4 and 3.2.3 on
  the number of logs. Read as
  `https://www.usenix.org/system/files/conference/fast15/fast15-paper-lee.pdf`
  (SHA-256 `d7c9c676720e7c4522f974c5495a89d4570c1653688438c0ada158b08c4baccb`).
* Linux v6.18's `Documentation/filesystems/f2fs.rst`, documentation
  only, from git.kernel.org (SHA-256
  `7dfc49f2166142152db2065c0466b3ddf01652192ec38f024ee3d9818173003c`):
  the `discard`, `active_logs` and `discard_unit` options (l.129-139,
  l.348-355), the on-disk layout (l.545-560) and Default Block
  Allocation (l.785-790).
* Android's `fs_mgr_format.cpp` (Apache-2.0), `format_f2fs`, which runs
  `make_f2fs` with feature flags and the block size and never `-s`:
  `https://android.googlesource.com/platform/system/core/+/refs/heads/main/fs_mgr/fs_mgr_format.cpp`,
  read on 2026-11-27 through a summarizing fetcher with no hash
  recorded, so unverified until re-read.
* Arnd Bergmann, "Optimizing Linux with cheap flash drives", LWN,
  2011-02-18, https://lwn.net/Articles/428584/, section "Pages, erase
  blocks and segments" (SHA-256 of the page read
  `ad4f19b8af5609f3a2462b668ed8a06f038907bb63e84bc37d988ac603df9923`).
* [design-storage.md](design-storage.md), [design-files.md](design-files.md),
  [design-system.md](design-system.md#shutting-down),
  [plan.md](plan.md#m13-erxoss-f2fs).
