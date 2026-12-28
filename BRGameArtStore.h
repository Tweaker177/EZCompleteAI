// BRGameArtStore.h
// EZCompleteUI
//
// Game art (picker cards, backdrops, symbol tiles) used to ship inside
// the bundle as base64 text — about 9.4 MB of it, which pushed the .deb
// past the repo size limit. The art files stay in the repo under
// Resources (the Xcode build still bundles them), but the theos build
// strips them from the staged bundle (see the Makefile after-stage
// rules) and this store downloads each piece the first time it is
// needed, saving it under Caches/GameArt so later launches read it
// from disk. Builds that still bundle the art never touch the network:
// the bundled copy wins.
//
// When new game art is added to Resources, upload the decoded image to
// the shared-game-assets bucket under game-art/<name>.jpg (or .png)
// and add the name to the prefetch list in BRGameArtStore.m, or the
// theos build will show the drawn fallback for it.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Posted on the main queue after a piece of art finishes downloading
/// and is saved to Caches. userInfo[@"name"] is the art name. Screens
/// that already rendered a fallback (the game picker) reload on this.
extern NSNotificationName const BRGameArtStoreDidDownloadNotification;

@interface BRGameArtStore : NSObject

/// Synchronous lookup by art name (@"diamond-gold", @"gm_dragon",
/// @"cardback"; a trailing .jpg/.png is ignored). Returns the image
/// from memory, Caches, or the bundle when present. When it is none of
/// those, starts a one-time download in the background and returns
/// nil — callers keep their drawn/gradient fallback for that first
/// render, and the next render (or the download notification) picks
/// the real art up. A failed download retries no sooner than 30
/// seconds later, so an offline first play does not hammer the
/// network on every reel cell.
+ (nullable UIImage *)imageNamed:(NSString *)name;

/// Start downloading every piece of game art that is neither bundled
/// nor already cached. Called when the game picker opens, so the art
/// is on disk by the time a machine is entered. No-op for art the
/// build still bundles.
+ (void)prefetchAllArt;

@end

NS_ASSUME_NONNULL_END
