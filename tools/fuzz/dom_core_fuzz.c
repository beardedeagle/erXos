/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * Drives the domain library's planning entries with requests, manifest rows,
 * ids and row indexes the input chooses, and aborts when an invariant
 * breaks. The input patches valid starting values (see
 * LLVMFuzzerTestOneInput), so mutations reach deep fields and still plan.
 * An accepted plan must:
 *
 *   pass erx_dom_plan_check, carry the origin of the entry that made it
 *   and the CPU parent that origin selects;
 *   for a request, hold zeros past the arguments and environment;
 *   for a session, hold ERX_DOM_SPACES and the name it was given;
 *   name a free record and an id no record holds;
 *   fit what each carved budget pays for within its size (the outer
 *   budget's crash area and system child, the child's sides and bells);
 *   undo, once fully applied, by destroying exactly its carved budgets,
 *   the last carved first;
 *   record into the view it was planned against, leaving the domain's
 *   record with its grant, its principal within its quota and budget,
 *   and its system connection's row as the plan named them, so a
 *   second plan of the same id is refused.
 * A connection's plan, likewise, records into its view, and a second plan
 * of the same pair takes another row and the next number. A PCIe placing
 * report (entry 6) is taken only when every record's structures lie apart
 * inside its memory BARs, and is never refused, naming a structure, for a
 * record whose structures do (fuzz_pci).
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "erx/abi_reader.h"
#include "erx/dom.h"

int LLVMFuzzerTestOneInput(const uint8_t *, size_t);

#define FUZZ_MIB	(UINT64_C(1) << 20)

static const erx_dom_t fuzz_domains[2] = { { .id = 9 }, { 0 } };
static const erx_dom_connection_t fuzz_connections[2] = {
	{ .number = 1 }, { 0 }
};

static const erx_dom_file_t fuzz_files[] = {
	{ ERX_ENTRY_IMAGE, 0, true, 0, 1 * ERX_PAGE_SIZE, 100 },
	{ ERX_ENTRY_IMAGE, 0, true, ERX_IMAGE_JIT, 2 * ERX_PAGE_SIZE, 100 },
	{ ERX_ENTRY_FILE, 0, false, 0, 3 * ERX_PAGE_SIZE, 100 },
	{ ERX_ENTRY_FILE, 0, false, 0, 4 * ERX_PAGE_SIZE, 100 },
	{ ERX_ENTRY_FILE, ERX_ENTRY_SYSTEM, false, 0, 5 * ERX_PAGE_SIZE, 100 },
	{ ERX_ENTRY_FILE, ERX_ENTRY_SEAL, false, 0, 6 * ERX_PAGE_SIZE, 100 },
};

static erx_grant_t
fuzz_grant(uint64_t quota, uint64_t cpuset)
{
	erx_grant_t grant;

	memset(&grant, 0, sizeof(grant));
	grant.quota_ns = quota;
	grant.period_ns = quota == ERX_QUOTA_NONE ? 0 : UINT64_C(10000000);
	grant.cpuset = cpuset;
	grant.slice_us = ERX_SLICE_MIN_US;
	grant.ceiling.raw = 40;
	return (grant);
}

static erx_runtime_limits_t
fuzz_limits(uint32_t scale)
{
	return ((erx_runtime_limits_t){ .max_frame = 65536 * scale,
	    .max_message_heap = 1048576 * scale, .funnel_depth = 64 * scale,
	    .exports = 256 * scale, .tmp = FUZZ_MIB * scale,
	    .overlay = FUZZ_MIB * scale, .atoms = 4096 * scale,
	    .foreign_atoms = 1024 * scale, .processes = 1024 * scale,
	    .peer_held = FUZZ_MIB * scale,
	    .peer_held_total = 4 * FUZZ_MIB * scale });
}

/* The size a plan carves for budget, or 0 when it carves none. */
static uint64_t
fuzz_carved(const erx_dom_plan_t *plan, erx_dom_obj_t budget)
{
	for (uint32_t index = 0; index < plan->nsteps; index++)
		if (plan->steps[index].kind == ERX_DOM_STEP_CARVE &&
		    plan->steps[index].obj == budget)
			return (plan->steps[index].size);
	return (0);
}

/* The bytes a plan charges or carves on budget; bells cost their reserve. */
static uint64_t
fuzz_charged(const erx_dom_plan_t *plan, erx_dom_obj_t budget)
{
	const erx_dom_step_t *step;
	uint64_t total = 0;

	for (uint32_t index = 0; index < plan->nsteps; index++) {
		step = &plan->steps[index];
		if (step->budget != budget)
			continue;
		if (step->kind == ERX_DOM_STEP_CARVE ||
		    step->kind == ERX_DOM_STEP_MEM)
			total += step->size;
		else if (step->kind == ERX_DOM_STEP_BELL)
			total += ERX_DOM_BELL_BYTES;
	}
	return (total);
}

