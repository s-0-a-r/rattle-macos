// Copyright 2026 s0ar
// SPDX-License-Identifier: Apache-2.0

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

#define main darwin_host_main
#include "darwin_host.c"
#undef main

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    assert(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)ts.tv_nsec / 1000000ull;
}

static void make_temp_dir(char out[64]) {
    strcpy(out, "/tmp/rattle-darwin-test-XXXXXX");
    assert(mkdtemp(out) != NULL);
}

static void test_errno_mapping(void) {
    assert(darwin_to_linux_errno(EAGAIN) == 11);
    assert(darwin_to_linux_errno(EDEADLK) == 35);
    assert(darwin_to_linux_errno(ENOLCK) == 37);
    assert(darwin_to_linux_errno(ENOSYS) == 38);
    assert(darwin_to_linux_errno(ENOMSG) == 42);
    assert(darwin_to_linux_errno(EIDRM) == 43);
    assert(darwin_to_linux_errno(EPROTO) == 71);
    assert(darwin_to_linux_errno(EBADMSG) == 74);
    assert(darwin_to_linux_errno(EOVERFLOW) == 75);
    assert(darwin_to_linux_errno(EILSEQ) == 84);
    assert(darwin_to_linux_errno(ENOTSOCK) == 88);
    assert(darwin_to_linux_errno(EDESTADDRREQ) == 89);
    assert(darwin_to_linux_errno(EMSGSIZE) == 90);
    assert(darwin_to_linux_errno(EPROTOTYPE) == 91);
    assert(darwin_to_linux_errno(ENOPROTOOPT) == 92);
    assert(darwin_to_linux_errno(EPROTONOSUPPORT) == 93);
    assert(darwin_to_linux_errno(ENOTSUP) == 95);
    assert(darwin_to_linux_errno(EOPNOTSUPP) == 95);
    assert(darwin_to_linux_errno(ENETRESET) == 102);
    assert(darwin_to_linux_errno(EHOSTDOWN) == 112);
}

static void test_open_flags(void) {
    int df = 0;
    assert(linux_to_darwin_open_flags(0x80100u, &df) == 0);
    assert((df & (O_NOCTTY | O_CLOEXEC)) == (O_NOCTTY | O_CLOEXEC));

    assert(linux_to_darwin_open_flags(0x80341u, &df) == 0);
    assert((df & (O_WRONLY | O_CREAT | O_TRUNC | O_NOCTTY | O_CLOEXEC)) ==
           (O_WRONLY | O_CREAT | O_TRUNC | O_NOCTTY | O_CLOEXEC));

    assert(linux_to_darwin_open_flags(04010000u, &df) == 0);
    assert((df & O_SYNC) == O_SYNC);

    assert(linux_to_darwin_open_flags(00010000u, &df) == 0);
    assert((df & O_DSYNC) == O_DSYNC);

    assert(linux_to_darwin_open_flags(00100000u, &df) == 0);

    assert(linux_to_darwin_open_flags(020200000u, &df) == -22);
    assert(linux_to_darwin_open_flags(00040000u, &df) == -22);
    assert(linux_to_darwin_open_flags(00020000u, &df) == -22);
    assert(linux_to_darwin_open_flags(3u, &df) == -22);
}

static void test_memory_and_wait(void) {
    assert(host_remap_pages(NULL, 4096, 8192) == 0);

    uint64_t addr = host_map_pages(4096);
    assert(addr != 0);
    uint8_t *p = (uint8_t *)(uintptr_t)addr;
    p[0] = 0x5a;
    p[4095] = 0xa5;

    assert(host_remap_pages(p, 0, 8192) == 0);
    assert(host_remap_pages(p, 4096, 2048) == 0);
    assert(host_remap_pages(p, 4096, 0) == 0);
    assert(p[0] == 0x5a && p[4095] == 0xa5);

    uint64_t grown = host_remap_pages(p, 4096, 8192);
    assert(grown != 0);
    uint8_t *g = (uint8_t *)(uintptr_t)grown;
    assert(g[0] == 0x5a && g[4095] == 0xa5);
    host_unmap_pages(g, 8192);

    uint32_t word = 1u;
    host_wake(&word, 0u);
    host_wait(&word, 0u, 1u, UINT64_MAX);
    host_wait(&word, 0u, 1u, UINT64_MAX - 10ull);

    uint64_t t0 = monotonic_ms();
    host_wait(&word, 1u, 1u, 1000ull);
    assert(monotonic_ms() - t0 < 200ull);
}

