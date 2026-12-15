/*
 * pmn-guard: the "always get back to Android" input watcher.
 *
 * Reads every /dev/input/event* node next to the port (no grab, the port keeps
 * its input). Exits when the user asks to leave:
 *   exit 10  the exit chord was held for HOLD_MS (default Select + Start, 2 s)
 *   exit 11  the power key was pressed
 *   exit 12  the parent went away
 *   exit 13  available memory remained below the freeze reserve
 * The broker treats any exit as "end the session and restore Android".
 *
 *   pmn-guard [-a CODE] [-b CODE] [-t HOLD_MS] [-PV] [-m STATE] [-k KMS] [-M KIB]
 *   -P ignores the power key. -m enables the RK817 audio controls.
 *   -V tests the volume chord on boards with dedicated volume keys.
 *   -M checks available memory, pages out stopped apps and enforces the reserve.
 */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>
#include <linux/input.h>
#include <sound/asound.h>

/* Android 11's headers can predate these arm64 kernel interfaces. */
#ifndef __NR_pidfd_send_signal
#define __NR_pidfd_send_signal 424
#endif
#ifndef __NR_pidfd_open
#define __NR_pidfd_open 434
#endif

#define MAXDEV 32
#define REPEAT_DELAY_MS 400
#define REPEAT_INTERVAL_MS 100
#define BITS_PER_WORD (8 * sizeof(unsigned long))
#define WORDS(max) (1 + (max) / BITS_PER_WORD)

enum route { SPEAKER, HEADPHONES, BOTH };

struct audio {
    int fd, index, max, headphone_limit, speaker_attenuation, headphone_attenuation;
    unsigned off, speaker, headphones, both;
    bool forced, plugged;
    int indicator;
    const char *state;
    struct snd_ctl_elem_id path, volume, master;
};

static int start_indicator(const char *kms) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, pair) < 0) return -1;
    signal(SIGCHLD, SIG_IGN);
    pid_t pid = fork();
    if (pid == 0) {
        if (dup2(pair[1], STDIN_FILENO) >= 0) execl(kms, kms, "volume-bar", (char *)NULL);
        _exit(127);
    }
    close(pair[1]);
    if (pid > 0) return pair[0];
    close(pair[0]);
    return -1;
}

struct input_state {
    bool jack;
    unsigned volume_modifier;
    int volume_button;
    long next_repeat;
};

static long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

static bool bit(const unsigned long *values, unsigned code) {
    return (values[code / BITS_PER_WORD] >> (code % BITS_PER_WORD)) & 1UL;
}

static bool headphone_device(int fd) {
    unsigned long switches[WORDS(SW_MAX)] = {0};
    char name[96] = {0};
    return ioctl(fd, EVIOCGNAME(sizeof name), name) >= 0 &&
        (strcmp(name, "rockchip-rk817 Headphones") == 0 ||
         strcmp(name, "rockchip,rk817-codec Headphones") == 0) &&
        ioctl(fd, EVIOCGBIT(EV_SW, sizeof switches), switches) >= 0 &&
        bit(switches, SW_HEADPHONE_INSERT);
}

static int headphone_state(int fd) {
    unsigned long switches[WORDS(SW_MAX)] = {0};
    if (ioctl(fd, EVIOCGSW(sizeof switches), switches) < 0) return -1;
    return bit(switches, SW_HEADPHONE_INSERT);
}

static int control(int fd, const char *name, int type, unsigned count,
                   struct snd_ctl_elem_info *info) {
    memset(info, 0, sizeof *info);
    info->id.iface = SNDRV_CTL_ELEM_IFACE_MIXER;
    snprintf((char *)info->id.name, sizeof info->id.name, "%s", name);
    return ioctl(fd, SNDRV_CTL_IOCTL_ELEM_INFO, info) >= 0 &&
        info->type == type && info->count == count &&
        (info->access & SNDRV_CTL_ELEM_ACCESS_WRITE) ? 0 : -1;
}

static int write_integer(int fd, struct snd_ctl_elem_id id, int value) {
    struct snd_ctl_elem_value data = {.id = id};
    data.value.integer.value[0] = value;
    data.value.integer.value[1] = value;
    return ioctl(fd, SNDRV_CTL_IOCTL_ELEM_WRITE, &data);
}

static int write_route(int fd, struct snd_ctl_elem_id id, unsigned value) {
    struct snd_ctl_elem_value data = {.id = id};
    if (ioctl(fd, SNDRV_CTL_IOCTL_ELEM_READ, &data) < 0) return -1;
    if (data.value.enumerated.item[0] == value) return 0;
    data.value.enumerated.item[0] = value;
    return ioctl(fd, SNDRV_CTL_IOCTL_ELEM_WRITE, &data);
}

/* Interpolate the installed R36 media curves. The DAC's step is 0.375 dB.
 * Round toward less gain, then add the attenuation the Android HAL uses. */
