#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString * const EZWebMConverterErrorDomain;
/// userInfo key carrying the Matroska CodecID (for example
/// @"A_VORBIS") when conversion fails with
/// EZWebMConverterErrorUnsupportedCodec.
extern NSString * const EZWebMConverterCodecIDKey;
/// userInfo key carrying a short technical diagnostic (stage,
/// codec, packet index, OSStatus) for decode/write failures, so
/// the UI can show why a conversion failed instead of a generic
/// message. The same text is in the localized description.
extern NSString * const EZWebMConverterDiagnosticKey;

typedef NS_ENUM(NSInteger, EZWebMConverterError) {
    EZWebMConverterErrorNotWebM = 1,
    EZWebMConverterErrorNoAudioTrack,
    EZWebMConverterErrorUnsupportedCodec,
    EZWebMConverterErrorDecodeFailed,
    EZWebMConverterErrorCancelled,
    EZWebMConverterErrorWriteFailed,
};

/// On-device WebM audio conversion.
///
/// AVFoundation cannot open WebM at all: there is no Matroska/WebM
/// demuxer in AVURLAsset, so an AVAssetExportSession route does not
/// exist for these files. This converter therefore demuxes the
/// EBML container itself (tracks, clusters, SimpleBlock/BlockGroup,
/// Xiph/EBML/fixed lacing) and hands the audio packets to the
/// system decoder.
///
/// Exact codec feasibility on iOS, with no bundled ffmpeg:
///   - Opus audio (CodecID A_OPUS, the common WebM audio codec):
///     supported. CoreAudio ships an Opus decoder
///     (kAudioFormatOpus, decoding since iOS 11) and it accepts raw
///     Opus packets through AudioConverter, mono or stereo. The
///     decoded PCM is encoded as AAC in an M4A file with
///     AVAssetWriter.
///   - Vorbis audio (A_VORBIS, older WebM files): NOT supported.
///     iOS has no Vorbis decoder in any framework, and the app
///     bundles no libvorbis/ffmpeg. Conversion reports
///     EZWebMConverterErrorUnsupportedCodec naming the codec
///     instead of producing a silent or wrong file.
///   - MP3 output: NOT available. iOS has no MP3 encoder and the
///     app bundles none (no LAME), so M4A is the target, exactly
///     as the chat convert_file tool already reports. Adding MP3
///     or Vorbis would mean bundling a codec library, which is a
///     size/licensing decision, not a code path that exists today.
///   - Video tracks (VP8/VP9/AV1) are ignored: this extracts and
///     converts the audio track only.
///
/// There is deliberately no file-size or duration cap: the source
/// is memory-mapped, packets are decoded and written streaming,
/// and only a one-second PCM delay line (for end-padding trim) is
/// held in memory.
@interface EZWebMConverter : NSObject

/// Converts the Opus audio track of the WebM file at sourceURL to
/// an AAC M4A file at outputURL, synchronously on the caller's
/// queue (call from a background queue). progress, when given, is
/// called on that same queue with a 0...1 fraction; shouldCancel
/// is polled per packet and during writer waits, and a cancelled
/// conversion deletes the partial output. On failure the partial
/// output is removed and error describes why.
+ (BOOL)convertWebMAtURL:(NSURL *)sourceURL
              toM4AAtURL:(NSURL *)outputURL
                progress:(void (^ _Nullable)(double fraction))progress
            shouldCancel:(BOOL (^ _Nullable)(void))shouldCancel
                   error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
