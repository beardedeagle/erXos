# virtio-pci: virtio's transport over a PCIe function

This document is erXos's design of virtio over PCI: how a virtio
device that is a PCIe function on QEMU `virt` is found, how the places
of its registers reach its driver when only the PCIe domain may read
configuration space, how the device NIF maps and reaches them, how its
interrupts arrive as MSI-X messages through the platform's MSI frame,
and how the block, network and console drivers run over it beside
virtio-mmio, with their register names and ring calls unchanged. It refines the vendor-specific capabilities and the
MSI-X route that [design-pcie.md](design-pcie.md#the-consumers) leaves
to this design, the device NIF's register model of
[design-runtime.md](design-runtime.md#the-device-nif), and the register
inputs of [design-generation.md](design-generation.md#register-inputs).

Decisions every reader needs:

* **A function's capabilities become regions of its record.** The PCIe
  domain, the only reader of configuration space, decodes the virtio
  structure capabilities of a function of vendor `0x1af4` into four
  **regions** of its layout, `common`, `notify`, `isr` and `device`,
  each a BAR, an offset and a length, the notify region with its
  stride. It reports a function whose region, or whose MSI-X table,
  lies past its BAR's hardware size or over another of them as
  `malformed`, so a capability that lies is caught where it is read and
  takes only its own function off. The give copies the regions
  into the function's given record; nothing else of configuration
  space reaches the holder.
* **The NIF places clusters by the record, as it places xHCI's by what
  xHCI reports.** The SVD source declares virtio-pci's registers as
  clusters, each tied to a region by name. At open the NIF maps a
  window for each BAR that a region or the MSI-X table names, binds
  each cluster at its region's offset in its region's window, and
  checks every register against its region and its window. From then
  on every name resolves to a fixed window and offset, as for any
  peripheral.
* **One seam between the transports, inside the NIF.** Virtio-mmio and
  virtio-pci differ in four things: where the queue registers are, how
  a queue is notified, how events map to interrupts, and how the device
  says what it is. Each is a step of one negotiation core,
  `erx_device_virtio_transport`, over register names both tables give;
  the split ring, the sequencer, the ledger and the driver-facing calls
  are shared. A driver sees the transport in its bring-up alone: the
  PCI open, identification, the negotiation's pause for bus mastering
  and the interrupt status, each a call of `erx_virtio` or `erx_pci`.
* **One configuration per device type.** A device type's configuration
  fields (the block device's capacity, the network device's address,
  link status and MTU) are one cluster in the SVD source, which each
  transport places: at offset `0x100` on virtio-mmio, at the `device`
  region on virtio-pci.
* **One MSI-X message for every event.** The route is the function's
  MSI-X table entry 0 ([design-pcie.md](design-pcie.md#the-choice)); the
  NIF maps the configuration vector and every queue's vector to it and
  reads each back. A driver drains every queue on each delivery and
  learns of a configuration change from the ISR status, one read,
  where virtio-mmio reads and acknowledges its interrupt status.
* **Virtio-mmio stays, and each image names one transport per device.**
  The display's GPU and input devices stay on virtio-mmio in 0.2. The
  QEMU `virt` development and test images give the block, network and
  console devices as PCI functions; the website's image gives them as
  virtio-mmio transports alone. No manifest names both for one device,
  and no driver chooses between transports.

## Context

### What is matched

The behaviour matched is the OASIS Virtual I/O Device (VIRTIO) Version
1.2 specification's PCI transport, section 4.1, as FreeBSD's modern
virtio-pci driver reads it, redesigned over erXos's PCIe domain and
device NIF. The specification is the committee specification `cs01`;
FreeBSD is `releng/15.1` at `95719d8a895bf8170851e9844d9b4092b1d2b6fe`,
the commit [design-pcie.md](design-pcie.md#references) cites; each file
with its SHA-256 is in [References](#references).

* **Discovery.** A virtio device is a function of vendor `0x1af4` and
  device id `0x1000` to `0x107f`; a non-transitional device's id is
  `0x1040` plus the virtio device id, so block is `0x1042`, network
  `0x1041` and console `0x1043`; `0x1000` to `0x103f` are transitional
  ids (4.1.2). A driver must match any revision id (4.1.2.2). A
  non-transitional driver that finds no virtio structure capabilities
  must fail gracefully (4.1.5.1.1.1). FreeBSD's modern driver takes
  transitional ids only behind a tunable (`virtio_pci_modern.c:258-267`).
* **Structure capabilities.** Each structure is located by a
  vendor-specific capability, id `0x09`, laid out as `struct
  virtio_pci_cap`: `cap_vndr`, `cap_next`, `cap_len`, `cfg_type`,
  `bar`, `id`, two bytes of padding, then the 32-bit `offset` and
  `length` (4.1.4), so 16 bytes; the notification capability adds the
  32-bit `notify_off_multiplier` at byte 16 (4.1.4.4), FreeBSD's
  `VIRTIO_PCI_NOTIFY_CAP_MULT` (`virtio_pci_modern_var.h:111`). The
  types are common 1, notify 2, ISR 3, device 4, PCI configuration
  access 5, shared memory 8 and vendor data 9 (4.1.4). A driver must
  ignore a reserved `cfg_type` and a `bar` above 5, should use the
  first instance of each type it can support, and must accept a
  `cap_len` larger than the structure (4.1.4.1). FreeBSD takes the
  first capability of each type whose `bar` is below 6
  (`virtio_pci_modern.c:755-781`), refuses one whose `cap_len` is
  shorter than the structure, and checks a minimum length and the
  offset's alignment (`:929-979`): common 4-aligned, notify 2-aligned,
  device 4-aligned (4.1.4.3.1, 4.1.4.4.1, 4.1.4.6.1).
* **The common configuration** (4.1.4.3): `device_feature_select`,
  `device_feature`, `driver_feature_select`, `driver_feature` (32 bits
  each, from offset 0), `config_msix_vector` and `num_queues` (16 bits,
  at 16 and 18), `device_status` and `config_generation` (8 bits, at 20
  and 21), then for the queue `queue_select` names, `queue_size`,
  `queue_msix_vector`, `queue_enable`, `queue_notify_off` (16 bits, at
  22 to 30) and `queue_desc`, `queue_driver`, `queue_device` (64 bits as
  two 32-bit halves, at 32, 40 and 48), as FreeBSD's offsets give them
  (`virtio_pci_modern_var.h:113-131`). Writing 0 to `device_status`
  resets the device, and the driver must read 0 back before it goes on
  (4.1.4.3.2). `queue_size` reads the largest size the device takes,
  0 for a queue that does not exist, and the driver may write a smaller
  power of two (4.1.4.3, 4.1.5.1.3). Each field is accessed at its own
  width, a 64-bit field as two 32-bit halves (4.1.3.1).
* **Notification.** A queue's notify address is the notify
  capability's `offset` plus its `queue_notify_off` times the
  multiplier; the device's `length` covers every queue's address plus 2
  bytes; the driver writes the 16-bit queue index there (4.1.4.4,
  4.1.4.4.1, 4.1.5.2). FreeBSD computes the same product
  (`virtio_pci_modern.c:1256-1258`).
* **The ISR status** is one byte whose bit 0 is a queue interrupt and
  bit 1 a configuration interrupt; a read clears it (4.1.4.5). The
  device must set bit 1 before it sends a configuration change
  notification, whether or not MSI-X is enabled, and sets bit 0 only
  while MSI-X is disabled (4.1.4.5.1).
* **MSI-X.** With MSI-X enabled, `config_msix_vector` and each queue's
  `queue_msix_vector` name the table entry its events raise; `0xffff`,
  `VIRTIO_MSI_NO_VECTOR`, unmaps one, every event is unmapped at reset,
  and a driver must read a vector back after writing it, a failed
  mapping reading `0xffff` (4.1.5.1.2, 4.1.5.1.2.2). One interrupt may
  stand for both queue progress and a configuration change, and the
  driver must handle that (4.1.5.4.2); with MSI-X the driver looks
  through every queue mapped to the vector (4.1.5.5). FreeBSD writes
  each vector and compares the read back (`virtio_pci_modern.c:1157-1169`);
  in its shared mode the configuration takes one vector and every queue
  the next (`virtio_pci.c:696-728`), and its handler services every
  queue (`:872-905`). It maps the MSI-X table's BAR apart from the
  structures' (`virtio_pci_modern.c:1097-1111`).
* **Initialization** is reset, ACKNOWLEDGE, DRIVER, the features,
  FEATURES_OK read back, the device-specific setup with the queues, then
  DRIVER_OK; no notification before DRIVER_OK (3.1.1).
* **Address translation.** Without `VIRTIO_F_ACCESS_PLATFORM` the device
  has the same access to the addresses it is given as the driver has
  (section 6).

No Linux, QEMU or U-Boot source was read for this design. What QEMU's
virtio-pci devices offer (which BARs carry the structures and the MSI-X
table, how many vectors, whether an MSI capability is present, the
device property that makes a device non-transitional) is unverified
here; [Verification](#verification) records each from the first run's
report, and the design does not depend on any of it.

### What the code does today

* **The transport is virtio-mmio alone.** The device NIF finds a split
  ring's registers in the `virtio_mmio` table by their generated
  indices (`virtio_registers`,
  `otp/erts/emulator/nifs/erxos/erx_device.c:1080-1114`) and runs
  virtio's initialization in one sequence over them
  (`split_ring_negotiate`, `:2125-2159`), which `erx_device_negotiate`
  chooses by the record's peripheral (`:2733-2745`).
* **A record has one window.** `ERX_DEVICE_WINDOWS_MAX` is 1
  (`erx_device.c:35`); a PCIe function's spec takes its window from its
  first placed BAR, "BAR 0 for every function erXos drives", and its
  MSI-X table must lie in that BAR
  (`erlang/apps/erx/src/erx_device_record.erl:330-337`).
* **Clusters already move.** xHCI's operational, runtime and doorbell
  clusters sit where the controller's registers say, resolved once at
  open by a pure machine (`erx_device_resolve_begin`, `resolve_layout`,
  `erx_device.c:444-461`), with the MSI-X table kept apart from every
  register (`bind_msix`, `:410-435`)
  ([design-usb.md](design-usb.md#registers-at-offsets-the-controller-reports)).
* **A PCIe holder's order.** xHCI's driver sends `pci:open` before it
  opens its record, and on the negotiation's answer `reset`, its reset
  done and its MSI-X table written, sends `pci:master` and continues
  (`erlang/apps/erx_usb/src/erx_xhci.erl:175-198`), the order of
  [design-pcie.md](design-pcie.md#who-programs-what-and-when).
* **The PCIe parser keeps one capability of each kind it names** and
  passes over every other id, the vendor-specific one included
  (`erlang/apps/erx_pcie/src/erx_pcie_cfg.erl:306-331`).
* **A lying MSI-X table refuses a whole bridge.** The parser checks
  that the table's BAR is a memory BAR and that its end fits 32 bits
  (`erx_pcie_cfg.erl:367-387`), but nothing in the PCIe domain checks it
  against the BAR's hardware size; the library's intake does
  (`liberx/system/dom_core.c:1783-1790`) and, at a placing walk, refuses
  every layout of the bridge on that one record
  ([design-pcie.md](design-pcie.md#the-catalogue-and-gives)). So a
  function whose table offset lies takes every function of its bridge
  with it, at every start. [Regions](#regions) closes this with the
  regions' own bound.
* **The drivers** read and acknowledge virtio-mmio's interrupt status
  on each delivery (`erx_blk_virtio.erl:167-168`,
  `erx_virtio_net.erl:196-200`, `erx_virtio_console.erl:132-133`) and
  identify the transport by its magic, version and device id
  (`erlang/apps/erx/src/erx_virtio.erl`).
* **The drivers bring their devices up inside their starts.** The block
  and network drivers open, identify and negotiate in `init/1` and
  answer `ignore` on any refusal (`erx_blk_virtio.erl:92-102`,
  `erlang/apps/erx_net/erxos/erx_virtio_net.erl:107-116`), so no process
  is left to restart; the console's `init/1` stops
  (`erx_virtio_console.erl:73-82`). The console's start and its line
  tree's child id take the record's `path`
  (`erx_virtio_console.erl:73`, `erx_uart_sup.erl:231`), which a PCIe
  function's spec does not carry; the block driver's `info` answers
  `virtio_mmio` whatever its record (`erx_blk_virtio.erl:142`).
* **One block record per storage domain.** `erx_blk:choose/1` refuses
  every record when the domain holds more than one
  (`erlang/apps/erx_blk/src/erx_blk.erl:76-99`), before any driver
  probes.

### The consumers

| Consumer | Device | Needs |
| --- | --- | --- |
| the storage domain's block driver, `erx_blk_virtio` | `virtio-blk`, PCI `1af4:1042` | the common, notify and ISR regions, the device region's capacity, one queue, one message |
| the network domain's driver, `erx_virtio_net` | `virtio-net`, PCI `1af4:1041` | the same, the device region's address, link status and MTU, two queues, the configuration change for link state |
| the line's driver, `erx_virtio_console` ([design-bluetooth.md](design-bluetooth.md)) | `virtio-console`, PCI `1af4:1043` | the common, notify and ISR regions, two queues; no configuration field |

No consumer needs the PCI configuration access capability (an access
path into the BARs through configuration space, which the holder cannot
reach and need not), shared memory, vendor data, the `id` field, a
second instance of a type, a structure in an I/O BAR, the 64-bit
`virtio_pci_cap64`, transitional ids or the legacy interface, INTx,
MSI, a vector per queue, `VIRTIO_F_NOTIFICATION_DATA`,
`VIRTIO_F_NOTIF_CONFIG_DATA` or `VIRTIO_F_RING_RESET`; none is built,
and each fails safe as [Refusals](#refusals-and-error-results) says.
The GPU and input drivers stay on virtio-mmio
([Virtio-mmio beside it](#virtio-mmio-beside-it)).

## Requirements

* **V1. Only the PCIe domain reaches configuration space** (CLAUDE.md,
  Trust placement; [design-pcie.md](design-pcie.md#requirements) R1).
  The holder learns its device's register places only as the PCIe
  domain decoded them.
* **V2. One transport seam.** The drivers call the same device NIF
  functions over both transports, read the same register names, and
  differ by no more than their bring-up's transport calls, in
  `erx_virtio` and `erx_pci`, and the transport value they hold.
* **V3. Every capability is parsed once and bounded.** The parser is
  bounds-checked by binary matching and fuzzed; every region is bounded
  by its BAR's hardware size before it is reported; every register is
  bounded by its region and its window before the NIF reaches it.
* **V4. One configuration per device type**, declared once and placed
  by each transport (CLAUDE.md, One source for every fact).
* **V5. MSI-X through Fiasco's frame on 0.2**, by the route and the
  `ERX_IRQ_MSI` objects of
  [design-pcie.md](design-pcie.md#the-msi-frame-on-fiasco); no new
  kernel or backend call.
* **V6. Bus mastering after the reset**, by
  [design-pcie.md](design-pcie.md#who-programs-what-and-when)'s order:
  nothing a virtio-pci device reads from memory is written before the
  holder's `master`.

## The construction

### Regions

A **region** is a range of one BAR that a capability names:
`erx_pcie_region`, a BAR index, an offset in the BAR, a length, and a
stride, 0 except for the notify region, where it is the
`notify_off_multiplier`. A region of length 0 is absent, and an absent
region is written all zero, its one form. The function's
layout, `erx_pcie_function`, carries four, `virtio_common`,
`virtio_notify`, `virtio_isr` and `virtio_device`
([Records and interfaces](#records-and-interfaces)), all absent for a
function that is not a virtio device.

**The parser.** `erx_pcie_cfg:parse/1` follows the capability list as
[design-pcie.md](design-pcie.md#the-walk) gives it and, for a function of vendor `0x1af4` and a device id from
`0x1000` to `0x107f`, also keeps every vendor-specific capability it
passes, in list order. For each of the four types it takes the first
capability of that type whose `bar` names a memory BAR of the snapshot,
not an upper half, not I/O and not absent, and whose `length` is not 0;
one whose `bar` is above 5, whose type is another, whose BAR is not
memory or whose structure is empty is passed over, as the
specification has a driver ignore a reserved type or BAR and take the
first of each type it can use (4.1.4.1). A type no capability gives
is the absent region, so the parser writes no region with a zero
length and a nonzero field. It refuses the snapshot, naming the field, for a virtio capability whose `cap_len` is
below 16, or below 20 for a notify capability, or whose `cap_len`
reaches past offset 255; these are the same refusals it makes of any
capability whose structure leaves the snapshot. A refused snapshot is
`malformed` and turned off ([design-pcie.md](design-pcie.md#the-walk)).
No alignment, minimum length or multiplier value is checked here: each
register's own bound at open covers them ([Placing the
clusters](#placing-the-clusters)).

**The bound.** After sizing, the walk knows each BAR's hardware size,
and holds every structure a capability places in a BAR, the present
regions and the MSI-X table, to one rule: each lies inside its BAR's
hardware size (a region's offset plus length, the table's offset plus
16 bytes per entry), and no two of them in the same BAR share a byte. A
function that fails is `malformed`, with the field (`{region, Name}`,
`msix_table`, or `{overlap, A, B}` naming the two structures), as a BAR
whose sizing answer is refused is (`erx_pcie_walk.erl:309-318`). The
rule holds every function the walk sized, the `unplaced` ones too, since
their records keep their capabilities and their BARs' hardware sizes
(`erx_pcie_report.erl:70-84`).

So each structure is a room of its BAR that only it occupies. Every
place the NIF later reaches through a region is held to that region
(each register at open, each doorbell when its queue is installed), and
so lies clear of the MSI-X table and of every other region's registers
without a check of its own, whatever offset the device answers later.

**The intake** checks the same rule again, of every record of a placing
report, placed or not, beside its MSI-X check
(`liberx/system/dom_core.c:1783-1790`), and asks no placement of a
region: a `ready` record's memory BARs are all placed by the state's own
rule (`erx_pcie_report.erl:40-44`), so a region of a given record is in a
window, and an `unplaced` record, never given, is held only to its
hardware sizes. So a function the walk could not place reports itself
and takes nothing else, and a failure of the intake is again a defect
of the PCIe domain, as
[design-pcie.md](design-pcie.md#the-catalogue-and-gives) says of its
checks.

**Later walks.** The regions are fields of the layout, so a function
whose capabilities read otherwise at a later walk has a record that
differs from its layout and is not kept, by the rule that already holds
for every field ([design-pcie.md](design-pcie.md#the-plan), the
start's rule).

**The give** copies each region into the function's given record, after
its six BARs: `BAR OFFSET LENGTH STRIDE` for common, notify, ISR and
device, in that order, `0 0 0 0` for an absent one
(`erx_boot_function_words`, `liberx/backend/core/boot_manifest.c:737`).
The holder's spec gains `regions`, a map from each present region's
name to `{Bar, Offset, Length, Stride}`, and `windows`, one window for
each placed BAR by index, in place of the one window of the first
placed BAR. A region in a BAR the record does not place, or a stride on
a region other than notify, is refused by the record's reader with a
line naming the region.

### Placing the clusters

The NIF maps, at open, one window per BAR that its peripheral's fixed
registers, a region the peripheral uses, or the MSI-X table names; the
fixed registers, which xHCI has and virtio-pci has none of, stay in the
first placed BAR's window. `ERX_DEVICE_WINDOWS_MAX` is 6,
indexed by BAR, and every register step the NIF makes names its window
with its offset, so the window is part of where a register is, as the
generator's table already has it.

The SVD source ties a cluster to a region with an extension element,
`<regionFrom>NAME</regionFrom>`, where `NAME` is one of the four region
names, which the generator takes from the `erx_pcie_function` layout's
field names so the set is closed and has one source; the cluster sits
at offset 0, and the generator refuses a `regionFrom` beside a
`baseFrom` or a `capabilityId`
([design-generation.md](design-generation.md#register-inputs)). The
open's resolve, the pure machine of `erx_device_core`, binds each such
cluster at its region's offset in its region's window and refuses the
record with `{error, {einval, {layout, Why, Read, Entries}}}`, as for
xHCI, when:

| `Why` | The rule |
| --- | --- |
| `{no_region, Name}` | the peripheral has a cluster for region `Name` and the record's region is absent |
| `{past_region, Register, Index, Offset, Bytes, RegionBytes}` | an element of a register ends past its region's length |
| `{past_window, ...}`, `{unaligned, ...}`, `{overlap, ...}`, `{msix, ...}` | as [design-usb.md](design-usb.md#registers-at-offsets-the-controller-reports) gives them, each place now a window and an offset, `{region, Name, First, End}` naming a region's span |

So the alignment the specification requires of each structure (4.1.4.3.1,
4.1.4.6.1) and the minimum lengths FreeBSD checks follow from one rule
the open already applies to every register: each element lies wholly in
its place at an offset aligned to its width. The separation of every
register from the MSI-X table and from another region's registers
follows from the region bound with the walk's rule that the regions and
the table share no byte ([Regions](#regions)); the open's `overlap` and
`msix` rules stay for the fixed registers and the reported clusters of
peripherals such as xHCI, and on a virtio-pci record never fire. The
common region's registers end at `0x38`; a region longer than its
registers is accepted, since the specification lets a device pad
(4.1.4.1). In every region but notify nothing past the declared
registers is reachable; in notify, a doorbell may lie anywhere the
device's `queue_notify_off` puts it, and is held to the region alone
([The transport seam](#the-transport-seam-in-the-nif)).

### One configuration per device type

The SVD source for virtio is one file, `hw/svd/virtio/virtio.svd`,
that holds both transports and every device type's configuration:

| Peripheral | Clusters | Driven by |
| --- | --- | --- |
| `VIRTIO_MMIO` | `TRANSPORT` at 0 | the GPU and the mmio console |
| `VIRTIO_BLK`, `VIRTIO_NET`, `VIRTIO_INPUT` | `TRANSPORT` derived at 0; `BLK_CONFIG`, `NET_CONFIG` or `INPUT_CONFIG` at `0x100` | the mmio block, network and input drivers |
| `VIRTIO_PCI` | `COMMON` (region `common`), `NOTIFY` (`notify`), `ISR` (`isr`) | the pci console |
| `VIRTIO_PCI_BLK`, `VIRTIO_PCI_NET` | `COMMON`, `NOTIFY` and `ISR` derived; `BLK_CONFIG` or `NET_CONFIG` derived into region `device` | the pci block and network drivers |

Each `*_CONFIG` cluster is declared once, leading its mmio kind, and the
pci kind copies it with `derivedFrom`, restating only its placement, an
`addressOffset` or a `regionFrom`. The generator's profile grows by that
one rule: a kind may derive several clusters, its transport's first, at
their own indices, then its device type's configuration, and a derived
cluster may restate its placement and nothing else
([design-generation.md](design-generation.md#register-inputs)). The
names stay the drivers': `config_generation`, `capacity_low`,
`capacity_high`, `{mac, I}`, `link_status`, `mtu`, `select`, `subsel`
and the input answer's fields. `config_generation` is virtio-mmio's
32-bit register and virtio-pci's byte at `common + 21`; a driver
compares two reads of it and needs no width.

`COMMON`'s registers are owned by the NIF (`ownedByNif`) except
`device_feature`, `num_queues`, `config_generation` and
`queue_notify_off`, which only the NIF reads but which carry no
address; `NOTIFY` is one owned 16-bit register, `queue_notify`, whose
element per queue the NIF computes; `ISR` is one 8-bit register,
`isr_status`, read-only with a read side effect, so it has no
read-modify-write accessor. The device kinds table
(`include/erx/device_kinds.h:52-66`) gains three rows: `pci1af4,1042`
role `block` peripheral `virtio_pci_blk`, `pci1af4,1041` role `net`
peripheral `virtio_pci_net`, and `pci1af4,1043` role `line` peripheral
`virtio_pci`. Only non-transitional ids are listed, so a transitional
function is unlisted and stays off ([design-pcie.md](design-pcie.md#the-catalogue-and-gives)).

### The transport seam in the NIF

The NIF's `virtio_registers_t` names, for either transport, the
registers a negotiation and a post use, from the record's table, and
`erx_device_virtio_transport`, a new pure core beside
`erx_device_virtio_core`, decides the negotiation as a state machine
over them: each step takes the last read's answer and returns the next
access or the end, as the open's resolve does, so the core reads no
hardware, builds for the host and is tested there over both
transports. The effect layer runs it; the split ring's core, the
sequencer, the ledger and `post/4` and `complete/2` are unchanged. The
four differences are the core's:

| Step | virtio-mmio | virtio-pci |
| --- | --- | --- |
| the device's kind | magic, version 2 and device id, read by `erx_virtio:identify` | the record's kind, which the device service matched to the function's vendor and device id at its report |
| the reset | status 0, read back 0 | the same (4.1.4.3.2); then the MSI-X table written from the route, every other entry masked, the last assigned entry read back ([design-pcie.md](design-pcie.md#the-choice)); the core answers `reset`, and continues only at `negotiate(Dev, continue)` |
| a queue's size | `queue_num_max` read, `queue_num` written | `queue_size` read after `queue_select`, 0 refused, the driver's size written |
| the vectors | none | `config_msix_vector` and each queue's `queue_msix_vector` written with the route's entry and read back before `queue_enable`; `0xffff` read back refuses the negotiation (4.1.5.1.2.2) |
| a queue's doorbell | `queue_notify`, one register | `queue_notify_off` read once at the queue's install; the element at `queue_notify_off * stride`, a 16-bit value times a 32-bit one computed in 64 bits, held to the notify region (its offset plus 2 within the region's length) and to 2-byte alignment, kept with the queue; each post writes the queue's index there (4.1.5.2). Held to its region, it is clear of the MSI-X table and every other register by [the walk's rule](#regions) |
| ready | `queue_ready` 1 | `queue_enable` 1 |

Everything between, ACKNOWLEDGE, DRIVER, the features through their
selectors, FEATURES_OK read back, the rings' addresses and DRIVER_OK,
is one sequence over the same names (3.1.1). The features accepted are
`erx_split_ring_features`'s, as on virtio-mmio. On a confined function, one
whose given memory is a DMA window rather than contiguous memory, the
core refuses a device that does not offer `VIRTIO_F_ACCESS_PLATFORM`,
since without it the device's accesses are not described as translated
(section 6); on Fiasco no function is confined, so the rule does not
apply on 0.2.

The hosted stand-in, which models a virtio-mmio transport over plain
memory (`erx_device.c:610-700`), gains a model of the common region's
selector-indexed fields, its vector read-back and its notify region, so
the drivers' hosted tests run over either transport.

### Interrupts

The give routes the function by the rule of
[design-pcie.md](design-pcie.md#the-choice): with no parts and no MSI
capability, MSI-X table entry 0, one `ERX_IRQ_MSI` object, one message.
The NIF refuses to open a virtio-pci record whose route is not `msix`,
`{error, {einval, route}}`: with MSI or INTx the device would interrupt
through the ISR status alone, a path no consumer needs. Whether QEMU's
virtio-pci devices offer an MSI capability, which the choice would take
first, is unverified; the first run's report shows it, and if they do,
the choice gains a row for vendor `0x1af4` before MSI.

Every event raises entry 0: the configuration's and every queue's. On a
delivery a driver calls `erx_virtio:interrupt/3`, then acknowledges the
line, then drains, the order every virtio driver keeps. On
virtio-mmio the call reads the interrupt status and writes it back to
the acknowledge register; on virtio-pci it reads `isr_status`, one read
that also clears it, whose bit 1 says the configuration changed
(4.1.4.5.1). Both answer the status word, so the network driver's test
of bit 1 and every driver's drain stand as they are. With MSI-X the
device does not set bit 0 (4.1.4.5.1), and no driver needs it: each
drains every queue on every delivery, as 4.1.5.5 describes. The
specification's advice not to read the ISR status on a queue interrupt
under MSI-X (4.1.4.5.2) is not followed, because one vector carries
both events and the ISR's bit 1 is the one reliable sign of the second;
the cost, one read per delivery against virtio-mmio's read and write,
is on the watch list with its alternative, a second entry for the
configuration as FreeBSD uses (`virtio_pci.c:696-728`).

A message is an edge: nothing in the device is acknowledged, and a
completion that lands after the drain raises the message again, so the
drain misses nothing.

### The drivers

`erx_virtio` stays the drivers' one transport module and still reaches
no device: each call takes the driver's own read and write funs.

* `identify(Spec, Read, DeviceId) -> {ok, Transport} | {error, Reason}`:
  `Transport` is `virtio_pci` for a spec with a `place`, `virtio_mmio`
  otherwise, so it is derived from the record, never declared; on
  virtio-mmio it is the magic, version and device id check, on
  virtio-pci `{ok, virtio_pci}` without a read. The value is the one
  the block driver's `info` reports as its `transport`, so inspection
  shows it as the driver holds it.
* `interrupt(Transport, Read, Write) -> Status`, as above.
* `negotiate(Transport, Negotiate, Spec, Wanted)`, where `Negotiate` is
  the driver's fun over `erx_device:negotiate/2`: on virtio-mmio one
  call; on virtio-pci the call, `reset`, then `erx_pci:master(Spec)`, then
  the call with `continue`.

`erx_pci` is the holder's side of the `pci` facet: `open(Spec)` and
`master(Spec)`, each `ok` for a spec without a `place`, and the facet's
deadline and its refusal as one `{error, {pci, Reason}}`. It is xHCI's
`pci_call` and `facet_call` (`erx_xhci.erl:200-215`) moved to the `erx`
application, which xHCI's driver then calls, so the holder's protocol
has one client.

The block, network and console drivers change in these ways, and in no
other:

* **Bring-up after the start.** The start takes the record and returns,
  as [design-recovery.md](design-recovery.md#restarts-are-paced)
  requires of every driver: `init/1` answers `{ok, State, {continue,
  bring_up}}`, and the bring-up, `erx_pci:open(Spec)`,
  `erx_device:open/1`, `identify/3`, the queues, `negotiate/4`, the
  line's attach and the first posts, is the core's first step, under
  its stack's bring-up deadline. A refused step is a failure of a
  running driver and climbs its ladder like any other: the driver
  ends, lives out its hold, and its supervisor, whose intensity the
  holds give, starts it again, so a PCIe domain that is down, a vector
  that does not map or a device that stays busy costs one bring-up per
  hold, for ever, and never leaves the domain without its driver. An
  empty virtio-mmio transport, `identify/3`'s `no_device`, is the final
  verdict of a device that is not there: the driver logs nothing, stays
  without a device and answers each request as for a device that is
  gone. Until its bring-up ends a driver answers as across a break
  ([design-recovery.md](design-recovery.md#promises-across-a-break)).
* **Three transport calls.** `identify/3`, `negotiate/4` and
  `interrupt/3`, the state keeping `Transport`; the block driver's
  `info` answers that value as its `transport`, and as its detail the
  virtio-mmio version or the function's place, by the transport, in
  place of the fixed `virtio_mmio` (`erx_blk_virtio.erl:142-144`).
* **The record's name.** A record names where it is by its `path`, a
  device-tree node's, or by its `place`, a PCIe function's; every spec
  carries one of them (`erx_device_record.erl:71-84`), and
  `erx_device_record:where/1` answers it. The console's start and log
  lines and the line tree's child id, `{line_tree, Where}`, take it in
  place of the `path` they require (`erx_virtio_console.erl:73`,
  `erx_uart_sup.erl:231`), so a PCI console needs no field it lacks.
* **The record's choice.** The supervisors take the pci peripherals
  beside the mmio ones (`erlang/apps/erx_uart/src/erx_uart_sup.erl:132`,
  `:244`, `erx_blk:transports/0`, and the network stack's choice of
  record). A domain holds one row per device, of the transport its
  image names ([Virtio-mmio beside it](#virtio-mmio-beside-it)), so
  `erx_blk:choose/1`'s rule of one block record stands as it is.

The GPU and input drivers change only to `identify/3` and
`interrupt/3`, the forms every virtio driver uses. A restarted driver
sends `open` again at its bring-up, which lowers bus mastering, so it
resets a device that masters nothing
([design-pcie.md](design-pcie.md#who-programs-what-and-when)).

### What follows

* **V1.** The holder's record carries BAR windows and decoded regions;
  no virtio peripheral declares a configuration space, so the NIF's
  `config_read/4` and `config_write/5` are `badarg` on every virtio-pci
  record; and the bridge's unit, whose window is the only one that
  reaches configuration space, is the PCIe domain's alone, which the manifest check proves
  ([design-pcie.md](design-pcie.md#refusals-and-error-results)).
* **V2.** The split ring, its sequencer and ledger, `queue_create/4`,
  `post/4`, `complete/2` and every register a driver names are the
  same on both transports; the transport is one value a driver holds,
  and the driver meets it only in its bring-up's calls and its
  interrupt status.
* **V3.** A capability is parsed once, by binary matching, bounded by
  its BAR at the walk, by the intake again, and its registers by the
  open's resolve, which is the same rule that bounds xHCI's.
* **V4.** Each configuration cluster has one declaration.
* **V5.** The function's one message is an `ERX_IRQ_MSI` object over a
  line of the frame, which the manifest check counts
  ([design-pcie.md](design-pcie.md#the-msi-frame-on-fiasco)).
* **V6.** The negotiation stops at `reset` before any queue address is
  written, so the device has no ring to read until after `master`; the
  MSI-X table is written while the function only decodes.

### What disappears

| Special case | Why it is not needed |
| --- | --- |
| a transport check in each driver's interrupt path | `erx_virtio:interrupt/3` answers the same status word on both |
| a second copy of each device type's configuration fields | the configuration cluster is placed by each transport |
| a check of each structure's alignment and minimum length | every register's bound at open is the check |
| "the MSI-X table lies in BAR 0" | every BAR the record places has its window |
| a whole bridge's layouts refused for one function's lying MSI-X table | the walk's bound makes that function `malformed` |
| a whole bridge's layouts refused for one function it could not place | the intake holds an `unplaced` record to its hardware sizes alone |
| a check at each doorbell that it misses the MSI-X table and the other registers | the walk's rule keeps each region apart from the table and the others, and the doorbell is held to its region |
| a transport fallback when a domain holds an mmio and a pci row | each image names one transport per device |
| a per-driver `pci` facet client | `erx_pci` is the one client |

## Authority and ownership

| What | Who reads or writes it | Through what |
| --- | --- | --- |
| configuration space, the vendor capabilities among it | the PCIe domain's enumerator, alone | its bridge driver's `access` ([design-pcie.md](design-pcie.md#the-bridge-seam)) |
| the regions | written by the PCIe domain in its report; kept by the domain library; copied by the give into the given record | `erx_pcie_function`, the given record's words |
| a function's BAR windows | made by the give, one per placed BAR; mapped by the holder's NIF for each BAR a region or the table names | `erx_mem_create_physical` on Fiasco ([design-pcie.md](design-pcie.md#on-fiasco)) |
| the MSI-X table | written by the holder's NIF alone, from the route's message, at the reset step; read by nothing else | `pci_msix`'s table, kept apart from every register |
| the MSI-X enable and function mask | the PCIe domain's plan, by the holder's `open` and `master` | configuration space |
| `config_msix_vector`, `queue_msix_vector`, the status, the features, the queue setup, the doorbell | the holder's NIF alone, in its negotiation and posts | owned registers of `COMMON` and `NOTIFY` |
| `isr_status`, `config_generation`, the device configuration | the driver, by name | `erx_device:read/2`, `write/3` for the writable ones |
| bus mastering | raised by the holder's `master`, after the reset step; lowered by its `open` and its end | the `pci` facet |

Nothing in this table lets a holder reach configuration space: its
windows are its BARs, its record's regions are the PCIe domain's
decode, and the PCI configuration access capability, the specification's
one path between the two, lies in configuration space and runs the
other way.

## Records and interfaces

* **`abi/formats/pcie.txt`** gains `layout erx_pcie_region wire_le 4
  16`: `bar` u8 at 0, `offset` u32 at 4, `length` u32 at 8, `stride` u32
  at 12; and in `erx_pcie_function`, from offset 136, `virtio_common`,
  `virtio_notify`, `virtio_isr` and `virtio_device`, each an
  `erx_pcie_region`, so the layout is 200 bytes. It gains the constants
  the parser reads: the vendor-specific capability id `0x09`, virtio's
  vendor `0x1af4` and device id range, the capability's field offsets
  (`cfg_type` 3, `bar` 4, `offset` 8, `length` 12, the multiplier 16),
  its two lengths, 16 and 20, and the `cfg_type` values as an enum
  (`common` 1, `notify` 2, `isr` 3, `device` 4).
* **`abi/formats/virtio.txt`** gains `virtio_msi_no_vector` `0xffff`
  and the non-transitional device id base `0x1040`.
* **The intake**, `erx_dom_pci_report`, checks, of every record of a
  placing report, placed or not, beside its MSI-X check
  (`dom_core.c:1783-1790`), that each present region's `bar` is a memory BAR, that
  `offset + length` lies within its hardware size, that no two of the
  record's present regions and MSI-X table in one BAR share a byte,
  that an absent region is all zero, and that only notify has a stride.
  It asks no region's BAR to be placed ([Regions](#regions), the
  intake). A failure refuses the placing report whole, as every intake
  check does; since the walk holds every function it reports to the
  same rule, a failure is a defect of the PCIe domain.
* **The `pci_bus` facet's floor.** The widest report grows by four
  regions per record; `?ERX_PCI_BUS_MAX_REQUEST_MIN` is set by the host
  test of [design-pcie.md](design-pcie.md#the-rows-and-the-facets-limits)
  over the new layout, which fails until the floor and the manifest's
  `max_request` follow it, an estimated doubling to 131,072 bytes.
* **The given record** gains the four region quadruples after the six
  BAR triples; `erx_device_record`'s reader checks each as numbers of
  their fields' widths, names the region in each refusal, and builds
  `regions` and `windows` ([Regions](#regions)).
* **`erx_device:open/1`** takes a spec whose `windows` is a map from
  BAR to window and whose `regions` is the map above; a spec of a
  device-tree device keeps its one `window`.
* **The SVD extension** `regionFrom` and the derivation rule of [One
  configuration per device type](#one-configuration-per-device-type).
* **`erx_virtio`** and **`erx_pci`** as [The drivers](#the-drivers)
  states, and **`erx_device_record:where/1`**, a spec's `path` or its
  `place`, whichever it carries.
* **The manifest.** QEMU `virt`'s platform record lists three `pci`
  places on the root bus for the block, network and console functions.
  The manifests of the QEMU `virt` development and test images give
  each, with its `dma_memory`, to the domain that drives its kind, and
  name no virtio-mmio row for
  it; the harness attaches the devices at those places. The website's
  image's manifest keeps the virtio-mmio rows and names no `pci` place,
  so its storage domain waits on no PCIe report
  ([Virtio-mmio beside it](#virtio-mmio-beside-it)).

## Concurrency

Every call on a record runs under the caller's serialization, one
driver process per device; the transport core holds no state
between calls but what the record and its queues hold. The negotiation's
two halves are two calls of that one process with `pci:master` between
them; a second `negotiate(Dev, Wanted)` between them starts again from
the reset, as xHCI's does. The PCIe domain applies `open` and `master`
in the order the device service sends them
([design-pcie.md](design-pcie.md#concurrency)). A restart of the PCIe
domain while a driver runs writes nothing to a function that reads as
its setting ([design-pcie.md](design-pcie.md#what-follows), R6), so the
driver goes on; a request it makes meanwhile waits in `between`.

## Failure handling

Each recoverable failure climbs its driver's ladder
([design-recovery.md](design-recovery.md)). A failure of the bring-up
is one of a running driver, since the bring-up follows the start
([The drivers](#the-drivers)): the driver ends after its hold and its
supervisor starts it again, so each row below marked "climbs" is
retried at the hold's pace for as long as it lasts.

| Failure | Detected by | What happens |
| --- | --- | --- |
| a virtio capability shorter than its structure or past offset 255 | the parser | the function is `malformed` and turned off; not given |
| a region or the MSI-X table past its BAR's hardware size, or two of them sharing a byte | the walk's bound | the same, with `{region, Name}`, `msix_table` or `{overlap, A, B}`; every other function of the bridge, placed or not, is reported as it reads |
| a capability of a reserved type, a reserved BAR, an I/O BAR or a length of 0 | the parser | passed over; the next of its type is taken |
| a BAR too large to place | the walk | the function is `unplaced` and not given; its regions are held to its hardware sizes, and the bridge's other functions are placed |
| the common, notify or ISR region absent, or the device region for a kind that declares configuration | the NIF's open | `{no_region, Name}`; the bring-up logs it and climbs |
| a region too short for its registers | the NIF's open | `past_region`; the same |
| a route other than `msix` | the NIF's open | `{einval, route}`; the same |
| the status does not read 0 after the reset | the transport core | `{error, ebusy}`, as on virtio-mmio; climbs |
| a vector reads back `0xffff` | the transport core | FAILED set; `{error, enotsup}`; climbs |
| a queue's size reads 0, or less than the driver's queue | the transport core | FAILED set; `{error, enotsup}`; climbs |
| `queue_notify_off * stride` past the notify region or unaligned | the transport core | FAILED set; `{error, einval}`; climbs |
| `pci:open` or `master` refused: `unavailable`, `gone`, `reset`, `stuck` | `erx_pci` | the bring-up fails with `{pci, Reason}` and climbs; the next bring-up sends `open` again ([design-pcie.md](design-pcie.md#refusals-and-error-results)) |
| the PCIe domain down while the driver runs | nothing in the driver | the function keeps running; the driver's next `open`, at its next bring-up, waits up to 5 s and then fails `unavailable`, and climbs |
| an empty virtio-mmio transport | `identify/3`'s `no_device` | the final verdict: no line, no restart, each request answered as for a device that is gone |
| the device breaks its ring | the split ring's core | as on virtio-mmio ([design-runtime.md](design-runtime.md#the-device-nif)) |

## Refusals and error results

| Where | Result | When |
| --- | --- | --- |
| `erx_pcie_cfg:parse/1` | `{error, {virtio_cap, Type}}` | a virtio capability whose `cap_len` is below its structure or reaches past offset 255 |
| the walk | `malformed`, `{region, Name}`, `msix_table` or `{overlap, A, B}` | a structure past its BAR's hardware size, or two structures sharing a byte |
| `erx_dom_pci_report` | `ERX_EINVAL`, the placing report refused whole | of any record, placed or not: a region outside a memory BAR's hardware size, two structures sharing a byte, a nonzero absent region, a stride off the notify region |
| `erx_device_record` | `{error, {bad_device_record, Text}}` | a region's word not a number of its width, a region in an unplaced BAR, a stride off notify |
| `erx_device:open/1` | `{error, {einval, {layout, Why, Read, Entries}}}` | the rules of [Placing the clusters](#placing-the-clusters) |
| | `{error, {einval, route}}` | a virtio-pci record whose route is not `msix` |
| `erx_device:negotiate/2` | `reset` | on virtio-pci, after the reset and the table; the caller sends `master` and continues |
| | `{error, ebusy}` | the status does not read 0 after the reset |
| | `{error, enotsup}` | no `VERSION_1`; FEATURES_OK not kept; a vector not mapped; a queue too small; on a confined function, no `ACCESS_PLATFORM` |
| | `{error, einval}` | a notify element outside its region; `continue` on a record that answered no `reset` |
| `erx_virtio:identify/3` | `{error, Reason}` | on virtio-mmio, `no_device` for an empty transport, or the magic, version or device id that disagreed |

## On Fiasco

0.2 runs this transport on Fiasco with the same code; the PCIe side is
[design-pcie.md](design-pcie.md#on-fiasco)'s.

**What Fiasco gives.** `ERX_IRQ_MSI` over QEMU `virt`'s MSI frame,
whose platform record names interrupt ids 80 to 143, 64 lines, each
edge-triggered and bound as a line (commit `ba31ca94b`,
`test/host/fiasco_msi_test.rb`); the give's BAR windows and contiguous
memory in the root, as for any device another domain holds. Four
functions on QEMU `virt`, `qemu-xhci` and the three virtio devices, take
four lines of the frame, which the manifest check counts against its 64.

**What it lacks.** No function is confined: the harness starts QEMU
with no IOMMU on Fiasco, so each virtio-pci function, like each
virtio-mmio transport, reaches all memory, and the storage, network and
line domains are in the trusted base (FD12,
[design-fiasco.md](design-fiasco.md#downsides-against-erxoss-kernel)).
The frame does not identify its writer, so a function can raise another
function's line through its MSI or by DMA to the doorbell; on QEMU every
function is QEMU's own. The `ACCESS_PLATFORM` rule of [The transport
seam](#the-transport-seam-in-the-nif) waits for a confined function.
What virtio-pci gives 0.2 over virtio-mmio is the path that confinement
on erXos's kernel will use, MSIs in place of a level line and its
acknowledge, and the PCIe domain's ownership of every device's
configuration; it confines nothing.

## Virtio-mmio beside it

The choice is between keeping both transports under the same drivers and
moving every virtio device to PCI and deleting virtio-mmio.

* **Deleting virtio-mmio** would remove one column of the transport
  core's table, the mmio kinds' `TRANSPORT` cluster and the stand-in's
  mmio model. It would also move the GPU and input devices, the display
  suites and their stand-ins with them, out of 0.2's scope; make every
  QEMU `virt` boot wait on the PCIe domain's report before the storage
  domain starts ([design-pcie.md](design-pcie.md#the-catalogue-and-gives),
  the hold at boot); and take away the transport of the website's
  emulator, which attaches the published image's disk on a virtio-mmio
  slot (`tools/lib/erx/site.rb:30-33`) and whose PCIe support is
  unverified.
* **Keeping both** costs one table of four differences in one pure
  core, and the transport value a driver holds. The device type's
  configuration, the split ring and every driver-facing call stay one.

Both transports stay, and which one a device uses is a fact of each
image's manifest, not a choice any code makes:

| Image | Block, network, console | GPU, input |
| --- | --- | --- |
| QEMU `virt` development and test images | PCI functions at the platform record's places; no virtio-mmio row for them | virtio-mmio |
| the website's image, also the page's QEMU download | virtio-mmio rows alone; no `pci` place | virtio-mmio |

A manifest gives a domain one row per device, so a driver never meets
two records for one device, `erx_blk:choose/1`'s rule of one block
record holds as it is, and no transport fallback exists to design or
test. The website's emulator attaches the published image's disk on a
virtio-mmio slot (`tools/lib/erx/site.rb:30-33`) and whether it offers
PCIe, an MSI frame and virtio-pci is unverified, so its image keeps
virtio-mmio, and its storage domain does not wait at boot on a PCIe
report from a machine that may have no bridge. The GPU and input
devices stay on virtio-mmio in 0.2 in every image: 0.2 moves the block,
network and console drivers
([plan.md](plan.md#02-the-first-release-on-fiasco)), and the transport
seam makes a later move of the display's devices a change of kinds,
manifest rows and harness placements.

A release build's manifest on QEMU `virt` gives the block and network
devices as PCI functions, as [design-system.md](design-system.md)
requires for confinement, and virtio-mmio drivers are unconfined there
([design.md](design.md)).

## Verification

Each test has a seeded failure that proves the code under test ran.
While developing, the host tests and one `pcie` cell run; the full
suites run once per landing that touches them.

### Host tests

| Test | Passing case | Seeded failure |
| --- | --- | --- |
| `erx_pcie_cfg`, the virtio capabilities | a snapshot of vendor `0x1af4` with the four capabilities gives the four regions and the notify stride; a notify capability on an I/O BAR before one on a memory BAR gives the memory one; a `bar` of 6, a reserved type and a common capability of length 0 are passed over, the next common capability taken and no region written with a zero length and a nonzero field; a 15-byte capability and a 19-byte notify capability are refused naming their type; a capability whose `cap_len` reaches past 255 is refused; a function of another vendor with the same capabilities gives no region | the last instance taken instead of the first: the fixture with two common capabilities gives the second; the vendor test dropped: the other vendor's function gives regions |
| the walk's bound | a region ending at its BAR's size is `ready`; one byte past is `malformed` with `{region, Name}`; an MSI-X table one entry past its BAR is `malformed` with `msix_table`; a notify region `[0, 0x2000)` over an MSI-X table at `0x1000` of the same BAR is `malformed` with `{overlap, notify, msix_table}`; in each case the bridge's other function is still reported `ready`, and the report passes the intake; a function with a 4 GiB BAR and small regions in it is `unplaced`, and the bridge's other function is placed | the bound removed: the lying function is reported `ready`, and the test's intake call refuses the bridge's layouts whole; the overlap rule removed: the notify function is `ready` |
| `erx_dom_pci_report` (C) | a report whose regions lie in their placed BARs is taken; a report with an `unplaced` record whose 4 GiB BAR holds its regions is taken, and its other records' layouts made; a region past its BAR's hardware size, a notify region over the MSI-X table, an absent region with a nonzero field and a stride on the common region are each refused naming the record and field | the region check removed: the region past its BAR is taken; placement asked of a region's BAR: the report with the `unplaced` record is refused whole |
| `erx_device_record`, the function words | a record with four regions gives `regions` and one window per placed BAR; a region in an unplaced BAR and a stride on ISR are refused with their lines | the window taken from the first placed BAR alone: the device region's BAR has no window and the test fails |
| the open's resolve (C) | a `virtio_pci_net` table over regions in BAR 4 and an MSI-X table in BAR 1 binds every register in its window; a missing ISR region is `{no_region, isr}`; a device region of 6 bytes is `past_region` for `mtu` | the region length not checked: the 6-byte device region binds `mtu` past it |
| `erx_device_virtio_transport` (C) | over a model of each transport, the access sequence is reset, read 0, (on pci: the table, `reset`, then `continue`), ACKNOWLEDGE, DRIVER, features, FEATURES_OK read back, per queue size, vector read back and doorbell element before enable, DRIVER_OK; no queue address is written before `continue`; a vector read back `0xffff`, a size of 0, a notify element past its region and a `queue_notify_off` of `0x8000` with a stride of `0x20000`, whose product is 2^32, each refuse with FAILED set | the vector not read back: the model mapping nothing still reaches DRIVER_OK; the stop at `reset` removed: a queue address is written before `continue` |
| `erx_virtio` | `identify/3` answers `virtio_pci` for a spec with a place without reading; `interrupt/3` on mmio reads the status and writes it to the acknowledge, on pci reads `isr_status` once and writes nothing; `negotiate/4` on pci calls `master` between the two calls | `interrupt/3` on pci answering 1 alone: the network driver's hosted test misses a link change |
| the drivers, hosted | the block, network and console drivers' hosted tests run over the virtio-pci stand-in as over the mmio one: a read and write, a frame each way with a link change, a line's bytes each way; the block driver's `info` answers the transport of its record | the stand-in's notify element at offset 0 for every queue: the network driver's transmit is never seen; `info`'s transport fixed at `virtio_mmio`: the pci case fails |
| bring-up after the start, hosted | each driver's start over a stand-in whose `pci:open` answers `unavailable` returns `{ok, Pid}`; the bring-up fails, the driver ends after its hold, and its supervisor's next start sends `open` again, at most once per hold; once `open` answers, the device comes up; over an empty mmio transport the driver stays up, logs nothing and is not restarted | the bring-up moved back into `init/1`: the start answers `ignore`, no second `open` is seen and the case fails |
| the record's name | a PCI console record, which has a `place` and no `path`, starts its line tree with child id `{line_tree, Place}` and logs its place; a device-tree console keeps `{line_tree, Path}` | `where/1` taking `path` alone: the PCI record's start raises and the case fails |
| the generator | `regionFrom` with a name outside the four, beside `baseFrom`, and a derived cluster that restates a register are each refused; the pci kinds' configuration registers have the mmio kinds' names and widths | the derivation's placement restatement ignored: `capacity_low` of `virtio_pci_blk` sits at `0x100` and the test fails |

### Fuzz targets

Landing with their parsers, each with a seeded fault that removes the
bound it exists for:

* **The PCIe parser and the walk's bound**, `erx_pcie_cfg`'s target
  (`tools/fuzz/erx_pcie_cfg.rb`). Its seeds gain virtio fixtures and
  its mutations `cap_len`, `bar`, `cfg_type`, `offset` and `length`.
  Since the regions' bound needs the BARs' hardware sizes, which the
  parser does not know, each round that parses also answers sizing
  with random masks through `erx_pcie_model` and runs the walk to its
  report: nothing crashes, and every record the report holds is
  `malformed` or has each region and its MSI-X table inside its BARs'
  hardware sizes and no two of them sharing a byte, `unplaced` records
  included. Seeds: the regions' bound removed from the walk, and the
  overlap rule removed, each a record that breaks the property. The
  target's seed "a BAR of 4 GiB or more sized" names an anchor,
  `Log2 > ?ERX_PCIE_BAR_SIZE_LOG2_MAX ->`, that `erx_pcie_cfg.erl` no
  longer has, since the rule moved to the walk's
  `endpoint_outcome/2` (`erx_pcie_walk.erl:317`); with the walk in the
  target, the seed moves there and plants its fault in the walk's
  source, so the target runs again.
* **The intake**, `tools/fuzz/dom_core_fuzz.c`, over placing reports
  whose regions and MSI-X tables move across and out of their BARs and
  over each other, in records of every state: it takes only reports in
  which every record's structures lie apart inside its memory BARs'
  hardware sizes, and never refuses one for an `unplaced` record that
  meets that rule. Seed: placement asked of a region's BAR.
* **The record reader**, `tools/fuzz/erx_device_record.rb`, over function
  words with regions.
* **The open's resolve**, over random region placements, which must
  never bind a register outside its region or its window. Seed: the
  region length not checked.
* **The transport core**, a new target
  `tools/fuzz/device_virtio_transport_fuzz.c` with its
  `device_virtio_transport_target.rb`, which builds
  `erx_device_virtio_transport.c` for the host and runs its negotiation
  over either transport against a device whose every read is a byte of
  the input: the status after the reset, the features, `num_queues`,
  each `queue_size`, each vector read back, each `queue_notify_off`, and
  a notify region's length and stride. The core must never crash, never
  ask for an access outside the registers its table names, never write
  a queue address before `continue` on virtio-pci, never reach
  DRIVER_OK with a vector that did not read back, and never keep a
  doorbell element whose offset plus 2 passes the notify region's
  length, which the target checks with its own 64-bit product. Seeds in
  its format: an honest device of each transport; a status that never
  reads 0; `0xffff` read back; a `queue_size` of 0 and one of `0x8000`;
  `queue_notify_off` `0x8000` with a stride of `0x20000`, whose product,
  2^32, wraps in 32 bits to offset 0, inside every region; and an odd stride.
  Seeded faults: the product taken in 32 bits, whose wrapped element the
  target finds past the region, and the vector read-back dropped.

### The QEMU suites

The `pcie` suite ([design-pcie.md](design-pcie.md#the-pcie-qemu-suite))
attaches the three virtio devices as non-transitional PCI functions at
the manifest's places, with QEMU's device names and properties
confirmed against the pinned QEMU's documentation, and adds:

| Case | Checks | Seeded failure |
| --- | --- | --- |
| report | each virtio function's report lists its four regions inside its BARs; the log records which BARs hold the structures and the table, the table's size and whether an MSI capability is present | the walk's bound taken against half of each BAR's size: a virtio function is reported `malformed`, is not given, and the case fails |
| block over PCI | the storage domain mounts the boot medium from `virtio-blk-pci` and reads and writes a file | the doorbell element computed without the stride: QEMU sees no notification and the mount times out |
| MSI delivery | each driver's line is delivered for its device's completions; the first completion after `master` arrives within the deadline | the vector writes left out: the device raises nothing and the case times out |
| link change | QMP's link down and up on the network device reach the network driver as link events | `interrupt/3` on pci answering 1: no link event |
| console | the line's bytes go both ways over `virtio-serial-pci` | the console's kind row removed: the line is unlisted and the case fails |
| restart | the PCIe domain killed while the block driver reads: the reads go on, the function sees no write | the planner taking every field as differing: the read fails |
| driver restart | the block driver killed: its restart's `open` lowers bus mastering, its reset and `master` bring the device back, and the volumes over the device remount through their own restart, as [design-storage.md](design-storage.md#failure-handling-diagnostics-and-debuggability) says | `open` not sent at restart: the PCIe domain's write count shows no lowering |

The `block_device` and `net_device` suites run over virtio-pci, the
transport of the development and test images, each with one cell that
boots the website image's manifest, whose rows are virtio-mmio, so the
kept transport stays tested; the display suites stay on virtio-mmio.

### Measurements

The change moves the boot path (the storage domain waits for the PCIe
report) and interrupt delivery, so it lands with before and after
numbers from `tools/erx bench boot`, `tools/erx bench blk` and
`tools/erx bench irq`, on HVF, each stating its host, QEMU version and
compiler. Two costs go on
[docs/todo-performance.md](todo-performance.md): the ISR read per
delivery, settled by `bench irq` and the network driver's packet rate
with a second MSI-X entry for the configuration; and the boot's wait on
the PCIe report, settled by `bench boot`.

## Alternatives considered

* **The PCIe domain hands the holder the raw capability bytes.** The
  NIF would parse untrusted bytes the intake could not bound against
  the BARs, and virtio's capability format would be read in C as well
  as in Erlang. Decoding once, where configuration space is read, keeps
  one parser and one bound.
* **The holder reads its capabilities through the PCI configuration
  access capability.** That capability lies in configuration space,
  which the holder cannot reach, and exists for the other direction.
* **A record field per virtio structure in the NIF's own form**, the
  structures' offsets as fixed C fields beside the table. The table
  would stop being the one source of where registers are; clusters
  placed by regions keep every name resolving through the table.
* **Per-transport kinds with their own configuration registers.** Five
  registers, but two declarations of each device type's layout
  to keep in step; one cluster placed twice removes the pair.
* **A vector for the configuration and one for the queues**, as FreeBSD
  does. It needs two assigned messages for a function without parts, a
  row the choice of [design-pcie.md](design-pcie.md#the-choice) does not
  have, to save one read per delivery that no measurement yet shows to
  matter; the watch list holds it.
* **Taking the regions' alignment and minimum lengths as parser rules.**
  They would repeat what the open's bound on each register already
  proves, and refuse a device for a property no register depends on.
* **Transitional ids as well.** Two compatibles per kind and a revision
  rule (4.1.2.3) for devices the harness can make non-transitional; the
  kinds list only non-transitional ids.

## Open decisions

None. Which transport each image names for each device, and the display's
devices staying on virtio-mmio in 0.2, are settled in
[Virtio-mmio beside it](#virtio-mmio-beside-it).

## References

The virtio specification, Virtual I/O Device (VIRTIO) Version 1.2,
Committee Specification 01, OASIS,
`https://docs.oasis-open.org/virtio/virtio/v1.2/cs01/virtio-v1.2-cs01.html`,
fetched over HTTPS and read as data, SHA-256
`b58d555d1d5ddaed8589bc147ab5e064ebe4f3d0eb9573d4fcc69cfa45421c40`;
sections 3.1.1, 4.1.2 to 4.1.5 and 6.

FreeBSD `releng/15.1` at `95719d8a895bf8170851e9844d9b4092b1d2b6fe`,
fetched over HTTPS from the project's GitHub mirror, read as data:

| File | SHA-256 |
| --- | --- |
| `sys/dev/virtio/pci/virtio_pci.c` | `551322dffc0141532b963006063164db88d343128419a1413b4e0310eadb7679` |
| `sys/dev/virtio/pci/virtio_pci_modern.c` | `e7069cf875cdf03acade72dc3bd0b686440e8aa47faf1fb7e2350157e2654fe6` |
| `sys/dev/virtio/pci/virtio_pci_modern_var.h` | `6116a0c9f480878ec94d29a6ab998d27c8342787d54b3b7542de952a3ab36fa5` |
| `sys/dev/virtio/pci/virtio_pci_var.h` | `a86009e7d95c45a28852aa7e01b43ae4cf62f9f87b9d266e46e9bc670ee33b6c` |
| `sys/dev/virtio/pci/virtio_pci.h` | `4ddba88aa867579987b81045a1af4ba812f9092eef4af07d8bb8f988cfc5e0d1` |

erXos's own: [design-pcie.md](design-pcie.md),
[design-runtime.md](design-runtime.md#the-device-nif),
[design-generation.md](design-generation.md#register-inputs),
[design-usb.md](design-usb.md#registers-at-offsets-the-controller-reports),
[design-device-dma.md](design-device-dma.md),
[design-recovery.md](design-recovery.md),
[design-fiasco.md](design-fiasco.md#downsides-against-erxoss-kernel).
