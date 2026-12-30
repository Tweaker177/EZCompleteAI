#import "EZFileConvertTools.h"
#import "EZLocalFileTools.h"
#import "EZWebMConverter.h"
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Photos/Photos.h>
#import <CoreVideo/CoreVideo.h>
#import "helpers.h"

NSInteger const EZMediaSavePhotosOnlyErrorCode = -11;

@implementation EZFileConvertTools

#pragma mark - entry point

+ (void)executeRequest:(NSDictionary *)request
            completion:(void (^)(NSDictionary *result))completion {
    if (!completion) return;
    NSDictionary *safeRequest = [request isKindOfClass:[NSDictionary class]] ? request : @{};
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *result = [self runConvert:safeRequest];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(result); });
    });
}

#pragma mark - framing helpers

+ (NSDictionary *)textResult:(NSString *)header body:(NSString *)body {
    return @{ @"kind": @"text",
              @"text": [NSString stringWithFormat:
                  @"[File conversion result — convert_file: %@]\n%@\n[End of file conversion result]",
                  header, body] };
}

+ (NSString *)sizeString:(unsigned long long)bytes {
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes
                                          countStyle:NSByteCountFormatterCountStyleFile];
}

/// The output lives next to the source, under the source's name with
/// the new extension; a collision appends a number ("song 2.m4a"),
/// matching how the app names saved files everywhere else.
+ (NSString *)uniqueOutputPathForSourcePath:(NSString *)sourcePath targetExtension:(NSString *)targetExtension {
    NSString *directory = [sourcePath stringByDeletingLastPathComponent];
    NSString *base = [[sourcePath lastPathComponent] stringByDeletingPathExtension];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *candidate = [directory stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.%@", base, targetExtension]];
    NSUInteger suffix = 2;
    while ([fm fileExistsAtPath:candidate]) {
        candidate = [directory stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@ %lu.%@", base, (unsigned long)suffix++, targetExtension]];
    }
    return candidate;
}

+ (NSString *)displayPathForOutputPath:(NSString *)outputPath sourceDisplay:(NSString *)sourceDisplay {
    NSString *folder = [sourceDisplay stringByDeletingLastPathComponent];
    NSString *name = [outputPath lastPathComponent];
    return folder.length ? [folder stringByAppendingPathComponent:name] : name;
}

#pragma mark - conversion

+ (NSDictionary *)runConvert:(NSDictionary *)request {
    NSString *name = [request[@"name"] isKindOfClass:[NSString class]]
        ? [request[@"name"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] : @"";
    NSString *target = [request[@"target_format"] isKindOfClass:[NSString class]]
        ? [[request[@"target_format"] lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] : @"";
    if ([target isEqualToString:@"jpeg"]) target = @"jpg";
    NSString *header = [NSString stringWithFormat:@"%@ → %@",
        name.length ? name : @"(no file)", target.length ? [target uppercaseString] : @"(no format)"];
    if (!name.length) {
        return [self textResult:@"error" body:@"No file name was given, so nothing was converted. Use list_local_files to see what is available."];
    }
    if (!target.length) {
        return [self textResult:@"error" body:@"No target format was given, so nothing was converted. Supported targets are PNG, JPG, M4A and MP3 (with the MP3 limit described in the tool instructions)."];
    }

    NSDictionary *located = [EZLocalFileTools locateFileForName:name];
    if (located[@"problem"]) {
        return [self textResult:@"error" body:located[@"problem"]];
    }
    NSString *sourcePath = located[@"path"];
    NSString *sourceDisplay = located[@"display"];
    unsigned long long sourceBytes = [located[@"byteSize"] unsignedLongLongValue];
    NSString *sourceExtension = [[sourcePath pathExtension] lowercaseString];
    if ([sourceExtension isEqualToString:@"jpeg"]) sourceExtension = @"jpg";

    if ([sourceExtension isEqualToString:target]) {
        return [self textResult:header body:[NSString stringWithFormat:
            @"\"%@\" is already in %@ format, so no conversion was needed and no copy was made.",
            sourceDisplay, [target uppercaseString]]];
    }

    NSSet<NSString *> *imageSources = [NSSet setWithArray:@[@"png", @"jpg", @"heic", @"heif", @"gif"]];
    NSSet<NSString *> *imageTargets = [NSSet setWithArray:@[@"png", @"jpg"]];
    NSSet<NSString *> *audioSources = [NSSet setWithArray:@[@"mp4", @"mov", @"m4a", @"wav", @"mp3", @"aac", @"caf", @"aif", @"aiff"]];

    if ([imageTargets containsObject:target] && [imageSources containsObject:sourceExtension]) {
        return [self convertImageAtPath:sourcePath
                            sourceDisplay:sourceDisplay
                            sourceBytes:sourceBytes
                          sourceExtension:sourceExtension
                                   target:target
                                   header:header];
    }

    if ([target isEqualToString:@"mp3"]) {
        // iOS has no MP3 encoder and the app bundles none, so this is
        // reported honestly instead of silently producing a different
        // format than the one that was asked for.
        return [self textResult:header body:[NSString stringWithFormat:
            @"\"%@\" could not be converted to MP3: the app cannot encode MP3 on this device (iOS has no built-in MP3 encoder), and no file was created. It can be converted to M4A instead, which plays in the same places MP3 does — ask for M4A if that works.",
            sourceDisplay]];
    }

    if ([target isEqualToString:@"m4a"] && [sourceExtension isEqualToString:@"webm"]) {
        return [self convertWebMToM4AAtPath:sourcePath
                              sourceDisplay:sourceDisplay
                                sourceBytes:sourceBytes
                                     header:header];
    }

    if ([target isEqualToString:@"m4a"] && [audioSources containsObject:sourceExtension]) {
        return [self exportAudioToM4AAtPath:sourcePath
                              sourceDisplay:sourceDisplay
                                sourceBytes:sourceBytes
                            sourceExtension:sourceExtension
                                     header:header];
    }

    return [self textResult:header body:[NSString stringWithFormat:
        @"Converting %@ to %@ is not supported. Supported conversions: PNG, JPG, HEIC or GIF images to PNG or JPG; MP4, MOV, M4A, WAV, MP3, AAC or CAF audio (or a video's audio track) to M4A; WebM with Opus audio to M4A. MP3 output is not available on-device.",
        [sourceExtension uppercaseString], [target uppercaseString]]];
}

+ (NSDictionary *)successResultForSourceDisplay:(NSString *)sourceDisplay
                                sourceExtension:(NSString *)sourceExtension
                                    sourceBytes:(unsigned long long)sourceBytes
                                  outputDisplay:(NSString *)outputDisplay
                                         target:(NSString *)target
                                     outputPath:(NSString *)outputPath
                                       imageData:(NSData *)imageData {
    unsigned long long outputBytes = [[[NSFileManager defaultManager]
        attributesOfItemAtPath:outputPath error:nil][NSFileSize] unsignedLongLongValue];
    NSMutableString *body = [NSMutableString stringWithFormat:
        @"Converted \"%@\" (%@, %@) to \"%@\" (%@, %@). The new file was saved next to the original in the same folder and shown to the user in this chat; the original file was not changed.",
        sourceDisplay, [sourceExtension uppercaseString], [self sizeString:sourceBytes],
        outputDisplay, [target uppercaseString], [self sizeString:outputBytes]];
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"kind"] = @"converted";
    result[@"isImage"] = imageData ? @YES : @NO;
    result[@"displayLine"] = [NSString stringWithFormat:
        @"Converted \"%@\" to \"%@\" — saved in %@",
        [sourceDisplay lastPathComponent], [outputDisplay lastPathComponent],
        [outputDisplay stringByDeletingLastPathComponent].length
            ? [outputDisplay stringByDeletingLastPathComponent] : @"the same folder"];
    if (imageData) {
        [body appendString:@" The converted image is attached as image context."];
        result[@"data"] = imageData;
        result[@"fileName"] = [outputDisplay lastPathComponent];
        result[@"extension"] = target;
        result[@"byteSize"] = @(outputBytes);
    }
    result[@"text"] = [NSString stringWithFormat:
        @"[File conversion result — convert_file]\n%@\n[End of file conversion result]", body];
    return [result copy];
}

+ (NSDictionary *)convertImageAtPath:(NSString *)sourcePath
                       sourceDisplay:(NSString *)sourceDisplay
                         sourceBytes:(unsigned long long)sourceBytes
                     sourceExtension:(NSString *)sourceExtension
                              target:(NSString *)target
                              header:(NSString *)header {
    NSData *input = [NSData dataWithContentsOfFile:sourcePath];
    CGImageSourceRef source = input.length ? CGImageSourceCreateWithData((__bridge CFDataRef)input, NULL) : NULL;
    if (!source || CGImageSourceGetCount(source) == 0) {
        if (source) CFRelease(source);
        return [self textResult:header body:[NSString stringWithFormat:
            @"\"%@\" could not be read as an image, so it was not converted.", sourceDisplay]];
    }
    NSString *outputPath = [self uniqueOutputPathForSourcePath:sourcePath targetExtension:target];
    NSString *typeIdentifier = [target isEqualToString:@"png"] ? UTTypePNG.identifier : UTTypeJPEG.identifier;
    NSMutableData *output = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)output, (__bridge CFStringRef)typeIdentifier, 1, NULL);
    NSDictionary *options = [target isEqualToString:@"jpg"]
        ? @{ (id)kCGImageDestinationLossyCompressionQuality: @0.9 } : @{};
    BOOL written = NO;
    if (destination) {
        CGImageDestinationAddImageFromSource(destination, source, 0, (__bridge CFDictionaryRef)options);
        written = CGImageDestinationFinalize(destination);
        CFRelease(destination);
    }
    CFRelease(source);
    NSError *writeError = nil;
    if (written) written = [output writeToFile:outputPath options:NSDataWritingAtomic error:&writeError];
    if (!written) {
        return [self textResult:header body:[NSString stringWithFormat:
            @"\"%@\" could not be converted to %@: %@ No file was created.",
            sourceDisplay, [target uppercaseString],
            writeError.localizedDescription ?: @"the image encoder failed."]];
    }
    return [self successResultForSourceDisplay:sourceDisplay
                               sourceExtension:sourceExtension
                                   sourceBytes:sourceBytes
                                 outputDisplay:[self displayPathForOutputPath:outputPath sourceDisplay:sourceDisplay]
                                        target:target
                                    outputPath:outputPath
                                     imageData:output];
}

+ (NSDictionary *)exportAudioToM4AAtPath:(NSString *)sourcePath
                           sourceDisplay:(NSString *)sourceDisplay
                             sourceBytes:(unsigned long long)sourceBytes
                         sourceExtension:(NSString *)sourceExtension
                                  header:(NSString *)header {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:sourcePath] options:nil];
    if (![asset tracksWithMediaType:AVMediaTypeAudio].count) {
        return [self textResult:header body:[NSString stringWithFormat:
            @"\"%@\" has no audio track, so there is nothing to convert to M4A.", sourceDisplay]];
    }
    NSString *outputPath = [self uniqueOutputPathForSourcePath:sourcePath targetExtension:@"m4a"];
    AVAssetExportSession *session = [[AVAssetExportSession alloc] initWithAsset:asset
                                                                     presetName:AVAssetExportPresetAppleM4A];
    if (!session) {
        return [self textResult:header body:[NSString stringWithFormat:
            @"\"%@\" could not be converted on this device. No file was created.", sourceDisplay]];
    }
    session.outputURL = [NSURL fileURLWithPath:outputPath];
    session.outputFileType = AVFileTypeAppleM4A;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [session exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (session.status != AVAssetExportSessionStatusCompleted) {
        [[NSFileManager defaultManager] removeItemAtPath:outputPath error:nil];
        return [self textResult:header body:[NSString stringWithFormat:
            @"\"%@\" could not be converted to M4A: %@ No file was created.",
            sourceDisplay, session.error.localizedDescription ?: @"the export failed."]];
    }
    return [self successResultForSourceDisplay:sourceDisplay
                               sourceExtension:sourceExtension
                                   sourceBytes:sourceBytes
                                 outputDisplay:[self displayPathForOutputPath:outputPath sourceDisplay:sourceDisplay]
                                        target:@"m4a"
                                    outputPath:outputPath
                                     imageData:nil];
}

