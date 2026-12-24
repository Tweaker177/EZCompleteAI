#import "BRWinGIFRecorder.h"
#import "EZTheme.h"
#import "BRSlotChatBar.h"
#import "helpers.h"
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>

#define BRWinLoc(key, en) NSLocalizedStringWithDefaultValue(key, nil, NSBundle.mainBundle, en, nil)

@interface BRWinGIFRecorder ()
@property (nonatomic, weak) UIViewController *host;
@property (nonatomic, strong) NSMutableArray<UIImage *> *gifFrames;
@property (nonatomic, strong) UIButton *gifButton;
@property (nonatomic, strong) NSURL *gifURL;
@property (nonatomic, strong) NSURL *videoURL;
// Full-spin replay capture (beginSpinCapture -> captureCelebration).
@property (nonatomic, strong) NSMutableArray<NSData *> *replayFrames;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *replayTimes;
@property (nonatomic, assign) BOOL replayCapturing;
@property (nonatomic, assign) NSUInteger replayPendingEncodes;
@property (nonatomic, strong) dispatch_queue_t replayEncodeQueue;
@property (nonatomic, strong) NSDate *replayStart;
@property (nonatomic, assign) NSTimeInterval replayCelebrationAt;
@property (nonatomic, assign) BOOL replayFinalizing;
@property (nonatomic, assign) NSUInteger replayGeneration;
@property (nonatomic, strong) NSURL *replayURL;
// The last completed/pending win, kept apart from the rolling spin
// capture: the next spin (free spins auto-start ~2.5s after a big
// win) resets the rolling capture, and that reset used to wipe the
// celebration frames before the player tapped Save -> Video, so the
// video silently never built. These survive a spin reset.
@property (nonatomic, strong) NSArray<UIImage *> *savedWinFrames;
@property (nonatomic, strong) NSArray<NSData *> *savedReplayFrames;
@property (nonatomic, strong) NSArray<NSNumber *> *savedReplayTimes;
@property (nonatomic, assign) NSTimeInterval savedReplayCelebrationAt;
@property (nonatomic, assign) NSUInteger savedReplayToken;
@property (nonatomic, assign) NSUInteger savedWinToken;
@property (nonatomic, strong) UIButton *replayButton;
@property (nonatomic, strong) UIView *replayOverlay;
@property (nonatomic, strong) NSTimer *replayPlayTimer;
@property (nonatomic, strong) AVAudioEngine *cueEngine;
// Previous win's temp files, kept one generation so a share sheet
// still holding one does not lose it; deleted on the next win.
@property (nonatomic, strong) NSArray<NSURL *> *retiredWinURLs;
@end

@implementation BRWinGIFRecorder

- (instancetype)initWithHostViewController:(UIViewController *)hostViewController
                              fileBaseName:(NSString *)fileBaseName {
    self = [super init];
    if (self) {
        _host = hostViewController;
        _fileBaseName = [fileBaseName copy];
        _replayEncodeQueue = dispatch_queue_create("ez.winreplay.encode",
                                                   DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)reset {
    // A celebration was still finalizing when the next spin started
    // (free spins): finalize that replay from copies now instead of
    // letting the reset below discard it — that is how the replay
    // video vanished entirely on free-spin big wins.
    if (self.replayFinalizing) {
        // Encodes append to these captured arrays on the serial
        // encode queue, so queueing behind them drains the tail
        // the old code discarded (pending frames were invalidated
        // by the generation bump below, and a capture with <8
        // landed frames lost its replay entirely).
        NSMutableArray<NSData *> *frames = self.replayFrames;
        NSMutableArray<NSNumber *> *times = self.replayTimes;
        NSTimeInterval celebrationAt = self.replayCelebrationAt;
        NSUInteger tokenAtReset = self.savedReplayToken;
        NSUInteger landed;
        @synchronized (frames) { landed = frames.count; }
        if (landed + self.replayPendingEncodes >= 8) {
            dispatch_async(self.replayEncodeQueue, ^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSUInteger count;
                    @synchronized (frames) { count = frames.count; }
                    if (tokenAtReset != self.savedReplayToken || count < 8) return;
                    [self stashReplayFrames:frames times:times
                              celebrationAt:celebrationAt clearStart:NO];
                    if (self.host.viewIfLoaded.window) [self showReplayButton];
                });
            });
        }
    }
    // Invalidate any finalizer/build still in flight for the
    // previous capture so it cannot act on the next one.
    self.replayGeneration += 1;
    [self.gifButton removeFromSuperview];
    self.gifButton = nil;
    [self.replayButton removeFromSuperview];
    self.replayButton = nil;
    [self stopReplayPlayback];
    self.replayCapturing = NO;
    self.replayPendingEncodes = 0;
    self.replayFrames = nil;
    self.replayTimes = nil;
    self.replayStart = nil;
    self.replayFinalizing = NO;
    // gifURL/videoURL/replayURL and the saved* frames deliberately
    // survive: they are the last win the player may still save.
    // captureCelebration replaces them on the next big win.
    self.gifFrames = nil;
}

#pragma mark - Full-spin replay capture

/// Rolling capture from the spin press. Up to ~4fps at 360pt wide,
/// JPEG in memory, capped at 90 frames (~13s at full rate — longer
/// bonus sequences keep their opening spin and stops; the
/// celebration GIF still covers the tail). The first frame is taken
/// synchronously, before the reels move, so the replay opens on the
/// previous board exactly as the player saw it when they pressed
/// SPIN.
///
/// The snapshot itself is the expensive part: drawing the whole live
/// hierarchy with afterScreenUpdates:YES on the main thread, every
/// 0.14s, on every machine. At a fixed 7fps that blocked the runloop
/// hard enough that every machine's reveal played in slow motion —
/// the capture was eating the frames the reels needed. So the rate
/// adapts to what a snapshot actually costs on this device: the
/// next capture is scheduled at least 6x the last snapshot's cost
/// later (capture stays under ~a seventh of the main thread), and
/// the JPEG encode runs off the main thread entirely. The replay
/// gets choppier on a slow phone instead of the reveal and the
/// spin button getting slower.
- (void)beginSpinCapture {
    [self reset];
    self.replayFrames = [NSMutableArray array];
    self.replayTimes = [NSMutableArray array];
    self.replayStart = [NSDate date];
    self.replayCelebrationAt = 0;
    self.replayCapturing = YES;
    NSTimeInterval cost = [self replaySnapshot];
    [self scheduleNextReplayCaptureAfterCost:cost
                                  generation:self.replayGeneration];
}

- (void)scheduleNextReplayCaptureAfterCost:(NSTimeInterval)cost
                                generation:(NSUInteger)generation {
    NSTimeInterval delay = MAX(0.22, MIN(1.2, cost * 6.0));
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        // Stop at the frame cap, past the longest replay we will
        // ever offer, or once the machine leaves the screen — a
        // losing spin captures the full window with no other stop
        // path, and leaving mid-spin must not keep photographing.
        NSUInteger landed = 0;
        if (self) @synchronized (self.replayFrames) { landed = self.replayFrames.count; }
        if (!self || generation != self.replayGeneration ||
            !self.replayCapturing ||
            landed + self.replayPendingEncodes >= 90 ||
            -[self.replayStart timeIntervalSinceNow] > 16) {
            if (self && generation == self.replayGeneration)
                self.replayCapturing = NO;
            return;
        }
        // A modal over the machine or an encode backlog pauses
        // snapshots, not the capture: keep scheduling so the replay
        // resumes instead of truncating at the interruption.
        if (!self.host.viewIfLoaded.window || self.replayPendingEncodes >= 3) {
            [self scheduleNextReplayCaptureAfterCost:0 generation:generation];
            return;
        }
        NSTimeInterval nextCost = [self replaySnapshot];
        [self scheduleNextReplayCaptureAfterCost:nextCost
                                      generation:generation];
    });
}

