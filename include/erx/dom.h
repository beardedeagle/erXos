/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef ERX_DOM_H
#define ERX_DOM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "erx/abi.h"
#include "erx/cdefs.h"
#include "erx/core/dt.h"
#include "erx/grant.h"
#include "erx/sched.h"

/*
 * The domain library's pure core (docs/design-system.md, "The domain
 * library" and "Creating a domain"). The library is the one party that
 * creates, installs into and ends domains; this core decides how. It
 * reads no hardware or global state: every decision is a function of a
 * copied specification and the caller's view of the machine, and the
 * result is a plan, a list of steps that the apply phase performs in
 * order. It builds for the host, where its tests and fuzz target run.
 *
 * Who may do what:
 * - only the three planning entries below build an erx_dom_origin_t, each
 *   from its own source, so no caller hands the planner an origin; a
 *   source check keeps the origin kinds out of every other file, and
 *   another the callers of the configured and partial-boot entries
 *   (tools/lib/erx/chokepoint_rules/dom.rb);
 * - every install a plan makes is drawn from erx_dom_grants, which has
 *   no row for an IPC gate, so a plan that installs one fails
 *   erx_dom_plan_check (the one installer, A7);
 * - every object a plan creates is charged to a budget the same plan
 *   carved, so undoing a creation is destroying those budgets (A4).
 */

#define ERX_DOM_SPEC_VERSION	1u
/* The last id the domain service's counter hands out. */
#define ERX_DOM_ID_MAX		UINT32_C(0xfffffffe)
/* A domain name, an identifier (docs/design-system.md, "Identifiers"). */
#define ERX_DOM_NAME_MAX	ERX_IDENTIFIER_MAX

/*
 * The environment a display domain gains from its display record
 * (docs/design-display.md, "A display's session"): one word per key of
 * abi/manifest.txt's display keys, KEY=VALUE with its NUL, the display's
 * name, its policy's member name, its idle times in decimal seconds and
 * its palette's member name. ERX_DOM_DISPLAY_WORDS_MAX is the five at their
 * longest, the name at ERX_DOM_NAME_MAX bytes, the policy at
 * ERX_MF_DISPLAY_POLICY_NAME_MAX, each time at ten digits and the palette at
 * ERX_MF_DISPLAY_PALETTE_NAME_MAX; each sizeof counts its key's '=' and the word's
 * NUL.
 */
#define ERX_DOM_DISPLAY_WORDS_MAX					\
	(sizeof(ERX_DISPLAY_KEY_STRING "=") + ERX_DOM_NAME_MAX +		\
	    sizeof(ERX_DISPLAY_POLICY_KEY_STRING "=") + ERX_MF_DISPLAY_POLICY_NAME_MAX +	\
	    sizeof(ERX_DISPLAY_IDLE_DIM_KEY_STRING "=4294967295") +	\
	    sizeof(ERX_DISPLAY_IDLE_OFF_KEY_STRING "=4294967295") +	\
	    sizeof(ERX_DISPLAY_PALETTE_KEY_STRING "=") + ERX_MF_DISPLAY_PALETTE_NAME_MAX)

/*
 * The environment words a session gains at its start, after its
 * template's: principal=N, its principal's number in decimal, which its
 * export's /etc/passwd and /etc/group name (docs/design-programs.md,
 * "Users and files"), and display=NAME, its start's display, its default
 * display (docs/design-display.md, "Choosing a display").
 * ERX_DOM_SESSION_WORDS_MAX is the two at their longest, the number at
 * ten digits and the name at ERX_DOM_NAME_MAX bytes; each sizeof counts
 * its key's '=' and the word's NUL.
 */
#define ERX_DOM_SESSION_WORDS_MAX					\
	(sizeof(ERX_PRINCIPAL_KEY_STRING "=4294967295") +		\
	    sizeof(ERX_DISPLAY_KEY_STRING "=") + ERX_DOM_NAME_MAX)

/* Origin kinds; zero is no origin, so a zeroed origin fails planning. */
#define ERX_DOM_REQUEST		1u
#define ERX_DOM_CONFIGURED	2u
#define ERX_DOM_PARTIAL_BOOT	3u
#define ERX_DOM_SESSION		4u

/* Specification and record flags. */
#define ERX_DOM_SECRET		0x1u	/* the vault's; refused in Phase 1b-A */
#define ERX_DOM_SPACES		0x2u	/* holds SPACES, with a sub-space group */
#define ERX_DOM_FLAGS_KNOWN	(ERX_DOM_SECRET | ERX_DOM_SPACES)

/* What a plan reserves on a budget for one bell, an IRQ object. */
#define ERX_DOM_BELL_BYTES	ERX_PAGE_SIZE
/* The most devices one configured domain holds, in all its units. */
#define ERX_DOM_DEVICES_MAX	8u
/*
 * The most drives one configured domain's devices carry (docs/design-fiasco.md,
 * "Drive records"), the manifest check's bound: usb_drives_max on a USB
 * domain's controllers, and one for a block drive's holder, which holds that
 * device alone.
 */
#define ERX_DOM_DRIVES_MAX	ERX_USB_DRIVES_MAX
/* The most gives a creation plan holds: one per unit, and a unit has a device. */
#define ERX_DOM_GIVES_MAX	ERX_DOM_DEVICES_MAX
/* The most register windows, one per page run, and IRQ objects, one per
 * line, that one unit's give makes. */
#define ERX_DOM_UNIT_WINDOWS_MAX	8u
#define ERX_DOM_UNIT_LINES_MAX	8u
/* The most steps a creation plan holds: its own and a GIVE step per unit. */
#define ERX_DOM_PLAN_STEPS_MAX	(44u + ERX_DOM_GIVES_MAX)
/* The fields of erx_runtime_limits_t a request may leave out; dom_core.c
 * pins the layout, so a new field fails the build until it is handled. */
#define ERX_DOM_LIMITS_FIELDS	11u
#define ERX_DOM_LIMITS_ALL	((UINT32_C(1) << ERX_DOM_LIMITS_FIELDS) - 1)

typedef struct erx_dom_origin {
	uint32_t	kind;		/* ERX_DOM_REQUEST, ERX_DOM_CONFIGURED,
					 * ERX_DOM_PARTIAL_BOOT or ERX_DOM_SESSION */
	uint32_t	record;		/* REQUEST: ERX_MF_NONE; otherwise the
					 * index in the origin's manifest table */
} erx_dom_origin_t;

/*
 * A domain's domain pid, the system domain's process that stands for it
 * (docs/design-domains.md, "Domain lifecycle"), as the ID and Serial of
 * NEW_PID_EXT: the domain service makes it before the plan, and the boot
 * page names it. ERX_DOM_PID_NONE where nothing does, as for a domain with
 * no system connection or a plan made only to be checked.
 */
typedef struct erx_dom_pid {
	uint32_t	number;
	uint32_t	serial;
} erx_dom_pid_t;

#define ERX_DOM_PID_NONE	((erx_dom_pid_t){ 0, 0 })

typedef enum erx_dom_state {
	ERX_DOM_FREE,		/* no domain; id is 0 */
	ERX_DOM_BUILDING,	/* plan being applied */
	ERX_DOM_BUILT,		/* built; first thread waiting for erx_dom_start */
	ERX_DOM_RUNNING,
	ERX_DOM_ENDED		/* stopped; own budget destroyed; reported;
				 * outer budget and crash area kept until
				 * erx_dom_retire frees the record */
} erx_dom_state_t;

typedef enum erx_dom_end_kind {
	ERX_DOM_END_NONE,	/* no end yet: a record's stop until the library
				 * stops its space, so a zeroed stop is none */
	ERX_DOM_END_HALT,	/* the space stopped itself with a halt status */
	ERX_DOM_END_CRASH,	/* the space stopped itself with ERX_EXIT_CRASH */
	ERX_DOM_END_FAULT,	/* a thread faulted; the library stopped the space */
	ERX_DOM_END_STOPPED	/* the library stopped it on request */
} erx_dom_end_kind_t;

typedef struct erx_dom_end {
	erx_dom_end_kind_t	kind;
	int64_t			status;	/* HALT: the status; FAULT: the fault kind */
} erx_dom_end_t;

/* One domain record (docs/design-system.md, "The domain library's records"). */
typedef struct erx_dom {
	uint32_t	id;		/* the domain id; 0 for a free record */
	uint32_t	principal;
	erx_dom_origin_t origin;	/* immutable creation source and manifest row */
	erx_dom_state_t	state;
	uint32_t	flags;		/* ERX_DOM_SECRET, ERX_DOM_SPACES */
	erx_cap_t	budget;		/* its own budget, carved from its principal's */
	erx_cap_t	outer;		/* its outer budget, carved beside it */
	erx_cap_t	space, group;
	erx_cap_t	spaces_group;	/* ERX_DOM_SPACES: its sub-space group */
	erx_cap_t	crash;		/* its crash area, charged to its outer budget */
	erx_cap_t	bootinfo;	/* its boot information page */
	erx_cap_t	sealing;	/* the vault's mapping of the sealing page */
	erx_cap_t	first_thread;
	uint32_t	system_connection;	/* its connection to the system domain */
	uint32_t	connections;	/* its connections quota, the spec's */
	erx_grant_t	grant;		/* its group's grant, the spec's: a living
					 * configured domain's counts against
					 * system's reserve */
	uint64_t	own_bytes;	/* bytes its own budget took of its principal's,
					 * which its retire gives back */
	uint64_t	outer_bytes;	/* bytes its outer budget took, which go back
					 * with the outer budget's destroy */
	uint32_t	labels;		/* bell labels its event table has taken: the
					 * system connection's is 1, and each
					 * connection's bell takes the next */
	erx_dom_end_t	stop;		/* the stop the library made: FAULT with
					 * the kind, or STOPPED; NONE until it
					 * stops the space */
	erx_fault_t	fault;		/* the fault record a FAULT stop came
					 * from, the kernel's own; zero for any
					 * other stop */
	erx_dom_end_t	end;		/* classified end, once ERX_DOM_ENDED */
	erx_fault_t	record;		/* the record that ended it */
} erx_dom_t;

/*
 * The remains of a retired domain whose connection a survivor still holds
 * (docs/design-system.md, "The domain library's records"): its outer
 * budget, the parent of the child budgets of the connection rows naming
 * id and of nothing else, still carved from its principal's. It is no
 * domain record and counts against no record, domain quota or own
 * budget; the disconnect of the last row naming id destroys it.
 */
