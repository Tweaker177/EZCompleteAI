#import "BRSlotMachineViewController.h"
#import "EZAuthManager.h"
#import "EZRewardsManager.h"
#import "EZEntitlementManager.h"
#import "EZSupabaseConfig.h"
#import "EZAppErrorReporter.h"
#import "EZCoinStoreViewController.h"
#import "BRAssetSourceSheetViewController.h"
#import "BRAssetGenerationSheetViewController.h"
#import "BRSlotChatBar.h"
#import "BRWinGIFRecorder.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

static NSString *EZCommaBalance(NSInteger value) {
    static NSNumberFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSNumberFormatter new];
        formatter.numberStyle = NSNumberFormatterDecimalStyle;
        formatter.locale = [NSLocale currentLocale];
    });
    return [formatter stringFromNumber:@(value)] ?: [NSString stringWithFormat:@"%ld", (long)value];
}


static NSArray<NSString *> *BRSlotSymbols(void) {
    return @[@"cherry", @"bar", @"double_bar", @"triple_bar", @"bell", @"diamond", @"seven", @"brain"];
}
static NSDictionary<NSString *, NSString *> *BRSlotFallbackSymbols(void) {
    return @{ @"cherry": @"🍒", @"bar": @"▰", @"double_bar": @"▰▰", @"triple_bar": @"▰▰▰",
              @"bell": @"🔔", @"diamond": @"♦︎", @"seven": @"7", @"brain": @"🧠" };
}

// One color per winning line, so cycled lines are easy to tell apart.
static NSArray<NSArray<NSNumber *> *> *BRWinLinePalette(void) {
    return @[ @[@1.0, @0.77, @0.08],   // gold
              @[@1.0, @0.25, @0.55],   // pink
              @[@0.15, @0.85, @1.0],   // cyan
              @[@0.35, @1.0, @0.55],   // green
              @[@0.72, @0.45, @1.0] ]; // purple
}

@interface BRSlotOddsSheetViewController : UIViewController <UITableViewDataSource>
@property (nonatomic, copy) NSDictionary<NSString *, UIImage *> *symbolImages;
@property (nonatomic, strong) UITableView *tableView;
@end

@implementation BRSlotOddsSheetViewController
- (void)viewDidLoad { [super viewDidLoad]; self.view.backgroundColor = [UIColor colorWithRed:.07 green:.03 blue:.16 alpha:1]; self.modalPresentationStyle = UIModalPresentationPageSheet; UISheetPresentationController *sheet = self.sheetPresentationController; sheet.prefersGrabberVisible = YES; sheet.preferredCornerRadius = 24; sheet.detents = @[[UISheetPresentationControllerDetent mediumDetent], [UISheetPresentationControllerDetent largeDetent]];
    UILabel *title = [UILabel new]; title.text = NSLocalizedString(@"BRSlot.Odds.Title", nil); title.font = [UIFont systemFontOfSize:25 weight:UIFontWeightBlack]; title.textColor = [UIColor colorWithRed:1 green:.78 blue:.18 alpha:1]; title.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:title];
    UILabel *sub = [UILabel new]; sub.text = NSLocalizedString(@"BRSlot.Odds.Subtitle", nil); sub.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium]; sub.textColor = [UIColor colorWithWhite:.68 alpha:1]; sub.numberOfLines = 2; sub.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:sub];
    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped]; self.tableView.backgroundColor = UIColor.clearColor; self.tableView.dataSource = self; self.tableView.rowHeight = 56; self.tableView.separatorColor = [UIColor colorWithWhite:1 alpha:.08]; self.tableView.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:self.tableView];
    UILabel *footer = [UILabel new]; footer.text = NSLocalizedString(@"BRSlot.Odds.ClassicFooter", nil); footer.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium]; footer.textColor = [UIColor colorWithWhite:.62 alpha:1]; footer.numberOfLines = 0; footer.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:footer];
    [NSLayoutConstraint activateConstraints:@[[title.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:18], [title.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:22], [title.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-22], [sub.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:5], [sub.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [sub.trailingAnchor constraintEqualToAnchor:title.trailingAnchor], [self.tableView.topAnchor constraintEqualToAnchor:sub.bottomAnchor constant:9], [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor], [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor], [self.tableView.bottomAnchor constraintEqualToAnchor:footer.topAnchor constant:-7], [footer.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [footer.trailingAnchor constraintEqualToAnchor:title.trailingAnchor], [footer.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-14]]]; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return BRSlotSymbols().count; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path { static NSString *reuse = @"Odds"; UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:reuse]; NSString *symbol = BRSlotSymbols()[path.row]; UIImage *custom = self.symbolImages[symbol]; cell.backgroundColor = [UIColor colorWithWhite:1 alpha:.045]; cell.textLabel.text = [[symbol stringByReplacingOccurrencesOfString:@"_" withString:@" "] capitalizedString]; cell.textLabel.textColor = UIColor.whiteColor; cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold]; cell.detailTextLabel.text = @[@"13×", @"21×", @"37×", @"55×", @"75×", @"150×", @"300×", @"750×"][path.row]; cell.detailTextLabel.textColor = [UIColor colorWithRed:1 green:.78 blue:.18 alpha:1]; cell.detailTextLabel.font = [UIFont monospacedDigitSystemFontOfSize:16 weight:UIFontWeightBlack]; cell.imageView.backgroundColor = UIColor.whiteColor; cell.imageView.layer.cornerRadius = 6; cell.imageView.clipsToBounds = YES; if (custom) { cell.imageView.image = custom; cell.imageView.contentMode = UIViewContentModeScaleAspectFit; } else { UIGraphicsBeginImageContextWithOptions(CGSizeMake(34, 34), NO, 0); [BRSlotFallbackSymbols()[symbol] drawInRect:CGRectMake(0, 0, 34, 34) withAttributes:@{NSFontAttributeName:[UIFont systemFontOfSize:25]}]; UIImage *image = UIGraphicsGetImageFromCurrentImageContext(); UIGraphicsEndImageContext(); cell.imageView.image = image; } return cell; }
@end

/// Brain Rot-styled replacement for the stock action sheet used to select a
/// slot symbol. Keeping it here makes its imagery and naming share the slot
/// machine's single source of truth.
@interface BRSlotCustomizeSheetViewController : UIViewController
@property (nonatomic, copy) NSDictionary<NSString *, UIImage *> *symbolImages;
@property (nonatomic, copy) void (^symbolSelected)(NSString *symbol);
@property (nonatomic, copy) void (^symbolReset)(NSString *symbol);
@property (nonatomic, copy) dispatch_block_t resetSelected;
@end

@implementation BRSlotCustomizeSheetViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:.07 green:.03 blue:.16 alpha:1];
    self.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *sheet = self.sheetPresentationController;
    sheet.prefersGrabberVisible = YES; sheet.preferredCornerRadius = 24;
    sheet.detents = @[[UISheetPresentationControllerDetent mediumDetent], [UISheetPresentationControllerDetent largeDetent]];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem]; [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal]; close.tintColor = [UIColor colorWithWhite:.70 alpha:1]; [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside]; close.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:close];
    UILabel *title = [UILabel new]; title.text = NSLocalizedString(@"BRSlot.Customizer.ClassicTitle", nil); title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBlack]; title.textColor = UIColor.whiteColor; title.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:title];
    UILabel *subtitle = [UILabel new]; subtitle.text = NSLocalizedString(@"BRSlot.Customizer.ClassicSubtitle", nil); subtitle.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium]; subtitle.textColor = [UIColor colorWithWhite:.66 alpha:1]; subtitle.numberOfLines = 2; subtitle.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:subtitle];
    UIScrollView *scroll = [UIScrollView new]; scroll.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:scroll];
    UIView *content = [UIView new]; content.translatesAutoresizingMaskIntoConstraints = NO; [scroll addSubview:content];
    [NSLayoutConstraint activateConstraints:@[[close.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:10], [close.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20], [close.widthAnchor constraintEqualToConstant:30], [close.heightAnchor constraintEqualToConstant:30], [title.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:14], [title.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20], [title.trailingAnchor constraintEqualToAnchor:close.leadingAnchor constant:-12], [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:6], [subtitle.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [subtitle.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20], [scroll.topAnchor constraintEqualToAnchor:subtitle.bottomAnchor constant:16], [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor], [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor], [scroll.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor], [content.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor], [content.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor], [content.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor], [content.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor], [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]]];

    UIStackView *grid = [UIStackView new]; grid.axis = UILayoutConstraintAxisVertical; grid.spacing = 10; grid.translatesAutoresizingMaskIntoConstraints = NO; [content addSubview:grid];
    NSArray *symbols = BRSlotSymbols();
    for (NSInteger row = 0; row < 4; row++) { UIStackView *line = [UIStackView new]; line.axis = UILayoutConstraintAxisHorizontal; line.spacing = 10; line.distribution = UIStackViewDistributionFillEqually; for (NSInteger col = 0; col < 2; col++) { NSString *symbol = symbols[row * 2 + col]; [line addArrangedSubview:[self tileForSymbol:symbol]]; } [grid addArrangedSubview:line]; }
    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem]; [reset setTitle:NSLocalizedString(@"BRSlot.Customizer.ResetAll", nil) forState:UIControlStateNormal]; [reset setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal]; reset.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold]; reset.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:.10]; reset.layer.cornerRadius = 13; reset.layer.borderWidth = 1; reset.layer.borderColor = [[UIColor systemRedColor] colorWithAlphaComponent:.45].CGColor; [reset addTarget:self action:@selector(resetTapped) forControlEvents:UIControlEventTouchUpInside]; reset.translatesAutoresizingMaskIntoConstraints = NO; [content addSubview:reset];
    [NSLayoutConstraint activateConstraints:@[[grid.topAnchor constraintEqualToAnchor:content.topAnchor], [grid.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20], [grid.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20], [reset.topAnchor constraintEqualToAnchor:grid.bottomAnchor constant:18], [reset.leadingAnchor constraintEqualToAnchor:grid.leadingAnchor], [reset.trailingAnchor constraintEqualToAnchor:grid.trailingAnchor], [reset.heightAnchor constraintEqualToConstant:48], [reset.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20]]];
}

