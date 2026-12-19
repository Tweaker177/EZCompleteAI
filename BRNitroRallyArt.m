// BRNitroRallyArt.m
// EZCompleteUI — Nitro Rally
//
// Symbol illustrations drawn in code on a 100 x 100 grid: traffic cone, tyre,
// wrench, fuel can, helmet, trophy, speedometer, race car, the flag wild
// (single cell and stretched multi-reel blocks) and the nitro scatter.

#import "BRNitroRallyArt.h"

#pragma mark - Drawing helpers

static UIColor *HX(uint32_t hex, CGFloat alpha) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0 green:((hex >> 8) & 0xFF) / 255.0 blue:(hex & 0xFF) / 255.0 alpha:alpha];
}
#define HEX(h) HX((h), 1.0)

static CGGradientRef MakeGradient(NSArray<UIColor *> *colors) {
    NSMutableArray *cg = [NSMutableArray arrayWithCapacity:colors.count];
    for (UIColor *color in colors) [cg addObject:(__bridge id)color.CGColor];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)cg, NULL);
    CGColorSpaceRelease(space);
    return gradient; // caller releases
}

static void LinearFill(CGContextRef c, UIBezierPath *path, NSArray<UIColor *> *colors, CGPoint from, CGPoint to) {
    CGContextSaveGState(c);
    [path addClip];
    CGGradientRef g = MakeGradient(colors);
    CGContextDrawLinearGradient(c, g, from, to, kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
    CGContextRestoreGState(c);
}

static void RadialFill(CGContextRef c, UIBezierPath *path, NSArray<UIColor *> *colors, CGPoint center, CGFloat radius) {
    CGContextSaveGState(c);
    [path addClip];
    CGGradientRef g = MakeGradient(colors);
    CGContextDrawRadialGradient(c, g, center, 0, center, radius, kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
    CGContextRestoreGState(c);
}

static void Stroke(UIBezierPath *path, UIColor *color, CGFloat width) {
    [color setStroke];
    path.lineWidth = width;
    path.lineCapStyle = kCGLineCapRound;
    path.lineJoinStyle = kCGLineJoinRound;
    [path stroke];
}

static void Fill(UIBezierPath *path, UIColor *color) { [color setFill]; [path fill]; }

static UIBezierPath *Oval(CGFloat x, CGFloat y, CGFloat w, CGFloat h) { return [UIBezierPath bezierPathWithOvalInRect:CGRectMake(x, y, w, h)]; }
static UIBezierPath *Disc(CGFloat cx, CGFloat cy, CGFloat r) { return Oval(cx - r, cy - r, r * 2, r * 2); }
static UIBezierPath *RoundRect(CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r) { return [UIBezierPath bezierPathWithRoundedRect:CGRectMake(x, y, w, h) cornerRadius:r]; }

static void Line(CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, UIColor *color, CGFloat width) {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(x1, y1)];
    [p addLineToPoint:CGPointMake(x2, y2)];
    Stroke(p, color, width);
}

static void DrawGlyph(NSString *text, CGRect rect, CGFloat size, UIColor *color) {
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.alignment = NSTextAlignmentCenter;
    NSDictionary *attrs = @{ NSFontAttributeName: [UIFont systemFontOfSize:size weight:UIFontWeightHeavy],
                             NSForegroundColorAttributeName: color,
                             NSParagraphStyleAttributeName: style };
    CGSize textSize = [text sizeWithAttributes:attrs];
    CGRect box = CGRectMake(rect.origin.x, rect.origin.y + (rect.size.height - textSize.height) / 2.0, rect.size.width, textSize.height);
    [text drawInRect:box withAttributes:attrs];
}

/// Runs `body` with the context mirrored left-to-right about x = 50 when `mirrored`.
#if 0
// WithMirror is part of the shared slot-art toolkit; Nitro Rally's
// artwork does not call it. Kept, commented out, for future art passes.
static void WithMirror(CGContextRef c, BOOL mirrored, void (^body)(void)) {
    CGContextSaveGState(c);
    if (mirrored) { CGContextTranslateCTM(c, 100, 0); CGContextScaleCTM(c, -1, 1); }
    body();
    CGContextRestoreGState(c);
}
#endif

static void DrawSparkle(CGFloat cx, CGFloat cy, CGFloat r, UIColor *color) {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(cx, cy - r)];
    [p addLineToPoint:CGPointMake(cx + r * .22, cy - r * .22)];
    [p addLineToPoint:CGPointMake(cx + r, cy)];
    [p addLineToPoint:CGPointMake(cx + r * .22, cy + r * .22)];
    [p addLineToPoint:CGPointMake(cx, cy + r)];
    [p addLineToPoint:CGPointMake(cx - r * .22, cy + r * .22)];
    [p addLineToPoint:CGPointMake(cx - r, cy)];
    [p addLineToPoint:CGPointMake(cx - r * .22, cy - r * .22)];
    [p closePath];
    Fill(p, color);
}


static void Checker(CGContextRef c, UIBezierPath *clip, CGRect r, int cols, int rows, uint32_t a, uint32_t b) {
    CGContextSaveGState(c);
    [clip addClip];
    CGFloat cw = r.size.width / cols, ch = r.size.height / rows;
    for (int y = 0; y < rows; y++) for (int x = 0; x < cols; x++) {
        Fill([UIBezierPath bezierPathWithRect:CGRectMake(r.origin.x + x * cw, r.origin.y + y * ch, cw + .3, ch + .3)], ((x + y) % 2) ? HEX(a) : HEX(b));
    }
    CGContextRestoreGState(c);
}

#pragma mark - Symbols