typedef struct erx_dom_remains {
	uint32_t	id;		/* the retired domain's; 0 for a free row */
	uint32_t	principal;
	erx_cap_t	outer;
	uint64_t	bytes;		/* the outer budget's, given back at its destroy */
} erx_dom_remains_t;

/* One connection row; a is ERX_SYSTEM_DOMAIN_ID for a system connection. */
typedef struct erx_dom_connection {
	uint32_t	number;		/* 0 for a free row */
	uint32_t	a, b;		/* domain ids */
	erx_cap_t	budget_a;	/* a's child budget; ERX_CAP_NULL when a is 4 */
	erx_cap_t	budget_b;	/* b's; when a is 4 it holds both sides and bells */
	erx_cap_t	side_a;		/* a's side, which b reads */
	erx_cap_t	side_b;		/* b's side, which a reads */
	erx_cap_t	bell_a;		/* bound to a's group */
	erx_cap_t	bell_b;		/* bound to b's group */
	erx_cap_t	area;		/* the pixel area, or ERX_CAP_NULL: area_reader
					 * maps it read-only, the other party writes
					 * it, and it is charged to area_reader's
					 * child (docs/design-display.md, "The
					 * pixel area") */
	uint32_t	area_reader;	/* a or b; 0 without an area */
	bool		closing;
} erx_dom_connection_t;

/*
 * One device record, one per entry of the root resource's device list
 * (docs/design-system.md, "Devices"). Everything but memory is charged to
 * the holder's own budget, so it dies at the holder's end, and a holder
 * that names no living domain holds nothing.
 */
typedef struct erx_dom_device {
	uint32_t	index;		/* its catalogue entry's: the manifest's
					 * device row */
	uint32_t	holder;		/* the living domain it is given to; 0 for none */
	erx_cap_t	resource;	/* the carved resource */
	/* Its unit's register windows and IRQ objects, which one give makes
	 * for the whole unit (erx_dom_unit_plan_t): in the record of the
	 * unit's first device alone, so each object has one record that
	 * destroys it; ERX_CAP_NULL in every other record of the unit. */
	erx_cap_t	windows[ERX_DOM_UNIT_WINDOWS_MAX];
	erx_cap_t	irqs[ERX_DOM_UNIT_LINES_MAX];
	erx_cap_t	dma;		/* confined: its DMA window; else ERX_CAP_NULL */
	erx_cap_t	memory;		/* unconfined: its contiguous memory, made at
					 * its first give, charged to the system
					 * domain and kept for the boot; else
					 * ERX_CAP_NULL */
	/* A PCIe function's setting (docs/design-pcie.md, "Records"): its
	 * give writes the route and the message its MSI object's creation
	 * returned, and the mode stays off; all zero for every other device. */
	erx_pcie_setting_t setting;
} erx_dom_device_t;

/* A page-aligned range of device addresses. */
typedef struct erx_dom_range {
	uint64_t	base, size;
} erx_dom_range_t;

/*
 * A drive window on a device (docs/design-drives.md, "How the grant reaches
 * the media domain"): its drive number, below ERX_MF_NONE, and the
 * configured row that holds the window, the drive grant's grantee. Both
 * are the manifest's, never a report's.
 */
typedef struct erx_dom_drive {
	uint32_t	number;
	uint32_t	holder;
} erx_dom_drive_t;

/*
 * One entry of the device service's catalogue: what a give makes for the
 * device in the creation of the configured row its unit is placed on, and
 * where the manifest places it. The boot view builds one per row of the
 * manifest's device table, in its order, so an entry's index is its
 * manifest device row; on Fiasco the give's window and line objects
 * come from the entry at that index. Its ranges are the pages its
 * register window touches, and the view admits only a placement that
 * gives each unit whole to one holder (erx_dom_view_build).
 *
 * The firmware's device tree's facts join the entry once, before any
 * give (docs/design-device-tree.md, "Facts into records"): the root
 * reads them for each row that asks (erx_boot_row_asks) into asked and
 * facts, and sets memory to what they admit (erx_boot_dma_memory). Every
 * give's record and DMA memory, the root's own and each holder's, are
 * computed from the entry, and nothing else reads the tree.
 */
typedef struct erx_dom_device_entry {
	uint32_t	unit;		/* the manifest's unit row it belongs to */
	uint32_t	row;		/* the configured row its unit is placed
					 * on; ERX_MF_NONE for the system domain */
	uint32_t	role;		/* ERX_MF_DEVICE_ROLE_* */
	/* Its holder's record words (erx/device_kinds.h): the ROLE and the
	 * CMSIS-SVD PERIPHERAL; NULL for a framebuffer row, which has a record
	 * of its own, and for a kind no runtime drives, which its holder holds
	 * with no record and no window (erx_dom_entry_driven). */
	const char	*role_word, *peripheral;
	/* Its kind's compatible string (erx/device_kinds.h), NULL exactly
	 * when role_word is NULL; and its unit's name, an identifier of 1 to ERX_DOM_NAME_MAX
	 * bytes in the manifest's strings, which outlive the view. */
	const char	*compatible;
	const char	*unit_name;
	uint32_t	unit_name_len;
	/* Its device-tree path in the manifest's strings, path_len bytes, the
	 * PATH of its record: the reader checks a driven row's as a node path
	 * the record holds (erx_boot_device_path_valid) and no other row's; 0
	 * bytes for a row of another selector. */
	const char	*path;
	uint32_t	path_len;
	/* A PCIe function's position, set only when selector is
	 * ERX_MF_SELECTOR_PCI (docs/design-pcie.md, "The catalogue and
	 * gives"): bridge is its host bridge's entry, a device-tree row of
	 * role configuration, and bus, device and function its place there,
	 * by which its bridge's catalogue finds its layout; dma_limit is its
	 * row's DMA limit, a CPU address, exclusive, that cuts its bridge's
	 * DMA range (docs/design-pcie.md, "DMA"), 0 for none. Its
	 * DMA facts are its bridge's node's, read as the function's
	 * (ERX_DT_ROW_PCIE). */
	uint32_t	selector;	/* its manifest row's, ERX_MF_SELECTOR_* */
	uint32_t	bridge;
	uint8_t		bus, device, function;
	uint64_t	dma_limit;
	uint64_t	offset;		/* its registers' offset into ranges[0] */
	uint64_t	size;		/* and their bytes, as the manifest gives them */
	uint32_t	clock;		/* its clock in hertz, as the manifest gives
					 * it; 0 for a device whose driver
					 * reads none */
	bool		power_line;	/* its manifest row carries a power line's
					 * times, so its rows are the line's phases
					 * (docs/design-bluetooth.md, "The power
					 * line") */
	uint32_t	lines[ERX_DEVICE_IRQS_MAX];	/* each line, as the platform's
						 * controller numbers it */
	uint32_t	nranges;	/* at most ERX_DEVICE_RANGES_MAX */
	uint32_t	nlines;		/* at most ERX_DEVICE_IRQS_MAX */
	erx_dom_range_t	ranges[ERX_DEVICE_RANGES_MAX];	/* its register ranges */
	bool		confined;	/* it has an IOMMU stream, so a DMA window */
	uint64_t	memory;		/* unconfined: the contiguous memory the
					 * platform reserves for it, bytes, which
					 * the tree's facts set to what they
					 * admit; 0 for none */
	bool		asked;		/* the root read facts for it */
	erx_dt_device_t	facts;		/* the tree's answer, when asked */
	/*
	 * A framebuffer row (role ERX_MF_DEVICE_ROLE_FRAMEBUFFER).
	 *
	 * window is the whole pages its manifest row names, which its
	 * framebuffer must lie in. The entry has no register range and never a
	 * line. The root reads the framebuffer's facts from the tree
	 * (erx_dt_framebuffer) and places it with erx_dom_view_framebuffer
	 * (erx/dom_lib.h), which keeps the facts in framebuffer and its format's
	 * name, a fixed word of the reader's table, in format.
	 *
	 * A placed framebuffer (erx_boot_framebuffer_place) has ranges[0] its
	 * pages, offset and size the framebuffer in them, so a give windows
	 * those pages only. An unplaced one keeps no range: its give makes no
	 * object and writes no record. Facts nothing wrote are all zero and
	 * never placed.
	 *
	 * Every other row has window and framebuffer zero and format NULL.
	 */
	erx_dom_range_t	window;
	erx_dt_framebuffer_t framebuffer;
	const char	*format;
	/*
	 * Each drive window on it (docs/design-fiasco.md, "Drive records"), in
	 * the window table's order; only a usb or block row has any
	 * (boot_drives). Each give of the entry writes one -erx_record drive
	 * ROLE N per drive, ROLE its role's name, into its holder's arguments
	 * (erx_dom_args).
	 */
	erx_dom_drive_t	drives[ERX_DOM_DRIVES_MAX];
	uint32_t	ndrives;
} erx_dom_device_entry_t;

/*
 * A host bridge's catalogue of PCIe functions (docs/design-pcie.md,
 * "Records", "The catalogue and gives"). facts is the bridge's record: its
 * buses, windows and inbound windows the tree's (erx_dt_bridge), its index, flags and
 * places the manifest's. A layout is a function as the bridge's placing
 * report gave it, its record's state that report's, with the latest report's state
 * (0 when the latest report did not list it) and whether that report
 * listed it with its layout. A bridge with no layouts takes the next
 * report's as its placing report. A bridge marked firmware_lost gives no
 * function, and shows every one not_ready, for the rest of the boot
 * (docs/design-usb.md, "The VL805's firmware"). answered is the domain id
 * of the PCIe incarnation whose report the device service last answered,
 * 0 for none; ids are never reused in a boot, so an ended incarnation's
 * names no living holder (docs/design-pcie.md, "Concurrency").
 */
typedef struct erx_dom_pci_layout {
	erx_pcie_function_t record;
	uint8_t		state;		/* the latest report's ERX_PCIE_STATE_*; 0 for none */
	bool		confirmed;
} erx_dom_pci_layout_t;

typedef struct erx_dom_pci_bridge {
	erx_pcie_bridge_t facts;
	bool		firmware_lost;
	uint32_t	answered;
	uint32_t	nlayouts;	/* at most ERX_PCIE_FUNCTIONS_MAX */
	erx_dom_pci_layout_t layouts[ERX_PCIE_FUNCTIONS_MAX];
} erx_dom_pci_bridge_t;

/* Why erx_dom_pci_report refused a report: the record, by its index in the report, and its field. */
typedef struct erx_dom_pci_refusal {
	uint32_t	record;
	const char	*field;
} erx_dom_pci_refusal_t;

