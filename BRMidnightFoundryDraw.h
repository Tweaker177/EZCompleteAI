// BRMidnightFoundryDraw.h
// EZCompleteUI — Midnight Foundry
//
// Plain-C CoreGraphics drawing for the Foundry symbols and bonus scene.
// Everything draws on a design grid (100x100 unless noted) with y pointing
// DOWN, which is what UIGraphicsImageRenderer gives you. It sticks to a small,
// orientation-independent subset of CoreGraphics (no CGContextAddArc, no
// shadows) so it renders identically everywhere.

#ifndef BRMidnightFoundryDraw_h
#define BRMidnightFoundryDraw_h

#include <math.h>
#include <stdint.h>
#ifndef MF_CGSHIM
#include <CoreGraphics/CoreGraphics.h>
#endif

typedef uint32_t mfc;
#define MF_R(h) ((CGFloat)(((h) >> 16) & 255) / 255.0)
#define MF_G(h) ((CGFloat)(((h) >> 8) & 255) / 255.0)
#define MF_B(h) ((CGFloat)((h) & 255) / 255.0)

#pragma mark - Primitives

static void mf_fill(CGContextRef c, mfc h, CGFloat a) { CGContextSetRGBFillColor(c, MF_R(h), MF_G(h), MF_B(h), a); }
static void mf_stroke(CGContextRef c, mfc h, CGFloat a, CGFloat w) {
    CGContextSetRGBStrokeColor(c, MF_R(h), MF_G(h), MF_B(h), a);
    CGContextSetLineWidth(c, w);
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextSetLineJoin(c, kCGLineJoinRound);
}

static void mf_rr(CGContextRef c, CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r) {
    r = fmin(r, fmin(w, h) / 2);
    CGContextMoveToPoint(c, x + r, y);
    CGContextAddArcToPoint(c, x + w, y, x + w, y + h, r);
    CGContextAddArcToPoint(c, x + w, y + h, x, y + h, r);
    CGContextAddArcToPoint(c, x, y + h, x, y, r);
    CGContextAddArcToPoint(c, x, y, x + w, y, r);
    CGContextClosePath(c);
}

static void mf_poly(CGContextRef c, const CGFloat *p, int n) {
    CGContextMoveToPoint(c, p[0], p[1]);
    for (int i = 1; i < n; i++) CGContextAddLineToPoint(c, p[i * 2], p[i * 2 + 1]);
    CGContextClosePath(c);
}

static CGColorSpaceRef mf_space(void) {
    static CGColorSpaceRef s;
    if (!s) s = CGColorSpaceCreateDeviceRGB();
    return s;
}

