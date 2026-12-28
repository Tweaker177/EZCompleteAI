// BRNitroRallySlotViewController.m
// EZCompleteUI — Nitro Rally
//
// Client half of the `ez-nitro-rally-spin` edge function. The server owns the
// reels, every payout, the nitro meter and all EZ Coins; this screen renders
// what it is told and stages the drama:
//   - reels blur while the request is in flight, then land left to right
//   - each nitro canister that lands rings a bell one pentatonic step higher;
//     from the second one an engine revs up and the remaining reels slow down
//   - flag wilds fall in after the reels stop; neighbouring wild reels merge
//     into one big waving flag that covers all three rows
//   - after the wins, every nitro canister flies into the track meter and the
//     car moves toward the finish; a full meter launches the car across the
//     line and pays out
//   - 3+ nitros on a paid spin start the free-spins race: a grid of cars, a
//     waved flag, then the free spins auto-play on the reels while the car
//     races through the x2-x5 checkpoints; the final multiplier lands on
//     everything the free spins won
//   - hold SPIN for a second to auto-spin; the big celebrations (BIG / HUGE /
//     MEGA WIN, JACKPOT) are quietly snapshotted into a GIF the player can
//     download when the celebration ends
// All art and sound are generated in code (BRNitroRallyArt / Audio).

#import "BRNitroRallySlotViewController.h"
#import "BRSlotChatBar.h"
#import "BRWinGIFRecorder.h"
#import "BRNitroRallyArt.h"
#import "BRNitroRallyAudio.h"
#import "EZAuthManager.h"
#import "EZRewardsManager.h"
#import "EZEntitlementManager.h"
#import "EZSupabaseConfig.h"
#import "EZAppErrorReporter.h"
#import "EZCoinStoreViewController.h"
#import "helpers.h"
#import <ImageIO/ImageIO.h>
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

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


#define NRLoc(key, en) NSLocalizedStringWithDefaultValue(key, nil, NSBundle.mainBundle, en, nil)

#define NR_REELS 5
#define NR_ROWS 3
#define NR_MAX_LINES 9
#define NR_MAX_NITRO 5

static NSString *const kNRMutedKey = @"BRNitroRallyMuted";
static NSString *const kNRLinesKey = @"BRNitroRallyLines";
static NSString *const kNRBetKey = @"BRNitroRallyBetIndex";
static NSString *const kNRVIPBetKey = @"BRNitroRallyVIPBetIndex";
static NSString *const kNRMeterKey = @"BRNitroRallyMeterNitro";   // display cache only; the server owns the real count
static const NSInteger kNRLoopPeriod = 8;        // cells in the seamless blur loop
static const CGFloat kNRLoopSpeed = 22.0;        // cells per second while blurring
static const CGFloat kNRCarW = 54, kNRCarH = 27;

static NSArray<NSNumber *> *NRBets(void) { return @[@1, @5, @10, @15, @25]; }
static NSArray<NSNumber *> *NRVIPBets(void) { return @[@1, @5, @10, @15, @25, @50, @75, @125, @175, @275]; }

static UIColor *NRC(uint32_t hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0 green:((hex >> 8) & 0xFF) / 255.0 blue:(hex & 0xFF) / 255.0 alpha:1];
}
static UIColor *NRGold(void) { return NRC(0xFFC93C); }

static NSArray<UIColor *> *NRLineColors(void);

static NSString *NRNum(NSInteger n) {
    static NSNumberFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ formatter = [NSNumberFormatter new]; formatter.numberStyle = NSNumberFormatterDecimalStyle; });
    return [formatter stringFromNumber:@(n)] ?: [NSString stringWithFormat:@"%ld", (long)n];
}

/// NSNull-safe JSON readers: a null or mistyped value must fail closed.
static NSInteger NRInteger(id value) { return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0; }
static BOOL NRBool(id value) { return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : NO; }
static NSString *NRString(id value) { return [value isKindOfClass:NSString.class] && ((NSString *)value).length ? value : nil; }

/// Random symbol for the blur. Nitro only appears when `allowNitro`, and the
/// flag never does, so a stopped reel never shows a stray scatter or wild
/// next to the real result.
static int NRFiller(BOOL allowNitro) {
    if (allowNitro && arc4random_uniform(EZRewardsManager.shared.luckyCharmActive ? 12 : 18) == 0) return NRSymbolNitro;
    return (int)arc4random_uniform(NRSymbolFlag);
}

/// Confetti and burst pieces: 0 a gold coin, 1 a cyan diamond, 2 a red diamond.
static UIImage *NRParticleImage(int kind) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 2;
    CGSize size = CGSizeMake(18, 18);
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        if (kind == 0) {
            UIBezierPath *path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(1, 1, 16, 16)];
            [path appendPath:[UIBezierPath bezierPathWithRect:CGRectMake(6.5, 6.5, 5, 5)]];
            path.usesEvenOddFillRule = YES;
            [NRGold() setFill]; [path fill];
            [NRC(0x9A6A08) setStroke]; path.lineWidth = 1; [path stroke];
        } else {
            UIBezierPath *path = [UIBezierPath bezierPath];
            [path moveToPoint:CGPointMake(9, 1)]; [path addLineToPoint:CGPointMake(15, 9)];
            [path addLineToPoint:CGPointMake(9, 17)]; [path addLineToPoint:CGPointMake(3, 9)]; [path closePath];
            [(kind == 1 ? NRC(0x4FD8FF) : NRC(0xE8262E)) setFill]; [path fill];
            [UIColor.whiteColor setStroke]; path.lineWidth = 1.2; [path stroke];
        }
    }];
}

/// Heavy italic system font (UIFont has no italic-with-weight initialiser).
static UIFont *NRItalic(CGFloat size, UIFontWeight weight) {
    UIFont *base = [UIFont systemFontOfSize:size weight:weight];
    UIFontDescriptor *descriptor = [base.fontDescriptor fontDescriptorWithSymbolicTraits:UIFontDescriptorTraitItalic];
    return descriptor ? [UIFont fontWithDescriptor:descriptor size:size] : base;
}

/// A tiling black-and-white chequer pattern colour (16 x 16 pt tile).
static UIColor *NRChequerColor(void) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 2;
    UIImage *tile = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(16, 16) format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [UIColor.whiteColor setFill]; UIRectFill(CGRectMake(0, 0, 16, 16));
        [NRC(0x14161C) setFill];
        UIRectFill(CGRectMake(0, 0, 8, 8)); UIRectFill(CGRectMake(8, 8, 8, 8));
    }];
    return [UIColor colorWithPatternImage:tile];
}

#pragma mark - Gradient view

@interface NRGradientView : UIView
@property (nonatomic, readonly) CAGradientLayer *gradientLayer;
@end
@implementation NRGradientView
+ (Class)layerClass { return [CAGradientLayer class]; }
- (CAGradientLayer *)gradientLayer { return (CAGradientLayer *)self.layer; }
@end

#pragma mark - Gradient button

/// A button filled with a vertical gradient, with an optional glossy sheen
/// across its top half and a small press-down scale while it is held.
@interface NRControlButton : UIButton
@property (nonatomic, strong) CAGradientLayer *fillGradient;
@property (nonatomic, strong) CAGradientLayer *glossGradient;
@end

@implementation NRControlButton

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _fillGradient = [CAGradientLayer layer];
        _fillGradient.startPoint = CGPointMake(.5, 0);
        _fillGradient.endPoint = CGPointMake(.5, 1);
        [self.layer insertSublayer:_fillGradient atIndex:0];
        _glossGradient = [CAGradientLayer layer];
        _glossGradient.colors = @[(id)[UIColor colorWithWhite:1 alpha:.38].CGColor, (id)[UIColor colorWithWhite:1 alpha:0].CGColor];
        _glossGradient.startPoint = CGPointMake(.5, 0);
        _glossGradient.endPoint = CGPointMake(.5, 1);
        _glossGradient.hidden = YES;
        [self.layer insertSublayer:_glossGradient atIndex:1];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.fillGradient.frame = self.bounds;
    self.fillGradient.cornerRadius = self.layer.cornerRadius;
    self.glossGradient.frame = CGRectMake(0, 0, self.bounds.size.width, self.bounds.size.height * .55);
    self.glossGradient.cornerRadius = self.layer.cornerRadius;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:.14 animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(.965, .965) : CGAffineTransformIdentity;
    }];
}

@end

#pragma mark - Pay table sheet

// Display only: the server decides every payout. Keep in step with PAYS in
// the edge function if the table is ever retuned.
static const int kNRPays[8][3] = {
    {5, 15, 48}, {8, 20, 61}, {10, 27, 79}, {13, 37, 105},
    {20, 61, 166}, {34, 106, 316}, {64, 200, 636}, {127, 421, 1578}
};

@interface NRPaytableViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic) BOOL vipMode;
@end

@implementation NRPaytableViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = NRC(0x10131F);
    UISheetPresentationController *sheet = self.sheetPresentationController;
    if (sheet) {
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = self.vipMode ? [NRLoc(@"BRSlot.NR.Pays.Title", NSLocalizedString(@"BRNitroRallySlot.NitroRallyPays", nil)) stringByAppendingString:@" VIP"] : NRLoc(@"BRSlot.NR.Pays.Title", NSLocalizedString(@"BRNitroRallySlot.NitroRallyPays", nil));
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightHeavy];
    title.textColor = NRGold();
    title.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:title];

    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    self.table.backgroundColor = UIColor.clearColor;
    self.table.separatorColor = [NRGold() colorWithAlphaComponent:.25];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.allowsSelection = NO;
    self.table.rowHeight = 62;
    UILabel *footer = [UILabel new];
    footer.numberOfLines = 0;
    footer.textColor = [UIColor colorWithWhite:1 alpha:.82];
    footer.font = [UIFont systemFontOfSize:13];
    footer.text = NRLoc(@"BRSlot.NR.Pays.Rules",
        @"HOW TO PLAY\n\n• 9 paylines. Matching symbols pay left to right from reel 1: 3, 4 or 5 in a row. Prizes multiply your bet per line.\n• FLAG WILDS substitute for every symbol except nitro. Sometimes whole reels turn into flags and drop in; neighbouring wild reels join into one big flag. A line that starts with 3 or more flags pays as the race car.\n• NITRO canisters pay nothing on their own, but every one that lands (on any spin) flies into the meter above the reels and pushes your car toward the finish line.\n• When the car crosses the line the meter pays 4 to 5 times your total bet, then starts over. It remembers its level between visits.\n• FREE SPINS RACE: land 3, 4 or 5 nitros on one paid spin to win 10, 15 or 25 free spins. Free spins can land more nitros and retrigger.\n• Flag wilds fall far more often in free spins, and every free spin is a race: flag reels and nitros move your car forward, and every 5 spaces raises the multiplier — ×2, ×3, ×4, up to ×5. The multiplier applies to everything the free spins win.\n• Hold SPIN for a second to start auto-spin. Tap SPIN again to stop.\n• Spins and payouts are decided on the server.");
    if (self.vipMode) footer.text = [footer.text stringByAppendingString:NRLoc(@"BRSlot.NR.Pays.VIP",
        @"\n• VIP — bets to 275 a line (2,475 a spin) and richer line pays than the normal machine: every line win is scaled up from the values in the table above, while the nitro meter still pays 4–5× your total bet.")];
    CGSize fit = [footer sizeThatFits:CGSizeMake(UIScreen.mainScreen.bounds.size.width - 40, CGFLOAT_MAX)];
    UIView *wrap = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 100, fit.height + 40)];
    footer.frame = CGRectMake(20, 12, UIScreen.mainScreen.bounds.size.width - 40, fit.height);
    [wrap addSubview:footer];
    self.table.tableFooterView = wrap;
    [self.view addSubview:self.table];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:18],
        [title.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [title.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [self.table.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:10],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return NRSymbolCount; }

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"pay"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"pay"];
    NRSymbol symbol = (NRSymbol)(NRSymbolCount - 1 - path.row);   // nitro, flag, then car down to cone
    cell.backgroundColor = UIColor.clearColor;
    cell.imageView.image = [BRNitroRallyArt imageForSymbol:symbol size:CGSizeMake(46, 46)];
    cell.textLabel.textColor = NRGold();
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    cell.detailTextLabel.textColor = [UIColor colorWithWhite:1 alpha:.85];
    cell.detailTextLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    cell.detailTextLabel.numberOfLines = 2;
    cell.textLabel.text = [BRNitroRallyArt nameForSymbol:symbol];
    if (symbol == NRSymbolNitro) {
        cell.detailTextLabel.text = NRLoc(@"BRSlot.NR.Pays.Nitro", NSLocalizedString(@"BRNitroRallySlot.ScatterFillsTheMeterAFull", nil));
    } else if (symbol == NRSymbolFlag) {
        cell.detailTextLabel.text = NRLoc(@"BRSlot.NR.Pays.Flag", NSLocalizedString(@"BRNitroRallySlot.WildReplacesEverythingButNitro3", nil));
    } else {
        cell.detailTextLabel.text = [NSString stringWithFormat:NRLoc(@"BRSlot.NR.Pays.Row", NSLocalizedString(@"BRNitroRallySlot.3D4D5D", nil)),
                                     kNRPays[symbol][0], kNRPays[symbol][1], kNRPays[symbol][2]];
    }
    return cell;
}

@end

#pragma mark - Main screen

@interface BRNitroRallySlotViewController ()
@property (nonatomic, strong) BRWinGIFRecorder *winGIF;
@property (nonatomic, strong) BRNitroRallyAudio *audio;
@property (nonatomic, strong) BRSlotChatBar *chatBar;
@property (nonatomic, strong) NRGradientView *background;
@property (nonatomic, strong) UIImageView *sceneryView;          // code-drawn circuit backdrop behind the header
@property (nonatomic, strong) UIImageView *headerCarView;        // a car driving back and forth across the top
@property (nonatomic, strong) NSLayoutConstraint *headerCarLeading;
@property (nonatomic, assign) BOOL carDriveActive;
@property (nonatomic, assign) CGFloat backdropWidth;
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIStackView *controlsStack;
@property (nonatomic, strong) UIStackView *infoStack;
@property (nonatomic, strong) UIStackView *winBlock;   // WIN stat block; left rail in landscape, infoStack in portrait
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) NSMutableArray<UIView *> *messageSideViews;
@property (nonatomic, strong) NSLayoutConstraint *infoInsetTop, *infoInsetBottom, *infoInsetLeading, *infoInsetTrailing;
@property (nonatomic, strong) NSLayoutConstraint *messageLeading, *messageTrailing, *totalBetLeading, *totalBetTrailing;
@property (nonatomic, strong) NSLayoutConstraint *meterHeightConstraint;
@property (nonatomic, strong) NSLayoutConstraint *balanceWidthConstraint, *winWidthConstraint;
@property (nonatomic, strong) NSLayoutConstraint *bannerHeightConstraint;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *portraitConstraints;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *landscapeConstraints;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *landscapeWinConstraints;
@property (nonatomic, assign) BOOL landscapeLayoutActive;
@property (nonatomic, strong) UILabel *balanceLabel, *winLabel, *winCaptionLabel, *bannerLabel, *messageLabel, *totalBetLabel;
@property (nonatomic, strong) NRGradientView *infoCard;
@property (nonatomic, strong) UIView *machine;
@property (nonatomic, strong) UIView *meterView;                 // caption + track
@property (nonatomic, strong) UIImageView *trackView;            // the road the car drives along
@property (nonatomic, strong) UIView *meterFill;                 // glowing nitro trail behind the car
@property (nonatomic, strong) CAGradientLayer *meterGradient;
@property (nonatomic, strong) UIImageView *meterCar;
@property (nonatomic, strong) NSMutableArray<UIView *> *reelViews;
@property (nonatomic, strong) NSMutableArray<UIView *> *strips;
@property (nonatomic, strong) NSMutableArray<NSMutableArray<UIImageView *> *> *stripCells;
@property (nonatomic, strong) NSMutableArray<NSMutableArray<UIView *> *> *highlights;
@property (nonatomic, strong) NSMutableArray<UIView *> *wildMarks;     // win marks drawn above the flag blocks
@property (nonatomic, strong) NSMutableArray<UIImageView *> *wildBlocks;
@property (nonatomic, strong) UIButton *oddsButton, *betButton, *maxButton, *spinButton;
@property (nonatomic, strong) CAGradientLayer *spinMidShadow;
@property (nonatomic, strong) UIView *celebrationOverlay;
@property (nonatomic, strong) NSDictionary *result;
@property (nonatomic, strong) UIView *racePanel;
@property (nonatomic, strong) UIImageView *raceCarView;
@property (nonatomic, strong) NSMutableArray<UIImageView *> *raceRivalCars;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *raceRivalProgress;
@property (nonatomic, strong) NSMutableArray<UILabel *> *raceCheckpointLabels;
@property (nonatomic, strong) UILabel *raceMultiplierLabel, *raceStatusLabel;
@property (nonatomic, strong) UIImageView *raceFlagView;
@property (nonatomic, strong) UIView *raceIntroView, *raceStakesCard;
@property (nonatomic, strong) UILabel *raceSplashLabel;
@property (nonatomic, strong) UILabel *raceWinLabel, *raceWinSplash;
@property (nonatomic, copy) dispatch_block_t raceStakesThen;
@property (nonatomic, assign) BOOL raceSkipRequested;
@property (nonatomic, assign) CGFloat raceTrackMax, raceRoadWidth;
@end

@implementation BRNitroRallySlotViewController {
    int _grid[NR_REELS][NR_ROWS];       // the result being revealed
    int _board[NR_REELS][NR_ROWS];      // what the reels currently show
    int _nitroOnReel[NR_REELS];
    int _nitroTotal;
    BOOL _wildReel[NR_REELS];           // reels that turn to flags this spin
    BOOL _wildCovered[NR_REELS];        // reels currently hidden under a flag block
    NSInteger _lines, _betIndex;
    NSInteger _meterNitro, _meterSize;  // meter as displayed (server-authoritative)
    NSInteger _balance;                 // what the label shows
    BOOL _balanceChecked;               // _balance verified by the server (entry, settle, or bet change)
    NSInteger _spinWager;
    BOOL _busy, _leaving, _stripsBuilt, _reelsMoving, _meterBusy;
    BOOL _autoSpin, _spinHoldConsumed;
    BOOL _raceIntroSkip, _raceIntroDone;
    NSUInteger _epoch;
    NSUInteger _winGen;
    BOOL _spinSettled, _slamRespin, _slamHold;   // tap SPIN mid-reveal: settle, hold result 1s, respin
    NSInteger _spinsToBust;           // balance / wager at sit-down; recheck only near 1
    NSInteger _winFromBalance;
    BOOL _winFromSet;
    CGFloat _cellSize;
}

#pragma mark Lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];
    [EZRewardsManager.shared attachBoostIndicatorToView:self.view];

    // Auto-spin is foreground-only: if the app resigns active (device
    // lock, app switch, an incoming call) or enters the background, the
    // run stops and never resumes on its own — nobody should keep
    // wagering while they are not looking at the machine.
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(ez_stopAutoSpinOnBackground) name:UIApplicationWillResignActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(ez_stopAutoSpinOnBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    _lines = NR_MAX_LINES; // lines fixed at max; no lines picker
    NSString *betKey = self.vipMode ? kNRVIPBetKey : kNRBetKey;
    _betIndex = [[defaults objectForKey:betKey] isKindOfClass:NSNumber.class] ? MAX(0, MIN((NSInteger)[self activeBets].count - 1, [defaults integerForKey:betKey])) : 0;
    _meterSize = 50;
    _meterNitro = MAX(0, MIN(_meterSize, [defaults integerForKey:kNRMeterKey]));
    self.reelViews = [NSMutableArray array];
    self.strips = [NSMutableArray array];
    self.stripCells = [NSMutableArray array];
    self.highlights = [NSMutableArray array];
    self.wildMarks = [NSMutableArray array];
    self.wildBlocks = [NSMutableArray array];
    for (int r = 0; r < NR_REELS; r++) for (int row = 0; row < NR_ROWS; row++) _board[r][row] = NRFiller(NO);

    [self buildUI];
    self.audio = [BRNitroRallyAudio new];
    self.audio.muted = [defaults boolForKey:kNRMutedKey];
    [self.audio prepare];
    [self refreshLabels];
    [self updateControls];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reduceMotionChanged) name:UIAccessibilityReduceMotionStatusDidChangeNotification object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.audio shutdown];
}

