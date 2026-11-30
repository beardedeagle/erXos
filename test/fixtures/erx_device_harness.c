/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * erx_device's core and effects on the host (test/host/erx_device_test.rb), over the table
 * the generator made, with the kernel calls replaced by what can fail on request: every
 * register and field of the peripheral against each boundary value, then what the peripheral
 * itself asks for. Built with -DERX_DEVICE_FIXTURE, the peripheral is
 * test/fixtures/device_table_fixture.svd's; otherwise it is the PL011.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "liberx/backend/api.h"
#include "liberx/backend/core/device_check.h"
#include "otp/erts/emulator/nifs/erxos/erx_device.h"

#define CHECK(condition)							\
	do {									\
		if (!(condition)) {						\
			printf("FAILED %s:%d: %s\n", __FILE__, __LINE__, #condition); \
			exit(1);						\
		}								\
	} while (0)

#define WINDOW_BYTES	4096u
/* The PL011's register block as hw/svd/pl011/pl011.svd describes it: up to DMACR,
 * the BCM2711's spacing of its UARTs. */
#define PL011_BLOCK_BYTES	0x200u
#define KEY_BASE	100u

static const erx_device_element_t plain = { .indexed = false };

static _Alignas(8) uint8_t window_memory[ERX_DEVICE_MAX + 1][WINDOW_BYTES];
static uint32_t next_window;
static uint64_t last_physical_base, last_physical_size;
static int fail_physical, fail_reserve, fail_map, fail_irq;
static uint32_t irq_created, physical_created;
/* The reservations given back, each after the map into it was refused. */
static uint32_t released;
/* The size of the last reservation, which a release must give back whole. */
static uint64_t last_reserved_size;
/* The lines the fake kernel has made an IRQ object for; as the kernel, it refuses a second. */
static uint64_t lines_made[ERX_DEVICE_MAX * ERX_DEVICE_LINES_MAX];

int
erx_mem_create_physical(uint64_t budget, uint64_t resource, uint64_t base, uint64_t size, uint32_t attr, uint64_t *mem)
{
	(void)budget;
	(void)resource;
	/* Both backends refuse what the kernel interface refuses: anything but whole pages. */
	CHECK(erx_backend_physical_check(base, size, attr) == ERX_OK);
	if (fail_physical == ERX_OK)
		physical_created++;
	last_physical_base = base;
	last_physical_size = size;
	*mem = base;
	return (fail_physical);
}

int
erx_vm_reserve(uint64_t space, uint64_t addr, uint64_t size, uint32_t flags, uint64_t *reserved)
{
	(void)addr;
	(void)flags;
	CHECK(space == ERX_CAP_SELF && size <= WINDOW_BYTES && size % ERX_PAGE_SIZE == 0);
	last_reserved_size = size;
	*reserved = (uint64_t)(uintptr_t)window_memory[next_window];
	return (fail_reserve);
}

int
erx_vm_map(uint64_t space, uint64_t addr, uint64_t size, uint64_t mem, uint64_t offset, uint32_t prot)
{
	(void)mem;
	CHECK(space == ERX_CAP_SELF && addr == (uint64_t)(uintptr_t)window_memory[next_window] && size <= WINDOW_BYTES &&
	    offset == 0 && prot == ERX_PROT_RW);
	if (fail_map != ERX_OK)
		return (fail_map);
	next_window++;
	return (ERX_OK);
}

/* Only the window just reserved is given back, whole, and only after its map was refused. */
int
erx_vm_release(uint64_t space, uint64_t addr, uint64_t size)
{
	CHECK(space == ERX_CAP_SELF && fail_map != ERX_OK && addr == (uint64_t)(uintptr_t)window_memory[next_window] &&
	    size == last_reserved_size);
	released++;
	return (ERX_OK);
}

/* Queues are test/fixtures/erx_device_dma_harness.c's; here no contiguous memory exists. */
int
erx_mem_create_contiguous(uint64_t budget, uint64_t resource, uint64_t size, uint64_t limit, uint64_t *mem)
{
	(void)budget;
	(void)resource;
	(void)size;
	(void)limit;
	(void)mem;
	return (ERX_ENOTSUP);
}

int
erx_mem_dma_addr(uint64_t mem, uint64_t offset, uint64_t *addr)
{
	(void)mem;
	(void)offset;
	(void)addr;
	return (ERX_EINVAL);
}

int
erx_irq_create(uint64_t budget, uint64_t resource, uint32_t kind, uint64_t selector, uint64_t *irq,
    erx_msi_message_t *message)
{
	(void)message;
	(void)budget;
	(void)resource;
	CHECK(kind == ERX_IRQ_LINE || kind == ERX_IRQ_SOFT);
	if (fail_irq != ERX_OK)
		return (fail_irq);
	for (uint32_t at = 0; kind == ERX_IRQ_LINE && at < irq_created; at++) {
		if (lines_made[at] == selector)
			return (ERX_EBUSY);
	}
	CHECK(irq_created < ERX_DEVICE_MAX * ERX_DEVICE_LINES_MAX);
	lines_made[irq_created] = selector;
	*irq = selector + 1000u * ++irq_created;
	return (ERX_OK);
}

static const erx_device_field_t *
field_of(const erx_device_peripheral_t *peripheral, const erx_device_register_t *reg, const char *name)
{
	const uint32_t index = erx_device_field_named(peripheral, reg, name);

	CHECK(index < reg->field_count);
	return (&peripheral->fields[reg->first_field + index]);
}

static const erx_device_register_t *
register_of(const erx_device_peripheral_t *peripheral, const char *name)
{
	const uint32_t index = erx_device_register_named(peripheral, name);

	CHECK(index < peripheral->register_count);
	return (&peripheral->registers[index]);
}

static uint64_t
width_mask(const erx_device_register_t *reg)
{
	return (reg->width == 64 ? UINT64_MAX : (UINT64_C(1) << reg->width) - 1);
}

/* What holds of any field for any value. */
static void
check_field_value(const erx_device_register_t *reg, const erx_device_field_t *field, uint64_t value)
{
	const uint64_t limit = field->mask >> field->shift;
	const erx_device_field_plan_t plan = erx_device_field_plan(reg, field, value);
	const uint64_t words[] = { 0, UINT64_MAX & width_mask(reg), reg->writable };

	if (value > limit || reg->owned_by_nif || (field->mask & reg->owned) != 0 || field->access == ERX_DEVICE_READ_ONLY) {
		CHECK(plan.op == ERX_DEVICE_FIELD_REFUSED);
		return;
	}
	if (field->clear) {
		CHECK(plan.op == ERX_DEVICE_FIELD_WRITE && plan.keep == 0);
	} else if (!reg->plain_update) {
		CHECK(plan.op == ERX_DEVICE_FIELD_REFUSED);
		return;
	} else {
		CHECK(plan.op == ERX_DEVICE_FIELD_UPDATE && (plan.keep & field->mask) == 0 && (plan.keep & ~reg->writable) == 0);
	}
	CHECK((plan.bits & ~field->mask) == 0);
	for (size_t index = 0; index < sizeof(words) / sizeof(words[0]); index++) {
		const uint64_t word = erx_device_field_apply(&plan, words[index]);

		CHECK(erx_device_field_get(field, word) == value);
		CHECK((word & ~reg->writable) == 0);
		CHECK(erx_device_write_allowed(reg, word) || reg->owned_by_nif);
	}
}

/* The pure read of a field out of a word: the register's own form of name, and a word its width holds. */
static void
check_field_of(const erx_device_register_t *reg, const erx_device_field_t *field)
{
	const erx_device_element_t right = { .indexed = reg->count > 1, .index = 0 };
	const erx_device_element_t wrong = { .indexed = reg->count == 1, .index = 0 };
	const erx_device_element_t beyond = { .indexed = true, .index = reg->count };
	const bool readable = erx_device_field_read_allowed(reg, field);
	uint64_t value = 0;

	CHECK(erx_device_field_of(reg, right, field, field->mask, &value) == readable);
	CHECK(!readable || value == field->mask >> field->shift);
	CHECK(!erx_device_field_of(reg, wrong, field, field->mask, &value));
	CHECK(!erx_device_field_of(reg, beyond, field, field->mask, &value));
	if (reg->width < 64)
		CHECK(!erx_device_field_of(reg, right, field, UINT64_C(1) << reg->width, &value));
}

/* Every register and every field of the table, at each boundary of its width. */
static void
check_every_entry(const erx_device_peripheral_t *peripheral)
{
	for (uint32_t index = 0; index < peripheral->register_count; index++) {
		const erx_device_register_t *const reg = &peripheral->registers[index];
		uint64_t ignored;

		CHECK(erx_device_register_named(peripheral, reg->name) == index);
		CHECK(reg->width == 8 || reg->width == 16 || reg->width == 32 || reg->width == 64);
		CHECK((reg->writable & ~width_mask(reg)) == 0);
		CHECK(reg->offset + (uint64_t)(reg->count - 1) * reg->stride + reg->width / 8 <= peripheral->window_size);
		CHECK(erx_device_read_allowed(reg) == (reg->access != ERX_DEVICE_WRITE_ONLY));
		CHECK(!erx_device_write_allowed(reg, reg->writable) ==
		    (reg->access == ERX_DEVICE_READ_ONLY || reg->owned_by_nif));
		if (reg->writable != UINT64_MAX)
			CHECK(!erx_device_write_allowed(reg, ~reg->writable));
		CHECK(erx_device_element_offset(reg, reg->count > 1, 0, &ignored));
		CHECK(!erx_device_element_offset(reg, reg->count == 1, 0, &ignored));
		if (reg->count > 1) {
			CHECK(!erx_device_element_offset(reg, true, reg->count, &ignored));
			CHECK(!erx_device_element_offset(reg, true, UINT64_MAX, &ignored));
		}
		for (uint32_t at = 0; at < reg->field_count; at++) {
			const erx_device_field_t *const field = &peripheral->fields[reg->first_field + at];
			const uint64_t limit = field->mask >> field->shift;
			const uint64_t values[] = { 0, 1, limit, limit == UINT64_MAX ? limit : limit + 1, UINT64_MAX };

			CHECK(erx_device_field_named(peripheral, reg, field->name) == at);
			CHECK((field->mask & ~width_mask(reg)) == 0 && field->mask != 0);
			CHECK(erx_device_field_get(field, field->mask) == limit);
			CHECK(erx_device_field_read_allowed(reg, field) ==
			    (reg->access != ERX_DEVICE_WRITE_ONLY && field->access != ERX_DEVICE_WRITE_ONLY));
			for (size_t value = 0; value < sizeof(values) / sizeof(values[0]); value++)
				check_field_value(reg, field, values[value]);
			check_field_of(reg, field);
		}
		CHECK(erx_device_register_named(peripheral, "no_such_name") == peripheral->register_count);
		CHECK(erx_device_field_named(peripheral, reg, "no_such_name") == reg->field_count);
	}
}

static void
check_keys(void)
{
	const uintptr_t keys[] = { 7, 9, 11 };

	CHECK(erx_device_key_find(keys, 3, 9) == 1);
	CHECK(erx_device_key_find(keys, 3, 8) == 3);
	CHECK(erx_device_key_find(keys, 0, 7) == 0);
}

static erx_device_spec_t
spec_of(const char *name, uint64_t base)
{
	const erx_device_spec_t spec = { .peripheral = name, .peripheral_length = strlen(name), .base = base,
	    .size = WINDOW_BYTES, .line_count = 1, .lines = { 33 } };

	return (spec);
}

/* The pages a window's mapping covers: from its first page through its last, nothing past them. */
static void
check_window_pages(void)
{
	erx_device_pages_t pages;

	CHECK(erx_device_window_pages(0x9000000, 0x1000, &pages) && pages.base == 0x9000000 && pages.size == 0x1000 &&
	    pages.offset == 0);
	CHECK(erx_device_window_pages(0xa003e00, 0x200, &pages) && pages.base == 0xa003000 && pages.size == 0x1000 &&
	    pages.offset == 0xe00);
	CHECK(erx_device_window_pages(0xa003fff, 1, &pages) && pages.base == 0xa003000 && pages.size == 0x1000 &&
	    pages.offset == 0xfff);
	CHECK(erx_device_window_pages(0xa003f00, 0x200, &pages) && pages.base == 0xa003000 && pages.size == 0x2000 &&
	    pages.offset == 0xf00);
	CHECK(erx_device_window_pages(0xa003000, 0x1001, &pages) && pages.size == 0x2000);
	CHECK(!erx_device_window_pages(0xa003000, 0, &pages));
	CHECK(!erx_device_window_pages(UINT64_MAX - 0xfff, 0x200, &pages));
	CHECK(!erx_device_window_pages(0x1000, UINT64_MAX, &pages));
	CHECK(erx_device_window_pages(UINT64_MAX - 0x1fff, 0x1000, &pages) && pages.size == 0x1000);

	const erx_device_pages_t one = { .base = 0xa003000, .size = 0x1000 }, next = { .base = 0xa004000, .size = 0x1000 },
	    both = { .base = 0xa003000, .size = 0x2000 };

	CHECK(!erx_device_pages_overlap(&one, &next) && !erx_device_pages_overlap(&next, &one));
	CHECK(erx_device_pages_overlap(&one, &both) && erx_device_pages_overlap(&both, &next));
	CHECK(erx_device_pages_overlap(&one, &one));
}

/*
 * Windows smaller than a page and inside one, as QEMU virt's virtio-mmio slots are: the
 * mapping is the page that holds them, made at the first open in the page and shared by every
 * later record there, and each record's registers are read from its own window's base inside
 * that page. A window whose pages meet the mapped page without being it is refused, and so is
 * a direct line a second record names.
 */
static uint32_t
check_slot(void)
{
	const char *const name = "virtio_mmio";
	const erx_device_peripheral_t *const peripheral = erx_device_peripheral_find(name, strlen(name));
	erx_device_spec_t spec = { .peripheral = name, .peripheral_length = strlen(name), .base = 0x0a003e00,
	    .size = 0x200, .line_count = 1, .lines = { 79 } };
	uint8_t *const page = window_memory[next_window];
	const uint32_t version = 2, legacy = 1;
	uint32_t device = 99, again = 99, second = 99;
	uint64_t value = 0;

	CHECK(peripheral != NULL && peripheral->window_size == 0x200);
	bcopy(&version, page + 0xe00 + register_of(peripheral, "version")->offset, sizeof(version));
	bcopy(&legacy, page + 0xc00 + register_of(peripheral, "version")->offset, sizeof(legacy));
	CHECK(erx_device_open(&spec, NULL, NULL, &device, NULL) == ERX_OK);
	CHECK(last_physical_base == 0x0a003000 && last_physical_size == ERX_PAGE_SIZE);
	CHECK(erx_device_read(erx_device_get(device), register_of(peripheral, "version"), plain, &value) && value == 2);
	CHECK(erx_device_open(&spec, NULL, NULL, &again, NULL) == ERX_OK && again == device);

	const uint32_t made = physical_created, mapped = next_window;

	spec.base = 0x0a003c00;
	spec.lines[0] = 80;
	CHECK(erx_device_open(&spec, NULL, NULL, &second, NULL) == ERX_OK && second == device + 1);
	CHECK(physical_created == made && next_window == mapped);
	CHECK(erx_device_read(erx_device_get(second), register_of(peripheral, "version"), plain, &value) && value == 1);
	CHECK(erx_device_read(erx_device_get(device), register_of(peripheral, "version"), plain, &value) && value == 2);
	spec.base = 0x0a003a00;
	spec.lines[0] = 79;
	CHECK(erx_device_open(&spec, NULL, NULL, &again, NULL) == ERX_EBUSY);
	spec.lines[0] = 81;
	spec.base = 0x0a003d00;
	CHECK(erx_device_open(&spec, NULL, NULL, &again, NULL) == ERX_EBUSY);
	spec.base = 0x0a002f00;
	CHECK(erx_device_open(&spec, NULL, NULL, &again, NULL) == ERX_EBUSY);
	spec.base = 0x0a005e02;
	CHECK(erx_device_open(&spec, NULL, NULL, &again, NULL) == ERX_EINVAL);
	spec.base = 0x0a003e00;
	spec.size = 0x400;
	spec.lines[0] = 79;
	CHECK(erx_device_open(&spec, NULL, NULL, &again, NULL) == ERX_EBUSY);
	CHECK(physical_created == made && next_window == mapped && erx_device_get(second + 1) == NULL);
	return (second);
}

/*
 * Two records on pages of their own that name one shared line hold one IRQ object, as the
 * kernel makes only one per line. A record that calls that line direct, or a direct line of
 * another record shared, is refused before anything is made.
 */
static uint32_t
check_shared_line(const char *name)
{
	erx_device_spec_t first = spec_of(name, 0x9100000), second = spec_of(name, 0x9200000),
	    third = spec_of(name, 0x9300000);
	uint32_t a = 99, b = 99, c = 99;
	uint64_t irq_a, irq_b;

	first.lines[0] = second.lines[0] = 90;
	first.shared[0] = second.shared[0] = true;

	const uint32_t made = irq_created;

	CHECK(erx_device_open(&first, NULL, NULL, &a, NULL) == ERX_OK);
	CHECK(erx_device_open(&second, NULL, NULL, &b, NULL) == ERX_OK && b == a + 1 && irq_created == made + 1);
	CHECK(erx_device_line_irq(erx_device_get(a), 0, &irq_a) && erx_device_line_irq(erx_device_get(b), 0, &irq_b) &&
	    irq_a == irq_b);

	const uint32_t mapped = physical_created;

	third.lines[0] = 90;
	CHECK(erx_device_open(&third, NULL, NULL, &c, NULL) == ERX_EBUSY);
	third.lines[0] = 33;
	third.shared[0] = true;
	CHECK(erx_device_open(&third, NULL, NULL, &c, NULL) == ERX_EBUSY);
	third.line_count = 2;
	third.lines[0] = third.lines[1] = 91;
	third.shared[1] = true;
	CHECK(erx_device_open(&third, NULL, NULL, &c, NULL) == ERX_EINVAL);
	CHECK(physical_created == mapped && irq_created == made + 1 && erx_device_get(b + 1) == NULL);
	return (b);
}

/*
 * Which bind a line takes follows its record's mark: a driver's bind of a direct line, the
 * owner's of a shared one. A bind through the record the line is bound through moves it;
 * through any other record of the line it is busy. Records naming one line share its entry.
 */
static void
check_binds(uint32_t direct_device, uint32_t shared_device)
{
	const erx_device_t *const direct = erx_device_get(direct_device), *const shared = erx_device_get(shared_device),
	    *const sharer = erx_device_get(shared_device - 1);
	uint32_t entry, sharer_entry, direct_entry;

	CHECK(erx_device_bind_check(direct, 0, ERX_DEVICE_BINDER_DRIVER, NULL, 0) == ERX_DEVICE_BIND_OK);
	CHECK(erx_device_bind_check(direct, 0, ERX_DEVICE_BINDER_OWNER, NULL, 0) == ERX_DEVICE_BIND_DIRECT);
	CHECK(erx_device_bind_check(direct, 0, ERX_DEVICE_BINDER_DRIVER, direct, 0) == ERX_DEVICE_BIND_OK);
	CHECK(erx_device_bind_check(shared, 0, ERX_DEVICE_BINDER_DRIVER, NULL, 0) == ERX_DEVICE_BIND_SHARED);
	CHECK(erx_device_bind_check(shared, 0, ERX_DEVICE_BINDER_OWNER, NULL, 0) == ERX_DEVICE_BIND_OK);
	CHECK(erx_device_bind_check(shared, 0, ERX_DEVICE_BINDER_OWNER, shared, 0) == ERX_DEVICE_BIND_OK);
	CHECK(erx_device_bind_check(shared, 0, ERX_DEVICE_BINDER_OWNER, sharer, 0) == ERX_DEVICE_BIND_BUSY);
	CHECK(erx_device_bind_check(shared, 1, ERX_DEVICE_BINDER_OWNER, NULL, 0) == ERX_DEVICE_BIND_NO_LINE);
	CHECK(erx_device_line_entry(shared, 0, &entry) && erx_device_line_entry(sharer, 0, &sharer_entry) &&
	    erx_device_line_entry(direct, 0, &direct_entry) && !erx_device_line_entry(direct, 1, &direct_entry));
	CHECK(entry == sharer_entry && entry != direct_entry && entry < ERX_DEVICE_LINE_ENTRIES_MAX);
}

#ifndef ERX_DEVICE_FIXTURE
/*
 * Two PL011s 0x200 apart in one page, as the BCM2711's are: one physical object and one
 * mapping, and each record writes and reads back its own registers.
 */
static uint32_t
check_shared_page(void)
{
	const erx_device_peripheral_t *const uart = erx_device_peripheral_find("pl011", 5);
	const erx_device_register_t *const ibrd = register_of(uart, "ibrd");
	erx_device_spec_t first = spec_of("pl011", 0xfe201400), second = spec_of("pl011", 0xfe201600);
	const uint32_t made = physical_created, mapped = next_window;
	uint32_t a = 99, b = 99;
	uint64_t value;

	first.size = second.size = PL011_BLOCK_BYTES;
	first.lines[0] = 153;
	second.lines[0] = 154;
	CHECK(erx_device_open(&first, NULL, NULL, &a, NULL) == ERX_OK);
	CHECK(erx_device_open(&second, NULL, NULL, &b, NULL) == ERX_OK && b == a + 1);
	CHECK(physical_created == made + 1 && next_window == mapped + 1 && last_physical_base == 0xfe201000);
	CHECK(erx_device_write(erx_device_get(a), ibrd, plain, 26) && erx_device_write(erx_device_get(b), ibrd, plain, 3));
	CHECK(erx_device_read(erx_device_get(a), ibrd, plain, &value) && value == 26);
	CHECK(erx_device_read(erx_device_get(b), ibrd, plain, &value) && value == 3);
	return (b);
}

/*
 * One owned field of an SD host controller register, which holds `kept`: write/3 refuses a
 * word that sets the field, write_field/4 refuses it outright, and the register still holds
 * `kept`.
 */
static void
check_sd_owned_field(const erx_device_peripheral_t *sdhci, const erx_device_t *record, const char *reg_name,
    const char *field_name, uint64_t kept)
{
	const erx_device_register_t *const reg = register_of(sdhci, reg_name);
	const erx_device_field_t *const field = field_of(sdhci, reg, field_name);
	uint64_t value = 0;

	CHECK(!erx_device_write(record, reg, plain, kept | field->mask));
	CHECK(!erx_device_write_field(record, reg, plain, field, 1));
	/* Nor may a write clear it once set, which the pure check decides from the word read. */
	CHECK(!erx_device_owned_kept(reg, kept | field->mask, kept) && erx_device_owned_kept(reg, kept | field->mask, kept | field->mask));
	CHECK(erx_device_read(record, reg, plain, &value) && value == kept);
}

/*
 * SDHCI's owned fields (docs/design-device-dma.md, "Register ownership"): the DMA select and
 * the stop at block gap and continue requests in control0, and the ADMA2 length mode, host
 * version 4 enable and 64-bit addressing in control2. A driver's write that would change one
 * is refused, and one that keeps them as read lands, as the SD driver's power and bus width
 * writes do. The owned masks are exactly those fields.
 */
static void
check_sd_owned_fields(const erx_device_peripheral_t *sdhci, const erx_device_t *record)
{
	const erx_device_register_t *const control0 = register_of(sdhci, "control0");
	const erx_device_register_t *const control2 = register_of(sdhci, "control2");
	const erx_device_field_t *const bus_4bit = field_of(sdhci, control0, "bus_4bit");
	const erx_device_field_t *const cmd23 = field_of(sdhci, control2, "cmd23_enable");
	const char *const owned0[] = { "dma_select", "stop_at_block_gap", "continue_request" };
	const char *const owned2[] = { "adma2_length_mode", "host_v4_enable", "addressing_64bit" };
	uint64_t mask0 = 0, mask2 = 0;

	CHECK(erx_device_write(record, control0, plain, 0) && erx_device_write(record, control2, plain, 0));
	CHECK(erx_device_write_field(record, control0, plain, bus_4bit, 1));
	CHECK(erx_device_write_field(record, control2, plain, cmd23, 1));
	for (size_t at = 0; at < sizeof(owned0) / sizeof(owned0[0]); at++) {
		check_sd_owned_field(sdhci, record, "control0", owned0[at], bus_4bit->mask);
		mask0 |= field_of(sdhci, control0, owned0[at])->mask;
	}
	for (size_t at = 0; at < sizeof(owned2) / sizeof(owned2[0]); at++) {
		check_sd_owned_field(sdhci, record, "control2", owned2[at], cmd23->mask);
		mask2 |= field_of(sdhci, control2, owned2[at])->mask;
	}
	CHECK(!control0->owned_by_nif && control0->owned == mask0);
	CHECK(!control2->owned_by_nif && control2->owned == mask2);
	CHECK(erx_device_write(record, control0, plain, 0) && erx_device_write(record, control2, plain, 0));
}

/*
 * An SD command (docs/design-runtime.md, "Issuing an SD command"): write/3 refuses the owned
 * command register, command/2 writes it, and command/2 refuses a word that enables DMA, sets
 * a bit no field holds, or names a device that is not an SD host controller. Returns the
 * device opened.
 */
static uint32_t
check_sd_command(uint32_t uart)
{
	const erx_device_peripheral_t *const sdhci = erx_device_peripheral_find("sdhci", 5);
	const erx_device_register_t *const cmdtm = register_of(sdhci, "cmdtm");
	const uint64_t dma = field_of(sdhci, cmdtm, "trns_dma")->mask;
	/* CMD17 with an R1, CRC and index checks, data present and a read: from the table. */
	const uint64_t read_block = (UINT64_C(17) << field_of(sdhci, cmdtm, "cmd_index")->shift) |
	    field_of(sdhci, cmdtm, "cmd_data")->mask | field_of(sdhci, cmdtm, "trns_read")->mask |
	    field_of(sdhci, cmdtm, "trns_blk_cnt_en")->mask;
	erx_device_spec_t spec = spec_of("sdhci", 0xfe340000);
	uint32_t device = 99;
	uint64_t value = 1;

	spec.size = sdhci->window_size;
	spec.lines[0] = 158;
	CHECK(erx_device_open(&spec, NULL, NULL, &device, NULL) == ERX_OK);
	const erx_device_t *const record = erx_device_get(device);

	CHECK(cmdtm->owned_by_nif && !erx_device_write(record, cmdtm, plain, read_block));
	CHECK(erx_device_command(record, read_block));
	CHECK(erx_device_read(record, cmdtm, plain, &value) && value == read_block);
	CHECK(!erx_device_command(record, read_block | dma));
	CHECK(!erx_device_command(record, dma));
	CHECK(!erx_device_command(record, UINT64_C(1) << 32));
	CHECK(!erx_device_command(record, ~cmdtm->writable & UINT32_MAX));
	CHECK(erx_device_read(record, cmdtm, plain, &value) && value == read_block);
	CHECK(!erx_device_command(erx_device_get(uart), 0));
	CHECK(erx_device_command(record, 0));
	check_sd_owned_fields(sdhci, record);
	check_every_entry(sdhci);
	return (device);
}
#endif

/* What open refuses makes nothing visible, and a window already open is that device again. */
static uint32_t
check_open(const char *name, uint64_t block_bytes)
{
	erx_device_spec_t spec = spec_of(name, 0x9000000);
	uint32_t device = 99, again = 99;
	uintptr_t register_keys[ERX_DEVICE_REGISTERS_MAX], field_keys[ERX_DEVICE_FIELDS_MAX];
	uint64_t irq;
	const erx_device_t *record;

	for (uint32_t index = 0; index < ERX_DEVICE_REGISTERS_MAX; index++)
		register_keys[index] = KEY_BASE + index;
	for (uint32_t index = 0; index < ERX_DEVICE_FIELDS_MAX; index++)
		field_keys[index] = KEY_BASE + index;
	CHECK(erx_device_get(0) == NULL);
	spec.peripheral_length = strlen(name) - 1;
	CHECK(erx_device_open(&spec, NULL, NULL, &device, NULL) == ERX_EINVAL);
	spec = spec_of(name, 0x9000000);
	spec.size = block_bytes - 1;
	CHECK(erx_device_open(&spec, NULL, NULL, &device, NULL) == ERX_EINVAL);
	spec = spec_of(name, 0x9000000);
	spec.line_count = ERX_DEVICE_LINES_MAX + 1;
	CHECK(erx_device_open(&spec, NULL, NULL, &device, NULL) == ERX_EINVAL);

	/* No build but a hosted runtime's has a stand-in. */
	spec = spec_of(name, 0x9000000);
	spec.form = ERX_DEVICE_FORM_STAND_IN;
	CHECK(erx_device_open(&spec, NULL, NULL, &device, NULL) == ERX_ENOTSUP);

	spec = spec_of(name, 0x9000000);
	fail_physical = ERX_ENOTSUP;
	CHECK(erx_device_open(&spec, NULL, NULL, &device, NULL) == ERX_ENOTSUP);
	fail_physical = ERX_OK;
	fail_reserve = ERX_ENOMEM;
	CHECK(erx_device_open(&spec, NULL, NULL, &device, NULL) == ERX_ENOMEM && released == 0);
	fail_reserve = ERX_OK;
	/* A refused map gives its reservation back. */
	fail_map = ERX_ENOMEM;
	CHECK(erx_device_open(&spec, NULL, NULL, &device, NULL) == ERX_ENOMEM && released == 1);
	fail_map = ERX_OK;
	fail_irq = ERX_EBUSY;
	CHECK(erx_device_open(&spec, NULL, NULL, &device, NULL) == ERX_EBUSY);
	fail_irq = ERX_OK;
	CHECK(erx_device_get(0) == NULL);

	CHECK(erx_device_open(&spec, register_keys, field_keys, &device, NULL) == ERX_OK && device == 0);
	CHECK(last_physical_size == WINDOW_BYTES);
	record = erx_device_get(device);
	CHECK(record != NULL && erx_device_line_irq(record, 0, &irq) && !erx_device_line_irq(record, 1, &irq));
	const uint32_t made = irq_created;

	CHECK(erx_device_open(&spec, NULL, NULL, &again, NULL) == ERX_OK && again == device && irq_created == made);
	CHECK(erx_device_get(1) == NULL && erx_device_get(UINT64_MAX) == NULL);

	/* The same window with anything else is refused, whatever differs. */
	spec.lines[0] = 34;
	CHECK(erx_device_open(&spec, NULL, NULL, &again, NULL) == ERX_EBUSY);
	spec = spec_of(name, 0x9000000);
	spec.line_count = 0;
	CHECK(erx_device_open(&spec, NULL, NULL, &again, NULL) == ERX_EBUSY);
	spec = spec_of(name, 0x9000000);
	spec.size = WINDOW_BYTES * 2;
	CHECK(erx_device_open(&spec, NULL, NULL, &again, NULL) == ERX_EBUSY);

	uint32_t next = check_slot() + 1;

	CHECK(next == 3);
#ifndef ERX_DEVICE_FIXTURE
	next = check_shared_page() + 1;
#endif
	next = check_shared_line(name) + 1;
	check_binds(device, next - 1);
#ifndef ERX_DEVICE_FIXTURE
	next = check_sd_command(device) + 1;
#endif
	for (uint32_t base = next; base < ERX_DEVICE_MAX; base++) {
		spec = spec_of(name, 0x9000000 + UINT64_C(0x1000) * base);
		spec.lines[0] = 40 + base;
		CHECK(erx_device_open(&spec, NULL, NULL, &again, NULL) == ERX_OK && again == base);
	}
	spec = spec_of(name, 0xa000000);
	CHECK(erx_device_open(&spec, NULL, NULL, &again, NULL) == ERX_ELIMIT);

	/* A key finds its own entry, and a field only within its own register. */
	const erx_device_peripheral_t *const peripheral = erx_device_peripheral(record);

	for (uint32_t index = 0; index < peripheral->register_count; index++) {
		const erx_device_register_t *const reg = &peripheral->registers[index];

		CHECK(erx_device_register_by_key(record, KEY_BASE + index) == reg);
		for (uint32_t at = 0; at < peripheral->field_count; at++) {
			const bool own = at >= reg->first_field && at < reg->first_field + reg->field_count;

			CHECK(erx_device_field_by_key(record, reg, KEY_BASE + at) == (own ? &peripheral->fields[at] : NULL));
		}
	}
	CHECK(erx_device_register_by_key(record, KEY_BASE + peripheral->register_count) == NULL);
	return (device);
}

#ifndef ERX_DEVICE_FIXTURE
/*
 * Each virtio kind's table begins with virtio_mmio's registers, the same at the same
 * indices, so the NIF's owned indices name the same register in every kind, and the
 * kind's own configuration fields follow at their declared widths and access.
 */
static void
check_virtio_kinds(void)
{
	static const char *const kinds[] = { "virtio_blk", "virtio_net", "virtio_input" };
	const erx_device_peripheral_t *const virtio = erx_device_peripheral_find("virtio_mmio", 11);

	CHECK(virtio != NULL && erx_device_peripheral_is(virtio, "virtio_mmio"));
	CHECK(!erx_device_peripheral_is(erx_device_peripheral_find("pl011", 5), "virtio_mmio"));
	CHECK(!erx_device_peripheral_is(NULL, "virtio_mmio"));
	check_every_entry(virtio);
	for (size_t at = 0; at < sizeof(kinds) / sizeof(kinds[0]); at++) {
		const erx_device_peripheral_t *const kind = erx_device_peripheral_find(kinds[at], strlen(kinds[at]));

		CHECK(kind != NULL && erx_device_peripheral_is(kind, "virtio_mmio") && !erx_device_peripheral_is(kind, "pl011"));
		CHECK(kind->register_count > virtio->register_count && kind->window_size == virtio->window_size);
		check_every_entry(kind);
		for (uint32_t index = 0; index < virtio->register_count; index++) {
			const erx_device_register_t *const own = &kind->registers[index], *const base = &virtio->registers[index];

			CHECK(strcmp(own->name, base->name) == 0 && own->offset == base->offset && own->width == base->width &&
			    own->access == base->access && own->owned_by_nif == base->owned_by_nif);
		}
		CHECK(erx_device_register_named(kind, "status") == erx_device_register_named(virtio, "status"));
	}

	/* The input kind's select and subsel are one read-write byte each; size and the axis bounds are read-only. */
	const erx_device_peripheral_t *const input = erx_device_peripheral_find("virtio_input", 12);
	const erx_device_register_t *const select = register_of(input, "select"), *const size = register_of(input, "size");
	const erx_device_register_t *const subsel = register_of(input, "subsel"), *const abs_min = register_of(input, "abs_min");

	CHECK(select->offset == 0x100 && select->width == 8 && erx_device_write_allowed(select, 0x12));
	CHECK(!erx_device_write_allowed(select, 0x100));
	CHECK(subsel->offset == 0x101 && subsel->width == 8 && erx_device_write_allowed(subsel, 1));
	CHECK(size->offset == 0x102 && size->width == 8 && !erx_device_write_allowed(size, 0));
	CHECK(abs_min->offset == 0x108 && abs_min->width == 32 && !erx_device_write_allowed(abs_min, 0));
	CHECK(register_of(input, "status")->owned_by_nif && !erx_device_write_allowed(register_of(input, "status"), 0));
}

/*
 * RSR is read-write in the table, and any write to it clears all four errors, so no
 * field of it is written alone. The window holds a non-zero word that must survive.
 */
static void
check_rsr(const erx_device_peripheral_t *uart, const erx_device_t *device)
{
	const erx_device_register_t *const rsr = register_of(uart, "rsr");
	uint32_t *const word = (uint32_t *)(void *)&window_memory[0][0x4];

	*word = 0xf;
	CHECK(erx_device_read_allowed(rsr));
	for (uint32_t at = 0; at < rsr->field_count; at++) {
		const erx_device_field_t *const error = &uart->fields[rsr->first_field + at];

		CHECK(erx_device_field_plan(rsr, error, 0).op == ERX_DEVICE_FIELD_REFUSED);
		CHECK(erx_device_field_plan(rsr, error, 1).op == ERX_DEVICE_FIELD_REFUSED);
		CHECK(!erx_device_write_field(device, rsr, plain, error, 0));
		CHECK(erx_device_field_read_allowed(rsr, error));
	}
	CHECK(*word == 0xf);
	*word = 0;
}

/* The PL011's own rules, read from Arm DDI 0183G, through one window. */
static void
check_peripheral(const erx_device_peripheral_t *uart, const erx_device_t *device)
{
	const erx_device_register_t *const imsc = register_of(uart, "imsc"), *const dr = register_of(uart, "dr");
	const erx_device_register_t *const icr = register_of(uart, "icr"), *const fr = register_of(uart, "fr");
	const erx_device_field_t *const rxim = field_of(uart, imsc, "rxim"), *const rtim = field_of(uart, imsc, "rtim");
	erx_device_element_t element = plain;
	erx_device_field_plan_t plan;
	uint64_t word;

	CHECK(imsc->offset == 0x38 && dr->offset == 0 && fr->offset == 0x18 && icr->offset == 0x44);
	CHECK(erx_device_register_named(uart, "imsc") < uart->register_count);
	for (uint32_t index = 0; index < uart->register_count; index++)
		CHECK(!uart->registers[index].owned_by_nif);

	/* A field's update reads the word back and keeps its neighbours, at the register's own offset. */
	CHECK(erx_device_write_field(device, imsc, plain, rxim, 1) && erx_device_write_field(device, imsc, plain, rtim, 1));
	CHECK(erx_device_read(device, imsc, plain, &word) && word == ((1u << 4) | (1u << 6)));
	CHECK(*(uint32_t *)(void *)&window_memory[0][0x38] == ((1u << 4) | (1u << 6)));
	CHECK(erx_device_read_field(device, imsc, plain, rxim, &word) && word == 1);
	CHECK(!erx_device_write_field(device, imsc, plain, rxim, 2));
	element.indexed = true;
	CHECK(!erx_device_read(device, imsc, element, &word) && !erx_device_write(device, imsc, element, 0));
	CHECK(!erx_device_read_field(device, imsc, element, rxim, &word) && !erx_device_write_field(device, imsc, element, rxim, 0));

	/* Nothing refused touches the window. */
	CHECK(!erx_device_write(device, dr, plain, 0x100) && !erx_device_write(device, fr, plain, 0));
	CHECK(!erx_device_read(device, icr, plain, &word) && *(uint32_t *)(void *)&window_memory[0][0] == 0);

	/* DR pops a byte when it is read, so it is written whole, within its writable bits. */
	CHECK(erx_device_field_plan(dr, field_of(uart, dr, "data"), 65).op == ERX_DEVICE_FIELD_REFUSED);
	CHECK(erx_device_field_plan(dr, field_of(uart, dr, "oe"), 1).op == ERX_DEVICE_FIELD_REFUSED);
	CHECK(erx_device_write_allowed(dr, 65) && !erx_device_write_allowed(dr, 0x100));
	CHECK(erx_device_field_read_allowed(dr, field_of(uart, dr, "oe")));

	/* ICR clears what it is written, in one write; FR is only read. */
	plan = erx_device_field_plan(icr, field_of(uart, icr, "rtic"), 1);
	CHECK(plan.op == ERX_DEVICE_FIELD_WRITE && plan.bits == 0x40);
	CHECK(!erx_device_field_of(icr, plain, field_of(uart, icr, "rtic"), 0x40, &word));
	CHECK(erx_device_field_of(dr, plain, field_of(uart, dr, "oe"), 0x800, &word) && word == 1);
	CHECK(erx_device_field_of(dr, plain, field_of(uart, dr, "data"), 0x8ab, &word) && word == 0xab);
	CHECK(!erx_device_read_allowed(icr) && erx_device_write_allowed(icr, 0x7ff) && !erx_device_write_allowed(icr, 0x800));
	CHECK(erx_device_read_allowed(fr) && !erx_device_write_allowed(fr, 0));
	CHECK(erx_device_field_get(field_of(uart, fr, "rxfe"), 1u << 4) == 1);
	CHECK(erx_device_field_plan(fr, field_of(uart, fr, "rxfe"), 0).op == ERX_DEVICE_FIELD_REFUSED);
	check_rsr(uart, device);
}
#else
/* What the PL011 has none of. */
static void
check_peripheral(const erx_device_peripheral_t *fixture, const erx_device_t *device)
{
	const erx_device_register_t *const slot = register_of(fixture, "slot"), *const ring = register_of(fixture, "ring_base");
	const erx_device_register_t *const wide = register_of(fixture, "wide"), *const pop = register_of(fixture, "pop");
	const erx_device_register_t *const doorbell = register_of(fixture, "doorbell");
	const erx_device_register_t *const status = register_of(fixture, "status");
	const erx_device_field_t *const all = field_of(fixture, wide, "all");
	erx_device_element_t element = plain;
	erx_device_field_plan_t plan;
	uint64_t offset, word;

	/* An array by index, and nothing else. */
	CHECK(slot->count == 4 && slot->stride == 8);
	CHECK(erx_device_element_offset(slot, true, 3, &offset) && offset == 0x40 + 3 * 8);
	CHECK(!erx_device_element_offset(slot, true, 4, &offset) && !erx_device_element_offset(slot, false, 0, &offset));
	CHECK(!erx_device_element_offset(wide, true, 0, &offset));
	/* A read-only field stays out of what a write sets. */
	plan = erx_device_field_plan(slot, field_of(fixture, slot, "high"), 5);
	CHECK(plan.op == ERX_DEVICE_FIELD_UPDATE && plan.keep == 0xf && erx_device_field_apply(&plan, 0x3ff) == 0x5f);

	/* An element at its own offset. */
	element.indexed = true;
	element.index = 3;
	CHECK(erx_device_write(device, slot, element, 0x5f) && *(uint32_t *)(void *)&window_memory[0][0x58] == 0x5f);
	element.index = 4;
	CHECK(!erx_device_write(device, slot, element, 0x5f));

	/* A device address is readable, and no one writes it through this interface. */
	CHECK(ring->owned_by_nif && erx_device_read_allowed(ring));
	CHECK(!erx_device_write(device, ring, plain, 0x1000) && *(uint64_t *)(void *)&window_memory[0][0x80] == 0);
	CHECK(!erx_device_write_allowed(ring, 0x1000) && !erx_device_write_allowed(ring, 0));
	CHECK(erx_device_field_plan(ring, field_of(fixture, ring, "address"), 0x1000).op == ERX_DEVICE_FIELD_REFUSED);

	/* The full width has no undefined shift, and a 64-bit access is 64 bits. */
	CHECK(all->mask == UINT64_MAX && erx_device_field_get(all, UINT64_MAX) == UINT64_MAX);
	plan = erx_device_field_plan(wide, all, UINT64_MAX);
	CHECK(plan.op == ERX_DEVICE_FIELD_UPDATE && plan.keep == 0 && erx_device_write_allowed(wide, UINT64_MAX));
	CHECK(erx_device_write(device, wide, plain, UINT64_C(0x1122334455667788)));
	CHECK(erx_device_read(device, wide, plain, &word) && word == UINT64_C(0x1122334455667788));
	CHECK(*(uint64_t *)(void *)&window_memory[0][0x88] == UINT64_C(0x1122334455667788));

	/* No read of a word nothing should read: a read side effect, or a write-only register. */
	CHECK(erx_device_field_plan(pop, field_of(fixture, pop, "value"), 1).op == ERX_DEVICE_FIELD_REFUSED);
	CHECK(erx_device_field_plan(doorbell, field_of(fixture, doorbell, "queue"), 1).op == ERX_DEVICE_FIELD_REFUSED);
	CHECK(!erx_device_read_allowed(doorbell) && erx_device_write_allowed(doorbell, 0xff));

	/* A one-to-clear field beside a read-only one is one write of its own bits. */
	plan = erx_device_field_plan(status, field_of(fixture, status, "pending"), 0xf);
	CHECK(plan.op == ERX_DEVICE_FIELD_WRITE && plan.bits == 0xf);
	CHECK(erx_device_field_plan(status, field_of(fixture, status, "id"), 1).op == ERX_DEVICE_FIELD_REFUSED);

	/*
	 * An 8- or 16-bit register is one access of its own width: a write leaves the bytes
	 * beside it as they were, a read answers its own bytes alone, and a read-only one
	 * takes no write.
	 */
	const erx_device_register_t *const pick = register_of(fixture, "pick"), *const count = register_of(fixture, "count");
	const erx_device_register_t *const half = register_of(fixture, "half");
	uint8_t *const bytes = &window_memory[0][0x9c];

	CHECK(pick->width == 8 && count->width == 8 && half->width == 16);
	bytes[0] = 0x11;
	bytes[1] = 0x22;
	bytes[2] = 0x33;
	bytes[3] = 0x44;
	CHECK(erx_device_write(device, pick, plain, 0xa5) && bytes[0] == 0xa5 && bytes[1] == 0x22 && bytes[2] == 0x33);
	CHECK(!erx_device_write(device, pick, plain, 0x100) && bytes[0] == 0xa5);
	CHECK(erx_device_read(device, count, plain, &word) && word == 0x22);
	CHECK(!erx_device_write(device, count, plain, 0) && bytes[1] == 0x22);
	CHECK(erx_device_read(device, half, plain, &word) && word == 0x4433);
	CHECK(erx_device_write_field(device, half, plain, field_of(fixture, half, "top"), 0x94));
	CHECK(bytes[2] == 0x33 && bytes[3] == 0x94 && bytes[1] == 0x22 && window_memory[0][0xa0] == 0);
	CHECK(!erx_device_write(device, half, plain, 0x10000) && bytes[3] == 0x94);
}
#endif

#ifdef ERX_DEVICE_XHCI
/*
 * xHCI's layout (docs/design-usb.md, "Registers at offsets the controller reports"), over a
 * register file of the test's own, which no controller's specification fixes: the operational
 * registers at CAPLENGTH 0x40, four ports, the runtime registers at 0x600, the doorbells at
 * 0x800, and the extended capabilities from 0xc00, past them: legacy support, a capability of an ID no
 * cluster has, and two supported protocols, USB 2 on ports 1-2 and USB 3 on ports 3-4.
 */
#define XHCI_BYTES	WINDOW_BYTES
#define XHCI_LIST	0xc00u

static void
put8(uint8_t *file, uint64_t offset, uint8_t value)
{
	file[offset] = value;
}

static void
put32(uint8_t *file, uint64_t offset, uint32_t value)
{
	for (unsigned byte = 0; byte < 4; byte++)
		file[offset + byte] = (uint8_t)(value >> (8 * byte));
}

/* An extended capability's first word: its ID and the next entry's offset in words (Table 7-1). */
static uint32_t
entry(uint8_t id, uint8_t next, uint8_t major)
{
	return ((uint32_t)id | (uint32_t)next << 8 | (uint32_t)major << 24);
}

static void
xhci_file(uint8_t *file)
{
	memset(file, 0, XHCI_BYTES);
	put8(file, 0x00, 0x40);				/* CAPLENGTH */
	put32(file, 0x04, 4u << 24 | 8u);		/* HCSPARAMS1: four ports, eight slots */
	put32(file, 0x10, (XHCI_LIST / 4) << 16);	/* HCCPARAMS1.XECP, in words */
	put32(file, 0x14, 0x800);			/* DBOFF */
	put32(file, 0x18, 0x600);			/* RTSOFF */
	put32(file, XHCI_LIST, entry(1, 4, 0));		/* legacy support, BIOS owned */
	put8(file, XHCI_LIST + 2, 1);
	put32(file, XHCI_LIST + 0x10, entry(10, 4, 0));	/* debug, no cluster's */
	put32(file, XHCI_LIST + 0x20, entry(2, 4, 2));	/* USB 2: ports 1 and 2 */
	put32(file, XHCI_LIST + 0x28, 2u << 8 | 1u);
	put32(file, XHCI_LIST + 0x30, entry(2, 0, 3));	/* USB 3: ports 3 and 4, the list's end */
	put32(file, XHCI_LIST + 0x38, 2u << 8 | 3u);
}

/* The resolution of a layout over `file`, run as erx_device_open runs it, to its end in `step`. */
static void
resolve_run(const erx_device_peripheral_t *xhci, const uint8_t *file, uint64_t size, erx_device_layout_t *layout,
    erx_device_resolve_t *step)
{
	uint32_t reads = 0;

	erx_device_resolve_begin(xhci, size, 0, 0, layout, step);
	while (step->op == ERX_DEVICE_RESOLVE_READ) {
		uint64_t word = 0;

		CHECK(step->offset % (step->width / 8u) == 0 && step->offset + step->width / 8u <= size && ++reads <= 80);
		for (unsigned byte = 0; byte < step->width / 8u; byte++)
			word |= (uint64_t)file[step->offset + byte] << (8 * byte);
		erx_device_resolve_step(xhci, layout, step, word);
	}
}

static erx_device_resolve_op_t
resolve(const erx_device_peripheral_t *xhci, const uint8_t *file, uint64_t size, erx_device_layout_t *layout)
{
	static erx_device_resolve_t step;

	resolve_run(xhci, file, size, layout, &step);
	return (step.op);
}

/* The word the resolution read from source register `name`, which must have been read. */
static uint64_t
source_word(const erx_device_peripheral_t *xhci, const erx_device_resolve_t *step, const char *name)
{
	for (uint32_t at = 0; at < step->sources; at++) {
		if (step->source[at].reg == erx_device_register_named(xhci, name))
			return (step->source[at].value);
	}
	CHECK(false);
	return (0);
}

/*
 * Each refusal says its rule and the numbers it compared, with the words it read: the
 * doorbells past the window, the operational registers misaligned, the runtime registers over
 * the operational ones, the list's head past the window, a sixty-fifth entry, a second legacy
 * entry; and the open's own refusals, its window's map and a short window.
 */
static void
check_xhci_refusal_reasons(const erx_device_peripheral_t *xhci)
{
	static uint8_t file[XHCI_BYTES];
	static erx_device_resolve_t step;
	erx_device_layout_t layout;
	const erx_device_refusal_t *const why = &step.refusal;

	xhci_file(file);
	put32(file, 0x14, XHCI_BYTES - 0x10);
	resolve_run(xhci, file, XHCI_BYTES, &layout, &step);
	CHECK(step.op == ERX_DEVICE_RESOLVE_REFUSED && why->rule == ERX_DEVICE_REFUSAL_PAST_WINDOW);
	CHECK(why->reg == erx_device_register_named(xhci, "db") && why->index == 4 && why->offset_known &&
	    why->offset == XHCI_BYTES && why->bytes == 4);
	CHECK(step.sources == 5 && source_word(xhci, &step, "caplength") == 0x40 &&
	    source_word(xhci, &step, "dboff") == XHCI_BYTES - 0x10 && source_word(xhci, &step, "rtsoff") == 0x600 &&
	    source_word(xhci, &step, "hcsparams1") == (4u << 24 | 8u) &&
	    source_word(xhci, &step, "hccparams1") == (XHCI_LIST / 4) << 16);
	CHECK(step.entries == 4 && step.entry_read[0].offset == XHCI_LIST && step.entry_read[0].id == 1 &&
	    step.entry_read[1].offset == XHCI_LIST + 0x10 && step.entry_read[1].id == 10 &&
	    step.entry_read[3].offset == XHCI_LIST + 0x30 && step.entry_read[3].id == 2);

	xhci_file(file);
	put8(file, 0x00, 0x42);
	resolve_run(xhci, file, XHCI_BYTES, &layout, &step);
	CHECK(why->rule == ERX_DEVICE_REFUSAL_UNALIGNED && why->reg == erx_device_register_named(xhci, "usbcmd") &&
	    why->index == 0 && why->offset == 0x42 && why->bytes == 4);

	xhci_file(file);
	put32(file, 0x18, 0x40);
	resolve_run(xhci, file, XHCI_BYTES, &layout, &step);
	CHECK(why->rule == ERX_DEVICE_REFUSAL_OVERLAP);
	CHECK(why->place[0].kind == ERX_DEVICE_PLACE_CLUSTER && why->place[0].base == 0 && why->place[0].instance == 0 &&
	    why->place[0].first == 0x40);
	CHECK(why->place[1].kind == ERX_DEVICE_PLACE_CLUSTER && why->place[1].base == 1 && why->place[1].instance == 0 &&
	    why->place[1].first == 0x40 && why->place[1].end > why->place[0].first);

	/* The registers at fixed offsets against a protocol inside them. */
	xhci_file(file);
	put32(file, 0x10, (0x1c / 4) << 16);
	put32(file, 0x1c, entry(2, 0, 3));
	resolve_run(xhci, file, XHCI_BYTES, &layout, &step);
	CHECK(why->rule == ERX_DEVICE_REFUSAL_OVERLAP && why->place[0].kind == ERX_DEVICE_PLACE_FIXED &&
	    why->place[0].first == 0x1c && why->place[0].end == 0x20 && why->place[1].kind == ERX_DEVICE_PLACE_CLUSTER &&
	    why->place[1].base == 4 && why->place[1].instance == 0 && why->place[1].first == 0x1c);

	xhci_file(file);
	put32(file, 0x10, (XHCI_BYTES / 4) << 16);
	resolve_run(xhci, file, XHCI_BYTES, &layout, &step);
	CHECK(why->rule == ERX_DEVICE_REFUSAL_ENTRY_PAST_WINDOW && why->offset == XHCI_BYTES && step.entries == 0);

	xhci_file(file);
	for (uint32_t at = 0; at < ERX_DEVICE_LIST_ENTRIES_MAX + 1; at++)
		put32(file, XHCI_LIST + 4 * at, entry(10, at < ERX_DEVICE_LIST_ENTRIES_MAX ? 1 : 0, 0));
	resolve_run(xhci, file, XHCI_BYTES, &layout, &step);
	CHECK(why->rule == ERX_DEVICE_REFUSAL_LIST_TOO_LONG && step.entries == ERX_DEVICE_LIST_ENTRIES_MAX &&
	    step.entry_read[ERX_DEVICE_LIST_ENTRIES_MAX - 1].offset == XHCI_LIST + 4 * (ERX_DEVICE_LIST_ENTRIES_MAX - 1));

	xhci_file(file);
	put32(file, XHCI_LIST + 0x10, entry(1, 4, 0));
	resolve_run(xhci, file, XHCI_BYTES, &layout, &step);
	CHECK(why->rule == ERX_DEVICE_REFUSAL_TOO_MANY && why->base == 3 && step.entries == 2 &&
	    step.entry_read[1].offset == XHCI_LIST + 0x10 && step.entry_read[1].id == 1);
}

static uint64_t
offset_of(const erx_device_peripheral_t *xhci, const erx_device_layout_t *layout, const char *name, bool indexed,
    uint64_t index)
{
	uint64_t offset = UINT64_MAX;

	CHECK(erx_device_layout_offset(xhci, layout, register_of(xhci, name), indexed, index, &offset));
	return (offset);
}

/*
 * The VL805's layout, as the Raspberry Pi 4's controller reported it at open: CAPLENGTH 0x20,
 * HCSPARAMS1 0x05000420 (5 ports, 4 interrupters, 32 slots), HCCPARAMS1 0x002841eb (the list at
 * 0xa0), DBOFF 0x100, RTSOFF 0x200, and the list's entries at 0xa0 (legacy support), 0xb0 and
 * 0xd0 (supported protocols) and 0x300 (ID 10). The doorbells, the runtime registers and the
 * list lie between the operational registers, which end with CONFIG at op + 0x38, and the port
 * registers at op + 0x400 (xhcireg.h:113-117), and meet no register there. The protocols' words past
 * their first are the test's own.
 */
static void
vl805_file(uint8_t *file)
{
	memset(file, 0, XHCI_BYTES);
	put8(file, 0x00, 0x20);			/* CAPLENGTH */
	put32(file, 0x04, 0x05000420);		/* HCSPARAMS1 */
	put32(file, 0x10, 0x002841eb);		/* HCCPARAMS1 */
	put32(file, 0x14, 0x100);		/* DBOFF */
	put32(file, 0x18, 0x200);		/* RTSOFF */
	put32(file, 0xa0, entry(1, 4, 0));	/* legacy support */
	put32(file, 0xb0, entry(2, 8, 2));	/* USB 2: port 1 */
	put32(file, 0xb8, 1u << 8 | 1u);
	put32(file, 0xd0, entry(2, (0x300 - 0xd0) / 4, 3));	/* USB 3: ports 2 to 5 */
	put32(file, 0xd8, 4u << 8 | 2u);
	put32(file, 0x300, entry(10, 0, 0));	/* the list's end */
}

/*
 * The VL805's layout opens, with MaxSlots + 1 doorbells; and a port register set the runtime
 * registers do meet, the same controller with RTSOFF 0x440, is still an overlap, named by the
 * two registers' own spans.
 */
static void
check_xhci_vl805(const erx_device_peripheral_t *xhci)
{
	static uint8_t file[XHCI_BYTES];
	static erx_device_resolve_t step;
	erx_device_layout_t layout;
	const erx_device_refusal_t *const why = &step.refusal;
	uint64_t offset;

	vl805_file(file);
	resolve_run(xhci, file, XHCI_BYTES, &layout, &step);
	CHECK(step.op == ERX_DEVICE_RESOLVE_DONE);
	CHECK(step.entries == 4 && step.entry_read[3].offset == 0x300 && step.entry_read[3].id == 10);
	CHECK(layout.elements[erx_device_register_named(xhci, "db")] == 33);
	CHECK(layout.elements[erx_device_register_named(xhci, "portsc")] == 5);
	CHECK(layout.elements[erx_device_register_named(xhci, "revision")] == 2);
	CHECK(offset_of(xhci, &layout, "usbcmd", false, 0) == 0x20 && offset_of(xhci, &layout, "config", false, 0) == 0x58);
	CHECK(offset_of(xhci, &layout, "portsc", true, 4) == 0x20 + 0x400 + 4 * 0x10);
	CHECK(offset_of(xhci, &layout, "db", true, 32) == 0x100 + 32 * 4);
	CHECK(!erx_device_layout_offset(xhci, &layout, register_of(xhci, "db"), true, 33, &offset));
	CHECK(offset_of(xhci, &layout, "mfindex", false, 0) == 0x200 && offset_of(xhci, &layout, "iman", false, 0) == 0x220);
	CHECK(offset_of(xhci, &layout, "bios_owned", false, 0) == 0xa2);
	CHECK(offset_of(xhci, &layout, "revision", true, 1) == 0xd0 && offset_of(xhci, &layout, "ports", true, 1) == 0xd8);

	vl805_file(file);
	put32(file, 0x18, 0x440);
	resolve_run(xhci, file, XHCI_BYTES, &layout, &step);
	CHECK(step.op == ERX_DEVICE_RESOLVE_REFUSED && why->rule == ERX_DEVICE_REFUSAL_OVERLAP);
	CHECK(why->place[0].kind == ERX_DEVICE_PLACE_CLUSTER && why->place[0].base == 0 && why->place[0].instance == 0 &&
	    why->place[0].first == 0x420 && why->place[0].end == 0x464);
	CHECK(why->place[1].kind == ERX_DEVICE_PLACE_CLUSTER && why->place[1].base == 1 && why->place[1].instance == 0 &&
	    why->place[1].first == 0x440 && why->place[1].end == 0x444);
}

/* Every name resolves where the register file puts it, and no element past what the controller has. */
static void
check_xhci_layout(const erx_device_peripheral_t *xhci)
{
	static uint8_t file[XHCI_BYTES];
	erx_device_layout_t layout;
	uint64_t offset;

	xhci_file(file);
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_DONE);
	CHECK(offset_of(xhci, &layout, "hccparams1", false, 0) == 0x10);
	CHECK(offset_of(xhci, &layout, "usbcmd", false, 0) == 0x40 && offset_of(xhci, &layout, "config", false, 0) == 0x78);
	CHECK(offset_of(xhci, &layout, "portsc", true, 3) == 0x40 + 0x400 + 3 * 0x10);
	CHECK(offset_of(xhci, &layout, "iman", false, 0) == 0x620 && offset_of(xhci, &layout, "db", true, 8) == 0x800 + 8 * 4);
	CHECK(offset_of(xhci, &layout, "bios_owned", false, 0) == XHCI_LIST + 2);
	CHECK(offset_of(xhci, &layout, "os_owned", false, 0) == XHCI_LIST + 3);
	CHECK(offset_of(xhci, &layout, "revision", true, 0) == XHCI_LIST + 0x20);
	CHECK(offset_of(xhci, &layout, "ports", true, 1) == XHCI_LIST + 0x38);
	CHECK(layout.elements[erx_device_register_named(xhci, "portsc")] == 4);
	CHECK(layout.elements[erx_device_register_named(xhci, "revision")] == 2);
	/* A port past the count, a doorbell past MaxSlots, a protocol past those found, and an array named as a register, each refused. */
	CHECK(!erx_device_layout_offset(xhci, &layout, register_of(xhci, "portsc"), true, 4, &offset));
	CHECK(!erx_device_layout_offset(xhci, &layout, register_of(xhci, "db"), true, 9, &offset));
	CHECK(!erx_device_layout_offset(xhci, &layout, register_of(xhci, "revision"), true, 2, &offset));
	CHECK(!erx_device_layout_offset(xhci, &layout, register_of(xhci, "revision"), false, 0, &offset));

	/* Without the legacy entry its registers are unreachable; the list's end at a zero next pointer. */
	xhci_file(file);
	put32(file, 0x10, ((XHCI_LIST + 0x20) / 4) << 16);
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_DONE);
	CHECK(!erx_device_layout_offset(xhci, &layout, register_of(xhci, "bios_owned"), false, 0, &offset));
	CHECK(layout.elements[erx_device_register_named(xhci, "revision")] == 2);
	/* No list at all: no capability, and the rest as before. */
	put32(file, 0x10, 0);
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_DONE);
	CHECK(layout.elements[erx_device_register_named(xhci, "revision")] == 0);
}

