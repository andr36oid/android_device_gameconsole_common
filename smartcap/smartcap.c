/*
 * andr36oid-smartcap: caps the GPU and memory clocks while a game runs, so the heat
 * budget goes to the CPU. See DESIGN.md and README.md next to this file.
 *
 * Every 500 ms: read sysfs and /proc, ask the policy (policy.c), write max_freq of the
 * GPU and dmc devfreq devices when the policy wants a different cap. Nothing else is
 * ever written: no CPU limits, voltages, trips or min_freq.
 *
 * Files are read with open/read/close into fixed buffers; nothing is allocated in the
 * loop. When no game is in front, only a handful of small files are read each tick.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "platform.h"
#include "policy.h"

#define TICK_MS 500
#define IDLE_MS 2000
#define MAPS_RESCAN_TICKS 20   /* look at RetroArch's core again every 10 s */
#define NOCORE_RESCAN_TICKS 4  /* RetroArch without a core: look again every 2 s */
#define MAX_PIDS 32
#define MAX_THREADS 512
#define PATH_LEN 256

#define PROP_SWITCH "persist.andr36oid.smartcap"
#define PROP_STATE "sys.andr36oid.smartcap.state"
#define PROP_SAVED "sys.andr36oid.smartcap.saved" /* ceilings across a daemon restart */

static volatile sig_atomic_t g_stop;

static void on_signal(int sig)
{
    (void)sig;
    g_stop = 1;
}

/* ---------- small file helpers ---------- */

static char g_root[PATH_LEN];

static int path_of(char *buf, size_t n, const char *fmt, ...) __attribute__((format(printf, 3, 4)));
static int path_of(char *buf, size_t n, const char *fmt, ...)
{
    int r = snprintf(buf, n, "%s", g_root);
    if (r < 0 || (size_t)r >= n) return 0;
    va_list ap;
    va_start(ap, fmt);
    int r2 = vsnprintf(buf + r, n - (size_t)r, fmt, ap);
    va_end(ap);
    return r2 >= 0 && (size_t)r2 < n - (size_t)r;
}

/* Read up to n-1 bytes, zero-terminated. Returns the length or -1. */
static int read_file(const char *path, char *buf, size_t n)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    size_t got = 0;
    while (got < n - 1) {
        ssize_t r = read(fd, buf + got, n - 1 - got);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) break;
        got += (size_t)r;
    }
    close(fd);
    buf[got] = 0;
    return (int)got;
}

static int read_ul(const char *path, unsigned long *v)
{
    char buf[32], *end;
    if (read_file(path, buf, sizeof(buf)) <= 0) return -1;
    errno = 0;
    unsigned long x = strtoul(buf, &end, 10);
    if (end == buf || errno) return -1;
    *v = x;
    return 0;
}

static int read_long(const char *path, long *v)
{
    char buf[32], *end;
    if (read_file(path, buf, sizeof(buf)) <= 0) return -1;
    errno = 0;
    long x = strtol(buf, &end, 10);
    if (end == buf || errno) return -1;
    *v = x;
    return 0;
}

static int write_ul(const char *path, unsigned long v)
{
    char buf[24];
    int n = snprintf(buf, sizeof(buf), "%lu\n", v);
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t r;
    do r = write(fd, buf, (size_t)n); while (r < 0 && errno == EINTR);
    int err = r != n;
    if (close(fd) < 0) err = 1;
    return err ? -1 : 0;
}

static void trim(char *s)
{
    size_t n = strlen(s);
    while (n && (s[n - 1] == '\n' || s[n - 1] == ' ' || s[n - 1] == '\r')) s[--n] = 0;
}

/* ---------- core and package classes ---------- */

/*
 * RetroArch cores by the file name before "_libretro_android.so". A name matches an
 * entry if it is the entry or starts with it followed by "_" or "-"
 * (mupen64plus_next_gles3 is mupen64plus_next). Every other core is balanced.
 */
