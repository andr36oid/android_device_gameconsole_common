/*
 * pmn-kms: small DRM helper for the native PortMaster runtime.
 *
 *   pmn-kms check                 exit 0 when card0 has no DRM master right now
 *   pmn-kms save FILE             record CRTC, connector, mode and scanout FB
 *   pmn-kms restore FILE [HOLDMS] put the recorded scanout back, then drop master
 *   pmn-kms bars SECONDS          draw colour bars (hardware test of the hand-over)
 *   pmn-kms volume-bar            read level and maximum as two bytes on stdin
 *
 * Raw kernel uapi only, no libdrm, so one source builds for bionic and glibc.
 * Device path: $PMN_CARD or /dev/dri/card0.
 */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <unistd.h>
#include <drm/drm.h>
#include <drm/drm_mode.h>

#define MAXOBJ 16
#define OVERLAY_PLANE_TYPE 0 /* DRM plane "type" property enum */

struct saved {
    uint32_t crtc, connector, fb, x, y;
    struct drm_mode_modeinfo mode;
};

static const char *card(void) {
    const char *p = getenv("PMN_CARD");
    return p && *p ? p : "/dev/dri/card0";
}

static int xioctl(int fd, unsigned long req, void *arg) {
    int r;
    do r = ioctl(fd, req, arg); while (r < 0 && (errno == EINTR || errno == EAGAIN));
    return r;
}

static int open_card(void) {
    int fd = open(card(), O_RDWR | O_CLOEXEC);
    if (fd < 0) fprintf(stderr, "pmn-kms: open %s: %s\n", card(), strerror(errno));
    return fd;
}

/* Take master, waiting up to wait_ms for the previous owner to let go. */
static int take_master(int fd, int wait_ms) {
    for (;;) {
        if (xioctl(fd, DRM_IOCTL_SET_MASTER, 0) == 0) return 0;
        if (wait_ms <= 0) return -1;
        usleep(50 * 1000);
        wait_ms -= 50;
    }
}

/* Find the active pipe: a connected connector whose encoder drives a CRTC. */
static int find_pipe(int fd, struct saved *s, int want_modes) {
    struct drm_mode_card_res res;
    uint32_t conns[MAXOBJ], crtcs[MAXOBJ];
    memset(&res, 0, sizeof res);
    res.connector_id_ptr = (uintptr_t)conns; res.count_connectors = MAXOBJ;
    res.crtc_id_ptr = (uintptr_t)crtcs; res.count_crtcs = MAXOBJ;
    if (xioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) {
        fprintf(stderr, "pmn-kms: GETRESOURCES: %s\n", strerror(errno));
        return -1;
    }
    if (res.count_connectors > MAXOBJ) res.count_connectors = MAXOBJ;
    if (res.count_crtcs > MAXOBJ) res.count_crtcs = MAXOBJ;
    memset(s, 0, sizeof *s);
    for (uint32_t i = 0; i < res.count_connectors; i++) {
        struct drm_mode_get_connector c;
        struct drm_mode_modeinfo modes[32];
        memset(&c, 0, sizeof c);
        c.connector_id = conns[i];
        if (want_modes) { c.modes_ptr = (uintptr_t)modes; c.count_modes = 32; }
        /* count_modes 0 from a non-master does not force a probe. */
        if (xioctl(fd, DRM_IOCTL_MODE_GETCONNECTOR, &c) < 0) continue;
        if (c.connection != 1) continue;
        s->connector = conns[i];
        if (c.encoder_id) {
            struct drm_mode_get_encoder e;
            memset(&e, 0, sizeof e);
            e.encoder_id = c.encoder_id;
            if (xioctl(fd, DRM_IOCTL_MODE_GETENCODER, &e) == 0) s->crtc = e.crtc_id;
        }
        if (!s->crtc && res.count_crtcs) s->crtc = crtcs[0];
        if (want_modes && c.count_modes) s->mode = modes[0];
        break;
    }
    if (!s->connector || !s->crtc) {
        fprintf(stderr, "pmn-kms: no connected pipe\n");
        return -1;
    }
    struct drm_mode_crtc crtc;
    memset(&crtc, 0, sizeof crtc);
    crtc.crtc_id = s->crtc;
    if (xioctl(fd, DRM_IOCTL_MODE_GETCRTC, &crtc) == 0) {
        s->fb = crtc.fb_id; s->x = crtc.x; s->y = crtc.y;
        if (crtc.mode_valid) s->mode = crtc.mode;
    }
    return s->mode.hdisplay ? 0 : -1;
}

