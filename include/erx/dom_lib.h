/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef ERX_DOM_LIB_H
#define ERX_DOM_LIB_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "erx/abi.h"
#include "erx/abi_reader.h"
#include "erx/cdefs.h"
#include "erx/core/boot_pair.h"
#include "erx/dom.h"
#include "erx/pack.h"

/*
 * The domain library's run-time half (docs/design-system.md, "The domain
 * library", "Creating a domain" and "Ending a domain"): it applies the pure
 * core's plans (include/erx/dom.h) over the function API in the system
 * domain's root, keeps the handles each creation made, and turns the records
 * at its fault gate into ends. Effects live here and decisions in the core:
 * every entry plans first, and only a plan the core accepted is applied.
 *
 * Every entry runs under the caller's one library lock, the fault thread's
 * erx_dom_lib_record included, so the view and the handles change only under
 * it. erx_dom_lib_take and the firmware entries, erx_dom_lib_bridge_firmware
 * and erx_dom_lib_power, alone take no lock: the first waits at the gate, the
 * others up to a firmware request's deadline.
 *
 * Handles: each object a creation makes has one handle in the root's table,
 * kept in the domain's erx_dom_handles_t with the budget it is charged to.
 * Destroying a budget deletes everything charged to it; the library then
 * closes exactly the handles whose charge leads to that budget, so the
 * root's table holds no stale handle after a teardown or an undo. The
 * record's capabilities in the view are always copied from these handles
 * (lib_view_caps), so a closed handle leaves no value behind there either,
 * and a teardown finds each capability it names among the handles of the
 * domains it concerns before it destroys anything. The
 * domain receives copies of its budget and objects (erx_cap_pass copies), so
 * the library's handle to its own budget is never the last one.
 */

/* One principal's budget and group, in the root's own table. */
typedef struct erx_dom_principal_held {
	uint64_t	budget;		/* carved from the root budget at the
					 * principal's memory: its domains' budgets
					 * carve from it */
	uint64_t	group;		/* its group: its requested domains' CPU parent */
} erx_dom_principal_held_t;

/* What the library holds of the system domain's: handles in the root's own table. */
typedef struct erx_dom_held {
	erx_dom_principal_held_t *principals;	/* view.nprincipals: principal
						 * number n at n - 1 */
	uint64_t	apps;			/* the apps budget, carved from the
						 * root, which every app entry's
						 * budget is elastic under; unused
						 * without an apps row */
	uint64_t	system_group;		/* the system domain's group: its bells, and
						 * a configured domain's CPU parent */
	uint64_t	image;			/* the boot image (SYSTEM): what erx_image_slice
						 * and erx_image_map read */
	uint64_t	time_page;		/* the time page's object */
	uint64_t	gate;			/* the library's fault gate, bound to its
						 * fault thread */
} erx_dom_held_t;

/* One creation's handles in the root's table, object by object. */
typedef struct erx_dom_handles {
	uint64_t	made[ERX_DOM_OBJ_MADE_COUNT];	/* ERX_CAP_NULL for none */
	erx_dom_obj_t	charge[ERX_DOM_OBJ_MADE_COUNT];	/* the budget each is charged to,
							 * or a budget carved from */
} erx_dom_handles_t;

/*
 * One connection between two domains' handles, object by object from
 * ERX_DOM_OBJ_LINK_BUDGET_A: its two child budgets, two sides, two bells
 * and two pixel area slots, of which one at most is used. A system connection's handles are its domain's, so its row's
 * stay empty.
 */
#define ERX_DOM_LINK_OBJS	(ERX_DOM_OBJ_AREA_B - ERX_DOM_OBJ_LINK_BUDGET_A + 1u)

typedef struct erx_dom_link_handles {
	uint64_t	made[ERX_DOM_LINK_OBJS];	/* ERX_CAP_NULL for none */
	erx_dom_obj_t	charge[ERX_DOM_LINK_OBJS];	/* the budget each is charged to,
							 * or carved from */
} erx_dom_link_handles_t;

/*
 * One domain's code objects (erx_dom_lib_code_object), in the root's table:
 * number n at n - 1, ERX_CAP_NULL for none. Each is charged to the domain's
 * own budget, so the teardown that closes that budget's handle closes these.
 */
typedef struct erx_dom_code {
	uint64_t	objects[ERX_CODE_OBJECTS_MAX];
} erx_dom_code_t;

