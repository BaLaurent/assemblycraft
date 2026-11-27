/* web_gl.c - the fixed-function OpenGL 1.x subset of AssemblyCraft over WebGL 2 (OpenGL ES 3.0).
 *
 * The game draws with the OpenGL 1.x fixed pipeline (src/render.asm, ui.asm, ...). WebGL 2 has no matrix stack, no
 * glBegin, no client arrays, no texture environment, no fog and no alpha test, and Emscripten's LEGACY_GL_EMULATION
 * has no glMultiTexCoord2f, which the light map needs (src/light.asm). So this file implements exactly the subset
 * the game uses (Appendix C of docs/superpowers/plans/2026-11-27-assemblycraft-web-build.md) over one GLSL ES 3.00
 * program. web/externs.def binds every game import to the ffp_<name> function declared in ffp.h; the pointers those
 * functions take are plain wasm addresses (guest memory is identity-mapped).
 *
 * The CPU side of the fixed pipeline lives here:
 *   - the matrix stacks: modelview (32 deep), projection (4), and one texture stack (4) per texture unit; the
 *     texture matrix a call addresses is that of the active unit;
 *   - the current colour and the current texture coordinates of units 0 and 1;
 *   - the enables (texturing per unit, alpha test, fog, and the WebGL pass-through caps), the alpha function, the
 *     linear fog parameters and the texture environment of each unit;
 *   - the client arrays: each remembers the buffer bound when its glXPointer call was made (a byte offset into it),
 *     or, when none was, a pointer into guest memory that is uploaded to a streaming buffer by the draw;
 *   - glBegin/glEnd: vertices are collected here with the current colour and texture coordinates and drawn at glEnd.
 * A draw uploads the combined matrices and the state to the program's uniforms (only what changed) and binds the
 * attributes: 0 position, 1 colour, 2 and 3 the texture coordinates of units 0 and 1. A disabled array is a
 * constant attribute holding the current value. GL_QUADS becomes triangles through one shared GL_UNSIGNED_INT
 * index buffer; the attribute pointers are offset by first * stride instead of using a base vertex.
 *
 * The program (one fragment shader for everything): colour = vertex colour; unit 0 then unit 1 apply their
 * environment to a texture lookup (GL_MODULATE, GL_REPLACE, or the one GL_COMBINE configuration of render_init:
 * rgb = previous * texture, alpha = previous); the alpha test discards unless a > ref; then fog mixes toward the fog
 * colour by clamp((end - |z_eye|) / (end - start)).
 *
 * The canvas is composited by the browser with premultiplied alpha, so the alpha channel of the framebuffer must stay
 * at the value glClear gave it (the game clears to 1.0). Draws therefore never write alpha: the colour mask is
 * (1,1,1,0), lifted only inside glClear. This is also what an OpenGL visual without alpha planes does.
 *
 * WebGL limits that remain: most implementations draw lines one pixel wide whatever glLineWidth says (the outline of
 * the targeted block is thinner than on a desktop), and nothing is restored after a lost WebGL context.
 *
 * Anything outside the subset (an enum, a mode, a state combination, a matrix stack over or underflow) calls
 * ffp_fail: `ffp: unsupported <what> 0x<value>` on stderr, then abort(). */
#include <GLES3/gl3.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ffp.h"

/* ---- enums OpenGL ES does not define (the values of the desktop OpenGL 1.x headers, as in src/gl.inc) ------ */
enum {
    FFP_QUADS = 0x0007,
    FFP_MODELVIEW = 0x1700,
    FFP_PROJECTION = 0x1701,
    FFP_CURRENT_COLOR = 0x0B00,
    FFP_FOG = 0x0B60,
    FFP_FOG_START = 0x0B63,
    FFP_FOG_END = 0x0B64,
    FFP_FOG_MODE = 0x0B65,
    FFP_FOG_COLOR = 0x0B66,
    FFP_EXP = 0x0800,                    /* the default fog mode, which the subset does not implement */
    FFP_ALPHA_TEST = 0x0BC0,
    FFP_VERTEX_ARRAY = 0x8074,
    FFP_COLOR_ARRAY = 0x8076,
    FFP_TEXTURE_COORD_ARRAY = 0x8078,
    FFP_TEXTURE_ENV = 0x2300,
    FFP_TEXTURE_ENV_MODE = 0x2200,
    FFP_MODULATE = 0x2100,
    FFP_COMBINE = 0x8570,
    FFP_COMBINE_RGB = 0x8571,
    FFP_COMBINE_ALPHA = 0x8572,
    FFP_SOURCE0_RGB = 0x8580,
    FFP_SOURCE1_RGB = 0x8581,
    FFP_SOURCE0_ALPHA = 0x8588,
    FFP_OPERAND0_RGB = 0x8590,
    FFP_OPERAND1_RGB = 0x8591,
    FFP_OPERAND0_ALPHA = 0x8598,
    FFP_PREVIOUS = 0x8578,
};

/* texture environment codes of the fragment shader */
enum { ENV_OFF = 0, ENV_MODULATE = 1, ENV_REPLACE = 2, ENV_COMBINE = 3 };
/* vertex attribute locations */
enum { LOC_POS = 0, LOC_COLOR = 1, LOC_TC0 = 2, LOC_TC1 = 3, NATTR = 4 };

#define MV_DEPTH 32
#define PROJ_DEPTH 4
#define TEX_DEPTH 4
#define NUNITS 2                         /* texture unit 0 = the atlas, unit 1 = the light map */

void ffp_fail(const char *fn, unsigned value)
{
    fprintf(stderr, "ffp: unsupported %s 0x%x\n", fn, value);
    abort();
}

/* ---- state -------------------------------------------------------------------------------------------------- */

typedef struct {
    int mode, comb_rgb, comb_alpha, src0_rgb, src1_rgb, src0_alpha, op0_rgb, op1_rgb, op0_alpha;
} Env;

typedef struct {                         /* one client array (glVertexPointer, glColorPointer, glTexCoordPointer) */
    int enabled;
    int size;
    GLenum type;
    int stride;                          /* as given; 0 = tightly packed */
    uintptr_t ptr;                       /* guest address, or byte offset into buf */
    GLuint buf;                          /* the GL_ARRAY_BUFFER bound at the call; 0 = client memory */
} Arr;

