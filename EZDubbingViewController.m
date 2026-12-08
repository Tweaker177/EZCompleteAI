#import "EZDubbingViewController.h"
#import "EZDubbingAudioPreparer.h"
#import "EZDubbingService.h"
#import "EZAuthManager.h"
#import "EZEntitlementManager.h"
#import "EZTheme.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <AVFoundation/AVFoundation.h>


static NSString *EZDubbingFormatTime(NSTimeInterval seconds) {
    if (!isfinite(seconds) || seconds < 0) seconds = 0;
    NSInteger total = (NSInteger)llround(seconds);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

// Inline player for a finished dub: a real player screen (AVPlayer with
// play/pause, scrubbing and a share action), never Quick Look. Video dubs
// show their picture through the player layer; audio dubs show a plain
// backdrop with the same controls.
@interface EZDubbingPlayerViewController : UIViewController
@property (nonatomic, strong) NSURL *mediaURL;
@property (nonatomic) BOOL isVideo;
@end

@implementation EZDubbingPlayerViewController {
    AVPlayer *_player;
    AVPlayerLayer *_playerLayer;
    UIButton *_playButton;
    UISlider *_slider;
    UILabel *_timeLabel;
    id _timeObserver;
    BOOL _scrubbing;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.title = self.isVideo ? @"Dubbed video" : @"Dubbed audio";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(closePlayer)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction target:self action:@selector(shareMedia)];

    _player = [AVPlayer playerWithURL:self.mediaURL];
    if (self.isVideo) {
        _playerLayer = [AVPlayerLayer playerLayerWithPlayer:_player];
        _playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        _playerLayer.backgroundColor = UIColor.blackColor.CGColor;
        [self.view.layer addSublayer:_playerLayer];
    } else {
        UILabel *backdrop = [[UILabel alloc] init];
        backdrop.text = @"Dubbed audio";
        backdrop.textColor = [EZTheme secondaryTextColor];
        backdrop.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
        backdrop.textAlignment = NSTextAlignmentCenter;
        backdrop.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:backdrop];
        [NSLayoutConstraint activateConstraints:@[
            [backdrop.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
            [backdrop.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:-60],
        ]];
    }

    UIView *controls = [[UIView alloc] init];
    controls.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:controls];
    _playButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _playButton.tintColor = [EZTheme goldColor];
    [_playButton setImage:[UIImage systemImageNamed:@"pause.fill"] forState:UIControlStateNormal];
    [_playButton addTarget:self action:@selector(togglePlay) forControlEvents:UIControlEventTouchUpInside];
    _playButton.translatesAutoresizingMaskIntoConstraints = NO;
    [controls addSubview:_playButton];
    _slider = [[UISlider alloc] init];
    _slider.tintColor = [EZTheme goldColor];
    _slider.translatesAutoresizingMaskIntoConstraints = NO;
    [_slider addTarget:self action:@selector(scrubBegan) forControlEvents:UIControlEventTouchDown];
    [_slider addTarget:self action:@selector(scrubEnded) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [controls addSubview:_slider];
    _timeLabel = [[UILabel alloc] init];
    _timeLabel.text = @"0:00 / 0:00";
    _timeLabel.textColor = [EZTheme secondaryTextColor];
    _timeLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _timeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [controls addSubview:_timeLabel];
    [NSLayoutConstraint activateConstraints:@[
        [controls.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [controls.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [controls.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor],
        [controls.heightAnchor constraintEqualToConstant:104],
        [_playButton.leadingAnchor constraintEqualToAnchor:controls.leadingAnchor constant:16],
        [_playButton.centerYAnchor constraintEqualToAnchor:controls.centerYAnchor],
        [_playButton.widthAnchor constraintEqualToConstant:44],
        [_playButton.heightAnchor constraintEqualToConstant:44],
        [_slider.leadingAnchor constraintEqualToAnchor:_playButton.trailingAnchor constant:12],
        [_slider.trailingAnchor constraintEqualToAnchor:controls.trailingAnchor constant:-16],
        [_slider.topAnchor constraintEqualToAnchor:controls.topAnchor constant:16],
        [_timeLabel.leadingAnchor constraintEqualToAnchor:_slider.leadingAnchor],
        [_timeLabel.topAnchor constraintEqualToAnchor:_slider.bottomAnchor constant:4],
    ]];

    __weak typeof(self) weakSelf = self;
    _timeObserver = [_player addPeriodicTimeObserverForInterval:CMTimeMake(1, 4) queue:dispatch_get_main_queue() usingBlock:^(CMTime time) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_scrubbing) return;
        NSTimeInterval duration = CMTimeGetSeconds(strongSelf->_player.currentItem.duration);
        NSTimeInterval current = CMTimeGetSeconds(time);
        if (isfinite(duration) && duration > 0) {
            strongSelf->_slider.maximumValue = (float)duration;
            strongSelf->_slider.value = (float)current;
        }
        strongSelf->_timeLabel.text = [NSString stringWithFormat:@"%@ / %@", EZDubbingFormatTime(current), EZDubbingFormatTime(duration)];
    }];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(playerDidEnd) name:AVPlayerItemDidPlayToEndTimeNotification object:_player.currentItem];
    [_player play];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (_playerLayer) {
        CGRect bounds = self.view.bounds;
        _playerLayer.frame = CGRectMake(0, 0, bounds.size.width, bounds.size.height - 104 - self.view.safeAreaInsets.bottom);
    }
}