// Landscape puts the machine in the middle with a 118pt rail on the
// left (title, meter, message, win) and the balance card above the
// controls on the right, all on one screen with no scrolling.
// Portrait keeps the original scrolling column. The two constraint sets are built in
// buildUI; this only swaps them when the orientation actually flips,
// so calling it on every layout pass is free.
- (void)applyLandscapeLayoutIfNeeded {
    if (!self.portraitConstraints || !self.landscapeConstraints) return;
    BOOL landscape = self.view.bounds.size.width > self.view.bounds.size.height;
    if (landscape == self.landscapeLayoutActive) return;
    self.landscapeLayoutActive = landscape;
    if (landscape) {
        [NSLayoutConstraint deactivateConstraints:self.portraitConstraints];
        [NSLayoutConstraint activateConstraints:self.landscapeConstraints];
    } else {
        [NSLayoutConstraint deactivateConstraints:self.landscapeConstraints];
        [NSLayoutConstraint activateConstraints:self.portraitConstraints];
    }
    self.controlsStack.axis = landscape ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
    self.scroll.scrollEnabled = !landscape;
    // The landscape rails are narrow: balance gets the full right
    // rail above the controls and the WIN block moves to the left
    // rail under the message panel (font shrink only as a last
    // resort), and the rail text wraps at full size instead of
    // truncating or squeezing. Portrait restores every value below.
    // infoStack lives inside infoCard (the right rail), so WIN
    // reparents to the card's superview (content), not the card.
    // The win constraints are built once in buildUI; this only
    // activates/deactivates them, so flips never stack duplicates.
    if (landscape) {
        [self.infoStack removeArrangedSubview:self.winBlock];
        [self.infoCard.superview addSubview:self.winBlock];
        [NSLayoutConstraint activateConstraints:self.landscapeWinConstraints];
    } else {
        [NSLayoutConstraint deactivateConstraints:self.landscapeWinConstraints];
        [self.infoStack addArrangedSubview:self.winBlock];
    }
    self.winBlock.alignment = landscape ? UIStackViewAlignmentLeading : UIStackViewAlignmentTrailing;
    self.winLabel.textAlignment = landscape ? NSTextAlignmentLeft : NSTextAlignmentRight;
    self.winCaptionLabel.textAlignment = landscape ? NSTextAlignmentLeft : NSTextAlignmentRight;
    self.infoStack.axis = landscape ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
    self.infoStack.distribution = landscape ? UIStackViewDistributionFill : UIStackViewDistributionFillEqually;
    self.infoStack.spacing = landscape ? 6 : 0;
    self.controlsStack.spacing = landscape ? 8 : 10;
    self.balanceWidthConstraint.active = landscape;
    self.winWidthConstraint.active = landscape;
    self.balanceLabel.minimumScaleFactor = landscape ? .5 : .6;
    self.winLabel.minimumScaleFactor = landscape ? .5 : .6;
    self.infoInsetTop.constant = landscape ? 8 : 10;
    self.infoInsetBottom.constant = landscape ? -8 : -10;
    self.infoInsetLeading.constant = landscape ? 8 : 14;
    self.infoInsetTrailing.constant = landscape ? -8 : -14;
    self.subtitleLabel.numberOfLines = landscape ? 2 : 1;
    self.subtitleLabel.lineBreakMode = landscape ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
    self.subtitleLabel.adjustsFontSizeToFitWidth = !landscape;
    self.bannerLabel.numberOfLines = landscape ? 0 : 1;
    self.bannerLabel.lineBreakMode = landscape ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
    self.bannerLabel.adjustsFontSizeToFitWidth = !landscape;
    self.messageLabel.numberOfLines = landscape ? 3 : 2;
    self.messageLabel.lineBreakMode = landscape ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
    self.messageLabel.adjustsFontSizeToFitWidth = !landscape;
    self.totalBetLabel.numberOfLines = landscape ? 2 : 1;
    self.totalBetLabel.lineBreakMode = landscape ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
    self.totalBetLabel.adjustsFontSizeToFitWidth = !landscape;
    self.messageLeading.constant = landscape ? 8 : 26;
    self.messageTrailing.constant = landscape ? -8 : -26;
    self.totalBetLeading.constant = landscape ? 8 : 14;
    self.totalBetTrailing.constant = landscape ? -8 : -14;
    for (UIView *sideView in self.messageSideViews) sideView.hidden = landscape;
    self.meterHeightConstraint.constant = landscape ? 91 : 61;
    self.bannerHeightConstraint.constant = landscape ? 48 : 18;
    self.scroll.contentOffset = CGPointZero;
    self.headerCarView.hidden = landscape;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self applyLandscapeLayoutIfNeeded];
    self.background.frame = self.view.bounds;
    self.spinMidShadow.frame = self.spinButton.bounds;
    self.spinMidShadow.cornerRadius = self.spinButton.layer.cornerRadius;
    CGFloat width = self.view.bounds.size.width;
    if (width > 10 && fabs(width - self.backdropWidth) > 1) {
        self.backdropWidth = width;
        // The scenery view bleeds 10pt past each edge so its parallax drift never uncovers a gap.
        self.sceneryView.image = [BRNitroRallyArt circuitBackdropWithSize:CGSizeMake(width + 20, 250)];
    }
    [self layoutReelsIfNeeded];
    [self updateMeterAnimated:NO];
}

// The header car drives back and forth across the top of the scenery,
// flipping at each end. Reduce Motion keeps it parked.
- (void)startCarDrive {
    if (!self.headerCarView || !self.headerCarLeading) return;
    if (self.carDriveActive || UIAccessibilityIsReduceMotionEnabled()) return;
    self.carDriveActive = YES;
    [self stepCarDriveToRight:YES];
}

- (void)stepCarDriveToRight:(BOOL)right {
    if (!self.carDriveActive || !self.headerCarView) return;
    CGFloat home = 18, far = MAX(home + 40, self.view.bounds.size.width - 18 - 56);
    __weak typeof(self) weakSelf = self;
    self.headerCarView.transform = right ? CGAffineTransformIdentity : CGAffineTransformMakeScale(-1, 1);
    [UIView animateWithDuration:3.4 delay:0.5 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseInOut animations:^{
        __strong typeof(weakSelf) self = weakSelf; if (!self) return;
        self.headerCarLeading.constant = right ? far : home;
        [self.headerCarView.superview layoutIfNeeded];
    } completion:^(BOOL finished) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!finished || !self || !self.carDriveActive) return;
        [self stepCarDriveToRight:!right];
    }];
}

- (void)stopCarDrive {
    self.carDriveActive = NO;
    if (!self.headerCarView) return;
    [self.headerCarView.layer removeAllAnimations];
    self.headerCarView.transform = CGAffineTransformIdentity;
    self.headerCarLeading.constant = 18;
    [self.headerCarView.superview layoutIfNeeded];
}

- (void)reduceMotionChanged {
    if (UIAccessibilityIsReduceMotionEnabled()) [self stopCarDrive];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    _leaving = NO;
    [self.audio startThemeTurbo:NO];
    [self refreshState];
    [self resumePendingRaceIfNeeded];
    if (!self.chatBar) { self.chatBar = [[BRSlotChatBar alloc] initWithRoomID:@"nitro-rally"]; self.chatBar.hostViewController = self; [self.chatBar attachToView:self.view]; }
    [self.chatBar start];
    [self startCarDrive];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController || self.isBeingDismissed) {
        _leaving = YES;
        _epoch++;
        [self stopCarDrive];
        [self.audio shutdown];
        [self.chatBar stop];
        [self.machine.layer removeAllAnimations];
        if (self.celebrationOverlay) [self.celebrationOverlay removeFromSuperview];
        if (self.racePanel) [self.racePanel removeFromSuperview];
        if (self.raceIntroView) [self.raceIntroView removeFromSuperview];
        if (self.raceStakesCard) [self.raceStakesCard removeFromSuperview];
        _autoSpin = NO;
        [self refreshSpinButtonTitle];
        [_winGIF reset];
    }
}

- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
    [BRNitroRallyArt purgeCache];
}

- (void)appDidBecomeActive {
    if (self.view.window && !_leaving) [self.audio resume];
}

- (void)backTapped {
    if (self.navigationController) [self.navigationController popViewControllerAnimated:YES];
    else [self dismissViewControllerAnimated:YES completion:nil];
}

/// Runs `block` after `delay` unless the screen has been left in the meantime.
- (void)after:(NSTimeInterval)delay do:(dispatch_block_t)block {
    NSUInteger epoch = _epoch;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0, delay) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_epoch != epoch || strongSelf->_leaving) return;
        block();
    });
}

- (void)haptic:(UIImpactFeedbackStyle)style {
    UIImpactFeedbackGenerator *generator = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
    [generator impactOccurred];
}

#pragma mark UI construction

- (UIButton *)navButton:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBlack];
    button.tintColor = NRGold();
    button.backgroundColor = [NRC(0xFFFFFF) colorWithAlphaComponent:.10];
    button.layer.cornerRadius = 9;
    button.layer.borderWidth = 1;
    button.layer.borderColor = [NRGold() colorWithAlphaComponent:.55].CGColor;
    button.contentEdgeInsets = UIEdgeInsetsMake(7, 10, 7, 10);
    [button sizeToFit];
    button.clipsToBounds = YES;
    UIVisualEffectView *frost = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    frost.frame = button.bounds;
    frost.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    frost.userInteractionEnabled = NO;
    [button insertSubview:frost atIndex:0];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UIButton *)controlButton:(NSString *)title color:(UIColor *)color action:(SEL)action {
    NRControlButton *button = [NRControlButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.titleLabel.numberOfLines = 2;
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightHeavy];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:NRGold() forState:UIControlStateNormal];
    [button setTitleColor:[UIColor colorWithWhite:1 alpha:.85] forState:UIControlStateDisabled];
    CGFloat hue = 0, saturation = 0, brightness = 0, alpha = 1;
    [color getHue:&hue saturation:&saturation brightness:&brightness alpha:&alpha];
    UIColor *top = [UIColor colorWithHue:hue saturation:MAX(0, saturation - .08) brightness:MIN(1, brightness + .22) alpha:1];
    UIColor *bottom = [UIColor colorWithHue:hue saturation:saturation brightness:MAX(0, brightness - .12) alpha:1];
    button.fillGradient.colors = @[(id)top.CGColor, (id)color.CGColor, (id)bottom.CGColor];
    button.backgroundColor = UIColor.clearColor;
    button.layer.cornerRadius = 14;
    button.layer.borderWidth = 1.5;
    button.layer.borderColor = [NRGold() colorWithAlphaComponent:.8].CGColor;
    button.layer.shadowColor = UIColor.blackColor.CGColor;
    button.layer.shadowOpacity = .35;
    button.layer.shadowRadius = 6;
    button.layer.shadowOffset = CGSizeMake(0, 3);
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UIView *)statBlockCaption:(NSString *)caption value:(UILabel *)value alignment:(NSTextAlignment)alignment icon:(UIImage *)icon {
    UILabel *cap = [UILabel new];
    cap.text = caption;
    cap.font = [UIFont systemFontOfSize:10 weight:UIFontWeightHeavy];
    cap.textColor = [NRGold() colorWithAlphaComponent:.8];
    cap.textAlignment = alignment;
    UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = NRGold();
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [iconView.widthAnchor constraintEqualToConstant:15].active = YES;
    [iconView.heightAnchor constraintEqualToConstant:15].active = YES;
    UIStackView *capRow = [[UIStackView alloc] initWithArrangedSubviews:@[iconView, cap]];
    capRow.axis = UILayoutConstraintAxisHorizontal;
    capRow.spacing = 4;
    capRow.alignment = UIStackViewAlignmentCenter;
    value.font = [UIFont monospacedDigitSystemFontOfSize:19 weight:UIFontWeightHeavy];
    value.textColor = UIColor.whiteColor;
    value.textAlignment = alignment;
    value.adjustsFontSizeToFitWidth = YES;
    value.minimumScaleFactor = .6;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[capRow, value]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 1;
    stack.alignment = alignment == NSTextAlignmentRight ? UIStackViewAlignmentTrailing : UIStackViewAlignmentLeading;
    return stack;
}