/// Takes one frame; returns how long the main-thread snapshot took,
/// which is what the adaptive schedule above keys off.
- (NSTimeInterval)replaySnapshot {
    UIView *hostView = self.host.viewIfLoaded;
    if (!hostView || !hostView.window) return 0;
    NSTimeInterval began = CACurrentMediaTime();
    // Never photograph our own Save/Replay pills into the replay.
    BOOL gifHidden = self.gifButton.hidden, replayHidden = self.replayButton.hidden;
    self.gifButton.hidden = YES;
    self.replayButton.hidden = YES;
    UIImage *frame = [self snapshotOfHostView:hostView targetWidth:360 scale:1.0];
    self.gifButton.hidden = gifHidden;
    self.replayButton.hidden = replayHidden;
    NSTimeInterval cost = CACurrentMediaTime() - began;
    if (!frame) return cost;
    // Encode off the main thread, in capture order (serial queue);
    // the timestamp is the moment the frame was taken, not encoded.
    NSTimeInterval takenAt = -[self.replayStart timeIntervalSinceNow];
    NSUInteger generation = self.replayGeneration;
    NSMutableArray<NSData *> *frames = self.replayFrames;
    NSMutableArray<NSNumber *> *times = self.replayTimes;
    self.replayPendingEncodes += 1;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.replayEncodeQueue, ^{
        NSData *jpeg = UIImageJPEGRepresentation(frame, 0.72);
        // Append to the captured arrays here, in encode order: a
        // reset that interrupts finalizing drains this queue and
        // stashes these arrays, tail included.
        if (jpeg && frames && times) {
            @synchronized (frames) {
                [frames addObject:jpeg];
                [times addObject:@(takenAt)];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || generation != self.replayGeneration) return;
            if (self.replayPendingEncodes > 0)
                self.replayPendingEncodes -= 1;
        });
    });
    return cost;
}

/// The celebration landed: stop rolling (the celebration capture
/// photographs the same hierarchy every 0.28s; running both loops
/// doubled the main-thread load during the celebration itself),
/// then finalize once pending encodes drain.
/// Called from captureCelebration; a no-op when no spin capture is
/// rolling (free-spin session totals, hosts that never began one).
- (void)finishSpinCaptureAfterCelebration {
    if (self.replayFinalizing) return;
    if (!self.replayStart) return; // no spin capture rolling
    // No 8-frame floor here: a fast spin crosses it during the
    // celebration tail. The floor is checked at finalize time.
    self.replayFinalizing = YES;
    self.replayCapturing = NO;
    self.replayCelebrationAt = -[self.replayStart timeIntervalSinceNow];
    NSUInteger generation = self.replayGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || generation != self.replayGeneration ||
            !self.replayFinalizing) return;
        self.replayCapturing = NO;
        [self finalizeReplayCaptureGeneration:generation attempts:0];
    });
}

/// Encodes run off the main thread now, so the last frames may
/// still be in flight when capture stops; wait briefly for them to
/// land before copying the frame list, or the replay loses its
/// tail (and a near-floor capture could build from <8 frames).
- (void)finalizeReplayCaptureGeneration:(NSUInteger)generation
                               attempts:(NSUInteger)attempts {
    if (generation != self.replayGeneration || !self.replayFinalizing)
        return;
    if (self.replayPendingEncodes > 0 && attempts < 20) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.1 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            [self finalizeReplayCaptureGeneration:generation
                                         attempts:attempts + 1];
        });
        return;
    }
    NSUInteger landed;
    @synchronized (self.replayFrames) { landed = self.replayFrames.count; }
    if (landed < 8) {
        self.replayFinalizing = NO;
        self.replayStart = nil; // consumed; never re-finalize it
        return;
    }
    [self stashAndBuildSavedReplay];
    [self showReplayButton];
}

/// Copy the rolling capture into the saved-win slots (immune to the
/// next spin's reset) and build its video from the copies.
- (void)stashAndBuildSavedReplay {
    [self stashReplayFrames:self.replayFrames times:self.replayTimes
              celebrationAt:self.replayCelebrationAt clearStart:YES];
}

- (void)stashReplayFrames:(NSArray<NSData *> *)frames
                    times:(NSArray<NSNumber *> *)times
            celebrationAt:(NSTimeInterval)celebrationAt
               clearStart:(BOOL)clearStart {
    // The capture is stashed now; the next spin's reset must not
    // treat it as still finalizing and encode the replay a second
    // time over the next reveal. Clearing replayStart also stops a
    // later session-total celebration re-finalizing this capture.
    self.replayFinalizing = NO;
    if (clearStart) self.replayStart = nil;
    @synchronized (frames) {
        self.savedReplayFrames = [frames copy];
        self.savedReplayTimes = [times copy];
    }
    self.savedReplayCelebrationAt = celebrationAt;
    self.savedReplayToken += 1;
    [self buildReplayVideoWithFrames:self.savedReplayFrames
                               times:self.savedReplayTimes
                       celebrationAt:self.savedReplayCelebrationAt
                               token:self.savedReplayToken
                        includeAudio:YES];
}

- (NSString *)replayFileName {
    return [[self.fileBaseName stringByAppendingString:@"-replay"] stringByAppendingPathExtension:@"mp4"];
}

/// Frame times with wall-clock gaps collapsed: backgrounding the
/// app mid-spin pauses the capture timer but not the clock, so raw
/// times can carry a minutes-long hole (and the exported PCM and
/// in-app playback scaled with it). Gaps over 0.42s collapse to
/// 0.42s, the whole timeline is capped at ~15s, and the celebration
/// moment is mapped onto the collapsed timeline.
- (NSArray<NSNumber *> *)normalizedReplayTimes:(NSArray<NSNumber *> *)times
                               celebrationAt:(NSTimeInterval)celebrationAt
                        mappedCelebrationAt:(NSTimeInterval *)mappedCelebrationAt {
    NSMutableArray<NSNumber *> *normalized =
        [NSMutableArray arrayWithCapacity:times.count];
    NSTimeInterval offset = 0, previous = 0, previousNormalized = 0;
    NSTimeInterval mapped = celebrationAt;
    for (NSUInteger i = 0; i < times.count; i++) {
        NSTimeInterval t = times[i].doubleValue;
        NSTimeInterval gap = t - previous;
        if (i > 0 && gap > 0.42) offset += gap - 0.42;
        NSTimeInterval normalizedT = t - offset;
        if (celebrationAt >= previous && celebrationAt <= t) {
            // Map proportionally inside this interval. Subtracting
            // the whole collapsed offset put a celebration early in
            // a long gap before the previous frame on the timeline.
            NSTimeInterval collapsedGap = normalizedT - previousNormalized;
            double fraction = gap > 0 ? (celebrationAt - previous) / gap : 0;
            mapped = previousNormalized + collapsedGap * fraction;
        }
        [normalized addObject:@(normalizedT)];
        previous = t;
        previousNormalized = normalizedT;
    }
    if (celebrationAt > previous) mapped = celebrationAt - offset;
    NSTimeInterval last = normalized.lastObject.doubleValue;
    if (last > 15.2) {
        double scale = 15.2 / last;
        for (NSUInteger i = 0; i < normalized.count; i++)
            normalized[i] = @(normalized[i].doubleValue * scale);
        mapped *= scale;
        last = 15.2;
    }
    if (mappedCelebrationAt)
        *mappedCelebrationAt = MIN(MAX(mapped, 0), last);
    return [normalized copy];
}

