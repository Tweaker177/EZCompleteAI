#import "EZDubbingAudioPreparer.h"
#import "EZTheme.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

static NSString * const EZDubbingAudioErrorDomain = @"EZDubbingAudioPreparer";
static const uint32_t EZDubbingSampleRate = 16000;
static const uint64_t EZDubbingMaximumPCMBytes = 16000ULL * 2ULL * 600ULL;

static NSError *EZDubbingAudioError(NSString *message, NSError *underlying) {
    NSMutableDictionary *info = [@{NSLocalizedDescriptionKey: message} mutableCopy];
    if (underlying) info[NSUnderlyingErrorKey] = underlying;
    return [NSError errorWithDomain:EZDubbingAudioErrorDomain code:1 userInfo:info];
}

static void EZDubbingPut16(uint8_t *bytes, NSUInteger offset, uint16_t value) {
    bytes[offset] = (uint8_t)value;
    bytes[offset + 1] = (uint8_t)(value >> 8);
}

static void EZDubbingPut32(uint8_t *bytes, NSUInteger offset, uint32_t value) {
    bytes[offset] = (uint8_t)value;
    bytes[offset + 1] = (uint8_t)(value >> 8);
    bytes[offset + 2] = (uint8_t)(value >> 16);
    bytes[offset + 3] = (uint8_t)(value >> 24);
}

static NSData *EZDubbingWAVHeader(uint32_t pcmLength) {
    uint8_t bytes[44] = {0};
    memcpy(bytes, "RIFF", 4);
    EZDubbingPut32(bytes, 4, pcmLength + 36);
    memcpy(bytes + 8, "WAVEfmt ", 8);
    EZDubbingPut32(bytes, 16, 16);
    EZDubbingPut16(bytes, 20, 1);
    EZDubbingPut16(bytes, 22, 1);
    EZDubbingPut32(bytes, 24, EZDubbingSampleRate);
    EZDubbingPut32(bytes, 28, EZDubbingSampleRate * 2);
    EZDubbingPut16(bytes, 32, 2);
    EZDubbingPut16(bytes, 34, 16);
    memcpy(bytes + 36, "data", 4);
    EZDubbingPut32(bytes, 40, pcmLength);
    return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}

@implementation EZDubbingAudioPreparer