- (void)buildUI {
    self.view.backgroundColor = NRC(0x07080F);
    self.background = [[NRGradientView alloc] initWithFrame:self.view.bounds];
    self.background.userInteractionEnabled = NO;
    self.background.gradientLayer.colors = @[(id)NRC(0x262A4A).CGColor, (id)NRC(0x07080F).CGColor];
    [self.view insertSubview:self.background atIndex:0];

    self.navigationItem.hidesBackButton = YES;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:[self navButton:NRLoc(@"BRSlot.Picker.Back", NSLocalizedString(@"BRNitroRallySlot.Brainrot", nil)) action:@selector(backTapped)]];
    // Odds lives in the controls row, not the nav bar.

    self.scroll = [UIScrollView new];
    // Reserve room for the chat bar pinned over the bottom of this screen.
    self.scroll.contentInset = UIEdgeInsetsMake(0, 0, 50, 0); self.scroll.scrollIndicatorInsets = self.scroll.contentInset;
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.alwaysBounceVertical = NO;
    [self.view addSubview:self.scroll];
    UIView *content = [UIView new];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:content];

    self.sceneryView = [UIImageView new];
    self.sceneryView.translatesAutoresizingMaskIntoConstraints = NO;
    self.sceneryView.contentMode = UIViewContentModeScaleToFill;
    self.sceneryView.userInteractionEnabled = NO;
    UIInterpolatingMotionEffect *driftX = [[UIInterpolatingMotionEffect alloc] initWithKeyPath:@"center.x" type:UIInterpolatingMotionEffectTypeTiltAlongHorizontalAxis];
    driftX.minimumRelativeValue = @(-6); driftX.maximumRelativeValue = @(6);
    UIInterpolatingMotionEffect *driftY = [[UIInterpolatingMotionEffect alloc] initWithKeyPath:@"center.y" type:UIInterpolatingMotionEffectTypeTiltAlongVerticalAxis];
    driftY.minimumRelativeValue = @(-4); driftY.maximumRelativeValue = @(4);
    [self.sceneryView addMotionEffect:driftX];
    [self.sceneryView addMotionEffect:driftY];

    // A hard offset copy of the title behind the real one, so the lettering reads as extruded 3D type.
    UILabel *titleExtrusion = [UILabel new];
    titleExtrusion.translatesAutoresizingMaskIntoConstraints = NO;
    titleExtrusion.textAlignment = NSTextAlignmentCenter;
    titleExtrusion.numberOfLines = 1;
    NSString *machineTitle = self.vipMode ? @"NITRO RALLY VIP" : @"NITRO RALLY";
    CGFloat titleSize = self.vipMode ? 32 : 38;
    titleExtrusion.attributedText = [[NSAttributedString alloc] initWithString:machineTitle attributes:@{
        NSFontAttributeName: NRItalic(titleSize, UIFontWeightBlack),
        NSForegroundColorAttributeName: NRC(0x5A0A10), NSStrokeColorAttributeName: NRC(0x5A0A10), NSStrokeWidthAttributeName: @-4}];
    titleExtrusion.adjustsFontSizeToFitWidth = YES; titleExtrusion.minimumScaleFactor = .6;
    titleExtrusion.userInteractionEnabled = NO;

    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.textAlignment = NSTextAlignmentCenter;
    title.numberOfLines = 1;
    NSMutableAttributedString *titleText = [[NSMutableAttributedString alloc] initWithString:machineTitle attributes:@{
        NSFontAttributeName: NRItalic(titleSize, UIFontWeightBlack),
        NSForegroundColorAttributeName: NRC(0xFFFFFF), NSStrokeColorAttributeName: NRC(0xE8262E), NSStrokeWidthAttributeName: @-3}];
    if (self.vipMode) {
        [titleText addAttributes:@{NSForegroundColorAttributeName: NRGold(), NSStrokeColorAttributeName: NRC(0x7A4A00)}
                           range:NSMakeRange(machineTitle.length - 3, 3)];
    }
    title.attributedText = titleText;
    title.adjustsFontSizeToFitWidth = YES; title.minimumScaleFactor = .6;
    title.layer.shadowColor = NRC(0xFF6A3C).CGColor;
    title.layer.shadowOpacity = .75; title.layer.shadowRadius = 10; title.layer.shadowOffset = CGSizeZero;
    UIImageView *headerCar = [[UIImageView alloc] initWithImage:[BRNitroRallyArt meterCarWithSize:CGSizeMake(56, 28)]];
    self.headerCarView = headerCar;
    headerCar.translatesAutoresizingMaskIntoConstraints = NO;
    headerCar.contentMode = UIViewContentModeScaleAspectFit;
    headerCar.userInteractionEnabled = NO;
    headerCar.isAccessibilityElement = NO;
    UILabel *subtitle = [UILabel new];
    self.subtitleLabel = subtitle;
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    subtitle.textAlignment = NSTextAlignmentCenter;
    NSString *subtitleText = NSLocalizedString(@"BRNitroRallySlot.9LinesFlagWildsNitroMeter", nil);
    if (self.vipMode) subtitleText = [@"VIP \u00b7 " stringByAppendingString:subtitleText];
    subtitle.attributedText = [[NSAttributedString alloc] initWithString:subtitleText attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightHeavy],
        NSForegroundColorAttributeName: self.vipMode ? NRGold() : [UIColor colorWithRed:1 green:.96 blue:.86 alpha:.95], NSKernAttributeName: @1}];
    subtitle.adjustsFontSizeToFitWidth = YES;
    subtitle.minimumScaleFactor = .7;
    // The landscape left rail is 140pt wide; let the title and
    // subtitle shrink to fit it instead of truncating.
    titleExtrusion.minimumScaleFactor = .35;
    title.minimumScaleFactor = .35;
    subtitle.minimumScaleFactor = .5;

    self.balanceLabel = [UILabel new];
    self.winLabel = [UILabel new];
    UIView *balanceBlock = [self statBlockCaption:NRLoc(@"BRSlot.NR.Balance", @"BALANCE") value:self.balanceLabel alignment:NSTextAlignmentLeft icon:NRParticleImage(0)];
    UIView *winBlock = [self statBlockCaption:NRLoc(@"BRSlot.NR.Win", @"WIN") value:self.winLabel alignment:NSTextAlignmentRight icon:[UIImage systemImageNamed:@"flag.checkered"]];
    self.winBlock = (UIStackView *)winBlock;
    self.winBlock.translatesAutoresizingMaskIntoConstraints = NO;
    // Caption row is the block's first arranged subview; the caption label is its second.
    self.winCaptionLabel = (UILabel *)((UIStackView *)self.winBlock.arrangedSubviews[0]).arrangedSubviews[1];
    UIStackView *info = [[UIStackView alloc] initWithArrangedSubviews:@[balanceBlock, winBlock]];
    self.infoStack = info;
    self.balanceWidthConstraint = [self.balanceLabel.widthAnchor constraintEqualToAnchor:info.widthAnchor];
    // Full width of its own block (the 118pt left rail in landscape),
    // not info: WIN leaves infoStack in landscape. Active only in
    // landscape, exactly as before; portrait leaves it inactive.
    self.winWidthConstraint = [self.winLabel.widthAnchor constraintEqualToAnchor:winBlock.widthAnchor];
    info.translatesAutoresizingMaskIntoConstraints = NO;
    info.distribution = UIStackViewDistributionFillEqually;
    self.infoCard = [[NRGradientView alloc] init];
    self.infoCard.translatesAutoresizingMaskIntoConstraints = NO;
    self.infoCard.gradientLayer.colors = @[(id)NRC(0x2A2F52).CGColor, (id)NRC(0x12142A).CGColor];
    self.infoCard.gradientLayer.startPoint = CGPointMake(.5, 0);
    self.infoCard.gradientLayer.endPoint = CGPointMake(.5, 1);
    self.infoCard.layer.cornerRadius = 16;
    self.infoCard.layer.borderWidth = 1.5;
    self.infoCard.layer.borderColor = [NRGold() colorWithAlphaComponent:.55].CGColor;
    self.infoCard.layer.shadowColor = NRC(0xE8262E).CGColor;
    self.infoCard.layer.shadowOpacity = .35;
    self.infoCard.layer.shadowRadius = 12;
    self.infoCard.layer.shadowOffset = CGSizeMake(0, 4);
    [self.infoCard addSubview:info];

    // The nitro meter: a caption over a short stretch of road. The car sits on the road and
    // creeps toward the chequered finish as canisters arrive.
    self.meterView = [UIView new];
    self.meterView.translatesAutoresizingMaskIntoConstraints = NO;
    self.bannerLabel = [UILabel new];
    self.bannerLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.bannerLabel.adjustsFontSizeToFitWidth = YES; self.bannerLabel.minimumScaleFactor = .75;
    self.bannerLabel.minimumScaleFactor = .4;  // fits the 140pt landscape rail
    self.bannerLabel.textAlignment = NSTextAlignmentCenter;
    self.bannerLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightHeavy];
    self.bannerLabel.textColor = NRGold();
    self.bannerLabel.shadowColor = [UIColor colorWithWhite:0 alpha:.75];
    self.bannerLabel.shadowOffset = CGSizeMake(0, 1);
    self.trackView = [UIImageView new];
    self.trackView.translatesAutoresizingMaskIntoConstraints = NO;
    self.trackView.contentMode = UIViewContentModeScaleToFill;
    self.trackView.clipsToBounds = YES;
    self.trackView.layer.cornerRadius = 10;
    self.trackView.layer.borderWidth = 1.5;
    self.trackView.layer.borderColor = [NRGold() colorWithAlphaComponent:.65].CGColor;
    self.meterFill = [UIView new];
    self.meterFill.clipsToBounds = YES;
    self.meterFill.layer.cornerRadius = 9;
    self.meterGradient = [CAGradientLayer layer];
    self.meterGradient.colors = @[(id)[NRC(0x1E7AE0) colorWithAlphaComponent:.0].CGColor, (id)[NRC(0x4FD8FF) colorWithAlphaComponent:.75].CGColor, (id)[NRC(0xFFFFFF) colorWithAlphaComponent:.95].CGColor];
    self.meterGradient.startPoint = CGPointMake(0, .5); self.meterGradient.endPoint = CGPointMake(1, .5);
    [self.meterFill.layer addSublayer:self.meterGradient];
    [self.trackView addSubview:self.meterFill];
    self.meterCar = [[UIImageView alloc] initWithImage:[BRNitroRallyArt meterCarWithSize:CGSizeMake(kNRCarW, kNRCarH)]];
    self.meterCar.contentMode = UIViewContentModeScaleAspectFit;
    self.meterCar.frame = CGRectMake(6, 6, kNRCarW, kNRCarH);
    [self.trackView addSubview:self.meterCar];
    [self.meterView addSubview:self.bannerLabel];
    [self.meterView addSubview:self.trackView];
    [NSLayoutConstraint activateConstraints:@[
        [self.bannerLabel.topAnchor constraintEqualToAnchor:self.meterView.topAnchor],
        [self.bannerLabel.leadingAnchor constraintEqualToAnchor:self.meterView.leadingAnchor],
        [self.bannerLabel.trailingAnchor constraintEqualToAnchor:self.meterView.trailingAnchor],
        self.bannerHeightConstraint = [self.bannerLabel.heightAnchor constraintGreaterThanOrEqualToConstant:18],
        [self.trackView.topAnchor constraintEqualToAnchor:self.bannerLabel.bottomAnchor constant:3],
        [self.trackView.leadingAnchor constraintEqualToAnchor:self.meterView.leadingAnchor],
        [self.trackView.trailingAnchor constraintEqualToAnchor:self.meterView.trailingAnchor],
        [self.trackView.heightAnchor constraintEqualToConstant:40],
        [self.trackView.bottomAnchor constraintEqualToAnchor:self.meterView.bottomAnchor],
    ]];

    // Cabinet
    self.machine = [UIView new];
    self.machine.translatesAutoresizingMaskIntoConstraints = NO;
    self.machine.backgroundColor = NRC(0x1A1D36);
    self.machine.layer.cornerRadius = 22;
    self.machine.layer.borderWidth = 4;
    self.machine.layer.borderColor = (self.vipMode ? NRGold() : NRC(0xE8262E)).CGColor;
    self.machine.layer.shadowColor = NRC(0xFF6A3C).CGColor;
    self.machine.layer.shadowRadius = 18;
    self.machine.layer.shadowOffset = CGSizeZero;
    self.machine.layer.shadowOpacity = 0;
    UIStackView *reelStack = [UIStackView new];
    reelStack.translatesAutoresizingMaskIntoConstraints = NO;
    reelStack.axis = UILayoutConstraintAxisHorizontal;
    reelStack.distribution = UIStackViewDistributionFillEqually;
    reelStack.spacing = 4;
    [self.machine addSubview:reelStack];
    for (int r = 0; r < NR_REELS; r++) {
        UIView *reel = [UIView new];
        reel.clipsToBounds = YES;
        reel.layer.cornerRadius = 8;
        reel.layer.borderWidth = 1.5;
        reel.layer.borderColor = [NRGold() colorWithAlphaComponent:.85].CGColor;
        NRGradientView *paper = [[NRGradientView alloc] initWithFrame:CGRectZero];
        paper.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        paper.gradientLayer.colors = @[(id)NRC(0xF6F7FB).CGColor, (id)NRC(0xD3D7E6).CGColor];
        [reel addSubview:paper];
        UIView *strip = [UIView new];
        [reel addSubview:strip];
        NSMutableArray<UIView *> *marks = [NSMutableArray array];
        for (int row = 0; row < NR_ROWS; row++) {
            UIView *mark = [UIView new];
            mark.hidden = YES;
            mark.userInteractionEnabled = NO;
            mark.layer.borderWidth = 3;
            mark.layer.cornerRadius = 8;
            [reel addSubview:mark];
            [marks addObject:mark];
        }
        NRGradientView *shade = [[NRGradientView alloc] initWithFrame:CGRectZero];
        shade.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        shade.userInteractionEnabled = NO;
        shade.gradientLayer.colors = @[(id)[NRC(0x3A4A8A) colorWithAlphaComponent:.14].CGColor, (id)[UIColor clearColor].CGColor,
                                       (id)[UIColor clearColor].CGColor, (id)[NRC(0x3A4A8A) colorWithAlphaComponent:.10].CGColor];
        shade.gradientLayer.locations = @[@0, @.22, @.78, @1];
        [reel addSubview:shade];
        [reelStack addArrangedSubview:reel];
        [reel.heightAnchor constraintEqualToAnchor:reel.widthAnchor multiplier:3.0].active = YES;
        [self.reelViews addObject:reel];
        [self.strips addObject:strip];
        [self.stripCells addObject:[NSMutableArray array]];
        [self.highlights addObject:marks];
    }

    self.messageSideViews = [NSMutableArray array];
    self.messageLabel = [UILabel new];
    self.messageLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.messageLabel.numberOfLines = 2;
    self.messageLabel.textAlignment = NSTextAlignmentCenter;
    self.messageLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.messageLabel.adjustsFontSizeToFitWidth = YES; self.messageLabel.minimumScaleFactor = .7;
    self.messageLabel.textColor = [UIColor colorWithWhite:.85 alpha:1];
    self.totalBetLabel = [UILabel new];
    self.totalBetLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.totalBetLabel.textAlignment = NSTextAlignmentCenter;
    self.totalBetLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightHeavy];
    self.totalBetLabel.textColor = [NRGold() colorWithAlphaComponent:.85];
    self.totalBetLabel.adjustsFontSizeToFitWidth = YES; self.totalBetLabel.minimumScaleFactor = .7;

    UIView *messagePanel = [UIView new];
    messagePanel.translatesAutoresizingMaskIntoConstraints = NO;
    messagePanel.layer.cornerRadius = 14;
    messagePanel.layer.borderWidth = 1;
    messagePanel.layer.borderColor = [NRGold() colorWithAlphaComponent:.6].CGColor;
    messagePanel.backgroundColor = [NRC(0x242850) colorWithAlphaComponent:.85];
    messagePanel.clipsToBounds = YES;
    UIVisualEffectView *panelFrost = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    panelFrost.translatesAutoresizingMaskIntoConstraints = NO;
    panelFrost.contentView.backgroundColor = [NRC(0x12142A) colorWithAlphaComponent:.35];
    [messagePanel addSubview:panelFrost];
    for (NSInteger side = 0; side < 2; side++) {
        UIView *chequer = [UIView new];
        chequer.translatesAutoresizingMaskIntoConstraints = NO;
        chequer.backgroundColor = NRChequerColor();
        chequer.layer.cornerRadius = 3;
        chequer.clipsToBounds = YES;
        chequer.userInteractionEnabled = NO;
        chequer.alpha = .9;
        [messagePanel addSubview:chequer];
        [self.messageSideViews addObject:chequer];
        [NSLayoutConstraint activateConstraints:@[
            [chequer.widthAnchor constraintEqualToConstant:14],
            [chequer.heightAnchor constraintEqualToConstant:14],
            [chequer.centerYAnchor constraintEqualToAnchor:messagePanel.centerYAnchor],
            side == 0 ? [chequer.leadingAnchor constraintEqualToAnchor:messagePanel.leadingAnchor constant:8] : [chequer.trailingAnchor constraintEqualToAnchor:messagePanel.trailingAnchor constant:-8]
        ]];
    }
    [messagePanel addSubview:self.messageLabel];
    [messagePanel addSubview:self.totalBetLabel];
    self.messageLeading = [self.messageLabel.leadingAnchor constraintEqualToAnchor:messagePanel.leadingAnchor constant:26];
    self.messageTrailing = [self.messageLabel.trailingAnchor constraintEqualToAnchor:messagePanel.trailingAnchor constant:-26];
    self.totalBetLeading = [self.totalBetLabel.leadingAnchor constraintEqualToAnchor:messagePanel.leadingAnchor constant:14];
    self.totalBetTrailing = [self.totalBetLabel.trailingAnchor constraintEqualToAnchor:messagePanel.trailingAnchor constant:-14];
    [NSLayoutConstraint activateConstraints:@[
        [panelFrost.leadingAnchor constraintEqualToAnchor:messagePanel.leadingAnchor],
        [panelFrost.trailingAnchor constraintEqualToAnchor:messagePanel.trailingAnchor],
        [panelFrost.topAnchor constraintEqualToAnchor:messagePanel.topAnchor],
        [panelFrost.bottomAnchor constraintEqualToAnchor:messagePanel.bottomAnchor],
        [self.messageLabel.topAnchor constraintEqualToAnchor:messagePanel.topAnchor constant:8],
        self.messageLeading,
        self.messageTrailing,
        [self.totalBetLabel.topAnchor constraintEqualToAnchor:self.messageLabel.bottomAnchor constant:2],
        self.totalBetLeading,
        self.totalBetTrailing,
        [self.totalBetLabel.bottomAnchor constraintEqualToAnchor:messagePanel.bottomAnchor constant:-8],
    ]];

    UIColor *steel = NRC(0x34385E);
    self.oddsButton = [self controlButton:NSLocalizedString(@"BRSlot.Navigation.Odds", nil) color:steel action:@selector(showPays)];
    self.betButton = [self controlButton:@"" color:steel action:@selector(cycleBet)];
    self.maxButton = [self controlButton:@"" color:NRC(0xDF9900) action:@selector(maxBet)];
    NSArray<NSString *> *controlIcons = @[@"circle.grid.2x2.fill", @"list.bullet", @"bolt.fill"];
    NSArray<UIButton *> *betButtons = @[self.betButton, self.oddsButton, self.maxButton];
    for (NSUInteger i = 0; i < betButtons.count; i++) {
        UIButton *button = betButtons[i];
        UIImage *icon = [[UIImage systemImageNamed:controlIcons[i]] imageWithConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightBold]];
        [button setImage:icon forState:UIControlStateNormal];
        button.tintColor = UIColor.whiteColor;
        [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [button setTitleColor:[UIColor colorWithWhite:1 alpha:.85] forState:UIControlStateDisabled];
        button.titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightHeavy];
        button.titleLabel.adjustsFontSizeToFitWidth = YES;
        button.titleLabel.minimumScaleFactor = .7;
        button.contentEdgeInsets = UIEdgeInsetsMake(2, 5, 2, 5);
        button.imageEdgeInsets = UIEdgeInsetsMake(0, 0, 0, 4);
    }
    [self.maxButton setTitleColor:NRC(0x342000) forState:UIControlStateNormal];
    [self.maxButton setTitleColor:[NRC(0x342000) colorWithAlphaComponent:.85] forState:UIControlStateDisabled];
    self.maxButton.tintColor = NRC(0x342000);
    UIStackView *controls = [[UIStackView alloc] initWithArrangedSubviews:@[self.betButton, self.oddsButton, self.maxButton]];
    controls.translatesAutoresizingMaskIntoConstraints = NO;
    controls.axis = UILayoutConstraintAxisHorizontal;
    controls.distribution = UIStackViewDistributionFillEqually;
    controls.spacing = 10;
    self.controlsStack = controls;
    self.spinButton = [self controlButton:NRLoc(@"BRSlot.NR.Spin", NSLocalizedString(@"BRNitroRallySlot.Spin", nil)) color:NRC(0xC4161C) action:@selector(spinTapped)];
    [self.spinButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [self.spinButton setTitleColor:[UIColor colorWithWhite:1 alpha:.85] forState:UIControlStateDisabled];
    self.spinButton.layer.borderColor = NRC(0xFFE08A).CGColor;
    self.spinButton.titleLabel.font = NRItalic(22, UIFontWeightBlack);
    UILongPressGestureRecognizer *spinHold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(spinHeld:)];
    spinHold.minimumPressDuration = 1.0;
    [self.spinButton addGestureRecognizer:spinHold];
    self.spinButton.layer.borderWidth = 2.5;
    ((NRControlButton *)self.spinButton).glossGradient.hidden = NO;
    self.spinButton.layer.shadowColor = NRC(0xFF4A3C).CGColor;
    self.spinButton.layer.shadowOpacity = .55;
    self.spinButton.layer.shadowRadius = 16;
    self.spinButton.layer.shadowOffset = CGSizeMake(0, 4);
    self.spinMidShadow = [CAGradientLayer layer];
    self.spinMidShadow.colors = @[(id)UIColor.clearColor.CGColor, (id)[UIColor colorWithWhite:0 alpha:.22].CGColor, (id)UIColor.clearColor.CGColor];
    self.spinMidShadow.locations = @[@0.2, @0.5, @0.8];
    self.spinMidShadow.startPoint = CGPointMake(.5, 0);
    self.spinMidShadow.endPoint = CGPointMake(.5, 1);
    [self.spinButton.layer addSublayer:self.spinMidShadow];
    for (NSInteger side = 0; side < 2; side++) {
        UIView *chequer = [UIView new];
        chequer.translatesAutoresizingMaskIntoConstraints = NO;
        chequer.backgroundColor = NRChequerColor();
        chequer.layer.cornerRadius = 3;
        chequer.clipsToBounds = YES;
        chequer.userInteractionEnabled = NO;
        [self.spinButton addSubview:chequer];
        [NSLayoutConstraint activateConstraints:@[
            [chequer.widthAnchor constraintEqualToConstant:16],
            [chequer.heightAnchor constraintEqualToConstant:16],
            [chequer.centerYAnchor constraintEqualToAnchor:self.spinButton.titleLabel.centerYAnchor],
            side == 0 ? [chequer.trailingAnchor constraintEqualToAnchor:self.spinButton.titleLabel.leadingAnchor constant:-10] : [chequer.leadingAnchor constraintEqualToAnchor:self.spinButton.titleLabel.trailingAnchor constant:10]
        ]];
    }

    // A chequered kerb along the top and bottom of the cabinet.
    UIView *kerbTop = [UIView new], *kerbBottom = [UIView new];
    for (UIView *kerb in @[kerbTop, kerbBottom]) {
        kerb.translatesAutoresizingMaskIntoConstraints = NO;
        kerb.backgroundColor = NRChequerColor();
        kerb.layer.cornerRadius = 3;
        kerb.clipsToBounds = YES;
        kerb.userInteractionEnabled = NO;
    }

    [content addSubview:self.sceneryView]; [content addSubview:titleExtrusion]; [content addSubview:title]; [content addSubview:subtitle]; [content addSubview:headerCar];
    self.headerCarLeading = [headerCar.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:18];
    [content addSubview:self.infoCard]; [content addSubview:self.meterView];
    [content addSubview:self.machine]; [content addSubview:kerbTop]; [content addSubview:kerbBottom];
    [content addSubview:messagePanel];
    [content addSubview:controls]; [content addSubview:self.spinButton];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint *machineWidthFull = [self.machine.widthAnchor constraintEqualToAnchor:content.widthAnchor constant:-28];
    machineWidthFull.priority = 999;
    // Constraints shared by both orientations.
    [NSLayoutConstraint activateConstraints:@[
        [self.scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [self.scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [content.topAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.bottomAnchor],
        [content.leadingAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.trailingAnchor],
        [content.widthAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.widthAnchor],

        [self.sceneryView.topAnchor constraintEqualToAnchor:content.topAnchor],
        [self.sceneryView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:-10],
        [self.sceneryView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:10],
        [self.sceneryView.heightAnchor constraintEqualToConstant:250],
        self.headerCarLeading,
        [headerCar.topAnchor constraintEqualToAnchor:content.topAnchor constant:6],
        [headerCar.widthAnchor constraintEqualToConstant:56],
        [headerCar.heightAnchor constraintEqualToConstant:28],
        [titleExtrusion.topAnchor constraintEqualToAnchor:title.topAnchor constant:3],
        [titleExtrusion.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [titleExtrusion.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        self.infoInsetTop = [info.topAnchor constraintEqualToAnchor:self.infoCard.topAnchor constant:10],
        self.infoInsetBottom = [info.bottomAnchor constraintEqualToAnchor:self.infoCard.bottomAnchor constant:-10],
        self.infoInsetLeading = [info.leadingAnchor constraintEqualToAnchor:self.infoCard.leadingAnchor constant:14],
        self.infoInsetTrailing = [info.trailingAnchor constraintEqualToAnchor:self.infoCard.trailingAnchor constant:-14],
        self.meterHeightConstraint = [self.meterView.heightAnchor constraintGreaterThanOrEqualToConstant:61],
        [reelStack.topAnchor constraintEqualToAnchor:self.machine.topAnchor constant:12],
        [reelStack.bottomAnchor constraintEqualToAnchor:self.machine.bottomAnchor constant:-12],
        [reelStack.leadingAnchor constraintEqualToAnchor:self.machine.leadingAnchor constant:12],
        [reelStack.trailingAnchor constraintEqualToAnchor:self.machine.trailingAnchor constant:-12],
        [kerbTop.leadingAnchor constraintEqualToAnchor:self.machine.leadingAnchor constant:18],
        [kerbTop.trailingAnchor constraintEqualToAnchor:self.machine.trailingAnchor constant:-18],
        [kerbTop.bottomAnchor constraintEqualToAnchor:self.machine.topAnchor constant:3],
        [kerbTop.heightAnchor constraintEqualToConstant:8],
        [kerbBottom.leadingAnchor constraintEqualToAnchor:self.machine.leadingAnchor constant:18],
        [kerbBottom.trailingAnchor constraintEqualToAnchor:self.machine.trailingAnchor constant:-18],
        [kerbBottom.topAnchor constraintEqualToAnchor:self.machine.bottomAnchor constant:-3],
        [kerbBottom.heightAnchor constraintEqualToConstant:8],
        [self.messageLabel.heightAnchor constraintGreaterThanOrEqualToConstant:36],
    ]];
    // Portrait: the original scrolling column, unchanged.
    self.portraitConstraints = @[
        [title.topAnchor constraintEqualToAnchor:content.topAnchor constant:36],
        [title.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:18],
        [title.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-18],
        [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:0],
        [subtitle.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [subtitle.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [self.infoCard.topAnchor constraintEqualToAnchor:subtitle.bottomAnchor constant:10],
        [self.infoCard.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [self.infoCard.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [self.meterView.topAnchor constraintEqualToAnchor:self.infoCard.bottomAnchor constant:10],
        [self.meterView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [self.meterView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [self.machine.topAnchor constraintEqualToAnchor:self.meterView.bottomAnchor constant:14],
        [self.machine.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [self.machine.widthAnchor constraintLessThanOrEqualToConstant:432],
        machineWidthFull,
        [messagePanel.topAnchor constraintEqualToAnchor:self.machine.bottomAnchor constant:14],
        [messagePanel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [messagePanel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [controls.topAnchor constraintEqualToAnchor:messagePanel.bottomAnchor constant:8],
        [controls.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [controls.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [controls.heightAnchor constraintEqualToConstant:52],
        [self.spinButton.topAnchor constraintEqualToAnchor:controls.bottomAnchor constant:10],
        [self.spinButton.widthAnchor constraintEqualToConstant:280],
        [self.spinButton.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [self.spinButton.heightAnchor constraintEqualToConstant:56],
        [self.spinButton.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-18],
    ];
    [NSLayoutConstraint activateConstraints:self.portraitConstraints];
    // Landscape: content is exactly one screen tall (no scrolling), the
    // left rail is 140pt wide off the safe area, the right rail 150pt,
    // and the machine (height is 0.6x its width) takes the middle. Its
    // center sits 5pt left of center because the right rail is 10pt
    // wider than the left; the height rule yields to the rail guards on
    // narrow screens, and the bottoms clear the chat bar.
    NSLayoutConstraint *machineCenterX = [self.machine.centerXAnchor constraintEqualToAnchor:content.centerXAnchor constant:-11];
    machineCenterX.priority = 999;
    // The cabinet height must stay exactly 0.6x its width (a reel is
    // 3x as tall as wide inside 12pt insets): forcing the height alone
    // stretched the reel window past three rows and the next symbol
    // peeked in at the bottom whenever the rails capped the width.
    // Drive the width from the height budget and let the aspect rule
    // set the height; the rail guards still win on narrow screens.
    NSLayoutConstraint *machineAspect = [self.machine.heightAnchor constraintEqualToAnchor:self.machine.widthAnchor multiplier:0.6];
    machineAspect.priority = 999;
    NSLayoutConstraint *machineHeightCap = [self.machine.heightAnchor constraintLessThanOrEqualToAnchor:content.heightAnchor constant:-48];
    machineHeightCap.priority = 998;
    NSLayoutConstraint *machineWidthTarget = [NSLayoutConstraint constraintWithItem:self.machine attribute:NSLayoutAttributeWidth relatedBy:NSLayoutRelationEqual toItem:content attribute:NSLayoutAttributeHeight multiplier:(1.0 / 0.6) constant:-80];
    machineWidthTarget.priority = 997;
    NSLayoutConstraint *messageBottom = [messagePanel.bottomAnchor constraintLessThanOrEqualToAnchor:content.bottomAnchor constant:-44];
    messageBottom.priority = 999;
    self.landscapeConstraints = @[
        [content.heightAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.heightAnchor],
        [title.topAnchor constraintEqualToAnchor:content.topAnchor constant:4],
        [title.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [title.widthAnchor constraintEqualToConstant:118],
        [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor],
        [subtitle.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [subtitle.widthAnchor constraintEqualToConstant:118],
        [self.infoCard.bottomAnchor constraintEqualToAnchor:controls.topAnchor constant:-8],
        [self.infoCard.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
        [self.infoCard.widthAnchor constraintEqualToConstant:140],
        [self.meterView.topAnchor constraintEqualToAnchor:subtitle.bottomAnchor constant:6],
        [self.meterView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [self.meterView.widthAnchor constraintEqualToConstant:118],
        [messagePanel.topAnchor constraintEqualToAnchor:self.meterView.bottomAnchor constant:6],
        [messagePanel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [messagePanel.widthAnchor constraintEqualToConstant:118],
        messageBottom,
        machineCenterX,
        [self.machine.centerYAnchor constraintEqualToAnchor:content.centerYAnchor constant:-22],
        machineAspect,
        machineHeightCap,
        machineWidthTarget,
        [self.machine.leadingAnchor constraintGreaterThanOrEqualToAnchor:messagePanel.trailingAnchor constant:6],
        [self.machine.trailingAnchor constraintLessThanOrEqualToAnchor:controls.leadingAnchor constant:-6],
        [self.machine.widthAnchor constraintLessThanOrEqualToConstant:640],
        [controls.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
        [controls.widthAnchor constraintEqualToConstant:140],
        [controls.heightAnchor constraintEqualToConstant:120],
        [controls.bottomAnchor constraintEqualToAnchor:self.spinButton.topAnchor constant:-8],
        [self.spinButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
        [self.spinButton.widthAnchor constraintEqualToConstant:140],
        [self.spinButton.heightAnchor constraintEqualToConstant:54],
        [self.spinButton.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-50],
    ];
    // WIN on the left rail in landscape, under the message panel
    // (totalBetLabel sits inside that panel, 8pt above its bottom,
    // so anchoring to totalBetLabel would overlap the panel edge).
    // Same leading/width as the title, meter and message panel.
    NSLayoutConstraint *winBottom = [winBlock.bottomAnchor constraintLessThanOrEqualToAnchor:content.bottomAnchor constant:-8];
    winBottom.priority = 999;
    self.landscapeWinConstraints = @[
        [winBlock.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [winBlock.widthAnchor constraintEqualToConstant:118],
        [winBlock.topAnchor constraintEqualToAnchor:messagePanel.bottomAnchor constant:6],
        winBottom,
    ];
    [self refreshBanner];
}

#pragma mark Reel layout

- (void)layoutReelsIfNeeded {
    if (self.reelViews.count != NR_REELS) return;
    CGFloat width = self.reelViews[0].bounds.size.width;
    if (width < 10 || _reelsMoving) return;
    if (_stripsBuilt && fabs(width - _cellSize) < 0.5) return;
    _cellSize = width;
    _stripsBuilt = YES;
    for (NSInteger r = 0; r < NR_REELS; r++) {
        [self configureStripForReel:r final:_board[r] old:_board[r] fillers:0];
        for (NSInteger row = 0; row < NR_ROWS; row++) {
            self.highlights[r][row].frame = CGRectInset(CGRectMake(0, row * width, width, width), 2, 2);
        }
    }
    [self relayoutWildBlocks];
}

/// Strip layout, top to bottom: [buffer][final 3][K fillers][old 3]. At rest the
/// strip sits one cell up, showing the final three. A spin starts with the old
/// three showing and slides down to the final three.
- (void)configureStripForReel:(NSInteger)reel final:(const int *)fin old:(const int *)old fillers:(NSInteger)K {
    UIView *strip = self.strips[reel];
    NSMutableArray<UIImageView *> *cells = self.stripCells[reel];
    CGFloat s = _cellSize, inset = s * 0.05;
    CGSize imageSize = CGSizeMake(s - 2 * inset, s - 2 * inset);
    NSInteger total = 4 + K + 3;
    while ((NSInteger)cells.count < total) {
        UIImageView *view = [UIImageView new];
        view.contentMode = UIViewContentModeScaleAspectFit;
        [strip addSubview:view];
        [cells addObject:view];
    }
    for (NSInteger i = 0; i < (NSInteger)cells.count; i++) {
        UIImageView *cell = cells[i];
        if (i >= total) { cell.hidden = YES; continue; }
        cell.hidden = NO;
        cell.transform = CGAffineTransformIdentity;
        cell.frame = CGRectMake(inset, i * s + inset, imageSize.width, imageSize.height);
        int symbol;
        if (i == 0) symbol = NRFiller(NO);
        else if (i <= 3) symbol = fin[i - 1];
        else if (i < 4 + K) symbol = NRFiller(YES);
        else symbol = old[i - (4 + K)];
        cell.image = [BRNitroRallyArt imageForSymbol:(NRSymbol)symbol size:imageSize];
    }
    strip.frame = CGRectMake(0, -s, s, total * s);
}

/// Seamless blur: a repeating pattern slid by exactly one period, forever, until
/// the result arrives.
- (void)startReelLoops {
    _reelsMoving = YES;
    CGFloat s = _cellSize, inset = s * 0.05;
    CGSize imageSize = CGSizeMake(s - 2 * inset, s - 2 * inset);
    NSInteger P = kNRLoopPeriod, total = P + 3;
    for (NSInteger r = 0; r < NR_REELS; r++) {
        UIView *strip = self.strips[r];
        NSMutableArray<UIImageView *> *cells = self.stripCells[r];
        int pattern[kNRLoopPeriod];
        for (NSInteger i = 0; i < P; i++) pattern[i] = NRFiller(NO);
        while ((NSInteger)cells.count < total) {
            UIImageView *view = [UIImageView new];
            view.contentMode = UIViewContentModeScaleAspectFit;
            [strip addSubview:view];
            [cells addObject:view];
        }
        for (NSInteger i = 0; i < (NSInteger)cells.count; i++) {
            UIImageView *cell = cells[i];
            if (i >= total) { cell.hidden = YES; continue; }
            cell.hidden = NO;
            cell.transform = CGAffineTransformIdentity;
            cell.frame = CGRectMake(inset, i * s + inset, imageSize.width, imageSize.height);
            cell.image = [BRNitroRallyArt imageForSymbol:(NRSymbol)pattern[i % P] size:imageSize];
        }
        strip.frame = CGRectMake(0, -(CGFloat)P * s, s, total * s);
        CABasicAnimation *loop = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
        loop.fromValue = @0;
        loop.toValue = @((CGFloat)P * s);
        loop.duration = P / kNRLoopSpeed;
        loop.repeatCount = HUGE_VALF;
        loop.timeOffset = r * 0.06;
        loop.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        [strip.layer addAnimation:loop forKey:@"nrLoop"];
    }
}

- (void)stopReelLoops {
    for (UIView *strip in self.strips) [strip.layer removeAnimationForKey:@"nrLoop"];
}

#pragma mark State and labels

- (NSArray<NSNumber *> *)activeBets { return self.vipMode ? NRVIPBets() : NRBets(); }
- (NSString *)betDefaultsKey { return self.vipMode ? kNRVIPBetKey : kNRBetKey; }
- (NSInteger)betPerLine { return [self activeBets][_betIndex].integerValue; }

- (void)refreshLabels {
    self.balanceLabel.text = [NSString stringWithFormat:NRLoc(@"BRSlot.Balance.Value", NSLocalizedString(@"BRNitroRallySlot.LdEzCoins", nil)), EZCommaBalance(_balance)];
    NSInteger lines = _lines, bet = [self betPerLine];
    [self.betButton setTitle:[NSString stringWithFormat:NRLoc(@"BRSlot.NR.Bet", NSLocalizedString(@"BRNitroRallySlot.BetLineNLd", nil)), (long)bet] forState:UIControlStateNormal];
    [self.maxButton setTitle:[NSString stringWithFormat:NRLoc(@"BRSlot.NR.MaxBet", NSLocalizedString(@"BRNitroRallySlot.MaxBetNLdSpin", nil)), (long)(NR_MAX_LINES * [self activeBets].lastObject.integerValue)] forState:UIControlStateNormal];
    self.totalBetLabel.text = [NSString stringWithFormat:NRLoc(@"BRSlot.NR.TotalBet", NSLocalizedString(@"BRNitroRallySlot.TotalBetLdCoins", nil)), (long)(lines * bet)];
}

- (void)refreshBanner {
    self.bannerLabel.text = [NSString stringWithFormat:NRLoc(@"BRSlot.NR.Hint", NSLocalizedString(@"BRNitroRallySlot.NitroLdLdFullTankPays", nil)), (long)_meterNitro, (long)_meterSize];
    self.bannerLabel.textColor = NRGold();
}

/// A springy pop on the win figure and a flash of the card's glow whenever a win lands.
- (void)pulseWin {
    self.winLabel.transform = CGAffineTransformMakeScale(1.25, 1.25);
    [UIView animateWithDuration:.45 delay:0 usingSpringWithDamping:.4 initialSpringVelocity:.6 options:0 animations:^{
        self.winLabel.transform = CGAffineTransformIdentity;
    } completion:nil];
    CABasicAnimation *glow = [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
    glow.fromValue = @.35; glow.toValue = @.95;
    glow.duration = .22; glow.autoreverses = YES; glow.repeatCount = 1;
    [self.infoCard.layer addAnimation:glow forKey:@"nrWinGlow"];
}

- (void)setMessage:(NSString *)text highlight:(BOOL)highlight {
    self.messageLabel.text = text;
    self.messageLabel.textColor = highlight ? NRC(0xFFD86B) : [UIColor colorWithWhite:.85 alpha:1];
}

- (void)updateControls {
    BOOL idle = !_busy;
    for (UIButton *button in @[self.betButton, self.maxButton]) {
        button.enabled = idle;
        button.alpha = idle ? 1 : 0.65;
    }
    // During auto-spin the spin button stays live so a tap can stop it.
    self.spinButton.enabled = YES;   // live while busy: tap slam-stops + respins
    self.spinButton.alpha = 1;
}

- (void)cycleBet {
    if (_busy) return;
    _betIndex = (_betIndex + 1) % (NSInteger)[self activeBets].count;
    [NSUserDefaults.standardUserDefaults setInteger:_betIndex forKey:[self betDefaultsKey]];
    [self refreshLabels];
    [self checkBalanceSilently];
}

- (void)maxBet {
    if (_busy) return;
    _lines = NR_MAX_LINES;
    _betIndex = (NSInteger)[self activeBets].count - 1;
    [NSUserDefaults.standardUserDefaults setInteger:_lines forKey:kNRLinesKey];
    [NSUserDefaults.standardUserDefaults setInteger:_betIndex forKey:[self betDefaultsKey]];
    [self refreshLabels];
    [self checkBalanceSilently];
    [self spinTapped];
}

// Silent balance verification: refreshes the cached balance the spin path
// trusts. Runs on screen entry and whenever the bet changes; never blocks a
// spin and never puts a "checking" message on screen.
- (void)checkBalanceSilently {
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        if (self->_busy || self->_leaving) return;
        self->_balance = balance;
        self->_balanceChecked = YES;
        [self refreshLabels];
    }];
}

- (void)showPays {
    NRPaytableViewController *pays = [NRPaytableViewController new];
    pays.vipMode = self.vipMode;
    pays.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:pays animated:YES completion:nil];
}

- (void)showCoinStore {
    if (self.presentedViewController) return;
    EZCoinStoreViewController *store = [EZCoinStoreViewController new];
    store.showLowCoinsWarning = YES;
    store.triggeringFeatureName = NRLoc(@"BRSlot.NR.StoreFeature", @"Nitro Rally");
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:store];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

#pragma mark Server

- (void)request:(NSDictionary *)payload completion:(void (^)(NSDictionary *result, NSString *error, NSInteger status))completion {
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *authError) {
        if (!token) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, NRLoc(@"BRSlot.NR.SignIn", @"Please sign in to play Nitro Rally."), 401); });
            return;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/ez-nitro-rally-spin"]]];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 25;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
        [request setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
        [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) {
            NSDictionary *result = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if (![result isKindOfClass:NSDictionary.class]) result = nil;
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSString *error = nil;
            if (networkError) error = networkError.localizedDescription;
            else if (status < 200 || status >= 300) error = NRString(result[@"reason"]) ?: NRString(result[@"error"]) ?: NRLoc(@"BRSlot.NR.RequestFailed", @"The request failed. Your balance is unchanged.");
            dispatch_async(dispatch_get_main_queue(), ^{ completion(result, error, status); });
        }] resume];
    }];
}

/// Syncs the balance and the nitro meter (the meter lives on the server).
- (void)refreshState {
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        if (self->_busy) return;
        self->_balance = balance;
        self->_balanceChecked = YES;
        [self refreshLabels];
    }];
    [self request:@{@"action": @"status"} completion:^(NSDictionary *result, NSString *error, NSInteger status) {
        if (self->_leaving || self->_busy || !result || error) return;
        if (result[@"meter_nitro"]) {
            if (NRInteger(result[@"meter_size"]) > 0) self->_meterSize = NRInteger(result[@"meter_size"]);
            self->_meterNitro = MAX(0, MIN(self->_meterSize, NRInteger(result[@"meter_nitro"])));
            [self updateMeterAnimated:YES];
        }
    }];
}

#pragma mark Spinning

- (void)spinTapped {
    if (_slamHold) return;   // final result is showing; taps do not restart it
    [BRSlotChrome finishAndDismissWinCountUpInView:self.view];
    if (_spinHoldConsumed) { _spinHoldConsumed = NO; return; }   // the release of the hold that started auto-spin
    if (_autoSpin) { [self stopAutoSpin]; return; }
    if (_busy) { [self slamStopAndRespin]; return; }
    [self fireSpin];
}

/// Holding SPIN for a second starts auto-spin; tapping SPIN again stops it.

/// Tap SPIN while a spin is running: if the server has answered,
/// land the reels now, hold the final result 1s, then respin (ordinary paid spin). If it
/// has not, the flag makes revealResult: settle on entry. Bonus,
/// pick and free-spin sequences settle but are never skipped.
- (void)slamStopAndRespin {
    if (!_busy) return;
    _slamRespin = YES;
    if (self.result && !_spinSettled) [self slamSettleNow];
}

- (void)slamSettleNow {
    if (_spinSettled || !self.result) return;
    for (UIView *strip in self.strips) {
        [strip.layer removeAllAnimations];
        CGRect frame = strip.frame;
        frame.origin.y = -_cellSize;
        strip.frame = frame;
    }
    for (int r = 0; r < NR_REELS; r++)
        for (int row = 0; row < NR_ROWS; row++) _board[r][row] = _grid[r][row];
    [self finishSpin];
}

- (void)spinHeld:(UILongPressGestureRecognizer *)press {
    if (press.state != UIGestureRecognizerStateBegan) return;
    if (_busy || _autoSpin) return;
    _spinHoldConsumed = YES;
    _autoSpin = YES;
    [self refreshSpinButtonTitle];
    [self haptic:UIImpactFeedbackStyleMedium];
    [self setMessage:NRLoc(@"BRSlot.NR.AutoSpin.On", NSLocalizedString(@"BRNitroRallySlot.AutoSpinOnTapSpinTo", nil)) highlight:YES];
    [self autoSpinNext];
}

- (void)refreshSpinButtonTitle {
    [self.spinButton setTitle:_autoSpin ? NRLoc(@"BRSlot.NR.AutoSpin.Stop", NSLocalizedString(@"BRNitroRallySlot.Stop", nil)) : NRLoc(@"BRSlot.NR.Spin", NSLocalizedString(@"BRNitroRallySlot.Spin", nil)) forState:UIControlStateNormal];
}

- (void)ez_stopAutoSpinOnBackground {
    [self stopAutoSpin];
}

- (void)stopAutoSpin {
    if (!_autoSpin) return;
    _autoSpin = NO;
    [self refreshSpinButtonTitle];
    [self updateControls];
    [self setMessage:NRLoc(@"BRSlot.NR.AutoSpin.Off", NSLocalizedString(@"BRNitroRallySlot.AutoSpinOff", nil)) highlight:NO];
}

- (void)autoSpinNext {
    if (!_autoSpin || _leaving || _busy) return;
    NSInteger wager = _lines * [self betPerLine];
    if (_balanceChecked && _balance < wager) {
        [self stopAutoSpin];
        [self setMessage:[NSString stringWithFormat:NRLoc(@"BRSlot.NR.NeedCoins", NSLocalizedString(@"BRNitroRallySlot.YouNeedLdCoinsForThat", nil)), (long)wager] highlight:NO];
        [self showCoinStore];
        return;
    }
    [self fireSpin];
}

- (void)fireSpin {
    NSInteger wager = _lines * [self betPerLine];
    if (_balanceChecked) {
        // Balance was verified on entry, after the last settled spin, or on
        // the last bet change — trust the cache and fire immediately.
        if (_balance < wager) {
            [self setMessage:[NSString stringWithFormat:NRLoc(@"BRSlot.NR.NeedCoins", NSLocalizedString(@"BRNitroRallySlot.YouNeedLdCoinsForThat", nil)), (long)wager] highlight:NO];
            [self showCoinStore];
            return;
        }
        [self beginSpin];
        return;
    }
    // Sit-down balance: trust the server-confirmed cache and the
    // spins-to-bust counter derived from it; only recheck over the
    // network when the counter is near the minimum (<= 1 spin left)
    // or no cached balance exists. The spin function still enforces
    // affordability atomically.
    NSNumber *cachedBalance = EZEntitlementManager.shared.coinBalance;
    if (cachedBalance) {
        _balance = cachedBalance.integerValue;
        _spinsToBust = wager > 0 ? _balance / wager : 0;
        if (_spinsToBust > 1) {
            _balanceChecked = YES;
            [self refreshLabels];
            [self beginSpin];
            return;
        }
    }
    _busy = YES;
    [self updateControls];
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        if (self->_leaving) return;
        self->_balance = balance;
        self->_balanceChecked = YES;
        [self refreshLabels];
        if (balance < wager) {
            self->_busy = NO;
            [self updateControls];
            [self setMessage:[NSString stringWithFormat:NRLoc(@"BRSlot.NR.NeedCoins", NSLocalizedString(@"BRNitroRallySlot.YouNeedLdCoinsForThat", nil)), (long)wager] highlight:NO];
            [self showCoinStore];
            return;
        }
        [self beginSpin];
    }];
}

- (void)beginSpin {
    _winGen++;                   // cancel any win presentation still playing
    _spinSettled = NO; _slamRespin = NO; self.result = nil;
    _winFromSet = NO;
    [BRSlotCelebration dismissCelebrationsInView:self.view];
    [BRSlotChrome finishAndDismissWinCountUpInView:self.view];
    _busy = YES;
    [_winGIF reset];
    [self updateControls];
    [self clearHighlights];
    [self removeWildBlocksAnimated:YES];
    NSInteger lines = _lines;
    NSInteger bet = [self betPerLine];
    _spinWager = lines * bet;
    _balance -= _spinWager;
    self.winLabel.text = @"0";
    [self refreshLabels];
    [self setMessage:NRLoc(@"BRSlot.Spinning", NSLocalizedString(@"BRNitroRallySlot.Spinning", nil)) highlight:NO];
    [self startReelLoops];
    [self.audio playSpinStart];
    [self haptic:UIImpactFeedbackStyleMedium];

    NSUInteger epoch = _epoch;
    NSMutableDictionary *spinBody = [@{@"lines": @(lines), @"bet_per_line": @(bet)} mutableCopy];
    if (self.vipMode) spinBody[@"vip"] = @YES;
    [self request:spinBody completion:^(NSDictionary *result, NSString *error, NSInteger status) {
        if (self->_epoch != epoch || self->_leaving) return;
        if (error || ![self parseResult:result]) {
            [self failSpin:error ?: NRLoc(@"BRSlot.NR.BadResponse", @"Unexpected response. Your balance is unchanged.") status:status];
            return;
        }
        [self revealResult:result];
    }];
}

- (void)failSpin:(NSString *)message status:(NSInteger)status {
    [EZAppErrorReporter reportSource:@"nitro_rally" code:@"spin_failed" message:message];
    _autoSpin = NO;
    [self refreshSpinButtonTitle];
    _balanceChecked = NO;
    [self stopReelLoops];
    _reelsMoving = NO;
    [self.audio stopRev];
    _stripsBuilt = NO;
    [self layoutReelsIfNeeded];                 // puts the previous board back
    _busy = NO;
    [self updateControls];
    [self setMessage:message highlight:NO];
    self.messageLabel.textColor = UIColor.systemOrangeColor;
    [self refreshState];                        // the server may have settled; re-sync
    if (status == 402) [self showCoinStore];
}

- (BOOL)parseResult:(NSDictionary *)result {
    NSArray *reels = result[@"reels"];
    if (![reels isKindOfClass:NSArray.class] || reels.count != NR_REELS) return NO;
    int grid[NR_REELS][NR_ROWS], perReel[NR_REELS] = {0}, nitros = 0;
    for (NSInteger c = 0; c < NR_REELS; c++) {
        NSArray *column = reels[c];
        if (![column isKindOfClass:NSArray.class] || column.count != NR_ROWS) return NO;
        for (NSInteger row = 0; row < NR_ROWS; row++) {
            if (![column[row] isKindOfClass:NSString.class]) return NO;
            NSInteger index = [BRNitroRallyArt symbolForServerName:column[row]];
            if (index < 0) return NO;
            grid[c][row] = (int)index;
            if (index == NRSymbolNitro) { perReel[c]++; nitros++; }
        }
    }
    // A reel is a flag reel only if the server says so AND all three cells really are flags.
    BOOL wild[NR_REELS] = {NO};
    NSArray *wildList = [result[@"wild_reels"] isKindOfClass:NSArray.class] ? result[@"wild_reels"] : @[];
    for (id entry in wildList) {
        NSInteger r = NRInteger(entry);
        if (r < 0 || r >= NR_REELS) continue;
        BOOL all = YES;
        for (int row = 0; row < NR_ROWS; row++) if (grid[r][row] != NRSymbolFlag) all = NO;
        wild[r] = all;
    }
    memcpy(_grid, grid, sizeof(grid));
    memcpy(_nitroOnReel, perReel, sizeof(perReel));
    memcpy(_wildReel, wild, sizeof(wild));
    _nitroTotal = nitros;
    return YES;
}

/// Lands the reels left to right. Once two nitro canisters are showing, every
/// remaining reel takes longer so the engine has time to build. Flag reels land
/// on throwaway symbols; the flags fall in over them once the reels are down.
- (void)revealResult:(NSDictionary *)result {
    self.result = result;
    [EZRewardsManager.shared syncSoon];   // rewards: count this round and roll its item drop on the server
    if (_slamRespin) { [self slamSettleNow]; return; }
    [self stopReelLoops];
    CGFloat s = _cellSize;
    double stopAt[NR_REELS];
    double t = 0.7;
    int before = 0;
    for (int r = 0; r < NR_REELS; r++) {
        if (r > 0) {
            t += 0.30;
            if (before >= 2 && before < NR_MAX_NITRO) t += 0.65;
        }
        stopAt[r] = t;
        before += _nitroOnReel[r];
    }
    NSUInteger epoch = _epoch;
    NSUInteger revealGen = _winGen;
    for (NSInteger r = 0; r < NR_REELS; r++) {
        NSInteger K = MAX(6, lround(stopAt[r] * 11.0));
        int shown[NR_ROWS];
        for (int row = 0; row < NR_ROWS; row++) shown[row] = _wildReel[r] ? NRFiller(NO) : _grid[r][row];
        [self configureStripForReel:r final:shown old:_board[r] fillers:K];
        UIView *strip = self.strips[r];
        CGRect start = CGRectMake(0, -(CGFloat)(4 + K) * s, s, strip.frame.size.height);
        CGRect end = CGRectMake(0, -s, s, start.size.height);
        CGRect over = CGRectOffset(end, 0, s * 0.12);
        strip.frame = start;
        [UIView animateWithDuration:stopAt[r] delay:r * 0.035 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
            strip.frame = over;
        } completion:^(BOOL finished) {
            [UIView animateWithDuration:0.12 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{ strip.frame = end; } completion:nil];
            if (self->_epoch != epoch || self->_leaving || revealGen != self->_winGen) return;
            [self reelDidStop:r];
        }];
    }
}

- (void)reelDidStop:(NSInteger)reel {
    for (int row = 0; row < NR_ROWS; row++) _board[reel][row] = _grid[reel][row];
    int before = 0;
    for (int r = 0; r < reel; r++) before += _nitroOnReel[r];
    int here = _nitroOnReel[reel];
    int total = before + here;
    [self.audio playReelStop:reel];
    [self haptic:here ? UIImpactFeedbackStyleHeavy : UIImpactFeedbackStyleLight];

    // Same zing for every canister, one pentatonic step higher each time.
    int k = 0;
    for (int row = 0; row < NR_ROWS; row++) {
        if (_grid[reel][row] != NRSymbolNitro) continue;
        NSInteger noteIndex = before + k;
        NSInteger rowCopy = row;
        [self after:0.05 + k * 0.17 do:^{
            [self.audio playNitroNoteAtIndex:noteIndex];
            [self pulseNitroAtReel:reel row:rowCopy];
        }];
        k++;
    }
    // The engine starts with the second canister and revs harder with each one after.
    if (total >= 2 && total < NR_MAX_NITRO && reel < NR_REELS - 1) {
        NSInteger level = MIN(3, total - 1);
        [self after:(here ? 0.3 + here * 0.1 : 0) do:^{ [self.audio startRevLevel:level]; }];
    }
    if (total == NR_MAX_NITRO && here > 0) [self.audio stopRev];
    if (reel == NR_REELS - 1) {
        NSUInteger finishGen = _winGen; [self after:(here ? 0.45 + here * 0.17 : 0.3) do:^{ if (finishGen == self->_winGen) [self finishSpin]; }];
    }
}

- (void)finishSpin {
    if (_spinSettled) return;
    _spinSettled = YES;
    if ([self hasFreeSpinsRace]) [self savePendingRaceAtIndex:0];
    [self.audio stopRev];
    _reelsMoving = NO;
    [self layoutReelsIfNeeded];
    NSInteger balance = NRInteger(self.result[@"balance"]);
    [EZEntitlementManager.shared applyKnownBalance:balance];
    // Ordinary settled spin (no canisters to feed the meter, no
    // free-spins race): the payout is already credited, so SPIN
    // re-enables right now, while wilds drop and win lines celebrate.
    // Tapping it cancels the presentation and spins again. Meter and
    // race sequences keep their lockout.
    if (![self hasFreeSpinsRace] && _nitroTotal == 0 && !NRBool(self.result[@"meter_filled"])) {
        _winFromBalance = _balance; _winFromSet = YES;
        _balance = balance - NRInteger(self.result[@"meter_payout"]) - NRInteger(self.result[@"bonus_payout"]);
        _balanceChecked = YES;
        _busy = NO;
        [self updateControls];
    }
    if (_slamRespin && !_busy) {
        // Ordinary spin tapped through: the reels have landed on the
        // final result. Show that result for a full second before
        // respinning; extra taps during the hold are ignored, so the
        // spin never looks like it restarted and robbed the result.
        _slamRespin = NO;
        _slamHold = YES;
        _busy = YES;
        [self updateControls];
        [self presentWinsThen:^{}];
        __weak typeof(self) weakSelf = self;
        NSTimeInterval slamDeadline = NSDate.date.timeIntervalSince1970 + 1.0;   // dispatch_after suspends in the background; a stale hold must not fire a paid spin on return
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf->_slamHold) return;
            strongSelf->_slamHold = NO;
            strongSelf->_busy = NO;
            strongSelf->_winGen++;
            [BRSlotCelebration dismissCelebrationsInView:strongSelf.view];
            [BRSlotChrome finishAndDismissWinCountUpInView:strongSelf.view];
            [strongSelf clearHighlights];
            [strongSelf refreshLabels];
            [strongSelf updateControls];
            if (NSDate.date.timeIntervalSince1970 <= slamDeadline + 0.5 && !strongSelf->_leaving && strongSelf.view.window && !strongSelf.presentedViewController) [strongSelf fireSpin];
        });
        return;
    }
    _slamRespin = NO;
    NSUInteger winGen = _winGen;
    [self dropWildsThen:^{
        if (winGen != self->_winGen) return;
        [self presentWinsThen:^{ [self feedMeterThen:^{ [self playFreeSpinsRaceThen:^{ [self afterSpin]; }]; }]; }];
    }];
}

- (void)afterSpin {
    _busy = NO;
    [self updateControls];
    if (_autoSpin) {
        [self after:0.45 do:^{ [self autoSpinNext]; }];
        return;
    }
    if (_balance <= 0) [self after:0.5 do:^{ [self showCoinStore]; }];
}

#pragma mark - Free spins race

/// The paid spin's free_spins block, when the server ran a race.
- (NSDictionary *)freeSpinsBlock {
    return [self.result[@"free_spins"] isKindOfClass:NSDictionary.class] ? self.result[@"free_spins"] : nil;
}

- (BOOL)hasFreeSpinsRace {
    NSArray *spins = [self.freeSpinsBlock[@"spins"] isKindOfClass:NSArray.class] ? self.freeSpinsBlock[@"spins"] : nil;
    return spins.count > 0;
}

/// Left edge of a car whose front has covered `progress` spaces.
- (CGFloat)raceCarLeftForProgress:(NSInteger)progress {
    CGFloat span = MAX(10, self.raceRoadWidth - 34 - 16 - 46);
    CGFloat fraction = self.raceTrackMax > 0 ? (CGFloat)progress / self.raceTrackMax : 0;
    return 34 + span * MIN(1, MAX(0, fraction));
}

- (void)buildRacePanel {
    CGFloat width = self.view.bounds.size.width - 20;
    CGFloat top = self.view.safeAreaInsets.top + 4;
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(10, top, width, 176)];
    panel.backgroundColor = [NRC(0x10131F) colorWithAlphaComponent:0.97];
    panel.layer.cornerRadius = 16;
    panel.layer.borderWidth = 1;
    panel.layer.borderColor = [NRGold() colorWithAlphaComponent:0.55].CGColor;
    panel.layer.shadowColor = UIColor.blackColor.CGColor;
    panel.layer.shadowOpacity = 0.5; panel.layer.shadowRadius = 14; panel.layer.shadowOffset = CGSizeMake(0, 6);
    [self.view addSubview:panel];
    self.racePanel = panel;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 9, width - 120, 24)];
    title.text = NRLoc(@"BRSlot.NR.Race.Title", NSLocalizedString(@"BRNitroRallySlot.FreeSpinsRace", nil));
    title.font = [UIFont systemFontOfSize:16 weight:UIFontWeightHeavy];
    title.textColor = NRGold();
    title.adjustsFontSizeToFitWidth = YES;
    title.minimumScaleFactor = 0.7;
    [panel addSubview:title];

    self.raceMultiplierLabel = [[UILabel alloc] initWithFrame:CGRectMake(width - 108, 4, 60, 32)];
    self.raceMultiplierLabel.text = @"×1";
    self.raceMultiplierLabel.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBlack];
    self.raceMultiplierLabel.textColor = NRGold();
    self.raceMultiplierLabel.textAlignment = NSTextAlignmentRight;
    [panel addSubview:self.raceMultiplierLabel];

    UIButton *skip = [UIButton buttonWithType:UIButtonTypeSystem];
    skip.frame = CGRectMake(width - 44, 8, 36, 24);
    [skip setTitle:NRLoc(@"BRSlot.NR.Race.Skip", NSLocalizedString(@"BRNitroRallySlot.Skip", nil)) forState:UIControlStateNormal];
    [skip setTitleColor:[UIColor colorWithWhite:1 alpha:0.75] forState:UIControlStateNormal];
    skip.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [skip addTarget:self action:@selector(raceSkipTapped) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:skip];

    UIView *road = [[UIView alloc] initWithFrame:CGRectMake(10, 40, width - 20, 96)];
    road.backgroundColor = NRC(0x1A1D29);
    road.layer.cornerRadius = 10;
    road.clipsToBounds = YES;
    [panel addSubview:road];
    self.raceRoadWidth = road.frame.size.width;

    // Lane dashes.
    for (NSInteger lane = 1; lane < 4; lane++) {
        UIView *dash = [[UIView alloc] initWithFrame:CGRectMake(30, lane * 24 - 1, road.frame.size.width - 44, 1)];
        dash.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
        [road addSubview:dash];
    }
    // Start line and chequered finish.
    UIView *start = [[UIView alloc] initWithFrame:CGRectMake(30, 0, 2, 96)];
    start.backgroundColor = [UIColor colorWithWhite:1 alpha:0.65];
    [road addSubview:start];
    UIView *finish = [[UIView alloc] initWithFrame:CGRectMake(road.frame.size.width - 12, 0, 10, 96)];
    finish.backgroundColor = NRChequerColor();
    [road addSubview:finish];

    // Checkpoints: a flag and its multiplier at 5 / 10 / 15 / 20 spaces.
    self.raceCheckpointLabels = [NSMutableArray array];
    NSArray<NSNumber *> *checkpoints = @[@5, @10, @15, @20];
    for (NSUInteger i = 0; i < checkpoints.count; i++) {
        NSInteger at = checkpoints[i].integerValue;
        CGFloat centerX = [self raceCarLeftForProgress:at] + 23;
        UIImageView *flag = [[UIImageView alloc] initWithImage:[BRNitroRallyArt imageForSymbol:NRSymbolFlag size:CGSizeMake(15, 15)]];
        flag.frame = CGRectMake(centerX - 7.5, 2, 15, 15);
        flag.alpha = 0.55;
        [road addSubview:flag];
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(centerX - 13, 17, 26, 12)];
        label.text = [NSString stringWithFormat:@"×%ld", (long)(i + 2)];
        label.font = [UIFont systemFontOfSize:10 weight:UIFontWeightBold];
        label.textColor = [UIColor colorWithWhite:1 alpha:0.55];
        label.textAlignment = NSTextAlignmentCenter;
        [road addSubview:label];
        [self.raceCheckpointLabels addObject:label];
    }

    // Rival cars: decoration only — their pace is random and decides nothing.
    self.raceRivalCars = [NSMutableArray array];
    self.raceRivalProgress = [NSMutableArray array];
    NSArray<UIColor *> *glows = @[NRC(0xE8262E), NRC(0x4FD8FF), NRC(0xB46BFF)];
    for (NSInteger i = 0; i < 3; i++) {
        UIImageView *car = [[UIImageView alloc] initWithImage:[BRNitroRallyArt meterCarWithSize:CGSizeMake(40, 20)]];
        car.frame = CGRectMake([self raceCarLeftForProgress:0] + 3, 5 + i * 24, 40, 20);
        car.alpha = 0.88;
        car.layer.shadowColor = glows[i].CGColor;
        car.layer.shadowOpacity = 0.9; car.layer.shadowRadius = 5; car.layer.shadowOffset = CGSizeZero;
        [road addSubview:car];
        [self.raceRivalCars addObject:car];
        [self.raceRivalProgress addObject:@0];
    }

    // The player's car, bottom lane, gold glow and a YOU tag.
    UILabel *you = [[UILabel alloc] initWithFrame:CGRectMake([self raceCarLeftForProgress:0], 55, 46, 11)];
    you.text = NRLoc(@"BRSlot.NR.Race.You", NSLocalizedString(@"BRNitroRallySlot.You", nil));
    you.font = [UIFont systemFontOfSize:9 weight:UIFontWeightBlack];
    you.textColor = NRGold();
    you.textAlignment = NSTextAlignmentCenter;
    you.tag = 771;   // found again when the car moves
    [road addSubview:you];
    self.raceCarView = [[UIImageView alloc] initWithImage:[BRNitroRallyArt meterCarWithSize:CGSizeMake(46, 23)]];
    self.raceCarView.frame = CGRectMake([self raceCarLeftForProgress:0], 68, 46, 23);
    self.raceCarView.layer.shadowColor = NRGold().CGColor;
    self.raceCarView.layer.shadowOpacity = 1; self.raceCarView.layer.shadowRadius = 7; self.raceCarView.layer.shadowOffset = CGSizeZero;
    [road addSubview:self.raceCarView];

    // The start flag, waved by the countdown.
    self.raceFlagView = [[UIImageView alloc] initWithImage:[BRNitroRallyArt imageForSymbol:NRSymbolFlag size:CGSizeMake(40, 40)]];
    self.raceFlagView.frame = CGRectMake(16, 30, 40, 40);
    [panel addSubview:self.raceFlagView];

    // The multiplier splash, centre of the road, shown at each crossing.
    self.raceSplashLabel = [[UILabel alloc] initWithFrame:CGRectMake(10, 40, width - 20, 96)];
    self.raceSplashLabel.font = [UIFont systemFontOfSize:56 weight:UIFontWeightBlack];
    self.raceSplashLabel.textColor = NRGold();
    self.raceSplashLabel.textAlignment = NSTextAlignmentCenter;
    self.raceSplashLabel.layer.shadowColor = UIColor.blackColor.CGColor;
    self.raceSplashLabel.layer.shadowOpacity = 0.6; self.raceSplashLabel.layer.shadowRadius = 8; self.raceSplashLabel.layer.shadowOffset = CGSizeMake(0, 3);
    self.raceSplashLabel.alpha = 0;
    self.raceSplashLabel.userInteractionEnabled = NO;
    [panel addSubview:self.raceSplashLabel];

    self.raceStatusLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 144, width - 140, 22)];
    self.raceStatusLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.raceStatusLabel.textColor = [UIColor colorWithWhite:1 alpha:0.92];
    self.raceStatusLabel.textAlignment = NSTextAlignmentLeft;
    self.raceStatusLabel.adjustsFontSizeToFitWidth = YES;
    self.raceStatusLabel.minimumScaleFactor = 0.75;
    [panel addSubview:self.raceStatusLabel];

    // The last free spin's win, pinned beside the status line so it stays
    // readable after the moment passes — not buried in the bottom bar.
    self.raceWinLabel = [[UILabel alloc] initWithFrame:CGRectMake(width - 122, 144, 108, 22)];
    self.raceWinLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBlack];
    self.raceWinLabel.textColor = NRGold();
    self.raceWinLabel.textAlignment = NSTextAlignmentRight;
    [panel addSubview:self.raceWinLabel];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(raceSkipTapped)];
    [panel addGestureRecognizer:tap];
}

