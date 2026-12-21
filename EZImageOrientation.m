// EZImageOrientation.m
// EZCompleteUI
//
// See EZImageOrientation.h for the two-layer (EXIF, then content) design
// and the anti-over-rotation rules. Everything here is on-device and
// synchronous; callers run it on their render queues, never the main queue.

#import "EZImageOrientation.h"
#import <ImageIO/ImageIO.h>
#import <Vision/Vision.h>
#import <math.h>

@implementation EZImageOrientation

#pragma mark - EXIF-corrected decode

+ (CGImageRef)copyEXIFCorrectedImageAtPath:(NSString *)path
                                frameIndex:(NSUInteger)frameIndex
                              maxPixelSize:(NSUInteger)maxPixelSize {
    if (path.length == 0) return NULL;
    CGImageSourceRef source = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!source) return NULL;
    size_t frameCount = CGImageSourceGetCount(source);
    if (frameCount == 0) {
        CFRelease(source);
        return NULL;
    }
    size_t frame = MIN((size_t)frameIndex, frameCount - 1);
    // CreateThumbnailWithTransform is the whole point: it applies the EXIF
    // orientation tag to the pixels. The size cap also keeps a 48 MP photo
    // from being decoded at full size for a 480x854 render.
    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize:
            @(maxPixelSize > 0 ? maxPixelSize : 1024),
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
    };
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(
        source, frame, (__bridge CFDictionaryRef)options);
    if (!image) {
        // Some formats have no thumbnail path; a raw frame (EXIF ignored)
        // still beats no frame, and the content check below can catch a
        // sideways result.
        image = CGImageSourceCreateImageAtIndex(source, frame, NULL);
    }
    CFRelease(source);
    return image;
}

#pragma mark - Rotation

+ (CGImageRef)copyImage:(CGImageRef)image
    rotatedClockwiseDegrees:(NSInteger)degrees {
    if (!image) return NULL;
    NSInteger normalized = ((degrees % 360) + 360) % 360;
    if (normalized == 0) return CGImageRetain(image);

    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);
    BOOL swapsAxes = (normalized == 90 || normalized == 270);
    size_t outWidth = swapsAxes ? height : width;
    size_t outHeight = swapsAxes ? width : height;

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(
        NULL, outWidth, outHeight, 8, 0, colorSpace,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(colorSpace);
    if (!context) return CGImageRetain(image);

    // Bitmap-context user space is y-up, so a visual clockwise turn is a
    // negative Quartz rotation. The content check scores candidates with
    // this same helper, so scoring and applying can never disagree about
    // which way a labelled rotation goes.
    CGContextTranslateCTM(context, outWidth / 2.0, outHeight / 2.0);
    CGContextRotateCTM(context, -normalized * M_PI / 180.0);
    CGContextDrawImage(context,
                       CGRectMake(-(CGFloat)width / 2.0, -(CGFloat)height / 2.0,
                                  (CGFloat)width, (CGFloat)height),
                       image);
    CGImageRef rotated = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    return rotated ?: CGImageRetain(image);
}

#pragma mark - Content check (Vision)

typedef struct {
    CGFloat face;    // sum of confidence * uprightness (cos of face roll)
    CGFloat text;    // sum of recognized characters * confidence
    CGFloat horizon; // 1 when a level horizon is found, else 0
} EZOrientationEvidence;

static CGFloat EZOrientationTotal(EZOrientationEvidence evidence) {
    return evidence.face * 40.0 + MIN(evidence.text, 60.0) + evidence.horizon * 6.0;
}

