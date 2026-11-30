/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef ERX_GRANT_H
#define ERX_GRANT_H

/*
 * A grant as this machine can honour it, and the one rounding of a quota into thousandths
 * of a CPU (docs/design-runtime.md, "CPUs and threads"). Plain C17, so the kernel's
 * scheduler core, the domain library and the backends all include it.
 */

#include <stdint.h>

#include "erx/abi.h"

/*
 * A domain's effective grant: its grant with the cpuset narrowed to the machine's CPUs,
 * never empty, and the quota lowered to what that set can spend in a period, never zero.
 * The three places a grant leaves the domain library take only this type: the group's
 * configuration, the Fiasco domain row (erx_space_domain_t) and the boot page's builder
 * (erx_boot_inputs_t). It holds the grant as opaque bytes that only this header names
 * (chokepoint grant-effective-opaque): erx_grant_effective fills them and
 * erx_grant_effective_read gives the grant back. So a declared grant assigned, passed by
 * pointer, wrapped in braces or given as a designated member where an effective grant is
 * wanted does not build; a cast or copy of a whole struct into one is left to review.
 */
typedef struct erx_grant_effective {
	_Alignas(erx_share_t) unsigned char grant_opaque[sizeof(erx_share_t)];
} erx_grant_effective_t;

/*
 * Thousandths of a CPU a quota per period pays for, rounded up: the one rule by which the
 * domain library rates a grant and erXos's kernel clamps a group's capacity, so a pool
 * sized from a rate is never larger than the capacity the kernel can publish. Divided
 * first, so it needs no bound on the quota: the quotient times a thousand fits for any
 * quota because the period is at least ERX_PERIOD_MIN, and the remainder times a thousand
 * because the period is at most ERX_PERIOD_MAX. Every caller holds a capped grant's period
 * to ERX_PERIOD_MIN..ERX_PERIOD_MAX.
 */
static inline uint64_t
erx_rate_mcpu(uint64_t quota_ns, uint64_t period_ns)
{
	const uint64_t mcpu_per_cpu = 1000;

	return (quota_ns / period_ns * mcpu_per_cpu +
	    (quota_ns % period_ns * mcpu_per_cpu + period_ns - 1) / period_ns);
}

/*
 * The most a capped grant on cpuset can spend in a period of period_ns: the period on each
 * of its CPUs. A period within ERX_PERIOD_MAX times at most 64 CPUs fits.
 */
static inline uint64_t
erx_grant_most_ns(uint64_t period_ns, uint64_t cpuset)
{
	return (period_ns * (uint64_t)__builtin_popcountll(cpuset));
}

/*
 * A grant as a machine whose CPUs are `cpus` can honour it: its cpuset narrowed to `cpus`,
 * its quota lowered to what that set can spend in a period, every other field as declared.
 * NULL, with *effective written, or the reason it has none, with *effective untouched: a
 * cpuset that meets no CPU of `cpus`, or a quota of 0, under which a domain's runtime could
 * never start. Every plan takes its grants through it, and the root's and the hosted entry
 * take the system share through it on the CPUs their backend reports; admission compares
 * grants as declared and never reads the result. `grant` is one the manifest's reader or
 * admission accepted, so a capped grant's period is within ERX_PERIOD_MIN..ERX_PERIOD_MAX.
 * Pure; the builtins keep it free of the C library, since the kernel includes this header.
 */
static inline const char *
erx_grant_effective(const erx_share_t *grant, uint64_t cpus, erx_grant_effective_t *effective)
{
	erx_share_t narrowed = *grant;
	uint64_t most;

	narrowed.cpuset = grant->cpuset & cpus;
	if (narrowed.cpuset == 0)
		return ("the grant's CPU set names no CPU this machine has");
	if (narrowed.quota_ns == 0)
		return ("the grant's quota is 0: its runtime could never run");
	most = erx_grant_most_ns(narrowed.period_ns, narrowed.cpuset);
	if (narrowed.quota_ns != ERX_QUOTA_NONE && narrowed.quota_ns > most)
		narrowed.quota_ns = most;
	__builtin_memcpy(effective->grant_opaque, &narrowed, sizeof(narrowed));
	return (NULL);
}

/* The effective grant erx_grant_effective wrote. */
static inline erx_share_t
erx_grant_effective_read(const erx_grant_effective_t *effective)
{
	erx_share_t grant;

	__builtin_memcpy(&grant, effective->grant_opaque, sizeof(grant));
	return (grant);
}

#endif /* ERX_GRANT_H */
