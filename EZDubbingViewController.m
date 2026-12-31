#import "EZDubbingViewController.h"
#import "EZDubbingAudioPreparer.h"
#import "EZDubbingService.h"
#import "EZAuthManager.h"
#import "EZEntitlementManager.h"
#import "EZRewardsManager.h"
#import "EZTheme.h"
#import "EZPhotoGalleryViewController.h"
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>


static NSString *EZDubbingFormatTime(NSTimeInterval seconds) {
    if (!isfinite(seconds) || seconds < 0) seconds = 0;
    NSInteger total = (NSInteger)llround(seconds);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}


// Dub playback owns its AVPlayers outside the shared player, so it must
// claim a non-mixable Playback session itself: the default/Ambient
// category respects the silent switch and leaves the video silent even
// though the exported file has audio. Same claim the gallery video
// player makes before presenting.
static void EZDubbingActivatePlaybackSession(void) {
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
}

// Exporting a dub is a paid feature: any purchase, or an active
// subscription, unlocks it. Preview and generation are not gated here —
// this wraps only the share/export actions. The server enforces the same
// rule on its signed-url action (402 export_requires_purchase).
static void EZDubbingRequireExportAccess(UIViewController *presenter,
                                         void (^proceed)(void)) {
    [[EZEntitlementManager shared]
        requirePurchaseGate:EZPurchaseGateRequirementEverPurchasedOrActiveSubscription
                  presenter:presenter
                      title:NSLocalizedString(@"EZPurchaseGate.Title", nil)
                    message:NSLocalizedString(@"EZPurchaseGate.DubbingExportMessage", nil)
               primaryTitle:nil
                featureName:NSLocalizedString(@"EZDubbing.Dubbing", nil)
                    proceed:proceed];
}

static void EZDubbingPresentExportPaywall(UIViewController *presenter) {
    [[EZEntitlementManager shared]
        presentPurchaseGatePaywallFromPresenter:presenter
                                          title:NSLocalizedString(@"EZPurchaseGate.Title", nil)
                                        message:NSLocalizedString(@"EZPurchaseGate.DubbingExportMessage", nil)
                                   primaryTitle:nil
                                    featureName:NSLocalizedString(@"EZDubbing.Dubbing", nil)];
}

// Inline player for a finished dub: a real player screen (AVPlayer with
// play/pause, scrubbing and a share action), never Quick Look. Video dubs
// show their picture through the player layer; audio dubs show a plain
// backdrop with the same controls.
@interface EZDubbingPlayerViewController : UIViewController
@property (nonatomic, strong) NSURL *mediaURL;
@property (nonatomic) BOOL isVideo;
- (void)shareMediaNow;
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
    self.title = self.isVideo ? NSLocalizedString(@"EZDubbing.DubbedVideo", nil) : NSLocalizedString(@"EZDubbing.DubbedAudio", nil);
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(closePlayer)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction target:self action:@selector(shareMedia)];

    EZDubbingActivatePlaybackSession();
    _player = [AVPlayer playerWithURL:self.mediaURL];
    _player.muted = NO;
    _player.volume = 1.0;
    if (self.isVideo) {
        _playerLayer = [AVPlayerLayer playerLayerWithPlayer:_player];
        _playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        _playerLayer.backgroundColor = UIColor.blackColor.CGColor;
        [self.view.layer addSublayer:_playerLayer];
    } else {
        UILabel *backdrop = [[UILabel alloc] init];
        backdrop.text = NSLocalizedString(@"EZDubbing.DubbedAudio", nil);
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
        EZDubbingActivatePlaybackSession();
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
    __weak typeof(self) weakSelf = self;
    EZDubbingRequireExportAccess(self, ^{
        [weakSelf shareMediaNow];
    });
}

- (void)shareMediaNow {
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


// Human language name for a target code ("en" -> "English"), in the
// user's language. Codes are never shown raw.
static NSString *EZDubbingLanguageName(NSString *code) {
    if (!code.length) return @"";
    NSString *name = [[NSLocale currentLocale] displayNameForKey:NSLocaleLanguageCode value:code];
    return name.length ? name.capitalizedString : code.uppercaseString;
}

static NSString *EZDubbingStatusName(NSString *status) {
    if ([status isEqualToString:@"complete"]) return NSLocalizedString(@"EZDubbing.StatusComplete", nil);
    if ([status isEqualToString:@"failed"]) return NSLocalizedString(@"EZDubbing.StatusFailed", nil);
    return NSLocalizedString(@"EZDubbing.StatusProcessing", nil);
}

// "Today, 4:01 PM" / "Yesterday, 4:01 PM" / "Dec 10, 4:01 PM" in the
// user's local time zone. Raw ISO timestamps are never displayed.
static NSString *EZDubbingFriendlyDate(NSString *iso) {
    if (!iso.length) return @"";
    static NSISO8601DateFormatter *withFraction, *plain;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        withFraction = [NSISO8601DateFormatter new];
        withFraction.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
        plain = [NSISO8601DateFormatter new];
        plain.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    });
    NSDate *date = [withFraction dateFromString:iso] ?: [plain dateFromString:iso];
    if (!date) return @"";
    NSDateFormatter *time = [NSDateFormatter new];
    time.locale = [NSLocale currentLocale];
    time.timeZone = [NSTimeZone localTimeZone];
    time.dateStyle = NSDateFormatterNoStyle;
    time.timeStyle = NSDateFormatterShortStyle;
    NSString *clock = [time stringFromDate:date];
    NSCalendar *calendar = [NSCalendar currentCalendar];
    if ([calendar isDateInToday:date])
        return [NSString stringWithFormat:NSLocalizedString(@"EZDubbing.TodayAt", nil), clock];
    if ([calendar isDateInYesterday:date])
        return [NSString stringWithFormat:NSLocalizedString(@"EZDubbing.YesterdayAt", nil), clock];
    NSDateFormatter *day = [NSDateFormatter new];
    day.locale = [NSLocale currentLocale];
    day.timeZone = [NSTimeZone localTimeZone];
    day.dateFormat = [NSDateFormatter dateFormatFromTemplate:@"MMMd" options:0 locale:[NSLocale currentLocale]];
    return [NSString stringWithFormat:@"%@, %@", [day stringFromDate:date], clock];
}

// One side of the comparison: title, picture (video) or icon (audio),
// play/pause, scrubber, time. Original and dubbed each get one.
@interface EZDubbingPaneView : UIView
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic) BOOL isVideo;
@property (nonatomic, copy) void (^onEnded)(void);
@property (nonatomic, copy) void (^onVideoTap)(EZDubbingPaneView *pane);
- (instancetype)initWithTitle:(NSString *)title url:(NSURL *)url isVideo:(BOOL)isVideo;
- (void)playFromStart;
- (void)pause;
- (BOOL)isPlaying;
- (void)refreshPlayIcon;
@end

@implementation EZDubbingPaneView {
    UIView *_stage;
    AVPlayerLayer *_layer;
    UIButton *_playButton;
    UISlider *_slider;
    UILabel *_timeLabel;
    id _observer;
    BOOL _scrubbing;
}

- (instancetype)initWithTitle:(NSString *)title url:(NSURL *)url isVideo:(BOOL)isVideo {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    _isVideo = isVideo;
    self.backgroundColor = [EZTheme cardColor];
    self.layer.cornerRadius = 16;
    self.clipsToBounds = YES;
    UILabel *heading = [[UILabel alloc] init];
    heading.text = title;
    heading.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    heading.textColor = [EZTheme primaryTextColor];
    heading.textAlignment = NSTextAlignmentCenter;
    heading.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:heading];
    UIView *stage = [[UIView alloc] init];
    _stage = stage;
    stage.backgroundColor = UIColor.blackColor;
    stage.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:stage];
    _player = [AVPlayer playerWithURL:url];
    _player.muted = NO;
    _player.volume = 1.0;
    if (isVideo) {
        _layer = [AVPlayerLayer playerLayerWithPlayer:_player];
        _layer.videoGravity = AVLayerVideoGravityResizeAspect;
        [stage.layer addSublayer:_layer];
        // Side-by-side panes are too narrow to actually watch: tapping
        // the picture opens that video full-width and plays it there.
        stage.userInteractionEnabled = YES;
        [stage addGestureRecognizer:[[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(videoTapped)]];
        UIImageView *expand = [[UIImageView alloc]
            initWithImage:[UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right"]];
        expand.tintColor = UIColor.whiteColor;
        expand.alpha = 0.85;
        expand.translatesAutoresizingMaskIntoConstraints = NO;
        [stage addSubview:expand];
        [NSLayoutConstraint activateConstraints:@[
            [expand.topAnchor constraintEqualToAnchor:stage.topAnchor constant:8],
            [expand.trailingAnchor constraintEqualToAnchor:stage.trailingAnchor constant:-8],
            [expand.widthAnchor constraintEqualToConstant:18],
            [expand.heightAnchor constraintEqualToConstant:18],
        ]];
    } else {
        UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"waveform"]];
        icon.tintColor = [EZTheme goldColor];
        icon.contentMode = UIViewContentModeScaleAspectFit;
        icon.translatesAutoresizingMaskIntoConstraints = NO;
        [stage addSubview:icon];
        [NSLayoutConstraint activateConstraints:@[
            [icon.centerXAnchor constraintEqualToAnchor:stage.centerXAnchor],
            [icon.centerYAnchor constraintEqualToAnchor:stage.centerYAnchor],
            [icon.widthAnchor constraintEqualToConstant:56],
            [icon.heightAnchor constraintEqualToConstant:56],
        ]];
    }
    _playButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _playButton.tintColor = [EZTheme goldColor];
    [_playButton setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
    [_playButton addTarget:self action:@selector(togglePlay) forControlEvents:UIControlEventTouchUpInside];
    _playButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_playButton];
    _slider = [[UISlider alloc] init];
    _slider.tintColor = [EZTheme goldColor];
    _slider.translatesAutoresizingMaskIntoConstraints = NO;
    [_slider addTarget:self action:@selector(scrubBegan) forControlEvents:UIControlEventTouchDown];
    [_slider addTarget:self action:@selector(scrubEnded) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self addSubview:_slider];
    _timeLabel = [[UILabel alloc] init];
    _timeLabel.text = @"0:00 / 0:00";
    _timeLabel.textColor = [EZTheme secondaryTextColor];
    _timeLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _timeLabel.textAlignment = NSTextAlignmentCenter;
    _timeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_timeLabel];
    [NSLayoutConstraint activateConstraints:@[
        [heading.topAnchor constraintEqualToAnchor:self.topAnchor constant:10],
        [heading.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:8],
        [heading.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-8],
        [stage.topAnchor constraintEqualToAnchor:heading.bottomAnchor constant:8],
        [stage.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:8],
        [stage.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-8],
        [stage.heightAnchor constraintGreaterThanOrEqualToConstant:90],
        [_playButton.topAnchor constraintEqualToAnchor:stage.bottomAnchor constant:6],
        [_playButton.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:10],
        [_playButton.widthAnchor constraintEqualToConstant:40],
        [_playButton.heightAnchor constraintEqualToConstant:40],
        [_slider.centerYAnchor constraintEqualToAnchor:_playButton.centerYAnchor],
        [_slider.leadingAnchor constraintEqualToAnchor:_playButton.trailingAnchor constant:8],
        [_slider.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12],
        [_timeLabel.topAnchor constraintEqualToAnchor:_playButton.bottomAnchor constant:2],
        [_timeLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:8],
        [_timeLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-8],
        [_timeLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-8],
    ]];
    __weak typeof(self) weakSelf = self;
    _observer = [_player addPeriodicTimeObserverForInterval:CMTimeMake(1, 4) queue:dispatch_get_main_queue() usingBlock:^(CMTime time) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_scrubbing) return;
        NSTimeInterval duration = CMTimeGetSeconds(strongSelf->_player.currentItem.duration);
        NSTimeInterval current = CMTimeGetSeconds(time);
        if (isfinite(duration) && duration > 0) {
            strongSelf->_slider.maximumValue = (float)duration;
            strongSelf->_slider.value = (float)current;
        }
        strongSelf->_timeLabel.text = [NSString stringWithFormat:@"%@ / %@", EZDubbingFormatTime(current), EZDubbingFormatTime(duration)];
        [strongSelf refreshPlayIcon];
    }];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(didEnd) name:AVPlayerItemDidPlayToEndTimeNotification object:_player.currentItem];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (_layer) _layer.frame = _stage.bounds;
}

