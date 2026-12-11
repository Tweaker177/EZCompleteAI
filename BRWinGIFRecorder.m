#import "BRWinGIFRecorder.h"
#import "EZTheme.h"
#import "helpers.h"
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#define BRWinLoc(key, en) NSLocalizedStringWithDefaultValue(key, nil, NSBundle.mainBundle, en, nil)

@interface BRWinGIFRecorder ()
@property (nonatomic, weak) UIViewController *host;
@property (nonatomic, strong) NSMutableArray<UIImage *> *gifFrames;
@property (nonatomic, strong) UIButton *gifButton;
@property (nonatomic, strong) NSURL *gifURL;
@property (nonatomic, strong) NSURL *videoURL;
@property (nonatomic, copy) NSString *galleryGIFPath;
@end

@implementation BRWinGIFRecorder

- (instancetype)initWithHostViewController:(UIViewController *)hostViewController
                              fileBaseName:(NSString *)fileBaseName {
    self = [super init];
    if (self) {
        _host = hostViewController;
        _fileBaseName = [fileBaseName copy];
    }
    return self;
}

- (void)reset {
    [self.gifButton removeFromSuperview];
    self.gifButton = nil;
    self.gifURL = nil;
    self.videoURL = nil;
    self.galleryGIFPath = nil;
    self.gifFrames = nil;
}

- (NSString *)gifFileName {
    return [self.fileBaseName stringByAppendingPathExtension:@"gif"];
}

- (NSString *)videoFileName {
    return [self.fileBaseName stringByAppendingPathExtension:@"mp4"];
}

/// Big celebrations (BIG / HUGE / MEGA WIN and JACKPOT) quietly take five
/// snapshots while they play — the winning board, the coin volcano, the
/// banner — and stitch them into an animated GIF. When it is ready a
/// Save Win button appears; the share sheet is how iOS saves it.
/// The same brand treatment as the photo gallery's branded share — "EZ" in
/// gold, the rest white, AvenirNext-DemiBoldItalic — drawn along the bottom
/// edge of the frame, so the win GIF and video that leave the app (and the
/// copies auto-saved to the gallery) carry where they came from. Applied
/// once per captured frame, upstream of both the GIF and video builders.
- (UIImage *)brandedWinFrame:(UIImage *)frame {
    if (!frame) return nil;
    CGSize size = frame.size;
    if (size.width < 10 || size.height < 10) return frame;
    UIGraphicsImageRendererFormat *format = [[UIGraphicsImageRendererFormat alloc] init];
    format.scale = frame.scale;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) {
        [frame drawInRect:CGRectMake(0, 0, size.width, size.height)];
        // A short dark fade along the bottom edge keeps the wordmark
        // readable over bright coin art without covering the win.
        CGFloat bandHeight = MAX(30.0, size.height * 0.09);
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)@[
            (id)[UIColor colorWithWhite:0 alpha:0].CGColor,
            (id)[UIColor colorWithWhite:0 alpha:0.55].CGColor], NULL);
        CGContextDrawLinearGradient(ctx.CGContext, gradient,
                                    CGPointMake(0, size.height - bandHeight),
                                    CGPointMake(0, size.height), 0);
        CGGradientRelease(gradient);
        CGColorSpaceRelease(space);
        NSDictionary *attributes = @{
            NSFontAttributeName: [UIFont fontWithName:@"AvenirNext-DemiBoldItalic"
                                                  size:MAX(13.0, size.width * 0.040)] ?: [UIFont boldSystemFontOfSize:16],
            NSForegroundColorAttributeName: [UIColor whiteColor],
            NSKernAttributeName: @(0.8)
        };
        NSMutableAttributedString *brand = [[NSMutableAttributedString alloc] initWithString:@"EZCompleteAI" attributes:attributes];
        [brand addAttribute:NSForegroundColorAttributeName value:[EZTheme goldColor] range:NSMakeRange(0, 2)];
        CGSize brandSize = brand.size;
        CGFloat margin = MAX(10.0, size.width * 0.03);
        // The italic's last glyphs lean past the measured advance, so
        // the right side needs extra room or the "AI" clips at the edge.
        CGFloat rightMargin = margin + brandSize.height * 0.35;
        [brand drawAtPoint:CGPointMake(size.width - brandSize.width - rightMargin,
                                       size.height - brandSize.height - margin * 0.55)];
    }];
}

