#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>
#include <linux/fs.h>
#include <openssl/mem.h>

/*
 * 3dsdec publishes its finished file with renameat2(RENAME_NOREPLACE). Android reaches SD cards and the
 * shared storage through sdcardfs or FUSE, whose rename takes no flags at all: the call fails there with
 * EINVAL after the whole game was written ("publishing output failed: Invalid argument", R36 Ultra,
 * 2026-11-28). There, look whether the name is free and rename plainly. The tool already refused an
 * existing output before it started writing, so the short gap between the look and the rename only matters
 * if two copies of the same game are made at once, which the launcher never does.
 */
static int andr36oid_renameat2(int oldfd, const char *oldpath, int newfd, const char *newpath, unsigned flags) {
    int r = renameat2(oldfd, oldpath, newfd, newpath, flags);
    if (r == 0 || flags != RENAME_NOREPLACE || (errno != EINVAL && errno != ENOSYS && errno != EOPNOTSUPP)) return r;
    struct stat st;
    if (fstatat(newfd, newpath, &st, AT_SYMLINK_NOFOLLOW) == 0) { errno = EEXIST; return -1; }
    if (errno != ENOENT) return -1;
    return renameat(oldfd, oldpath, newfd, newpath);
}
#define renameat2 andr36oid_renameat2

#include "3dsdec.c"
