/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * The crash record: the one writer, the one check over its bytes, and boot
 * step 4's decision on a region that may hold one. Every decision here is a
 * pure function of its arguments.
 *
 * The writer and the check are two readings of one rule set. erx_crash_settle
 * turns whatever an end path holds into fields the check accepts, so a record
 * is valid by construction even when the path that reached the end is broken;
 * the check trusts nothing, since what it reads went through a reset.
 *
 * Little goes on the stack: this runs on a panic stack, so the log's working
 * memory is the caller's scratch, and the trace tail holds one ring record's
 * copy and the covered rings' heads, a few hundred bytes.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "erx/abi.h"
#include "erx/core/boot_pair.h"
#include "erx/crash.h"
#include "erx/log.h"
#include "erx/core/trace_ring.h"

_Static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__,
    "the record's wire layout is the struct's own");

/* The seam's constants and the ABI's. */
_Static_assert(ERX_REGS_SIZE == ERX_CRASH_REGS_BYTES, "regs bytes");
_Static_assert(ERX_CRASH_RECORD_ALIGN == ERX_CRASH_BUFFER_ALIGN, "alignment");

/* Bytes after the crc field, where the CRC starts. */
#define ERX_CRASH_CRC_START	(ERX_CRASH_BRIEF_OFF_CRC + sizeof(uint32_t))
#define ERX_CRASH_TEXT_ROOM	(ERX_CRASH_SIZE - ERX_CRASH_RECORD_SIZE)
/* A panic message gets one log record's text, so it never crowds out the log. */
#define ERX_CRASH_MESSAGE_MAX	ERX_LOG_TEXT_MAX
#define ERX_CRASH_CRC_POLY	UINT32_C(0x82f63b78)

typedef struct erx_crash_scratch {
	uint8_t		window[ERX_LOG_RECORD_MAX];
	char		text[ERX_LOG_TEXT_MAX];
	char		line[ERX_LOG_LINE_MAX];
} erx_crash_scratch_t;

_Static_assert(sizeof(erx_crash_scratch_t) <= ERX_CRASH_SCRATCH_BYTES,
    "the seam's scratch holds the writer's");
_Static_assert(_Alignof(erx_crash_scratch_t) <= ERX_CRASH_BUFFER_ALIGN,
    "the seam's alignment holds the scratch");

typedef struct erx_crash_log_walk {
	const erx_log_t	*log;
	erx_crash_scratch_t *scratch;
	uint64_t	cursor;
	size_t		offset;
	size_t		filled;
} erx_crash_log_walk_t;

static bool erx_crash_all_zero(const uint8_t *, size_t);
static bool erx_crash_cause_known(uint32_t);
static bool erx_crash_cpus_fit(const uint8_t *, uint32_t);
static erx_crash_check_t erx_crash_check_body(const uint8_t *, const erx_crash_brief_t *);
static bool erx_crash_fault_fits(uint32_t, const erx_fault_t *);
static bool erx_crash_kind_known(uint32_t);
static bool erx_crash_log_next(erx_crash_log_walk_t *, size_t *);
static erx_crash_log_walk_t erx_crash_log_start(const erx_log_t *,
    erx_crash_scratch_t *);
static size_t erx_crash_log_tail(const erx_log_t *, erx_crash_scratch_t *, char *,
    size_t);
static void erx_crash_settle(const erx_crash_input_t *, erx_crash_brief_t *);
static void erx_crash_write_cpus(const erx_crash_input_t *, erx_crash_record_t *);
static void erx_crash_write_trace(const erx_crash_input_t *, erx_crash_record_t *);
static bool erx_crash_trace_fits(const uint8_t *, bool);
static bool erx_crash_trace_one(const erx_trace_ring_t *, uint64_t, uint32_t,
    erx_trace_record_wire_t *);
static uint32_t erx_crash_write_body(const erx_crash_input_t *, erx_crash_record_t *,
    erx_crash_scratch_t *);