- (UIButton *)tileForSymbol:(NSString *)symbol {
    UIButton *tile = [UIButton buttonWithType:UIButtonTypeCustom]; tile.accessibilityIdentifier = symbol; tile.backgroundColor = [UIColor colorWithWhite:1 alpha:.055]; tile.layer.cornerRadius = 16; tile.layer.borderWidth = 1; tile.layer.borderColor = [[UIColor colorWithRed:1 green:.72 blue:.14 alpha:1] colorWithAlphaComponent:.42].CGColor; [tile addTarget:self action:@selector(symbolTapped:) forControlEvents:UIControlEventTouchUpInside];
    UIImageView *art = [UIImageView new]; art.contentMode = UIViewContentModeScaleAspectFit; art.translatesAutoresizingMaskIntoConstraints = NO; UIImage *custom = self.symbolImages[symbol]; art.image = custom; [tile addSubview:art];
    UILabel *fallback = [UILabel new]; fallback.text = custom ? @"" : BRSlotFallbackSymbols()[symbol]; fallback.font = [UIFont systemFontOfSize:28 weight:UIFontWeightBlack]; fallback.textColor = [UIColor colorWithRed:1 green:.77 blue:.18 alpha:1]; fallback.textAlignment = NSTextAlignmentCenter; fallback.translatesAutoresizingMaskIntoConstraints = NO; [tile addSubview:fallback];
    UILabel *name = [UILabel new]; name.text = [symbol stringByReplacingOccurrencesOfString:@"_" withString:@" "].capitalizedString; name.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold]; name.textColor = UIColor.whiteColor; name.translatesAutoresizingMaskIntoConstraints = NO; [tile addSubview:name];
    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem]; [reset setImage:[UIImage systemImageNamed:@"arrow.counterclockwise.circle.fill"] forState:UIControlStateNormal]; reset.tintColor = [UIColor colorWithRed:1 green:.55 blue:.25 alpha:1]; reset.accessibilityIdentifier = symbol; reset.hidden = (custom == nil); [reset addTarget:self action:@selector(resetSymbolTapped:) forControlEvents:UIControlEventTouchUpInside]; reset.translatesAutoresizingMaskIntoConstraints = NO; [tile addSubview:reset];
    [NSLayoutConstraint activateConstraints:@[[tile.heightAnchor constraintEqualToConstant:72], [art.leadingAnchor constraintEqualToAnchor:tile.leadingAnchor constant:11], [art.centerYAnchor constraintEqualToAnchor:tile.centerYAnchor], [art.widthAnchor constraintEqualToConstant:45], [art.heightAnchor constraintEqualToConstant:45], [fallback.leadingAnchor constraintEqualToAnchor:art.leadingAnchor], [fallback.centerYAnchor constraintEqualToAnchor:art.centerYAnchor], [fallback.widthAnchor constraintEqualToAnchor:art.widthAnchor], [fallback.heightAnchor constraintEqualToAnchor:art.heightAnchor], [name.leadingAnchor constraintEqualToAnchor:art.trailingAnchor constant:8], [name.trailingAnchor constraintEqualToAnchor:tile.trailingAnchor constant:-28], [name.centerYAnchor constraintEqualToAnchor:tile.centerYAnchor], [reset.trailingAnchor constraintEqualToAnchor:tile.trailingAnchor constant:-8], [reset.topAnchor constraintEqualToAnchor:tile.topAnchor constant:7], [reset.widthAnchor constraintEqualToConstant:22], [reset.heightAnchor constraintEqualToConstant:22]]];
    return tile;
}
- (void)symbolTapped:(UIButton *)sender { NSString *symbol = sender.accessibilityIdentifier; [self dismissViewControllerAnimated:YES completion:^{ if (self.symbolSelected) self.symbolSelected(symbol); }]; }
- (void)resetSymbolTapped:(UIButton *)sender { NSString *symbol = sender.accessibilityIdentifier; [self dismissViewControllerAnimated:YES completion:^{ if (self.symbolReset) self.symbolReset(symbol); }]; }
- (void)resetTapped { [self dismissViewControllerAnimated:YES completion:^{ if (self.resetSelected) self.resetSelected(); }]; }
- (void)closeTapped { [self dismissViewControllerAnimated:YES completion:nil]; }
@end

@interface BRSlotMachineViewController () <UIImagePickerControllerDelegate, UINavigationControllerDelegate, UIDocumentPickerDelegate, AVAudioPlayerDelegate>
@property (nonatomic, strong) BRWinGIFRecorder *winGIF;
@property (nonatomic, strong) NSMutableArray<NSMutableArray<UIImageView *> *> *reels;
@property (nonatomic, strong) UIView *machineView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIStackView *controlsStack;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *portraitConstraints, *landscapeConstraints;
@property (nonatomic, strong) NSLayoutConstraint *machineWidthConstraint;
@property (nonatomic) BOOL landscapeActive;
@property (nonatomic, strong) UILabel *balanceLabel;
@property (nonatomic, strong) BRSlotChatBar *chatBar;
@property (nonatomic, strong) UILabel *messageLabel;
@property (nonatomic, strong) UILabel *betLabel;
@property (nonatomic, strong) UIButton *spinButton;
@property (nonatomic, strong) UIButton *oddsButton;
@property (nonatomic, strong) UIButton *perLineButton;
@property (nonatomic, strong) UIButton *customizeButton;
@property (nonatomic, strong) UIView *leverKnob;
@property (nonatomic, strong) NSLayoutConstraint *leverKnobCenterY;
@property (nonatomic, strong) NSLayoutConstraint *machineLeadingConstraint;
@property (nonatomic, strong) NSLayoutConstraint *machineTrailingConstraint;
@property (nonatomic) NSInteger activeLineCount;
@property (nonatomic) NSInteger betPerLine;
@property (nonatomic) BOOL spinning, slamRequested, slamHold;
@property (nonatomic) NSInteger spinsToBust;
@property (nonatomic) BOOL autoSpinActive, spinHoldConsumed;
@property (nonatomic) NSUInteger autoSpinToken;
@property (nonatomic) NSInteger knownBalance;
@property (nonatomic) BOOL balanceChecked;
@property (nonatomic) NSInteger freeSpinsRemaining;
@property (nonatomic) NSInteger freeSpinSessionTotal; // Coins won across the current free-spin run, summed client-side from each free spin's own payout (the figure the ledger credits), mirroring the Penny machine. The server's free_spins_batch_total is NOT used: it can carry value from outside the run (a previous batch / the triggering spin), overstating the total.
@property (nonatomic, copy) NSString *pendingImageSymbol;
@property (nonatomic, strong) NSDictionary<NSString *, UIImage *> *customImages;
@property (nonatomic, strong) AVAudioPlayer *musicPlayer;
@property (nonatomic, strong) AVAudioPlayer *lossPlayer;
@property (nonatomic) BOOL musicPausedByBackground;
@property (nonatomic, strong) UIView *winOverlay;
@property (nonatomic) BOOL winningThemeActive;
@property (nonatomic) NSUInteger placeholderAnimationID;
@property (nonatomic) NSUInteger winLineCelebrationID;
@property (nonatomic, strong) UIView *jackpotBanner;
@property (nonatomic, strong) UILabel *jackpotBannerLabel;
@property (nonatomic) NSInteger progressiveJackpot;
@property (nonatomic, strong) NSTimer *jackpotRefreshTimer;
@property (nonatomic, strong) NSDictionary<NSString *, UIImage *> *importedThemeImages;
@property (nonatomic, strong) UIImage *importedRoomImage;
@property (nonatomic, copy) NSString *importedThemeTitle;
@end

@implementation BRSlotMachineViewController

- (instancetype)initWithBrainRotGameRecord:(BRGameRecord *)record {
    self = [super init];
    if (self) {
        NSMutableDictionary *images = [NSMutableDictionary dictionary];
        if (record.playerImage) images[@"brain"] = record.playerImage;
        if (record.enemyImage) images[@"seven"] = record.enemyImage;
        if (record.obstacleImage) images[@"cherry"] = record.obstacleImage;
        [images addEntriesFromDictionary:record.customAssetImages ?: @{}];
        _importedThemeImages = images;
        _importedRoomImage = record.backgroundImage;
        _importedThemeTitle = [record.themeTitle copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [EZRewardsManager.shared attachBoostIndicatorToView:self.view];

    // Auto-spin is foreground-only: if the app resigns active (device
    // lock, app switch, an incoming call) or enters the background, the
    // run stops and never resumes on its own — nobody should keep
    // wagering while they are not looking at the machine.
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(ez_stopAutoSpinOnBackground) name:UIApplicationWillResignActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(ez_stopAutoSpinOnBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_appDidEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_appDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_slotSoundSettingChanged) name:BRSlotSoundSettingChangedNotification object:nil];
    // One title per page: the big in-view heading is this screen's only title; no nav-bar duplicate.
    self.view.backgroundColor = [UIColor colorWithRed:0.045 green:0.025 blue:0.09 alpha:1];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    self.activeLineCount = 5; // lines fixed at max; no lines picker
    self.betPerLine = [[defaults objectForKey:@"BRSlotClassicBetPerLine"] isKindOfClass:NSNumber.class] ? MAX(1, MIN(5, [defaults integerForKey:@"BRSlotClassicBetPerLine"])) : 1;
    self.customImages = self.importedThemeImages.count ? self.importedThemeImages : [self loadCustomImages];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:[self slotNavigationButtonWithTitle:NSLocalizedString(@"BRSlot.Navigation.Back", nil) action:@selector(backTapped)]];
    // Odds lives in the controls row, not the nav bar.
    [self buildUI];
    [self refreshBalance];
    [self setupAudio];
    [self updateFreeSpinsUI];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // Resume a win theme paused by backgrounding while this machine was
    // covered, so it can finish and end the celebration; otherwise the
    // looping theme takes over.
    if (!self.musicPlayer.isPlaying) {
        if (self.winningThemeActive && self.musicPlayer && BRSlotSoundEnabled()) {
            self.musicPausedByBackground = NO;
            [self.musicPlayer play];
        } else {
            [self playTheme:@"brainrot-theme1"];
        }
    }
    [self refreshProgressiveJackpot]; if (!self.jackpotRefreshTimer) self.jackpotRefreshTimer = [NSTimer scheduledTimerWithTimeInterval:30 target:self selector:@selector(refreshProgressiveJackpot) userInfo:nil repeats:YES]; [self refreshBalance]; if (!self.chatBar) { self.chatBar = [[BRSlotChatBar alloc] initWithRoomID:@"brainrot-classic"]; self.chatBar.hostViewController = self; [self.chatBar attachToView:self.view]; } [self.chatBar start];
}
- (void)viewDidLayoutSubviews { [super viewDidLayoutSubviews];
    BOOL landscape = CGRectGetWidth(self.view.bounds) > CGRectGetHeight(self.view.bounds);
    if (landscape) {
        // Square machine: side is the smaller of the width left between
        // the rails (plus the lever) and safeH-56, floored at 180.
        CGSize safeSize = self.view.safeAreaLayoutGuide.layoutFrame.size;
        CGFloat side = MAX(180, MIN(safeSize.width - 352, safeSize.height - 56));
        if (fabs(self.machineWidthConstraint.constant - side) > .5) self.machineWidthConstraint.constant = side;
    }
    if (landscape != self.landscapeActive) {
        self.landscapeActive = landscape;
        if (landscape) {
            [NSLayoutConstraint deactivateConstraints:self.portraitConstraints];
            [NSLayoutConstraint activateConstraints:self.landscapeConstraints];
            self.controlsStack.axis = UILayoutConstraintAxisVertical;
            // No squeezing in the rails: a fixed landscape title size,
            // and every label wraps to another line at full size
            // instead of shrinking (balance included, over the betting
            // controls). The jackpot sits still in the left rail and
            // wraps at full size; the balance stays over the controls.
            self.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBlack];
            self.titleLabel.numberOfLines = 0;
            self.titleLabel.adjustsFontSizeToFitWidth = NO;
            self.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
            self.messageLabel.numberOfLines = 0;
            self.messageLabel.lineBreakMode = NSLineBreakByWordWrapping;
            self.jackpotBannerLabel.numberOfLines = 0;
            self.jackpotBannerLabel.adjustsFontSizeToFitWidth = NO;
            self.jackpotBannerLabel.lineBreakMode = NSLineBreakByWordWrapping;
            self.jackpotBannerLabel.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightBlack];
            self.balanceLabel.textAlignment = NSTextAlignmentCenter;
            self.balanceLabel.numberOfLines = 2;
            self.balanceLabel.adjustsFontSizeToFitWidth = NO;
            self.balanceLabel.lineBreakMode = NSLineBreakByWordWrapping;
            self.customizeButton.titleLabel.numberOfLines = 0;
            self.customizeButton.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
            // Bet/odds/max titles fit the 168pt rail at full size;
            // disabled buttons keep their gradient and a readable
            // title instead of the washed-out system dimming.
            for (UIView *arranged in self.controlsStack.arrangedSubviews) { UIButton *button = (UIButton *)arranged;
                button.titleLabel.adjustsFontSizeToFitWidth = NO;
                [button setTitleColor:[UIColor colorWithWhite:1 alpha:.75] forState:UIControlStateDisabled];
                [button setBackgroundImage:[button backgroundImageForState:UIControlStateNormal] forState:UIControlStateDisabled];
            }
            [self.spinButton setTitleColor:[UIColor colorWithWhite:1 alpha:.75] forState:UIControlStateDisabled];
            [self.spinButton setBackgroundImage:[self.spinButton backgroundImageForState:UIControlStateNormal] forState:UIControlStateDisabled];
            [self.customizeButton setTitleColor:[[UIColor colorWithRed:1 green:.78 blue:.18 alpha:1] colorWithAlphaComponent:.8] forState:UIControlStateDisabled];
            [self.messageLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisVertical];
        } else {
            [NSLayoutConstraint deactivateConstraints:self.landscapeConstraints];
            [NSLayoutConstraint activateConstraints:self.portraitConstraints];
            self.controlsStack.axis = UILayoutConstraintAxisHorizontal;
            self.titleLabel.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBlack];
            self.titleLabel.numberOfLines = 1;
            self.titleLabel.adjustsFontSizeToFitWidth = YES;
            self.titleLabel.minimumScaleFactor = .55;
            self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            self.messageLabel.numberOfLines = 2;
            self.messageLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            self.jackpotBannerLabel.numberOfLines = 1;
            self.jackpotBannerLabel.adjustsFontSizeToFitWidth = YES;
            self.jackpotBannerLabel.minimumScaleFactor = .65;
            self.jackpotBannerLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            self.jackpotBannerLabel.font = [UIFont monospacedSystemFontOfSize:16 weight:UIFontWeightBlack];
            self.balanceLabel.textAlignment = NSTextAlignmentRight;
            self.balanceLabel.numberOfLines = 1;
            self.balanceLabel.adjustsFontSizeToFitWidth = YES;
            self.balanceLabel.minimumScaleFactor = .6;
            self.balanceLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            self.customizeButton.titleLabel.numberOfLines = 1;
            self.customizeButton.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            for (UIView *arranged in self.controlsStack.arrangedSubviews) { UIButton *button = (UIButton *)arranged;
                button.titleLabel.adjustsFontSizeToFitWidth = YES;
                button.titleLabel.minimumScaleFactor = .5;
                [button setTitleColor:nil forState:UIControlStateDisabled];
                [button setBackgroundImage:nil forState:UIControlStateDisabled];
            }
            [self.spinButton setTitleColor:nil forState:UIControlStateDisabled];
            [self.spinButton setBackgroundImage:nil forState:UIControlStateDisabled];
            [self.customizeButton setTitleColor:nil forState:UIControlStateDisabled];
            [self.messageLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisVertical];
        }
    }
    if (landscape) return;
    // Keep the game usable on short safe areas (including Display Zoom or a
    // tweak that reduces usable height) without changing tall-device layout.
    CGFloat availableHeight = CGRectGetHeight(self.view.safeAreaLayoutGuide.layoutFrame);
    CGFloat naturalMachineWidth = MAX(0, CGRectGetWidth(self.view.bounds) - 44);
    CGFloat compactMachineWidth = MAX(230, availableHeight - 350);
    CGFloat targetWidth = MIN(naturalMachineWidth, compactMachineWidth);
    CGFloat inset = MAX(22, (CGRectGetWidth(self.view.bounds) - targetWidth) / 2.0);
    if (fabs(self.machineLeadingConstraint.constant - inset) > .5) {
        self.machineLeadingConstraint.constant = inset;
        self.machineTrailingConstraint.constant = -inset;
    }
}
// The win recorder only resets when actually leaving, like the other machines: presenting the store or another full-screen sheet over a celebration must not kill the capture or take the Save Win pill away.
- (void)viewWillDisappear:(BOOL)animated { [super viewWillDisappear:animated]; [self.jackpotRefreshTimer invalidate]; self.jackpotRefreshTimer = nil; self.autoSpinActive = NO; self.autoSpinToken++; [self clearWinningLineHighlights]; if (self.isMovingFromParentViewController || self.isBeingDismissed || self.navigationController.isBeingDismissed) { [_winGIF reset]; self.musicPausedByBackground = NO; [self.musicPlayer stop]; self.musicPlayer = nil; [self.chatBar stop]; } }

