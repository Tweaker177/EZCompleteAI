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

/// Start a capture: call at the moment the win celebration appears.
- (void)captureCelebration;

/// Remove the Save Win button and forget the built files (spin start,
/// view leaving).
- (void)reset;

@end

NS_ASSUME_NONNULL_END
