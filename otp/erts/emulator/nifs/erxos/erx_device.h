/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * erx_device's effects, in plain C with nothing of ERTS (docs/design-runtime.md, "The device
 * NIF"): the one record each device has for the boot, the mapping of its register window, and
 * the accesses. erx_device_bif.c and erx_device_nif.c turn terms into these calls, and
 * test/guest/native_irq calls them directly.
 *
 * A record is opaque, so these functions alone reach a register window, and each runs the
 * core's check before its access: nothing is left for a caller to remember. A record is
 * written whole, published, and never changes afterwards, so an access takes no lock. A read
 * or a write is one volatile access and never waits.
 */

#ifndef ERX_DEVICE_H
#define ERX_DEVICE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "erx_device_core.h"
#include "erx_device_dma.h"

#define ERX_DEVICE_MAX		8u
#define ERX_DEVICE_LINES_MAX	4u
/* The domain's lines: at most every line of every record, each its own. */
#define ERX_DEVICE_LINE_ENTRIES_MAX	(ERX_DEVICE_MAX * ERX_DEVICE_LINES_MAX)

typedef struct erx_device erx_device_t;

/*
 * Where a device's objects come from. A given device's window, lines and memory are objects
 * its domain was given, which it maps and binds; the system domain's root gives itself the
 * devices it holds that are of a kind erx/device_kinds.h lists, so every device that does DMA
 * is given. A physical one's window and lines are made here, which only the root may, and
 * serve the system domain's UARTs, which do no DMA and have no queue; a stand-in is a hosted
 * test's plain memory and software lines.
 */
typedef enum erx_device_form {
	ERX_DEVICE_FORM_PHYSICAL = 0,
	ERX_DEVICE_FORM_GIVEN,
	ERX_DEVICE_FORM_STAND_IN
} erx_device_form_t;

/*
 * What erx_device:open/1 was given. `base` is where the window starts: a physical address,
 * or for a given device an offset in its window object `window`. `lines` are what
 * erx_irq_create takes as a selector, or for a given device its lines' IRQ objects. A given
 * device that does DMA has `memory`, a contiguous object of `memory_size` bytes, a multiple of
 * the page, that every queue of the device is carved from; `memory_size` is 0 for none and for
 * every other form.
 */
/*
 * A PCIe function's MSI-X route, as its given record carries it (docs/design-pcie.md, "The
 * choice"): the message, the doorbell `address` and value `data`, and the table of `entries`
 * entries at byte `offset` of the device's window, which the NIF writes at the install
 * (docs/design-usb.md, "Install"). `entries` is 0 for a device with no MSI-X route.
 */
typedef struct erx_device_msix {
	uint64_t	address;
	uint32_t	data;
	uint64_t	offset;
	uint32_t	entries;
} erx_device_msix_t;

typedef struct erx_device_spec {
	const char		*peripheral;
	size_t			peripheral_length;
	erx_device_form_t	form;
	uint64_t		window;
	uint64_t		base;
	uint64_t		size;
	uint32_t		line_count;
	uint64_t		lines[ERX_DEVICE_LINES_MAX];
	bool			shared[ERX_DEVICE_LINES_MAX];	/* the record's mark of each line */
	uint64_t		memory;
	uint64_t		memory_size;
	bool			coherent;	/* the device's DMA is cache-coherent, as the record says */
	erx_device_msix_t	msix;
} erx_device_spec_t;

/*
 * Which step of an open failed, where more than one could give its status
 * (docs/design-runtime.md, the device NIF): a spec that does not fit its peripheral, a
 * layout the resolution refused, with the machine at its end (its refusal and what it read;
 * an MSI-X table the open does not bind is ERX_DEVICE_REFUSAL_MSIX there), or
 * the kernel's refusal to map the window or the memory; OTHER for any other step.
 */
typedef enum erx_device_open_step {
	ERX_DEVICE_OPEN_OTHER,
	ERX_DEVICE_OPEN_SPEC,
	ERX_DEVICE_OPEN_LAYOUT,
	ERX_DEVICE_OPEN_MAP_WINDOW,
	ERX_DEVICE_OPEN_MAP_MEMORY
} erx_device_open_step_t;