/// Encodes the captured frames at their real timestamps — the spin
/// takes as long in the replay as it took on the machine, reel stops
/// land when they landed — brands each frame, saves to the gallery.
- (void)buildReplayVideoWithFrames:(NSArray<NSData *> *)frames
                             times:(NSArray<NSNumber *> *)rawTimes
                     celebrationAt:(NSTimeInterval)celebrationAt
                             token:(NSUInteger)token
                      includeAudio:(BOOL)includeAudio {
    NSTimeInterval mappedCelebration = 0;
    NSArray<NSNumber *> *times = [self normalizedReplayTimes:rawTimes
                                              celebrationAt:celebrationAt
                                       mappedCelebrationAt:&mappedCelebration];
    if (frames.count < 8) return;
    NSString *name = [self replayFileName];
    // Unique temp file per build: two builds sharing one path could
    // clobber each other, and a stale build must not resurrect its
    // URL into the next spin's Save sheet (generation check below).
    NSString *tempName = [NSString stringWithFormat:@"%@-%@.mp4",
        name.stringByDeletingPathExtension, NSUUID.UUID.UUIDString];
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tempName]];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    UIImage *first = [UIImage imageWithData:frames.firstObject];
    NSInteger width = (NSInteger)CGImageGetWidth(first.CGImage) & ~1;
    NSInteger height = (NSInteger)CGImageGetHeight(first.CGImage) & ~1;
    if (!first || width < 2 || height < 2) return;
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url fileType:AVFileTypeMPEG4 error:nil];
    if (!writer) return;
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                    outputSettings:[self videoOutputSettingsWidth:width height:height]];
    input.expectsMediaDataInRealTime = NO;
    AVAssetWriterInputPixelBufferAdaptor *adaptor =
        [[AVAssetWriterInputPixelBufferAdaptor alloc] initWithAssetWriterInput:input
            sourcePixelBufferAttributes:[self pixelBufferAttributesWidth:width height:height]];
    if (![writer canAddInput:input]) return;
    [writer addInput:input];
    // The exported replay carries a machine music + SFX track (the
    // in-app relive re-synthesizes cues live; the file gets the same
    // timeline rendered offline into an AAC track).
    NSTimeInterval duration = MIN(times.lastObject.doubleValue + 0.8, 16.0);
    NSTimeInterval clampedCelebration = MIN(mappedCelebration, MAX(0, duration - 0.8));
    AVAssetWriterInput *audioInput =
        [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                           outputSettings:@{ AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                                                             AVSampleRateKey: @44100,
                                                             AVNumberOfChannelsKey: @1,
                                                             AVEncoderBitRateKey: @64000 }];
    audioInput.expectsMediaDataInRealTime = NO;
    BOOL hasAudio = includeAudio && [writer canAddInput:audioInput];
    if (hasAudio) [writer addInput:audioInput];
    if (![writer startWriting]) return;
    [writer startSessionAtSourceTime:kCMTimeZero];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *pcm = hasAudio ? [self replayAudioPCMWithDuration:duration
                                                    celebrationAt:clampedCelebration] : nil;
        NSUInteger audioFrames = pcm.length / sizeof(float);
        __block NSUInteger audioCursor = 0;
        __block BOOL writerFailed = NO;
        // Never spin forever waiting on a failed writer: if the
        // writer fails (disk full, encoder error) readyForMoreMediaData
        // can stay NO permanently, and the old loops retained self,
        // the frames and the PCM on a global-queue thread for good.
        BOOL (^waitReady)(AVAssetWriterInput *) = ^BOOL(AVAssetWriterInput *writerInput) {
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
            while (!writerInput.readyForMoreMediaData) {
                if (writer.status == AVAssetWriterStatusFailed ||
                    writer.status == AVAssetWriterStatusCancelled ||
                    [deadline timeIntervalSinceNow] < 0) {
                    writerFailed = YES;
                    return NO;
                }
                [NSThread sleepForTimeInterval:0.01];
            }
            return YES;
        };
        BOOL (^appendAudioUntil)(NSTimeInterval) = ^BOOL(NSTimeInterval until) {
            NSUInteger target = MIN(audioFrames, (NSUInteger)(until * 44100));
            while (audioCursor < target) {
                NSUInteger chunk = MIN((NSUInteger)4096, target - audioCursor);
                if (!waitReady(audioInput)) return NO;
                CMSampleBufferRef sample = [self audioSampleBufferFromPCM:pcm
                                                                frameOffset:audioCursor
                                                                 frameCount:chunk];
                if (!sample || ![audioInput appendSampleBuffer:sample]) {
                    if (sample) CFRelease(sample);
                    writerFailed = YES;
                    return NO;
                }
                CFRelease(sample);
                audioCursor += chunk;
            }
            return YES;
        };
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        NSUInteger appended = 0;
        for (NSUInteger i = 0; i < frames.count; i++) {
            if (!waitReady(input)) break;
            UIImage *image = [self brandedWinFrame:[UIImage imageWithData:frames[i]]];
            if (!image) continue;
            CVPixelBufferRef buffer = NULL;
            if (CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &buffer) != kCVReturnSuccess || !buffer) break;
            CVPixelBufferLockBaseAddress(buffer, 0);
            CGContextRef ctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(buffer),
                                                     (size_t)width, (size_t)height, 8,
                                                     CVPixelBufferGetBytesPerRow(buffer), rgb,
                                                     kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
            if (!ctx) { CVPixelBufferUnlockBaseAddress(buffer, 0); CVPixelBufferRelease(buffer); continue; }
            CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), image.CGImage);
            CGContextRelease(ctx);
            CVPixelBufferUnlockBaseAddress(buffer, 0);
            NSTimeInterval t = i < times.count ? times[i].doubleValue : i * 0.14;
            if (!appendAudioUntil(t)) { CVPixelBufferRelease(buffer); break; }
            if ([adaptor appendPixelBuffer:buffer
                      withPresentationTime:CMTimeMakeWithSeconds(t, 600)])
                appended += 1;
            CVPixelBufferRelease(buffer);
        }
        CGColorSpaceRelease(rgb);
        if (!writerFailed) appendAudioUntil(duration);
        if (writerFailed || appended < 8) {
            [writer cancelWriting];
            EZLogf(EZLogLevelError, @"WINREPLAY",
                   @"Replay video failed (appended %lu/%lu, writer %@)",
                   (unsigned long)appended, (unsigned long)frames.count,
                   writer.error.localizedDescription ?: @"no error");
            // The audio track is the usual suspect; one video-only
            // retry beats no replay video at all.
            if (includeAudio)
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (token == self.savedReplayToken)
                        [self buildReplayVideoWithFrames:frames times:rawTimes
                                           celebrationAt:celebrationAt
                                                   token:token includeAudio:NO];
                });
            return;
        }
        if (hasAudio) [audioInput markAsFinished];
        [input markAsFinished];
        [writer endSessionAtSourceTime:CMTimeMakeWithSeconds(duration, 600)];
        [writer finishWritingWithCompletionHandler:^{
            if (writer.status != AVAssetWriterStatusCompleted) {
                EZLogf(EZLogLevelError, @"WINREPLAY",
                       @"Replay video finish failed: %@",
                       writer.error.localizedDescription ?: @"unknown");
                if (includeAudio)
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (token == self.savedReplayToken)
                            [self buildReplayVideoWithFrames:frames times:rawTimes
                                               celebrationAt:celebrationAt
                                                       token:token includeAudio:NO];
                    });
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                // A newer celebration superseded this replay while it
                // encoded: do not auto-save the stale win over it.
                if (token != self.savedReplayToken) return;
                self.replayURL = url;
                if (self.host.viewIfLoaded.window) [self showReplayButton];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    NSData *data = [NSData dataWithContentsOfURL:url];
                    NSString *saved = data ? EZPhotoGallerySave(data, name) : nil;
                    if (!saved)
                        EZLogf(EZLogLevelError, @"WINREPLAY",
                               @"Replay video gallery save failed (%lu bytes)",
                               (unsigned long)data.length);
                });
            });
        }];
    });
}


