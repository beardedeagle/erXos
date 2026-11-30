/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * liberx's file client (file.h).  Each call writes its request's value,
 * a term of the request union's file cases (abi/protocols/prog.txt), and
 * makes the request through the channel; the generated profile types the
 * reply by the request's case.  The open's flags are decided whole by
 * open_plan, a pure function of the call's arguments, before anything is
 * sent.
 */

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include "erx/abi.h"
#include "erx/etf.h"
#include "erx/prog_profile.h"
#include "liberx/program/channel.h"
#include "liberx/program/data.h"
#include "liberx/program/fd.h"
#include "liberx/program/file.h"
#include "liberx/program/pages.h"
#include "liberx/program/program.h"

/*
 * Every open on a 64-bit target is a large-file open; musl's open passes
 * O_LARGEFILE all the same.  The host's headers, for the host tests, have
 * none.
 */
#ifdef O_LARGEFILE
#define LARGEFILE	O_LARGEFILE
#else
#define LARGEFILE	0
#endif

/*
 * The open flags open_plan maps onto the request, and those it sends
 * nothing for: O_CLOEXEC is the slot's FD_CLOEXEC, and O_NONBLOCK, which
 * changes nothing for a regular file, is kept as the file's status alone.
 */
#define OPEN_MAPPED	(O_WRONLY | O_RDWR | O_CREAT | O_EXCL | O_TRUNC | O_APPEND | O_SYNC | O_DSYNC | \
			 O_DIRECTORY | O_NOFOLLOW)
#define OPEN_IGNORED	(O_CLOEXEC | O_NOCTTY | O_NONBLOCK | LARGEFILE)

/* A file request's value: {file, lcreate, Path, Flags, Mode} with the longest path, and its framing. */
/* A request's value: its paths, a renameat's two at most, and the rest of the term. */
#define VALUE_MAX	(2 * ERX_PROG_PATH_MAX + 64)

/* What an open sends: its request's case, lopen or lcreate, its 9P2000.L flags and lcreate's mode. */
typedef struct open_plan {
	uint16_t	request;
	uint32_t	p9_flags;
	uint16_t	mode;
} open_plan_t;

/*
 * The request openat's flags and mode ask for, the mode less umask: 0 and
 * *plan, or -EINVAL for the access mode 3 and for a flag outside
 * OPEN_MAPPED and OPEN_IGNORED.  Flags travel as 9P2000.L's values
 * (abi/protocols/9p.txt), mapped one by one, never as the architecture's.
 * O_CREAT chooses lcreate, which alone carries O_EXCL, as Linux ignores
 * O_EXCL without O_CREAT; O_DSYNC asks for 9P2000.L's sync, which the ABI
 * offers alone and which promises more than O_DSYNC does.  O_DIRECTORY and
 * O_NOFOLLOW travel as they are, whatever O_CREAT: the handler decides what
 * they mean with it, as FreeBSD's vn_open_cred does.
 */
static int
open_plan(int flags, mode_t mode, uint16_t umask, open_plan_t *plan)
{
	const int access = flags & (O_WRONLY | O_RDWR);
	const bool create = (flags & O_CREAT) != 0;
	uint32_t p9 = 0;

	if ((flags & ~(OPEN_MAPPED | OPEN_IGNORED)) != 0 || access == (O_WRONLY | O_RDWR))
		return (-EINVAL);
	if (access == O_WRONLY)
		p9 |= ERX_P9_O_WRONLY;
	if (access == O_RDWR)
		p9 |= ERX_P9_O_RDWR;
	if (create && (flags & O_EXCL) != 0)
		p9 |= ERX_P9_O_EXCL;
	if ((flags & O_TRUNC) != 0)
		p9 |= ERX_P9_O_TRUNC;
	if ((flags & O_APPEND) != 0)
		p9 |= ERX_P9_O_APPEND;
	if ((flags & (O_SYNC | O_DSYNC)) != 0)
		p9 |= ERX_P9_O_SYNC;
	if ((flags & O_DIRECTORY) != 0)
		p9 |= ERX_P9_O_DIRECTORY;
	if ((flags & O_NOFOLLOW) != 0)
		p9 |= ERX_P9_O_NOFOLLOW;
	*plan = (open_plan_t){
		.request = create ? ERX_PROG_REQUEST_FILE_LCREATE : ERX_PROG_REQUEST_FILE_LOPEN,
		.p9_flags = p9,
		.mode = create ? (uint16_t)(mode & ~(mode_t)umask & 07777) : 0,
	};
	return (0);
}