- (void)buildUI {
    if (self.importedRoomImage) { UIImageView *room = [[UIImageView alloc] initWithImage:self.importedRoomImage]; room.frame = self.view.bounds; room.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight; room.contentMode = UIViewContentModeScaleAspectFill; room.alpha = .22; [self.view insertSubview:room atIndex:0]; }
    UILabel *title = [UILabel new]; title.text = self.importedThemeTitle.length ? [NSString stringWithFormat:@"\U0001F9E0  %@  \U0001F9E0", self.importedThemeTitle.uppercaseString] : NSLocalizedString(@"BRSlot.Classic.Heading", nil);
    title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBlack]; title.adjustsFontSizeToFitWidth = YES; title.minimumScaleFactor = .55; title.textColor = [UIColor colorWithRed:1 green:.78 blue:.18 alpha:1];
    title.textAlignment = NSTextAlignmentCenter; title.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:title]; self.titleLabel = title;
    self.balanceLabel = [UILabel new]; self.balanceLabel.text = NSLocalizedString(@"BRSlot.Balance.Loading", nil); self.balanceLabel.font = [UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightBold]; self.balanceLabel.textColor = UIColor.whiteColor; self.balanceLabel.textAlignment = NSTextAlignmentRight; self.balanceLabel.shadowColor = [UIColor colorWithWhite:0 alpha:.85]; self.balanceLabel.shadowOffset = CGSizeMake(0, 1); self.balanceLabel.adjustsFontSizeToFitWidth = YES; self.balanceLabel.minimumScaleFactor = .6; self.balanceLabel.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:self.balanceLabel];
    self.jackpotBanner = [UIView new]; self.jackpotBanner.backgroundColor = [UIColor colorWithRed:.52 green:.08 blue:.34 alpha:1]; self.jackpotBanner.layer.cornerRadius = 10; self.jackpotBanner.layer.borderWidth = 1; self.jackpotBanner.layer.borderColor = [UIColor colorWithRed:1 green:.76 blue:.14 alpha:.9].CGColor; self.jackpotBanner.clipsToBounds = YES; self.jackpotBanner.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:self.jackpotBanner];
    self.jackpotBannerLabel = [UILabel new]; self.jackpotBannerLabel.font = [UIFont monospacedSystemFontOfSize:16 weight:UIFontWeightBlack]; self.jackpotBannerLabel.textAlignment = NSTextAlignmentCenter; self.jackpotBannerLabel.textColor = [UIColor colorWithRed:1 green:.84 blue:.2 alpha:1]; self.jackpotBannerLabel.text = NSLocalizedString(@"BRSlot.Classic.JackpotLoading", nil); self.jackpotBannerLabel.adjustsFontSizeToFitWidth = YES; self.jackpotBannerLabel.minimumScaleFactor = .65; self.jackpotBannerLabel.translatesAutoresizingMaskIntoConstraints = NO; [self.jackpotBanner addSubview:self.jackpotBannerLabel];

    UIView *machine = [UIView new]; machine.backgroundColor = [UIColor colorWithRed:.28 green:.08 blue:.42 alpha:1]; machine.layer.cornerRadius = 24; machine.layer.borderWidth = 3; machine.layer.borderColor = [UIColor colorWithRed:1 green:.7 blue:.12 alpha:1].CGColor; machine.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:machine]; self.machineView = machine;
    UIView *lever = [UIView new]; lever.backgroundColor = [UIColor colorWithRed:.10 green:.03 blue:.18 alpha:1]; lever.layer.cornerRadius = 17; lever.layer.borderWidth = 2; lever.layer.borderColor = [UIColor colorWithRed:1 green:.72 blue:.12 alpha:1].CGColor; lever.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:lever];
    UIView *shaft = [UIView new]; shaft.backgroundColor = [UIColor colorWithRed:1 green:.72 blue:.12 alpha:1]; shaft.layer.cornerRadius = 3; shaft.translatesAutoresizingMaskIntoConstraints = NO; [lever addSubview:shaft];
    self.leverKnob = [UIView new]; self.leverKnob.backgroundColor = [UIColor colorWithRed:.9 green:.12 blue:.32 alpha:1]; self.leverKnob.layer.cornerRadius = 16; self.leverKnob.layer.borderWidth = 2; self.leverKnob.layer.borderColor = UIColor.whiteColor.CGColor; self.leverKnob.translatesAutoresizingMaskIntoConstraints = NO; [lever addSubview:self.leverKnob];
    UILabel *bolt = [UILabel new]; bolt.text = @"⚡"; bolt.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBlack]; bolt.textAlignment = NSTextAlignmentCenter; bolt.frame = self.leverKnob.bounds; bolt.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight; [self.leverKnob addSubview:bolt];
    [self.leverKnob addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pullLever:)]]; self.leverKnob.userInteractionEnabled = YES;
    self.leverKnobCenterY = [self.leverKnob.centerYAnchor constraintEqualToAnchor:lever.centerYAnchor];
    [NSLayoutConstraint activateConstraints:@[[shaft.centerXAnchor constraintEqualToAnchor:lever.centerXAnchor], [shaft.centerYAnchor constraintEqualToAnchor:lever.centerYAnchor], [shaft.widthAnchor constraintEqualToConstant:6], [shaft.heightAnchor constraintEqualToConstant:76], [self.leverKnob.centerXAnchor constraintEqualToAnchor:lever.centerXAnchor], self.leverKnobCenterY, [self.leverKnob.widthAnchor constraintEqualToConstant:32], [self.leverKnob.heightAnchor constraintEqualToConstant:32]]];
    UIStackView *reelStack = [[UIStackView alloc] init]; reelStack.axis = UILayoutConstraintAxisHorizontal; reelStack.distribution = UIStackViewDistributionFillEqually; reelStack.spacing = 8; reelStack.translatesAutoresizingMaskIntoConstraints = NO; [machine addSubview:reelStack];
    self.reels = [NSMutableArray array]; NSArray *initial = @[@"cherry", @"bell", @"seven", @"bar", @"diamond", @"brain", @"double_bar", @"triple_bar", @"cherry"];
    for (NSInteger col = 0; col < 3; col++) { UIStackView *column = [UIStackView new]; column.axis = UILayoutConstraintAxisVertical; column.distribution = UIStackViewDistributionFillEqually; column.spacing = 6; NSMutableArray *views = [NSMutableArray array]; for (NSInteger row = 0; row < 3; row++) { UIImageView *slot = [self slotView]; [self setSymbol:initial[col * 3 + row] onView:slot]; [column addArrangedSubview:slot]; [views addObject:slot]; } [self.reels addObject:views]; [reelStack addArrangedSubview:column]; }
    [NSLayoutConstraint activateConstraints:@[[reelStack.topAnchor constraintEqualToAnchor:machine.topAnchor constant:15], [reelStack.bottomAnchor constraintEqualToAnchor:machine.bottomAnchor constant:-15], [reelStack.leadingAnchor constraintEqualToAnchor:machine.leadingAnchor constant:15], [reelStack.trailingAnchor constraintEqualToAnchor:machine.trailingAnchor constant:-15]]];

    self.messageLabel = [UILabel new]; self.messageLabel.text = NSLocalizedString(@"BRSlot.Classic.Description", nil); self.messageLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold]; self.messageLabel.textColor = [UIColor colorWithWhite:.8 alpha:1]; self.messageLabel.textAlignment = NSTextAlignmentCenter; self.messageLabel.numberOfLines = 2; self.messageLabel.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:self.messageLabel];
    UIButton *odds = [self controlButton:NSLocalizedString(@"BRSlot.Navigation.Odds", nil) color:[UIColor systemIndigoColor] action:@selector(showOdds)]; self.oddsButton = odds;
    UIButton *perLine = [self controlButton:NSLocalizedString(@"BRSlot.Control.BetPerLine", nil) color:[UIColor colorWithRed:.08 green:.55 blue:.62 alpha:1] action:@selector(cycleBetPerLine)]; self.perLineButton = perLine; [self setPerLineButtonTitle:perLine];
    UIButton *maxBet = [self controlButton:NSLocalizedString(@"BRSlot.Classic.MaxBet", nil) color:[UIColor colorWithRed:.53 green:.18 blue:.72 alpha:1] action:@selector(maxBet)]; maxBet.titleLabel.numberOfLines = 2; maxBet.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.customizeButton = [UIButton buttonWithType:UIButtonTypeSystem]; [self.customizeButton setTitle:NSLocalizedString(@"BRSlot.Customize", nil) forState:UIControlStateNormal]; [self.customizeButton setTitleColor:[UIColor colorWithRed:1 green:.78 blue:.18 alpha:1] forState:UIControlStateNormal]; self.customizeButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold]; [self.customizeButton addTarget:self action:@selector(customize) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *controls = [[UIStackView alloc] initWithArrangedSubviews:@[perLine, odds, maxBet]]; controls.axis = UILayoutConstraintAxisHorizontal; controls.distribution = UIStackViewDistributionFillEqually; controls.spacing = 9; controls.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:controls]; self.controlsStack = controls;
    self.spinButton = [self controlButton:NSLocalizedString(@"BRSlot.Control.Spin", nil) color:[UIColor colorWithRed:.86 green:.12 blue:.35 alpha:1] action:@selector(spin)]; self.spinButton.titleLabel.font = [UIFont systemFontOfSize:21 weight:UIFontWeightBlack]; self.spinButton.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:self.spinButton];
    UILongPressGestureRecognizer *spinHold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(spinHeld:)]; spinHold.minimumPressDuration = 1.0; [self.spinButton addGestureRecognizer:spinHold];
    self.customizeButton.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:self.customizeButton];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    self.machineLeadingConstraint = [machine.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:22]; self.machineTrailingConstraint = [machine.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-22];
    // Always-active: machine aspect, reel internals (above), the lever
    // attachment and the jackpot label's vertical centring, in both
    // orientations.
    [NSLayoutConstraint activateConstraints:@[
      [machine.heightAnchor constraintEqualToAnchor:machine.widthAnchor multiplier:1.0],
      [lever.leadingAnchor constraintEqualToAnchor:machine.trailingAnchor constant:-14], [lever.centerYAnchor constraintEqualToAnchor:machine.centerYAnchor], [lever.widthAnchor constraintEqualToConstant:34], [lever.heightAnchor constraintEqualToConstant:108],
      [self.jackpotBannerLabel.centerYAnchor constraintEqualToAnchor:self.jackpotBanner.centerYAnchor], [self.jackpotBannerLabel.centerXAnchor constraintEqualToAnchor:self.jackpotBanner.centerXAnchor],
      [self.jackpotBannerLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.jackpotBanner.leadingAnchor constant:10], [self.jackpotBannerLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.jackpotBanner.trailingAnchor constant:-10]
    ]];
    // Portrait: jackpot pill static and centred where the balance
    // used to sit, right under the title; the balance moves down to
    // just above the top-right reel, right-aligned with that reel.
    self.portraitConstraints = @[
      [title.topAnchor constraintEqualToAnchor:safe.topAnchor constant:18], [title.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12], [title.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
      [self.jackpotBanner.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:9], [self.jackpotBanner.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:18], [self.jackpotBanner.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-18], [self.jackpotBanner.heightAnchor constraintEqualToConstant:34],
      [self.balanceLabel.topAnchor constraintEqualToAnchor:self.jackpotBanner.bottomAnchor constant:6], [self.balanceLabel.trailingAnchor constraintEqualToAnchor:machine.trailingAnchor constant:-15], [self.balanceLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:safe.leadingAnchor constant:18],
      [machine.topAnchor constraintEqualToAnchor:self.balanceLabel.bottomAnchor constant:6], self.machineLeadingConstraint, self.machineTrailingConstraint,
      [self.messageLabel.topAnchor constraintEqualToAnchor:machine.bottomAnchor constant:16], [self.messageLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20], [self.messageLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
      [self.customizeButton.topAnchor constraintEqualToAnchor:self.messageLabel.bottomAnchor constant:4], [self.customizeButton.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
      [controls.topAnchor constraintEqualToAnchor:self.customizeButton.bottomAnchor constant:7], [controls.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:18], [controls.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-18], [controls.heightAnchor constraintEqualToConstant:53],
      [self.spinButton.topAnchor constraintEqualToAnchor:controls.bottomAnchor constant:10], [self.spinButton.leadingAnchor constraintEqualToAnchor:controls.leadingAnchor], [self.spinButton.trailingAnchor constraintEqualToAnchor:controls.trailingAnchor], [self.spinButton.heightAnchor constraintEqualToConstant:50]
    ];
    // Landscape: 140pt left rail at safe+8, square machine centred
    // between the rails (shifted left for the lever), 168pt right rail
    // at safe-8 with the balance over the controls stacked over Spin;
    // rail bottoms sit at safe-52, clear of the 44pt chat reserve. The
    // rails are wide enough that no label has to shrink: text wraps
    // to a second line at full size.
    self.machineWidthConstraint = [machine.widthAnchor constraintEqualToConstant:180];
    NSLayoutConstraint *controlsHeight = [controls.heightAnchor constraintEqualToConstant:156];
    controlsHeight.priority = 999;
    self.landscapeConstraints = @[
      [title.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8], [title.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8], [title.widthAnchor constraintEqualToConstant:140],
      [self.balanceLabel.bottomAnchor constraintEqualToAnchor:controls.topAnchor constant:-8], [self.balanceLabel.leadingAnchor constraintEqualToAnchor:controls.leadingAnchor], [self.balanceLabel.trailingAnchor constraintEqualToAnchor:controls.trailingAnchor], [self.balanceLabel.topAnchor constraintGreaterThanOrEqualToAnchor:safe.topAnchor constant:4],
      [self.jackpotBanner.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:10], [self.jackpotBanner.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [self.jackpotBanner.trailingAnchor constraintEqualToAnchor:title.trailingAnchor], [self.jackpotBanner.heightAnchor constraintEqualToConstant:56],
      [self.messageLabel.topAnchor constraintEqualToAnchor:self.jackpotBanner.bottomAnchor constant:10], [self.messageLabel.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [self.messageLabel.trailingAnchor constraintEqualToAnchor:title.trailingAnchor], [self.messageLabel.bottomAnchor constraintEqualToAnchor:self.customizeButton.topAnchor constant:-4],
      [self.customizeButton.centerXAnchor constraintEqualToAnchor:title.centerXAnchor], [self.customizeButton.widthAnchor constraintEqualToAnchor:title.widthAnchor], [self.customizeButton.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-52],
      [machine.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor constant:-19], [machine.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor constant:-20], self.machineWidthConstraint,
      [controls.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8], [controls.widthAnchor constraintEqualToConstant:168], controlsHeight, [controls.bottomAnchor constraintEqualToAnchor:self.spinButton.topAnchor constant:-8],
      [self.spinButton.leadingAnchor constraintEqualToAnchor:controls.leadingAnchor], [self.spinButton.trailingAnchor constraintEqualToAnchor:controls.trailingAnchor], [self.spinButton.heightAnchor constraintEqualToConstant:64], [self.spinButton.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-52]
    ];
    [NSLayoutConstraint activateConstraints:self.portraitConstraints];
}

- (UIImageView *)slotView { UIImageView *v = [UIImageView new]; v.backgroundColor = [UIColor colorWithWhite:1 alpha:.96]; v.contentMode = UIViewContentModeScaleAspectFit; v.layer.cornerRadius = 8; v.clipsToBounds = YES; v.accessibilityLabel = NSLocalizedString(@"BRSlotMachine.SlotSymbol", nil); return v; }
- (UIButton *)controlButton:(NSString *)title color:(UIColor *)color action:(SEL)action { UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem]; [b setTitle:title forState:UIControlStateNormal]; [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal]; b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold]; b.titleLabel.numberOfLines = 2; b.titleLabel.textAlignment = NSTextAlignmentCenter; b.titleLabel.adjustsFontSizeToFitWidth = YES; b.titleLabel.minimumScaleFactor = .5; b.backgroundColor = color; b.layer.cornerRadius = 13; [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside]; [BRSlotChrome applyToButton:b baseColor:color]; return b; }
- (NSInteger)currentWager { return self.activeLineCount * self.betPerLine; }
- (void)pullLever:(UIPanGestureRecognizer *)pan { CGFloat delta = [pan translationInView:self.view].y; self.leverKnobCenterY.constant = MAX(-34, MIN(34, delta)); if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) { BOOL pulled = fabs(delta) > 24; [UIView animateWithDuration:.18 animations:^{ self.leverKnobCenterY.constant = 0; [self.view layoutIfNeeded]; }]; if (pulled) [self spin]; } }
- (void)setPerLineButtonTitle:(UIButton *)button { [button setTitle:[NSString stringWithFormat:NSLocalizedString(@"BRSlot.Control.BetPerLineValue", nil), (long)self.betPerLine] forState:UIControlStateNormal]; button.titleLabel.numberOfLines = 2; button.titleLabel.textAlignment = NSTextAlignmentCenter; }

- (UIButton *)slotNavigationButtonWithTitle:(NSString *)title action:(SEL)action { UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem]; [button setTitle:title forState:UIControlStateNormal]; [button setTitleColor:[UIColor colorWithRed:1 green:.79 blue:.18 alpha:1] forState:UIControlStateNormal]; button.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBlack]; button.backgroundColor = [UIColor colorWithRed:.18 green:.06 blue:.29 alpha:1]; button.layer.cornerRadius = 11; button.layer.borderWidth = 1; button.layer.borderColor = [UIColor colorWithRed:1 green:.75 blue:.14 alpha:1].CGColor; button.contentEdgeInsets = UIEdgeInsetsMake(0, 12, 0, 12); [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside]; [button sizeToFit]; button.frame = CGRectMake(0, 0, MAX(60, CGRectGetWidth(button.bounds) + 24), 38); [BRSlotChrome applyToButton:button baseColor:[UIColor colorWithRed:.18 green:.06 blue:.29 alpha:1]]; return button; }
- (void)backTapped { [self.navigationController popViewControllerAnimated:YES]; }