/*
 * One record of a report as its sender handed it: the bytes of an
 * erx_pcie_function (erx_pcie_function_encode), not yet read. A sender's
 * value that is no byte string at all is handed as no bytes.
 */
typedef struct erx_dom_pci_record {
	const uint8_t	*bytes;
	size_t		size;
} erx_dom_pci_record_t;

/*
 * The library's intake of a report on bridge's functions, count records as
 * their sender handed them (docs/design-pcie.md, "The catalogue and
 * gives"), against the catalogue's nentries entries, whose register
 * ranges no BAR may meet. It decides every layout from the whole report and
 * only then writes them all. A bridge with no layouts takes the report's records
 * as its layouts, each with its state, only if every placed memory BAR is aligned to its span,
 * lies whole inside one of the bridge's memory windows and meets no other
 * span and no entry's register range, and every MSI-X table lies inside
 * its BAR's hardware size. A bridge with layouts confirms a layout whose record,
 * both without their states, the report repeats, and unconfirms every other. Every
 * layout takes the report's state, or none, and not_ready on a bridge marked
 * firmware_lost. ERX_EINVAL, with *refusal naming the record and field,
 * every layout unconfirmed and nothing else written: a record of another bridge, at a bus outside its range,
 * a device or function past its bound or at a place another record holds, of a state or BAR outside its
 * sets (a size past ERX_PCIE_BAR_SIZE_LOG2_WIDE, or past ERX_PCIE_BAR_SIZE_LOG2_MAX on a placed BAR; a
 * placed BAR not memory; a placed 32-bit BAR past 4 GiB; a ready function's memory BAR not placed), a 64-bit BAR whose upper half is not absent, more than
 * ERX_PCIE_FUNCTIONS_MAX records (field functions, record count), a record
 * not ERX_PCIE_FUNCTION_SIZE bytes (field record), or, to a bridge with no
 * layouts, any placement check above. records is read only when count is
 * within ERX_PCIE_FUNCTIONS_MAX, so a caller may hand none past it.
 */
erx_status_t	erx_dom_pci_report(erx_dom_pci_bridge_t *bridge, const erx_dom_device_entry_t *entries,
		    uint32_t nentries, const erx_dom_pci_record_t *records, uint32_t count,
		    erx_dom_pci_refusal_t *refusal) ERX_WARN_UNUSED_RESULT;

/*
 * The CPU range of a placed memory BAR, its span (its hardware size
 * rounded up to whole pages) from its PCI address translated by the one
 * memory window of facts that holds it whole (docs/design-pcie.md, "The
 * catalogue and gives"); false when none does, and for a BAR not placed or
 * not memory.
 */
bool		erx_dom_pci_bar_cpu(const erx_pcie_bridge_t *facts, const erx_pcie_bar_t *bar,
		    erx_dom_range_t *cpu);

/*
 * The layout of the function at bus, device and function a give may give:
 * one the bridge holds, which its latest report confirmed and found ready,
 * on a bridge not marked firmware_lost; NULL for any other, which a give gives nothing for.
 */
const erx_dom_pci_layout_t *erx_dom_pci_givable(const erx_dom_pci_bridge_t *bridge, uint8_t bus,
		    uint8_t device, uint8_t function);

/*
 * The bridge's firmware notification answered status (docs/design-usb.md,
 * "The VL805's firmware"): ERX_ETIMEDOUT marks it firmware_lost, which
 * nothing clears in the boot, since the kernel answers every later
 * notification of the boot the same way; any other status leaves it.
 */
void		erx_dom_pci_firmware(erx_dom_pci_bridge_t *bridge, erx_status_t status);

/*
 * The route a give of function, the layout of entry's place, chooses
 * (docs/design-pcie.md, "The choice"): intx when the row names a line, a
 * closed bus's; else msi when the function has MSI whose per-vector mask,
 * if any, is at the offset a 64-bit capability gives; else msix when it has
 * MSI-X; else none, and its driver polls. ERX_PCIE_ROUTE_*.
 */
uint8_t		erx_dom_pci_route(const erx_dom_device_entry_t *entry, const erx_pcie_function_t *function);

/*
 * The layout a give of PCIe function entry gives, from the nbridges
 * catalogues of bridges (docs/design-pcie.md, "The catalogue and gives"),
 * with its bridge's record in *facts: the catalogue naming entry's bridge
 * gives it (erx_dom_pci_givable), its identity is entry's compatible
 * string, pci and the vendor and device id in four lowercase hexadecimal
 * digits each, and on a closed bridge its place is listed and its reported
 * pin is the place's (docs/design-pcie.md, "The closed bus"). NULL for any
 * other, which its give gives nothing for, as a device the machine lacks.
 */
const erx_dom_pci_layout_t *erx_dom_pci_given(const erx_dom_pci_bridge_t *bridges, uint32_t nbridges,
		    const erx_dom_device_entry_t *entry, const erx_pcie_bridge_t **facts);

/*
 * Whether a runtime drives entry: a device of a kind (erx/device_kinds.h,
 * whose every row names a role word and a peripheral, set together) or a
 * framebuffer row. A driven device's give makes its windows and memory,
 * and its holder's boot page carries its record, -erx_record given or -erx_record
 * framebuffer; an unplaced framebuffer is driven but has no range yet, so
 * its give makes no window and writes no record. A device of no kind is
 * held with its unit, not driven: no record, so no driver opens it, and
 * no window, DMA window or memory (docs/design-shared-devices.md, "The
 * unit rule").
 */
static inline bool
erx_dom_entry_driven(const erx_dom_device_entry_t *entry)
{
	return (entry->role_word != NULL ||
	    entry->role == ERX_MF_DEVICE_ROLE_FRAMEBUFFER);
}

/*
 * A creation specification: the domain service's description of a domain,
 * a fixed layout built only by an origin constructor
 * (docs/design-system.md, "The domain library"). name is the domain's
 * identifier, its node name before the @ and the host. strings holds args_len
 * bytes of NUL-separated arguments, then env_len bytes of NUL-separated
 * environment.
 */
typedef struct erx_dom_spec {
	uint32_t	version;	/* ERX_DOM_SPEC_VERSION */
	uint32_t	id;		/* allocated by the domain service; nonzero, unused */
	uint32_t	name_len;	/* 1 to ERX_DOM_NAME_MAX */
	char		name[ERX_DOM_NAME_MAX];
	uint32_t	principal;
	erx_dom_pid_t	domain_pid;	/* made by the domain service before the plan */
	erx_dom_origin_t origin;	/* set by the library's origin constructor */
	uint32_t	flags;		/* ERX_DOM_SECRET, ERX_DOM_SPACES */
	uint32_t	release;	/* index of the release's first file in the boot image */
	uint32_t	release_files;	/* number of files in its slice */
	uint32_t	runtime;	/* index of the runtime image file */
	uint64_t	memory;		/* its own budget's guarantee and cap, bytes */
	uint64_t	outer;		/* its outer budget's guarantee and cap, bytes */
	erx_grant_t	grant;		/* the domain group's grant */
	erx_grant_t	spaces;		/* ERX_DOM_SPACES: the sub-space group's grant */
	erx_runtime_limits_t runtime_limits;	/* complete startup values */
	uint32_t	lane;		/* data area of the lane the domain reads */
	uint32_t	connections;	/* its connections quota, sizing the reserve */
	uint32_t	system_lane;	/* data area of the lane the system domain reads */
	uint32_t	crash;		/* crash area size; zero for none */
	/*
	 * The band its threads run at and the band of every space below it,
	 * set by the origin constructor (docs/design-fiasco.md, "Bands").
	 */
	erx_band_t	band;
	erx_band_t	space_band;
	uint32_t	args_len;
	uint32_t	env_len;	/* args_len + env_len <= ERX_BOOT_STRINGS_MAX */
	char		strings[ERX_BOOT_STRINGS_MAX];
} erx_dom_spec_t;

/*
 * A principal's view: its budget, quotas and resolved profiles. The library
 * keeps one for each principal of the system manifest, by its principal
 * index (erx_dom_view_t's principals).
 */
typedef struct erx_dom_principal {
	uint32_t	number;		/* 0 for none */
	uint64_t	memory;		/* its budget, from which domain budgets carve */
	uint64_t	carved;		/* what its domains' budgets hold now */
	uint32_t	domains_max;	/* its domain quota */
	uint32_t	domains;	/* its living domains */
	erx_grant_t	share;		/* its group's grant under users */
	erx_runtime_limits_t default_limits;
	erx_runtime_limits_t ceiling_limits;
} erx_dom_principal_t;

/*
 * One file of the boot image as the library sees it: its entry kind and
 * flags, and for an image its manifest's flags and whether its manifest
 * and ABI version passed the boot's checks.
 */
typedef struct erx_dom_file {
	uint8_t		kind;		/* ERX_ENTRY_FILE, _IMAGE, _DIRECTORY */
	uint8_t		flags;		/* ERX_ENTRY_SYSTEM, ERX_ENTRY_SEAL */
	bool		image_ok;	/* image: manifest and ABI version accepted */
	uint32_t	image_flags;	/* image: ERX_IMAGE_JIT */
	uint64_t	offset;		/* its bytes' offset in the archive, and */
	uint64_t	size;		/* their count: a release slice's span */
} erx_dom_file_t;

/*
 * The display a configured row serves: the manifest's display record of the
 * windows service whose server the row is (property 18 of
 * docs/design-system.md gives such a row exactly one), with the service's
 * name, which is the display's. Each creation of the domain puts it in the
 * domain's environment after the row's own words (ERX_DOM_DISPLAY_WORDS_MAX).
 */
typedef struct erx_dom_display {
	const char	*name;		/* in the manifest's strings, which outlive */
	uint32_t	name_len;	/* the view; 0 for a row that serves no display */
	uint32_t	policy;		/* ERX_MF_DISPLAY_POLICY_SINGLE or _RIO */
	uint32_t	idle_dim_s;	/* seconds idle before the panel dims, 0 never */
	uint32_t	idle_off_s;	/* and before it turns off, 0 never */
	uint32_t	palette;	/* ERX_MF_DISPLAY_PALETTE_LIGHT or _DARK */
} erx_dom_display_t;