typedef struct erx_device_open_failure {
	erx_device_open_step_t	step;
	erx_device_resolve_t	layout;		/* ERX_DEVICE_OPEN_LAYOUT's */
} erx_device_open_failure_t;

/* Which element of a register: a plain register takes none, an array one below its count. */
typedef struct erx_device_element {
	bool		indexed;
	uint64_t	index;
} erx_device_element_t;

/*
 * ERX_OK with the device's index. The same spec again is that device again, so a restarted
 * driver finds its record, and the same window with anything else is ERX_EBUSY, as is memory
 * another record holds. Records share what their unit shares
 * (docs/design-shared-devices.md): a window in the pages of a mapped run takes its place in
 * that run's one mapping, and a window whose pages meet a run without being it is
 * ERX_EBUSY; a line another record names is that line's one entry, its IRQ object made
 * once, and a spec that marks it otherwise than the entry, or names a direct line another
 * record names, is ERX_EBUSY. A new run maps its pages, a physical one's made here and a
 * given one's in its window object; a new line's object is made from its selector, or for a
 * given device taken as it is. A given device's memory is mapped whole. A new record's layout
 * is resolved over its window (erx_device_resolve): the bases and counts the device reports and
 * its extended capabilities, each read once. A spec that does not fit its peripheral, whose base
 * misaligns one of its registers, that names a line twice, or whose memory is not whole pages of
 * a given device, is ERX_EINVAL, and so is a device whose layout the resolution refuses. A hosted stand-in,
 * always a new device, is plain memory of the peripheral's size with software objects for
 * lines; elsewhere one is ERX_ENOTSUP. A failure may leave a run or a line made, kept for the
 * boot and taken by the next open that names it. The keys are what the caller interned the
 * table's names as, in the table's order, and may be NULL. The caller serialises opens. A
 * failure other than NULL is given the step that failed (erx_device_open_failure_t); its
 * contents are meaningful only when the open does not return ERX_OK.
 */
int	erx_device_open(const erx_device_spec_t *spec, const uintptr_t *register_keys, const uintptr_t *field_keys,
	    uint32_t *device, erx_device_open_failure_t *failure);
/* The open device with this index, or NULL. */
const erx_device_t *erx_device_get(uint64_t device);
const erx_device_peripheral_t *erx_device_peripheral(const erx_device_t *device);

/* The register or the field with this key, or NULL. */
const erx_device_register_t *erx_device_register_by_key(const erx_device_t *device, uintptr_t key);
const erx_device_field_t *erx_device_field_by_key(const erx_device_t *device, const erx_device_register_t *reg,
		    uintptr_t key);

/*
 * The accesses. Each is false, having touched nothing, for what the table does not allow: the
 * wrong element, an element past what the device has, the wrong direction, bits a word may not
 * set, a register holding a device address. A write of a register with fields the NIF owns
 * reads it first and is false, having written nothing, for a value that would change one of
 * them. The register and the field are the device's own, from the lookups above or from its
 * peripheral.
 */
bool	erx_device_read(const erx_device_t *device, const erx_device_register_t *reg, erx_device_element_t element,
	    uint64_t *value);
bool	erx_device_write(const erx_device_t *device, const erx_device_register_t *reg, erx_device_element_t element,
	    uint64_t value);
bool	erx_device_read_field(const erx_device_t *device, const erx_device_register_t *reg, erx_device_element_t element,
	    const erx_device_field_t *field, uint64_t *value);
bool	erx_device_write_field(const erx_device_t *device, const erx_device_register_t *reg, erx_device_element_t element,
	    const erx_device_field_t *field, uint64_t value);

/*
 * FIFO runs (docs/design-runtime.md, "FIFO runs"): `accesses` accesses in a row of one data
 * port, each one access of the register's declared width, its bytes little-endian at that
 * width and in access order. A run is checked whole before its first access, and is false,
 * having touched nothing, for anything a single access of the register would refuse, for a
 * count outside 1 to ERX_DEVICE_FIFO_ACCESSES_MAX, and for a read appended to more than
 * ERX_DEVICE_FIFO_ACC_MAX bytes; a write run's register holds no field the NIF owns, and each
 * of its words sets writable bits only. A read asks `room` for the run's bytes after its checks
 * and before its first access, and is false, having touched nothing, when room gives none.
 */
