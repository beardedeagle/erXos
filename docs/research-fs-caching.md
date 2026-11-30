# Research: how operating systems cache file-system data and metadata

Point-in-time research record, 2026-11-29. Host: Apple Silicon macOS
development host. Written to re-check the metadata-cache draft on branch
`design-fs-caches` (commit 2e70f5ac6, `erx_blk_cache` in
docs/design-storage.md "The metadata cache") and to inform the planned
file-backed evictable memory object (docs/todo-kernel.md:705). It records
facts with citations and the questions they raise. It makes no design
decision.

## Sources and clean room

Every source file was fetched over HTTPS into
`/Users/stas/erxos-scratch/sources-fscache-research-2026-11-29/`. The
URL, version and SHA-256 of each file are in `FETCHED.md` there. Sources
were read as data and nothing in them was run. PDFs and HTML pages were
converted to text with `pdftotext` and `textutil` for reading. Paper line numbers refer to the `.txt` files beside each PDF: ARC, 2Q, CLOCK-Pro and soft updates were converted with `pdftotext -layout`; Sprite, AFS and Mach without it; UBC citations refer to `papers/ubc-freenix2000.plain.txt` (no `-layout`, blank lines removed).

| System | Version | Files read |
|---|---|---|
| FreeBSD | tag release/15.1.0, commit 96841ea08dcf | sys/kern/vfs_bio.c, vfs_cache.c, vfs_cluster.c; sys/vm/vnode_pager.c, vm_object.c, vm_pageout.c; sys/fs/msdosfs/msdosfs_fat.c, fat.h, denode.h; sys/fs/p9fs/p9fs_vnops.c; sys/fs/fuse/fuse_io.c; sys/ufs/ffs/ffs_softdep.c (not read in depth); sys/sys/buf.h; share/man/man9/buf.9 |
| NetBSD | github.com/NetBSD/src commit b9cf343ff191 (HEAD on 2026-11-29; no release tag found in the mirror) | sys/uvm/uvm_vnode.c, uvm_pdpolicy_clock.c, uvm_pdpolicy_clockpro.c, uvm_page_status.c; sys/miscfs/genfs/genfs_io.c; sys/kern/vfs_bio.c, vfs_cache.c |
| OpenBSD | github.com/openbsd/src commit 37a11bff7e0d (HEAD on 2026-11-29) | sys/kern/vfs_bio.c, vfs_biomem.c; sys/uvm/uvm_vnode.c |
| Haiku (MIT) | github.com/haiku/haiku commit c796936cdd46 (HEAD on 2026-11-29) | src/system/kernel/cache/block_cache.cpp, file_cache.cpp, vnode_store.cpp; src/system/kernel/fs/EntryCache.cpp |
| Plan 9 4th edition (MIT) | github.com/plan9foundation/plan9 commit ed1a9c21e329 | sys/src/9/port/cache.c; sys/src/cmd/cfs/cfs.c, bcache.c; sys/src/cmd/fossil/cache.c; sys/src/cmd/venti/srv/dcache.c; sys/man/2/bind, 4/cfs, 4/fossil, 8/venti |
| QNX | QNX SDP 7.1 documentation, io-blk.so page | qnx.com/developers/docs/7.1/com.qnx.doc.neutrino.utilities/topic/i/io-blk.so.html |
| OpenZFS (docs only, CDDL code not read) | openzfs.github.io docs, "Module Parameters" page, fetched 2026-11-29 | ARC parameters |
| Linux (LWN only, no source) | LWN articles 495543 (2012, workingset), 851184 (2021, multi-generational LRU), 849538 (2021, folios), 419811 (2010, RCU-walk dcache) | |
| Papers | see below | ARC (Megiddo, Modha, FAST 2003); 2Q (Johnson, Shasha, VLDB 1994); CLOCK-Pro (Jiang, Chen, Zhang, USENIX ATC 2005); UBC (Silvers, FREENIX 2000); soft updates (McKusick, Ganger, USENIX 1999); Sprite caching (Nelson, Welch, Ousterhout, TOCS 1988); AFS (Howard et al., TOCS 1988); Mach VM (Rashid et al., ASPLOS 1987) |

Paper URLs: usenix.org/legacy/events/fast03/tech/full_papers/megiddo/megiddo.pdf;
vldb.org/conf/1994/P439.PDF;
usenix.org/legacy/event/usenix05/tech/general/full_papers/jiang/jiang.pdf;
usenix.org/legacy/event/usenix2000/freenix/full_papers/silvers/silvers.pdf;
usenix.org/legacy/event/usenix99/full_papers/mckusick/mckusick.pdf;
pdos.csail.mit.edu/archive/6.824-2002/papers/sprite-caching.pdf;
andrew.cmu.edu/course/15-440/assets/READINGS/howard1988-tocs.pdf;
research.cs.wisc.edu/areas/os/Qual/papers/mach-memory.pdf.