- (void)raceSkipTapped {
    self.raceSkipRequested = YES;
}

- (void)markRaceCheckpointsThroughProgress:(NSInteger)progress {
    NSArray<NSNumber *> *checkpoints = @[@5, @10, @15, @20];
    for (NSUInteger i = 0; i < checkpoints.count && i < self.raceCheckpointLabels.count; i++) {
        UILabel *label = self.raceCheckpointLabels[i];
        BOOL crossed = progress >= checkpoints[i].integerValue;
        label.textColor = crossed ? NRGold() : [UIColor colorWithWhite:1 alpha:0.55];
        label.font = [UIFont systemFontOfSize:crossed ? 12 : 10 weight:UIFontWeightBlack];
    }
}

- (void)raceAdvanceCarToProgress:(NSInteger)progress duration:(NSTimeInterval)duration {
    CGFloat x = [self raceCarLeftForProgress:progress];
    UIView *road = self.raceCarView.superview;
    UILabel *you = [road viewWithTag:771];
    [UIView animateWithDuration:duration delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        CGRect f = self.raceCarView.frame; f.origin.x = x; self.raceCarView.frame = f;
        CGRect yf = you.frame; yf.origin.x = x; you.frame = yf;
        for (NSUInteger i = 0; i < self.raceRivalCars.count; i++) {
            NSInteger p = self.raceRivalProgress[i].integerValue + (NSInteger)arc4random_uniform(3);
            p = MIN(p, progress + 3);
            self.raceRivalProgress[i] = @(p);
            CGRect rf = self.raceRivalCars[i].frame;
            rf.origin.x = [self raceCarLeftForProgress:p] + 3;
            self.raceRivalCars[i].frame = rf;
        }
    } completion:nil];
}

