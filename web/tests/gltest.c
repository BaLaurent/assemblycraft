/* gltest.c - proves the fixed-function layer web/web_gl.c in a browser (make web-gltest).
 * It opens a 64 x 64 GLFW window, runs every case through the ffp_ API (the functions the game's imports are bound
 * to), reads the pixels back with glReadPixels and prints, per case,
 *     gltest: ok NAME
 *     gltest: FAIL NAME (got r,g,b,a want r,g,b,a)
 * then `gltest: N passed, M failed`. Colour channels must agree within 2. A case that reads no pixels reports the
 * value it checked in the same four-number form. A WebGL error after a case fails it (got = the error code).
 * The first 14 cases are those of Appendix C of the web build plan; the rest cover the client-array path, the frustum,
 * the order matrices are composed in, REPLACE, culling, alpha-tested textures, a batch of 20000 quads, and the
 * guarantee that draws leave the framebuffer alpha alone (the canvas is composited with premultiplied alpha).
 * Every case starts from reset(): projection glOrtho(0, 64, 0, 64, -1, 1), so a vertex (x, y) is pixel (x, y), and
 * glReadPixels(x, y) is the pixel at the same place (y counts from the bottom).
 * The enum values below are the desktop OpenGL ones of src/gl.inc, kept apart from web_gl.c on purpose. */
#define GLFW_INCLUDE_ES3
#include <GLFW/glfw3.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "../ffp.h"

enum {
    L_QUADS = 7,
    L_MODELVIEW = 0x1700, L_PROJECTION = 0x1701, L_TEXTURE = 0x1702,
    L_CURRENT_COLOR = 0x0B00,
    L_FOG = 0x0B60, L_FOG_START = 0x0B63, L_FOG_END = 0x0B64, L_FOG_MODE = 0x0B65, L_FOG_COLOR = 0x0B66,
    L_ALPHA_TEST = 0x0BC0,
    L_VERTEX_ARRAY = 0x8074, L_COLOR_ARRAY = 0x8076, L_TEXTURE_COORD_ARRAY = 0x8078,
    L_TEXTURE_ENV = 0x2300, L_TEXTURE_ENV_MODE = 0x2200,
    L_MODULATE = 0x2100, L_REPLACE = 0x1E01, L_COMBINE = 0x8570,
    L_COMBINE_RGB = 0x8571, L_COMBINE_ALPHA = 0x8572,
    L_SOURCE0_RGB = 0x8580, L_SOURCE1_RGB = 0x8581, L_SOURCE0_ALPHA = 0x8588,
    L_OPERAND0_RGB = 0x8590, L_OPERAND1_RGB = 0x8591, L_OPERAND0_ALPHA = 0x8598,
    L_PREVIOUS = 0x8578, L_SRC_COLOR = 0x0300, L_SRC_ALPHA = 0x0302,
};

#define W 64

/* ---- reporting ---------------------------------------------------------------------------------------------- */

static int n_pass, n_fail;
static char fail_got[96];                /* "got ... want ..." of the first failing check of the case */
static char fail_at[48];                 /* where, for the log */

static void note_fail(const char *at, int g0, int g1, int g2, int g3, int w0, int w1, int w2, int w3)
{
    if (fail_got[0]) return;
    snprintf(fail_got, sizeof fail_got, "got %d,%d,%d,%d want %d,%d,%d,%d", g0, g1, g2, g3, w0, w1, w2, w3);
    snprintf(fail_at, sizeof fail_at, "%s", at);
}

static int near(int a, int b)
{
    return a >= b - 2 && a <= b + 2;
}

static void probe(int x, int y, int r, int g, int b, int a)
{
    unsigned char px[4] = { 0, 0, 0, 0 };
    glReadPixels(x, y, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
    if (near(px[0], r) && near(px[1], g) && near(px[2], b) && near(px[3], a)) return;
    char at[48];
    snprintf(at, sizeof at, "pixel %d,%d", x, y);
    note_fail(at, px[0], px[1], px[2], px[3], r, g, b, a);
}

static void finish(const char *name)
{
    GLenum err = glGetError();
    if (err != GL_NO_ERROR) {
        char at[48];
        snprintf(at, sizeof at, "WebGL error 0x%x", err);
        note_fail(at, (int)err, 0, 0, 0, 0, 0, 0, 0);
    }
    if (fail_got[0]) {
        printf("gltest: FAIL %s (%s)\n", name, fail_got);
        fprintf(stderr, "gltest:   %s failed at %s\n", name, fail_at);
        n_fail++;
    } else {
        printf("gltest: ok %s\n", name);
        n_pass++;
    }
    fail_got[0] = 0;
    fail_at[0] = 0;
}

/* a * b / 255 and a * b * c / 65025, rounded: the channel arithmetic of modulating 8-bit values */
static int mul2(int a, int b)
{
    return (a * b + 127) / 255;
}

static int mul3(int a, int b, int c)
{
    return (int)(((long)a * b * c + 32512) / 65025);
}

/* ---- helpers ------------------------------------------------------------------------------------------------ */

static void color(int r, int g, int b, int a)
{
    ffp_glColor4ub((unsigned char)r, (unsigned char)g, (unsigned char)b, (unsigned char)a);
}

static void rectz(float x0, float y0, float x1, float y1, float z)   /* counter-clockwise */
{
    ffp_glBegin(L_QUADS);
    ffp_glVertex3f(x0, y0, z);
    ffp_glVertex3f(x1, y0, z);
    ffp_glVertex3f(x1, y1, z);
    ffp_glVertex3f(x0, y1, z);
    ffp_glEnd();
}

static void rect(float x0, float y0, float x1, float y1)
{
    ffp_glBegin(L_QUADS);
    ffp_glVertex2f(x0, y0);
    ffp_glVertex2f(x1, y0);
    ffp_glVertex2f(x1, y1);
    ffp_glVertex2f(x0, y1);
    ffp_glEnd();
}

/* a texture of the given RGBA bytes on the active unit: nearest filtering, clamped, left bound */
static unsigned make_tex(int w, int h, const unsigned char *rgba)
{
    unsigned t = 0;
    ffp_glGenTextures(1, &t);
    ffp_glBindTexture(GL_TEXTURE_2D, t);
    ffp_glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    ffp_glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, (void *)rgba);
    ffp_glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    ffp_glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    ffp_glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    ffp_glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    return t;
}

