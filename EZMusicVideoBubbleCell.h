// EZMusicVideoBubbleCell.h
// EZCompleteUI
//
// Chat row for a music video a chat model created through its
// create_music_video tool: a thumbnail card with Play (full-screen
// AVPlayer) and Share. The MP4 itself lives in the gallery folder;
// this cell only points at it.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZMusicVideoBubbleCell : UITableViewCell

/// `videoPath` is the absolute path of the rendered MP4 in the gallery.
/// `durationSeconds` is shown under the title when known (> 0).
- (void)configureWithTitle:(NSString *)title
                 videoPath:(NSString *)videoPath
           durationSeconds:(NSInteger)durationSeconds
      presentingController:(UIViewController *)presentingController;

@end

NS_ASSUME_NONNULL_END