static bool
erx_crash_all_zero(const uint8_t *bytes, size_t length)
{
	uint8_t seen;

	seen = 0;
	for (size_t index = 0; index < length; index++)
		seen |= bytes[index];
	return (seen == 0);
}

static bool
erx_crash_cause_known(uint32_t cause)
{
	switch (cause) {
	case ERX_CRASH_CAUSE_FAULT:
	case ERX_CRASH_CAUSE_HALT:
	case ERX_CRASH_CAUSE_WATCHDOG:
	case ERX_CRASH_CAUSE_PANIC:
		return (true);
	default:
		return (false);
	}
}

static bool
erx_crash_kind_known(uint32_t kind)
{
	return (kind < 32 && ((ERX_CRASH_FAULT_KINDS >> kind) & 1) != 0);
}

/*
 * What each cause says of the fault record: a declared kind for FAULT, exit
 * for HALT, all zero for WATCHDOG. PANIC holds whatever the exception's
 * report names, or nothing, so it fits any record.
 */
static bool
erx_crash_fault_fits(uint32_t cause, const erx_fault_t *fault)
{
	switch (cause) {
	case ERX_CRASH_CAUSE_FAULT:
		return (erx_crash_kind_known(fault->kind));
	case ERX_CRASH_CAUSE_HALT:
		return (fault->kind == ERX_FAULT_EXIT);
	case ERX_CRASH_CAUSE_WATCHDOG:
		return (erx_crash_all_zero((const uint8_t *)fault, sizeof(*fault)));
	case ERX_CRASH_CAUSE_PANIC:
		return (true);
	default:
		return (false);
	}
}

uint32_t
erx_crash_crc32c(const void *bytes, size_t length)
{
	const uint8_t *in;
	uint32_t crc;

	in = bytes;
	crc = UINT32_MAX;
	for (size_t index = 0; index < length; index++) {
		crc ^= in[index];
		for (int bit = 0; bit < 8; bit++)
			crc = (crc >> 1) ^ (ERX_CRASH_CRC_POLY & (0 - (crc & 1)));
	}
	return (crc ^ UINT32_MAX);
}

/*
 * Turns an end path's input into header fields the check accepts. An input
 * that contradicts itself means the kernel is broken, so its record says
 * PANIC rather than blame the root task: an unknown cause, a CPU past the
 * limit, a fault record the cause does not allow. A form outside the enum is
 * BRIEF, the form that holds nothing the root task held. A boot pair outside
 * the machine page's is unknown, which is what a record with no pair says.
 */
static void
erx_crash_settle(const erx_crash_input_t *input, erx_crash_brief_t *header)
{
	bool sane, pair;

	sane = input->cpu < ERX_CPU_LIMIT &&
	    erx_crash_fault_fits(input->cause, &input->fault);
	pair = erx_boot_pair_valid(input->boot_value, input->boot_slot);

	header->magic = ERX_CRASH_MAGIC;
	header->version = ERX_CRASH_VERSION;
	header->form = input->form == ERX_CRASH_FORM_FULL ? ERX_CRASH_FORM_FULL :
	    ERX_CRASH_FORM_BRIEF;
	header->cause = sane ? input->cause : ERX_CRASH_CAUSE_PANIC;
	header->cpu = input->cpu < ERX_CPU_LIMIT ? input->cpu : 0;
	header->uptime_ns = input->uptime_ns;
	header->since_pet_ns = input->since_pet_ns;
	__builtin_memcpy(header->build_id, input->build_id,
	    sizeof(header->build_id));
	header->boot_value = pair ? input->boot_value : ERX_BOOT_VALUE_UNKNOWN;
	header->boot_slot = pair ? input->boot_slot : ERX_BOOT_SLOT_NONE;
	header->flags = input->trace_none ? ERX_CRASH_TRACE_NONE : 0;
	header->fault = input->fault;
}

/*
 * The next rendered line of the log, in the scratch, and its length; false at
 * the log's end. A window that holds a record the log's check refuses is left
 * for the next: a panic may have stopped a CPU halfway through an append. Each
 * copy moves the cursor forward and the cursor ends at next_seq, which
 * erx_crash_log_tail has checked is within a ring's worth of records, so the
 * walk is bounded however wrong the ring's bytes are.
 */