typedef struct {                         /* glBegin/glEnd vertex: 11 floats */
    float p[3];
    float c[4];
    float t0[2];
    float t1[2];
} Vtx;

static int gl_ready;

/* matrix stacks: the bottom matrix of each starts as the identity */
#define IDENT { 1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1 }
static float mv_stack[MV_DEPTH][16] = { IDENT };
static float proj_stack[PROJ_DEPTH][16] = { IDENT };
static float tex_stack[NUNITS][TEX_DEPTH][16] = { { IDENT }, { IDENT } };
static int mv_top, proj_top, tex_top[NUNITS];
static unsigned mat_mode = FFP_MODELVIEW;
static unsigned act_unit;                /* glActiveTexture: server unit */
static unsigned cli_unit;                /* glClientActiveTexture: client array unit */

static int en_depth, en_cull, en_blend, en_scissor;   /* caps that pass through to WebGL */
static int en_alpha, en_fog;                          /* caps the fragment shader implements */
static int en_tex[NUNITS];                            /* GL_TEXTURE_2D per unit */

static float cur_color[4] = { 1.0f, 1.0f, 1.0f, 1.0f };
static float cur_tc[NUNITS][2];

static int alpha_func_set;               /* glAlphaFunc(GL_GREATER, ref) was called; before it the function is GL_ALWAYS */
static float alpha_ref;
static unsigned fog_mode = FFP_EXP;
static float fog_start, fog_end = 1.0f;
static float fog_color[4];

/* OpenGL's initial texture environment of a unit */
#define ENV_DEFAULT { FFP_MODULATE, FFP_MODULATE, FFP_MODULATE, GL_TEXTURE, FFP_PREVIOUS, GL_TEXTURE, \
                      GL_SRC_COLOR, GL_SRC_COLOR, GL_SRC_ALPHA }
static Env env[NUNITS] = { ENV_DEFAULT, ENV_DEFAULT };

static Arr arr_vertex, arr_color, arr_tc[NUNITS];
static GLuint app_array_buf;             /* the GL_ARRAY_BUFFER binding the game sees */
static GLuint real_array_buf;            /* the GL_ARRAY_BUFFER binding of the WebGL context */

static unsigned imm_mode;                /* 0 outside glBegin/glEnd */
static Vtx *imm_v;
static size_t imm_n, imm_cap;

static GLuint prog, stream_vbo, quad_ib;
static int quad_cap;                     /* quads the index buffer covers */

static void mat_identity(float *m)
{
    memset(m, 0, 16 * sizeof(float));
    m[0] = m[5] = m[10] = m[15] = 1.0f;
}

/* ---- the program ---------------------------------------------------------------------------------------------- */

static const char vs_src[] =
    "#version 300 es\n"
    "layout(location = 0) in vec4 a_pos;\n"
    "layout(location = 1) in vec4 a_color;\n"
    "layout(location = 2) in vec4 a_tc0;\n"
    "layout(location = 3) in vec4 a_tc1;\n"
    "uniform mat4 u_mvp;\n"
    "uniform vec4 u_eyez;\n"             /* row 2 of the modelview matrix: z_eye = dot(u_eyez, a_pos) */
    "uniform mat4 u_tm0;\n"
    "uniform mat4 u_tm1;\n"
    "out vec4 v_color;\n"
    "out vec3 v_tc0;\n"
    "out vec3 v_tc1;\n"
    "out float v_fogz;\n"
    "void main()\n"
    "{\n"
    "    gl_Position = u_mvp * a_pos;\n"
    "    v_color = clamp(a_color, 0.0, 1.0);\n"
    "    vec4 t0 = u_tm0 * a_tc0;\n"
    "    vec4 t1 = u_tm1 * a_tc1;\n"
    "    v_tc0 = vec3(t0.xy, t0.w);\n"    /* (s, t, q): the lookup divides by q, as the fixed pipeline does */
    "    v_tc1 = vec3(t1.xy, t1.w);\n"
    "    v_fogz = abs(dot(u_eyez, a_pos));\n"
    "}\n";

static const char fs_src[] =
    "#version 300 es\n"
    "precision highp float;\n"
    "precision highp int;\n"
    "precision highp sampler2D;\n"
    "in vec4 v_color;\n"
    "in vec3 v_tc0;\n"
    "in vec3 v_tc1;\n"
    "in float v_fogz;\n"
    "uniform sampler2D u_tex0;\n"
    "uniform sampler2D u_tex1;\n"
    "uniform int u_env0;\n"              /* 0 off, 1 modulate, 2 replace, 3 combine: rgb = prev * tex, alpha = prev */
    "uniform int u_env1;\n"
    "uniform int u_atest;\n"
    "uniform float u_aref;\n"
    "uniform int u_fog;\n"
    "uniform vec4 u_fogc;\n"
    "uniform vec2 u_fogr;\n"             /* (end, 1 / (end - start)) */
    "out vec4 o_color;\n"
    "vec4 texenv(vec4 prev, vec4 t, int mode)\n"
    "{\n"
    "    if (mode == 2) return t;\n"
    "    if (mode == 3) return vec4(prev.rgb * t.rgb, prev.a);\n"
    "    return prev * t;\n"
    "}\n"
    "void main()\n"
    "{\n"
    "    vec4 c = v_color;\n"
    "    if (u_env0 != 0) c = texenv(c, textureProj(u_tex0, v_tc0), u_env0);\n"
    "    if (u_env1 != 0) c = texenv(c, textureProj(u_tex1, v_tc1), u_env1);\n"
    "    if (u_atest != 0 && !(c.a > u_aref)) discard;\n"
    "    if (u_fog != 0) c.rgb = mix(u_fogc.rgb, c.rgb, clamp((u_fogr.x - v_fogz) * u_fogr.y, 0.0, 1.0));\n"
    "    o_color = c;\n"
    "}\n";

