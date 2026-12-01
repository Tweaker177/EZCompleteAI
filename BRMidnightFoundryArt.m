#import "BRMidnightFoundryArt.h"

static UIColor *MFColor(uint32_t rgb) {
    return [UIColor colorWithRed:((rgb >> 16) & 255) / 255.0 green:((rgb >> 8) & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:1];
}

static NSCache<NSString *, UIImage *> *MFCache(void) {
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.totalCostLimit = 12 * 1024 * 1024; });
    return cache;
}

static UIImage *MFDraw(NSString *name, CGSize size, CGSize grid, void (^draw)(CGContextRef)) {
    if (size.width <= 0 || size.height <= 0) return [UIImage new];
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    NSString *key = [NSString stringWithFormat:@"%@-%@-%g", name, NSStringFromCGSize(size), format.scale];
    UIImage *image = [MFCache() objectForKey:key];
    if (image) return image;
    image = [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format] imageWithActions:^(UIGraphicsImageRendererContext *r) {
        CGContextScaleCTM(r.CGContext, size.width / grid.width, size.height / grid.height);
        draw(r.CGContext);
    }];
    [MFCache() setObject:image forKey:key cost:CGImageGetBytesPerRow(image.CGImage) * CGImageGetHeight(image.CGImage)];
    return image;
}

static void MFPanel(CGRect r, CGFloat radius, UIColor *fill, UIColor *rim, CGFloat line) {
    UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:radius];
    [fill setFill]; [p fill];
    if (line > 0) { [rim setStroke]; p.lineWidth = line; [p stroke]; }
}

static void MFTrace(CGPoint a, CGPoint b, UIColor *color, CGFloat width) {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:a]; [p addLineToPoint:b];
    [color setStroke]; p.lineWidth = width; p.lineCapStyle = kCGLineCapRound; [p stroke];
}

static void MFCore(CGContextRef ctx, NSInteger stage) {
    UIColor *glow = MFColor(stage == 2 ? 0xF9A3FF : stage == 1 ? 0x86FFEF : 0xFFBD57);
    const CGPoint points[] = {{50,10},{81,28},{81,72},{50,90},{19,72},{19,28}};
    UIBezierPath *hex = [UIBezierPath bezierPath];
    [hex moveToPoint:points[0]];
    for (int i = 1; i < 6; i++) [hex addLineToPoint:points[i]];
    [hex closePath];
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeZero, 9, glow.CGColor);
    [MFColor(0x14112D) setFill]; [hex fill]; [glow setStroke]; hex.lineWidth = 4; [hex stroke];
    CGContextRestoreGState(ctx);
    MFPanel(CGRectMake(34,31,32,38), 9, [glow colorWithAlphaComponent:.25], glow, 2);
    UIBezierPath *bolt = [UIBezierPath bezierPath];
    [bolt moveToPoint:CGPointMake(54,34)]; [bolt addLineToPoint:CGPointMake(40,53)];
    [bolt addLineToPoint:CGPointMake(49,53)]; [bolt addLineToPoint:CGPointMake(46,66)];
    [bolt addLineToPoint:CGPointMake(60,46)]; [bolt addLineToPoint:CGPointMake(52,46)]; [bolt closePath];
    [glow setFill]; [bolt fill];
    if (stage > 0) {
        MFTrace(CGPointMake(19,42), CGPointMake(29,49), glow, 2);
        MFTrace(CGPointMake(71,51), CGPointMake(81,58), glow, 2);
    }
}