- (void)captureCelebration {
    [self.gifButton removeFromSuperview];
    self.gifButton = nil;
    self.gifURL = nil;
    self.videoURL = nil;
    self.galleryGIFPath = nil;
    NSMutableArray<UIImage *> *frames = [NSMutableArray array];
    self.gifFrames = frames;
    NSArray<NSNumber *> *times = @[@0.05, @0.9, @1.8, @2.7, @3.6];
    for (NSUInteger i = 0; i < times.count; i++) {
        BOOL last = (i == times.count - 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(times[i].doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIImage *frame = [self celebrationSnapshot];
            UIImage *branded = [self brandedWinFrame:frame];
            if (branded) [frames addObject:branded];
            if (last && frames.count >= 2) [self buildCelebrationGIFWithFrames:frames];
        });
    }
}

- (UIImage *)celebrationSnapshot {
    UIView *hostView = self.host.viewIfLoaded;
    if (!hostView) return nil;
    CGSize full = hostView.bounds.size;
    if (full.width < 10 || full.height < 10) return nil;
    // Draw the LIVE view hierarchy. Going through a snapshot view —
    // either drawing the snapshot view itself or rendering its layer —
    // produces frames containing only the background fill: a snapshot
    // view's content is a render-server surface meant for on-screen
    // compositing and does not redraw into an offscreen context by
    // either route. drawViewHierarchyInRect with afterScreenUpdates:YES
    // performs a real rendering pass of the current screen, emitter
    // particles included.
    CGFloat targetWidth = 480;
    CGFloat scale = targetWidth / full.width;
    CGSize target = CGSizeMake(targetWidth, full.height * scale);
    UIGraphicsImageRendererFormat *format = [[UIGraphicsImageRendererFormat alloc] init];
    format.scale = UIScreen.mainScreen.scale;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    UIColor *bg = hostView.backgroundColor ?: UIColor.blackColor;
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) {
        [bg setFill];
        UIRectFill(CGRectMake(0, 0, target.width, target.height));
        [hostView drawViewHierarchyInRect:CGRectMake(0, 0, target.width, target.height)
                       afterScreenUpdates:YES];
    }];
}

- (void)buildCelebrationGIFWithFrames:(NSArray<UIImage *> *)frames {
    NSString *gifName = [self gifFileName];
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:gifName]];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, (__bridge CFStringRef)UTTypeGIF.identifier, frames.count, NULL);
        if (!dest) return;
        NSDictionary *gifProps = @{(__bridge NSString *)kCGImagePropertyGIFDictionary: @{(__bridge NSString *)kCGImagePropertyGIFLoopCount: @0}};
        CGImageDestinationSetProperties(dest, (__bridge CFDictionaryRef)gifProps);
        NSDictionary *frameProps = @{(__bridge NSString *)kCGImagePropertyGIFDictionary: @{(__bridge NSString *)kCGImagePropertyGIFDelayTime: @0.55}};
        for (UIImage *frame in frames) {
            CGImageDestinationAddImage(dest, frame.CGImage, (__bridge CFDictionaryRef)frameProps);
        }
        BOOL ok = CGImageDestinationFinalize(dest);
        CFRelease(dest);
        if (!ok) return;
        // The celebration GIF also lands in the in-app gallery
        // automatically, so a big win is kept there without the
        // player having to save it from the share sheet. Identical
        // bytes are deduplicated by the save helper.
        NSData *gifData = [NSData dataWithContentsOfURL:url];
        if (gifData) self.galleryGIFPath = EZPhotoGallerySave(gifData, gifName);
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *host = self.host;
            if (!host || !host.viewIfLoaded.window) return;
            self.gifURL = url;
            [self showGIFDownloadButton];
        });
    });
}