- (void)refreshPlayIcon {
    [_playButton setImage:[UIImage systemImageNamed:_player.rate > 0 ? @"pause.fill" : @"play.fill"] forState:UIControlStateNormal];
}

- (void)videoTapped {
    if (self.onVideoTap) self.onVideoTap(self);
}

- (void)togglePlay {
    if (_player.rate > 0) [_player pause];
    else { EZDubbingActivatePlaybackSession(); [_player play]; }
    [self refreshPlayIcon];
}

- (void)playFromStart {
    EZDubbingActivatePlaybackSession();
    [_player seekToTime:kCMTimeZero];
    [_player play];
    [self refreshPlayIcon];
}

- (void)pause {
    [_player pause];
    [self refreshPlayIcon];
}

- (void)scrubBegan { _scrubbing = YES; }

- (void)scrubEnded {
    _scrubbing = NO;
    [_player seekToTime:CMTimeMakeWithSeconds(_slider.value, 600)];
}

- (void)didEnd {
    [_player seekToTime:kCMTimeZero];
    [self refreshPlayIcon];
    if (self.onEnded) self.onEnded();
}

- (BOOL)isPlaying { return _player.rate > 0; }

- (void)dealloc {
    if (_observer) [_player removeTimeObserver:_observer];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}
@end


// Styled export choice: dubbed, original, or both. No system action
// sheet anywhere in the app — this is a small card of pill buttons in
// the app's own design language.
@interface EZDubbingExportSheetViewController : UIViewController
@property (nonatomic) BOOL hasOriginal;
@property (nonatomic, copy) void (^onChoice)(NSInteger choice); // 0 dubbed, 1 original, 2 both
@end

@implementation EZDubbingExportSheetViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.title = NSLocalizedString(@"EZDubbing.Export", nil);
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:NSLocalizedString(@"EZDubbing.Cancel", nil)
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(cancelExport)];
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    [stack addArrangedSubview:[self exportButtonWithTitle:
        NSLocalizedString(@"EZDubbing.ExportDubbed", nil) tag:0 primary:YES]];
    if (self.hasOriginal) {
        [stack addArrangedSubview:[self exportButtonWithTitle:
            NSLocalizedString(@"EZDubbing.ExportOriginal", nil) tag:1 primary:NO]];
        [stack addArrangedSubview:[self exportButtonWithTitle:
            NSLocalizedString(@"EZDubbing.ExportBoth", nil) tag:2 primary:NO]];
    }
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:24],
        [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
    ]];
}

- (UIButton *)exportButtonWithTitle:(NSString *)title
                                tag:(NSInteger)tag
                            primary:(BOOL)primary {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.tag = tag;
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    button.layer.cornerRadius = 28;
    button.clipsToBounds = YES;
    if (primary) {
        [button setBackgroundImage:[EZTheme primaryGradientImage]
                          forState:UIControlStateNormal];
        [button setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    } else {
        button.layer.borderWidth = 1.5;
        button.layer.borderColor = [EZTheme goldColor].CGColor;
        [button setTitleColor:[EZTheme primaryTextColor]
                     forState:UIControlStateNormal];
    }
    [button addTarget:self
               action:@selector(exportChosen:)
     forControlEvents:UIControlEventTouchUpInside];
    [button.heightAnchor constraintEqualToConstant:56].active = YES;
    return button;
}

- (void)exportChosen:(UIButton *)sender {
    NSInteger choice = sender.tag;
    void (^callback)(NSInteger) = self.onChoice;
    [self dismissViewControllerAnimated:YES completion:^{
        if (callback) callback(choice);
    }];
}

- (void)cancelExport {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

// Original vs dubbed, compared directly: videos side by side, audio
// stacked original-above-dubbed. Play Both starts them together.
@interface EZDubbingCompareViewController : UIViewController
@property (nonatomic, strong) NSURL *originalURL;
@property (nonatomic, strong) NSURL *dubbedURL;
@property (nonatomic) BOOL originalIsVideo;
@property (nonatomic) BOOL dubbedIsVideo;
@property (nonatomic, copy) NSString *heading;
- (void)shareDubbedNow;
@end

@implementation EZDubbingCompareViewController {
    EZDubbingPaneView *_originalPane;
    EZDubbingPaneView *_dubbedPane;
    UIButton *_bothButton;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.title = self.heading;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(closeCompare)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction target:self action:@selector(shareDubbed)];

    _dubbedPane = [[EZDubbingPaneView alloc] initWithTitle:NSLocalizedString(@"EZDubbing.Dubbed", nil) url:self.dubbedURL isVideo:self.dubbedIsVideo];
    _dubbedPane.translatesAutoresizingMaskIntoConstraints = NO;
    NSMutableArray<UIView *> *panes = [NSMutableArray array];
    if (self.originalURL) {
        _originalPane = [[EZDubbingPaneView alloc] initWithTitle:NSLocalizedString(@"EZDubbing.Original", nil) url:self.originalURL isVideo:self.originalIsVideo];
        _originalPane.translatesAutoresizingMaskIntoConstraints = NO;
        [panes addObject:_originalPane];
    }
    [panes addObject:_dubbedPane];
    BOOL sideBySide = self.originalURL && self.originalIsVideo && self.dubbedIsVideo;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:panes];
    stack.axis = sideBySide ? UILayoutConstraintAxisHorizontal : UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.distribution = UIStackViewDistributionFillEqually;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];

    UILabel *note = nil;
    if (!self.originalURL) {
        note = [[UILabel alloc] init];
        note.text = NSLocalizedString(@"EZDubbing.OriginalNotOnDevice", nil);
        note.numberOfLines = 0;
        note.textAlignment = NSTextAlignmentCenter;
        note.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        note.textColor = [EZTheme secondaryTextColor];
        note.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:note];
    }
    _bothButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_bothButton setTitle:NSLocalizedString(@"EZDubbing.PlayBoth", nil) forState:UIControlStateNormal];
    _bothButton.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    _bothButton.layer.cornerRadius = 28;
    _bothButton.clipsToBounds = YES;
    [_bothButton setBackgroundImage:[EZTheme primaryGradientImage] forState:UIControlStateNormal];
    [_bothButton setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    [_bothButton addTarget:self action:@selector(toggleBoth) forControlEvents:UIControlEventTouchUpInside];
    _bothButton.hidden = !self.originalURL;
    __weak typeof(self) weakCompare = self;
    void (^paneEnded)(void) = ^{
        __strong typeof(weakCompare) compare = weakCompare;
        if (compare && !compare->_originalPane.isPlaying && !compare->_dubbedPane.isPlaying)
            [compare->_bothButton setTitle:NSLocalizedString(@"EZDubbing.PlayBoth", nil) forState:UIControlStateNormal];
    };
    _originalPane.onEnded = paneEnded;
    _dubbedPane.onEnded = paneEnded;
    void (^videoTap)(EZDubbingPaneView *) = ^(EZDubbingPaneView *pane) {
        __strong typeof(weakCompare) compare = weakCompare;
        if (compare) [compare playPaneFullWidth:pane];
    };
    _originalPane.onVideoTap = videoTap;
    _dubbedPane.onVideoTap = videoTap;
    _bothButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_bothButton];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
        [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [_bothButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [_bothButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [_bothButton.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],
        [_bothButton.heightAnchor constraintEqualToConstant:56],
    ]];
    if (note) {
        [NSLayoutConstraint activateConstraints:@[
            [note.topAnchor constraintEqualToAnchor:stack.bottomAnchor constant:10],
            [note.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
            [note.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        ]];
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:note.topAnchor constant:-4].active = YES;
    } else {
        [stack.bottomAnchor constraintEqualToAnchor:_bothButton.topAnchor constant:-12].active = YES;
    }
}

// Tapping a video pane plays that one full-width. The fullscreen
// player shares the pane's AVPlayer, so it picks up at the exact
// position the pane was at and the pane resumes from wherever the
// fullscreen player left off. The other side pauses — two soundtracks
// at once helps nobody.
- (void)playPaneFullWidth:(EZDubbingPaneView *)pane {
    if (self.presentedViewController) return;
    EZDubbingPaneView *other = (pane == _originalPane) ? _dubbedPane : _originalPane;
    [other pause];
    // This pane keeps playing (fullscreen, then back here), so the
    // button must offer Pause, not Play Both.
    [_bothButton setTitle:NSLocalizedString(@"EZDubbing.PauseBoth", nil)
                  forState:UIControlStateNormal];
    EZDubbingActivatePlaybackSession();
    AVPlayerViewController *fullscreen = [[AVPlayerViewController alloc] init];
    fullscreen.player = pane.player;
    fullscreen.videoGravity = AVLayerVideoGravityResizeAspect;
    [self presentViewController:fullscreen animated:YES completion:^{
        [pane.player play];
        [pane refreshPlayIcon];
    }];
}

- (void)toggleBoth {
    // Derive from the players, not a remembered bool: panes also end on
    // their own and can be paused individually, and a stale bool made
    // Play Both appear broken for one tap after either happened.
    if (_originalPane.isPlaying || _dubbedPane.isPlaying) {
        [_originalPane pause];
        [_dubbedPane pause];
        [_bothButton setTitle:NSLocalizedString(@"EZDubbing.PlayBoth", nil) forState:UIControlStateNormal];
    } else {
        [_originalPane playFromStart];
        [_dubbedPane playFromStart];
        [_bothButton setTitle:NSLocalizedString(@"EZDubbing.PauseBoth", nil) forState:UIControlStateNormal];
    }
}

- (void)shareDubbed {
    __weak typeof(self) weakSelf = self;
    EZDubbingRequireExportAccess(self, ^{
        [weakSelf shareDubbedNow];
    });
}

- (void)shareDubbedNow {
    EZDubbingExportSheetViewController *sheet =
        [[EZDubbingExportSheetViewController alloc] init];
    sheet.hasOriginal = self.originalURL != nil;
    __weak typeof(self) weakSelf = self;
    sheet.onChoice = ^(NSInteger choice) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        NSMutableArray<NSArray *> *wanted = [NSMutableArray array];
        if (choice == 0 || choice == 2) {
            [wanted addObject:@[self.dubbedURL, NSLocalizedString(
                self.dubbedIsVideo ? @"EZDubbing.DubbedVideoFile"
                                   : @"EZDubbing.DubbedAudioFile", nil)]];
        }
        if ((choice == 1 || choice == 2) && self.originalURL) {
            [wanted addObject:@[self.originalURL, NSLocalizedString(
                self.originalIsVideo ? @"EZDubbing.OriginalVideoFile"
                                     : @"EZDubbing.OriginalAudioFile", nil)]];
        }
        if (!wanted.count) return;
        // Renaming for the share sheet can mean copying two videos;
        // never do that on the main thread.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSMutableArray<NSURL *> *items = [NSMutableArray array];
            for (NSArray *pair in wanted) {
                [items addObject:[self exportCopyOfURL:pair[0] namedStem:pair[1]]];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                UIActivityViewController *share = [[UIActivityViewController alloc]
                    initWithActivityItems:items applicationActivities:nil];
                share.popoverPresentationController.sourceView = self.view;
                share.popoverPresentationController.sourceRect =
                    CGRectMake(CGRectGetMidX(self.view.bounds),
                               CGRectGetMidY(self.view.bounds), 1, 1);
                [self presentViewController:share animated:YES completion:nil];
            });
        });
    };
    UINavigationController *navigation =
        [[UINavigationController alloc] initWithRootViewController:sheet];
    navigation.navigationBar.standardAppearance = [EZTheme navigationBarAppearance];
    navigation.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    navigation.navigationBar.tintColor = [EZTheme goldColor];
    navigation.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:navigation animated:YES completion:nil];
}

