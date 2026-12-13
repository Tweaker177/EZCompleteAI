//
//  EZShareTrimViewController.m
//  EZCompleteUI
//

#import "EZShareTrimViewController.h"
#import "EZTheme.h"
#import "WaveformView.h"
#import "EZWaveformRangeSelector.h"
#import <AVFoundation/AVFoundation.h>

@interface EZShareTrimViewController () <AVAudioPlayerDelegate>
@property (nonatomic, strong) NSURL *audioURL;
@property (nonatomic, assign) NSUInteger maxBytes;
@property (nonatomic, copy) void (^completion)(NSURL * _Nullable, NSTimeInterval);
@property (nonatomic, assign) NSTimeInterval duration;
@property (nonatomic, assign) NSTimeInterval maxDuration;
@property (nonatomic, assign) unsigned long long fileSize;
@property (nonatomic, strong) UILabel *infoLabel;
@property (nonatomic, strong) WaveformView *waveformView;
@property (nonatomic, strong) EZWaveformRangeSelector *rangeSelector;
@property (nonatomic, strong) UILabel *readoutLabel;
@property (nonatomic, strong) UIButton *previewButton;
@property (nonatomic, strong) UIButton *trimButton;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong, nullable) AVAudioPlayer *player;
@property (nonatomic, strong, nullable) NSTimer *previewTimer;
@property (nonatomic, strong, nullable) AVAssetExportSession *exportSession;
// YES once a failed passthrough has fallen back to the AppleM4A re-encode.
@property (nonatomic, assign) BOOL fellBackToReencode;
@property (nonatomic, assign) CGFloat lastStartFraction;
@property (nonatomic, assign) CGFloat lastEndFraction;
@property (nonatomic, assign) BOOL finished;
@end

@implementation EZShareTrimViewController