/* white, red / green, orange: texel (s, t) is at [t * 2 + s] */
static const unsigned char atlas2x2[16] = {
    255, 255, 255, 255,   255, 0, 0, 255,
    0, 255, 0, 255,       255, 128, 64, 255,
};

/* the start state of every case: viewport, everything off, identity matrices, glOrtho(0, 64, 0, 64, -1, 1),
 * cleared to opaque black (colour and depth) */
static void reset(void)
{
    ffp_glViewport(0, 0, W, W);
    static const unsigned caps[] = { GL_BLEND, GL_DEPTH_TEST, GL_CULL_FACE, GL_SCISSOR_TEST, L_ALPHA_TEST, L_FOG };
    for (unsigned i = 0; i < sizeof caps / sizeof caps[0]; i++) ffp_glDisable(caps[i]);
    for (unsigned u = 0; u < 2; u++) {
        ffp_glActiveTexture(GL_TEXTURE0 + u);
        ffp_glDisable(GL_TEXTURE_2D);
        ffp_glTexEnvi(L_TEXTURE_ENV, L_TEXTURE_ENV_MODE, L_MODULATE);
        ffp_glMatrixMode(L_TEXTURE);
        ffp_glLoadIdentity();
        ffp_glClientActiveTexture(GL_TEXTURE0 + u);
        ffp_glDisableClientState(L_TEXTURE_COORD_ARRAY);
        ffp_glMultiTexCoord2f(GL_TEXTURE0 + u, 0.0f, 0.0f);
    }
    ffp_glActiveTexture(GL_TEXTURE0);
    ffp_glClientActiveTexture(GL_TEXTURE0);
    ffp_glDisableClientState(L_VERTEX_ARRAY);
    ffp_glDisableClientState(L_COLOR_ARRAY);
    ffp_glBindBuffer(GL_ARRAY_BUFFER, 0);
    ffp_glMatrixMode(L_PROJECTION);
    ffp_glLoadIdentity();
    ffp_glOrtho(0, W, 0, W, -1, 1);
    ffp_glMatrixMode(L_MODELVIEW);
    ffp_glLoadIdentity();
    ffp_glBlendFunc(GL_ONE, GL_ZERO);
    ffp_glDepthMask(1);
    ffp_glLineWidth(1.0f);
    ffp_glColor4f(1.0f, 1.0f, 1.0f, 1.0f);
    ffp_glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
    ffp_glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
}

/* the light map of src/render.asm render_init (lines 186-219), then texturing on for unit 1: a 256 x 1 texture
 * whose entry i is (i, 255 - i, 128, 0) - alpha 0, to show that the combine keeps the previous alpha - the exact
 * glTexEnvi sequence, and the texture matrix translate(1/512, 0.5, 0) . scale(1/256, 1, 1) that maps the s
 * coordinate i to ((i + 0.5) / 256, 0.5). Unit 0 is active again afterwards. */
static void setup_lightmap(void)
{
    static unsigned char lut[256 * 4];
    for (int i = 0; i < 256; i++) {
        lut[i * 4 + 0] = (unsigned char)i;
        lut[i * 4 + 1] = (unsigned char)(255 - i);
        lut[i * 4 + 2] = 128;
        lut[i * 4 + 3] = 0;
    }
    ffp_glActiveTexture(GL_TEXTURE1);
    make_tex(256, 1, lut);
    ffp_glTexEnvi(L_TEXTURE_ENV, L_TEXTURE_ENV_MODE, L_COMBINE);
    ffp_glTexEnvi(L_TEXTURE_ENV, L_COMBINE_RGB, L_MODULATE);
    ffp_glTexEnvi(L_TEXTURE_ENV, L_SOURCE0_RGB, L_PREVIOUS);
    ffp_glTexEnvi(L_TEXTURE_ENV, L_SOURCE1_RGB, L_TEXTURE);
    ffp_glTexEnvi(L_TEXTURE_ENV, L_OPERAND0_RGB, L_SRC_COLOR);
    ffp_glTexEnvi(L_TEXTURE_ENV, L_OPERAND1_RGB, L_SRC_COLOR);
    ffp_glTexEnvi(L_TEXTURE_ENV, L_COMBINE_ALPHA, L_REPLACE);
    ffp_glTexEnvi(L_TEXTURE_ENV, L_SOURCE0_ALPHA, L_PREVIOUS);
    ffp_glTexEnvi(L_TEXTURE_ENV, L_OPERAND0_ALPHA, L_SRC_ALPHA);
    ffp_glMatrixMode(L_TEXTURE);
    ffp_glLoadIdentity();
    ffp_glTranslatef(1.0f / 512.0f, 0.5f, 0.0f);
    ffp_glScalef(1.0f / 256.0f, 1.0f, 1.0f);
    ffp_glMatrixMode(L_MODELVIEW);
    ffp_glEnable(GL_TEXTURE_2D);
    ffp_glActiveTexture(GL_TEXTURE0);
}

