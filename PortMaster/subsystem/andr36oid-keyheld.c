// Snapshot the physical START key at boot. No event reads, waits or EVIOCGRAB.
// --leave-hold MS PID: while PID lives, exit 0 once Fn and START have been held
// together for MS, from the same live key bitmap. It works while a guest program
// holds the pad for itself (MustardOS's muinput grabs it), since EVIOCGKEY
// reports the physical keys whoever reads the events.
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <time.h>
#include <glob.h>
#include <limits.h>
#include <linux/input.h>
#include "andr36oid-gamepad.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define KEY_BYTES ((KEY_MAX + 8) / 8)

static int bit(const unsigned char *bits, unsigned int code) {
    return (bits[code / 8] >> (code % 8)) & 1;
}

struct early_probe {
    bool pad_read;
    bool incomplete;
};

static int start_held(const char *path, struct early_probe *probe) {
    char name[256] = {0};
    char sysfs[PATH_MAX];
    char resolved[PATH_MAX];
    struct input_id id = {0};
    unsigned char supported[KEY_BYTES] = {0};
    unsigned char held[KEY_BYTES] = {0};
    unsigned int code = BTN_START;
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        if (probe) probe->incomplete = true;
        return 0;
    }

    const char *event = strrchr(path, '/');
    snprintf(sysfs, sizeof(sysfs), "/sys/class/input/%s", event ? event + 1 : path);
    // joyMouse/ogage clones are virtual. Only a physical pad may select boot.
    if (realpath(sysfs, resolved) && strstr(resolved, "/virtual/")) goto done;
    if (ioctl(fd, EVIOCGID, &id) < 0 || id.bustype == BUS_VIRTUAL ||
        id.bustype == BUS_USB || id.bustype == BUS_BLUETOOTH) goto done;
    if (ioctl(fd, EVIOCGNAME(sizeof(name) - 1), name) < 0) goto done;

    int console = (id.vendor == 0x484b && id.product == 0x1100) ||
                  strstr(name, "GO-Super Gamepad") || strstr(name, "odroidgo");
    int gpio = strstr(name, "gpio-keys") || strstr(name, "gpio_keys") ||
               strstr(name, "GPIO Keys") || strstr(name, "gpio keys");
    // gpio-keys uses the DT node's name on some boards, rather than its driver
    // name. Check compatible too, including every separately registered node.
    snprintf(sysfs, sizeof(sysfs), "/sys/class/input/%s/device/device/of_node/compatible",
             event ? event + 1 : path);
    int compatible_fd = open(sysfs, O_RDONLY | O_CLOEXEC);
    if (compatible_fd >= 0) {
        char compatible[256] = {0};
        ssize_t size = read(compatible_fd, compatible, sizeof(compatible) - 1);
        for (ssize_t i = 0; i < size; ++i) if (!compatible[i]) compatible[i] = ' ';
        if (strstr(compatible, "gpio-keys")) gpio = 1;
        close(compatible_fd);
    }
    if (!console && !gpio) goto done;
    if (ioctl(fd, EVIOCGBIT(EV_KEY, sizeof(supported)), supported) < 0) {
        if (probe) probe->incomplete = true;
        goto done;
    }

    // Vendor_484b_Product_1100.kl: 315 BUTTON_START, 172 HOME. Do not mistake
    // HOME/Fn for START. Scan every gpio-keys node; variants may use ENTER.
    if (a36_pad_native_bytes(supported, sizeof(supported))) {
        code = a36_pad_code(A36_PAD_START, true);
    } else if (!bit(supported, BTN_START)) {
        if (gpio && bit(supported, KEY_ENTER)) code = KEY_ENTER;
        else goto done;
    }
    // EVIOCGKEY is the live bitmap, independent of unread/old queued events.
    int read_status = ioctl(fd, EVIOCGKEY(sizeof(held)), held);
    if (probe) {
        if (read_status < 0) {
            probe->incomplete = true;
        } else if (console &&
                   bit(supported, a36_pad_code(A36_PAD_MODE,
                       a36_pad_native_bytes(supported, sizeof(supported))))) {
            probe->pad_read = true;
        }
    }
    if (read_status >= 0 && bit(held, code)) {
        fprintf(stderr, "START held: %s (%s), Linux keycode %u\n", path, name, code);
        close(fd);
        return 1;
    }
