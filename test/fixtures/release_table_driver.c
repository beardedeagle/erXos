/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * Builds a release table with erx_release_fs_build from a counted source:
 *
 *   release_table_driver <entries> <path length> <refused index> <failed grow>
 *
 * The source has <entries> entries, the i-th a path of <path length> bytes,
 * `p` and i in five decimal digits padded with `x`, size 3i, offset 7i, and an
 * empty directory when i is a multiple of 5, else a file. It answers ERX_EDEAD
 * for the entry <refused index>, and the <failed grow>-th call of resize, counted
 * from 1, answers NULL; -1 turns either off. Every resize moves the block and
 * fills the old one with `#`, kept until the driver ends, so a path left
 * pointing into an array that moved reads wrong. Prints one line,
 *
 *   status <status> reads <reads> count <count> live <live> table <ok or wrong>
 *
 * where reads counts the calls of the source's entry, ERX_ERANGE's included,
 * and live the allocations resize made and dispose has not freed.
 */

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "erx/release_fs.h"

/* Room for a block's size, keeping the block aligned. */
#define DRIVER_HEADER	16

static uint64_t entries, path_length, reads;
static int64_t refused, failed_grow, grows, live;

static void driver_path(uint64_t, uint8_t *);
static int driver_entry(uint64_t, erx_release_entry_t *);
static size_t *driver_header(void *);
static void *driver_resize(void *, size_t);
static void driver_dispose(void *);
static bool driver_table_ok(const erx_release_fs_t *);

static void
driver_path(uint64_t index, uint8_t *path)
{
	char prefix[8];

	memset(path, 'x', path_length);
	(void)snprintf(prefix, sizeof(prefix), "p%05" PRIu64, index);
	memcpy(path, prefix, path_length < 6 ? path_length : 6);
}

static int
driver_entry(uint64_t index, erx_release_entry_t *entry)
{
	reads++;
	if ((int64_t)index == refused)
		return (ERX_EDEAD);
	if (index >= entries)
		return (ERX_ERANGE);
	entry->size = 3 * index;
	entry->offset = 7 * index;
	entry->kind = index % 5 == 0 ? ERX_ENTRY_DIRECTORY : ERX_ENTRY_FILE;
	entry->path_length = path_length;
	driver_path(index, entry->path);
	return (0);
}

/* Each block starts DRIVER_HEADER bytes after its own size. */
static size_t *
driver_header(void *block)
{
	return ((size_t *)(void *)((uint8_t *)block - DRIVER_HEADER));
}

static void *
driver_resize(void *old, size_t size)
{
	uint8_t *moved;

	if (++grows == failed_grow)
		return (NULL);
	moved = calloc(1, DRIVER_HEADER + size);
	if (moved == NULL)
		abort();
	*(size_t *)(void *)moved = size;
	moved += DRIVER_HEADER;
	if (old == NULL)
		live++;
	else {
		const size_t kept = *driver_header(old);

		memcpy(moved, old, kept < size ? kept : size);
		memset(old, '#', kept);
	}
	return (moved);
}

/* Fills the block with `#` and keeps it, so nothing read through it after reads right. */
static void
driver_dispose(void *block)
{
	live--;
	memset(block, '#', *driver_header(block));
}

static bool
driver_table_ok(const erx_release_fs_t *fs)
{
	uint8_t path[ERX_PACK_PATH_MAX];

	if (fs->count != entries)
		return (false);
	for (uint32_t index = 0; index < fs->count; index++) {
		const erx_release_fs_file_t *file = &fs->files[index];

		driver_path(index, path);
		if (file->length != path_length || memcmp(file->path, path, path_length) != 0 ||
		    file->size != 3 * (uint64_t)index || file->offset != 7 * (uint64_t)index ||
		    file->directory != (index % 5 == 0))
			return (false);
	}
	return (true);
}

int
main(int argc, char **argv)
{
	static const erx_release_fs_source_t source = { .entry = driver_entry,
	    .resize = driver_resize, .dispose = driver_dispose };
	erx_release_fs_t fs = { 0 };
	int status;

	if (argc != 5)
		return (2);
	entries = strtoull(argv[1], NULL, 10);
	path_length = strtoull(argv[2], NULL, 10);
	refused = strtoll(argv[3], NULL, 10);
	failed_grow = strtoll(argv[4], NULL, 10);
	if (path_length > ERX_PACK_PATH_MAX)
		return (2);
	status = erx_release_fs_build(&fs, &source);
	printf("status %d reads %" PRIu64 " count %" PRIu32 " live %" PRId64 " table %s\n",
	    status, reads, fs.count, live, status != 0 || driver_table_ok(&fs) ? "ok" : "wrong");
	return (0);
}
