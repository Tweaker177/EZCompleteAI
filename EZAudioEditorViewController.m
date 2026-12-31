//
//  EZAudioEditorViewController.m
//  EZCompleteUI
//

#import "EZAudioEditorViewController.h"
#import "EZTheme.h"
#import "EZSoundLibraryManager.h"
#import "EZSoundManifestEntry.h"
#import "EZTTSLibraryManager.h"
#import "EZTTSManifestEntry.h"
#import "EZTTSClipEditViewController.h"
#import "EZWebMConverter.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <AVFoundation/AVFoundation.h>
#import <PhotosUI/PhotosUI.h>

// Record sheet for Record New Sound: one big button and a timer.
// Stop hands the finished file back; Cancel discards it.
@interface EZAudioRecordViewController : UIViewController
@property (nonatomic, copy, nullable) void (^onFinish)(NSURL *fileURL);
@end

@interface EZAudioRecordViewController ()
@property (nonatomic, strong, nullable) AVAudioRecorder *recorder;
@property (nonatomic, strong, nullable) NSURL *fileURL;
@property (nonatomic, strong, nullable) NSTimer *timer;
@property (nonatomic, strong) UIButton *recordButton;
@property (nonatomic, strong) UILabel *timeLabel;
@property (nonatomic, strong) UILabel *hintLabel;
// YES from the record tap until recording actually starts (the mic
// permission prompt sits in between): a second tap in that window
// must not start a second recorder and leak the first timer.
@property (nonatomic, assign) BOOL startPending;
// YES once Stop/Cancel owns the dismissal, so viewWillDisappear
// cleanup only runs for a dismissal nobody handled (swipe-down).
@property (nonatomic, assign) BOOL finishing;
@end

@implementation EZAudioRecordViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZAudioEditor.RecordNewSound", nil);
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                             target:self action:@selector(cancelTapped)];

    self.timeLabel = [[UILabel alloc] init];
    self.timeLabel.text = @"0:00";
    self.timeLabel.font = [UIFont monospacedDigitSystemFontOfSize:44 weight:UIFontWeightBold];
    self.timeLabel.textColor = [EZTheme primaryTextColor];
    self.timeLabel.textAlignment = NSTextAlignmentCenter;
    self.timeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.timeLabel];

    self.recordButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.recordButton setImage:[UIImage systemImageNamed:@"record.circle.fill"]
                       forState:UIControlStateNormal];
    self.recordButton.tintColor = UIColor.systemRedColor;
    self.recordButton.contentVerticalAlignment = UIControlContentVerticalAlignmentFill;
    self.recordButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentFill;
    self.recordButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.recordButton addTarget:self action:@selector(recordTapped)
                forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.recordButton];

    self.hintLabel = [[UILabel alloc] init];
    self.hintLabel.text = NSLocalizedString(@"EZAudioEditor.TapToRecord", nil);
    self.hintLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    self.hintLabel.textColor = [EZTheme secondaryTextColor];
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.numberOfLines = 0;
    self.hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.hintLabel];

    [NSLayoutConstraint activateConstraints:@[
        [self.timeLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.timeLabel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:-110],
        [self.recordButton.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.recordButton.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [self.recordButton.widthAnchor constraintEqualToConstant:96],
        [self.recordButton.heightAnchor constraintEqualToConstant:96],
        [self.hintLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.hintLabel.topAnchor constraintEqualToAnchor:self.recordButton.bottomAnchor constant:20],
        [self.hintLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:24],
        [self.hintLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-24],
    ]];
}

// Recording switches the shared session to PlayAndRecord; put it back
// to plain playback so later playback in the app is not left routed
// through the record configuration.
- (void)restorePlaybackSession {
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback
                                           error:nil];
}

- (void)cancelTapped {
    self.finishing = YES;
    [self.timer invalidate];
    self.timer = nil;
    [self.recorder stop];
    self.recorder = nil;
    if (self.fileURL) [[NSFileManager defaultManager] removeItemAtURL:self.fileURL error:nil];
    [self restorePlaybackSession];
    [self dismissViewControllerAnimated:YES completion:nil];
}

// A swipe-dismiss mid-recording (or any dismissal Stop/Cancel did not
// drive) must not leave the repeating timer running against a dead
// controller, the recorder running, or the temp file orphaned.
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.finishing) return;
    if (!self.isBeingDismissed && !self.navigationController.isBeingDismissed) return;
    [self.timer invalidate];
    self.timer = nil;
    [self.recorder stop];
    self.recorder = nil;
    if (self.fileURL) [[NSFileManager defaultManager] removeItemAtURL:self.fileURL error:nil];
    [self restorePlaybackSession];
}

- (void)recordTapped {
    if (self.recorder.isRecording) {
        [self stopRecording];
        return;
    }
    if (self.startPending) return;
    self.startPending = YES;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    if (session.recordPermission == AVAudioSessionRecordPermissionUndetermined) {
        __weak typeof(self) weakSelf = self;
        [session requestRecordPermission:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                weakSelf.startPending = NO;
                if (granted) [weakSelf startRecording];
                else weakSelf.hintLabel.text = NSLocalizedString(@"EZAudioEditor.MicrophoneDenied", nil);
            });
        }];
        return;
    }
    if (session.recordPermission != AVAudioSessionRecordPermissionGranted) {
        self.startPending = NO;
        self.hintLabel.text = NSLocalizedString(@"EZAudioEditor.MicrophoneDenied", nil);
        return;
    }
    self.startPending = NO;
    [self startRecording];
}