#pragma mark - Exported replay audio track (machine music + SFX)

/// The machine's real theme file when it has one on disk: Classic and
/// Penny ship brainrot-theme1, Plunder its bonus song, Penguin caches
/// its streamed tracks. The synthesized-theme machines return nil and
/// get a per-machine synthesized loop below.
- (NSURL *)replayThemeURL {
    NSString *base = self.fileBaseName ?: @"";
    NSString *name = nil;
    if ([base hasPrefix:@"classic"] || [base hasPrefix:@"penny"]) name = @"brainrot-theme1";
    else if ([base hasPrefix:@"plunder"]) name = @"pb_bonus_song";
    if (name) {
        NSURL *url = [[NSBundle mainBundle] URLForResource:name withExtension:@"mp3" subdirectory:@"sounds"];
        return url ?: [[NSBundle mainBundle] URLForResource:name withExtension:@"mp3"];
    }
    if ([base hasPrefix:@"penguin"]) {
        NSURL *caches = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory
                                                                 inDomains:NSUserDomainMask].firstObject;
        for (NSString *file in @[@"penguin-parade-theme.m4a", @"penguin-parade-theme-2.m4a"]) {
            NSURL *url = [caches URLByAppendingPathComponent:file];
            if ([[NSFileManager defaultManager] fileExistsAtPath:url.path]) return url;
        }
    }
    return nil;
}

/// Renders the whole replay soundtrack offline as mono float PCM at
/// 44.1kHz: machine music underneath (real theme file looped/trimmed,
/// or a synthesized pentatonic loop keyed to the machine), with the
/// spin whoosh, reel-stop clicks and win fanfare mixed on the same
/// timeline the in-app relive plays them.
- (NSData *)replayAudioPCMWithDuration:(NSTimeInterval)duration
                         celebrationAt:(NSTimeInterval)celebrationAt {
    duration = MIN(duration, 16.0);
    const double rate = 44100;
    NSUInteger total = (NSUInteger)MAX(1.0, duration * rate);
    NSMutableData *data = [NSMutableData dataWithLength:total * sizeof(float)];
    float *mix = data.mutableBytes;

    // Music bed.
    NSURL *themeURL = [self replayThemeURL];
    BOOL musicRendered = NO;
    if (themeURL) {
        AVAudioFile *file = [[AVAudioFile alloc] initForReading:themeURL error:nil];
        if (file && file.length > 0) {
            AVAudioFrameCount want = (AVAudioFrameCount)MIN((double)file.length,
                                                            file.processingFormat.sampleRate * (duration + 1));
            AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat
                                                                      frameCapacity:want];
            if ([file readIntoBuffer:buffer frameCount:want error:nil] && buffer.frameLength > 0) {
                double srcRate = file.processingFormat.sampleRate;
                NSUInteger channels = buffer.format.channelCount;
                for (NSUInteger i = 0; i < total; i++) {
                    double srcPos = fmod((double)i / rate * srcRate, (double)buffer.frameLength);
                    NSUInteger idx = (NSUInteger)srcPos;
                    double sample = 0;
                    for (NSUInteger c = 0; c < channels; c++) sample += buffer.floatChannelData[c][idx];
                    mix[i] += (float)(sample / MAX(1, (NSInteger)channels) * 0.30);
                }
                musicRendered = YES;
            }
        }
    }
    if (!musicRendered) {
        // Synthesized loop, keyed per machine: root + tempo differ so
        // Mandarin doesn't sound like Nitro.
        NSString *base = self.fileBaseName ?: @"";
        double root = 220; double step = 0.24;
        if ([base hasPrefix:@"golden-mandarin"]) { root = 293.66; step = 0.27; }
        else if ([base hasPrefix:@"phoenix"]) { root = 392; step = 0.27; }
        else if ([base hasPrefix:@"lucky-gat"]) { root = 261.63; step = 0.25; }
        else if ([base hasPrefix:@"safari"]) { root = 220; step = 0.22; }
        else if ([base hasPrefix:@"starlight"]) { root = 220; step = 0.19; }
        else if ([base hasPrefix:@"nitro"]) { root = 164.81; step = 0.17; }
        else if ([base hasPrefix:@"penguin"]) { root = 523.25; step = 0.26; }
        static const double scale[] = {1, 9.0/8, 5.0/4, 3.0/2, 5.0/3, 2, 3.0/2, 5.0/4};
        NSUInteger stepFrames = (NSUInteger)(step * rate);
        for (NSUInteger i = 0; i < total; i++) {
            NSUInteger stepIndex = i / stepFrames;
            double p = (double)(i % stepFrames) / stepFrames;
            double hz = root * scale[stepIndex % 8];
            double env = exp(-3.0 * p);
            double note = sin(2 * M_PI * hz * i / rate) + 0.35 * sin(4 * M_PI * hz * i / rate);
            double bass = sin(2 * M_PI * (root / 2) * i / rate) * 0.5;
            mix[i] += (float)((note * env * 0.14) + bass * 0.05);
        }
    }

    // SFX on the replay timeline (same cues as the in-app relive).
    void (^addTone)(NSTimeInterval, double, double, double, double) =
        ^(NSTimeInterval at, double fromHz, double toHz, double length, double noiseAmp) {
            NSUInteger start = (NSUInteger)(at * rate);
            NSUInteger count = (NSUInteger)(length * rate);
            double phase = 0;
            for (NSUInteger i = 0; i < count && start + i < total; i++) {
                double p = (double)i / count;
                double hz = fromHz + (toHz - fromHz) * p;
                phase += 2 * M_PI * hz / rate;
                double env = sin(M_PI * p);
                double noise = noiseAmp * ((double)arc4random() / UINT32_MAX * 2 - 1) * (1 - p);
                mix[start + i] += (float)((sin(phase) * 0.6 + noise) * env * 0.5);
            }
        };
    addTone(0, 180, 720, 0.55, 0.35);                       // spin whoosh
    NSTimeInterval spinEnd = celebrationAt > 0.5 ? celebrationAt : duration - 0.8;
    for (NSInteger i = 0; i < 5; i++)                       // reel stops
        addTone(spinEnd * (0.35 + 0.13 * i), 900 - i * 90, 500 - i * 60, 0.09, 0.15);
    if (celebrationAt > 0) {                                // win fanfare
        NSArray<NSNumber *> *notes = @[@523.25, @659.25, @783.99, @1046.5];
        for (NSUInteger i = 0; i < notes.count; i++)
            addTone(celebrationAt + i * 0.13, notes[i].doubleValue, notes[i].doubleValue, 0.32, 0);
    }

    // Fade the tail and soft-clip so music + fanfare never crackle.
    NSUInteger fade = (NSUInteger)(0.6 * rate);
    for (NSUInteger i = 0; i < total; i++) {
        double sample = tanh(mix[i]);
        if (i > total - fade) sample *= (double)(total - i) / fade;
        mix[i] = (float)sample;
    }
    return data;
}

