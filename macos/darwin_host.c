// Copyright 2026 s0ar
// SPDX-License-Identifier: Apache-2.0

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

extern int __ulock_wait(uint32_t op, void *addr, uint64_t value, uint32_t timeout);
extern int __ulock_wake(uint32_t op, void *addr, uint64_t wake_value);
extern ssize_t __getdirentries64(int fd, void *buf, size_t bufsize, off_t *position);

#define UL_COMPARE_AND_WAIT 1u
#define ULF_WAKE_ALL 0x00000100u

#define PAGE_BYTES 4096ull
#define C_STACK_MARGIN (256ull * 1024ull)
#define RATTLE_STACK_RESERVE 4112ull
#define MAX_THREAD_STACK_BYTES (1ull << 34)

#define ELF_PT_LOAD 1u
#define ELF_PF_X 1u
#define ELF_PF_W 2u
#define ELF_PF_R 4u

#define LINUX_AT_FDCWD (-100)
#define LINUX_AT_SYMLINK_NOFOLLOW 0x100
#define LINUX_AT_REMOVEDIR 0x200
#define LINUX_AT_SYMLINK_FOLLOW 0x400
#define LINUX_AT_EMPTY_PATH 0x1000
#define LINUX_O_NONBLOCK 00004000u
#define LINUX_O_CLOEXEC 02000000u
#define LINUX_F_DUPFD 0
#define LINUX_F_GETFD 1
#define LINUX_F_SETFD 2
#define LINUX_F_DUPFD_CLOEXEC 1030
#define LINUX_TCGETS 0x5401ul
#define LINUX_UTIME_NOW 0x3fffffffL
#define LINUX_UTIME_OMIT 0x3ffffffeL

typedef void (*RattleChildTrampoline)(
    const void *entry_descriptor,
    void *arg,
    uint64_t stack_low,
    void *tls_block);

typedef struct RattleDarwinHost {
    uint64_t (*map_pages)(uint64_t size);
    void (*unmap_pages)(void *ptr, uint64_t size);
    uint64_t (*remap_pages)(void *ptr, uint64_t old_size, uint64_t new_size);
    void (*wait)(const uint32_t *word, uint32_t expected, uint8_t has_timeout, uint64_t ns);
    void (*wake)(const uint32_t *word, uint32_t count);
    uint8_t (*spawn)(
        const void *entry_descriptor,
        void *arg,
        uint64_t stack_size,
        uint64_t locals_size,
        RattleChildTrampoline trampoline);
    int64_t (*report)(const uint8_t *ptr, uint64_t size);
    int64_t (*syscall)(
        uint64_t a1,
        uint64_t a2,
        uint64_t a3,
        uint64_t a4,
        uint64_t a5,
        uint64_t a6,
        uint64_t nr);
    void *const *shims;
    uint64_t shim_count;
} RattleDarwinHost;

#ifdef RATTLE_DARWIN_HAS_SHIMS
extern void *const rattle_darwin_shims[];
extern const uint64_t rattle_darwin_shim_count;
#else
static void *const rattle_darwin_shims[1] = { NULL };
static const uint64_t rattle_darwin_shim_count = 0;
#endif

typedef struct DarwinThreadStart {
    const void *entry_descriptor;
    void *arg;
    void *tls_block;
    uint64_t locals_size;
    RattleChildTrampoline trampoline;
} DarwinThreadStart;

static uint64_t g_default_stack_size = 8ull * 1024ull * 1024ull;

static uint64_t round_up_page(uint64_t n) {
    return (n + PAGE_BYTES - 1ull) & ~(PAGE_BYTES - 1ull);
}

static void put_u16(uint8_t *buf, size_t off, uint16_t v) {
    memcpy(buf + off, &v, sizeof(v));
}

static int darwin_to_linux_errno(int e) {
    switch (e) {
    case EAGAIN: return 11;
    case EDEADLK: return 35;
    case ENAMETOOLONG: return 36;
    case ENOSYS: return 38;
    case ENOTEMPTY: return 39;
    case ELOOP: return 40;
    case ENOLCK: return 37;
    case ENOMSG: return 42;
    case EIDRM: return 43;
    case EPROTO: return 71;
    case EBADMSG: return 74;
    case EOVERFLOW: return 75;
    case EILSEQ: return 84;
    case ENOTSOCK: return 88;
    case EDESTADDRREQ: return 89;
    case EMSGSIZE: return 90;
    case EPROTOTYPE: return 91;
    case ENOPROTOOPT: return 92;
    case EPROTONOSUPPORT: return 93;
    case ENOTSUP: return 95;
    case EOPNOTSUPP: return 95;
    case EAFNOSUPPORT: return 97;
    case EADDRINUSE: return 98;
    case EADDRNOTAVAIL: return 99;
    case ENETDOWN: return 100;
    case ENETUNREACH: return 101;
    case ENETRESET: return 102;
    case ECONNABORTED: return 103;
    case ECONNRESET: return 104;
    case ENOBUFS: return 105;
    case EISCONN: return 106;
    case ENOTCONN: return 107;
    case ETIMEDOUT: return 110;
    case ECONNREFUSED: return 111;
    case EHOSTDOWN: return 112;
    case EHOSTUNREACH: return 113;
    case EALREADY: return 114;
    case EINPROGRESS: return 115;
    case ESTALE: return 116;
    case EDQUOT: return 122;
    case ECANCELED: return 125;
    default: return e;
    }
}

static int64_t wrap_result(int64_t r) {
    if (r < 0) {
        return -(int64_t)darwin_to_linux_errno(errno);
    }
    return r;
}

