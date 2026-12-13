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

#pragma mark - Small shared shapes

static void sf_ell(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, sfc h, CGFloat a) {
    sf_fill(c, h, a);
    CGContextFillEllipseInRect(c, CGRectMake(cx - rx, cy - ry, rx * 2, ry * 2));
}
/// Ellipse filled with a vertical two-colour gradient.
static void sf_ell_lin(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, sfc a, sfc b, sfc rim, CGFloat line) {
    sfc cols[2] = { a, b };
    CGContextSaveGState(c);
    CGContextAddEllipseInRect(c, CGRectMake(cx - rx, cy - ry, rx * 2, ry * 2)); CGContextClip(c);
    sf_lin(c, cx, cy - ry, cx, cy + ry, cols, 2);
    CGContextRestoreGState(c);
    if (line > 0) { sf_stroke(c, rim, 1, line); CGContextStrokeEllipseInRect(c, CGRectMake(cx - rx, cy - ry, rx * 2, ry * 2)); }
}
static void sf_tri(CGContextRef c, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, sfc fill, sfc rim, CGFloat line) {
    CGFloat p[6] = { x0, y0, x1, y1, x2, y2 };
    sf_poly(c, p, 3); sf_fill(c, fill, 1); CGContextFillPath(c);
    if (line > 0) { sf_poly(c, p, 3); sf_stroke(c, rim, 1, line); CGContextStrokePath(c); }
}
/// Quadratic-ish curved stroke through three points (drawn as a short polyline).
static void sf_curve(CGContextRef c, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, sfc h, CGFloat a, CGFloat w) {
    sf_stroke(c, h, a, w);
    for (int i = 0; i <= 16; i++) {
        CGFloat t = i / 16.0, u = 1 - t;
        CGFloat x = u * u * x0 + 2 * u * t * x1 + t * t * x2, y = u * u * y0 + 2 * u * t * y1 + t * t * y2;
        if (i == 0) CGContextMoveToPoint(c, x, y); else CGContextAddLineToPoint(c, x, y);
    }
    CGContextStrokePath(c);
}

#pragma mark - Reel symbols (100x100)

// 0 Acacia — the low pay: flat-topped tree against a sunset.
static void sf_sym_tree(CGContextRef c) {
    sf_plate(c, 0x6FA24A, 0x2F5B2A, 0xC9E6A0);
    CGContextSaveGState(c); sf_rr(c, 9, 9, 82, 82, 16); CGContextClip(c);
    sfc sky[3] = { 0xFFE08A, 0xFFAA55, 0xE9703C }; sf_lin(c, 0, 9, 0, 70, sky, 3);
    sf_ell(c, 68, 38, 11, 11, 0xFFF3C4, 1); sf_glow(c, 68, 38, 26, 0xFFD36B, 0.5);
    sf_fill(c, 0x7A5A2E, 1); CGContextFillRect(c, CGRectMake(0, 70, 100, 30));
    sf_fill(c, 0x4B8A33, 1); CGContextFillRect(c, CGRectMake(0, 76, 100, 20));
    CGContextRestoreGState(c);
    CGFloat t[8] = { 46, 76, 54, 76, 52, 46, 48, 46 }; sf_poly(c, t, 4); sf_fill(c, 0x4A2E18, 1); CGContextFillPath(c);
    sf_line(c, 50, 56, 36, 44, 0x4A2E18, 1, 3.2); sf_line(c, 51, 54, 66, 42, 0x4A2E18, 1, 3.2);
    sf_ell_lin(c, 50, 34, 33, 11, 0x5DB04A, 0x2E6B2C, 0x1E4A1E, 1.5);
    sf_ell(c, 36, 41, 17, 7, 0x3F8E38, 1); sf_ell(c, 66, 40, 16, 7, 0x3A8434, 1);
    sf_ell(c, 44, 29, 14, 4, 0xA6DB7C, 0.55);
}

