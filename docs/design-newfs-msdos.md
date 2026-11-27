# newfs_msdos: making FAT volumes

A user with a USB stick or an SD card needs to give it a fresh file
system that erXos, FreeBSD, macOS and Windows all read. This design
gives erXos `newfs_msdos`, an Erlang command that writes an empty FAT16
or FAT32 volume onto a drive's raw sectors or into an image file, with
FreeBSD's command line.

The key idea is that **a format is a layout, and the layout decides
every byte**. One pure function, `erx_fat_format:layout/2`, turns the
options and the size of the medium into a layout, using FreeBSD's sizing
arithmetic. A second pure function, `erx_fat_format:sector/2`, gives the
bytes of any sector the format writes. Writing, the dry run, the
comparison with FreeBSD and the test images all use these two functions
and nothing else.

Decisions every reader needs:

* **FreeBSD's bytes or a refusal.** Every command line `newfs_msdos`
  accepts writes the same sectors as FreeBSD 15.1's `newfs_msdos` writes
  for that line on a regular file of the same size. The one exception is
  a label date outside FAT's range ([Where erXos
  differs](#where-erxos-differs)). Every other command line is refused
  before anything is written, and the message names the option. The
  options kept are the ones somebody needs on erXos ([Options](#options)).
* **FAT16 and FAT32 only.** erXos's FAT server serves no FAT12 volume
  ([design-storage.md](design-storage.md#removable-media-fat)), so the
  formatter makes none. `-F 12` is refused. So is a size at which
  FreeBSD's defaults would choose FAT12, and the message gives the
  options that make the volume FAT16, or the smallest size FAT16 needs.
* **One reserved-region layout.** On FAT32 the FSInfo sector is always 1
  and the backup boot sector always 2, as FreeBSD writes them by
  default. So the sector after FSInfo is always a signed boot sector,
  which FreeBSD's `fsck_msdosfs` requires. `-i` and `-k` are refused.
* **The boot sector is written last**, after every other sector has been
  written and flushed. A format cut short therefore leaves the old boot
  sector in place, and the medium never looks like a finished new volume.
* **One declaration of each on-disk structure.** The boot sector, the
  FAT32 extension and the FSInfo sector are declared once, in
  `abi/formats/fat.txt`. `erx_abi_packed` reads and writes them for the
  FAT server, the drives' probe, `fsck_fat` and the formatter alike.
* **Partition tables are `gpart`'s job, not this command's.** A blank
  stick is formatted whole through `/media/raw/diskN/data`. That gives a
  stick with no partition table, which erXos and FreeBSD read.
  `gpart` is not designed here ([A blank stick](#a-blank-stick-and-partition-tables)).
* **Two formatters make the test images.** Every test that takes a FAT
  image runs over the image fsimg writes and over the image this
  formatter writes and the FAT server fills, so each checks the other.
  fsimg stays an oracle too ([Test images](#test-images-two-formatters)).

## Context

### The problem

erXos reads and writes FAT volumes but cannot make one. The drives
design and `fsck_fat` mention "a ported `newfs_msdos`" as one of the
programs that use a drive's raw sectors, and nothing more. The FAT
server's test images all come from one writer, fsimg, so a defect in
fsimg's output and a matching blind spot in erXos's reader can hide each
other. One such defect is known. fsimg puts FAT32's FSInfo at sector 1
and the backup boot sector at 6 (fsimg `specs/design-fat-writer.md`,
"Geometry and allocation", at commit `b6c1ea25`), and leaves sector 2
zero. FreeBSD's `fsck_msdosfs` reads FSInfo as two sectors and requires
the last four bytes of both to be `00 00 55 AA` (`boot.c:206-215`), so
it reports fsimg's FAT32 images as `Invalid signature in fsinfo block`.
A formatter of erXos's own must get every such structure right.

### What is matched

FreeBSD 15.1's `newfs_msdos` is the behavioural reference: its command
line (`newfs_msdos.c`, `newfs_msdos.8`) and its layout arithmetic and
write loop (`mkfs_msdos.c`). Microsoft's FAT specification, version
1.03, is the reference for each structure. On a regular file, which is
what erXos's raw files are to a program, FreeBSD does the following.

* **Geometry.** 512-byte sectors, 63 sectors per track, 255 heads, and a
  size of the file's length divided by 512 (`mkfs_msdos.c:902-917`). The
  size is not rounded to whole tracks, whatever the manual says. The
  hidden-sector count is 0, so the media byte defaults to `0xF0`
  (`:608-609`).
* **Cluster size by volume size**, unless `-b` or `-c` gives one
  (`:336-347`): one sector up to 6,000 sectors, then 8 up to 2^17
  sectors (64 MiB), 16 up to 2^19 (256 MiB), 32 up to 2^21 (1 GiB), and
  64 sectors (32 KiB) above that.
* **FAT type by volume size**, unless `-F` gives one (`:457-480`). FAT12
  is chosen when the volume is smaller than the reserved sectors, two
  FATs for 4,085 clusters, a 512-entry root and 4,085 clusters. FAT16 is
  chosen when it is smaller than the same sum for 65,525 clusters. FAT32
  is chosen otherwise. With the default cluster sizes this gives FAT12
  below about 2 MiB, and from 3 MiB to about 16 MiB; FAT16 from there to
  just under 2 GiB, with 32 KiB clusters above 1 GiB; and FAT32 with
  32 KiB clusters above that.
* **The reserved region** (`:481-504`, `:522-581`). FAT16 reserves one
  sector. FAT32 puts FSInfo at sector 1 and the backup boot sector at 2,
  and reserves 32 sectors (`16384 / 512`). Unless `-r` gives the count,
  sectors are added to the reserved region until the data area starts on
  a multiple of the cluster size, which takes at most two passes. The
  FAT16 root has 512 entries; the FAT32 root is cluster 2.
* **The FAT's size** (`:553-569`). The data area's clusters are
  estimated after one sector per FAT. Each FAT then gets
  `ceil((2 + min(estimate, max clusters)) * entry bits / 4096)` sectors,
  and the true count of clusters is what is left, at most what the FAT
  can number (`:585-589`). Fewer than the type's minimum (4,085 for
  FAT16, 65,525 for FAT32) is refused. More than its maximum (65,524 or
  0x0FFFFFF4) shrinks the volume to that many clusters, with a warning
  (`:593-603`).
* **What is written** (`:651-791`) is every sector from 0 to the end of
  the root: the FAT16 root region, or FAT32's first cluster. Sector 0,
  and on FAT32 the backup at sector 2, hold the boot sector: the jump
  `EB xx 90`, the OEM name `BSD4.4  `, the parameter block, drive number
  0, the extended signature `0x29`, the volume ID, the label (`NO NAME`
  by default), `FAT16   ` or `FAT32   `, 84 bytes of x86 code that prints
  "Non-system disk", and `55 AA` at byte 510. Sectors 1 and 3 hold
  FSInfo with its three signatures and both hints `0xFFFFFFFF`, meaning
  unknown. Each FAT's first sector holds entry 0 (the media byte with
  every other bit set), entry 1 as an end-of-chain mark whose clean bits
  are set, and on FAT32 entry 2, the root's, as end of chain. With `-L`,
  the first root sector holds the label as a directory entry with
  attributes `0x28` and only its modification time and date set. Every
  other sector written is zero. The rest of the medium is left untouched.
* **The volume ID** is `-I`, or it is computed from the time
  (`:711-720`): `((month << 8 | day) + (second << 8 | microsecond / 10))
  << 16 | (year + (hour << 8 | minute))`, taken modulo 2^32 like
  FreeBSD's unsigned arithmetic. With `-T` the time is the given second,
  in UTC, with zero microseconds, so the ID is reproducible.
* **Output.** One line, `PATH: N sectors in K FATnn clusters (B
  bytes/cluster)`, then the parameter block's values (`:604-607`,
  `:1015-1041`), on standard output. Warnings and errors go to standard
  error, and the exit status is 0 or 1.

The specification says the backup boot sector should be at sector 6 and
that the three sectors of Microsoft's FAT32 boot record each end in
`55 AA` (FatGen 1.03, "FAT32 FSInfo Sector Structure and Backup Boot
Sector"). FreeBSD's default puts the backup right after FSInfo, which
the field's definition allows (`BPB_BkBootSec`: "If non-zero, indicates
the sector number ... of a copy of the boot record"). This layout leaves
every sector that a reader checks signed: the boot sector, FSInfo, the
sector after FSInfo (the backup boot sector) and the backup FSInfo.
FreeBSD's `-k 6`, by contrast, leaves sector 2 zero, so its own
`fsck_msdosfs` then reports that volume. That is why erXos keeps
FreeBSD's default layout and refuses `-k`.

### What erXos has today

* The FAT server, `erx_fat` and its modules, mounts FAT16 and FAT32 with
  512-byte sectors. `erx_fat:admission/2` states every rule a volume must
  pass, and the type follows from the count of clusters
  (`erx_fat_read:boot_sector/1`).
* The boot sector is destructured by hand in two places,
  `erx_fat_read:boot_sector/1` and `erx_fat`'s `admit/3`. The FSInfo
  sector is read and rewritten by hand in `erx_fat_alloc` (`fsinfo/1`,
  `fsinfo_writes/3`), and its signatures are written by hand again in
  `erx_fat_check`'s repair. The directory entry has one codec,
  `erx_fat_entry`.
* The media domain serves each drive's raw sectors at
  `/media/raw/diskN/data` and `sN.data` to sessions that hold a
  `media_raw` grant ([design-drives.md](design-drives.md#raw-sectors)).
  A writing open takes the covered volumes out of service, and the last
  close hands them back. For `data`, that means the medium's table is
  read again.
* Test images come from fsimg alone (`test/fixtures/fat_volumes.rb`).

## Requirements

* **NM-R1. FreeBSD's bytes.** For every command line it accepts,
  `newfs_msdos` writes, over sectors 0 to the end of the root, the bytes
  FreeBSD 15.1's `newfs_msdos` writes with the same options and `-T` on a
  regular file of the same size. Its standard output is the same too.
  The one exception is in [Where erXos differs](#where-erxos-differs).
* **NM-R2. Refused by name, before any write.** An option, value or
  operand that is not kept is refused with a message naming it, and the
  file is not opened for writing.
* **NM-R3. erXos mounts what it writes.** Every volume it writes is one
  that `erx_fat:admission/2` admits, as FAT16 or FAT32 as the output
  says, and the empty volume then mounts writable.
* **NM-R4. A cut format is not the new volume.** Until its last write,
  sector 0 holds what it held before the command started.
* **NM-R5. Every structure right by the specification.** Each boot
  sector and FSInfo sector carries its signatures. The sector after
  FSInfo ends in `00 00 55 AA`. The first entries of each FAT match the
  media byte, and the media byte is one the specification allows.
* **NM-R6. One source for each fact.** Every structure layout and every
  constant the formatter writes comes from the declaration or module that
  the FAT server reads it through.

## The construction

### A format is a layout, and the layout decides every byte

`erx_fat_format` is a pure module in the `erx_fat` application:

```erlang
-spec layout(options(), Sectors :: pos_integer()) -> {ok, layout()} | {error, refusal()}.
-spec sector(layout(), N :: non_neg_integer()) -> <<_:4096>>.   %% N < extent(Layout)
-spec extent(layout()) -> pos_integer().                          %% sectors written
-spec report(layout()) -> {iodata(), [warning()]}.                %% FreeBSD's two lines
```

`options()` is a map of the options kept, already parsed, together with
the format time: the `-T` second, or the clock's second and microsecond.
`Sectors` is the size of the file in 512-byte sectors. `layout/2` is
FreeBSD's arithmetic, step by step, in exact integers
([The layout](#the-layout)). `layout()` holds three things: the boot
sector exactly as `erx_abi_packed`'s map of `abi/formats/fat.txt`'s
layout represents it, the boot sector `erx_fat:admission/2` decodes; the
regions (reserved, FATs, root) that the map implies; and the label
entry. `sector/2` is FreeBSD's write loop turned into a function of the
sector number. It is a case over a closed set of regions: a boot sector,
an FSInfo sector, the first sector of a FAT, the first root sector, or
zero.

Everything else is built on these two functions:

* `newfs_msdos` writes `sector(L, N)` for N from 1 to `extent(L) - 1` in
  runs of 128 sectors, flushes, then writes sector 0 and flushes again
  ([Writing](#writing)).
* `-N` prints `report(L)` and writes nothing.
* The FreeBSD comparison hashes `sector(L, N)` over the extent and
  compares the hash with FreeBSD's.
* The test images are `sector/2` over the extent, with zeros after it,
  in a RAM medium that the FAT server's volume process then fills.
* The property test mounts `sector/2` through `erx_fat:admission/2`
  directly, using it as the read function.

The module holds no file, clock or process. The command finds the size
and the time, and it does the writing.

### How each requirement follows

* **NM-R1.** `layout/2` is FreeBSD's arithmetic, and `sector/2` is
  FreeBSD's loop body, for the options kept. An option that would take
  FreeBSD down a different branch of its code is refused, not
  imitated: `-f` (the floppy table), `-h` and `-u` (which, given
  together with `-S`, `-s` and `-o`, skip the size table and search for a
  cluster size instead, `:331-348`, `:536-547`), `-e` (which forces
  FAT16, `:469`), `-a` (a FAT smaller than its clusters), `-i` and `-k`.
  The arithmetic left has no branch that a kept option cannot reach, and
  the goldens cover each one ([Host tests](#host-tests)).
* **NM-R2.** The command line is parsed with FreeBSD's full option
  string, so a refused letter is recognized and named, not reported as
  unknown. Every refusal is answered before the file is opened.
* **NM-R3.** FreeBSD's own checks bound the count of clusters by the
  type's minimum and maximum, and the count decides the type
  (`erx_fat_read:boot_sector/1`). The command refuses `-s` larger than
  the file. The remaining admission rules (a cluster size that is a power
  of two up to 128, at least one reserved sector, at least one FAT, a
  data area inside the volume, a FAT big enough for its clusters) follow
  from the arithmetic. The property test shows they hold for every
  layout. The volume is not checked again at run time: checking our own
  output twice adds nothing.
* **NM-R4.** Sector 0 is the last write and follows a flush.
* **NM-R5.** Signatures come from `sector/2`'s two signed kinds. With
  FSInfo fixed at 1 and the backup at 2, the sector after FSInfo is the
  backup boot sector, so no option can leave it unsigned. `-m` below
  `0xF0` is refused as FreeBSD refuses it, and so are `0xF1` to `0xF7`,
  which the specification does not allow.
* **NM-R6.** See [One declaration of each structure](#one-declaration-of-each-structure).

## The layout

`layout(Options, Sectors)` takes these steps. The `mkfs_msdos.c` line
numbers are where FreeBSD takes the same step.

1. **Size.** S is `-s` if given, and otherwise `Sectors`. `-s` larger
   than `Sectors` is refused: `-s N: larger than PATH (M sectors)`.
   FreeBSD writes such a volume anyway, and it claims sectors the medium
   does not have. S above 4,294,967,295, which only a medium over 2 TiB
   reaches without `-s`, is refused and the message suggests
   `-s 4294967295`. FreeBSD's 32-bit field would wrap.
2. **Cluster size C**, in sectors. It is `-b / 512`, or `-c`, whichever
   is given later, since each clears the other (`newfs_msdos.c:122-129`).
   Otherwise it comes from the size table (`:336-347`). `-b` must be a
   power of two from 512 to 65,536. `-c` must be a power of two from 1
   to 128 (`:380-404`).
3. **FAT type T** (`:457-480`). It is `-F 16` or `-F 32`, or else the
   choice by size, with reserved count `-r` if given (1 otherwise), N
   FATs (`-n`, default 2), and a 512-entry root. When the choice by size
   is FAT12, the format is refused; see the next section.
4. **The reserved region.** On FAT32, FSInfo is sector 1 and the backup
   boot sector is sector 2. `-r` below 3 is refused with FreeBSD's
   `too few reserved sectors (need 3 have R)` (`:527-530`). Without
   `-r`, the region starts at 32 sectors on FAT32 and 1 on FAT16, and
   the alignment loop (`:522-581`) adds sectors, at most twice, until the
   data area starts on a multiple of C. With `-r` the count is used as
   given and nothing is aligned. `-A` with `-r` is refused, as FreeBSD
   refuses it (`newfs_msdos.c:178`).
5. **FAT size F** (`:553-569`). If the reserved region, the root and one
   sector per FAT already pass S, the format is refused with FreeBSD's
   `meta data exceeds file system size`. The count of clusters is
   estimated, and F is the number of sectors that numbers it.
6. **Clusters K** (`:585-603`). K is the data area divided by C, capped
   by what F numbers. Below the type's minimum, it is refused with
   FreeBSD's `K clusters too few clusters for FATnn, need M`. Above its
   maximum, K is capped and S is cut to the end of the last cluster;
   FreeBSD's warning is printed. Erlang integers do not wrap, so a data
   area that FreeBSD's unsigned subtraction would wrap is refused as
   metadata that exceeds the volume.
7. **The parameter block.** Total sectors go in the 16-bit field when
   they fit, and in the 32-bit field otherwise. F goes in FAT16's field
   or FAT32's. The media byte is `-m`, or `0xF0`. Geometry is 63 and
   255, with 0 hidden sectors. FAT32 has flags 0, version 0, root
   cluster 2, FSInfo 1 and backup 2. The volume ID is `-I`, or the
   formula above. The label is `-L` changed as FreeBSD changes it: ASCII
   letters in upper case, padded with spaces, and a first byte `0xE5`
   written as `0x05` (`:1079-1088`). Without `-L` it is `NO NAME`. The
   OEM name is `-O`, or `BSD4.4  `.

### Where FreeBSD would choose FAT12

Where FreeBSD would choose FAT12 (a volume under about 2 MiB at the
default cluster size, or from 3 MiB to about 16 MiB, where the default
cluster is 4 KiB), `newfs_msdos` refuses. The message points to the
format that works:

```text
newfs_msdos: FAT12 is not supported; -F 16 -c 2 makes this volume FAT16
newfs_msdos: FAT12 is not supported, and 3000 sectors are too few for FAT16: it needs 4150 with these options
```

The first form names the largest cluster size at which `layout/2` with
`-F 16` succeeds. The second form, used when even `-c 1` is too small,
names the smallest size at which `layout/2` with `-F 16 -c 1` and the
user's other options succeeds. It is found by searching sizes with the
same pure function, so the number is exact: 4,150 sectors (2,075 KiB)
with the defaults. With `-F 16`, a volume with too few clusters gets
FreeBSD's own message.

Choosing FAT16 silently would be the other way to handle these sizes. It
loses. The command would write something FreeBSD does not write for the
same command line, so the bytes would no longer prove that it behaves
as FreeBSD's does. And a user who typed FreeBSD's command would get a
volume of another type without being told. The refusal costs one retyped
command, for sizes almost no stick has.

### Where erXos differs

Bytes differ in one case only. A label's time before 1980-01-01 or
after 2107 is written clamped to FAT's range, because the label entry is
encoded with `erx_fat_entry`, which clamps every time it writes. FreeBSD
computes `year - 80` without a bound and writes a wrapped date
(`:760-763`). This applies only with `-L`, and only for such a `-T`, or
a clock that reads such a time. `-T 0`, the usual reproducible choice,
is one.

The other differences are refusals or quieter output:

* `-s` larger than the file is refused, and so is a size or arithmetic
  that FreeBSD's 32-bit fields would wrap (steps 1, 5 and 6 above).
* `-m 0xF1` to `0xF7` are refused, by the specification.
* There is no `warning, PATH is not a character device`. Every raw file
  would draw it, since erXos's drives are files.
* There is no "is mounted" refusal (`check_mounted`, `:808-840`). The
  writing open itself takes the volumes it covers out of service: their
  mounts are finished and flushed first
  ([design-drives.md](design-drives.md#raw-sectors)). Open files on
  them then answer `eio`, as after `eject`.

## The surface

### Options

Each option is kept only where somebody needs it on erXos and it does
what FreeBSD's does:

| Option | erXos | Why |
| --- | --- | --- |
| `-F 16`, `-F 32` | kept | choosing the type |
| `-F 12` | refused: `FAT12 is not supported` | the FAT server serves no FAT12 |
| `-c`, `-b` | kept; the later one wins, as in FreeBSD | choosing the cluster size: 32 KiB for cameras, small clusters for many small files |
| `-L`, `-I`, `-O` | kept, with FreeBSD's rules for a label (1 to 11 bytes, the first above space, none of `"*+,./:;<=>?[\]\|`) and FreeBSD's number forms (decimal, `0x` hex, leading-`0` octal) | naming the volume; a reproducible ID |
| `-T` | kept: a path, whose modification time is used, or else a number of seconds, as in FreeBSD | reproducible images, the oracle's byte comparison |
| `-s` | kept, at most the file's sectors | a volume shorter than its medium |
| `-n` | kept, 1 to 16 | a single FAT, as some embedded readers want |
| `-r` | kept; FAT32 needs at least 3 | a reserved region of a given size; no alignment |
| `-m` | kept: `0xF0`, `0xF8` to `0xFF` | the media byte some old readers check |
| `-A` | kept: alignment is the default anyway; with `-r`, refused as in FreeBSD | scripts written for FreeBSD |
| `-N` | kept: prints the layout, writes nothing, opens nothing | seeing a layout before writing it |
| `-C size` | kept: creates or truncates the file to `size` (suffixes `s`, `k`, `m`, `g`, as FreeBSD's) | images in `/tmp`; the host build's images |
| `-S 512` | kept, changes nothing | scripts that give it |
| `-S` other sizes | refused: `erXos drives have 512-byte sectors` | the drives and the FAT server use 512 alone |
| `-a` | refused | a FAT smaller than its clusters makes a volume the FAT server refuses |
| `-e` | refused | it changes FreeBSD's choice of type; nothing needs a root of another size |
| `-i`, `-k` | refused: `the FSInfo and backup sectors are fixed at 1 and 2` | NM-R5 by construction |
| `-f` | refused | every standard floppy format is FAT12 |
| `-B` | refused | x86 boot code; nothing boots a PC from a stick erXos formats |
| `-h`, `-u`, `-o` | refused | disk geometry and hidden sectors: no reader on erXos's media needs them, and `-h -u -S -s -o` together would take FreeBSD's other sizing path |
| `-@` | refused: `format the volume's file, /media/raw/diskN/sN.data` | `sN.data` already starts at the volume |
| `disktype` operand | refused: `erXos has no disktab` | |

`-C` with `-N` is refused, as in FreeBSD (`:270-274`). Every refusal,
FreeBSD's checks included, is a status 1 with the message on standard
error and nothing written.

### The file

`newfs_msdos [options] file`. The file is a drive's raw file, or any
file: an image in `/tmp`, or one that `-C` creates. A raw file is opened
for writing. For `/media/raw/diskN/data`, that takes every volume of the
medium out of service. For `sN.data`, it takes volume N alone. When the
last writer closes, the media domain reads the medium again, or mounts
the volume again, and the new volume appears
([design-drives.md](design-drives.md#raw-sectors)). The size is the
file's length from `stat`, divided by 512, as the drives design tells a
port to read it.

FreeBSD prepends `/dev/` to a name with no `/` when `-C` is not given
(`newfs_msdos.c:182`). On erXos, `/dev` holds no disk, so such a name is
refused with `newfs_msdos: NAME: name a file; a drive's sectors are
/media/raw/diskN/data or sN.data`. A FreeBSD user then learns where a
drive is. A directory is refused the same way. A file that cannot be
opened gives `newfs_msdos: PATH: CAUSE`, and so does a writing open that
the drive refuses, for example on a medium that cannot flush.

### Output and exit status

Standard output carries FreeBSD's two lines, character for character.
Standard error carries FreeBSD's warnings (`warning: FAT type limits
file system to N sectors`, `warning: Alignment failed.`) and every
error, as `newfs_msdos: MESSAGE`. The status is 0 when the volume was
written, or for `-N` when it would be, and 1 otherwise.

## Writing

The command:

1. computes the layout (any refusal ends here, before the open);
2. opens the file for writing, or with `-C` creates and truncates it to
   its size;
3. writes sectors 1 to `extent - 1` in order, in runs of 128 sectors
   (64 KiB, the file protocol's largest request), each built from
   `sector/2`;
4. calls `fsync`;
5. writes sector 0;
6. calls `fsync` and closes.

Memory stays constant: one run is held at a time. The largest format,
FAT32 on a 2 TiB medium with 32 KiB clusters, writes two FATs of 256 MiB
each, as FreeBSD does. Every FAT sector is written, so nothing of an
old FAT survives.

Sector 0 comes last so that a cut leaves the old boot sector over a
partly rewritten medium (NM-R4). The medium is read again at the next
walk. The old boot sector is then refused, or admitted with directories
that now reach free clusters, which the ownership check finds, so the
volume mounts read-only. It mounts writable only if the old volume is
consistent over the new FATs, which means it was empty and the new
format would make the same volume. In no case does the medium mount as
the new volume while part of it is still the old one. FreeBSD writes in
sector order. The bytes are the same either way.

## A blank stick and partition tables

FreeBSD makes a partition table with `gpart`, not with `newfs_msdos`.
On FreeBSD, a stick is either formatted whole (`newfs_msdos /dev/da0`),
or given a table first (`gpart create -s mbr da0`,
`gpart add -t fat32 da0`) and then has its partition formatted. erXos
offers the first way: `newfs_msdos /media/raw/disk0/data`. When the
last writer closes, the media domain reads the medium again. Sector 0
now holds a FAT boot sector, whose partition entries are zero and whose
parameter block is plausible, so the medium is read as having no table,
and the volume is `s1`, the whole medium
([design-drives.md](design-drives.md#the-table)). FreeBSD mounts such a
stick as `da0`; whether macOS and Windows mount a stick with no table
is unverified, and the QEMU case's stick, read on the macOS host,
records macOS's answer. Formatting a stick that has a table
through its `sN.data` keeps the table. Sectors of an old table outside
sector 0, such as a GPT's backup at the medium's end, are left as they
are, as FreeBSD's `newfs_msdos` leaves them.

`gpart` is not part of this design: a useful subset (`create -s mbr`,
`add -t fat32`, `show`, `destroy`) brings a command surface and a table
writer of its own. Whether to add it is an
[open decision](#open-decisions).

## One declaration of each structure

`abi/formats/fat.txt` declares, as `packed_le` layouts
([design-abi.md](design-abi.md#packed-layouts)), the specification's
structures with the specification's names: the parameter block common to
all types (bytes 0 to 35), the FAT16 boot sector and the FAT32 boot
sector (512 bytes each, the common block embedded, then each type's
extension, the boot code area and the signature), and the FSInfo sector.
As `limit` rows it declares the specification's constants: the boot
signature `0xAA55`, the extended signature `0x29`, FSInfo's three
signatures, and the cluster counts that decide the type (4,085 and
65,525) together with FAT32's largest. `erx_abi_packed`, which F2FS and
Wi-Fi already use, reads and writes each layout.

The FAT server's hand-written copies move onto it:
`erx_fat_read:boot_sector/1` and `erx_fat`'s `admit/3` decode the boot
sector through it; `erx_fat_alloc:fsinfo/1` and its FSInfo writes, and
`erx_fat_check`'s signature repair, read and write FSInfo through it.
Their behaviour does not change, and their existing tests pin it. The
formatter encodes through the same layouts. The other values come from
the modules that own them: the end-of-chain marks and the entry
placement from `erx_fat_alloc` (which gains `first_entries(Type,
Media)`, the bytes of a new FAT's reserved entries and, on FAT32, the
root's), and the label entry from `erx_fat_entry` (which gains
`label(Name, Time)`, an entry with attributes `0x28` and only its
modification time and date set, as FreeBSD writes it). The directory
entry stays in `erx_fat_entry`, its one codec.

The 84 bytes of boot code are FreeBSD's (`mkfs_msdos.c:185-215`,
BSD-2-Clause, Robert Nordier). They live in `erx_fat_format` as one
binary, with FreeBSD's notice beside them. They are kept because a PC
that boots the stick then says "Non-system disk" rather than running
zeros, and because NM-R1 compares every byte.

## Test images: two formatters

The FAT server's test images are written by both fsimg and erXos. Each
is a check on the other:

* `test/fixtures/fat_volumes.rb` keeps writing fsimg's `fat16.img` and
  `fat32.img` from its tree.
* An Erlang fixture, run on the host before the suites that take FAT
  images, writes erXos's two images beside them. It formats them with
  `erx_fat_format`, using the same sizes, cluster sizes and labels as
  fsimg's images: `-F 16 -c 2 -L STICK16` on 8 MiB and `-F 32 -c 1 -L
  STICK32` on 40 MiB, both with `-T 315532800`. The FAT server's volume
  process, over the RAM medium `erx_media_volume_write_tests` already
  provides, then writes the same tree with the same times.
* Every suite that reads `ERX_FAT_IMAGES` runs over all four images.
  fsimg's verify and extract of erXos's images must give the tree, and
  so must `erx_fat`'s listing of fsimg's images. `fsck_fat` finds
  nothing on any of them.
* At the milestone gate, FreeBSD's `fsck_msdosfs -n` runs on all four.
  It reports fsimg's FAT32 images because of the sector after FSInfo
  ([The problem](#the-problem)) until fsimg writes it signed. That is a
  finding about fsimg, recorded in `TODO.md` for fsimg's maintainer, not
  something worked around here.

The boot medium's FAT volumes (the record partition and each slot's boot
partition) stay fsimg's. Their files must lie at fixed sectors, which is
fsimg's `place` option, and a formatter places no files. fsimg stays an
oracle of the FAT server and of this formatter, as
[design.md](design.md)'s dependency table lists it.

## Concurrency

The command is one process. The drive process handles a drive's
requests one at a time, so the writing open waits for the volumes'
finishes, and no mount starts until the last writer closes and every
write it sent has been answered and flushed
([design-drives.md](design-drives.md#raw-sectors)). Two programs may
write the same raw file at once, as two UNIX processes may write one
disk; what they do to each other is their own business. Interrupting
the command, pulling the stick, `eject` and the ordered end each cut
the format (NM-R4).

## Failure handling

| Failure | Detected by | What is left | Recovery | Reported |
| --- | --- | --- | --- | --- |
| a refusal | `layout/2` or the command line | the file as it was, not opened for writing | none needed | `newfs_msdos: MESSAGE`; 1 |
| the open fails or the drive refuses it | the open | the file as it was | none needed | `newfs_msdos: PATH: CAUSE`; 1 |
| a write or the first `fsync` fails, the medium is pulled, or the command is interrupted | the write's answer | sectors 1 onwards partly new, sector 0 old | run the command again | `newfs_msdos: PATH: write failed: CAUSE; the volume is not formatted`; 1 |
| the last write or `fsync` fails | the same | the new volume, perhaps with sector 0 not on the medium | run the command again | the same |

No recovery machinery is added. Running the command again writes every
sector again.

## Refusals and error results

* Status 1, nothing opened for writing: every refused option, value and
  operand in [Options](#options); FreeBSD's own refusals of kept options
  (a bad number, a label it does not accept, an OEM name over 8 bytes, a
  cluster size that is not a power of two or is out of range, too few
  reserved sectors, too few clusters for the type, metadata that exceeds
  the volume, `-A` with `-r`, `-C` with `-N`); FAT12 by size, with the
  form that works; `-s` larger than the file; a medium over 2^32 - 1
  sectors without `-s`; a name with no `/` without `-C`; a directory.
* Status 1 after an open: the open's own failure, and a failed write or
  flush.
* Status 0 with a warning: a volume cut to the type's largest cluster
  count; `-A` when alignment failed.

## Security

`newfs_msdos` runs as an Erlang command in the session's domain, with
the session's authority ([design-shell.md](design-shell.md)). It writes
only the file it is given, and it reaches a drive only through a
`media_raw` grant, which development manifests give to root's session
and release manifests give only in a row of their own
([design-drives.md](design-drives.md#raw-sectors)). It reads nothing
from the medium: no table, no old boot sector. So no stranger's byte is
parsed, and it needs no fuzz target. Its inputs are the user's own
command line and the size the file server reports. The size is an
integer, and every sum taken from it is exact. Destroying a volume is
what the user asked for. It is safe to leave unconfirmed, as in
FreeBSD, because only a session holding the raw tree can name one. Its
output prints only the user's own path and numbers.

## What is reused and what is new

Reused: `erx_cmd` and its `getopt/2`; the drives' raw files;
`erx_fat_entry:encode/1`; `erx_fat_alloc`'s end-of-chain marks and
entry placement; `erx_abi_packed`; the RAM medium of
`erx_media_volume_write_tests`; the FreeBSD 15.1 oracle guest.

New: `abi/formats/fat.txt`, and the FAT server's boot-sector and FSInfo
readers and writers moved onto it; `erx_fat_format`;
`erx_fat_alloc:first_entries/2` and `erx_fat_entry:label/2`; the
command `erx_cmd_newfs_msdos`; erXos's test images; and the FreeBSD
goldens.

## Verification

Each passing case is paired with a seeded fault that must make it fail,
so a pass shows the code under test ran.

### Goldens

`test/fixtures/newfs_msdos/freebsd-15.1.txt` records what the FreeBSD
15.1 oracle guest's `newfs_msdos` prints and writes for a fixed list of
cases. Each line holds the arguments, the size, the two output lines and
the SHA-256 of the sectors from 0 to the extent. Each case runs on a
sparse regular file in the guest with `-C SIZE -T 315532800`, or with
`-N -s SECTORS` for the size sweep, which needs no large file. The
cases cover:

* the size sweep: each side of every size-table boundary (6,000 and
  6,001 sectors, 2^17, 2^19, 2^21), each side of each choice of type,
  sizes that need one and two passes of alignment, a size where the
  FAT16 count is capped, and 2^32 - 1 sectors;
* every kept option at least once: `-F 16` and `-F 32` with `-c` and
  with `-b`, `-b` then `-c` in both orders, `-L` in lower case and
  starting with `0xE5`, `-I` in decimal, hex and octal, `-O`, `-m`, `-n
  1` and `-n 16`, `-r 3` and `-r 40` on FAT32, `-r 1` on FAT16, `-s`,
  `-A`, and `-T` naming a file;
* the sizes FreeBSD formats as FAT12, recorded so that the test shows
  erXos refuses exactly where FreeBSD would choose FAT12.
* the QEMU case's two commands, at their sticks' sizes.

The goldens are test data checked in with their source record: the
guest image's SHA-256 and the command lines. The milestone gate
regenerates them in the guest, which runs without a network device, and
fails on any difference.

### Host tests

| Test | Seeded fault that must fail it |
| --- | --- |
| every golden case through `layout/2`, `report/1` and `sector/2`: the same two lines and the same hash; each FAT12 case refused | the alignment loop run once, so a two-pass case differs; `<` for `=<` at 6,000 sectors in the size table, so the 6,000-sector case differs; the FAT estimate without the FATs' own sectors, so a sweep case differs |
| each refused option, value and operand: status 1, a message naming it, the file not opened (its hash and length unchanged) | `-i` accepted and ignored |
| FAT12 by size: the message's `-F 16 -c C` succeeds when run, and `-c C*2` is refused; the smallest size it names succeeds, and one sector less is refused | the cluster search starting one size too large; the size search off by one |
| `-s` one sector past the file refused; `-s` equal to the file accepted | the size compared with S instead of the file's sectors |
| write order, over a fake file that records writes and flushes: sector 0 is the last write and follows a flush; for a cut after every write, `erx_fat:admission/2` over the result never answers the new volume's serial | writing in sector order, so a cut after sector 0 admits the new boot sector over old FATs |
| `-N`: the two lines, no open; `-C` creates the file at its size; `-C` with `-N` refused | `-N` opening the file for writing |
| erXos's two test images: mounted writable empty with their labels, the tree written, then fsimg's verify passes and its extract gives the tree; `fsck_fat` finds nothing | `first_entries/2` writing entry 1 without its clean bits, so the image mounts read-only `dirty` |
| the FAT server's readers on `abi/formats/fat.txt`: every existing `erx_fat`, `erx_fat_read`, `erx_fat_alloc` and `erx_fat_check` test passes over all four image families | FAT32's `fsinfo` field declared at offset 50, so every FAT32 mount loses its FSInfo |
| the command over a fake raw file: a writing open, the runs at most 64 KiB, `fsync` before sector 0 and after it | runs of 256 sectors, which the raw file refuses with `einval` |

### Property test

Random kept options and sizes from 1 sector to 2^32 - 1, chosen evenly
on a log scale, through `layout/2`. Each run is either refused or
satisfies all of these:
`erx_fat:admission/2` with `sector/2` as its read function admits the
volume at the type the output names; decoding the boot sector and
encoding it again through `erx_abi_packed` gives the same bytes; the
extent lies within S; the data area starts on a multiple of C unless
`-r` was given; and, for sizes up to 256 MiB, `erx_fat_check:check/2`
finds nothing and `erx_fat:check/1` answers `ok`. A run is bounded by
its own deadline. Seeded fault: the FAT sized for the clusters without
the two reserved entries, which leaves some sizes refused by admission's
`fat_size` rule. This is a property test rather than a fuzz target,
since nothing the formatter reads is untrusted.

### Second opinions

Every golden case's image, written by erXos's host build, is also
checked by tools that share no code with erXos:

* fsimg's verify, on every host;
* macOS's `fsck_msdos -n`, on macOS hosts at the milestone gate, with
  the macOS version recorded. Whether it accepts a regular file is
  unverified until its first run; if it does not, the image is attached
  as a disk image instead;
* FreeBSD's `fsck_msdosfs -n` in the oracle guest at the milestone gate,
  each image attached as a disk of its own, which must exit 0.

macOS's own `newfs_msdos` has no `-C` and no `-T`, so its bytes are not
compared. At the milestone gate it formats files the harness creates
(FAT16 and FAT32, with `-c` given), and `erx_fat` must admit each image
and `fsck_fat` find nothing. Its defaults are its own and are recorded,
not matched. Seeded fault for the second opinions: the backup boot
sector left unwritten, so sector 2 is zero and `fsck_msdosfs` reports
`Invalid signature in fsinfo block`. On the host the same fault fails
the golden hashes.

### QEMU case

In the `usb` suite:

* A blank 64 MiB stick lists `data` and an `s1` of unknown format.
  `newfs_msdos -F 32 -c 1 -L ERXOS -T 315532800 /media/raw/disk0/data`
  prints the golden's two lines and exits 0. Afterwards `status` shows
  `s1 fat` labelled `ERXOS`, mounted `rw`, and the stick, ejected and
  read on the host, hashes to the golden over its first extent sectors.
  Put back, it takes a file, written, synced and ejected, which reads
  back on the host, and it passes fsimg's verify. On a macOS host,
  whether macOS mounts the stick's image, which has no table, is
  recorded beside the run.
* An MBR stick whose `s1` is FAT16: `newfs_msdos -F 16 -c 1
  /media/raw/disk0/s1.data` leaves sector 0 unchanged, and `s1` mounts
  empty and writable.

Seeded faults: the hand-back skipped, so the medium stays `medium raw`;
`s1.data`'s placement ignored, so sector 0's table is overwritten and
its hash differs.

## Alternatives considered

**fsimg's layout, or the specification's backup at sector 6.** The
specification recommends the backup at 6, with all three sectors of the
boot record signed. That layout differs from FreeBSD's default in four
sectors, so the byte comparison with FreeBSD would hold only for `-k 6`,
which FreeBSD itself gets wrong. erXos's reader and FreeBSD's checker
ignore the backup's position. FreeBSD's default satisfies every
signature any reader checks. Kept as an [open decision](#open-decisions),
since it sets FreeBSD's bytes against the specification's
recommendation.

**Picking FAT16 where FreeBSD would choose FAT12.** See [Where FreeBSD
would choose FAT12](#where-freebsd-would-choose-fat12).

**Checking each layout through `erx_fat:admission/2` at run time.** It
would turn every way the arithmetic could produce a volume erXos refuses
into a refusal. It loses: the arithmetic is ours, and the property test
shows every layout is admitted. Checking our own output again at run
time hides a bug behind a refusal instead of failing a test.

**FreeBSD's C as a native program.** It would match FreeBSD
automatically. It loses: it would need disk `ioctl`s that erXos's POSIX
layer does not offer, it would share no structure layout with the FAT
server, and it would bring the FAT12, floppy, geometry and bootstrap
paths that nothing on erXos needs.

**`newfs_fat`, to match `fsck_fat`.** `fsck_fat` took erXos's type name
because it drops options and changes how it asks. `newfs_msdos` keeps
FreeBSD's command line and FreeBSD's bytes, so it keeps the name a
FreeBSD user types.

**The formatter replacing fsimg as the test images' writer.** One
formatter of ours would make fsimg only an oracle. Images from both
writers test more: each writer's output is read by the other's checker,
and the FAT server's write path fills erXos's images, so both writers'
defects show up.

## Open decisions

1. **The FAT32 backup boot sector: FreeBSD's sector 2, or the
   specification's sector 6.** Sector 2 gives FreeBSD's bytes for every
   default command and leaves every sector a reader checks signed.
   Sector 6 follows the specification's recommendation for systems that
   look for the backup there when sector 0 is unreadable; the formatter
   would then also sign sectors 2 and 8, and compare with FreeBSD only by
   structure. Recommendation: sector 2, FreeBSD's. No erXos reader uses
   the backup, and the byte comparison is the strongest acceptance test
   the formatter has.
2. **`gpart`.** A blank stick is served by formatting `data`. A stick
   that must carry a partition table, for a reader that requires one,
   needs `gpart`. Recommendation: record a `gpart` subset (`create -s
   mbr|gpt`, `add -t fat32|efi`, `show`, `destroy`, over
   `/media/raw/diskN/data`) as a planned feature in `TODO.md`, and design
   it when somebody needs it.

## References

* [design-drives.md](design-drives.md): raw sectors, the table, the
  writable rule.
* [design-storage.md](design-storage.md#removable-media-fat): the FAT
  server.
* [design-fsck-fat.md](design-fsck-fat.md): `fsck_fat`, the oracle guest
  runs, the FSInfo departure.
* [design-abi.md](design-abi.md#packed-layouts): packed layouts.
* [design-shell.md](design-shell.md): Erlang commands, the FreeBSD 15.1
  oracle guest.
* erXos sources read: `erlang/apps/erx_fat/src/erx_fat.erl`,
  `erx_fat_read.erl`, `erx_fat_alloc.erl`, `erx_fat_check.erl`,
  `erx_fat_entry.erl`; `erlang/apps/erx_shell/src/erx_cmd.erl`;
  `test/fixtures/fat_volumes.rb`;
  `test/erlang/erx_media_volume_write_tests.erl`.
* FreeBSD `src`, tag `release/15.1.0`, fetched from
  `https://cgit.freebsd.org/src/plain/sbin/newfs_msdos/FILE?h=release/15.1.0`
  and read as data. SHA-256 of each file:
  * `sbin/newfs_msdos/mkfs_msdos.c`,
    `8794b26099a8e8e210b1107776e2857e3582a80a337b5ef10fe122d239705dc1`;
  * `sbin/newfs_msdos/mkfs_msdos.h`,
    `5408487bb0d4228905bdc3a63eb5e9e0226e022c4b3c3ddea9098a4b687e44a2`;
  * `sbin/newfs_msdos/newfs_msdos.c`,
    `46cfc42fc732824cdf798f8e6672cefefdca5234467a33e061a7fc24aa72a17e`;
  * `sbin/newfs_msdos/newfs_msdos.8`,
    `7550c626603a7f31c76ac14d5554a1108d96eebfddb647d118070fa71500fc66`;
  * `sbin/fsck_msdosfs/boot.c`,
    `1eba590b4b7aefe7a0614759f0ac59ebb5af6914c7919b1072191f9a323ed2c7`.
* Microsoft, "FAT32 File System Specification, FAT: General Overview of
  On-Disk Format", version 1.03, 6 December 2000 (`fatgen103.doc`,
  SHA-256
  `b17d66c796d9cd3070adf4ccbc00add5a8b6b6f5491fe8ea949df778fce60172`):
  the parameter block, `BPB_FSInfo`, `BPB_BkBootSec`, `BPB_Media`, the
  FSInfo structure, and FAT entries 0 and 1.
* fsimg `specs/design-fat-writer.md`, at commit
  `b6c1ea25719de5cb47c686261ecd77bd711ad50f`: its FAT32 reserved-region
  layout.
* macOS's `/sbin/newfs_msdos` usage message on the development host:
  no `-C`, `-T` or `-@`.
