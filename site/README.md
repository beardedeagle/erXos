# erXos website

The landing page for erXos: one static page in plain HTML and CSS, with
one script, `terminal.js`, that boots erXos in the visitor's browser.

## Building and viewing it

The page runs erXos under [v64](https://github.com/speedyHKjournalist/v64),
an emulator of an AArch64 virt machine compiled to WebAssembly. erXos uses
v64 unmodified, so it stays outside the tree: `deps.lock` pins its commit,
and Closure Compiler, which its JavaScript build needs. None of the built
files (v64's `libv86.mjs` and `v86-arm64.wasm`, the compressed boot image,
the Raspberry Pi 4's card) is checked in. `tools/build_site.rb` builds v64
and assembles it with the page, the image and the card into `build/site/`,
so a build needs a packed card first (`make pack PLATFORM=raspi4b`) from a
tree with no changes (no modified tracked file and no untracked file that
git does not ignore), and `--source` that card's commit when `HEAD` has
moved since. A local preview that needs no card is built with `--no-card`:

```
tools/erx fetch
ruby tools/build_site.rb [--image IMAGE] [--card CARD] [--serve 8000]
ruby tools/build_site.rb --no-card [--image IMAGE] [--serve 8000]
```

* Building v64 copies the fetched tree, after checking its download
  record against `deps.lock`, to a fresh `build/site-v64/`, and runs
  `npm ci --ignore-scripts` (its build tools, from its
  `package-lock.json`, without their install scripts) and its own
  Makefile for `build/libv86.mjs` and `build/v86-arm64.wasm` there, each
  under a deadline with its output in `build/logs/`. It needs Node with
  npm, clang with the wasm32 target, Rust with the
  `wasm32-unknown-unknown` target, and Java. `npm ci` fetches from the
  npm registry: the site build alone is exempt from the rule that npm
  packages install through the fetch step against the lockfile, because v64 pins its
  tools with its own lockfile and nothing it fetches reaches an erXos
  image. `--v64 DIR` instead takes a tree an earlier run built, such as
  `build/site-v64`, and builds nothing.
* xterm.js, the console's terminal, is the npm package `@xterm/xterm`,
  pinned with its integrity hash in `site/pnpm-lock.yaml`; `tools/erx fetch`
  installs it into `build/site-modules/`, and the build refuses one installed
  for other package files. Its `lib/xterm.js` and `css/xterm.css` are
  published under `xterm/` by their digests, with its MIT `LICENSE` beside
  them as `xterm/LICENSE.txt`.
* The license notices of what the two files contain ship beside them in
  `v64/`: v64's `LICENSE` (BSD-2-Clause) and `LICENSE.MIT`, published with a
  `.txt` suffix so a static host serves them as text; `NOTICES.txt`,
  every copyright block of the third-party C compiled into the core
  (Berkeley SoftFloat, BSD-3-Clause, and zstd, BSD-3-Clause, with zstd's
  license text from `otp/erts/emulator/zstd/LICENSE`, which zstd's
  headers refer to); and `COPYRIGHT-rust-library.html`, the Rust
  toolchain's notices for the standard library the core links. The
  build scans the sources v64's Makefile compiles and fails on one that
  states a license `Erx::SiteV64` does not list, so a new third-party
  input cannot ship without its notice.
* `--image` is the erXos boot image, by default
  `build/production-image/site/image.boot`. It is stored
  gzip-compressed as `image-<digest>.boot.gz`, which is also the page's
  QEMU virt download, with the QEMU command line that boots it: QEMU's
  `-kernel` takes the compressed file as it is. The site's image is built
  with `tools/erx boot --without-web`, which builds it into that directory
  from the website's own system manifest and boots it once on the terminal
  (quit QEMU with Ctrl-A then X). That manifest is made from the
  development manifest,
  [`config/manifest/development.txt`](../config/manifest/development.txt) followed by
  [`config/manifest/qemu-virt-development.txt`](../config/manifest/qemu-virt-development.txt),
  at each build: it leaves out the domains that
  [`config/platforms/qemu-virt.json`](../config/platforms/qemu-virt.json)'s
  `site_leaves_out` names, the web domain, which only the host link serves,
  and the display domain, which has no gpu on the page, each of which would
  cost boot time, and gives back the room they took
  ([docs/design-fiasco.md](../docs/design-fiasco.md), "The Phase 1
  manifest check"). The image's build runs the same manifest check over it
  as over the development manifest, so the check proves what the site
  ships, and a change to the development manifest reaches the site's at
  once. The site's manifest also gives each domain 600 s to report ready
  instead of 60 (`Machine.site` in `tools/lib/erx/production_image.rb`, beside its RAM),
  since the emulator boots domains far slower than QEMU: on a phone, and
  anywhere with v64's JIT turned off (`?jit=0`), the 60 s default is too
  short. The development image of a plain
  `tools/erx boot` builds into `build/production-image/interactive/`, so
  it never replaces the website's.
* `--image-record` is the image's build record, by default the image's
  path with `.receipt.json` added, which `tools/erx boot --without-web`
  alone writes beside `image.boot` (`Erx::ImageRecord`), and only when the
  tree did not move during the build, so no other image (a development
  image, a test image, one with a login key) can be published. It names the image's SHA-256, the
  full commit it was built from and whether the tree had changes, the
  image's build facts, which `uname` shows on its machine, and the
  packages it carries. The build refuses an image with no record, or whose
  record names another SHA-256, a commit other than `--source`'s, a tree
  with changes, the configuration of a local test image
  (`qemu-virt/development-local`, which `tools/erx pack --app X --local`
  builds) or any package, with a card or without. The record is not
  signed: it keeps a local test image, which may carry a GPL package, off
  the page by mistake, and whoever publishes the page is trusted not to
  forge one.
* The machine's disk is made by the build, not taken: a boot medium laid
  out by `abi/medium.txt` with the data partition at its minimum length
  and every window blank but for the first boot's marks, the fresh sector
  and the partition stamps (`Erx::Site.fresh_medium`), attached where the
  QEMU harness attaches its guest's disk, so the guest's first boot formats
  `/data`. The medium
  is 718 MiB, since the layout fixes where the data partition starts, but
  only its partition table's five records and the marks
  hold bytes, so it is published as `disk-<digest>.bin`, those bytes, and
  `boot.json` lists the extents they fill.
* `--card CARD` is the Raspberry Pi 4's card, by default
  `build/production-image/raspi4b/sdcard.img`, which
  `make pack PLATFORM=raspi4b` builds, and `--card-record` its build
  record, by default the card's path with `.receipt.json` added. The page
  offers the card in its Downloads section as `sdcard-<digest>.img.xz`,
  with the download's size and SHA-256, the record beside it as
  `sdcard-<digest>.img.receipt.json`, and how to write the card. It is
  xz-compressed as `make pack` compresses it,
  `Erx::BootPartition::XZ_ARGUMENTS` (`-9`, one thread, so the same card
  gives the same bytes on every host): a card is mostly blank, and xz
  makes it less than half the size gzip does. Raspberry Pi Imager writes a `.img.xz` as it is; on macOS, `dd` needs Homebrew's
  `xz` to unpack it. The build runs `xz` from the `PATH`. The record
  names the full erXos commit the card was built from and whether the
  tree had changes. A record that does not name the card's SHA-256, that
  names a commit other than `--source`'s or a tree with changes, or that
  holds an absolute path, which could carry a user's name, is refused
  (`Erx::Site.card_record`); the card's build names each host tool by its
  version line alone, and packing does not refuse a version line that
  names a path, so a self-built tool's card still serves its builder.
  The published record is the one checked, as parsed and re-written.
* `--no-card` builds the page without the Raspberry Pi 4 download: no card
  row in `index.html`, no card entry in `boot.json` and no card files.
  It is for local previews and cannot be combined with `--card` or
  `--card-record`. The publishing workflow (`.github/workflows/site.yml`)
  always passes a card and never `--no-card`, which a test checks, so a
  published page always carries a card.
* `--source REF` is the erXos release tag or full commit the image and
  the card were built from, by default this tree's `HEAD`. Since the
  records name a commit, a tag is refused; the workflow resolves
  its tag to the commit before it builds. The image
  carries Fiasco's GPL-2.0 files and the card those and the
  board's GPL-2.0 device tree, so the page links that source on github.com
  beside each download, and `boot.json` records it. These
  are the images CLAUDE.md lets leave the project, each with its source
  offered. Once the stop of
  [design-debugger.md](../docs/design-debugger.md#decisions) has landed,
  the image and the card are rebuilt and republished without Fiasco's
  kernel debugger and its GPL-2.0 file. The card's device tree ships
  with its source, Linux's GPL-2.0
  text and a notice of erXos's one edit, dated by the commit's date.
* `terminal.js`, `libv86.mjs`, `v86-arm64.wasm`, `xterm.js` and `xterm.css` are published under
  names that carry their digests. `index.html` names the script and
  `boot.json`, which the page fetches past the browser's cache, names
  the image, the disk, v64's two files and xterm.js's two, so after a redeploy a browser never
  pairs one deployment's module with another's core. A browser holding
  a stale `index.html` (GitHub Pages lets it be cached for ten minutes)
  asks for a `terminal.js` the new deployment no longer has, so its Boot
  button stays inert until a reload.
* `--serve PORT` then serves `build/site/` on `127.0.0.1:PORT` until
  interrupted. Any static file server works too; the page needs no
  special headers, because the guest has one core and the page
  decompresses the image itself.

Opening `site/index.html` straight from disk shows the page with the
recorded session; the Boot button needs the built site.

`.github/workflows/site.yml` runs the same steps on GitHub, by hand only,
and publishes `build/site` to GitHub Pages. It does not build the erXos
image or the card, which need the whole erXos toolchain; it downloads a
release's `image.boot` and `sdcard.img.xz`, as `make pack` writes it,
each named by its URL and its own SHA-256 as the workflow's inputs, and their build records,
`image.boot.receipt.json` and `sdcard.img.receipt.json`, by their URLs and
SHA-256s too, and refuses one whose digest differs; each download
is capped in size (the compressed card must stay under 1 GiB). It then
unpacks the card with `xz`, stopping at 4 GiB (`CARD_MAX_BYTES`), so a
hostile file cannot fill the runner's disk. The build step computes the
unpacked card's SHA-256 and refuses a record that does not name it, or does
not name the commit `image_source` resolves to. So `card_xz_sha256` pins the
download and the record pins the card inside it. The image's record is
checked the same, and refused as well for a local test image or a package.
The `image_source` input names the release tag or commit both were built
from; the page links the commit it resolves to. The build compresses the card
again for the page, with the same options every time, so the page's download
does not depend on how the release's `sdcard.img.xz` was compressed.
Runs share one `pages` concurrency group, so two deployments never
overlap; a run waiting there is replaced by a newer dispatch.

To publish: in the repository settings, set Pages to deploy from GitHub
Actions. Attach to a release an `image.boot` built with
`tools/erx boot --without-web` from a commit with no changes, its
`image.boot.receipt.json`, and, from the same commit, the card that
`make pack PLATFORM=raspi4b` builds, compressed, and its record. The card
carries Doom, so run `tools/erx fetch --example doom` first, with the
`examples/doom/doom` submodule checked out at its gitlink:

```
xz --keep --check=crc64 -9 --threads=1 build/production-image/raspi4b/sdcard.img
sha256sum build/production-image/raspi4b/sdcard.img.xz
```

The assets are `image.boot`, `image.boot.receipt.json`, `sdcard.img.xz` and
`sdcard.img.receipt.json`;
the card is uploaded only compressed. Then run the `site` workflow with the
assets' URLs and SHA-256s. `card_xz_sha256` is the `sdcard.img.xz` file's, not
the card's (the record holds that one):

```
gh workflow run site.yml -f image_url=URL -f image_sha256=DIGEST -f image_source=TAG \
  -f image_record_url=URL -f image_record_sha256=DIGEST \
  -f card_xz_url=URL -f card_xz_sha256=DIGEST -f card_record_url=URL -f card_record_sha256=DIGEST
```

`ruby test/host/site_test.rb` tests the build step.

## Files

* `index.html` is the page. Its sections, in order: the hero (logo, the
  question and a short lede beside the console window), the idea and
  goals, the four principles, the architecture with a layer sketch, the
  current status, correctness and testing, and "Try it" (what the console
  runs and what to type, beside the status-light panel and a short spec
  list). The logo is
  inlined as an SVG path taken from `erxos-logo.svg` at the top of the
  tree, filled with `currentColor` so it follows light and dark themes.
* `style.css` holds every style. Colours are tokens on `:root`, redefined
  for dark mode. The status lights are CSS only; their blinking and the
  progress bar's easing stop under `prefers-reduced-motion`.
* `favicon.svg` is the tab icon: the orange square of the header bar's
  mark on the page's ink.
* `kiosk.png` and `doom.png` are the Apps section's screenshots, taken on
  QEMU `virt` at 1280x800. Doom's shows Freedoom's graphics, BSD-3-Clause.
* `terminal.js` runs the console window (below).

The text follows the README's "Current status". When that section
changes, update the Status section here to match; claim nothing the
README does not.

## Fonts

Loaded at run time from Google Fonts:

| Font | Use | License |
| --- | --- | --- |
| Archivo (variable, width and weight axes) | headings (widest cut) and body | SIL Open Font License 1.1 |
| IBM Plex Mono | labels, the layer sketch, the terminal | SIL Open Font License 1.1 |

The page sends no tracking or analytics requests.

## The console window

The console window sits in the hero, above the fold on a desktop screen.
It is drawn as a stylised VT100: a putty case (graphite in the dark
theme), dark glass around the screen, and a chin below the screen with
the name plate, a lamp labelled with the console's state, a readout and
the keys. Only the guest's output appears on the screen. The screen,
`<div id="erx-terminal">`, holds a recorded session in a `<pre>`: that is
what readers without JavaScript see, and what everyone sees before
booting. The hint and the source line are page text below the case.

With JavaScript, `terminal.js` shows a "Boot erXos" key, the download
size and the simulated machine, `ARMv8-A · 1 core · 256 MiB RAM`. On a
click it loads xterm.js (the site's own copy), v64, the image and the disk, showing a
progress bar on the case; checks the image and the disk against
`boot.json`; and boots the image with 256 MiB of guest memory and one
core (`RAM_MIB` and `CPU_CORES`, the one place to change each, from which
the readout is built too), v64's page-tier JIT on, the kernel command
line `erx.watchdog=1,120,600` (`CMDLINE`), the disk as its virtio block device and a
virtio network device (below). The machine's serial console is attached
to the terminal, and the status line follows boot milestones in the
serial output. The terminal is 80 columns by 24 rows, the size the guest
takes its serial line to be, since nothing on the line reports the
window's; on a screen too small for that at its font size, it gets a
smaller font rather than fewer rows, so `top` keeps its header. The case's
`data-erx-phase` (booting, live or stopped) colours the lamp and the
status. Reset destroys the machine and boots the same image again without
downloading it. Under reduced motion the cursor and the lamp do not
blink.

The disk lives in the page's memory for the visit. `SparseDisk` holds
only the 64 KiB chunks something wrote and reads every other byte as
zero, so the 718 MiB medium costs a few kilobytes until the guest writes
to it; a visitor who fills `/data` makes the page hold up to its 128 MiB
more. v64 takes it as a disk object of its own (`load`, `get`, `set`)
and writes the guest's writes straight into it; Reset starts the new
machine on the same object, so files written under `/data` survive a
reset or a power cut until the page is closed or reloaded. Nothing
persists across page loads. The disk is the guest's untrusted input, as
any disk is; the page does not parse it, it only places the published
bytes at the extents `boot.json` lists, after checking that they are
whole sectors, in order, apart, within the disk and use the bytes
exactly.

### The network

The machine has a virtio-net device on v64's fake router, its `fetch`
backend (`net_device: { type: "virtio", relay_url: "fetch" }`,
`NET_DEVICE` in `terminal.js`). The router lives in the page: there is
no relay server and no CORS proxy (`cors_proxy` is not set). erXos's own
stack drives the device: the network domain's `erx_net`, through its
`erx_virtio_net` driver, takes a DHCP lease from the router at boot,
as it takes one from QEMU's user network. The site's manifest keeps the
network domain (`site_leaves_out` in `config/platforms/qemu-virt.json`
names only the web and display domains), so, as on QEMU, the system
domain holds neither the device nor the stack. The demo is two shell commands:
`ifconfig`, which shows the interface with the lease's address,
192.168.86.100/24, and `ping 192.168.86.1`, which the router answers.

What the router does, and so what the guest's network can do:

* DHCP: one lease, always 192.168.86.100/24, router and name server
  192.168.86.1.
* ARP: the router answers for every address but 192.168.86.100 to .255,
  so the guest reaches any address through it.
* ICMP: the router answers every echo request itself, to any address
  the guest can reach; nothing is sent further. A ping shows only that
  erXos's stack and driver work, not that a host is reachable.
* DNS: every name's A record is 192.168.87.1; other queries get an
  empty answer.
* HTTP: a TCP connection to port 80, at any address the guest can
  reach, ends in the router; the request on it becomes a `fetch()` by
  the page, to the URL the request's `Host` header and path name,
  upgraded to `https:` when the page is served over HTTPS. That is any
  host: the open Internet, the visitor's LAN, and, for a host named
  `PORT.external`, the visitor's own `http://localhost:PORT`, under the
  browser's limits on pages reaching local addresses. The browser's
  CORS rules apply: the request is sent, but without a proxy its
  response reaches the guest only from a server that allows the page's
  origin by its `Access-Control-Allow-Origin`; otherwise the router
  answers the guest with an error. Cross-origin fetches carry no
  cookies (the default `credentials: "same-origin"`), and same-origin
  ones only the site's own, of which GitHub Pages sets none.
* Nothing else: no other TCP port, no UDP beyond DHCP, DNS, NTP and an
  echo on port 8, no IPv6, and nothing in the page connects to the
  guest.

At boot the guest sends only DHCP and ARP; only what the visitor types
makes it send more. So the network reaches nothing that a script typed
into the visitor's own browser console could not.

v64 has no setting for which virtio-mmio transport a device takes: it
gives each the next one down from the last, the disks first and the
network device after them. erXos's platform record, which the site's
image shares with the QEMU harness (the production image, built from
`config/platforms/qemu-virt.json` and the development manifest), puts the
disk on the last transport, 0x0a003e00, and the network device on the
last of the page below, 0x0a002e00 (interrupt 71), since a 4 KiB page
holds eight transports and is one device's alone
([design-fiasco.md](../docs/design-fiasco.md#device-records)). So `terminal.js` gives
v64 the disk and then seven blank read-only disks of one sector, which
fill the rest of the disk's 4 KiB page and which no erXos driver is
given, and the network device lands on the transport the record names.
`virtio_slots` in `terminal.js` models v64's placement rule, and
`test/site/terminal_test.mjs` checks that it puts the disk and the
network device on the record's transports and interrupts, the network
device on a page of its own, and the blank disks where the record names
no device.

Every file `boot.json` names (the image, the disk, v64's module and
core) must be an http or https URL on the page's own origin, or the boot
fails. The image's and the disk's downloads are bounded by the sizes
`boot.json` gives, which must fit in the guest's memory, and so is the
image's decompression; the disk's capacity is at most 2 GiB. A failure
of any part of the boot stops the downloads still running.

Beside Reset, the fault menu injects a hardware fault into the running
machine, so the visitor sees how erXos handles it. It is a native
`<select>` drawn as a key, grouped Devices, Memory and Machine, and an
Inject key with alert ink. Both are shown with Reset once a machine
exists and are usable only while it runs, once `/data` is mounted or its mount has failed, and
while no fault is in progress. An entry the machine cannot take is
disabled, its reason in its label. Nothing asks for confirmation; after
each fault the status line, a polite live region, says what was done,
with the addresses, the interrupt and the seed. Every fault is made in
v64, through its CPU object (`emulator.v86.cpu`), never by a command typed
into the guest, and reaches only the visitor's own emulator.

| Entry | What v64 is made to do |
| --- | --- |
| Disk controller failure | As Dead disk, then the controller answers again by itself 3 s later in wall time: the window is mapped again with the device as it was, the interrupt follows the device, and the restarted driver resets the device as it starts. The note tells the visitor to watch the storage domain end on the driver's fault, restart, find the controller and mount `/data` again; a second note says when the controller is back. A power cut before then undoes the fault at once. Refused while Hung disk or Interrupt storm holds the interrupt, since the controller's return would let go of it. |
| Dead disk | The disk's virtio-mmio window is unmapped, so the driver's next register access is a synchronous external abort, and its interrupt is raised and held. The storage domain ends on the driver's fault and restarts up to 5 times (its manifest row allows 5 restarts in 600 s), then stays down: `/data` answers an error and the rest of the system keeps running. The note says so. |
| Hung disk | The disk still does its work, but its interrupt never rises: the transport's `update_irq` is shadowed on the instance. |
| Interrupt storm | The disk's interrupt is held asserted whatever the device says. |
| Corrupt disk | 8 bytes, chosen from a seed, are inverted in blocks that hold data (past the first 64 KiB, and not one byte value throughout); the visitor is told to read files. |
| Corrupt RAM | 64 bit positions, chosen from a seed, are flipped in the system domain's program, never in the kernel's memory (below). |
| RAM fail | Disabled: needs a change inside v64, whose bus maps RAM as one region and refuses an MMIO range over it. |
| Power cut | The machine stops at once and powers on again (`restart("power-on")`: RAM cleared, devices reset, the image loaded again). The disk keeps what reached it before the cut, and the faults above are undone first. |
| Clock jump | Disabled: erXos reads the PL031 once, at boot, so moving its offset afterwards changes nothing it reads. The action is written. |
| CPU freeze | The machine stops for 15 s and runs again. v64 stops the machine's clock with the processor, so erXos's own time does not move, and the note says so. |

The disk entries take the machine's first virtio-blk disk on a virtio-mmio
slot (`cpu.virtio_devices`, the list v64's `disk_devices()` reads) and say
"this machine has no disk" when there is none. While the controller is
down or the disk is dead, the disk entries are refused. A fault that
changes a v64 object records its undo, which a power cut runs.

Corrupt RAM aims at the range the page reads from the boot console's
output it already shows: the first 32 KiB of the log, up to the root
task's `manifest` line. The range is the one sigma0's RAM map gives the
root task (owner 4) that is writable and holds the root task's entry
point (`Roottask config ... ip:`), and it must lie in the bootstrapper's
RAM, be whole pages, be at most 64 MiB and overlap none of the
bootstrapper's regions that are not the root task's (the kernel's,
sigma0's). Otherwise the entry is disabled with the parse's reason. The
action also refuses a range outside the RAM the page gave the machine.

A fault that ends the machine reaches the end below. When the machine
powers off by itself, after a crash or a halt typed at the console, the
lamp shows Stopped, the menu and Reset go away, and Boot starts the
machine again from the image in memory, taking the focus if a control that
went away held it.

`terminal.js` runs under Node too, without a page, for its pure parts:
`ruby test/host/site_faults_test.rb` runs `test/site/terminal_test.mjs`,
which checks the boot-log parse against `test/site/fixtures/boot-160m.log`,
a boot on one core and 160 MiB under QEMU's `virt`, and the
disk faults against a stand-in for v64's objects.

Browsers without WebAssembly or `DecompressionStream` keep the recorded
session and say so.

## Open items

* The fault menu is checked under Node against a stand-in for v64, not
  yet in a browser (`TODO.md`, "Planned features").
* The network's placement is checked under Node against v64's rule, and
  no test in the tree boots the site's machine to see its lease
  (`TODO.md`).