// 1 Binoculars
static void sf_sym_binoculars(CGContextRef c) {
    sf_plate(c, 0x6C8FB8, 0x28405F, 0xBFD6F0);
    sf_rr_lin(c, 40, 28, 20, 40, 5, 0x5C6572, 0x2B313A, 0x14181E, 2);
    for (int i = 0; i < 2; i++) {
        CGFloat cx = i ? 66 : 34;
        sf_rr_lin(c, cx - 15, 22, 30, 46, 8, 0x68727F, 0x242A33, 0x11151A, 2.2);
        sf_rr_lin(c, cx - 17, 56, 34, 24, 7, 0x4B5461, 0x1C2128, 0x0F1217, 2.2);
        sf_ell(c, cx, 78, 14, 5.5, 0x0E1218, 1);
        sf_ell_lin(c, cx, 78, 11.5, 4.2, 0x7FD7FF, 0x1B5E9A, 0x0A2A4A, 1);
        sf_ell(c, cx - 3, 77, 4, 1.6, 0xFFFFFF, 0.8);
        sf_rr_lin(c, cx - 11, 17, 22, 8, 3, 0x39414C, 0x1A1F26, 0x0F1217, 1.5);
        sf_line(c, cx - 9, 28, cx - 9, 52, 0xFFFFFF, 0.16, 3);
    }
    sf_circle(c, 50, 46, 4, 0xD9B15A, 1); sf_circle(c, 49, 45, 1.5, 0xFFF1B8, 1);
}

// Shared mini-face pieces
static void sf_eye(CGContextRef c, CGFloat x, CGFloat y, CGFloat r) {
    sf_ell(c, x, y, r, r * 1.05, 0xFFFFFF, 1);
    sf_ell(c, x + r * .12, y + r * .05, r * .62, r * .7, 0x2B1A0E, 1);
    sf_circle(c, x - r * .12, y - r * .25, r * .22, 0xFFFFFF, 1);
}

// 2 Wild boar
static void sf_sym_boar(CGContextRef c) {
    sf_plate(c, 0xC4703A, 0x5A2A18, 0xF2C08C);
    // bristly mohawk
    CGFloat m[22] = { 24, 40, 28, 22, 34, 32, 38, 14, 44, 28, 50, 11, 56, 28, 62, 14, 66, 32, 72, 22, 76, 40 };
    sf_poly(c, m, 11); sf_fill(c, 0x2D2018, 1); CGContextFillPath(c);
    // ears
    sf_tri(c, 20, 46, 24, 24, 40, 38, 0x4A3224, 0x1E140C, 1.5);
    sf_tri(c, 80, 46, 76, 24, 60, 38, 0x4A3224, 0x1E140C, 1.5);
    sf_tri(c, 25, 41, 27, 30, 35, 38, 0xC98A78, 0xC98A78, 0);
    sf_tri(c, 75, 41, 73, 30, 65, 38, 0xC98A78, 0xC98A78, 0);
    // head
    sf_ell_lin(c, 50, 52, 31, 28, 0x7A5A44, 0x3C2A1E, 0x1E140C, 2);
    // tusks
    sf_tri(c, 33, 66, 26, 52, 39, 70, 0xFFF6DC, 0x8A7A58, 1.2);
    sf_tri(c, 67, 66, 74, 52, 61, 70, 0xFFF6DC, 0x8A7A58, 1.2);
    // snout
    sf_ell_lin(c, 50, 68, 17, 13, 0xE0A58E, 0xA86A58, 0x5A3024, 1.8);
    sf_ell(c, 44, 68, 3.2, 4.2, 0x3A1A14, 1); sf_ell(c, 56, 68, 3.2, 4.2, 0x3A1A14, 1);
    sf_line(c, 50, 76, 50, 80, 0x3A1A14, 1, 1.6);
    sf_eye(c, 38, 48, 4.4); sf_eye(c, 62, 48, 4.4);
    sf_line(c, 31, 41, 43, 45, 0x1E140C, 1, 2.6); sf_line(c, 69, 41, 57, 45, 0x1E140C, 1, 2.6);
}