static bool
erx_crash_log_next(erx_crash_log_walk_t *walk, size_t *length)
{
	erx_crash_scratch_t *scratch;
	erx_log_copy_result_t copied;
	erx_log_view_t view;

	scratch = walk->scratch;
	for (;;) {
		if (walk->offset < walk->filled &&
		    erx_log_next_record(scratch->window, walk->filled, &walk->offset,
		    scratch->text, &view) == ERX_LOG_NEXT_RECORD) {
			*length = erx_log_render(&view, scratch->line,
			    sizeof(scratch->line));
			return (true);
		}
		copied = erx_log_copy(walk->log, walk->cursor, scratch->window,
		    sizeof(scratch->window));
		if (copied.status != ERX_OK || copied.written == 0)
			return (false);
		walk->cursor = copied.next_cursor;
		walk->offset = 0;
		walk->filled = copied.written;
	}
}

static erx_crash_log_walk_t
erx_crash_log_start(const erx_log_t *log, erx_crash_scratch_t *scratch)
{
	return ((erx_crash_log_walk_t){
		.log = log,
		.scratch = scratch,
	});
}

/*
 * The newest whole lines that fit in room, newest last; none when a wild store
 * has reached the log's counters. One walk measures the
 * log and a second copies the lines past the part that does not fit; the other
 * CPUs have stopped, and a log that differs between the walks only ends the
 * copy early.
 */
static size_t
erx_crash_log_tail(const erx_log_t *log, erx_crash_scratch_t *scratch, char *dst,
    size_t room)
{
	erx_crash_log_walk_t walk;
	size_t all, line, seen, skip, used;

	if (!erx_log_counters_plausible(log))
		return (0);
	all = 0;
	walk = erx_crash_log_start(log, scratch);
	while (erx_crash_log_next(&walk, &line))
		all += line;
	skip = all > room ? all - room : 0;

	seen = 0;
	used = 0;
	walk = erx_crash_log_start(log, scratch);
	while (erx_crash_log_next(&walk, &line)) {
		seen += line;
		if (seen - line < skip)
			continue;
		if (line > room - used)
			break;
		__builtin_memcpy(dst + used, scratch->line, line);
		used += line;
	}
	return (used);
}

/*
 * The stop's CPU entries, for the full form. Entry N is CPU N, so the writer
 * writes each number itself. A state outside the enum is unanswered, what a
 * CPU nobody heard from is, and a state without registers keeps none, so the
 * check accepts whatever the stop handed over. A census count past the limit
 * is the limit; no entries mean no census.
 */
static void
erx_crash_write_cpus(const erx_crash_input_t *input, erx_crash_record_t *record)
{
	const erx_crash_cpu_t *entry;
	erx_crash_cpu_t *out;
	uint32_t ncpus;

	if (input->cpus == NULL)
		return;
	ncpus = input->ncpus < ERX_CPU_LIMIT ? input->ncpus : ERX_CPU_LIMIT;
	record->header.ncpus = ncpus;
	for (uint32_t cpu = 0; cpu < ncpus && cpu < ERX_CRASH_CPUS; cpu++) {
		entry = &input->cpus[cpu];
		out = &record->cpus[cpu];
		out->cpu = cpu;
		out->state = erx_stop_cpu_state_name(entry->state) != NULL ? entry->state :
		    ERX_STOP_CPU_STATE_UNANSWERED;
		if (!erx_stop_cpu_state_registers(out->state))
			continue;
		out->pc = entry->pc;
		out->sp = entry->sp;
		out->fp = entry->fp;
		out->return_address = entry->return_address;
		out->processor_state = entry->processor_state;
		out->aux = entry->aux;
	}
}

/*
 * Copies record number index of CPU cpu's ring into the empty slot out,
 * through the ring's own reader, one record at a time. True only if the
 * reader keeps it, it is the index asked for (a reader that found the ring
 * lapped reads another) and its cpu is the ring's; otherwise out stays zero.
 */