/* a uniform with the value last uploaded: a draw uploads only what changed */
typedef struct { GLint loc; int valid; float v[16]; } UniF;
typedef struct { GLint loc; int valid; int v; } UniI;
static UniF u_mvp, u_eyez, u_tm0, u_tm1, u_aref, u_fogc, u_fogr;
static UniI u_env0, u_env1, u_atest, u_fog;

static void uni_m4(UniF *u, const float *v)
{
    if (u->valid && !memcmp(u->v, v, 16 * sizeof(float))) return;
    memcpy(u->v, v, 16 * sizeof(float));
    u->valid = 1;
    glUniformMatrix4fv(u->loc, 1, GL_FALSE, v);
}

static void uni_4f(UniF *u, const float *v)
{
    if (u->valid && !memcmp(u->v, v, 4 * sizeof(float))) return;
    memcpy(u->v, v, 4 * sizeof(float));
    u->valid = 1;
    glUniform4fv(u->loc, 1, v);
}

static void uni_2f(UniF *u, const float *v)
{
    if (u->valid && !memcmp(u->v, v, 2 * sizeof(float))) return;
    memcpy(u->v, v, 2 * sizeof(float));
    u->valid = 1;
    glUniform2fv(u->loc, 1, v);
}

static void uni_1f(UniF *u, float v)
{
    if (u->valid && u->v[0] == v) return;
    u->v[0] = v;
    u->valid = 1;
    glUniform1f(u->loc, v);
}

static void uni_1i(UniI *u, int v)
{
    if (u->valid && u->v == v) return;
    u->v = v;
    u->valid = 1;
    glUniform1i(u->loc, v);
}

static GLuint compile_shader(GLenum type, const char *src)
{
    GLuint s = glCreateShader(type);
    glShaderSource(s, 1, &src, NULL);
    glCompileShader(s);
    GLint ok = 0;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[1024];
        log[0] = 0;
        glGetShaderInfoLog(s, sizeof log, NULL, log);
        fprintf(stderr, "ffp: %s shader failed to compile: %s\n", type == GL_VERTEX_SHADER ? "vertex" : "fragment", log);
        abort();
    }
    return s;
}

static GLint uniform_loc(const char *name)
{
    GLint loc = glGetUniformLocation(prog, name);
    if (loc < 0) {
        fprintf(stderr, "ffp: the program has no uniform %s\n", name);
        abort();
    }
    return loc;
}

static void init_gl(void)
{
    gl_ready = 1;
    GLuint vs = compile_shader(GL_VERTEX_SHADER, vs_src);
    GLuint fs = compile_shader(GL_FRAGMENT_SHADER, fs_src);
    prog = glCreateProgram();
    glAttachShader(prog, vs);
    glAttachShader(prog, fs);
    glLinkProgram(prog);
    GLint ok = 0;
    glGetProgramiv(prog, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[1024];
        log[0] = 0;
        glGetProgramInfoLog(prog, sizeof log, NULL, log);
        fprintf(stderr, "ffp: the program failed to link: %s\n", log);
        abort();
    }
    glDeleteShader(vs);
    glDeleteShader(fs);
    glUseProgram(prog);
    u_mvp.loc = uniform_loc("u_mvp");
    u_eyez.loc = uniform_loc("u_eyez");
    u_tm0.loc = uniform_loc("u_tm0");
    u_tm1.loc = uniform_loc("u_tm1");
    u_aref.loc = uniform_loc("u_aref");
    u_fogc.loc = uniform_loc("u_fogc");
    u_fogr.loc = uniform_loc("u_fogr");
    u_env0.loc = uniform_loc("u_env0");
    u_env1.loc = uniform_loc("u_env1");
    u_atest.loc = uniform_loc("u_atest");
    u_fog.loc = uniform_loc("u_fog");
    glUniform1i(uniform_loc("u_tex0"), 0);
    glUniform1i(uniform_loc("u_tex1"), 1);
    glGenBuffers(1, &stream_vbo);
    glGenBuffers(1, &quad_ib);
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, quad_ib);   /* stays bound: the game never touches element buffers */
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_FALSE); /* alpha is written by glClear only (see the file comment) */
}

static inline void need_gl(void)
{
    if (!gl_ready) init_gl();
}

/* ---- matrices (column-major, as OpenGL) ------------------------------------------------------------------------ */

static void mat_mul(float *r, const float *a, const float *b)   /* r = a * b */
{
    float t[16];
    for (int c = 0; c < 4; c++)
        for (int row = 0; row < 4; row++) {
            float s = 0.0f;
            for (int k = 0; k < 4; k++) s += a[k * 4 + row] * b[c * 4 + k];
            t[c * 4 + row] = s;
        }
    memcpy(r, t, sizeof t);
}

static float *cur_mat(void)              /* the matrix glMatrixMode and glActiveTexture currently address */
{
    switch (mat_mode) {
    case FFP_MODELVIEW:  return mv_stack[mv_top];
    case FFP_PROJECTION: return proj_stack[proj_top];
    default:             return tex_stack[act_unit][tex_top[act_unit]];
    }
}

void ffp_glMatrixMode(unsigned mode)
{
    if (mode != FFP_MODELVIEW && mode != FFP_PROJECTION && mode != GL_TEXTURE) ffp_fail("glMatrixMode", mode);
    mat_mode = mode;
}

void ffp_glLoadIdentity(void)
{
    mat_identity(cur_mat());
}

void ffp_glPushMatrix(void)
{
    int *top;
    int depth;
    float (*stack)[16];
    switch (mat_mode) {
    case FFP_MODELVIEW:  top = &mv_top;  depth = MV_DEPTH;   stack = mv_stack;  break;
    case FFP_PROJECTION: top = &proj_top; depth = PROJ_DEPTH; stack = proj_stack; break;
    default:             top = &tex_top[act_unit]; depth = TEX_DEPTH; stack = tex_stack[act_unit]; break;
    }
    if (*top + 1 >= depth) ffp_fail("glPushMatrix (stack full, depth)", (unsigned)depth);
    memcpy(stack[*top + 1], stack[*top], 16 * sizeof(float));
    (*top)++;
}

