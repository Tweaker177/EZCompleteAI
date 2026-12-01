// BRNitroRallyArt.h
// EZCompleteUI — Nitro Rally
//
// Every symbol is illustrated in code (CoreGraphics / UIBezierPath) on a 100x100
// design grid, so the art stays sharp at any size and ships without image
// files. Symbols are drawn on a transparent background.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Reel symbols. The raw values are the order the server names them in:
/// cone, tire, wrench, fuel, helmet, trophy, speedo, car, flag, nitro.
typedef NS_ENUM(NSInteger, NRSymbol) {
    NRSymbolCone = 0,
    NRSymbolTire,
    NRSymbolWrench,
    NRSymbolFuel,
    NRSymbolHelmet,
    NRSymbolTrophy,
    NRSymbolSpeedo,
    NRSymbolCar,
    NRSymbolFlag,     // wild
    NRSymbolNitro,    // scatter
    NRSymbolCount
};

@interface BRNitroRallyArt : NSObject

/// Cached, transparent-background illustration for a reel symbol.
+ (UIImage *)imageForSymbol:(NRSymbol)symbol size:(CGSize)size;

/// Short English name, e.g. "Fuel Can".
+ (NSString *)nameForSymbol:(NRSymbol)symbol;

/// Maps a server symbol name ("cone" ... "nitro") to a symbol; -1 if unknown.
+ (NSInteger)symbolForServerName:(NSString *)name;

/// One big waving chequered flag stretched over `reels` adjacent reels and
/// all three rows (grid 100*reels x 300), with a pole on the left and a
/// WILD ribbon. This is what a cascade of wild reels draws.
+ (UIImage *)flagBlockWithReels:(NSInteger)reels size:(CGSize)size;

/// Side-view race car for the progress meter (120x60 grid), facing right.
+ (UIImage *)meterCarWithSize:(CGSize)size;

/// Asphalt strip with kerbs, a dashed centre line and a chequered finish
/// at the right end (400x40 grid), the track the car drives along.
+ (UIImage *)trackWithSize:(CGSize)size;

/// Wide racing header: dusk sky, mountains, grandstand, light gantry
/// (400x250 grid scaled to `size`).
+ (UIImage *)circuitBackdropWithSize:(CGSize)size;

/// Drops cached images (call from didReceiveMemoryWarning).
+ (void)purgeCache;

@end

NS_ASSUME_NONNULL_END