/*
 * Everything one run lets the input choose: the request and its limits,
 * the configured and partial-boot rows, and the id and row the entries
 * plan. Patches overwrite it starting from valid values.
 */
typedef struct fuzz_input {
	erx_dom_spec_t		req;
	erx_runtime_limits_t	limits;
	uint32_t		given, id, row;
	erx_dom_configured_t	configured;
	/* The manifest strings the configured row points into (fuzz_row_strings). */
	char			names[ERX_DOM_NAME_MAX];
	char			strings[ERX_BOOT_STRINGS_MAX];
	erx_dom_partial_t	partial;
	/* The entries after creation: their records, rows and arguments. */
	erx_dom_t		doms[3];
	erx_dom_connection_t	conns[3];
	erx_dom_remains_t	remains[6];
	uint32_t		a, b, a_reads, b_reads, number, next;
	uint64_t		area;		/* a connection's pixel area and its reader */
	uint32_t		area_reader;
	uint64_t		label;
	erx_fault_t		record;
	/* A unit's give over the input's two-entry catalogue, and a principal's check. */
	erx_dom_device_entry_t	devs[2];
	erx_dom_device_t	dev_records[2];
	uint32_t		dev_index;	/* the unit row given */
	erx_dom_principal_t	principal;
	/* The session template, planned at row and named by req's name. */
	erx_dom_template_t	template;
} fuzz_input_t;

/*
 * The entries after creation over the input's records and rows: connect
 * (connect true), or disconnect, retire, stop and the record step. Each
 * result names only records and rows the view holds, a connection's plan
 * passes its check with each object on its reader's child, and its undo
 * is its two carves, last first. A unit's give goes to a domain being
 * created into a free record, holds every entry of the unit and none that
 * a living domain holds, passes its check, keeps each window inside the
 * unit's driven ranges and each device's registers whole in its window,
 * and undoes every object it made; a principal's record
 * starts with no counts. A retire destroys the outer budget only when no
 * row names the domain and otherwise lists a free remains row, and a
 * disconnect destroys remains only with the last row naming their id.
 */
/*
 * The configured row as the boot view holds it: its name, arguments and
 * environment point into the manifest's strings, and boot_configured held
 * their lengths to ERX_DOM_NAME_MAX and ERX_BOOT_STRINGS_MAX. Patches choose
 * the lengths and the bytes, never the pointers, so these are set again
 * after the patches, into the input's own strings, and the lengths held to
 * them. The session template's arguments and environment are held the
 * same way, as boot_templates holds them.
 */
static void fuzz_row_strings(fuzz_input_t *in);

/*
 * A placing report of two records on a bridge whose one memory window moves
 * PCI 0xc0000000 to CPU 0x600000000: a ready function whose 4 KiB BAR 0
 * holds four virtio regions and its MSI-X table, and an unplaced one whose
 * 4 GiB BAR 0 holds its notify region near its end. Patches move the
 * regions, the table, the BARs and the states.
 */
typedef struct {
	erx_pcie_function_t	records[2];
} fuzz_pci_t;

/*
 * The structures' rule restated from docs/design-virtio-pci.md, "Regions":
 * every region of nonzero length, and the MSI-X table when the record has
 * one, lies in a memory BAR within its hardware size, 2^size_log2, and no
 * two in one BAR share a byte; a region of length 0 is all zero and only
 * notify has a stride.
 */
static bool
fuzz_pci_apart(const erx_pcie_function_t *record)
{
	const erx_pcie_region_t *const regions[4] = { &record->virtio_common, &record->virtio_notify,
	    &record->virtio_isr, &record->virtio_device };
	uint64_t bar[5], start[5], end[5];
	uint32_t count = 0;

	for (uint32_t at = 0; at < 4; at++) {
		if (regions[at]->stride != 0 && at != 1)
			return (false);
		if (regions[at]->length == 0) {
			if (regions[at]->bar != 0 || regions[at]->offset != 0 || regions[at]->stride != 0)
				return (false);
			continue;
		}
		bar[count] = regions[at]->bar;
		start[count] = regions[at]->offset;
		end[count++] = (uint64_t)regions[at]->offset + regions[at]->length;
	}
	if (record->msix_offset != 0) {
		bar[count] = record->msix_table_bar;
		start[count] = record->msix_table_offset;
		end[count++] = (uint64_t)record->msix_table_offset + 16 * (uint64_t)record->msix_table_size;
	}
	for (uint32_t at = 0; at < count; at++) {
		if (bar[at] > 5 || record->bars[bar[at]].kind != ERX_PCIE_BAR_MEMORY ||
		    record->bars[bar[at]].size_log2 > 63 || end[at] > UINT64_C(1) << record->bars[bar[at]].size_log2)
			return (false);
		for (uint32_t other = 0; other < at; other++) {
			if (bar[other] == bar[at] && start[other] < end[at] && start[at] < end[other])
				return (false);
		}
	}
	return (true);
}