static bool
erx_crash_trace_one(const erx_trace_ring_t *ring, uint64_t index, uint32_t cpu,
    erx_trace_record_wire_t *out)
{
	erx_trace_record_t copy;
	erx_trace_read_result_t result;
	uint64_t seq = 0;
	uint16_t owner = 0;

	if (erx_trace_ring_read(ring, index, &copy, 1, &result) != ERX_OK ||
	    result.kept != 1)
		return (false);
	(void)erx_trace_record_seq_load(&copy, &seq);
	(void)erx_trace_record_cpu_load(&copy, &owner);
	if (seq != 2 * index + 2 || owner != cpu)
		return (false);
	out->seq = seq;
	out->cpu = owner;
	(void)erx_trace_record_time_ns_load(&copy, &out->time_ns);
	(void)erx_trace_record_event_load(&copy, &out->event);
	(void)erx_trace_record_flags_load(&copy, &out->flags);
	(void)erx_trace_record_thread_load(&copy, &out->thread);
	(void)erx_trace_record_space_load(&copy, &out->space);
	for (size_t arg = 0; arg < ERX_TRACE_ENTRY_ARGS; arg++)
		(void)erx_trace_record_arg_load(&copy, arg, &out->arg[arg]);
	return (true);
}

/*
 * The trace tail (docs/design-debugger.md, "The record's trace tail"). Each
 * ring's head is loaded once; the first ERX_CRASH_CPUS rings ever written are
 * covered, each with an equal share of the slots, rounded down, so the shares
 * never pass ERX_CRASH_TRACE_RECORDS; each share's indices below its loaded
 * head are read oldest first, and the kept records fill the slots in CPU order
 * with no gap, leaving the rest zero. A ring at or past ERX_CPU_LIMIT is never
 * covered, so no record names a CPU the check refuses. A boot whose rings did
 * not record (trace_none) gets no tail, whatever rings it hands over.
 */
static void
erx_crash_write_trace(const erx_crash_input_t *input, erx_crash_record_t *record)
{
	const erx_trace_ring_t *rings;
	uint64_t heads[ERX_CRASH_CPUS], head, first;
	uint32_t cpus[ERX_CRASH_CPUS], covered, share, slot;

	rings = input->trace;
	if (rings == NULL || input->trace_none)
		return;
	covered = 0;
	for (uint32_t ring = 0; ring < input->ntrace && ring < ERX_CPU_LIMIT &&
	    covered < ERX_CRASH_CPUS; ring++) {
		head = 0;
		(void)erx_trace_ring_head_load(&rings[ring], &head);
		if (head == 0)
			continue;
		heads[covered] = head < ERX_TRACE_RING_HEAD_EXHAUSTED ? head :
		    ERX_TRACE_RING_HEAD_EXHAUSTED;
		cpus[covered++] = ring;
	}
	if (covered == 0)
		return;
	share = ERX_CRASH_TRACE_RECORDS / covered;
	slot = 0;
	for (uint32_t ring = 0; ring < covered; ring++) {
		first = heads[ring] > share ? heads[ring] - share : 0;
		for (uint64_t at = first; at < heads[ring]; at++) {
			if (erx_crash_trace_one(&rings[cpus[ring]], at, cpus[ring],
			    &record->trace[slot]))
				slot++;
		}
	}
}

_Static_assert(ERX_CRASH_TRACE_RECORDS >= ERX_CRASH_CPUS,
    "every covered ring's share is at least one slot");

size_t
erx_crash_message_text(const erx_crash_input_t *input, char *dst, size_t capacity)
{
	erx_log_escape_result_t escaped;

	if (input->message == NULL)
		return (0);
	escaped = erx_log_escape(input->message, input->message_length, dst,
	    capacity < ERX_CRASH_MESSAGE_MAX ? capacity : ERX_CRASH_MESSAGE_MAX);
	return (escaped.written);
}

