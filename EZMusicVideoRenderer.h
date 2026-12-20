// EZMusicVideoRenderer.h
// EZCompleteUI
//
// On-device music-video renderer extracted from the gallery so chat's
// create_music_video tool and the gallery's Make Music Video flow share
// one encoder. Sources (stills, GIF/WebP, video clips) loop until the
// audio ends; stills get a Ken Burns move and animated transitions
// (blend / cube / flip / curl-away) run between sources. Output is a
// 480x854 H.264 MP4 written into the caller's directory (the gallery).

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, EZMusicVideoTransition) {
    EZMusicVideoTransitionAuto = 0,   // cycle blend/cube/flip/curl per source
    EZMusicVideoTransitionBlend,
    EZMusicVideoTransitionCube,
    EZMusicVideoTransitionFlip,
    EZMusicVideoTransitionCurl,
};

@interface EZMusicVideoRenderer : NSObject

/// Renders `sourcePaths` (absolute paths) over `audioURL`. The audio
/// track defines the length, capped at `maxDurationSeconds` when > 0.
/// `secondsPerImage` <= 0 means the 3-second default (clamped 1-6).
/// Completion runs on the main queue with the finished MP4 in
/// `outputDirectory`, or an error with a user-readable message.
+ (void)renderWithSourcePaths:(NSArray<NSString *> *)sourcePaths
                     audioURL:(NSURL *)audioURL
                   transition:(EZMusicVideoTransition)transition
              secondsPerImage:(double)secondsPerImage
           maxDurationSeconds:(double)maxDurationSeconds
              outputDirectory:(NSString *)outputDirectory
                   completion:(void (^)(NSURL * _Nullable videoURL,
                                        NSError * _Nullable error))completion;

/// Silent WAV of the given length, for the generate-music first pass
/// (render visuals over silence, send to video-to-music, re-render).
+ (NSURL *)silentWAVURLForSeconds:(NSUInteger)seconds;

@end

NS_ASSUME_NONNULL_END