static bool
fuzz_pci_structure_field(const char *field)
{
	static const char *const fields[] = { "virtio_common", "virtio_notify", "virtio_isr", "virtio_device",
	    "msix_table_offset" };

	for (size_t at = 0; at < sizeof(fields) / sizeof(fields[0]); at++) {
		if (strcmp(field, fields[at]) == 0)
			return (true);
	}
	return (false);
}

static void
fuzz_pci(const fuzz_pci_t *in)
{
	erx_dom_pci_bridge_t bridge = { .facts = { .index = 3, .bus_first = 0, .bus_last = 1,
	    .windows = { { .pci = UINT64_C(0xc0000000), .cpu = UINT64_C(0x600000000), .size = 0x40000000 } } } };
	uint8_t bytes[2][ERX_PCIE_FUNCTION_SIZE];
	erx_dom_pci_record_t records[2];
	erx_dom_pci_refusal_t refusal = { .field = "" };
	erx_pcie_function_t decoded[2];

	for (uint32_t at = 0; at < 2; at++) {
		(void)erx_pcie_function_encode(&in->records[at], bytes[at], sizeof(bytes[at]));
		/* The record as the intake reads it: a value outside its set refuses it as "record". */
		if (!erx_pcie_function_decode(bytes[at], sizeof(bytes[at]), &decoded[at]))
			return;
		records[at] = (erx_dom_pci_record_t){ bytes[at], sizeof(bytes[at]) };
	}
	if (erx_dom_pci_report(&bridge, NULL, 0, records, 2, &refusal) == ERX_OK) {
		if (!fuzz_pci_apart(&decoded[0]) || !fuzz_pci_apart(&decoded[1]))
			abort();
		return;
	}
	if (fuzz_pci_structure_field(refusal.field) && (refusal.record >= 2 || fuzz_pci_apart(&decoded[refusal.record])))
		abort();
}

/*
 * Whether every byte of window step lies in a range of a driven device of
 * the give, so that a window reaches no page outside the unit's driven
 * devices. The walk moves to the furthest end of a range holding its
 * position, so it takes at most one pass per range; the give's ranges are
 * well formed (erx_dom_plan_unit_give) and its window unwrapped
 * (erx_dom_unit_check).
 */
static bool
fuzz_window_covered(const erx_dom_device_entry_t *devs, const erx_dom_unit_plan_t *give,
    const erx_dom_step_t *window)
{
	const erx_dom_device_entry_t *entry;
	const erx_dom_range_t *range;
	uint64_t at = window->base, next;

	while (at - window->base < window->size) {
		next = at;
		for (uint32_t d = 0; d < give->ndevices; d++) {
			entry = &devs[give->devices[d].index];
			for (uint32_t r = 0; erx_dom_entry_driven(entry) && r < entry->nranges; r++) {
				range = &entry->ranges[r];
				if (at >= range->base && at - range->base < range->size &&
				    range->base + range->size > next)
					next = range->base + range->size;
			}
		}
		if (next == at)
			return (false);
		at = next;
	}
	return (true);
}

static void
fuzz_row_strings(fuzz_input_t *in)
{
	erx_dom_configured_t *row = &in->configured;
	erx_dom_template_t *template = &in->template;

	if (row->name_len > sizeof(in->names))
		row->name_len = sizeof(in->names);
	if (row->args_len > sizeof(in->strings))
		row->args_len = sizeof(in->strings);
	if (row->env_len > sizeof(in->strings) - row->args_len)
		row->env_len = (uint32_t)(sizeof(in->strings) - row->args_len);
	row->name = in->names;
	row->args = in->strings;
	row->env = in->strings + row->args_len;
	if (template->args_len > sizeof(in->strings))
		template->args_len = sizeof(in->strings);
	if (template->env_len > sizeof(in->strings) - template->args_len)
		template->env_len = (uint32_t)(sizeof(in->strings) - template->args_len);
	template->args = in->strings;
	template->env = in->strings + template->args_len;
}

/* The rows of the three that name id. */
static uint32_t
fuzz_naming(const erx_dom_connection_t *conns, uint32_t id)
{
	uint32_t count = 0;

	for (uint32_t index = 0; index < 3; index++)
		if (conns[index].number != 0 && (conns[index].a == id || conns[index].b == id))
			count++;
	return (count);
}