/*
 * Whether a relative path may be resolved from dirfd: 0 for AT_FDCWD, the
 * working directory the handler keeps, -EBADF for a descriptor the table
 * does not hold and -ENOTDIR for every object it holds, since the request
 * names no directory but the working directory (a directory opened with
 * O_DIRECTORY included: TODO.md).
 */
static int
dirfd_check(int dirfd)
{
	erx_prog_obj_t *obj;
	int result = -ENOTDIR;

	if (dirfd == AT_FDCWD)
		return (0);
	if ((obj = erx_prog_fd_get(dirfd)) == NULL)
		return (-EBADF);
	switch (obj->kind) {
	case ERX_PROG_OBJ_NULL:
	case ERX_PROG_OBJ_PIPE:
	case ERX_PROG_OBJ_MEM:
	case ERX_PROG_OBJ_FILE:
		result = -ENOTDIR;
		break;
	}
	erx_prog_obj_put(obj);
	return (result);
}

/* Starts a request's value: its tuple of arity items, the atom group, file or local, and the operation op. */
/*
 * A path a call names: 0 and its length, or -EFAULT for none, -ENOENT for an
 * empty one, -ENAMETOOLONG past prog_path_max, and for a relative one what
 * dirfd_check answers for the directory it is taken from.
 */
static int
path_check(int dirfd, const char *path, size_t *len)
{
	if (path == NULL)
		return (-EFAULT);
	*len = strnlen(path, (size_t)ERX_PROG_PATH_MAX + 1);
	if (*len == 0)
		return (-ENOENT);
	if (*len > ERX_PROG_PATH_MAX)
		return (-ENAMETOOLONG);
	return (path[0] == '/' ? 0 : dirfd_check(dirfd));
}

/* Starts a request's value: its tuple of arity items, the atom group, file or local, and the operation op. */
static void
value_start(erx_etf_writer_t *w, uint8_t *value, uint32_t arity, const char *group, const char *op)
{
	erx_etf_writer_init(w, value, VALUE_MAX);
	erx_etf_put_tuple(w, arity);
	erx_etf_put_atom(w, group, strlen(group));
	erx_etf_put_atom(w, op, strlen(op));
}

/* A file request's reply_fn: a file reply holds no list, so a copy outlives its frame. */
static void
reply_copy(const erx_prog_reply_t *reply, void *arg)
{
	*(erx_prog_reply_t *)arg = *reply;
}

/* Makes the request whose value w holds: 0 and *reply, or -EIO when it is not made. */
static int
request(uint16_t which, erx_etf_writer_t *w, const uint8_t *value, erx_prog_reply_t *reply)
{
	size_t len;

	if (!erx_etf_writer_done(w, &len))
		return (-EIO);
	if (erx_prog_channel_request(which, value, len, reply_copy, reply) != ERX_OK)
		return (-EIO);
	return (0);
}

/* An open's request: 0 and *open, or a negative errno. */
static int
open_request(const char *path, size_t path_len, const open_plan_t *plan, uint16_t *open)
{
	uint8_t value[VALUE_MAX];
	const erx_prog_open_reply_t *answer;
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	int status;

	if (plan->request == ERX_PROG_REQUEST_FILE_LCREATE) {
		value_start(&w, value, 5, "file", "lcreate");
		erx_etf_put_binary(&w, path, path_len);
		erx_etf_put_integer(&w, plan->p9_flags);
		erx_etf_put_integer(&w, plan->mode);
		answer = &reply.u.file_lcreate;
	} else {
		value_start(&w, value, 4, "file", "lopen");
		erx_etf_put_binary(&w, path, path_len);
		erx_etf_put_integer(&w, plan->p9_flags);
		answer = &reply.u.file_lopen;
	}
	if ((status = request(plan->request, &w, value, &reply)) != 0)
		return (status);
	if (answer->which == ERX_PROG_OPEN_REPLY_ERROR)
		return (-answer->u.error.errnum);
	*open = answer->u.ok.open;
	return (0);
}