static int codec_level(int index, int max, enum route route, int base) {
    static const int position[] = {1, 20, 60, 100};
    static const int speaker[] = {4800, 3000, 1200, 0};
    static const int headphones[] = {6000, 4200, 1800, 0};
    const int *curve = route == SPEAKER ? speaker : headphones;
    if (index <= 0) return 0;
    int point = 100 * index / max;
    int attenuation = 0;
    for (unsigned i = 1; i < sizeof position / sizeof *position; i++) {
        if (point <= position[i]) {
            int width = position[i] - position[i - 1];
            attenuation = curve[i] +
                ((curve[i - 1] - curve[i]) * (position[i] - point) + width - 1) / width;
            break;
        }
    }
    int value = 255 - base - (attenuation * 2 + 74) / 75;
    return value > 0 ? value : 0;
}

static int parse_level(const char *text, int min, int max) {
    char *end;
    long value = strtol(text, &end, 10);
    return end != text && !*end && value >= min && value <= max ? (int)value : -1;
}

static int restore_audio(const char *route, const char *left, const char *right,
                         const char *enabled) {
    int l = parse_level(left, 0, 255);
    int r = parse_level(right, 0, 255);
    int on = parse_level(enabled, 0, 1);
    if (l < 0 || r < 0 || on < 0) return 2;
    int fd = open("/dev/snd/controlC0", O_RDWR | O_CLOEXEC);
    if (fd < 0) return 2;
    int rc = 2;
    struct snd_ctl_elem_info path, volume, master;
    if (control(fd, "Playback Path", SNDRV_CTL_ELEM_TYPE_ENUMERATED, 1, &path) ||
        control(fd, "Master Playback Volume", SNDRV_CTL_ELEM_TYPE_INTEGER, 2, &volume) ||
        control(fd, "Playback Hardware Master Switch", SNDRV_CTL_ELEM_TYPE_BOOLEAN, 1, &master) ||
        volume.value.integer.min != 0 || volume.value.integer.max != 255) goto done;
    int off = -1, saved = -1;
    unsigned items = path.value.enumerated.items;
    for (unsigned i = 0; i < items; ++i) {
        path.value.enumerated.item = i;
        if (ioctl(fd, SNDRV_CTL_IOCTL_ELEM_INFO, &path) < 0) goto done;
        const char *name = (const char *)path.value.enumerated.name;
        if (!strcmp(name, "OFF")) off = (int)i;
        if (!strcmp(name, route)) saved = (int)i;
    }
    struct snd_ctl_elem_value stereo = {.id = volume.id};
    stereo.value.integer.value[0] = l;
    stereo.value.integer.value[1] = r;
    if (off >= 0 && saved >= 0 && !write_route(fd, path.id, (unsigned)off) &&
        ioctl(fd, SNDRV_CTL_IOCTL_ELEM_WRITE, &stereo) >= 0 &&
        write_integer(fd, master.id, on) >= 0 && !write_route(fd, path.id, (unsigned)saved))
        rc = 0;
done:
    close(fd);
    return rc;
}

static int convert_volume(char **argv) {
    int max = parse_level(argv[3], 1, 100);
    int base = parse_level(argv[4], 3, 255);
    enum route route = strcmp(argv[5], "SPK") == 0 ? SPEAKER : HEADPHONES;
    if (max < 0 || base < 0 ||
        (route == HEADPHONES && strcmp(argv[5], "HP") && strcmp(argv[5], "SPK_HP"))) return 2;
    if (strcmp(argv[1], "--codec-level") == 0) {
        int index = parse_level(argv[2], 0, max);
        if (index < 0) return 2;
        printf("%d\n", codec_level(index, max, route, base));
    } else {
        int codec = parse_level(argv[2], 0, 255);
        if (codec < 0) return 2;
        int closest = 0, difference = INT_MAX;
        for (int i = 0; i <= max; i++) {
            int distance = abs(codec_level(i, max, route, base) - codec);
            if (distance < difference) {
                closest = i;
                difference = distance;
            }
        }
        printf("%d\n", closest);
    }
    return 0;
}

static enum route audio_route(const struct audio *audio) {
    if (audio->forced) return BOTH;
    return audio->plugged ? HEADPHONES : SPEAKER;
}

static int audio_limit(const struct audio *audio) {
    return audio_route(audio) == SPEAKER ? audio->max : audio->headphone_limit;
}

static int apply_audio(struct audio *audio, const char *why) {
    enum route route = audio_route(audio);
    int limit = audio_limit(audio);
    if (audio->index > limit) audio->index = limit;
    int base = route == SPEAKER ? audio->speaker_attenuation : audio->headphone_attenuation;
    int value = codec_level(audio->index, audio->max, route, base);
    unsigned path = audio->index == 0 ? audio->off :
        route == SPEAKER ? audio->speaker : route == HEADPHONES ? audio->headphones : audio->both;
    if (write_integer(audio->fd, audio->volume, value) < 0 ||
        write_route(audio->fd, audio->path, path) < 0) return -1;
    printf("audio event=%s ms=%ld level=%d/%d limit=%d codec=%d route=%s jack=%d\n",
           why, now_ms(), audio->index, audio->max, limit, value,
           audio->index == 0 ? "OFF" : route == SPEAKER ? "SPK" : route == HEADPHONES ? "HP" : "SPK_HP",
           audio->plugged);
    fflush(stdout);
    return 0;
}