// 3 Monkey
static void sf_sym_monkey(CGContextRef c) {
    sf_plate(c, 0xF0A03A, 0xA2501A, 0xFFDFA0);
    sf_ell_lin(c, 20, 54, 11, 13, 0x8A5A32, 0x5A3A1E, 0x3A2412, 1.8);
    sf_ell_lin(c, 80, 54, 11, 13, 0x8A5A32, 0x5A3A1E, 0x3A2412, 1.8);
    sf_ell(c, 20, 54, 6, 8, 0xF0C8A0, 1); sf_ell(c, 80, 54, 6, 8, 0xF0C8A0, 1);
    sf_ell_lin(c, 50, 48, 29, 30, 0xA06A3C, 0x5C3A1E, 0x3A2412, 2);
    // face mask (heart-ish)
    sf_ell(c, 40, 50, 14, 13, 0xF6D3A8, 1); sf_ell(c, 60, 50, 14, 13, 0xF6D3A8, 1);
    sf_ell_lin(c, 50, 66, 18, 14, 0xFFE0BC, 0xE6B488, 0x9A6A44, 1.5);
    sf_eye(c, 40, 48, 5); sf_eye(c, 60, 48, 5);
    sf_line(c, 33, 43, 45, 40, 0x3A2412, 1, 2.4); sf_line(c, 67, 43, 55, 40, 0x3A2412, 1, 2.4);
    sf_ell(c, 46, 62, 1.8, 2.4, 0x5A3A22, 1); sf_ell(c, 54, 62, 1.8, 2.4, 0x5A3A22, 1);
    sf_curve(c, 40, 70, 50, 78, 60, 70, 0x5A2A22, 1, 2.2);
    sf_curve(c, 44, 72, 50, 75, 56, 72, 0xFFFFFF, 0.9, 2.4);
}

// 4 Safari hat
static void sf_sym_hat(CGContextRef c) {
    sf_plate(c, 0xD9C08A, 0x7A6338, 0xFFF0C4);
    sf_ell_lin(c, 50, 64, 40, 13, 0xD9B878, 0xA88848, 0x5A4524, 2);
    sf_ell(c, 50, 60, 36, 9, 0xEAD29C, 1);
    CGFloat cr[16] = { 30, 62, 31, 38, 38, 24, 50, 20, 62, 24, 69, 38, 70, 62, 50, 70 };
    sf_poly_lin(c, cr, 8, 30, 20, 70, 66, (sfc[]){ 0xEED9A4, 0xB89A5C }, 2, 0x5A4524, 2);
    sf_ell(c, 50, 28, 12, 3.5, 0xA88848, 0.7);
    CGFloat band[8] = { 31, 54, 69, 54, 70, 62, 30, 62 };
    sf_poly(c, band, 4); sf_fill(c, 0x7A3B22, 1); CGContextFillPath(c);
    sf_line(c, 31, 54, 69, 54, 0xE9C27A, 1, 1.4);
    sf_tri(c, 58, 54, 66, 40, 70, 56, 0xE24A3A, 0x7A1F18, 1.2);
    sf_line(c, 36, 33, 44, 26, 0xFFFFFF, 0.35, 3);
}

// 5 Giraffe
static void sf_sym_giraffe(CGContextRef c) {
    sf_plate(c, 0xFFD25A, 0xC27A18, 0xFFF0B0);
    // neck
    CGFloat nk[8] = { 40, 100, 44, 52, 62, 52, 66, 100 };
    sf_poly_lin(c, nk, 4, 40, 50, 66, 100, (sfc[]){ 0xFFC24A, 0xE08A22 }, 2, 0x7A4510, 2);
    // spots on neck
    sf_ell(c, 52, 80, 5, 4, 0x8A4A18, 1); sf_ell(c, 58, 68, 4, 3.5, 0x8A4A18, 1); sf_ell(c, 49, 64, 3.5, 3, 0x8A4A18, 1);
    // ears
    sf_ell(c, 36, 38, 8, 4.5, 0xC9822A, 1); sf_ell(c, 72, 38, 8, 4.5, 0xC9822A, 1);
    // head
    sf_ell_lin(c, 54, 38, 18, 15, 0xFFD06A, 0xE09A38, 0x7A4510, 2);
    // snout
    sf_ell_lin(c, 62, 46, 14, 10, 0xFFE9B8, 0xE8B866, 0x8A5518, 1.8);
    sf_ell(c, 66, 45, 1.8, 2.4, 0x5A3010, 1); sf_ell(c, 71, 47, 1.8, 2.4, 0x5A3010, 1);
    sf_eye(c, 50, 34, 4.2);
    sf_line(c, 44, 28, 54, 31, 0x7A4510, 1, 2);
    // ossicones
    sf_line(c, 48, 24, 46, 11, 0xB5701E, 1, 2.4); sf_circle(c, 46, 10, 3.2, 0x5A3010, 1);
    sf_line(c, 60, 24, 62, 11, 0xB5701E, 1, 2.4); sf_circle(c, 62, 10, 3.2, 0x5A3010, 1);
    sf_ell(c, 56, 30, 3, 2.2, 0xA85F1E, 1);
}