/* {file, clunk, Open}: 0, or a negative errno. */
static int
clunk(uint16_t open)
{
	uint8_t value[VALUE_MAX];
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	int status;

	value_start(&w, value, 3, "file", "clunk");
	erx_etf_put_integer(&w, open);
	if ((status = request(ERX_PROG_REQUEST_FILE_CLUNK, &w, value, &reply)) != 0)
		return (status);
	return (reply.u.file_clunk.which == ERX_PROG_CLUNK_REPLY_ERROR ? -reply.u.file_clunk.u.error.errnum : 0);
}

int
erx_prog_file_openat(int dirfd, const char *path, int flags, mode_t mode)
{
	erx_prog_file_t *file;
	open_plan_t plan;
	size_t path_len;
	uint16_t open;
	int fd, status;

	if ((status = path_check(dirfd, path, &path_len)) != 0)
		return (status);
	status = open_plan(flags, mode, erx_prog_self()->umask, &plan);
	if (status != 0)
		return (status);
	/* The object and the slot come before the request, so an open that cannot be kept is never made. */
	if ((file = erx_prog_pages_take(sizeof(*file))) == NULL)
		return (-ENOMEM);
	if ((fd = erx_prog_fd_reserve()) < 0) {
		erx_prog_pages_give(file, sizeof(*file));
		return (fd);
	}
	status = open_request(path, path_len, &plan, &open);
	if (status != 0) {
		erx_prog_fd_unreserve(fd);
		erx_prog_pages_give(file, sizeof(*file));
		return (status);
	}
	*file = (erx_prog_file_t){
		.obj = { .kind = ERX_PROG_OBJ_FILE, .status = (uint32_t)(flags & (O_APPEND | O_NONBLOCK)) },
		.open = open,
		.access = flags & (O_WRONLY | O_RDWR),
	};
	erx_prog_fd_fill(fd, &file->obj, (flags & O_CLOEXEC) != 0);
	return (fd);
}

/*
 * The four requests that move bytes through a data slot: each one's id, its
 * operation's atom after file, whether its bytes come back into the slot,
 * and whether it names an offset of its own (pread and pwrite) rather than
 * the description's.
 */
typedef struct io_request {
	uint16_t	 which;
	const char	*op;
	bool		 reading;
	bool		 placed;
} io_request_t;

static const io_request_t io_read = { ERX_PROG_REQUEST_FILE_READ, "read", true, false };
static const io_request_t io_pread = { ERX_PROG_REQUEST_FILE_PREAD, "pread", true, true };
static const io_request_t io_write = { ERX_PROG_REQUEST_FILE_WRITE, "write", false, false };
static const io_request_t io_pwrite = { ERX_PROG_REQUEST_FILE_PWRITE, "pwrite", false, true };

/* The reply of request rq within *reply, whose union names one member for each request case. */
static const erx_prog_io_reply_t *
io_answer(const io_request_t *rq, const erx_prog_reply_t *reply)
{
	if (rq == &io_read)
		return (&reply->u.file_read);
	if (rq == &io_pread)
		return (&reply->u.file_pread);
	if (rq == &io_write)
		return (&reply->u.file_write);
	return (&reply->u.file_pwrite);
}

/*
 * One part of request rq on open, count bytes through data slot slot, at
 * offset when rq is placed: 0 and *done, at most count, or a negative errno.
 */
static int
io(const io_request_t *rq, uint16_t open, int64_t offset, uint32_t count, uint32_t slot, uint32_t *done)
{
	uint8_t value[VALUE_MAX];
	const erx_prog_io_reply_t *answer;
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	int status;

	value_start(&w, value, rq->placed ? 6 : 5, "file", rq->op);
	erx_etf_put_integer(&w, open);
	if (rq->placed)
		erx_etf_put_integer(&w, offset);
	erx_etf_put_integer(&w, count);
	erx_etf_put_integer(&w, slot);
	if ((status = request(rq->which, &w, value, &reply)) != 0)
		return (status);
	answer = io_answer(rq, &reply);
	if (answer->which == ERX_PROG_IO_REPLY_ERROR)
		return (-answer->u.error.errnum);
	/*
	 * The profile bounds the count by a slot; only the request knows its own
	 * count.  A write that took nothing would make a caller that writes the
	 * rest, as stdio does, ask again for ever.
	 */
	if (answer->u.ok.io_done > count)
		return (-EIO);
	if (!rq->reading && answer->u.ok.io_done == 0)
		return (-EIO);
	*done = answer->u.ok.io_done;
	return (0);
}

