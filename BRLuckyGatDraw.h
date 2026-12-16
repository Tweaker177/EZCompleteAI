// BRLuckyGatDraw.h
// EZCompleteUI — Lucky Gat (행운의 갓) slot
//
// Plain-C CoreGraphics drawing for the Lucky Gat symbols and card.
// Everything draws on a design grid (100x100 unless noted) with y pointing
// DOWN, which is what UIGraphicsImageRenderer gives you. It sticks to a small,
// orientation-independent subset of CoreGraphics (no CGContextAddArc, no
// shadows) so it renders identically everywhere.

#ifndef BRLuckyGatDraw_h
#define BRLuckyGatDraw_h

#include <math.h>
#include <stdint.h>
#ifndef LG_CGSHIM
#include <CoreGraphics/CoreGraphics.h>
#endif

typedef uint32_t lgc;
#define LG_R(h) ((CGFloat)(((h) >> 16) & 255) / 255.0)
#define LG_G(h) ((CGFloat)(((h) >> 8) & 255) / 255.0)
#define LG_B(h) ((CGFloat)((h) & 255) / 255.0)

#pragma mark - Primitives

static void lg_fill(CGContextRef c, lgc h, CGFloat a) { CGContextSetRGBFillColor(c, LG_R(h), LG_G(h), LG_B(h), a); }
static void lg_stroke(CGContextRef c, lgc h, CGFloat a, CGFloat w) {
    CGContextSetRGBStrokeColor(c, LG_R(h), LG_G(h), LG_B(h), a);
    CGContextSetLineWidth(c, w);
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextSetLineJoin(c, kCGLineJoinRound);
}

static void lg_rr(CGContextRef c, CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r) {
    r = fmin(r, fmin(w, h) / 2);
    CGContextMoveToPoint(c, x + r, y);
    CGContextAddArcToPoint(c, x + w, y, x + w, y + h, r);
    CGContextAddArcToPoint(c, x + w, y + h, x, y + h, r);
    CGContextAddArcToPoint(c, x, y + h, x, y, r);
    CGContextAddArcToPoint(c, x, y, x + w, y, r);
    CGContextClosePath(c);
}

static void lg_poly(CGContextRef c, const CGFloat *p, int n) {
    CGContextMoveToPoint(c, p[0], p[1]);
    for (int i = 1; i < n; i++) CGContextAddLineToPoint(c, p[i * 2], p[i * 2 + 1]);
    CGContextClosePath(c);
}

static CGColorSpaceRef lg_space(void) {
    static CGColorSpaceRef s;
    if (!s) s = CGColorSpaceCreateDeviceRGB();
    return s;
}

