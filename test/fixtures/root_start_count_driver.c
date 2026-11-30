/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * Counts what the root's startup spends on its archive and manifest
 * (docs/design-fiasco.md, "The boot"): it calls erx_release_open, the start every
 * backend makes, then reads the manifest it accepted for the boot page, over an
 * archive from a file, and after each step
 * prints the BLAKE3 bytes hashed over the manifest's run, those hashed over
 * anything else (the index), and how many times the manifest reader opened the
 * manifest:
 *
 *	run <bytes of the manifest's page-rounded run> index <bytes one open hashes>
 *	<step> index <bytes> manifest <bytes> opens <count>
 *
 * The test builds pack.c, release.c and boot_manifest.c with erx_blake3_update
 * and erx_manifest_open renamed to the counting stand-ins below, which forward
 * to the real ones; this file and the readers it forwards to are built as they
 * are. A refused step prints `refused <step> <reason>`.
 */

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>

#include "blake3/blake3.h"
#include "erx/abi_reader.h"
#include "erx/pack.h"
#include "erx/release.h"
#include "liberx/backend/core/boot_manifest.h"

bool	count_manifest_open(const uint8_t *, size_t, erx_manifest_view_t *, erx_abi_error_t *);
void	count_blake3_update(erx_blake3_ctx_t *, const void *, size_t);

static const uint8_t *run_start;
static size_t run_length;
static uint64_t index_bytes, manifest_bytes, opens;

bool
count_manifest_open(const uint8_t *bytes, size_t length, erx_manifest_view_t *view, erx_abi_error_t *error)
{
	opens++;
	return (erx_manifest_open(bytes, length, view, error));
}

void
count_blake3_update(erx_blake3_ctx_t *hasher, const void *input, size_t length)
{
	const uint8_t *const at = input;

	if (run_start != NULL && at >= run_start && at < run_start + run_length)
		manifest_bytes += length;
	else
		index_bytes += length;
	erx_blake3_update(hasher, input, length);
}

/* Prints the step's counts and starts the next step's from zero. */
static void
step(const char *name)
{
	printf("%s index %llu manifest %llu opens %llu\n", name, (unsigned long long)index_bytes,
	    (unsigned long long)manifest_bytes, (unsigned long long)opens);
	index_bytes = manifest_bytes = opens = 0;
}

static int
refused(const char *name, const char *reason)
{
	printf("refused %s %s\n", name, reason);
	return (0);
}

/* The manifest's page-rounded run, found by its path, which tells its hashing from the index's. */
static bool
manifest_run(const erx_pack_view_t *pack)
{
	static const uint8_t name[] = ERX_SYSTEM_MANIFEST_PATH_BYTES;
	erx_pack_entry_t entry;
	const uint8_t *path;
	size_t length;

	for (uint32_t index = 0; index < pack->header.nentries; index++) {
		bool same;

		if (!erx_pack_path_at(pack, index, &path, &length) || length != sizeof(name))
			continue;
		same = true;
		for (size_t at = 0; at < length; at++)
			same = same && path[at] == name[at];
		if (!same || !erx_pack_entry_at(pack, index, &entry))
			continue;
		run_start = pack->bytes + entry.data_off;
		run_length = (size_t)((entry.data_size + ERX_PAGE_SIZE - 1) / ERX_PAGE_SIZE * ERX_PAGE_SIZE);
		return (true);
	}
	return (false);
}

int
main(int argc, char **argv)
{
	static erx_pack_scratch_t scratch;
	static erx_blake3_ctx_t hasher;
	erx_pack_error_t pack_error = { .reason = "archive", .entry = UINT32_MAX };
	erx_pack_accepted_t probe, pack;
	erx_manifest_accepted_t accepted;
	erx_boot_manifest_t manifest;
	const char *reason = "none";
	uint8_t *bytes;
	long length;
	FILE *input;

	if (argc != 2 || (input = fopen(argv[1], "rb")) == NULL ||
	    fseek(input, 0, SEEK_END) != 0 || (length = ftell(input)) <= 0 ||
	    fseek(input, 0, SEEK_SET) != 0 || (bytes = malloc((size_t)length)) == NULL ||
	    fread(bytes, 1, (size_t)length, input) != (size_t)length)
		return (2);
	fclose(input);

	/* Where the manifest's run lies, from an open of its own that the counts then forget. */
	if (!erx_pack_open(bytes, (size_t)length, &scratch, &hasher, &probe, &pack_error))
		return (refused("probe", pack_error.reason));
	if (!manifest_run(erx_pack_accepted_view(&probe)))
		return (refused("probe", "no manifest"));
	printf("run %zu index %llu\n", run_length, (unsigned long long)index_bytes);
	index_bytes = manifest_bytes = opens = 0;
	/* The domain's start, as every backend makes it. */
	if (erx_release_open(bytes, (size_t)length, &scratch, &hasher, &pack, &accepted, &reason) != 0)
		return (refused("start", reason));
	step("start");
	if (!erx_boot_manifest_read(&accepted, false, &manifest, &reason))
		return (refused("boot", reason));
	step("boot");
	free(bytes);
	return (0);
}
