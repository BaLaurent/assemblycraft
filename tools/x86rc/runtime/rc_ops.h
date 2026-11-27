/* rc_ops.h - the instruction helpers that the C emitted by tools/x86rc/semantics.py calls. Included at the end of
 * rc.h, so everything rc.h declares (RC_CPU, rc_ldN/rc_stN, rc_f32/rc_f64, rc_fault, ...) is visible here.
 *
 * Conventions:
 *  - every helper is static inline and prefixed rc_;
 *  - an xmm register is a pair of uint64_t halves; the scalar helpers take and return the low half "lo", so the
 *    bits above the operand are preserved by construction (the high half is never touched);
 *  - float and double arithmetic is IEEE binary32/binary64 in C, i.e. SSE; x87 registers are doubles (rc.h);
 *  - a helper never takes the address of a guest register local, so generated code keeps registers in machine
 *    registers. */
#ifndef RC_OPS_H
#define RC_OPS_H
#include "rc.h"   /* a no-op when rc.h included this file; makes the header usable on its own */
#include <math.h>

/* ---------------------------------------------------------------------------------------------------------
 * flags
 * ------------------------------------------------------------------------------------------------------ */

/* PF: 1 when the low byte of v holds an even number of set bits. */
static inline uint8_t rc_pf(uint64_t v) { return (uint8_t)!__builtin_parity((unsigned)(v & 0xffu)); }

/* ---------------------------------------------------------------------------------------------------------
 * SSE scalar arithmetic: lo' = f(lo, src). *ss keeps bits 32..63 of lo, *sd replaces all of lo.
 * ------------------------------------------------------------------------------------------------------ */

static inline uint64_t rc_merge32(uint64_t old, uint32_t v) { return (old & 0xffffffff00000000ull) | v; }

static inline uint64_t rc_addss(uint64_t d, uint64_t s) { return rc_merge32(d, rc_bits32(rc_f32(d) + rc_f32(s))); }
static inline uint64_t rc_subss(uint64_t d, uint64_t s) { return rc_merge32(d, rc_bits32(rc_f32(d) - rc_f32(s))); }
static inline uint64_t rc_mulss(uint64_t d, uint64_t s) { return rc_merge32(d, rc_bits32(rc_f32(d) * rc_f32(s))); }
static inline uint64_t rc_divss(uint64_t d, uint64_t s) { return rc_merge32(d, rc_bits32(rc_f32(d) / rc_f32(s))); }
static inline uint64_t rc_sqrtss(uint64_t d, uint64_t s) { return rc_merge32(d, rc_bits32(sqrtf(rc_f32(s)))); }
/* minss/maxss: the second operand wins when either is NaN or both are zeros of either sign. */
static inline uint64_t rc_minss(uint64_t d, uint64_t s)
{
    float a = rc_f32(d), b = rc_f32(s);
    return rc_merge32(d, rc_bits32(a < b ? a : b));
}
static inline uint64_t rc_maxss(uint64_t d, uint64_t s)
{
    float a = rc_f32(d), b = rc_f32(s);
    return rc_merge32(d, rc_bits32(a > b ? a : b));
}

static inline uint64_t rc_addsd(uint64_t d, uint64_t s) { return rc_bits64(rc_f64(d) + rc_f64(s)); }
static inline uint64_t rc_subsd(uint64_t d, uint64_t s) { return rc_bits64(rc_f64(d) - rc_f64(s)); }
static inline uint64_t rc_mulsd(uint64_t d, uint64_t s) { return rc_bits64(rc_f64(d) * rc_f64(s)); }
static inline uint64_t rc_divsd(uint64_t d, uint64_t s) { return rc_bits64(rc_f64(d) / rc_f64(s)); }
static inline uint64_t rc_minsd(uint64_t d, uint64_t s)
{
    double a = rc_f64(d), b = rc_f64(s);
    return rc_bits64(a < b ? a : b);
}
static inline uint64_t rc_maxsd(uint64_t d, uint64_t s)
{
    double a = rc_f64(d), b = rc_f64(s);
    return rc_bits64(a > b ? a : b);
}

/* cmpltss / cmpunordss: an all-ones or all-zero low dword (a NaN operand makes "less than" false). */
static inline uint64_t rc_cmpltss(uint64_t d, uint64_t s)
{
    return rc_merge32(d, rc_f32(d) < rc_f32(s) ? 0xffffffffu : 0u);
}
static inline uint64_t rc_cmpunordss(uint64_t d, uint64_t s)
{
    return rc_merge32(d, __builtin_isunordered(rc_f32(d), rc_f32(s)) ? 0xffffffffu : 0u);
}