#define ERX_DEVICE_FIFO_ACCESSES_MAX	512u
#define ERX_DEVICE_FIFO_ACC_MAX		(64u * 1024u)

/* Where a read run's `bytes` go, or NULL for no room. */
typedef uint8_t	*erx_device_fifo_room_t(void *context, size_t bytes);

bool	erx_device_read_fifo(const erx_device_t *device, const erx_device_register_t *reg, erx_device_element_t element,
	    uint64_t accesses, size_t appended_to, erx_device_fifo_room_t *room, void *context);
bool	erx_device_write_fifo(const erx_device_t *device, const erx_device_register_t *reg, erx_device_element_t element,
	    const uint8_t *bytes, size_t length);

/*
 * The device lock the NIF's queue calls hold, defined by erx_device_nif.c: every driver write
 * BIF takes it around its one call of the accesses above, so no driver write lands inside one of
 * the NIF's sequences (docs/design-device-dma.md, "Register ownership").
 */
void	erx_device_lock(void);
void	erx_device_unlock(void);

/*
 * The configuration accesses (docs/design-generation.md, "Register inputs"): `width` bytes,
 * 1, 2 or 4, at `offset` of one block of a configuration space of the device's peripheral, as
 * erx_device_space_offset allows, so never past the block or the window. Each is false, having
 * touched nothing, for anything else, and a write for a value wider than `width`. The space is
 * the device's own, from erx_device_space_named over its peripheral.
 */
bool	erx_device_config_read(const erx_device_t *device, const erx_device_space_t *space, erx_device_element_t element,
	    uint64_t offset, uint64_t width, uint64_t *value);
bool	erx_device_config_write(const erx_device_t *device, const erx_device_space_t *space, erx_device_element_t element,
	    uint64_t offset, uint64_t width, uint64_t value);
/* How many blocks of the space lie wholly inside the device's window. */
uint32_t	erx_device_space_elements(const erx_device_t *device, const erx_device_space_t *space);

/*
 * How many elements of the register the device has, as its open resolved them: an array's
 * count, its live count where the device reports one, the instances of a capability's cluster
 * that its walk found, and for any other register 1, or 0 in a capability's cluster it did not find.
 */
uint32_t	erx_device_elements(const erx_device_t *device, const erx_device_register_t *reg);

/*
 * Issues one SD command (docs/design-runtime.md, "Issuing an SD command"): the one 32-bit write
 * of `word` to an SD host controller's command register, cmdtm, which the NIF owns. False,
 * having touched nothing, for a device whose peripheral is not sdhci and for a word that
 * erx_device_command_allowed refuses: the NIF arms no ADMA2 queue, so no command it issues
 * starts a DMA transfer.
 */
bool	erx_device_command(const erx_device_t *device, uint64_t word);

/*
 * A field's value in a word already read from the register, with no access to the device.
 * A word wider than the register is refused.
 */
bool	erx_device_field_of(const erx_device_register_t *reg, erx_device_element_t element, const erx_device_field_t *field,
	    uint64_t word, uint64_t *value);

/* The IRQ object of the device's line, false for a line it does not have. */
bool	erx_device_line_irq(const erx_device_t *device, uint64_t line, uint64_t *irq);

/*
 * The line's entry, below ERX_DEVICE_LINE_ENTRIES_MAX, which every record naming the line
 * shares, so its one binding is kept by entry; false for a line the device does not have.
 */
bool	erx_device_line_entry(const erx_device_t *device, uint64_t line, uint32_t *entry);

/* Who binds: erx_device:irq_bind/2, a direct line's driver, or irq_bind_owner/2, a shared line's owner. */
typedef enum erx_device_binder {
	ERX_DEVICE_BINDER_DRIVER = 0,
	ERX_DEVICE_BINDER_OWNER
} erx_device_binder_t;

typedef enum erx_device_bind {
	ERX_DEVICE_BIND_OK = 0,
	ERX_DEVICE_BIND_NO_LINE,	/* the device has no such line */
	ERX_DEVICE_BIND_SHARED,		/* a driver's bind of a shared line */
	ERX_DEVICE_BIND_DIRECT,		/* an owner's bind of a direct line */
	ERX_DEVICE_BIND_BUSY		/* the line is bound through another record */
} erx_device_bind_t;