static void
fuzz_life(const fuzz_input_t *in, bool connect)
{
	/* Holds every record's and remains' bytes, so retires and disconnects can succeed. */
	erx_dom_principal_t held = { .number = 1, .domains = 3, .carved = 64 * FUZZ_MIB };
	erx_dom_t doms[3];
	erx_dom_connection_t conns[3];
	erx_dom_remains_t remains[6];
	erx_dom_device_entry_t devs[2];
	erx_dom_view_t view = { .domains = doms, .max_domains = 3,
	    .connections = conns, .max_connections = 3,
	    .remains = remains, .max_remains = 6,
	    .next_connection = in->next, .system_space = 4000,
	    .devices = devs, .device_records = in->dev_records,
	    .ndevices = 2, .principals = &held, .nprincipals = 1 };
	erx_dom_link_plan_t link, again;
	erx_dom_unit_plan_t give;
	/* A creation plan holds a specification with its strings: too large for a stack. */
	static erx_dom_plan_t holder;
	erx_dom_obj_t made[ERX_DOM_UNIT_STEPS];
	erx_dom_principal_t principal;
	uint32_t nmade;
	erx_dom_teardown_t teardown;
	erx_dom_action_t action;
	erx_dom_obj_t undo[ERX_DOM_LINK_STEPS];
	uint8_t raw;

	/* The library writes its own records, so a flag is always a bool. */
	memcpy(doms, in->doms, sizeof(doms));
	memcpy(conns, in->conns, sizeof(conns));
	memcpy(remains, in->remains, sizeof(remains));
	for (uint32_t index = 0; index < 3; index++) {
		memcpy(&raw, &conns[index].closing, 1);
		conns[index].closing = (raw & 1) != 0;
	}
	memcpy(devs, in->devs, sizeof(devs));
	for (uint32_t index = 0; index < 2; index++) {
		memcpy(&raw, &devs[index].confined, 1);
		devs[index].confined = (raw & 1) != 0;
	}

	if (connect) {
		if (erx_dom_plan_connect(&view, in->a, in->b, in->a_reads,
		    in->b_reads, in->area, in->area_reader, &link) != ERX_OK)
			return;
		if (erx_dom_link_check(&link) != ERX_OK || link.a == link.b ||
		    link.a_slot >= 3 || link.b_slot >= 3 || link.row >= 3 ||
		    doms[link.a_slot].id != in->a ||
		    doms[link.b_slot].id != in->b ||
		    conns[link.row].number != 0 || link.number != in->next ||
		    erx_dom_link_undo(&link, link.nsteps, undo) != 2 ||
		    undo[0] != ERX_DOM_OBJ_LINK_BUDGET_B ||
		    undo[1] != ERX_DOM_OBJ_LINK_BUDGET_A)
			abort();
		for (uint32_t index = 0; index < link.nsteps; index++)
			if ((link.steps[index].obj == ERX_DOM_OBJ_SIDE_A &&
			    link.steps[index].kind == ERX_DOM_STEP_MEM &&
			    link.steps[index].budget != ERX_DOM_OBJ_LINK_BUDGET_B) ||
			    (link.steps[index].obj == ERX_DOM_OBJ_SIDE_B &&
			    link.steps[index].kind == ERX_DOM_STEP_MEM &&
			    link.steps[index].budget != ERX_DOM_OBJ_LINK_BUDGET_A) ||
			    /* The pixel area: whole pages, on its reader's child. */
			    ((link.steps[index].obj == ERX_DOM_OBJ_AREA_A ||
			    link.steps[index].obj == ERX_DOM_OBJ_AREA_B) &&
			    link.steps[index].kind == ERX_DOM_STEP_MEM &&
			    (link.steps[index].size != in->area ||
			    in->area % ERX_PAGE_SIZE != 0 ||
			    link.steps[index].budget != (in->area_reader == in->a ?
			    ERX_DOM_OBJ_LINK_BUDGET_A : ERX_DOM_OBJ_LINK_BUDGET_B))))
				abort();
		if (link.area_reader != (in->area == 0 ? 0 : in->area_reader))
			abort();
		/* The record is what the next plan of the pair sees. */
		if (erx_dom_link_record(&view, &link) != ERX_OK ||
		    conns[link.row].number != link.number ||
		    conns[link.row].a != in->a || conns[link.row].b != in->b ||
		    doms[link.a_slot].labels != link.steps[4].label ||
		    doms[link.b_slot].labels != link.steps[5].label ||
		    view.next_connection != (link.number == UINT32_MAX ? 0 :
		    link.number + 1))
			abort();
		if (erx_dom_plan_connect(&view, in->a, in->b, in->a_reads,
		    in->b_reads, in->area, in->area_reader, &again) == ERX_OK &&
		    (again.row == link.row || again.number != view.next_connection))
			abort();
		return;
	}
	if (erx_dom_plan_disconnect(&view, in->number, &teardown) == ERX_OK) {
		if (teardown.index >= 3 || in->number == 0 ||
		    conns[teardown.index].number != in->number ||
		    teardown.ndestroy == 0 || teardown.ndestroy > 2 ||
		    teardown.nremains > 2)
			abort();
		/* Remains go only with the last row naming their id. */
		for (uint32_t index = 0; index < teardown.nremains; index++)
			if (teardown.remains[index] >= 6 ||
			    fuzz_naming(conns, remains[teardown.remains[index]].id) != 1 ||
			    (conns[teardown.index].a != remains[teardown.remains[index]].id &&
			    conns[teardown.index].b != remains[teardown.remains[index]].id))
				abort();
	}
	if (erx_dom_plan_retire(&view, in->a, &teardown) == ERX_OK) {
		if (teardown.index >= 3 ||
		    doms[teardown.index].state != ERX_DOM_ENDED)
			abort();
		/* The outer budget is destroyed only when no row holds a child of it. */
		if (teardown.nremains == 0 ? fuzz_naming(conns, in->a) != 0 :
		    teardown.nremains != 1 || teardown.remains[0] >= 6 ||
		    remains[teardown.remains[0]].id != 0 ||
		    fuzz_naming(conns, in->a) == 0)
			abort();
		for (uint32_t index = 0; index < 3; index++)
			if (conns[index].number != 0 && conns[index].a == ERX_SYSTEM_DOMAIN_ID &&
			    conns[index].b == in->a)
				abort();
	}
	if (erx_dom_plan_stop(&view, in->b, in->record.status, &action) ==
	    ERX_OK && (action.slot >= 3 || doms[action.slot].id != in->b))
		abort();
	erx_dom_record_step(&view, in->label, &in->record, &action);
	if (action.kind != ERX_DOM_ACT_DROP && (action.slot >= 3 ||
	    doms[action.slot].id != in->label ||
	    (doms[action.slot].state != ERX_DOM_BUILT &&
	    doms[action.slot].state != ERX_DOM_RUNNING)))
		abort();
	/* A give to a configured domain being created into record in->b % 3. */
	memset(&holder, 0, sizeof(holder));
	holder.spec.id = in->a;
	holder.spec.origin = (erx_dom_origin_t){ ERX_DOM_CONFIGURED, (uint32_t)(in->label & 1) };
	holder.slot = in->b % 3;
	if (erx_dom_plan_unit_give(&view, &holder, in->dev_index, &give) ==
	    ERX_OK) {
		nmade = 0;
		for (uint32_t index = 0; index < give.nsteps; index++)
			nmade += give.steps[index].kind != ERX_DOM_STEP_INSTALL &&
			    give.steps[index].kind != ERX_DOM_STEP_CONTIGUOUS;
		if (erx_dom_unit_check(&give) != ERX_OK || give.ndevices > 2 ||
		    give.slot != holder.slot || doms[give.slot].id != 0 || give.holder != in->a ||
		    erx_dom_unit_undo(&give, give.nsteps, made) != nmade)
			abort();
		/* Every device of the unit, each on the holder's row and held by no living domain. */
		for (uint32_t d = 0; d < give.ndevices; d++) {
			if (give.devices[d].index >= 2 || devs[give.devices[d].index].unit != in->dev_index ||
			    !erx_dom_from_row(&holder.spec.origin, devs[give.devices[d].index].row))
				abort();
			for (uint32_t index = 0; index < 3; index++)
				if (doms[index].id != 0 &&
				    doms[index].id == in->dev_records[give.devices[d].index].holder &&
				    (doms[index].state == ERX_DOM_BUILT ||
				    doms[index].state == ERX_DOM_RUNNING))
					abort();
		}
		/* Distinct devices (erx_dom_unit_check), each of the unit, as many as the unit has. */
		if (give.ndevices != (devs[0].unit == in->dev_index) + (devs[1].unit == in->dev_index))
			abort();
		/*
		 * Each window covers only pages of the unit's driven devices' ranges,
		 * and is apart from every other: no page in two windows.
		 */
		for (uint32_t index = 0; index < give.nsteps; index++) {
			const erx_dom_step_t *window = &give.steps[index];

			if (window->kind != ERX_DOM_STEP_WINDOW)
				continue;
			if (!fuzz_window_covered(devs, &give, window))
				abort();
			for (uint32_t other = 0; other < index; other++)
				if (give.steps[other].kind == ERX_DOM_STEP_WINDOW &&
				    window->base < give.steps[other].base + give.steps[other].size &&
				    give.steps[other].base < window->base + window->size)
					abort();
		}
		/* Each device's facts are its entry's, and its registers lie whole in its window. */
		for (uint32_t d = 0; d < give.ndevices; d++) {
			const erx_dom_unit_device_t *device = &give.devices[d];
			const erx_dom_device_entry_t *entry = &devs[device->index];

			if (device->driven != erx_dom_entry_driven(entry) ||
			    device->nranges != entry->nranges || device->reg_offset != entry->offset ||
			    device->reg_size != entry->size)
				abort();
			for (uint32_t range = 0; range < device->nranges; range++)
				if (device->ranges[range].base != entry->ranges[range].base ||
				    device->ranges[range].size != entry->ranges[range].size)
					abort();
			for (uint32_t index = 0; index < give.nsteps; index++)
				if (device->window != ERX_DOM_UNIT_NONE &&
				    give.steps[index].kind == ERX_DOM_STEP_WINDOW &&
				    give.steps[index].obj == ERX_DOM_OBJ_DEV_WINDOW + device->window &&
				    (device->offset >= give.steps[index].size ||
				    entry->size > give.steps[index].size - device->offset))
					abort();
		}
	}
	if (erx_dom_principal_check(&view, &in->principal, &principal) ==
	    ERX_OK && (principal.carved != 0 || principal.domains != 0 ||
	    principal.number == held.number ||
	    principal.number != in->principal.number ||
	    principal.memory == 0 || principal.memory % ERX_PAGE_SIZE != 0))
		abort();
}