- (void)raceShowSplash:(NSString *)text {
    UILabel *splash = self.raceSplashLabel;
    if (!splash) return;
    splash.text = text;
    splash.alpha = 0;
    splash.transform = CGAffineTransformMakeScale(0.5, 0.5);
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:0 options:0 animations:^{
        splash.alpha = 1;
        splash.transform = CGAffineTransformMakeScale(1.12, 1.12);
    } completion:^(BOOL f) {
        [UIView animateWithDuration:0.25 animations:^{ splash.transform = CGAffineTransformIdentity; } completion:^(BOOL f2) {
            [UIView animateWithDuration:0.35 delay:0.5 options:0 animations:^{ splash.alpha = 0; } completion:nil];
        }];
    }];
}


#pragma mark Race presentation persistence

/// The race is settled server-side in one response; only its presentation
/// can be lost by leaving mid-bonus. Persist the settled result and the
/// next spin to show, account-scoped, so returning resumes the remaining
/// free spins instead of them vanishing. Cleared when the race finishes;
/// replay is display-only and can never re-credit (balance already final).
- (NSString *)pendingRaceKey {
    NSString *uid = EZAuthManager.shared.userId;
    if (!uid.length) return nil;
    // Normal and VIP races persist under separate keys (the normal key is
    // the pre-VIP one), so an unfinished race only ever resumes on the
    // machine that settled it, under that machine's title.
    NSString *key = [@"BRNitroRally.pendingRace." stringByAppendingString:uid];
    return self.vipMode ? [key stringByAppendingString:@".vip"] : key;
}

- (void)savePendingRaceAtIndex:(NSInteger)index {
    NSString *key = [self pendingRaceKey];
    if (!key || !self.result || ![self hasFreeSpinsRace]) return;
    NSDictionary *saved = @{ @"result": self.result, @"index": @(index), @"wager": @(_spinWager), @"vip": @(self.vipMode) };
    if (![NSJSONSerialization isValidJSONObject:saved]) return;
    [NSUserDefaults.standardUserDefaults setObject:saved forKey:key];
}

- (void)clearPendingRace {
    NSString *key = [self pendingRaceKey];
    if (key) [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
}

/// On entry, if a race presentation was left unfinished, resume it from
/// the first unshown free spin.
- (void)resumePendingRaceIfNeeded {
    if (_busy || _leaving) return;
    NSString *key = [self pendingRaceKey];
    NSDictionary *saved = key ? [NSUserDefaults.standardUserDefaults dictionaryForKey:key] : nil;
    NSDictionary *result = [saved[@"result"] isKindOfClass:NSDictionary.class] ? saved[@"result"] : nil;
    if (!result) return;
    // A race tagged for the other machine stays saved for that machine;
    // untagged saves predate the tag and resume where they are found.
    if (saved[@"vip"] && NRBool(saved[@"vip"]) != self.vipMode) return;
    self.result = result;
    if (![self hasFreeSpinsRace]) { [self clearPendingRace]; return; }
    NSArray *spins = self.freeSpinsBlock[@"spins"];
    NSInteger index = MAX(0, MIN((NSInteger)spins.count, NRInteger(saved[@"index"])));
    _spinWager = MAX(1, NRInteger(saved[@"wager"]));
    _busy = YES;
    [self updateControls];
    [self playFreeSpinsRaceFromIndex:index then:^{ [self afterSpin]; }];
}

/// The bonus plays in three acts, like a good movie: an intro that sets
/// the stakes, the race itself, and an ending that soaks in the result.
- (void)playFreeSpinsRaceThen:(dispatch_block_t)completion {
    [self playFreeSpinsRaceFromIndex:0 then:completion];
}

- (void)playFreeSpinsRaceFromIndex:(NSInteger)startIndex then:(dispatch_block_t)completion {
    if (![self hasFreeSpinsRace]) { completion(); return; }
    NSDictionary *fs = self.freeSpinsBlock;
    NSArray *spins = fs[@"spins"];
    self.raceSkipRequested = NO;
    _raceIntroSkip = NO;
    _raceIntroDone = NO;
    self.raceTrackMax = MAX(25, NRInteger(fs[@"race_progress"]) + 2);
    [self buildRacePanel];
    self.racePanel.alpha = 0;
    [self raceRunIntroThen:^{
        [self raceShowStakesThen:^{
            [self raceCountdownThen:^{
                NSInteger prev = startIndex > 0 ? NRInteger(spins[startIndex - 1][@"race_progress"]) : 0;
                [self racePlaySpinAtIndex:startIndex previousProgress:prev spins:spins completion:completion];
            }];
        }];
    }];
}

#pragma mark Race intro

/// Act one: a car drives out across the screen, pauses in the middle to
/// announce the bonus game, revs its engine a couple of times, then
/// weaves up the screen to the starting grid at the top. Tapping skips
/// to the stakes card.
- (void)raceRunIntroThen:(dispatch_block_t)then {
    BOOL rm = UIAccessibilityIsReduceMotionEnabled();
    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    CGFloat midY = H * 0.52;
    UIView *intro = [[UIView alloc] initWithFrame:self.view.bounds];
    intro.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    intro.backgroundColor = UIColor.clearColor;
    [intro addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(raceIntroTapped)]];
    [self.view addSubview:intro];
    self.raceIntroView = intro;
    [self.audio playRaceCarDriveBy];   // the race car arrives before the announcement

    UIImageView *car = [[UIImageView alloc] initWithImage:[BRNitroRallyArt meterCarWithSize:CGSizeMake(96, 48)]];
    car.frame = CGRectMake(-110, midY, 96, 48);
    car.layer.shadowColor = NRGold().CGColor;
    car.layer.shadowOpacity = 0.9; car.layer.shadowRadius = 9; car.layer.shadowOffset = CGSizeZero;
    [intro addSubview:car];

    UILabel *banner = [[UILabel alloc] initWithFrame:CGRectMake(16, midY - 100, W - 32, 46)];
    banner.text = NRLoc(@"BRSlot.NR.Race.BonusGame", NSLocalizedString(@"BRNitroRallySlot.FreeSpinsBonusGame", nil));
    banner.font = [UIFont systemFontOfSize:29 weight:UIFontWeightBlack];
    banner.textColor = NRGold();
    banner.textAlignment = NSTextAlignmentCenter;
    banner.adjustsFontSizeToFitWidth = YES;
    banner.minimumScaleFactor = 0.6;
    banner.layer.shadowColor = UIColor.blackColor.CGColor;
    banner.layer.shadowOpacity = 0.55; banner.layer.shadowRadius = 7; banner.layer.shadowOffset = CGSizeMake(0, 3);
    banner.alpha = 0;
    banner.transform = CGAffineTransformMakeScale(0.6, 0.6);
    [intro addSubview:banner];

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(16, midY - 56, W - 32, 24)];
    sub.text = [NSString stringWithFormat:NRLoc(@"BRSlot.NR.Race.YouWon", NSLocalizedString(@"BRNitroRallySlot.YouWonLdFreeSpins", nil)), (long)NRInteger(self.freeSpinsBlock[@"awarded"])];
    sub.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    sub.textColor = UIColor.whiteColor;
    sub.textAlignment = NSTextAlignmentCenter;
    sub.alpha = 0;
    [intro addSubview:sub];

    if (rm) {
        car.frame = CGRectMake((W - 96) / 2, midY, 96, 48);
        banner.alpha = 1; banner.transform = CGAffineTransformIdentity;
        sub.alpha = 1;
        [self.audio playFlagFanfare];
        [self setMessage:NRLoc(@"BRSlot.NR.Race.Starting", NSLocalizedString(@"BRNitroRallySlot.FreeSpinsRaceE9A1", nil)) highlight:YES];
        [self after:1.8 do:^{ [self raceIntroCleanupThen:then]; }];
        return;
    }

    // Drive out and pause in the middle of the screen.
    [UIView animateWithDuration:1.15 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        car.frame = CGRectMake((W - 96) / 2, midY, 96, 48);
    } completion:nil];
    [self after:1.25 do:^{
        if (_raceIntroSkip) { [self raceIntroCleanupThen:then]; return; }
        [self.audio playFlagFanfare];
        [self haptic:UIImpactFeedbackStyleMedium];
        [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.55 initialSpringVelocity:0 options:0 animations:^{
            banner.alpha = 1; banner.transform = CGAffineTransformIdentity;
            sub.alpha = 1;
        } completion:nil];
        [self setMessage:NRLoc(@"BRSlot.NR.Race.Starting", NSLocalizedString(@"BRNitroRallySlot.FreeSpinsRaceE9A1", nil)) highlight:YES];
    }];
    // Rev the engine a couple of times while the announcement soaks in.
    [self after:2.0 do:^{
        if (_raceIntroSkip) { [self raceIntroCleanupThen:then]; return; }
        [self.audio startRevLevel:1];
        [UIView animateWithDuration:0.5 animations:^{ car.transform = CGAffineTransformMakeTranslation(2, 0); } completion:^(BOOL f) { car.transform = CGAffineTransformIdentity; }];
    }];
    [self after:2.55 do:^{ [self.audio stopRev]; }];
    [self after:2.85 do:^{
        if (_raceIntroSkip) { [self raceIntroCleanupThen:then]; return; }
        [self.audio startRevLevel:2];
        [UIView animateWithDuration:0.55 animations:^{ car.transform = CGAffineTransformMakeTranslation(-2, 0); } completion:^(BOOL f) { car.transform = CGAffineTransformIdentity; }];
    }];
    [self after:3.45 do:^{ [self.audio stopRev]; }];
    // Drive up the screen, weaving side to side, to the starting grid.
    [self after:3.7 do:^{
        if (_raceIntroSkip) { [self raceIntroCleanupThen:then]; return; }
        [UIView animateWithDuration:0.4 animations:^{ banner.alpha = 0; sub.alpha = 0; }];
        [UIView animateWithDuration:0.6 animations:^{ self.racePanel.alpha = 1; }];
        CGFloat topY = self.view.safeAreaInsets.top + 99;
        CGFloat topX = [self raceCarLeftForProgress:0] - 5;
        [UIView animateKeyframesWithDuration:2.3 delay:0 options:UIViewKeyframeAnimationOptionCalculationModeCubic animations:^{
            [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:0.3 animations:^{
                car.frame = CGRectMake(W * 0.12, H * 0.36, 96, 48);
            }];
            [UIView addKeyframeWithRelativeStartTime:0.3 relativeDuration:0.3 animations:^{
                car.transform = CGAffineTransformMakeScale(-1, 1);
                car.frame = CGRectMake(W * 0.58, H * 0.27, 96, 48);
            }];
            [UIView addKeyframeWithRelativeStartTime:0.6 relativeDuration:0.25 animations:^{
                car.transform = CGAffineTransformIdentity;
                car.frame = CGRectMake(W * 0.18, H * 0.18, 96, 48);
            }];
            [UIView addKeyframeWithRelativeStartTime:0.85 relativeDuration:0.15 animations:^{
                car.frame = CGRectMake(topX, topY, 96, 48);
            }];
        } completion:^(BOOL f) {
            [self raceIntroCleanupThen:then];
        }];
    }];
}