/*
 * Whether `binder` may bind the device's line, which the line's mark decides and no caller
 * says. `through` is the record and `through_line` its line that the line's entry is bound
 * through, `through` NULL when it is unbound: a bind through that record moves the binding,
 * and through any other it is busy, so a line has one binder.
 */
erx_device_bind_t erx_device_bind_check(const erx_device_t *device, uint64_t line, erx_device_binder_t binder,
		    const erx_device_t *through, uint64_t through_line);

/*
 * Queues (docs/design-runtime.md, "Queues" to "The reset rule"), for a virtio-mmio device of
 * version 2. A queue is state of the device's record for the boot: its split ring's
 * bookkeeping (erx_device_virtio_core.h), its rings and its pool of `size` buffers, in
 * contiguous memory mapped here, whose device addresses nothing outside this file sees. A
 * given device's queues are carved from its one memory object; a physical device has none.
 * The bookkeeping lives in this record alone and the rings are written whole at the install, so a new record over
 * memory a former record and the device wrote never reads what they left. The caller
 * serialises every call below; the register accesses above stay lock-free.
 */
#define ERX_DEVICE_QUEUES_MAX		4u
/* What one erx_device_complete copies before it stops: the entry that crosses it is copied whole. */
#define ERX_DEVICE_COMPLETE_BYTES	65536u
/* The most entries one erx_device_complete reads and completes; the rest wait for the next call. */
#define ERX_DEVICE_COMPLETE_ENTRIES	32u

/*
 * How a frame of erx_device:post_frame (docs/design-runtime.md, "The device NIF") is written:
 * the `length` bytes of `source` to `dst`, which the device does not read before the post's
 * activation, by the layer that made the frame from the terms it walks then, so no frame is
 * gathered anywhere first. That layer checked the frame whole and sized it as `length` before
 * the post, so the write cannot fail.
 */
typedef void	erx_device_fill_t(const void *source, uint8_t *dst, uint32_t length);

/*
 * One segment of a post: bytes the device reads, a length of buffer the device writes, or a
 * region of the record the device reads, which the post writes as the record's region entry
 * (erx_device_region) and for which `data` and `length` are unused. A piece with `fill` is
 * `length` bytes the device reads that `fill` writes from `source`, `data` unused; only a split
 * ring takes one.
 */
typedef struct erx_device_piece {
	bool				device_writes;
	bool				names_region;
	uint32_t			region;		/* with names_region, the region's name */
	const uint8_t			*data;		/* length bytes to copy in when the device reads them */
	erx_device_fill_t		*fill;		/* or what writes them, from source */
	const void			*source;
	uint32_t			length;
} erx_device_piece_t;

/* Where a completion's bytes go: `length` writable bytes the caller made for this tag, never NULL. */
typedef uint8_t	*erx_device_sink_t(void *context, uint64_t tag, uint32_t length);

/*
 * ERX_OK with the queue's name. The device's queue `index`, of `size` entries and as many
 * buffers of `buffer_size` bytes, the size a power of two up to ERX_DEVICE_QUEUE_SIZE_MAX and
 * the pool at most ERX_MEM_CONTIGUOUS_MAX, else ERX_EINVAL. The same queue again is that queue
 * again, posted buffers and all, so a restarted driver finds it, and the same index with
 * another geometry is ERX_EBUSY. A device that is neither virtio-mmio version 2 nor GENET is
 * ERX_ENOTSUP. GENET has two queues, its register ring's two directions: 0 receives and 1
 * transmits, each of ERX_GENET_RING_SIZE buffers, any other index or size ERX_EINVAL, and a
 * pool whose device addresses reach past the form's 40 bits ERX_ERANGE. A
 * given device's queue takes the next pages of its memory, and one they do not fit, or a
 * given device with no memory, is ERX_ERANGE with nothing taken. A new queue is not on the
 * device until erx_device_negotiate installs it. A physical device, a UART, has no queue:
 * ERX_ENOTSUP, with nothing made.
 */
int	erx_device_queue_create(const erx_device_t *device, uint32_t index, uint32_t size, uint32_t buffer_size,
	    uint32_t *queue);

