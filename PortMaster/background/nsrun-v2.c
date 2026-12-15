/* andr36oid-nsrun: run a Linux root as a background container beside Android.
 *
 * One small static program, no libraries. It builds the namespaces, joins the
 * cgroups it is given, assembles the root (read-only lower + writable upper by
 * overlayfs), builds a minimal /dev, pivots into the root, drops capabilities
 * and starts the root's own init. A supervisor process stays outside, owns the
 * console log and the state file, and stops the container on SIGTERM.
 *
 *   andr36oid-nsrun run [options] -- INIT [ARGS...]
 *   andr36oid-nsrun enter --pid PID [--start TICKS] [--ns LIST] [options] -- CMD...
 *   andr36oid-nsrun detect ROOTDIR          prints the init kind
 *   andr36oid-nsrun probe FILE [OFFSET]     prints ext4|erofs|squashfs|btrfs|unknown
 *   andr36oid-nsrun features                prints what this kernel offers
 *   andr36oid-nsrun netwatch --lock FILE -- CMD...   run CMD after route/link changes
 *   andr36oid-nsrun as-uid UID GID -- CMD...
 *   andr36oid-nsrun version
 *
 * Accident protection, not an enclave: no host block devices, no host /data,
 * no module loading, no kexec/swap/acct, no wake locks, no clock changes. */
#define _GNU_SOURCE
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <grp.h>
#include <ftw.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <net/if.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <linux/audit.h>
#include <linux/capability.h>
#include <linux/filter.h>
#include <linux/loop.h>
#include <linux/fs.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <linux/seccomp.h>

#define NSRUN_VERSION "2"
#ifndef CLONE_NEWCGROUP
#define CLONE_NEWCGROUP 0x02000000
#endif
#ifndef MS_PRIVATE
#define MS_PRIVATE (1 << 18)
#endif
#ifndef PR_SET_CHILD_SUBREAPER
#define PR_SET_CHILD_SUBREAPER 36
#endif
#ifndef PR_CAP_AMBIENT
#define PR_CAP_AMBIENT 47
#define PR_CAP_AMBIENT_CLEAR_ALL 4
#endif
#define MAXLIST 32
#define LOG_LIMIT (512 * 1024)

static const char *prog = "andr36oid-nsrun";

static void die(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    fprintf(stderr, "%s: ", prog); vfprintf(stderr, fmt, ap);
    if (errno) fprintf(stderr, ": %s", strerror(errno));
    fputc('\n', stderr); va_end(ap); exit(125);
}

/* ---- small helpers -------------------------------------------------------- */
static int write_file(const char *path, const char *text) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t n = write(fd, text, strlen(text));
    int saved = errno; close(fd); errno = saved;
    return n == (ssize_t)strlen(text) ? 0 : -1;
}
static int mkdir_p(const char *path, mode_t mode) {
    char tmp[PATH_MAX];
    if (snprintf(tmp, sizeof tmp, "%s", path) >= (int)sizeof tmp) { errno = ENAMETOOLONG; return -1; }
    for (char *p = tmp + 1; *p; p++) {
        if (*p != '/') continue;
        *p = 0; if (mkdir(tmp, mode) && errno != EEXIST) return -1; *p = '/';
    }
    return (mkdir(tmp, mode) && errno != EEXIST) ? -1 : 0;
}
static unsigned long long proc_start(pid_t pid) {
    char path[64], buf[1024]; snprintf(path, sizeof path, "/proc/%d/stat", (int)pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC); if (fd < 0) return 0;
    ssize_t n = read(fd, buf, sizeof buf - 1); close(fd); if (n <= 0) return 0; buf[n] = 0;
    char *p = strrchr(buf, ')'); if (!p || p[2]=='Z' || p[2]=='X') return 0;
    /* Field 22 overall is the 20th field after the ") " separator. */
    int field = 0; for (p += 2; *p && field < 19; p++) if (*p == ' ') field++;
    return strtoull(p, NULL, 10);
}
static void read_boot_id(char *out, size_t len) {
    out[0] = 0; int fd = open("/proc/sys/kernel/random/boot_id", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return; ssize_t n = read(fd, out, len - 1); close(fd);
    if (n < 0) n = 0; out[n] = 0; char *nl = strchr(out, '\n'); if (nl) *nl = 0;
}
static long uptime_s(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (long)t.tv_sec; }
static long long now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000LL + t.tv_nsec / 1000000; }
static bool exists(const char *p) { return access(p, F_OK) == 0; }
static int join_cgroup(const char *dir) {
    char path[PATH_MAX]; snprintf(path, sizeof path, "%s/cgroup.procs", dir);
    return write_file(path, "0");
}

