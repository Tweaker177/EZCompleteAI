#import "BRPennySlotViewController.h"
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


static NSArray<NSString *> *PennySymbols(void) {
    return @[@"cherry", @"bar", @"double_bar", @"triple_bar", @"bell", @"diamond", @"seven", @"brain", @"ez_coin"];
}
static NSDictionary<NSString *, NSString *> *PennyGlyphs(void) {
    return @{@"cherry":@"🍒",@"bar":@"▰",@"double_bar":@"▰▰",@"triple_bar":@"▰▰▰",@"bell":@"🔔",@"diamond":@"♦︎",@"seven":@"7",@"brain":@"🧠"};
}
static NSArray<NSNumber *> *PennyBets(void) { return @[@1,@5,@10,@15,@25]; }
static UIImage *PennyEZCoinSymbolImage(void) {
    static UIImage *scaled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIImage *coin = [UIImage imageNamed:@"EZCoin"];
        if (!coin) return;
        CGSize canvas = CGSizeMake(180, 180);
        UIGraphicsBeginImageContextWithOptions(canvas, NO, 0);
        CGFloat side = 116; // Keeps the scatter visually level with the other symbols.
        [coin drawInRect:CGRectMake((canvas.width-side)/2.0, (canvas.height-side)/2.0, side, side)];
        scaled = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    });
    return scaled;
}

@interface BRPennySlotCustomizeSheetViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, copy) NSDictionary<NSString *, UIImage *> *symbolImages;
@property (nonatomic, copy) void (^symbolSelected)(NSString *symbol);
@property (nonatomic, copy) void (^symbolReset)(NSString *symbol);
@property (nonatomic, copy) dispatch_block_t resetAll;
@end

@implementation BRPennySlotCustomizeSheetViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_slotSoundSettingChanged) name:BRSlotSoundSettingChangedNotification object:nil];
    self.view.backgroundColor = [UIColor colorWithRed:.07 green:.03 blue:.16 alpha:1];
    self.modalPresentationStyle = UIModalPresentationPageSheet;
    self.sheetPresentationController.prefersGrabberVisible = YES;
    self.sheetPresentationController.detents = @[[UISheetPresentationControllerDetent mediumDetent], [UISheetPresentationControllerDetent largeDetent]];
    UILabel *title = [UILabel new]; title.text = NSLocalizedString(@"BRSlot.Customizer.PennyTitle", nil); title.textColor = UIColor.whiteColor; title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBlack]; title.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:title];
    UILabel *subtitle = [UILabel new]; subtitle.text = NSLocalizedString(@"BRSlot.Customizer.PennySubtitle", nil); subtitle.textColor = [UIColor colorWithWhite:.67 alpha:1]; subtitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium]; subtitle.numberOfLines = 2; subtitle.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:subtitle];
    UITableView *table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped]; table.backgroundColor = UIColor.clearColor; table.dataSource = self; table.delegate = self; table.rowHeight = 64; table.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:table];
    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem]; [reset setTitle:NSLocalizedString(@"BRSlot.Customizer.ResetAll", nil) forState:UIControlStateNormal]; [reset setTitleColor:UIColor.systemRedColor forState:UIControlStateNormal]; reset.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold]; reset.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:.12]; reset.layer.cornerRadius = 12; [reset addTarget:self action:@selector(resetAllTapped) forControlEvents:UIControlEventTouchUpInside]; reset.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:reset];
    [NSLayoutConstraint activateConstraints:@[[title.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:17], [title.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:22], [title.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-22], [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:5], [subtitle.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [subtitle.trailingAnchor constraintEqualToAnchor:title.trailingAnchor], [table.topAnchor constraintEqualToAnchor:subtitle.bottomAnchor constant:8], [table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor], [table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor], [table.bottomAnchor constraintEqualToAnchor:reset.topAnchor constant:-8], [reset.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [reset.trailingAnchor constraintEqualToAnchor:subtitle.trailingAnchor], [reset.heightAnchor constraintEqualToConstant:46], [reset.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-14]]];
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return PennySymbols().count; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil]; NSString *symbol = PennySymbols()[path.row]; UIImage *image = self.symbolImages[symbol];
    cell.backgroundColor = [UIColor colorWithWhite:1 alpha:.055]; cell.textLabel.text = [[symbol stringByReplacingOccurrencesOfString:@"_" withString:@" "] capitalizedString]; cell.textLabel.textColor = UIColor.whiteColor; cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold]; cell.detailTextLabel.text = image ? NSLocalizedString(@"BRPennySlot.CustomImageTapToChange", nil) : NSLocalizedString(@"BRPennySlot.BuiltInImageTapToCustomize", nil); cell.detailTextLabel.textColor = [UIColor colorWithWhite:.62 alpha:1]; cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.imageView.backgroundColor = UIColor.whiteColor; cell.imageView.layer.cornerRadius = 7; cell.imageView.clipsToBounds = YES; cell.imageView.contentMode = UIViewContentModeScaleAspectFill;
    if (image) cell.imageView.image = image; else if ([symbol isEqualToString:@"ez_coin"]) cell.imageView.image = [UIImage imageNamed:@"EZCoin"]; else { UIGraphicsBeginImageContextWithOptions(CGSizeMake(36,36), NO, 0); [PennyGlyphs()[symbol] drawInRect:CGRectMake(0,0,36,36) withAttributes:@{NSFontAttributeName:[UIFont systemFontOfSize:25]}]; cell.imageView.image=UIGraphicsGetImageFromCurrentImageContext(); UIGraphicsEndImageContext(); }
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path { [tableView deselectRowAtIndexPath:path animated:YES]; NSString *symbol=PennySymbols()[path.row]; [self dismissViewControllerAnimated:YES completion:^{ if (self.symbolSelected) self.symbolSelected(symbol); }]; }
- (void)resetAllTapped { [self dismissViewControllerAnimated:YES completion:^{ if (self.resetAll) self.resetAll(); }]; }
@end

@interface BRPennySlotViewController () <AVAudioPlayerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate, UIDocumentPickerDelegate>
@property (nonatomic, strong) BRWinGIFRecorder *winGIF;
@property (nonatomic, strong) NSMutableArray<NSArray<UIImageView *> *> *reels;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIView *contentView, *machineView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIStackView *controlsStack;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *portraitConstraints, *landscapeConstraints;
@property (nonatomic, strong) NSLayoutConstraint *machineWidthConstraint;
@property (nonatomic) BOOL landscapeActive;
@property (nonatomic, strong) UILabel *balanceLabel, *bonusLabel, *messageLabel;
@property (nonatomic, strong) BRSlotChatBar *chatBar;
@property (nonatomic, strong) UIButton *oddsButton, *betButton, *spinButton, *maxButton;
@property (nonatomic, strong) UIButton *customizeButton;
@property (nonatomic, strong) AVAudioPlayer *musicPlayer, *lossPlayer;
@property (nonatomic, strong) UIView *winOverlay;
@property (nonatomic, strong) NSArray<NSArray<NSString *> *> *preSpinBoard;
@property (nonatomic, copy) NSString *pendingImageSymbol;
@property (nonatomic, copy) NSDictionary<NSString *, UIImage *> *customImages;
@property (nonatomic) NSInteger lines, betIndex, freeSpinsRemaining, knownBalance;
@property (nonatomic) NSInteger freeSpinSessionTotal; // Coins won across the current free-spin run; celebrated when the run ends, mirroring the Classic machine
@property (nonatomic) BOOL spinning, celebrating, balanceChecked, slamRequested, slamHold;
@property (nonatomic) NSInteger spinsToBust;
@property (nonatomic) BOOL autoSpinActive, spinHoldConsumed;
@property (nonatomic) NSUInteger autoSpinToken;
@property (nonatomic) NSUInteger animationID;
@property (nonatomic) NSUInteger lineCelebrationID;
@end