/* ---- the cases of Appendix C ---------------------------------------------------------------------------------- */

static void t_clear(void)
{
    reset();
    ffp_glClearColor(0.2f, 0.4f, 0.6f, 1.0f);
    ffp_glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
    probe(32, 32, 51, 102, 153, 255);
    probe(0, 0, 51, 102, 153, 255);
    probe(63, 63, 51, 102, 153, 255);
    finish("clear");
}

static void t_immediate_quad_color4ub(void)
{
    reset();
    color(200, 100, 50, 255);
    rect(16, 16, 48, 48);
    probe(32, 32, 200, 100, 50, 255);
    probe(17, 17, 200, 100, 50, 255);
    probe(8, 8, 0, 0, 0, 255);
    probe(56, 56, 0, 0, 0, 255);
    finish("immediate_quad_color4ub");
}

static void t_texture_modulate_unit0(void)
{
    reset();
    make_tex(2, 2, atlas2x2);
    ffp_glEnable(GL_TEXTURE_2D);
    ffp_glMatrixMode(L_TEXTURE);
    ffp_glScalef(0.5f, 0.5f, 1.0f);      /* integer texture coordinates 0..2 become 0..1 */
    ffp_glMatrixMode(L_MODELVIEW);
    color(128, 128, 128, 255);
    ffp_glBegin(L_QUADS);
    ffp_glTexCoord2i(0, 0); ffp_glVertex2f(0, 0);
    ffp_glTexCoord2i(2, 0); ffp_glVertex2f(W, 0);
    ffp_glTexCoord2i(2, 2); ffp_glVertex2f(W, W);
    ffp_glTexCoord2i(0, 2); ffp_glVertex2f(0, W);
    ffp_glEnd();
    probe(16, 16, 128, 128, 128, 255);   /* white  * 0.5 */
    probe(48, 16, 128, 0, 0, 255);       /* red    * 0.5 */
    probe(16, 48, 0, 128, 0, 255);       /* green  * 0.5 */
    probe(48, 48, 128, 64, 32, 255);     /* orange * 0.5 */
    finish("texture_modulate_unit0");
}

static void t_lightmap_combine_unit1(void)
{
    reset();
    setup_lightmap();
    ffp_glAlphaFunc(GL_GREATER, 0.5f);   /* the light map's alpha is 0: a combine that used it would discard */
    ffp_glEnable(L_ALPHA_TEST);
    color(200, 200, 200, 255);
    static const int idx[4] = { 0, 85, 170, 255 };
    ffp_glBegin(L_QUADS);
    for (int k = 0; k < 4; k++) {
        float x0 = (float)(16 * k), x1 = x0 + 16.0f;
        ffp_glMultiTexCoord2f(GL_TEXTURE1, (float)idx[k], 0.0f);
        ffp_glVertex2f(x0, 16); ffp_glVertex2f(x1, 16); ffp_glVertex2f(x1, 48); ffp_glVertex2f(x0, 48);
    }
    ffp_glEnd();
    for (int k = 0; k < 4; k++)
        probe(16 * k + 8, 32, mul2(200, idx[k]), mul2(200, 255 - idx[k]), mul2(200, 128), 255);
    finish("lightmap_combine_unit1");
}

/* the layout of the game's chunk vertex (common.inc VERTEX), 16 bytes */
typedef struct { int16_t x, y, z, light, u, v; uint8_t r, g, b, a; } CVtx;

