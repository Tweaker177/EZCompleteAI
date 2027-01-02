// BRStarlightOdysseyArt.h
// EZCompleteUI — Starlight Odyssey slot
//
// Every symbol is illustrated in code (CoreGraphics / UIBezierPath) on a 100x100
// design grid, so the art stays sharp at any size and ships without image
// files. Symbols are drawn on a transparent background.

#import <UIKit/UIKit.h>
#import "BRStarlightOdysseyEngine.h"

NS_ASSUME_NONNULL_BEGIN

@interface BRStarlightOdysseyArt : NSObject

/// Cached, transparent-background illustration for a reel symbol.
/// The Warp Star scatter pulses; pass animated:NO for strip fillers and
/// other transient copies so only landed scatters carry the frame set.
+ (UIImage *)imageForSymbol:(SOSymbol)symbol size:(CGSize)size;
+ (UIImage *)imageForSymbol:(SOSymbol)symbol size:(CGSize)size animated:(BOOL)animated;

/// Transparent-background rocket cutout for the launch animation, so
/// only the rocket flies and no tile square or blend trick is needed.
+ (nullable UIImage *)rocketCutoutImage;

/// Transparent-background backdrop cutout (planet, galaxy, UFO) with a
/// feathered glow, so backdrop bodies sit in the nebula instead of
/// showing the opaque square tile they were painted on. Nil when no
/// cutout is bundled for the symbol; callers fall back to the tile.
+ (nullable UIImage *)backdropCutoutImageForSymbol:(SOSymbol)symbol;

/// Short English name, e.g. "Rocket".
+ (NSString *)nameForSymbol:(SOSymbol)symbol;

/// Face-down card for the warp-card shuffle bonus: deep-space blue, cyan border, gold star.
+ (UIImage *)cardBackWithSize:(CGSize)size;

/// Drops cached images (call from didReceiveMemoryWarning).
+ (void)purgeCache;

@end

NS_ASSUME_NONNULL_END
