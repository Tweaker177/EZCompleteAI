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
@property (nonatomic, copy, nullable) EZAttachAction onAnalyze;
@property (nonatomic, copy, nullable) EZAttachAction onImageFiles;
@property (nonatomic, copy, nullable) EZAttachAction onPhotoLibrary;
@property (nonatomic, copy, nullable) EZAttachAction onGallery;
@property (nonatomic, copy, nullable) EZAttachAction onVideo;
/// Make a GIF from the images already attached to the composer, in
/// attachment order. Only enabled when makeGIFEnabled is YES (>= 2).
@property (nonatomic, copy, nullable) EZAttachAction onMakeGIF;
@property (nonatomic, assign) BOOL makeGIFEnabled;

@end

NS_ASSUME_NONNULL_END
