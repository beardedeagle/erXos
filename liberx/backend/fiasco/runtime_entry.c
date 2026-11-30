/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * The system's program on the native root: binds the boot archive as the release, as the
 * hosted entry does its mapped file, fills the boot information page from the handoff
 * record, the manifest and the kernel command line, and enters musl's start path, whose
 * main is in runtime_main.c (docs/design-fiasco.md, "Boot information").
 */

#include <stdalign.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "erx/abi.h"
#include "erx/abi_reader.h"
#include "erx/core/bcm2711_pins.h"
#include "erx/core/boot_pair.h"
#include "erx/core/pm_wdt.h"
#include "erx/core/vc_mailbox.h"
#include "erx/device_kinds.h"
#include "erx/release.h"
#include "liberx/backend/api.h"
#include "liberx/backend/core/boot_info.h"
#include "liberx/backend/core/boot_manifest.h"
#include "liberx/backend/core/cpu_features.h"
#include "erx/dom_lib.h"
#include "liberx/backend/fiasco/bcm2711_pins.h"
#include "erx/core/boot_args.h"
#include "liberx/backend/fiasco/console.h"
#include "liberx/backend/fiasco/group.h"
#include "liberx/backend/fiasco/park.h"
#include "liberx/backend/fiasco/pm_wdt.h"
#include "liberx/backend/fiasco/rng200.h"
#include "liberx/backend/fiasco/runtime_entry.h"
#include "liberx/backend/fiasco/service.h"
#include "liberx/backend/fiasco/service_task.h"
#include "liberx/backend/fiasco/time.h"
#include "liberx/backend/fiasco/vc_mbox.h"
#include "liberx/backend/runtime_entry.h"

#define MCPU_PER_CPU		1000

int	main(int, char **, char **);

static const char	*release_read(const erx_manifest_view_t *, const erx_pack_view_t *, bool, erx_boot_manifest_t *);
static const char	*gather_args(const erx_boot_handoff_view_t *, const erx_boot_manifest_t *, size_t *);
static const char	*library_view(const erx_manifest_view_t *, const erx_pack_view_t *);
static const char	*library_up(const erx_boot_handoff_view_t *);
static const char	*console_refusal(const erx_boot_manifest_t *, const erx_boot_handoff_view_t *);
static size_t		 line_append(char *, size_t, erx_boot_words_t);
static const char	*device_give(const erx_boot_device_t *, const erx_dom_device_entry_t *, char *, size_t, size_t *);
static const char	*tree_facts(const erx_dt_t *);
static const char	*device_memory(const erx_dom_device_entry_t *, uint64_t *, const char **);
static const char	*framebuffer_facts(erx_dom_device_entry_t *, const erx_dt_t *);
static const char	*framebuffer_give(const erx_dom_device_entry_t *, char *, size_t, size_t *);
static bool		 tree_path_set(erx_boot_words_t);

/* The system domain's one domain library and the tables its view lies in (library_view). */
static erx_dom_lib_t library;
static erx_dom_boot_tables_t library_tables;

static alignas(ERX_PAGE_SIZE) uint8_t boot_page[ERX_PAGE_SIZE];
/*
 * The manifest's words, the console's, the boot pair's, the build's, each device record's, then
 * each erx.arg word, which takes a byte and its NUL at the least.
 */
static erx_boot_words_t arg_words[4 + ERX_BOOT_DEVICES_MAX + ERX_BOOT_STRINGS_MAX / 2];
/* -erx_record console PERIPHERAL BASE SIZE LINE MARK CLOCK (erx_boot_console_words). */
static char console_words[ERX_BOOT_CONSOLE_WORDS_MAX];
/* Each device record's words: the given form's, or the host link's physical one, which is shorter. */
static char device_words[ERX_BOOT_DEVICES_MAX][ERX_BOOT_GIVEN_WORDS_MAX];
/* A device's path as the device-tree reader takes it, ended by NUL, and the line the root prints for each device that asked. */
static char tree_path[ERX_PATH_MAX];
static char tree_line[ERX_BOOT_TREE_LINE_MAX];
_Static_assert(ERX_BOOT_GIVEN_WORDS_MAX >= ERX_BOOT_DEVICE_WORDS_MAX, "a device record's room holds either form");
_Static_assert(ERX_BOOT_GIVEN_WORDS_MAX >= ERX_BOOT_FRAMEBUFFER_WORDS_MAX, "a device record's room holds a framebuffer's");
/* -erx_record boot VALUE SLOT (erx_boot_pair_words); the handoff's reader accepts only a pair that has its names. */
static char boot_words[ERX_BOOT_PAIR_WORDS_MAX];
/* -erx_record build ID (erx_boot_build_words), the system domain's; the domain library writes every other domain's. */
static char build_words[ERX_BOOT_BUILD_WORDS_MAX];
_Static_assert(sizeof(((erx_boot_handoff_view_t *)0)->build_id) == sizeof(uint64_t),
    "the build identifier is one 64-bit number");