static EZOrientationEvidence EZOrientationScoreImage(CGImageRef image) {
    EZOrientationEvidence evidence = {0, 0, 0};
    if (!image) return evidence;

    VNDetectFaceRectanglesRequest *faceRequest =
        [[VNDetectFaceRectanglesRequest alloc] init];
    VNRecognizeTextRequest *textRequest = [[VNRecognizeTextRequest alloc] init];
    textRequest.recognitionLevel = VNRequestTextRecognitionLevelFast;
    textRequest.usesLanguageCorrection = NO;
    VNDetectHorizonRequest *horizonRequest =
        [[VNDetectHorizonRequest alloc] init];

    VNImageRequestHandler *handler =
        [[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
    NSError *error = nil;
    if (![handler performRequests:@[faceRequest, textRequest, horizonRequest]
                            error:&error]) {
        return evidence;
    }

    for (VNFaceObservation *face in faceRequest.results) {
        // Roll is the face's tilt from upright. cos(roll) rewards an
        // upright face, gives a sideways face ~0, and an upside-down face
        // a negative that we clamp away — so the correct rotation wins on
        // face evidence even when the detector finds the face at every
        // rotation.
        CGFloat roll = face.roll ? face.roll.doubleValue : 0;
        evidence.face += face.confidence * MAX(0.0, cos(roll));
    }
    for (VNRecognizedTextObservation *observation in textRequest.results) {
        VNRecognizedText *candidate = [observation topCandidates:1].firstObject;
        if (!candidate) continue;
        NSUInteger characters = 0;
        for (NSUInteger i = 0; i < candidate.string.length; i++) {
            if ([NSCharacterSet.alphanumericCharacterSet
                    characterIsMember:[candidate.string characterAtIndex:i]]) {
                characters++;
            }
        }
        if (characters >= 3) {
            evidence.text += characters * candidate.confidence;
        }
    }
    VNHorizonObservation *horizon = horizonRequest.results.firstObject;
    if (horizon && fabs(horizon.angle) <= 0.12) {
        evidence.horizon = 1.0;
    }
    return evidence;
}

+ (NSInteger)contentRotationDegreesForImageAtPath:(NSString *)path {
    if (path.length == 0) return 0;

    static NSMutableDictionary<NSString *, NSNumber *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });
    NSDictionary *attributes =
        [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    NSString *cacheKey = [NSString stringWithFormat:@"%@|%llu|%f", path,
        attributes.fileSize,
        attributes.fileModificationDate.timeIntervalSince1970];
    @synchronized (cache) {
        NSNumber *cached = cache[cacheKey];
        if (cached) return cached.integerValue;
    }

    NSInteger rotation = 0;
    // Judge a modest decode: Vision does not need full resolution, and a
    // smaller image keeps the four-rotation check cheap on older phones.
    CGImageRef upright = [self copyEXIFCorrectedImageAtPath:path
                                                 frameIndex:0
                                               maxPixelSize:640];
    if (upright) {
        EZOrientationEvidence evidence[4];
        evidence[0] = EZOrientationScoreImage(upright);
        // Strong upright evidence as-is: no need to score rotations, and
        // no chance of talking ourselves into turning a good image.
        BOOL clearlyUpright = evidence[0].face >= 0.55 || evidence[0].text >= 24.0;
        if (!clearlyUpright) {
            NSInteger degrees[4] = {0, 90, 180, 270};
            for (NSInteger i = 1; i < 4; i++) {
                CGImageRef candidate =
                    [self copyImage:upright rotatedClockwiseDegrees:degrees[i]];
                evidence[i] = EZOrientationScoreImage(candidate);
                if (candidate) CGImageRelease(candidate);
            }

            NSInteger best = 0;
            CGFloat bestTotal = EZOrientationTotal(evidence[0]);
            for (NSInteger i = 1; i < 4; i++) {
                CGFloat total = EZOrientationTotal(evidence[i]);
                if (total > bestTotal) {
                    bestTotal = total;
                    best = i;
                }
            }
            CGFloat runnerUpTotal = 0;
            for (NSInteger i = 0; i < 4; i++) {
                if (i != best) {
                    runnerUpTotal = MAX(runnerUpTotal,
                                        EZOrientationTotal(evidence[i]));
                }
            }

            if (best != 0) {
                CGFloat asIsTotal = EZOrientationTotal(evidence[0]);
                // All of these must hold, or the image stays as it is:
                // real face/text evidence at the winning rotation (horizon
                // alone never rotates), a clear margin over as-is, no
                // near-tie with another rotation, and no upright face
                // already present that the rotation would tip over.
                BOOL hasEvidence = evidence[best].face >= 0.45 ||
                                   evidence[best].text >= 14.0;
                BOOL clearMargin = bestTotal >= asIsTotal + 18.0 &&
                                   bestTotal >= asIsTotal * 1.8 &&
                                   bestTotal >= runnerUpTotal + 8.0;
                BOOL tipsUprightFace = evidence[0].face >= 0.45 &&
                    evidence[best].face < evidence[0].face + 0.25;
                if (hasEvidence && clearMargin && !tipsUprightFace) {
                    rotation = degrees[best];
                }
            }
        }
        CGImageRelease(upright);
    }

    @synchronized (cache) {
        if (cache.count > 64) [cache removeAllObjects];
        cache[cacheKey] = @(rotation);
    }
    return rotation;
}

+ (CGImageRef)copyUprightImageAtPath:(NSString *)path
                          frameIndex:(NSUInteger)frameIndex
                        maxPixelSize:(NSUInteger)maxPixelSize {
    CGImageRef image = [self copyEXIFCorrectedImageAtPath:path
                                               frameIndex:frameIndex
                                             maxPixelSize:maxPixelSize];
    if (!image) return NULL;
    NSInteger rotation = [self contentRotationDegreesForImageAtPath:path];
    if (rotation == 0) return image;
    CGImageRef rotated = [self copyImage:image rotatedClockwiseDegrees:rotation];
    CGImageRelease(image);
    return rotated;
}

@end