void ffp_glPopMatrix(void)
{
    int *top;
    switch (mat_mode) {
    case FFP_MODELVIEW:  top = &mv_top;  break;
    case FFP_PROJECTION: top = &proj_top; break;
    default:             top = &tex_top[act_unit]; break;
    }
    if (*top == 0) ffp_fail("glPopMatrix (stack empty, mode)", mat_mode);
    (*top)--;
}

void ffp_glTranslatef(float x, float y, float z)
{
    float *m = cur_mat();
    m[12] += m[0] * x + m[4] * y + m[8] * z;
    m[13] += m[1] * x + m[5] * y + m[9] * z;
    m[14] += m[2] * x + m[6] * y + m[10] * z;
    m[15] += m[3] * x + m[7] * y + m[11] * z;
}

void ffp_glScalef(float x, float y, float z)
{
    float *m = cur_mat();
    for (int i = 0; i < 4; i++) {
        m[i] *= x;
        m[4 + i] *= y;
        m[8 + i] *= z;
    }
}

void ffp_glRotatef(float angle, float x, float y, float z)
{
    double len = sqrt((double)x * x + (double)y * y + (double)z * z);
    if (len == 0.0) return;              /* a zero axis: no rotation */
    double ux = x / len, uy = y / len, uz = z / len;
    double a = (double)angle * (M_PI / 180.0);
    double c = cos(a), s = sin(a), t = 1.0 - c;
    float r[16];
    memset(r, 0, sizeof r);
    r[0] = (float)(t * ux * ux + c);
    r[1] = (float)(t * ux * uy + s * uz);
    r[2] = (float)(t * ux * uz - s * uy);
    r[4] = (float)(t * ux * uy - s * uz);
    r[5] = (float)(t * uy * uy + c);
    r[6] = (float)(t * uy * uz + s * ux);
    r[8] = (float)(t * ux * uz + s * uy);
    r[9] = (float)(t * uy * uz - s * ux);
    r[10] = (float)(t * uz * uz + c);
    r[15] = 1.0f;
    float *m = cur_mat();
    mat_mul(m, m, r);
}

void ffp_glFrustum(double l, double r, double b, double t, double n, double f)
{
    if (l == r || b == t || n <= 0.0 || f <= 0.0 || n == f) ffp_fail("glFrustum (invalid volume)", 0);
    float m[16];
    memset(m, 0, sizeof m);
    m[0] = (float)(2.0 * n / (r - l));
    m[5] = (float)(2.0 * n / (t - b));
    m[8] = (float)((r + l) / (r - l));
    m[9] = (float)((t + b) / (t - b));
    m[10] = (float)(-(f + n) / (f - n));
    m[11] = -1.0f;
    m[14] = (float)(-2.0 * f * n / (f - n));
    float *cur = cur_mat();
    mat_mul(cur, cur, m);
}

void ffp_glOrtho(double l, double r, double b, double t, double n, double f)
{
    if (l == r || b == t || n == f) ffp_fail("glOrtho (invalid volume)", 0);
    float m[16];
    memset(m, 0, sizeof m);
    m[0] = (float)(2.0 / (r - l));
    m[5] = (float)(2.0 / (t - b));
    m[10] = (float)(-2.0 / (f - n));
    m[12] = (float)(-(r + l) / (r - l));
    m[13] = (float)(-(t + b) / (t - b));
    m[14] = (float)(-(f + n) / (f - n));
    m[15] = 1.0f;
    float *cur = cur_mat();
    mat_mul(cur, cur, m);
}

/* ---- current colour and texture coordinates --------------------------------------------------------------------- */

void ffp_glColor4f(float r, float g, float b, float a)
{
    cur_color[0] = r;
    cur_color[1] = g;
    cur_color[2] = b;
    cur_color[3] = a;
}

void ffp_glColor3f(float r, float g, float b)
{
    ffp_glColor4f(r, g, b, 1.0f);
}

void ffp_glColor4ub(unsigned char r, unsigned char g, unsigned char b, unsigned char a)
{
    ffp_glColor4f((float)r / 255.0f, (float)g / 255.0f, (float)b / 255.0f, (float)a / 255.0f);
}

void ffp_glTexCoord2i(int s, int t)      /* glTexCoord is glMultiTexCoord of unit 0 */
{
    cur_tc[0][0] = (float)s;
    cur_tc[0][1] = (float)t;
}

void ffp_glMultiTexCoord2f(unsigned target, float s, float t)
{
    if (target < GL_TEXTURE0 || target >= GL_TEXTURE0 + NUNITS) ffp_fail("glMultiTexCoord2f", target);
    cur_tc[target - GL_TEXTURE0][0] = s;
    cur_tc[target - GL_TEXTURE0][1] = t;
}

void ffp_glGetFloatv(unsigned pname, void *params)
{
    if (pname != FFP_CURRENT_COLOR) ffp_fail("glGetFloatv", pname);
    memcpy(params, cur_color, sizeof cur_color);
}

/* ---- enables ---------------------------------------------------------------------------------------------------- */

static int *cap_flag(const char *fn, unsigned cap)
{
    switch (cap) {
    case GL_TEXTURE_2D:  return &en_tex[act_unit];
    case FFP_ALPHA_TEST: return &en_alpha;
    case FFP_FOG:        return &en_fog;
    case GL_DEPTH_TEST:  return &en_depth;
    case GL_CULL_FACE:   return &en_cull;
    case GL_BLEND:       return &en_blend;
    case GL_SCISSOR_TEST: return &en_scissor;
    default:             ffp_fail(fn, cap);
    }
}

static void set_cap(const char *fn, unsigned cap, int on)
{
    int *flag = cap_flag(fn, cap);
    if (*flag == on) return;
    *flag = on;
    if (cap == GL_DEPTH_TEST || cap == GL_CULL_FACE || cap == GL_BLEND || cap == GL_SCISSOR_TEST) {
        need_gl();
        if (on) glEnable(cap); else glDisable(cap);
    }
}

void ffp_glEnable(unsigned cap)
{
    set_cap("glEnable", cap, 1);
}

void ffp_glDisable(unsigned cap)
{
    set_cap("glDisable", cap, 0);
}

unsigned char ffp_glIsEnabled(unsigned cap)
{
    return (unsigned char)(*cap_flag("glIsEnabled", cap) != 0);
}

