//
//  EZAttachMenuViewController.h
//  EZCompleteUI
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^EZAttachAction)(void);

@interface EZAttachMenuViewController : UITableViewController

@property (nonatomic, copy, nullable) EZAttachAction onWhisper;
/// Attach an audio file as a pending attachment (music video / reference).
/// Never transcribes: Whisper stays the separate onWhisper entry.
@property (nonatomic, copy, nullable) EZAttachAction onAudio;
/// Pick an audio or video file and open it in Dubbing.
@property (nonatomic, copy, nullable) EZAttachAction onDub;
/// Pick an audio file and open it in the Sound Editor.
@property (nonatomic, copy, nullable) EZAttachAction onSoundEditor;
@property (nonatomic, copy, nullable) EZAttachAction onAnalyze;
@property (nonatomic, copy, nullable) EZAttachAction onImageFiles;
@property (nonatomic, copy, nullable) EZAttachAction onPhotoLibrary;
@property (nonatomic, copy, nullable) EZAttachAction onGallery;
@property (nonatomic, copy, nullable) EZAttachAction onVideo;

@end

NS_ASSUME_NONNULL_END
