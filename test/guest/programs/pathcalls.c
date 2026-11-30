/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * The programs suite's program of the path calls (tools/lib/erx/programs.rb;
 * liberx/program/file.h): musl's mkdir, stat, rename, unlink, rmdir and
 * remove each reach the handler as one path request, resolved over the
 * program's namespace.  argv[1] names a directory to make, which the
 * namespace must let the program create.  Each step checks the answer
 * FreeBSD gives: mkdir's mode masked to ACCESSPERMS less the umask, EEXIST
 * for a name that exists, ENOTEMPTY for a rename onto a full directory,
 * EPERM for unlink of a directory and of a last ".", EISDIR for unlink and
 * rmdir of "/", ENOTDIR for rmdir of a file and EINVAL for rmdir of a last
 * ".".  Steps 11 to 21 check access, chmod, truncate, fsync, fdatasync,
 * ftruncate and fchmod as kern_accessat, setfmode, kern_truncate,
 * kern_ftruncate and fsync answer them (sys/kern/vfs_syscalls.c and
 * sys/kern/sys_generic.c at FreeBSD release/15.1.0): EACCES for X_OK of a
 * file with no execute bit, EINVAL for an access mode or a flag past those
 * defined, ENOENT for a missing name, EINVAL for a negative length, EISDIR
 * for truncate of a directory and EINVAL for ftruncate through an open that
 * does not write, while fsync and fchmod of such an open succeed.  It
 * removes all it made and ends with 0, or with the number of the first step
 * that does not agree.
 */

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

static int failed_with(int, int);
static int made_file(const char *);
static int dot_of(char *, size_t, const char *);
static int mode_is(const struct stat *, mode_t);
static int attribute_steps(const char *, const char *, const char *);
int main(int, char **);

/* Each path below the directory argv[1] names, by its name's index. */
enum { TOP, FILE_F, FILE_G, DIR_E, DIR_FULL, FILE_X };
static const char *const names[] = { "", "/f", "/g", "/e", "/full", "/full/x" };
static char paths[sizeof(names) / sizeof(names[0])][256];

/* Whether a call failed with the errno expected. */
static int
failed_with(int result, int expected)
{

	return (result == -1 && errno == expected);
}

static int
made_file(const char *path)
{
	int fd;

	if ((fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0644)) == -1)
		return (0);
	if (write(fd, "abc", 3) != 3)
		return (0);
	return (close(fd) == 0);
}

static int
dot_of(char *out, size_t size, const char *path)
{

	return (snprintf(out, size, "%s/.", path) < (int)size);
}

/* Whether st is a regular file of the permission bits mode. */
static int
mode_is(const struct stat *st, mode_t mode)
{

	return (S_ISREG(st->st_mode) && (st->st_mode & 07777) == mode);
}

/*
 * Steps 11 to 21 over file, a file of 3 bytes and mode 0644, dir, a
 * directory, and missing, a name that does not exist: 0 when each agrees,
 * or the number of the first that does not.
 */
static int
attribute_steps(const char *file, const char *dir, const char *missing)
{
	struct stat st;
	int fd;

	if (access(file, F_OK) != 0 || access(file, R_OK | W_OK) != 0 ||
	    faccessat(AT_FDCWD, file, R_OK, AT_EACCESS) != 0 || access(dir, X_OK) != 0)
		return (11);
	if (!failed_with(access(file, X_OK), EACCES))
		return (12);
	if (!failed_with(access(missing, F_OK), ENOENT) || !failed_with(access(file, 8), EINVAL) ||
	    !failed_with(faccessat(AT_FDCWD, file, F_OK, 0x8000), EINVAL))
		return (13);
	if (chmod(file, 0600) != 0 || stat(file, &st) != 0 || !mode_is(&st, 0600))
		return (14);
	if (!failed_with(chmod(missing, 0600), ENOENT))
		return (15);
	if (truncate(file, 10) != 0 || stat(file, &st) != 0 || st.st_size != 10)
		return (16);
	if (!failed_with(truncate(file, -1), EINVAL) || !failed_with(truncate(dir, 0), EISDIR))
		return (17);
	if ((fd = open(file, O_RDWR)) == -1)
		return (18);
	if (fsync(fd) != 0 || fdatasync(fd) != 0 || ftruncate(fd, 2) != 0 || fstat(fd, &st) != 0 ||
	    st.st_size != 2 || !failed_with(ftruncate(fd, -1), EINVAL))
		return (19);
	if (fchmod(fd, 0604) != 0 || fstat(fd, &st) != 0 || !mode_is(&st, 0604) || close(fd) != 0)
		return (20);
	if ((fd = open(file, O_RDONLY)) == -1 || !failed_with(ftruncate(fd, 0), EINVAL) ||
	    fsync(fd) != 0 || fchmod(fd, 0644) != 0 || fstat(fd, &st) != 0 || !mode_is(&st, 0644) ||
	    st.st_size != 2 || close(fd) != 0)
		return (21);
	return (0);
}

int
main(int argc, char **argv)
{
	struct stat st;
	char dot[300];
	size_t i;
	int step;

	if (argc != 2)
		return (1);
	/* The mode step's answer assumes this mask. */
	umask(022);
	for (i = 0; i < sizeof(names) / sizeof(names[0]); i++)
		if (snprintf(paths[i], sizeof(paths[i]), "%s%s", argv[1], names[i]) >= (int)sizeof(paths[i]))
			return (2);
	if (mkdir(paths[TOP], 07750) != 0)
		return (3);
	if (stat(paths[TOP], &st) != 0 || !S_ISDIR(st.st_mode) || (st.st_mode & 07777) != 0750)
		return (4);
	if (!failed_with(mkdir(paths[TOP], 0755), EEXIST))
		return (5);
	if (!made_file(paths[FILE_F]))
		return (6);
	if (stat(paths[FILE_F], &st) != 0 || !S_ISREG(st.st_mode) || st.st_size != 3)
		return (7);
	if (rename(paths[FILE_F], paths[FILE_G]) != 0 || !failed_with(stat(paths[FILE_F], &st), ENOENT))
		return (8);
	if (lstat(paths[FILE_G], &st) != 0 || st.st_size != 3)
		return (9);
	if (mkdir(paths[DIR_E], 0755) != 0 || mkdir(paths[DIR_FULL], 0755) != 0 || !made_file(paths[FILE_X]))
		return (10);
	if ((step = attribute_steps(paths[FILE_G], paths[DIR_E], paths[FILE_F])) != 0)
		return (step);
	if (!failed_with(rename(paths[DIR_E], paths[DIR_FULL]), ENOTEMPTY))
		return (22);
	if (!dot_of(dot, sizeof(dot), paths[DIR_E]))
		return (23);
	if (!failed_with(unlink(paths[DIR_E]), EPERM) || !failed_with(unlink(dot), EPERM))
		return (24);
	if (!failed_with(unlink("/"), EISDIR) || !failed_with(rmdir("/"), EISDIR))
		return (25);
	if (!failed_with(rmdir(paths[DIR_FULL]), ENOTEMPTY) || !failed_with(rmdir(paths[FILE_G]), ENOTDIR))
		return (26);
	if (!failed_with(rmdir(dot), EINVAL))
		return (27);
	if (remove(paths[FILE_X]) != 0 || remove(paths[DIR_FULL]) != 0)
		return (28);
	if (unlink(paths[FILE_G]) != 0 || rmdir(paths[DIR_E]) != 0 || rmdir(paths[TOP]) != 0)
		return (29);
	if (!failed_with(stat(paths[TOP], &st), ENOENT))
		return (30);
	return (0);
}