- (void)togglePlay {
    if (_player.rate > 0) {
        [_player pause];
        [_playButton setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
    } else {
        [_player play];
        [_playButton setImage:[UIImage systemImageNamed:@"pause.fill"] forState:UIControlStateNormal];
    }
}

- (void)scrubBegan { _scrubbing = YES; }

- (void)scrubEnded {
    _scrubbing = NO;
    [_player seekToTime:CMTimeMakeWithSeconds(_slider.value, 600)];
}

- (void)playerDidEnd {
    [_player seekToTime:kCMTimeZero];
    [_playButton setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
}

- (void)shareMedia {
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[self.mediaURL] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.view;
    share.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:share animated:YES completion:nil];
}

- (void)closePlayer {
    [_player pause];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)dealloc {
    if (_timeObserver) [_player removeTimeObserver:_timeObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}
@end

@interface EZDubbingViewController () <UIDocumentPickerDelegate, UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UILabel *fileLabel;
@property (nonatomic, strong) UILabel *languageLabel;
@property (nonatomic, strong) UILabel *messageLabel;
@property (nonatomic, strong) UIButton *chooseButton;
@property (nonatomic, strong) UIButton *languageButton;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, copy) NSArray<NSDictionary *> *jobs;
@property (nonatomic, strong) NSURL *wavURL;
@property (nonatomic, strong) NSURL *sourceCopyURL;
@property (nonatomic) BOOL sourceIsVideo;
@property (nonatomic, copy) NSString *language;
@property (nonatomic) NSTimeInterval duration;
@property (nonatomic) BOOL busy;
@end

@implementation EZDubbingViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Dubbing V1";
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.jobs = @[];
    self.language = @"es";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(refresh)];

    self.fileLabel = [self label:@"Choose an audio or video file (up to 10 minutes)." size:14];
    self.languageLabel = [self label:@"Target language: Spanish" size:14];
    self.messageLabel = [self label:@"125 coins per minute per language, prorated and rounded up." size:13];
    self.chooseButton = [self button:@"Choose file" action:@selector(chooseFile)];
    self.languageButton = [self button:@"Change language" action:@selector(chooseLanguage)];
    self.startButton = [self button:@"Create dub" action:@selector(startDub)];
    UIStackView *controls = [[UIStackView alloc] initWithArrangedSubviews:@[self.fileLabel, self.chooseButton, self.languageLabel, self.languageButton, self.messageLabel, self.startButton]];
    controls.axis = UILayoutConstraintAxisVertical;
    controls.spacing = 8;
    controls.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:controls];
    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.backgroundColor = UIColor.clearColor;
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.table];
    [NSLayoutConstraint activateConstraints:@[
        [controls.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [controls.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [controls.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [self.table.topAnchor constraintEqualToAnchor:controls.bottomAnchor constant:12],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    [self refresh];
}

- (UILabel *)label:(NSString *)text size:(CGFloat)size {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.numberOfLines = 0;
    label.textColor = [EZTheme primaryTextColor];
    label.font = [UIFont preferredFontForTextStyle:size < 14 ? UIFontTextStyleFootnote : UIFontTextStyleSubheadline];
    return label;
}

- (UIButton *)button:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.tintColor = [EZTheme goldColor];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)setBusy:(BOOL)busy {
    _busy = busy;
    self.chooseButton.enabled = !busy;
    self.languageButton.enabled = !busy;
    self.startButton.enabled = !busy;
    self.navigationItem.rightBarButtonItem.enabled = !busy;
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)alert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSString *)pendingKey {
    NSString *userID = [EZAuthManager shared].userId;
    return userID.length ? [@"EZDubbing.pending." stringByAppendingString:userID] : nil;
}

- (NSDictionary *)pending {
    NSString *key = [self pendingKey];
    id value = key ? [[NSUserDefaults standardUserDefaults] objectForKey:key] : nil;
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

- (void)chooseFile {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio, UTTypeMovie] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *source = urls.firstObject;
    if (!source) return;
    self.busy = YES;
    self.messageLabel.text = @"Preparing audio…";
    [EZDubbingAudioPreparer prepareURL:source completion:^(NSURL *wavURL, NSTimeInterval duration, NSError *error) {
        self.busy = NO;
        if (error || !wavURL) {
            self.messageLabel.text = @"125 coins per minute per language, prorated and rounded up.";
            [self alert:@"Could not prepare audio" message:error.localizedDescription ?: @"Please choose another file."];
            return;
        }
        if (self.wavURL) [[NSFileManager defaultManager] removeItemAtURL:self.wavURL error:nil];
        self.wavURL = wavURL;
        self.duration = duration;
        if (self.sourceCopyURL) { [[NSFileManager defaultManager] removeItemAtURL:self.sourceCopyURL error:nil]; self.sourceCopyURL = nil; self.sourceIsVideo = NO; }
        AVURLAsset *pickedAsset = [AVURLAsset URLAssetWithURL:source options:nil];
        if ([pickedAsset tracksWithMediaType:AVMediaTypeVideo].count > 0) {
            NSURL *appSupport = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
            NSURL *incoming = [appSupport URLByAppendingPathComponent:@"EZDubbingIncoming" isDirectory:YES];
            [[NSFileManager defaultManager] createDirectoryAtURL:incoming withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *extension = source.pathExtension.length ? source.pathExtension : @"mov";
            NSURL *copyURL = [incoming URLByAppendingPathComponent:[@"current" stringByAppendingPathExtension:extension]];
            [[NSFileManager defaultManager] removeItemAtURL:copyURL error:nil];
            if ([[NSFileManager defaultManager] copyItemAtURL:source toURL:copyURL error:nil]) {
                self.sourceCopyURL = copyURL;
                self.sourceIsVideo = YES;
            }
        }
        self.fileLabel.text = [NSString stringWithFormat:@"%@ · %.1f seconds", source.lastPathComponent, duration];
        NSString *estimate = [NSString stringWithFormat:@"Estimated cost: %ld coins per language.", (long)ceil(duration * 125.0 / 60.0)];
        self.messageLabel.text = self.sourceIsVideo ? [estimate stringByAppendingString:@" Video in, video out: the dubbed audio is rebuilt into your video."] : estimate;
    }];
}

- (void)chooseLanguage {
    NSArray *languages = @[@[@"Spanish", @"es"], @[@"English", @"en"], @[@"French", @"fr"], @[@"German", @"de"], @[@"Italian", @"it"], @[@"Portuguese", @"pt"], @[@"Hindi", @"hi"], @[@"Japanese", @"ja"], @[@"Korean", @"ko"], @[@"Chinese", @"zh"], @[@"Arabic", @"ar"], @[@"Russian", @"ru"]];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Target language" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSArray *item in languages) {
        [sheet addAction:[UIAlertAction actionWithTitle:item[0] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            self.language = item[1];
            self.languageLabel.text = [@"Target language: " stringByAppendingString:item[0]];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.languageButton;
    sheet.popoverPresentationController.sourceRect = self.languageButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)startDub {
    if (![self pendingKey]) { [self alert:@"Sign in required" message:@"Sign in before creating a dub."]; return; }
    NSDictionary *pending = [self pending];
    if (pending) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Unconfirmed submission" message:@"A previous upload has not been confirmed. Retry the same job to avoid a duplicate charge." preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Retry same job" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { [self submitPending:pending]; }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    if (!self.wavURL) { [self alert:@"Choose a file" message:@"Choose audio or video to dub first."]; return; }
    NSInteger estimate = (NSInteger)ceil(self.duration * 125.0 / 60.0);
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"Create dub?" message:[NSString stringWithFormat:@"Estimated cost: %ld coins for %@. The server verifies the duration and final charge.", (long)estimate, self.language] preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:@"Create" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *key = [self pendingKey];
        if (!key || [self pending]) { [self alert:@"Unable to start" message:@"Check your account and any unconfirmed submission."]; return; }
        NSString *jobID = NSUUID.UUID.UUIDString.lowercaseString;
        NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
        NSURL *folder = [root URLByAppendingPathComponent:@"EZDubbingPending" isDirectory:YES];
        NSError *error = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} error:&error]) {
            [self alert:@"Could not save submission" message:error.localizedDescription]; return;
        }
        NSURL *saved = [folder URLByAppendingPathComponent:[jobID stringByAppendingPathExtension:@"wav"]];
        if (![[NSFileManager defaultManager] moveItemAtURL:self.wavURL toURL:saved error:&error]) {
            [self alert:@"Could not save submission" message:error.localizedDescription]; return;
        }
        self.wavURL = nil;
        if (self.sourceCopyURL) {
            NSURL *sourcesFolder = [root URLByAppendingPathComponent:@"EZDubbingSources" isDirectory:YES];
            [[NSFileManager defaultManager] createDirectoryAtURL:sourcesFolder withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *sourceName = [jobID stringByAppendingPathExtension:self.sourceCopyURL.pathExtension.length ? self.sourceCopyURL.pathExtension : @"mov"];
            NSURL *sourceDest = [sourcesFolder URLByAppendingPathComponent:sourceName];
            [[NSFileManager defaultManager] removeItemAtURL:sourceDest error:nil];
            if ([[NSFileManager defaultManager] moveItemAtURL:self.sourceCopyURL toURL:sourceDest error:nil]) {
                NSMutableDictionary *map = [[self sourcesMap] mutableCopy] ?: [NSMutableDictionary dictionary];
                map[jobID] = @{@"file": sourceName, @"kind": @"video"};
                [self saveSourcesMap:map];
            }
            self.sourceCopyURL = nil;
            self.sourceIsVideo = NO;
        }
        NSDictionary *entry = @{@"id":jobID, @"language":self.language, @"file":saved.lastPathComponent, @"user": [EZAuthManager shared].userId, @"duration": @(self.duration)};
        [[NSUserDefaults standardUserDefaults] setObject:entry forKey:key];
        self.fileLabel.text = @"Submission saved for recovery.";
        [self submitPending:entry];
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)submitPending:(NSDictionary *)pending {
    NSString *jobID = [pending[@"id"] isKindOfClass:NSString.class] ? pending[@"id"] : nil;
    NSString *language = [pending[@"language"] isKindOfClass:NSString.class] ? pending[@"language"] : nil;
    NSString *file = [pending[@"file"] isKindOfClass:NSString.class] ? pending[@"file"] : nil;
    NSString *user = [pending[@"user"] isKindOfClass:NSString.class] ? pending[@"user"] : nil;
    if (!jobID.length || !language.length || !file.length || ![file isEqualToString:file.lastPathComponent] || ![user isEqualToString:[EZAuthManager shared].userId]) {
        [self alert:@"Recovery unavailable" message:@"The saved submission is invalid or belongs to a different account."]; return;
    }
    NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *wav = [[root URLByAppendingPathComponent:@"EZDubbingPending" isDirectory:YES] URLByAppendingPathComponent:file];
    self.busy = YES;
    self.messageLabel.text = @"Submitting dub…";
    [[EZDubbingService sharedService] startJob:jobID language:language wavURL:wav completion:^(NSDictionary *result, NSError *error) {
        self.busy = NO;
        NSDictionary *job = [result[@"job"] isKindOfClass:NSDictionary.class] ? result[@"job"] : nil;
        // A 402 is returned by the reservation RPC before any debit or provider
        // submission. Release the pending record so the user can add coins or
        // choose another file; retain the prepared WAV for another attempt.
        if (error && [error.domain isEqualToString:@"EZDubbingService"] && error.code == 402 &&
            [user isEqualToString:[EZAuthManager shared].userId]) {
            NSString *key = [@"EZDubbing.pending." stringByAppendingString:user];
            NSDictionary *saved = [[NSUserDefaults standardUserDefaults] objectForKey:key];
            if ([saved[@"id"] isEqualToString:jobID]) {
                [[NSUserDefaults standardUserDefaults] removeObjectForKey:key];
                if (self.wavURL) [[NSFileManager defaultManager] removeItemAtURL:self.wavURL error:nil];
                self.wavURL = wav;
                self.language = language;
                NSNumber *savedDuration = [pending[@"duration"] isKindOfClass:NSNumber.class] ? pending[@"duration"] : nil;
                if (savedDuration) self.duration = savedDuration.doubleValue;
                self.fileLabel.text = @"Prepared audio retained. Add coins and try again.";
            }
            self.messageLabel.text = @"Not enough coins. No coins were charged.";
            [self alert:@"Not enough coins" message:error.localizedDescription];
            return;
        }
        if (error || ![job[@"id"] isEqualToString:jobID]) {
            self.messageLabel.text = @"Submission unconfirmed. Retry the same job before starting another.";
            [self alert:@"Submission not confirmed" message:error.localizedDescription ?: @"Retry the same job to check its status safely."];
            return;
        }
        NSString *key = [@"EZDubbing.pending." stringByAppendingString:user];
        NSDictionary *saved = [[NSUserDefaults standardUserDefaults] objectForKey:key];
        if ([saved[@"id"] isEqualToString:jobID]) {
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:key];
            [[NSFileManager defaultManager] removeItemAtURL:wav error:nil];
        }
        self.messageLabel.text = @"Submission received. Tap a job below to refresh its status.";
        [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {}];
        [self refresh];
    }];
}

- (NSString *)sourcesKey {
    NSString *userID = [EZAuthManager shared].userId;
    return userID.length ? [@"EZDubbing.sources." stringByAppendingString:userID] : nil;
}

- (NSDictionary *)sourcesMap {
    NSString *key = [self sourcesKey];
    id value = key ? [[NSUserDefaults standardUserDefaults] objectForKey:key] : nil;
    return [value isKindOfClass:NSDictionary.class] ? value : @{};
}

- (void)saveSourcesMap:(NSDictionary *)map {
    NSString *key = [self sourcesKey];
    if (key) [[NSUserDefaults standardUserDefaults] setObject:map forKey:key];
}

// Drops a job's retained source video (after its rebuild is cached, or when
// the job failed and will never need it).
- (void)forgetSourceForJob:(NSString *)jobID {
    NSMutableDictionary *map = [[self sourcesMap] mutableCopy];
    NSDictionary *entry = [map[jobID] isKindOfClass:NSDictionary.class] ? map[jobID] : nil;
    NSString *file = [entry[@"file"] isKindOfClass:NSString.class] ? entry[@"file"] : nil;
    if (file.length) {
        NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
        NSURL *path = [[root URLByAppendingPathComponent:@"EZDubbingSources" isDirectory:YES] URLByAppendingPathComponent:file];
        [[NSFileManager defaultManager] removeItemAtURL:path error:nil];
    }
    [map removeObjectForKey:jobID];
    [self saveSourcesMap:map];
}

- (void)refresh {
    if (![EZAuthManager shared].isLoggedIn) { self.jobs = @[]; [self.table reloadData]; return; }
    NSString *user = [EZAuthManager shared].userId;
    [[EZDubbingService sharedService] fetchLibrary:^(NSArray<NSDictionary *> *jobs, NSError *error) {
        if (![user isEqualToString:[EZAuthManager shared].userId]) return;
        if (error) { self.messageLabel.text = error.localizedDescription; return; }
        self.jobs = jobs ?: @[];
        [self.table reloadData];
    }];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return self.jobs.count; }
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section { return @"Dubbing library — tap to refresh or play"; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"dub"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"dub"];
    NSDictionary *job = self.jobs[(NSUInteger)indexPath.row];
    NSString *language = [job[@"target_language"] isKindOfClass:NSString.class] ? job[@"target_language"] : @"?";
    NSString *status = [job[@"status"] isKindOfClass:NSString.class] ? job[@"status"] : @"unknown";
    cell.textLabel.text = [NSString stringWithFormat:@"%@ · %@", language.uppercaseString, status];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ coins · %@", job[@"coins_reserved"] ?: @0, job[@"created_at"] ?: @""];
    cell.backgroundColor = UIColor.clearColor;
    cell.textLabel.textColor = [EZTheme primaryTextColor];
    cell.detailTextLabel.textColor = [EZTheme secondaryTextColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.busy) return;
    NSDictionary *job = self.jobs[(NSUInteger)indexPath.row];
    NSString *jobID = [job[@"id"] isKindOfClass:NSString.class] ? job[@"id"] : nil;
    if (!jobID.length) return;
    self.busy = YES;
    [[EZDubbingService sharedService] fetchStatus:jobID completion:^(NSDictionary *updated, NSError *error) {
        self.busy = NO;
        if (error) { [self alert:@"Could not refresh" message:error.localizedDescription]; return; }
        [self refresh];
        [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {}];
        NSString *status = [updated[@"status"] isKindOfClass:NSString.class] ? updated[@"status"] : @"unknown";
        if ([status isEqualToString:@"complete"]) { [self playJob:jobID]; return; }
        if ([status isEqualToString:@"failed"]) [self forgetSourceForJob:jobID];
        NSString *detail = [updated[@"error_text"] isKindOfClass:NSString.class] ? updated[@"error_text"] : nil;
        [self alert:@"Dubbing status" message:detail.length ? detail : [NSString stringWithFormat:@"Status: %@. Tap again later to check progress.", status]];
    }];
}

- (void)playJob:(NSString *)jobID {
    // A rebuilt video from an earlier play is reused without another download.
    NSURL *appSupport = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *cachedVideo = [[appSupport URLByAppendingPathComponent:@"EZDubbingOutputs" isDirectory:YES] URLByAppendingPathComponent:[jobID stringByAppendingPathExtension:@"mp4"]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:cachedVideo.path]) { [self presentPlayerWithURL:cachedVideo isVideo:YES]; return; }
    self.busy = YES;
    [[EZDubbingService sharedService] fetchDownloadURL:jobID completion:^(NSURL *url, NSError *error) {
        if (error || !url) { self.busy = NO; [self alert:@"Download unavailable" message:error.localizedDescription ?: @"Please try again."]; return; }
        [[[NSURLSession sharedSession] downloadTaskWithURL:url completionHandler:^(NSURL *temporary, NSURLResponse *response, NSError *downloadError) {
            NSURL *caches = [[[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask] firstObject];
            NSURL *destination = [caches URLByAppendingPathComponent:[NSString stringWithFormat:@"dub-%@.flac", jobID]];
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSError *copyError = downloadError;
            if (!copyError && status >= 200 && status < 300 && temporary) {
                [[NSFileManager defaultManager] removeItemAtURL:destination error:nil];
                if (![[NSFileManager defaultManager] copyItemAtURL:temporary toURL:destination error:&copyError] && !copyError) copyError = [NSError errorWithDomain:@"EZDubbing" code:1 userInfo:nil];
            } else if (!copyError) copyError = [NSError errorWithDomain:@"EZDubbing" code:status userInfo:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.busy = NO;
                if (copyError) { [self alert:@"Download failed" message:copyError.localizedDescription ?: @"Please try again."]; return; }
                [self playDownloadedAudio:destination forJob:jobID];
            });
        }] resume];
    }];
}