const erx_boot_info_t *
erx_boot_info(void)
{
	return ((const erx_boot_info_t *)(const void *)boot_page);
}

/*
 * The system domain's one domain library (docs/design-system.md, "The root task", step 3),
 * in two halves. library_view builds its view from the manifest and the archive, the device
 * catalogue among it, so the tree's facts join the catalogue's entries (tree_facts) before
 * any device is given, the root's own included; library_up brings the library up once the
 * system's boot page holds the values the library copies into every domain's. Its tables
 * come from the root budget, mapped for the root's life, and the library outlives the boot,
 * so both are never released.
 */
static const char *
library_view(const erx_manifest_view_t *manifest, const erx_pack_view_t *pack)
{
	const erx_dom_boot_sizes_t sizes = erx_dom_boot_sizes(manifest, pack);
	uint64_t addr, mem;
	size_t bytes;

	if (!erx_dom_boot_layout(&sizes, 0, &library_tables, &bytes) || bytes > SIZE_MAX - ERX_PAGE_SIZE)
		return ("the domain library: its tables do not fit the address space");
	bytes = (bytes + ERX_PAGE_SIZE - 1) / ERX_PAGE_SIZE * ERX_PAGE_SIZE;
	if (erx_mem_create(ERX_CAP_NULL, bytes, 0, &mem) != ERX_OK ||
	    erx_vm_reserve(ERX_CAP_SELF, 0, bytes, 0, &addr) != ERX_OK ||
	    erx_vm_map(ERX_CAP_SELF, addr, bytes, mem, 0, ERX_PROT_RW) != ERX_OK ||
	    !erx_dom_boot_layout(&sizes, (uintptr_t)addr, &library_tables, &bytes))
		return ("the domain library: the backend refused its tables");
	return (erx_dom_boot_view(&library, manifest, pack, &library_tables));
}

static const char *
library_up(const erx_boot_handoff_view_t *handoff)
{
	/* A block holder's boot page carries the pair, and every domain's page the build, as the root's own does. */
	library.boot = handoff->boot;
	library.build_id = erx_boot_handoff_build_id(handoff);
	return (erx_dom_boot_up(&library, erx_boot_info(), ERX_FIASCO_TASK_ROOT));
}

const char *
erx_fiasco_program_start(const erx_boot_handoff_view_t *handoff, const erx_manifest_view_t *view,
    const erx_pack_view_t *pack, const erx_dt_t *tree, const erx_boot_args_t *boot_args)
{
	erx_boot_inputs_t inputs = { 0 };
	erx_cpu_features_t features;
	erx_boot_manifest_t manifest;
	erx_boot_info_status_t status;
	const char *reason;
	uint64_t group;
	uint64_t cpuset;
	size_t nargs = 0;

	reason = release_read(view, pack, boot_args->hostlink, &manifest);
	if (reason != NULL)
		return (reason);
	if (!erx_boot_console_matches(&manifest, handoff->stdout_path, handoff->stdout_path_len))
		return (console_refusal(&manifest, handoff));
	reason = library_view(view, pack);
	if (reason != NULL)
		return (reason);
	reason = tree_facts(tree);
	if (reason != NULL)
		return (reason);
	reason = gather_args(handoff, &manifest, &nargs);
	if (reason != NULL)
		return (reason);
	cpuset = view->header.system_share.cpuset & erx_fiasco_cpus_online();
	if (cpuset == 0)
		return ("manifest: the system's share names no CPU this machine has");
	if (erx_group_create(0, 0, &group) != ERX_OK)
		return ("the system's group: the backend refused it");
	if (boot_args->group_report) {
		reason = erx_fiasco_park_report_start();
		if (reason != NULL)
			return (reason);
	}
	inputs.domain_id = ERX_SYSTEM_DOMAIN_ID;
	inputs.flags = ERX_BOOT_ROOT | (boot_args->det ? ERX_BOOT_DET : 0);
	inputs.pack_flags = handoff->flags;
	inputs.capacity_mcpu = MCPU_PER_CPU * (uint32_t)__builtin_popcountll(cpuset);
	inputs.space = (erx_cap_t){ .raw = ERX_CAP_SELF };
	inputs.group = (erx_cap_t){ .raw = group };
	inputs.time_page = (erx_cap_t){ .raw = erx_fiasco_time_object() };
	inputs.release_addr = (uint64_t)(uintptr_t)erx_release_addr();
	inputs.cpuset = cpuset;
	features = erx_cpu_features(handoff->cpu_id);
	inputs.hwcap = features.hwcap;
	inputs.hwcap2 = features.hwcap2;
	inputs.node = manifest.node;
	inputs.node_len = manifest.node_len;
	inputs.args = arg_words;
	inputs.nargs = nargs;
	inputs.limits = manifest.limits;
	status = erx_boot_info_build(&inputs, boot_page, sizeof(boot_page));
	if (status != ERX_BOOT_INFO_OK)
		return (erx_boot_info_reason(status));
	reason = library_up(handoff);
	if (reason != NULL)
		return (reason);
	erx_fiasco_libc_root_start(main, (erx_fiasco_cpu_features_t){ .hwcap = erx_boot_info()->hwcap,
	    .hwcap2 = erx_boot_info()->hwcap2 });
}

