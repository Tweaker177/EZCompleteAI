// BRSafariDraw.h
// EZCompleteUI — Safari Slot
//
// Plain-C CoreGraphics drawing for the Safari symbols and scenery.
// Everything draws on a design grid (100x100 unless noted) with y pointing
// DOWN, which is what UIGraphicsImageRenderer gives you. It sticks to a small,
// orientation-independent subset of CoreGraphics (no CGContextAddArc, no
// shadows) so it renders identically everywhere.

#ifndef BRSafariDraw_h
#define BRSafariDraw_h

#include <math.h>
#include <stdint.h>
#ifndef SF_CGSHIM
#include <CoreGraphics/CoreGraphics.h>
#endif

typedef uint32_t sfc;
#define SF_R(h) ((CGFloat)(((h) >> 16) & 255) / 255.0)
#define SF_G(h) ((CGFloat)(((h) >> 8) & 255) / 255.0)
#define SF_B(h) ((CGFloat)((h) & 255) / 255.0)

#pragma mark - Primitives

static void sf_fill(CGContextRef c, sfc h, CGFloat a) { CGContextSetRGBFillColor(c, SF_R(h), SF_G(h), SF_B(h), a); }
static void sf_stroke(CGContextRef c, sfc h, CGFloat a, CGFloat w) {
    CGContextSetRGBStrokeColor(c, SF_R(h), SF_G(h), SF_B(h), a);
    CGContextSetLineWidth(c, w);
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextSetLineJoin(c, kCGLineJoinRound);
}

static void sf_rr(CGContextRef c, CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r) {
    r = fmin(r, fmin(w, h) / 2);
    CGContextMoveToPoint(c, x + r, y);
    CGContextAddArcToPoint(c, x + w, y, x + w, y + h, r);
    CGContextAddArcToPoint(c, x + w, y + h, x, y + h, r);
    CGContextAddArcToPoint(c, x, y + h, x, y, r);
    CGContextAddArcToPoint(c, x, y, x + w, y, r);
    CGContextClosePath(c);
}

static void sf_poly(CGContextRef c, const CGFloat *p, int n) {
    CGContextMoveToPoint(c, p[0], p[1]);
    for (int i = 1; i < n; i++) CGContextAddLineToPoint(c, p[i * 2], p[i * 2 + 1]);
    CGContextClosePath(c);
}

static CGColorSpaceRef sf_space(void) {
    static CGColorSpaceRef s;
    if (!s) s = CGColorSpaceCreateDeviceRGB();
    return s;
}

