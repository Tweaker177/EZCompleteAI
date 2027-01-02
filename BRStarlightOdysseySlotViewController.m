// BRStarlightOdysseySlotViewController.m
// EZCompleteUI — Starlight Odyssey
//
// Client half of the `ez-starlight-odyssey-spin` edge function. The server owns
// the reels, every payout, the free-spin award roll, the x2/x3/x5 card pick and
// all EZ Coins; this screen renders what it is told and stages the drama:
//   - reels blur while the request is in flight, then land left to right
//   - each warp star that lands rings the same bell one pentatonic step higher
//   - from the second hat a drum roll builds, and the remaining reels slow down
//   - five hats fire an alarm with ringing bells, confetti and a shaking cabinet
//   - 3+ hats open a three-card pick; the server decides what each card hides
//   - free spins then play themselves with every win multiplied
// All art and sound are generated in code (BRStarlightOdysseyArt / Audio),
// except the supplied shuttle-launch recording on the bonus trigger,
// the supplied rocket-launch recording on a rocket payline win, the
// supplied moon recordings on a moon line (short for three or four
// across, long for five) and the supplied satellite radio recording
// on a satellite payline win. All of them can play over each other.

#import <UIKit/UIKit.h>
#import "BRStarlightOdysseySlotViewController.h"
#import "BRSlotChatBar.h"
#import "BRSlotLeverView.h"
#import "BRSlotVolumeControlsView.h"
#import "BRWinGIFRecorder.h"
#import "BRStarlightOdysseyEngine.h"
#import "BRStarlightOdysseyArt.h"
#import "BRStarlightOdysseyAudio.h"
#import "EZAuthManager.h"
#import "EZRewardsManager.h"
#import "EZEntitlementManager.h"
#import "EZSupabaseConfig.h"
#import "EZCoinStoreViewController.h"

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


#define SOLoc(key, en) NSLocalizedStringWithDefaultValue(key, nil, NSBundle.mainBundle, en, nil)

static NSString *const kSOMutedKey = @"BRStarlightOdysseyMuted";
static NSString *const kSOLinesKey = @"BRStarlightOdysseyLines";
static NSString *const kSOBetKey = @"BRStarlightOdysseyBetIndex";
static NSString *const kSOVIPBetKey = @"BRStarlightOdysseyVIPBetIndex";
static const NSInteger kSOLoopPeriod = 8;        // cells in the seamless blur loop
static const CGFloat kSOLoopSpeed = 22.0;        // cells per second while blurring

static NSArray<NSNumber *> *SOBets(void) { return @[@1, @2, @5, @10]; }
static NSArray<NSNumber *> *SOVIPBets(void) { return @[@1, @2, @5, @10, @25, @50]; }
static NSArray<NSString *> *SOSymbolNames(void) {
    return @[@"rocket", @"moon", @"satellite", @"helmet", @"planet", @"ufo", @"alien", @"galaxy", @"hat"];
}

static UIColor *SOC(uint32_t hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0 green:((hex >> 8) & 0xFF) / 255.0 blue:(hex & 0xFF) / 255.0 alpha:1];
}
static UIColor *SOGold(void) { return SOC(0xF2C14E); }

static NSString *SONum(NSInteger n) {
    static NSNumberFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ formatter = [NSNumberFormatter new]; formatter.numberStyle = NSNumberFormatterDecimalStyle; });
    return [formatter stringFromNumber:@(n)] ?: [NSString stringWithFormat:@"%ld", (long)n];
}

/// NSNull-safe JSON readers. The server should always send numbers and
/// strings, but a null or mistyped value must fail closed, never crash on
/// integerValue / boolValue (NSNull answers neither).
static NSInteger SOInteger(id value) { return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0; }
static BOOL SOBool(id value) { return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : NO; }
static NSString *SOString(id value) { return [value isKindOfClass:NSString.class] && ((NSString *)value).length ? value : nil; }

/// Random symbol for the blur. Hats only appear when `allowHat` so a stopped
/// reel never shows a stray hat next to the real result.
static int SOFiller(BOOL allowHat) {
    if (allowHat && arc4random_uniform(EZRewardsManager.shared.luckyCharmActive ? 12 : 18) == 0) return SOSymbolHat;
    return (int)arc4random_uniform(SOSymbolHat);
}

static UIImage *SOParticleImage(BOOL coin) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 2;
    CGSize size = CGSizeMake(18, 18);
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        if (coin) {   // a gold five-point star
            UIBezierPath *path = [UIBezierPath bezierPath];
            for (int i = 0; i < 10; i++) {
                CGFloat r = (i % 2 == 0) ? 8.5 : 3.6, a = (-90 + i * 36) * M_PI / 180.0;
                CGPoint pt = CGPointMake(9 + cos(a) * r, 9.5 + sin(a) * r);
                if (i == 0) [path moveToPoint:pt]; else [path addLineToPoint:pt];
            }
            [path closePath];
            [SOGold() setFill]; [path fill];
            [SOC(0x9A6A08) setStroke]; path.lineWidth = 1; [path stroke];
        } else {      // a cyan crystal diamond
            UIBezierPath *path = [UIBezierPath bezierPath];
            [path moveToPoint:CGPointMake(9, 1)]; [path addLineToPoint:CGPointMake(15, 9)];
            [path addLineToPoint:CGPointMake(9, 17)]; [path addLineToPoint:CGPointMake(3, 9)]; [path closePath];
            [SOC(0x4AD8FF) setFill]; [path fill];
            [SOC(0xE6FBFF) setStroke]; path.lineWidth = 1.2; [path stroke];
        }
    }];
}

/// Soft round particle for the rocket exhaust: white core fading to clear
/// at the edge, tinted per emitter cell (fire orange/yellow, smoke grey).
static UIImage *SOSoftDiscImage(void) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 2;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(40, 40) format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGFloat components[] = {1, 1, 1, 1, 1, 1, 1, .55, 1, 1, 1, 0};
        CGFloat locations[] = {0, .45, 1};
        CGGradientRef gradient = CGGradientCreateWithColorComponents(space, components, locations, 3);
        CGContextDrawRadialGradient(c, gradient, CGPointMake(20, 20), 0, CGPointMake(20, 20), 20, 0);
        CGGradientRelease(gradient);
        CGColorSpaceRelease(space);
    }];
}

/// Layered exhaust flame hanging below a launching rocket: red-orange
/// outer tongue, orange, yellow, then a near-white core at the nozzle.
/// Drawn pointing down, wide at the top, tapering to a point.
static UIImage *SOExhaustFlameImage(void) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 2;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(60, 96) format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        // Glow around the nozzle.
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGFloat glow[] = {1, .55, .12, .55, 1, .35, .05, 0};
        CGFloat glowLocations[] = {0, 1};
        CGGradientRef gradient = CGGradientCreateWithColorComponents(space, glow, glowLocations, 2);
        CGContextDrawRadialGradient(c, gradient, CGPointMake(30, 14), 0, CGPointMake(30, 14), 30, 0);
        CGGradientRelease(gradient);
        CGColorSpaceRelease(space);
        struct { CGFloat halfWidth, length; uint32_t hex; CGFloat alpha; } tongues[] = {
            {17, 92, 0xFF3D1F, .92}, {13.5, 78, 0xFF7A1A, .95},
            {9.5, 60, 0xFFB02E, 1}, {5.5, 42, 0xFFE98A, 1}, {3, 26, 0xFFFBD0, 1},
        };
        for (NSUInteger i = 0; i < sizeof(tongues) / sizeof(tongues[0]); i++) {
            CGFloat w = tongues[i].halfWidth, len = tongues[i].length;
            UIBezierPath *path = [UIBezierPath bezierPath];
            [path moveToPoint:CGPointMake(30 - w, 4)];
            [path addCurveToPoint:CGPointMake(30, len)
                    controlPoint1:CGPointMake(30 - w, len * .45)
                    controlPoint2:CGPointMake(30 - w * .35, len * .8)];
            [path addCurveToPoint:CGPointMake(30 + w, 4)
                    controlPoint1:CGPointMake(30 + w * .35, len * .8)
                    controlPoint2:CGPointMake(30 + w, len * .45)];
            [path closePath];
            [[SOC(tongues[i].hex) colorWithAlphaComponent:tongues[i].alpha] setFill];
            [path fill];
        }
    }];
}

#pragma mark - Gradient view

@interface SOGradientView : UIView
@property (nonatomic, readonly) CAGradientLayer *gradientLayer;
@end
@implementation SOGradientView
+ (Class)layerClass { return [CAGradientLayer class]; }
- (CAGradientLayer *)gradientLayer { return (CAGradientLayer *)self.layer; }
@end

#pragma mark - Pay table sheet

@interface SOPaytableViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, assign) BOOL vipMode;   // VIP odds line goes here, not on the machine
@end

@implementation SOPaytableViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = SOC(0x0A0A26);
    UISheetPresentationController *sheet = self.sheetPresentationController;
    if (sheet) {
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = SOLoc(@"BRSlot.SO.Pays.Title", NSLocalizedString(@"BRStarlightOdysseySlot.StarlightOdysseyPays", nil));
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightHeavy];
    title.textColor = SOGold();
    title.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:title];

    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    self.table.backgroundColor = UIColor.clearColor;
    self.table.separatorColor = [SOGold() colorWithAlphaComponent:.25];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.allowsSelection = NO;
    self.table.rowHeight = 62;
    UILabel *footer = [UILabel new];
    footer.numberOfLines = 0;
    footer.textColor = [UIColor colorWithWhite:1 alpha:.82];
    footer.font = [UIFont systemFontOfSize:13];
    footer.text = SOLoc(@"BRSlot.SO.Pays.Rules",
        @"HOW TO PLAY\n\n• 25 paylines. Matching symbols pay left to right from reel 1: 3, 4 or 5 in a row. Prizes multiply your bet per line.\n• Warp Stars are scatters and pay anywhere. A spin never shows more than five.\n• 3 stars = 5–8 free spins, 4 stars = 14–16, 5 stars = 25–30.\n• Before free spins begin, pick one of three face-down warp cards. It hides ×2, ×3 or ×5, and that multiplies every line win in the bonus.\n• Stars during free spins add more spins (up to 100 banked).\n• Free spins cost nothing. Spins and payouts are decided on the server.");
    if (self.vipMode) footer.text = [footer.text stringByAppendingString:SOLoc(@"BRSlot.SO.Pays.VIP",
        @"\n• VIP — bets to 50 a line, richer line pays, and a max bet of 1,250 coins.")];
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

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return SOSymbolCount; }

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"pay"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"pay"];
    SOSymbol symbol = (SOSymbol)(SOSymbolCount - 1 - path.row);   // hat first, then dragon down to lantern
    cell.backgroundColor = UIColor.clearColor;
    cell.imageView.image = [BRStarlightOdysseyArt imageForSymbol:symbol size:CGSizeMake(46, 46)];
    cell.textLabel.textColor = SOGold();
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    cell.detailTextLabel.textColor = [UIColor colorWithWhite:1 alpha:.85];
    cell.detailTextLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    cell.detailTextLabel.numberOfLines = 2;
    cell.textLabel.text = [BRStarlightOdysseyArt nameForSymbol:symbol];
    if (symbol == SOSymbolHat) {
        cell.detailTextLabel.text = SOLoc(@"BRSlot.SO.Pays.Hat", NSLocalizedString(@"BRStarlightOdysseySlot.Scatter358FreeSpins", nil));
    } else {
        cell.detailTextLabel.text = [NSString stringWithFormat:SOLoc(@"BRSlot.SO.Pays.Row", NSLocalizedString(@"BRStarlightOdysseySlot.3Ld4Ld5Ld", nil)),
                                     (long)SOPayoutUnits(symbol, 3), (long)SOPayoutUnits(symbol, 4), (long)SOPayoutUnits(symbol, 5)];
    }
    return cell;
}

@end

#pragma mark - Main screen

@interface BRStarlightOdysseySlotViewController () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) BRWinGIFRecorder *winGIF;
@property (nonatomic, strong) BRStarlightOdysseyAudio *audio;
@property (nonatomic, strong) BRSlotChatBar *chatBar;
@property (nonatomic, strong) SOGradientView *background;
@property (nonatomic, strong) SOGradientView *skyView;          // night-sky band behind the header
@property (nonatomic, strong) NSMutableArray<UIImageView *> *twinkleStars;
@property (nonatomic, strong) UIView *shootingStar;            // streak + head dot, animated diagonally
@property (nonatomic, strong) UIImageView *rocketView;           // reel rocket, flown across the sky now and then
@property (nonatomic, assign) BOOL skyAnimationsActive;
@property (nonatomic, strong) UIView *backdropView;   // animated space backdrop behind everything
@property (nonatomic, assign) BOOL backdropAnimating;
@property (nonatomic, assign) CGFloat skyWidth;
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIView *contentView;
@property (nonatomic, strong) UILabel *titleLabel, *subtitleLabel;
@property (nonatomic, strong) UIImageView *crownView;
@property (nonatomic, strong) NSArray<UIView *> *titleWings;
@property (nonatomic, strong) NSAttributedString *portraitTitleText;
@property (nonatomic, strong) UIStackView *infoStack, *controlsStack;
@property (nonatomic, strong) UIStackView *winBlock;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *portraitConstraints, *landscapeConstraints, *landscapeWinConstraints;
@property (nonatomic, strong) NSLayoutConstraint *landscapeMachineWidth;
@property (nonatomic, assign) BOOL landscapeLayoutActive;
@property (nonatomic, strong) UILabel *balanceLabel, *winLabel, *bannerLabel, *messageLabel;
@property (nonatomic, strong) UIView *machine;
@property (nonatomic, strong) NSMutableArray<UIView *> *reelViews;
@property (nonatomic, strong) NSMutableArray<UIView *> *strips;
@property (nonatomic, strong) NSMutableArray<NSMutableArray<UIImageView *> *> *stripCells;
@property (nonatomic, strong) NSMutableArray<NSMutableArray<UIView *> *> *highlights;
@property (nonatomic, strong) UIButton *oddsButton, *soundButton, *betButton, *maxButton, *spinButton;
@property (nonatomic, strong) UIView *volumeBackdrop;
@property (nonatomic, strong) BRSlotVolumeControlsView *volumePanel;
@property (nonatomic, strong) BRSlotLeverView *leverView;
@property (nonatomic, strong) CAGradientLayer *spinMidShadow;
@property (nonatomic, strong) UIView *celebrationOverlay, *summaryOverlay, *pickOverlay;
@property (nonatomic, strong) UIView *rocketLaunchOverlay;      // winning rockets in flight, above the board
@property (nonatomic, strong) NSMutableArray<UIImageView *> *rocketLaunchHiddenCells;
@property (nonatomic, strong) UIView *scatterFlightOverlay;     // bonus Warp Stars celebrating above the board
@property (nonatomic, strong) NSMutableArray<UIImageView *> *scatterFlightHiddenCells;
@property (nonatomic, strong) NSDictionary *result;
// Card pick
@property (nonatomic, strong) NSMutableArray<UIView *> *pickCards;      // by identity 0...2
@property (nonatomic, strong) NSMutableArray<UIView *> *pickCardBacks;   // parallel to pickCards
@property (nonatomic, strong) NSMutableArray<UIView *> *pickCardFronts;  // parallel to pickCards
@property (nonatomic, strong) NSMutableArray<UILabel *> *pickCardValues; // parallel to pickCards
@property (nonatomic, strong) NSMutableArray<UIView *> *pickSlots;      // card in each slot, left to right
@property (nonatomic, strong) UILabel *pickTitle, *pickSubtitle, *pickPrompt;
@end

