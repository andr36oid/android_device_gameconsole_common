/*
 * PSP disc images smaller, as CSO (version 1, the form every PSP emulator reads).
 *   andr36oid-cso pack IMAGE.iso OUT.cso    makes OUT.cso, which must not exist yet
 *   andr36oid-cso check IMAGE.iso OUT.cso   unpacks OUT.cso in memory and compares every byte
 * Prints the percentage as it goes. Exit 0 only when all of it is done and right. The image is
 * only ever read.
 */
#define _GNU_SOURCE
#define _FILE_OFFSET_BITS 64
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

#define BLOCK 2048
#define PER_JOB 512 /* blocks: 1 MB a piece */
#define THREADS 4
#define ALIGN 2 /* places are stored in fours: files up to 8 GB */
#define PLAIN 0x80000000u

struct header {
    char magic[4];
    uint32_t header_size;
    uint64_t size;
    uint32_t block;
    uint8_t version, align, reserved[2];
} __attribute__((packed));

struct job {
    int blocks, checking, bad;
    unsigned char *raw, *packed;
    size_t packed_size;
    uint32_t length[PER_JOB]; /* with PLAIN for a block that is stored as it is */
};

static int full(int fd, void *data, size_t size, off_t at, int writing) {
    char *p = data;
    while (size) {
        ssize_t n = writing ? pwrite(fd, p, size, at) : pread(fd, p, size, at);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n; at += n; size -= n;
    }
    return 0;
}

static void *work(void *arg) {
    struct job *job = arg;
    z_stream z = {0};
    size_t at = 0;
    if ((job->checking ? inflateInit2(&z, -15) : deflateInit2(&z, 9, Z_DEFLATED, -15, 9, 0)) != Z_OK) {
        job->bad = 1;
        return NULL;
    }
    for (int i = 0; i < job->blocks; i++) {
        unsigned char *raw = job->raw + (size_t)i * BLOCK, out[BLOCK];
        if (job->checking) {
            uint32_t length = job->length[i] & ~PLAIN;
            if (job->length[i] & PLAIN) {
                if (length < BLOCK || memcmp(job->packed + at, raw, BLOCK)) job->bad = 1;
            } else {
                inflateReset(&z);
                z.next_in = job->packed + at; z.avail_in = length;
                z.next_out = out; z.avail_out = BLOCK;
                if (inflate(&z, Z_FINISH) != Z_STREAM_END || z.avail_out || memcmp(out, raw, BLOCK)) job->bad = 1;
            }
            at += length;
        } else {
            deflateReset(&z);
            z.next_in = raw; z.avail_in = BLOCK;
            z.next_out = out; z.avail_out = BLOCK - 64; /* not worth unpacking for less */
            int packed = deflate(&z, Z_FINISH) == Z_STREAM_END;
            uint32_t length = packed ? BLOCK - 64 - z.avail_out : BLOCK;
            memcpy(job->packed + at, packed ? out : raw, length);
            at += length;
            while (at & ((1 << ALIGN) - 1)) { job->packed[at++] = 0; length++; }
            job->length[i] = length | (packed ? 0 : PLAIN);
        }
    }
    job->packed_size = at;
    job->checking ? inflateEnd(&z) : deflateEnd(&z);
    return NULL;
}