static void MFBot(NSInteger variant) {
    UIColor *accent = @[MFColor(0x74FCE0), MFColor(0xFA8ADD), MFColor(0xFFC568)][MAX(0, MIN(2, variant))];
    UIColor *steel = MFColor(0x333C60), *rim = MFColor(0x8195BB), *dark = MFColor(0x10162B);
    MFTrace(CGPointMake(50,29), CGPointMake(50,15), rim, 4);
    MFPanel(CGRectMake(45,9,10,10), 5, accent, accent, 0);
    MFPanel(CGRectMake(9,40,14,18), 4, steel, rim, 2);
    MFPanel(CGRectMake(77,40,14,18), 4, steel, rim, 2);
    MFPanel(CGRectMake(27,63,46,22), 7, steel, rim, 2);
    MFPanel(CGRectMake(19,27,62,41), 10, steel, rim, 2.5);
    MFPanel(CGRectMake(25,35,50,23), 7, dark, accent, 1.5);
    MFPanel(CGRectMake(33,41,8,10), 3, accent, accent, 0);
    MFPanel(CGRectMake(59,41,8,10), 3, accent, accent, 0);
    MFPanel(CGRectMake(39,72,22,5), 2, accent, accent, 0);
    MFPanel(CGRectMake(23,81,22,9), 3, steel, rim, 2);
    MFPanel(CGRectMake(55,81,22,9), 3, steel, rim, 2);
}

@implementation BRMidnightFoundryArt

+ (NSString *)nameForSymbol:(PGSymbol)symbol {
    NSArray *names = @[
        NSLocalizedStringWithDefaultValue(@"BRSlot.MF.Symbol.Coolant", nil, NSBundle.mainBundle, @"Coolant", nil),
        NSLocalizedStringWithDefaultValue(@"BRSlot.MF.Symbol.Circuit", nil, NSBundle.mainBundle, @"Circuit", nil),
        NSLocalizedStringWithDefaultValue(@"BRSlot.MF.Symbol.Servo", nil, NSBundle.mainBundle, @"Servo", nil),
        NSLocalizedStringWithDefaultValue(@"BRSlot.MF.Symbol.Battery", nil, NSBundle.mainBundle, @"Battery", nil),
        NSLocalizedStringWithDefaultValue(@"BRSlot.MF.Symbol.Gear", nil, NSBundle.mainBundle, @"Gear", nil),
        NSLocalizedStringWithDefaultValue(@"BRSlot.MF.Symbol.Wrench", nil, NSBundle.mainBundle, @"Wrench", nil),
        NSLocalizedStringWithDefaultValue(@"BRSlot.MF.Symbol.PocketBot", nil, NSBundle.mainBundle, @"Pocket Bot", nil),
        NSLocalizedStringWithDefaultValue(@"BRSlot.MF.Symbol.Foreman", nil, NSBundle.mainBundle, @"Foreman Bot", nil),
        NSLocalizedStringWithDefaultValue(@"BRSlot.MF.Symbol.Core", nil, NSBundle.mainBundle, @"Power Core", nil)];
    return (NSUInteger)symbol < names.count ? names[symbol] : @"";
}

+ (UIImage *)imageForSymbol:(PGSymbol)symbol size:(CGSize)size {
    if (symbol == PGSymbolEgg) return [self eggWithStage:0 size:size];
    if (symbol == PGSymbolChick || symbol == PGSymbolEmperor) return [self bonusPenguinWithVariant:symbol == PGSymbolChick ? 0 : 1 size:size];
    if ((NSUInteger)symbol > PGSymbolWhale) return [UIImage new];
    return MFDraw([NSString stringWithFormat:@"s%d", (int)symbol], size, CGSizeMake(100,100), ^(CGContextRef ctx) {
        NSArray *icons = @[@"drop.fill", @"cpu", @"fanblades.fill", @"battery.100", @"gearshape.fill", @"wrench.fill"];
        NSArray *colors = @[MFColor(0x7DE7FF), MFColor(0x75FFB9), MFColor(0xC9A1FF), MFColor(0xF7EE87), MFColor(0xFFAC79), MFColor(0xF592CB)];
        UIColor *neon = colors[symbol];
        MFPanel(CGRectMake(11,13,78,74), 15, MFColor(0x171C38), neon, 2);
        for (int j = 0; j < 4; j++) MFPanel(CGRectMake(j & 1 ? 77 : 19, j & 2 ? 76 : 20, 4, 4), 2, neon, neon, 0);
        UIImage *glyph = [UIImage systemImageNamed:icons[symbol] withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:48 weight:UIImageSymbolWeightSemibold]];
        if (!glyph) glyph = [UIImage systemImageNamed:@"bolt.fill"];
        glyph = [glyph imageWithTintColor:neon renderingMode:UIImageRenderingModeAlwaysOriginal];
        CGFloat scale = 54 / MAX(1, MAX(glyph.size.width, glyph.size.height));
        CGSize s = CGSizeMake(glyph.size.width * scale, glyph.size.height * scale);
        [glyph drawInRect:CGRectMake(50 - s.width/2, 50 - s.height/2, s.width, s.height)];
    });
}

