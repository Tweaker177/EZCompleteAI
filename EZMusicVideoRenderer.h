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
/// Timed timeline entries: @{path, start_seconds, duration_seconds,
/// source_start_seconds?, lyric?, lyric_start_seconds?,
/// lyric_end_seconds?, captions?}. Lyric captions render bottom-center
/// as sung, timed by lyric/caption start/end (absolute song time).
/// Gaps hold the previous source; a
/// timeline shorter than the audio cycles with its own durations.
+ (void)renderWithTimeline:(NSArray<NSDictionary *> *)timeline
                  audioURL:(NSURL *)audioURL
                transition:(EZMusicVideoTransition)transition
        maxDurationSeconds:(double)maxDurationSeconds
           outputDirectory:(NSString *)outputDirectory
                completion:(void (^)(NSURL * _Nullable videoURL,
                                     NSError * _Nullable error))completion;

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

/// Lyric-aware planning: timestamped transcription (ez-whisper) or
/// user-supplied timestamped lyrics, matched by a chat model against
/// gallery analysis summaries/tags and media metadata. Completion gets
/// timeline entries for renderWithTimeline, or nil to fall back uniform.
@interface EZLyricMusicVideoPlanner : NSObject
/// Deterministic repair of a model-planned timeline: every required
/// (explicitly attached/selected) visual appears at least once,
/// distributed across the song, and no single visual (GIF loops
/// included) dominates when other candidates are available.
+ (NSArray<NSDictionary *> *)timeline:(NSArray<NSDictionary *> *)timeline
              ensuringRequiredPaths:(NSArray<NSString *> *)requiredPaths
                     availablePaths:(NSArray<NSString *> *)availablePaths;
+ (void)planTimelineForAudioURL:(NSURL *)audioURL
                 preferredPaths:(NSArray<NSString *> *)preferredPaths
                         lyrics:(nullable NSString *)lyrics
                     completion:(void (^)(NSArray<NSDictionary *> * _Nullable timeline))completion;
@end

NS_ASSUME_NONNULL_END
