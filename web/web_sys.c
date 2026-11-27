/* web_sys.c - the Linux x86-64 system calls the game issues, on top of Emscripten's POSIX layer.
 *
 * Every `syscall` instruction of the translated game ends in rc_syscall(nr, a1..a6) with the Linux numbering and
 * the Linux ABI: pointers are guest addresses (equal to wasm addresses, see rc_layout.h), the result is >= 0 or
 * -errno with Linux errno numbers. The supported set is exactly the one listed at the top of win/win_sys.c.
 *
 *  - Files, directories and time use Emscripten's libc (MEMFS, plus IDBFS under /persist, see pre.js). Linux
 *    open flags and Emscripten errno numbers are translated, and `struct stat` / `linux_dirent64` are written in
 *    the Linux x86-64 layout the game reads.
 *  - A directory opened with O_DIRECTORY is a DIR* kept in a table; its fd is DIR_FD_BASE + slot.
 *  - Sockets belong to web_net.c (UDP over a WebSocket).
 *  - mmap, munmap, sched_yield and any other number return -ENOSYS, and each number is logged once.
 *  - Calls that change files tell the page (Module.acFsDirty) so that IDBFS saves them. */
#include <emscripten.h>
#include <emscripten/html5.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "rc.h"
#include "web_net.h"

enum { /* Linux errno */
    L_EPERM = 1, L_ENOENT = 2, L_EINTR = 4, L_EIO = 5, L_EBADF = 9, L_EAGAIN = 11, L_ENOMEM = 12, L_EACCES = 13,
    L_EFAULT = 14, L_EBUSY = 16, L_EEXIST = 17, L_EXDEV = 18, L_ENOTDIR = 20, L_EISDIR = 21, L_EINVAL = 22,
    L_ENFILE = 23, L_EMFILE = 24, L_EFBIG = 27, L_ENOSPC = 28, L_ESPIPE = 29, L_EROFS = 30, L_ENAMETOOLONG = 36,
    L_ENOSYS = 38, L_ENOTEMPTY = 39, L_ELOOP = 40, L_EOPNOTSUPP = 95
};

enum { /* system call numbers */
    NR_READ = 0, NR_WRITE = 1, NR_OPEN = 2, NR_CLOSE = 3, NR_STAT = 4, NR_FSTAT = 5, NR_LSEEK = 8, NR_PREAD64 = 17,
    NR_PWRITE64 = 18, NR_SOCKET = 41, NR_CONNECT = 42, NR_SENDTO = 44, NR_RECVFROM = 45, NR_BIND = 49,
    NR_GETSOCKNAME = 51, NR_SETSOCKOPT = 54, NR_RENAME = 82, NR_MKDIR = 83, NR_RMDIR = 84, NR_UNLINK = 87,
    NR_TIME = 201, NR_GETDENTS64 = 217, NR_CLOCK_GETTIME = 228, NR_GETRANDOM = 318
};

enum { /* Linux open(2) flags */
    L_O_ACCMODE = 3, L_O_CREAT = 0x40, L_O_EXCL = 0x80, L_O_TRUNC = 0x200, L_O_APPEND = 0x400,
    L_O_NONBLOCK = 0x800, L_O_DSYNC = 0x1000, L_O_DIRECTORY = 0x10000, L_O_NOFOLLOW = 0x20000,
    L_O_CLOEXEC = 0x80000
};
#define L_O_IGNORED (L_O_NONBLOCK | L_O_DSYNC | L_O_NOFOLLOW | L_O_CLOEXEC)
#define L_O_KNOWN (L_O_ACCMODE | L_O_CREAT | L_O_EXCL | L_O_TRUNC | L_O_APPEND | L_O_DIRECTORY | L_O_IGNORED)

enum { L_DT_UNKNOWN = 0, L_DT_DIR = 4, L_DT_REG = 8, L_DT_LNK = 10 };
enum { L_CLOCK_REALTIME = 0, L_CLOCK_MONOTONIC = 1 };

#define DIR_FD_BASE 2000
#define DIR_FD_COUNT 64
#define LINUX_STAT_SIZE 144

/* ---- helpers --------------------------------------------------------------------------------------- */