/* The full form's fields past the brief form's end; returns the record's length. */
static uint32_t
erx_crash_write_body(const erx_crash_input_t *input, erx_crash_record_t *record,
    erx_crash_scratch_t *scratch)
{
	char *text;
	size_t room, used;
	uint32_t cause, nframes;

	cause = record->header.cause;
	if (input->regs != NULL && (cause == ERX_CRASH_CAUSE_FAULT ||
	    cause == ERX_CRASH_CAUSE_PANIC))
		__builtin_memcpy(&record->regs, input->regs, sizeof(record->regs));
	if (input->frames != NULL && cause == ERX_CRASH_CAUSE_PANIC) {
		nframes = input->nframes;
		if (nframes > ERX_CRASH_FRAMES)
			nframes = ERX_CRASH_FRAMES;
		__builtin_memcpy(record->frames, input->frames,
		    nframes * sizeof(uint64_t));
		record->header.nframes = nframes;
	}
	erx_crash_write_cpus(input, record);
	erx_crash_write_trace(input, record);

	text = (char *)record + ERX_CRASH_RECORD_SIZE;
	room = ERX_CRASH_TEXT_ROOM;
	used = 0;
	if (input->message != NULL) {
		used = erx_crash_message_text(input, text, ERX_CRASH_MESSAGE_MAX);
		text[used++] = '\n';
	}
	if (input->log != NULL)
		used += erx_crash_log_tail(input->log, scratch, text + used,
		    room - used);
	return ((uint32_t)(ERX_CRASH_RECORD_SIZE + used));
}

_Static_assert(ERX_CRASH_MESSAGE_MAX < ERX_CRASH_TEXT_ROOM,
    "the message and its newline fit in the record's text");

size_t
erx_crash_record_write(const erx_crash_input_t *input, void *buffer, void *scratch)
{
	erx_crash_record_t *record;
	uint8_t *bytes;
	uint32_t length;

	bytes = buffer;
	record = buffer;
	__builtin_memset(buffer, 0, ERX_CRASH_SIZE);
	erx_crash_settle(input, &record->header);
	length = record->header.form == ERX_CRASH_FORM_FULL ?
	    erx_crash_write_body(input, record, scratch) : ERX_CRASH_BRIEF_SIZE;
	record->header.length = length;
	record->header.crc = erx_crash_crc32c(bytes + ERX_CRASH_CRC_START,
	    length - ERX_CRASH_CRC_START);
	return (length);
}

/*
 * The CPU entries of a full record whose census count the header check has
 * bounded: each of the first ncpus is its own CPU's, in a state of the enum,
 * with no register word where the state has none, and every entry past them
 * is zero.
 */
static bool
erx_crash_cpus_fit(const uint8_t *bytes, uint32_t ncpus)
{
	erx_crash_cpu_t entry;
	const uint8_t *at;

	for (uint32_t cpu = 0; cpu < ERX_CRASH_CPUS; cpu++) {
		at = bytes + ERX_CRASH_RECORD_OFF_CPUS + cpu * sizeof(entry);
		if (cpu >= ncpus) {
			if (!erx_crash_all_zero(at, sizeof(entry)))
				return (false);
			continue;
		}
		__builtin_memcpy(&entry, at, sizeof(entry));
		if (entry.cpu != cpu || erx_stop_cpu_state_name(entry.state) == NULL)
			return (false);
		if (!erx_stop_cpu_state_registers(entry.state) &&
		    !erx_crash_all_zero(at + ERX_CRASH_CPU_OFF_PC,
		    sizeof(entry) - ERX_CRASH_CPU_OFF_PC))
			return (false);
	}
	return (true);
}

/*
 * The trace tail's order: its records fill the slots from the first with no
 * gap; each has an even, nonzero seq and a cpu below ERX_CPU_LIMIT; and each
 * comes after the one before in CPU order and, within one CPU, oldest first,
 * so one CPU's records stand together. A boot whose rings did not record
 * (none, the header's trace_none) has no tail at all.
 */