/*
 * Whether the part of a placed request after total bytes would start past
 * OFF_MAX, where no byte lies; offset, the call's, is 0 to OFF_MAX, which
 * is INT64_MAX for a 64-bit off_t (musl names no OFF_MAX).
 */
static bool
past_off_max(int64_t offset, size_t total)
{
	return (total > (uint64_t)(INT64_MAX - offset));
}

/*
 * Where a transfer stands in the caller's vector: the entry it is at and the
 * bytes of that entry already moved.
 */
typedef struct io_cursor {
	const struct iovec	*iov;
	int			 count;
	int			 at;
	size_t			 used;
} io_cursor_t;

/*
 * Moves up to n bytes between the slot's bytes and the vector from the
 * cursor on, out of the slot for a read and into it for a write, and moves
 * the cursor past them.  Every copy is bounded by n, at most a slot, and by
 * the room the step computed in the entry, so a length another thread
 * changes after vector_check never moves a byte past the slot; a caller that
 * changes its own vector during the call races only with itself.  The bytes
 * moved.
 */
static size_t
cursor_move(io_cursor_t *c, uint8_t *bytes, size_t n, bool reading)
{
	size_t moved = 0;

	while (moved < n && c->at < c->count) {
		const struct iovec entry = c->iov[c->at];
		const size_t room = entry.iov_len > c->used ? entry.iov_len - c->used : 0;
		const size_t step = room < n - moved ? room : n - moved;

		if (step != 0 && reading)
			memcpy((uint8_t *)entry.iov_base + c->used, bytes + moved, step);
		else if (step != 0)
			memcpy(bytes + moved, (const uint8_t *)entry.iov_base + c->used, step);
		moved += step;
		c->used += step;
		if (c->used >= entry.iov_len) {
			c->at++;
			c->used = 0;
		}
	}
	return (moved);
}

/*
 * Request rq for len bytes, 1 to SSIZE_MAX, of the vector iov, in parts
 * through one data slot, each part of a placed request at offset plus the
 * bytes the parts before it moved.  A write gathers each part into the slot
 * before its request, across as many entries as it spans; a read scatters
 * each part's bytes out of the slot after its reply.  A part that would
 * start past OFF_MAX is not made: the parts before it moved at least one
 * byte, since offset itself is at most OFF_MAX.
 */
static ssize_t
transfer(erx_prog_file_t *file, const io_request_t *rq, const struct iovec *iov, int count, size_t len,
    int64_t offset)
{
	const uint32_t slot = erx_prog_data_take();
	uint8_t *const bytes = erx_prog_data_bytes(slot);
	io_cursor_t cursor = { .iov = iov, .count = count };
	ssize_t result = 0;
	size_t total = 0;

	while (total < len && !(rq->placed && past_off_max(offset, total))) {
		uint32_t part = len - total < ERX_PROG_DATA_SLOT_BYTES ? (uint32_t)(len - total) :
		    ERX_PROG_DATA_SLOT_BYTES;
		const int64_t part_offset = rq->placed ? offset + (int64_t)total : 0;
		uint32_t done;
		int status;

		if (!rq->reading) {
			/* A vector shortened since vector_check gathers less; nothing left ends the call. */
			part = (uint32_t)cursor_move(&cursor, bytes, part, false);
			if (part == 0)
				break;
		}
		if ((status = io(rq, file->open, part_offset, part, slot, &done)) != 0) {
			result = status;
			break;
		}
		if (rq->reading)
			(void)cursor_move(&cursor, bytes, done, true);
		total += done;
		if (done < part)
			break;
	}
	erx_prog_data_give(slot);
	return (total > 0 ? (ssize_t)total : result);
}