- (void)refreshBalance { [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) { if (!self.spinning) { self.knownBalance = balance; self.balanceChecked = YES; } self.balanceLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Balance.Value", nil), EZCommaBalance(balance)]; }]; [self refreshProgressiveJackpot]; }
- (void)refreshProgressiveJackpot { if (!EZAuthManager.shared.isLoggedIn) return; [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *error) { if (!token) return; NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/ez-slot-spin"]]]; r.HTTPMethod = @"POST"; [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"]; [r setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"]; [r setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"]; r.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{ @"action": @"jackpot_status" } options:0 error:nil]; [[[NSURLSession sharedSession] dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) { NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil; dispatch_async(dispatch_get_main_queue(), ^{ if (![json isKindOfClass:NSDictionary.class]) return; id amount = json[@"progressive_jackpot"]; if ([amount isKindOfClass:NSNumber.class] && [amount integerValue] > 0) [self updateProgressiveBanner:[amount integerValue]]; id freeSpins = json[@"free_spins_remaining"]; self.freeSpinsRemaining = [freeSpins isKindOfClass:NSNumber.class] ? [freeSpins integerValue] : 0; [self restoreBonusStateIfNeeded]; [self updateFreeSpinsUI]; }); }] resume]; }]; }

#pragma mark Bonus bet-shape persistence