typedef struct SpawnProbe {
    const void *expected_desc;
    _Atomic uint32_t done;
    uint32_t saw_zero_tls;
    uint32_t saw_aligned_tls;
    uint32_t saw_valid_stack;
    uint32_t saw_desc_match;
} SpawnProbe;

static void mock_trampoline(
    const void *entry_descriptor,
    void *arg,
    uint64_t stack_low,
    void *tls_block) {
    SpawnProbe *probe = (SpawnProbe *)arg;
    uint8_t local_marker = 0;
    uint64_t sp = (uint64_t)(uintptr_t)&local_marker;
    probe->saw_desc_match = (entry_descriptor == probe->expected_desc);
    probe->saw_aligned_tls = (((uintptr_t)tls_block & (PAGE_BYTES - 1ull)) == 0);
    probe->saw_valid_stack = (sp > stack_low + RATTLE_STACK_RESERVE);
    uint32_t zero_ok = 1;
    const uint8_t *tb = (const uint8_t *)tls_block;
    for (size_t i = 0; i < 4096; i++) {
        if (tb[i] != 0) {
            zero_ok = 0;
            break;
        }
    }
    probe->saw_zero_tls = zero_ok;
    atomic_store_explicit(&probe->done, 1u, memory_order_release);
    host_wake((const uint32_t *)&probe->done, 2u);
}

static void test_spawn(void) {
    const uint8_t dummy_desc[16] = {0};
    assert(host_spawn(NULL, NULL, 0, 4096, mock_trampoline) == 0);
    assert(host_spawn(dummy_desc, NULL, 0, 4096, NULL) == 0);
    assert(host_spawn(dummy_desc, NULL, 0, 0, mock_trampoline) == 0);
    assert(host_spawn(dummy_desc, NULL, MAX_THREAD_STACK_BYTES + 1ull, 4096, mock_trampoline) == 0);

    SpawnProbe probe = {
        .expected_desc = dummy_desc,
        .done = 0,
        .saw_zero_tls = 0,
        .saw_aligned_tls = 0,
        .saw_valid_stack = 0,
        .saw_desc_match = 0,
    };
    assert(host_spawn(dummy_desc, &probe, 256ull * 1024ull, 4096, mock_trampoline) == 1);
    while (atomic_load_explicit(&probe.done, memory_order_acquire) == 0u) {
        host_wait((const uint32_t *)&probe.done, 0u, 1u, 100ull * 1000ull * 1000ull);
    }
    assert(probe.saw_desc_match == 1u);
    assert(probe.saw_aligned_tls == 1u);
    assert(probe.saw_zero_tls == 1u);
    assert(probe.saw_valid_stack == 1u);

    SpawnProbe default_probe = {
        .expected_desc = dummy_desc,
        .done = 0,
        .saw_zero_tls = 0,
        .saw_aligned_tls = 0,
        .saw_valid_stack = 0,
        .saw_desc_match = 0,
    };
    assert(host_spawn(dummy_desc, &default_probe, 0, 4096, mock_trampoline) == 1);
    while (atomic_load_explicit(&default_probe.done, memory_order_acquire) == 0u) {
        host_wait((const uint32_t *)&default_probe.done, 0u, 1u, 100ull * 1000ull * 1000ull);
    }
    assert(default_probe.saw_desc_match == 1u);
    assert(default_probe.saw_aligned_tls == 1u);
    assert(default_probe.saw_zero_tls == 1u);
    assert(default_probe.saw_valid_stack == 1u);
}