/* A checked configured-domain row of the system manifest. */
typedef struct erx_dom_configured {
	uint32_t	principal;
	uint32_t	flags;		/* ERX_DOM_SPACES */
	uint32_t	release, release_files, runtime;
	uint64_t	memory, outer;
	erx_grant_t	grant, spaces;
	erx_runtime_limits_t runtime_limits;
	uint32_t	lane, connections;
	erx_band_t	band;		/* its limits record's */
	/* What the domain service reads of the row (erx_domain_lib:configured/0). */
	const char	*name;		/* an identifier in the manifest's strings, */
	uint32_t	name_len;	/* which outlive the view; <= ERX_DOM_NAME_MAX */
	uint32_t	kind;		/* ERX_MF_SERVICE or ERX_MF_SECRET */
	uint32_t	restarts;	/* its restart intensity: at most restarts */
	uint32_t	restart_period_s; /* within this many seconds */
	uint32_t	place;		/* its place in the boot order, from 0 */
	/* Its arguments and environment, NUL-terminated words in the manifest's
	 * strings as a request's are in its own; args_len + env_len <=
	 * ERX_BOOT_STRINGS_MAX. A pointer is NULL only with its length 0. */
	const char	*args, *env;
	uint32_t	args_len, env_len;
	erx_dom_display_t display;
} erx_dom_configured_t;

/*
 * A checked session template of the system manifest (property 14 of
 * docs/design-system.md), from which each session of its principal is made
 * on request. It is no configured row, so nothing the boot plans reaches it.
 * The view holds at most one per principal, in principal order.
 */
typedef struct erx_dom_template {
	uint32_t	principal;	/* its principal's number, from 1 */
	/* Its limits, resolved from its limits record as a configured row's. */
	uint32_t	flags;		/* ERX_DOM_SPACES */
	uint64_t	memory, outer;
	erx_grant_t	grant, spaces;
	erx_runtime_limits_t runtime_limits;
	uint32_t	lane, connections;
	erx_band_t	band;		/* its limits record's; an app's session ignores it */
	uint32_t	release, release_files, runtime;
	/* Its arguments and environment, as a configured row's. */
	const char	*args, *env;
	uint32_t	args_len, env_len;
} erx_dom_template_t;

/*
 * A checked service row of the system manifest: its public name, unique
 * per server; its server, a configured row or ERX_MF_NONE for the system
 * domain; and the interface it serves, an abi/services number (ERX_SERVICE_*),
 * by which the system domain finds a holder's driver-control facet. What the
 * domain service reads of it (erx_domain_lib:configured/0).
 */
typedef struct erx_dom_service {
	const char	*name;		/* an identifier in the manifest's strings, */
	uint32_t	name_len;	/* which outlive the view; <= ERX_DOM_NAME_MAX */
	uint32_t	server;		/* a configured row, or ERX_MF_NONE */
	uint32_t	interface;	/* its abi/services interface number */
} erx_dom_service_t;

/*
 * A checked parameter of a facet row: a value of a parameter its service
 * declares (erx_service_parameters, erx/abi.h), of the declared kind and
 * within the declared bound. An integer or boolean is in scalar, a
 * boolean 0 or 1 and an i64 as its two's complement bits; text and bytes
 * lie in the manifest's strings, which outlive the view; a device
 * reference is the index of its row in the view's devices.
 */
typedef struct erx_dom_parameter {
	const erx_service_parameter_t *declared;	/* its name, kind and bound */
	uint64_t	scalar;
	const uint8_t	*bytes;		/* text or bytes kinds; NULL otherwise */
	uint32_t	bytes_len;
	uint32_t	index;		/* a device reference; 0 otherwise */
} erx_dom_parameter_t;

/*
 * A checked facet row: a grant of a service to its grantee, the system
 * domain, a configured row or a session template, never the service's own
 * server, with the grant's limits and its parameters in number order: each
 * declared parameter once, except a set, whose elements are consecutive
 * entries in ascending order. A session template takes facets of configured domains'
 * services, which their servers grant each session made from it, and of
 * the system domain's, which the domain service grants each such session
 * in its ready answer (property 14). Its operations are declarations of
 * the service's interface, in ascending number order, each once; only a
 * service the system domain serves has any, since only its erx_facet
 * checks them on Fiasco (docs/design-time.md, "On Fiasco").
 */
typedef struct erx_dom_facet {
	uint32_t	grantee_kind;	/* ERX_MF_GRANTEE_SYSTEM, _DOMAIN or _SESSION */
	uint32_t	grantee;	/* a configured row or a template; 0 for system */
	uint32_t	service;	/* its row in the view's services */
	uint32_t	max_request;	/* the largest request, in encoded bytes */
	uint32_t	in_flight;	/* forwards outstanding at once */
	uint64_t	reductions, period_ns, max_heap_size, queue;
	const erx_service_operation_t *const *operations; /* noperations, in the view's table */
	uint32_t	noperations;
	const erx_dom_parameter_t *parameters;	/* nparameters, in the view's table */
	uint32_t	nparameters;
} erx_dom_facet_t;

/*
 * The apps row as the library holds it (docs/design-packaging.md, "An
 * app's principal"): the app template, a template of the view that names
 * no principal, so no session of it is planned but an app's; the apps
 * budget; and its max app entries, the principals numbered first to
 * first + max - 1, which are the view's last max principals. Every entry
 * lives for the whole boot, with a domain quota of 1, the app template's
 * grant for its share and the template's limits for its defaults and
 * ceilings, and its budget is elastic under the apps budget, with no
 * guarantee and the apps budget for its cap. Nothing frees or renumbers
 * an entry within a boot, so the principal service's registration of an
 * app into one only names it (PK9). max 0 is a manifest with no apps
 * row, under which no app session is planned.
 */
typedef struct erx_dom_apps {
	uint32_t	template;	/* the app template's index in templates */
	uint32_t	first;		/* the first entry's principal number */
	uint32_t	max;		/* entries; 0 for no apps row */
	uint64_t	memory;		/* the apps budget, bytes */
} erx_dom_apps_t;

/* A checked native program row of a partial-boot manifest. */
typedef struct erx_dom_partial {
	uint32_t	runtime;	/* the program's image */
	uint64_t	memory, outer;
	erx_grant_t	grant;
} erx_dom_partial_t;

/*
 * The library's view of the machine, which planning reads under the
 * library lock. The tables are the library's own; the rest is fixed at
 * boot from the checked system manifest and the boot image, except
 * ending. The service grants, those of the living configured domains
 * under system, are no table of their own: the system-reserve check
 * derives them from the records' grants, so a retired or ended domain
 * drops out with nothing to take back. The planners read the view
 * through a const pointer; erx_dom_plan_record, erx_dom_link_record,
 * erx_dom_retire_record and erx_dom_disconnect_record write the domain
 * records, the connection rows, the remains, the principals' counts and
 * next_connection, so those tables are not const.
 */
/*
 * A CPU clock of the manifest (docs/design-frequency.md, "CPU clocks and levels"): its
 * name, an identifier in the manifest's strings, which outlive the view; the mask of its
 * CPUs; its control, a member of fw_cpu_clock; its levels, the view's cpu_levels from
 * first_level, nlevels of them, ascending; the position of its sustained level among
 * them; and first_row, the view's firmware row of its first level, the others following.
 */
typedef struct erx_dom_cpu_clock {
	const char	*name;
	uint32_t	 name_len;
	uint64_t	 cpus;
	uint32_t	 control;
	uint32_t	 first_level;
	uint32_t	 nlevels;
	uint32_t	 sustained;
	uint32_t	 first_row;
} erx_dom_cpu_clock_t;

typedef struct erx_dom_view {
	erx_dom_t		*domains;	/* max_domains records */
	uint32_t		 max_domains;
	erx_dom_connection_t	*connections;	/* max_connections rows */
	uint32_t		 max_connections;
	/* Twice max_connections rows: each names an id a connection row
	 * names, and a row names two, so a retire always finds one free. */
	erx_dom_remains_t	*remains;
	uint32_t		 max_remains;
	erx_dom_principal_t	*principals;
	uint32_t		 nprincipals;
	const erx_dom_device_entry_t *devices;	/* the catalogue: ndevices entries */
	const erx_dom_device_t	*device_records; /* ndevices records, entry for entry */
	uint32_t		 ndevices;
	/* The host bridges' catalogues (docs/design-pcie.md, "The catalogue
	 * and gives"), each naming its bridge's entry in facts.index; a PCIe
	 * function whose bridge has none here is given nothing. */
	const erx_dom_pci_bridge_t *pci_bridges;
	uint32_t		 npci_bridges;
	/* The manifest's firmware request records (docs/design-fiasco.md, "The
	 * firmware request"), in its order, so a device's rows are the records
	 * that name it, in turn; written only as the view is built. */
	const erx_mf_firmware_request_t *firmware;
	uint32_t		 nfirmware;
	/* The manifest's CPU clocks and their levels (docs/design-frequency.md, "CPU
	 * clocks and levels"), in its order; written only as the view is built, each
	 * clock checked against the levels and the machine's rows. */
	erx_dom_cpu_clock_t	 cpu_clocks[ERX_CPU_CLOCKS_MAX];
	uint32_t		 ncpu_clocks;
	erx_mf_cpu_level_t	 cpu_levels[ERX_CPU_LEVELS_MAX];
	uint32_t		 ncpu_levels;
	const erx_dom_file_t	*files;		/* the boot image's files */
	uint32_t		 nfiles;
	const erx_dom_configured_t *configured;
	uint32_t		 nconfigured;
	const erx_dom_template_t *templates;	/* in principal order */
	uint32_t		 ntemplates;
	erx_dom_apps_t		 apps;		/* its entries end principals */
	const erx_dom_service_t	*services;	/* the manifest's, in its order */
	uint32_t		 nservices;
	const erx_dom_facet_t	*facets;	/* the manifest's, in its order */
	uint32_t		 nfacets;
	const erx_dom_partial_t	*partial;
	uint32_t		 npartial;
	uint32_t		 partial_principal;	/* the partial boot's principal */
	erx_runtime_limits_t	 native_limits;
	erx_band_t		 native_band;	/* native_limits' record's, a partial boot's band */
	erx_grant_t		 system_grant;	/* system's grant */
	uint32_t		 system_reserve;	/* thousandths of system's rate */
	uint32_t		 system_lane;	/* the manifest's */
	uint32_t		 next_connection; /* the next connection's number:
						  * numbers start at 1 and only grow,
						  * so none is reused in a boot; 0
						  * once they are spent */
	uint64_t		 cpus_online;	/* the machine's CPUs, which each plan
						 * narrows its grants to; on the target
						 * erx_dom_boot_up writes it, and 0 refuses
						 * every plan */
	uint64_t		 system_space;	/* object id of the system domain's
						 * space, as records name it */
	bool			 ending;	/* the ending record is installed */
} erx_dom_view_t;