// WebM cannot go through AVAssetExportSession (AVFoundation has no
// WebM demuxer), so EZWebMConverter demuxes it and decodes the Opus
// audio with the system decoder. Vorbis WebM comes back as an
// honest unsupported-codec result naming the codec.
+ (NSDictionary *)convertWebMToM4AAtPath:(NSString *)sourcePath
                           sourceDisplay:(NSString *)sourceDisplay
                             sourceBytes:(unsigned long long)sourceBytes
                                  header:(NSString *)header {
    NSString *outputPath = [self uniqueOutputPathForSourcePath:sourcePath targetExtension:@"m4a"];
    NSError *error = nil;
    BOOL ok = [EZWebMConverter convertWebMAtURL:[NSURL fileURLWithPath:sourcePath]
                                     toM4AAtURL:[NSURL fileURLWithPath:outputPath]
                                       progress:nil
                                   shouldCancel:nil
                                          error:&error];
    if (!ok) {
        return [self textResult:header body:[NSString stringWithFormat:
            @"\"%@\" could not be converted to M4A: %@ No file was created.",
            sourceDisplay,
            error.localizedDescription ?: @"the conversion failed."]];
    }
    return [self successResultForSourceDisplay:sourceDisplay
                               sourceExtension:@"webm"
                                   sourceBytes:sourceBytes
                                 outputDisplay:[self displayPathForOutputPath:outputPath sourceDisplay:sourceDisplay]
                                        target:@"m4a"
                                    outputPath:outputPath
                                     imageData:nil];
}