@implementation BRStarlightOdysseySlotViewController {
    int _grid[SO_REELS][SO_ROWS];       // the result being revealed
    int _board[SO_REELS][SO_ROWS];      // what the reels currently show
    int _hatsOnReel[SO_REELS];
    int _hatTotal;
    CGPoint _slotCenters[3];
    NSInteger _lines, _betIndex;
    NSInteger _balance;                 // what the label shows
    NSInteger _freeRemaining, _bonusMult, _bonusTotal, _bonusLines, _bonusBet, _lastAwarded, _spinWager;
    BOOL _pickPending, _bonusMode, _busy, _spinFree, _leaving, _pickEnabled, _pickInFlight, _stripsBuilt, _reelsMoving, _statusLoaded, _spinQueued, _statusDropped, _balanceResyncNeeded, _autoSpin, _spinHoldConsumed;
    NSUInteger _epoch;
    NSTimeInterval _celebrationEnd;
    NSUInteger _winGen;
    BOOL _spinSettled, _slamRespin, _slamHold;   // tap SPIN mid-reveal: settle, hold result 1s, respin
    NSInteger _spinsToBust;           // balance / wager at sit-down; recheck only near 1
    NSInteger _winFromBalance;   // balance before the settled win, for the count-up
    BOOL _winFromSet;
    CGFloat _cellSize;
    NSUInteger _rocketLaunchGen;
    CGSize _rocketLaunchViewSize;
    NSUInteger _scatterFlightGen;
    CGSize _scatterFlightViewSize;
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
    _lines = SO_MAX_LINES; // lines fixed at max; no lines picker
    _betIndex = [[defaults objectForKey:[self betDefaultsKey]] isKindOfClass:NSNumber.class] ? MAX(0, MIN((NSInteger)[self activeBets].count - 1, [defaults integerForKey:[self betDefaultsKey]])) : 0;
    _bonusLines = _lines;
    _bonusBet = [self activeBets][_betIndex].integerValue;
    self.reelViews = [NSMutableArray array];
    self.strips = [NSMutableArray array];
    self.stripCells = [NSMutableArray array];
    self.highlights = [NSMutableArray array];
    for (int r = 0; r < SO_REELS; r++) for (int row = 0; row < SO_ROWS; row++) _board[r][row] = SOFiller(NO);

    [self buildUI];
    self.audio = [BRStarlightOdysseyAudio new];
    self.audio.muted = [defaults boolForKey:kSOMutedKey];
    self.audio.musicVolume = [BRSlotVolumeControlsView musicVolumeForMachineID:@"starlight" defaultVolume:0.80f];
    self.audio.effectsVolume = [BRSlotVolumeControlsView effectsVolumeForMachineID:@"starlight" defaultVolume:0.65f];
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

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.background.frame = self.view.bounds;
    self.spinMidShadow.frame = self.spinButton.bounds;
    // SPIN is a circle between the bet and max-bet controls; its radius
    // tracks the square frame (68pt portrait, 72pt landscape).
    self.spinButton.layer.cornerRadius = MIN(CGRectGetWidth(self.spinButton.bounds),
                                             CGRectGetHeight(self.spinButton.bounds)) / 2;
    self.spinMidShadow.cornerRadius = self.spinButton.layer.cornerRadius;
    CGFloat width = self.skyView.bounds.size.width;
    if (width > 10 && fabs(width - self.skyWidth) > 1) {
        self.skyWidth = width;
        [self positionTwinkleStars];
    }
    BOOL landscape = self.view.bounds.size.width > self.view.bounds.size.height;
    if (landscape != self.landscapeLayoutActive && self.portraitConstraints && self.landscapeConstraints) {
        self.landscapeLayoutActive = landscape;
        if (landscape) {
            [NSLayoutConstraint deactivateConstraints:self.portraitConstraints];
            // WIN moves to the left rail under the message so the
            // balance gets the full right rail above the controls.
            [self.infoStack removeArrangedSubview:self.winBlock];
            [self.contentView addSubview:self.winBlock];
            [NSLayoutConstraint activateConstraints:self.landscapeConstraints];
            [NSLayoutConstraint activateConstraints:self.landscapeWinConstraints];
            self.scroll.contentOffset = CGPointZero;
        } else {
            [NSLayoutConstraint deactivateConstraints:self.landscapeWinConstraints];
            [NSLayoutConstraint deactivateConstraints:self.landscapeConstraints];
            [self.winBlock removeFromSuperview];
            [self.infoStack addArrangedSubview:self.winBlock];
            [NSLayoutConstraint activateConstraints:self.portraitConstraints];
        }
        self.scroll.scrollEnabled = !landscape;
        self.controlsStack.axis = landscape ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
        // Portrait the row fills its height; landscape the square SPIN
        // centres in the rail between the full-width bet/max controls.
        self.controlsStack.alignment = landscape ? UIStackViewAlignmentCenter : UIStackViewAlignmentFill;
        self.infoStack.axis = landscape ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
        self.infoStack.spacing = landscape ? 6 : 0;
        // Landscape leaves the balance alone in infoStack (WIN is in the
        // left rail), so Fill; portrait FillEqually splits balance/win.
        self.infoStack.distribution = landscape ? UIStackViewDistributionFill : UIStackViewDistributionFillEqually;
        // Landscape title wraps in the rail at a rail-sized font instead
        // of scaling a wide label: the old 256pt bounds truncated long
        // VIP titles ("STARLIGHT V...") before the scale ever applied.
        // VIP wraps to its own line; portrait restores the stored text.
        self.titleLabel.transform = CGAffineTransformIdentity;
        self.titleLabel.numberOfLines = landscape ? 0 : 1;
        self.titleLabel.lineBreakMode = landscape ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
        self.titleLabel.adjustsFontSizeToFitWidth = !landscape && [self.portraitTitleText.string containsString:@"VIP"];
        if (landscape && self.portraitTitleText) {
            NSMutableAttributedString *railTitle = [self.portraitTitleText mutableCopy];
            [railTitle.mutableString replaceOccurrencesOfString:@" VIP" withString:@"\nVIP" options:0 range:NSMakeRange(0, railTitle.length)];
            // Collect first, then apply: mutating the attributed
            // string inside its own enumeration is not safe.
            NSMutableArray<NSDictionary *> *railRuns = [NSMutableArray array];
            [railTitle enumerateAttributesInRange:NSMakeRange(0, railTitle.length) options:0 usingBlock:^(NSDictionary *attrs, NSRange range, BOOL *stop) {
                NSMutableDictionary *run = [@{ @"range": [NSValue valueWithRange:range] } mutableCopy];
                UIFont *font = attrs[NSFontAttributeName];
                if (font) run[NSFontAttributeName] = [font fontWithSize:font.pointSize * .58];
                NSNumber *kern = attrs[NSKernAttributeName];
                if (kern) run[NSKernAttributeName] = @(kern.doubleValue * .58);
                [railRuns addObject:run];
            }];
            for (NSDictionary *run in railRuns) {
                NSRange range = [run[@"range"] rangeValue];
                if (run[NSFontAttributeName]) [railTitle addAttribute:NSFontAttributeName value:run[NSFontAttributeName] range:range];
                if (run[NSKernAttributeName]) [railTitle addAttribute:NSKernAttributeName value:run[NSKernAttributeName] range:range];
            }
            self.titleLabel.attributedText = railTitle;
        } else if (self.portraitTitleText) {
            self.titleLabel.attributedText = self.portraitTitleText;
        }
        // No scale squeeze on the subtitle: it wraps to a second line at
        // full size in the landscape rail instead.
        self.subtitleLabel.transform = CGAffineTransformIdentity;
        self.subtitleLabel.numberOfLines = landscape ? 2 : 1;
        self.subtitleLabel.lineBreakMode = landscape ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
        for (UIView *wing in self.titleWings) wing.hidden = landscape;
        self.bannerLabel.numberOfLines = landscape ? 0 : 2;
        self.bannerLabel.adjustsFontSizeToFitWidth = !landscape;
        self.bannerLabel.lineBreakMode = landscape ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
        self.messageLabel.numberOfLines = landscape ? 3 : 2;
        self.messageLabel.lineBreakMode = landscape ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
        // Balance/win get the full rail width and wrap at full size rather
        // than shrinking to fit one line.
        self.balanceLabel.numberOfLines = landscape ? 2 : 1;
        self.balanceLabel.adjustsFontSizeToFitWidth = !landscape;
        self.balanceLabel.lineBreakMode = landscape ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
        self.winLabel.textAlignment = landscape ? NSTextAlignmentLeft : NSTextAlignmentRight;
        UILabel *winCaption = (UILabel *)self.winBlock.arrangedSubviews.firstObject;
        if ([winCaption isKindOfClass:[UILabel class]]) winCaption.textAlignment = self.winLabel.textAlignment;
        self.winLabel.numberOfLines = landscape ? 2 : 1;
        self.winLabel.adjustsFontSizeToFitWidth = !landscape;
        self.winLabel.lineBreakMode = landscape ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
        // Disabled titles stay readable in landscape; the dimmed button
        // (see updateControls) is what reads as disabled, not washed text.
        for (UIButton *button in @[self.betButton, self.maxButton, self.spinButton]) {
            [button setTitleColor:[UIColor colorWithWhite:1 alpha:landscape ? .85 : .4] forState:UIControlStateDisabled];
        }
        [self updateControls];
        self.bannerLabel.font = [UIFont systemFontOfSize:landscape ? 11 : 12 weight:UIFontWeightHeavy];
        self.messageLabel.font = [UIFont systemFontOfSize:landscape ? 12 : 14 weight:UIFontWeightSemibold];
        self.balanceLabel.font = [UIFont monospacedDigitSystemFontOfSize:landscape ? 17 : 19 weight:UIFontWeightHeavy];
        self.winLabel.font = [UIFont monospacedDigitSystemFontOfSize:landscape ? 17 : 19 weight:UIFontWeightHeavy];
    }
    if (landscape && self.landscapeMachineWidth) {
        CGRect safeFrame = self.view.safeAreaLayoutGuide.layoutFrame;
        CGFloat machineWidth = MAX(180, MIN(safeFrame.size.width - 372, (safeFrame.size.height - 56) * 5 / 3)); // narrower: 66pt lever gutter outside the cabinet's right edge, clear of the right rail
        if (fabs(self.landscapeMachineWidth.constant - machineWidth) > 0.5) self.landscapeMachineWidth.constant = machineWidth;
    }
    // A rotation/resize mid-flight leaves the flying rockets over the
    // wrong cells; land them instantly and show the board as it is.
    if (self.rocketLaunchOverlay && !CGSizeEqualToSize(self.view.bounds.size, _rocketLaunchViewSize)) {
        [self cancelRocketLaunchAnimated:NO];
    }
    if (self.scatterFlightOverlay && !CGSizeEqualToSize(self.view.bounds.size, _scatterFlightViewSize)) {
        [self cancelScatterFlightAnimated:NO];
    }
    [self layoutReelsIfNeeded];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    _leaving = NO;
    [self.audio startThemeBonus:_bonusMode];
    [self refreshState];
    if (!self.chatBar) { self.chatBar = [[BRSlotChatBar alloc] initWithRoomID:@"starlight-odyssey"]; self.chatBar.hostViewController = self; [self.chatBar attachToView:self.view]; }
    [self.chatBar start];
    [self startSkyAnimations];
}

#pragma mark Animated space backdrop

// Deep-purple space behind the whole machine, like the supplied
// reference: drifting nebula glow, the real ringed-planet and galaxy
// art turning slowly, tower silhouettes in the bottom corners, a
// rocket drifting past, and a capped field of twinkling stars. All
// Core Animation on pre-rendered views — nothing decodes or draws per
// frame — and it pauses when the screen leaves or the app backgrounds
// (stopSkyAnimations) and stays still under Reduce Motion. It sits
// behind the scroll view, so the reels and controls stay readable.
- (void)buildAnimatedBackdrop {
    UIView *backdrop = [[UIView alloc] initWithFrame:self.view.bounds];
    backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    backdrop.userInteractionEnabled = NO;
    backdrop.clipsToBounds = YES;
    [self.view insertSubview:backdrop aboveSubview:self.background];
    self.backdropView = backdrop;
    CGFloat w = MAX(320, self.view.bounds.size.width);
    CGFloat h = MAX(568, self.view.bounds.size.height);

    // Nebula glow: two big soft radial washes drifting against each other.
    NSArray<UIColor *> *nebulaColors = @[SOC(0x7A2BD8), SOC(0x2440C8)];
    for (NSUInteger i = 0; i < 2; i++) {
        SOGradientView *nebula = [[SOGradientView alloc] initWithFrame:CGRectMake(i == 0 ? -140 : w - 240, i == 0 ? h * 0.08 : h * 0.45, 420, 420)];
        nebula.gradientLayer.type = kCAGradientLayerRadial;
        nebula.gradientLayer.colors = @[(id)[nebulaColors[i] colorWithAlphaComponent:.38].CGColor,
                                        (id)[nebulaColors[i] colorWithAlphaComponent:0].CGColor];
        nebula.gradientLayer.locations = @[@0, @1];
        nebula.gradientLayer.startPoint = CGPointMake(.5, .5);
        nebula.gradientLayer.endPoint = CGPointMake(1, 1);
        nebula.tag = 100 + (NSInteger)i;
        [backdrop addSubview:nebula];
    }
    // Ringed planet and galaxy, the machine's own art, turning slowly.
    // Cutouts, not tiles: the bodies carry a feathered glow and no
    // square edge, and they sit clear of the balance/WIN row.
    struct { SOSymbol symbol; CGRect frame; CGFloat alpha; NSInteger tag; } bodies[] = {
        {SOSymbolPlanet, CGRectMake(w - 104, h * 0.56, 140, 140), .8, 110},
        {SOSymbolGalaxy, CGRectMake(-30, 44, 128, 128), .7, 111},
        {SOSymbolUfo, CGRectMake(-30, h * 0.74, 104, 104), .5, 112},
    };
    for (NSUInteger i = 0; i < sizeof(bodies) / sizeof(bodies[0]); i++) {
        UIImage *art = [BRStarlightOdysseyArt backdropCutoutImageForSymbol:bodies[i].symbol]
            ?: [BRStarlightOdysseyArt imageForSymbol:bodies[i].symbol size:bodies[i].frame.size];
        UIImageView *body = [[UIImageView alloc] initWithImage:art];
        body.contentMode = UIViewContentModeScaleAspectFit;
        body.frame = bodies[i].frame;
        body.alpha = bodies[i].alpha;
        body.tag = bodies[i].tag;
        body.autoresizingMask = i == 0 ? UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin
                                       : UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
        [backdrop addSubview:body];
    }
    // Tower silhouettes in the bottom corners.
    for (NSInteger side = 0; side < 2; side++) {
        CAShapeLayer *towers = [CAShapeLayer layer];
        UIBezierPath *path = [UIBezierPath bezierPath];
        CGFloat base = h;
        CGFloat x = side == 0 ? -6 : w + 6;
        CGFloat dir = side == 0 ? 1 : -1;
        [path moveToPoint:CGPointMake(x, base)];
        CGFloat heights[] = {120, 190, 150, 230, 165};
        CGFloat widths[] = {26, 18, 30, 16, 24};
        for (NSUInteger i = 0; i < 5; i++) {
            CGFloat top = base - heights[i];
            [path addLineToPoint:CGPointMake(x, top + 14)];
            [path addLineToPoint:CGPointMake(x + dir * widths[i] / 2, top)];       // spire
            [path addLineToPoint:CGPointMake(x + dir * widths[i], top + 14)];
            [path addLineToPoint:CGPointMake(x + dir * widths[i], base)];
            x += dir * (widths[i] + 5);
        }
        [path closePath];
        towers.path = path.CGPath;
        towers.fillColor = [SOC(0x0A0620) colorWithAlphaComponent:.88].CGColor;
        towers.strokeColor = [SOGold() colorWithAlphaComponent:.28].CGColor;
        towers.lineWidth = 1;
        [backdrop.layer addSublayer:towers];
    }
    // A rocket drifting low across the backdrop.
    UIImageView *rocket = [[UIImageView alloc] initWithImage:[BRStarlightOdysseyArt rocketCutoutImage]
        ?: [BRStarlightOdysseyArt imageForSymbol:SOSymbolRocket size:CGSizeMake(72, 72)]];
    rocket.frame = CGRectMake(-30, h - 210, 72, 72);
    rocket.alpha = .85;
    rocket.tag = 120;
    rocket.transform = CGAffineTransformMakeRotation(0.7);
    [backdrop addSubview:rocket];
    // Twinkling star field, capped so it stays battery-sane.
    NSUInteger starCount = MIN(64, (NSUInteger)(w / 7));
    for (NSUInteger i = 0; i < starCount; i++) {
        CGFloat size = 1.5 + (i % 4);
        UIView *star = [[UIView alloc] initWithFrame:CGRectMake((i * 67) % (NSUInteger)w, (i * 113) % (NSUInteger)h, size, size)];
        star.backgroundColor = i % 5 == 0 ? SOGold() : UIColor.whiteColor;
        star.layer.cornerRadius = size / 2;
        star.alpha = .5;
        star.tag = 200 + (NSInteger)i;
        [backdrop addSubview:star];
    }
}

- (void)startBackdropAnimations {
    if (self.backdropAnimating || !self.backdropView) return;
    if (UIAccessibilityIsReduceMotionEnabled()) return;   // still backdrop, no motion
    self.backdropAnimating = YES;
    for (UIView *view in self.backdropView.subviews) {
        if (view.tag == 100 || view.tag == 101) {
            CABasicAnimation *drift = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
            drift.fromValue = @-26; drift.toValue = @26;
            drift.duration = view.tag == 100 ? 17 : 21;
            drift.autoreverses = YES; drift.repeatCount = HUGE_VALF;
            drift.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [view.layer addAnimation:drift forKey:@"soNebulaDrift"];
        } else if (view.tag >= 110 && view.tag <= 112) {
            CABasicAnimation *turn = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
            turn.fromValue = @-0.05; turn.toValue = @0.05;
            turn.duration = 13 + (view.tag - 110) * 3;
            turn.autoreverses = YES; turn.repeatCount = HUGE_VALF;
            turn.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [view.layer addAnimation:turn forKey:@"soBodyTurn"];
            CABasicAnimation *bob = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
            bob.fromValue = @-7; bob.toValue = @7;
            bob.duration = 9 + (view.tag - 110) * 2;
            bob.autoreverses = YES; bob.repeatCount = HUGE_VALF;
            bob.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [view.layer addAnimation:bob forKey:@"soBodyBob"];
        } else if (view.tag == 120) {
            // Rockets do not fly in reverse: drift right nose-first,
            // bank through a smooth turn at the right edge, travel back
            // left nose-first, and turn again at the left edge. The path
            // rises and falls through one gentle wave per crossing
            // (y = -amp * sin(2pi*u)) instead of running flat, and the
            // nose follows the path slope: heading is the flat heading
            // (the art's nose sits 38 degrees right of up, so +0.7 rad
            // points it right, -2.02 rad is the mirror) plus
            // atan(dy/dx), so it climbs nose-up and dives nose-down.
            // Sampled every 2s with the easing baked into the samples;
            // turns rotate through nose-up like a banking turn.
            CGFloat travel = MAX(0, self.backdropView.bounds.size.width - 86);
            CGFloat amp = MIN(44, MAX(24, travel * 0.09));
            NSMutableArray *xs = [NSMutableArray array], *ys = [NSMutableArray array];
            NSMutableArray *heads = [NSMutableArray array], *times = [NSMutableArray array];
            for (NSInteger step = 0; step <= 28; step++) {
                CGFloat t = step * 2.0, u, heading;
                if (t < 24) {           // rightward crossing
                    CGFloat q = t / 24.0;
                    u = q * q * (3 - 2 * q);
                    CGFloat slope = travel > 0 ? -(2 * M_PI * amp / travel) * cos(2 * M_PI * u) : 0;
                    heading = 0.7 + atan(slope);
                } else if (t < 28) {    // bank at the right edge
                    CGFloat q = (t - 24) / 4.0;
                    u = 1;
                    CGFloat slope = travel > 0 ? -(2 * M_PI * amp / travel) : 0;
                    heading = (0.7 + atan(slope)) + (-2.72) * (q * q * (3 - 2 * q));
                } else if (t < 52) {    // leftward crossing
                    CGFloat q = (t - 28) / 24.0;
                    u = 1 - q * q * (3 - 2 * q);
                    CGFloat slope = travel > 0 ? -(2 * M_PI * amp / travel) * cos(2 * M_PI * u) : 0;
                    heading = -2.02 + atan(slope);
                } else {                // bank at the left edge
                    CGFloat q = (t - 52) / 4.0;
                    u = 0;
                    CGFloat slope = travel > 0 ? -(2 * M_PI * amp / travel) : 0;
                    heading = (-2.02 + atan(slope)) + 2.72 * (q * q * (3 - 2 * q));
                }
                [xs addObject:@(travel * u)];
                [ys addObject:@(-amp * sin(2 * M_PI * u))];
                [heads addObject:@(heading)];
                [times addObject:@(t / 56.0)];
            }
            CAMediaTimingFunction *linear = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
            NSMutableArray *timings = [NSMutableArray array];
            for (NSUInteger i = 0; i + 1 < times.count; i++) [timings addObject:linear];
            CAKeyframeAnimation *drift = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
            drift.values = xs; drift.keyTimes = times;
            drift.duration = 56; drift.repeatCount = HUGE_VALF;
            drift.timingFunctions = timings;
            [view.layer addAnimation:drift forKey:@"soRocketDrift"];
            CAKeyframeAnimation *rise = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.y"];
            rise.values = ys; rise.keyTimes = times;
            rise.duration = 56; rise.repeatCount = HUGE_VALF;
            rise.timingFunctions = timings;
            [view.layer addAnimation:rise forKey:@"soRocketRise"];
            CAKeyframeAnimation *turn = [CAKeyframeAnimation animationWithKeyPath:@"transform.rotation.z"];
            turn.values = heads; turn.keyTimes = times;
            turn.duration = 56; turn.repeatCount = HUGE_VALF;
            turn.timingFunctions = timings;
            [view.layer addAnimation:turn forKey:@"soRocketTurn"];
        } else if (view.tag >= 200) {
            CABasicAnimation *twinkle = [CABasicAnimation animationWithKeyPath:@"opacity"];
            twinkle.fromValue = @0.15; twinkle.toValue = @0.95;
            twinkle.duration = 0.9 + (view.tag % 7) * 0.35;
            twinkle.beginTime = CACurrentMediaTime() + (view.tag % 11) * 0.19;
            twinkle.autoreverses = YES; twinkle.repeatCount = HUGE_VALF;
            [view.layer addAnimation:twinkle forKey:@"soBackdropTwinkle"];
        }
    }
}

- (void)stopBackdropAnimations {
    self.backdropAnimating = NO;
    for (UIView *view in self.backdropView.subviews) [view.layer removeAllAnimations];
}