/*
 * The firmware requests a device row may be asked for, an allow-list
 * (docs/design-fiasco.md, "The firmware request"; docs/design-system.md,
 * "Firmware requests"); each resolves its row from the view's records into
 * *row. erx_dom_bridge_row: a host bridge's notification, the first of its
 * rows and a NOTIFY_XHCI_RESET row, for a row with a catalogue in pci_bridges
 * alone, so its status always has a bridge to mark. erx_dom_power_row: the row
 * of phase, a value of fw_power_phase, at that index among device's rows and a
 * SET_GPIO_STATE row, for a device whose manifest row carries a power line's
 * times alone (docs/design-bluetooth.md, "The power line"). Each answers
 * ERX_EINVAL for a row past the catalogue, a machine row (ERX_MF_NONE)
 * included, and ERX_ENOTSUP for any other ask: a row of another kind, a
 * phase with no row, or a row of another tag. Pure.
 */
erx_status_t	erx_dom_bridge_row(const erx_dom_view_t *view, uint32_t bridge,
		    erx_mf_firmware_request_t *row) ERX_WARN_UNUSED_RESULT;
/*
 * erx_dom_cpu_clock_row: the machine row that sets CPU clock clock, by its index among
 * the manifest's cpu_clocks, to level, a number on its scale: ERX_EINVAL for a clock or a
 * level the tables lack.
 */
erx_status_t	erx_dom_cpu_clock_row(const erx_dom_view_t *view, uint32_t clock, uint32_t level,
		    erx_mf_firmware_request_t *row) ERX_WARN_UNUSED_RESULT;
erx_status_t	erx_dom_power_row(const erx_dom_view_t *view, uint32_t device, uint32_t phase,
		    erx_mf_firmware_request_t *row) ERX_WARN_UNUSED_RESULT;

/*
 * The objects a plan names. The first group is what the plan makes; the
 * second is what the library already holds, which a plan only refers to.
 */
typedef enum erx_dom_obj {
	ERX_DOM_OBJ_NONE,
	ERX_DOM_OBJ_BUDGET,		/* the domain's own budget */
	ERX_DOM_OBJ_OUTER,		/* its outer budget */
	ERX_DOM_OBJ_SPACE,
	ERX_DOM_OBJ_GROUP,
	ERX_DOM_OBJ_SPACES_GROUP,
	ERX_DOM_OBJ_BOOTINFO,
	ERX_DOM_OBJ_CRASH,
	ERX_DOM_OBJ_SYS_BUDGET,		/* the system connection's child budget */
	ERX_DOM_OBJ_SYS_SIDE,		/* the system domain's side: the domain reads it */
	ERX_DOM_OBJ_DOM_SIDE,		/* the domain's side: the system domain reads it */
	ERX_DOM_OBJ_SYS_BELL,		/* bound to the system domain's group */
	ERX_DOM_OBJ_DOM_BELL,		/* bound to the domain's group */
	ERX_DOM_OBJ_SLICE,		/* the release slice */
	ERX_DOM_OBJ_THREAD,		/* the first thread */
	/* A connection between domains a and b (erx_dom_plan_connect). */
	ERX_DOM_OBJ_LINK_BUDGET_A,	/* a's child budget, carved from a's outer */
	ERX_DOM_OBJ_LINK_BUDGET_B,	/* b's, carved from b's outer */
	ERX_DOM_OBJ_SIDE_A,		/* a's side: a writes it, b reads it */
	ERX_DOM_OBJ_SIDE_B,		/* b's side: b writes it, a reads it */
	ERX_DOM_OBJ_BELL_A,		/* bound to a's group: a waits on it */
	ERX_DOM_OBJ_BELL_B,		/* bound to b's group */
	ERX_DOM_OBJ_AREA_A,		/* the pixel area a writes and b reads */
	ERX_DOM_OBJ_AREA_B,		/* the pixel area b writes and a reads */
	/*
	 * A unit given to a domain (erx_dom_plan_unit_give). Device d is
	 * devices[d] of the give, and its objects are the kind's first
	 * number plus d; the unit's windows and lines are numbered in the
	 * give's order of them.
	 */
	ERX_DOM_OBJ_DEV_RESOURCE,	/* device d's resource, carved from the root's */
	ERX_DOM_OBJ_DEV_WINDOW = ERX_DOM_OBJ_DEV_RESOURCE + ERX_DOM_DEVICES_MAX,
					/* the unit's register window w */
	ERX_DOM_OBJ_DEV_IRQ = ERX_DOM_OBJ_DEV_WINDOW + ERX_DOM_UNIT_WINDOWS_MAX,
					/* the unit's line l's IRQ object */
	ERX_DOM_OBJ_DEV_DMA = ERX_DOM_OBJ_DEV_IRQ + ERX_DOM_UNIT_LINES_MAX,
					/* confined device d's DMA window */
	ERX_DOM_OBJ_DEV_MEMORY = ERX_DOM_OBJ_DEV_DMA + ERX_DOM_DEVICES_MAX,
					/* unconfined device d's contiguous
					 * memory, made at its first give */
	ERX_DOM_OBJ_MADE_COUNT = ERX_DOM_OBJ_DEV_MEMORY + ERX_DOM_DEVICES_MAX,
	/* Held by the library. */
	ERX_DOM_OBJ_PRINCIPAL_BUDGET = ERX_DOM_OBJ_MADE_COUNT,
	ERX_DOM_OBJ_PARENT_GROUP,	/* the plan's resolved CPU parent */
	ERX_DOM_OBJ_SYSTEM_SPACE,
	ERX_DOM_OBJ_SYSTEM_GROUP,
	ERX_DOM_OBJ_FAULT_GATE,		/* the library's fault gate */
	ERX_DOM_OBJ_TIME_PAGE,
	ERX_DOM_OBJ_OUTER_A,		/* a connection's parties' records' objects */
	ERX_DOM_OBJ_OUTER_B,
	ERX_DOM_OBJ_GROUP_A,
	ERX_DOM_OBJ_GROUP_B,
	ERX_DOM_OBJ_SPACE_A,
	ERX_DOM_OBJ_SPACE_B,
	ERX_DOM_OBJ_ROOT_RESOURCE,	/* the root resource, listing every device */
	ERX_DOM_OBJ_SYSTEM_BUDGET,	/* the system domain's own budget */
	ERX_DOM_OBJ_HOLDER_BUDGET,	/* a device's holder's own budget */
	ERX_DOM_OBJ_HOLDER_SPACE,
	ERX_DOM_OBJ_DEV_KEPT,		/* device d's record's contiguous memory,
					 * made at an earlier give: DEV_KEPT + d */
	ERX_DOM_OBJ_COUNT = ERX_DOM_OBJ_DEV_KEPT + ERX_DOM_DEVICES_MAX
} erx_dom_obj_t;

typedef enum erx_dom_step_kind {
	ERX_DOM_STEP_CARVE,		/* obj: a wall budget of size under budget */
	ERX_DOM_STEP_SPACE,		/* obj under target (parent), aux, label, flags */
	ERX_DOM_STEP_GROUP,		/* obj under target with grant */
	ERX_DOM_STEP_MEM,		/* obj of size, charged to budget */
	ERX_DOM_STEP_BELL,		/* obj, charged to budget, bound to target with label */
	ERX_DOM_STEP_SLICE,		/* obj from files [index, index + count), charged to budget */
	ERX_DOM_STEP_IMAGE_MAP,		/* the runtime image file index into target */
	ERX_DOM_STEP_MAP,		/* obj into target, read-only */
	ERX_DOM_STEP_INSTALL,		/* obj into target with rights */
	ERX_DOM_STEP_BOOTINFO,		/* write obj from the installs' values */
	ERX_DOM_STEP_THREAD,		/* obj in space target and group aux, stopped */
	ERX_DOM_STEP_RESOURCE,		/* obj: device index carved from resource
					 * target, charged to budget */
	ERX_DOM_STEP_WINDOW,		/* obj: physical memory with device
					 * attributes over the size bytes at device
					 * address base, of resource target, the
					 * root's, since a page run may span several
					 * devices; charged to budget */
	ERX_DOM_STEP_IRQ,		/* obj: an IRQ object of line index of
					 * resource target, charged to budget */
	ERX_DOM_STEP_DMA,		/* obj: a DMA window on resource target's
					 * stream, charged to budget */
	ERX_DOM_STEP_CONTIGUOUS,	/* obj: contiguous memory of size for the
					 * device of resource target, charged to
					 * budget */
	ERX_DOM_STEP_MSI,		/* obj: an MSI IRQ object for the PCIe
					 * function of resource target, charged
					 * to budget */
	ERX_DOM_STEP_GIVE		/* a creation's: gives[index], applied whole */
} erx_dom_step_kind_t;

/* What undoes an applied step. */
typedef enum erx_dom_undo_kind {
	ERX_DOM_UNDO_DESTROY,		/* destroy the step's object: a carved
					 * budget, with all charged to it, or a
					 * device's object */
	ERX_DOM_UNDO_BY_BUDGET,		/* goes with a carved budget's destroy */
	ERX_DOM_UNDO_KEEP		/* stays: a device's fresh contiguous
					 * memory, which no driver has been told
					 * of yet and which the backend never takes
					 * back, so the apply phase keeps it in the
					 * device's record for the row's next
					 * creation */
} erx_dom_undo_kind_t;

typedef struct erx_dom_step {
	erx_dom_step_kind_t kind;
	erx_dom_obj_t	obj;		/* what the step makes, maps or installs */
	erx_dom_obj_t	budget;		/* the budget charged, or carved from */
	erx_dom_obj_t	target;		/* the parent, space or group it goes into */
	erx_dom_obj_t	aux;		/* SPACE: its fault gate; THREAD: its group */
	uint64_t	base;		/* WINDOW: its first device address */
	uint64_t	size;		/* CARVE, MEM, MAP, WINDOW, CONTIGUOUS: bytes */
	uint32_t	index, count;	/* SLICE, IMAGE_MAP: boot image files */
	uint32_t	label;		/* SPACE: the domain id; BELL: its label */
	uint32_t	rights;		/* INSTALL: ERX_HR_* */
	uint32_t	flags;		/* SPACE: ERX_SPACE_JIT; GROUP: grant index */
} erx_dom_step_t;