static int write_saved(const char *path, const struct saved *s) {
    FILE *f = fopen(path, "w");
    if (!f) return -1;
    fprintf(f, "%u %u %u %u %u\n", s->crtc, s->connector, s->fb, s->x, s->y);
    const unsigned char *p = (const unsigned char *)&s->mode;
    for (size_t i = 0; i < sizeof s->mode; i++) fprintf(f, "%02x", p[i]);
    fputc('\n', f);
    return fclose(f);
}

static int read_saved(const char *path, struct saved *s) {
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    memset(s, 0, sizeof *s);
    int ok = fscanf(f, "%u %u %u %u %u", &s->crtc, &s->connector, &s->fb, &s->x, &s->y) == 5;
    unsigned char *p = (unsigned char *)&s->mode;
    for (size_t i = 0; ok && i < sizeof s->mode; i++) {
        unsigned v;
        if (fscanf(f, "%2x", &v) != 1) ok = 0; else p[i] = (unsigned char)v;
    }
    fclose(f);
    return ok ? 0 : -1;
}

/* A dumb XRGB framebuffer of the mode size. Returns the fb id, 0 on failure. */
static uint32_t dumb_fb(int fd, const struct drm_mode_modeinfo *m, int bars) {
    struct drm_mode_create_dumb cd;
    memset(&cd, 0, sizeof cd);
    cd.width = m->hdisplay; cd.height = m->vdisplay; cd.bpp = 32;
    if (xioctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &cd) < 0) return 0;
    struct drm_mode_fb_cmd fb;
    memset(&fb, 0, sizeof fb);
    fb.width = cd.width; fb.height = cd.height; fb.pitch = cd.pitch;
    fb.bpp = 32; fb.depth = 24; fb.handle = cd.handle;
    if (xioctl(fd, DRM_IOCTL_MODE_ADDFB, &fb) < 0) return 0;
    struct drm_mode_map_dumb md;
    memset(&md, 0, sizeof md);
    md.handle = cd.handle;
    if (xioctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &md) == 0) {
        uint32_t *px = mmap(0, cd.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, md.offset);
        if (px != MAP_FAILED) {
            static const uint32_t col[8] = { 0xffffff, 0xffff00, 0x00ffff, 0x00ff00,
                                             0xff00ff, 0xff0000, 0x0000ff, 0x000000 };
            for (uint32_t y = 0; y < cd.height; y++)
                for (uint32_t x = 0; x < cd.width; x++)
                    px[y * (cd.pitch / 4) + x] = bars ? col[x * 8 / cd.width] : 0;
            munmap(px, cd.size);
        }
    }
    return fb.fb_id;
}

static int set_crtc(int fd, const struct saved *s, uint32_t fb, uint32_t x, uint32_t y) {
    struct drm_mode_crtc c;
    uint32_t conn = s->connector;
    memset(&c, 0, sizeof c);
    c.crtc_id = s->crtc; c.fb_id = fb; c.x = x; c.y = y;
    c.set_connectors_ptr = (uintptr_t)&conn; c.count_connectors = 1;
    c.mode = s->mode; c.mode_valid = 1;
    return xioctl(fd, DRM_IOCTL_MODE_SETCRTC, &c);
}

