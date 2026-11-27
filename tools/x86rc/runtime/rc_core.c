/* rc_core.c - the x86rc runtime core, shared by both back-ends: the guest image, host-to-guest calls, program entry and
 * the fatal reports of the generated code. rc_layout.h is generated next to the translated code (-I build/rc/gen). */
#include "rc.h"
#include "rc_layout.h"

#include <stdio.h>
#include <stdlib.h>

RC_TLS rc_cpu rc_cpu_tls;

void rc_image_load(void)
{
    for (unsigned i = 0; i < rc_nsections; i++)
        memcpy((void *)(uintptr_t)rc_sections[i].addr, rc_sections[i].data, (size_t)rc_sections[i].size);
}

void rc_call_guest(uint64_t target)
{
    rc_cpu *const c = RC_CPU;
    /* below the red zone, 16-byte aligned like the stack just before a `call`, then the return address slot */
    uint64_t sp = ((c->r[RC_RSP] - 128) & ~(uint64_t)15) - 8;
    rc_st64(sp, RC_SENTINEL);
    c->r[RC_RSP] = sp;
    rc_run(target);
    if (c->ret != RC_SENTINEL)
        rc_bad_ret(target, RC_SENTINEL, c->ret);
}

int rc_start(int argc, char **argv, char **envp)
{
    rc_cpu *const c = RC_CPU;
    int envc = 0;
    while (envp && envp[envc])
        envc++;
    /* the guest reads 8-byte pointers; the host's are 4 bytes wide on wasm32 */
    uint64_t *gargv = malloc((size_t)(argc + 1) * sizeof *gargv);
    uint64_t *genvp = malloc((size_t)(envc + 1) * sizeof *genvp);
    if (!gargv || !genvp)
        rc_fatal("x86rc: out of memory building the guest argv");
    for (int i = 0; i < argc; i++)
        gargv[i] = (uint64_t)(uintptr_t)argv[i];
    gargv[argc] = 0;
    for (int i = 0; i < envc; i++)
        genvp[i] = (uint64_t)(uintptr_t)envp[i];
    genvp[envc] = 0;

    memset(c, 0, sizeof *c);
    c->r[RC_RSP] = RC_STACK_HI;
    c->r[RC_RDI] = (uint32_t)argc;
    c->r[RC_RSI] = (uint64_t)(uintptr_t)gargv;
    c->r[RC_RDX] = (uint64_t)(uintptr_t)genvp;
    rc_call_guest(RC_MAIN);
    int code = (int)(uint32_t)c->r[RC_RAX];
    free(gargv);
    free(genvp);
    return code;
}

_Noreturn void rc_bad_ret(uint64_t site, uint64_t want, uint64_t got)
{
    char msg[160];
    snprintf(msg, sizeof msg, "x86rc: bad return at %#llx: expected %#llx, got %#llx",
             (unsigned long long)site, (unsigned long long)want, (unsigned long long)got);
    rc_fatal(msg);
}

_Noreturn void rc_bad_target(uint64_t addr)
{
    char msg[96];
    snprintf(msg, sizeof msg, "x86rc: no code at %#llx", (unsigned long long)addr);
    rc_fatal(msg);
}

_Noreturn void rc_bad_target_ny(uint64_t addr)
{
    char msg[128];
    snprintf(msg, sizeof msg, "x86rc: no non-yielding code at %#llx (yield analysis missed a path)",
             (unsigned long long)addr);
    rc_fatal(msg);
}

_Noreturn void rc_fault(uint64_t addr, const char *what)
{
    char msg[160];
    snprintf(msg, sizeof msg, "x86rc: %s at %#llx", what, (unsigned long long)addr);
    rc_fatal(msg);
}

void rc_trace(uint64_t entry)
{
    fprintf(stderr, "rc: %#llx\n", (unsigned long long)entry);
}
