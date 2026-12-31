#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Converts the audio track of a local audio or video file to the canonical
/// mono, 16 kHz, 16-bit PCM WAV accepted by the Dubbing V1 server. The caller
/// owns the returned temporary file and must remove it when no longer needed.
@interface EZDubbingAudioPreparer : NSObject
+ (void)prepareURL:(NSURL *)sourceURL
        completion:(void (^)(NSURL * _Nullable wavURL, NSTimeInterval duration, NSError * _Nullable error))completion;

/// Re-encodes a video toward a byte ceiling, quality-first: picks the
/// highest export preset whose bitrate fits the duration, stepping down
/// only if the output still exceeds the ceiling. Completion receives
/// (nil, nil) when the original should be kept — re-encode was larger or
/// saved under 10% on a file already under the ceiling. Caller owns a
/// returned file and must remove it.
+ (void)compressVideoURL:(NSURL *)sourceURL
            targetBytes:(uint64_t)targetBytes
             completion:(void (^)(NSURL * _Nullable outputURL, NSError * _Nullable error))completion;

/// Rebuilds a video file with a replacement audio track (the dubbed audio),
/// exporting an MP4 to a temporary file the caller owns and must remove.
+ (void)muxVideoURL:(NSURL *)videoURL
     withAudioURL:(NSURL *)audioURL
       completion:(void (^)(NSURL * _Nullable outputURL, NSError * _Nullable error))completion;

/// Per-item variant: watermarkEnabled NO omits the EZCompleteAI
/// wordmark for this dubbed video only.
+ (void)muxVideoURL:(NSURL *)videoURL
     withAudioURL:(NSURL *)audioURL
 watermarkEnabled:(BOOL)watermarkEnabled
       completion:(void (^)(NSURL * _Nullable outputURL, NSError * _Nullable error))completion;
@end

NS_ASSUME_NONNULL_END