/*
 * Where a domain's group goes, derived from its origin. Zero is neither,
 * so a zeroed plan names no parent.
 */
typedef enum erx_dom_parent {
	ERX_DOM_PARENT_SYSTEM = 1,	/* a configured domain: under system */
	ERX_DOM_PARENT_PRINCIPAL	/* requested, partial boot: its principal's group */
} erx_dom_parent_t;

/* GROUP step flags: which grant of the specification the group takes. */
#define ERX_DOM_GROUP_GRANT	0u
#define ERX_DOM_GROUP_SPACES	1u

/* The label of a domain's bell on its system connection. */
#define ERX_DOM_SYSTEM_LABEL	1u

/* A plan's connection_row when the domain has no system connection. */
#define ERX_DOM_NO_ROW		UINT32_MAX

/*
 * A unit's give (docs/design-system.md, "Devices"; docs/design-shared-devices.md,
 * "The unit rule"): the objects of one whole unit, each charged to the
 * holder's own budget unless named otherwise. For each device of the
 * unit, its resource carved from the root's. For each run of consecutive
 * pages the ranges of the unit's driven devices (erx_dom_entry_driven)
 * cover, one register window, so a page the unit's devices share is in
 * one window, which holds the registers on it of a device of no kind too:
 * sharing inside a domain is the domain's business. For each distinct
 * line those devices name, one IRQ object, made from the resource of the
 * first of them that names it. For each
 * confined driven device a DMA window, and for an unconfined one its
 * contiguous memory, made at its first give on the system domain's
 * budget and kept in the device's record after. And the holder's share of
 * each, installed from erx_dom_grants. A device of no kind adds only its
 * resource. A give is part of its holder's creation: the creation plan of
 * the configured row the unit is placed on holds it, and its GIVE step
 * applies it whole before the boot page is written, which names what it
 * installed. Undo destroys each object the give made, last first, and the
 * deletion clears every capability to it from the holder's table. Kept
 * memory outlives an undo, so its installs are the give's last steps: the
 * apply phase writes the device records, which cannot fail, once the
 * whole creation has succeeded.
 */
#define ERX_DOM_UNIT_STEPS \
	(2u * (ERX_DOM_UNIT_WINDOWS_MAX + ERX_DOM_UNIT_LINES_MAX) + 3u * ERX_DOM_DEVICES_MAX)
	/* a make and an install of each window and line, and of each device
	 * its resource and either a DMA window or memory with its install, or
	 * the install of its kept memory */

/* A unit plan's window or line that a device has none of. */
#define ERX_DOM_UNIT_NONE	UINT32_MAX

/*
 * Device d of a unit's give. index names its catalogue entry. driven,
 * nranges, ranges, reg_offset and reg_size are facts of that entry, which
 * the planner copies. The give's windows are made from those facts, and
 * the plan check derives the windows from them again, so no window of a
 * checked give reaches a page outside the unit's driven ranges.
 *
 * window, offset and line say where its holder's record finds its
 * registers and its first line among the give's objects. window and line
 * are ERX_DOM_UNIT_NONE for a device that has none: a device of no kind
 * has neither, and an unplaced framebuffer no window. shared says another
 * device of the unit, of a kind or not, names that line, which the
 * holder's record marks.
 *
 * A PCIe function (pci) is driven only when its bridge's catalogue gives
 * it (erx_dom_pci_givable): its ranges are then its placed memory BARs'
 * CPU spans in BAR order, its registers the first placed BAR's
 * hardware size at offset 0, function its layout's record and route the
 * one erx_dom_pci_route chooses; its line is its row's for intx, an MSI
 * object for msi and msix, none for none. One its catalogue does not give
 * is held as a device of no kind, so its give makes nothing but its
 * resource and its holder finds no record (docs/design-pcie.md, "The
 * catalogue and gives").
 */
typedef struct erx_dom_unit_device {
	uint32_t	index;		/* its entry and record */
	bool		driven;		/* erx_dom_entry_driven of its entry, and
					 * for a PCIe function given by its catalogue */
	bool		pci;		/* its entry is a PCIe function's */
	uint8_t		route;		/* a driven PCIe function's ERX_PCIE_ROUTE_* */
	erx_pcie_function_t function;	/* and its layout's record */
	uint32_t	nranges;	/* its entry's register ranges */
	erx_dom_range_t	ranges[ERX_DEVICE_RANGES_MAX];
	uint64_t	reg_offset;	/* its registers' offset into ranges[0] */
	uint64_t	reg_size;	/* and their bytes */
	uint32_t	window;		/* the window its first range lies in */
	uint64_t	offset;		/* its registers' offset into that window */
	uint32_t	line;		/* the IRQ object of its first line */
	bool		shared;
} erx_dom_unit_device_t;

typedef struct erx_dom_unit_plan {
	uint32_t	unit;		/* the manifest's unit row */
	uint32_t	holder;		/* the domain id it goes to */
	uint32_t	slot;		/* the holder's record */
	uint32_t	ndevices;	/* every entry of the unit, in catalogue order */
	erx_dom_unit_device_t devices[ERX_DOM_DEVICES_MAX];
	uint32_t	nsteps;
	erx_dom_step_t	steps[ERX_DOM_UNIT_STEPS];
} erx_dom_unit_plan_t;

typedef struct erx_dom_plan {
	erx_dom_spec_t	spec;		/* the validated specification */
	erx_grant_effective_t grant;	/* spec.grant on the view's CPUs */
	erx_grant_effective_t spaces;	/* ERX_DOM_SPACES: spec.spaces on them */
	erx_dom_parent_t parent;
	uint32_t	slot;		/* the free record the domain takes */
	uint32_t	connection;	/* its system connection's number; 0 for none */
	uint32_t	connection_row;	/* that connection's row, or ERX_DOM_NO_ROW */
	uint64_t	reader;		/* the data area of the lane the domain reads
					 * from the system domain; 0 for none */
	uint32_t	nsteps;
	erx_dom_step_t	steps[ERX_DOM_PLAN_STEPS_MAX];
	/* A configured domain's units: one give per unit its row holds,
	 * in catalogue order; GIVE step n applies gives[n]. */
	uint32_t	ngives;
	erx_dom_unit_plan_t gives[ERX_DOM_GIVES_MAX];
} erx_dom_plan_t;

/*
 * One row of erx_dom_grants: what a domain may hold of an object. A row
 * applies when the specification has its flags; spaces_rights are added
 * to rights when the specification has ERX_DOM_SPACES.
 */
typedef struct erx_dom_grant_row {
	erx_dom_obj_t	obj;
	erx_dom_obj_t	target;		/* the space it goes into */
	uint32_t	flags;		/* required specification flags, or 0 */
	uint32_t	rights;
	uint32_t	spaces_rights;
} erx_dom_grant_row_t;

/*
 * Every install a plan may make into a domain's table (A7), one row per
 * object and the space it goes into: nine for a creation, into SPACE;
 * three into each party of a connection; and five into a unit's holder,
 * where the row of DEV_WINDOW covers every register window and the row of
 * DEV_IRQ every line, and each of the rows of DEV_DMA, DEV_MEMORY and
 * DEV_KEPT every device's.
 */
#define ERX_DOM_GRANTS_ROWS	24u
extern const erx_dom_grant_row_t erx_dom_grants[ERX_DOM_GRANTS_ROWS];

/*
 * The planning entries, one per creation origin. Each builds the
 * specification from its source itself, so the origin is set here and
 * nowhere else and no caller hands the planner an origin; then validates
 * it against the view and writes the creation plan. Each returns ERX_OK;
 * ERX_EINVAL for a specification outside its ranges; ERX_ELIMIT for a full
 * table or an exhausted quota; ERX_ENOMEM when the principal's budget
 * cannot hold the domain's two budgets; ERX_EBUSY once the machine is
 * ending. A plan holds its domain's grant and, with ERX_DOM_SPACES, its
 * sub-space group's as erx_grant_effective gives them on the view's
 * cpus_online, and a grant that has none is ERX_EINVAL before any step is
 * planned. A configured row's plan also holds a give of each unit the
 * manifest places on it (erx_dom_plan_unit_give), and is refused as a
 * give is. *plan holds no plan unless ERX_OK: the planner writes it in
 * place, as it is too large for a draft on the stack, and zeroes it on a
 * refusal.
 *
 * erx_dom_plan_request plans an admitted request: req supplies id,
 * principal, flags, release, release_files, runtime, memory, outer, grant,
 * spaces, lane, connections, domain_pid, args_len, env_len and strings,
 * and every other field is ignored; given is a mask over the fields of erx_runtime_limits_t
 * in layout order, each field given read from limits, which may be NULL
 * when given is 0, and each other field the principal's default.
 *
 * erx_dom_plan_configured plans configured-domain row `row` of the checked
 * manifest under domain id `id` and domain pid `domain_pid`; only
 * manifest startup and restart call it. erx_dom_plan_partial plans partial-boot program row `row`; only the
 * root's partial-boot entry calls it.
 */
/*
 * A grant as a machine whose CPUs are `cpus` can honour it (docs/design-runtime.md, "CPUs
 * and threads"): its cpuset narrowed to `cpus`, its quota lowered to what that set can
 * spend in a period, every other field as declared. NULL, with *effective written, or the
 * reason it has none, with *effective untouched: a cpuset that meets no CPU of `cpus`, or
 * a quota of 0, under which a domain's runtime could never start. Every plan takes its
 * grants through it, and the root's entry the system share; admission compares grants as
 * declared and never reads the result. `grant` is one the manifest's reader or admission
 * accepted, so a capped grant's period is within ERX_PERIOD_MIN..ERX_PERIOD_MAX. Pure.
 */
const char	*erx_grant_effective(const erx_grant_t *grant, uint64_t cpus,
		    erx_grant_effective_t *effective);
erx_status_t	erx_dom_plan_request(const erx_dom_view_t *,
		    const erx_dom_spec_t *req, const erx_runtime_limits_t *limits,
		    uint32_t given, erx_dom_plan_t *plan);
erx_status_t	erx_dom_plan_configured(const erx_dom_view_t *, uint32_t id,
		    uint32_t row, erx_dom_pid_t domain_pid, erx_dom_plan_t *plan);
erx_status_t	erx_dom_plan_partial(const erx_dom_view_t *, uint32_t id,
		    uint32_t row, erx_dom_plan_t *plan);