/* The one entry of a read or write of len bytes at buf. */
static struct iovec
one_entry(const void *buf, size_t len)
{
	/* transfer only reads the entry's bytes for a write. */
	return ((struct iovec){ .iov_base = (void *)(uintptr_t)buf, .iov_len = len });
}

erx_prog_file_t *
erx_prog_file_of(erx_prog_obj_t *obj)
{
	return ((erx_prog_file_t *)obj);
}

ssize_t
erx_prog_file_readv(erx_prog_file_t *file, const struct iovec *iov, int count, size_t len)
{
	return (transfer(file, &io_read, iov, count, len, 0));
}

ssize_t
erx_prog_file_writev(erx_prog_file_t *file, const struct iovec *iov, int count, size_t len)
{
	return (transfer(file, &io_write, iov, count, len, 0));
}

ssize_t
erx_prog_file_pread(erx_prog_file_t *file, void *buf, size_t len, off_t offset)
{
	const struct iovec entry = one_entry(buf, len);

	return (transfer(file, &io_pread, &entry, 1, len, offset));
}

ssize_t
erx_prog_file_pwrite(erx_prog_file_t *file, const void *buf, size_t len, off_t offset)
{
	const struct iovec entry = one_entry(buf, len);

	return (transfer(file, &io_pwrite, &entry, 1, len, offset));
}

/* The protocol's name of an lseek whence: bof, cur or eof, or NULL for any other. */
static const char *
whence_name(int whence)
{
	switch (whence) {
	case SEEK_SET:
		return ("bof");
	case SEEK_CUR:
		return ("cur");
	case SEEK_END:
		return ("eof");
	}
	return (NULL);
}

off_t
erx_prog_file_seek(erx_prog_file_t *file, off_t offset, int whence)
{
	const char *const name = whence_name(whence);
	uint8_t value[VALUE_MAX];
	const erx_prog_seek_reply_t *answer;
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	int status;

	if (name == NULL)
		return (-EINVAL);
	value_start(&w, value, 5, "local", "seek");
	erx_etf_put_integer(&w, file->open);
	erx_etf_put_integer(&w, offset);
	erx_etf_put_atom(&w, name, strlen(name));
	if ((status = request(ERX_PROG_REQUEST_LOCAL_SEEK, &w, value, &reply)) != 0)
		return (status);
	answer = &reply.u.local_seek;
	if (answer->which == ERX_PROG_SEEK_REPLY_ERROR)
		return (-answer->u.error.errnum);
	return (answer->u.ok.file_offset);
}

/* A time the server gave, or 0 and 0 for one it did not. */
static struct timespec
stat_time(bool has, erx_profile_time_t time, bool has_nsec, uint32_t nsec)
{

	return ((struct timespec){ .tv_sec = has ? time.seconds : 0, .tv_nsec = has && has_nsec ? nsec : 0 });
}

/* A getattr's answer as a struct stat: 0, or its negative errno. */
static int
stat_of(const erx_prog_getattr_reply_t *answer, struct stat *st)
{
	const erx_prog_stat_t *a;

	if (answer->which == ERX_PROG_GETATTR_REPLY_ERROR)
		return (-answer->u.error.errnum);
	a = &answer->u.ok.stat;
	*st = (struct stat){
		.st_mode = a->has_mode ? a->mode : 0,
		.st_nlink = a->has_nlink ? a->nlink : 0,
		.st_uid = a->has_uid ? a->uid : 0,
		.st_gid = a->has_gid ? a->gid : 0,
		.st_size = a->has_size ? a->size : 0,
		.st_atim = stat_time(a->has_atime, a->atime, a->has_atime_nsec, a->atime_nsec),
		.st_mtim = stat_time(a->has_mtime, a->mtime, a->has_mtime_nsec, a->mtime_nsec),
		.st_ctim = stat_time(a->has_ctime, a->ctime, a->has_ctime_nsec, a->ctime_nsec),
		.st_ino = a->has_ino ? a->ino.value : 0,
		.st_dev = a->has_dev ? a->dev.value : 0,
		.st_rdev = a->has_rdev ? a->rdev.value : 0,
	};
	return (0);
}