static void t_vbo_short_arrays_quads_first(void)
{
    /* quad A (vertices 0-3) must not be drawn: glDrawArrays(GL_QUADS, 4, 4) */
    static const CVtx verts[8] = {
        {   0,   0, 0,   0, 1, 1, 255, 0, 0, 255 }, { 256,   0, 0,   0, 1, 1, 255, 0, 0, 255 },
        { 256, 256, 0,   0, 1, 1, 255, 0, 0, 255 }, {   0, 256, 0,   0, 1, 1, 255, 0, 0, 255 },
        { 256, 384, 0, 170, 3, 3, 200, 220, 240, 255 }, { 768, 384, 0, 170, 3, 3, 200, 220, 240, 255 },
        { 768, 896, 0, 170, 3, 3, 200, 220, 240, 255 }, { 256, 896, 0, 170, 3, 3, 200, 220, 240, 255 },
    };
    _Static_assert(sizeof(CVtx) == 16, "the chunk vertex is 16 bytes");
    reset();
    make_tex(2, 2, atlas2x2);            /* unit 0: u, v in quarters, so 3 is the middle of texel 1 */
    ffp_glEnable(GL_TEXTURE_2D);
    ffp_glMatrixMode(L_TEXTURE);
    ffp_glScalef(0.25f, 0.25f, 1.0f);
    ffp_glMatrixMode(L_MODELVIEW);
    setup_lightmap();
    ffp_glAlphaFunc(GL_GREATER, 0.5f);
    ffp_glEnable(L_ALPHA_TEST);
    unsigned vbo = 0;
    ffp_glGenBuffers(1, &vbo);
    ffp_glBindBuffer(GL_ARRAY_BUFFER, vbo);
    ffp_glBufferData(GL_ARRAY_BUFFER, sizeof verts, (void *)verts, GL_STATIC_DRAW);
    /* chunk_arrays_on and the pointer calls of draw_chunks (render.asm lines 885-912) */
    ffp_glEnableClientState(L_VERTEX_ARRAY);
    ffp_glEnableClientState(L_TEXTURE_COORD_ARRAY);
    ffp_glEnableClientState(L_COLOR_ARRAY);
    ffp_glClientActiveTexture(GL_TEXTURE1);
    ffp_glEnableClientState(L_TEXTURE_COORD_ARRAY);
    ffp_glClientActiveTexture(GL_TEXTURE0);
    ffp_glVertexPointer(3, GL_SHORT, 16, (void *)0);
    ffp_glClientActiveTexture(GL_TEXTURE1);
    ffp_glTexCoordPointer(1, GL_SHORT, 16, (void *)6);
    ffp_glClientActiveTexture(GL_TEXTURE0);
    ffp_glTexCoordPointer(2, GL_SHORT, 16, (void *)8);
    ffp_glColorPointer(4, GL_UNSIGNED_BYTE, 16, (void *)12);
    ffp_glPushMatrix();
    ffp_glTranslatef(8.0f, 0.0f, 0.0f);
    ffp_glScalef(1.0f / 16.0f, 1.0f / 16.0f, 1.0f / 16.0f);
    ffp_glDrawArrays(L_QUADS, 4, 4);
    ffp_glPopMatrix();
    /* chunk_arrays_off */
    ffp_glDisableClientState(L_VERTEX_ARRAY);
    ffp_glDisableClientState(L_TEXTURE_COORD_ARRAY);
    ffp_glDisableClientState(L_COLOR_ARRAY);
    ffp_glClientActiveTexture(GL_TEXTURE1);
    ffp_glDisableClientState(L_TEXTURE_COORD_ARRAY);
    ffp_glClientActiveTexture(GL_TEXTURE0);
    ffp_glBindBuffer(GL_ARRAY_BUFFER, 0);
    /* vertex colour (200, 220, 240) * texel (255, 128, 64) * light entry 170 = (170, 85, 128) */
    probe(40, 40, mul3(200, 255, 170), mul3(220, 128, 85), mul3(240, 64, 128), 255);
    probe(56, 56 - 4, 0, 0, 0, 255);     /* beyond the quad's right edge (px x 56) */
    probe(12, 8, 0, 0, 0, 255);          /* where quad A would be */
    finish("vbo_short_arrays_quads_first");
}

static void t_fog_linear_mid(void)
{
    reset();
    ffp_glMatrixMode(L_PROJECTION);
    ffp_glLoadIdentity();
    ffp_glOrtho(0, W, 0, W, 1, 50);      /* eye z from -1 to -50 is visible */
    ffp_glMatrixMode(L_MODELVIEW);
    ffp_glFogi(L_FOG_MODE, GL_LINEAR);
    ffp_glFogf(L_FOG_START, 5.0f);
    ffp_glFogf(L_FOG_END, 25.0f);
    float fog[4] = { 0.0f, 60.0f / 255.0f, 1.0f, 1.0f };
    ffp_glFogfv(L_FOG_COLOR, fog);
    ffp_glEnable(L_FOG);
    color(200, 100, 0, 255);
    static const float depth[4] = { 5.0f, 15.0f, 30.0f, 30.0f };
    for (int k = 0; k < 4; k++) {
        if (k == 3) ffp_glDisable(L_FOG);
        ffp_glPushMatrix();
        ffp_glTranslatef(0.0f, 0.0f, -depth[k]);
        rect((float)(16 * k), 16, (float)(16 * k + 16), 48);
        ffp_glPopMatrix();
    }
    probe(8, 32, 200, 100, 0, 255);      /* z = 5: f = 1, no fog */
    probe(24, 32, 100, 80, 128, 255);    /* z = 15: f = 0.5, the middle of colour and fog */
    probe(40, 32, 0, 60, 255, 255);      /* z = 30: f clamps to 0, the fog colour */
    probe(56, 32, 200, 100, 0, 255);     /* fog disabled: untouched */
    finish("fog_linear_mid");
}

static void t_alpha_test_greater(void)
{
    reset();
    ffp_glAlphaFunc(GL_GREATER, 0.5f);
    ffp_glEnable(L_ALPHA_TEST);
    color(200, 100, 50, 102);            /* alpha 0.4: discarded */
    rect(8, 16, 24, 48);
    color(200, 100, 50, 153);            /* alpha 0.6: drawn */
    rect(32, 16, 48, 48);
    probe(16, 32, 0, 0, 0, 255);
    probe(40, 32, 200, 100, 50, 255);
    finish("alpha_test_greater");
}

static void t_blend_src_alpha(void)
{
    reset();
    ffp_glClearColor(1.0f, 0.0f, 0.0f, 1.0f);
    ffp_glClear(GL_COLOR_BUFFER_BIT);
    ffp_glEnable(GL_BLEND);
    ffp_glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    color(0, 0, 255, 128);
    rect(16, 16, 48, 48);
    probe(32, 32, 127, 0, 128, 255);     /* 128/255 blue over red */
    probe(8, 8, 255, 0, 0, 255);
    finish("blend_src_alpha");
}