static void DrawCone(CGContextRef c) {
    Fill(Oval(18, 82, 64, 12), HX(0x000000, .25));
    UIBezierPath *base = RoundRect(14, 76, 72, 14, 4);
    LinearFill(c, base, @[HEX(0x4A4F5C), HEX(0x1E222B)], CGPointMake(50, 76), CGPointMake(50, 90));
    Stroke([base copy], HEX(0x0E1016), 1.2);
    UIBezierPath *cone = [UIBezierPath bezierPath];
    [cone moveToPoint:CGPointMake(43, 10)];
    [cone addLineToPoint:CGPointMake(57, 10)];
    [cone addLineToPoint:CGPointMake(80, 78)];
    [cone addLineToPoint:CGPointMake(20, 78)];
    [cone closePath];
    LinearFill(c, cone, @[HEX(0xFF9A3C), HEX(0xFF5A14), HEX(0xD93F08)], CGPointMake(20, 40), CGPointMake(80, 40));
    CGContextSaveGState(c);
    [cone addClip];
    UIBezierPath *s1 = [UIBezierPath bezierPath];
    [s1 moveToPoint:CGPointMake(33, 32)]; [s1 addLineToPoint:CGPointMake(67, 32)]; [s1 addLineToPoint:CGPointMake(71, 46)]; [s1 addLineToPoint:CGPointMake(29, 46)]; [s1 closePath];
    Fill(s1, HEX(0xFFFFFF));
    UIBezierPath *s2 = [UIBezierPath bezierPath];
    [s2 moveToPoint:CGPointMake(25, 58)]; [s2 addLineToPoint:CGPointMake(75, 58)]; [s2 addLineToPoint:CGPointMake(79, 71)]; [s2 addLineToPoint:CGPointMake(21, 71)]; [s2 closePath];
    Fill(s2, HEX(0xFFFFFF));
    Fill([UIBezierPath bezierPathWithRect:CGRectMake(30, 0, 8, 100)], HX(0xFFFFFF, .22));
    CGContextRestoreGState(c);
    Stroke([cone copy], HEX(0x8A2A04), 1.6);
    Fill(Oval(42, 6, 16, 7), HEX(0xE04A0A));
}

static void DrawTire(CGContextRef c) {
    Fill(Oval(14, 84, 72, 10), HX(0x000000, .22));
    UIBezierPath *tire = Disc(50, 48, 42);
    RadialFill(c, tire, @[HEX(0x4A4A52), HEX(0x1A1A20), HEX(0x08080C)], CGPointMake(42, 38), 56);
    for (int k = 0; k < 24; k++) {
        CGFloat a = k * (M_PI / 12);
        Line(50 + cos(a) * 36, 48 + sin(a) * 36, 50 + cos(a) * 42, 48 + sin(a) * 42, HEX(0x000000), 3.2);
    }
    Stroke([Disc(50, 48, 42) copy], HEX(0x000000), 1.6);
    Stroke([Disc(50, 48, 35) copy], HX(0xFFFFFF, .18), 1.0);
    UIBezierPath *stripe = [UIBezierPath bezierPathWithArcCenter:CGPointMake(50, 48) radius:31 startAngle:M_PI * 1.05 endAngle:M_PI * 1.55 clockwise:YES];
    Stroke(stripe, HEX(0xE8262E), 3.2);
    UIBezierPath *rim = Disc(50, 48, 24);
    RadialFill(c, rim, @[HEX(0xFFFFFF), HEX(0xC8D0DA), HEX(0x7C8794)], CGPointMake(44, 42), 30);
    Stroke([rim copy], HEX(0x4A525E), 1.4);
    for (int k = 0; k < 5; k++) {
        CGFloat a = -M_PI_2 + k * (2 * M_PI / 5);
        Line(50, 48, 50 + cos(a) * 21, 48 + sin(a) * 21, HEX(0x5A6370), 5.5);
        Line(50, 48, 50 + cos(a) * 21, 48 + sin(a) * 21, HEX(0xDDE3EA), 3.0);
    }
    UIBezierPath *hub = Disc(50, 48, 6.5);
    RadialFill(c, hub, @[HEX(0xFFE08A), HEX(0xC8921E)], CGPointMake(48, 46), 8);
    Stroke([hub copy], HEX(0x6A4A08), 1.0);
    for (int k = 0; k < 5; k++) {
        CGFloat a = k * (2 * M_PI / 5);
        Fill(Disc(50 + cos(a) * 14, 48 + sin(a) * 14, 1.7), HEX(0x3A4048));
    }
}

static void DrawWrench(CGContextRef c) {
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, 50, 50);
    CGContextRotateCTM(c, -M_PI / 4);
    UIBezierPath *handle = RoundRect(-7, -22, 14, 74, 7);
    LinearFill(c, handle, @[HEX(0xF2F5F8), HEX(0xA8B2BE), HEX(0x6A7480)], CGPointMake(-7, 0), CGPointMake(7, 0));
    Stroke([handle copy], HEX(0x3A424C), 1.4);
    UIBezierPath *grip = RoundRect(-7, 20, 14, 26, 6);
    LinearFill(c, grip, @[HEX(0xFF5A4A), HEX(0xC8201A)], CGPointMake(-7, 0), CGPointMake(7, 0));
    for (int k = 0; k < 4; k++) Line(-7, 25 + k * 6, 7, 25 + k * 6, HX(0x000000, .3), 1.2);
    Stroke([grip copy], HEX(0x6A0E0A), 1.2);
    UIBezierPath *head = [UIBezierPath bezierPath];
    [head moveToPoint:CGPointMake(-8, -20)];
    [head addCurveToPoint:CGPointMake(-20, -38) controlPoint1:CGPointMake(-20, -22) controlPoint2:CGPointMake(-22, -30)];
    [head addCurveToPoint:CGPointMake(-8, -52) controlPoint1:CGPointMake(-18, -46) controlPoint2:CGPointMake(-14, -50)];
    [head addLineToPoint:CGPointMake(-6, -36)];
    [head addLineToPoint:CGPointMake(6, -36)];
    [head addLineToPoint:CGPointMake(8, -52)];
    [head addCurveToPoint:CGPointMake(20, -38) controlPoint1:CGPointMake(14, -50) controlPoint2:CGPointMake(18, -46)];
    [head addCurveToPoint:CGPointMake(8, -20) controlPoint1:CGPointMake(22, -30) controlPoint2:CGPointMake(20, -22)];
    [head closePath];
    LinearFill(c, head, @[HEX(0xFFFFFF), HEX(0xB4BEC9), HEX(0x6A7480)], CGPointMake(-20, -50), CGPointMake(20, -20));
    Stroke([head copy], HEX(0x3A424C), 1.6);
    Fill(Oval(-14, -46, 8, 14), HX(0xFFFFFF, .7));
    CGContextRestoreGState(c);
    DrawSparkle(78, 22, 6, HX(0xFFFFFF, .95));
}

