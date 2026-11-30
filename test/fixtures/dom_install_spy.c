/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * A spy backend for the domain library's install funnel
 * (liberx/system/dom_install.c) on the host: erx_utcb_self and
 * erx_cap_pass, which counts each pass and its items and checks each item
 * against the step it came from (test/fixtures/dom_install_spy.h).
 */

#include <stdbool.h>
#include <stdint.h>

#include "erx/abi.h"
#include "erx/dom.h"
#include "liberx/backend/api.h"
#include "liberx/system/dom_install.h"
#include "dom_install_spy.h"

/* Handles the spy makes up: an object, a recipient space, a copy's value. */
#define SPY_OBJECT(obj)		(UINT64_C(0x1000) + (uint64_t)(obj))
#define SPY_SPACE(target)	(UINT64_C(0x2000) + (uint64_t)(target))
#define SPY_VALUE(obj)		(UINT64_C(0x3000) + (uint64_t)(obj))

static erx_utcb_t utcb;
static spy_count_t count;
static const erx_dom_step_t *run;	/* the run erx_dom_install is passing */
static uint32_t refuse_item;		/* the item index to refuse, over all passes */

erx_utcb_t *
erx_utcb_self(void)
{
	return (&utcb);
}

/* Checks each item against its step, then rewrites it with its value, as the backend does. */
int
erx_cap_pass(uint64_t from, uint64_t to, uint32_t n)
{
	uint64_t desc = 0, cap = 0, expect;

	count.passes++;
	if (from != ERX_CAP_SELF || n == 0 || n > ERX_MSG_CAPS || to != SPY_SPACE(run[0].target))
		count.wrong++;
	for (uint32_t at = 0; at < n && at < ERX_MSG_CAPS; at++) {
		(void)erx_utcb_mr_load(&utcb, 2 * at, &desc);
		(void)erx_utcb_mr_load(&utcb, 2 * at + 1, &cap);
		/* The step's rights and nothing else: no move, no checked type. */
		expect = 0;
		(void)erx_msg_item_desc_rights_set(&expect, run[at].rights);
		if (desc != expect || cap != SPY_OBJECT(run[at].obj) || run[at].target != run[0].target)
			count.wrong++;
		if (count.items++ == refuse_item)
			return (ERX_ENOMEM);
		(void)erx_utcb_mr_store(&utcb, 2 * at + 1, SPY_VALUE(run[at].obj));
	}
	return (ERX_OK);
}

spy_count_t
spy_installs(const erx_dom_step_t *steps, uint32_t nsteps, uint32_t refuse_at)
{
	uint64_t objects[ERX_MSG_CAPS], got[ERX_MSG_CAPS], *values[ERX_MSG_CAPS];
	uint32_t width, items;
	erx_status_t status;

	count = (spy_count_t){ 0 };
	refuse_item = refuse_at;
	for (uint32_t at = 0; at < nsteps; at += width) {
		width = erx_dom_install_run(&steps[at], nsteps - at);
		if (steps[at].kind != ERX_DOM_STEP_INSTALL)
			continue;
		run = &steps[at];
		for (uint32_t item = 0; item < width; item++) {
			objects[item] = SPY_OBJECT(steps[at + item].obj);
			got[item] = ERX_CAP_NULL;
			values[item] = &got[item];
		}
		items = count.items;
		status = erx_dom_install(&steps[at], width, objects, SPY_SPACE(steps[at].target), values);
		for (uint32_t item = 0; item < width; item++)
			if (got[item] != (status == ERX_OK ? SPY_VALUE(steps[at + item].obj) : ERX_CAP_NULL))
				count.wrong++;
		if (status == ERX_OK)
			continue;
		/* The library undoes the creation at its first refusal. */
		if (count.items <= items)
			count.wrong++;
		break;
	}
	return (count);
}