static void t_blend_one_minus_dst_color(void)
{
    reset();
    ffp_glClearColor(200.0f / 255.0f, 100.0f / 255.0f, 50.0f / 255.0f, 1.0f);
    ffp_glClear(GL_COLOR_BUFFER_BIT);
    ffp_glEnable(GL_BLEND);
    ffp_glBlendFunc(GL_ONE_MINUS_DST_COLOR, GL_ZERO);   /* the crosshair: the inverse of what is below */
    color(255, 255, 255, 255);
    rect(16, 16, 48, 48);
    probe(32, 32, 55, 155, 205, 255);
    probe(8, 8, 200, 100, 50, 255);
    finish("blend_one_minus_dst_color");
}

static void t_matrix_push_pop_rotate(void)
{
    reset();
    ffp_glTranslatef(32.0f, 32.0f, 0.0f);
    ffp_glPushMatrix();
    ffp_glRotatef(90.0f, 0.0f, 0.0f, 1.0f);
    color(255, 0, 0, 255);
    rect(0, 0, 20, 10);                  /* turned a quarter: x in [22, 32], y in [32, 52] */
    ffp_glPopMatrix();
    color(0, 255, 0, 255);
    rect(0, 0, 10, 10);                  /* the popped matrix: x, y in [32, 42] */
    probe(27, 42, 255, 0, 0, 255);
    probe(37, 37, 0, 255, 0, 255);
    probe(47, 37, 0, 0, 0, 255);         /* where the unturned 20 x 10 rectangle would have been */
    probe(37, 47, 0, 0, 0, 255);
    finish("matrix_push_pop_rotate");
}

static void t_matrix_order_and_axis(void)
{
    reset();
    /* the game's camera is rotate, rotate, translate: a translation after a rotation moves along the turned axes */
    ffp_glTranslatef(32.0f, 32.0f, 0.0f);
    ffp_glRotatef(90.0f, 0.0f, 0.0f, 1.0f);
    ffp_glTranslatef(10.0f, 0.0f, 0.0f);   /* the turned frame's +x is the window's +y */
    color(255, 0, 0, 255);
    rect(0, 0, 8, 8);                      /* window x 24..32, y 42..50 */
    ffp_glLoadIdentity();                  /* and a translation after a scale is scaled */
    ffp_glScalef(2.0f, 2.0f, 1.0f);
    ffp_glTranslatef(5.0f, 5.0f, 0.0f);
    color(0, 255, 0, 255);
    rect(0, 0, 5, 5);                      /* window x, y 10..20 */
    ffp_glLoadIdentity();                  /* a rotation about an axis that is not a unit vector or a coordinate axis */
    ffp_glTranslatef(40.0f, 40.0f, 0.0f);
    ffp_glRotatef(180.0f, 1.0f, 1.0f, 0.0f);   /* (x, y, z) -> (y, x, -z) */
    color(0, 0, 255, 255);
    rect(0, 0, 10, 4);                     /* window x 40..44, y 40..50 */
    probe(28, 46, 255, 0, 0, 255);
    probe(15, 15, 0, 255, 0, 255);
    probe(17, 17, 0, 255, 0, 255);
    probe(7, 7, 0, 0, 0, 255);
    probe(42, 46, 0, 0, 255, 255);
    probe(46, 42, 0, 0, 0, 255);
    finish("matrix_order_and_axis");
}

/* the colour glGetFloatv reports against the wanted one (within 1e-6): got and want as bytes */
static void check_color(const char *at, const float *got, float r, float g, float b, float a)
{
    const float want[4] = { r, g, b, a };
    for (int i = 0; i < 4; i++) {
        if (got[i] >= want[i] - 1e-6f && got[i] <= want[i] + 1e-6f) continue;
        note_fail(at, (int)(got[0] * 255.0f + 0.5f), (int)(got[1] * 255.0f + 0.5f), (int)(got[2] * 255.0f + 0.5f),
                  (int)(got[3] * 255.0f + 0.5f), (int)(r * 255.0f + 0.5f), (int)(g * 255.0f + 0.5f),
                  (int)(b * 255.0f + 0.5f), (int)(a * 255.0f + 0.5f));
        return;
    }
}

static void t_get_current_color_and_is_enabled(void)
{
    reset();
    float v[4];
    ffp_glColor4f(0.25f, 0.5f, 0.75f, 1.0f);
    ffp_glGetFloatv(L_CURRENT_COLOR, v);
    check_color("glColor4f", v, 0.25f, 0.5f, 0.75f, 1.0f);
    ffp_glColor4ub(255, 128, 0, 64);
    ffp_glGetFloatv(L_CURRENT_COLOR, v);
    check_color("glColor4ub", v, 1.0f, 128.0f / 255.0f, 0.0f, 64.0f / 255.0f);
    ffp_glColor3f(0.1f, 0.2f, 0.3f);
    ffp_glGetFloatv(L_CURRENT_COLOR, v);
    check_color("glColor3f", v, 0.1f, 0.2f, 0.3f, 1.0f);

    static const unsigned caps[] = { GL_BLEND, GL_DEPTH_TEST, GL_CULL_FACE, GL_SCISSOR_TEST, L_ALPHA_TEST, L_FOG };
    for (int i = 0; i < 6; i++) {        /* got = (cap index, state, 0, 0) */
        if (ffp_glIsEnabled(caps[i])) note_fail("IsEnabled before Enable", i, 1, 0, 0, i, 0, 0, 0);
        ffp_glEnable(caps[i]);
        if (!ffp_glIsEnabled(caps[i])) note_fail("IsEnabled after Enable", i, 0, 0, 0, i, 1, 0, 0);
        ffp_glDisable(caps[i]);
        if (ffp_glIsEnabled(caps[i])) note_fail("IsEnabled after Disable", i, 1, 0, 0, i, 0, 0, 0);
    }
    /* GL_TEXTURE_2D is per unit: got = (unit 0 state, unit 1 state, step, 0) */
    ffp_glEnable(GL_TEXTURE_2D);
    ffp_glActiveTexture(GL_TEXTURE1);
    int u1 = ffp_glIsEnabled(GL_TEXTURE_2D);
    ffp_glEnable(GL_TEXTURE_2D);
    ffp_glActiveTexture(GL_TEXTURE0);
    int u0 = ffp_glIsEnabled(GL_TEXTURE_2D);
    if (u1 != 0 || u0 != 1) note_fail("GL_TEXTURE_2D is per unit", u0, u1, 1, 0, 1, 0, 1, 0);
    ffp_glDisable(GL_TEXTURE_2D);
    ffp_glActiveTexture(GL_TEXTURE1);
    u1 = ffp_glIsEnabled(GL_TEXTURE_2D);
    ffp_glDisable(GL_TEXTURE_2D);
    ffp_glActiveTexture(GL_TEXTURE0);
    u0 = ffp_glIsEnabled(GL_TEXTURE_2D);
    if (u1 != 1 || u0 != 0) note_fail("GL_TEXTURE_2D disable per unit", u0, u1, 2, 0, 0, 1, 2, 0);
    finish("get_current_color_and_is_enabled");
}

