/* rc_callbacks.c - the GLFW callbacks of the guest (key, char, scroll, mouse button).
 *
 * The library is handed host trampolines (rc_cb_host). A trampoline only queues the event; rc_cb_drain, run by
 * rc_after_poll inside the glfwPollEvents bridge, calls the guest function for each queued event. Native GLFW also
 * calls its callbacks from inside glfwPollEvents, while Emscripten's GLFW calls them from browser events at a moment
 * the game sleeps and no guest code may run: one queue, drained at the poll, serves both back-ends. */
#include "rc.h"

#include <stdio.h>

#define RING_SIZE 256       /* events held between two polls; a power of two */
#define DRAIN_LIMIT 1024    /* events one rc_cb_drain call delivers */

typedef struct {
    int kind;               /* RC_CB_* */
    void *window;
    int i[4];               /* key: key scancode action mods; char: codepoint; mouse: button action mods */
    double d[2];            /* scroll: x y offsets */
} rc_event;

static rc_event ring[RING_SIZE];
static unsigned ring_head, ring_len;
static int ring_warned;
static uint64_t guest_fn[RC_CB_COUNT];
static void *guest_window[RC_CB_COUNT];

static void push(const rc_event *e)
{
    if (ring_len == RING_SIZE) {
        if (!ring_warned) {
            ring_warned = 1;
            fputs("x86rc: GLFW event queue is full, dropping events\n", stderr);
        }
        return;
    }
    ring[(ring_head + ring_len) & (RING_SIZE - 1)] = *e;
    ring_len++;
}

static void tramp_key(void *w, int key, int scancode, int action, int mods)
{
    rc_event e = {.kind = RC_CB_KEY, .window = w, .i = {key, scancode, action, mods}};
    push(&e);
}

static void tramp_char(void *w, unsigned codepoint)
{
    rc_event e = {.kind = RC_CB_CHAR, .window = w, .i = {(int)codepoint}};
    push(&e);
}

static void tramp_scroll(void *w, double dx, double dy)
{
    rc_event e = {.kind = RC_CB_SCROLL, .window = w, .d = {dx, dy}};
    push(&e);
}

static void tramp_mouse(void *w, int button, int action, int mods)
{
    rc_event e = {.kind = RC_CB_MOUSE, .window = w, .i = {button, action, mods}};
    push(&e);
}

uint64_t rc_cb_set(int kind, void *window, uint64_t guest_fn_addr)
{
    if ((unsigned)kind >= RC_CB_COUNT)
        rc_fatal("x86rc: unknown callback kind");
    uint64_t prev = guest_fn[kind];
    guest_fn[kind] = guest_fn_addr;
    guest_window[kind] = window;
    return prev;
}

void *rc_cb_host(int kind)
{
    if ((unsigned)kind >= RC_CB_COUNT || !guest_fn[kind])
        return NULL;
    switch (kind) {
    case RC_CB_KEY: return (void *)(uintptr_t)tramp_key;
    case RC_CB_CHAR: return (void *)(uintptr_t)tramp_char;
    case RC_CB_SCROLL: return (void *)(uintptr_t)tramp_scroll;
    default: return (void *)(uintptr_t)tramp_mouse;
    }
}

void rc_cb_push_key(int key, int scancode, int action, int mods)
{
    tramp_key(guest_window[RC_CB_KEY], key, scancode, action, mods);
}

/* Call the guest function of one event: System V arguments in RC_CPU, 32-bit values zero-extended. */
static void deliver(rc_cpu *c, const rc_event *e, uint64_t fn)
{
    c->r[RC_RDI] = (uint64_t)(uintptr_t)e->window;
    switch (e->kind) {
    case RC_CB_KEY:
        c->r[RC_RSI] = (uint32_t)e->i[0];
        c->r[RC_RDX] = (uint32_t)e->i[1];
        c->r[RC_RCX] = (uint32_t)e->i[2];
        c->r[RC_R8] = (uint32_t)e->i[3];
        break;
    case RC_CB_CHAR:
        c->r[RC_RSI] = (uint32_t)e->i[0];
        break;
    case RC_CB_SCROLL:
        c->x[0][0] = rc_bits64(e->d[0]);
        c->x[0][1] = 0;
        c->x[1][0] = rc_bits64(e->d[1]);
        c->x[1][1] = 0;
        break;
    default: /* RC_CB_MOUSE */
        c->r[RC_RSI] = (uint32_t)e->i[0];
        c->r[RC_RDX] = (uint32_t)e->i[1];
        c->r[RC_RCX] = (uint32_t)e->i[2];
        break;
    }
    rc_call_guest(fn);
}

void rc_cb_drain(void)
{
    static int draining;
    if (!ring_len || draining)  /* nothing queued; or a callback that polls again: the loop below delivers the rest */
        return;
    draining = 1;
    rc_cpu *const c = RC_CPU;
    const rc_cpu saved = *c;
    for (unsigned n = 0; ring_len && n < DRAIN_LIMIT; n++) {
        rc_event e = ring[ring_head];
        ring_head = (ring_head + 1) & (RING_SIZE - 1);
        ring_len--;
        uint64_t fn = guest_fn[e.kind];
        if (!fn)
            continue;
        deliver(c, &e, fn);
        *c = saved;
    }
    draining = 0;
}
