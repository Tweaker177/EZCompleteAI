// BRSafariArt.m
// EZCompleteUI — Safari slot

#import "BRSafariArt.h"
#import "BRSafariDraw.h"

static NSCache<NSString *, UIImage *> *ArtCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 80; });
    return cache;
}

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

static void DrawGlyph(NSString *text, CGRect rect, CGFloat size, UIColor *color) {
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.alignment = NSTextAlignmentCenter;
    NSDictionary *attrs = @{ NSFontAttributeName: [UIFont systemFontOfSize:size weight:UIFontWeightHeavy],
                             NSForegroundColorAttributeName: color,
                             NSParagraphStyleAttributeName: style };
    CGSize ts = [text sizeWithAttributes:attrs];
    [text drawInRect:CGRectMake(rect.origin.x, rect.origin.y + (rect.size.height - ts.height) / 2.0, rect.size.width, ts.height) withAttributes:attrs];
}

/// Ribbon with "WILD" across the middle of a cell/block.
static void DrawWildRibbon(CGContextRef c, CGFloat cx, CGFloat cy, CGFloat w, CGFloat h, CGFloat fontSize) {
    sf_rr_lin(c, cx - w / 2, cy - h / 2, w, h, h * 0.24, 0x2E7A3A, 0x0F3A1C, 0xFFE680, h * 0.1);
    CGContextSaveGState(c);
    sf_rr(c, cx - w / 2, cy - h / 2, w, h, h * 0.24); CGContextClip(c);
    sf_fill(c, 0xFFFFFF, 0.18); CGContextFillRect(c, CGRectMake(cx - w / 2, cy - h / 2, w, h * 0.42));
    CGContextRestoreGState(c);
    DrawGlyph(@"WILD", CGRectMake(cx - w / 2, cy - h / 2, w, h), fontSize, [UIColor whiteColor]);
}

@implementation BRSafariArt

+ (NSString *)nameForSymbol:(SFSymbol)symbol {
    switch (symbol) {
        case SFSymbolZebra: return @"Zebra";
        case SFSymbolBinoculars: return @"Binoculars";
        case SFSymbolBoar: return @"Wild Boar";
        case SFSymbolMonkey: return @"Monkey";
        case SFSymbolHat: return @"Safari Hat";
        case SFSymbolGiraffe: return @"Giraffe";
        case SFSymbolElephant: return @"Elephant";
        case SFSymbolLeopard: return @"Leopard";
        case SFSymbolSun: return @"Wild Sun";
        case SFSymbolCamera: return @"Camera";
        default: return @"";
    }
}

+ (NSInteger)symbolForServerName:(NSString *)name {
    static NSArray<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ names = @[@"tree", @"binoculars", @"boar", @"monkey", @"hat", @"giraffe", @"elephant", @"leopard", @"sun", @"camera"]; });
    if ([name isEqualToString:@"zebra"]) return SFSymbolZebra;   // the server still calls this slot "tree"
    NSUInteger i = [name isKindOfClass:[NSString class]] ? [names indexOfObject:name] : NSNotFound;
    return i == NSNotFound ? -1 : (NSInteger)i;
}

+ (BOOL)isAnimal:(SFSymbol)s {
    return s == SFSymbolZebra || s == SFSymbolBoar || s == SFSymbolMonkey || s == SFSymbolGiraffe || s == SFSymbolElephant || s == SFSymbolLeopard;
}

+ (UIImage *)imageForSymbol:(SFSymbol)symbol size:(CGSize)size {
    if (symbol < 0 || symbol >= SFSymbolCount) return nil;
    return Rendered([NSString stringWithFormat:@"s%d", (int)symbol], size, 100, 100, ^(CGContextRef c) {
        switch (symbol) {
            case SFSymbolZebra: sf_sym_zebra(c); break;
            case SFSymbolBinoculars: sf_sym_binoculars(c); break;
            case SFSymbolBoar: sf_sym_boar(c); break;
            case SFSymbolMonkey: sf_sym_monkey(c); break;
            case SFSymbolHat: sf_sym_hat(c); break;
            case SFSymbolGiraffe: sf_sym_giraffe(c); break;
            case SFSymbolElephant: sf_sym_elephant(c); break;
            case SFSymbolLeopard: sf_sym_leopard(c); break;
            case SFSymbolSun: sf_sym_sun(c); DrawWildRibbon(c, 50, 80, 66, 17, 12); break;
            case SFSymbolCamera: sf_sym_camera(c); break;
            default: break;
        }
    });
}

+ (UIImage *)sunBlockWithReels:(NSInteger)reels size:(CGSize)size {
    int n = (int)MAX(1, MIN(5, reels));
    return Rendered([NSString stringWithFormat:@"sun%d", n], size, 100.0 * n, 300, ^(CGContextRef c) {
        sf_sun_block(c, n);
        DrawWildRibbon(c, 50.0 * n, 150, MIN(100.0 * n * 0.84, 236), 34, 25);
    });
}

+ (UIImage *)meterCameraWithSize:(CGSize)size {
    return Rendered(@"meterCam", size, 100, 100, ^(CGContextRef c) { sf_meter_camera(c); });
}
+ (UIImage *)filmTrackWithSize:(CGSize)size {
    return Rendered(@"film", size, 400, 40, ^(CGContextRef c) { sf_film_track(c); });
}
+ (UIImage *)backdropWithSize:(CGSize)size {
    return Rendered(@"backdrop", size, 400, 250, ^(CGContextRef c) { sf_backdrop(c); });
}
+ (void)purgeCache { [ArtCache() removeAllObjects]; }

@end
