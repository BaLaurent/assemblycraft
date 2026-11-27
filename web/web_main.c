/* web_main.c - entry point and frame pacing of the web build.
 *
 * Guest memory keeps the addresses of the native program (rc_layout.h), so before anything runs this file
 * proves that Emscripten's own memory (stack, heap, static data) lies above RC_GUEST_END. The game loops on
 * glfwPollEvents/glfwSwapBuffers; both end in a hook here that yields one animation frame to the browser
 * (ASYNCIFY), which is the only thing that lets the page paint and receive input. */
#include <emscripten.h>
#include <emscripten/html5.h>
#include <emscripten/stack.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include "rc.h"
#include "rc_layout.h"

extern unsigned char __heap_base;
static int layout_probe;

/* ---- the page ------------------------------------------------------------------------------------- */
EM_JS_DEPS(web_main_deps, "$stringToNewUTF8,$UTF8ToString");


EM_JS(void, web_page_fatal, (const char *msg), { window.acFatal(UTF8ToString(msg)); });
EM_JS(int, web_arg_count, (void), { return new URLSearchParams(window.location.search).getAll('arg').length; });
EM_JS(char *, web_arg_get, (int i), { return stringToNewUTF8(new URLSearchParams(window.location.search).getAll('arg')[i]); });
EM_JS(int, web_inner_w, (void), { return window.innerWidth | 0; });
EM_JS(int, web_inner_h, (void), { return window.innerHeight | 0; });
EM_JS(void, web_page_exited, (int code), {
    Module.acFsSyncNow();
    window.acGameExited(code);
});
/* One animation frame, or one 16 ms worker tick while the tab is hidden, so a hosting tab keeps serving its
 * guests. A hidden tab gets no animation frames and throttled timers; a Worker's setInterval is not throttled.
 * A frame request pending when the tab hides never fires, so visibilitychange also ends the wait. */
EM_ASYNC_JS(void, web_wait_frame, (void), {
    if (!Module.acTick) {
        Module.acTick = { waiters: [], worker: null };
        try {
            const src = 'setInterval(function () { postMessage(0); }, 16);';
            const w = new Worker(URL.createObjectURL(new Blob([src], { type: 'text/javascript' })));
            w.onmessage = function () {
                const ws = Module.acTick.waiters;
                Module.acTick.waiters = [];
                for (const r of ws) r();
            };
            Module.acTick.worker = w;
        } catch (e) {
            console.warn('web: no tick worker (' + e + '); a hidden tab runs on throttled timers');
        }
    }
    await new Promise((resolve) => {
        if (document.hidden) {
            if (Module.acTick.worker) Module.acTick.waiters.push(resolve);
            else setTimeout(resolve, 16);
            return;
        }
        let done = false;
        const fin = () => {
            if (done) return;
            done = true;
            document.removeEventListener('visibilitychange', fin);
            resolve();
        };
        requestAnimationFrame(fin);
        document.addEventListener('visibilitychange', fin);
    });
});

/* ---- back-end hooks of rc.h ------------------------------------------------------------------------ */

_Noreturn void rc_fatal(const char *msg)
{
    fprintf(stderr, "%s\n", msg);
    web_page_fatal(msg);
    abort();
}

uint64_t rc_rdtsc(void)
{
    return (uint64_t)(emscripten_get_now() * 1e6);
}

static int swapped;                 /* a glfwSwapBuffers already yielded a frame since the last glfwPollEvents */
static int last_w, last_h;          /* canvas size last requested */

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
void rc_after_swap(void)
{
    int w = web_inner_w(), h = web_inner_h();
    if ((w != last_w || h != last_h) && w > 0 && h > 0) {
        emscripten_set_canvas_size(w, h);   /* Browser.setCanvasSize: also updates what GLFW reports */
        last_w = w;
        last_h = h;
    }
    swapped = 1;
    web_wait_frame();
}
#pragma clang diagnostic pop

void rc_after_poll(void)
{
    rc_cb_drain();
    if (!swapped)
        web_wait_frame();           /* a loop that polls without swapping (menus, selftests) must still yield */
    swapped = 0;
}

/* Called by the page when the pointer lock was released by the browser (which swallows Esc): GLFW_KEY_ESCAPE
 * press and release, so the game opens its pause menu as it does natively. */
EMSCRIPTEN_KEEPALIVE void web_inject_escape(void)
{
    rc_cb_push_key(256, 0, 1, 0);
    rc_cb_push_key(256, 0, 0, 0);
}

/* ---- main ------------------------------------------------------------------------------------------ */

int main(void)
{
    uint64_t stack_end = (uint64_t)emscripten_stack_get_end();
    uint64_t heap_base = (uint64_t)(uintptr_t)&__heap_base;
    uint64_t data_addr = (uint64_t)(uintptr_t)&layout_probe;
    if (stack_end < RC_GUEST_END || heap_base < RC_GUEST_END || data_addr < RC_GUEST_END) {
        char msg[256];
        snprintf(msg, sizeof msg,
                 "web: Emscripten memory overlaps the guest: stack end %#llx, heap base %#llx, static data %#llx, "
                 "guest end %#llx",
                 (unsigned long long)stack_end, (unsigned long long)heap_base, (unsigned long long)data_addr,
                 (unsigned long long)RC_GUEST_END);
        rc_fatal(msg);
    }

    rc_image_load();

    int extra = web_arg_count();
    int argc = 3 + extra;
    char **argv = malloc(((size_t)argc + 1) * sizeof *argv);
    char **envp = malloc(sizeof *envp);
    if (!argv || !envp)
        rc_fatal("web: out of memory building argv");
    argv[0] = "assemblycraft";
    argv[1] = "--data-dir";
    argv[2] = "/persist";
    for (int i = 0; i < extra; i++) {
        argv[3 + i] = web_arg_get(i);
        if (!argv[3 + i])
            rc_fatal("web: out of memory reading the arg parameters");
    }
    argv[argc] = NULL;
    envp[0] = NULL;

    int code = rc_start(argc, argv, envp);
    web_page_exited(code);
    return code;
}
