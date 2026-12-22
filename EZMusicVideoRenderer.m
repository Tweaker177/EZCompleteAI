// EZMusicVideoRenderer.m
// EZCompleteUI
//
// Extracted from EZPhotoGalleryViewController (the gallery's Make Music
// Video flow) so chat can render the same videos.
// AVAssetWriter H.264 at 12 fps on a canvas matching the prevailing
// input aspect (480x854 portrait, 854x480 landscape, 720x720 square),
// Ken Burns stills, GIF/WebP
// frame stepping, video-clip sampling, 0.62s animated transitions, then
// an AVMutableComposition mux of the rendered video with the audio.

#import "EZMusicVideoRenderer.h"
#import "EZImageOrientation.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>

static NSError *EZMusicVideoError(NSString *message) {
    return [NSError errorWithDomain:@"EZMusicVideoRenderer" code:1 userInfo:@{
        NSLocalizedDescriptionKey: message.length ? message
            : NSLocalizedString(@"EZGallery.PleaseTryADifferentAudioFile", nil),
    }];
}

static CGRect EZMusicVideoAspectFitRect(CGSize imageSize, CGRect bounds) {
    if (imageSize.width <= 0 || imageSize.height <= 0) return bounds;
    CGFloat scale = MIN(bounds.size.width / imageSize.width, bounds.size.height / imageSize.height);
    CGSize size = CGSizeMake(imageSize.width * scale, imageSize.height * scale);
    return CGRectMake(CGRectGetMidX(bounds) - size.width / 2.0,
                      CGRectGetMidY(bounds) - size.height / 2.0,
                      size.width, size.height);
}

typedef NS_ENUM(NSUInteger, EZMusicVideoTransitionStyle) {
    EZMusicVideoTransitionStyleBlend = 0,
    EZMusicVideoTransitionStyleCube,
    EZMusicVideoTransitionStyleFlip,
    EZMusicVideoTransitionStyleCurlAway,
};

// A subtle, fully-contained Ken Burns move keeps a still from looking like a
// frozen slide. Aspect fit is intentional: a landscape photo in a portrait
// movie (or the reverse) must remain fully visible rather than losing its
// edges. Animated GIFs and video clips deliberately keep their own motion.
static CGRect EZMusicVideoDrawRect(CGSize imageSize, CGRect bounds, BOOL useKenBurns,
                                   CGFloat progress, NSUInteger sourceIndex) {
    CGRect rect = EZMusicVideoAspectFitRect(imageSize, bounds);
    if (!useKenBurns) return rect;

    // Do not use a cosine ease-in here: its zero starting velocity made the
    // first few frames look static. A linear move is visibly underway from
    // frame one, then arrives cleanly at the full fit rect at the end.
    CGFloat travel = MIN(1.0, MAX(0.0, progress));
    BOOL zoomOut = (sourceIndex % 3) == 1;
    // Both endpoints are <= 1.0, guaranteeing that no part of an image is
    // clipped while it moves. It scales from 90% to 100%, or the reverse.
    CGFloat scale = zoomOut ? (1.0 - 0.10 * travel) : (0.90 + 0.10 * travel);
    rect = CGRectMake(CGRectGetMidX(rect) - rect.size.width * scale * 0.5,
                      CGRectGetMidY(rect) - rect.size.height * scale * 0.5,
                      rect.size.width * scale, rect.size.height * scale);

    CGFloat directionX = (sourceIndex % 2) ? -1.0 : 1.0;
    CGFloat directionY = (sourceIndex % 4 < 2) ? -1.0 : 1.0;
    CGFloat pan = zoomOut ? travel : (1.0 - travel);
    CGFloat availableX = MAX(0.0, (bounds.size.width - rect.size.width) * 0.5);
    CGFloat availableY = MAX(0.0, (bounds.size.height - rect.size.height) * 0.5);
    rect.origin.x += directionX * availableX * 0.72 * pan;
    rect.origin.y += directionY * availableY * 0.72 * pan;
    return rect;
}