- (CMSampleBufferRef)audioSampleBufferFromPCM:(NSData *)pcm
                                  frameOffset:(NSUInteger)frameOffset
                                   frameCount:(NSUInteger)frameCount {
    AudioStreamBasicDescription asbd = {0};
    asbd.mSampleRate = 44100;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket = sizeof(float);
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = sizeof(float);
    asbd.mChannelsPerFrame = 1;
    asbd.mBitsPerChannel = 32;
    CMAudioFormatDescriptionRef format = NULL;
    if (CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &asbd, 0, NULL, 0, NULL, NULL, &format) != noErr)
        return NULL;
    size_t bytes = frameCount * sizeof(float);
    void *copy = malloc(bytes);
    memcpy(copy, (const float *)pcm.bytes + frameOffset, bytes);
    CMBlockBufferRef block = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, copy, bytes,
                                                         kCFAllocatorMalloc, NULL, 0, bytes, 0, &block);
    CMSampleBufferRef sample = NULL;
    if (status == noErr) {
        CMSampleTimingInfo timing = { CMTimeMake(1, 44100),
                                      CMTimeMake((int64_t)frameOffset, 44100),
                                      kCMTimeInvalid };
        status = CMSampleBufferCreate(kCFAllocatorDefault, block, true, NULL, NULL, format,
                                      (CMItemCount)frameCount, 1, &timing, 0, NULL, &sample);
    }
    if (block) CFRelease(block);
    CFRelease(format);
    return status == noErr ? sample : NULL;
}

#pragma mark - Replay playback (relive it)

- (void)showReplayButton {
    UIView *hostView = self.host.viewIfLoaded;
    if (!hostView || !hostView.window) return;
    [self.replayButton removeFromSuperview];
    UIColor *gold = [EZTheme goldColor];
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
    [button setTitle:[@" " stringByAppendingString:BRWinLoc(@"BRSlot.Win.Replay", @"Replay")] forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    [button setTitleColor:gold forState:UIControlStateNormal];
    button.tintColor = gold;
    button.backgroundColor = [[UIColor colorWithRed:0.063 green:0.075 blue:0.122 alpha:1.0] colorWithAlphaComponent:0.92];
    button.layer.cornerRadius = 22;
    button.layer.borderWidth = 1;
    button.layer.borderColor = [gold colorWithAlphaComponent:0.6].CGColor;
    // Above the Save Win pill, clear of the reels' win line.
    button.frame = CGRectMake((hostView.bounds.size.width - 210) / 2, hostView.bounds.size.height - 226, 210, 44);
    button.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
    [button addTarget:self action:@selector(replayTapped) forControlEvents:UIControlEventTouchUpInside];
    [hostView addSubview:button];
    self.replayButton = button;
    button.alpha = 0;
    [UIView animateWithDuration:0.3 animations:^{ button.alpha = 1; }];
    __weak UIButton *weakButton = button;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (weakSelf.replayButton && weakSelf.replayButton == weakButton) {
            [UIView animateWithDuration:0.25 animations:^{ weakButton.alpha = 0; }
                             completion:^(BOOL f) { [weakButton removeFromSuperview]; }];
            weakSelf.replayButton = nil;
        }
    });
}

/// Plays the captured spin back full-screen at real speed: previous
/// board, spin, stops, celebration — with the sound cues re-played
/// on the same timeline (spin whoosh, reel-stop clicks through the
/// middle of the spin, win arpeggio as the celebration lands).
/// iOS gives no way to record the app's own audio output, so the
/// cues are re-synthesized here, and the same music/SFX timeline is
/// rendered into the exported replay video's audio track.
/// Tap anywhere to close.
- (void)replayTapped {
    UIView *hostView = self.host.viewIfLoaded;
    if (!hostView || self.savedReplayFrames.count < 2) return;
    [self stopReplayPlayback];
    UIView *overlay = [[UIView alloc] initWithFrame:hostView.bounds];
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.94];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UIImageView *imageView = [[UIImageView alloc] initWithFrame:overlay.bounds];
    imageView.contentMode = UIViewContentModeScaleAspectFit;
    imageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    imageView.tag = 1;
    [overlay addSubview:imageView];
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(0, 24, overlay.bounds.size.width, 28)];
    label.text = BRWinLoc(@"BRSlot.Win.Replay", @"Replay");
    label.textAlignment = NSTextAlignmentCenter;
    label.textColor = [EZTheme goldColor];
    label.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [overlay addSubview:label];
    [overlay addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(stopReplayPlayback)]];
    [hostView addSubview:overlay];
    self.replayOverlay = overlay;
    NSArray<NSData *> *frames = self.savedReplayFrames;
    NSTimeInterval celebrationAt = 0;
    NSArray<NSNumber *> *times = [self normalizedReplayTimes:self.savedReplayTimes
                                              celebrationAt:self.savedReplayCelebrationAt
                                       mappedCelebrationAt:&celebrationAt];
    NSDate *playStart = [NSDate date];
    [self playCueWhoosh];
    __block NSUInteger nextClick = 0;
    __block BOOL fanfarePlayed = NO;
    __block NSInteger lastShownIdx = -1;
    // Reel stops spread across the spin portion of the timeline.
    NSTimeInterval spinEnd = celebrationAt > 0.5 ? celebrationAt : times.lastObject.doubleValue;
    __weak typeof(self) weakSelf = self;
    self.replayPlayTimer = [NSTimer scheduledTimerWithTimeInterval:0.03 repeats:YES block:^(NSTimer *timer) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.replayOverlay) { [timer invalidate]; return; }
        NSTimeInterval t = -[playStart timeIntervalSinceNow];
        NSUInteger idx = 0;
        while (idx + 1 < times.count && times[idx + 1].doubleValue <= t) idx++;
        if ((NSInteger)idx != lastShownIdx) {
            lastShownIdx = (NSInteger)idx;
            UIImageView *iv = [self.replayOverlay viewWithTag:1];
            iv.image = [UIImage imageWithData:frames[idx]];
        }
        while (nextClick < 5 && t >= spinEnd * (0.35 + 0.13 * nextClick)) {
            [self playCueClick:(NSInteger)nextClick];
            nextClick++;
        }
        if (!fanfarePlayed && celebrationAt > 0 && t >= celebrationAt) {
            fanfarePlayed = YES;
            [self playCueFanfare];
        }
        if (t > times.lastObject.doubleValue + 0.8) [self stopReplayPlayback];
    }];
}