/// A copy under a human name for the share sheet — on disk these files
/// are job-id names nobody should have to read. Falls back to the
/// original URL when the copy fails.
- (NSURL *)exportCopyOfURL:(NSURL *)url namedStem:(NSString *)stem {
    NSString *ext = url.pathExtension;
    NSString *name = ext.length ? [stem stringByAppendingPathExtension:ext] : stem;
    NSURL *destination = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
        URLByAppendingPathComponent:name];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtURL:destination error:nil];
    // A hard link renames instantly without duplicating the bytes;
    // fall back to a real copy when linking is not possible.
    if ([fm linkItemAtURL:url toURL:destination error:nil]) return destination;
    return [fm copyItemAtURL:url toURL:destination error:nil]
        ? destination : url;
}

- (void)closeCompare {
    [_originalPane pause];
    [_dubbedPane pause];
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

// Source picker behind the single Choose File pill, laid out like the
// chat Attach sheet: one inset-grouped list, icon + title + subtitle +
// chevron per row. The Create tab itself stays three giant pills;
// every source lives in here instead of littering Step 1.
@interface EZDubbingSourcePickerViewController : UITableViewController
@property (nonatomic, copy, nullable) void (^onSelect)(NSInteger row);
@end

@implementation EZDubbingSourcePickerViewController

+ (NSArray<NSDictionary *> *)rows {
    return @[
        @{ @"title": NSLocalizedString(@"EZDubbing.ChooseFile", nil),
           @"subtitle": NSLocalizedString(@"EZDubbing.SourceFilesDetail", nil),
           @"icon": @"folder" },
        @{ @"title": NSLocalizedString(@"EZDubbing.CameraRoll", nil),
           @"subtitle": NSLocalizedString(@"EZDubbing.SourceCameraRollDetail", nil),
           @"icon": @"photo.stack" },
        @{ @"title": NSLocalizedString(@"EZNav.PhotoGallery", nil),
           @"subtitle": NSLocalizedString(@"EZDubbing.SourceGalleryDetail", nil),
           @"icon": @"square.grid.2x2" },
        @{ @"title": NSLocalizedString(@"EZDubbing.History", nil),
           @"subtitle": NSLocalizedString(@"EZDubbing.SourceHistoryDetail", nil),
           @"icon": @"clock.arrow.circlepath" },
        @{ @"title": NSLocalizedString(@"EZDubbing.RecordVideo", nil),
           @"subtitle": NSLocalizedString(@"EZDubbing.SourceRecordDetail", nil),
           @"icon": @"video" },
    ];
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZDubbing.ChooseSource", nil);
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.tableView.backgroundColor = [EZTheme chatBackgroundColor];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                             target:self action:@selector(dismissPicker)];
}

- (void)dismissPicker {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)[EZDubbingSourcePickerViewController rows].count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"DubSourceCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"DubSourceCell"];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    NSDictionary *row = [EZDubbingSourcePickerViewController rows][(NSUInteger)indexPath.row];
    cell.backgroundColor = [EZTheme cardColor];
    cell.textLabel.text = row[@"title"];
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    cell.textLabel.textColor = [EZTheme primaryTextColor];
    cell.detailTextLabel.text = row[@"subtitle"];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:13];
    cell.detailTextLabel.textColor = [EZTheme secondaryTextColor];
    cell.imageView.image = [UIImage systemImageNamed:row[@"icon"]];
    cell.imageView.tintColor = [EZTheme goldColor];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    void (^onSelect)(NSInteger) = self.onSelect;
    NSInteger row = indexPath.row;
    [self dismissViewControllerAnimated:YES completion:^{
        if (onSelect) onSelect(row);
    }];
}

@end

@interface EZDubbingViewController () <UIDocumentPickerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate, PHPickerViewControllerDelegate, UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UILabel *fileLabel;
@property (nonatomic, strong) UILabel *messageLabel;
@property (nonatomic, strong) UIButton *chooseButton;
@property (nonatomic, strong) UITableView *historyPickerTable;
@property (nonatomic, copy) NSArray<NSDictionary *> *historyEntries;
@property (nonatomic, copy) NSString *sourceFileName;
// YES after the already-dubbed warning has been shown for the current
// file+language: the next Create tap is the confirmation. Reset when
// the file or language changes.
@property (nonatomic) BOOL duplicateDubConfirmed;
@property (nonatomic) BOOL submitting;
@property (nonatomic, strong) UIActivityIndicatorView *activityIndicator;
@property (nonatomic, strong) UIView *activityContainer;
@property (nonatomic, strong) UIButton *languageButton;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UISwitch *removeWatermarkSwitch;
// Per-item watermark choice for the dub being created. Reset for
// every item; never persisted as a global preference.
@property (nonatomic) BOOL removeWatermark;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UISegmentedControl *tabControl;
@property (nonatomic, strong) UIView *createStack;
@property (nonatomic, strong) UIScrollView *createScrollView;
@property (nonatomic, copy) NSArray<NSDictionary *> *jobs;
@property (nonatomic, strong) NSURL *wavURL;
@property (nonatomic, strong) NSURL *sourceCopyURL;
@property (nonatomic) BOOL sourceIsVideo;
// YES while a picked video is still being copied in the background —
// Create must wait for it, or the dub goes out audio-only.
@property (nonatomic) BOOL videoCopyPending;
@property (nonatomic, copy) NSString *language;
@property (nonatomic) NSTimeInterval duration;
@property (nonatomic) BOOL busy;
@property (nonatomic, strong) NSCache<NSString *, UIImage *> *thumbCache;
@property (nonatomic, strong) NSMutableSet<NSString *> *thumbPending;
@end

@implementation EZDubbingViewController

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)supportedLanguages {
    return @[
        @{ @"nameKey": @"EZDubbing.Spanish", @"code": @"es" },
        @{ @"nameKey": @"EZDubbing.English", @"code": @"en" },
        @{ @"nameKey": @"EZDubbing.French", @"code": @"fr" },
        @{ @"nameKey": @"EZDubbing.German", @"code": @"de" },
        @{ @"nameKey": @"EZDubbing.Italian", @"code": @"it" },
        @{ @"nameKey": @"EZDubbing.Portuguese", @"code": @"pt" },
        @{ @"nameKey": @"EZDubbing.Hindi", @"code": @"hi" },
        @{ @"nameKey": @"EZDubbing.Japanese", @"code": @"ja" },
        @{ @"nameKey": @"EZDubbing.Korean", @"code": @"ko" },
        @{ @"nameKey": @"EZDubbing.Chinese", @"code": @"zh" },
        @{ @"nameKey": @"EZDubbing.Arabic", @"code": @"ar" },
        @{ @"nameKey": @"EZDubbing.Russian", @"code": @"ru" },
    ];
}

- (NSString *)nameKeyForLanguageCode:(NSString *)code {
    for (NSDictionary *item in [EZDubbingViewController supportedLanguages]) {
        if ([item[@"code"] isEqualToString:code]) return item[@"nameKey"];
    }
    return nil;
}