Not read, by the clean-room rule: Linux source, OpenZFS source,
Genode, MINIX, illumos, Fuchsia/Zircon, GDB, U-Boot, QEMU. Not covered
for lack of a read source in this task: XNU (no Apple document was
fetched), seL4 or other verified-microkernel file-system caching (no
paper was found and read), LIRS's own paper (described here only through
CLOCK-Pro's section 2.2), Linux buffer heads and per-file-system metadata
caching (no LWN article was read on them). Line numbers below refer to
the fetched files.

## erXos's current model (read for this record)

* File systems are Erlang servers in the storage domain (F2FS for
  `/data`, FAT for removable media, EROFS images read through
  `erx_verity`). Clients reach them over 9P2000.L across domains
  (docs/design-files.md).
* The draft (2e70f5ac6) adds `erx_blk_cache`: one cache per mount,
  a private ETS table of the volume process, keyed by block address,
  holding each block's bytes plus forms decoded from it per kind. The
  volume is its medium's only writer, every write passes the cache, so
  nothing is invalidated. Clean blocks only; dirty state stays in each
  file system's own state. Two classes, metadata and data, each with a
  fixed byte share and its own LRU. Charged to the volume's domain as a
  fixed share; the table dies with the mount, and a new medium is a new
  mount.
* `erx_verity` keeps a per-process cache of checked blocks in the
  process dictionary: two generations of 128 blocks keyed by (image
  reference, source block); a hit in the older generation moves the
  block to the current one; images never change, so nothing is
  invalidated (commit 3fffde8b3, docs/design-storage.md "Reading EROFS
  images" step 4). A shared ETS table was rejected because it needs an
  eviction protocol among the readers and any of them could write into
  it.
* F2FS's volume keeps a block cache that drops its oldest blocks past
  1,024 in arrival order (docs/todo-performance.md:218).
* A file's identity is (server domain, tree, qid path) and its version
  is `data_version`, never reused, so a client may cache a file's bytes
  under them (docs/design-files.md:690-712). A session keeps **file
  objects**: sealed memory objects keyed by identity, version and use
  (`code` or `data`), shared among the session's programs
  (docs/design-programs.md:1193-1230). A server that reports no
  `data_version` gets no caching.
* Shared mappings are the session's own copy, filled when mapped and
  written back page by page; two sessions agree after both wrote back
  and remapped, "as clients of a network file system do"
  (docs/design-files.md:3055-3070).
* The kernel's paged objects are filled whole, sealed, reserved and
  charged at creation: "no overcommit, no eviction, no discardable page"
  (docs/design-kernel.md:6090-6097), and eviction is listed among what
  erXos leaves out against Zircon (docs/design-kernel.md:6402). The
  evictable file-backed object is an open High item that needs a revised
  K6 ("a fault may wait only on a party that already controls the
  faulting space") and a wording that separates guaranteed anonymous
  memory from evictable file memory (docs/todo-kernel.md:705-711).
* CLAUDE.md: every kernel allocation is charged to a budget; a domain's
  budgets are walls whose cap equals their guarantee; beyond its
  guarantee a budget spends only memory its ancestors have not promised.

## FreeBSD

**What is cached.** Three layers, all in the kernel.

1. *Pages by (VM object, page index).* A vnode's file data lives in its
   VM object of type `OBJT_VNODE` (vnode_pager.c:217, 275), whose pages
   are indexed in a radix tree (vm_object.c:215, `vm_radix_init(&object->rtree)`).
   This is the page cache, and it is the file's memory object: `mmap`
   maps these pages, and `read`/`write` reach them through buffers.
2. *Buffers* (`struct buf`), the buffer cache. vfs_bio.c:35 states its
   aim: "a new buffer I/O scheme implementing a coherent VM object and
   buffer cache scheme". A VMIO buffer is a window of VM pages, not a
   copy: "the underlying pages are mapped directly from the buffer cache.
   No data copying occurs in the scheme proper" (buf.9). Buffers can be
   unmapped (no kernel mapping) (`unmapped_buf`, vfs_bio.c:163, 1228).
   A small malloc-backed buffer kind exists for sub-page metadata, capped
   at `hibufspace / 20` because it is "wired permanently"
   (vfs_bio.c:1281-1287).
3. *Decoded metadata*: the name cache (vfs_cache.c), and vnodes with
   their file-system inodes; per-file-system caches such as msdosfs's
   per-denode FAT chain cache (below).

**Data and metadata.** One buffer cache serves both, but it treats them
differently. `getnewbuf` classifies a buffer as metadata when its vnode
is NULL, a system vnode or a character device, that is, the device
vnode through which UFS and msdosfs read metadata by device block
address (vfs_bio.c:3371-3376). Metadata may reserve up to `maxbufspace`,
everything else only up to `hibufspace`: "The differential is required
to ensure that metadata deadlocks don't occur" (vfs_bio.c:1250-1263,
`bufspace_reserve` at 674-690). So file data is cached by (file vnode,
logical block), metadata by (device vnode, device block), in one
mechanism and both on VM pages.

**Unified with VM.** Yes for data: buffers and mappings share the same
pages. Releasing a buffer releases its pages to the page queues
(`vm_page_release_locked`, vfs_bio.c:3054-3072), with `B_NOREUSE`
(from `POSIX_FADV_NOREUSE`) and `B_DIRECT` asking that the pages be
deactivated or freed rather than kept (vfs_bio.c:3103-3118).

**Replacement and scans.** Buffers sit on clean and dirty queues per
buffer domain (`QUEUE_DIRTY`, `QUEUE_CLEAN`, vfs_bio.c:388-389,
1947-1950); the buffer space daemon recycles clean buffers
(`buf_recycle`, 1803). The pages behind them are aged by the page
daemon's active, inactive and laundry queues with an activity count
(vm_pageout.c:832-839, 1288-1350); dirty pages go to the laundry queue
and its thread (977-1064). Scan resistance for data rests on the page
queues and on `NOREUSE`/direct I/O hints, not on a separate policy.

**Memory pressure.** Buffer space is sized at boot from physical memory
(`nbuf`, vfs_bio.c:1112-1135) and divided among buffer domains
(1340-1346); the page cache is not bounded, it is all memory not in
other use. Under a page shortage the page daemon invokes the
`vm_lowmem` event (vm_pageout.c:2092), which subsystems register for.
Accounting is global, not per mount.

**Write-back and ordering.** Dirty buffers are written by `buf_daemon`
between `lodirtybuffers` and `hidirtybuffers` (vfs_bio.c:1293-1304).
UFS orders metadata writes with soft updates: dependency structures
attached to buffers, and blocks whose updates are not yet safe "are
rolled-back before the block is written and rolled-forward afterwards"
(soft updates paper, text lines 128-129, 230-236); `fsync` walks the
dependencies of the file (lines 618-623). So soft updates lives inside
the buffer cache and requires it to hold dirty metadata.

**msdosfs (FAT).** FAT sectors and directory sectors are read with
`bread` on the device vnode (msdosfs_fat.c:207, 512, 594), so they are
metadata buffers. Each denode keeps a FAT chain cache of `FC_SIZE` = 3
entries: the last `pcbmap` result, the last cluster, and one near the
last (denode.h:122-126, 163); `fc_lookup` finds the closest cached
(file cluster, disk cluster) pair at or before the target, and the walk
continues from there (msdosfs_fat.c:263-282); `fc_purge` drops entries at
and beyond a truncation point (289-302). Free space is a bitmap in
memory, `pm_inusemap`, built at mount by `fillinusemap`, which reads the
whole FAT (395-425, 900-930). FAT writes are delayed (`bdwrite`) unless
the mount is synchronous; with mirroring the other FAT copies are
written from the modified buffer, and "the first (or current) FAT last"
(`updatefats`, 310-364).

**Name cache.** Per-component entries keyed by (directory vnode, name)
in a global hash table (vfs_cache.c:95-110), with negative entries and
a lockless lookup path (128-142). File systems opt in by using
`vfs_cache_lookup` and must call `cache_purge` and `cache_vop_*` to
remove stale entries (116-126): invalidation is an enumeration that each
file system maintains.

**9P and FUSE clients.** FreeBSD's p9fs reads and writes go to the
server through a bounce buffer, not through the buffer cache
(p9fs_read, p9fs_vnops.c:1333-1396); its vnode operations table has
`vop_putpages` but no data cache path (2252-2275). On open it reloads
the attributes and invalidates the vnode's cached pages if the file was
modified (`vinvalbuf`, 665-679). Lookups use the name cache but check a
cached entry against the server and purge it if stale (308-340). FUSE
has data cache and write-back cache as per-session options
(fuse_io.c:309-332).

**Criticised.** The name cache's own overview: "This fundamental choice
needs to be revisited"; entries can be purged under memory shortage
while the vnode stays; hard links are not tracked; vnode recycling loses
names "when it perhaps should not"; tmpfs names are duplicated between
the file system and the cache; nullfs cannot take advantage of the
cache (vfs_cache.c:80-93, 180-200). buf(9) calls the byte-granular
valid and dirty ranges "relatively primitive ... hardcoded for use by
NFS". The buffer layer persists as a second structure over the page
cache, which the UBC paper criticised as a translation layer "just as
complicated as the glue in the SunOS design" (UBC text, lines 207-218).

## NetBSD (UBC)

**What is cached.** File data in the page cache by (vnode's UVM object,
offset); metadata in the traditional buffer cache by (device vnode,
block). UBC "store[s] file data in the page cache for both read()/write()
and mmap() accesses", reading it directly into the page cache through
two new vnode operations, `VOP_GETPAGES` and `VOP_PUTPAGES`, with
temporary kernel mappings (`ubc_alloc`/`ubc_release`) for the copy in
`read` and `write` (UBC paper, sections 3; text lines 110-135). The
genfs layer implements getpages/putpages for the file systems
(genfs_io.c).

**Why.** The paper names the problem of separate caches: double
caching ("twice as much memory is used"), copies back and forth, the
possibility of the two copies becoming inconsistent, static sizing that
is "often either too small ... or too large", and the kernel-mapping
limit on cached data (UBC text, lines 67-104).

**Buffer cache for metadata.** Bounded by `bufcache`, a percentage of
RAM, 15 by default, forced into 5 to 95 (vfs_bio.c:186-195, 434-447);
high and low water marks (`bufmem_hiwater`, `bufmem_lowater`, 311-342).
Three free queues: `BQ_LOCKED` ("super-blocks &c"), `BQ_LRU` ("useful
buffers"), `BQ_AGE` ("rubbish") (202-204). The page daemon drains it
under pressure (`buf_drain`, 1609, called at 658 and 1936).

**Page replacement.** The default clock policy keeps anonymous, file and
executable pages within percentage bounds (`s_anonmin`, `s_filemin`,
execmin and max, uvm_pdpolicy_clock.c:143-144, 211-217): file pages are
reclaimed first when they are over their share, so file streaming does
not push out program pages. A CLOCK-Pro policy is also present
(uvm_pdpolicy_clockpro.c:28-33, citing the CLOCK-Pro paper and a
hash approximation of non-resident pages). Which policy a kernel uses is
chosen at build time; the selection was not read (unverified).

**Name cache.** Per-directory index since NetBSD 10.0, "not sensible"
by the comment's own account, replacement apes the VM clock with active
and inactive lists, and any use of an inactive entry reactivates it
(vfs_cache.c:63-80, 140-147, 240-286).

**Criticised.** The paper lists what UBC did not address: layered file
systems' coherence, zero-copy through page loanout, I/O on unmapped
pages (UBC text, lines 375-393).

## OpenBSD

**What is cached.** No unified cache. The buffer cache holds file data
and metadata for `read`/`write`; `mmap` uses UVM vnode objects, whose
pager itself goes through `VOP_READ`/`VOP_WRITE` "because they go
through the buffer cache" (uvm_vnode.c:517-521). Coherence between the
two is by explicit calls such as `uvm_vnp_uncache`, made on truncation,
writes and chmod of text files, with the comment "this function should
DIE once we merge the VM and buffer cache" (uvm_vnode.c:1289-1320).

**Replacement.** A variant of 2Q with hot, cold and warm queues: hot and
warm are each capped at a third of the clean pages and spill into cold;
a cold buffer used again becomes warm. "The objective is to provide scan
resistance by making the long term working set ineligible for immediate
recycling" (vfs_bio.c:1225-1280). It caches the pages themselves on the
cold queue where 2Q keeps only identifiers (1264-1265), and supports a
second-level 2Q cache in high memory.

**Memory pressure.** `bufcachepercent`, 10 by default, 5 to 90
(vfs_bio.c:140-150). The page daemon calls `bufbackoff` "to consume
buffer cache pages rather than scanning" (267-290), and allocations in
DMA-reachable memory back off the cache (vfs_biomem.c:249-273).

## Haiku

**What is cached.** Split like NetBSD: file data in a per-vnode `VMCache`
(`VMVnodeCache`, whose `Read`/`Write` call `vfs_read_pages`/
`vfs_write_pages` and whose `Fault` serves mappings, vnode_store.cpp:73-141),
filled by the file cache, which reserves pages and reads through the
file system's I/O hooks (file_cache.cpp:296-351, 386-420). Metadata is
in a separate block cache per device: `block_cache_create(fd, numBlocks,
blockSize, readOnly)` (block_cache.cpp:3727), fixed block size,
keyed by block number.

**Transactions in the cache.** The block cache knows about journal
transactions: each cached block can carry `original_data` (contents
before the transaction) and `parent_data` (for sub-transactions), and a
block of an ended transaction must be written back before the next one
can take its place (block_cache.cpp:60-115). BFS's journal is built on
this; the cache holds dirty metadata and is part of crash consistency.

**Memory pressure.** No fixed share. A low-resource handler frees unused
blocks by level: a quarter older than 120 s at "note", half older than
10 s at "warning", all but one at "critical" (block_cache.cpp:1874-1904).

**Name cache.** `EntryCache` keeps (directory id, name) to node id,
with negative entries (`missing`), in generations
(EntryCache.cpp:98-141). Whether one exists per mount was not read
(unverified).

**Criticised by itself.** "this is a naive but growing implementation
to test the API: block reading/writing is not at all optimized for
speed, it will just read and write single blocks" (block_cache.cpp:35-37).

## Plan 9

Plan 9 has caches at four places, which makes it the most instructive
case for erXos's client/server split.

1. **Kernel client cache, `mount -C` (`MCACHE`).** "turns on caching for
   files made available by the mount. By default, file contents are
   always retrieved from the server ... The currency of cached data for
   a file is verified at each open(5) of the file from this client
   machine" (bind(2), lines 156-168). Implementation (port/cache.c):
   entries keyed by (qid path, qid type, device), with the qid version
   checked at open; a mismatch discards the file's data (`copen`,
   215-264); directories and append-only files are never cached
   (218-219); at most `NFILE` = 4096 files and only the first `maxcache`
   bytes of each (1 MiB, scaled to 10 or 20 MiB on larger machines,
   "a better algorithm would be nice", 11-13, 105-120). A client's own
   write updates the cache in place and increments the cached version
   (`cwrite`, 560-583): write-through, single client. The cached pages
   live in the kernel's page pool as an `Image` (`fscache`, 58, 131;
   `cachepage`/`lookpage`, 162-168, 428), so they are reclaimed with
   other cached pages.