- (void)stopReplayPlayback {
    [self.replayPlayTimer invalidate];
    self.replayPlayTimer = nil;
    [self.replayOverlay removeFromSuperview];
    self.replayOverlay = nil;
    [self.cueEngine stop];
    self.cueEngine = nil;
}

#pragma mark - Replay sound cues (synthesized)

- (AVAudioPlayerNode *)cuePlayer {
    if (!BRSlotSoundEnabled()) return nil;
    if (!self.cueEngine) {
        self.cueEngine = [[AVAudioEngine alloc] init];
        AVAudioPlayerNode *node = [[AVAudioPlayerNode alloc] init];
        [self.cueEngine attachNode:node];
        [self.cueEngine connect:node to:self.cueEngine.mainMixerNode format:nil];
        node.volume = 0.5;
        if (![self.cueEngine startAndReturnError:nil]) {
            self.cueEngine = nil;
            return nil;
        }
        // Stash the node on the engine via associated storage is
        // overkill; one node per engine, found through outputNode
        // connections is not public — keep it simple below.
        objc_setAssociatedObject(self.cueEngine, "ezCueNode", node, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return objc_getAssociatedObject(self.cueEngine, "ezCueNode");
}

- (void)scheduleToneFrom:(double)fromHz to:(double)toHz duration:(double)duration noise:(double)noiseAmp {
    AVAudioPlayerNode *node = [self cuePlayer];
    if (!node) return;
    AVAudioFormat *format = [node outputFormatForBus:0];
    double rate = format.sampleRate > 0 ? format.sampleRate : 44100;
    AVAudioFrameCount count = (AVAudioFrameCount)(rate * duration);
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:count];
    buffer.frameLength = count;
    if (count == 0 || !buffer.floatChannelData || !buffer.floatChannelData[0]) return;
    double phase = 0;
    for (AVAudioFrameCount i = 0; i < count; i++) {
        double p = (double)i / count;
        double hz = fromHz + (toHz - fromHz) * p;
        phase += 2 * M_PI * hz / rate;
        double env = sin(M_PI * p);
        double noise = noiseAmp * ((double)arc4random() / UINT32_MAX * 2 - 1) * (1 - p);
        float sample = (float)((sin(phase) * 0.6 + noise) * env);
        // The mixer format is normally stereo; filling only channel
        // 0 put every replay cue in the left ear.
        for (AVAudioChannelCount c = 0; c < format.channelCount; c++)
            if (buffer.floatChannelData[c]) buffer.floatChannelData[c][i] = sample;
    }
    [node scheduleBuffer:buffer completionHandler:nil];
    if (!node.isPlaying) [node play];
}

- (void)playCueWhoosh { [self scheduleToneFrom:180 to:720 duration:0.55 noise:0.35]; }
- (void)playCueClick:(NSInteger)index { [self scheduleToneFrom:900 - index * 90 to:500 - index * 60 duration:0.09 noise:0.15]; }
- (void)playCueFanfare {
    NSArray<NSNumber *> *notes = @[@523.25, @659.25, @783.99, @1046.5];
    UIView *overlay = self.replayOverlay;
    for (NSUInteger i = 0; i < notes.count; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.13 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            // Closing the replay mid-arpeggio must not resurrect
            // the cue engine and play the remaining notes over
            // the machine.
            if (!overlay || self.replayOverlay != overlay) return;
            [self scheduleToneFrom:notes[i].doubleValue to:notes[i].doubleValue duration:0.32 noise:0];
        });
    }
}

- (NSString *)gifFileName {
    return [self.fileBaseName stringByAppendingPathExtension:@"gif"];
}

- (NSString *)videoFileName {
    return [self.fileBaseName stringByAppendingPathExtension:@"mp4"];
}

/// Explicit H.264 settings: bare codec+size left bitrate/profile to
/// defaults that produced oversized or unplayable files at win-frame
/// dimensions. ~4 bits/pixel/frame at these sizes is generous.
- (NSDictionary *)videoOutputSettingsWidth:(NSInteger)width height:(NSInteger)height {
    NSInteger bitRate = MAX(800000, (NSInteger)(width * height * 4));
    return @{ AVVideoCodecKey: AVVideoCodecTypeH264,
              AVVideoWidthKey: @(width),
              AVVideoHeightKey: @(height),
              AVVideoCompressionPropertiesKey: @{
                  AVVideoAverageBitRateKey: @(bitRate),
                  AVVideoMaxKeyFrameIntervalKey: @12,
                  AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel } };
}

- (NSDictionary *)pixelBufferAttributesWidth:(NSInteger)width height:(NSInteger)height {
    return @{ (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
              (NSString *)kCVPixelBufferWidthKey: @(width),
              (NSString *)kCVPixelBufferHeightKey: @(height),
              (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{} };
}

/// Big celebrations (BIG / HUGE / MEGA WIN and JACKPOT) quietly take
/// ten snapshots while they play — the winning board, the coin
/// volcano, the banner — and stitch them into an animated GIF and a
/// video, both auto-saved to the gallery. When they are ready a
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
        // Size the wordmark by pixels, not points: frames now arrive
        // at several scales (600px celebration, 360px replay) and a
        // point-based size ballooned on the scale-1 frames.
        CGFloat pixelWidth = size.width * frame.scale;
        CGFloat fontSize = MAX(11.0, pixelWidth * 0.040) / frame.scale;
        NSDictionary *attributes = @{
            NSFontAttributeName: [UIFont fontWithName:@"AvenirNext-DemiBoldItalic"
                                                  size:fontSize] ?: [UIFont boldSystemFontOfSize:16],
            NSForegroundColorAttributeName: [UIColor whiteColor],
            NSKernAttributeName: @(0.8)
        };
        NSMutableAttributedString *brand = [[NSMutableAttributedString alloc] initWithString:@"EZCompleteAI" attributes:attributes];
        [brand addAttribute:NSForegroundColorAttributeName value:[EZTheme goldColor] range:NSMakeRange(0, 2)];
        CGSize brandSize = brand.size;
        CGFloat margin = MAX(8.0, pixelWidth * 0.03) / frame.scale;
        // The italic's last glyphs lean past the measured advance, so
        // the right side needs extra room or the "AI" clips at the edge.
        CGFloat rightMargin = margin + brandSize.height * 0.35;
        [brand drawAtPoint:CGPointMake(size.width - brandSize.width - rightMargin,
                                       size.height - brandSize.height - margin * 0.55)];
    }];
}

