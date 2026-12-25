// EZMusicVideoBubbleCell.h
// EZCompleteUI
//
// Chat row for a music video a chat model created through its
// create_music_video tool: a thumbnail card with Play (full-screen
// AVPlayer), Share, and a scene-log viewer. The MP4 itself lives in
// the gallery folder; this cell only points at it. The scene log is
// the exact input log persisted on the thread event, so it can be
// read, copied, or shared as a small text file without exporting
// the whole thread (or the video) to see it.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZMusicVideoBubbleCell : UITableViewCell

/// `videoPath` is the absolute path of the rendered MP4 in the gallery.
/// `durationSeconds` is shown under the title when known (> 0).
/// `inputLog` is the persisted create_music_video input log; when it
/// is empty the log button is hidden.
- (void)configureWithTitle:(NSString *)title
                 videoPath:(NSString *)videoPath
           durationSeconds:(NSInteger)durationSeconds
                  inputLog:(NSDictionary *)inputLog
      presentingController:(UIViewController *)presentingController;

@end

NS_ASSUME_NONNULL_END