static const struct {
    const char *core;
    sc_class cls;
} core_classes[] = {
    /* cpu-heavy: 3DS, Dreamcast, Saturn, N64, GameCube, PS2 */
    {"azahar", SC_CLASS_CPU_HEAVY},
    {"citra", SC_CLASS_CPU_HEAVY},
    {"flycast", SC_CLASS_CPU_HEAVY},
    {"deadcast", SC_CLASS_CPU_HEAVY},
    {"yabasanshiro", SC_CLASS_CPU_HEAVY},
    {"yabause", SC_CLASS_CPU_HEAVY},
    {"mupen64plus_next", SC_CLASS_CPU_HEAVY},
    {"parallel_n64", SC_CLASS_CPU_HEAVY},
    {"dolphin", SC_CLASS_CPU_HEAVY},
    {"play", SC_CLASS_CPU_HEAVY},
    {"pcsx2", SC_CLASS_CPU_HEAVY},
    /* gpu-heavy: PSP */
    {"ppsspp", SC_CLASS_GPU_HEAVY},
    {"deadstation", SC_CLASS_GPU_HEAVY},
};

/*
 * Known emulator packages (the process name before any ":"). by_core: the class comes
 * from the loaded libretro core. Anything not in this list is not a game.
 */
static const struct {
    const char *pkg;
    const char *label; /* shown as core= in the state */
    sc_class cls;
    int by_core;
} packages[] = {
    {"com.retroarch", NULL, SC_CLASS_NONE, 1},
    {"com.retroarch.aarch64", NULL, SC_CLASS_NONE, 1},
    {"com.retroarch.ra32", NULL, SC_CLASS_NONE, 1},
    {"org.ppsspp.ppsspp", "ppsspp", SC_CLASS_BALANCED, 0},
    {"org.ppsspp.ppsspp2", "ppsspp2", SC_CLASS_BALANCED, 0},
    {"org.ppsspp.ppssppgold", "ppsspp", SC_CLASS_BALANCED, 0},
    /* other standalone emulators: same classes as their cores */
    {"com.flycast.emulator", "flycast", SC_CLASS_CPU_HEAVY, 0},
    {"org.dolphinemu.dolphinemu", "dolphin", SC_CLASS_CPU_HEAVY, 0},
    {"org.azahar_emu.azahar", "azahar", SC_CLASS_CPU_HEAVY, 0},
    {"org.mupen64plusae.v3.fzurita", "mupen64plus", SC_CLASS_CPU_HEAVY, 0},
    {"org.mupen64plusae.v3.alpha", "mupen64plus", SC_CLASS_CPU_HEAVY, 0},
    {"org.uoyabause.android", "yabasanshiro", SC_CLASS_CPU_HEAVY, 0},
    {"io.recompiled.redream", "redream", SC_CLASS_CPU_HEAVY, 0},
    {"com.github.stenzek.duckstation", "duckstation", SC_CLASS_BALANCED, 0},
    {"com.dsemu.drastic", "drastic", SC_CLASS_BALANCED, 0},
};

static sc_class class_of_core(const char *core)
{
    for (size_t i = 0; i < sizeof(core_classes) / sizeof(core_classes[0]); i++) {
        size_t n = strlen(core_classes[i].core);
        if (!strncmp(core, core_classes[i].core, n) &&
            (core[n] == 0 || core[n] == '_' || core[n] == '-'))
            return core_classes[i].cls;
    }
    return SC_CLASS_BALANCED;
}

/* ---------- foreground app ---------- */

typedef struct {
    int pid;
    int pkg;            /* index in packages[], -1 = not an emulator */
    char core[32];      /* RetroArch core, "" if none loaded */
    int rescan_in;      /* ticks until the maps are read again */
} app_entry;

static app_entry g_apps[MAX_PIDS];
static int g_napps;
static char g_buf[16384]; /* shared read buffer: cgroup.procs, maps chunks */