static void DrawFuel(CGContextRef c) {
    Fill(Oval(14, 86, 72, 9), HX(0x000000, .22));
    UIBezierPath *can = RoundRect(16, 22, 62, 66, 9);
    LinearFill(c, can, @[HEX(0xFF6A5A), HEX(0xE0262A), HEX(0x8E0F14)], CGPointMake(16, 30), CGPointMake(78, 80));
    Stroke([can copy], HEX(0x4A0508), 1.8);
    UIBezierPath *top = RoundRect(16, 22, 62, 14, 8);
    Fill(top, HX(0xFFFFFF, .18));
    // pressed X ribs
    Stroke([UIBezierPath bezierPathWithRoundedRect:CGRectMake(24, 42, 46, 38) cornerRadius:5], HX(0x000000, .28), 1.6);
    Line(26, 44, 68, 78, HX(0x000000, .22), 1.6); Line(68, 44, 26, 78, HX(0x000000, .22), 1.6);
    // handle and spout
    UIBezierPath *handle = RoundRect(30, 8, 34, 18, 7);
    Stroke(handle, HEX(0x2A2E36), 5);
    UIBezierPath *spout = [UIBezierPath bezierPath];
    [spout moveToPoint:CGPointMake(70, 28)]; [spout addLineToPoint:CGPointMake(88, 14)]; [spout addLineToPoint:CGPointMake(92, 20)]; [spout addLineToPoint:CGPointMake(78, 36)]; [spout closePath];
    Fill(spout, HEX(0xFFD23C)); Stroke([spout copy], HEX(0x7A5A08), 1.4);
    Fill(Disc(30, 30, 3.5), HEX(0xFFD23C));
    // drop badge
    UIBezierPath *drop = [UIBezierPath bezierPath];
    [drop moveToPoint:CGPointMake(47, 48)];
    [drop addCurveToPoint:CGPointMake(58, 66) controlPoint1:CGPointMake(52, 54) controlPoint2:CGPointMake(58, 58)];
    [drop addCurveToPoint:CGPointMake(36, 66) controlPoint1:CGPointMake(58, 78) controlPoint2:CGPointMake(36, 78)];
    [drop addCurveToPoint:CGPointMake(47, 48) controlPoint1:CGPointMake(36, 58) controlPoint2:CGPointMake(42, 54)];
    Fill(drop, HEX(0xFFFFFF));
    Fill(Oval(21, 28, 7, 24), HX(0xFFFFFF, .35));
}

static void DrawHelmet(CGContextRef c) {
    Fill(Oval(14, 84, 72, 9), HX(0x000000, .22));
    UIBezierPath *shell = [UIBezierPath bezierPath];
    [shell moveToPoint:CGPointMake(12, 62)];
    [shell addCurveToPoint:CGPointMake(52, 10) controlPoint1:CGPointMake(8, 28) controlPoint2:CGPointMake(28, 10)];
    [shell addCurveToPoint:CGPointMake(90, 56) controlPoint1:CGPointMake(76, 10) controlPoint2:CGPointMake(92, 34)];
    [shell addLineToPoint:CGPointMake(90, 78)];
    [shell addCurveToPoint:CGPointMake(70, 88) controlPoint1:CGPointMake(90, 84) controlPoint2:CGPointMake(80, 88)];
    [shell addLineToPoint:CGPointMake(30, 88)];
    [shell addCurveToPoint:CGPointMake(12, 62) controlPoint1:CGPointMake(18, 86) controlPoint2:CGPointMake(10, 76)];
    [shell closePath];
    LinearFill(c, shell, @[HEX(0x5CC8FF), HEX(0x1E78E0), HEX(0x0E3C9A)], CGPointMake(30, 10), CGPointMake(70, 88));
    CGContextSaveGState(c);
    [shell addClip];
    UIBezierPath *band = [UIBezierPath bezierPath];
    [band moveToPoint:CGPointMake(30, 6)]; [band addLineToPoint:CGPointMake(48, 6)]; [band addLineToPoint:CGPointMake(70, 96)]; [band addLineToPoint:CGPointMake(52, 96)]; [band closePath];
    Fill(band, HEX(0xFFFFFF));
    UIBezierPath *band2 = [UIBezierPath bezierPath];
    [band2 moveToPoint:CGPointMake(52, 6)]; [band2 addLineToPoint:CGPointMake(58, 6)]; [band2 addLineToPoint:CGPointMake(78, 96)]; [band2 addLineToPoint:CGPointMake(72, 96)]; [band2 closePath];
    Fill(band2, HEX(0xFF3B30));
    Fill(Oval(14, 18, 24, 12), HX(0xFFFFFF, .35));
    CGContextRestoreGState(c);
    Stroke([shell copy], HEX(0x0A2468), 1.8);
    UIBezierPath *visor = [UIBezierPath bezierPath];
    [visor moveToPoint:CGPointMake(46, 48)];
    [visor addLineToPoint:CGPointMake(92, 48)];
    [visor addLineToPoint:CGPointMake(92, 70)];
    [visor addCurveToPoint:CGPointMake(70, 74) controlPoint1:CGPointMake(86, 74) controlPoint2:CGPointMake(78, 74)];
    [visor addLineToPoint:CGPointMake(52, 72)];
    [visor addCurveToPoint:CGPointMake(46, 48) controlPoint1:CGPointMake(46, 66) controlPoint2:CGPointMake(44, 56)];
    LinearFill(c, visor, @[HEX(0x2A3A52), HEX(0x070B14)], CGPointMake(46, 48), CGPointMake(92, 74));
    Stroke([visor copy], HEX(0x04060C), 1.6);
    UIBezierPath *glint = [UIBezierPath bezierPath];
    [glint moveToPoint:CGPointMake(54, 52)]; [glint addLineToPoint:CGPointMake(66, 52)]; [glint addLineToPoint:CGPointMake(58, 68)]; [glint addLineToPoint:CGPointMake(52, 68)]; [glint closePath];
    Fill(glint, HX(0xFFFFFF, .45));
    Fill(RoundRect(68, 80, 18, 5, 2), HEX(0x1A1E28));
}