#pragma mark - Video / GIF / sound helpers

+ (NSError *)mediaError:(NSInteger)code message:(NSString *)message {
    return [NSError errorWithDomain:@"EZMediaTools" code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

+ (NSURL *)temporaryMediaURLWithPrefix:(NSString *)prefix extension:(NSString *)extension {
    NSString *name = [NSString stringWithFormat:@"%@-%@.%@", prefix,
                      NSUUID.UUID.UUIDString, extension];
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
}

+ (void)saveVideoToGalleryAndPhotosAtURL:(NSURL *)videoURL
                              completion:(void (^)(NSString * _Nullable, NSError * _Nullable))completion {
    if (!completion) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        if (!videoURL || ![fm fileExistsAtPath:videoURL.path]) {
            NSError *error = [self mediaError:-1 message:NSLocalizedString(@"EZMedia.VideoFileMissing", nil)];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
            return;
        }
        // In-app gallery copy first, streamed by the file manager so a
        // large export is never read into memory. A unique name keeps
        // repeated saves from overwriting each other.
        NSString *galleryDir = EZPhotoGalleryDirectory();
        [fm createDirectoryAtPath:galleryDir withIntermediateDirectories:YES
                       attributes:nil error:nil];
        // A source already in the gallery (saving from the gallery's own
        // video preview) is already saved there: copying it again only
        // duplicated it under a numbered name. Photos still gets its
        // copy below.
        NSString *sourceDir = videoURL.path.stringByDeletingLastPathComponent
            .stringByResolvingSymlinksInPath.stringByStandardizingPath;
        NSString *resolvedGalleryDir = galleryDir
            .stringByResolvingSymlinksInPath.stringByStandardizingPath;
        BOOL alreadyInGallery = [sourceDir isEqualToString:resolvedGalleryDir];
        NSError *copyError = nil;
        BOOL copied = alreadyInGallery;
        NSString *savedGalleryPath = alreadyInGallery ? videoURL.path : nil;
        if (!alreadyInGallery) {
            NSString *base = videoURL.lastPathComponent.stringByDeletingPathExtension;
            if (!base.length) base = @"video";
            NSString *ext = videoURL.pathExtension.lowercaseString;
            if (!ext.length) ext = @"mp4";
            NSString *galleryPath = [galleryDir stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@.%@", base, ext]];
            NSUInteger suffix = 2;
            while ([fm fileExistsAtPath:galleryPath]) {
                galleryPath = [galleryDir stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"%@ %lu.%@", base, (unsigned long)suffix++, ext]];
            }
            copied = [fm copyItemAtPath:videoURL.path toPath:galleryPath error:&copyError];
            savedGalleryPath = copied ? galleryPath : nil;
        }

        // Photos next, with add-only authorization requested explicitly
        // instead of relying on the share sheet's Save Video, which
        // fails silently when permission was never granted.
        void (^finish)(NSError *) = ^(NSError *photosError) {
            // Report each partial direction as itself: gallery-only
            // keeps the gallery path with the Photos error; Photos-only
            // carries its own code with the gallery error, so neither
            // reads as a total failure or a total success.
            NSError *error = photosError;
            if (!copied && !photosError) {
                error = [NSError errorWithDomain:@"EZMediaTools"
                                            code:EZMediaSavePhotosOnlyErrorCode
                                        userInfo:copyError.localizedDescription
                                            ? @{NSLocalizedDescriptionKey: copyError.localizedDescription}
                                            : nil];
            } else if (!copied && photosError && copyError) {
                // Both halves failed: say both, not just the first.
                NSString *both = [NSString stringWithFormat:@"%@\n%@",
                    copyError.localizedDescription ?: @"",
                    photosError.localizedDescription ?: @""];
                error = [NSError errorWithDomain:@"EZMediaTools" code:-12
                                        userInfo:@{NSLocalizedDescriptionKey: both}];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(savedGalleryPath, error);
            });
        };
        PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
        void (^performSave)(void) = ^{
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                [PHAssetCreationRequest creationRequestForAssetFromVideoAtFileURL:videoURL];
            } completionHandler:^(BOOL success, NSError *error) {
                finish(success ? nil : (error ?: [self mediaError:-2
                    message:NSLocalizedString(@"EZMedia.CouldNotSaveToPhotos", nil)]));
            }];
        };
        if (status == PHAuthorizationStatusAuthorized ||
            status == PHAuthorizationStatusLimited) {
            performSave();
        } else if (status == PHAuthorizationStatusNotDetermined) {
            [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
                                                       handler:^(PHAuthorizationStatus newStatus) {
                if (newStatus == PHAuthorizationStatusAuthorized ||
                    newStatus == PHAuthorizationStatusLimited) {
                    performSave();
                } else {
                    finish([self mediaError:-3
                        message:NSLocalizedString(@"EZMedia.PhotosPermissionNeeded", nil)]);
                }
            }];
        } else {
            finish([self mediaError:-3
                message:NSLocalizedString(@"EZMedia.PhotosPermissionNeeded", nil)]);
        }
    });
}