/* ---- state that passes straight through to WebGL ------------------------------------------------------------------ */

void ffp_glActiveTexture(unsigned texture)
{
    if (texture < GL_TEXTURE0 || texture >= GL_TEXTURE0 + NUNITS) ffp_fail("glActiveTexture", texture);
    unsigned unit = texture - GL_TEXTURE0;
    if (unit == act_unit) return;
    need_gl();
    act_unit = unit;
    glActiveTexture(texture);
}

void ffp_glClientActiveTexture(unsigned texture)
{
    if (texture < GL_TEXTURE0 || texture >= GL_TEXTURE0 + NUNITS) ffp_fail("glClientActiveTexture", texture);
    cli_unit = texture - GL_TEXTURE0;
}

void ffp_glGenTextures(int n, void *textures)
{
    need_gl();
    glGenTextures(n, (GLuint *)textures);
}

void ffp_glBindTexture(unsigned target, unsigned texture)
{
    if (target != GL_TEXTURE_2D) ffp_fail("glBindTexture", target);
    need_gl();
    glBindTexture(GL_TEXTURE_2D, texture);
}

void ffp_glPixelStorei(unsigned pname, int param)
{
    if (pname != GL_UNPACK_ALIGNMENT) ffp_fail("glPixelStorei", pname);
    need_gl();
    glPixelStorei(GL_UNPACK_ALIGNMENT, param);
}

void ffp_glTexImage2D(unsigned target, int level, int internalformat, int width, int height, int border,
                      unsigned format, unsigned type, void *pixels)
{
    if (target != GL_TEXTURE_2D) ffp_fail("glTexImage2D target", target);
    if (internalformat != GL_RGBA && internalformat != GL_RGBA8) ffp_fail("glTexImage2D internalformat", (unsigned)internalformat);
    if (format != GL_RGBA) ffp_fail("glTexImage2D format", format);
    if (type != GL_UNSIGNED_BYTE) ffp_fail("glTexImage2D type", type);
    if (border != 0) ffp_fail("glTexImage2D border", (unsigned)border);
    need_gl();
    glTexImage2D(GL_TEXTURE_2D, level, internalformat, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
}

void ffp_glTexParameteri(unsigned target, unsigned pname, int param)
{
    if (target != GL_TEXTURE_2D) ffp_fail("glTexParameteri target", target);
    switch (pname) {
    case GL_TEXTURE_MIN_FILTER:
        if (param != GL_NEAREST && param != GL_LINEAR && (param < GL_NEAREST_MIPMAP_NEAREST || param > GL_LINEAR_MIPMAP_LINEAR))
            ffp_fail("glTexParameteri GL_TEXTURE_MIN_FILTER", (unsigned)param);
        break;
    case GL_TEXTURE_MAG_FILTER:
        if (param != GL_NEAREST && param != GL_LINEAR) ffp_fail("glTexParameteri GL_TEXTURE_MAG_FILTER", (unsigned)param);
        break;
    case GL_TEXTURE_WRAP_S:
    case GL_TEXTURE_WRAP_T:
        if (param != GL_CLAMP_TO_EDGE && param != GL_REPEAT && param != GL_MIRRORED_REPEAT)
            ffp_fail("glTexParameteri GL_TEXTURE_WRAP", (unsigned)param);
        break;
    default:
        ffp_fail("glTexParameteri", pname);
    }
    need_gl();
    glTexParameteri(GL_TEXTURE_2D, pname, param);
}

void ffp_glGenBuffers(int n, void *buffers)
{
    need_gl();
    glGenBuffers(n, (GLuint *)buffers);
}

static void bind_array_buffer(GLuint buf)          /* the WebGL binding; the game's binding is app_array_buf */
{
    if (real_array_buf == buf) return;
    glBindBuffer(GL_ARRAY_BUFFER, buf);
    real_array_buf = buf;
}

void ffp_glBindBuffer(unsigned target, unsigned buffer)
{
    if (target != GL_ARRAY_BUFFER) ffp_fail("glBindBuffer", target);
    need_gl();
    app_array_buf = buffer;
    bind_array_buffer(buffer);
}

void ffp_glBufferData(unsigned target, intptr_t size, void *data, unsigned usage)
{
    if (target != GL_ARRAY_BUFFER) ffp_fail("glBufferData target", target);
    if (usage != GL_STATIC_DRAW && usage != GL_DYNAMIC_DRAW && usage != GL_STREAM_DRAW) ffp_fail("glBufferData usage", usage);
    if (size < 0) ffp_fail("glBufferData size", (unsigned)size);
    need_gl();
    bind_array_buffer(app_array_buf);    /* a draw may have left the streaming buffer bound */
    glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)size, data, usage);
}

void ffp_glViewport(int x, int y, int width, int height)
{
    need_gl();
    glViewport(x, y, width, height);
}

void ffp_glScissor(int x, int y, int width, int height)
{
    need_gl();
    glScissor(x, y, width, height);
}

void ffp_glClearColor(float r, float g, float b, float a)
{
    need_gl();
    glClearColor(r, g, b, a);
}

void ffp_glClear(unsigned mask)
{
    if (mask & ~(unsigned)(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT)) ffp_fail("glClear", mask);
    need_gl();
    if (mask & GL_COLOR_BUFFER_BIT) {
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
        glClear(mask);
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_FALSE);
    } else {
        glClear(mask);
    }
}

void ffp_glDepthMask(unsigned char flag)
{
    need_gl();
    glDepthMask(flag ? GL_TRUE : GL_FALSE);
}

void ffp_glLineWidth(float width)
{
    need_gl();
    glLineWidth(width);
}

static int blend_factor_ok(unsigned f)
{
    switch (f) {
    case GL_ZERO: case GL_ONE:
    case GL_SRC_COLOR: case GL_ONE_MINUS_SRC_COLOR:
    case GL_DST_COLOR: case GL_ONE_MINUS_DST_COLOR:
    case GL_SRC_ALPHA: case GL_ONE_MINUS_SRC_ALPHA:
    case GL_DST_ALPHA: case GL_ONE_MINUS_DST_ALPHA:
        return 1;
    default:
        return 0;
    }
}