static int package_of(int pid)
{
    char path[PATH_LEN], cmd[128];
    if (!path_of(path, sizeof(path), "/proc/%d/cmdline", pid)) return -1;
    if (read_file(path, cmd, sizeof(cmd)) <= 0) return -1;
    cmd[strcspn(cmd, ":\n")] = 0; /* the read stops at the first zero anyway */
    for (size_t i = 0; i < sizeof(packages) / sizeof(packages[0]); i++)
        if (!strcmp(cmd, packages[i].pkg)) return (int)i;
    return -1;
}

/* Find the loaded *_libretro_android.so in /proc/<pid>/maps. The last one mapped wins. */
static void scan_core(app_entry *a)
{
    static const char suffix[] = "_libretro_android.so";
    char path[PATH_LEN];
    a->core[0] = 0;
    if (!path_of(path, sizeof(path), "/proc/%d/maps", a->pid)) return;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return;
    size_t have = 0;
    for (;;) {
        ssize_t r = read(fd, g_buf + have, sizeof(g_buf) - 1 - have);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) break;
        have += (size_t)r;
        g_buf[have] = 0;
        char *line = g_buf, *nl;
        while ((nl = memchr(line, '\n', have - (size_t)(line - g_buf)))) {
            *nl = 0;
            char *hit = strstr(line, suffix);
            if (hit) {
                char *name = hit;
                while (name > line && name[-1] != '/') name--;
                size_t n = (size_t)(hit - name);
                if (n >= sizeof(a->core)) n = sizeof(a->core) - 1;
                memcpy(a->core, name, n);
                a->core[n] = 0;
            }
            line = nl + 1;
        }
        /* keep the unfinished line; a line longer than the buffer is dropped */
        size_t rest = have - (size_t)(line - g_buf);
        if (rest == sizeof(g_buf) - 1) rest = 0;
        memmove(g_buf, line, rest);
        have = rest;
    }
    close(fd);
}

/*
 * The game in front: the first top-app process that is a known emulator.
 * Returns its pid (0 if none) and fills cls and label.
 */
static int find_game(sc_class *cls, const char **label)
{
    char path[PATH_LEN];
    int pids[MAX_PIDS], npids = 0;
    *cls = SC_CLASS_NONE;
    *label = "-";
    if (path_of(path, sizeof(path), "/dev/cpuset/top-app/cgroup.procs") &&
        read_file(path, g_buf, sizeof(g_buf)) > 0) {
        char *p = g_buf;
        while (*p && npids < MAX_PIDS) {
            char *end;
            long v = strtol(p, &end, 10);
            if (end == p) break;
            if (v > 0) pids[npids++] = (int)v;
            p = end;
        }
    }

    /* keep the cache for pids still in front, look up new ones */
    app_entry next[MAX_PIDS];
    int nnext = 0;
    for (int i = 0; i < npids; i++) {
        app_entry *old = NULL;
        for (int j = 0; j < g_napps; j++)
            if (g_apps[j].pid == pids[i]) old = &g_apps[j];
        if (old) {
            next[nnext++] = *old;
        } else {
            app_entry e = {.pid = pids[i], .pkg = package_of(pids[i]), .core = "", .rescan_in = 0};
            next[nnext++] = e;
        }
    }
    memcpy(g_apps, next, sizeof(next[0]) * (size_t)nnext);
    g_napps = nnext;

    for (int i = 0; i < g_napps; i++) {
        app_entry *a = &g_apps[i];
        if (a->pkg < 0) continue;
        if (!packages[a->pkg].by_core) {
            *cls = packages[a->pkg].cls;
            *label = packages[a->pkg].label;
            return a->pid;
        }
        if (a->rescan_in-- <= 0) {
            scan_core(a);
            a->rescan_in = a->core[0] ? MAPS_RESCAN_TICKS : NOCORE_RESCAN_TICKS;
        }
        if (!a->core[0]) continue; /* RetroArch menu, no core: not a game */
        *cls = class_of_core(a->core);
        *label = a->core;
        return a->pid;
    }
    return 0;
}

