// BRLuckyGatArt.m
// EZCompleteUI — Lucky Gat (행운의 갓) slot
//
// The pictures themselves live in BRLuckyGatDraw.h as plain-C CoreGraphics on a
// 100 x 100 design grid. This file caches them as images and adds the one thing
// plain C cannot do: the Hangul 복 ("bok", good fortune) on the pouch and on the
// card back.

#import "BRLuckyGatArt.h"
#import "BRLuckyGatDraw.h"

static void LGDrawGlyph(NSString *text, CGRect rect, CGFloat size, UIColor *color) {
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.alignment = NSTextAlignmentCenter;
    NSDictionary *attrs = @{ NSFontAttributeName: [UIFont systemFontOfSize:size weight:UIFontWeightHeavy],
                             NSForegroundColorAttributeName: color,
                             NSParagraphStyleAttributeName: style };
    CGSize textSize = [text sizeWithAttributes:attrs];
    CGRect box = CGRectMake(rect.origin.x, rect.origin.y + (rect.size.height - textSize.height) / 2.0, rect.size.width, textSize.height);
    [text drawInRect:box withAttributes:attrs];
}

static NSCache<NSString *, UIImage *> *LGArtCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 40; });
    return cache;
}


// Premium symbol tiles (generated 4-per-sheet, split; Gat scatter full-size)
// ship as packaged .b64 JPEGs in Resources, decoded once and cached —
// binaries cannot ride the repo's text push. Drawn art remains the fallback.
static NSString *LGTileNameForSymbol(LGSymbol symbol) {
    switch (symbol) {
        case LGSymbolLantern: return @"lg_lantern";
        case LGSymbolFan: return @"lg_fan";
        case LGSymbolDrum: return @"lg_drum";
        case LGSymbolPouch: return @"lg_pouch";
        case LGSymbolBlossom: return @"lg_plum";
        case LGSymbolCeladon: return @"lg_celadon";
        case LGSymbolCrane: return @"lg_crane";
        case LGSymbolTiger: return @"lg_tiger";
        case LGSymbolGat: return @"lg_gat";
        default: return nil;
    }
}
static UIImage *LGTileImage(LGSymbol symbol) {
    NSString *name = LGTileNameForSymbol(symbol);
    if (!name) return nil;
    NSString *key = [@"tile-" stringByAppendingString:name];
    UIImage *cached = [LGArtCache() objectForKey:key];
    if (cached) return cached;
    NSString *path = [[NSBundle mainBundle] pathForResource:name ofType:@"b64"];
    NSData *encoded = path ? [NSData dataWithContentsOfFile:path] : nil;
    NSData *jpg = encoded ? [[NSData alloc] initWithBase64EncodedData:encoded options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
    UIImage *image = jpg ? [UIImage imageWithData:jpg] : nil;
    if (image) [LGArtCache() setObject:image forKey:key];
    return image;
}

@implementation BRLuckyGatArt

+ (NSString *)nameForSymbol:(LGSymbol)symbol {
    switch (symbol) {
        case LGSymbolLantern: return @"Silk Lantern";
        case LGSymbolFan: return @"Folding Fan";
        case LGSymbolDrum: return @"Janggu Drum";
        case LGSymbolPouch: return @"Lucky Pouch";
        case LGSymbolBlossom: return @"Plum Blossom";
        case LGSymbolCeladon: return @"Celadon Vase";
        case LGSymbolCrane: return @"Crane";
        case LGSymbolTiger: return @"Tiger";
        case LGSymbolGat: return @"Gat Hat";
        default: return @"";
    }
}

+ (UIImage *)imageForSymbol:(LGSymbol)symbol size:(CGSize)size {
    return [self imageForSymbol:symbol size:size premium:NO];
}
+ (UIImage *)imageForSymbol:(LGSymbol)symbol size:(CGSize)size premium:(BOOL)premium {
    if (symbol < 0 || symbol >= LGSymbolCount || size.width < 1 || size.height < 1) return nil;
    NSString *key = [NSString stringWithFormat:@"s%d-%.0fx%.0f%@", (int)symbol, size.width, size.height, premium ? @"-vip" : @""];
    UIImage *cached = [LGArtCache() objectForKey:key];
    if (cached) return cached;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *tileArt = premium ? LGTileImage(symbol) : nil;
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        if (tileArt) {
            CGFloat scale = MIN(size.width / tileArt.size.width, size.height / tileArt.size.height);
            CGSize fit = CGSizeMake(tileArt.size.width * scale, tileArt.size.height * scale);
            [tileArt drawInRect:CGRectMake((size.width - fit.width) / 2, (size.height - fit.height) / 2, fit.width, fit.height)];
            return;
        }
        CGContextRef c = ctx.CGContext;
        CGContextScaleCTM(c, size.width / 100.0, size.height / 100.0);
        switch (symbol) {
            case LGSymbolLantern: lg_sym_lantern(c); break;
            case LGSymbolFan: lg_sym_fan(c); break;
            case LGSymbolDrum: lg_sym_drum(c); break;
            case LGSymbolPouch:
                lg_sym_pouch(c);
                LGDrawGlyph(@"복", CGRectMake(40, 55, 20, 20), 12, [UIColor colorWithRed:1.0 green:0.89 blue:0.55 alpha:1]);
                break;
            case LGSymbolBlossom: lg_sym_blossom(c); break;
            case LGSymbolCeladon: lg_sym_celadon(c); break;
            case LGSymbolCrane: lg_sym_crane(c); break;
            case LGSymbolTiger: lg_sym_tiger(c); break;
            case LGSymbolGat: lg_sym_gat(c); break;
            default: break;
        }
    }];
    [LGArtCache() setObject:image forKey:key];
    return image;
}

+ (UIImage *)cardBackWithSize:(CGSize)size {
    NSString *key = [NSString stringWithFormat:@"card-%.0fx%.0f", size.width, size.height];
    UIImage *cached = [LGArtCache() objectForKey:key];
    if (cached) return cached;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGContextScaleCTM(c, size.width / 100.0, size.height / 140.0);
        lg_card_back(c);
        LGDrawGlyph(@"복", CGRectMake(37, 57, 26, 26), 19, [UIColor colorWithRed:1.0 green:0.85 blue:0.42 alpha:1]);
    }];
    [LGArtCache() setObject:image forKey:key];
    return image;
}

+ (void)purgeCache { [LGArtCache() removeAllObjects]; }

@end