static int linux_to_darwin_open_flags(uint32_t lf, int *out_df) {
    uint32_t acc = lf & 3u;
    if (acc == 3u) {
        return -22;
    }
    int df = (int)acc;
    uint32_t rem = lf & ~3u;
    if (rem & 00000100u) { df |= O_CREAT; rem &= ~00000100u; }
    if (rem & 00000200u) { df |= O_EXCL; rem &= ~00000200u; }
    if (rem & 00000400u) { df |= O_NOCTTY; rem &= ~00000400u; }
    if (rem & 00001000u) { df |= O_TRUNC; rem &= ~00001000u; }
    if (rem & 00002000u) { df |= O_APPEND; rem &= ~00002000u; }
    if (rem & 00004000u) { df |= O_NONBLOCK; rem &= ~00004000u; }
    if ((rem & 04010000u) == 04010000u) {
        df |= O_SYNC;
        rem &= ~04010000u;
    } else if (rem & 00010000u) {
        df |= O_DSYNC;
        rem &= ~00010000u;
    }
    if (rem & 00100000u) { rem &= ~00100000u; }
    if (rem & 00200000u) { df |= O_DIRECTORY; rem &= ~00200000u; }
    if (rem & 00400000u) { df |= O_NOFOLLOW; rem &= ~00400000u; }
    if (rem & 02000000u) { df |= O_CLOEXEC; rem &= ~02000000u; }
    if (rem != 0u) {
        return -22;
    }
    *out_df = df;
    return 0;
}

static int linux_to_darwin_dirfd(int fd) {
    return fd == LINUX_AT_FDCWD ? AT_FDCWD : fd;
}

static void put_u32(uint8_t *buf, size_t off, uint32_t v) {
    memcpy(buf + off, &v, sizeof(v));
}

static void put_u64(uint8_t *buf, size_t off, uint64_t v) {
    memcpy(buf + off, &v, sizeof(v));
}

// Writes the 144-byte Linux x86-64 `struct stat` layout expected by `library/std/src/fs/status.rt`.
static void fill_linux_stat(uint8_t *out, const struct stat *st) {
    memset(out, 0, 144);
    put_u64(out, 0, (uint64_t)st->st_dev);
    put_u64(out, 8, (uint64_t)st->st_ino);
    put_u64(out, 16, (uint64_t)st->st_nlink);
    put_u32(out, 24, (uint32_t)st->st_mode);
    put_u32(out, 28, (uint32_t)st->st_uid);
    put_u32(out, 32, (uint32_t)st->st_gid);
    put_u64(out, 40, (uint64_t)st->st_rdev);
    put_u64(out, 48, (uint64_t)st->st_size);
    put_u64(out, 56, (uint64_t)st->st_blksize);
    put_u64(out, 64, (uint64_t)st->st_blocks);
    put_u64(out, 72, (uint64_t)st->st_atimespec.tv_sec);
    put_u64(out, 80, (uint64_t)st->st_atimespec.tv_nsec);
    put_u64(out, 88, (uint64_t)st->st_mtimespec.tv_sec);
    put_u64(out, 96, (uint64_t)st->st_mtimespec.tv_nsec);
    put_u64(out, 104, (uint64_t)st->st_ctimespec.tv_sec);
    put_u64(out, 112, (uint64_t)st->st_ctimespec.tv_nsec);
}

static uint64_t host_map_pages(uint64_t size) {
    size_t len = size == 0 ? PAGE_BYTES : (size_t)size;
    void *p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    return p == MAP_FAILED ? 0 : (uint64_t)(uintptr_t)p;
}

static void host_unmap_pages(void *ptr, uint64_t size) {
    if (ptr != NULL && size != 0) {
        munmap(ptr, (size_t)size);
    }
}

