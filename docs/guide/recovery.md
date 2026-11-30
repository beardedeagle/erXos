# Recovering `/data`

`/data` is the data partition: the users' files, the settings, the
installed packages and the SSH host key. When its volume is corrupt the
storage domain refuses to mount it and writes nothing to it, so the files
stay on the medium for a repair and a damaged volume never comes back as
an empty `/data`
([design-storage.md](../design-storage.md#the-first-boot)). This page is
what to do then.

## How it shows

The storage domain's mount fails with `eintegrity` and ends the domain;
the domain service starts it again, at a slow, paced rate once its
restart limit is spent, and each start fails the same way. `dmesg` shows it
ending, and `/data` answers `eio`: programs that read
it, such as `erx_starter` reading `start.conf`, fail with `eio` too. The
rest of the machine runs, and the vault, a separate partition, is not
touched.

If the files matter, stop here: take the medium out and copy the data
partition off it (partition 8 of the card, see
[What is on the card](raspberry-pi-4.md#what-is-on-the-card)) before
anything else.

## Format the data partition: `erx.data=format`

The kernel command line option `erx.data=format` erases `/data` and
starts it again empty. With it, when the file system's first reading of
the data partition, which reads only what the card holds, refuses the
volume as failing its checks, the storage domain formats it, whatever it
holds, and mounts the new volume. Before its first write it prints one line on the console:

```text
storage: data partition does not mount (eintegrity); erx.data=format: formatting it, SIZE MiB, its files are lost
```

Every file on `/data` is lost: the users' files, the settings, the
installed packages and the SSH host key, which the machine then makes
again, so an SSH client warns that the host key changed. Only a volume the
checks refuse is formatted, one that Linux could still mount included,
such as a volume holding an F2FS roll-forward chain. A data partition
that still mounts is not formatted, and neither is one whose mount fails
for another reason: a read the card fails (`eio`), a volume too large
for the storage domain's memory (`enomem`) or a data partition shorter
than the volume on it (`eio`), as a partition table that was edited can
leave it, fails as without the option, and the domain keeps trying at its
paced rate. Nor is one that this first reading accepts and whose mount
then fails a check while it finishes, freeing the files that were
deleted while still open and writing the checkpoint this mount takes:
that work runs over what the storage domain has already changed in its
memory, so its failure may be erXos's bug over files that are still
there, and the mount fails with `eintegrity` as without the option. Copy
the files off the card on another machine that mounts F2FS, such as
Linux, then write the card again from the image
([Write the card](raspberry-pi-4.md#write-the-card)). The vault is never
formatted, and the option changes nothing else on the medium.

When the card cannot be read at all, as when the data partition's first
blocks, which hold its superblocks, fail every read, the option formats
nothing, since nothing says what the partition holds. Copy what you can
off the card, then write the card again from the image
([Write the card](raspberry-pi-4.md#write-the-card)).

The option is read at every boot whose command line carries it. Remove it
once `/data` mounts again, or the next corruption is formatted over
without a stop for a copy.

The option takes exactly `erx.data=format`. Any other value, such as
`erx.data=1`, is refused like any malformed `erx.` word: the boot stops
with the reason that a word of `erx.` is refused.

### On the Raspberry Pi 4

The command line is `cmdline.txt` on the boot partition of the slot that
boots, partition 2 (boot A, the volume `ERXSLOTA`) on a card as it was
written. Put the card in your Mac, open `/Volumes/ERXSLOTA/cmdline.txt` in
an editor, creating it if the card has none, and add the word to its one line, keeping it one line with no
newline at its end, so that `cat` shows, for example, `erx.hostlink=1 erx.data=format`. Eject the card and boot the
board, check that `/data` mounts, then take the word out again the same
way.

### On QEMU

`tools/erx boot --medium FILE --print` prints the plain
`qemu-system-aarch64` command that boots the medium's copy, where the
guest keeps `/data`. Run it with `erx.data=format` added to the words of
its `-append`, once; the next `tools/erx boot` runs without it. A medium
packed again from the tree gets a new copy, with a new `/data`, anyway.

## Who can use it

Whoever writes the kernel command line, the host on QEMU and whoever can
write the card's boot partition on a board, can already write the data
partition itself, so the option gives no one a new power: a release build
accepts it as a development build does. It erases only a volume whose
checks already refuse it.