- (void)setPreselectedLanguageCode:(NSString *)code {
    _preselectedLanguageCode = [code copy];
    // Only a supported code prepopulates; anything else leaves the
    // current selection alone.
    if (![self nameKeyForLanguageCode:code]) return;
    self.language = code;
    // Remember the onboarding pick: if they don't dub right now, the
    // next visit still opens on the language they chose.
    [[NSUserDefaults standardUserDefaults] setObject:code
                                              forKey:@"EZDubbingLanguageCode"];
    if (self.languageButton) {
        [self.languageButton setTitle:NSLocalizedString([self nameKeyForLanguageCode:code], nil)
                             forState:UIControlStateNormal];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZDubbing.Dubbing", nil);
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.jobs = @[];
    // A language picked in onboarding arrives preselected, so the
    // screen is ready to record or upload; otherwise the last language
    // they picked here, otherwise Spanish.
    id savedLanguage = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"EZDubbingLanguageCode"];
    NSString *savedCode = [savedLanguage isKindOfClass:[NSString class]]
        ? savedLanguage : nil;
    self.language = [self nameKeyForLanguageCode:self.preselectedLanguageCode]
        ? self.preselectedLanguageCode
        : ([self nameKeyForLanguageCode:savedCode] ? savedCode : @"es");
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];

    // Create / History tabs in the nav bar, mirroring Text to Speech and
    // Sounds: Create is the left segment and the default view.
    self.tabControl = [[UISegmentedControl alloc] initWithItems:@[NSLocalizedString(@"EZDubbing.Create", nil), NSLocalizedString(@"EZDubbing.History", nil)]];
    self.tabControl.selectedSegmentIndex = 0;
    [self.tabControl addTarget:self action:@selector(dubTabChanged:) forControlEvents:UIControlEventValueChanged];
    self.tabControl.backgroundColor = [EZTheme cardColor];
    self.tabControl.selectedSegmentTintColor = [UIColor clearColor];
    [self.tabControl setBackgroundImage:[EZTheme selectedSegmentGradientImage]
                   forState:UIControlStateSelected
                         barMetrics:UIBarMetricsDefault];
    [self.tabControl setTitleTextAttributes:@{NSForegroundColorAttributeName: [EZTheme secondaryTextColor],
                                              NSFontAttributeName: [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold]} forState:UIControlStateNormal];
    [self.tabControl setTitleTextAttributes:@{NSForegroundColorAttributeName: [EZTheme primaryTextColor],
                                              NSFontAttributeName: [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold]} forState:UIControlStateSelected];
    self.tabControl.frame = CGRectMake(0, 0, 200, 32);
    self.navigationItem.titleView = self.tabControl;

    // Three giant steps and almost nothing to read: a huge step label,
    // then one big pill for the step's single action.
    self.fileLabel = [self label:NSLocalizedString(@"EZDubbing.AudioOrVideoU00b7UpTo", nil) size:14];
    self.fileLabel.textAlignment = NSTextAlignmentCenter;
    self.fileLabel.textColor = [EZTheme secondaryTextColor];
    self.messageLabel = [self label:NSLocalizedString(@"EZDubbing.21CoinsPer10SecondsRoundedUp", nil) size:13];
    self.messageLabel.textAlignment = NSTextAlignmentCenter;
    self.messageLabel.textColor = [EZTheme secondaryTextColor];
    // One pill per step, nothing else: every source (Files, Camera
    // Roll, Photo Gallery, History, Record Video) lives behind the
    // Choose File pill's picker sheet.
    self.chooseButton = [self pillButton:NSLocalizedString(@"EZDubbing.ChooseFile", nil) action:@selector(chooseSource) filled:YES];
    self.languageButton = [self pillButton:NSLocalizedString([self nameKeyForLanguageCode:self.language], nil) action:@selector(chooseLanguage) filled:NO];
    self.startButton = [self pillButton:NSLocalizedString(@"EZDubbing.CreateDub", nil) action:@selector(startDub) filled:YES];
    UILabel *watermarkLabel = [self label:NSLocalizedString(@"EZWatermark.RemoveWatermark", nil) size:15];
    watermarkLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.removeWatermarkSwitch = [[UISwitch alloc] init];
    self.removeWatermarkSwitch.on = NO;
    self.removeWatermarkSwitch.onTintColor = [EZTheme goldColor];
    [self.removeWatermarkSwitch addTarget:self
                                   action:@selector(removeWatermarkToggled:)
                         forControlEvents:UIControlEventValueChanged];
    UIStackView *watermarkRow = [[UIStackView alloc]
        initWithArrangedSubviews:@[watermarkLabel, self.removeWatermarkSwitch]];
    watermarkRow.axis = UILayoutConstraintAxisHorizontal;
    watermarkRow.alignment = UIStackViewAlignmentCenter;
    watermarkRow.spacing = 12;
    // Activity indicator shown while a dub is preparing/submitting, in
    // its own row under Create Dub so the status label below it always
    // has a visible "working" cue. Hidden (and collapsed by the stack)
    // when idle.
    self.activityContainer = [[UIView alloc] init];
    self.activityContainer.hidden = YES;
    [self.activityContainer.heightAnchor constraintEqualToConstant:44].active = YES;
    self.activityIndicator = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    self.activityIndicator.color = [EZTheme goldColor];
    self.activityIndicator.hidesWhenStopped = YES;
    self.activityIndicator.translatesAutoresizingMaskIntoConstraints = NO;
    [self.activityContainer addSubview:self.activityIndicator];
    [NSLayoutConstraint activateConstraints:@[
        [self.activityIndicator.centerXAnchor constraintEqualToAnchor:self.activityContainer.centerXAnchor],
        [self.activityIndicator.centerYAnchor constraintEqualToAnchor:self.activityContainer.centerYAnchor],
    ]];
    // The three steps sit together at the top in one compact column
    // inside a scroll view, so short/landscape screens scroll instead
    // of overlapping and no dead gap opens between steps.
    UIScrollView *createScroll = [[UIScrollView alloc] init];
    createScroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.createScrollView = createScroll;
    [self.view addSubview:createScroll];
    UIView *container = [[UIView alloc] init];
    container.translatesAutoresizingMaskIntoConstraints = NO;
    self.createStack = container;
    [createScroll addSubview:container];
    UIStackView *step1 = [self stepStack:@[[self stepLabel:NSLocalizedString(@"EZDubbing.Step1", nil)], self.chooseButton, self.fileLabel]];
    UIStackView *step2 = [self stepStack:@[[self stepLabel:NSLocalizedString(@"EZDubbing.Step2U00b7SelectLanguage", nil)], self.languageButton]];
    UIStackView *step3 = [self stepStack:@[[self stepLabel:NSLocalizedString(@"EZDubbing.Step3", nil)], watermarkRow, self.startButton, self.activityContainer, self.messageLabel]];
    for (UIStackView *step in @[step1, step2, step3]) [container addSubview:step];
    [NSLayoutConstraint activateConstraints:@[
        // Breathing room under the nav bar so Step 1 never sits
        // clipped against it.
        [step1.topAnchor constraintEqualToAnchor:container.topAnchor constant:24],
        [step1.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [step1.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [step2.topAnchor constraintEqualToAnchor:step1.bottomAnchor constant:36],
        [step2.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [step2.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [step3.topAnchor constraintEqualToAnchor:step2.bottomAnchor constant:36],
        [step3.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
        [step3.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [step3.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
    ]];
    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.backgroundColor = UIColor.clearColor;
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    self.table.hidden = YES;
    UIRefreshControl *historyRefresh = [[UIRefreshControl alloc] init];
    [historyRefresh addTarget:self action:@selector(historyPulledToRefresh) forControlEvents:UIControlEventValueChanged];
    self.table.refreshControl = historyRefresh;
    [self.view addSubview:self.table];
    [NSLayoutConstraint activateConstraints:@[
        [createScroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [createScroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [createScroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [createScroll.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12],
        [container.topAnchor constraintEqualToAnchor:createScroll.contentLayoutGuide.topAnchor],
        [container.leadingAnchor constraintEqualToAnchor:createScroll.contentLayoutGuide.leadingAnchor],
        [container.trailingAnchor constraintEqualToAnchor:createScroll.contentLayoutGuide.trailingAnchor],
        [container.bottomAnchor constraintEqualToAnchor:createScroll.contentLayoutGuide.bottomAnchor],
        [container.widthAnchor constraintEqualToAnchor:createScroll.frameLayoutGuide.widthAnchor],
        [self.table.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    [self refresh];
    // A file picked in chat Attach arrives ready to dub: run it
    // through the same pipeline as a Step 1 pick.
    if (self.preselectedSourceURL) {
        NSURL *source = self.preselectedSourceURL;
        self.preselectedSourceURL = nil;
        [self handleSourceURL:source];
    }
}

- (UILabel *)label:(NSString *)text size:(CGFloat)size {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.numberOfLines = 0;
    label.textColor = [EZTheme primaryTextColor];
    label.font = [UIFont preferredFontForTextStyle:size < 14 ? UIFontTextStyleFootnote : UIFontTextStyleSubheadline];
    return label;
}

- (UIStackView *)stepStack:(NSArray<UIView *> *)views {
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:views];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 16;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    return stack;
}

- (UILabel *)stepLabel:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:30 weight:UIFontWeightBlack];
    label.textColor = [EZTheme primaryTextColor];
    label.textAlignment = NSTextAlignmentCenter;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.55;
    return label;
}

// A 60pt pill (corner radius = half the height, so the ends are full
// ovals). Filled pills carry the gold gradient; the unfilled one is the
// language selector, outlined so it reads as a choice, not an action.
- (UIButton *)pillButton:(NSString *)title action:(SEL)action filled:(BOOL)filled {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    button.titleLabel.minimumScaleFactor = 0.6;
    button.titleLabel.numberOfLines = 1;
    button.layer.cornerRadius = 30;
    button.clipsToBounds = YES;
    if (filled) {
        [button setBackgroundImage:[EZTheme primaryGradientImage] forState:UIControlStateNormal];
        [button setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    } else {
        button.backgroundColor = [EZTheme cardColor];
        button.layer.borderWidth = 2;
        button.layer.borderColor = [EZTheme goldColor].CGColor;
        [button setTitleColor:[EZTheme primaryTextColor] forState:UIControlStateNormal];
    }
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [button.heightAnchor constraintEqualToConstant:60].active = YES;
    return button;
}

- (void)dubTabChanged:(UISegmentedControl *)sender { [self showDubTab:sender.selectedSegmentIndex]; }

// Tab 0 = Create (the compose panel), tab 1 = History (the jobs list).
// Create is the default; History refreshes each time it is shown.
- (void)showDubTab:(NSInteger)tab {
    BOOL history = (tab == 1);
    if (self.tabControl.selectedSegmentIndex != tab) self.tabControl.selectedSegmentIndex = tab;
    self.createScrollView.hidden = history;
    self.table.hidden = !history;
    if (history) [self refresh];
}

- (void)setBusy:(BOOL)busy {
    _busy = busy;
    self.chooseButton.enabled = !busy;
    self.languageButton.enabled = !busy;
    self.startButton.enabled = !busy;
    [self updateActivityIndicator];
}

- (void)setSubmitting:(BOOL)submitting {
    _submitting = submitting;
    [self updateActivityIndicator];
}

// One indicator for every working state on this screen: preparing the
// source, compressing video, and submitting/generating the dub.
- (void)updateActivityIndicator {
    if (!self.activityIndicator) return;
    BOOL working = self.busy || self.submitting;
    self.activityContainer.hidden = !working;
    if (working) [self.activityIndicator startAnimating];
    else [self.activityIndicator stopAnimating];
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

// Step 1's only pill: opens the Attach-style source picker. Picking a
// row dismisses the sheet, then runs that source's existing flow.
- (void)chooseSource {
    if (self.presentedViewController) return;
    EZDubbingSourcePickerViewController *picker = [[EZDubbingSourcePickerViewController alloc] init];
    __weak typeof(self) weakSelf = self;
    picker.onSelect = ^(NSInteger row) {
        typeof(self) self = weakSelf;
        if (!self) return;
        switch (row) {
            case 0: [self chooseFile]; break;
            case 1: [self chooseCameraRoll]; break;
            case 2: [self chooseGallery]; break;
            case 3: [self chooseHistory]; break;
            case 4: [self recordVideo]; break;
            default: break;
        }
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:picker];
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

- (void)chooseFile {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio, UTTypeMovie] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}


- (void)chooseCameraRoll {
    PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
    configuration.filter = [PHPickerFilter videosFilter];
    configuration.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (!provider) return;
    self.busy = YES;
    self.messageLabel.text = NSLocalizedString(@"EZDubbing.PreparingAudio", nil);
    // The provider's file URL dies with this callback, so copy the video
    // into our own incoming folder first, then run the usual pipeline.
    [provider loadFileRepresentationForTypeIdentifier:UTTypeMovie.identifier
                                    completionHandler:^(NSURL *url, NSError *error) {
        NSURL *copyURL = nil;
        if (url) {
            NSURL *appSupport = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
            NSURL *incoming = [appSupport URLByAppendingPathComponent:@"EZDubbingIncoming" isDirectory:YES];
            [[NSFileManager defaultManager] createDirectoryAtURL:incoming withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *extension = url.pathExtension.length ? url.pathExtension : @"mov";
            NSString *name = [[@"camera-roll-" stringByAppendingString:[[NSUUID UUID] UUIDString]] stringByAppendingPathExtension:extension];
            copyURL = [incoming URLByAppendingPathComponent:name];
            if (![[NSFileManager defaultManager] copyItemAtURL:url toURL:copyURL error:nil]) copyURL = nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            if (copyURL) [self handleSourceURL:copyURL];
            else [self alert:NSLocalizedString(@"EZDubbing.CouldNotPrepareAudio", nil)
                     message:error.localizedDescription ?: NSLocalizedString(@"EZDubbing.PleaseChooseAnotherFile", nil)];
        });
    }];
}

- (void)chooseGallery {
    EZPhotoGalleryViewController *gallery = [EZPhotoGalleryViewController new];
    __weak typeof(self) weakSelf = self;
    gallery.onSelectMediaURL = ^(NSURL *fileURL) {
        typeof(self) self = weakSelf;
        if (!self) return;
        NSSet<NSString *> *media = [NSSet setWithArray:@[@"mov", @"mp4", @"m4v", @"avi", @"mp3", @"m4a", @"wav", @"aac", @"flac", @"ogg"]];
        if ([media containsObject:fileURL.pathExtension.lowercaseString]) {
            [self handleSourceURL:fileURL];
        } else {
            self.fileLabel.text = NSLocalizedString(@"EZDubbing.ChooseVideoOrAudio", nil);
        }
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:gallery];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.navigationBar.standardAppearance = [EZTheme navigationBarAppearance];
    nav.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    nav.navigationBar.tintColor = [EZTheme goldColor];
    [self presentViewController:nav animated:YES completion:nil];
}

// History as a source: previous jobs whose original (preferred) or dubbed
// video is still on this device, so the same clip can be dubbed into
// another language without finding the file again.
- (void)chooseHistory {
    NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSDictionary *sources = [self sourcesMap];
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSDictionary *job in self.jobs) {
        NSString *jobID = [job[@"id"] isKindOfClass:NSString.class] ? job[@"id"] : nil;
        if (!jobID.length) continue;
        NSURL *url = nil;
        BOOL dubbed = NO;
        NSString *file = [sources[jobID][@"file"] isKindOfClass:NSString.class] ? sources[jobID][@"file"] : nil;
        // Stored names must stay inside their folders: a file value with
        // path separators (or a job id carrying them) could point the
        // history source outside EZDubbingSources/EZDubbingOutputs.
        if ([jobID rangeOfString:@"/"].location != NSNotFound ||
            [jobID isEqualToString:@"."] || [jobID isEqualToString:@".."]) continue;
        if (file.length && [file isEqualToString:file.lastPathComponent] &&
            ![file isEqualToString:@"."] && ![file isEqualToString:@".."]) {
            NSURL *candidate = [[root URLByAppendingPathComponent:@"EZDubbingSources" isDirectory:YES] URLByAppendingPathComponent:file];
            if ([[NSFileManager defaultManager] fileExistsAtPath:candidate.path]) url = candidate;
        }
        if (!url) {
            NSURL *candidate = [[root URLByAppendingPathComponent:@"EZDubbingOutputs" isDirectory:YES] URLByAppendingPathComponent:[jobID stringByAppendingPathExtension:@"mp4"]];
            if ([[NSFileManager defaultManager] fileExistsAtPath:candidate.path]) { url = candidate; dubbed = YES; }
        }
        if (url) [entries addObject:@{@"job": job, @"url": url, @"dubbed": @(dubbed)}];
    }
    if (!entries.count) {
        self.fileLabel.text = NSLocalizedString(@"EZDubbing.NoHistoryVideos", nil);
        [self refresh];
        return;
    }
    self.historyEntries = entries;
    UIViewController *sheet = [[UIViewController alloc] init];
    sheet.title = NSLocalizedString(@"EZDubbing.History", nil);
    sheet.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.historyPickerTable = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.historyPickerTable.backgroundColor = UIColor.clearColor;
    self.historyPickerTable.dataSource = self;
    self.historyPickerTable.delegate = self;
    self.historyPickerTable.translatesAutoresizingMaskIntoConstraints = NO;
    [sheet.view addSubview:self.historyPickerTable];
    [NSLayoutConstraint activateConstraints:@[
        [self.historyPickerTable.topAnchor constraintEqualToAnchor:sheet.view.safeAreaLayoutGuide.topAnchor],
        [self.historyPickerTable.leadingAnchor constraintEqualToAnchor:sheet.view.leadingAnchor],
        [self.historyPickerTable.trailingAnchor constraintEqualToAnchor:sheet.view.trailingAnchor],
        [self.historyPickerTable.bottomAnchor constraintEqualToAnchor:sheet.view.bottomAnchor],
    ]];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:sheet];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.navigationBar.standardAppearance = [EZTheme navigationBarAppearance];
    nav.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    nav.navigationBar.tintColor = [EZTheme goldColor];
    sheet.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                                           target:self
                                                                                           action:@selector(closeHistoryPicker)];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)closeHistoryPicker {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)recordVideo {
    if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeCamera]) {
        [self alert:NSLocalizedString(@"EZDubbing.CameraUnavailable", nil) message:NSLocalizedString(@"EZDubbing.ThisDeviceHasNoCameraAvailable", nil)];
        return;
    }
    UIImagePickerController *picker = [[UIImagePickerController alloc] init];
    picker.sourceType = UIImagePickerControllerSourceTypeCamera;
    picker.mediaTypes = @[UTTypeMovie.identifier];
    picker.videoMaximumDuration = 180;
    picker.videoQuality = UIImagePickerControllerQualityTypeMedium;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    NSURL *source = info[UIImagePickerControllerMediaURL];
    [picker dismissViewControllerAnimated:YES completion:^{
        if (source) [self handleSourceURL:source];
    }];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *source = urls.firstObject;
    if (source) [self handleSourceURL:source];
}

// One pipeline for picked and recorded sources alike: audio prep,
// video-track copy, cost estimate. Recording only changes where the
// file comes from, never how it is dubbed.
- (void)handleSourceURL:(NSURL *)source {
    // The camera-roll picker copies the full video into EZDubbingIncoming
    // before handing it here, and this pipeline copies it again to
    // current-<UUID> — that first copy is ours to delete once taken from,
    // never a user file. Other sources are left untouched.
    BOOL cameraRollIncoming = [source.lastPathComponent hasPrefix:@"camera-roll-"] &&
        [source.path containsString:@"/EZDubbingIncoming/"];
    self.sourceFileName = source.lastPathComponent;
    self.duplicateDubConfirmed = NO;
    // A new pick is a new item: its watermark switch starts off.
    self.removeWatermark = NO;
    self.removeWatermarkSwitch.on = NO;
    self.busy = YES;
    // A new pick supersedes any copy still in flight — its landing is
    // rejected by the wavURL check below and its file is deleted there.
    self.videoCopyPending = NO;
    self.messageLabel.text = NSLocalizedString(@"EZDubbing.PreparingAudio", nil);
    [EZDubbingAudioPreparer prepareURL:source completion:^(NSURL *wavURL, NSTimeInterval duration, NSError *error) {
        self.busy = NO;
        if (error || !wavURL) {
            if (cameraRollIncoming) [[NSFileManager defaultManager] removeItemAtURL:source error:nil];
            self.messageLabel.text = NSLocalizedString(@"EZDubbing.21CoinsPer10SecondsPerLanguage", nil);
            [self alert:NSLocalizedString(@"EZDubbing.CouldNotPrepareAudio", nil) message:error.localizedDescription ?: NSLocalizedString(@"EZDubbing.PleaseChooseAnotherFile", nil)];
            return;
        }
        if (self.wavURL) [[NSFileManager defaultManager] removeItemAtURL:self.wavURL error:nil];
        self.wavURL = wavURL;
        self.duration = duration;
        if (self.sourceCopyURL) { [[NSFileManager defaultManager] removeItemAtURL:self.sourceCopyURL error:nil]; self.sourceCopyURL = nil; self.sourceIsVideo = NO; }
        NSString *estimate = [NSString stringWithFormat:NSLocalizedString(@"EZDubbing.EstimatedCostLdCoinsPerLanguage", nil), (long)ceil(duration * 125.0 / 60.0)];
        AVURLAsset *pickedAsset = [AVURLAsset URLAssetWithURL:source options:nil];
        if ([pickedAsset tracksWithMediaType:AVMediaTypeVideo].count > 0) {
            // The picker completion runs on the main queue, and copying a
            // video (hundreds of MB for a 10-minute file) froze the UI for
            // seconds. The track check is cheap metadata; only the copy
            // moves to a background queue, and it attaches only if this
            // pick is still the current one when the copy lands.
            NSURL *picked = source;
            self.videoCopyPending = YES;
            self.busy = YES;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSURL *appSupport = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
                NSURL *incoming = [appSupport URLByAppendingPathComponent:@"EZDubbingIncoming" isDirectory:YES];
                [[NSFileManager defaultManager] createDirectoryAtURL:incoming withIntermediateDirectories:YES attributes:nil error:nil];
                NSString *extension = picked.pathExtension.length ? picked.pathExtension : @"mov";
                // A unique name per pick: the old fixed `current.<ext>`
                // let a second pick delete the file the first pick's copy
                // was still writing.
                NSString *copyName = [[@"current-" stringByAppendingString:[[NSUUID UUID] UUIDString]] stringByAppendingPathExtension:extension];
                NSURL *copyURL = [incoming URLByAppendingPathComponent:copyName];
                BOOL copied = [[NSFileManager defaultManager] copyItemAtURL:picked toURL:copyURL error:nil];
                if (cameraRollIncoming) [[NSFileManager defaultManager] removeItemAtURL:picked error:nil];
                if (!copied) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (self.wavURL == wavURL) { self.videoCopyPending = NO; self.busy = NO; }
                    });
                    return;
                }
                // Every source video is compressed toward 30 MB, recorded
                // or uploaded; the preparer keeps the original when the
                // re-encode would be larger or save under 10%.
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.wavURL == wavURL) self.messageLabel.text = NSLocalizedString(@"EZDubbing.CompressingVideo", nil);
                });
                [EZDubbingAudioPreparer compressVideoURL:copyURL targetBytes:30000000ULL completion:^(NSURL *compressedURL, NSError *compressError) {
                    BOOL current = (self.wavURL == wavURL);
                    NSURL *finalURL = copyURL;
                    if (compressedURL) {
                        NSString *compressedName = [[@"current-" stringByAppendingString:[[NSUUID UUID] UUIDString]] stringByAppendingPathExtension:@"mp4"];
                        NSURL *compressedDest = [incoming URLByAppendingPathComponent:compressedName];
                        if ([[NSFileManager defaultManager] moveItemAtURL:compressedURL toURL:compressedDest error:nil]) {
                            [[NSFileManager defaultManager] removeItemAtURL:copyURL error:nil];
                            finalURL = compressedDest;
                        } else {
                            [[NSFileManager defaultManager] removeItemAtURL:compressedURL error:nil];
                        }
                    }
                    NSDictionary *finalAttrs = [[NSFileManager defaultManager] attributesOfItemAtPath:finalURL.path error:nil];
                    uint64_t finalBytes = [finalAttrs[NSFileSize] unsignedLongLongValue];
                    if (finalBytes > 67108864ULL) {
                        // Still over the 64 MB bucket cap — compression
                        // failed, or even the lowest preset could not get
                        // a long video under it. The upload cannot
                        // succeed, so say so now instead of at upload.
                        [[NSFileManager defaultManager] removeItemAtURL:finalURL error:nil];
                        if (current) {
                            self.videoCopyPending = NO;
                            self.busy = NO;
                            self.messageLabel.text = estimate;
                            [self alert:NSLocalizedString(@"EZDubbing.VideoTooLarge", nil) message:NSLocalizedString(@"EZDubbing.ThisVideoCouldNotBeCompressed", nil)];
                        }
                        return;
                    }
                    // Compression failure at or under the bucket cap falls
                    // back silently to the original copy.
                    if (current) {
                        self.sourceCopyURL = finalURL;
                        self.sourceIsVideo = YES;
                        self.messageLabel.text = [estimate stringByAppendingString:NSLocalizedString(@"EZDubbing.VideoInVideoOutTheDubbed", nil)];
                        self.videoCopyPending = NO;
                        self.busy = NO;
                    } else {
                        // Superseded by a newer pick — drop the orphan.
                        [[NSFileManager defaultManager] removeItemAtURL:finalURL error:nil];
                    }
                }];
            });
        } else if (cameraRollIncoming) {
            [[NSFileManager defaultManager] removeItemAtURL:source error:nil];
        }
        self.fileLabel.text = self.sourceFileName.length
            ? [NSString stringWithFormat:@"%@ · %@",
               self.sourceFileName, EZDubbingFormatTime(duration)]
            : EZDubbingFormatTime(duration);
        self.messageLabel.text = estimate;
        self.messageLabel.textColor = [EZTheme secondaryTextColor];
    }];
}