/*
 * Regions (docs/design-runtime.md, "Regions"): memory of the record the device reads whenever
 * a request names it, such as a virtio-gpu resource's backing, kept for the boot and never
 * posted.
 *
 * erx_device_region makes the device's region `index`, the driver's own number for it, of
 * `bytes` rounded up to whole pages, and returns ERX_OK with `*region`, the name posts and
 * erx_memdraw use, one name space for every device of the runtime. A given device takes the
 * pages from its memory at the first page no queue or region took (erx_device_carve_region),
 * a stand-in from plain memory; a new region's bytes are zero.
 *
 * The same index with the same bytes is that region again, and with other bytes ERX_EBUSY.
 * Errors: ERX_EINVAL for no bytes; ERX_ERANGE, taking nothing, for one past the
 * memory's end or longer than the region entry states, or a given device with no memory;
 * ERX_ENOTSUP for a physical device and for one that is not coherent, since no transfer names
 * a region, so nothing would clean it before the device reads it; ERX_ELIMIT past
 * ERX_DEVICE_REGIONS_MAX regions.
 */
#define ERX_DEVICE_REGIONS_MAX		4u

int	erx_device_region(const erx_device_t *device, uint32_t index, uint64_t bytes, uint32_t *region);

/*
 * This domain's mapping of a region, for erx_memdraw's images over it: false for a name no
 * region has. A region is never freed, so the mapping stays valid for the boot. Unlike the
 * calls above it takes no serialisation: a region is published whole before its name exists.
 */
bool	erx_device_region_memory(uint32_t region, uint8_t **base, uint64_t *bytes);

/* A domain holds at most one framebuffer row. */
#define ERX_DEVICE_FRAMEBUFFERS_MAX	1u

/*
 * The framebuffer (docs/design-runtime.md, "The framebuffer"): the pages of a framebuffer
 * record's window object, the memory the board's firmware set up and its display hardware
 * scans out, mapped read and write as the object's device memory, kept for the boot.
 *
 * erx_device_framebuffer maps the object `window` from its first page through the page that
 * holds the framebuffer's last byte, `offset` and `bytes` placing the framebuffer in it, and
 * returns ERX_OK with `*framebuffer`, the name erx_memdraw's store takes. The same window,
 * offset and bytes again is that framebuffer again, and anything else ERX_EBUSY, since a
 * domain holds one framebuffer row. Errors: ERX_EINVAL for no bytes, an offset past the first
 * page, or a length that wraps; the kernel's status for a mapping it refuses, the hosted
 * backend's ERX_ENOTSUP among them.
 */
int	erx_device_framebuffer(uint64_t window, uint64_t offset, uint64_t bytes, uint32_t *framebuffer);

/*
 * The framebuffer's bytes as this domain maps them, from its first byte, for erx_memdraw's
 * store: false for a name no framebuffer has. Like a region's, the mapping stays for the boot
 * and is published whole before its name exists, so the call takes no serialisation.
 */
bool	erx_device_framebuffer_memory(uint32_t framebuffer, volatile uint8_t **base, uint64_t *bytes);

/*
 * Virtio's initialisation, whole, and the reset rule with it: the NIF resets the device,
 * reads the features it offers, accepts the ones erx_split_ring_features allows of those
 * and of `wanted`, has the device confirm them with FEATURES_OK, installs every queue of the device
 * and sets DRIVER_OK. Installing a queue forgets its chains, returns its buffers to its pool,
 * zeroes its rings and gives the device its size, addresses and ready bit. ERX_OK with the
 * accepted features. ERX_ENOTSUP for a device that is not virtio-mmio version 2, offers no
 * VERSION_1 or refuses FEATURES_OK; ERX_EBUSY for a status that does not read 0 after the
 * reset or a queue the device still has ready after it; ERX_ERANGE for a queue larger than
 * the device offers. Every queue of the device stops being ready at the call's start, and a
 * failure after the reset leaves the device FAILED and every queue's post and complete
 * ERX_ECORRUPT until a later negotiation succeeds.
 *
 * GENET's negotiation is its register ring's reset and install (docs/design-device-dma.md,
 * "Install and reset"): both DMA engines stopped, transmit first, both idle reports read,
 * both rings installed and both engines started, receive first. It accepts no features (0)
 * whatever `wanted` says; ERX_EBUSY, with nothing installed, until both directions report the
 * stop, so the driver calls again; ERX_EINVAL for a record without both its queues.
 *
 * xHCI's negotiation is the controller's reset and start, one step a call, as
 * erx_trb_form_start_next decides from the call's one reading (docs/design-usb.md, "Install"):
 * the first call makes the record; ERX_EBUSY until the controller has started, then ERX_OK with
 * no feature accepted, except that the call which ends the controller's reset writes the
 * function's MSI-X table and answers ERX_DEVICE_RESET_DONE, after which the driver masters its
 * function and continues (docs/design-pcie.md, "Who programs what, and when"). A call begins the negotiation, whatever step the record keeps, unless it
 * `continues` it, which only the controller core's retry after ERX_EBUSY does; `wanted` is
 * unused. Virtio's and GENET's negotiations take no steps, each call beginning one, and refuse
 * `continues` with ERX_EINVAL before anything is touched.
 */