/* ---- filesystem probes ---------------------------------------------------- */
static const char *probe_fs(const char *file, unsigned long long off) {
    unsigned char b[2048]; int fd = open(file, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return "missing";
    ssize_t n = pread(fd, b, sizeof b, (off_t)off);
    unsigned char super[144];
    ssize_t bn = off <= (unsigned long long)LLONG_MAX-65536 ? pread(fd,super,sizeof super,(off_t)(off+65536)) : -1;
    close(fd);
    if(bn==(ssize_t)sizeof super && !memcmp(super+64,"_BHRfS_M",8)) return "btrfs";
    if (n < 1100) return "unknown";
    if (!memcmp(b, "hsqs", 4)) return "squashfs";
    if (b[1024] == 0xe2 && b[1025] == 0xe1 && b[1026] == 0xf5 && b[1027] == 0xe0) return "erofs";
    if (b[1024 + 0x38] == 0x53 && b[1024 + 0x39] == 0xef) return "ext4";
    return "unknown";
}
static bool is_link_to(const char *root, const char *path, const char *needle) {
    char p[PATH_MAX], t[PATH_MAX]; snprintf(p, sizeof p, "%s%s", root, path);
    ssize_t n = readlink(p, t, sizeof t - 1); if (n <= 0) return false; t[n] = 0;
    return strstr(t, needle) != NULL;
}
static bool has(const char *root, const char *path) {
    char p[PATH_MAX]; snprintf(p, sizeof p, "%s%s", root, path); return exists(p);
}
static bool file_has(const char *root, const char *path, const char *needle) {
    char p[PATH_MAX], buf[8192]; snprintf(p, sizeof p, "%s%s", root, path);
    int fd = open(p, O_RDONLY | O_CLOEXEC); if (fd < 0) return false;
    ssize_t n = read(fd, buf, sizeof buf - 1); close(fd); if (n <= 0) return false; buf[n] = 0;
    return strstr(buf, needle) != NULL;
}
/* Order matters: OpenWrt also ships busybox; Debian may keep sysvinit files. */
static const char *detect_init(const char *root) {
    if (has(root, "/sbin/procd") && (is_link_to(root, "/sbin/init", "procd") || has(root, "/etc/rc.common")))
        return "procd";
    if (is_link_to(root, "/sbin/init", "systemd") || (!has(root, "/sbin/init") &&
        (has(root, "/lib/systemd/systemd") || has(root, "/usr/lib/systemd/systemd"))))
        return "systemd";
    if (is_link_to(root, "/sbin/init", "openrc-init")) return "openrc";
    if (has(root, "/sbin/init") && file_has(root, "/etc/inittab", "openrc")) return "openrc";
    if (has(root, "/sbin/init") && is_link_to(root, "/sbin/init", "busybox")) return "busybox";
    if (has(root, "/sbin/init") && has(root, "/etc/inittab")) return "sysv";
    return "command";
}
static const char *detect_mounted(const char *root) {
    int p[2]; if(pipe2(p,O_CLOEXEC)) return "command";
    pid_t child=fork(); if(child<0) { close(p[0]); close(p[1]); return "command"; }
    if(!child) { close(p[0]); if(chroot(root)||chdir("/")) _exit(125);
        const char *k=detect_init(""); ssize_t n=write(p[1],k,strlen(k)); (void)n; _exit(0); }
    close(p[1]); static char kind[32]; ssize_t n=read(p[0],kind,sizeof kind-1);
    close(p[0]); int st; waitpid(child,&st,0); if(n<=0) return "command";
    kind[n]=0; return kind;
}
static const char *init_path(const char *kind, const char *root) {
    if (!strcmp(kind, "systemd")) {
        if (has(root, "/sbin/init")) return "/sbin/init";
        return has(root, "/lib/systemd/systemd") ? "/lib/systemd/systemd" : "/usr/lib/systemd/systemd";
    }
    if (!strcmp(kind,"procd")) return "/sbin/procd";
    if (!strcmp(kind, "busybox") || !strcmp(kind, "sysv") ||
        !strcmp(kind, "openrc")) return "/sbin/init";
    return NULL;
}
/* systemd is glibc: its SIGRTMIN is 34, so RTMIN+3 is 37 whatever libc we use. */
static int stop_signal_for(const char *kind) {
    if (!strcmp(kind, "systemd")) return 37;
    if (!strcmp(kind, "procd") || !strcmp(kind, "busybox") || !strcmp(kind, "openrc")) return SIGUSR2;
    if (!strcmp(kind, "sysv")) return SIGTERM; /* frontend supplies shutdown -h now */
    return SIGTERM;
}

/* ---- loop devices (read-only lower, read-write state image) --------------- */
static int loop_attach(const char *file, unsigned long long off, bool ro, char *dev, size_t devlen) {
    int ctl = open("/dev/loop-control", O_RDWR | O_CLOEXEC);
    if (ctl < 0) return -1;
    int bfd = open(file, (ro ? O_RDONLY : O_RDWR) | O_CLOEXEC);
    if (bfd < 0) { int e = errno; close(ctl); errno = e; return -1; }
    for (int attempt = 0; attempt < 8; attempt++) {
        int n = ioctl(ctl, LOOP_CTL_GET_FREE);
        if (n < 0) break;
        int lfd = -1;
        for (int wait = 0; wait < 50 && lfd < 0; wait++) {   /* ueventd may add the node late */
            snprintf(dev, devlen, "/dev/block/loop%d", n);
            lfd = open(dev, (ro ? O_RDONLY : O_RDWR) | O_CLOEXEC);
            if (lfd < 0) { snprintf(dev, devlen, "/dev/loop%d", n); lfd = open(dev, (ro ? O_RDONLY : O_RDWR) | O_CLOEXEC); }
            if (lfd < 0) usleep(20000);
        }
        if (lfd < 0) break;
        if (ioctl(lfd, LOOP_SET_FD, bfd)) { close(lfd); if (errno == EBUSY) continue; break; }
        struct loop_info64 info; memset(&info, 0, sizeof info);
        info.lo_offset = off; info.lo_flags = LO_FLAGS_AUTOCLEAR;
        const char *base = strrchr(file, '/'); base = base ? base + 1 : file;
        snprintf((char *)info.lo_file_name, sizeof info.lo_file_name, "%s", base);
        if (ioctl(lfd, LOOP_SET_STATUS64, &info)) { int e = errno; ioctl(lfd, LOOP_CLR_FD, 0); close(lfd); errno = e; break; }
        close(ctl); close(bfd);
        return lfd;   /* caller mounts, then closes: autoclear frees it with the mount */
    }
    int e = errno; close(ctl); close(bfd); errno = e ? e : ENODEV; return -1;
}

/* ---- options -------------------------------------------------------------- */
struct opts {
    const char *id, *hostname, *lower, *lower_type, *upper, *state_image, *rundir, *lock;
    const char *console, *init_kind, *net, *net_setup, *cgroup2_root, *stop_exec, *cg1_systemd;
    unsigned long long lower_off;
    const char *cgroups[MAXLIST]; int ncg;
    const char *escape[MAXLIST]; int nescape;
    const char *binds[MAXLIST]; int nbinds;
    const char *envs[MAXLIST]; int nenv;
    const char *keep_caps[MAXLIST]; int nkeep;
    int stop_timeout, oom_adj, tmp_mb, stop_sig; bool daemon, tun, nnp;
    char **argv;
};
static void usage(void) {
    fprintf(stderr,
      "usage: %s run --rundir DIR --lower PATH [--lower-type dir|ext4|erofs|squashfs|btrfs] [--lower-offset N]\n"
      "          [--upper DIR | --state-image FILE] [--id ID] [--hostname H] [--lock FILE]\n"
      "          [--init auto|systemd|procd|openrc|busybox|sysv|command] [--net host|new|none]\n"
      "          [--net-setup CMD] [--cgroup DIR]... [--escape-cgroup DIR]... [--cgroup2-root DIR]\n"
      "          [--bind SRC:DST[:ro]]... [--env K=V]... [--keep-cap NAME]... [--stop-signal N]\n"
      "          [--stop-exec CMD] [--stop-timeout S] [--oom-score-adj N] [--tmp-mb N] [--tun]\n"
      "          [--no-new-privs] [--daemon] -- [INIT ARGS...]\n"
      "       %s enter --pid PID [--start TICKS] [--ns all|net] [--cgroup DIR]... [--host-net] -- CMD...\n"
      "       %s detect ROOT | probe FILE [OFFSET] | features | version\n"
      "       %s netwatch --lock FILE -- CMD... | as-uid UID GID -- CMD...\n", prog, prog, prog, prog);
    exit(2);
}
static void add(const char **list, int *n, const char *v) { if (*n >= MAXLIST) die("too many list options"); list[(*n)++] = v; }
static void parse_run(int argc, char **argv, struct opts *o) {
    memset(o, 0, sizeof *o);
    o->stop_timeout = 20; o->oom_adj = 600; o->tmp_mb = 64; o->net = "host"; o->init_kind = "auto";
    o->lower_type = "dir"; o->id = "container"; o->stop_sig = -1;
    int i = 2;
    for (; i < argc; i++) {
        const char *a = argv[i];
#define VAL() (i + 1 < argc ? argv[++i] : (usage(), ""))
        if (!strcmp(a, "--")) { i++; break; }
        else if (!strcmp(a, "--id")) o->id = VAL();
        else if (!strcmp(a, "--hostname")) o->hostname = VAL();
        else if (!strcmp(a, "--lower")) o->lower = VAL();
        else if (!strcmp(a, "--lower-type")) o->lower_type = VAL();
        else if (!strcmp(a, "--lower-offset")) o->lower_off = strtoull(VAL(), NULL, 10);
        else if (!strcmp(a, "--upper")) o->upper = VAL();
        else if (!strcmp(a, "--state-image")) o->state_image = VAL();
        else if (!strcmp(a, "--rundir")) o->rundir = VAL();
        else if (!strcmp(a, "--lock")) o->lock = VAL();
        else if (!strcmp(a, "--console")) o->console = VAL();
        else if (!strcmp(a, "--init")) o->init_kind = VAL();
        else if (!strcmp(a, "--net")) o->net = VAL();
        else if (!strcmp(a, "--net-setup")) o->net_setup = VAL();
        else if (!strcmp(a, "--cgroup")) add(o->cgroups, &o->ncg, VAL());
        else if (!strcmp(a, "--escape-cgroup")) add(o->escape, &o->nescape, VAL());
        else if (!strcmp(a, "--cgroup1-systemd")) o->cg1_systemd = VAL();
        else if (!strcmp(a, "--cgroup2-root")) o->cgroup2_root = VAL();
        else if (!strcmp(a, "--bind")) add(o->binds, &o->nbinds, VAL());
        else if (!strcmp(a, "--env")) add(o->envs, &o->nenv, VAL());
        else if (!strcmp(a, "--keep-cap")) add(o->keep_caps, &o->nkeep, VAL());
        else if (!strcmp(a, "--stop-signal")) o->stop_sig = atoi(VAL());
        else if (!strcmp(a, "--stop-exec")) o->stop_exec = VAL();
        else if (!strcmp(a, "--stop-timeout")) o->stop_timeout = atoi(VAL());
        else if (!strcmp(a, "--oom-score-adj")) o->oom_adj = atoi(VAL());
        else if (!strcmp(a, "--tmp-mb")) o->tmp_mb = atoi(VAL());
        else if (!strcmp(a, "--tun")) o->tun = true;
        else if (!strcmp(a, "--no-new-privs")) o->nnp = true;
        else if (!strcmp(a, "--daemon")) o->daemon = true;
        else usage();
#undef VAL
    }
    o->argv = argv + i;
    if (!o->rundir || !o->lower) usage();
    if (strcmp(o->net, "host") && strcmp(o->net, "new") && strcmp(o->net, "none")) usage();
}

/* ---- capabilities and seccomp --------------------------------------------- */
struct capname { const char *name; int cap; };
static const struct capname capnames[] = {
    {"sys_admin", 21}, {"net_admin", 12}, {"sys_boot", 22}, {"mknod", 27}, {"sys_time", 25},
    {"sys_rawio", 17}, {"sys_module", 16}, {NULL, 0}};
static bool keep_requested(const struct opts *o, int cap) {
    for (int i = 0; i < o->nkeep; i++)
        for (const struct capname *c = capnames; c->name; c++)
            if (!strcmp(o->keep_caps[i], c->name) && c->cap == cap) return true;
    return false;
}
/* Returns 0 or -1. 'kind' decides what an init needs; 'hostnet' drops NET_ADMIN. */
static int drop_caps(const struct opts *o, const char *kind, bool hostnet) {
    uint64_t drop = 0;
    static const int always[] = {2 /*DAC_READ_SEARCH*/, 9 /*LINUX_IMMUTABLE*/, 16 /*SYS_MODULE*/,
        17 /*SYS_RAWIO*/, 20 /*SYS_PACCT*/, 25 /*SYS_TIME*/, 26 /*SYS_TTY_CONFIG*/, 27 /*MKNOD*/,
        30 /*AUDIT_CONTROL*/, 32 /*MAC_OVERRIDE*/, 33 /*MAC_ADMIN*/, 34 /*SYSLOG*/, 35 /*WAKE_ALARM*/,
        36 /*BLOCK_SUSPEND*/, 37 /*AUDIT_READ*/, 38 /*PERFMON*/, 39 /*BPF*/, 40 /*CHECKPOINT_RESTORE*/};
    for (unsigned i = 0; i < sizeof always / sizeof *always; i++) drop |= 1ULL << always[i];
    bool plain = !strcmp(kind, "command");
    /* reboot() inside a child PID namespace only ends that namespace (and
     * kexec is not built on either kernel line); an init needs it to exit. */
    if (plain) drop |= 1ULL << 22;
    if (plain) drop |= 1ULL << 21;
    if (hostnet) drop |= 1ULL << 12;
    for (int cap = 0; cap < 64; cap++) if (keep_requested(o, cap)) drop &= ~(1ULL << cap);
    for (int cap = 0; cap < 64; cap++) {
        if (!(drop & (1ULL << cap))) continue;
        if (prctl(PR_CAPBSET_READ, cap, 0, 0, 0) < 0) continue;     /* unknown to this kernel */
        if (prctl(PR_CAPBSET_DROP, cap, 0, 0, 0)) return -1;
    }
    prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0);
    struct __user_cap_header_struct h = {_LINUX_CAPABILITY_VERSION_3, 0};
    struct __user_cap_data_struct d[2];
    if (syscall(SYS_capget, &h, d)) return -1;
    for (int k = 0; k < 2; k++) {
        uint32_t m = ~(uint32_t)(drop >> (32 * k));
        d[k].effective &= m; d[k].permitted &= m; d[k].inheritable &= m;
    }
    return syscall(SYS_capset, &h, d) ? -1 : 0;
}
#if defined(__aarch64__)
#define NATIVE_ARCH AUDIT_ARCH_AARCH64
#define COMPAT_ARCH AUDIT_ARCH_ARM
#elif defined(__x86_64__)
#define NATIVE_ARCH AUDIT_ARCH_X86_64
#define COMPAT_ARCH AUDIT_ARCH_I386
#elif defined(__arm__)
#define NATIVE_ARCH AUDIT_ARCH_ARM
#define COMPAT_ARCH 0xffffffff
#endif
static int install_seccomp(void) {
    /* Each supported ABI needs its own syscall numbers. ARM EABI guests
     * inherit this filter through exec from the native AArch64 supervisor. */
    static const int denied[] = {
        __NR_init_module, __NR_delete_module, __NR_swapon, __NR_swapoff, __NR_acct, __NR_sync, __NR_syncfs,
#ifdef __NR_finit_module
        __NR_finit_module,
#endif
#ifdef __NR_kexec_load
        __NR_kexec_load,
#endif
#ifdef __NR_kexec_file_load
        __NR_kexec_file_load,
#endif
#ifdef __NR_open_by_handle_at
        __NR_open_by_handle_at,
#endif
    };
    struct sock_filter f[128]; unsigned n = 0;
#define S(c,k) f[n++] = (struct sock_filter)BPF_STMT(c,k)
#define J(c,k,t,e) f[n++] = (struct sock_filter)BPF_JUMP(c,k,t,e)
    S(BPF_LD|BPF_W|BPF_ABS, offsetof(struct seccomp_data,arch));
    unsigned native_jump=n;
    J(BPF_JMP|BPF_JEQ|BPF_K,NATIVE_ARCH,0,0);
#ifdef __aarch64__
    unsigned compat_jump=n;
    J(BPF_JMP|BPF_JEQ|BPF_K,AUDIT_ARCH_ARM,0,0);
#endif
    S(BPF_RET|BPF_K,SECCOMP_RET_ERRNO|EPERM);
    unsigned native_begin=n;
    S(BPF_LD|BPF_W|BPF_ABS,offsetof(struct seccomp_data,nr));
#ifdef __x86_64__
    J(BPF_JMP|BPF_JSET|BPF_K,0x40000000,0,1);
    S(BPF_RET|BPF_K,SECCOMP_RET_ERRNO|EPERM);
#endif
    for (unsigned i=0; i<sizeof denied/sizeof *denied; i++) {
        J(BPF_JMP|BPF_JEQ|BPF_K,(unsigned)denied[i],0,1);
        S(BPF_RET|BPF_K,SECCOMP_RET_ERRNO|EPERM);
    }
    S(BPF_RET|BPF_K,SECCOMP_RET_ALLOW);
    f[native_jump].jt=(unsigned char)(native_begin-native_jump-1);
#ifdef __aarch64__
    unsigned compat_begin=n;
    /* Linux ARM EABI numbers from the shipped NDK asm/unistd-eabi.h. */
    static const unsigned compat_denied[]={36,51,87,115,128,129,347,371,373,379,401};
    S(BPF_LD|BPF_W|BPF_ABS,offsetof(struct seccomp_data,nr));
    for(unsigned i=0;i<sizeof compat_denied/sizeof *compat_denied;i++){
        J(BPF_JMP|BPF_JEQ|BPF_K,compat_denied[i],0,1);
        S(BPF_RET|BPF_K,SECCOMP_RET_ERRNO|EPERM);
    }
    S(BPF_RET|BPF_K,SECCOMP_RET_ALLOW);
    f[compat_jump].jt=(unsigned char)(compat_begin-compat_jump-1);
#endif
#undef S
#undef J
    struct sock_fprog filter={(unsigned short)n,f};
    return prctl(PR_SET_SECCOMP,SECCOMP_MODE_FILTER,&filter,0,0);
}