// Stars twinkle constantly; a shooting star crosses every few seconds.
// Reduce Motion leaves the stars up but still - the sky stays a sky.
- (void)startSkyAnimations {
    [self startBackdropAnimations];
    if (self.skyAnimationsActive) return;
    [self positionTwinkleStars];
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    self.skyAnimationsActive = YES;
    for (NSUInteger i = 0; i < self.twinkleStars.count; i++) {
        UIImageView *star = self.twinkleStars[i];
        CABasicAnimation *twinkle = [CABasicAnimation animationWithKeyPath:@"opacity"];
        twinkle.fromValue = @0.15;
        twinkle.toValue = @1;
        twinkle.duration = 0.7 + (i % 5) * 0.3;
        twinkle.autoreverses = YES;
        twinkle.repeatCount = HUGE_VALF;
        twinkle.beginTime = CACurrentMediaTime() + i * 0.23;
        [star.layer addAnimation:twinkle forKey:@"soTwinkle"];
    }
    [self scheduleShootingStarAfter:4];
    [self scheduleRocketAfter:9];
}

- (void)stopSkyAnimations {
    [self stopBackdropAnimations];
    self.skyAnimationsActive = NO;
    for (UIImageView *star in self.twinkleStars) {
        [star.layer removeAnimationForKey:@"soTwinkle"];
        star.alpha = .85;
    }
    [self.shootingStar.layer removeAllAnimations];
    self.shootingStar.alpha = 0;
    [self.rocketView.layer removeAllAnimations];
    self.rocketView.alpha = 0;
}

- (void)reduceMotionChanged {
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [self stopSkyAnimations];
        [self cancelRocketLaunchAnimated:NO];
        [self cancelScatterFlightAnimated:NO];
    }
}

- (void)positionTwinkleStars {
    static const struct { CGFloat x, y, size; } kStars[] = {
        {0.06, 0.10, 7}, {0.16, 0.22, 5}, {0.28, 0.08, 6}, {0.38, 0.30, 5},
        {0.50, 0.12, 7}, {0.62, 0.24, 5}, {0.74, 0.08, 6}, {0.86, 0.20, 5},
        {0.94, 0.12, 7}, {0.10, 0.45, 5}, {0.22, 0.62, 6}, {0.36, 0.50, 5},
        {0.52, 0.68, 6}, {0.66, 0.52, 5}, {0.80, 0.66, 7}, {0.92, 0.48, 5},
    };
    CGSize size = self.skyView.bounds.size;
    if (size.width < 10) return;
    for (NSUInteger i = 0; i < self.twinkleStars.count && i < sizeof(kStars) / sizeof(kStars[0]); i++) {
        UIImageView *star = self.twinkleStars[i];
        star.frame = CGRectMake(kStars[i].x * size.width - kStars[i].size / 2,
                                kStars[i].y * size.height - kStars[i].size / 2,
                                kStars[i].size, kStars[i].size);
    }
}

- (void)scheduleShootingStarAfter:(NSTimeInterval)delay {
    __weak typeof(self) weakSelf = self;
    [self after:delay do:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.skyAnimationsActive) return;
        [self runShootingStar];
        [self scheduleShootingStarAfter:7 + arc4random_uniform(8)];
    }];
}

- (void)runShootingStar {
    CGSize size = self.skyView.bounds.size;
    if (size.width < 10) return;
    CGFloat startX = size.width * (0.55 + 0.4 * (arc4random_uniform(100) / 100.0));
    CGFloat startY = 8 + arc4random_uniform(40);
    CGPoint start = CGPointMake(startX, startY);
    CGPoint end = CGPointMake(startX - 170, startY + 85);
    self.shootingStar.center = start;
    __weak typeof(self) weakSelf = self;
    [UIView animateKeyframesWithDuration:0.9 delay:0 options:UIViewKeyframeAnimationOptionCalculationModeLinear animations:^{
        __strong typeof(weakSelf) self = weakSelf; if (!self) return;
        [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:0.2 animations:^{ self.shootingStar.alpha = 1; }];
        [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:1 animations:^{ self.shootingStar.center = end; }];
        [UIView addKeyframeWithRelativeStartTime:0.7 relativeDuration:0.3 animations:^{ self.shootingStar.alpha = 0; }];
    } completion:nil];
}

- (void)scheduleRocketAfter:(NSTimeInterval)delay {
    __weak typeof(self) weakSelf = self;
    [self after:delay do:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.skyAnimationsActive) return;
        [self runRocket];
        [self scheduleRocketAfter:16 + arc4random_uniform(13)];
    }];
}

- (void)runRocket {
    CGSize size = self.skyView.bounds.size;
    if (size.width < 10) return;
    CGFloat y = 30 + arc4random_uniform((uint32_t)MAX(1, size.height - 80));
    self.rocketView.center = CGPointMake(-44, y);
    __weak typeof(self) weakSelf = self;
    [UIView animateKeyframesWithDuration:4.5 delay:0 options:UIViewKeyframeAnimationOptionCalculationModeLinear animations:^{
        __strong typeof(weakSelf) self = weakSelf; if (!self) return;
        [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:0.08 animations:^{ self.rocketView.alpha = 1; }];
        [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:1 animations:^{ self.rocketView.center = CGPointMake(size.width + 44, y - 24); }];
        [UIView addKeyframeWithRelativeStartTime:0.88 relativeDuration:0.12 animations:^{ self.rocketView.alpha = 0; }];
    } completion:nil];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController || self.isBeingDismissed) {
        _leaving = YES;
        _autoSpin = NO;
        [_winGIF reset];
        _epoch++;
        [self cancelRocketLaunchAnimated:NO];
        [self cancelScatterFlightAnimated:NO];
        [self stopSkyAnimations];
        [self.audio shutdown];
        [self.chatBar stop];
        [self.machine.layer removeAllAnimations];
        for (UIView *overlay in @[self.celebrationOverlay ?: [NSNull null], self.summaryOverlay ?: [NSNull null], self.pickOverlay ?: [NSNull null]]) {
            if ([overlay isKindOfClass:UIView.class]) [overlay removeFromSuperview];
        }
    }
}

- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
    [BRStarlightOdysseyArt purgeCache];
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
    button.tintColor = SOGold();
    button.backgroundColor = [SOC(0x201F63) colorWithAlphaComponent:.96];
    button.layer.cornerRadius = 9;
    button.layer.borderWidth = 1;
    button.layer.borderColor = [SOGold() colorWithAlphaComponent:.72].CGColor;
    button.contentEdgeInsets = UIEdgeInsetsMake(7, 10, 7, 10);
    [button sizeToFit];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [BRSlotChrome applyToButton:button baseColor:SOC(0x201F63)];
    return button;
}

- (UIButton *)controlButton:(NSString *)title color:(UIColor *)color action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.titleLabel.numberOfLines = 2;
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightHeavy];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:SOGold() forState:UIControlStateNormal];
    [button setTitleColor:[UIColor colorWithWhite:1 alpha:.4] forState:UIControlStateDisabled];
    button.backgroundColor = color;
    button.layer.cornerRadius = 14;
    button.layer.borderWidth = 1.5;
    button.layer.borderColor = [SOGold() colorWithAlphaComponent:.8].CGColor;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [BRSlotChrome applyToButton:button baseColor:color];
    return button;
}

- (UIView *)statBlockCaption:(NSString *)caption value:(UILabel *)value alignment:(NSTextAlignment)alignment {
    UILabel *cap = [UILabel new];
    cap.text = caption;
    cap.font = [UIFont systemFontOfSize:10 weight:UIFontWeightHeavy];
    cap.textColor = [SOGold() colorWithAlphaComponent:.8];
    cap.textAlignment = alignment;
    value.font = [UIFont monospacedDigitSystemFontOfSize:19 weight:UIFontWeightHeavy];
    value.textColor = UIColor.whiteColor;
    value.textAlignment = alignment;
    value.adjustsFontSizeToFitWidth = YES;
    value.minimumScaleFactor = .6;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[cap, value]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 1;
    return stack;
}