/* Each layout the window cannot hold, refused. */
static void
check_xhci_refusals(const erx_device_peripheral_t *xhci)
{
	static uint8_t file[XHCI_BYTES];
	erx_device_layout_t layout;

	/* Clusters past the window: the doorbells, the runtime registers, the operational ones misaligned. */
	xhci_file(file);
	put32(file, 0x14, XHCI_BYTES - 0x10);
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	xhci_file(file);
	put32(file, 0x18, XHCI_BYTES - 0x20);
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	xhci_file(file);
	put8(file, 0x00, 0x42);
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	/*
	 * Clusters over one another, or over the fixed registers: the runtime registers over the
	 * operational ones, the legacy capability's semaphores over USBCMD's top bytes, a protocol
	 * inside the capability registers. Each would let a register a driver writes stand where one the NIF
	 * owns is.
	 */
	xhci_file(file);
	put32(file, 0x18, 0x40);
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	xhci_file(file);
	put32(file, 0x10, (0x40 / 4) << 16);
	put32(file, 0x40, entry(1, 0, 0));
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	xhci_file(file);
	put32(file, 0x10, (0x1c / 4) << 16);
	put32(file, 0x1c, entry(2, 0, 3));
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	/* More ports than the window holds; fewer fit. */
	xhci_file(file);
	put32(file, 0x04, 255u << 24);
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	/* The list's head, and an entry's next, past the window; a capability's registers past it. */
	xhci_file(file);
	put32(file, 0x10, (XHCI_BYTES / 4) << 16);
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	xhci_file(file);
	put32(file, 0x10, ((XHCI_BYTES - 0x10) / 4) << 16);
	put32(file, XHCI_BYTES - 0x10, entry(10, 0xff, 0));
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	xhci_file(file);
	put32(file, 0x10, ((XHCI_BYTES - 4) / 4) << 16);
	put32(file, XHCI_BYTES - 4, entry(2, 0, 3));
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	/* A word of all ones, a function gone from the bus, steps forward until it leaves the window. */
	xhci_file(file);
	memset(file + XHCI_LIST, 0xff, XHCI_BYTES - XHCI_LIST);
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	/* A second legacy entry, and a ninth protocol, are more than their clusters bind. */
	xhci_file(file);
	put32(file, XHCI_LIST + 0x10, entry(1, 4, 0));
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	xhci_file(file);
	for (uint32_t at = 0; at < 9; at++)
		put32(file, XHCI_LIST + 0x10 * at, entry(2, at < 8 ? 4 : 0, 2));
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	put32(file, XHCI_LIST + 0x70, entry(2, 0, 2));
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_DONE);
	/* Sixty-four entries are followed; a sixty-fifth is refused. */
	xhci_file(file);
	for (uint32_t at = 0; at < ERX_DEVICE_LIST_ENTRIES_MAX + 1; at++)
		put32(file, XHCI_LIST + 4 * at, entry(10, at < ERX_DEVICE_LIST_ENTRIES_MAX ? 1 : 0, 0));
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_REFUSED);
	put32(file, XHCI_LIST + 4 * (ERX_DEVICE_LIST_ENTRIES_MAX - 1), entry(10, 0, 0));
	CHECK(resolve(xhci, file, XHCI_BYTES, &layout) == ERX_DEVICE_RESOLVE_DONE);
}