// The server deliverable is the dubbed audio. When this device still holds
// the job's source video, the finished dub is rebuilt into that video under
// the hood and cached; anything else plays as the audio it is.
- (void)playDownloadedAudio:(NSURL *)audioURL forJob:(NSString *)jobID {
    NSDictionary *entry = [self sourcesMap][jobID];
    NSString *kind = [entry[@"kind"] isKindOfClass:NSString.class] ? entry[@"kind"] : nil;
    NSString *file = [entry[@"file"] isKindOfClass:NSString.class] ? entry[@"file"] : nil;
    if ([kind isEqualToString:@"video"] && file.length) {
        NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
        NSURL *sourcePath = [[root URLByAppendingPathComponent:@"EZDubbingSources" isDirectory:YES] URLByAppendingPathComponent:file];
        if ([[NSFileManager defaultManager] fileExistsAtPath:sourcePath.path]) {
            self.busy = YES;
            self.messageLabel.text = @"Rebuilding your video with the dubbed audio…";
            [EZDubbingAudioPreparer muxVideoURL:sourcePath withAudioURL:audioURL completion:^(NSURL *outputURL, NSError *muxError) {
                self.busy = NO;
                if (outputURL) {
                    NSURL *outputs = [root URLByAppendingPathComponent:@"EZDubbingOutputs" isDirectory:YES];
                    [[NSFileManager defaultManager] createDirectoryAtURL:outputs withIntermediateDirectories:YES attributes:nil error:nil];
                    NSURL *cached = [outputs URLByAppendingPathComponent:[jobID stringByAppendingPathExtension:@"mp4"]];
                    [[NSFileManager defaultManager] removeItemAtURL:cached error:nil];
                    if ([[NSFileManager defaultManager] moveItemAtURL:outputURL toURL:cached error:nil]) {
                        [self forgetSourceForJob:jobID];
                        [self presentPlayerWithURL:cached isVideo:YES];
                        return;
                    }
                }
                self.messageLabel.text = @"Video rebuild failed — playing the dubbed audio instead.";
                [self presentPlayerWithURL:audioURL isVideo:NO];
            }];
            return;
        }
    }
    [self presentPlayerWithURL:audioURL isVideo:NO];
}

