//
//  EZAnimatedGIFBuilder.h
//  EZCompleteUI
//
//  Builds a looping animated GIF from still images, in the order given.
//  Shared by the gallery's Make GIF action (tap order) and the chat attach
//  menu (attached-image order). On-device only; no network, no coins.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZAnimatedGIFBuilder : NSObject

/// Builds a looping GIF from the image files at `imagePaths`, one frame per
/// file, in array order. Animated sources (GIF/WebP) contribute their first
/// frame. Frames are aspect-fit onto a canvas sized from the first image
/// (longest side capped at `maxDimension`, never upscaled) over the app's
/// dark background, so mixed aspect ratios never stretch.
///
/// Runs on a background queue; `completion` is called on the main queue with
/// the written file URL (inside `outputDirectory`, `gif-<uuid>.gif`) or an
/// error. Fewer than two readable images is an error, never a 1-frame GIF.
+ (void)buildGIFWithImagePaths:(NSArray<NSString *> *)imagePaths
                   frameDelay:(NSTimeInterval)frameDelay
                 maxDimension:(CGFloat)maxDimension
              outputDirectory:(NSString *)outputDirectory
                   completion:(void (^)(NSURL * _Nullable gifURL,
                                        NSError * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
