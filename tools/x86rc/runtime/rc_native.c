/* rc_native.c - the native back-end of the recompiled game. It maps the guest image at its link addresses, runs the
 * guest on a large C stack of its own on the main thread (GLFW needs it) and hands the game's raw `syscall`
 * instruction to the kernel. */
#define _GNU_SOURCE
#include "rc.h"
#include "rc_layout.h"

#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

#ifndef MAP_FIXED_NOREPLACE
#define MAP_FIXED_NOREPLACE 0x100000
#endif
#ifndef MAP_STACK
#define MAP_STACK 0x20000
#endif

#define MAIN_STACK_SIZE (512u << 20)          /* the C stack the guest main runs on: generated frames are large */
#define THREAD_STACK_SIZE (256u << 20)        /* the C stack of a guest thread */
#define GUEST_THREAD_STACK_SIZE (8u << 20)    /* the guest stack of a guest thread */

_Noreturn void rc_fatal(const char *msg)
{
    fprintf(stderr, "%s\n", msg);
    abort();
}

int64_t rc_syscall(int64_t nr, int64_t a1, int64_t a2, int64_t a3, int64_t a4, int64_t a5, int64_t a6)
{
    int64_t ret;
    register int64_t r10 __asm__("r10") = a4;
    register int64_t r8 __asm__("r8") = a5;
    register int64_t r9 __asm__("r9") = a6;
    __asm__ volatile("syscall"
                     : "=a"(ret)
                     : "0"(nr), "D"(a1), "S"(a2), "d"(a3), "r"(r10), "r"(r8), "r"(r9)
                     : "rcx", "r11", "memory");
    return ret;
}

uint64_t rc_rdtsc(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

void rc_after_poll(void)
{
    rc_cb_drain();
}

void rc_after_swap(void)
{
}

/* A mapping of `size` bytes anywhere, lazily committed, with a guard page below it. */
static void *map_stack(size_t size, const char *what)
{
    void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE | MAP_STACK, -1, 0);
    if (p == MAP_FAILED) {
        char msg[96];
        snprintf(msg, sizeof msg, "x86rc: cannot map the %s: %s", what, strerror(errno));
        rc_fatal(msg);
    }
    mprotect(p, (size_t)sysconf(_SC_PAGESIZE), PROT_NONE);
    return p;
}

/* The guest image, from the lowest section to the end of the guest stack, at the addresses it was linked for. */
static void map_guest(void)
{
    void *want = (void *)(uintptr_t)RC_IMAGE_LO;
    size_t len = (size_t)(RC_GUEST_END - RC_IMAGE_LO);
    void *got = mmap(want, len, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE | MAP_NORESERVE, -1, 0);
    if (got == want)
        return;
    int err = EEXIST;       /* a kernel older than 4.17 ignores MAP_FIXED_NOREPLACE and may answer elsewhere */
    if (got == MAP_FAILED)
        err = errno;
    else
        munmap(got, len);
    char msg[160];
    snprintf(msg, sizeof msg, "x86rc: cannot map the guest image at %#llx..%#llx: %s",
             (unsigned long long)RC_IMAGE_LO, (unsigned long long)RC_GUEST_END, strerror(err));
    rc_fatal(msg);
}

static int g_argc;
static char **g_argv;
static char **g_envp;
static int g_exit;
static ucontext_t main_ctx, game_ctx;

static void game_main(void)
{
    g_exit = rc_start(g_argc, g_argv, g_envp);
}

/* RC_STATS=1: the high-water mark of the guest stack (it starts zeroed and grows down from RC_STACK_HI). */
static void print_stats(void)
{
    const unsigned char *p = (const unsigned char *)(uintptr_t)RC_STACK_LO;
    const unsigned char *hi = (const unsigned char *)(uintptr_t)RC_STACK_HI;
    while (p < hi && *p == 0)
        p++;
    printf("rc: guest stack used %llu bytes\n", (unsigned long long)(hi - p));
    fflush(stdout);
}

int main(int argc, char **argv, char **envp)
{
    map_guest();
    rc_image_load();
    g_argc = argc;
    g_argv = argv;
    g_envp = envp;
    void *stack = map_stack(MAIN_STACK_SIZE, "game stack");
    if (getcontext(&game_ctx))
        rc_fatal("x86rc: getcontext failed");
    game_ctx.uc_stack.ss_sp = stack;
    game_ctx.uc_stack.ss_size = MAIN_STACK_SIZE;
    game_ctx.uc_link = &main_ctx;
    makecontext(&game_ctx, game_main, 0);
    if (swapcontext(&main_ctx, &game_ctx))
        rc_fatal("x86rc: swapcontext failed");
    if (getenv("RC_STATS"))
        print_stats();
    return g_exit;
}

/* A guest thread: its own C stack (pthread attribute), its own RC_CPU (thread-local) and its own guest stack. */
struct guest_thread {
    uint64_t start;
    uint64_t arg;
};

static void *guest_thread_main(void *p)
{
    struct guest_thread t = *(struct guest_thread *)p;
    free(p);
    rc_cpu *const c = RC_CPU;
    memset(c, 0, sizeof *c);
    void *stack = map_stack(GUEST_THREAD_STACK_SIZE, "guest thread stack");
    c->r[RC_RSP] = (uint64_t)(uintptr_t)stack + GUEST_THREAD_STACK_SIZE;
    c->r[RC_RDI] = t.arg;
    rc_call_guest(t.start);
    void *ret = (void *)(uintptr_t)c->r[RC_RAX];
    munmap(stack, GUEST_THREAD_STACK_SIZE);
    return ret;
}

int rc_native_pthread_create(void *thr, void *attr, uint64_t start, void *arg)
{
    (void)attr;             /* the game passes NULL */
    struct guest_thread *t = malloc(sizeof *t);
    if (!t)
        return ENOMEM;
    t->start = start;
    t->arg = (uint64_t)(uintptr_t)arg;
    pthread_attr_t pa;
    pthread_attr_init(&pa);
    pthread_attr_setstacksize(&pa, THREAD_STACK_SIZE);
    pthread_t tid;
    int err = pthread_create(&tid, &pa, guest_thread_main, t);
    pthread_attr_destroy(&pa);
    if (err) {
        free(t);
        return err;
    }
    rc_st64((uint64_t)(uintptr_t)thr, (uint64_t)tid);
    return 0;
}