int main(int argc, char **argv) {
    int checking = argc == 4 && !strcmp(argv[1], "check");
    if (argc != 4 || (!checking && strcmp(argv[1], "pack"))) return 2;
    int iso = open(argv[2], O_RDONLY | O_CLOEXEC);
    int cso = open(argv[3], checking ? O_RDONLY | O_CLOEXEC : O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0660);
    struct stat st;
    if (iso < 0 || cso < 0 || fstat(iso, &st)) { perror("open"); return 1; }
    if (st.st_size == 0 || st.st_size % BLOCK || st.st_size > 4LL << 30) { fprintf(stderr, "not a PSP disc image\n"); goto fail; }
    uint32_t blocks = st.st_size / BLOCK, *index = malloc((blocks + 1) * 4ul);
    struct header want = {{'C', 'I', 'S', 'O'}, sizeof(want), st.st_size, BLOCK, 1, ALIGN, {0}}, have;
    off_t place = sizeof(want) + (blocks + 1) * 4ll;
    if (!index) goto fail;
    if (checking) {
        if (full(cso, &have, sizeof(have), 0, 0) || memcmp(&have, &want, sizeof(have))
                || full(cso, index, (blocks + 1) * 4ul, sizeof(have), 0)) { fprintf(stderr, "not its CSO\n"); goto fail; }
    }
    static struct job jobs[THREADS];
    for (int t = 0; t < THREADS; t++) {
        jobs[t].checking = checking;
        jobs[t].raw = malloc(PER_JOB * BLOCK);
        jobs[t].packed = malloc(PER_JOB * (BLOCK + 4));
        if (!jobs[t].raw || !jobs[t].packed) goto fail;
    }
    for (uint32_t at = 0, shown = 101; at < blocks; ) {
        pthread_t thread[THREADS];
        uint32_t start = at;
        int n = 0;
        for (; n < THREADS && at < blocks; n++) {
            struct job *job = &jobs[n];
            job->blocks = blocks - at < PER_JOB ? blocks - at : PER_JOB;
            if (full(iso, job->raw, (size_t)job->blocks * BLOCK, (off_t)at * BLOCK, 0)) { perror("read"); goto fail; }
            if (checking) {
                off_t from = (off_t)(index[at] & ~PLAIN) << ALIGN, to = (off_t)(index[at + job->blocks] & ~PLAIN) << ALIGN;
                if (from != place || to < from || to - from > PER_JOB * (BLOCK + 4)) { fprintf(stderr, "broken index\n"); goto fail; }
                for (int i = 0; i < job->blocks; i++) {
                    /* in 64 bits: a wrong high bit must not cancel itself out */
                    int64_t length = ((int64_t)(index[at + i + 1] & ~PLAIN) - (int64_t)(index[at + i] & ~PLAIN)) * (1 << ALIGN);
                    if (length <= 0 || length > BLOCK + 4) { fprintf(stderr, "broken index\n"); goto fail; }
                    job->length[i] = (uint32_t)length | (index[at + i] & PLAIN);
                }
                if (full(cso, job->packed, to - from, from, 0)) { perror("read"); goto fail; }
                place = to;
            }
            at += job->blocks;
            if (pthread_create(&thread[n], NULL, work, job)) goto fail;
        }
        for (int t = 0; t < n; t++) pthread_join(thread[t], NULL);
        for (int t = 0; t < n; t++) {
            if (jobs[t].bad) { fprintf(stderr, "different\n"); goto fail; }
            if (checking) continue;
            if (full(cso, jobs[t].packed, jobs[t].packed_size, place, 1)) { perror("write"); goto fail; }
            for (int i = 0; i < jobs[t].blocks; i++) {
                index[start++] = (uint32_t)(place >> ALIGN) | (jobs[t].length[i] & PLAIN);
                place += jobs[t].length[i] & ~PLAIN;
            }
        }
        uint32_t percent = (uint64_t)at * 100 / blocks;
        if (percent != shown) { printf("%u\n", shown = percent); fflush(stdout); }
    }
    if (!checking) {
        index[blocks] = place >> ALIGN;
        if (full(cso, &want, sizeof(want), 0, 1) || full(cso, index, (blocks + 1) * 4ul, sizeof(want), 1)
                || fsync(cso)) { perror("write"); goto fail; }
    } else if (fstat(cso, &st) || st.st_size != place) { fprintf(stderr, "wrong length\n"); goto fail; }
    return 0;
fail:
    if (!checking) unlink(argv[3]);
    return 1;
}
