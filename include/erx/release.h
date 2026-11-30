/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef ERX_RELEASE_H
#define ERX_RELEASE_H

#include <stddef.h>
#include <stdint.h>

#include "erx/abi.h"
#include "erx/pack.h"

/*
 * The one reader of the boot archive's index above the checks of erx_pack_open
 * (design-runtime.md, Files, and design-fiasco.md, the call table). Everything
 * else learns the release from these entries, so erXos's kernel, which keeps
 * the index unmapped, changes only what is behind this call.
 */

/* A file, an executable image, or an empty directory, which has size 0. */
typedef struct erx_release_entry {
	uint64_t	size;
	uint64_t	offset;		/* from erx_release_addr() */
	uint8_t		kind;		/* ERX_ENTRY_FILE, _IMAGE, _DIRECTORY */
	size_t		path_length;
	uint8_t		path[ERX_PACK_PATH_MAX];	/* with no `system/` and no NUL */
} erx_release_entry_t;

/*
 * A root's start from its boot archive (design-fiasco.md, "The boot"): checks the
 * archive at bytes (erx_pack_open); where a boot record names the archive, that it is
 * the one named, by index_hash, the record's copy of the index's hash, and that its last
 * file reached the root whole; then its system manifest's file (erx_pack_manifest); then
 * binds it (erx_release_bind). Each check runs once, here, and no file of an archive
 * the record does not name is read. The Fiasco root passes its handoff record's hash;
 * the hosted entry, which has no record, passes NULL. *pack and *manifest are what the
 * checks accepted, for the caller's own reads, and manifest may be NULL for a root
 * that reads none; the bytes stay immutable and mapped for the domain's life. Called
 * once, before any thread reads the release. Returns 0, or ERX_EINVAL with the name of
 * the check that refused in *reason, and *pack and *manifest zero.
 */
int		erx_release_open(const uint8_t *bytes, size_t length, const uint8_t *index_hash,
		    erx_pack_scratch_t *, erx_blake3_ctx_t *, erx_pack_accepted_t *pack,
		    erx_manifest_accepted_t *manifest, const char **reason);
/*
 * Keeps the archive erx_pack_open accepted as this domain's release, once a name
 * list can name each file of it (erx_release_fs_add_name); the archive is not checked
 * again. erx_release_open is a root's one caller; the tests and the fuzz target
 * bind an archive with no other start. Returns 0, or ERX_EINVAL with the name of the
 * check that refused it in *reason.
 */
int		erx_release_bind(const erx_pack_accepted_t *, const char **);
/* The index-th entry of the release, in sorted order; past it, ERX_ERANGE. */
int		erx_release_entry(uint64_t, erx_release_entry_t *);
const uint8_t	*erx_release_addr(void);
/*
 * The one file check of the index-th file's run and hash, as erx_release_entry
 * numbers them. Returns 0, ERX_ERANGE past the run, or ERX_ECORRUPT with the name of
 * the check in *reason. Each call hashes the whole file.
 */
int		erx_release_check(uint64_t, const char **);
/* The archive header's flags. */
uint32_t	erx_release_pack_flags(void);

#endif /* ERX_RELEASE_H */