static void EZDrawMusicVideoImage(CGContextRef context, CGImageRef image, CGRect bounds,
                                  BOOL useKenBurns, CGFloat motionProgress,
                                  NSUInteger sourceIndex, CGFloat alpha) {
    if (!context || !image || alpha <= 0.0) return;
    CGContextSaveGState(context);
    CGContextSetAlpha(context, MIN(1.0, MAX(0.0, alpha)));
    CGSize imageSize = CGSizeMake(CGImageGetWidth(image), CGImageGetHeight(image));
    CGContextDrawImage(context,
                       EZMusicVideoDrawRect(imageSize, bounds, useKenBurns,
                                            motionProgress, sourceIndex), image);
    CGContextRestoreGState(context);
}

static void EZDrawMusicVideoImageTransformed(CGContextRef context, CGImageRef image,
                                             CGRect bounds, BOOL useKenBurns,
                                             CGFloat motionProgress, NSUInteger sourceIndex,
                                             CGFloat scaleX, CGFloat scaleY,
                                             CGFloat translationX, CGFloat translationY,
                                             CGFloat alpha) {
    CGContextSaveGState(context);
    CGContextTranslateCTM(context, CGRectGetMidX(bounds) + translationX,
                          CGRectGetMidY(bounds) + translationY);
    CGContextScaleCTM(context, MAX(0.01, scaleX), MAX(0.01, scaleY));
    CGContextTranslateCTM(context, -CGRectGetMidX(bounds), -CGRectGetMidY(bounds));
    EZDrawMusicVideoImage(context, image, bounds, useKenBurns, motionProgress, sourceIndex, alpha);
    CGContextRestoreGState(context);
}

// These transitions are rendered directly into the video frame rather than
// through Core Animation, which keeps export deterministic on-device. Cube,
// flip, and curl-away are intentionally compact, 2D approximations of their
// familiar 3D counterparts so they remain inexpensive at every frame.
static void EZDrawMusicVideoTransition(CGContextRef context, CGImageRef outgoing,
                                       BOOL outgoingKenBurns, CGFloat outgoingProgress,
                                       NSUInteger outgoingIndex, CGImageRef incoming,
                                       BOOL incomingKenBurns, CGFloat incomingProgress,
                                       NSUInteger incomingIndex, CGRect bounds,
                                       EZMusicVideoTransitionStyle style, CGFloat progress) {
    CGFloat p = MIN(1.0, MAX(0.0, progress));
    switch (style) {
        case EZMusicVideoTransitionStyleCube:
            EZDrawMusicVideoImageTransformed(context, outgoing, bounds, outgoingKenBurns,
                outgoingProgress, outgoingIndex, 1.0 - 0.65 * p, 1.0,
                -bounds.size.width * 0.32 * p, 0, 1.0);
            EZDrawMusicVideoImageTransformed(context, incoming, bounds, incomingKenBurns,
                incomingProgress, incomingIndex, 0.35 + 0.65 * p, 1.0,
                bounds.size.width * 0.32 * (1.0 - p), 0, p);
            break;

        case EZMusicVideoTransitionStyleFlip:
            // Keep a faint destination layer underneath so the midpoint never
            // flashes black while the outgoing face is edge-on.
            EZDrawMusicVideoImage(context, incoming, bounds, incomingKenBurns,
                                  incomingProgress, incomingIndex, 0.25 + 0.35 * p);
            if (p < 0.5) {
                EZDrawMusicVideoImageTransformed(context, outgoing, bounds, outgoingKenBurns,
                    outgoingProgress, outgoingIndex, 1.0 - 2.0 * p, 1.0,
                    0, 0, 1.0);
            } else {
                EZDrawMusicVideoImageTransformed(context, incoming, bounds, incomingKenBurns,
                    incomingProgress, incomingIndex, 2.0 * p - 1.0, 1.0,
                    0, 0, 1.0);
            }
            break;

        case EZMusicVideoTransitionStyleCurlAway:
            EZDrawMusicVideoImage(context, incoming, bounds, incomingKenBurns,
                                  incomingProgress, incomingIndex, 1.0);
            EZDrawMusicVideoImageTransformed(context, outgoing, bounds, outgoingKenBurns,
                outgoingProgress, outgoingIndex, 1.0 - 0.22 * p, 1.0 - 0.10 * p,
                bounds.size.width * 0.18 * p, -bounds.size.height * 0.05 * p,
                1.0 - 0.78 * p);
            break;

        case EZMusicVideoTransitionStyleBlend:
        default:
            EZDrawMusicVideoImage(context, outgoing, bounds, outgoingKenBurns,
                                  outgoingProgress, outgoingIndex, 1.0);
            EZDrawMusicVideoImage(context, incoming, bounds, incomingKenBurns,
                                  incomingProgress, incomingIndex, p);
            break;
    }
}