2. **cfs, a user-level disk cache interposed between kernel and server.**
   "a user-level file server that caches data from remote files onto a
   local disk ... On each open of a file cfs checks the consistency of
   cached information and discards any old information for that file"
   (cfs(4)). It is itself a 9P server, so the cache is a translator in
   the 9P path: one extra hop per message, local disk instead of network.
   Its block cache is a fixed array of buffers in LRU order (bcache.c:6-30).
3. **fossil, the file server's own block cache.** A fixed number of
   blocks, a heap ordered by last use to pick victims (fossil/cache.c:26-55,
   147-219, 298-307), a flush thread and an unlink thread for read-write
   mode (216-219). Write ordering by recorded dependencies:
   `blockDependency(b, bb, ...)` records "that bb must be written out
   before b", with the old score or entry kept for roll back (BList,
   72-90; 997-1028; the copy-on-write ordering at 1371-1389). This is
   soft updates' idea in a user-level server.
4. **venti's three caches.** The lump cache (decoded blocks by score,
   "level-1"), the disk block cache ("level-2", lump data "must be
   extracted" from it), and the index cache ("level-3") (venti(8),
   159-195). The disk cache writes dirty blocks in batches by dirty tag,
   all of one kind before the next ("all DirtyArena blocks are written
   to disk before any of the DirtyArenaCib blocks"), and cached index
   blocks are never marked dirty: index code updates them on disk and
   refreshes cached copies "behind our back" (dcache.c:1-25).

**Costs and round trips.** Without `-C`, every read is a 9P round trip
to the server; with it, a read of a cached range costs none, but every
open costs the walk and open exchange, which is where the version is
checked. Directories are always read from the server.

## QNX Neutrino (documentation)

**Where it sits.** The block cache is in `io-blk.so`, loaded by each
`devb-*` driver process, which also loads the `fs-*` file system modules
(io-blk.so page, line 324). So driver, file systems and cache share one
user-mode server process; a client reaches the cache with one message
to that process per operation.

**What is cached.** A disk buffer cache "used as intermediate storage
for all disk I/O, as well as providing LRU caching for dirty
delayed-write blocks and recently-read blocks" (`cache=`, lines 149-153),
a vnode cache that keeps vnodes after close "making subsequent opens
faster" (`vnode=`, 1024 entries by default, grows to 3 times that,
262-268), a map cache of logical-to-physical block translations (`map=`,
197-199), and name caches that grow on demand to their limits and then
evict LRU (`alloc=cache`, 114-118).