/*
 * The device service's refusal of a console that is not the UART
 * /chosen/stdout-path names (docs/design-system.md, "Devices"), naming both
 * paths. Each is printed only as a node path (erx_boot_node_path_valid), which
 * is ASCII without controls, and cut at ERX_BOOT_STDOUT_PATH_MAX bytes; the
 * handoff's path is always one, and a manifest path that is not one is named
 * by a fixed word.
 */
static const char *
console_refusal(const erx_boot_manifest_t *manifest, const erx_boot_handoff_view_t *handoff)
{
	static const char console_is[] = "manifest: the console ";
	static const char stdout_is[] = " is not the node /chosen/stdout-path names, ";
	static const char no_node[] = "(none)";
	static const char not_node[] = "(not a node path)";
	static char line[sizeof(console_is) + sizeof(stdout_is) + 2 * ERX_BOOT_STDOUT_PATH_MAX];
	const erx_boot_words_t console = erx_boot_node_path_valid((const uint8_t *)manifest->console_path.bytes,
	    manifest->console_path.length) ? manifest->console_path : (erx_boot_words_t){ not_node, sizeof(not_node) - 1 };
	const erx_boot_words_t node = handoff->stdout_path_len == 0 ? (erx_boot_words_t){ no_node, sizeof(no_node) - 1 } :
	    (erx_boot_words_t){ handoff->stdout_path, handoff->stdout_path_len };
	size_t used = 0;

	used = line_append(line, used, (erx_boot_words_t){ console_is, sizeof(console_is) - 1 });
	used = line_append(line, used, console);
	used = line_append(line, used, (erx_boot_words_t){ stdout_is, sizeof(stdout_is) - 1 });
	used = line_append(line, used, node);
	line[used] = '\0';
	return (line);
}

/* Appends at most ERX_BOOT_STDOUT_PATH_MAX bytes of words at line + used; returns the new length. */
static size_t
line_append(char *line, size_t used, erx_boot_words_t words)
{
	const size_t length = words.length < ERX_BOOT_STDOUT_PATH_MAX ? words.length : ERX_BOOT_STDOUT_PATH_MAX;

	for (size_t at = 0; at < length; at++)
		line[used + at] = words.bytes[at];
	return (used + length);
}

/*
 * Binds the boot archive as the release, then reads its manifest into *manifest, from the
 * views the root's one check of each handed on (erx_fiasco_root_open,
 * erx_fiasco_root_read_manifest): neither is opened or hashed again. The archive is the one
 * sigma0 mapped one to one for the root's life. The host link's record is there only under
 * erx.hostlink=1 (hostlink). Returns NULL, or the reason the release or its manifest was
 * refused.
 */
static const char *
release_read(const erx_manifest_view_t *view, const erx_pack_view_t *pack, bool hostlink,
    erx_boot_manifest_t *manifest)
{
	const char *reason;

	if (erx_release_bind(pack, &reason) != 0 || !erx_boot_manifest_read(view, hostlink, manifest, &reason))
		return (reason);
	return (NULL);
}