/// Remaining free spins live server-side, but the bet shape they were won
/// at and the session total were ivars only: leaving mid-bonus reset the
/// shape to 5x1 and the free spins played at the wrong bet. Persist both,
/// account-scoped; cleared when the bonus completes.
- (NSString *)bonusStateKey {
    NSString *uid = EZAuthManager.shared.userId;
    return uid.length ? [@"BRSlotClassic.bonusState." stringByAppendingString:uid] : nil;
}
- (void)saveBonusState {
    NSString *key = [self bonusStateKey]; if (!key) return;
    if (self.freeSpinsRemaining <= 0) { [NSUserDefaults.standardUserDefaults removeObjectForKey:key]; return; }
    [NSUserDefaults.standardUserDefaults setObject:@{ @"lines": @(self.activeLineCount), @"betPerLine": @(self.betPerLine), @"sessionTotal": @(self.freeSpinSessionTotal) } forKey:key];
}
- (void)restoreBonusStateIfNeeded {
    NSString *key = [self bonusStateKey]; if (!key || self.freeSpinsRemaining <= 0) return;
    NSDictionary *saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:key];
    if (![saved isKindOfClass:NSDictionary.class]) return;
    NSInteger lines = [saved[@"lines"] respondsToSelector:@selector(integerValue)] ? [saved[@"lines"] integerValue] : 0;
    NSInteger bet = [saved[@"betPerLine"] respondsToSelector:@selector(integerValue)] ? [saved[@"betPerLine"] integerValue] : 0;
    if (lines >= 1 && lines <= 5) self.activeLineCount = lines;
    if (bet >= 1 && bet <= 5) self.betPerLine = bet;
    self.freeSpinSessionTotal = MAX(0, [saved[@"sessionTotal"] respondsToSelector:@selector(integerValue)] ? [saved[@"sessionTotal"] integerValue] : 0);
    [self setPerLineButtonTitle:self.perLineButton];
}

- (void)updateFreeSpinsUI {
    if (self.freeSpinsRemaining > 0) {
        [self.spinButton setTitle:[NSString stringWithFormat:NSLocalizedString(@"BRSlot.Classic.FreeSpin", nil), (long)self.freeSpinsRemaining] forState:UIControlStateNormal];
        self.spinButton.backgroundColor = [UIColor colorWithRed:.15 green:.62 blue:.35 alpha:1];
        self.messageLabel.text = NSLocalizedString(@"BRSlot.FreeSpin.NoWager", nil);
        self.messageLabel.textColor = [UIColor colorWithRed:.45 green:1 blue:.6 alpha:1];
    } else {
        [self.spinButton setTitle:NSLocalizedString(@"BRSlot.Control.Spin", nil) forState:UIControlStateNormal];
        self.spinButton.backgroundColor = [UIColor colorWithRed:.86 green:.12 blue:.35 alpha:1];
        self.activeLineCount = 5;
    }
    BOOL bonusLocked = self.freeSpinsRemaining > 0;
    self.perLineButton.enabled = !bonusLocked;
    self.perLineButton.alpha = bonusLocked ? .45 : 1;
    if (self.autoSpinActive) [self.spinButton setTitle:NSLocalizedStringWithDefaultValue(@"BRSlot.Classic.AutoSpin.Stop", nil, NSBundle.mainBundle, @"STOP", nil) forState:UIControlStateNormal];
}
- (void)updateProgressiveBanner:(NSInteger)amount { if (amount <= 0) return; self.progressiveJackpot = amount; self.jackpotBannerLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Classic.Jackpot", nil), EZCommaBalance(amount)]; }
- (void)cycleBetPerLine { if (self.spinning || self.slamHold || self.freeSpinsRemaining > 0) return; self.betPerLine = self.betPerLine % 5 + 1; [NSUserDefaults.standardUserDefaults setInteger:self.betPerLine forKey:@"BRSlotClassicBetPerLine"]; [self setPerLineButtonTitle:self.perLineButton]; [self checkBalanceSilently]; }
- (void)maxBet { if (self.spinning || self.slamHold || self.freeSpinsRemaining > 0) return; self.activeLineCount = 5; self.betPerLine = 5; [NSUserDefaults.standardUserDefaults setInteger:self.activeLineCount forKey:@"BRSlotClassicLines"]; [NSUserDefaults.standardUserDefaults setInteger:self.betPerLine forKey:@"BRSlotClassicBetPerLine"]; [self setPerLineButtonTitle:self.perLineButton]; [self checkBalanceSilently]; [self spin]; }

// Silent balance verification: refreshes the cached balance the spin path
// trusts. Runs on screen entry paths and whenever the bet changes; never
// blocks a spin and never puts a "checking" message on screen.
- (void)checkBalanceSilently {
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        if (self.spinning) return;
        self.knownBalance = balance; self.balanceChecked = YES;
        self.balanceLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Balance.Value", nil), EZCommaBalance(balance)];
    }];
}

- (void)spin {
    if (self.slamHold) return;   // final result is showing; taps do not restart it
    [BRSlotChrome finishAndDismissWinCountUpInView:self.view];
    if (self.spinHoldConsumed) { self.spinHoldConsumed = NO; return; }   // the release of the hold that started auto-spin
    if (self.autoSpinActive) { [self stopAutoSpin]; return; }            // a tap while auto-spinning stops it; the spin in flight finishes
    if (self.spinning) { self.slamRequested = YES; return; }             // tap while spinning: settle, hold result 1s, respin
    [self fireSpin];
}

/// Holding SPIN for a second starts auto-spin; tapping SPIN again stops
/// it. Auto-spin fires spins back to back — free spins first while any
/// remain, then paid spins — and stops on a tap, on leaving, on a spin
/// error, and when the balance cannot cover the bet.
- (void)spinHeld:(UILongPressGestureRecognizer *)press {
    if (press.state != UIGestureRecognizerStateBegan) return;
    if (self.spinning || self.slamHold || self.autoSpinActive) return;
    self.spinHoldConsumed = YES;
    self.autoSpinActive = YES;
    [self updateFreeSpinsUI];
    self.messageLabel.text = NSLocalizedStringWithDefaultValue(@"BRSlot.Classic.AutoSpin.On", nil, NSBundle.mainBundle, @"Auto-spin on — tap SPIN to stop", nil);
    self.messageLabel.textColor = [UIColor colorWithRed:.45 green:1 blue:.6 alpha:1];
    [self autoSpinNext];
}

- (void)ez_stopAutoSpinOnBackground {
    [self stopAutoSpin];
}

- (void)stopAutoSpin {
    if (!self.autoSpinActive) return;
    self.autoSpinActive = NO;
    self.autoSpinToken++;
    [self updateFreeSpinsUI];
    self.messageLabel.text = NSLocalizedStringWithDefaultValue(@"BRSlot.Classic.AutoSpin.Off", nil, NSBundle.mainBundle, @"Auto-spin off", nil);
    self.messageLabel.textColor = [UIColor colorWithWhite:.8 alpha:1];
}

- (void)scheduleAutoSpinNext {
    NSUInteger token = ++self.autoSpinToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.autoSpinToken != token || !self.autoSpinActive || self.spinning || !self.view.window) return;
        [self autoSpinNext];
    });
}

- (void)autoSpinNext {
    if (!self.autoSpinActive || self.spinning) return;
    if (self.freeSpinsRemaining == 0 && self.balanceChecked && self.knownBalance < self.currentWager) {
        [self stopAutoSpin];
        self.messageLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Classic.NeedCoins", nil), (long)self.currentWager];
        self.messageLabel.textColor = [UIColor systemOrangeColor];
        [self presentCoinStoreForSlotWager:self.currentWager balance:self.knownBalance];
        return;
    }
    [self fireSpin];
}

- (void)fireSpin {
    if (self.spinning) return;
    [BRSlotChrome finishAndDismissWinCountUpInView:self.view];
    if (!EZAuthManager.shared.isLoggedIn) { [self alert:NSLocalizedString(@"BRSlot.Error.SignInTitle", nil) message:NSLocalizedString(@"BRSlot.Error.SignInToSpin", nil)]; return; }
    if (self.freeSpinsRemaining > 0) {
        self.spinning = YES; self.spinButton.enabled = YES; self.customizeButton.enabled = NO;
        self.messageLabel.text = NSLocalizedString(@"BRSlot.Classic.SpinningFree", nil);
        [self beginConfirmedSpinWithWager:0];
        return;
    }
    // Balance fast path (mirrors Plunder Bay): a balance verified on entry,
    // after the last settled spin, or on the last bet change is trusted, so
    // the spin fires immediately. The Edge Function still enforces the
    // balance atomically; the cache only prevents a misleading "spin"
    // animation when the selected wager cannot be placed in the first place.
    NSInteger wager = self.currentWager;
    if (self.balanceChecked) {
        if (self.knownBalance < wager) {
            self.messageLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Classic.NeedCoins", nil), (long)wager];
            self.messageLabel.textColor = [UIColor systemOrangeColor];
            [self presentCoinStoreForSlotWager:wager balance:self.knownBalance];
            return;
        }
        self.spinning = YES; self.spinButton.enabled = YES; self.customizeButton.enabled = NO;
        [self beginConfirmedSpinWithWager:wager];
        return;
    }
    NSNumber *cachedBalance = EZEntitlementManager.shared.coinBalance;
    if (cachedBalance) {
        self.knownBalance = cachedBalance.integerValue;
        self.spinsToBust = wager > 0 ? self.knownBalance / wager : 0;
        if (self.spinsToBust > 1) {
            self.balanceChecked = YES;
            self.spinning = YES; self.spinButton.enabled = YES; self.customizeButton.enabled = NO;
            [self beginConfirmedSpinWithWager:wager];
            return;
        }
    }
    self.spinning = YES; self.spinButton.enabled = YES; self.customizeButton.enabled = NO;
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        self.knownBalance = balance; self.balanceChecked = YES;
        self.balanceLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Balance.Value", nil), EZCommaBalance(balance)];
        if (balance < wager) {
            self.spinning = NO; self.spinButton.enabled = YES; self.customizeButton.enabled = YES;
            self.autoSpinActive = NO; [self updateFreeSpinsUI];
            self.messageLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Classic.NeedCoins", nil), (long)wager];
            self.messageLabel.textColor = [UIColor systemOrangeColor];
            [self presentCoinStoreForSlotWager:wager balance:balance];
            return;
        }
        [self beginConfirmedSpinWithWager:wager];
    }];
}