- (void)startRecording {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayAndRecord
             withOptions:AVAudioSessionCategoryOptionDefaultToSpeaker
                   error:nil];
    [session setActive:YES error:nil];
    NSString *name = [[@"recording-" stringByAppendingString:[[NSUUID UUID] UUIDString]]
                      stringByAppendingPathExtension:@"m4a"];
    self.fileURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC),
        AVSampleRateKey: @44100,
        AVNumberOfChannelsKey: @1,
        AVEncoderAudioQualityKey: @(AVAudioQualityHigh),
    };
    NSError *error = nil;
    self.recorder = [[AVAudioRecorder alloc] initWithURL:self.fileURL
                                                settings:settings
                                                   error:&error];
    if (!self.recorder || ![self.recorder record]) {
        self.hintLabel.text = NSLocalizedString(@"EZAudioEditor.ImportFailed", nil);
        [self restorePlaybackSession];
        return;
    }
    // No swipe-dismiss while recording: the sheet would dealloc this
    // controller mid-take and the recording would be lost silently.
    // Stop and Cancel remain the ways out.
    self.modalInPresentation = YES;
    self.navigationController.modalInPresentation = YES;
    [self.recordButton setImage:[UIImage systemImageNamed:@"stop.circle.fill"]
                       forState:UIControlStateNormal];
    self.hintLabel.text = NSLocalizedString(@"EZAudioEditor.StopRecording", nil);
    __weak typeof(self) weakSelf = self;
    [self.timer invalidate];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES
                                                   block:^(NSTimer *timer) {
        NSTimeInterval elapsed = weakSelf.recorder.currentTime;
        NSInteger total = (NSInteger)elapsed;
        weakSelf.timeLabel.text = [NSString stringWithFormat:@"%ld:%02ld",
                                   (long)(total / 60), (long)(total % 60)];
    }];
}

- (void)stopRecording {
    self.finishing = YES;
    [self.timer invalidate];
    self.timer = nil;
    [self.recorder stop];
    self.recorder = nil;
    [self restorePlaybackSession];
    NSURL *fileURL = self.fileURL;
    void (^onFinish)(NSURL *) = self.onFinish;
    [self dismissViewControllerAnimated:YES completion:^{
        if (fileURL && onFinish) onFinish(fileURL);
    }];
}

@end

@interface EZAudioEditorViewController () <UITableViewDataSource, UITableViewDelegate,
                                           UIDocumentPickerDelegate,
                                           PHPickerViewControllerDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, copy) NSArray<EZTTSManifestEntry *> *ttsEntries;
@property (nonatomic, copy) NSArray<EZSoundManifestEntry *> *soundEntries;
@property (nonatomic, strong, nullable) NSURL *pendingImportURL;
// Video import working state: a styled progress card over the hub,
// with a cancel button, while a picked video loads and its audio
// track is extracted. The generation counter lets a cancelled (or
// superseded) import's late completions clean up after themselves
// without touching the UI a newer import owns.
@property (nonatomic, strong) UIView *progressOverlay;
@property (nonatomic, strong) UILabel *progressTitleLabel;
@property (nonatomic, strong) UILabel *progressNameLabel;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, strong) UIActivityIndicatorView *progressSpinner;
@property (nonatomic, strong) UIButton *progressCancelButton;
@property (nonatomic, strong, nullable) AVAssetExportSession *videoExportSession;
@property (nonatomic, strong, nullable) NSProgress *videoLoadProgress;
@property (nonatomic, strong, nullable) NSTimer *videoProgressTimer;
@property (nonatomic, assign) BOOL pickingVideoFromFiles;
// WebM conversion reuses the video-import progress card, generation
// counter and cancel path; these flag which job the card is showing
// and carry the converter's progress/cancel across queues.
@property (nonatomic, assign) BOOL pickingWebM;
@property (nonatomic, assign) BOOL webmConversionActive;
@property (nonatomic, assign) BOOL webmConversionCancelled;
@property (nonatomic, assign) double webmProgressFraction;
@property (nonatomic, assign) BOOL videoImportActive;
@property (nonatomic, assign) NSInteger videoImportGeneration;
@end

@implementation EZAudioEditorViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZAudioEditor.Title", nil);
    self.view.backgroundColor = [EZTheme chatBackgroundColor];

    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds
                                                  style:UITableViewStyleInsetGrouped];
    self.tableView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.backgroundColor = [EZTheme chatBackgroundColor];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    // Import rows carry two-line titles and details in some
    // languages; let rows grow instead of truncating either label.
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;
    [self.view addSubview:self.tableView];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.statusLabel.textColor = [EZTheme goldColor];
    self.statusLabel.backgroundColor = [EZTheme cardColor];
    self.statusLabel.layer.cornerRadius = 12;
    self.statusLabel.layer.masksToBounds = YES;
    self.statusLabel.hidden = YES;
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.statusLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.statusLabel.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-16],
        [self.statusLabel.heightAnchor constraintGreaterThanOrEqualToConstant:44],
    ]];
    [self buildProgressOverlay];
}