static void
fuzz_check(const fuzz_input_t *in, uint32_t origin, const erx_dom_view_t *view,
    const erx_dom_plan_t *plan)
{
	const erx_dom_spec_t *spec = &plan->spec;
	erx_dom_obj_t undo[ERX_DOM_PLAN_STEPS_MAX];
	uint32_t count, carves = 0;
	size_t used;

	if (erx_dom_plan_check(plan) != ERX_OK ||
	    plan->nsteps > ERX_DOM_PLAN_STEPS_MAX ||
	    spec->origin.kind != origin ||
	    plan->parent != (origin == ERX_DOM_CONFIGURED ?
	    ERX_DOM_PARENT_SYSTEM : ERX_DOM_PARENT_PRINCIPAL))
		abort();
	if (origin == ERX_DOM_REQUEST) {
		used = (size_t)in->req.args_len + in->req.env_len;
		for (size_t index = used; index < sizeof(spec->strings); index++)
			if (spec->strings[index] != 0)
				abort();
	}
	if (origin == ERX_DOM_SESSION &&
	    ((spec->flags & ERX_DOM_SPACES) == 0 || spec->origin.record != 0 ||
	    spec->name_len != in->req.name_len ||
	    memcmp(spec->name, in->req.name, spec->name_len) != 0))
		abort();
	if (spec->id <= ERX_SYSTEM_DOMAIN_ID || plan->slot >= view->max_domains ||
	    view->domains[plan->slot].id != 0)
		abort();
	for (uint32_t index = 0; index < view->max_domains; index++)
		if (view->domains[index].id == spec->id)
			abort();
	if (fuzz_charged(plan, ERX_DOM_OBJ_OUTER) >
	    fuzz_carved(plan, ERX_DOM_OBJ_OUTER) ||
	    fuzz_charged(plan, ERX_DOM_OBJ_SYS_BUDGET) >
	    fuzz_carved(plan, ERX_DOM_OBJ_SYS_BUDGET))
		abort();

	count = erx_dom_plan_undo(plan, plan->nsteps, undo);
	for (uint32_t index = plan->nsteps; index > 0; index--) {
		if (plan->steps[index - 1].kind != ERX_DOM_STEP_CARVE)
			continue;
		if (carves >= count || undo[carves] != plan->steps[index - 1].obj)
			abort();
		carves++;
	}
	if (carves != count)
		abort();
}