/// Linear gradient with evenly spaced stops, drawn across the current clip.
static void lg_lin(CGContextRef c, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, const lgc *cols, int n) {
    CGFloat comps[4 * 6], locs[6];
    if (n > 6) n = 6;
    for (int i = 0; i < n; i++) {
        comps[i * 4] = LG_R(cols[i]); comps[i * 4 + 1] = LG_G(cols[i]); comps[i * 4 + 2] = LG_B(cols[i]); comps[i * 4 + 3] = 1;
        locs[i] = n > 1 ? (CGFloat)i / (n - 1) : 0;
    }
    CGGradientRef g = CGGradientCreateWithColorComponents(lg_space(), comps, locs, (size_t)n);
    CGContextDrawLinearGradient(c, g, CGPointMake(x0, y0), CGPointMake(x1, y1), kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
}

/// Soft radial glow (colour fading to transparent). Needs no clip.
static void lg_glow(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, lgc h, CGFloat alpha) {
    CGFloat comps[8] = { LG_R(h), LG_G(h), LG_B(h), alpha, LG_R(h), LG_G(h), LG_B(h), 0 };
    CGFloat locs[2] = { 0, 1 };
    CGGradientRef g = CGGradientCreateWithColorComponents(lg_space(), comps, locs, 2);
    CGContextDrawRadialGradient(c, g, CGPointMake(cx, cy), 0, CGPointMake(cx, cy), r, 0);
    CGGradientRelease(g);
}

/// Radial two-colour fill, drawn across the current clip.
static void lg_rad(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, lgc inner, lgc outer) {
    CGFloat comps[8] = { LG_R(inner), LG_G(inner), LG_B(inner), 1, LG_R(outer), LG_G(outer), LG_B(outer), 1 };
    CGFloat locs[2] = { 0, 1 };
    CGGradientRef g = CGGradientCreateWithColorComponents(lg_space(), comps, locs, 2);
    CGContextDrawRadialGradient(c, g, CGPointMake(cx, cy), 0, CGPointMake(cx, cy), r, kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
}

static void lg_rr_lin(CGContextRef c, CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r, lgc a, lgc b, lgc rim, CGFloat line) {
    lgc cols[2] = { a, b };
    CGContextSaveGState(c);
    lg_rr(c, x, y, w, h, r); CGContextClip(c);
    lg_lin(c, x, y, x, y + h, cols, 2);
    CGContextRestoreGState(c);
    if (line > 0) { lg_rr(c, x, y, w, h, r); lg_stroke(c, rim, 1, line); CGContextStrokePath(c); }
}

static void lg_poly_lin(CGContextRef c, const CGFloat *p, int n, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, const lgc *cols, int nc, lgc rim, CGFloat line) {
    CGContextSaveGState(c);
    lg_poly(c, p, n); CGContextClip(c);
    lg_lin(c, x0, y0, x1, y1, cols, nc);
    CGContextRestoreGState(c);
    if (line > 0) { lg_poly(c, p, n); lg_stroke(c, rim, 1, line); CGContextStrokePath(c); }
}

static void lg_circle(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, lgc fill, CGFloat a) {
    lg_fill(c, fill, a);
    CGContextFillEllipseInRect(c, CGRectMake(cx - r, cy - r, r * 2, r * 2));
}

static void lg_line(CGContextRef c, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, lgc h, CGFloat a, CGFloat w) {
    lg_stroke(c, h, a, w);
    CGContextMoveToPoint(c, x0, y0); CGContextAddLineToPoint(c, x1, y1);
    CGContextStrokePath(c);
}

/// Polyline along a circle (degrees, y down). Avoids CGContextAddArc.
static void lg_arcline(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, CGFloat d0, CGFloat d1, lgc h, CGFloat w) {
    lg_stroke(c, h, 1, w);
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
static void lg_plate(CGContextRef c, lgc top, lgc bottom, lgc rim) {
    lg_rr_lin(c, 5, 5, 90, 90, 19, top, bottom, rim, 3);
    CGContextSaveGState(c);
    lg_rr(c, 5, 5, 90, 90, 19); CGContextClip(c);
    CGFloat comps[8] = { 1, 1, 1, 0.20, 1, 1, 1, 0 }, locs[2] = { 0, 1 };
    CGGradientRef g = CGGradientCreateWithColorComponents(lg_space(), comps, locs, 2);
    CGContextDrawLinearGradient(c, g, CGPointMake(0, 5), CGPointMake(0, 48), 0);
    CGGradientRelease(g);
    CGContextRestoreGState(c);
    lg_rr(c, 9, 9, 82, 82, 16); lg_stroke(c, 0xFFFFFF, 0.14, 1); CGContextStrokePath(c);
}

static void lg_hex(CGFloat *out, CGFloat cx, CGFloat cy, CGFloat r, CGFloat startDeg) {
    for (int i = 0; i < 6; i++) {
        CGFloat a = (startDeg + 60 * i) * M_PI / 180.0;
        out[i * 2] = cx + r * cos(a); out[i * 2 + 1] = cy + r * sin(a);
    }
}

static void lg_spark(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, lgc h, CGFloat a) {
    CGFloat p[16] = { cx, cy - r, cx + r * .22, cy - r * .22, cx + r, cy, cx + r * .22, cy + r * .22,
                      cx, cy + r, cx - r * .22, cy + r * .22, cx - r, cy, cx - r * .22, cy - r * .22 };
    lg_fill(c, h, a); lg_poly(c, p, 8); CGContextFillPath(c);
}

#pragma mark - Shared shapes and shading

static void lg_ell(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, lgc h, CGFloat a) {
    lg_fill(c, h, a);
    CGContextFillEllipseInRect(c, CGRectMake(cx - rx, cy - ry, rx * 2, ry * 2));
}
static void lg_tri(CGContextRef c, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, lgc fill, lgc rim, CGFloat line) {
    CGFloat p[6] = { x0, y0, x1, y1, x2, y2 };
    lg_poly(c, p, 3); lg_fill(c, fill, 1); CGContextFillPath(c);
    if (line > 0) { lg_poly(c, p, 3); lg_stroke(c, rim, 1, line); CGContextStrokePath(c); }
}
/// Quadratic curved stroke through three points.
static void lg_curve(CGContextRef c, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, lgc h, CGFloat a, CGFloat w) {
    lg_stroke(c, h, a, w);
    for (int i = 0; i <= 16; i++) {
        CGFloat t = i / 16.0, u = 1 - t;
        CGFloat x = u * u * x0 + 2 * u * t * x1 + t * t * x2, y = u * u * y0 + 2 * u * t * y1 + t * t * y2;
        if (i == 0) CGContextMoveToPoint(c, x, y); else CGContextAddLineToPoint(c, x, y);
    }
    CGContextStrokePath(c);
}

static uint32_t lg_rs = 1;
static void lg_seed(uint32_t s) { lg_rs = s * 2654435761u + 12345u; }
static CGFloat lg_rnd(void) { lg_rs = lg_rs * 1664525u + 1013904223u; return ((lg_rs >> 8) & 0xFFFF) / 65535.0; }

static lgc lg_mix(lgc a, lgc b, CGFloat t) {
    CGFloat r = LG_R(a) + (LG_R(b) - LG_R(a)) * t, g = LG_G(a) + (LG_G(b) - LG_G(a)) * t, bl = LG_B(a) + (LG_B(b) - LG_B(a)) * t;
    return ((lgc)(r * 255 + .5) << 16) | ((lgc)(g * 255 + .5) << 8) | (lgc)(bl * 255 + .5);
}

/// Three-stop radial fill across the current clip (stops at 0, .5, 1).
static void lg_rad3(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, lgc a, lgc b, lgc d) {
    CGFloat comps[12] = { LG_R(a), LG_G(a), LG_B(a), 1, LG_R(b), LG_G(b), LG_B(b), 1, LG_R(d), LG_G(d), LG_B(d), 1 };
    CGFloat locs[3] = { 0, 0.5, 1 };
    CGGradientRef g = CGGradientCreateWithColorComponents(lg_space(), comps, locs, 3);
    CGContextDrawRadialGradient(c, g, CGPointMake(cx, cy), 0, CGPointMake(cx, cy), r, kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
}

/// A lit, rounded volume: an ellipse shaded as if lit from (lx, ly) in unit
/// coordinates (-1..1, up-left is negative). hi / mid / lo are light to shadow.
static void lg_vol(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, lgc hi, lgc mid, lgc lo, CGFloat lx, CGFloat ly) {
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, cx, cy); CGContextScaleCTM(c, rx, ry);
    CGContextAddEllipseInRect(c, CGRectMake(-1, -1, 2, 2)); CGContextClip(c);
    lg_rad3(c, lx, ly, 1.95, hi, mid, lo);
    CGContextRestoreGState(c);
}
/// Same, rotated by `deg` about its centre.
static void lg_vol_rot(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, CGFloat deg, lgc hi, lgc mid, lgc lo, CGFloat lx, CGFloat ly) {
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, cx, cy); CGContextRotateCTM(c, deg * M_PI / 180.0);
    lg_vol(c, 0, 0, rx, ry, hi, mid, lo, lx, ly);
    CGContextRestoreGState(c);
}
/// Soft contact shadow / ambient occlusion blob.
static void lg_soft(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, lgc h, CGFloat a) {
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, cx, cy); CGContextScaleCTM(c, rx, ry);
    lg_glow(c, 0, 0, 1, h, a);
    CGContextRestoreGState(c);
}
/// Dark outline for a volume (thin, translucent, so it reads as an edge, not a cartoon line).
static void lg_edge(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, lgc h, CGFloat a, CGFloat w) {
    lg_stroke(c, h, a, w);
    CGContextStrokeEllipseInRect(c, CGRectMake(cx - rx, cy - ry, rx * 2, ry * 2));
}
/// Fur: many fine hairs radiating from the centre of an ellipse, clipped to it.
static void lg_fur(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, lgc dark, lgc light, int count, CGFloat len, CGFloat w) {
    CGContextSaveGState(c);
    CGContextAddEllipseInRect(c, CGRectMake(cx - rx, cy - ry, rx * 2, ry * 2)); CGContextClip(c);
    for (int i = 0; i < count; i++) {
        CGFloat th = lg_rnd() * 2 * M_PI, rho = sqrt(lg_rnd()) * 1.05;
        CGFloat x = cx + cos(th) * rx * rho, y = cy + sin(th) * ry * rho;
        CGFloat d = th + (lg_rnd() - .5) * .7, l = len * (.5 + lg_rnd());
        int lit = (x < cx + rx * .1 && y < cy) ? lg_rnd() < .72 : lg_rnd() < .28;
        lg_line(c, x, y, x + cos(d) * l, y + sin(d) * l, lit ? light : dark, .16 + lg_rnd() * .3, w * (.7 + lg_rnd() * .6));
    }
    CGContextRestoreGState(c);
}
/// A glossy eye with socket shadow, shaded eyeball, iris, pupil and catchlights.
static void lg_eye3d(CGContextRef c, CGFloat x, CGFloat y, CGFloat r, lgc irisHi, lgc irisLo, int slit) {
    lg_soft(c, x, y + r * .1, r * 1.9, r * 1.5, 0x000000, .55);
    lg_vol(c, x, y, r, r * .86, 0xF6EEDC, 0xD2C2A0, 0x6A5A40, -.3, -.5);
    lg_vol(c, x + r * .04, y, r * .66, r * .66, irisHi, irisLo, 0x140A04, -.15, -.35);
    lg_ell(c, x + r * .04, y, slit ? r * .13 : r * .3, slit ? r * .55 : r * .3, 0x030201, 1);
    lg_ell(c, x, y - r * .62, r * 1.15, r * .42, 0x000000, .30);
    lg_circle(c, x - r * .26, y - r * .3, r * .2, 0xFFFFFF, .95);
    lg_circle(c, x + r * .22, y + r * .22, r * .09, 0xFFFFFF, .5);
}

/// The cell: a deep, lit alcove. `glow` is the key-light colour, `mid`/`dark` the wall tones.
static void lg_frame(CGContextRef c, lgc glow, lgc mid, lgc dark) {
    lg_rr(c, 7, 7, 86, 86, 16); lg_fill(c, 0x000000, 1); CGContextFillPath(c);
    CGContextSaveGState(c);
    lg_rr(c, 8.5, 8.5, 83, 83, 15); CGContextClip(c);
    lg_rad3(c, 50, 38, 82, mid, lg_mix(mid, dark, .55), dark);
    lg_glow(c, 50, 34, 52, glow, .45);
    lg_ell(c, 50, 8, 46, 10, 0xFFFFFF, .06);
    CGContextRestoreGState(c);
    lg_rr(c, 8.5, 8.5, 83, 83, 15); lg_stroke(c, 0x000000, .85, 2.4); CGContextStrokePath(c);
    lg_rr(c, 10.2, 10.2, 79.6, 79.6, 13.5); lg_stroke(c, 0xFFE9B0, .35, 1.1); CGContextStrokePath(c);
}
static void lg_clip_frame(CGContextRef c) { lg_rr(c, 8.5, 8.5, 83, 83, 15); CGContextClip(c); }

static void lg_cyl(CGContextRef c, CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r, lgc a, lgc b, lgc d) {
    CGContextSaveGState(c);
    lg_rr(c, x, y, w, h, r); CGContextClip(c);
    lgc cols[5] = { d, a, b, a, d };
    CGFloat comps[20]; CGFloat locs[5] = { 0, .22, .42, .72, 1 };
    for (int i = 0; i < 5; i++) { comps[i * 4] = LG_R(cols[i]); comps[i * 4 + 1] = LG_G(cols[i]); comps[i * 4 + 2] = LG_B(cols[i]); comps[i * 4 + 3] = 1; }
    CGGradientRef g = CGGradientCreateWithColorComponents(lg_space(), comps, locs, 5);
    CGContextDrawLinearGradient(c, g, CGPointMake(x, y), CGPointMake(x + w, y), 0);
    CGGradientRelease(g);
    CGContextRestoreGState(c);
}


#pragma mark - Silhouette helper

/// Polygon for a vertical silhouette from (y, half-width) pairs, cosine-smoothed between them.
/// `out` needs room for 4 * ((n - 1) * sub + 1) values. Returns the point count.
static int lg_profile(CGFloat *out, CGFloat cx, const CGFloat *ys, const CGFloat *hw, int n, int sub) {
    CGFloat ly[160], lw[160]; int m = 0;
    for (int i = 0; i < n - 1; i++) {
        for (int k = 0; k < sub; k++) {
            CGFloat t = (CGFloat)k / sub, e = (1 - cos(t * M_PI)) / 2;
            ly[m] = ys[i] + (ys[i + 1] - ys[i]) * t; lw[m] = hw[i] + (hw[i + 1] - hw[i]) * e; m++;
        }
    }
    ly[m] = ys[n - 1]; lw[m] = hw[n - 1]; m++;
    int p = 0;
    for (int i = 0; i < m; i++) { out[p * 2] = cx - lw[i]; out[p * 2 + 1] = ly[i]; p++; }
    for (int i = m - 1; i >= 0; i--) { out[p * 2] = cx + lw[i]; out[p * 2 + 1] = ly[i]; p++; }
    return p;
}

#pragma mark - Reel symbols (100x100)

// 0 Cheongsachorong, the silk lantern
static void lg_sym_lantern(CGContextRef c) {
    lg_frame(c, 0xFFB060, 0x262850, 0x07070F);
    CGContextSaveGState(c); lg_clip_frame(c);
    lg_glow(c, 50, 48, 48, 0xFF8A3A, .5);
    lg_line(c, 50, 8, 50, 21, 0x120A06, 1, 1.8);
    CGFloat ys[3] = { 27, 45, 64 }, hw[3] = { 14, 19.5, 14 }, poly[200];
    int n = lg_profile(poly, 50, ys, hw, 3, 10);
    lgc silk[5] = { 0x5A0A12, 0xB81C24, 0xFF7A3C, 0xB81C24, 0x5A0A12 };
    lg_poly_lin(c, poly, n, 30, 0, 70, 0, silk, 5, 0x2A0408, 1.2);
    CGContextSaveGState(c); lg_poly(c, poly, n); CGContextClip(c);
    lg_glow(c, 50, 45, 26, 0xFFE0A0, .8);
    for (int i = 0; i < 6; i++) { CGFloat y = 32 + i * 6.4; lg_curve(c, 25, y, 50, y + 3.6, 75, y, 0x6A0C14, .4, .8); }
    for (int k = -2; k <= 2; k++) lg_curve(c, 50 + k * 8, 27, 50 + k * 11, 45, 50 + k * 8, 64, 0xFFC890, .22, .7);
    CGContextRestoreGState(c);
    lg_circle(c, 50, 45, 7.4, 0xE8B84A, .95); lg_circle(c, 50, 45, 5.8, 0x8A1018, 1);
    lg_spark(c, 50, 45, 5.2, 0xFFD878, .95);
    lg_cyl(c, 33, 20, 34, 8, 3, 0x2A62B0, 0x6AA8EE, 0x0C2450);
    lg_cyl(c, 34, 64, 32, 7, 3, 0x2A62B0, 0x6AA8EE, 0x0C2450);
    lg_line(c, 36, 24.2, 64, 24.2, 0xE8C060, .7, .7); lg_line(c, 37, 67.6, 63, 67.6, 0xE8C060, .7, .7);
    lg_line(c, 50, 71, 50, 75, 0xB8202A, 1, 1.3);
    lg_vol(c, 50, 78, 3.6, 4.2, 0xFF7A6A, 0xC81E26, 0x600810, -.3, -.4);
    for (int i = 0; i < 7; i++) lg_line(c, 50 + (i - 3) * .8, 81.5, 50 + (i - 3) * 1.8, 90, (i & 1) ? 0xE8B040 : 0xC81E26, .95, 1.0);
    CGContextRestoreGState(c);
}

// 1 Hapjukseon, the folding fan, with a painted peony and a jade tassel
static void lg_sym_fan(CGContextRef c) {
    lg_frame(c, 0xFFD890, 0x3A2A24, 0x0E0907);
    CGContextSaveGState(c); lg_clip_frame(c);
    CGFloat px = 50, py = 77, R = 45, r0 = 10, paper[160]; int n = 0;
    for (int i = 0; i <= 18; i++) { CGFloat a = (-160 + 140.0 * i / 18) * M_PI / 180; paper[n * 2] = px + R * cos(a); paper[n * 2 + 1] = py + R * sin(a); n++; }
    for (int i = 18; i >= 0; i--) { CGFloat a = (-160 + 140.0 * i / 18) * M_PI / 180; paper[n * 2] = px + r0 * cos(a); paper[n * 2 + 1] = py + r0 * sin(a); n++; }
    lgc cream[3] = { 0xFFF8E0, 0xF0DEB2, 0xC8A672 };
    lg_poly_lin(c, paper, n, 0, 32, 0, 77, cream, 3, 0x4A2A10, 0);
    CGContextSaveGState(c); lg_poly(c, paper, n); CGContextClip(c);
    for (int k = 0; k < 14; k += 2) {
        CGFloat a0 = (-160 + 10.0 * k) * M_PI / 180, a1 = a0 + 10 * M_PI / 180;
        CGFloat q[8] = { px + r0 * cos(a0), py + r0 * sin(a0), px + (R + 2) * cos(a0), py + (R + 2) * sin(a0), px + (R + 2) * cos(a1), py + (R + 2) * sin(a1), px + r0 * cos(a1), py + r0 * sin(a1) };
        lg_poly(c, q, 4); lg_fill(c, 0x6A4A20, .13); CGContextFillPath(c);
    }
    // leaves and branch
    lg_line(c, 30, 62, 52, 48, 0x4A3220, .9, 1.4);
    lg_vol_rot(c, 36, 58, 11, 4.4, -28, 0xA8D084, 0x4E8A3A, 0x1C3A14, -.3, -.6);
    lg_vol_rot(c, 70, 54, 11, 4.4, 30, 0xA8D084, 0x4E8A3A, 0x1C3A14, -.3, -.6);
    lg_vol_rot(c, 60, 62, 9, 3.6, 8, 0x8CC070, 0x3E7A32, 0x16300F, -.3, -.6);
    // peony
    for (int k = 0; k < 7; k++) {
        CGFloat a = k * 51.4 * M_PI / 180;
        lg_vol_rot(c, 52 + cos(a) * 6.5, 50 + sin(a) * 5.4, 8, 5.8, k * 51.4, 0xFFE4EA, 0xE85A7C, 0x8A1A3A, -.3, -.5);
    }
    for (int k = 0; k < 5; k++) {
        CGFloat a = (k * 72 + 20) * M_PI / 180;
        lg_vol_rot(c, 52 + cos(a) * 3, 50 + sin(a) * 2.6, 5.2, 3.8, k * 72 + 20, 0xFFF0F2, 0xF08AA2, 0xB03054, -.3, -.5);
    }
    lg_circle(c, 52, 50, 2.2, 0xE8B03A, 1); for (int k = 0; k < 8; k++) lg_circle(c, 52 + cos(k * .785) * 3.2, 50 + sin(k * .785) * 3.2, .5, 0xFFE9A0, .9);
    lg_vol(c, 68, 41, 3.6, 3.6, 0xFFD0DC, 0xE0607E, 0x8A1A3A, -.3, -.4);
    CGContextRestoreGState(c);
    // ribs and guard sticks
    for (int k = 0; k <= 14; k++) {
        CGFloat a = (-160 + 10.0 * k) * M_PI / 180;
        lg_line(c, px + 9 * cos(a), py + 9 * sin(a), px + (R + 1.5) * cos(a), py + (R + 1.5) * sin(a), 0x3A2210, .85, 1.0);
    }
    lg_arcline(c, px, py, R, -160, -20, 0x5A3A18, 1.6);
    for (int s = 0; s < 2; s++) {
        CGFloat a = (s ? -20 : -160) * M_PI / 180;
        lg_line(c, px + 6 * cos(a), py + 6 * sin(a), px + (R + 3) * cos(a), py + (R + 3) * sin(a), 0x2A1208, 1, 3.8);
        lg_line(c, px + 8 * cos(a), py + 8 * sin(a) - .9, px + (R + 1) * cos(a), py + (R + 1) * sin(a) - .9, 0xC8883E, .7, 1.1);
    }
    lg_vol(c, px, py, 4.4, 4.4, 0xFFE9A8, 0xD0A030, 0x5A3A08, -.3, -.4); lg_circle(c, px, py, 1.4, 0x3A2208, 1);
    lg_line(c, px, py + 3, px, py + 8, 0xB8202A, 1, 1.2);
    lg_vol(c, px, py + 10, 3, 3, 0xCFF0DF, 0x5FB090, 0x1F5A48, -.3, -.4);
    for (int i = 0; i < 5; i++) lg_line(c, px + (i - 2) * .7, py + 13, px + (i - 2) * 1.5, py + 17.5, (i & 1) ? 0xE8B040 : 0xC81E26, .95, .9);
    CGContextRestoreGState(c);
}

// 2 Janggu, the hourglass drum
static void lg_sym_drum(CGContextRef c) {
    lg_frame(c, 0xFFB868, 0x40241A, 0x100806);
    CGContextSaveGState(c); lg_clip_frame(c);
    lg_soft(c, 50, 78, 38, 5.5, 0x000000, .75);
    CGFloat body[80]; int n = 0;
    for (int i = 0; i <= 16; i++) { CGFloat t = -1 + 2.0 * i / 16, k = t * t, rr = 7 + (t < 0 ? 13 : 11) * k; body[n * 2] = 50 + 29 * t; body[n * 2 + 1] = 50 - rr; n++; }
    for (int i = 16; i >= 0; i--) { CGFloat t = -1 + 2.0 * i / 16, k = t * t, rr = 7 + (t < 0 ? 13 : 11) * k; body[n * 2] = 50 + 29 * t; body[n * 2 + 1] = 50 + rr; n++; }
    lgc wood[5] = { 0xD0683C, 0xA03A22, 0x7A2616, 0x4A140C, 0x2A0A06 };
    lg_poly_lin(c, body, n, 0, 28, 0, 72, wood, 5, 0x160504, 1.2);
    CGContextSaveGState(c); lg_poly(c, body, n); CGContextClip(c);
    lg_curve(c, 28, 34, 50, 45, 72, 37, 0xFFD0A0, .35, 2.2);
    lg_curve(c, 28, 66, 50, 56, 72, 64, 0x000000, .35, 3);
    CGContextRestoreGState(c);
    // heads
    lg_ell(c, 21, 50, 8.4, 21.8, 0x1A0804, 1);
    lg_vol(c, 21, 50, 7, 20.4, 0xFFF8E4, 0xE4D2A8, 0x8A7650, -.3, -.4);
    lg_ell(c, 21, 50, 3.4, 9, 0x2A1A0C, .16);
    lg_ell(c, 79, 50, 7.4, 19.2, 0x1A0804, 1);
    lg_vol(c, 79, 50, 6, 17.8, 0xFFF8E4, 0xE4D2A8, 0x8A7650, -.3, -.4);
    for (int i = 0; i < 12; i++) {
        CGFloat a = i * M_PI / 6;
        lg_circle(c, 21 + 7.8 * cos(a), 50 + 21 * sin(a), .95, 0xE8C060, .95);
        lg_circle(c, 79 + 6.8 * cos(a), 50 + 18.8 * sin(a), .85, 0xE8C060, .95);
    }
    // zig-zag lacing
    CGFloat lx[7], ly[7], rx[7], ry[7];
    for (int i = 0; i < 7; i++) {
        CGFloat u = -.82 + i * (1.64 / 6);
        lx[i] = 21 + 7.6 * sqrt(1 - u * u); ly[i] = 50 + u * 20.5;
        rx[i] = 79 - 6.4 * sqrt(1 - u * u); ry[i] = 50 + u * 18;
    }
    for (int pass = 0; pass < 2; pass++) {
        for (int i = 0; i < 7; i++) {
            lg_line(c, lx[i], ly[i], rx[i], ry[i], pass ? 0xFF9A80 : 0xB81E1E, pass ? .5 : .95, pass ? .5 : 1.5);
            if (i < 6) lg_line(c, rx[i], ry[i], lx[i + 1], ly[i + 1], pass ? 0xFF9A80 : 0xB81E1E, pass ? .5 : .95, pass ? .5 : 1.5);
        }
    }
    // the drumstick
    lg_line(c, 12, 86, 70, 80, 0x2A1608, .95, 2.8);
    lg_line(c, 12, 85.2, 70, 79.2, 0xE8C890, .75, 1.1);
    lg_vol(c, 73, 79.6, 3.4, 3.2, 0xF4DCA8, 0xC49A58, 0x5A3A18, -.3, -.4);
    CGContextRestoreGState(c);
}

// 3 Bokjumeoni, the lucky pouch, with saekdong stripes. The app overlays the Hangul 복 on the medallion.
static void lg_sym_pouch(CGContextRef c) {
    lg_frame(c, 0xFFA8A0, 0x3A1A30, 0x0E060E);
    CGContextSaveGState(c); lg_clip_frame(c);
    lg_soft(c, 50, 83, 30, 5, 0x000000, .75);
    // gathered neck, a ruffle of lit folds
    lg_vol(c, 50, 38, 15, 7.5, 0xFF9AAA, 0xD0284A, 0x6A0C26, -.3, -.6);
    for (int i = 0; i < 9; i++) { CGFloat x = 38 + i * 3; lg_curve(c, 50 + (x - 50) * .25, 40, x, 36, x + (x - 50) * .1, 30.5, 0x6A0C26, .45, .8); }
    // body
    lg_vol(c, 50, 61, 28, 23, 0xFF8C9C, 0xD0243E, 0x560A1C, -.4, -.55);
    for (int i = 0; i < 7; i++) lg_curve(c, 50 + (i - 3) * 3.5, 46, 50 + (i - 3) * 9.5, 62, 50 + (i - 3) * 8.2, 80, 0x600A1E, .28, 1);
    // saekdong cuff
    CGContextSaveGState(c); lg_rr(c, 31, 42.5, 38, 8, 3); CGContextClip(c);
    lgc st[5] = { 0x2A62B0, 0xF4F0E4, 0xD42A2A, 0x1A1A22, 0xF0C030 };
    for (int i = 0; i < 12; i++) { lg_fill(c, st[i % 5], 1); CGContextFillRect(c, CGRectMake(31 + i * 3.2, 42, 3.3, 9)); }
    lg_ell(c, 50, 44.6, 19, 1.8, 0xFFFFFF, .2); lg_ell(c, 50, 50.6, 19, 1.5, 0x000000, .3);
    CGContextRestoreGState(c);
    lg_rr(c, 31, 42.5, 38, 8, 3); lg_stroke(c, 0x2A0A10, .7, 1); CGContextStrokePath(c);
    // medallion
    lg_circle(c, 50, 65, 11.5, 0xF0C040, 1); lg_circle(c, 50, 65, 9.6, 0x8A1020, 1);
    lg_arcline(c, 50, 65, 10.6, 0, 360, 0xFFE9A0, .8);
    lg_glow(c, 47, 61, 12, 0xFFB0B8, .35);
    lg_spark(c, 33, 66, 3, 0xF0C040, .9); lg_spark(c, 67, 66, 3, 0xF0C040, .9);
    // cord, knot and tassels
    lg_curve(c, 50, 47, 42, 53, 38, 60, 0xF0C030, 1, 1.5); lg_curve(c, 50, 47, 58, 53, 62, 60, 0xF0C030, 1, 1.5);
    lg_vol(c, 50, 47, 3.6, 3.2, 0xFFE070, 0xD8A020, 0x6A4408, -.3, -.4);
    for (int s = 0; s < 2; s++) {
        CGFloat x = s ? 62 : 38;
        for (int i = 0; i < 5; i++) lg_line(c, x + (i - 2) * .6, 61, x + (i - 2) * 1.4 + (s ? 1 : -1), 72, (i & 1) ? 0x2A62B0 : 0xE8B040, .95, 1);
        lg_vol(c, x, 60.5, 2.2, 2.2, 0xFFE070, 0xD8A020, 0x6A4408, -.3, -.4);
    }
    CGContextRestoreGState(c);
}

// 4 Maehwa, plum blossom on a moonlit branch
static void lg_blossom(CGContextRef c, CGFloat x, CGFloat y, CGFloat r, CGFloat rot, CGFloat warm) {
    lg_soft(c, x + r * .1, y + r * .15, r * 1.1, r * 1.0, 0x000000, .35);
    for (int k = 0; k < 5; k++) {
        CGFloat a = (rot + k * 72) * M_PI / 180;
        lg_vol_rot(c, x + cos(a) * r * .5, y + sin(a) * r * .5, r * .56, r * .5, rot + k * 72,
                   0xFFFFFF, lg_mix(0xFFF0F0, 0xFFB8C8, warm), lg_mix(0xD8B8C0, 0xC8607A, warm), -.35, -.5);
    }
    lg_circle(c, x, y, r * .26, 0xE8C040, 1);
    for (int k = 0; k < 9; k++) {
        CGFloat a = (rot * .5 + k * 40) * M_PI / 180, l = r * (.5 + (k % 3) * .1);
        lg_line(c, x + cos(a) * r * .22, y + sin(a) * r * .22, x + cos(a) * l, y + sin(a) * l, 0xE8A8A8, .8, .45);
        lg_circle(c, x + cos(a) * l, y + sin(a) * l, r * .06, 0x8A2A18, .95);
    }
}
static void lg_sym_blossom(CGContextRef c) {
    lg_frame(c, 0x9ABAE8, 0x1A2A52, 0x050A1A);
    CGContextSaveGState(c); lg_clip_frame(c);
    lg_glow(c, 68, 32, 42, 0xCFE0FF, .55);
    lg_vol(c, 68, 32, 14, 14, 0xFFFFF4, 0xE8EAD6, 0xA8B4B0, -.3, -.4);
    lg_ell(c, 62, 30, 5, 3.6, 0x98A4A0, .22); lg_ell(c, 73, 37, 3.4, 2.4, 0x98A4A0, .18);
    // branch
    lg_stroke(c, 0x1A100C, 1, 5.2); CGContextMoveToPoint(c, 6, 90); CGContextAddLineToPoint(c, 22, 76); CGContextAddLineToPoint(c, 34, 66); CGContextAddLineToPoint(c, 46, 62); CGContextAddLineToPoint(c, 60, 50); CGContextAddLineToPoint(c, 78, 44); CGContextAddLineToPoint(c, 94, 22); CGContextStrokePath(c);
    lg_stroke(c, 0x5A4030, .8, 1.6); CGContextMoveToPoint(c, 6, 88); CGContextAddLineToPoint(c, 22, 74); CGContextAddLineToPoint(c, 34, 64.5); CGContextAddLineToPoint(c, 46, 60.5); CGContextAddLineToPoint(c, 60, 48.5); CGContextAddLineToPoint(c, 78, 42.5); CGContextStrokePath(c);
    lg_line(c, 34, 66, 26, 50, 0x1A100C, 1, 2.6); lg_line(c, 26, 50, 24, 38, 0x1A100C, 1, 1.8);
    lg_line(c, 46, 62, 52, 78, 0x1A100C, 1, 2.4); lg_line(c, 60, 50, 56, 30, 0x1A100C, 1, 2.2);
    lg_line(c, 78, 44, 88, 52, 0x1A100C, 1, 1.8);
    lg_seed(11);
    for (int i = 0; i < 16; i++) { CGFloat t = lg_rnd(); lg_ell(c, 8 + t * 80, 88 - t * 56 + (lg_rnd() - .5) * 6, 1.1, .6, 0x8AA070, .5); }
    lg_blossom(c, 25, 36, 7.2, 10, .5); lg_blossom(c, 56, 28, 8.4, 40, .25); lg_blossom(c, 36, 58, 6.4, 25, .7);
    lg_blossom(c, 52, 80, 7.6, 5, .4); lg_blossom(c, 72, 50, 7, 55, .6); lg_blossom(c, 87, 30, 6, 20, .3); lg_blossom(c, 15, 74, 5.6, 33, .6);
    lg_vol(c, 44, 48, 2.8, 2.8, 0xFFC0CC, 0xD8506C, 0x7A1A30, -.3, -.4); lg_vol(c, 82, 40, 2.6, 2.6, 0xFFC0CC, 0xD8506C, 0x7A1A30, -.3, -.4);
    lg_vol(c, 18, 56, 2.4, 2.4, 0xFFC0CC, 0xD8506C, 0x7A1A30, -.3, -.4);
    lg_ell(c, 62, 70, 2.4, 1.4, 0xFFE8EC, .9); lg_ell(c, 20, 20, 2.2, 1.3, 0xFFE8EC, .8); lg_ell(c, 80, 74, 2, 1.2, 0xFFE8EC, .8);
    CGContextRestoreGState(c);
}

// 5 Cheongja, a Goryeo celadon maebyeong vase with crane-and-cloud inlay
static void lg_sym_celadon(CGContextRef c) {
    lg_frame(c, 0xB0E0C8, 0x1E3030, 0x050A0A);
    CGContextSaveGState(c); lg_clip_frame(c);
    lg_soft(c, 50, 86, 24, 4, 0x000000, .8);
    CGFloat ys[13] = { 14, 17, 20, 24, 29, 35, 42, 52, 62, 71, 78, 83, 86 };
    CGFloat hw[13] = { 5.8, 4.6, 4.2, 5.2, 11, 17, 20.5, 21.5, 19, 15, 12, 12.6, 12.6 };
    CGFloat poly[400];
    int n = lg_profile(poly, 50, ys, hw, 13, 7);
    lgc glaze[6] = { 0x2A5E4E, 0x5E9C86, 0xBEE2D0, 0x92C6B0, 0x4E8C78, 0x214A3E };
    lg_poly_lin(c, poly, n, 28, 0, 72, 0, glaze, 6, 0x143228, 1.1);
    CGContextSaveGState(c); lg_poly(c, poly, n); CGContextClip(c);
    lg_ell(c, 50, 14.5, 6.2, 1.6, 0xE8FFF4, .35);
    lg_line(c, 38, 34, 35, 64, 0xFFFFFF, .38, 3.2); lg_line(c, 40, 30, 38.5, 40, 0xFFFFFF, .5, 1.4);
    lg_seed(5);
    for (int i = 0; i < 26; i++) { CGFloat x = 30 + lg_rnd() * 40, y = 28 + lg_rnd() * 54, a = lg_rnd() * 3.1416; lg_line(c, x, y, x + cos(a) * 4, y + sin(a) * 4, 0x2A5444, .22, .4); }
    // incised bands
    lg_curve(c, 29, 40, 50, 44, 71, 40, 0xE8F6EE, .55, .9); lg_curve(c, 30, 72, 50, 76, 70, 72, 0x2A5444, .5, .9);
    // inlaid cloud medallions, each with a crane in flight
    CGFloat mx[3] = { 42, 60, 49 }, my[3] = { 52, 56, 66 }, mr[3] = { 6.6, 5.6, 4.6 };
    for (int i = 0; i < 3; i++) {
        lg_circle(c, mx[i], my[i], mr[i] + .9, 0x1A3A2E, .55); lg_circle(c, mx[i], my[i], mr[i], 0xF4FAF2, .96);
        lg_circle(c, mx[i], my[i], mr[i] * .86, 0xD4E6DA, .8);
        for (int k = 0; k < 8; k++) {
            CGFloat a = k * M_PI / 4 + i * .4;
            lg_vol_rot(c, mx[i] + cos(a) * mr[i] * .5, my[i] + sin(a) * mr[i] * .5, mr[i] * .34, mr[i] * .16, k * 45 + i * 23, 0x4A5A52, 0x1A2622, 0x0A1410, -.3, -.5);
        }
        lg_circle(c, mx[i], my[i], mr[i] * .2, 0x1A2622, 1);
        lg_arcline(c, mx[i], my[i], mr[i] * .9, 0, 360, 0x2A4438, .5);
    }
    CGContextRestoreGState(c);
    lg_ell(c, 50, 14.4, 5.6, 1.4, 0x2A5E4E, 1); lg_ell(c, 50, 14.2, 4.2, .9, 0x0C1C16, .85);
    CGContextRestoreGState(c);
}

// 6 Hak, a red-crowned crane before the rising sun, with pine
static void lg_sym_crane(CGContextRef c) {
    lg_frame(c, 0xFF8A60, 0x24204A, 0x08071A);
    CGContextSaveGState(c); lg_clip_frame(c);
    lgc sky[4] = { 0x1A1646, 0x4E2862, 0xB8403A, 0xF59650 };
    lg_lin(c, 0, 8, 0, 92, sky, 4);
    lg_glow(c, 50, 42, 40, 0xFF6A40, .75);
    lg_vol(c, 50, 42, 22, 22, 0xFFA070, 0xE0301E, 0x8A0E10, -.25, -.35);
    lg_ell(c, 50, 86, 46, 7, 0xFFD0B0, .22); lg_ell(c, 24, 80, 26, 3.6, 0xFFD0B0, .16); lg_ell(c, 78, 84, 20, 3, 0xFFD0B0, .14);
    // pine bough
    lg_stroke(c, 0x1A100A, 1, 2.6); CGContextMoveToPoint(c, 94, 12); CGContextAddLineToPoint(c, 78, 18); CGContextAddLineToPoint(c, 62, 16); CGContextStrokePath(c);
    lg_seed(21);
    CGFloat pcx[4] = { 88, 78, 70, 62 }, pcy[4] = { 13, 18, 18, 16 };
    for (int k = 0; k < 4; k++) for (int i = 0; i < 20; i++) {
        CGFloat a = (-170 + i * 16 + lg_rnd() * 8) * M_PI / 180, l = 7 + lg_rnd() * 4;
        lg_line(c, pcx[k], pcy[k], pcx[k] + cos(a) * l, pcy[k] + sin(a) * l + 3, (i & 1) ? 0x2C5A2A : 0x7AB05A, .9, .7);
    }
    // crane
    lg_soft(c, 46, 84, 22, 3, 0x000000, .55);
    lg_line(c, 49, 65, 52, 76, 0x2A2A32, 1, 1.5); lg_line(c, 52, 76, 51, 86, 0x2A2A32, 1, 1.4); lg_line(c, 51, 86, 47, 87, 0x2A2A32, 1, 1.1);
    lg_line(c, 43, 66, 37, 73, 0x3A3A44, 1, 1.4); lg_line(c, 37, 73, 43, 78, 0x3A3A44, 1, 1.3);
    for (int i = 0; i < 5; i++) lg_vol_rot(c, 30 - i * 1.5, 58 + i * 2.4, 13, 2.6, 22 + i * 9, 0x4A4A58, 0x1A1A22, 0x060608, -.3, -.5);
    lg_vol_rot(c, 46, 56, 19, 10.5, -10, 0xFFFFFF, 0xE8ECF4, 0x7A839C, -.35, -.55);
    lg_curve(c, 32, 55, 44, 61, 58, 57, 0xAEB6C8, .55, .9); lg_curve(c, 30, 59, 42, 65, 54, 62, 0xAEB6C8, .45, .8);
    lg_vol_rot(c, 40, 58.5, 11, 4.2, -8, 0x3A3A48, 0x14141C, 0x050508, -.3, -.5);
    lg_stroke(c, 0x8A93A8, .9, 7.4); CGContextMoveToPoint(c, 60, 51); CGContextAddLineToPoint(c, 67, 47); CGContextAddLineToPoint(c, 70, 40); CGContextAddLineToPoint(c, 69, 33); CGContextAddLineToPoint(c, 71, 27); CGContextStrokePath(c);
    lg_stroke(c, 0xF6F8FC, 1, 6); CGContextMoveToPoint(c, 60, 51); CGContextAddLineToPoint(c, 67, 47); CGContextAddLineToPoint(c, 70, 40); CGContextAddLineToPoint(c, 69, 33); CGContextAddLineToPoint(c, 71, 27); CGContextStrokePath(c);
    lg_curve(c, 63, 50, 71, 46, 70, 36, 0x16161E, .85, 1.5);
    lg_vol(c, 72, 24, 4.8, 4, 0xFFFFFF, 0xEEF0F6, 0x8A93A8, -.35, -.5);
    lg_ell(c, 72.6, 20.8, 2.6, 1.5, 0xE02424, 1);
    lg_tri(c, 75.8, 22.6, 90, 25.6, 75.8, 26.4, 0xE4D690, 0x6A5A28, .5);
    lg_circle(c, 73.6, 23, .9, 0x0C0C10, 1); lg_circle(c, 73.3, 22.7, .3, 0xFFFFFF, 1);
    lg_ell(c, 50, 90, 30, 3, 0xFFFFFF, .14);
    CGContextRestoreGState(c);
}

// 7 Horangi, the tiger, with the 王 on its brow
static void lg_sym_tiger(CGContextRef c) {
    lg_frame(c, 0xFFC860, 0x3A2A10, 0x0C0803);
    CGContextSaveGState(c); lg_clip_frame(c);
    lg_glow(c, 50, 48, 52, 0xFFC040, .65);
    lg_seed(41);
    // ears
    for (int s = 0; s < 2; s++) {
        CGFloat x = s ? 75 : 25;
        lg_vol(c, x, 29, 9.5, 9, 0xFFB448, 0xD06A14, 0x5A2406, -.3, -.5);
        lg_vol(c, x, 30.6, 5.6, 5.4, 0xD89A6A, 0x9A4A22, 0x4A1A08, -.2, -.5);
        lg_ell(c, x, 31.4, 3, 3, 0x2A0E06, .45);
    }
    // cheek ruffs and head
    lg_vol(c, 22, 62, 12, 11, 0xFFFFFF, 0xF0E4D0, 0x9A8A70, -.3, -.5); lg_vol(c, 78, 62, 12, 11, 0xFFFFFF, 0xF0E4D0, 0x9A8A70, -.3, -.5);
    lg_vol(c, 50, 50, 29, 25, 0xFFB448, 0xD8701A, 0x3A1404, -.3, -.6);
    lg_fur(c, 50, 50, 29, 25, 0x7A3A0A, 0xFFE0A0, 170, 3.2, .55);
    // 王 on the brow and radiating stripes
    lg_curve(c, 43, 29.5, 50, 30.6, 57, 29.5, 0x120804, .95, 2.4); lg_curve(c, 44.5, 35, 50, 36, 55.5, 35, 0x120804, .95, 2.3);
    lg_curve(c, 42.5, 40.5, 50, 41.6, 57.5, 40.5, 0x120804, .95, 2.4); lg_line(c, 50, 29, 50, 41.5, 0x120804, .95, 2.4);
    lg_line(c, 36, 28, 40, 38, 0x120804, .85, 2.1); lg_line(c, 64, 28, 60, 38, 0x120804, .85, 2.1);
    lg_line(c, 29, 33, 34, 41, 0x120804, .8, 1.9); lg_line(c, 71, 33, 66, 41, 0x120804, .8, 1.9);
    for (int s = 0; s < 2; s++) {
        CGFloat d = s ? -1 : 1, x0 = s ? 79 : 21;
        lg_curve(c, x0, 47, x0 + d * 6, 49.5, x0 + d * 11, 48.5, 0x120804, .9, 2.4);
        lg_curve(c, x0 - d * .5, 54, x0 + d * 6, 56, x0 + d * 10, 55.5, 0x120804, .9, 2.2);
        lg_curve(c, x0 + d * .5, 61, x0 + d * 6, 62, x0 + d * 9, 62.5, 0x120804, .9, 2);
    }
    // muzzle
    lg_vol(c, 50, 66, 15, 10.5, 0xFFFFFF, 0xF4E8D4, 0xA89878, -.3, -.55);
    lg_ell(c, 41, 63.5, 1.1, 1.1, 0x4A3020, .55); lg_ell(c, 45, 65.8, 1, 1, 0x4A3020, .5); lg_ell(c, 59, 63.5, 1.1, 1.1, 0x4A3020, .55); lg_ell(c, 55, 65.8, 1, 1, 0x4A3020, .5);
    CGFloat nose[6] = { 44.5, 58.4, 55.5, 58.4, 50, 63.6 };
    lg_poly(c, nose, 3); lg_fill(c, 0xC86A68, 1); CGContextFillPath(c);
    lg_poly(c, nose, 3); lg_stroke(c, 0x4A1A18, .8, .9); CGContextStrokePath(c);
    lg_ell(c, 48.4, 59.4, 1.6, .7, 0xFFFFFF, .6);
    lg_line(c, 50, 63.6, 50, 67.4, 0x3A1A14, .9, 1);
    lg_curve(c, 50, 67.4, 46.5, 71.6, 42, 69.6, 0x3A1A14, .9, 1.1); lg_curve(c, 50, 67.4, 53.5, 71.6, 58, 69.6, 0x3A1A14, .9, 1.1);
    lg_ell(c, 50, 74.6, 7, 1.6, 0x6A3A28, .3);
    // eyes
    for (int s = 0; s < 2; s++) {
        CGFloat x = s ? 62.5 : 37.5;
        lg_ell(c, x, 45.6, 7.6, 4.6, 0x120804, .85);
        lg_eye3d(c, x, 46.4, 4.5, 0xF4C838, 0x8A5A08, 0);
        lg_line(c, x - 7.4, 42.4, x + 6.2, 42, 0x120804, .9, 1.7);
    }
    lg_ell(c, 37.5, 39.4, 4.4, 1.7, 0xFFF4DC, .8); lg_ell(c, 62.5, 39.4, 4.4, 1.7, 0xFFF4DC, .8);
    CGContextRestoreGState(c);
}

// 8 Gat, the horsehair hat of a Joseon scholar (the scatter)
static void lg_sym_gat(CGContextRef c) {
    lg_frame(c, 0xFFD060, 0x4A2410, 0x120604);
    CGContextSaveGState(c); lg_clip_frame(c);
    lg_glow(c, 50, 48, 56, 0xFFC840, .85);
    for (int i = 0; i < 12; i++) { CGFloat a = i * M_PI / 6; lg_line(c, 50 + cos(a) * 16, 48 + sin(a) * 16, 50 + cos(a) * 46, 48 + sin(a) * 46, 0xFFE090, .1, 3); }
    // hanging chin strap with amber beads
    for (int s = 0; s < 2; s++) {
        CGFloat d = s ? 1 : -1;
        for (int i = 0; i < 9; i++) {
            CGFloat t = i / 8.0, x = 50 + d * (22 + 3 * sin(t * 3.1416) - 4 * t), y = 54 + 26 * t;
            lg_vol(c, x, y, 2.5, 2.5, 0xFFE8A0, 0xE09A20, 0x6A3A06, -.3, -.4);
        }
        for (int i = 0; i < 5; i++) lg_line(c, 50 + d * 18 + (i - 2) * .6, 80.5, 50 + d * 18 + (i - 2) * 1.3, 88, (i & 1) ? 0xE8B040 : 0xC81E26, .95, .9);
    }
    // brim: black lacquered horsehair
    lg_soft(c, 50, 70, 42, 8, 0x000000, .6);
    lg_vol(c, 50, 60, 41, 14, 0x6A6A7C, 0x22222C, 0x050508, -.3, -.75);
    CGContextSaveGState(c); CGContextAddEllipseInRect(c, CGRectMake(9, 46, 82, 28)); CGContextClip(c);
    for (int i = 1; i < 6; i++) { CGFloat k = i / 6.0; lg_stroke(c, 0xA0A0B8, .1, .5); CGContextStrokeEllipseInRect(c, CGRectMake(50 - 41 * k, 60 - 14 * k, 82 * k, 28 * k)); }
    for (int i = 0; i < 36; i++) { CGFloat a = i * M_PI / 18; lg_line(c, 50 + cos(a) * 15, 60 + sin(a) * 5, 50 + cos(a) * 41, 60 + sin(a) * 14, 0xA0A0B8, .07, .5); }
    lg_curve(c, 16, 56, 34, 49, 58, 49, 0xFFFFFF, .22, 2.2);
    CGContextRestoreGState(c);
    // crown
    CGFloat ys[4] = { 26, 32, 48, 61 }, hw[4] = { 11.4, 13.4, 14.4, 17.2 }, poly[200];
    int n = lg_profile(poly, 50, ys, hw, 4, 8);
    lgc lac[5] = { 0x050508, 0x22222C, 0x5A5A6A, 0x22222C, 0x050508 };
    lg_poly_lin(c, poly, n, 33, 0, 67, 0, lac, 5, 0x000000, 1);
    lg_vol(c, 50, 26, 11.4, 4.4, 0x6A6A7C, 0x2A2A34, 0x0A0A10, -.3, -.5);
    lg_ell(c, 49, 25.4, 6, 1.6, 0xFFFFFF, .22);
    lg_curve(c, 38, 34, 38, 46, 36, 56, 0xFFFFFF, .22, 1.6);
    // gold band, red tie
    lg_curve(c, 33, 59, 50, 65, 67, 59, 0xE8B84A, .95, 2); lg_curve(c, 33, 61, 50, 67, 67, 61, 0x6A3A08, .6, 1);
    lg_vol(c, 50, 63.6, 2.8, 2.8, 0xFF6A5A, 0xC81E26, 0x600810, -.3, -.4);
    lg_spark(c, 20, 24, 5, 0xFFE9A0, .95); lg_spark(c, 82, 30, 4, 0xFFE9A0, .9); lg_spark(c, 74, 16, 3, 0xFFE9A0, .8);
    CGContextRestoreGState(c);
}

#pragma mark - Card back (100x140)

/// Face-down card for the shuffle: red lacquer, gold border, dancheong stripes and a medallion.
/// The app overlays the Hangul 복 on the medallion.
static void lg_card_back(CGContextRef c) {
    lg_rr_lin(c, 2, 2, 96, 136, 9, 0xB01C2A, 0x5A0A14, 0xE8C060, 2.6);
    CGContextSaveGState(c); lg_rr(c, 2, 2, 96, 136, 9); CGContextClip(c);
    lg_glow(c, 50, 60, 70, 0xFF6A5A, .35);
    CGContextRestoreGState(c);
    lg_rr(c, 8, 8, 84, 124, 5); lg_stroke(c, 0xE8C060, .9, 1.2); CGContextStrokePath(c);
    lgc dan[5] = { 0x2A62B0, 0xF4F0E4, 0xF0C030, 0x2E8A58, 0x1A1A22 };
    for (int side = 0; side < 2; side++) {
        CGFloat y = side ? 114 : 12;
        lg_fill(c, 0x2A0408, .85); CGContextFillRect(c, CGRectMake(12, y, 76, 14));
        for (int i = 0; i < 19; i++) { lg_fill(c, dan[i % 5], 1); CGContextFillRect(c, CGRectMake(12 + i * 4, y + 2, 3.2, 10)); }
        lg_stroke(c, 0xE8C060, .9, .8); CGContextMoveToPoint(c, 12, y); CGContextAddLineToPoint(c, 88, y); CGContextMoveToPoint(c, 12, y + 14); CGContextAddLineToPoint(c, 88, y + 14); CGContextStrokePath(c);
    }
    lg_circle(c, 50, 70, 31, 0xE8C060, 1); lg_circle(c, 50, 70, 28.6, 0x7A0E1A, 1);
    for (int k = 0; k < 8; k++) {
        CGFloat a = k * M_PI / 4;
        lg_vol_rot(c, 50 + cos(a) * 20, 70 + sin(a) * 20, 6.4, 3.6, k * 45, 0xFFE9A0, 0xE0A830, 0x6A4408, -.3, -.5);
    }
    lg_circle(c, 50, 70, 14.6, 0xE8C060, 1); lg_circle(c, 50, 70, 13, 0x5A0A14, 1);
    lg_glow(c, 46, 65, 16, 0xFF8A7A, .35);
    lg_spark(c, 16, 70, 4, 0xE8C060, .9); lg_spark(c, 84, 70, 4, 0xE8C060, .9);
}

#endif
