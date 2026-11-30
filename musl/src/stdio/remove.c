/* Modified by erXos: remove() of a directory falls back to rmdir when unlink answers EPERM, FreeBSD's answer. */
#include <stdio.h>
#include <errno.h>
#include <fcntl.h>
#include "syscall.h"

int remove(const char *path)
{
#ifdef SYS_unlink
	int r = __syscall(SYS_unlink, path);
#else
	int r = __syscall(SYS_unlinkat, AT_FDCWD, path, 0);
#endif
	/* erXos: unlink of a directory is EPERM, as on FreeBSD; a file that is no
	 * directory keeps unlink's own error. */
	if (r==-EISDIR || r==-EPERM) {
#ifdef SYS_rmdir
		int d = __syscall(SYS_rmdir, path);
#else
		int d = __syscall(SYS_unlinkat, AT_FDCWD, path, AT_REMOVEDIR);
#endif
		if (d!=-ENOTDIR) r = d;
	}
	return __syscall_ret(r);
}
