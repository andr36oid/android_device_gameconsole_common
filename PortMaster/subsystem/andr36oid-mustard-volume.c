// The R36S muinput backend matches its auxiliary keyboard by EVIOCGNAME.
// Mirror only the console ADC volume pair while the MustardOS payload lives.
#define _GNU_SOURCE
#include <fcntl.h>
#include <linux/uinput.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>
#include <unistd.h>

static int forward_volume(int out, const struct input_event *event) {
    if (event->type != EV_KEY ||
        (event->code != KEY_VOLUMEUP && event->code != KEY_VOLUMEDOWN))
        return 0;
    struct input_event frame[] = {
        { .type = EV_KEY, .code = event->code, .value = event->value },
        { .type = EV_SYN, .code = SYN_REPORT }
    };
    return write(out, frame, sizeof(frame)) == sizeof(frame) ? 0 : -1;
}

static int mirror(int in, int out) {
    char name[80] = {0};
    unsigned char keys[(KEY_MAX + 8) / 8] = {0};
    if (ioctl(in, EVIOCGNAME(sizeof(name)-1), name) < 0 ||
        strcmp(name, "adc-keys") ||
        ioctl(in, EVIOCGBIT(EV_KEY, sizeof(keys)), keys) < 0 ||
        !(keys[KEY_VOLUMEUP / 8] & (1 << (KEY_VOLUMEUP % 8))) ||
        !(keys[KEY_VOLUMEDOWN / 8] & (1 << (KEY_VOLUMEDOWN % 8))))
        return 1;

    struct uinput_user_dev device = {
        .name = "odroidgo3-keys",
        .id = { .bustype = BUS_HOST, .vendor = 1, .product = 1, .version = 0x100 }
    };
    if (ioctl(out, UI_SET_EVBIT, EV_KEY) < 0 ||
        ioctl(out, UI_SET_KEYBIT, KEY_VOLUMEUP) < 0 ||
        ioctl(out, UI_SET_KEYBIT, KEY_VOLUMEDOWN) < 0 ||
        write(out, &device, sizeof(device)) != sizeof(device) ||
        ioctl(out, UI_DEV_CREATE) < 0)
        return 1;

    bool dropped = false;
    struct input_event event;
    while (read(in, &event, sizeof(event)) == sizeof(event)) {
        if (event.type == EV_SYN && event.code == SYN_DROPPED) {
            dropped = true;
            continue;
        }
        if (dropped) {
            if (event.type != EV_SYN || event.code != SYN_REPORT) continue;
            dropped = false;
            // Avoid leaving a volume key down after queue overflow.
            if (ioctl(in, EVIOCGKEY(sizeof(keys)), keys) < 0) return 1;
            for (int code = KEY_VOLUMEDOWN; code <= KEY_VOLUMEUP; ++code) {
                struct input_event state = { .type = EV_KEY, .code = code,
                    .value = (keys[code / 8] >> (code % 8)) & 1 };
                if (forward_volume(out, &state)) return 1;
            }
        } else if (forward_volume(out, &event)) return 1;
    }
    return 1;
}

int main(int argc, char **argv) {
    // Direct child of boot_subsystem_session. Even a forced exit closes
    // the uinput fd and unregisters the temporary keyboard.
    pid_t parent = getppid();
    if (argc != 2 || parent <= 1 || prctl(PR_SET_PDEATHSIG, SIGKILL) ||
        getppid() != parent) return 1;
    int in = open(argv[1], O_RDONLY | O_CLOEXEC);
    int out = open("/dev/uinput", O_WRONLY | O_CLOEXEC);
    if (in < 0 || out < 0 || mirror(in, out)) {
        fprintf(stderr, "MustardOS: volume relay unavailable for %s\n", argv[1]);
        return 1;
    }
    return 0;
}
