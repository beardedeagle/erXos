/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef ERX_DOM_INSTALL_SPY_H
#define ERX_DOM_INSTALL_SPY_H

#include <stdint.h>

#include "erx/dom.h"

/* What a plan's installs cost through the library's funnel: passes and their items. */
typedef struct spy_count {
	uint32_t	passes;		/* erx_cap_pass calls */
	uint32_t	items;		/* items they carried */
	uint32_t	wrong;		/* items whose rights, move bit, handle,
					 * recipient or returned value were not the step's */
} spy_count_t;

/*
 * Applies the installs among a plan's nsteps steps as the domain library
 * does (liberx/system/dom_apply.c): each run erx_dom_install_run finds,
 * through erx_dom_install, and counts what the spy's erx_cap_pass saw.
 * refuse_at refuses the pass item of that index (counting every item the
 * pass carried from 0), or UINT32_MAX for none; the walk stops at the
 * first refused run, as the library does, and a refused run writes no
 * value, which the count checks.
 */
spy_count_t	spy_installs(const erx_dom_step_t *steps, uint32_t nsteps,
		    uint32_t refuse_at);

#endif /* ERX_DOM_INSTALL_SPY_H */
