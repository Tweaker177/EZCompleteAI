// EZMusicVideoRenderer.h
// EZCompleteUI
//
// On-device music-video renderer extracted from the gallery so chat's
// create_music_video tool and the gallery's Make Music Video flow share
// one encoder. Sources (stills, GIF/WebP, video clips) never repeat
// or loop: stills stretch and the last visual holds until the audio ends; stills get a Ken Burns move and animated transitions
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
/// timeline shorter than the audio stretches its last visual to the
/// end -- visuals never cycle back to the start.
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

/// Title-card variants: `title` (exact song title) and `artist` render
/// visibly at the start and end of the video, separate from the
/// EZCompleteAI watermark. Either may be nil/empty (never invented).
+ (void)renderWithTimeline:(NSArray<NSDictionary *> *)timeline
                  audioURL:(NSURL *)audioURL
                transition:(EZMusicVideoTransition)transition
        maxDurationSeconds:(double)maxDurationSeconds
           outputDirectory:(NSString *)outputDirectory
                     title:(nullable NSString *)title
                    artist:(nullable NSString *)artist
                completion:(void (^)(NSURL * _Nullable videoURL,
                                     NSError * _Nullable error))completion;

+ (void)renderWithSourcePaths:(NSArray<NSString *> *)sourcePaths
                     audioURL:(NSURL *)audioURL
                   transition:(EZMusicVideoTransition)transition
              secondsPerImage:(double)secondsPerImage
           maxDurationSeconds:(double)maxDurationSeconds
              outputDirectory:(NSString *)outputDirectory
                     title:(nullable NSString *)title
                    artist:(nullable NSString *)artist
                completion:(void (^)(NSURL * _Nullable videoURL,
                                     NSError * _Nullable error))completion;

/// YES when the gallery analysis summary/tags (or the file name) say
/// the image carries visible text, lettering, a logo/sign/poster, or
/// album/cover artwork. Music videos must not use such images: text
/// in a frame reads as another release's title. Unanalyzed images
/// return NO (unknown), so callers still rely on selection rules.
+ (BOOL)imagePathLikelyHasVisibleText:(NSString *)path;

/// Silent WAV of the given length, for the generate-music first pass
/// (render visuals over silence, send to video-to-music, re-render).
+ (NSURL *)silentWAVURLForSeconds:(NSUInteger)seconds;

@end

/// Lyric-aware planning: timestamped transcription (ez-whisper) or
/// user-supplied timestamped lyrics, matched by a chat model against
/// gallery analysis summaries/tags and media metadata. Completion gets
/// timeline entries for renderWithTimeline, or nil to fall back uniform.
@interface EZLyricMusicVideoPlanner : NSObject
+ (void)planTimelineForAudioURL:(NSURL *)audioURL
                 preferredPaths:(NSArray<NSString *> *)preferredPaths
                         lyrics:(nullable NSString *)lyrics
                     completion:(void (^)(NSArray<NSDictionary *> * _Nullable timeline))completion;
/// Same, with caller-known descriptions (path -> summary) for visuals
/// that have no gallery analysis yet -- batch-generated music-video
/// images, whose generation prompt is their description.
+ (void)planTimelineForAudioURL:(NSURL *)audioURL
                 preferredPaths:(NSArray<NSString *> *)preferredPaths
                   descriptions:(nullable NSDictionary<NSString *, NSString *> *)descriptions
                         lyrics:(nullable NSString *)lyrics
                     completion:(void (^)(NSArray<NSDictionary *> * _Nullable timeline))completion;
@end

NS_ASSUME_NONNULL_END