- (void)captureCelebration {
    // A session-total celebration with no spin capture of its own
    // must not wipe the previous win's replay (or leave its pill
    // up dead): only replace the replay when a capture exists.
    BOOL hasSpinCapture = self.replayStart != nil;
    [self finishSpinCaptureAfterCelebration];
    [self.gifButton removeFromSuperview];
    self.gifButton = nil;
    // Retire the previous win's temp files one generation late,
    // so a share sheet still holding one keeps working.
    for (NSURL *old in self.retiredWinURLs)
        [[NSFileManager defaultManager] removeItemAtURL:old error:nil];
    NSMutableArray<NSURL *> *retiring = [NSMutableArray array];
    if (self.gifURL) [retiring addObject:self.gifURL];
    if (self.videoURL) [retiring addObject:self.videoURL];
    if (hasSpinCapture && self.replayURL) [retiring addObject:self.replayURL];
    self.retiredWinURLs = [retiring copy];
    self.gifURL = nil;
    self.videoURL = nil;
    self.savedWinFrames = nil;
    if (hasSpinCapture) {
        [self.replayButton removeFromSuperview];
        self.replayButton = nil;
        self.replayURL = nil;
        self.savedReplayFrames = nil;
        self.savedReplayTimes = nil;
        self.savedReplayToken += 1;
    }
    // Invalidate any win build still finishing for the previous
    // celebration so it cannot restore that win's files or pills
    // over this one.
    self.savedWinToken += 1;
    NSUInteger winToken = self.savedWinToken;
    NSMutableArray<UIImage *> *frames = [NSMutableArray array];
    self.gifFrames = frames;
    NSUInteger generation = self.replayGeneration;
    // Ten frames at real 0.28s spacing, branded off the main
    // thread below. Snapshot + branding together every 0.22s was
    // enough main-thread work to make the celebration itself and
    // the next reveal stutter and the spin button feel dead.
    // 0.05 + 9*0.28 = 2.57s stays inside the celebration, and if a
    // new spin interrupts sooner we build from what we have instead
    // of photographing the next spin.
    __block BOOL finished = NO;
    void (^finish)(void) = ^{
        if (finished) return;
        finished = YES;
        if (frames.count < 2) {
            if (self.host.viewIfLoaded.window) [self showWinSaveFailed];
            return;
        }
        NSArray<UIImage *> *rawFrames = [frames copy];
        // Raw frames are ~31MB; the branded copy is the keeper.
        if (self.gifFrames == frames) self.gifFrames = nil;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSMutableArray<UIImage *> *branded = [NSMutableArray arrayWithCapacity:rawFrames.count];
            for (UIImage *frame in rawFrames) {
                UIImage *marked = [self brandedWinFrame:frame];
                if (marked) [branded addObject:marked];
            }
            NSArray<UIImage *> *saved = [branded copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (winToken != self.savedWinToken) return;
                if (saved.count < 2) {
                    self.gifFrames = rawFrames; // share fallback
                    if (self.host.viewIfLoaded.window) [self showWinSaveFailed];
                    return;
                }
                self.savedWinFrames = saved;
                [self buildCelebrationGIFWithFrames:saved winToken:winToken];
                [self buildAndSaveWinVideoWithFrames:saved];
            });
        });
    };
    for (NSUInteger i = 0; i < 10; i++) {
        BOOL last = (i == 9);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)((0.05 + i * 0.28) * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (generation != self.replayGeneration) { finish(); return; }
            UIImage *frame = [self celebrationSnapshot];
            if (frame) [frames addObject:frame];
            if (last) finish();
        });
    }
}

- (UIImage *)celebrationSnapshot {
    UIView *hostView = self.host.viewIfLoaded;
    if (!hostView || !hostView.window) return nil;
    // Never photograph our own Save/Replay pills into the win.
    BOOL gifHidden = self.gifButton.hidden, replayHidden = self.replayButton.hidden;
    self.gifButton.hidden = YES;
    self.replayButton.hidden = YES;
    // 600px wide at scale 1: enough for the GIF/video, and each
    // hierarchy draw costs materially less than the 720px frame
    // while the celebration is animating over the reels.
    CGFloat target = MIN(600.0, hostView.bounds.size.width * 2.0);
    UIImage *frame = [self snapshotOfHostView:hostView targetWidth:target scale:1.0];
    self.gifButton.hidden = gifHidden;
    self.replayButton.hidden = replayHidden;
    return frame;
}

- (UIImage *)snapshotOfHostView:(UIView *)hostView targetWidth:(CGFloat)targetWidth scale:(CGFloat)scale {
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
    CGFloat ratio = targetWidth / full.width;
    CGSize target = CGSizeMake(targetWidth, full.height * ratio);
    UIGraphicsImageRendererFormat *format = [[UIGraphicsImageRendererFormat alloc] init];
    format.scale = scale;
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

- (void)buildCelebrationGIFWithFrames:(NSArray<UIImage *> *)frames winToken:(NSUInteger)winToken {
    NSString *gifName = [self gifFileName];
    NSString *tempName = [NSString stringWithFormat:@"%@-%@.gif",
        gifName.stringByDeletingPathExtension, NSUUID.UUID.UUIDString];
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tempName]];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, (__bridge CFStringRef)UTTypeGIF.identifier, frames.count, NULL);
        if (!dest) return;
        NSDictionary *gifProps = @{(__bridge NSString *)kCGImagePropertyGIFDictionary: @{(__bridge NSString *)kCGImagePropertyGIFLoopCount: @0}};
        CGImageDestinationSetProperties(dest, (__bridge CFDictionaryRef)gifProps);
        NSDictionary *frameProps = @{(__bridge NSString *)kCGImagePropertyGIFDictionary: @{(__bridge NSString *)kCGImagePropertyGIFDelayTime: @0.28}};
        for (UIImage *frame in frames) {
            CGImageDestinationAddImage(dest, frame.CGImage, (__bridge CFDictionaryRef)frameProps);
        }
        BOOL ok = CGImageDestinationFinalize(dest);
        CFRelease(dest);
        if (!ok) {
            EZLogf(EZLogLevelError, @"WINGIF", @"GIF finalize failed (%lu frames)",
                   (unsigned long)frames.count);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (winToken != self.savedWinToken ||
                    !self.host.viewIfLoaded.window) return;
                if (self.videoURL || self.replayURL) [self showGIFDownloadButton];
                else [self showWinSaveFailed];
            });
            return;
        }
        // The celebration GIF also lands in the in-app gallery
        // automatically, so a big win is kept there without the
        // player having to save it from the share sheet. Identical
        // bytes are deduplicated by the save helper.
        // A newer celebration superseded this GIF while it encoded;
        // do not auto-save the stale win over it. (Checked again on
        // the main queue below for the pill/URL.)
        __block BOOL stale = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
            stale = (winToken != self.savedWinToken);
        });
        if (stale) return;
        NSData *gifData = [NSData dataWithContentsOfURL:url];
        NSString *saved = gifData ? EZPhotoGallerySave(gifData, gifName) : nil;
        if (!saved)
            EZLogf(EZLogLevelError, @"WINGIF", @"GIF gallery save failed (%lu bytes)",
                   (unsigned long)gifData.length);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.savedWinFrames != frames) return; // newer win
            self.gifURL = url;
            if (self.host.viewIfLoaded.window) [self showGIFDownloadButton];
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
    if ((!self.gifURL && !self.videoURL && !self.replayURL) || !self.host) return;
    // Saving offers both formats: the GIF (already built and already
    // in the gallery) or a short video rendered from the same frames.
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:BRWinLoc(@"BRSlot.Win.SaveTitle", @"Save your win")
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    NSURL *replayURL = self.replayURL, *gifURL = self.gifURL;
    if (replayURL) {
        [sheet addAction:[UIAlertAction actionWithTitle:BRWinLoc(@"BRSlot.Win.ReplayVideo", @"Replay Video (full spin)")
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *action) { [self shareWinFile:replayURL]; }]];
    }
    if (gifURL) {
        [sheet addAction:[UIAlertAction actionWithTitle:BRWinLoc(@"BRSlot.Win.SaveGIF", @"GIF")
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *action) { [self shareWinFile:gifURL]; }]];
    }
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
    id shareItem = EZShareItemForFilePath(url.path) ?: (id)url;
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[shareItem] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.gifButton;
    share.popoverPresentationController.sourceRect = self.gifButton.bounds;
    [self.host presentViewController:share animated:YES completion:nil];
}