done:
    close(fd);
    return 0;
}

// The console's own pad, for --leave-hold: physical, not virtual or external.
static int console_pad(bool *native) {
    glob_t nodes = {0};
    int found = -1;
    if (glob("/dev/input/event*", 0, NULL, &nodes) != 0) return -1;
    for (size_t i = 0; i < nodes.gl_pathc && found < 0; ++i) {
        char name[256] = {0}, sysfs[PATH_MAX], resolved[PATH_MAX];
        struct input_id id = {0};
        unsigned char supported[KEY_BYTES] = {0};
        const char *event = strrchr(nodes.gl_pathv[i], '/');
        snprintf(sysfs, sizeof(sysfs), "/sys/class/input/%s", event ? event + 1 : nodes.gl_pathv[i]);
        if (realpath(sysfs, resolved) && strstr(resolved, "/virtual/")) continue;
        int fd = open(nodes.gl_pathv[i], O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) continue;
        if (ioctl(fd, EVIOCGID, &id) >= 0 && id.bustype != BUS_VIRTUAL && id.bustype != BUS_USB &&
            id.bustype != BUS_BLUETOOTH && ioctl(fd, EVIOCGNAME(sizeof(name) - 1), name) >= 0 &&
            ((id.vendor == 0x484b && id.product == 0x1100) || strstr(name, "GO-Super Gamepad") || strstr(name, "odroidgo")) &&
            ioctl(fd, EVIOCGBIT(EV_KEY, sizeof(supported)), supported) >= 0) {
            *native = a36_pad_native_bytes(supported, sizeof(supported));
            if (bit(supported, a36_pad_code(A36_PAD_MODE, *native)) && bit(supported, a36_pad_code(A36_PAD_START, *native))) {
                found = fd;
                break;
            }
        }
        close(fd);
    }
    globfree(&nodes);
    return found;
}

static long long now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static int leave_hold(long hold_ms, pid_t session) {
    const struct timespec tick = {0, 100 * 1000000L};
    long long since = 0, retry = 0;
    bool native = false;
    int fd = -1;
    for (;;) {
        if (kill(session, 0) && errno == ESRCH) {
            if (fd >= 0) close(fd);
            return 1;
        }
        long long now = now_ms();
        if (fd < 0 && now >= retry) {
            fd = console_pad(&native);
            retry = now + 2000;
        }
        unsigned char held[KEY_BYTES] = {0};
        if (fd >= 0 && ioctl(fd, EVIOCGKEY(sizeof(held)), held) < 0) {
            close(fd);
            fd = -1;
            since = 0;
        } else if (fd >= 0 && bit(held, a36_pad_code(A36_PAD_MODE, native)) && bit(held, a36_pad_code(A36_PAD_START, native))) {
            if (!since) since = now;
            if (now - since >= hold_ms) {
                fprintf(stderr, "Fn and START held for %ld ms\n", hold_ms);
                close(fd);
                return 0;
            }
        } else {
            since = 0;
        }
        nanosleep(&tick, NULL);
    }
}

int a36_early_android_policy(const char *path);

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--early-android-policy")) {
        return a36_early_android_policy("/data/property/persistent_properties");
    }
    if (argc == 2 && !strcmp(argv[1], "--has-leave-hold")) {
        puts("leave-hold");
        return 0;
    }
    if (argc == 4 && !strcmp(argv[1], "--leave-hold")) {
        char *end;
        long hold = strtol(argv[2], &end, 10);
        if (*end || hold < 500 || hold > 10000) return 2;
        long session = strtol(argv[3], &end, 10);
        if (*end || session < 2) return 2;
        return leave_hold(hold, (pid_t)session);
    }
    bool strict = argc == 2 && !strcmp(argv[1], "--early-start-clear");
    struct early_probe probe = {0};
    glob_t nodes = {0};
    int result = 1;
    if (glob("/dev/input/event*", 0, NULL, &nodes) == 0) {
        for (size_t i = 0; i < nodes.gl_pathc; ++i) {
            if (start_held(nodes.gl_pathv[i], strict ? &probe : NULL)) {
                result = 0;
                break;
            }
        }
    }
    globfree(&nodes);
    if (strict) {
        if (result == 0) return 1;  // A START key was held.
        return probe.pad_read && !probe.incomplete ? 0 : 2;
    }
    return result;
}