- (void)chooseLanguage {
    if (self.presentedViewController) return;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZDubbing.TargetLanguage", nil) message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSDictionary *item in [EZDubbingViewController supportedLanguages]) {
        NSString *name = NSLocalizedString(item[@"nameKey"], nil);
        [sheet addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            self.language = item[@"code"];
            self.duplicateDubConfirmed = NO;
            [[NSUserDefaults standardUserDefaults] setObject:self.language
                                                      forKey:@"EZDubbingLanguageCode"];
            [self.languageButton setTitle:name forState:UIControlStateNormal];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZDubbing.Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.languageButton;
    sheet.popoverPresentationController.sourceRect = self.languageButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

// "Already dubbed into <language>" when history holds a completed
// dub of this file into the selected language, else nil. The file
// name is the recorded source name (sourcesMap) or a name field on
// the job itself when the server sends one.
- (NSString *)alreadyDubbedNote {
    if (!self.sourceFileName.length || !self.language.length) return nil;
    NSDictionary *sources = [self sourcesMap];
    for (NSDictionary *job in self.jobs) {
        if (![job isKindOfClass:NSDictionary.class]) continue;
        NSString *status = [job[@"status"] isKindOfClass:NSString.class]
            ? job[@"status"] : nil;
        NSString *language = [job[@"target_language"] isKindOfClass:NSString.class]
            ? job[@"target_language"] : nil;
        if (![status isEqualToString:@"complete"] ||
            ![language isEqualToString:self.language]) continue;
        NSString *jobID = [job[@"id"] isKindOfClass:NSString.class] ? job[@"id"] : nil;
        id sourceEntry = jobID ? sources[jobID] : nil;
        NSString *recordedName = [sourceEntry isKindOfClass:NSDictionary.class]
            ? sourceEntry[@"name"] : nil;
        if (![recordedName isKindOfClass:NSString.class]) {
            recordedName = [job[@"name"] isKindOfClass:NSString.class]
                ? job[@"name"] : nil;
        }
        if ([recordedName isEqualToString:self.sourceFileName]) {
            return [NSString stringWithFormat:
                NSLocalizedString(@"EZDubbing.AlreadyDubbed", nil),
                EZDubbingLanguageName(self.language)];
        }
    }
    return nil;
}

- (void)removeWatermarkToggled:(UISwitch *)sender {
    if (!sender.on) {
        self.removeWatermark = NO;
        return;
    }
    // Anyone may check the switch; non-subscribers only get the
    // paid-feature popup and the switch snaps back off.
    sender.on = NO;
    __weak typeof(self) weakSelf = self;
    [[EZEntitlementManager shared]
        requireWatermarkRemovalGateWithPresenter:self
                                         proceed:^{
        weakSelf.removeWatermark = YES;
        weakSelf.removeWatermarkSwitch.on = YES;
    }];
}

- (void)startDub {
    if (self.submitting || self.busy) return;
    if (![self pendingKey]) { [self alert:NSLocalizedString(@"EZDubbing.SignInRequired", nil) message:NSLocalizedString(@"EZDubbing.SignInBeforeCreatingADub", nil)]; return; }
    NSDictionary *pending = [self pending];
    if (pending) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZDubbing.UnconfirmedSubmission", nil) message:NSLocalizedString(@"EZDubbing.APreviousUploadHasNotBeen", nil) preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZDubbing.Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZDubbing.RetrySameJob", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { [self submitPending:pending]; }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    if (!self.wavURL) { [self alert:NSLocalizedString(@"EZDubbing.ChooseAFile", nil) message:NSLocalizedString(@"EZDubbing.ChooseAudioOrVideoToDub", nil)]; return; }
    if (self.videoCopyPending) { [self alert:NSLocalizedString(@"EZDubbing.VideoStillPreparing", nil) message:NSLocalizedString(@"EZDubbing.TheVideoIsStillBeingPrepared", nil)]; return; }
    // Re-dubbing the same file into the same language spends the
    // coins again for an identical result. messageLabel is transient
    // (preparing/compressing/estimate overwrite it), so the warning
    // gates here instead: first tap shows it, second tap confirms.
    NSString *alreadyDubbedNote = [self alreadyDubbedNote];
    if (alreadyDubbedNote && !self.duplicateDubConfirmed) {
        self.duplicateDubConfirmed = YES;
        self.messageLabel.text = alreadyDubbedNote;
        self.messageLabel.textColor = [EZTheme goldColor];
        return;
    }
    // No preview/confirm step: Step 3 creates the dub directly. The
    // estimated cost already sits under the button in messageLabel.
    [self createDub];
}

- (void)createDub {
    if (self.submitting || [self pending]) return;
    self.submitting = YES;
    {
        NSString *key = [self pendingKey];
        if (!key || [self pending] || !self.wavURL) {
            self.submitting = NO;
            [self alert:NSLocalizedString(@"EZDubbing.UnableToStart", nil) message:NSLocalizedString(@"EZDubbing.CheckYourAccountAndAnyUnconfirmed", nil)];
            return;
        }
        NSString *jobID = NSUUID.UUID.UUIDString.lowercaseString;
        NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
        NSURL *folder = [root URLByAppendingPathComponent:@"EZDubbingPending" isDirectory:YES];
        NSError *error = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} error:&error]) {
            self.submitting = NO;
            [self alert:NSLocalizedString(@"EZDubbing.CouldNotSaveSubmission", nil) message:error.localizedDescription]; return;
        }
        NSURL *saved = [folder URLByAppendingPathComponent:[jobID stringByAppendingPathExtension:@"wav"]];
        if (![[NSFileManager defaultManager] moveItemAtURL:self.wavURL toURL:saved error:&error]) {
            self.submitting = NO;
            [self alert:NSLocalizedString(@"EZDubbing.CouldNotSaveSubmission", nil) message:error.localizedDescription]; return;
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
                map[jobID] = @{@"file": sourceName, @"kind": @"video", @"name": self.sourceFileName ?: sourceName, @"remove_watermark": @(self.removeWatermark && [EZEntitlementManager shared].canRemoveWatermark)};
                [self saveSourcesMap:map];
                [self pruneRetainedSources];
            }
            self.sourceCopyURL = nil;
            self.sourceIsVideo = NO;
        }
        NSDictionary *entry = @{@"id":jobID, @"language":self.language, @"file":saved.lastPathComponent, @"user": [EZAuthManager shared].userId, @"duration": @(self.duration), @"name": self.sourceFileName ?: @"", @"remove_watermark": @(self.removeWatermark && [EZEntitlementManager shared].canRemoveWatermark)};
        [[NSUserDefaults standardUserDefaults] setObject:entry forKey:key];
        self.fileLabel.text = NSLocalizedString(@"EZDubbing.SubmissionSavedForRecovery", nil);
        [self submitPending:entry];
    }
}