+ (void)addSoundAtURL:(NSURL *)soundURL
          toVideoAtURL:(NSURL *)videoURL
            completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    if (!completion) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AVURLAsset *videoAsset = [AVURLAsset URLAssetWithURL:videoURL options:nil];
        AVURLAsset *soundAsset = [AVURLAsset URLAssetWithURL:soundURL options:nil];
        AVAssetTrack *videoTrack = [[videoAsset tracksWithMediaType:AVMediaTypeVideo] firstObject];
        AVAssetTrack *soundTrack = [[soundAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
        CMTime duration = videoAsset.duration;
        BOOL durationOK = CMTIME_IS_NUMERIC(duration) &&
                          CMTIME_COMPARE_INLINE(duration, >, kCMTimeZero);
        if (!videoTrack || !soundTrack || !durationOK ||
            !CMTIME_COMPARE_INLINE(soundAsset.duration, >, kCMTimeZero)) {
            NSError *error = [self mediaError:-4
                message:NSLocalizedString(@"EZMedia.CouldNotReadVideoOrSound", nil)];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
            return;
        }
        // Insert only what each track actually holds: a track whose
        // time range starts after zero or ends before the asset
        // duration (edit lists, trimmed captures) made the unclamped
        // insert fail the whole export.
        CMTimeRange (^clampedRange)(AVAssetTrack *) = ^CMTimeRange(AVAssetTrack *track) {
            return CMTimeRangeGetIntersection(
                CMTimeRangeMake(kCMTimeZero, duration), track.timeRange);
        };
        AVMutableComposition *composition = [AVMutableComposition composition];
        NSError *insertError = nil;
        AVMutableCompositionTrack *videoOut =
            [composition addMutableTrackWithMediaType:AVMediaTypeVideo
                                     preferredTrackID:kCMPersistentTrackID_Invalid];
        CMTimeRange videoRange = clampedRange(videoTrack);
        AVAssetTrack *originalAudio = [[videoAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
        CMTimeRange audioRange = originalAudio
            ? clampedRange(originalAudio) : kCMTimeRangeInvalid;
        BOOL hasAudioRange = originalAudio &&
            CMTIME_IS_NUMERIC(audioRange.start) &&
            CMTIME_COMPARE_INLINE(audioRange.duration, >, kCMTimeZero);
        // Insert each track at its own offset relative to the earlier
        // of the two starts, not both at zero: when an edit list or a
        // late-starting track shifts one range, zeroing both shifts
        // audio against video by that difference.
        CMTime minStart = CMTIME_IS_NUMERIC(videoRange.start)
            ? videoRange.start : (hasAudioRange ? audioRange.start : kCMTimeZero);
        if (hasAudioRange && CMTIME_IS_NUMERIC(videoRange.start) &&
            CMTIME_COMPARE_INLINE(audioRange.start, <, minStart)) {
            minStart = audioRange.start;
        }
        CMTime videoOffset = CMTIME_IS_NUMERIC(videoRange.start)
            ? CMTimeSubtract(videoRange.start, minStart) : kCMTimeZero;
        CMTime videoEnd = CMTimeAdd(videoOffset, videoRange.duration);
        if (CMTIME_COMPARE_INLINE(videoRange.duration, <=, kCMTimeZero)) {
            insertError = [self mediaError:-4
                message:NSLocalizedString(@"EZMedia.CouldNotReadVideoOrSound", nil)];
        } else {
            [videoOut insertTimeRange:videoRange
                              ofTrack:videoTrack atTime:videoOffset error:&insertError];
        }
        videoOut.preferredTransform = videoTrack.preferredTransform;
        if (!insertError && hasAudioRange) {
            AVMutableCompositionTrack *audioOut =
                [composition addMutableTrackWithMediaType:AVMediaTypeAudio
                                         preferredTrackID:kCMPersistentTrackID_Invalid];
            [audioOut insertTimeRange:audioRange
                              ofTrack:originalAudio
                               atTime:CMTimeSubtract(audioRange.start, minStart)
                                error:&insertError];
        }
        AVMutableAudioMix *audioMix = [AVMutableAudioMix audioMix];
        if (!insertError) {
            AVMutableCompositionTrack *bedOut =
                [composition addMutableTrackWithMediaType:AVMediaTypeAudio
                                         preferredTrackID:kCMPersistentTrackID_Invalid];
            // Loop the sound track's own range, not the asset duration:
            // the two differ when the track starts late or ends early.
            CMTimeRange soundRange = soundTrack.timeRange;
            if (!CMTIME_IS_NUMERIC(soundRange.duration) ||
                CMTIME_COMPARE_INLINE(soundRange.duration, <,
                                      CMTimeMakeWithSeconds(0.01, 600))) {
                // A sub-10ms segment is not a playable sound; looping it
                // would only build an unbounded segment list.
                insertError = [self mediaError:-5
                    message:NSLocalizedString(@"EZMedia.CouldNotReadSound", nil)];
            }
            // The bed accompanies the video, so it runs from the
            // video's offset to the video's end in composition time —
            // looping to the full asset duration left an audio-only
            // tail whenever the video range ended early.
            CMTime cursor = videoOffset;
            while (!insertError && CMTIME_COMPARE_INLINE(cursor, <, videoEnd)) {
                CMTime part = CMTimeMinimum(soundRange.duration,
                                            CMTimeSubtract(videoEnd, cursor));
                if (CMTIME_COMPARE_INLINE(part, <=, kCMTimeZero)) {
                    insertError = [self mediaError:-5
                        message:NSLocalizedString(@"EZMedia.CouldNotReadSound", nil)];
                    break;
                }
                [bedOut insertTimeRange:CMTimeRangeMake(soundRange.start, part)
                                ofTrack:soundTrack atTime:cursor error:&insertError];
                cursor = CMTimeAdd(cursor, part);
            }
            if (!insertError) {
                AVMutableAudioMixInputParameters *bedMix =
                    [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:bedOut];
                [bedMix setVolume:0.7f atTime:videoOffset];
                if (CMTimeGetSeconds(videoRange.duration) > 2.5) {
                    [bedMix setVolumeRampFromStartVolume:0.7f toEndVolume:0.0f
                                               timeRange:CMTimeRangeMake(
                                                   CMTimeSubtract(videoEnd,
                                                       CMTimeMakeWithSeconds(2.0, 600)),
                                                   CMTimeMakeWithSeconds(2.0, 600))];
                }
                audioMix.inputParameters = @[bedMix];
            }
        }
        if (insertError) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, insertError); });
            return;
        }
        NSURL *outURL = [self temporaryMediaURLWithPrefix:@"video-with-sound" extension:@"mp4"];
        AVAssetExportSession *exporter =
            [[AVAssetExportSession alloc] initWithAsset:composition
                                             presetName:AVAssetExportPresetHighestQuality];
        exporter.outputURL = outURL;
        exporter.outputFileType = AVFileTypeMPEG4;
        exporter.audioMix = audioMix;
        exporter.shouldOptimizeForNetworkUse = YES;
        [exporter exportAsynchronouslyWithCompletionHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                if (exporter.status == AVAssetExportSessionStatusCompleted) {
                    completion(outURL, nil);
                } else {
                    [[NSFileManager defaultManager] removeItemAtURL:outURL error:nil];
                    completion(nil, exporter.error ?: [self mediaError:-6
                        message:NSLocalizedString(@"EZMedia.CouldNotExportVideo", nil)]);
                }
            });
        }];
    });
}

