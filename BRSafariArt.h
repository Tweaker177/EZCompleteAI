// BRSafariArt.h
// EZCompleteUI — Safari slot
//
// Every symbol is illustrated in code (CoreGraphics) on a 100x100 design grid,
// so the art stays sharp at any size and ships without image files.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Reel symbols, in the order the server names them (also most to least common):
/// monkey, elephant, boar, giraffe, leopard, hat, binoculars, tree (rarest, top pay), sun, camera.
typedef NS_ENUM(NSInteger, SFSymbol) {
    SFSymbolMonkey = 0,     // most common, lowest pay
    SFSymbolElephant,
    SFSymbolBoar,
    SFSymbolGiraffe,
    SFSymbolLeopard,
    SFSymbolHat,
    SFSymbolBinoculars,
    SFSymbolTree,           // rarest, top pay
    SFSymbolSun,      // expanding wild
    SFSymbolCamera,   // scatter
    SFSymbolCount
};

@interface BRSafariArt : NSObject

+ (UIImage *)imageForSymbol:(SFSymbol)symbol size:(CGSize)size;
+ (NSString *)nameForSymbol:(SFSymbol)symbol;
/// Maps a server symbol name ("tree" ... "camera") to a symbol; -1 if unknown.
+ (NSInteger)symbolForServerName:(NSString *)name;
/// YES for boar, monkey, giraffe, elephant and leopard (the animals that roar on a 3+ line).
+ (BOOL)isAnimal:(SFSymbol)symbol;

/// A setting sun stretched over `reels` adjacent reels and all three rows
/// (grid 100*reels x 300) with a WILD ribbon. What an expanding wild draws.
+ (UIImage *)sunBlockWithReels:(NSInteger)reels size:(CGSize)size;
/// Small camera used as the film-roll meter marker.
+ (UIImage *)meterCameraWithSize:(CGSize)size;
/// Film strip the camera slides along (400x40 grid).
+ (UIImage *)filmTrackWithSize:(CGSize)size;
/// Savanna sunset backdrop (400x250 grid scaled to `size`).
+ (UIImage *)backdropWithSize:(CGSize)size;
+ (void)purgeCache;

@end

NS_ASSUME_NONNULL_END