**Policy knobs.** Allocation up front or on demand (114-118); delayed
writes of up to 3 s on fixed media and 1 s on removable media, with a
`postpone` limit for continuously modified blocks on fixed media only
(`delwri=`, 160-162); a commit level from `none` to `high` controlling
how dirty system and user blocks are written (`commit=`, 288); a
`lock` option that treats a removable medium as fixed (312-313); a
per-filesystem `error=mountro` action (290-293). The cache is a fixed
size of the driver process's memory, with global shared memory used on
some ARM platforms to avoid a per-process 32 MB limit (157).

**Not read.** How QNX serves `mmap` of a file on a `devb` file system,
and whether the process manager caches file pages, was not found in the
fetched page (unverified).

## Linux (LWN only)

* The page cache keeps file pages by (file, offset) on the same
  active/inactive lists as anonymous memory; file pages faulted in start
  on the inactive list, so a page read once is evicted quickly and needs
  a second access to become active (LWN 495543, paragraph 2).
* Refault distance ("workingset"): an evicted page leaves a shadow entry
  holding an eviction counter; on refault the distance tells whether the
  page would have stayed with a larger active list, and balances the two
  lists (LWN 495543, paragraphs 5-7). This is the ghost-list idea of ARC
  and 2Q's A1out, kept in the page cache's own index.