- (void)raceIntroTapped {
    _raceIntroSkip = YES;
}

- (void)raceIntroCleanupThen:(dispatch_block_t)then {
    if (_raceIntroDone) return;
    _raceIntroDone = YES;
    [self.audio stopRev];
    [self.audio stopRaceCarDriveBy];
    UIView *intro = self.raceIntroView;
    self.raceIntroView = nil;
    self.racePanel.alpha = 1;
    if (!intro) { then(); return; }
    [UIView animateWithDuration:0.3 animations:^{ intro.alpha = 0; } completion:^(BOOL f) {
        [intro removeFromSuperview];
        then();
    }];
}

/// Before the race: how it plays and what is at stake. Holds a few
/// seconds; a tap starts the countdown early.
- (void)raceShowStakesThen:(dispatch_block_t)then {
    NSInteger awarded = NRInteger(self.freeSpinsBlock[@"awarded"]);
    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(24, 0, W - 48, 254)];
    card.center = CGPointMake(W / 2, H * 0.46);
    card.backgroundColor = [NRC(0x10131F) colorWithAlphaComponent:0.98];
    card.layer.cornerRadius = 18;
    card.layer.borderWidth = 1;
    card.layer.borderColor = [NRGold() colorWithAlphaComponent:0.6].CGColor;
    card.layer.shadowColor = UIColor.blackColor.CGColor;
    card.layer.shadowOpacity = 0.5; card.layer.shadowRadius = 16; card.layer.shadowOffset = CGSizeMake(0, 8);

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 16, W - 80, 26)];
    title.text = NRLoc(@"BRSlot.NR.Race.Title", NSLocalizedString(@"BRNitroRallySlot.FreeSpinsRace", nil));
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightHeavy];
    title.textColor = NRGold();
    title.textAlignment = NSTextAlignmentCenter;
    [card addSubview:title];

    UILabel *big = [[UILabel alloc] initWithFrame:CGRectMake(16, 46, W - 80, 38)];
    big.text = [NSString stringWithFormat:NRLoc(@"BRSlot.NR.Race.StakesSpins", NSLocalizedString(@"BRNitroRallySlot.LdFreeSpins", nil)), (long)awarded];
    big.font = [UIFont systemFontOfSize:30 weight:UIFontWeightBlack];
    big.textColor = UIColor.whiteColor;
    big.textAlignment = NSTextAlignmentCenter;
    big.adjustsFontSizeToFitWidth = YES;
    big.minimumScaleFactor = 0.7;
    [card addSubview:big];

    UILabel *rules = [[UILabel alloc] initWithFrame:CGRectMake(22, 94, W - 92, 112)];
    rules.numberOfLines = 0;
    rules.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    rules.textColor = [UIColor colorWithWhite:1 alpha:0.92];
    rules.text = NRLoc(@"BRSlot.NR.Race.StakesRules", NSLocalizedString(@"BRNitroRallySlot.FlagWildsFallWayMoreOften", nil));
    [card addSubview:rules];

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(16, 218, W - 80, 20)];
    hint.text = NRLoc(@"BRSlot.NR.Race.TapToStart", NSLocalizedString(@"BRNitroRallySlot.TapToStart", nil));
    hint.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    hint.textColor = [UIColor colorWithWhite:1 alpha:0.55];
    hint.textAlignment = NSTextAlignmentCenter;
    [card addSubview:hint];

    [card addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(raceStakesTapped)]];
    card.alpha = 0;
    card.transform = CGAffineTransformMakeScale(0.9, 0.9);
    [self.view addSubview:card];
    self.raceStakesCard = card;
    self.raceStakesThen = then;
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.6 initialSpringVelocity:0 options:0 animations:^{
        card.alpha = 1; card.transform = CGAffineTransformIdentity;
    } completion:nil];
    [self after:4.2 do:^{ [self raceDismissStakes]; }];
}

- (void)raceStakesTapped {
    [self raceDismissStakes];
}

- (void)raceDismissStakes {
    UIView *card = self.raceStakesCard;
    if (!card) return;
    self.raceStakesCard = nil;
    dispatch_block_t then = self.raceStakesThen;
    self.raceStakesThen = nil;
    [UIView animateWithDuration:0.3 animations:^{
        card.alpha = 0; card.transform = CGAffineTransformMakeScale(0.92, 0.92);
    } completion:^(BOOL f) {
        [card removeFromSuperview];
        if (then) then();
    }];
}

/// Ready… Set… GO!, with the flag waving over the grid.
- (void)raceCountdownThen:(dispatch_block_t)then {
    BOOL rm = UIAccessibilityIsReduceMotionEnabled();
    self.raceStatusLabel.text = NRLoc(@"BRSlot.NR.Race.Ready", NSLocalizedString(@"BRNitroRallySlot.Ready", nil));
    if (!rm) {
        CABasicAnimation *wave = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        wave.fromValue = @(-0.22); wave.toValue = @(0.22);
        wave.duration = 0.16; wave.autoreverses = YES; wave.repeatCount = 9;
        [self.raceFlagView.layer addAnimation:wave forKey:@"nrFlagWave"];
    }
    [self after:(rm ? 0.4 : 0.8) do:^{
        self.raceStatusLabel.text = NRLoc(@"BRSlot.NR.Race.Set", NSLocalizedString(@"BRNitroRallySlot.Set", nil));
        [self after:(rm ? 0.4 : 0.8) do:^{
            self.raceStatusLabel.text = NRLoc(@"BRSlot.NR.Race.Go", @"GO!");
            [self.audio playFlagFanfare];
            [self.audio startRevLevel:2];
            [self haptic:UIImpactFeedbackStyleMedium];
            [self after:0.55 do:then];
        }];
    }];
}

#pragma mark Race play

/// Lands one free spin's reels, faster than a paid spin and with no
/// meter or balance side effects: the round was settled by the server
/// with the paid spin, this is presentation only.
- (void)raceRevealThen:(dispatch_block_t)completion {
    [self stopReelLoops];
    // Each free spin starts with a clean cabinet: the previous spin's flag
    // blocks come off, or an early wild reel would stay covered for the
    // whole race and hide that reel's real symbols on every later spin.
    [self removeWildBlocksAnimated:YES];
    [self raceHideWinSplash];
    NSUInteger epoch = _epoch;
    BOOL rm = UIAccessibilityIsReduceMotionEnabled();
    CGFloat s = _cellSize;
    if (rm || s < 10) {
        for (int r = 0; r < NR_REELS; r++) {
            int shown[NR_ROWS];
            for (int row = 0; row < NR_ROWS; row++) shown[row] = _wildReel[r] ? NRFiller(NO) : _grid[r][row];
            [self configureStripForReel:r final:shown old:_board[r] fillers:0];
            for (int row = 0; row < NR_ROWS; row++) _board[r][row] = _grid[r][row];
        }
        completion();
        return;
    }
    // The race reels take their time, like the paid spin: a long cascade,
    // left to right, with the same nitro tension - once two canisters are
    // showing, the remaining reels run even longer before they decide.
    double stopAt[NR_REELS];
    double t = 1.6;
    int before = 0;
    for (int r = 0; r < NR_REELS; r++) {
        if (r > 0) {
            t += 0.5;
            if (before >= 2 && before < NR_MAX_NITRO) t += 0.65;
        }
        stopAt[r] = t;
        before += _nitroOnReel[r];
    }
    __block NSInteger stopped = 0;
    for (NSInteger r = 0; r < NR_REELS; r++) {
        NSInteger K = MAX(6, lround(stopAt[r] * 11.0));
        int shown[NR_ROWS];
        for (int row = 0; row < NR_ROWS; row++) shown[row] = _wildReel[r] ? NRFiller(NO) : _grid[r][row];
        [self configureStripForReel:r final:shown old:_board[r] fillers:K];
        UIView *strip = self.strips[r];
        CGRect start = CGRectMake(0, -(CGFloat)(4 + K) * s, s, strip.frame.size.height);
        CGRect end = CGRectMake(0, -s, s, start.size.height);
        CGRect over = CGRectOffset(end, 0, s * 0.12);
        strip.frame = start;
        [UIView animateWithDuration:stopAt[r] delay:r * 0.035 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
            strip.frame = over;
        } completion:^(BOOL finished) {
            [UIView animateWithDuration:0.12 animations:^{ strip.frame = end; } completion:nil];
            if (self->_epoch != epoch || self->_leaving) return;
            [self.audio playReelStop:r];
            for (int row = 0; row < NR_ROWS; row++) self->_board[r][row] = self->_grid[r][row];
            stopped++;
            if (stopped == NR_REELS) completion();
        }];
    }
}

- (void)racePlaySpinAtIndex:(NSInteger)index previousProgress:(NSInteger)previousProgress spins:(NSArray *)spins completion:(dispatch_block_t)completion {
    if (self.raceSkipRequested) { [self raceSkipToFinishWithSpins:spins completion:completion]; return; }
    if (index >= (NSInteger)spins.count) { [self raceFinishWithCompletion:completion]; return; }
    NSDictionary *entry = [spins[index] isKindOfClass:NSDictionary.class] ? spins[index] : nil;
    if (!entry || ![self parseResult:entry]) {
        [self racePlaySpinAtIndex:index + 1 previousProgress:previousProgress spins:spins completion:completion];
        return;
    }
    [self savePendingRaceAtIndex:index];
    self.raceStatusLabel.text = [NSString stringWithFormat:NRLoc(@"BRSlot.NR.Race.Spin", NSLocalizedString(@"BRNitroRallySlot.SpinLdOfLd", nil)), (long)(index + 1), (long)spins.count];
    [self.audio playSpinStart];
    [self raceRevealThen:^{
        if (self.raceSkipRequested) { [self raceSkipToFinishWithSpins:spins completion:completion]; return; }
        [self dropWildsThen:^{
            if (self.raceSkipRequested) { [self raceSkipToFinishWithSpins:spins completion:completion]; return; }
            [self racePresentEntry:entry previousProgress:previousProgress then:^{
                [self racePlaySpinAtIndex:index + 1 previousProgress:NRInteger(entry[@"race_progress"]) spins:spins completion:completion];
            }];
        }];
    }];
}

- (void)racePresentEntry:(NSDictionary *)entry previousProgress:(NSInteger)previousProgress then:(dispatch_block_t)then {
    NSInteger payout = NRInteger(entry[@"payout"]);
    NSInteger progress = NRInteger(entry[@"race_progress"]);
    NSArray *winners = [entry[@"winning_lines"] isKindOfClass:NSArray.class] ? entry[@"winning_lines"] : @[];
    NSArray<UIColor *> *palette = NRLineColors();
    for (NSDictionary *line in winners) {
        if (![line isKindOfClass:NSDictionary.class]) continue;
        NSArray *rows = [line[@"rows"] isKindOfClass:NSArray.class] ? line[@"rows"] : @[];
        NSInteger matches = MIN(5, MAX(0, NRInteger(line[@"matches"])));
        UIColor *color = palette[MAX(0, NRInteger(line[@"index"])) % (NSInteger)palette.count];
        for (NSInteger col = 0; col < matches && col < (NSInteger)rows.count; col++) {
            NSInteger row = NRInteger(rows[col]);
            if (row >= 0 && row < NR_ROWS) [self lightCellAtReel:col row:row color:color pulse:NO];
        }
    }
    self.raceWinLabel.text = [NSString stringWithFormat:NRLoc(@"BRSlot.NR.Race.WinReadout", NSLocalizedString(@"BRNitroRallySlot.WinLd", nil)), (long)payout];
    self.raceWinLabel.textColor = payout > 0 ? NRGold() : [UIColor colorWithWhite:1 alpha:0.45];
    if (payout > 0) {
        [self setMessage:[NSString stringWithFormat:NRLoc(@"BRSlot.NR.Race.SpinWin", NSLocalizedString(@"BRNitroRallySlot.FreeSpinLd", nil)), (long)payout] highlight:YES];
        [self.audio playWinForPayoutRatio:(double)payout / (double)MAX(1, _spinWager)];
        [self raceShowWinSplash:payout];
    }
    BOOL rm = UIAccessibilityIsReduceMotionEnabled();
    [self raceAdvanceCarToProgress:progress duration:(rm ? 0.05 : 0.9)];
    NSInteger oldMult = MIN(5, 1 + previousProgress / 5);
    NSInteger newMult = MIN(5, 1 + progress / 5);
    NSInteger added = NRInteger(entry[@"spins_added"]);
    [self after:(rm ? 0.1 : 0.95) do:^{
        [self clearHighlights];
        if (newMult > oldMult) {
            self.raceMultiplierLabel.text = [NSString stringWithFormat:@"×%ld", (long)newMult];
            [self markRaceCheckpointsThroughProgress:progress];
            [self raceShowSplash:[NSString stringWithFormat:@"×%ld!", (long)newMult]];
            [UIView animateWithDuration:0.18 animations:^{ self.raceMultiplierLabel.transform = CGAffineTransformMakeScale(1.35, 1.35); } completion:^(BOOL f) {
                [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:0 options:0 animations:^{ self.raceMultiplierLabel.transform = CGAffineTransformIdentity; } completion:nil];
            }];
            [self.audio playFlagFanfare];
            [self haptic:UIImpactFeedbackStyleMedium];
            self.raceStatusLabel.text = [NSString stringWithFormat:NRLoc(@"BRSlot.NR.Race.MultiplierUp", NSLocalizedString(@"BRNitroRallySlot.MultiplierLd", nil)), (long)newMult];
        }
        if (added > 0) {
            self.raceStatusLabel.text = [NSString stringWithFormat:NRLoc(@"BRSlot.NR.Race.Added", NSLocalizedString(@"BRNitroRallySlot.LdFreeSpins8681", nil)), (long)added];
            [self.audio playNitroNoteAtIndex:3];
            [self haptic:UIImpactFeedbackStyleHeavy];
        }
        NSTimeInterval hold = (added > 0 || newMult > oldMult) ? 1.8 : (payout > 0 ? 2.0 : 0.55);
        [self after:hold do:then];
    }];
}