- (instancetype)initWithAudioURL:(NSURL *)audioURL
                        maxBytes:(NSUInteger)maxBytes
                      completion:(void (^)(NSURL * _Nullable, NSTimeInterval))completion {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _audioURL = audioURL;
        _maxBytes = maxBytes;
        _completion = [completion copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZShareTrim.TrimClip", nil);
    self.view.backgroundColor = [EZTheme backgroundColor];
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                      target:self
                                                      action:@selector(cancelTapped)];

    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:self.audioURL.path error:nil];
    self.fileSize = [attrs[NSFileSize] unsignedLongLongValue];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.audioURL options:nil];
    self.duration = CMTimeGetSeconds(asset.duration);
    if (self.fileSize == 0 || !(self.duration > 0)) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZShareTrim.CouldnTTrimClip", nil)
                                                                           message:NSLocalizedString(@"EZShareTrim.ThatClipSAudioCouldNot", nil)
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
                [weakSelf finishWithURL:nil duration:0];
            }]];
            [weakSelf presentViewController:alert animated:YES completion:nil];
        });
        return;
    }
    // Longest stretch that fits: the file's own byte rate, with a small
    // safety margin so the export lands under the cap, not on it.
    double bytesPerSecond = (double)self.fileSize / self.duration;
    self.maxDuration = MIN(self.duration, ((double)self.maxBytes * 0.99) / bytesPerSecond);

    self.infoLabel = [[UILabel alloc] init];
    self.infoLabel.numberOfLines = 0;
    self.infoLabel.font = [UIFont systemFontOfSize:15];
    self.infoLabel.textColor = [EZTheme secondaryTextColor];
    self.infoLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZShareTrim.ThisClipIs1fMbDrag", nil),
        (double)self.fileSize / (1024.0 * 1024.0),
        [self formatTime:self.maxDuration],
        (double)self.maxBytes / (1024.0 * 1024.0)];
    [self.view addSubview:self.infoLabel];

    self.waveformView = [[WaveformView alloc] init];
    self.waveformView.waveColor = [UIColor colorWithWhite:1.0 alpha:0.35];
    self.waveformView.secondaryWaveColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    self.waveformView.progressColor = [EZTheme goldColor];
    self.waveformView.lineWidth = 2.0;
    self.waveformView.symmetric = YES;
    [self.view addSubview:self.waveformView];
    [self.waveformView loadAudioFileAtURL:self.audioURL completion:nil];

    self.rangeSelector = [[EZWaveformRangeSelector alloc] init];
    self.rangeSelector.startHandleColor = [EZTheme goldColor];
    self.rangeSelector.endHandleColor = [EZTheme goldColor];
    self.rangeSelector.loopEnabled = YES;
    self.rangeSelector.loopBarColor = [EZTheme goldColor];
    self.rangeSelector.startFraction = 0.0;
    self.rangeSelector.endFraction = (CGFloat)(self.maxDuration / self.duration);
    self.lastStartFraction = self.rangeSelector.startFraction;
    self.lastEndFraction = self.rangeSelector.endFraction;
    [self.rangeSelector addTarget:self action:@selector(rangeChanged:) forControlEvents:UIControlEventValueChanged];
    [self.rangeSelector addTarget:self action:@selector(rangeDragBegan:) forControlEvents:UIControlEventEditingDidBegin];
    [self.rangeSelector addTarget:self action:@selector(rangeDragEnded:) forControlEvents:UIControlEventEditingDidEnd];
    [self.view addSubview:self.rangeSelector];

    self.readoutLabel = [[UILabel alloc] init];
    self.readoutLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold];
    self.readoutLabel.textColor = [EZTheme primaryTextColor];
    self.readoutLabel.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:self.readoutLabel];

    self.previewButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.previewButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [self.previewButton setTitle:NSLocalizedString(@"EZShareTrim.Preview", nil) forState:UIControlStateNormal];
    [self.previewButton setTitleColor:[EZTheme goldColor] forState:UIControlStateNormal];
    [self.previewButton addTarget:self action:@selector(previewTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.previewButton];

    self.trimButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.trimButton.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    [self.trimButton setTitle:NSLocalizedString(@"EZShareTrim.TrimShare", nil) forState:UIControlStateNormal];
    [self.trimButton setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
    self.trimButton.backgroundColor = [EZTheme goldColor];
    self.trimButton.layer.cornerRadius = 12;
    self.trimButton.clipsToBounds = YES;
    [self.trimButton addTarget:self action:@selector(trimTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.trimButton];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.color = [EZTheme goldColor];
    self.spinner.hidesWhenStopped = YES;
    [self.view addSubview:self.spinner];

    [self updateReadout];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;
    CGFloat top = self.view.safeAreaInsets.top;
    CGFloat bottom = self.view.safeAreaInsets.bottom;
    self.infoLabel.frame = CGRectMake(16, top + 16, w - 32, 66);
    CGFloat waveY = CGRectGetMaxY(self.infoLabel.frame) + 12;
    self.waveformView.frame = CGRectMake(16, waveY, w - 32, 120);
    self.rangeSelector.frame = self.waveformView.frame;
    self.readoutLabel.frame = CGRectMake(16, CGRectGetMaxY(self.waveformView.frame) + 14, w - 32, 22);
    self.previewButton.frame = CGRectMake((w - 180) / 2.0, CGRectGetMaxY(self.readoutLabel.frame) + 10, 180, 44);
    self.trimButton.frame = CGRectMake(16, h - bottom - 50 - 14, w - 32, 50);
    self.spinner.center = CGPointMake(w / 2.0, CGRectGetMinY(self.trimButton.frame) - 28);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopPreview];
}

#pragma mark - Selection

- (NSTimeInterval)selectionStart { return self.duration * self.rangeSelector.startFraction; }
- (NSTimeInterval)selectionEnd { return self.duration * self.rangeSelector.endFraction; }

/// Cap the selection at the longest stretch that fits: whichever handle
/// just moved keeps its place and the other handle is pulled in.
- (void)rangeChanged:(EZWaveformRangeSelector *)selector {
    CGFloat maxFraction = (CGFloat)(self.maxDuration / self.duration);
    CGFloat span = selector.endFraction - selector.startFraction;
    if (span > maxFraction) {
        if (selector.startFraction != self.lastStartFraction) {
            selector.endFraction = selector.startFraction + maxFraction;
        } else {
            selector.startFraction = selector.endFraction - maxFraction;
        }
    }
    self.lastStartFraction = selector.startFraction;
    self.lastEndFraction = selector.endFraction;
    [self updateReadout];
}

- (void)rangeDragBegan:(EZWaveformRangeSelector *)selector {
    [self stopPreview];
}

- (void)rangeDragEnded:(EZWaveformRangeSelector *)selector {
    [self updateReadout];
    [self startPreview];
}

- (void)updateReadout {
    NSTimeInterval start = [self selectionStart];
    NSTimeInterval end = [self selectionEnd];
    double bytesPerSecond = self.duration > 0 ? (double)self.fileSize / self.duration : 0;
    double estMB = bytesPerSecond * (end - start) / (1024.0 * 1024.0);
    self.readoutLabel.text = [NSString stringWithFormat:@"%@ – %@  ·  ≈ %.1f MB",
        [self formatTime:start], [self formatTime:end], estMB];
}

- (NSString *)formatTime:(NSTimeInterval)t {
    NSInteger s = (NSInteger)llround(t);
    if (s < 0) s = 0;
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(s / 60), (long)(s % 60)];
}