static void DrawTrophy(CGContextRef c) {
    Fill(Oval(18, 88, 64, 8), HX(0x000000, .22));
    UIBezierPath *base = RoundRect(26, 78, 48, 14, 3);
    LinearFill(c, base, @[HEX(0x6A4A2A), HEX(0x2E1E10)], CGPointMake(50, 78), CGPointMake(50, 92));
    Stroke([base copy], HEX(0x140C06), 1.2);
    Fill(RoundRect(32, 82, 36, 6, 2), HEX(0xFFD23C));
    UIBezierPath *stem = [UIBezierPath bezierPath];
    [stem moveToPoint:CGPointMake(44, 56)]; [stem addLineToPoint:CGPointMake(56, 56)]; [stem addLineToPoint:CGPointMake(60, 78)]; [stem addLineToPoint:CGPointMake(40, 78)]; [stem closePath];
    LinearFill(c, stem, @[HEX(0xFFE680), HEX(0xC8921E)], CGPointMake(40, 60), CGPointMake(60, 60));
    Stroke([stem copy], HEX(0x7A5208), 1.4);
    for (int side = 0; side < 2; side++) {
        CGFloat s = side == 0 ? -1 : 1;
        UIBezierPath *handle = [UIBezierPath bezierPath];
        [handle moveToPoint:CGPointMake(50 + s * 30, 20)];
        [handle addCurveToPoint:CGPointMake(50 + s * 22, 50) controlPoint1:CGPointMake(50 + s * 52, 22) controlPoint2:CGPointMake(50 + s * 48, 48)];
        Stroke(handle, HEX(0x7A5208), 7);
        Stroke([handle copy], HEX(0xFFD23C), 4);
    }
    UIBezierPath *cup = [UIBezierPath bezierPath];
    [cup moveToPoint:CGPointMake(22, 12)];
    [cup addLineToPoint:CGPointMake(78, 12)];
    [cup addCurveToPoint:CGPointMake(50, 62) controlPoint1:CGPointMake(78, 42) controlPoint2:CGPointMake(66, 60)];
    [cup addCurveToPoint:CGPointMake(22, 12) controlPoint1:CGPointMake(34, 60) controlPoint2:CGPointMake(22, 42)];
    [cup closePath];
    LinearFill(c, cup, @[HEX(0xFFF3A8), HEX(0xFFC83A), HEX(0xB8800C)], CGPointMake(22, 12), CGPointMake(78, 60));
    Stroke([cup copy], HEX(0x7A5208), 1.8);
    Fill(Oval(26, 16, 9, 26), HX(0xFFFFFF, .5));
    UIBezierPath *rim = Oval(22, 8, 56, 10);
    LinearFill(c, rim, @[HEX(0xFFF6C4), HEX(0xE0A81C)], CGPointMake(50, 8), CGPointMake(50, 18));
    Stroke([rim copy], HEX(0x7A5208), 1.4);
    Fill(Oval(28, 10, 44, 5), HEX(0x8A5C08));
    // chequered badge
    UIBezierPath *badge = Disc(50, 36, 12);
    Checker(c, badge, CGRectMake(38, 24, 24, 24), 4, 4, 0xFFFFFF, 0x14161C);
    Stroke([Disc(50, 36, 12) copy], HEX(0x7A5208), 1.4);
}

static void DrawSpeedo(CGContextRef c) {
    Fill(Oval(14, 88, 72, 8), HX(0x000000, .22));
    UIBezierPath *bezel = Disc(50, 48, 44);
    LinearFill(c, bezel, @[HEX(0xFFFFFF), HEX(0x9AA6B4), HEX(0x4A525E)], CGPointMake(20, 10), CGPointMake(80, 86));
    Stroke([bezel copy], HEX(0x2A3038), 1.6);
    UIBezierPath *face = Disc(50, 48, 37);
    RadialFill(c, face, @[HEX(0x2A3446), HEX(0x0A0F1A)], CGPointMake(50, 40), 44);
    // red zone
    UIBezierPath *red = [UIBezierPath bezierPathWithArcCenter:CGPointMake(50, 48) radius:31 startAngle:M_PI * 0.22 endAngle:M_PI * 0.46 clockwise:NO];
    // arc runs from 0.22pi back to 0.46pi anticlockwise, i.e. the lower right sweep
    Stroke(red, HEX(0xFF3B30), 5);
    for (int k = 0; k <= 10; k++) {
        CGFloat a = M_PI * 0.75 + k * (M_PI * 1.5 / 10);
        CGFloat r1 = (k % 5 == 0) ? 25 : 28;
        Line(50 + cos(a) * r1, 48 + sin(a) * r1, 50 + cos(a) * 33, 48 + sin(a) * 33, k >= 8 ? HEX(0xFF6A5A) : HEX(0xFFFFFF), (k % 5 == 0) ? 2.2 : 1.2);
    }
    CGFloat na = M_PI * 0.75 + M_PI * 1.5 * 0.86;
    UIBezierPath *needle = [UIBezierPath bezierPath];
    [needle moveToPoint:CGPointMake(50 + cos(na + M_PI_2) * 3, 48 + sin(na + M_PI_2) * 3)];
    [needle addLineToPoint:CGPointMake(50 + cos(na) * 32, 48 + sin(na) * 32)];
    [needle addLineToPoint:CGPointMake(50 + cos(na - M_PI_2) * 3, 48 + sin(na - M_PI_2) * 3)];
    [needle closePath];
    Fill(needle, HEX(0xFF4A3C));
    Stroke([needle copy], HEX(0x7A0E0A), .8);
    Fill(Disc(50, 48, 5), HEX(0xE8ECF2));
    Stroke([Disc(50, 48, 5) copy], HEX(0x3A424C), 1);
    DrawGlyph(@"MPH", CGRectMake(32, 62, 36, 10), 7, HX(0xC8D6EA, .9));
    Fill(Oval(24, 16, 34, 14), HX(0xFFFFFF, .14));
}