/* A record over the register file: its accesses by the layout, the owned fields kept, the elements it reports. */
static void
check_xhci_record(const erx_device_peripheral_t *xhci)
{
	const erx_device_spec_t spec = spec_of("xhci", 0x9000000);
	erx_device_spec_t bare = spec_of("xhci", 0x9001000), far = spec_of("xhci", 0x9002000);
	const erx_device_register_t *const usbcmd = register_of(xhci, "usbcmd"), *const iman = register_of(xhci, "iman");
	const erx_device_register_t *const portsc = register_of(xhci, "portsc"), *const revision = register_of(xhci, "revision");
	const erx_device_register_t *const bios = register_of(xhci, "bios_owned"), *const os = register_of(xhci, "os_owned");
	const erx_device_element_t port3 = { .indexed = true, .index = 3 }, port4 = { .indexed = true, .index = 4 };
	const erx_device_element_t second = { .indexed = true, .index = 1 }, third = { .indexed = true, .index = 2 };
	uint8_t *const file = window_memory[next_window];
	const erx_device_t *record;
	uint32_t device;
	uint64_t word;

	/* Each record its own line, as two devices of the domain have. */
	bare.lines[0] = 34;
	far.lines[0] = 35;
	xhci_file(file);
	put32(file, 0x40, 1);			/* USBCMD.RS */
	put32(file, 0x620, 3);			/* IMAN: IP and IE */
	put32(file, 0x40 + 0x400 + 3 * 0x10, 1u << 9 | 1u << 17);	/* port 4: PP and CSC */
	CHECK(erx_device_open(&spec, NULL, NULL, &device, NULL) == ERX_OK && (record = erx_device_get(device)) != NULL);
	CHECK(erx_device_elements(record, portsc) == 4 && erx_device_elements(record, revision) == 2);
	CHECK(erx_device_elements(record, bios) == 1 && erx_device_elements(record, usbcmd) == 1);
	CHECK(erx_device_read(record, revision, second, &word) && word == entry(2, 0, 3));
	CHECK(!erx_device_read(record, revision, third, &word) && !erx_device_read(record, portsc, port4, &word));
	CHECK(erx_device_read_field(record, bios, plain, field_of(xhci, bios, "owned"), &word) && word == 1);
	CHECK(erx_device_write(record, os, plain, 1) && file[XHCI_LIST + 3] == 1 && file[XHCI_LIST + 2] == 1);

	/* USBCMD's owned fields go back as read, and the acting ones as 0: R/S stays, no reset, no save. */
	CHECK(erx_device_write(record, usbcmd, plain, 1u | 1u << 10) && file[0x41] == 0x04);
	CHECK(!erx_device_write(record, usbcmd, plain, 0) && !erx_device_write(record, usbcmd, plain, 1u | 1u << 1));
	CHECK(!erx_device_write(record, usbcmd, plain, 1u | 1u << 7) && !erx_device_write(record, usbcmd, plain, 1u | 1u << 8));
	CHECK(!erx_device_write_field(record, usbcmd, plain, field_of(xhci, usbcmd, "rs"), 1));
	CHECK(file[0x40] == 1 && file[0x41] == 0x04);
	/* IMAN's pending bit is cleared with IE as read, never alone, which would close the interrupter. */
	CHECK(!erx_device_write(record, iman, plain, 1) && !erx_device_write_field(record, iman, plain, field_of(xhci, iman, "ip"), 1));
	CHECK(file[0x620] == 3 && erx_device_write(record, iman, plain, 3));
	/* A port's change bit alone would write PP 0, which powers the port off. */
	CHECK(!erx_device_write_field(record, portsc, port3, field_of(xhci, portsc, "csc"), 1));
	CHECK(erx_device_read(record, portsc, port3, &word) && (word & (1u << 9)) != 0);

	/* A controller without the legacy capability: its semaphores are no names of the record. */
	uint8_t *const other = window_memory[next_window];

	xhci_file(other);
	put32(other, 0x10, ((XHCI_LIST + 0x20) / 4) << 16);
	CHECK(erx_device_open(&bare, NULL, NULL, &device, NULL) == ERX_OK && (record = erx_device_get(device)) != NULL);
	CHECK(erx_device_elements(record, bios) == 0 && !erx_device_read(record, bios, plain, &word));
	CHECK(!erx_device_write(record, os, plain, 1) && other[XHCI_LIST + 3] == 0);

	/* A record whose doorbells lie past its window is refused. */
	xhci_file(window_memory[next_window]);
	put32(window_memory[next_window], 0x14, XHCI_BYTES - 0x10);
	CHECK(erx_device_open(&far, NULL, NULL, &device, NULL) == ERX_EINVAL && erx_device_get(2) == NULL);
}