- (void)submitPending:(NSDictionary *)pending {
    NSString *jobID = [pending[@"id"] isKindOfClass:NSString.class] ? pending[@"id"] : nil;
    NSString *language = [pending[@"language"] isKindOfClass:NSString.class] ? pending[@"language"] : nil;
    NSString *file = [pending[@"file"] isKindOfClass:NSString.class] ? pending[@"file"] : nil;
    NSString *user = [pending[@"user"] isKindOfClass:NSString.class] ? pending[@"user"] : nil;
    if (!jobID.length || !language.length || !file.length || ![file isEqualToString:file.lastPathComponent] || ![user isEqualToString:[EZAuthManager shared].userId]) {
        self.submitting = NO;
        [self alert:NSLocalizedString(@"EZDubbing.RecoveryUnavailable", nil) message:NSLocalizedString(@"EZDubbing.TheSavedSubmissionIsInvalidOr", nil)]; return;
    }
    NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *wav = [[root URLByAppendingPathComponent:@"EZDubbingPending" isDirectory:YES] URLByAppendingPathComponent:file];
    self.busy = YES;
    self.messageLabel.text = NSLocalizedString(@"EZDubbing.SubmittingDub", nil);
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
            BOOL jobRetained = [saved[@"id"] isEqualToString:jobID];
            if (jobRetained) {
                [[NSUserDefaults standardUserDefaults] removeObjectForKey:key];
                if (self.wavURL) [[NSFileManager defaultManager] removeItemAtURL:self.wavURL error:nil];
                self.wavURL = wav;
                // A video picked for a superseded selection must not ride
                // along: the retained job's audio has no video pairing, and
                // the next Create would otherwise mux it into that stale
                // video. The pending job's own video pairing already
                // survives via sourcesMap under its own job id — carry it
                // forward, so the next Create re-attaches it instead of
                // dubbing audio-only with no warning. Without this the
                // pairing was orphaned: the retry mints a new job id and
                // the sourcesMap entry under the old id was never used.
                if (self.sourceCopyURL) { [[NSFileManager defaultManager] removeItemAtURL:self.sourceCopyURL error:nil]; self.sourceCopyURL = nil; self.sourceIsVideo = NO; }
                NSDictionary *pairingMap = [self sourcesMap];
                NSDictionary *pairing = [pairingMap[jobID] isKindOfClass:NSDictionary.class] ? pairingMap[jobID] : nil;
                NSString *sourceName = [pairing[@"file"] isKindOfClass:NSString.class] ? pairing[@"file"] : nil;
                if (sourceName.length) {
                    NSURL *sourcesFolder = [root URLByAppendingPathComponent:@"EZDubbingSources" isDirectory:YES];
                    NSURL *sourceFile = [sourcesFolder URLByAppendingPathComponent:sourceName];
                    if ([[NSFileManager defaultManager] fileExistsAtPath:sourceFile.path]) {
                        self.sourceCopyURL = sourceFile;
                        self.sourceIsVideo = YES;
                        NSMutableDictionary *newMap = [pairingMap mutableCopy] ?: [NSMutableDictionary dictionary];
                        [newMap removeObjectForKey:jobID];
                        [self saveSourcesMap:newMap];
                    }
                }
                self.language = language;
                self.removeWatermark = [pending[@"remove_watermark"]
                    respondsToSelector:@selector(boolValue)] &&
                    [pending[@"remove_watermark"] boolValue] &&
                    [EZEntitlementManager shared].canRemoveWatermark;
                self.removeWatermarkSwitch.on = self.removeWatermark;
                NSNumber *savedDuration = [pending[@"duration"] isKindOfClass:NSNumber.class] ? pending[@"duration"] : nil;
                if (savedDuration) self.duration = savedDuration.doubleValue;
                self.fileLabel.text = self.sourceIsVideo ? NSLocalizedString(@"EZDubbing.PreparedAudioAndVideoRetainedAdd", nil) : NSLocalizedString(@"EZDubbing.PreparedAudioRetainedAddCoinsAnd", nil);
            }
            // Clear submitting before the snowflake retry (which re-enters
            // startDub) and before returning, or Create stays dead.
            self.submitting = NO;
            self.messageLabel.text = NSLocalizedString(@"EZDubbing.NotEnoughCoinsNoCoinsWere", nil);
            // The prepared job is retained above, so snowflakes can cover
            // the estimated cost (21 coins per 10 seconds) and Create
            // retries with the same audio, video pairing and language.
            NSInteger snowCost = (NSInteger)ceil(self.duration * 21.0 / 10.0);
            if (jobRetained && snowCost > 0) {
                NSString *alertMessage = error.localizedDescription;
                [[EZRewardsManager shared] offerSnowflakeRedemptionForCost:snowCost
                                                                 presenter:self
                                                                     retry:^{ [self startDub]; }
                                                                  fallback:^{
                    [self alert:NSLocalizedString(@"EZDubbing.NotEnoughCoins", nil) message:alertMessage];
                }];
            } else {
                [self alert:NSLocalizedString(@"EZDubbing.NotEnoughCoins", nil) message:error.localizedDescription];
            }
            return;
        }
        if (error || ![job[@"id"] isKindOfClass:NSString.class] || ![job[@"id"] isEqualToString:jobID]) {
            self.submitting = NO;
            self.messageLabel.text = NSLocalizedString(@"EZDubbing.SubmissionUnconfirmedRetryTheSameJob", nil);
            [self alert:NSLocalizedString(@"EZDubbing.SubmissionNotConfirmed", nil) message:error.localizedDescription ?: NSLocalizedString(@"EZDubbing.RetryTheSameJobToCheck", nil)];
            return;
        }
        NSString *key = [@"EZDubbing.pending." stringByAppendingString:user];
        NSDictionary *saved = [[NSUserDefaults standardUserDefaults] objectForKey:key];
        if ([saved[@"id"] isEqualToString:jobID]) {
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:key];
            // Keep the original audio on this device so History can play
            // original above dubbed. Video jobs already retained theirs.
            if (![self sourcesMap][jobID]) {
                NSURL *sourcesFolder = [root URLByAppendingPathComponent:@"EZDubbingSources" isDirectory:YES];
                [[NSFileManager defaultManager] createDirectoryAtURL:sourcesFolder withIntermediateDirectories:YES attributes:nil error:nil];
                NSString *sourceName = [jobID stringByAppendingPathExtension:@"wav"];
                NSURL *sourceDest = [sourcesFolder URLByAppendingPathComponent:sourceName];
                [[NSFileManager defaultManager] removeItemAtURL:sourceDest error:nil];
                if ([[NSFileManager defaultManager] moveItemAtURL:wav toURL:sourceDest error:nil]) {
                    NSMutableDictionary *map = [[self sourcesMap] mutableCopy] ?: [NSMutableDictionary dictionary];
                    map[jobID] = @{@"file": sourceName, @"kind": @"audio", @"name": [pending[@"name"] isKindOfClass:NSString.class] && [pending[@"name"] length] ? pending[@"name"] : sourceName};
                    [self saveSourcesMap:map];
                    [self pruneRetainedSources];
                } else {
                    [[NSFileManager defaultManager] removeItemAtURL:wav error:nil];
                }
            } else {
                [[NSFileManager defaultManager] removeItemAtURL:wav error:nil];
            }
        }
        self.messageLabel.text = NSLocalizedString(@"EZDubbing.SubmissionReceivedCheckTheHistoryTab", nil);
        self.removeWatermark = NO;
        self.removeWatermarkSwitch.on = NO;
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