/*
 * erx_dom_plan_boot_flags gives the boot page's flags for `plan`, made against
 * `view`: the flags of `system_flags`, the system page's, that every domain
 * inherits, those abi/erx_abi.txt marks inherited (ERX_BOOT_FLAGS_INHERITED). It
 * sets no ERX_BOOT_SUPERVISED until
 * erx_code sends start loads (docs/todo-domains.md).
 */
uint32_t	erx_dom_plan_boot_flags(const erx_dom_view_t *view,
		    const erx_dom_plan_t *plan, uint32_t system_flags);
/*
 * Whether origin is configured-domain row `row`'s: ERX_DOM_CONFIGURED of
 * that row. False for every other origin, and so
 * for ERX_MF_NONE, which names the system domain and no configured row.
 */
bool		erx_dom_from_row(const erx_dom_origin_t *origin, uint32_t row);
/*
 * erx_dom_plan_session plans a session of session template `template` of
 * the view, under domain id `id`, domain pid `domain_pid` and name_len
 * bytes of `name`, the name the domain service chose; only the domain
 * service's start of a session calls it, beside the manifest check's host
 * planner (tools/host/dom_plan.c), which plans each enabled start row's
 * session and applies none. Its environment gains, after the template's
 * words, principal=N, the template's principal's number, and, when
 * display_len is not 0, display=NAME for the display_len bytes of
 * `display`, the session's default display (ERX_DOM_SESSION_WORDS_MAX);
 * a name longer than ERX_DOM_NAME_MAX or holding a NUL is ERX_EINVAL.
 * Everything else but the name, id and
 * pid is the template's and its limits record's, so a session is its
 * template by construction, and planning it as any other domain judges
 * its limits against its principal's ceilings, its group against its
 * principal's share, and its budgets against its principal's budget and
 * domain quota. A template whose limits lack ERX_DOM_SPACES is
 * ERX_EINVAL, since a session makes its programs as sub-spaces.
 */
erx_status_t	erx_dom_plan_session(const erx_dom_view_t *, uint32_t id,
		    uint32_t template, const char *name, uint32_t name_len,
		    const char *display, uint32_t display_len,
		    erx_dom_pid_t domain_pid, erx_dom_plan_t *plan);
/*
 * erx_dom_plan_app_session plans a session of the app in app entry
 * `entry` (docs/design-packaging.md, "An app's session") as
 * erx_dom_plan_session plans one of a template's own principal, from the
 * app template under the entry's principal, with `memory`, the declared
 * memory of the app's record, for its own budget, the app band whatever
 * the template's limits record names (docs/design-fiasco.md, "Bands"), and
 * principal=N naming the entry's principal. The pairing is the function's own: the app
 * template names no principal, so erx_dom_plan_session refuses it, and
 * this function plans nothing but it, so no other template is planned for
 * an app principal and the app template for no other principal. Beside
 * what planning any session judges, the sessions of all app entries carve
 * within the apps budget together. ERX_EINVAL for an entry past apps.max,
 * a memory past the apps budget, or the reasons erx_dom_plan_session
 * gives; ERX_ELIMIT for an app already running a session; ERX_ENOMEM for
 * a session the apps budget does not hold beside the others.
 */
erx_status_t	erx_dom_plan_app_session(const erx_dom_view_t *, uint32_t id,
		    uint32_t entry, uint64_t memory, const char *name,
		    uint32_t name_len, const char *display, uint32_t display_len,
		    erx_dom_pid_t domain_pid, erx_dom_plan_t *plan);
/*
 * Places the apps row's max app entries in the view, after its manifest
 * principals, from app template `template`, the apps budget `memory` and
 * `max` (erx_dom_apps_t): entry i is principal nprincipals + 1 + i, each
 * admitted by erx_dom_principal_check, and the view's apps names them.
 * The caller gives principals room for max more records, and the library's
 * held principals (erx_dom_held_t) as many more, unset as boot_principals
 * leaves its own, before erx_dom_boot_up carves each. ERX_EINVAL, with
 * the view unchanged, for apps already placed, a max of 0 or past
 * ERX_APPS_MAX_LIMIT, a template out of range or naming a principal, a
 * budget zero or not page-aligned, or an entry the check refuses.
 */
erx_status_t	erx_dom_apps_place(erx_dom_view_t *, uint32_t template,
		    uint64_t memory, uint32_t max);
/* Whether principal `number` is an app entry of the view. */
bool		erx_dom_app_principal(const erx_dom_view_t *, uint32_t number);

/*
 * Records a creation plan in the view it was planned against, as the
 * domain then lives: the plan's slot becomes the domain's record, built,
 * with its id, principal, origin, flags, connections quota and grant,
 * and, with a system connection, that connection's number and the first
 * bell label; its principal counts one more domain and carves its two
 * budgets; and the system connection takes its row and number. A
 * configured domain's grant then counts against system's reserve while
 * its record lives. The record's capabilities
 * are left as they are, for the apply phase to fill from its effects.
 * The manifest check's host planner (tools/host/dom_plan.c) records each
 * configured domain's plan before planning the next; the apply phase,
 * which the domain library's run-time half brings (DL2), is to call it
 * once a plan's steps have all succeeded, so the view the host plans
 * against and the one the boot keeps move by the same function.
 * ERX_OK; ERX_EINVAL, with the view unchanged, for a plan that does not
 * fit the view: a slot or row out of range or taken, an id a record
 * holds, an unknown principal, a connection number not the view's next,
 * a carve past 64 bits, or a configured domain's grant that no longer
 * leaves system's reserve.
 */
erx_status_t	erx_dom_plan_record(erx_dom_view_t *, const erx_dom_plan_t *plan);

/*
 * erx_dom_principal's validation of a principal's configuration, from the
 * manifest's principal row: a nonzero number no principal of the view
 * holds (ERX_EEXIST otherwise); a nonzero, page-aligned budget; a share
 * with a rate; and a ceiling profile no runtime could exceed (a frame
 * within ERX_FRAME_MAX), with the default profile within it. A domain
 * quota of 0 is admitted: the principal holds no domain, as the
 * development manifest's system principal does not. ERX_EINVAL for
 * anything else. On ERX_OK, *record is the principal as the library
 * keeps it, its counts carved and domains zero. Whether the root budget
 * holds its budget, and the users group its share, is the kernel's to
 * say when the library carves and creates them.
 */
erx_status_t	erx_dom_principal_check(const erx_dom_view_t *,
		    const erx_dom_principal_t *config, erx_dom_principal_t *record);

/*
 * Checks a plan whole before it is applied: every step names objects
 * already made or held, every made object is charged to a budget the plan
 * carved, and every install has a row of erx_dom_grants whose rights
 * cover it. ERX_EINVAL otherwise. The planning entries' plans pass it.
 */
erx_status_t	erx_dom_plan_check(const erx_dom_plan_t *plan);

/* What undoes an applied step of this kind. */
erx_dom_undo_kind_t erx_dom_step_undo(erx_dom_step_kind_t);

/*
 * The undo of a creation whose first `applied` steps were applied: the
 * objects to destroy, in order, into undo, which holds
 * ERX_DOM_PLAN_STEPS_MAX entries. Returns their number.
 */
uint32_t	erx_dom_plan_undo(const erx_dom_plan_t *plan, uint32_t applied,
		    erx_dom_obj_t *undo);
/* The same over any step list: the carves among its first `applied`, last first. */
uint32_t	erx_dom_steps_undo(const erx_dom_step_t *steps, uint32_t nsteps,
		    uint32_t applied, erx_dom_obj_t *undo);

/*
 * How many of the nsteps steps at steps the library applies as one: for an
 * install, the run of installs that starts there into the same space, at
 * most ERX_MSG_CAPS, which erx_dom_install passes in one erx_cap_pass
 * (docs/design-system.md, "The grant table"); 1 for any other step, and 0
 * for none. A plan writes its installs into one space together, so a
 * creation's K installs take ceil(K / ERX_MSG_CAPS) passes.
 */
uint32_t	erx_dom_install_run(const erx_dom_step_t *steps, uint32_t nsteps);

/*
 * A connection's plan (docs/design-system.md, "Introducing two domains"):
 * a child budget carved from each party's outer budget, the two sides, the
 * two bells and, for a connection with one, the pixel area, each charged to
 * the child of the party that reads it or waits on it, and each party's
 * share installed from erx_dom_grants. The
 * held objects it names are the parties' records' (OUTER_A, GROUP_A,
 * SPACE_A and b's), which the apply phase resolves from a_slot and b_slot.
 * Every object a party is given is charged to one of the two children, so
 * destroying the children deletes each, and a deletion clears every
 * capability to the object from every table (docs/design-kernel.md, K25):
 * neither a failed connect's undo nor a disconnect leaves anything in a
 * living party's table, and no install needs a slot of its own.
 */
/* Seven objects made and eight installs: three for each party, and the area's two. */
#define ERX_DOM_LINK_STEPS	15u

typedef struct erx_dom_link_plan {
	uint32_t	a, b;		/* the parties' domain ids */
	uint32_t	a_slot, b_slot;	/* their records */
	uint32_t	row;		/* the free connection row it takes */
	uint32_t	number;		/* its number, view->next_connection */
	uint32_t	area_reader;	/* a or b when it makes a pixel area, else 0 */
	uint32_t	nsteps;
	erx_dom_step_t	steps[ERX_DOM_LINK_STEPS];
} erx_dom_link_plan_t;

/*
 * Plans erx_dom_connect(a, b, a_reads, b_reads, area, area_reader):
 * a_reads sizes the data area of the side a reads, b's, and b_reads the
 * one b reads; an area other than 0 adds a pixel area of that many bytes,
 * which area_reader maps read-only and the other party writes, charged to
 * area_reader's child (docs/design-display.md, "The pixel area"). ERX_OK;
 * ERX_EINVAL for a == b, a domain with no record or outside built and
 * running, a size that is not a lane's, an area that is not a whole
 * number of pages, or an area whose
 * area_reader is neither party (area_reader must be 0 with no area);
 * ERX_ELIMIT for a full table, spent connection numbers, a party at its
 * connections quota or out of bell labels. *plan is written only on
 * ERX_OK. Whether a reader's outer budget covers its child is the
 * kernel's to say, at the carve.
 */
erx_status_t	erx_dom_plan_connect(const erx_dom_view_t *, uint32_t a,
		    uint32_t b, uint32_t a_reads, uint32_t b_reads,
		    uint64_t area, uint32_t area_reader,
		    erx_dom_link_plan_t *plan);