- (void)buildUI {
    self.view.backgroundColor = SOC(0x07071C);
    self.background = [[SOGradientView alloc] initWithFrame:self.view.bounds];
    self.background.userInteractionEnabled = NO;
    self.background.gradientLayer.colors = @[(id)SOC(0x2A0A4A).CGColor, (id)SOC(0x07071C).CGColor];
    [self.view insertSubview:self.background atIndex:0];
    [self buildAnimatedBackdrop];

    self.navigationItem.hidesBackButton = YES;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:[self navButton:SOLoc(@"BRSlot.Picker.Back", NSLocalizedString(@"BRStarlightOdysseySlot.Brainrot", nil)) action:@selector(backTapped)]];
    // Odds is a small text button in the bottom-right corner, not a
    // full-size control and not in the nav bar.

    self.scroll = [UIScrollView new];
    // Reserve room for the chat bar pinned over the bottom of this screen,
    // so the last controls (Spin) can always scroll clear of it.
    self.scroll.contentInset = UIEdgeInsetsMake(0, 0, 50, 0); self.scroll.scrollIndicatorInsets = self.scroll.contentInset;
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.alwaysBounceVertical = NO;
    // Deliver touches to the controls (above all the side lever, whose
    // pull is a vertical drag) without the scroll view's touch delay;
    // scrolling still cancels a touch that turns into a scroll.
    self.scroll.delaysContentTouches = NO;
    [self.view addSubview:self.scroll];
    UIView *content = [UIView new];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:content];
    self.contentView = content;

    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.textAlignment = NSTextAlignmentCenter;
    NSMutableAttributedString *titleText = [[NSMutableAttributedString alloc] initWithString:@"STARLIGHT" attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:30 weight:UIFontWeightHeavy],
        NSForegroundColorAttributeName: SOGold(), NSKernAttributeName: @4}];
    if (self.vipMode) {
        // The VIP machine has to read as VIP from the title itself, not
        // just the small banner line: VIP rides beside STARLIGHT at a
        // larger size, same gold, same glow.
        [titleText appendAttributedString:[[NSAttributedString alloc] initWithString:@" VIP" attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:44 weight:UIFontWeightHeavy],
            NSForegroundColorAttributeName: SOGold(), NSKernAttributeName: @4}]];
        title.adjustsFontSizeToFitWidth = YES;
        title.minimumScaleFactor = .8;
    }
    title.attributedText = titleText;
    title.layer.shadowColor = SOC(0x6C7BFF).CGColor;
    title.layer.shadowOpacity = .7; title.layer.shadowRadius = 10; title.layer.shadowOffset = CGSizeZero;
    UILabel *subtitle = [UILabel new];
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    subtitle.textAlignment = NSTextAlignmentCenter;
    subtitle.attributedText = [[NSAttributedString alloc] initWithString:@"O D Y S S E Y" attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightHeavy],
        NSForegroundColorAttributeName: [UIColor colorWithRed:1 green:.96 blue:.86 alpha:.85], NSKernAttributeName: @4}];

    self.balanceLabel = [UILabel new];
    self.winLabel = [UILabel new];
    UIView *balanceBlock = [self statBlockCaption:SOLoc(@"BRSlot.SO.Balance", @"BALANCE") value:self.balanceLabel alignment:NSTextAlignmentLeft];
    self.winBlock = (UIStackView *)[self statBlockCaption:SOLoc(@"BRSlot.SO.Win", @"WIN") value:self.winLabel alignment:NSTextAlignmentRight];
    self.winBlock.translatesAutoresizingMaskIntoConstraints = NO;
    UIStackView *info = [[UIStackView alloc] initWithArrangedSubviews:@[balanceBlock, self.winBlock]];
    info.translatesAutoresizingMaskIntoConstraints = NO;
    info.distribution = UIStackViewDistributionFillEqually;

    self.bannerLabel = [UILabel new];
    self.bannerLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.bannerLabel.numberOfLines = 2;
    self.bannerLabel.textAlignment = NSTextAlignmentCenter;
    self.bannerLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightHeavy];
    self.bannerLabel.textColor = SOGold();
    self.bannerLabel.backgroundColor = [SOC(0x3B1D8F) colorWithAlphaComponent:.95];
    self.bannerLabel.layer.cornerRadius = 20;
    self.bannerLabel.layer.borderWidth = 1.5;
    self.bannerLabel.layer.borderColor = [SOGold() colorWithAlphaComponent:.85].CGColor;
    self.bannerLabel.clipsToBounds = YES;
    self.bannerLabel.adjustsFontSizeToFitWidth = YES; self.bannerLabel.minimumScaleFactor = .85;

    // Cabinet
    self.machine = [UIView new];
    self.machine.translatesAutoresizingMaskIntoConstraints = NO;
    self.machine.backgroundColor = SOC(0x12082E);
    self.machine.layer.cornerRadius = 24;
    self.machine.layer.borderWidth = 5;
    self.machine.layer.borderColor = SOGold().CGColor;
    self.machine.layer.shadowColor = SOC(0xFFB02E).CGColor;
    self.machine.layer.shadowRadius = 18;
    self.machine.layer.shadowOffset = CGSizeZero;
    self.machine.layer.shadowOpacity = 0;
    if (self.vipMode) { self.machine.layer.borderWidth = 7; self.machine.layer.shadowOpacity = .8; }
    UIStackView *reelStack = [UIStackView new];
    reelStack.translatesAutoresizingMaskIntoConstraints = NO;
    reelStack.axis = UILayoutConstraintAxisHorizontal;
    reelStack.distribution = UIStackViewDistributionFillEqually;
    reelStack.spacing = 6;
    [self.machine addSubview:reelStack];
    for (int r = 0; r < SO_REELS; r++) {
        UIView *reel = [UIView new];
        reel.clipsToBounds = YES;
        reel.layer.cornerRadius = 10;
        reel.layer.borderWidth = 1.5;
        reel.layer.borderColor = [SOGold() colorWithAlphaComponent:.85].CGColor;
        SOGradientView *paper = [[SOGradientView alloc] initWithFrame:CGRectZero];
        paper.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        paper.gradientLayer.colors = @[(id)SOC(0x1B1440).CGColor, (id)SOC(0x070B26).CGColor];
        [reel addSubview:paper];
        UIView *strip = [UIView new];
        [reel addSubview:strip];
        NSMutableArray<UIView *> *marks = [NSMutableArray array];
        for (int row = 0; row < SO_ROWS; row++) {
            UIView *mark = [UIView new];
            mark.hidden = YES;
            mark.userInteractionEnabled = NO;
            mark.layer.borderWidth = 3;
            mark.layer.cornerRadius = 8;
            [reel addSubview:mark];
            [marks addObject:mark];
        }
        SOGradientView *shade = [[SOGradientView alloc] initWithFrame:CGRectZero];
        shade.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        shade.userInteractionEnabled = NO;
        shade.gradientLayer.colors = @[(id)[UIColor colorWithWhite:0 alpha:.38].CGColor, (id)[UIColor colorWithWhite:0 alpha:0].CGColor,
                                       (id)[UIColor colorWithWhite:0 alpha:0].CGColor, (id)[UIColor colorWithWhite:0 alpha:.38].CGColor];
        shade.gradientLayer.locations = @[@0, @.22, @.78, @1];
        [reel addSubview:shade];
        [reelStack addArrangedSubview:reel];
        [reel.heightAnchor constraintEqualToAnchor:reel.widthAnchor multiplier:3.0].active = YES;
        [self.reelViews addObject:reel];
        [self.strips addObject:strip];
        [self.stripCells addObject:[NSMutableArray array]];
        [self.highlights addObject:marks];
    }

    self.messageLabel = [UILabel new];
    self.messageLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.messageLabel.numberOfLines = 2;
    self.messageLabel.textAlignment = NSTextAlignmentCenter;
    self.messageLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.messageLabel.textColor = [UIColor colorWithWhite:.85 alpha:1];
    self.messageLabel.backgroundColor = [SOC(0x12082E) colorWithAlphaComponent:.9];
    self.messageLabel.layer.cornerRadius = 16;
    self.messageLabel.layer.borderWidth = 1;
    self.messageLabel.layer.borderColor = [SOGold() colorWithAlphaComponent:.55].CGColor;
    self.messageLabel.clipsToBounds = YES;
    UIColor *deepRed = SOC(0x2A1A6E);
    self.oddsButton = [self controlButton:NSLocalizedString(@"BRSlot.Navigation.Odds", nil) color:deepRed action:@selector(showPays)];
    self.soundButton = [self controlButton:SOLoc(@"BRSlot.Volume.Sound", @"Sound") color:deepRed action:@selector(toggleVolumePanel)];
    self.betButton = [self controlButton:@"" color:deepRed action:@selector(cycleBet)];
    self.maxButton = [self controlButton:@"" color:SOC(0xB07A0C) action:@selector(maxBet)];
    self.spinButton = [self controlButton:SOLoc(@"BRSlot.SO.Spin", NSLocalizedString(@"BRStarlightOdysseySlot.Spin", nil)) color:SOC(0xD63A12) action:@selector(spinTapped)];
    // Circular SPIN between TOTAL BET and MAX BET. The title wraps at
    // full size (FREE SPINS takes two lines) and never squeezes.
    self.spinButton.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBlack];
    self.spinButton.titleLabel.numberOfLines = 0;
    self.spinButton.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    self.spinButton.titleLabel.adjustsFontSizeToFitWidth = NO;
    self.spinButton.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.spinButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    self.spinButton.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
    self.spinButton.contentEdgeInsets = UIEdgeInsetsZero;
    self.spinButton.titleEdgeInsets = UIEdgeInsetsZero;
    self.spinButton.clipsToBounds = YES;
    UIStackView *controls = [[UIStackView alloc] initWithArrangedSubviews:@[self.betButton, self.spinButton, self.maxButton]];
    controls.translatesAutoresizingMaskIntoConstraints = NO;
    controls.axis = UILayoutConstraintAxisHorizontal;
    controls.distribution = UIStackViewDistributionFill;
    controls.spacing = 10;
    // Bet/max share the width left over by the square SPIN (portrait)
    // and the height left over by it (landscape); SPIN keeps its size.
    for (UIButton *button in @[self.betButton, self.maxButton]) {
        [button setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
        [button setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisVertical];
    }
    [self.spinButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [self.spinButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [self.spinButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [self.spinButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    self.spinButton.layer.borderWidth = 2.5;
    UILongPressGestureRecognizer *spinHold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(spinHeld:)];
    spinHold.minimumPressDuration = 1.0;
    [self.spinButton addGestureRecognizer:spinHold];
    // A soft shadow band across the circle's middle, so the top sheen
    // and the bottom edge read as separate depths. (No outer glow: the
    // circular clip would cut it off.)
    self.spinMidShadow = [CAGradientLayer layer];
    self.spinMidShadow.colors = @[(id)UIColor.clearColor.CGColor, (id)[UIColor colorWithWhite:0 alpha:.22].CGColor, (id)UIColor.clearColor.CGColor];
    self.spinMidShadow.locations = @[@0.2, @0.5, @0.8];
    self.spinMidShadow.startPoint = CGPointMake(.5, 0);
    self.spinMidShadow.endPoint = CGPointMake(.5, 1);
    [self.spinButton.layer addSublayer:self.spinMidShadow];
    // A night-sky band behind the header: deeper blues than the screen
    // background, with a field of twinkling stars and an occasional
    // shooting star. It sits behind the title, info and banner.
    self.skyView = [[SOGradientView alloc] initWithFrame:CGRectZero];
    self.skyView.translatesAutoresizingMaskIntoConstraints = NO;
    self.skyView.userInteractionEnabled = NO;
    self.skyView.clipsToBounds = YES;
    self.skyView.gradientLayer.colors = @[(id)SOC(0x3B1470).CGColor, (id)SOC(0x12082E).CGColor];
    [content addSubview:self.skyView];
    self.twinkleStars = [NSMutableArray array];
    static const struct { CGFloat x, y, size; BOOL gold; } kStars[] = {
        {0.06, 0.10, 7, NO}, {0.16, 0.22, 5, NO}, {0.28, 0.08, 6, YES}, {0.38, 0.30, 5, NO},
        {0.50, 0.12, 7, NO}, {0.62, 0.24, 5, NO}, {0.74, 0.08, 6, YES}, {0.86, 0.20, 5, NO},
        {0.94, 0.12, 7, NO}, {0.10, 0.45, 5, NO}, {0.22, 0.62, 6, NO}, {0.36, 0.50, 5, NO},
        {0.52, 0.68, 6, YES}, {0.66, 0.52, 5, NO}, {0.80, 0.66, 7, NO}, {0.92, 0.48, 5, NO},
    };
    for (NSUInteger i = 0; i < sizeof(kStars) / sizeof(kStars[0]); i++) {
        UIImageView *star = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"star.fill"]];
        star.contentMode = UIViewContentModeScaleAspectFit;
        star.tintColor = kStars[i].gold ? SOGold() : UIColor.whiteColor;
        star.userInteractionEnabled = NO;
        star.alpha = .85;
        [self.skyView addSubview:star];
        [self.twinkleStars addObject:star];
    }
    self.shootingStar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 64, 3)];
    self.shootingStar.userInteractionEnabled = NO;
    self.shootingStar.alpha = 0;
    CAGradientLayer *tail = [CAGradientLayer layer];
    tail.frame = self.shootingStar.bounds;
    tail.colors = @[(id)UIColor.whiteColor.CGColor, (id)[UIColor colorWithWhite:1 alpha:0].CGColor];
    tail.startPoint = CGPointMake(0, .5);
    tail.endPoint = CGPointMake(1, .5);
    [self.shootingStar.layer addSublayer:tail];
    UIView *head = [[UIView alloc] initWithFrame:CGRectMake(-2, -1, 5, 5)];
    head.backgroundColor = UIColor.whiteColor;
    head.layer.cornerRadius = 2.5;
    [self.shootingStar addSubview:head];
    self.shootingStar.transform = CGAffineTransformMakeRotation(-0.46);
    [self.skyView addSubview:self.shootingStar];
    // A rocket crosses the sky every once in a while, rarer than the
    // shooting star. The reel art points up, so it is turned to fly right.
    self.rocketView = [[UIImageView alloc] initWithImage:[BRStarlightOdysseyArt rocketCutoutImage]
        ?: [BRStarlightOdysseyArt imageForSymbol:SOSymbolRocket size:CGSizeMake(34, 34)]];
    self.rocketView.contentMode = UIViewContentModeScaleAspectFit;
    self.rocketView.userInteractionEnabled = NO;
    self.rocketView.alpha = 0;
    self.rocketView.transform = CGAffineTransformMakeRotation(M_PI_2);
    [self.skyView addSubview:self.rocketView];
    // Crown over the title and gold wings flanking it, with the real
    // planet/galaxy art faint in the sky band behind — the supplied
    // reference composition, built from the machine's own art.
    self.crownView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"crown.fill"]];
    self.crownView.translatesAutoresizingMaskIntoConstraints = NO;
    self.crownView.contentMode = UIViewContentModeScaleAspectFit;
    self.crownView.tintColor = SOGold();
    self.crownView.layer.shadowColor = SOC(0xFFB02E).CGColor;
    self.crownView.layer.shadowOpacity = .9; self.crownView.layer.shadowRadius = 8; self.crownView.layer.shadowOffset = CGSizeZero;
    NSMutableArray<UIView *> *wings = [NSMutableArray array];
    for (NSInteger side = 0; side < 2; side++) {
        SOGradientView *wing = [[SOGradientView alloc] initWithFrame:CGRectZero];
        wing.translatesAutoresizingMaskIntoConstraints = NO;
        wing.gradientLayer.colors = side == 0
            ? @[(id)[SOGold() colorWithAlphaComponent:0].CGColor, (id)SOGold().CGColor]
            : @[(id)SOGold().CGColor, (id)[SOGold() colorWithAlphaComponent:0].CGColor];
        wing.gradientLayer.startPoint = CGPointMake(0, .5);
        wing.gradientLayer.endPoint = CGPointMake(1, .5);
        [wings addObject:wing];
    }
    self.titleWings = wings;
    struct { SOSymbol symbol; CGFloat alpha; } backdrop[] = {
        {SOSymbolPlanet, .55}, {SOSymbolGalaxy, .5}, {SOSymbolUfo, .4},
    };
    NSMutableArray<UIImageView *> *backdropViews = [NSMutableArray array];
    for (NSUInteger i = 0; i < sizeof(backdrop) / sizeof(backdrop[0]); i++) {
        UIImageView *art = [[UIImageView alloc] initWithImage:[BRStarlightOdysseyArt backdropCutoutImageForSymbol:backdrop[i].symbol]
            ?: [BRStarlightOdysseyArt imageForSymbol:backdrop[i].symbol size:CGSizeMake(90, 90)]];
        art.translatesAutoresizingMaskIntoConstraints = NO;
        art.contentMode = UIViewContentModeScaleAspectFit;
        art.alpha = backdrop[i].alpha;
        art.userInteractionEnabled = NO;
        [self.skyView addSubview:art];
        [backdropViews addObject:art];
    }
    [NSLayoutConstraint activateConstraints:@[
        [backdropViews[0].trailingAnchor constraintEqualToAnchor:self.skyView.trailingAnchor constant:6],
        [backdropViews[0].centerYAnchor constraintEqualToAnchor:self.skyView.centerYAnchor constant:34],
        [backdropViews[0].widthAnchor constraintEqualToConstant:96],
        [backdropViews[0].heightAnchor constraintEqualToConstant:96],
        [backdropViews[1].trailingAnchor constraintEqualToAnchor:self.skyView.trailingAnchor constant:-38],
        [backdropViews[1].topAnchor constraintEqualToAnchor:self.skyView.topAnchor constant:-14],
        [backdropViews[1].widthAnchor constraintEqualToConstant:84],
        [backdropViews[1].heightAnchor constraintEqualToConstant:84],
        [backdropViews[2].leadingAnchor constraintEqualToAnchor:self.skyView.leadingAnchor constant:-8],
        [backdropViews[2].centerYAnchor constraintEqualToAnchor:self.skyView.centerYAnchor constant:40],
        [backdropViews[2].widthAnchor constraintEqualToConstant:78],
        [backdropViews[2].heightAnchor constraintEqualToConstant:78],
    ]];
    self.titleLabel = title; self.portraitTitleText = title.attributedText; self.subtitleLabel = subtitle; self.infoStack = info; self.controlsStack = controls;
    [content addSubview:title]; [content addSubview:subtitle]; [content addSubview:info]; [content addSubview:self.bannerLabel];
    [content addSubview:self.crownView];
    for (UIView *wing in self.titleWings) [content addSubview:wing];
    [content addSubview:self.machine]; [content addSubview:self.messageLabel];
    [content addSubview:controls];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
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
        [reelStack.topAnchor constraintEqualToAnchor:self.machine.topAnchor constant:12],
        [reelStack.bottomAnchor constraintEqualToAnchor:self.machine.bottomAnchor constant:-12],
        [reelStack.leadingAnchor constraintEqualToAnchor:self.machine.leadingAnchor constant:12],
        [reelStack.trailingAnchor constraintEqualToAnchor:self.machine.trailingAnchor constant:-12],
        [self.crownView.topAnchor constraintEqualToAnchor:content.topAnchor constant:2],
        [self.crownView.centerXAnchor constraintEqualToAnchor:title.centerXAnchor],
        [self.crownView.widthAnchor constraintEqualToConstant:34],
        [self.crownView.heightAnchor constraintEqualToConstant:24],
    ]];
    self.portraitConstraints = @[
        [self.skyView.topAnchor constraintEqualToAnchor:content.topAnchor],
        [self.skyView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:-10],
        [self.skyView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:10],
        [self.skyView.heightAnchor constraintEqualToConstant:180],
        [title.topAnchor constraintEqualToAnchor:content.topAnchor constant:28],
        [title.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [title.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:0],
        [subtitle.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [subtitle.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [info.topAnchor constraintEqualToAnchor:subtitle.bottomAnchor constant:10],
        [info.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:22],
        [info.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-22],
        [self.bannerLabel.topAnchor constraintEqualToAnchor:info.bottomAnchor constant:10],
        [self.bannerLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [self.bannerLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [self.bannerLabel.heightAnchor constraintEqualToConstant:40],
        [self.machine.topAnchor constraintEqualToAnchor:self.bannerLabel.bottomAnchor constant:12],
        [self.machine.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:14],
        // 66pt lever gutter + margin: arm/knob live outside the frame.
        [self.machine.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-84],
        [self.titleWings[0].leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:14],
        [self.titleWings[0].widthAnchor constraintEqualToConstant:52],
        [self.titleWings[0].heightAnchor constraintEqualToConstant:3],
        [self.titleWings[0].centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [self.titleWings[1].trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-14],
        [self.titleWings[1].widthAnchor constraintEqualToConstant:52],
        [self.titleWings[1].heightAnchor constraintEqualToConstant:3],
        [self.titleWings[1].centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [controls.topAnchor constraintEqualToAnchor:self.machine.bottomAnchor constant:10],
        [controls.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [controls.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [controls.heightAnchor constraintEqualToConstant:68],
        [self.spinButton.widthAnchor constraintEqualToConstant:68],
        [self.betButton.widthAnchor constraintEqualToAnchor:self.maxButton.widthAnchor],
        [self.messageLabel.topAnchor constraintEqualToAnchor:controls.bottomAnchor constant:10],
        [self.messageLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:18],
        [self.messageLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-18],
        [self.messageLabel.heightAnchor constraintGreaterThanOrEqualToConstant:36],
        [self.messageLabel.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-50],
        // Odds: small text in the bottom-right corner, below the message.
        [self.oddsButton.topAnchor constraintEqualToAnchor:self.messageLabel.bottomAnchor constant:6],
        [self.oddsButton.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [self.oddsButton.heightAnchor constraintEqualToConstant:28],
        // Sound: small text bottom-left, mirroring Odds bottom-right.
        // One tap reveals the volume sliders; tap again or outside
        // dismisses them.
        [self.soundButton.topAnchor constraintEqualToAnchor:self.messageLabel.bottomAnchor constant:6],
        [self.soundButton.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [self.soundButton.heightAnchor constraintEqualToConstant:28],
    ];
    // Odds and Sound as plain gold text: no button shape or border.
    for (UIButton *textButton in @[self.oddsButton, self.soundButton]) {
        [textButton setBackgroundImage:nil forState:UIControlStateNormal];
        [textButton setBackgroundImage:nil forState:UIControlStateHighlighted];
        textButton.backgroundColor = UIColor.clearColor;
        textButton.layer.borderWidth = 0;
        textButton.layer.shadowOpacity = 0;
        textButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightHeavy];
        textButton.titleLabel.adjustsFontSizeToFitWidth = NO;
        [textButton setTitleColor:[SOGold() colorWithAlphaComponent:.9] forState:UIControlStateNormal];
        textButton.contentEdgeInsets = UIEdgeInsetsMake(4, 6, 4, 6);
        [content addSubview:textButton];
    }
    // Side lever on the cabinet's right edge, vertically centred on the
    // machine — well clear of the odds text in the bottom-right corner.
    // A pull or tap runs the exact SPIN action (slam-settle and
    // auto-spin-stop included) and the lever mirrors SPIN's state.
    self.leverView = [BRSlotLeverView new];
    __weak typeof(self) leverHost = self;
    self.leverView.pullHandler = ^{ [leverHost spinTapped]; };
    self.leverView.mirroredSpinButton = self.spinButton;
    [self.leverView installBesideMachineView:self.machine inSuperview:content];
    [NSLayoutConstraint activateConstraints:self.portraitConstraints];
    NSLayoutConstraint *landscapeControlsHeight = [controls.heightAnchor constraintEqualToConstant:176];
    landscapeControlsHeight.priority = 999;
    NSLayoutConstraint *landscapeLeftBottomCap = [self.messageLabel.bottomAnchor constraintLessThanOrEqualToAnchor:self.contentView.bottomAnchor constant:-8];
    landscapeLeftBottomCap.priority = 999;
    self.landscapeMachineWidth = [self.machine.widthAnchor constraintEqualToConstant:180];
    NSLayoutConstraint *landscapeWinBottomCap = [self.winBlock.bottomAnchor constraintLessThanOrEqualToAnchor:self.contentView.bottomAnchor constant:-8];
    landscapeWinBottomCap.priority = 999;
    // Landscape only, activated after winBlock is reparented into
    // contentView: left rail under the message, same x/width as
    // the subtitle/banner/message column above it.
    self.landscapeWinConstraints = @[
        [self.winBlock.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [self.winBlock.widthAnchor constraintEqualToConstant:132],
        [self.winBlock.topAnchor constraintEqualToAnchor:self.messageLabel.bottomAnchor constant:6],
        landscapeWinBottomCap,
    ];
    self.landscapeConstraints = @[
        [self.contentView.heightAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.heightAnchor constant:-44],
        [self.skyView.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
        [self.skyView.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor],
        [self.skyView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
        [self.skyView.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
        [title.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:28],
        // Rail width, height from the wrapped text (VIP gets its own
        // line) so nothing truncates or clips.
        [title.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [title.widthAnchor constraintEqualToConstant:132],
        [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:0],
        [subtitle.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [subtitle.widthAnchor constraintEqualToConstant:132],
        [info.bottomAnchor constraintEqualToAnchor:controls.topAnchor constant:-8],
        [info.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
        [info.widthAnchor constraintEqualToConstant:140],
        [self.bannerLabel.topAnchor constraintEqualToAnchor:subtitle.bottomAnchor constant:8],
        [self.bannerLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [self.bannerLabel.widthAnchor constraintEqualToConstant:132],
        [self.bannerLabel.heightAnchor constraintGreaterThanOrEqualToConstant:64],
        [self.messageLabel.topAnchor constraintEqualToAnchor:self.bannerLabel.bottomAnchor constant:8],
        [self.messageLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [self.messageLabel.widthAnchor constraintEqualToConstant:132],
        [self.messageLabel.heightAnchor constraintGreaterThanOrEqualToConstant:36],
        [self.messageLabel.heightAnchor constraintLessThanOrEqualToConstant:72],
        landscapeLeftBottomCap,
        [self.machine.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor constant:-38], // shifted left so the lever gutter clears the right rail
        [self.machine.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        self.landscapeMachineWidth,
        [controls.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
        [controls.widthAnchor constraintEqualToConstant:140],
        [controls.topAnchor constraintGreaterThanOrEqualToAnchor:self.contentView.topAnchor constant:8],
        [controls.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-44],
        landscapeControlsHeight,
        [self.spinButton.widthAnchor constraintEqualToConstant:72],
        [self.spinButton.heightAnchor constraintEqualToConstant:72],
        [self.betButton.widthAnchor constraintEqualToAnchor:controls.widthAnchor],
        [self.maxButton.widthAnchor constraintEqualToAnchor:controls.widthAnchor],
        [self.betButton.heightAnchor constraintEqualToAnchor:self.maxButton.heightAnchor],
        // Odds: small text in the bottom-right corner, under MAX BET.
        [self.oddsButton.topAnchor constraintEqualToAnchor:controls.bottomAnchor constant:6],
        [self.oddsButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
        [self.oddsButton.heightAnchor constraintEqualToConstant:28],
        [self.soundButton.topAnchor constraintEqualToAnchor:controls.bottomAnchor constant:6],
        [self.soundButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [self.soundButton.heightAnchor constraintEqualToConstant:28],
    ];
    [self refreshBanner];
}

#pragma mark Reel layout

- (void)layoutReelsIfNeeded {
    if (self.reelViews.count != SO_REELS) return;
    CGFloat width = self.reelViews[0].bounds.size.width;
    if (width < 10 || _reelsMoving) return;
    if (_stripsBuilt && fabs(width - _cellSize) < 0.5) return;
    _cellSize = width;
    _stripsBuilt = YES;
    for (NSInteger r = 0; r < SO_REELS; r++) {
        [self configureStripForReel:r final:_board[r] old:_board[r] fillers:0];
        for (NSInteger row = 0; row < SO_ROWS; row++) {
            self.highlights[r][row].frame = CGRectInset(CGRectMake(0, row * width, width, width), 2, 2);
        }
    }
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
        if (i == 0) symbol = SOFiller(NO);
        else if (i <= 3) symbol = fin[i - 1];
        else if (i < 4 + K) symbol = SOFiller(YES);
        else symbol = old[i - (4 + K)];
        // Only the final three pulse; fillers and the outgoing board are
        // transient, so they take the static frame. Reassigning the
        // same cached animated image restarts the Warp Star pulse,
        // so only touch the image when it actually changes.
        UIImage *image = [BRStarlightOdysseyArt imageForSymbol:(SOSymbol)symbol size:imageSize animated:(i >= 1 && i <= 3)];
        if (cell.image != image) cell.image = image;
    }
    strip.frame = CGRectMake(0, -s, s, total * s);
}

/// Seamless blur: a repeating pattern slid by exactly one period, forever, until
/// the result arrives.
- (void)startReelLoops {
    _reelsMoving = YES;
    CGFloat s = _cellSize, inset = s * 0.05;
    CGSize imageSize = CGSizeMake(s - 2 * inset, s - 2 * inset);
    NSInteger P = kSOLoopPeriod, total = P + 3;
    for (NSInteger r = 0; r < SO_REELS; r++) {
        UIView *strip = self.strips[r];
        NSMutableArray<UIImageView *> *cells = self.stripCells[r];
        int pattern[kSOLoopPeriod];
        for (NSInteger i = 0; i < P; i++) pattern[i] = SOFiller(NO);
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
            UIImage *image = [BRStarlightOdysseyArt imageForSymbol:(SOSymbol)pattern[i % P] size:imageSize animated:NO];
            if (cell.image != image) cell.image = image;
        }
        strip.frame = CGRectMake(0, -(CGFloat)P * s, s, total * s);
        CABasicAnimation *loop = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
        loop.fromValue = @0;
        loop.toValue = @((CGFloat)P * s);
        loop.duration = P / kSOLoopSpeed;
        loop.repeatCount = HUGE_VALF;
        loop.timeOffset = r * 0.06;
        loop.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        [strip.layer addAnimation:loop forKey:@"gmLoop"];
    }
}

- (void)stopReelLoops {
    for (UIView *strip in self.strips) [strip.layer removeAnimationForKey:@"gmLoop"];
}

#pragma mark State and labels

- (NSInteger)betPerLine { return [self activeBets][_betIndex].integerValue; }

- (NSArray<NSNumber *> *)activeBets { return self.vipMode ? SOVIPBets() : SOBets(); }
- (NSString *)betDefaultsKey { return self.vipMode ? kSOVIPBetKey : kSOBetKey; }

- (void)refreshLabels {
    self.balanceLabel.text = [NSString stringWithFormat:SOLoc(@"BRSlot.Balance.Value", NSLocalizedString(@"BRStarlightOdysseySlot.LdEzCoins", nil)), EZCommaBalance(_balance)];
    NSInteger lines = _bonusMode ? _bonusLines : _lines, bet = _bonusMode ? _bonusBet : [self betPerLine];
    // The bet control shows the TOTAL bet per spin (lines x bet per
    // line; in the bonus, the shape the free spins play at). The server
    // still receives lines + bet_per_line exactly as before — display
    // only. The title wraps at full size, never squeezes.
    self.betButton.titleLabel.numberOfLines = 0;
    self.betButton.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    self.betButton.titleLabel.adjustsFontSizeToFitWidth = NO;
    [self.betButton setTitle:[NSString stringWithFormat:NSLocalizedStringWithDefaultValue(@"BRSlot.Control.TotalBetValue", nil, NSBundle.mainBundle, @"TOTAL BET\n%ld", nil), (long)(lines * bet)] forState:UIControlStateNormal];
    [self.maxButton setTitle:[NSString stringWithFormat:SOLoc(@"BRSlot.SO.MaxBet", NSLocalizedString(@"BRStarlightOdysseySlot.MaxBetNLdSpin", nil)), (long)(SO_MAX_LINES * [self activeBets].lastObject.integerValue)] forState:UIControlStateNormal];
}

- (void)refreshBanner {
    if (_bonusMode) {
        NSString *mult = _bonusMult > 0 ? [NSString stringWithFormat:@"%ld", (long)_bonusMult] : @"?";
        self.bannerLabel.text = [NSString stringWithFormat:SOLoc(@"BRSlot.SO.FreeSpinsLeft", NSLocalizedString(@"BRStarlightOdysseySlot.FreeSpinsLdLeftWon", nil)), (long)_freeRemaining, mult, SONum(_bonusTotal)];
        self.bannerLabel.textColor = SOC(0xFFE48F);
    } else {
        self.bannerLabel.text = SOLoc(@"BRSlot.SO.Hint", NSLocalizedString(@"BRStarlightOdysseySlot.3WarpStarsFreeSpinsNpick", nil));
        self.bannerLabel.textColor = SOGold();
    }
}

- (void)setMessage:(NSString *)text highlight:(BOOL)highlight {
    self.messageLabel.text = text;
    self.messageLabel.textColor = highlight ? SOC(0xFFD86B) : [UIColor colorWithWhite:.85 alpha:1];
}

- (void)updateControls {
    BOOL idle = !_busy && !_bonusMode && _freeRemaining == 0 && !_pickPending;
    for (UIButton *button in @[self.betButton, self.maxButton, self.spinButton]) {
        button.enabled = idle;
        button.alpha = idle ? 1 : (self.landscapeLayoutActive ? 0.8 : 0.5);
    }
    // SPIN stays live while busy: a tap slam-stops the reveal (once
    // the server has answered) and respins; while auto-spinning it
    // stops auto-spin instead.
    self.spinButton.enabled = YES;
    self.spinButton.alpha = 1;
    // While auto-spin runs, the spin button stays live so a tap can stop
    // it, and its title reads STOP.
    if (_autoSpin) { self.spinButton.enabled = YES; self.spinButton.alpha = 1; }
    [self.spinButton setTitle:_autoSpin ? SOLoc(@"BRSlot.SO.AutoSpin.Stop", NSLocalizedString(@"BRStarlightOdysseySlot.Stop", nil)) : (_bonusMode ? SOLoc(@"BRSlot.SO.FreeSpinsButton", NSLocalizedString(@"BRStarlightOdysseySlot.FreeSpins", nil)) : SOLoc(@"BRSlot.SO.Spin", NSLocalizedString(@"BRStarlightOdysseySlot.Spin", nil))) forState:UIControlStateNormal];
    [self.leverView syncWithMirroredSpinButton];
}

- (void)cycleBet {
    if (_busy || _bonusMode) return;
    _betIndex = (_betIndex + 1) % (NSInteger)[self activeBets].count;
    [NSUserDefaults.standardUserDefaults setInteger:_betIndex forKey:[self betDefaultsKey]];
    [self refreshLabels];
    [self checkBalanceSilently];
}

- (void)maxBet {
    if (_busy || _bonusMode) return;
    _lines = SO_MAX_LINES;
    _betIndex = (NSInteger)[self activeBets].count - 1;
    [NSUserDefaults.standardUserDefaults setInteger:_lines forKey:kSOLinesKey];
    [NSUserDefaults.standardUserDefaults setInteger:_betIndex forKey:[self betDefaultsKey]];
    [self refreshLabels];
    [self checkBalanceSilently];
    [self spinTapped];
}


/// One tap on Sound reveals the Music / Sound FX sliders over a dim
/// backdrop; tapping Sound again or anywhere outside dismisses them.
- (void)toggleVolumePanel {
    if (self.volumeBackdrop) { [self dismissVolumePanel]; return; }
    UIView *backdrop = [UIView new];
    backdrop.translatesAutoresizingMaskIntoConstraints = NO;
    backdrop.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:.45];
    UITapGestureRecognizer *outsideTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissVolumePanel)];
    outsideTap.delegate = self;
    [backdrop addGestureRecognizer:outsideTap];
    BRSlotVolumeControlsView *panel = [[BRSlotVolumeControlsView alloc]
        initWithMachineID:@"starlight"
               musicLabel:SOLoc(@"BRSlot.Volume.Music", @"Music")
             effectsLabel:SOLoc(@"BRSlot.Volume.SoundFX", @"Sound FX")
            defaultMusic:0.80f
          defaultEffects:0.65f];
    __weak typeof(self) weakSelf = self;
    panel.changeHandler = ^(float musicVolume, float effectsVolume) {
        weakSelf.audio.musicVolume = musicVolume;
        weakSelf.audio.effectsVolume = effectsVolume;
    };
    [backdrop addSubview:panel];
    [self.view addSubview:backdrop];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [backdrop.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [backdrop.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [backdrop.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [backdrop.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [panel.centerXAnchor constraintEqualToAnchor:backdrop.centerXAnchor],
        [panel.centerYAnchor constraintEqualToAnchor:backdrop.centerYAnchor],
        [panel.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-32],
    ]];
    NSLayoutConstraint *panelWidth = [panel.widthAnchor constraintEqualToConstant:320];
    panelWidth.priority = 999;
    panelWidth.active = YES;
    self.volumeBackdrop = backdrop;
    self.volumePanel = panel;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    // Only taps on the dim backdrop itself dismiss; slider drags pass.
    return touch.view == self.volumeBackdrop;
}

- (void)dismissVolumePanel {
    [self.volumeBackdrop removeFromSuperview];
    self.volumeBackdrop = nil;
    self.volumePanel = nil;
}

- (void)showPays {
    SOPaytableViewController *pays = [SOPaytableViewController new];
    pays.vipMode = self.vipMode;
    pays.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:pays animated:YES completion:nil];
}

- (void)showCoinStore {
    if (self.presentedViewController) return;
    EZCoinStoreViewController *store = [EZCoinStoreViewController new];
    store.showLowCoinsWarning = YES;
    store.triggeringFeatureName = SOLoc(@"BRSlot.SO.StoreFeature", @"Starlight Odyssey");
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:store];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

#pragma mark Server

- (void)request:(NSDictionary *)payload completion:(void (^)(NSDictionary *result, NSString *error, NSInteger status))completion {
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *authError) {
        if (!token) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, SOLoc(@"BRSlot.SO.SignIn", @"Please sign in to play Starlight Odyssey."), 401); });
            return;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/ez-starlight-odyssey-spin"]]];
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
            else if (status < 200 || status >= 300) error = SOString(result[@"reason"]) ?: SOString(result[@"error"]) ?: SOLoc(@"BRSlot.SO.RequestFailed", @"The request failed. Your balance is unchanged.");
            dispatch_async(dispatch_get_main_queue(), ^{ completion(result, error, status); });
        }] resume];
    }];
}

/// Syncs balance and any in-progress bonus, and resumes it if the player left
/// mid-way (including a card pick that was never made).
/// Applies a refreshBalance result to the balance display ONLY when the
/// entitlement manager's own known-good balance confirms it. The refresh
/// callback carries no success flag, but coinBalance is documented as nil
/// until the first successful server response and only ever set from a
/// server response — so a refresh value that doesn't match it (or any
/// value arriving while it is still nil) is unconfirmed and must never be
/// displayed as the player's balance.
- (void)applyRefreshedBalance:(NSInteger)balance {
    NSNumber *known = [EZEntitlementManager shared].coinBalance;
    if (!known || known.integerValue != balance) return;
    _balance = balance;
    [self refreshLabels];
}

/// Fires a spin that was tapped before the first status landed.
- (void)dispatchQueuedSpin {
    if (!_spinQueued) return;
    _spinQueued = NO;
    if (_leaving) return;
    [self fireSpin];
}

- (void)refreshState {
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        if (self->_busy) return;
        [self applyRefreshedBalance:balance];
    }];
    [self request:@{@"action": @"status"} completion:^(NSDictionary *result, NSString *error, NSInteger status) {
        // The first status of the visit counts as loaded even on error, so
        // a queued spin is never trapped waiting on it.
        self->_statusLoaded = YES;
        if (self->_leaving || !result || error) { [self dispatchQueuedSpin]; return; }
        if (self->_busy) {
            // A spin started before this status landed, so it can't be
            // applied now. The spin's own response re-syncs the shared
            // fields when it settles; anything it can't know about (a pick
            // owed from before the spin) is recovered by re-checking once
            // the spin finishes instead of dropping this response.
            self->_statusDropped = YES;
            [self dispatchQueuedSpin];
            return;
        }
        self->_freeRemaining = SOInteger(result[@"free_spins_remaining"]);
        self->_pickPending = SOBool(result[@"pick_pending"]);
        self->_bonusMult = SOInteger(result[@"multiplier"]);
        self->_bonusTotal = SOInteger(result[@"bonus_total"]);
        if (self->_freeRemaining > 0) {
            self->_bonusLines = MAX(1, MIN(SO_MAX_LINES, SOInteger(result[@"lines"])));
            self->_bonusBet = SOInteger(result[@"bet_per_line"]) ?: 1;
            [self resumeBonus];
        } else {
            [self refreshLabels]; [self refreshBanner]; [self updateControls];
            // A pick owed with no free spins left to count: the
            // server still rejects every spin until the card is
            // picked, so enter the bonus presentation and show the
            // cards instead of leaving SPIN live with no way to pick.
            if (self->_pickPending && !self.pickOverlay) {
                [self enterBonusMode];
                [self after:0.8 do:^{ [self presentCardPick]; }];
            }
        }
        [self dispatchQueuedSpin];
    }];
}

- (void)resumeBonus {
    if (_busy || _freeRemaining <= 0) return;
    _busy = YES;
    [self enterBonusMode];
    [self setMessage:SOLoc(@"BRSlot.SO.Resuming", NSLocalizedString(@"BRStarlightOdysseySlot.ResumingYourFreeSpins", nil)) highlight:YES];
    if (_pickPending) [self after:0.8 do:^{ [self presentCardPick]; }];
    else [self after:1.0 do:^{ [self beginSpinFree:YES]; }];
}

#pragma mark Spinning

/// Refreshes the displayed balance without ever blocking a spin and
/// without ever putting a "checking" message on screen. Runs whenever
/// the bet changes. The result is display-only (see
/// applyRefreshedBalance:) — spins never wait on it and never gate on
/// it; the server settles affordability on every spin.
- (void)checkBalanceSilently {
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        if (self->_busy || self->_leaving) return;
        [self applyRefreshedBalance:balance];
    }];
}

- (void)spinTapped {
    if (_slamHold) return;   // final result is showing; taps do not restart it
    [BRSlotChrome finishAndDismissWinCountUpInView:self.view];
    if (_spinHoldConsumed) { _spinHoldConsumed = NO; return; }   // the release of the hold that started auto-spin
    if (_autoSpin) { [self stopAutoSpin]; return; }
    if (_busy) { [self slamStopAndRespin]; return; }              // a tap while auto-spinning stops it; the spin in flight finishes
    [self fireSpin];
}

/// Holding SPIN for a second starts auto-spin; tapping SPIN again stops
/// it. Auto-spin fires paid spins back to back, pauses while a bonus
/// (card pick / free spins) plays out, and resumes when the machine is
/// idle again. It stops on a tap, on leaving, and on a spin error;
/// this machine lets the server decide affordability, so a spin the
/// balance cannot cover fails and ends the run like any other error.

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
    for (int r = 0; r < SO_REELS; r++)
        for (int row = 0; row < SO_ROWS; row++) _board[r][row] = _grid[r][row];
    [self finishSpin];
}

- (void)spinHeld:(UILongPressGestureRecognizer *)press {
    if (press.state != UIGestureRecognizerStateBegan) return;
    if (_busy || _bonusMode || _freeRemaining > 0 || _pickPending || _autoSpin) return;
    _spinHoldConsumed = YES;
    _autoSpin = YES;
    [self updateControls];
    [self haptic:UIImpactFeedbackStyleMedium];
    [self setMessage:SOLoc(@"BRSlot.SO.AutoSpin.On", NSLocalizedString(@"BRStarlightOdysseySlot.AutoSpinOnTapSpinTo", nil)) highlight:YES];
    [self autoSpinNext];
}

- (void)ez_stopAutoSpinOnBackground {
    [self stopAutoSpin];
}

- (void)stopAutoSpin {
    if (!_autoSpin) return;
    _autoSpin = NO;
    [self updateControls];
    [self setMessage:SOLoc(@"BRSlot.SO.AutoSpin.Off", NSLocalizedString(@"BRStarlightOdysseySlot.AutoSpinOff", nil)) highlight:NO];
}

- (void)autoSpinNext {
    if (!_autoSpin || _leaving || _busy || _bonusMode || _freeRemaining > 0 || _pickPending) return;
    [self fireSpin];
}

- (void)fireSpin {
    if (_busy || _bonusMode || _freeRemaining > 0 || _pickPending) return;
    if (!_statusLoaded) {
        // The first status of the visit hasn't landed yet. A spin started
        // now would invalidate that response and a banked bonus or owed
        // card pick might never resume — so queue the tap for the moment
        // the status lands (or fails) instead of racing it. This waits on
        // the status call only, never on a balance check: spins fire
        // immediately and the server decides affordability.
        _spinQueued = YES;
        return;
    }
    [self beginSpinFree:NO];
}

- (void)beginSpinFree:(BOOL)free {

    _winGen++;                   // cancel any win presentation still playing
    [self cancelRocketLaunchAnimated:NO];   // and any rockets still in flight
    [self cancelScatterFlightAnimated:NO];  // and any celebrating Warp Stars
    _spinSettled = NO; _slamRespin = NO; self.result = nil;
    _winFromSet = NO;
    [BRSlotCelebration dismissCelebrationsInView:self.view];
    [BRSlotChrome finishAndDismissWinCountUpInView:self.view];
    _busy = YES;
    _spinFree = free;
    [self updateControls];
    [self clearHighlights];
    NSInteger lines = free ? _bonusLines : _lines;
    NSInteger bet = free ? _bonusBet : [self betPerLine];
    _spinWager = free ? 0 : lines * bet;
    if (free) { _freeRemaining = MAX(0, _freeRemaining - 1); }
    else { _balance -= _spinWager; }
    self.winLabel.text = @"0";
    [self refreshLabels];
    [self refreshBanner];
    [self setMessage:SOLoc(@"BRSlot.Spinning", NSLocalizedString(@"BRStarlightOdysseySlot.Spinning", nil)) highlight:NO];
    [self startReelLoops];
    [self.audio playSpinStart];
    [self haptic:UIImpactFeedbackStyleMedium];

    NSUInteger epoch = _epoch;
    NSMutableDictionary *spinBody = [@{@"lines": @(lines), @"bet_per_line": @(bet)} mutableCopy];
    if (self.vipMode) spinBody[@"vip"] = @YES;
    [self request:spinBody completion:^(NSDictionary *result, NSString *error, NSInteger status) {
        if (self->_epoch != epoch || self->_leaving) return;
        if (error || ![self parseResult:result]) {
            [self failSpin:error ?: SOLoc(@"BRSlot.SO.BadResponse", @"Unexpected response. Your balance is unchanged.") status:status];
            return;
        }
        [self revealResult:result];
    }];
}

- (void)failSpin:(NSString *)message status:(NSInteger)status {
    _autoSpin = NO;
    [self stopReelLoops];
    _reelsMoving = NO;
    [self.audio stopDrumRoll];
    _stripsBuilt = NO;
    [self layoutReelsIfNeeded];                 // puts the previous board back
    _busy = NO;
    [self updateControls];
    [self setMessage:message highlight:NO];
    self.messageLabel.textColor = UIColor.systemOrangeColor;
    _statusDropped = NO;                        // the re-sync below supersedes any dropped status
    _balanceResyncNeeded = NO;
    [self refreshState];                        // the server may have settled; re-sync
    if (status == 402) [self showCoinStore];
    if (_freeRemaining > 0 || _bonusMode) _busy = NO;
}

- (BOOL)parseResult:(NSDictionary *)result {
    NSArray *reels = result[@"reels"];
    if (![reels isKindOfClass:NSArray.class] || reels.count != SO_REELS) return NO;
    int grid[SO_REELS][SO_ROWS], perReel[SO_REELS] = {0}, hats = 0;
    for (NSInteger c = 0; c < SO_REELS; c++) {
        NSArray *column = reels[c];
        if (![column isKindOfClass:NSArray.class] || column.count != SO_ROWS) return NO;
        for (NSInteger row = 0; row < SO_ROWS; row++) {
            if (![column[row] isKindOfClass:NSString.class]) return NO;
            NSUInteger index = [SOSymbolNames() indexOfObject:column[row]];
            if (index == NSNotFound) return NO;
            grid[c][row] = (int)index;
            if (index == SOSymbolHat) { perReel[c]++; hats++; }
        }
    }
    memcpy(_grid, grid, sizeof(grid));
    memcpy(_hatsOnReel, perReel, sizeof(perReel));
    _hatTotal = hats;
    return YES;
}

/// Lands the reels left to right. Once two hats are showing, every remaining
/// reel takes longer so the drum roll has time to build.
- (void)revealResult:(NSDictionary *)result {
    self.result = result;
    [EZRewardsManager.shared syncSoon];   // rewards: count this round and roll its item drop on the server
    if (_slamRespin) { [self slamSettleNow]; return; }
    [self stopReelLoops];
    CGFloat s = _cellSize;
    double stopAt[SO_REELS];
    double t = 0.7;
    int hatsBefore = 0;
    for (int r = 0; r < SO_REELS; r++) {
        if (r > 0) {
            t += 0.30;
            if (hatsBefore >= 2 && hatsBefore < SO_MAX_SCATTERS) t += 0.65;
        }
        stopAt[r] = t;
        hatsBefore += _hatsOnReel[r];
    }
    NSUInteger epoch = _epoch;
    NSUInteger revealGen = _winGen;
    for (NSInteger r = 0; r < SO_REELS; r++) {
        NSInteger K = MAX(6, lround(stopAt[r] * 11.0));
        [self configureStripForReel:r final:_grid[r] old:_board[r] fillers:K];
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
    for (int row = 0; row < SO_ROWS; row++) _board[reel][row] = _grid[reel][row];
    int before = 0;
    for (int r = 0; r < reel; r++) before += _hatsOnReel[r];
    int here = _hatsOnReel[reel];
    int total = before + here;
    [self.audio playReelStop:reel];
    [self haptic:here ? UIImpactFeedbackStyleHeavy : UIImpactFeedbackStyleLight];

    // Same bell for every hat, one pentatonic step higher each time.
    int k = 0;
    for (int row = 0; row < SO_ROWS; row++) {
        if (_grid[reel][row] != SOSymbolHat) continue;
        NSInteger noteIndex = before + k;
        NSInteger rowCopy = row;
        [self after:0.05 + k * 0.17 do:^{
            [self.audio playScatterNoteAtIndex:noteIndex];
            [self pulseHatAtReel:reel row:rowCopy];
        }];
        k++;
    }
    // The drum roll starts with the second hat and grows with each one after.
    if (total >= 2 && total < SO_MAX_SCATTERS && reel < SO_REELS - 1) {
        NSInteger level = MIN(3, total - 1);
        [self after:(here ? 0.3 + here * 0.1 : 0) do:^{ [self.audio startDrumRollLevel:level]; }];
    }
    if (total == SO_MAX_SCATTERS && here > 0) {
        [self.audio stopDrumRoll];
        [self after:0.3 + here * 0.17 do:^{ [self celebrateHats:SO_MAX_SCATTERS]; }];
    }
    if (reel == SO_REELS - 1) {
        NSUInteger finishGen = _winGen; [self after:(here ? 0.45 + here * 0.17 : 0.3) do:^{ if (finishGen == self->_winGen) [self finishSpin]; }];
    }
}

- (void)finishSpin {
    if (_spinSettled) return;
    _spinSettled = YES;
    [self.audio stopDrumRoll];
    _reelsMoving = NO;
    [self layoutReelsIfNeeded];
    NSDictionary *res = self.result;
    BOOL free = _spinFree;
    NSInteger awarded = SOInteger(res[@"free_spins_awarded"]);
    NSInteger balance = SOInteger(res[@"balance"]);
    _lastAwarded = awarded;
    _freeRemaining = SOInteger(res[@"free_spins_remaining"]);
    _pickPending = SOBool(res[@"pick_pending"]);
    if (free) {
        _bonusTotal = SOInteger(res[@"bonus_total"]);
    } else if (awarded > 0) {
        _bonusLines = _lines; _bonusBet = [self betPerLine]; _bonusMult = 0; _bonusTotal = 0;
    }
    if ([res[@"balance"] isKindOfClass:NSNumber.class]) {
        [EZEntitlementManager.shared applyKnownBalance:balance];
    } else {
        // Valid grid but no usable balance in the response: a missing key
        // must not be applied as a zero balance — re-sync after this spin.
        _balanceResyncNeeded = YES;
    }

    NSTimeInterval wait = 0;
    if (awarded > 0) {
        // The bonus launches: the supplied shuttle recording replaces the
        // synthesized fanfare at the trigger (3+ warp stars, retriggers in
        // free spins included). Four stars keep their crash under it; five
        // already fired the alarm celebration as the last reel landed, so
        // the launch layers over that instead of celebrating twice. The
        // fanfare still punctuates the card pick and big wins below.
        if (_hatTotal >= 4 && _hatTotal < SO_MAX_SCATTERS) [self.audio playCrash];
        [self.audio playBonusLaunch];
        if (_hatTotal < SO_MAX_SCATTERS) [self celebrateHats:_hatTotal];
    } else if (_hatTotal == 2) {
        [self.audio playNearMissSigh];
    }
    // Ordinary settled spin: the payout is already credited, so SPIN
    // re-enables right now, while the win lines are still celebrating.
    // Tapping it starts the next spin and cancels the presentation
    // (beginSpinFree bumps _winGen). Bonus/pick/free-spin sequences
    // keep their lockout below.
    if (!free && awarded == 0 && !_pickPending && _freeRemaining == 0 && [res[@"balance"] isKindOfClass:NSNumber.class]) {
        _winFromBalance = _balance; _winFromSet = YES;
        _balance = balance;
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
    wait = MAX(0, _celebrationEnd - CACurrentMediaTime());
    NSUInteger winGen = _winGen;
    [self after:wait + 0.15 do:^{
        if (winGen != self->_winGen) return;
        [self presentWinsThen:^{ [self afterSpin]; }];
    }];
}

- (void)afterSpin {
    BOOL triggered = _lastAwarded > 0;
    if (_spinFree) {
        if (_freeRemaining > 0) {
            if (triggered) {
                [self setMessage:[NSString stringWithFormat:SOLoc(@"BRSlot.SO.MoreSpins", NSLocalizedString(@"BRStarlightOdysseySlot.LdMoreFreeSpins", nil)), (long)_lastAwarded] highlight:YES];
            }
            [self refreshBanner];
            [self after:triggered ? 1.7 : 0.9 do:^{ [self beginSpinFree:YES]; }];
        } else {
            [self showSummary];
        }
        return;
    }
    if (triggered) {
        [self highlightHatsSticky];
        [self enterBonusMode];
        [self after:0.7 do:^{ [self presentCardPick]; }];
        return;
    }
    _busy = NO;
    [self updateControls];
    if (_statusDropped) { _statusDropped = NO; [self refreshState]; }
    else if (_balanceResyncNeeded) { _balanceResyncNeeded = NO; [self checkBalanceSilently]; }
    if (_autoSpin) {
        [self after:0.45 do:^{ [self autoSpinNext]; }];
        return;
    }
    if (_balance <= 0) [self after:0.5 do:^{ [self showCoinStore]; }];
}

#pragma mark Wins and highlights

static NSArray<UIColor *> *SOLineColors(void) {
    return @[SOC(0xFFD60A), SOC(0x30D158), SOC(0x64D2FF), SOC(0xFF453A), SOC(0xBF5AF2), SOC(0xFF9F0A), SOC(0x5E5CE6), SOC(0xFF375F), SOC(0xA7F432), SOC(0x00C7BE), SOC(0xFFD6A5), SOC(0xFF6482)];
}

- (void)clearHighlights {
    for (NSInteger r = 0; r < SO_REELS; r++) {
        for (UIView *mark in self.highlights[r]) { mark.hidden = YES; [mark.layer removeAnimationForKey:@"gmPulse"]; }
        // Remove only the win-celebration animations. Removing every
        // animation also killed the Warp Star's animated-image pulse
        // on landed scatters, leaving it frozen after the first win.
        for (UIImageView *cell in self.stripCells[r]) {
            [cell.layer removeAnimationForKey:@"winSizePulse"];
            [cell.layer removeAnimationForKey:@"winYRock"];
            cell.transform = CGAffineTransformIdentity;
        }
    }
}

- (void)lightCellAtReel:(NSInteger)reel row:(NSInteger)row color:(UIColor *)color pulse:(BOOL)pulse {
    UIView *mark = self.highlights[reel][row];
    mark.hidden = NO;
    mark.layer.borderColor = color.CGColor;
    mark.backgroundColor = [color colorWithAlphaComponent:.22];
    if (pulse) {
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @1; fade.toValue = @0.45; fade.duration = 0.55; fade.autoreverses = YES; fade.repeatCount = HUGE_VALF;
        [mark.layer addAnimation:fade forKey:@"gmPulse"];
        UIImageView *cell = self.stripCells[reel][1 + row];
        if (UIAccessibilityIsReduceMotionEnabled()) {
            [UIView animateWithDuration:0.18 animations:^{ cell.transform = CGAffineTransformMakeScale(1.1, 1.1); }];
        } else {
            // The winning symbol celebrates the way Classic and Penny do:
            // a looping size pulse, staggered down the line, with a
            // Y-axis rock so the symbol tips toward and away from the
            // player. clearHighlights removes both animations.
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

- (void)highlightHatsSticky {
    for (NSInteger r = 0; r < SO_REELS; r++)
        for (NSInteger row = 0; row < SO_ROWS; row++)
            if (_grid[r][row] == SOSymbolHat) [self lightCellAtReel:r row:row color:SOGold() pulse:YES];
}

- (void)presentWinsThen:(dispatch_block_t)completion {
    NSUInteger winGen = _winGen;
    NSDictionary *res = self.result;
    NSInteger payout = SOInteger(res[@"payout"]);
    NSInteger balance = SOInteger(res[@"balance"]);
    NSInteger bet = SOInteger(res[@"bet_per_line"]) ?: 1;
    NSInteger lines = SOInteger(res[@"lines"]) ?: 1;
    NSInteger fromBalance = _winFromSet ? _winFromBalance : _balance;
    _winFromSet = NO;
    // A missing/invalid balance keeps the current display instead of
    // counting down to a phantom zero; finishSpin flags a re-sync.
    NSInteger shownBalance = [res[@"balance"] isKindOfClass:NSNumber.class] ? balance : fromBalance;
    _balance = shownBalance;
    NSArray *winners = [res[@"winning_lines"] isKindOfClass:NSArray.class] ? res[@"winning_lines"] : @[];
    if (payout <= 0) {
        [self refreshLabels];
        [self setMessage:_spinFree ? SOLoc(@"BRSlot.SO.FreeNoWin", NSLocalizedString(@"BRStarlightOdysseySlot.FreeSpinNoWin", nil))
                                   : [NSString stringWithFormat:SOLoc(@"BRSlot.SO.NoWin", @"No win · −%ld coins"), (long)_spinWager] highlight:NO];
        [self after:_spinFree ? 0.5 : 0.2 do:^{ if (winGen == self->_winGen) completion(); }];
        return;
    }
    if (SOBool(res[@"is_jackpot"])) {
        [BRSlotCelebration celebrateJackpotInView:self.view payout:payout totalBet:MAX(1, lines * bet)];
        [self.winGIF captureCelebration];
        [self.audio playBonusFanfare];
    } else if ([BRSlotCelebration celebrateBigWinInView:self.view payout:payout totalBet:MAX(1, lines * bet)]) {
        [self.winGIF captureCelebration];
        [self.audio playBonusFanfare];
    }
    [self.audio playWinForPayoutRatio:(double)payout / (double)MAX(1, lines * bet)];
    // The longest moon line picks the supplied recording: three or four
    // across plays the short one, five across the long one, once for
    // the spin however many moon lines landed. Nothing is replaced or
    // removed, and it layers over any rocket or satellite recording.
    NSInteger moonMatches = 0;
    for (id entry in winners) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *line = entry;
        if ([line[@"symbol"] isEqual:@"moon"]) moonMatches = MAX(moonMatches, SOInteger(line[@"matches"]));
    }
    if (moonMatches >= 5) [self.audio playMoonHit];
    else if (moonMatches >= 3) [self.audio playMoonShort];
    [BRSlotChrome presentWinCountUpInView:self.view overView:self.machine title:NSLocalizedString(@"BRSlot.Win.Winner", nil) amount:payout];
    // Rockets on a winning payline play the supplied launch recording
    // over the fanfare and win sound above, once for the spin however
    // many rocket lines landed. Nothing is replaced or removed.
    BOOL rocketLaunch = NO;
    for (id entry in winners) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *line = entry;
        if ([line[@"symbol"] isEqual:@"rocket"]) { rocketLaunch = YES; break; }
    }
    if (rocketLaunch) {
        [self.audio playRocketLaunch];
        [self launchWinningRockets:winners];
    }
    // Satellites on a winning payline play the supplied radio recording
    // over the fanfare and win sound above, once for the spin however
    // many satellite lines landed. The longest satellite line sets the
    // trim: three seconds for three, four for four, five for five,
    // fading out at the end. It coexists with the rocket and moon
    // recordings: none of them stops another.
    NSInteger satelliteMatches = 0;
    for (id entry in winners) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *line = entry;
        if ([line[@"symbol"] isEqual:@"satellite"]) satelliteMatches = MAX(satelliteMatches, SOInteger(line[@"matches"]));
    }
    if (satelliteMatches >= 3) [self.audio playSatelliteRadioForMatches:satelliteMatches];
    [self countLabel:self.winLabel from:0 to:payout duration:0.55 formatter:^NSString *(NSInteger v) { return SONum(v); }];
    [self countLabel:self.balanceLabel from:fromBalance to:shownBalance duration:0.55 formatter:^NSString *(NSInteger v) {
        return [NSString stringWithFormat:SOLoc(@"BRSlot.Balance.Value", NSLocalizedString(@"BRStarlightOdysseySlot.LdEzCoins", nil)), EZCommaBalance(v)];
    }];
    [self setMessage:[NSString stringWithFormat:SOLoc(@"BRSlot.SO.WonCoins", NSLocalizedString(@"BRStarlightOdysseySlot.WonLdCoins", nil)), (long)payout] highlight:YES];

    NSArray<UIColor *> *palette = SOLineColors();
    NSTimeInterval per = _spinFree ? 0.55 : 0.7;
    BOOL oneByOne = winners.count <= 3;
    for (NSUInteger i = 0; i < winners.count; i++) {
        NSDictionary *line = winners[i];
        if (![line isKindOfClass:NSDictionary.class]) continue;
        NSArray *rows = [line[@"rows"] isKindOfClass:NSArray.class] ? line[@"rows"] : @[];
        NSInteger matches = MIN(5, MAX(0, SOInteger(line[@"matches"])));
        NSInteger lineIndex = MAX(0, SOInteger(line[@"index"]));
        UIColor *color = palette[lineIndex % (NSInteger)palette.count];
        NSString *symbolName = [line[@"symbol"] isKindOfClass:NSString.class] ? line[@"symbol"] : @"";
        NSString *detail = [NSString stringWithFormat:SOLoc(@"BRSlot.SO.WinLine", @"Line %ld · %ld× %@ · +%@"),
                            (long)(lineIndex + 1), (long)matches,
                            [BRStarlightOdysseyArt nameForSymbol:(SOSymbol)MAX(0, MIN(SOSymbolHat, (NSInteger)[SOSymbolNames() indexOfObject:symbolName]))],
                            SONum(SOInteger(line[@"coins"]))];
        void (^show)(void) = ^{
            if (winGen != self->_winGen) return;
            if (oneByOne) [self clearHighlights];
            for (NSInteger col = 0; col < matches && col < (NSInteger)rows.count; col++) {
                NSInteger row = SOInteger(rows[col]);
                if (row >= 0 && row < SO_ROWS) [self lightCellAtReel:col row:row color:color pulse:YES];
            }
            if (oneByOne) [self setMessage:detail highlight:YES];
        };
        if (oneByOne) [self after:i * per do:show]; else show();
    }
    if (!oneByOne) {
        for (UIView *mark in [self.highlights valueForKeyPath:@"@unionOfArrays.self"]) (void)mark;
    }
    NSTimeInterval total = oneByOne ? MAX(0.9, winners.count * per + 0.2) : 1.2;
    [self after:total do:^{
        if (winGen != self->_winGen) return;
        if (self->_lastAwarded <= 0) [self clearHighlights];   // keep hats lit if a bonus follows
        else { [self clearHighlights]; }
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

#pragma mark Rocket launch

/// Winning rockets turn nose-up and launch off the top of the screen,
/// fire and smoke behind them, starting with the launch recording in
/// presentWinsThen:. The rocket art is drawn nose-up then tilted 38
/// degrees clockwise (DrawRocket), so straight up is a -38 degree turn.
/// Only cells on a winning rocket payline fly: the same rows/matches the
/// win highlight lights, checked against the landed grid. Clones fly in
/// an overlay above the board so nothing clips them on the way out, the
/// originals hide while their clone is away (the tile background stays;
/// the clone is a transparent-background cutout, so no square flies), and the
/// whole thing is fire-and-forget — count-up, celebration and SPIN
/// never wait on it,
/// and a new spin, leaving, rotation or Reduce Motion cancels it flat.
/// Reduce Motion keeps the normal win highlight and the recording only.
- (void)launchWinningRockets:(NSArray *)winners {
    if (UIAccessibilityIsReduceMotionEnabled() || _leaving || !self.view.window) return;
    if (self.reelViews.count != SO_REELS || _cellSize < 10) return;
    NSMutableArray<NSNumber *> *cells = [NSMutableArray array];
    for (id entry in winners) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *line = entry;
        if (![line[@"symbol"] isEqual:@"rocket"]) continue;
        NSArray *rows = [line[@"rows"] isKindOfClass:NSArray.class] ? line[@"rows"] : @[];
        NSInteger matches = MIN(SO_REELS, MAX(0, SOInteger(line[@"matches"])));
        for (NSInteger col = 0; col < matches && col < (NSInteger)rows.count; col++) {
            NSInteger row = SOInteger(rows[col]);
            if (row < 0 || row >= SO_ROWS) continue;
            if (_grid[col][row] != SOSymbolRocket) continue;
            NSNumber *key = @(col * SO_ROWS + row);
            if (![cells containsObject:key]) [cells addObject:key];
        }
    }
    if (!cells.count) return;
    [cells sortUsingSelector:@selector(compare:)];   // left to right, for the stagger
    [self cancelRocketLaunchAnimated:NO];
    NSUInteger gen = ++_rocketLaunchGen;
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.userInteractionEnabled = NO;
    [self.view addSubview:overlay];
    self.rocketLaunchOverlay = overlay;
    _rocketLaunchViewSize = self.view.bounds.size;
    self.rocketLaunchHiddenCells = [NSMutableArray array];
    CGFloat s = _cellSize;
    NSTimeInterval longest = 0;
    for (NSUInteger i = 0; i < cells.count; i++) {
        NSInteger col = cells[i].integerValue / SO_ROWS;
        NSInteger row = cells[i].integerValue % SO_ROWS;
        UIImageView *original = self.stripCells[col][1 + row];
        CGRect slot = [self.reelViews[col] convertRect:CGRectMake(0, row * s, s, s) toView:self.view];
        CGRect frame = CGRectInset(slot, s * 0.05, s * 0.05);
        CGFloat w = frame.size.width, h = frame.size.height;
        NSTimeInterval delay = MIN(i, (NSUInteger)6) * 0.07;   // slight stagger, one launch
        NSTimeInterval turn = 0.42;                             // anticipation + turn nose-up
        CGFloat distance = CGRectGetMidY(frame) + h * 1.7;      // centre ends fully off the top, exhaust too
        NSTimeInterval flight = MAX(0.8, MIN(1.25, distance / 620.0));

        // Smoke first, then additive fire, then the rocket over both.
        // The emitters live in overlay space and their position rides
        // the same path as the rocket, so particles already born stay
        // behind as a trail instead of following it rigidly.
        CGPoint nozzle = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame) + h * 0.42);
        CAEmitterLayer *smoke = [CAEmitterLayer layer];
        smoke.frame = overlay.bounds;
        smoke.emitterPosition = nozzle;
        smoke.emitterShape = kCAEmitterLayerPoint;
        smoke.birthRate = 0;
        CAEmitterCell *smokeCell = [CAEmitterCell emitterCell];
        smokeCell.contents = (id)SOSoftDiscImage().CGImage;
        smokeCell.color = [UIColor colorWithRed:.72 green:.74 blue:.82 alpha:.5].CGColor;
        smokeCell.birthRate = 30;
        smokeCell.lifetime = 1.15;
        smokeCell.velocity = 120;
        smokeCell.velocityRange = 45;
        smokeCell.emissionLongitude = M_PI_2;   // straight down, behind the rocket
        smokeCell.emissionRange = 0.55;
        smokeCell.yAcceleration = -170;         // billows back up as it spreads
        smokeCell.scale = 0.5;
        smokeCell.scaleRange = 0.25;
        smokeCell.scaleSpeed = 1.15;            // puffs grow as they linger
        smokeCell.alphaSpeed = -0.42;
        smoke.emitterCells = @[smokeCell];
        [overlay.layer addSublayer:smoke];

        CAEmitterLayer *fire = [CAEmitterLayer layer];
        fire.frame = overlay.bounds;
        fire.emitterPosition = nozzle;
        fire.emitterShape = kCAEmitterLayerPoint;
        fire.renderMode = kCAEmitterLayerAdditive;
        fire.birthRate = 0;
        NSMutableArray<CAEmitterCell *> *fireCells = [NSMutableArray array];
        struct { uint32_t hex; CGFloat alpha, rate, life, velocity, scale; } flames[] = {
            {0xFF5A1F, .85, 80, .45, 270, .5},
            {0xFFB02E, .9, 55, .34, 350, .38},
            {0xFFF3A0, .95, 35, .24, 440, .26},
        };
        for (NSUInteger f = 0; f < sizeof(flames) / sizeof(flames[0]); f++) {
            CAEmitterCell *cell = [CAEmitterCell emitterCell];
            cell.contents = (id)SOSoftDiscImage().CGImage;
            cell.color = [SOC(flames[f].hex) colorWithAlphaComponent:flames[f].alpha].CGColor;
            cell.birthRate = flames[f].rate;
            cell.lifetime = flames[f].life;
            cell.velocity = flames[f].velocity;
            cell.velocityRange = 60;
            cell.emissionLongitude = M_PI_2;
            cell.emissionRange = 0.32;
            cell.scale = flames[f].scale;
            cell.scaleRange = 0.15;
            cell.scaleSpeed = -0.9;
            cell.alphaSpeed = -2.0;
            [fireCells addObject:cell];
        }
        fire.emitterCells = fireCells;
        [overlay.layer addSublayer:fire];

        UIView *rocket = [[UIView alloc] initWithFrame:frame];
        rocket.userInteractionEnabled = NO;
        UIImageView *exhaust = [[UIImageView alloc] initWithImage:SOExhaustFlameImage()];
        exhaust.frame = CGRectMake(w * 0.22, h * 0.76, w * 0.56, h * 1.05);
        exhaust.contentMode = UIViewContentModeScaleToFill;
        exhaust.alpha = 0;
        exhaust.layer.anchorPoint = CGPointMake(0.5, 0.06);   // flicker grows from the nozzle
        exhaust.center = CGPointMake(w / 2, h * 0.82);
        exhaust.layer.shadowColor = SOC(0xFF7A1A).CGColor;
        exhaust.layer.shadowOpacity = .9;
        exhaust.layer.shadowRadius = 16;
        exhaust.layer.shadowOffset = CGSizeMake(0, 8);
        [rocket addSubview:exhaust];
        // Transparent-background cutout: only the rocket flies, never
        // its tile square. The cell's tile background and win highlight
        // stay on the board — only the original glyph hides while its
        // clone is away. The drawn symbol is the fallback if the
        // bundled cutout is ever missing.
        UIImageView *body = [[UIImageView alloc] initWithImage:
            [BRStarlightOdysseyArt rocketCutoutImage] ?:
            [BRStarlightOdysseyArt imageForSymbol:SOSymbolRocket size:frame.size]];
        body.frame = rocket.bounds;
        body.contentMode = UIViewContentModeScaleAspectFit;
        [rocket addSubview:body];
        [overlay addSubview:rocket];
        original.hidden = YES;
        [self.rocketLaunchHiddenCells addObject:original];

        CFTimeInterval start = CACurrentMediaTime() + delay;
        // Ignition: exhaust catches, rumble shake while it turns.
        [UIView animateWithDuration:0.18 delay:delay options:UIViewAnimationOptionCurveEaseOut
                         animations:^{ exhaust.alpha = 1; } completion:nil];
        CABasicAnimation *flicker = [CABasicAnimation animationWithKeyPath:@"transform.scale.y"];
        flicker.fromValue = @0.92;
        flicker.toValue = @1.22;
        flicker.duration = 0.09;
        flicker.autoreverses = YES;
        flicker.repeatCount = HUGE_VALF;
        flicker.beginTime = start;
        [exhaust.layer addAnimation:flicker forKey:@"soExhaustFlicker"];
        CAKeyframeAnimation *shake = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
        shake.values = @[@0, @-1.6, @1.6, @-1.2, @1.2, @-0.7, @0];
        shake.duration = turn;
        shake.beginTime = start;
        [rocket.layer addAnimation:shake forKey:@"soLaunchShake"];
        CAKeyframeAnimation *crouch = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.y"];
        crouch.values = @[@0, @2.5, @3, @1, @0];
        crouch.duration = turn;
        crouch.beginTime = start;
        [rocket.layer addAnimation:crouch forKey:@"soLaunchCrouch"];
        // Turn straight up: the art's nose sits 38 degrees clockwise
        // of up, so the shortest way to nose-up is 38 degrees back.
        [UIView animateWithDuration:turn delay:delay
                            options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionAllowUserInteraction
                         animations:^{ rocket.transform = CGAffineTransformMakeRotation(-38.0 * M_PI / 180.0); }
                         completion:nil];
        // Launch: accelerating keyframes (distance grows quadratically)
        // off the board and off the top of the screen. The emitters
        // ride the identical path from the nozzle.
        NSArray<NSNumber *> *fractions = @[@0, @0.09, @0.30, @0.60, @1];
        NSArray<NSNumber *> *keyTimes = @[@0, @0.25, @0.5, @0.75, @1];
        NSMutableArray<NSValue *> *rocketPath = [NSMutableArray array];
        NSMutableArray<NSValue *> *nozzlePath = [NSMutableArray array];
        for (NSNumber *fraction in fractions) {
            CGFloat rise = distance * fraction.doubleValue;
            [rocketPath addObject:[NSValue valueWithCGPoint:CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame) - rise)]];
            [nozzlePath addObject:[NSValue valueWithCGPoint:CGPointMake(nozzle.x, nozzle.y - rise)]];
        }
        CAKeyframeAnimation *liftoff = [CAKeyframeAnimation animationWithKeyPath:@"position"];
        liftoff.values = rocketPath;
        liftoff.keyTimes = keyTimes;
        liftoff.duration = flight;
        liftoff.beginTime = start + turn;
        liftoff.fillMode = kCAFillModeForwards;
        liftoff.removedOnCompletion = NO;
        [rocket.layer addAnimation:liftoff forKey:@"soLaunchFlight"];
        for (CAEmitterLayer *emitter in @[smoke, fire]) {
            CAKeyframeAnimation *ride = [CAKeyframeAnimation animationWithKeyPath:@"emitterPosition"];
            ride.values = nozzlePath;
            ride.keyTimes = keyTimes;
            ride.duration = flight;
            ride.beginTime = start + turn;
            ride.fillMode = kCAFillModeForwards;
            ride.removedOnCompletion = NO;
            [emitter addAnimation:ride forKey:@"soLaunchEmitterRide"];
        }
        // Emitters ignite with the turn and cut out as the rocket
        // leaves the top; born particles finish their own lifetimes.
        __weak typeof(self) weakSelf = self;
        [self after:delay do:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || gen != self->_rocketLaunchGen) return;
            smoke.birthRate = 1;
            fire.birthRate = 1;
        }];
        [self after:delay + turn + flight do:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || gen != self->_rocketLaunchGen) return;
            smoke.birthRate = 0;
            fire.birthRate = 0;
        }];
        longest = MAX(longest, delay + turn + flight);
    }
    // Smoke outlives the flight by about a second; then the board
    // quietly gets its rockets back.
    __weak typeof(self) weakSelf = self;
    [self after:longest + 1.25 do:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || gen != self->_rocketLaunchGen) return;
        [self cancelRocketLaunchAnimated:YES];
    }];
}