/*
 * An open's failure names its step: the window's map, the layout's refusal with the machine
 * at its end, and a window shorter than the peripheral's; a caller that passes no failure
 * gets the status alone.
 */
static void
check_xhci_open_failures(void)
{
	erx_device_spec_t spec = spec_of("xhci", 0x9008000), short_spec = spec_of("xhci", 0x9009000);
	erx_device_open_failure_t failure;
	uint32_t device;

	spec.lines[0] = 36;
	fail_map = ERX_ENOMEM;
	CHECK(erx_device_open(&spec, NULL, NULL, &device, &failure) == ERX_ENOMEM &&
	    failure.step == ERX_DEVICE_OPEN_MAP_WINDOW);
	fail_map = ERX_OK;
	xhci_file(window_memory[next_window]);
	put32(window_memory[next_window], 0x14, XHCI_BYTES - 0x10);
	CHECK(erx_device_open(&spec, NULL, NULL, &device, &failure) == ERX_EINVAL && failure.step == ERX_DEVICE_OPEN_LAYOUT &&
	    failure.layout.refusal.rule == ERX_DEVICE_REFUSAL_PAST_WINDOW && failure.layout.refusal.offset == XHCI_BYTES &&
	    failure.layout.sources == 5 && failure.layout.entries == 4);
	CHECK(erx_device_open(&spec, NULL, NULL, &device, NULL) == ERX_EINVAL);
	short_spec.size = 0x10;
	short_spec.lines[0] = 37;
	CHECK(erx_device_open(&short_spec, NULL, NULL, &device, &failure) == ERX_EINVAL &&
	    failure.step == ERX_DEVICE_OPEN_SPEC);
}