/// Presented over Slots (rather than navigating away) so buying coins feels
/// like topping up the same machine. viewDidAppear refreshes the balance when
/// this sheet is dismissed.
- (void)presentCoinStoreForSlotWager:(NSInteger)wager balance:(NSInteger)balance {
    if (self.presentedViewController) return;
    EZCoinStoreViewController *store = [EZCoinStoreViewController new];
    store.showLowCoinsWarning = YES;
    store.triggeringFeatureName = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Classic.StoreFeature", nil), (long)wager];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:store];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (nav.sheetPresentationController) {
        nav.sheetPresentationController.detents = @[[UISheetPresentationControllerDetent mediumDetent], [UISheetPresentationControllerDetent largeDetent]];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
    }
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)beginConfirmedSpinWithWager:(NSInteger)wager {

    [self stopWinCelebration];
    [self playTheme:@"brainrot-theme1"];
    self.placeholderAnimationID += 1;
    self.messageLabel.text = NSLocalizedString(@"BRSlot.Spinning", nil); self.messageLabel.textColor = [UIColor colorWithWhite:.8 alpha:1]; [self clearWinningLineHighlights]; [self animatePlaceholders];
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *authError) {
        if (!token) { [self finishWithError:NSLocalizedString(@"BRSlot.Error.SessionExpired", nil)]; return; }
        NSURL *url = [NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/ez-slot-spin"]]; NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url]; r.HTTPMethod = @"POST"; r.timeoutInterval = 20; [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"]; [r setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"]; [r setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"]; r.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{ @"wager": @(wager), @"lines": @(self.activeLineCount), @"bet_per_line": @(self.betPerLine) } options:0 error:nil];
        [[[NSURLSession sharedSession] dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) { dispatch_async(dispatch_get_main_queue(), ^{ NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil; if (error || ![json isKindOfClass:NSDictionary.class] || ![json[@"reels"] isKindOfClass:NSArray.class]) { [EZAppErrorReporter reportSource:@"classic" code:@"spin_failed" message:json[@"reason"] ?: json[@"error"] ?: error.localizedDescription]; [self finishWithError:json[@"reason"] ?: json[@"error"] ?: NSLocalizedString(@"BRSlotMachine.SpinCouldNotBeCompletedYour", nil)]; return; } [self reveal:json]; }); }] resume];
    }];
}

- (void)animatePlaceholders { NSUInteger animationID = self.placeholderAnimationID; NSArray *symbols = BRSlotSymbols(); for (NSInteger tick = 0; tick < 5; tick++) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(tick * .12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (!self.spinning || self.placeholderAnimationID != animationID) return; for (NSArray *col in self.reels) for (UIImageView *v in col) [self setSymbol:symbols[arc4random_uniform((u_int32_t)symbols.count)] onView:v]; }); }
- (void)reveal:(NSDictionary *)json { self.placeholderAnimationID += 1; NSArray *matrix = json[@"reels"]; if (matrix.count != 3) { [EZAppErrorReporter reportSource:@"classic" code:@"invalid_spin" message:@"Invalid spin result"]; [self finishWithError:NSLocalizedString(@"BRSlot.Error.InvalidSpin", nil)]; return; } for (NSInteger col = 0; col < 3; col++) { NSArray *column = matrix[col]; if (![column isKindOfClass:NSArray.class] || column.count != 3) { [EZAppErrorReporter reportSource:@"classic" code:@"invalid_spin" message:@"Invalid spin result"]; [self finishWithError:NSLocalizedString(@"BRSlot.Error.InvalidSpin", nil)]; return; } dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((self.slamRequested ? 0 : .15 * col) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ for (NSInteger row = 0; row < 3; row++) [self setSymbol:column[row] onView:self.reels[col][row]]; }); }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((self.slamRequested ? 0 : .58) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ NSInteger payout = [json[@"payout"] integerValue]; [EZRewardsManager.shared syncSoon]; NSInteger balance = [json[@"balance"] integerValue]; NSInteger net = [json[@"net"] integerValue]; BOOL jackpot = [json[@"is_jackpot"] boolValue]; id progressiveAmount = json[@"progressive_jackpot"]; if ([progressiveAmount isKindOfClass:NSNumber.class] && [progressiveAmount integerValue] > 0) [self updateProgressiveBanner:[progressiveAmount integerValue]];
        BOOL isFreeSpin = [json[@"is_free_spin"] boolValue];
        if (isFreeSpin) self.freeSpinSessionTotal += payout;
        if (isFreeSpin) { self.freeSpinsRemaining = [json[@"free_spins_remaining"] integerValue]; [self saveBonusState]; [self updateFreeSpinsUI]; }
        [self highlightWinningLines:json[@"winning_lines"]]; [EZEntitlementManager.shared applyKnownBalance:balance]; self.knownBalance = balance; self.balanceChecked = YES; self.balanceLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Balance.Value", nil), EZCommaBalance(balance)]; long winLineCount = json[@"win_lines"] ? [json[@"win_lines"] integerValue] : 1; self.messageLabel.text = payout > 0 ? [NSString stringWithFormat:NSLocalizedString(winLineCount == 1 ? @"BRSlot.Win.LineResultOne" : @"BRSlot.Win.LineResult", nil), (long)payout, (long)net, winLineCount] : [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Win.NoWin", nil), (long)self.currentWager]; self.messageLabel.textColor = payout > 0 ? [UIColor colorWithRed:.3 green:1 blue:.58 alpha:1] : [UIColor colorWithWhite:.8 alpha:1]; if (payout > 0) { [self playTheme:@"brainrot-theme2"]; [self eruptCoinsForPayout:payout jackpot:jackpot]; if (jackpot || payout >= 20 * MAX(1, self.currentWager)) [self.winGIF captureCelebration]; } else { [self playLossSound]; [self playTheme:@"brainrot-theme1"]; }
        if ([json[@"pity_bonus_granted"] boolValue]) { NSInteger pitySpins = [json[@"pity_spins"] integerValue]; self.freeSpinsRemaining = json[@"free_spins_remaining"] ? [json[@"free_spins_remaining"] integerValue] : self.freeSpinsRemaining + pitySpins; [self saveBonusState]; [self updateFreeSpinsUI]; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self presentPitySpinsPopupWithCount:pitySpins]; }); }
        else if (!isFreeSpin && [json[@"free_spins_remaining"] integerValue] > 0) { self.freeSpinsRemaining = [json[@"free_spins_remaining"] integerValue]; [self saveBonusState]; [self updateFreeSpinsUI]; }
        else if (isFreeSpin && self.freeSpinsRemaining == 0 && self.freeSpinSessionTotal > 0) { NSInteger total = self.freeSpinSessionTotal; self.freeSpinSessionTotal = 0; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(.75 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self celebrateCompletedFreeSpinsWithTotal:total]; }); }
        self.spinning = NO; self.spinButton.enabled = YES; self.customizeButton.enabled = YES; if (self.autoSpinActive) [self scheduleAutoSpinNext];
        if (self.slamRequested) {
            self.slamRequested = NO;
            if (!isFreeSpin && self.freeSpinsRemaining == 0 && !self.autoSpinActive) {
                // Final result stays on screen a full second before the
                // respin; extra taps during the hold are ignored.
                self.slamHold = YES;
                __weak typeof(self) weakSelf = self;
                NSTimeInterval slamDeadline = NSDate.date.timeIntervalSince1970 + 1.0;   // dispatch_after suspends in the background; a stale hold must not fire a paid spin on return
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf || !strongSelf.slamHold) return;
                    strongSelf.slamHold = NO;
                    if (NSDate.date.timeIntervalSince1970 <= slamDeadline + 0.5 && strongSelf.view.window && !strongSelf.presentedViewController && !strongSelf.spinning && !strongSelf.autoSpinActive) [strongSelf fireSpin];
                });
            }
        } }); }

- (void)celebrateCompletedFreeSpinsWithTotal:(NSInteger)total {
    if (total >= 20 * MAX(1, self.currentWager)) [self.winGIF captureCelebration];
    [self stopWinCelebration];
    self.winningThemeActive = YES;
    [self playTheme:@"brainrot-theme2"];
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds]; overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight; overlay.backgroundColor = [UIColor colorWithRed:1 green:.68 blue:.05 alpha:.16]; overlay.userInteractionEnabled = NO; self.winOverlay = overlay; [self.view addSubview:overlay];
    CGFloat cardY = CGRectGetMinY(self.view.safeAreaLayoutGuide.layoutFrame) + 10;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(20, cardY, self.view.bounds.size.width - 40, 116)]; card.backgroundColor = [UIColor colorWithRed:.14 green:.025 blue:.25 alpha:.97]; card.layer.cornerRadius = 22; card.layer.borderWidth = 2; card.layer.borderColor = [UIColor colorWithRed:1 green:.82 blue:.12 alpha:1].CGColor; card.layer.shadowColor = UIColor.blackColor.CGColor; card.layer.shadowOpacity = .7; card.layer.shadowRadius = 16; card.layer.shadowOffset = CGSizeMake(0, 8); [overlay addSubview:card];
    UILabel *label = [UILabel new]; label.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlotMachine.FreeSpinsCompleteNtotalWonLd", nil), (long)total]; label.numberOfLines = 2; label.textAlignment = NSTextAlignmentCenter; label.font = [UIFont systemFontOfSize:25 weight:UIFontWeightBlack]; label.textColor = [UIColor colorWithRed:1 green:.83 blue:.12 alpha:1]; label.shadowColor = UIColor.blackColor; label.shadowOffset = CGSizeMake(2, 3); label.frame = card.bounds; label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight; [card addSubview:label];
    card.transform = CGAffineTransformMakeScale(.5, .5); card.alpha = 0; [UIView animateWithDuration:.3 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{ card.alpha = 1; card.transform = CGAffineTransformIdentity; } completion:nil];
    [self launchCoinWaveOnOverlay:overlay];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self launchCoinWaveOnOverlay:overlay]; });
}