* The multi-generational LRU replaces two lists with several generations,
  four on phones to more on servers; pages used since the last scan go
  to the youngest generation (LWN 851184).
* Folios: page-cache units of several pages, handed to file systems that
  declare support (LWN 849538). Relevant to large-file mmap and ML
  weights: the cache's unit need not be 4 KiB.
* The dentry cache is a separate decoded-name cache; its scalability on
  many cores needed RCU path walk (LWN 419811).

## OpenZFS ARC (documentation and the ARC paper)

* ARC (paper): two LRU lists, pages seen once (T1) and at least twice
  (T2), and ghost lists of evicted identifiers (B1, B2) so the directory
  remembers twice the cache size; the split between recency and
  frequency adapts online with "no tunable parameters"; constant time
  per request; "scan-resistant: it allows one-time sequential requests
  to pass through without polluting the cache" (ARC text, lines 50-60,
  125-135, 2414).
* OpenZFS's ARC balances metadata against data adaptively. The manual
  limits (`zfs_arc_meta_limit`, `zfs_arc_meta_min`) were removed in
  v2.2.0 and replaced by `zfs_arc_meta_balance`: a metadata ghost hit
  shifts the target toward metadata, by default with 5 times the weight
  of a data ghost hit (Module Parameters page, lines 4335-4351).
  `zfs_arc_max` reduced below the current size does not shrink the ARC
  "without memory pressure to induce shrinking" (4317).