/// Linear gradient with evenly spaced stops, drawn across the current clip.
static void sf_lin(CGContextRef c, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, const sfc *cols, int n) {
    CGFloat comps[4 * 6], locs[6];
    if (n > 6) n = 6;
    for (int i = 0; i < n; i++) {
        comps[i * 4] = SF_R(cols[i]); comps[i * 4 + 1] = SF_G(cols[i]); comps[i * 4 + 2] = SF_B(cols[i]); comps[i * 4 + 3] = 1;
        locs[i] = n > 1 ? (CGFloat)i / (n - 1) : 0;
    }
    CGGradientRef g = CGGradientCreateWithColorComponents(sf_space(), comps, locs, (size_t)n);
    CGContextDrawLinearGradient(c, g, CGPointMake(x0, y0), CGPointMake(x1, y1), kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
}

/// Soft radial glow (colour fading to transparent). Needs no clip.
static void sf_glow(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, sfc h, CGFloat alpha) {
    CGFloat comps[8] = { SF_R(h), SF_G(h), SF_B(h), alpha, SF_R(h), SF_G(h), SF_B(h), 0 };
    CGFloat locs[2] = { 0, 1 };
    CGGradientRef g = CGGradientCreateWithColorComponents(sf_space(), comps, locs, 2);
    CGContextDrawRadialGradient(c, g, CGPointMake(cx, cy), 0, CGPointMake(cx, cy), r, 0);
    CGGradientRelease(g);
}

/// Radial two-colour fill, drawn across the current clip.
static void sf_rad(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, sfc inner, sfc outer) {
    CGFloat comps[8] = { SF_R(inner), SF_G(inner), SF_B(inner), 1, SF_R(outer), SF_G(outer), SF_B(outer), 1 };
    CGFloat locs[2] = { 0, 1 };
    CGGradientRef g = CGGradientCreateWithColorComponents(sf_space(), comps, locs, 2);
    CGContextDrawRadialGradient(c, g, CGPointMake(cx, cy), 0, CGPointMake(cx, cy), r, kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
}

static void sf_rr_lin(CGContextRef c, CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r, sfc a, sfc b, sfc rim, CGFloat line) {
    sfc cols[2] = { a, b };
    CGContextSaveGState(c);
    sf_rr(c, x, y, w, h, r); CGContextClip(c);
    sf_lin(c, x, y, x, y + h, cols, 2);
    CGContextRestoreGState(c);
    if (line > 0) { sf_rr(c, x, y, w, h, r); sf_stroke(c, rim, 1, line); CGContextStrokePath(c); }
}

static void sf_poly_lin(CGContextRef c, const CGFloat *p, int n, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, const sfc *cols, int nc, sfc rim, CGFloat line) {
    CGContextSaveGState(c);
    sf_poly(c, p, n); CGContextClip(c);
    sf_lin(c, x0, y0, x1, y1, cols, nc);
    CGContextRestoreGState(c);
    if (line > 0) { sf_poly(c, p, n); sf_stroke(c, rim, 1, line); CGContextStrokePath(c); }
}

static void sf_circle(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, sfc fill, CGFloat a) {
    sf_fill(c, fill, a);
    CGContextFillEllipseInRect(c, CGRectMake(cx - r, cy - r, r * 2, r * 2));
}

static void sf_line(CGContextRef c, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, sfc h, CGFloat a, CGFloat w) {
    sf_stroke(c, h, a, w);
    CGContextMoveToPoint(c, x0, y0); CGContextAddLineToPoint(c, x1, y1);
    CGContextStrokePath(c);
}

/// Polyline along a circle (degrees, y down). Avoids CGContextAddArc.
static void sf_arcline(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, CGFloat d0, CGFloat d1, sfc h, CGFloat w) {
    sf_stroke(c, h, 1, w);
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
static void sf_plate(CGContextRef c, sfc top, sfc bottom, sfc rim) {
    sf_rr_lin(c, 5, 5, 90, 90, 19, top, bottom, rim, 3);
    CGContextSaveGState(c);
    sf_rr(c, 5, 5, 90, 90, 19); CGContextClip(c);
    CGFloat comps[8] = { 1, 1, 1, 0.20, 1, 1, 1, 0 }, locs[2] = { 0, 1 };
    CGGradientRef g = CGGradientCreateWithColorComponents(sf_space(), comps, locs, 2);
    CGContextDrawLinearGradient(c, g, CGPointMake(0, 5), CGPointMake(0, 48), 0);
    CGGradientRelease(g);
    CGContextRestoreGState(c);
    sf_rr(c, 9, 9, 82, 82, 16); sf_stroke(c, 0xFFFFFF, 0.14, 1); CGContextStrokePath(c);
}

static void sf_hex(CGFloat *out, CGFloat cx, CGFloat cy, CGFloat r, CGFloat startDeg) {
    for (int i = 0; i < 6; i++) {
        CGFloat a = (startDeg + 60 * i) * M_PI / 180.0;
        out[i * 2] = cx + r * cos(a); out[i * 2 + 1] = cy + r * sin(a);
    }
}

static void sf_spark(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, sfc h, CGFloat a) {
    CGFloat p[16] = { cx, cy - r, cx + r * .22, cy - r * .22, cx + r, cy, cx + r * .22, cy + r * .22,
                      cx, cy + r, cx - r * .22, cy + r * .22, cx - r, cy, cx - r * .22, cy - r * .22 };
    sf_fill(c, h, a); sf_poly(c, p, 8); CGContextFillPath(c);
}

#pragma mark - Shared shapes and shading

static void sf_ell(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, sfc h, CGFloat a) {
    sf_fill(c, h, a);
    CGContextFillEllipseInRect(c, CGRectMake(cx - rx, cy - ry, rx * 2, ry * 2));
}
static void sf_tri(CGContextRef c, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, sfc fill, sfc rim, CGFloat line) {
    CGFloat p[6] = { x0, y0, x1, y1, x2, y2 };
    sf_poly(c, p, 3); sf_fill(c, fill, 1); CGContextFillPath(c);
    if (line > 0) { sf_poly(c, p, 3); sf_stroke(c, rim, 1, line); CGContextStrokePath(c); }
}
/// Quadratic curved stroke through three points.
static void sf_curve(CGContextRef c, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, sfc h, CGFloat a, CGFloat w) {
    sf_stroke(c, h, a, w);
    for (int i = 0; i <= 16; i++) {
        CGFloat t = i / 16.0, u = 1 - t;
        CGFloat x = u * u * x0 + 2 * u * t * x1 + t * t * x2, y = u * u * y0 + 2 * u * t * y1 + t * t * y2;
        if (i == 0) CGContextMoveToPoint(c, x, y); else CGContextAddLineToPoint(c, x, y);
    }
    CGContextStrokePath(c);
}

static uint32_t sf_rs = 1;
static void sf_seed(uint32_t s) { sf_rs = s * 2654435761u + 12345u; }
static CGFloat sf_rnd(void) { sf_rs = sf_rs * 1664525u + 1013904223u; return ((sf_rs >> 8) & 0xFFFF) / 65535.0; }

static sfc sf_mix(sfc a, sfc b, CGFloat t) {
    CGFloat r = SF_R(a) + (SF_R(b) - SF_R(a)) * t, g = SF_G(a) + (SF_G(b) - SF_G(a)) * t, bl = SF_B(a) + (SF_B(b) - SF_B(a)) * t;
    return ((sfc)(r * 255 + .5) << 16) | ((sfc)(g * 255 + .5) << 8) | (sfc)(bl * 255 + .5);
}

/// Three-stop radial fill across the current clip (stops at 0, .5, 1).
static void sf_rad3(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat r, sfc a, sfc b, sfc d) {
    CGFloat comps[12] = { SF_R(a), SF_G(a), SF_B(a), 1, SF_R(b), SF_G(b), SF_B(b), 1, SF_R(d), SF_G(d), SF_B(d), 1 };
    CGFloat locs[3] = { 0, 0.5, 1 };
    CGGradientRef g = CGGradientCreateWithColorComponents(sf_space(), comps, locs, 3);
    CGContextDrawRadialGradient(c, g, CGPointMake(cx, cy), 0, CGPointMake(cx, cy), r, kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
}

/// A lit, rounded volume: an ellipse shaded as if lit from (lx, ly) in unit
/// coordinates (-1..1, up-left is negative). hi / mid / lo are light to shadow.
static void sf_vol(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, sfc hi, sfc mid, sfc lo, CGFloat lx, CGFloat ly) {
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, cx, cy); CGContextScaleCTM(c, rx, ry);
    CGContextAddEllipseInRect(c, CGRectMake(-1, -1, 2, 2)); CGContextClip(c);
    sf_rad3(c, lx, ly, 1.95, hi, mid, lo);
    CGContextRestoreGState(c);
}
/// Same, rotated by `deg` about its centre.
static void sf_vol_rot(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, CGFloat deg, sfc hi, sfc mid, sfc lo, CGFloat lx, CGFloat ly) {
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, cx, cy); CGContextRotateCTM(c, deg * M_PI / 180.0);
    sf_vol(c, 0, 0, rx, ry, hi, mid, lo, lx, ly);
    CGContextRestoreGState(c);
}
/// Soft contact shadow / ambient occlusion blob.
static void sf_soft(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, sfc h, CGFloat a) {
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, cx, cy); CGContextScaleCTM(c, rx, ry);
    sf_glow(c, 0, 0, 1, h, a);
    CGContextRestoreGState(c);
}
/// Dark outline for a volume (thin, translucent, so it reads as an edge, not a cartoon line).
static void sf_edge(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, sfc h, CGFloat a, CGFloat w) {
    sf_stroke(c, h, a, w);
    CGContextStrokeEllipseInRect(c, CGRectMake(cx - rx, cy - ry, rx * 2, ry * 2));
}
/// Fur: many fine hairs radiating from the centre of an ellipse, clipped to it.
static void sf_fur(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, sfc dark, sfc light, int count, CGFloat len, CGFloat w) {
    CGContextSaveGState(c);
    CGContextAddEllipseInRect(c, CGRectMake(cx - rx, cy - ry, rx * 2, ry * 2)); CGContextClip(c);
    for (int i = 0; i < count; i++) {
        CGFloat th = sf_rnd() * 2 * M_PI, rho = sqrt(sf_rnd()) * 1.05;
        CGFloat x = cx + cos(th) * rx * rho, y = cy + sin(th) * ry * rho;
        CGFloat d = th + (sf_rnd() - .5) * .7, l = len * (.5 + sf_rnd());
        int lit = (x < cx + rx * .1 && y < cy) ? sf_rnd() < .72 : sf_rnd() < .28;
        sf_line(c, x, y, x + cos(d) * l, y + sin(d) * l, lit ? light : dark, .16 + sf_rnd() * .3, w * (.7 + sf_rnd() * .6));
    }
    CGContextRestoreGState(c);
}
/// A glossy eye with socket shadow, shaded eyeball, iris, pupil and catchlights.
static void sf_eye3d(CGContextRef c, CGFloat x, CGFloat y, CGFloat r, sfc irisHi, sfc irisLo, int slit) {
    sf_soft(c, x, y + r * .1, r * 1.9, r * 1.5, 0x000000, .55);
    sf_vol(c, x, y, r, r * .86, 0xF6EEDC, 0xD2C2A0, 0x6A5A40, -.3, -.5);
    sf_vol(c, x + r * .04, y, r * .66, r * .66, irisHi, irisLo, 0x140A04, -.15, -.35);
    sf_ell(c, x + r * .04, y, slit ? r * .13 : r * .3, slit ? r * .55 : r * .3, 0x030201, 1);
    sf_ell(c, x, y - r * .62, r * 1.15, r * .42, 0x000000, .30);
    sf_circle(c, x - r * .26, y - r * .3, r * .2, 0xFFFFFF, .95);
    sf_circle(c, x + r * .22, y + r * .22, r * .09, 0xFFFFFF, .5);
}

/// The cell: a deep, lit alcove. `glow` is the key-light colour, `mid`/`dark` the wall tones.
static void sf_frame(CGContextRef c, sfc glow, sfc mid, sfc dark) {
    sf_rr(c, 7, 7, 86, 86, 16); sf_fill(c, 0x000000, 1); CGContextFillPath(c);
    CGContextSaveGState(c);
    sf_rr(c, 8.5, 8.5, 83, 83, 15); CGContextClip(c);
    sf_rad3(c, 50, 38, 82, mid, sf_mix(mid, dark, .55), dark);
    sf_glow(c, 50, 34, 52, glow, .45);
    sf_ell(c, 50, 8, 46, 10, 0xFFFFFF, .06);
    CGContextRestoreGState(c);
    sf_rr(c, 8.5, 8.5, 83, 83, 15); sf_stroke(c, 0x000000, .85, 2.4); CGContextStrokePath(c);
    sf_rr(c, 10.2, 10.2, 79.6, 79.6, 13.5); sf_stroke(c, 0xFFE9B0, .35, 1.1); CGContextStrokePath(c);
}
static void sf_clip_frame(CGContextRef c) { sf_rr(c, 8.5, 8.5, 83, 83, 15); CGContextClip(c); }

static void sf_cyl(CGContextRef c, CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r, sfc a, sfc b, sfc d) {
    CGContextSaveGState(c);
    sf_rr(c, x, y, w, h, r); CGContextClip(c);
    sfc cols[5] = { d, a, b, a, d };
    CGFloat comps[20]; CGFloat locs[5] = { 0, .22, .42, .72, 1 };
    for (int i = 0; i < 5; i++) { comps[i * 4] = SF_R(cols[i]); comps[i * 4 + 1] = SF_G(cols[i]); comps[i * 4 + 2] = SF_B(cols[i]); comps[i * 4 + 3] = 1; }
    CGGradientRef g = CGGradientCreateWithColorComponents(sf_space(), comps, locs, 5);
    CGContextDrawLinearGradient(c, g, CGPointMake(x, y), CGPointMake(x + w, y), 0);
    CGGradientRelease(g);
    CGContextRestoreGState(c);
}

#pragma mark - Reel symbols (100x100)

// 0 Zebra
static void sf_sym_zebra(CGContextRef c) {
    sf_frame(c, 0xFFE0B0, 0x5A4630, 0x120C06);
    sf_seed(33);
    CGContextSaveGState(c); sf_clip_frame(c);
    // shoulders, striped
    sf_vol(c, 50, 104, 46, 26, 0xFFFFF6, 0xD2D4DC, 0x4A4C58, -.2, -.7);
    CGContextSaveGState(c); sf_rr(c, 4, 80, 92, 30, 15); CGContextClip(c);
    for (int i = 0; i < 9; i++) sf_curve(c, 6 + i * 11, 78, 10 + i * 11, 90, 4 + i * 11, 104, 0x0C0C10, .92, 4);
    CGContextRestoreGState(c);
    // ears
    sf_vol_rot(c, 30, 20, 6, 12.5, -22, 0xFFFFF4, 0xC8CAD2, 0x4A4C58, -.3, -.5);
    sf_vol_rot(c, 70, 20, 6, 12.5, 22, 0xFFFFF4, 0xC8CAD2, 0x4A4C58, -.3, -.5);
    sf_ell(c, 30.6, 21, 2.6, 8, 0x3A2222, .8); sf_ell(c, 69.4, 21, 2.6, 8, 0x3A2222, .8);
    sf_line(c, 26.5, 9, 27.5, 13, 0x0C0C10, 1, 2); sf_line(c, 73.5, 9, 72.5, 13, 0x0C0C10, 1, 2);
    // head
    sf_vol(c, 50, 47, 22, 29, 0xFFFFF8, 0xDADCE4, 0x565868, -.25, -.6);
    CGContextSaveGState(c); sf_rr(c, 28, 18, 44, 58, 22); CGContextClip(c);
    // stripes sweep from the crown down and out toward the cheeks
    sf_curve(c, 40, 18, 38, 32, 32, 44, 0x0C0C10, .95, 3.4);
    sf_curve(c, 60, 18, 62, 32, 68, 44, 0x0C0C10, .95, 3.4);
    sf_curve(c, 33, 30, 30, 42, 29, 56, 0x0C0C10, .95, 3);
    sf_curve(c, 67, 30, 70, 42, 71, 56, 0x0C0C10, .95, 3);
    sf_curve(c, 36, 50, 33, 60, 36, 70, 0x0C0C10, .9, 2.8);
    sf_curve(c, 64, 50, 67, 60, 64, 70, 0x0C0C10, .9, 2.8);
    sf_curve(c, 44, 26, 43, 36, 45, 46, 0x0C0C10, .9, 2.2);
    sf_curve(c, 56, 26, 57, 36, 55, 46, 0x0C0C10, .9, 2.2);
    sf_glow(c, 44, 30, 16, 0xFFFFFF, .35); sf_glow(c, 78, 70, 20, 0x000000, .3);
    CGContextRestoreGState(c);
    // erect mane over the forehead
    for (int i = 0; i < 11; i++) {
        CGFloat x = 40 + i * 2, bend = (i - 5) * .9;
        sf_line(c, x, 24, x + bend, 14 + (i % 2) * 1.5, 0x08080C, .97, 1.9);
        sf_line(c, x, 24, x + bend * .6, 17, 0x44444E, .45, .6);
    }
    // muzzle
    sf_vol(c, 50, 69, 15.5, 12.5, 0x8E8E9A, 0x4A4A56, 0x14141A, -.3, -.6);
    sf_ell(c, 50, 64, 11, 4, 0xDCCFC0, .35);
    sf_ell(c, 43.5, 70, 3, 3.8, 0x08080C, .95); sf_ell(c, 56.5, 70, 3, 3.8, 0x08080C, .95);
    sf_ell(c, 42.8, 68.8, 1, 1.2, 0xFFFFFF, .28); sf_ell(c, 55.8, 68.8, 1, 1.2, 0xFFFFFF, .28);
    sf_curve(c, 40, 77, 50, 81, 60, 77, 0x08080C, .8, 1.4);
    sf_edge(c, 50, 69, 15.5, 12.5, 0x000000, .35, 1);
    // eyes
    sf_ell(c, 38.5, 44, 6.4, 4.4, 0x0C0C10, .8); sf_ell(c, 61.5, 44, 6.4, 4.4, 0x0C0C10, .8);
    sf_eye3d(c, 38.5, 44.4, 3.7, 0x8A5420, 0x1E0E04, 0);
    sf_eye3d(c, 61.5, 44.4, 3.7, 0x8A5420, 0x1E0E04, 0);
    CGContextRestoreGState(c);
}

// 1 Binoculars
static void sf_sym_binoculars(CGContextRef c) {
    sf_frame(c, 0x88AAD8, 0x2A3850, 0x080B12);
    sf_soft(c, 50, 84, 36, 5, 0x000000, .7);
    // bridge
    sf_cyl(c, 42, 38, 16, 22, 3, 0x6A6E78, 0xA4A8B2, 0x16181C);
    sf_ell(c, 50, 49, 3, 3, 0xD8B25A, 1); sf_circle(c, 49.3, 48.2, 1.1, 0xFFF4C0, 1);
    for (int i = 0; i < 2; i++) {
        CGFloat cx = i ? 69 : 31;
        // eyepiece tube (top) and body
        sf_cyl(c, cx - 9, 17, 18, 22, 4, 0x3A3E46, 0x6C727E, 0x0C0E12);
        sf_ell(c, cx, 17.5, 9, 3, 0x1A1C20, 1); sf_ell(c, cx, 17.3, 6.5, 2, 0x0A0B0E, 1);
        sf_cyl(c, cx - 13, 34, 26, 30, 7, 0x2A2D34, 0x555B66, 0x08090C);
        // rubber armor texture
        for (int k = 0; k < 7; k++) sf_line(c, cx - 11, 40 + k * 3.4, cx + 11, 40 + k * 3.4, 0x000000, .28, .9);
        // objective housing
        sf_cyl(c, cx - 15, 58, 30, 24, 8, 0x3A3E48, 0x7A808C, 0x0A0C10);
        sf_vol(c, cx, 80, 14.5, 5.2, 0xA8AEBA, 0x5A606C, 0x14161A, -.2, -.5);
        sf_vol(c, cx, 79.4, 12, 4.1, 0x2B5C9A, 0x143064, 0x050A18, -.3, -.4);
        sf_ell(c, cx - 3, 78.4, 5, 1.5, 0xFFFFFF, .65); sf_ell(c, cx + 4, 80.2, 3, 1, 0xB070FF, .5);
        sf_line(c, cx - 10, 42, cx - 10, 74, 0xFFFFFF, .14, 2.2);
    }
}

// 2 Wild boar
static void sf_sym_boar(CGContextRef c) {
    sf_frame(c, 0xE09050, 0x4A3222, 0x0C0705);
    sf_seed(11);
    sf_soft(c, 50, 86, 32, 4, 0x000000, .6);
    // mohawk of long bristles
    for (int i = 0; i < 26; i++) {
        CGFloat t = i / 25.0, x = 30 + t * 40, base = 36 - sin(t * M_PI) * 2;
        CGFloat h = 9 + sin(t * M_PI) * 14 + sf_rnd() * 4;
        sf_line(c, x, base, x + (sf_rnd() - .5) * 4 + (t - .5) * 4, base - h, i % 3 ? 0x1E140C : 0x6A4A30, .95, 2.2 + sf_rnd());
    }
    // ears
    sf_vol_rot(c, 25, 36, 8, 12, -25, 0x7A5A44, 0x3E2A1E, 0x120A06, -.3, -.5);
    sf_vol_rot(c, 75, 36, 8, 12, 25, 0x7A5A44, 0x3E2A1E, 0x120A06, -.3, -.5);
    sf_ell(c, 25, 38, 3.4, 6, 0xB87A70, .6); sf_ell(c, 75, 38, 3.4, 6, 0xB87A70, .6);
    // head
    sf_vol(c, 50, 55, 30, 26, 0x9A7A5E, 0x5A4230, 0x170E08, -.35, -.55);
    sf_fur(c, 50, 55, 30, 26, 0x120A06, 0xC0A07C, 380, 6, .8);
    sf_edge(c, 50, 55, 30, 26, 0x000000, .45, 1.2);
    // brow ridges / eye shadow
    sf_ell(c, 36, 47, 8, 4, 0x000000, .45); sf_ell(c, 64, 47, 8, 4, 0x000000, .45);
    // tusks (behind snout)
    sf_curve(c, 35, 75, 24, 70, 28, 55, 0x4A4030, 1, 6.6); sf_curve(c, 35, 75, 24, 70, 28, 55, 0xFFF4D6, 1, 4.6); sf_curve(c, 34, 74, 25, 69, 28.5, 57, 0xFFFFFF, .7, 1.2);
    sf_curve(c, 65, 75, 76, 70, 72, 55, 0x4A4030, 1, 6.6); sf_curve(c, 65, 75, 76, 70, 72, 55, 0xFFF4D6, 1, 4.6); sf_curve(c, 66, 74, 75, 69, 71.5, 57, 0xFFFFFF, .7, 1.2);
    // snout
    sf_soft(c, 50, 78, 17, 5, 0x000000, .55);
    sf_vol(c, 50, 68, 16, 12, 0xE2B2A0, 0xA8706A, 0x4A2626, -.3, -.5);
    sf_vol(c, 50, 69, 12, 8.5, 0xF0C8B4, 0xC08878, 0x6A3A34, -.3, -.6);
    sf_ell(c, 44, 69, 3, 4.2, 0x1A0A0A, 1); sf_ell(c, 56, 69, 3, 4.2, 0x1A0A0A, 1);
    sf_ell(c, 43.4, 67.6, 1, 1.4, 0xFFFFFF, .4); sf_ell(c, 55.4, 67.6, 1, 1.4, 0xFFFFFF, .4);
    sf_line(c, 50, 77, 50, 80, 0x1A0A0A, .7, 1.2);
    // eyes
    sf_eye3d(c, 37, 50, 4, 0xC47A3A, 0x4A1E0A, 0); sf_eye3d(c, 63, 50, 4, 0xC47A3A, 0x4A1E0A, 0);
    sf_line(c, 30, 43, 42, 47, 0x0A0604, .9, 2.6); sf_line(c, 70, 43, 58, 47, 0x0A0604, .9, 2.6);
}

// 3 Monkey
static void sf_sym_monkey(CGContextRef c) {
    sf_frame(c, 0xFFA848, 0x4E2E16, 0x0E0703);
    sf_seed(5);
    sf_soft(c, 50, 87, 30, 4, 0x000000, .6);
    // ears
    sf_vol(c, 19, 53, 9, 10.5, 0xE8BC94, 0xB58660, 0x4A2A16, -.3, -.4);
    sf_vol(c, 81, 53, 9, 10.5, 0xE8BC94, 0xB58660, 0x4A2A16, -.3, -.4);
    sf_ell(c, 21, 53, 5, 6.5, 0x7A4A32, .5); sf_ell(c, 79, 53, 5, 6.5, 0x7A4A32, .5);
    // head fur
    sf_vol(c, 50, 47, 28, 29, 0xB07840, 0x6C4220, 0x20120A, -.35, -.6);
    sf_fur(c, 50, 47, 28, 29, 0x1C0F06, 0xD0A060, 360, 6.5, .85);
    // crown tuft
    for (int i = 0; i < 14; i++) { CGFloat x = 38 + i * 2.8; sf_line(c, x, 24, x + (i - 7) * .9, 14 + sf_rnd() * 4, i % 2 ? 0x2A180C : 0x9A6A3A, .9, 1.8); }
    // face mask
    sf_vol(c, 41, 51, 12, 12, 0xFBE2C2, 0xE2B68C, 0x8A5A3C, -.3, -.5);
    sf_vol(c, 59, 51, 12, 12, 0xFBE2C2, 0xE2B68C, 0x8A5A3C, -.3, -.5);
    sf_vol(c, 50, 63, 18, 17, 0xFCE6C8, 0xE8BC94, 0x8A5A3C, -.3, -.6);
    sf_vol(c, 50, 70, 11, 7, 0xFFEAD2, 0xEBC8A2, 0x9A6A48, -.3, -.5);
    sf_ell(c, 41, 44, 11, 3.2, 0x2A140A, .35); sf_ell(c, 59, 44, 11, 3.2, 0x2A140A, .35);
    sf_eye3d(c, 41, 50, 5.2, 0xB8782A, 0x3A1E08, 0); sf_eye3d(c, 59, 50, 5.2, 0xB8782A, 0x3A1E08, 0);
    sf_ell(c, 46, 62, 1.6, 2.2, 0x3A1E10, .9); sf_ell(c, 54, 62, 1.6, 2.2, 0x3A1E10, .9);
    sf_curve(c, 41, 71, 50, 77, 59, 71, 0x5A2A22, .95, 2);
    sf_curve(c, 45, 73.3, 50, 75.4, 55, 73.3, 0xFFFFFF, .5, 1.4);
    sf_edge(c, 50, 47, 28, 29, 0x000000, .35, 1.1);
}

// 4 Safari hat
static void sf_sym_hat(CGContextRef c) {
    sf_frame(c, 0xFFD890, 0x4C3C26, 0x100C06);
    sf_seed(8);
    sf_soft(c, 50, 79, 42, 9, 0x000000, .7);
    // brim
    sf_vol(c, 50, 64, 39, 14.5, 0xE2C690, 0xB69660, 0x4A3820, -.2, -.7);
    sf_ell(c, 50, 61, 31, 8.5, 0x7A5E34, .55);
    // crown with side shading
    CGContextSaveGState(c);
    CGFloat cr[16] = { 28, 63, 29, 40, 35, 26, 50, 21, 65, 26, 71, 40, 72, 63, 50, 69 };
    sf_poly(c, cr, 8); CGContextClip(c);
    sfc cc[5] = { 0x5A4426, 0xD6BC84, 0xEBD6A2, 0xB89A62, 0x4A3720 };
    CGFloat comps[20]; CGFloat locs[5] = { 0, .25, .42, .75, 1 };
    for (int i = 0; i < 5; i++) { comps[i * 4] = SF_R(cc[i]); comps[i * 4 + 1] = SF_G(cc[i]); comps[i * 4 + 2] = SF_B(cc[i]); comps[i * 4 + 3] = 1; }
    CGGradientRef g = CGGradientCreateWithColorComponents(sf_space(), comps, locs, 5);
    CGContextDrawLinearGradient(c, g, CGPointMake(28, 0), CGPointMake(72, 0), 0); CGGradientRelease(g);
    for (int i = 0; i < 240; i++) { CGFloat x = 26 + sf_rnd() * 48, y = 20 + sf_rnd() * 50; sf_line(c, x, y, x + sf_rnd() * 2.5, y + sf_rnd() * 1.4, sf_rnd() < .5 ? 0x4A3820 : 0xFFF2D0, .12 + sf_rnd() * .16, .5); }
    sf_ell(c, 50, 25, 14, 3.6, 0x4A3820, .5);          // top dent
    sf_ell(c, 50, 23.5, 9, 1.8, 0xFFF4D4, .25);
    CGContextRestoreGState(c);
    // leather band with stitching
    CGContextSaveGState(c); sf_poly(c, cr, 8); CGContextClip(c);
    CGFloat bd[8] = { 20, 53, 80, 53, 80, 64, 20, 64 };
    sf_poly_lin(c, bd, 4, 0, 53, 0, 64, (sfc[]){ 0x7A4A28, 0x3A200E }, 2, 0x1A0C04, 1);
    CGContextRestoreGState(c);
    for (int i = 0; i < 17; i++) sf_line(c, 31 + i * 2.4, 56.6, 32.2 + i * 2.4, 56.6, 0xE8C890, .65, .8);
    sf_rr_lin(c, 58, 54, 9, 8, 1.5, 0xF0D27A, 0xA07A22, 0x4A3208, 1.1);
    sf_rr(c, 60.2, 56.2, 4.6, 3.6, .8); sf_fill(c, 0x2A1C08, 1); CGContextFillPath(c);
    sf_line(c, 36, 30, 42, 25, 0xFFFFFF, .3, 3);
}

// 5 Giraffe (three-quarter portrait)
static void sf_sym_giraffe(CGContextRef c) {
    sf_frame(c, 0xFFD070, 0x5A4420, 0x100B04);
    sf_seed(21);
    CGContextSaveGState(c); sf_clip_frame(c);
    // neck
    CGFloat nk[8] = { 28, 100, 40, 54, 62, 50, 76, 100 };
    sf_poly_lin(c, nk, 4, 28, 60, 76, 60, (sfc[]){ 0xFFD878, 0xD89038 }, 2, 0x000000, 0);
    CGContextSaveGState(c); sf_poly(c, nk, 4); CGContextClip(c);
    sf_glow(c, 66, 70, 34, 0xFFF0B0, .35); sf_glow(c, 28, 80, 30, 0x000000, .45);
    // net-patterned patches
    for (int r = 0; r < 4; r++) for (int k = 0; k < 4; k++) {
        CGFloat x = 38 + k * 10.5 + (r % 2) * 5 + r * 1.6, y = 60 + r * 11;
        CGFloat rx = 4.6 + sf_rnd() * 1.6, ry = 4 + sf_rnd() * 1.6;
        sf_ell(c, x, y, rx + 1.2, ry + 1.2, 0xF4C070, .5);
        sf_vol_rot(c, x, y, rx, ry, sf_rnd() * 60, 0xA85A24, 0x7A3A14, 0x3A1A08, -.3, -.4);
    }
    CGContextRestoreGState(c);
    // mane
    for (int i = 0; i < 18; i++) { CGFloat y = 56 + i * 2.6; sf_line(c, 38 - i * .5, y, 33 - i * .55, y + 1.5, 0x4A2208, .85, 1.6); }
    CGContextRestoreGState(c);
    // ears
    sf_vol_rot(c, 40, 30, 8, 3.6, -28, 0xD89A44, 0xA86A28, 0x4A2A0C, -.3, -.5);
    sf_vol_rot(c, 72, 24, 8, 3.6, 28, 0xD89A44, 0xA86A28, 0x4A2A0C, -.3, -.5);
    // ossicones
    sf_line(c, 49, 24, 47, 10, 0xC08A3C, 1, 3.2); sf_line(c, 49, 24, 47, 10, 0xFFE2A0, .5, 1);
    sf_line(c, 62, 22, 64, 9, 0xC08A3C, 1, 3.2); sf_line(c, 62, 22, 64, 9, 0xFFE2A0, .5, 1);
    sf_vol(c, 47, 9, 3.6, 3.6, 0x6A4A2A, 0x3A2412, 0x120A04, -.3, -.4); sf_vol(c, 64, 8, 3.6, 3.6, 0x6A4A2A, 0x3A2412, 0x120A04, -.3, -.4);
    for (int i = 0; i < 8; i++) { sf_line(c, 47, 8, 44 + i, 4, 0x1A0E06, .8, .7); sf_line(c, 64, 7, 61 + i, 3, 0x1A0E06, .8, .7); }
    // skull
    sf_vol_rot(c, 56, 36, 17, 13.5, -8, 0xFFE09A, 0xE0A850, 0x7A4A18, -.4, -.6);
    sf_fur(c, 56, 36, 17, 13.5, 0x7A4A18, 0xFFF0C0, 90, 3.5, .6);
    // muzzle
    sf_vol_rot(c, 69, 45, 13, 8.6, 14, 0xFFF0D0, 0xEBC88E, 0x8A5A24, -.4, -.5);
    sf_ell(c, 76, 46, 2.2, 3, 0x2A140A, .95); sf_ell(c, 73, 41.8, 1.6, 1.8, 0x2A140A, .9);
    sf_curve(c, 64, 50, 70, 53, 79, 49, 0x4A2A12, .8, 1.2);
    // brow, eye, lashes
    sf_ell(c, 53, 29.8, 6, 2, 0x4A2A10, .45);
    sf_eye3d(c, 53, 32, 4.4, 0x6A3A14, 0x1A0A02, 0);
    for (int i = 0; i < 5; i++) sf_line(c, 49 + i * 2, 28.5, 48 + i * 2.2, 25.8, 0x1A0A02, .9, .8);
    sf_ell(c, 49, 38, 6, 3.4, 0xA85F1E, .5);
}

// 6 Elephant
static void sf_sym_elephant(CGContextRef c) {
    sf_frame(c, 0xE8D0A0, 0x4A4234, 0x0C0A06);
    sf_seed(30);
    // ears behind the head
    sf_vol_rot(c, 20, 46, 17, 24, 12, 0xB8B4B2, 0x84807E, 0x34322F, -.2, -.5);
    sf_vol_rot(c, 80, 46, 17, 24, -12, 0xB8B4B2, 0x84807E, 0x34322F, .2, -.5);
    sf_ell(c, 21, 50, 9, 15, 0xA87878, .4); sf_ell(c, 79, 50, 9, 15, 0xA87878, .4);
    for (int i = 0; i < 6; i++) { sf_curve(c, 9 + i, 36 + i * 3, 16 + i * 1.5, 52, 12 + i, 66 - i * 2, 0x2A2826, .22, .9); sf_curve(c, 91 - i, 36 + i * 3, 84 - i * 1.5, 52, 88 - i, 66 - i * 2, 0x2A2826, .22, .9); }
    // head
    sf_vol(c, 50, 42, 24, 27, 0xCCC8C6, 0x908C8A, 0x302E2C, -.3, -.55);
    for (int i = 0; i < 18; i++) sf_curve(c, 30 + sf_rnd() * 8, 22 + i * 1.7, 50, 20 + i * 1.7 + 3, 70 - sf_rnd() * 8, 22 + i * 1.7, 0x2A2826, .12 + sf_rnd() * .12, .7);
    sf_fur(c, 50, 42, 24, 27, 0x2A2826, 0xDAD6D2, 120, 2.5, .6);
    // trunk, built as stacked rings
    for (int i = 0; i < 12; i++) {
        CGFloat t = i / 11.0;
        CGFloat x = 50 + t * t * 5 - t * 1.5, y = 54 + t * 36, rx = 9.5 - t * 4.2, ry = 4.8 - t * .5;
        sf_vol(c, x, y, rx, ry, 0xC4C0BE, 0x8A8684, 0x2C2A28, -.3, -.6);
        sf_curve(c, x - rx * .85, y + .6, x, y + ry * .9, x + rx * .85, y + .6, 0x1C1A18, .45, .8);
    }
    sf_vol(c, 54, 91, 3.8, 2.6, 0xC4C0BE, 0x6A6664, 0x1C1A18, -.3, -.5);
    // tusks
    for (int k = 0; k < 2; k++) {
        CGFloat s = k ? 1 : -1, x0 = 50 + s * 9;
        sf_curve(c, x0, 60, x0 + s * 11, 74, x0 + s * 3, 86, 0x4A4030, 1, 6.8);
        sf_curve(c, x0, 60, x0 + s * 11, 74, x0 + s * 3, 86, 0xF6EBCF, 1, 4.8);
        sf_curve(c, x0 + s * -.8, 61, x0 + s * 9.4, 73.4, x0 + s * 2.2, 85, 0xFFFFFF, .65, 1.3);
        sf_curve(c, x0 + s * 1.4, 61, x0 + s * 12, 74.4, x0 + s * 4, 86, 0x6A5A3A, .5, 1);
    }
    // eyes
    sf_ell(c, 39, 38, 6, 2.2, 0x1C1A18, .4); sf_ell(c, 61, 38, 6, 2.2, 0x1C1A18, .4);
    sf_eye3d(c, 39, 41, 3.6, 0x8A5A2A, 0x2A1408, 0); sf_eye3d(c, 61, 41, 3.6, 0x8A5A2A, 0x2A1408, 0);
    sf_curve(c, 33, 38, 39, 35.5, 45, 38, 0x1C1A18, .55, 1.3); sf_curve(c, 55, 38, 61, 35.5, 67, 38, 0x1C1A18, .55, 1.3);
}

static void sf_leopard_rosette(CGContextRef c, CGFloat x, CGFloat y, CGFloat s, CGFloat rot) {
    CGContextSaveGState(c); CGContextTranslateCTM(c, x, y); CGContextRotateCTM(c, rot);
    sf_ell(c, 0, 0, 3.5 * s, 2.8 * s, 0x1E1008, .92);
    sf_ell(c, .2 * s, .1 * s, 1.9 * s, 1.4 * s, 0xE4A850, .85);
    sf_ell(c, -.6 * s, -.6 * s, 1 * s, .6 * s, 0xFFE0A0, .35);
    CGContextRestoreGState(c);
}
// 7 Leopard — premium
static void sf_sym_leopard(CGContextRef c) {
    sf_frame(c, 0xFFC060, 0x5C3C18, 0x0E0803);
    sf_glow(c, 50, 50, 48, 0xFFD890, .25);
    sf_seed(42);
    // ears
    sf_vol(c, 25, 30, 9.5, 9.5, 0xE8B05A, 0xB87A30, 0x4A280C, -.3, -.5);
    sf_vol(c, 75, 30, 9.5, 9.5, 0xE8B05A, 0xB87A30, 0x4A280C, -.3, -.5);
    sf_ell(c, 25, 31, 6, 6, 0x180C06, .95); sf_ell(c, 75, 31, 6, 6, 0x180C06, .95);
    sf_ell(c, 25, 32, 4, 4, 0xE8D4B8, .75); sf_ell(c, 75, 32, 4, 4, 0xE8D4B8, .75);
    // head
    sf_vol(c, 50, 52, 30, 28, 0xF8D890, 0xD89C48, 0x5E3410, -.35, -.55);
    sf_fur(c, 50, 52, 30, 28, 0x6A3A12, 0xFFF0C0, 300, 4, .6);
    // rosettes
    CGFloat sp[][3] = { {38,28,1}, {50,25,.9}, {62,28,1}, {30,36,.9}, {70,36,.9}, {23,50,1}, {77,50,1}, {26,62,.9}, {74,62,.9}, {34,72,.8}, {66,72,.8}, {44,33,.6}, {56,33,.6}, {20,42,.7}, {80,42,.7} };
    for (int i = 0; i < 15; i++) sf_leopard_rosette(c, sp[i][0], sp[i][1], sp[i][2], sf_rnd() * 3);
    sf_edge(c, 50, 52, 30, 28, 0x000000, .4, 1.2);
    // muzzle
    sf_soft(c, 50, 79, 15, 4, 0x000000, .4);
    sf_vol(c, 50, 67, 16, 12.5, 0xFFFDF0, 0xEBD6AC, 0x9A7A4C, -.3, -.5);
    for (int i = 0; i < 4; i++) { sf_ell(c, 40 + i * 1.8, 68 + (i % 2) * 2.4, .7, .7, 0x2A1608, .6); sf_ell(c, 60 - i * 1.8, 68 + (i % 2) * 2.4, .7, .7, 0x2A1608, .6); }
    sf_vol(c, 50, 61, 5.6, 3.8, 0xF2A8A0, 0xB86468, 0x4A2024, -.3, -.5);
    sf_line(c, 50, 63, 50, 68, 0x2A1408, .9, 1);
    sf_curve(c, 41, 73, 46, 76, 50, 69.5, 0x2A1408, .95, 1.7); sf_curve(c, 50, 69.5, 54, 76, 59, 73, 0x2A1408, .95, 1.7);
    for (int i = 0; i < 3; i++) { sf_line(c, 44, 67 + i * 2, 29, 64 + i * 3.4, 0xFFFFFF, .75, .7); sf_line(c, 56, 67 + i * 2, 71, 64 + i * 3.4, 0xFFFFFF, .75, .7); }
    // eyes and tear lines
    sf_eye3d(c, 38.5, 47, 5.2, 0xE8D050, 0x5A7A18, 0); sf_eye3d(c, 61.5, 47, 5.2, 0xE8D050, 0x5A7A18, 0);
    sf_curve(c, 32, 46, 38.5, 41.4, 45, 45.5, 0x120804, .9, 1.7); sf_curve(c, 55, 45.5, 61.5, 41.4, 68, 46, 0x120804, .9, 1.7);
    sf_line(c, 38.5, 54, 36, 63, 0x1E1008, .9, 1.9); sf_line(c, 61.5, 54, 64, 63, 0x1E1008, .9, 1.9);
    sf_line(c, 44, 40, 56, 40, 0x1E1008, .0, 1);
}

// 8 Sun — the wild (single cell)
static void sf_sym_sun(CGContextRef c) {
    sf_frame(c, 0xFFA040, 0x7A2A30, 0x1A0814);
    CGContextSaveGState(c); sf_clip_frame(c);
    sfc sky[4] = { 0x3A1250, 0xB8384A, 0xF27A3A, 0xFFCA6A }; sf_lin(c, 0, 8, 0, 78, sky, 4);
    for (int i = 0; i < 14; i++) {
        CGFloat a = (-176 + i * 13.5) * M_PI / 180;
        CGFloat p[6] = { 50, 50, 50 + 90 * cos(a - .035), 50 + 90 * sin(a - .035), 50 + 90 * cos(a + .035), 50 + 90 * sin(a + .035) };
        sf_poly(c, p, 3); sf_fill(c, 0xFFEAB0, .2); CGContextFillPath(c);
    }
    sf_glow(c, 50, 50, 48, 0xFFE8A0, .9);
    sf_vol(c, 50, 50, 21, 21, 0xFFFFF8, 0xFFE070, 0xFF9020, -.1, -.2);
    sf_ell(c, 44, 42, 8, 4.5, 0xFFFFFF, .5);
    sf_circle(c, 73, 66, 2.2, 0xFFD890, .45); sf_circle(c, 82, 72, 3.4, 0xFF9A50, .3); sf_circle(c, 27, 34, 1.6, 0xFFFFFF, .5);
    sf_fill(c, 0x1A0A10, 1); CGContextFillRect(c, CGRectMake(0, 80, 100, 20));
    CGContextRestoreGState(c);
    sf_line(c, 24, 82, 25, 72, 0x120608, 1, 2); sf_ell(c, 25, 70.6, 10, 3, 0x120608, 1);
    sf_line(c, 78, 82, 77, 74, 0x120608, 1, 1.6); sf_ell(c, 77, 73, 8, 2.4, 0x120608, 1);
}

// 9 Camera — the scatter
static void sf_sym_camera(CGContextRef c) {
    sf_frame(c, 0x8AA0D0, 0x2E3446, 0x07090E);
    sf_soft(c, 50, 82, 38, 5, 0x000000, .7);
    // top hump + hot shoe
    sf_cyl(c, 36, 20, 28, 14, 5, 0x3A3E46, 0x6A707C, 0x0A0B0E);
    sf_rr_lin(c, 46, 15, 8, 6, 1, 0x9AA0AC, 0x4A505C, 0x14161A, .8);
    // body
    sf_rr_lin(c, 11, 29, 78, 50, 8, 0x4A4E58, 0x14161A, 0x000000, 1.2);
    sf_rr(c, 12, 30, 76, 6, 4); sf_fill(c, 0xFFFFFF, .14); CGContextFillPath(c);
    // leatherette grain
    sf_seed(9);
    for (int i = 0; i < 150; i++) {
        CGFloat x = 13 + sf_rnd() * 74, y = 38 + sf_rnd() * 38;
        if (hypot(x - 50, y - 56) < 25) continue;
        sf_circle(c, x, y, .5, 0x000000, .55);
    }
    // grip
    sf_cyl(c, 13, 36, 10, 40, 4, 0x2A2D34, 0x4A4E58, 0x08090C);
    sf_rr(c, 74, 33, 11, 5, 2); sf_fill(c, 0xE0402E, 1); CGContextFillPath(c);
    sf_rr(c, 76, 34, 7, 1.6, .8); sf_fill(c, 0xFF9A88, .6); CGContextFillPath(c);
    sf_vol(c, 72, 25, 5, 3.4, 0xDEE2EA, 0x8A909C, 0x2A2D34, -.3, -.5);
    // lens stack
    sf_soft(c, 51, 60, 29, 29, 0x000000, .55);
    sf_vol(c, 50, 56, 25, 25, 0xE8EAF0, 0x8E94A0, 0x181A1E, -.4, -.6);
    sf_vol(c, 50, 56, 21.5, 21.5, 0x3A3E46, 0x16181C, 0x000000, -.3, -.5);
    for (int i = 0; i < 12; i++) { CGFloat a = i * M_PI / 6; sf_line(c, 50 + cos(a) * 19, 56 + sin(a) * 19, 50 + cos(a) * 21, 56 + sin(a) * 21, 0x6A707C, .6, 1); }
    sf_vol(c, 50, 56, 17, 17, 0x8A90A0, 0x2A2E38, 0x050608, -.4, -.5);
    sf_ell(c, 50, 56, 16, 16, 0xC03A30, .55); sf_vol(c, 50, 56, 15.2, 15.2, 0x2A2E38, 0x0C0E12, 0x000000, -.3, -.4);
    sf_vol(c, 50, 56, 12.5, 12.5, 0x6AB0FF, 0x1E3E90, 0x060A26, -.3, -.45);
    sf_vol(c, 50, 56, 7.5, 7.5, 0x2A1A5A, 0x0A0A30, 0x000000, .2, .3);
    sf_ell(c, 45, 50, 5.6, 3, 0xFFFFFF, .78); sf_ell(c, 55.5, 61.5, 2.6, 1.4, 0xFF80C0, .5); sf_circle(c, 57, 51.5, 1.3, 0xA0E8FF, .6);
    sf_circle(c, 80, 46, 2.2, 0xFFE46A, 1);
}

#pragma mark - Wild block (expanding sun, n reels wide x 3 rows; design grid 100n x 300)

static void sf_sun_block(CGContextRef c, int n) {
    CGFloat W = 100.0 * n;
    sf_rr(c, 4, 4, W - 8, 292, 18); sf_fill(c, 0x000000, 1); CGContextFillPath(c);
    sf_rr(c, 5, 5, W - 10, 290, 17); CGContextSaveGState(c); CGContextClip(c);
    sfc sky[6] = { 0x2A1048, 0x7A2860, 0xD0503C, 0xF88A3C, 0xFFC060, 0xFFE8A0 }; sf_lin(c, 0, 4, 0, 232, sky, 6);
    CGFloat cx = W / 2;
    for (int i = 0; i < 18; i++) {
        CGFloat a = (-180 + i * 10.4) * M_PI / 180;
        CGFloat p[6] = { cx, 150, cx + 420 * cos(a - .03), 150 + 420 * sin(a - .03), cx + 420 * cos(a + .03), 150 + 420 * sin(a + .03) };
        sf_poly(c, p, 3); sf_fill(c, 0xFFF0B8, 0.14); CGContextFillPath(c);
    }
    sf_glow(c, cx, 150, 150, 0xFFF0B0, .85);
    sf_vol(c, cx, 150, 56, 56, 0xFFFFFA, 0xFFE27A, 0xFF9A24, -.12, -.22);
    sf_ell(c, cx - 16, 130, 20, 10, 0xFFFFFF, .5);
    // haze bands
    sf_ell(c, cx, 214, W * .5, 7, 0xFFC890, .3); sf_ell(c, cx, 232, W * .5, 5, 0xFF9060, .3);
    CGContextSaveGState(c); CGContextAddRect(c, CGRectMake(0, 240, W, 60)); CGContextClip(c);
    sf_rad3(c, cx, 240, W * .6, 0x3A1A26, 0x1A0A12, 0x0A0408);
    CGContextRestoreGState(c);
    for (int k = 0; k < 2; k++) {
        CGFloat tx = k ? W - 40 : 38, ty = 244, s = k ? .85 : 1;
        sf_line(c, tx, ty, tx + 3 * s, ty - 34 * s, 0x0A0408, 1, 4 * s);
        sf_ell(c, tx + 3 * s, ty - 38 * s, 30 * s, 8.5 * s, 0xFF9A50, .45);
        sf_ell(c, tx + 3 * s, ty - 36.6 * s, 29 * s, 8 * s, 0x0A0408, 1);
        sf_ell(c, tx - 14 * s, ty - 31 * s, 15 * s, 5 * s, 0x0A0408, 1);
    }
    CGContextRestoreGState(c);
    sf_rr(c, 5, 5, W - 10, 290, 17); sf_stroke(c, 0xFFD890, 1, 3.5); CGContextStrokePath(c);
    sf_rr(c, 9, 9, W - 18, 282, 14); sf_stroke(c, 0xFFFFFF, .22, 1.2); CGContextStrokePath(c);
}

#pragma mark - Meter and scenery

/// Film strip track (400 x 40).
static void sf_film_track(CGContextRef c) {
    sf_rr_lin(c, 2, 4, 396, 32, 7, 0x3A3840, 0x0C0B0E, 0x7A7080, 1.6);
    sf_rr(c, 3, 5, 394, 5, 3); sf_fill(c, 0xFFFFFF, .1); CGContextFillPath(c);
    for (int i = 0; i < 38; i++) {
        sf_rr(c, 10 + i * 10, 6.5, 5, 4.5, 1); sf_fill(c, 0xE8E0CC, 0.75); CGContextFillPath(c);
        sf_rr(c, 10 + i * 10, 29, 5, 4.5, 1); CGContextFillPath(c);
    }
    sf_rr(c, 8, 13, 384, 14, 3); sf_fill(c, 0x000000, 0.6); CGContextFillPath(c);
    sf_rr(c, 8, 13, 384, 14, 3); sf_stroke(c, 0x000000, 1, 1); CGContextStrokePath(c);
}
/// Mini camera used as the meter marker (100x100).
static void sf_meter_camera(CGContextRef c) {
    sf_glow(c, 50, 55, 50, 0xFFD36B, 0.4);
    sf_soft(c, 50, 78, 40, 6, 0x000000, .55);
    sf_rr_lin(c, 10, 30, 80, 48, 9, 0x8A8E98, 0x1A1C22, 0x000000, 2);
    sf_rr(c, 11, 31, 78, 8, 5); sf_fill(c, 0xFFFFFF, .22); CGContextFillPath(c);
    sf_cyl(c, 26, 18, 22, 14, 3, 0x3A3E46, 0x7A808C, 0x0A0B0E);
    sf_vol(c, 50, 55, 22, 22, 0xE8EAF0, 0x8E94A0, 0x181A1E, -.4, -.6);
    sf_vol(c, 50, 55, 16, 16, 0x6AB0FF, 0x1E3E90, 0x060A26, -.3, -.45);
    sf_ell(c, 44, 49, 6, 3.4, 0xFFFFFF, .8);
    sf_circle(c, 80, 40, 3.4, 0xE24A3A, 1);
}
/// Savanna sunset backdrop (400 x 250).
static void sf_backdrop(CGContextRef c) {
    sfc sky[6] = { 0x120A30, 0x4A1E5A, 0xB0404E, 0xF07A3C, 0xFFB254, 0xFFDE98 };
    sf_lin(c, 0, 0, 0, 172, sky, 6);
    sf_seed(2);
    for (int i = 0; i < 40; i++) { CGFloat y = sf_rnd() * 90; sf_circle(c, sf_rnd() * 400, y, .5 + sf_rnd() * 1.0, 0xFFFFFF, .6 - y / 180); }
    sf_glow(c, 290, 152, 150, 0xFFE0A0, .75);
    sf_vol(c, 290, 152, 32, 32, 0xFFFFF8, 0xFFE27A, 0xFF9A28, -.1, -.2);
    sf_ell(c, 90, 70, 70, 6, 0xFF9A6A, .22); sf_ell(c, 250, 96, 90, 5, 0xFFB080, .2); sf_ell(c, 340, 50, 50, 4, 0xC070A0, .25);
    CGFloat hh[18] = { 0, 250, 0, 162, 60, 148, 130, 160, 210, 152, 300, 164, 400, 156, 400, 250, 0, 250 };
    sf_poly(c, hh, 8); sf_fill(c, 0x3A1636, 1); CGContextFillPath(c);
    CGFloat h2[18] = { 0, 250, 0, 176, 80, 168, 170, 178, 260, 170, 340, 180, 400, 172, 400, 250, 0, 250 };
    sf_poly(c, h2, 8); sf_fill(c, 0x24102A, 1); CGContextFillPath(c);
    sf_ell(c, 200, 178, 260, 12, 0xFFA060, .16);
    CGFloat gr[8] = { 0, 250, 0, 192, 400, 188, 400, 250 };
    CGContextSaveGState(c); sf_poly(c, gr, 4); CGContextClip(c);
    sfc g[2] = { 0x2A1230, 0x0A0510 }; sf_lin(c, 0, 188, 0, 250, g, 2); CGContextRestoreGState(c);
    CGFloat tx[3] = { 60, 340, 180 }, ty[3] = { 194, 190, 180 }, ts[3] = { 1.2, 1.0, 0.6 };
    for (int k = 0; k < 3; k++) {
        sf_line(c, tx[k], ty[k], tx[k] + 3 * ts[k], ty[k] - 34 * ts[k], 0x0A0510, 1, 4 * ts[k]);
        sf_ell(c, tx[k] + 3 * ts[k], ty[k] - 40 * ts[k], 36 * ts[k], 9.5 * ts[k], 0xFF9A50, .4);
        sf_ell(c, tx[k] + 3 * ts[k], ty[k] - 38 * ts[k], 34 * ts[k], 9 * ts[k], 0x0A0510, 1);
        sf_ell(c, tx[k] - 12 * ts[k], ty[k] - 33 * ts[k], 16 * ts[k], 6 * ts[k], 0x0A0510, 1);
    }
}
#endif