/// Ends any rocket flight now: overlay (clones, fire, smoke) goes away
/// and the original cells come back — faded in after a natural flight,
/// instantly when a spin, rotation, leaving or Reduce Motion cuts it.
- (void)cancelRocketLaunchAnimated:(BOOL)animated {
    _rocketLaunchGen++;
    [self.rocketLaunchOverlay removeFromSuperview];
    self.rocketLaunchOverlay = nil;
    for (UIImageView *cell in self.rocketLaunchHiddenCells) {
        if (animated) {
            cell.alpha = 0;
            cell.hidden = NO;
            [UIView animateWithDuration:0.3 animations:^{ cell.alpha = 1; }];
        } else {
            cell.alpha = 1;
            cell.hidden = NO;
        }
    }
    self.rocketLaunchHiddenCells = nil;
}

#pragma mark Hat effects

- (void)pulseHatAtReel:(NSInteger)reel row:(NSInteger)row {
    CGFloat s = _cellSize;
    UIView *reelView = self.reelViews[reel];
    CGRect slot = [reelView convertRect:CGRectMake(0, row * s, s, s) toView:self.machine];
    CGRect frame = CGRectInset(slot, s * 0.05, s * 0.05);
    UIImageView *copy = [[UIImageView alloc] initWithImage:[BRStarlightOdysseyArt imageForSymbol:SOSymbolHat size:frame.size]];
    copy.frame = frame;
    copy.layer.shadowColor = SOC(0xFFD86B).CGColor;
    copy.layer.shadowOpacity = 1; copy.layer.shadowRadius = 14; copy.layer.shadowOffset = CGSizeZero;
    UIView *ring = [[UIView alloc] initWithFrame:CGRectMake(0, 0, slot.size.width, slot.size.width)];
    ring.center = CGPointMake(CGRectGetMidX(slot), CGRectGetMidY(slot));
    ring.layer.cornerRadius = slot.size.width / 2;
    ring.layer.borderWidth = 3;
    ring.layer.borderColor = SOC(0xFFD86B).CGColor;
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

/// The bonus Warp Stars themselves celebrate: each one grows and rises
/// slowly out of its cell, stops and hangs there, spins twice around its
/// vertical axis like a coin, and — once the bonus announcement has had
/// its moment — shoots off the top of the screen. Returns when the
/// announcement should appear; the flight is fire-and-forget from there,
/// so settlement and free-spins entry keep their existing timing (the
/// celebration wait in finishSpin already covers the whole sequence).
/// Reduce Motion (or no resolvable cells) returns 0: banner right away,
/// exactly as before.
- (NSTimeInterval)launchScatterCelebration {
    if (UIAccessibilityIsReduceMotionEnabled() || _leaving || !self.view.window) return 0;
    if (self.reelViews.count != SO_REELS || _cellSize < 10) return 0;
    NSMutableArray<NSNumber *> *cells = [NSMutableArray array];
    for (NSInteger col = 0; col < SO_REELS; col++) {
        for (NSInteger row = 0; row < SO_ROWS; row++) {
            if (_grid[col][row] == SOSymbolHat) [cells addObject:@(col * SO_ROWS + row)];
        }
    }
    if (cells.count < 3) return 0;
    [self cancelScatterFlightAnimated:NO];
    NSUInteger gen = ++_scatterFlightGen;
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.userInteractionEnabled = NO;
    // Under the announcement banner, over the board: the stars rise and
    // spin in full view, then shoot out from behind the banner.
    if (self.celebrationOverlay) [self.view insertSubview:overlay belowSubview:self.celebrationOverlay];
    else [self.view addSubview:overlay];
    self.scatterFlightOverlay = overlay;
    _scatterFlightViewSize = self.view.bounds.size;
    self.scatterFlightHiddenCells = [NSMutableArray array];

    const NSTimeInterval rise = 0.95;       // grow + rise, slowly
    const NSTimeInterval pause = 0.20;      // hang there a beat
    const NSTimeInterval spin = 1.20;       // two turns around the Y axis
    const NSTimeInterval announceAt = rise + pause + spin;
    const NSTimeInterval shootAt = announceAt + 0.55;
    const NSTimeInterval shoot = 0.50;
    CGFloat s = _cellSize;
    CGFloat midX = self.view.bounds.size.width / 2;
    for (NSUInteger i = 0; i < cells.count; i++) {
        NSInteger col = cells[i].integerValue / SO_ROWS;
        NSInteger row = cells[i].integerValue % SO_ROWS;
        UIImageView *original = self.stripCells[col][1 + row];
        CGRect slot = [self.reelViews[col] convertRect:CGRectMake(0, row * s, s, s) toView:self.view];
        CGRect frame = CGRectInset(slot, s * 0.05, s * 0.05);
        // Container carries position and scale; the star inside carries
        // the Y-axis turn, so the two transforms never fight.
        UIView *carrier = [[UIView alloc] initWithFrame:frame];
        carrier.userInteractionEnabled = NO;
        UIImageView *star = [[UIImageView alloc] initWithImage:[BRStarlightOdysseyArt imageForSymbol:SOSymbolHat size:frame.size]];
        star.frame = carrier.bounds;
        star.layer.shadowColor = SOC(0xFFD86B).CGColor;
        star.layer.shadowOpacity = 1; star.layer.shadowRadius = 16; star.layer.shadowOffset = CGSizeZero;
        // Perspective so the Y spin reads as a coin turning in space,
        // not a flat squash.
        CATransform3D perspective = CATransform3DIdentity;
        perspective.m34 = -1.0 / 420.0;
        star.layer.transform = perspective;
        [carrier addSubview:star];
        [overlay addSubview:carrier];
        original.hidden = YES;
        [self.scatterFlightHiddenCells addObject:original];

        NSTimeInterval delay = MIN(i, (NSUInteger)4) * 0.06;   // slight stagger, one gesture
        CGPoint home = carrier.center;
        CGPoint risen = CGPointMake(home.x, home.y - s * 0.85);
        // Grow and rise slowly, easing out into the hang.
        [UIView animateWithDuration:rise delay:delay
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
                             carrier.center = risen;
                             carrier.transform = CGAffineTransformMakeScale(1.55, 1.55);
                         } completion:nil];
        // Stop, then two full turns around the vertical axis.
        CABasicAnimation *turn = [CABasicAnimation animationWithKeyPath:@"transform.rotation.y"];
        turn.fromValue = @0;
        turn.toValue = @(M_PI * 4);            // a couple of times around
        turn.duration = spin;
        turn.beginTime = CACurrentMediaTime() + delay + rise + pause;
        turn.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        turn.fillMode = kCAFillModeBackwards;
        [star.layer addAnimation:turn forKey:@"soScatterYSpin"];
        // Announcement lands, then the stars shoot off the top, fanning
        // slightly outward from the middle of the screen as they go.
        CGFloat fan = (home.x - midX) * 0.35;
        CGPoint exit = CGPointMake(risen.x + fan, -frame.size.height * 1.6);
        [UIView animateWithDuration:shoot delay:shootAt + delay
                            options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
                             carrier.center = exit;
                             carrier.transform = CGAffineTransformMakeScale(1.15, 1.15);
                             carrier.alpha = 0.15;
                         } completion:nil];
    }
    // Once they are gone the board quietly gets its stars back.
    __weak typeof(self) weakSelf = self;
    [self after:shootAt + shoot + 0.35 do:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || gen != strongSelf->_scatterFlightGen) return;
        [strongSelf cancelScatterFlightAnimated:YES];
    }];
    return announceAt;
}

