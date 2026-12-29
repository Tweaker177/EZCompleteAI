//
//  EZAudioEditorViewController.h
//  EZCompleteUI
//
//  Standalone audio editor hub: import audio from Files, extract
//  the audio from a video in Photos or Files, record a new sound,
//  or pick a clip from TTS history / the Sound FX library. Every
//  source opens in EZTTSClipEditViewController, where edits stay in a recoverable
//  draft until Save (Save as New or Overwrite Original). Imported
//  audio archives into the Sounds library.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZAudioEditorViewController : UIViewController
// Import an audio file chosen elsewhere (e.g. chat Attach) into the
// Sounds library and open it in the clip editor. Safe to call before
// the view loads; the import runs when the hub appears.
- (void)importAudioFileAtURL:(NSURL *)url;
@end

NS_ASSUME_NONNULL_END