+ (void)prepareURL:(NSURL *)sourceURL completion:(void (^)(NSURL *, NSTimeInterval, NSError *))completion {
    if (!completion) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *destination = nil;
        NSError *failure = nil;
        NSTimeInterval seconds = 0;
        BOOL scoped = [sourceURL startAccessingSecurityScopedResource];
        @try {
            if (!sourceURL.isFileURL) {
                failure = EZDubbingAudioError(@"Choose a local audio or video file.", nil);
            } else {
                AVURLAsset *asset = [AVURLAsset URLAssetWithURL:sourceURL options:nil];
                AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
                if (!track) {
                    failure = EZDubbingAudioError(@"The selected file has no readable audio track.", nil);
                } else {
                    NSError *readerError = nil;
                    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&readerError];
                    NSDictionary *settings = @{
                        AVFormatIDKey: @(kAudioFormatLinearPCM),
                        AVSampleRateKey: @(EZDubbingSampleRate),
                        AVNumberOfChannelsKey: @1,
                        AVLinearPCMBitDepthKey: @16,
                        AVLinearPCMIsFloatKey: @NO,
                        AVLinearPCMIsBigEndianKey: @NO,
                        AVLinearPCMIsNonInterleaved: @NO,
                    };
                    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:settings];
                    output.alwaysCopiesSampleData = NO;
                    if (!reader || ![reader canAddOutput:output]) {
                        failure = EZDubbingAudioError(@"The audio could not be converted.", readerError);
                    } else {
                        [reader addOutput:output];
                        destination = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
                            [NSString stringWithFormat:@"ez-dubbing-%@.wav", NSUUID.UUID.UUIDString]]];
                        if (![[NSFileManager defaultManager] createFileAtPath:destination.path contents:nil attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication}]) {
                            failure = EZDubbingAudioError(@"Could not create a temporary audio file.", nil);
                        } else {
                            NSFileHandle *file = [NSFileHandle fileHandleForWritingAtPath:destination.path];
                            if (!file) {
                                failure = EZDubbingAudioError(@"Could not open the temporary audio file.", nil);
                            } else {
                                @try {
                                    [file writeData:EZDubbingWAVHeader(0)];
                                    if (![reader startReading]) {
                                        failure = EZDubbingAudioError(@"Could not read the selected audio.", reader.error);
                                    } else {
                                        uint64_t length = 0;
                                        while (!failure) {
                                            CMSampleBufferRef sample = [output copyNextSampleBuffer];
                                            if (!sample) break;
                                            CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
                                            size_t count = block ? CMBlockBufferGetDataLength(block) : 0;
                                            if (!block || count == 0 || count % 2 != 0) {
                                                failure = EZDubbingAudioError(@"The audio contains an unsupported sample buffer.", nil);
                                            } else if (count > EZDubbingMaximumPCMBytes - length) {
                                                failure = EZDubbingAudioError(@"Dubbing audio must be 10 minutes or shorter.", nil);
                                            } else {
                                                NSMutableData *chunk = [NSMutableData dataWithLength:count];
                                                OSStatus status = CMBlockBufferCopyDataBytes(block, 0, count, chunk.mutableBytes);
                                                if (status != noErr) {
                                                    failure = EZDubbingAudioError(@"Could not read the converted audio.", nil);
                                                } else {
                                                    [file writeData:chunk];
                                                    length += count;
                                                }
                                            }
                                            CFRelease(sample);
                                        }
                                        if (!failure && reader.status != AVAssetReaderStatusCompleted) {
                                            failure = EZDubbingAudioError(@"The audio conversion did not finish.", reader.error);
                                        }
                                        if (!failure && length == 0) {
                                            failure = EZDubbingAudioError(@"The selected file contains no audio samples.", nil);
                                        }
                                        if (!failure) {
                                            [file seekToFileOffset:0];
                                            [file writeData:EZDubbingWAVHeader((uint32_t)length)];
                                            seconds = (NSTimeInterval)length / (EZDubbingSampleRate * 2.0);
                                        }
                                    }
                                } @finally {
                                    [reader cancelReading];
                                    [file closeFile];
                                }
                            }
                        }
                    }
                }
            }
        } @catch (NSException *exception) {
            failure = EZDubbingAudioError(@"Could not prepare the audio file.", nil);
        } @finally {
            if (scoped) [sourceURL stopAccessingSecurityScopedResource];
        }
        if (failure && destination) {
            [[NSFileManager defaultManager] removeItemAtURL:destination error:nil];
            destination = nil;
        }
        NSURL *result = destination;
        NSError *resultError = failure;
        NSTimeInterval resultDuration = seconds;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(result, resultDuration, resultError); });
    });
}