static void t_lines(void)
{
    reset();
    color(255, 255, 0, 255);
    ffp_glLineWidth(1.0f);
    ffp_glBegin(GL_LINES);
    ffp_glVertex2f(8.0f, 32.5f);         /* through the pixel centres of row 32 */
    ffp_glVertex2f(56.0f, 32.5f);
    ffp_glVertex2f(20.5f, 8.0f);         /* and of column 20 */
    ffp_glVertex2f(20.5f, 40.0f);
    ffp_glEnd();
    probe(40, 32, 255, 255, 0, 255);
    probe(30, 32, 255, 255, 0, 255);
    probe(30, 40, 0, 0, 0, 255);
    probe(40, 28, 0, 0, 0, 255);
    probe(20, 16, 255, 255, 0, 255);
    probe(24, 16, 0, 0, 0, 255);
    finish("lines");
}

static void t_scissor(void)
{
    reset();
    ffp_glEnable(GL_SCISSOR_TEST);
    ffp_glScissor(16, 16, 32, 32);
    ffp_glClearColor(1.0f, 0.0f, 0.0f, 1.0f);
    ffp_glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);   /* only the scissor box turns red */
    color(0, 255, 0, 255);
    rect(0, 0, 32, 64);                  /* and only its part of the box turns green */
    probe(24, 32, 0, 255, 0, 255);
    probe(40, 32, 255, 0, 0, 255);
    probe(8, 32, 0, 0, 0, 255);
    probe(24, 8, 0, 0, 0, 255);
    probe(24, 56, 0, 0, 0, 255);
    finish("scissor");
}

static void t_depth_test_and_mask(void)
{
    reset();
    ffp_glEnable(GL_DEPTH_TEST);
    /* with glOrtho(.., -1, 1) a larger eye z is nearer: z = 0.5 depth 0.25, z = -0.5 depth 0.75, z = -0.9 depth 0.95 */
    color(255, 0, 0, 255);               /* A, bottom left: near red, then far green: red stays */
    rectz(4, 4, 28, 28, 0.5f);
    color(0, 255, 0, 255);
    rectz(4, 4, 28, 28, -0.5f);
    color(0, 255, 0, 255);               /* B, bottom right: far green, then near red: red wins */
    rectz(36, 4, 60, 28, -0.5f);
    color(255, 0, 0, 255);
    rectz(36, 4, 60, 28, 0.5f);
    ffp_glDepthMask(0);                  /* C, top left: depth not written, so the farther blue still passes */
    color(0, 255, 0, 255);
    rectz(4, 36, 28, 60, -0.5f);
    color(0, 0, 255, 255);
    rectz(4, 36, 28, 60, -0.9f);
    ffp_glDepthMask(1);                  /* D, top right: depth written: the farther blue fails */
    color(0, 255, 0, 255);
    rectz(36, 36, 60, 60, -0.5f);
    color(0, 0, 255, 255);
    rectz(36, 36, 60, 60, -0.9f);
    probe(16, 16, 255, 0, 0, 255);
    probe(48, 16, 255, 0, 0, 255);
    probe(16, 48, 0, 0, 255, 255);
    probe(48, 48, 0, 255, 0, 255);
    finish("depth_test_and_mask");
}

/* ---- more cases ------------------------------------------------------------------------------------------------ */

static void t_immediate_per_vertex_color(void)
{
    reset();
    ffp_glBegin(L_QUADS);                /* red on the left edge, blue on the right: the colour is set between vertices */
    color(255, 0, 0, 255); ffp_glVertex2f(0, 0);
    color(0, 0, 255, 255); ffp_glVertex2f(W, 0);
    color(0, 0, 255, 255); ffp_glVertex2f(W, W);
    color(255, 0, 0, 255); ffp_glVertex2f(0, W);
    ffp_glEnd();
    for (int x = 4; x < W; x += 28) {    /* pixel x has its centre at x + 0.5 */
        float t = ((float)x + 0.5f) / (float)W;
        probe(x, 20, (int)(255.0f * (1.0f - t) + 0.5f), 0, (int)(255.0f * t + 0.5f), 255);
    }
    finish("immediate_per_vertex_color");
}