+ (void)convertGIFToVideoAtURL:(NSURL *)gifURL
                    completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    if (!completion) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // Stream from the file instead of loading the whole GIF into
        // memory first; ImageIO reads frames on demand.
        CGImageSourceRef source = gifURL
            ? CGImageSourceCreateWithURL((__bridge CFURLRef)gifURL, NULL) : NULL;
        size_t frameCount = source ? CGImageSourceGetCount(source) : 0;
        if (!source || frameCount == 0) {
            if (source) CFRelease(source);
            NSError *error = [self mediaError:-7
                message:NSLocalizedString(@"EZMedia.CouldNotReadGIF", nil)];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
            return;
        }
        // Frame delays exactly as authored; a missing or zero delay
        // uses the common 0.1s GIF default rather than freezing.
        NSMutableArray<NSNumber *> *delays = [NSMutableArray array];
        // Canvas size from the GIF's logical screen, not the first
        // frame: a partial first frame would shrink the whole video.
        NSDictionary *sourceProps = (__bridge_transfer NSDictionary *)
            CGImageSourceCopyProperties(source, NULL);
        size_t width = [sourceProps[(NSString *)kCGImagePropertyPixelWidth]
            isKindOfClass:NSNumber.class]
            ? [sourceProps[(NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue] : 0;
        size_t height = [sourceProps[(NSString *)kCGImagePropertyPixelHeight]
            isKindOfClass:NSNumber.class]
            ? [sourceProps[(NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue] : 0;
        if (!width || !height) {
            CGImageRef first = CGImageSourceCreateImageAtIndex(source, 0, NULL);
            width = first ? CGImageGetWidth(first) : 0;
            height = first ? CGImageGetHeight(first) : 0;
            if (first) CFRelease(first);
        }
        for (size_t i = 0; i < frameCount; i++) {
            NSDictionary *props = (__bridge_transfer NSDictionary *)
                CGImageSourceCopyPropertiesAtIndex(source, i, NULL);
            NSDictionary *gif = props[(NSString *)kCGImagePropertyGIFDictionary];
            double delay = [gif[(NSString *)kCGImagePropertyGIFUnclampedDelayTime] doubleValue];
            if (delay <= 0) delay = [gif[(NSString *)kCGImagePropertyGIFDelayTime] doubleValue];
            if (delay <= 0) delay = 0.1;
            [delays addObject:@(delay)];
        }
        // H.264 needs even dimensions; round down by at most one pixel.
        width = MAX((size_t)2, width & ~(size_t)1);
        height = MAX((size_t)2, height & ~(size_t)1);

        NSURL *outURL = [self temporaryMediaURLWithPrefix:@"gif-video" extension:@"mp4"];
        NSError *writerError = nil;
        AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:outURL
                                                          fileType:AVFileTypeMPEG4
                                                             error:&writerError];
        NSDictionary *settings = @{
            AVVideoCodecKey: AVVideoCodecTypeH264,
            AVVideoWidthKey: @(width),
            AVVideoHeightKey: @(height),
        };
        AVAssetWriterInput *input =
            [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                               outputSettings:settings];
        input.expectsMediaDataInRealTime = NO;
        NSDictionary *bufferAttrs = @{
            (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (NSString *)kCVPixelBufferWidthKey: @(width),
            (NSString *)kCVPixelBufferHeightKey: @(height),
        };
        AVAssetWriterInputPixelBufferAdaptor *adaptor =
            [AVAssetWriterInputPixelBufferAdaptor
                assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                           sourcePixelBufferAttributes:bufferAttrs];
        if (!writer || ![writer canAddInput:input]) {
            CFRelease(source);
            NSError *error = writerError ?: [self mediaError:-8
                message:NSLocalizedString(@"EZMedia.CouldNotExportVideo", nil)];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
            return;
        }
        [writer addInput:input];
        if (![writer startWriting]) {
            CFRelease(source);
            NSError *error = writer.error ?: [self mediaError:-8
                message:NSLocalizedString(@"EZMedia.CouldNotExportVideo", nil)];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
            return;
        }
        [writer startSessionAtSourceTime:kCMTimeZero];

        // Composite each frame onto a persistent canvas so partial /
        // transparent GIF frames keep what earlier frames drew.
        // ImageIO does not expose a frame's offset or disposal mode,
        // so a partial frame is drawn at its natural size in the
        // top-left instead of stretched over the whole canvas; full
        // frames (the common case) are unaffected.
        CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
        CGContextRef canvas = CGBitmapContextCreate(NULL, width, height, 8, width * 4,
                                                    colorSpace,
                                                    kCGImageAlphaPremultipliedFirst |
                                                    kCGBitmapByteOrder32Little);
        CGColorSpaceRelease(colorSpace);
        double cursor = 0;
        BOOL ok = canvas != NULL;
        for (size_t i = 0; ok && i < frameCount; i++) {
            @autoreleasepool {
                CGImageRef frame = CGImageSourceCreateImageAtIndex(source, i, NULL);
                if (!frame) { ok = NO; break; }
                size_t frameWidth = MIN(CGImageGetWidth(frame), width);
                size_t frameHeight = MIN(CGImageGetHeight(frame), height);
                // Canvas origin is bottom-left; GIF frames anchor top-left.
                CGContextDrawImage(canvas,
                    CGRectMake(0, height - frameHeight, frameWidth, frameHeight),
                    frame);
                CFRelease(frame);
                CGImageRef composited = CGBitmapContextCreateImage(canvas);
                CVPixelBufferRef buffer = NULL;
                if (composited) {
                    CVReturn result = CVPixelBufferPoolCreatePixelBuffer(
                        NULL, adaptor.pixelBufferPool, &buffer);
                    if (result == kCVReturnSuccess && buffer) {
                        CVPixelBufferLockBaseAddress(buffer, 0);
                        void *base = CVPixelBufferGetBaseAddress(buffer);
                        size_t bytesPerRow = CVPixelBufferGetBytesPerRow(buffer);
                        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                        CGContextRef ctx = CGBitmapContextCreate(
                            base, width, height, 8, bytesPerRow, cs,
                            kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
                        if (ctx) {
                            CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), composited);
                            CGContextRelease(ctx);
                        } else {
                            ok = NO;
                        }
                        CGColorSpaceRelease(cs);
                        CVPixelBufferUnlockBaseAddress(buffer, 0);
                    } else {
                        ok = NO;
                    }
                    CFRelease(composited);
                } else {
                    ok = NO;
                }
                if (ok && buffer) {
                    // Bounded wait: a writer that failed or stalled
                    // never becomes ready again, and spinning on it
                    // hung the conversion (and its completion) forever.
                    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15.0];
                    while (!input.isReadyForMoreMediaData) {
                        if (writer.status != AVAssetWriterStatusWriting ||
                            [deadline timeIntervalSinceNow] <= 0) {
                            ok = NO;
                            break;
                        }
                        [NSThread sleepForTimeInterval:0.01];
                    }
                    if (ok) {
                        ok = [adaptor appendPixelBuffer:buffer
                                     withPresentationTime:CMTimeMakeWithSeconds(cursor, 600)];
                    }
                }
                if (buffer) CVPixelBufferRelease(buffer);
                cursor += delays[i].doubleValue;
            }
        }
        if (canvas) CGContextRelease(canvas);
        CFRelease(source);
        if (!ok) {
            [writer cancelWriting];
            [[NSFileManager defaultManager] removeItemAtURL:outURL error:nil];
            NSError *error = writer.error ?: [self mediaError:-9
                message:NSLocalizedString(@"EZMedia.CouldNotExportVideo", nil)];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
            return;
        }
        // Hold the last frame for its authored delay.
        [writer endSessionAtSourceTime:CMTimeMakeWithSeconds(cursor, 600)];
        [input markAsFinished];
        [writer finishWritingWithCompletionHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                if (writer.status == AVAssetWriterStatusCompleted) {
                    completion(outURL, nil);
                } else {
                    [[NSFileManager defaultManager] removeItemAtURL:outURL error:nil];
                    completion(nil, writer.error ?: [self mediaError:-10
                        message:NSLocalizedString(@"EZMedia.CouldNotExportVideo", nil)]);
                }
            });
        }];
    });
}

+ (void)addSoundAtURL:(NSURL *)soundURL
           toGIFAtURL:(NSURL *)gifURL
           completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    if (!completion) return;
    [self convertGIFToVideoAtURL:gifURL completion:^(NSURL *videoURL, NSError *error) {
        if (!videoURL) { completion(nil, error); return; }
        [self addSoundAtURL:soundURL toVideoAtURL:videoURL
                 completion:^(NSURL *outputURL, NSError *muxError) {
            [[NSFileManager defaultManager] removeItemAtURL:videoURL error:nil];
            completion(outputURL, muxError);
        }];
    }];
}

@end