void ffp_glBlendFunc(unsigned sfactor, unsigned dfactor)
{
    if (!blend_factor_ok(sfactor)) ffp_fail("glBlendFunc sfactor", sfactor);
    if (!blend_factor_ok(dfactor)) ffp_fail("glBlendFunc dfactor", dfactor);
    need_gl();
    glBlendFunc(sfactor, dfactor);
}

/* ---- alpha test, fog and the texture environment ----------------------------------------------------------------- */

void ffp_glAlphaFunc(unsigned func, float ref)
{
    if (func != GL_GREATER) ffp_fail("glAlphaFunc", func);
    alpha_func_set = 1;
    alpha_ref = ref;
}

void ffp_glFogi(unsigned pname, int param)
{
    if (pname != FFP_FOG_MODE) ffp_fail("glFogi", pname);
    if (param != GL_LINEAR) ffp_fail("glFogi GL_FOG_MODE", (unsigned)param);
    fog_mode = GL_LINEAR;
}

void ffp_glFogf(unsigned pname, float param)
{
    switch (pname) {
    case FFP_FOG_START: fog_start = param; break;
    case FFP_FOG_END:   fog_end = param; break;
    default:            ffp_fail("glFogf", pname);
    }
}

void ffp_glFogfv(unsigned pname, void *params)
{
    if (pname != FFP_FOG_COLOR) ffp_fail("glFogfv", pname);
    memcpy(fog_color, params, sizeof fog_color);
}

void ffp_glTexEnvi(unsigned target, unsigned pname, int param)
{
    if (target != FFP_TEXTURE_ENV) ffp_fail("glTexEnvi target", target);
    Env *e = &env[act_unit];
    switch (pname) {
    case FFP_TEXTURE_ENV_MODE:
        if (param != FFP_MODULATE && param != GL_REPLACE && param != FFP_COMBINE)
            ffp_fail("glTexEnvi GL_TEXTURE_ENV_MODE", (unsigned)param);
        e->mode = param;
        break;
    case FFP_COMBINE_RGB:     e->comb_rgb = param; break;
    case FFP_COMBINE_ALPHA:   e->comb_alpha = param; break;
    case FFP_SOURCE0_RGB:     e->src0_rgb = param; break;
    case FFP_SOURCE1_RGB:     e->src1_rgb = param; break;
    case FFP_SOURCE0_ALPHA:   e->src0_alpha = param; break;
    case FFP_OPERAND0_RGB:    e->op0_rgb = param; break;
    case FFP_OPERAND1_RGB:    e->op1_rgb = param; break;
    case FFP_OPERAND0_ALPHA:  e->op0_alpha = param; break;
    default:                  ffp_fail("glTexEnvi", pname);
    }
}

static void fail_combine(const char *fn, int unit, unsigned pname, int value)
{
    char what[96];
    snprintf(what, sizeof what, "%s with unit %d texenv pname 0x%x, value", fn, unit, pname);
    ffp_fail(what, (unsigned)value);
}

/* the shader's code for a unit: ENV_OFF while texturing is off; a GL_COMBINE unit must be exactly the light map's */
static int env_code(int u, const char *fn)
{
    if (!en_tex[u]) return ENV_OFF;
    const Env *e = &env[u];
    if (e->mode == FFP_MODULATE) return ENV_MODULATE;
    if (e->mode == GL_REPLACE) return ENV_REPLACE;
    if (e->comb_rgb != FFP_MODULATE) fail_combine(fn, u, FFP_COMBINE_RGB, e->comb_rgb);
    if (e->src0_rgb != FFP_PREVIOUS) fail_combine(fn, u, FFP_SOURCE0_RGB, e->src0_rgb);
    if (e->src1_rgb != GL_TEXTURE) fail_combine(fn, u, FFP_SOURCE1_RGB, e->src1_rgb);
    if (e->op0_rgb != GL_SRC_COLOR) fail_combine(fn, u, FFP_OPERAND0_RGB, e->op0_rgb);
    if (e->op1_rgb != GL_SRC_COLOR) fail_combine(fn, u, FFP_OPERAND1_RGB, e->op1_rgb);
    if (e->comb_alpha != GL_REPLACE) fail_combine(fn, u, FFP_COMBINE_ALPHA, e->comb_alpha);
    if (e->src0_alpha != FFP_PREVIOUS) fail_combine(fn, u, FFP_SOURCE0_ALPHA, e->src0_alpha);
    if (e->op0_alpha != GL_SRC_ALPHA) fail_combine(fn, u, FFP_OPERAND0_ALPHA, e->op0_alpha);
    return ENV_COMBINE;
}

/* ---- client arrays -------------------------------------------------------------------------------------------- */

enum { T_SHORT = 1, T_FLOAT = 2, T_UBYTE = 4 };  /* the element types an array accepts */

static void set_array(const char *fn, Arr *a, int size, int min_size, int max_size, unsigned type, unsigned types,
                      int stride, void *ptr)
{
    char what[48];
    if (size < min_size || size > max_size) {
        snprintf(what, sizeof what, "%s size", fn);
        ffp_fail(what, (unsigned)size);
    }
    int ok = (type == GL_SHORT && (types & T_SHORT)) || (type == GL_FLOAT && (types & T_FLOAT)) ||
             (type == GL_UNSIGNED_BYTE && (types & T_UBYTE));
    if (!ok) {
        snprintf(what, sizeof what, "%s type", fn);
        ffp_fail(what, type);
    }
    if (stride < 0) {
        snprintf(what, sizeof what, "%s stride", fn);
        ffp_fail(what, (unsigned)stride);
    }
    a->size = size;
    a->type = type;
    a->stride = stride;
    a->ptr = (uintptr_t)ptr;
    a->buf = app_array_buf;              /* the buffer bound now decides what ptr means */
}

void ffp_glVertexPointer(int size, unsigned type, int stride, void *pointer)
{
    set_array("glVertexPointer", &arr_vertex, size, 2, 4, type, T_SHORT | T_FLOAT, stride, pointer);
}