/* ---------------------------------------------------------------------------------------------------------
 * SSE conversions. The integer-indefinite result (0x80000000 / 0x8000000000000000) stands for NaN and every
 * out-of-range value. Rounding conversions use round-to-nearest-even, the MXCSR default the game never changes.
 * ------------------------------------------------------------------------------------------------------ */

static inline uint64_t rc_cvtss2sd(uint64_t s) { return rc_bits64((double)rc_f32(s)); }
static inline uint64_t rc_cvtsd2ss(uint64_t d, uint64_t s) { return rc_merge32(d, rc_bits32((float)rc_f64(s))); }
static inline uint64_t rc_cvtsi2ss(uint64_t d, int64_t s) { return rc_merge32(d, rc_bits32((float)s)); }
static inline uint64_t rc_cvtsi2sd(int64_t s) { return rc_bits64((double)s); }

static inline uint32_t rc_cvttss2si32(uint64_t s)
{
    float f = rc_f32(s);
    return (f >= -2147483648.0f && f < 2147483648.0f) ? (uint32_t)(int32_t)f : 0x80000000u;
}
static inline uint64_t rc_cvttss2si64(uint64_t s)
{
    float f = rc_f32(s);
    return (f >= -9223372036854775808.0f && f < 9223372036854775808.0f) ? (uint64_t)(int64_t)f
                                                                          : 0x8000000000000000ull;
}
static inline uint32_t rc_cvttsd2si32(uint64_t s)
{
    double d = rc_f64(s);
    return (d > -2147483649.0 && d < 2147483648.0) ? (uint32_t)(int32_t)d : 0x80000000u;
}
static inline uint64_t rc_cvttsd2si64(uint64_t s)
{
    double d = rc_f64(s);
    return (d >= -9223372036854775808.0 && d < 9223372036854775808.0) ? (uint64_t)(int64_t)d
                                                                       : 0x8000000000000000ull;
}
static inline uint32_t rc_cvtss2si32(uint64_t s)
{
    float f = nearbyintf(rc_f32(s));
    return (f >= -2147483648.0f && f < 2147483648.0f) ? (uint32_t)(int32_t)f : 0x80000000u;
}
static inline uint64_t rc_cvtss2si64(uint64_t s)
{
    float f = nearbyintf(rc_f32(s));
    return (f >= -9223372036854775808.0f && f < 9223372036854775808.0f) ? (uint64_t)(int64_t)f
                                                                          : 0x8000000000000000ull;
}
static inline uint32_t rc_cvtsd2si32(uint64_t s)
{
    double d = nearbyint(rc_f64(s));
    return (d >= -2147483648.0 && d < 2147483648.0) ? (uint32_t)(int32_t)d : 0x80000000u;
}
static inline uint64_t rc_cvtsd2si64(uint64_t s)
{
    double d = nearbyint(rc_f64(s));
    return (d >= -9223372036854775808.0 && d < 9223372036854775808.0) ? (uint64_t)(int64_t)d
                                                                       : 0x8000000000000000ull;
}

/* roundss/roundsd imm8: bit 2 set = the MXCSR mode (nearest-even); else bits 1:0 = 0 nearest, 1 down, 2 up,
 * 3 toward zero. Bit 3 only suppresses the inexact exception. */
static inline float rc_round_f32(float x, unsigned imm)
{
    switch ((imm & 4u) ? 0u : (imm & 3u)) {
    case 0: return nearbyintf(x);
    case 1: return floorf(x);
    case 2: return ceilf(x);
    default: return truncf(x);
    }
}
static inline double rc_round_f64(double x, unsigned imm)
{
    switch ((imm & 4u) ? 0u : (imm & 3u)) {
    case 0: return nearbyint(x);
    case 1: return floor(x);
    case 2: return ceil(x);
    default: return trunc(x);
    }
}
static inline uint64_t rc_roundss(uint64_t d, uint64_t s, unsigned imm)
{
    return rc_merge32(d, rc_bits32(rc_round_f32(rc_f32(s), imm)));
}
static inline uint64_t rc_roundsd(uint64_t s, unsigned imm) { return rc_bits64(rc_round_f64(rc_f64(s), imm)); }

