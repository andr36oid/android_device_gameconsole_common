#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/fs.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/sysmacros.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#define F2FS_MAGIC 0xf2f52010U
#define F2FS_COMPRESSION 0x2000U
struct comp_option { uint8_t algorithm, log_cluster_size; };
#define GET_COMPRESS_OPTION _IOR(0xf5, 21, struct comp_option)

static int fail(const char *why) { fprintf(stderr, "userdata compression: %s: %s\n", why, strerror(errno)); return 1; }
static int capable(void) {
    char b[32] = {0};
    const char *path = "/sys/fs/f2fs/features/compression";
#ifdef A36_COMPRESSION_TEST
    path = getenv("A36_COMPRESSION_FEATURE");
    if (!path) return 0;
#endif
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    ssize_t n = read(fd, b, sizeof(b)-1); close(fd);
    return n > 0 && !strncmp(b, "supported", 9);
}
static uint32_t le32(const unsigned char *b) { return (uint32_t)b[0] | (uint32_t)b[1]<<8 | (uint32_t)b[2]<<16 | (uint32_t)b[3]<<24; }
static uint64_t le64(const unsigned char *b) { return le32(b) | (uint64_t)le32(b+4)<<32; }
static uint32_t crc32(const unsigned char *p, size_t n) {
    uint32_t c = ~0U;
    while (n--) { c ^= *p++; for (unsigned i=0; i<8; ++i) c = (c>>1) ^ (0xedb88320U & -(c&1)); }
    return ~c;
}
static int text_file(const char *path, char *out, size_t size) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t n = read(fd, out, size-1); close(fd);
    if (n <= 0 || (size_t)n == size-1) { errno = EINVAL; return -1; }
    out[n] = 0;
    while (n && (out[n-1] == '\n' || out[n-1] == '\r')) out[--n] = 0;
    return 0;
}
// Return absent/present/error separately: a present wrong or empty name NEVER
// falls back to GPT. Reject duplicate fields rather than selecting one of them.
static int event_value(const char *text, const char *key, char *out, size_t size) {
    int found = 0; size_t k = strlen(key);
    for (const char *p = text; *p;) {
        const char *end = strchr(p, '\n'); if (!end) end = p + strlen(p);
        size_t n = (size_t)(end-p);
        if (n >= k && !memcmp(p, key, k)) {
            if (found || n-k >= size) return -1;
            memcpy(out, p+k, n-k); out[n-k] = 0; found = 1;
        }
        p = *end ? end+1 : end;
    }
    return found;
}
static int decimal(const char *s, uint64_t *value) {
    if (!*s || strspn(s, "0123456789") != strlen(s)) return -1;
    char *end; errno = 0; unsigned long long n = strtoull(s, &end, 10);
    if (errno || *end) return -1;
    *value = n; return 0;
}
static int sys_number(const char *node, const char *field, uint64_t *value) {
    char path[PATH_MAX], text[64];
    if (snprintf(path, sizeof(path), "%s/%s", node, field) >= (int)sizeof(path)
            || text_file(path, text, sizeof(text))) return -1;
    return decimal(text, value);
}
static int gpt_userdata(int partfd, const struct stat *part, const char *text) {
    char node[PATH_MAX], parent[PATH_MAX], path[PATH_MAX], value[64];
    uint64_t number, kernel_number, first, size, capacity, partbytes;
    int diskfd = -1, ok = 0;
    if (event_value(text, "PARTN=", value, sizeof(value)) != 1
            || decimal(value, &number) || number < 1 || number > 128) goto out;
    if (snprintf(path, sizeof(path), "/sys/dev/block/%u:%u", major(part->st_rdev),
                 minor(part->st_rdev)) >= (int)sizeof(path)) goto out;
#ifdef A36_COMPRESSION_TEST
    const char *fixture = getenv("A36_COMPRESSION_PART_SYS");
    if (!fixture || snprintf(path, sizeof(path), "%s", fixture) >= (int)sizeof(path)) goto out;
#else
    // The sysfs object comes from the open block descriptor's device number,
    // never the caller's by-name link or an assumed partition slot.
#endif
    if (!realpath(path, node) || sys_number(node, "partition", &kernel_number)
            || number != kernel_number || sys_number(node, "start", &first)
            || sys_number(node, "size", &size) || !size || size > UINT64_MAX/512
            || first > UINT64_MAX-(size-1)) goto out;
    snprintf(parent, sizeof(parent), "%s", node);
    char *slash = strrchr(parent, '/'); if (!slash) goto out; *slash = 0;
    if (snprintf(path, sizeof(path), "%s/dev", parent) >= (int)sizeof(path)
            || text_file(path, value, sizeof(value))) goto out;
    unsigned maj, min; char extra;
    if (sscanf(value, "%u:%u%c", &maj, &min, &extra) != 2) goto out;
    const char *base = strrchr(parent, '/'); if (!base || !base[1]) goto out;
    if (snprintf(path, sizeof(path), "/dev/block/%s", base+1) >= (int)sizeof(path)) goto out;
#ifdef A36_COMPRESSION_TEST
    fixture = getenv("A36_COMPRESSION_DISK");
    if (!fixture || snprintf(path, sizeof(path), "%s", fixture) >= (int)sizeof(path)) goto out;
    partbytes = (uint64_t)part->st_size;
    (void)partfd;
#else
    if (ioctl(partfd, BLKGETSIZE64, &partbytes)) goto out;
#endif
    if (partbytes != size*512) goto out;
    diskfd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (diskfd < 0) goto out;
    struct stat disk;
    if (fstat(diskfd, &disk)) goto out;
#ifdef A36_COMPRESSION_TEST
    if (!S_ISREG(disk.st_mode)) goto out;
    capacity = (uint64_t)disk.st_size;
#else
    int sector;
    if (!S_ISBLK(disk.st_mode) || disk.st_rdev != makedev(maj, min)
            || ioctl(diskfd, BLKSSZGET, &sector) || sector != 512
            || ioctl(diskfd, BLKGETSIZE64, &capacity)) goto out;
#endif
    unsigned char h[512], entries[16384];
    if (capacity < 68*512 || capacity%512 || capacity > INT64_MAX
            || pread(diskfd, h, sizeof(h), 512) != sizeof(h)
            || memcmp(h, "EFI PART", 8) || le32(h+8) != 0x10000
            || le32(h+12) < 92 || le32(h+12) > 512 || le32(h+20)) goto out;
    uint32_t sum = le32(h+16); memset(h+16, 0, 4);
    if (crc32(h, le32(h+12)) != sum || le64(h+24) != 1
            || le64(h+40) < 34 || le64(h+48) < le64(h+40)
            || le64(h+48) > capacity/512-34 || le64(h+32) <= le64(h+48)
            || le64(h+32) >= capacity/512 || le32(h+80) != 128 || le32(h+84) != 128
            || le64(h+72) < 2 || le64(h+72) > le64(h+40)-32
            || pread(diskfd, entries, sizeof(entries), (off_t)(le64(h+72)*512)) != sizeof(entries)
            || crc32(entries, sizeof(entries)) != le32(h+88)) goto out;
    unsigned matches = 0;
    for (unsigned i=0; i<128; ++i) {
        const unsigned char *e = entries+i*128; unsigned used = 0;
        for (unsigned k=0; k<16; ++k) used |= e[k];
        if (!used) continue;
        uint64_t a = le64(e+32), b = le64(e+40);
        if (a < le64(h+40) || a > b || b > le64(h+48)) goto out;
        if (a == first && b == first+size-1) {
            static const unsigned char linux_type[16] = {0xaf,0x3d,0xc6,0x0f,0x83,0x84,0x72,0x47,0x8e,0x79,0x3d,0x69,0xd8,0x47,0x7d,0xe4};
            if (i+1 != number || memcmp(e, linux_type, 16)) goto out;
            for (unsigned k=0; k<36; ++k)
                if (e[56+k*2] != (k<8 ? (unsigned char)"userdata"[k] : 0) || e[57+k*2]) goto out;
            ++matches;
        } else if (a <= first+size-1 && b >= first) goto out;
    }
    ok = matches == 1;
out:
    if (diskfd >= 0) close(diskfd);
    if (!ok) errno = EINVAL;
    return ok ? 0 : -1;
}
// Only called after this helper proved the target blank and attempted mkfs.
// Remove partial superblocks so Android can take the ordinary formattable path.
static void clear_failed_format(const char *device, const struct stat *original) {
    int fd = open(device, O_WRONLY | O_NOFOLLOW | O_CLOEXEC); struct stat now;
    if (fd < 0) { perror("userdata compression: open failed-format rollback"); return; }
    if (fstat(fd, &now) || now.st_rdev != original->st_rdev
            || now.st_dev != original->st_dev || now.st_ino != original->st_ino) {
        close(fd); fprintf(stderr, "userdata compression: rollback target changed\n"); return;
    }
    unsigned char zero[4096] = {0};
    for (off_t off=0; off<1048576; off+=sizeof(zero)) {
        if (pwrite(fd, zero, sizeof(zero), off) != sizeof(zero)) {
            perror("userdata compression: rollback write"); close(fd); return;
        }
    }
    if (fsync(fd)) perror("userdata compression: rollback flush");
    close(fd);
}
static int feature(int fd) {
    unsigned char b[2184]; int found = 0;
    for (int off = 1024; off <= 5120; off += 4096) {
        if (pread(fd, b, sizeof(b), off) != sizeof(b)) return -1;
        if (le32(b) != F2FS_MAGIC) return -1;
        if ((le32(b+2180) & (F2FS_COMPRESSION | 8U)) != (F2FS_COMPRESSION | 8U)) return 0;
        ++found;
    }
    return found == 2 ? 1 : -1;
}
static int format_blank(const char *device) {
    char real[PATH_MAX];
    if (!realpath(device, real)) return fail("resolve userdata");
    device = real;
    int fd = open(device, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return fail("open userdata");
    struct stat st; if (fstat(fd, &st)) { close(fd); return fail("stat userdata"); }
    char uevent[256], text[2048] = {0};
#ifdef A36_COMPRESSION_TEST
    const char *event = getenv("A36_COMPRESSION_UEVENT");
    if (!event) { close(fd); return fail("missing test uevent"); }
    snprintf(uevent, sizeof(uevent), "%s", event);
#else
    if (!S_ISBLK(st.st_mode)) { close(fd); errno = EINVAL; return fail("userdata is not a block device"); }
    snprintf(uevent, sizeof(uevent), "/sys/dev/block/%u:%u/uevent", major(st.st_rdev), minor(st.st_rdev));
#endif
    int u = open(uevent, O_RDONLY | O_CLOEXEC);
    ssize_t n = u < 0 ? -1 : read(u, text, sizeof(text)-1); if (u >= 0) close(u);
    char name[128]; int present = n > 0 && n < (ssize_t)sizeof(text)-1
            ? event_value(text, "PARTNAME=", name, sizeof(name)) : -1;
    if (present < 0 || (present && strcmp(name, "userdata"))) {
        close(fd); errno = EINVAL; return fail("PARTNAME is not userdata");
    }
    if (!present && gpt_userdata(fd, &st, text)) {
        close(fd); return fail("GPT/sysfs identity is not userdata");
    }
    // An existing filesystem, foreign data, or incomplete nonblank format is
    // never converted/reformatted by this opt-in helper.
    unsigned char block[4096];
    for (off_t off = 0; off < 1048576; off += sizeof(block)) {
        if (pread(fd, block, sizeof(block), off) != sizeof(block)) { close(fd); return fail("read fresh userdata"); }
        for (size_t i=0; i<sizeof(block); ++i) if (block[i]) { close(fd); puts("existing userdata preserved"); return 0; }
    }
    close(fd);
    if (!capable()) { errno = ENOTSUP; return fail("kernel lacks F2FS compression"); }
    const char *mkfs = "/system/bin/make_f2fs";
#ifdef A36_COMPRESSION_TEST
    mkfs = getenv("A36_COMPRESSION_MKFS"); if (!mkfs) return fail("missing test mkfs");
#endif
    pid_t child = fork(); if (child < 0) return fail("fork make_f2fs");
    if (!child) { execl(mkfs, mkfs, "-g", "android", "-O", "extra_attr,compression", device, (char*)NULL); _exit(127); }
    int status; pid_t waited;
    do { waited = waitpid(child, &status, 0); } while (waited < 0 && errno == EINTR);
    if (waited < 0 || !WIFEXITED(status) || WEXITSTATUS(status)) {
        clear_failed_format(device, &st); errno = EIO; return fail("make_f2fs failed; restored plain-format path");
    }
    fd = open(device, O_RDONLY | O_CLOEXEC);
    int result = fd < 0 ? -1 : feature(fd); if (fd >= 0) close(fd);
    if (result != 1) {
        clear_failed_format(device, &st); errno = ENOTSUP;
        return fail("formatted filesystem lacks compression feature; restored plain-format path");
    }
    puts("fresh userdata: F2FS compression=lz4 available"); return 0;
}
static int policy(void) {
    const char *paths[] = {"/data/dalvik-cache", "/data/resource-cache"};
    struct statfs fs;
    if (statfs("/data", &fs)) return fail("statfs data");
    if ((unsigned long)fs.f_type != F2FS_MAGIC) return 0;
    // FS without the compression feature rejects SETFLAGS; it is left alone.
    for (unsigned i=0; i<sizeof(paths)/sizeof(paths[0]); ++i) {
        int fd = open(paths[i], O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0) return fail("open cache directory");
        unsigned long flags = 0;
        if (ioctl(fd, FS_IOC_GETFLAGS, &flags)) { close(fd); return fail("get cache flags"); }
        unsigned long original = flags; flags |= FS_COMPR_FL;
        if (ioctl(fd, FS_IOC_SETFLAGS, &flags)) {
            int saved = errno; close(fd);
            if (saved == EOPNOTSUPP) return 0; // existing ordinary F2FS, never convert
            errno = saved; return fail("set cache compression");
        }
        // GET_COMPRESS_OPTION accepts regular files, not directories. An
        // unnamed empty child proves inheritance without leaving a probe file.
        int probe = openat(fd, ".", O_TMPFILE | O_RDWR | O_CLOEXEC, 0600);
        struct comp_option option = {0};
        int bad = probe < 0 || ioctl(probe, GET_COMPRESS_OPTION, &option) ||
                  option.algorithm != 1 || option.log_cluster_size != 2;
        if (probe >= 0) close(probe);
        if (bad) {
            (void)ioctl(fd, FS_IOC_SETFLAGS, &original); close(fd); errno = ENOTSUP;
            return fail("cache default must be LZ4 with 16 KiB clusters");
        }
        close(fd);
    }
    return 0;
}
int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[1], "format-blank")) return format_blank(argv[2]);
    if (argc == 2 && !strcmp(argv[1], "policy")) return policy();
    fprintf(stderr, "usage: userdata-compression format-blank USERDATA | policy\n"); return 2;
}
