// EZMusicVideoRenderer.h
// EZCompleteUI
//
// On-device music-video renderer extracted from the gallery so chat's
// create_music_video tool and the gallery's Make Music Video flow share
// one encoder. No visual holds longer than about four seconds when
// another visual exists to cut to; stills get a Ken Burns move and animated transitions
// (blend / cube / flip / curl-away) run between sources. Output is a
// 480x854 H.264 MP4 written into the caller's directory (the gallery).

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// NSError code (domain EZMusicVideoRenderer) for a user-cancelled render.
static const NSInteger EZMusicVideoRenderCancelledCode = -7001;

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
/// `secondsPerImage` <= 0 means the 3.5-second default (clamped 1-4).
/// Completion runs on the main queue with the finished MP4 in
/// `outputDirectory`, or an error with a user-readable message.
/// Timed timeline entries: @{path, start_seconds, duration_seconds,
/// source_start_seconds?, source_end_seconds?, lyric?,
/// lyric_start_seconds?, lyric_end_seconds?, captions?}. One source
/// video may appear in several entries at different timestamps: each
/// entry plays only its source_start_seconds..source_end_seconds
/// range (looping inside that range when the scene outlasts it,
/// never past the end and never back to the top of the file). An
/// entry with only source_start_seconds plays from there to the end
/// of the clip; an entry with neither plays from the top, as before.
/// Lyric captions render bottom-center
/// as sung, timed by lyric/caption start/end (absolute song time).
/// Gaps hold the previous source up to the four-second ceiling;
/// a longer hold is subdivided with other visuals from the timeline
/// rather than stretched to the end of the track.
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

/// Watermark variants: `watermarkEnabled` NO omits the EZCompleteAI
/// wordmark (the $20/mo-or-higher subscriber option; the caller
/// checks entitlement). The song title/artist card still renders —
/// that is the song's own credit, not the watermark. The variants
/// above always render the watermark.
+ (void)renderWithTimeline:(NSArray<NSDictionary *> *)timeline
                  audioURL:(NSURL *)audioURL
                transition:(EZMusicVideoTransition)transition
        maxDurationSeconds:(double)maxDurationSeconds
           outputDirectory:(NSString *)outputDirectory
                     title:(nullable NSString *)title
                    artist:(nullable NSString *)artist
          watermarkEnabled:(BOOL)watermarkEnabled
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
          watermarkEnabled:(BOOL)watermarkEnabled
                completion:(void (^)(NSURL * _Nullable videoURL,
                                     NSError * _Nullable error))completion;

/// YES when the gallery analysis summary/tags (or the file name) say
/// the image carries visible text, lettering, a logo/sign/poster, or
/// album/cover artwork. Music videos must not use such images: text
/// in a frame reads as another release's title. Unanalyzed images
/// return NO (unknown), so callers still rely on selection rules.
+ (BOOL)imagePathLikelyHasVisibleText:(NSString *)path;

/// Cooperatively cancels the render in flight, if any: the frame loop
/// stops at the next frame and a running export is cancelled. The
/// completion still fires once, with an error whose code is
/// EZMusicVideoRenderCancelledCode. A render started after the cancel
/// is unaffected.
+ (void)cancelCurrentRender;

/// Silent WAV of the given length, for the generate-music first pass
/// (render visuals over silence, send to video-to-music, re-render).
+ (NSURL *)silentWAVURLForSeconds:(NSUInteger)seconds;

@end

/// Lyric-aware planning: timestamped transcription (ez-whisper) or
/// user-supplied timestamped lyrics, matched by a chat model against
/// gallery analysis summaries/tags and media metadata. Completion gets
/// timeline entries for renderWithTimeline, or nil to fall back uniform.
/// The error-reporting variants below are for callers that asked for
/// lyric sync explicitly: a timing or planning failure is surfaced as
/// an error instead of silently degrading to uniform cuts.
@interface EZLyricMusicVideoPlanner : NSObject
/// Preflight lyric timing before any paid scene generation: resolves
/// the audio, refreshes the auth token, converts/trims oversized or
/// over-long audio to the rendered range, runs Whisper for timing
/// only, and aligns supplied lyrics onto that timing (supplied words
/// always win; transcription words are never substituted). Fully or
/// partly timestamped supplied lyrics need no transcription. The
/// returned segments can be handed to the planning call so timing is
/// never paid for or waited on twice.
+ (void)prepareLyricSegmentsForAudioURL:(NSURL *)audioURL
                                 lyrics:(nullable NSString *)lyrics
                     maxDurationSeconds:(double)maxDurationSeconds
                             completion:(void (^)(NSArray<NSDictionary *> * _Nullable segments,
                                                  NSError * _Nullable error))completion;
/// Plans (or repairs a model-supplied timeline through the same
/// lyric alignment and repair a planned timeline gets, so a supplied
/// timeline with lyric sync never bypasses either). Pass
/// preparedSegments from the preflight to reuse its timing; pass nil
/// to prepare timing here. A visual is never redistributed onto a
/// lyric line it does not illustrate.
/// Whole-video shot plan, built from timed lyric segments BEFORE
/// any paid scene generation: the track is cut into slots of about
/// 3.5 seconds (never over four), each slot is matched to the most
/// relevant existing visual (picked/generated first, then gallery
/// stills, GIFs and video snippets by summary/tag match to the line
/// sung in that slot), and slots no existing visual honestly covers
/// come back as generation prompts for their exact lyric moment,
/// spread across the song and capped at generationBudget. Returns
/// @{slots, generation_prompts, generation_lyrics, needed_cuts,
/// covered_cuts, uncovered_cuts}. A supplied timeline's cuts count
/// as coverage, so a dense supplied timeline asks for nothing.
+ (NSDictionary *)shotPlanForSegments:(NSArray<NSDictionary *> *)segments
                             duration:(double)duration
                       preferredPaths:(NSArray<NSString *> *)preferredPaths
                         descriptions:(nullable NSDictionary<NSString *, NSString *> *)descriptions
                     suppliedTimeline:(nullable NSArray<NSDictionary *> *)suppliedTimeline
                     generationBudget:(NSInteger)generationBudget;
+ (void)planTimelineForAudioURL:(NSURL *)audioURL
                 preferredPaths:(NSArray<NSString *> *)preferredPaths
                   descriptions:(nullable NSDictionary<NSString *, NSString *> *)descriptions
                         lyrics:(nullable NSString *)lyrics
               preparedSegments:(nullable NSArray<NSDictionary *> *)preparedSegments
               suppliedTimeline:(nullable NSArray<NSDictionary *> *)suppliedTimeline
             maxDurationSeconds:(double)maxDurationSeconds
                     completion:(void (^)(NSArray<NSDictionary *> * _Nullable timeline,
                                          NSError * _Nullable error))completion;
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