- (void)presentPitySpinsPopupWithCount:(NSInteger)count {
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:.55];
    [self.view addSubview:overlay];

    UIView *card = [UIView new];
    card.backgroundColor = [UIColor colorWithRed:.12 green:.025 blue:.23 alpha:.97];
    card.layer.cornerRadius = 22; card.layer.borderWidth = 2;
    card.layer.borderColor = [UIColor colorWithRed:1 green:.78 blue:.16 alpha:1].CGColor;
    card.layer.shadowColor = UIColor.blackColor.CGColor; card.layer.shadowOpacity = .6;
    card.layer.shadowRadius = 16; card.layer.shadowOffset = CGSizeMake(0, 8);
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:card];

    UILabel *title = [UILabel new];
    title.text = NSLocalizedString(@"BRSlot.Pity.Title", nil);
    title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBlack];
    title.textColor = [UIColor colorWithRed:1 green:.82 blue:.12 alpha:1];
    title.textAlignment = NSTextAlignmentCenter; title.numberOfLines = 0;
    title.translatesAutoresizingMaskIntoConstraints = NO; [card addSubview:title];

    UILabel *body = [UILabel new];
    body.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Pity.Body", nil), (long)count];
    body.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    body.textColor = [UIColor colorWithWhite:.82 alpha:1];
    body.textAlignment = NSTextAlignmentCenter; body.numberOfLines = 0;
    body.translatesAutoresizingMaskIntoConstraints = NO; [card addSubview:body];

    UIButton *dismiss = [UIButton buttonWithType:UIButtonTypeSystem];
    [dismiss setTitle:NSLocalizedString(@"BRSlot.Pity.Action", nil) forState:UIControlStateNormal];
    [dismiss setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    dismiss.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    dismiss.backgroundColor = [UIColor colorWithRed:.86 green:.12 blue:.35 alpha:1];
    dismiss.layer.cornerRadius = 14;
    [dismiss addTarget:self action:@selector(dismissPitySpinsPopup:) forControlEvents:UIControlEventTouchUpInside];
    dismiss.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:dismiss];
    objc_setAssociatedObject(dismiss, @selector(presentPitySpinsPopupWithCount:), overlay, OBJC_ASSOCIATION_RETAIN);

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        [card.leadingAnchor constraintEqualToAnchor:overlay.leadingAnchor constant:32],
        [card.trailingAnchor constraintEqualToAnchor:overlay.trailingAnchor constant:-32],
        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:26],
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:22],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-22],
        [body.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:10],
        [body.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [body.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [dismiss.topAnchor constraintEqualToAnchor:body.bottomAnchor constant:22],
        [dismiss.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [dismiss.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [dismiss.heightAnchor constraintEqualToConstant:48],
        [dismiss.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-24],
    ]];

    card.transform = CGAffineTransformMakeScale(.7, .7); card.alpha = 0; overlay.alpha = 0;
    [UIView animateWithDuration:.3 delay:0 usingSpringWithDamping:.72 initialSpringVelocity:.4 options:0 animations:^{
        overlay.alpha = 1; card.alpha = 1; card.transform = CGAffineTransformIdentity;
    } completion:nil];
}
- (void)dismissPitySpinsPopup:(UIButton *)sender {
    UIView *overlay = objc_getAssociatedObject(sender, @selector(presentPitySpinsPopupWithCount:));
    [UIView animateWithDuration:.2 animations:^{ overlay.alpha = 0; } completion:^(BOOL finished) { [overlay removeFromSuperview]; }];
}

- (void)clearWinningLineHighlights {
    // Bumping the ID cancels any celebration cycle still scheduled.
    self.winLineCelebrationID += 1;
    for (NSArray *column in self.reels) for (UIImageView *tile in column) {
        [tile.layer removeAllAnimations];
        tile.transform = CGAffineTransformIdentity;
        tile.backgroundColor = [UIColor colorWithWhite:1 alpha:.96];
        tile.layer.borderWidth = 0;
        tile.layer.borderColor = nil;
    }
}
- (void)highlightWinningLines:(NSArray *)lines {
    [self clearWinningLineHighlights];
    NSMutableArray<NSArray<NSNumber *> *> *parsed = [NSMutableArray array];
    for (NSDictionary *line in lines) {
        if (![line isKindOfClass:NSDictionary.class]) continue;
        NSArray *rows = [line[@"rows"] isKindOfClass:NSArray.class] ? line[@"rows"] : @[];
        if (rows.count != 3) continue;
        BOOL valid = YES;
        for (id row in rows) if (![row isKindOfClass:NSNumber.class] || [row integerValue] < 0 || [row integerValue] > 2) valid = NO;
        if (valid) [parsed addObject:rows];
    }
    if (!parsed.count) return;
    // A few passes through the lines: more lines, fewer passes, so the
    // whole show stays in the same few-seconds range.
    NSInteger passes = parsed.count <= 2 ? 4 : parsed.count <= 4 ? 3 : 2;
    [self showWinningLineStep:0 ofLines:parsed passes:passes celebrationID:self.winLineCelebrationID];
}

// Shows ONE winning line at a time — colored border, tinted tiles, and a
// staggered pop on its symbols — then moves to the next line, pass after
// pass. After the final pass every winning line stays lit at once, each
// in its own color (the end state the old static highlight produced),
// until the next spin clears them.
- (void)showWinningLineStep:(NSInteger)step ofLines:(NSArray<NSArray<NSNumber *> *> *)lines passes:(NSInteger)passes celebrationID:(NSUInteger)celebrationID {
    if (celebrationID != self.winLineCelebrationID) return;
    if (step >= (NSInteger)lines.count * passes) {
        for (NSInteger i = 0; i < (NSInteger)lines.count; i++) [self applyWinningLineHighlight:lines[i] colorIndex:i celebrate:NO];
        return;
    }
    // Reset the tiles without the public clear — that would bump the ID
    // and cancel this cycle.
    for (NSArray *column in self.reels) for (UIImageView *tile in column) {
        tile.layer.borderWidth = 0;
        tile.layer.borderColor = nil;
        tile.backgroundColor = [UIColor colorWithWhite:1 alpha:.96];
        tile.transform = CGAffineTransformIdentity;
    }
    NSInteger lineIndex = step % (NSInteger)lines.count;
    [self applyWinningLineHighlight:lines[lineIndex] colorIndex:lineIndex celebrate:YES];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self showWinningLineStep:step + 1 ofLines:lines passes:passes celebrationID:celebrationID];
    });
}

- (void)applyWinningLineHighlight:(NSArray<NSNumber *> *)rows colorIndex:(NSInteger)colorIndex celebrate:(BOOL)celebrate {
    NSArray<NSArray<NSNumber *> *> *palette = BRWinLinePalette();
    NSArray<NSNumber *> *rgb = palette[(NSUInteger)(colorIndex % (NSInteger)palette.count)];
    UIColor *border = [UIColor colorWithRed:rgb[0].doubleValue green:rgb[1].doubleValue blue:rgb[2].doubleValue alpha:1];
    UIColor *tint = [UIColor colorWithRed:rgb[0].doubleValue * .28 + .72 green:rgb[1].doubleValue * .28 + .72 blue:rgb[2].doubleValue * .28 + .72 alpha:1];
    for (NSInteger col = 0; col < 3; col++) {
        UIImageView *tile = self.reels[col][rows[col].integerValue];
        tile.layer.borderWidth = 3.5;
        tile.layer.borderColor = border.CGColor;
        tile.backgroundColor = tint;
        if (!celebrate) continue;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(col * 0.13 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:.22 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{ tile.transform = CGAffineTransformMakeScale(1.22, 1.22); } completion:^(BOOL finished) {
                [UIView animateWithDuration:.5 delay:0 usingSpringWithDamping:.5 initialSpringVelocity:.35 options:0 animations:^{ tile.transform = CGAffineTransformIdentity; } completion:nil];
            }];
        });
    }
}

#pragma mark - Win celebration and audio

- (void)setupAudio {
    NSError *error = nil;
    // Playback + MixWithOthers: slot audio layers over whatever is already
    // playing (the shared EZMediaPlayerManager owns the session and the Now
    // Playing controls). The old Ambient category stripped background
    // playback and the lock-screen / Control Center controls from the music.
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&error];
    [[AVAudioSession sharedInstance] setActive:YES error:&error];
    NSURL *lossURL = [[NSBundle mainBundle] URLForResource:@"hurt-player" withExtension:@"m4a" subdirectory:@"sounds"];
    if (!lossURL) lossURL = [[NSBundle mainBundle] URLForResource:@"hurt-player" withExtension:@"aiff" subdirectory:@"sounds"];
    if (!lossURL) lossURL = [[NSBundle mainBundle] URLForResource:@"hurt-player" withExtension:@"aiff"];
    if (lossURL) { self.lossPlayer = [[AVAudioPlayer alloc] initWithContentsOfURL:lossURL error:nil]; self.lossPlayer.volume = .72; [self.lossPlayer prepareToPlay]; }
}

- (void)br_slotSoundSettingChanged { if (BRSlotSoundEnabled()) return; self.musicPausedByBackground = NO; [self.musicPlayer stop]; self.musicPlayer = nil; [self.lossPlayer stop]; }
// The Playback audio session (and the app's audio background mode, kept
// for music) would otherwise keep the classic theme looping on the lock
// screen. Pause the music when the app backgrounds and resume it on
// return if this machine is still on screen, matching the other slots.
- (void)br_appDidEnterBackground {
    // Preserve a theme queued while the app was resigning active: it has
    // not started yet, so isPlaying is NO even though it must resume.
    self.musicPausedByBackground = self.musicPausedByBackground || self.musicPlayer.isPlaying;
    [self.musicPlayer pause];
    [self.lossPlayer stop];
}
- (void)br_appDidBecomeActive {
    if (!self.musicPausedByBackground) return;
    self.musicPausedByBackground = NO;
    if (!self.view.window || !BRSlotSoundEnabled()) return;
    [self.musicPlayer play];
}
- (void)playTheme:(NSString *)name {
    if (!BRSlotSoundEnabled()) return;
    // A spin result can land after the app has backgrounded; set the
    // theme up but hold playback until the app is active again, so the
    // win theme still finishes (and ends the celebration) on return.
    BOOL appActive = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    if ([self.musicPlayer.url.lastPathComponent isEqualToString:[name stringByAppendingString:@".mp3"]]) {
        if (!appActive) self.musicPausedByBackground = YES;
        else if (!self.musicPlayer.isPlaying) {
            self.musicPausedByBackground = NO;
            [self.musicPlayer play];
        }
        return;
    }
    NSURL *url = [[NSBundle mainBundle] URLForResource:name withExtension:@"mp3" subdirectory:@"sounds"];
    if (!url) url = [[NSBundle mainBundle] URLForResource:name withExtension:@"mp3"];
    if (!url) return;
    [self.musicPlayer stop];
    self.musicPlayer = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil];
    self.musicPlayer.delegate = self;
    self.musicPlayer.numberOfLoops = [name isEqualToString:@"brainrot-theme2"] ? 0 : -1;
    self.musicPlayer.volume = .32; [self.musicPlayer prepareToPlay];
    if (appActive) {
        self.musicPausedByBackground = NO;
        [self.musicPlayer play];
    } else {
        self.musicPausedByBackground = YES;
    }
}

- (void)playLossSound { if (!BRSlotSoundEnabled() || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return; [self.lossPlayer stop]; self.lossPlayer.currentTime = 0; [self.lossPlayer play]; }

- (void)eruptCoinsForPayout:(NSInteger)payout jackpot:(BOOL)jackpot {
    [self stopWinCelebration];
    self.winningThemeActive = YES;
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds]; overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight; overlay.backgroundColor = UIColor.clearColor; overlay.userInteractionEnabled = NO; self.winOverlay = overlay; [self.view addSubview:overlay];
    UIView *winCard = [BRSlotChrome winCountUpWithTitle:jackpot ? NSLocalizedString(@"BRSlot.Win.Jackpot", nil) : NSLocalizedString(@"BRSlot.Win.Winner", nil) amount:payout width:self.view.bounds.size.width - 32];
    winCard.frame = [BRSlotChrome winCountUpFrameInView:self.view overView:self.machineView];
    [overlay addSubview:winCard];
    [overlay bringSubviewToFront:winCard]; winCard.transform = CGAffineTransformMakeScale(.55, .55); winCard.alpha = 0; [UIView animateWithDuration:.45 delay:0 usingSpringWithDamping:.55 initialSpringVelocity:.8 options:0 animations:^{ winCard.alpha = 1; winCard.transform = CGAffineTransformIdentity; } completion:nil];
    [self launchCoinWaveOnOverlay:overlay];
}