/* History runs outside the guest. A missing writer never prevents startup. */
static const char *history_id(void) {const char *id=getenv("A36_HISTORY_ID");if(!id||strlen(id)!=32||strspn(id,"0123456789abcdef")!=32)return NULL;return id;}
static void history_event(const char *command,const char *a,const char *b,const char *c,const char *d) {
    const char *id=history_id(),*state=getenv("A36_HISTORY_STATE"),*helper=getenv("A36_HISTORY_HELPER");
    if(!id||!state||!*state||!helper||access(helper,X_OK))return;
    pid_t child=fork();if(child<0)return;if(!child){execl(helper,helper,"attempt",command,state,id,a,b,c,d,(char *)NULL);_exit(127);}
    long long deadline=now_ms()+1000;int status;
    while(waitpid(child,&status,WNOHANG)==0){if(now_ms()>=deadline){kill(child,SIGKILL);waitpid(child,&status,0);break;}usleep(1000);}
}
static void history_step(int step,const char *edge,long long at) {
    char number[8],stamp[32];snprintf(number,sizeof number,"%d",step);snprintf(stamp,sizeof stamp,"%lld",at);history_event("step",number,edge,"ok",stamp);
}
static long long history_offset_ms;
static void history_clock_init(void){
    struct timespec t;clock_gettime(CLOCK_BOOTTIME,&t);
    FILE *file=fopen("/proc/uptime","re");double seconds=0;
    if(file){int n=fscanf(file,"%lf",&seconds);fclose(file);if(n==1)history_offset_ms=(long long)(seconds*1000)-(t.tv_sec*1000LL+t.tv_nsec/1000000);}
}
static long long history_time(void){struct timespec t;clock_gettime(CLOCK_BOOTTIME,&t);return t.tv_sec*1000LL+t.tv_nsec/1000000+history_offset_ms;}