/* ---------- busiest game thread ---------- */

static struct {
    int pid;
    long long when_ms;
    int n;
    int tid[MAX_THREADS];
    unsigned long long ticks[MAX_THREADS];
} g_thr;

static long g_clk_tck = 100;

static void threads_reset(void) { g_thr.pid = 0; g_thr.n = 0; }

/* utime + stime of one thread, from fields 14 and 15 of its stat (after the comm). */
static int thread_ticks(int pid, int tid, unsigned long long *out)
{
    char path[PATH_LEN], buf[512];
    if (!path_of(path, sizeof(path), "/proc/%d/task/%d/stat", pid, tid)) return -1;
    if (read_file(path, buf, sizeof(buf)) <= 0) return -1;
    char *p = strrchr(buf, ')');
    if (!p) return -1;
    p++;
    for (int field = 2; field < 13; field++) { /* skip state .. cmajflt (fields 3-13) */
        p = strchr(p + 1, ' ');
        if (!p) return -1;
    }
    char *end;
    unsigned long long ut = strtoull(p, &end, 10);
    if (end == p) return -1;
    unsigned long long st = strtoull(end, &p, 10);
    if (p == end) return -1;
    *out = ut + st;
    return 0;
}

/* Busiest thread since the last call, in % of one core; -1 on the first look. */
static int busiest_thread(int pid)
{
    char path[PATH_LEN];
    long long now = plat_now_ms();
    if (!path_of(path, sizeof(path), "/proc/%d/task", pid)) return -1;
    DIR *d = opendir(path);
    if (!d) {
        threads_reset();
        return -1;
    }
    static int tid[MAX_THREADS];
    static unsigned long long ticks[MAX_THREADS];
    int n = 0;
    unsigned long long best = 0;
    int have_prev = g_thr.pid == pid && g_thr.n > 0;
    struct dirent *de;
    while ((de = readdir(d)) && n < MAX_THREADS) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        int t = atoi(de->d_name);
        unsigned long long v;
        if (thread_ticks(pid, t, &v)) continue;
        tid[n] = t;
        ticks[n] = v;
        n++;
        if (!have_prev) continue;
        for (int j = 0; j < g_thr.n; j++) {
            if (g_thr.tid[j] != t) continue;
            if (v > g_thr.ticks[j] && v - g_thr.ticks[j] > best) best = v - g_thr.ticks[j];
            break;
        }
    }
    closedir(d);
    long long dt = now - g_thr.when_ms;
    memcpy(g_thr.tid, tid, sizeof(tid[0]) * (size_t)n);
    memcpy(g_thr.ticks, ticks, sizeof(ticks[0]) * (size_t)n);
    g_thr.n = n;
    g_thr.when_ms = now;
    int was_same = g_thr.pid == pid;
    g_thr.pid = pid;
    if (!have_prev || !was_same || dt <= 0) return -1;
    long long pct = (long long)best * 100 * 1000 / (g_clk_tck * dt);
    return pct > 100 ? 100 : (int)pct;
}

/* ---------- devices ---------- */

typedef struct {
    const char *name; /* devfreq name */
    const char *tag;  /* gpu, dmc */
    char dir[PATH_LEN];
    sc_dev_input in;
} device;

static device g_dev[SC_NDEV] = {
    {.name = "ff400000.gpu", .tag = "gpu"},
    {.name = "dmc", .tag = "dmc"},
};

static void sort_ul(unsigned long *a, int n)
{
    for (int i = 1; i < n; i++)
        for (int j = i; j > 0 && a[j - 1] > a[j]; j--) {
            unsigned long t = a[j];
            a[j] = a[j - 1];
            a[j - 1] = t;
        }
}

static int dev_file(const device *dv, const char *file, char *path)
{
    return snprintf(path, PATH_LEN, "%s/%s", dv->dir, file) < PATH_LEN;
}