typedef struct erx_dom_lib {
	erx_dom_view_t	 view;		/* the core's view; its tables are the caller's */
	erx_dom_handles_t *handles;	/* view.max_domains, record for record */
	erx_dom_code_t	*code;		/* view.max_domains, record for record */
	erx_dom_link_handles_t *links;	/* view.max_connections, row for row */
	uint64_t	*remains_held;	/* view.max_remains: each remains row's outer
					 * budget handle, ERX_CAP_NULL for none */
	erx_dom_held_t	 held;
	const char	*host;		/* the host part of a domain's node name */
	size_t		 host_len;	/* at most ERX_DOM_HOST_MAX */
	uint32_t	 boot_timeout_s; /* the machine's: each domain's init reports
					 * ready within this many seconds unless its
					 * request sets its own, 1 to
					 * ERX_BOOT_TIMEOUT_MAX_S */
	uint32_t	 pack_flags;	/* the boot image's, for each boot page */
	erx_boot_pair_t	 boot;		/* the handoff's boot pair, for a block
					 * holder's boot page */
	uint32_t	 system_image_holder; /* the system window's holder, a
					 * configured row, plus one; 0 for none,
					 * so a library not built from a
					 * manifest names no row. That row's
					 * boot page alone carries -erx_record
					 * system_image */
	erx_mf_system_image_t system_image; /* the manifest's system_image row,
					 * for that page; unused without one */
	bool		 record_volume;	/* that row also holds the manifest's
					 * record_volume window, which its
					 * -erx_record system_image names */
	uint64_t	 build_id;	/* the boot image's build identifier, as
					 * -erx_record build gives it, for each boot page */
	uint64_t	 hwcap;		/* the system's boot page's CPU feature words, */
	uint64_t	 hwcap2;	/* for each boot page */
	erx_dom_device_t *device_records; /* view.ndevices: the view's, which a
					 * holder's creation and end write */
	erx_dom_pci_bridge_t *pci_bridges; /* view.npci_bridges: the view's, which
					 * the root's tree facts and the PCIe
					 * domain's reports write */
	uint32_t	 cap_limit;	/* each domain's handle table */
	uint32_t	 system_flags;	/* the system's boot page's flags, of which
					 * each domain's page carries the machine's */
#ifdef ERX_DOM_TEST_HOOKS
	uint32_t	 fail_step;	/* the step a create or a connect fails at,
					 * with ERX_ENOMEM; UINT32_MAX for none */
	bool		 fail_made;	/* fail it once it has made its object, as
					 * a refused bind or configure does; else
					 * before it is applied */
	uint32_t	 failed_at;	/* the step the last refused one stopped at:
					 * a refused run of installs, its last */
#endif
} erx_dom_lib_t;

#define ERX_DOM_HOST_MAX	64u
/* A node name, name@host, as a boot page holds it, without a NUL. */
#define ERX_DOM_NODE_MAX	(ERX_DOM_NAME_MAX + 1u + ERX_DOM_HOST_MAX)

/*
 * What erx_dom_create returns: the domain's id, whether it is supervised (the
 * supervised bit of the boot page apply wrote), and the system domain's values
 * of its connection, which its agent opens the system side's port with.
 */
typedef struct erx_dom_created {
	uint32_t	id;
	uint32_t	connection;	/* its number, which is also the label
					 * the system domain's bell is bound
					 * with; 0 for none */
	uint64_t	side;		/* the domain's side: the system domain reads it */
	uint64_t	peer_side;	/* the system domain's side: it writes it */
	uint64_t	bell;		/* the domain's bell: the system domain triggers it */
	uint32_t	reader;		/* data area of peer_side's lane, the
					 * one the domain reads */
	uint32_t	system_lane;	/* data area of side's lane, the one
					 * the system domain reads */
	uint32_t	ctl_slots;	/* slots of the control table that
					 * ends peer_side */
	erx_dom_pid_t	domain_pid;	/* the one process that writes it */
	bool		supervised;	/* the boot page has ERX_BOOT_SUPERVISED */
} erx_dom_created_t;

/*
 * An end the fault thread reports as {domain_ended, Id, End, Record}:
 * record is the exit record, and fault, for a FAULT end, the fault record
 * of the stop it came from (zero for any other end).
 */
typedef struct erx_dom_report {
	uint32_t	id;
	erx_dom_end_t	end;
	erx_fault_t	record;
	erx_fault_t	fault;
} erx_dom_report_t;