@implementation BRPennySlotViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    [EZRewardsManager.shared attachBoostIndicatorToView:self.view];

    // Auto-spin is foreground-only: if the app resigns active (device
    // lock, app switch, an incoming call) or enters the background, the
    // run stops and never resumes on its own — nobody should keep
    // wagering while they are not looking at the machine.
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(ez_stopAutoSpinOnBackground) name:UIApplicationWillResignActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(ez_stopAutoSpinOnBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    // One title per page: the big in-view heading is this screen's only title; no nav-bar duplicate.
    self.view.backgroundColor = [UIColor colorWithRed:.045 green:.02 blue:.10 alpha:1];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    self.lines = 9; // lines fixed at max; no lines picker
    self.betIndex = [[defaults objectForKey:@"BRPennySlotBetIndex"] isKindOfClass:NSNumber.class] ? MAX(0, MIN((NSInteger)PennyBets().count - 1, [defaults integerForKey:@"BRPennySlotBetIndex"])) : 0;
    self.customImages = [self loadCustomImages];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:[self navButton:NSLocalizedString(@"BRSlot.Navigation.Back", nil) action:@selector(backTapped)]];
    // Odds lives in the controls row, not the nav bar.
    [self buildUI]; [self setupAudio]; [self refreshState];
}
- (void)viewDidAppear:(BOOL)animated { [super viewDidAppear:animated]; [self refreshState]; if (!self.musicPlayer.isPlaying) [self playTheme:@"brainrot-theme1"]; if (!self.chatBar) { self.chatBar = [[BRSlotChatBar alloc] initWithRoomID:@"ezcoin-penny"]; self.chatBar.hostViewController = self; [self.chatBar attachToView:self.view]; } [self.chatBar start]; }
// The win recorder only resets when actually leaving, like the other machines: presenting the store or another full-screen sheet over a celebration must not kill the capture or take the Save Win pill away.
- (void)viewWillDisappear:(BOOL)animated { [super viewWillDisappear:animated]; self.autoSpinActive = NO; self.autoSpinToken++; [self clearLineHighlights]; if (self.isMovingFromParentViewController || self.isBeingDismissed || self.navigationController.isBeingDismissed) { [_winGIF reset]; [self.musicPlayer stop]; [self.chatBar stop]; } }
- (void)backTapped { [self.navigationController popViewControllerAnimated:YES]; }