static int lerrno(int e)
{
    switch (e) {
    case EPERM: return L_EPERM;
    case ENOENT: return L_ENOENT;
    case EINTR: return L_EINTR;
    case EIO: return L_EIO;
    case EBADF: return L_EBADF;
    case EAGAIN: return L_EAGAIN;
    case ENOMEM: return L_ENOMEM;
    case EACCES: return L_EACCES;
    case EFAULT: return L_EFAULT;
    case EBUSY: return L_EBUSY;
    case EEXIST: return L_EEXIST;
    case EXDEV: return L_EXDEV;
    case ENOTDIR: return L_ENOTDIR;
    case EISDIR: return L_EISDIR;
    case EINVAL: return L_EINVAL;
    case ENFILE: return L_ENFILE;
    case EMFILE: return L_EMFILE;
    case EFBIG: return L_EFBIG;
    case ENOSPC: return L_ENOSPC;
    case ESPIPE: return L_ESPIPE;
    case EROFS: return L_EROFS;
    case ENAMETOOLONG: return L_ENAMETOOLONG;
    case ENOSYS: return L_ENOSYS;
    case ENOTEMPTY: return L_ENOTEMPTY;
    case ELOOP: return L_ELOOP;
    default: return L_EIO;
    }
}

static int64_t fail_errno(void) { return -(int64_t)lerrno(errno); }

static void *gp(int64_t a) { return (void *)(uintptr_t)a; }

static void put16(uint8_t *p, uint16_t v) { memcpy(p, &v, 2); }
static void put32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static void put64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }

EM_JS(void, web_fs_dirty, (void), { Module.acFsDirty(); });

/* Each distinct unsupported system call number is reported once. */
static void log_once(int64_t nr, const char *what)
{
    static unsigned char seen[512];
    static int seen_big;
    if (nr >= 0 && nr < 512) {
        if (seen[nr])
            return;
        seen[nr] = 1;
    } else {
        if (seen_big)
            return;
        seen_big = 1;
    }
    fprintf(stderr, "web_sys: %s: system call %lld -> ENOSYS\n", what, (long long)nr);
}

/* ---- directories ----------------------------------------------------------------------------------- */

typedef struct {
    DIR *d;
    int have;                       /* an entry was read but did not fit the caller's buffer yet */
    uint64_t ino;
    uint8_t type;
    char name[256];
    int64_t seq;                    /* d_off of the entries handed out so far */
} dir_slot;

static dir_slot dirs[DIR_FD_COUNT];

static int is_dir_fd(int fd) { return fd >= DIR_FD_BASE && fd < DIR_FD_BASE + DIR_FD_COUNT; }

static int64_t dir_open(const char *path)
{
    for (int i = 0; i < DIR_FD_COUNT; i++) {
        if (dirs[i].d)
            continue;
        DIR *d = opendir(path);
        if (!d)
            return fail_errno();
        memset(&dirs[i], 0, sizeof dirs[i]);
        dirs[i].d = d;
        return DIR_FD_BASE + i;
    }
    return -L_EMFILE;
}

static int64_t dir_close(int fd)
{
    dir_slot *s = &dirs[fd - DIR_FD_BASE];
    if (!s->d)
        return -L_EBADF;
    closedir(s->d);
    memset(s, 0, sizeof *s);
    return 0;
}

static int64_t sys_getdents64(int fd, uint64_t buf, uint64_t cap)
{
    if (!is_dir_fd(fd) || !dirs[fd - DIR_FD_BASE].d)
        return -L_EBADF;
    dir_slot *s = &dirs[fd - DIR_FD_BASE];
    uint8_t *out = gp((int64_t)buf);
    uint64_t used = 0;
    for (;;) {
        if (!s->have) {
            errno = 0;
            struct dirent *e = readdir(s->d);
            if (!e) {
                if (errno && !used)
                    return fail_errno();
                break;
            }
            s->have = 1;
            s->seq++;
            s->ino = e->d_ino ? (uint64_t)e->d_ino : (uint64_t)s->seq;   /* Linux readers skip ino 0 */
            s->type = e->d_type == DT_DIR ? L_DT_DIR : e->d_type == DT_REG ? L_DT_REG
                    : e->d_type == DT_LNK ? L_DT_LNK : L_DT_UNKNOWN;
            strncpy(s->name, e->d_name, sizeof s->name - 1);
            s->name[sizeof s->name - 1] = 0;
        }
        size_t nl = strlen(s->name);
        uint64_t reclen = (19 + nl + 1 + 7) & ~(uint64_t)7;
        if (used + reclen > cap) {
            if (!used)
                return -L_EINVAL;
            break;
        }
        memset(out + used, 0, reclen);
        put64(out + used + 0, s->ino);
        put64(out + used + 8, (uint64_t)s->seq);
        put16(out + used + 16, (uint16_t)reclen);
        out[used + 18] = s->type;
        memcpy(out + used + 19, s->name, nl);
        used += reclen;
        s->have = 0;
    }
    return (int64_t)used;
}