// Retained originals (full source videos, uncompressed WAVs) live in
// Application Support, which iOS never purges, and nothing else ever
// deletes them — cap the shelf at the newest 30 so regular dubbing
// cannot grow it without bound. Pruned jobs degrade to the compare
// screen's "original isn't on this device" note.
- (void)pruneRetainedSources {
    // Backstop for camera-roll incoming copies orphaned by an app kill
    // mid-pick: by the time a submission prunes, any camera-roll-*
    // original has already been copied to current-<UUID> or superseded.
    NSURL *incomingRoot = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *incoming = [incomingRoot URLByAppendingPathComponent:@"EZDubbingIncoming" isDirectory:YES];
    for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:incoming.path error:nil]) {
        if ([name hasPrefix:@"camera-roll-"])
            [[NSFileManager defaultManager] removeItemAtURL:[incoming URLByAppendingPathComponent:name] error:nil];
    }
    NSDictionary *map = [self sourcesMap];
    if (map.count <= 30) return;
    NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *folder = [root URLByAppendingPathComponent:@"EZDubbingSources" isDirectory:YES];
    NSArray<NSString *> *oldestFirst = [map.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSDate *da = nil, *db = nil;
        NSDictionary *ea = [map[a] isKindOfClass:NSDictionary.class] ? map[a] : nil;
        NSDictionary *eb = [map[b] isKindOfClass:NSDictionary.class] ? map[b] : nil;
        NSString *fa = [ea[@"file"] isKindOfClass:NSString.class] ? ea[@"file"] : nil;
        NSString *fb = [eb[@"file"] isKindOfClass:NSString.class] ? eb[@"file"] : nil;
        if (fa.length) [[folder URLByAppendingPathComponent:fa] getResourceValue:&da forKey:NSURLContentModificationDateKey error:nil];
        if (fb.length) [[folder URLByAppendingPathComponent:fb] getResourceValue:&db forKey:NSURLContentModificationDateKey error:nil];
        return [(da ?: NSDate.distantPast) compare:(db ?: NSDate.distantPast)];
    }];
    for (NSUInteger i = 0; i + 30 < oldestFirst.count; i++) [self forgetSourceForJob:oldestFirst[i]];
}

- (void)historyPulledToRefresh {
    [self refresh];
}

- (void)refresh {
    self.submitting = NO;
    if (![EZAuthManager shared].isLoggedIn) { self.jobs = @[]; [self.table reloadData]; [self.table.refreshControl endRefreshing]; return; }
    NSString *user = [EZAuthManager shared].userId;
    [[EZDubbingService sharedService] fetchLibrary:^(NSArray<NSDictionary *> *jobs, NSError *error) {
        if (![user isEqualToString:[EZAuthManager shared].userId]) return;
        [self.table.refreshControl endRefreshing];
        if (error) {
            // messageLabel lives on the Create tab and is hidden while
            // History is showing — surface the failure where the user is.
            if (!self.table.hidden) {
                [self alert:NSLocalizedString(@"EZDubbing.CouldNotRefreshHistory", nil) message:error.localizedDescription];
            } else {
                self.messageLabel.text = error.localizedDescription;
            }
            return;
        }
        self.jobs = jobs ?: @[];
        [self.table reloadData];
    }];
}

// History thumbnail: a frame from the dubbed output if it's cached on
// this device, else from the retained source video. Generated once,
// cached as a small JPEG in Application Support (survives source
// pruning), kept in memory after that. Audio jobs — and videos whose
// source is no longer on this device — get a waveform placeholder.
- (NSURL *)thumbFileForJob:(NSString *)jobID {
    // jobID is server-supplied and becomes a path component.
    if (!jobID.length || ![jobID isEqualToString:jobID.lastPathComponent]) return nil;
    NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *folder = [root URLByAppendingPathComponent:@"EZDubbingThumbs" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return [folder URLByAppendingPathComponent:[jobID stringByAppendingPathExtension:@"jpg"]];
}

- (NSURL *)videoURLForJob:(NSString *)jobID {
    if (!jobID.length || ![jobID isEqualToString:jobID.lastPathComponent]) return nil;
    NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *cached = [[root URLByAppendingPathComponent:@"EZDubbingOutputs" isDirectory:YES]
                     URLByAppendingPathComponent:[jobID stringByAppendingPathExtension:@"mp4"]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:cached.path]) return cached;
    NSDictionary *entry = [self sourcesMap][jobID];
    if (![entry isKindOfClass:NSDictionary.class]) return nil;
    if (![entry[@"kind"] isKindOfClass:NSString.class] ||
        ![entry[@"kind"] isEqualToString:@"video"]) return nil;
    NSString *file = [entry[@"file"] isKindOfClass:NSString.class] ? entry[@"file"] : nil;
    if (!file.length || ![file isEqualToString:file.lastPathComponent]) return nil;
    NSURL *source = [[root URLByAppendingPathComponent:@"EZDubbingSources" isDirectory:YES] URLByAppendingPathComponent:file];
    return [[NSFileManager defaultManager] fileExistsAtPath:source.path] ? source : nil;
}