static int overlay_plane(int fd, const struct saved *pipe) {
    uint32_t crtcs[MAXOBJ], planes[MAXOBJ];
    struct drm_mode_card_res res = {.crtc_id_ptr = (uintptr_t)crtcs, .count_crtcs = MAXOBJ};
    struct drm_mode_get_plane_res list = {
        .plane_id_ptr = (uintptr_t)planes, .count_planes = MAXOBJ
    };
    struct drm_set_client_cap universal = {.capability = DRM_CLIENT_CAP_UNIVERSAL_PLANES, .value = 1};
    if (xioctl(fd, DRM_IOCTL_SET_CLIENT_CAP, &universal) < 0 ||
        xioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0 || res.count_crtcs > MAXOBJ ||
        xioctl(fd, DRM_IOCTL_MODE_GETPLANERESOURCES, &list) < 0 || list.count_planes > MAXOBJ)
        return -1;

    uint32_t mask = 0;
    for (uint32_t i = 0; i < res.count_crtcs; i++)
        if (crtcs[i] == pipe->crtc) mask = 1U << i;
    for (uint32_t i = 0; i < list.count_planes; i++) {
        struct drm_mode_get_plane plane = {.plane_id = planes[i]};
        if (xioctl(fd, DRM_IOCTL_MODE_GETPLANE, &plane) < 0 ||
            plane.fb_id || plane.crtc_id || !(plane.possible_crtcs & mask)) continue;

        uint32_t props[MAXOBJ];
        uint64_t values[MAXOBJ];
        struct drm_mode_obj_get_properties obj = {
            .props_ptr = (uintptr_t)props, .prop_values_ptr = (uintptr_t)values,
            .count_props = MAXOBJ, .obj_id = planes[i], .obj_type = DRM_MODE_OBJECT_PLANE
        };
        if (xioctl(fd, DRM_IOCTL_MODE_OBJ_GETPROPERTIES, &obj) < 0 || obj.count_props > MAXOBJ)
            continue;
        for (uint32_t j = 0; j < obj.count_props; j++) {
            struct drm_mode_get_property prop = {.prop_id = props[j]};
            if (values[j] == OVERLAY_PLANE_TYPE &&
                xioctl(fd, DRM_IOCTL_MODE_GETPROPERTY, &prop) == 0 &&
                strcmp(prop.name, "type") == 0) return (int)planes[i];
        }
    }
    return -1;
}

struct indicator {
    int fd;
    uint32_t *pixels;
    struct drm_mode_create_dumb buffer;
};

static void paint_bar(struct indicator *bar, unsigned level, unsigned max) {
    const unsigned width = bar->buffer.width, height = bar->buffer.height;
    const unsigned fill = (width - 8) * level / max;
    for (unsigned y = 0; y < height; y++) {
        uint32_t *row = bar->pixels + y * (bar->buffer.pitch / 4);
        for (unsigned x = 0; x < width; x++) {
            if (x < 4 || x >= width - 4 || y < 4 || y >= height - 4)
                row[x] = 0x141414;
            else
                row[x] = x < 4 + fill ? 0xf2f2f2 : 0x565656;
        }
    }
}

static void close_bar(struct indicator *bar) {
    if (bar->pixels != MAP_FAILED) munmap(bar->pixels, bar->buffer.size);
    if (bar->fd >= 0) close(bar->fd); /* removes only our own framebuffer */
    bar->pixels = MAP_FAILED;
    bar->fd = -1;
}

static int show_bar(struct indicator *bar, unsigned level, unsigned max) {
    struct saved pipe;
    bar->fd = open_card();
    if (bar->fd < 0) return -1;
    /* A port may not have modeset yet. Do not retain the display fd then. */
    if (find_pipe(bar->fd, &pipe, 0) < 0 || !pipe.fb || pipe.mode.hdisplay < 176)
        return -1;
    int plane = overlay_plane(bar->fd, &pipe);
    if (plane < 0) return -1;

    bar->buffer = (struct drm_mode_create_dumb){.width = 160, .height = 20, .bpp = 32};
    if (xioctl(bar->fd, DRM_IOCTL_MODE_CREATE_DUMB, &bar->buffer) < 0) return -1;
    struct drm_mode_fb_cmd fb = {
        .width = bar->buffer.width, .height = bar->buffer.height, .bpp = 32, .depth = 24,
        .pitch = bar->buffer.pitch, .handle = bar->buffer.handle
    };
    struct drm_mode_map_dumb map = {.handle = bar->buffer.handle};
    if (xioctl(bar->fd, DRM_IOCTL_MODE_ADDFB, &fb) < 0 ||
        xioctl(bar->fd, DRM_IOCTL_MODE_MAP_DUMB, &map) < 0) return -1;
    bar->pixels = mmap(NULL, bar->buffer.size, PROT_READ | PROT_WRITE, MAP_SHARED,
                       bar->fd, map.offset);
    if (bar->pixels == MAP_FAILED) return -1;
    paint_bar(bar, level, max);
    struct drm_mode_set_plane view = {
        .plane_id = (uint32_t)plane, .crtc_id = pipe.crtc, .fb_id = fb.fb_id,
        .crtc_x = (pipe.mode.hdisplay - bar->buffer.width) / 2, .crtc_y = 16,
        .crtc_w = bar->buffer.width, .crtc_h = bar->buffer.height,
        .src_w = bar->buffer.width << 16, .src_h = bar->buffer.height << 16
    };
    if (xioctl(bar->fd, DRM_IOCTL_MODE_SETPLANE, &view) < 0) return -1;
    printf("volume bar plane=%d fb=%u crtc=%u game_fb=%u\n", plane, fb.fb_id, pipe.crtc, pipe.fb);
    fflush(stdout);
    return 0;
}

