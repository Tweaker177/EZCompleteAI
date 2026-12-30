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

/// Called after the scene-log timeline is edited and re-rendered:
/// the new MP4 is already in the gallery, `inputLog` is the updated
/// log (edited planned_timeline, scene_edits appended) to persist on
/// the delivered card. The log viewer dismisses itself; delivering
/// the chat card is the handler's job.
@property (nonatomic, copy, nullable) void (^musicVideoRerenderHandler)(NSString *title, NSDictionary *inputLog, NSString *videoPath, NSInteger durationSeconds);

/// Generates one replacement scene for the timeline editor. The
/// prompt is exactly what the user typed (any suffix/model choice is
/// the handler's); completion gets the new file's absolute path, or
/// nil plus user-readable error text. When unset, the editor hides
/// its Generate option.
@property (nonatomic, copy, nullable) void (^musicVideoGenerateSceneHandler)(NSString *prompt, NSDictionary *inputLog, void (^completion)(NSString * _Nullable path, NSString * _Nullable errorText));

/// Resolves the song audio for a re-render from the input log (the
/// log alone may not carry a playable file, e.g. generated music).
/// Completion gets a local file URL or nil. When unset or nil, the
/// editor falls back to the log's audio_resolved_path / audio_path.
@property (nonatomic, copy, nullable) void (^musicVideoAudioResolver)(NSDictionary *inputLog, void (^completion)(NSURL * _Nullable audioURL));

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