static void test_syscalls(void) {
    int fds[2];
    assert(host_syscall((uint64_t)(uintptr_t)fds, LINUX_O_CLOEXEC | LINUX_O_NONBLOCK, 0, 0, 0, 0, 293) == 0);
    assert(host_syscall((uint64_t)fds[0], LINUX_F_GETFD, 0, 0, 0, 0, 72) == FD_CLOEXEC);
    assert(host_syscall((uint64_t)fds[0], LINUX_F_SETFD, 0, 0, 0, 0, 72) == 0);
    assert(host_syscall((uint64_t)fds[0], LINUX_F_GETFD, 0, 0, 0, 0, 72) == 0);
    assert(host_syscall((uint64_t)fds[0], LINUX_F_SETFD, 2, 0, 0, 0, 72) == -22);
    int duped = (int)host_syscall((uint64_t)fds[0], LINUX_F_DUPFD, 0, 0, 0, 0, 72);
    assert(duped >= 0);
    int dup_cloexec = (int)host_syscall((uint64_t)fds[0], LINUX_F_DUPFD_CLOEXEC, 0, 0, 0, 0, 72);
    assert(dup_cloexec >= 0);
    assert(host_syscall((uint64_t)dup_cloexec, LINUX_F_GETFD, 0, 0, 0, 0, 72) == FD_CLOEXEC);
    close(dup_cloexec);
    assert(host_syscall((uint64_t)fds[0], (uint64_t)fds[0], 0, 0, 0, 0, 292) == -22);
    assert(host_syscall((uint64_t)fds[0], (uint64_t)duped, 0x100, 0, 0, 0, 292) == -22);
    assert(host_syscall((uint64_t)fds[0], (uint64_t)duped, LINUX_O_CLOEXEC, 0, 0, 0, 292) == duped);
    assert(host_syscall((uint64_t)duped, LINUX_F_GETFD, 0, 0, 0, 0, 72) == FD_CLOEXEC);
    assert(host_syscall((uint64_t)(uintptr_t)fds, 0x1, 0, 0, 0, 0, 293) == -22);

    const char msg[] = "ok";
    struct iovec iov = {.iov_base = (void *)msg, .iov_len = 2};
    assert(host_syscall((uint64_t)fds[1], (uint64_t)(uintptr_t)&iov, 1, UINT64_MAX, 0, 1, 328) == -38);
    assert(host_syscall((uint64_t)fds[1], (uint64_t)(uintptr_t)&iov, 1, 0, 0, 0, 328) == -38);
    assert(host_syscall((uint64_t)fds[1], (uint64_t)(uintptr_t)&iov, 1, UINT64_MAX, 0, 0, 328) == 2);
    char buf[4] = {0};
    assert(read(fds[0], buf, 2) == 2 && memcmp(buf, "ok", 2) == 0);
    close(duped);
    close(fds[0]);
    close(fds[1]);

    uint8_t stbuf[144];
    assert(host_syscall((uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)".", (uint64_t)(uintptr_t)stbuf, 0x200, 0, 0, 262) == -22);
    assert(host_syscall((uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)"/nonexistent", 0x100, 0, 0, 0, 263) == -22);
    assert(host_syscall((uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)".", 020200000u, 0600, 0, 0, 257) == -22);
    assert(host_syscall((uint64_t)(uintptr_t)".", 020200000u, 0600, 0, 0, 0, 2) == -22);
    assert(host_syscall(0, 64, 0, 0, 0, 0, 79) == -14);
    assert(host_syscall(0, (uint64_t)INT64_MAX + 1ull, 0, 0, 0, 0, 318) == -22);

    uint8_t mask[1024];
    assert(host_syscall(0, sizeof(mask), (uint64_t)(uintptr_t)mask, 0, 0, 0, 204) >= 1);
    int cpus = 0;
    for (size_t i = 0; i < sizeof(mask); i++) {
        for (int b = 0; b < 8; b++) {
            cpus += (mask[i] >> b) & 1;
        }
    }
    assert(cpus >= 1 && cpus == (int)sysconf(_SC_NPROCESSORS_ONLN));
    assert(host_syscall(0, 0, 0, 0, 0, 0, 186) > 0);

    char exe[PATH_MAX];
    assert(host_syscall((uint64_t)(uintptr_t)"/proc/self/exe", (uint64_t)(uintptr_t)exe, 0, 0, 0, 0, 89) == -22);
    int64_t elen = host_syscall((uint64_t)(uintptr_t)"/proc/self/exe", (uint64_t)(uintptr_t)exe, sizeof(exe) - 1, 0, 0, 0, 89);
    assert(elen > 0);
    exe[elen] = '\0';
    assert(access(exe, X_OK) == 0);

    char exe2[PATH_MAX];
    int64_t elen2 = host_syscall((uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)"/proc/self/exe", (uint64_t)(uintptr_t)exe2, sizeof(exe2) - 1, 0, 0, 267);
    assert(elen2 == elen && memcmp(exe, exe2, (size_t)elen) == 0);
}

