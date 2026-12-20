//
//  EZAnimatedGIFBuilder.m
//  EZCompleteUI
//

#import "EZAnimatedGIFBuilder.h"
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSString *const EZAnimatedGIFBuilderErrorDomain = @"EZAnimatedGIFBuilder";

static NSError *EZAnimatedGIFError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:EZAnimatedGIFBuilderErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: message }];
}

// First frame of an image file at bounded size, honoring EXIF orientation.
// ImageIO thumbnails apply the transform, so portrait photos stay portrait.
static UIImage *EZAnimatedGIFFrameImage(NSString *path, CGFloat maxDimension) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (source) {
        NSDictionary *options = @{
            (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(MAX(1.0, ceil(maxDimension))),
            (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
        };
        CGImageRef imageRef = CGImageSourceCreateThumbnailAtIndex(source, 0,
                                                                  (__bridge CFDictionaryRef)options);
        CFRelease(source);
        if (imageRef) {
            UIImage *image = [UIImage imageWithCGImage:imageRef
                                                 scale:1.0
                                           orientation:UIImageOrientationUp];
            CGImageRelease(imageRef);
            return image;
        }
    }
    return [UIImage imageWithContentsOfFile:path];
}

@implementation EZAnimatedGIFBuilder

+ (void)buildGIFWithImagePaths:(NSArray<NSString *> *)imagePaths
                   frameDelay:(NSTimeInterval)frameDelay
                 maxDimension:(CGFloat)maxDimension
              outputDirectory:(NSString *)outputDirectory
                   completion:(void (^)(NSURL * _Nullable,
                                        NSError * _Nullable))completion {
    NSArray<NSString *> *paths = [imagePaths copy] ?: @[];
    CGFloat cap = maxDimension > 0 ? maxDimension : 720.0;
    NSTimeInterval delay = frameDelay > 0 ? frameDelay : 0.5;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *gifURL = nil;
        NSError *error = nil;
        @autoreleasepool {
            gifURL = [self writeGIFWithImagePaths:paths
                                       frameDelay:delay
                                     maxDimension:cap
                                  outputDirectory:outputDirectory
                                            error:&error];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(gifURL, error);
        });
    });
}

+ (NSURL *)writeGIFWithImagePaths:(NSArray<NSString *> *)imagePaths
                       frameDelay:(NSTimeInterval)frameDelay
                     maxDimension:(CGFloat)maxDimension
                  outputDirectory:(NSString *)outputDirectory
                            error:(NSError **)error {
    NSMutableArray<UIImage *> *frames = [NSMutableArray arrayWithCapacity:imagePaths.count];
    for (NSString *path in imagePaths) {
        UIImage *frame = EZAnimatedGIFFrameImage(path, maxDimension);
        if (frame.CGImage) [frames addObject:frame];
    }
    if (frames.count < 2) {
        if (error) *error = EZAnimatedGIFError(1, NSLocalizedString(@"EZGIF.NeedTwoImages", nil));
        return nil;
    }

    // Canvas follows the first frame's aspect, capped, never upscaled.
    CGSize first = frames.firstObject.size;
    CGFloat scale = MIN(1.0, maxDimension / MAX(first.width, first.height));
    CGSize canvas = CGSizeMake(MAX(1.0, floor(first.width * scale)),
                               MAX(1.0, floor(first.height * scale)));

    [[NSFileManager defaultManager] createDirectoryAtPath:outputDirectory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    NSString *name = [NSString stringWithFormat:@"gif-%@.gif", NSUUID.UUID.UUIDString];
    NSURL *outputURL = [NSURL fileURLWithPath:[outputDirectory stringByAppendingPathComponent:name]];

    CGImageDestinationRef destination = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)outputURL,
        (__bridge CFStringRef)UTTypeGIF.identifier,
        frames.count, NULL);
    if (!destination) {
        if (error) *error = EZAnimatedGIFError(2, NSLocalizedString(@"EZGIF.CouldNotMake", nil));
        return nil;
    }
    NSDictionary *gifProperties = @{
        (__bridge NSString *)kCGImagePropertyGIFDictionary: @{
            (__bridge NSString *)kCGImagePropertyGIFLoopCount: @0,
        },
    };
    CGImageDestinationSetProperties(destination, (__bridge CFDictionaryRef)gifProperties);
    NSDictionary *frameProperties = @{
        (__bridge NSString *)kCGImagePropertyGIFDictionary: @{
            (__bridge NSString *)kCGImagePropertyGIFDelayTime: @(frameDelay),
            (__bridge NSString *)kCGImagePropertyGIFUnclampedDelayTime: @(frameDelay),
        },
    };

    for (UIImage *frame in frames) {
        @autoreleasepool {
            UIGraphicsBeginImageContextWithOptions(canvas, YES, 1.0);
            [[UIColor colorWithRed:0.025 green:0.035 blue:0.085 alpha:1.0] setFill];
            UIRectFill((CGRect){ CGPointZero, canvas });
            CGFloat fit = MIN(canvas.width / frame.size.width,
                              canvas.height / frame.size.height);
            CGSize size = CGSizeMake(frame.size.width * fit, frame.size.height * fit);
            [frame drawInRect:CGRectMake((canvas.width - size.width) / 2.0,
                                         (canvas.height - size.height) / 2.0,
                                         size.width, size.height)];
            UIImage *composited = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
            if (composited.CGImage) {
                CGImageDestinationAddImage(destination, composited.CGImage,
                                           (__bridge CFDictionaryRef)frameProperties);
            }
        }
    }

    BOOL ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    if (!ok) {
        [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
        if (error) *error = EZAnimatedGIFError(3, NSLocalizedString(@"EZGIF.CouldNotMake", nil));
        return nil;
    }
    return outputURL;
}

@end
