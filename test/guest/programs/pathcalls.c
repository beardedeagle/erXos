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
 * ".".  It removes all it made and ends with 0, or with the number of the
 * first step that does not agree.
 */

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* A path below the directory argv[1] names. */
static char paths[6][256];
enum { DIR_, FILE_, MOVED, EMPTY, FULL, INNER };
static const char *const names[] = { "", "/f", "/g", "/e", "/full", "/full/x" };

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

int
main(int argc, char **argv)
{
	struct stat st;
	char dot[300];
	size_t i;

	if (argc != 2)
		return (1);
	for (i = 0; i < sizeof(names) / sizeof(names[0]); i++)
		if (snprintf(paths[i], sizeof(paths[i]), "%s%s", argv[1], names[i]) >= (int)sizeof(paths[i]))
			return (2);
	if (mkdir(paths[DIR_], 07750) != 0)
		return (3);
	if (stat(paths[DIR_], &st) != 0 || !S_ISDIR(st.st_mode) || (st.st_mode & 07777) != 0750)
		return (4);
	if (!failed_with(mkdir(paths[DIR_], 0755), EEXIST))
		return (5);
	if (!made_file(paths[FILE_]))
		return (6);
	if (stat(paths[FILE_], &st) != 0 || !S_ISREG(st.st_mode) || st.st_size != 3)
		return (7);
	if (rename(paths[FILE_], paths[MOVED]) != 0 || !failed_with(stat(paths[FILE_], &st), ENOENT))
		return (8);
	if (lstat(paths[MOVED], &st) != 0 || st.st_size != 3)
		return (9);
	if (mkdir(paths[EMPTY], 0755) != 0 || mkdir(paths[FULL], 0755) != 0 || !made_file(paths[INNER]))
		return (10);
	if (!failed_with(rename(paths[EMPTY], paths[FULL]), ENOTEMPTY))
		return (11);
	if (!dot_of(dot, sizeof(dot), paths[EMPTY]))
		return (12);
	if (!failed_with(unlink(paths[EMPTY]), EPERM) || !failed_with(unlink(dot), EPERM))
		return (13);
	if (!failed_with(unlink("/"), EISDIR) || !failed_with(rmdir("/"), EISDIR))
		return (14);
	if (!failed_with(rmdir(paths[FULL]), ENOTEMPTY) || !failed_with(rmdir(paths[MOVED]), ENOTDIR))
		return (15);
	if (!failed_with(rmdir(dot), EINVAL))
		return (16);
	if (remove(paths[INNER]) != 0 || remove(paths[FULL]) != 0)
		return (17);
	if (unlink(paths[MOVED]) != 0 || rmdir(paths[EMPTY]) != 0 || rmdir(paths[DIR_]) != 0)
		return (18);
	if (!failed_with(stat(paths[DIR_], &st), ENOENT))
		return (19);
	return (0);
}
