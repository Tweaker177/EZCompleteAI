#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Shared win-celebration recorder for the slot machines. While a big-win
/// celebration plays it quietly takes five snapshots of the host view,
/// stitches them into an animated GIF (auto-saved to the in-app gallery),
/// and offers a Save Win button that shares the GIF or a short video
/// rendered from the same frames. Extracted from Nitro Rally's proven
/// implementation so every machine runs the same capture/save path.
@interface BRWinGIFRecorder : NSObject

- (instancetype)initWithHostViewController:(UIViewController *)hostViewController
                              fileBaseName:(NSString *)fileBaseName;

/// Base name for the saved files ("<name>.gif" / "<name>.mp4"). A host
/// that presents more than one machine (Penguin Parade / Midnight
/// Foundry) sets this before each capture.
@property (nonatomic, copy) NSString *fileBaseName;

/// Call the moment SPIN is pressed, before the reels move: starts a
/// rolling frame capture of the whole spin — the previous board, the
/// spin, every reel stop — so a big win can be relived from the press,
/// not just from the celebration. Frames are discarded unless
/// captureCelebration follows; a losing spin costs nothing but the
/// snapshots themselves.
- (void)beginSpinCapture;

/// Start a capture: call at the moment the win celebration appears.
/// If a spin capture is rolling it keeps rolling through the
/// celebration, then finalizes as a replay: an in-app Replay button
/// (frames + spin/stop/win sound cues) and a full-spin replay video
/// saved to the gallery alongside the celebration GIF.
- (void)captureCelebration;

/// Remove the Save Win button and forget the built files (spin start,
/// view leaving).
- (void)reset;

@end

NS_ASSUME_NONNULL_END
