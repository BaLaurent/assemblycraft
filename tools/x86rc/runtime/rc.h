/* rc.h - the x86rc runtime contract. Generated code (build/rc/gen), the runtime (tools/x86rc/runtime) and both
 * back-ends (native: rc_native.c, web: web/) include it. Changed only by the orchestrator. */
#ifndef RC_H
#define RC_H
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef RC_WEB
#define RC_TLS
#else
#define RC_TLS _Thread_local
#endif

enum { RC_RAX, RC_RCX, RC_RDX, RC_RBX, RC_RSP, RC_RBP, RC_RSI, RC_RDI,
       RC_R8, RC_R9, RC_R10, RC_R11, RC_R12, RC_R13, RC_R14, RC_R15 };

typedef struct rc_cpu {
    uint64_t r[16];        /* GPRs in RC_RAX.. order */
    uint64_t x[16][2];     /* xmm n: [n][0] bits 0..63, [n][1] bits 64..127 */
    uint8_t cf, pf, zf, sf, of;
    double st[8];          /* x87 registers as doubles; ST(i) = st[(ftop + i) & 7] */
    uint32_t ftop;
    uint64_t ret;          /* the address popped by the last `ret` executed */
} rc_cpu;

extern RC_TLS rc_cpu rc_cpu_tls;
#define RC_CPU (&rc_cpu_tls)

#define RC_SENTINEL 0x5e5e5e5e5e5e5e50ull   /* return address pushed by host-to-guest calls */

static inline uint8_t  rc_ld8 (uint64_t a) { uint8_t  v; memcpy(&v, (const void *)(uintptr_t)a, 1); return v; }
static inline uint16_t rc_ld16(uint64_t a) { uint16_t v; memcpy(&v, (const void *)(uintptr_t)a, 2); return v; }
static inline uint32_t rc_ld32(uint64_t a) { uint32_t v; memcpy(&v, (const void *)(uintptr_t)a, 4); return v; }
static inline uint64_t rc_ld64(uint64_t a) { uint64_t v; memcpy(&v, (const void *)(uintptr_t)a, 8); return v; }
static inline void rc_st8 (uint64_t a, uint8_t  v) { memcpy((void *)(uintptr_t)a, &v, 1); }
static inline void rc_st16(uint64_t a, uint16_t v) { memcpy((void *)(uintptr_t)a, &v, 2); }
static inline void rc_st32(uint64_t a, uint32_t v) { memcpy((void *)(uintptr_t)a, &v, 4); }
static inline void rc_st64(uint64_t a, uint64_t v) { memcpy((void *)(uintptr_t)a, &v, 8); }
static inline float    rc_f32(uint64_t bits) { uint32_t b = (uint32_t)bits; float f; memcpy(&f, &b, 4); return f; }
static inline double   rc_f64(uint64_t bits) { double d; memcpy(&d, &bits, 8); return d; }
static inline uint32_t rc_bits32(float f)  { uint32_t b; memcpy(&b, &f, 4); return b; }
static inline uint64_t rc_bits64(double d) { uint64_t b; memcpy(&b, &d, 8); return b; }

/* dispatch.c (generated): run the region entry at addr; 0 = it executed `ret`, else the address to continue at */
uint64_t rc_dispatch(uint64_t addr);
uint64_t rc_dispatch_ny(uint64_t addr);       /* only entries of non-yielding regions */
static inline void rc_run(uint64_t n)    { while (n) n = rc_dispatch(n); }
static inline void rc_run_ny(uint64_t n) { while (n) n = rc_dispatch_ny(n); }

/* image.c (generated) */
typedef struct { uint64_t addr; uint64_t size; const unsigned char *data; } rc_section;
extern const rc_section rc_sections[];
extern const unsigned rc_nsections;

/* rc_core.c */
void rc_image_load(void);                       /* copy rc_sections to their addresses (memory must exist) */
int rc_start(int argc, char **argv, char **envp);   /* run guest main on the guest stack; its exit code */
void rc_call_guest(uint64_t target);            /* host->guest call: argument registers already set in RC_CPU */
_Noreturn void rc_bad_ret(uint64_t site, uint64_t want, uint64_t got);
_Noreturn void rc_bad_target(uint64_t addr);
_Noreturn void rc_bad_target_ny(uint64_t addr);
_Noreturn void rc_fault(uint64_t addr, const char *what);  /* guest fault, e.g. "divide error" */
void rc_trace(uint64_t entry);
#ifdef RC_TRACE
#define RC_TRACE_ENTRY(e) rc_trace(e)
#else
#define RC_TRACE_ENTRY(e) ((void)0)
#endif

/* rc_callbacks.c: GLFW callbacks are queued by host trampolines and delivered by rc_cb_drain() */
enum { RC_CB_KEY, RC_CB_CHAR, RC_CB_SCROLL, RC_CB_MOUSE, RC_CB_COUNT };
uint64_t rc_cb_set(int kind, void *window, uint64_t guest_fn);  /* returns the previous guest function */
void *rc_cb_host(int kind);                      /* trampoline to hand to GLFW; NULL while guest_fn is 0 */
void rc_cb_push_key(int key, int scancode, int action, int mods);  /* queue a key event (web: Esc injection) */
void rc_cb_drain(void);

/* back-end (rc_native.c or web/) */
_Noreturn void rc_fatal(const char *msg);
int64_t rc_syscall(int64_t nr, int64_t a1, int64_t a2, int64_t a3, int64_t a4, int64_t a5, int64_t a6);
uint64_t rc_rdtsc(void);                         /* monotonic nanoseconds */
void rc_after_poll(void);
void rc_after_swap(void);

#include "rc_ops.h"   /* instruction helpers (S3) */
#endif