static void device_setup(device *dv)
{
    char path[PATH_LEN], buf[512];
    memset(&dv->in, 0, sizeof(dv->in));
    dv->in.load = -1;
    if (!path_of(dv->dir, sizeof(dv->dir), "/sys/class/devfreq/%s", dv->name)) return;
    if (!dev_file(dv, "available_frequencies", path) || read_file(path, buf, sizeof(buf)) <= 0) return;
    char *p = buf;
    while (dv->in.nfreqs < SC_MAX_FREQS) {
        char *end;
        unsigned long f = strtoul(p, &end, 10);
        if (end == p) break;
        if (f) dv->in.freqs[dv->in.nfreqs++] = f;
        p = end;
    }
    sort_ul(dv->in.freqs, dv->in.nfreqs);
}

/*
 * Thermal devfreq cooling devices (type thermal-devfreq-N) that some thermal zone uses
 * (a thermal_zoneN/cdevK link points at them). They have no link to their devfreq, so
 * there is no fixed mapping: a device's lower max_freq read is explained when any of them
 * with as many states as the device has frequencies holds state s > 0 and the device's
 * s-th frequency, counted from the top, equals the read. Unbound ones are ignored.
 */
#define MAX_CDEVS 8
static struct {
    char cur_state[PATH_LEN];
    int nstates; /* max_state + 1 */
} g_cdev[MAX_CDEVS];
static int g_ncdev;

static int cdev_bound(int idx)
{
    char path[PATH_LEN], link[PATH_LEN], want[32];
    snprintf(want, sizeof(want), "cooling_device%d", idx);
    for (int z = 0; z < 64; z++) {
        if (!path_of(path, sizeof(path), "/sys/class/thermal/thermal_zone%d", z) || access(path, F_OK))
            continue;
        for (int k = 0; k < 64; k++) {
            if (!path_of(path, sizeof(path), "/sys/class/thermal/thermal_zone%d/cdev%d", z, k)) break;
            ssize_t n = readlink(path, link, sizeof(link) - 1);
            if (n < 0) break;
            link[n] = 0;
            const char *base = strrchr(link, '/');
            base = base ? base + 1 : link;
            if (!strcmp(base, want)) return 1;
        }
    }
    return 0;
}

static void cooling_setup(void)
{
    char path[PATH_LEN], buf[64];
    g_ncdev = 0;
    for (int i = 0; i < 64 && g_ncdev < MAX_CDEVS; i++) {
        if (!path_of(path, sizeof(path), "/sys/class/thermal/cooling_device%d/type", i)) break;
        if (read_file(path, buf, sizeof(buf)) <= 0) continue;
        if (strncmp(buf, "thermal-devfreq", 15)) continue;
        unsigned long maxst;
        if (!path_of(path, sizeof(path), "/sys/class/thermal/cooling_device%d/max_state", i) ||
            read_ul(path, &maxst) || maxst >= SC_MAX_FREQS)
            continue;
        if (!cdev_bound(i)) continue;
        if (!path_of(g_cdev[g_ncdev].cur_state, PATH_LEN, "/sys/class/thermal/cooling_device%d/cur_state", i))
            continue;
        g_cdev[g_ncdev++].nstates = (int)maxst + 1;
    }
}

/* Only when the read is under what we wrote: the frequencies bound cooling devices hold now. */
static void thermal_candidates(sc_dev_input *in)
{
    in->nthermal = 0;
    for (int c = 0; c < g_ncdev && in->nthermal < SC_MAX_THERMAL; c++) {
        unsigned long st;
        if (g_cdev[c].nstates != in->nfreqs || read_ul(g_cdev[c].cur_state, &st)) continue;
        if (st == 0 || st >= (unsigned long)in->nfreqs) continue;
        in->thermal[in->nthermal++] = in->freqs[in->nfreqs - 1 - (int)st];
    }
}