/* ---- files ----------------------------------------------------------------------------------------- */

static int64_t sys_open(const char *path, int64_t lflags, int64_t mode)
{
    unsigned fl = (unsigned)lflags;
    if (fl & ~(unsigned)L_O_KNOWN) {
        fprintf(stderr, "web_sys: open %s: unsupported flags %#x\n", path, fl & ~(unsigned)L_O_KNOWN);
        return -L_EINVAL;
    }
    if (fl & L_O_DIRECTORY)
        return dir_open(path);
    int f;
    switch (fl & L_O_ACCMODE) {
    case 0: f = O_RDONLY; break;
    case 1: f = O_WRONLY; break;
    case 2: f = O_RDWR; break;
    default: return -L_EINVAL;
    }
    if (fl & L_O_CREAT) f |= O_CREAT;
    if (fl & L_O_EXCL) f |= O_EXCL;
    if (fl & L_O_TRUNC) f |= O_TRUNC;
    if (fl & L_O_APPEND) f |= O_APPEND;
    int fd = open(path, f, (mode_t)mode);
    if (fd < 0)
        return fail_errno();
    if (fl & (L_O_CREAT | L_O_TRUNC))
        web_fs_dirty();
    return fd;
}

static void put_stat(uint8_t *p, const struct stat *s)
{
    memset(p, 0, LINUX_STAT_SIZE);
    put64(p + 16, (uint64_t)s->st_nlink);
    put32(p + 24, (uint32_t)s->st_mode);
    put64(p + 48, (uint64_t)s->st_size);
    put64(p + 72, (uint64_t)s->st_atim.tv_sec);
    put64(p + 80, (uint64_t)s->st_atim.tv_nsec);
    put64(p + 88, (uint64_t)s->st_mtim.tv_sec);
    put64(p + 96, (uint64_t)s->st_mtim.tv_nsec);
    put64(p + 104, (uint64_t)s->st_ctim.tv_sec);
    put64(p + 112, (uint64_t)s->st_ctim.tv_nsec);
}

static int64_t sys_clock_gettime(int64_t clk, uint64_t out)
{
    double ms;
    if (clk == L_CLOCK_REALTIME)
        ms = emscripten_date_now();
    else if (clk == L_CLOCK_MONOTONIC)
        ms = emscripten_get_now();
    else
        return -L_EINVAL;
    int64_t sec = (int64_t)(ms / 1000.0);
    int64_t nsec = (int64_t)((ms - (double)sec * 1000.0) * 1e6);
    put64(gp((int64_t)out), (uint64_t)sec);
    put64((uint8_t *)gp((int64_t)out) + 8, (uint64_t)nsec);
    return 0;
}

static int64_t sys_getrandom(uint64_t buf, uint64_t len)
{
    uint8_t *p = gp((int64_t)buf);
    uint64_t done = 0;
    while (done < len) {
        size_t chunk = len - done > 256 ? 256 : (size_t)(len - done);
        if (getentropy(p + done, chunk) != 0)
            return -L_EIO;
        done += chunk;
    }
    return (int64_t)len;
}

/* A fd that is not a regular libc fd: a directory (only getdents64 and close accept it) or a UDP socket
 * (only the socket calls and close accept it). */
static int64_t foreign_fd(int64_t nr, int fd)
{
    if (is_dir_fd(fd))
        return -L_EBADF;
    log_once(nr, "call on a socket fd is not supported");
    return -L_EOPNOTSUPP;
}

