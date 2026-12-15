/*
 * The few things andr36oid-smartcap needs from Android: properties, logcat, sleeping and
 * the clock. A host build (-DSMARTCAP_HOST) swaps them for files and FIFOs so the daemon
 * can run in tests against a fake tree:
 *   SMARTCAP_ROOT      prefix for every sysfs, /proc and /dev path (like KT_ROOT)
 *   properties         files $SMARTCAP_ROOT/props/<name>
 *   log                appended to $SMARTCAP_ROOT/smartcap.log
 *   SMARTCAP_STEP_IN   FIFO: each line read is one tick (instead of sleeping)
 *   SMARTCAP_STEP_OUT  FIFO: "done" is written after each tick
 * With the FIFOs set, the clock moves by exactly the asked sleep, so tests are exact.
 */
#ifndef SMARTCAP_PLATFORM_H
#define SMARTCAP_PLATFORM_H

#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define PLAT_PROP_MAX 92 /* PROP_VALUE_MAX, counting the end zero */

#ifndef SMARTCAP_HOST

#include <android/log.h>
#include <sys/system_properties.h>

static inline const char *plat_root(void) { return ""; }
static inline void plat_init(void) {}

static inline int plat_prop_get(const char *name, char value[PLAT_PROP_MAX])
{
    return __system_property_get(name, value);
}

static inline void plat_prop_set(const char *name, const char *value)
{
    __system_property_set(name, value);
}

__attribute__((format(printf, 1, 2))) static inline void plat_log(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    __android_log_vprint(ANDROID_LOG_INFO, "smartcap", fmt, ap);
    va_end(ap);
}

static inline long long plat_now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Sleep; a signal ends it early. Returns 1 if the daemon should stop on its own. */
static inline int plat_wait(int ms)
{
    struct timespec ts = {ms / 1000, (long)(ms % 1000) * 1000000L};
    nanosleep(&ts, NULL);
    return 0;
}

static inline void plat_tick_done(void) {}

#else /* SMARTCAP_HOST */

#include <fcntl.h>
#include <stdlib.h>

static const char *plat_root_dir = "";
static int plat_step_in = -1, plat_step_out = -1;
static long long plat_clock_ms;

static inline const char *plat_root(void) { return plat_root_dir; }

static inline void plat_init(void)
{
    const char *r = getenv("SMARTCAP_ROOT");
    if (r) plat_root_dir = r;
    const char *in = getenv("SMARTCAP_STEP_IN"), *out = getenv("SMARTCAP_STEP_OUT");
    if (in && out) {
        plat_step_in = open(in, O_RDONLY | O_CLOEXEC);
        plat_step_out = open(out, O_WRONLY | O_CLOEXEC);
    }
}

static inline int plat_prop_path(char *buf, size_t n, const char *name)
{
    return snprintf(buf, n, "%s/props/%s", plat_root_dir, name) < (int)n;
}

static inline int plat_prop_get(const char *name, char value[PLAT_PROP_MAX])
{
    char path[512];
    value[0] = 0;
    if (!plat_prop_path(path, sizeof(path), name)) return 0;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    ssize_t n = read(fd, value, PLAT_PROP_MAX - 1);
    close(fd);
    if (n < 0) n = 0;
    value[n] = 0;
    while (n > 0 && (value[n - 1] == '\n' || value[n - 1] == ' ')) value[--n] = 0;
    return (int)n;
}

static inline void plat_prop_set(const char *name, const char *value)
{
    char path[512];
    if (!plat_prop_path(path, sizeof(path), name)) return;
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) return;
    if (write(fd, value, strlen(value)) < 0) {}
    close(fd);
}

__attribute__((format(printf, 1, 2))) static inline void plat_log(const char *fmt, ...)
{
    char path[512], line[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(line, sizeof(line) - 1, fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if (n > (int)sizeof(line) - 2) n = (int)sizeof(line) - 2;
    line[n++] = '\n';
    if (snprintf(path, sizeof(path), "%s/smartcap.log", plat_root_dir) >= (int)sizeof(path)) return;
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0) return;
    if (write(fd, line, (size_t)n) < 0) {}
    close(fd);
}

static inline long long plat_now_ms(void)
{
    if (plat_step_in >= 0) return plat_clock_ms;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static inline int plat_wait(int ms)
{
    if (plat_step_in < 0) {
        struct timespec ts = {ms / 1000, (long)(ms % 1000) * 1000000L};
        nanosleep(&ts, NULL);
        return 0;
    }
    char c;
    for (;;) { /* one line = one tick */
        ssize_t n = read(plat_step_in, &c, 1);
        if (n == 0) return 1; /* the test closed the FIFO */
        if (n < 0) return errno == EINTR ? 0 : 1;
        if (c == '\n') break;
    }
    plat_clock_ms += ms;
    return 0;
}

static inline void plat_tick_done(void)
{
    if (plat_step_out >= 0 && write(plat_step_out, "done\n", 5) < 0) {}
}

#endif /* SMARTCAP_HOST */
#endif