- (void)presentPlayerWithURL:(NSURL *)url isVideo:(BOOL)isVideo {
    EZDubbingPlayerViewController *player = [[EZDubbingPlayerViewController alloc] init];
    player.mediaURL = url;
    player.isVideo = isVideo;
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:player];
    navigation.navigationBar.standardAppearance = [EZTheme navigationBarAppearance];
    navigation.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    navigation.navigationBar.tintColor = [EZTheme goldColor];
    [self presentViewController:navigation animated:YES completion:nil];
}

- (void)dealloc {
    if (_timeObserver) [_player removeTimeObserver:_timeObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}
@end

@interface EZDubbingViewController () <UIDocumentPickerDelegate, UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UILabel *fileLabel;
@property (nonatomic, strong) UILabel *languageLabel;
@property (nonatomic, strong) UILabel *messageLabel;
@property (nonatomic, strong) UIButton *chooseButton;
@property (nonatomic, strong) UIButton *languageButton;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, copy) NSArray<NSDictionary *> *jobs;
@property (nonatomic, strong) NSURL *wavURL;
@property (nonatomic, strong) NSURL *sourceCopyURL;
@property (nonatomic) BOOL sourceIsVideo;
@property (nonatomic, copy) NSString *language;
@property (nonatomic) NSTimeInterval duration;
@property (nonatomic) BOOL busy;
@end