/// Ends any Warp Star flight now: overlay goes away and the original
/// cells come back — faded in after a natural flight, instantly when a
/// spin, rotation, leaving or Reduce Motion cuts it.
- (void)cancelScatterFlightAnimated:(BOOL)animated {
    _scatterFlightGen++;
    [self.scatterFlightOverlay removeFromSuperview];
    self.scatterFlightOverlay = nil;
    for (UIImageView *cell in self.scatterFlightHiddenCells) {
        if (animated) {
            cell.alpha = 0;
            cell.hidden = NO;
            [UIView animateWithDuration:0.3 animations:^{ cell.alpha = 1; }];
        } else {
            cell.alpha = 1;
            cell.hidden = NO;
        }
    }
    self.scatterFlightHiddenCells = nil;
}

/// 3 or 4 hats: the stars grow, rise, spin and shoot off around the
/// banner and a short confetti burst. 5 hats: alarm, flashing light,
/// shaking cabinet, swinging bells and a long confetti shower.
- (void)celebrateHats:(NSInteger)hats {
    NSTimeInterval duration = hats >= 5 ? 5.6 : hats == 4 ? 4.3 : 3.9;
    NSTimeInterval end = CACurrentMediaTime() + duration;
    if (end < _celebrationEnd - 0.2) return;           // already celebrating something bigger
    _celebrationEnd = end;
    if (hats >= 5) [self.audio playAlarmCelebration];
    UINotificationFeedbackGenerator *generator = [UINotificationFeedbackGenerator new];
    [generator notificationOccurred:UINotificationFeedbackTypeSuccess];

    [self.celebrationOverlay removeFromSuperview];
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.userInteractionEnabled = NO;
    [self.view addSubview:overlay];
    self.celebrationOverlay = overlay;
    CGFloat width = overlay.bounds.size.width;

    // The stars go first — grow, rise, hang, spin — and the bonus
    // announcement lands as they finish turning, before they shoot off.
    NSTimeInterval announceAt = [self launchScatterCelebration];
    __weak typeof(self) weakSelf = self;
    [self after:announceAt do:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.celebrationOverlay != overlay) return;
        UILabel *main = [UILabel new];
        main.text = [NSString stringWithFormat:SOLoc(@"BRSlot.SO.Hats", NSLocalizedString(@"BRStarlightOdysseySlot.LdWarpStars", nil)), (long)hats];
        main.font = [UIFont systemFontOfSize:hats >= 5 ? 40 : 34 weight:UIFontWeightBlack];
        main.textColor = SOC(0xFFE48F);
        main.textAlignment = NSTextAlignmentCenter;
        main.layer.shadowColor = SOC(0xD4161E).CGColor;
        main.layer.shadowOpacity = 1; main.layer.shadowRadius = 8; main.layer.shadowOffset = CGSizeZero;
        main.frame = CGRectMake(0, 0, width, 50);
        UILabel *sub = [UILabel new];
        sub.text = SOLoc(@"BRSlot.SO.HatsSub", NSLocalizedString(@"BRStarlightOdysseySlot.WarpDriveFreeSpinsUnlocked", nil));
        sub.font = [UIFont systemFontOfSize:15 weight:UIFontWeightHeavy];
        sub.textColor = UIColor.whiteColor;
        sub.textAlignment = NSTextAlignmentCenter;
        sub.frame = CGRectMake(0, 48, width, 22);
        UIView *banner = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 76)];
        banner.backgroundColor = [SOC(0x17174A) colorWithAlphaComponent:.9];
        banner.center = CGPointMake(width / 2, CGRectGetMidY([self.machine convertRect:self.machine.bounds toView:self.view]));
        [banner addSubview:main]; [banner addSubview:sub];
        [overlay addSubview:banner];
        banner.transform = CGAffineTransformMakeScale(0.3, 0.3);
        banner.alpha = 0;
        [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.55 initialSpringVelocity:0.8 options:0 animations:^{
            banner.transform = CGAffineTransformIdentity; banner.alpha = 1;
        } completion:^(BOOL f) {
            [UIView animateWithDuration:0.35 delay:0 options:UIViewAnimationOptionRepeat | UIViewAnimationOptionAutoreverse | UIViewAnimationOptionAllowUserInteraction animations:^{
                banner.transform = CGAffineTransformMakeScale(1.05, 1.05);
            } completion:nil];
        }];

        if (hats >= 5) {
            UIView *flash = [[UIView alloc] initWithFrame:overlay.bounds];
            flash.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            flash.alpha = 0.3;
            flash.backgroundColor = SOC(0xFF2A2A);
            [overlay insertSubview:flash atIndex:0];
            CABasicAnimation *strobe = [CABasicAnimation animationWithKeyPath:@"backgroundColor"];
            strobe.fromValue = (id)SOC(0xFF2A2A).CGColor; strobe.toValue = (id)SOC(0xFFC83A).CGColor;
            strobe.duration = 0.18; strobe.autoreverses = YES; strobe.repeatCount = HUGE_VALF;
            [flash.layer addAnimation:strobe forKey:@"gmStrobe"];

            CABasicAnimation *shake = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
            shake.fromValue = @-5; shake.toValue = @5; shake.duration = 0.05; shake.autoreverses = YES; shake.repeatCount = HUGE_VALF;
            [self.machine.layer addAnimation:shake forKey:@"gmShake"];
            [self after:duration do:^{ [self.machine.layer removeAnimationForKey:@"gmShake"]; }];

            CGFloat top = self.view.safeAreaInsets.top + 6;
            NSArray<NSNumber *> *xs = @[@(28), @(width - 28), @(width * 0.3), @(width * 0.7)];
            for (NSUInteger i = 0; i < xs.count; i++) {
                UILabel *bell = [UILabel new];
                bell.text = @"⭐";
                bell.font = [UIFont systemFontOfSize:i < 2 ? 46 : 38];
                [bell sizeToFit];
                bell.layer.anchorPoint = CGPointMake(0.5, 0);
                bell.center = CGPointMake(xs[i].doubleValue, top + (i < 2 ? 0 : 8));
                [overlay addSubview:bell];
                CABasicAnimation *swing = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
                swing.fromValue = @-0.5; swing.toValue = @0.5; swing.duration = 0.2 + 0.03 * i; swing.autoreverses = YES; swing.repeatCount = HUGE_VALF;
                [bell.layer addAnimation:swing forKey:@"gmSwing"];
            }
            [self startConfettiIn:overlay duration:4.2 intensity:1.0];
        } else {
            [self startConfettiIn:overlay duration:1.6 intensity:0.5];
        }
    }];
    [self after:duration do:^{
        [UIView animateWithDuration:0.35 animations:^{ overlay.alpha = 0; } completion:^(BOOL f) { [overlay removeFromSuperview]; }];
    }];
}

