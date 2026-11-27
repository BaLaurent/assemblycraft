/* web_glfw.c - the GLFW functions that Emscripten's -sUSE_GLFW=3 does not implement, or implements badly for
 * this game (glfwGetKeyName and glfwSetWindowMonitor abort; glfwSwapInterval re-times the main loop, which the
 * game does not run). web/externs.def routes these four to the web_ names below. */
#include <emscripten.h>
#include <stdint.h>

/* GLFW_CURSOR (mode) and GLFW_CURSOR_DISABLED (value); the window is an opaque handle here. */
#define WEB_GLFW_CURSOR 0x33001
#define WEB_GLFW_CURSOR_DISABLED 0x34003

void glfwSetInputMode(void *window, int mode, int value);

/* Keys are GLFW key codes: printable ones equal their ASCII code (letters upper case), keypad keys are 320.. */
void *web_glfwGetKeyName(int key, int scancode)
{
    static const char *const letters[26] = {"a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m",
                                            "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z"};
    static const char *const digits[10] = {"0", "1", "2", "3", "4", "5", "6", "7", "8", "9"};
    (void)scancode;
    const char *name = 0;
    if (key >= 65 && key <= 90) {
        name = letters[key - 65];
    } else if (key >= 48 && key <= 57) {
        name = digits[key - 48];
    } else if (key >= 320 && key <= 329) {
        name = digits[key - 320];
    } else {
        switch (key) {
        case 39: name = "'"; break;
        case 44: name = ","; break;
        case 45: name = "-"; break;
        case 46: name = "."; break;
        case 47: name = "/"; break;
        case 59: name = ";"; break;
        case 61: name = "="; break;
        case 91: name = "["; break;
        case 92: name = "\\"; break;
        case 93: name = "]"; break;
        case 96: name = "`"; break;
        case 330: name = "."; break;
        case 331: name = "/"; break;
        case 332: name = "*"; break;
        case 333: name = "-"; break;
        case 334: name = "+"; break;
        case 336: name = "="; break;
        default: break;
        }
    }
    return (void *)name;
}

EM_JS(void, web_fullscreen, (int on), {
    if (on) {
        Module.canvas.requestFullscreen().catch((e) => console.warn('requestFullscreen refused: ' + e));
    } else if (document.fullscreenElement) {
        document.exitFullscreen().catch((e) => console.warn('exitFullscreen refused: ' + e));
    }
});

void web_glfwSetWindowMonitor(void *w, void *mon, int x, int y, int wd, int ht, int rate)
{
    (void)w; (void)x; (void)y; (void)wd; (void)ht; (void)rate;
    web_fullscreen(mon != 0);
}

/* Frames are paced by requestAnimationFrame (rc_after_swap in web_main.c). */
void web_glfwSwapInterval(int interval)
{
    (void)interval;
}

EM_JS(void, web_cursor_disabled, (int disabled), { Module.acCursorDisabled = disabled !== 0; });

void web_glfwSetInputMode(void *w, int mode, int value)
{
    if (mode == WEB_GLFW_CURSOR)
        web_cursor_disabled(value == WEB_GLFW_CURSOR_DISABLED);
    glfwSetInputMode(w, mode, value);
}