static EZMusicVideoTransitionStyle EZMusicVideoStyleForTransition(EZMusicVideoTransition transition,
                                                                  NSUInteger sourceIndex) {
    switch (transition) {
        case EZMusicVideoTransitionBlend: return EZMusicVideoTransitionStyleBlend;
        case EZMusicVideoTransitionCube:  return EZMusicVideoTransitionStyleCube;
        case EZMusicVideoTransitionFlip:  return EZMusicVideoTransitionStyleFlip;
        case EZMusicVideoTransitionCurl:  return EZMusicVideoTransitionStyleCurlAway;
        case EZMusicVideoTransitionAuto:
        default: return (EZMusicVideoTransitionStyle)(sourceIndex % 4);
    }
}

// EZCompleteAI wordmark watermark, bottom-right: fades in over the opening
// seconds, fades out, then returns for the ending and stays on the final
// frame. Short videos just carry it throughout.
static CGFloat EZMusicVideoWatermarkAlpha(Float64 timeline, Float64 totalSeconds) {
    const Float64 segment = 2.5, fade = 0.4;
    if (totalSeconds <= segment * 2.0) return 0.92;
    if (timeline < segment) {
        if (timeline < fade) return 0.92 * (timeline / fade);
        if (timeline > segment - fade) return 0.92 * ((segment - timeline) / fade);
        return 0.92;
    }
    Float64 remaining = totalSeconds - timeline;
    if (remaining < segment) {
        if (remaining > segment - fade) return 0.92 * ((segment - remaining) / fade);
        return 0.92;
    }
    return 0.0;
}

static void EZDrawMusicVideoWatermark(CGContextRef context, CGRect bounds, CGFloat alpha) {
    if (!context || alpha <= 0.01) return;
    static CTLineRef line = NULL;
    static CGFloat lineWidth = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        CGFloat fontSize = 25.0;
        CTFontRef font = CTFontCreateWithName(CFSTR("Helvetica-Bold"), fontSize, NULL);
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGFloat goldComponents[4] = {1.0, 0.78, 0.20, 1.0};
        CGFloat whiteComponents[4] = {1.0, 1.0, 1.0, 1.0};
        CGColorRef gold = CGColorCreate(space, goldComponents);
        CGColorRef white = CGColorCreate(space, whiteComponents);
        // A NULL in the attributes literal below would throw inside the
        // render loop; no watermark beats a crashed paid render.
        if (!font || !space || !gold || !white) {
            if (gold) CGColorRelease(gold);
            if (white) CGColorRelease(white);
            if (space) CGColorSpaceRelease(space);
            if (font) CFRelease(font);
            return;
        }
        NSMutableAttributedString *text = [[NSMutableAttributedString alloc]
            initWithString:@"EZCompleteAI"
                attributes:@{(id)kCTFontAttributeName: (__bridge id)font,
                             (id)kCTForegroundColorAttributeName: (__bridge id)white}];
        [text addAttribute:(id)kCTForegroundColorAttributeName
                     value:(__bridge id)gold range:NSMakeRange(0, 2)];
        line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text);
        lineWidth = line ? (CGFloat)CTLineGetTypographicBounds(line, NULL, NULL, NULL) : 0;
        CGColorRelease(gold);
        CGColorRelease(white);
        CGColorSpaceRelease(space);
        CFRelease(font);
    });
    if (!line) return;
    CGContextSaveGState(context);
    CGContextSetAlpha(context, alpha);
    CGContextSetShadowWithColor(context, CGSizeMake(0, -1), 4.0,
        [UIColor colorWithWhite:0 alpha:0.65].CGColor);
    // Bitmap-context origin is bottom-left, so a small y is the bottom edge.
    CGContextSetTextPosition(context,
        CGRectGetMaxX(bounds) - lineWidth - 16.0,
        CGRectGetMinY(bounds) + 18.0);
    CTLineDraw(line, context);
    CGContextRestoreGState(context);
}

