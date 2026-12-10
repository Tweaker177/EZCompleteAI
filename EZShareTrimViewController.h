//
//  EZShareTrimViewController.h
//  EZCompleteUI
//
//  One-purpose sheet for sharing an oversized clip: a waveform timeline
//  with start/end handles whose widest selection is capped at the
//  longest stretch of the file that fits the byte limit, a preview of
//  the selection, and an export that writes just that stretch to a
//  temp file. The original file is never touched.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZShareTrimViewController : UIViewController

/// completion receives the trimmed file's URL and its duration, or nil
/// (and 0) when the user cancels.
- (instancetype)initWithAudioURL:(NSURL *)audioURL
                        maxBytes:(NSUInteger)maxBytes
                      completion:(void (^)(NSURL * _Nullable trimmedURL, NSTimeInterval trimmedDuration))completion;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
