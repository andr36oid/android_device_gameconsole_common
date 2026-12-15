// Read the real userdata policy before init loads the persistent properties.
// Android 11 persistent_properties.proto uses length-delimited records only.
#include <fcntl.h>
#include <stddef.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

struct bytes {
    const unsigned char *p;
    const unsigned char *end;
};

static int string_field(struct bytes *in, unsigned char tag, struct bytes *out) {
    if (in->p == in->end || *in->p++ != tag) return -1;
    size_t length = 0;
    for (unsigned int shift = 0; shift <= 14; shift += 7) {
        if (in->p == in->end) return -1;
        unsigned char byte = *in->p++;
        length |= (size_t)(byte & 127) << shift;
        if (!(byte & 128)) {
            if (length > (size_t)(in->end - in->p)) return -1;
            *out = (struct bytes){in->p, in->p + length};
            in->p += length;
            return 0;
        }
    }
    return -1;
}

static int equals(struct bytes value, const char *literal) {
    size_t length = value.end - value.p;
    return strlen(literal) == length && !memcmp(value.p, literal, length);
}

int a36_early_android_policy(const char *path) {
    unsigned char file[32768];
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return 2;
    struct stat status;
    if (fstat(fd, &status) || !S_ISREG(status.st_mode) || status.st_uid != 0 ||
        status.st_size <= 0 || (size_t)status.st_size > sizeof(file)) {
        close(fd);
        return 2;
    }
    ssize_t n = read(fd, file, (size_t)status.st_size);
    close(fd);
    if (n != status.st_size) return 2;

    struct bytes data = {file, file + n};
    unsigned int seen = 0;
    while (data.p != data.end) {
        struct bytes record, name, value;
        if (string_field(&data, 10, &record) ||
            string_field(&record, 10, &name) ||
            string_field(&record, 18, &value) || record.p != record.end) return 2;
        unsigned int flag = 0;
        if (equals(name, "persist.andr36oid.subsystem.default")) {
            flag = 1;
            if (!equals(value, "android")) return 1;
        } else if (equals(name, "persist.andr36oid.subsystem.boot_menu")) {
            flag = 2;
        } else if (equals(name, "persist.andr36oid.subsystem.dirty")) {
            flag = 4;
        } else if (equals(name, "persist.andr36oid.subsystem.autostart_failures")) {
            flag = 8;
        } else if (equals(name, "persist.andr36oid.subsystem.manual_failures")) {
            flag = 16;
        } else if (equals(name, "persist.andr36oid.subsystem.autostart_error")) {
            flag = 32;
            if (!equals(value, "")) return 1;
        }
        if (flag > 1 && flag < 32 && !equals(value, "0") && !equals(value, "")) return 1;
        if (seen & flag) return 2;
        seen |= flag;
    }
    // Require an explicit Android default. Unknown policy follows stock admission.
    return (seen & 1) ? 0 : 1;
}