static int start_audio(struct audio *audio, const char *state) {
    char filename[512];
    snprintf(filename, sizeof filename, "%s/audio.plan", state);
    FILE *plan = fopen(filename, "re");
    if (!plan) return -1;
    int forced;
    int got = fscanf(plan, "%d%d%d%d%d%d", &audio->index, &audio->max, &audio->headphone_limit,
                     &audio->speaker_attenuation, &audio->headphone_attenuation, &forced);
    fclose(plan);
    if (got != 6 || audio->max < 1 || audio->max > 100 || audio->index < 0 ||
        audio->index > audio->max || audio->headphone_limit < 0 || audio->headphone_limit > audio->max ||
        audio->speaker_attenuation < 3 || audio->speaker_attenuation > 255 ||
        audio->headphone_attenuation < 3 || audio->headphone_attenuation > 255) return -1;
    audio->forced = forced == 1;
    audio->fd = open("/dev/snd/controlC0", O_RDWR | O_CLOEXEC);
    if (audio->fd < 0) return -1;
    struct snd_ctl_elem_info info;
    if (control(audio->fd, "Master Playback Volume", SNDRV_CTL_ELEM_TYPE_INTEGER, 2, &info) < 0 ||
        info.value.integer.min != 0 || info.value.integer.max != 255) return -1;
    audio->volume = info.id;
    if (control(audio->fd, "Playback Hardware Master Switch", SNDRV_CTL_ELEM_TYPE_BOOLEAN, 1, &info) < 0)
        return -1;
    audio->master = info.id;
    if (control(audio->fd, "Playback Path", SNDRV_CTL_ELEM_TYPE_ENUMERATED, 1, &info) < 0) return -1;
    audio->path = info.id;
    unsigned found = 0, items = info.value.enumerated.items;
    for (unsigned i = 0; i < items; i++) {
        info.value.enumerated.item = i;
        if (ioctl(audio->fd, SNDRV_CTL_IOCTL_ELEM_INFO, &info) < 0) return -1;
        const char *name = (const char *)info.value.enumerated.name;
        if (strcmp(name, "OFF") == 0) { audio->off = i; found |= 1; }
        else if (strcmp(name, "SPK") == 0) { audio->speaker = i; found |= 2; }
        else if (strcmp(name, "HP") == 0) { audio->headphones = i; found |= 4; }
        else if (strcmp(name, "SPK_HP") == 0) { audio->both = i; found |= 8; }
    }
    if (found != 15 || write_route(audio->fd, audio->path, audio->off) < 0 ||
        write_integer(audio->fd, audio->master, 1) < 0 || apply_audio(audio, "entry") < 0)
        return -1;
    snprintf(filename, sizeof filename, "%s/audio.ready", state);
    int ready = open(filename, O_CREAT | O_WRONLY | O_CLOEXEC, 0600);
    if (ready < 0) return -1;
    close(ready);
    audio->state = state;
    return 0;
}

static int step_volume(struct audio *audio, int key, const char *why) {
    int previous = audio->index;
    if (key == KEY_VOLUMEUP && audio->index < audio_limit(audio)) audio->index++;
    if (key == KEY_VOLUMEDOWN && audio->index > 0) audio->index--;
    if (apply_audio(audio, why) < 0) return -1;
    if (audio->index != previous) {
        char temporary[512], target[512];
        if (snprintf(temporary, sizeof temporary, "%s/levels.music.tmp", audio->state) >=
                (int)sizeof temporary ||
            snprintf(target, sizeof target, "%s/levels.music.return", audio->state) >=
                (int)sizeof target) return -1;
        FILE *file = fopen(temporary, "we");
        if (!file) return -1;
        int written = fprintf(file, "%d\n", audio->index);
        if (fclose(file) || written < 0 || rename(temporary, target)) return -1;
    }
    if (audio->indicator >= 0) {
        uint8_t level[] = {(uint8_t)audio->index, (uint8_t)audio->max};
        send(audio->indicator, level, sizeof level, MSG_DONTWAIT | MSG_NOSIGNAL);
    }
    return 0;
}

static int volume_key(int button) {
    switch (button) {
    case BTN_TL: case KEY_VOLUMEDOWN: return KEY_VOLUMEDOWN;
    case BTN_TR: case KEY_VOLUMEUP: return KEY_VOLUMEUP;
    default: return 0;
    }
}

static bool guest_namespace_valid(const char *target) {
    char host[64] = {0};
    size_t length = strlen(target);
    return length >= 7 && !strncmp(target, "mnt:[", 5) && target[length - 1] == ']' &&
           strspn(target + 5, "0123456789") == length - 6 &&
           readlink("/proc/self/ns/mnt", host, sizeof(host) - 1) >= 0 &&
           strcmp(target, host) != 0;
}