static bool
erx_crash_trace_fits(const uint8_t *bytes, bool none)
{
	erx_trace_record_wire_t slot, last = { 0 };
	const uint8_t *at;
	bool ended = false;

	for (uint32_t index = 0; index < ERX_CRASH_TRACE_RECORDS; index++) {
		at = bytes + ERX_CRASH_RECORD_OFF_TRACE + index * sizeof(slot);
		if (erx_crash_all_zero(at, sizeof(slot))) {
			ended = true;
			continue;
		}
		__builtin_memcpy(&slot, at, sizeof(slot));
		if (none || ended || slot.seq == 0 || slot.seq % 2 != 0 ||
		    slot.cpu >= ERX_CPU_LIMIT)
			return (false);
		if (index != 0 && (slot.cpu < last.cpu ||
		    (slot.cpu == last.cpu && slot.seq <= last.seq)))
			return (false);
		last = slot;
	}
	return (true);
}

/* The full form's fields past the brief form's end. */
static erx_crash_check_t
erx_crash_check_body(const uint8_t *bytes, const erx_crash_brief_t *header)
{
	const uint8_t *frames;
	uint32_t cause;
	uint8_t byte;

	cause = header->cause;
	if (cause != ERX_CRASH_CAUSE_FAULT && cause != ERX_CRASH_CAUSE_PANIC &&
	    !erx_crash_all_zero(bytes + ERX_CRASH_RECORD_OFF_REGS, ERX_REGS_SIZE))
		return (ERX_CRASH_CHECK_REGS);
	frames = bytes + ERX_CRASH_RECORD_OFF_FRAMES + header->nframes * sizeof(uint64_t);
	if (!erx_crash_all_zero(frames, (size_t)(bytes + ERX_CRASH_RECORD_OFF_CPUS - frames)))
		return (ERX_CRASH_CHECK_FRAMES);
	if (!erx_crash_cpus_fit(bytes, header->ncpus))
		return (ERX_CRASH_CHECK_CPUS);
	if (!erx_crash_trace_fits(bytes, (header->flags & ERX_CRASH_TRACE_NONE) != 0))
		return (ERX_CRASH_CHECK_TRACE);
	for (uint32_t index = ERX_CRASH_RECORD_SIZE; index < header->length; index++) {
		byte = bytes[index];
		if (byte != '\n' && (byte < 0x20 || byte > 0x7e))
			return (ERX_CRASH_CHECK_TEXT);
	}
	return (ERX_CRASH_CHECK_OK);
}

erx_crash_check_t
erx_crash_check(const void *bytes, size_t available)
{
	const uint8_t *in;
	erx_crash_brief_t header;
	erx_fault_t fault;

	in = bytes;
	if (in == NULL || available < ERX_CRASH_BRIEF_SIZE)
		return (ERX_CRASH_CHECK_SHORT);
	__builtin_memcpy(&header, in, sizeof(header));

	if (header.magic != ERX_CRASH_MAGIC)
		return (ERX_CRASH_CHECK_MAGIC);
	if (header.version != ERX_CRASH_VERSION)
		return (ERX_CRASH_CHECK_VERSION);
	switch (header.form) {
	case ERX_CRASH_FORM_BRIEF:
		if (header.length != ERX_CRASH_BRIEF_SIZE)
			return (ERX_CRASH_CHECK_LENGTH);
		break;
	case ERX_CRASH_FORM_FULL:
		if (header.length < ERX_CRASH_RECORD_SIZE ||
		    header.length > ERX_CRASH_SIZE)
			return (ERX_CRASH_CHECK_LENGTH);
		break;
	default:
		return (ERX_CRASH_CHECK_FORM);
	}
	if (header.length > available)
		return (ERX_CRASH_CHECK_SHORT);
	if (erx_crash_crc32c(in + ERX_CRASH_CRC_START,
	    header.length - ERX_CRASH_CRC_START) != header.crc)
		return (ERX_CRASH_CHECK_CRC);
	if ((header.flags & ~ERX_CRASH_FLAGS_KNOWN) != 0)
		return (ERX_CRASH_CHECK_FLAGS);
	if (!erx_crash_cause_known(header.cause))
		return (ERX_CRASH_CHECK_CAUSE);
	if (header.cpu >= ERX_CPU_LIMIT)
		return (ERX_CRASH_CHECK_CPU);
	if (!erx_boot_pair_valid(header.boot_value, header.boot_slot))
		return (ERX_CRASH_CHECK_BOOT);
	if (header.ncpus > ERX_CPU_LIMIT ||
	    (header.ncpus != 0 && header.form != ERX_CRASH_FORM_FULL))
		return (ERX_CRASH_CHECK_NCPUS);
	if (header.nframes > ERX_CRASH_FRAMES || (header.nframes != 0 &&
	    (header.form != ERX_CRASH_FORM_FULL ||
	    header.cause != ERX_CRASH_CAUSE_PANIC)))
		return (ERX_CRASH_CHECK_NFRAMES);
	__builtin_memcpy(&fault, in + ERX_CRASH_BRIEF_OFF_FAULT, sizeof(fault));
	if (!erx_crash_fault_fits(header.cause, &fault))
		return (ERX_CRASH_CHECK_FAULT);
	if (header.form == ERX_CRASH_FORM_BRIEF)
		return (ERX_CRASH_CHECK_OK);
	return (erx_crash_check_body(in, &header));
}