* Whether ZFS file data caching is separate from the page cache, and the
  resulting mmap double caching, is widely stated but no source read in
  this task supports it (unverified).
* That IBM held a patent on ARC is recalled, not read (unverified). It
  matters only if erXos adopts ARC itself; 2Q, CLOCK-Pro and generation
  schemes do not depend on it.

## Distributed and microkernel caches (papers)

* **Sprite** (TOCS 1988). Clients and servers cache disk blocks in main
  memory. Delayed write: every 30 seconds, dirty blocks not modified in
  the last 30 seconds are written back (text, 297-299). Sequential write
  sharing: the server keeps a version per file, incremented at each open
  for writing; a client compares versions at open and flushes on a
  difference; the server tracks the last writer to fetch dirty data
  (405-420). Concurrent write sharing disables caching for the file
  (114, 395-400). Memory: the file cache and virtual memory each keep a
  pool and negotiate by comparing the ages of their oldest pages
  (632-650). Two problems: double caching (VM bypasses the file cache for
  backing files; code pages loaded from the file cache are given an
  "infinite" age there) and multi-block pages (652-690). They rejected
  mapping all files through VM (it would prevent consistency by refusing
  to cache shared files) and a central memory manager ("the most logical
  way to compute page ages is different for virtual memory than for
  files"), and found VM pages should be favoured under contention
  (690-730).
* **AFS** (TOCS 1988). Whole-file caching on the client's local disk.
  Callbacks: "the server promises to notify it before allowing a
  modification by any other workstation", which "dramatically reduces
  the number of cache validation requests"; a reboot makes every cached
  entry suspect; callback state costs server memory and may be broken to
  reclaim it (text, 795-820).
* **Mach** (ASPLOS 1987). "Physical memory in Mach is treated primarily
  as a cache for the contents of virtual memory objects" (text, 291);
  pages are found by a hash of (memory object, offset) and each page
  belongs to at most one object (324-330); a memory object's contents
  come from a pager that may run in user mode (46, 160-195); unreferenced
  objects can be kept in an object cache at the pager's request
  (349-351); the pager can force cached data written back or destroyed
  (505-509). This is the model for a page cache owned by the kernel and
  filled by a user-mode file server.
* No seL4 or other verified-kernel paper on file-system caching was read
  (gap).

## Replacement policies (papers)

* **2Q** (VLDB 1994): A1in (FIFO of new pages), A1out (identifiers only
  of pages evicted from A1in), Am (LRU of pages referenced again while
  remembered); Kin about 25 % of the page slots and Kout identifiers for
  50 % of the buffer; scan resistant; constant time (text, 160-200).
  OpenBSD's buffer cache is a variant.
* **CLOCK-Pro** (USENIX ATC 2005): brings LIRS's reuse-distance
  principle into CLOCK, with hot and cold pages, a test period for cold
  pages and non-resident cold pages remembered (text, 30-120,
  section 2.2 on LIRS). NetBSD has an implementation.
* **ARC**: above.
* **Generations** (Linux MGLRU, Haiku EntryCache, erXos's `erx_verity`):
  coarse aging by moving a used entry to the youngest generation and
  dropping the oldest generation whole; cheap, no per-access list move.

## Summary table

| System | Data cached by | Metadata cached by | Unified with VM | Owner | Coherence | Scan resistance | Pressure and accounting |
|---|---|---|---|---|---|---|---|
| FreeBSD | (vnode object, page) | (device vnode, block) in the same buffer cache, larger reserve | Yes (VMIO) | kernel | single host; 9P client revalidates at open | page queues, NOREUSE hints | global; `vm_lowmem` |
| NetBSD | (vnode object, offset), UBC | buffer cache, 15 % of RAM | Yes for data | kernel | single host | file/anon/exec shares; CLOCK-Pro option | global; `buf_drain` |
| OpenBSD | buffer cache; UVM object for mmap | buffer cache | No ("should DIE once we merge") | kernel | explicit uncache calls | 2Q | `bufcachepercent`; `bufbackoff` |
| Haiku | per-vnode VMCache | per-device block cache with transactions | Yes for data | kernel | single host | none read for blocks; generations for names | global low-resource levels |
| Plan 9 `-C` | (qid, device), first 1-20 MiB | none (directories never cached) | pages in kernel page pool | client kernel | qid version at open; own writes through | LRU of headers | fixed file count |
| Plan 9 fossil/venti | server block cache; lump cache of decoded blocks | same | No | user-mode server | single writer; dependency-ordered flush | heap by last use | fixed size |
| QNX | io-blk buffer cache | same, plus vnode, map, name caches | not read | user-mode driver/fs process | single server; shorter delay on removable media | LRU | fixed size of that process |
| ZFS (docs) | ARC | ARC, adaptive meta balance | not verified | kernel | single host | ARC ghosts | `zfs_arc_max`, shrink on pressure |
| Linux (LWN) | (file, offset) page cache, folios | separate per-fs and dentry caches | Yes | kernel | single host | inactive-first, refault distance, MGLRU | global, per-cgroup not read |
| Sprite | client and server block caches | same | negotiated pools | client and server kernels | version at open, disable on concurrent sharing | LRU | VM/FS age negotiation |
| AFS | whole files on client disk | same | No | client daemon | callbacks | n/a | disk cache size |
| Mach | (memory object, offset) | n/a | is VM | kernel pages, user pager fills | pager flush/clean requests | VM | global |

## Synthesis: the design dimensions

**1. One cache of blocks by address, or file pages by (file, offset)
plus metadata blocks by address.** Every unified system read here
splits the two: file data by (file, offset) in VM pages, metadata by
device block in a bounded buffer cache (FreeBSD's metadata buffers on
the device vnode, NetBSD's 15 % buffer cache, Haiku's per-device block
cache). Data by device address survives only where there is no VM
integration (OpenBSD, QNX's io-blk, Plan 9's user-level servers). The
reasons given are the UBC paper's: data by address cannot be mapped
without a copy and is double-cached once a mapping exists. The draft's
metadata class matches the common choice (block address, plus decoded
forms, which venti's lump cache, FreeBSD's vnodes and name cache and
QNX's vnode and map caches also keep beside the raw blocks). Its data
class (file data by block address in the server) is the choice the
unified systems moved away from.

**2. Where file data is cached in a client/server system.** Plan 9,
Sprite and AFS cache file data at the client, keyed by file identity and
validated by a version (Plan 9 and Sprite at open, AFS by callback);
QNX caches it in the server process; Mach caches it in the kernel as the
memory object's pages, filled by a user-mode pager. erXos already has
the client-side keys: (domain, tree, qid path, `data_version`) and the
session's file objects. A server-side data cache saves a device read but
not the cross-domain round trip; a client-side cache saves both, and it
is also what a file-backed evictable memory object is.

**3. Unified with the memory object or not.** The planned evictable
object puts the page cache where Mach and UBC put it: in kernel memory
objects whose clean pages can be dropped and refilled by a pager. The
current kernel promises no eviction (design-kernel.md:6097) and K6
forbids faults that wait on another party (todo-kernel.md:705). Sprite's
experience is the warning against two pools without a common view: it
needed an age negotiation between them, and still double-cached.

**4. Single writer and invalidation.** Where one party owns all writes,
caches need no invalidation beyond the write path: FreeBSD and NetBSD
for local file systems, Plan 9's `cwrite` updating its own cache, fossil
and venti, and the draft. Invalidation appears at the client: version at
open (Plan 9, Sprite, FreeBSD p9fs), callbacks (AFS), or no data cache
(FreeBSD p9fs `read`). Name caches are where invalidation is an
enumeration (FreeBSD's `cache_purge` calls that each file system must
make, vfs_cache.c:116-126), which the draft's single-writer construction
avoids for its block forms.

**5. Scan resistance.** Every system read uses something better than a
single LRU for at least one of its caches: 2Q (OpenBSD), CLOCK-Pro and
per-class shares (NetBSD), inactive-first plus refault distance and
generations (Linux), ARC with adaptive meta balance (ZFS), generations
(Haiku names, `erx_verity`). The draft protects metadata from data by
fixed class shares, as NetBSD's file/anon/exec bounds do; OpenZFS
replaced fixed metadata limits by ghost-hit balancing in v2.2.0. Within
the metadata class, a single LRU is still flushed by a one-time walk of
many directories (a `find` or a backup); 2Q or two generations would
keep a hot NAT/SIT or FAT sector across it.

**6. Memory accounting and pressure.** All kernels here treat cache as
reclaimable and shrink it on a global signal (`vm_lowmem`, `buf_drain`,
`bufbackoff`, Haiku's levels). Fixed-size caches appear in user-mode
servers (QNX, fossil, venti, cfs) and in Plan 9's kernel client cache.
No system read charges a file cache to the reading party's own budget
with walls between parties; that is new ground for erXos. The draft's
fixed share is the user-mode-server answer. For the evictable object the
question is the reverse of FreeBSD's: memory a budget holds beyond its
guarantee, reclaimable by whom, and refilled by which pager.

**7. Crash consistency.** Caches that hold dirty metadata are part of
the consistency mechanism: soft updates' rollback in buffers, Haiku's
transactions in the block cache, fossil's recorded dependencies,
venti's ordered dirty tags, msdosfs's mirrored FAT written first copy
last, QNX's delay and commit levels with a shorter delay for removable
media. The draft keeps only clean blocks and leaves ordering to each
file system's own write path, which removes the cache from the
consistency argument entirely; none of the systems read does that for
metadata, so it is a choice to state, not a precedent to cite.

**8. Removable media.** QNX shortens delayed writes on removable media
and can lock the medium; FreeBSD's msdosfs writes through the buffer
cache like any disk. The draft's "a new medium is a new mount, with an
empty cache" needs no invalidation and has no counterpart read here.

**Best in class by property (from what was read):**

* VM unification and the page cache as the file's object: NetBSD UBC
  (design and paper), FreeBSD VMIO; Mach for the user-mode pager model.
* Metadata/data balance: OpenZFS's ghost-weighted meta balance;
  NetBSD's per-class shares as the simple fixed form.
* Scan resistance with low cost: 2Q as in OpenBSD; generations as in
  MGLRU and `erx_verity`.
* Client caching across a 9P-like boundary: Plan 9 `-C` (version at
  open, write-through of own writes, pages in the page pool); AFS
  callbacks when opens are frequent.
* Ordering of dirty metadata in a user-mode server: fossil and venti.
* Decoded metadata beside raw blocks: venti's lump cache, QNX's vnode
  and map caches.

## Questions erXos's design must answer

1. Does the volume process cache file data at all? Every unified system
   caches file data by (file, offset) in memory objects, not by block
   address in the server. If session file objects (and later evictable
   objects) are the data cache, the server's data class may be zero
   share on F2FS as it already is on FAT, and a server data cache would
   double-cache whatever a client maps.
2. Where does the client-side data cache live for `read`/`write`
   (not only `mmap`): the session's file objects, a per-domain cache in
   the 9P client (Plan 9 `-C`), or nowhere (FreeBSD p9fs)? Which consumer
   needs it, given that the cross-domain round trip is the cost it saves?
3. How is a client's cached data validated: `data_version` at open, as
   Plan 9 and Sprite do, or a callback or lease as AFS does? What does a
   long-lived mapping see when another domain writes the file?
4. Is fixed per-class sharing enough, or should the metadata class
   balance against data by ghost hits (OpenZFS v2.2.0 dropped fixed
   limits)? And within the metadata class: LRU, 2Q, or two generations
   as `erx_verity` already uses? One policy module for both caches
   would follow "one source for every fact".
5. Who pays and who reclaims: is a cache a fixed part of a domain's
   guarantee (QNX, fossil), or memory above guarantee that a parent may
   take back (every kernel read here)? For the evictable object: which
   budget is charged for clean pages, who decides to evict them, and
   how does a refault reach the file server without breaking K6?
6. Is the evictable object filled by the storage domain as a Mach-style
   pager, by the session (which already holds file objects), or by the
   kernel from a memory object the server supplies? Each puts the cache
   on a different side of the domain boundary.
7. Should decoded forms (inodes, NAT entries, directory pages, FAT
   chains) be cached separately from the raw blocks they came from, as
   name caches and venti's lump cache are, or only beside them as the
   draft does? FreeBSD keeps both and pays with invalidation calls.
8. Does `erx_verity`'s per-process cache stay separate from the volume
   cache and from file objects, or do all three share one policy and one
   accounting rule? Three caches of the same bytes (verity block, server
   block, client object) is the double-caching UBC removed.
9. Large units: should file objects and the evictable object cache in
   units larger than 4 KiB (folios), given ML weights of gigabytes?
10. Clean-only: is keeping dirty state out of the cache a stated
    trade-off (no write-back from cache, simpler crash argument) that the
    F2FS checkpoint and the FAT batch design accept, given every system
    read here puts dirty metadata in its cache?

## Gaps and unverified points

* XNU, seL4/verified microkernels, LIRS's own paper, Linux buffer heads
  and per-cgroup page cache accounting: not read.
* NetBSD's default page policy selection, Haiku's EntryCache scope, QNX's
  `mmap` path, ZFS's separation from the page cache and the ARC patent:
  unverified.
* NetBSD, OpenBSD and Haiku were pinned at their HEAD commits, since the
  release tags were not found in the GitHub mirrors; a design citing them
  should re-pin at a release.