static int scan_guest_namespace(const char *target, int sig, bool list) {
    DIR *proc = opendir("/proc");
    if (!proc) return -1;
    int found = 0;
    struct dirent *entry;
    while ((entry = readdir(proc))) {
        const char *name = entry->d_name;
        if (!*name || name[strspn(name, "0123456789")]) continue;
        char path[300], ns[64] = {0};
        snprintf(path, sizeof(path), "/proc/%s/ns/mnt", name);
        if (readlink(path, ns, sizeof(ns) - 1) < 0 || strcmp(ns, target)) continue;
        if (sig) {
            pid_t pid = (pid_t)strtol(name, NULL, 10);
            int fd = (int)syscall(__NR_pidfd_open, pid, 0);
            if (fd >= 0) {
                /* Recheck after opening the fd in case the old PID was recycled. */
                memset(ns, 0, sizeof(ns));
                if (readlink(path, ns, sizeof(ns) - 1) >= 0 && !strcmp(ns, target))
                    syscall(__NR_pidfd_send_signal, fd, sig, NULL, 0);
                close(fd);
            } else if (errno == ENOSYS) {
                /* Older kernels lack pidfds. Check the namespace again before signaling. */
                memset(ns, 0, sizeof(ns));
                if (readlink(path, ns, sizeof(ns) - 1) >= 0 && !strcmp(ns, target))
                    kill(pid, sig);
            }
        }
        if (list) puts(name);
        ++found;
    }
    closedir(proc);
    return found;
}

static int terminate_guest(const char *target, long grace_ms) {
    if (!guest_namespace_valid(target)) return 2;
    long start = now_ms();
    int initial = scan_guest_namespace(target, SIGTERM, false);
    if (initial < 0) return 2;
    long deadline = start + grace_ms;
    const struct timespec interval = {.tv_nsec = 25 * 1000 * 1000};
    int remaining = initial;
    while (remaining > 0 && now_ms() < deadline) {
        nanosleep(&interval, NULL);
        remaining = scan_guest_namespace(target, 0, false);
    }
    if (remaining > 0) {
        deadline = now_ms() + 2000;
        do {
            remaining = scan_guest_namespace(target, SIGKILL, false);
            if (remaining <= 0) break;
            nanosleep(&interval, NULL);
        } while (now_ms() < deadline);
    }
    printf("guest cleanup: term=%d remaining=%d elapsed_ms=%ld grace_ms=%ld\n",
           initial, remaining, now_ms() - start, grace_ms);
    return remaining == 0 ? 0 : 2;
}

static int wait_for_stage(const char *ready, const char *abort, long timeout_ms) {
    long deadline = now_ms() + timeout_ms;
    const struct timespec interval = {.tv_nsec = 20 * 1000 * 1000};
    do {
        if (!access(abort, F_OK)) return 2;
        if (!access(ready, F_OK)) return 0;
        nanosleep(&interval, NULL);
    } while (now_ms() < deadline);
    return 2;
}

struct process {
    unsigned pid, parent;
    unsigned long long started;
    char state;
    char name[64];
};

static bool read_process(const char *entry, struct process *process) {
    if (!*entry || entry[strspn(entry, "0123456789")]) return false;
    char path[300], text[2048];
    snprintf(path, sizeof(path), "/proc/%s/stat", entry);
    FILE *stat_file = fopen(path, "r");
    if (!stat_file) return false;
    bool read_ok = fgets(text, sizeof(text), stat_file) != NULL;
    fclose(stat_file);
    if (!read_ok) return false;
    char *start = strchr(text, '(');
    char *end = strrchr(text, ')');
    if (!start || !end || end <= start || (size_t)(end - start) > sizeof(process->name))
        return false;
    *end = '\0';
    snprintf(process->name, sizeof(process->name), "%s", start + 1);
    if (!strcmp(process->name, "main")) {
        /* Android's zygotes still have the kernel comm "main". */
        snprintf(path, sizeof(path), "/proc/%s/cmdline", entry);
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd >= 0) {
            ssize_t bytes = read(fd, process->name, sizeof(process->name) - 1);
            close(fd);
            if (bytes > 0) process->name[bytes] = '\0';
        }
    }
    char *save, *field = strtok_r(end + 1, " ", &save);
    if (!field || field[0] == 'Z') return false;
    process->state = field[0];
    field = strtok_r(NULL, " ", &save);
    if (!field) return false;
    process->pid = (unsigned)strtoul(entry, NULL, 10);
    process->parent = (unsigned)strtoul(field, NULL, 10);
    for (int number = 5; number <= 22; ++number) {
        field = strtok_r(NULL, " ", &save);
        if (!field) return false;
    }
    process->started = strtoull(field, NULL, 10);
    return process->pid && process->started;
}

static bool zygote(const char *name) {
    return !strcmp(name, "zygote") || !strcmp(name, "zygote64") ||
           !strcmp(name, "webview_zygote") || !strcmp(name, "usap32") || !strcmp(name, "usap64");
}

static int compare_processes(const void *left, const void *right) {
    unsigned a = ((const struct process *)left)->pid;
    unsigned b = ((const struct process *)right)->pid;
    return (a > b) - (a < b);
}

