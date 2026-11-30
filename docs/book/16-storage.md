# Chapter 16. Storage and Updates

> **Status.** **Built:** a storage domain serves `/data` from erXos's
> F2FS over the virtio block driver on QEMU and the SD card driver on the
> Raspberry Pi 4; killing the block driver in the middle of a transfer
> ends the domain, its restart mounts `/data` again, and every file
> synced before the kill is there. The first boot grows the data
> partition to the medium's end and formats it, and `erx.data=format`
> formats a data partition whose volume the mount's reading of the medium refuses. Each user's home, `/root` or
> `/home/NAME`, is served from `/data`. The medium's layout of two
> slots, the vault's partition and the data partition, the
> boot-selection record the packer writes, and the QEMU harness that
> reads it and boots the slot it names are built. The build writes slot
> A's system partition as an EROFS image with a dm-verity hash tree,
> the EROFS reader in every runtime reads only blocks that pass the
> tree, and the storage domain serves the partition's packages as the
> `system` tree. The pure FAT reader that finds root's login keys on
> the card is built.
> **Designed:** the slot writer, updates with a trial boot and a
> commit, the reset count, the vault's storage domain, drives, whose
> FAT and EROFS volumes the media domain serves at `/media`, checking
> and repairing a drive's FAT volume with `fsck_fat` over its raw sectors,
> making one with `newfs_msdos`,
> the power-cut harness of erXos's F2FS,
> the metadata cache that F2FS and the FAT server share,
> the SD driver's discard, and block drivers that reset their devices and
> restart without ending their domain.

**Background needed.** [Chapter 1](01-operating-systems.md) (block
devices, file systems, journals), [chapter 10](10-domains.md)
(domains and how one ends), [chapter 11](11-security.md) (facets and
file grants), and the outlines of chapters
[14](14-files.md) and
[15](15-devices.md) (file servers and
drivers).

A Raspberry Pi in a kiosk loses power whenever someone trips over the
cable or the building's power fails. A cut may land in the middle of
an update copying a new system onto the card. The machine must come
back every time, with every file it promised to keep and a system
that boots, from an SD card that promises little about power cuts and
whose every byte may have been changed by someone holding it.

A system can keep its file systems consistent across a crash with
journals or copy-on-write, replace system files in place, and keep
the old system as a snapshot to boot if the new one fails. If its file
systems run in the kernel, a bug in a file system's parser is a kernel
bug, and a crafted disk image is an attack on the kernel.

erXos runs storage as services in Erlang domains of their own. The
system itself is a read-only image whose every block is checked
against a hash before anything parses it; the files that change live
on a separate data partition, behind a file system in its own domain;
and an update writes a complete second copy of the system and boots
it once on trial, so the copy that runs is never written. A bug in a
file system ends a domain, never the machine.

> **Background: partitions and the SD card.** A disk is one long row
> of numbered blocks (chapter 1, section 1.6.1). A **partition** is a
> range of those blocks set aside for one use, listed in a partition
> table at the start of the disk. The oldest table, the master boot
> record, has four entries; one of them may point to an extended
> partition holding more. An SD card is flash memory behind a small
> controller. Flash cannot overwrite a page in place: it erases a
> large region, the **erase unit**, and then writes pages into it.
> Each region survives a limited number of erases. The card's
> controller hides this by keeping a table from the block numbers the
> computer uses to the pages that hold them, its flash translation
> layer. That table is the card's secret, and a power cut while the
> controller updates it can damage blocks the computer never wrote.

## 16.1 Storage as a service