void ffp_glColorPointer(int size, unsigned type, int stride, void *pointer)
{
    set_array("glColorPointer", &arr_color, size, 3, 4, type, T_FLOAT | T_UBYTE, stride, pointer);
}

void ffp_glTexCoordPointer(int size, unsigned type, int stride, void *pointer)
{
    set_array("glTexCoordPointer", &arr_tc[cli_unit], size, 1, 4, type, T_SHORT | T_FLOAT, stride, pointer);
}

static Arr *array_of(const char *fn, unsigned array)
{
    switch (array) {
    case FFP_VERTEX_ARRAY:        return &arr_vertex;
    case FFP_COLOR_ARRAY:         return &arr_color;
    case FFP_TEXTURE_COORD_ARRAY: return &arr_tc[cli_unit];
    default:                      ffp_fail(fn, array);
    }
}

void ffp_glEnableClientState(unsigned array)
{
    array_of("glEnableClientState", array)->enabled = 1;
}

void ffp_glDisableClientState(unsigned array)
{
    array_of("glDisableClientState", array)->enabled = 0;
}

static size_t type_bytes(GLenum t)
{
    return t == GL_UNSIGNED_BYTE ? 1 : t == GL_SHORT ? 2 : 4;
}

static size_t arr_elem(const Arr *a)     /* bytes of one element */
{
    return (size_t)a->size * type_bytes(a->type);
}

static size_t arr_stride(const Arr *a)   /* bytes between elements */
{
    return a->stride ? (size_t)a->stride : arr_elem(a);
}

/* ---- attribute binding: arrays are re-pointed only when they changed ---------------------------------------------- */

typedef struct {
    int enabled;
    int valid;                           /* the pointer fields below are what WebGL has */
    GLuint buf;
    GLint size;
    GLenum type;
    GLboolean norm;
    GLsizei stride;
    uintptr_t off;
    int cv_valid;                        /* cv is the generic value WebGL has */
    float cv[4];
} AttrShadow;
static AttrShadow ash[NATTR];

static void attr_array(int i, GLuint buf, GLint size, GLenum type, GLboolean norm, GLsizei stride, uintptr_t off)
{
    AttrShadow *s = &ash[i];
    if (!s->enabled) {
        glEnableVertexAttribArray(i);
        s->enabled = 1;
    }
    if (s->valid && s->buf == buf && s->size == size && s->type == type && s->norm == norm && s->stride == stride &&
        s->off == off)
        return;
    bind_array_buffer(buf);
    glVertexAttribPointer(i, size, type, norm, stride, (const void *)off);
    s->valid = 1;
    s->buf = buf;
    s->size = size;
    s->type = type;
    s->norm = norm;
    s->stride = stride;
    s->off = off;
}

static void attr_const(int i, const float *v)
{
    AttrShadow *s = &ash[i];
    if (s->enabled) {
        glDisableVertexAttribArray(i);
        s->enabled = 0;
    }
    if (s->cv_valid && !memcmp(s->cv, v, 4 * sizeof(float))) return;
    glVertexAttrib4f(i, v[0], v[1], v[2], v[3]);
    memcpy(s->cv, v, 4 * sizeof(float));
    s->cv_valid = 1;
}

/* ---- drawing -------------------------------------------------------------------------------------------------- */

/* uploads the matrices and the state of the pipeline to the program; fn names the draw call in failures */
static void prepare_draw(const char *fn)
{
    float mvp[16];
    const float *mv = mv_stack[mv_top];
    mat_mul(mvp, proj_stack[proj_top], mv);
    uni_m4(&u_mvp, mvp);
    float eyez[4] = { mv[2], mv[6], mv[10], mv[14] };
    uni_4f(&u_eyez, eyez);
    uni_m4(&u_tm0, tex_stack[0][tex_top[0]]);
    uni_m4(&u_tm1, tex_stack[1][tex_top[1]]);
    uni_1i(&u_env0, env_code(0, fn));
    uni_1i(&u_env1, env_code(1, fn));
    int atest = en_alpha && alpha_func_set;          /* before glAlphaFunc the function is GL_ALWAYS */
    uni_1i(&u_atest, atest);
    if (atest) uni_1f(&u_aref, alpha_ref);
    if (en_fog && fog_mode != GL_LINEAR) ffp_fail("draw with fog and GL_FOG_MODE", fog_mode);
    uni_1i(&u_fog, en_fog);
    if (en_fog) {
        float span = fog_end - fog_start;
        float fogr[2] = { fog_end, span != 0.0f ? 1.0f / span : 1.0e30f };
        uni_4f(&u_fogc, fog_color);
        uni_2f(&u_fogr, fogr);
    }
}

static void grow_quad_indices(int quads)
{
    if (quads <= quad_cap) return;
    int cap = quad_cap ? quad_cap : 1024;
    while (cap < quads) cap *= 2;
    uint32_t *idx = malloc((size_t)cap * 6 * sizeof(uint32_t));
    if (!idx) ffp_fail("out of memory for the quad index buffer, quads", (unsigned)cap);
    for (int q = 0; q < cap; q++) {
        uint32_t v = (uint32_t)q * 4;
        idx[q * 6 + 0] = v;
        idx[q * 6 + 1] = v + 1;
        idx[q * 6 + 2] = v + 2;
        idx[q * 6 + 3] = v;
        idx[q * 6 + 4] = v + 2;
        idx[q * 6 + 5] = v + 3;
    }
    glBufferData(GL_ELEMENT_ARRAY_BUFFER, (GLsizeiptr)((size_t)cap * 6 * sizeof(uint32_t)), idx, GL_STATIC_DRAW);
    free(idx);
    quad_cap = cap;
}

static void submit(unsigned mode, int count)       /* count: whole primitives, attributes already bound */
{
    if (mode == FFP_QUADS) {
        int quads = count / 4;
        grow_quad_indices(quads);
        glDrawElements(GL_TRIANGLES, quads * 6, GL_UNSIGNED_INT, (const void *)0);
    } else {
        glDrawArrays(mode, 0, count);
    }
}