static uint64_t host_remap_pages(void *ptr, uint64_t old_size, uint64_t new_size) {
    if (ptr == NULL || old_size == 0 || new_size < old_size) {
        return 0;
    }
    void *next = mmap(NULL, (size_t)new_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (next == MAP_FAILED) {
        return 0;
    }
    memcpy(next, ptr, (size_t)old_size);
    munmap(ptr, (size_t)old_size);
    return (uint64_t)(uintptr_t)next;
}

static void host_wait(const uint32_t *word, uint32_t expected, uint8_t has_timeout, uint64_t ns) {
    if (has_timeout && ns == 0) {
        sched_yield();
        return;
    }
    uint32_t timeout_us = 0;
    if (has_timeout) {
        uint64_t max_ns = (uint64_t)UINT32_MAX * 1000ull;
        if (ns >= max_ns) {
            timeout_us = UINT32_MAX;
        } else {
            timeout_us = (uint32_t)((ns + 999ull) / 1000ull);
        }
    }
    __ulock_wait(UL_COMPARE_AND_WAIT, (void *)(uintptr_t)word, (uint64_t)expected, timeout_us);
}

static void host_wake(const uint32_t *word, uint32_t count) {
    if (count == 0) {
        return;
    }
    uint32_t op = UL_COMPARE_AND_WAIT | (count > 1 ? ULF_WAKE_ALL : 0u);
    __ulock_wake(op, (void *)(uintptr_t)word, 0);
}

static void fill_linux_statx(uint8_t *out, const struct stat *st) {
    memset(out, 0, 256);
    uint32_t mask = (st->st_birthtimespec.tv_sec != 0 || st->st_birthtimespec.tv_nsec != 0)
        ? 0xfffu
        : 0x7ffu;
    put_u32(out, 0, mask);
    put_u32(out, 4, (uint32_t)st->st_blksize);
    put_u32(out, 16, (uint32_t)st->st_nlink);
    put_u32(out, 20, (uint32_t)st->st_uid);
    put_u32(out, 24, (uint32_t)st->st_gid);
    put_u32(out, 28, (uint32_t)st->st_mode);
    put_u64(out, 32, (uint64_t)st->st_ino);
    put_u64(out, 40, (uint64_t)st->st_size);
    put_u64(out, 48, (uint64_t)st->st_blocks);
    put_u64(out, 64, (uint64_t)st->st_atimespec.tv_sec);
    put_u32(out, 72, (uint32_t)st->st_atimespec.tv_nsec);
    put_u64(out, 80, (uint64_t)st->st_birthtimespec.tv_sec);
    put_u32(out, 88, (uint32_t)st->st_birthtimespec.tv_nsec);
    put_u64(out, 96, (uint64_t)st->st_ctimespec.tv_sec);
    put_u32(out, 104, (uint32_t)st->st_ctimespec.tv_nsec);
    put_u64(out, 112, (uint64_t)st->st_mtimespec.tv_sec);
    put_u32(out, 120, (uint32_t)st->st_mtimespec.tv_nsec);
    put_u32(out, 128, (uint32_t)major(st->st_rdev));
    put_u32(out, 132, (uint32_t)minor(st->st_rdev));
    put_u32(out, 136, (uint32_t)major(st->st_dev));
    put_u32(out, 140, (uint32_t)minor(st->st_dev));
}

static void translate_linux_timespecs(const uint8_t *src, struct timespec dst[2]) {
    for (int i = 0; i < 2; i++) {
        int64_t sec = 0;
        int64_t nsec = 0;
        memcpy(&sec, src + (size_t)i * 16, sizeof(sec));
        memcpy(&nsec, src + (size_t)i * 16 + 8, sizeof(nsec));
        dst[i].tv_sec = (time_t)sec;
        if (nsec == LINUX_UTIME_OMIT) {
            dst[i].tv_nsec = UTIME_OMIT;
        } else if (nsec == LINUX_UTIME_NOW) {
            dst[i].tv_nsec = UTIME_NOW;
        } else {
            dst[i].tv_nsec = (long)nsec;
        }
    }
}

static int64_t host_readlink_exe(char *buf, size_t bufsiz) {
    if (bufsiz == 0) {
        return -22;
    }
    if (buf == NULL) {
        return -14;
    }
    char stack_path[PATH_MAX];
    char *raw = stack_path;
    uint32_t sz = (uint32_t)sizeof(stack_path);
    int heap_raw = 0;
    if (_NSGetExecutablePath(raw, &sz) != 0) {
        raw = (char *)malloc(sz);
        if (raw == NULL) {
            return -12;
        }
        heap_raw = 1;
        if (_NSGetExecutablePath(raw, &sz) != 0) {
            free(raw);
            return -5;
        }
    }
    char resolved_buf[PATH_MAX];
    const char *chosen = realpath(raw, resolved_buf);
    if (chosen == NULL) {
        chosen = raw;
    }
    size_t len = strlen(chosen);
    size_t copy = len < bufsiz ? len : bufsiz;
    if (copy > 0) {
        memcpy(buf, chosen, copy);
    }
    if (heap_raw) {
        free(raw);
    }
    return (int64_t)copy;
}

static int64_t host_getdents64(int fd, uint8_t *out, size_t out_cap) {
    if (out == NULL || out_cap == 0) {
        return -22;
    }
    uint8_t raw[4096];
    // Darwin dirent layout uses 21-byte header + align4; Linux dirent64 uses 19-byte header + align8.
    // Worst-case expansion is namlen=5 (32/28), so 7/8 of out_cap guarantees every entry fits.
    size_t chunk = out_cap < sizeof(raw) ? out_cap : sizeof(raw);
    if (chunk >= 32) {
        chunk = (chunk * 7) / 8;
    }
    for (;;) {
        off_t pos = 0;
        ssize_t n = __getdirentries64(fd, raw, chunk, &pos);
        if (n < 0) {
            return -(int64_t)darwin_to_linux_errno(errno);
        }
        if (n == 0) {
            return 0;
        }
        size_t off = 0;
        size_t used = 0;
        off_t last_seekoff = 0;
        int have_seekoff = 0;
        while (off < (size_t)n) {
            if ((size_t)n - off < 22) {
                return -5;
            }
            uint64_t ino = 0;
            uint64_t seekoff = 0;
            uint16_t reclen = 0;
            uint16_t namlen = 0;
            uint8_t dtype = raw[off + 20];
            memcpy(&ino, raw + off, sizeof(ino));
            memcpy(&seekoff, raw + off + 8, sizeof(seekoff));
            memcpy(&reclen, raw + off + 16, sizeof(reclen));
            memcpy(&namlen, raw + off + 18, sizeof(namlen));
            if (reclen < 22 || reclen > (size_t)n - off || 21u + (size_t)namlen >= reclen) {
                return -5;
            }
            if (ino != 0) {
                size_t linux_reclen = (19u + (size_t)namlen + 1u + 7u) & ~7u;
                if (linux_reclen > out_cap - used) {
                    if (used == 0) {
                        return -22;
                    }
                    if (have_seekoff && last_seekoff != 0) {
                        lseek(fd, last_seekoff, SEEK_SET);
                    }
                    return (int64_t)used;
                }
                memset(out + used, 0, linux_reclen);
                put_u64(out, used, ino);
                put_u64(out, used + 8, seekoff);
                put_u16(out, used + 16, (uint16_t)linux_reclen);
                out[used + 18] = dtype;
                memcpy(out + used + 19, raw + off + 21, namlen);
                used += linux_reclen;
                last_seekoff = (off_t)seekoff;
                have_seekoff = 1;
            }
            off += reclen;
        }
        if (used > 0) {
            return (int64_t)used;
        }
    }
}

static void *darwin_thread_start(void *raw) {
    DarwinThreadStart ctx = *(DarwinThreadStart *)raw;
    free(raw);
    pthread_t self = pthread_self();
    uint64_t stack_top = (uint64_t)(uintptr_t)pthread_get_stackaddr_np(self);
    uint64_t stack_size = (uint64_t)pthread_get_stacksize_np(self);
    if (stack_size > C_STACK_MARGIN + RATTLE_STACK_RESERVE + PAGE_BYTES) {
        uint64_t stack_low = stack_top - stack_size + C_STACK_MARGIN;
        ctx.trampoline(ctx.entry_descriptor, ctx.arg, stack_low, ctx.tls_block);
    }
    munmap(ctx.tls_block, (size_t)ctx.locals_size);
    return NULL;
}

static uint8_t host_spawn(
    const void *entry_descriptor,
    void *arg,
    uint64_t stack_size,
    uint64_t locals_size,
    RattleChildTrampoline trampoline) {
    if (entry_descriptor == NULL || trampoline == NULL) {
        return 0;
    }
    if (locals_size == 0 || locals_size > MAX_THREAD_STACK_BYTES) {
        return 0;
    }
    uint64_t tls_bytes = round_up_page(locals_size);
    uint64_t min_stack = C_STACK_MARGIN + RATTLE_STACK_RESERVE + 64ull * 1024ull;
    if (min_stack < (uint64_t)PTHREAD_STACK_MIN) {
        min_stack = (uint64_t)PTHREAD_STACK_MIN;
    }
    uint64_t total_stack = 0;
    if (stack_size == 0) {
        total_stack = round_up_page(g_default_stack_size < min_stack ? min_stack : g_default_stack_size);
    } else if (stack_size > MAX_THREAD_STACK_BYTES) {
        return 0;
    } else {
        uint64_t needed = stack_size + C_STACK_MARGIN + RATTLE_STACK_RESERVE;
        total_stack = round_up_page(needed < min_stack ? min_stack : needed);
    }

    void *tls_block = mmap(NULL, (size_t)tls_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (tls_block == MAP_FAILED) {
        return 0;
    }
    DarwinThreadStart *ctx = (DarwinThreadStart *)malloc(sizeof(*ctx));
    if (ctx == NULL) {
        munmap(tls_block, (size_t)tls_bytes);
        return 0;
    }
    ctx->entry_descriptor = entry_descriptor;
    ctx->arg = arg;
    ctx->tls_block = tls_block;
    ctx->locals_size = tls_bytes;
    ctx->trampoline = trampoline;

    pthread_attr_t attr;
    if (pthread_attr_init(&attr) != 0) {
        free(ctx);
        munmap(tls_block, (size_t)tls_bytes);
        return 0;
    }
    int ok = pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED) == 0
        && pthread_attr_setstacksize(&attr, (size_t)total_stack) == 0;
    pthread_t tid;
    if (ok) {
        ok = pthread_create(&tid, &attr, darwin_thread_start, ctx) == 0;
    }
    pthread_attr_destroy(&attr);
    if (!ok) {
        free(ctx);
        munmap(tls_block, (size_t)tls_bytes);
        return 0;
    }
    return 1;
}

static int64_t host_report(const uint8_t *ptr, uint64_t size) {
    return wrap_result((int64_t)write(STDERR_FILENO, ptr, (size_t)size));
}

static int64_t host_syscall(
    uint64_t a1,
    uint64_t a2,
    uint64_t a3,
    uint64_t a4,
    uint64_t a5,
    uint64_t a6,
    uint64_t nr) {
    struct stat st;
    switch (nr) {
    case 0:
        return wrap_result((int64_t)read((int)a1, (void *)(uintptr_t)a2, (size_t)a3));
    case 1:
        return wrap_result((int64_t)write((int)a1, (const void *)(uintptr_t)a2, (size_t)a3));
    case 2: {
        int df = 0;
        int err = linux_to_darwin_open_flags((uint32_t)a2, &df);
        if (err < 0) return err;
        return wrap_result((int64_t)open((const char *)(uintptr_t)a1, df, (mode_t)a3));
    }
    case 3:
        return wrap_result((int64_t)close((int)a1));
    case 4:
        if (stat((const char *)(uintptr_t)a1, &st) < 0) return -(int64_t)darwin_to_linux_errno(errno);
        fill_linux_stat((uint8_t *)(uintptr_t)a2, &st);
        return 0;
    case 5:
        if (fstat((int)a1, &st) < 0) return -(int64_t)darwin_to_linux_errno(errno);
        fill_linux_stat((uint8_t *)(uintptr_t)a2, &st);
        return 0;
    case 6:
        if (lstat((const char *)(uintptr_t)a1, &st) < 0) return -(int64_t)darwin_to_linux_errno(errno);
        fill_linux_stat((uint8_t *)(uintptr_t)a2, &st);
        return 0;
    case 8:
        return wrap_result((int64_t)lseek((int)a1, (off_t)a2, (int)a3));
    case 16:
        if (a2 == LINUX_TCGETS) {
            struct termios t;
            if (tcgetattr((int)a1, &t) < 0) return -(int64_t)darwin_to_linux_errno(errno);
            if (a3 != 0) memset((void *)(uintptr_t)a3, 0, 36);
            return 0;
        }
        return -38;
    case 17:
        return wrap_result((int64_t)pread((int)a1, (void *)(uintptr_t)a2, (size_t)a3, (off_t)a4));
    case 18:
        return wrap_result((int64_t)pwrite((int)a1, (const void *)(uintptr_t)a2, (size_t)a3, (off_t)a4));
    case 19:
        return wrap_result((int64_t)readv((int)a1, (const struct iovec *)(uintptr_t)a2, (int)a3));
    case 20:
        return wrap_result((int64_t)writev((int)a1, (const struct iovec *)(uintptr_t)a2, (int)a3));
    case 21:
        return wrap_result((int64_t)access((const char *)(uintptr_t)a1, (int)a2));
    case 22:
        return wrap_result((int64_t)pipe((int *)(uintptr_t)a1));
    case 24:
        return wrap_result((int64_t)sched_yield());
    case 32:
        return wrap_result((int64_t)dup((int)a1));
    case 33:
        return wrap_result((int64_t)dup2((int)a1, (int)a2));
    case 35:
        return wrap_result((int64_t)nanosleep(
            (const struct timespec *)(uintptr_t)a1,
            (struct timespec *)(uintptr_t)a2));
    case 39:
        return (int64_t)getpid();
    case 72:
        switch ((int)a2) {
        case LINUX_F_DUPFD:
            return wrap_result((int64_t)fcntl((int)a1, F_DUPFD, (int)a3));
        case LINUX_F_GETFD:
            return wrap_result((int64_t)fcntl((int)a1, F_GETFD));
        case LINUX_F_SETFD:
            if (((uint32_t)a3 & ~(uint32_t)FD_CLOEXEC) != 0u) return -22;
            return wrap_result((int64_t)fcntl((int)a1, F_SETFD, (int)a3));
        case LINUX_F_DUPFD_CLOEXEC:
            return wrap_result((int64_t)fcntl((int)a1, F_DUPFD_CLOEXEC, (int)a3));
        default:
            return -38;
        }
    case 73:
        if (((uint32_t)a2 & ~(uint32_t)(LOCK_SH | LOCK_EX | LOCK_NB | LOCK_UN)) != 0u) return -22;
        return wrap_result((int64_t)flock((int)a1, (int)a2));
    case 74:
    case 75:
        return wrap_result((int64_t)fsync((int)a1));
    case 76:
        return wrap_result((int64_t)truncate((const char *)(uintptr_t)a1, (off_t)a2));
    case 77:
        return wrap_result((int64_t)ftruncate((int)a1, (off_t)a2));
    case 79: {
        if (a1 == 0) return -14;
        char *r = getcwd((char *)(uintptr_t)a1, (size_t)a2);
        return r == NULL ? -(int64_t)darwin_to_linux_errno(errno) : (int64_t)(strlen(r) + 1);
    }
    case 80:
        return wrap_result((int64_t)chdir((const char *)(uintptr_t)a1));
    case 81:
        return wrap_result((int64_t)fchdir((int)a1));
    case 82:
        return wrap_result((int64_t)rename((const char *)(uintptr_t)a1, (const char *)(uintptr_t)a2));
    case 83:
        return wrap_result((int64_t)mkdir((const char *)(uintptr_t)a1, (mode_t)a2));
    case 84:
        return wrap_result((int64_t)rmdir((const char *)(uintptr_t)a1));
    case 86:
        return wrap_result((int64_t)link((const char *)(uintptr_t)a1, (const char *)(uintptr_t)a2));
    case 87:
        return wrap_result((int64_t)unlink((const char *)(uintptr_t)a1));
    case 88:
        return wrap_result((int64_t)symlink((const char *)(uintptr_t)a1, (const char *)(uintptr_t)a2));
    case 89:
        if (a1 != 0 && strcmp((const char *)(uintptr_t)a1, "/proc/self/exe") == 0) {
            return host_readlink_exe((char *)(uintptr_t)a2, (size_t)a3);
        }
        return wrap_result((int64_t)readlink((const char *)(uintptr_t)a1, (char *)(uintptr_t)a2, (size_t)a3));
    case 90:
        return wrap_result((int64_t)chmod((const char *)(uintptr_t)a1, (mode_t)a2));
    case 91:
        return wrap_result((int64_t)fchmod((int)a1, (mode_t)a2));
    case 92:
        return wrap_result((int64_t)chown((const char *)(uintptr_t)a1, (uid_t)a2, (gid_t)a3));
    case 93:
        return wrap_result((int64_t)fchown((int)a1, (uid_t)a2, (gid_t)a3));
    case 94:
        return wrap_result((int64_t)lchown((const char *)(uintptr_t)a1, (uid_t)a2, (gid_t)a3));
    case 102:
        return (int64_t)getuid();
    case 104:
        return (int64_t)getgid();
    case 107:
        return (int64_t)geteuid();
    case 108:
        return (int64_t)getegid();
    case 110:
        return (int64_t)getppid();
    case 186: {
        uint64_t tid = 0;
        pthread_threadid_np(NULL, &tid);
        return (int64_t)(tid & (uint64_t)INT64_MAX);
    }
    case 204: {
        if (a1 != 0 && a1 != (uint64_t)getpid()) return -3;
        if (a2 == 0 || a3 == 0) return -22;
        long ncpus = sysconf(_SC_NPROCESSORS_ONLN);
        if (ncpus < 1) ncpus = 1;
        uint8_t *mask = (uint8_t *)(uintptr_t)a3;
        memset(mask, 0, (size_t)a2);
        size_t max_bits = (size_t)a2 * 8u;
        size_t set_bits = (size_t)ncpus < max_bits ? (size_t)ncpus : max_bits;
        for (size_t i = 0; i < set_bits; i++) {
            mask[i / 8u] |= (uint8_t)(1u << (i % 8u));
        }
        return (int64_t)((set_bits + 7u) / 8u);
    }
    case 217:
        return host_getdents64((int)a1, (uint8_t *)(uintptr_t)a2, (size_t)a3);
    case 228: {
        clockid_t clk;
        if (a1 == 0) clk = CLOCK_REALTIME;
        else if (a1 == 1) clk = CLOCK_MONOTONIC;
        else return -22;
        return wrap_result((int64_t)clock_gettime(clk, (struct timespec *)(uintptr_t)a2));
    }
    case 231:
        _exit((int)a1);
    case 257: {
        int df = 0;
        int err = linux_to_darwin_open_flags((uint32_t)a3, &df);
        if (err < 0) return err;
        return wrap_result((int64_t)openat(
            linux_to_darwin_dirfd((int)a1),
            (const char *)(uintptr_t)a2,
            df,
            (mode_t)a4));
    }
    case 258:
        return wrap_result((int64_t)mkdirat(
            linux_to_darwin_dirfd((int)a1),
            (const char *)(uintptr_t)a2,
            (mode_t)a3));
    case 262: {
        uint32_t lf = (uint32_t)a4;
        if ((lf & ~((uint32_t)LINUX_AT_SYMLINK_NOFOLLOW | (uint32_t)LINUX_AT_EMPTY_PATH)) != 0u) return -22;
        const char *path = (const char *)(uintptr_t)a2;
        int rc;
        if ((lf & (uint32_t)LINUX_AT_EMPTY_PATH) && (path == NULL || path[0] == '\0')) {
            rc = fstat((int)a1, &st);
        } else {
            int flags = (lf & (uint32_t)LINUX_AT_SYMLINK_NOFOLLOW) ? AT_SYMLINK_NOFOLLOW : 0;
            rc = fstatat(linux_to_darwin_dirfd((int)a1), path, &st, flags);
        }
        if (rc < 0) {
            return -(int64_t)darwin_to_linux_errno(errno);
        }
        fill_linux_stat((uint8_t *)(uintptr_t)a3, &st);
        return 0;
    }
    case 263: {
        if (((uint32_t)a3 & ~(uint32_t)LINUX_AT_REMOVEDIR) != 0u) return -22;
        int flags = ((uint32_t)a3 & (uint32_t)LINUX_AT_REMOVEDIR) ? AT_REMOVEDIR : 0;
        return wrap_result((int64_t)unlinkat(
            linux_to_darwin_dirfd((int)a1),
            (const char *)(uintptr_t)a2,
            flags));
    }
    case 264:
        return wrap_result((int64_t)renameat(
            linux_to_darwin_dirfd((int)a1),
            (const char *)(uintptr_t)a2,
            linux_to_darwin_dirfd((int)a3),
            (const char *)(uintptr_t)a4));
    case 265: {
        if (((uint32_t)a5 & ~(uint32_t)LINUX_AT_SYMLINK_FOLLOW) != 0u) return -22;
        int flags = ((uint32_t)a5 & (uint32_t)LINUX_AT_SYMLINK_FOLLOW) ? AT_SYMLINK_FOLLOW : 0;
        return wrap_result((int64_t)linkat(
            linux_to_darwin_dirfd((int)a1),
            (const char *)(uintptr_t)a2,
            linux_to_darwin_dirfd((int)a3),
            (const char *)(uintptr_t)a4,
            flags));
    }
    case 266:
        return wrap_result((int64_t)symlinkat(
            (const char *)(uintptr_t)a1,
            linux_to_darwin_dirfd((int)a2),
            (const char *)(uintptr_t)a3));
    case 267:
        if (a2 != 0 && strcmp((const char *)(uintptr_t)a2, "/proc/self/exe") == 0) {
            return host_readlink_exe((char *)(uintptr_t)a3, (size_t)a4);
        }
        return wrap_result((int64_t)readlinkat(
            linux_to_darwin_dirfd((int)a1),
            (const char *)(uintptr_t)a2,
            (char *)(uintptr_t)a3,
            (size_t)a4));
    case 268:
        return wrap_result((int64_t)fchmodat(
            linux_to_darwin_dirfd((int)a1),
            (const char *)(uintptr_t)a2,
            (mode_t)a3,
            0));
    case 269:
        return wrap_result((int64_t)faccessat(
            linux_to_darwin_dirfd((int)a1),
            (const char *)(uintptr_t)a2,
            (int)a3,
            0));
    case 280: {
        uint32_t lf = (uint32_t)a4;
        if ((lf & ~((uint32_t)LINUX_AT_SYMLINK_NOFOLLOW | (uint32_t)LINUX_AT_EMPTY_PATH)) != 0u) return -22;
        struct timespec ts[2];
        const struct timespec *ts_ptr = NULL;
        if (a3 != 0) {
            translate_linux_timespecs((const uint8_t *)(uintptr_t)a3, ts);
            ts_ptr = ts;
        }
        const char *path = (const char *)(uintptr_t)a2;
        if ((lf & (uint32_t)LINUX_AT_EMPTY_PATH) && (path == NULL || path[0] == '\0')) {
            return wrap_result((int64_t)futimens((int)a1, ts_ptr));
        }
        int flags = (lf & (uint32_t)LINUX_AT_SYMLINK_NOFOLLOW) ? AT_SYMLINK_NOFOLLOW : 0;
        return wrap_result((int64_t)utimensat(linux_to_darwin_dirfd((int)a1), path, ts_ptr, flags));
    }
    case 292: {
        if ((int)a1 == (int)a2) return -22;
        if (((uint32_t)a3 & ~LINUX_O_CLOEXEC) != 0u) return -22;
        if (dup2((int)a1, (int)a2) < 0) return -(int64_t)darwin_to_linux_errno(errno);
        if ((uint32_t)a3 & LINUX_O_CLOEXEC) {
            if (fcntl((int)a2, F_SETFD, FD_CLOEXEC) < 0) {
                int saved = errno;
                close((int)a2);
                return -(int64_t)darwin_to_linux_errno(saved);
            }
        }
        return (int64_t)(int)a2;
    }
    case 293: {
        uint32_t lf = (uint32_t)a2;
        if ((lf & ~(LINUX_O_CLOEXEC | LINUX_O_NONBLOCK)) != 0u) return -22;
        if (a1 == 0) return -14;
        int fds[2];
        if (pipe(fds) < 0) return -(int64_t)darwin_to_linux_errno(errno);
        for (int i = 0; i < 2; i++) {
            if ((lf & LINUX_O_CLOEXEC) && fcntl(fds[i], F_SETFD, FD_CLOEXEC) < 0) {
                int saved = errno;
                close(fds[0]);
                close(fds[1]);
                return -(int64_t)darwin_to_linux_errno(saved);
            }
            if (lf & LINUX_O_NONBLOCK) {
                int cur = fcntl(fds[i], F_GETFL);
                if (cur < 0 || fcntl(fds[i], F_SETFL, cur | O_NONBLOCK) < 0) {
                    int saved = errno;
                    close(fds[0]);
                    close(fds[1]);
                    return -(int64_t)darwin_to_linux_errno(saved);
                }
            }
        }
        memcpy((void *)(uintptr_t)a1, fds, sizeof(fds));
        return 0;
    }
    case 316:
        if (a5 != 0) return -38;
        return wrap_result((int64_t)renameat(
            linux_to_darwin_dirfd((int)a1),
            (const char *)(uintptr_t)a2,
            linux_to_darwin_dirfd((int)a3),
            (const char *)(uintptr_t)a4));
    case 318:
        if (a2 > (uint64_t)INT64_MAX) return -22;
        arc4random_buf((void *)(uintptr_t)a1, (size_t)a2);
        return (int64_t)a2;
    case 328:
        if ((int64_t)a4 == -1 && a5 == 0 && a6 == 0) {
            return wrap_result((int64_t)writev((int)a1, (const struct iovec *)(uintptr_t)a2, (int)a3));
        }
        return -38;
    case 332: {
        uint32_t lf = (uint32_t)a3;
        if ((lf & ~((uint32_t)LINUX_AT_SYMLINK_NOFOLLOW | (uint32_t)LINUX_AT_EMPTY_PATH)) != 0u) return -22;
        if (a5 == 0) return -14;
        const char *path = (const char *)(uintptr_t)a2;
        int rc;
        if ((lf & (uint32_t)LINUX_AT_EMPTY_PATH) && (path == NULL || path[0] == '\0')) {
            rc = fstat((int)a1, &st);
        } else {
            int flags = (lf & (uint32_t)LINUX_AT_SYMLINK_NOFOLLOW) ? AT_SYMLINK_NOFOLLOW : 0;
            rc = fstatat(linux_to_darwin_dirfd((int)a1), path, &st, flags);
        }
        if (rc < 0) {
            return -(int64_t)darwin_to_linux_errno(errno);
        }
        fill_linux_statx((uint8_t *)(uintptr_t)a5, &st);
        return 0;
    }
    default:
        return -38;
    }
}

static uint64_t rd_u16(const uint8_t *p) {
    uint16_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static uint32_t rd_u32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static uint64_t rd_u64(const uint8_t *p) {
    uint64_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static uint8_t *build_inputs(int argc, char **argv, char **envp, uint64_t out_bounds[6]) {
    size_t envc = 0;
    if (envp != NULL) {
        while (envp[envc] != NULL) envc++;
    }
    size_t ptr_count = (size_t)argc + 1 + envc + 1;
    size_t ptr_bytes = ptr_count * sizeof(uint64_t);
    size_t arg_bytes = 0;
    for (int i = 0; i < argc; i++) arg_bytes += strlen(argv[i]) + 1;
    size_t env_bytes = 0;
    for (size_t i = 0; i < envc; i++) env_bytes += strlen(envp[i]) + 1;

    size_t total = ptr_bytes + arg_bytes + env_bytes;
    uint8_t *block = (uint8_t *)malloc(total == 0 ? 1 : total);
    if (block == NULL) {
        fprintf(stderr, "rattle-darwin: out of memory copying argv/envp\n");
        exit(1);
    }

    uint64_t *ptrs = (uint64_t *)(uintptr_t)block;
    uint8_t *cursor = block + ptr_bytes;
    uint8_t *arg_start = cursor;
    for (int i = 0; i < argc; i++) {
        size_t len = strlen(argv[i]) + 1;
        memcpy(cursor, argv[i], len);
        ptrs[i] = (uint64_t)(uintptr_t)cursor;
        cursor += len;
    }
    ptrs[argc] = 0;

    uint8_t *env_start = cursor;
    for (size_t i = 0; i < envc; i++) {
        size_t len = strlen(envp[i]) + 1;
        memcpy(cursor, envp[i], len);
        ptrs[(size_t)argc + 1 + i] = (uint64_t)(uintptr_t)cursor;
        cursor += len;
    }
    ptrs[(size_t)argc + 1 + envc] = 0;

    out_bounds[0] = (uint64_t)(uintptr_t)arg_start;
    out_bounds[1] = (uint64_t)(uintptr_t)env_start;
    out_bounds[2] = (uint64_t)(uintptr_t)cursor;
    out_bounds[3] = (uint64_t)(uintptr_t)ptrs;
    out_bounds[4] = (uint64_t)(uintptr_t)(ptrs + argc + 1);
    out_bounds[5] = (uint64_t)(uintptr_t)(ptrs + ptr_count);
    return block;
}

typedef uint8_t (*RattleEntry)(
    const RattleDarwinHost *host,
    uint64_t stack_low,
    const uint64_t *bounds,
    uint64_t stack_size);

int main(int argc, char **argv, char **envp) {
    unsigned long img_size = 0;
    const uint8_t *img = getsectiondata(&_mh_execute_header, "__RATTLE", "__image", &img_size);
    if (img == NULL || img_size < 64) {
        fprintf(stderr, "rattle-darwin: missing __RATTLE,__image section\n");
        return 127;
    }
    if (memcmp(img, "\x7f" "ELF\x02\x01", 6) != 0) {
        fprintf(stderr, "rattle-darwin: embedded image is not ELF64 LE\n");
        return 127;
    }

    uint64_t entry_off = rd_u64(img + 24);
    uint64_t phoff = rd_u64(img + 32);
    uint64_t phentsize = rd_u16(img + 54);
    uint64_t phnum = rd_u16(img + 56);
    if (phentsize < 56 || phoff > img_size || phnum > (img_size - phoff) / phentsize) {
        fprintf(stderr, "rattle-darwin: invalid ELF program headers\n");
        return 127;
    }

    uint64_t span = 0;
    int entry_exec = 0;
    for (uint64_t i = 0; i < phnum; i++) {
        const uint8_t *ph = img + phoff + i * phentsize;
        if (rd_u32(ph) != ELF_PT_LOAD) continue;
        uint32_t flags = rd_u32(ph + 4);
        uint64_t offset = rd_u64(ph + 8);
        uint64_t vaddr = rd_u64(ph + 16);
        uint64_t filesz = rd_u64(ph + 32);
        uint64_t memsz = rd_u64(ph + 40);
        if (filesz > memsz || offset > img_size || filesz > img_size - offset || vaddr > UINT64_MAX - memsz) {
            fprintf(stderr, "rattle-darwin: invalid PT_LOAD segment\n");
            return 127;
        }
        uint64_t seg_end = vaddr + memsz;
        if ((flags & ELF_PF_X) && entry_off >= vaddr && entry_off < seg_end) {
            entry_exec = 1;
        }
        if (seg_end > span) span = seg_end;
    }
    span = round_up_page(span);
    if (span == 0 || entry_off >= span || !entry_exec) {
        fprintf(stderr, "rattle-darwin: invalid image extent or entry\n");
        return 127;
    }

    uint8_t *base = (uint8_t *)mmap(NULL, (size_t)span, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (base == MAP_FAILED) {
        perror("rattle-darwin: mmap");
        return 127;
    }

    for (uint64_t i = 0; i < phnum; i++) {
        const uint8_t *ph = img + phoff + i * phentsize;
        if (rd_u32(ph) != ELF_PT_LOAD) continue;
        uint64_t offset = rd_u64(ph + 8);
        uint64_t vaddr = rd_u64(ph + 16);
        uint64_t filesz = rd_u64(ph + 32);
        if (filesz > 0) {
            memcpy(base + vaddr, img + offset, (size_t)filesz);
        }
    }

    for (uint64_t i = 0; i < phnum; i++) {
        const uint8_t *ph = img + phoff + i * phentsize;
        if (rd_u32(ph) != ELF_PT_LOAD) continue;
        uint32_t flags = rd_u32(ph + 4);
        uint64_t vaddr = rd_u64(ph + 16);
        uint64_t memsz = rd_u64(ph + 40);
        if (memsz == 0) continue;
        uint64_t prot_start = vaddr & ~(PAGE_BYTES - 1ull);
        uint64_t prot_end = round_up_page(vaddr + memsz);
        int prot = 0;
        if (flags & ELF_PF_R) prot |= PROT_READ;
        if (flags & ELF_PF_W) prot |= PROT_WRITE;
        if (flags & ELF_PF_X) prot |= PROT_EXEC;
        if (prot_end > prot_start && mprotect(base + prot_start, (size_t)(prot_end - prot_start), prot) != 0) {
            perror("rattle-darwin: mprotect");
            return 127;
        }
    }

    signal(SIGPIPE, SIG_IGN);

    uint64_t bounds[6];
    uint8_t *input_block = build_inputs(argc, argv, envp, bounds);

    pthread_t self = pthread_self();
    uint64_t stack_top = (uint64_t)(uintptr_t)pthread_get_stackaddr_np(self);
    uint64_t stack_size = (uint64_t)pthread_get_stacksize_np(self);
    if (stack_size <= C_STACK_MARGIN + RATTLE_STACK_RESERVE + PAGE_BYTES) {
        fprintf(stderr, "rattle-darwin: stack too small\n");
        return 127;
    }
    g_default_stack_size = stack_size;
    uint64_t stack_low = stack_top - stack_size + C_STACK_MARGIN;

    static const RattleDarwinHost host = {
        .map_pages = host_map_pages,
        .unmap_pages = host_unmap_pages,
        .remap_pages = host_remap_pages,
        .wait = host_wait,
        .wake = host_wake,
        .spawn = host_spawn,
        .report = host_report,
        .syscall = host_syscall,
        .shims = rattle_darwin_shims,
        .shim_count = rattle_darwin_shim_count,
    };

    RattleEntry entry = (RattleEntry)(uintptr_t)(base + entry_off);
    uint8_t status = entry(&host, stack_low, bounds, stack_size);
    free(input_block);
    return (int)status;
}