- (void)loadThumbForJob:(NSString *)jobID intoCell:(UITableViewCell *)cell {
    if (!self.thumbCache) { self.thumbCache = [NSCache new]; self.thumbPending = [NSMutableSet set]; }
    UIImage *hit = [self.thumbCache objectForKey:jobID];
    if (hit) { cell.imageView.image = hit; cell.imageView.contentMode = UIViewContentModeScaleAspectFill; return; }
    NSURL *thumbFile = [self thumbFileForJob:jobID];
    if (!thumbFile) return;
    UIImage *diskRaw = [UIImage imageWithContentsOfFile:thumbFile.path];
    UIImage *disk = diskRaw ? [UIImage imageWithCGImage:diskRaw.CGImage scale:2 orientation:diskRaw.imageOrientation] : nil;
    if (disk) {
        [self.thumbCache setObject:disk forKey:jobID];
        cell.imageView.image = disk; cell.imageView.contentMode = UIViewContentModeScaleAspectFill; return;
    }
    NSURL *video = [self videoURLForJob:jobID];
    if (!video || [self.thumbPending containsObject:jobID]) return;
    [self.thumbPending addObject:jobID];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:[AVURLAsset URLAssetWithURL:video options:nil]];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(120, 120);
        CGImageRef frame = [gen copyCGImageAtTime:CMTimeMakeWithSeconds(0.5, 600) actualTime:nil error:nil];
        if (!frame) frame = [gen copyCGImageAtTime:kCMTimeZero actualTime:nil error:nil];
        UIImage *thumb = frame ? [UIImage imageWithCGImage:frame scale:2 orientation:UIImageOrientationUp] : nil;
        if (frame) CGImageRelease(frame);
        if (thumb) [UIImageJPEGRepresentation(thumb, 0.8) writeToURL:thumbFile atomically:YES];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.thumbPending removeObject:jobID];
            if (!thumb) return;
            [self.thumbCache setObject:thumb forKey:jobID];
            for (UITableViewCell *visible in self.table.visibleCells) {
                NSIndexPath *ip = [self.table indexPathForCell:visible];
                id rowID = (ip && ip.row >= 0 && (NSUInteger)ip.row < self.jobs.count)
                    ? self.jobs[(NSUInteger)ip.row][@"id"] : nil;
                if ([rowID isKindOfClass:NSString.class] &&
                    [rowID isEqualToString:jobID]) {
                    visible.imageView.image = thumb;
                    visible.imageView.contentMode = UIViewContentModeScaleAspectFill;
                    [visible setNeedsLayout];
                }
            }
        });
    });
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath { return 76; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return tableView == self.historyPickerTable ? (NSInteger)self.historyEntries.count : (NSInteger)self.jobs.count;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"dub"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"dub"];
    BOOL picking = (tableView == self.historyPickerTable);
    NSDictionary *entry = picking ? self.historyEntries[(NSUInteger)indexPath.row] : nil;
    NSDictionary *job = picking ? entry[@"job"] : self.jobs[(NSUInteger)indexPath.row];
    NSString *language = [job[@"target_language"] isKindOfClass:NSString.class] ? job[@"target_language"] : @"?";
    NSString *status = [job[@"status"] isKindOfClass:NSString.class] ? job[@"status"] : @"unknown";
    cell.textLabel.text = [NSString stringWithFormat:@"%@ · %@", EZDubbingLanguageName(language), EZDubbingStatusName(status)];
    NSString *created = [job[@"created_at"] isKindOfClass:NSString.class] ? job[@"created_at"] : @"";
    NSString *recordedName = [self sourcesMap][job[@"id"]][@"name"];
    if (![recordedName isKindOfClass:NSString.class]) recordedName = nil;
    BOOL alreadyDubbed = [status isEqualToString:@"complete"];
    NSMutableString *detailText = [NSMutableString string];
    if (recordedName.length) [detailText appendFormat:@"%@ · ", recordedName];
    [detailText appendString:EZDubbingFriendlyDate(created)];
    if (picking) [detailText appendFormat:@" · %@", NSLocalizedString([entry[@"dubbed"] boolValue] ? @"EZDubbing.Dubbed" : @"EZDubbing.Original", nil)];
    if (alreadyDubbed) [detailText appendFormat:@" · ✓ %@", NSLocalizedString(@"EZDubbing.Dubbed", nil)];
    cell.detailTextLabel.text = detailText;
    cell.backgroundColor = UIColor.clearColor;
    cell.textLabel.textColor = [EZTheme primaryTextColor];
    cell.textLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    cell.detailTextLabel.textColor = [EZTheme secondaryTextColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    // Rounded 60x60 thumbnail slot; waveform placeholder until/unless a
    // video frame is available for this job.
    cell.imageView.layer.cornerRadius = 10;
    cell.imageView.layer.masksToBounds = YES;
    cell.imageView.backgroundColor = [EZTheme cardColor];
    cell.imageView.tintColor = [EZTheme secondaryTextColor];
    cell.imageView.contentMode = UIViewContentModeCenter;
    cell.imageView.image = [UIImage systemImageNamed:@"waveform"
                                  withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIFontWeightMedium]];
    NSString *jobID = [job[@"id"] isKindOfClass:NSString.class] ? job[@"id"] : nil;
    if (!picking && jobID.length) [self loadThumbForJob:jobID intoCell:cell];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (tableView == self.historyPickerTable) {
        NSURL *url = self.historyEntries[(NSUInteger)indexPath.row][@"url"];
        [self dismissViewControllerAnimated:YES completion:^{
            [self showDubTab:0];
            if (url) [self handleSourceURL:url];
        }];
        return;
    }
    if (self.busy) return;
    NSDictionary *job = self.jobs[(NSUInteger)indexPath.row];
    NSString *jobID = [job[@"id"] isKindOfClass:NSString.class] ? job[@"id"] : nil;
    if (!jobID.length) return;
    self.busy = YES;
    [[EZDubbingService sharedService] fetchStatus:jobID completion:^(NSDictionary *updated, NSError *error) {
        self.busy = NO;
        if (error) { [self alert:NSLocalizedString(@"EZDubbing.CouldNotRefresh", nil) message:error.localizedDescription]; return; }
        [self refresh];
        [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {}];
        NSString *status = [updated[@"status"] isKindOfClass:NSString.class] ? updated[@"status"] : @"unknown";
        if ([status isEqualToString:@"complete"]) { [self playJob:jobID]; return; }
        if ([status isEqualToString:@"failed"]) [self forgetSourceForJob:jobID];
        NSString *detail = [updated[@"error_text"] isKindOfClass:NSString.class] ? updated[@"error_text"] : nil;
        [self alert:NSLocalizedString(@"EZDubbing.DubbingStatus", nil) message:detail.length ? detail : [NSString stringWithFormat:NSLocalizedString(@"EZDubbing.StatusTapAgainLaterToCheck", nil), EZDubbingStatusName(status)]];
    }];
}

- (void)playJob:(NSString *)jobID {
    // A rebuilt video from an earlier play is reused without another download.
    NSURL *appSupport = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *cachedVideo = [[appSupport URLByAppendingPathComponent:@"EZDubbingOutputs" isDirectory:YES] URLByAppendingPathComponent:[jobID stringByAppendingPathExtension:@"mp4"]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:cachedVideo.path]) { [self presentCompareForJob:jobID dubbedURL:cachedVideo dubbedIsVideo:YES]; return; }
    self.busy = YES;
    [[EZDubbingService sharedService] fetchDownloadURL:jobID completion:^(NSURL *url, NSError *error) {
        if (error || !url) {
            self.busy = NO;
            // The server's export denial (402 export_requires_purchase)
            // gets the styled paywall, never a raw error alert.
            NSString *serverCode = error.userInfo[EZDubbingServerCodeKey];
            if ([serverCode isEqualToString:@"export_requires_purchase"]) {
                EZDubbingPresentExportPaywall(self);
                return;
            }
            [self alert:NSLocalizedString(@"EZDubbing.DownloadUnavailable", nil) message:error.localizedDescription ?: NSLocalizedString(@"EZDubbing.PleaseTryAgain", nil)];
            return;
        }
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
                if (copyError) { [self alert:NSLocalizedString(@"EZDubbing.DownloadFailed", nil) message:copyError.localizedDescription ?: NSLocalizedString(@"EZDubbing.PleaseTryAgain", nil)]; return; }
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
            self.messageLabel.text = NSLocalizedString(@"EZDubbing.RebuildingYourVideoWithTheDubbed", nil);
            BOOL removeWatermark = [entry[@"remove_watermark"]
                respondsToSelector:@selector(boolValue)] &&
                [entry[@"remove_watermark"] boolValue] &&
                [EZEntitlementManager shared].canRemoveWatermark;
            [EZDubbingAudioPreparer muxVideoURL:sourcePath
                                   withAudioURL:audioURL
                               watermarkEnabled:!removeWatermark
                                     completion:^(NSURL *outputURL, NSError *muxError) {
                self.busy = NO;
                if (outputURL) {
                    NSURL *outputs = [root URLByAppendingPathComponent:@"EZDubbingOutputs" isDirectory:YES];
                    [[NSFileManager defaultManager] createDirectoryAtURL:outputs withIntermediateDirectories:YES attributes:nil error:nil];
                    NSURL *cached = [outputs URLByAppendingPathComponent:[jobID stringByAppendingPathExtension:@"mp4"]];
                    [[NSFileManager defaultManager] removeItemAtURL:cached error:nil];
                    if ([[NSFileManager defaultManager] moveItemAtURL:outputURL toURL:cached error:nil]) {
                        // Source video stays on device for side-by-side
                        // comparison in History.
                        [self presentCompareForJob:jobID dubbedURL:cached dubbedIsVideo:YES];
                        return;
                    }
                }
                self.messageLabel.text = NSLocalizedString(@"EZDubbing.VideoRebuildFailedPlayingTheDubbed", nil);
                [self presentCompareForJob:jobID dubbedURL:audioURL dubbedIsVideo:NO];
            }];
            return;
        }
    }
    [self presentCompareForJob:jobID dubbedURL:audioURL dubbedIsVideo:NO];
}

- (void)presentCompareForJob:(NSString *)jobID dubbedURL:(NSURL *)dubbedURL dubbedIsVideo:(BOOL)dubbedIsVideo {
    NSDictionary *entry = [self sourcesMap][jobID];
    NSString *file = [entry[@"file"] isKindOfClass:NSString.class] ? entry[@"file"] : nil;
    NSURL *originalURL = nil;
    BOOL originalIsVideo = NO;
    if (file.length) {
        NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
        NSURL *path = [[root URLByAppendingPathComponent:@"EZDubbingSources" isDirectory:YES] URLByAppendingPathComponent:file];
        if ([[NSFileManager defaultManager] fileExistsAtPath:path.path]) {
            originalURL = path;
            originalIsVideo = [entry[@"kind"] isEqualToString:@"video"];
        }
    }
    NSString *language = nil;
    for (NSDictionary *job in self.jobs) {
        if ([job[@"id"] isEqualToString:jobID]) { language = [job[@"target_language"] isKindOfClass:NSString.class] ? job[@"target_language"] : nil; break; }
    }
    EZDubbingCompareViewController *compare = [[EZDubbingCompareViewController alloc] init];
    compare.originalURL = originalURL;
    compare.originalIsVideo = originalIsVideo;
    compare.dubbedURL = dubbedURL;
    compare.dubbedIsVideo = dubbedIsVideo;
    compare.heading = language.length ? EZDubbingLanguageName(language) : NSLocalizedString(@"EZDubbing.Dubbing", nil);
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:compare];
    navigation.navigationBar.standardAppearance = [EZTheme navigationBarAppearance];
    navigation.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    navigation.navigationBar.tintColor = [EZTheme goldColor];
    [self presentViewController:navigation animated:YES completion:nil];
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
    if (_wavURL) [[NSFileManager defaultManager] removeItemAtURL:_wavURL error:nil];
    if (_sourceCopyURL) [[NSFileManager defaultManager] removeItemAtURL:_sourceCopyURL error:nil];
}
@end