- (UIButton *)navButton:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem]; [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:[UIColor colorWithRed:1 green:.8 blue:.2 alpha:1] forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBlack];
    button.backgroundColor = [UIColor colorWithRed:.18 green:.06 blue:.29 alpha:1];
    button.layer.cornerRadius = 10; button.layer.borderWidth = 1;
    button.layer.borderColor = [UIColor colorWithRed:1 green:.75 blue:.14 alpha:1].CGColor;
    button.contentEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 10);
    [button sizeToFit];
    button.frame = CGRectMake(0, 0, MAX(53, CGRectGetWidth(button.bounds) + 20), 32);
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside]; [BRSlotChrome applyToButton:button baseColor:[UIColor colorWithRed:.18 green:.06 blue:.29 alpha:1]]; return button;
}
- (UIButton *)control:(NSString *)title color:(UIColor *)color action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem]; [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal]; button.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    button.titleLabel.numberOfLines = 2; button.titleLabel.textAlignment = NSTextAlignmentCenter; button.titleLabel.adjustsFontSizeToFitWidth = YES; button.titleLabel.minimumScaleFactor = .5;
    button.backgroundColor = color; button.layer.cornerRadius = 13;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside]; [BRSlotChrome applyToButton:button baseColor:color]; return button;
}
- (void)buildUI {
    UIScrollView *scroll = [UIScrollView new]; scroll.translatesAutoresizingMaskIntoConstraints = NO; scroll.alwaysBounceVertical = YES; [self.view addSubview:scroll]; self.scrollView = scroll;
    // Reserve room for the chat bar pinned over the bottom of this screen,
    // so the last controls (Spin) can always scroll clear of it.
    scroll.contentInset = UIEdgeInsetsMake(0, 0, 50, 0); scroll.scrollIndicatorInsets = scroll.contentInset;
    UIView *content = [UIView new]; content.translatesAutoresizingMaskIntoConstraints = NO; [scroll addSubview:content]; self.contentView = content;
    UILabel *title = [UILabel new]; title.text = NSLocalizedString(@"BRSlot.Penny.Heading", nil); title.font = [UIFont systemFontOfSize:23 weight:UIFontWeightBlack]; title.adjustsFontSizeToFitWidth = YES; title.minimumScaleFactor = .55; title.textColor = [UIColor colorWithRed:1 green:.78 blue:.18 alpha:1]; title.textAlignment = NSTextAlignmentCenter; self.titleLabel = title;
    self.balanceLabel = [UILabel new]; self.balanceLabel.text = NSLocalizedString(@"BRSlot.Balance.Loading", nil); self.balanceLabel.font = [UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightBold]; self.balanceLabel.textColor = UIColor.whiteColor; self.balanceLabel.textAlignment = NSTextAlignmentCenter;
    self.bonusLabel = [UILabel new]; self.bonusLabel.text = NSLocalizedString(@"BRSlot.Penny.ScatterReward", nil); self.bonusLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold]; self.bonusLabel.textColor = [UIColor colorWithRed:1 green:.83 blue:.3 alpha:1]; self.bonusLabel.textAlignment = NSTextAlignmentCenter; self.bonusLabel.numberOfLines = 2; self.bonusLabel.backgroundColor = [UIColor colorWithRed:.4 green:.09 blue:.3 alpha:1]; self.bonusLabel.layer.cornerRadius = 10; self.bonusLabel.clipsToBounds = YES;
    UIView *machine = [UIView new]; machine.backgroundColor = [UIColor colorWithRed:.29 green:.08 blue:.42 alpha:1]; machine.layer.cornerRadius = 21; machine.layer.borderWidth = 3; machine.layer.borderColor = [UIColor colorWithRed:1 green:.71 blue:.12 alpha:1].CGColor; self.machineView = machine;
    UIStackView *columns = [UIStackView new]; columns.axis = UILayoutConstraintAxisHorizontal; columns.distribution = UIStackViewDistributionFillEqually; columns.spacing = 5;
    self.reels = [NSMutableArray array];
    for (NSInteger col=0; col<5; col++) {
        UIStackView *stack = [UIStackView new]; stack.axis = UILayoutConstraintAxisVertical; stack.distribution = UIStackViewDistributionFillEqually; stack.spacing = 5;
        NSMutableArray *tiles = [NSMutableArray array];
        for (NSInteger row=0; row<3; row++) { UIImageView *tile = [UIImageView new]; tile.backgroundColor = UIColor.whiteColor; tile.layer.cornerRadius = 6; tile.clipsToBounds = YES; [self setSymbol:PennySymbols()[(col*3+row)%PennySymbols().count] onTile:tile]; [stack addArrangedSubview:tile]; [tiles addObject:tile]; }
        [self.reels addObject:tiles]; [columns addArrangedSubview:stack];
    }
    columns.translatesAutoresizingMaskIntoConstraints = NO; [machine addSubview:columns];
    self.messageLabel = [UILabel new]; self.messageLabel.text = NSLocalizedString(@"BRSlot.Penny.Description", nil); self.messageLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold]; self.messageLabel.textColor = [UIColor colorWithWhite:.85 alpha:1]; self.messageLabel.textAlignment = NSTextAlignmentCenter; self.messageLabel.numberOfLines = 2;
    self.customizeButton = [UIButton buttonWithType:UIButtonTypeSystem]; [self.customizeButton setTitle:NSLocalizedString(@"BRSlot.Customize", nil) forState:UIControlStateNormal]; [self.customizeButton setTitleColor:[UIColor colorWithRed:1 green:.78 blue:.18 alpha:1] forState:UIControlStateNormal]; self.customizeButton.titleLabel.font=[UIFont systemFontOfSize:14 weight:UIFontWeightBold]; [self.customizeButton addTarget:self action:@selector(customize) forControlEvents:UIControlEventTouchUpInside];
    self.oddsButton = [self control:NSLocalizedString(@"BRSlot.Navigation.Odds", nil) color:UIColor.systemIndigoColor action:@selector(showOdds)];
    self.betButton = [self control:[NSString stringWithFormat:NSLocalizedString(@"BRSlot.Control.BetPerLineValue", nil), (long)self.betPerLine] color:[UIColor colorWithRed:.08 green:.54 blue:.62 alpha:1] action:@selector(cycleBet)];
    self.maxButton = [self control:NSLocalizedString(@"BRSlot.Penny.MaxBet", nil) color:[UIColor colorWithRed:.53 green:.18 blue:.72 alpha:1] action:@selector(maxBet)];
    UIStackView *controls = [[UIStackView alloc] initWithArrangedSubviews:@[self.betButton,self.oddsButton,self.maxButton]]; controls.axis = UILayoutConstraintAxisHorizontal; controls.distribution = UIStackViewDistributionFillEqually; controls.spacing = 8; self.controlsStack = controls;
    self.spinButton = [self control:NSLocalizedString(@"BRSlot.Control.Spin", nil) color:[UIColor colorWithRed:.86 green:.12 blue:.35 alpha:1] action:@selector(spin)]; self.spinButton.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBlack];
    UILongPressGestureRecognizer *spinHold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(spinHeld:)]; spinHold.minimumPressDuration = 1.0; [self.spinButton addGestureRecognizer:spinHold];
    for (UIView *view in @[title,self.balanceLabel,self.bonusLabel,machine,self.messageLabel,self.customizeButton,controls,self.spinButton]) { view.translatesAutoresizingMaskIntoConstraints = NO; [content addSubview:view]; }
    // Always-active: scroll/content, machine aspect and reel internals.
    [NSLayoutConstraint activateConstraints:@[
      [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor], [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor], [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor], [scroll.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor],
      [content.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor], [content.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor], [content.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor], [content.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor], [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
      [machine.heightAnchor constraintEqualToAnchor:machine.widthAnchor multiplier:.67],
      [columns.topAnchor constraintEqualToAnchor:machine.topAnchor constant:12], [columns.bottomAnchor constraintEqualToAnchor:machine.bottomAnchor constant:-12], [columns.leadingAnchor constraintEqualToAnchor:machine.leadingAnchor constant:12], [columns.trailingAnchor constraintEqualToAnchor:machine.trailingAnchor constant:-12]
    ]];
    // Portrait: the original layout, verbatim.
    self.portraitConstraints = @[
      [title.topAnchor constraintEqualToAnchor:content.topAnchor constant:12], [title.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12], [title.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
      [self.balanceLabel.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8], [self.balanceLabel.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
      [self.bonusLabel.topAnchor constraintEqualToAnchor:self.balanceLabel.bottomAnchor constant:10], [self.bonusLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16], [self.bonusLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16], [self.bonusLabel.heightAnchor constraintEqualToConstant:38],
      [machine.topAnchor constraintEqualToAnchor:self.bonusLabel.bottomAnchor constant:12], [machine.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16], [machine.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
      [self.messageLabel.topAnchor constraintEqualToAnchor:machine.bottomAnchor constant:12], [self.messageLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16], [self.messageLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16], [self.messageLabel.heightAnchor constraintGreaterThanOrEqualToConstant:38],
      [self.customizeButton.topAnchor constraintEqualToAnchor:self.messageLabel.bottomAnchor constant:2], [self.customizeButton.centerXAnchor constraintEqualToAnchor:content.centerXAnchor], [self.customizeButton.heightAnchor constraintEqualToConstant:31],
      [controls.topAnchor constraintEqualToAnchor:self.customizeButton.bottomAnchor constant:6], [controls.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16], [controls.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16], [controls.heightAnchor constraintEqualToConstant:54],
      [self.spinButton.topAnchor constraintEqualToAnchor:controls.bottomAnchor constant:9], [self.spinButton.leadingAnchor constraintEqualToAnchor:controls.leadingAnchor], [self.spinButton.trailingAnchor constraintEqualToAnchor:controls.trailingAnchor], [self.spinButton.heightAnchor constraintEqualToConstant:50], [self.spinButton.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-16]
    ];
    // Landscape: 140pt left rail at safe+8, machine centred between the
    // rails, 168pt right rail at safe-8 with the balance over the
    // controls stacked over Spin; the content stops 44pt short of the
    // frame for the chat bar. The rails are wide enough that no label
    // has to shrink: text wraps to a second line at full size.
    self.machineWidthConstraint = [machine.widthAnchor constraintEqualToConstant:180];
    NSLayoutConstraint *controlsHeight = [controls.heightAnchor constraintEqualToConstant:156];
    controlsHeight.priority = 999;
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    self.landscapeConstraints = @[
      [content.heightAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.heightAnchor constant:-44],
      [title.topAnchor constraintEqualToAnchor:content.topAnchor constant:8], [title.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8], [title.widthAnchor constraintEqualToConstant:140],
      [self.balanceLabel.bottomAnchor constraintEqualToAnchor:controls.topAnchor constant:-8], [self.balanceLabel.leadingAnchor constraintEqualToAnchor:controls.leadingAnchor], [self.balanceLabel.trailingAnchor constraintEqualToAnchor:controls.trailingAnchor], [self.balanceLabel.topAnchor constraintGreaterThanOrEqualToAnchor:content.topAnchor constant:4],
      [self.bonusLabel.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:10], [self.bonusLabel.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [self.bonusLabel.trailingAnchor constraintEqualToAnchor:title.trailingAnchor], [self.bonusLabel.heightAnchor constraintEqualToConstant:64],
      [self.messageLabel.topAnchor constraintEqualToAnchor:self.bonusLabel.bottomAnchor constant:10], [self.messageLabel.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [self.messageLabel.trailingAnchor constraintEqualToAnchor:title.trailingAnchor], [self.messageLabel.bottomAnchor constraintEqualToAnchor:self.customizeButton.topAnchor constant:-4],
      [self.customizeButton.centerXAnchor constraintEqualToAnchor:title.centerXAnchor], [self.customizeButton.widthAnchor constraintEqualToAnchor:title.widthAnchor], [self.customizeButton.heightAnchor constraintEqualToConstant:42], [self.customizeButton.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-8],
      [machine.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor constant:-14], [machine.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor constant:-20], self.machineWidthConstraint,
      [controls.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8], [controls.widthAnchor constraintEqualToConstant:168], controlsHeight, [controls.bottomAnchor constraintEqualToAnchor:self.spinButton.topAnchor constant:-8],
      [self.spinButton.leadingAnchor constraintEqualToAnchor:controls.leadingAnchor], [self.spinButton.trailingAnchor constraintEqualToAnchor:controls.trailingAnchor], [self.spinButton.heightAnchor constraintEqualToConstant:64], [self.spinButton.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-8]
    ];
    [NSLayoutConstraint activateConstraints:self.portraitConstraints];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    BOOL landscape = CGRectGetWidth(self.view.bounds) > CGRectGetHeight(self.view.bounds);
    if (landscape) {
        // Machine height is safeH-56 (aspect h=.67w), width capped so it
        // clears both rails, floored at 180.
        CGSize safeSize = self.view.safeAreaLayoutGuide.layoutFrame.size;
        CGFloat width = MAX(180, MIN((safeSize.height - 56) / .67, safeSize.width - 332));
        if (fabs(self.machineWidthConstraint.constant - width) > .5) self.machineWidthConstraint.constant = width;
    }
    if (landscape == self.landscapeActive) return;
    self.landscapeActive = landscape;
    if (landscape) {
        [NSLayoutConstraint deactivateConstraints:self.portraitConstraints];
        [NSLayoutConstraint activateConstraints:self.landscapeConstraints];
        self.controlsStack.axis = UILayoutConstraintAxisVertical;
        // No squeezing in the rails: a fixed landscape title size, and
        // every label wraps to another line at full size instead of
        // shrinking (balance included, over the betting controls).
        self.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBlack];
        self.titleLabel.numberOfLines = 0;
        self.titleLabel.adjustsFontSizeToFitWidth = NO;
        self.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
        self.messageLabel.numberOfLines = 0;
        self.messageLabel.lineBreakMode = NSLineBreakByWordWrapping;
        self.bonusLabel.numberOfLines = 0;
        self.bonusLabel.lineBreakMode = NSLineBreakByWordWrapping;
        self.balanceLabel.numberOfLines = 2;
        self.balanceLabel.adjustsFontSizeToFitWidth = NO;
        self.balanceLabel.lineBreakMode = NSLineBreakByWordWrapping;
        self.customizeButton.titleLabel.numberOfLines = 0;
        self.customizeButton.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
        // Bet/odds/max titles fit the 168pt rail at full size; disabled
        // buttons keep their gradient and a readable title instead of
        // the washed-out system dimming.
        for (UIView *arranged in self.controlsStack.arrangedSubviews) { UIButton *button = (UIButton *)arranged;
            button.titleLabel.adjustsFontSizeToFitWidth = NO;
            [button setTitleColor:[UIColor colorWithWhite:1 alpha:.75] forState:UIControlStateDisabled];
            [button setBackgroundImage:[button backgroundImageForState:UIControlStateNormal] forState:UIControlStateDisabled];
        }
        [self.spinButton setTitleColor:[UIColor colorWithWhite:1 alpha:.75] forState:UIControlStateDisabled];
        [self.spinButton setBackgroundImage:[self.spinButton backgroundImageForState:UIControlStateNormal] forState:UIControlStateDisabled];
        [self.customizeButton setTitleColor:[[UIColor colorWithRed:1 green:.78 blue:.18 alpha:1] colorWithAlphaComponent:.8] forState:UIControlStateDisabled];
        [self.messageLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisVertical];
        self.scrollView.scrollEnabled = NO;
        self.scrollView.contentOffset = CGPointZero;
    } else {
        [NSLayoutConstraint deactivateConstraints:self.landscapeConstraints];
        [NSLayoutConstraint activateConstraints:self.portraitConstraints];
        self.controlsStack.axis = UILayoutConstraintAxisHorizontal;
        self.titleLabel.font = [UIFont systemFontOfSize:23 weight:UIFontWeightBlack];
        self.titleLabel.numberOfLines = 1;
        self.titleLabel.adjustsFontSizeToFitWidth = YES;
        self.titleLabel.minimumScaleFactor = .55;
        self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        self.messageLabel.numberOfLines = 2;
        self.messageLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        self.bonusLabel.numberOfLines = 2;
        self.bonusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        self.balanceLabel.numberOfLines = 1;
        self.balanceLabel.adjustsFontSizeToFitWidth = NO;
        self.balanceLabel.minimumScaleFactor = 0;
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
        self.scrollView.scrollEnabled = YES;
    }
}
- (void)setSymbol:(NSString *)symbol onTile:(UIImageView *)tile {
    tile.accessibilityIdentifier = symbol;
    [[tile viewWithTag:77] removeFromSuperview]; tile.image = nil;
    UIImage *custom = self.customImages[symbol];
    if (custom) { tile.image = custom; tile.contentMode = UIViewContentModeScaleAspectFill; return; }
    if ([symbol isEqualToString:@"ez_coin"]) { tile.image = PennyEZCoinSymbolImage(); tile.contentMode = UIViewContentModeScaleAspectFit; return; }
    UILabel *glyph = [UILabel new]; glyph.tag = 77; glyph.text = PennyGlyphs()[symbol] ?: @"?";
    glyph.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBlack]; glyph.textColor = [UIColor colorWithRed:.20 green:.07 blue:.28 alpha:1];
    glyph.textAlignment = NSTextAlignmentCenter; glyph.frame = tile.bounds; glyph.autoresizingMask = UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight; [tile addSubview:glyph];
}
- (NSInteger)betPerLine { return PennyBets()[self.betIndex].integerValue; }
- (void)cycleBet { if (self.spinning || self.slamHold || self.freeSpinsRemaining) return; self.betIndex = (self.betIndex+1)%PennyBets().count; [NSUserDefaults.standardUserDefaults setInteger:self.betIndex forKey:@"BRPennySlotBetIndex"]; [self.betButton setTitle:[NSString stringWithFormat:NSLocalizedString(@"BRSlot.Control.BetPerLineValue", nil),(long)self.betPerLine] forState:UIControlStateNormal]; [self checkBalanceSilently]; }
- (void)maxBet { if (self.spinning || self.slamHold) return; if (self.freeSpinsRemaining == 0) { self.lines=9; self.betIndex=PennyBets().count-1; [NSUserDefaults.standardUserDefaults setInteger:self.lines forKey:@"BRPennySlotLines"]; [NSUserDefaults.standardUserDefaults setInteger:self.betIndex forKey:@"BRPennySlotBetIndex"]; [self.betButton setTitle:[NSString stringWithFormat:NSLocalizedString(@"BRSlot.Control.BetPerLineValue", nil),(long)self.betPerLine] forState:UIControlStateNormal]; } [self checkBalanceSilently]; [self spin]; }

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

- (void)customize {
    if (self.spinning) return;
    BRPennySlotCustomizeSheetViewController *sheet = [BRPennySlotCustomizeSheetViewController new]; sheet.symbolImages = self.customImages;
    __weak typeof(self) weakSelf = self;
    sheet.symbolSelected = ^(NSString *symbol) { [weakSelf presentSourceOptionsForSymbol:symbol]; };
    sheet.resetAll = ^{ __strong typeof(weakSelf) self = weakSelf; if (!self) return; self.customImages = @{}; [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"BRPennySlotCustomImages"]; [self redrawSymbols]; };
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)presentSourceOptionsForSymbol:(NSString *)symbol {
    self.pendingImageSymbol = symbol;
    NSString *name = [[symbol stringByReplacingOccurrencesOfString:@"_" withString:@" "] capitalizedString];
    __weak typeof(self) weakSelf = self;
    BRAssetSourceSheetViewController *sheet = [BRAssetSourceSheetViewController sheetForAssetDisplayName:name currentStateLabel:self.customImages[symbol] ? NSLocalizedString(@"BRSlot.Customizer.CustomImage", nil) : NSLocalizedString(@"BRSlot.Customizer.BuiltInPenny", nil) hasCustomAsset:(self.customImages[symbol] != nil) completion:^(BRAssetSourceOption option) { [weakSelf handleSourceOption:option]; }];
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)handleSourceOption:(BRAssetSourceOption)option {
    if (option == BRAssetSourceOptionUploadPhoto) { UIImagePickerController *picker = [UIImagePickerController new]; picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary; picker.delegate = self; [self presentViewController:picker animated:YES completion:nil]; return; }
    if (option == BRAssetSourceOptionUploadFile) { UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeImage]]; picker.delegate = self; picker.allowsMultipleSelection = NO; [self presentViewController:picker animated:YES completion:nil]; return; }
    if (option == BRAssetSourceOptionAIPrompt) { [self presentGenerationSheet]; return; }
    [self resetCustomSymbol:self.pendingImageSymbol];
}
- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey,id> *)info { UIImage *image=info[UIImagePickerControllerOriginalImage]; [picker dismissViewControllerAnimated:YES completion:^{ [self applyCustomSymbolImage:image]; }]; }
- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker { [picker dismissViewControllerAnimated:YES completion:nil]; }
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls { NSURL *url=urls.firstObject; BOOL accessed=[url startAccessingSecurityScopedResource]; UIImage *image=[UIImage imageWithData:[NSData dataWithContentsOfURL:url]]; if (accessed) [url stopAccessingSecurityScopedResource]; [controller dismissViewControllerAnimated:YES completion:^{ [self applyCustomSymbolImage:image]; }]; }
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller { [controller dismissViewControllerAnimated:YES completion:nil]; }
- (void)applyCustomSymbolImage:(UIImage *)image { if (!image || !self.pendingImageSymbol) return; NSMutableDictionary *images=[self.customImages mutableCopy] ?: [NSMutableDictionary dictionary]; images[self.pendingImageSymbol]=image; self.customImages=images; [self saveCustomImages]; [self redrawSymbols]; }
- (void)resetCustomSymbol:(NSString *)symbol { if (!symbol.length) return; NSMutableDictionary *images=[self.customImages mutableCopy] ?: [NSMutableDictionary dictionary]; [images removeObjectForKey:symbol]; self.customImages=images; [self saveCustomImages]; [self redrawSymbols]; }
- (void)saveCustomImages { NSMutableDictionary *stored=[NSMutableDictionary dictionary]; [self.customImages enumerateKeysAndObjectsUsingBlock:^(NSString *key, UIImage *image, BOOL *stop) { NSData *png=UIImagePNGRepresentation(image); if (png) stored[key]=png; }]; [[NSUserDefaults standardUserDefaults] setObject:stored forKey:@"BRPennySlotCustomImages"]; }
- (NSDictionary<NSString *, UIImage *> *)loadCustomImages { NSDictionary *stored=[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"BRPennySlotCustomImages"]; NSMutableDictionary *images=[NSMutableDictionary dictionary]; [stored enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSData *data, BOOL *stop) { UIImage *image=[UIImage imageWithData:data]; if (image) images[key]=image; }]; return images; }
- (void)redrawSymbols { for (NSArray<UIImageView *> *column in self.reels) for (UIImageView *tile in column) [self setSymbol:tile.accessibilityIdentifier ?: @"cherry" onTile:tile]; }
- (void)presentGenerationSheet { NSString *name=[[self.pendingImageSymbol stringByReplacingOccurrencesOfString:@"_" withString:@" "] capitalizedString]; __weak typeof(self) weakSelf=self; BRAssetGenerationSheetViewController *sheet=[BRAssetGenerationSheetViewController sheetForAssetDisplayName:name costDescription:NSLocalizedString(@"BRSlot.Generation.Cost", nil) initialPrompt:nil initialImage:nil generateHandler:^(NSString *prompt, void (^completion)(UIImage *, NSString *)) { [weakSelf generateImageForPrompt:prompt completion:completion]; } onAccept:^(UIImage *image, NSString *prompt) { [weakSelf applyCustomSymbolImage:image]; }]; [self presentViewController:sheet animated:YES completion:nil]; }
- (void)generateImageForPrompt:(NSString *)prompt completion:(void (^)(UIImage *, NSString *))completion { if (!prompt.length) { completion(nil,NSLocalizedString(@"BRPennySlot.DescribeTheSymbolYouWantTo", nil)); return; } [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *authError) { if (!token) { completion(nil,NSLocalizedString(@"BRPennySlot.PleaseSignInToGenerateAn", nil)); return; } NSURL *url=[NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/br-ai"]]; NSMutableURLRequest *request=[NSMutableURLRequest requestWithURL:url]; request.HTTPMethod=@"POST"; request.timeoutInterval=70; [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"]; [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"]; [request setValue:[NSString stringWithFormat:@"Bearer %@",token] forHTTPHeaderField:@"Authorization"]; request.HTTPBody=[NSJSONSerialization dataWithJSONObject:@{ @"action":@"generate_workshop_asset", @"slot":@"player", @"prompt":[prompt stringByAppendingString:NSLocalizedString(@"BRPennySlot.NcreateABoldIsolatedFiveReel", nil)], @"output_format":@"png", @"background":@"transparent", @"require_transparent_png":@YES } options:0 error:nil]; [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) { NSDictionary *json=data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil; dispatch_async(dispatch_get_main_queue(), ^{ if (networkError) { completion(nil,NSLocalizedString(@"BRPennySlot.NetworkErrorPleaseTryAgain", nil)); return; } NSHTTPURLResponse *http=(NSHTTPURLResponse *)response; if (http.statusCode==402) { completion(nil,NSLocalizedString(@"BRPennySlot.NotEnoughEzCoinsToGenerate", nil)); return; } NSData *png=[json[@"b64_json"] isKindOfClass:NSString.class] ? [[NSData alloc] initWithBase64EncodedString:json[@"b64_json"] options:0] : nil; UIImage *image=[UIImage imageWithData:png]; completion(image,image ? nil : (json[@"error"] ?: NSLocalizedString(@"BRPennySlot.ImageGenerationFailed", nil))); }); }] resume]; }]; }

- (void)refreshState {
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) { if (!self.spinning) { self.knownBalance = balance; self.balanceChecked = YES; self.balanceLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Balance.Value", nil), EZCommaBalance(balance)]; } }];
    [self request:@{@"action":@"status"} completion:^(NSDictionary *result, NSString *error) {
        if (self.spinning) return;
        if (error) { self.messageLabel.text = error; return; }
        self.freeSpinsRemaining = [result[@"free_spins_remaining"] integerValue];
        if (self.freeSpinsRemaining > 0) {
            self.lines = [result[@"lines"] integerValue]; NSInteger found = [PennyBets() indexOfObject:result[@"bet_per_line"]]; if (found != NSNotFound) self.betIndex = found;
            [self.betButton setTitle:[NSString stringWithFormat:NSLocalizedString(@"BRSlot.Control.BetPerLineValue", nil),(long)self.betPerLine] forState:UIControlStateNormal];
        }
        [self updateBonusLabel];
    }];
}
- (void)updateBonusLabel { self.bonusLabel.text = self.freeSpinsRemaining > 0 ? [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Penny.FreeSpinsRemaining", nil),(long)self.freeSpinsRemaining] : NSLocalizedString(@"BRSlot.Penny.ScatterReward", nil); self.betButton.enabled = self.freeSpinsRemaining == 0 && !self.spinning; if (self.freeSpinsRemaining == 0) self.lines = 9; }
- (void)request:(NSDictionary *)payload completion:(void (^)(NSDictionary *, NSString *))completion {
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *authError) {
        if (!token) { dispatch_async(dispatch_get_main_queue(), ^{ completion(nil,NSLocalizedString(@"BRSlot.Penny.SignIn", nil)); }); return; }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/ez-penny-slot-spin"]]];
        request.HTTPMethod = @"POST"; request.timeoutInterval = 25;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
        [request setValue:[NSString stringWithFormat:@"Bearer %@",token] forHTTPHeaderField:@"Authorization"];
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
        [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) {
            NSDictionary *result = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{ completion(result, networkError.localizedDescription ?: result[@"reason"] ?: result[@"error"]); });
        }] resume];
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
    [self refreshSpinButtonTitle];
    self.messageLabel.text = NSLocalizedStringWithDefaultValue(@"BRSlot.Penny.AutoSpin.On", nil, NSBundle.mainBundle, @"Auto-spin on — tap SPIN to stop", nil);
    self.messageLabel.textColor = [UIColor colorWithWhite:.85 alpha:1];
    [self autoSpinNext];
}

- (void)refreshSpinButtonTitle {
    [self.spinButton setTitle:self.autoSpinActive ? NSLocalizedStringWithDefaultValue(@"BRSlot.Penny.AutoSpin.Stop", nil, NSBundle.mainBundle, @"STOP", nil) : NSLocalizedString(@"BRSlot.Control.Spin", nil) forState:UIControlStateNormal];
}

- (void)ez_stopAutoSpinOnBackground {
    [self stopAutoSpin];
}

- (void)stopAutoSpin {
    if (!self.autoSpinActive) return;
    self.autoSpinActive = NO;
    self.autoSpinToken++;
    [self refreshSpinButtonTitle];
    self.messageLabel.text = NSLocalizedStringWithDefaultValue(@"BRSlot.Penny.AutoSpin.Off", nil, NSBundle.mainBundle, @"Auto-spin off", nil);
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
    NSInteger wager = self.lines * self.betPerLine;
    if (self.freeSpinsRemaining == 0 && self.balanceChecked && self.knownBalance < wager) {
        [self stopAutoSpin];
        [self finishWithError:[NSString stringWithFormat:NSLocalizedString(@"BRSlot.Penny.NeedCoins", nil), (long)wager]];
        [self showCoinStore];
        return;
    }
    [self fireSpin];
}

- (void)fireSpin {
    if (self.spinning) return;
    [BRSlotChrome finishAndDismissWinCountUpInView:self.view];
    self.spinning = YES; self.spinButton.enabled = YES; self.maxButton.enabled = self.customizeButton.enabled = NO; [self updateBonusLabel];
    [self.winOverlay removeFromSuperview]; self.winOverlay=nil; self.celebrating=NO; [self playTheme:@"brainrot-theme1"];
    [self clearLineHighlights];
    if (self.freeSpinsRemaining > 0) { self.messageLabel.text = NSLocalizedString(@"BRSlot.Penny.FreeSpin", nil); [self beginSpin]; return; }
    NSInteger wager = self.lines*self.betPerLine;
    if (self.balanceChecked) {
        // Balance was verified on entry, after the last settled spin, or on
        // the last bet change — trust the cache and fire immediately
        // instead of waiting on a round trip.
        if (self.knownBalance < wager) { [self finishWithError:[NSString stringWithFormat:NSLocalizedString(@"BRSlot.Penny.NeedCoins", nil),(long)wager]]; [self showCoinStore]; return; }
        [self beginSpin];
        return;
    }
    NSNumber *cachedBalance = EZEntitlementManager.shared.coinBalance;
    if (cachedBalance) {
        self.knownBalance = cachedBalance.integerValue;
        self.spinsToBust = wager > 0 ? self.knownBalance / wager : 0;
        if (self.spinsToBust > 1) { self.balanceChecked = YES; [self beginSpin]; return; }
    }
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        self.knownBalance = balance; self.balanceChecked = YES;
        self.balanceLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Balance.Value", nil), EZCommaBalance(balance)];
        if (balance < wager) { [self finishWithError:[NSString stringWithFormat:NSLocalizedString(@"BRSlot.Penny.NeedCoins", nil),(long)wager]]; [self showCoinStore]; return; }
        [self beginSpin];
    }];
}
- (void)beginSpin {

    self.messageLabel.text = NSLocalizedString(@"BRSlot.Spinning", nil); NSUInteger animationID = ++self.animationID;
    NSMutableArray *before = [NSMutableArray arrayWithCapacity:5];
    for (NSArray<UIImageView *> *column in self.reels) { NSMutableArray *symbols = [NSMutableArray arrayWithCapacity:3]; for (UIImageView *tile in column) [symbols addObject:tile.accessibilityIdentifier ?: @"cherry"]; [before addObject:symbols]; }
    self.preSpinBoard = before;
    for (NSInteger tick=0;tick<5;tick++) dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(tick*.11*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ if (!self.spinning || self.animationID != animationID) return; for (NSArray *col in self.reels) for (UIImageView *tile in col) [self setSymbol:PennySymbols()[arc4random_uniform((uint32_t)PennySymbols().count)] onTile:tile]; });
    [self request:@{@"lines":@(self.lines),@"bet_per_line":@(self.betPerLine)} completion:^(NSDictionary *result, NSString *error) {
        if (error || ![result[@"reels"] isKindOfClass:NSArray.class]) { [EZAppErrorReporter reportSource:@"penny" code:@"spin_failed" message:error]; [self finishWithError:error ?: NSLocalizedString(@"BRPennySlot.SpinFailedBalanceUnchanged", nil)]; [self refreshState]; if ([error.localizedLowercaseString containsString:@"insufficient"]) [self showCoinStore]; return; }
        [self reveal:result];
    }];
}
- (void)reveal:(NSDictionary *)result {
    NSArray *columns = result[@"reels"];
    if (columns.count != 5) { [EZAppErrorReporter reportSource:@"penny" code:@"invalid_spin" message:@"Invalid spin result"]; [self finishWithError:NSLocalizedString(@"BRSlot.Error.InvalidSpin", nil)]; return; }
    for (NSArray *column in columns) if (![column isKindOfClass:NSArray.class] || column.count != 3) { [EZAppErrorReporter reportSource:@"penny" code:@"invalid_spin" message:@"Invalid spin result"]; [self finishWithError:NSLocalizedString(@"BRSlot.Error.InvalidSpin", nil)]; return; }
    self.preSpinBoard = nil;
    ++self.animationID;
    for (NSInteger col=0;col<5;col++) {
        NSArray *symbols=columns[col];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)((self.slamRequested ? 0 : col*.10)*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ for (NSInteger row=0;row<3;row++) [self setSymbol:symbols[row] onTile:self.reels[col][row]]; });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)((self.slamRequested ? 0 : .56)*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        [EZRewardsManager.shared syncSoon]; NSInteger payout=[result[@"payout"] integerValue],balance=[result[@"balance"] integerValue],awarded=[result[@"free_spins_awarded"] integerValue];
        self.freeSpinsRemaining=[result[@"free_spins_remaining"] integerValue]; [self updateBonusLabel];
        BOOL wasFreeSpin=[result[@"was_free_spin"] boolValue];
        if (wasFreeSpin) self.freeSpinSessionTotal+=payout;
        [EZEntitlementManager.shared applyKnownBalance:balance]; self.knownBalance = balance; self.balanceChecked = YES; self.balanceLabel.text=[NSString stringWithFormat:NSLocalizedString(@"BRSlot.Balance.Value", nil), EZCommaBalance(balance)];
        [self clearLineHighlights];
        NSMutableArray *winLines=[NSMutableArray array];
        for (NSDictionary *line in result[@"winning_lines"]) { if (![line isKindOfClass:NSDictionary.class]) continue; NSArray *rows=[line[@"rows"] isKindOfClass:NSArray.class]?line[@"rows"]:@[]; NSInteger matches=MIN([line[@"matches"] integerValue],5); NSMutableArray *coords=[NSMutableArray array]; for (NSInteger col=0;col<matches && col<(NSInteger)rows.count;col++) { NSInteger row=[rows[col] integerValue]; if (row>=0 && row<3) [coords addObject:@[@(col),@(row)]]; } if (coords.count) [winLines addObject:coords]; }
        if (winLines.count) [self celebrateWinLines:winLines step:0 passes:(winLines.count<=2?4:winLines.count<=4?3:2) celebrationID:self.lineCelebrationID];
        self.messageLabel.text = awarded ? [NSString stringWithFormat:@"⚡ %@%@", [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Win.FreeSpinsAward", nil), (long)awarded], payout ? [NSString stringWithFormat:@" %@", [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Win.Coins", nil), (long)payout]] : @""] : payout ? [NSString stringWithFormat:NSLocalizedString([result[@"win_lines"] integerValue] == 1 ? @"BRSlot.Win.LinesResultOne" : @"BRSlot.Win.LinesResult", nil), (long)payout, [result[@"win_lines"] integerValue]] : [result[@"was_free_spin"] boolValue] ? NSLocalizedString(@"BRSlot.Win.FreeSpinNoWin", nil) : [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Win.NoWin", nil), (long)[result[@"wager"] integerValue]];
        self.messageLabel.textColor=(payout || awarded) ? UIColor.systemYellowColor : [UIColor colorWithWhite:.8 alpha:1];
        if (payout || awarded) { [self playTheme:@"brainrot-theme2"]; [self showWin:payout awarded:awarded]; }
        // Win tiers measure payout against the spin's real bet. The
        // server's "wager" is the amount charged \u2014 0 on free spins \u2014
        // and its response carries no "bet_coins", so the real bet is
        // the shape the spin played at: lines x bet_per_line.
        NSInteger spinBet = MAX([result[@"wager"] integerValue], [result[@"lines"] integerValue] * [result[@"bet_per_line"] integerValue]);
        if (payout >= 20 * MAX(1, spinBet)) [self.winGIF captureCelebration]; else { if (BRSlotSoundEnabled()) { [self.lossPlayer stop]; self.lossPlayer.currentTime=0; [self.lossPlayer play]; } [self playTheme:@"brainrot-theme1"]; }
        self.spinning=NO; self.spinButton.enabled=self.maxButton.enabled=self.customizeButton.enabled=YES; [self updateBonusLabel]; if (self.autoSpinActive) [self scheduleAutoSpinNext];
        if (self.slamRequested) {
            self.slamRequested = NO;
            if (!wasFreeSpin && self.freeSpinsRemaining == 0 && !self.autoSpinActive) {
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
        }
        if (balance==0 && self.freeSpinsRemaining==0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(.5*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ [self showCoinStore]; });
        if (wasFreeSpin && self.freeSpinsRemaining==0 && self.freeSpinSessionTotal>0) { NSInteger total=self.freeSpinSessionTotal; self.freeSpinSessionTotal=0; dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(.75*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ [self showFreeSpinsComplete:total]; if (total >= 20 * MAX(1, spinBet)) [self.winGIF captureCelebration]; }); }
    });
}
- (void)clearLineHighlights { self.lineCelebrationID++; for (NSArray *col in self.reels) for (UIImageView *tile in col) { [tile.layer removeAllAnimations]; tile.transform=CGAffineTransformIdentity; tile.backgroundColor=UIColor.whiteColor; tile.layer.borderWidth=0; tile.layer.borderColor=nil; } }
// Shows ONE winning line at a time — colored border, tinted tiles, and a
// staggered pop on its symbols — cycling through every line for a few
// passes, then leaves all lines lit at once, each in its own color.
- (void)celebrateWinLines:(NSArray *)lines step:(NSInteger)step passes:(NSInteger)passes celebrationID:(NSUInteger)celebrationID {
    if (celebrationID != self.lineCelebrationID) return;
    if (step >= (NSInteger)lines.count * passes) { for (NSInteger i=0;i<(NSInteger)lines.count;i++) [self applyWinLine:lines[i] index:i celebrate:NO]; return; }
    for (NSArray *col in self.reels) for (UIImageView *tile in col) { tile.layer.borderWidth=0; tile.layer.borderColor=nil; tile.backgroundColor=UIColor.whiteColor; tile.transform=CGAffineTransformIdentity; }
    NSInteger lineIndex = step % (NSInteger)lines.count;
    [self applyWinLine:lines[lineIndex] index:lineIndex celebrate:YES];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.65*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ [self celebrateWinLines:lines step:step+1 passes:passes celebrationID:celebrationID]; });
}
- (void)applyWinLine:(NSArray *)coords index:(NSInteger)index celebrate:(BOOL)celebrate {
    NSArray *palette=@[ @[@1.0,@0.77,@0.08], @[@1.0,@0.25,@0.55], @[@0.15,@0.85,@1.0], @[@0.35,@1.0,@0.55], @[@0.72,@0.45,@1.0] ];
    NSArray *rgb=palette[index%(NSInteger)palette.count];
    UIColor *border=[UIColor colorWithRed:[rgb[0] doubleValue] green:[rgb[1] doubleValue] blue:[rgb[2] doubleValue] alpha:1];
    UIColor *tint=[UIColor colorWithRed:[rgb[0] doubleValue]*.28+.72 green:[rgb[1] doubleValue]*.28+.72 blue:[rgb[2] doubleValue]*.28+.72 alpha:1];
    for (NSArray *coord in coords) { UIImageView *tile=self.reels[[coord[0] integerValue]][[coord[1] integerValue]]; tile.layer.borderWidth=3; tile.layer.borderColor=border.CGColor; tile.backgroundColor=tint; if (!celebrate) continue; dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)([coord[0] integerValue]*.13*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ [UIView animateWithDuration:.22 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{ tile.transform=CGAffineTransformMakeScale(1.22,1.22); } completion:^(__unused BOOL done){ [UIView animateWithDuration:.5 delay:0 usingSpringWithDamping:.5 initialSpringVelocity:.35 options:0 animations:^{ tile.transform=CGAffineTransformIdentity; } completion:nil]; }]; }); }
}
- (void)finishWithError:(NSString *)message { self.slamRequested = NO; self.slamHold = NO; ++self.animationID; self.balanceChecked = NO; self.autoSpinActive = NO; self.autoSpinToken++; [self refreshSpinButtonTitle]; [self clearLineHighlights]; if (self.preSpinBoard.count == 5) { for (NSInteger col=0;col<5;col++) for (NSInteger row=0;row<3;row++) [self setSymbol:self.preSpinBoard[col][row] onTile:self.reels[col][row]]; self.preSpinBoard=nil; } self.spinning=NO; self.spinButton.enabled=self.maxButton.enabled=self.customizeButton.enabled=YES; [self updateBonusLabel]; self.messageLabel.text=message; self.messageLabel.textColor=UIColor.systemOrangeColor; }
- (void)showCoinStore {
    if (self.presentedViewController) return;
    EZCoinStoreViewController *store=[EZCoinStoreViewController new]; store.showLowCoinsWarning=YES; store.triggeringFeatureName=NSLocalizedString(@"BRSlot.Penny.StoreFeature", nil);
    UINavigationController *nav=[[UINavigationController alloc] initWithRootViewController:store]; nav.modalPresentationStyle=UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}