/* ---- the container side: build the root and exec init ------------------- */
static int report_fd = -1;
static void fail(const char *fmt, ...) {
    char msg[512]; int e = errno; va_list ap; va_start(ap, fmt);
    int n = vsnprintf(msg, sizeof msg, fmt, ap); va_end(ap);
    if (e && n > 0 && n < (int)sizeof msg) snprintf(msg + n, sizeof msg - n, ": %s", strerror(e));
    char line[600]; snprintf(line, sizeof line, "E %s\n", msg);
    if (report_fd >= 0) { ssize_t w = write(report_fd, line, strlen(line)); (void)w; }
    fprintf(stderr, "%s: %s\n", prog, msg); _exit(126);
}
static void exec_failed(const char *path,int error) {
    const char *code=error==ENOEXEC?"wrong_architecture":error==ENOENT?"program_loader_missing":"system_start_failed";
    if(report_fd>=0){char line[96];int size=snprintf(line,sizeof line,"C %s\n",code);ssize_t ignored=write(report_fd,line,(size_t)size);(void)ignored;}
    errno=error;
    if(error==ENOEXEC)fail("startup program cannot run on this console (wrong architecture or invalid executable): %s",path);
    if(error==ENOENT)fail("startup program or its program loader is missing: %s",path);
    fail("exec %s",path);
}
static void report(const char *fmt, ...) {
    char line[600]; va_list ap; va_start(ap, fmt); vsnprintf(line, sizeof line, fmt, ap); va_end(ap);
    if (report_fd >= 0) { ssize_t w = write(report_fd, line, strlen(line)); (void)w; }
}
static void mnt(const char *src, const char *dst, const char *type, unsigned long flags, const char *data) {
    if (mount(src, dst, type, flags, data)) fail("mount %s on %s (%s)", src ? src : "-", dst, type ? type : "bind");
}
static void bind_ro(const char *path) {
    if (!exists(path)) return;
    mnt(path, path, NULL, MS_BIND | MS_REC, NULL);
    mnt(NULL, path, NULL, MS_BIND | MS_REMOUNT | MS_RDONLY | MS_NOSUID | MS_NODEV, NULL);
}
static void bind_rw_self(const char *path) {
    if (!exists(path)) return;
    mnt(path, path, NULL, MS_BIND, NULL);
    mnt(NULL, path, NULL, MS_BIND | MS_REMOUNT | MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
}
static void mount_image(const char *file, const char *type, unsigned long long off, bool ro, const char *dst) {
    char dev[64];
    const char *options=ro&&!strcmp(type,"btrfs")?"nologreplay":NULL;
    if(!strcmp(type,"btrfs")){
        unsigned char super[144];int fd=open(file,O_RDONLY|O_CLOEXEC);
        ssize_t got=fd<0?-1:pread(fd,super,sizeof super,(off_t)(off+65536));
        if(fd>=0)close(fd);
        if(got!=(ssize_t)sizeof super||super[136]!=1||super[137]||super[138]||super[139]||super[140]||super[141]||super[142]||super[143]){
            errno=0;fail("Btrfs roots must contain exactly one device");
        }
        char identity[96];unsigned at=(unsigned)snprintf(identity,sizeof identity,"/sys/fs/btrfs/");
        for(unsigned i=0;i<16;i++){
            if(i==4||i==6||i==8||i==10)identity[at++]='-';
            at+=(unsigned)snprintf(identity+at,sizeof identity-at,"%02x",super[32+i]);
        }
        if(exists(identity)){errno=0;fail("another mounted Btrfs root has the same filesystem identity");}
    }
    struct stat st;
    if (stat(file, &st)) fail("root source %s", file);
    if (S_ISBLK(st.st_mode)) {           /* DARKOS-style partition: mount the block device itself */
        mnt(file, dst, type, ro ? MS_RDONLY : 0, options); report("L -\n"); return;
    }
    int lfd = loop_attach(file, off, ro, dev, sizeof dev);
    if (lfd < 0) fail("loop device for %s", file);
    int rc = mount(dev, dst, type, (ro ? MS_RDONLY : 0) | MS_NOATIME, options);
    int e = errno; close(lfd); errno = e;
    if (rc) fail("mount %s (%s) from %s", file, type, dev);
    report("L %s\n", dev);
}
static void mknode(const char *dev, const char *name, mode_t mode, unsigned maj, unsigned min) {
    char p[PATH_MAX]; snprintf(p, sizeof p, "%s/%s", dev, name);
    if (mknod(p, S_IFCHR | mode, makedev(maj, min))) {
        if(errno!=EPERM) fail("mknod %s",p);
        char src[64]; snprintf(src,sizeof src,"/dev/%s",name);
        struct stat st; if(stat(src,&st)||!S_ISCHR(st.st_mode)||st.st_rdev!=makedev(maj,min)) fail("safe device unavailable");
        int f=open(p,O_CREAT|O_WRONLY|O_CLOEXEC,mode); if(f<0) fail("device target"); close(f);
        mnt(src,p,NULL,MS_BIND,NULL); return;
    }
    chmod(p, mode);
}
static int console_channel[2]={-1,-1};
static void setup_dev(const char *root, bool tun) {
    char dev[PATH_MAX], p[PATH_MAX];
    snprintf(dev, sizeof dev, "%s/dev", root);
    if (mkdir(dev, 0755) && errno != EEXIST) fail("mkdir /dev");
    mnt("tmpfs", dev, "tmpfs", MS_NOSUID | MS_NOEXEC, "mode=755,size=1024k");
    mknode(dev, "null", 0666, 1, 3); mknode(dev, "zero", 0666, 1, 5); mknode(dev, "full", 0666, 1, 7);
    mknode(dev, "random", 0666, 1, 8); mknode(dev, "urandom", 0666, 1, 9); mknode(dev, "tty", 0666, 5, 0);
    if (tun) { snprintf(p, sizeof p, "%s/net", dev); mkdir(p, 0755); mknode(dev, "net/tun", 0666, 10, 200); }
    static const char *dirs[] = {"pts", "shm", "mqueue"};
    for (unsigned i = 0; i < 3; i++) { snprintf(p, sizeof p, "%s/%s", dev, dirs[i]); mkdir(p, 0755); }
    snprintf(p, sizeof p, "%s/pts", dev);
    if (mount("devpts", p, "devpts", MS_NOSUID | MS_NOEXEC, "newinstance,ptmxmode=0666,mode=0620,gid=5"))
        mnt("devpts", p, "devpts", MS_NOSUID | MS_NOEXEC, "newinstance,ptmxmode=0666,mode=0620");
    snprintf(p, sizeof p, "%s/shm", dev); mnt("tmpfs", p, "tmpfs", MS_NOSUID | MS_NODEV, "mode=1777,size=65536k");
    snprintf(p, sizeof p, "%s/mqueue", dev); if (mount("mqueue", p, "mqueue", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL)) rmdir(p);
    static const char *links[][2] = {{"pts/ptmx", "ptmx"}, {"/proc/self/fd", "fd"}, {"/proc/self/fd/0", "stdin"},
        {"/proc/self/fd/1", "stdout"}, {"/proc/self/fd/2", "stderr"}, {"console", "kmsg"}};
    for (unsigned i = 0; i < sizeof links / sizeof *links; i++) {
        snprintf(p, sizeof p, "%s/%s", dev, links[i][1]);
        if (symlink(links[i][0], p)) fail("symlink %s", p);
    }
    snprintf(p, sizeof p, "%s/console", dev);
    int fd = open(p, O_CREAT | O_WRONLY | O_CLOEXEC, 0600); if (fd >= 0) close(fd);
    /* Never bind a host PTY into the guest: init's final remount can
     * change that shared devpts superblock even across mount namespaces. */
    char ptmx[PATH_MAX],slave[PATH_MAX]; snprintf(ptmx,sizeof ptmx,"%s/pts/ptmx",dev);
    int master=open(ptmx,O_RDWR|O_NOCTTY|O_CLOEXEC); if(master<0) fail("private console master");
    unsigned number=0; if(grantpt(master)||unlockpt(master)||ioctl(master,TIOCGPTN,&number)) fail("private console allocation");
    snprintf(slave,sizeof slave,"%s/pts/%u",dev,number); mnt(slave,p,NULL,MS_BIND,NULL);
    char byte='C'; struct iovec io={&byte,1}; char control[CMSG_SPACE(sizeof(int))];
    memset(control,0,sizeof control); struct msghdr msg={0};
    msg.msg_iov=&io; msg.msg_iovlen=1; msg.msg_control=control; msg.msg_controllen=sizeof control;
    struct cmsghdr *cm=CMSG_FIRSTHDR(&msg); cm->cmsg_level=SOL_SOCKET; cm->cmsg_type=SCM_RIGHTS; cm->cmsg_len=CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(cm),&master,sizeof master);
    if(sendmsg(console_channel[1],&msg,0)!=1) fail("pass private console master");
    close(master); close(console_channel[1]); console_channel[1]=-1;
}
/* Replace a symlink or create a missing target inside the new root, so a bind
 * lands on the path the guest reads (as the full-screen broker does). */