// Styled working card for video import: spinner, what is happening,
// the friendly sound name, a progress bar, and a centered Cancel
// button. No system alert or action sheet anywhere in this flow.
- (void)buildProgressOverlay {
    self.progressOverlay = [[UIView alloc] initWithFrame:self.view.bounds];
    self.progressOverlay.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.progressOverlay.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.45];
    self.progressOverlay.hidden = YES;
    [self.view addSubview:self.progressOverlay];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [EZTheme cardColor];
    card.layer.cornerRadius = 18;
    card.layer.masksToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.progressOverlay addSubview:card];

    self.progressSpinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    self.progressSpinner.color = [EZTheme goldColor];
    self.progressSpinner.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:self.progressSpinner];

    self.progressTitleLabel = [[UILabel alloc] init];
    self.progressTitleLabel.numberOfLines = 0;
    self.progressTitleLabel.textAlignment = NSTextAlignmentCenter;
    self.progressTitleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    self.progressTitleLabel.textColor = [EZTheme primaryTextColor];
    self.progressTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:self.progressTitleLabel];

    self.progressNameLabel = [[UILabel alloc] init];
    self.progressNameLabel.numberOfLines = 0;
    self.progressNameLabel.textAlignment = NSTextAlignmentCenter;
    self.progressNameLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    self.progressNameLabel.textColor = [EZTheme secondaryTextColor];
    self.progressNameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:self.progressNameLabel];

    self.progressView = [[UIProgressView alloc]
        initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.progressView.progressTintColor = [EZTheme goldColor];
    self.progressView.trackTintColor = [EZTheme hairlineColor];
    self.progressView.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:self.progressView];

    self.progressCancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.progressCancelButton setTitle:NSLocalizedString(@"EZAudioEditor.Cancel", nil)
                               forState:UIControlStateNormal];
    [self.progressCancelButton setTitleColor:[EZTheme goldColor]
                                    forState:UIControlStateNormal];
    self.progressCancelButton.titleLabel.font =
        [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    self.progressCancelButton.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.progressCancelButton.contentHorizontalAlignment =
        UIControlContentHorizontalAlignmentCenter;
    self.progressCancelButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.progressCancelButton addTarget:self action:@selector(cancelVideoImportTapped)
                        forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:self.progressCancelButton];

    // Preferred width, capped above: the labels are pinned to the
    // card edges, so without this the card width is ambiguous.
    NSLayoutConstraint *cardWidth = [card.widthAnchor
        constraintEqualToAnchor:self.progressOverlay.widthAnchor multiplier:0.85];
    cardWidth.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        cardWidth,
        [card.centerXAnchor constraintEqualToAnchor:self.progressOverlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.progressOverlay.centerYAnchor],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.progressOverlay.leadingAnchor constant:24],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.progressOverlay.trailingAnchor constant:-24],
        [card.widthAnchor constraintLessThanOrEqualToConstant:340],
        [self.progressSpinner.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [self.progressSpinner.topAnchor constraintEqualToAnchor:card.topAnchor constant:22],
        [self.progressTitleLabel.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [self.progressTitleLabel.topAnchor constraintEqualToAnchor:self.progressSpinner.bottomAnchor constant:14],
        [self.progressTitleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [self.progressTitleLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [self.progressNameLabel.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [self.progressNameLabel.topAnchor constraintEqualToAnchor:self.progressTitleLabel.bottomAnchor constant:6],
        [self.progressNameLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [self.progressNameLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [self.progressView.topAnchor constraintEqualToAnchor:self.progressNameLabel.bottomAnchor constant:16],
        [self.progressView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [self.progressView.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [self.progressCancelButton.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [self.progressCancelButton.topAnchor constraintEqualToAnchor:self.progressView.bottomAnchor constant:10],
        [self.progressCancelButton.heightAnchor constraintEqualToConstant:48],
        [self.progressCancelButton.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
    ]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Presented modally (drawer, Open In) the hub is the nav root and
    // needs its own way out; pushed from Sounds it must not dismiss
    // the whole sheet, so Done only appears at the root.
    BOOL isRoot = self.navigationController.viewControllers.firstObject == self;
    self.navigationItem.leftBarButtonItem = isRoot
        ? [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                        target:self
                                                        action:@selector(closeTapped)]
        : nil;
    self.ttsEntries = [[EZTTSLibraryManager sharedManager] allClipsSortedByDateDescending];
    self.soundEntries = [[EZSoundLibraryManager sharedManager] allSoundsSortedByDateDescending];
    [self.tableView reloadData];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.pendingImportURL) {
        NSURL *url = self.pendingImportURL;
        self.pendingImportURL = nil;
        [self importAudioFileAtURL:url];
    }
}

- (void)importAudioFileAtURL:(NSURL *)url {
    if (!url) return;
    if (!self.isViewLoaded || !self.view.window) {
        self.pendingImportURL = url;
        return;
    }
    if ([url.pathExtension.lowercaseString isEqualToString:@"webm"]) {
        NSString *title = [self friendlyVideoTitleForName:url.lastPathComponent];
        NSInteger generation = [self beginVideoImportWithTitle:title
            status:NSLocalizedString(@"EZAudioEditor.ConvertingWebM", nil)];
        [self convertWebMAtURL:url title:title generation:generation];
        return;
    }
    [self importPickedURL:url title:nil provider:@"import"];
}

// Leaving the hub for good (Done, swipe, pop) cancels a running
// video import so its export does not finish into a screen that is
// gone. Pushing the clip editor is not leaving, and by then the
// import has already finished.
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (!self.videoImportActive) return;
    if (self.isBeingDismissed || self.isMovingFromParentViewController ||
        self.navigationController.isBeingDismissed) {
        [self cancelVideoImportShowingStatus:NO];
    }
}

- (void)closeTapped {
    if (self.videoImportActive) [self cancelVideoImportShowingStatus:NO];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)showStatus:(NSString *)text {
    self.statusLabel.text = text;
    self.statusLabel.hidden = text.length == 0;
}

#pragma mark - Import

- (void)importAudio {
    if (self.videoImportActive) return;
    self.pickingVideoFromFiles = NO;
    self.pickingWebM = NO;
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio]
                                                                    asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

// A video from Files: only its audio track is kept. asCopy gives us
// our own copy to extract from (and delete afterwards), so a large
// source never has to be read into memory.
- (void)importVideoFromFiles {
    if (self.videoImportActive) return;
    self.pickingVideoFromFiles = YES;
    self.pickingWebM = NO;
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeMovie]
                                                                    asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

// A WebM file from Files: AVFoundation cannot open WebM, so its
// Opus audio is demuxed and decoded on-device (EZWebMConverter)
// and saved as M4A in the Sounds library. The imported type
// declaration in Info.plist is what lets Files offer .webm files
// to this picker at all.
- (void)importWebM {
    if (self.videoImportActive) return;
    self.pickingVideoFromFiles = NO;
    self.pickingWebM = YES;
    UTType *webmType = [UTType typeWithIdentifier:@"org.webmproject.webm"];
    NSArray<UTType *> *types = webmType ? @[webmType] : @[UTTypeData];
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types
                                                                    asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

// Convert on a background queue with the shared progress card;
// the result archives into Sounds and opens in the clip editor,
// exactly like extracted video audio. The picked copy is deleted
// either way, and a cancel leaves nothing behind.
- (void)convertWebMAtURL:(NSURL *)url
                   title:(NSString *)title
              generation:(NSInteger)generation {
    self.webmConversionActive = YES;
    self.webmConversionCancelled = NO;
    self.webmProgressFraction = 0;
    self.progressTitleLabel.text = NSLocalizedString(@"EZAudioEditor.ConvertingWebM", nil);
    self.progressView.progress = 0;
    NSString *outputName = [[@"webm-audio-" stringByAppendingString:[[NSUUID UUID] UUIDString]]
                            stringByAppendingPathExtension:@"m4a"];
    NSURL *outputURL = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:outputName]];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSError *error = nil;
        BOOL ok = [EZWebMConverter convertWebMAtURL:url
                                         toM4AAtURL:outputURL
            progress:^(double fraction) {
                __strong typeof(weakSelf) self = weakSelf;
                if (self && generation == self.videoImportGeneration) {
                    self.webmProgressFraction = fraction;
                }
            }
            shouldCancel:^BOOL{
                __strong typeof(weakSelf) self = weakSelf;
                return !self || self.webmConversionCancelled ||
                       generation != self.videoImportGeneration;
            }
            error:&error];
        if (scoped) [url stopAccessingSecurityScopedResource];
        [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || generation != self.videoImportGeneration) {
                [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
                return;
            }
            if (!ok) {
                [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
                NSString *status = nil;
                if (error.code == EZWebMConverterErrorCancelled) {
                    status = NSLocalizedString(@"EZAudioEditor.ImportCancelled", nil);
                } else if (error.code == EZWebMConverterErrorUnsupportedCodec) {
                    status = NSLocalizedString(@"EZAudioEditor.WebMUnsupportedCodec", nil);
                } else if (error.code == EZWebMConverterErrorNoAudioTrack) {
                    status = NSLocalizedString(@"EZAudioEditor.WebMNoAudio", nil);
                } else if (error.code == EZWebMConverterErrorNotWebM) {
                    status = NSLocalizedString(@"EZAudioEditor.WebMNotWebM", nil);
                } else {
                    status = NSLocalizedString(@"EZAudioEditor.WebMConvertFailed", nil);
                }
                // Show the converter's diagnostic (codec, packet,
                // OSStatus) with the message: a bare "could not
                // convert" gives nobody anything to act on.
                NSString *diagnostic =
                    [error.userInfo[EZWebMConverterDiagnosticKey]
                        isKindOfClass:NSString.class]
                        ? error.userInfo[EZWebMConverterDiagnosticKey] : nil;
                if (diagnostic.length &&
                    error.code != EZWebMConverterErrorCancelled) {
                    status = [NSString stringWithFormat:
                        NSLocalizedString(@"EZAudioEditor.WebMConvertFailedDetail", nil),
                        status, diagnostic];
                }
                [self finishVideoImportWithStatus:status];
                return;
            }
            // Conversion is done; archiving is the last step.
            // Clearing the flag stops the progress timer from
            // overwriting Importing/100% with Converting NN%
            // while the archive runs. Cancelling or closing the
            // hub during the archive is still covered by the
            // generation check in archiveAudioAtURL:.
            self.webmConversionActive = NO;
            self.progressTitleLabel.text =
                NSLocalizedString(@"EZAudioEditor.Importing", nil);
            self.progressView.progress = 1;
            self.progressCancelButton.hidden = YES;
            [self archiveAudioAtURL:outputURL title:title provider:@"webm-convert"
                         generation:generation
                         completion:^(BOOL success) {
                [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;
                if (generation != self.videoImportGeneration) return;
                [self finishVideoImportWithStatus:success ? nil
                    : NSLocalizedString(@"EZAudioEditor.ImportFailed", nil)];
            }];
        });
    });
}

// A video from the camera roll. PHPicker needs no photo-library
// permission prompt; the picked video is copied out of the item
// provider, then only its audio track is kept.
- (void)importVideoFromPhotos {
    if (self.videoImportActive) return;
    PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
    configuration.filter = [PHPickerFilter videosFilter];
    configuration.selectionLimit = 1;
    PHPickerViewController *picker =
        [[PHPickerViewController alloc] initWithConfiguration:configuration];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker
    didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (!provider) return;
    NSString *title = [self friendlyVideoTitleForName:provider.suggestedName];
    // Some providers vend a video only as UTTypeVideo, not the
    // narrower UTTypeMovie; try both before calling it unsupported.
    NSString *typeIdentifier =
        [provider hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]
            ? UTTypeMovie.identifier
            : ([provider hasItemConformingToTypeIdentifier:UTTypeVideo.identifier]
                ? UTTypeVideo.identifier : nil);
    if (!typeIdentifier) {
        [self showStatus:NSLocalizedString(@"EZAudioEditor.VideoUnsupported", nil)];
        return;
    }
    NSInteger generation = [self beginVideoImportWithTitle:title
        status:NSLocalizedString(@"EZAudioEditor.LoadingVideo", nil)];
    __weak typeof(self) weakSelf = self;
    // The provider file URL dies with this callback, so copy the
    // video into a temporary file first; extraction streams from
    // that file and deletes it when done, however large it is.
    self.videoLoadProgress =
        [provider loadFileRepresentationForTypeIdentifier:typeIdentifier
            completionHandler:^(NSURL *url, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        NSURL *copyURL = nil;
        if (url && self && generation == self.videoImportGeneration) {
            NSString *extension = url.pathExtension.length ? url.pathExtension : @"mov";
            NSString *name = [[@"video-import-" stringByAppendingString:[[NSUUID UUID] UUIDString]]
                              stringByAppendingPathExtension:extension];
            copyURL = [NSURL fileURLWithPath:
                [NSTemporaryDirectory() stringByAppendingPathComponent:name]];
            if (![[NSFileManager defaultManager] copyItemAtURL:url
                                                         toURL:copyURL
                                                         error:nil]) {
                copyURL = nil;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) {
                if (copyURL) [[NSFileManager defaultManager] removeItemAtURL:copyURL error:nil];
                return;
            }
            if (generation != self.videoImportGeneration) {
                if (copyURL) [[NSFileManager defaultManager] removeItemAtURL:copyURL error:nil];
                return;
            }
            self.videoLoadProgress = nil;
            if (!copyURL) {
                [self finishVideoImportWithStatus:
                    NSLocalizedString(@"EZAudioEditor.VideoImportFailed", nil)];
                return;
            }
            [self extractAudioFromVideoAtURL:copyURL title:title generation:generation];
        });
    }];
}

- (void)recordNewSound {
    EZAudioRecordViewController *recorder = [[EZAudioRecordViewController alloc] init];
    __weak typeof(self) weakSelf = self;
    recorder.onFinish = ^(NSURL *fileURL) {
        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.dateStyle = NSDateFormatterMediumStyle;
        formatter.timeStyle = NSDateFormatterShortStyle;
        NSString *title = [NSString stringWithFormat:@"%@ %@",
            NSLocalizedString(@"EZAudioEditor.RecordingTitle", nil),
            [formatter stringFromDate:[NSDate date]]];
        [weakSelf importPickedURL:fileURL title:title provider:@"recording"];
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:recorder];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.navigationBar.standardAppearance = [EZTheme navigationBarAppearance];
    nav.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    nav.navigationBar.tintColor = [EZTheme goldColor];
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = nav.sheetPresentationController;
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                          UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    BOOL pickingVideo = self.pickingVideoFromFiles;
    BOOL pickingWebM = self.pickingWebM;
    self.pickingVideoFromFiles = NO;
    self.pickingWebM = NO;
    if (!url) return;
    // Route by extension, not only by which row opened the
    // picker: the imported WebM type conforms to audio and
    // movie, so .webm files also appear in the Import Audio
    // and Import Video pickers, where the raw file would
    // archive unplayable or fail in AVFoundation. Same check
    // importAudioFileAtURL: already makes for Open In.
    if (pickingWebM ||
        [url.pathExtension.lowercaseString isEqualToString:@"webm"]) {
        NSString *title = [self friendlyVideoTitleForName:url.lastPathComponent];
        NSInteger generation = [self beginVideoImportWithTitle:title
            status:NSLocalizedString(@"EZAudioEditor.ConvertingWebM", nil)];
        [self convertWebMAtURL:url title:title generation:generation];
        return;
    }
    if (!pickingVideo) {
        [self importPickedURL:url title:nil provider:@"import"];
        return;
    }
    NSString *title = [self friendlyVideoTitleForName:url.lastPathComponent];
    NSInteger generation = [self beginVideoImportWithTitle:title
        status:NSLocalizedString(@"EZAudioEditor.ExtractingAudio", nil)];
    [self extractAudioFromVideoAtURL:url title:title generation:generation];
}

// One import pipeline for Files picks, chat Attach picks, new
// recordings, and audio extracted from a video: archive into the
// Sounds library, then open the editor. Edits made there still
// save only on Save, exactly as for every other source.
- (void)importPickedURL:(NSURL *)url title:(NSString *)title provider:(NSString *)provider {
    [self showStatus:NSLocalizedString(@"EZAudioEditor.Importing", nil)];
    __weak typeof(self) weakSelf = self;
    [self archiveAudioAtURL:url title:title provider:provider
                 completion:^(BOOL success) {
        if (!success) {
            [weakSelf showStatus:NSLocalizedString(@"EZAudioEditor.ImportFailed", nil)];
        }
    }];
}

// completion runs on the main queue. On success the clip editor is
// already pushed when it runs.
- (void)archiveAudioAtURL:(NSURL *)url
                    title:(NSString *)title
                 provider:(NSString *)provider
               completion:(void (^)(BOOL success))completion {
    [self archiveAudioAtURL:url title:title provider:provider
                 generation:-1 completion:completion];
}

// generation >= 0 ties the archive to a video import: cancelling or
// closing the hub bumps the generation, and a stale archive then
// neither saves nor pushes the editor. A save that already landed
// before the cancel is removed again, so a cancelled import leaves
// nothing behind.
- (void)archiveAudioAtURL:(NSURL *)url
                    title:(NSString *)title
                 provider:(NSString *)provider
               generation:(NSInteger)generation
               completion:(void (^)(BOOL success))completion {
    NSString *name = title.length ? title
        : (url.lastPathComponent.length ? url.lastPathComponent : @"Imported audio");
    NSString *ext = url.pathExtension.lowercaseString;
    __weak typeof(self) weakSelf = self;
    // Reading a long imported file can take seconds and hundreds of
    // megabytes; never do it on the main thread.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!data.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(NO);
        });
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
    __strong typeof(weakSelf) self = weakSelf;
    if (generation >= 0 && (!self || generation != self.videoImportGeneration)) {
        if (completion) completion(NO);
        return;
    }
    [[EZSoundLibraryManager sharedManager]
        saveAudioData:data
               prompt:name
             provider:provider
                model:nil
            extension:ext.length ? ext : @"m4a"
             metadata:@{@"title": title.length ? title : name.stringByDeletingPathExtension,
                        @"imported": @YES}
           completion:^(EZSoundManifestEntry *entry, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        BOOL stale = generation >= 0 &&
            (!self || generation != self.videoImportGeneration);
        if (!entry) {
            if (completion) completion(NO);
            return;
        }
        if (stale) {
            [[EZSoundLibraryManager sharedManager]
                deleteSoundWithUUID:entry.uuid completion:nil];
            if (completion) completion(NO);
            return;
        }
        if (!self) {
            if (completion) completion(NO);
            return;
        }
        [self showStatus:nil];
        EZTTSClipEditViewController *editor =
            [[EZTTSClipEditViewController alloc] initWithSoundEntry:entry];
        [self.navigationController pushViewController:editor animated:YES];
        if (completion) completion(YES);
    }];
    });
    });
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    self.pickingVideoFromFiles = NO;
    self.pickingWebM = NO;
}