// 6 Elephant
static void sf_sym_elephant(CGContextRef c) {
    sf_plate(c, 0x8CA3C2, 0x3A4D6B, 0xD2E2F8);
    // ears
    sf_ell_lin(c, 22, 46, 20, 26, 0x9FB3CE, 0x5C7090, 0x2D3C55, 2);
    sf_ell_lin(c, 78, 46, 20, 26, 0x9FB3CE, 0x5C7090, 0x2D3C55, 2);
    sf_ell(c, 24, 48, 11, 17, 0xE0A8B0, 0.8); sf_ell(c, 76, 48, 11, 17, 0xE0A8B0, 0.8);
    // head
    sf_ell_lin(c, 50, 44, 26, 27, 0xB5C6DE, 0x6F85A6, 0x2D3C55, 2);
    // trunk
    CGFloat tk[14] = { 41, 54, 59, 54, 60, 74, 62, 86, 54, 90, 49, 82, 47, 70 };
    CGFloat tk2[14] = { 41, 54, 59, 54, 58, 74, 57, 84, 52, 85, 49, 78, 43, 70 };
    (void)tk2;
    sf_poly_lin(c, tk, 7, 41, 54, 60, 90, (sfc[]){ 0xAFC0D8, 0x64799A }, 2, 0x2D3C55, 2);
    for (int i = 0; i < 4; i++) sf_line(c, 44 + i * .4, 62 + i * 6, 57, 62 + i * 6, 0x3F5272, 0.5, 1.2);
    // tusks
    sf_curve(c, 40, 62, 31, 80, 40, 88, 0x6E6450, 1, 6); sf_curve(c, 40, 62, 31, 80, 40, 88, 0xFFF8E0, 1, 4);
    sf_curve(c, 60, 62, 69, 80, 60, 88, 0x6E6450, 1, 6); sf_curve(c, 60, 62, 69, 80, 60, 88, 0xFFF8E0, 1, 4);
    sf_eye(c, 40, 40, 4.4); sf_eye(c, 60, 40, 4.4);
    sf_line(c, 33, 36, 44, 33, 0x2D3C55, 0.9, 2.2); sf_line(c, 67, 36, 56, 33, 0x2D3C55, 0.9, 2.2);
}