/*
 * erx_dom_create for an admitted request (erx_dom_plan_request's arguments):
 * plans, applies each step in order, and records the plan in the view. On a
 * refused step every applied one is undone, which destroys the two budgets the
 * plan carved, and the step's status is returned with *created untouched.
 */
erx_status_t	erx_dom_lib_create(erx_dom_lib_t *, const erx_dom_spec_t *req,
		    const erx_runtime_limits_t *limits, uint32_t given,
		    erx_dom_created_t *created) ERX_WARN_UNUSED_RESULT;

/* erx_dom_start: ERX_OK; ERX_EINVAL for a domain not built; the backend's refusal otherwise. */
erx_status_t	erx_dom_lib_start(erx_dom_lib_t *, uint32_t id) ERX_WARN_UNUSED_RESULT;

/* erx_dom_stop: erx_dom_plan_stop's answer, or the backend's refusal of the stop. */
erx_status_t	erx_dom_lib_stop(erx_dom_lib_t *, uint32_t id, int64_t status) ERX_WARN_UNUSED_RESULT;

/* One party's values of a connection, in its own table. */
typedef struct erx_dom_party {
	uint64_t	side;		/* its own side, which it writes */
	uint64_t	peer_side;	/* the other's side, which it reads */
	uint64_t	peer_bell;	/* the other's bell, which it triggers */
	uint32_t	label;		/* the label its own bell delivers to its group */
	bool		area_writes;	/* whether it writes the pixel area or reads it */
	uint64_t	area;		/* the pixel area; 0 for a connection without one */
	uint64_t	area_bytes;	/* its size; 0 without one */
} erx_dom_party_t;

/* What erx_dom_lib_connect returns: the connection's number and each party's values. */
typedef struct erx_dom_linked {
	uint32_t	number;
	erx_dom_party_t	a, b;
} erx_dom_linked_t;

/*
 * erx_dom_connect(a, b, a_reads, b_reads, area, area_reader),
 * erx_dom_plan_connect's
 * arguments: plans, applies each step in order, and records the
 * connection in the view. On a refused step the children carved so far
 * are destroyed, which deletes the sides, bells and area charged to them and,
 * on erXos's kernel, clears every install of them (K25), and the step's status is returned with
 * *linked untouched: ERX_ENOMEM when a party's outer budget cannot hold
 * its child.
 */
erx_status_t	erx_dom_lib_connect(erx_dom_lib_t *, uint32_t a, uint32_t b,
		    uint32_t a_reads, uint32_t b_reads, uint64_t area,
		    uint32_t area_reader, erx_dom_linked_t *linked)
		    ERX_WARN_UNUSED_RESULT;

/*
 * erx_dom_end_commit, the last step of the machine's ordered end
 * (docs/design-system.md, "Shutting down"): ends the machine as how says,
 * ERX_END_OFF or ERX_END_RESET, with erx_machine_end, and returns only its
 * refusal. It changes no domain of the view, since the end stops every thread
 * at once. Its erx_dom_end_begin, ending record and deadline are not built
 * (docs/todo-liberx.md), so it is committed with no record.
 */
erx_status_t	erx_dom_lib_end_commit(erx_dom_lib_t *, uint32_t how) ERX_WARN_UNUSED_RESULT;

/*
 * A session's code objects (docs/design-system.md, "Code objects for a
 * session"). erx_dom_lib_code_object makes a paged object of size bytes,
 * rounded up to a page, with ERX_MEM_CODE from domain id's own budget
 * through the library's handle to it, and installs a copy into the domain's
 * space with SUPPLY, READ, MAP, CHILD, DUP, GIVE and EXEC, never WRITE and
 * never DESTROY: *number is the object's number, 1 to ERX_CODE_OBJECTS_MAX,
 * and *value the copy's value in the domain's table. ERX_EINVAL for a
 * domain neither built nor running, or a size of 0; ERX_ELIMIT with
 * ERX_CODE_OBJECTS_MAX objects live; ERX_ENOMEM for a size no page count
 * holds; the backend's refusal otherwise, ERX_ENOMEM for the budget's, with
 * nothing kept. erx_dom_lib_code_drop deletes the domain's object number,
 * which removes the copy and every mapping of it; ERX_EINVAL for a number
 * that names none of its live objects, and the backend's refusal of the
 * destroy, which only a bad handle in the row gives, with the row kept. The objects not dropped go with the
 * domain's own budget, whose teardown closes their handles.
 */
