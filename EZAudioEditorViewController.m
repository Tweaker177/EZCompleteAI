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
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <AVFoundation/AVFoundation.h>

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
    self.isModalInPresentation = YES;
    self.navigationController.isModalInPresentation = YES;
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
                                           UIDocumentPickerDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, copy) NSArray<EZTTSManifestEntry *> *ttsEntries;
@property (nonatomic, copy) NSArray<EZSoundManifestEntry *> *soundEntries;
@property (nonatomic, strong, nullable) NSURL *pendingImportURL;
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
    [self importPickedURL:url title:nil provider:@"import"];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)showStatus:(NSString *)text {
    self.statusLabel.text = text;
    self.statusLabel.hidden = text.length == 0;
}

#pragma mark - Import

- (void)importAudio {
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio]
                                                                    asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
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
    if (!url) return;
    [self importPickedURL:url title:nil provider:@"import"];
}

// One import pipeline for Files picks, chat Attach picks, and new
// recordings: archive into the Sounds library, then open the editor.
- (void)importPickedURL:(NSURL *)url title:(NSString *)title provider:(NSString *)provider {
    NSString *name = title.length ? title
        : (url.lastPathComponent.length ? url.lastPathComponent : @"Imported audio");
    NSString *ext = url.pathExtension.lowercaseString;
    [self showStatus:NSLocalizedString(@"EZAudioEditor.Importing", nil)];
    __weak typeof(self) weakSelf = self;
    // Reading a long imported file can take seconds and hundreds of
    // megabytes; never do it on the main thread.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!data.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf showStatus:NSLocalizedString(@"EZAudioEditor.ImportFailed", nil)];
        });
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
        if (!self) return;
        if (!entry) {
            [self showStatus:NSLocalizedString(@"EZAudioEditor.ImportFailed", nil)];
            return;
        }
        [self showStatus:nil];
        EZTTSClipEditViewController *editor =
            [[EZTTSClipEditViewController alloc] initWithSoundEntry:entry];
        [self.navigationController pushViewController:editor animated:YES];
    }];
    });
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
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
    if (section == 0) return 2;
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
    cell.detailTextLabel.textColor = [EZTheme secondaryTextColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = NSLocalizedString(@"EZAudioEditor.Import", nil);
            cell.detailTextLabel.text = NSLocalizedString(@"EZAudioEditor.ImportDetail", nil);
            cell.imageView.image = [UIImage systemImageNamed:@"square.and.arrow.down"];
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
