/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
* The host driver of liberx's erx_prog C check
* (test/host/prog_profile_test.rb).  Each line of the requests file is
* "FRAME SCRATCH [BUSY] HEX": FRAME start, request, notice, report, reply
* or to_program (erx_prog_check_to_program), SCRATCH full or half of what
* erx_prog_scratch_bytes promises, BUSY, for reply and to_program only,
* the busy slots as SLOT:CASE pairs joined by commas, CASE a request's C
* name, or "-" for none, and HEX the frame's bytes.
* Each answer line is "WIRE VERDICT": WIRE is "wire" when erx_etf_next
* reads the bytes as items to their end and "nowire" otherwise (the
* differential test's Erlang side refuses those as malformed); VERDICT is
* "refused REASON KIND OFFSET", or for an accepted frame "accepted HEX",
* the frame written again from the struct and every accessor with
* erx_etf's writer, which the test decodes and compares with the frame's
* own term, or "accepted crossed" when argv's next reads the frame's fds
* view. */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <erx/etf.h>
#include <erx/prog_profile.h>

#define LINE_MAX_BYTES	(2 * 300000 + 64)
#define OUT_MAX		(1024 * 1024)

static void
put_atom(erx_etf_writer_t *w, const char *name)
{
	erx_etf_put_atom(w, name, strlen(name));
}

static void
put_u64(erx_etf_writer_t *w, uint64_t v)
{
	uint8_t magnitude[8];
	size_t n;

	if (v <= INT64_MAX) {
		erx_etf_put_integer(w, (int64_t)v);
		return;
	}
	for (n = 0; n < 8; n++)
		magnitude[n] = (uint8_t)(v >> (8 * n));
	erx_etf_put_big(w, false, magnitude, 8);
}

static void
put_cap(erx_etf_writer_t *w, erx_cap_t cap)
{
	put_u64(w, cap.raw);
}

static void
put_text(erx_etf_writer_t *w, erx_profile_text_t t)
{
	erx_etf_put_binary(w, t.bytes, t.len);
}

/* A path call's link: follow or nofollow. */
static void
put_link(erx_etf_writer_t *w, uint16_t link)
{
	put_atom(w, link == ERX_PROG_LINK_FOLLOW ? "follow" : "nofollow");
}

/* A named number's protocol name, from the table of its kind word ("?" for none). */
static void
put_named(erx_etf_writer_t *w, const char *word, int32_t number)
{
	const erx_profile_table_t *table;
	const char *name;
	unsigned k, i;

	name = "?";
	for (k = 0; k < erx_prog_profile.nkinds; k++) {
		if (erx_prog_profile.kinds[k].form != ERX_PROFILE_NAMED ||
		    strcmp(erx_prog_profile.kinds[k].name, word) != 0)
			continue;
		table = &erx_prog_profile.tables[erx_prog_profile.kinds[k].table];
		for (i = 0; i < table->nrows; i++) {
			if (table->rows[i].number == number)
				name = table->rows[i].name;
		}
	}
	put_atom(w, name);
}

static void
put_signals(erx_etf_writer_t *w, erx_prog_signals_iter_t it)
{
	int32_t number;

	erx_etf_put_list(w, it.view.left);
	while (erx_prog_signals_next(&it, &number))
		put_named(w, "signal", number);
	erx_etf_put_nil(w);
}

static void
put_argv(erx_etf_writer_t *w, erx_prog_argv_iter_t it)
{
	erx_profile_text_t t;

	erx_etf_put_list(w, it.view.left);
	while (erx_prog_argv_next(&it, &t))
		put_text(w, t);
	erx_etf_put_nil(w);
}

static void
put_env(erx_etf_writer_t *w, erx_prog_env_iter_t it)
{
	erx_profile_text_t t;

	erx_etf_put_list(w, it.view.left);
	while (erx_prog_env_next(&it, &t))
		put_text(w, t);
	erx_etf_put_nil(w);
}

static void
put_pipe_end(erx_etf_writer_t *w, const erx_prog_pipe_end_t *e)
{
	erx_etf_put_tuple(w, 2);
	put_u64(w, e->pipe_id);
	put_u64(w, e->end_id);
}

static void
put_reader(erx_etf_writer_t *w, const erx_prog_reader_t *r)
{
	erx_etf_put_tuple(w, 2);
	put_u64(w, r->rix);
	put_cap(w, r->cap);
}

static void
put_write_readers(erx_etf_writer_t *w, erx_prog_write_readers_iter_t it)
{
	erx_prog_reader_t r;

	erx_etf_put_list(w, it.view.left);
	while (erx_prog_write_readers_next(&it, &r))
		put_reader(w, &r);
	erx_etf_put_nil(w);
}

static void
put_read_readers(erx_etf_writer_t *w, erx_prog_read_readers_iter_t it)
{
	erx_prog_reader_t r;

	erx_etf_put_list(w, it.view.left);
	while (erx_prog_read_readers_next(&it, &r))
		put_reader(w, &r);
	erx_etf_put_nil(w);
}

static void
put_write_end(erx_etf_writer_t *w, const erx_prog_write_end_t *e)
{
	erx_etf_put_map(w, 5);
	put_atom(w, "wend");
	put_u64(w, e->wend);
	put_atom(w, "ring");
	put_cap(w, e->ring);
	put_atom(w, "rpage");
	put_cap(w, e->rpage);
	put_atom(w, "size");
	put_u64(w, e->size);
	put_atom(w, "readers");
	put_write_readers(w, e->readers);
}

static void
put_read_end(erx_etf_writer_t *w, const erx_prog_read_end_t *e)
{
	erx_prog_writers_iter_t it;
	erx_prog_writer_t wr;

	erx_etf_put_map(w, 5);
	put_atom(w, "rix");
	put_u64(w, e->rix);
	put_atom(w, "lock");
	put_cap(w, e->lock);
	put_atom(w, "wends");
	put_u64(w, e->wends);
	put_atom(w, "writers");
	it = e->writers;
	erx_etf_put_list(w, it.view.left);
	while (erx_prog_writers_next(&it, &wr)) {
		erx_etf_put_tuple(w, 5);
		put_u64(w, wr.wend);
		put_cap(w, wr.cap_1);
		put_cap(w, wr.cap_2);
		put_u64(w, wr.lane_size);
		if (wr.writer_state.which == ERX_PROG_WRITER_STATE_OPEN) {
			erx_etf_put_tuple(w, 2);
			put_atom(w, "open");
			put_cap(w, wr.writer_state.u.open.cap);
		} else {
			put_atom(w, "gone");
		}
	}
	erx_etf_put_nil(w);
	put_atom(w, "readers");
	put_read_readers(w, e->readers);
}

static const char *
access_name(uint16_t access)
{
	switch (access) {
	case ERX_PROG_ACCESS_READ:
		return ("read");
	case ERX_PROG_ACCESS_WRITE:
		return ("write");
	default:
		return ("read_write");
	}
}

static void
put_descriptor(erx_etf_writer_t *w, const erx_prog_descriptor_t *d)
{
	switch (d->which) {
	case ERX_PROG_DESCRIPTOR_PIPE_WRITE:
		erx_etf_put_tuple(w, 4);
		put_atom(w, "pipe");
		put_atom(w, "write");
		put_pipe_end(w, &d->u.pipe_write.pipe_end);
		put_write_end(w, &d->u.pipe_write.write_end);
		break;
	case ERX_PROG_DESCRIPTOR_PIPE_READ:
		erx_etf_put_tuple(w, 4);
		put_atom(w, "pipe");
		put_atom(w, "read");
		put_pipe_end(w, &d->u.pipe_read.pipe_end);
		put_read_end(w, &d->u.pipe_read.read_end);
		break;
	case ERX_PROG_DESCRIPTOR_SOCKETPAIR:
		erx_etf_put_tuple(w, 5);
		put_atom(w, "socketpair");
		put_pipe_end(w, &d->u.socketpair.pipe_end_1);
		put_read_end(w, &d->u.socketpair.read_end);
		put_pipe_end(w, &d->u.socketpair.pipe_end_2);
		put_write_end(w, &d->u.socketpair.write_end);
		break;
	case ERX_PROG_DESCRIPTOR_FILE:
	case ERX_PROG_DESCRIPTOR_TTY:
		erx_etf_put_tuple(w, 3);
		put_atom(w, d->which == ERX_PROG_DESCRIPTOR_FILE ? "file" : "tty");
		put_u64(w, d->which == ERX_PROG_DESCRIPTOR_FILE ?
		    d->u.file.open : d->u.tty.open);
		put_atom(w, access_name(d->which == ERX_PROG_DESCRIPTOR_FILE ?
		    d->u.file.access : d->u.tty.access));
		break;
	case ERX_PROG_DESCRIPTOR_DIR:
	case ERX_PROG_DESCRIPTOR_SOCKET:
		erx_etf_put_tuple(w, 2);
		put_atom(w, d->which == ERX_PROG_DESCRIPTOR_DIR ? "dir" : "socket");
		put_u64(w, d->which == ERX_PROG_DESCRIPTOR_DIR ?
		    d->u.dir.open : d->u.socket.open);
		break;
	case ERX_PROG_DESCRIPTOR_DUP:
		erx_etf_put_tuple(w, 2);
		put_atom(w, "dup");
		put_u64(w, d->u.dup.dup_target);
		break;
	case ERX_PROG_DESCRIPTOR_MEM:
		erx_etf_put_tuple(w, 3);
		put_atom(w, "mem");
		put_u64(w, d->u.mem.mem_page);
		put_u64(w, d->u.mem.mem_pages);
		break;
	default:
		put_atom(w, "null");
		break;
	}
}

/*
 * Whether argv's next refuses fds's view, handed to it as only a cast can
 * hand it.  element holds either list's element, so a next that skipped
 * its kind check would write fds's entry within it.
 */
static bool
crossed_refused(const erx_prog_start_t *s)
{
	union {
		erx_profile_text_t	text;
		erx_prog_fd_entry_t	entry;
	} element;
	erx_prog_fds_iter_t fds;

	fds = s->fds;
	return (!erx_prog_argv_next((erx_prog_argv_iter_t *)(void *)&fds,
	    &element.text));
}

/* The start frame again, from the struct and its iterators. */
static bool
put_start(const erx_prog_start_t *s, uint8_t *out, size_t cap, size_t *len)
{
	erx_prog_fds_iter_t fds;
	erx_prog_fd_entry_t entry;
	erx_etf_writer_t w;

	erx_etf_writer_init(&w, out, cap);
	erx_etf_put_tuple(&w, 3);
	put_atom(&w, "erx_start");
	put_u64(&w, 1);
	erx_etf_put_map(&w, s->has_image ? 13 : 12);
	put_atom(&w, "pid");
	put_u64(&w, s->pid);
	put_atom(&w, "ppid");
	put_u64(&w, s->ppid);
	put_atom(&w, "pgid");
	put_u64(&w, s->pgid);
	put_atom(&w, "argv");
	put_argv(&w, s->argv);
	put_atom(&w, "env");
	put_env(&w, s->env);
	put_atom(&w, "cwd");
	put_text(&w, s->cwd);
	put_atom(&w, "spawn");
	put_atom(&w, s->spawn ? "true" : "false");
	put_atom(&w, "sigmask");
	put_signals(&w, s->sigmask);
	put_atom(&w, "sigignore");
	put_signals(&w, s->sigignore);
	put_atom(&w, "umask");
	put_u64(&w, s->umask);
	put_atom(&w, "data_area");
	erx_etf_put_tuple(&w, 2);
	put_cap(&w, s->data_area.cap);
	put_u64(&w, s->data_area.data_slots);
	put_atom(&w, "fds");
	fds = s->fds;
	erx_etf_put_list(&w, fds.view.left);
	while (erx_prog_fds_next(&fds, &entry)) {
		erx_etf_put_tuple(&w, 2);
		put_u64(&w, entry.fd);
		put_descriptor(&w, &entry.descriptor);
	}
	erx_etf_put_nil(&w);
	if (s->has_image) {
		put_atom(&w, "image");
		erx_etf_put_tuple(&w, 2);
		put_atom(&w, "object");
		put_cap(&w, s->image.u.object.cap);
	}
	return (erx_etf_writer_done(&w, len));
}

static void
put_end_state(erx_etf_writer_t *w, uint16_t state)
{
	put_atom(w, state == ERX_PROG_END_STATE_OPEN ? "open" : "gone");
}

/* A frame {erx_prog, 1, Value} begun: the writer stands at Value. */
static void
put_prog_head(erx_etf_writer_t *w, uint8_t *out, size_t cap)
{
	erx_etf_writer_init(w, out, cap);
	erx_etf_put_tuple(w, 3);
	put_atom(w, "erx_prog");
	put_u64(w, 1);
}

/* The notice frame again, from its struct. */
static bool
put_notice(const erx_prog_notice_t *n, uint8_t *out, size_t cap, size_t *len)
{
	erx_etf_writer_t w;

	put_prog_head(&w, out, cap);
	switch (n->which) {
	case ERX_PROG_NOTICE_CLOSED:
		erx_etf_put_tuple(&w, 3);
		put_atom(&w, "closed");
		put_u64(&w, n->u.closed.pipe_id);
		put_u64(&w, n->u.closed.end_id);
		break;
	case ERX_PROG_NOTICE_DRAINED:
		erx_etf_put_tuple(&w, 4);
		put_atom(&w, "drained");
		put_u64(&w, n->u.drained.pipe_id);
		put_u64(&w, n->u.drained.end_id);
		put_u64(&w, n->u.drained.wend);
		break;
	default:
		return (false);
	}
	return (erx_etf_writer_done(&w, len));
}

/* The report frame again, from its struct. */
static bool
put_report(const erx_prog_report_t *r, uint8_t *out, size_t cap, size_t *len)
{
	erx_etf_writer_t w;

	put_prog_head(&w, out, cap);
	switch (r->which) {
	case ERX_PROG_REPORT_PIPE_WRITER:
		erx_etf_put_tuple(&w, 9);
		put_atom(&w, "pipe_writer");
		put_u64(&w, r->u.pipe_writer.pipe_id);
		put_u64(&w, r->u.pipe_writer.end_id);
		put_u64(&w, r->u.pipe_writer.wend);
		put_cap(&w, r->u.pipe_writer.cap_1);
		put_cap(&w, r->u.pipe_writer.cap_2);
		put_u64(&w, r->u.pipe_writer.lane_size);
		put_cap(&w, r->u.pipe_writer.cap_3);
		put_end_state(&w, r->u.pipe_writer.end_state);
		break;
	case ERX_PROG_REPORT_PIPE_WRITER_GONE:
		erx_etf_put_tuple(&w, 4);
		put_atom(&w, "pipe_writer_gone");
		put_u64(&w, r->u.pipe_writer_gone.pipe_id);
		put_u64(&w, r->u.pipe_writer_gone.end_id);
		put_u64(&w, r->u.pipe_writer_gone.wend);
		break;
	case ERX_PROG_REPORT_PIPE_READER:
		erx_etf_put_tuple(&w, 6);
		put_atom(&w, "pipe_reader");
		put_u64(&w, r->u.pipe_reader.pipe_id);
		put_u64(&w, r->u.pipe_reader.end_id);
		put_u64(&w, r->u.pipe_reader.rix);
		put_cap(&w, r->u.pipe_reader.cap);
		put_end_state(&w, r->u.pipe_reader.end_state);
		break;
	case ERX_PROG_REPORT_PIPE_READER_GONE:
		erx_etf_put_tuple(&w, 4);
		put_atom(&w, "pipe_reader_gone");
		put_u64(&w, r->u.pipe_reader_gone.pipe_id);
		put_u64(&w, r->u.pipe_reader_gone.end_id);
		put_u64(&w, r->u.pipe_reader_gone.rix);
		break;
	case ERX_PROG_REPORT_PIPE_LOST:
		erx_etf_put_tuple(&w, 3);
		put_atom(&w, "pipe_lost");
		put_u64(&w, r->u.pipe_lost.pipe_id);
		put_u64(&w, r->u.pipe_lost.end_id);
		break;
	case ERX_PROG_REPORT_PIPE_SERVER_LOST:
		put_atom(&w, "pipe_server_lost");
		break;
	default:
		return (false);
	}
	return (erx_etf_writer_done(&w, len));
}

/* A frame {erx_prog, 1, Slot, Value} begun: the writer stands at Value. */
static void
put_slot_head(erx_etf_writer_t *w, uint8_t *out, size_t cap, uint8_t slot)
{
	erx_etf_writer_init(w, out, cap);
	erx_etf_put_tuple(w, 4);
	put_atom(w, "erx_prog");
	put_u64(w, 1);
	put_u64(w, slot);
}

static void
put_pipe_flags(erx_etf_writer_t *w, erx_prog_pipe_flags_iter_t it)
{
	uint16_t flag;

	erx_etf_put_list(w, it.view.left);
	while (erx_prog_pipe_flags_next(&it, &flag))
		put_atom(w, flag == ERX_PROG_PIPE_FLAG_CLOEXEC ? "cloexec" : "nonblock");
	erx_etf_put_nil(w);
}

/* The request frame again, from its struct. */
static bool
put_request(uint8_t slot, const erx_prog_request_t *r, uint8_t *out,
    size_t cap, size_t *len)
{
	erx_etf_writer_t w;

	put_slot_head(&w, out, cap, slot);
	switch (r->which) {
	case ERX_PROG_REQUEST_KILL:
		erx_etf_put_tuple(&w, 3);
		put_atom(&w, "kill");
		put_u64(&w, r->u.kill.process_id);
		put_named(&w, "signal", r->u.kill.signal);
		break;
	case ERX_PROG_REQUEST_PROBE:
		erx_etf_put_tuple(&w, 2);
		put_atom(&w, "probe");
		put_u64(&w, r->u.probe.process_id);
		break;
	case ERX_PROG_REQUEST_FILE_LOPEN:
		erx_etf_put_tuple(&w, 4);
		put_atom(&w, "file");
		put_atom(&w, "lopen");
		put_text(&w, r->u.file_lopen.file_path);
		put_u64(&w, r->u.file_lopen.open_flags);
		break;
	case ERX_PROG_REQUEST_FILE_LCREATE:
		erx_etf_put_tuple(&w, 5);
		put_atom(&w, "file");
		put_atom(&w, "lcreate");
		put_text(&w, r->u.file_lcreate.file_path);
		put_u64(&w, r->u.file_lcreate.open_flags);
		put_u64(&w, r->u.file_lcreate.file_mode);
		break;
	case ERX_PROG_REQUEST_FILE_READ:
		erx_etf_put_tuple(&w, 5);
		put_atom(&w, "file");
		put_atom(&w, "read");
		put_u64(&w, r->u.file_read.open);
		put_u64(&w, r->u.file_read.io_count);
		put_u64(&w, r->u.file_read.data_slot);
		break;
	case ERX_PROG_REQUEST_FILE_WRITE:
		erx_etf_put_tuple(&w, 5);
		put_atom(&w, "file");
		put_atom(&w, "write");
		put_u64(&w, r->u.file_write.open);
		put_u64(&w, r->u.file_write.io_count);
		put_u64(&w, r->u.file_write.data_slot);
		break;
	case ERX_PROG_REQUEST_FILE_PREAD:
	case ERX_PROG_REQUEST_FILE_PWRITE: {
		const bool reading = r->which == ERX_PROG_REQUEST_FILE_PREAD;

		erx_etf_put_tuple(&w, 6);
		put_atom(&w, "file");
		put_atom(&w, reading ? "pread" : "pwrite");
		put_u64(&w, reading ? r->u.file_pread.open : r->u.file_pwrite.open);
		erx_etf_put_integer(&w, reading ? r->u.file_pread.file_offset : r->u.file_pwrite.file_offset);
		put_u64(&w, reading ? r->u.file_pread.io_count : r->u.file_pwrite.io_count);
		put_u64(&w, reading ? r->u.file_pread.data_slot : r->u.file_pwrite.data_slot);
		break;
	}
	case ERX_PROG_REQUEST_LOCAL_SEEK: {
		static const char *const whences[] = { "bof", "cur", "eof" };

		erx_etf_put_tuple(&w, 5);
		put_atom(&w, "local");
		put_atom(&w, "seek");
		put_u64(&w, r->u.local_seek.open);
		erx_etf_put_integer(&w, r->u.local_seek.seek_offset);
		put_atom(&w, whences[r->u.local_seek.whence]);
		break;
	}
	case ERX_PROG_REQUEST_FILE_GETATTR:
		erx_etf_put_tuple(&w, 3);
		put_atom(&w, "file");
		put_atom(&w, "getattr");
		put_u64(&w, r->u.file_getattr.open);
		break;
	case ERX_PROG_REQUEST_FILE_MKDIR:
		erx_etf_put_tuple(&w, 4);
		put_atom(&w, "file");
		put_atom(&w, "mkdir");
		put_text(&w, r->u.file_mkdir.file_path);
		put_u64(&w, r->u.file_mkdir.file_mode);
		break;
	case ERX_PROG_REQUEST_FILE_UNLINKAT:
		erx_etf_put_tuple(&w, 4);
		put_atom(&w, "file");
		put_atom(&w, "unlinkat");
		put_text(&w, r->u.file_unlinkat.file_path);
		put_u64(&w, r->u.file_unlinkat.unlink_flags);
		break;
	case ERX_PROG_REQUEST_FILE_RENAMEAT:
		erx_etf_put_tuple(&w, 4);
		put_atom(&w, "file");
		put_atom(&w, "renameat");
		put_text(&w, r->u.file_renameat.file_path_1);
		put_text(&w, r->u.file_renameat.file_path_2);
		break;
	case ERX_PROG_REQUEST_FILE_STAT:
		erx_etf_put_tuple(&w, 4);
		put_atom(&w, "file");
		put_atom(&w, "stat");
		put_text(&w, r->u.file_stat.file_path);
		put_link(&w, r->u.file_stat.link);
		break;
	case ERX_PROG_REQUEST_FILE_ACCESS:
		erx_etf_put_tuple(&w, 5);
		put_atom(&w, "file");
		put_atom(&w, "access");
		put_text(&w, r->u.file_access.file_path);
		put_u64(&w, r->u.file_access.access_mode);
		put_link(&w, r->u.file_access.link);
		break;
	case ERX_PROG_REQUEST_FILE_CHMOD:
		erx_etf_put_tuple(&w, 5);
		put_atom(&w, "file");
		put_atom(&w, "chmod");
		put_text(&w, r->u.file_chmod.file_path);
		put_u64(&w, r->u.file_chmod.file_mode);
		put_link(&w, r->u.file_chmod.link);
		break;
	case ERX_PROG_REQUEST_FILE_TRUNCATE:
		erx_etf_put_tuple(&w, 4);
		put_atom(&w, "file");
		put_atom(&w, "truncate");
		put_text(&w, r->u.file_truncate.file_path);
		erx_etf_put_integer(&w, r->u.file_truncate.file_offset);
		break;
	case ERX_PROG_REQUEST_FILE_FSYNC:
		erx_etf_put_tuple(&w, 3);
		put_atom(&w, "file");
		put_atom(&w, "fsync");
		put_u64(&w, r->u.file_fsync.open);
		break;
	case ERX_PROG_REQUEST_FILE_FTRUNCATE:
		erx_etf_put_tuple(&w, 4);
		put_atom(&w, "file");
		put_atom(&w, "ftruncate");
		put_u64(&w, r->u.file_ftruncate.open);
		erx_etf_put_integer(&w, r->u.file_ftruncate.file_offset);
		break;
	case ERX_PROG_REQUEST_FILE_FCHMOD:
		erx_etf_put_tuple(&w, 4);
		put_atom(&w, "file");
		put_atom(&w, "fchmod");
		put_u64(&w, r->u.file_fchmod.open);
		put_u64(&w, r->u.file_fchmod.file_mode);
		break;
	case ERX_PROG_REQUEST_FILE_CLUNK:
		erx_etf_put_tuple(&w, 3);
		put_atom(&w, "file");
		put_atom(&w, "clunk");
		put_u64(&w, r->u.file_clunk.open);
		break;
	case ERX_PROG_REQUEST_PIPE:
		erx_etf_put_tuple(&w, 2);
		put_atom(&w, "pipe");
		put_pipe_flags(&w, r->u.pipe.pipe_flags);
		break;
	default:
		return (false);
	}
	return (erx_etf_writer_done(&w, len));
}

/* A reply of ok or {error, Errno}: kill's, probe's, clunk's and a path call's, and pipe's error. */
static void
put_ok_or_errno(erx_etf_writer_t *w, bool ok, int32_t errnum)
{
	if (ok) {
		put_atom(w, "ok");
		return;
	}
	erx_etf_put_tuple(w, 2);
	put_atom(w, "error");
	put_named(w, "errno", errnum);
}

/* A reply of {ok, Value} or {error, Errno}, an open's and a read's or write's. */
static void
put_value_or_errno(erx_etf_writer_t *w, bool ok, uint32_t value, int32_t errnum)
{
	erx_etf_put_tuple(w, 2);
	if (ok) {
		put_atom(w, "ok");
		put_u64(w, value);
		return;
	}
	put_atom(w, "error");
	put_named(w, "errno", errnum);
}

/* getattr's stat map again: a key for each attribute the struct holds. */
static void
put_stat(erx_etf_writer_t *w, const erx_prog_stat_t *s)
{
	const struct {
		bool		 has;
		const char	*key;
		int64_t		 value;
	} keys[] = {
		{ s->has_mode, "mode", s->mode },
		{ s->has_nlink, "nlink", s->nlink },
		{ s->has_uid, "uid", s->uid },
		{ s->has_gid, "gid", s->gid },
		{ s->has_size, "size", s->size },
		{ s->has_atime, "atime", s->atime.seconds },
		{ s->has_atime_nsec, "atime_nsec", s->atime_nsec },
		{ s->has_mtime, "mtime", s->mtime.seconds },
		{ s->has_mtime_nsec, "mtime_nsec", s->mtime_nsec },
		{ s->has_ctime, "ctime", s->ctime.seconds },
		{ s->has_ctime_nsec, "ctime_nsec", s->ctime_nsec },
	};
	uint32_t pairs = 0;
	size_t i;

	for (i = 0; i < sizeof(keys) / sizeof(keys[0]); i++)
		pairs += keys[i].has;
	erx_etf_put_map(w, pairs);
	for (i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
		if (!keys[i].has)
			continue;
		put_atom(w, keys[i].key);
		erx_etf_put_integer(w, keys[i].value);
	}
}

/* The reply frame again, from its slot and struct. */
static bool
put_reply(uint8_t slot, const erx_prog_reply_t *r, uint8_t *out, size_t cap,
    size_t *len)
{
	erx_etf_writer_t w;

	put_slot_head(&w, out, cap, slot);
	switch (r->request) {
	case ERX_PROG_REQUEST_KILL:
		put_ok_or_errno(&w, r->u.kill.which == ERX_PROG_KILL_REPLY_OK, r->u.kill.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_PROBE:
		put_ok_or_errno(&w, r->u.probe.which == ERX_PROG_PROBE_REPLY_OK, r->u.probe.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_LOPEN:
		put_value_or_errno(&w, r->u.file_lopen.which == ERX_PROG_OPEN_REPLY_OK,
		    r->u.file_lopen.u.ok.open, r->u.file_lopen.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_LCREATE:
		put_value_or_errno(&w, r->u.file_lcreate.which == ERX_PROG_OPEN_REPLY_OK,
		    r->u.file_lcreate.u.ok.open, r->u.file_lcreate.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_READ:
		put_value_or_errno(&w, r->u.file_read.which == ERX_PROG_IO_REPLY_OK,
		    r->u.file_read.u.ok.io_done, r->u.file_read.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_WRITE:
		put_value_or_errno(&w, r->u.file_write.which == ERX_PROG_IO_REPLY_OK,
		    r->u.file_write.u.ok.io_done, r->u.file_write.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_PREAD:
		put_value_or_errno(&w, r->u.file_pread.which == ERX_PROG_IO_REPLY_OK,
		    r->u.file_pread.u.ok.io_done, r->u.file_pread.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_PWRITE:
		put_value_or_errno(&w, r->u.file_pwrite.which == ERX_PROG_IO_REPLY_OK,
		    r->u.file_pwrite.u.ok.io_done, r->u.file_pwrite.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_LOCAL_SEEK:
		if (r->u.local_seek.which != ERX_PROG_SEEK_REPLY_OK) {
			put_ok_or_errno(&w, false, r->u.local_seek.u.error.errnum);
			break;
		}
		erx_etf_put_tuple(&w, 2);
		put_atom(&w, "ok");
		erx_etf_put_integer(&w, r->u.local_seek.u.ok.file_offset);
		break;
	case ERX_PROG_REQUEST_FILE_GETATTR:
		if (r->u.file_getattr.which != ERX_PROG_GETATTR_REPLY_OK) {
			put_ok_or_errno(&w, false, r->u.file_getattr.u.error.errnum);
			break;
		}
		erx_etf_put_tuple(&w, 2);
		put_atom(&w, "ok");
		put_stat(&w, &r->u.file_getattr.u.ok.stat);
		break;
	case ERX_PROG_REQUEST_FILE_STAT:
		if (r->u.file_stat.which != ERX_PROG_GETATTR_REPLY_OK) {
			put_ok_or_errno(&w, false, r->u.file_stat.u.error.errnum);
			break;
		}
		erx_etf_put_tuple(&w, 2);
		put_atom(&w, "ok");
		put_stat(&w, &r->u.file_stat.u.ok.stat);
		break;
	case ERX_PROG_REQUEST_FILE_MKDIR:
		put_ok_or_errno(&w, r->u.file_mkdir.which == ERX_PROG_DONE_REPLY_OK, r->u.file_mkdir.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_UNLINKAT:
		put_ok_or_errno(&w, r->u.file_unlinkat.which == ERX_PROG_DONE_REPLY_OK, r->u.file_unlinkat.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_RENAMEAT:
		put_ok_or_errno(&w, r->u.file_renameat.which == ERX_PROG_DONE_REPLY_OK, r->u.file_renameat.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_ACCESS:
		put_ok_or_errno(&w, r->u.file_access.which == ERX_PROG_DONE_REPLY_OK, r->u.file_access.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_CHMOD:
		put_ok_or_errno(&w, r->u.file_chmod.which == ERX_PROG_DONE_REPLY_OK, r->u.file_chmod.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_TRUNCATE:
		put_ok_or_errno(&w, r->u.file_truncate.which == ERX_PROG_DONE_REPLY_OK, r->u.file_truncate.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_FSYNC:
		put_ok_or_errno(&w, r->u.file_fsync.which == ERX_PROG_DONE_REPLY_OK, r->u.file_fsync.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_FTRUNCATE:
		put_ok_or_errno(&w, r->u.file_ftruncate.which == ERX_PROG_DONE_REPLY_OK, r->u.file_ftruncate.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_FCHMOD:
		put_ok_or_errno(&w, r->u.file_fchmod.which == ERX_PROG_DONE_REPLY_OK, r->u.file_fchmod.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_FILE_CLUNK:
		put_ok_or_errno(&w, r->u.file_clunk.which == ERX_PROG_CLUNK_REPLY_OK, r->u.file_clunk.u.error.errnum);
		break;
	case ERX_PROG_REQUEST_PIPE:
		if (r->u.pipe.which != ERX_PROG_PIPE_REPLY_OK) {
			put_ok_or_errno(&w, false, r->u.pipe.u.error.errnum);
			break;
		}
		erx_etf_put_tuple(&w, 3);
		put_atom(&w, "ok");
		put_descriptor(&w, &r->u.pipe.u.ok.descriptor_1);
		put_descriptor(&w, &r->u.pipe.u.ok.descriptor_2);
		break;
	default:
		return (false);
	}
	return (erx_etf_writer_done(&w, len));
}

/* Whether a case's C name, its atoms joined by underscores, is name. */
static bool
case_named(const erx_profile_case_t *c, const char *name)
{
	size_t at, n;
	uint16_t a;

	at = 0;
	for (a = 0; a < c->natoms; a++) {
		if (a > 0 && name[at++] != '_')
			return (false);
		n = strlen(c->atoms[a]);
		if (strncmp(name + at, c->atoms[a], n) != 0)
			return (false);
		at += n;
	}
	return (name[at] == '\0');
}

/*
 * The busy slots of a BUSY word, "-" or SLOT:CASE pairs joined by commas:
 * each named slot holds the request case of that C name, every other none.
 */
static bool
parse_busy(char *word, uint16_t busy[ERX_PROFILE_SLOTS])
{
	const erx_profile_kind_t *request;
	char *pair, *name, *end;
	unsigned long slot;
	uint16_t c;

	request = &erx_prog_profile.kinds[
	    erx_prog_profile.frames[ERX_PROG_FRAME_REQUEST].kind];
	for (slot = 0; slot < ERX_PROFILE_SLOTS; slot++)
		busy[slot] = ERX_PROFILE_NONE;
	if (strcmp(word, "-") == 0)
		return (true);
	for (pair = strtok(word, ","); pair != NULL; pair = strtok(NULL, ",")) {
		slot = strtoul(pair, &end, 10);
		if (*end != ':' || slot >= ERX_PROFILE_SLOTS)
			return (false);
		name = end + 1;
		for (c = 0; c < request->ncases; c++) {
			if (case_named(&request->cases[c], name))
				break;
		}
		if (c == request->ncases)
			return (false);
		busy[slot] = c;
	}
	return (true);
}

static bool
wire(const uint8_t *b, size_t len)
{
	erx_etf_reader_t r;
	erx_etf_item_t item;
	erx_etf_reason_t reason;
	erx_etf_step_t step;

	if (!erx_etf_reader_init(&r, b, len))
		return (false);
	while ((step = erx_etf_next(&r, &item, &reason)) == ERX_ETF_STEP_ITEM)
		;
	return (step == ERX_ETF_STEP_END);
}

static size_t
unhex(const char *hex, uint8_t *out, size_t cap)
{
	size_t i, n;
	unsigned v;

	n = strlen(hex) / 2;
	if (n > cap)
		return (SIZE_MAX);
	for (i = 0; i < n; i++) {
		if (sscanf(hex + 2 * i, "%2x", &v) != 1)
			return (SIZE_MAX);
		out[i] = (uint8_t)v;
	}
	return (n);
}

int
main(int argc, char **argv)
{
	static char line[LINE_MAX_BYTES];
	static uint8_t frame[LINE_MAX_BYTES / 2], out[OUT_MAX];
	char kind[16], scratch_mode[8], busy_word[256], *hex;
	erx_profile_refusal_t refusal;
	uint16_t busy[ERX_PROFILE_SLOTS];
	erx_prog_request_t request;
	erx_prog_start_t start;
	erx_prog_notice_t notice;
	erx_prog_report_t report;
	erx_prog_reply_t reply;
	erx_prog_to_program_t to;
	FILE *in, *answers;
	size_t len, need, have, out_len, i;
	uint8_t *scratch, slot;
	bool ok, busy_given;

	if (argc != 3 || (in = fopen(argv[1], "r")) == NULL ||
	    (answers = fopen(argv[2], "w")) == NULL)
		return (2);
	while (fgets(line, sizeof(line), in) != NULL) {
		line[strcspn(line, "\n")] = '\0';
		hex = strrchr(line, ' ');
		if (hex == NULL || sscanf(line, "%15s %7s", kind, scratch_mode) != 2)
			return (2);
		busy_given = strcmp(kind, "reply") == 0 ||
		    strcmp(kind, "to_program") == 0;
		if (busy_given && (sscanf(line, "%*s %*s %255s", busy_word) != 1 ||
		    !parse_busy(busy_word, busy)))
			return (2);
		len = unhex(hex + 1, frame, sizeof(frame));
		if (len == SIZE_MAX)
			return (2);
		need = erx_prog_scratch_bytes(len);
		have = strcmp(scratch_mode, "half") == 0 ? need / 2 : need;
		/*
		 * Exactly have bytes at an odd address, so ASan sees a write
		 * past them and the check must align its arrays itself.
		 */
		scratch = malloc(have + 3);
		if (scratch == NULL)
			return (2);
		if (strcmp(kind, "start") == 0)
			ok = erx_prog_check_start(frame, len, scratch + 3, have, &start,
			    &refusal);
		else if (strcmp(kind, "notice") == 0)
			ok = erx_prog_check_notice(frame, len, scratch + 3, have,
			    &notice, &refusal);
		else if (strcmp(kind, "report") == 0)
			ok = erx_prog_check_report(frame, len, scratch + 3, have,
			    &report, &refusal);
		else if (strcmp(kind, "reply") == 0)
			ok = erx_prog_check_reply(frame, len, scratch + 3, have,
			    busy, &slot, &reply, &refusal);
		else if (strcmp(kind, "to_program") == 0)
			ok = erx_prog_check_to_program(frame, len, scratch + 3,
			    have, busy, &to, &refusal);
		else
			ok = erx_prog_check_request(frame, len, scratch + 3, have,
			    &slot, &request, &refusal);
		free(scratch);
		fprintf(answers, "%s ", wire(frame, len) ? "wire" : "nowire");
		if (!ok) {
			fprintf(answers, "refused %s %s %zu\n",
			    erx_profile_reason_name(refusal.reason),
			    erx_prog_kind_name(refusal.kind), refusal.offset);
			continue;
		}
		if (strcmp(kind, "start") == 0 && !crossed_refused(&start)) {
			fprintf(answers, "accepted crossed\n");
			continue;
		}
		if (strcmp(kind, "start") == 0)
			ok = put_start(&start, out, sizeof(out), &out_len);
		else if (strcmp(kind, "notice") == 0)
			ok = put_notice(&notice, out, sizeof(out), &out_len);
		else if (strcmp(kind, "report") == 0)
			ok = put_report(&report, out, sizeof(out), &out_len);
		else if (strcmp(kind, "reply") == 0)
			ok = put_reply(slot, &reply, out, sizeof(out), &out_len);
		else if (strcmp(kind, "to_program") == 0)
			ok = to.frame == ERX_PROG_FRAME_REPLY ?
			    put_reply(to.slot, &to.u.reply, out, sizeof(out),
			    &out_len) :
			    put_report(&to.u.report, out, sizeof(out), &out_len);
		else
			ok = put_request(slot, &request, out, sizeof(out),
			    &out_len);
		if (!ok) {
			fprintf(answers, "accepted -\n");
			continue;
		}
		fprintf(answers, "accepted ");
		for (i = 0; i < out_len; i++)
			fprintf(answers, "%02x", out[i]);
		fprintf(answers, "\n");
	}
	fclose(in);
	return (fclose(answers) == 0 ? 0 : 1);
}