- (void)startConfettiIn:(UIView *)host duration:(NSTimeInterval)duration intensity:(CGFloat)intensity {
    CAEmitterLayer *emitter = [CAEmitterLayer layer];
    emitter.frame = host.bounds;
    emitter.emitterPosition = CGPointMake(host.bounds.size.width / 2, -12);
    emitter.emitterSize = CGSizeMake(host.bounds.size.width, 2);
    emitter.emitterShape = kCAEmitterLayerLine;
    emitter.renderMode = kCAEmitterLayerUnordered;
    NSMutableArray *cells = [NSMutableArray array];
    for (NSNumber *coin in @[@YES, @NO]) {
        CAEmitterCell *cell = [CAEmitterCell emitterCell];
        cell.contents = (id)SOParticleImage(coin.boolValue).CGImage;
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

#pragma mark Bonus mode

- (void)enterBonusMode {
    _bonusMode = YES;
    [self refreshLabels];
    [self refreshBanner];
    [self updateControls];
    [UIView animateWithDuration:0.4 animations:^{
        self.machine.layer.borderColor = SOC(0xFFE066).CGColor;
        self.machine.backgroundColor = SOC(0x2A1052);
    }];
    self.machine.layer.shadowOpacity = 0.85;
    self.background.gradientLayer.colors = @[(id)SOC(0x3B1470).CGColor, (id)SOC(0x0E0E32).CGColor];
    [self.audio startThemeBonus:YES];
}

- (void)exitBonusMode {
    _bonusMode = NO;
    [UIView animateWithDuration:0.4 animations:^{
        self.machine.layer.borderColor = SOGold().CGColor;
        self.machine.backgroundColor = SOC(0x12082E);
    }];
    self.machine.layer.shadowOpacity = self.vipMode ? .55 : 0;
    self.background.gradientLayer.colors = @[(id)SOC(0x2A0A4A).CGColor, (id)SOC(0x07071C).CGColor];
    [self.audio startThemeBonus:NO];
    [self refreshLabels];
    [self refreshBanner];
    [self updateControls];
}

#pragma mark Card pick

- (UIView *)makeCardAtIdentity:(NSInteger)identity size:(CGSize)size {
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size.width, size.height)];
    card.tag = identity;
    UIImageView *back = [[UIImageView alloc] initWithImage:[BRStarlightOdysseyArt cardBackWithSize:size]];
    back.frame = card.bounds;
    back.tag = 1;
    UIView *front = [[UIView alloc] initWithFrame:card.bounds];
    front.tag = 2;
    front.hidden = YES;
    front.layer.cornerRadius = 10;
    front.layer.borderWidth = 3;
    front.layer.borderColor = SOGold().CGColor;
    front.clipsToBounds = YES;
    SOGradientView *gold = [[SOGradientView alloc] initWithFrame:card.bounds];
    gold.gradientLayer.colors = @[(id)SOC(0xFFF3AE).CGColor, (id)SOC(0xE9B52A).CGColor, (id)SOC(0xB07A0C).CGColor];
    [front addSubview:gold];
    UILabel *value = [[UILabel alloc] initWithFrame:front.bounds];
    value.tag = 3;
    value.textAlignment = NSTextAlignmentCenter;
    value.font = [UIFont systemFontOfSize:size.width * 0.5 weight:UIFontWeightBlack];
    value.textColor = SOC(0x8E0F18);
    value.adjustsFontSizeToFitWidth = YES;
    [front addSubview:value];
    [card addSubview:back];
    [card addSubview:front];
    [self.pickCardBacks addObject:back];
    [self.pickCardFronts addObject:front];
    [self.pickCardValues addObject:value];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(cardTapped:)];
    [card addGestureRecognizer:tap];
    return card;
}

