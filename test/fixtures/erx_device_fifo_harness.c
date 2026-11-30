/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * FIFO runs over the hosted window (test/host/erx_device_queue_test.rb; docs/design-runtime.md,
 * "FIFO runs"): an SD host controller opened as the hosted stand-in, whose register accesses
 * come here through the access functions test/fixtures/device_model gives erx_device.c, so
 * every access is counted and logged. A run makes exactly its count of accesses of the
 * register's width at the register's offset, in order, its bytes little-endian at that width;
 * a write run waits once, after its last store; and a count of 0 or 513, a binary that is not a
 * whole number of accesses, an owned or read-only register, a register with an owned field, a
 * word with a bit the register does not let a write set, a read of a write-only register, an
 * array index past its count, an append past 64 KiB and a read given no room are refused before
 * any access.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "liberx/backend/api.h"
#include "otp/erts/emulator/nifs/erxos/erx_device.h"
#include "test/fixtures/erx_dma_arch_counting.h"

#define CHECK(condition)							\
	do {									\
		if (!(condition)) {						\
			printf("FAILED %s:%d: %s\n", __FILE__, __LINE__, #condition); \
			exit(1);						\
		}								\
	} while (0)

#define LOG_MAX		(ERX_DEVICE_FIFO_ACCESSES_MAX + 8u)
#define PORT_WORD(n)	(UINT32_C(0x11223344) + (uint32_t)(n) * UINT32_C(0x01010101))

static const erx_device_element_t plain = { .indexed = false };

/* Every access the NIF made, in order: its offset and, for a store, its word. */
typedef struct access {
	bool		store;
	uint64_t	offset;
	uint32_t	value;
} access_t;

static access_t log_entries[LOG_MAX];
static uint32_t accesses;
/* The data port's offset, which answers each load with the port's next word. */
static uint64_t port_offset = UINT64_MAX;
static uint32_t port_loads;

static void
logged(bool store, uint64_t offset, uint32_t value)
{
	CHECK(accesses < LOG_MAX);
	log_entries[accesses++] = (access_t){ .store = store, .offset = offset, .value = value };
}

/* The stand-in's window is plain memory, as the device model has it; only 32-bit registers here. */
uint32_t
erx_device_access_load32(volatile uint8_t *at, uint64_t offset)
{
	logged(false, offset, 0);
	if (offset == port_offset)
		return (PORT_WORD(port_loads++));
	return (*(volatile uint32_t *)(void *)(at + offset));
}

void
erx_device_access_store32(volatile uint8_t *at, uint64_t offset, uint32_t value)
{
	logged(true, offset, value);
	*(volatile uint32_t *)(void *)(at + offset) = value;
}

uint8_t
erx_device_access_load8(volatile uint8_t *at, uint64_t offset)
{
	(void)at;
	(void)offset;
	CHECK(false);
	return (0);
}

void
erx_device_access_store8(volatile uint8_t *at, uint64_t offset, uint8_t value)
{
	(void)at;
	(void)offset;
	(void)value;
	CHECK(false);
}

uint16_t
erx_device_access_load16(volatile uint8_t *at, uint64_t offset)
{
	(void)at;
	(void)offset;
	CHECK(false);
	return (0);
}

void
erx_device_access_store16(volatile uint8_t *at, uint64_t offset, uint16_t value)
{
	(void)at;
	(void)offset;
	(void)value;
	CHECK(false);
}

uint64_t
erx_device_access_load64(volatile uint8_t *at, uint64_t offset)
{
	(void)at;
	(void)offset;
	CHECK(false);
	return (0);
}

void
erx_device_access_store64(volatile uint8_t *at, uint64_t offset, uint64_t value)
{
	(void)at;
	(void)offset;
	(void)value;
	CHECK(false);
}

/* A stand-in maps nothing and takes no line, so the kernel calls below are never made. */
int
erx_mem_create_physical(uint64_t budget, uint64_t resource, uint64_t base, uint64_t size, uint32_t attr, uint64_t *mem)
{
	(void)budget, (void)resource, (void)base, (void)size, (void)attr, (void)mem;
	CHECK(false);
	return (ERX_ENOTSUP);
}

int
erx_mem_dma_addr(uint64_t mem, uint64_t offset, uint64_t *addr)
{
	(void)mem, (void)offset, (void)addr;
	CHECK(false);
	return (ERX_ENOTSUP);
}

int
erx_vm_reserve(uint64_t space, uint64_t addr, uint64_t size, uint32_t flags, uint64_t *reserved)
{
	(void)space, (void)addr, (void)size, (void)flags, (void)reserved;
	CHECK(false);
	return (ERX_ENOTSUP);
}

int
erx_vm_map(uint64_t space, uint64_t addr, uint64_t size, uint64_t mem, uint64_t offset, uint32_t prot)
{
	(void)space, (void)addr, (void)size, (void)mem, (void)offset, (void)prot;
	CHECK(false);
	return (ERX_ENOTSUP);
}

int
erx_vm_release(uint64_t space, uint64_t addr, uint64_t size)
{
	(void)space, (void)addr, (void)size;
	CHECK(false);
	return (ERX_ENOTSUP);
}

int
erx_irq_create(uint64_t budget, uint64_t resource, uint32_t kind, uint64_t selector, uint64_t *irq,
    erx_msi_message_t *message)
{
	(void)budget, (void)resource, (void)kind, (void)selector, (void)irq, (void)message;
	CHECK(false);
	return (ERX_ENOTSUP);
}

/* The room a read run is given: what it asked for, and none when `room_refused` is set. */
static uint8_t room_bytes[ERX_DEVICE_FIFO_ACCESSES_MAX * 4u];
static size_t room_asked;
static uint32_t room_calls;
static bool room_refused;

static uint8_t *
room(void *context, size_t bytes)
{
	CHECK(context == &room_calls);
	room_calls++;
	room_asked = bytes;
	return (room_refused || bytes > sizeof(room_bytes) ? NULL : room_bytes);
}

static const erx_device_register_t *
register_of(const erx_device_peripheral_t *peripheral, const char *name)
{
	const uint32_t found = erx_device_register_named(peripheral, name);

	CHECK(found < peripheral->register_count);
	return (&peripheral->registers[found]);
}

static void
forget(void)
{
	accesses = 0;
	room_calls = 0;
	room_asked = 0;
	room_refused = false;
	erx_dma_store_waits = 0;
}

/* A read run of `count` accesses of `data`, which must make exactly them, in order. */
static void
check_read_run(const erx_device_t *device, const erx_device_register_t *data, uint32_t count)
{
	const uint32_t first = port_loads;

	forget();
	CHECK(erx_device_read_fifo(device, data, plain, count, ERX_DEVICE_FIFO_ACC_MAX, room, &room_calls));
	CHECK(room_calls == 1 && room_asked == (size_t)count * 4u);
	CHECK(accesses == count && port_loads - first == count);
	for (uint32_t n = 0; n < count; n++) {
		const uint32_t word = PORT_WORD(first + n);

		CHECK(!log_entries[n].store && log_entries[n].offset == data->offset);
		CHECK(room_bytes[4 * n] == (uint8_t)word && room_bytes[4 * n + 1] == (uint8_t)(word >> 8) &&
		    room_bytes[4 * n + 2] == (uint8_t)(word >> 16) && room_bytes[4 * n + 3] == (uint8_t)(word >> 24));
	}
	CHECK(erx_dma_store_waits == 0);
}

/* A write run of `count` words of `data`, which must make exactly their stores, then one wait. */
static void
check_write_run(const erx_device_t *device, const erx_device_register_t *data, uint32_t count)
{
	static uint8_t bytes[ERX_DEVICE_FIFO_ACCESSES_MAX * 4u];

	for (uint32_t n = 0; n < sizeof(bytes); n++)
		bytes[n] = (uint8_t)(n * 7u + 3u);
	forget();
	CHECK(erx_device_write_fifo(device, data, plain, bytes, (size_t)count * 4u));
	CHECK(accesses == count && erx_dma_store_waits == 1);
	for (uint32_t n = 0; n < count; n++)
		CHECK(log_entries[n].store && log_entries[n].offset == data->offset &&
		    log_entries[n].value == ((uint32_t)bytes[4 * n] | (uint32_t)bytes[4 * n + 1] << 8 |
		    (uint32_t)bytes[4 * n + 2] << 16 | (uint32_t)bytes[4 * n + 3] << 24));
}

/* What every refusal must leave: no access, no wait, and for a read no room asked. */
static void
check_untouched(void)
{
	CHECK(accesses == 0 && erx_dma_store_waits == 0 && room_calls == 0);
}

static void
check_refusals(const erx_device_t *device, const erx_device_peripheral_t *sdhci)
{
	static const uint8_t bytes[(ERX_DEVICE_FIFO_ACCESSES_MAX + 1u) * 4u];
	const erx_device_register_t *const data = register_of(sdhci, "data");
	const erx_device_register_t *const cmdtm = register_of(sdhci, "cmdtm");
	const erx_device_register_t *const present = register_of(sdhci, "present");

	forget();
	CHECK(!erx_device_read_fifo(device, data, plain, 0, 0, room, &room_calls));
	CHECK(!erx_device_read_fifo(device, data, plain, ERX_DEVICE_FIFO_ACCESSES_MAX + 1u, 0, room, &room_calls));
	CHECK(!erx_device_read_fifo(device, data, plain, UINT64_MAX, 0, room, &room_calls));
	CHECK(!erx_device_read_fifo(device, data, plain, 128, ERX_DEVICE_FIFO_ACC_MAX + 1u, room, &room_calls));
	CHECK(!erx_device_read_fifo(device, data, (erx_device_element_t){ .indexed = true, .index = 0 }, 128, 0, room,
	    &room_calls));
	check_untouched();

	CHECK(!erx_device_write_fifo(device, data, plain, bytes, 0));
	CHECK(!erx_device_write_fifo(device, data, plain, bytes, 6));
	CHECK(!erx_device_write_fifo(device, data, plain, bytes, sizeof(bytes)));
	CHECK(cmdtm->owned_by_nif && !erx_device_write_fifo(device, cmdtm, plain, bytes, 4));
	CHECK(present->access == ERX_DEVICE_READ_ONLY && !erx_device_write_fifo(device, present, plain, bytes, 4));
	check_untouched();

	/* A read given no room consumes no word of the port. */
	room_refused = true;
	CHECK(!erx_device_read_fifo(device, data, plain, 128, 0, room, &room_calls));
	CHECK(room_calls == 1 && accesses == 0);
}

/* A word with a bit the register does not let a write set refuses the whole run, before its first store. */
static void
check_unwritable_bits(const erx_device_t *device, const erx_device_peripheral_t *sdhci)
{
	uint8_t bytes[16] = { 0 };

	for (uint32_t index = 0; index < sdhci->register_count; index++) {
		const erx_device_register_t *const reg = &sdhci->registers[index];
		const uint64_t refused = ~reg->writable & UINT32_MAX;

		if (reg->width != 32 || reg->count != 1 || !erx_device_fifo_allowed(reg, 4, 4, true) || refused == 0)
			continue;
		for (uint32_t byte = 0; byte < 4; byte++)
			bytes[12 + byte] = (uint8_t)(refused >> (8u * byte));
		forget();
		CHECK(!erx_device_write_fifo(device, reg, plain, bytes, sizeof(bytes)));
		check_untouched();
		return;
	}
	CHECK(!"sdhci has a writable 32-bit register with a bit a write may not set");
}

/* An array element past the array's count is refused, as SDHCI's fifth resp, while its last is read. */
static void
check_index_past_count(const erx_device_t *device, const erx_device_peripheral_t *sdhci)
{
	const erx_device_register_t *const resp = register_of(sdhci, "resp");

	forget();
	CHECK(resp->count == 4);
	CHECK(!erx_device_read_fifo(device, resp, (erx_device_element_t){ .indexed = true, .index = 4 }, 1, 0, room,
	    &room_calls));
	check_untouched();
	CHECK(erx_device_read_fifo(device, resp, (erx_device_element_t){ .indexed = true, .index = 3 }, 1, 0, room,
	    &room_calls));
	CHECK(accesses == 1 && log_entries[0].offset == resp->offset + 3u * (resp->width / 8u));
}

/*
 * A write run of a register the NIF does not own whole but one of whose fields it owns is
 * refused by the run's rule, as xHCI's usbcmd with its run/stop, which a single write and a read
 * run may reach. No stand-in this harness opens has such a register: SDHCI's table marks no owned
 * field, and an xHCI window needs the xHCI harness's preset.
 */
static void
check_owned_field(void)
{
	const erx_device_peripheral_t *const xhci = erx_device_peripheral_find("xhci", 4);
	const erx_device_register_t *usbcmd;

	CHECK(xhci != NULL);
	usbcmd = register_of(xhci, "usbcmd");
	CHECK(usbcmd->owned != 0 && !usbcmd->owned_by_nif && erx_device_write_allowed(usbcmd, 0));
	CHECK(!erx_device_fifo_allowed(usbcmd, 1, ERX_DEVICE_FIFO_ACCESSES_MAX, true));
	CHECK(erx_device_fifo_allowed(usbcmd, 1, ERX_DEVICE_FIFO_ACCESSES_MAX, false));
}

/*
 * A read run of a write-only register is refused, as virtio-mmio's device_features_sel, which
 * has its one element, while one of the readable magic on the same device is made.
 */
static void
check_write_only_read(void)
{
	const erx_device_peripheral_t *const virtio = erx_device_peripheral_find("virtio_mmio", 11);
	const erx_device_spec_t spec = { .peripheral = "virtio_mmio", .peripheral_length = 11,
	    .form = ERX_DEVICE_FORM_STAND_IN };
	const erx_device_register_t *selector;
	const erx_device_t *device;
	uint32_t opened = 99;

	CHECK(virtio != NULL);
	CHECK(erx_device_open(&spec, NULL, NULL, &opened, NULL) == ERX_OK);
	device = erx_device_get(opened);
	selector = register_of(virtio, "device_features_sel");
	CHECK(selector->access == ERX_DEVICE_WRITE_ONLY && erx_device_elements(device, selector) == 1);
	forget();
	CHECK(!erx_device_read_fifo(device, selector, plain, 1, 0, room, &room_calls));
	check_untouched();
	CHECK(erx_device_read_fifo(device, register_of(virtio, "magic"), plain, 1, 0, room, &room_calls));
	CHECK(accesses == 1);
}

int
main(void)
{
	const erx_device_peripheral_t *const sdhci = erx_device_peripheral_find("sdhci", 5);
	const erx_device_spec_t spec = { .peripheral = "sdhci", .peripheral_length = 5, .form = ERX_DEVICE_FORM_STAND_IN };
	const erx_device_register_t *data;
	const erx_device_t *device;
	uint32_t opened = 99;

	CHECK(sdhci != NULL);
	CHECK(erx_device_open(&spec, NULL, NULL, &opened, NULL) == ERX_OK);
	device = erx_device_get(opened);
	data = register_of(sdhci, "data");
	CHECK(data->width == 32 && data->owned == 0 && !data->owned_by_nif);
	port_offset = data->offset;

	check_read_run(device, data, 128);
	check_read_run(device, data, 1);
	check_read_run(device, data, ERX_DEVICE_FIFO_ACCESSES_MAX);
	check_write_run(device, data, 128);
	check_write_run(device, data, ERX_DEVICE_FIFO_ACCESSES_MAX);
	check_refusals(device, sdhci);
	check_unwritable_bits(device, sdhci);
	check_index_past_count(device, sdhci);
	check_owned_field();
	check_write_only_read();
	printf("erx_device_fifo done\n");
	return (0);
}