/// Build the celebration video eagerly, alongside the GIF, and
/// auto-save it to the gallery. Building only on tap meant a free
/// spin starting in between wiped the frames and Video silently
/// did nothing — the file simply never existed anywhere.
- (void)buildAndSaveWinVideoWithFrames:(NSArray<UIImage *> *)frames {
    NSString *videoName = [self videoFileName];
    [self buildWinVideoWithFrames:frames completion:^(NSURL *url) {
        if (!url || self.savedWinFrames != frames) return;
        self.videoURL = url;
        if (!self.gifURL && !self.gifButton &&
            self.host.viewIfLoaded.window) [self showGIFDownloadButton];
        // Gallery save scans the gallery directory; this completion
        // runs on the main queue, so keep that IO off it — it was
        // landing right as the next reveal/button needed the thread.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSData *data = [NSData dataWithContentsOfURL:url];
            NSString *saved = data ? EZPhotoGallerySave(data, videoName) : nil;
            if (!saved)
                EZLogf(EZLogLevelError, @"WINVIDEO",
                       @"Video gallery save failed (%lu bytes)",
                       (unsigned long)data.length);
        });
    }];
}

- (void)shareWinVideo {
    if (self.videoURL) { [self shareWinFile:self.videoURL]; return; }
    NSArray<UIImage *> *frames = self.savedWinFrames ?: [self.gifFrames copy];
    if (frames.count < 2) {
        [self showWinSaveFailed];
        return;
    }
    NSUInteger winToken = self.savedWinToken;
    NSString *videoName = [self videoFileName];
    [self buildWinVideoWithFrames:frames completion:^(NSURL *url) {
        if (!url) { [self showWinSaveFailed]; return; }
        if (winToken != self.savedWinToken) return; // newer win owns the pill
        self.videoURL = url;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSData *data = [NSData dataWithContentsOfURL:url];
            if (data) EZPhotoGallerySave(data, videoName);
        });
        [self shareWinFile:url];
    }];
}

/// Never fail silently: the Save pill says so and stays tappable.
- (void)showWinSaveFailed {
    if (!self.gifButton) [self showGIFDownloadButton];
    [self.gifButton setTitle:[@" " stringByAppendingString:
        NSLocalizedString(@"EZMemories.SaveFailed", nil)]
                    forState:UIControlStateNormal];
}

/// Renders the captured celebration frames as a short H.264 video,
/// each frame held for the same 0.28s it shows in the GIF.
- (void)buildWinVideoWithFrames:(NSArray<UIImage *> *)frames
                     completion:(void (^)(NSURL * _Nullable url))completion {
    NSString *tempName = [NSString stringWithFormat:@"%@-%@.mp4",
        [self videoFileName].stringByDeletingPathExtension,
        NSUUID.UUID.UUIDString];
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tempName]];
    CGImageRef first = frames.firstObject.CGImage;
    NSInteger width = (NSInteger)CGImageGetWidth(first) & ~1;
    NSInteger height = (NSInteger)CGImageGetHeight(first) & ~1;
    if (!first || width < 2 || height < 2) { if (completion) completion(nil); return; }
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url fileType:AVFileTypeMPEG4 error:nil];
    if (!writer) { if (completion) completion(nil); return; }
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                    outputSettings:[self videoOutputSettingsWidth:width height:height]];
    input.expectsMediaDataInRealTime = NO;
    AVAssetWriterInputPixelBufferAdaptor *adaptor =
        [[AVAssetWriterInputPixelBufferAdaptor alloc] initWithAssetWriterInput:input
            sourcePixelBufferAttributes:[self pixelBufferAttributesWidth:width height:height]];
    if (![writer canAddInput:input]) { if (completion) completion(nil); return; }
    [writer addInput:input];
    if (![writer startWriting]) { if (completion) completion(nil); return; }
    [writer startSessionAtSourceTime:kCMTimeZero];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CMTime frameDuration = CMTimeMake(28, 100);
        NSUInteger appended = 0;
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        for (NSUInteger i = 0; i < frames.count; i++) {
            // Bounded wait: a failed writer can leave
            // readyForMoreMediaData NO forever.
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
            while (!input.readyForMoreMediaData &&
                   writer.status != AVAssetWriterStatusFailed &&
                   writer.status != AVAssetWriterStatusCancelled &&
                   [deadline timeIntervalSinceNow] > 0)
                [NSThread sleepForTimeInterval:0.01];
            if (!input.readyForMoreMediaData) break;
            CVPixelBufferRef buffer = NULL;
            if (CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &buffer) != kCVReturnSuccess || !buffer) break;
            CVPixelBufferLockBaseAddress(buffer, 0);
            CGContextRef ctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(buffer),
                                                     (size_t)width, (size_t)height, 8,
                                                     CVPixelBufferGetBytesPerRow(buffer), rgb,
                                                     kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
            if (!ctx) { CVPixelBufferUnlockBaseAddress(buffer, 0); CVPixelBufferRelease(buffer); continue; }
            {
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
            if ([adaptor appendPixelBuffer:buffer
                      withPresentationTime:CMTimeMultiply(frameDuration, (int32_t)i)])
                appended += 1;
            CVPixelBufferRelease(buffer);
        }
        CGColorSpaceRelease(rgb);
        if (appended < 2) {
            [writer cancelWriting];
            EZLogf(EZLogLevelError, @"WINVIDEO",
                   @"Video append failed (%lu/%lu frames, writer %@)",
                   (unsigned long)appended, (unsigned long)frames.count,
                   writer.error.localizedDescription ?: @"no error");
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil);
            });
            return;
        }
        [input markAsFinished];
        [writer endSessionAtSourceTime:CMTimeMultiply(frameDuration,
                                                       (int32_t)frames.count)];
        [writer finishWritingWithCompletionHandler:^{
            BOOL ok = writer.status == AVAssetWriterStatusCompleted;
            if (!ok)
                EZLogf(EZLogLevelError, @"WINVIDEO",
                       @"Video finish failed: %@",
                       writer.error.localizedDescription ?: @"unknown");
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(ok ? url : nil);
            });
        }];
    });
}

@end