#pragma mark - Video import

// The name the saved sound carries: the video's own name without
// its extension or underscores, never a raw identifier. A UUID-like
// or empty name falls back to a dated "Video audio" title, the same
// shape a new recording gets.
- (NSString *)friendlyVideoTitleForName:(NSString *)rawName {
    NSString *base = rawName.lastPathComponent.stringByDeletingPathExtension;
    base = [base stringByReplacingOccurrencesOfString:@"_" withString:@" "];
    base = [base stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    BOOL identifierLike = base.length == 0 ||
        [[NSUUID alloc] initWithUUIDString:base] != nil;
    if (!identifierLike) {
        NSRegularExpression *hexRun = [NSRegularExpression
            regularExpressionWithPattern:@"^[0-9A-Fa-f-]{32,}$" options:0 error:nil];
        identifierLike = [hexRun firstMatchInString:base options:0
                                              range:NSMakeRange(0, base.length)] != nil;
    }
    if (identifierLike) {
        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.dateStyle = NSDateFormatterMediumStyle;
        formatter.timeStyle = NSDateFormatterShortStyle;
        return [NSString stringWithFormat:@"%@ %@",
            NSLocalizedString(@"EZAudioEditor.VideoAudioTitle", nil),
            [formatter stringFromDate:[NSDate date]]];
    }
    if (base.length > 80) {
        // Cut on a composed-character boundary so an emoji or
        // accented character at the limit is never split in half.
        NSRange cut = [base rangeOfComposedCharacterSequencesForRange:
            NSMakeRange(0, 80)];
        base = [base substringToIndex:cut.length];
    }
    return base;
}

- (NSInteger)beginVideoImportWithTitle:(NSString *)title status:(NSString *)status {
    self.videoImportGeneration += 1;
    self.videoImportActive = YES;
    self.videoExportSession = nil;
    self.videoLoadProgress = nil;
    [self showStatus:nil];
    self.progressTitleLabel.text = status;
    self.progressNameLabel.text = title;
    self.progressView.progress = 0;
    self.progressCancelButton.hidden = NO;
    self.progressOverlay.hidden = NO;
    [self.view bringSubviewToFront:self.progressOverlay];
    [self.progressSpinner startAnimating];
    [self.videoProgressTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.videoProgressTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES
        block:^(NSTimer *timer) {
        [weakSelf refreshVideoProgress];
    }];
    return self.videoImportGeneration;
}

- (void)refreshVideoProgress {
    if (!self.videoImportActive) return;
    if (self.webmConversionActive) {
        float progress = (float)self.webmProgressFraction;
        self.progressView.progress = progress;
        NSInteger percent = (NSInteger)lround(progress * 100);
        self.progressTitleLabel.text = [NSString stringWithFormat:
            NSLocalizedString(@"EZAudioEditor.ConvertingWebMPercent", nil), (long)percent];
    } else if (self.videoExportSession) {
        float progress = self.videoExportSession.progress;
        self.progressView.progress = progress;
        NSInteger percent = (NSInteger)lround(progress * 100);
        self.progressTitleLabel.text = [NSString stringWithFormat:
            NSLocalizedString(@"EZAudioEditor.ExtractingAudioPercent", nil), (long)percent];
    } else if (self.videoLoadProgress.totalUnitCount > 0) {
        self.progressView.progress = (float)self.videoLoadProgress.fractionCompleted;
    }
}

- (void)finishVideoImportWithStatus:(NSString *)status {
    self.videoImportActive = NO;
    self.webmConversionActive = NO;
    self.videoExportSession = nil;
    self.videoLoadProgress = nil;
    [self.videoProgressTimer invalidate];
    self.videoProgressTimer = nil;
    [self.progressSpinner stopAnimating];
    self.progressOverlay.hidden = YES;
    if (status.length) [self showStatus:status];
}

- (void)cancelVideoImportTapped {
    [self cancelVideoImportShowingStatus:YES];
}

- (void)cancelVideoImportShowingStatus:(BOOL)showStatus {
    if (!self.videoImportActive) return;
    // Bump the generation first: whichever completion arrives late
    // (provider load, asset load, export) sees a stale generation,
    // deletes its temporary files, and leaves the UI alone.
    self.videoImportGeneration += 1;
    self.webmConversionCancelled = YES;
    [self.videoLoadProgress cancel];
    [self.videoExportSession cancelExport];
    [self finishVideoImportWithStatus:showStatus
        ? NSLocalizedString(@"EZAudioEditor.ImportCancelled", nil) : nil];
}

// Extract only the audio track as M4A (the same Apple M4A export
// preset the file converter uses), archive it in the Sounds
// library, and open it in the clip editor. The source video is a
// temporary copy in both entry paths and is deleted either way.
- (void)extractAudioFromVideoAtURL:(NSURL *)url
                             title:(NSString *)title
                        generation:(NSInteger)generation {
    self.progressTitleLabel.text = NSLocalizedString(@"EZAudioEditor.ExtractingAudio", nil);
    self.progressView.progress = 0;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    __weak typeof(self) weakSelf = self;
    [asset loadValuesAsynchronouslyForKeys:@[@"tracks", @"duration", @"playable"]
                         completionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || generation != self.videoImportGeneration) {
                if (scoped) [url stopAccessingSecurityScopedResource];
                [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                return;
            }
            AVKeyValueStatus tracksStatus =
                [asset statusOfValueForKey:@"tracks" error:nil];
            double duration = CMTIME_IS_NUMERIC(asset.duration)
                ? CMTimeGetSeconds(asset.duration) : -1;
            NSString *failure = nil;
            if (tracksStatus != AVKeyValueStatusLoaded || ![asset isPlayable] || duration == 0) {
                failure = NSLocalizedString(@"EZAudioEditor.VideoUnsupported", nil);
            } else if (![asset tracksWithMediaType:AVMediaTypeAudio].count) {
                failure = NSLocalizedString(@"EZAudioEditor.VideoNoAudio", nil);
            } else if (![[AVAssetExportSession exportPresetsCompatibleWithAsset:asset]
                            containsObject:AVAssetExportPresetAppleM4A]) {
                failure = NSLocalizedString(@"EZAudioEditor.VideoUnsupported", nil);
            }
            if (failure) {
                if (scoped) [url stopAccessingSecurityScopedResource];
                [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                [self finishVideoImportWithStatus:failure];
                return;
            }
            NSString *outputName = [[@"video-audio-" stringByAppendingString:[[NSUUID UUID] UUIDString]]
                                    stringByAppendingPathExtension:@"m4a"];
            NSURL *outputURL = [NSURL fileURLWithPath:
                [NSTemporaryDirectory() stringByAppendingPathComponent:outputName]];
            AVAssetExportSession *session = [[AVAssetExportSession alloc]
                initWithAsset:asset presetName:AVAssetExportPresetAppleM4A];
            if (!session) {
                if (scoped) [url stopAccessingSecurityScopedResource];
                [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                [self finishVideoImportWithStatus:
                    NSLocalizedString(@"EZAudioEditor.VideoUnsupported", nil)];
                return;
            }
            session.outputURL = outputURL;
            session.outputFileType = AVFileTypeAppleM4A;
            self.videoExportSession = session;
            [session exportAsynchronouslyWithCompletionHandler:^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) self = weakSelf;
                    if (scoped) [url stopAccessingSecurityScopedResource];
                    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                    if (!self || generation != self.videoImportGeneration) {
                        [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
                        return;
                    }
                    self.videoExportSession = nil;
                    NSDictionary *attributes = [[NSFileManager defaultManager]
                        attributesOfItemAtPath:outputURL.path error:nil];
                    unsigned long long outputSize = [attributes[NSFileSize] unsignedLongLongValue];
                    if (session.status == AVAssetExportSessionStatusCancelled) {
                        [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
                        [self finishVideoImportWithStatus:
                            NSLocalizedString(@"EZAudioEditor.ImportCancelled", nil)];
                        return;
                    }
                    if (session.status != AVAssetExportSessionStatusCompleted || outputSize == 0) {
                        [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
                        [self finishVideoImportWithStatus:
                            NSLocalizedString(@"EZAudioEditor.VideoImportFailed", nil)];
                        return;
                    }
                    // Saving into the Sounds library is the last
                    // step; the Cancel button goes away for it, but
                    // closing the hub still cancels via the
                    // generation check in the archive.
                    self.progressTitleLabel.text =
                        NSLocalizedString(@"EZAudioEditor.Importing", nil);
                    self.progressView.progress = 1;
                    self.progressCancelButton.hidden = YES;
                    [self archiveAudioAtURL:outputURL title:title provider:@"video-import"
                                 generation:generation
                                 completion:^(BOOL success) {
                        [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
                        __strong typeof(weakSelf) self = weakSelf;
                        if (!self) return;
                        // Cancelled or closed during the archive:
                        // the cancel already reset the UI, and the
                        // stale archive saved and pushed nothing.
                        if (generation != self.videoImportGeneration) return;
                        [self finishVideoImportWithStatus:success ? nil
                            : NSLocalizedString(@"EZAudioEditor.ImportFailed", nil)];
                    }];
                });
            }];
        });
    }];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return NSLocalizedString(@"EZAudioEditor.ImportSection", nil);
        case 1: return NSLocalizedString(@"EZAudioEditor.TTSSection", nil);
        default: return NSLocalizedString(@"EZAudioEditor.FXSection", nil);
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 5;
    if (section == 1) return MAX((NSInteger)self.ttsEntries.count, 1);
    return MAX((NSInteger)self.soundEntries.count, 1);
}