@implementation EZDubbingViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Dubbing V1";
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.jobs = @[];
    self.language = @"es";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(refresh)];

    self.fileLabel = [self label:@"Choose an audio or video file (up to 10 minutes)." size:14];
    self.languageLabel = [self label:@"Target language: Spanish" size:14];
    self.messageLabel = [self label:@"125 coins per minute per language, prorated and rounded up." size:13];
    self.chooseButton = [self button:@"Choose file" action:@selector(chooseFile)];
    self.languageButton = [self button:@"Change language" action:@selector(chooseLanguage)];
    self.startButton = [self button:@"Create dub" action:@selector(startDub)];
    UIStackView *controls = [[UIStackView alloc] initWithArrangedSubviews:@[self.fileLabel, self.chooseButton, self.languageLabel, self.languageButton, self.messageLabel, self.startButton]];
    controls.axis = UILayoutConstraintAxisVertical;
    controls.spacing = 8;
    controls.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:controls];
    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.backgroundColor = UIColor.clearColor;
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.table];
    [NSLayoutConstraint activateConstraints:@[
        [controls.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [controls.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [controls.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [self.table.topAnchor constraintEqualToAnchor:controls.bottomAnchor constant:12],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    [self refresh];
}

- (UILabel *)label:(NSString *)text size:(CGFloat)size {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.numberOfLines = 0;
    label.textColor = [EZTheme primaryTextColor];
    label.font = [UIFont preferredFontForTextStyle:size < 14 ? UIFontTextStyleFootnote : UIFontTextStyleSubheadline];
    return label;
}

- (UIButton *)button:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.tintColor = [EZTheme goldColor];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)setBusy:(BOOL)busy {
    _busy = busy;
    self.chooseButton.enabled = !busy;
    self.languageButton.enabled = !busy;
    self.startButton.enabled = !busy;
    self.navigationItem.rightBarButtonItem.enabled = !busy;
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)alert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSString *)pendingKey {
    NSString *userID = [EZAuthManager shared].userId;
    return userID.length ? [@"EZDubbing.pending." stringByAppendingString:userID] : nil;
}

- (NSDictionary *)pending {
    NSString *key = [self pendingKey];
    id value = key ? [[NSUserDefaults standardUserDefaults] objectForKey:key] : nil;
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

- (void)chooseFile {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio, UTTypeMovie] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *source = urls.firstObject;
    if (!source) return;
    self.busy = YES;
    self.messageLabel.text = @"Preparing audio…";
    [EZDubbingAudioPreparer prepareURL:source completion:^(NSURL *wavURL, NSTimeInterval duration, NSError *error) {
        self.busy = NO;
        if (error || !wavURL) {
            self.messageLabel.text = @"125 coins per minute per language, prorated and rounded up.";
            [self alert:@"Could not prepare audio" message:error.localizedDescription ?: @"Please choose another file."];
            return;
        }
        if (self.wavURL) [[NSFileManager defaultManager] removeItemAtURL:self.wavURL error:nil];
        self.wavURL = wavURL;
        self.duration = duration;
        if (self.sourceCopyURL) { [[NSFileManager defaultManager] removeItemAtURL:self.sourceCopyURL error:nil]; self.sourceCopyURL = nil; self.sourceIsVideo = NO; }
        AVURLAsset *pickedAsset = [AVURLAsset URLAssetWithURL:source options:nil];
        if ([pickedAsset tracksWithMediaType:AVMediaTypeVideo].count > 0) {
            NSURL *appSupport = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
            NSURL *incoming = [appSupport URLByAppendingPathComponent:@"EZDubbingIncoming" isDirectory:YES];
            [[NSFileManager defaultManager] createDirectoryAtURL:incoming withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *extension = source.pathExtension.length ? source.pathExtension : @"mov";
            NSURL *copyURL = [incoming URLByAppendingPathComponent:[@"current" stringByAppendingPathExtension:extension]];
            [[NSFileManager defaultManager] removeItemAtURL:copyURL error:nil];
            if ([[NSFileManager defaultManager] copyItemAtURL:source toURL:copyURL error:nil]) {
                self.sourceCopyURL = copyURL;
                self.sourceIsVideo = YES;
            }
        }
        self.fileLabel.text = [NSString stringWithFormat:@"%@ · %.1f seconds", source.lastPathComponent, duration];
        NSString *estimate = [NSString stringWithFormat:@"Estimated cost: %ld coins per language.", (long)ceil(duration * 125.0 / 60.0)];
        self.messageLabel.text = self.sourceIsVideo ? [estimate stringByAppendingString:@" Video in, video out: the dubbed audio is rebuilt into your video."] : estimate;
    }];
}

- (void)chooseLanguage {
    NSArray *languages = @[@[@"Spanish", @"es"], @[@"English", @"en"], @[@"French", @"fr"], @[@"German", @"de"], @[@"Italian", @"it"], @[@"Portuguese", @"pt"], @[@"Hindi", @"hi"], @[@"Japanese", @"ja"], @[@"Korean", @"ko"], @[@"Chinese", @"zh"], @[@"Arabic", @"ar"], @[@"Russian", @"ru"]];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Target language" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSArray *item in languages) {
        [sheet addAction:[UIAlertAction actionWithTitle:item[0] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            self.language = item[1];
            self.languageLabel.text = [@"Target language: " stringByAppendingString:item[0]];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.languageButton;
    sheet.popoverPresentationController.sourceRect = self.languageButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)startDub {
    if (![self pendingKey]) { [self alert:@"Sign in required" message:@"Sign in before creating a dub."]; return; }
    NSDictionary *pending = [self pending];
    if (pending) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Unconfirmed submission" message:@"A previous upload has not been confirmed. Retry the same job to avoid a duplicate charge." preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Retry same job" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { [self submitPending:pending]; }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    if (!self.wavURL) { [self alert:@"Choose a file" message:@"Choose audio or video to dub first."]; return; }
    NSInteger estimate = (NSInteger)ceil(self.duration * 125.0 / 60.0);
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"Create dub?" message:[NSString stringWithFormat:@"Estimated cost: %ld coins for %@. The server verifies the duration and final charge.", (long)estimate, self.language] preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:@"Create" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *key = [self pendingKey];
        if (!key || [self pending]) { [self alert:@"Unable to start" message:@"Check your account and any unconfirmed submission."]; return; }
        NSString *jobID = NSUUID.UUID.UUIDString.lowercaseString;
        NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
        NSURL *folder = [root URLByAppendingPathComponent:@"EZDubbingPending" isDirectory:YES];
        NSError *error = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} error:&error]) {
            [self alert:@"Could not save submission" message:error.localizedDescription]; return;
        }
        NSURL *saved = [folder URLByAppendingPathComponent:[jobID stringByAppendingPathExtension:@"wav"]];
        if (![[NSFileManager defaultManager] moveItemAtURL:self.wavURL toURL:saved error:&error]) {
            [self alert:@"Could not save submission" message:error.localizedDescription]; return;
        }
        self.wavURL = nil;
        if (self.sourceCopyURL) {
            NSURL *sourcesFolder = [root URLByAppendingPathComponent:@"EZDubbingSources" isDirectory:YES];
            [[NSFileManager defaultManager] createDirectoryAtURL:sourcesFolder withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *sourceName = [jobID stringByAppendingPathExtension:self.sourceCopyURL.pathExtension.length ? self.sourceCopyURL.pathExtension : @"mov"];
            NSURL *sourceDest = [sourcesFolder URLByAppendingPathComponent:sourceName];
            [[NSFileManager defaultManager] removeItemAtURL:sourceDest error:nil];
            if ([[NSFileManager defaultManager] moveItemAtURL:self.sourceCopyURL toURL:sourceDest error:nil]) {
                NSMutableDictionary *map = [[self sourcesMap] mutableCopy] ?: [NSMutableDictionary dictionary];
                map[jobID] = @{@"file": sourceName, @"kind": @"video"};
                [self saveSourcesMap:map];
            }
            self.sourceCopyURL = nil;
            self.sourceIsVideo = NO;
        }
        NSDictionary *entry = @{@"id":jobID, @"language":self.language, @"file":saved.lastPathComponent, @"user": [EZAuthManager shared].userId, @"duration": @(self.duration)};
        [[NSUserDefaults standardUserDefaults] setObject:entry forKey:key];
        self.fileLabel.text = @"Submission saved for recovery.";
        [self submitPending:entry];
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)submitPending:(NSDictionary *)pending {
    NSString *jobID = [pending[@"id"] isKindOfClass:NSString.class] ? pending[@"id"] : nil;
    NSString *language = [pending[@"language"] isKindOfClass:NSString.class] ? pending[@"language"] : nil;
    NSString *file = [pending[@"file"] isKindOfClass:NSString.class] ? pending[@"file"] : nil;
    NSString *user = [pending[@"user"] isKindOfClass:NSString.class] ? pending[@"user"] : nil;
    if (!jobID.length || !language.length || !file.length || ![file isEqualToString:file.lastPathComponent] || ![user isEqualToString:[EZAuthManager shared].userId]) {
        [self alert:@"Recovery unavailable" message:@"The saved submission is invalid or belongs to a different account."]; return;
    }
    NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *wav = [[root URLByAppendingPathComponent:@"EZDubbingPending" isDirectory:YES] URLByAppendingPathComponent:file];
    self.busy = YES;
    self.messageLabel.text = @"Submitting dub…";
    [[EZDubbingService sharedService] startJob:jobID language:language wavURL:wav completion:^(NSDictionary *result, NSError *error) {
        self.busy = NO;
        NSDictionary *job = [result[@"job"] isKindOfClass:NSDictionary.class] ? result[@"job"] : nil;
        // A 402 is returned by the reservation RPC before any debit or provider
        // submission. Release the pending record so the user can add coins or
        // choose another file; retain the prepared WAV for another attempt.
        if (error && [error.domain isEqualToString:@"EZDubbingService"] && error.code == 402 &&
            [user isEqualToString:[EZAuthManager shared].userId]) {
            NSString *key = [@"EZDubbing.pending." stringByAppendingString:user];
            NSDictionary *saved = [[NSUserDefaults standardUserDefaults] objectForKey:key];
            if ([saved[@"id"] isEqualToString:jobID]) {
                [[NSUserDefaults standardUserDefaults] removeObjectForKey:key];
                if (self.wavURL) [[NSFileManager defaultManager] removeItemAtURL:self.wavURL error:nil];
                self.wavURL = wav;
                self.language = language;
                NSNumber *savedDuration = [pending[@"duration"] isKindOfClass:NSNumber.class] ? pending[@"duration"] : nil;
                if (savedDuration) self.duration = savedDuration.doubleValue;
                self.fileLabel.text = @"Prepared audio retained. Add coins and try again.";
            }
            self.messageLabel.text = @"Not enough coins. No coins were charged.";
            [self alert:@"Not enough coins" message:error.localizedDescription];
            return;
        }
        if (error || ![job[@"id"] isEqualToString:jobID]) {
            self.messageLabel.text = @"Submission unconfirmed. Retry the same job before starting another.";
            [self alert:@"Submission not confirmed" message:error.localizedDescription ?: @"Retry the same job to check its status safely."];
            return;
        }
        NSString *key = [@"EZDubbing.pending." stringByAppendingString:user];
        NSDictionary *saved = [[NSUserDefaults standardUserDefaults] objectForKey:key];
        if ([saved[@"id"] isEqualToString:jobID]) {
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:key];
            [[NSFileManager defaultManager] removeItemAtURL:wav error:nil];
        }
        self.messageLabel.text = @"Submission received. Tap a job below to refresh its status.";
        [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {}];
        [self refresh];
    }];
}

- (NSString *)sourcesKey {
    NSString *userID = [EZAuthManager shared].userId;
    return userID.length ? [@"EZDubbing.sources." stringByAppendingString:userID] : nil;
}

- (NSDictionary *)sourcesMap {
    NSString *key = [self sourcesKey];
    id value = key ? [[NSUserDefaults standardUserDefaults] objectForKey:key] : nil;
    return [value isKindOfClass:NSDictionary.class] ? value : @{};
}

- (void)saveSourcesMap:(NSDictionary *)map {
    NSString *key = [self sourcesKey];
    if (key) [[NSUserDefaults standardUserDefaults] setObject:map forKey:key];
}

// Drops a job's retained source video (after its rebuild is cached, or when
// the job failed and will never need it).
- (void)forgetSourceForJob:(NSString *)jobID {
    NSMutableDictionary *map = [[self sourcesMap] mutableCopy];
    NSDictionary *entry = [map[jobID] isKindOfClass:NSDictionary.class] ? map[jobID] : nil;
    NSString *file = [entry[@"file"] isKindOfClass:NSString.class] ? entry[@"file"] : nil;
    if (file.length) {
        NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
        NSURL *path = [[root URLByAppendingPathComponent:@"EZDubbingSources" isDirectory:YES] URLByAppendingPathComponent:file];
        [[NSFileManager defaultManager] removeItemAtURL:path error:nil];
    }
    [map removeObjectForKey:jobID];
    [self saveSourcesMap:map];
}

- (void)refresh {
    if (![EZAuthManager shared].isLoggedIn) { self.jobs = @[]; [self.table reloadData]; return; }
    NSString *user = [EZAuthManager shared].userId;
    [[EZDubbingService sharedService] fetchLibrary:^(NSArray<NSDictionary *> *jobs, NSError *error) {
        if (![user isEqualToString:[EZAuthManager shared].userId]) return;
        if (error) { self.messageLabel.text = error.localizedDescription; return; }
        self.jobs = jobs ?: @[];
        [self.table reloadData];
    }];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return self.jobs.count; }
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section { return @"Dubbing library — tap to refresh or play"; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"dub"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"dub"];
    NSDictionary *job = self.jobs[(NSUInteger)indexPath.row];
    NSString *language = [job[@"target_language"] isKindOfClass:NSString.class] ? job[@"target_language"] : @"?";
    NSString *status = [job[@"status"] isKindOfClass:NSString.class] ? job[@"status"] : @"unknown";
    cell.textLabel.text = [NSString stringWithFormat:@"%@ · %@", language.uppercaseString, status];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ coins · %@", job[@"coins_reserved"] ?: @0, job[@"created_at"] ?: @""];
    cell.backgroundColor = UIColor.clearColor;
    cell.textLabel.textColor = [EZTheme primaryTextColor];
    cell.detailTextLabel.textColor = [EZTheme secondaryTextColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.busy) return;
    NSDictionary *job = self.jobs[(NSUInteger)indexPath.row];
    NSString *jobID = [job[@"id"] isKindOfClass:NSString.class] ? job[@"id"] : nil;
    if (!jobID.length) return;
    self.busy = YES;
    [[EZDubbingService sharedService] fetchStatus:jobID completion:^(NSDictionary *updated, NSError *error) {
        self.busy = NO;
        if (error) { [self alert:@"Could not refresh" message:error.localizedDescription]; return; }
        [self refresh];
        [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {}];
        NSString *status = [updated[@"status"] isKindOfClass:NSString.class] ? updated[@"status"] : @"unknown";
        if ([status isEqualToString:@"complete"]) { [self playJob:jobID]; return; }
        if ([status isEqualToString:@"failed"]) [self forgetSourceForJob:jobID];
        NSString *detail = [updated[@"error_text"] isKindOfClass:NSString.class] ? updated[@"error_text"] : nil;
        [self alert:@"Dubbing status" message:detail.length ? detail : [NSString stringWithFormat:@"Status: %@. Tap again later to check progress.", status]];
    }];
}

- (void)shareJob:(NSString *)jobID {
    self.busy = YES;
    [[EZDubbingService sharedService] fetchDownloadURL:jobID completion:^(NSURL *url, NSError *error) {
        if (error || !url) { self.busy = NO; [self alert:@"Download unavailable" message:error.localizedDescription ?: @"Please try again."]; return; }
        [[[NSURLSession sharedSession] downloadTaskWithURL:url completionHandler:^(NSURL *temporary, NSURLResponse *response, NSError *downloadError) {
            NSURL *destination = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"dub-%@.flac", jobID]]];
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSError *copyError = downloadError;
            if (!copyError && status >= 200 && status < 300 && temporary) {
                [[NSFileManager defaultManager] removeItemAtURL:destination error:nil];
                if (![[NSFileManager defaultManager] copyItemAtURL:temporary toURL:destination error:&copyError] && !copyError) copyError = [NSError errorWithDomain:@"EZDubbing" code:1 userInfo:nil];
            } else if (!copyError) copyError = [NSError errorWithDomain:@"EZDubbing" code:status userInfo:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.busy = NO;
                if (copyError) { [self alert:@"Download failed" message:copyError.localizedDescription ?: @"Please try again."]; return; }
                UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[destination] applicationActivities:nil];
                share.popoverPresentationController.sourceView = self.view;
                share.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
                share.completionWithItemsHandler = ^(UIActivityType type, BOOL completed, NSArray *items, NSError *activityError) { [[NSFileManager defaultManager] removeItemAtURL:destination error:nil]; };
                [self presentViewController:share animated:YES completion:nil];
            });
        }] resume];
    }];
}

- (void)dealloc {
    if (_wavURL) [[NSFileManager defaultManager] removeItemAtURL:_wavURL error:nil];
    if (_sourceCopyURL) [[NSFileManager defaultManager] removeItemAtURL:_sourceCopyURL error:nil];
}
@end