/* Per tick. full = also the load (only needed while a game runs). written = what we own. */
static void device_read(device *dv, int full, unsigned long written)
{
    char path[PATH_LEN], buf[64];
    sc_dev_input *in = &dv->in;
    if (!in->nfreqs) return;
    in->file_max = 0;
    if (dev_file(dv, "max_freq", path)) read_ul(path, &in->file_max);
    in->nthermal = 0;
    if (in->file_max && in->file_max < written) thermal_candidates(in);
    in->load = -1;
    in->cur = 0;
    if (!full) return;
    in->min_freq = 0;
    if (dev_file(dv, "min_freq", path)) read_ul(path, &in->min_freq);
    /* "load" reads "busy@freqHz", e.g. 36@520000000Hz */
    if (dev_file(dv, "load", path) && read_file(path, buf, sizeof(buf)) > 0) {
        char *end;
        long l = strtol(buf, &end, 10);
        if (end != buf && l >= 0 && l <= 100) {
            in->load = (int)l;
            if (*end == '@') in->cur = strtoul(end + 1, NULL, 10);
        }
    }
    if (!in->cur && dev_file(dv, "cur_freq", path)) read_ul(path, &in->cur);
}

/* ---------- thermal and CPU ---------- */

static char g_temp_path[PATH_LEN], g_trip_path[PATH_LEN];
static char g_cpu_max_path[PATH_LEN];
static unsigned long g_cpu_hw_max;

static void thermal_setup(void)
{
    char path[PATH_LEN], buf[64];
    g_temp_path[0] = g_trip_path[0] = 0;
    for (int i = 0; i < 64; i++) {
        if (!path_of(path, sizeof(path), "/sys/class/thermal/thermal_zone%d/type", i)) break;
        if (read_file(path, buf, sizeof(buf)) <= 0) continue;
        trim(buf);
        if (strcmp(buf, "soc-thermal")) continue;
        path_of(g_temp_path, sizeof(g_temp_path), "/sys/class/thermal/thermal_zone%d/temp", i);
        path_of(g_trip_path, sizeof(g_trip_path), "/sys/class/thermal/thermal_zone%d/trip_point_0_temp", i);
        break;
    }
    path_of(g_cpu_max_path, sizeof(g_cpu_max_path), "/sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq");
    if (path_of(path, sizeof(path), "/sys/devices/system/cpu/cpufreq/policy0/cpuinfo_max_freq"))
        read_ul(path, &g_cpu_hw_max);
}

static void read_heat(sc_input *in)
{
    long t, trip;
    in->temp_valid = g_temp_path[0] && !read_long(g_temp_path, &t) && !read_long(g_trip_path, &trip);
    if (in->temp_valid) {
        in->temp_mc = (int)t;
        in->trip0_mc = (int)trip;
    }
    in->cpu_hw_max_khz = g_cpu_hw_max;
    in->cpu_max_khz = 0;
    read_ul(g_cpu_max_path, &in->cpu_max_khz);
}

/* ---------- the daemon ---------- */

static sc_state g_st;
static char g_state_prop[PLAT_PROP_MAX];
static char g_saved_prop[PLAT_PROP_MAX];
static unsigned long g_failed_value[SC_NDEV]; /* a write that failed, logged once */

/*
 * State for getprop. While a game runs it ends with the game's busiest thread (in 10 %
 * steps, so the property does not change every tick) and the CPU max in MHz; these are
 * the inputs of rule 3. A very long core name can cut them off; the rest always fits.
 */