/// Linear gradient with evenly spaced stops, drawn across the current clip.
static void mf_lin(CGContextRef c, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, const mfc *cols, int n) {
    CGFloat comps[4 * 6], locs[6];
    if (n > 6) n = 6;
    for (int i = 0; i < n; i++) {
        comps[i * 4] = MF_R(cols[i]); comps[i * 4 + 1] = MF_G(cols[i]); comps[i * 4 + 2] = MF_B(cols[i]); comps[i * 4 + 3] = 1;
        locs[i] = n > 1 ? (CGFloat)i / (n - 1) : 0;
    }
    CGGradientRef g = CGGradientCreateWithColorComponents(mf_space(), comps, locs, (size_t)n);
    CGContextDrawLinearGradient(c, g, CGPointMake(x0, y0), CGPointMake(x1, y1), kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
}

/// Soft radial glow (colour fading to transparent). Needs no clip.
static void mf_glow(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, mfc h, CGFloat alpha) {
    CGFloat comps[8] = { MF_R(h), MF_G(h), MF_B(h), alpha, MF_R(h), MF_G(h), MF_B(h), 0 };
    CGFloat locs[2] = { 0, 1 };
    CGGradientRef g = CGGradientCreateWithColorComponents(mf_space(), comps, locs, 2);
    CGContextDrawRadialGradient(c, g, CGPointMake(cx, cy), 0, CGPointMake(cx, cy), r, 0);
    CGGradientRelease(g);
}

/// Radial two-colour fill, drawn across the current clip.
static void mf_rad(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, mfc inner, mfc outer) {
    CGFloat comps[8] = { MF_R(inner), MF_G(inner), MF_B(inner), 1, MF_R(outer), MF_G(outer), MF_B(outer), 1 };
    CGFloat locs[2] = { 0, 1 };
    CGGradientRef g = CGGradientCreateWithColorComponents(mf_space(), comps, locs, 2);
    CGContextDrawRadialGradient(c, g, CGPointMake(cx, cy), 0, CGPointMake(cx, cy), r, kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
}

static void mf_rr_lin(CGContextRef c, CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r, mfc a, mfc b, mfc rim, CGFloat line) {
    mfc cols[2] = { a, b };
    CGContextSaveGState(c);
    mf_rr(c, x, y, w, h, r); CGContextClip(c);
    mf_lin(c, x, y, x, y + h, cols, 2);
    CGContextRestoreGState(c);
    if (line > 0) { mf_rr(c, x, y, w, h, r); mf_stroke(c, rim, 1, line); CGContextStrokePath(c); }
}

static void mf_poly_lin(CGContextRef c, const CGFloat *p, int n, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, const mfc *cols, int nc, mfc rim, CGFloat line) {
    CGContextSaveGState(c);
    mf_poly(c, p, n); CGContextClip(c);
    mf_lin(c, x0, y0, x1, y1, cols, nc);
    CGContextRestoreGState(c);
    if (line > 0) { mf_poly(c, p, n); mf_stroke(c, rim, 1, line); CGContextStrokePath(c); }
}

static void mf_circle(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, mfc fill, CGFloat a) {
    mf_fill(c, fill, a);
    CGContextFillEllipseInRect(c, CGRectMake(cx - r, cy - r, r * 2, r * 2));
}

static void mf_line(CGContextRef c, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, mfc h, CGFloat a, CGFloat w) {
    mf_stroke(c, h, a, w);
    CGContextMoveToPoint(c, x0, y0); CGContextAddLineToPoint(c, x1, y1);
    CGContextStrokePath(c);
}

/// Polyline along a circle (degrees, y down). Avoids CGContextAddArc.
static void mf_arcline(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, CGFloat d0, CGFloat d1, mfc h, CGFloat w) {
    mf_stroke(c, h, 1, w);
    CGContextSetLineCap(c, kCGLineCapButt);
    int steps = 28;
    for (int i = 0; i <= steps; i++) {
        CGFloat a = (d0 + (d1 - d0) * i / steps) * M_PI / 180.0;
        CGFloat x = cx + r * cos(a), y = cy + r * sin(a);
        if (i == 0) CGContextMoveToPoint(c, x, y); else CGContextAddLineToPoint(c, x, y);
    }
    CGContextStrokePath(c);
}

/// Shared glossy plate for the reel symbols.
static void mf_plate(CGContextRef c, mfc top, mfc bottom, mfc rim) {
    mf_rr_lin(c, 5, 5, 90, 90, 19, top, bottom, rim, 3);
    CGContextSaveGState(c);
    mf_rr(c, 5, 5, 90, 90, 19); CGContextClip(c);
    CGFloat comps[8] = { 1, 1, 1, 0.20, 1, 1, 1, 0 }, locs[2] = { 0, 1 };
    CGGradientRef g = CGGradientCreateWithColorComponents(mf_space(), comps, locs, 2);
    CGContextDrawLinearGradient(c, g, CGPointMake(0, 5), CGPointMake(0, 48), 0);
    CGGradientRelease(g);
    CGContextRestoreGState(c);
    mf_rr(c, 9, 9, 82, 82, 16); mf_stroke(c, 0xFFFFFF, 0.14, 1); CGContextStrokePath(c);
}

static void mf_hex(CGFloat *out, CGFloat cx, CGFloat cy, CGFloat r, CGFloat startDeg) {
    for (int i = 0; i < 6; i++) {
        CGFloat a = (startDeg + 60 * i) * M_PI / 180.0;
        out[i * 2] = cx + r * cos(a); out[i * 2 + 1] = cy + r * sin(a);
    }
}

static void mf_spark(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, mfc h, CGFloat a) {
    CGFloat p[16] = { cx, cy - r, cx + r * .22, cy - r * .22, cx + r, cy, cx + r * .22, cy + r * .22,
                      cx, cy + r, cx - r * .22, cy + r * .22, cx - r, cy, cx - r * .22, cy - r * .22 };
    mf_fill(c, h, a); mf_poly(c, p, 8); CGContextFillPath(c);
}

#pragma mark - Reel symbols (100x100)

// 0 Rivet — steel hex bolt, the low pay.
static void mf_sym_rivet(CGContextRef c) {
    mf_plate(c, 0x44516E, 0x1C2335, 0x9FB4D6);
    CGFloat hx[12]; mf_hex(hx, 50, 52, 31, 0);
    mfc outer[3] = { 0xF1F5FB, 0x95A3BB, 0x56627C };
    mf_poly_lin(c, hx, 6, 24, 22, 76, 82, outer, 3, 0x232B3F, 2.5);
    CGFloat hi[12]; mf_hex(hi, 50, 52, 23, 0);
    mfc inner[2] = { 0x6C7A95, 0xE2E9F4 };
    mf_poly_lin(c, hi, 6, 30, 30, 70, 76, inner, 2, 0x39445C, 1.5);
    CGContextSaveGState(c);
    CGContextAddEllipseInRect(c, CGRectMake(36, 38, 28, 28)); CGContextClip(c);
    mf_rad(c, 44, 46, 26, 0xFFFFFF, 0x8794AD);
    CGContextRestoreGState(c);
    mf_stroke(c, 0x4A566E, 1, 1.5); CGContextStrokeEllipseInRect(c, CGRectMake(36, 38, 28, 28));
    mf_line(c, 43, 53, 57, 53, 0x2A3348, 0.85, 3);
    mf_line(c, 50, 46, 50, 60, 0x2A3348, 0.85, 3);
}

// 1 Copper Coil — wound wire.
static void mf_sym_coil(CGContextRef c) {
    mf_plate(c, 0x6A3A1E, 0x2A140A, 0xF09A58);
    mf_glow(c, 50, 52, 42, 0xFF8A3A, 0.28);
    mf_line(c, 12, 52, 28, 52, 0xC9D2E0, 1, 4);
    mf_line(c, 72, 52, 88, 52, 0xC9D2E0, 1, 4);
    for (int k = 0; k < 6; k++) {
        CGFloat x = 26 + k * 9.5;
        mf_stroke(c, 0x4A210C, 1, 9);  CGContextStrokeEllipseInRect(c, CGRectMake(x - 6, 28, 12, 48));
        mf_stroke(c, 0xE0823A, 1, 6);  CGContextStrokeEllipseInRect(c, CGRectMake(x - 6, 28, 12, 48));
        mf_stroke(c, 0xFFD2A0, 0.9, 1.8); CGContextStrokeEllipseInRect(c, CGRectMake(x - 7, 27.5, 12, 48));
    }
    mf_spark(c, 74, 26, 9, 0xFFF3A0, 1);
    mf_spark(c, 24, 76, 6, 0xFFF3A0, 0.9);
}

// 2 Gear — eight-tooth mint gear.
static void mf_sym_gear(CGContextRef c) {
    mf_plate(c, 0x23795C, 0x0B3025, 0x66F0BE);
    CGFloat p[64]; int n = 0;
    for (int k = 0; k < 8; k++) {
        CGFloat base = k * 45.0;
        CGFloat ang[4] = { base - 14, base - 8, base + 8, base + 14 };
        CGFloat rad[4] = { 24, 33, 33, 24 };
        for (int j = 0; j < 4; j++) {
            CGFloat a = ang[j] * M_PI / 180.0;
            p[n * 2] = 50 + rad[j] * cos(a); p[n * 2 + 1] = 50 + rad[j] * sin(a); n++;
        }
    }
    mfc body[3] = { 0xD9FFF0, 0x52D1A2, 0x1D7058 };
    mf_poly_lin(c, p, n, 22, 20, 78, 80, body, 3, 0x07271D, 2.5);
    CGContextSaveGState(c);
    CGContextAddEllipseInRect(c, CGRectMake(33, 33, 34, 34)); CGContextClip(c);
    mf_rad(c, 44, 42, 30, 0x2FA57C, 0x0F4A37);
    CGContextRestoreGState(c);
    mf_stroke(c, 0xB5FFE3, 0.9, 2); CGContextStrokeEllipseInRect(c, CGRectMake(33, 33, 34, 34));
    mf_circle(c, 50, 50, 8.5, 0x061D16, 1);
    mf_stroke(c, 0x7FFFD0, 1, 2); CGContextStrokeEllipseInRect(c, CGRectMake(41.5, 41.5, 17, 17));
    mf_line(c, 30, 28, 38, 24, 0xFFFFFF, 0.55, 2.5);
}

// 3 Crucible — steel pot of molten metal.
static void mf_sym_crucible(CGContextRef c) {
    mf_plate(c, 0x852217, 0x340F0B, 0xFF8040);
    mf_glow(c, 50, 36, 44, 0xFF8A1E, 0.55);
    CGContextMoveToPoint(c, 20, 38);
    CGContextAddLineToPoint(c, 80, 38);
    CGContextAddCurveToPoint(c, 80, 62, 76, 76, 68, 82);
    CGContextAddLineToPoint(c, 32, 82);
    CGContextAddCurveToPoint(c, 24, 76, 20, 62, 20, 38);
    CGContextClosePath(c);
    CGContextSaveGState(c); CGContextClip(c);
    mfc steel[3] = { 0x9AA3B5, 0x4B5263, 0x1D212D };
    mf_lin(c, 20, 38, 80, 82, steel, 3);
    CGContextRestoreGState(c);
    CGContextMoveToPoint(c, 20, 38); CGContextAddLineToPoint(c, 80, 38);
    CGContextAddCurveToPoint(c, 80, 62, 76, 76, 68, 82); CGContextAddLineToPoint(c, 32, 82);
    CGContextAddCurveToPoint(c, 24, 76, 20, 62, 20, 38); CGContextClosePath(c);
    mf_stroke(c, 0x10131B, 1, 2.5); CGContextStrokePath(c);
    mf_rr_lin(c, 14, 40, 8, 6, 2, 0x7C8498, 0x353B4A, 0x10131B, 1.5);
    mf_rr_lin(c, 78, 40, 8, 6, 2, 0x7C8498, 0x353B4A, 0x10131B, 1.5);
    mf_fill(c, 0x2B2F3B, 1); CGContextFillEllipseInRect(c, CGRectMake(16, 28, 68, 20));
    mf_stroke(c, 0x9AA3B5, 1, 2); CGContextStrokeEllipseInRect(c, CGRectMake(16, 28, 68, 20));
    CGContextSaveGState(c);
    CGContextAddEllipseInRect(c, CGRectMake(21, 31, 58, 14)); CGContextClip(c);
    mfc lava[3] = { 0xFFF6A8, 0xFFB52E, 0xFF5A14 };
    mf_lin(c, 21, 31, 79, 45, lava, 3);
    CGContextRestoreGState(c);
    mf_circle(c, 40, 37, 3, 0xFFFFE0, 0.9);
    mf_circle(c, 58, 39, 2.2, 0xFFFFE0, 0.8);
    mf_circle(c, 67, 35, 1.6, 0xFFFFE0, 0.8);
    mf_fill(c, 0xFFA02E, 1);
    CGContextMoveToPoint(c, 70, 44); CGContextAddCurveToPoint(c, 76, 52, 76, 60, 71, 62);
    CGContextAddCurveToPoint(c, 66, 60, 66, 52, 70, 44); CGContextFillPath(c);
    mf_spark(c, 30, 20, 8, 0xFFE27A, 1);
    mf_spark(c, 72, 16, 6, 0xFFF3C0, 0.95);
    mf_spark(c, 50, 14, 4.5, 0xFFB052, 0.9);
}

// 4 Pressure Gauge — brass dial with a needle in the red.
static void mf_sym_gauge(CGContextRef c) {
    mf_plate(c, 0x56308C, 0x1F123C, 0xC79BFF);
    mf_rr_lin(c, 43, 76, 14, 14, 3, 0xE0B050, 0x7A5214, 0x3A2808, 1.5);
    CGContextSaveGState(c);
    CGContextAddEllipseInRect(c, CGRectMake(14, 16, 72, 72)); CGContextClip(c);
    mfc brass[3] = { 0xFFEBB0, 0xC4922F, 0x6E4A10 };
    mf_lin(c, 18, 16, 82, 88, brass, 3);
    CGContextRestoreGState(c);
    mf_stroke(c, 0x3A2808, 1, 2); CGContextStrokeEllipseInRect(c, CGRectMake(14, 16, 72, 72));
    CGContextSaveGState(c);
    CGContextAddEllipseInRect(c, CGRectMake(20, 22, 60, 60)); CGContextClip(c);
    mf_rad(c, 46, 48, 40, 0xFFFFF6, 0xE0D4B4);
    CGContextRestoreGState(c);
    mf_arcline(c, 50, 52, 21, 150, 270, 0x2FB85A, 6);
    mf_arcline(c, 50, 52, 21, 270, 335, 0xF0C020, 6);
    mf_arcline(c, 50, 52, 21, 335, 390, 0xD82A2A, 6);
    for (int i = 0; i <= 8; i++) {
        CGFloat a = (150 + 240.0 * i / 8) * M_PI / 180.0;
        mf_line(c, 50 + 26 * cos(a), 52 + 26 * sin(a), 50 + 29 * cos(a), 52 + 29 * sin(a), 0x3A2D1A, 1, 1.6);
    }
    CGFloat na = (150 + 240 * 0.80) * M_PI / 180.0;
    mf_line(c, 50, 52, 50 + 25 * cos(na), 52 + 25 * sin(na), 0xD01F1F, 1, 3.2);
    mf_circle(c, 50, 52, 5.5, 0x2A2A33, 1);
    mf_circle(c, 49, 51, 2, 0xB0B0C0, 1);
    mf_fill(c, 0xFFFFFF, 0.28);
    CGContextFillEllipseInRect(c, CGRectMake(26, 26, 26, 12));
}

// 5 Power Cell — battery with a lightning bolt.
static void mf_sym_cell(CGContextRef c) {
    mf_plate(c, 0x1E68C4, 0x0A2556, 0x7DD8FF);
    mf_glow(c, 50, 54, 44, 0x4FC3FF, 0.45);
    mf_rr_lin(c, 41, 14, 18, 11, 3, 0xE8EEF8, 0x8791A8, 0x20283C, 1.5);
    mf_rr_lin(c, 28, 22, 44, 66, 9, 0x2C3556, 0x10162E, 0xA8E2FF, 2.5);
    mf_rr_lin(c, 34, 29, 32, 53, 5, 0x8CF6FF, 0x1C8FE6, 0x0D4C86, 1.2);
    CGFloat b[14] = { 55, 30, 38, 57, 49, 57, 43, 82, 64, 49, 53, 49, 60, 30 };
    mfc bolt[2] = { 0xFFF68A, 0xFFB400 };
    mf_poly_lin(c, b, 7, 38, 30, 64, 82, bolt, 2, 0x6E4300, 1.8);
    mf_line(c, 78, 30, 84, 24, 0xBFEFFF, 0.9, 2);
    mf_line(c, 18, 70, 12, 76, 0xBFEFFF, 0.8, 2);
}

// 6 Forge Bot — hard-hatted robot head.
static void mf_sym_bot(CGContextRef c) {
    mf_plate(c, 0xA82F80, 0x45123A, 0xFF86D8);
    mf_rr_lin(c, 14, 44, 10, 18, 4, 0x8793AD, 0x39425E, 0x1C2338, 1.5);
    mf_rr_lin(c, 76, 44, 10, 18, 4, 0x8793AD, 0x39425E, 0x1C2338, 1.5);
    mf_rr_lin(c, 32, 72, 36, 12, 4, 0x6B7694, 0x2A324C, 0x1C2338, 1.5);
    mf_rr_lin(c, 22, 30, 56, 46, 13, 0xE6ECF8, 0x7C88A5, 0x1C2338, 2.5);
    mf_rr_lin(c, 29, 40, 42, 24, 8, 0x1C2440, 0x0A0F20, 0x59E0FF, 1.5);
    mf_glow(c, 39, 52, 12, 0x59F0FF, 0.7); mf_glow(c, 61, 52, 12, 0x59F0FF, 0.7);
    mf_rr_lin(c, 34, 47, 10, 10, 3, 0xE8FFFF, 0x3CD8FF, 0x3CD8FF, 0);
    mf_rr_lin(c, 56, 47, 10, 10, 3, 0xE8FFFF, 0x3CD8FF, 0x3CD8FF, 0);
    for (int i = 0; i < 3; i++) mf_line(c, 41 + i * 6, 68, 41 + i * 6, 72, 0x2A324C, 0.9, 1.8);
    mf_rr_lin(c, 28, 17, 44, 17, 8, 0xFFD45A, 0xE88A00, 0x7A4800, 2);
    mf_rr_lin(c, 24, 30, 52, 6, 3, 0xFFC040, 0xD27A00, 0x7A4800, 1.5);
    mf_rr_lin(c, 45, 11, 10, 9, 3, 0xFFFBD0, 0xFFE070, 0x7A4800, 1.2);
    mf_glow(c, 50, 14, 14, 0xFFF0A0, 0.6);
    mf_circle(c, 29, 63, 1.8, 0x39425E, 1); mf_circle(c, 71, 63, 1.8, 0x39425E, 1);
}

// 7 Master Anvil — the top pay: dark steel on a gold plate, with sparks.
static void mf_sym_anvil(CGContextRef c) {
    mf_plate(c, 0xF2BC3A, 0x8E5A0E, 0xFFF3A6);
    mf_glow(c, 56, 34, 38, 0xFFFFFF, 0.55);
    const CGFloat a[26] = { 8, 46, 26, 40, 86, 40, 86, 53, 68, 55, 63, 63, 71, 79, 78, 88, 22, 88, 29, 79, 37, 63, 34, 55, 24, 54 };
    mfc steel[4] = { 0xDCE4F2, 0x8592AB, 0x3A435C, 0x1A2034 };
    mf_poly_lin(c, a, 13, 10, 40, 10, 88, steel, 4, 0x0E1220, 2.5);
    mf_rr(c, 28, 40, 58, 5, 2.5); mf_fill(c, 0xFFFFFF, 0.75); CGContextFillPath(c);
    mf_line(c, 30, 49, 82, 49, 0xFFD54A, 0.9, 1.6);
    mf_line(c, 40, 82, 60, 82, 0xFFFFFF, 0.2, 2);
    CGFloat sx = 58, sy = 27;
    for (int i = 0; i < 9; i++) {
        CGFloat ang = (-160 + i * 17.5) * M_PI / 180.0, r0 = 5, r1 = (i % 2 ? 13 : 19);
        mf_line(c, sx + r0 * cos(ang), sy + r0 * sin(ang), sx + r1 * cos(ang), sy + r1 * sin(ang), i % 2 ? 0xFFFFFF : 0xFFF08A, 1, i % 2 ? 1.6 : 2.4);
    }
    mf_spark(c, sx, sy, 9, 0xFFFFFF, 1);
}

// 8 Molten Core — the scatter. Blazing hex core on a dark plate.
static void mf_core_body(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r) {
    CGFloat h[12]; mf_hex(h, cx, cy, r, -90);
    mfc rim[3] = { 0xFFF3B0, 0xFFA424, 0xD8330A };
    mf_poly_lin(c, h, 6, cx - r, cy - r, cx + r, cy + r, rim, 3, 0x7A1A04, 2.5);
    CGFloat in[12]; mf_hex(in, cx, cy, r * 0.66, -90);
    CGContextSaveGState(c);
    mf_poly(c, in, 6); CGContextClip(c);
    mf_rad(c, cx, cy, r * 0.7, 0xFFFFFF, 0xFFC02E);
    CGContextRestoreGState(c);
    mf_poly(c, in, 6); mf_stroke(c, 0xFFF8D0, 0.9, 1.5); CGContextStrokePath(c);
    for (int i = 0; i < 6; i++) mf_line(c, cx + r * 0.66 * cos((-90 + 60 * i) * M_PI / 180.0), cy + r * 0.66 * sin((-90 + 60 * i) * M_PI / 180.0), h[i * 2], h[i * 2 + 1], 0xA82A06, 0.55, 1.4);
}

static void mf_sym_core(CGContextRef c) {
    mf_plate(c, 0x45120A, 0x120403, 0xFFC02E);
    mf_glow(c, 50, 50, 50, 0xFF5A00, 0.9);
    mf_glow(c, 50, 50, 34, 0xFFC040, 0.8);
    mf_core_body(c, 50, 50, 30);
    mf_spark(c, 22, 24, 7, 0xFFF0A0, 1);
    mf_spark(c, 79, 28, 5.5, 0xFFFFFF, 1);
    mf_spark(c, 76, 76, 7, 0xFFE070, 1);
    mf_spark(c, 24, 74, 4.5, 0xFFFFFF, 0.9);
}

#pragma mark - Bonus scene

/// Bare core for the bonus pick (stage 0 whole, 1 cracked, 2 breaking open).
static void mf_bonus_core(CGContextRef c, int stage) {
    mf_glow(c, 50, 50, 50, 0xFF5A00, stage == 0 ? 0.55 : 0.9);
    if (stage == 2) mf_glow(c, 50, 50, 40, 0xFFFFFF, 0.55);
    mf_core_body(c, 50, 50, 33);
    if (stage >= 1) {
        const CGFloat crack[10] = { 52, 17, 46, 33, 55, 44, 44, 60, 50, 84 };
        mf_stroke(c, 0xFFFFFF, 1, 3);
        CGContextMoveToPoint(c, crack[0], crack[1]);
        for (int i = 1; i < 5; i++) CGContextAddLineToPoint(c, crack[i * 2], crack[i * 2 + 1]);
        CGContextStrokePath(c);
        mf_stroke(c, 0x3A0A02, 1, 1.2);
        CGContextMoveToPoint(c, crack[0] + 2, crack[1] + 1);
        for (int i = 1; i < 5; i++) CGContextAddLineToPoint(c, crack[i * 2] + 2, crack[i * 2 + 1]);
        CGContextStrokePath(c);
    }
    if (stage >= 2) {
        const CGFloat c2[8] = { 20, 40, 34, 46, 30, 62, 18, 70 };
        const CGFloat c3[8] = { 82, 36, 68, 44, 72, 60, 84, 66 };
        mf_stroke(c, 0xFFFFFF, 1, 2.6);
        CGContextMoveToPoint(c, c2[0], c2[1]); for (int i = 1; i < 4; i++) CGContextAddLineToPoint(c, c2[i * 2], c2[i * 2 + 1]);
        CGContextMoveToPoint(c, c3[0], c3[1]); for (int i = 1; i < 4; i++) CGContextAddLineToPoint(c, c3[i * 2], c3[i * 2 + 1]);
        CGContextStrokePath(c);
        for (int i = 0; i < 8; i++) {
            CGFloat a = (i * 45 + 20) * M_PI / 180.0;
            mf_line(c, 50 + 36 * cos(a), 50 + 36 * sin(a), 50 + 49 * cos(a), 50 + 49 * sin(a), 0xFFF0A0, 0.95, 2.4);
        }
    }
}

/// The reveal flash that replaces the hatchling: a gold starburst.
static void mf_flash(CGContextRef c) {
    mf_glow(c, 50, 50, 50, 0xFFB02E, 0.95);
    CGFloat p[48];
    for (int i = 0; i < 24; i++) {
        CGFloat a = (i * 15 - 90) * M_PI / 180.0, r = (i % 2) ? 20 : (i % 4 == 0 ? 48 : 38);
        p[i * 2] = 50 + r * cos(a); p[i * 2 + 1] = 50 + r * sin(a);
    }
    CGContextSaveGState(c);
    mf_poly(c, p, 24); CGContextClip(c);
    mf_rad(c, 50, 50, 48, 0xFFFFFF, 0xFFA424);
    CGContextRestoreGState(c);
    mf_poly(c, p, 24); mf_stroke(c, 0xFFE070, 0.9, 1.5); CGContextStrokePath(c);
}

/// Forge bot standing on the platform, arms wrapped around the core (100x140).
static void mf_bot_body(CGContextRef c, int variant) {
    static const mfc eye[3] = { 0x35E6FF, 0xFF55C6, 0xFFB32E };
    mfc glow = eye[variant < 0 ? 0 : variant > 2 ? 2 : variant];
    // legs and feet
    mf_rr_lin(c, 27, 112, 18, 20, 4, 0x6B7694, 0x2A324C, 0x151A2C, 2);
    mf_rr_lin(c, 55, 112, 18, 20, 4, 0x6B7694, 0x2A324C, 0x151A2C, 2);
    mf_rr_lin(c, 22, 126, 28, 10, 4, 0x8793AD, 0x39425E, 0x151A2C, 2);
    mf_rr_lin(c, 50, 126, 28, 10, 4, 0x8793AD, 0x39425E, 0x151A2C, 2);
    // torso
    mf_rr_lin(c, 18, 52, 64, 64, 14, 0x9AA6C0, 0x2F3856, 0x151A2C, 2.5);
    mf_rr_lin(c, 24, 58, 52, 14, 6, 0x3B4466, 0x1B2138, 0x151A2C, 1);
    mf_circle(c, 29, 65, 2, glow, 1); mf_circle(c, 71, 65, 2, glow, 1);
    // arms hugging the belly
    mf_rr_lin(c, 4, 58, 15, 44, 7, 0x8793AD, 0x39425E, 0x151A2C, 2);
    mf_rr_lin(c, 81, 58, 15, 44, 7, 0x8793AD, 0x39425E, 0x151A2C, 2);
    mf_rr_lin(c, 2, 94, 20, 16, 7, 0xB5BFD6, 0x4B557A, 0x151A2C, 2);
    mf_rr_lin(c, 78, 94, 20, 16, 7, 0xB5BFD6, 0x4B557A, 0x151A2C, 2);
    // neck and head
    mf_rr_lin(c, 38, 44, 24, 12, 3, 0x59628A, 0x2A324C, 0x151A2C, 1.5);
    mf_rr_lin(c, 22, 14, 56, 34, 11, 0xE6ECF8, 0x7C88A5, 0x151A2C, 2.5);
    mf_rr_lin(c, 28, 22, 44, 19, 7, 0x1C2440, 0x0A0F20, glow, 1.5);
    mf_glow(c, 39, 31, 11, glow, 0.8); mf_glow(c, 61, 31, 11, glow, 0.8);
    mf_rr_lin(c, 34, 27, 10, 9, 3, 0xFFFFFF, glow, glow, 0);
    mf_rr_lin(c, 56, 27, 10, 9, 3, 0xFFFFFF, glow, glow, 0);
    for (int i = 0; i < 3; i++) mf_line(c, 42 + i * 6, 43, 42 + i * 6, 46, 0x2A324C, 0.9, 1.8);
    mf_rr_lin(c, 14, 24, 8, 14, 3, 0x8793AD, 0x39425E, 0x151A2C, 1.5);
    mf_rr_lin(c, 78, 24, 8, 14, 3, 0x8793AD, 0x39425E, 0x151A2C, 1.5);
    // hard hat with lamp
    mf_rr_lin(c, 27, 5, 46, 16, 8, 0xFFD45A, 0xE88A00, 0x7A4800, 2);
    mf_rr_lin(c, 22, 17, 56, 6, 3, 0xFFC040, 0xD27A00, 0x7A4800, 1.5);
    mf_rr_lin(c, 44, 0, 12, 9, 3, 0xFFFBD0, 0xFFE070, 0x7A4800, 1.2);
    mf_glow(c, 50, 4, 12, 0xFFF0A0, 0.6);
}

/// Forge platform (100x30).
static void mf_platform(CGContextRef c) {
    mf_glow(c, 50, 28, 48, 0xFF6A10, 0.45);
    mf_rr_lin(c, 2, 6, 96, 20, 6, 0x59628A, 0x1C2238, 0x0E1220, 2);
    mf_rr(c, 4, 7, 92, 5, 2.5); mf_fill(c, 0xFFFFFF, 0.28); CGContextFillPath(c);
    for (int x = 12; x < 92; x += 11) mf_line(c, x, 15, x + 5, 24, 0xFF9A2E, 0.95, 3);
    for (int x = 8; x < 96; x += 22) mf_circle(c, x, 10, 1.6, 0xC9D2E8, 0.9);
}

/// Casing half for the burst (100x60). Top has a jagged lower edge, bottom a jagged upper edge.
static void mf_shell(CGContextRef c, int top) {
    CGFloat p[24]; int n = 0;
    if (top) {
        const CGFloat q[24] = { 6, 52, 8, 30, 20, 12, 50, 4, 80, 12, 92, 30, 94, 52, 80, 40, 66, 54, 50, 40, 34, 54, 20, 40 };
        for (int i = 0; i < 24; i++) { p[i] = q[i]; }
        n = 12;
    } else {
        const CGFloat q[24] = { 6, 8, 20, 20, 34, 6, 50, 20, 66, 6, 80, 20, 94, 8, 92, 30, 80, 48, 50, 56, 20, 48, 8, 30 };
        for (int i = 0; i < 24; i++) { p[i] = q[i]; }
        n = 12;
    }
    mfc steel[3] = { 0xA9B4CC, 0x5A6486, 0x242B44 };
    mf_poly_lin(c, p, n, 6, 4, 94, 56, steel, 3, 0xFF9A2E, 2.5);
    for (int i = 0; i < 4; i++) mf_circle(c, 22 + i * 19, top ? 24 : 36, 2.2, 0xDDE5F4, 0.9);
}

/// Tall header backdrop (400x250): a molten foundry hall.
static void mf_backdrop(CGContextRef c) {
    mfc sky[4] = { 0x120C1E, 0x2A1122, 0x5A2018, 0x1B0D0C };
    CGContextSaveGState(c);
    CGContextAddRect(c, CGRectMake(0, 0, 400, 250)); CGContextClip(c);
    mf_lin(c, 0, 0, 0, 250, sky, 4);
    mf_glow(c, 200, 250, 260, 0xFF6A10, 0.55);
    mf_glow(c, 70, 238, 120, 0xFF8A2E, 0.35);
    mf_glow(c, 340, 240, 120, 0xFF8A2E, 0.35);
    CGContextRestoreGState(c);
    // iron pillars and trusses
    for (int x = -10; x < 410; x += 58) {
        mf_rr_lin(c, x, 0, 20, 214, 3, 0x2E2438, 0x120D18, 0x07040B, 1.2);
        for (int y = 14; y < 200; y += 24) mf_line(c, x + 2, y, x + 18, y + 12, 0x4A3A55, 0.7, 1.4);
        mf_circle(c, x + 10, 8, 1.8, 0xFF9A3E, 0.7);
    }
    // furnace windows
    for (int i = 0; i < 4; i++) {
        CGFloat x = 36 + i * 100;
        mf_rr_lin(c, x, 112, 44, 48, 18, 0xFFE27A, 0xFF4A10, 0x1A0A06, 3);
        mf_glow(c, x + 22, 138, 44, 0xFF7A1E, 0.55);
        for (int b = 0; b < 3; b++) mf_line(c, x + 6, 124 + b * 12, x + 38, 124 + b * 12, 0x2A1008, 0.85, 2.5);
    }
    // pipes and crane rail
    mf_line(c, 0, 92, 400, 92, 0x3E3048, 1, 6);
    mf_line(c, 0, 90, 400, 90, 0xFFFFFF, 0.14, 1.5);
    mf_line(c, 0, 172, 400, 172, 0x2A2034, 1, 5);
    // floor
    mf_rr_lin(c, 0, 214, 400, 40, 0, 0x2A1A1C, 0x0A0608, 0x0A0608, 0);
    for (int x = 0; x < 400; x += 20) mf_line(c, x, 216, x + 8, 250, 0x4A2A22, 0.5, 1.5);
    mf_line(c, 0, 214, 400, 214, 0xFF8A2E, 0.8, 2);
    // drifting embers
    for (int i = 0; i < 26; i++) {
        CGFloat x = fmod(i * 97.0 + 23, 400), y = 24 + fmod(i * 53.0, 190), r = 0.8 + fmod(i * 7.0, 25) / 10.0;
        mf_circle(c, x, y, r, i % 3 ? 0xFFC060 : 0xFFF0C0, 0.55 + 0.4 * ((i % 4) / 4.0));
    }
}

/// Hazard-striped rail for the top of the reel cabinet (400x36).
static void mf_rail(CGContextRef c) {
    mf_rr_lin(c, 2, 6, 396, 24, 9, 0x2C2A34, 0x0E0C14, 0xFF9A2E, 2.5);
    CGContextSaveGState(c);
    mf_rr(c, 6, 10, 388, 16, 6); CGContextClip(c);
    for (int x = -20; x < 410; x += 28) {
        CGFloat p[8] = { x, 26, x + 14, 26, x + 28, 10, x + 14, 10 };
        mf_fill(c, 0xFFB22E, 1); mf_poly(c, p, 4); CGContextFillPath(c);
    }
    CGContextRestoreGState(c);
    mf_rr(c, 8, 11, 384, 5, 2.5); mf_fill(c, 0xFFFFFF, 0.22); CGContextFillPath(c);
    mf_glow(c, 200, 34, 120, 0xFF6A10, 0.25);
}

#endif