/*
 * The manifest's system_args, what its driver opens of the console's device entry, the boot
 * value and slot of the handoff, the boot image's build identifier, which the host link's hello
 * reports (docs/design-live.md, "The host link"), each device record (docs/design-fiasco.md, "Device records"),
 * then each erx.arg word of the kernel command line, in its order. A plain word joins the flag
 * before it, which the UART drivers expect. A manifest with no console entry, or one whose
 * UART is of no kind the root knows, has no such words, and the console's start then says why
 * it has no driver.
 */
static const char *
gather_args(const erx_boot_handoff_view_t *handoff, const erx_boot_manifest_t *manifest, size_t *nargs)
{
	size_t cursor = 0;
	const char *word;
	size_t word_len;
	size_t boot_length;
	size_t build_length;
	const char *reason;

	arg_words[(*nargs)++] = manifest->system_args;
	if (manifest->console.size != 0) {
		const size_t console_length = erx_boot_console_words(&manifest->console, console_words,
		    sizeof(console_words));

		if (console_length == 0)
			return ("the console: its words outgrow their room");
		arg_words[(*nargs)++] = (erx_boot_words_t){ console_words, console_length };
	}
	boot_length = erx_boot_pair_words(handoff->boot.value, handoff->boot.slot, boot_words, sizeof(boot_words));
	if (boot_length == 0)
		return ("the handoff: a boot value or slot that has no name");
	arg_words[(*nargs)++] = (erx_boot_words_t){ boot_words, boot_length };
	build_length = erx_boot_build_words(erx_boot_handoff_build_id(handoff), build_words, sizeof(build_words));
	if (build_length == 0)
		return ("the handoff: the build identifier's words outgrow their room");
	arg_words[(*nargs)++] = (erx_boot_words_t){ build_words, build_length };
	for (size_t at = 0; at < manifest->device_count; at++) {
		const erx_boot_device_t *const device = &manifest->devices[at];
		size_t length = 0;

		/* The view has one catalogue entry per manifest device row, the device's among them. */
		if ((device->given || device->framebuffer) && device->index >= library.view.ndevices)
			return ("a device record: its row has no catalogue entry");
		if (device->framebuffer) {
			const erx_dom_device_entry_t *const entry = &library.view.devices[device->index];

			/* A framebuffer the tree did not place has no object and no record (framebuffer_facts). */
			if (entry->nranges == 0)
				continue;
			if ((reason = framebuffer_give(entry, device_words[at], sizeof(device_words[at]), &length)) != NULL)
				return (reason);
		} else if (device->given) {
			if ((reason = device_give(device, &library.view.devices[device->index], device_words[at],
			    sizeof(device_words[at]), &length)) != NULL)
				return (reason);
		} else {
			length = erx_boot_device_words(device, device_words[at], sizeof(device_words[at]));
		}
		if (length == 0)
			return ("a device record: its words outgrow their room");
		arg_words[(*nargs)++] = (erx_boot_words_t){ device_words[at], length };
	}
	while (erx_boot_args_next_arg(handoff->bootargs, handoff->bootargs_len, &cursor, &word, &word_len)) {
		if (*nargs == sizeof(arg_words) / sizeof(arg_words[0]))
			return ("the kernel command line: more erx.arg words than the page holds");
		arg_words[(*nargs)++] = (erx_boot_words_t){ word, word_len };
	}
	return (NULL);
}

/* Whether /chosen carried no seed of any kind. */
static bool
seeds_none(const erx_dt_seeds_t *seeds)
{
	for (size_t seed = 0; seed < ERX_DT_SEEDS; seed++)
		if (seeds->length[seed] != 0)
			return (false);
	return (true);
}

/*
 * Puts a manifest row's device-tree path into tree_path, NUL-terminated, as the reader takes
 * it; false for a path that is not a node path or does not fit.
 */
static bool
tree_path_set(erx_boot_words_t path)
{
	if (path.length == 0 || path.length >= sizeof(tree_path) ||
	    !erx_boot_node_path_valid((const uint8_t *)path.bytes, path.length))
		return (false);
	for (size_t at = 0; at < path.length; at++)
		tree_path[at] = path.bytes[at];
	tree_path[path.length] = '\0';
	return (true);
}