static void publish(const char *label, sc_class cls, const char *why, int busy, unsigned long cpu_khz)
{
    char s[160], tail[40] = ""; /* formatted wide, then cut to what a property holds */
    if (cls != SC_CLASS_NONE) {
        if (busy >= 0)
            snprintf(tail, sizeof(tail), " busy=%d cpu=%lu", busy / 10 * 10, cpu_khz / 1000);
        else
            snprintf(tail, sizeof(tail), " busy=- cpu=%lu", cpu_khz / 1000);
    }
    snprintf(s, sizeof(s), "gpu=%lu/%lu dmc=%lu/%lu core=%.24s %s why=%s%s",
             g_st.dev[SC_GPU].cap / 1000000, g_st.dev[SC_GPU].ceiling / 1000000,
             g_st.dev[SC_DMC].cap / 1000000, g_st.dev[SC_DMC].ceiling / 1000000,
             label, sc_class_name(cls), why, tail);
    s[PLAT_PROP_MAX - 1] = 0;
    if (strcmp(s, g_state_prop)) {
        memcpy(g_state_prop, s, PLAT_PROP_MAX);
        plat_prop_set(PROP_STATE, s);
    }
    /* what we own, so a restarted daemon does not take its own cap for a ceiling */
    snprintf(s, sizeof(s), "%lu %lu %lu %lu", g_st.dev[SC_GPU].ceiling, g_st.dev[SC_GPU].written,
             g_st.dev[SC_DMC].ceiling, g_st.dev[SC_DMC].written);
    s[PLAT_PROP_MAX - 1] = 0;
    if (strcmp(s, g_saved_prop)) {
        memcpy(g_saved_prop, s, PLAT_PROP_MAX);
        plat_prop_set(PROP_SAVED, s);
    }
}

/* Start from the files; if a previous run of ours left a cap there, take its ceiling back. */
static void state_start(void)
{
    sc_input in;
    memset(&in, 0, sizeof(in));
    for (int d = 0; d < SC_NDEV; d++) {
        device_read(&g_dev[d], 0, 0);
        in.dev[d] = g_dev[d].in;
    }
    in.cpu_hw_max_khz = g_cpu_hw_max;
    memset(&g_st, 0, sizeof(g_st));
    sc_state_init(&g_st, &in);
    char v[PLAT_PROP_MAX];
    unsigned long s[4];
    if (plat_prop_get(PROP_SAVED, v) > 0 && sscanf(v, "%lu %lu %lu %lu", &s[0], &s[1], &s[2], &s[3]) == 4) {
        for (int d = 0; d < SC_NDEV; d++) {
            unsigned long ceil = s[2 * d], wrote = s[2 * d + 1];
            sc_dev_state *ds = &g_st.dev[d];
            if (in.dev[d].nfreqs && wrote && in.dev[d].file_max == wrote && ceil > wrote) {
                ds->ceiling = ceil;
                plat_log("%s: cap %lu from an earlier run, ceiling %lu", g_dev[d].tag, wrote, ceil);
            }
        }
    }
    memset(g_failed_value, 0, sizeof(g_failed_value));
}

static void apply(const sc_output *out)
{
    char path[PATH_LEN];
    for (int d = 0; d < SC_NDEV; d++) {
        unsigned long want = out->cap[d];
        if (!want || want == g_st.dev[d].written) continue;
        if (dev_file(&g_dev[d], "max_freq", path) && !write_ul(path, want)) {
            sc_wrote(&g_st, (sc_dev_id)d, want);
            g_failed_value[d] = 0;
        } else {
            if (g_failed_value[d] != want)
                plat_log("%s: writing max_freq %lu failed (%s)", g_dev[d].tag, want, strerror(errno));
            g_failed_value[d] = want;
            sc_wrote(&g_st, (sc_dev_id)d, g_st.dev[d].written); /* the file keeps the old value */
        }
    }
}

/* Caps back to the ceilings (only files that still hold our value). */
static void restore(void)
{
    sc_input in;
    sc_output out;
    memset(&in, 0, sizeof(in));
    for (int d = 0; d < SC_NDEV; d++) {
        device_read(&g_dev[d], 0, g_st.dev[d].written);
        in.dev[d] = g_dev[d].in;
    }
    in.enabled = 0;
    in.cpu_hw_max_khz = g_cpu_hw_max;
    sc_decide(&g_st, &in, &out);
    apply(&out);
}

static int switched_off(void)
{
    char v[PLAT_PROP_MAX];
    return plat_prop_get(PROP_SWITCH, v) > 0 && !strcmp(v, "off");
}

