#import "BRMidnightFoundryArt.h"
#import "BRMidnightFoundryDraw.h"

// Cached UIImage from one of the plain-C drawing routines in
// BRMidnightFoundryDraw.h. `grid` is the design grid the routine draws on.
static NSCache<NSString *, UIImage *> *MFCache(void) {
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.totalCostLimit = 24 * 1024 * 1024; });
    return cache;
}

static UIImage *MFImage(NSString *name, CGSize size, CGSize grid, void (^draw)(CGContextRef)) {
    if (size.width <= 0 || size.height <= 0) return [UIImage new];
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    NSString *key = [NSString stringWithFormat:@"%@-%@-%g", name, NSStringFromCGSize(size), format.scale];
    UIImage *image = [MFCache() objectForKey:key];
    if (image) return image;
    image = [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format] imageWithActions:^(UIGraphicsImageRendererContext *r) {
        CGContextScaleCTM(r.CGContext, size.width / grid.width, size.height / grid.height);
        draw(r.CGContext);
    }];
    NSUInteger cost = (NSUInteger)(CGImageGetBytesPerRow(image.CGImage) * CGImageGetHeight(image.CGImage));
    [MFCache() setObject:image forKey:key cost:cost];
    return image;
}

@implementation BRMidnightFoundryArt

+ (NSString *)nameForSymbol:(PGSymbol)symbol {
    static NSArray<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ names = @[@"Rivet", @"Copper Coil", @"Gear", @"Crucible", @"Pressure Gauge", @"Power Cell", @"Forge Bot", @"Master Anvil", @"Molten Core"]; });
    return symbol >= 0 && symbol < (int)names.count ? names[symbol] : @"";
}

// Symbol ids are the shared engine's: 0-5 low/mid pays, 6-7 premiums, 8 the scatter.
+ (UIImage *)imageForSymbol:(PGSymbol)symbol size:(CGSize)size {
    static void (*const draws[9])(CGContextRef) = {
        mf_sym_rivet, mf_sym_coil, mf_sym_gear, mf_sym_crucible, mf_sym_gauge,
        mf_sym_cell, mf_sym_bot, mf_sym_anvil, mf_sym_core };
    NSInteger i = MAX(0, MIN(8, (NSInteger)symbol));
    return MFImage([NSString stringWithFormat:@"sym%ld", (long)i], size, CGSizeMake(100, 100), ^(CGContextRef ctx) { draws[i](ctx); });
}

+ (UIImage *)bonusPenguinWithVariant:(NSInteger)variant size:(CGSize)size {
    NSInteger v = MAX(0, MIN(2, variant));
    return MFImage([NSString stringWithFormat:@"bot%ld", (long)v], size, CGSizeMake(100, 140), ^(CGContextRef ctx) { mf_bot_body(ctx, (int)v); });
}

+ (UIImage *)eggWithStage:(NSInteger)stage size:(CGSize)size {
    NSInteger s = MAX(0, MIN(2, stage));
    return MFImage([NSString stringWithFormat:@"core%ld", (long)s], size, CGSizeMake(100, 100), ^(CGContextRef ctx) { mf_bonus_core(ctx, (int)s); });
}

+ (UIImage *)shellHalfTop:(BOOL)top size:(CGSize)size {
    return MFImage(top ? @"shellTop" : @"shellBottom", size, CGSizeMake(100, 60), ^(CGContextRef ctx) { mf_shell(ctx, top ? 1 : 0); });
}

+ (UIImage *)hatchlingWithSize:(CGSize)size {
    return MFImage(@"flash", size, CGSizeMake(100, 100), ^(CGContextRef ctx) { mf_flash(ctx); });
}

+ (UIImage *)floeWithSize:(CGSize)size {
    return MFImage(@"platform", size, CGSizeMake(100, 30), ^(CGContextRef ctx) { mf_platform(ctx); });
}

+ (UIImage *)arcticBackdropWithSize:(CGSize)size {
    return MFImage(@"hall", size, CGSizeMake(400, 250), ^(CGContextRef ctx) { mf_backdrop(ctx); });
}

+ (UIImage *)snowCapWithSize:(CGSize)size {
    return MFImage(@"rail", size, CGSizeMake(400, 36), ^(CGContextRef ctx) { mf_rail(ctx); });
}

+ (void)purgeCache { [MFCache() removeAllObjects]; [super purgeCache]; }

@end