// Canvas follows the prevailing input aspect: a landscape-majority set
// renders landscape, portrait renders portrait, square renders square.
// Sources are probed UPRIGHT (EXIF/content-corrected image size, video
// natural size with its preferred transform applied) — probing stored
// pixels would miscount exactly the rotated photos this fixes. Majority
// bucket wins; ties break by planned screen time, then median ratio. No
// majority (mixed set) uses the median ratio, clamped 9:16..16:9.
static CGSize EZMusicVideoCanvasSize(NSArray<NSString *> *paths,
                                     NSArray<NSNumber *> *durations,
                                     NSArray *generators) {
    NSUInteger counts[3] = {0, 0, 0};          // portrait, square, landscape
    double screenTime[3] = {0, 0, 0};
    NSMutableArray<NSNumber *> *ratios = [NSMutableArray array];
    for (NSUInteger i = 0; i < paths.count; i++) {
        CGSize size = CGSizeZero;
        id generator = generators[i];
        if (generator != [NSNull null]) {
            AVAssetTrack *track = [[(AVAssetImageGenerator *)generator asset]
                tracksWithMediaType:AVMediaTypeVideo].firstObject;
            if (track) {
                size = CGSizeApplyAffineTransform(track.naturalSize,
                                                  track.preferredTransform);
                size = CGSizeMake(fabs(size.width), fabs(size.height));
            }
        } else {
            CGImageRef probe = [EZImageOrientation
                copyUprightImageAtPath:paths[i] frameIndex:0 maxPixelSize:512];
            if (probe) {
                size = CGSizeMake(CGImageGetWidth(probe), CGImageGetHeight(probe));
                CGImageRelease(probe);
            }
        }
        if (size.width <= 0 || size.height <= 0) continue;
        double ratio = size.width / size.height;
        [ratios addObject:@(ratio)];
        NSUInteger bucket = ratio < 0.9 ? 0 : (ratio > 1.11 ? 2 : 1);
        counts[bucket] += 1;
        screenTime[bucket] += durations[i].doubleValue;
    }
    if (!ratios.count) return CGSizeMake(480, 854);
    NSArray<NSNumber *> *sorted = [ratios sortedArrayUsingSelector:@selector(compare:)];
    double median = sorted[sorted.count / 2].doubleValue;
    if (sorted.count % 2 == 0) {
        median = (sorted[sorted.count / 2 - 1].doubleValue + median) / 2.0;
    }
    NSUInteger winner = 0;
    for (NSUInteger bucket = 1; bucket < 3; bucket++) {
        if (counts[bucket] > counts[winner] ||
            (counts[bucket] == counts[winner] &&
             screenTime[bucket] > screenTime[winner])) {
            winner = bucket;
        }
    }
    if (counts[winner] * 2 > ratios.count) {
        if (winner == 2) return CGSizeMake(854, 480);
        if (winner == 1) return CGSizeMake(720, 720);
        return CGSizeMake(480, 854);
    }
    double ratio = MIN(16.0 / 9.0, MAX(9.0 / 16.0, median));
    NSInteger width, height;
    if (ratio >= 1.0) {
        height = 480;
        width = MIN(854, (NSInteger)lround(480.0 * ratio));
    } else {
        width = 480;
        height = MIN(854, (NSInteger)lround(480.0 / ratio));
    }
    // H.264 needs even dimensions.
    return CGSizeMake(width - (width % 2), height - (height % 2));
}

@implementation EZMusicVideoRenderer

+ (NSURL *)silentWAVURLForSeconds:(NSUInteger)seconds {
    const uint32_t rate = 44100; const uint16_t channels = 2, bits = 16;
    uint32_t frames = (uint32_t)(MAX(10, seconds) * rate), dataBytes = frames * channels * (bits / 8), riffSize = 36 + dataBytes;
    NSMutableData *data = [NSMutableData dataWithLength:44 + dataBytes]; uint8_t *p = data.mutableBytes;
    memcpy(p, "RIFF", 4); memcpy(p + 8, "WAVEfmt ", 8); uint32_t fmt = 16, byteRate = rate * channels * 2; uint16_t pcm = 1, align = channels * 2;
    memcpy(p + 4, &riffSize, 4); memcpy(p + 16, &fmt, 4); memcpy(p + 20, &pcm, 2); memcpy(p + 22, &channels, 2); memcpy(p + 24, &rate, 4); memcpy(p + 28, &byteRate, 4); memcpy(p + 32, &align, 2); memcpy(p + 34, &bits, 2); memcpy(p + 36, "data", 4); memcpy(p + 40, &dataBytes, 4);
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"ez-silent-%@.wav", NSUUID.UUID.UUIDString]]]; [data writeToURL:url atomically:YES]; return url;
}