#define ERX_DEVICE_RESET_DONE	1	/* not an error: xHCI's reset has ended, master, then continue */

int	erx_device_negotiate(const erx_device_t *device, uint64_t wanted, bool continues, uint64_t *accepted);

/*
 * GENET's confirmed stop without the install (docs/design-device-dma.md, "Stopping without
 * installing"): both queues stop being ready, so nothing is posted on them or completed from
 * them until a negotiation, then the register ring's reset and idle report of
 * erx_device_negotiate, both DMA engines stopped, transmit first, and both idle reports read.
 * ERX_OK once both show the stop; ERX_EBUSY until then, the stop written again at each call.
 * It installs nothing and hands no buffer back: a posted buffer returns to its pool only
 * through a completion or inside erx_device_negotiate. ERX_EINVAL for a record without both
 * its queues; ERX_ENOTSUP for a device of any other form.
 */
int	erx_device_stop_register_ring(const erx_device_t *device);

/* One request of a post: its tag and its `count` pieces. */
typedef struct erx_device_request {
	uint64_t			tag;
	const erx_device_piece_t	*pieces;
	uint32_t			count;
} erx_device_request_t;

/*
 * The bytes one post writes into buffers, each buffer whole, before it stops: the bound a
 * completion has; the first request is posted whatever its buffer's size.
 */
#define ERX_DEVICE_POST_BYTES	ERX_DEVICE_COMPLETE_BYTES

/*
 * Posts `requests` from the first in one publication (docs/design-runtime.md, "Posting many",
 * "The call's bounds"): each request one chain, its pieces, readable before writable, laid end to
 * end in a free buffer of the queue and the readable ones copied in, and one holding; then one
 * activation and one doorbell after them all. A piece naming a region is written as the region's
 * entry and read by the device. Every request is checked whole before any effect, then each is
 * decided in turn against the ledger as the ones before it left it. ERX_OK with `*posted`, at
 * least one: requests are posted while their records, a piece each, total at most
 * ERX_DEVICE_POST_RECORDS, the bytes of their buffers at most ERX_DEVICE_POST_BYTES, and the queue
 * has room. The refusals of a split ring, in order, so a malformed list is ERX_EINVAL on every
 * queue, ready or not, full or broken:
 *   ERX_EINVAL       no such queue of the device, no request or more than ERX_DEVICE_POST_RECORDS,
 *                    or any request with a count outside 1..ERX_DEVICE_CHAIN_MAX, pieces longer
 *                    together than a buffer, an empty piece, one the device reads after one it
 *                    writes, a region piece the device writes or a region the device does not have;
 *   ERX_ECORRUPT     a queue not ready, before its first negotiation or after a failed one, or
 *                    needing a reset;
 *   ERX_EWOULDBLOCK  no room for the first request: no free buffer, too few free descriptors or a
 *                    held available entry;
 *   ERX_EINVAL       a plan of the core the check refuses, a bug of the core: nothing is published,
 *                    and the ring is broken (ERX_ECORRUPT) until a reset takes back any request
 *                    decided before it.
 * Any refusal publishes nothing. On GENET only the transmit queue takes posts, one request a call
 * (TODO.md, GENET's transmit burst), of pieces the device reads, laid end to end in one buffer as
 * one frame; a post on the receive queue, which is standing, or of more than one request is
 * ERX_EINVAL, and so is a frame piece on GENET.
 */