int64_t rc_syscall(int64_t nr, int64_t a1, int64_t a2, int64_t a3, int64_t a4, int64_t a5, int64_t a6)
{
    int fd = (int)a1;
    switch (nr) {
    case NR_READ:
    case NR_PREAD64:
    case NR_WRITE:
    case NR_PWRITE64:
    case NR_LSEEK:
        if (is_dir_fd(fd) || web_net_is_fd(fd))
            return foreign_fd(nr, fd);
        if (nr == NR_READ) {
            ssize_t n = read(fd, gp(a2), (size_t)a3);
            return n < 0 ? fail_errno() : n;
        }
        if (nr == NR_PREAD64) {
            ssize_t n = pread(fd, gp(a2), (size_t)a3, (off_t)a4);
            return n < 0 ? fail_errno() : n;
        }
        if (nr == NR_WRITE) {
            ssize_t n = write(fd, gp(a2), (size_t)a3);
            if (n < 0)
                return fail_errno();
            if (fd >= 3)
                web_fs_dirty();
            return n;
        }
        if (nr == NR_PWRITE64) {
            ssize_t n = pwrite(fd, gp(a2), (size_t)a3, (off_t)a4);
            if (n < 0)
                return fail_errno();
            web_fs_dirty();
            return n;
        }
        {
            off_t o = lseek(fd, (off_t)a2, (int)a3);   /* SEEK_SET/CUR/END are 0/1/2 on Linux too */
            return o < 0 ? fail_errno() : (int64_t)o;
        }
    case NR_OPEN:
        return sys_open(gp(a1), a2, a3);
    case NR_CLOSE:
        if (web_net_is_fd(fd))
            return web_net_close(fd);
        if (is_dir_fd(fd))
            return dir_close(fd);
        return close(fd) < 0 ? fail_errno() : 0;
    case NR_STAT:
    case NR_FSTAT: {
        struct stat st;
        if (nr == NR_STAT) {
            if (stat(gp(a1), &st) < 0)
                return fail_errno();
        } else {
            if (is_dir_fd(fd) || web_net_is_fd(fd))
                return foreign_fd(nr, fd);
            if (fstat(fd, &st) < 0)
                return fail_errno();
        }
        put_stat(gp(a2), &st);
        return 0;
    }
    case NR_RENAME:
        if (rename(gp(a1), gp(a2)) < 0)
            return fail_errno();
        web_fs_dirty();
        return 0;
    case NR_MKDIR:
        if (mkdir(gp(a1), (mode_t)a2) < 0)
            return fail_errno();
        web_fs_dirty();
        return 0;
    case NR_RMDIR:
        if (rmdir(gp(a1)) < 0)
            return fail_errno();
        web_fs_dirty();
        return 0;
    case NR_UNLINK:
        if (unlink(gp(a1)) < 0)
            return fail_errno();
        web_fs_dirty();
        return 0;
    case NR_GETDENTS64:
        return sys_getdents64(fd, (uint64_t)a2, (uint64_t)a3);
    case NR_TIME: {
        int64_t t = (int64_t)(emscripten_date_now() / 1000.0);
        if (a1)
            put64(gp(a1), (uint64_t)t);
        return t;
    }
    case NR_CLOCK_GETTIME:
        return sys_clock_gettime(a1, (uint64_t)a2);
    case NR_GETRANDOM:
        return sys_getrandom((uint64_t)a1, (uint64_t)a2);
    case NR_SOCKET:
        return web_net_socket(a1, a2, a3);
    case NR_CONNECT:
        return web_net_connect(fd, (uint64_t)a2, a3);
    case NR_SENDTO:
        return web_net_sendto(fd, (uint64_t)a2, a3, a4, (uint64_t)a5, a6);
    case NR_RECVFROM:
        return web_net_recvfrom(fd, (uint64_t)a2, a3, a4, (uint64_t)a5, (uint64_t)a6);
    case NR_BIND:
        return web_net_bind(fd, (uint64_t)a2, a3);
    case NR_GETSOCKNAME:
        return web_net_getsockname(fd, (uint64_t)a2, (uint64_t)a3);
    case NR_SETSOCKOPT:
        return web_net_setsockopt(fd, a2, a3, (uint64_t)a4, a5);
    default:
        log_once(nr, "unsupported");
        return -L_ENOSYS;
    }
}