static void
check_xhci(void)
{
	const erx_device_peripheral_t *const xhci = erx_device_peripheral_find("xhci", 4);

	CHECK(xhci != NULL && xhci->listed);
	check_xhci_layout(xhci);
	check_xhci_refusals(xhci);
	check_xhci_refusal_reasons(xhci);
	check_xhci_vl805(xhci);
	check_xhci_record(xhci);
	check_xhci_open_failures();
}
#endif

/*
 * The ECAM window's configuration space (hw/svd/pci_ecam/pci_ecam.svd): one block of 4 KiB per
 * routing ID, (bus - first) << 8 | device << 3 | function, so a function's byte at offset R is at
 * (bus - first) << 20 | device << 15 | function << 12 | R; an offset past the block, a width or
 * offset the access does not take, and a block past the window, a bus the window does not
 * cover, are each refused.
 */
#ifdef ERX_DEVICE_ECAM
#define ECAM_BUS_BYTES	0x100000u

static uint64_t
ecam_at(const erx_device_space_t *space, uint64_t size, uint64_t routing, uint64_t offset, uint64_t width)
{
	uint64_t at = UINT64_MAX;

	CHECK(erx_device_space_offset(space, size, true, routing, offset, width, &at));
	return (at);
}

static void
check_ecam(void)
{
	const erx_device_peripheral_t *const ecam = erx_device_peripheral_find("pci_ecam", 8);
	const uint64_t sixteen = 16u * ECAM_BUS_BYTES;
	const erx_device_space_t *space;
	uint64_t at;

	CHECK(ecam != NULL && ecam->register_count == 0 && ecam->space_count == 1 && ecam->window_size == ECAM_BUS_BYTES);
	space = erx_device_space_named(ecam, "function", 8);
	CHECK(space != NULL && space->offset == 0 && space->size == 4096 && space->count == 65536);
	CHECK(erx_device_space_named(ecam, "functio", 7) == NULL && erx_device_space_named(ecam, "functions", 9) == NULL);
	CHECK(erx_device_space_blocks(space, ECAM_BUS_BYTES) == 256 && erx_device_space_blocks(space, sixteen) == 4096);
	CHECK(erx_device_space_blocks(space, 256u * ECAM_BUS_BYTES) == 65536 && erx_device_space_blocks(space, 1u << 30) == 65536);
	CHECK(erx_device_space_blocks(space, 4095) == 0 && erx_device_space_blocks(space, ECAM_BUS_BYTES - 1) == 255);
	/* Bus 2, device 3, function 4 of a bridge whose first bus is 0. */
	CHECK(ecam_at(space, sixteen, 2u << 8 | 3u << 3 | 4u, 0, 4) == (2u << 20 | 3u << 15 | 4u << 12));
	CHECK(ecam_at(space, sixteen, 0x0108, 0x3c, 1) == 0x108000 + 0x3c);
	CHECK(ecam_at(space, sixteen, 0x0108, 0x0e, 2) == 0x108000 + 0x0e);
	CHECK(ecam_at(space, sixteen, 0, 4095, 1) == 4095 && ecam_at(space, sixteen, 0, 4092, 4) == 4092);
	CHECK(ecam_at(space, sixteen, 4095, 4092, 4) == sixteen - 4);
	/* An offset past the function's 4 KiB, or an access that reaches past it. */
	CHECK(!erx_device_space_offset(space, sixteen, true, 0, 4096, 1, &at));
	CHECK(!erx_device_space_offset(space, sixteen, true, 0, 4096, 4, &at));
	CHECK(!erx_device_space_offset(space, sixteen, true, 0, UINT64_MAX, 1, &at));
	CHECK(!erx_device_space_offset(space, sixteen, true, 0, UINT64_MAX - 3, 4, &at));
	/* A bus past the window: the 16-bus window's bus 16, and the 1-bus window's bus 1. */
	CHECK(!erx_device_space_offset(space, sixteen, true, 16u << 8, 0, 4, &at));
	CHECK(!erx_device_space_offset(space, ECAM_BUS_BYTES, true, 1u << 8, 0, 4, &at));
	CHECK(!erx_device_space_offset(space, 256u * ECAM_BUS_BYTES, true, 65536, 0, 4, &at));
	CHECK(!erx_device_space_offset(space, 1u << 30, true, UINT64_MAX, 0, 4, &at));
	/* Widths the access does not take, offsets not a multiple of the width, and the array unindexed. */
	CHECK(!erx_device_space_offset(space, sixteen, true, 0, 0, 0, &at) && !erx_device_space_offset(space, sixteen, true, 0, 0, 3, &at));
	CHECK(!erx_device_space_offset(space, sixteen, true, 0, 0, 8, &at) && !erx_device_space_offset(space, sixteen, true, 0, 2, 4, &at));
	CHECK(!erx_device_space_offset(space, sixteen, true, 0, 1, 2, &at) && !erx_device_space_offset(space, sixteen, false, 0, 0, 4, &at));
	/* A window that cannot be aligned for 32-bit accesses is refused at open. */
	CHECK(erx_device_base_aligned(ecam, 0x3f000000) && !erx_device_base_aligned(ecam, 0x3f000002));
}
#endif