- (void)setupAudio { // Playback + MixWithOthers: slot audio layers over whatever is already
    // playing (the shared EZMediaPlayerManager owns the session and the Now
    // Playing controls). The old Ambient category stripped background
    // playback and the lock-screen / Control Center controls from the music.
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil]; NSURL *url=[[NSBundle mainBundle] URLForResource:@"hurt-player" withExtension:@"m4a" subdirectory:@"sounds"]; if (!url) url=[[NSBundle mainBundle] URLForResource:@"hurt-player" withExtension:@"aiff" subdirectory:@"sounds"]; if (!url) url=[[NSBundle mainBundle] URLForResource:@"hurt-player" withExtension:@"aiff"]; if (url) { self.lossPlayer=[[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil]; self.lossPlayer.volume=.7; [self.lossPlayer prepareToPlay]; } }
- (void)br_slotSoundSettingChanged { if (BRSlotSoundEnabled()) return; [self.musicPlayer stop]; [self.lossPlayer stop]; }
- (void)playTheme:(NSString *)name { if (!BRSlotSoundEnabled()) return; if ([self.musicPlayer.url.lastPathComponent isEqualToString:[name stringByAppendingString:@".mp3"]]) { if (!self.musicPlayer.isPlaying) [self.musicPlayer play]; return; } NSURL *url=[[NSBundle mainBundle] URLForResource:name withExtension:@"mp3" subdirectory:@"sounds"]; if (!url) url=[[NSBundle mainBundle] URLForResource:name withExtension:@"mp3"]; if (!url) return; [self.musicPlayer stop]; self.musicPlayer=[[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil]; self.musicPlayer.delegate=self; self.musicPlayer.numberOfLoops=[name isEqualToString:@"brainrot-theme2"]?0:-1; self.musicPlayer.volume=.32; [self.musicPlayer prepareToPlay]; [self.musicPlayer play]; }
- (void)showWin:(NSInteger)payout awarded:(NSInteger)awarded {
    UIView *overlay=[[UIView alloc] initWithFrame:self.view.bounds]; overlay.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight; overlay.userInteractionEnabled=NO; self.winOverlay=overlay; self.celebrating=YES; [self.view addSubview:overlay];
    NSString *winTitle = awarded ? [NSString stringWithFormat:NSLocalizedString(@"BRPennySlot.LdFreeSpins", nil), (long)awarded] : NSLocalizedString(@"BRPennySlot.Winner", nil);
    UIView *card = [BRSlotChrome winCountUpWithTitle:winTitle amount:payout width:self.view.bounds.size.width - 32];
    card.frame = [BRSlotChrome winCountUpFrameInView:self.view overView:self.machineView];
    [overlay addSubview:card];
    [self coinWave:overlay];
}
- (void)showFreeSpinsComplete:(NSInteger)total {
    [self playTheme:@"brainrot-theme2"];
    UIView *overlay=[[UIView alloc] initWithFrame:self.view.bounds]; overlay.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight; overlay.userInteractionEnabled=NO; self.winOverlay=overlay; self.celebrating=YES; [self.view addSubview:overlay];
    UIView *card = [BRSlotChrome winCountUpWithTitle:NSLocalizedString(@"BRPennySlot.FreeSpinsComplete", nil) amount:total width:self.view.bounds.size.width - 32];
    card.frame = [BRSlotChrome winCountUpFrameInView:self.view overView:self.machineView];
    [overlay addSubview:card];
    [self coinWave:overlay];
}
- (void)coinWave:(UIView *)overlay { if (!self.celebrating || overlay!=self.winOverlay) return; UIImage *coin=[UIImage imageNamed:@"EZCoin"]; CGFloat baseX=CGRectGetMidX(overlay.bounds),bottom=CGRectGetMaxY(overlay.bounds)-40; for (NSInteger i=0;i<24;i++) { UIImageView *particle=[[UIImageView alloc] initWithImage:coin]; particle.frame=CGRectMake(baseX,bottom,20,20); [overlay insertSubview:particle atIndex:0]; CGFloat x=baseX+(NSInteger)arc4random_uniform(300)-150,y=100+arc4random_uniform(250); [UIView animateWithDuration:1.1 delay:arc4random_uniform(12)/100.0 options:0 animations:^{ particle.center=CGPointMake(x,y); particle.alpha=0; } completion:^(__unused BOOL done){ [particle removeFromSuperview]; }]; } dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(1.05*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ [self coinWave:overlay]; }); }
- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag { if (player!=self.musicPlayer || !self.celebrating) return; self.celebrating=NO; [self.winOverlay removeFromSuperview]; self.winOverlay=nil; [self playTheme:@"brainrot-theme1"]; }
- (void)showOdds {
    UIViewController *sheet=[UIViewController new]; sheet.view.backgroundColor=[UIColor colorWithRed:.07 green:.03 blue:.16 alpha:1]; sheet.modalPresentationStyle=UIModalPresentationPageSheet; sheet.sheetPresentationController.prefersGrabberVisible=YES; sheet.sheetPresentationController.detents=@[[UISheetPresentationControllerDetent mediumDetent],[UISheetPresentationControllerDetent largeDetent]];
    UITextView *text=[UITextView new]; text.editable=NO; text.selectable=NO; text.backgroundColor=UIColor.clearColor; text.textColor=UIColor.whiteColor; text.font=[UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightMedium]; text.textContainerInset=UIEdgeInsetsMake(24,18,28,18); text.translatesAutoresizingMaskIntoConstraints=NO; [sheet.view addSubview:text];
    text.text=@"PENNY SLOTS PAYOUTS\n\n3, 4, or 5 consecutive symbols from the left on an active line pay per coin bet on that line:\n\n🍒 Cherry       8× / 19× / 55×\n▰ Bar          12× / 34× / 110×\n▰▰ Double Bar  19× / 55× / 172×\n▰▰▰ Triple Bar 27× / 80× / 258×\n🔔 Bell        43× / 123× / 430×\n♦ Diamond     74× / 221× / 738×\n7 Seven      154× / 492× / 1476×\n🧠 Brain      308× / 923× / 3075×\n\n🪙 EZCoin is a scatter anywhere on the board: exactly 3 = 5 free spins, exactly 4 = 15, 5 or more = 25. Free spins keep your active lines and bet; every line win pays 2×. Scatters during free spins add more. Theoretical long-run RTP is about 93%; results vary.";
    [NSLayoutConstraint activateConstraints:@[[text.topAnchor constraintEqualToAnchor:sheet.view.safeAreaLayoutGuide.topAnchor],[text.leadingAnchor constraintEqualToAnchor:sheet.view.leadingAnchor],[text.trailingAnchor constraintEqualToAnchor:sheet.view.trailingAnchor],[text.bottomAnchor constraintEqualToAnchor:sheet.view.safeAreaLayoutGuide.bottomAnchor]]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (BRWinGIFRecorder *)winGIF {
    if (!_winGIF) _winGIF = [[BRWinGIFRecorder alloc] initWithHostViewController:self fileBaseName:@"penny-big-win"];
    return _winGIF;
}

@end