static int whole_primitives(const char *fn, unsigned mode, int count)
{
    switch (mode) {
    case FFP_QUADS:    return count & ~3;
    case GL_LINES:     return count & ~1;
    case GL_TRIANGLES: return count - count % 3;
    default:           ffp_fail(fn, mode);
    }
}

/* the bytes of a client array a draw of `count` vertices reads */
static size_t region_bytes(const Arr *a, int count)
{
    return (size_t)(count - 1) * arr_stride(a) + arr_elem(a);
}

void ffp_glDrawArrays(unsigned mode, int first, int count)
{
    need_gl();
    if (imm_mode) ffp_fail("glDrawArrays inside glBegin", mode);
    count = whole_primitives("glDrawArrays", mode, count > 0 ? count : 0);
    if (first < 0 || count == 0 || !arr_vertex.enabled) return;   /* no vertex array: no vertices */
    prepare_draw("glDrawArrays");

    /* the arrays this draw reads: texture coordinates only for a unit that is textured */
    const Arr *use[NATTR] = {
        &arr_vertex,
        arr_color.enabled ? &arr_color : NULL,
        (arr_tc[0].enabled && en_tex[0]) ? &arr_tc[0] : NULL,
        (arr_tc[1].enabled && en_tex[1]) ? &arr_tc[1] : NULL,
    };

    for (int i = 0; i < NATTR; i++)      /* an array enabled before its pointer was set has nothing to read */
        if (use[i] && (!use[i]->size || (!use[i]->buf && !use[i]->ptr)))
            ffp_fail("glDrawArrays with an enabled array that has no pointer, attribute", (unsigned)i);

    /* arrays in guest memory are copied to the streaming buffer: only the vertices [first, first + count) */
    size_t stream_off[NATTR] = { 0, 0, 0, 0 };
    size_t total = 0;
    for (int i = 0; i < NATTR; i++) {
        if (!use[i] || use[i]->buf) continue;
        stream_off[i] = (total + 3) & ~(size_t)3;
        total = stream_off[i] + region_bytes(use[i], count);
    }
    if (total) {
        bind_array_buffer(stream_vbo);
        glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)total, NULL, GL_STREAM_DRAW);
        for (int i = 0; i < NATTR; i++) {
            if (!use[i] || use[i]->buf) continue;
            const void *src = (const void *)(use[i]->ptr + (uintptr_t)first * arr_stride(use[i]));
            glBufferSubData(GL_ARRAY_BUFFER, (GLintptr)stream_off[i], (GLsizeiptr)region_bytes(use[i], count), src);
        }
    }

    for (int i = 0; i < NATTR; i++) {
        const Arr *a = use[i];
        if (a) {
            GLuint buf = a->buf ? a->buf : stream_vbo;
            uintptr_t off = a->buf ? a->ptr + (uintptr_t)first * arr_stride(a) : stream_off[i];
            attr_array(i, buf, a->size, a->type, a->type == GL_UNSIGNED_BYTE, a->stride, off);
        } else if (i == LOC_COLOR) {
            attr_const(i, cur_color);
        } else {
            float tc[4] = { cur_tc[i - LOC_TC0][0], cur_tc[i - LOC_TC0][1], 0.0f, 1.0f };
            attr_const(i, tc);
        }
    }
    submit(mode, count);
}

/* ---- glBegin / glEnd -------------------------------------------------------------------------------------------- */

void ffp_glBegin(unsigned mode)
{
    if (mode != FFP_QUADS && mode != GL_LINES) ffp_fail("glBegin", mode);
    if (imm_mode) ffp_fail("glBegin inside glBegin", mode);
    imm_mode = mode;
    imm_n = 0;
}

static void imm_vertex(const char *fn, float x, float y, float z)
{
    if (!imm_mode) ffp_fail(fn, 0);
    if (imm_n == imm_cap) {
        size_t cap = imm_cap ? imm_cap * 2 : 1024;
        Vtx *v = realloc(imm_v, cap * sizeof(Vtx));
        if (!v) ffp_fail("glVertex out of memory, vertices", (unsigned)cap);
        imm_v = v;
        imm_cap = cap;
    }
    Vtx *v = &imm_v[imm_n++];
    v->p[0] = x;
    v->p[1] = y;
    v->p[2] = z;
    memcpy(v->c, cur_color, sizeof v->c);
    memcpy(v->t0, cur_tc[0], sizeof v->t0);
    memcpy(v->t1, cur_tc[1], sizeof v->t1);
}

void ffp_glVertex3f(float x, float y, float z)
{
    imm_vertex("glVertex3f outside glBegin", x, y, z);
}

void ffp_glVertex2f(float x, float y)
{
    imm_vertex("glVertex2f outside glBegin", x, y, 0.0f);
}

void ffp_glVertex2i(int x, int y)
{
    imm_vertex("glVertex2i outside glBegin", (float)x, (float)y, 0.0f);
}

void ffp_glEnd(void)
{
    need_gl();
    if (!imm_mode) ffp_fail("glEnd without glBegin", 0);
    unsigned mode = imm_mode;
    imm_mode = 0;
    int count = whole_primitives("glEnd", mode, (int)imm_n);
    imm_n = 0;
    if (count == 0) return;
    prepare_draw("glEnd");

    bind_array_buffer(stream_vbo);
    glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)((size_t)count * sizeof(Vtx)), imm_v, GL_STREAM_DRAW);
    attr_array(LOC_POS, stream_vbo, 3, GL_FLOAT, GL_FALSE, sizeof(Vtx), offsetof(Vtx, p));
    attr_array(LOC_COLOR, stream_vbo, 4, GL_FLOAT, GL_FALSE, sizeof(Vtx), offsetof(Vtx, c));
    static const float zero_tc[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    if (en_tex[0]) attr_array(LOC_TC0, stream_vbo, 2, GL_FLOAT, GL_FALSE, sizeof(Vtx), offsetof(Vtx, t0));
    else attr_const(LOC_TC0, zero_tc);
    if (en_tex[1]) attr_array(LOC_TC1, stream_vbo, 2, GL_FLOAT, GL_FALSE, sizeof(Vtx), offsetof(Vtx, t1));
    else attr_const(LOC_TC1, zero_tc);
    submit(mode, count);
}