- (NSString *)durationText:(double)seconds {
    NSInteger total = MAX((NSInteger)0, (NSInteger)lround(seconds));
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"EZAudioEditorCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:reuse];
    }
    cell.backgroundColor = [EZTheme cardColor];
    cell.textLabel.textColor = [EZTheme primaryTextColor];
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.textColor = [EZTheme secondaryTextColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = NSLocalizedString(@"EZAudioEditor.Import", nil);
            cell.detailTextLabel.text = NSLocalizedString(@"EZAudioEditor.ImportDetail", nil);
            cell.imageView.image = [UIImage systemImageNamed:@"square.and.arrow.down"];
        } else if (indexPath.row == 1) {
            cell.textLabel.text = NSLocalizedString(@"EZAudioEditor.ImportVideoPhotos", nil);
            cell.detailTextLabel.text = NSLocalizedString(@"EZAudioEditor.ImportVideoPhotosDetail", nil);
            cell.imageView.image = [UIImage systemImageNamed:@"photo.on.rectangle"];
        } else if (indexPath.row == 2) {
            cell.textLabel.text = NSLocalizedString(@"EZAudioEditor.ImportVideoFiles", nil);
            cell.detailTextLabel.text = NSLocalizedString(@"EZAudioEditor.ImportVideoFilesDetail", nil);
            cell.imageView.image = [UIImage systemImageNamed:@"film"];
        } else if (indexPath.row == 3) {
            cell.textLabel.text = NSLocalizedString(@"EZAudioEditor.ConvertWebM", nil);
            cell.detailTextLabel.text = NSLocalizedString(@"EZAudioEditor.ConvertWebMDetail", nil);
            cell.imageView.image = [UIImage systemImageNamed:@"arrow.triangle.2.circlepath"];
        } else {
            cell.textLabel.text = NSLocalizedString(@"EZAudioEditor.RecordNewSound", nil);
            cell.detailTextLabel.text = NSLocalizedString(@"EZAudioEditor.RecordNewSoundDetail", nil);
            cell.imageView.image = [UIImage systemImageNamed:@"record.circle"];
        }
        cell.imageView.tintColor = [EZTheme goldColor];
        return cell;
    }
    cell.imageView.image = [UIImage systemImageNamed:@"waveform"];
    cell.imageView.tintColor = [EZTheme goldColor];

    if (indexPath.section == 1) {
        if (!self.ttsEntries.count) {
            cell.textLabel.text = NSLocalizedString(@"EZAudioEditor.NoTTS", nil);
            cell.detailTextLabel.text = nil;
            cell.accessoryType = UITableViewCellAccessoryNone;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        EZTTSManifestEntry *entry = self.ttsEntries[indexPath.row];
        id rawTitle = entry.metadata[@"title"];
        NSString *title = [rawTitle isKindOfClass:NSString.class] ? rawTitle : nil;
        cell.textLabel.text = title.length ? title
            : (entry.preview.length ? entry.preview : entry.prompt);
        cell.detailTextLabel.text = [self durationText:entry.duration];
        return cell;
    }

    if (!self.soundEntries.count) {
        cell.textLabel.text = NSLocalizedString(@"EZAudioEditor.NoFX", nil);
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    EZSoundManifestEntry *entry = self.soundEntries[indexPath.row];
    id rawTitle = entry.metadata[@"title"];
        NSString *title = [rawTitle isKindOfClass:NSString.class] ? rawTitle : nil;
    cell.textLabel.text = title.length ? title
        : (entry.preview.length ? entry.preview : entry.prompt);
    cell.detailTextLabel.text = [self durationText:entry.duration];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        if (indexPath.row == 0) [self importAudio];
        else if (indexPath.row == 1) [self importVideoFromPhotos];
        else if (indexPath.row == 2) [self importVideoFromFiles];
        else if (indexPath.row == 3) [self importWebM];
        else [self recordNewSound];
        return;
    }
    EZTTSClipEditViewController *editor = nil;
    if (indexPath.section == 1) {
        if (indexPath.row >= (NSInteger)self.ttsEntries.count) return;
        editor = [[EZTTSClipEditViewController alloc]
                     initWithEntry:self.ttsEntries[indexPath.row]];
    } else {
        if (indexPath.row >= (NSInteger)self.soundEntries.count) return;
        editor = [[EZTTSClipEditViewController alloc]
                     initWithSoundEntry:self.soundEntries[indexPath.row]];
    }
    [self.navigationController pushViewController:editor animated:YES];
}

@end