int	erx_device_post_many(const erx_device_t *device, uint32_t queue, const erx_device_request_t *requests,
	    uint32_t count, uint32_t *posted);

/* erx_device_post_many of the one request `tag` and `requested`, ERX_OK when it is posted. */
int	erx_device_post(const erx_device_t *device, uint32_t queue, uint64_t tag, const erx_device_piece_t *requested,
	    uint32_t count);

/*
 * Completes the entries the device has returned, in order, until ERX_DEVICE_COMPLETE_BYTES are
 * copied or ERX_DEVICE_COMPLETE_ENTRIES are completed: each one's bytes go to what `sink` gives for its tag, and its buffer back to the
 * pool. ERX_OK with how many; ERX_EINVAL for no such queue; ERX_ECORRUPT, with none, for a
 * queue needing a reset, which a device's malformed entry makes it: entries before that one
 * are still completed, and the next call reports it. A GENET transmit completion gives each
 * tag with no bytes; a receive completion gives each frame's bytes with its status flags, the
 * low 16 bits of its descriptor's status, as the tag, and hands the buffers back in the same call.
 */
int	erx_device_complete(const erx_device_t *device, uint32_t queue, erx_device_sink_t *sink, void *context,
	    uint32_t *completed);

#ifdef ERX_DEVICE_STAND_IN
/*
 * A hosted stand-in's device side of a queue, which a test drives as a device would, honest or
 * hostile. Each entry goes into the next slot of the used ring: its id is the head the driver
 * made available next, or any id the test names; its length is any the test names. The used
 * index then moves past them all, so a test makes an index ahead of what is in flight by
 * returning more entries than were posted. ERX_EINVAL for no such queue of a stand-in, a queue
 * not installed, or more entries than the queue has.
 */
typedef struct erx_device_used_entry {
	bool		next;		/* the head the driver made available next, not `id` */
	uint32_t	id;
	uint32_t	length;
} erx_device_used_entry_t;

int	erx_device_stand_in_used(const erx_device_t *device, uint32_t queue, const erx_device_used_entry_t *entries,
	    uint32_t count);

/* One frame a test hands a stand-in GENET to receive. */
typedef struct erx_device_frame {
	const uint8_t	*bytes;
	uint32_t	length;
} erx_device_frame_t;

/*
 * A stand-in GENET's engine, which a test runs as the controller would, through the window
 * and the addresses the descriptors hold, and only while the ring and its DMA are enabled:
 * a stopped controller moves nothing and both calls succeed with none. The test fires the
 * line.
 *
 * erx_device_stand_in_transmitted sends every frame posted since its last run, at most a
 * ring's worth: each descriptor's bytes go to `sink`, tagged with the descriptor's index,
 * and the consumer index moves past them. ERX_EINVAL for a device without that ring
 * installed. ERX_ECORRUPT, sending nothing, for a producer index more than a ring ahead; for a
 * descriptor that is not a whole frame with its CRC (start and end of packet and CRC set),
 * whose length is over the ring's buffer size, or whose address does not reach its bytes
 * in the queue's memory: the frames before it are sent to `sink`, counted in `sent` and
 * moved past, and the controller stops at it.
 *
 * erx_device_stand_in_receive fills free receive buffers with `frames` in order, each after
 * the padding RBUF_CTRL's ALIGN_2B asks for, sets each descriptor's status (the length with
 * the padding, start and end of packet) and moves the producer index past them; `taken` is
 * how many fit, fewer than `count` when the ring is full. ERX_EINVAL for a device without
 * that ring installed, RBUF_CTRL asking for the 64-byte status block, which the stand-in
 * does not lay out, or a frame that with its padding is over the ring's buffer size, before
 * anything is taken. ERX_ECORRUPT for a descriptor whose address does not reach the frame's
 * bytes in the queue's memory, the frames before it taken.
 */
int	erx_device_stand_in_transmitted(const erx_device_t *device, erx_device_sink_t *sink, void *context,
	    uint32_t *sent);
int	erx_device_stand_in_receive(const erx_device_t *device, const erx_device_frame_t *frames, uint32_t count,
	    uint32_t *taken);
#endif

#endif /* ERX_DEVICE_H */