- (void)showGIFDownloadButton {
    UIView *hostView = self.host.viewIfLoaded;
    if (!hostView) return;
    [self.gifButton removeFromSuperview];
    UIColor *gold = [EZTheme goldColor];
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setImage:[UIImage systemImageNamed:@"square.and.arrow.down"] forState:UIControlStateNormal];
    [button setTitle:[@" " stringByAppendingString:BRWinLoc(@"BRSlot.Win.Save", @"Save Win")] forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    [button setTitleColor:gold forState:UIControlStateNormal];
    button.tintColor = gold;
    button.backgroundColor = [[UIColor colorWithRed:0.063 green:0.075 blue:0.122 alpha:1.0] colorWithAlphaComponent:0.92];
    button.layer.cornerRadius = 22;
    button.layer.borderWidth = 1;
    button.layer.borderColor = [gold colorWithAlphaComponent:0.6].CGColor;
    button.frame = CGRectMake((hostView.bounds.size.width - 210) / 2, hostView.bounds.size.height - 170, 210, 44);
    button.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
    [button addTarget:self action:@selector(gifDownloadTapped) forControlEvents:UIControlEventTouchUpInside];
    // Dismiss affordance: a small x inside the pill's right edge (a
    // subview, so it comes and goes with the pill — every existing
    // removal site only has to remove the pill). Before this the only
    // ways to clear the button were spinning again or leaving.
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *xcfg = [UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightBold];
    [close setImage:[UIImage systemImageNamed:@"xmark" withConfiguration:xcfg] forState:UIControlStateNormal];
    close.tintColor = gold;
    close.frame = CGRectMake(210 - 32, 9, 26, 26);
    [close addTarget:self action:@selector(gifDismissTapped) forControlEvents:UIControlEventTouchUpInside];
    [button addSubview:close];
    [hostView addSubview:button];
    self.gifButton = button;
    button.alpha = 0;
    button.transform = CGAffineTransformMakeScale(0.85, 0.85);
    [UIView animateWithDuration:0.3 delay:0 usingSpringWithDamping:0.6 initialSpringVelocity:0 options:0 animations:^{
        button.alpha = 1;
        button.transform = CGAffineTransformIdentity;
    } completion:nil];
    // And it clears itself after 15 seconds if it is still up.
    __weak UIButton *weakButton = button;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (weakSelf.gifButton && weakSelf.gifButton == weakButton) [weakSelf gifDismissTapped];
    });
}

- (void)gifDismissTapped {
    UIButton *button = self.gifButton;
    if (!button) return;
    self.gifButton = nil;
    [UIView animateWithDuration:0.25 animations:^{ button.alpha = 0; }
                     completion:^(BOOL f) { [button removeFromSuperview]; }];
}

- (void)gifDownloadTapped {
    if (!self.gifURL || !self.host) return;
    // Saving offers both formats: the GIF (already built and already
    // in the gallery) or a short video rendered from the same frames.
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:BRWinLoc(@"BRSlot.Win.SaveTitle", @"Save your win")
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:BRWinLoc(@"BRSlot.Win.SaveGIF", @"GIF")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) { [self shareWinFile:self.gifURL]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:BRWinLoc(@"BRSlot.Win.SaveVideo", @"Video")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) { [self shareWinVideo]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:BRWinLoc(@"BRSlot.Win.Cancel", @"Cancel")
                                               style:UIAlertActionStyleCancel
                                             handler:nil]];
    sheet.popoverPresentationController.sourceView = self.gifButton;
    sheet.popoverPresentationController.sourceRect = self.gifButton.bounds;
    [self.host presentViewController:sheet animated:YES completion:nil];
}

- (void)shareWinFile:(NSURL *)url {
    if (!url || !self.host) return;
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.gifButton;
    share.popoverPresentationController.sourceRect = self.gifButton.bounds;
    [self.host presentViewController:share animated:YES completion:nil];
}