/*
 * Records an accepted plan into the view it was planned against: it must
 * fit, and leave the record, the principal's counts within its quota and
 * budget, the grant and the system connection's row as the plan named
 * them.
 */
static void
fuzz_record(erx_dom_view_t *view, const erx_dom_plan_t *plan)
{
	const erx_dom_spec_t *spec = &plan->spec;
	const erx_dom_principal_t *principal = &view->principals[0];
	const erx_dom_t *dom = &view->domains[plan->slot];
	const erx_dom_connection_t *row;

	if (erx_dom_plan_record(view, plan) != ERX_OK || dom->id != spec->id ||
	    dom->state != ERX_DOM_BUILT ||
	    dom->system_connection != plan->connection ||
	    principal->domains > principal->domains_max ||
	    principal->carved > principal->memory ||
	    memcmp(&dom->grant, &spec->grant, sizeof(spec->grant)) != 0)
		abort();
	if (plan->connection_row != ERX_DOM_NO_ROW) {
		row = &view->connections[plan->connection_row];
		if (row->number != plan->connection ||
		    row->a != ERX_SYSTEM_DOMAIN_ID || row->b != spec->id)
			abort();
	}
}

/*
 * The input's patches after its first byte, each a little-endian u16
 * offset into the size bytes at target (modulo size), a length byte and
 * that many bytes, clipped at its end.
 */