/*
 * The board's random generator, read when /chosen carries no seed: the RNG200 of a unit the
 * manifest gives the system domain (erx_boot_held_row), at the window its row states, which
 * the tree must confirm before the root maps it (erx_fiasco_rng200_read). A manifest that
 * gives the system domain no RNG200 leaves the board out. Returns NULL, or why the root
 * cannot boot: the row's path is not a node path.
 */
static const char *
board_seed(const erx_dt_t *tree, const erx_manifest_view_t *manifest, erx_fiasco_seeds_t *seeds)
{
	erx_boot_row_t row;

	seeds->board = ERX_BOARD_NONE;
	if (!seeds_none(&seeds->chosen) || !erx_boot_held_row(manifest, ERX_RNG200_COMPATIBLE, &row))
		return (NULL);
	if (!tree_path_set(row.path))
		return ("the RNG200's record: its device-tree path is not a node path");
	seeds->board = erx_fiasco_rng200_read(tree, tree_path, row.window, &seeds->board_read);
	return (NULL);
}

/*
 * The row of the unit of compatible that manifest gives the system domain
 * (erx_boot_held_row), with its path put in tree_path, and whether tree places the device
 * there (erx_dt_registers). *found is ABSENT when the manifest gives none, UNCONFIRMED
 * when the tree does not confirm the row, and READY when it does: the caller then opens
 * the device at row->window and sets UNCONFIRMED when it cannot, so READY is final only
 * once the device is open. *row is written only with READY or UNCONFIRMED. Returns NULL,
 * or bad_path, why the root cannot boot, when the row's path is not a node path; *found
 * is then ABSENT.
 */
static const char *
board_row(const erx_dt_t *tree, const erx_manifest_view_t *manifest, const char *compatible, const char *bad_path,
    erx_boot_row_t *row, erx_fiasco_found_t *found)
{
	erx_boot_row_t held;

	*found = ERX_FIASCO_FOUND_ABSENT;
	if (!erx_boot_held_row(manifest, compatible, &held))
		return (NULL);
	if (!tree_path_set(held.path))
		return (bad_path);
	*row = held;
	*found = erx_dt_registers(tree, tree_path, compatible, held.window) == ERX_DT_REGS_OK ? ERX_FIASCO_FOUND_READY :
	    ERX_FIASCO_FOUND_UNCONFIRMED;
	return (NULL);
}

/* Opens the board's hardware watchdog of the manifest's row (erx_fiasco_program_board). */
static const char *
board_watchdog(const erx_dt_t *tree, const erx_manifest_view_t *manifest, erx_fiasco_pm_wdt_t *wdt,
    erx_fiasco_found_t *found)
{
	erx_boot_row_t row;
	const char *reason;

	*wdt = (erx_fiasco_pm_wdt_t){ .armed = false };
	reason = board_row(tree, manifest, ERX_PM_WDT_COMPATIBLE,
	    "the hardware watchdog's record: its device-tree path is not a node path", &row, found);
	if (*found == ERX_FIASCO_FOUND_READY && !erx_fiasco_pm_wdt_open(row.window, wdt))
		*found = ERX_FIASCO_FOUND_UNCONFIRMED;
	return (reason);
}

/* Maps the firmware's mailbox of the manifest's row (erx_fiasco_program_board), as the watchdog is opened. */
static const char *
board_mailbox(const erx_dt_t *tree, const erx_manifest_view_t *manifest, erx_fiasco_found_t *found)
{
	erx_boot_row_t row;
	const char *reason;

	reason = board_row(tree, manifest, ERX_VC_MAILBOX_COMPATIBLE,
	    "the firmware mailbox's record: its device-tree path is not a node path", &row, found);
	if (*found == ERX_FIASCO_FOUND_READY && !erx_fiasco_vc_mbox_open(row.window))
		*found = ERX_FIASCO_FOUND_UNCONFIRMED;
	return (reason);
}

/*
 * Sets the board's on-board pins (erx_fiasco_program_board), at the pin controller's row as the
 * mailbox is mapped: the rows of that controller the root writes (erx_boot_pin_rows), copied
 * out of the manifest first, so the plan is taken whole. A manifest that gives the system
 * domain no pin controller has no such rows: its holder applies them. *taken is how many
 * the root took.
 */
