// EZImageOrientation.h
// EZCompleteUI
//
// Shared still-image orientation correction for the music-video renderer
// and the GIF pipeline. Two layers, in order:
//
//   1. EXIF: frames are decoded through ImageIO's thumbnail transform, so
//      the camera's orientation tag is baked into the pixels. (Decoding
//      with CGImageSourceCreateImageAtIndex alone ignores the tag, which
//      is how portrait photos landed sideways/upside down in renders.)
//   2. Content: some images arrive with the pixels themselves rotated and
//      no (or a wrong) EXIF tag. Those are checked on-device with Vision
//      — face detection (including face roll), text recognition, and
//      horizon detection — scored at 0/90/180/270 degrees. A rotation is
//      applied only when the evidence is strong and clearly beats the
//      as-is orientation, so intentionally sideways art, landscapes, and
//      abstract images (no upright face or readable text to find) are
//      left exactly as they are. Horizon alone never triggers a rotation:
//      a level horizon cannot tell upright from upside down.
//
// The content decision is cached per file (path + size + mtime), so an
// animated GIF/WebP is judged once from its first frame and every frame
// gets the same rotation.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZImageOrientation : NSObject

/// Decodes one frame with EXIF orientation baked in, capped so the longest
/// side is at most `maxPixelSize` (0 means 1024). Caller owns the result.
+ (CGImageRef _Nullable)copyEXIFCorrectedImageAtPath:(NSString *)path
                                          frameIndex:(NSUInteger)frameIndex
                                        maxPixelSize:(NSUInteger)maxPixelSize
    CF_RETURNS_RETAINED;

/// Clockwise degrees (0, 90, 180, or 270) the image content should be
/// rotated AFTER EXIF correction to stand upright, per the Vision check
/// above. 0 unless the evidence is strong. Cached per file; safe to call
/// from a background queue (it is synchronous and can take a moment on
/// first sight of a file).
+ (NSInteger)contentRotationDegreesForImageAtPath:(NSString *)path;

/// Rotates by a multiple of 90 degrees clockwise. Caller owns the result;
/// 0 degrees returns a retained copy of the input.
+ (CGImageRef _Nullable)copyImage:(CGImageRef)image
         rotatedClockwiseDegrees:(NSInteger)degrees
    CF_RETURNS_RETAINED;

/// EXIF correction plus the cached content rotation, for one frame of a
/// still or animated image. Caller owns the result.
+ (CGImageRef _Nullable)copyUprightImageAtPath:(NSString *)path
                                    frameIndex:(NSUInteger)frameIndex
                                  maxPixelSize:(NSUInteger)maxPixelSize
    CF_RETURNS_RETAINED;

@end

NS_ASSUME_NONNULL_END