int
main(void)
{
#ifdef ERX_DEVICE_ECAM
	check_ecam();
	printf("erx_device ecam done\n");
	return (0);
#endif
#ifdef ERX_DEVICE_XHCI
	check_xhci();
	printf("erx_device xhci done\n");
	return (0);
#endif
#ifdef ERX_DEVICE_FIXTURE
	const char *const name = "fixture";
	const uint64_t block_bytes = WINDOW_BYTES;
#else
	const char *const name = "pl011";
	const uint64_t block_bytes = PL011_BLOCK_BYTES;
#endif
	const erx_device_peripheral_t *const peripheral = erx_device_peripheral_find(name, strlen(name));
	uint32_t device;

	CHECK(peripheral != NULL && peripheral->register_count <= ERX_DEVICE_REGISTERS_MAX &&
	    peripheral->field_count <= ERX_DEVICE_FIELDS_MAX && peripheral->window_size == block_bytes);
	CHECK(erx_device_peripheral_find(name, strlen(name) - 1) == NULL);
	CHECK(erx_device_peripheral_find("", 0) == NULL);
	CHECK(erx_device_peripheral_find("no_such_peripheral", 18) == NULL);
	check_keys();
	check_window_pages();
#ifndef ERX_DEVICE_FIXTURE
	check_virtio_kinds();
#endif
	check_every_entry(peripheral);
	device = check_open(name, block_bytes);
	check_peripheral(peripheral, erx_device_get(device));
	printf("erx_device %s done\n", name);
	return (0);
}