/* ---------------------------------------------------------------------------------------------------------
 * SSE integer: one 64-bit half at a time.
 * ------------------------------------------------------------------------------------------------------ */

/* pcmpeqb: 0xff in every byte where a and b agree, else 0x00. */
static inline uint64_t rc_pcmpeqb(uint64_t a, uint64_t b)
{
    uint64_t x = a ^ b;                                            /* a zero byte where the bytes agree */
    uint64_t nz = ((x & 0x7f7f7f7f7f7f7f7full) + 0x7f7f7f7f7f7f7f7full) | x;   /* bit 7 set where the byte is not 0 */
    return ((~nz & 0x8080808080808080ull) >> 7) * 0xffu;
}

/* pmovmskb: bit i of the result is the top bit of byte i of the 128-bit value hi:lo. */
static inline uint32_t rc_pmovmskb(uint64_t lo, uint64_t hi)
{
    uint32_t l = (uint32_t)(((lo & 0x8080808080808080ull) * 0x0002040810204081ull) >> 56);
    uint32_t h = (uint32_t)(((hi & 0x8080808080808080ull) * 0x0002040810204081ull) >> 56);
    return l | (h << 8);
}

/* ---------------------------------------------------------------------------------------------------------
 * 128-bit division: the caller has checked divisor != 0 and hi < divisor, so the quotient fits in 64 bits.
 * ------------------------------------------------------------------------------------------------------ */

static inline uint64_t rc_divq64(uint64_t hi, uint64_t lo, uint64_t d)
{
    if (hi == 0) return lo / d;
    return (uint64_t)((((unsigned __int128)hi << 64) | lo) / d);
}
static inline uint64_t rc_divr64(uint64_t hi, uint64_t lo, uint64_t d)
{
    if (hi == 0) return lo % d;
    return (uint64_t)((((unsigned __int128)hi << 64) | lo) % d);
}

/* ---------------------------------------------------------------------------------------------------------
 * bt / bts / btr on a memory bit string with a register offset: the unit (2^lg bits wide) that holds the bit is
 * at a + (signed off >> lg) * (2^lg / 8); the bit inside it is off & (2^lg - 1).
 * ------------------------------------------------------------------------------------------------------ */

static inline uint64_t rc_bt_unit(uint64_t a, int64_t off, unsigned lg)
{
    return a + (uint64_t)((off >> lg) * (int64_t)(1u << (lg - 3)));
}

/* ---------------------------------------------------------------------------------------------------------
 * xchg with a memory operand: atomic on the native build (xchg is implicitly locked), a plain swap on the web
 * build, which has one thread.
 * ------------------------------------------------------------------------------------------------------ */

static inline uint32_t rc_xchg32(uint64_t a, uint32_t v)
{
#ifdef RC_WEB
    uint32_t old = rc_ld32(a);
    rc_st32(a, v);
    return old;
#else
    return __atomic_exchange_n((uint32_t *)(uintptr_t)a, v, __ATOMIC_SEQ_CST);
#endif
}

/* ---------------------------------------------------------------------------------------------------------
 * string instructions with a rep prefix (DF is always 0: forward).
 * ------------------------------------------------------------------------------------------------------ */

/* rep movs: copy `bytes` (= count * element size sz) from src to dst. When dst lies inside the source range
 * ahead of src the architecture copies element by element in order, which replicates the source pattern;
 * everywhere else memmove gives the same result. */
static inline void rc_rep_movs(uint64_t dst, uint64_t src, uint64_t bytes, unsigned sz)
{
    if (dst > src && dst - src < bytes) {
        uint64_t i;
        switch (sz) {
        case 1:
            for (i = 0; i < bytes; i++) rc_st8(dst + i, rc_ld8(src + i));
            break;
        case 4:
            for (i = 0; i < bytes; i += 4) rc_st32(dst + i, rc_ld32(src + i));
            break;
        default:
            for (i = 0; i < bytes; i += 8) rc_st64(dst + i, rc_ld64(src + i));
            break;
        }
    } else {
        memmove((void *)(uintptr_t)dst, (const void *)(uintptr_t)src, (size_t)bytes);
    }
}