/// The spin's win, big over the middle of the reels while its winning
/// lines are lit — impossible to miss, unlike the bottom bar.
- (void)raceShowWinSplash:(NSInteger)payout {
    if (!self.raceWinSplash) {
        UILabel *splash = [[UILabel alloc] initWithFrame:self.machine.bounds];
        splash.font = [UIFont systemFontOfSize:44 weight:UIFontWeightBlack];
        splash.textColor = NRGold();
        splash.textAlignment = NSTextAlignmentCenter;
        splash.layer.shadowColor = UIColor.blackColor.CGColor;
        splash.layer.shadowOpacity = 0.65; splash.layer.shadowRadius = 9; splash.layer.shadowOffset = CGSizeMake(0, 3);
        splash.userInteractionEnabled = NO;
        splash.adjustsFontSizeToFitWidth = YES;
        splash.minimumScaleFactor = 0.6;
        [self.machine addSubview:splash];
        self.raceWinSplash = splash;
    }
    UILabel *splash = self.raceWinSplash;
    splash.frame = self.machine.bounds;
    splash.text = [NSString stringWithFormat:NRLoc(@"BRSlot.NR.Race.WinSplash", NSLocalizedString(@"BRNitroRallySlot.WinLd", nil)), (long)payout];
    [self.machine bringSubviewToFront:splash];
    splash.alpha = 0;
    splash.transform = CGAffineTransformMakeScale(0.6, 0.6);
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.55 initialSpringVelocity:0 options:0 animations:^{
        splash.alpha = 1; splash.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)raceHideWinSplash {
    [UIView animateWithDuration:0.2 animations:^{ self.raceWinSplash.alpha = 0; }];
}

- (void)raceSkipToFinishWithSpins:(NSArray *)spins completion:(dispatch_block_t)completion {
    NSDictionary *last = spins.lastObject;
    if ([last isKindOfClass:NSDictionary.class] && [self parseResult:last]) {
        for (int r = 0; r < NR_REELS; r++) for (int row = 0; row < NR_ROWS; row++) _board[r][row] = _grid[r][row];
        _stripsBuilt = NO;
        [self layoutReelsIfNeeded];
    }
    [self removeWildBlocksAnimated:NO];
    [self clearHighlights];
    NSDictionary *fs = self.freeSpinsBlock;
    NSInteger progress = NRInteger(fs[@"race_progress"]);
    [self raceAdvanceCarToProgress:progress duration:0.2];
    self.raceMultiplierLabel.text = [NSString stringWithFormat:@"×%ld", (long)MAX(1, NRInteger(fs[@"race_multiplier"]))];
    [self markRaceCheckpointsThroughProgress:progress];
    self.raceStatusLabel.text = NRLoc(@"BRSlot.NR.Race.Finish", NSLocalizedString(@"BRNitroRallySlot.Finish", nil));
    [self after:0.3 do:^{ [self raceFinishWithCompletion:completion]; }];
}

#pragma mark Race finish

/// Act three: the car crosses the line, the finish soaks for a beat,
/// then a recap card tells the story in stages — the free spins'
/// winnings on their own, the multiplier the race earned, and the
/// winnings counting up into the multiplied total.
- (void)raceFinishWithCompletion:(dispatch_block_t)completion {
    [self clearPendingRace];
    [self.audio stopRev];
    [self raceHideWinSplash];
    NSDictionary *fs = self.freeSpinsBlock;
    NSInteger progress = NRInteger(fs[@"race_progress"]);
    [self markRaceCheckpointsThroughProgress:progress];
    self.raceStatusLabel.text = NRLoc(@"BRSlot.NR.Race.Finish", NSLocalizedString(@"BRNitroRallySlot.Finish", nil));
    [self.audio playRaceCarDriveBy];   // ...and drives off again at the exit
    [self.audio playFlagFanfare];
    BOOL rm = UIAccessibilityIsReduceMotionEnabled();
    if (!rm) {
        [self startConfettiIn:self.racePanel duration:1.8 intensity:1.0];
        [UIView animateWithDuration:0.8 delay:0.1 options:UIViewAnimationOptionCurveEaseIn animations:^{
            CGRect f = self.raceCarView.frame;
            f.origin.x = self.raceRoadWidth - 28;
            self.raceCarView.frame = f;
            UIView *road = self.raceCarView.superview;
            UILabel *you = [road viewWithTag:771];
            CGRect yf = you.frame; yf.origin.x = f.origin.x; you.frame = yf;
        } completion:nil];
    }
    [self after:(rm ? 0.8 : 1.6) do:^{
        [self raceShowRecapWithCompletion:completion];
    }];
}

- (void)raceShowRecapWithCompletion:(dispatch_block_t)completion {
    NSDictionary *res = self.result;
    NSDictionary *fs = self.freeSpinsBlock;
    NSInteger lineWins = NRInteger(fs[@"line_wins"]);
    NSInteger mult = MAX(1, NRInteger(fs[@"race_multiplier"]));
    NSInteger bonus = NRInteger(fs[@"bonus_payout"]);
    NSInteger finalBalance = NRInteger(res[@"balance"]);
    NSInteger basePayout = NRInteger(res[@"payout"]) - bonus;
    BOOL rm = UIAccessibilityIsReduceMotionEnabled();

    [UIView animateWithDuration:0.35 animations:^{ self.racePanel.alpha = 0; } completion:^(BOOL f) {
        [self.racePanel removeFromSuperview];
        self.racePanel = nil;
    }];

    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(24, 0, W - 48, 218)];
    card.center = CGPointMake(W / 2, H * 0.44);
    card.backgroundColor = [NRC(0x10131F) colorWithAlphaComponent:0.98];
    card.layer.cornerRadius = 18;
    card.layer.borderWidth = 1;
    card.layer.borderColor = [NRGold() colorWithAlphaComponent:0.6].CGColor;
    card.layer.shadowColor = UIColor.blackColor.CGColor;
    card.layer.shadowOpacity = 0.5; card.layer.shadowRadius = 16; card.layer.shadowOffset = CGSizeMake(0, 8);

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 16, W - 80, 26)];
    title.text = NRLoc(@"BRSlot.NR.Race.Complete", NSLocalizedString(@"BRNitroRallySlot.RaceComplete", nil));
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightHeavy];
    title.textColor = NRGold();
    title.textAlignment = NSTextAlignmentCenter;
    [card addSubview:title];

    UILabel *winsCaption = [[UILabel alloc] initWithFrame:CGRectMake(16, 54, W - 80, 20)];
    winsCaption.text = NRLoc(@"BRSlot.NR.Race.RecapWins", NSLocalizedString(@"BRNitroRallySlot.FreeSpinsWinnings", nil));
    winsCaption.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    winsCaption.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    winsCaption.textAlignment = NSTextAlignmentCenter;
    [card addSubview:winsCaption];

    UILabel *winsValue = [[UILabel alloc] initWithFrame:CGRectMake(16, 76, W - 80, 44)];
    winsValue.font = [UIFont systemFontOfSize:36 weight:UIFontWeightBlack];
    winsValue.textColor = UIColor.whiteColor;
    winsValue.textAlignment = NSTextAlignmentCenter;
    winsValue.adjustsFontSizeToFitWidth = YES;
    winsValue.minimumScaleFactor = 0.6;
    winsValue.text = @"0";
    [card addSubview:winsValue];

    UILabel *multLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 126, W - 80, 34)];
    multLabel.text = [NSString stringWithFormat:NRLoc(@"BRSlot.NR.Race.RecapMultiplier", NSLocalizedString(@"BRNitroRallySlot.RaceMultiplierLd", nil)), (long)mult];
    multLabel.font = [UIFont systemFontOfSize:23 weight:UIFontWeightBlack];
    multLabel.textColor = NRGold();
    multLabel.textAlignment = NSTextAlignmentCenter;
    multLabel.alpha = 0;
    multLabel.transform = CGAffineTransformMakeScale(0.6, 0.6);
    [card addSubview:multLabel];

    UILabel *totalCaption = [[UILabel alloc] initWithFrame:CGRectMake(16, 168, W - 80, 20)];
    totalCaption.text = bonus > 0 ? NRLoc(@"BRSlot.NR.Race.RecapTotal", NSLocalizedString(@"BRNitroRallySlot.BonusTotal", nil)) : NRLoc(@"BRSlot.NR.Race.RecapNone", NSLocalizedString(@"BRNitroRallySlot.NoLineWinsForTheMultiplier", nil));
    totalCaption.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    totalCaption.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    totalCaption.textAlignment = NSTextAlignmentCenter;
    totalCaption.alpha = 0;
    [card addSubview:totalCaption];

    card.alpha = 0;
    card.transform = CGAffineTransformMakeScale(0.9, 0.9);
    [self.view addSubview:card];
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.6 initialSpringVelocity:0 options:0 animations:^{
        card.alpha = 1; card.transform = CGAffineTransformIdentity;
    } completion:nil];

    // Stage one: the winnings on their own, no multiplier yet.
    [self countLabel:winsValue from:0 to:lineWins duration:(rm ? 0.3 : 1.4) formatter:^NSString *(NSInteger v) { return NRNum(v); }];
    [self after:(rm ? 0.6 : 1.5) do:^{
        if (bonus <= 0) {
            totalCaption.alpha = 1;
            [self after:1.6 do:^{ [self raceDismissRecap:card basePayout:basePayout bonus:bonus finalBalance:finalBalance completion:completion]; }];
            return;
        }
        // Stage two: the multiplier arrives.
        [UIView animateWithDuration:0.4 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:0 options:0 animations:^{
            multLabel.alpha = 1; multLabel.transform = CGAffineTransformIdentity;
        } completion:nil];
        [self.audio playFlagFanfare];
        [self haptic:UIImpactFeedbackStyleMedium];
        totalCaption.alpha = 1;
        // Stage three: the winnings count up into the multiplied total.
        [self after:0.8 do:^{
            winsValue.textColor = NRGold();
            [self countLabel:winsValue from:lineWins to:bonus duration:(rm ? 0.4 : 3.0) formatter:^NSString *(NSInteger v) { return NRNum(v); }];
            [self.audio playWinForPayoutRatio:(double)bonus / (double)MAX(1, self->_spinWager)];
            if (!rm) [self startConfettiIn:card duration:1.4 intensity:0.9];
            [self after:(rm ? 0.8 : 3.6) do:^{
                [self raceDismissRecap:card basePayout:basePayout bonus:bonus finalBalance:finalBalance completion:completion];
            }];
        }];
    }];
}

- (void)raceDismissRecap:(UIView *)card basePayout:(NSInteger)basePayout bonus:(NSInteger)bonus finalBalance:(NSInteger)finalBalance completion:(dispatch_block_t)completion {
    NSDictionary *res = self.result;
    [UIView animateWithDuration:0.35 animations:^{
        card.alpha = 0; card.transform = CGAffineTransformMakeScale(0.92, 0.92);
    } completion:^(BOOL f) { [card removeFromSuperview]; }];
    if (bonus > 0) {
        NSDictionary *fs = self.freeSpinsBlock;
        [self setMessage:[NSString stringWithFormat:NRLoc(@"BRSlot.NR.Race.Bonus", NSLocalizedString(@"BRNitroRallySlot.RaceBonusLdLdLdCoins", nil)), (long)NRInteger(fs[@"line_wins"]), (long)MAX(1, NRInteger(fs[@"race_multiplier"])), (long)bonus] highlight:YES];
        [self countLabel:self.winLabel from:basePayout to:NRInteger(res[@"payout"]) duration:0.8 formatter:^NSString *(NSInteger v) { return NRNum(v); }];
        NSInteger from = _balance;
        _balance = finalBalance;
        _balanceChecked = YES;
        [self countLabel:self.balanceLabel from:from to:finalBalance duration:0.8 formatter:^NSString *(NSInteger v) {
            return [NSString stringWithFormat:NRLoc(@"BRSlot.Balance.Value", NSLocalizedString(@"BRNitroRallySlot.LdEzCoins", nil)), EZCommaBalance(v)];
        }];
        [self pulseWin];
    } else {
        [self setMessage:NRLoc(@"BRSlot.NR.Race.NoBonus", NSLocalizedString(@"BRNitroRallySlot.RaceFinishedNoLineWinsTo", nil)) highlight:NO];
        _balance = finalBalance;
        _balanceChecked = YES;
        [self refreshLabels];
    }
    [self after:0.9 do:^{
        if (bonus > 0 && [BRSlotCelebration celebrateBigWinInView:self.view payout:bonus totalBet:MAX(1, self->_spinWager)]) {
            [self.audio playFlagFanfare];
            [self.winGIF captureCelebration];
            [self after:2.4 do:completion];
        } else {
            completion();
        }
    }];
}

#pragma mark Flag wilds

/// Contiguous runs of wild reels, as {first, count} pairs.
- (NSArray<NSArray<NSNumber *> *> *)wildGroups {
    NSMutableArray *groups = [NSMutableArray array];
    int r = 0;
    while (r < NR_REELS) {
        if (!_wildReel[r]) { r++; continue; }
        int start = r;
        while (r < NR_REELS && _wildReel[r]) r++;
        [groups addObject:@[@(start), @(r - start)]];
    }
    return groups;
}

- (CGRect)blockFrameForGroupStart:(NSInteger)start count:(NSInteger)count {
    CGRect first = [self.reelViews[start] convertRect:self.reelViews[start].bounds toView:self.machine];
    CGRect last = [self.reelViews[start + count - 1] convertRect:self.reelViews[start + count - 1].bounds toView:self.machine];
    return CGRectUnion(first, last);
}

/// After the reels stop, each run of wild reels falls in as ONE flag: a run of
/// two reels is one flag stretched across two reels and all three rows.
- (void)dropWildsThen:(dispatch_block_t)completion {
    NSArray<NSArray<NSNumber *> *> *groups = [self wildGroups];
    if (groups.count == 0) { completion(); return; }
    NSUInteger epoch = _epoch;
    NSUInteger winGen = _winGen;
    BOOL jackpot = NRBool(self.result[@"is_jackpot"]);
    [self setMessage:NRLoc(@"BRSlot.NR.WildsIncoming", NSLocalizedString(@"BRNitroRallySlot.FlagsAreFalling", nil)) highlight:YES];
    NSTimeInterval at = 0.15;
    for (NSUInteger g = 0; g < groups.count; g++) {
        NSInteger start = groups[g][0].integerValue, count = groups[g][1].integerValue;
        BOOL last = (g == groups.count - 1);
        [self after:at do:^{
            if (winGen != self->_winGen) return;
            CGRect target = [self blockFrameForGroupStart:start count:count];
            UIImageView *block = [[UIImageView alloc] initWithImage:[BRNitroRallyArt flagBlockWithReels:count size:target.size]];
            block.contentMode = UIViewContentModeScaleToFill;
            block.userInteractionEnabled = NO;
            block.layer.shadowColor = NRC(0xFFFFFF).CGColor;
            block.layer.shadowOpacity = .5; block.layer.shadowRadius = 8; block.layer.shadowOffset = CGSizeZero;
            block.frame = CGRectOffset(target, 0, -(target.size.height + 40));
            block.alpha = 0;
            block.tag = (start << 8) | count;                 // remembered so a relayout can re-place it
            [self.machine addSubview:block];
            [self.wildBlocks addObject:block];
            for (NSInteger r = start; r < start + count; r++) self->_wildCovered[r] = YES;
            [self.audio playWildDrop];
            [self haptic:UIImpactFeedbackStyleHeavy];
            [UIView animateWithDuration:0.18 animations:^{ block.alpha = 1; }];
            [UIView animateWithDuration:0.62 delay:0 usingSpringWithDamping:0.58 initialSpringVelocity:0.4 options:UIViewAnimationOptionAllowUserInteraction animations:^{
                block.frame = target;
            } completion:nil];
            [self after:0.38 do:^{                          // the landing: ring + cabinet knock
                [self haptic:UIImpactFeedbackStyleHeavy];
                UIView *ring = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 40, 40)];
                ring.center = CGPointMake(CGRectGetMidX(target), CGRectGetMaxY(target) - 10);
                ring.layer.cornerRadius = 20; ring.layer.borderWidth = 3;
                ring.layer.borderColor = NRGold().CGColor;
                ring.userInteractionEnabled = NO;
                [self.machine addSubview:ring];
                [UIView animateWithDuration:0.55 animations:^{ ring.transform = CGAffineTransformMakeScale(MAX(4, target.size.width / 24.0), 1.6); ring.alpha = 0; } completion:^(BOOL f) { [ring removeFromSuperview]; }];
                CAKeyframeAnimation *knock = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.y"];
                knock.values = @[@0, @6, @-3, @2, @0]; knock.duration = 0.3;
                [self.machine.layer addAnimation:knock forKey:@"nrKnock"];
            }];
        }];
        at += 0.55;
        if (last) {
            [self after:at + 0.35 do:^{
                if (self->_epoch != epoch) return;
                [self.audio playFlagFanfare];
                if (jackpot) {
                    CABasicAnimation *shake = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
                    shake.fromValue = @-5; shake.toValue = @5; shake.duration = 0.05; shake.autoreverses = YES; shake.repeatCount = 40;
                    [self.machine.layer addAnimation:shake forKey:@"nrShake"];
                }
            }];
            [self after:at + 0.95 do:completion];
        }
    }
}

- (void)relayoutWildBlocks {
    for (UIImageView *block in self.wildBlocks) {
        NSInteger start = block.tag >> 8, count = block.tag & 0xFF;
        if (start < 0 || count < 1 || start + count > NR_REELS) continue;
        block.frame = [self blockFrameForGroupStart:start count:count];
    }
}

- (void)removeWildBlocksAnimated:(BOOL)animated {
    for (int r = 0; r < NR_REELS; r++) _wildCovered[r] = NO;
    NSArray<UIImageView *> *blocks = [self.wildBlocks copy];
    [self.wildBlocks removeAllObjects];
    for (UIImageView *block in blocks) {
        if (animated) {
            [UIView animateWithDuration:0.18 animations:^{ block.alpha = 0; block.transform = CGAffineTransformMakeScale(1.04, 1.04); } completion:^(BOOL f) { [block removeFromSuperview]; }];
        } else {
            [block removeFromSuperview];
        }
    }
}

#pragma mark Nitro meter

- (CGFloat)carMinX { return 6; }
- (CGFloat)carMaxX {
    CGFloat w = self.trackView.bounds.size.width;
    return MAX([self carMinX], w * 0.945 - kNRCarW * 0.9);       // nose reaches the chequered strip
}
- (CGFloat)carXForNitro:(NSInteger)n {
    if (_meterSize <= 0) return [self carMinX];
    CGFloat p = MAX(0, MIN(1.0, (CGFloat)n / _meterSize));
    return [self carMinX] + ([self carMaxX] - [self carMinX]) * p;
}

- (void)updateMeterAnimated:(BOOL)animated {
    CGFloat w = self.trackView.bounds.size.width, h = self.trackView.bounds.size.height;
    if (w < 1) return;
    if (!self.trackView.image || fabs(self.trackView.image.size.width - w) > 1) {
        self.trackView.image = [BRNitroRallyArt trackWithSize:CGSizeMake(w, h)];
    }
    if (_meterBusy) return;                       // the finish-line sequence owns the car
    [NSUserDefaults.standardUserDefaults setInteger:_meterNitro forKey:kNRMeterKey];
    CGFloat x = [self carXForNitro:_meterNitro];
    CGRect carFrame = CGRectMake(x, (h - kNRCarH) / 2, kNRCarW, kNRCarH);
    CGRect fillFrame = CGRectMake(0, (h - 18) / 2, x + kNRCarW * 0.5, 18);
    self.meterGradient.frame = CGRectMake(0, 0, fillFrame.size.width, 18);
    [self refreshBanner];
    void (^apply)(void) = ^{
        self.meterCar.frame = carFrame;
        self.meterFill.frame = fillFrame;
    };
    if (animated) {
        [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0.5 options:UIViewAnimationOptionBeginFromCurrentState animations:apply completion:nil];
    } else {
        apply();
    }
    BOOL near = _meterSize > 0 && (CGFloat)_meterNitro / _meterSize >= 0.85;
    if (near && ![self.trackView.layer animationForKey:@"nrNear"]) {
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"borderColor"];
        pulse.fromValue = (id)[NRGold() colorWithAlphaComponent:.65].CGColor;
        pulse.toValue = (id)UIColor.whiteColor.CGColor;
        pulse.duration = 0.5; pulse.autoreverses = YES; pulse.repeatCount = HUGE_VALF;
        [self.trackView.layer addAnimation:pulse forKey:@"nrNear"];
    } else if (!near) {
        [self.trackView.layer removeAnimationForKey:@"nrNear"];
    }
}

/// A small flourish on the car each time a canister arrives.
- (void)bumpMeter {
    [UIView animateWithDuration:0.09 animations:^{ self.meterCar.transform = CGAffineTransformMakeScale(1.2, 1.2); }
                     completion:^(BOOL f) { [UIView animateWithDuration:0.18 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:0 options:0 animations:^{ self.meterCar.transform = CGAffineTransformIdentity; } completion:nil]; }];
}

/// After the wins: every nitro canister on the board flies off its reel into
/// the meter with a whoosh and the car creeps forward. If that fills the
/// meter, the car crosses the line and the meter pays out.
- (void)feedMeterThen:(dispatch_block_t)completion {
    NSDictionary *res = self.result;
    if (NRInteger(res[@"meter_size"]) > 0) _meterSize = NRInteger(res[@"meter_size"]);
    BOOL hasMeter = res[@"meter_nitro"] != nil;
    BOOL filled = NRBool(res[@"meter_filled"]);
    NSInteger payout = NRInteger(res[@"meter_payout"]);
    NSInteger after = MAX(0, MIN(_meterSize, NRInteger(res[@"meter_nitro"])));
    NSInteger finalBalance = NRInteger(res[@"balance"]) - NRInteger(res[@"bonus_payout"]);   // the race bonus lands later, at the end of the race
    if (!hasMeter || _nitroTotal <= 0) {
        if (hasMeter) { _meterNitro = after; [self updateMeterAnimated:YES]; }
        completion();
        return;
    }
    NSMutableArray<NSValue *> *starts = [NSMutableArray array];
    CGFloat s = _cellSize;
    for (int r = 0; r < NR_REELS; r++) for (int row = 0; row < NR_ROWS; row++) {
        if (_grid[r][row] != NRSymbolNitro) continue;
        CGRect cell = [self.reelViews[r] convertRect:CGRectMake(0, row * s, s, s) toView:self.view];
        [starts addObject:[NSValue valueWithCGRect:CGRectInset(cell, s * 0.05, s * 0.05)]];
    }
    NSInteger count = starts.count;
    NSInteger before = _meterNitro;
    __block NSInteger arrived = 0;
    NSUInteger epoch = _epoch;
    for (NSInteger k = 0; k < count; k++) {
        CGRect start = starts[k].CGRectValue;
        NSTimeInterval delay = k * 0.15;
        [self after:delay do:^{
            if (self->_leaving || self->_epoch != epoch) return;
            UIImageView *can = [[UIImageView alloc] initWithImage:[BRNitroRallyArt imageForSymbol:NRSymbolNitro size:start.size]];
            can.frame = start;
            can.layer.shadowColor = NRC(0x4FD8FF).CGColor;
            can.layer.shadowOpacity = 1; can.layer.shadowRadius = 12; can.layer.shadowOffset = CGSizeZero;
            [self.view addSubview:can];
            [self.audio playNitroWhooshAtIndex:k];

            NSInteger expected = MIN(self->_meterSize, before + k + 1);
            CGPoint target = [self.trackView convertPoint:CGPointMake([self carXForNitro:expected] + kNRCarW * 0.5, self.trackView.bounds.size.height / 2) toView:self.view];
            CGPoint from = can.center;
            CGPoint control = CGPointMake((from.x + target.x) / 2 + (k % 2 ? 60 : -60), MIN(from.y, target.y) - 70);
            UIBezierPath *path = [UIBezierPath bezierPath];
            [path moveToPoint:from];
            [path addQuadCurveToPoint:target controlPoint:control];

            for (int t = 1; t <= 6; t++) {             // exhaust trail
                [self after:0.07 * t do:^{
                    CGPoint here = can.layer.presentationLayer ? can.layer.presentationLayer.position : can.center;
                    UIView *spark = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 8)];
                    spark.center = here;
                    spark.layer.cornerRadius = 4;
                    spark.backgroundColor = (t % 2) ? NRC(0x7FE0FF) : NRC(0xFFD86B);
                    spark.layer.shadowColor = spark.backgroundColor.CGColor; spark.layer.shadowOpacity = 1; spark.layer.shadowRadius = 5; spark.layer.shadowOffset = CGSizeZero;
                    [self.view insertSubview:spark belowSubview:can];
                    [UIView animateWithDuration:0.35 animations:^{ spark.alpha = 0; spark.transform = CGAffineTransformMakeScale(0.2, 0.2); } completion:^(BOOL f) { [spark removeFromSuperview]; }];
                }];
            }
            CAKeyframeAnimation *fly = [CAKeyframeAnimation animationWithKeyPath:@"position"];
            fly.path = path.CGPath;
            fly.duration = 0.5;
            fly.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.55 :0.0 :0.8 :0.6];
            fly.fillMode = kCAFillModeForwards; fly.removedOnCompletion = NO;
            CABasicAnimation *shrink = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
            shrink.fromValue = @1.0; shrink.toValue = @0.3; shrink.duration = 0.5;
            shrink.fillMode = kCAFillModeForwards; shrink.removedOnCompletion = NO;
            CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
            spin.fromValue = @0; spin.toValue = @(M_PI * (k % 2 ? 2 : -2)); spin.duration = 0.5;
            spin.fillMode = kCAFillModeForwards; spin.removedOnCompletion = NO;
            [CATransaction begin];
            [CATransaction setCompletionBlock:^{
                [can removeFromSuperview];
                if (self->_leaving || self->_epoch != epoch) return;
                self->_meterNitro = expected;
                [self updateMeterAnimated:YES];
                [self bumpMeter];
                [self haptic:UIImpactFeedbackStyleLight];
                arrived++;
                if (arrived == count) {
                    [self after:0.25 do:^{
                        if (self->_leaving || self->_epoch != epoch) return;
                        if (filled) {
                            self->_meterNitro = self->_meterSize;
                            [self updateMeterAnimated:YES];
                            [self launchCarWithPayout:payout newBalance:finalBalance remainder:after completion:completion];
                        } else {
                            self->_meterNitro = after;
                            [self updateMeterAnimated:YES];
                            completion();
                        }
                    }];
                }
            }];
            [can.layer addAnimation:fly forKey:@"fly"];
            [can.layer addAnimation:shrink forKey:@"shrink"];
            [can.layer addAnimation:spin forKey:@"spin"];
            [CATransaction commit];
        }];
    }
}

