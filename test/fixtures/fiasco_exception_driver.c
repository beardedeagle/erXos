/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * Drives erx_fiasco_exception_kind and erx_fiasco_exception_addr on the host:
 * every exception class, with the syndrome's other bits all clear and all set,
 * must give async_error for an SError and undefined for anything else, and the
 * record's address only for an instruction or data abort or a watchpoint whose
 * syndrome's FnV bit is clear (DDI 0487 M.d, D24.2.44 and D24.2.47), zero for
 * anything else. Prints the first wrong answer.
 */

#include <stdint.h>
#include <stdio.h>

#include "erx/abi.h"
#include "liberx/backend/fiasco/exception.h"

#define DRIVER_CLASS_SHIFT	26u
#define DRIVER_CLASS_SERROR	UINT64_C(0x2f)
#define DRIVER_CLASSES		UINT64_C(64)
#define DRIVER_FNV		(UINT64_C(1) << 10)
#define DRIVER_PFA		UINT64_C(0x1000)

/* Instruction and data aborts from a lower and the same level, and watchpoints. */
static int
driver_far_class(uint64_t class)
{
	return (class == 0x20 || class == 0x21 || class == 0x24 || class == 0x25 || class == 0x34 || class == 0x35);
}

static int
driver_addr_wrong(uint64_t class, uint64_t syndrome, uint64_t pfa)
{
	const uint64_t expected = driver_far_class(class) && (syndrome & DRIVER_FNV) == 0 ? pfa : 0;
	const uint64_t addr = erx_fiasco_exception_addr(syndrome, pfa);

	if (addr == expected)
		return (0);
	printf("class %#llx syndrome %#llx pfa %#llx: addr %#llx, expected %#llx\n", (unsigned long long)class,
	    (unsigned long long)syndrome, (unsigned long long)pfa, (unsigned long long)addr,
	    (unsigned long long)expected);
	return (1);
}

int
main(void)
{
	static const uint64_t others[] = { 0, ~(UINT64_C(0x3f) << DRIVER_CLASS_SHIFT) };

	for (uint64_t class = 0; class < DRIVER_CLASSES; class++) {
		const erx_fault_kind_t expected = class == DRIVER_CLASS_SERROR ? ERX_FAULT_ASYNC_ERROR : ERX_FAULT_UNDEFINED;

		for (size_t i = 0; i < sizeof(others) / sizeof(others[0]); i++) {
			const uint64_t syndrome = (class << DRIVER_CLASS_SHIFT) | others[i];
			const erx_fault_kind_t kind = erx_fiasco_exception_kind(syndrome);

			if (kind != expected) {
				printf("class %#llx syndrome %#llx: kind %u, expected %u\n", (unsigned long long)class,
				    (unsigned long long)syndrome, (unsigned)kind, (unsigned)expected);
				return (1);
			}
			if (driver_addr_wrong(class, syndrome, DRIVER_PFA) ||
			    driver_addr_wrong(class, syndrome | DRIVER_FNV, ~UINT64_C(0)) ||
			    driver_addr_wrong(class, syndrome & ~DRIVER_FNV, DRIVER_PFA))
				return (1);
		}
	}
	puts("ok");
	return (0);
}