#pragma mark - Preview

- (void)previewTapped {
    if (self.player.isPlaying) {
        [self stopPreview];
    } else {
        [self startPreview];
    }
}

- (void)startPreview {
    if (!self.player) {
        NSError *error = nil;
        self.player = [[AVAudioPlayer alloc] initWithContentsOfURL:self.audioURL error:&error];
        if (!self.player) return;
        self.player.delegate = self;
    }
    [self stopPreviewTimer];
    self.player.currentTime = [self selectionStart];
    [self.player play];
    [self.previewButton setTitle:NSLocalizedString(@"EZShareTrim.Pause", nil) forState:UIControlStateNormal];
    self.previewTimer = [NSTimer scheduledTimerWithTimeInterval:0.05
                                                         target:self
                                                       selector:@selector(previewTick)
                                                       userInfo:nil
                                                        repeats:YES];
}

- (void)previewTick {
    AVAudioPlayer *player = self.player;
    if (!player || !player.isPlaying) { [self stopPreview]; return; }
    if (player.currentTime >= [self selectionEnd]) {
        [self stopPreview];
        self.waveformView.progress = (CGFloat)([self selectionStart] / self.duration);
        return;
    }
    self.waveformView.progress = self.duration > 0 ? (CGFloat)(player.currentTime / self.duration) : 0;
}

- (void)stopPreview {
    [self.player pause];
    [self stopPreviewTimer];
    [self.previewButton setTitle:NSLocalizedString(@"EZShareTrim.Preview", nil) forState:UIControlStateNormal];
}

- (void)stopPreviewTimer {
    [self.previewTimer invalidate];
    self.previewTimer = nil;
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    [self stopPreview];
}

#pragma mark - Export

- (void)trimTapped {
    [self stopPreview];
    self.trimButton.enabled = NO;
    self.previewButton.enabled = NO;
    // Cancel stays live during the export: a slow re-encode otherwise
    // leaves the user on a spinner with no way out.
    self.fellBackToReencode = NO;
    [self.spinner startAnimating];
    [self exportSelectionFrom:[self selectionStart] to:[self selectionEnd] attempt:0];
}