static void
fuzz_patch(uint8_t *target, size_t size, const uint8_t *bytes, size_t length)
{
	size_t at = 1, offset, count;

	while (length - at >= 3) {
		offset = ((size_t)bytes[at] | (size_t)bytes[at + 1] << 8) % size;
		count = bytes[at + 2];
		at += 3;
		if (count > length - at)
			count = length - at;
		if (count > size - offset)
			count = size - offset;
		memcpy(target + offset, bytes + at, count);
		at += count;
	}
}

/*
 * The input: one byte picking the entry (0 request, 1 configured, 2
 * partial boot, 3 connect, 4 disconnect, retire, stop and the record
 * step, 5 session, 6 a PCIe placing report), then patches over the
 * entry's fuzz_input_t, or its fuzz_pci_t for entry 6 (fuzz_patch).
 */
int
LLVMFuzzerTestOneInput(const uint8_t *bytes, size_t length)
{
	erx_dom_principal_t principal = { .number = 1, .memory = 64 * FUZZ_MIB,
	    .domains_max = 4, .share = fuzz_grant(UINT64_C(20000000), 0xf),
	    .default_limits = fuzz_limits(1), .ceiling_limits = fuzz_limits(2) };
	fuzz_input_t in = {
		.req = { .id = 5, .principal = 1, .release = 2,
		    .release_files = 2, .memory = 4 * FUZZ_MIB, .outer = FUZZ_MIB,
		    .grant = fuzz_grant(UINT64_C(10000000), 0x3), .lane = 65536,
		    .connections = 2, .args_len = 2, .strings = "a",
		    .name_len = 3, .name = "dom" },
		.limits = fuzz_limits(1), .given = 0, .id = 6, .row = 0,
		.configured = { .principal = 1, .flags = ERX_DOM_SPACES,
		    .release = 2, .release_files = 2, .runtime = 1,
		    .memory = 4 * FUZZ_MIB, .outer = FUZZ_MIB,
		    .grant = fuzz_grant(UINT64_C(5000000), 0x3),
		    .spaces = fuzz_grant(UINT64_C(2500000), 0x1),
		    .runtime_limits = fuzz_limits(1), .lane = 65536,
		    .connections = 2, .name_len = 3 },
		.names = "srv",
		.partial = { .runtime = 0, .memory = FUZZ_MIB, .outer = 64 * 1024,
		    .grant = fuzz_grant(UINT64_C(1000000), 0x1) },
		.doms = { { .id = 5, .state = ERX_DOM_RUNNING, .budget = { 51 },
		    .origin = { ERX_DOM_CONFIGURED, 0 },
		    .outer = { 52 }, .connections = 2, .labels = 1 },
		    { .id = 6, .principal = 1, .state = ERX_DOM_ENDED, .budget = { 61 },
		    .outer = { 62 }, .connections = 2, .labels = 1 },
		    { .id = 7, .state = ERX_DOM_BUILT, .budget = { 71 },
		    .outer = { 72 }, .connections = 1, .labels = 1 } },
		.conns = { { .number = 1, .a = ERX_SYSTEM_DOMAIN_ID, .b = 5,
		    .budget_b = { 53 } }, { .number = 2, .a = 5, .b = 6,
		    .budget_a = { 54 }, .budget_b = { 63 }, .closing = true },
		    { .number = 3, .a = 9, .b = 5, .budget_a = { 93 },
		    .budget_b = { 55 }, .closing = true } },
		.remains = { { .id = 9, .principal = 1, .outer = { 92 }, .bytes = 4096 } },
		.a = 5, .b = 7, .a_reads = 65536, .b_reads = 16384, .number = 2,
		.area = 8192, .area_reader = 7,
		.next = 3, .label = 5, .record = { .kind = ERX_FAULT_EXIT },
		.devs = { { .nranges = 1, .nlines = 1,
		    .ranges = { { 0x0a003000, 0x1000 } }, .memory = FUZZ_MIB },
		    { .nranges = 2, .nlines = 2, .ranges = { { 0x10000000, 0x4000 },
		    { 0x10010000, 0x1000 } }, .confined = true } },
		.dev_records = { { .index = 0 }, { .index = 1, .holder = 6 } },
		.principal = { .number = 2, .memory = 16 * FUZZ_MIB, .domains_max = 2,
		    .share = fuzz_grant(UINT64_C(5000000), 0x3),
		    .default_limits = fuzz_limits(1), .ceiling_limits = fuzz_limits(2) },
		.template = { .principal = 1, .flags = ERX_DOM_SPACES,
		    .release = 2, .release_files = 2, .runtime = 1,
		    .memory = 4 * FUZZ_MIB, .outer = FUZZ_MIB,
		    .grant = fuzz_grant(UINT64_C(5000000), 0x3),
		    .spaces = fuzz_grant(UINT64_C(2500000), 0x1),
		    .runtime_limits = fuzz_limits(1), .lane = 65536,
		    .connections = 2 },
	};
	erx_dom_t domains[2];
	erx_dom_connection_t connections[2];
	erx_dom_view_t view = { .domains = domains, .max_domains = 2,
	    .connections = connections, .max_connections = 2,
	    .principals = &principal, .nprincipals = 1, .files = fuzz_files,
	    .nfiles = sizeof(fuzz_files) / sizeof(fuzz_files[0]),
	    .configured = &in.configured, .nconfigured = 1,
	    .partial = &in.partial, .npartial = 1, .partial_principal = 1,
	    .templates = &in.template, .ntemplates = 1,
	    .native_limits = fuzz_limits(1),
	    .system_grant = fuzz_grant(ERX_QUOTA_NONE, 0xf),
	    .system_reserve = 250, .system_lane = 16384,
	    .next_connection = 1, .cpus_online = 0xf };
	uint8_t *target = (uint8_t *)&in;
	erx_dom_plan_t plan;
	erx_status_t status;
	uint32_t origin;

	if (length == 0)
		return (0);
	if (bytes[0] % 7 == 6) {
		const erx_pcie_bar_t bar = { .kind = ERX_PCIE_BAR_MEMORY, .flags = ERX_PCIE_BAR_ADDR64 | ERX_PCIE_BAR_PLACED,
		    .size_log2 = 12, .address = UINT64_C(0xc0000000) };
		fuzz_pci_t pci = { .records = {
			{ .bridge = 3, .bus = 1, .state = ERX_PCIE_STATE_READY, .vendor = 0x1af4, .device_id = 0x1041,
			    .bars = { bar }, .msix_offset = 0x40, .msix_table_size = 2, .msix_table_offset = 0xfe0,
			    .virtio_common = { .length = 0x100 }, .virtio_notify = { .offset = 0x100, .length = 0x100,
			    .stride = 4 }, .virtio_isr = { .offset = 0x200, .length = 4 },
			    .virtio_device = { .offset = 0x800, .length = 0x7e0 } },
			{ .bridge = 3, .bus = 1, .device = 1, .state = ERX_PCIE_STATE_UNPLACED, .vendor = 0x1af4,
			    .device_id = 0x1042, .bars = { { .kind = ERX_PCIE_BAR_MEMORY, .flags = ERX_PCIE_BAR_ADDR64,
			    .size_log2 = 32 } }, .virtio_notify = { .offset = 0xfffff000, .length = 0x1000, .stride = 4 } } } };

		fuzz_patch((uint8_t *)&pci, sizeof(pci), bytes, length);
		fuzz_pci(&pci);
		return (0);
	}
	fuzz_patch(target, sizeof(in), bytes, length);
	fuzz_row_strings(&in);

	/* Each run starts from the same records; a record writes only these. */
	memcpy(domains, fuzz_domains, sizeof(domains));
	memcpy(connections, fuzz_connections, sizeof(connections));
	if (bytes[0] % 7 == 3 || bytes[0] % 7 == 4) {
		fuzz_life(&in, bytes[0] % 7 == 3);
		return (0);
	}
	switch (bytes[0] % 7) {
	case 0:
		origin = ERX_DOM_REQUEST;
		status = erx_dom_plan_request(&view, &in.req, &in.limits,
		    in.given, &plan);
		break;
	case 1:
		origin = ERX_DOM_CONFIGURED;
		status = erx_dom_plan_configured(&view, in.id, in.row, ERX_DOM_PID_NONE, &plan);
		break;
	case 5:
		origin = ERX_DOM_SESSION;
		status = erx_dom_plan_session(&view, in.id, in.row, in.req.name,
		    in.req.name_len, in.req.name, in.req.name_len, ERX_DOM_PID_NONE, &plan);
		break;
	default:
		origin = ERX_DOM_PARTIAL_BOOT;
		status = erx_dom_plan_partial(&view, in.id, in.row, &plan);
		break;
	}
	if (status != ERX_OK)
		return (0);
	fuzz_check(&in, origin, &view, &plan);
	fuzz_record(&view, &plan);
	switch (origin) {
	case ERX_DOM_REQUEST:
		status = erx_dom_plan_request(&view, &in.req, &in.limits,
		    in.given, &plan);
		break;
	case ERX_DOM_CONFIGURED:
		status = erx_dom_plan_configured(&view, in.id, in.row, ERX_DOM_PID_NONE, &plan);
		break;
	case ERX_DOM_SESSION:
		status = erx_dom_plan_session(&view, in.id, in.row, in.req.name,
		    in.req.name_len, in.req.name, in.req.name_len, ERX_DOM_PID_NONE, &plan);
		break;
	default:
		status = erx_dom_plan_partial(&view, in.id, in.row, &plan);
		break;
	}
	if (status == ERX_OK)
		abort();
	return (0);
}
