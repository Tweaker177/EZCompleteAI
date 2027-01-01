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
@property (nonatomic, assign) NSUInteger captureGeneration;
@property (nonatomic, strong) UIView *saveSheetView;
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
    self.captureGeneration++;
    [self.saveSheetView removeFromSuperview];
    self.saveSheetView = nil;
    [self.gifButton removeFromSuperview];
    self.gifButton = nil;
    self.gifURL = nil;
    self.videoURL = nil;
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
    // A second capture (free-spin summary right after the win) or a
    // reset supersedes this one: its pending snapshots and build
    // must not land afterwards and overwrite the newer win.
    NSUInteger generation = ++self.captureGeneration;
    [self.saveSheetView removeFromSuperview];
    self.saveSheetView = nil;
    [self.gifButton removeFromSuperview];
    self.gifButton = nil;
    self.gifURL = nil;
    self.videoURL = nil;
    NSMutableArray<UIImage *> *frames = [NSMutableArray array];
    self.gifFrames = frames;
    NSArray<NSNumber *> *times = @[@0.05, @0.9, @1.8, @2.7, @3.6];
    for (NSUInteger i = 0; i < times.count; i++) {
        BOOL last = (i == times.count - 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(times[i].doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (generation != self.captureGeneration) return;
            UIImage *frame = [self celebrationSnapshot];
            UIImage *branded = [self brandedWinFrame:frame];
            if (branded) [frames addObject:branded];
            if (last && frames.count >= 2)
                [self buildCelebrationGIFWithFrames:frames generation:generation];
        });
    }
}

- (UIImage *)celebrationSnapshot {
    UIView *hostView = self.host.viewIfLoaded;
    // Off-screen hosts (machine left mid-celebration) must not
    // keep rendering full-hierarchy snapshots into retained frames.
    if (!hostView || !hostView.window) return nil;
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
    // 480 points wide at scale 1 is 480 pixels; the screen scale
    // made each frame ~1440px wide on a @3x phone, nine times the
    // intended pixels held in memory and encoded.
    format.scale = 1;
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

- (void)buildCelebrationGIFWithFrames:(NSArray<UIImage *> *)frames
                           generation:(NSUInteger)generation {
    NSString *gifName = [self gifFileName];
    // Unique per capture so a superseded build cannot truncate the
    // file the current gifURL points at.
    NSString *uniqueName = [NSString stringWithFormat:@"%@-%lu.gif",
        self.fileBaseName, (unsigned long)generation];
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:uniqueName]];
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
        if (gifData) EZPhotoGallerySaveWithOrigin(gifData, gifName, @"generated");
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.captureGeneration) return;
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
    // Size to the title (plus icon and the close x) so long locales
    // are not squeezed into a fixed 210pt pill.
    CGFloat titleWidth = [button titleForState:UIControlStateNormal].length
        ? [[button titleForState:UIControlStateNormal]
            sizeWithAttributes:@{NSFontAttributeName: button.titleLabel.font}].width
        : 0;
    CGFloat pillWidth = MAX(210, MIN(hostView.bounds.size.width - 32,
                                     titleWidth + 84));
    button.frame = CGRectMake((hostView.bounds.size.width - pillWidth) / 2, hostView.bounds.size.height - 170, pillWidth, 44);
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
    close.frame = CGRectMake(pillWidth - 32, 9, 26, 26);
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
    // The frames are only needed while the pill can still render a
    // video from them; do not hold them until the next big win.
    if (!self.saveSheetView) self.gifFrames = nil;
    [UIView animateWithDuration:0.25 animations:^{ button.alpha = 0; }
                     completion:^(BOOL f) { [button removeFromSuperview]; }];
}