+ (void)compressVideoURL:(NSURL *)sourceURL targetBytes:(uint64_t)targetBytes completion:(void (^)(NSURL *, NSError *))completion {
    if (!completion) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:sourceURL options:nil];
        AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        NSTimeInterval duration = CMTimeGetSeconds(asset.duration);
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:sourceURL.path error:nil];
        uint64_t originalBytes = [attrs[NSFileSize] unsignedLongLongValue];
        if (!track || !(duration > 0) || originalBytes == 0) {
            NSError *failure = EZDubbingAudioError(@"The video could not be read for compression.", nil);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, failure); });
            return;
        }
        // Quality-first ladder: highest preset whose typical bitrate fits
        // the ceiling for this duration, never upscaling past the source.
        // Output size is verified after export; overshoot steps down.
        CGSize natural = track.naturalSize;
        CGFloat sourceLongEdge = MAX(fabs(natural.width), fabs(natural.height));
        double ceilingBps = (double)targetBytes * 8.0 / duration;
        NSArray *ladder = @[
            @[AVAssetExportPreset1280x720, @5000000, @1280],
            @[AVAssetExportPreset960x540, @2800000, @960],
            @[AVAssetExportPreset640x480, @1200000, @640],
            @[AVAssetExportPresetLowQuality, @400000, @480],
        ];
        NSInteger start = (NSInteger)ladder.count - 1;
        for (NSInteger i = 0; i < (NSInteger)ladder.count; i++) {
            double presetBps = [ladder[i][1] doubleValue];
            CGFloat presetEdge = [ladder[i][2] doubleValue];
            if (presetBps <= ceilingBps * 1.15 && presetEdge <= sourceLongEdge * 1.05) { start = i; break; }
            if (i == (NSInteger)ladder.count - 1) start = i;
        }
        // If even the top fitting preset is above the source size, start at
        // the largest preset that does not upscale.
        if ([ladder[start][2] doubleValue] > sourceLongEdge * 1.05) {
            for (NSInteger i = start; i < (NSInteger)ladder.count; i++) {
                if ([ladder[i][2] doubleValue] <= sourceLongEdge * 1.05) { start = i; break; }
                start = i;
            }
        }
        [self exportVideoAsset:asset ladder:ladder index:start targetBytes:targetBytes originalBytes:originalBytes completion:completion];
    });
}

+ (void)exportVideoAsset:(AVURLAsset *)asset ladder:(NSArray *)ladder index:(NSInteger)index targetBytes:(uint64_t)targetBytes originalBytes:(uint64_t)originalBytes completion:(void (^)(NSURL *, NSError *))completion {
    NSURL *destination = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ez-dub-compressed-%@.mp4", NSUUID.UUID.UUIDString]]];
    AVAssetExportSession *export = [[AVAssetExportSession alloc] initWithAsset:asset presetName:ladder[index][0]];
    if (!export) {
        if (index + 1 < (NSInteger)ladder.count) {
            [self exportVideoAsset:asset ladder:ladder index:index + 1 targetBytes:targetBytes originalBytes:originalBytes completion:completion];
        } else {
            NSError *failure = EZDubbingAudioError(@"The video could not be compressed.", nil);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, failure); });
        }
        return;
    }
    export.outputURL = destination;
    export.outputFileType = AVFileTypeMPEG4;
    export.shouldOptimizeForNetworkUse = YES;
    [export exportAsynchronouslyWithCompletionHandler:^{
        if (export.status != AVAssetExportSessionStatusCompleted) {
            [[NSFileManager defaultManager] removeItemAtURL:destination error:nil];
            if (index + 1 < (NSInteger)ladder.count) {
                [self exportVideoAsset:asset ladder:ladder index:index + 1 targetBytes:targetBytes originalBytes:originalBytes completion:completion];
            } else {
                NSError *failure = EZDubbingAudioError(@"The video compression did not finish.", export.error);
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, failure); });
            }
            return;
        }
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:destination.path error:nil];
        uint64_t outputBytes = [attrs[NSFileSize] unsignedLongLongValue];
        if (outputBytes > targetBytes && index + 1 < (NSInteger)ladder.count) {
            [[NSFileManager defaultManager] removeItemAtURL:destination error:nil];
            [self exportVideoAsset:asset ladder:ladder index:index + 1 targetBytes:targetBytes originalBytes:originalBytes completion:completion];
            return;
        }
        // Keep the original when compression bought nothing meaningful:
        // under 10% saved on a file already under the ceiling, or an
        // output no smaller than the source at any size (a small-frame
        // source can re-encode larger) — re-encoding only loses quality.
        // The caller size-checks the file it ends up with either way.
        BOOL negligible = outputBytes >= (uint64_t)(originalBytes * 0.9);
        if ((negligible && originalBytes <= targetBytes) || outputBytes >= originalBytes) {
            [[NSFileManager defaultManager] removeItemAtURL:destination error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, nil); });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(destination, nil); });
    }];
}


