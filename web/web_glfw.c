/* web_glfw.c - the GLFW functions that Emscripten's -sUSE_GLFW=3 does not implement, or implements badly for
 * this game (glfwGetKeyName and glfwSetWindowMonitor abort; glfwSwapInterval re-times the main loop, which the
 * game does not run; GLFW_STICKY_KEYS and GLFW_STICKY_MOUSE_BUTTONS are not implemented, so a key pressed and
 * released between two polls was never seen). web/externs.def routes these functions to the web_ names below. */
#include <emscripten.h>
#include <stdint.h>
#include <string.h>

/* GLFW_CURSOR (mode) and GLFW_CURSOR_DISABLED (value); the window is an opaque handle here. */
#define WEB_GLFW_CURSOR 0x33001
#define WEB_GLFW_CURSOR_DISABLED 0x34003
#define WEB_GLFW_STICKY_KEYS 0x33002
#define WEB_GLFW_STICKY_MOUSE_BUTTONS 0x33003
#define WEB_GLFW_KEY_LAST 348
#define WEB_GLFW_BUTTONS 8

void glfwSetInputMode(void *window, int mode, int value);
int glfwGetKey(void *window, int key);
int glfwGetMouseButton(void *window, int button);
void *glfwSetKeyCallback(void *window, void (*cb)(void *, int, int, int, int));
void *glfwSetMouseButtonCallback(void *window, void (*cb)(void *, int, int, int));

/* Sticky input as GLFW does it (_GLFW_STICK): with the mode on, a key or button released before anyone asked
 * still reads as pressed once. The latch is set by the release event and cleared by the next press or read. */
static int sticky_keys, sticky_buttons;
static unsigned char key_stuck[WEB_GLFW_KEY_LAST + 1];
static unsigned char button_stuck[WEB_GLFW_BUTTONS];
static void (*guest_key)(void *, int, int, int, int);       /* the game's callbacks (rc trampolines), or NULL */
static void (*guest_mouse)(void *, int, int, int);

static void on_key(void *w, int key, int scancode, int action, int mods)
{
    if (key >= 0 && key <= WEB_GLFW_KEY_LAST) {
        if (action == 0)
            key_stuck[key] = (unsigned char)sticky_keys;
        else if (action == 1)
            key_stuck[key] = 0;
    }
    if (guest_key)
        guest_key(w, key, scancode, action, mods);
}

static void on_mouse(void *w, int button, int action, int mods)
{
    if (button >= 0 && button < WEB_GLFW_BUTTONS) {
        if (action == 0)
            button_stuck[button] = (unsigned char)sticky_buttons;
        else if (action == 1)
            button_stuck[button] = 0;
    }
    if (guest_mouse)
        guest_mouse(w, button, action, mods);
}

/* The latching callbacks stay registered whatever the game sets, so a game without a callback still gets them. */
void *web_glfwSetKeyCallback(void *w, void *cb)
{
    void *prev = (void *)guest_key;
    guest_key = (void (*)(void *, int, int, int, int))cb;
    glfwSetKeyCallback(w, on_key);
    return prev;
}

void *web_glfwSetMouseButtonCallback(void *w, void *cb)
{
    void *prev = (void *)guest_mouse;
    guest_mouse = (void (*)(void *, int, int, int))cb;
    glfwSetMouseButtonCallback(w, on_mouse);
    return prev;
}

int web_glfwGetKey(void *w, int key)
{
    if (glfwGetKey(w, key) == 1)
        return 1;
    if (key >= 0 && key <= WEB_GLFW_KEY_LAST && key_stuck[key]) {
        key_stuck[key] = 0;
        return 1;
    }
    return 0;
}

int web_glfwGetMouseButton(void *w, int button)
{
    if (glfwGetMouseButton(w, button) == 1)
        return 1;
    if (button >= 0 && button < WEB_GLFW_BUTTONS && button_stuck[button]) {
        button_stuck[button] = 0;
        return 1;
    }
    return 0;
}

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
    if (mode == WEB_GLFW_STICKY_KEYS) {
        sticky_keys = value != 0;
        if (!sticky_keys)
            memset(key_stuck, 0, sizeof key_stuck);
        return;
    }
    if (mode == WEB_GLFW_STICKY_MOUSE_BUTTONS) {
        sticky_buttons = value != 0;
        if (!sticky_buttons)
            memset(button_stuck, 0, sizeof button_stuck);
        return;
    }
    if (mode == WEB_GLFW_CURSOR)
        web_cursor_disabled(value == WEB_GLFW_CURSOR_DISABLED);
    glfwSetInputMode(w, mode, value);
}