- (void)gifDownloadTapped {
    if (!self.gifURL || !self.host) return;
    // Saving offers both formats: the GIF (already built and already
    // in the gallery) or a short video rendered from the same frames.
    // Styled card in the app's design language, never a stock
    // action sheet.
    [self.saveSheetView removeFromSuperview];
    UIView *hostView = self.host.viewIfLoaded;
    if (!hostView) return;
    UIView *overlay = [[UIView alloc] initWithFrame:hostView.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth |
        UIViewAutoresizingFlexibleHeight;
    // The dismiss tap lives on a backdrop BEHIND the card, never on
    // the overlay that contains it: a recognizer on the container
    // also receives touches that land on the card's buttons, cancels
    // their touch, and dismisses the sheet instead of saving. With
    // the backdrop as a sibling under the card, taps outside the
    // card hit the backdrop and dismiss, while taps on the card and
    // its GIF / Video / Cancel buttons reach only the card.
    UIView *backdrop = [[UIView alloc] initWithFrame:overlay.bounds];
    backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth |
        UIViewAutoresizingFlexibleHeight;
    [backdrop addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(saveSheetDismissTapped)]];
    [overlay addSubview:backdrop];
    UIColor *gold = [EZTheme goldColor];
    CGFloat cardWidth = MIN(320, hostView.bounds.size.width - 48);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(
        (hostView.bounds.size.width - cardWidth) / 2,
        hostView.bounds.size.height - 252, cardWidth, 196)];
    card.backgroundColor = [UIColor colorWithRed:0.063 green:0.075
                                            blue:0.122 alpha:1.0];
    card.layer.cornerRadius = 20;
    card.layer.borderWidth = 1;
    card.layer.borderColor = [gold colorWithAlphaComponent:0.6].CGColor;
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
        UIViewAutoresizingFlexibleRightMargin |
        UIViewAutoresizingFlexibleTopMargin;
    UILabel *title = [[UILabel alloc] initWithFrame:
        CGRectMake(16, 14, cardWidth - 32, 26)];
    title.text = BRWinLoc(@"BRSlot.Win.SaveTitle", @"Save your win");
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    title.textColor = [UIColor whiteColor];
    title.textAlignment = NSTextAlignmentCenter;
    [card addSubview:title];
    NSArray<NSString *> *titles = @[
        BRWinLoc(@"BRSlot.Win.SaveGIF", @"GIF"),
        BRWinLoc(@"BRSlot.Win.SaveVideo", @"Video"),
        BRWinLoc(@"BRSlot.Win.Cancel", @"Cancel")];
    SEL actions[3] = {@selector(saveSheetGIFTapped),
                      @selector(saveSheetVideoTapped),
                      @selector(saveSheetDismissTapped)};
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIButton *choice = [UIButton buttonWithType:UIButtonTypeSystem];
        [choice setTitle:titles[i] forState:UIControlStateNormal];
        choice.titleLabel.font = [UIFont systemFontOfSize:16
                                                   weight:UIFontWeightBold];
        [choice setTitleColor:gold forState:UIControlStateNormal];
        choice.layer.cornerRadius = 14;
        choice.layer.borderWidth = 1;
        choice.layer.borderColor =
            [gold colorWithAlphaComponent:0.45].CGColor;
        choice.frame = CGRectMake(16, 50 + i * 48, cardWidth - 32, 40);
        [choice addTarget:self action:actions[i]
            forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:choice];
    }
    [overlay addSubview:card];
    [hostView addSubview:overlay];
    self.saveSheetView = overlay;
}

- (void)saveSheetDismissTapped {
    [self.saveSheetView removeFromSuperview];
    self.saveSheetView = nil;
    if (!self.gifButton) self.gifFrames = nil;
}

- (void)saveSheetGIFTapped {
    NSURL *url = self.gifURL;
    [self saveSheetDismissTapped];
    [self shareWinFile:url];
}

- (void)saveSheetVideoTapped {
    // Copy the frames first: dismissing may release them when the
    // pill already auto-dismissed under the sheet.
    [self shareWinVideo];
    [self saveSheetDismissTapped];
}

- (void)shareWinFile:(NSURL *)url {
    if (!url || !self.host) return;
    id shareItem = EZShareItemForFilePath(url.path) ?: (id)url;
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[shareItem] applicationActivities:nil];
    // The pill auto-dismisses after 15s; a nil popover source
    // crashes on iPad, so fall back to the host view's center.
    UIView *anchor = self.gifButton ?: self.host.viewIfLoaded;
    share.popoverPresentationController.sourceView = anchor;
    share.popoverPresentationController.sourceRect = self.gifButton
        ? self.gifButton.bounds
        : CGRectMake(CGRectGetMidX(anchor.bounds),
                     CGRectGetMidY(anchor.bounds), 1, 1);
    [self.host presentViewController:share animated:YES completion:nil];
}

- (void)shareWinVideo {
    if (self.videoURL) { [self shareWinFile:self.videoURL]; return; }
    NSArray<UIImage *> *frames = [self.gifFrames copy];
    if (frames.count < 2) return;
    NSString *videoName = [self videoFileName];
    NSUInteger generation = self.captureGeneration;
    [self buildWinVideoWithFrames:frames completion:^(NSURL *url) {
        if (!url || generation != self.captureGeneration) return;
        self.videoURL = url;
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (data) EZPhotoGallerySaveWithOrigin(data, videoName, @"generated");
        [self shareWinFile:url];
    }];
}

/// Renders the captured celebration frames as a short H.264 video,
/// each frame held for the same 0.55s it shows in the GIF.
- (void)buildWinVideoWithFrames:(NSArray<UIImage *> *)frames
                     completion:(void (^)(NSURL * _Nullable url))completion {
    NSString *uniqueVideoName = [NSString stringWithFormat:@"%@-%lu.mp4",
        self.fileBaseName, (unsigned long)self.captureGeneration];
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:uniqueVideoName]];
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
    if (![writer startWriting]) { if (completion) completion(nil); return; }
    [writer startSessionAtSourceTime:kCMTimeZero];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CMTime frameDuration = CMTimeMake(55, 100);
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        for (NSUInteger i = 0; i < frames.count; i++) {
            // A failed writer (disk full) never becomes ready; the
            // old unbounded wait spun this thread forever and the
            // tap silently did nothing.
            while (!input.readyForMoreMediaData) {
                if (writer.status == AVAssetWriterStatusFailed ||
                    writer.status == AVAssetWriterStatusCancelled) break;
                [NSThread sleepForTimeInterval:0.01];
            }
            if (writer.status == AVAssetWriterStatusFailed ||
                writer.status == AVAssetWriterStatusCancelled) break;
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
            BOOL appended = [adaptor appendPixelBuffer:buffer
                withPresentationTime:CMTimeMultiply(frameDuration, (int32_t)i)];
            CVPixelBufferRelease(buffer);
            if (!appended) break;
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