erx_status_t	erx_dom_lib_code_object(erx_dom_lib_t *, uint32_t id, uint64_t size,
		    uint32_t *number, uint64_t *value) ERX_WARN_UNUSED_RESULT;
erx_status_t	erx_dom_lib_code_drop(erx_dom_lib_t *, uint32_t id, uint32_t number)
		    ERX_WARN_UNUSED_RESULT;

/* erx_dom_disconnect and erx_dom_retire: their plans' answers. */
erx_status_t	erx_dom_lib_disconnect(erx_dom_lib_t *, uint32_t number) ERX_WARN_UNUSED_RESULT;
erx_status_t	erx_dom_lib_retire(erx_dom_lib_t *, uint32_t id) ERX_WARN_UNUSED_RESULT;

/*
 * Copies ended domain id's crash area, all ERX_CRASH_SIZE bytes, into dst at
 * offset 0, a memory object of the caller's at least that large, with
 * erx_mem_copy: the library never maps the area, so a deleted one fails the
 * copy with ERX_ESTALE instead of faulting. ERX_EINVAL for a domain not
 * ended, or one created without a crash area; the backend's refusal otherwise.
 * The caller reads dst with erx_dom_dump_read before the domain's retire.
 */
erx_status_t	erx_dom_lib_crash_copy(erx_dom_lib_t *, uint32_t id, uint64_t dst)
		    ERX_WARN_UNUSED_RESULT;

/*
 * Domain id's report of topic, ERX_INFO_GROUP or ERX_INFO_BUDGET, from
 * erx_object_info on the library's own handle to the domain's group or own
 * budget, written into window, size bytes, with the backend's answer
 * (docs/design-live.md, "Inspection records"), so the inspector reads
 * another domain's group and budget without a handle of its own. ERX_EINVAL for a domain neither built nor running, whose
 * own budget and group are gone or not yet made, and for any other topic.
 */
erx_status_t	erx_dom_lib_info(erx_dom_lib_t *, uint32_t id, uint32_t topic,
		    void *window, uint64_t size) ERX_WARN_UNUSED_RESULT;

/*
 * The fault thread's wait, outside the lock: the next record at the gates bound
 * to the calling thread, with its label, or the backend's ERX_ETIMEDOUT. A
 * message whose tag is not a record from the kernel, an erx_fault_t of words
 * and no items, is ERX_EINVAL and is not read.
 */
erx_status_t	erx_dom_lib_take(uint64_t wait_by, uint64_t *label,
		    erx_fault_t *record) ERX_WARN_UNUSED_RESULT;

/*
 * The fault thread's handling of one record, under the lock
 * (erx_dom_record_step): a fault stops the domain's space; an exit record
 * destroys the domain's own budget and ends it. True when a domain ended, with
 * *report the end to send.
 */
bool		erx_dom_lib_record(erx_dom_lib_t *, uint64_t label,
		    const erx_fault_t *record, erx_dom_report_t *report);

/*
 * The system domain's one library, which the root's start builds before ERTS
 * runs (docs/design-system.md, "The root task", step 3) and
 * names with erx_dom_lib_system_set; NULL until then. The domain service's
 * NIF module, erx_domain_lib, reaches the library only through it.
 */
erx_dom_lib_t	*erx_dom_lib_system(void);
void		erx_dom_lib_system_set(erx_dom_lib_t *);

/*
 * The library at boot (docs/design-system.md, "The root task", steps 2 and
 * 3). The view is liberx/system/dom_boot_view.c's, pure and built by the
 * root and by the manifest check's host planner alike; the files and the
 * effects are liberx/system/dom_boot.c's. The tables come from memory the
 * caller supplies, one region laid out by erx_dom_boot_layout from the sizes
 * the manifest and the boot image give.
 */
typedef struct erx_dom_boot_sizes {
	uint32_t	max_domains;	/* the manifest's: domain records */
	uint32_t	max_connections; /* the manifest's: connection rows */
	uint32_t	nprincipals;	/* the manifest's principal rows */
	uint32_t	nconfigured;	/* its configured-domain rows */
	uint32_t	ntemplates;	/* its session templates */
	uint32_t	nfiles;		/* the boot image's entries */
	uint32_t	ndevices;	/* the manifest's device rows */
	uint32_t	nservices;	/* its service rows */
	uint32_t	nfacets;	/* its facet rows */
	uint32_t	noperations;	/* its facets' operation rows */
	uint32_t	nparameters;	/* its facets' parameter rows */
	uint32_t	npci_bridges;	/* its PCIe host bridge rows */
	uint32_t	nfirmware;	/* its firmware request records */
} erx_dom_boot_sizes_t;