static void DrawCarBody(CGContextRef c, uint32_t main, uint32_t dark) {
    // wheels back
    UIBezierPath *body = [UIBezierPath bezierPath];
    [body moveToPoint:CGPointMake(6, 62)];
    [body addCurveToPoint:CGPointMake(14, 50) controlPoint1:CGPointMake(6, 56) controlPoint2:CGPointMake(9, 52)];
    [body addLineToPoint:CGPointMake(34, 46)];
    [body addCurveToPoint:CGPointMake(44, 30) controlPoint1:CGPointMake(36, 40) controlPoint2:CGPointMake(40, 32)];
    [body addCurveToPoint:CGPointMake(64, 30) controlPoint1:CGPointMake(50, 26) controlPoint2:CGPointMake(58, 26)];
    [body addCurveToPoint:CGPointMake(72, 46) controlPoint1:CGPointMake(68, 34) controlPoint2:CGPointMake(70, 42)];
    [body addLineToPoint:CGPointMake(100, 52)];
    [body addCurveToPoint:CGPointMake(112, 60) controlPoint1:CGPointMake(108, 52) controlPoint2:CGPointMake(112, 55)];
    [body addLineToPoint:CGPointMake(112, 68)];
    [body addLineToPoint:CGPointMake(6, 68)];
    [body closePath];
    LinearFill(c, body, @[HEX(main), HEX(dark)], CGPointMake(60, 26), CGPointMake(60, 70));
    Stroke([body copy], HX(0x000000, .7), 1.6);
    // stripe
    Fill([UIBezierPath bezierPathWithRect:CGRectMake(8, 56, 102, 3.4)], HEX(0xFFFFFF));
    // cockpit glass and driver
    UIBezierPath *glass = [UIBezierPath bezierPath];
    [glass moveToPoint:CGPointMake(41, 44)];
    [glass addCurveToPoint:CGPointMake(48, 33) controlPoint1:CGPointMake(42, 38) controlPoint2:CGPointMake(44, 34)];
    [glass addLineToPoint:CGPointMake(62, 33)];
    [glass addCurveToPoint:CGPointMake(67, 44) controlPoint1:CGPointMake(65, 36) controlPoint2:CGPointMake(66, 40)];
    [glass closePath];
    LinearFill(c, glass, @[HEX(0x9AD8FF), HEX(0x1E4A7A)], CGPointMake(50, 33), CGPointMake(56, 44));
    Fill(Disc(54, 39, 4.6), HEX(0xFFC93C));
    Fill(Oval(50.5, 36, 9, 4.6), HEX(0x14213A));
    // spoiler
    UIBezierPath *post = [UIBezierPath bezierPathWithRect:CGRectMake(10, 38, 4, 14)];
    Fill(post, HEX(0x1A1E28));
    UIBezierPath *wing = RoundRect(0, 32, 26, 7, 2);
    LinearFill(c, wing, @[HEX(main), HEX(dark)], CGPointMake(0, 32), CGPointMake(0, 39));
    Stroke([wing copy], HX(0x000000, .7), 1.2);
    // front splitter
    Fill(RoundRect(98, 66, 18, 4, 2), HEX(0x1A1E28));
    // headlight
    Fill(Oval(100, 54, 10, 4), HEX(0xFFF6B8));
    // wheels
    for (int w = 0; w < 2; w++) {
        CGFloat cx = w == 0 ? 28 : 90, cy = 66;
        UIBezierPath *tire = Disc(cx, cy, 13);
        RadialFill(c, tire, @[HEX(0x4A4A52), HEX(0x0C0C10)], CGPointMake(cx - 3, cy - 3), 16);
        Stroke([Disc(cx, cy, 13) copy], HEX(0x000000), 1.4);
        UIBezierPath *rim = Disc(cx, cy, 7.4);
        RadialFill(c, rim, @[HEX(0xFFFFFF), HEX(0x8A94A2)], CGPointMake(cx - 2, cy - 2), 9);
        Stroke([Disc(cx, cy, 7.4) copy], HEX(0x3A424C), .8);
        for (int k = 0; k < 5; k++) { CGFloat a = k * (2 * M_PI / 5); Line(cx, cy, cx + cos(a) * 6.4, cy + sin(a) * 6.4, HEX(0x5A6370), 1.0); }
        Fill(Disc(cx, cy, 1.8), HEX(0x2A3038));
    }
}

static void DrawCar(CGContextRef c) {
    Fill(Oval(8, 84, 84, 9), HX(0x000000, .22));
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, 3, 6);
    CGContextScaleCTM(c, .8, .8);
    DrawCarBody(c, 0xFF3B30, 0x9A0E14);
    CGContextRestoreGState(c);
    // number roundel on the door
    Fill(Disc(60, 66, 7), HEX(0xFFFFFF));
    DrawGlyph(@"7", CGRectMake(53, 59.5, 14, 14), 11, HEX(0x14161C));
}

static void DrawFlagCell(CGContextRef c);

static void DrawNitro(CGContextRef c) {
    RadialFill(c, Disc(50, 52, 48), @[HX(0x7FE0FF, .75), HX(0x2AA8FF, .3), HX(0x2AA8FF, 0)], CGPointMake(50, 52), 48);
    UIBezierPath *tank = RoundRect(26, 20, 48, 66, 18);
    LinearFill(c, tank, @[HEX(0x7FD8FF), HEX(0x1E7AE0), HEX(0x0A3A9A)], CGPointMake(26, 40), CGPointMake(74, 70));
    Stroke([tank copy], HEX(0x062464), 2);
    CGContextSaveGState(c);
    [tank addClip];
    Fill([UIBezierPath bezierPathWithRect:CGRectMake(32, 0, 7, 100)], HX(0xFFFFFF, .35));
    Fill([UIBezierPath bezierPathWithRect:CGRectMake(0, 70, 100, 6)], HX(0xFFFFFF, .85));
    Fill([UIBezierPath bezierPathWithRect:CGRectMake(0, 28, 100, 5)], HX(0xFFFFFF, .85));
    CGContextRestoreGState(c);
    // neck + valve
    UIBezierPath *neck = RoundRect(42, 9, 16, 16, 4);
    LinearFill(c, neck, @[HEX(0xFFFFFF), HEX(0x8A94A2)], CGPointMake(42, 9), CGPointMake(58, 9));
    Stroke([neck copy], HEX(0x3A424C), 1.4);
    Fill(RoundRect(34, 6, 32, 7, 3.5), HEX(0xFF3B30));
    Stroke([RoundRect(34, 6, 32, 7, 3.5) copy], HEX(0x6A0E0A), 1);
    // lightning bolt
    UIBezierPath *bolt = [UIBezierPath bezierPath];
    [bolt moveToPoint:CGPointMake(56, 38)];
    [bolt addLineToPoint:CGPointMake(41, 58)];
    [bolt addLineToPoint:CGPointMake(50, 58)];
    [bolt addLineToPoint:CGPointMake(44, 76)];
    [bolt addLineToPoint:CGPointMake(62, 52)];
    [bolt addLineToPoint:CGPointMake(52, 52)];
    [bolt closePath];
    LinearFill(c, bolt, @[HEX(0xFFFBC0), HEX(0xFFC21E)], CGPointMake(50, 38), CGPointMake(50, 76));
    Stroke([bolt copy], HEX(0x7A4A00), 1.2);
    DrawGlyph(@"NOS", CGRectMake(30, 33, 40, 9), 6.5, HEX(0xFFFFFF));
    DrawSparkle(14, 24, 6.5, HX(0xFFFFFF, .95));
    DrawSparkle(88, 66, 5.5, HX(0xC8F0FF, .95));
}