static void prepare_target(const char *target, bool dir) {
    struct stat st;
    if (!lstat(target, &st) && S_ISLNK(st.st_mode)) unlink(target);
    if (!lstat(target, &st)) return;
    char parent[PATH_MAX]; snprintf(parent, sizeof parent, "%s", target);
    char *slash = strrchr(parent, '/'); if (slash) { *slash = 0; mkdir_p(parent, 0755); }
    if (dir) { if (mkdir(target, 0755)) fail("mkdir %s", target); }
    else { int fd = open(target, O_CREAT | O_WRONLY | O_CLOEXEC, 0644); if (fd < 0) fail("create %s", target); close(fd); }
}
static void safe_target(const char *root,const char *rel);
static void do_binds(const struct opts *o, const char *root) {
    for (int i = 0; i < o->nbinds; i++) {
        char spec[PATH_MAX * 2], target[PATH_MAX]; snprintf(spec, sizeof spec, "%s", o->binds[i]);
        char *dst = strchr(spec, ':'); if (!dst) fail("bad --bind %s", o->binds[i]);
        *dst++ = 0; bool ro = false;
        char *flag = strchr(dst, ':'); if (flag) { *flag++ = 0; ro = !strcmp(flag, "ro"); }
        if (dst[0] != '/' || strstr(dst, "/../")) fail("bind target must be absolute: %s", dst);
        struct stat st; if (stat(spec, &st)) fail("bind source %s", spec);
        char parent[PATH_MAX]; snprintf(parent,sizeof parent,"%s",dst);
        char *last=strrchr(parent,'/'); if(last) *last=0;
        if(parent[0]) safe_target(root,parent);
        snprintf(target, sizeof target, "%s%s", root, dst);
        prepare_target(target, S_ISDIR(st.st_mode));
        mnt(spec, target, NULL, MS_BIND | MS_REC, NULL);
        if (ro) mnt(NULL, target, NULL, MS_BIND | MS_REMOUNT | MS_RDONLY, NULL);
    }
}
static void setup_proc_sys(const char *root, bool newnet, const char *kind, const char *cg2, const char *cg1) {
    char p[PATH_MAX], q[PATH_MAX];
    snprintf(p, sizeof p, "%s/proc", root); mkdir(p, 0555);
    mnt("proc", p, "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    static const char *ro[] = {"sys", "sysrq-trigger", "irq", "bus", "fs"};
    for (unsigned i = 0; i < 5; i++) { snprintf(q, sizeof q, "%s/%s", p, ro[i]); bind_ro(q); }
    if (newnet) { snprintf(q, sizeof q, "%s/sys/net", p); bind_rw_self(q); }
    static const char *uts[] = {"sys/kernel/hostname", "sys/kernel/domainname"};
    for (unsigned i = 0; i < 2; i++) { snprintf(q, sizeof q, "%s/%s", p, uts[i]); bind_rw_self(q); }
    static const char *mask[] = {"kcore", "timer_list", "sched_debug", "kallsyms"};
    for (unsigned i = 0; i < 4; i++) {
        snprintf(q, sizeof q, "%s/%s", p, mask[i]);
        if (exists(q)) mnt("/dev/null", q, NULL, MS_BIND, NULL);
    }
    snprintf(p, sizeof p, "%s/sys", root); mkdir(p, 0555);
    if (mount("sysfs", p, "sysfs", MS_RDONLY | MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL)) {
        mnt("/sys", p, NULL, MS_BIND, NULL);
        mnt(NULL, p, NULL, MS_BIND | MS_REMOUNT | MS_RDONLY | MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    }
    snprintf(p, sizeof p, "%s/sys/fs/cgroup", root);
    if (exists(p)) {
        mnt("tmpfs", p, "tmpfs", MS_NOSUID | MS_NODEV | MS_NOEXEC, "mode=755,size=64k");
        if (!strcmp(kind, "systemd") && cg2) {
            /* systemd needs a writable unified hierarchy: inside a cgroup namespace
             * a fresh cgroup2 mount shows only this container's subtree. */
            if (mount("cgroup2", p, "cgroup2", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL))
                mnt(cg2, p, NULL, MS_BIND, NULL);
        } else if (!strcmp(kind,"systemd") && cg1) {
            char dest[PATH_MAX]; snprintf(dest,sizeof dest,"%s/systemd",p);
            mkdir(dest,0755); mnt(cg1,dest,NULL,MS_BIND,NULL);
        } else mnt(NULL, p, NULL, MS_REMOUNT | MS_RDONLY | MS_NOSUID | MS_NODEV | MS_NOEXEC, "mode=755,size=64k");
    }
}
static void lo_up(void) {
    int s = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0); if (s < 0) return;
    struct ifreq r; memset(&r, 0, sizeof r); snprintf(r.ifr_name, IFNAMSIZ, "lo");
    if (!ioctl(s, SIOCGIFFLAGS, &r)) { r.ifr_flags |= IFF_UP; ioctl(s, SIOCSIFFLAGS, &r); }
    close(s);
}
static void build_env(const struct opts *o, char **env, int max) {
    int n = 0;
    env[n++] = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    env[n++] = "container=andr36oid"; env[n++] = "TERM=linux"; env[n++] = "HOME=/root";
    for (int i = 0; o && i < o->nenv && n < max - 1; i++) env[n++] = (char *)o->envs[i];
    env[n] = NULL;
}
/* Pid 1 for a plain command: reap orphans, pass TERM on, exit with the command. */
static int stop_requested;
static void on_term(int s) { (void)s; stop_requested = 1; }
static void mini_init(char **argv, char **env, int report) {
    struct sigaction sa; memset(&sa, 0, sizeof sa); sa.sa_handler = on_term;
    sigaction(SIGTERM,&sa,NULL); sigaction(SIGINT,&sa,NULL); sigaction(SIGPWR,&sa,NULL);
    int ok[2]; if (pipe2(ok, O_CLOEXEC)) fail("pipe");
    pid_t child = fork(); if (child < 0) fail("fork command");
    if (!child) { close(ok[0]); setsid(); execve(argv[0], argv, env); int error=errno; ssize_t w = write(ok[1], &error, sizeof error); (void)w; _exit(127); }
    close(ok[1]); int error=0; ssize_t r;
    do {r=read(ok[0],&error,sizeof error);}while(r<0&&errno==EINTR);
    close(ok[0]);
    if(r==(ssize_t)sizeof error)exec_failed(argv[0],error);
    if(r!=0){errno=EIO;fail("startup exec confirmation failed");}
    close(report);

    int status = 0, sent = 0;
    for (;;) {
        if (stop_requested && !sent) { kill(-child, SIGTERM); kill(child, SIGTERM); sent = 1; }
        pid_t p = waitpid(-1, &status, 0);
        if (p == child) _exit(WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status));
        if (p < 0 && errno == ECHILD) _exit(0);
    }
}
static void safe_target(const char *root,const char *rel) {
    char p[PATH_MAX]; snprintf(p,sizeof p,"%s",root);
    char copy[PATH_MAX]; snprintf(copy,sizeof copy,"%s",rel);
    char *save=NULL;
    for(char *part=strtok_r(copy,"/",&save);part;part=strtok_r(NULL,"/",&save)) {
        if(!strcmp(part,"..") || !strcmp(part,".")) fail("unsafe mount path");
        size_t len=strlen(p); if(len+strlen(part)+2>=sizeof p) fail("mount path too long");
        p[len++]='/'; strcpy(p+len,part);
        struct stat st; if(!lstat(p,&st)) { if(!S_ISDIR(st.st_mode)) fail("mount ancestor is not a directory: %s",p); }
        else if(mkdir(p,0755)) fail("mkdir mount ancestor");
    }
}
#include "guest-policy.inc"
static void container_main(struct opts *o, int sock) {
    report_fd = sock;
    char go[8]; if (read(sock, go, 1) != 1 || go[0] != 'G') _exit(125);
    if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL)) fail("make mounts private");
    report("T 2 begin %lld\n",history_time());
    char base[PATH_MAX], lower[PATH_MAX], rw[PATH_MAX], root[PATH_MAX], upper[PATH_MAX], work[PATH_MAX];
    snprintf(base, sizeof base, "%s/mnt", o->rundir);
    if (mkdir(base, 0755) && errno != EEXIST) fail("mkdir %s", base);
    mnt("tmpfs", base, "tmpfs", MS_NOSUID | MS_NODEV, "mode=755,size=64k");
    snprintf(lower, sizeof lower, "%s/lower", base); snprintf(rw, sizeof rw, "%s/rw", base);
    snprintf(root, sizeof root, "%s/root", base);
    mkdir(lower, 0755); mkdir(rw, 0755); mkdir(root, 0755);
    if (!strcmp(o->lower_type, "dir")) {
        mnt(o->lower, lower, NULL, MS_BIND | MS_REC, NULL);
        mnt(NULL, lower, NULL, MS_BIND | MS_REMOUNT | MS_RDONLY, NULL);
    } else mount_image(o->lower, o->lower_type, o->lower_off, true, lower);
    report("T 2 end %lld\nT 3 begin %lld\n",history_time(),history_time());
    if (o->state_image) mount_image(o->state_image, "ext4", 0, false, rw);
    else if (o->upper) mnt(o->upper, rw, NULL, MS_BIND, NULL);
    else mnt("tmpfs", rw, "tmpfs", 0, "mode=755");            /* volatile: nothing kept */
    snprintf(upper, sizeof upper, "%s/upper", rw); snprintf(work, sizeof work, "%s/work", rw);
    if ((mkdir(upper, 0755) && errno != EEXIST) || (mkdir(work, 0700) && errno != EEXIST)) fail("state directories");
    char data[PATH_MAX * 3 + 64];
    snprintf(data, sizeof data, "lowerdir=%s,upperdir=%s,workdir=%s,index=off,metacopy=off", lower, upper, work);
    if (mount("overlay", root, "overlay", 0, data)) {
        snprintf(data, sizeof data, "lowerdir=%s,upperdir=%s,workdir=%s", lower, upper, work);
        mnt("overlay", root, "overlay", 0, data);
    }
    const char *kind = o->init_kind;
    if (!strcmp(kind, "auto")) kind = detect_mounted(root);
    report("K %s\n", kind);
    bool newnet = !strcmp(o->net, "new") || !strcmp(o->net, "none");
    const char *safe[]={"proc","sys","dev","run","tmp","etc"};
    for(unsigned n=0;n<sizeof safe/sizeof *safe;n++) safe_target(root,safe[n]);
    guest_policy(root,kind,o->net);
    setup_proc_sys(root, newnet, kind, o->cgroup2_root, o->cg1_systemd);
    setup_dev(root, o->tun);
    if (strcmp(kind, "systemd")) {                    /* systemd mounts its own /tmp and /run */
        char t[PATH_MAX], sz[48]; snprintf(t, sizeof t, "%s/tmp", root);
        snprintf(sz, sizeof sz, "mode=1777,size=%dm", o->tmp_mb > 0 ? o->tmp_mb : 64);
        if (exists(t)) mnt("tmpfs", t, "tmpfs", MS_NOSUID | MS_NODEV, sz);
    }
    char runpath[PATH_MAX]; snprintf(runpath,sizeof runpath,"%s/run",root);
    mkdir(runpath,0755); mnt("tmpfs",runpath,"tmpfs",MS_NOSUID|MS_NODEV,"mode=755,size=32m");
    if(!strcmp(kind,"procd")) {
        const char *dirs[]={"tmp/run","tmp/log","tmp/lock","tmp/state","tmp/.uci","tmp/resolv.conf.d"};
        for(unsigned n=0;n<sizeof dirs/sizeof *dirs;n++) safe_target(root,dirs[n]);
    }
    do_binds(o, root);
    if (chdir(root)) fail("chdir root");
    if (syscall(SYS_pivot_root, ".", ".")) fail("pivot_root");
    if (umount2(".", MNT_DETACH)) fail("detach host mounts");
    if (chdir("/")) fail("chdir /");
    const char *h = o->hostname ? o->hostname : o->id;
    if (sethostname(h, strlen(h))) fail("hostname");
    if (newnet) lo_up();
    report("T 3 end %lld\nT 5 begin %lld\n",history_time(),history_time());
    char *argv_init[MAXLIST + 2]; char **argv = o->argv;
    if (!argv[0]) {
        const char *ip = init_path(kind, "");
        if (!ip) {report("C missing_init\n");errno=0;fail("no usable init found; give a command");}
        argv_init[0] = (char *)ip; argv_init[1] = NULL; argv = argv_init;
    }
    char *env[MAXLIST + 8]; build_env(o, env, MAXLIST + 8);
    {
        int fd = open("/dev/console", O_RDWR | O_CLOEXEC);
        if (fd >= 0) { setsid(); ioctl(fd, TIOCSCTTY, 0); dup2(fd, 0); dup2(fd, 1); dup2(fd, 2); close(fd); }
    }
    if (install_seccomp()) fail("seccomp filter");
    if (drop_caps(o, kind, !strcmp(o->net, "host"))) fail("drop capabilities");
    if (o->nnp || !strcmp(kind, "command")) prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0);
    if (!strcmp(kind, "command")) mini_init(argv, env, sock);
    execve(argv[0], argv, env);
    exec_failed(argv[0],errno);
}