/// Meter full: the car revs and shakes, then launches across the finish line in
/// a burst of coins and sparks, the prize counts up and the car starts over.
- (void)launchCarWithPayout:(NSInteger)payout newBalance:(NSInteger)newBalance remainder:(NSInteger)remainder completion:(dispatch_block_t)completion {
    UIView *host = self.view;
    NSUInteger epoch = _epoch;
    CGFloat trackW = self.trackView.bounds.size.width, trackH = self.trackView.bounds.size.height;
    CGPoint finish = [self.trackView convertPoint:CGPointMake(trackW * 0.96, trackH / 2) toView:host];
    _meterBusy = YES;
    self.bannerLabel.text = NRLoc(@"BRSlot.NR.MeterFull", NSLocalizedString(@"BRNitroRallySlot.NitroTankFull", nil));
    self.bannerLabel.textColor = UIColor.whiteColor;
    [self.audio playMeterCharge];
    [self haptic:UIImpactFeedbackStyleMedium];

    // 1. Charge: the car trembles harder and the track glows.
    CAKeyframeAnimation *shake = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.y"];
    NSMutableArray *ys = [NSMutableArray array];
    for (int i = 0; i < 36; i++) [ys addObject:@((i % 2 ? 1 : -1) * (0.5 + 2.5 * i / 36.0))];
    [ys addObject:@0];
    shake.values = ys; shake.duration = 1.3;
    [self.meterCar.layer addAnimation:shake forKey:@"nrCarShake"];
    self.trackView.layer.borderColor = UIColor.whiteColor.CGColor;
    for (int i = 0; i < 4; i++) {
        [self after:0.2 + i * 0.3 do:^{
            [UIView animateWithDuration:0.12 animations:^{ self.meterFill.alpha = 0.4; } completion:^(BOOL f) { [UIView animateWithDuration:0.12 animations:^{ self.meterFill.alpha = 1; }]; }];
            [self haptic:UIImpactFeedbackStyleLight];
        }];
    }

    // 2. Launch and boom.
    [self after:1.4 do:^{
        if (self->_leaving || self->_epoch != epoch) { self->_meterBusy = NO; completion(); return; }
        [UIView animateWithDuration:0.4 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
            self.meterCar.frame = CGRectMake(trackW + 10, self.meterCar.frame.origin.y, kNRCarW, kNRCarH);
            self.meterFill.frame = CGRectMake(0, self.meterFill.frame.origin.y, trackW + 10 + kNRCarW, 18);
        } completion:nil];
        [self after:0.32 do:^{
            [self.audio playMeterBoom];
            [self haptic:UIImpactFeedbackStyleHeavy];
            [self after:0.12 do:^{ [self haptic:UIImpactFeedbackStyleHeavy]; }];

            UIView *flash = [[UIView alloc] initWithFrame:host.bounds];
            flash.backgroundColor = UIColor.whiteColor; flash.userInteractionEnabled = NO; flash.alpha = 0.9;
            [host addSubview:flash];
            [UIView animateWithDuration:0.55 animations:^{ flash.alpha = 0; } completion:^(BOOL f) { [flash removeFromSuperview]; }];

            for (int i = 0; i < 3; i++) {
                UIView *ring = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 60, 60)];
                ring.center = finish; ring.userInteractionEnabled = NO;
                ring.layer.cornerRadius = 30;
                ring.layer.borderWidth = 5 - i;
                ring.layer.borderColor = (i == 1 ? NRC(0x4FD8FF) : NRC(0xFFE48F)).CGColor;
                ring.alpha = 0.95;
                [host addSubview:ring];
                [UIView animateWithDuration:0.9 delay:0.1 * i options:UIViewAnimationOptionCurveEaseOut animations:^{
                    ring.transform = CGAffineTransformMakeScale(12 + i * 3, 12 + i * 3);
                    ring.alpha = 0;
                } completion:^(BOOL f) { [ring removeFromSuperview]; }];
            }

            CAEmitterLayer *burst = [CAEmitterLayer layer];
            burst.frame = host.bounds;
            burst.emitterPosition = finish;
            burst.emitterShape = kCAEmitterLayerPoint;
            burst.renderMode = kCAEmitterLayerAdditive;
            NSMutableArray *cells = [NSMutableArray array];
            UIImage *canImage = [BRNitroRallyArt imageForSymbol:NRSymbolNitro size:CGSizeMake(34, 34)];
            for (NSNumber *kind in @[@0, @1, @2, @3]) {
                CAEmitterCell *cell = [CAEmitterCell emitterCell];
                cell.contents = (id)(kind.intValue == 3 ? canImage : NRParticleImage(kind.intValue)).CGImage;
                cell.birthRate = 80; cell.lifetime = 2.6;
                cell.velocity = 380; cell.velocityRange = 170;
                cell.emissionRange = 2 * M_PI;
                cell.yAcceleration = 420;
                cell.spin = 3; cell.spinRange = 6;
                cell.scale = kind.intValue == 3 ? 0.7 : 0.55; cell.scaleRange = 0.3;
                cell.alphaSpeed = -0.3;
                [cells addObject:cell];
            }
            burst.emitterCells = cells;
            [host.layer addSublayer:burst];
            [self after:0.14 do:^{ burst.birthRate = 0; }];
            [self after:3.0 do:^{ [burst removeFromSuperlayer]; }];
            [self startConfettiIn:host duration:3.2 intensity:1.8];

            UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, MIN(host.bounds.size.width - 40, 320), 130)];
            card.center = CGPointMake(host.bounds.size.width / 2, CGRectGetMidY([self.machine convertRect:self.machine.bounds toView:host]));
            card.backgroundColor = [NRC(0x12142A) colorWithAlphaComponent:.94];
            card.layer.cornerRadius = 26; card.layer.borderWidth = 3; card.layer.borderColor = NRGold().CGColor;
            card.layer.shadowColor = NRC(0xFF6A3C).CGColor; card.layer.shadowOpacity = 1; card.layer.shadowRadius = 24; card.layer.shadowOffset = CGSizeZero;
            card.userInteractionEnabled = NO;
            UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(8, 12, card.bounds.size.width - 16, 34)];
            title.text = NRLoc(@"BRSlot.NR.MeterBoom", NSLocalizedString(@"BRNitroRallySlot.ChequeredFlag", nil));
            title.font = NRItalic(28, UIFontWeightBlack);
            title.textColor = NRC(0xFFFFFF); title.textAlignment = NSTextAlignmentCenter;
            title.adjustsFontSizeToFitWidth = YES; title.minimumScaleFactor = .6;
            UILabel *prize = [[UILabel alloc] initWithFrame:CGRectMake(8, 52, card.bounds.size.width - 16, 56)];
            prize.font = [UIFont monospacedDigitSystemFontOfSize:44 weight:UIFontWeightBlack];
            prize.textColor = NRC(0xFFE48F); prize.textAlignment = NSTextAlignmentCenter;
            prize.adjustsFontSizeToFitWidth = YES; prize.minimumScaleFactor = 0.5;
            prize.text = @"+0";
            [card addSubview:title]; [card addSubview:prize];
            [host addSubview:card];
            card.transform = CGAffineTransformMakeScale(0.2, 0.2); card.alpha = 0;
            [UIView animateWithDuration:0.55 delay:0.15 usingSpringWithDamping:0.5 initialSpringVelocity:0.6 options:0 animations:^{
                card.transform = CGAffineTransformIdentity; card.alpha = 1;
            } completion:nil];
            [self after:0.3 do:^{
                [self.audio playWinForPayoutRatio:20];
                [self countLabel:prize from:0 to:payout duration:1.4 formatter:^NSString *(NSInteger v) { return [NSString stringWithFormat:@"+%@", NRNum(v)]; }];
                NSInteger fromBalance = self->_balance;
                [self countLabel:self.balanceLabel from:fromBalance to:newBalance duration:1.4 formatter:^NSString *(NSInteger v) {
                    return [NSString stringWithFormat:NRLoc(@"BRSlot.Balance.Value", NSLocalizedString(@"BRNitroRallySlot.LdEzCoins", nil)), EZCommaBalance(v)];
                }];
                self->_balance = newBalance;
                self->_balanceChecked = YES;
            }];
            [self setMessage:[NSString stringWithFormat:NRLoc(@"BRSlot.NR.MeterWon", NSLocalizedString(@"BRNitroRallySlot.NitroMeterBonusLdCoins", nil)), (long)payout] highlight:YES];

            // 3. Reset: the card leaves and a fresh car rolls onto the start line.
            [self after:3.6 do:^{
                [UIView animateWithDuration:0.35 animations:^{ card.alpha = 0; card.transform = CGAffineTransformMakeScale(1.15, 1.15); } completion:^(BOOL f) { [card removeFromSuperview]; }];
                [self.meterCar.layer removeAnimationForKey:@"nrCarShake"];
                self.trackView.layer.borderColor = [NRGold() colorWithAlphaComponent:.65].CGColor;
                self->_meterNitro = remainder;
                self->_meterBusy = NO;
                CGFloat startX = -kNRCarW - 8;
                self.meterCar.frame = CGRectMake(startX, self.meterCar.frame.origin.y, kNRCarW, kNRCarH);
                self.meterFill.frame = CGRectMake(0, self.meterFill.frame.origin.y, 0, 18);
                [self updateMeterAnimated:YES];
                [self after:1.0 do:completion];
            }];
        }];
    }];
}

#pragma mark Wins and highlights

static NSArray<UIColor *> *NRLineColors(void) {
    return @[NRC(0xFFD60A), NRC(0x30D158), NRC(0x64D2FF), NRC(0xFF453A), NRC(0xBF5AF2), NRC(0xFF9F0A), NRC(0x5E5CE6), NRC(0xFF375F), NRC(0xA7F432)];
}

- (void)clearHighlights {
    for (NSInteger r = 0; r < NR_REELS; r++) {
        for (UIView *mark in self.highlights[r]) { mark.hidden = YES; [mark.layer removeAllAnimations]; }
        for (UIImageView *cell in self.stripCells[r]) { [cell.layer removeAllAnimations]; cell.transform = CGAffineTransformIdentity; }
    }
    for (UIView *mark in self.wildMarks) [mark removeFromSuperview];
    [self.wildMarks removeAllObjects];
}

- (void)lightCellAtReel:(NSInteger)reel row:(NSInteger)row color:(UIColor *)color pulse:(BOOL)pulse {
    if (_wildCovered[reel]) {
        // The cell is under a flag block: draw the mark above the block, on the cabinet.
        CGRect cell = [self.reelViews[reel] convertRect:CGRectMake(0, row * _cellSize, _cellSize, _cellSize) toView:self.machine];
        UIView *mark = [[UIView alloc] initWithFrame:CGRectInset(cell, 2, 2)];
        mark.userInteractionEnabled = NO;
        mark.layer.borderWidth = 3; mark.layer.cornerRadius = 8;
        mark.layer.borderColor = color.CGColor;
        mark.backgroundColor = [color colorWithAlphaComponent:.22];
        [self.machine addSubview:mark];
        [self.wildMarks addObject:mark];
        if (pulse) {
            CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
            fade.fromValue = @1; fade.toValue = @0.45; fade.duration = 0.55; fade.autoreverses = YES; fade.repeatCount = HUGE_VALF;
            [mark.layer addAnimation:fade forKey:@"nrPulse"];
        }
        return;
    }
    UIView *mark = self.highlights[reel][row];
    mark.hidden = NO;
    mark.layer.borderColor = color.CGColor;
    mark.backgroundColor = [color colorWithAlphaComponent:.22];
    if (pulse) {
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @1; fade.toValue = @0.45; fade.duration = 0.55; fade.autoreverses = YES; fade.repeatCount = HUGE_VALF;
        [mark.layer addAnimation:fade forKey:@"nrPulse"];
        UIImageView *cell = self.stripCells[reel][1 + row];
        if (UIAccessibilityIsReduceMotionEnabled()) {
            [UIView animateWithDuration:0.18 animations:^{ cell.transform = CGAffineTransformMakeScale(1.1, 1.1); }];
        } else {
            CATransform3D perspective = CATransform3DIdentity;
            perspective.m34 = -1.0 / 420.0;
            cell.superview.layer.sublayerTransform = perspective;
            CABasicAnimation *size = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
            size.fromValue = @1; size.toValue = @1.18; size.duration = 0.48;
            size.autoreverses = YES; size.repeatCount = HUGE_VALF;
            size.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            size.beginTime = CACurrentMediaTime() + reel * 0.09;
            [cell.layer addAnimation:size forKey:@"winSizePulse"];
            CAKeyframeAnimation *rock = [CAKeyframeAnimation animationWithKeyPath:@"transform.rotation.y"];
            rock.values = @[@0, @0.38, @0, @-0.38, @0];
            rock.duration = 1.44; rock.repeatCount = HUGE_VALF;
            rock.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            rock.beginTime = CACurrentMediaTime() + reel * 0.09;
            [cell.layer addAnimation:rock forKey:@"winYRock"];
        }
    }
}

- (void)presentWinsThen:(dispatch_block_t)completion {
    NSUInteger winGen = _winGen;
    NSDictionary *res = self.result;
    NSInteger payout = NRInteger(res[@"payout"]) - NRInteger(res[@"bonus_payout"]);   // the race bonus lands at the end of the free-spins race
    NSInteger balance = NRInteger(res[@"balance"]) - NRInteger(res[@"meter_payout"]) - NRInteger(res[@"bonus_payout"]);   // meter prize lands with the finish-line burst
    NSInteger bet = NRInteger(res[@"bet_per_line"]) ?: 1;
    NSInteger lines = NRInteger(res[@"lines"]) ?: 1;
    NSInteger fromBalance = _winFromSet ? _winFromBalance : _balance;
    _winFromSet = NO;
    _balance = balance;
    _balanceChecked = YES;
    NSArray *winners = [res[@"winning_lines"] isKindOfClass:NSArray.class] ? res[@"winning_lines"] : @[];
    if (payout <= 0) {
        [self refreshLabels];
        if ([self hasFreeSpinsRace]) {
            [self setMessage:NRLoc(@"BRSlot.NR.Race.Starting", NSLocalizedString(@"BRNitroRallySlot.FreeSpinsRaceE9A1", nil)) highlight:YES];
        } else {
            [self setMessage:[NSString stringWithFormat:NRLoc(@"BRSlot.NR.NoWin", NSLocalizedString(@"BRNitroRallySlot.NoWinLdCoins", nil)), (long)_spinWager] highlight:NO];
        }
        [self after:0.2 do:^{ if (winGen == self->_winGen) completion(); }];
        return;
    }
    BOOL celebrated = NO;
    if (NRBool(res[@"is_jackpot"])) {
        [BRSlotCelebration celebrateJackpotInView:self.view payout:payout totalBet:MAX(1, lines * bet)];
        [self.audio playJackpotCelebration];
        [self.winGIF captureCelebration];
        celebrated = YES;
    } else if ([BRSlotCelebration celebrateBigWinInView:self.view payout:payout totalBet:MAX(1, lines * bet)]) {
        [self.audio playFlagFanfare];
        [self.winGIF captureCelebration];
        celebrated = YES;
    }
    [self.audio playWinForPayoutRatio:(double)payout / (double)MAX(1, lines * bet)];
    [BRSlotChrome presentWinCountUpInView:self.view overView:self.machine title:NSLocalizedString(@"BRSlot.Win.Winner", nil) amount:payout];
    [self countLabel:self.winLabel from:0 to:payout duration:0.55 formatter:^NSString *(NSInteger v) { return NRNum(v); }];
    [self pulseWin];
    [self countLabel:self.balanceLabel from:fromBalance to:balance duration:0.55 formatter:^NSString *(NSInteger v) {
        return [NSString stringWithFormat:NRLoc(@"BRSlot.Balance.Value", NSLocalizedString(@"BRNitroRallySlot.LdEzCoins", nil)), EZCommaBalance(v)];
    }];
    [self setMessage:[NSString stringWithFormat:NRLoc(@"BRSlot.NR.WonCoins", NSLocalizedString(@"BRNitroRallySlot.WonLdCoins", nil)), (long)payout] highlight:YES];

    NSArray<UIColor *> *palette = NRLineColors();
    NSTimeInterval per = 0.7;
    BOOL oneByOne = winners.count <= 3;
    for (NSUInteger i = 0; i < winners.count; i++) {
        NSDictionary *line = winners[i];
        if (![line isKindOfClass:NSDictionary.class]) continue;
        NSArray *rows = [line[@"rows"] isKindOfClass:NSArray.class] ? line[@"rows"] : @[];
        NSInteger matches = MIN(5, MAX(0, NRInteger(line[@"matches"])));
        NSInteger lineIndex = MAX(0, NRInteger(line[@"index"]));
        UIColor *color = palette[lineIndex % (NSInteger)palette.count];
        NSInteger symbolIndex = [BRNitroRallyArt symbolForServerName:NRString(line[@"symbol"]) ?: @""];
        NSString *detail = [NSString stringWithFormat:NRLoc(@"BRSlot.NR.WinLine", @"Line %ld · %ld× %@ · +%@"),
                            (long)(lineIndex + 1), (long)matches,
                            symbolIndex >= 0 ? [BRNitroRallyArt nameForSymbol:(NRSymbol)symbolIndex] : @"",
                            NRNum(NRInteger(line[@"coins"]))];
        void (^show)(void) = ^{
            if (winGen != self->_winGen) return;
            if (oneByOne) [self clearHighlights];
            for (NSInteger col = 0; col < matches && col < (NSInteger)rows.count; col++) {
                NSInteger row = NRInteger(rows[col]);
                if (row >= 0 && row < NR_ROWS) [self lightCellAtReel:col row:row color:color pulse:oneByOne];
            }
            if (oneByOne) [self setMessage:detail highlight:YES];
        };
        if (oneByOne) [self after:i * per do:show]; else show();
    }
    NSTimeInterval total = oneByOne ? MAX(0.9, winners.count * per + 0.2) : 1.2;
    if (celebrated) total = MAX(total, 2.4);
    [self after:total do:^{
        if (winGen != self->_winGen) return;
        [self clearHighlights];
        completion();
    }];
}

- (void)countLabel:(UILabel *)label from:(NSInteger)from to:(NSInteger)to duration:(NSTimeInterval)duration formatter:(NSString *(^)(NSInteger))formatter {
    NSUInteger winGen = _winGen;
    NSInteger steps = MAX(1, (NSInteger)(duration * 30));
    for (NSInteger i = 1; i <= steps; i++) {
        double p = (double)i / steps, eased = 1 - (1 - p) * (1 - p);
        NSInteger value = from + (NSInteger)llround((to - from) * eased);
        [self after:duration * p do:^{ if (winGen == self->_winGen) label.text = formatter(value); }];
    }
}

#pragma mark Nitro effects

- (void)pulseNitroAtReel:(NSInteger)reel row:(NSInteger)row {
    CGFloat s = _cellSize;
    UIView *reelView = self.reelViews[reel];
    CGRect slot = [reelView convertRect:CGRectMake(0, row * s, s, s) toView:self.machine];
    CGRect frame = CGRectInset(slot, s * 0.05, s * 0.05);
    UIImageView *copy = [[UIImageView alloc] initWithImage:[BRNitroRallyArt imageForSymbol:NRSymbolNitro size:frame.size]];
    copy.frame = frame;
    copy.layer.shadowColor = NRC(0x4FD8FF).CGColor;
    copy.layer.shadowOpacity = 1; copy.layer.shadowRadius = 14; copy.layer.shadowOffset = CGSizeZero;
    UIView *ring = [[UIView alloc] initWithFrame:CGRectMake(0, 0, slot.size.width, slot.size.width)];
    ring.center = CGPointMake(CGRectGetMidX(slot), CGRectGetMidY(slot));
    ring.layer.cornerRadius = slot.size.width / 2;
    ring.layer.borderWidth = 3;
    ring.layer.borderColor = NRC(0x4FD8FF).CGColor;
    [self.machine addSubview:ring];
    [self.machine addSubview:copy];
    [UIView animateWithDuration:0.16 animations:^{ copy.transform = CGAffineTransformMakeScale(1.4, 1.4); } completion:^(BOOL f) {
        [UIView animateWithDuration:0.28 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:0 options:0 animations:^{ copy.transform = CGAffineTransformIdentity; } completion:^(BOOL f2) {
            [UIView animateWithDuration:0.2 animations:^{ copy.alpha = 0; } completion:^(BOOL f3) { [copy removeFromSuperview]; }];
        }];
    }];
    [UIView animateWithDuration:0.6 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        ring.transform = CGAffineTransformMakeScale(2.6, 2.6);
        ring.alpha = 0;
    } completion:^(BOOL f) { [ring removeFromSuperview]; }];
}

- (void)startConfettiIn:(UIView *)host duration:(NSTimeInterval)duration intensity:(CGFloat)intensity {
    CAEmitterLayer *emitter = [CAEmitterLayer layer];
    emitter.frame = host.bounds;
    emitter.emitterPosition = CGPointMake(host.bounds.size.width / 2, -12);
    emitter.emitterSize = CGSizeMake(host.bounds.size.width, 2);
    emitter.emitterShape = kCAEmitterLayerLine;
    emitter.renderMode = kCAEmitterLayerUnordered;
    NSMutableArray *cells = [NSMutableArray array];
    for (NSNumber *kind in @[@0, @2]) {
        CAEmitterCell *cell = [CAEmitterCell emitterCell];
        cell.contents = (id)NRParticleImage(kind.intValue).CGImage;
        cell.birthRate = 12 * intensity;
        cell.lifetime = 5.5;
        cell.velocity = 170; cell.velocityRange = 70;
        cell.emissionLongitude = M_PI_2; cell.emissionRange = M_PI / 5;
        cell.yAcceleration = 260;
        cell.spin = 2.5; cell.spinRange = 4;
        cell.scale = 0.55; cell.scaleRange = 0.25;
        [cells addObject:cell];
    }
    emitter.emitterCells = cells;
    [host.layer addSublayer:emitter];
    [self after:duration do:^{ emitter.birthRate = 0; }];
    [self after:duration + 5.6 do:^{ [emitter removeFromSuperlayer]; }];
}


- (BRWinGIFRecorder *)winGIF {
    if (!_winGIF) _winGIF = [[BRWinGIFRecorder alloc] initWithHostViewController:self fileBaseName:@"nitro-rally-big-win"];
    return _winGIF;
}

@end