- (void)shareWinVideo {
    if (self.videoURL) { [self shareWinFile:self.videoURL]; return; }
    NSArray<UIImage *> *frames = [self.gifFrames copy];
    if (frames.count < 2) return;
    NSString *videoName = [self videoFileName];
    [self buildWinVideoWithFrames:frames completion:^(NSURL *url) {
        if (!url) return;
        self.videoURL = url;
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (data && EZPhotoGallerySave(data, videoName)) {
            // One gallery item per win: the video the player chose
            // replaces the auto-saved GIF instead of sitting beside
            // it as a duplicate.
            if (self.galleryGIFPath) {
                [[NSFileManager defaultManager] removeItemAtPath:self.galleryGIFPath error:nil];
                self.galleryGIFPath = nil;
            }
        }
        [self shareWinFile:url];
    }];
}

/// Renders the captured celebration frames as a short H.264 video,
/// each frame held for the same 0.55s it shows in the GIF.
- (void)buildWinVideoWithFrames:(NSArray<UIImage *> *)frames
                     completion:(void (^)(NSURL * _Nullable url))completion {
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[self videoFileName]]];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    CGImageRef first = frames.firstObject.CGImage;
    NSInteger width = (NSInteger)CGImageGetWidth(first) & ~1;
    NSInteger height = (NSInteger)CGImageGetHeight(first) & ~1;
    if (!first || width < 2 || height < 2) { if (completion) completion(nil); return; }
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url fileType:AVFileTypeMPEG4 error:nil];
    if (!writer) { if (completion) completion(nil); return; }
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                    outputSettings:@{ AVVideoCodecKey: AVVideoCodecTypeH264,
                                                                                      AVVideoWidthKey: @(width),
                                                                                      AVVideoHeightKey: @(height) }];
    input.expectsMediaDataInRealTime = NO;
    AVAssetWriterInputPixelBufferAdaptor *adaptor =
        [[AVAssetWriterInputPixelBufferAdaptor alloc] initWithAssetWriterInput:input
            sourcePixelBufferAttributes:@{ (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                                           (NSString *)kCVPixelBufferWidthKey: @(width),
                                           (NSString *)kCVPixelBufferHeightKey: @(height) }];
    if (![writer canAddInput:input]) { if (completion) completion(nil); return; }
    [writer addInput:input];
    [writer startWriting];
    [writer startSessionAtSourceTime:kCMTimeZero];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CMTime frameDuration = CMTimeMake(55, 100);
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        for (NSUInteger i = 0; i < frames.count; i++) {
            while (!input.readyForMoreMediaData) [NSThread sleepForTimeInterval:0.01];
            CVPixelBufferRef buffer = NULL;
            if (CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &buffer) != kCVReturnSuccess || !buffer) break;
            CVPixelBufferLockBaseAddress(buffer, 0);
            CGContextRef ctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(buffer),
                                                     (size_t)width, (size_t)height, 8,
                                                     CVPixelBufferGetBytesPerRow(buffer), rgb,
                                                     kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
            if (ctx) {
                // Draw the raw CGImage with NO flip. The encoder reads
                // the buffer top row first and the frames' CGImages are
                // already in screen order \u2014 the GIF written from the
                // same CGImages is correct \u2014 so a plain draw lands
                // upright. (Verified against exported files: drawing the
                // UIImage with drawInRect lands upside down because
                // UIKit assumes its own flip, and adding a manual flip
                // to the CGImage draw lands upside down too.)
                CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), frames[i].CGImage);
                CGContextRelease(ctx);
            }
            CVPixelBufferUnlockBaseAddress(buffer, 0);
            [adaptor appendPixelBuffer:buffer withPresentationTime:CMTimeMultiply(frameDuration, (int32_t)i)];
            CVPixelBufferRelease(buffer);
        }
        CGColorSpaceRelease(rgb);
        [input markAsFinished];
        [writer finishWritingWithCompletionHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(writer.status == AVAssetWriterStatusCompleted ? url : nil);
            });
        }];
    });
}

@end
