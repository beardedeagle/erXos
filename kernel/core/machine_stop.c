/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * The stop's decisions (docs/design-debugger.md, "The stop"); the header says what
 * the glue owes them.
 */

#include <stdbool.h>
#include <stdint.h>

#include "erx/core/machine_stop.h"

_Static_assert(ERX_CPU_LIMIT <= 64, "the admitted set and the census sets are one u64");

#define	CENSUS_NS	((uint64_t)ERX_STOP_CENSUS_MS * 1000000u)

/*
 * The admission's order: its bit is visible before it looks at the stop word, so a CPU
 * that misses the stop is one the leader's load of the set finds.
 */
static const erx_stop_step_t admission_order[] = {
	ERX_STOP_STEP_SET_BIT,
	ERX_STOP_STEP_FENCE,
	ERX_STOP_STEP_LOAD_WORD,
};

#define	ADMISSION_STEPS	(sizeof(admission_order) / sizeof(admission_order[0]))

static uint64_t
cpu_bit(uint32_t cpu)
{
	return (cpu < ERX_CPU_LIMIT ? UINT64_C(1) << cpu : 0);
}

uint32_t
erx_machine_stop_word(uint32_t cpu)
{
	return (cpu + 1);
}

uint32_t
erx_machine_stop_self(uint32_t found, uint32_t ncpus, bool boot_set, uint32_t boot)
{
	if (found < ncpus)
		return (found);
	return (boot_set ? ncpus : boot);
}

erx_stop_claim_t
erx_machine_stop_claim(uint32_t observed, uint32_t cpu, uint32_t depth)
{
	if (observed == 0)
		return (ERX_STOP_LEAD);
	if (observed != erx_machine_stop_word(cpu))
		return (depth >= 2 ? ERX_STOP_FOLLOW_SILENT : ERX_STOP_FOLLOW);
	return (depth == 2 ? ERX_STOP_NESTED : ERX_STOP_NESTED_SILENT);
}

erx_stop_cpu_state_t
erx_machine_stop_check(erx_stop_point_t point, uint32_t word, uint32_t cpu)
{
	if (word == 0 || word == erx_machine_stop_word(cpu))
		return (0);
	switch (point) {
	case ERX_STOP_AT_LOCK_WAIT:
		return (ERX_STOP_CPU_STATE_WAITING);
	case ERX_STOP_AT_ADMISSION:
		return (ERX_STOP_CPU_STATE_STARTING);
	case ERX_STOP_AT_REQUEST:
		return (ERX_STOP_CPU_STATE_STOPPED);
	}
	return (ERX_STOP_CPU_STATE_STOPPED);
}

erx_stop_wait_t
erx_machine_stop_lock_pass(uint32_t word, uint32_t cpu, uint32_t passes)
{
	if (word == 0)
		return (ERX_STOP_WAIT_ON);
	if (erx_machine_stop_check(ERX_STOP_AT_LOCK_WAIT, word, cpu) != 0)
		return (ERX_STOP_WAIT_PARK);
	return (passes < ERX_STOP_LOCK_TRIES ? ERX_STOP_WAIT_AGAIN : ERX_STOP_WAIT_END);
}

erx_stop_admission_t
erx_machine_stop_admission_begin(uint32_t cpu)
{
	return ((erx_stop_admission_t){ .cpu = cpu, .taken = 0, .step = admission_order[0], .state = 0 });
}

erx_stop_admission_t
erx_machine_stop_admission_next(erx_stop_admission_t admission, uint32_t word)
{
	if (admission.step == ERX_STOP_STEP_RUN || admission.step == ERX_STOP_STEP_PARK)
		return (admission);
	admission.taken++;
	if (admission.taken < ADMISSION_STEPS) {
		admission.step = admission_order[admission.taken];
		return (admission);
	}
	admission.state = erx_machine_stop_check(ERX_STOP_AT_ADMISSION, word, admission.cpu);
	admission.step = admission.state == 0 ? ERX_STOP_STEP_RUN : ERX_STOP_STEP_PARK;
	return (admission);
}

erx_stop_leader_t
erx_machine_stop_leader_begin(uint32_t cpu)
{
	return ((erx_stop_leader_t){ .cpu = cpu, .step = ERX_STOP_STEP_FENCE });
}

/*
 * Whether the census has run out of time: the reading lies outside its window, from the
 * request's time up to, but not including, the bound after it.
 */
static bool
census_expired(uint64_t since_ns, uint64_t now_ns)
{
	return (now_ns < since_ns || now_ns - since_ns >= CENSUS_NS);
}

erx_stop_leader_t
erx_machine_stop_leader_next(erx_stop_leader_t leader, uint64_t loaded, uint64_t now_ns)
{
	switch (leader.step) {
	case ERX_STOP_STEP_FENCE:
		leader.step = ERX_STOP_STEP_LOAD_ADMITTED;
		break;
	case ERX_STOP_STEP_LOAD_ADMITTED:
		leader.asked = loaded & ~cpu_bit(leader.cpu);
		leader.step = ERX_STOP_STEP_ASK;
		break;
	case ERX_STOP_STEP_ASK:
		leader.since_ns = now_ns;
		leader.step = ERX_STOP_STEP_LOOK;
		break;
	case ERX_STOP_STEP_LOOK:
		leader.published = loaded & leader.asked;
		if ((leader.asked & ~loaded) == 0) {
			leader.complete = true;
			leader.step = ERX_STOP_STEP_RECORD;
		} else if (census_expired(leader.since_ns, now_ns)) {
			leader.complete = false;
			leader.step = ERX_STOP_STEP_RECORD;
		}
		break;
	default:
		break;
	}
	return (leader);
}

bool
erx_machine_stop_published(erx_stop_cpu_state_t state)
{
	return (state != ERX_STOP_CPU_STATE_LEADER && erx_stop_cpu_state_registers(state));
}

erx_stop_cpu_state_t
erx_machine_stop_final(const erx_stop_leader_t *leader, uint32_t cpu, erx_stop_cpu_state_t published)
{
	if (cpu == leader->cpu)
		return (ERX_STOP_CPU_STATE_LEADER);
	if ((leader->asked & cpu_bit(cpu)) == 0)
		return (ERX_STOP_CPU_STATE_OFFLINE);
	if ((leader->published & cpu_bit(cpu)) != 0 && erx_machine_stop_published(published))
		return (published);
	return (ERX_STOP_CPU_STATE_UNANSWERED);
}
