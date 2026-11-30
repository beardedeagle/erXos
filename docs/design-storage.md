# Storage and system updates

Storage in erXos is a few services in Erlang domains of their own, above
the block driver, an Erlang process over the device NIF, and reached
through facets like every other service: the system's read-only files on
each slot's EROFS system partition, which the storage domain that serves
`system` serves as the `system` tree, every package there a self-checking file
whose blocks are checked where they are consumed; read-write files
on the data partition, in erXos's F2FS
([Read-write storage](#read-write-storage)); drives, every medium but the boot
medium, whose FAT, EROFS and F2FS volumes the media domain serves for
exchanging files with other machines ([design-drives.md](design-drives.md)); and system updates written to the
spare of two slots and committed only after a healthy trial boot. This
document is the medium's layout and formats, the block driver, the storage
services, and the update path. The key idea is that every rule rests on
facts a party reads for itself: a domain reaches only the partition
windows it was granted, a block is trusted only after its hash checks in
the domain that uses it, and the slot writer derives what it may write
from the medium's record and the boot value the kernel reports, never from
anything a service tells it. Every file system and the driver are Erlang,
so every open file, every window and the driver itself are processes that
can be inspected, traced, supervised and upgraded live, and a parsing bug
in a file system or in the driver crashes a supervised process instead of
corrupting memory; the work done once per byte, hashing and checksums,
runs in a few C primitives of the runtime.
The architecture is in [design.md](design.md); the kernel's machine page,
lease and trial end in [design-kernel.md](design-kernel.md); the device
service and the driver table in [design-system.md](design-system.md#devices);
the device NIF in [design-runtime.md](design-runtime.md#the-device-nif);
the file protocol the storage services speak in
[design-files.md](design-files.md); the primitives in
[design-runtime.md](design-runtime.md#per-byte-primitives).

Decisions every reader of this document needs:

* **Partitions are windows.** A domain reaches only the sectors of the
  windows granted to it, and each file system runs in a domain that holds
  a window on its own partition and nothing of the medium beyond it.
* **One format per job, at most one server per partition.** The boot
  image holds what the manifest names to run, every domain's release
  among them, and no package; each slot's system partition, one EROFS
  file system, holds the image's packages, which the storage domain that
  serves `system` serves read-only as the `system` tree; the data
  partition holds what changes; and a drive holds
  what is exchanged with other machines, in whatever format it carries. A file a second domain must read
  is reached through a grant, as every file is
  ([design-files.md](design-files.md#overview)).
* **Every EROFS byte of the system is checked before it is parsed.** Every package is a
  self-checking file: a header that the boot image pins, an EROFS image
  and its hash tree, whose blocks the reading domain checks. The system
  partition is one EROFS image with a hash tree of its own, whose root
  hash the manifest of the slot's boot image records, and the storage
  domain that serves `system` checks every block of it against that
  root before its reader parses one, so a crafted medium reaches no
  parser. Its clients still check each package's header and every block
  of its image themselves, so a storage domain can withhold a file but
  never change what a reader accepts. A drive's EROFS volume, which no
  tree the boot image pins covers, is read unauthenticated in the media
  domain alone, through a block source and a frontend that no runtime
  mounting a package or serving `system` holds, so every block the
  EROFS decoder reads there came through `erx_verity`
  ([design-drives.md](design-drives.md#erofs-unauthenticated)).
* **File systems and the driver are Erlang.** The
  block driver, the EROFS reader, erXos's F2FS, the FAT server and the
  slot writer are Erlang; the driver touches its device through the
  device NIF, and hashing and checksums are C primitives
  ([design.md](design.md#decisions)).
* **The block driver lives where the configuration puts the device.** In
  the default configuration the block device belongs to the storage
  domain and the driver runs there; on a board whose storage controller
  is unconfined, the release configuration gives the device a domain of
  its own ([design-system.md](design-system.md#devices)). The driver's
  windows, seen from their clients, are the **block service**: a client
  reaches a window by the window's pid, local or exported, so the storage
  service and every other client have one code path in both
  configurations.
* **F2FS from a clean room.** erXos implements F2FS, in Erlang, from a
  specification written in its own words, with Linux as the oracle and a
  legal review before any distribution.
* **A/B slots with trials, and the record is the whole state.** A slot is
  two partitions, a boot partition and a system partition, which the
  medium layout pairs and nothing records. An update goes to both
  partitions of the spare slot, boots once as a trial that writes nothing but
  the boot-selection record, and is committed only from that trial, when
  healthy; whether the spare is complete is checked against its manifest,
  never recorded (U1 to U5).
* **No conversion.** Nothing erXos stores is
  converted: an update never changes a partition's format.

## Context

A machine needs a read-only system that a fault cannot corrupt, files that
survive power cuts, updates that never leave it unbootable, and a way to
move files to and from other machines, and every byte a medium returns is
untrusted input. Storage sits on the block driver and the device service,
which gives the block device to one domain and names which domain holds
which partition's window ([design-system.md](design-system.md#devices));
on the kernel, which reports the boot value in the machine page and takes
a lease over a trial
([design-kernel.md](design-kernel.md#console-log-and-panic)); on the
runtime's file layer, whose EROFS reader is preloaded in every runtime
([design-runtime.md](design-runtime.md#files)); on the runtime's per-byte
primitives ([design-runtime.md](design-runtime.md#per-byte-primitives))
and the device NIF
([design-runtime.md](design-runtime.md#the-device-nif)); and on the file
protocol, 9P2000.L, whose operations the storage services implement
through `erx_fs` ([design-files.md](design-files.md)). erXos decided that system code is Erlang wherever that costs too little performance to
matter, drivers included, with C for the per-byte primitives and the
device shim beneath a driver ([design.md](design.md#decisions)). The
choices rest on the research into file systems and boot selection
([research](research-boards-storage.md#file-systems)), and
[plan.md](plan.md#m6-immutable-code-lasting-data) and
[plan.md](plan.md#m12-storage-networking-boards) schedule them.

## Requirements

* **ST-R1.** Read-only packages and releases verified where they are
  consumed, so no storage domain or driver is trusted with their
  integrity: a storage domain can withhold them, never change them.
* **ST-R2.** Durable read-write files per principal, with quotas, that
  survive a power cut at any write.
* **ST-R3.** Updates that never leave the machine unbootable: whatever
  ends an update or a trial, the machine boots a complete system.
* **ST-R4.** A crafted medium or file system image damages at most its
  own partition and the domain that parses it; a drive's volume or
  table, at most its own medium's mounts
  ([design-drives.md](design-drives.md#where-each-parser-runs)).
* **ST-R5.** Reproducible images: the same inputs give the same boot and
  system partition images, byte for byte.
* **ST-R6.** Any drive's FAT16, FAT32, EROFS and F2FS volumes, on an MBR, a GPT or no table, served as files for exchanging files with other
  machines, each parsed where its failure ends only its own medium's mounts
  ([design-drives.md](design-drives.md)).
* **ST-R7.** One image for media of every size and every writer: a card
  written from it with `dd` or Raspberry Pi Imager gives the data
  partition the rest of the medium and makes its volumes on the first
  boot, and no partition is formatted unless the medium names it fresh
  or the user asks for the data partition's recovery
  ([The first boot](#the-first-boot)).

Non-goals: converting a data partition or the vault's partition, in
place or by an update, since an installation creates them afresh;
compressed EROFS images
unless the media lack room; Linux's file-system code in the tree; exFAT and
the other formats the drives' probe names and refuses; booting, updating or
loading code from a drive.

## Overview

```text
  medium:  [ record ][ boot A ][ boot B ][ system A ][ system B ][ vault ][ data ]
                |         |                   |                     |       |
           slot writer  firmware loads   the storage domain       a storage domain
           (Erlang; the the boot image   serves the booted        for each, in
            only writer of the slot the  slot's as the `system`   Erlang: the vault's
            of slots and record names    tree, read-only; each    serves the vault
            the record)  (FAT)           reader checks the        alone; both run
                ^                        blocks of a file itself  erXos's F2FS
                |
           update service (system domain), trial and commit

  block driver (Erlang, over the device NIF, in the storage domain by
  default): one window process per partition and client; a window's pid
  is local to the storage service and exported to every other client

  any other medium, a drive:  [ table ][ FAT | EROFS | F2FS ] -> the media domain
  (Erlang), the medium served whole by its transport's domain
```

The block driver serves each partition as a window. The firmware boots the
boot partition of the slot the record names, or the spare's once as a
trial. The storage domain that serves `system` serves the booted slot's
system partition as the `system` tree, read-only, to every domain granted
it; a domain reads a package there as a file, through its grant, and
checks every block it uses against the tree that an authenticated header
names. Principals' files live in the storage domain over
the data partition. The vault's sealed key files and the machine keys
live on the vault's partition, served by a storage domain of its own
whose only client is the vault, so no principal's request reaches them;
it runs the same release as the data partition's
([design-system.md](design-system.md#the-vault)). A drive's volumes are
served by the media domain, which holds no device
([design-drives.md](design-drives.md)). The update service writes
an update into the spare through the slot writer, requests a trial, and
commits by rewriting the record only once the trial is healthy.

## Invariants

| Invariant | Why it holds | What would break it | How it is checked |
| --- | --- | --- | --- |
| **PW1.** Only storage domains, the slot writer and the media domain hold windows: a file system on the boot medium reaches it only through a window on its own partition, a drive's medium is reached only through its `drive` window, which the media domain alone holds and in which each volume's format reaches only its volume's sectors ([design-drives.md](design-drives.md#the-table)), no window but the slot writer's covers a boot partition, the slot writer's two windows on the record partition cover the record's sector and the reset count's alone, the one other window on the record partition is the read-only `record_volume` window of the storage domain that serves `system`, which reads root's login keys from it ([design-ssh.md](design-ssh.md#roots-login-keys-on-the-medium)), and the one window on a system partition besides the slot writer's is the read-only window of the storage domain that serves `system`, on the booted slot's | a window is a process of the block driver that checks every request against the sectors the device service named for it; the device service derives windows from the medium layout of the ABI file, the system configuration's roles and the boot value, names the boot, system A, system B, record and reset count windows for the slot writer alone, the last two of one sector each, and the read-only `record_volume` window for the holder its manifest row names, and the one read-only `system` window for the domain the manifest's `system` window row names as its holder, on the system partition of the slot the boot value names, and names that one on no `unknown` boot; a file system holds a window's pid and nothing of the device, since only the block driver's modules call the device NIF, a build check; native code that parses a file system runs in a sub-space holding only its channel, so it reaches no window and no device | a window named by sectors from anything but the layout; a writable window on any sector of the record partition but the record's and the reset count's; a window named for a domain that is neither a storage domain, the slot writer nor, for a `drive` window, the media domain; a `drive` window on the boot medium's device; a parser that calls the device NIF or holds another window; native file-system code in the driver's domain | a host test of the device service's derivation: no domain but a storage domain, the slot writer or, for `drive` rows, the media domain receives any window, and the media domain receives no other; the manifest check's drive rules ([design-drives.md](design-drives.md#manifest-rows)); the vault's storage domain receives the vault's partition alone; the principals' storage domain receives the data partition's; the holder of the `system` window, that domain or a storage domain of its own, receives the booted slot's system partition, read-only, and no system partition on an `unknown` boot; every window on the record partition but the record's and the reset count's refuses a write, and those two cover one sector each ([design.md](design.md#chokepoint-checks)); the build check that only the block driver's modules reference `erx_device`, with a seeded violation; a test that every other request for those windows fails |
| **E1.** The tree's code parses only EROFS blocks that passed a hash tree whose root the boot image pins, but for a drive's volume, which only the media domain parses: a package's, through a header the system domain's file check accepted, or the system partition's own, through the root hash the booted boot image's manifest records for it | the EROFS decoder reads every block through its mount's stored source, which `erx_erofs:mount/2`, the one frontend outside the media domain, builds only over the hash-checking reader, `erx_verity`, of the handle it is given; `erx_verity` is the only module that reads the fid of an EROFS file mount or the `system` window, the header of a `{header, Path}` mount included, which `erx_verity:header/1` reads: it receives each block as a binary in the domain's own memory, checks it against the image's tree with the SHA-256 primitive and returns the binary only if it matches. Two modules open an image in it, and neither takes the layout from a caller. `erx_ns`'s process opens one for the one EROFS file mount, which takes no layout ([design-files.md](design-files.md#building-binding-and-mounting)), and takes it from one of two places the system domain fixed. For `app` it is the app's record, which the domain service fills from the answer of its file check, run with `{hash, H}` from a `package` row or `{signers, Keys}` from the manifest's keys, and sends the session over the runtime protocol. For `{header, Path}` it is the decoder's layout of the header bytes at the start of a file reached through the `apps` grant, which the `apps` tree serves only once their SHA-256 is the one it recorded when the file check accepted them (PK3 of [design-packaging.md](design-packaging.md#invariants)); a file reached through any other grant is refused with `einval`. E1 binds the code of the tree: a domain's own code can call any function of its runtime and parse what it likes, which harms only itself, and what that domain may run is bounded by the grant each mount's fid came through (F6 of [design-files.md](design-files.md#invariants)), which E1 does not need. The other module, the `system` backend, `erx_storage_system`, opens the system partition's image over the `system` window that PW1 gives to one storage domain, with the image's length and its tree's offset, length, salt and root hash from that domain's boot record, which the domain library writes, in the system domain, from the manifest the boot image holds ([The `system` tree](#the-system-tree)). Every handle `erx_verity` opens has a tree: it has no unchecked form. A drive's EROFS volume lies outside E1, since no tree the boot image pins covers it: the EROFS decoder reads its blocks through its mount's source function, `erx_erofs:mount/2` mounts over an `erx_verity` handle's reads alone, and only it and the media domain's `erx_media_erofs` call `erx_erofs:mount_source/2`; `erx_media_erofs` and its block source, `erx_media_blocks`, lie in `erx_media`, which no release but the media domain's holds, so in a runtime that mounts a package or holds the `system` window every block the decoder reads came through `erx_verity`, and the media domain holds no window of the boot medium ([design-drives.md](design-drives.md#erofs-unauthenticated)) | a read path around the hash-checking reader; an unchecked form of `erx_verity`; a call of `erx_erofs:mount_source/2` from a module other than `erx_erofs` and `erx_media_erofs`, or `erx_media` in another release; a check on a copy the server still holds rather than the domain's; a form of the EROFS mount that takes a layout, a root hash or header bytes from its caller; an image opened in `erx_verity` by a module other than those two; a `header` mount through any grant but `apps`; a `system` image opened with a root hash from anything but its boot record; a `system` window named for a second domain | `Erx::ErofsReads`, a cross-reference check over the target releases: no module but `erx_verity` names the handle through which a file mount's fid or the `system` window is read; the decoder reaches a block only through its mount's stored source, and `erx_erofs:mount/2` builds that source only over `erx_verity:read/3`; only `erx_erofs:mount/2` and `erx_media_erofs` call `erx_erofs:mount_source/2`, by name, as a function reference or through `apply` with literal names, a rule on the tree's code at build time, not a capability at run time, as E1 binds the tree's code alone; no module but `erx_ns` and `erx_storage_system` opens an image in `erx_verity`, each by its own open, `erx_ns` a fid by `erx_verity:open_file/3` and `erx_storage_system` the `system` window by `erx_verity:open/2`, and the reader mounts only the handle they return, so it opens none itself; seeded, an `erx_ns` that opens with `open/2`; `erx_storage_system` exports no mount that takes its layout from a caller; a test that `erx_ns`'s `app` mount reads the package through the record's place and layout and refuses every source that carries a layout or an image, seeded with a source `{layout, Place, Layout}` taken from the caller; each rule with a seeded violation; a test that a `header` mount of a file reached through any grant but `apps` is refused with `einval`; a test in which one flipped byte of an image reads `eio`, of a package and of the system partition's directory, and the hash-checking reader's fuzz target; a host test of `erx_storage_system`'s open over a fixture window holding a changed partition whose tree was rebuilt to match it, with the boot record naming the original root: every read answers `eio`, and seeded, an open that takes the root from the partition's own tree, which serves the changed files; `Erx::ErofsReads` also refuses an `unchecked` in `erx_verity`, each rule seeded: `erx_ns` calling `mount_source/2`, `erx_ns` holding `fun erx_erofs:mount_source/2`, and a `mount/2` whose source reads through anything but `erx_verity:read/3`; the release check refuses `erx_media` in any release but the media domain's, seeded with a session template's release that names it |
| **U1.** Neither partition of the slot the machine runs from, nor of the slot a failed trial falls back to, is ever written | the slot writer allows a slot write only on `normal(C)` with the record naming `C`, and only to the other slot's boot and system partitions, which the medium layout pairs | a slot write allowed on any other boot value, or from a service's word; a pairing of partitions recorded anywhere but the layout | the exhaustive model of the update path, with each slot's two partitions written separately |
| **U2.** The record names only the slot first installed or a slot that passed a healthy trial | the slot writer rewrites the record only on `trial(S)` with the record naming the other slot, naming `S`, and the update service asks for that only once the trial is healthy; no other boot value, a firmware's fallback boot included, allows a record write | a record write on a normal boot | the exhaustive model, with every boot value against every record |
| **U3.** After a power cut, a crash or a hang at any point, the machine boots the committed slot, or the spare once as a requested trial | the record changes only by one sector, the trial's request is one-shot, and a hang during a trial ends in the watchdog's reset; the firmware runs the watchdog from power-on on a board configured as [design-platforms.md](design-platforms.md#slots-and-the-boot-selection-record) describes, and on a board without that configuration a trial whose firmware stage hangs, before the kernel's first decision, needs a power cycle | a multi-sector record; a request that survives the trial | the model with a power cut after every write; runs on each board |
| **U4.** A trial boot writes nothing but the record and the reset count | the block driver's write path, `erx_blk_write`, is the one module that hands a controller anything to do, a virtio request or an SD command, and its one trial check refuses every write but the record window's and the reset count's while the boot value is `trial(_)`, reading the boot value from the machine page through its runtime | a second write path in the driver: a module other than `erx_blk_write` that posts a virtio request or issues an SD command | the device NIF's ownership of the SD command register, which `erx_device:write/3` refuses, so a command is issued only by `erx_device:command/2`; the build check that no driver module but `erx_blk_write` names `erx_device:post/4` or `erx_device:command/2`, holds `erx_device` as a value or makes an atom from data ([design.md](design.md#chokepoint-checks)), with a seeded violation of each kind; a QEMU test of every client's writes on a trial boot; a host test of the SD write function on a trial boot value |
| **U5.** Only a complete spare is ever tried | the update service asks for a trial only after the spare has passed the check against the update manifest in its manifest window, which runs at each normal boot and after each write and records nothing; the check covers both of the spare's partitions, the boot partition with its signature and manifest windows read as zeros and the system partition whole; the manifest is written last, after both partitions, so a spare with either partition cut short has no manifest that matches it | a recorded "complete" state; a trial requested from a service's word; a check that covers one partition of the two | the model with a power cut after every write of either of the spare's partitions; a QEMU test that cuts a spare's write short in each partition and finds no trial requested |

U1 to U5 hold on a medium that writes a sector atomically and honours a
flush, as an SD card does not promise
([design.md](design.md#residual-risks)), and none depends on anything the
update service remembers: each follows from the record, the boot value
and the spare's bytes, which a party reads for itself.

## Data model

**The block driver.** The driver is an Erlang library application,
`erx_blk`, whose processes run where a domain starts them. The storage
domain's supervisor starts `erx_blk_sup` as its first child, which runs
the block service of the domain's boot medium; the USB domain's BOT
function starts one block service for each ready medium, under the
function ([design-usb.md](design-usb.md#media-and-drives)). Either way
the driver has two layers. The **transport** is one **device process**, registered
as `erx_blk` when a device record starts it, which owns the controller through the device NIF, receives
its interrupts as messages and acknowledges them
([design-runtime.md](design-runtime.md#the-device-nif)), and moves
sectors: `erx_blk_virtio` drives a virtio-mmio block device through its
ring, posting descriptors from a pool of DMA buffers the domain holds,
and `erx_blk_sd` drives an SD card through an SD host controller
([The SD host controller](#the-sd-host-controller)). A USB mass-storage
medium's transport, `erx_blk_usb`, is started by the USB domain's BOT
function, one for each ready medium, and is not registered
([design-usb.md](design-usb.md#the-block-transport)): the service reaches
every transport by its pid, so one block service serves a device
record's transport and a medium's alike. The **service**
above it names no controller: for the boot medium a **partition
process**, which reads and parses the partition table with binary
matching and checked bounds, fuzzed on the host, while a drive's medium
has none, its table being the media domain's
([design-drives.md](design-drives.md#the-table)); and one **window process** per window. Between
them is the **write path**, `erx_blk_write`, a module the device
processes call for every request they hand a controller, so the trial
rule sits below every transport. A window receives `{read, Sector, Count}`,
`{write, Sector, Bytes}`, `flush` and `{discard, Sector, Count}` from its one client, checks each
against its sectors, and hands it to the device process. A read
completes with a fresh binary: on virtio the bytes the device NIF copied
out of the pool at completion, on the SD controller the words the device
process read from the controller's data port. So no binary aliases
memory a controller can still write; a reply to a client in another
domain crosses that client's lane as a frame.
The device NIF parses nothing a device wrote: the Erlang processes do,
with binary matching in supervised processes, so a malicious controller
corrupts no memory.

**The transport contract.** Every device process answers the same five
calls, so nothing above it depends on the controller:

* `erx_blk:read(Sector, Count)`: `{ok, Bytes}`, `Count` sectors from
  `Sector`;
* `erx_blk:write(Sector, Bytes)`: `ok` once the controller reports the
  sectors written to the medium;
* `erx_blk:flush()`: `ok` once every write answered before it is
  durable on the medium: on virtio a flush request
  (`virtio_blk_t_flush` of `abi/formats/virtio.txt`), whose feature the
  device process's start requires of the device, and on the SD
  controller a status check ([The SD host controller](#the-sd-host-controller)).
  A transport whose medium has no way to flush, which it learns before
  any write, answers `{error, no_flush}` and never `ok`: a USB medium
  that refuses SYNCHRONIZE CACHE
  ([design-usb.md](design-usb.md#the-scsi-subset)); virtio and the SD
  controller never answer it;
* `erx_blk:discard(Sector, Count)`: `ok` once the medium has taken the
  range. From then on each of its sectors may read as anything, its old
  bytes included, until it is written again; a client discards only
  sectors whose contents it no longer needs, and relies on nothing they
  read. A discard changes the medium, so it is a write to the trial rule
  (U4). A transport whose medium cannot discard answers
  `{error, no_discard}` and never `ok`: virtio without the device's
  discard feature, a standard-capacity SD card, and a USB medium, whose
  SCSI subset has no UNMAP ([design-usb.md](design-usb.md#the-scsi-subset));
* `erx_blk:info()`: `{ok, #{transport, capacity, max_sectors, flush, discard, detail}}`,
  the transport's name (`virtio_mmio`, `sdhci` or `usb_bot`), the medium's length
  in sectors of 512 bytes, the most sectors one read or write moves, whether the
  medium flushes; the most sectors one discard covers, or `none`; and a map
  of what the transport reports about itself for the log and the
  inspector (virtio's version and features; the card's type, bus width
  and clock).

Every read, write, flush and discard names the **medium** it is for,
`erx_blk:medium()`: a reference the device process made for one
medium, or `current`, the medium it holds when the request arrives. A
window hands every request to its device carrying the medium it was
started with. A drive's window on a block device carries its medium's
reference ([design-drives.md](design-drives.md#a-drive-and-its-medium));
a partition's window carries `current`, since the boot medium never ends
under its device process, and so does a USB medium's, whose transport
serves that one medium for its whole life. `erx_blk:renew(Device)` ends
the medium the device process holds and answers the reference of the
next once the requests it already issued have finished; from that step
every request of the ended medium, held or arriving later, is answered
`{error, {device, gone}}` and never issued, so a window of an ended
medium never reaches the next one. Only `erx_blk_virtio` makes
references, deciding through its pure core, `erx_blk_virtio_core`; the
other transports take `current` alone.

Each answers with one closed set of errors: `{error, bad_count}` for
bytes that are not whole sectors, a read or write count above
`max_sectors` or a discard count above `discard`, and
`{error, out_of_range}` for sectors past the capacity, both before the
controller is touched; `{error, erofs}` from the write path on a trial
boot (U4); `{error, busy}` when the device process's backlog is full;
`{error, no_device}` when no device process runs; `{error, no_flush}`
from `flush()` on a medium that cannot flush; `{error, no_discard}`
from `discard/2` on a medium that cannot discard; and
`{error, {device, Detail}}` for a request the controller or the medium
failed, `{device, no_sense}` among them for a USB command whose sense
failed ([design-usb.md](design-usb.md#the-block-transport)),
where `Detail` is built from fixed atoms and integers for the
driver's log line, never from a controller's bytes, and never reaches a
client. A window answers its client `einval` for `bad_count`, `erofs` for
`erofs`, `enotsup` for `no_flush` and `no_discard`, so a file system can tell a medium
that cannot flush from one whose flush failed, and `eio` for every other
error; a read-only window answers a discard `erofs`, as it answers a write. Two checks bound a request's sectors: the window checks them
against its own sectors before the transport sees the request and
answers `erange` for any outside it
([Interfaces](#interfaces)); the transport checks them against the
medium's capacity, so its `out_of_range` reaches a window only when the
window itself lies past the medium's end, and the window answers that
`eio`, as a device error. The maximum request is the
transport's: 64 sectors, 32 KiB, on virtio (below); 16 sectors on the SD controller,
8 KiB (`erx_blk_sd_host:max_sectors/0`, derived from its issue
allowance), the largest power of two whose write is still issued
behind one of its length (below); 64 on USB. The fact of the medium that only
shapes how a client writes comes from the transport the same way: on
virtio `discard` is the device's `max_discard_sectors` when it offers
`VIRTIO_BLK_F_DISCARD` (feature 13, virtio 1.2 sections 5.2.3 and
5.2.4), which the start then accepts, and `none` otherwise; a discard is
one `VIRTIO_BLK_T_DISCARD` request (type 11) carrying one 16-byte
segment, its sector, its count and flags of zero, since the `unmap` bit
"MUST be zero for discard commands" (5.2.6.1); on the SD controller the
three are as [The SD host controller](#the-sd-host-controller) gives
them. The
block service reads it from `info/0` when it starts a window, and the
window refuses a larger request with `einval`; the window's own `info`
names it as `max_sectors`, beside its role and length, so a file system
sizes its long reads to it. The window proxy that carries a window to
the media domain clamps it to what one call within its grant's
`max_request` carries
([design-drives.md](design-drives.md#how-the-grant-reaches-the-media-domain)),
so no request sized by it is dropped. A device process serves
its requests one after another in the order they arrive, holding a
bounded backlog while the controller is busy.

**Virtio's limit** (`erx_blk_request:max_sectors/0`) is the largest
power of two of sectors whose request, its header, sectors and status
byte end to end, fits one buffer of the device NIF's queue, at most
`device_buffer_max` of `abi/erx_abi.txt`, 64 KiB. Virtio 1.2 bounds a
read or a write by the capacity and whole sectors alone (5.2.6.1), and
`size_max` and `seg_max` belong to features the start does not accept
(5.2.3), so the device adds no bound of its own. A power of two keeps a
client that splits a long run at the limit on whole blocks and clusters.
The queue's 16 buffers of 32,785 bytes, each rounded up to the queue's
cache-writeback granule, and its rings take at most 588 KiB of the block
record's 1 MiB of DMA memory at a page granule; a geometry that does not
fit fails `queue_create/4` at the start, and the boot goes on without the
disk.

**What a contiguous read costs.** A read of a run of n contiguous
sectors, which F2FS sends as runs of whole blocks of at most
`max_sectors`, costs ceil(n / `max_sectors`) requests, each one
round trip from the window to the device process and, on virtio, one
chain of three descriptors in this driver's layout (the header, the
sectors and the status) and one notification, one copy of its sectors
out of the pool, and the NIF's zeroing of the rest of its buffer, up to
32 KiB whatever the request's size, as each buffer passes to the device.
A 32 KiB run on virtio is one request and one notification, the least a
virtio-blk read takes, and `erx_blk_virtio_tests` counts it. A window sends those requests one
after another (below), so a run longer than `max_sectors` waits for
each answer before its next request; the least would have them in
flight together, which the cut below leaves to a measurement.

**Every request is answered within 28 s of its acceptance**
(`blk_answer_ms` of `abi/formats/blk.txt`), so a device process never
writes for a caller that has given up. A request is accepted when its
caller makes the call: `erx_blk`'s `read`, `write` and `flush` stamp it
with the monotonic clock in the caller's process before the call is
sent, so the time it spends in the device process's mailbox counts
against the bound as it counts against the caller's own timeout, and a
transport that forwards a request, as USB's does to its Bulk-Only
engine, forwards the stamp unchanged. A device process takes a stamp
later than its own clock as its own clock, so no caller lengthens its
bound. When a request may still be issued follows from that one bound
and the request's own **issue allowance**: how long the transport
allows a request of its operation and length to run once issued. Each
transport has one allowance function. On virtio and USB it is 18 s for
every request (`blk_issue_allowance_ms`), erXos's policy and no
specification's, since neither specification bounds a device's time.
On the SD controller it is derived from the card's limits in the
Physical Layer, plus 1 s for the host: a write of n blocks
(n + 1) x 500 ms of busy and a read of n blocks n x 100 ms (4.6.2.1,
p.95), each plus the 1 s, and a flush the 1 s alone: the driver's flush
is CMD13 with the card's cache off, after every write before it has
waited for its programming (*Reads and writes*,
[The SD host controller](#the-sd-host-controller)), not the card's
cache flush of 4.17, which the start turns off. A discard's allowance
is 18 s (`blk_issue_allowance_ms`) on every transport, erXos's policy
too: virtio bounds no device's time, and on SD the card's own erase
timeout, which Equation (9) derives from the SD status's ERASE_SIZE,
ERASE_TIMEOUT and ERASE_OFFSET (4.14.4, p.172; 4.10.2.5 to 4.10.2.7,
pp.128-129), is not read here (*Discards*,
[The SD host controller](#the-sd-host-controller)). The complete
request is counted, from the command to the answer it is given: for a
write, its blocks, Auto CMD12 and the CMD13 after them (*Reads and
writes*, [The SD host controller](#the-sd-host-controller)).

* **The card's busy is 500 ms a block, and 500 ms after Auto CMD12.**
  The Physical Layer holds an SDHC card to 250 ms of busy for every
  write. An SDXC or SDUC card should keep 250 ms too, but may indicate
  up to 500 ms in four cases: the last busy of any write, the busy
  after CMD12, the busy after the last block when CMD23 stops the
  write, and, between blocks, the busy after each of two consecutive
  blocks that span a physical block boundary, where every other block
  gap is 250 ms (4.6.2.2 a to d, pp.95-96). The specification gives no
  size for the physical block, and a card does not report it, so no
  request can be placed against the boundaries, and the allowance takes
  every gap as a boundary: n x 500 ms for n blocks, the last block's
  busy being case a. The driver stops a write with Auto CMD12, and "if
  CMD12 is issued during a multiple block write operation's busy
  period, the host timeout counter is reset" and the 500 ms "is
  measured from the response of CMD12" (p.96): the busy may run 500 ms
  past CMD12's response however much of the last block's busy had
  passed when the controller sent it. Counting the last block's 500 ms
  and CMD12's 500 ms both bounds that without assuming when the
  controller sends Auto CMD12, so a write of n blocks is busy at most
  (n + 1) x 500 ms: a 16-block write's allowance is
  17 x 500 ms + 1 s = 9.5 s. This is the bound the specification
  guarantees with no assumption about the card. Its Application Notes
  tell a host to wait more than 500 ms whatever busy the card indicates
  (p.96).

  The alternative is an assumption: at most one physical block boundary
  lies within a request. Then a write of n blocks is busy at most
  (n - 3) x 250 ms between blocks, 2 x 500 ms across the boundary,
  500 ms after the last block and 500 ms after CMD12, so a 32-block
  write's allowance would be 10.25 s with the host's 1 s, and 32
  sectors would keep the promise below. The assumption is the card's,
  not the specification's: a card's measured write times can support it
  for that card but cannot prove it
  ([todo-performance.md](todo-performance.md#storage-and-file-systems)).
* **The host's 1 s is erXos's allowance, not the specification's, and
  unverified.** The busy and read limits are the card's delays (4.6.2.1
  and 4.6.2.2, pp.95-96) and leave out the data's time on the bus and
  the host's work, which the 1 s is meant to cover: the command and its
  response, one buffer-ready interrupt and 128 words through `data` a
  block, Auto CMD12 and CMD13. On a 4-bit bus at 25 MHz a block spends
  about 41 us on the bus (512 bytes at 4 bits a clock), so for 16 blocks
  the 1 s leaves the device process about 60 ms of its own time a block;
  that the device process stays within it is not measured
  ([todo-performance.md](todo-performance.md#storage-and-file-systems)).
  The 1 s sizes only when a request is still issued: an issued request
  has until the 28 s, so host work that outruns the 1 s fails a request
  only if it was issued late.

The device process issues a request only while its allowance, counted
from the moment of issue, still ends within 28 s of its acceptance; a
request found past that last moment, waiting or just arrived, is
answered `{error, {device, deadline}}` without touching the controller,
and the controller and the medium are as the last request left them,
so this is no failure of the device process. An issued request that is
not complete 28 s after its acceptance is a failure of the device: on
SD and virtio the device process ends
([Failure](#the-sd-host-controller)) and the storage domain's restart
climbs the device's ladder, paced as every restart is
([design-recovery.md](design-recovery.md#storage)); on USB the unit's
medium ends and the Bulk-Only engine's recovery runs on
([design-usb.md](design-usb.md)). The request's sectors are unknown, as
for any failed write. **An answer does not stop the hardware.** The
device may still be acting on an attempt its deadline answered, so the
attempt's sectors stay reserved until it completes or a break retires
it, as [design-recovery.md](design-recovery.md#retry)'s rule for
repeating writes requires: on SD and virtio the device process takes
its controller with it when it ends, and the restart's reset is that
break; on USB the engine sends no command until the cancel and the
reset recovery have run, and the reset recovery is the break. Every
event a device process takes, an interrupt, a completion, a new call or
its timer, first decides the deadlines due at its time, as the timer
would, so an answer that comes past a bound finds it decided and no
request is issued past its own.

The allowance decides only whether a request is still issued. Once
issued, a request has what remains of the 28 s, never less than its
allowance: one issued as it is accepted has the whole bound, one
issued at its last moment exactly its allowance. A card or a guest
slower than the allowance therefore fails a request only when the
request waited for most of its time. The rule is one pure function
pair, `erx_blk_request`'s `issue_by/2` and `answer_by/1`, which every
transport calls with its own allowance, and every transport fails an
issued request still incomplete at `answer_by/1`, 28 s after its
acceptance. A command sent again is issued again: the Bulk-Only engine
retries only while the request's allowance, counted from the retry,
still ends within the bound, and otherwise answers the failure the
retry would have followed
([design-recovery.md](design-recovery.md#retry)).

On virtio and USB this is 10 s of waiting for every request. On the
SD controller a request may wait as long as its own allowance leaves
of the 28 s: a 16-block write, whose allowance is 9.5 s, up to 18.5 s,
and a one-block read, whose allowance is 1.1 s, up to 26.9 s. Since a
window sends one request at a time, the backlog ahead of a request
holds at most one request of each other window on the medium.
**The SD limit keeps one largest write ahead.** One card carries two
file systems that write at once, the data partition's and the vault's
([Overview](#overview)), and without this promise a write behind the
other's, both at the specification's extreme, would be answered
`deadline` unissued and its file system would meet `eio` on a card
within its specification. The limit, `erx_blk_sd_host:max_sectors/0`,
is derived: the largest power of two n whose write's allowance
A(n) = (n + 1) x 500 ms + 1 s still lets it be issued behind one of
its own length taking the whole of it, 2 x A(n) within 28 s, which
holds up to n = 16 (19 s) and not for 32 (35 s). Two requests of the
largest length ahead, as the slot writer of an update beside both file
systems could make, may still be answered `deadline`. The callers'
deadlines sit above the 28 s, each longer than the one below it, so
each layer answers before its caller gives up: `erx_blk`'s calls wait
30 s (`blk_call_timeout_ms`), a window 35 s (`CALL_TIMEOUT` in
`erx_blk_window.erl`), a media domain volume's request through its window
proxy 40 s (`WINDOW_TIMEOUT` in `erx_media_medium.erl`), since the
proxy is another domain's process and may drop a request unanswered,
and littlefs's owner 60 s (`DEADLINE_MS` in `erx_lfs.erl`), the last
three derived from the first. A media domain's request past its
deadline ends the process that sent it rather than answering it `eio`,
since the request may still reach the medium after an answer the sender
would carry on from; a writer's end ends its medium's mounts
([design-drives.md](design-drives.md#time-and-memory)).

**Choosing the transport.** `erx_blk:start_link/0` starts the device
process of the domain's one device record whose role is `block`, chosen
by the record's CMSIS-SVD peripheral (from the device-kinds table
`include/erx/device_kinds.h`) through a two-row transport table,
`virtio_blk` to `erx_blk_virtio` and `sdhci` to `erx_blk_sd`, so a new
controller is one row of it and one module. A domain with no block record has no device
process and no line in the log, since a machine without a disk is a
configuration, not a fault. A domain with more than one is refused with
one line naming them, since the manifest gives a storage domain one
block device. Every start and restart runs its transport's whole start
sequence, which resets the controller, so a restarted process finds
nothing its predecessor left half done.

**The write path.** All of the driver's writes to the medium go through
the write path, which applies the trial rule (U4). What makes a
controller act is a single act per transport: on virtio-mmio, posting a
request with `erx_device:post/4`, whose header's type says whether the
device reads or writes; on an SD host controller, writing the command
register, `cmdtm`, the transfer-mode and command halves of the
controller's word at offset `0x0C`, written as one 32-bit word, which
issues one command to the card. The device NIF owns both acts: it alone
writes a virtio queue's doorbell, in `erx_device:post/4`, and it alone
writes the SD command register, in `erx_device:command/2`, since the
SVD source marks the register `ownedByNif` and `erx_device:write/3`
refuses it ([design-runtime.md](design-runtime.md#the-device-nif)).
The NIF posts reads and writes alike, and the command register issues
reads and writes alike, so the write path holds by construction: one
module, `erx_blk_write`, performs both acts. It builds every virtio
header and every SD command word itself, from CMD0 at a card's
initialisation to CMD13 at a flush, from the generated fields of the
SVD source; a device process names what it wants: `{read, Sector,
Count}`, `{write, Sector, Data}`, `flush`, `{discard, Sector, Count}`, or a card-identification step
of `erx_blk_sd_card`, `{cmd | acmd, Index, Argument}` with the data
block it moves, never a request type or a command word. One place
decides which commands reach the card: `erx_blk_write`'s SD table, an
allowlist of exactly the identification's commands (CMD0, 2, 3, 7, 8,
9, 16, 48, 49 and 55; ACMD6, 13, 41 and 51), each with its response
type and the block it moves, refuses every other index and any step
whose data disagrees with its row; and only its read, write and flush
functions build CMD17 and CMD18, CMD24 and CMD25, and CMD13 (SEND_STATUS). Only its
write and discard functions, one of each per transport, build a type or a command that
changes the medium (virtio's `OUT` and `DISCARD`; SD's CMD24 and CMD25,
and CMD32, CMD33 and CMD38), and each calls the one trial check first.
On the Raspberry Pi 4 it also issues the commands of the legacy
controller's SDIO card, from a second table, CMD3, 5, 7, 52 and 53, built
only by its SDIO builders and issued only on a record of kind `sdio`, as
the SD table's commands are issued only on a `block` record
([design-wifi.md](design-wifi.md#commands-go-through-erx_blk_write)).
No SDIO command writes a medium, so none passes the trial check.
For a USB medium the act is a CBW whose command writes the medium and
the data phase that follows it on bulk-out, so `erx_blk_write` has one
function per BOT act: the CBW, built from its SCSI table with the trial
check before any WRITE, and the data phase of a write whose CBW it
built. The BOT engine names a request and never a CBW's bytes, and these
functions are the only callers of `erx_usb_pipe:bulk_out/3`, which the
build check's `usb-bulk-out` rule holds, as `device-posters` holds
`erx_device:post/3` and `post/4` ([design-usb.md](design-usb.md#the-block-transport)).
The transfer-mode half of every command word it builds leaves DMA off,
and `erx_device:command/2` refuses a word that turns it on, so no
command starts a DMA transfer. DMA through the controller's ADMA2 tables
is [design-device-dma.md](design-device-dma.md#the-descriptor-forms)'s,
for a later mode of this driver.

Since the NIF refuses the register to `write/3`, a module that holds
the register's name still cannot issue a command; what remains is to
keep the two issuing calls in `erx_blk_write`. The build check over the
driver applications' Erlang sources
(`tools/lib/erx/chokepoint_rules/device.rb`) holds `erx_device:post/4`
and `erx_device:command/2` there, and makes the only way to reach
either a call it can see: outside the issuing sites no driver module
names either call, uses `erx_device` other than as the literal module of
a remote call with a literal function name (never as a value handed to
`apply/3` or the like), or makes an atom or term from data; outside the
driver applications no module names `erx_device` at all. Like the source
checks it extends, this one catches a slip between trusted modules, not
a module that builds the name from pieces outside the driver
applications and hands it in; what keeps a device from other domains is
that its capability is installed only in its driver's domain.

**The block service.** The window processes are the driver's face to
every client, and together they are the block service: one window per
client and partition, each a grant whose
pid the system domain hands the client when it introduces the two domains
([design-system.md](design-system.md#creating-a-domain)), or which the
storage domain's own file system holds as a local pid. A read's blocks
travel to a client in another domain in the window's reply frame on the
client's connection, as a file server's reply does: the client's runtime
copies the frame out of its lane once, into its own memory, and the
storage domain supplies no memory beyond the lane the client's budget
paid for ([design-domains.md](design-domains.md#connections)). A client
in the driver's own domain receives the NIF's binary itself, with no copy
beyond the NIF's one. A drive's holder, the media domain, reaches a
**drive grant** instead, a process of the domain that serves the drive's
media that answers one request, `window`: the pid of the window covering
the whole of the medium the drive holds now, or `{error, no_medium}`
([design-drives.md](design-drives.md#a-drive-and-its-medium)). It
reaches it through a facet of that domain, which the drive's window row
grants it and whose one operation is `window`; the window stays in its
domain, and the facet's reply carries instead a proxy the facet starts,
which takes the window's requests under the grant's admission and
account, so every sector request of the media domain passes the
grant's limits
([design-drives.md](design-drives.md#how-the-grant-reaches-the-media-domain)).
A window answers one request at a time per client in order, and a
client that stops reading its lane blocks only its own window. A client
in another domain that sends requests without waiting for their answers
queues them on its window, which no facet admits
([todo-storage.md](todo-storage.md)).

**Where the driver runs.** The block device goes to exactly one domain,
named by the system configuration, whose creation gives it
([design-system.md](design-system.md#devices)): by default the storage
domain that serves the data partition, so the common case costs no connection;
on a board whose storage controller's DMA is unconfined, a domain of its
own, so the domain that parses a hostile data partition never holds a
device whose DMA reaches the whole machine. In both the driver is the same
application and a window is the same process; what differs is whether a
client's window pid is local or exported over a connection the system domain
created when it introduced the client's domain to the driver's
([design-domains.md](design-domains.md#connections)). The storage
services, the FAT server and the slot writer each send to a pid and do
not care which.

**Partitions are windows.** A client reaches only the sectors of the
windows the device service named for it, and the window checks every
request against them. The device service names the windows from the
medium layout of the ABI file and the system configuration's roles when
it gives the device, and again for each domain it introduces to the
driver's; the driver starts a window process for each and the pid reaches
the client as any grant does. Each file system runs in a domain that holds
a window on its own partition and nothing of the device, so a crafted file
system can damage only its own partition, and no domain that parses a file
system can write a slot or the boot-selection record of [System
updates](#system-updates) (PW1).

**The boot medium's table.** It is a master boot record laid out by the
medium layout of the ABI file:

| Entry | Partition | Read by |
| --- | --- | --- |
| 1 | the boot-selection record's partition, FAT, holding the record and, when whoever prepared the medium wrote one, root's `authorized_keys` | the firmware; the slot writer, which alone writes it at the record's sector and the reset count's; the block driver's partition process, which alone writes the fresh sector, only to clear a flag ([The first boot](#the-first-boot)); the storage domain that serves `system`, read-only, for root's login keys |
| 2, 3 | boot A, boot B: each slot's boot partition, FAT, holding what the firmware loads | the firmware, and the slot writer, which alone writes them |
| 4 | an extended partition holding the four logical partitions below, each described by an extended boot record at a sector the layout fixes | the block driver, which reads exactly those four records |
| 4, first and second logical | system A, system B: each slot's system partition, EROFS | the storage domain that serves `system`, read-only and only the booted slot's; the slot writer, which alone writes them |
| 4, third logical | the vault's partition | the vault's storage domain alone |
| 4, fourth logical | the data partition, last on the medium | the principals' storage domain |

A slot's partitions are sized from what they hold, with room for a
release to double: each is at least twice the largest file of its kind
that erXos packs, the boot image as placed in its boot partition and the
release's EROFS image with its hash tree. The packer refuses a file that
does not fit its partition, and when a release passes half of one, the
layout grows by a change to the medium layout,
[abi/medium.txt](../abi/medium.txt), which holds every partition's
start, length and type. The data partition of a medium as packed is the
layout's minimum, and a medium as packed ends where its data partition
ends, on a 1 MiB boundary, so writing a card copies only what its
partitions hold. The vault's partition and the data partition carry no
volume as packed, and the record partition's fresh sector names both, so
the running system grows the data partition to the medium's end and
formats both on its first boot, whatever bytes they hold
([The first boot](#the-first-boot)). The firmware reads entries 1 to 3 alone: the Raspberry Pi's
bootloader names a boot partition by its number, counted from 1, and
boots only a FAT partition ([references](#references)), so the system
partitions, the vault's and the data partition lie where no firmware
looks.

The driver admits the table before it serves any window: it must equal
the layout entry for entry, but for the data partition's length and the
two lengths that follow from it, or the driver serves none of it and
reports the medium. It follows no chain of
extended boot records beyond the four, so no crafted table leads it
anywhere the layout does not name. The data partition's length is read
from the data partition's record, and may be anything from the layout's
minimum to the **grown end**, the medium's end rounded down to 1 MiB and
capped at 2^32 sectors less 1 MiB, so that every field of the table holds
it; the master boot record's extended entry and the vault record's link
entry must then be exactly what `erx_blk_table` derives for that length.
One image therefore fits media of every size, and the driver itself
grows a packed data partition to the grown end on the first boot
([The first boot](#the-first-boot)): the driver's partition process is
the one writer of the table's three records whose lengths depend on the
data partition's, and no window covers a sector of the table.

**Drives** have no fixed layout: a drive's medium is served as one window,
whole, and the media domain reads its table, an MBR, a GPT or none, by
FreeBSD's tests, refusing the table whole when an entry lies past the
medium or overlaps another, so no crafted table makes two volumes share
a sector ([design-drives.md](design-drives.md#the-table)).

**One source.** Where each partition lies, which boot partition pairs
with which system partition, and each boot partition's signature and
manifest windows (below), come from the medium layout of the ABI file alone, which
the kernel, the packer, the QEMU harness and the device service share: the
device service derives the slot writer's windows from it, and the system
configuration assigns the data and the vault's partitions to storage
domains by their role in it, never by sectors.

**What each format holds.** Three formats on the boot medium, and on a
drive whatever its maker wrote:

* The **boot image** (`ERXPACK`), in the slot's boot partition, holds
  what the manifest names to run and nothing else: the kernel, the root,
  the system release with the manifest, which pins every package of the
  system partition by its header's hash, records the partition's own
  root hash and carries the signer keys, the system domain's own runtime
  image, the runtime image and release each configured domain and each
  session template names, the shared-code image `runtimes/emu.code` when
  the machine record sets `shared_code_image`
  ([design-shared-code.md](design-shared-code.md#building-the-image)),
  and each partial-boot program's image. Every domain
  therefore starts from its own slice, the block driver's, the storage
  domains', the console's login and the update path among them, and a
  boot whose boot value is `unknown`, which serves no `system` tree, runs
  them all. No package lies in it. The firmware loads it whole, and only
  the kernel parses it. The packer's check is a closed list keyed by the
  manifest's roles: it refuses a boot image holding a file that no role
  of that list names, or any file that begins with the package
  container's magic, naming the file and the rule, so a new domain's
  release enters by its row and a package enters by no row.
* The **system partition** of each slot is one EROFS file system,
  read-only, holding the image builder's packages at `apps/NAME.app` and
  nothing else, each a self-checking file in the package's container, a
  header, an EROFS image and its hash tree
  ([design-packaging.md](design-packaging.md#the-package)). It holds
  nothing secret, a rule of the packer, which writes nothing there but
  package files, since every app may read every package. The packer
  refuses a system image larger than the system partition, whose size
  is the medium layout's ([`abi/medium.txt`](../abi/medium.txt)),
  naming the packages that do not fit, though one package may be as large
  as `pkg_bytes_max`, 1 GiB. The storage domain that serves `system`
  serves it as the **`system` tree** ([The `system` tree](#the-system-tree)).
  A domain reads a package there through its grant and mounts the image the file holds in its own
  runtime's file layer, with `erx_ns:mount({erofs, Source}, To, Options)`
  ([design-files.md](design-files.md#building-binding-and-mounting)),
  where the **EROFS reader** parses it
  ([Reading EROFS images](#reading-erofs-images)). The tree has
  dm-verity's on-disk format (version 1, SHA-256), and its root hash and
  salt come from a header the system domain's file check authenticated
  against the hash the manifest's `package` row records, so the check
  happens where the blocks
  are consumed, no storage domain or driver is trusted with it, a block
  cannot change between its check and its use, and the reader parses only
  blocks that passed it. The partition carries a hash tree of its own,
  in the same format, whose root hash the manifest of the booted boot
  image records, and the storage domain that serves `system` checks
  every block of the partition against it, its directory included,
  before its reader parses the block, so a block of a crafted partition
  answers `eio` (E1). The device service names the
  `system` window only on the system partition of the slot that the boot
  value names, so when the boot value is `unknown` it names none, and that
  boot runs every domain from the boot image and no image package. The
  system domain never
  loads code from the system partition
  ([design-live.md](design-live.md#invariants) V5).

  The packer writes the system partition's image and each self-checking
  file's image with fsimg, the project's own tool
  ([references](#references)), a host tool at a pinned commit that
  `tools/erx build fsimg` builds for the host out of tree, refused at any
  other version and run as a subprocess by argument vector. The packer
  describes the image to fsimg as an mtree manifest, with no staging
  tree, and asks for 4096-byte blocks on every host, every time fixed at
  0, every file owned by root with fixed modes, no extended attributes (so
  a host's own attributes never reach an image), no compression, a UUID
  derived from the SHA-256 of the image's sorted paths and file digests,
  and reproducible output, so the same inputs give the same bytes, which
  `make check-reproducible` compares across two builds. fsimg verifies
  the staged image in a second worker before it publishes it, so a failed
  verification publishes nothing: that is the check every build makes of
  every image. The packer then computes each self-checking file's hash
  tree itself and writes it after the file's image. fsimg is
  BSD-2-Clause, never linked and never part of an image.
  The reader is erXos's own Erlang, written from the format's
  documentation and its MIT-licensed on-disk header, `erofs_fs.h`, never
  from Linux's GPL driver. The writer and the reader share no code, so a
  misreading of the format on either side shows as a disagreement between
  them; no third implementation checks either, and no Linux tool checks
  erXos's EROFS images, which need not be readable by Linux. Images are
  uncompressed: the boards' media have room for uncompressed slots, an
  estimate that a decision gate of [plan.md](plan.md#decision-gates)
  checks against the slot images' sizes, and LZ4's decompressor, whose
  library is BSD-2-Clause, would join the per-byte primitives if they do
  not.
* The **data partition** holds what changes: the files of principals and
  services, in a read-write file system, and installed apps' signed
  packages ([design-packaging.md](design-packaging.md#where-a-package-lies)).
  The code service writes nothing to it: code loaded into a running
  domain lives in the code service's memory until a reboot, and becomes
  durable only inside a system update or an app's package
  ([design-live.md](design-live.md#the-code-store)). A user
  domain may load code it reads from its own files, with its own
  authority and nobody else's.
* The **vault's partition** holds the vault's files, each principal's
  sealed keys and credential slots and the machine's keys, in erXos's
  F2FS, with littlefs as its stopgap as on the data partition, through a
  storage domain whose only client is the vault
  ([design-system.md](design-system.md#the-vault)).
* **A drive's volumes** hold files to exchange with other machines, FAT,
  EROFS or F2FS, on a USB stick or a block device given the drive
  role, such as a second disk attached to a QEMU guest
  ([design-drives.md](design-drives.md)). No boot, update or code load
  reads one. The
  slots' boot partitions are FAT too, for the firmware, but no domain
  parses them: only the slot writer holds their windows, and it writes
  their images raw (PW1).
* The **record partition's FAT** holds the firmware's `autoboot.txt`,
  whose one cluster is the record, and the one file a user adds before
  the first boot, root's `authorized_keys`
  ([design-ssh.md](design-ssh.md#roots-login-keys-on-the-medium)). It
  belongs to neither slot, so no update writes it but at the record's
  and the reset count's sectors, the first boot writes it only at the
  fresh sector ([The first boot](#the-first-boot)), and it is the same
  volume on every platform's medium.

A medium holds the **boot-selection record**, two **slots**, the vault's
partition and the data partition. Each slot holds a system in two
partitions that the medium layout pairs: its **boot partition**, holding
the boot image and, in its **manifest window**, a run of sectors that the
medium layout of the ABI file fixes inside the boot partition, the update
manifest that the slot was installed from; and its **system partition**,
holding the files that boot image pins. The **slot image** is the two
partitions' images together, the unit an update writes and a manifest
hashes. The record names the **committed** slot `C` and is
rewritten only at a commit; the other slot is the **spare**. A **trial**
boots the spare once, by a one-shot request that the firmware clears as
the trial starts, so whatever ends a trial, the next boot is the
committed slot's. The update therefore has two states, and nothing else:

* **`normal(C)`**, the record with no trial request: the firmware boots
  `C`, and the spare may be written;
* **`trial(S)`**, the record together with the firmware's one-shot trial
  request for the spare `S`: the firmware boots `S` once, and the next
  boot returns to `C` unless the trial commits by rewriting the record to
  name `S`.

An update is **committed** when the record names its slot, and **failed**
when a trial of it has ended and the record still names `C`. Whether the
spare holds a complete system is recorded nowhere: it is the result of
checking the spare against the manifest in its manifest window, which the
update service repeats at each normal boot, so a spare whose write was
cut short is not bootable and needs no state of its own (U5).

The update path acts on two durable facts and the spare's own bytes:

* the **record**, which the slot writer reads from the medium;
* the **boot value**, `unknown`, `normal(slot)` or `trial(slot)`, which the
  firmware reports and the kernel passes on in the machine page; it is
  `unknown` on every platform without a trial request.

**Manifests.** The update service checks an update's signature over the
manifest's raw bytes before decoding them. The manifest binds the format
version, the platform, the build kind (development or release), the size
and hash of each of the slot's two partition images, the boot partition's
with its signature and manifest windows read as zeros (below),
the boot image's build identifier, the
storage formats its release reads, and a security version that the running
system refuses to go below; a release system refuses a development image,
and every system refuses an update whose storage formats differ from its
own, since that update's trial could not read the partitions, and names an
installation as the way to it. The update service writes the manifest's
raw bytes into the spare's manifest window last, after both partition
images, so a spare holds a manifest only once every byte the manifest
hashes is written; a check of the spare verifies that manifest's
signature, as at install, and both partition images' hashes, the boot
partition's with the signature and manifest windows read as zeros. The
signature is Ed25519, checked by the
small verifier of [Dependencies](design.md#dependencies) against the
public key that the running boot image carries:

* in a release build, the release key, whose custody belongs to the
  release process ([plan.md](plan.md#beyond-the-plan));
* in a development build, a development key that each clone generates
  and keeps outside the repository, under git's common directory beside
  the development login key and apart from it
  ([design-ssh.md](design-ssh.md#login-keys)), so every worktree of the
  clone signs alike. The host tool signs every update it
  sends through the host link with that key, so a spare is checked one
  way in every build, and the Raspberry Pi 5, which has no host link,
  updates over the network, signed with the same key.

**Trust in a boot, and rollback.** A manifest's signature guards what an
update writes; what guards a boot is the platform's trust root, which
decides how far the boot image, and with it the hashes by which it pins
every package and release of the system partition, can be believed
([design-platforms.md](design-platforms.md#trust-in-the-boot)): on QEMU
`virt` the host; on a board with secure boot the firmware, which checks
the slot's boot image against the board's key before the kernel runs; on a
board without it nothing, so whoever writes the medium controls the
machine. On a board with secure boot, each slot also carries the board
owner's signature of its `boot.img`, which the packer makes on the owner's
host with a key it is given and never keeps
([design-platforms.md](design-platforms.md#trust-in-the-boot)). The
signature, `boot.sig`, lies in the slot's **signature window**, a run of
sectors that the medium layout of the ABI file fixes inside the boot
partition, holding the file's bytes at the fixed length its directory
entry gives, and the release process publishes the window as zeros. A
release's manifest hashes the slot image with the signature and manifest
windows read as zeros, so the
release key covers every byte of the slot but the windows, and the owner's
signing writes the window alone, which the board's firmware checks against
`boot.img` before the kernel runs. An update for such a board passes
through its owner, who signs the slot image the release process published
and sends it on; the update service checks the manifest's signature and
the slot image's hash with the window zeroed, and a slot image without a
valid signature fails the firmware's check at its trial, which falls back
to the committed slot. The rollback policy follows the same split. An
update never installs below the running system's security version, which
therefore rises only when an update commits, and a failed trial falls back
to the committed slot, which passed the same check when it was installed;
nothing on the boot path checks a version, so whoever can write the medium
can put back any image the trust root accepts, an older signed one
included. Refusing that at boot needs a monotonic counter that the
platform's trust root keeps and checks before the kernel runs, which
neither the Pi 4's firmware nor the Pi 5's documents offer; on a board
that offers one, the counter takes the committed slot's security version
at each commit, and the spare, which the next update overwrites, may lie
below it.

## Algorithms and behavior

### The SD host controller

`erx_blk_sd` drives one SD memory card through a controller with the
register set of the SD Host Controller Specification's version 3.00, on
the card protocol of the Physical Layer Specification. Its first mode
moves data by programmed I/O through the controller's data port at
default speed, a block in one FIFO run, and nothing below turns DMA on;
it is the mode 0.2 ships and the only one QEMU's `raspi4b` model can
run, since that model's capabilities offer neither SDMA nor ADMA2
([research-sdhci-qemu-model.md](research-sdhci-qemu-model.md), item 3).
A later mode moves data
through ADMA2 tables as
[design-device-dma.md](design-device-dma.md#the-descriptor-forms)
describes, when the controller's record carries DMA memory, which it
does on both kernels when the device tree the firmware hands over gives
EMMC2 a range ([design-device-tree.md](design-device-tree.md)), and the
controller's capabilities offer ADMA2, which the board probe reads
([The board probe](#the-board-probe)). Both modes' costs are under
[Performance](#performance).
The specifications are cited by version, section and printed page:
"Physical Layer" is the Physical Layer Simplified Specification,
version 9.10, and "Host Controller" the SD Host Controller Simplified
Specification, version 4.20, whose version 3.00 register set this
driver uses. Citations of the form `file:line` are to the sources
pinned under [References](#references): FreeBSD's SD stack, the board's
device tree and QEMU's model. Facts about the BCM2711's integration
that those do not give come from the clean-room facts record,
[research-sdhci-bcm2711.md](research-sdhci-bcm2711.md), cited by its
section. What none of them settles is marked *to be settled by the
board probe*, and [the board probe](#the-board-probe) below lists those
items.

**What it drives.**

* Signalling at 3.3 V only: no UHS-I mode and no switch to 1.8 V. The
  card's supply and its I/O voltage are regulators on the firmware's GPIO
  expander, lines 6 and 4, the second giving 1.8 V when high
  (`bcm2711-rpi-4-b.dts:26-48`; facts record, "The controller on the
  board"), and no domain reaches the firmware
  ([design-platforms.md](design-platforms.md#invariants), PL2), so the
  driver can neither power-cycle the card nor move its signalling. A card
  switched to 1.8 V stays there across CMD0, and only a power cycle
  returns it to 3.3 V (Physical Layer Figure 3-16, p.22). The
  controller's 1.8 V signalling enable in host control 2 is the only
  trace of such a switch the driver can read, and a reset for all clears
  it (Host Controller p.53), so the start sequence reads it
  before its reset and refuses, with one line saying the card needs a
  power cycle, a controller whose enable is set. A card left at 1.8 V
  behind a clear enable fails identification or its transfers with
  timeouts or CRC errors, and the refusal's line says the same. Whether
  the firmware ever leaves either is *to be settled by the board
  probe*.
* A 4-bit bus at default speed, at most 25 MHz (`SD_SDR12_MAX`,
  `mmcreg.h:531`). A card whose SCR does not offer the 4-bit bus is
  refused, so every path the driver runs is one its suites run. High
  speed is not offered; when it is, it needs both the host's capability,
  the capabilities register's high-speed bit (`SDHCI_CAN_DO_HISPD`,
  `sdhci.h:284`), as FreeBSD derives it (`sdhci.c:974-975`;
  `mmc.c:1536-1537`), and the card's, its SCR's version, command class
  10 and the switch function's answer.
* Cards whose CSD is structure 0, standard capacity, addressed in bytes,
  and structure 1, high and extended capacity, addressed in 512-byte
  blocks, admitted only as *Admitting a card* below
  allows. Any other structure, SDUC's included, is refused.
* One card, the boot medium, present for the machine's life. The tree
  marks the slot's card detect broken (`broken-cd`,
  `bcm2711-rpi-4-b.dts:194`), so the driver never reads the controller's
  card-detect state, and sets host control's card-detect test bits
  (`SDHCI_CTRL_CARD_DET`, `SDHCI_CTRL_FORCE_CARD`, `sdhci.h:172-173`) so
  the controller treats the card as inserted whatever its detect input
  says. Whether that input tracks the card on the Pi 4 is *to be settled
  by the board probe*; with the bits set, the driver does not depend on
  it.

**Registers.** `hw/svd/sdhci/sdhci.svd` describes the controller in
32-bit words, each named for the 8- and 16-bit registers it holds
(offsets, `sdhci.h:102-332`). The controller takes 32-bit accesses
only: a narrower register is changed by reading its word, replacing its
part and writing the word back (facts record, "Register access: width
and spacing", point 1; `bcm2835_sdhci.c:431-563`). Writing the word at
`0x0C`, `cmdtm`, issues the command, so the transfer mode is only ever
written with its command, and `blksizecnt` is written just before it
(points 2 and 3). The device NIF owns `dma_address`, `adma_address` and
`cmdtm`: a programmed-I/O driver never writes the first two, and the
third only through `erx_device:command/2`
([The write path](#data-model)). It owns the stop at block gap and
continue requests in `control0` always, and while an ADMA2 transfer is
in flight `blksizecnt` and the transfer's end in `interrupt` and
`irpt_mask` too
([design-device-dma.md](design-device-dma.md#register-ownership)). The
driver keeps the version 3.00 register set on a later controller: host
version 4 enable and preset value enable stay clear, as the reset for
all leaves them (Host Controller p.96-100), so `0x00` stays the SDMA
address and `0x06` the 16-bit block count.

Two register writes that reach this controller family within two card
clock periods of each other can lose the first; the data port is exempt
(point 4). The driver takes the simplest rule the three projects of the
facts record use, U-Boot's: at least 6 us between any two writes other
than to `data`, at every clock, which is two periods of the 400 kHz
identification clock and a microsecond. One function,
`erx_blk_sd_regs:spaced/2`, makes every such write: it waits, spinning
on Erlang's monotonic clock, until 6 us have passed since the last write
it made, makes the one write the fun it is given makes, and returns the
time of this one in the register handle that the device process and
`erx_blk_write` pass along. `erx_blk_sd_regs:write/3` is `spaced/2`
around `erx_device:write/3`, and `erx_blk_write` passes it a fun around
`erx_device:command/2`, so the command is spaced like every other write
and named in `erx_blk_write` alone (U4). Whether the spacing is needed
above 400 kHz, where a shorter rule would save a few microseconds a
block, is *to be settled by the board probe* and measured by
`tools/erx bench blk`.

**The functional core.** Three pure parts, built and tested on the host:

* `erx_blk_sd_card`, the card: its identification as a state machine,
  `step(State, Event) -> {State, Actions}`, whose events are a response,
  a command timeout or an error and whose actions are the next step to
  issue, a line reset, a wait, a clock or bus change, the identified card
  or a refusal; and the parsers of what the card sends: R1 (card
  status), R2 (CID and CSD, 136 bits), R3 (OCR), R6 (relative card
  address), R7 (interface condition), CSD structures 0 and 1, the SCR,
  the 64-byte SD status, and the extension registers' General
  Information and Performance Enhancement register set. The controller
  stores a 136-bit response without its CRC, so its four response words
  hold the response's bits 127 to 8 in their bits 119 to 0, and the R2
  parser shifts them one byte before reading any field, as FreeBSD does
  (`sdhci.c:1899-1912`; facts record, "Issuing a command", step 8).
* `erx_blk_sd_host`, the controller: the decode of the `interrupt` word
  into a closed set of events (command complete, buffer read ready,
  buffer write ready, transfer complete, and each error bit), the
  divider, and one request's transfer as a state machine over those
  events.
* `erx_blk_write`'s SD builders, which make plans: an opaque `sd_plan()`
  holds one command's argument, its `cmdtm` word, its `blksizecnt`, its
  response type and its data phase, and only the builders make one.
  `sd_plan/1` admits an identification step only if the SD table lists
  its command and the step's data agrees with its row; the argument rule
  fixes CMD16's argument to 512 and lets CMD49 make only the cache rule's
  two one-byte writes, Flush Cache (byte 261) to 1 and Cache Enable (byte
  260) to 0, with MIO and the mask clear and the rest of the block zero.
  `sd_read_plan/3`, `sd_write_plan/3` and `sd_status_plan/1` are the only
  builders of CMD17 and CMD18, CMD24 and CMD25, and CMD13. `sd_issue/2`
  issues a plan and nothing else; `sd_feed/3` writes block `Index` of a
  write plan's own checked bytes to the data port, a sub-binary of the
  plan's bytes in one `erx_device:write_fifo/3`, and refuses an index
  outside the plan; and `sd_shape/1` gives the device process the
  plan's response and data phase, so the count it transfers is the
  plan's, never one it computes.

`erx_blk_sd` is the effect layer around them: register reads and writes,
the interrupt messages and the deadlines' timers.

**Issuing a command.** `erx_blk_write` issues every command the same way
(facts record, "Issuing a command"): it reads `present` and refuses with
`{device, inhibit}` when command inhibit is still set after 10 ms, or data inhibit for a
command that uses the data lines or answers with busy (`SDHCI_CMD_INHIBIT`,
`SDHCI_DAT_INHIBIT`, `sdhci.h:148-149`); it writes `interrupt`'s
one-to-clear bits, so no status an earlier command left before the
issue reaches this command (one it raises later still can, which no
source or probe has shown); for a data command it writes `blksizecnt`; it writes `arg`;
and it issues the `cmdtm` word with
`erx_device:command/2`: the transfer mode (block count enabled, multiple
blocks and Auto CMD12 for more than one block, the direction, DMA off)
and the command (index, response type, CRC and index checks as the type
requires, data present). The device process then gives each
`interrupt` word to the command's wait, `erx_blk_sd_host:command/1`,
which keeps two tracks as FreeBSD keeps `cmd_done` and `data_done`
(`sdhci.c:1878, 1921-1923, 2047, 2057-2059`): command complete, at
which the response is read; and the data track, transfer complete for
a command that answers with busy, such as CMD7, or a buffer event for
each data block, one for identification's commands and up to 511 for
the SDIO host's block-mode CMD53
([design-wifi.md](design-wifi.md#one-controller-core)), and then transfer
complete. The tracks advance in either
order, since a controller may raise transfer complete before command
complete (`sdhci.c:2026-2033`), and the command is answered once both
are done. An error bit fails the command before the rest of its word
acts, data error bits included where FreeBSD ignores them for a command
with neither data nor busy; that command's other data events are not
its own and are ignored, as FreeBSD ignores them (`sdhci.c:2242-2249`); any
other event out of its track's order fails the command, a buffer event
of a busy command included (`sdhci.c:2254-2260`). The FreeBSD sources
cited are those of [References](#references), whose BCM2711
configuration carries no quirk (`bcm2835_sdhci.c:129-135`).

**The start sequence.** Every start and every restart runs it whole:

1. The device record, `erx_device:open/1` and `erx_irq_line:attach/2`
   on the record's line, which on the Pi 4 is shared and so joins the
   line's owner ([below](#the-sd-host-controller)); `control2` read and
   a set 1.8 V signalling enable refused. Then `present` is polled, for
   at most 1 s, until DAT0 reads high (`present` bit 20, Host Controller
   p.53-57): a card still programming holds DAT0 low (Physical Layer
   p.51), and the CMD0 below ends its programming and may destroy
   the data. A DAT0 still low after 1 s is past every bound the
   specification gives a card's busy; the start goes on and its line
   says so.
2. The controller's reset for all (`SDHCI_RESET_ALL`, `sdhci.h:200-201`),
   polled until the bit clears, for at most 100 ms (facts record,
   "Reset"). The reset also turns the controller's bus power and card
   clock off (the same section). A version below 3.00 in `slotisr_ver` is
   refused, and the base clock is read from `capabilities` (below).
3. Power: power control cleared, 3.3 V selected (`SDHCI_POWER_330`,
   `sdhci.h:179`), then written again with bus power on, which must read
   back as on, then a wait of 1 ms (facts record, "Power and signalling
   voltage"; FreeBSD's waits, `mmc.c:659-684`). A 1-bit bus at normal
   speed and the card-detect test bits in `control0`; the card clock at
   400 kHz, never below the SoC's 200 kHz floor (facts record, "Quirks of
   the BCM2711 integration"), set as the controller's clock below
   describes, then a wait of 2 ms before the first command; the data
   timeout counter at `0xE`, its largest valid value, 2^27 periods of
   the timeout clock, since `0xF` is reserved (Host Controller
   p.73); and one mask of every normal and error status written to both
   `irpt_mask` and `irpt_en` (facts record, "Interrupts"): the statuses
   the transfer acts on, command complete, the buffer events, transfer
   complete and every error. Block gap, DMA and card insertion and removal
   stay disabled, since the driver arms no DMA and forces the card present,
   and card interrupt, INT_A to INT_C and re-tuning follow their sources
   and cannot be cleared (Host Controller 2.2.18, p.76-81).
4. The card's identification, in FreeBSD's order (`mmc.c:2052-2108`):
   CMD0, then a wait of 1 ms (`mmc.c:563-585`); CMD8 with `0x1AA`, supply
   2.7 to 3.6 V and check pattern `0xAA` (`mmc.c:642-656`; Physical
   Layer 4.3.13, p.90), where an R7 that echoes the argument marks a
   card that may be high capacity, a command timeout a card that is
   standard capacity (*The expected timeout* below),
   and any other answer a refusal; ACMD41, as CMD55 with argument 0 then
   ACMD41, with argument 0, which asks the card's voltage window without
   starting its initialisation (Physical Layer 4.2.3.1, p.45), and a
   window without 3.2 to 3.4 V (`MMC_OCR_320_330`, `MMC_OCR_330_340`,
   `mmcreg.h:638-639`) refused; CMD0 and CMD8 again; then ACMD41
   offering 3.2 to 3.4 V and, after an echoed CMD8, high capacity
   (`MMC_OCR_CCS`, `mmcreg.h:649`), repeated every 10 ms until the
   answer's busy bit says ready (`MMC_OCR_CARD_BUSY`, `mmcreg.h:650`),
   for at most FreeBSD's 1000 tries (`mmc.c:598-607`), above the
   specification's 1 s for a card's initialisation (Physical Layer
   4.2.3, p.43). The answer's capacity bit, valid once the busy bit is
   set (p.45), chooses the addressing. ACMD41's argument leaves XPC
   clear, so an extended-capacity card limits itself to 0.36 W and may
   report speed class 0 (p.45); the driver asks no more of it.
5. CMD2, whose CID goes only to `info/0`'s detail; CMD3, whose R6 gives
   the card's address; CMD9, whose CSD the card's admission below reads
   with the OCR; CMD7, selecting the card, whose R1 must not say the card
   is locked (bit 25, Physical Layer Table 4-42, p.120-122), since the
   driver offers no CMD42 to unlock it; CMD16 with 512 on a
   standard-capacity card (`mmc.c:1918`; Physical Layer 4.3.2, p.52);
   ACMD51, the 8-byte SCR, read through the data port; and ACMD6 with
   argument 2, the 4-bit bus, then the 4-bit bit in `control0` (facts
   record, "Card initialisation", steps 14 and 17), and the card clock at
   default speed, at most 25 MHz.
6. The card's cache turned off, as *The card's cache* below
   describes.
7. One line in the log: the card's type, capacity, bus width and clock.

The sequence begins with CMD0 whatever an earlier stage left, as
FreeBSD's discovery does (`mmc.c:2052`), so it is the same whether the
firmware, an earlier device process or nothing touched the card. CMD0
returns a card to the idle state from every state but the inactive one
(Physical Layer p.41; Figure 4-1, p.42), a card left selected or
in the middle of a transfer included, which the recovery test on the
model checks. A card in the inactive state, where a supply outside its
range puts it, ignores CMD0 until it is power-cycled, which the driver
cannot do, so it fails identification and stays refused. A refusal at
any step ends the start with one line and no device process: `init/1`
returns `ignore`, so the boot goes on, as with a virtio device that
fails its start.

**The expected timeout.** A card of the Physical Layer's version 1.x
does not know CMD8 and does not answer it, and neither does a card that
does not take the offered supply (Physical Layer 4.3.13, p.90), so a
command timeout on CMD8 is the one timeout in the protocol that is an
answer, not a failure. It is a transition of `erx_blk_sd_card` like any
other: in the state that issued CMD8, the event `timeout` returns the
actions `{reset, cmd}`, `{reset, dat}` and the next step, CMD55 of the
inquiry ACMD41. The controller needs the resets: a command timeout is
a response error (Host Controller p.30), and from version 4.10
the controller holds command inhibit set after one until its software
reset for the command line (p.28), so the next command could not issue.
The device process performs each reset as it performs the reset for
all, the bit set in `control1` and polled until it clears for at most
100 ms (`SDHCI_RESET_CMD`, `SDHCI_RESET_DATA`, `sdhci.h:202-203`;
`sdhci.c:1294-1306`), command line first, then data line, as FreeBSD
resets both after every command error (`sdhci.c:1892-1893`) and the
specification's recovery orders them (Host Controller 3.10.1,
p.184-186). A card that did not know CMD8 reports it as an illegal
command in the next R1, CMD55's, since that bit belongs to the previous
command (Physical Layer 4.6.1, p.95; Table 4-42's clear condition B,
p.120), so that one R1's illegal-command bit is not an error. Every
other timeout, CMD8's in any other state and every timeout outside
identification, is an error that fails the start or the request as
[Failure](#the-sd-host-controller) below describes; a reset that does
not clear within its bound fails the start.

**Admitting a card.** The OCR's capacity bit chooses the addressing and
the CSD gives the capacity, so the card's admission, a pure function of
the two, requires that they agree and that the capacity it reports is
one the addressing reaches:

* structure 0 with the capacity bit clear, standard capacity addressed in
  bytes, and structure 1 with it set, addressed in 512-byte blocks;
  either other pairing is refused;
* on structure 0, `READ_BL_LEN` of 9, 10 or 11, the only block lengths
  the specification defines (Physical Layer Table 5-8, p.228), and the
  capacity `(C_SIZE + 1) * 2^(C_SIZE_MULT + 2) * 2^READ_BL_LEN` bytes
  (p.229);
* on structure 1, `READ_BL_LEN` of 9, which the structure fixes, and the
  capacity `(C_SIZE + 1) * 512 KiB` from the 22-bit `C_SIZE` of bits 69
  to 48 (Physical Layer 5.3.3, p.233-235).

These bounds are what make every address the driver sends fit the
command's 32-bit argument, so no other check is needed: structure 0's
largest coded capacity is 4096 * 512 * 2048 bytes, 4 GiB, so its last
sector's byte address is below 2^32, and structure 1's is 2^22 * 1024
sectors, 2^32, so its last sector's number is below 2^32. Every capacity
the rule admits is a whole number of 512-byte sectors, since each block
length is a multiple of 512. `info/0` reports the capacity in sectors,
`(capacity in bytes) / 512`.

**The card's cache.** A card may keep written data in a volatile cache,
which is off until a host turns it on (Physical Layer 3.12, p.30;
4.17, p.179; Table 5-30's default for byte 260, p.269), and the specification does not say whether CMD0 or a
power cycle turns it off. The start therefore establishes it itself, on
every start: after the 4-bit bus, ACMD13 reads the 64-byte SD status,
whose bit 330 says the card supports a cache (Physical Layer 4.10.2.14,
Table 4.10.2-2, p.133), and the SCR's bit 34 says whether it takes CMD48
and CMD49, the reads and writes of its extension registers (Table 5-23,
p.245). A card with neither has no cache the driver can reach, and the
start goes on. A card with the cache bit set must take CMD48 and CMD49,
and a card without them is refused. On a card with both, CMD48 reads the
General Information at function 0, page 0 (Physical Layer 5.7.3,
p.256-257; the command, 5.7.2.1, p.247), whose list of extensions,
parsed within the length its header gives and at most 1024 bytes, names
the Performance Enhancement function by its standard function code
`0002h` (Table 5-27, p.261) and its register set's address. CMD48 then
reads that register set, whose byte 260 holds Cache Enable in bit 0
(Table 5-30, p.268-269). With the bit set, the start writes Flush Cache,
byte 261 bit 0, with CMD49 (5.7.2.2, p.249), waits for DAT0 to rise,
reads byte 261 with CMD48 until the card clears the bit, for at most the
1 s the specification gives a flush (4.17, p.179; Table 5-30, byte 261,
p.269), writes Cache Enable
0 with CMD49, and reads byte 260 back: a card whose cache still reads
enabled is refused. A General Information that names no Performance
Enhancement function, or that does not parse, is refused on a card whose
cache bit is set. So every card the driver writes to has its cache off,
whatever an earlier system did, and a write the card has finished
programming is on the medium.

**The controller's clock.** The tree gives EMMC2 the SoC clock manager's
EMMC2 clock, `<&clocks BCM2711_CLOCK_EMMC2>`, with no frequency
(`bcm2711.dtsi:426-432`), and the firmware, which sets the rate, is
reached only by the kernel (PL2). The projects disagree on the divider's
input (facts record, "Clocks"): Linux takes the clock framework's rate,
U-Boot the firmware's, and FreeBSD, for EMMC2, the base-clock field of
the capabilities register, since the firmware rate it asks for
(`bcm2835_sdhci.c:244-257`) goes only into a capability word its SDHCI
core reads under `SDHCI_QUIRK_MISSING_CAPS`, which EMMC2's configuration
does not set (`bcm2835_sdhci.c:129-135, 312-318`; `sdhci.c:886-916`).
The device process takes FreeBSD's one source, bits 15 to 8 of
`capabilities` in MHz (`SDHCI_CLOCK_V3_BASE_MASK`, `sdhci.h:278`), read
at every start. A field of zero means the platform supplies the rate by
another means (Host Controller p.110), and the device process
then takes the `clock` of the SD unit's entry in the platform record,
as the UART entries carry one, and refuses the controller if the entry
has none, rather than guess as FreeBSD does (`sdhci.c:922-927`). Whether
the field is right is *to be settled by the board probe*: the probe
reads a fixed number of blocks at the 400 kHz identification clock on a
1-bit bus, where the time on the bus dominates, times them with the
generic timer, and compares the time with the one the field predicts. If
they disagree, the entry carries a `clock`, which the device process
then takes in place of the field. The divider is SDHCI 3.00's 10-bit
divided clock: the base clock itself when the target is at least the
base, otherwise the smallest even divisor up to 2046 whose quotient is
at most the target, written as half the divisor, its low 8 bits in bits
15 to 8 of the clock control and its high 2 bits in bits 7 and 6
(`sdhci.c:463-484`; `sdhci.h:186-190`; Host Controller p.68-69).
A clock change stops the card clock, writes the divider, enables the
internal clock, polls it stable for at most the 150 ms the
specification gives the loop (Host Controller 3.2.1, p.153-154; 3.2.3,
p.155), and starts the card clock (facts record, "Clocks";
`sdhci.c:487-497`).

**Reads and writes.** The device process runs one request at a time. A
read is CMD17 for one sector and CMD18 for more; a write is CMD24 or
CMD25; the argument is the sector, times 512 on a standard-capacity card,
and Auto CMD12 ends a transfer of more than one block, as FreeBSD builds
the transfer mode (`sdhci.c:1730-1743`) on a controller whose
configuration has none of the quirks that turn Auto CMD12 off
(`bcm2835_sdhci.c:129-135`). The R1 errors are the bits the
specification types as errors: 31 to 26, 24 to 19, 16, 15 and 3
(Physical Layer Table 4-42, p.120-122). At command complete the device
process checks the R1; at each buffer-ready event it moves one block,
128 words with the first byte in the low byte of the first word, through
`data` (facts record, "PIO data transfer") in one FIFO run
([design-runtime.md](design-runtime.md#the-device-nif)): a read appends
the block to the request's one binary with `erx_device:read_fifo/4`, which
is the request's answer when its transfer completes, and a write is
`sd_feed/3`'s one `write_fifo/3`; at transfer complete the data
phase is done, and on a transfer of more than one block the device
process checks the R1 of Auto CMD12, which the controller leaves in
`resp3` (Host Controller p.48). A read by CMD18 that ends at the
card's last sector may report out of range there, which the host is to
ignore (Physical Layer 4.3.3, p.52), so that bit alone, on that read
alone, is not an error. FreeBSD finishes a data command and a command
with busy alike at transfer complete (`sdhci.c:1932, 2243, 2326-2331`),
so a write's transfer complete follows the card's release of busy, the
end of its programming (Physical Layer p.51; Host Controller
p.57, p.79). A write then issues CMD13, which the controller takes
while the data lines are busy (Host Controller p.58), and answers `ok`
only if its R1 has no error bit and the card is in the transfer state
and ready for data (`mmcreg.h:145, 155`; Physical Layer p.54),
so an error the card reports after programming fails that write and not
the next request; FreeBSD answers at transfer complete
(`mmcsd.c:1162-1233`). A flush is the same CMD13 alone: every write
before it has already waited for its programming, and the start turned
the card's cache off (*The card's cache* above), so a programmed write
is durable. FreeBSD turns a cache on only on eMMC cards, never on SD
(`mmcsd.c:304-318, 1510-1531`), and the driver turns none on.

**Why the cache stays off.** The SD Association reaches A2's figures "by
using functions of Command Queuing and Cache", and only "the
combination of A2 supported host and A2 supported card"
([Application Performance Class](https://www.sdcard.org/developers/sd-standard-overview/application-performance-class/),
quoted through the writable file system survey of 2026-11-27); the
device process serves one request at a time, with no command queue, so
no measurement shows what the cache alone would give, and with it off a
flush stays one CMD13. Turning it on would change two steps and nothing
above the transport: the start would write Cache Enable 1, and a flush
would write Flush Cache with CMD49 and read byte 261 with CMD48 until
the card clears it, within the specification's 1 s, before it answers.
The contract already makes an answered write durable only at an answered
flush, as virtio's write-back cache requires (virtio 1.2, 5.2.5), and
every client flushes for durability, so a client sees the same device
model either way. Linux differs here: since a 2021 change to its MMC
core, Ulf Hansson's "mmc: core: Add support for cache ctrl for SD
cards", it sets Cache Enable at card start on a card that supports the
SD cache and flushes it with Flush Cache
([the patch thread](https://lore.kernel.org/all/20210506145829.198823-3-ulf.hansson@linaro.org/T/),
cover letters and replies only, read on 2026-11-27; the first release
carrying it unverified). erXos and FreeBSD keep it off. Whether the
cache pays is the card profile's to measure
([todo-performance.md](todo-performance.md)), and the measurement
decides between the two.

**The allocation unit.** The SD status that ACMD13 reads for the cache
also carries AU_SIZE, four bits from bit 428, which FreeBSD decodes
(`mmc.c:1325`) and turns into a unit of `16 << AU_SIZE` sectors when the
field is not zero (`mmc.c:1735-1737`): 16 KiB for 1 up to 4 MiB for 9.
The specification's table (Physical Layer Simplified Specification 9.10,
Table 4-47, p. 128) agrees for 1h to 9h, leaves 0h not defined, and
gives Ah to Fh as 8, 12, 16, 24, 32 and 64 MB, which no shift gives,
since 12 and 24 MB are not powers of two; Table 4-48 allows those only
on cards above 32 GB. The driver decodes 1h to Fh by that table and
takes 0h as `unknown`. The value sizes only the largest discard, below, so a wrong
one costs speed and no data; nothing else reads it, and the file system
sizes nothing to the card
([design-f2fs.md](design-f2fs.md#formatting-a-volume)). How many units
a card keeps open no register says; the card profile measures it
([todo-performance.md](todo-performance.md)).

**Discards.** A high-capacity card whose CSD lists command class 5, bit
5 of the CCC field in bits 95 to 84 (`mmc.c:1236`), takes a discard as
FreeBSD issues one (`mmcsd.c:1237-1360`): CMD32 with the first sector,
CMD33 with the last, one below the end (`mmcsd.c:1307, 1332`), and CMD38
with argument 0, erase (`mmcreg.h:275-276`), answered with busy
(`mmcsd.c:1345-1347`), so its transfer complete follows the end of the
erase, as a write's follows programming; then CMD13, as after a write.
The driver issues the erase form alone, never the secure forms
(`mmcreg.h:280-282`), and treats no form as another: what each
promises is the specification's, which was not read here.
`erx_blk_write`'s SD discard function alone builds the three commands,
after the trial check. `discard` in `info/0` is the allocation unit, or
8192 sectors when it is `unknown`, so one request erases at most one
unit, as FreeBSD's largest delete is one erase sector (`mmcsd.c:546`). A
block-addressed card erases any whole sectors (Linux's documentation:
for SD, "erase_size" is "512 if the card is block-addressed",
`mmc-dev-attrs.rst` l.47-52), so the driver does not round a range to
unit boundaries as FreeBSD does (`mmcsd.c:1265-1271`); the file system
above discards whole sections. A
standard-capacity card, whose erase granularity its CSD gives
(`mmc.c:1221`) and the driver does not read, and a card without class 5
report `discard => none`. What an erased sector then reads is the card's
concern: the contract promises a client nothing about it. Whether the
card's own discard argument would be faster than erase is unverified,
and so is whether every card erases a 4 MiB unit within a discard's
issue allowance, 18 s ([Data model](#data-model)), which is erXos's
policy and not the card's bound. The card's own bound is Equation (9)
of the Physical Layer: ERASE_TIMEOUT / ERASE_SIZE x the units erased +
ERASE_OFFSET, at least 1 s, plus 250 ms for each partly erased unit
(4.14.4, p.172), from the SD status the start already reads (4.10.2.5
to 4.10.2.7, pp.128-129); ERASE_TIMEOUT reaches 63 s, so one unit's
erase may exceed even the answer bound, and a card that reports
ERASE_SIZE 0 gives no bound at all. The driver does not decode these
fields yet ([todo-drivers.md](todo-drivers.md)); the board probe records
them with the time one unit's erase takes. A card past the bound fails
the request as any missed bound does.

**eMMC.** The driver admits SD cards alone. An eMMC device's erase
group, cache and TRIM, and the devices known to corrupt data on TRIM,
wait for a supported board that has one
([todo-storage.md](todo-storage.md)).

**Deadlines and interrupts.** A request keeps the deadlines the
contract gives it ([Data model](#data-model)) with one
timer. Each command of the start sequence and its data has a deadline
of 1 s, above the 100 ms the specification gives a read and the 500 ms
taken for a card's busy (Physical Layer 4.6.2.1, 4.6.2.2, p.95-96); the
cache flush its 1 s (4.17, p.179); and ACMD41's loop its count. An
interrupt is handled as on virtio: the device process reads `interrupt`
once; a word of zero or of all ones is not this controller's (facts
record, "Interrupts"), and it answers the line as done with nothing
handed on; otherwise it writes back the bits of the word that are
cleared by writing ones (`erx_blk_sd_host:ack_mask/0`, every
one-to-clear field of INTERRUPT in the SVD source), acknowledges with
`erx_irq_line:ack/1` and hands the word to the transfer's state
machine. An event with no request in flight is dropped.

**The SD controller's line.** On the Raspberry Pi 4, EMMC2 shares its
interrupt line with the SoC's legacy SD controller, `&sdhci`
(`bcm2711.dtsi:429, 1147-1149`), so by the unit rule the two are one
unit, given whole to the storage domain
([design-shared-devices.md](design-shared-devices.md#the-unit-rule)),
and the record marks the line shared. The device process attaches through
the line's owner, `erx_irq_line`, of which it is the one member, as every
driver on a shared line does
([design-shared-devices.md](design-shared-devices.md#lines-inside-a-domain)).
The legacy controller's driver, the SDIO host `erx_sdio_host`, which
serves the WiFi card to the WiFi domain, never joins the line: it holds
the controller's signal enable, `irpt_en`, at zero and polls, so the
legacy controller never raises the line and no round waits on a WiFi
transfer
([design-wifi.md](design-wifi.md#transactions-and-the-card-interrupt-are-polled)).
`erx_blk_sup` starts the owner before the device process, `rest_for_one`,
from `erx_irq_line:owners/1` over the records, and the SDIO host's
supervisor after them as a `temporary` child, so the SDIO host's end
never ends the storage domain and, since it never signalled, leaves
nothing on the line. A delivery is a hint to look, and the device
process answers a round whose `interrupt` is empty done.

**Failure.** Outside the expected timeout above, any error bit in
`interrupt`, an error bit in an R1, an inhibit that does not clear, a
card not ready after a write, a missed answer bound or step deadline
or a response that disagrees answers the request in flight
`{error, {device, Detail}}`, and every request in the backlog the same;
the device process ends with one line naming the step and the bits.
`erx_blk_sup` restarts nothing, so its end ends the storage domain, and
the domain service restarts the domain within its row's intensity
([Read-write storage](#read-write-storage)),
whose new device process runs the start sequence: it waits for a card
still programming, its reset for all brings the controller back from
whatever state the error left, its CMD0 returns the card to idle, and
the volume mounts `/data` afresh. FreeBSD and Linux reset the
controller's command and data lines in place after an operational error
(`sdhci.c:1892-1893, 2052-2053`; facts record, "Error recovery"); the
driver does not, because the start sequence covers every state those
resets cover and more, so there is one recovery path for errors and no
recovery state. Its cost is the storage domain's restart and a card
identification, at worst the ACMD41 bound, after an error a healthy
card makes rarely. A write that fails leaves its sectors unknown, as an
unacknowledged write does for the file system above.

#### The board probe

Before the board pass counts, the probe reads and records, with no
command sent to the card, the items the facts record leaves to the board
("What only the board can settle"): the host controller version and both
capabilities words (base clock, timeout clock, voltages, high speed,
SDMA, ADMA2, 64-bit, UHS); the state the firmware leaves in power
control, clock control, host control 1 and 2 and present state, the
1.8 V signalling enable and DAT0's level above all; and whether present
state's card-inserted bits follow the card. It then reads the card's
Performance Enhancement register set as the firmware left it and again
after a CMD0, recording whether Cache Enable is set in either; issues
CMD8 offering a supply the card does not take (Physical Layer 4.3.13,
p.90), so that it times out, and records command inhibit before and
after the software reset for the command line; runs the start sequence
on the card as the firmware left it, and again after a restart in the
middle of a write; times the slow read that settles the base clock; and
runs the card at 25 MHz with the 6 us spacing and once without it,
verifying every block read against what was written; and records whether
anything else answers inside EMMC2's 4 KiB page. The SoC's core clock,
the firmware's expander calls and the `dma-ranges` the firmware passes
are recorded for DMA (the root prints the range it read, [design-device-tree.md](design-device-tree.md#facts-into-records)) and for a driver that would power-cycle
the card, which this one never does. The probe's results go into the
board pass's research record, and a result that contradicts this
section is a change to it before the board pass counts.

#### The Raspberry Pi 5's controller

The Pi 5's microSD slot is on `sdio1`, an SDHCI controller of
Broadcom's set-top family (`brcm,bcm2712-sdhci`), and `erx_blk_sd`
drives it as it drives EMMC2, with everything above unchanged: 3.3 V
signalling, a 4-bit bus at default speed, one card present for the
machine's life, programmed I/O first and ADMA2 when the tree the
firmware hands over gives the controller a DMA range. What differs is
data in the platform record
([facts record F6](research-pi5-board-tree.md#f6-the-microsd-slot)):

* **Registers.** The record's window is the standard register block,
  `0x260` bytes at `0x10_00fff000`, which `hw/svd/sdhci/sdhci.svd`
  describes. Broadcom's own configuration block at `0x10_00fff400` is
  not in the record: Linux writes it for modes that need tuning, for
  eMMC and for command queueing, none of which this driver uses, and to
  select the SD pin set, which the firmware leaves selected when it
  boots from this card; the board probe reads that selection, and a
  board that shows otherwise adds the write with its test. The 32-bit
  access rule and the 6 us spacing above are kept, since no source read
  says the BCM2712's controller lifts them.
* **Clock.** A fixed 200 MHz clock, which the tree gives the controller.
  The platform record's SD entry carries it as its `clock`, which the
  device process takes in place of the capabilities field, and the board
  probe's timed slow read checks it, as on the Pi 4.
* **Line.** SPI 273, level, the controller's own, so the device process
  binds it directly and no line owner starts.
* **Card power, signalling and detect.** The card's 3.3 V supply is
  enabled by line 4 of the always-on GPIO bank `gio_aon` (high on), its
  I/O level is 1.8 V while line 3 is high and 3.3 V while it is low, and
  its card detect is line 5 (low when a card is in). Unlike the Pi 4's
  expander lines, these are registers a domain can reach, but this
  driver needs none of them: it never power-cycles the card, never
  changes its signalling and never reads card detect, setting the
  card-detect test bits as on the Pi 4. So no row of the pin table names
  the bank's lines, the bank is in no controller entry and no unit
  ([design-pinctrl.md](design-pinctrl.md#placement-and-boot-order)), and
  the start's refusal of a card left at 1.8 V stays.
* **When the bank is needed.** A power cycle is the one way back from
  1.8 V signalling (Physical Layer Figure 3-16, p.22), so if the board
  probe finds that the firmware leaves the card at 1.8 V, or when UHS-I
  modes or removable cards are wanted, the start gains a power cycle and
  the lines an owner: lines 3 and 4 become rows of the Pi 5's pin table
  owned by the SD controller, with a state for each arrangement of power
  and signalling level, which the storage domain's driver selects by
  name through its `pins` grant
  ([design-pinctrl.md](design-pinctrl.md#states-at-run-time)). A state
  stays until the driver selects another, so the driver's start selects
  the arrangement it needs, and a restart of the pin driver moves
  neither line. The grant comes with the domain's ready answer, so the
  driver's start of the controller then runs after it, from the row's
  `-eval`, and the block device serves no request before the first
  select answers `ok`. With those rows the bank itself, `gio_aon`, one 64-byte
  block, joins the always-on pin controller's entry and so its unit,
  which the system domain holds, its register layout taken into a facts
  record with that change.

The Pi 5's board probe runs the Pi 4's above on `sdio1` and also
records the levels of lines 3, 4 and 5 and the SD pin selection as the
firmware leaves them.

### Reading EROFS images

The EROFS reader, `erx_erofs`, is Erlang, preloaded in the runtime image
beside `prim_file`, so every domain has it and reads code from an EROFS
image as early as from its release slice, without a release having to
carry it. `erx_path` resolves a path to an EROFS mount, an entry whose
provider is `{erofs, Image}`, where `Image` is the handle of the image
the mount opened in `erx_verity`, with the reader answering its walks and
link reads; the reader then serves the operation of the resolver's last
action in the calling process, as `erx_file_remote` serves a grant
([design-files.md](design-files.md#erlang-clients-prim_file-and-erx_file_remote)),
so a slow read delays only its caller and reads of one image run in
parallel.

1. **Mounting.** `erx_ns`'s process walks the file's path through the
   domain's grant to one fid of its own and opens it for reading
   ([design-files.md](design-files.md#building-binding-and-mounting)), and
   the runtime opens the image inside the hash-checking reader,
   `erx_verity`, with that fid and the layout: the image's offset and
   length and its tree's offset, length, salt and root hash, which
   `erx_ns`'s process takes itself and never from the mount's caller
   (E1): from the app's record, filled by the file check, for `/app`
   ([design-packaging.md](design-packaging.md#an-apps-session)), or, for
   the shell's `mount` of a file of `/apps`, from the header the `apps`
   tree served. The reader reads block 0 through it. It checks the superblock's magic, its
   4 KiB block size, and its incompatible feature bits, and refuses an
   image that declares compression as `compressed images are not
   supported` and one with another feature it does not implement, naming
   the bits; with the
   superblock-checksum feature it checks the CRC-32C with the primitive.
   It implements compact and extended inodes, the plain and inline data
   layouts, directories, symbolic links and no compression, the layouts
   the packer's options produce.
2. **Walking.** For each name it reads the directory's inode, then its
   blocks: each block holds directory entries sorted by name, so a binary
   search over the blocks' first names and then within the block finds
   the name in O(log b) block reads for a directory of b blocks. A walk is
   a loop over the path's names, at most 256, and recurses nowhere; a
   symbolic link ends it, and the client resolves the link's text through
   its own namespace, as for every provider
   ([design-files.md](design-files.md#resolving-a-path)). On a package
   mount a link inode answers `enotsup` instead, since a package holds
   no links ([design-packaging.md](design-packaging.md#the-package)).
   **Listing.** A directory's listing, `erx_erofs:read_dir/2`, is one
   pass over its blocks: each entry's name, inode number and file type
   as the entry gives them. Listing a directory of b blocks costs 1 + b
   block reads for a compact inode and 2 + b for an extended one, whose
   head is read again whole, whatever its entry count; no entry's inode
   is read. A listing checks what it answers: an entry's inode number
   must lie inside the image and its type be one the format names, or
   the listing fails with `eio`. Nothing compares a listed type with the
   inode's, which a walk and a stat answer, and a file of a type the
   tree does not serve is listed and answers `enotsup` only when it is
   reached. The tree over a mount, `erx_erofs_tree`, builds its entries
   from that pass. Its open of a directory reads the inode once more,
   for the type the open checks, so it costs 2 + b for a compact inode;
   only an operation answering a file's stat and its listing together
   would save that read. A counting test in the media tree's suite
   holds both figures for a compact directory of three blocks.
3. **Reading.** A file's data blocks come from `erx_verity:read(Image,
   Block, Count)`, at most 16 blocks a call, as binaries in the domain's
   memory that matched the tree (E1). `erx_verity` is Erlang running in
   the calling process: it answers from its cache when it holds every
   block it needs, checked; otherwise it asks only for what the cache
   lacks, one run a level: on the data level the blocks from the first it
   lacks to the last, and on each level of the tree above them the run
   of blocks that holds that run's hashes, up to the first level whose
   needed blocks it holds. Over a mount's fid each run is one positioned
   read, at most 16 blocks (`p9_io_max`), all of a read's runs in one
   exchange with the file's server; over the `system` window each block
   is one request, the window's transfer on virtio being one block. It
   waits for the replies, which arrive as messages, and hands the runs to
   its pure check, `check/3`, level by level from the top down, with the
   SHA-256 built-ins
   ([design-runtime.md](design-runtime.md#per-byte-primitives)): each
   block against its hash in the block above it, which a run above it
   checked or the cache holds, and the top block against the root hash.
   A block whose parent is neither fails the read, so a run left out
   can fail a read but never pass one. Only once every block read
   matched does it keep them in its cache, and it returns the data
   blocks, or `{error, eio}`. Only the caller waits, in Erlang, so no scheduler
   blocks and no unchecked byte reaches the reader, the system
   partition's own included ([The `system` tree](#the-system-tree), E1). Whole-file reads
   return the joined binary; positioned reads return the requested range.
   `erx_verity:header/1` is the one read of a mount's fid that no hash
   tree checks: for a `{header, Path}` mount, before any image is open,
   it answers the file's length, from the fid's `getattr`, and its
   first `pkg_header_max` bytes, in one positioned read, bytes that the
   `apps` tree serves only once their SHA-256 is the one it recorded at
   the file check
   ([design-packaging.md](design-packaging.md#invariants) PK3).
4. **Caching.** Every block a read checked, data, metadata and tree
   blocks alike, is kept in a cache of the reading process's own, in its
   process dictionary, so its memory is that process's and it ends with
   the process. It is two generations of 64 blocks
   (`verity_cache_blocks`, 128 blocks or 512 KiB in all, for every image
   the process reads together, so a `system` grant's cache fits its heap
   bound beside 16 replies of 64 KiB), each a map from the image and a source
   block to the block, which is copied on entry to a binary of its own
   4 KiB, so no kept block holds a larger reply alive. A block read
   enters the current generation; when that is full, the older
   generation is dropped and the current one becomes the older; a block
   found in the older generation enters the current one again. So the
   blocks reads keep using stay: the tree's upper levels, which every
   miss below them passes through, and the directories and inodes a code
   path's lookups walk again and again, while a large file read once
   passes through. The cache names an image by a reference each open
   makes, never by anything the source sends: a block enters under the
   image and the source block the read asked for, and only after it
   matched its chain to the root hash, so a server can make a read fail
   but never put a block in the cache, and two opens of one image share
   nothing. An image never changes while it is open, so a kept block
   never goes stale and nothing is invalidated; a closed image's blocks
   stay until the bound drops them. The readers that gain are long-lived
   processes: the code server loading an app's modules, and the `system`
   tree's grant process in the storage domain, which reads an inode and
   then its data through the funnel for each 9P read it serves. One cache
   for all of a domain's processes, an ETS table, is not used: every
   reading process would write it, so it would need an eviction protocol
   between them, and any process of the domain could write a block into
   it.

Every structure is decoded by binary matching with checked bounds: an
inode number, an offset or a size that points outside the image, a
directory entry whose name runs past its block, or a name over 255 bytes
fails the operation with `{error, eio}` and a log line naming the image
and the block, inside the reader's own `try`, so a malformed image fails
the operation, not the caller. An image that passed its tree is what the
packer wrote; the checks are there because the reader's fuzz target feeds
it images that did not, and because a drive's EROFS volume reaches the
reader with no tree at all
([design-drives.md](design-drives.md#erofs-unauthenticated)).

Every domain that mounts an image reads and checks its blocks for itself:
N domains over one image hold N copies of the blocks they use and hash
them N times, which is the price of trusting no storage domain with a
package's integrity (ST-R1). The check is the reader's;
the bytes' arrival never was: every block of the medium comes through
the block driver, which runs in the storage domain or in a domain of its
own that serves windows only to storage domains and the slot writer
(PW1), so availability rests on storage whatever path a read takes. No
domain needs a file of the `system` tree to start: every domain's release
lies in the boot image, whose slices the kernel maps, so the boot path
reads no block through the service and nothing the service serves is
needed to reach it.

A block read through the `system` tree costs one connection round trip
to the storage domain's grant, which reads the blocks from its window,
two copies of the blocks (into the grant's lane and out of it at the
client) and the SHA-256 of each block in the client; `erx_verity` asks
for up to 16 blocks a call, so a 64 KiB read pays the round trip once
([Performance](#performance)).

### The `system` tree

Holding the manifest's `system` window is a role, as holding the vault's
partition is, and the domain that holds it is **the storage domain that
serves `system`**, the one name every document gives it. The principals'
storage domain holds it in the default configuration; a configuration
may give it to a storage domain of its own, which then serves nothing
else, so that the kiosk's apps depend on no domain that serves
principals' files. That domain serves the booted slot's system partition
as the **`system` tree**, the service named `system_service`
(`abi/manifest.txt`), through `erx_fs`
([design-files.md](design-files.md#serving-the-erx_fs-behaviour)) with a
read-only backend, `erx_storage_system`, over the EROFS reader.

The partition is one EROFS image followed by its hash tree, in
dm-verity's format as a package's, and the manifest the slot's boot
image holds records the image's length and the tree's offset, length,
salt and root hash, which the update writes with the partition
([System updates](#system-updates)). The domain library, which runs in
the system domain, hands them to the storage domain that serves `system`, and to no other domain, in a boot
record of its own, `-erx_record system_image`, beside the `-erx_record
boot VALUE SLOT` record, whose words, one reader and refusals
[design-fiasco.md](design-fiasco.md#the-booted-slot) defines: a
record that is malformed or absent leaves every request on the tree
answering `eio`, so the image packages are absent, as on an `unknown`
boot, and the manifest check refuses a manifest with a
`system` window row and no `system_image` fields. So that domain
reads no manifest. The two belong to one slot: the boot value names the
slot whose boot partition the firmware booted, and that partition holds
the boot image and with it the manifest
([design-platforms.md](design-platforms.md#data-model), "What the loader
hands over"). How the Raspberry Pi firmware reports the partition after
a `PARTITION_WALK` to another one is unverified
([design-platforms.md](design-platforms.md#risks-and-open-questions));
a report naming the other slot would pair the manifest's root hash with
the other slot's partition, whose blocks would all answer `eio`, so the
tree would serve no file, never a wrong one. The backend opens the image in `erx_verity` over its
read-only `system` window (PW1) with that layout, so every block of the
partition, its directory included, matches the root hash before the
reader parses it (E1), and a block of a crafted partition answers `eio`.
A package block a client reads through the tree is therefore hashed
twice, once here against the partition's tree and once in the client
against the package's ([todo-performance.md](todo-performance.md)). The backend serves the partition's `apps/` as the tree's
root, so a grant reaches the packages and nothing else the packer
wrote. The packer writes `apps/` on every medium, empty when the image
has no package, so a partition without it is a fault, which the backend
logs as `no system tree` and serves as no tree; since every block matches the root hash the manifest records,
the partition holds only what the packer wrote, and nothing secret. It has no writing callback, and every grant of it is `ro` or `rx`, the
app template's `rx` so that `/app` can be mounted through it, so
every writing operation is refused before any callback
([design-files.md](design-files.md#invariants) F5). An image never
changes while it is served, so the backend caches what it reads as the
reader does.

The packer fixes what the tree holds: `NAME.app`, each image package of
the slot, a self-checking file, and nothing else. Two rows of the
manifest grant the tree
([design-packaging.md](design-packaging.md#the-apps-row), "the `system`
rows"): the system domain's, `ro`, from which the package process reads
image packages' headers
([design-packaging.md](design-packaging.md#boot-and-recovery)), and the
app template's, `rx`, from which an app's session mounts its package at
`/app`. The tree has no mount point in a session's namespace; whatever
a session's code does with the grant, it reaches what the grant
reaches, the packages the packer wrote, every block of which matched
the root hash, and it runs a file of the tree only through an entry and
a grant that both carry `rx`
([design-files.md](design-files.md#building-binding-and-mounting),
"Rights beneath an entry").

The tree is served as the data volume's trees are
([Read-write storage](#read-write-storage)):
`system_service` is a service of the files interface
(`abi/services/files.txt`) whose server is the storage domain that
serves `system`, and its server holds the manifest's `system` window,
which property 19 checks. One child of `erx_storage_sup`,
`erx_storage_system:start_mint/0`, starts the service's mint,
`erx_fs_mint`, the one mint of every files service the storage
domain serves. The mint names itself and reports its start, and only
then, in its own process and before it takes a request, mounts the tree
once with `erx_storage_system:mount/1` on the block service's `system`
window (`erx_blk_service:window(system)`), so neither the supervisor's
start nor the domain's ready report waits for the mount. For each mint request in the system domain's envelope
it starts one `erx_fs` grant of that mounted tree, with the facet
row's rights, `ro` for the system domain's row and `rx` for the app
template's, bound to the grantee's domain id
([design-files.md](design-files.md#serving-the-erx_fs-behaviour)).
The mint holds the mounted tree and nothing else, and the tree never
changes, so a grant reads the image in its own processes and mints
make no state a later grant depends on. Every grant, whatever the row
says, refuses each writing operation with `erofs`, since the backend
has no writing callback (F5); a tree mounted as `none`, from a refused
record or image, serves grants that answer every walk, getattr and
open `eio`. A boot whose block service names no `system` window starts
no mint, so the rows' grants stay idle
([design-system.md](design-system.md#facets-a-configured-domain-serves),
"One operation per grant") and the image packages are absent. The
mint is permanent under `erx_storage_sup`'s intensity of 0: its end
ends the storage domain, whose restart mounts the tree afresh.

Nothing the directory says is believed past the storage domain. A
hostile storage domain can list a file under another file's name, list
one that is not there,
hide one, or serve bytes that are not the file's. Every change is caught
by a reader: the system domain's file check authenticates each image
package's header against the SHA-256 its `package` row records, so a
header under the wrong name or a changed header is refused, and every
block a reader uses must match the tree that an authenticated header
names, so a changed block reads as `eio`. What the storage domain can do
is withhold: answer `enoent` or `eio`, which a reader reports as a
missing package, never as a wrong answer that looks right. It holds the same power over the
`packages` tree and over every principal's files.

On a boot whose value is `unknown` the device service names no `system`
window, so the tree is not served: the image packages are absent, and
every domain runs from the boot image, the console's login and the
update path among them.

### Read-write storage

Read-write storage is F2FS, implemented by erXos in Erlang from its
on-disk format, Linux's, with full Linux compatibility: Linux mounts and
checks what erXos writes and replays the roll-forward records of the
files erXos synced, and erXos mounts what Linux writes and replays
Linux's. erXos's F2FS has a design of its own,
[design-f2fs.md](design-f2fs.md); in brief:

* **Structure.** An Erlang application in the storage domain: a callback
  module of `erx_fs`, so every grant is a process of its own ([design-files.md](design-files.md#serving-the-erx_fs-behaviour)),
  and one volume process, the data window's only client, that owns the
  volume's state and runs every request, every checkpoint and the
  cleaner as steps of pure functions that plan their block writes and
  flushes whole, so the core is tested on the host without a medium.
  Checkpoints and other checksummed structures use F2FS's CRC-32, which
  ERTS's own `erlang:crc32/2` computes once its seed and result are
  inverted, since zlib's convention inverts both and Linux's does not.
* **Clean room.** Linux's F2FS is GPL-2.0, and none of its code enters the
  tree. Separate facts writers read Linux's and f2fs-tools' sources and
  record the format and the behaviour as interface facts in their own
  words; the design and the implementation work from those records, from
  Fuchsia's BSD-licensed `f2fs_reader` and from black-box runs of Linux
  and f2fs-tools in the oracle guest, never from Fuchsia's read-write
  F2FS or fstool. Implementers that are models trained on public code,
  Linux's included, weaken the separation. A legal review of the clean
  room weighs this, and the user requires that review before any
  distribution includes erXos's F2FS.
* **Linux as the oracle.** Linux's F2FS driver and `fsck.f2fs`, run in a
  Linux guest under QEMU on the host, check every image erXos's F2FS writes
  and every state the power-cut harness produces, and the guest writes
  images, clean and with roll-forward records, that erXos must read back
  as Linux does.
* **Explicit features.** It mounts read-write only images whose
  superblock feature bits it maintains, read-only those whose bits it can
  read, and refuses the rest with a diagnostic naming them. The design
  refuses `ENCRYPT`, `COMPRESSION` and `ATOMIC_WRITE` among them: an image
  that carries any of the three is not mounted, read-only or otherwise,
  and erXos's F2FS never sets them.
* **Power cuts, proven.** A host harness runs the file system's core on
  the host's stock OTP over a simulated medium that records every write,
  cuts power after every write and reorders and tears the writes between
  flushes; every resulting state must mount at the last completed
  checkpoint, with every acknowledged `fsync` recovered, and pass
  `fsck.f2fs`.
* **A 5 s window.** A change no `fsync` commits is durable at the next
  checkpoint, at most about 5 s on, and closing a file commits nothing; a
  file renamed over another's name is durable only with its data, where
  the medium honours flushes
  ([design-f2fs.md](design-f2fs.md#what-is-durable-when)).
* **Hostile media.** An image is untrusted input: every structure is
  decoded by binary matching with checked bounds and has a fuzz target,
  run on the host's stock OTP. F2FS checksums its checkpoints and, with
  the matching features, its superblock and inodes; file data carries a
  checksum only in files made read-only under its verity feature. A
  checksum catches corruption, not a crafted image, so a crafted data
  partition can make its file system's process fail, which its supervisor
  restarts, serve wrong data from that partition or damage it, and nothing
  more: Erlang code cannot write outside its own heap.
* **The cleaner**, which reclaims segments, runs as steps of the volume
  process, greedy in its choice of victim
  ([design-f2fs.md](design-f2fs.md#the-cleaner)).
**The storage domain** serves the data partition. The development
manifest configures it as a service domain holding the `block` unit, and
it runs `erx_blk` and `erx_storage`: `erx_storage_sup` starts the block
driver's supervisor, `erx_blk_sup`, first, and then `erx_storage_data`,
which owns the partition's layout, its trees and its mount step
([design-f2fs.md](design-f2fs.md#the-switch)). The system release ships
neither application, so a manifest that leaves the `block` unit with the
system domain runs no block driver and serves no `/data`.
`erx_storage_data` starts one volume process, `erx_f2fs_volume`, the
data window's only client, then the grant that mounts the volume's
`data` tree at the storage domain's own `/data`, then one mint for each
tree the domain serves, all permanent under `one_for_all` at intensity 0.
The volume process runs one request at a time, so a request waits for
the volume's queue, which each client's grant bounds by its requests in
flight and its fid pool
([design-f2fs.md](design-f2fs.md#processes-and-ownership)). The storage
domain serves the `data` tree as the `data` service, of the `files`
interface, whose facets the manifest grants to the system domain and to
root's session template: each grant is read-write over the whole of
`/data`, so every session of root's principal reads and writes all of
it, which a development build's trusted code allows and no release runs
(property 16 of [design-system.md](design-system.md) holds both ends to
the protocol's frame floor).

**A failure the volume cannot answer alone ends the storage domain.**
[design-f2fs.md](design-f2fs.md#failure-handling) gives each failure: a
block read that fails answers `eio` for its operation alone, while a
write or flush that fails, or a crash of the volume process, ends the
volume, and so `erx_storage_data`, `erx_storage_sup` and `erx_storage`,
a permanent application, and with it the node and the domain. Nothing in
the domain remounts. The domain service restarts the domain within its
row's intensity (`restarts 5`, `restart_period_s 600`), and paces it once
that is spent ([design-recovery.md](design-recovery.md), "A domain is
paced too"): creation gives it the device again, the driver resets it,
and the mount recovers the volume at its last checkpoint and replays the
records of the files synced since
([design-f2fs.md](design-f2fs.md#mount-and-recovery)). The volume mounts
before `erx_storage_data`'s start returns, so `/data` is mounted, and the
domain reports ready, only over a mounted volume, and a mount that fails
ends the domain's start. The block driver recovers under the mounted
volume as [design-recovery.md](design-recovery.md#storage) gives every
block device, and a window that may hold a write answered `ok` and not
yet flushed ends at a reset of its device
([design-recovery.md](design-recovery.md#promises-across-a-break)),
which ends the volume. So a reset while every write is flushed is not
seen by the volume, and no volume vouches for a write across a reset.

**`/data` for other domains.** Each tree of the volume is a files service
of its name, and its mint, an `erx_fs_mint`, the module of every files
service mint of the storage domain, is a child of `erx_storage_data`
after the volume and the local grant and names itself the service's mint
before the domain reports ready. It takes only a mint request in the
system domain's envelope and drops anything else. For each one it starts
an `erx_fs` grant of its tree, with the facet row's rights, whose client
is the grantee's domain id, so the grant takes frames only in that
domain's envelope and with that domain's names. The grant exports itself
to the grantee, with `send` alone, before its start returns, so no answer
names a grant the grantee cannot reach; a refused export is the mint's
answer, and no grant is left. A grant for any domain but the system
domain ends with this domain's connection to the grantee
(`erx_connections:connection/1`): a grantee's restart is a new domain id
over a new connection, and no grant of the old incarnation remains to
take its frames. The system domain's grant lives as long as the storage
domain. The grants are temporary children of a supervisor linked to the
mint, so a grant's end, by its connection or its heap bound, ends nothing
else, while the volume's end ends the mint and every grant, and the
domain's restart answers new mint requests over the new volume. Of the
facet row's limits a grant applies three: `in_flight`, the most requests
it holds at once (at most `erx_fs_grant`'s 64); `max_request`, the
largest message size it agrees to at `version`, which it advertises but
does not check against each frame (at most 9P's 65,560; a row below 9P's
least, 4,096, is refused with `{error, einval}`); and `max_heap_size`,
its process's heap bound in words, shared binaries included.
`reductions` and `period_ns` bind no grant, as they bind no facet yet.
The grantee's namespace reads its `data` grant at each lookup, so the
mint keeps no record of what it handed out.

The volume's `packages/` directory is the files service `packages`
([design-packaging.md](design-packaging.md#where-a-package-lies)), with a
mint of its own beside `data`'s that works the same way: each of its
grants roots at `packages/`, or at `packages/installed/` when its row
states `tree installed`, as the app template's does (`erx_storage_data`'s
subtree rules, which `erx_f2fs:subtree/3` applies), and takes no `.` or
`..` as a name, which the grammar refuses in every walk, so it reaches
nothing else of the volume. The `home` tree roots each grant at the home
of its grantee's user
([design-files.md](design-files.md#building-binding-and-mounting), "A
user's home"), made when the volume lacks it. After each read-write mount the
mount step makes every tree's directory the volume lacks, before the
grant starts.

Only a domain the manifest grants `data` mounts its `data` facet at
`/data`, read-write and on the tree `data`, with `erx_ns:mount_facets/1`
([design-files.md](design-files.md#building-binding-and-mounting), "A
facet's mount"): the system
domain's domain service once it has read the manifest, and a session
domain as `erx_session` starts (`erx_session_app`), from the names of its
granted facets its ready answer carries. The mount names the facet, never
a grant, so every lookup under `/data` goes to the grant the domain's
facet registry holds for `data` at that moment. Before the first grant
arrives and while the storage domain is down, `/data` answers `eio`; once
the restarted storage domain's mint has installed a new grant, the next
open reaches the volume again, while a descriptor opened before the
restart keeps failing with `eio` and its writer opens the file again. A
domain the manifest grants no `data`, such as every domain of a board
with no storage driver, has no `/data` mount, and finds the root's empty,
read-only `/data` directory there.

**A volume is made only for a new installation, or on request.** A
mount that finds no volume, or a volume whose metadata fails its checks,
fails with `eintegrity`, writes nothing and ends the storage domain. The
domain service starts the domain again, at a paced rate once its row's
restart intensity is spent ([design-recovery.md](design-recovery.md),
"A domain is paced too"), and each start's mount fails the same way and
leaves a death record. The files stay on the medium for a repair, and a
corrupt volume never comes back as an empty `/data`. A volume is made in
one place, the storage domain's mount step, and in two cases only: on a
partition whose fresh flag the medium carries, and on the data partition
under the recovery option `erx.data=format`
([The first boot](#the-first-boot)).

### The first boot

A card written from the published image, with `dd` or Raspberry Pi
Imager, holds the layout's minimum data partition, 128 MiB, and no volume
on it or on the vault's partition. Of those two partitions the image
carries only a stamp over each one's first 8 KiB, and a reused card keeps
its old bytes wherever the image does not write, past the stamps. The
running system gives the data partition the rest of the medium and makes
both volumes itself, so one image serves media of every size and every
writer, and no host step stands between the image and a working card.

**The fresh flags.** The record partition holds one sector more than the
record and the reset count: the **fresh sector**, at
`medium_record_fresh_start` of [`abi/medium.txt`](../abi/medium.txt), the
sector after the FAT's boot sector, in the reserved area, which no FAT
reader reads: a FAT16 keeps there neither an FSInfo sector nor a backup
boot sector, which are FAT32's (`erx_fat`'s reader looks for FSInfo only
when the boot sector names one). The sector shares MiB 0, its erase unit,
with the boot sector alone, which no window writes (`erx_blk_table:place_write/3`
refuses the record window every write in that MiB), and
neither the reset count's MiB nor the record's, in erase units of
`medium_erase_sectors`; a card whose allocation unit is larger keeps
them in one unit, where a damaged sector names no partition and the
stamp still guards every volume. It names the partitions of an installation that has not
yet made their volumes, by exactly one of three encodings,
`medium_fresh_both`, `medium_fresh_vault` and `medium_fresh_data`, each a
fixed line of text followed by zeros to the sector's end. Any other
content, zeros, a torn write or anything else, names no partition, and so
does a read of the sector that fails, so only bytes a packer wrote on
purpose and read back whole ever mean "fresh", and neither damage nor a
failed read ever does. A flag alone is not enough: a partition is
**fresh** only while its flag is set and its block 0 still holds the
partition stamp below whole, as the packer wrote it, and a block 0 that
differs in any byte, or does not read, makes its partition not fresh
whatever its flag says. `erx_blk_table:fresh/2` is the one decision:
the partition process applies it at admission, for growing, and again
at each `info` of the window, reading block 0 anew, for formatting, so
a window whose block 0 a finished format replaced is never fresh again. A fresh partition's bytes belong to no volume of
this installation, whatever they hold. The packer writes
`medium_fresh_both`; after that the block driver's partition process is
the sector's one writer, and it only clears a flag; nothing on the
machine sets one.

**The stamps.** The flags say which partitions to format; the stamps make
sure that nothing else on those partitions can ever mount. The packer
writes the **partition stamp** over blocks 0 and 1 of the vault's
partition and of the data partition: the 64-byte line
`erxos partition stamp: no volume yet; the first boot makes one.`
with its line feed, repeated 128 times to fill 8 KiB, so every sector
holds the same eight lines. [`abi/medium.txt`](../abi/medium.txt)
gives the line as the row `bytes medium_partition_stamp 64 value
6572786f7320706172746974696f6e207374616d703a206e6f20766f6c756d65207965743b2074686520666972737420626f6f74206d616b6573206f6e652e0a`,
beside `medium_record_a`, and the packer repeats it. The line is
lowercase printable ASCII and a line feed, with no zero byte and no
uppercase letter. erXos's F2FS looks for a superblock only at byte 1024
of those two blocks ([design-f2fs.md](design-f2fs.md#mount)), and the
stamp holds none: F2FS's magic `0xF2F52010`
([`abi/formats/f2fs.txt`](../abi/formats/f2fs.txt)) has bytes above
0x7f. Nor does the stamp's 8 KiB hold any signature of the probe that
names a drive's format (`erx_media_probe:order/0`, from
[`abi/formats/probe.txt`](../abi/formats/probe.txt)): EROFS's magic
`0xE0F5E1E2` at byte 1024, ext2fs's `0x53 0xEF` at 1080, and FAT's
boot-sector mark, `0x55 0xAA` at 510 or zeros there behind the jump
`0xEB 0x3C 0x90` (`erx_fat_read:boot_sector/1`), each hold a byte above
0x7f or a zero; UFS's magics at byte 1372, `0x54 0x19 0x01 0x00` and
`0x19 0x01 0x54 0x19`, and HFS+'s at 1024, `H+ 0x00 0x04` and
`HX 0x00 0x05`, hold bytes below 0x20; APFS's `NXSB` at 32, exFAT's
`EXFAT` and NTFS's `NTFS` at 3 and FAT's `FAT` type field are
uppercase; and littlefs's `littlefs`, at bytes 8 and 4104, appears
nowhere in the line. The probe's signatures past 8 KiB, UFS's
superblocks from 8 KiB on and ISO 9660's at 32 KiB, lie past the stamp
and keep whatever an earlier volume left there, so a probe of the
partition, as of a card read as a drive, may still name such a format;
nothing on the boot medium reads them, since erXos's F2FS alone mounts
those partitions. Every sector of the stamp holds bytes that
are not zero, so a writer that skips runs of zeros, as a sparse image's
holes are skipped, still writes it. Once a medium is written, then, no
volume of an earlier installation survives on either partition for any
state of the flags to mount: a partition holds the stamp, a partial
format of this installation, or this installation's volume. The fresh
sector says what to format and the stamp guards it: a flag formats only
a partition whose block 0 is the stamp, so whatever writes that block, a
volume a medium writer placed there, a finished format or anything
else, ends the flag's authority over the partition. A format keeps the
stamp in block 0 until its very last write, the superblock's first copy
([design-f2fs.md](design-f2fs.md#formatting-a-volume)), so a format a
cut stopped still finds its partition fresh, and one that ended no
longer does, whether or not its clear reached the medium. A flag set off
the machine, as a partition copied back from an image or a sector
written by hand, likewise names nothing over a partition holding a
volume.

Everything the first boot does follows from the two flags and the
stamps:

* **Packing.** The packer writes the fresh sector, in the record
  partition the image always carries, and the two stamps, as pieces of
  the image beside the table's records (`Erx::MediumImage`), so the
  image reaches 8 KiB into the data partition. The host makes no volume;
  the medium writers of the release card, the QEMU medium, the test
  suites and the website's disk, to which the stamps are added beside its
  table's records, write the image and nothing else, and where the image
  ends past the data partition's stamp does not matter.
* **Growing.** The partition process reads the fresh sector before it
  admits the table, and block 0 of each partition whose flag it sets; it
  reads no block 0 when no flag is set. A read of the sector that fails
  names no partition, and the process goes on to the table as with a
  malformed sector, so a failed read never keeps a window from being
  named ("Retrying" below says what it costs). When the data partition
  is fresh, it writes the table's
  records for the grown length ("The table's rewrite"
  below), and then reads the five records back and admits them as at
  every boot. Its windows are named from the table it admitted, so the
  data window is born at its final length. When the data partition is
  not fresh it writes nothing.
* **Formatting.** The window's `info` carries `fresh`, whether its
  partition is fresh as the partition process decided at admission. The
  process knows the window by its pid, among the windows it started, so
  only the vault's window reads or clears the vault's flag and only the
  data window the data partition's, whatever a message names; this keeps
  a window from clearing another's flag by mistake, and the driver's
  domain, which holds every window, is the boundary. On a fresh window the
  mount step formats, mounts, and then asks the window to clear the flag
  (`erx_blk_window:clear_fresh/1`); the partition process writes the
  fresh sector without that partition's flag, flushes, reads it back and
  answers `ok`, and only then does the storage domain serve a request. It
  formats without trying to mount first: its block 0 is the stamp, so
  nothing there mounts. The clear writes the sector without that flag
  and keeps the other as it was read, even when that partition is not
  fresh, so a block 0 that failed to read at this boot is read again at
  the next. On a window that
  is not fresh the mount step mounts, and a failed mount ends the domain
  as above; a flag left set over it names nothing and stays.
* **Retrying.** A cut before the format's last write leaves the flag set
  and the stamp in block 0, and the next boot rewrites the table and
  formats again. A cut after that write and before the clear leaves the
  flag set over a block 0 the new superblock replaced, so the next boot
  finds the partition not fresh and mounts the volume just made, which
  no client has written, or, if the cut tore that write, mounts behind
  the superblock's second copy or fails the mount, `eintegrity`. A cut
  during the clear,
  before its flush, may leave the sector old, new or malformed: the old
  sector and the new one both mount the volume just made, since its
  block 0 is no longer the stamp; a
  malformed one names no partition, so this partition mounts the volume
  just made and the other, if its flag was still set, mounts what it
  holds: its own new volume if its format had ended, and otherwise its
  stamp or a format a cut stopped, which fails the mount, `eintegrity` (the row of
  [Failure handling](#failure-handling-diagnostics-and-debuggability)
  for a lost fresh sector). A clear that fails, at its write, its flush
  or its read-back, may leave the sector the same three ways. The
  partition process drops a flag from its state only once the read-back
  matches, so the window stays fresh: the storage domain ends before it
  serves anything, and its restart asks `info` again, which reads block
  0 anew: a format that ended has replaced the stamp, so the restart
  mounts the volume made, and one that did not formats again; the next boot reads whatever the failed write
  left, and the stamp the format removed, as after a cut during the
  clear. A block 0 that does not read, or is not the stamp, makes that
  boot treat its partition as not fresh: it mounts what the partition
  holds, and a stamp it read wrong fails the mount, `eintegrity`, while
  the flag stays for the next boot to read again. A read of the fresh sector that fails
  names no partition, as a malformed sector does: that boot grows
  nothing and formats nothing, every volume already made mounts, and a
  partition still fresh fails its mount on its stamp, `eintegrity`.
  Nothing writes the sector then, so the next boot reads it again, and a
  flag it reads whole formats as on any first boot. A sector that never
  reads again leaves a partition still fresh to the recovery option
  below for the data partition, which formats it at its packed length,
  since only the data flag grows it, and to the image written again for
  both. A flag never wipes a user's files, by construction rather than
  by the order of these steps: a flag formats only a partition whose
  block 0 is the stamp, a client writes only a volume whose superblock
  replaced the stamp, and the stamp is written only by the packer and by
  a format's first phase, which runs only over a fresh partition or,
  under the recovery option, over a volume that already fails to mount,
  so no cut, no stale copy of the sector and no flag set off the
  machine reaches a partition holding files; a flag that survives too long names
  nothing or repeats a format of a volume that holds nothing yet. A
  flag lost too early, or not read, costs a refused mount
  and, for the data flag, the growth, never the mount of an earlier
  installation's volume, which the stamp removed when the medium was
  written.
* **Resetting.** A set flag makes the next boot a new installation of
  that partition. From a host, that is the image written again; from the
  machine, it is the second open decision below.

**The recovery option.** `erx.data=format` on the kernel command line
makes the kernel set `ERX_BOOT_DATA_FORMAT` in the root task's boot
information, which the domain library passes to every domain as it
passes `ERX_BOOT_DEVSYNC`, and only the data partition's mount step reads
it, through `erx_dist:data_format/0` ([design-kernel.md](design-kernel.md#configuration)). Under it, a
mount of the data partition whose blocks the mount reader,
`erx_f2fs_mount:mount/3`, refuses with `eintegrity` formats the
partition, whatever its flag or its bytes, after one warning
line on the console that names the partition and the size before the
format's first write:

```text
storage: data partition does not mount (eintegrity); erx.data=format: formatting it, SIZE MiB, its files are lost
```

and mounts the new volume. Only that refusal formats, since only it says
what the medium holds: the mount reader reads nothing but the medium's
blocks, and its checks refused them, as they refuse any volume erXos does
not mount though Linux could, such as one holding a roll-forward chain
([design-f2fs.md](design-f2fs.md)). The volume's start answers the
reader's verdict as `{refused, Errno}` and every failure after it as a
bare errno (`erx_f2fs_volume:start_link/2`), and the mount step formats
only on `{refused, eintegrity}`, so what may be erased follows from where
a failure came from, not from its errno. Once the reader has accepted the
medium the volume applies the mount, freeing the orphans its checkpoint
lists and writing the mount checkpoint, and that work runs over state
erXos's own writer has changed: a check of it named for the medium, such
as an orphan that keeps a link (`eintegrity`), may be a writer bug over a
healthy volume, so it fails the mount as without the option, and a
corrupt medium that only such later work meets is not formatted either.
What the option may erase is therefore what the reader checks: a check
moved into `mount/3`, or into the codec and core functions it calls,
widens it, and a review of such a change asks whether it should. A
block read that fails (`eio`), tables past the mount's allowance
(`enomem`), decided from the superblock's counts before the SIT is read,
a mount checkpoint that finds no room (`enospc`), a rule of erXos's own
writer that the mount checkpoint's plan breaks (`eio`), which says
nothing certain of the medium, a window shorter than the volume its
superblocks describe (`eio`) and any unforeseen failure fail the mount as
without the option, and the option writes nothing; the domain's paced
restart tries again. A superblock that disagrees with the window it was read from is a
question of the partition table, such as a table that shrank the data
partition, not proof that the volume is corrupt, and formatting would
write a volume of the window's size over one whose remaining blocks may
still hold the files. `erx_f2fs_volume:errno/1` is the one place a
failure gets its errno: it has a clause for every constructor of the
mount's, the core's and a request's failure types, and one for each of
the codec's structures and of the superblock's and checkpoint's checks,
which take any rule of their own; a failure of any other shape has no
errno, so it ends the volume and formats nothing, and the volume's host
test fails on a constructor a type gains without a clause. It grows nothing and touches no flag, and it
applies at every boot whose command line carries it, so the guide tells
the user to remove it once `/data` mounts again. The vault's mount step
never reads it: a vault formatted over its sealed keys and credentials
needs the vault's own enrolment, which no boot option should start.
`erx_storage_data` reads it once, as its volume starts, and hands it to
its mount step, which applies it to a read-write mount of the data
window alone; the build check `data-format-reader` refuses a call of
`erx_dist:data_format/0` from any other module, so no other mount step
has the option to act on. A
release build accepts it, since it destroys only a volume that already
fails to mount, and whoever sets the command line, the host on QEMU and
the writer of the boot partition on a board, can already write the
partition.

**The steps, in order.** The table is grown first and the volume made
second, because the format sizes the volume from the window: the other
order would leave a volume shorter than its partition, which F2FS could
not use beyond its own end. On the first boot the console shows

```text
erx_blk_service: data partition set to SIZE MiB, the medium's grown end
storage: vault partition fresh; formatting f2fs, 64 MiB
storage: data partition fresh; formatting f2fs, SIZE MiB
storage: data partition formatted in SECONDS s
```

and on every later boot neither step runs: both flags are clear, so the
driver writes nothing and the mount step mounts. Every boot's mount of the
data partition, the first's after its format, shows

```text
storage: data partition mounted, f2fs, SIZE MiB
```

A data partition
shorter than the grown end with no flag, such as a QEMU disk enlarged
after its first boot, is left as it is.

**The table's rewrite.** Three records hold a length that depends on the
data partition's: the master boot record's extended entry, the vault
record's link entry and the data partition's record. Admission takes the
data partition's length from its own record, from the layout's minimum to
the grown end ("The boot medium's table" in [Data model](#data-model)), and
compares all five records with those `erx_blk_table` derives for that
length. When the data partition is fresh the partition process first writes each of
the three records whose bytes differ from those derived for the grown
length, in any order, flushes, and only then reads and admits. A cut
leaves any mix of old records, new records and torn sectors, and none of
it is ever admitted: the rewrite writes neither the fresh sector nor the
data partition's block 0, so the next boot finds the partition fresh
again, and its rewrite compares bytes, parses nothing and overwrites
whatever differs before admission reads the table, which it then admits
at the grown end. A boot after such a cut whose read of the fresh sector
or of block 0 fails grows nothing, admits no mix and serves none of the
medium; the boot after it reads them again. Admission reads the records
back after the flush, never the bytes meant to be written, and admits
them as they are. A fresh data window always ends at the grown end:
after a rewrite the data partition stays fresh only when every write
and the flush answered and the records read back need no further
rewrite. A write the write path refuses, a failed flush, or writes the
device acknowledged and lost make that boot treat the data partition as
not fresh, as a block 0 that does not read does, and the flag stays for
the next boot, so no volume is ever made shorter than the medium
allows. What is then admitted is what the medium holds: the table as
found when nothing reached it, whose data partition mounts or fails on
its stamp, and a mix, refused, when a write failed after another was
taken or the device lost some of them, which serves none of the medium
at that boot, as after a cut. The rewrite fits the data partition to
the grown end in either direction: a packed partition that ends past it,
an image written to a smaller medium, is shortened to it, which no
volume yet occupies. The one state no rewrite can mend is a master
boot record torn so that the firmware no longer boots the card, since
erXos never runs; the image written again from a host recovers it, and
what the Raspberry Pi 4's firmware does with a damaged extended entry or
signature is a line of its board checklist. The master boot record is
the only sector in use of its 1 MiB erase unit, before the record
partition, and each extended boot record of its own unit, 1 MiB before
its partition, the argument the boot-selection record's rewrite rests on
([System updates](#system-updates)). The values written come from the
layout and the capacity the device reports, and the master boot record's
bytes before its entries, the disk identifier among them, are kept as
read.

**Formatting.** erXos's F2FS's callback module offers
`format(Window, Options)` beside the volume's mount
(`erx_f2fs_volume:start_link/2`), which runs
`erx_f2fs_format:plan/2` and writes its phases to the window, each ending
in a flush; the first phase writes the partition stamp over the two
superblock blocks, so no earlier volume's superblock survives into a cut
format, and block 0 holds the stamp until the format's last write, the
superblock's first copy
([design-f2fs.md](design-f2fs.md#formatting-a-volume)). The mount step is
the same for both partitions and knows nothing of the format: it calls
`mount`, `format` and the window's `clear_fresh`. The volume's version,
UUID and times are random at the format, so every card has its own. The
vault's storage domain runs the same mount step on the vault's partition,
whose length is fixed, so nothing grows there; what a freshly formatted
vault partition means on a machine whose vault was provisioned before is
the vault's to decide ([design-system.md](design-system.md#the-vault),
[todo-storage.md](todo-storage.md)).

**The device's capacity.** The grown end and the format trust the
capacity the device reports. The format writes F2FS's metadata, not every
sector, so a device that overstates its capacity formats and mounts, and
answers `eio` only when allocation first reaches storage that is not
there, as every later write past the real end does. erXos does not test
a medium's capacity.

**Trial boots and concurrency.** The rewrite runs before the driver
names any window, and the format before the storage domain serves any
request, on a window that has no other client, so nothing races either.
The partition process alone writes the fresh sector, holds the flags it
read in its own state and clears them one request at a time, so the
vault's and the data partition's clears cannot undo each other. On a
trial boot the write path refuses the table's writes, the format and the
clear alike (U4): a data partition the table must be rewritten for is
then not fresh at that boot and its mount fails on the stamp, and one
already at the grown end fails its format, as the vault's does; the
trial is unhealthy, and the committed slot boots, grows and formats. A
trial meets a fresh partition only
if the medium was written again after its update was.

**What a crafted medium can make the system do.** The partition process
compares the fresh sector with three fixed values, each flagged
partition's block 0 with the stamp, and the table's records
with values it derived, parses neither, and writes only the three
length-dependent records, to the grown end, and the fresh sector, only
to clear a flag. Each storage domain formats only its own window. A
medium crafted with a flag set can therefore have its vault or data
partition formatted and its table rewritten to the layout, which is no
more than writing the medium does, and its data partition claim any
length up to the grown end, which no other partition of the layout
names.

**Shared mappings.** A file that programs map shared is served by their
session, which fills its own object with ordinary reads and writes it
back with ordinary writes
([design-files.md](design-files.md#shared-mappings)), so a storage service
sees a mapped file only as reads and writes, and erXos's F2FS, littlefs
and FAT need nothing of their own for it. A write-back is an ordinary
write, so the power-cut harness's rule covers it: an `fsync` or `msync`
that returned is recovered.

**Accounting.** The storage services account per client for space and
admit per client for work. Each principal has a quota and a reserve on the
data partition, so no domain can fill the partition for others. A storage
service runs on its own group's grant, sized by policy for the domains it
serves ([design-system.md](design-system.md#resource-policy)); what it
spends for one client is bounded by that client's grant process, its heap
limit, its fid pool and its requests in flight, and by the client's lane,
which a flooding client fills and then waits on in its own runtime.
Per-client CPU is a statistic the service's processes report to the
inspector, not an enforcement.

**File identity and version.** A file's identity is its server's domain,
its tree and its qid path, and its version is `getattr`'s
`data_version`, which the server draws from its domain's one counter
when it first meets a file and at every change to it
([design-files.md](design-files.md#identity-and-version)). Every server
keeps qid paths unique within a tree and never gives a path to a second
file while its domain lives, and a tree is the numbering, not a grant's
root: every grant of one volume names the volume's tree, so the data
volume's `data`, `packages`, `home`, `bt_state` and `ssh_state` grants all
name `data`
([design-files.md](design-files.md#building-binding-and-mounting), "The
tree beneath an entry"). The path depends on what the format offers:

* **erXos's F2FS**: the inode's node number in the low 32 bits and its
  `i_generation` in the high 32, so a node number the volume reuses for
  another file makes another path.
* **EROFS**, served through a domain's export: the inode's number; an
  image never changes, so a file's version changes only when the export
  first meets it.
* **littlefs and FAT**, which keep no stable file numbers: a path drawn,
  the first time the server meets a file, from a counter of the domain's
  runtime, kept across the server's restarts as the version counter is,
  so no path is drawn twice while the domain lives. The server keeps the
  path in a table keyed by where the file's entry lies (littlefs's
  metadata pair and id, FAT's directory cluster and index), which a
  rename or a move of the entry updates, for as long as any fid names
  the file, and so as long as any session maps it, since a mapping's
  open holds fids ([design-files.md](design-files.md#shared-mappings)).
  The key is a name's place, not the file: a file whose name is removed
  while fids name it leaves the key and keeps its path, so a name
  created later in the same place is another file with a path of its
  own, and the removed file, reached only through its fids, is never
  found by a walk again, as FreeBSD's `msdosfs` keeps an unlinked but
  open file out of its lookup by entry place
  (`sys/fs/msdosfs/msdosfs_denode.c:129-134` at `release/14.3.0`).
  The table holds a removed file's entry too, and never evicts one. It
  is counted in **holds**, a hold being one grant's on one file, which
  a grant takes with the walk or the make that answers the file and
  lets go when none of its fids names the file any more
  ([design-files.md](design-files.md#serving-the-erx_fs-behaviour)):
  a file is in the table exactly while a hold names it, and the server
  watches a grant's end from its first hold until its last one goes,
  so the table's entries, each entry's set of grants and the server's
  watches of grants are each no more than its holds, however many
  grants come and go. Its bound is derived, not chosen: as many holds
  as fit a quarter of the volume's memory bound (`media_volume_bytes`)
  at the words the dearest hold costs, a file's first, which brings the
  file's entry, node and key, its slots in the table's two maps, the
  grant's place in the entry's set and the server's watch of that
  grant, measured on the BEAM, each word at what a garbage collection
  counts for a live heap word, 4 x (1 + phi) words of 8 bytes, about
  83.8 bytes ([design-drives.md](design-drives.md#time-and-memory)).
  At 2 MiB that is 524,288 bytes over 54 words x 83.8 bytes, 4,523
  bytes a hold, so 115 holds (an estimate: 44 words for the entry, which
  the volume's test measures today, and about ten for the grant's place
  and watch, which the same test settles). Every other hold costs less,
  a grant's place in a file the table already holds, and is counted at
  that price all the same. When it is full, a walk, the one into the
  volume's root included, or a create that would add a hold fails with
  `enfile`. A file that no fid names leaves the table, so a file closed
  and opened again may get a new path, which costs a client's cache a
  miss: a documented limitation of these formats, which store no file
  numbers.

So `cc -o t t.c && ./t`, run twice within one FAT timestamp's two seconds,
runs the second build: its write drew a new version, which no file object
of the first build's matches.

### The metadata cache

The two file systems that write their medium, erXos's F2FS
([design-f2fs.md](design-f2fs.md)) and the FAT server (below), keep
the metadata they have read or written in one kind of cache,
`erx_blk_cache`, a module of `erx_blk`. Without it every lookup, stat
and walk reads and decodes again what an earlier request read and
decoded: an F2FS inode, and the whole NAT block that places it, on every
access, a FAT directory one sector per window request on every lookup,
and the run of the FAT a walk read, which dies with the walk.

**The construction: an entry is what the medium holds at its address.**
An entry is keyed by its block's address on the volume and holds the
block's bytes and the forms decoded from them, one per kind the block
was needed as. The cache belongs to the volume's process, which in its
mount is the only writer of the volume's sectors: F2FS's volume process
is its window's only client
([design-f2fs.md](design-f2fs.md#one-process-owns-a-volume)), and the
FAT server's volume process writes through its proxy alone, while a
writing open of the raw tree, `fsck_fat`'s path included, first
finishes every volume it covers
([design-drives.md](design-drives.md#raw-sectors)). Every change that
process makes to the medium passes the cache at the addresses it
changes: a write answered `ok` replaces the entry at each address it
covers with the bytes it wrote, and a discard removes the entries in its
range. So no entry disagrees with the medium, and nothing else
invalidates anything: an unlink, a truncate, a rename, a freed cluster
or section, the cleaner's moves and a checkpoint change the medium only
by writes, and a block nothing points to any more is never read until a
write at its address replaces it. The list of places that keep the
cache right is the one write path each design already has.

Each requirement follows from that:

* **Metadata only.** The cache keeps F2FS's nodes, dentry blocks, NAT
  blocks and summary blocks, and the FAT server's FAT and directory
  sectors. A file's data is not kept: a data block a step reads enters
  for that step alone and leaves at the next trim, as a failed form
  does (below). Whether an entry is kept past a trim follows from the
  kind it entered as, which `admit/3` and `written/4` both name, not
  from whether a form has been decoded yet: a metadata block a plan
  wrote is kept as its bytes, and decoded at its first use. So an
  ordinary repeated `read` of a file's data reaches the server and the
  medium each time; no cache of erXos keeps it. Where file data is kept
  by the file's identity and `data_version`
  ([design-files.md](design-files.md#identity-and-version)), it is at
  the client: the session's file objects keep code and the pages of
  shared mappings
  ([design-programs.md](design-programs.md#file-objects)), and the
  file-backed memory object with evictable clean pages that the
  kernel's work list plans ([todo-kernel.md](todo-kernel.md)) is the
  place a data cache for files larger than memory belongs; a client
  cache for ordinary reads is not designed. A data cache in the server would save a device read but not the
  round trip between domains, and would hold a second copy of every page
  a client maps, the double caching that NetBSD's UBC was built to
  remove ([research-fs-caching.md](research-fs-caching.md#netbsd-ubc)).
  The price is stated in each design: a write that covers a data block
  in part reads its old bytes from the medium, so a stream of short
  appends reads its last block once a write
  ([design-f2fs.md](design-f2fs.md#performance)).
* **One route to a form.** A form is made only by its kind's decoder,
  from the entry's bytes, the first time a step or a read needs the block
  as that kind: when it is read, for the kind the need named, and
  otherwise from the bytes already held, with no read. A block the
  volume wrote enters as its bytes alone, so the form a later reader
  gets is the decoding of exactly the bytes on the medium, never the
  value the writer encoded from, which the encoder changes on its way
  (F2FS's completes a node's footer, normalizes fields and computes the
  checksum). A form refers into its block's bytes, the address words of
  an F2FS node as a part of them, so keeping both costs only the form's
  own terms. A form lives only beside its block: no index across blocks,
  such as a name cache or a directory index, is kept, since one would
  need invalidating by operation.
* **Two segments, so a scan passes through.** The metadata share is a
  segmented least-recently-used order: a probation segment of a quarter
  of the share and a protected segment of the rest, 2Q's idea without
  its list of evicted addresses, as OpenBSD's buffer cache keeps it
  ([research-fs-caching.md](research-fs-caching.md#openbsd)). A block
  enters probation; a hit there from a later step than the one that
  read it moves it to protected, since a step run again from the start
  meets its own blocks again and that is no reuse; protected's least
  recently used entry goes back to probation when protected is full, and
  probation's least recently used leaves. So a walk that meets many
  blocks once, a `find` over a tree or a backup, passes through
  probation and leaves the NAT blocks, inodes, directories and FAT
  sectors in use where they are.
* **The charge is derived.** The cache's charge is the bytes of the
  blocks it holds, which it counts as they enter and leave, each block
  copied out of the run it arrived in so that it holds no larger binary
  alive, plus the memory of its tables as ETS reports it, `ets:info/2`'s
  `memory` in words times `erlang:system_info(wordsize)`, which covers
  the keys, the forms, the objects and the order. Nothing in it is an
  estimate. What the cache hands out is outside the charge and inside
  the volume's own heap: a form copied out of the table for a lookup,
  the bytes of a block a caller holds, and a form being decoded at
  admission live in the volume process's heap, which the volume's own
  bound counts (`media_volume_bytes` for a FAT volume, the storage
  domain's grant for F2FS's), and each is the size of one block's form
  or of the blocks of one step or run.
* **It trims wherever no caller reads it by address.** After each F2FS
  step answers, after each written run the window answered and after
  each FAT read, the cache evicts until its charge is within its share.
  A step reads the blocks it was given by address until it answers
  ([design-f2fs.md](design-f2fs.md#one-process-owns-a-volume)), so it
  is never trimmed under; the FAT server's callers and the plans' writers
  keep the bytes they were handed. So a checkpoint of 512 dirty nodes or
  a FAT release passes the share by at most one written run, at most the
  window's `max_sectors`, and a step by at most its own blocks. The
  volume's domain reserves the share and that **headroom**, the most
  blocks one step needs, which each design's step bounds give
  ([design-f2fs.md](design-f2fs.md#the-volume-state)) and a test
  measures.
* **A failed decode is not a fact.** A block whose form fails its
  checks keeps that failure as the form, so the step that needed it
  answers `eio` with the node and the rule named; the failure leaves at
  the next trim, so the next request reads the block again, and a
  transfer error is not made permanent.
* **Who owns it.** Two private ETS tables of the volume's process, the
  entries and their order: only that process reads or writes them,
  which ERTS enforces, so a grant process, the FAT check's own process
  or another volume cannot reach them, and they go when the process
  ends. No lock, no message and no order of its own: the volume runs one
  request at a time.
* **A medium's cache ends with its window.** The volume's process is the
  mount ([design-drives.md](design-drives.md#volumes)) and holds one
  window, under one medium reference
  ([design-drives.md](design-drives.md#a-drive-and-its-medium)). A
  window's end ends every volume of its medium
  ([design-drives.md](design-drives.md#failure-handling); F2FS's by its
  monitor), and with each its tables, so from the window's end no
  request is answered, from the cache or otherwise. A new medium is a
  new mount with empty tables (DR-R4 of
  [design-drives.md](design-drives.md#requirements)). Between the
  reference's end and the window's, a hit answers the old mount's own
  file with the bytes the old medium held at that address, as a read
  just before would have, and no write lands: the device refuses it,
  and a failed write ends the volume.
* **What it assumes of the medium.** That a read after a write answered
  `ok` returns the written bytes, the assumption each file system's own
  steps already make when they read back what they wrote. Durability is
  not the cache's: it is the flush's, as each design states. A break of
  the drive's recovery ends a window holding unflushed writes, and with
  it the volume and its tables, while a window that carries on through a
  break had flushed every write it answered
  ([design-recovery.md](design-recovery.md#promises-across-a-break)). A
  device that loses an acknowledged, flushed write without a break is
  outside every design here: the cache would then answer the written
  bytes where a read would show the loss.
* **Clean blocks only, by choice.** Every system the research record
  read keeps dirty metadata in its block cache, as part of its
  consistency mechanism: soft updates' rollback in FreeBSD's buffers,
  Haiku's transactions, fossil's recorded dependencies
  ([research-fs-caching.md](research-fs-caching.md#synthesis-the-design-dimensions),
  7). erXos does not, because each of its file systems already holds
  its dirty state, and orders its writing, where its design proves the
  crash states: F2FS's dirty nodes and dentry blocks in its volume state,
  written by checkpoint and record plans, and the FAT server's changes
  in its batch, written in steps with flushes between. A cache that held
  dirty blocks would be a second place for that state and would enter
  every crash argument. So the cache never writes, a write's bytes
  enter only once the window answered `ok`, and a power cut takes the
  tables with the memory; a mount starts with empty ones.
* **Its memory is a fixed part of the volume's domain.** The tables
  live outside the process heap, so no `max_heap_size` counts them, as
  the EROFS decoder's ETS cache is not counted. Every kernel in the
  research record treats a cache as memory it reclaims on a global
  signal; none charges a cache to a party whose budget is a wall
  ([research-fs-caching.md](research-fs-caching.md#synthesis-the-design-dimensions),
  6). Under walls there is no global pressure to answer: a domain's
  budget is admitted whole and nothing outside takes from it, so the
  cache is sized once, inside the guarantee, and never grows past its
  share to use memory another domain was promised. Pressure is the
  cache's own: an entry that would pass the share evicts one of the
  cache's own. The data partition's F2FS takes its share and headroom
  from the storage domain's grant, beside its dirty state's share
  ([design-f2fs.md](design-f2fs.md#the-volume-state)); each volume of
  the media domain takes `media_cache_bytes`, which counts the share and
  its headroom, beside its `media_volume_bytes`, so the domain's eight
  volumes (`media_volumes_max`) hold at most eight
  ([design-drives.md](design-drives.md#time-and-memory)). Memory above
  a guarantee that a parent may take back is the evictable object's
  question, not this cache's.

`erx_blk_cache`'s interface is the construction's: `new/1` takes the
kinds, each with whether it is metadata and its decoder, and the share;
`form/3` answers an address's form of a kind, its failure, or `miss`;
`admit/3` takes a block the volume read with the kind that needed it;
`written/4` takes a block the volume wrote, as its bytes, with the kind
its writer wrote it as; `discarded/3`
removes a range; `trim/1` evicts to the share. EROFS keeps its own cache
([Reading EROFS images](#reading-erofs-images)): an image never
changes, so it has no writer to follow, and its reader runs in every
process that reads the image, where a private table cannot serve.

**Prior art.** The research record
[research-fs-caching.md](research-fs-caching.md) read FreeBSD, NetBSD,
OpenBSD, Haiku, Plan 9, QNX's documentation and the caching papers. The
systems that unify files with virtual memory cache file data as pages
of the file's memory object, by file and offset, and metadata by device
block in a bounded cache, with decoded forms such as vnodes, name
caches and venti's lump cache beside the blocks; data by device address
survives where there is no such unification (OpenBSD, QNX's `io-blk`,
Plan 9's user-mode servers). Across a 9P-like boundary, Plan 9's
`mount -C`, Sprite and AFS cache file data at the client, keyed by
identity and checked by a version, the place erXos's file objects take.
Where one party owns every write, no cache needs invalidating beyond
its write path: FreeBSD's and NetBSD's local file systems, Plan 9's
`cwrite`, fossil and venti; invalidation by operation appears only in
name caches, which this design does not keep. Every system uses more
than one least-recently-used order somewhere to resist scans: 2Q in
OpenBSD, CLOCK-Pro and per-class shares in NetBSD, generations in
`erx_verity` ([Reading EROFS images](#reading-erofs-images)).

**What it costs and saves.** A hit costs one ETS lookup, the copy of
the form's terms out of the table, and a move in its segment's order,
against a decode, a checksum or a window round trip; a written block
costs one decode on its first use, and none if it is not read again.
The figures each file system's common operations reach are in
[design-f2fs.md](design-f2fs.md#performance) and under
[Performance](#performance) for FAT; each has a counting test.

**Tests of the module**, on the host, each with the seeded fault that
must fail it:

* A model run: a fake medium, and random sequences of reads, writes and
  discards through a cache with a small share; after every step each
  entry's bytes equal the fake medium's at its address, and each form
  equals its decoder's answer for those bytes. Seeded with `written/4`
  skipped for one write, and with a written block entering with the
  form its writer held.
* The charge against ETS: after every step of the model run, the charge
  equals the blocks' bytes plus `ets:info/2`'s memory of both tables,
  and after every trim it is within the share. Seeded with an eviction
  that leaves the block's bytes counted.
* Peak occupancy: a checkpoint of 512 dirty nodes and a FAT release of a
  chain across 64 FAT sectors keep the charge within the share and one
  written run at every write. Seeded with the trim after written runs
  removed.
* A metadata block used in two steps, so protected, then walks each of
  ten times the share, every block of them in a step of its own, between
  its later uses: the block is read once. Seeded with a single
  least-recently-used order.
* A data block a step read is gone after the step's trim, and a hit on
  it in the next step is a miss. Seeded with data kept as metadata.
* A hit's own cost: 1,000 hits on cached forms make one ETS read of the
  entry and one move in its segment's order each, counted by call counts
  on the `ets` functions the module uses. Seeded with a hit that reads
  the entry again to move it.
* A table made by one process and read by another fails with `badarg`.
  Seeded with the table made `public`.

### Removable media: FAT

The **FAT server**, `erx_fat`, serves one FAT volume of a drive as
files, in that volume's process of the media domain, through the volume's
sector placement, and the media tree routes each request on the volume to
it ([design-drives.md](design-drives.md#volumes)). It reads and writes
FAT16 and FAT32 as Microsoft's specification describes them, the type
following from the volume's count of clusters, with long names. A FAT12
volume, whose entries of a byte and a half would need a decoder and a
write rule of their own, is named and refused by the drives' probe
([design-drives.md](design-drives.md#the-probe)); exFAT is not
designed. The boot sector, FAT32's extension of it and the FSInfo
sector are declared once, in `abi/formats/fat.txt`, and read and written
through `erx_abi_packed` by the server, the drives' probe, `fsck_fat` and
`newfs_msdos` alike ([design-newfs-msdos.md](design-newfs-msdos.md#one-declaration-of-each-structure)).
It maps the format onto the file protocol as follows:

* **Names.** A long name is UTF-16 on the medium and UTF-8 in the
  protocol; the server converts between them and refuses with `einval` a
  name holding a character the specification forbids in long names (`"`,
  `*`, `/`, `:`, `<`, `>`, `?`, `\`, `|` and the controls below 0x20), and
  a name that starts or ends with a space or ends with a period, which the
  specification has readers ignore. FAT matches names without regard to
  case, as Windows does: the server compares long names after mapping each
  UTF-16 code unit of the Basic Multilingual Plane to its simple uppercase
  form, from a case table generated from one pinned version of Unicode's
  character database, and leaves each code unit of a surrogate pair as it
  is. So a name that differs from an existing one only in the case of a
  letter of that plane, accented ones included, is the same name, while
  names that differ only in the case of a letter beyond it, such as
  Deseret's, are different names; the server refuses an `lcreate` or
  `mkdir` that matches an existing name with `eexist`, and reports each
  name as stored. A short name is decoded as code page 437, the IBM PC's
  original OEM code page, which maps every byte to one character, so every
  short name has a UTF-8 form. A name that would need more than 255 bytes
  of UTF-8, or that is not valid UTF-16, is listed and walked under its
  short name, and the server creates none: one past 255 bytes of UTF-8 or
  255 UTF-16 code units fails with `enametoolong`. Every file the server
  creates gets a short name too,
  generated as the specification describes from ASCII letters, digits and
  the symbols it allows, so other systems that read only short names find
  it under the same name in every OEM code page. A name whose base and
  extension fit 8.3 and each hold one case is stored as its short name
  alone, with the case flags Windows NT writes; one that does not fit, or
  whose short name the directory holds already, takes the least numeric
  tail free in its directory, `~1` upwards, as FreeBSD's `msdosfs` numbers
  its generations (`uniqdosname`,
  `sys/fs/msdosfs/msdosfs_lookup.c:1056-1062` at `release/14.3.0`), up to
  `~999999`. Tails are numeric only: the server writes no hashed form of a
  short name. No name is placed in a slot whose nearest earlier entry that
  is not deleted is a live long-name entry: a name stored as its short entry
  alone would be read with that run as its long name, and a name with a run
  of its own would leave that run an orphan overlapped by the new one, which
  other systems' checkers report
  ([design-fsck-fat.md](design-fsck-fat.md#the-fat-servers-side)). Such a
  slot is passed over as an occupied one is.
* **Attributes.** FAT has no owners and no permission bits: a file reports
  mode `0644`, or `0444` with the read-only attribute, and a directory
  `0755`; `setattr` of `mode` sets the read-only attribute exactly when the
  owner's write bit is clear and changes nothing else. The read-only
  attribute is shown, not enforced: an open for writing, a write and a
  truncate of such a file succeed, as FreeBSD's msdosfs grants them
  (14.3's `msdosfs_vnops.c`: `msdosfs_access` at lines 219-248 decides
  from the mount's masks alone, `msdosfs_getattr` at 283-287 and 309-310
  only reports the attribute, as the mode and as `UF_READONLY`, and
  `msdosfs_setattr`'s size change at 436-449 refuses only a read-only
  mount). Times are read and
  written as UTC, with the modification time's two-second resolution. A
  file holds at most 4 GiB less one byte, and a write beyond fails with
  `efbig`; a directory holds at most 65,536 entries, as the specification
  bounds it, and an `lcreate` or `mkdir` beyond fails with `enospc`.
  There are no symbolic links, hard links, device nodes or extended
  attributes: `symlink` and `link` fail with `enotsup` (FreeBSD's `EOPNOTSUPP`,
  the same number) and `mknod` with `einval`, as FreeBSD's `msdosfs`
  answers them, and `xattrcreate`
  with `enotsup`.
* **Durability.** FAT keeps no journal, so the server orders its writes
  with flushes, which the block driver passes to the medium, and relies on
  a sector being written whole, which a medium that tears a write breaks
  ([Risks and open questions](#risks-and-open-questions)), and on a read
  answering what the last write to its sectors sent, flushed or not, as
  a medium's cache is transparent to its host (Physical Layer 9.10,
  section 4.17, p. 179: "Cache shall be transparent to the host";
  unverified here for USB's SCSI commands). Before the first change
  after a mount, it sets the volume's dirty flag, which FAT16 and FAT32
  carry in the FAT's second entry, marks FAT32's FSInfo hints unknown
  (below), and flushes, so no byte a change writes reaches the medium
  before the flag.

  A change writes the bytes it puts in clusters when it is made, and
  only the rest of it waits for a commit. Those bytes are a file's data,
  the zeroes before them when a write starts past the file's size or a
  truncate lengthens the file, a new directory's first cluster with its
  `.` and `..` entries and zeroes, and the zeroes of every cluster that
  grows a directory; they go to the medium as runs (below) before the
  change answers, zeroes sent from one block of them made at mount, so a
  write answers once its bytes are written, not flushed, and every read,
  which reads a file's clusters from the medium, sees every write
  answered before it. Two changes that put bytes in one sector, as two
  appends within one sector or a growth's zeroes and then the write
  past them, each send that sector, with no flush between: a read
  answers the later, since the window answers its requests one at a
  time in the order the volume sends them
  ([design-drives.md](design-drives.md#concurrency), "Writers"), and a
  cut before the next flush may leave either, as a cut between the two
  changes leaves the first
  ([design-crash-states.md](design-crash-states.md), "A sector written
  twice in one epoch"). Between two commits the window so holds unflushed
  writes most of the time, and a break of the drive's recovery that
  finds it so ends the window and the volume with it, as a failed write
  does (below), since the break may have lost what the medium's cache
  held ([design-recovery.md](design-recovery.md#promises-across-a-break)). A write over bytes a file already holds rewrites
  them in place, in the clusters the file keeps, as FreeBSD's
  `msdosfs_write` reads and writes the file's own block
  (`sys/fs/msdosfs/msdosfs_vnops.c:757-761` at `release/14.3.0`): no
  cluster is allocated for it and no FAT entry changes. Writing the new
  bytes to fresh clusters and switching the chain to them would let a
  cut leave each cluster whole, old or new, which no consumer asks of
  FAT; it would cost two FAT entries and a release per cluster, and
  leave a file that every later reader finds fragmented. The rest of a change, the FAT
  entries it sets and the directory sectors it rewrites, the server
  holds in a **batch**, which it commits at `fsync`, at the volume's
  finish, 5 s after a change while changes wait, and whenever a change
  answers `full`, most often because it does not fit the room the batch
  has left ("A batch's room" below); so a
  long copy, many tiny scattered writes and a burst of creates and
  removes all commit when the same room is spent, and no way of making
  requests holds more in the volume's process.

  Each batch runs in five steps with a flush after each, so no write of
  a step reaches the medium before every write of the steps before it; a
  step the batch has no write for is skipped with its flush. The bytes
  the batch's changes wrote are preparation's, sent early: preparation
  starts at the volume's last flush, the one that ended the batch before
  or set the dirty flag, and ends at its own, so a batch whose changes
  wrote a byte has a preparation step
  even when it has no FAT or directory sector to write there, and an
  `fsync` after a write that changed only bytes in place still flushes
  them. A sector a step writes holds the medium's bytes
  with the changes of that step and of the steps before it, and none of a
  later step's, so a directory sector that loses a name in step 1 and
  gains one in step 3 is written twice. A change at a step overwrites its
  entry in that step's image of the sector and in every later step's, so
  the batch's last change to an entry wins from its step on: a name
  created and removed in one batch, its entries published in step 3 and
  marked deleted in step 1, leaves them deleted in both images, and an
  entry changed twice holds its later change. The five steps:
  1. **Preparation**: the bytes the batch's changes wrote in clusters,
     each sent when its change was made: what the new clusters hold, a
     file's data, a new directory's first cluster with its `.` and `..`
     entries and zeroes, and zeroes in every cluster that grows a
     directory, and the data a file rewrites in place in the clusters it
     keeps; the directory entries that remove names, a removed file's or
     directory's, a renamed file's old entry, and the entry of the name a
     rename replaces; and the FAT entries of every cluster the batch
     allocates, each new run written as a chain of its own that ends in
     an end-of-chain mark and that nothing reaches yet, except that an
     entry whose link to the next new cluster crosses into another FAT
     sector is written here as an end-of-chain mark, its link waiting
     for linking, so each FAT sector preparation writes holds only new
     chains that end within it.
  2. **Linking**: the FAT entry that joins a file's or a directory's old
     last cluster to its new run; each link between two new clusters
     that preparation left as an end-of-chain mark; and the `..` entry of
     a directory the batch moves to another parent.
  3. **Publication**: the directory entries that add or change names, and
     what they hold: a new file's or directory's entry with its first
     cluster, a renamed or moved file's new entry, and a file's new size,
     times and attributes.
  4. **Cutting**: the end-of-chain marks that cut a shrinking file's
     chain at its new last cluster.
  5. **Release**: the FAT entries that free clusters, which since step 4
     no live chain and no name reaches, one round of them in each batch
     (below), and at the finish FAT32's next-free hint (below).

  The step that writes a FAT entry is fixed when a change sets it, by
  what the change does, and the entry keeps it: an entry of a cluster
  the batch allocates is preparation's, or, when it links to a new
  cluster whose entry lies in another FAT sector, preparation's as an
  end-of-chain mark and linking's as the link; an entry of a cluster
  already allocated on the medium is linking's when a growth sets it,
  and cutting's when a shrink does; and an entry set twice keeps its
  last value and the step of the change that set it. A growth that would link a new run to a
  cluster the batch has cut answers `full` ("A batch's room" below), so
  the volume commits the cut first and the growth then links a chain's
  last cluster as any growth does; so no entry ever replaces a link
  with another link, which no step could order against the file's size
  without comparing the old chain's length with the new one's. A file
  cut short and grown again before a commit, which neither `O_TRUNC`, a
  cut to nothing, nor an append is, costs that one commit.

  The order puts every reference on the medium after what it refers to,
  and takes every reference away before what it referred to goes: a link
  or a name reaches a run only once the run is allocated and holds its
  bytes (steps 1, 2, 3); a moved directory's `..` changes only once its
  old name is gone and its new parent is allocated, and before its new
  name appears (steps 1, 2, 3), so whenever the directory has a name its
  `..` names the directory that holds it; a file's size grows only after
  its chain has grown and shrinks before its chain is cut (steps 2, 3,
  4), so a chain is never shorter than its size; and a cluster is freed
  only once nothing reaches it (steps 3 and 4 before 5, and the rounds
  of 5). Each FAT entry
  goes to every copy of the FAT in the same step, the first copy first.
  The dirty flag alone goes to the copies in two steps each way: set in
  the FAT the server reads, flushed, then in the others; cleared in the
  others, flushed, then last in the FAT the server reads. So that FAT
  reads dirty whenever the copies may differ, and a cut between copies
  never leaves a volume that reads clean with FATs that disagree, which
  fsimg's verify refuses ("mirrored FAT entries disagree").

  A step's writes reach the window as **runs**, each the longest stretch
  of contiguous sectors up to the most one request carries (the window's
  `max_sectors`), written as one request, and each built only when its
  turn comes, from what the medium then holds, as `fsck_fat`'s repair
  writes its steps
  ([design-fsck-fat.md](design-fsck-fat.md#the-repair-order)): the
  step's FAT sectors in ascending order, each run of them read from the
  first FAT in one request, patched with the batch's entries of that
  step alone, and written to the first FAT and then to each copy; then
  the step's directory sectors, whose images the batch holds. A run read
  at a step's turn already holds what the earlier steps wrote there,
  since they were flushed before it, so it takes only its own step's
  entries; and since each entry carries its step from the change that
  set it (above), a commit decides nothing from the medium, which its
  own earlier steps have changed. A change's bytes go out
  the same way, each run a stretch of its clusters' sectors in a row,
  cut from the request's own bytes, with a sector the bytes cover only
  in part read and patched first. So a commit holds the batch, with the
  chains its release keeps within the batch's room, and one run, however
  many sectors its steps write, and a change its request's bytes and the two sectors at
  their ends. No flush lies inside a step, so no rule orders its writes
  and a medium may land them in any order and any part; the runs change
  how many requests carry them, not which states a cut can leave. So a
  sequential copy costs one request for each `max_sectors` of its data,
  sent as the data is written, a few for each batch's FAT and directory
  sectors, and the batch's flushes.

  **Each FAT sector stands alone within its step.** Since a step's
  sectors land in any order and any part, each FAT sector a step writes
  must keep the FAT's structural rule on its own, whichever of the
  step's other sectors land with it: no allocated entry links to a free
  cluster, whether a name reaches the entry or not. Within one sector an
  entry and the entry of the cluster it links to land together; across
  two sectors nothing ties them. So no entry a step writes depends on
  another FAT sector of the same step, and two rules, one for links and
  one for frees, are all that takes: a link between two clusters the
  batch allocates whose entries lie in different FAT sectors is an
  end-of-chain mark in preparation and the link in linking, after the
  flush that makes the cluster it reaches allocated on the medium
  (step 1 above); and a release frees a cluster that its chain enters
  from another FAT sector only in a round after the one that frees the
  cluster before it, after the flush that makes that free durable
  (below). Every other link a step writes reaches a cluster that an
  earlier step allocated or that the same sector's write allocates, and
  every other free a cluster that nothing on the medium links to or
  whose one link the same sector's write removes.
  Every flush but one serves a rule above: after preparation and linking, so a
  link or a name reaches only what is on the medium; after publication,
  so a size shrinks before its chain is cut; after cutting, so nothing
  reaches a cluster that release frees; after a batch's last step, so an
  `fsync` and the finish answer only what is durable, a round of the
  release frees a cluster a chain enters from another FAT sector only
  once the cluster before it is free on the medium, and the 5 s commit
  leaves nothing in the medium's cache; and after each of the dirty
  flag's steps: set in the FAT the server reads before the others, and
  in the others, with FSInfo's hints marked unknown, before the first
  change; cleared in the others before the FAT the server reads; and at
  the finish, after the last batch, so the clean flag reaches the medium
  only after every change it vouches for. The one other is that a batch
  committed because it is full flushes after its last step too, which no
  rule needs, since the next batch's first flush would cover it; so every
  commit ends the same way, and the volume never owes a flush between
  batches.

  Every cluster a batch frees belongs to a chain that no name reaches: a
  removed file's, once no fid names the file ("Removing a file" below),
  or the tail that a shrink's cut leaves; once cutting is flushed,
  nothing on the medium links to its first cluster. The server keeps
  such a chain as its first cluster alone, and frees the chains in
  **rounds**, one in each batch's release step, each a pass over the
  chains waiting, with the flush after the batch's last step between
  one round and the next. While chains wait after a commit, the volume
  commits again at once, before it takes another request, a batch that
  holds those chains alone, so every commit the volume makes ends with
  no chain waiting. A round frees each chain from its first cluster on,
  following it on the medium as the earlier steps and rounds left it: it
  reads the run that holds the chain's next entry, frees the chain's
  entries that lie in that run, and writes the sectors it changed, to
  the first FAT and then to each copy, before it reads another, and a
  chain that comes back to a sector it left reads what the round wrote
  there. Where the chain crosses into another FAT sector, the round
  writes the cluster it enters as an end-of-chain mark instead of
  freeing it, follows that cluster's old link on, and keeps the cluster
  as a chain of its own, which the next round frees: the entry that
  linked to it lies in another sector of this round, which a cut may
  leave unwritten while this one lands. So every sector a round writes
  frees only clusters that nothing on the medium links to or whose one
  link the same write removes, and a cut anywhere in a release leaves
  of each chain pieces that are allocated, each ending in an
  end-of-chain mark or at the chain's own end and reached by nothing:
  lost clusters, which `fsck_fat` names or keeps
  ([design-fsck-fat.md](design-fsck-fat.md#lost-chains)), and never an
  allocated entry that links to a free cluster, which the ownership
  check (below) refuses as it refuses a crafted one, reached by a name
  or not, and which the crash states' oracle therefore never meets
  ([design-crash-states.md](design-crash-states.md#the-checks-of-one-state)).

  Each chain waiting is an item of the batch's room ("A batch's room"
  below), so the chains a round keeps are held within it: a round makes
  a cluster it enters a chain of its own only while the room left holds
  one more, and otherwise stops the chain there, leaving the cluster it
  entered as it is, as the chain's first cluster for the next round, in
  the place the chain had. A round frees at least the first cluster of
  every chain it starts with, room or none, so the release ends, and it
  holds one run and its chains, never a chain's clusters, so freeing or
  shrinking a file of any length needs no more memory than a short one.
  A chain whose clusters lie in a row, as a long copy leaves them,
  crossing N FAT sectors, takes two rounds while N is within the chains
  the room holds and a round more for each such count beyond, and each
  sector it crossed into is written twice. A release that freed a sector
  at a time with a flush between, the other order a cut cannot break,
  would take a flush for every FAT sector of the chain, 8,192 for a
  4 GiB file of 4 KiB clusters on FAT32. A batch chooses what it frees
  only when it commits, after every allocation it makes, so a cluster
  freed in a batch is allocated again only in a following batch, after
  this batch's last flush, and a cut before the frees reach the medium
  leaves every old entry naming only its own data. A clean unmount
  commits its last batch, clears the dirty flag after it, and flushes
  once more.

  So a power cut or a removal at any point leaves names and chains,
  lost ones included, that reach only allocated clusters, with no
  cluster in two chains or under
  two names, each directory's `..` naming the directory that holds its
  name, and every byte within a file's size one written to that file;
  loses at most the batch the cut finds unfinished, the one changes are
  filling or the one being committed, whose files may hold old or new
  bytes block by block, since its changes sent their bytes as they were
  made, and their old or new sizes, and whose names,
  added, removed or renamed, may each be found whole, missing or under
  their short name alone, so that a file the cut batch renames may be
  under its old name, its new name or none, and a name found missing
  may leave its long-name entries live without their short entry, which
  `fsck_fat` removes ([design-fsck-fat.md](design-fsck-fat.md)); loses
  whole a growth that spans batches ("A batch's room" below) and is cut
  before its last, its file left at its old size with a chain the
  earlier batches lengthened; and
  leaves at most lost
  clusters, the clusters of a name found missing among them and the
  pieces of a chain whose release the cut found begun, and chains
  longer than their files' sizes, whose clusters past the size are the
  file's own, allocated and reached by no other chain or name. A volume
  whose flag is clear has no change half made. FAT16's and
  FAT32's entries, two and four bytes at aligned offsets, never straddle
  a sector, so each entry's write is whole. A write that fails, of a
  change's bytes or of a batch, or a flush that fails, is a cut: the
  volume ends, `none failed`, its requests
  answering `eio` and the writes it had answered but not committed lost,
  and the medium mounts read-only as dirty when it next mounts. A volume
  found dirty, or whose FAT records a hard error, mounts read-only and
  reports it, so the files can be copied off and the volume repaired by
  `fsck_fat`, on erXos ([design-fsck-fat.md](design-fsck-fat.md))
  or on another machine, never by a guess of the server's. Every guarantee above rests
  on the medium's flushes, and on the volume's chains and names starting
  as the batches keep them, so a FAT volume mounts writable only under the
  drives' writable rule: its one flush, sent before it writes anything,
  answered `ok`, it is FAT16 or FAT32, not dirty, recording no hard error,
  on FAT32 mirroring its FATs, small enough for the ownership check and
  passing it (below), and no other format the build writes
  has its signature on it; a flush
  that answers `enotsup`, a medium that cannot flush, as a USB medium that
  refuses SYNCHRONIZE CACHE is
  ([design-usb.md](design-usb.md#the-scsi-subset)), mounts it read-only
  with `flush`, and any other answer refuses the mount with nothing
  written ([design-drives.md](design-drives.md#the-writable-rule)). Its
  last batch, and the dirty flag's clearing, are written at the volume's
  finish, which `eject` and the machine's ordered end send
  ([design-drives.md](design-drives.md#finishing-a-volume)).

* **A batch's room.** A batch holds three kinds of item: the FAT entries
  its changes set, each with the step that writes it ("Durability"
  above), the image of a directory sector for each step that rewrites
  it, and the chains it is to free, each as its first cluster;
  it holds no file data and no zeroes, which its changes have written
  already. What it may hold is its **room**, the bytes a garbage
  collection may count for those items, which the volume derives from
  its memory bound and hands the batch at mount
  ([design-drives.md](design-drives.md#time-and-memory)): each item costs
  what the volume's measurement finds one holds at most, in heap words
  and binary bytes, a commit's working copy of it included, each counted
  as a collection counts it. Every item enters through one
  admission, `erx_fat_dir`'s private `admitted/2`, before it is made.
  The batch is opaque to the volume, and an allocator call changes only
  an allocator, which nothing but `erx_fat_dir` puts in a batch, so no
  other module can make a batch hold more. A change asks the admission for
  each directory image before it builds one, and for each allocator call
  that adds to the batch at the most that call adds, N entries and the
  one that links them for a growth of N clusters, an entry and a chain
  for a cut, a chain for a removed file's release. The admission answers
  `full` when the room left does not hold the item. A change writes
  nothing itself, it answers the runs for the volume to write, and it
  answers a new batch only once all of it is admitted, so `full` leaves
  the batch as it was: the volume commits it and runs the change again,
  on the empty batch. So no
  batch holds more than its room at any moment of a change or of a
  commit, however the volume's free clusters are scattered, however far
  past a file's end a write lies and however many names a burst of
  changes makes, and the bound counts no worst case of one change. A
  change that does not fit even the empty batch answers `eio`; the room
  a volume derives holds the largest change the format allows, a rename
  of a directory between two directories whose old and new names each
  take 21 slots across sector boundaries, many times over, which a test
  checks.

  A **growth**, a write past the end of its file's chain or a truncate
  that lengthens the file, is the one change whose items grow with its
  request, so it goes in **parts**, from the lesser of its offset and
  the file's size. Each part covers the next bytes of the file, at most
  `p9_io_max` of them and no more than the clusters the admission holds,
  at least one: it writes them in the clusters the chain has and in new
  clusters it links to the chain's end, and answers the runs that fill
  them, the request's bytes or zeroes, which the volume writes before it
  runs the next part from the byte this one reached. A part answers
  `full`, and the volume commits and runs that part again, when the
  admission holds no cluster for it, when it would link its new run to
  a cluster the batch has cut ("Durability" above), or when it needs
  more clusters than are free while the batch holds chains waiting for
  their release (below); each commit takes its cause away, since the
  empty batch's room holds a part of one cluster, holds no cut and
  holds no chain waiting, so a part runs at most twice. That byte is all
  a growth carries from part to part; what the parts before it made is
  on the medium and in the chain. A commit between parts, or after a
  `full`, ends the volume's callback, and the request goes on in the
  next one from that byte, so the batch the commit wrote is unreachable
  while the next fills ([design-drives.md](design-drives.md#time-and-memory)).
  A part publishes nothing of its file but its first cluster when the
  file had none, and the last part publishes the new size and time. So
  between two parts, and in every batch a growth spans, the file's chain
  is longer than its size, which a cut may leave anyway (above), and no
  batch holds a size that is neither the file's old size nor its new
  one, as the crash oracle's rule for a cut operation requires
  ([design-crash-states.md](design-crash-states.md#acknowledgements-and-obligations)).

  A growth asks before its first part whether the volume has the
  clusters it needs, as FreeBSD's msdosfs refuses a hole it cannot fill
  from its count of free clusters (`deextend`,
  `sys/fs/msdosfs/msdosfs_denode.c:528-531` at `release/14.3.0`). The
  allocator keeps that count: the ownership check's first pass counts
  the free entries at mount (below), each cluster the allocator takes is
  one less, and each one a release frees one more; it lives in the
  allocator the batch carries, so a batch that `full` leaves as it was
  keeps its count as it was. A growth that needs more answers `full`
  while the batch holds chains waiting for their release, so the
  commit frees them and the growth runs again, and `enospc` otherwise,
  with nothing written; a create or a mkdir that grows its directory
  asks the same. `enospc` is answered there alone, before anything is
  written. The count decides only whether a growth starts: each
  part's search still takes only clusters whose entries are free on
  the medium and in the batch, and one that finds too few answers
  `full` while chains wait, and otherwise has found the count wrong
  after earlier parts may have written the file's bytes and committed
  its clusters, which no refusal could undo: that is a consistency
  failure, not a refusal, so the request answers `eio` and the volume
  ends `failed count`, as a crash ends it, which ends its medium's
  mounts; the volume mounts again with its medium at the next walk,
  under the dirty flag's rule, its check counting afresh
  ([design-drives.md](design-drives.md#time-and-memory)). A
  wrong count so costs its medium's mounts, never a cluster in two
  chains. So a
  growth that starts ends, unless the medium fails or the count was
  wrong, either of which ends the volume, and a write or
  truncate refused `enospc` leaves its file as it was, as FreeBSD leaves
  a file whose `write(2)` failed at the size it had (`vn_write` passes
  `IO_UNIT`, `sys/kern/vfs_vnops.c:1180`, and `msdosfs_write` then cuts
  the file back, `msdosfs_vnops.c:814-819`).

* **The FAT's second entry and FSInfo.** The server writes the FAT's
  second entry only to set the dirty flag and to clear it, and never sets
  its hard-error flag, the mark another system leaves there after a disk
  error (its meaning as the specification gives it is unverified here).
  The top four bits of a FAT32 entry are reserved: the server takes an
  entry's value from its low 28 bits and writes every entry, the first
  two included, with its top four bits as it read them, as the
  specification asks of writers (unverified here). A FAT32 volume's
  FSInfo sector holds two hints, a count of free clusters and the cluster
  to search from for the next free one, each `0xFFFFFFFF` when unknown;
  they are untrusted input, and the server reads neither, finding free
  clusters in the FAT itself. It never writes a free count, which would
  have to be exact at every cut, and the batches do not keep it so (the
  allocator's count, "A batch's room" above, is of the volume as its
  batch leaves it, not as a cut does): the
  dirty flag's step writes both hints `0xFFFFFFFF`, the count stays so,
  and the finish's batch writes in the last round of its release a
  next-free hint
  that is a free cluster of the volume (FreeBSD's `fsck_msdosfs` reports one in
  use while any is free, `sbin/fsck_msdosfs/fat.c:1318-1330`, and `fsck_fat`
  follows it), the first one the allocator's
  next-fit search would take from the cluster after the last one the
  mount allocated, wrapping past the volume's last cluster to its first,
  which is free once that batch is written since the search counts no
  cluster the batch names; or leaves it unknown if the mount allocated
  none or no cluster outside that batch is free before it. So every FSInfo sector the server leaves passes fsimg's check, which
  accepts a count that is unknown or exact and a hint that is unknown or
  names a cluster of the volume (`lib/formats/fat/verify.c:176-180` at
  fsimg `b6c1ea2`), and the next system to mount the volume counts the
  free clusters again. A FAT32 volume whose `ExtFlags` turn mirroring
  off keeps one active FAT, which the field's low four bits name
  (unverified here): the server reads that FAT, failing the mount when it
  names no FAT of the volume, and mounts the volume read-only (`mirror`),
  since the batches write each entry to every copy and a second rule for
  a volume of one live copy has no consumer.
* **The ownership check.** The batches keep every cluster in at most one
  chain and every chain under at most one name, and keep each `..`
  naming its directory's parent, but only from a volume that starts so.
  A crafted volume can give two files one chain, so that writing one
  rewrites the other and removing one frees clusters the other still
  reaches, or give a directory a `..` that skips its parent and so slips
  a move past the rename check below. So before a FAT volume mounts
  writable, after the writable rule's flush and before it writes
  anything, its process checks that the volume's names and chains form
  one tree, in three passes:
  1. reading the first FAT once from start to end, it marks in one set
     every cluster that another cluster's entry links to, finds a
     cluster linked to twice and an entry whose value is neither free,
     bad, an end-of-chain mark nor a cluster of the volume, and counts
     the free entries, the count the allocator starts from;
  2. walking the directories from the root, each once, it marks in a
     second set the first cluster of every name, the root's on FAT32
     first, and finds a first cluster that is no cluster of the volume,
     one named twice, one that the first set holds, a subdirectory whose
     first cluster is 0, and a directory whose `.` does not name its own
     first cluster or whose `..` does not name its parent's, 0 for the
     root, as the specification writes it on FAT32 too;
  3. reading the first FAT again, it finds a cluster that either set
     holds and whose entry is free or bad.

  A finding mounts the volume read-only with `tree`. Two chains that
  share a cluster either meet at a cluster that two entries link to, or
  one starts at a cluster that the other's entry links to, or both start
  at one cluster that two names give; a loop reached from a name comes
  back through a cluster linked to twice or through the name's first
  cluster; and a directory reached twice is a first cluster named twice.
  So a volume that passes holds disjoint chains, each from one name and
  each reaching only allocated clusters, and directories that form one
  tree whose `..` entries name their parents. A chain that no name
  reaches, lost clusters or a loop of them, passes and is left alone:
  its entries are not free, so the server never allocates its clusters,
  and nothing reaches them. One that links to a free cluster does not
  pass, reached by a name or not, since the server could allocate that
  cluster to a file and leave it in two chains, which a repair that
  names the lost one would turn into two files sharing a cluster; so
  the batches never leave one, a release cut in its middle included
  ("Durability" above), and the check needs no walk of the chains to
  tell lost ones from reached ones. A file whose chain is longer or shorter than
  its size passes too, since its clusters are its own either way, and a
  read or write past its chain's end answers `eio`. Each set holds one
  bit per cluster and is sized from the boot sector's count before the
  check reads a sector, and the two together stay within half of
  `media_volume_bytes`, so a volume of more than 4,194,304 clusters,
  128 GiB of 32 KiB clusters, mounts read-only with `too large` without
  being read. The directories the walk has found and not yet walked wait
  on a stack of two 8-byte slots each, the first cluster and its parent's,
  within an eighth of it, 16,384 of them, and a volume whose walk
  would hold more also mounts read-only with `too large`. The sets and the
  stack are arrays outside the process's heap, sized before the check reads
  a sector, which the bound counts at exactly that size; each pass over
  the FAT reads it in runs of as many sectors as one window request
  carries (the window's `max_sectors` as the drive's window proxy clamps
  it, 32 KiB over USB), at most 32 KiB,
  so a medium that costs a round trip a request is not read a sector at
  a time, and builds no list of its sectors or entries; a directory is read within the size the read path admits,
  so the rest of what the check holds is the same for every size of
  volume. The check runs in a process of its own, which the volume
  spawns and links under the volume's spawn options and memory bound,
  which reads the medium through the drive's window proxy, writes
  nothing, and answers its findings and the free count, and ends; the dirty flag's
  first-finding check runs the same way, and a check that ends without
  answering keeps the volume read-only. So the sets, the stack and the
  binary heap they grew end with that process, and the volume's own
  process, which serves every request after, never held them
  ([design-drives.md](design-drives.md#time-and-memory)); from then on
  the batches keep what the check found. A read-only mount does not run
  it, since a read follows a chain with checked bounds and writes
  nothing.
* **Removing a file.** A removed file's name goes in its batch's
  preparation step, and its chain waits for its release until the last
  fid that names the file is clunked, then goes to the release step of
  the batch that next commits, as FreeBSD's `msdosfs` frees a removed
  file's clusters only when its last reference ends (`msdosfs_inactive`,
  `sys/fs/msdosfs/msdosfs_denode.c:664-668` at `release/14.3.0`). Until
  then the file reads and writes as before through its fids, with its
  path, its first cluster and its size kept by the server but out of
  the table's key by place (see "File identity and version" under
  [Read-write storage](#read-write-storage)), so a name created later in
  the slots it held is another file, with a path of its own, and a write
  through the removed file's fids changes no directory entry; a run it
  grows is allocated and linked as any file's but reached by no name. A
  name a rename replaces is removed the same way, and so is a
  directory, removed or replaced: its chain waits until the last fid
  naming it, an open listing's included, is clunked, so a listing's
  later pages read the directory's own clusters, which hold none of
  another file's bytes or names. While its chain waits, such a
  directory serves only `readdir`, `getattr` and `clunk`: a walk from
  it, a create, a mkdir or a rename into it, and a rename of it, answer
  `enoent`, as
  FreeBSD's `ufs` answers every lookup in a directory whose link count
  is zero (`ufs_lookup_ino`, `sys/ufs/ufs/ufs_lookup.c:220-221` at
  `release/15.1.0`) and its `msdosfs` a create or rename into one whose
  entry `msdosfs_rmdir` removed (`msdosfs_lookup.c:402-443`, the
  `de_refcnt` that `msdosfs_vnops.c:1469-1477` describes), and as
  POSIX's `rmdir` requires: once the last link is removed while the
  directory is open, "no new entries may be created in the directory"
  (POSIX.1-2024, `rmdir()`, DESCRIPTION). This holds by construction:
  a change finds its file and its parent only through the table's key
  by entry place, which a removed file or directory has left, so
  neither is ever the file a rename moves nor the parent a change
  writes into, and no name is ever written into clusters that a last
  clunk frees and a later file is given. So a session that maps
  a file keeps reading it while the file is removed or replaced, and no
  fid ever reads or writes a cluster or an entry another file has since
  been given. A cut before the release leaves those clusters lost, which
  the guarantees above allow; the finish releases them, since no request
  reaches the volume after it.
* **Renaming.** A rename onto an existing name removes the replaced
  name's entry and the renamed file's old entry in the batch's
  preparation step and publishes the renamed file's new entry in its
  publication step, as above. A directory renamed onto a directory that
  holds entries fails with `enotempty`, onto a file with `enotdir`, a
  file onto a directory with `eisdir`, and a directory into its own
  subtree with `einval`, as POSIX's `rename` answers them (unverified
  against FreeBSD's source here); the last is found by walking the new
  parent's `..` entries to the root, which the ownership check and the
  batches keep naming each directory's parent, at most as many steps as
  the volume has clusters. A directory moved to another parent has its
  `..` entry rewritten in the batch's linking step, between its old
  name's removal and its new name's publication.
* **Directory growth.** A new name takes the first run of free slots in
  its directory, deleted or never used, long enough for its long-name
  entries and its short entry, written in the publication step. Where no
  run is long enough, the server appends as many clusters as the name's
  entries need beyond the free slots that end the directory, a run of
  its own whose zeroes the change writes when it is made, preparation's
  bytes, and which is linked in the linking step, and the name's entries, which may begin in the old last cluster and
  end in the new run, are written in the publication step, as FreeBSD's
  `msdosfs` counts the clusters a new entry needs past the directory's
  end (`createde`, `sys/fs/msdosfs/msdosfs_lookup.c:655-660` at
  `release/14.3.0`). A name takes at most 21 slots, twenty long-name
  entries and its short entry, 672 bytes, so one name grows a directory
  of 512-byte clusters by at most two. The reader holds names read to
  the same bound: it takes a long-name sequence as a name only when it
  has at most twenty parts and its name at most 255 UTF-16 units, the
  most a name may have; a longer sequence names nothing, so its short
  entry is
  read under its short name and a remove or a rename selects that entry
  alone, leaving the parts where they lie, as any orphaned part is. So
  no name the server selects takes more than 21 slots. A directory is never compacted, so
  no entry of a live name moves. FAT16's root directory has a fixed
  number of slots, and a name that finds no run in it fails with
  `enospc`.

  A change reads its directory once, a run at a time through the
  metadata cache, and keeps of
  it only the slots it selects, each as its sector and offset, noted as
  the read passes it: a lookup, for a remove, a rename's old name or the
  name a rename replaces, the slots of the name it finds; a placement
  the first free run long enough for each form its name may take, its
  short entry alone and its long-name entries with their short entry,
  since which it writes is known only once the read has met every short
  name of the directory, each run with the slot after it, and, for a new
  short name, which numbered tails of its basis are taken, a set of
  fixed size; and with them the directory's count of slots, its end
  marker and its first cluster, from which a growth finds the last
  cluster it links to. The read notes the free slots past the end
  marker as it notes any other, so a run that starts at the marker is
  found as any other, and a run that reaches past the marker has its
  slots from the marker to the one after it zeroed in preparation, so
  nothing the medium holds past the old marker is read as a name. A run
  of at most 21 slots and the slot after it lie in at most three
  sectors, the clusters a growth appends included. So a create, a
  mkdir, a remove or a rename holds the same of its directory whatever
  the directory's size, and never the list of its sectors, 4,096
  numbers and 64 KiB of heap for a directory of 65,536 entries
  ([design-drives.md](design-drives.md#time-and-memory)). A walk reads
  its directory the same way and keeps only the name it matched. Every
  read of a directory, a walk's, a change's and a listing's, stops at
  its 65,536th slot, the most entries a directory holds ("Attributes",
  above), as if the directory ended there, so a chain longer than that,
  which only a damaged or crafted volume has, costs no read past 2 MiB
  of directory, and a create or mkdir in it fails with `enospc`.
* **Listing.** A listing is read a page at a time, as 9P's `readdir`
  asks for it: the media tree's open of a directory holds the volume
  and the directory's node, and each `readdir` asks the volume for at
  most min(64, `Max`) names from its offset, where 64 is
  `media_list_entries`, a `limit` of `abi/formats/probe.txt`, and `Max`
  is the most the callback asks for. An offset is a slot's index in the
  directory, 0 for the first page, and each name a page answers carries
  the index of the slot after its short entry, the offset that the next
  `readdir` sends.

  The handle keeps one number, the directory's end, the least of its
  end marker's index, its count of slots (FAT16's root's fixed count,
  or its chain's clusters' slots) and 65,536, the most entries a
  directory holds, where every read of a directory stops (above), so
  neither finding the end nor an offset's reach along the chain passes
  2 MiB of directory, whatever the chain's length. A `readdir` at offset 0, and the first `readdir`
  of a handle at any offset, finds the end afresh, reading the
  directory once, a run at a time through the
  metadata cache, so a listing started again sees
  the directory as it is then: a `rewinddir` sets the next read's
  offset to 0, and POSIX requires that it "cause the directory stream
  to refer to the current state of the corresponding directory, as a
  call to opendir() would have done" (POSIX.1-2024, `rewinddir()`,
  DESCRIPTION). An offset at or past the end answers an empty page
  before anything is read, so no offset reaches past the directory's
  slots, FAT16's root's into the data area included, nor the stale
  slots past its end marker, and no offset's size drives a loop.

  Otherwise the volume follows the directory's chain from its first
  cluster to the sector that holds the slot before the offset, a run of
  the FAT at a time as a read does, reads on through the metadata cache
  a run of the directory's sectors at a time, as many as lie in a row,
  across clusters whose chain runs in a row, and at most a run, until the page holds its names or
  reaches the end, answers it, and keeps
  nothing of the directory after: no listing, no cursor and no list of
  its sectors lives between two pages. A page lists a name only when
  the name's first slot, its first long-name entry or, for a name with
  none, its short entry, lies at or after the offset. Every offset the
  volume answers follows a short entry, so in a directory unchanged
  between pages the slot before a nonzero offset is a short entry or a
  free one. Where it is a long-name entry, the offset lies inside a run
  that began before it, through a name made in those slots between two
  pages or an offset a client made up, and the page skips the rest of
  that run, the long-name entries that go on counting its sequence down
  and the short entry after them, and lists nothing of it; a run that
  starts at the offset with a sequence's first entry is read as any
  other. So a page never lists a name under its short name for want of
  the start of its long name.

  A directory is never compacted, so an offset stays a place in it, and
  a name made or removed between two pages, or after the end was last
  found, is listed or not: POSIX leaves unspecified "whether a
  subsequent call to readdir() returns an entry" for a file "removed
  from or added to the directory after the most recent call to
  opendir() or rewinddir()" (POSIX.1-2024, `readdir()`, DESCRIPTION). A
  name made between two pages in slots that begin before the later
  page's offset is never listed by that pass, and never under a name
  that is not its own. Each name of a page that no fid names
  gets a path drawn for the listing alone ("File identity and version"
  under [Read-write storage](#read-write-storage)), as every listing's
  has. So a listing holds at most one run and one page beside the
  cache, whatever its directory's size, and costs a reach along the chain for each page,
  which grows with the offset as a read's does.

**Reads reach the window as runs.** A read asks the window for the
sectors that hold the bytes it answers, each stretch of them that lies in
a row on the medium, up to the most one request carries (the window's
`max_sectors`, at most 64 KiB), as one request, and a write reads no
sector it covers whole. A walk along a chain reads the FAT the same way,
from the sector of the first entry it needs as many sectors as the links
it still follows fill when they lie in a row, at most a run, so the links
a run holds cost no request. A file's clusters are read from the medium
alone, since no batch holds file data, and only the FAT and directory
sectors a read meets are read through the batch's entries and images.
**The FAT and directory sectors are kept** in the volume's metadata
cache ([The metadata cache](#the-metadata-cache)), both as their bytes,
and file data is not: a FAT sector and a directory sector are metadata,
a file's cluster is data, which no volume's cache keeps. A
walk, a lookup, a listing and the allocator read every FAT and
directory sector through it, and ask the window only for the stretches
it does not hold, so a directory a lookup read once costs the next
lookup no request, and a chain a walk followed costs the next walk none.
Every write of the volume passes the plans' one writer, which hands each
written run to the cache once the window answered it `ok`; that is the
only thing that keeps it right, since no write reaches a mounted volume
from outside it (below). A request holds at most one run beside the
bytes it answers; what the cache holds is charged to
`media_cache_bytes`.

**A read resumes from its file's chain position.** What a read keeps is
where it reached: the volume's table of nodes holds, with each file's
node, the index and number of the last cluster a read of the file
reached, and a read that starts at or after that cluster walks on from
it instead of from the file's first cluster, as FreeBSD's `msdosfs`
keeps the last cluster `pcbmap` mapped in each denode's cluster cache
(`fc_lookup`, `fc_setcache(dep, FC_LASTMAP, ...)`,
`sys/fs/msdosfs/msdosfs_fat.c:184-255` at `release/14.3.0`, SHA-256
`46c4293893d2c793ebcbe9f5ff083f722244c0e0735004ac64394c44c3409e4c`). So
a file read in order follows its chain once, and each request reads the
FAT sector or two of its own links. The position is per file, not per
fid: two readers of one file at different offsets each walk from the
first cluster when the other's read moved the position past them. One
owner keeps it right: only erx_fat's `read/4` and a write's
`with_contents/3` answer a node holding a position, and the position holds only while the FAT links of the file's
chain from its first cluster to that cluster are the ones the read
followed. A write walks from the position as a read does, and answers its node
with the position it reached: an overwrite in place changes no link,
and a growth links only past the chain's old end, so the links from the
first cluster to the position stay the ones the write followed, through
the batch's entries where they are new. So a file written in order, one
cluster a request, follows its chain once, not once from its first
cluster per request. A cut, and a node named or removed, answer the
file's node without a position, and the volume replaces the table's node with that one; no
other change touches the chain, since a writable mount's ownership check found every chain
disjoint and loop-free and a batch links only free clusters, a removed
file's chain is released only once its node has left the table, and a
read-only mount changes nothing. No write reaches a mounted volume from
outside it: a writing open of the raw tree finishes the volumes it
covers first ([design-drives.md](design-drives.md#raw-sectors)), and the
table goes with the volume's process. The node also keeps what the loop
check found, so that it need not run again: a check that meets the
chain's end proves the chain holds no loop, and from then on no read
through the node checks; until then each check follows twice as many
links as the one before, at least the read's own bound, so it refuses
exactly what that bound refuses, and at most one more than the file's
clusters. A check that follows the chain to where the file's size ends
and finds it running on, or that meets its mark again past the read's
bound, finds a chain no check will see end, and from then on each check
follows only the read's own bound, what every check cost before. A file
whose chain ends where its size says is so proved loop-free within about
the logarithm of its clusters' reads, its checks following at most about
twice its chain in all; no chain makes the checks cost more than twice
the read's bound for more than about as many reads; and a read through a
positioned node answers exactly what a read through a fresh node answers.

A FAT image is untrusted input like any other: the boot sector, the FATs,
the directories and the long-name chains are decoded with checked bounds,
a cluster chain is followed at most as many steps as the volume has
clusters, counted from its first cluster even when a read resumes from a
chain position, a read refuses a chain that meets a cluster twice by its
last cluster (erx_fat's module documentation, "Reads"), so a loop ends with
`{error, eio}` and never answers a loop's clusters, and the decoders have a fuzz
target on the host's stock OTP. fsimg, the FAT server's oracle, creates
FAT images for the server to read and checks every image the server
writes with its verify (`fsimg W`).

**The record volume's one reader.** One file of the boot medium's
record partition is read on the target: root's `authorized_keys`
([design-ssh.md](design-ssh.md#roots-login-keys-on-the-medium)). The
storage domain that serves `system` reads it when the tree that serves
its keys is first read, which root's session does only while it has no
home copy of them, through the read-only `record_volume` window, which its block service starts
exactly when the manifest gives the domain that window: on erXos's
kernel from the device service's derivation (PW1), and on
Fiasco from the sixth word, `record_volume`, of the domain's
`-erx_record system_image`, which the domain library writes only for
the holder of the manifest's window
([design-fiasco.md](design-fiasco.md#the-booted-slot)). It reads the
file with `erx_fat_read`, the pure read
core of the FAT format that the FAT server above reads through too,
in the FAT server's application `erx_fat`, a library application with
no `mod` that the storage domain's release names beside `erx_storage`:
`root_file(ReadSector, Name, MaxBytes)` takes a function that reads one
sector of the window, the long name and the size bound, and answers
`{ok, Bytes}` or `{error, Finding}`, one of the closed set of
[design-ssh.md](design-ssh.md#roots-login-keys-on-the-medium). Stage 2 of
SSH builds it, and the FAT server, which comes later, is built on it. It
is called as functions and serves nothing of the volume; only the keys the file names leave the domain.
No FAT server runs on the record partition and nothing writes through
the window. The read core admits the volume only as the layout makes
it: 512-byte sectors and one-sector clusters, every region inside the
partition, the reserved area covering the reset count's sector
(`medium_record_count_start`), so neither FAT nor the root directory
holds it, and the data area starting at the record's sector
(`medium_record_select_start`), so its clusters are the layout's and no
other. It looks the file up in the root directory alone, by its long
name, compared as above; refuses an entry that is a directory or a label
and a size past 16 KiB before it reads a cluster; and reads exactly as
many clusters as the size needs, at most 32, each link a cluster of the
data area; a cluster seen twice, a link outside the
data area and an end of chain before the size's clusters are each `does
not read`, and the chain past the size's clusters is not read, so whatever the FAT holds, the read is a bounded number of
sector reads. It answers exactly the bytes the directory entry's size
gives, so the slack of the last cluster, whatever it holds, never
reaches the decoder. A sector read the window refuses ends the reader
with `read failed`, which is not a finding about the file
([design-ssh.md](design-ssh.md#roots-login-keys-on-the-medium) has the
tree answer it `eio`).

A file may lie anywhere in the data area, the rest of the record's erase
unit (`medium_erase_sectors`, aligned from the partition's start)
included: a host's FAT driver commonly puts a new file right after the
record, the volume's only other file, and no cluster is marked bad. The
record's own cluster is the record's file's, so no FAT writer allocates
it. A host writing beside the record can still tear the record within
their shared erase unit, a card pulled mid-copy among the ways; the
card is then written again, a residual in `TODO.md`. Root's keys are
read from the medium only until the first boot imports them into root's
home ([design-ssh.md](design-ssh.md#roots-login-keys-on-the-medium)).

The reader runs in a process of its own, spawned and monitored by the
tree's one holder, a process linked to the `login_keys` mint under
`erx_storage_sup`, which publishes the first of the reader's result and
its end once for the incarnation, so the domain serves `system` and its
other trees without waiting for it
([design-ssh.md](design-ssh.md#roots-login-keys-on-the-medium) gives the
tree's lifecycle). It writes nothing, so a power cut or a restart finds
the partition as it was, and the next start reads it again.

### System updates

**A trial writes nothing but the record and the reset count.** On a
trial boot the block driver's write path refuses every write except to
the record's window and the reset count's, and every file system mounts
read-only and writes nothing: F2FS replaying its roll-forward records in
memory alone ([design-f2fs.md](design-f2fs.md#read-only-mounts)), which
after the freezing checkpoint find none, littlefs and FAT without
writes. Writers get `{error, erofs}`, which a release's health
checks tolerate. The block driver reads the boot value from the machine
page through its runtime, so the rule holds whatever the storage services
and the system domain do. A failed trial therefore leaves the data
partition and the vault's partition as the committed system left them,
with nothing to undo.

**The slot writer** is one domain of its own, running a small Erlang
release from the boot image. It holds the only writable windows on the
slots' partitions, the boot and the system partition of each, and the
only writable windows on the record partition, one on the record's
sector and one on the reset count's, each a window process of the
block driver exported to it, and the update service in the system domain
holds its only facet. Before every write it reads the record from the
medium and the boot value from the machine page, and decides what it
allows by one pure function over the two, from facts it reads itself.
The update service decides what it asks for by the same two facts and
the check of the spare. The update has two rows:

| State | Boot value and record | The slot writer allows | The update service |
| --- | --- | --- | --- |
| `normal(C)` | `normal(C)`, the record naming `C` | writes to the other slot's two partitions, the spare | checks the spare against its manifest and reports it as bootable or not; to install an update, writes the system partition's image and then the boot partition's into the spare and its manifest into the manifest window last, checks the spare whole, and only then asks the system domain for an ordered end with `trial`, whose freezing checkpoints put every write the services acknowledged in a completed checkpoint that a mount without roll-forward reads ([design-system.md](design-system.md#shutting-down)) |
| `trial(S)` | `trial(S)`, the record naming the other slot | one commit, rewriting the record to name `S` | once the trial is healthy, with at least 60 s of the lease left, asks the slot writer for the commit, then asks the system domain for an ordered end with `reset` |

Every other pair of boot value and record allows nothing and asks for
nothing: an `unknown` boot value, an unreadable record, and a boot value
that names a slot the record does not, as when a firmware falls back to a
complete spare and boots it normally while the record names `C`. A commit
therefore applies only from the trial state, so no boot commits a slot
that has not passed a healthy trial, whatever the firmware boots (U2).

The table decides writes alone: a read of a slot or of the record and a
flush change nothing, and are always allowed. A **commit** is one request
that rewrites the record, flushes it and reads it back, so the flush and
the read-back belong to the write the table allowed and need no row of
their own; it answers `ok` when the record reads back as written. A
rewrite is never repeated: once the record names `S`, a trial of `S`
matches no row that allows a write to the record. Nothing records an
update's progress: a commit is the record naming `S`, a failure the
record still naming `C` after the trial, and a spare whose write was cut
short fails its check and is written again by the next install. The
update service starts a trial only when asked to install, so a failed
update is never retried on its own.

**Two partitions, one slot.** The table names a slot, never a partition:
the medium layout pairs each slot's boot and system partitions, so
`normal(C)` allows writes to both of the spare's and to nothing of
`C`'s, and no state pairs one slot's boot partition with the other's
system partition. A power cut inside or between the two partitions'
writes leaves a spare whose manifest window holds what it held before,
an earlier manifest or zeros, while the check of the spare covers both
partitions' hashes, so the spare fails its check until an install has
written both partitions and then the manifest; the committed slot was
never written and still boots (U1, U3, U5). The system partition's
image carries its hash tree, and the manifest the update writes into the
boot partition records the image's length and the tree's layout and
root hash ([The `system` tree](#the-system-tree)), so the manifest
pins the system partition as it pins the boot image. The storage domain serves
the booted slot's system partition and the slot writer writes only the
other slot's, so no write reaches a partition while it is served.

**The reset count.** Beside the record lies the **reset count**: the
number of consecutive boots that ended unordered, by a fault of the
system domain, its halt outside an ordered shutdown or a missed watchdog
deadline. An unordered end leaves no time to write, so the count is kept
from the boot's side: the update service has the slot writer add one to
it early in every boot, before the network domain or any user domain
exists, and set it to zero at an ordered end and at the first successful
login at any line, typed or automatic, a development build's automatic
logins of `root` at the UART and the host link included. A count past three when it is read makes the system release boot
its rescue configuration, the console, a login and the services a login
needs, with no user domain and no network
([design-system.md](design-system.md#boot)). The slot writer alone
writes the count, as it alone writes the record; it saturates at its
largest value, and a count that does not read as one of its encodings is
taken as past three, so a torn count errs toward rescue. The count lies
in a sector of its own, which no firmware reads, so the update's table,
which decides writes that choose a boot, does not govern it: the slot
writer writes the count on every boot whose value is `normal` or
`trial`, a trial's included, since it changes no slot and names no slot
to boot.

**A trial is supervised from the kernel's first decision.** The kernel
takes a machine lease of `erx.trial_deadline` at its early device-tree
pass, as soon as it knows the boot is a trial
([design-kernel.md](design-kernel.md#console-log-and-panic)), and holds it
until the machine ends. While the lease is held, every end of the machine
is a reset (K19): a panic, a call of `halt/0`, a request for another trial
and the deadline all reset the machine, which then boots the slot the
record names. The kernel's watchdog, which the system domain's runtime
pets, runs on a trial as on every boot, so a hung system runtime resets
too, and on a board with a hardware watchdog the platform layer reloads it
from the kernel's own timer for as long as the kernel runs, so a hung
kernel resets as well ([design-kernel.md](design-kernel.md#the-watchdog),
[design-platforms.md](design-platforms.md#the-watchdog)); on a board
without one, the harness's deadline catches a hung kernel under QEMU. A
fault of the system domain during a trial is a machine reset like any
other, and the reset boots the committed slot. A trial is **healthy** when
the slot it runs from passes its check against its manifest, the system
partition's image opens in `erx_verity` against the root hash that
manifest records, the system release is ready, its health checks pass, and the update path itself
works: the slot writer answers and the update service reaches its source,
so a committed system can always be updated again. Read-only health checks
do not establish that a release's write path works: the release's
acceptance suite exercises its writes, flushes and recovery on a
disposable volume before it is installed. The trial never writes the live
data or vault partitions to test them. The update service starts a commit
only while at least 60 s of the lease remain, which the machine page
shows, so a medium that responds normally finishes the record's rewrite
before the deadline; a medium that stalls past it leaves a torn record,
which the risks cover. After the commit the update service resets the
machine, and the committed system's first normal boot mounts the data
partition read-write.

**No conversion.** Nothing erXos stores is
converted, and no release reads an earlier release's storage format. The
data partition and the vault's partition hold littlefs until erXos's
F2FS, and erXos's F2FS arrives by an installation, which writes the medium
afresh, both fresh flags set and both stamps written, so that its first boot formats both
partitions ([The first boot](#the-first-boot)); nothing littlefs wrote is
carried across ([plan.md](plan.md#m13-erxoss-f2fs)). An update cannot
bring it: its trial boots a release that cannot read the partitions, so
its health checks fail and it commits nothing, and the update service
refuses such an update before writing it, from its manifest's storage
formats. A fresh installation on a machine that had one has
three one-time consequences: every principal starts with no file and
enrols at the console's UART, where the installer is; the machine's keys are
made afresh, so its SSH host key changes once; and under `tpm` the TPM
keeps the lockout authorization the earlier installation set, which the
vault reports at the console and provisions again by clearing the TPM,
as [design-system.md](design-system.md#the-vault) describes.

**Each platform's record and request.** The rules above are the same on
every platform; what holds the record and the request is the platform's
firmware, or the harness that plays it, as
[design-platforms.md](design-platforms.md#slots-and-the-boot-selection-record)
describes for each platform. Every platform meets one contract:

* the record's selection is one sector with exactly two encodings, byte
  for byte, one for each committed slot, placed alone in an
  erase-unit-aligned region; the slot writer commits only after reading
  the sector back as the encoding it wrote; a sector that reads as
  neither is an unreadable record, which allows nothing; its reset count
  is a sector of its own in the next such region, which the firmware
  never reads;
* each slot is two partitions that the medium layout pairs: a boot
  partition holding what the firmware loads, the kernel and the boot
  image, with its signature and manifest windows at offsets the medium
  layout fixes, and a system partition holding the EROFS file system that
  the boot image pins; each partition's image is the same bytes in either
  slot, the update writes both raw, and no domain on the target parses a
  boot partition's file system to boot or to update;
* the request is one-shot: the firmware clears it as the trial starts,
  `ERX_END_TRIAL` alone sets it, and the firmware reports the slot it
  booted and whether it was a trial in the device tree's `/chosen` node,
  which the kernel turns into the machine page's boot value
  ([design-platforms.md](design-platforms.md#data-model));
* a board whose firmware can run a watchdog from power-on is configured to
  run it and hand it to the kernel, so a trial whose firmware stage hangs
  resets too.

The record's selection is written only at a commit, when both slots hold
complete systems, so a write that tears it leaves either slot a complete
system to fall back to. An unreadable record allows no write and no
commit, since a repair on a normal boot could name a spare that never
passed a trial; the update service reports it, the machine runs what the
firmware booted, and an installation writes the record afresh. What each
board's firmware does with an unreadable record is checked by its port
([risks](#risks-and-open-questions)).

An update whose preparation for the trial fails never sets the trial
flag. Its normal reset boots the committed slot, whose usual file-system
recovery runs, and the update service reports the spare, which still
passes its check, as an update not yet tried. No incomplete freeze is
reported as a durable checkpoint.

## Interfaces

* **The block service.** A window process of the block driver takes
  `{read, Sector, Count}`,
  answered `{ok, Blocks}`, fresh binaries no controller can still write;
  `{write, Sector, Bytes}`, answered `ok`; `flush`, answered `ok` once
  the medium acknowledged it; and `{discard, Sector, Count}`, answered
  `ok` once the medium took it; each may answer `{error, eio}` for a device
  error, `{error, einval}` for a request that names no whole sectors or
  more than the transport's maximum, `{error, erange}` for sectors
  outside the window,
  `{error, erofs}` for a write on a trial boot outside the record's window,
  a write or discard on a read-only window,
  and, for `flush` and `discard` alone, `{error, enotsup}` when the medium cannot flush or discard.
  A window's pid reaches its client at the client domain's creation, with
  its other grants, or locally in the driver's own domain.
* **The transport.** Beneath the windows is the device process registered
  as `erx_blk`, whatever the controller: `read/2`, `write/2`, `flush/0`,
  `discard/2` and `info/0` with the closed error set of [the transport
  contract](#data-model), which only the block driver's own modules
  call. Beneath it is the device NIF, `erx_device`
  ([design-runtime.md](design-runtime.md#the-device-nif)), which only the
  driver's modules call, and of whose calls only `erx_blk_write` posts or
  issues an SD command, with `erx_device:command/2` (U4).
* **The storage services and the FAT server** implement 9P2000.L's
  operations through `erx_fs` and facets, one grant per client, rooted at
  its user's home or a service's directory
  ([design-files.md](design-files.md#the-file-protocol)); a grant whose
  facet row carries `tree apps` is rooted at `apps/NAME/SIGNER/`, the
  app's name and its signer as the mint names them, among the app
  directories, which no other grant reaches
  ([design-packaging.md](design-packaging.md#where-an-apps-files-lie)).
  Each answers the operations its format cannot store, links, nodes or
  extended attributes, with the protocol's error; a client over its quota gets
  `{error, enospc}`. The data partition's service also serves the
  `packages` tree, a service directory of its own holding installed app
  packages: read-write to the system domain's grant, rooted at the tree's
  root, which holds `new/` for uploads in progress and `installed/`, and
  `rx` to the app template's, whose row carries `tree installed` and
  which is rooted at `installed/`
  ([design-packaging.md](design-packaging.md#the-apps-row)),
  the `home` tree, the users' homes, `root/` and `home/NAME/`, whose
  every grant carries `tree home` and is rooted at its grantee's own
  home, which its start makes when the volume lacks it
  ([design-files.md](design-files.md#building-binding-and-mounting),
  "A user's home"),
  and the `etc` tree, a service directory of its own holding the
  machine's own settings files, `start.conf` among them: read-write to the
  system domain's grant and to the grants of the session templates
  that hold `start`
  ([design-apps.md](design-apps.md#the-start-table)). On a board with
  WiFi it also serves the `wifi_etc` tree, a service directory of its
  own holding the WiFi configuration and no secret: read-only to the
  WiFi domain's grant and read-write to the grants of the session
  templates that hold the WiFi domain's `wifi` tree
  ([design-wifi.md](design-wifi.md#the-wifi-domain)).
  In a development build it also serves the state trees `bt_state` and
  `ssh_state`, each a service directory of its own, `bt/` and `ssh/`,
  read-write to the grant of the one domain that keeps its state there,
  the Bluetooth domain's bond store and the SSH domain's host key
  ([design-bluetooth.md](design-bluetooth.md#the-bluetooth-domain),
  [design-ssh.md](design-ssh.md#host-keys)); a manifest serves each only
  where it holds that domain.
* **The `system` tree**, `system_service`, which the storage domain that
  serves `system` serves over the booted slot's system partition's
  `apps/`, read-only to its two grants, the system domain's and the app
  template's ([The `system` tree](#the-system-tree)). On an `unknown`
  boot it is not served, and a walk of it answers `eio`.
* **The EROFS reader**, `erx_erofs`, serves `prim_file`'s operations on an
  EROFS mount in the calling process
  ([design-runtime.md](design-runtime.md#files)); it reads through
  `erx_verity:read(Image, Block, Count)`, which returns `{ok, Blocks}`,
  each a binary that matched the tree, or `{error, eio}` when a block did
  not match or the read of the file failed, after a log line naming it ([Reading
  EROFS images](#reading-erofs-images)).
* **The slot writer's facet**, which only the update service holds, takes
  four requests: write a range of one of the spare slot's two partitions,
  named `boot` or `system`; read a range of a slot's partition or the
  record back; flush; and commit, which rewrites the record naming
  a slot, flushes it and reads it back, and answers `ok` when the record
  reads back as written, `{error, eio}` when it does not, and
  `{error, etimedout}`, its outcome unknown, when the medium does not
  answer within the lease. The slot writer's table, from the facts it
  reads itself, allows or refuses each write and each commit; a read or a
  flush changes nothing and is always allowed.
* **The data partition's and the vault's storage services**, and the
  media service with the freezing form alone
  ([design-drives.md](design-drives.md#finishing-a-volume)), take a
  **checkpoint** request on the **durability facet**, which only the
  system domain holds, answered once a completed checkpoint holds
  every write the service acknowledged, so a mount without roll-forward
  reads them, which may also **freeze** the service, so that it answers
  every later write `{error, erofs}` until the machine ends. A freeze is
  final; there is no thaw request. The system domain's ordered end freezes
  every storage service and selects a trial only after every preparation
  succeeds; a failed preparation selects a normal reset to the committed
  slot instead
  ([design-system.md](design-system.md#shutting-down)). The vault, the only
  client of its storage service, may also ask that service for a
  checkpoint without a freeze, so a change the vault publishes is durable
  before the vault answers it
  ([design-system.md](design-system.md#the-vault)). The data
  partition's service also takes **remove_app** `Name`, its one form,
  `Name` one identifier, refused with `einval` before any effect
  otherwise, which removes every signer's directory of the name, each
  `apps/Name/S` with S other than `image`, and nothing else: neither
  `apps/Name/image` nor anything outside `apps/` (a host test seeded
  with `..`, `a/b` and the empty name, each refused with nothing
  removed, and with an `image` directory that must survive), and answers `ok` once a completed checkpoint holds the removal
  and every write the service acknowledged before it, or at once for a
  directory already absent; the system domain's package process alone
  sends it, for an administrator's purge of an app's data
  ([design-packaging.md](design-packaging.md#where-an-apps-files-lie)).
  Under littlefs a
  checkpoint syncs every file open in the volume, then has the block
  driver flush the medium, and answers only then. Before a freezing
  checkpoint reaches that module, `erx_fs` closes mutation admission at
  every grant, and each grant finishes the writes it admitted;
  the module's checkpoint and the block flush follow those completions,
  and no later write or successful `fsync` is admitted. A session's
  write-back after the freeze is a write like any other, answered
  `{error, erofs}`. A failed drain or flush fails preparation, and a
  freeze is reported only after every stage succeeded
  ([design-files.md](design-files.md#serving-the-erx_fs-behaviour)).
* **The update service** takes an update from the host link or the
  network service through its install facet, reports what it is doing and
  whether the spare passes its check, and asks the system domain for an
  ordered end with `trial` or `reset`
  ([design-system.md](design-system.md#shutting-down)).
* **The kernel** reports the boot value in the machine page, holds a trial's
  lease, and sets the firmware's trial request only through `ERX_END_TRIAL`
  ([design-kernel.md](design-kernel.md#console-log-and-panic)).
* **The device service** gives the block device to its domain and names
  the partition windows from the medium layout of the ABI file and the
  system configuration's roles
  ([design-system.md](design-system.md#devices)).
* **The runtime's primitives**: the hash-checking reader's SHA-256 and
  CRC-32C, and the device NIF's buffer pool
  ([design-runtime.md](design-runtime.md#per-byte-primitives)).

## Compatibility and migration

Every format carries its version and is refused when it is not one the
reader implements: F2FS's superblock feature bits, the EROFS images'
feature bits and block size and dm-verity's tree (version 1, SHA-256), a
FAT32 volume's file-system version (0.0, the only one the specification
defines), an update manifest's format version and storage formats, and
the record's two encodings. Nothing erXos stores owes compatibility to an
earlier release's form ([design.md](design.md#compatibility)): no release
reads an earlier release's storage format, no partition is converted, and
an update whose release reads other storage formats is refused, so a
change of format arrives by an installation that writes the medium
afresh, as erXos's F2FS does ([System updates](#system-updates)). A
manifest's security version is one the running system refuses to go
below, so an update can never install an older, vulnerable system; that
is a rule against rollback, not compatibility. FAT, an exchange format
that other machines write, is read as its specification defines it.

On a FAT volume, files behave as FAT gives them, each difference with a
test: names match without regard to case for the letters of Unicode's
Basic Multilingual Plane, as on Windows, and names that differ only in the
case of a letter beyond it are different names; a long name that does not
fit erXos's names appears under its short name, permission bits map to the
read-only attribute alone, times are UTC with two-second modification
times, files stop at 4 GiB less one byte, a FAT12 volume is refused, and
a file closed and opened again may get a new qid path
([File identity and version](#read-write-storage)).

## Failure handling, diagnostics and debuggability

Recovery from a block device's errors and silences follows the ladder,
the window that ends when a break finds it holding an unflushed write,
and the paced driver restart of
[design-recovery.md](design-recovery.md#storage); where the rows below
for the block device, the SD card and the block driver's domain differ
from it, that document is the design.

| Failure | Detection | What remains | Who cleans up | What the user sees |
| --- | --- | --- | --- | --- |
| A trial is unhealthy, hangs or panics | the health checks; the lease's deadline; the watchdog | the spare as written; the data partition as the committed system left it (U4) | the reset boots the committed slot, whose record still names it | the update reported failed by the record still naming the committed slot; never retried, since only an install starts a trial |
| A trial request's preparation fails or times out | the ordered-end coordinator | the verified spare and whatever checkpoints completed; no trial flag | a normal reset boots the committed slot and ordinary filesystem recovery runs | preparation failure and incomplete durability; never a successful trial preparation |
| Power cut while the spare is written | the spare's check against its manifest, at the next normal boot | a spare without a matching manifest, never tried (U5) | the next install writes the spare again | the spare reported not bootable |
| The firmware falls back and boots a complete spare normally while the record names the committed slot | the slot writer, from the boot value and the record | both slots as they are; the record unchanged | none: the pair matches no row, so no slot write and no commit (U1, U2) | the update service reports the mismatch and accepts no update until the machine boots the committed slot |
| A torn or unreadable record | the slot writer's read of the record | both slots complete | none on the machine: no row allows a write; an installation writes the record afresh | the update service reports the record and accepts no update |
| An EROFS block fails its hash check | the hash-checking reader | the mount, read-only | none needed | `{error, eio}` for the read, and a log line naming the image and block |
| A verified EROFS block holds a malformed structure | the reader's bounds checks | the mount | none needed | `{error, eio}` for the operation, and a log line naming the image and block |
| A crafted or corrupt data partition | the file system's bounds checks and checksums | that partition, which a mount that fails never writes | the failing process ends and the storage domain with it; the domain service starts it again from its specification within its restart intensity, and a volume that fails every mount keeps it starting again at its paced rate, never formatted, since it is not fresh, unless the boot carries `erx.data=format` and the volume's checks refuse it ([The first boot](#the-first-boot)) | the domain's death record; that partition's files unavailable |
| Power cut while the first boot rewrites the table, formats a volume or clears a flag | the next boot: the partition process's read of the fresh sector | before the format's last write, the flag still set over the stamp; after it, the flag over the new volume, which names nothing; during the clear, before its flush, the sector old, new or malformed; any mix of old, new and torn table records; a partial volume, which no client ever wrote | over the stamp, the next boot rewrites the table, formats and clears again; over the new volume, it mounts it; a sector the clear left new mounts the new volume, and one it left malformed is the row below ([The first boot](#the-first-boot), "Retrying") | a longer first boot, or the row below |
| A clear of a fresh flag fails | the partition process's write, flush or read-back, answered as an error to the mount step | the flag still set in the partition process's state, the sector old, new or malformed, the new volume unserved | the storage domain ends before it serves a request, and its restart reads block 0 anew and mounts the volume the format made; the next boot reads the sector as the failed write left it, as after a cut during the clear | the domain's death record, then a working partition |
| The fresh sector reads as no encoding, or its read fails, before the first boot has cleared every flag, as a cut of a clear can leave it, or a fault of the device | the partition process's comparison or its read, which then names no partition | each partition whose flag was set: its stamp, a partial volume, or its new volume, never an earlier installation's volume ([The first boot](#the-first-boot), the stamps); a table a cut left mixed; the data partition at its packed length when the data flag was lost before it grew | nothing on erXos writes; a mixed table is refused whole, and a partition that holds no volume fails its mount; after a failed read the next boot reads the sector again, and a flag it reads whole formats as on any first boot | `eintegrity`; the data partition recovers under `erx.data=format`, at its packed length, the vault's only by the next boot's read or by the image written again |
| littlefs's C code crashes (development builds) | the storage domain's runtime ends | the partition as littlefs left it; an unacknowledged operation has an unknown outcome | the domain service restarts the storage domain within its row's intensity, and the mount finds the volume afresh | affected operations fail with `eio`; the partition unavailable until the restart |
| The block device reports an error, or the controller stops answering | the device process's completions and its deadline | the request's buffer, quarantined until the device is reset ([design-runtime.md](design-runtime.md#the-device-nif)) | the device process reports to the device service, which resets the device by starting a new device process; a window is bound to the life of the device process it first reached and answers `{error, eio}` once that process has ended, since a reset may drop writes the device's volatile cache held and had answered `ok`, so a reset by any route breaks the volumes over the device, which remount through their own restart | `{error, eio}` on the request, and on every later request of a volume mounted before the reset; the inspector's device record |
| The SD card or its controller reports an error, or misses a deadline | the device process's interrupt decode, the card's R1 status, Auto CMD12's R1, and the request's answer bound or the start step's deadline ([The SD host controller](#the-sd-host-controller)) | the failed write's sectors unknown; no buffer, since programmed I/O lends the controller no memory | the device process ends, which ends the storage domain, since `erx_blk_sup` restarts nothing; the domain service restarts the domain, whose device process's start waits for a card still programming, resets the controller and returns the card to idle with CMD0 | `{error, eio}` on the request in flight and on the backlog; one log line naming the step and the status bits |
| The domain that runs the block driver ends | the domain service | every window dead; every client's reads and writes fail | the domain service starts the domain again from its specification, whose creation gives it the device again, the device service names its windows, and each client receives its window anew as a grant | `eio` on every file of every storage service until the windows return; the domain's death record |
| A FAT volume found dirty or recording a hard error, or a removal while mounted | the FAT's second entry; the window's errors | the volume, read-only | none on erXos; the volume is repaired on another machine | a report naming the volume; `{error, erofs}` for writes, `{error, eio}` after a removal |
| An update's signature or manifest fails its check | the verifier, before decoding | nothing written | none needed | the update refused, with the reason |

**Diagnostics.** The inspector shows the boot value, the record, the
spare's check, each storage domain's state and the block
driver's windows and counters; every grant, window and open file of a
storage service is a process the inspector and the tracer show like any
other; the kernel's final line on every end of the machine names the end
it takes.

## Security

Every byte from a medium is untrusted, and so is every update until its
signature checks. Every block of a package's image is checked against
its tree in the domain that consumes it, and every block of the system
partition against the tree whose root the booted boot image's manifest
records, in the storage domain that serves it, before either reader
parses the block (E1), so a crafted system partition answers `eio`
([The `system` tree](#the-system-tree)). The file system images parsed
as untrusted input, the data partition's and the vault's, are parsed
only in the storage domain over their own partition, and a drive's
volumes only in the media domain, each in a process of its own, with bounds checks and fuzz targets
(PW1; [design-drives.md](design-drives.md#where-each-parser-runs)); the boot medium's partition table is parsed by the
driver's Erlang partition process the same way, and a drive's by the
media domain's reader. The parsers and the driver are Erlang, whose code
cannot write outside its own heap, so a parsing bug fails a process
instead of corrupting memory; the C that remains is the device shim
beneath the driver, which parses nothing, the per-byte primitives, and
littlefs, the stopgap, a NIF in development builds that run only trusted code, each small and each with a fuzz target. The first boot grows only the data partition and formats only a partition the medium names fresh, or the data partition under `erx.data=format`, each from values the layout and the device give, never from the medium's structures ([The first boot](#the-first-boot)), so a crafted medium can at most have its vault or data partition formatted, which writing the medium does anyway. An update's
signature is checked over the manifest's raw bytes before decoding,
against the key the running boot image carries, and a release system
refuses development images and lower security versions. Only the slot
writer can write a slot or the record, and it derives what it may do from
facts it reads itself (U1, U2). In the default configuration the storage
domain holds the block device, so a logic bug in its Erlang file system
could in principle call the device NIF; the build check that only the
driver's modules reference it closes that path for code in the tree, and
a release configuration for a board whose controller is unconfined
separates the two domains. The residual risks, a medium that tears an
acknowledged write and a crafted data partition or drive volume that
damages its own files, are recorded in [design.md](design.md#residual-risks).

## Verification and testing

**The block driver.** A host test of the device service's window
derivation (PW1), and a QEMU test that every window refuses sectors
outside it with `erange`. The build checks that only the driver's modules reference
`erx_device` and that only the write path names the NIF's two issuing
calls, seeded with a direct call to `erx_device:command/2`, the module
and function handed to `erlang:apply/3`, a call through a variable bound
to `erx_device`, and the name made with `list_to_existing_atom/1`. The
device NIF's tests that `erx_device:write/3` refuses `cmdtm` taken from a
map and that
`erx_device:command/2` refuses a word that turns DMA on, seeded by
dropping the `ownedByNif` mark and the DMA check. A host test of the
deadline decision (a request whose allowance no longer ends within
`blk_answer_ms` of its acceptance answered with no register touched,
the same request issued while it still fits, an issued one still
running 28 s after its acceptance ending the process, however early it
was issued and however short its allowance, and an interrupt at the
answer bound failing the transfer rather than completing it), seeded
by failing an issued request at its own allowance, by never failing
one, by issuing on the shortest allowance rather than the request's
own, by issuing a second past the last moment and by taking an event
before the deadlines due at its time; a host test that the SD limit is
16 sectors and that a write of them is issued behind another of its
length taking its whole allowance, while a 32-block write behind
another is answered `deadline`, seeded by deriving the limit from a
read's allowance and by keeping it for a write with nothing ahead; a
known-value test of the SD allowance function (a 16-block write
9.5 s, a 32-block write 17.5 s, a one-block read 1.1 s, a flush 1 s),
seeded with the write's allowance taken for one block, with 250 ms a
block gap and 500 ms for the last only, with Auto CMD12's busy folded
into the last block's and with the host's 1 s dropped; host tests that
virtio-blk and the Bulk-Only engine count a request from the stamp its
caller took, that virtio-blk decides its deadlines before it takes a
call and that the Bulk-Only engine sends no command again past its
issue limit, each seeded by removing the rule; and a check that
`blk_answer_ms` stays below `erx_blk`'s timeout, from which the
window's and littlefs's owner's are derived. A QEMU test
that a trial boot's driver refuses every write but the record's (U4). The
same storage service passes unchanged against a local window and one
exported from a driver domain of its own. A controller that returns a
malformed completion ends the storage domain, which the domain service
restarts, after which the driver drives the device again; a kill of the driver's domain while clients hold windows gives
every client `eio` until the restarted domain's windows return. QEMU's
block suites pass on `erx_blk_virtio` and fail with the transport table's
two rows swapped; a virtio flush posts a flush request through
`erx_blk_write`, and a device that does not offer the flush feature
fails the start.

**The SD controller.** The identification state machine is a protocol
state machine, tested on the host exhaustively over every state and event;
the other pure parts have property or known-value tests, the effects are
tested against a recording stand-in for the device NIF, and QEMU's
`raspi4b` model (programmed I/O only, [design-platforms.md](design-platforms.md#bring-up-under-qemu))
runs the driver whole. Each check and the seeded fault it must catch:

| Check | Seeded fault |
| --- | --- |
| counting: a 4 KiB read and a 4 KiB write, 8 sectors each, through the device process on the card model and the recording stand-in make exactly 8 FIFO runs of 128 accesses of `data` each and no single access of it, and count 10 interrupt status events, 8 of them buffer ready; the read's answer is the binary the runs appended to, with no join: the stand-in records each `read_fifo/4`'s `Acc`, and run *k* must be given the *k* - 1 blocks before it and the answer be the last run's result | `read_words/2` back to one `erx_device:read/2` a word, which the count of calls on `data` fails (1,024 against 8); a block read on a status event that is not buffer ready, which the event count fails; each run given `<<>>` and the blocks joined at the end, which the `Acc` sizes fail |
| counting, in ERTS's host build: a 16-sector read appended by `read_fifo/4` stores 8,192 bytes from the port and moves at most 11,264 bytes besides, every byte the append moves counted, at `erts_bin_realloc` and at the copy of a binary that is not writable (`copy_binary_to_buffer`, `erl_bits.c:1916`), with the binary's growth forced to relocate | an append that copies `Acc` at every run, as one that is never writable does, which the moved-bytes count fails (61,440 against 11,264) |
| a FIFO run over the hosted window makes exactly its count of accesses of the register's width at the register's offset, in order, records one trace entry, takes the device lock once for a write run, and refuses a count of 0 or 513, a binary not a whole number of accesses and an owned register before any access | the run's loop one access short, which the access count fails; the bound checked after the first access, which the refused run's access count fails |
| CMD8's timeout returns the command-line reset, the data-line reset and CMD55; CMD55's illegal-command bit is accepted after it alone; a timeout anywhere else refuses | the timeout treated as a refusal; the resets dropped |
| the expected timeout on the `raspi4b` model with a version 1 card (`sd-card`'s `spec_version=1`) on a 1 GiB image identifies a standard-capacity card, its `info/0` detail records CMD8's timeout, and a synced file survives a storage domain restart | the timeout handled as an operational failure |
| a card is admitted exactly when *Admitting a card* allows, every admitted capacity a whole number of sectors whose last address fits 32 bits | any `READ_BL_LEN` accepted (fails at 15, a 64 GiB card addressed in bytes); the agreement check dropped |
| the CSD, SCR, SD status, General Information and Performance Enhancement parsers give known values, CSD capacities equal to the model's for 2 and 4 GiB images | the R2 parser's one-byte shift dropped |
| the cache step skips a card without bit 330, refuses one without CMD48, flushes and clears an enabled cache, and refuses one that still reads enabled | the read-back skipped |
| AU_SIZE of the SD status gives the unit of Table 4-47 for each value 1h to Fh and `unknown` for 0h, from known SD status words | the field read one bit low |
| a discard on a high-capacity card with class 5 issues CMD32 with its first sector, CMD33 with its last and CMD38 with argument 0, in order, then CMD13; it answers `erofs` on a trial boot touching no register; a standard-capacity card or one without class 5 reports `discard => none` and answers `no_discard`; a count above `discard` is `bad_count` | CMD33 given the end rather than the last sector; the trial check removed from the discard function |
| on the `raspi4b` model, a discard of a 4 GiB image's unit is answered `ok` and a later write and read of its first sector return the written bytes | the discard sent after the write it should precede |
| the divider's clock is at most the target and the next smaller divisor exceeds it | `<` in place of `=<` |
| the SD limit is 16 sectors, and a write of them is issued behind another of its length taking its whole allowance, (n + 1) x 500 ms of busy and the host's 1 s | the limit derived from a read's allowance; the limit kept for a write with nothing ahead |
| an issued SD request is failed 28 s after its acceptance, not when its own allowance has passed, and an interrupt at that moment fails it | the request failed at a one-block read's allowance; an event taken before the deadlines due at its time |
| no two register writes but `data`'s are less than 6 us apart, the command's included | the spacing set to zero |
| a set 1.8 V signalling enable refuses the start before any reset or command | the check dropped |
| the command's wait takes command complete and the data track in either order, ignores a data end on a command with neither data nor busy, and fails an out-of-order event | the data track held until command complete |
| an Auto CMD12 R1 error fails a multi-block transfer, out of range excused only on a CMD18 ending at the last sector | out of range ignored on every transfer |
| every word `erx_blk_write` builds outside its write and discard functions is one of CMD0, 2, 3, 7, 8, 9, 12, 13, 16, 17, 18, 48, 49 and 55 and ACMD6, 13, 41 and 51, a list the test holds apart from the SD table, so CMD24 and CMD25 are built only by the write functions and CMD32, 33 and 38 only by the discard function, and CMD49 writes only the Performance Enhancement register; on a trial boot value the SD write answers `erofs` touching no register | CMD24 added to the SD table under an identification step; the trial check removed |
| `sd_issue/2` writes the clear, `blksizecnt`, `arg` and command in order and refuses after 10 ms of inhibit; `sd_feed/3` writes only the plan's bytes; the argument rule admits CMD16 with 512 and CMD49 with the cache rule's writes | CMD49's argument unchecked; a feed past the plan's blocks; the inhibit wait skipped |
| on the `raspi4b` model, 4 GiB (high capacity) and 2 GiB (standard capacity, [research-sdhci-qemu-model.md](research-sdhci-qemu-model.md#qemus-sd-card-model-how-it-sizes-a-medium)) images identify, mount `/data` and read a synced file back after a storage domain restart | a medium whose data partition holds a different known file |
| a device process killed under a write load: clients see `eio`, the domain restarts, the card identifies from the state it was left in, the load resumes | CMD0 left out of the start sequence |

On the board, by hand: the card identifies at default speed, `/data`
mounts, the power-cut checklist of
[plan.md](plan.md#1b-i-the-raspberry-pi-4-on-fiasco) passes, and the
[board probe](#the-board-probe) records its items.

**littlefs.** A crash injected mid-write ends the storage domain, whose
restart finds, by littlefs's mount check, a consistent volume whose last
acknowledged `fsync` is present; a NIF call that stops answering, ended at
the deadline of the process that owns it, has the same outcome.
A write acknowledged through a file still open, a checkpoint and a power
cut leave the write on the medium.

**Updates.** An independent TLA+ model checked with TLC covers the update
protocol and the slot writer's rules, with explicit scopes, targeted
broken configurations and reachability witnesses, each invariant mapped
to an implementation check
([Protocol verification](design-verification.md)); it records firmware
and medium assumptions without substituting them for board conformance.
The actual state machine and the slot writer's rules are explored
exhaustively on the host against an independent oracle, with a power cut
after every write and every reset, writes lost from the medium's volatile
cache, a torn or unreadable record, a torn reset count, a flag set but
never used, a firmware that boots either slot whatever the record names,
a spare cut short at every write, and a deadline that passes at every
step: a commit happens only from the trial state after a healthy trial,
the reset count reaches rescue after exactly the fourth unordered end in
a row from every interleaving of ends, ordered ends and logins, and a
torn count errs toward rescue. QEMU tests: a write acknowledged, a trial
prepared and the power cut before any later checkpoint, after which the
trial's mount without roll-forward finds the write; a
spare's write cut short leaves the spare not bootable and no trial
requested; and the commit's three answers come from a medium that
writes, refuses and stalls. The driver refuses a boot medium whose table
differs from the layout in one field, admits media of two sizes whose
data partitions run to each one's end; a drive's table is
[design-drives.md](design-drives.md#host-tests)'s.

**The first boot** ([The first boot](#the-first-boot)). Each test is
paired with the seeded fault it must catch.

* *The table's derivation*, a host test of `erx_blk_table` over crafted
  tables and capacities (the minimum, one sector and one MiB more, an
  unaligned end, 64 GB, past 2 TiB): the records derived for the grown
  length, read back, admit a data window that ends at the grown end; an
  extended or link entry that differs from the derivation for the data
  partition's own length, and a data partition past the grown end, are
  refused; the derivation writes only the three length records, keeps
  the master boot record's bytes before its entries, and writes nothing
  over records the packer wrote for the grown end. Seeds: an admission
  that lets the extended entry reach anywhere past the data partition's
  end, which admits a crafted extended entry; a grown end without the
  2^32 cap, which a field no longer holds; a grown end not rounded down
  to 1 MiB, which admits a partition past the last boundary; a
  derivation from zeros, which loses the disk identifier; a rewrite of
  the system slots' records too.
* *The fresh sector*, a host test: each of the three encodings names its
  partitions; zeros, any one byte changed at the first or the last
  offset, and a sector whose first half is an encoding and whose second
  half is not, name none. Seed: a comparison of the text before the
  zeros only, which takes the last-byte case for fresh.
* *The partition process*, a host test over a fake device: with the data
  flag set and a short data partition, every mix of old, new and torn
  (arbitrary bytes) among the three records is rewritten, flushed once,
  read back and admitted at the grown end; with the flag clear, nothing
  is written and a mixed table is refused whole; on a trial boot the
  write path's refusal leaves the table served as found and the data
  partition not fresh, as do a failed flush and three writes the device
  lost, and a write failing after another leaves a refused mix;
  `clear_fresh`
  on the data window clears the data flag alone and answers after the
  read-back, the vault's then leaves zeros, and on any other window it is
  refused; a clear whose read-back differs answers an error and leaves
  its window fresh; with the fresh sector's read failing, the packed
  table is admitted as read, every window is named, none is fresh, and
  nothing is written; a set flag over a partition whose block 0 differs
  from the stamp in its last byte, or whose block 0 does not read, names
  that partition not fresh and writes nothing, and the other's clear
  keeps its flag; a clear from a process that is not the window, whatever
  role its message names, is refused and writes nothing. Seeds: block 0
  compared with the stamp by its first sector only; a block 0 that did
  not read taken for the stamp; a clear that takes its role from
  anything but the calling window; the rewrite after admission instead of
  before, which refuses a mixed table under the flag; a rewrite on the
  flag alone, which grows a partition whose block 0 is not the stamp; a
  rewrite admitted without its flush; the records meant to be written
  admitted in place of those read back, which admits a write the device
  lost; a refused rewrite that keeps the data partition fresh, which
  formats a volume shorter than its partition; a rewrite whose flush
  failed, or whose records the device lost whole, taken as done, which
  formats at the packed length; a clear that writes
  the sector from the flags read at the start instead of its own current
  state, which sets the data flag again when the vault's is cleared; a
  clear that drops the flag before its read-back, which leaves the
  window not fresh after a failed clear; a failed read of the fresh
  sector answered as a refused medium, which names no window.
* *The mount step*, a host test over a window that counts its writes:
  on a fresh window holding a volume that mounts, the step formats
  without a mount, then mounts and clears, and answers no request before
  the clear's answer; a clear that fails ends the step with no request
  served; on a window that is not fresh, a failed mount answers
  `eintegrity` with no write; under `ERX_BOOT_DATA_FORMAT` a mount of the data window whose
  superblock or checkpoint the checks refuse logs the warning line before the
  format's first write and formats; one whose every read fails, whose
  orphan's freeing fails a read, whose mount checkpoint's plan breaks a
  rule of erXos's own writer, or whose window is shorter than its volume,
  answers `eio` with no write and no warning line; one whose orphan, left
  with a link by the writer's state, fails its freeing's check, or whose
  mount checkpoint's plan fails a check named for the medium, answers
  `eintegrity` with no write and no warning line; and the vault's window
  answers `eintegrity` with no write. The volume's host test reads every
  constructor of the failure types from their definitions and checks that
  each has an errno and that each writer rule answers `eio`.
  Seeds: a mount tried first on a fresh window, which reuses the old
  volume, seen by its file; a request served before the clear's answer;
  the option read by the vault's step, which formats it; a writer rule
  classified `eintegrity`; a short window classified `eintegrity`; a
  classifier clause removed; the classifier's wildcard back; the mount
  step formatting on any `eintegrity` rather than on the reader's
  `{refused, eintegrity}` alone.
* *Cuts in the first boot*: the crash states of the format's writes
  ([design-f2fs.md](design-f2fs.md#the-crash-states-as-the-oracle)), of
  the table's three and of the clear, each followed by a boot: every
  state before the format's last write ends in a new volume and a clear
  flag; every state after it and before the clear, in that volume
  mounted, its flag left set and naming nothing; a state
  in the clear ends in that volume mounted, with the other partition's
  flag kept or, when the cut left the sector malformed, the other
  partition refused with `eintegrity` if it was still fresh and not yet
  formatted; and every
  state after the clear's flush in that volume mounted as it was. Seed:
  the clear issued before the format's last flush, which leaves a state
  with the flag clear and no whole volume, refused.
* *The stamps*, a host test of the packer and of the mount step: a medium
  whose vault and data partitions hold mountable F2FS volumes, each with
  a file and the vault's sealed state, written again with the image, and
  then run through the partition process and each partition's mount step
  with a fresh sector made malformed before either clear and,
  in a second case, after the first partition's clear: the partition not
  yet formatted fails its mount with `eintegrity` and shows no file of
  the earlier volume, and the packer's image holds no zero sector in
  either stamp. Seed: the packer without the stamps, the image then
  leaving the old volumes as holes, which the sibling's mount takes,
  showing its old file.
* *No format in the stamp*, a host test of the probe: the stamp's 16
  sectors as the packer writes them, read through
  `erx_media_probe:format/3` as a volume of 16 sectors, answer `unknown`
  with no `also`; the mount of the stamp is the test above. Seed: the stamp with `littlefs` written at byte
  8, which the probe names `littlefs`.
* *A QEMU first boot on a larger disk*: the packed medium on a sparse
  64 GiB disk whose sectors past the image hold old bytes, a mountable
  F2FS volume with a file in the data partition among them, boots, logs
  the growth and both formats, and a `statfs` of `/data` shows the grown
  size and not the old file; a file written then is there on the second
  boot, which logs neither step. Seeds: the growth disabled, which leaves
  `statfs` at the packed size; the mount tried first on a fresh window,
  which shows the old file.
* *A QEMU recovery*: a medium whose flags are clear and whose data
  volume is damaged ends the storage domain with `eintegrity` and leaves
  the medium unchanged; the same medium booted with `erx.data=format`
  logs the warning line, formats the data partition and mounts `/data`,
  and the vault's partition is byte for byte as it was. Seed: the option
  applied to the vault's mount step too, which changes its bytes.
* *The Raspberry Pi 4 checklist*: a reused card written with Raspberry Pi
  Imager boots, `/data` spans the card, and the first boot's time is
  recorded; and what the firmware does with a master boot record whose
  signature is cleared, and with one whose extended entry holds
  arbitrary bytes, is recorded, as the residual of a torn rewrite.

**Preparation and freeze.** Tests fail or time out each vault and storage
reply, one storage service after another has frozen included, and deliver
replies after the deadline: the end is always a normal reset, no trial
flag is written, no service resumes between preparation and reset, and
only a successful preparation permits a trial. A forced ordinary shutdown
reports incomplete durability, while a successful `fsync` and vault
checkpoint keep their recovery guarantees. A write acknowledged, its fid
closed and storage frozen is found by the normal recovery and by the
trial's read-only mount, and no write reaches the medium after the freeze
is acknowledged.

**Admission.** One client floods a storage service while another reads:
the second's latency stays bounded by the service's scheduling, the first
blocks on its own lane, the service's group alone is charged, and the
inspector's per-client statistic attributes the work.

**FAT.** The FAT server's power-cut harness cuts after every write and
every flush and around both changes of the dirty flag, and reorders the
writes between flushes as F2FS's harness does; its cut images are the
crash states that [design-crash-states.md](design-crash-states.md)
derives from a recorded trace of the server's writes, within that
document's bounds and device model. Every raw cut image,
clean or dirty, a finished mount's included, is first checked against
what the run wrote by `Erx::FatVolume`, a Ruby reader of FAT images that
shares no code with `erx_fat` or fsimg: no cluster lies in two chains or
under two names; no name or chain reaches a cluster the FAT does not
allocate; each directory's `..` names the directory that holds its name;
no chain is shorter than its file's size; every name, size and byte an
earlier batch committed is there unchanged; the cut batch's files hold
old or new bytes block by block, within old or new sizes, and its names
are whole, missing or under their short name alone; a dirty image may
also hold what the batch's write order lets a cut leave within a step,
FAT copies whose entries differ from the FAT the server reads, each the
entry's old or new value, since each entry goes to every copy in one
step, and orphan long-name runs and entries after a directory's end
marker where the cut batch wrote or removed a long name, since a long
name may cross a sector boundary and the part past the old end marker
may land without the part that overwrites it, all of which
`Erx::FatVolume` accepts there; and a clean flag comes only with every
batch committed, exactly the tree the run wrote, so a clean image holds
neither. fsimg's verify, which compares no expected tree or contents
(`lib/formats/fat/verify.c:66-80` at fsimg `b6c1ea2` reads a file's
bytes without comparing them), then checks the structure of every cut
image: a clean one unmodified; a dirty one, which may hold lost
clusters, chains longer than their sizes, differing FAT copies and
orphan long-name runs, all of which verify rejects ("unowned FAT
allocation", `verify.c:128`; "FAT file chain length differs from its
size", `lib/formats/fat/read.c:321-324`; "mirrored FAT entries
disagree", `read.c:130`; "orphaned FAT long-name sequence",
`lib/formats/fat/directory.c:113-135`, and "FAT long-name checksum or
count mismatch", `lib/formats/fat/codec.c:359-360`), and the dirty flag
("FAT volume is dirty", `verify.c:156`), on a copy that
`Erx::FatVolume` derives with the FAT the server reads written over
every other copy, the lost clusters freed, each longer chain cut at its
size's last cluster with the rest freed, in every FAT, each orphan
long-name run's entries marked deleted, and the dirty flag cleared,
which is all the normalization the guarantees allow. So verify keeps
refusing all of these in a clean image, where none is legal, and needs
no change. macOS's `fsck_msdos` and
FreeBSD's `fsck_msdosfs` give second opinions, which the harness reports
and which fail nothing. Its layouts include a chain whose old last entry
and new run lie in different FAT sectors, a new run whose own entries
cross a FAT sector, a chain that grows and one
that shrinks in one batch, a file cut short and grown again before a
commit, which commits between the two, a long name across a sector boundary, a
rename onto an existing name, a directory moved to another parent and
one moved into a directory the same batch creates, a file removed while
a fid names it and a new name in its slots, the removal of a file whose
chain crosses many runs of the FAT, and of one whose two clusters' entries
lie in different FAT sectors, the shrink of a file to one cluster across
a FAT sector, an append inside a file's last
cluster, which writes no FAT or directory sector in preparation, and,
at a batch's room of a few entries, a growth that spans commits and a
release whose chains pass the room, so it stops a chain at a sector it
enters. Each
seeded fault must fail the
harness: preparation's flush skipped when its step has no FAT or
directory sector, so a cut leaves an append's new size over its last
cluster's old bytes; each part of a growth publishing the size it
reached, so a cut leaves a size that is neither old nor new; the
release step merged into the cutting step, so a cut leaves
a chain reaching a free cluster; a new run's link across a FAT sector
written whole in preparation, and a release that frees the cluster its
chain enters from another FAT sector in the round that frees the one
before it, so a cut leaves an allocated entry, reached by a name or
lost, that links to a free cluster; a growth that links its new run to
a cluster the batch has cut, without the commit before it, so the cut
cluster's new link lands in linking and a cut leaves a chain shorter
than its file's old size; the linking step merged into the
publication step, so a cut leaves a size past its chain's end; the
cutting step merged into the publication step, so a cut leaves a shrunk
chain under its old size; the moved directory's `..` written in the
preparation step, so a cut leaves the old name's `..` naming the new
parent's unallocated cluster; a release chosen before the batch's
allocations, so a committed file changes; and a finish that clears the
dirty flag with its last batch's publication step dropped, a clean image
that fsimg's verify passes and that lacks a committed file, which only
`Erx::FatVolume`'s check catches.

The FAT server's host tests, each with the seeded fault that must fail
it:

* The ownership check over crafted FAT16 and FAT32 images: two names
  with one chain, a chain that links into another's middle, a name whose
  first cluster another chain links to, a chain into a free cluster, a
  subdirectory named twice, and a directory whose `..` names the root
  instead of its parent: each mounts read-only `tree`, and writes,
  removes and renames over it answer `erofs`; a sparse image of
  4,194,305 clusters mounts read-only `too large` without a FAT sector
  read. Seeded with each of the check's findings removed in turn, so its
  image mounts writable and a write to one name changes the other's
  bytes, or the move of a directory under its own child passes.
* FSInfo after the dirty flag's step reads both hints unknown, and after
  the finish the count unknown and the hint a free cluster of the volume, the
  image passing fsimg's verify; seeded with a finish that writes the
  free count the mount found, which verify refuses once the mount has
  allocated.
* A FAT32 image whose entries all have their reserved top bits set,
  written and finished, keeps each entry's top bits byte for byte;
  seeded with a writer that writes them zero.
* A file removed while a fid names it, then another file written over
  more clusters than it held, in later batches: the fid reads the
  removed file's bytes unchanged, and after its clunk the next batch
  releases its clusters, so the finished image passes fsimg's verify;
  seeded with the release made in the removal's batch, so the fid reads
  the other file's bytes, and with no release, so verify finds an
  unowned allocation.
* A file removed while a fid names it and a new file created in exactly
  its slots: the two have different qid paths, a write through the
  removed file's fid changes neither the new file's entry nor its bytes,
  and the clunk releases the removed file's clusters and not the new
  file's; seeded with the removed file kept under its place's key, so
  the walk to the new name answers the removed file's qid.
* A file of 1,048,576 clusters, in a sparse FAT32 image of 512-byte
  clusters, removed and the volume finished: the release frees the
  whole chain in rounds, keeping no more chains than the room holds,
  with the volume alive under its own bound, and the finished image
  passes fsimg's verify; seeded with a release that keeps every FAT
  sector it patches until its round is written, and with one that keeps
  each of the 8,191 clusters its chain enters from another sector as a
  chain, whatever the room: the volume's memory bound ends each.
* A removed file whose chain crosses FAT sectors, its clusters in a row
  and scattered, and a shrink whose cut-off tail crosses one: laid over
  the image as the round before left it, every subset of a round's FAT
  sector writes passes the ownership check (`erx_fat:check/1`); and a
  growth whose new run crosses a FAT sector, every subset of
  preparation's FAT sector writes. Seeded with the cluster a chain
  enters freed in the round that frees the one before it, which the
  subset holding its sector without that one's fails, and with the new
  run's crossing link written whole in preparation, which the subset
  holding the link without its target's sector fails.
* A rename onto a file and onto an empty directory, a directory onto a
  directory with entries (`enotempty`) and into its own subtree
  (`einval`); seeded with the subtree walk dropped, so the moved
  directory leaves the tree and verify finds its clusters unowned.
* Names created until a directory cluster fills, removed and created
  again: a run of deleted slots is reused only when long enough, a new
  cluster is appended otherwise, and FAT16's full root answers `enospc`;
  and a name of 255 ASCII characters added to a full directory of
  512-byte clusters appends two clusters and reads back whole. Seeded
  with a run taken without its length checked, so a long name overwrites
  the next live entry, with one cluster appended for any name, so the
  long name's entries run past the directory's end, and with FAT16's
  root grown by a cluster.
* In a directory of 65,536 entries of 512-byte clusters, 4,096 sectors,
  with the batch near its room and the table full: a create placed in
  its last free slots, which grows it, and a remove and a rename of a
  name in its last sector each complete with the volume alive, and the
  change's peak, measured as the room's costs are, stays within the
  request's share; seeded with the directory's read keeping every
  sector's number, which passes the share. In the same
  directory, and in one of 2,000 names of 33 characters, at the bound:
  a listing read a page at a time to its end answers every name once,
  and then a walk to each name in turn completes, with the volume
  alive; seeded with a listing answered whole on the first page and
  with a walk that keeps every name it meets, so the bound ends the
  volume under each.
* Forty grants each sending a 64 KiB write to one volume at once, with
  the table full and the batch near its room, complete with the volume
  alive; seeded with the volume's queue on its heap, so the bound ends
  it. A growth whose first part meets a batch a part short of its room,
  and which commits twice more before it ends, completes with the
  volume alive at a bound of the batch's share and the request's;
  seeded with the growth's commits made inside one callback, so the
  batch it started from stays reachable and the bound ends it. After a
  writable mount of a volume whose ownership check holds its sets at
  half the bound, a 64 KiB write completes with the volume alive;
  seeded with the check run in the volume's own process.
* An allocator whose count states 100 clusters more than the FAT has
  free, and a write that extends a file across three parts on it,
  answers `eio` at the part whose search finds too few, and the
  volume ends `failed count`; seeded with that part answering
  `enospc`, which the test refuses since bytes were written.
* A directory entry with a long-name sequence of 21 parts: the name
  lists under its short name, and its removal selects the short entry
  alone; seeded with the reader taking the whole sequence, so the
  removal selects 22 slots.
* A listing fid kept open across the `rmdir` of its directory and a
  commit, then a create that takes every free cluster: its next page
  answers no name of another directory or file; seeded with the removed
  directory's chain released at once. A `readdir` from an offset past
  FAT16's root's slot count, and from one past a directory's end marker
  over stale slots, answers an empty page; seeded with the end left
  unchecked, so the root's page lists the data area.
* While a listing fid holds a removed directory, a create, a mkdir and
  a rename into it, a rename of it and a walk from it, answer `enoent` and write
  nothing, and its `readdir` and `getattr` still answer; then, after
  its clunk and a create that takes every free cluster, the volume's
  ownership check at the next mount finds every cluster in one file;
  seeded with the create's refusal dropped, so the new name lands in
  the removed directory's clusters, which its clunk frees and the
  create gives another file.
* A listing whose first page ends with a name that has only a short
  entry, after which that name is removed and a name of three
  long-name entries created whose run starts in its slot and goes on
  past the next page's offset: the next page does not list that
  name under its short name, and a `readdir` from an offset made up
  inside a long name's entries lists from the next name; seeded with
  the page starting at its offset without reading the slot before it,
  so the name is listed under its short name.
* A listing read to its end, then a create, then a `readdir` at offset
  0 and on to the end: the new name is listed, though it lies past the
  end the first pass found; seeded with the end kept from the handle's
  first page, so the name is not listed.
* Holds: 10,000 grants in turn, each walking into the volume's root and
  then letting it go, leave the table holding only the root, which the
  mount itself holds, and the volume watching no grant; with the table full of holds of
  distinct grants on one file, a further grant's walk into the root
  answers `enfile` and changes nothing. Seeded with a grant's hold on a
  file it shares not counted, so the grants holding one file pass the
  table's share, and with a grant watched until its end, so the watched
  grants outnumber the holds.
* With no `fsync`, under the volume's own spawn options and bound, with
  the table full of holds and a 64 KiB read between changes: on a
  FAT32 image of 512-byte clusters, a copy of four times
  `media_volume_bytes`, 100,000 one-byte writes at scattered offsets of
  a 64 MiB file, a 64 KiB write 16 MiB past a file's end, and the
  creation and then removal of 100,000 empty files across 1,000
  directories; and on one whose free clusters lie one in each FAT
  sector, a truncate that lengthens a file by 1 MiB, so that every
  entry of a full batch lies in a FAT sector of its own. Each completes
  with the volume alive, and after every change the batch holds at most
  its room. Seeded with the admission skipped for directory images, so
  the names pass the room; with a growth that takes every cluster it
  needs in one part, so the truncate passes it; with a gap's zeroes
  built as one binary before its first part; and with a commit that
  builds every FAT sector of a step before it writes the first: the
  bound ends the volume under each.
* The words a FAT entry, a directory image and a chain to free cost at
  a commit's peak, measured on the BEAM, are at most the costs the room
  is derived from, and the words a file's first hold costs, with the
  grant's watch, at most the cost the table is derived from, and the
  heap words a request and the rest of the volume's state hold at the
  peak of the memory test below, at most the 4,350 the request's share
  leaves ([design-drives.md](design-drives.md#time-and-memory)); seeded
  with each cost stated a word below what is measured. The largest change the format allows, a rename of a
  directory between two directories whose old and new names each take
  21 slots across sector boundaries, into a directory that must grow,
  fits the empty batch at the room a volume derives, and at a
  room that cannot hold it answers `eio`; seeded with the change run
  again after a commit of the empty batch, which never answers.
* A file truncated to one cluster and then written past it, in one
  batch: the window's record shows the truncate's commit, its cutting
  step flushed, before the write's link of the cut cluster, which lands
  in the next batch's linking step; seeded with the growth's `full` for
  a cluster the batch has cut dropped, so the link lands in the batch
  that cuts it.
* The first change after a mount, a write in place: the window's record
  shows the dirty flag's two steps, each flushed, before the write's
  bytes; seeded with the flag set at the first commit, so the bytes come
  first. An append inside a file's last cluster, then `fsync`: the
  record shows the bytes, a flush, and then the size's publication; a
  write in place through a removed file's fid, which adds no item to the
  batch, then `fsync`, which flushes. Seeded with preparation's flush
  skipped when its step has no FAT or directory sector, so the size
  shares the bytes' epoch and the removed file's `fsync` sends no flush.
* At a room of four entries, a truncate that lengthens a file by 100
  clusters commits more than 30 batches, none before the last publishes
  the file's size, and the image read back holds the new size and
  zeroes; seeded with each part publishing the size it reached.
* A write 16 MiB past its file's end, on a volume with fewer clusters
  free than that, answers `enospc` with no write sent and its file as it
  was; on a full volume, a file
  truncated to 0 and written again is written, after the commit that
  frees its chain; and after the fuzz target's rounds the allocator's
  count equals the free entries of the FAT. Seeded with the count
  unused, so the write sends zeroes before it fails; with `enospc`
  answered while chains wait; and with a release that adds nothing to
  the count, so it falls behind.
* A write the window fails in the middle of a batch ends the volume
  `none failed`, and the next mount is read-only as dirty, and so does a
  write of a change's own bytes that the window fails; seeded with the
  failure ignored, so the batch's later steps are written, or the change
  answered `ok`.

The FAT server's fuzz target also runs random writes, removes and
renames over mutated images, at the room a volume derives and at a room
of a few entries: each round ends with the volume mounted
read-only, a finding, or a finished image on which `Erx::FatVolume`
finds no cluster in two chains or under two names, and which fsimg's
verify passes whenever it passed the starting image; and after every
change of every round the batch holds at most its room.

Name matching
is compared with Windows' rules over Basic Multilingual Plane letters with
and without simple uppercase forms and Deseret letters in both cases.
fsimg creates the images the server reads and verifies those it writes;
nothing of FAT is checked against Linux.

**EROFS and the `system` tree.** fsimg's verification runs on every image
the packer writes, and a host test reads the system partition's image
back out of the medium with fsimg and finds each image package's file in
it byte for byte, seeded with a packer that leaves a package out. A QEMU
test reads a multi-block file of an image package through the `system`
grant and mounts it, seeded with a flipped byte in that package's image,
which reads `eio` (E1). The EROFS reader has EUnit tests over fixture
images fsimg writes from a declared tree (compact inodes, extended
inodes, and an LZ4 image the reader refuses with `enotsup`), its fuzz
target (`tools/fuzz/erx_erofs.rb`), and runs on the host's stock OTP and
in a domain under QEMU. Nothing of EROFS is checked against Linux.
erXos's F2FS is checked by Linux's F2FS driver and `fsck.f2fs` in Linux
guests and by its power-cut harness
([design-f2fs.md](design-f2fs.md#verification)).

**Fuzz targets** cover the partition table with its four extended boot
records, EROFS, F2FS, FAT and littlefs images, the hash-checking reader,
the driver's completion decoder, the SD controller's response,
register-set and `interrupt` decoders (each returning a value or a
refusal for every input, the CSD and OCR target checking the admission's
properties on every pair it admits, so the seeded fault that accepts any
`READ_BL_LEN` makes it find an admitted card whose last byte address does
not fit 32 bits), update manifests, the boot-selection
record and the QEMU harness's slot parser, each built for the host
(`make check-fuzz`): the Erlang decoders on the host's stock OTP, the C
parsers natively. Runs on the boards check what QEMU cannot: each board's
trial request across its reset, a damaged record, and the firmware's
watchdog settings
([design-platforms.md](design-platforms.md#trial-requests),
[plan.md](plan.md#m12-storage-networking-boards)).

## Performance

Reading an EROFS block costs a read from the medium, a copy into the
domain and a SHA-256 of the block, which dominates once the block is in
memory: an estimated 4 to 20 us for 4 KiB at the 200 MB/s to 1 GB/s of
portable C (an estimate from the cost model of
[design-live.md](design-live.md#performance)), the only path on the
Raspberry Pi 4, whose cores have CRC instructions but no SHA-256
instructions, and an estimated 2 to 4 us on the Raspberry Pi 5, whose
cores have them, at an estimated 1 to 2 GB/s (the boards' CPU features
are in [design-platforms.md](design-platforms.md#references)). The
reader's Erlang work
per lookup, a binary search over cached directory blocks, is an estimated
1 to 5 us under BeamAsm. Writes to the data partition and to FAT are
bounded by the medium: an SD card's 20 to 100 MB/s is 40 to 200 us per
4 KiB block (an estimate from the cards' rated speeds), against an
estimated few microseconds of Erlang per block. A long copy to a FAT
volume sends its data as it arrives and commits a batch, three steps
and their flushes, each time the batch's room is spent, about a
thousand FAT entries at 2 MiB: an estimated once every 32 MiB at
32 KiB clusters, every 4 MiB at 4 KiB clusters and about twice a MiB at
512-byte clusters, beside the commit every 5 s (unverified: an estimate
from about nine heap words an entry, which the volume's measurement of
an entry settles,
[design-drives.md](design-drives.md#time-and-memory)). A FAT write that
covers a sector only in part reads it first, so many small writes into
one sector cost a read and a write each
([todo-performance.md](todo-performance.md)).

The FAT server's common operations cost, in window requests, with D the
sectors a directory holds up to its end marker, R the sectors one request
carries, and N a file's clusters; the cache's own cost is a lookup per
sector ([The metadata cache](#the-metadata-cache)):

| Operation | Without the cache | With it | Least |
| --- | --- | --- | --- |
| a lookup in a directory whose sectors and chain's FAT sectors the cache still holds | D, one sector a request | 0 | 0 |
| a lookup in a directory the cache does not hold, or holds in part | D directory requests | for its directory sectors, one request for each stretch of them the cache lacks that lies in a row, at most R sectors each, so ceil(D/R) for a directory in a row the cache does not hold; for its chain, as for a link below | the same |
| a link the walk's last run does not hold | one request of min(R, the FAT's rest) sectors | one request of the FAT sectors its remaining links fill that the cache lacks, at most R; none when it holds them | the same |
| a file overwritten in order, one cluster a request | N(N+1)/2 links followed in all | N | N |
| q reads of one file from before its position | q walks from the first cluster, each reading its FAT runs | q walks, reading no FAT sector after the first while the cache holds the chain's FAT sectors, and each evicted one again otherwise | one walk |

The links a walk follows in the cache, and the names a lookup decodes
and folds from cached sectors, are work in the volume's process alone;
which of them is worth keeping in decoded form is on the watch list
([todo-performance.md](todo-performance.md)).

Each figure has a counting test on the host, over a fake window that
counts requests and sectors, with the seeded fault that must fail it:

* Ten lookups each of the first, the last and a missing name in a
  directory of 128 sectors in a row, at R = 128: one request for the
  directory, counted apart from the requests for the FAT sectors of its
  chain, which are as for a link above, then none of either. Seeded with the
  directory's sectors read past the cache, and with the directory read
  one sector a request.
* The same directory on a volume of 512-byte clusters, its chain once in
  a row and once fragmented into runs of 4 clusters: one request for the
  directory in a row, 32 fragmented. Seeded with runs that stop at a
  cluster's end.
* The same lookups with a share smaller than the directory: each lookup
  reads only the sectors evicted since the last, never more than D.
  Seeded with a trim that empties the cache.
* Reads of a 1,024-cluster file at offsets moving backward, one cluster
  each, from its last cluster to its first: the chain's FAT sectors are
  read from the medium once in all, each later walk from the first
  cluster following the chain in the cache. Seeded with the FAT runs
  dropped at the end of each walk.
* 1,024 cluster-sized overwrites in order of a file of 1,024 clusters:
  at most 1,024 + 1 links followed, counted by call counts on the
  allocator's link read, and the FAT read in runs. Seeded with a write
  that walks from the file's first cluster.
* Repeated one-cluster overwrites at R = 128: each miss asks for the FAT
  sectors its remaining links fill, never 128. Seeded with the walk's
  run sized by R alone.
* A run of creates, writes, renames and removes over a fake medium, after
  each of which every cache entry equals the fake medium's sectors.
  Seeded with a directory image written past the plans' writer's
  hand-off to the cache.

The driver's cost per
request is an Erlang message to the window, the NIF's descriptor post and
one interrupt delivered through the runtime's event loop, so
interrupt-to-completion latency includes the runtime's scheduling; gate G9
measures it per device class and decides the completion batching
([design-system.md](design-system.md#the-driver-table)). A block that
crosses a connection costs one more copy, out of the lane at the client.
`tools/erx bench fs` measures sequential and random reads of an EROFS
image, the data partition and a FAT image, and a `find` over 10,000 files,
on QEMU under HVF and on both boards, against the same operations on the
release file system in the same run, as the baseline, and `tools/erx bench
blk` the driver's throughput and latency against the device's rated
figures. Uncompressed slots fit the boards' media, an estimate that a
decision gate of [plan.md](plan.md#decision-gates) checks against the slot
images' sizes.

The SD controller's programmed I/O moves each 512-byte block as 128
register accesses through `data` and takes one interrupt per block, all
on the device process's core; a 4-bit bus at default speed's 25 MHz
carries at most 12.5 MB/s. What a request of *n* sectors costs, and the
least it needs:

| Per request of *n* sectors | Programmed I/O (0.2) | ADMA2 | Least |
| --- | --- | --- | --- |
| data-port accesses | 128*n*, in *n* FIFO runs | 0 | 0 with DMA; 128*n* without |
| device-NIF calls moving data | *n* (`read_fifo/4` or `write_fifo/3`) | one `post/4`, one `complete/2` | 1 to hand the extent over, 1 to take it back |
| interrupt status events (one delivered interrupt may carry several) | command complete, *n* buffer ready, transfer complete | command complete, transfer complete | 2 |
| copies of a read's bytes | 1 store from the port into the request's binary, and ERTS's reallocations as the binary grows, fewer than 2*n* x 512 bytes in all | 1, the completion's copy out of the pool | 1, since no binary aliases DMA memory (R9) |
| copies of a write's bytes | 0 beyond the accesses | 1, into the pool | 1 with DMA |

The command words, `blksizecnt`, `arg`, the response reads and a
write's CMD13 are the same in both modes. One BIF per word would make
128*n* calls, each decoding the device and looking `data` up, and a
read's blocks joined into one binary at the end would copy each byte
twice; the FIFO run removes both. Whether the device process keeps up
with the bus is unmeasured: `tools/erx bench blk` on the board measures
it, at default and high speed, and ADMA2 is the fix if it does not.

**The first boot.** erXos's F2FS's format writes mostly the first copy
of the NAT as zeros, since a reused card's old bytes there would read as
entries; the NAT's size follows the main area until the checkpoint's
bitmap caps it at about 58 segments a copy
([design-f2fs.md](design-f2fs.md#formatting-a-volume)), so the format
writes about 70 MiB on a 32 GB card and about 120 MiB on a card of 64 GB
or more (estimates from the sizing rules the format follows). At the
12.5 MB/s that the SD controller's programmed I/O carries at most, that is
at least 6 and 10 s, and a first boot takes that much longer; the fresh
sector's read, the table's rewrite and the two clears add one sector read
and at most five sector writes. The rate is unmeasured, and the cost is on
the watch list ([todo-performance.md](todo-performance.md)).

## Portability

The rules are the same on every platform; the record and the trial request
are each platform's, under one contract ([System
updates](#system-updates),
[design-platforms.md](design-platforms.md#slots-and-the-boot-selection-record)),
and a platform without a trial request reports the boot value `unknown`
and takes no update. The driver's device process is the part that differs
per controller: `erx_blk_virtio` for virtio-blk on QEMU, `erx_blk_sd` for
an SD host controller with SDHCI's register set, which the Raspberry Pi
4's EMMC2 is and which another board's SDHCI controller reuses with a row
of the device-kinds table. Each is an Erlang module over the same device
NIF, answering the same transport contract, with the controller's
registers named from its CMSIS-SVD description
([design-platforms.md](design-platforms.md)); a new controller is a
module, a row of the transport table and its builder in `erx_blk_write`,
and nothing above the transport moves. Which domain holds the
device is each board's configuration. The primitives' use of a CPU's CRC
and SHA-256 instructions sits behind the architecture layer, with portable
C beside it ([design-runtime.md](design-runtime.md#per-byte-primitives)).

## Dependencies

No dependency beyond those in the dependency table of
[design.md](design.md#dependencies): littlefs as the stopgap for
read-write storage, the Raspberry Pi firmware, and the small verifier of
update signatures; fsimg, which writes and verifies the EROFS images and is
the FAT server's oracle, and the Linux oracle guest's F2FS tools, as host
tools invoked as subprocesses and never part of an image; LZ4's decompressor is the option if the media lack room for
uncompressed images. The block driver, the EROFS reader, erXos's F2FS,
the FAT server and the slot writer are erXos's own Erlang.

## Alternatives considered

**One storage domain with the whole medium.** A single domain would parse
the partition table and the file systems, verify the EROFS images and
write the slots. A crafted data partition that broke its file system
would then reach the slots, the boot-selection record and every
principal's files, and survive updates. Partitions as windows, a slot
writer of its own and hash checks where blocks are consumed confine each
parser to its own partition ([Invariants](#invariants), PW1).

**A native block driver in a domain of its own.** The driver would be C
in a domain that serves windows to every storage domain over a kernel
gate. Rejected by the decision that drivers are Erlang: the
Erlang driver's partition parser and completion decoder fail a process
instead of corrupting memory, its windows are processes the inspector and
tracer show, and it needs no native runtime of its own. A domain of its
own for the device remains the configuration for a board whose controller
is unconfined, with the same driver.

**littlefs in a sub-space port of the storage domain.** The port would
confine littlefs's C to a channel and a data area, so that a crash ends one
volume's port and a memory bug in it cannot reach the block driver, the
device and every window on the medium, which the default configuration
puts in the same runtime. It loses: the channel, the owner's block-request
checks and the port's budget would be a mechanism with no consumer
beyond a stopgap that F2FS replaces before 0.2 and that development
builds, which run only trusted code, run as a NIF until then.

**Converting the partitions.** A conversion from littlefs to F2FS, in
place or by an update whose release reads both, would keep files and
keys across the change. Rejected: a conversion needs a proof
of its own, and no release owes compatibility to an earlier one's
storage while erXos is in development, so an installation creates both
partitions afresh.

**File systems in C.** erofs-utils' library as the EROFS reader in every
runtime, and erXos's F2FS in C in a native storage domain. Rejected by the
decision that system code is Erlang: an Erlang file system's grants
and open files are processes that can be inspected, traced, supervised and
upgraded live, and its parsing bugs fail processes instead of corrupting
memory. The cost is per block, where the medium and the hash dominate
([Performance](#performance)), and the per-byte work stays in C.

**An EROFS writer in the Ruby packer.** The packer would write EROFS images
itself. It loses: fsimg writes reproducible, uncompressed images and
verifies them, and as a host tool it costs nothing on the target and
shares no code with erXos's reader, which strengthens the check of the
reader. The packer takes the job over only if fsimg stops being
reproducible.

**A slot as one partition, with images at offsets the boot image
records.** The firmware's FAT would cover the slot's start and EROFS
images would follow it at offsets the packer fixes, each reached through
a window of its own. It loses: each image then needs a window, a record
of its extents in the manifest and a reader of that manifest in whichever
domain serves it, and a file there is reached by a second mechanism
beside the path to a grant that every other file takes. Two partitions
make the system partition one file system with one server, found from
the medium layout and the boot value alone, as the Raspberry Pi's own
A/B layout gives each slot a boot and a root partition
([references](#references)).

**Packages in the boot image.** The firmware would load them with the
rest. It loses: the boot image stays in RAM for the whole boot, out of
the room `root_memory` leaves, and a domain's release slice is the one
provider no other domain can be granted, so a package there is readable
by its own domain alone.

**The system partition's directory unauthenticated.** The backend would
parse the partition with no tree, through a second block source of the
reader that only it builds: every package there checks itself, so a
crafted directory could only misname or hide a file, which the file
check and the readers' checks make harmless, and each block a client
reads would be hashed once. It loses: E1 would carry a named exception,
held by a module rule and a build-check rule on that second source, and
a crafted partition would reach the EROFS parser of a domain that, in
the default configuration, also serves principals' files. The tree
costs a second SHA-256 of each package block read through the `system`
tree, measured on [todo-performance.md](todo-performance.md), and a
manifest field the update writes.

**The hash tree checked in the driver.** The block driver would check
each EROFS block against the tree before handing it out, once for every
client. It loses: the check is the funnel E1 rests on, and it must happen
in the domain that consumes the block, on the domain's own copy, or a
driver's bug or compromise would be trusted with every release's
integrity (ST-R1); N copies and N hashes for N domains are the price.

**Per-file hash trees.** fs-verity and Fuchsia's blobfs keep one tree
per file. The EROFS metadata the reader parses (superblock, inodes,
directories) then needs a tree of its own, as composefs and Apple's
signed system volume both add, and erXos updates whole slots, so sharing
files between images gains nothing. One tree per image covers metadata
and data with one root hash.

**Whole-file fingerprints.** FreeBSD's and NetBSD's veriexec hash a
whole file before it is used, which reads a multi-gigabyte file before
its first page and cannot report one bad block.

**An HMAC per sector.** FreeBSD's `geli -a` authenticates each sector,
which needs a secret on the device and gives no protection against
replaying an old sector.

**Install-time checks only.** OSTree, Nix and OpenBSD's signify verify
content when it is installed. They give nothing against a medium swapped
later or against bit rot, which the tree catches at read time as `eio`.

**Formatting on the host, at installation.** A host step makes every
volume at the packed size, so a card written with `dd` or Raspberry Pi
Imager keeps a 128 MiB data partition, every card from one image shares
its volume's UUID, and the host carries a second path to a volume beside
the guest's. littlefs, the stopgap, works this way until F2FS replaces
it; formatting in the guest serves every writer with one path, and the
host writes the image and nothing else.

**Formatting whenever a mount fails.** Simpler, and it turns every
damaged volume into an empty `/data`. Android's `fs_mgr` formats at
mount only a partition marked formattable that it finds wiped, and leaves
a damaged volume to the user's own wipe (Android's `fs_mgr.cpp`, read
for this design). The fresh flag is the mark, and `erx.data=format` is
the user's explicit wipe of a volume that no longer mounts.

**A blank head as the mark.** Formatting only a partition whose first
2 MiB read zero needs no state, but it needs the image to carry zeros
over both heads, so the image cannot end before the vault's partition;
a reused card written by a tool that skips runs of zeros keeps old bytes
there and is refused; and a fault that zeros a volume's head turns it
into an empty partition. A flag the packer writes says what the bytes of
a partition cannot: that this installation has not made its volume yet.

**A fresh sector that refuses what it cannot read, without stamps.**
The fresh sector alone, with an exact encoding of every state, "both
initialized" among them, and a malformed sector refused, would keep an
earlier installation's volume from mounting after a torn clear. But a
sector damaged at any later boot, by a device's fault or a cut of a
write near it, would refuse a working
installation whose volumes are whole. One flag per sector narrows which
clear a tear can reach, but leaves a never-formatted partition's old
volume mountable when its own sector is damaged. An installation identity,
written by the packer and by each format into its volume and compared at
every mount, refuses an old volume, but carries a value through every
volume's metadata and still refuses a working installation when the
sector holding it is damaged. The stamps make an old volume impossible
once the medium is written, so damage to the fresh sector, or a failed
read of it, at any time costs at most a refused mount of a partition not
yet formatted and, when the data flag is the one lost, the data
partition's growth.

**The stamp as the only mark.** A possible later simplification: the
mount step formats a partition whose blocks 0 and 1 hold the stamp, the
partition process grows the table when the data partition's do, and the
fresh sector and its clear go. The format already keeps the stamp in
block 0 until its last write, and the partition process already reads
each flagged partition's block 0 before admitting the table, both for
the guard the stamp is; what is left to weigh is whether the flag, a
second mark that the packer alone sets, is worth its sector and its
clear.

**The flag in the record itself, written by the slot writer.** The
record is the firmware's `autoboot.txt`, with exactly two encodings and
rewritten only at a commit, a boot-critical sector a torn write leaves
unbootable; a flag there would double its encodings and add a rewrite at
every first boot. The slot writer, which alone writes the record and the
reset count, holds no window on the vault's or the data partition and
learns nothing of their mounts, so a clear through it would take a
conversation from the storage domain through the system domain's update
service. The partition process already writes the table's records at
the first boot, its windows already carry each request of their
partition's storage domain to it, and a clear on a window can reach only
that window's partition's flag.

**Growing the volume in place.** Growing an F2FS volume to a longer
partition is a feature of its own, a resize of the volume's metadata
that must be cut-safe too. A volume never exists before the growth, so
nothing needs resizing.

**Growing without the flag, whatever the partition holds.** A volume
under a grown partition gains nothing, and F2FS could not use the
sectors past its own end. Tying growth to the data flag keeps the table
and the volume the same length.

**The storage domain asking the driver to grow.** A request on the data
window would change a held window's length. Growing at admission names
every window at its final length, and the partition process, which alone
reads the table and knows the capacity, alone writes it.

**Discard to zero the NAT.** Whether an erased SD sector reads zero is
the card's to say, and a format that relied on it would read old bytes as
entries on a card that says otherwise; the format writes its zeros.

A package's header names an image as Android's AVB hashtree descriptor
does: root hash, salt, block size, hash algorithm and data-block count
([design-packaging.md](design-packaging.md#the-package)).

**Where other systems join requests.** FreeBSD joins at the buffer
cache: `cluster_write` holds a file's sequential dirty blocks and writes
them as one transfer up to the mount's `mnt_iosize_max`, and
`cluster_read` reads blocks the file system maps as contiguous in one
([S 2] lines 92-333, 633-800); FFS moves a file's new blocks to make
them contiguous before that ([S 6] lines 479-492). Its queue below,
`bioq_disksort`, only sorts: an ordered request or any request but a
read, write or delete goes to the tail as a barrier, and a batch of 128
bounds how long a sort may starve a request ([S 1] lines 27, 247-300).
CAM's scheduler holds only deletes back, to let the driver combine
them, and a flush releases them ([S 3] lines 320-321, 1276-1290). The
drivers split instead of joining: the SD driver cuts a request at the
controller's `max_data` blocks and joins only the remainders of erases
([S 4] lines 540, 1184, 1261-1265), and virtio-blk's largest request
follows from its segment count ([S 5] line 790). NetBSD's and OpenBSD's
queues sort, NetBSD's with bursts by priority, OpenBSD's in scans of a
fixed count, and never join ([S 7], [S 8] lines 238-257,
[S 9] line 358). QNX's io-blk, the buffer cache, issues each transfer as one
contiguous run of at most `maxio` sectors, 128 by default ([S 12]).
macOS's IOBlockStorageDriver documents deblocking unaligned transfers
and breaking up requests past `_maxReadByteTransfer` and
`_maxWriteByteTransfer`, and no join ([S 13]). Linux joins in the block
layer: a request that arrives contiguous with one already queued is
merged into its back or front, requests held in a software staging
queue merge with adjacent ones, which its documentation calls plugging,
`nomerges` turns the merging off for
random loads, and `max_sectors_kb`, at most the hardware's
`max_hw_sectors_kb`, bounds the result; the deadline scheduler checks
expiry only between batches of `fifo_batch` requests ([S 10], [S 11],
[S 14]). So every system joins where the requests already meet: the
BSDs, macOS and QNX in the file system and its cache, where the writer
knows its run, and Linux in a queue many independent submitters share.
In erXos the writer knows its run, as in the BSDs, and no queue holds
requests that could meet: a window has one client and one request at a
time, and two windows on one medium cover different partitions.

**Joining in the device process.** A sorting and merging queue in each
transport, as Linux's, would see at most one request of each window,
and the windows of one medium never touch, so it would find nothing to
join, while it would need barrier rules for flushes, a batch bound
against starvation and a deadline for each merged request. Rejected.

**A phase as one call to the window.** The window would take a phase
and send its requests itself. Its call would then carry many transport
requests, so its deadline would grow with the phase, and a drive's
grant bounds one call to `max_request`, 64 KiB, about one request
already. Each request crossing on its own costs a message, small next
to a command on the medium. Rejected.

**Holding requests for a while to see what follows**, as Linux's plug
and CAM's delete batching do. The writer already holds its whole phase,
so a timer would add latency and find nothing more. Rejected.

**Joining across a gap**: reading the gap to make one read of two
extents, or reading the old sectors under a gap to make one write.
Each trades a command for bytes moved and, for writes, a read before
the write; no writer here asks for it. Read-ahead is a reader's
choice, outside the block layer. Cut.

**Aligning requests to `max_sectors` boundaries of the medium**, which
some cards may write faster. F2FS's segments are aligned already, and
no measurement asks for it. Cut.

**More than one request in flight from a window.** The SD controller
and the USB Bulk-Only transport run one command at a time, so only
virtio could use it, and F2FS splits every run at `max_sectors`, so a
longer run is a series of 32 KiB requests. Its cost is the backlog argument of the
answer bound above, which counts one request of each window ahead.
Cut until a measurement of longer runs asks for it
([todo-performance.md](todo-performance.md#storage-and-file-systems)).

**A fixed wait limit, admission by the summed worst case of the
backlog, or an in-flight bound from each request's worst case.** A
fixed wait limit fits one worst case ahead: behind a 16-block SD write
taking its whole worst case, a one-block read waits 9 s, and two such
writes take it past a 10 s limit, though the read would have finished
in time. Admitting a request only while the worst cases ahead of it
and its own sum within the bound refuses at once what the bound would
usually have served, since worst cases are rare, and needs a running
sum. Failing an issued request once its own worst case has passed
since its issue gives an SD read 1.1 s, so a guest stalled about a
second under TCG on a loaded host, or a card briefly out of its
specification, restarts the storage domain for a request that would
still have been answered within the 28 s its caller waits anyway.
Issuing by the request's own worst case and failing at the one bound
serves every request that can still be answered in time. Rejected.

**A cache of its own in each file system.** F2FS and the FAT server
would each keep a bounded cache with its own eviction, its own charge
and its own rule for staying right after a write: two copies of one
fact, which a third writer would copy again. One module behind each
volume's one write path keeps the rule in one place
([The metadata cache](#the-metadata-cache)). Rejected.

**The cache as a value in the volume's state.** F2FS holds its cache of
clean blocks as a map in its state, which its pure steps take as an
argument. The FAT server reads through functions its volume hands it,
synchronously, deep inside its walks; a value would have to travel into
and out of every walk, lookup and listing, and the two file systems
would hold the same concept in two shapes. A private table needs neither
and is as private as a heap value, since ERTS refuses it to every other
process. Rejected.

**Invalidating by operation.** An unlink, a truncate, a rename, a freed
cluster or section and the cleaner's moves would each drop the entries
they make stale. That list grows with every operation and fails silently
when one is missed; following the medium's one write path makes it
empty. Rejected.

**Decoded forms without the bytes.** Keeping only an F2FS node's decoded
form would save its block's bytes, but a block met as a second kind, on a
damaged volume, would be read again, and a step needing it as both
kinds would read it again on each run; the forms refer into the bytes,
so keeping them costs little. Rejected.

**A cache in the window or the block layer**, shared by every client of
a medium. The window cannot decode, and the decoding is much of the cost;
it also serves the raw tree and every volume of a medium, so a write
through one would have to reach the cache entries of all, a rule the one
writer per mount makes unnecessary. Rejected.

**File data in the volume's cache**, as a class beside metadata with a
share of its own. It saves a device read for a block read again and
lets a short append find its last block, but not the round trip between
domains, which a client's cache saves too; and once a client maps the
file it holds a second copy of every page, the double caching the
systems that unify files with virtual memory removed
([research-fs-caching.md](research-fs-caching.md#synthesis-the-design-dimensions),
1 and 2). File data belongs to the file's identity and version, in the
session's file objects and the planned evictable file object.
Rejected.

**Keeping a written block's form from the writer's value.** It saves one
decode a written block, but the encoder changes the value on its way to
the bytes, so the form could disagree with the medium, and two routes to
a form would have to be kept equal. Decoding from the bytes on first use
is the one route. Rejected.

## Risks and open questions

| Risk | Likelihood | Impact | Mitigation |
| --- | --- | --- | --- |
| erXos's F2FS, written from a specification of a GPL implementation's format, is challenged as derived from it | low | high | a clean room: the specification's author implements none of it and the implementers see only the specification; a legal review of the clean room before any distribution includes it |
| An SD card loses or tears an acknowledged write, the one-sector rewrite of the boot-selection record included | medium | high | the record changes only at a commit; the power-cut harness covers lost and reordered writes between flushes; each board's port tests what its firmware does with a damaged record; a torn record needs an installation, since no normal boot may rewrite it |
| On a board, the trial request does not survive the reset that ends a trial, or an unreadable record stops the firmware instead of falling back ([design-platforms.md](design-platforms.md#trial-requests)) | medium | high | each board's port tests the trial path before it accepts updates: a requested trial boots the spare once, a crash or hang in it boots the committed slot, and a damaged record is tried in place; a dropped request shows as a failed trial |
| A board firmware's watchdog settings do not behave as documented, or are missing ([design-platforms.md](design-platforms.md#the-watchdog)) | medium | medium | each board's port tests a trial whose firmware stage hangs; without them, such a trial needs a power cycle, as U3 states |
| An SD card's erase of one allocation unit outlasts a discard's 18 s issue allowance | low | the storage domain restarts at every discard, paced by its hold ([design-recovery.md](design-recovery.md#restarts-are-paced)) | the board probe times one unit's erase and records the SD status's erase fields; a card past the bound is a reason to report `discard => none` for it |
| Open: requests above 8 KiB on an SD card. Bergmann's card wrote efficiently only from 64 KB, and ADMA2 and high speed would raise the bus rate; the 16-sector limit is the largest power of two whose write, at the allowance the Physical Layer guarantees, is still issued behind one of its length, so the data partition's and the vault's file systems never meet `eio` from each other's largest write on a card within its specification, at twice the commands of 32 sectors | open | slower writes than the card allows | recommendation: keep 16 sectors and let the card profile measure 8, 16, 32, 64 and 128 KiB writes and each write's busy time; when a request is issued already follows from its own allowance and `blk_answer_ms`, so a larger limit needs no new bound, only an allowance the specification still guarantees, never one below it |
| Open: whether 0.2 moves SD data by ADMA2 on the Raspberry Pi 4. Programmed I/O runs everywhere, QEMU's `raspi4b` model included, which offers no ADMA2, and costs 128 accesses and one interrupt a block on the device process's core; ADMA2 costs none of those, but the controller's capability, whether it fetches the table at the address write and how it reports a length mismatch are left to the board probe | open | the device process's CPU per MB on SD, and the bus rate high speed would allow | recommendation: 0.2 ships programmed I/O with FIFO runs, whose counting test lands with it; ADMA2 follows once the board probe has settled its three questions and `tools/erx bench blk` shows the device process's time per block matters against the bus |
| Open: the metadata cache's shares ([The metadata cache](#the-metadata-cache)) | open | too small a share re-reads hot metadata; too large a one takes memory the domains need elsewhere | recommendation: the data partition's F2FS 4 MiB of metadata, the bound its cache of clean blocks has, with its headroom beside it; each FAT volume `media_cache_bytes` 512 KiB, its share and one run of headroom, at most 4 MiB for the media domain's eight volumes; fixed shares, no borrowing between them; `tools/erx bench fs` and a `find` over 10,000 files on both boards settle whether they are right |
| Open: whether a FAT directory sector is kept decoded, its entries and folded names, rather than as its bytes | open | a lookup in a large cached directory decodes and folds every name again, work in the volume's process alone | recommendation: keep the bytes, which cost the least to copy out of the table, until the watch list's measurement of a lookup in a directory of 2,048 entries shows the decoding matters; then keep each sector's decoded entries and folded name fragments as its form, leaving the joining of a long name across sectors to the lookup, and never an index of the whole directory |
| Open: a client cache for ordinary reads of file data ([The metadata cache](#the-metadata-cache)) | open | a file read again crosses to its server and reads the medium again | recommendation: design it with the file-backed evictable object, keyed by identity and `data_version` as file objects are, not in the server; until then measure repeated reads in `tools/erx bench fs` against the release file system |
| Open: whether `erx_verity`'s cache of checked blocks takes the metadata cache's segmented order, so one module holds the replacement policy of both ([research-fs-caching.md](research-fs-caching.md#questions-erxoss-design-must-answer), 8) | open | two replacement policies for blocks of the same kind of work | recommendation: keep them apart: `erx_verity` runs in every reading process and keeps its blocks in the process dictionary, while the metadata cache is one volume's private table; revisit when the evictable file object's design decides where checked package blocks live |
| Open: the SD card's cache ([Why the cache stays off](#the-sd-host-controller)) | open | A2 cards' small-write figures out of reach | recommendation: keep it off until the card profile shows a gain with one request at a time; turning it on changes the start and the flush alone |
| The Erlang block driver misses the controller's timing or costs too much of its throughput | medium | slow storage on the boards | `tools/erx bench blk` at gate G9 per controller; completion batching; a per-byte C primitive for the ring work as a measured exception row in the driver table ([design-system.md](design-system.md#the-driver-table)) |
| The default configuration puts the block device and the data partition's file system in one domain | low | a logic bug in the Erlang file system that reaches the device NIF, or a storage-domain restart that drops every window on the medium | the build check that only the driver's modules reference the NIF; Erlang's memory safety; the native stopgap in a sub-space port; the configuration that gives the device a domain of its own, required where the controller is unconfined and available elsewhere |
| Erlang file systems are slower than the boards need, on the Raspberry Pi 4 above all, which has no SHA-256 instructions | medium | medium | `tools/erx bench fs` on both boards; metadata caching in the reader; the per-byte work already in C; G12 and G13 measure before littlefs is replaced |
| A parser bug in the EROFS reader | low | low | on the boot medium and in packages it parses only blocks that passed a hash tree whose root the boot image pins, through a package's header or the system partition's root hash, so a crafted file or partition reaches no parser; a drive's image, which it parses unauthenticated, reaches it only in that volume's process of the media domain; a malformed structure fails the operation with `eio`; its fuzz target; fsimg's images as its oracle |
| The kiosk and every app depend on the storage domain that serves `system`, which in the default configuration also serves the data partition | medium | medium | the same dependency every installed package and principal's file already has; every domain's release lies in the boot image, so the console's login and the update path run without it; a configuration may give the `system` window to a storage domain of its own; the boot-to-first-frame measurement of [todo-performance.md](todo-performance.md) |
| A FAT volume removed or cut off while written loses files or clusters | high, for removable media | low | the dirty flag set and flushed before the first change; an ownership check before a volume mounts writable; batches of five flushed steps, new chains allocated and written before they are linked, sizes grown after their chains and shrunk before them, and chains cut before they are freed; each FAT sector of a step keeping the FAT's rule on its own, a link across sectors written after its target is allocated and a chain freed across sectors in rounds; clusters freed in a batch allocated only in a following one; FAT12 refused; a harness that reorders writes between flushes; a dirty volume mounts read-only; repair on another machine |
| The SD controller's base clock in the capabilities register is wrong on the board | low: FreeBSD runs EMMC2 on it | a card clock too fast fails identification or transfers with CRC errors; too slow costs throughput | the board probe's timed slow read; the platform record's `clock` for the SD unit if the probe disagrees |
| A fact the SD design leaves to the board probe (1.8 V signalling at hand-over, card detect, write spacing above 400 kHz, the base clock, command inhibit after a timeout, a cache the firmware left on) proves different on the board | medium | the card fails identification, or a step fails its deadline; a card the firmware left at 1.8 V cannot be driven, since only the firmware switches its regulator | each is a line in the log and no device process, never a wrong answer; [the board probe](#the-board-probe) settles each before the board pass counts |
| The first boot's rewrite of the master boot record is torn so that the firmware no longer boots the card | low: once per medium, a few milliseconds | the card does not boot | the master boot record is the only sector in use of its erase unit; a torn extended boot record is rewritten at the next boot while the flag is set; the Raspberry Pi 4 checklist records what the firmware does with a damaged extended entry or signature; the image written again from a host |
| The fresh sector is lost, or cannot be read, before the first boot clears a flag | low: a cut of a clear during the first boot, or a read the device fails | the vault's or the data partition that still holds its stamp is refused, a data partition whose flag was lost before it grew keeps its packed length, and a table a cut left mixed is refused whole; no earlier volume mounts, since the stamps removed both | a failed read is read again at the next boot; `erx.data=format` for the data partition; the image written again for the vault and the table |
| A device reports more capacity than it has | low, for counterfeit cards | the format and mount succeed, and writes fail with `eio` once allocation reaches the missing storage | none on erXos, which does not test capacity; the card replaced |

Beyond the rows marked open and the SD controller's board probe above,
one question of the first boot ([The first boot](#the-first-boot)) is
open; the clean room's legal review, the refusal to convert either
partition, and the custody of the release key outside this design are
decided
([plan.md](plan.md#beyond-the-plan)).

1. **A reset from inside the system.** From a host, a reset is the image
   written again, which sets both fresh flags and writes both stamps. A
   command on the machine would have the partition process write the
   stamps and then set the flags, writes nothing on the machine makes
   today, since a flag names nothing over a block 0 that is not the
   stamp, after the volumes are frozen at shutdown, and
   then reset the machine; a whole reset must also clear the vault's
   sealed state. Recommendation: design the command with the vault, at
   M11, as a line of `/svc/machine/ctl` beside `reset` and `off`
   ([design-system.md](design-system.md#a-sessions-request)), and until
   then document writing the image again in the guide.

## References

* [design-f2fs.md](design-f2fs.md): erXos's F2FS, its features,
  durability, recovery, cleaner and oracles, and the F2FS facts records
  it rests on.
* [research-boards-storage.md](research-boards-storage.md): file systems
  (the EROFS format's documentation and licenses, erofs-utils' licenses
  file by file, F2FS's feature bits and mount options, dm-verity's
  format, littlefs), booting a chosen partition on the Raspberry Pi, and
  cryptography libraries, each dated, with its sources.
* Linux's dm-verity on-disk format (version 1, SHA-256), as the research
  record checks it.
* Raspberry Pi documentation, `autoboot.txt`
  (https://www.raspberrypi.com/documentation/computers/config_txt.html#autoboot-txt;
  source `documentation/asciidoc/computers/config_txt/autoboot.adoc` of
  https://github.com/raspberrypi/documentation at commit
  `c6a64966af136da21a1e55551c5a395cb6987fce`, SHA-256
  `dd03ad4545f902e95dc2530b48072ff5f71bee844f46aaa628c7e0f3bfd751a0`,
  read 2026-11-15): `boot_partition` takes a partition number counted
  from 1 (lines 15-17); a bootable partition is FAT12, FAT16 or FAT32
  (line 19); the bootloader reads `autoboot.txt` only to find the boot
  partition, and root partitions are the kernel's to choose (lines 23-25);
  its A/B example pairs FAT boot partitions 2 and 3 with root partitions
  of their own (lines 44-51). How the bootloader numbers logical
  partitions is not stated there, and no erXos boot partition is one.
* The SD controller's sources ([The SD host controller](#the-sd-host-controller)).
  The authority is the SD Association's Physical Layer Simplified
  Specification, version 9.10 (1 December 2023), for the card's
  commands, responses, CSD, SCR, SD status, extension registers, cache
  and identification, and its SD Host Controller Simplified
  Specification, version 4.20, for the controller's registers, resets,
  recovery, divider and data port, of which the driver uses the version
  3.00 register set. Neither is vendored into the tree, whose
  redistribution their terms do not grant; each fact taken from them is
  cited by version, section where it has one, and printed page, beside
  the BSD-licensed code below where that code encodes the same fact. The
  Physical Layer file read is
  `Part1PhysicalLayerSimplifiedSpecificationVer9.10Fin_20231201.pdf`,
  SHA-256 `ee86b20ec02b30797f14ceaf9f760feadb321de12cceb278b917aab7a65380e3`,
  read 2026-11-27. GPL drivers (Linux's,
  U-Boot's) are used only through the facts record,
  [research-sdhci-bcm2711.md](research-sdhci-bcm2711.md), facts and
  working principles without code, written by an agent that writes no
  erXos code for this driver. The facts record cites FreeBSD
  14.3.0-RELEASE at `8c9ce319fef765890ce518cab85d3a470b669849`, while
  this design cites `release/15.1.0`; both were compared for this design.
  The cited files differ only in build interfaces (headers,
  `DEVICE_UNIT_ANY`, `bus_attach_children`), sysctl types, a quirks
  sysctl, two early returns for SPI-mode buses in `mmc.c` and a local
  renamed in `mmcsd.c`'s `mmcsd_task` (lines 1425-1482), so no fact this
  design or the record cites differs, though line numbers shift by a few
  lines; `sdhci_fdt.c`, which neither cites for EMMC2, was reworked. The
  14.3.0 hashes are the facts record's, and its `mmcsd.c`'s is
  `896acbb6e1e7689a006e1232f2c2ec6371b64af3931dba5c57916c5aa1c5557d`. The code reference is
  FreeBSD's SD stack at `release/15.1.0`,
  fetched from github.com/freebsd/freebsd-src and read as data:
  `sys/dev/sdhci/sdhci.c` (SHA-256
  `4551b7d7842dfb2ffcdc2a565686a6dad5d6aa74606abd9cdc647e98d29eb500`),
  `sys/dev/sdhci/sdhci.h`
  (`363ed505d9ec77603b1b0d46e689da80600e72ce5948d5b2efe70571059b2b78`),
  `sys/dev/sdhci/sdhci_fdt.c`
  (`22c3d06cb2f3b31f9d37c0e4c92e8eef802b11804e369a5f2e4d37ccea1a5686`),
  `sys/dev/mmc/mmc.c`
  (`b4a93cfcc403f2ded40f951ba175bfabe88d5a97a863cc6fc4a23a9ac5965468`),
  `sys/dev/mmc/mmcreg.h`
  (`1e782e73c04e8cd570a433b2cadc585237e5f8593c3b5a3c8fef92e57a2c7353`),
  `sys/dev/mmc/mmcsd.c`
  (`ae9a8d2796dda8e075cf06e66f8ee728abd04428585cb1431dcf16ccf600aae6`)
  and `sys/arm/broadcom/bcm2835/bcm2835_sdhci.c`
  (`28c9af6fa2f549dbfc5bd239b0edd592da2df83833e021f76ff599826d8de56f`),
  whose compatible table drives `brcm,bcm2711-emmc2`
  (`bcm2835_sdhci.c:137-144`). The board's device tree is Linux 6.18's,
  the version `deps.lock` pins as `linux-dts`, read for hardware facts
  alone: `arch/arm/boot/dts/broadcom/bcm2711.dtsi`
  (`b33a898bd3d841552699a90ca85153c32778dfd76e46ead50ee191c9e3f67520`)
  and `bcm2711-rpi-4-b.dts`
  (`6bc587c46e263bf096ee5f402669bd985d95a6048f77991ffd96bf7a7e6c6d86`),
  fetched from git.kernel.org at tag `v6.18`. QEMU 11.1.3's model is the
  test oracle, never a reference for behaviour: `hw/sd/sdhci.c`
  (`c7d5ade66c15e6ba732ff86892b20f31d59a3577b13c9236704bd8814a1b84c4`),
  `hw/sd/sd.c`
  (`5dbc570c20b8b2b935de0fc5a15d65e740b08d375fc9e42a1dcabb53d0b50fcc`),
  `hw/sd/sdhci-internal.h`
  (`baaf34e8ea459ab0837a36c6793e542b98231cd426676b3dee0769ea9c8750fd`),
  `hw/arm/bcm2838_peripherals.c`
  (`4383259a2266d44ede842b4203d635a95c36f8b2305a5f5261e31c3617a8088f`)
  and `hw/arm/bcm2838.c`
  (`a81db2b2fda5403e7a71daeb4760c3f2f003237cfadba3540d5e7ad375c58299`),
  fetched from github.com/qemu/qemu at tag `v11.1.3`.
* For the allocation unit, discards and the cache: FreeBSD's `mmc.c`, `mmcreg.h` and `mmcsd.c` at `release/15.1.0` above, whose hashes the files read again for them matched; Linux v6.18's `Documentation/driver-api/mmc/mmc-dev-attrs.rst`, documentation only, from git.kernel.org (SHA-256 `f47dd61f02c6a9fc55288c8dd1506c13cf8edccd62e28cf7f07e5d85374e7576`); the OASIS VIRTIO 1.2 specification, committee specification draft 01, `virtio-v1.2-csd01.html` (SHA-256 `e18d68ee81b03bb9d8fb493356704fa77e3a9eac1c10f79111940cbd482f7bc1`), sections 5.2.3 to 5.2.6; and Arnd Bergmann, "Optimizing Linux with cheap flash drives", LWN, 2011-02-18, https://lwn.net/Articles/428584/ (SHA-256 of the page read `ad4f19b8af5609f3a2462b668ed8a06f038907bb63e84bc37d988ac603df9923`).
* FreeBSD's `msdosfs` at `release/14.3.0` (BSD-2-Clause), for the FAT
  server's last-reference release, its lookup that skips an unlinked open
  file, its count of the clusters a new entry needs, its refusal of a
  hole the free clusters cannot fill, its write in place and its cut
  back after a failed write:
  `sys/fs/msdosfs/msdosfs_denode.c`
  (`d69599d1848242fbfd9f03d78411df86de80ab8d8ea5cfe36f84a0e3d59c456b`),
  `sys/fs/msdosfs/msdosfs_lookup.c`
  (`96eb87c33da8e98de72c3bc16fd4e9784f42e3f30b062372f0b211fd2cbe66e6`)
  and `sys/fs/msdosfs/msdosfs_vnops.c`
  (`e045945f744179eec46e909f6403ac24ee41b1545cf5482adede6c72f50dd71f`),
  with `sys/kern/vfs_vnops.c`
  (`4fdfc177e63d3154ee3ac1ce36a9401a11e3a208e13b8d806c8f873b49074b5b`)
  for the `IO_UNIT` a `write(2)` passes, fetched from
  github.com/freebsd/freebsd-src.
* fsimg, https://github.com/stass/fsimg (BSD-2-Clause), at commit
  `807cd027ad99b06cc1f53cecc2890f90d4158470`, which `deps.lock` pins; its
  manual, `docs/fsimg.1`, defines the options the packer passes (`c`, `W`,
  `-F`, `-R`, `-e`, `-o cluster=`, `-o compression=`, `-o uuid=`, `-C`)
  and the mtree keywords of the manifest.
* Microsoft, "FAT32 File System Specification, FAT: General Overview of
  On-Disk Format", version 1.03, 6 December 2000: FAT type determination,
  long directory entries, name limits and character sets, name matching,
  and the 65,536-entry bound on a directory.
* Unicode Standard Annex #44, "Unicode Character Database", Unicode
  18.0.0, revision 38: field 12 of `UnicodeData.txt`,
  `Simple_Uppercase_Mapping`, https://www.unicode.org/reports/tr44/
  (read 2026-10-31).
* "cp437_DOSLatinUS to Unicode table", table version 2.00, which maps each
  of the 256 bytes to one character,
  https://www.unicode.org/Public/MAPPINGS/VENDORS/MICSFT/PC/CP437.TXT
  (read 2026-10-31).
* The joining survey's sources ([Alternatives considered](#alternatives-considered)),
  fetched 2026-11-27 over HTTPS and read as data, BSD-licensed code and
  documentation only; no GPL source was read. FreeBSD at tag
  `release/14.3.0` of github.com/freebsd/freebsd-src: [S 1]
  `sys/kern/subr_disk.c` (SHA-256 `65a9aea571db6695a4255a630e0d45a25b50362c49d38eb15e45c997db849835`),
  [S 2] `sys/kern/vfs_cluster.c` (`98ebd40175688779c95b3210718ddb5fe96a9f8b6e1dac72e6e4d306d80ccbb6`),
  [S 3] `sys/cam/cam_iosched.c` (`0cdaa2e607a4567a1fcc89b8087233429d7a1b03b5e0a64c883044d4dd1431f7`),
  [S 4] `sys/dev/mmc/mmcsd.c` (`896acbb6e1e7689a006e1232f2c2ec6371b64af3931dba5c57916c5aa1c5557d`, the
  facts record's), [S 5] `sys/dev/virtio/block/virtio_blk.c`
  (`ffb1f9d744a7cde24d0cec360b4fd8e26b66ace0a9b12b0a68a94cd92c5330d3`) and [S 6]
  `sys/ufs/ffs/ffs_alloc.c` (`6a6dbfc4bb6711b4f3d6948a6006de4c26df9eab7d19477b87cbe0b09bd64106`).
  NetBSD at branch `netbsd-10` of github.com/NetBSD/src: [S 7]
  `sys/kern/bufq_disksort.c` (`c93979f943631ca9b2dd266c6b79138136f2d7bacdde8fc1b3315f4156db1ca3`) and
  [S 8] `sys/kern/bufq_priocscan.c` (`fb0c5b6cc3b027b6c8c49a88b316b403b0296ab7c71a99add01a91cdc4329f28`).
  OpenBSD at branch `master` of github.com/openbsd/src on that day: [S 9]
  `sys/kern/kern_bufq.c` (`268ef1f4d3130aa20cfef94ace1c71443fe616bcaa9e5dd6879b2f3216df78f8`).
  Linux's documentation, not its source: [S 10] docs.kernel.org/block/blk-mq.html,
  "Software staging queues" (`31194ae92d5d881c9255889a040f17f32c89c25387b8a2564989b802fb589211`);
  [S 11] docs.kernel.org/block/deadline-iosched.html, `fifo_batch` and
  `front_merges` (`87ca938a83e61ba606a75e42c223ba2a16e3181af5e11ddd6c9297ae99c3014c`);
  [S 14] docs.kernel.org/admin-guide/abi-stable.html,
  `queue/nomerges`, `queue/max_sectors_kb` and `queue/max_hw_sectors_kb`
  (`96e114a30dfa3c699aaebba851ae28de1698772060c3d92f2c1502da0ca06409`).
  [S 12] QNX Neutrino 7.1's `io-blk.so` page, `maxio`
  (qnx.com/developers/docs/7.1/com.qnx.doc.neutrino.utilities/topic/i/io-blk.so.html,
  `139b026d613ee618a2ff2ec67f5f47b07dfc5d7cfcca1ef75724594a8893de74`).
  [S 13] Apple's IOBlockStorageDriver reference, the class overview and its
  `breakUpRequest` and `_maxWriteByteTransfer` entries
  (developer.apple.com/documentation/kernel/ioblockstoragedriver, served as JSON,
  `28212fe603816947622a71838aba847cde856544f219fecef2e6cb0ccf517843`,
  `755ccf8ba11a0126afb1f3f5eda723ae4840447cdec87a8ffa7d78fe81139de1`,
  `54fb7bd702f80645cd2bf142d5799c1eb0298661e731a658c6031d72f3494299`); what
  `breakUpRequest` does beyond its name is not documented there. The files
  and their hashes are listed in `ORIGIN.md` beside them, outside the tree.
