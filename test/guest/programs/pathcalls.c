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
#include <sys/stat.h>
#include <unistd.h>

static int failed_with(int, int);
static int made_file(const char *);
static int dot_of(char *, size_t, const char *);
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

int
main(int argc, char **argv)
{
	struct stat st;
	char dot[300];
	size_t i;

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
	if (!failed_with(rename(paths[DIR_E], paths[DIR_FULL]), ENOTEMPTY))
		return (11);
	if (!dot_of(dot, sizeof(dot), paths[DIR_E]))
		return (12);
	if (!failed_with(unlink(paths[DIR_E]), EPERM) || !failed_with(unlink(dot), EPERM))
		return (13);
	if (!failed_with(unlink("/"), EISDIR) || !failed_with(rmdir("/"), EISDIR))
		return (14);
	if (!failed_with(rmdir(paths[DIR_FULL]), ENOTEMPTY) || !failed_with(rmdir(paths[FILE_G]), ENOTDIR))
		return (15);
	if (!failed_with(rmdir(dot), EINVAL))
		return (16);
	if (remove(paths[FILE_X]) != 0 || remove(paths[DIR_FULL]) != 0)
		return (17);
	if (unlink(paths[FILE_G]) != 0 || rmdir(paths[DIR_E]) != 0 || rmdir(paths[TOP]) != 0)
		return (18);
	if (!failed_with(stat(paths[TOP], &st), ENOENT))
		return (19);
	return (0);
}
