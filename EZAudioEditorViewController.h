//
//  EZAudioEditorViewController.h
//  EZCompleteUI
//
//  Standalone audio editor hub: import audio from Files, or pick a
//  clip from TTS history / the Sound FX library. Every source opens
//  in EZTTSClipEditViewController, where edits save as new library
//  entries (the original is never modified except explicit in-place
//  normalize). Imported audio archives into the Sounds library.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZAudioEditorViewController : UIViewController
@end

NS_ASSUME_NONNULL_END