#pragma mark - Wild flag

/// Warped point on a waving flag: u, v in 0...1 across the cloth.
static CGPoint FlagPoint(CGRect r, CGFloat u, CGFloat v, CGFloat amp, CGFloat waves, CGFloat phase) {
    CGFloat w = sin(u * waves * 2 * M_PI + phase) * amp * (0.35 + 0.65 * u);
    return CGPointMake(r.origin.x + u * r.size.width, r.origin.y + v * r.size.height + w);
}

/// Draws a waving chequered cloth into `r` and a ribbon over it.
static void DrawWavingCloth(CGContextRef c, CGRect r, int cols, int rows, CGFloat amp, CGFloat waves) {
    const int sub = 4;
    for (int y = 0; y < rows; y++) for (int x = 0; x < cols; x++) {
        UIBezierPath *cell = [UIBezierPath bezierPath];
        CGFloat u0 = (CGFloat)x / cols, u1 = (CGFloat)(x + 1) / cols, v0 = (CGFloat)y / rows, v1 = (CGFloat)(y + 1) / rows;
        [cell moveToPoint:FlagPoint(r, u0, v0, amp, waves, 0)];
        for (int s = 1; s <= sub; s++) [cell addLineToPoint:FlagPoint(r, u0 + (u1 - u0) * s / sub, v0, amp, waves, 0)];
        for (int s = 1; s <= sub; s++) [cell addLineToPoint:FlagPoint(r, u1, v0 + (v1 - v0) * s / sub, amp, waves, 0)];
        for (int s = 1; s <= sub; s++) [cell addLineToPoint:FlagPoint(r, u1 - (u1 - u0) * s / sub, v1, amp, waves, 0)];
        for (int s = 1; s < sub; s++) [cell addLineToPoint:FlagPoint(r, u0, v1 - (v1 - v0) * s / sub, amp, waves, 0)];
        [cell closePath];
        BOOL white = ((x + y) % 2) == 0;
        Fill(cell, white ? HEX(0xFFFFFF) : HEX(0x15171E));
        // fold shading: the slope of the wave darkens the cloth
        CGFloat um = (u0 + u1) * .5;
        CGFloat slope = cos(um * waves * 2 * M_PI);
        CGFloat shade = slope > 0 ? slope * .30 : -slope * .04;
        if (slope < 0) Fill([cell copy], HX(0xFFFFFF, -slope * .10));
        else Fill([cell copy], HX(0x000000, shade));
    }
    // outline
    UIBezierPath *edge = [UIBezierPath bezierPath];
    [edge moveToPoint:FlagPoint(r, 0, 0, amp, waves, 0)];
    for (int s = 1; s <= 40; s++) [edge addLineToPoint:FlagPoint(r, s / 40.0, 0, amp, waves, 0)];
    for (int s = 1; s <= 10; s++) [edge addLineToPoint:FlagPoint(r, 1, s / 10.0, amp, waves, 0)];
    for (int s = 40; s >= 0; s--) [edge addLineToPoint:FlagPoint(r, s / 40.0, 1, amp, waves, 0)];
    [edge closePath];
    Stroke(edge, HEX(0x0A0B10), 1.8);
}

static void DrawFlagBlock(CGContextRef c, int reels) {
    CGFloat W = 100.0 * reels, H = 300;
    // Pole with a gold finial at the left edge.
    UIBezierPath *pole = RoundRect(2, 6, 7, H - 8, 3.5);
    LinearFill(c, pole, @[HEX(0xFFFFFF), HEX(0x9AA6B4), HEX(0x4A525E)], CGPointMake(2, 0), CGPointMake(9, 0));
    Stroke([pole copy], HEX(0x2A3038), 1.2);
    RadialFill(c, Disc(5.5, 6, 7), @[HEX(0xFFF6C4), HEX(0xE0A81C), HEX(0x7A5208)], CGPointMake(3.5, 4), 9);
    CGRect cloth = CGRectMake(9, 22, W - 19, H - 52);
    int cols = (int)round(cloth.size.width / 24.0), rows = (int)round(cloth.size.height / 24.0);
    DrawWavingCloth(c, cloth, MAX(cols, 3), MAX(rows, 3), 9.0 + reels * 1.4, 1.2 + reels * 0.35);
    // WILD ribbon across the middle.
    CGFloat mid = H / 2;
    UIBezierPath *ribbon = RoundRect(W * .5 - MIN(W * .42, 118), mid - 17, MIN(W * .84, 236), 34, 8);
    LinearFill(c, ribbon, @[HEX(0xFF5A4A), HEX(0xD81E24), HEX(0x8E0F14)], CGPointMake(0, mid - 17), CGPointMake(0, mid + 17));
    Stroke([ribbon copy], HEX(0xFFE680), 3.2);
    DrawGlyph(@"WILD", CGRectMake(W * .5 - 110, mid - 17, 220, 34), 25, HEX(0xFFFFFF));
    DrawSparkle(W * .5 - MIN(W * .42, 118) - 4, mid - 20, 9, HX(0xFFF6C4, .95));
    DrawSparkle(W * .5 + MIN(W * .42, 118) + 4, mid + 20, 8, HX(0xFFF6C4, .95));
}

