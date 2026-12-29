// BRGameArtStore.m
// EZCompleteUI
//
// See BRGameArtStore.h. Downloads come from the public
// shared-game-assets storage bucket, the same place the recorded
// Penguin/Foundry theme songs stream from.

#import "BRGameArtStore.h"

NSNotificationName const BRGameArtStoreDidDownloadNotification = @"BRGameArtStoreDidDownload";

static NSString * const BRGameArtBaseURL = @"https://spuoimtqofhbdzosrbng.supabase.co/storage/v1/object/public/shared-game-assets/game-art";

@implementation BRGameArtStore

+ (NSCache<NSString *, UIImage *> *)memoryCache {
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init];
        // All 104 pieces decoded at once is tens of MB; bound it.
        cache.totalCostLimit = 48 * 1024 * 1024;
    });
    return cache;
}

+ (NSMutableSet<NSString *> *)inFlight {
    static NSMutableSet<NSString *> *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

+ (NSMutableDictionary<NSString *, NSDate *> *)lastFailure {
    static NSMutableDictionary<NSString *, NSDate *> *dict;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dict = [NSMutableDictionary dictionary]; });
    return dict;
}

+ (NSString *)keyForName:(NSString *)name {
    NSString *key = name.lastPathComponent;
    for (NSString *ext in @[@".jpg", @".jpeg", @".png"]) {
        if ([key.lowercaseString hasSuffix:ext]) {
            key = [key substringToIndex:key.length - ext.length];
            break;
        }
    }
    return key;
}

+ (NSString *)cachePathForKey:(NSString *)key {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [caches stringByAppendingPathComponent:@"GameArt"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:[key stringByAppendingString:@".img"]];
}

+ (nullable UIImage *)bundledImageForKey:(NSString *)key {
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *path = [bundle pathForResource:[key stringByAppendingString:@".jpg"] ofType:@"b64" inDirectory:@"PickerArt"]
        ?: [bundle pathForResource:key ofType:@"b64"];
    NSData *encoded = path ? [NSData dataWithContentsOfFile:path] : nil;
    NSData *raw = encoded.length
        ? [[NSData alloc] initWithBase64EncodedData:encoded options:NSDataBase64DecodingIgnoreUnknownCharacters]
        : nil;
    return raw.length ? [UIImage imageWithData:raw] : nil;
}

+ (void)cacheImage:(UIImage *)image forKey:(NSString *)key {
    NSUInteger cost = (NSUInteger)(image.size.width * image.scale *
                                   image.size.height * image.scale * 4);
    [[self memoryCache] setObject:image forKey:key cost:cost];
}

+ (BOOL)hasLocalArtForKey:(NSString *)key {
    if ([[self memoryCache] objectForKey:key]) return YES;
    if ([[NSFileManager defaultManager]
            fileExistsAtPath:[self cachePathForKey:key]]) return YES;
    NSBundle *bundle = NSBundle.mainBundle;
    return [bundle pathForResource:[key stringByAppendingString:@".jpg"]
                            ofType:@"b64" inDirectory:@"PickerArt"] != nil ||
           [bundle pathForResource:key ofType:@"b64"] != nil;
}

+ (nullable UIImage *)imageNamed:(NSString *)name {
    if (!name.length) return nil;
    NSString *key = [self keyForName:name];
    UIImage *cached = [[self memoryCache] objectForKey:key];
    if (cached) return cached;
    // Local copies win over the download gates: art already on
    // disk or in the bundle is never hidden by an in-flight or
    // recently failed download of the same name.
    NSData *disk = [NSData dataWithContentsOfFile:[self cachePathForKey:key]];
    UIImage *image = disk.length ? [UIImage imageWithData:disk] : nil;
    if (!image) image = [self bundledImageForKey:key];
    if (image) {
        [self cacheImage:image forKey:key];
        return image;
    }
    @synchronized (self) {
        if ([[self inFlight] containsObject:key]) return nil;
        NSDate *failed = [self lastFailure][key];
        if (failed && [failed timeIntervalSinceNow] > -30) return nil;
    }
    [self downloadKey:key extension:@"jpg"];
    return nil;
}

