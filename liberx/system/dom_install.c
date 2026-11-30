/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/* The domain library's install funnel (liberx/system/dom_install.h). */

#include <stdbool.h>
#include <stdint.h>

#include "erx/abi.h"
#include "erx/dom.h"
#include "liberx/backend/api.h"
#include "liberx/system/dom_install.h"

erx_status_t
erx_dom_install(const erx_dom_step_t *steps, uint32_t count, const uint64_t *objects,
    uint64_t recipient, uint64_t *const *values)
{
	erx_utcb_t *const utcb = erx_utcb_self();
	uint64_t desc, passed;
	erx_status_t status;

	if (count == 0 || count > ERX_MSG_CAPS)
		return (ERX_EINVAL);
	for (uint32_t at = 0; at < count; at++) {
		if (steps[at].kind != ERX_DOM_STEP_INSTALL || steps[at].target != steps[0].target)
			return (ERX_EINVAL);
		desc = 0;
		(void)erx_msg_item_desc_rights_set(&desc, steps[at].rights);
		(void)erx_msg_item_desc_move_set(&desc, false);
		(void)erx_utcb_mr_store(utcb, 2 * at, desc);
		(void)erx_utcb_mr_store(utcb, 2 * at + 1, objects[at]);
	}
	status = erx_cap_pass(ERX_CAP_SELF, recipient, count);
	if (status != ERX_OK)
		return (status);
	for (uint32_t at = 0; at < count; at++) {
		passed = ERX_CAP_NULL;
		(void)erx_utcb_mr_load(utcb, 2 * at + 1, &passed);
		*values[at] = passed;
	}
	return (ERX_OK);
}