static void DrawFlagCell(CGContextRef c) {
    // single-cell wild used on the spinning strip: a pole and a small flag.
    UIBezierPath *pole = RoundRect(16, 6, 6, 88, 3);
    LinearFill(c, pole, @[HEX(0xFFFFFF), HEX(0x9AA6B4), HEX(0x4A525E)], CGPointMake(16, 0), CGPointMake(22, 0));
    Stroke([pole copy], HEX(0x2A3038), 1.2);
    RadialFill(c, Disc(19, 8, 6), @[HEX(0xFFF6C4), HEX(0xE0A81C), HEX(0x7A5208)], CGPointMake(17, 6), 8);
    DrawWavingCloth(c, CGRectMake(22, 14, 68, 50), 5, 4, 6, 1.4);
    UIBezierPath *ribbon = RoundRect(18, 70, 70, 18, 5);
    LinearFill(c, ribbon, @[HEX(0xFF5A4A), HEX(0xD81E24), HEX(0x8E0F14)], CGPointMake(0, 70), CGPointMake(0, 88));
    Stroke([ribbon copy], HEX(0xFFE680), 2.0);
    DrawGlyph(@"WILD", CGRectMake(18, 70, 70, 18), 14, HEX(0xFFFFFF));
}

#pragma mark - Meter and scenery

static void DrawTrack(CGContextRef c) {
    UIBezierPath *road = RoundRect(0, 4, 400, 32, 8);
    LinearFill(c, road, @[HEX(0x5A5F6C), HEX(0x2A2D36)], CGPointMake(0, 4), CGPointMake(0, 36));
    // kerbs
    CGContextSaveGState(c);
    [road addClip];
    for (int k = 0; k < 40; k++) {
        uint32_t col = (k % 2) ? 0xFFFFFF : 0xE8262E;
        Fill([UIBezierPath bezierPathWithRect:CGRectMake(k * 10, 4, 10, 4)], HEX(col));
        Fill([UIBezierPath bezierPathWithRect:CGRectMake(k * 10, 32, 10, 4)], HEX(col));
    }
    for (int k = 0; k < 16; k++) Fill(RoundRect(8 + k * 24, 19, 12, 2.4, 1), HX(0xFFFFFF, .65));
    CGContextRestoreGState(c);
    Stroke([road copy], HEX(0x0E1016), 1.4);
    // chequered finish strip
    UIBezierPath *finish = [UIBezierPath bezierPathWithRect:CGRectMake(378, 4, 18, 32)];
    Checker(c, finish, CGRectMake(378, 4, 18, 32), 3, 6, 0xFFFFFF, 0x14161C);
}

static void DrawBackdrop(CGContextRef c) {
    UIBezierPath *sky = [UIBezierPath bezierPathWithRect:CGRectMake(0, 0, 400, 250)];
    LinearFill(c, sky, @[HEX(0x0B1030), HEX(0x3A2A6A), HEX(0xE0603A), HEX(0xFFB347)], CGPointMake(0, 0), CGPointMake(0, 190));
    for (int k = 0; k < 30; k++) {
        CGFloat x = fmod(k * 97.0 + 23, 400), y = fmod(k * 41.0 + 9, 90);
        Fill(Disc(x, y, (k % 3) * .35 + .6), HX(0xFFFFFF, .55 + (k % 4) * .1));
    }
    RadialFill(c, Disc(300, 150, 60), @[HX(0xFFE9A0, .9), HX(0xFFB347, .35), HX(0xFFB347, 0)], CGPointMake(300, 150), 70);
    // far mountains
    UIBezierPath *m1 = [UIBezierPath bezierPath];
    [m1 moveToPoint:CGPointMake(0, 170)];
    [m1 addLineToPoint:CGPointMake(50, 120)]; [m1 addLineToPoint:CGPointMake(95, 160)]; [m1 addLineToPoint:CGPointMake(160, 104)];
    [m1 addLineToPoint:CGPointMake(230, 168)]; [m1 addLineToPoint:CGPointMake(310, 116)]; [m1 addLineToPoint:CGPointMake(400, 166)];
    [m1 addLineToPoint:CGPointMake(400, 250)]; [m1 addLineToPoint:CGPointMake(0, 250)]; [m1 closePath];
    LinearFill(c, m1, @[HEX(0x3A2A58), HEX(0x1A1330)], CGPointMake(0, 104), CGPointMake(0, 200));
    // grandstand
    UIBezierPath *stand = [UIBezierPath bezierPath];
    [stand moveToPoint:CGPointMake(20, 190)]; [stand addLineToPoint:CGPointMake(40, 150)]; [stand addLineToPoint:CGPointMake(230, 150)];
    [stand addLineToPoint:CGPointMake(250, 190)]; [stand closePath];
    LinearFill(c, stand, @[HEX(0x4A4F66), HEX(0x1E2133)], CGPointMake(0, 150), CGPointMake(0, 190));
    for (int row = 0; row < 3; row++) for (int k = 0; k < 28; k++) {
        CGFloat x = 44 + k * 6.6 + row * 3, y = 156 + row * 9;
        uint32_t cols[5] = {0xFF3B30, 0xFFD23C, 0x5CC8FF, 0xFFFFFF, 0x7BD36B};
        Fill(Disc(x, y, 1.9), HX(cols[(k * 3 + row * 2) % 5], .85));
    }
    Fill([UIBezierPath bezierPathWithRect:CGRectMake(40, 146, 190, 4)], HEX(0xE8262E));
    // light gantry
    Fill([UIBezierPath bezierPathWithRect:CGRectMake(266, 96, 5, 110)], HEX(0x1A1E2E));
    Fill([UIBezierPath bezierPathWithRect:CGRectMake(340, 96, 5, 110)], HEX(0x1A1E2E));
    UIBezierPath *beam = RoundRect(258, 84, 96, 14, 3);
    Fill(beam, HEX(0x242840));
    Stroke([beam copy], HEX(0x0E1020), 1);
    uint32_t lamp[5] = {0xFF3B30, 0xFF3B30, 0xFFD23C, 0x7BD36B, 0x7BD36B};
    for (int k = 0; k < 5; k++) {
        RadialFill(c, Disc(272 + k * 19, 91, 9), @[HX(lamp[k], .6), HX(lamp[k], 0)], CGPointMake(272 + k * 19, 91), 9);
        Fill(Disc(272 + k * 19, 91, 4), HEX(lamp[k]));
    }
    // track surface and horizon
    UIBezierPath *ground = [UIBezierPath bezierPathWithRect:CGRectMake(0, 188, 400, 62)];
    LinearFill(c, ground, @[HEX(0x2A2D3A), HEX(0x0E1018)], CGPointMake(0, 188), CGPointMake(0, 250));
    for (int k = 0; k < 20; k++) Fill(RoundRect(k * 22 + 4, 206, 14, 2.6, 1), HX(0xFFFFFF, .35));
    for (int k = 0; k < 40; k++) {
        Fill([UIBezierPath bezierPathWithRect:CGRectMake(k * 10, 188, 10, 3)], (k % 2) ? HEX(0xFFFFFF) : HEX(0xE8262E));
    }
}

