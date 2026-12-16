// BRLuckyGatArt.h
// EZCompleteUI — Lucky Gat (행운의 갓) slot
//
// Code-drawn illustrations of traditional Korean motifs (see BRLuckyGatDraw.h):
// a silk lantern, a folding fan, a janggu drum, a lucky pouch, plum blossom,
// celadon, a crane, a tiger and the gat hat that serves as the scatter.
// Symbols render on a transparent background.

#import <UIKit/UIKit.h>
#import "BRLuckyGatEngine.h"

NS_ASSUME_NONNULL_BEGIN

@interface BRLuckyGatArt : NSObject

/// Cached, transparent-background illustration for a reel symbol.
+ (UIImage *)imageForSymbol:(LGSymbol)symbol size:(CGSize)size;
/// Premium generated tiles are VIP-only; regular Lucky Gat keeps drawn art.
+ (UIImage *)imageForSymbol:(LGSymbol)symbol size:(CGSize)size premium:(BOOL)premium;

/// Short English name, e.g. "Silk Lantern".
+ (NSString *)nameForSymbol:(LGSymbol)symbol;

/// Face-down card for the gat shuffle bonus: red lacquer, gold border, 복.
+ (UIImage *)cardBackWithSize:(CGSize)size;

/// Drops cached images (call from didReceiveMemoryWarning).
+ (void)purgeCache;

@end

NS_ASSUME_NONNULL_END