static const char *
board_pins(const erx_dt_t *tree, const erx_manifest_view_t *manifest, erx_fiasco_board_pins_t *found, uint32_t *taken)
{
	erx_mf_pin_t rows[ERX_BCM2711_PINS_ROWS_MAX];
	erx_boot_row_t row;
	erx_fiasco_found_t controller;
	size_t count;
	const char *reason;

	*found = ERX_FIASCO_BOARD_PINS_NONE;
	*taken = 0;
	reason = board_row(tree, manifest, ERX_BCM2711_PINS_COMPATIBLE,
	    "the pin controller's record: its device-tree path is not a node path", &row, &controller);
	if (controller == ERX_FIASCO_FOUND_ABSENT)
		return (reason);
	if (!erx_boot_pin_rows(manifest, row.device, ERX_BCM2711_PINS_FIRST, rows, ERX_BCM2711_PINS_ROWS_MAX, &count)) {
		*found = ERX_FIASCO_BOARD_PINS_REFUSED;
		return (NULL);
	}
	*taken = (uint32_t)count;
	if (count == 0)
		return (NULL);
	*found = controller == ERX_FIASCO_FOUND_READY ? erx_fiasco_bcm2711_pins_set(row.window, rows, count) :
	    ERX_FIASCO_BOARD_PINS_UNCONFIRMED;
	return (NULL);
}

/* Finds and readies the board devices the root drives itself (runtime_entry.h), in order. */
const char *
erx_fiasco_program_board(const erx_dt_t *tree, const erx_manifest_view_t *manifest, erx_fiasco_board_t *board)
{
	const char *reason;

	if ((reason = board_watchdog(tree, manifest, &board->watchdog, &board->watchdog_found)) != NULL)
		return (reason);
	if ((reason = board_mailbox(tree, manifest, &board->mailbox_found)) != NULL)
		return (reason);
	return (board_pins(tree, manifest, &board->pins, &board->pins_rows));
}

/* Accepts the tree and reads its seeds (runtime_entry.h); a refusal names the reader's fixed reason. */
const char *
erx_fiasco_program_tree(erx_dt_t *tree, const erx_manifest_view_t *manifest, erx_fiasco_seeds_t *seeds)
{
	static const char refused[] = "the device tree: ";
	static char line[sizeof(refused) + ERX_BOOT_STDOUT_PATH_MAX];
	const void *bytes;
	const char *reason;
	size_t size, length = 0, used;

	if (erx_boot_tree(&bytes, &size) != ERX_OK)
		return ("the device tree: the handoff carries none");
	if ((reason = erx_dt_accept(bytes, size, tree)) == NULL) {
		erx_dt_seeds(tree, &seeds->chosen);
		return (board_seed(tree, manifest, seeds));
	}
	while (reason[length] != '\0')
		length++;
	used = line_append(line, 0, (erx_boot_words_t){ refused, sizeof(refused) - 1 });
	used = line_append(line, used, (erx_boot_words_t){ reason, length });
	line[used] = '\0';
	return (line);
}

/*
 * Joins the accepted tree's facts to the catalogue's entries once, before any device is
 * given (docs/design-device-tree.md, "Facts into records"). A row of a kind a runtime
 * drives (its role_word is set) that asks (erx_boot_row_asks) has its facts read from
 * tree at its node path, a PCIe function's at its bridge's, and every entry's DMA memory becomes what its facts admit
 * (erx_boot_dma_memory), so a row that asked nothing gets none. The root prints the line of each asking row a holder holds; the line of a row
 * the system domain holds waits for the root's own give, which makes its memory first
 * (device_give). A framebuffer row always asks, and its facts and line are
 * framebuffer_facts'. Each PCIe host bridge's catalogue takes its buses and windows from
 * the tree at its row's path (erx_dt_bridge, erx_dom_view_bridge), so a report places
 * BARs only inside them; a bridge the reader refuses keeps none, its functions are given
 * nothing, and the root prints a line naming it. Returns NULL, or why the root cannot boot: a row that asks, or a bridge
 * row, names a path that is not a node path.
 */
