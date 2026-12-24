/* SPDX-License-Identifier: Apache-2.0 */
#pragma once

#include <glob.h>
#include <stdio.h>

/* Protected by the device lock. Only the primary output negotiates this
 * facility. Until init arrives, leave the original software mixer alone. */
#define MEDIA_PARAM "andr36oid_media"
struct media_gain {
    struct mixer_ctl *master, *playback, *hardware, *path, *jack;
    int selected;
    int spk, hp;
    int steps[3];  /* speaker, wired headset, wired headphones */
    bool enabled, failed;
};

static int media_base(const char *node, const char *name)
{
    char file[512];
    uint8_t bytes[4];
    int n = snprintf(file, sizeof(file), "%s/%s-volume", node, name);
    if (n < 0 || (size_t)n >= sizeof(file))
        return -1;
    FILE *f = fopen(file, "re");
    if (!f)
        return -1;
    size_t count = fread(bytes, 1, sizeof(bytes), f);
    fclose(f);
    if (count != 4 || bytes[0] || bytes[1] || bytes[2])
        return -1;
    return bytes[3] < 3 ? 3 : bytes[3];
}

static int media_write(struct media_gain *g, int value)
{
    const long pair[] = {value, value};
    if (mixer_ctl_set_array(g->master, pair, 2) ||
        (mixer_ctl_get_value(g->hardware, 0) != 1 &&
         mixer_ctl_set_value(g->hardware, 0, 1)) ||
        mixer_ctl_get_value(g->hardware, 0) != 1 ||
        mixer_ctl_get_value(g->master, 0) != value ||
        mixer_ctl_get_value(g->master, 1) != value ||
        mixer_ctl_get_value(g->playback, 0) != value ||
        mixer_ctl_get_value(g->playback, 1) != value) {
        ALOGE("Cannot verify RK817 gain, stopping playback");
        g->failed = true;
        return -EIO;
    }
    g->failed = false;
    return 0;
}

static int media_init(struct media_gain *g, struct mixer *m)
{
    // A restarted audioserver may reconnect to a surviving vendor HAL.
    if (g->enabled) {
        g->steps[0] = g->steps[1] = g->steps[2] = 255;
        return media_write(g, 0);
    }
    if (!property_get_bool("persist.vendor.andr36oid.hw_volume", false))
        return -ENOSYS;
    g->jack = mixer_get_ctl_by_name(m, "Headphones Jack");
    g->master = mixer_get_ctl_by_name(m, "Master Playback Volume");
    g->playback = mixer_get_ctl_by_name(m, "Playback Volume");
    g->hardware = mixer_get_ctl_by_name(m, "Playback Hardware Master Switch");
    g->path = mixer_get_ctl_by_name(m, "Playback Path");
    if (!g->master || !g->playback || !g->hardware || !g->path)
        return -ENOSYS;

    glob_t nodes = {0};
    g->hp = g->spk = -1;
    if (!glob("/proc/device-tree/*/*/codec", 0, NULL, &nodes)) {
        for (size_t i = 0; i < nodes.gl_pathc; ++i) {
            g->hp = media_base(nodes.gl_pathv[i], "hp");
            g->spk = media_base(nodes.gl_pathv[i], "spk");
            if (g->hp >= 0 && g->spk >= 0)
                break;
        }
    }
    globfree(&nodes);
    if (g->hp < 0 || g->spk < 0) {
        ALOGE("Missing RK817 route levels, using software volume");
        return -ENOSYS;
    }
    g->steps[0] = g->steps[1] = g->steps[2] = 255;
    if (media_write(g, 0) != 0)
        return -EIO;
    g->enabled = true;
    ALOGI("RK817 hardware media volume, spk=%d hp=%d", g->spk, g->hp);
    return 0;
}

static int media_mute_error(struct media_gain *g)
{
    media_write(g, 0);
    g->failed = true;
    return -EIO;
}

/* When Android restarts, policy can still request the speaker even
 * after the wired device is available. The kernel jack already accounts
 * for board polarity. Keep the requested device for the mic distinction. */
static int media_device(struct media_gain *g, int requested)
{
    if (!g->jack)
        return requested;
    int jack = mixer_ctl_get_value(g->jack, 0);
    if (jack == 0)
        return AUDIO_DEVICE_OUT_SPEAKER;
    if (jack == 1)
        return (requested & AUDIO_DEVICE_OUT_WIRED_HEADSET) ?
               AUDIO_DEVICE_OUT_WIRED_HEADSET : AUDIO_DEVICE_OUT_WIRED_HEADPHONE;
    return media_mute_error(g);
}

static int media_apply(struct media_gain *g, int devices)
{
    if (!g->enabled)
        return 0;
    int path = mixer_ctl_get_value(g->path, 0);
    const char *route = mixer_ctl_get_enum_string(g->path, path);
    if (!route)
        return media_mute_error(g);
    int slot = (devices & AUDIO_DEVICE_OUT_WIRED_HEADPHONE) ? 2 :
               (devices & AUDIO_DEVICE_OUT_WIRED_HEADSET) ? 1 : 0;
    /* Never apply a speaker level to the headphones on a failed switch.
     * Some boards drive SPK_HP for either device. */
    int base;
    if (!strcmp(route, "SPK_HP") ||
        (slot && (!strcmp(route, "HP") || !strcmp(route, "HP_NO_MIC"))))
        base = g->hp;
    else if (!slot && !strcmp(route, "SPK"))
        base = g->spk;
    else
        return media_mute_error(g);
    int value = 255 - base - g->steps[slot];
    return media_write(g, value > 0 ? value : 0);
}

static int media_command(struct media_gain *g, struct mixer *m,
                         const char *value)
{
    if (!strcmp(value, "init"))
        return media_init(g, m);
    if (!g->enabled)
        return -ENOSYS;
    int a, b, c;
    char extra;
    if (strspn(value, "0123456789,") != strlen(value) ||
        sscanf(value, "%3d,%3d,%3d%c", &a, &b, &c, &extra) != 3 ||
        a > 255 || b > 255 || c > 255)
        return -EINVAL;
    g->steps[0] = a;
    g->steps[1] = b;
    g->steps[2] = c;
    return 0;
}