// 7 Leopard — premium
static void sf_leopard_spots(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat s) {
    sf_ell(c, cx, cy, 3.4 * s, 2.7 * s, 0x2B1A0E, 1);
    sf_ell(c, cx, cy, 1.6 * s, 1.2 * s, 0xE6A54A, 1);
}
static void sf_sym_leopard(CGContextRef c) {
    sf_plate(c, 0xFFC247, 0x9A4A10, 0xFFEFA8);
    sf_glow(c, 50, 50, 46, 0xFFF2A0, 0.5);
    sf_tri(c, 20, 44, 22, 20, 40, 32, 0xE8A23A, 0x4A2A0E, 1.8);
    sf_tri(c, 80, 44, 78, 20, 60, 32, 0xE8A23A, 0x4A2A0E, 1.8);
    sf_tri(c, 25, 40, 26, 27, 35, 33, 0x2B1A0E, 0x2B1A0E, 0);
    sf_tri(c, 75, 40, 74, 27, 65, 33, 0x2B1A0E, 0x2B1A0E, 0);
    sf_ell_lin(c, 50, 52, 31, 28, 0xFFC75A, 0xD8892A, 0x4A2A0E, 2);
    sf_leopard_spots(c, 38, 30, 1); sf_leopard_spots(c, 50, 26, 1); sf_leopard_spots(c, 62, 30, 1);
    sf_leopard_spots(c, 25, 52, 1); sf_leopard_spots(c, 75, 52, 1);
    sf_leopard_spots(c, 29, 64, .9); sf_leopard_spots(c, 71, 64, .9);
    // muzzle
    sf_ell_lin(c, 50, 66, 16, 12, 0xFFF4DC, 0xE8CFA0, 0x8A6030, 1.5);
    sf_tri(c, 45, 60, 55, 60, 50, 67, 0xD66A78, 0x6A2A30, 1.2);
    sf_curve(c, 40, 72, 45, 76, 50, 70, 0x4A2A0E, 1, 1.8); sf_curve(c, 50, 70, 55, 76, 60, 72, 0x4A2A0E, 1, 1.8);
    for (int i = 0; i < 3; i++) { sf_line(c, 42, 70 + i * 2, 30, 68 + i * 3, 0xFFFFFF, 0.8, 0.9); sf_line(c, 58, 70 + i * 2, 70, 68 + i * 3, 0xFFFFFF, 0.8, 0.9); }
    // eyes with tear lines
    sf_ell(c, 39, 48, 6, 5, 0xFFE46A, 1); sf_ell(c, 61, 48, 6, 5, 0xFFE46A, 1);
    sf_ell(c, 39, 48, 1.8, 4.6, 0x120A04, 1); sf_ell(c, 61, 48, 1.8, 4.6, 0x120A04, 1);
    sf_circle(c, 37.6, 46.4, 1.1, 0xFFFFFF, 1); sf_circle(c, 59.6, 46.4, 1.1, 0xFFFFFF, 1);
    sf_line(c, 39, 54, 37, 62, 0x2B1A0E, 1, 2); sf_line(c, 61, 54, 63, 62, 0x2B1A0E, 1, 2);
    sf_line(c, 31, 42, 45, 44, 0x2B1A0E, 1, 2.4); sf_line(c, 69, 42, 55, 44, 0x2B1A0E, 1, 2.4);
}

// 8 Sun — the wild (single cell). Setting sun with acacia silhouette.
static void sf_sym_sun(CGContextRef c) {
    sf_plate(c, 0xFF9A3A, 0x8A1E2A, 0xFFE08A);
    CGContextSaveGState(c); sf_rr(c, 9, 9, 82, 82, 16); CGContextClip(c);
    sfc sky[4] = { 0x5A1E5E, 0xC93A52, 0xFF8A3A, 0xFFD36B }; sf_lin(c, 0, 9, 0, 80, sky, 4);
    for (int i = 0; i < 12; i++) {
        CGFloat a = (-170 + i * 14.5) * M_PI / 180;
        CGFloat p[6] = { 50, 58, 50 + 70 * cos(a - .05), 58 + 70 * sin(a - .05), 50 + 70 * cos(a + .05), 58 + 70 * sin(a + .05) };
        sf_poly(c, p, 3); sf_fill(c, 0xFFE9A0, 0.22); CGContextFillPath(c);
    }
    sf_glow(c, 50, 58, 38, 0xFFF0A8, 0.8);
    sf_ell_lin(c, 50, 58, 22, 22, 0xFFFBD8, 0xFFB52E, 0xFFF3B0, 1.5);
    sf_fill(c, 0x2A1020, 1); CGContextFillRect(c, CGRectMake(0, 76, 100, 24));
    CGContextRestoreGState(c);
    sf_line(c, 30, 76, 31, 64, 0x2A1020, 1, 2.2); sf_line(c, 74, 76, 72, 66, 0x2A1020, 1, 2.2);
    sf_ell(c, 30, 62, 11, 3.5, 0x2A1020, 1); sf_ell(c, 73, 64, 9, 3, 0x2A1020, 1);
}