static int android_children(FILE *system, FILE *apps) {
    DIR *proc = opendir("/proc");
    if (!proc) return 2;
    struct process *processes = NULL;
    size_t count = 0, capacity = 0;
    struct dirent *entry;
    while ((entry = readdir(proc))) {
        struct process process;
        if (!read_process(entry->d_name, &process)) continue;
        if (count == capacity) {
            capacity = capacity ? capacity * 2 : 128;
            struct process *grown = realloc(processes, capacity * sizeof(*processes));
            if (!grown) { free(processes); closedir(proc); return 2; }
            processes = grown;
        }
        processes[count++] = process;
    }
    closedir(proc);
    qsort(processes, count, sizeof(*processes), compare_processes);
    bool found_system = false;
    for (size_t i = 0; i < count; ++i) {
        const struct process *child = &processes[i];
        if (zygote(child->name)) continue;
        struct process key = {.pid = child->parent};
        const struct process *parent = bsearch(&key, processes, count, sizeof(*processes),
                                               compare_processes);
        if (!parent || !zygote(parent->name)) continue;
        bool system_server = !strcmp(child->name, "system_server");
        fprintf(system_server ? system : apps, "%u %llu\n", child->pid, child->started);
        found_system |= system_server;
    }
    free(processes);
    return found_system && !ferror(system) && !ferror(apps) ? 0 : 2;
}

static int record_android_children(const char *system_path, const char *apps_path) {
    FILE *system = fopen(system_path, "w");
    if (!system) return 2;
    FILE *apps = fopen(apps_path, "w");
    int result = apps ? android_children(system, apps) : 2;
    if (apps && fclose(apps)) result = 2;
    if (fclose(system)) result = 2;
    return result;
}

static void clone_device(const char *root, const char *source, const char *name) {
    struct stat status;
    if (stat(source, &status) < 0 || (!S_ISCHR(status.st_mode) && !S_ISBLK(status.st_mode)))
        return;
    char destination[PATH_MAX];
    int count = snprintf(destination, sizeof(destination), "%s/%s", root, name);
    if (count < 0 || (size_t)count >= sizeof(destination)) return;
    if (mknod(destination, (status.st_mode & S_IFMT) | 0666, status.st_rdev) == 0)
        chmod(destination, 0666);
}

static int clone_devices(const char *root, bool loops) {
    static const char *const devices[] = {
        "null", "zero", "full", "random", "urandom", "tty", "uinput",
        "mali0", "fuse", "loop-control",
    };
    static const char *const directories[] = {"dri", "snd"};
    char source[PATH_MAX], name[300];
    if (loops) {
        DIR *block = opendir("/dev/block");
        if (!block) return 0;
        struct dirent *entry;
        while ((entry = readdir(block))) {
            const char *node = entry->d_name;
            if (strncmp(node, "loop", 4) || !node[4] || node[4 + strspn(node + 4, "0123456789")])
                continue;
            struct stat backing;
            snprintf(source, sizeof(source), "/sys/block/%s/loop/backing_file", node);
            if (stat(source, &backing) == 0 && backing.st_size > 0) continue;
            snprintf(source, sizeof(source), "/dev/block/%s", node);
            clone_device(root, source, node);
        }
        closedir(block);
        return 0;
    }
    for (size_t i = 0; i < sizeof(devices) / sizeof(devices[0]); ++i) {
        snprintf(source, sizeof(source), "/dev/%s", devices[i]);
        clone_device(root, source, devices[i]);
    }
    clone_device(root, "/dev/graphics/fb0", "fb0");
    for (size_t i = 0; i < sizeof(directories) / sizeof(directories[0]); ++i) {
        snprintf(source, sizeof(source), "/dev/%s", directories[i]);
        DIR *directory = opendir(source);
        if (!directory) continue;
        struct dirent *entry;
        while ((entry = readdir(directory))) {
            snprintf(name, sizeof(name), "%s/%s", directories[i], entry->d_name);
            snprintf(source, sizeof(source), "/dev/%s", name);
            clone_device(root, source, name);
        }
        closedir(directory);
    }
    return 0;
}

static int readonly_input(const char *path) {
    /* Remount only the guest's bind, never Android's /dev tmpfs. */
    return mount(NULL, path, NULL,
                 MS_BIND | MS_REMOUNT | MS_RDONLY | MS_NOSUID | MS_NOEXEC | MS_RELATIME,
                 NULL);
}