/* ---- the supervisor ------------------------------------------------------- */
struct sup {
    struct opts *o; pid_t init; unsigned long long init_start; char kind[16];
    char loops[4][64]; int nloops; char state_path[PATH_MAX]; char error[256]; char cause[64]; int history_step;
    int logfd, ptm; char log_path[PATH_MAX]; long started;
};
static void write_state(struct sup *s, const char *status, const char *exitinfo) {
    char boot[64], tmp[PATH_MAX], text[2048]; read_boot_id(boot, sizeof boot);
    char loops[300] = ""; for (int i = 0; i < s->nloops; i++) { strcat(loops, i ? " " : ""); strcat(loops, s->loops[i]); }
    snprintf(text, sizeof text,
        "format=1\nid=%s\nstatus=%s\npid=%d\nprocess_start=%llu\nboot=%s\nsupervisor=%d\nsupervisor_start=%llu\n"
        "init=%s\nnet=%s\nstarted=%ld\nloops=%s\nexit=%s\nerror=%s\n",
        s->o->id, status, (int)s->init, s->init_start, boot, (int)getpid(), proc_start(getpid()),
        s->kind, s->o->net, s->started, loops, exitinfo ? exitinfo : "", s->error);
    snprintf(tmp, sizeof tmp, "%s.tmp", s->state_path);
    int fd = open(tmp, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0644);
    if (fd < 0) return;
    ssize_t w = write(fd, text, strlen(text)); (void)w; fsync(fd); close(fd);
    rename(tmp, s->state_path);
}
static void log_write(struct sup *s, const char *buf, size_t n) {
    if (s->logfd < 0) return;
    struct stat st;
    if (!fstat(s->logfd, &st) && st.st_size + (off_t)n > LOG_LIMIT) {
        char old[PATH_MAX + 4]; snprintf(old, sizeof old, "%s.1", s->log_path);
        rename(s->log_path, old); close(s->logfd);
        s->logfd = open(s->log_path, O_CREAT | O_APPEND | O_WRONLY | O_CLOEXEC, 0600);
        if (s->logfd < 0) return;
    }
    ssize_t w = write(s->logfd, buf, n); (void)w;
}
static void sup_log(struct sup *s, const char *fmt, ...) {
    char line[512]; int k = snprintf(line, sizeof line, "[nsrun %lds] ", uptime_s());
    va_list ap; va_start(ap, fmt); vsnprintf(line + k, sizeof line - k, fmt, ap); va_end(ap);
    strncat(line, "\n", sizeof line - strlen(line) - 1); log_write(s, line, strlen(line));
}
static int sigpipe_fd[2] = {-1, -1};
static void on_sig(int sig) { char c = (char)sig; ssize_t w = write(sigpipe_fd[1], &c, 1); (void)w; }
static int run_cmd(const char *cmd, pid_t pid) {
    char pidtext[24]; snprintf(pidtext, sizeof pidtext, "%d", (int)pid);
    pid_t c = fork(); if (c < 0) return -1;
    if (!c) { execl("/system/bin/sh", "sh", "-c", cmd, "sh", pidtext, (char *)NULL);
              execl("/bin/sh", "sh", "-c", cmd, "sh", pidtext, (char *)NULL); _exit(127); }
    int st; while (waitpid(c, &st, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(st) ? WEXITSTATUS(st) : 128;
}
static int enter_ns(pid_t pid, bool all);
static void stop_exec(struct sup *s) {
    pid_t c = fork(); if (c) return;
    if (enter_ns(s->init, true)) _exit(125);
    pid_t g = fork(); if (g) { int st; waitpid(g, &st, 0); _exit(0); }
    char *env[MAXLIST + 8]; build_env(NULL, env, MAXLIST + 8);
    execle("/bin/sh", "sh", "-c", s->o->stop_exec, (char *)NULL, env); _exit(127);
}
static bool loops_released(struct sup *s) {
    for (int i = 0; i < s->nloops; i++) {
        const char *name = strrchr(s->loops[i], '/'); if (!name) continue;
        char p[128]; snprintf(p, sizeof p, "/sys/block/%s/loop/backing_file", name + 1);
        if (exists(p)) return false;
    }
    return true;
}
static int cmd_run(int argc, char **argv) {
    struct opts o; parse_run(argc, argv, &o);history_clock_init();
    int notify[2] = {-1, -1};
    if (o.daemon) {
        if (pipe2(notify, O_CLOEXEC)) die("pipe");
        pid_t d = fork(); if (d < 0) die("fork");
        if (d) {                                   /* the caller waits for the outcome */
            close(notify[1]); char buf[512]; ssize_t n = read(notify[0], buf, sizeof buf - 1);
            if (n <= 0) { fprintf(stderr, "%s: supervisor ended before reporting\n", prog); return 1; }
            buf[n] = 0; if (!strncmp(buf, "ok", 2)) return 0;
            if (!strncmp(buf, "busy", 4)) { fprintf(stderr, "%s: already running\n", prog); return 3; }
            fprintf(stderr, "%s: %s", prog, buf); return 1;
        }
        close(notify[0]); setsid();
        int null = open("/dev/null", O_RDWR | O_CLOEXEC);
        if (null >= 0) { dup2(null, 0); dup2(null, 1); dup2(null, 2); close(null); }
    }
#define NOTIFY(msg) do { if (notify[1] >= 0) { ssize_t w_ = write(notify[1], msg, strlen(msg)); (void)w_; close(notify[1]); notify[1] = -1; } } while (0)
    struct sup s; memset(&s, 0, sizeof s); s.o = &o; s.logfd = -1; s.ptm = -1;
    snprintf(s.kind, sizeof s.kind, "%s", o.init_kind);
    if (mkdir_p(o.rundir, 0700)) { NOTIFY("cannot create run directory\n"); die("rundir"); }
    snprintf(s.state_path, sizeof s.state_path, "%s/state", o.rundir);
    int lockfd = -1;
    if (o.lock) {
        lockfd = open(o.lock, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
        if (lockfd < 0 || flock(lockfd, LOCK_EX | LOCK_NB)) { NOTIFY("busy\n"); return 3; }
    }
    for (int i = 0; i < o.nescape; i++) if (mkdir_p(o.escape[i], 0755) || join_cgroup(o.escape[i]))
        { NOTIFY("cannot leave init service cgroup\n"); die("escape service cgroup"); }
    snprintf(s.log_path, sizeof s.log_path, "%s", o.console ? o.console : "/dev/null");
    if (o.console) s.logfd = open(o.console, O_CREAT | O_APPEND | O_WRONLY | O_CLOEXEC, 0600);
    if(socketpair(AF_UNIX,SOCK_DGRAM|SOCK_CLOEXEC,0,console_channel)) die("private console channel");
    if (pipe2(sigpipe_fd, O_CLOEXEC | O_NONBLOCK)) die("pipe");
    struct sigaction sa; memset(&sa, 0, sizeof sa); sa.sa_handler = on_sig;
    sigaction(SIGTERM, &sa, NULL); sigaction(SIGINT, &sa, NULL); sigaction(SIGHUP, &sa, NULL); sigaction(SIGCHLD, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);
    prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0);
    int sp[2]; if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sp)) die("socketpair");
    s.started = uptime_s();
    write_state(&s, "starting", NULL);
    sup_log(&s, "starting %s (net=%s)", o.id, o.net);
    if(history_id()){char marker[96];int n=snprintf(marker,sizeof marker,"start attempt %s\n",history_id());log_write(&s,marker,(size_t)n);}
    pid_t c1 = fork(); if (c1 < 0) die("fork");
    if (!c1) {
        close(sp[0]); close(console_channel[0]); report_fd = sp[1];
        for (int i = 0; i < o.ncg; i++) if (join_cgroup(o.cgroups[i])) fail("join cgroup %s", o.cgroups[i]);
        char adj[16]; snprintf(adj, sizeof adj, "%d", o.oom_adj); write_file("/proc/self/oom_score_adj", adj);
        if(o.cg1_systemd && exists("/sys/fs/cgroup/cgroup.controllers")) {
            bool anchored=false; char path[PATH_MAX];
            for(int n=0;n<o.ncg;n++) {
                snprintf(path,sizeof path,"%s/cgroup.controllers",o.cgroups[n]);
                if(exists(path)) anchored=true;
            }
            if(!anchored) fail("hybrid systemd requires a private unified cgroup anchor");
        }
        int flags = CLONE_NEWPID | CLONE_NEWNS | CLONE_NEWUTS | CLONE_NEWIPC;
        if (strcmp(o.net, "host")) flags |= CLONE_NEWNET;
        if (unshare(flags)) fail("unshare namespaces");
        if (unshare(CLONE_NEWCGROUP)) { if(o.cgroup2_root || o.cg1_systemd) fail("cgroup namespace required for init delegation"); report("W no cgroup namespace\n"); }
        pid_t c2 = fork(); if (c2 < 0) fail("fork init");
        if (c2) { report("P %d\n", (int)c2); _exit(0); }
        container_main(&o, sp[1]);
        _exit(125);
    }
    close(sp[1]); close(console_channel[1]); console_channel[1]=-1;
    int st; waitpid(c1, &st, 0);
    /* Read the init pid, then run the network hook while init waits for "go". */
    char buf[1024]; size_t have = 0; bool started = false;
    for (;;) {
        char *nl = memchr(buf, '\n', have);
        if (!nl) { struct pollfd ready={sp[0],POLLIN,0};
                   if(poll(&ready,1,30000)<=0) { snprintf(s.error,sizeof s.error,"startup handshake timed out"); break; }
                   ssize_t n = read(sp[0], buf + have, sizeof buf - 1 - have);
                   if (n <= 0) break; have += (size_t)n; continue; }
        *nl = 0;
        if (buf[0] == 'P') { s.init = atoi(buf + 2); s.init_start = proc_start(s.init); }
        else if (buf[0] == 'E') { snprintf(s.error, sizeof s.error, "%s", buf + 2); }
        else if (buf[0] == 'C') snprintf(s.cause,sizeof s.cause,"%s",buf+2);
        else if (buf[0] == 'T') {int step=0;char edge[16];long long at=0;if(sscanf(buf+2,"%d %15s %lld",&step,edge,&at)==3&&step>=1&&step<=7){s.history_step=step;history_step(step,edge,at);}}
        else if (buf[0] == 'K') snprintf(s.kind, sizeof s.kind, "%s", buf + 2);
        else if (buf[0] == 'L' && s.nloops < 4 && strcmp(buf + 2, "-")) snprintf(s.loops[s.nloops++], 64, "%s", buf + 2);
        else if (buf[0] == 'W') sup_log(&s, "%s", buf + 2);
        size_t used = (size_t)(nl - buf) + 1; memmove(buf, nl + 1, have - used); have -= used;
        if (buf[0] == 0 && s.init && !started) {}
        if (s.init && !started) {
            started = true;
            write_state(&s, "starting", NULL);
            if (o.net_setup && run_cmd(o.net_setup, s.init)) {
                snprintf(s.error, sizeof s.error, "network setup failed");
                kill(s.init, SIGKILL); break;
            }
            if (write(sp[0], "G", 1) != 1) break;
        }
    }
    {
        char byte; struct iovec io={&byte,1}; char control[CMSG_SPACE(sizeof(int))]; struct msghdr msg={0};
        msg.msg_iov=&io; msg.msg_iovlen=1; msg.msg_control=control; msg.msg_controllen=sizeof control;
        if(recvmsg(console_channel[0],&msg,MSG_DONTWAIT|MSG_CMSG_CLOEXEC)==1) {
            struct cmsghdr *cm=CMSG_FIRSTHDR(&msg);
            if(cm && cm->cmsg_level==SOL_SOCKET && cm->cmsg_type==SCM_RIGHTS && cm->cmsg_len==CMSG_LEN(sizeof(int))) memcpy(&s.ptm,CMSG_DATA(cm),sizeof(int));
        }
        close(console_channel[0]); console_channel[0]=-1;
    }
    if (!s.init || s.error[0] || waitpid(s.init, &st, WNOHANG) == s.init) {
        if (!s.error[0]) snprintf(s.error, sizeof s.error, "container ended during start");
        if (s.init) { kill(s.init, SIGKILL); waitpid(s.init, &st, 0); }
        sup_log(&s, "start failed: %s", s.error);
        if(s.ptm>=0) { close(s.ptm); s.ptm=-1; }
        for (int i = 0; i < 100 && !loops_released(&s); i++) usleep(100000);
        write_state(&s, "failed", NULL);
        const char *cause=s.cause[0]?s.cause:s.history_step==2?"storage_open_failed":s.history_step==3?"private_files_failed":"system_start_failed";
        history_event("fail",cause,NULL,NULL,NULL);
        char raw[96];snprintf(raw,sizeof raw,"background:%s",o.id);history_event("end","failed","android_running","startup_failed",raw);
        char msg[300]; snprintf(msg, sizeof msg, "%s\n", s.error); NOTIFY(msg);
        return 1;
    }
    close(sp[0]);
    write_state(&s, "running", NULL);
    sup_log(&s, "running: init=%s pid=%d", s.kind, (int)s.init);
    NOTIFY("ok\n");
    history_step(5,"end",history_time());history_event("running",NULL,NULL,NULL,NULL);
    if(!strcmp(o.net,"none"))history_event("note","network_disabled",NULL,NULL,NULL);
    int stopsig = o.stop_sig > 0 ? o.stop_sig : stop_signal_for(s.kind);
    if(!o.stop_exec && !strcmp(s.kind,"sysv")) o.stop_exec="/sbin/shutdown -h now";
    if(!o.stop_exec && !strcmp(s.kind,"openrc")) o.stop_exec="if [ -x /sbin/openrc-shutdown ] && [ -L /sbin/init ] && readlink /sbin/init | grep -q openrc-init; then /sbin/openrc-shutdown -p now; else kill -USR2 1; fi";
    long long deadline = 0; bool killed = false; char exitinfo[32] = "";
    for (;;) {
        struct pollfd p[2] = {{sigpipe_fd[0], POLLIN, 0}, {s.ptm, POLLIN, 0}};
        int timeout = deadline ? (int)(deadline - now_ms()) : -1;
        if (deadline && timeout < 0) timeout = 0;
        int r = poll(p, s.ptm >= 0 ? 2 : 1, timeout);
        if (r < 0 && errno != EINTR) break;
        if (s.ptm >= 0 && (p[1].revents & POLLIN)) {
            char out[4096]; ssize_t n = read(s.ptm, out, sizeof out); if (n > 0) log_write(&s, out, (size_t)n);
        }
        /* Keep the master alive across init reopening its console. A HUP
         * without readable bytes must not spin while shutdown is pending. */
        if(s.ptm>=0 && (p[1].revents & POLLHUP)) { struct timespec pause={0,100000000}; nanosleep(&pause,NULL); }
        if(killed && deadline && now_ms()>=deadline) deadline=0;
        if (p[0].revents & POLLIN) {
            char sig; while (read(sigpipe_fd[0], &sig, 1) == 1) {
                if ((sig == SIGTERM || sig == SIGINT || sig == SIGHUP) && !deadline) {
                    sup_log(&s, "stop requested; signal %d to init, %ds limit", stopsig, o.stop_timeout);
                    write_state(&s, "stopping", NULL);
                    if (o.stop_exec) stop_exec(&s); else kill(s.init, stopsig);
                    deadline = now_ms() + o.stop_timeout * 1000LL;
                }
            }
        }
        if (deadline && !killed && now_ms() >= deadline) {
            sup_log(&s, "stop time limit reached; killing the container");
            kill(s.init, SIGKILL); killed = true; deadline = now_ms() + 10000;
        }
        pid_t w; int ws;
        while ((w = waitpid(-1, &ws, WNOHANG)) > 0) {
            if (w != s.init) continue;
            if (WIFEXITED(ws)) snprintf(exitinfo, sizeof exitinfo, "code %d", WEXITSTATUS(ws));
            else snprintf(exitinfo, sizeof exitinfo, "signal %d", WTERMSIG(ws));
            goto done;
        }
    }
done:
    if (s.ptm >= 0) { char out[4096]; ssize_t n; fcntl(s.ptm, F_SETFL, O_NONBLOCK);
        while ((n = read(s.ptm, out, sizeof out)) > 0) log_write(&s, out, (size_t)n);
        close(s.ptm); s.ptm=-1; }
    for (int i = 0; i < 100 && !loops_released(&s); i++) usleep(100000);
    if (!loops_released(&s)) snprintf(s.error, sizeof s.error, "a loop device is still attached");
    sup_log(&s, "stopped (%s)%s%s", exitinfo, killed ? ", killed after time limit" : "", s.error[0] ? "; " : "");
    if (s.error[0]) sup_log(&s, "%s", s.error);
    write_state(&s, "stopped", exitinfo);
    if(!deadline && strcmp(exitinfo,"code 0"))history_event("fail","background_exit",NULL,NULL,NULL);
    char raw[96];snprintf(raw,sizeof raw,"background:%s",o.id);
    history_event("end",(!deadline&&strcmp(exitinfo,"code 0"))?"failed":"completed","android_running",deadline?"background_stop":"system_exit",raw);
    if (lockfd >= 0) close(lockfd);
    return 0;
}