A bug in the code that reads a disk ends one domain in erXos, which
restarts while the rest of the machine runs on. Every part of storage,
from the driver to the file system, runs in an Erlang domain, behind
facets like any other service ([design-storage.md,
Overview](../design-storage.md#overview)).

### 16.1.1 The medium and its partitions

The medium has the same layout on every machine, and one file,
`abi/medium.txt`, says where every partition lies. The packer, the QEMU
harness and the driver all take their numbers from it (chapter 7).
Figure 16.1 shows the layout.

```mermaid
flowchart LR
    rec[record partition<br/>FAT16, ERXOS] --> bootA[boot A<br/>FAT32]
    bootA --> bootB[boot B<br/>FAT32]
    bootB --> sysA[system A<br/>EROFS + hash tree]
    sysA --> sysB[system B<br/>EROFS + hash tree]
    sysB --> vault[vault's partition]
    vault --> data[data partition<br/>F2FS]
```

*Figure 16.1. The medium's partitions, in order. A slot is a boot
partition and a system partition; the record names which slot boots.
Only the data partition grows to fill the card.*

A **slot** is a pair of partitions: a boot partition, the FAT32 volume
the firmware reads, holding the kernel and the boot image, and a system
partition, holding the system's read-only files. There are two slots, A
and B. The **record partition**, first on the medium, is a small FAT16
volume labelled `ERXOS` that holds the boot-selection record (section
16.6) and the files a user adds before the first boot, such as root's
`authorized_keys`. The vault's partition holds the sealed key files of
the vault (chapter 11, section
[11.11.2](11-security.md#11112-the-vault)), and the data partition, the
last, holds `/data`. Every boundary falls on a 1 MiB line, the erase
unit the layout assumes. The layout is built: the packer writes it to
a card image, and the QEMU disk image has it too.

The image carries no volume on the vault's partition or the data
partition, and a data partition of 128 MiB. Instead the record
partition holds a **fresh sector**, whose flags name the partitions of
an installation that has not made its volumes yet, and the image writes
a fixed **stamp** of text over the first 8 KiB of each of the two
partitions, where F2FS looks for its superblock. The stamp is no volume,
so once a card is written nothing a reused card held there can ever
mount again. On the first boot
the driver grows the data partition to the end of whatever card it was
written to, and the storage domain formats both partitions over
whatever a reused card left there, then asks the driver to clear the
flag, and serves the partition only once the clear is on the card. A
flag counts only while the partition's first block still holds the
stamp, and a format keeps the stamp there until its very last write,
the superblock that replaces it. A power cut during the format leaves
the flag and the stamp, and the next boot starts again; a cut after it
leaves a flag over a volume, which names nothing, and that volume
mounts. Since a flag formats only a partition still holding the stamp,
and files are written only to a volume that replaced it, a flag never
wipes anyone's files, not even one set by hand. A cut that damages the fresh sector itself, or a
read of it that fails, makes it name no partition: a partition already formatted mounts, and one
still holding its stamp is refused, never mistaken for an old volume. Without a flag, a partition that does not mount
is refused, never formatted, unless the user boots with
`erx.data=format`, a recovery option that formats the data partition,
and never the vault's, whenever the mount's reader, which reads only the
medium, refuses its volume. The volume's start answers that verdict in a
shape of its own, `{refused, eintegrity}`, and only that shape formats,
so what may be erased follows from where a failure came from: a check
that fails later, while the volume frees its orphans or writes its mount
checkpoint over state erXos's own writer changed, is not formatted
whatever its errno. Nor is a mount that fails a read, that the storage
domain's memory cannot hold, that breaks a rule of erXos's own writer, or
whose partition is shorter than the volume on it, since none of these
says the volume is corrupt, and the domain's paced restart tries again.

### 16.1.2 Partition windows

A file system in erXos never holds the disk. It holds a **partition
window**: an Erlang process of the block driver that serves one
partition's sectors, numbered from zero, and nothing beyond them.
(Chapter 8's "window", the root service's view of RAM, is a different
thing.) The window checks every request against its range, refuses a
write if it is read-only, and passes what is left to the driver. A file
system that asks for a sector past its partition's end gets `erange`.

The system manifest declares which domain may hold each window, and a
build check proves the declaration safe: it refuses, for example, a
window on a slot held by anyone but the system domain. On QEMU the
development manifest declares the data partition's:

```text
window data
  holder @domain.storage
  device "/virtio_mmio@a003e00"
  role data
  partition 0
  image none
```

The block driver does not read these rows. It
is a few processes in the storage domain: a device process that talks
to the controller through the device NIF (chapter 15), a partition
process, and the windows. The partition process reads the partition
table, admits it only if it matches `abi/medium.txt`, and starts a
window for the record partition, each boot partition, the vault's
partition and the data partition. From the boot value (section
16.6.2) it adds read-only windows on the booted slot's system
partition and on the whole record partition, for root's login keys.
It hands windows only to processes of its own domain. This is built.

A window carries at most its transport's largest request, `max_sectors`
(64 sectors on virtio, 16 on the SD controller, 64 over USB), and answers
one request at a time. Every request is answered within 28 seconds of
its acceptance, which is the moment its caller makes the call, so time
spent waiting in a device process's mailbox counts. A request is
issued, and a command sent again, only while its transport's issue
allowance for it still ends inside that bound; once issued, a request
has what remains of the bound, never less than its allowance. On
virtio and USB the allowance is a policy, 18 seconds, since neither
specification bounds a device's time. On the SD controller it is the
card's limits: every block written may keep the card busy half a
second, the most the specification allows without knowing where the
card's physical blocks begin, the stop command half a second more,
and the host a second. The controller's largest request is the
largest power of two whose write is still issued behind another of
its length, so the two file systems that share a card never fail each
other's largest write. An answer does not stop the hardware: an
attempt still running keeps its sectors until it completes or a reset
retires it. This is designed.

### 16.1.3 What a failure ends

The storage domain's supervisors restart nothing. `erx_blk_sup` and
`erx_storage_sup` give every child the permanent restart type and a
restart intensity of zero (chapter 3, section
[3.3.4](03-erlang.md#334-supervisors)), so the end of any child ends
the supervisor, the application, and with it the whole storage domain.
The domain service then restarts the domain, at most five times in
600 seconds, as the manifest's row for it says; the recovery design
holds a sixth restart until the first leaves the period, rather than
leaving the domain down. It also narrows what ends the domain, and
littlefs's contract follows it: a block driver that resets its device
or restarts while littlefs has nothing outstanding and has synced every
write the driver answered is not seen by littlefs at all, while one
that may have lost an answered write still fails littlefs's next
request and ends the domain (chapter 15, section
[15.1.1](15-devices.md#1511-what-a-drivers-end-reaches); **Designed**).

Erlang's habit, the one chapter 3's supervisors teach, is to restart
only the process that failed. Here that habit would be wrong, because
of the disk's write cache. A restarted
driver resets the controller, and nothing promises that a reset keeps
what the device's cache held. A file system that carried on over the
new driver could believe a write was safe that the reset threw away.
So each window binds itself to the first device process it reaches and
answers `eio` to everything once that process is gone, even if a new
one runs. The file system breaks at its next request, the domain ends,
and the restarted domain mounts the volume afresh from what the medium
holds.

Follow that event when the block driver is killed:

1. Files are written to `/data`, some of them synced, and a transfer
   is running.
2. The block driver in the storage domain is killed while the transfer
   runs.
3. littlefs's next block request gets `eio` from the window; the
   volume is broken, and littlefs, its supervisors and the storage
   domain end.
4. Meanwhile `/data` answers `eio` in root's session, and a file
   opened before the restart must be opened again.
5. The domain service restarts the domain. The driver resets the
   device, and the domain reports ready only once littlefs has mounted
   the volume.
6. `/data` reads again: every synced file is present, each kept file
   cut at a sync.

Root's session does not fail; it sees a pause in `/data`.

## 16.2 Read-only system images

The files of the running system are never written by the system that
runs them. Each slot's system partition is a read-only file system
image, built once on the developer's machine, followed by a hash tree
that lets any reader prove each block is the one the build wrote.

> **Background: hash trees.** A cryptographic hash such as SHA-256
> turns any block of bytes into 32 bytes, and no one can find a
> second block with the same hash. To check a whole disk image block
> by block, hash every block, then hash the list of hashes in blocks,
> and so on until one hash is left, the **root hash**. This is a
> Merkle tree. To check one block, a reader needs the block, the tree
> blocks on its path up, and the root hash; if the root hash is
> trusted, so is the block. Linux's dm-verity uses such a tree to
> check a read-only partition as it is read.

### 16.2.1 EROFS and its tree

The system partition holds an EROFS image. EROFS, the Enhanced Read-Only
File System, is a Linux file system for read-only images: nothing on it
changes, so it needs no free-space map and no journal, and a reader has
little to get wrong. The tree after it is dm-verity's format, version 1,
with SHA-256 and 4 KiB blocks, so each tree block holds 128 hashes.
The image's manifest,
inside the slot's boot image, records the root hash, the tree's offset
and its salt. The firmware loads the boot image from the boot partition,
so the root hash does not pass through the partition it checks.

The packer writes the EROFS image with the fsimg tool, computes the
tree itself, and records the tree in the manifest's `system_image`
row.

### 16.2.2 Every block checked before it is parsed

The EROFS reader, `erx_erofs`, is Erlang, preloaded in every runtime
beside `prim_file`, so every domain can read an EROFS image without
loading anything first. It never reads the medium itself. Every block
comes through `erx_verity`, the hash-checking reader, and `erx_verity`
hands back a block only once it matches the tree ([design-storage.md,
Reading EROFS images](../design-storage.md#reading-erofs-images)).
Figure 16.2 traces one read.

```mermaid
sequenceDiagram
    participant R as EROFS reader
    participant V as erx_verity
    participant W as partition window
    R->>V: read(Image, Block, Count)
    V->>V: take what the process's cache holds
    V->>W: read the runs of data and tree blocks it lacks
    W-->>V: bytes
    V->>V: SHA-256 each block, up to the root hash
    alt every hash matches
        V-->>R: the blocks
    else any hash differs
        V-->>R: {error, eio}
    end
```

*Figure 16.2. An EROFS read checked against the hash tree. The reader
sees bytes only after they have matched; a changed block never reaches
its parser.*

The check runs in the calling process, in Erlang, with the runtime's
SHA-256 built-in. Each process keeps the blocks it has checked, the
tree's among them, in a cache of its own of at most 128 blocks, so a
read asks only for the blocks it lacks: on each level one run, the
data blocks first and then the tree blocks above them, up to the
first level it already holds, and a read of blocks it holds asks for
nothing. A block enters that cache only once it matched its chain up
to the root hash, and only under the image the process opened and the
block number it asked for, so whatever the server sends can fail a
read but never put in the cache a block that did not match. The image never changes
while it is open, so nothing in the cache goes stale.
The parser still checks every bound itself, and a fuzz target feeds it
images no tree vouches for.

Flip one byte of a directory block in the system partition. Its hash
no longer matches the tree, so the read answers `eio`; the reader
fails that one operation and logs the image and block, and the process
that asked carries on. Change files and rebuild the tree to match, and
every read still answers `eio`, because the root hash comes from the
boot image.

### 16.2.3 The `system` tree, and every reader checks for itself

The storage domain serves the `apps/` directory of the booted slot's
system partition as the **`system` tree**, read-only, through
`erx_storage_system` ([design-storage.md, The `system`
tree](../design-storage.md#the-system-tree)). The build places there
the packages that come with the system, such as the kiosk app on the
Raspberry Pi's card; packages a user installs lie in `/data` (section
16.3.3). A **package** is an app's
one `.app` file: a signed header, an EROFS image of the app's files and
that image's own hash tree (chapter
[23](23-apps.md#2322-three-parts-in-one-file)). A domain that runs an app
reads the package through the tree and checks every block against the
package's own tree, a second time, in its own memory. So a storage
domain can refuse to hand over a file, but it cannot change what a
reader accepts. The system domain and the app template each hold a
read-only **file grant** of the tree, a process of the storage domain
that serves the tree to that one holder (chapter 11, section
[11.7.1](11-security.md#1171-a-namespace-of-grants)); the build
derives both from the manifest. This is built.

Nothing at boot needs the tree: every domain's code lies in the boot
image (chapter 10, section
[10.8.2](10-domains.md#1082-creating-a-domain)), so a broken system
partition costs packages, never the boot.

## 16.3 littlefs in the storage domain

`/data` is served by littlefs, a small file system from the embedded
world, designed to survive random power failures. It gives
copy-on-write guarantees, keeps its RAM use bounded as the file system
grows, and spreads writes over the blocks it rewrites (dynamic wear
levelling). The storage domain runs it as a NIF (chapter 3), C code
inside the domain's runtime
([littlefs in the storage
domain](../design-stopgap.md#littlefs-in-the-storage-domain)). It is a
stopgap: erXos's F2FS (section 16.4) replaces it before the first
release, which ships no littlefs.

> **Background: how a file system survives a cut.** A file system
> changes several blocks for one operation: the file's data, its size,
> the directory that names it, the map of free space. A cut between
> those writes leaves them disagreeing. Three answers exist. A
> **journal** writes a note of the whole change first and replays it
> after a crash (chapter 1, section 1.6.4). **Copy-on-write** never
> overwrites a live block: it writes new copies and then switches one
> pointer, so a cut leaves the old version or the new. A
> **log-structured** file system writes everything as an append-only
> log and cleans old segments later, which suits flash, where writing
> in place is expensive anyway. littlefs is copy-on-write with small
> logs for metadata; F2FS is log-structured.

### 16.3.1 The owner, the worker and one block request

A NIF that waits for the disk cannot run on a normal scheduler, so
littlefs runs on a dirty I/O scheduler, one of ERTS's threads for long
C calls. But littlefs's block reads and writes must reach the window,
an Erlang process, and a process stuck in a dirty NIF cannot receive
messages. Two processes share the work, in `erx_lfs`:

* the **owner** takes every client request, one at a time, and never
  blocks;
* the **worker** alone calls littlefs, one operation at a time.

When littlefs needs a block, its C callback posts `{erx_lfs_block, Op,
Sector, Count, Req}` to the owner and waits. The owner sends the request
to the window and, on the answer, calls `erx_littlefs:complete/2`, a
short normal NIF that wakes the callback. An operation waits only for
the owner, which waits for nothing, so no cycle of waits can form.

### 16.3.2 What reaches it, and what its failure ends

Two kinds of untrusted input reach littlefs. The partition's bytes
reach it through littlefs's own bounds checks and checksums, and a
fuzz target feeds it crafted images under the NIF's own configuration. A client's paths, sizes and offsets
reach it through the NIF's argument decoding, which bounds each before
littlefs sees it. A mount that fails never formats the partition:
littlefs volumes are made on the host, and the first boot of section
16.1.1 arrives with erXos's F2FS.

Any block failure breaks the volume and, as section 16.1.3 traced,
ends the storage domain; a littlefs assertion aborts the runtime with
the same result. A partition that fails at every mount leaves the
domain down once its five restarts are spent. Durability is plain: a
file synced before a cut is there after it, and a write not yet synced
may be lost.

Running C as a NIF has a cost. A memory error in littlefs that
crashes the runtime ends the domain, but one a crafted partition could
steer reaches everything the runtime holds: every file of the volume
and the block driver itself. This is a limitation of development
builds, since no release ships littlefs: erXos's F2FS, in Erlang, replaces it at
the switch of milestone M13 and `littlefs/` and its NIF are deleted then.

The switch is small because littlefs never owned the partition's
layout, only its bytes. Which trees the partition holds, where each
lies, how a facet row roots a grant within them and how a mount is
made are the storage domain's, and they already live in one storage
module, `erx_storage_data`; the switch only has it start erXos's F2FS
volume process where littlefs's owner and worker ran. The F2FS
callback module stays a plain file system: the storage domain hands it each grant's root and its rules for homes and
packages. Everything littlefs needed C for, the NIF, the dirty
scheduler and the host formatter, goes. Failures end the domain as
littlefs's do, a crash, a failed write or flush, or the window's end,
except one: a block read that fails answers `eio` for its request alone,
since a read changes nothing a later checkpoint could commit. A card
that still carries a littlefs volume is simply a partition with no F2FS
on it: its mount
fails like any other, and the card is written again, or booted once
with `erx.data=format`
([design-f2fs.md](../design-f2fs.md#replacing-littlefs)).

### 16.3.3 Who reaches `/data`

The volume is the files service `data`, and its `packages/` directory is
a second service, `packages`, where installed apps lie (chapter
[23](23-apps.md#2351-a-package-is-a-file)). For each grantee the
storage domain starts a file grant of the tree, which admits only that
domain's requests, through the facet the manifest declares (chapter 11,
section [11.6](11-security.md#116-facets-authority-over-services)). A
`packages` file grant reaches nothing outside `packages/`. The system
domain and root's session each hold a `data` file grant over all of
`/data`, read and write.

Each user's home is a third service, `home`, over the volume's `root/`
and `home/` directories ([design-files.md, Building, binding and
mounting](../design-files.md#building-binding-and-mounting)). Its file grant is rooted at
the grantee's own home, `/root` for root and `/home/NAME` for anyone
else, and the grant makes the directory when the volume lacks it. The
build gives every user's session template a `home` facet, so a user
reaches their own home and nothing else of `/data`. All three services
are built.

The storage domain also serves `login_keys`, a read-only tree of one
file, `root`, holding the keys of the `authorized_keys` file a user
put on the record partition. It reads the card only when the file is
first asked for, with the FAT reader of section 16.5.1. At boot, while
`/root/.ssh/authorized_keys` does not exist, root's session reads
`login_keys` and writes the keys there; from then on SSH reads only
that copy, which root edits like any file ([design-ssh.md, Root's
login keys on the medium](../design-ssh.md#roots-login-keys-on-the-medium)).
This is built.

## 16.4 erXos's F2FS

The design gives the data and vault partitions F2FS, the Flash-Friendly
File System Samsung wrote for Linux (Lee and others, 2015), implemented
afresh in Erlang ([design-f2fs.md](../design-f2fs.md)). The vault's
partition is a second volume because the vault's sealed keys are kept
apart from everyone's files: in the design a storage domain of its own
serves it, the vault is its only client, and so no user's request
reaches it ([design-storage.md, Data
model](../design-storage.md#data-model)). It writes the standard
on-disk format, so other systems can mount and check what erXos
writes, and erXos can mount what they write. erXos's F2FS as a
mounted file system is designed and not built. Two pure parts are
built and tested on the host: the codec, which reads a volume's
on-disk structures, and the mount core, which picks the superblock
copy and checkpoint and decides the mount mode. The codec has a fuzz
target.

### 16.4.1 The durable view is never overwritten

F2FS commits its state in **checkpoints**: a checkpoint names the
tables that say which blocks are in use. Between two checkpoints, an
`fsync` of one file appends a **roll-forward record** to a chain that
the next mount replays. What a mount rebuilds after a cut, the last
checkpoint and its chain, the design calls the **durable view**, and
its one rule is that no write ever lands on a block the durable view
references
([design-f2fs.md, The construction](../design-f2fs.md#the-construction)).
A checkpoint runs at least every five seconds while anything is dirty,
so a change no `fsync` commits is lost to a power cut for at most about
five seconds; closing a file commits nothing, as on every UNIX system
([design-f2fs.md, What is durable when](../design-f2fs.md#what-is-durable-when)).

The allocator holds this rule by itself. It never hands out a single
block: a log takes a whole free section and appends through it, and
only a checkpoint's commit makes a section free, so a block that stops
being used stays out of reach until the next checkpoint commits, and a
mount rebuilds the free set from the durable view itself, so the rule
holds across a cut as well. Four rules
about the order of writes and flushes complete it. With these, stale
chains, torn
records and blocks freed too early cannot arise from erXos's writes, and
need no code of their own.

### 16.4.2 One process owns a volume

The volume's whole state is one Erlang value, held by one process.
Every request is one step of a pure function:

```text
step(State, Request) -> {State1, Reply, Plan}
```

A plan is a list of phases, each a set of block writes followed by a
flush, or a set of reads ([design-f2fs.md, One process owns a
volume](../design-f2fs.md#one-process-owns-a-volume)). The volume
process carries the plan out against the window. A step that needs a
block it does not hold answers `{need, Blocks}`, each an address and the
kind of block it expects there; the process reads them and runs the step
again from the start. So the core never waits, and a host test can call
any step with exactly the blocks it needs: chapter 6's pattern of a
pure decision that returns a plan.

What the process has read of the volume's metadata stays read. Its
metadata cache, which the FAT server shares ([design-storage.md, The
metadata cache](../design-storage.md#the-metadata-cache)), keeps each
metadata block under its address with the forms decoded from it: an
inode's fields, a directory block's entries, a NAT block's bytes, from
which a lookup takes one entry at its offset. A form is made once, from
the block's bytes, the first time it is needed, so a file opened a
hundred times has its inode decoded once. The cache stays right by one
construction: an entry is what the medium holds at its address, and the
volume process, the medium's only writer, passes every write it makes
through the cache, as bytes. An unlink, a truncate or the cleaner's
moves then need no rule of their own, since they change the medium only
by writes. A block enters on probation and is protected only once a later
step uses it again, so a long walk or a `find` passes through without pushing
out the directories in use. The table is private to the process, so it
ends with the mount and never meets another medium, and it holds clean
blocks only: what is dirty stays where the checkpoint's crash argument
already covers it.

File data is not kept here, so a file read again is read again from
the medium. As in the systems that unify files with virtual memory, a
data cache belongs to the file rather than to a disk address, at the
client, under the file's identity and version: the session's file
objects already keep code and shared mappings that way
([design-programs.md, File objects](../design-programs.md#file-objects)),
and a file-backed memory object with pages the kernel may drop is
planned for files larger than memory. A copy in the server would save a
disk read but not the trip between domains, and would double every
page a program maps.

### 16.4.3 Crash states as the oracle

The F2FS design lists every state a power cut can leave, row by row, and
says what a mount of the image must show for each ([design-f2fs.md, The crash states as the
oracle](../design-f2fs.md#the-crash-states-as-the-oracle)). A cut during
a checkpoint's last block, for example, must leave either the old
checkpoint with its chain or the new one, whole, and never a mixture.
The table says what correct means before any code is written.

The **power-cut harness** makes those states. It runs the core over a
test window that records every write, and after each step of a workload
makes the states a cut could leave: each sector written since the last
answered flush old or new, each on its own, so a request may land in
any part. It
enumerates every combination of up to ten whole writes, every sector
choice over two blocks, and every subset of each block's sectors,
samples beyond, and reports which states it sampled. Each state is
mounted and checked: every file holds bytes some write put there, or
zeros, and a second mount gives the same tree. A read-only mount runs
over a device that refuses every write, so one that writes is caught.
Each property has a
seeded fault the harness must catch, such as a record's first flush
dropped ([design-f2fs.md, The power-cut
harness](../design-f2fs.md#the-power-cut-harness)). The harness is
designed and not built.

### 16.4.4 Fitting the card

An SD card is flash behind a small controller that maps and erases in
large **allocation units**, often 4 MiB, keeps only a few of them open
for writing at once, and is fastest when each unit is written from start
to end. F2FS's own unit of cleaning is the **section**, a run of 2 MiB
segments, and the logs, the cleaner and the reserves all count
sections
([design-f2fs.md, Sections and logs](../design-f2fs.md#sections-and-logs)).
The format makes every section one segment, 2 MiB, on every card, as
Linux's formatter does by default, and sizes nothing to
the card, whose report of its unit need not be the unit it uses; it
starts every segment on a 2 MiB boundary of the card. A volume another
system formatted with larger sections mounts read-write all the same.
Each log fills a whole section of its own before it takes another, and
a volume whose logs `mkfs.f2fs` placed in one section has them moved
apart by its first read-write mount; and the cleaner empties whole
sections. Six streams would make a card that keeps two units open
close and reopen them, so the volume writes two logs, one for nodes and
one for data, on every medium, while every checkpoint still names the
six that Linux's format requires. The price is cleaning: data of
different lifetimes share a log, so a section the cleaner empties holds
more live blocks. Writes that lie next to each other on the medium
travel as one request. A measurement on the Pi's own card, against
Linux's F2FS on the same card, chooses the number of logs, and decides
whether a later stage tells the card of each section a checkpoint frees
with a **discard**, so the card learns of a whole free section. This is
designed and not built.

### 16.4.5 Names, links and appends

Every change to the namespace is one step of the core, so a checkpoint
commits it whole or not at all, and a power cut leaves the tree before
it or after it
([design-f2fs.md, Operations](../design-f2fs.md#operations)).
A checkpoint commits a prefix of the core's steps, a write's data blocks
with it, so a file replaced the way editors and package managers replace
one, a new file written, closed and renamed over the old name, is found
after a cut as the old file whole or the new one whole, never as the
name on missing data, on a medium that honours its flushes. The order
ext4 keeps with a rule of its own follows here from the checkpoint, at
no cost. A
**symlink** is a single inode holding its target in the inode block
itself, the inline form Linux uses for short contents. A symlink's
target never changes, so it never needs to grow into data blocks, and
making one writes one node and no data. A target too long for the inode
is refused. The volume never follows a symlink; following one is the
namespace's job, as for every tree. A **hard link** adds a name and
raises the inode's link count; removing a name lowers it, and the last
removal makes the inode an orphan, freed once no one holds it open. A
directory takes no hard link. A file opened to **append** takes each
write's offset from the file's size when the write runs, and the one
process that owns the volume runs one request at a time, so two
appenders never overwrite each other.

## 16.5 FAT, drives and the SD controller

### 16.5.1 FAT

FAT is the file system every camera and every other computer can
read, which is why the record partition is FAT16: a user writes
`authorized_keys` to the `ERXOS` volume from a laptop before the first
boot. The storage domain reads it with `erx_fat_read`, a pure core
that finds one file in the root directory by its long name. It admits the boot
sector only if it lays the volume out as `abi/medium.txt` says, reads
exactly the clusters the file's size needs, and refuses a chain that
loops or leaves the data area, so whatever the card holds, the read is
bounded. It holds no device: it reads sectors through a function it is
handed. This reader and its fuzz target are built.

The design adds the **FAT server**, `erx_fat`, which serves one FAT
volume of a drive as files ([design-storage.md, Removable media:
FAT](../design-storage.md#removable-media-fat)). It reads and writes
FAT16 and FAT32 with long names, refuses FAT12 by name, matches names without regard to case as Windows does, and
reports files as mode `0644`, since FAT has no owners. A read resumes
from where the file's last read reached along its cluster chain, so a
file read or written in order follows its chain once, while the loop
check still counts every link from the chain's first cluster. Its FAT
and directory sectors stay in the volume's metadata cache, the one F2FS
uses, so a lookup in a directory read before asks the medium for
nothing. FAT keeps no
journal, so the server writes a file's bytes to the medium as they
arrive and commits the rest of its changes, FAT entries and directory
sectors, in batches whose steps it orders with flushes, each step sent
as runs of contiguous sectors as long as one request carries, as its
reads are, each built when its turn comes and each reference written
after what it refers to, and a power cut loses at most the batch it
interrupts. Since a medium may land the sectors of one step in any
order, every FAT sector a step writes keeps the chains sound on its
own: a link into another sector waits for the next step, and a chain
is freed in rounds, the cluster where it enters another sector a round
after the one before it, so no cut leaves a cluster in use pointing at
a free one. A batch holds only what fits a fixed room, which everything
it holds passes on its way in, and a write that would need more, far
past a file's end, goes in parts whose file keeps its old size until
the last; the table of open files is counted in holds, one client's on
one file, a change keeps of its directory only the entries it
touches, and a listing is read a page at a time, so no way of writing,
opening, naming or listing makes the server hold more than its memory
bound allows, however large a directory grows. A directory removed
while a listing still reads it takes no new names, and a listing
started again sees the directory as it is then. A volume that ends
anyway, other than by the finish that closes it, may have left a
write on its way to the stick, and nothing in the media domain can
see when it lands; so may the volumes of a reading of the stick's
table that ends before it reports them. A volume's own answer to its
finish is the only proof that nothing it sent is still on its way,
and a request that waits past its deadline ends its volume rather
than failing and letting it carry on. So every end of a stick's
mounts that lacks those answers, whatever caused it, ends every mount
of the stick and drops its window, and the next walk asks the drive
for the stick afresh, which restarts its block service first: every
request still carrying the old stick's reference is refused, those
already issued complete, and only then does a new mount read, so the
old write can never land after the new mount's first read or a
repairer's write. The drive paces those asks, a few a minute, by a
history of them it keeps outside every mount.
Since the batches
keep every cluster in one file only on a volume that starts so, it
mounts a volume writable only after checking that no two names share a
cluster and that every directory's `..` names its parent. The FAT server
is designed and not built.

A volume that fails those conditions mounts read-only. One that a
pulled stick left marked dirty, and that is otherwise consistent, has
its flag cleared by a check at mount, which repairs nothing; any other
fault waits for `fsck_fat`, which repairs it, finding what FreeBSD's
checker finds ([design-fsck-fat.md](../design-fsck-fat.md)).
It is an ordinary program. The media domain serves each drive's raw
sectors as files of a second tree, `/media/raw/disk0/data` for the
medium whole and `/media/raw/disk0/s1.data` for one volume, to the
sessions a manifest grants that tree, root's among them; the tree is a
grant of its own, so a program handed a drive's files never reaches its
sectors. Opening a raw file for writing takes the volumes it covers out
of service, and they return once the last writer has closed and every
write it sent has been answered and flushed
([design-drives.md, Raw sectors](../design-drives.md#raw-sectors)).
`fsck_fat` reads `s1.data` through the FAT server's own decoders, used
as a library, decides every repair in memory as a list of small edits,
shows them all, asks once, and writes them in ordered steps, each read
back from the medium and patched when its turn comes, so no step undoes
another. A repair never frees or allocates a cluster: it cuts chains,
edits entries and names lost chains in an existing `LOST.DIR`, keeping
any it cannot name. So a stick pulled during a repair loses nothing,
and the next run finishes it. The repair is accepted only if the FAT
server's own ownership check passes on its result, so a repaired volume
mounts writable. Any other program, a `dd` or a user's own repairer, can
open the same files. This is designed and not built.

`newfs_msdos` makes a FAT16 or FAT32 volume on the same files, or in an
image, with FreeBSD's command line
([design-newfs-msdos.md](../design-newfs-msdos.md)). One pure function
turns the options and the medium's size into a layout by FreeBSD's
arithmetic, and a second gives the bytes of each sector the format
writes. A FAT16 volume is byte for byte what FreeBSD's `newfs_msdos`
writes; a FAT32 volume is what it writes with the backup boot record at
sector 6, as Microsoft's specification places it, with the record's
third sector and its copy signed. Every option that would take it
elsewhere, FAT12 among them, is refused by name.

FreeBSD's arithmetic is not always right: at some sizes it gives a FAT
too small for its volume, or FAT16 fields over a FAT32 count. Because
the bytes of every sector the media domain reads to recognize a volume
follow from the plan, the formatter runs the media domain's own table
reader, probe and mount over the plan before it opens anything, and it
writes only a volume they read as FAT of the printed type that mounts
writable. Those sizes, a volume too large for the ownership check, and
an old signature that would win the probe are then one case, a refusal
with the readers' reason; the format overwrites the sectors the probe
reads, so nothing of an earlier format is found there. The size comes
from the file as opened for writing, and the boot sector is written
last, after a flush, so it holds its old bytes until every other sector
is written. Formatting a stick's `data` file gives a stick with no partition table,
which erXos and FreeBSD read; making a table is `gpart`'s job. The FAT
server's test images come from both this formatter and fsimg, each
checking the other. This is designed and not built.

### 16.5.2 Drives

Every medium but the boot card is a **drive**: a USB stick, an SD
card in a USB reader, or a second disk a QEMU guest is given. A
stranger made it, so every byte on it is hostile, and the design
turns any such medium into files by one path
([design-drives.md, The construction](../design-drives.md#the-construction)).

The domain that drives the medium's transport, the USB domain for a
stick, serves the medium **whole**, as one window, and parses none of
it, so nothing a stranger wrote is read in a domain that holds a
device. A drive's grant lends that window to the **media
domain**, which holds no device and nothing but the drives. The grant
needs no channel of its own: the drive's row in the system manifest is
the grant, and the system domain has the drive's domain make it for the
media domain as it has any domain make a service for another, a facet
whose one request asks for the window, made again whenever either
domain restarts. The window itself never leaves its domain. The facet
answers with a stand-in it starts for each medium, which passes the
media domain's sector requests to the window under the grant's limits
and charges their work to the grant, so the media domain cannot make
the drive's domain spend more than the grant allows
([design-drives.md, How the grant reaches the media domain](../design-drives.md#how-the-grant-reaches-the-media-domain)).
There the
medium passes through a few steps. A pure reader takes its partition table
apart, an MBR, a GPT or none at all, by FreeBSD's tests, and refuses
the whole table when one entry runs past the medium, overlaps another
or covers the table's own sectors. A medium with no table, or with an
MBR that lists no partition, as an unpartitioned volume's own boot
sector sometimes is, is one volume, the medium whole. Each partition,
a **volume**, gets
one process, in which a probe that follows FreeBSD's `fstyp` names its
file system from its own bytes, so a stick formatted as exFAT or ext4
is refused by that name, and the volume is then mounted: FAT behind
the FAT server, EROFS behind the same decoder the system uses, and
erXos's F2FS behind its volume process. Sessions that hold the
`media` facet, which each board's manifest grants root's session
alone, see the
drives at `/media/disk0/s1` and so on, beside
each drive's `status`, which names every volume's format, label and
mount, and its `ctl`, to which `eject` is written before a stick is
pulled. A session puts a volume wherever it likes in its own
namespace, `mount /media/disk0/s1 /mnt`, and takes it away with
`umount /mnt`, which removes the entry and ejects nothing.

The rule that keeps the design safe is that everything a medium's
bytes reach belongs to that medium. The reader and the volume processes
are children of one supervisor per medium,
which ends when the medium's window does, and each runs under a memory
bound; only volumes that together exhaust the media domain's memory
end more than their own stick's mounts, and the domain's restart
recovers them. A crafted volume or table therefore ends at most its
own stick's mounts, which come back at a later walk, a few times a
minute at most, and an unflushed change on another volume of that
stick can be lost with them, as when the stick is pulled; a table the
reader refuses mounts nothing and stays refused until another stick
takes its place or its table is rewritten through its raw sectors; a
pulled stick ends its volumes, and an open file on it answers `eio`;
the next stick in the same drive meets nothing the last one left; and
no stick is mounted twice at once, since asking for its window again
restarts its block service first. A second virtio disk ends its medium
the same way: every request of a drive's window carries the medium's
reference, and the device process answers a request whose medium it
has ended `{device, gone}` without issuing it, so a window of an
earlier mount never reaches the next.
`eject`, and the machine's orderly shutdown, give each volume a last
request that closes it to anything later, writes what it holds and
flushes, so nothing it acknowledged is lost on a stick that flushes. A volume is written only when its
format is one erXos writes, the probe finds on it no second format the
system writes, the medium can flush and the format allows it, so a
stick formatted twice is never written as the wrong format.

An EROFS image on a stick has no hash tree the boot image vouches
for, so the media domain reads it unauthenticated. The EROFS decoder
is shared, but the block source a drive's image is read through, and
the code that mounts it, live only in the media domain's own
application, and a build check keeps every other runtime's mounts on
the hash-checked path, so the rule of section 16.2.2 holds for the
system's own images unchanged. Compressed EROFS images are refused by
name. No drive serves littlefs: the probe names a littlefs stick and
refuses it, so no C parses a stranger's medium
([design-stopgap.md, littlefs on a
drive](../design-stopgap.md#littlefs-on-a-drive)). Drives are designed
and not built; the USB stick's transport and its medium's lifetime
are built, and so is the virtio device process's medium reference.

### 16.5.3 The SD host controller

On the Raspberry Pi 4, the card sits behind an SD host controller with
the standard register set, and `erx_blk_sd` drives it in Erlang
([design-storage.md, The SD host
controller](../design-storage.md#the-sd-host-controller)). It moves data
by programmed I/O through the controller's data port, at default speed
and 3.3 V. `erx_blk_write` builds every read, write and status command,
and one table lists the identification commands, so one table and one
module decide what reaches the card. The driver and its fuzz target
are built; on a 4 GB board `/data`
survives a power cycle. Moving data by DMA through the controller's
descriptor tables is designed and not built, and so is the discard
that tells the card a range is free: an erase of at most one
allocation unit, which the driver builds, like every write, after the
trial check. The card's own write cache stays off until the measurement
on the Pi's card shows it pays.

## 16.6 Updates through two slots

An update that overwrites the running system can be cut halfway and
leave nothing that boots, so erXos never writes the slot it runs
from. It writes the other slot, the **spare**, boots it once as a **trial**,
and makes it the committed slot only if the trial is healthy. The
record that chooses the slot is built; the rest of the update path is
designed and not built.

### 16.6.1 The boot-selection record

The whole state of an update is one 512-byte sector: the
**boot-selection record**, the file `autoboot.txt` of the record
partition. The Raspberry Pi's firmware reads it to choose a slot, and
every platform uses the same bytes. While slot A is committed it reads:

```text
[all]
tryboot_a_b=1
boot_partition=2
[tryboot]
boot_partition=3
```

Partition 2 is boot A and partition 3 boot B. When the system asks for a
trial, it sets the firmware's one-shot `tryboot` flag and resets; the
firmware boots partition 3 under the `[tryboot]` section, and clears the
flag, so the boot after that returns to partition 2 unless something
rewrote the record. While B is committed the two numbers swap.

The record has exactly two encodings of the same length, so a commit
rewrites one sector and never the file's directory entry
([design-platforms.md, Slots and the boot-selection
record](../design-platforms.md#slots-and-the-boot-selection-record)). A
sector that is neither allows no write; the record sits alone in its
erase unit. The packer writes it, committing slot A, and the QEMU
harness plays the firmware: it reads the record, parses the slot it
names, and boots it; its parser of the record has a fuzz target.
These are built.

Write C for the committed slot, the one the record names, and S for
the spare. The boot value, introduced in section 16.6.2, is
`normal(X)` or `trial(X)` for the slot X the firmware booted. Figure
16.3 shows the states the record and the boot together allow.

```mermaid
stateDiagram-v2
    [*] --> normalC
    normalC: normal(C), spare written
    trialS: trial(S), one boot
    committed: normal(S)
    normalC --> trialS: spare checks whole, trial requested
    trialS --> committed: healthy, record rewritten to S
    trialS --> normalC: fault, hang, cut or not healthy
    committed --> [*]
```

*Figure 16.3. The boot-selection record as a state machine. Every
failure from the trial state leads back to the committed slot, because
only a healthy trial rewrites the record.*

### 16.6.2 The slot writer decides from facts it reads

In the design, one small domain, the **slot writer**, holds the only
writable windows on the slots and the record
([design-storage.md, System updates](../design-storage.md#system-updates)).
Before every write it reads two facts for itself: the record, from the
medium, and the **boot value**, which slot the firmware booted and
whether as a trial. One pure function over the two decides what it
allows:

| Boot value and record | The slot writer allows | The update service |
| --- | --- | --- |
| `normal(C)`, record names C | writes to the spare's two partitions | writes the system image, the boot image, then the spare's manifest last; checks the spare whole; asks for a trial |
| `trial(S)`, record names C | one commit, rewriting the record to name S | once the trial is healthy, asks for the commit, then a reset |
| anything else | nothing | nothing |

No row lets a normal boot rewrite the record or any boot write its
own slot. A firmware that falls back to the spare and boots it
normally while the record names C matches no row, and nothing is
written.

Nothing records an update's progress. Whether the spare is complete is
checked, at each boot and after each write, against the update
manifest the update writes last. A spare cut short in either partition
has no manifest that matches it, so it is never tried, and the next
install writes it again. The facts on the medium are the only state.

An update reaches the update service, in the system domain, from the
developer's host over the host link or from the network, through the
service's install facet; the service reports what it is doing and
whether the spare passes its check ([design-storage.md, System
updates](../design-storage.md#system-updates)). The design does not
say more about where an update is published or what command a user
types to start one.

The slot writer, the update service and the commit are designed and not
built. The boot value is built: the domain library passes it to the
storage domain when it starts the domain, and the block driver uses it
to start a window on the booted slot's system partition alone.

### 16.6.3 A trial writes nothing but the record

A failed trial must leave nothing to undo. So, in the design, on a trial
boot the block driver's one write path, `erx_blk_write`, refuses every
write except to the record and the reset count, and every file system
mounts read-only. `erx_blk_write` is the only module that builds a
write request for the device: a build check refuses any other module
that posts one, and this is built. With one write path, the rule holds whatever the storage
services and the system domain do. The trial rule itself is designed
and not built: `erx_blk_write` does not apply it.

### 16.6.4 Hangs, faults and the reset count

A trial must end in a boot of the committed slot whatever goes wrong.
Every end of the machine nobody ordered, a fault of the
system domain, a missed watchdog pet or a failed boot, is a reset
([design-fiasco.md, The end path](../design-fiasco.md#the-end-path)).
After a trial the firmware's flag is spent, so that reset boots the
committed slot. The root service's watchdog thread resets the machine
when the system domain's runtime stops petting it, and on the
Raspberry Pi 4 it also arms the hardware watchdog with a 4 s timeout,
so a hang of the kernel or of the root service resets the board
([design-fiasco.md, The watchdog](../design-fiasco.md#the-watchdog)).
Both watchdogs are built. A hang before that thread starts, in the
firmware's own stage or in the kernel's boot, is not covered and needs a
power cycle. The call that asks the firmware for a trial boot is
designed and not built: the kernel interface refuses it, so no trial
is ever asked for.

The design adds a **reset count** in a sector of its own beside the
record: the number of boots in a row that ended unordered. It rises
early in every boot and is cleared at an ordered end or a successful
login. A count past three makes the system boot its rescue
configuration, the console and a login with no network and no user
domain. The reset count is designed and not built.

## 16.7 What fails, and what it reaches

| Failure | What ends | What the user sees |
| --- | --- | --- |
| A bug or assertion in littlefs | the storage domain, then restarted | `/data` answers `eio` for a moment; open files must be reopened |
| A block driver crash | the storage domain, then restarted | the same; files synced before it are kept |
| A crafted data partition | the storage domain, at every restart | `/data` stays unavailable; the partition is never formatted, since it is not fresh |
| A changed block of a system partition | the one read | `eio` on that file; the machine boots, since nothing at boot reads the partition |
| A crafted stick | that stick's mounts, in the design | `eio` on that stick until the next walk mounts it afresh, at most a few times a minute; every other drive goes on |
| A stick pulled out | its volumes, in the design | open files on it answer `eio`; the next stick mounts afresh |

In the design, a trial that faults or hangs ends only the trial boot,
and the committed system boots again.

None of this covers the card itself. Every rule here assumes a medium
that writes a sector whole and honours a flush, and an SD card
promises neither.

## 16.8 Design choices

**Erlang for file systems and the driver.** A file system in Erlang
cannot write outside its own heap, and its crash is a process exit that
a supervisor sees. The per-byte work, SHA-256 and checksums, stays in C
built-ins. The cost is speed. littlefs, in C, is the exception, and its
memory errors are the limitation section 16.3.2 states.

**Restart the domain, not the driver.** Restarting the driver alone
would let a file system trust writes a device reset discarded. Ending
the domain cannot misreport durability, and the domain service
already does it.

**Join requests where the writer knows its run.** Linux merges
requests in a queue that many submitters share; the BSDs, macOS and
QNX join them in the file system and its cache, where the run is
known. A window has one client with one request at a time, and two
windows on a medium never touch, so a merging queue would find
nothing to merge. The writer's phase is where adjacent writes meet,
and joining there needs no barrier rule for flushes.

**Checks where the data is used.** Trusting the storage domain to
check hashes for everyone would save a second hash of each package
block; checking in every reader makes a storage domain that can
withhold a file but never forge one.

**Two slots, not an update in place.** An update in place replaces
files in a running system; a cut halfway leaves a mixture. Two slots double
the space the system takes on the card, in return for a running slot
that is never written and a fallback that needs no repair.

**A drive's bytes end with its medium.** One domain per drive, or per
stick, would wall each medium off at the cost of a runtime per stick. A
process per volume under one supervisor per medium, in a domain that
holds no device, keeps a crafted volume to its own stick's mounts and leaves
nothing of a pulled stick behind, at the cost that a fault of the
media domain itself ends every drive's mounts at once.

**Format on the first boot, by a flag.** Formatting on the host would
fix the data partition at the image's size and need a host step for
every card. Formatting whenever a mount fails would turn every damaged
volume into an empty one. Taking a partition of zeros for an empty one
would need the image to cover every partition, and a reused card's old
bytes would be refused. A flag the image sets and the first boot clears
says what a partition's bytes cannot, that this installation has not
made its volume yet, and since a flag counts only over the stamp,
which a finished format replaces, no flag ever wipes files. A cut of
the clear, or a fault of the card, can still damage the flag's sector;
the stamps, not a stricter reading of the sector, are what keep that
damage from ever mounting an old volume, and a stricter reading would
instead refuse a working card.

**No recorded progress.** A note saying "spare complete" would
have to be right after every cut. Checking the spare against a
manifest written last makes the note unnecessary.

## Summary

Storage in erXos is Erlang services in their own domains. A file
system reaches the medium only through partition windows, each
serving one partition. When the driver or littlefs fails, the storage domain
ends and restarts, and every file synced before the failure is kept. The
system's files sit on a read-only EROFS image whose every block is
checked against a hash tree before it is parsed, with the root hash
taken from the boot image. littlefs holds `/data` as a NIF in the
storage domain, and its memory errors reach that domain's runtime.
F2FS in Erlang, with a pure core and crash states as its oracle, is
the designed file system for `/data`; its codec and mount core are
built. Updates write the spare slot, try it once and commit only from
a healthy trial, with the boot-selection record as the only state; the
record's layout is built, and the trial and commit are designed.
Every other medium is a drive: served whole by its transport's domain,
its table and formats read in the media domain, each volume behind a
process of its own, designed.

## Where to read next

* [design-storage.md](../design-storage.md): the medium, the block
  driver, the EROFS reader, the `system` tree, FAT, the SD controller
  and updates, with every invariant and its test.
* [littlefs in the storage domain](../design-stopgap.md#littlefs-in-the-storage-domain):
  the owner and worker, the failure path and the tests.
* [design-f2fs.md](../design-f2fs.md): erXos's F2FS, its construction,
  crash states and power-cut harness.
* [design-platforms.md, Slots and the boot-selection record](../design-platforms.md#slots-and-the-boot-selection-record):
  the record on each platform, and trial requests.
* [design-fiasco.md, The end path](../design-fiasco.md#the-end-path):
  how every end of the machine becomes a reset.
* Changman Lee, Dongho Sim, Joo-Young Hwang and Sangyeun Cho, "F2FS: A
  New File System for Flash Storage", USENIX FAST, 2015: the design of
  F2FS.
* littlefs project, README,
  <https://github.com/littlefs-project/littlefs>: littlefs's goals.
* Raspberry Pi Ltd, "config.txt" documentation, sections on
  `autoboot.txt` and `tryboot`,
  <https://www.raspberrypi.com/documentation/computers/config_txt.html>:
  the firmware's A/B boot.
* Ralph Merkle, "A Digital Signature Based on a Conventional Encryption
  Function", in *Advances in Cryptology - CRYPTO '87*, Lecture Notes in
  Computer Science 293, Springer, 1988, pp. 369-378: the hash tree.