typedef struct erx_dom_boot_tables {
	erx_dom_t		*domains;	/* max_domains */
	erx_dom_handles_t	*handles;	/* max_domains */
	erx_dom_code_t		*code;		/* max_domains */
	erx_dom_connection_t	*connections;	/* max_connections */
	erx_dom_link_handles_t	*links;		/* max_connections */
	erx_dom_remains_t	*remains;	/* 2 * max_connections */
	uint64_t		*remains_held;	/* 2 * max_connections */
	erx_dom_principal_t	*principals;	/* nprincipals */
	erx_dom_principal_held_t *held;		/* nprincipals */
	erx_dom_configured_t	*configured;	/* nconfigured */
	erx_dom_template_t	*templates;	/* ntemplates */
	erx_dom_file_t		*files;		/* nfiles */
	erx_dom_device_entry_t	*devices;	/* ndevices: the catalogue */
	erx_dom_device_t	*device_records; /* ndevices, entry for entry */
	erx_dom_service_t	*services;	/* nservices */
	erx_dom_facet_t		*facets;	/* nfacets */
	const erx_service_operation_t **operations; /* noperations */
	erx_dom_parameter_t	*parameters;	/* nparameters */
	erx_dom_pci_bridge_t	*pci_bridges;	/* npci_bridges, in device row order */
	erx_mf_firmware_request_t *firmware;	/* nfirmware, in the manifest's order */
} erx_dom_boot_tables_t;

/* The sizes of the view the manifest and a boot image of nfiles entries describe. */
erx_dom_boot_sizes_t erx_dom_view_sizes(const erx_manifest_view_t *, uint32_t nfiles);
/* The same for the opened boot image. */
erx_dom_boot_sizes_t erx_dom_boot_sizes(const erx_manifest_view_t *, const erx_pack_view_t *);

/*
 * Places the tables of sizes in one region starting at base, which is
 * page-aligned, each aligned for its type, and sets *bytes to the region's size; base 0 sizes only.
 * False when the size does not fit a size_t.
 */
bool		erx_dom_boot_layout(const erx_dom_boot_sizes_t *, uintptr_t base,
		    erx_dom_boot_tables_t *tables, size_t *bytes) ERX_WARN_UNUSED_RESULT;

/*
 * Judges file, its kind already set, from head_len bytes at head, the
 * start of its entry: an image whose manifest has this build's magic,
 * version and ABI version is accepted, with its flags. Pure.
 */
void		erx_dom_boot_image(erx_dom_file_t *file, const uint8_t *head, size_t head_len);

/*
 * Builds lib's view from the checked manifest into tables, which
 * erx_dom_boot_layout placed for erx_dom_boot_sizes and whose files hold
 * nfiles judged entries: the header's limits, the principals numbered from 1
 * in row order and each admitted by erx_dom_principal_check, the device
 * catalogue and its placement, the configured rows, each with room in its
 * boot page's strings for what the library adds, the files, and the host
 * name. Pure: it makes no call. NULL, or the
 * reason the manifest cannot give a view, with lib's view left partial.
 */
const char	*erx_dom_view_build(erx_dom_lib_t *, const erx_manifest_view_t *,
		    uint32_t nfiles, const erx_dom_boot_tables_t *tables);

/*
 * Places the framebuffer of entry, a framebuffer row's catalogue entry
 * (erx/dom.h), from the tree's facts fb and format, its format's name: the
 * entry keeps both, and when erx_boot_framebuffer_place places the
 * framebuffer inside the entry's window, ranges[0] becomes its pages and
 * offset and size the framebuffer in them, so a give windows those pages
 * and nothing else. An entry it does not place keeps no range, so its give
 * makes no object. Pure. Returns whether it placed the framebuffer.
 */
bool		erx_dom_view_framebuffer(erx_dom_device_entry_t *entry, const erx_dt_framebuffer_t *fb,
		    const char *format);