/* rep stos: store `n` elements of the accumulator's low bytes at dst. */
static inline void rc_rep_stos8(uint64_t dst, uint8_t v, uint64_t n)
{
    memset((void *)(uintptr_t)dst, v, (size_t)n);
}
static inline void rc_rep_stos32(uint64_t dst, uint32_t v, uint64_t n)
{
    uint64_t i;
    if (v == 0) { memset((void *)(uintptr_t)dst, 0, (size_t)(n * 4)); return; }
    for (i = 0; i < n; i++) rc_st32(dst + i * 4, v);
}
static inline void rc_rep_stos64(uint64_t dst, uint64_t v, uint64_t n)
{
    uint64_t i;
    if (v == 0) { memset((void *)(uintptr_t)dst, 0, (size_t)(n * 8)); return; }
    for (i = 0; i < n; i++) rc_st64(dst + i * 8, v);
}

/* ---------------------------------------------------------------------------------------------------------
 * x87: the register stack lives in RC_CPU (st[], ftop; ST(i) = st[(ftop + i) & 7]) as doubles.
 * ------------------------------------------------------------------------------------------------------ */

#define RC_X87_ST(i) (RC_CPU->st[(RC_CPU->ftop + (unsigned)(i)) & 7u])

static inline void rc_x87_push(double v)
{
    RC_CPU->ftop = (RC_CPU->ftop + 7u) & 7u;
    RC_CPU->st[RC_CPU->ftop] = v;
}
static inline void rc_x87_pop(void) { RC_CPU->ftop = (RC_CPU->ftop + 1u) & 7u; }

static inline void rc_x87_fld_m32(uint64_t bits) { rc_x87_push((double)rc_f32(bits)); }
static inline void rc_x87_fld_st(unsigned i)
{
    double v = RC_X87_ST(i);
    rc_x87_push(v);
}
static inline void rc_x87_fld1(void) { rc_x87_push(1.0); }
static inline void rc_x87_fmul_m64(uint64_t bits) { RC_X87_ST(0) *= rc_f64(bits); }
/* fstp m32: the float bits of ST(0), then pop. */
static inline uint32_t rc_x87_fstp_m32(void)
{
    uint32_t b = rc_bits32((float)RC_X87_ST(0));
    rc_x87_pop();
    return b;
}
/* fstp st(i): ST(i) = ST(0), then pop (i is relative to the stack before the pop). */
static inline void rc_x87_fstp_st(unsigned i)
{
    double v = RC_X87_ST(0);
    RC_X87_ST(i) = v;
    rc_x87_pop();
}
static inline void rc_x87_fxch(unsigned i)
{
    double t = RC_X87_ST(0);
    RC_X87_ST(0) = RC_X87_ST(i);
    RC_X87_ST(i) = t;
}
/* faddp st(i),st: ST(i) += ST(0), then pop. */
static inline void rc_x87_faddp(unsigned i)
{
    RC_X87_ST(i) += RC_X87_ST(0);
    rc_x87_pop();
}
/* fsub st(a),st(b): ST(a) -= ST(b). */
static inline void rc_x87_fsub(unsigned a, unsigned b) { RC_X87_ST(a) -= RC_X87_ST(b); }
/* fsincos: ST(0) = sin, then push cos (afterwards ST(0) = cos, ST(1) = sin). */
static inline void rc_x87_fsincos(void)
{
    double x = RC_X87_ST(0);
    RC_X87_ST(0) = sin(x);
    rc_x87_push(cos(x));
}
/* fpatan: ST(1) = atan2(ST(1), ST(0)), then pop. */
static inline void rc_x87_fpatan(void)
{
    double r = atan2(RC_X87_ST(1), RC_X87_ST(0));
    rc_x87_pop();
    RC_X87_ST(0) = r;
}
/* f2xm1: ST(0) = 2^ST(0) - 1 (expm1 keeps the precision that exp2(x) - 1 loses near 0). */
static inline void rc_x87_f2xm1(void) { RC_X87_ST(0) = expm1(RC_X87_ST(0) * 0.693147180559945309417232121458); }
/* fscale: ST(0) *= 2^trunc(ST(1)). */
static inline void rc_x87_fscale(void)
{
    double s = RC_X87_ST(1);
    if (s != s) { RC_X87_ST(0) = s; return; }
    RC_X87_ST(0) = ldexp(RC_X87_ST(0), s >= 2147483647.0 ? 2147483647 : s <= -2147483648.0 ? -2147483647 - 1 : (int)s);
}
/* frndint: round to an integer in the current mode (nearest-even). */
static inline void rc_x87_frndint(void) { RC_X87_ST(0) = nearbyint(RC_X87_ST(0)); }

#endif