// 9 Camera — the scatter
static void sf_sym_camera(CGContextRef c) {
    sf_plate(c, 0x4A5568, 0x141A26, 0xB8C6E0);
    sf_rr_lin(c, 14, 30, 72, 50, 8, 0x9AA6BA, 0x4A5468, 0x1A2030, 2.2);
    sf_rr_lin(c, 14, 40, 72, 30, 3, 0x2A303C, 0x14181F, 0x0A0D12, 0);
    sf_rr_lin(c, 22, 20, 20, 12, 3, 0xC9D2E2, 0x7C889E, 0x2A3040, 1.6);
    sf_rr_lin(c, 62, 22, 14, 9, 2, 0xE24A3A, 0x9A2018, 0x4A0F0A, 1.2);
    sf_ell(c, 50, 55, 19, 19, 0x0C0F16, 1);
    sf_ell_lin(c, 50, 55, 16, 16, 0x5A6A86, 0x1A2234, 0x0C0F16, 1.5);
    sf_ell_lin(c, 50, 55, 11.5, 11.5, 0x58C8FF, 0x123E7A, 0x0A2850, 1.2);
    sf_ell(c, 45, 50, 4.5, 3, 0xFFFFFF, 0.75); sf_circle(c, 56, 60, 1.6, 0xFFFFFF, 0.5);
    sf_circle(c, 78, 47, 2.4, 0xFFE46A, 1);
    // film perforation motif
    for (int i = 0; i < 5; i++) { sf_rr(c, 10 + i * 4.2, 84, 2.8, 4.2, 0.8); sf_fill(c, 0xE8EEF8, 0.85); CGContextFillPath(c); sf_rr(c, 62 + i * 5.6, 84, 3.2, 4.2, 0.8); CGContextFillPath(c); }
}

#pragma mark - Wild block (expanding sun, n reels wide x 3 rows; design grid 100n x 300)

static void sf_sun_block(CGContextRef c, int n) {
    CGFloat W = 100.0 * n;
    sf_rr(c, 4, 4, W - 8, 292, 18); CGContextSaveGState(c); CGContextClip(c);
    sfc sky[5] = { 0x3B1650, 0xA02C58, 0xF26A3A, 0xFFB650, 0xFFE59A }; sf_lin(c, 0, 4, 0, 215, sky, 5);
    CGFloat cx = W / 2;
    for (int i = 0; i < 16; i++) {
        CGFloat a = (-180 + i * 11.6) * M_PI / 180;
        CGFloat p[6] = { cx, 150, cx + 400 * cos(a - .04), 150 + 400 * sin(a - .04), cx + 400 * cos(a + .04), 150 + 400 * sin(a + .04) };
        sf_poly(c, p, 3); sf_fill(c, 0xFFF0B0, 0.16); CGContextFillPath(c);
    }
    sf_glow(c, cx, 150, 110, 0xFFF4B0, 0.85);
    sf_ell_lin(c, cx, 150, 52, 52, 0xFFFDE0, 0xFFB42A, 0xFFF6C0, 2.5);
    sf_ell(c, cx - 14, 134, 16, 9, 0xFFFFFF, 0.5);
    sf_fill(c, 0x2A1020, 1); CGContextFillRect(c, CGRectMake(0, 236, W, 64));
    sf_fill(c, 0x3D1630, 1); CGContextFillRect(c, CGRectMake(0, 226, W, 12));
    // acacia silhouettes
    for (int k = 0; k < 2; k++) {
        CGFloat tx = k ? W - 38 : 36, ty = 232, s = k ? 0.8 : 1.0;
        sf_line(c, tx, ty, tx + 2 * s, ty - 30 * s, 0x2A1020, 1, 3.5 * s);
        sf_ell(c, tx + 2 * s, ty - 34 * s, 26 * s, 8 * s, 0x2A1020, 1);
    }
    CGContextRestoreGState(c);
    sf_rr(c, 4, 4, W - 8, 292, 18); sf_stroke(c, 0xFFE9A0, 1, 4); CGContextStrokePath(c);
    sf_rr(c, 9, 9, W - 18, 282, 14); sf_stroke(c, 0xFFFFFF, 0.25, 1.4); CGContextStrokePath(c);
}

#pragma mark - Meter and scenery

