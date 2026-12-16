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
    if (symbol < 0 || symbol >= LGSymbolCount || size.width < 1 || size.height < 1) return nil;
    NSString *key = [NSString stringWithFormat:@"s%d-%.0fx%.0f", (int)symbol, size.width, size.height];
    UIImage *cached = [LGArtCache() objectForKey:key];
    if (cached) return cached;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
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