static const char *
tree_facts(const erx_dt_t *tree)
{
	const char *reason;
	size_t length;

	for (uint32_t index = 0; index < library.view.ndevices; index++) {
		erx_dom_device_entry_t *const entry = &library_tables.devices[index];
		const bool network = entry->role == ERX_MF_DEVICE_ROLE_NETWORK;
		const uint64_t row_memory = entry->memory;
		const bool pci = entry->selector == ERX_MF_SELECTOR_PCI;
		/* A PCIe function's facts are its bridge node's, read as its own and
		 * cut at its row's DMA limit (docs/design-pcie.md, "DMA"). */
		const erx_dom_device_entry_t *const node = pci ? &library_tables.devices[entry->bridge] : entry;
		const erx_boot_words_t path = { node->path, node->path_len };

		if (entry->role == ERX_MF_DEVICE_ROLE_FRAMEBUFFER) {
			if ((reason = framebuffer_facts(entry, tree)) != NULL)
				return (reason);
			continue;
		}
		entry->asked = entry->role_word != NULL && erx_boot_row_asks(row_memory, network);
		if (entry->asked) {
			if (!tree_path_set(path))
				return ("a device record: its device-tree path is not a node path");
			erx_dt_device(tree, tree_path, pci ? ERX_DT_ROW_PCIE : ERX_DT_ROW_NODE, entry->dma_limit,
			    &entry->facts);
		}
		entry->memory = erx_boot_dma_memory(entry->asked ? &entry->facts : NULL, row_memory);
		if (entry->asked && entry->row != ERX_MF_NONE && (length = erx_boot_tree_line(path, row_memory, network,
		    &entry->facts, NULL, tree_line, sizeof(tree_line))) != 0)
			erx_fiasco_console_write(tree_line, length);
	}
	for (uint32_t at = 0; at < library.view.npci_bridges; at++) {
		erx_dom_pci_bridge_t *const bridge = &library_tables.pci_bridges[at];
		const erx_dom_device_entry_t *const node = &library_tables.devices[bridge->facts.index];
		erx_pcie_bridge_t facts = { 0 };
		erx_dt_bridge_status_t status;

		if (!tree_path_set((erx_boot_words_t){ node->path, node->path_len }))
			return ("a PCIe bridge: its device-tree path is not a node path");
		status = erx_dt_bridge(tree, tree_path, &facts);
		erx_dom_view_bridge(bridge, &facts, status);
		if (status != ERX_DT_BRIDGE_OK) {
			static const char before[] = "erx: PCIe bridge ";
			static const char after[] = ": the device tree's bus-range, ranges or dma-ranges are refused; it gives no function\n";

			erx_fiasco_console_write(before, sizeof(before) - 1);
			erx_fiasco_console_write(node->path, node->path_len);
			erx_fiasco_console_write(after, sizeof(after) - 1);
		}
	}
	return (NULL);
}

/*
 * The framebuffer row entry's facts (docs/design-device-tree.md, "Facts into records"): the
 * reader looks under the row's path for the one simple-framebuffer inside the row's window
 * and outside RAM, and on ERX_DT_FB_OK the entry's register range becomes the framebuffer's
 * whole pages, with its offset and size in them (erx/dom.h), so the root's own give and a
 * holder's window those pages and nothing else of the window. The root prints the row's
 * line whoever holds it, since no object it makes later changes the facts. Returns NULL, or
 * why the root cannot boot: the row's path is not a node path.
 */
static const char *
framebuffer_facts(erx_dom_device_entry_t *entry, const erx_dt_t *tree)
{
	const erx_boot_words_t path = { entry->path, entry->path_len };
	const erx_dt_window_t window = { entry->window.base, entry->window.size };
	erx_dt_framebuffer_t fb;
	size_t length;

	if (!tree_path_set(path))
		return ("a framebuffer record: its device-tree path is not a node path");
	erx_dt_framebuffer(tree, tree_path, ERX_FRAMEBUFFER_COMPATIBLE, window, &fb);
	(void)erx_dom_view_framebuffer(entry, &fb, fb.status == ERX_DT_FB_OK ? erx_dt_fb_format_name(fb.format) : NULL);
	if ((length = erx_boot_framebuffer_line(path, &entry->framebuffer, entry->format, tree_line,
	    sizeof(tree_line))) != 0)
		erx_fiasco_console_write(tree_line, length);
	return (NULL);
}

/*
 * The root's own give of a device the system domain holds (docs/design-fiasco.md, "Device
 * records"), whose catalogue entry is entry. It makes in the root's own table the objects a
 * holder's creation makes: the register window over the pages of the device's registers,
 * its line's IRQ object and, when the entry admits DMA memory, its contiguous memory for the
 * boot (device_memory). A device whose entry asked the firmware's tree has the root print
 * its facts' line. It then writes the -erx_record given record (erx_boot_device_given) from the
 * entry's facts into words, capacity bytes, with *length its whole length, 0 when it does
 * not fit.
 *
 * Nothing deletes the objects: the system domain holds the device for the boot, and a
 * fault of the system domain resets the machine. Returns NULL, or why the root cannot
 * boot: the backend refused an object, so the device would have no driver.
 */