int
erx_prog_file_getattr(erx_prog_file_t *file, struct stat *st)
{
	uint8_t value[VALUE_MAX];
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	int status;

	value_start(&w, value, 3, "file", "getattr");
	erx_etf_put_integer(&w, file->open);
	if ((status = request(ERX_PROG_REQUEST_FILE_GETATTR, &w, value, &reply)) != 0)
		return (status);
	return (stat_of(&reply.u.file_getattr, st));
}

/* Puts a path call's link: follow, or with AT_SYMLINK_NOFOLLOW nofollow. */
static void
put_link(erx_etf_writer_t *w, int flags)
{
	const bool nofollow = (flags & AT_SYMLINK_NOFOLLOW) != 0;

	erx_etf_put_atom(w, nofollow ? "nofollow" : "follow", nofollow ? 8 : 6);
}

/* A path call's answer: 0, or its negative errno. */
static int
done(const erx_prog_done_reply_t *answer)
{
	return (answer->which == ERX_PROG_DONE_REPLY_ERROR ? -answer->u.error.errnum : 0);
}

int
erx_prog_file_mkdirat(int dirfd, const char *path, mode_t mode)
{
	uint8_t value[VALUE_MAX];
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	size_t len;
	int status;

	if ((status = path_check(dirfd, path, &len)) != 0)
		return (status);
	value_start(&w, value, 4, "file", "mkdir");
	erx_etf_put_binary(&w, path, len);
	erx_etf_put_integer(&w, mode & ~(mode_t)erx_prog_self()->umask & 07777);
	if ((status = request(ERX_PROG_REQUEST_FILE_MKDIR, &w, value, &reply)) != 0)
		return (status);
	return (done(&reply.u.file_mkdir));
}

int
erx_prog_file_unlinkat(int dirfd, const char *path, int flags)
{
	uint8_t value[VALUE_MAX];
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	size_t len;
	int status;

	if ((flags & ~AT_REMOVEDIR) != 0)
		return (-EINVAL);
	if ((status = path_check(dirfd, path, &len)) != 0)
		return (status);
	value_start(&w, value, 4, "file", "unlinkat");
	erx_etf_put_binary(&w, path, len);
	erx_etf_put_integer(&w, (flags & AT_REMOVEDIR) != 0 ? ERX_P9_AT_REMOVEDIR : 0);
	if ((status = request(ERX_PROG_REQUEST_FILE_UNLINKAT, &w, value, &reply)) != 0)
		return (status);
	return (done(&reply.u.file_unlinkat));
}

int
erx_prog_file_renameat(int fromfd, const char *from, int tofd, const char *to, unsigned int flags)
{
	uint8_t value[VALUE_MAX];
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	size_t from_len, to_len;
	int status;

	if (flags != 0)
		return (-EINVAL);
	if ((status = path_check(fromfd, from, &from_len)) != 0 || (status = path_check(tofd, to, &to_len)) != 0)
		return (status);
	value_start(&w, value, 4, "file", "renameat");
	erx_etf_put_binary(&w, from, from_len);
	erx_etf_put_binary(&w, to, to_len);
	if ((status = request(ERX_PROG_REQUEST_FILE_RENAMEAT, &w, value, &reply)) != 0)
		return (status);
	return (done(&reply.u.file_renameat));
}

int
erx_prog_file_fstatat(int dirfd, const char *path, struct stat *st, int flags)
{
	uint8_t value[VALUE_MAX];
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	size_t len;
	int status;

	if ((flags & ~(AT_SYMLINK_NOFOLLOW | AT_EMPTY_PATH | AT_NO_AUTOMOUNT)) != 0)
		return (-EINVAL);
	if ((flags & AT_EMPTY_PATH) != 0 && path != NULL && path[0] == '\0') {
		if (dirfd != AT_FDCWD)
			return (erx_prog_fd_fstat(dirfd, st));
		path = ".";
	}
	if ((status = path_check(dirfd, path, &len)) != 0)
		return (status);
	value_start(&w, value, 4, "file", "stat");
	erx_etf_put_binary(&w, path, len);
	put_link(&w, flags);
	if ((status = request(ERX_PROG_REQUEST_FILE_STAT, &w, value, &reply)) != 0)
		return (status);
	return (stat_of(&reply.u.file_stat, st));
}