/* ---- enter a running container ------------------------------------------- */
static int enter_ns(pid_t pid, bool all) {
    unsigned long long generation=proc_start(pid); if(!generation) { errno=ESRCH; return -1; }
    static const char *order[] = {"cgroup", "ipc", "uts", "net", "pid", "mnt"};
    int fds[6]; char p[64]; int rootfd=-1;
    if (all) { snprintf(p,sizeof p,"/proc/%d/root",(int)pid);
        rootfd=open(p,O_RDONLY|O_DIRECTORY|O_CLOEXEC); if(rootfd<0) return -1; }
    for (int i = 0; i < 6; i++) {
        fds[i] = -1;
        if (!all && strcmp(order[i], "net")) continue;
        snprintf(p, sizeof p, "/proc/%d/ns/%s", (int)pid, order[i]);
        fds[i] = open(p, O_RDONLY | O_CLOEXEC);
        if (fds[i] < 0 && strcmp(order[i], "cgroup")) return -1;
    }
    if(proc_start(pid)!=generation) { errno=ESRCH; return -1; }
    for (int i = 0; i < 6; i++) {
        if (fds[i] < 0) continue;
        if (setns(fds[i], 0) && strcmp(order[i], "cgroup")) return -1;
        close(fds[i]);
    }
    if (all && (fchdir(rootfd) || chroot(".") || chdir("/"))) return -1;
    if(rootfd>=0) close(rootfd);
    return 0;
}
static int cmd_enter(int argc, char **argv) {
    pid_t pid = 0; unsigned long long start = 0; bool all = true, hostnet = false; int i = 2;
    struct opts o; memset(&o, 0, sizeof o);
    for (; i < argc; i++) {
        if (!strcmp(argv[i], "--")) { i++; break; }
        else if (!strcmp(argv[i], "--pid") && i + 1 < argc) pid = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--start") && i + 1 < argc) start = strtoull(argv[++i], NULL, 10);
        else if (!strcmp(argv[i], "--ns") && i + 1 < argc) all = strcmp(argv[++i], "net") != 0;
        else if (!strcmp(argv[i], "--cgroup") && i + 1 < argc) add(o.cgroups, &o.ncg, argv[++i]);
        else if (!strcmp(argv[i], "--env") && i + 1 < argc) add(o.envs, &o.nenv, argv[++i]);
        else if (!strcmp(argv[i], "--host-net")) hostnet = true;
        else usage();
    }
    if (pid <= 0 || i >= argc) usage();
    if (start && proc_start(pid) != start) { fprintf(stderr, "%s: container is not running\n", prog); return 3; }
    for (int k = 0; k < o.ncg; k++) if (join_cgroup(o.cgroups[k])) die("join cgroup %s", o.cgroups[k]);
    if (enter_ns(pid, all)) die("enter namespaces of %d", (int)pid);
    pid_t c = fork(); if (c < 0) die("fork");
    if (c) {
        signal(SIGINT, SIG_IGN); signal(SIGQUIT, SIG_IGN);
        int st; while (waitpid(c, &st, 0) < 0 && errno == EINTR) {}
        return WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
    }
    if (!all) { execvp(argv[i], argv + i); die("exec %s", argv[i]); }
    if (install_seccomp() || drop_caps(&o, "init", hostnet) || prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0))
        die("restrict shell");
    char *env[MAXLIST + 8]; build_env(&o, env, MAXLIST + 8);
    const char *term = getenv("TERM"); static char termv[64];
    if (term) { snprintf(termv, sizeof termv, "TERM=%s", term); env[2] = termv; }
    execve(argv[i], argv + i, env);
    die("exec %s", argv[i]);
    return 125;
}