const char *
erx_crash_check_reason(erx_crash_check_t status)
{
	/* A table: a long switch compiles to a jump the stack proof refuses. */
	static const char *const reasons[] = {
		[ERX_CRASH_CHECK_OK] = "valid",
		[ERX_CRASH_CHECK_SHORT] = "fewer bytes than the record's length",
		[ERX_CRASH_CHECK_MAGIC] = "the magic is wrong",
		[ERX_CRASH_CHECK_VERSION] = "the version is not this build's",
		[ERX_CRASH_CHECK_FORM] = "the form is neither brief nor full",
		[ERX_CRASH_CHECK_LENGTH] = "the length is outside what the form admits",
		[ERX_CRASH_CHECK_CRC] = "the CRC does not match",
		[ERX_CRASH_CHECK_FLAGS] = "a flag the record's version does not declare is set",
		[ERX_CRASH_CHECK_CAUSE] = "the cause is not one of the four",
		[ERX_CRASH_CHECK_CPU] = "the CPU is past the limit",
		[ERX_CRASH_CHECK_BOOT] = "the boot value and slot are no allowed pair",
		[ERX_CRASH_CHECK_NCPUS] = "the CPU count is past the limit or set in the brief form",
		[ERX_CRASH_CHECK_NFRAMES] = "the frame count is wrong for the form and cause",
		[ERX_CRASH_CHECK_FAULT] = "the fault record contradicts the cause",
		[ERX_CRASH_CHECK_REGS] = "registers are set where the cause has none",
		[ERX_CRASH_CHECK_FRAMES] = "frames are set past the frame count",
		[ERX_CRASH_CHECK_CPUS] = "a CPU entry breaks its state's rules",
		[ERX_CRASH_CHECK_TRACE] = "the trace tail has a gap, a bad record or records out of order",
		[ERX_CRASH_CHECK_TEXT] = "the text holds a byte neither printable nor a newline",
		[ERX_CRASH_CHECK_NOT_RUN] = "the frame stopped before the record",
	};

	if ((size_t)status >= sizeof(reasons) / sizeof(reasons[0]))
		return ("unknown status");
	return (reasons[status]);
}

uint32_t
erx_crash_previous_length(const void *region, size_t region_size,
    uint32_t build_form)
{
	uint32_t form, length;
	size_t available;

	available = region_size < ERX_CRASH_SIZE ? region_size : ERX_CRASH_SIZE;
	if (erx_crash_check(region, available) != ERX_CRASH_CHECK_OK)
		return (0);
	__builtin_memcpy(&form, (const uint8_t *)region + ERX_CRASH_BRIEF_OFF_FORM,
	    sizeof(form));
	__builtin_memcpy(&length, (const uint8_t *)region + ERX_CRASH_BRIEF_OFF_LENGTH,
	    sizeof(length));
	return (form == build_form ? length : 0);
}