- (void)exportSelectionFrom:(NSTimeInterval)start to:(NSTimeInterval)end attempt:(NSInteger)attempt {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.audioURL options:nil];
    NSString *sourceExt = self.audioURL.pathExtension.lowercaseString ?: @"";
    NSArray<NSString *> *presets = [AVAssetExportSession exportPresetsCompatibleWithAsset:asset];

    NSDictionary<NSString *, AVFileType> *passthroughTypes = @{
        @"mp3": AVFileTypeMPEGLayer3,
        @"m4a": AVFileTypeAppleM4A,
        @"wav": AVFileTypeWAVE,
    };
    AVFileType passthroughType = passthroughTypes[sourceExt];
    NSString *preset;
    NSString *outExt;
    NSString *outType;
    if (!self.fellBackToReencode && [presets containsObject:AVAssetExportPresetPassthrough] && passthroughType != nil) {
        preset = AVAssetExportPresetPassthrough;
        outExt = sourceExt;
        outType = passthroughType;
    } else {
        preset = AVAssetExportPresetAppleM4A;
        outExt = @"m4a";
        outType = AVFileTypeAppleM4A;
    }

    AVAssetExportSession *session = [[AVAssetExportSession alloc] initWithAsset:asset presetName:preset];
    if (!session) { [self exportFailed]; return; }
    self.exportSession = session;
    NSString *name = [NSString stringWithFormat:@"EZTrim-%@.%@", [[NSUUID UUID] UUIDString], outExt];
    NSURL *outURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    [[NSFileManager defaultManager] removeItemAtURL:outURL error:nil];
    session.outputURL = outURL;
    session.outputFileType = outType;
    session.timeRange = CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(start, 600),
                                                   CMTimeMakeWithSeconds(end, 600));
    __weak typeof(self) weakSelf = self;
    [session exportAsynchronouslyWithCompletionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            // Cancelled mid-export: finishWithURL already ran, so there
            // is nothing to alert or re-enable here.
            if (strongSelf.finished) return;
            strongSelf.exportSession = nil;
            if (session.status != AVAssetExportSessionStatusCompleted) {
                // A passthrough failure is often just a codec the
                // passthrough path cannot carry — the re-encode in this
                // same function very likely succeeds, so try it before
                // surfacing a failure the app could have recovered from.
                if (!strongSelf.fellBackToReencode && [preset isEqualToString:AVAssetExportPresetPassthrough]) {
                    strongSelf.fellBackToReencode = YES;
                    [strongSelf exportSelectionFrom:start to:end attempt:0];
                    return;
                }
                [strongSelf exportFailed];
                return;
            }
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:outURL.path error:nil];
            unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
            if (size > strongSelf.maxBytes) {
                // The cap math uses the file's average byte rate, so a
                // dense stretch of a VBR clip can still overshoot — and
                // shaving the tail once does not converge when the dense
                // part is at the start. Loop the shave (recomputing the
                // ratio from the actual exported size each round) and
                // delete each oversized temp file instead of leaking it.
                if (attempt < 3 && size > 0) {
                    NSTimeInterval ratio = (NSTimeInterval)strongSelf.maxBytes / (NSTimeInterval)size;
                    NSTimeInterval newEnd = start + (end - start) * ratio * 0.98;
                    [[NSFileManager defaultManager] removeItemAtURL:outURL error:nil];
                    [strongSelf exportSelectionFrom:start to:newEnd attempt:attempt + 1];
                    return;
                }
                [[NSFileManager defaultManager] removeItemAtURL:outURL error:nil];
                [strongSelf exportFailedWithMessage:NSLocalizedString(@"EZShareTrim.ThatStretchIsStillTooLarge", nil)];
                return;
            }
            [strongSelf.spinner stopAnimating];
            [strongSelf finishWithURL:outURL duration:(end - start)];
        });
    }];
}

- (void)exportFailed {
    [self exportFailedWithMessage:NSLocalizedString(@"EZShareTrim.SomethingWentWrongCuttingThatClip", nil)];
}

- (void)exportFailedWithMessage:(NSString *)message {
    self.exportSession = nil;
    [self.spinner stopAnimating];
    self.trimButton.enabled = YES;
    self.previewButton.enabled = YES;
    self.navigationItem.leftBarButtonItem.enabled = YES;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZShareTrim.CouldnTTrimClip", nil)
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)cancelTapped {
    // Cancelling mid-export stops the session; the completion handler
    // sees `finished` and stays quiet instead of alerting.
    [self.exportSession cancelExport];
    [self finishWithURL:nil duration:0];
}

- (void)finishWithURL:(NSURL *)url duration:(NSTimeInterval)duration {
    if (self.finished) return;
    self.finished = YES;
    self.exportSession = nil;
    [self stopPreview];
    void (^completion)(NSURL *, NSTimeInterval) = self.completion;
    [self dismissViewControllerAnimated:YES completion:^{
        if (completion) completion(url, duration);
    }];
}

@end
