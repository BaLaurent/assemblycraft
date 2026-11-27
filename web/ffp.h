/* ffp.h - the fixed-function OpenGL subset of the web build (web/web_gl.c, over WebGL 2).
 * Every function the game imports from OpenGL is bound to the ffp_<name> function below through web/externs.def
 * (`web=ffp_<name>`). The C types are exactly tools/x86rc/externs.py CTYPE of the kinds declared there, which is
 * what the generated bridges (bridges_web.c) use: u8 -> unsigned char, ssize -> intptr_t, ptr -> void *.
 * Pointers are plain wasm addresses: guest memory is identity-mapped, so a guest address is a C pointer.
 * Anything outside the subset (an enum, a mode, a state combination, a matrix stack over or underflow) calls
 * ffp_fail, which prints `ffp: unsupported <what> 0x<value>` and aborts. */
#ifndef FFP_H
#define FFP_H
#include <stdint.h>

void ffp_fail(const char *fn, unsigned value) __attribute__((noreturn));

void ffp_glActiveTexture(unsigned texture);
void ffp_glAlphaFunc(unsigned func, float ref);
void ffp_glBegin(unsigned mode);
void ffp_glBindBuffer(unsigned target, unsigned buffer);
void ffp_glBindTexture(unsigned target, unsigned texture);
void ffp_glBlendFunc(unsigned sfactor, unsigned dfactor);
void ffp_glBufferData(unsigned target, intptr_t size, void *data, unsigned usage);
void ffp_glClear(unsigned mask);
void ffp_glClearColor(float red, float green, float blue, float alpha);
void ffp_glClientActiveTexture(unsigned texture);
void ffp_glColor3f(float red, float green, float blue);
void ffp_glColor4f(float red, float green, float blue, float alpha);
void ffp_glColor4ub(unsigned char red, unsigned char green, unsigned char blue, unsigned char alpha);
void ffp_glColorPointer(int size, unsigned type, int stride, void *pointer);
void ffp_glDepthMask(unsigned char flag);
void ffp_glDisable(unsigned cap);
void ffp_glDisableClientState(unsigned array);
void ffp_glDrawArrays(unsigned mode, int first, int count);
void ffp_glEnable(unsigned cap);
void ffp_glEnableClientState(unsigned array);
void ffp_glEnd(void);
void ffp_glFogf(unsigned pname, float param);
void ffp_glFogfv(unsigned pname, void *params);
void ffp_glFogi(unsigned pname, int param);
void ffp_glFrustum(double left, double right, double bottom, double top, double near_val, double far_val);
void ffp_glGenBuffers(int n, void *buffers);
void ffp_glGenTextures(int n, void *textures);
void ffp_glGetFloatv(unsigned pname, void *params);
unsigned char ffp_glIsEnabled(unsigned cap);
void ffp_glLineWidth(float width);
void ffp_glLoadIdentity(void);
void ffp_glMatrixMode(unsigned mode);
void ffp_glMultiTexCoord2f(unsigned target, float s, float t);
void ffp_glOrtho(double left, double right, double bottom, double top, double near_val, double far_val);
void ffp_glPixelStorei(unsigned pname, int param);
void ffp_glPopMatrix(void);
void ffp_glPushMatrix(void);
void ffp_glRotatef(float angle, float x, float y, float z);
void ffp_glScalef(float x, float y, float z);
void ffp_glScissor(int x, int y, int width, int height);
void ffp_glTexCoord2i(int s, int t);
void ffp_glTexCoordPointer(int size, unsigned type, int stride, void *pointer);
void ffp_glTexEnvi(unsigned target, unsigned pname, int param);
void ffp_glTexImage2D(unsigned target, int level, int internalformat, int width, int height, int border,
                      unsigned format, unsigned type, void *pixels);
void ffp_glTexParameteri(unsigned target, unsigned pname, int param);
void ffp_glTranslatef(float x, float y, float z);
void ffp_glVertex2f(float x, float y);
void ffp_glVertex2i(int x, int y);
void ffp_glVertex3f(float x, float y, float z);
void ffp_glVertexPointer(int size, unsigned type, int stride, void *pointer);
void ffp_glViewport(int x, int y, int width, int height);

#endif