static const char *
device_give(const erx_boot_device_t *device, const erx_dom_device_entry_t *entry, char *words, size_t capacity,
    size_t *length)
{
	const erx_dt_device_t *const facts = entry->asked ? &entry->facts : NULL;
	uint64_t window_handle, line_handle, memory_handle = ERX_CAP_NULL;
	const char *absent = NULL, *reason;
	erx_boot_window_t window;
	erx_boot_given_t given;
	size_t line_length;

	if (!erx_boot_device_window(device, &window))
		return ("a device record: its registers are empty or wrap");
	if (erx_mem_create_physical(ERX_CAP_NULL, ERX_CAP_NULL, window.base, window.size, ERX_MEM_ATTR_DEVICE,
	    &window_handle) != ERX_OK)
		return ("a device record: the backend refused its register window");
	if (erx_irq_create(ERX_CAP_NULL, ERX_CAP_NULL, ERX_IRQ_LINE, device->line, &line_handle, NULL) != ERX_OK)
		return ("a device record: the backend refused its line");
	if (entry->memory != 0 && (reason = device_memory(entry, &memory_handle, &absent)) != NULL)
		return (reason);
	if (facts != NULL && (line_length = erx_boot_tree_line(device->path, device->dma_memory, device->network, facts,
	    absent, tree_line, sizeof(tree_line))) != 0)
		erx_fiasco_console_write(tree_line, line_length);
	given = erx_boot_device_given(device, &window, facts, window_handle, line_handle, memory_handle);
	*length = erx_boot_given_words(&given, words, capacity);
	return (NULL);
}

/*
 * The root's own give of a framebuffer the system domain holds, whose catalogue entry is entry
 * and which framebuffer_facts placed, so ranges[0] is its pages and offset its offset in them
 * (erx_dom_view_framebuffer, docs/design-device-tree.md,
 * "Facts into records"): a physical memory object over those pages and the -erx_record framebuffer
 * record of its facts in words, capacity bytes, with *length its whole length, 0 when it does
 * not fit. Nothing deletes the object, as for device_give. Returns NULL, or why the root
 * cannot boot: the backend refused the object.
 */
static const char *
framebuffer_give(const erx_dom_device_entry_t *entry, char *words, size_t capacity, size_t *length)
{
	uint64_t window;

	if (erx_mem_create_physical(ERX_CAP_NULL, ERX_CAP_NULL, entry->ranges[0].base, entry->ranges[0].size,
	    ERX_MEM_ATTR_DEVICE, &window) != ERX_OK)
		return ("a framebuffer record: the backend refused the framebuffer's pages");
	*length = erx_boot_framebuffer_words(&entry->framebuffer, entry->format, window, entry->offset, words, capacity);
	return (NULL);
}

/*
 * The contiguous memory of a device whose catalogue entry admits some (tree_facts, so the
 * entry asked and its facts have a range the memory may lie in). The backend places the
 * run inside that range, and a pool the range does not cover (ERX_ERANGE) gives none, with
 * the reason "outside". erx_boot_dma_absent then checks the device address the object
 * gives, so a device never gets memory outside its range whatever the backend did.
 * *memory is the object, or ERX_CAP_NULL for none, and *absent the reason for none, NULL
 * when the device has its memory. An object made and then refused stays, unused, in the
 * root's table (TODO.md). Returns NULL, or why the root cannot boot: the backend refused
 * the memory otherwise, or its device address.
 */
static const char *
device_memory(const erx_dom_device_entry_t *entry, uint64_t *memory, const char **absent)
{
	const erx_mem_dma_range_t range = erx_boot_dma_range(&entry->facts);
	uint64_t made, address;
	int status;

	status = erx_mem_create_contiguous_in(ERX_CAP_NULL, entry->memory, &range, &made);
	if (status == ERX_ERANGE) {
		*absent = "outside";
		return (NULL);
	}
	if (status != ERX_OK)
		return ("a device record: the backend refused its DMA memory");
	if (erx_mem_dma_addr(made, 0, &address) != ERX_OK)
		return ("a device record: the backend refused its DMA memory's device address");
	if ((*absent = erx_boot_dma_absent(&entry->facts, address, entry->memory)) == NULL)
		*memory = made;
	return (NULL);
}