static void test_fs_and_getdents64(void) {
    char dir[64];
    make_temp_dir(dir);

    char file_a[128], file_b[128], link_a[128], sym_a[128];
    snprintf(file_a, sizeof(file_a), "%s/alpha.txt", dir);
    snprintf(file_b, sizeof(file_b), "%s/beta.txt", dir);
    snprintf(link_a, sizeof(link_a), "%s/hard.txt", dir);
    snprintf(sym_a, sizeof(sym_a), "%s/sym.txt", dir);

    int fd = open(file_a, O_RDWR | O_CREAT | O_TRUNC, 0644);
    assert(fd >= 0);
    assert(write(fd, "hello world", 11) == 11);

    assert(host_syscall((uint64_t)fd, LOCK_EX, 0, 0, 0, 0, 73) == 0);
    assert(host_syscall((uint64_t)fd, LOCK_UN, 0, 0, 0, 0, 73) == 0);
    assert(host_syscall((uint64_t)fd, 0600, 0, 0, 0, 0, 91) == 0);
    assert(host_syscall((uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)file_a, 0640, strlen(file_a) + 1, 0, 0, 268) == 0);
    struct stat mode_st;
    assert(stat(file_a, &mode_st) == 0 && (mode_st.st_mode & 0777) == 0640);
    assert(host_syscall((uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)file_a, R_OK | W_OK, strlen(file_a) + 1, 0, 0, 269) == 0);

    uint8_t statx[256];
    assert(host_syscall((uint64_t)fd, (uint64_t)(uintptr_t)"", LINUX_AT_EMPTY_PATH, 0xfff, (uint64_t)(uintptr_t)statx, 0, 332) == 0);
    uint64_t sz = 0;
    uint32_t sx_mask = 0;
    memcpy(&sx_mask, statx, sizeof(sx_mask));
    memcpy(&sz, statx + 40, sizeof(sz));
    assert((sx_mask & 0x7ffu) == 0x7ffu);
    assert(sz == 11);
    assert(host_syscall((uint64_t)fd, (uint64_t)(uintptr_t)"", 0x2000, 0xfff, (uint64_t)(uintptr_t)statx, 0, 332) == -22);

    uint8_t times[32] = {0};
    int64_t omit = LINUX_UTIME_OMIT;
    int64_t mtime_sec = 1700000000;
    memcpy(times + 8, &omit, sizeof(omit));
    memcpy(times + 16, &mtime_sec, sizeof(mtime_sec));
    assert(host_syscall((uint64_t)fd, (uint64_t)(uintptr_t)"", (uint64_t)(uintptr_t)times, LINUX_AT_EMPTY_PATH, 0, 0, 280) == 0);
    struct stat st;
    assert(fstat(fd, &st) == 0);
    assert(st.st_mtimespec.tv_sec == 1700000000);
    close(fd);

    assert(host_syscall((uint64_t)(uintptr_t)file_a, 5, 0, 0, 0, 0, 76) == 0);
    assert(stat(file_a, &st) == 0 && st.st_size == 5);

    assert(host_syscall((uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)file_a, (uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)link_a, 0, 0, 265) == 0);
    assert(host_syscall((uint64_t)(uintptr_t)file_a, (uint64_t)(uintptr_t)sym_a, 0, 0, 0, 0, 88) == 0);
    char sym_at[128];
    snprintf(sym_at, sizeof(sym_at), "%s/symat.txt", dir);
    assert(host_syscall((uint64_t)(uintptr_t)file_a, (uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)sym_at, 0, 0, 0, 266) == 0);
    unlink(sym_at);

    char rbuf[PATH_MAX];
    int64_t rlen = host_syscall((uint64_t)(uintptr_t)sym_a, (uint64_t)(uintptr_t)rbuf, sizeof(rbuf) - 1, 0, 0, 0, 89);
    assert(rlen > 0);
    rbuf[rlen] = '\0';
    assert(strcmp(rbuf, file_a) == 0);

    assert(host_syscall((uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)sym_a, LINUX_AT_SYMLINK_NOFOLLOW, 0xfff, (uint64_t)(uintptr_t)statx, 0, 332) == 0);
    uint32_t sym_mode = 0;
    memcpy(&sym_mode, statx + 28, sizeof(sym_mode));
    assert((sym_mode & S_IFMT) == S_IFLNK);

    assert(host_syscall((uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)file_a, (uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)file_b, 1, 0, 316) == -38);
    assert(host_syscall((uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)file_a, (uint64_t)LINUX_AT_FDCWD, (uint64_t)(uintptr_t)file_b, 0, 0, 316) == 0);

    unlink(file_b);
    unlink(link_a);
    unlink(sym_a);

    for (int i = 0; i < 160; i++) {
        char path[128];
        snprintf(path, sizeof(path), "%s/e_%03d", dir, i);
        int efd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        assert(efd >= 0);
        close(efd);
    }

    int dfd = open(dir, O_RDONLY | O_DIRECTORY);
    assert(dfd >= 0);
    uint8_t tiny[8];
    assert(host_syscall((uint64_t)dfd, (uint64_t)(uintptr_t)tiny, sizeof(tiny), 0, 0, 0, 217) == -22);
    uint8_t dbuf[512];
    int total = 0;
    int batches = 0;
    for (;;) {
        int64_t n = host_syscall((uint64_t)dfd, (uint64_t)(uintptr_t)dbuf, sizeof(dbuf), 0, 0, 0, 217);
        assert(n >= 0);
        if (n == 0) break;
        batches++;
        size_t off = 0;
        while (off < (size_t)n) {
            uint64_t ino = 0;
            uint16_t reclen = 0;
            memcpy(&ino, dbuf + off, sizeof(ino));
            memcpy(&reclen, dbuf + off + 16, sizeof(reclen));
            assert(ino != 0 && reclen >= 24 && off + reclen <= (size_t)n);
            const char *name = (const char *)(dbuf + off + 19);
            assert(strnlen(name, reclen - 19) < reclen - 19);
            total++;
            off += reclen;
        }
    }
    close(dfd);
    assert(batches > 1);
    assert(total == 162);

    for (int i = 0; i < 160; i++) {
        char path[128];
        snprintf(path, sizeof(path), "%s/e_%03d", dir, i);
        unlink(path);
    }
    rmdir(dir);
}

int main(void) {
    assert(offsetof(RattleDarwinHost, shims) == 64);
    assert(offsetof(RattleDarwinHost, shim_count) == 72);
    assert(C_STACK_MARGIN >= 256ull * 1024ull);
    test_errno_mapping();
    test_open_flags();
    test_memory_and_wait();
    test_spawn();
    test_syscalls();
    test_fs_and_getdents64();
    printf("test_darwin_host: all assertions passed\n");
    return 0;
}