/// Film strip track (400 x 40).
static void sf_film_track(CGContextRef c) {
    sf_rr_lin(c, 2, 4, 396, 32, 7, 0x2C2A32, 0x0F0E12, 0x6A6070, 2);
    for (int i = 0; i < 38; i++) {
        sf_rr(c, 10 + i * 10, 6.5, 5, 4.5, 1); sf_fill(c, 0xE8E0CC, 0.7); CGContextFillPath(c);
        sf_rr(c, 10 + i * 10, 29, 5, 4.5, 1); CGContextFillPath(c);
    }
    sf_rr(c, 8, 13, 384, 14, 3); sf_fill(c, 0x000000, 0.55); CGContextFillPath(c);
}
/// Mini camera used as the meter marker (100x100).
static void sf_meter_camera(CGContextRef c) {
    sf_glow(c, 50, 55, 50, 0xFFD36B, 0.4);
    sf_rr_lin(c, 12, 30, 76, 48, 9, 0xF2F4FA, 0x8A94AA, 0x2A3040, 3);
    sf_rr_lin(c, 24, 18, 22, 14, 3, 0xDDE3F0, 0x8A94AA, 0x2A3040, 2.4);
    sf_ell(c, 50, 54, 18, 18, 0x10141C, 1);
    sf_ell_lin(c, 50, 54, 13, 13, 0x7FD7FF, 0x1B5E9A, 0x0A2A4A, 1.5);
    sf_ell(c, 45, 49, 4.5, 3, 0xFFFFFF, 0.8);
    sf_circle(c, 78, 38, 3, 0xE24A3A, 1);
}
/// Savanna sunset backdrop (400 x 250).
static void sf_backdrop(CGContextRef c) {
    sfc sky[5] = { 0x1A0F3A, 0x6A2468, 0xD8503A, 0xFF9A40, 0xFFD680 };
    sf_lin(c, 0, 0, 0, 170, sky, 5);
    for (int i = 0; i < 26; i++) {
        CGFloat x = fmod(i * 97.3 + 11, 400), y = fmod(i * 41.7 + 5, 80);
        sf_circle(c, x, y, 0.5 + fmod(i * 0.37, 1.0), 0xFFFFFF, 0.55 - y / 200);
    }
    sf_glow(c, 290, 150, 130, 0xFFE09A, 0.7);
    sf_ell_lin(c, 290, 150, 34, 34, 0xFFFBD8, 0xFFAA2A, 0xFFF0B0, 0);
    // distant hills
    CGFloat h1[14] = { 0, 170, 0, 150, 60, 138, 130, 152, 210, 144, 300, 158, 400, 150 };
    CGFloat hp[18]; for (int i = 0; i < 7; i++) { hp[i * 2] = h1[i * 2]; hp[i * 2 + 1] = h1[i * 2 + 1]; }
    CGFloat hh[18] = { 0, 250, 0, 160, 60, 146, 130, 158, 210, 150, 300, 162, 400, 154, 400, 250, 0, 250 };
    (void)hp; sf_poly(c, hh, 8); sf_fill(c, 0x3A1636, 1); CGContextFillPath(c);
    CGFloat gr[8] = { 0, 250, 0, 188, 400, 184, 400, 250 };
    sfc g[2] = { 0x2A1230, 0x0F0814 }; CGContextSaveGState(c); sf_poly(c, gr, 4); CGContextClip(c); sf_lin(c, 0, 184, 0, 250, g, 2); CGContextRestoreGState(c);
    // acacia silhouettes
    CGFloat tx[3] = { 60, 340, 180 }, ty[3] = { 190, 186, 176 }, ts[3] = { 1.2, 1.0, 0.6 };
    for (int k = 0; k < 3; k++) {
        sf_line(c, tx[k], ty[k], tx[k] + 3 * ts[k], ty[k] - 34 * ts[k], 0x0E0712, 1, 4 * ts[k]);
        sf_ell(c, tx[k] + 3 * ts[k], ty[k] - 38 * ts[k], 34 * ts[k], 9 * ts[k], 0x0E0712, 1);
        sf_ell(c, tx[k] - 12 * ts[k], ty[k] - 33 * ts[k], 16 * ts[k], 6 * ts[k], 0x0E0712, 1);
    }
}
#endif