int
erx_prog_file_faccessat(int dirfd, const char *path, int amode, int flags)
{
	uint8_t value[VALUE_MAX];
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	size_t len;
	int status;

	if ((flags & ~(AT_EACCESS | AT_SYMLINK_NOFOLLOW)) != 0 || (amode & ~(R_OK | W_OK | X_OK)) != 0)
		return (-EINVAL);
	if ((status = path_check(dirfd, path, &len)) != 0)
		return (status);
	value_start(&w, value, 5, "file", "access");
	erx_etf_put_binary(&w, path, len);
	erx_etf_put_integer(&w, amode);
	put_link(&w, flags);
	if ((status = request(ERX_PROG_REQUEST_FILE_ACCESS, &w, value, &reply)) != 0)
		return (status);
	return (done(&reply.u.file_access));
}

int
erx_prog_file_fchmodat(int dirfd, const char *path, mode_t mode, int flags)
{
	uint8_t value[VALUE_MAX];
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	size_t len;
	int status;

	if ((flags & ~AT_SYMLINK_NOFOLLOW) != 0)
		return (-EINVAL);
	if ((status = path_check(dirfd, path, &len)) != 0)
		return (status);
	value_start(&w, value, 5, "file", "chmod");
	erx_etf_put_binary(&w, path, len);
	erx_etf_put_integer(&w, mode & 07777);
	put_link(&w, flags);
	if ((status = request(ERX_PROG_REQUEST_FILE_CHMOD, &w, value, &reply)) != 0)
		return (status);
	return (done(&reply.u.file_chmod));
}

int
erx_prog_file_truncate(const char *path, off_t length)
{
	uint8_t value[VALUE_MAX];
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	size_t len;
	int status;

	if (length < 0)
		return (-EINVAL);
	if ((status = path_check(AT_FDCWD, path, &len)) != 0)
		return (status);
	value_start(&w, value, 4, "file", "truncate");
	erx_etf_put_binary(&w, path, len);
	erx_etf_put_integer(&w, (int64_t)length);
	if ((status = request(ERX_PROG_REQUEST_FILE_TRUNCATE, &w, value, &reply)) != 0)
		return (status);
	return (done(&reply.u.file_truncate));
}

int
erx_prog_file_fsync(erx_prog_file_t *file)
{
	uint8_t value[VALUE_MAX];
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	int status;

	value_start(&w, value, 3, "file", "fsync");
	erx_etf_put_integer(&w, file->open);
	if ((status = request(ERX_PROG_REQUEST_FILE_FSYNC, &w, value, &reply)) != 0)
		return (status);
	return (done(&reply.u.file_fsync));
}

int
erx_prog_file_ftruncate(erx_prog_file_t *file, off_t length)
{
	uint8_t value[VALUE_MAX];
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	int status;

	if (file->access == O_RDONLY)
		return (-EINVAL);
	value_start(&w, value, 4, "file", "ftruncate");
	erx_etf_put_integer(&w, file->open);
	erx_etf_put_integer(&w, (int64_t)length);
	if ((status = request(ERX_PROG_REQUEST_FILE_FTRUNCATE, &w, value, &reply)) != 0)
		return (status);
	return (done(&reply.u.file_ftruncate));
}

int
erx_prog_file_fchmod(erx_prog_file_t *file, mode_t mode)
{
	uint8_t value[VALUE_MAX];
	erx_prog_reply_t reply;
	erx_etf_writer_t w;
	int status;

	value_start(&w, value, 4, "file", "fchmod");
	erx_etf_put_integer(&w, file->open);
	erx_etf_put_integer(&w, mode & 07777);
	if ((status = request(ERX_PROG_REQUEST_FILE_FCHMOD, &w, value, &reply)) != 0)
		return (status);
	return (done(&reply.u.file_fchmod));
}

void
erx_prog_file_release(erx_prog_file_t *file)
{
	(void)clunk(file->open);
	erx_prog_pages_give(file, sizeof(*file));
}
