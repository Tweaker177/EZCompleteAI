#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Error code (domain @"EZMediaTools") for a save that landed in Photos
/// but whose in-app gallery copy failed, so callers can report the
/// partial success accurately instead of as a total failure. The
/// gallery path is nil and the error describes the gallery failure.
extern NSInteger const EZMediaSavePhotosOnlyErrorCode;

/// Executes the chat model's convert_file tool against the app's
/// on-device files. The model names a source file (the same names and
/// paths read_local_file accepts — EZLocalFileTools finds it inside
/// the five allowed roots) and a target format; this class performs
/// the conversion on-device and writes the result next to the
/// original, under the original's name with the new extension (a
/// number is appended on a name collision: "song 2.m4a"). The
/// original file is never modified or deleted.
///
/// Supported conversions:
///   Images: PNG, JPEG and HEIC sources to PNG or JPEG (ImageIO).
///   Audio:  MP4, MOV, M4A, WAV, MP3, AAC and CAF sources to M4A
///           (AVAssetExportSession, Apple M4A preset) — this covers
///           pulling the audio out of a video as M4A. WebM sources
///           with Opus audio also convert to M4A, through
///           EZWebMConverter: AVFoundation cannot open WebM, so the
///           container is demuxed on-device and the Opus packets go
///           to the system Opus decoder. WebM with Vorbis audio
///           cannot convert — iOS has no Vorbis decoder — and the
///           result says so, naming the codec.
/// MP3 as a target is deliberately NOT faked: iOS has no MP3 encoder,
/// so a request for MP3 comes back as a tool result saying so and
/// naming M4A as the available alternative — never a silent swap to
/// a different format than the one that was asked for.
///
/// Every outcome — converted, already in that format, unsupported
/// pair, not found, ambiguous name, failed export — comes back as a
/// tool result the model can react to; this class never throws and
/// never fails the chat turn.
///
/// Result dictionaries handed to the completion:
///   success: @{ @"kind": @"converted", @"text": <framed result>,
///               @"displayLine": <one line for the visible chat>,
///               @"isImage": @YES/@NO, and for images also
///               @"data", @"fileName", @"extension", @"byteSize" }
///   other:   @{ @"kind": @"text", @"text": <framed result> }
/// The image payload is returned raw so the caller can run it
/// through EZImageAttachmentPreparer, exactly like read_local_file.
@interface EZFileConvertTools : NSObject

/// Runs the request (a validated convert_file_request dictionary
/// from ez-chat: name + target_format) on a background queue and
/// calls completion on the main queue with a result dictionary as
/// described above.
+ (void)executeRequest:(NSDictionary *)request
            completion:(void (^)(NSDictionary *result))completion;

/// Saves a finished video into the in-app gallery and Photos. The
/// gallery copy is written first (streamed, never loaded whole), then
/// Photos add-only authorization is requested and the same file is
/// added as a video asset. Completion (main queue) receives the
/// gallery path when that copy landed and an error describing any
/// part that did not — a Photos denial still reports the gallery
/// path, and a gallery failure with a Photos success reports
/// EZMediaSavePhotosOnlyErrorCode, so the caller can say exactly what
/// saved where. A source already inside the gallery directory is not
/// copied again; its own path is the gallery path.
+ (void)saveVideoToGalleryAndPhotosAtURL:(NSURL *)videoURL
                              completion:(void (^)(NSString * _Nullable galleryPath,
                                                   NSError * _Nullable error))completion;

/// Lays a sound under a video (original audio kept, sound looped at
/// bed level with a two-second fade) and exports MP4. Completion on
/// the main queue with the output URL or an error.
+ (void)addSoundAtURL:(NSURL *)soundURL
          toVideoAtURL:(NSURL *)videoURL
            completion:(void (^)(NSURL * _Nullable outputURL,
                                 NSError * _Nullable error))completion;

/// Converts an animated GIF to an MP4 video, preserving every frame
/// and its delay (one loop, exactly the GIF's duration). Completion
/// on the main queue with the output URL or an error. The format is
/// explicit: the result is always .mp4, never a renamed GIF.
+ (void)convertGIFToVideoAtURL:(NSURL *)gifURL
                    completion:(void (^)(NSURL * _Nullable outputURL,
                                         NSError * _Nullable error))completion;

/// GIF + sound: converts the GIF to video first, then lays the sound
/// under it. Completion on the main queue.
+ (void)addSoundAtURL:(NSURL *)soundURL
           toGIFAtURL:(NSURL *)gifURL
           completion:(void (^)(NSURL * _Nullable outputURL,
                                NSError * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