/*
 * Checks a connection's plan whole: each object is charged to the child of
 * the party that reads it or waits on it, the pixel area too, one at most,
 * of whole pages and read by the party area_reader names; each child is
 * carved from its own party's outer budget, and each install has its row
 * of erx_dom_grants. ERX_EINVAL otherwise.
 */
erx_status_t	erx_dom_link_check(const erx_dom_link_plan_t *plan);

/* The undo of a connection whose first `applied` steps were applied. */
uint32_t	erx_dom_link_undo(const erx_dom_link_plan_t *plan,
		    uint32_t applied, erx_dom_obj_t *undo);

/*
 * Records a connection's plan in the view, its area_reader included, as
 * erx_dom_plan_record does a
 * creation's: its row holds the connection's number and parties, each
 * party's record takes the bell label the plan bound, and the view's next
 * connection number moves past it. A party's count of connections is the
 * rows that name it, so nothing else counts them. ERX_OK; ERX_EINVAL,
 * with the view unchanged, for a plan that does not fit the view: a
 * party's slot out of range or not the party's, a row out of range or
 * taken, a number not the view's next, or a bell label not the party's
 * next or not below ERX_LABEL_SPLIT.
 */
erx_status_t	erx_dom_link_record(erx_dom_view_t *,
		    const erx_dom_link_plan_t *plan);

/*
 * What a disconnect, the destroy at an exit record or a retire does: it
 * destroys the capabilities in order, then, for a disconnect, the outer
 * budgets of the remains rows it lists, and frees the row or record, or
 * for a destroy leaves the record for the report to mark ended. A retire
 * that lists a remains row moves the record's outer budget into it
 * instead of destroying it. A destroy cannot be undone, and none of these
 * can fail on a capability the library holds.
 */
typedef enum erx_dom_teardown_kind {
	ERX_DOM_DISCONNECT = 1,	/* index: the connection row it frees */
	ERX_DOM_DESTROY,	/* index: the record of the domain whose own
				 * budget it destroys */
	ERX_DOM_RETIRE		/* index: the record it frees */
} erx_dom_teardown_kind_t;

typedef struct erx_dom_teardown {
	erx_dom_teardown_kind_t kind;
	uint32_t	index;
	uint32_t	ndestroy;
	erx_cap_t	destroy[2];
	uint32_t	nremains;
	uint32_t	remains[2];	/* DISCONNECT: the remains rows whose last
					 * connection this is; RETIRE: the free row
					 * that takes the outer budget */
} erx_dom_teardown_t;

/*
 * erx_dom_disconnect(number): destroys the connection's child budgets,
 * one when a is the system domain, and the outer budget of each retired
 * party that no other row names, its remains. ERX_OK, or ERX_EINVAL for an
 * unknown number or remains whose principal does not hold their bytes.
 * The domain service asks only once each party has unmapped the
 * connection's objects or ended. Once the teardown is applied,
 * erx_dom_disconnect_record frees the row and the remains it lists and
 * gives each remains' principal back its bytes.
 */
erx_status_t	erx_dom_plan_disconnect(const erx_dom_view_t *,
		    uint32_t number, erx_dom_teardown_t *);
void		erx_dom_disconnect_record(erx_dom_view_t *,
		    const erx_dom_teardown_t *);

/*
 * erx_dom_retire(id): releases an ended domain whatever its peers do.
 * When no connection row names it, the teardown destroys its outer
 * budget, with its crash area; otherwise it destroys the crash area alone
 * and lists a free remains row, which takes the outer budget, since each
 * row naming the domain holds a child of it. ERX_OK; ERX_EINVAL unless the
 * domain has ended, or when its principal's counts do not hold it, or
 * when no remains row is free, which the table's size rules out; ERX_EBUSY
 * while its system connection stands. Once the teardown is applied,
 * erx_dom_retire_record gives the principal back the domain and its own
 * budget's bytes, and the outer budget's unless remains keep it, fills
 * the remains row, and frees the record; it cannot fail on the teardown
 * erx_dom_plan_retire wrote for the same view.
 */
erx_status_t	erx_dom_plan_retire(const erx_dom_view_t *, uint32_t id,
		    erx_dom_teardown_t *);
void		erx_dom_retire_record(erx_dom_view_t *,
		    const erx_dom_teardown_t *);

/*
 * What the library does next for a domain: the fault thread's answer to a
 * record at its gate (erx_dom_record_step), or erx_dom_stop's.
 */
typedef enum erx_dom_act {
	ERX_DOM_ACT_DROP,	/* nothing: no living domain has the label, or
				 * the library is already stopping its space */
	ERX_DOM_ACT_STOP,	/* set the record's stop to end, then
				 * erx_space_stop(space, status) */
	ERX_DOM_ACT_END		/* apply teardown, report {domain_ended, Id,
				 * end, record}, set the record's end and
				 * record, and its state to ERX_DOM_ENDED */
} erx_dom_act_t;

typedef struct erx_dom_action {
	erx_dom_act_t	kind;
	uint32_t	slot;		/* STOP, END: the domain's record */
	int64_t		status;		/* STOP: the stop's status */
	erx_dom_end_t	end;		/* STOP: the noted stop; END: the end */
	erx_dom_teardown_t teardown;	/* END: the destroy of its own budget */
	erx_fault_t	fault;		/* STOP for a fault, and its FAULT END: the
					 * fault record the stop came from; zero
					 * otherwise */
} erx_dom_action_t;

/*
 * The classified end of a domain from its exit record
 * (docs/design-system.md, "Ending a domain"). An exit record names its
 * stopper's space, and only the library, in the system domain's space
 * system_space, holds a capability that stops another domain's space, so
 * a record whose stopper is in system_space is a stop the library made:
 * the FAULT it noted, or STOPPED. Any other stop is the domain's own:
 * CRASH for ERX_EXIT_CRASH and HALT with the status otherwise,
 * ERX_EXIT_NOTHREAD among them. noted is the domain record's stop.
 */
erx_dom_end_t	erx_dom_classify(const erx_fault_t *exit,
		    uint64_t system_space, erx_dom_end_t noted);

/* A crash area's dump as erx_dom_dump_read found it; every pointer is into the area. */
typedef struct erx_dom_dump {
	const uint8_t	*slogan;	/* ERTS's one-line reason, without its NUL */
	size_t		 slogan_len;
	const uint8_t	*text;		/* the dump text after the header */
	uint64_t	 length;
	bool		 truncated;	/* the dump did not fit the area */
} erx_dom_dump_t;

/*
 * Reads the crash area a domain wrote (docs/design-runtime.md, "Data
 * model"), size bytes at area, which the caller copied out of the domain's
 * area into memory of its own, so nothing changes under the read. The
 * domain wrote it, so every field is checked: the magic and version
 * match, flags hold no unknown bit, pad is zero, length fits after the
 * header, and the slogan has a NUL within its bytes. ERX_OK with *dump;
 * ERX_ECORRUPT, with *dump untouched, when a check fails, a domain that
 * never completed its header included. The bytes stay untrusted text,
 * which reaches a terminal or a log only through that sink's escaping.
 */
erx_status_t	erx_dom_dump_read(const uint8_t *area, size_t size,
		    erx_dom_dump_t *dump);

/*
 * The fault thread's step for a record at the library's gate whose label
 * is label. An exit record of a built or running domain ends it: its own
 * budget is destroyed and the end classified. Any other record of one the
 * library is not already stopping stops it as a FAULT of the record's
 * kind, with status ERX_EXIT_CRASH. Every other record is dropped: one
 * whose label names no record, or a domain building, ended or retired.
 */
void		erx_dom_record_step(const erx_dom_view_t *, uint64_t label,
		    const erx_fault_t *record, erx_dom_action_t *action);

/*
 * erx_dom_stop(id, status): stops a built or running domain's space, with
 * its sub-spaces, noting the end as STOPPED; a second stop, or a stop of
 * a domain the library is already stopping for a fault, is a DROP. ERX_OK,
 * or ERX_EINVAL for an unknown id or one outside built and running.
 */
erx_status_t	erx_dom_plan_stop(const erx_dom_view_t *, uint32_t id,
		    int64_t status, erx_dom_action_t *action);

/*
 * Plans the give of unit row `unit`, every catalogue entry of it, to the
 * domain creation plan `holder` makes, into *plan, which its creation then
 * holds. ERX_OK; ERX_EINVAL for a holder whose record slot is taken, a
 * unit with no entry, an entry of it the manifest places on a row other
 * than holder's, a record whose index is not its own, an entry with more
 * ranges or lines than the ABI allows, a range that is empty, unaligned or
 * wraps, a range that overlaps an entry's of another unit, or registers
 * that do not lie whole inside their window; ERX_ELIMIT for a unit of more than ERX_DOM_DEVICES_MAX
 * entries, ERX_DOM_UNIT_WINDOWS_MAX page runs or ERX_DOM_UNIT_LINES_MAX
 * lines; ERX_EBUSY for a device whose record names a living holder, an
 * earlier domain of the same row included. *plan is written only on
 * ERX_OK.
 */
erx_status_t	erx_dom_plan_unit_give(const erx_dom_view_t *,
		    const erx_dom_plan_t *holder, uint32_t unit,
		    erx_dom_unit_plan_t *plan);

/*
 * Checks a unit's plan whole: each device's resource is carved from the
 * root's, once, before anything is made from it; the windows are the ones
 * the devices' facts give, one over each run of consecutive pages the
 * driven devices' ranges cover, made in order from the root's resource,
 * so each window lies inside the unit and no page is in two; each device
 * names the window its first range lies in, with its registers whole
 * inside it; each IRQ object, DMA window and contiguous memory comes from
 * the resource of a driven device, and a device of no kind names no line;
 * all is charged to the holder's budget but contiguous memory, which the
 * system domain's pays; each install has its row of erx_dom_grants and
 * installs an object once, and kept memory's come last; and each device's
 * line names an object the give makes. ERX_EINVAL otherwise. That the
 * facts are its catalogue entry's is the planner's, which copies them;
 * that no device is in two gives of a creation is the creation's check,
 * erx_dom_plan_check.
 */
erx_status_t	erx_dom_unit_check(const erx_dom_unit_plan_t *plan);

/* The undo of a give whose first `applied` steps were applied: every
 * object they made, last first, into undo, which holds ERX_DOM_UNIT_STEPS. */
uint32_t	erx_dom_unit_undo(const erx_dom_unit_plan_t *plan,
		    uint32_t applied, erx_dom_obj_t *undo);

#endif /* ERX_DOM_H */
