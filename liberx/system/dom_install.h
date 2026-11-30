/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef ERX_DOM_INSTALL_H
#define ERX_DOM_INSTALL_H

#include <stdint.h>

#include "erx/abi.h"
#include "erx/cdefs.h"
#include "erx/dom.h"

/*
 * The domain library's one install (docs/design-system.md, A7, "The grant
 * table"): count install steps, a run erx_dom_install_run found, all into
 * recipient, in one erx_cap_pass. Item i is a copy of objects[i], a handle
 * in the system domain's own table, with its rights shrunk to step i's,
 * passed into recipient, the space the plan names for the steps' rows of
 * erx_dom_grants, for a creation, a give and a connection alike, or the
 * domain's own space for a session's code object (erx_dom_lib_code_object),
 * whose step is a constant of dom_apply.c. The plan's check
 * (erx_dom_plan_check, erx_dom_unit_check or erx_dom_link_check) found
 * those rows and that recipient before anything was applied. *values[i] is
 * copy i's value in the recipient's table, written only on ERX_OK.
 *
 * A refusal may leave the items before the refused one passed (the Fiasco
 * backend passes in order and stops at the first it refuses; erXos's
 * kernel checks every item first and passes none), the state a refusal of
 * the run's later step left when each install passed alone. The caller's
 * undo clears them as it did then: each passed copy names an object the
 * undo destroys, which frees every entry naming it, or sits in the table
 * of a space the undo destroys. A give's kept memory, which no undo
 * destroys, is among its plan's last installs (erx_dom_plan_unit_give),
 * into the holder's space, which the creation made and its undo destroys.
 *
 * The library never moves a capability and never passes out of another
 * domain's table, so this file holds its only erx_cap_pass, which
 * tools/lib/erx/chokepoint_rules/cap.rb keeps so (dom-install-funnel).
 */
erx_status_t	erx_dom_install(const erx_dom_step_t *steps, uint32_t count,
		    const uint64_t *objects, uint64_t recipient,
		    uint64_t *const *values) ERX_WARN_UNUSED_RESULT;

#endif /* ERX_DOM_INSTALL_H */