int main(void)
{
    plat_init();
    snprintf(g_root, sizeof(g_root), "%s", plat_root());
    long tck = sysconf(_SC_CLK_TCK);
    if (tck > 0) g_clk_tck = tck;

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal; /* no SA_RESTART: a signal ends the sleep */
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);

    for (int d = 0; d < SC_NDEV; d++) device_setup(&g_dev[d]);
    cooling_setup();
    thermal_setup();
    plat_log("start: gpu %d steps, dmc %d steps, soc-thermal %s, %d bound devfreq cooling devices",
             g_dev[SC_GPU].in.nfreqs, g_dev[SC_DMC].in.nfreqs, g_temp_path[0] ? "found" : "missing",
             g_ncdev);

    /* on = the state follows the files; off = switched off, caps given back, hands off */
    state_start();
    int on = 1;
    int first = 1;
    unsigned long last_cap[SC_NDEV] = {g_st.dev[SC_GPU].cap, g_st.dev[SC_DMC].cap};

    while (!g_stop) {
        if (plat_wait(first ? 0 : on ? TICK_MS : IDLE_MS)) break;
        if (g_stop) break;
        first = 0;

        if (switched_off()) {
            if (on) {
                restore();
                plat_log("switched off: gpu %lu dmc %lu", g_st.dev[SC_GPU].cap, g_st.dev[SC_DMC].cap);
                publish("-", SC_CLASS_NONE, "off", -1, 0);
                threads_reset();
                on = 0;
            }
            plat_tick_done();
            continue;
        }
        if (!on) {
            state_start();
            for (int d = 0; d < SC_NDEV; d++) last_cap[d] = g_st.dev[d].cap;
            on = 1;
        }

        sc_input in;
        memset(&in, 0, sizeof(in));
        in.enabled = 1;
        const char *label;
        int pid = find_game(&in.cls, &label);
        int game = in.cls != SC_CLASS_NONE;
        if (game) read_heat(&in);
        int warm = game && in.temp_valid && in.temp_mc >= in.trip0_mc - SC_COOL_MARGIN_MC;
        for (int d = 0; d < SC_NDEV; d++) {
            device_read(&g_dev[d], game, g_st.dev[d].written);
            in.dev[d] = g_dev[d].in;
        }
        /* thread times only matter when warm; skipping them keeps cool play cheap */
        if (warm) {
            in.game_busy = busiest_thread(pid);
        } else {
            in.game_busy = -1;
            threads_reset();
        }

        sc_output out;
        sc_decide(&g_st, &in, &out);
        apply(&out);
        if (g_st.dev[SC_GPU].cap != last_cap[SC_GPU] || g_st.dev[SC_DMC].cap != last_cap[SC_DMC]) {
            plat_log("gpu %lu->%lu dmc %lu->%lu core=%s %s why=%s temp=%d cpu=%lu busy=%d gpuload=%d dmcload=%d",
                     last_cap[SC_GPU] / 1000000, g_st.dev[SC_GPU].cap / 1000000,
                     last_cap[SC_DMC] / 1000000, g_st.dev[SC_DMC].cap / 1000000, label,
                     sc_class_name(in.cls), out.why, in.temp_valid ? in.temp_mc / 1000 : -1,
                     in.cpu_max_khz / 1000, in.game_busy, in.dev[SC_GPU].load, in.dev[SC_DMC].load);
            for (int d = 0; d < SC_NDEV; d++) last_cap[d] = g_st.dev[d].cap;
        }
        publish(label, in.cls, out.why, in.game_busy, in.cpu_max_khz);
        plat_tick_done();
    }

    if (on) restore();
    publish("-", SC_CLASS_NONE, "stopped", -1, 0);
    plat_log("stopped: gpu %lu dmc %lu", g_st.dev[SC_GPU].cap, g_st.dev[SC_DMC].cap);
    return 0;
}