+ (UIImage *)bonusPenguinWithVariant:(NSInteger)variant size:(CGSize)size {
    return MFDraw([NSString stringWithFormat:@"bot%ld", (long)variant], size, CGSizeMake(100,100), ^(CGContextRef ctx) { MFBot(variant); });
}

+ (UIImage *)hatchlingWithSize:(CGSize)size { return [self bonusPenguinWithVariant:2 size:size]; }

+ (UIImage *)eggWithStage:(NSInteger)stage size:(CGSize)size {
    return MFDraw([NSString stringWithFormat:@"core%ld", (long)stage], size, CGSizeMake(100,100), ^(CGContextRef ctx) { MFCore(ctx, stage); });
}

+ (UIImage *)shellHalfTop:(BOOL)top size:(CGSize)size {
    return MFDraw(top ? @"top" : @"base", size, CGSizeMake(100,60), ^(CGContextRef ctx) {
        UIColor *accent = MFColor(top ? 0x76FFEA : 0xEA89FF);
        MFPanel(CGRectMake(8,top ? 7 : 28,84,24), 7, MFColor(0x29213D), accent, 3);
        for (int i = 0; i < 5; i++) MFTrace(CGPointMake(23 + 12*i, top ? 17 : 38), CGPointMake(27 + 12*i, top ? 22 : 43), accent, 2);
    });
}

+ (UIImage *)floeWithSize:(CGSize)size {
    return MFDraw(@"dock", size, CGSizeMake(100,30), ^(CGContextRef ctx) {
        MFPanel(CGRectMake(3,7,94,18), 6, MFColor(0x222740), MFColor(0x956BDA), 2);
        for (int x = 13; x < 90; x += 12) MFTrace(CGPointMake(x,19), CGPointMake(x + 4,13), MFColor(0xFFC568), 3);
    });
}

+ (UIImage *)arcticBackdropWithSize:(CGSize)size {
    return MFDraw(@"workshop", size, CGSizeMake(400,250), ^(CGContextRef ctx) {
        NSArray *colors = @[(id)MFColor(0x29234C).CGColor, (id)MFColor(0x0A0A18).CGColor];
        CGGradientRef gradient = CGGradientCreateWithColors(NULL, (__bridge CFArrayRef)colors, NULL);
        CGContextDrawLinearGradient(ctx, gradient, CGPointZero, CGPointMake(0,250), 0);
        CGGradientRelease(gradient);
        for (int x = -4; x < 400; x += 40) {
            MFPanel(CGRectMake(x+4,16,32,185), 5, MFColor(0x17162A), MFColor(0x483563), 1);
            MFTrace(CGPointMake(x+11,33), CGPointMake(x+11,162), MFColor(0x25444E), 2);
            MFPanel(CGRectMake(x+18,30 + x%13,12,4), 2, MFColor(x%3 ? 0x47BBAE : 0xD863CB), UIColor.clearColor, 0);
        }
        MFTrace(CGPointMake(0,110), CGPointMake(400,110), MFColor(0x714C98), 3);
        for (int x = 20; x < 400; x += 72) MFTrace(CGPointMake(x,211), CGPointMake(x + 18,226), MFColor(0x254A58), 2);
    });
}

+ (UIImage *)snowCapWithSize:(CGSize)size {
    return MFDraw(@"rail", size, CGSizeMake(400,36), ^(CGContextRef ctx) {
        MFPanel(CGRectMake(4,8,392,20), 8, MFColor(0x242137), MFColor(0x8B75CF), 2);
        for (int x = 20; x < 390; x += 18) MFPanel(CGRectMake(x,15,7,5), 2, MFColor(x%4 ? 0x62D7C8 : 0xE88BDB), UIColor.clearColor, 0);
    });
}

+ (void)purgeCache { [MFCache() removeAllObjects]; }

@end
