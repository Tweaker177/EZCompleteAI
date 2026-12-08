#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Converts the audio track of a local audio or video file to the canonical
/// mono, 16 kHz, 16-bit PCM WAV accepted by the Dubbing V1 server. The caller
/// owns the returned temporary file and must remove it when no longer needed.
@interface EZDubbingAudioPreparer : NSObject
+ (void)prepareURL:(NSURL *)sourceURL
        completion:(void (^)(NSURL * _Nullable wavURL, NSTimeInterval duration, NSError * _Nullable error))completion;
@end

NS_ASSUME_NONNULL_END