#pragma mark - Public API

static NSCache<NSString *, UIImage *> *ArtCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 60; });
    return cache;
}

/// Renders `draw` on a (gw x gh) design grid scaled to `size`, cached under `key`.
static UIImage *Rendered(NSString *key, CGSize size, CGFloat gw, CGFloat gh, void (^draw)(CGContextRef)) {
    if (size.width < 1 || size.height < 1) return nil;
    NSString *full = [NSString stringWithFormat:@"%@-%.0fx%.0f", key, size.width, size.height];
    UIImage *cached = [ArtCache() objectForKey:full];
    if (cached) return cached;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGContextScaleCTM(c, size.width / gw, size.height / gh);
        draw(c);
    }];
    [ArtCache() setObject:image forKey:full];
    return image;
}

@implementation BRNitroRallyArt

+ (NSString *)nameForSymbol:(NRSymbol)symbol {
    switch (symbol) {
        case NRSymbolCone: return @"Traffic Cone";
        case NRSymbolTire: return @"Tyre";
        case NRSymbolWrench: return @"Wrench";
        case NRSymbolFuel: return @"Fuel Can";
        case NRSymbolHelmet: return @"Helmet";
        case NRSymbolTrophy: return @"Trophy";
        case NRSymbolSpeedo: return @"Speedometer";
        case NRSymbolCar: return @"Race Car";
        case NRSymbolFlag: return @"Wild Flag";
        case NRSymbolNitro: return @"Nitro";
        default: return @"";
    }
}

+ (NSInteger)symbolForServerName:(NSString *)name {
    static NSArray<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ names = @[@"cone", @"tire", @"wrench", @"fuel", @"helmet", @"trophy", @"speedo", @"car", @"flag", @"nitro"]; });
    NSUInteger i = [name isKindOfClass:[NSString class]] ? [names indexOfObject:name] : NSNotFound;
    return i == NSNotFound ? -1 : (NSInteger)i;
}

/// Bundled symbol art (Resources/PickerArt/nitro-<name>.jpg.b64), decoded once.
static UIImage *BundledSymbolImage(NRSymbol symbol) {
    static NSMutableDictionary<NSNumber *, id> *images;
    static NSArray<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        images = [NSMutableDictionary dictionary];
        names = @[@"cone", @"tire", @"wrench", @"fuel", @"helmet", @"trophy", @"speedo", @"car", @"flag", @"nitro"];
    });
    if (symbol < 0 || symbol >= (NRSymbol)names.count) return nil;
    NSNumber *key = @(symbol);
    @synchronized (images) {
        id cached = images[key];
        if (cached) return cached == [NSNull null] ? nil : cached;
        NSString *resource = [NSString stringWithFormat:@"nitro-%@.jpg", names[symbol]];
        NSString *path = [NSBundle.mainBundle pathForResource:resource ofType:@"b64" inDirectory:@"PickerArt"];
        NSString *encoded = path ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] : nil;
        NSData *data = encoded.length ? [[NSData alloc] initWithBase64EncodedString:encoded options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
        UIImage *image = data.length ? [UIImage imageWithData:data] : nil;
        // Cache the miss too: a missing/corrupt asset falls back to the
        // drawn symbol once, not with a disk read + decode per reel cell.
        images[key] = image ?: [NSNull null];
        return image;
    }
}

+ (UIImage *)imageForSymbol:(NRSymbol)symbol size:(CGSize)size {
    if (symbol < 0 || symbol >= NRSymbolCount) return nil;
    UIImage *bundled = BundledSymbolImage(symbol);
    if (bundled) {
        return Rendered([NSString stringWithFormat:@"art%d", (int)symbol], size, 100, 100, ^(CGContextRef c) {
            UIBezierPath *clip = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(1, 1, 98, 98) cornerRadius:12];
            [clip addClip];
            [bundled drawInRect:CGRectMake(0, 0, 100, 100)];
        });
    }
    return Rendered([NSString stringWithFormat:@"s%d", (int)symbol], size, 100, 100, ^(CGContextRef c) {
        switch (symbol) {
            case NRSymbolCone: DrawCone(c); break;
            case NRSymbolTire: DrawTire(c); break;
            case NRSymbolWrench: DrawWrench(c); break;
            case NRSymbolFuel: DrawFuel(c); break;
            case NRSymbolHelmet: DrawHelmet(c); break;
            case NRSymbolTrophy: DrawTrophy(c); break;
            case NRSymbolSpeedo: DrawSpeedo(c); break;
            case NRSymbolCar: DrawCar(c); break;
            case NRSymbolFlag: DrawFlagCell(c); break;
            case NRSymbolNitro: DrawNitro(c); break;
            default: break;
        }
    });
}

+ (UIImage *)flagBlockWithReels:(NSInteger)reels size:(CGSize)size {
    int n = (int)MAX(1, MIN(5, reels));
    return Rendered([NSString stringWithFormat:@"flag%d", n], size, 100.0 * n, 300, ^(CGContextRef c) { DrawFlagBlock(c, n); });
}

+ (UIImage *)meterCarWithSize:(CGSize)size {
    return Rendered(@"meterCar", size, 120, 60, ^(CGContextRef c) { DrawCarBody(c, 0xFF3B30, 0x9A0E14); });
}

+ (UIImage *)trackWithSize:(CGSize)size {
    return Rendered(@"track", size, 400, 40, ^(CGContextRef c) { DrawTrack(c); });
}

+ (UIImage *)circuitBackdropWithSize:(CGSize)size {
    return Rendered(@"backdrop", size, 400, 250, ^(CGContextRef c) { DrawBackdrop(c); });
}

+ (void)purgeCache { [ArtCache() removeAllObjects]; }

@end
