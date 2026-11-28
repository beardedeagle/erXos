# newfs_msdos: making FAT volumes

A user with a USB stick or an SD card needs to give it a fresh file
system that erXos, FreeBSD, macOS and Windows all read. This design
gives erXos `newfs_msdos`, an Erlang command that writes an empty FAT16
or FAT32 volume onto a drive's raw sectors or into an image file, with
FreeBSD's command line and FreeBSD's sizing arithmetic.

The key idea is that **the readers' view of a format is a pure function
of its plan, so the formatter asks erXos's own readers before it
writes**. A plan is FreeBSD's layout for the options and the size, and
the set of sectors the format writes. One pure function gives the bytes
of each of those sectors, and every sector the media domain reads to
recognize a volume is among them. So the command can run the media
domain's own table reader, probe and mount over the plan, as functions
over that sector function, before it opens anything. It writes only a
plan they read as a writable FAT volume of the type it prints. A FreeBSD
layout that erXos would refuse, a stale signature that would win the
probe, and a volume too large for a writable mount are then the same
case: a plan the readers do not accept, refused with their reason.

Decisions every reader needs:

* **FreeBSD's layout, or a refusal.** On FAT16 every accepted command
  line writes the bytes FreeBSD 15.1's `newfs_msdos` writes for that line
  on a regular file of the same size. On FAT32 it writes the bytes
  FreeBSD writes with `-k 6`, with `55 AA` added at the end of sectors 2
  and 8 ([The boot record](#the-fat32-boot-record)). Every other command
  line is refused, and the message names the option or the reason.
* **FAT16 and FAT32 only.** erXos's FAT server serves no FAT12 volume
  ([design-storage.md](design-storage.md#removable-media-fat)), so the
  formatter makes none. `-F 12` is refused, and so is a size at which
  FreeBSD's defaults would choose FAT12, with the options that make the
  volume FAT16 or the smallest size FAT16 needs.
* **The specification's FAT32 boot record.** FSInfo is sector 1, the
  backup boot record starts at sector 6, and the three sectors of each
  copy end in `55 AA`, as Microsoft's FAT specification has them.
* **erXos mounts what it writes, and the readers say so.** A plan is
  written only if the media domain's table reader, probe and mount,
  called on the plan's sectors, read it as an unpartitioned FAT volume of
  the printed type that mounts writable.
* **One open, and the size comes from it.** The size the plan is computed
  for is the size of the file as it was opened for writing.
* **The boot sector is written last**, after every other sector has been
  written and flushed. Until then sector 0 holds what it held before.
* **One declaration of each on-disk structure.** The boot sector, the
  FAT32 extension and the FSInfo sector are declared once, in
  `abi/formats/fat.txt`, with no padding, so decoding a sector and
  encoding it again gives the same bytes.
* **Partition tables are `gpart`'s job, not this command's.** A blank
  stick is formatted whole through `/media/raw/diskN/data`. `gpart` is a
  planned feature in `TODO.md`.
* **Two formatters make the test images.** Every test that takes a FAT
  image runs over the image fsimg writes and over the image this
  formatter writes and the FAT server fills, so each checks the other.

## Context

### The problem

erXos reads and writes FAT volumes but cannot make one. The drives
design and `fsck_fat` name `newfs_msdos` as one of the programs that use
a drive's raw sectors, and nothing more. The FAT server's test images
all come from one writer, fsimg, so a defect in fsimg's output and a
matching blind spot in erXos's reader can hide each other. One such
defect is known. fsimg puts FAT32's FSInfo at sector 1 and the backup
boot sector at 6 (the section on geometry and allocation of fsimg's
`specs/design-fat-writer.md` at commit `b6c1ea25`), and leaves sector 2 zero. FreeBSD's
`fsck_msdosfs` reads FSInfo as two sectors and requires the last four
bytes of both to be `00 00 55 AA` (`boot.c:206-215`), so it reports
fsimg's FAT32 images as `Invalid signature in fsinfo block`.

FreeBSD's own `newfs_msdos` has defects of the same kind, found by
replaying its arithmetic (`mkfs_msdos.c:457-603`) on given sizes:

* **A FAT too small for its volume.** FreeBSD sizes each FAT from an
  estimate of the clusters, then caps its count of clusters by what the
  FAT numbers (`:585-589`) without shrinking the volume. On a 4,160-sector
  file with the defaults, or `-F 16 -c 1`, the FATs are 16 sectors each,
  which number 4,094 clusters, and the boot sector describes 4,095. With
  `-F 32 -c 1` on a 64 MiB file (131,072 sectors), the FATs of 1,008
  sectors number 129,022 clusters, and the boot sector describes 129,024.
  The last clusters have no FAT entry. Such sizes are about 1% of those
  with one-sector clusters, and far fewer with the default cluster sizes.
* **A cluster count printed and checked short.** When the alignment loop
  takes a second pass, FreeBSD adds the FATs' sectors to the metadata
  twice (`:554-559` and `:568`). Its count of clusters is then short by
  about `(F - 1) * N / C` (F sectors per FAT, N FATs, C sectors per
  cluster), while the boot sector it writes is right. The count it prints
  is short for nearly every format whose clusters are larger than one
  sector: 8,112 for the 8 MiB `-F 16 -c 2` volume, whose boot sector
  describes 8,143. The type's limits are checked against the short count
  (`:593-603`), so `-F 16 -c 2` on 131,596 sectors writes FAT16 fields
  for 65,525 clusters, which every reader takes for FAT32.
* **Colliding writes.** FreeBSD requires `bkbs + 1` reserved sectors
  (`:481-504`, `:527-530`) but writes the backup FSInfo at `bkbs + 1`
  (`:736-745`), and that branch of its write loop wins over the FAT's.
  With `-r` equal to its minimum, the first FAT's first sector holds the
  backup FSInfo instead of the reserved entries.

A formatter of erXos's own must get every such structure right, and must
say so with evidence rather than by inspection.

### What is matched

FreeBSD 15.1's `newfs_msdos` is the behavioural reference: its command
line (`newfs_msdos.c`, `newfs_msdos.8`) and its layout arithmetic and
write loop (`mkfs_msdos.c`). Microsoft's FAT specification, version
1.03, is the reference for each structure. FreeBSD opens the file, then
takes its size from the open file (`fstat`, `:270-290`). On a regular
file, which is what erXos's raw files are to a program, it does the
following.

* **Geometry.** 512-byte sectors, 63 sectors per track, 255 heads, and a
  size of the file's length divided by 512 (`:902-920`). The size is not
  rounded to whole tracks, whatever the manual says. The hidden-sector
  count is 0, so the media byte defaults to `0xF0` (`:608-609`).
* **Cluster size by volume size**, unless `-b` or `-c` gives one
  (`:336-347`): one sector up to 6,000 sectors, then 8 up to 2^17
  sectors (64 MiB), 16 up to 2^19 (256 MiB), 32 up to 2^21 (1 GiB), and
  64 sectors (32 KiB) above that.
* **FAT type by volume size**, unless `-F` gives one (`:457-480`). FAT12
  is chosen when the volume is smaller than the reserved sectors, two
  FATs for 4,085 clusters, a 512-entry root and 4,085 clusters. FAT16 is
  chosen when it is smaller than the same sum for 65,525 clusters. FAT32
  is chosen otherwise. With the default cluster sizes this gives FAT12
  below 4,150 sectors (2,075 KiB) and from 6,001 to 32,744 sectors (about
  16 MiB); FAT16 from there to just under 2 GiB, with 32 KiB clusters
  above 1 GiB; and FAT32 with 32 KiB clusters above that. `-i` or `-k`
  without `-F` chooses FAT32 (`:363-364`).
* **The reserved region** (`:481-504`, `:522-581`). FAT16 reserves one
  sector. FAT32 puts FSInfo at sector 1 and the backup boot sector at
  `-k`, or 2 by default, and reserves 32 sectors (`16384 / 512`). Unless
  `-r` gives the count, sectors are added to the reserved region until
  the data area starts on a multiple of the cluster size, which takes at
  most two passes. The FAT16 root has 512 entries; the FAT32 root is
  cluster 2.
* **The FAT's size** (`:553-569`). On the first pass the data area's
  clusters are estimated after one sector per FAT, and each FAT gets
  `ceil((2 + min(estimate, max clusters)) * entry bits / 4096)` sectors.
  A second pass keeps that size. FreeBSD's count of clusters is the data
  area as its metadata sum gives it, divided by C, at most what the FAT
  numbers (`:585-589`). Below the type's minimum (4,085 for FAT16, 65,525
  for FAT32) it refuses. Above its maximum (65,524, or `0x0FFFFFF4`) it
  sets the count to the maximum and the volume's size to
  `x1 + (K + 1) * C - 1`, its metadata sum `x1` plus K + 1 clusters less
  a sector, with a warning (`:593-603`).
* **What is written** (`:651-791`) is every sector from 0 to the end of
  the root: the FAT16 root region, or FAT32's first cluster. Sector 0,
  and on FAT32 the backup boot sector, hold the boot sector: the jump
  `EB xx 90`, the OEM name `BSD4.4  `, the parameter block, drive number
  0, the extended signature `0x29`, the volume ID, the label (`NO NAME`
  by default), `FAT16   ` or `FAT32   `, 84 bytes of x86 code that prints
  "Non-system disk", and `55 AA` at byte 510. Sector 1 and the sector
  after the backup hold FSInfo with its three signatures and both hints
  `0xFFFFFFFF`, meaning unknown. Each FAT's first sector holds entry 0
  (the media byte with every other bit set), entry 1 as an end-of-chain
  mark whose clean bits are set, and on FAT32 entry 2, the root's, as end
  of chain. With `-L`, the first root sector holds the label as a
  directory entry with attributes `0x28` and only its modification time
  and date set. Every other sector written is zero. The rest of the
  medium is left untouched.
* **The volume ID** is `-I`, or it is computed from the time
  (`:711-720`): `((month << 8 | day) + (second << 8 | microsecond / 10))
  << 16 | (year + (hour << 8 | minute))`, taken modulo 2^32 like
  FreeBSD's unsigned arithmetic. With `-T` the time is the given second,
  in UTC, with zero microseconds, so the ID is reproducible.
* **Output.** One line, `PATH: N sectors in K FATnn clusters (B
  bytes/cluster)`, with FreeBSD's count as K, then the parameter block's
  values (`:604-607`, `:1016-1041`), on standard output. Warnings and
  errors go to standard error, and the exit status is 0 or 1.

#### The FAT32 boot record

The specification puts the backup boot record at sector 6: "No value
other than 6 is recommended", because "various operating systems are
'hard wired' to check for backup boot sector(s) starting at sector 6"
when sector 0 is unreadable. It continues: "The Microsoft FAT32 'boot
sector' is actually three 512-byte sectors long. There is a copy of all
three of these sectors starting at the BPB_BkBootSec sector", and "All 3
of these sectors have the 0xAA55 signature in sector offsets 510 and
511" (FatGen 1.03, "FAT32 FSInfo Sector Structure and Backup Boot
Sector"). The boot record is therefore sectors 0 (the boot sector), 1
(FSInfo) and 2, and its copy sectors 6, 7 and 8.

FreeBSD's default puts the backup at sector 2. Its `-k 6` puts it at 6
and the backup FSInfo at 7, but leaves sectors 2 and 8 zero, and its own
`fsck_msdosfs` then reports the volume, because the sector after FSInfo
lacks its signature (`boot.c:206-215`). erXos writes the specification's
record: FreeBSD's `-k 6` bytes, with `55 AA` at bytes 510 and 511 of
sectors 2 and 8, the rest of both zero. Sector 2 then satisfies
FreeBSD's checker, and sector 8 is the copy of sector 2.

### What erXos has today

* The FAT server, `erx_fat` and its modules, mounts FAT16 and FAT32 with
  512-byte sectors. `erx_fat:admission/2` states every rule a boot sector
  must pass, and the type follows from the count of clusters
  (`erx_fat_read:boot_sector/1`). A writable mount also requires the
  FAT's flags to allow it (`erx_fat_alloc:writable/1`) and the ownership
  check to pass (`erx_fat:check/1`), which answers `{read_only,
  too_large}` for a volume of more than 4,194,304 clusters
  (`erx_fat.erl:110`, `:639`).
* The media domain reads a medium in three steps, each a pure function
  of sectors: the table (`erx_media_table:read/2`), the probe of each
  volume (`erx_media_probe:format/3`), which reads a fixed set of sectors
  and selects the first format whose signature it finds, exFAT before
  FAT, and the mount and writable rule
  (`erx_media_volume.erl:807-826`, `writable/4` at `:287`)
  ([design-drives.md](design-drives.md#the-probe)).
* The boot sector is destructured by hand in two places,
  `erx_fat_read:boot_sector/1` and `erx_fat`'s `admit/4`. The FSInfo
  sector is read and rewritten by hand in `erx_fat_alloc` (`fsinfo/1`,
  `fsinfo_writes/3`), which keeps its two reserved regions as they are,
  and its signatures are written by hand again in `erx_fat_check`'s
  repair. The directory entry has one codec, `erx_fat_entry`.
* The media domain serves each drive's raw sectors at
  `/media/raw/diskN/data` and `sN.data` to sessions that hold a
  `media_raw` grant ([design-drives.md](design-drives.md#raw-sectors)).
  A writing open takes the covered volumes out of service, and the last
  close hands them back. For `data`, that means the medium's table is
  read again. Every open goes to the medium's raw process, and a request
  through a fid of a medium that has ended answers `eio`
  (`erx_media_raw_tree.erl`, module doc). A file's size is answered for
  the drive's current medium (`getattr/2`, `:69-77`).
* Test images come from fsimg alone (`test/fixtures/fat_volumes.rb`).

## Requirements

* **NM-R1. FreeBSD's layout.** For every command line it accepts,
  `newfs_msdos` writes over sectors 0 to the end of the root the bytes
  FreeBSD 15.1's `newfs_msdos` writes with the same options and `-T` on a
  regular file of the same size, on FAT16; on FAT32, the bytes it writes
  with `-k 6` added, with `55 AA` at bytes 510 and 511 of sectors 2 and
  8. Its second output line is FreeBSD's; its first is FreeBSD's with the
  count of clusters the written boot sector describes.
* **NM-R2. Refused by name, before any open.** An option, value, operand
  or size that is refused is refused with a message naming it, and the
  file is not opened for writing. The one refusal after the open is a
  size that changed as the file was opened, and then nothing is written.
* **NM-R3. erXos mounts what it writes.** Every volume it writes is read
  by the media domain as a medium with no table whose one volume is FAT
  of the printed type, with no other format's signature found, and
  mounts writable while empty.
* **NM-R4. Sector 0 last.** Until the last write is sent, sector 0 holds
  what it held when the file was opened.
* **NM-R5. Every structure right by the specification.** The boot
  sector and every sector of the FAT32 boot record and its copy end in
  `55 AA`, and the FSInfo sectors carry their signatures. No other
  structure overlaps the reserved region's. The first entries of each
  FAT match the media byte, and the media byte and cluster size are ones
  the specification allows.
* **NM-R6. One source for each fact.** Every structure layout and every
  constant the formatter writes comes from the declaration or module that
  the FAT server reads it through, and every rule the formatter's output
  must pass is the reader's own code.
* **NM-R7. The size is the opened file's.** The volume fills the file
  the format writes, not a file that stood at the path earlier.

## The construction

### A plan, and the readers' verdict on it

`erx_fat_format` is a pure module in the `erx_fat` application:

```erlang
-spec layout(options(), Sectors :: pos_integer()) -> {ok, layout()} | {error, refusal()}.
-spec sector(layout(), N :: non_neg_integer()) -> <<_:4096>>.   %% any N below the volume's size
-spec extent(layout()) -> pos_integer().                          %% FreeBSD's sectors written
-spec report(layout()) -> {iodata(), [warning()]}.                %% the two lines
```

`options()` is a map of the options kept, already parsed, together with
the format time: the `-T` second, or the clock's second and microsecond.
`Sectors` is the size of the file in 512-byte sectors. `layout/2` is
FreeBSD's arithmetic, step by step, in exact integers
([The layout](#the-layout)). `layout()` holds the boot sector exactly as
`erx_abi_packed`'s map of `abi/formats/fat.txt`'s layout represents it,
the regions (reserved, FATs, root) the map implies, and the label entry.
`sector/2` is FreeBSD's write loop turned into a function of the sector
number, with the two signatures above. It is a case over a closed set of
kinds: a boot sector, an FSInfo sector, a signed empty sector (2 and 8
on FAT32), the first sector of a FAT, the first root sector, or zero.
It answers zero for every sector outside those kinds, the whole data
area included.

The command, `erx_cmd_newfs_msdos`, adds the plan:

```erlang
-spec plan(options(), FileSectors :: pos_integer()) -> {ok, plan()} | {error, refusal()}.
```

A plan is the layout and its **written set**: sectors 0 to
`extent(L) - 1`, and every sector the probe reads
(`erx_media_probe:sectors/0`, exported from the list the probe already
computes). The probe's sectors are 0, 2, 8, 18, 64, 130 and 514
(`abi/formats/probe.txt`, and F2FS's and EROFS's superblock offsets).
Every accepted volume has at least 4,085 clusters, so more than 4,085
sectors, and all of them lie inside it.

`plan/2` computes the layout, then asks the readers. Their read function
answers `sector(L, N)` for a sector of the written set and raises
`{not_written, N}` for any other, so a reader that would read a sector
the format leaves as it was fails the property test instead of reading a
guess. The plan is accepted only when both hold:

1. `erx_media_table:read(FileSectors, #{0 => sector(L, 0)})` answers
   `{none, [V]}`, V the whole file: the medium has no table.
2. `erx_media_volume:reading(Reads, FileSectors)` answers `format => fat`,
   the type `layout/2` chose and `mount => rw`. Reads holds the sector
   function, a run function over it with the longest run it takes, and a
   flush that answers `ok`.

`reading/2` is the media domain's own decision for a volume, the probe
call at `erx_media_volume.erl:342` and `mounted/3`, taking the reads it
makes through the proxy and placement instead of them. The
volume process calls it with the proxy's functions, so the mount and the
formatter run one decision. It covers the probe's choice and its `also`,
`erx_fat:mount/3`, the writable rule with `erx_fat_alloc:writable/1`, and
the ownership check `erx_fat:check/1`.

The command's release loads `erx_fat` and `erx_media` without starting
them, as the session script loads ssh's applications
(`tools/lib/erx/release_files.rb`, the `session` script), so their pure
functions run in the session's domain and no drive process starts there.
The command declares both with `-erx_needs_apps([erx_fat, erx_media])`,
so in a release without them, the system release's and the app
template's, the shell refuses it before it starts: `newfs_msdos: not
available in this release: needs erx_fat, erx_media`
([design-shell.md](design-shell.md#interfaces)).

Everything else is built on the plan:

* `newfs_msdos` writes `sector(L, N)` for every N of the written set but
  0, in runs of at most 128 sectors, flushes, then writes sector 0 and
  flushes again ([Writing](#writing)).
* `-N` prints `report(L)` and writes nothing.
* The FreeBSD comparison hashes `sector(L, N)` over the extent.
* The test images are `sector/2` over the written set in a RAM medium
  that the FAT server's volume process then fills.

The modules hold no file, clock or process. The command finds the size
and the time, and it does the writing.

### How each requirement follows

* **NM-R1.** `layout/2` is FreeBSD's arithmetic and `sector/2` FreeBSD's
  loop body, for the options kept, with the backup boot sector fixed at
  6. An option that would take FreeBSD down a different branch of its
  code is refused, not imitated: `-f` (the floppy table), `-h` and `-u`
  (which, given together with `-S`, `-s` and `-o`, skip the size table
  and search for a cluster size instead, `:331-348`, `:536-547`), `-e`
  (which forces FAT16, `:469`), `-a` (a FAT smaller than its clusters),
  and `-i` and `-k` with values other than 1 and 6. The goldens cover
  every branch a kept option reaches ([Goldens](#goldens)).
* **NM-R2.** The command line is parsed with FreeBSD's full option
  string, so a refused letter is recognized and named, not reported as
  unknown. The plan, verdict included, is computed from the size the
  file has before the open, so every refusal it makes comes before the
  open ([Writing](#writing)).
* **NM-R3.** The verdict is the media domain's reading of the plan's
  sectors. Every sector it reads is in the written set, so the medium
  reads the same after the format, whatever was on it before.
* **NM-R4.** Sector 0 is the last write and follows a flush.
* **NM-R5.** Signatures come from `sector/2`'s kinds. The reserved
  region must hold sectors 0 to 8 on FAT32, so `-r` below 9 is refused,
  and FreeBSD's default of 32 always holds them. `-m` below `0xF0` is
  refused as FreeBSD refuses it, and so are `0xF1` to `0xF7`, which the
  specification does not allow. Clusters above 32 KiB are refused.
* **NM-R6.** The structures come from `abi/formats/fat.txt`
  ([One declaration](#one-declaration-of-each-structure)). The rules come
  from the readers themselves: the formatter states none of admission's
  rules, the ownership check's bound or the probe's order, and if one of
  them changes the formatter follows without an edit.
* **NM-R7.** The size is read again from the opened file, and the format
  proceeds only if it is the size the plan was made for
  ([Writing](#writing)).

## The layout

`layout(Options, Sectors)` takes these steps. The `mkfs_msdos.c` line
numbers are where FreeBSD takes the same step.

1. **Size.** S is `-s` if given, and otherwise `Sectors`. S above
   4,294,967,295, which only a medium over 2 TiB reaches without `-s`, is
   refused, since the field holding it has 32 bits; the message suggests
   `-s`. `-s` larger than the file is refused by the verdict, whose mount
   is handed the file's size ([The verdict's
   refusals](#the-verdicts-refusals)).
2. **Cluster size C**, in sectors. It is `-b / 512`, or `-c`, whichever
   is given later, since each clears the other (`newfs_msdos.c:122-129`).
   Otherwise it comes from the size table (`:336-347`). `-b` must be a
   power of two from 512 to 32,768, and `-c` from 1 to 64. FreeBSD allows
   64 KiB clusters (`-b 65536`, `-c 128`, `:380-404`); the specification
   says a cluster "should never" exceed 32 KiB and that larger ones "do
   not work properly" (FatGen 1.03, `BPB_SecPerClus`), so erXos refuses
   them: `-c 128: clusters over 32 KiB are outside the FAT
   specification`.
3. **FAT type T** (`:457-480`). It is `-F 16` or `-F 32`; or FAT32 when
   `-i 1` or `-k 6` is given without `-F`, as in FreeBSD; or else the
   choice by size, with reserved count `-r` if given (1 otherwise), N
   FATs (`-n`, default 2), and a 512-entry root. When the choice by size
   is FAT12, the format is refused; see the next section.
4. **The reserved region.** On FAT32, FSInfo is sector 1 and the backup
   boot sector is sector 6. `-r` below 9 is refused with `too few
   reserved sectors (need 9 have R)`: FreeBSD's message, with the count
   that keeps sectors 0 to 8 out of the first FAT. Without `-r`, the
   region starts at 32 sectors on FAT32 and 1 on FAT16, and the alignment
   loop (`:522-581`) adds sectors, at most twice, until the data area
   starts on a multiple of C. With `-r` the count is used as given and
   nothing is aligned. `-A` with `-r` is refused, as FreeBSD refuses it
   (`newfs_msdos.c:178`).
5. **FAT size F** (`:553-569`). If the reserved region, the root and one
   sector per FAT already pass S, the format is refused with FreeBSD's
   `meta data exceeds file system size`. The first pass estimates the
   clusters and gives F. A second pass keeps F and recomputes the
   metadata sum as FreeBSD does, the FATs counted twice included, since
   that sum decides FreeBSD's refusals and its cut of the size below.
6. **FreeBSD's count K_F** (`:585-603`). K_F is `(S - x1) / C`, capped by
   what F numbers. Below the type's minimum it is refused with FreeBSD's
   `K clusters too few clusters for FATnn, need M`, K being K_F, since
   this is FreeBSD's refusal. Above its maximum, S becomes
   `x1 + (max + 1) * C - 1` and FreeBSD's warning is printed. Erlang
   integers do not wrap, so a data area that FreeBSD's unsigned
   subtraction would wrap is refused as metadata that exceeds the volume.
7. **The parameter block.** Total sectors go in the 16-bit field when
   they fit, and in the 32-bit field otherwise. F goes in FAT16's field
   or FAT32's. The media byte is `-m`, or `0xF0`. Geometry is 63 and
   255, with 0 hidden sectors. FAT32 has flags 0, version 0, root
   cluster 2, FSInfo 1 and backup 6. The volume ID is `-I`, or the
   formula above. The label is `-L` changed as FreeBSD changes it: ASCII
   letters in upper case, padded with spaces, and a first byte `0xE5`
   written as `0x05` (`:1080-1088`). Without `-L` it is `NO NAME`. The
   OEM name is `-O`, or `BSD4.4  `.
8. **The volume's count K.** K is what the parameter block describes,
   `(S - reserved - N * F - root sectors) / C`, the count every reader
   takes. The first output line prints K and `K * C`. K equals K_F
   except after a second pass, where FreeBSD's line prints the short
   count, and after a cap by F, where the verdict refuses the volume.

### The verdict's refusals

A plan the readers do not accept is refused with their reason, in plain
words, before the file is opened:

| Readers' answer | Where FreeBSD's arithmetic reaches it | Message |
| --- | --- | --- |
| admission's `fat_size` | the FAT too small for its volume: 4,160 sectors with the defaults; 131,072 with `-F 32 -c 1` | `newfs_msdos: FreeBSD's layout gives FATs of 16 sectors for 4095 clusters, which need 17; erXos does not write it (another -s or -c gives another layout)` |
| admission's `fat32_fields`, or a type other than T | a count of 65,525 or more in FAT16's fields after a second pass: 131,596 sectors with `-F 16 -c 2` | `newfs_msdos: FreeBSD's layout gives 65525 clusters, too many for FAT16; erXos does not write it (-F 32, or another -s or -c)` |
| admission's `longer_than_file` | `-s` larger than the file | `newfs_msdos: -s 70000: larger than PATH (65536 sectors)` |
| the writable rule's `too large` | more than 4,194,304 clusters: a default FAT32 volume above 128 GiB | `newfs_msdos: 8386559 clusters are more than erXos mounts writable (4194304); give -s for a smaller volume`, here for a 256 GiB medium |
| the probe selects another format | an OEM name that is another format's signature: `-O EXFAT` | `newfs_msdos: -O EXFAT: the volume would read as exfat` |
| any other | none known | `newfs_msdos: erXos would not mount this volume writable: REASON`, with the reader's reason as `status` shows it |

The last row exists because the readers, not this table, decide: a rule
added to the mount refuses its plans here at once, with its own reason.
A message names numbers from the layout only, never a size it has not
checked: the islands of refused sizes are a few sectors to a few
thousand wide, so "another `-s`" is true while a computed one could be
refused too.

### Where FreeBSD would choose FAT12

Where FreeBSD would choose FAT12, `newfs_msdos` refuses. The message
points to the format that works:

```text
newfs_msdos: FAT12 is not supported; -F 16 -c 2 makes this volume FAT16
newfs_msdos: FAT12 is not supported, and 3000 sectors are too few for FAT16: it needs 4150 with -F 16 -c 1
```

The first form names the largest cluster size at which `plan/2` with
`-F 16` succeeds. The second form, used when no cluster size does, names
the smallest size at which `plan/2` with `-F 16 -c 1` and the user's
other options succeeds. Both are found by searching with the same pure
function, so the answer is accepted when run: 4,150 sectors (2,075 KiB)
with the defaults. With `-F 16`, a volume with too few clusters gets
FreeBSD's own message.

Choosing FAT16 silently would be the other way to handle these sizes. It
loses. The command would write something FreeBSD does not write for the
same command line, and a user who typed FreeBSD's command would get a
volume of another type without being told. The refusal costs one retyped
command, for sizes almost no stick has.

### Where erXos differs

Bytes differ from FreeBSD's in two places:

* **FAT32's boot record**: the backup at 6, and sectors 2 and 8 signed
  ([The FAT32 boot record](#the-fat32-boot-record)).
* **A label's date** before 1980-01-01 or after 2107 is written clamped
  to FAT's range, because the label entry is encoded with
  `erx_fat_entry`, which clamps every time it writes. FreeBSD computes
  `year - 80` without a bound and writes a wrapped date (`:760-763`).
  This applies only with `-L`, and only for such a `-T`, or a clock that
  reads such a time. `-T 0`, the usual reproducible choice, is one.

The format also writes zeros on the probe's sectors that lie past the
extent, which FreeBSD leaves as they were. They are free data clusters
of the new volume.

The other differences are refusals or output:

* The first line prints the volume's count K, which differs from
  FreeBSD's after a second pass (step 8).
* Every plan the verdict refuses: FreeBSD writes those volumes, with a
  FAT too small, a type its own fields contradict, a stale signature that
  another reader selects, or more clusters than erXos's ownership check
  holds.
* `-r` below 9 on FAT32, where FreeBSD accepts 7 and 8 and writes the
  backup FSInfo over the first FAT.
* 64 KiB clusters.
* `-m 0xF1` to `0xF7`, by the specification.
* A size or arithmetic that FreeBSD's 32-bit fields would wrap.
* There is no `warning, PATH is not a character device`. Every raw file
  would draw it, since erXos's drives are files.
* There is no "is mounted" refusal (`check_mounted`, `:809-840`). The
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
| `-c`, `-b` | kept up to 32 KiB clusters; the later one wins, as in FreeBSD | choosing the cluster size: 32 KiB for cameras, small clusters for many small files |
| `-L`, `-I`, `-O` | kept, with FreeBSD's rules for a label (1 to 11 bytes, the first above space, none of `"*+,./:;<=>?[\]\|`) and FreeBSD's number forms (decimal, `0x` hex, leading-`0` octal); an OEM name the probe would read as another format is refused by the verdict | naming the volume; a reproducible ID |
| `-T` | kept: a path, whose modification time is used, or else a number of seconds, as in FreeBSD | reproducible images, the oracle's byte comparison |
| `-s` | kept, at most the file's sectors | a volume shorter than its medium |
| `-n` | kept, 1 to 16 | a single FAT, as some embedded readers want |
| `-r` | kept; FAT32 needs at least 9 | a reserved region of a given size; no alignment |
| `-m` | kept: `0xF0`, `0xF8` to `0xFF` | the media byte some old readers check |
| `-A` | kept: alignment is the default anyway; with `-r`, refused as in FreeBSD | scripts written for FreeBSD |
| `-i 1`, `-k 6` | kept: the values erXos always uses; without `-F` they choose FAT32 and with `-F 16` they are refused, as in FreeBSD | scripts that give them |
| `-i`, `-k` other values | refused: `FSInfo is sector 1 and the backup boot sector 6` | NM-R5 by construction |
| `-N` | kept: prints the layout, writes nothing, opens nothing | seeing a layout before writing it |
| `-C size` | kept: creates or truncates the file to `size` (suffixes `s`, `k`, `m`, `g`, as FreeBSD's) | images in `/tmp`; the host build's images |
| `-S 512` | kept, changes nothing | scripts that give it |
| `-S` other sizes | refused: `erXos drives have 512-byte sectors` | the drives and the FAT server use 512 alone |
| `-a` | refused | a FAT smaller than its clusters makes a volume the FAT server refuses |
| `-e` | refused | it changes FreeBSD's choice of type; nothing needs a root of another size |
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
file's length divided by 512, as the drives design tells a port to read
it.

FreeBSD prepends `/dev/` to a name with no `/` when `-C` is not given
(`newfs_msdos.c:181`). On erXos, `/dev` holds no disk, so such a name is
refused with `newfs_msdos: NAME: name a file; a drive's sectors are
/media/raw/diskN/data or sN.data`. A FreeBSD user then learns where a
drive is. A directory is refused the same way. A file that cannot be
opened gives `newfs_msdos: PATH: CAUSE`, and so does a writing open that
the drive refuses, for example on a medium that cannot flush. `-C` on a
raw file fails when it sets the size, since the raw tree answers
`eacces` to every change of a file's size
(`erx_media_raw_tree:setattr/3`).

### Output and exit status

Standard output carries the two lines: FreeBSD's second line character
for character, and its first with the volume's count. Standard error
carries FreeBSD's warnings (`warning: FAT type limits file system to N
sectors`, `warning: Alignment failed.`) and every error, as
`newfs_msdos: MESSAGE`. The status is 0 when the volume was written, or
for `-N` when it would be, and 1 otherwise.

## Writing

The command:

1. reads the file's size with `stat`, or takes it from `-C`;
2. computes the plan (any refusal ends here, before the open);
3. opens the file for writing, or with `-C` creates it, truncates it and
   sets its size;
4. reads the size again with `fstat` on the open file; if it differs
   from the size of step 1, it closes the file and fails with
   `newfs_msdos: PATH: its size changed from M to M' sectors as it was
   opened; nothing was written`;
5. writes the written set but sector 0 in ascending order, in runs of at
   most 128 sectors (64 KiB, the file protocol's largest request), each
   built from `sector/2`;
6. calls `fsync`;
7. writes sector 0;
8. calls `fsync` and closes.

**Why the size binds to the open.** Every request through the open fid
goes to the raw process of the medium that was there at the open, and
once that medium ends, every request through it answers `eio`. The
`fstat` of step 4 answers for the drive's current medium. So either it
describes the medium the fid writes, or that medium has ended and no
write of step 5 lands. When the sizes agree, the plan made for that size
is the right plan, whichever medium of that size the fid writes. A
medium swapped between steps 1 and 3 for one of another size is caught
at step 4, before any write. For an ordinary file, the `fstat` asks the
node the fid opened, so it describes that file whatever now stands at
the path.

Memory stays constant: one run is held at a time. The largest accepted
volume has 4,194,304 clusters, so the largest FAT is 16 MiB plus a
sector, and every FAT sector is written, so nothing of an old FAT
survives. The verdict reads that FAT twice through `sector/2` for the
ownership check, about 65,000 generated sectors.

**What writing sector 0 last gives.** Without `-C`, sector 0 holds its
old bytes until the last write is sent (NM-R4). With `-C`, the file
starts zero, so sector 0 is zero until then. When the new boot sector
differs from the old one, a reader that finds the new boot sector finds
every other sector of the written set new, on a medium whose flush
keeps its promise. That is all it gives. A format cut short leaves the
old boot sector over sectors that are partly new, and the media domain
reads the result as it reads any medium: the old volume may be refused,
mounted read-only by the ownership check, or mounted writable with the
files whose FAT entries and directories survived. When the old boot
sector equals the new one, as when the same options and `-I` or `-T` are
given again, a cut format is read under the new boot sector with old
sectors left; the ownership check then decides as it does for any
volume. The order costs one flush and makes the bytes no different from
FreeBSD's sector order.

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
([design-drives.md](design-drives.md#the-table)); the verdict's first
step is that very reading. FreeBSD mounts such a stick as `da0`; whether
macOS and Windows mount a stick with no table is unverified, and the
QEMU case's stick, read on the macOS host, records macOS's answer.
Formatting a stick that has a table through its `sN.data` keeps the
table. Sectors of an old table outside sector 0, such as a GPT's backup
at the medium's end, are left as they are, as FreeBSD's `newfs_msdos`
leaves them.

A stick that must carry a partition table, for a reader that requires
one, needs `gpart`. A subset (`create -s mbr|gpt`, `add -t fat32|efi`,
`show`, `destroy`, over `/media/raw/diskN/data`) is a planned feature in
`TODO.md`, designed when somebody needs it.

## One declaration of each structure

`abi/formats/fat.txt` declares, as `packed_le` layouts
([design-abi.md](design-abi.md#packed-layouts)), the specification's
structures with the specification's names: the parameter block common to
all types (bytes 0 to 35), the FAT16 boot sector and the FAT32 boot
sector (512 bytes each, the common block embedded, then each type's
extension, the boot code area and the signature), and the FSInfo sector.
As `limit` rows it declares the specification's constants: the boot
signature `0xAA55`, the extended signature `0x29`, FSInfo's three
signatures, the cluster counts that decide the type (4,085 and 65,525),
and the largest FAT32 count the specification's 28-bit entries allow,
`0x0FFFFFF5`, which the reader's `cluster_count` rule uses.
`erx_abi_packed`, which F2FS and Wi-Fi already use, reads and writes
each layout.

The FAT server's hand-written copies move onto it:
`erx_fat_read:boot_sector/1` and `erx_fat`'s `admit/3` decode the boot
sector through it; `erx_fat_alloc:fsinfo/1` and its FSInfo writes, and
`erx_fat_check`'s signature repair, read and write FSInfo through it.
Three rules keep their behaviour:

* **No padding.** `erx_abi_packed` discards a padding member on decode
  and writes zeros for it on encode (`tools/lib/erx/abi_emit_packed.rb`,
  `decode_clause` and `encode_clause`). So every byte of these layouts is
  a field: the boot code area, FAT32's twelve reserved bytes, the drive
  number and its reserved byte, and FSInfo's 480-byte and 12-byte
  reserved regions are `bytes` fields. Then encoding a decoded sector
  gives the same 512 bytes, and an FSInfo update keeps whatever its
  reserved regions hold, as `fsinfo_writes/3` keeps it now.
* **No fixed values.** The signatures are integer fields, never `bytes`
  with a fixed value, so decoding any 512 bytes succeeds and each reader
  checks the signatures it checks today; the probe's boot-sector test
  answers `not_fat` for the same sectors.
* **Each reader's own limits.** The constants are the specification's.
  A rule that differs stays with its owner: FreeBSD's formatter maximum
  `0x0FFFFFF4` (`mkfs_msdos.c:76`) belongs to FreeBSD's arithmetic in
  `erx_fat_format`, and the reader keeps admitting `0x0FFFFFF5`. Neither
  limit is reached by an accepted plan, which has at most 4,194,304
  clusters.

The formatter encodes through the same layouts. The other values come
from the modules that own them: the end-of-chain marks and the entry
placement from `erx_fat_alloc` (which gains `first_entries(Type,
Media)`, the bytes of a new FAT's reserved entries and, on FAT32, the
root's), and the label entry from `erx_fat_entry` (which gains
`label(Name, Time)`, an entry with attributes `0x28` and only its
modification time and date set, as FreeBSD writes it).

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
  `plan/2`, using the same sizes, cluster sizes and labels as fsimg's
  images: `-F 16 -c 2 -L STICK16` on 8 MiB and `-F 32 -c 1 -L STICK32` on
  40 MiB, both with `-T 315532800`. The FAT server's volume process,
  over the RAM medium `erx_media_volume_write_tests` already provides,
  then writes the same tree with the same times.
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
([design-drives.md](design-drives.md#raw-sectors)). A medium changed
while the command runs is caught at step 4 of [Writing](#writing) or
answers `eio`. Two programs may write the same raw file at once, as two
UNIX processes may write one disk; what they do to each other is their
own business. Interrupting the command, pulling the stick, `eject` and
the ordered end each cut the format, with the result NM-R4 describes.

## Failure handling

| Failure | Detected by | What is left | Recovery | Reported |
| --- | --- | --- | --- | --- |
| a refusal | the command line or `plan/2` | the file as it was, not opened for writing | none needed | `newfs_msdos: MESSAGE`; 1 |
| the open fails or the drive refuses it | the open | the file as it was | none needed | `newfs_msdos: PATH: CAUSE`; 1 |
| the size changed as the file was opened | the `fstat` after the open | the file as it was; its volumes handed back at the close | run the command again | `newfs_msdos: PATH: its size changed ...`; 1 |
| a write or the first `fsync` fails, the medium is pulled, or the command is interrupted | the write's answer | sectors past 0 partly new, sector 0 old | run the command again | `newfs_msdos: PATH: write failed: CAUSE; the volume is not formatted`; 1 |
| the last write or `fsync` fails | the same | the new volume, perhaps with sector 0 not on the medium | run the command again | the same |

No recovery machinery is added. Running the command again writes every
sector again.

## Refusals and error results

* Status 1, nothing opened for writing: every refused option, value and
  operand in [Options](#options); FreeBSD's own refusals of kept options
  (a bad number, a label it does not accept, an OEM name over 8 bytes, a
  cluster size that is not a power of two or is out of range, too few
  reserved sectors, too few clusters for the type, metadata that exceeds
  the volume, `-A` with `-r`, `-C` with `-N`, `-i` or `-k` with `-F 16`);
  clusters over 32 KiB; FAT12 by size, with the form that works; every
  plan the verdict refuses, `-s` larger than the file among them; a
  medium over 2^32 - 1 sectors without `-s`; a name with no `/` without
  `-C`; a directory.
* Status 1 after an open: the open's own failure, a size that changed at
  the open, and a failed write or flush.
* Status 0 with a warning: a FAT16 volume cut to the type's largest
  cluster count; `-A` when alignment failed.

## Security

`newfs_msdos` runs as an Erlang command in the session's domain, with
the session's authority ([design-shell.md](design-shell.md)). It writes
only the file it is given, and it reaches a drive only through a
`media_raw` grant, which development manifests give to root's session
and release manifests give only in a row of their own
([design-drives.md](design-drives.md#raw-sectors)). The operand is not a
confinement boundary: a session holding the raw tree reaches every
drive it lists, and the command adds nothing to that. It reads nothing
from the medium: no table, no old boot sector. The readers it runs read
only the plan's own sectors, so no stranger's byte is parsed, and it
needs no fuzz target. Its inputs are the user's own command line and the
sizes the file server reports. A size is an integer, and every sum taken
from it is exact. The writes stay within the opened file: the raw
process refuses a write past its end and places each one within its
volume (`erx_media_raw:plan/3`). Destroying a volume is what the user
asked for. It is safe to leave unconfirmed, as in FreeBSD, because only
a session holding the raw tree can name one. Its output prints only the
user's own path and numbers.

## What is reused and what is new

Reused: `erx_cmd` and its `getopt/2`; the drives' raw files;
`erx_media_table:read/2`, `erx_media_probe:format/3`, the writable rule
and the FAT server's mount and ownership check, as the verdict;
`erx_fat_entry:encode/1`; `erx_fat_alloc`'s end-of-chain marks and entry
placement; `erx_abi_packed`; the RAM medium of
`erx_media_volume_write_tests`; the FreeBSD 15.1 oracle guest.

New: `abi/formats/fat.txt`, and the FAT server's boot-sector and FSInfo
readers and writers moved onto it; `erx_fat_format`;
`erx_fat_alloc:first_entries/2` and `erx_fat_entry:label/2`;
`erx_media_probe:sectors/0` exported; `erx_media_volume:reading/2`, the
volume's decision taken out of `mounted/5`; the command
`erx_cmd_newfs_msdos` with `plan/2`; erXos's test images; and the
FreeBSD goldens.

## Verification

Each passing case is paired with a seeded fault that must make it fail,
so a pass shows the code under test ran.

### Goldens

`test/fixtures/newfs_msdos/freebsd-15.1.txt` records what the FreeBSD
15.1 oracle guest's `newfs_msdos` prints and writes for a fixed list of
cases. Each line holds the arguments, the size, FreeBSD's two output
lines or its refusal, and the SHA-256 of the sectors from 0 to the
extent. Each case runs on a sparse regular file in the guest with `-C
SIZE -T 315532800`, or with `-N -s SECTORS` for the size sweep, which
needs no large file. A FAT32 case runs with `-k 6` added, and its line
records that. The cases cover:

* the size sweep: each side of every size-table boundary (6,000 and
  6,001 sectors, 2^17, 2^19, 2^21), each side of each choice of type,
  sizes that need one and two passes of alignment, a size where the
  FAT16 count is capped, a size where FreeBSD's short count is below
  FAT16's minimum and the volume's is not (32,780 sectors with `-F 16 -c
  8`: 4,084 against 4,088), and 2^32 - 1 sectors;
* the sizes the verdict refuses: 4,160 and 4,161 sectors with the
  defaults, 131,072 with `-F 32 -c 1`, and 131,596 with `-F 16 -c 2`,
  with 4,159 and 4,162 beside them;
* every kept option at least once: `-F 16` and `-F 32` with `-c` and
  with `-b`, `-b` then `-c` in both orders, `-L` in lower case and
  starting with `0xE5`, `-I` in decimal, hex and octal, `-O`, `-m`, `-n
  1` and `-n 16`, `-r 9` and `-r 40` on FAT32, `-r 1` on FAT16, `-s`,
  `-A`, `-k 6` without `-F`, and `-T` naming a file;
* the sizes FreeBSD formats as FAT12, recorded so that the test shows
  erXos refuses exactly where FreeBSD would choose FAT12;
* the QEMU case's two commands, at their sticks' sizes.

The goldens are test data checked in with their source record: the
guest image's SHA-256 and the command lines. The milestone gate
regenerates them in the guest, which runs without a network device, and
fails on any difference.

### Host tests

| Test | Seeded fault that must fail it |
| --- | --- |
| every golden case through `plan/2`, `report/1` and `sector/2`: the second line FreeBSD's; the first line FreeBSD's with the count that FreeBSD's second line gives by the specification's formula, `(sectors - reserved - FATs * FAT size - root sectors) / C`; the hash FreeBSD's, on FAT32 after bytes 510 and 511 of sectors 2 and 8 are cleared; each FAT12 case and each verdict case refused, FreeBSD's refusals refused | the alignment loop run once, so a two-pass case differs; `<` for `=<` at 6,000 sectors in the size table, so the 6,000-sector case differs; the second pass's metadata sum taken without the FATs counted twice, so the short-count case is accepted; the FAT estimate without the FATs' own sectors, so a sweep case differs |
| every golden FAT32 case: sectors 0, 1, 2, 6, 7 and 8 end in `55 AA`, 1 and 7 carry FSInfo's lead and structure signatures, 2 and 8 are zero elsewhere | sector 8 written unsigned |
| the verdict: 4,160 sectors with the defaults, 131,072 with `-F 32 -c 1`, 131,596 with `-F 16 -c 2`, `-O EXFAT`, `-s` one sector past the file, and the defaults on 2^29 sectors (256 GiB; on 2^28 a default FAT32 volume stays within the bound) are each refused with their message, before any open | `plan/2` returning the layout without asking the readers, so all six are accepted |
| stale signatures: a RAM medium holding a UFS2 magic at byte 263,516 and littlefs's at byte 4,104 is formatted `-F 16 -c 2` at 8 MiB; the media domain's own reading of the medium then gives `fat`, no `also`, mounted `rw` | the written set without the probe's sectors, so the probe selects `ufs` |
| each refused option, value and operand: status 1, a message naming it, the file not opened (its hash and length unchanged) | `-k 2` accepted and ignored |
| `-r 9` on FAT32 accepted, its first FAT's entries intact; `-r 8` refused with `need 9`; `-c 64` accepted, `-c 128` and `-b 65536` refused | the reserved minimum taken as FreeBSD's 7, so `-r 7` is accepted and its first FAT begins with FSInfo; the cluster limit taken as 128 |
| FAT12 by size: the message's `-F 16 -c C` succeeds when run, and `-c C*2` is refused; the smallest size it names succeeds, and one sector less is refused | the cluster search starting one size too large; the size search off by one |
| `-s` one sector past the file refused with its message; `-s` equal to the file accepted | the verdict handed S as the file's size |
| the size at the open, over a fake file whose `fstat` after the open answers a size other than its `stat` before: status 1, the open closed, nothing written | the size taken from the `stat` before the open alone, so the writes are sent |
| write order, over a fake file that records writes and flushes: the written set but 0 in ascending runs of at most 128 sectors, a flush, sector 0, a flush; for a cut after every write, sector 0 holds its old bytes until the last write | writing in sector order, so a cut after the first write leaves the new sector 0; runs of 256 sectors, which the raw file refuses with `einval` |
| `-N`: the two lines, no open; `-C` creates the file at its size; `-C` with `-N` refused | `-N` opening the file for writing |
| erXos's two test images: mounted writable empty with their labels, the tree written, then fsimg's verify passes and its extract gives the tree; `fsck_fat` finds nothing | `first_entries/2` writing entry 1 without its clean bits, so the image mounts read-only `dirty` |
| the FAT server's readers on `abi/formats/fat.txt`: every existing `erx_fat`, `erx_fat_read`, `erx_fat_alloc` and `erx_fat_check` test passes over all four image families; an FSInfo sector whose reserved regions hold nonzero bytes keeps them through an allocation's FSInfo write; decoding and encoding random 512-byte sectors gives their bytes | FAT32's `fsinfo` field declared at offset 50, so every FAT32 mount loses its FSInfo; FSInfo's 480-byte region declared as padding, so the update zeroes it |

### Property test

Random kept options and sizes from 1 sector to 2^32 - 1, chosen evenly
on a log scale, through `plan/2`. Each run is either refused or
satisfies all of these: no reader reads outside the written set (a read
there raises); decoding the boot sector and encoding it again gives the
same bytes; the written set lies within the file; the data area starts
on a multiple of C unless `-r` was given; and, for sizes up to 256 MiB,
`erx_fat_check:check/2`, which reads FAT entry 0 and the FSInfo sector
that the verdict's readers do not judge, finds nothing. A run is bounded
by its own deadline. Seeded fault: `first_entries/2` writing entry 0
without the media byte, which the verdict accepts and the checker
reports. This is a property test rather than a fuzz target, since
nothing the formatter reads is untrusted.

### Second opinions

Every golden case's image, written by erXos's host build, is also
checked by tools that share no code with erXos:

* fsimg's verify, on every host;
* macOS's `fsck_msdos -n`, on macOS hosts at the milestone gate, with
  the macOS version recorded. It checks a regular file as it is (macOS
  27.0.1);
* FreeBSD's `fsck_msdosfs -n` in the oracle guest at the milestone gate,
  each image attached as a disk of its own, which must exit 0.

macOS's own `newfs_msdos` has no `-C` and no `-T`, so its bytes are not
compared. At the milestone gate it formats files the harness creates
(FAT16 and FAT32, with `-c` given), and `erx_fat` must admit each image
and `fsck_fat` find nothing. Its defaults are its own and are recorded,
not matched. Seeded fault for the second opinions: sector 2 written
unsigned, so `fsck_msdosfs` reports `Invalid signature in fsinfo block`;
on the host the same fault fails the signature test.

### QEMU case

In the `usb` suite:

* A blank 40 MiB stick lists `data` and an `s1` of unknown format.
  `newfs_msdos -F 32 -c 1 -L ERXOS -T 315532800 /media/raw/disk0/data`
  prints the two lines the golden gives and exits 0. Afterwards `status`
  shows `s1 fat` labelled `ERXOS`, mounted `rw`, and the stick, ejected
  and read on the host, matches the golden over its first extent sectors
  as the host test compares them. Put back, it takes a file, written,
  synced and ejected, which reads back on the host, and it passes fsimg's
  verify. On a macOS host, whether macOS mounts the stick's image, which
  has no table, is recorded beside the run.
* An MBR stick whose `s1` is FAT16: `newfs_msdos -F 16 -c 1
  /media/raw/disk0/s1.data` leaves sector 0 unchanged, and `s1` mounts
  empty and writable.

Seeded faults: the hand-back skipped, so the medium stays `medium raw`;
`s1.data`'s placement ignored, so sector 0's table is overwritten and
its hash differs.

## Alternatives considered

**FreeBSD's default backup boot sector at 2.** It gives FreeBSD's bytes
for every default FAT32 command and leaves every sector a reader checks
signed. It loses to the specification: systems that cannot read sector
0 look for the backup at 6, and the specification recommends no other
value. Comparing with FreeBSD's `-k 6` keeps the byte comparison exact,
with two known differences.

**Correcting FreeBSD's arithmetic where it writes a wrong volume.**
Enlarging the FAT, or cutting the volume, where FreeBSD's FAT is too
small or its type contradicts its count, would format every size. It
loses: those bytes would have no oracle, each correction is a branch of
arithmetic of erXos's own to specify and test, and the sizes are rare
(about 1% with one-sector clusters, far fewer with the defaults).

**Stating the formatter's own rules instead of asking the readers.**
Checks in `erx_fat_format` for the FAT's size, the type's limits, the
ownership check's bound and the probe's signatures would repeat rules
the readers already hold, and each change to a reader would have to be
copied. It loses to the verdict, which is the readers' code.

**Zeroing a fixed region, such as the first MiB, instead of the probe's
sectors.** It would also clear stale signatures, with a size nobody
derived; a probe that reads further would make it wrong without a
failing test. The probe's own list is exact.

**Picking FAT16 where FreeBSD would choose FAT12.** See [Where FreeBSD
would choose FAT12](#where-freebsd-would-choose-fat12).

**FreeBSD's C as a native program.** It would match FreeBSD
automatically, defects included. It loses: it would need disk `ioctl`s
that erXos's POSIX layer does not offer, it would share no structure
layout or rule with the FAT server, and it would bring the FAT12,
floppy, geometry and bootstrap paths that nothing on erXos needs.

**`newfs_fat`, to match `fsck_fat`.** `fsck_fat` took erXos's type name
because it drops options and changes how it asks. `newfs_msdos` keeps
FreeBSD's command line and FreeBSD's arithmetic, so it keeps the name a
FreeBSD user types.

**The formatter replacing fsimg as the test images' writer.** One
formatter of ours would make fsimg only an oracle. Images from both
writers test more: each writer's output is read by the other's checker,
and the FAT server's write path fills erXos's images, so both writers'
defects show up.

## Open decisions

1. **Volumes above the ownership check's bound.** A FAT32 volume of more
   than 4,194,304 clusters, which the defaults give above 128 GiB, mounts
   only read-only on erXos. This design refuses it and tells the user to
   give `-s`. The alternative writes it with a warning that erXos mounts
   it read-only, for a card used only in cameras and other systems.
   Recommendation: refuse, as NM-R3 states. Raising the bound is the FAT
   server's question, and the formatter follows a raised bound without
   an edit.
2. **Sector 8.** This design signs sector 8 as well as sector 2, because
   the specification makes the backup a copy of all three boot-record
   sectors. Leaving it zero, as FreeBSD's `-k 6` does, would make sector
   2 the only difference from FreeBSD's bytes. Recommendation: sign it.

## References

* [design-drives.md](design-drives.md): raw sectors, the table, the
  probe, the writable rule.
* [design-storage.md](design-storage.md#removable-media-fat): the FAT
  server.
* [design-fsck-fat.md](design-fsck-fat.md): `fsck_fat`, the oracle guest
  runs, the FSInfo departure.
* [design-abi.md](design-abi.md#packed-layouts): packed layouts.
* [design-shell.md](design-shell.md): Erlang commands, the FreeBSD 15.1
  oracle guest.
* erXos sources read: `erlang/apps/erx_fat/src/erx_fat.erl`,
  `erx_fat_read.erl`, `erx_fat_alloc.erl`, `erx_fat_check.erl`,
  `erx_fat_entry.erl`; `erlang/apps/erx_media/src/erx_media_probe.erl`,
  `erx_media_table.erl`, `erx_media_volume.erl`, `erx_media_raw.erl`,
  `erx_media_raw_tree.erl`; `abi/formats/probe.txt`;
  `erlang/apps/erx_files/src/erx_fs.erl`;
  `erlang/apps/erx_shell/src/erx_cmd.erl`;
  `tools/lib/erx/abi_emit_packed.rb`, `tools/lib/erx/release_files.rb`;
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
* The sizes cited in [The problem](#the-problem) come from replaying
  `mkfs_msdos.c:457-603` by hand in a scratch script, not from running
  FreeBSD; the goldens record FreeBSD's own answers for each of them.
* Microsoft, "FAT32 File System Specification, FAT: General Overview of
  On-Disk Format", version 1.03, 6 December 2000 (`fatgen103.doc`,
  SHA-256
  `b17d66c796d9cd3070adf4ccbc00add5a8b6b6f5491fe8ea949df778fce60172`):
  the parameter block, `BPB_SecPerClus`, `BPB_FSInfo`, `BPB_BkBootSec`,
  `BPB_Media`, the FSInfo structure, the backup boot record, and FAT
  entries 0 and 1.
* fsimg `specs/design-fat-writer.md`, at commit
  `b6c1ea25719de5cb47c686261ecd77bd711ad50f`: its FAT32 reserved-region
  layout.
* macOS's `/sbin/newfs_msdos` usage message on the development host:
  no `-C`, `-T` or `-@`.