/* ---- small subcommands ---------------------------------------------------- */
static int cmd_netwatch(int argc, char **argv) {
    const char *lock = NULL; int i = 2;
    for (; i < argc; i++) {
        if (!strcmp(argv[i], "--")) { i++; break; }
        if (!strcmp(argv[i], "--lock") && i + 1 < argc) lock = argv[++i]; else usage();
    }
    if (!lock || i >= argc) usage();
    int lfd = open(lock, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (lfd < 0 || flock(lfd, LOCK_EX | LOCK_NB)) return 3;          /* one watcher is enough */
    int nl = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
    if (nl < 0) die("netlink");
    struct sockaddr_nl sa; memset(&sa, 0, sizeof sa); sa.nl_family = AF_NETLINK;
    sa.nl_groups = RTMGRP_LINK | RTMGRP_IPV4_IFADDR | RTMGRP_IPV4_RULE;
    if (bind(nl, (struct sockaddr *)&sa, sizeof sa)) die("netlink bind");
    signal(SIGCHLD, SIG_DFL);
    long long due = 0;
    for (;;) {
        struct pollfd p = {nl, POLLIN, 0};
        int timeout = due ? (int)(due - now_ms()) : -1; if (due && timeout < 0) timeout = 0;
        int r = poll(&p, 1, timeout);
        if (r > 0) { char buf[16384]; while (recv(nl, buf, sizeof buf, MSG_DONTWAIT) > 0) {} if (!due) due = now_ms() + 2000; continue; }
        if (r == 0 && due) {
            due = 0;
            pid_t c = fork(); if (c < 0) continue;
            if (!c) { execvp(argv[i], argv + i); _exit(127); }
            int st; waitpid(c, &st, 0);
            if (WIFEXITED(st) && WEXITSTATUS(st) == 3) return 0;     /* nothing left to watch */
        }
    }
}
static int cmd_as_uid(int argc, char **argv) {
    if (argc < 6 || strcmp(argv[4], "--")) usage();
    gid_t g = (gid_t)atoi(argv[3]); uid_t u = (uid_t)atoi(argv[2]);
    if (setgroups(0, NULL) || setresgid(g, g, g) || setresuid(u, u, u)) die("change user");
    execvp(argv[5], argv + 5); die("exec %s", argv[5]); return 125;
}
static int cmd_features(void) {
    static const char *ns[] = {"pid", "net", "uts", "ipc", "user", "cgroup", "mnt"};
    char p[64];
    for (unsigned i = 0; i < 7; i++) { snprintf(p, sizeof p, "/proc/self/ns/%s", ns[i]); printf("ns_%s=%d\n", ns[i], exists(p)); }
    char buf[8192] = ""; int fd = open("/proc/filesystems", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) { ssize_t n = read(fd, buf, sizeof buf - 1); if (n > 0) buf[n] = 0; close(fd); }
    static const char *fs[] = {"overlay", "squashfs", "erofs", "ext4", "btrfs", "devpts", "cgroup2", "tmpfs"};
    for (unsigned i = 0; i < sizeof fs/sizeof *fs; i++) { char needle[32]; snprintf(needle, sizeof needle, "\t%s\n", fs[i]); printf("fs_%s=%d\n", fs[i], strstr(buf, needle) != NULL); }
    fd = open("/proc/cgroups", O_RDONLY | O_CLOEXEC); buf[0] = 0;
    if (fd >= 0) { ssize_t n = read(fd, buf, sizeof buf - 1); if (n > 0) buf[n] = 0; close(fd); }
    static const char *cg[] = {"memory", "cpu", "pids", "freezer", "devices", "cpuset"};
    for (unsigned i = 0; i < 6; i++) { char needle[32]; snprintf(needle, sizeof needle, "\n%s\t", cg[i]); printf("cg_%s=%d\n", cg[i], strstr(buf, needle) != NULL); }
    printf("loop_control=%d\n", exists("/dev/loop-control"));
    return 0;
}
static int identity(int argc,char **argv) {
    if(argc!=3) return 2;
    pid_t p=(pid_t)strtol(argv[2],NULL,10); if(p<=0) return 2;
    unsigned long long start=proc_start(p); if(!start) return 3;
    printf("%llu\n",start); return 0;
}
static int seccomp_test(void) {
    if(prctl(PR_SET_NO_NEW_PRIVS,1,0,0,0)||install_seccomp()) return 1;
    errno=0; long r=syscall(__NR_acct,NULL);
    return r==-1 && errno==EPERM ? 0:1;
}
static int locked(int argc,char **argv) {
    if(argc<6 || strcmp(argv[3],"--")) return 2;
    int fd=open(argv[2],O_CREAT|O_RDWR|O_CLOEXEC,0600); if(fd<0) die("management lock");
    if(flock(fd,LOCK_EX | (!strcmp(argv[1],"lease")?LOCK_NB:0))) { if(errno==EWOULDBLOCK) return 3; die("management lock"); }
    pid_t p=fork(); if(p<0) die("fork lock command");
    if(!p) { execvp(argv[4],argv+4); _exit(127); }
    int st=0; while(waitpid(p,&st,0)<0 && errno==EINTR) {}
    close(fd); return WIFEXITED(st)?WEXITSTATUS(st):128+WTERMSIG(st);
}
#include "tar-extract.inc"
#include "import-guard.inc"
static int unhex(int argc,char **argv) {
    if(argc!=3 || strlen(argv[2])>PATH_MAX*2 || strlen(argv[2])%2) return 2;
    for(const char *p=argv[2];*p;p+=2) {
        char pair[3]={p[0],p[1],0},*end; unsigned long n=strtoul(pair,&end,16);
        if(*end || !n || n==10 || n==13) return 2; putchar((int)n);
    } putchar('\n'); return 0;
}
static int size_kb(int argc,char **argv) {
    if(argc!=3) return 2; struct stat st; if(stat(argv[2],&st)) die("source size");
    unsigned long long bytes=(unsigned long long)st.st_size;
    if(S_ISBLK(st.st_mode)) {
        int fd=open(argv[2],O_RDONLY|O_CLOEXEC); if(fd<0 || ioctl(fd,BLKGETSIZE64,&bytes)) die("block source size"); close(fd);
    } else if(!S_ISREG(st.st_mode)) return 2;
    printf("%llu\n",bytes/1024+(bytes%1024!=0)); return 0;
}
static unsigned long long tree_total;
static int sum_tree(const char *path,const struct stat *st,int type,struct FTW *walk) {
    (void)path; (void)walk;
    if(type==FTW_NS || type==FTW_DNR) return 1;
    if(S_ISREG(st->st_mode) || S_ISLNK(st->st_mode)) tree_total+=(unsigned long long)st->st_size;
    return 0;
}
static int tree_bytes(int argc,char **argv) {
    if(argc!=3) return 2; tree_total=0;
    if(nftw(argv[2],sum_tree,20,FTW_PHYS|FTW_MOUNT)) die("measure owned root");
    printf("%llu\n",tree_total); return 0;
}
int main(int argc, char **argv) {
    umask(022);
    if (argc < 2) usage();
    const char *c = argv[1];
    if (!strcmp(c,"tree-bytes")) return tree_bytes(argc,argv);
    if (!strcmp(c,"uptime-ms")) { struct timespec t; if(clock_gettime(CLOCK_BOOTTIME,&t)) die("boottime"); printf("%llu\n",(unsigned long long)t.tv_sec*1000+t.tv_nsec/1000000); return 0; }
    if (!strcmp(c,"size-kb")) return size_kb(argc,argv);
    if (!strcmp(c,"unhex")) return unhex(argc,argv);
    if (!strcmp(c,"extract")) return extract_tar(argc,argv);
    if (!strcmp(c,"locked") || !strcmp(c,"lease")) return locked(argc,argv);
    if (!strcmp(c,"importing")) return importing(argc,argv);
    if (!strcmp(c,"identity")) return identity(argc,argv);
    if (!strcmp(c,"seccomp-test")) return seccomp_test();
    if (!strcmp(c, "run")) return cmd_run(argc, argv);
    if (!strcmp(c, "enter")) return cmd_enter(argc, argv);
    if (!strcmp(c, "detect") && argc == 3) { if(chroot(argv[2]) || chdir("/")) die("detect chroot"); puts(detect_init("")); return 0; }
    if (!strcmp(c, "probe") && (argc == 3 || argc == 4)) { puts(probe_fs(argv[2], argc == 4 ? strtoull(argv[3], NULL, 10) : 0)); return 0; }
    if (!strcmp(c, "features")) return cmd_features();
    if (!strcmp(c, "netwatch")) return cmd_netwatch(argc, argv);
    if (!strcmp(c, "as-uid")) return cmd_as_uid(argc, argv);
    if (!strcmp(c, "version")) { puts(NSRUN_VERSION); return 0; }
    usage(); return 2;
}