/*
 * Joins the tree's facts of a host bridge, tree as erx_dt_bridge filled it
 * with status, to its catalogue (erx/dom.h, docs/design-pcie.md, "Records"):
 * its buses, windows and inbound windows; its index, flags and places stay
 * the manifest's, which the view wrote. A bridge the reader refused gets no
 * windows of either kind and an
 * empty bus range, first 1 and last 0, so every report on it is refused at
 * its first record's bus and its functions are given nothing. Pure.
 */
void		erx_dom_view_bridge(erx_dom_pci_bridge_t *bridge, const erx_pcie_bridge_t *tree,
		    erx_dt_bridge_status_t status);

/*
 * The PCIe domain's report on the bridge of device row index bridge, count
 * records as the device service handed them, into that bridge's
 * catalogue through erx_dom_pci_report (erx/dom.h), against every entry of
 * the view's catalogue (docs/design-pcie.md, "The catalogue and gives").
 * The caller holds the library's lock. ERX_EINVAL with *refusal naming
 * field bridge and record count for a row with no catalogue; otherwise
 * erx_dom_pci_report's status and refusal.
 */
erx_status_t	erx_dom_lib_pci_report(erx_dom_lib_t *, uint32_t bridge, const erx_dom_pci_record_t *records,
		    uint32_t count, erx_dom_pci_refusal_t *refusal) ERX_WARN_UNUSED_RESULT;

/*
 * Writes mode, an ERX_PCIE_MODE_*, into the setting of device row index, a
 * pci row (docs/design-pcie.md, "The catalogue and gives", "Concurrency"): off,
 * a lowering, which the device service writes before it sends it, or
 * decoding or mastering, a raise, which it writes after the PCIe domain's
 * ok. The route and message stay what the give wrote. The caller holds the
 * library's lock. ERX_EINVAL, writing nothing, for a row that is not a pci
 * row, a mode outside the set, or a raise of a function no living domain
 * holds or its catalogue does not give (erx_dom_pci_given), so the library
 * says a raise only of a function a holder holds and could be given now
 * (docs/todo-drivers.md, "PCIe, the start's leftovers"); a holder's end lowers its
 * functions itself.
 */
erx_status_t	erx_dom_lib_pci_mode(erx_dom_lib_t *, uint32_t index, uint32_t mode) ERX_WARN_UNUSED_RESULT;

/*
 * Records domain as answered in the catalogue of every host bridge whose
 * device record names it as its holder (docs/design-pcie.md, "Facets",
 * "Concurrency"): the device service writes it before it sends the answer
 * to that PCIe incarnation's report, and a restarted device service reads
 * it back. The caller holds the library's lock. ERX_EINVAL when domain
 * holds no bridge, 0 included, and nothing is written.
 */
erx_status_t	erx_dom_lib_pci_answered(erx_dom_lib_t *, uint32_t domain) ERX_WARN_UNUSED_RESULT;

/*
 * The firmware entries, the trust point of the device service's firmware requests
 * (docs/design-fiasco.md, "The firmware request"; docs/design-system.md, "Firmware
 * requests"): each makes, through the backend, the row its allow-list resolves from the
 * view (erx_dom_bridge_row, erx_dom_power_row), so a row past the catalogue (ERX_EINVAL)
 * and any ask the device does not offer (ERX_ENOTSUP) reach no mailbox, and otherwise
 * answers erx_firmware_request_row's status; neither request answers more than its
 * status. erx_dom_lib_bridge_firmware: host bridge row bridge's notification, whose
 * status the caller then hands to erx_dom_lib_pci_firmware under the lock.
 * erx_dom_lib_power: phase, of fw_power_phase, of device row device's power line
 * (docs/design-bluetooth.md, "The power line"). The caller holds no lock: the request
 * runs in its thread up to its 1 s deadline, and the view's records it reads are written
 * only as the view is built.
 */
erx_status_t	erx_dom_lib_bridge_firmware(const erx_dom_lib_t *, uint32_t bridge) ERX_WARN_UNUSED_RESULT;
erx_status_t	erx_dom_lib_power(const erx_dom_lib_t *, uint32_t device, uint32_t phase) ERX_WARN_UNUSED_RESULT;
/*
 * erx_dom_lib_cpu_clock: sets CPU clock clock, by its index among the manifest's
 * cpu_clocks, to level, a number on its scale, by the machine row the view resolves
 * (erx_dom_cpu_clock_row; ERX_EINVAL for a clock or a level the tables lack), and gives
 * the firmware's answer, its *length bytes, at most the tag's window, to answer
 * (docs/design-frequency.md, "Setting a level"). Like the other firmware entries it
 * takes no lock.
 */