+ (void)downloadKey:(NSString *)key extension:(NSString *)extension {
    @synchronized (self) {
        if ([[self inFlight] containsObject:key]) return;
        [[self inFlight] addObject:key];
    }
    NSString *urlString = [NSString stringWithFormat:@"%@/%@.%@", BRGameArtBaseURL, key, extension];
    NSURL *url = [NSURL URLWithString:urlString];
    [[[NSURLSession sharedSession] dataTaskWithURL:url
                                 completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
        UIImage *image = (status == 200 && data.length) ? [UIImage imageWithData:data] : nil;
        if (!image && status == 404 && [extension isEqualToString:@"jpg"]) {
            // PNG tiles (Mandarin symbols, like art) live under .png.
            @synchronized (self) { [[self inFlight] removeObject:key]; }
            [self downloadKey:key extension:@"png"];
            return;
        }
        if (!image) {
            @synchronized (self) {
                [[self inFlight] removeObject:key];
                [self lastFailure][key] = [NSDate date];
            }
            return;
        }
        // Save and cache before clearing in-flight, so a lookup in
        // between cannot start a duplicate download.
        [data writeToFile:[self cachePathForKey:key] atomically:YES];
        [self cacheImage:image forKey:key];
        @synchronized (self) { [[self inFlight] removeObject:key]; }
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:BRGameArtStoreDidDownloadNotification
                                                              object:nil
                                                            userInfo:@{@"name": key}];
        });
    }] resume];
}

+ (void)prefetchAllArt {
    // No dispatch_once: a first prefetch that ran offline must be
    // retryable when the picker opens again. The in-flight set
    // and the 30-second failure gate already deduplicate, and the
    // existence check keeps this off the decode path entirely, so
    // opening the picker never synchronously reads all 104 pieces.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray<NSString *> *names = @[
        @"blackjack", @"cardback", @"classic", @"diamond-backdrop", @"diamond-diamond", @"diamond-emerald",
        @"diamond-gold", @"diamond-lantern", @"diamond-minecart", @"diamond-pickaxe", @"diamond-ruby",
        @"diamond-sapphire", @"diamond-scatter-crystal", @"diamond-wild", @"diamond", @"foundry", @"gat", @"mandarin",
        @"nitro-car", @"nitro-cone", @"nitro-flag", @"nitro-fuel", @"nitro-helmet", @"nitro-nitro", @"nitro-speedo",
        @"nitro-tire", @"nitro-trophy", @"nitro-wrench", @"nitro", @"penguin-chick", @"penguin-cocoa",
        @"penguin-egg", @"penguin-emperor", @"penguin-fish", @"penguin-igloo", @"penguin-seal", @"penguin-snowflake",
        @"penguin-whale", @"penguin", @"penny", @"phoenix-coins", @"phoenix-crane", @"phoenix-envelope",
        @"phoenix-hat", @"phoenix-pagoda", @"phoenix-peony", @"phoenix-phoenix", @"phoenix-ruyi", @"phoenix-tea",
        @"phoenix", @"plunder", @"roulette", @"safari", @"starlight-alien", @"starlight-galaxy", @"starlight-hat",
        @"starlight-helmet", @"starlight-moon", @"starlight-planet", @"starlight-rocket", @"starlight-satellite",
        @"starlight-ufo", @"starlight", @"gm_bamboo", @"gm_coin", @"gm_dragon", @"gm_fan", @"gm_ingot", @"gm_koi",
        @"gm_lantern", @"gm_plum", @"lg_celadon", @"lg_crane", @"lg_drum", @"lg_fan", @"lg_gat", @"lg_lantern",
        @"lg_plum", @"lg_pouch", @"lg_tiger", @"like_heart", @"like_thumb", @"plunder_anchor", @"plunder_cannon",
        @"plunder_captain", @"plunder_compass", @"plunder_doubloon", @"plunder_galleon", @"plunder_hook",
        @"plunder_map", @"plunder_parrot", @"plunder_rum", @"plunder_scatter", @"plunder_wild", @"sf_binoculars",
        @"sf_boar", @"sf_camera", @"sf_elephant", @"sf_giraffe", @"sf_hat", @"sf_leopard", @"sf_monkey", @"sf_sun",
        @"sf_tree"];
        for (NSString *name in names) {
            NSString *key = [self keyForName:name];
            if (![self hasLocalArtForKey:key]) {
                [self imageNamed:name];
            }
        }
    });
}

@end
