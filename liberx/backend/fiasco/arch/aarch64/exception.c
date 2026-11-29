/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * What an exception Fiasco reports is, from its syndrome: Fiasco passes ESR_EL1 as
 * the exception record's err word, and its SError entry from user mode
 * (fiasco/kernel/src/kern/arm/thread-arm.cpp, arm_serror_user_entry) passes the
 * SError's own. The exception class is ESR_EL1.EC, bits 31:26, whose value
 * '101111' Arm's Registers.json (SHA-256 06d6f82f60cd3e4defe687f7a9d182acdafca3cf
 * 914b432c3fbe848295794e9e, the pin hw/sysreg/ORIGIN.md records) links to the
 * syndrome it names an_SError_interrupt. ESR_EL1 is not in hw/sysreg/aarch64.json: its
 * layout depends on EC, which the refresh refuses.
 */

#include <stdint.h>

#include "erx/abi.h"
#include "liberx/backend/fiasco/exception.h"

#define EXCEPTION_CLASS_SHIFT	26u
#define EXCEPTION_CLASS_MASK	UINT64_C(0x3f)
#define EXCEPTION_CLASS_SERROR	UINT64_C(0x2f)
/* The aborts' and the watchpoint's ISS bit FnV: FAR_EL1 is not valid. */
#define EXCEPTION_FNV		(UINT64_C(1) << 10)

/* The exception classes whose FAR_EL1 is the fault's address. */
enum {
	EXCEPTION_CLASS_IABT_LOWER = 0x20, EXCEPTION_CLASS_IABT_SAME = 0x21,
	EXCEPTION_CLASS_DABT_LOWER = 0x24, EXCEPTION_CLASS_DABT_SAME = 0x25,
	EXCEPTION_CLASS_WATCH_LOWER = 0x34, EXCEPTION_CLASS_WATCH_SAME = 0x35,
};

static uint64_t
exception_class(uint64_t syndrome)
{
	return ((syndrome >> EXCEPTION_CLASS_SHIFT) & EXCEPTION_CLASS_MASK);
}

erx_fault_kind_t
erx_fiasco_exception_kind(uint64_t syndrome)
{
	const uint64_t class = exception_class(syndrome);

	return (class == EXCEPTION_CLASS_SERROR ? ERX_FAULT_ASYNC_ERROR : ERX_FAULT_UNDEFINED);
}

/*
 * The record's pfa is the fault's address only for instruction and data aborts from
 * either level and watchpoints whose FnV is clear; anything else gives zero, the rule
 * of docs/design-arch-aarch64.md, "Exception and interrupt entry", applied to whatever
 * Fiasco's user entry saved (thread-arm.cpp's arm_esr_entry zeroes it for classes other
 * than the aborts from a lower level). With FnV set FAR_EL1 is UNKNOWN (DDI 0487 M.d,
 * D24.2.47; D24.2.44), which Fiasco's get_fault_pfa reports as all ones. The kernel's machine stop applies the same rule to a kernel trap
 * (stop_fault_addr, fiasco/kernel/src/erx/erx_machine_stop.cpp), which sees no erXos
 * header outside the cores' seam.
 */
uint64_t
erx_fiasco_exception_addr(uint64_t syndrome, uint64_t pfa)
{
	const uint64_t class = exception_class(syndrome);
	const int far_is_fault = class == EXCEPTION_CLASS_IABT_LOWER || class == EXCEPTION_CLASS_IABT_SAME ||
	    class == EXCEPTION_CLASS_DABT_LOWER || class == EXCEPTION_CLASS_DABT_SAME ||
	    class == EXCEPTION_CLASS_WATCH_LOWER || class == EXCEPTION_CLASS_WATCH_SAME;

	return (far_is_fault && (syndrome & EXCEPTION_FNV) == 0 ? pfa : 0);
}