+ (void)muxVideoURL:(NSURL *)videoURL withAudioURL:(NSURL *)audioURL completion:(void (^)(NSURL *, NSError *))completion {
    [self muxVideoURL:videoURL withAudioURL:audioURL
     watermarkEnabled:YES completion:completion];
}

+ (void)muxVideoURL:(NSURL *)videoURL
     withAudioURL:(NSURL *)audioURL
 watermarkEnabled:(BOOL)watermarkEnabled
       completion:(void (^)(NSURL *, NSError *))completion {
    if (!completion) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AVURLAsset *videoAsset = [AVURLAsset URLAssetWithURL:videoURL options:nil];
        AVURLAsset *audioAsset = [AVURLAsset URLAssetWithURL:audioURL options:nil];
        AVAssetTrack *videoTrack = [videoAsset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        AVAssetTrack *audioTrack = [audioAsset tracksWithMediaType:AVMediaTypeAudio].firstObject;
        if (!videoTrack || !audioTrack) {
            NSError *failure = EZDubbingAudioError(@"The video or dubbed audio track could not be read.", nil);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, failure); });
            return;
        }
        AVMutableComposition *composition = [AVMutableComposition composition];
        AVMutableCompositionTrack *compositionVideo = [composition addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
        AVMutableCompositionTrack *compositionAudio = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        NSError *insertError = nil;
        CMTime videoDuration = videoAsset.duration;
        CMTime audioDuration = audioAsset.duration;
        CMTime audioRange = CMTimeCompare(audioDuration, videoDuration) < 0 ? audioDuration : videoDuration;
        BOOL ok = compositionVideo && compositionAudio &&
            [compositionVideo insertTimeRange:CMTimeRangeMake(kCMTimeZero, videoDuration) ofTrack:videoTrack atTime:kCMTimeZero error:&insertError] &&
            [compositionAudio insertTimeRange:CMTimeRangeMake(kCMTimeZero, audioRange) ofTrack:audioTrack atTime:kCMTimeZero error:&insertError];
        if (!ok) {
            NSError *failure = EZDubbingAudioError(@"The dubbed video could not be assembled.", insertError);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, failure); });
            return;
        }
        compositionVideo.preferredTransform = videoTrack.preferredTransform;
        // Watermark the dubbed output bottom-right: "EZ" gold,
        // "CompleteAI" white, matching the win-clip branding. The
        // original source file is never touched.
        CGSize naturalSize = videoTrack.naturalSize;
        CGRect transformed = CGRectApplyAffineTransform(CGRectMake(0, 0, naturalSize.width, naturalSize.height),
                                                        videoTrack.preferredTransform);
        // H.264 export wants even dimensions; an odd-sized source
        // would fail the whole rebuild (and lose the watermark).
        CGSize renderSize = CGSizeMake(floor(fabs(transformed.size.width) / 2.0) * 2.0,
                                       floor(fabs(transformed.size.height) / 2.0) * 2.0);
        AVMutableVideoComposition *videoComposition = nil;
        if (renderSize.width > 0 && renderSize.height > 0) {
            videoComposition = [AVMutableVideoComposition videoComposition];
            videoComposition.renderSize = renderSize;
            float frameRate = videoTrack.nominalFrameRate;
            videoComposition.frameDuration = CMTimeMake(1, frameRate > 0 ? (int32_t)lroundf(frameRate) : 30);
            AVMutableVideoCompositionInstruction *instruction = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
            instruction.timeRange = CMTimeRangeMake(kCMTimeZero, videoDuration);
            AVMutableVideoCompositionLayerInstruction *layerInstruction =
                [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:compositionVideo];
            [layerInstruction setTransform:videoTrack.preferredTransform atTime:kCMTimeZero];
            instruction.layerInstructions = @[layerInstruction];
            videoComposition.instructions = @[instruction];

            CGFloat fontSize = MAX(13.0, renderSize.width * 0.040);
            UIFont *font = [UIFont fontWithName:@"AvenirNext-DemiBoldItalic" size:fontSize]
                ?: [UIFont boldSystemFontOfSize:fontSize];
            NSMutableAttributedString *brand = [[NSMutableAttributedString alloc]
                initWithString:@"EZCompleteAI"
                    attributes:@{NSFontAttributeName: font,
                                 NSForegroundColorAttributeName: [UIColor whiteColor],
                                 NSKernAttributeName: @(0.8)}];
            [brand addAttribute:NSForegroundColorAttributeName value:[EZTheme goldColor] range:NSMakeRange(0, 2)];
            CGSize brandSize = brand.size;
            CGFloat margin = MAX(10.0, renderSize.width * 0.03);
            // Italic glyphs lean past the measured advance; extra right
            // room keeps the "AI" off the edge (same fix as win clips).
            CGFloat rightMargin = margin + brandSize.height * 0.35;
            CGFloat padX = fontSize * 0.45;
            CGFloat padY = fontSize * 0.28;

            CALayer *parentLayer = [CALayer layer];
            parentLayer.frame = CGRectMake(0, 0, renderSize.width, renderSize.height);
            CALayer *videoLayer = [CALayer layer];
            videoLayer.frame = parentLayer.frame;
            [parentLayer addSublayer:videoLayer];

            // Animation-tool layers use a bottom-left origin, so a small
            // y is the bottom of the frame.
            CALayer *backing = [CALayer layer];
            backing.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35].CGColor;
            backing.cornerRadius = fontSize * 0.35;
            backing.frame = CGRectMake(renderSize.width - brandSize.width - rightMargin - padX,
                                       margin * 0.55 - padY,
                                       brandSize.width + padX * 2,
                                       brandSize.height + padY * 2);
            // This item's own switch decided: removal was checked
            // for this dub only, never a global preference.
            if (watermarkEnabled) [parentLayer addSublayer:backing];

            CATextLayer *textLayer = [CATextLayer layer];
            textLayer.string = brand;
            textLayer.alignmentMode = kCAAlignmentLeft;
            textLayer.contentsScale = 2.0;
            textLayer.shadowColor = [UIColor blackColor].CGColor;
            textLayer.shadowOpacity = 0.6;
            textLayer.shadowRadius = 2.0;
            textLayer.shadowOffset = CGSizeMake(0, -1);
            textLayer.frame = CGRectMake(renderSize.width - brandSize.width - rightMargin,
                                          margin * 0.55,
                                          brandSize.width + brandSize.height * 0.35,
                                          brandSize.height);
            if (watermarkEnabled) [parentLayer addSublayer:textLayer];

            videoComposition.animationTool =
                [AVVideoCompositionCoreAnimationTool videoCompositionCoreAnimationToolWithPostProcessingAsVideoLayer:videoLayer
                                                                                                              inLayer:parentLayer];
        }
        NSURL *destination = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"ez-dubbed-%@.mp4", NSUUID.UUID.UUIDString]]];
        AVAssetExportSession *export = [[AVAssetExportSession alloc] initWithAsset:composition presetName:AVAssetExportPresetHighestQuality];
        if (!export) {
            // initWithAsset:presetName: returns nil when the preset is not
            // compatible with the composition; messaging nil below would
            // never call the completion, leaving the caller stuck busy.
            NSError *failure = EZDubbingAudioError(@"The dubbed video could not be exported.", nil);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, failure); });
            return;
        }
        export.outputURL = destination;
        export.outputFileType = AVFileTypeMPEG4;
        export.shouldOptimizeForNetworkUse = YES;
        if (videoComposition) export.videoComposition = videoComposition;
        [export exportAsynchronouslyWithCompletionHandler:^{
            NSError *failure = nil;
            if (export.status != AVAssetExportSessionStatusCompleted) {
                failure = EZDubbingAudioError(@"The dubbed video export did not finish.", export.error);
                [[NSFileManager defaultManager] removeItemAtURL:destination error:nil];
            }
            NSURL *result = failure ? nil : destination;
            NSError *resultError = failure;
            dispatch_async(dispatch_get_main_queue(), ^{ completion(result, resultError); });
        }];
    });
}
@end