static void t_texenv_replace(void)
{
    reset();
    make_tex(2, 2, atlas2x2);
    ffp_glEnable(GL_TEXTURE_2D);
    ffp_glTexEnvi(L_TEXTURE_ENV, L_TEXTURE_ENV_MODE, L_REPLACE);
    ffp_glMatrixMode(L_TEXTURE);
    ffp_glScalef(0.5f, 0.5f, 1.0f);
    ffp_glMatrixMode(L_MODELVIEW);
    color(10, 20, 30, 255);              /* ignored: the texel replaces the colour */
    ffp_glBegin(L_QUADS);
    ffp_glTexCoord2i(0, 0); ffp_glVertex2f(0, 0);
    ffp_glTexCoord2i(2, 0); ffp_glVertex2f(W, 0);
    ffp_glTexCoord2i(2, 2); ffp_glVertex2f(W, W);
    ffp_glTexCoord2i(0, 2); ffp_glVertex2f(0, W);
    ffp_glEnd();
    probe(16, 16, 255, 255, 255, 255);
    probe(48, 16, 255, 0, 0, 255);
    probe(16, 48, 0, 255, 0, 255);
    probe(48, 48, 255, 128, 64, 255);
    finish("texenv_replace");
}

typedef struct { float x, y; uint8_t r, g, b, a; } FVtx;      /* 12 bytes, in guest memory */

static void t_client_arrays_quads_first(void)
{
    static FVtx verts[8] = {
        { 8, 8, 255, 0, 0, 255 }, { 24, 8, 255, 0, 0, 255 }, { 24, 24, 255, 0, 0, 255 }, { 8, 24, 255, 0, 0, 255 },
        { 32, 32, 30, 200, 90, 255 }, { 56, 32, 30, 200, 90, 255 }, { 56, 56, 30, 200, 90, 255 }, { 32, 56, 30, 200, 90, 255 },
    };
    reset();
    ffp_glBindBuffer(GL_ARRAY_BUFFER, 0);                      /* arrays in client memory */
    ffp_glEnableClientState(L_VERTEX_ARRAY);
    ffp_glEnableClientState(L_COLOR_ARRAY);
    ffp_glVertexPointer(2, GL_FLOAT, sizeof(FVtx), &verts[0].x);
    ffp_glColorPointer(4, GL_UNSIGNED_BYTE, sizeof(FVtx), &verts[0].r);
    ffp_glDrawArrays(L_QUADS, 4, 4);
    ffp_glDisableClientState(L_VERTEX_ARRAY);
    ffp_glDisableClientState(L_COLOR_ARRAY);
    probe(44, 44, 30, 200, 90, 255);
    probe(16, 16, 0, 0, 0, 255);
    finish("client_arrays_quads_first");
}

static void t_client_arrays_triangles_current_color(void)
{
    static float tri[18] = { 4, 4, 0, 28, 4, 0, 4, 28, 0,   36, 36, 0, 60, 36, 0, 36, 60, 0 };
    reset();
    ffp_glEnableClientState(L_VERTEX_ARRAY);                   /* no colour array: the current colour */
    ffp_glVertexPointer(3, GL_FLOAT, 0, tri);
    color(90, 60, 220, 255);
    ffp_glDrawArrays(GL_TRIANGLES, 3, 3);                      /* the second triangle only */
    color(255, 128, 0, 255);
    ffp_glDrawArrays(GL_TRIANGLES, 0, 3);                      /* then the first */
    ffp_glDisableClientState(L_VERTEX_ARRAY);
    probe(42, 42, 90, 60, 220, 255);
    probe(8, 8, 255, 128, 0, 255);
    probe(56, 44, 0, 0, 0, 255);
    probe(24, 24, 0, 0, 0, 255);
    finish("client_arrays_triangles_current_color");
}

static void t_frustum_perspective(void)
{
    reset();
    ffp_glMatrixMode(L_PROJECTION);
    ffp_glLoadIdentity();
    ffp_glFrustum(-1.0, 1.0, -1.0, 1.0, 1.0, 100.0);
    ffp_glMatrixMode(L_MODELVIEW);
    color(255, 0, 0, 255);
    ffp_glPushMatrix();
    ffp_glTranslatef(0.0f, 0.0f, -2.0f);
    rect(-1, -1, 1, 1);                  /* at depth 2 it spans ndc +-0.5: pixels 16..48 */
    ffp_glPopMatrix();
    color(0, 0, 255, 255);
    ffp_glPushMatrix();
    ffp_glTranslatef(0.0f, 0.0f, -4.0f);
    rect(-1, -1, 1, 1);                  /* at depth 4 it spans ndc +-0.25: pixels 24..40 */
    ffp_glPopMatrix();
    probe(32, 32, 0, 0, 255, 255);
    probe(20, 32, 255, 0, 0, 255);
    probe(44, 32, 255, 0, 0, 255);
    probe(8, 32, 0, 0, 0, 255);
    probe(60, 32, 0, 0, 0, 255);
    finish("frustum_perspective");
}

static void t_alpha_channel_untouched(void)
{
    reset();
    color(255, 0, 0, 64);                /* no blending: the fragment alpha must not reach the framebuffer */
    rect(8, 8, 28, 28);
    ffp_glEnable(GL_BLEND);
    ffp_glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    color(0, 255, 0, 128);               /* blending: nor must the blended alpha */
    rect(36, 36, 56, 56);
    probe(16, 16, 255, 0, 0, 255);
    probe(46, 46, 0, 128, 0, 255);
    finish("alpha_channel_untouched");
}

