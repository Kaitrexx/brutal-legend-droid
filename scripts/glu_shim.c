#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef unsigned int GLenum;
typedef unsigned char GLboolean;
typedef int GLint;
typedef int GLsizei;
typedef float GLfloat;
typedef double GLdouble;

const unsigned char* gluErrorString(GLenum errorCode) {
    (void)errorCode;
    return (const unsigned char*)"no error";
}

const unsigned char* gluGetString(GLenum name) {
    if (name == 100800) return (const unsigned char*)"1.3";
    return (const unsigned char*)"";
}

void gluOrtho2D(GLdouble left, GLdouble right, GLdouble bottom, GLdouble top) {
    (void)left; (void)right; (void)bottom; (void)top;
}

void gluPerspective(GLdouble fovy, GLdouble aspect, GLdouble zNear, GLdouble zFar) {
    (void)fovy; (void)aspect; (void)zNear; (void)zFar;
}

void gluLookAt(GLdouble eyeX, GLdouble eyeY, GLdouble eyeZ,
               GLdouble centerX, GLdouble centerY, GLdouble centerZ,
               GLdouble upX, GLdouble upY, GLdouble upZ) {
    (void)eyeX; (void)eyeY; (void)eyeZ;
    (void)centerX; (void)centerY; (void)centerZ;
    (void)upX; (void)upY; (void)upZ;
}

void gluPickMatrix(GLdouble x, GLdouble y, GLdouble delX, GLdouble delY, GLint* viewport) {
    (void)x; (void)y; (void)delX; (void)delY; (void)viewport;
}

GLint gluProject(GLdouble objX, GLdouble objY, GLdouble objZ,
                 const GLdouble* model, const GLdouble* proj, const GLint* view,
                 GLdouble* winX, GLdouble* winY, GLdouble* winZ) {
    (void)objX; (void)objY; (void)objZ; (void)model; (void)proj; (void)view;
    if (winX) *winX = 0.0;
    if (winY) *winY = 0.0;
    if (winZ) *winZ = 0.0;
    return 1;
}

GLint gluUnProject(GLdouble winX, GLdouble winY, GLdouble winZ,
                   const GLdouble* model, const GLdouble* proj, const GLint* view,
                   GLdouble* objX, GLdouble* objY, GLdouble* objZ) {
    (void)winX; (void)winY; (void)winZ; (void)model; (void)proj; (void)view;
    if (objX) *objX = 0.0;
    if (objY) *objY = 0.0;
    if (objZ) *objZ = 0.0;
    return 1;
}

GLint gluScaleImage(GLenum format, GLsizei wIn, GLsizei hIn, GLenum typeIn, const void* dataIn,
                    GLsizei wOut, GLsizei hOut, GLenum typeOut, void* dataOut) {
    (void)format; (void)wIn; (void)hIn; (void)typeIn; (void)dataIn;
    (void)wOut; (void)hOut; (void)typeOut; (void)dataOut;
    return 0;
}

GLint gluBuild2DMipmaps(GLenum target, GLint internalFormat, GLsizei width, GLsizei height,
                        GLenum format, GLenum type, const void* data) {
    (void)target; (void)internalFormat; (void)width; (void)height;
    (void)format; (void)type; (void)data;
    return 0;
}

GLint gluBuild1DMipmaps(GLenum target, GLint internalFormat, GLsizei width,
                        GLenum format, GLenum type, const void* data) {
    (void)target; (void)internalFormat; (void)width; (void)format; (void)type; (void)data;
    return 0;
}

void* gluNewQuadric(void) { return calloc(1, 64); }
void gluDeleteQuadric(void* q) { free(q); }
void gluQuadricNormals(void* q, GLenum n) { (void)q; (void)n; }
void gluQuadricTexture(void* q, GLboolean t) { (void)q; (void)t; }
void gluQuadricOrientation(void* q, GLenum o) { (void)q; (void)o; }
void gluQuadricDrawStyle(void* q, GLenum s) { (void)q; (void)s; }
void gluSphere(void* q, GLdouble r, GLint sl, GLint st) { (void)q; (void)r; (void)sl; (void)st; }
void gluCylinder(void* q, GLdouble b, GLdouble t, GLdouble h, GLint sl, GLint st) {
    (void)q; (void)b; (void)t; (void)h; (void)sl; (void)st;
}
void gluDisk(void* q, GLdouble inR, GLdouble outR, GLint sl, GLint l) {
    (void)q; (void)inR; (void)outR; (void)sl; (void)l;
}
void* gluNewTess(void) { return calloc(1, 64); }
void gluDeleteTess(void* t) { free(t); }
void gluTessCallback(void* t, GLenum which, void (*fn)(void)) { (void)t; (void)which; (void)fn; }
void gluTessBeginPolygon(void* t, void* data) { (void)t; (void)data; }
void gluTessEndPolygon(void* t) { (void)t; }
void gluTessBeginContour(void* t) { (void)t; }
void gluTessEndContour(void* t) { (void)t; }
void gluTessVertex(void* t, GLdouble* loc, void* data) { (void)t; (void)loc; (void)data; }
void gluTessProperty(void* t, GLenum w, GLdouble d) { (void)t; (void)w; (void)d; }