- (void)presentCardPick {
    [self.pickOverlay removeFromSuperview];
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithRed:.02 green:.02 blue:.09 alpha:.9];
    overlay.alpha = 0;
    [self.view addSubview:overlay];
    self.pickOverlay = overlay;
    _pickEnabled = NO; _pickInFlight = NO;
    CGFloat width = overlay.bounds.size.width, height = overlay.bounds.size.height;
    BOOL landscape = width > height;

    NSInteger spins = MAX(1, _freeRemaining);
    self.pickTitle = [[UILabel alloc] initWithFrame:CGRectMake(16, height * (landscape ? 0.06 : 0.16), width - 32, 44)];
    self.pickTitle.text = [NSString stringWithFormat:SOLoc(@"BRSlot.SO.Pick.Title", NSLocalizedString(@"BRStarlightOdysseySlot.LdFreeSpins", nil)), (long)spins];
    self.pickTitle.font = [UIFont systemFontOfSize:34 weight:UIFontWeightBlack];
    self.pickTitle.textColor = SOC(0xFFE48F);
    self.pickTitle.textAlignment = NSTextAlignmentCenter;
    self.pickSubtitle = [[UILabel alloc] initWithFrame:CGRectMake(16, CGRectGetMaxY(self.pickTitle.frame), width - 32, 30)];
    self.pickSubtitle.text = NSLocalizedString(@"BRStarlightOdysseySlot.ChooseYourWarpCard", nil);
    self.pickSubtitle.font = [UIFont systemFontOfSize:22 weight:UIFontWeightHeavy];
    self.pickSubtitle.textColor = SOGold();
    self.pickSubtitle.textAlignment = NSTextAlignmentCenter;
    self.pickPrompt = [[UILabel alloc] initWithFrame:CGRectMake(24, CGRectGetMaxY(self.pickSubtitle.frame) + 6, width - 48, 44)];
    self.pickPrompt.numberOfLines = 2;
    self.pickPrompt.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.pickPrompt.textColor = [UIColor colorWithWhite:1 alpha:.88];
    self.pickPrompt.textAlignment = NSTextAlignmentCenter;
    self.pickPrompt.text = SOLoc(@"BRSlot.SO.Pick.Shuffling", NSLocalizedString(@"BRStarlightOdysseySlot.Shuffling", nil));
    [overlay addSubview:self.pickTitle]; [overlay addSubview:self.pickSubtitle]; [overlay addSubview:self.pickPrompt];

    CGFloat cardWidth = MIN(104, (width - 72) / 3);
    if (landscape) cardWidth = MIN(cardWidth, height * 0.24);
    CGFloat cardHeight = cardWidth * 1.4;
    self.pickCards = [NSMutableArray array];
    self.pickCardBacks = [NSMutableArray array];
    self.pickCardFronts = [NSMutableArray array];
    self.pickCardValues = [NSMutableArray array];
    self.pickSlots = [NSMutableArray array];
    for (NSInteger i = 0; i < 3; i++) {
        _slotCenters[i] = CGPointMake(width / 2 + (i - 1) * (cardWidth + 14), height * (landscape ? 0.62 : 0.55));
        UIView *card = [self makeCardAtIdentity:i size:CGSizeMake(cardWidth, cardHeight)];
        card.center = CGPointMake(_slotCenters[i].x, -cardHeight);
        [overlay addSubview:card];
        [self.pickCards addObject:card];
        [self.pickSlots addObject:card];
        [UIView animateWithDuration:0.5 delay:0.12 * i usingSpringWithDamping:0.7 initialSpringVelocity:0 options:0 animations:^{
            card.center = self->_slotCenters[i];
        } completion:nil];
    }
    [UIView animateWithDuration:0.3 animations:^{ overlay.alpha = 1; }];
    [self.audio playBonusFanfare];
    [self after:1.1 do:^{ [self shuffleStep:0 of:11]; }];
}

/// Theatrical shuffle: the server decides what each card hides only when one
/// is picked, so the shuffle changes nothing about the odds.
- (void)shuffleStep:(NSInteger)step of:(NSInteger)total {
    if (!self.pickOverlay) return;
    if (step >= total) {
        _pickEnabled = YES;
        self.pickPrompt.text = SOLoc(@"BRSlot.SO.Pick.Prompt", NSLocalizedString(@"BRStarlightOdysseySlot.PickACardOneHidesYour", nil));
        return;
    }
    NSInteger a = arc4random_uniform(3);
    NSInteger b = (a + 1 + arc4random_uniform(2)) % 3;
    UIView *cardA = self.pickSlots[a], *cardB = self.pickSlots[b];
    self.pickSlots[a] = cardB;
    self.pickSlots[b] = cardA;
    NSTimeInterval duration = 0.34 - 0.18 * ((double)step / MAX(1, total - 1));
    CGPoint ca = _slotCenters[a], cb = _slotCenters[b];
    CGPoint mid = CGPointMake((ca.x + cb.x) / 2, (ca.y + cb.y) / 2);
    [self.pickOverlay bringSubviewToFront:cardA];
    [self.audio playCardFlip];
    [UIView animateKeyframesWithDuration:duration delay:0 options:UIViewKeyframeAnimationOptionCalculationModeLinear animations:^{
        [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:0.5 animations:^{
            cardA.center = CGPointMake(mid.x, mid.y - 30);
            cardB.center = CGPointMake(mid.x, mid.y + 30);
        }];
        [UIView addKeyframeWithRelativeStartTime:0.5 relativeDuration:0.5 animations:^{
            cardA.center = cb;
            cardB.center = ca;
        }];
    } completion:^(BOOL finished) {
        if (self->_leaving) return;
        [self shuffleStep:step + 1 of:total];
    }];
}

- (void)cardTapped:(UITapGestureRecognizer *)tap {
    if (!_pickEnabled || _pickInFlight || !tap.view) return;
    _pickInFlight = YES;
    NSInteger identity = tap.view.tag;
    [self.audio playCardPick];
    [self haptic:UIImpactFeedbackStyleMedium];
    self.pickPrompt.text = SOLoc(@"BRSlot.SO.Pick.Wait", NSLocalizedString(@"BRStarlightOdysseySlot.Opening", nil));
    [self request:@{@"action": @"pick", @"card": @(identity)} completion:^(NSDictionary *result, NSString *error, NSInteger status) {
        if (self->_leaving) return;
        NSArray *cards = result[@"cards"];
        if (error || ![cards isKindOfClass:NSArray.class] || cards.count != 3) {
            self->_pickInFlight = NO;
            if (status == 409) {                 // nothing to pick; re-sync and close
                [self closePickOverlayThen:^{ self->_busy = NO; [self refreshState]; }];
                return;
            }
            self.pickPrompt.text = SOLoc(@"BRSlot.SO.Pick.Retry", NSLocalizedString(@"BRStarlightOdysseySlot.CouldnTReachTheServerTap", nil));
            return;
        }
        self->_pickEnabled = NO;
        [self revealPick:result identity:identity];
    }];
}

- (void)revealPick:(NSDictionary *)result identity:(NSInteger)identity {
    NSArray *cards = result[@"cards"];
    NSInteger multiplier = SOInteger(result[@"multiplier"]);
    for (NSInteger i = 0; i < 3; i++) {
        self.pickCardValues[i].text = [NSString stringWithFormat:@"×%ld", (long)SOInteger(cards[i])];
    }
    // Flip via the direct back/front references, never viewWithTag: — each
    // card's own tag IS its identity (0/1/2) while its back/front subviews
    // use tags 1/2, so viewWithTag: matched the card itself first and only
    // the identity-0 card ever flipped correctly (the PR #143 bug).
    void (^flip)(NSInteger, BOOL) = ^(NSInteger i, BOOL dim) {
        UIView *card = self.pickCards[i];
        [UIView transitionWithView:card duration:0.45 options:UIViewAnimationOptionTransitionFlipFromLeft animations:^{
            self.pickCardBacks[i].hidden = YES;
            self.pickCardFronts[i].hidden = NO;
        } completion:nil];
        if (dim) [UIView animateWithDuration:0.3 delay:0.3 options:0 animations:^{ card.alpha = 0.5; } completion:nil];
    };
    UIView *picked = self.pickCards[identity];
    [self.pickOverlay bringSubviewToFront:picked];
    flip(identity, NO);
    [UIView animateWithDuration:0.45 animations:^{ picked.transform = CGAffineTransformMakeScale(1.18, 1.18); }];
    [self.audio playMultiplierReveal:multiplier];
    self.pickPrompt.text = [NSString stringWithFormat:SOLoc(@"BRSlot.SO.Pick.Result", NSLocalizedString(@"BRStarlightOdysseySlot.YourMultiplierLd", nil)), (long)multiplier];
    self.pickPrompt.textColor = SOC(0xFFE48F);
    self.pickPrompt.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBlack];
    NSTimeInterval delay = 0.8;
    for (NSInteger i = 0; i < 3; i++) {
        if (i == identity) continue;
        [self after:delay do:^{ flip(i, YES); }];
        delay += 0.35;
    }
    _bonusMult = multiplier;
    _pickPending = NO;
    [self after:delay + 1.1 do:^{
        [self closePickOverlayThen:^{
            [self refreshBanner];
            [self setMessage:[NSString stringWithFormat:SOLoc(@"BRSlot.SO.BonusStart", NSLocalizedString(@"BRStarlightOdysseySlot.LdFreeSpinsBegin", nil)), (long)multiplier] highlight:YES];
            [self after:0.9 do:^{ [self beginSpinFree:YES]; }];
        }];
    }];
}

- (void)closePickOverlayThen:(dispatch_block_t)completion {
    UIView *overlay = self.pickOverlay;
    [UIView animateWithDuration:0.35 animations:^{ overlay.alpha = 0; } completion:^(BOOL finished) {
        [overlay removeFromSuperview];
        if (self.pickOverlay == overlay) self.pickOverlay = nil;
        if (!self->_leaving) completion();
    }];
}

#pragma mark Bonus summary

- (void)showSummary {
    NSInteger total = _bonusTotal, mult = _bonusMult;
    [self.summaryOverlay removeFromSuperview];
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithRed:.02 green:.02 blue:.09 alpha:.88];
    overlay.alpha = 0;
    [self.view addSubview:overlay];
    self.summaryOverlay = overlay;
    CGFloat width = overlay.bounds.size.width, height = overlay.bounds.size.height;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, height * 0.30, width - 32, 44)];
    title.text = SOLoc(@"BRSlot.SO.Summary.Title", NSLocalizedString(@"BRStarlightOdysseySlot.FreeSpinsComplete", nil));
    title.font = [UIFont systemFontOfSize:26 weight:UIFontWeightBlack];
    title.textColor = SOC(0xFFE48F);
    title.textAlignment = NSTextAlignmentCenter;
    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(16, CGRectGetMaxY(title.frame) + 4, width - 32, 24)];
    sub.text = [NSString stringWithFormat:SOLoc(@"BRSlot.SO.Summary.Sub", NSLocalizedString(@"BRStarlightOdysseySlot.LdTotalWin", nil)), (long)MAX(1, mult)];
    sub.font = [UIFont systemFontOfSize:15 weight:UIFontWeightHeavy];
    sub.textColor = SOGold();
    sub.textAlignment = NSTextAlignmentCenter;
    UILabel *amount = [[UILabel alloc] initWithFrame:CGRectMake(16, CGRectGetMaxY(sub.frame) + 10, width - 32, 64)];
    amount.text = [NSString stringWithFormat:@"🪙 %@", SONum(0)];
    amount.font = [UIFont monospacedDigitSystemFontOfSize:48 weight:UIFontWeightBlack];
    amount.textColor = UIColor.whiteColor;
    amount.textAlignment = NSTextAlignmentCenter;
    amount.adjustsFontSizeToFitWidth = YES;
    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(16, CGRectGetMaxY(amount.frame) + 12, width - 32, 20)];
    hint.text = SOLoc(@"BRSlot.SO.Summary.Tap", NSLocalizedString(@"BRStarlightOdysseySlot.TapToContinue", nil));
    hint.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    hint.textColor = [UIColor colorWithWhite:1 alpha:.6];
    hint.textAlignment = NSTextAlignmentCenter;
    [overlay addSubview:title]; [overlay addSubview:sub]; [overlay addSubview:amount]; [overlay addSubview:hint];
    [overlay addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissSummary)]];
    [UIView animateWithDuration:0.35 animations:^{ overlay.alpha = 1; }];
    if (total > 0) {
        [self.audio playWinForPayoutRatio:30];
        [self countLabel:amount from:0 to:total duration:1.4 formatter:^NSString *(NSInteger v) { return [NSString stringWithFormat:@"🪙 %@", SONum(v)]; }];
        [self startConfettiIn:overlay duration:2.4 intensity:0.7];
    }
    [self after:5.0 do:^{ [self dismissSummary]; }];
}

- (void)dismissSummary {
    UIView *overlay = self.summaryOverlay;
    if (!overlay) return;
    self.summaryOverlay = nil;
    [UIView animateWithDuration:0.3 animations:^{ overlay.alpha = 0; } completion:^(BOOL finished) { [overlay removeFromSuperview]; }];
    _bonusMult = 0; _bonusTotal = 0; _freeRemaining = 0; _pickPending = NO;
    [self exitBonusMode];
    _busy = NO;
    _statusDropped = NO;
    _balanceResyncNeeded = NO;
    [self updateControls];
    [self setMessage:SOLoc(@"BRSlot.SO.Idle", NSLocalizedString(@"BRStarlightOdysseySlot.Match3OrMoreSymbolsFrom", nil)) highlight:NO];
    [self refreshState];
    if (_autoSpin) [self after:0.45 do:^{ [self autoSpinNext]; }];
}


- (BRWinGIFRecorder *)winGIF {
    if (!_winGIF) _winGIF = [[BRWinGIFRecorder alloc] initWithHostViewController:self fileBaseName:@"starlight-odyssey-big-win"];
    return _winGIF;
}

@end
