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
 * Only erx_grant_effective (liberx/system/dom_core.c) fills one, and the three places a
 * grant leaves the domain library take only this type: the group's configuration, the
 * Fiasco domain row (erx_space_domain_t) and the boot page's builder (erx_boot_inputs_t).
 * One member, so a grant as declared does not convert to it and a path that hands one
 * on does not build.
 */
typedef struct erx_grant_effective {
	erx_share_t	grant;
} erx_grant_effective_t;

/*
 * Thousandths of a CPU a quota per period pays for, rounded up: the one rule by which the
 * domain library rates a grant and erXos's kernel clamps a group's capacity, so a pool
 * sized from a rate is never larger than the capacity the kernel can publish. Divided
 * first, so it needs no bound on the quota: the remainder is below the period, which
 * ERX_PERIOD_MAX bounds, and the quotient times a thousand fits for any quota. The
 * period is never zero: every caller holds a capped grant's period to
 * ERX_PERIOD_MIN..ERX_PERIOD_MAX.
 */
static inline uint64_t
erx_rate_mcpu(uint64_t quota_ns, uint64_t period_ns)
{
	const uint64_t mcpu_per_cpu = 1000;

	return (quota_ns / period_ns * mcpu_per_cpu +
	    (quota_ns % period_ns * mcpu_per_cpu + period_ns - 1) / period_ns);
}

#endif /* ERX_GRANT_H */