static void t_alpha_test_texture(void)
{
    static const unsigned char holes[16] = {
        255, 255, 0, 0,    255, 255, 0, 255,                   /* row 0: a hole, yellow */
        0, 255, 255, 0,    0, 255, 255, 255,                   /* row 1: a hole, cyan */
    };
    reset();
    make_tex(2, 2, holes);
    ffp_glEnable(GL_TEXTURE_2D);
    ffp_glMatrixMode(L_TEXTURE);
    ffp_glScalef(0.5f, 0.5f, 1.0f);
    ffp_glMatrixMode(L_MODELVIEW);
    ffp_glAlphaFunc(GL_GREATER, 0.5f);
    ffp_glEnable(L_ALPHA_TEST);
    ffp_glBegin(L_QUADS);
    ffp_glTexCoord2i(0, 0); ffp_glVertex2f(0, 0);
    ffp_glTexCoord2i(2, 0); ffp_glVertex2f(W, 0);
    ffp_glTexCoord2i(2, 2); ffp_glVertex2f(W, W);
    ffp_glTexCoord2i(0, 2); ffp_glVertex2f(0, W);
    ffp_glEnd();
    probe(16, 16, 0, 0, 0, 255);
    probe(48, 16, 255, 255, 0, 255);
    probe(16, 48, 0, 0, 0, 255);
    probe(48, 48, 0, 255, 255, 255);
    finish("alpha_test_texture");
}

static void t_cull_face(void)
{
    reset();
    ffp_glEnable(GL_CULL_FACE);          /* back faces (clockwise) are culled */
    color(255, 255, 0, 255);
    rect(8, 16, 24, 48);                 /* counter-clockwise: drawn */
    ffp_glBegin(L_QUADS);                /* clockwise: culled */
    ffp_glVertex2f(40, 16); ffp_glVertex2f(40, 48); ffp_glVertex2f(56, 48); ffp_glVertex2f(56, 16);
    ffp_glEnd();
    probe(16, 32, 255, 255, 0, 255);
    probe(48, 32, 0, 0, 0, 255);
    finish("cull_face");
}

/* one glBegin with 20000 quads (80000 vertices, so the vertex indices pass 65535): the quad index buffer grows from
 * 1024 to 32768 quads, the immediate-mode vertex array from 1024 to 131072 vertices - about 10 MB, which fits the
 * default heap of this page. Quad k covers pixel (k % 64, k / 64 % 64) in colour f(k); the last quad on a pixel
 * wins, so a wrong index of a high quad shows as a wrong colour */
static void t_big_immediate_batch(void)
{
    enum { N = 20000 };
    reset();
    ffp_glBegin(L_QUADS);
    for (int k = 0; k < N; k++) {
        float x = (float)(k % 64), y = (float)(k / 64 % 64);
        color(k * 7 % 256, k * 13 % 256, k * 29 % 256, 255);
        ffp_glVertex2f(x, y);
        ffp_glVertex2f(x + 1.0f, y);
        ffp_glVertex2f(x + 1.0f, y + 1.0f);
        ffp_glVertex2f(x, y + 1.0f);
    }
    ffp_glEnd();
    static const int px[4][2] = { { 0, 0 }, { 63, 63 }, { 10, 20 }, { 60, 55 } };
    for (int i = 0; i < 4; i++) {
        int p = px[i][1] * 64 + px[i][0];
        int k = p + 4096 * ((N - 1 - p) / 4096);     /* the last quad that covers the pixel */
        probe(px[i][0], px[i][1], k * 7 % 256, k * 13 % 256, k * 29 % 256, 255);
    }
    finish("big_immediate_batch");
}

int main(void)
{
    if (!glfwInit()) {
        printf("gltest: FAIL glfwInit (got 0,0,0,0 want 1,0,0,0)\n");
        return 1;
    }
    GLFWwindow *win = glfwCreateWindow(W, W, "gltest", NULL, NULL);
    if (!win) {
        printf("gltest: FAIL glfwCreateWindow (got 0,0,0,0 want 1,0,0,0)\n");
        return 1;
    }
    glfwMakeContextCurrent(win);
    GLint alpha_bits = -1, depth_bits = -1;
    glGetIntegerv(GL_ALPHA_BITS, &alpha_bits);
    glGetIntegerv(GL_DEPTH_BITS, &depth_bits);
    printf("gltest: info %s / %s, alpha bits %d, depth bits %d\n", (const char *)glGetString(GL_VERSION),
           (const char *)glGetString(GL_RENDERER), (int)alpha_bits, (int)depth_bits);
    glGetError();

    t_clear();
    t_immediate_quad_color4ub();
    t_texture_modulate_unit0();
    t_lightmap_combine_unit1();
    t_vbo_short_arrays_quads_first();
    t_fog_linear_mid();
    t_alpha_test_greater();
    t_blend_src_alpha();
    t_blend_one_minus_dst_color();
    t_matrix_push_pop_rotate();
    t_matrix_order_and_axis();
    t_get_current_color_and_is_enabled();
    t_lines();
    t_scissor();
    t_depth_test_and_mask();
    t_immediate_per_vertex_color();
    t_texenv_replace();
    t_client_arrays_quads_first();
    t_client_arrays_triangles_current_color();
    t_frustum_perspective();
    t_alpha_channel_untouched();
    t_alpha_test_texture();
    t_cull_face();
    t_big_immediate_batch();

    printf("gltest: %d passed, %d failed\n", n_pass, n_fail);
    return n_fail ? 1 : 0;
}