erx_status_t	erx_dom_lib_cpu_clock(const erx_dom_lib_t *, uint32_t clock, uint32_t level,
		    uint8_t answer[ERX_VC_WINDOW_MAX], uint32_t *length) ERX_WARN_UNUSED_RESULT;

/*
 * The status a firmware request of host bridge row bridge answered, to its catalogue
 * (erx_dom_pci_firmware): ERX_ETIMEDOUT marks it firmware_lost for the boot. A row with no
 * catalogue has nothing to mark. The caller holds the library's lock.
 */
void		erx_dom_lib_pci_firmware(erx_dom_lib_t *, uint32_t bridge, erx_status_t status);

/*
 * The root's view: erx_dom_view_build over every entry of the opened boot
 * image, each judged by erx_dom_boot_image from the bytes the archive holds
 * at its start (liberx/system/dom_boot.c).
 */
const char	*erx_dom_boot_view(erx_dom_lib_t *, const erx_manifest_view_t *,
		    const erx_pack_view_t *, const erx_dom_boot_tables_t *tables);

/*
 * The effects at boot, after erx_dom_boot_view: each principal's budget,
 * carved from the root budget, and group; the fault gate; and the held
 * handles and boot-page values the system's own page gives (its group,
 * time page, pack flags and flags), system_space, the object id by which
 * the kernel's records name the system domain's space, and cpus_online, the
 * machine's CPUs as the backend reports them, to which every plan narrows its
 * grants (erx_grant_effective). It is the one bring-up of a library, so no
 * domain is planned without them. Names lib with
 * erx_dom_lib_system_set. NULL, or the reason a call was refused; the
 * root then ends the machine, so nothing is undone.
 */
const char	*erx_dom_boot_up(erx_dom_lib_t *, const erx_boot_info_t *system_page,
		    uint64_t system_space, uint64_t cpus_online);

/*
 * Manifest startup and restart: erx_dom_create of configured-domain row
 * `row` under domain id `id` and domain pid `domain_pid`, planned by
 * erx_dom_plan_configured and applied as erx_dom_lib_create applies a
 * request's plan. Like every entry, it runs under the caller's one
 * library lock. `row` is the row's index in the
 * manifest's domain table, which the record's origin keeps; manifest
 * startup walks the boot order, and the host planner, which plans the rows
 * in that order, gives the domain at place p of it the id
 * ERX_SYSTEM_DOMAIN_ID + 1 + p, so startup gives the same ids.
 */
erx_status_t	erx_dom_lib_configured(erx_dom_lib_t *, uint32_t id, uint32_t row,
		    erx_dom_pid_t domain_pid, erx_dom_created_t *created) ERX_WARN_UNUSED_RESULT;

/*
 * A session's start: erx_dom_create of a session of session template
 * `template`, the template's index in the view, under domain id `id`,
 * domain pid `domain_pid`, the name_len bytes of `name` the domain
 * service chose and the display_len bytes of `display`, its default
 * display or none for 0, planned by erx_dom_plan_session and applied as
 * erx_dom_lib_create applies a request's plan, under the caller's one
 * library lock.
 */
erx_status_t	erx_dom_lib_session(erx_dom_lib_t *, uint32_t id, uint32_t template,
		    const char *name, uint32_t name_len, const char *display, uint32_t display_len,
		    erx_dom_pid_t domain_pid, erx_dom_created_t *created) ERX_WARN_UNUSED_RESULT;

/*
 * An app's session's start (docs/design-packaging.md, "An app's session"):
 * erx_dom_create of a session of the app in app entry `entry`, from the app
 * template under the entry's principal, with `memory`, the declared memory
 * of the app's record, for its own budget, under domain id `id`, domain
 * pid `domain_pid`, the name_len bytes of `name` the domain service chose
 * and the display_len bytes of `display`, its default display or none for
 * 0, planned by erx_dom_plan_app_session and applied as erx_dom_lib_create
 * applies a request's plan, under the caller's one library lock.
 */
erx_status_t	erx_dom_lib_app_session(erx_dom_lib_t *, uint32_t id, uint32_t entry,
		    uint64_t memory, const char *name, uint32_t name_len, const char *display,
		    uint32_t display_len, erx_dom_pid_t domain_pid,
		    erx_dom_created_t *created) ERX_WARN_UNUSED_RESULT;

#endif /* ERX_DOM_LIB_H */
