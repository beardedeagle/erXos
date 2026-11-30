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
 *
 * With `named` after the archive, the start is given the archive's own index hash, as
 * the Fiasco root gives its record's, and a line after the first gives the page-rounded
 * run of the last file with bytes, which that check reads once more:
 *
 *	last <bytes>
 *
 * With `misnamed` after the archive, the start is given an index hash the archive
 * does not have, as a boot record that names another archive gives it, and must
 * refuse before it reads any of the archive's files or binds the release:
 *
 *	refused start <reason>
 *	start index <bytes> manifest <bytes> opens <count> bound <0 or 1>
 *
 * With `refusals`, each refusal leaves what it fills zero, after it was filled with
 * other bytes: erx_pack_manifest over the archive with a byte of its manifest changed,
 * and with no archive; erx_release_open given another archive's index hash. Each prints
 *
 *	<call> refused <0 or 1> zero <0 or 1>
 */

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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

/* The page-rounded run of the archive's last file with bytes. */
static uint64_t
last_run(const erx_pack_view_t *pack)
{
	erx_pack_entry_t entry;

	for (uint32_t index = pack->header.nentries; index > 0; index--)
		if (erx_pack_entry_at(pack, index - 1, &entry) && entry.data_size != 0)
			return ((entry.data_size + ERX_PAGE_SIZE - 1) / ERX_PAGE_SIZE * ERX_PAGE_SIZE);
	return (0);
}

/* Prints the step's counts and starts the next step's from zero. */
static void
step(const char *name)
{
	printf("%s index %llu manifest %llu opens %llu\n", name, (unsigned long long)index_bytes,
	    (unsigned long long)manifest_bytes, (unsigned long long)opens);
	index_bytes = manifest_bytes = opens = 0;
}

/* Whether size bytes at bytes are all zero. */
static int
zero(const void *bytes, size_t size)
{
	const unsigned char *const at = bytes;

	for (size_t index = 0; index < size; index++)
		if (at[index] != 0)
			return (0);
	return (1);
}

/* The refusals of `refusals` mode, over the archive the probe accepted. */
static int
refusals(uint8_t *bytes, size_t length, erx_pack_scratch_t *scratch, erx_blake3_ctx_t *hasher,
    const erx_pack_accepted_t *probe)
{
	erx_pack_error_t error = { .reason = "archive", .entry = UINT32_MAX };
	uint8_t other[sizeof(erx_pack_accepted_view(probe)->header.index_hash)] = { 0 };
	erx_manifest_accepted_t manifest;
	erx_pack_accepted_t pack;
	const char *reason;
	bool accepted;

	memset(&manifest, 0xa5, sizeof(manifest));
	accepted = erx_pack_manifest(NULL, hasher, &manifest, &error);
	printf("missing refused %d zero %d\n", !accepted, zero(&manifest, sizeof(manifest)));
	memset(&pack, 0xa5, sizeof(pack));
	memset(&manifest, 0xa5, sizeof(manifest));
	if (erx_release_open(bytes, length, other, scratch, hasher, &pack, &manifest, &reason) == 0)
		return (1);
	printf("misnamed refused 1 zero %d\n", zero(&pack, sizeof(pack)) && zero(&manifest, sizeof(manifest)));
	((uint8_t *)(uintptr_t)run_start)[0] ^= 1;
	memset(&manifest, 0xa5, sizeof(manifest));
	accepted = erx_pack_manifest(probe, hasher, &manifest, &error);
	printf("changed refused %d zero %d\n", !accepted, zero(&manifest, sizeof(manifest)));
	return (0);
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
	bool named, misnamed, refusing;

	named = argc == 3 && strcmp(argv[2], "named") == 0;
	misnamed = argc == 3 && strcmp(argv[2], "misnamed") == 0;
	refusing = argc == 3 && strcmp(argv[2], "refusals") == 0;
	if ((argc != 2 && !named && !misnamed && !refusing) || (input = fopen(argv[1], "rb")) == NULL ||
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
	if (named)
		printf("last %llu\n", (unsigned long long)last_run(erx_pack_accepted_view(&probe)));
	index_bytes = manifest_bytes = opens = 0;
	if (refusing)
		return (refusals(bytes, (size_t)length, &scratch, &hasher, &probe));
	if (misnamed) {
		uint8_t other[sizeof(erx_pack_accepted_view(&probe)->header.index_hash)];

		memcpy(other, erx_pack_accepted_view(&probe)->header.index_hash, sizeof(other));
		other[0] ^= 1;
		if (erx_release_open(bytes, (size_t)length, other, &scratch, &hasher, &pack, &accepted,
		    &reason) == 0)
			return (1);
		printf("refused start %s\n", reason);
		printf("start index %llu manifest %llu opens %llu bound %d\n", (unsigned long long)index_bytes,
		    (unsigned long long)manifest_bytes, (unsigned long long)opens, erx_release_addr() != NULL);
		return (0);
	}
	/* The domain's start: the hosted entry's, with no record naming the archive, or the root's. */
	if (erx_release_open(bytes, (size_t)length, named ? erx_pack_accepted_view(&probe)->header.index_hash :
	    NULL, &scratch, &hasher, &pack, &accepted, &reason) != 0)
		return (refused("start", reason));
	step("start");
	if (!erx_boot_manifest_read(&accepted, false, &manifest, &reason))
		return (refused("boot", reason));
	step("boot");
	free(bytes);
	return (0);
}