static int volume_bar(void) {
    struct indicator bar = {.fd = -1, .pixels = MAP_FAILED};
    struct pollfd input = {.fd = STDIN_FILENO, .events = POLLIN};
    for (;;) {
        int ready = poll(&input, 1, bar.fd < 0 ? -1 : 1000);
        if (ready == 0) { close_bar(&bar); continue; }
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0 || !(input.revents & POLLIN)) break;
        uint8_t level[2];
        ssize_t size = recv(input.fd, level, sizeof level, 0);
        if (size == 0) break;
        if (size != sizeof level || level[1] == 0 || level[0] > level[1]) continue;
        if (bar.fd >= 0) paint_bar(&bar, level[0], level[1]);
        else if (show_bar(&bar, level[0], level[1]) < 0) {
            int error = errno;
            close_bar(&bar);
            if (error == EACCES || error == EPERM) break;
        }
    }
    close_bar(&bar);
    return 0;
}

int main(int argc, char **argv) {
    const char *cmd = argc > 1 ? argv[1] : "";
    if (!strcmp(cmd, "volume-bar")) return volume_bar();
    struct saved s;
    int fd = open_card();
    if (fd < 0) return 2;

    if (!strcmp(cmd, "check")) {
        if (take_master(fd, 0) < 0) { printf("held errno=%d\n", errno); return 1; }
        xioctl(fd, DRM_IOCTL_DROP_MASTER, 0);
        printf("free\n");
        return 0;
    }
    if (!strcmp(cmd, "save") && argc > 2) {
        if (find_pipe(fd, &s, 0) < 0) return 1;
        if (write_saved(argv[2], &s) < 0) { perror("pmn-kms: save"); return 1; }
        printf("saved crtc=%u connector=%u fb=%u %ux%u\n", s.crtc, s.connector, s.fb,
               s.mode.hdisplay, s.mode.vdisplay);
        return 0;
    }
    if (!strcmp(cmd, "restore") && argc > 2) {
        int hold = argc > 3 ? atoi(argv[3]) : 0;
        if (read_saved(argv[2], &s) < 0) { fprintf(stderr, "pmn-kms: bad save file\n"); return 1; }
        if (take_master(fd, 3000) < 0) { fprintf(stderr, "pmn-kms: no master: %s\n", strerror(errno)); return 1; }
        int own = 0;
        /* First choice: the composer's own last frame, still alive in its file. */
        if (!s.fb || set_crtc(fd, &s, s.fb, s.x, s.y) < 0) {
            uint32_t fb = dumb_fb(fd, &s.mode, 0);
            if (!fb || set_crtc(fd, &s, fb, 0, 0) < 0) {
                fprintf(stderr, "pmn-kms: SETCRTC: %s\n", strerror(errno));
                xioctl(fd, DRM_IOCTL_DROP_MASTER, 0);
                return 1;
            }
            own = 1;
        }
        xioctl(fd, DRM_IOCTL_DROP_MASTER, 0);
        printf("restored %s\n", own ? "black" : "composer-frame");
        fflush(stdout);
        /* Keep our black frame alive until the composer has shown its own. */
        if (own && hold > 0) usleep((useconds_t)hold * 1000);
        return 0;
    }
    if (!strcmp(cmd, "bars") && argc > 2) {
        if (take_master(fd, 3000) < 0) { fprintf(stderr, "pmn-kms: no master: %s\n", strerror(errno)); return 1; }
        if (find_pipe(fd, &s, 1) < 0) return 1;
        uint32_t fb = dumb_fb(fd, &s.mode, 1);
        if (!fb || set_crtc(fd, &s, fb, 0, 0) < 0) { fprintf(stderr, "pmn-kms: SETCRTC: %s\n", strerror(errno)); return 1; }
        printf("bars %ux%u crtc=%u\n", s.mode.hdisplay, s.mode.vdisplay, s.crtc);
        fflush(stdout);
        sleep((unsigned)atoi(argv[2]));
        return 0; /* closing the file removes the fb and gives up master */
    }
    fprintf(stderr, "usage: pmn-kms check | save FILE | restore FILE [HOLDMS] | bars SECONDS\n");
    return 2;
}