static int setup_guest_devices(const char *root, const char *alias_journal) {
    struct stat us, init, status;
    if (stat("/proc/self/ns/mnt", &us) || stat("/proc/1/ns/mnt", &init) ||
        (us.st_dev == init.st_dev && us.st_ino == init.st_ino)) return 2;
    char input[PATH_MAX], aliases[PATH_MAX], path[PATH_MAX];
    if (snprintf(input, sizeof(input), "%s/input", root) >= (int)sizeof(input) ||
        snprintf(aliases, sizeof(aliases), "%s/input/by-path", root) >= (int)sizeof(aliases))
        return 2;
    if (!mkdir("/dev/input/by-path", 0755)) {
        int journal = open(alias_journal, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
        if (journal < 0) {
            rmdir("/dev/input/by-path");
            return 2;
        }
        close(journal);
    } else if (stat("/dev/input/by-path", &status) || !S_ISDIR(status.st_mode)) return 2;
    if (clone_devices(root, false) ||
        mount("/dev/input", input, NULL, MS_BIND, NULL) || readonly_input(input) ||
        mount("tmpfs", aliases, "tmpfs", 0, "mode=0755,size=64k") ||
        clone_devices(root, true)) return 2;
    const char *const terminals[] = {"tty0", "tty1", "console"};
    for (size_t i = 0; i < sizeof(terminals) / sizeof(*terminals); ++i)
        clone_device(root, "/dev/null", terminals[i]);
    const char *const device_links[][2] = {
        {"fd", "/proc/self/fd"}, {"stdin", "fd/0"}, {"stdout", "fd/1"}, {"stderr", "fd/2"},
    };
    for (size_t i = 0; i < sizeof(device_links) / sizeof(*device_links); ++i) {
        if (snprintf(path, sizeof(path), "%s/%s", root, device_links[i][0]) >= (int)sizeof(path) ||
            symlink(device_links[i][1], path)) return 2;
    }
    return 0;
}

static long memory_kib(const char *path, const char *entry) {
    FILE *file = fopen(path, "r");
    if (!file) return -1;
    char line[128], label[32];
    long kib = -1, value;
    while (fgets(line, sizeof(line), file)) {
        if (sscanf(line, "%31[^:]: %ld kB", label, &value) == 2 && !strcmp(label, entry)) {
            kib = value;
            break;
        }
    }
    fclose(file);
    return kib;
}

/* The Android 11 userspace headers can predate these arm64 kernel interfaces. */
#ifndef __NR_process_madvise
#define __NR_process_madvise 440
#endif
#ifndef MADV_PAGEOUT
#define MADV_PAGEOUT 21
#endif

static long pageout_app(const char *pid, unsigned long long started, size_t budget) {
    struct process process;
    int handle = syscall(__NR_pidfd_open, strtoul(pid, NULL, 10), 0);
    if (handle < 0) return 0;
    long advised = 0;
    if (read_process(pid, &process) && process.started == started && process.state == 'T') {
        char path[64], status[64], line[512];
        snprintf(status, sizeof(status), "/proc/%s/status", pid);
        long swap_before = memory_kib(status, "VmSwap");
        snprintf(path, sizeof(path), "/proc/%s/smaps", pid);
        FILE *maps = fopen(path, "r");
        if (maps) {
            unsigned long start = 0, end = 0, lo, hi;
            char access[5];
            bool private_writable = false;
            while (budget && fgets(line, sizeof(line), maps)) {
                if (sscanf(line, "%lx-%lx %4s", &lo, &hi, access) == 3 && hi > lo) {
                    start = lo;
                    end = hi;
                    private_writable = !strcmp(access, "rw-p");
                    continue;
                }
                unsigned long anonymous_kib;
                if (!private_writable ||
                    sscanf(line, "Anonymous: %lu kB", &anonymous_kib) != 1 ||
                    anonymous_kib < 1024) continue;
                size_t length = end - start;
                if (length > anonymous_kib * 2048) length = anonymous_kib * 2048;
                if (length > budget) length = budget;
                struct iovec region = {.iov_base = (void *)start, .iov_len = length};
                long result = syscall(__NR_process_madvise, handle, &region, 1, MADV_PAGEOUT, 0);
                if (result > 0) advised += result;
                budget -= length;
                if (result < 0 && (errno == EPERM || errno == ENOSYS)) {
                    fprintf(stderr, "freeze: pageout unavailable: %s\n", strerror(errno));
                    break;
                }
            }
            fclose(maps);
            long swap_after = memory_kib(status, "VmSwap");
            if (swap_before >= 0 && swap_after > swap_before) {
                fprintf(stderr, "freeze: stopped app %s VmSwap +%ld KiB\n", pid,
                        swap_after - swap_before);
            }
        }
    }
    close(handle);
    return advised;
}

static void reclaim_frozen_apps(const char *state, long available) {
    long swap = memory_kib("/proc/meminfo", "SwapFree");
    fprintf(stderr, "freeze: reclaim start MemAvailable=%ld KiB SwapFree=%ld KiB\n", available, swap);
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/frozen.apps", state);
    FILE *apps = fopen(path, "r");
    size_t budget = 256 * 1024 * 1024;
    long advised = 0;
    if (apps) {
        unsigned pid;
        unsigned long long started;
        while (budget && swap > 0 && fscanf(apps, "%u %llu", &pid, &started) == 2) {
            char name[16];
            snprintf(name, sizeof(name), "%u", pid);
            long result = pageout_app(name, started, budget);
            if (result > 0) {
                advised += result;
                budget -= result;
            }
        }
        fclose(apps);
    }
    fprintf(stderr, "freeze: reclaim finish advised=%ld KiB MemAvailable=%ld KiB SwapFree=%ld KiB\n",
            advised / 1024, memory_kib("/proc/meminfo", "MemAvailable"),
            memory_kib("/proc/meminfo", "SwapFree"));
}

static void start_reclaim(const char *state, long available) {
    pid_t parent = getpid();
    pid_t worker = fork();
    if (worker < 0) {
        fprintf(stderr, "freeze: could not start pageout: %s\n", strerror(errno));
    } else if (worker == 0) {
        if (prctl(PR_SET_PDEATHSIG, SIGKILL) < 0 || getppid() != parent) _exit(1);
        alarm(3);
        reclaim_frozen_apps(state, available);
        _exit(0);
    }
}

int main(int argc, char **argv) {
    if (argc == 6 && (!strcmp(argv[1], "--codec-level") || !strcmp(argv[1], "--music-index")))
        return convert_volume(argv);
    if (argc == 3 && !strcmp(argv[1], "--namespace-pids"))
        return guest_namespace_valid(argv[2]) && scan_guest_namespace(argv[2], 0, true) >= 0 ? 0 : 2;
    if (argc == 4 && !strcmp(argv[1], "--terminate-guest")) {
        int grace = parse_level(argv[3], 0, 8000);
        return grace < 0 ? 2 : terminate_guest(argv[2], grace);
    }
    if (argc == 5 && !strcmp(argv[1], "--wait-stage")) {
        int deadline = parse_level(argv[4], 1, 20000);
        return deadline < 0 ? 2 : wait_for_stage(argv[2], argv[3], deadline);
    }
    if (argc == 6 && !strcmp(argv[1], "--restore-audio"))
        return restore_audio(argv[2], argv[3], argv[4], argv[5]);
    if (argc == 4 && !strcmp(argv[1], "--record-android-children"))
        return record_android_children(argv[2], argv[3]);
    if (argc == 3 && (!strcmp(argv[1], "--clone-devices") || !strcmp(argv[1], "--clone-loop-devices")))
        return clone_devices(argv[2], !strcmp(argv[1], "--clone-loop-devices"));
    if (argc == 4 && !strcmp(argv[1], "--prepare-devices"))
        return setup_guest_devices(argv[2], argv[3]);
    if (argc == 3 && strcmp(argv[1], "--readonly-input") == 0) {
        if (!readonly_input(argv[2])) return 0;
        perror("pmn-guard: readonly input bind");
        return 2;
    }
    int a = BTN_SELECT, b = BTN_START, hold = 2000, power = 1, o;
    bool ignore_volume_keys = false;
    const char *audio_state = NULL;
    const char *kms = NULL;
    long memory_floor = 0;
    while ((o = getopt(argc, argv, "a:b:t:PVm:k:M:")) != -1) {
        if (o == 'a') a = atoi(optarg);
        else if (o == 'b') b = atoi(optarg);
        else if (o == 't') hold = atoi(optarg);
        else if (o == 'P') power = 0;
        else if (o == 'V') ignore_volume_keys = true;
        else if (o == 'm') audio_state = optarg;
        else if (o == 'k') kms = optarg;
        else if (o == 'M') {
            char *end;
            memory_floor = strtol(optarg, &end, 10);
            if (*end || memory_floor <= 0) return 2;
        } else return 2;
    }
    if (memory_floor && !audio_state) return 2;
    struct pollfd fds[MAXDEV];
    struct input_state inputs[MAXDEV] = {0};
    struct audio audio = {.fd = -1, .indicator = -1};
    int n = 0;
    bool has_volume_up = false, has_volume_down = false;
    DIR *d = opendir("/dev/input");
    struct dirent *e;
    while (d && (e = readdir(d)) && n < MAXDEV) {
        char path[280];
        if (strncmp(e->d_name, "event", 5)) continue;
        snprintf(path, sizeof path, "/dev/input/%s", e->d_name);
        int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) continue;
        inputs[n].jack = headphone_device(fd);
        if (inputs[n].jack) audio.plugged = headphone_state(fd) == 1;
        if (audio_state && !ignore_volume_keys) {
            unsigned long keys[WORDS(KEY_MAX)] = {0};
            if (ioctl(fd, EVIOCGBIT(EV_KEY, sizeof keys), keys) >= 0) {
                has_volume_up |= bit(keys, KEY_VOLUMEUP);
                has_volume_down |= bit(keys, KEY_VOLUMEDOWN);
            }
        }
        fds[n].fd = fd; fds[n].events = POLLIN; n++;
    }
    if (d) closedir(d);
    if (!n) { fprintf(stderr, "pmn-guard: no input devices\n"); return 2; }
    if (ignore_volume_keys) puts("test: dedicated volume keys ignored");

    if (audio_state && start_audio(&audio, audio_state) < 0) {
        fprintf(stderr, "pmn-guard: could not initialize RK817 audio: %s\n", strerror(errno));
        return 2;
    }
    if (audio_state && kms) audio.indicator = start_indicator(kms);
    if (memory_floor) signal(SIGCHLD, SIG_IGN);

    pid_t parent = getppid();
    int da = 0, db = 0;
    long since = 0;
    long next_memory_check = 0, next_reclaim = 0, reclaim_started = 0;
    unsigned pressure_checks = 0;
    unsigned low_memory_checks = 0;
    for (;;) {
        long now = now_ms();
        int timeout = 250;
        for (int i = 0; i < n; i++) {
            if (!inputs[i].volume_button) continue;
            long remaining = inputs[i].next_repeat - now;
            if (remaining < timeout) timeout = remaining > 0 ? (int)remaining : 0;
        }
        int r = poll(fds, (nfds_t)n, timeout);
        if (getppid() != parent) return 12;
        if (memory_floor && now >= next_memory_check) {
            long available = memory_kib("/proc/meminfo", "MemAvailable");
            bool pressure = available >= 0 && available < memory_floor + 65536;
            bool low = available >= 0 && available < memory_floor;
            pressure_checks = pressure ? pressure_checks + 1 : 0;
            low_memory_checks = low ? low_memory_checks + 1 : 0;
            if (pressure_checks >= 2 && now >= next_reclaim) {
                start_reclaim(audio_state, available);
                reclaim_started = now;
                next_reclaim = now + 15000;
            }
            if (low_memory_checks >= 3 && reclaim_started && now - reclaim_started >= 4000) {
                fprintf(stderr, "freeze: MemAvailable=%ld KiB still below %ld KiB after reclaim\n",
                        available, memory_floor);
                return 13;
            }
            next_memory_check = now + 500;
        }
        if (r > 0) {
            for (int i = 0; i < n; i++) {
                struct input_event ev[32];
                ssize_t got;
                if (!(fds[i].revents & POLLIN)) {
                    if (fds[i].revents & (POLLERR | POLLHUP | POLLNVAL)) {
                        close(fds[i].fd);
                        fds[i].fd = -1;
                        inputs[i].volume_button = 0;
                        inputs[i].volume_modifier = 0;
                    }
                    continue;
                }
                while ((got = read(fds[i].fd, ev, sizeof ev)) > 0) {
                    for (size_t k = 0; k < (size_t)got / sizeof ev[0]; k++) {
                        if (audio_state && inputs[i].jack && ev[k].type == EV_SW &&
                            ev[k].code == SW_HEADPHONE_INSERT && audio.plugged != (ev[k].value != 0)) {
                            audio.plugged = ev[k].value != 0;
                            if (apply_audio(&audio, "jack") < 0) return 2;
                        }
                        if (ev[k].type == EV_SYN && ev[k].code == SYN_DROPPED) {
                            inputs[i].volume_button = 0;
                            inputs[i].volume_modifier = 0;
                        }
                        if (ev[k].type != EV_KEY) continue;
                        int key = ev[k].code;
                        if (ignore_volume_keys && (key == KEY_VOLUMEUP || key == KEY_VOLUMEDOWN))
                            continue;
                        if (ev[k].code == a) da = ev[k].value != 0;
                        else if (ev[k].code == b) db = ev[k].value != 0;
                        else if (audio_state && (!has_volume_up || !has_volume_down) &&
                                 (key == BTN_TRIGGER_HAPPY4 || key == BTN_TRIGGER_HAPPY5)) {
                            /* dArkOSen accepts either board's Fn code. */
                            unsigned modifier = 1U << (key - BTN_TRIGGER_HAPPY4);
                            if (ev[k].value)
                                inputs[i].volume_modifier |= modifier;
                            else
                                inputs[i].volume_modifier &= ~modifier;
                            if (!inputs[i].volume_modifier &&
                                (inputs[i].volume_button == BTN_TL || inputs[i].volume_button == BTN_TR))
                                inputs[i].volume_button = 0;
                        } else if (audio_state &&
                                   (key == KEY_VOLUMEUP || key == KEY_VOLUMEDOWN ||
                                    (inputs[i].volume_modifier &&
                                     ((key == BTN_TL && !has_volume_down) ||
                                      (key == BTN_TR && !has_volume_up))))) {
                            if (ev[k].value == 1) {
                                int direction = volume_key(key);
                                if (step_volume(&audio, direction, direction == KEY_VOLUMEUP ? "up" : "down") < 0)
                                    return 2;
                                inputs[i].volume_button = key;
                                inputs[i].next_repeat = now_ms() + REPEAT_DELAY_MS;
                            } else if (ev[k].value == 0 && inputs[i].volume_button == key) {
                                inputs[i].volume_button = 0;
                            }
                        }
                        else if (power && ev[k].code == KEY_POWER && ev[k].value == 1) {
                            puts("power");
                            return 11;
                        }
                    }
                }
            }
        }
        now = now_ms();
        for (int i = 0; i < n; i++) {
            if (!inputs[i].volume_button || now < inputs[i].next_repeat) continue;
            int direction = volume_key(inputs[i].volume_button);
            const char *why = direction == KEY_VOLUMEUP ? "repeat-up" : "repeat-down";
            if (step_volume(&audio, direction, why) < 0) return 2;
            inputs[i].next_repeat = now + REPEAT_INTERVAL_MS;
        }
        if (da && db) {
            if (!since) since = now_ms();
            else if (now_ms() - since >= hold) { puts("chord"); return 10; }
        } else since = 0;
    }
}