+ (void)renderWithSourcePaths:(NSArray<NSString *> *)paths
                     audioURL:(NSURL *)audioURL
                   transition:(EZMusicVideoTransition)transition
              secondsPerImage:(double)secondsPerImage
           maxDurationSeconds:(double)maxDurationSeconds
              outputDirectory:(NSString *)outputDirectory
                   completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    if (!completion) return;
    if (!audioURL || !paths.count || !outputDirectory.length) {
        completion(nil, EZMusicVideoError(NSLocalizedString(@"EZGallery.CouldNotRenderTheSelectedMedia", nil)));
        return;
    }
    double stillSeconds = secondsPerImage > 0 ? MIN(6.0, MAX(1.0, secondsPerImage)) : 3.0;
    // Exactly one completion, whichever path wins; late failures after a
    // success (or a second failure) must not re-enter the caller.
    __block BOOL finished = NO;
    void (^finish)(NSURL *, NSError *) = ^(NSURL *videoURL, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finished) return;
            finished = YES;
            completion(videoURL, error);
        });
    };
    void (^fail)(NSString *, NSArray<NSURL *> *) = ^(NSString *message, NSArray<NSURL *> *cleanupURLs) {
        for (NSURL *url in cleanupURLs) {
            if (url) [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
        }
        finish(nil, EZMusicVideoError(message));
    };

    AVURLAsset *audioAsset = [AVURLAsset URLAssetWithURL:audioURL options:@{
        AVURLAssetPreferPreciseDurationAndTimingKey: @YES,
    }];

    // File-provider copies sometimes report a duration before their tracks are
    // readable. Load both values first; otherwise the old code could create a
    // perfectly good silent render and then try to export it with no audio.
    [audioAsset loadValuesAsynchronouslyForKeys:@[@"duration", @"tracks"] completionHandler:^{
        NSError *audioError = nil;
        for (NSString *key in @[@"duration", @"tracks"]) {
            if ([audioAsset statusOfValueForKey:key error:&audioError] != AVKeyValueStatusLoaded) {
                fail(
                    audioError.localizedDescription ?: NSLocalizedString(@"EZGallery.TheSelectedFileDoesNotContain", nil)
                                               , @[]);
                return;
            }
        }

        AVAssetTrack *audioTrack = [audioAsset tracksWithMediaType:AVMediaTypeAudio].firstObject;
        Float64 seconds = CMTimeGetSeconds(audioAsset.duration);
        if (maxDurationSeconds > 0 && isfinite(seconds)) seconds = MIN(seconds, maxDurationSeconds);
        if (!audioTrack || !isfinite(seconds) || seconds <= 0) {
            fail(NSLocalizedString(@"EZGallery.TheSelectedFileDoesNotContain", nil)
                                           , @[]);
            return;
        }

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{

            // Render temporary video outside the gallery. Previously this was
            // saved in the gallery directory, so a failed mux left a visible,
            // silent intermediate movie behind.
            NSInteger fps = 12;
            NSMutableArray *generators = [NSMutableArray array];
            NSMutableArray<NSNumber *> *durations = [NSMutableArray array];
            NSMutableArray<NSNumber *> *stillImageFlags = [NSMutableArray array];
            for (NSString *path in paths) {
                BOOL video = [@[@"mov", @"mp4", @"m4v", @"avi"] containsObject:path.pathExtension.lowercaseString];
                AVAssetImageGenerator *generator = video
                    ? [[AVAssetImageGenerator alloc] initWithAsset:[AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil]]
                    : nil;
                generator.appliesPreferredTrackTransform = YES;
                [generators addObject:generator ?: (id)[NSNull null]];
                Float64 duration = video ? CMTimeGetSeconds(generator.asset.duration) : stillSeconds;
                [durations addObject:@(MAX(0.5, MIN(duration, 12.0)))];
                // GIF/WebP animations already provide their own movement; the
                // Ken Burns effect is reserved for genuinely still photos.
                NSString *extension = path.pathExtension.lowercaseString;
                BOOL stillImage = !video && ![@[@"gif", @"webp"] containsObject:extension];
                [stillImageFlags addObject:@(stillImage)];
            }

            CGSize canvasSize = EZMusicVideoCanvasSize(paths, durations, generators);
            NSInteger outputWidth = (NSInteger)canvasSize.width;
            NSInteger outputHeight = (NSInteger)canvasSize.height;
            NSURL *tempURL = [NSURL fileURLWithPath:[NSTemporaryDirectory()
                stringByAppendingPathComponent:[NSString stringWithFormat:@"ez-video-render-%@.mp4", NSUUID.UUID.UUIDString]]];
            [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];

            NSError *writerError = nil;
            AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:tempURL
                                                                fileType:AVFileTypeMPEG4
                                                                   error:&writerError];
            if (!writer) {
                fail(writerError.localizedDescription , @[tempURL]);
                return;
            }
            NSDictionary *settings = @{
                AVVideoCodecKey: AVVideoCodecTypeH264,
                AVVideoWidthKey: @(outputWidth), AVVideoHeightKey: @(outputHeight),
                AVVideoCompressionPropertiesKey: @{ AVVideoAverageBitRateKey: @1800000 }
            };
            AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
            input.expectsMediaDataInRealTime = NO;
            NSDictionary *pixelAttrs = @{
                (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                (id)kCVPixelBufferWidthKey: @(outputWidth),
                (id)kCVPixelBufferHeightKey: @(outputHeight),
            };
            AVAssetWriterInputPixelBufferAdaptor *adaptor = [[AVAssetWriterInputPixelBufferAdaptor alloc]
                initWithAssetWriterInput:input sourcePixelBufferAttributes:pixelAttrs];
            if (![writer canAddInput:input]) {
                fail(NSLocalizedString(@"EZGallery.TheVideoEncoderIsUnavailable", nil)
                                               , @[tempURL]);
                return;
            }
            [writer addInput:input];
            if (![writer startWriting]) {
                fail(writer.error.localizedDescription
                                               , @[tempURL]);
                return;
            }
            [writer startSessionAtSourceTime:kCMTimeZero];

            // Stills decode once, upright, and are reused every frame they
            // appear in. The old raw CGImageSourceCreateImageAtIndex decode
            // ignored EXIF orientation, putting portrait photos sideways
            // and EXIF-3 images upside down; EZImageOrientation bakes EXIF
            // in, then applies its cached Vision content check for images
            // whose pixels themselves are rotated. Animated GIF/WebP frames
            // use the same upright decode per frame; the content decision
            // is judged once from the first frame, so all frames turn
            // together.
            NSMutableArray *stillCache = [NSMutableArray array];
            for (NSUInteger i = 0; i < paths.count; i++) {
                [stillCache addObject:[NSNull null]];
            }
            CGImageRef (^copyFrameForSource)(NSUInteger, Float64) = ^CGImageRef(NSUInteger sourceIndex, Float64 sourceTime) {
                NSString *sourcePath = paths[sourceIndex];
                AVAssetImageGenerator *sourceGenerator = (id)generators[sourceIndex];
                if ((id)sourceGenerator != (id)[NSNull null]) {
                    return [sourceGenerator copyCGImageAtTime:CMTimeMakeWithSeconds(MAX(0.0, sourceTime), 600)
                                                     actualTime:nil error:nil];
                }
                if (stillImageFlags[sourceIndex].boolValue) {
                    id cached = stillCache[sourceIndex];
                    if (cached != [NSNull null]) {
                        return CGImageRetain((__bridge CGImageRef)[cached pointerValue]);
                    }
                    CGImageRef image = [EZImageOrientation
                        copyUprightImageAtPath:sourcePath
                                    frameIndex:0
                                  maxPixelSize:1024];
                    if (image) {
                        stillCache[sourceIndex] =
                            [NSValue valueWithPointer:(__bridge void *)image];
                        return CGImageRetain(image);
                    }
                    return nil;
                }
                CGImageSourceRef imageSource = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:sourcePath], NULL);
                if (!imageSource) return nil;
                size_t frameCount = CGImageSourceGetCount(imageSource);
                CFRelease(imageSource);
                if (frameCount == 0) return nil;
                Float64 sourceDuration = MAX(0.01, durations[sourceIndex].doubleValue);
                size_t frame = frameCount > 1
                    ? (size_t)floor(fmod(sourceTime, sourceDuration) / sourceDuration * frameCount)
                    : 0;
                return [EZImageOrientation
                    copyUprightImageAtPath:sourcePath
                                frameIndex:MIN(frame, frameCount - 1)
                              maxPixelSize:1024];
            };

            CGColorSpaceRef renderColorSpace = CGColorSpaceCreateDeviceRGB();
            NSInteger totalFrames = MAX(1, (NSInteger)ceil(seconds * fps));
            BOOL appendFailed = NO;
            NSUInteger writtenFrames = 0;
            for (NSInteger frameIndex = 0; frameIndex < totalFrames; frameIndex++) {
                Float64 timeline = frameIndex / (Float64)fps, cursor = 0;
                NSUInteger sourceIndex = 0;
                while (timeline >= cursor + durations[sourceIndex].doubleValue) {
                    cursor += durations[sourceIndex].doubleValue;
                    sourceIndex = (sourceIndex + 1) % paths.count;
                }
                Float64 sourceTime = timeline - cursor;
                Float64 sourceDuration = durations[sourceIndex].doubleValue;
                CGImageRef image = copyFrameForSource(sourceIndex, sourceTime);
                CVPixelBufferRef buffer = NULL;
                if (!image || CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &buffer) != kCVReturnSuccess) {
                    if (image) CGImageRelease(image);
                    continue;
                }
                CVPixelBufferLockBaseAddress(buffer, 0);
                CGContextRef context = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(buffer), outputWidth, outputHeight,
                    8, CVPixelBufferGetBytesPerRow(buffer), renderColorSpace,
                    kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
                CGContextSetRGBFillColor(context, 0, 0, 0, 1);
                CGContextFillRect(context, CGRectMake(0, 0, outputWidth, outputHeight));
                CGRect canvas = CGRectMake(0, 0, outputWidth, outputHeight);
                CGFloat motionProgress = sourceDuration > 0.0 ? sourceTime / sourceDuration : 0.0;
                BOOL isStillImage = stillImageFlags[sourceIndex].boolValue;
                CGFloat transitionDuration = MIN(0.62, sourceDuration * 0.26);
                BOOL hasTransition = paths.count > 1 && transitionDuration > 0.0 &&
                    sourceTime >= sourceDuration - transitionDuration;
                if (hasTransition) {
                    NSUInteger nextIndex = (sourceIndex + 1) % paths.count;
                    CGFloat transitionProgress = (sourceTime - (sourceDuration - transitionDuration)) / transitionDuration;
                    CGImageRef nextImage = copyFrameForSource(nextIndex, 0.0);
                    if (nextImage) {
                        EZDrawMusicVideoTransition(context, image, isStillImage, motionProgress, sourceIndex,
                            nextImage, stillImageFlags[nextIndex].boolValue, 0.0, nextIndex, canvas,
                            EZMusicVideoStyleForTransition(transition, sourceIndex), transitionProgress);
                        CGImageRelease(nextImage);
                    } else {
                        EZDrawMusicVideoImage(context, image, canvas, isStillImage, motionProgress, sourceIndex, 1.0);
                    }
                } else {
                    EZDrawMusicVideoImage(context, image, canvas, isStillImage, motionProgress, sourceIndex, 1.0);
                }
                EZDrawMusicVideoWatermark(context, canvas,
                    EZMusicVideoWatermarkAlpha(timeline, seconds));
                CGContextRelease(context);
                CVPixelBufferUnlockBaseAddress(buffer, 0);
                CGImageRelease(image);
                while (!input.readyForMoreMediaData && writer.status == AVAssetWriterStatusWriting) {
                    [NSThread sleepForTimeInterval:0.002];
                }
                if (writer.status != AVAssetWriterStatusWriting ||
                    ![adaptor appendPixelBuffer:buffer withPresentationTime:CMTimeMake(frameIndex, fps)]) {
                    appendFailed = YES;
                    CVPixelBufferRelease(buffer);
                    break;
                }
                writtenFrames += 1;
                CVPixelBufferRelease(buffer);
            }
            CGColorSpaceRelease(renderColorSpace);
            for (id cached in stillCache) {
                if (cached != [NSNull null]) {
                    CGImageRelease((__bridge CGImageRef)[cached pointerValue]);
                }
            }
            if (appendFailed || writtenFrames == 0) {
                [writer cancelWriting];
                fail(writer.error.localizedDescription ?: NSLocalizedString(@"EZGallery.CouldNotRenderTheSelectedMedia", nil)
                                               , @[tempURL]);
                return;
            }

            [input markAsFinished];
            [writer finishWritingWithCompletionHandler:^{
                if (writer.status != AVAssetWriterStatusCompleted) {
                    fail(writer.error.localizedDescription
                                                   , @[tempURL]);
                    return;
                }

                AVURLAsset *renderedAsset = [AVURLAsset URLAssetWithURL:tempURL options:@{
                    AVURLAssetPreferPreciseDurationAndTimingKey: @YES,
                }];
                [renderedAsset loadValuesAsynchronouslyForKeys:@[@"duration", @"tracks"] completionHandler:^{
                    NSError *renderedError = nil;
                    for (NSString *key in @[@"duration", @"tracks"]) {
                        if ([renderedAsset statusOfValueForKey:key error:&renderedError] != AVKeyValueStatusLoaded) {
                            fail(renderedError.localizedDescription
                                                           , @[tempURL]);
                            return;
                        }
                    }
                    AVAssetTrack *videoTrack = [renderedAsset tracksWithMediaType:AVMediaTypeVideo].firstObject;
                    CMTime audioDuration = audioAsset.duration;
                    CMTime videoDuration = renderedAsset.duration;
                    CMTime mixDuration = CMTimeCompare(audioDuration, videoDuration) <= 0 ? audioDuration : videoDuration;
                    if (!videoTrack || !CMTIME_IS_VALID(mixDuration) || CMTIME_IS_INDEFINITE(mixDuration) ||
                        CMTimeCompare(mixDuration, kCMTimeZero) <= 0) {
                        fail(NSLocalizedString(@"EZGallery.TheRenderedVideoOrAudioTrack", nil)
                                                       , @[tempURL]);
                        return;
                    }

                    AVMutableComposition *mix = [AVMutableComposition composition];
                    NSError *mixError = nil;
                    AVMutableCompositionTrack *mixedVideo = [mix addMutableTrackWithMediaType:AVMediaTypeVideo
                                                                               preferredTrackID:kCMPersistentTrackID_Invalid];
                    if (![mixedVideo insertTimeRange:CMTimeRangeMake(kCMTimeZero, mixDuration)
                                               ofTrack:videoTrack atTime:kCMTimeZero error:&mixError]) {
                        fail(mixError.localizedDescription ?: NSLocalizedString(@"EZGallery.CouldNotAddTheRenderedVideo", nil)
                                                       , @[tempURL]);
                        return;
                    }
                    AVMutableCompositionTrack *mixedAudio = [mix addMutableTrackWithMediaType:AVMediaTypeAudio
                                                                               preferredTrackID:kCMPersistentTrackID_Invalid];
                    if (![mixedAudio insertTimeRange:CMTimeRangeMake(kCMTimeZero, mixDuration)
                                               ofTrack:audioTrack atTime:kCMTimeZero error:&mixError]) {
                        fail(mixError.localizedDescription ?: NSLocalizedString(@"EZGallery.CouldNotAddTheSelectedAudio", nil)
                                                       , @[tempURL]);
                        return;
                    }

                    [[NSFileManager defaultManager] createDirectoryAtPath:outputDirectory
                                              withIntermediateDirectories:YES attributes:nil error:nil];
                    NSString *finalPath = [outputDirectory stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"music-video-%@.mp4", NSUUID.UUID.UUIDString]];
                    NSURL *finalURL = [NSURL fileURLWithPath:finalPath];
                    AVAssetExportSession *exporter = [[AVAssetExportSession alloc]
                        initWithAsset:mix presetName:AVAssetExportPresetHighestQuality];
                    if (!exporter || ![exporter.supportedFileTypes containsObject:AVFileTypeMPEG4]) {
                        fail(NSLocalizedString(@"EZGallery.ThisDeviceCannotExportTheSelected", nil)
                                                       , @[tempURL, finalURL]);
                        return;
                    }
                    exporter.outputURL = finalURL;
                    exporter.outputFileType = AVFileTypeMPEG4;
                    exporter.shouldOptimizeForNetworkUse = YES;
                    [exporter exportAsynchronouslyWithCompletionHandler:^{
                        if (exporter.status == AVAssetExportSessionStatusCompleted) {
                            [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
                            finish(finalURL, nil);
                        } else {
                            fail(exporter.error.localizedDescription
                                                           , @[tempURL, finalURL]);
                        }
                    }];
                }];
            }];
        });
    }];
}

@end
