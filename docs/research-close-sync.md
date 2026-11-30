# Does close() make a file durable? OS crash or power loss without fsync

Fetched 2026-11-30 on macOS 27.0.1 (Apple Silicon, arm64) with curl 8.7.1 over HTTPS, one file per URL listed under Sources, into `src/` outside the erXos tree. FreeBSD sources came from `raw.githubusercontent.com` at the tag `release/15.1.0`; littlefs from `raw.githubusercontent.com` at the tag `v2.11.3` (commit 6cb4e86540eca0d9ba62500a298385c9d863c8be, the latest release tag on 2026-11-30, from `git ls-remote --tags`); the rest are rendered documentation pages and man pages fetched from the URLs given. Read as data; nothing run.
FreeBSD source is release/15.1.0 (BSD); no GPL/LGPL/CDDL/APSL source was read. Linux and macOS facts come from rendered documentation and man pages only. The littlefs files are in `src/littlefs-v2.11.3/`; their hashes equal those of the earlier files fetched from master.
Line numbers refer to the files in `src/` (file:line); doc pages give the quoted text.

## Short answer
In every system below, close() itself does not make data durable (except littlefs, where close writes the file's data and metadata to storage). A crash after close without fsync loses whatever the OS has not flushed yet, a window of seconds (5 to 30 s typical; QNX Power-Safe up to 10 s).

Replace-by-rename without fsync:
- ext4 adds a special case (`auto_da_alloc`) that forces the new file's data out before the rename is committed; it orders the two and does not promise the rename itself is on disk.
- littlefs makes the rename one atomic commit, and close has already written the data, so write, close, rename is safe.
- QNX Power-Safe has no such guarantee: a snapshot may fall between the steps and leave a half-copied file; the pair is safe only if both land in one snapshot.
- On FreeBSD UFS and ZFS no special case was found in the files read (UFS rename and ZFS ordering were not checked in detail), and none was found for Linux XFS or F2FS in the documents read (F2FS claims beyond the cited lines are unverified).
- macOS: not found in the documents fetched (unverified).

## POSIX
| Question | Answer | Citation |
|---|---|---|
| close syncs? | No promise. Application rationale: "If an application must guarantee that data will not be lost, it is recommended that the application use fsync() or fdatasync() prior to the close operation." | src/posix_close.html text line 190 |
| fsync | "shall request that all data for the open file descriptor ... is to be transferred to the storage device"; if unsupported/incomplete the result is implementation-defined; fsync gives no promise about the name (the directory entry) | src/posix_fsync.html line 40 (the directory-entry point is my reading, not re-checked: unverified) |

## FreeBSD 15.1 (release/15.1.0)
| Question | Answer | Citation |
|---|---|---|
| close, UFS | `ufs_close` only calls `ufs_itimes(vp)` and returns 0: no data, metadata or name flush | src/freebsd_ufs_vnops.c:349-361 |
| close, ZFS | `zfs_close` only drops a sync-open counter when the file was opened O_SYNC; no flush | src/freebsd_zfs_vnops_os.c:249-262 |
| close(2) man page | says nothing about flushing or fsync (no match for fsync, flush or durab) | src/freebsd_close_2.html |
| Syncer delays | `filedelay` 30 s, `dirdelay` 29 s, `metadelay` 28 s, `syncdelay` 30 s, queues `SYNCER_MAXDELAY` 32, one queue processed per second | src/freebsd_vfs_subr.c:295-304, 266-277 |
| Which delay applies | on first dirty buffer: VDIR gets dirdelay, VCHR (device vnode, holds UFS metadata buffers) gets metadelay, everything else filedelay | src/freebsd_vfs_subr.c:3249-3259 |
| Window | file data about 30 s after first dirtying, directory about 29 s, metadata about 28 s; tuning(7): soft updates "could very easily be several seconds (even a minute!) behind on pending write to the physical disk" | src/ufs_tuning.html (text line ~1008) |
| UFS soft updates | keeps the disk consistent after a crash (no fsck-needed corruption), not durable; recent files/names may be missing | src/ufs_tuning.html |
| UFS SU+J | journal shortens fsck only; "the time to recover after a crash" reduced; it does not add durability of unsynced data | src/ffs_tunefs.html (text lines ~1019-1035) |
| ZFS | `zfs_txg_timeout` default 5: "Flush dirty data to disk at least every this many seconds"; synchronous semantics only through fsync / O_SYNC / ZIL | src/zfs_sync.html (zfs-txg-timeout entry) |
| rename-over without fsync | No special case found in the 15.1 files read. Not verified for UFS (ufs_rename not read in detail) or ZFS (ordering across a txg is a ZFS property I did not check in a source) | unverified |

## Linux (documents only)
| Question | Answer | Citation |
|---|---|---|
| close(2) | "A successful close does not guarantee that the data has been successfully saved to disk ... Typically, filesystems do not flush buffers when a file is closed." Use fsync. | src/man7_close.html (text lines 128-133) |
| Flusher defaults | `dirty_expire_centisecs` and `dirty_writeback_centisecs` are documented as tunables; the page I fetched does NOT state their default values (known values 3000 and 500 are from memory: unverified) | src/sysctl_vm.html (text lines 330-359) |
| ext4 | default data=ordered; `commit=` default 5 s: "you will lose as much as the latest 5 seconds of metadata changes"; `auto_da_alloc` (default on, marked (*)) detects replace-via-rename and replace-via-truncate: data blocks are forced out before the rename or truncate is committed in the journal, so the zero-length problem is avoided without fsync | src/ext4_doc.html (text lines 335-346 and 448-458) |
| ext4 name vs data | the rename guarantee is ordering only: the new file's data precedes the rename; there is no promise the rename itself has reached disk | same |
| XFS | docs list `xfssyncd_centisecs` default 3000 (30 s metadata flush interval) and `wsync` (namespace operations synchronous, off by default); no replace-by-rename special case in the page read | src/xfs_doc.html (text lines 334, 432) |
| F2FS | `fsync_mode=posix` default: light fsync; no close flush, no `auto_da_alloc` equivalent in the docs read; checkpoints are the consistency points | src/f2fs_doc.html (text lines 509-520); other claims unverified |
| Window | writeback age/interval defaults: unverified from documents (see above) | |

## macOS (Apple man pages)
| Question | Answer | Citation |
|---|---|---|
| close | the close(2) page I read says nothing about flushing; no durability promise | src/apple_close.html |
| fsync | writes in-core modified buffers to the "permanent storage device", but the drive "may not physically write the data to the platters for quite some time"; `F_FULLFSYNC` "asks the drive to flush all buffered data" | src/apple_fsync.html (text lines 101-121) |
| F_FULLFSYNC support | this older (archive, iPhoneOS) fcntl page says it is implemented on HFS, FAT and UDF; APFS not listed there, so APFS behaviour is unverified from this page | src/apple_fcntl.html (text line 168-172) |
| APFS delay window, rename-over special case | not found in documents fetched: unverified | |

## QNX
| Question | Answer | Citation |
|---|---|---|
| Power-Safe (fs-qnx6) | copy-on-write; snapshots "every 10 seconds, or as specified by the snapshot option", and on `sync()` (whole file system) or `fsync()` (one file); after power loss the file system is restored to the most recent snapshot | src/qnx_perf.html (text lines 174-178, 218-222); src/qnx_fsqnx6.html (text lines 74-78) |
| close | no snapshot at close is documented; so close alone makes nothing durable; window up to 10 s | same |
| rename-over | docs say the file system "has no concept" that open/write/close is one operation; a snapshot may fall between steps, so a crash can leave a half-copied file; QNX suggests disabling snapshots around the operation. A snapshot is always a consistent point, so a replace-by-rename pair lands wholly or not at all only if both fall in one snapshot | src/qnx_perf.html (text lines 218-228) |
| QNX4 file system | not fetched; unverified | |

## littlefs
| Question | Answer | Citation |
|---|---|---|
| close | `lfs_file_close`: "Any pending writes are written out to storage as though sync had been called"; README: "file updates are not actually committed to the filesystem until sync or close is called on the file" | src/littlefs-v2.11.3/lfs.h:596-599; src/littlefs-v2.11.3/README.md:113-114; src/littlefs-v2.11.3/lfs.c:6187 |
| sync | `lfs_file_sync` writes pending data and the file's metadata commit | src/littlefs-v2.11.3/lfs.h:604-608 |
| window | no background delay: unsynced data is whatever is still in the open file's cache (lost on power loss before close/sync) | src/littlefs-v2.11.3/README.md:113-114 |
| rename-over | "All POSIX operations, such as remove and rename, are atomic, even in event of power-loss"; after a successful close the rename is a single atomic metadata commit, so write, close, rename is safe | src/littlefs-v2.11.3/README.md:112-114 |

## NFS close-to-open
| Question | Answer | Citation |
|---|---|---|
| Client flush on close | NFSv4 (RFC 7530): "modified data must be flushed to the server before closing a file OPENed for write", and committed to stable storage at the server before CLOSE is requested | src/rfc7530.txt:8240-8252 |
| Linux client | `cto` is the default, "close-to-open cache coherence"; the section describes flush on close and revalidate on open | src/man7_nfs5.html (text lines 651-655, 1070-1090) |
| What survives a client crash after close | data on the server stable storage (per RFC); a client crash before close loses unflushed data. A server crash after CLOSE: data already stable by the RFC rule | RFC 7530 as above |
| Caveat | `nocto` turns it off; NFSv3 stable-storage commit on close is by COMMIT: not checked | unverified |

## Unverified / not obtained
- Linux `dirty_expire_centisecs` (3000) and `dirty_writeback_centisecs` (500) defaults: kernel.org page fetched gives no default.
- Whether UFS or ZFS has a rename-over special case.
- APFS close/fsync/F_FULLFSYNC behavior: only older HFS-era Apple pages read.
- QNX4 file system, and QNX Power-Safe `close()` detail (only inferred from absence).
- F2FS close/rename-over behavior, XFS rename special case.

## Sources
| File | URL | SHA-256 |
|---|---|---|
| src/freebsd_vfs_subr.c | https://raw.githubusercontent.com/freebsd/freebsd-src/release/15.1.0/sys/kern/vfs_subr.c | 94d951919b0f25a3d7fecaad4e908d8ec7a65a3c778d0ead26c936b3e4155713 |
| src/freebsd_vfs_syscalls.c | https://raw.githubusercontent.com/freebsd/freebsd-src/release/15.1.0/sys/kern/vfs_syscalls.c | 3d9650e62f9da3d066ab6f5217c3a77562d66ab84854670e148c3aa852241a29 |
| src/freebsd_ufs_vnops.c | https://raw.githubusercontent.com/freebsd/freebsd-src/release/15.1.0/sys/ufs/ufs/ufs_vnops.c | 54432119c274f8099479531eb255c779dc5117f6ee235ff2c81753e59a4200a8 |
| src/freebsd_zfs_vnops_os.c | https://raw.githubusercontent.com/freebsd/freebsd-src/release/15.1.0/sys/contrib/openzfs/module/os/freebsd/zfs/zfs_vnops_os.c | d1b8d8cbbb3058a0b45cf81d163827ba180f09cc1b16f9aabb8b115ac3d7e98a |
| src/freebsd_close_2.html | https://man.freebsd.org/cgi/man.cgi?query=close&sektion=2&format=html | bcc301031f13558febc427f74a5fe21c3e43592463bdfb8fc0d49a5fb6f7423a |
| src/ufs_tuning.html | https://man.freebsd.org/cgi/man.cgi?query=tuning&sektion=7&format=html | fda659cf73a06d93641f57bf8414273dd23260a72c1b3f239400e100ebacb54d |
| src/ffs_tunefs.html | https://man.freebsd.org/cgi/man.cgi?query=tunefs&sektion=8&format=html | c5fd12cd4370132a80c43f8321e23cd67a8f57c989fb3407951868daf25ba7ad |
| src/zfs_sync.html | https://openzfs.github.io/openzfs-docs/Performance%20and%20Tuning/Module%20Parameters.html | 6ed56ed61d1022c70dc5851d45b21b21d36f5e4375d3b6ebfefde29b4fc2e9ff |
| src/man7_close.html | https://man7.org/linux/man-pages/man2/close.2.html | 20eea30e262be7d46294160b5ddbc90048e8185a4766276b15119365207d64c3 |
| src/man7_fsync.html | https://man7.org/linux/man-pages/man2/fsync.2.html | f0a986d21500222ecb69580fc7a910f346c6b1ff1005ca515501fb05bb5d91f5 |
| src/ext4_doc.html | https://docs.kernel.org/admin-guide/ext4.html | 9edb58a7617f8630719203b7e5246b3e6513b5131e3edf54d3503ad56d41dc39 |
| src/sysctl_vm.html | https://docs.kernel.org/admin-guide/sysctl/vm.html | 9d20c2f4419e6bc08fae12cae6f81ca0a03c0d21f875a6bdaf00a505d3ea054d |
| src/f2fs_doc.html | https://docs.kernel.org/filesystems/f2fs.html | d75a31408546e58cd8188d54fd8edc09101b7f26186f1f20c8920508c2aab4c6 |
| src/xfs_doc.html | https://docs.kernel.org/admin-guide/xfs.html | ea1afb6a0ff4df7365ce442b2c06fb3f2d9785a581d55c56c1e901ae45c287e8 |
| src/apple_fsync.html | https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/fsync.2.html | 6f2812ad0289bff54203ea3912be236d48f3aaf87db41bb3afe5af85aa7fd1f7 |
| src/apple_fcntl.html | https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/fcntl.2.html | 7c307662cd92f2abbbcd47aa9a036e3d9d9ec88bbc9b177643dc331fd99d8577 |
| src/apple_close.html | https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/close.2.html | c031af9b25d8eb579911b7ef16362717e43d050f398e98a683f15cf95085c4a1 |
| src/qnx_perf.html | https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.sys_arch/topic/fsys_QNX6_performance.html | 0de07823b0c893e073f711cfb5b38939fa8ff4b70243a134447df65e0f446e08 |
| src/qnx_fsqnx6.html | https://www.qnx.com/developers/docs/6.5.0SP1.update/com.qnx.doc.neutrino_utilities/f/fs-qnx6.so.html | 61b810866c7fe8789dd707108725f7e7bd48d0047b1590cfec0b23203419091d |
| src/littlefs-v2.11.3/README.md | https://raw.githubusercontent.com/littlefs-project/littlefs/v2.11.3/README.md | 567ca1c81fa0fde6cc4230f010678fca4a0794ce9572d803dbbe2a1948bf2ac5 |
| src/littlefs-v2.11.3/lfs.h | https://raw.githubusercontent.com/littlefs-project/littlefs/v2.11.3/lfs.h | b1befd7288d08815accc8f9af744c55686c0b9e3ac0061c32ceee38a1b3eb96d |
| src/littlefs-v2.11.3/lfs.c | https://raw.githubusercontent.com/littlefs-project/littlefs/v2.11.3/lfs.c | a36d6a095785ddea9571d541d68d3e4ef01d5b255a99d17d3f07fb6ea60ea132 |
| src/rfc7530.txt | https://www.rfc-editor.org/rfc/rfc7530.txt | 7ed40eee2f8019ccbfa54ff092290775abd8842a5106b9a4b84148067366e54e |
| src/man7_nfs5.html | https://man7.org/linux/man-pages/man5/nfs.5.html | 2b9d9223f2faeadffdc7c50936a7d03ae0a194c25d9fc3d1662d40dd22e534fb |
| src/posix_close.html | https://pubs.opengroup.org/onlinepubs/9799919799/functions/close.html | 612a50079796fc0b1be0c99f1650bb17a99c3f73009bc0ec8fa8df7876d7e8e7 |
| src/posix_fsync.html | https://pubs.opengroup.org/onlinepubs/9799919799/functions/fsync.html | 5c2975abbb2d65fcad92a4da5241f4f4001f0e5d8cf57f752d9486073ca49747 |