- (void)launchCoinWaveOnOverlay:(UIView *)overlay {
    if (!self.winningThemeActive || self.winOverlay != overlay) return;
    UIImage *coin = [UIImage imageNamed:@"EZCoin"]; CGFloat baseX = CGRectGetMidX(overlay.bounds), baseY = CGRectGetMaxY(overlay.bounds) - 55;
    for (NSInteger i = 0; i < 38; i++) { UIImageView *particle = [[UIImageView alloc] initWithImage:coin]; particle.contentMode = UIViewContentModeScaleAspectFit; particle.backgroundColor = coin ? UIColor.clearColor : [UIColor colorWithRed:1 green:.75 blue:.08 alpha:1]; particle.layer.cornerRadius = 14; particle.clipsToBounds = YES; CGFloat size = 18 + arc4random_uniform(18); particle.frame = CGRectMake(baseX - size/2, baseY, size, size); [overlay addSubview:particle]; CGFloat targetX = baseX + ((NSInteger)arc4random_uniform(340) - 170); CGFloat targetY = 55 + arc4random_uniform((uint32_t)MAX(80, overlay.bounds.size.height * .52)); CGFloat delay = (arc4random_uniform(12) / 100.0); [UIView animateKeyframesWithDuration:1.25 delay:delay options:UIViewKeyframeAnimationOptionCalculationModeCubic animations:^{ [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:.44 animations:^{ particle.center = CGPointMake(targetX, targetY); particle.transform = CGAffineTransformMakeRotation((CGFloat)(arc4random_uniform(8) * M_PI_4)); }]; [UIView addKeyframeWithRelativeStartTime:.44 relativeDuration:.56 animations:^{ particle.center = CGPointMake(targetX + ((NSInteger)arc4random_uniform(90) - 45), CGRectGetMaxY(overlay.bounds) + size); particle.alpha = 0; }]; } completion:^(BOOL finished) { [particle removeFromSuperview]; }]; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self launchCoinWaveOnOverlay:overlay]; });
}

- (void)stopWinCelebration { self.winningThemeActive = NO; [self.winOverlay.layer removeAllAnimations]; [self.winOverlay removeFromSuperview]; self.winOverlay = nil; }

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    if (player != self.musicPlayer || !self.winningThemeActive) return;
    [self stopWinCelebration];
    [self playTheme:@"brainrot-theme1"];
}
- (void)finishWithError:(NSString *)message { self.slamRequested = NO; self.slamHold = NO; self.balanceChecked = NO; self.autoSpinActive = NO; self.autoSpinToken++; self.spinning = NO; self.spinButton.enabled = YES; self.customizeButton.enabled = YES; self.messageLabel.text = message; [self updateFreeSpinsUI]; [self refreshBalance]; }

- (void)setSymbol:(NSString *)symbol onView:(UIImageView *)view { view.accessibilityIdentifier = symbol; UIImage *custom = self.customImages[symbol]; if (custom) { [[view viewWithTag:77] removeFromSuperview]; view.image = custom; return; } view.image = nil; UILabel *old = [view viewWithTag:77]; [old removeFromSuperview]; UILabel *label = [UILabel new]; label.tag = 77; label.text = BRSlotFallbackSymbols()[symbol] ?: @"?"; label.font = [UIFont systemFontOfSize:[symbol isEqual:@"seven"] ? 52 : 38 weight:UIFontWeightBlack]; label.textColor = [symbol isEqual:@"seven"] ? [UIColor redColor] : [UIColor colorWithRed:.18 green:.1 blue:.28 alpha:1]; label.textAlignment = NSTextAlignmentCenter; label.frame = view.bounds; label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight; [view addSubview:label]; }

- (void)customize { BRSlotCustomizeSheetViewController *sheet = [BRSlotCustomizeSheetViewController new]; sheet.symbolImages = self.customImages; __weak typeof(self) weakSelf = self; sheet.symbolSelected = ^(NSString *symbol) { [weakSelf presentSourceOptionsForSymbol:symbol]; }; sheet.symbolReset = ^(NSString *symbol) { [weakSelf resetCustomSymbol:symbol]; }; sheet.resetSelected = ^{ typeof(self) self = weakSelf; if (!self) return; [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"BRSlotCustomImages"]; self.customImages = @{}; [self redrawSymbols]; }; [self presentViewController:sheet animated:YES completion:nil]; }
- (void)presentSourceOptionsForSymbol:(NSString *)symbol { self.pendingImageSymbol = symbol; NSString *name = [[symbol stringByReplacingOccurrencesOfString:@"_" withString:@" "] capitalizedString]; __weak typeof(self) weakSelf = self; BRAssetSourceSheetViewController *sheet = [BRAssetSourceSheetViewController sheetForAssetDisplayName:name currentStateLabel:self.customImages[symbol] ? NSLocalizedString(@"BRSlot.Customizer.CustomImage", nil) : NSLocalizedString(@"BRSlot.Customizer.BuiltInClassic", nil) hasCustomAsset:(self.customImages[symbol] != nil) completion:^(BRAssetSourceOption option) { [weakSelf handleSourceOption:option]; }]; [self presentViewController:sheet animated:YES completion:nil]; }
- (void)handleSourceOption:(BRAssetSourceOption)option { if (option == BRAssetSourceOptionUploadPhoto) { UIImagePickerController *picker = [UIImagePickerController new]; picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary; picker.delegate = self; [self presentViewController:picker animated:YES completion:nil]; return; } if (option == BRAssetSourceOptionUploadFile) { UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeImage]]; picker.delegate = self; picker.allowsMultipleSelection = NO; [self presentViewController:picker animated:YES completion:nil]; return; } if (option == BRAssetSourceOptionAIPrompt) { [self presentSlotGenerationSheet]; return; } [self resetCustomSymbol:self.pendingImageSymbol]; }
- (void)resetCustomSymbol:(NSString *)symbol { NSMutableDictionary *images = [self.customImages mutableCopy]; [images removeObjectForKey:symbol]; self.customImages = images; NSMutableDictionary *stored = [NSMutableDictionary dictionary]; [images enumerateKeysAndObjectsUsingBlock:^(NSString *key, UIImage *obj, BOOL *stop) { NSData *png = UIImagePNGRepresentation(obj); if (png) stored[key] = png; }]; [[NSUserDefaults standardUserDefaults] setObject:stored forKey:@"BRSlotCustomImages"]; [self redrawSymbols]; }
- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey,id> *)info { UIImage *image = info[UIImagePickerControllerOriginalImage]; [picker dismissViewControllerAnimated:YES completion:^{ [self applyCustomSymbolImage:image]; }]; }
- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker { [picker dismissViewControllerAnimated:YES completion:nil]; }
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls { NSURL *url = urls.firstObject; BOOL accessed = [url startAccessingSecurityScopedResource]; UIImage *image = [UIImage imageWithData:[NSData dataWithContentsOfURL:url]]; if (accessed) [url stopAccessingSecurityScopedResource]; [controller dismissViewControllerAnimated:YES completion:^{ [self applyCustomSymbolImage:image]; }]; }
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller { [controller dismissViewControllerAnimated:YES completion:nil]; }
- (void)applyCustomSymbolImage:(UIImage *)image { if (!image || !self.pendingImageSymbol) return; NSMutableDictionary *images = [self.customImages mutableCopy] ?: [NSMutableDictionary dictionary]; images[self.pendingImageSymbol] = image; self.customImages = images; NSMutableDictionary *stored = [NSMutableDictionary dictionary]; [images enumerateKeysAndObjectsUsingBlock:^(NSString *key, UIImage *obj, BOOL *stop) { NSData *png = UIImagePNGRepresentation(obj); if (png) stored[key] = png; }]; [[NSUserDefaults standardUserDefaults] setObject:stored forKey:@"BRSlotCustomImages"]; [self redrawSymbols]; }

- (void)presentSlotGenerationSheet { NSString *name = [[self.pendingImageSymbol stringByReplacingOccurrencesOfString:@"_" withString:@" "] capitalizedString]; __weak typeof(self) weakSelf = self; BRAssetGenerationSheetViewController *sheet = [BRAssetGenerationSheetViewController sheetForAssetDisplayName:name costDescription:NSLocalizedString(@"BRSlot.Generation.Cost", nil) initialPrompt:nil initialImage:nil generateHandler:^(NSString *prompt, void (^completion)(UIImage *, NSString *)) { [weakSelf generateSlotImageForPrompt:prompt completion:completion]; } onAccept:^(UIImage *image, NSString *prompt) { [weakSelf applyCustomSymbolImage:image]; }]; [self presentViewController:sheet animated:YES completion:nil]; }
- (void)generateSlotImageForPrompt:(NSString *)prompt completion:(void (^)(UIImage *, NSString *))completion { if (!prompt.length) { completion(nil, NSLocalizedString(@"BRSlotMachine.DescribeTheSlotSymbolYouWant", nil)); return; } [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *authError) { if (!token) { completion(nil, NSLocalizedString(@"BRSlotMachine.PleaseSignInToGenerateAn", nil)); return; } NSURL *url = [NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/br-ai"]]; NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url]; request.HTTPMethod = @"POST"; request.timeoutInterval = 70; [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"]; [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"]; [request setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"]; request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{ @"action": @"generate_workshop_asset", @"slot": @"player", @"prompt": [prompt stringByAppendingString:NSLocalizedString(@"BRSlotMachine.NcreateABoldIsolatedSlotMachine", nil)], @"output_format": @"png", @"background": @"transparent", @"require_transparent_png": @YES } options:0 error:nil]; [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) { NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil; dispatch_async(dispatch_get_main_queue(), ^{ if (networkError) { completion(nil, NSLocalizedString(@"BRSlotMachine.NetworkErrorPleaseTryAgain", nil)); return; } NSHTTPURLResponse *http = (NSHTTPURLResponse *)response; if (http.statusCode == 402) { completion(nil, NSLocalizedString(@"BRSlotMachine.NotEnoughEzCoinsToGenerate", nil)); return; } NSData *png = [json[@"b64_json"] isKindOfClass:NSString.class] ? [[NSData alloc] initWithBase64EncodedString:json[@"b64_json"] options:0] : nil; UIImage *image = [UIImage imageWithData:png]; completion(image, image ? nil : (json[@"error"] ?: NSLocalizedString(@"BRSlotMachine.ImageGenerationFailed", nil))); }); }] resume]; }]; }
- (NSDictionary *)loadCustomImages { NSDictionary *stored = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"BRSlotCustomImages"]; NSMutableDictionary *images = [NSMutableDictionary dictionary]; [stored enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSData *data, BOOL *stop) { UIImage *image = [UIImage imageWithData:data]; if (image) images[key] = image; }]; return images; }
- (void)redrawSymbols { for (NSArray *column in self.reels) for (UIImageView *v in column) [self setSymbol:v.accessibilityIdentifier ?: @"cherry" onView:v]; }
- (void)showOdds { BRSlotOddsSheetViewController *sheet = [BRSlotOddsSheetViewController new]; sheet.symbolImages = self.customImages; [self presentViewController:sheet animated:YES completion:nil]; }
- (void)alert:(NSString *)title message:(NSString *)message { UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert]; [a addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BRSlot.OK", nil) style:UIAlertActionStyleDefault handler:nil]]; [self presentViewController:a animated:YES completion:nil]; }

- (BRWinGIFRecorder *)winGIF {
    if (!_winGIF) _winGIF = [[BRWinGIFRecorder alloc] initWithHostViewController:self fileBaseName:@"classic-big-win"];
    return _winGIF;
}

@end
