// BRPenguinParadeSlotViewController.m
// EZCompleteUI — Penguin Parade
//
// Client half of the `ez-penguin-parade-spin` edge function. The server owns
// the reels, every payout, the free-spin award roll, the x2/x3/x5 egg hatch and
// all EZ Coins; this screen renders what it is told and stages the drama:
//   - reels blur while the request is in flight, then land left to right
//   - each golden egg that lands rings the same bell one pentatonic step higher
//   - from the second egg a drum roll builds, and the remaining reels slow down
//   - five eggs fire an alarm with ringing bells, confetti and a shaking cabinet
//   - 3+ eggs open the penguin egg-hatch pick; the server decides what each egg hides
//   - free spins then play themselves with every win multiplied
// All art and sound are generated in code (BRPenguinParadeArt / Audio).

#import "BRPenguinParadeSlotViewController.h"
#import "BRSlotChatBar.h"
#import "BRWinGIFRecorder.h"
#import "BRPenguinParadeEngine.h"
#import "BRPenguinParadeArt.h"
#import "BRMidnightFoundryArt.h"
#import "BRPenguinParadeAudio.h"
#import "EZAuthManager.h"
#import "EZRewardsManager.h"
#import "EZEntitlementManager.h"
#import "EZSupabaseConfig.h"
#import "EZAppErrorReporter.h"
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


#define PGLoc(key, en) NSLocalizedStringWithDefaultValue(key, nil, NSBundle.mainBundle, en, nil)

static NSString *const kPGMutedKey = @"BRPenguinParadeMuted";
static NSString *const kPGMusicKey = @"BRPenguinParadeMusicEnabled";
static NSString *const kPGSoundFXKey = @"BRPenguinParadeSoundFXEnabled";
static NSString *const kPGLinesKey = @"BRPenguinParadeLines";
static NSString *const kPGBetKey = @"BRPenguinParadeBetIndex";
static NSString *const kPGVIPBetKey = @"BRPenguinParadeVIPBetIndex";
static NSString *const kPGMeterKey = @"BRPenguinParadeMeterEggs";   // display cache only; the server owns the real count
static const NSInteger kPGLoopPeriod = 8;        // cells in the seamless blur loop
static const CGFloat kPGLoopSpeed = 22.0;        // cells per second while blurring

static NSArray<NSNumber *> *PGBets(void) { return @[@1, @5, @10, @15, @25]; }
static NSArray<NSNumber *> *PGVIPBets(void) { return @[@1, @5, @10, @15, @25, @50, @75, @125]; }
static NSArray<NSString *> *PGSymbolNames(void) {
    return @[@"snowflake", @"fish", @"igloo", @"cocoa", @"seal", @"whale", @"chick", @"emperor", @"egg"];
}

static UIColor *PGC(uint32_t hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0 green:((hex >> 8) & 0xFF) / 255.0 blue:(hex & 0xFF) / 255.0 alpha:1];
}
static UIColor *PGGold(void) { return PGC(0xF2C14E); }

#define PGT(key, penguin, foundry) (self.midnightFoundry ? (foundry) : PGLoc(key, penguin))
#define PGTColor(penguin, foundry) PGC(self.midnightFoundry ? (foundry) : (penguin))

static UIImage *PGFoundrySpark(void) {
    return [[UIImage systemImageNamed:@"sparkle"] imageWithTintColor:PGC(0xFFAA53) renderingMode:UIImageRenderingModeAlwaysOriginal];
}

static NSString *PGNum(NSInteger n) {
    static NSNumberFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ formatter = [NSNumberFormatter new]; formatter.numberStyle = NSNumberFormatterDecimalStyle; });
    return [formatter stringFromNumber:@(n)] ?: [NSString stringWithFormat:@"%ld", (long)n];
}

/// NSNull-safe JSON readers. The server should always send numbers and
/// strings, but a null or mistyped value must fail closed, never crash on
/// integerValue / boolValue (NSNull answers neither).
static NSInteger PGInteger(id value) { return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0; }
static BOOL PGBool(id value) { return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : NO; }
static NSString *PGString(id value) { return [value isKindOfClass:NSString.class] && ((NSString *)value).length ? value : nil; }

/// Random symbol for the blur. Eggs only appear when `allowEgg` so a stopped
/// reel never shows a stray egg next to the real result.
static int PGFiller(BOOL allowEgg) {
    if (allowEgg && arc4random_uniform(EZRewardsManager.shared.luckyCharmActive ? 12 : 18) == 0) return PGSymbolEgg;
    return (int)arc4random_uniform(PGSymbolEgg);
}

static UIImage *PGParticleImage(BOOL coin) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 2;
    CGSize size = CGSizeMake(18, 18);
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        if (coin) {   // a gold coin with a square hole
            UIBezierPath *path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(1, 1, 16, 16)];
            [path appendPath:[UIBezierPath bezierPathWithRect:CGRectMake(6.5, 6.5, 5, 5)]];
            path.usesEvenOddFillRule = YES;
            [PGGold() setFill]; [path fill];
            [PGC(0x9A6A08) setStroke]; path.lineWidth = 1; [path stroke];
        } else {      // a blue-and-gold ice shard
            UIBezierPath *path = [UIBezierPath bezierPath];
            [path moveToPoint:CGPointMake(9, 1)]; [path addLineToPoint:CGPointMake(15, 9)];
            [path addLineToPoint:CGPointMake(9, 17)]; [path addLineToPoint:CGPointMake(3, 9)]; [path closePath];
            [PGC(0x4FB7F0) setFill]; [path fill];
            [PGGold() setStroke]; path.lineWidth = 1.2; [path stroke];
        }
    }];
}

/// One soft six-arm flake for the ambient snowfall.
static UIImage *PGSnowImage(void) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 2;
    CGSize size = CGSizeMake(14, 14);
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGContextTranslateCTM(c, 7, 7);
        [[UIColor colorWithWhite:1 alpha:.95] setStroke];
        for (int k = 0; k < 3; k++) {
            CGContextSaveGState(c);
            CGContextRotateCTM(c, k * M_PI / 3);
            UIBezierPath *arm = [UIBezierPath bezierPath];
            [arm moveToPoint:CGPointMake(0, -5.5)]; [arm addLineToPoint:CGPointMake(0, 5.5)];
            arm.lineWidth = 1.4; arm.lineCapStyle = kCGLineCapRound;
            [arm stroke];
            CGContextRestoreGState(c);
        }
        [UIColor.whiteColor setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(-1.2, -1.2, 2.4, 2.4)] fill];
    }];
}

#pragma mark - Gradient view

@interface PGGradientView : UIView
@property (nonatomic, readonly) CAGradientLayer *gradientLayer;
@end
@implementation PGGradientView
+ (Class)layerClass { return [CAGradientLayer class]; }
- (CAGradientLayer *)gradientLayer { return (CAGradientLayer *)self.layer; }
@end

#pragma mark - Gradient button

/// A button filled with a vertical gradient instead of a flat colour,
/// with an optional glossy sheen across its top half and a small
/// press-down scale while it is held.
@interface PGControlButton : UIButton
@property (nonatomic, strong) CAGradientLayer *fillGradient;
@property (nonatomic, strong) CAGradientLayer *glossGradient;
@end

@implementation PGControlButton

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

@interface PGPaytableViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic) BOOL midnightFoundry;
- (Class)slotArt;
@end

@implementation PGPaytableViewController
- (Class)slotArt { return self.midnightFoundry ? BRMidnightFoundryArt.class : BRPenguinParadeArt.class; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = PGTColor(0x061A33, 0x201821);
    UISheetPresentationController *sheet = self.sheetPresentationController;
    if (sheet) {
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = PGT(@"BRSlot.PG.Pays.Title", NSLocalizedString(@"BRPenguinParadeSlot.PenguinParadePays", nil), NSLocalizedString(@"BRPenguinParadeSlot.MidnightFoundryPays", nil));
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightHeavy];
    title.textColor = PGGold();
    title.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:title];

    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    self.table.backgroundColor = UIColor.clearColor;
    self.table.separatorColor = [PGGold() colorWithAlphaComponent:.25];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.allowsSelection = NO;
    self.table.rowHeight = 62;
    UILabel *footer = [UILabel new];
    footer.numberOfLines = 0;
    footer.textColor = [UIColor colorWithWhite:1 alpha:.82];
    footer.font = [UIFont systemFontOfSize:13];
    footer.text = PGLoc(@"BRSlot.PG.Pays.Rules",
        @"HOW TO PLAY\n\n• 9 paylines. Matching symbols pay left to right from reel 1: 3, 4 or 5 in a row. Prizes multiply your bet per line.\n• Golden Eggs are scatters and pay anywhere. A spin never shows more than five.\n• 3 eggs = 5–8 free spins, 4 eggs = 14–16, 5 eggs = 25–30.\n• Before free spins begin, pick one of three penguins holding an egg. Every egg hatches a chick wearing ×2, ×3 or ×5, and your pick multiplies every line win in the bonus.\n• Eggs during free spins add more spins (up to 100 banked).\n• EGG METER: every golden egg that lands on any spin flies into the oval meter above the reels. When it is full it explodes and pays bonus coins, then starts over. It remembers its level between visits.\n• Free spins cost nothing. Spins and payouts are decided on the server.");
    if (self.midnightFoundry) footer.text = @"HOW TO PLAY\n\n• Match 3, 4 or 5 symbols from the left on any of 9 paylines. Wins multiply your bet per line.\n• Molten Cores are scatters: 3 award 5–8 free spins, 4 award 14–16, and 5 award 25–30.\n• Pick one of three cores before free spins to reveal a ×2, ×3 or ×5 multiplier for every bonus line win. More cores can award more free spins, up to 100 banked.\n• Every core fills the Forge Meter. At 100 cores it pays 4× the total bet and starts over.\n• Free spins cost nothing. Spins and payouts are decided on the server.";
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

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return PGSymbolCount; }

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"pay"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"pay"];
    PGSymbol symbol = (PGSymbol)(PGSymbolCount - 1 - path.row);   // egg first, then emperor down to snowflake
    cell.backgroundColor = UIColor.clearColor;
    cell.imageView.image = [[self slotArt] imageForSymbol:symbol size:CGSizeMake(46, 46)];
    cell.textLabel.textColor = PGGold();
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    cell.detailTextLabel.textColor = [UIColor colorWithWhite:1 alpha:.85];
    cell.detailTextLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    cell.detailTextLabel.numberOfLines = 2;
    cell.textLabel.text = [[self slotArt] nameForSymbol:symbol];
    if (symbol == PGSymbolEgg) {
        cell.detailTextLabel.text = PGLoc(@"BRSlot.PG.Pays.Egg", NSLocalizedString(@"BRPenguinParadeSlot.Scatter358FreeSpins", nil));
    } else {
        cell.detailTextLabel.text = [NSString stringWithFormat:PGLoc(@"BRSlot.PG.Pays.Row", NSLocalizedString(@"BRPenguinParadeSlot.3Ld4Ld5Ld", nil)),
                                     (long)PGPayoutUnits(symbol, 3), (long)PGPayoutUnits(symbol, 4), (long)PGPayoutUnits(symbol, 5)];
    }
    return cell;
}

@end

#pragma mark - Main screen

@interface BRPenguinParadeSlotViewController () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) BRWinGIFRecorder *winGIF;
@property (nonatomic) BOOL midnightFoundry;
- (Class)slotArt;
@property (nonatomic, strong) BRPenguinParadeAudio *audio;
@property (nonatomic, strong) BRSlotChatBar *chatBar;
@property (nonatomic, strong) PGGradientView *background;
@property (nonatomic, strong) UIImageView *sceneryView;          // code-drawn arctic backdrop behind the header
@property (nonatomic, strong) UIImageView *headerPenguinView;   // the header penguin, pacing back and forth
@property (nonatomic, strong) NSLayoutConstraint *headerPenguinLeading;
@property (nonatomic, strong) UILabel *headerTitleLabel;        // the two-line machine title, kept so the VIP badge can measure it
@property (nonatomic, strong) UILabel *vipTitleExtrusion;      // extrusion twin of the VIP badge, hidden with it in landscape
@property (nonatomic, strong) UILabel *vipTitleLabel;           // diagonal gold VIP beside the title (VIP mode only)
@property (nonatomic, strong) NSLayoutConstraint *vipTitleCenterX;
@property (nonatomic, assign) BOOL penguinWalkActive;
@property (nonatomic, assign) CGFloat backdropWidth;            // width the backdrop was last rendered at
@property (nonatomic, strong) CAEmitterLayer *snowEmitter;      // ambient snowfall over the whole screen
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
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *portraitConstraints;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *landscapeConstraints;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *landscapeWinConstraints;
@property (nonatomic, assign) BOOL landscapeLayoutActive;
@property (nonatomic, strong) UILabel *balanceLabel, *winLabel, *winCaptionLabel, *bannerLabel, *messageLabel, *totalBetLabel;
@property (nonatomic, strong) PGGradientView *infoCard;         // elevated card behind the balance / win blocks
@property (nonatomic, strong) UIStackView *meterEggStack;       // the three golden eggs on the feature bar
@property (nonatomic, strong) NSMutableArray<UIImageView *> *meterEggViews;
@property (nonatomic, strong) UILabel *meterChevron;
@property (nonatomic, strong) NSLayoutConstraint *bannerLeading, *bannerTrailing;
@property (nonatomic, strong) UIView *machine;
@property (nonatomic, strong) UIView *meterView, *meterFill;      // the oval egg meter above the reels
@property (nonatomic, strong) CAGradientLayer *meterGradient;
@property (nonatomic, strong) NSMutableArray<UIView *> *reelViews;
@property (nonatomic, strong) NSMutableArray<UIView *> *strips;
@property (nonatomic, strong) NSMutableArray<NSMutableArray<UIImageView *> *> *stripCells;
@property (nonatomic, strong) NSMutableArray<NSMutableArray<UIView *> *> *highlights;
@property (nonatomic, strong) UIButton *oddsButton, *betButton, *maxButton, *spinButton;
@property (nonatomic, strong) UIButton *musicButton, *soundFXButton;
@property (nonatomic, strong) CAGradientLayer *spinMidShadow;
@property (nonatomic, strong) UIView *celebrationOverlay, *summaryOverlay, *pickOverlay;
@property (nonatomic, strong) NSDictionary *result;
// Egg hatch
@property (nonatomic, strong) NSMutableArray<UIView *> *pickCards;      // by identity 0...2
@property (nonatomic, strong) NSMutableArray<UIImageView *> *pickEggs, *pickChicks, *pickShellTops, *pickShellBottoms; // parallel to pickCards
@property (nonatomic, strong) NSMutableArray<UILabel *> *pickValues;     // parallel to pickCards
@property (nonatomic, strong) NSMutableArray<UIView *> *pickSlots;      // card in each slot, left to right
@property (nonatomic, strong) UILabel *pickTitle, *pickSubtitle, *pickPrompt;
@end

@implementation BRPenguinParadeSlotViewController {
    int _grid[PG_REELS][PG_ROWS];       // the result being revealed
    int _board[PG_REELS][PG_ROWS];      // what the reels currently show
    int _eggsOnReel[PG_REELS];
    int _eggTotal;
    CGPoint _slotCenters[3];
    NSInteger _lines, _betIndex;
    NSInteger _meterEggs, _meterSize;   // egg meter as displayed (server-authoritative)
    NSInteger _balance;                 // what the label shows
    BOOL _balanceChecked;               // _balance verified by the server (entry, settle, or bet change)
    NSInteger _freeRemaining, _bonusMult, _bonusTotal, _bonusLines, _bonusBet, _lastAwarded, _spinWager;
    BOOL _pickPending, _bonusMode, _busy, _spinFree, _leaving, _pickEnabled, _pickInFlight, _stripsBuilt, _reelsMoving, _forceBonusArmed, _autoSpin, _spinHoldConsumed;
    BOOL _musicEnabled, _soundFXEnabled;
    NSUInteger _epoch;
    NSTimeInterval _celebrationEnd;
    NSUInteger _winGen;
    BOOL _spinSettled, _slamRespin, _slamHold;   // tap SPIN mid-reveal: settle, hold result 1s, respin
    NSInteger _spinsToBust;           // balance / wager at sit-down; recheck only near 1
    NSInteger _winFromBalance;   // balance before the settled win, for the count-up
    BOOL _winFromSet;
    CGFloat _cellSize;
}

- (instancetype)initForMidnightFoundry {
    self = [super initWithNibName:nil bundle:nil];
    if (self) _midnightFoundry = YES;
    return self;
}

- (Class)slotArt { return self.midnightFoundry ? BRMidnightFoundryArt.class : BRPenguinParadeArt.class; }

- (NSString *)slotDefaultsKey:(NSString *)key {
    return self.midnightFoundry ? [key stringByReplacingOccurrencesOfString:@"BRPenguinParade" withString:@"BRMidnightFoundry"] : key;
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
    _lines = PG_MAX_LINES; // lines fixed at max; no lines picker
    _betIndex = [[defaults objectForKey:[self betDefaultsKey]] isKindOfClass:NSNumber.class] ? MAX(0, MIN((NSInteger)[self activeBets].count - 1, [defaults integerForKey:[self betDefaultsKey]])) : 0;
    _bonusLines = _lines;
    _bonusBet = [self activeBets][_betIndex].integerValue;
    _meterSize = 100;
    _meterEggs = MAX(0, MIN(_meterSize, [defaults integerForKey:[self slotDefaultsKey:kPGMeterKey]]));
    self.reelViews = [NSMutableArray array];
    self.strips = [NSMutableArray array];
    self.stripCells = [NSMutableArray array];
    self.highlights = [NSMutableArray array];
    for (int r = 0; r < PG_REELS; r++) for (int row = 0; row < PG_ROWS; row++) _board[r][row] = PGFiller(NO);

    // Music and effects default on; only a stored NO turns one off.
    _musicEnabled = ![defaults objectForKey:[self slotDefaultsKey:kPGMusicKey]] || [defaults boolForKey:[self slotDefaultsKey:kPGMusicKey]];
    _soundFXEnabled = ![defaults objectForKey:[self slotDefaultsKey:kPGSoundFXKey]] || [defaults boolForKey:[self slotDefaultsKey:kPGSoundFXKey]];
    [self buildUI];
    self.audio = self.midnightFoundry ? [[BRPenguinParadeAudio alloc] initForMidnightFoundry] : [BRPenguinParadeAudio new];
    self.audio.muted = [defaults boolForKey:[self slotDefaultsKey:kPGMutedKey]];
    self.audio.musicEnabled = _musicEnabled;
    self.audio.soundEffectsEnabled = _soundFXEnabled;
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
    self.bannerLabel.numberOfLines = landscape ? 0 : 2;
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
    self.meterHeightConstraint.constant = landscape ? 58 : 44;
    self.meterEggStack.hidden = landscape || _bonusMode;
    self.meterChevron.hidden = landscape || _bonusMode;
    self.bannerLeading.constant = landscape ? 8 : (_bonusMode ? 18 : 86);
    self.bannerTrailing.constant = landscape ? -8 : (_bonusMode ? -18 : -32);
    self.scroll.contentOffset = CGPointZero;
    self.headerPenguinView.hidden = landscape;
    self.vipTitleLabel.hidden = landscape;
    self.vipTitleExtrusion.hidden = landscape;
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
        // The scenery view bleeds 10pt past each edge so its parallax
        // drift never uncovers a gap.
        self.sceneryView.image = [[self slotArt] arcticBackdropWithSize:CGSizeMake(width + 20, 250)];
    }
    self.snowEmitter.frame = self.view.bounds;
    self.snowEmitter.emitterPosition = CGPointMake(width / 2, -12);
    self.snowEmitter.emitterSize = CGSizeMake(width, 2);
    [self layoutReelsIfNeeded];
    [self updateMeterAnimated:NO];
    if (self.vipTitleLabel && self.headerTitleLabel) {
        // The V starts at the final letter of the title's second line.
        // Measure that line at the size it actually rendered (the label
        // shrinks its font to fit its width) and park the badge's center
        // just past the edge, overlapping the title slightly.
        UILabel *titleLabel = self.headerTitleLabel;
        CGSize fullSize = [titleLabel.attributedText size];
        CGFloat fitScale = (fullSize.width > 0 && titleLabel.bounds.size.width > 0) ? MIN(1, titleLabel.bounds.size.width / fullSize.width) : 1;
        NSString *secondLine = self.midnightFoundry ? @"FOUNDRY" : @"PARADE";
        CGSize lineSize = [secondLine sizeWithAttributes:[titleLabel.attributedText attributesAtIndex:0 effectiveRange:nil]];
        CGFloat textHalf = lineSize.width * fitScale / 2;
        CGFloat vipHalf = self.vipTitleLabel.intrinsicContentSize.width / 2;
        self.vipTitleCenterX.constant = textHalf + vipHalf - 8;
    }
}

// The header penguin paces back and forth across the top of the scenery,
// waddling as it goes. The art faces the viewer, so there is no facing to
// flip - the rock is what sells the walk. Reduce Motion keeps it still.
- (void)startPenguinWalk {
    if (!self.headerPenguinView || !self.headerPenguinLeading) return;
    if (self.penguinWalkActive || UIAccessibilityIsReduceMotionEnabled()) return;
    self.penguinWalkActive = YES;
    [self stepPenguinWalkToRight:YES];
}

- (void)stepPenguinWalkToRight:(BOOL)right {
    if (!self.penguinWalkActive || !self.headerPenguinView) return;
    CGFloat home = 18, travel = 96;
    __weak typeof(self) weakSelf = self;
    [UIView animateKeyframesWithDuration:2.4 delay:0
        options:UIViewKeyframeAnimationOptionAllowUserInteraction | UIViewKeyframeAnimationOptionCalculationModeLinear
        animations:^{
        __strong typeof(weakSelf) self = weakSelf; if (!self) return;
        self.headerPenguinLeading.constant = right ? home + travel : home;
        [self.headerPenguinView.superview layoutIfNeeded];
        [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:0.25 animations:^{ self.headerPenguinView.transform = CGAffineTransformMakeRotation(-0.09); }];
        [UIView addKeyframeWithRelativeStartTime:0.25 relativeDuration:0.25 animations:^{ self.headerPenguinView.transform = CGAffineTransformMakeRotation(0.09); }];
        [UIView addKeyframeWithRelativeStartTime:0.5 relativeDuration:0.25 animations:^{ self.headerPenguinView.transform = CGAffineTransformMakeRotation(-0.09); }];
        [UIView addKeyframeWithRelativeStartTime:0.75 relativeDuration:0.25 animations:^{ self.headerPenguinView.transform = CGAffineTransformIdentity; }];
    } completion:^(BOOL finished) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!finished || !self || !self.penguinWalkActive) return;
        [self stepPenguinWalkToRight:!right];
    }];
}

- (void)stopPenguinWalk {
    self.penguinWalkActive = NO;
    if (!self.headerPenguinView) return;
    self.headerPenguinView.transform = CGAffineTransformIdentity;
    self.headerPenguinLeading.constant = 18;
    [self.headerPenguinView.superview layoutIfNeeded];
}

// Reduce Motion can be flipped in Settings mid-screen: stop the walk then,
// not just the next time the screen appears.
- (void)reduceMotionChanged {
    if (UIAccessibilityIsReduceMotionEnabled()) [self stopPenguinWalk];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    _leaving = NO;
    [self.audio startThemeBonus:_bonusMode];
    [self refreshState];
    if (!self.chatBar) { self.chatBar = [[BRSlotChatBar alloc] initWithRoomID:(self.midnightFoundry ? @"midnight-foundry" : @"penguin-parade")]; self.chatBar.hostViewController = self; [self.chatBar attachToView:self.view]; }
    [self.chatBar start];
    [self startPenguinWalk];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController || self.isBeingDismissed) {
        _leaving = YES;
        _autoSpin = NO;
        [_winGIF reset];
        _epoch++;
        [self stopPenguinWalk];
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
    [[self slotArt] purgeCache];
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
    button.tintColor = PGGold();
    button.backgroundColor = [PGTColor(0x9FD8FF, 0xFF9A5A) colorWithAlphaComponent:.16];
    button.layer.cornerRadius = 9;
    button.layer.borderWidth = 1;
    button.layer.borderColor = [PGTColor(0xBFE6FF, 0xFFC08A) colorWithAlphaComponent:.55].CGColor;
    button.contentEdgeInsets = UIEdgeInsetsMake(7, 10, 7, 10);
    [button sizeToFit];
    // Frosted glass: a blur plate behind the title, clipped to the
    // button's rounded corners.
    button.clipsToBounds = YES;
    UIVisualEffectView *frost = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    frost.frame = button.bounds;
    frost.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    frost.userInteractionEnabled = NO;
    [button insertSubview:frost atIndex:0];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

/// One of the two sound pills in the nav bar. Gold and lit when its
/// half of the sound is on, dimmed with a slashed icon when off. The
/// global slot sound setting still silences both, whatever these say.
- (UIButton *)soundToggleButton:(NSString *)title action:(SEL)action {
    UIButton *button = [self navButton:title action:action];
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    button.imageEdgeInsets = UIEdgeInsetsMake(0, 0, 0, 4);
    button.accessibilityLabel = title;
    return button;
}

- (void)refreshSoundToggleButtons {
    struct { UIButton *button; BOOL on; NSString *onIcon; NSString *offIcon; } toggles[2] = {
        { self.musicButton, _musicEnabled, @"music.note", @"music.note.slash" },
        { self.soundFXButton, _soundFXEnabled, @"speaker.wave.2.fill", @"speaker.slash.fill" },
    };
    for (int i = 0; i < 2; i++) {
        UIButton *button = toggles[i].button;
        if (!button) continue;
        // The slashed music note is newer than the deployment target;
        // fall back to the plain note (dimmed) where it does not exist.
        UIImage *symbol = [UIImage systemImageNamed:toggles[i].on ? toggles[i].onIcon : toggles[i].offIcon]
            ?: [UIImage systemImageNamed:toggles[i].onIcon];
        UIImage *icon = [symbol imageWithConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightBold]];
        [button setImage:icon forState:UIControlStateNormal];
        button.tintColor = toggles[i].on ? PGGold() : [UIColor colorWithWhite:1 alpha:.45];
        [button setTitleColor:button.tintColor forState:UIControlStateNormal];
        button.layer.borderColor = [PGTColor(0xBFE6FF, 0xFFC08A) colorWithAlphaComponent:toggles[i].on ? .55 : .25].CGColor;
        button.backgroundColor = [PGTColor(0x9FD8FF, 0xFF9A5A) colorWithAlphaComponent:toggles[i].on ? .16 : .07];
        button.accessibilityTraits = toggles[i].on ? UIAccessibilityTraitButton | UIAccessibilityTraitSelected : UIAccessibilityTraitButton;
        [button sizeToFit];
    }
}

- (void)musicToggleTapped {
    _musicEnabled = !_musicEnabled;
    [NSUserDefaults.standardUserDefaults setBool:_musicEnabled forKey:[self slotDefaultsKey:kPGMusicKey]];
    self.audio.musicEnabled = _musicEnabled;
    [self refreshSoundToggleButtons];
}

- (void)soundFXToggleTapped {
    _soundFXEnabled = !_soundFXEnabled;
    [NSUserDefaults.standardUserDefaults setBool:_soundFXEnabled forKey:[self slotDefaultsKey:kPGSoundFXKey]];
    self.audio.soundEffectsEnabled = _soundFXEnabled;
    [self refreshSoundToggleButtons];
}

- (UIButton *)controlButton:(NSString *)title color:(UIColor *)color action:(SEL)action {
    PGControlButton *button = [PGControlButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.titleLabel.numberOfLines = 2;
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightHeavy];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:PGGold() forState:UIControlStateNormal];
    [button setTitleColor:[UIColor colorWithWhite:1 alpha:.85] forState:UIControlStateDisabled];
    // The flat colour becomes a mostly-solid vertical gradient: a
    // lighter tint of it at the top, a deeper shade at the bottom.
    CGFloat hue = 0, saturation = 0, brightness = 0, alpha = 1;
    [color getHue:&hue saturation:&saturation brightness:&brightness alpha:&alpha];
    UIColor *top = [UIColor colorWithHue:hue saturation:MAX(0, saturation - .08) brightness:MIN(1, brightness + .22) alpha:1];
    UIColor *bottom = [UIColor colorWithHue:hue saturation:saturation brightness:MAX(0, brightness - .12) alpha:1];
    button.fillGradient.colors = @[(id)top.CGColor, (id)color.CGColor, (id)bottom.CGColor];
    button.backgroundColor = UIColor.clearColor;
    button.layer.cornerRadius = 14;
    button.layer.borderWidth = 1.5;
    button.layer.borderColor = [PGGold() colorWithAlphaComponent:.8].CGColor;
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
    cap.textColor = [PGGold() colorWithAlphaComponent:.8];
    cap.textAlignment = alignment;
    UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = PGGold();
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
    self.view.backgroundColor = PGC(0x041226);
    self.background = [[PGGradientView alloc] initWithFrame:self.view.bounds];
    self.background.userInteractionEnabled = NO;
    self.background.gradientLayer.colors = @[(id)PGTColor(0x12447A, 0x42252C).CGColor, (id)PGTColor(0x041226, 0x161219).CGColor];
    [self.view insertSubview:self.background atIndex:0];

    self.navigationItem.hidesBackButton = YES;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:[self navButton:PGLoc(@"BRSlot.Picker.Back", NSLocalizedString(@"BRPenguinParadeSlot.Brainrot", nil)) action:@selector(backTapped)]];
    // Odds lives in the controls row, not the nav bar. The two sound
    // pills sit opposite Back, clear of the portrait column and the
    // landscape rails alike.
    self.musicButton = [self soundToggleButton:NSLocalizedString(@"BRPenguinParadeSlot.Music", nil) action:@selector(musicToggleTapped)];
    self.soundFXButton = [self soundToggleButton:NSLocalizedString(@"BRPenguinParadeSlot.SoundFX", nil) action:@selector(soundFXToggleTapped)];
    [self refreshSoundToggleButtons];
    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithCustomView:self.soundFXButton],
        [[UIBarButtonItem alloc] initWithCustomView:self.musicButton],
    ];

    self.scroll = [UIScrollView new];
    // Reserve room for the chat bar pinned over the bottom of this screen,
    // so the last controls (Spin) can always scroll clear of it.
    self.scroll.contentInset = UIEdgeInsetsMake(0, 0, 50, 0); self.scroll.scrollIndicatorInsets = self.scroll.contentInset;
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.alwaysBounceVertical = NO;
    [self.view addSubview:self.scroll];
    UIView *content = [UIView new];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:content];

    // The illustrated header: a code-drawn arctic backdrop (aurora,
    // icebergs, a penguin) behind the title, balance card and meter.
    // Its image is rendered at the real width in viewDidLayoutSubviews.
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

    // A hard offset copy of the title behind the real one, so the
    // lettering reads as extruded 3D type over the scenery.
    UILabel *titleExtrusion = [UILabel new];
    titleExtrusion.translatesAutoresizingMaskIntoConstraints = NO;
    titleExtrusion.textAlignment = NSTextAlignmentCenter;
    titleExtrusion.numberOfLines = 2;
    titleExtrusion.attributedText = [[NSAttributedString alloc] initWithString:(self.midnightFoundry ? @"MIDNIGHT\nFOUNDRY" : @"PENGUIN\nPARADE") attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:31 weight:UIFontWeightBlack],
        NSForegroundColorAttributeName: PGC(0x06366B), NSStrokeColorAttributeName: PGC(0x06366B), NSStrokeWidthAttributeName: @-4}];
    titleExtrusion.adjustsFontSizeToFitWidth = YES; titleExtrusion.minimumScaleFactor = .6;
    titleExtrusion.userInteractionEnabled = NO;

    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.textAlignment = NSTextAlignmentCenter;
    title.numberOfLines = 2;
    title.attributedText = [[NSAttributedString alloc] initWithString:(self.midnightFoundry ? @"MIDNIGHT\nFOUNDRY" : @"PENGUIN\nPARADE") attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:31 weight:UIFontWeightBlack],
        NSForegroundColorAttributeName: PGC(0xEAFBFF), NSStrokeColorAttributeName: PGC(0x2376BC), NSStrokeWidthAttributeName: @-2}];
    title.adjustsFontSizeToFitWidth = YES; title.minimumScaleFactor = .6;
    title.layer.shadowColor = PGC(0x6FC3F0).CGColor;
    title.layer.shadowOpacity = .7; title.layer.shadowRadius = 10; title.layer.shadowOffset = CGSizeZero;
    self.headerTitleLabel = title;
    UILabel *vipExtrusion = nil;
    if (self.vipMode) {
        // VIP rides beside the title as its own badge: big gold letters on
        // a rising diagonal out of the title's second line, up into the
        // empty sky at the header's right — clear of the subtitle and the
        // balance card. An extrusion twin behind it carries the title's
        // 3D treatment. Exact placement is measured against the rendered
        // title text in viewDidLayoutSubviews: the title is centered in a
        // wide label, so its frame alone can't say where the lettering
        // ends.
        vipExtrusion = [UILabel new];
        vipExtrusion.translatesAutoresizingMaskIntoConstraints = NO;
        vipExtrusion.attributedText = [[NSAttributedString alloc] initWithString:@"VIP" attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:40 weight:UIFontWeightBlack],
            NSForegroundColorAttributeName: PGC(0x06366B), NSStrokeColorAttributeName: PGC(0x06366B), NSStrokeWidthAttributeName: @-4}];
        vipExtrusion.userInteractionEnabled = NO;
        vipExtrusion.transform = CGAffineTransformMakeRotation(-0.30);
        self.vipTitleExtrusion = vipExtrusion;
        self.vipTitleLabel = [UILabel new];
        self.vipTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        self.vipTitleLabel.attributedText = [[NSAttributedString alloc] initWithString:@"VIP" attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:40 weight:UIFontWeightBlack],
            NSForegroundColorAttributeName: PGGold(), NSStrokeColorAttributeName: PGC(0x8A5A00), NSStrokeWidthAttributeName: @-2}];
        self.vipTitleLabel.layer.shadowColor = PGGold().CGColor;
        self.vipTitleLabel.layer.shadowOpacity = .8; self.vipTitleLabel.layer.shadowRadius = 10; self.vipTitleLabel.layer.shadowOffset = CGSizeZero;
        self.vipTitleLabel.userInteractionEnabled = NO;
        self.vipTitleLabel.transform = CGAffineTransformMakeRotation(-0.30);
    }
    UIImageView *headerPenguin = [[UIImageView alloc] initWithImage:[[self slotArt] bonusPenguinWithVariant:0 size:CGSizeMake(68, 95)]];
    self.headerPenguinView = headerPenguin;
    headerPenguin.translatesAutoresizingMaskIntoConstraints = NO;
    headerPenguin.contentMode = UIViewContentModeScaleAspectFit;
    headerPenguin.userInteractionEnabled = NO;
    headerPenguin.isAccessibilityElement = NO;
    UILabel *subtitle = [UILabel new];
    self.subtitleLabel = subtitle;
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    subtitle.textAlignment = NSTextAlignmentCenter;
    subtitle.attributedText = [[NSAttributedString alloc] initWithString:(self.midnightFoundry ? NSLocalizedString(@"BRPenguinParadeSlot.9LinesMoltenCoreBonus", nil) : NSLocalizedString(@"BRPenguinParadeSlot.9LinesEggHatchBonus", nil)) attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightHeavy],
        NSForegroundColorAttributeName: [UIColor colorWithRed:1 green:.96 blue:.86 alpha:.95], NSKernAttributeName: @1}];
    subtitle.adjustsFontSizeToFitWidth = YES;
    subtitle.minimumScaleFactor = .7;
    // The landscape left rail is 140pt wide; let the subtitle
    // shrink to fit it instead of truncating.
    subtitle.minimumScaleFactor = .5;

    self.balanceLabel = [UILabel new];
    self.winLabel = [UILabel new];
    UIView *balanceBlock = [self statBlockCaption:PGLoc(@"BRSlot.PG.Balance", @"BALANCE") value:self.balanceLabel alignment:NSTextAlignmentLeft icon:PGParticleImage(YES)];
    UIView *winBlock = [self statBlockCaption:PGLoc(@"BRSlot.PG.Win", @"WIN") value:self.winLabel alignment:NSTextAlignmentRight icon:[UIImage systemImageNamed:@"crown.fill"]];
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
    // Balance and win live on one elevated card: deep-blue gradient
    // fill, a gold rim and a soft gold glow under it.
    self.infoCard = [[PGGradientView alloc] init];
    self.infoCard.translatesAutoresizingMaskIntoConstraints = NO;
    self.infoCard.gradientLayer.colors = @[(id)PGTColor(0x16406E, 0x4A2420).CGColor, (id)PGTColor(0x0A2344, 0x241210).CGColor];
    self.infoCard.gradientLayer.startPoint = CGPointMake(.5, 0);
    self.infoCard.gradientLayer.endPoint = CGPointMake(.5, 1);
    self.infoCard.layer.cornerRadius = 16;
    self.infoCard.layer.borderWidth = 1.5;
    self.infoCard.layer.borderColor = [PGGold() colorWithAlphaComponent:.55].CGColor;
    self.infoCard.layer.shadowColor = PGGold().CGColor;
    self.infoCard.layer.shadowOpacity = .35;
    self.infoCard.layer.shadowRadius = 12;
    self.infoCard.layer.shadowOffset = CGSizeMake(0, 4);
    [self.infoCard addSubview:info];

    self.bannerLabel = [UILabel new];
    self.bannerLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.bannerLabel.numberOfLines = 2;
    self.bannerLabel.adjustsFontSizeToFitWidth = YES; self.bannerLabel.minimumScaleFactor = .85;
    self.bannerLabel.textAlignment = NSTextAlignmentCenter;
    self.bannerLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightHeavy];
    self.bannerLabel.textColor = PGGold();
    self.bannerLabel.backgroundColor = UIColor.clearColor;
    self.bannerLabel.shadowColor = [UIColor colorWithWhite:0 alpha:.75];
    self.bannerLabel.shadowOffset = CGSizeMake(0, 1);

    // The egg meter: an oval track that fills left to right. The banner text
    // sits on top of it.
    self.meterView = [UIView new];
    self.meterView.translatesAutoresizingMaskIntoConstraints = NO;
    self.meterView.backgroundColor = [PGTColor(0x0A2344, 0x2A1410) colorWithAlphaComponent:.95];
    self.meterView.layer.cornerRadius = 22;
    self.meterView.layer.borderWidth = 1.5;
    self.meterView.layer.borderColor = [PGTColor(0xF2C14E, 0xFF8A2E) colorWithAlphaComponent:.7].CGColor;
    self.meterView.clipsToBounds = YES;
    self.meterFill = [UIView new];
    self.meterFill.clipsToBounds = YES;
    self.meterFill.layer.cornerRadius = 22;
    self.meterGradient = [CAGradientLayer layer];
    self.meterGradient.colors = self.midnightFoundry
        ? @[(id)PGC(0xC2340A).CGColor, (id)PGC(0xFF7A1E).CGColor, (id)PGC(0xFFE070).CGColor]
        : @[(id)PGC(0x1E8FE0).CGColor, (id)PGC(0x6FD6FF).CGColor, (id)PGC(0xFFE48F).CGColor];
    self.meterGradient.startPoint = CGPointMake(0, .5); self.meterGradient.endPoint = CGPointMake(1, .5);
    [self.meterFill.layer addSublayer:self.meterGradient];
    [self.meterView addSubview:self.meterFill];
    // Three golden eggs and a chevron dress the bar in its idle state;
    // refreshBanner hides them and gives the label the full width
    // whenever the bar is carrying free-spin or meter news instead.
    self.meterEggViews = [NSMutableArray array];
    NSMutableArray *eggViews = [NSMutableArray array];
    for (int i = 0; i < 3; i++) {
        UIImageView *egg = [[UIImageView alloc] initWithImage:[[self slotArt] imageForSymbol:PGSymbolEgg size:CGSizeMake(20, 20)]];
        egg.contentMode = UIViewContentModeScaleAspectFit;
        egg.layer.shadowColor = PGC(0xFFD86B).CGColor;
        egg.layer.shadowOpacity = .9;
        egg.layer.shadowRadius = 5;
        egg.layer.shadowOffset = CGSizeZero;
        [egg.widthAnchor constraintEqualToConstant:20].active = YES;
        [egg.heightAnchor constraintEqualToConstant:20].active = YES;
        [self.meterEggViews addObject:egg];
        [eggViews addObject:egg];
    }
    self.meterEggStack = [[UIStackView alloc] initWithArrangedSubviews:eggViews];
    self.meterEggStack.translatesAutoresizingMaskIntoConstraints = NO;
    self.meterEggStack.axis = UILayoutConstraintAxisHorizontal;
    self.meterEggStack.spacing = 3;
    self.meterEggStack.alignment = UIStackViewAlignmentCenter;
    [self.meterView addSubview:self.meterEggStack];
    self.meterChevron = [UILabel new];
    self.meterChevron.translatesAutoresizingMaskIntoConstraints = NO;
    self.meterChevron.text = @"›";
    self.meterChevron.font = [UIFont systemFontOfSize:20 weight:UIFontWeightHeavy];
    self.meterChevron.textColor = [PGGold() colorWithAlphaComponent:.8];
    [self.meterView addSubview:self.meterChevron];
    [self.meterView addSubview:self.bannerLabel];
    self.bannerLeading = [self.bannerLabel.leadingAnchor constraintEqualToAnchor:self.meterView.leadingAnchor constant:18];
    self.bannerTrailing = [self.bannerLabel.trailingAnchor constraintEqualToAnchor:self.meterView.trailingAnchor constant:-18];
    [NSLayoutConstraint activateConstraints:@[
        self.bannerLeading,
        self.bannerTrailing,
        [self.bannerLabel.topAnchor constraintEqualToAnchor:self.meterView.topAnchor],
        [self.bannerLabel.bottomAnchor constraintEqualToAnchor:self.meterView.bottomAnchor],
        [self.meterEggStack.leadingAnchor constraintEqualToAnchor:self.meterView.leadingAnchor constant:12],
        [self.meterEggStack.centerYAnchor constraintEqualToAnchor:self.meterView.centerYAnchor],
        [self.meterChevron.trailingAnchor constraintEqualToAnchor:self.meterView.trailingAnchor constant:-12],
        [self.meterChevron.centerYAnchor constraintEqualToAnchor:self.meterView.centerYAnchor],
    ]];

    // Cabinet
    self.machine = [UIView new];
    self.machine.translatesAutoresizingMaskIntoConstraints = NO;
    self.machine.backgroundColor = PGTColor(0x0F2E55, 0x302027);
    self.machine.layer.cornerRadius = 22;
    self.machine.layer.borderWidth = 4;
    self.machine.layer.borderColor = PGTColor(0x9FE4FF, 0xC77A4E).CGColor;
    if (self.vipMode) { self.machine.layer.borderWidth = 6; self.machine.layer.shadowOpacity = .55; }
    self.machine.layer.shadowColor = PGTColor(0x8EDBFF, 0xFF7A2E).CGColor;
    self.machine.layer.shadowRadius = 18;
    self.machine.layer.shadowOffset = CGSizeZero;
    self.machine.layer.shadowOpacity = 0;
    UIStackView *reelStack = [UIStackView new];
    reelStack.translatesAutoresizingMaskIntoConstraints = NO;
    reelStack.axis = UILayoutConstraintAxisHorizontal;
    reelStack.distribution = UIStackViewDistributionFillEqually;
    reelStack.spacing = 4;
    [self.machine addSubview:reelStack];
    for (int r = 0; r < PG_REELS; r++) {
        UIView *reel = [UIView new];
        reel.clipsToBounds = YES;
        reel.layer.cornerRadius = 8;
        reel.layer.borderWidth = 1.5;
        reel.layer.borderColor = [PGTColor(0x9FD8FF, 0xC77A4E) colorWithAlphaComponent:.85].CGColor;
        PGGradientView *paper = [[PGGradientView alloc] initWithFrame:CGRectZero];
        paper.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        paper.gradientLayer.colors = @[(id)PGTColor(0xF4FAFF, 0x624746).CGColor, (id)PGTColor(0xD5E8F7, 0x261E27).CGColor];
        [reel addSubview:paper];
        UIView *strip = [UIView new];
        [reel addSubview:strip];
        NSMutableArray<UIView *> *marks = [NSMutableArray array];
        for (int row = 0; row < PG_ROWS; row++) {
            UIView *mark = [UIView new];
            mark.hidden = YES;
            mark.userInteractionEnabled = NO;
            mark.layer.borderWidth = 3;
            mark.layer.cornerRadius = 8;
            [reel addSubview:mark];
            [marks addObject:mark];
        }
        PGGradientView *shade = [[PGGradientView alloc] initWithFrame:CGRectZero];
        shade.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        shade.userInteractionEnabled = NO;
        shade.gradientLayer.colors = @[(id)[PGTColor(0x66B9E8, 0xFF8A3E) colorWithAlphaComponent:.12].CGColor, (id)[UIColor clearColor].CGColor,
                                       (id)[UIColor clearColor].CGColor, (id)[PGTColor(0x66B9E8, 0xFF8A3E) colorWithAlphaComponent:.08].CGColor];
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
    self.totalBetLabel.textColor = [PGGold() colorWithAlphaComponent:.85];
    self.totalBetLabel.adjustsFontSizeToFitWidth = YES; self.totalBetLabel.minimumScaleFactor = .7;

    // The result line and the total-bet line sit on one frosted panel
    // under the cabinet.
    UIView *messagePanel = [UIView new];
    messagePanel.translatesAutoresizingMaskIntoConstraints = NO;
    messagePanel.layer.cornerRadius = 14;
    messagePanel.layer.borderWidth = 1;
    messagePanel.layer.borderColor = [PGTColor(0xB8ECFF, 0xE09A66) colorWithAlphaComponent:.7].CGColor;
    messagePanel.backgroundColor = [PGTColor(0x16487C, 0x4A2218) colorWithAlphaComponent:.85];
    messagePanel.clipsToBounds = YES;
    UIVisualEffectView *panelFrost = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    panelFrost.translatesAutoresizingMaskIntoConstraints = NO;
    panelFrost.contentView.backgroundColor = [PGTColor(0x0A2344, 0x1E0F0C) colorWithAlphaComponent:.35];
    [messagePanel addSubview:panelFrost];
    for (NSInteger side = 0; side < 2; side++) {
        UIImageView *flake = [[UIImageView alloc] initWithImage:(self.midnightFoundry ? PGFoundrySpark() : PGSnowImage())];
        flake.translatesAutoresizingMaskIntoConstraints = NO;
        flake.contentMode = UIViewContentModeScaleAspectFit;
        flake.userInteractionEnabled = NO;
        flake.alpha = .9;
        [messagePanel addSubview:flake];
        [self.messageSideViews addObject:flake];
        [NSLayoutConstraint activateConstraints:@[
            [flake.widthAnchor constraintEqualToConstant:14],
            [flake.heightAnchor constraintEqualToConstant:14],
            [flake.centerYAnchor constraintEqualToAnchor:messagePanel.centerYAnchor],
            side == 0 ? [flake.leadingAnchor constraintEqualToAnchor:messagePanel.leadingAnchor constant:8] : [flake.trailingAnchor constraintEqualToAnchor:messagePanel.trailingAnchor constant:-8]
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

    UIColor *deepRed = PGTColor(0x14487F, 0x6A2C1A);
    self.oddsButton = [self controlButton:NSLocalizedString(@"BRSlot.Navigation.Odds", nil) color:deepRed action:@selector(showPays)];
    self.betButton = [self controlButton:@"" color:deepRed action:@selector(cycleBet)];
    self.maxButton = [self controlButton:@"" color:PGC(0xDF9900) action:@selector(maxBet)];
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
    [self.maxButton setTitleColor:PGC(0x342000) forState:UIControlStateNormal];
    [self.maxButton setTitleColor:[PGC(0x342000) colorWithAlphaComponent:.85] forState:UIControlStateDisabled];
    self.maxButton.tintColor = PGC(0x342000);
    UIStackView *controls = [[UIStackView alloc] initWithArrangedSubviews:@[self.betButton, self.oddsButton, self.maxButton]];
    controls.translatesAutoresizingMaskIntoConstraints = NO;
    controls.axis = UILayoutConstraintAxisHorizontal;
    controls.distribution = UIStackViewDistributionFillEqually;
    controls.spacing = 10;
    self.controlsStack = controls;
    self.spinButton = [self controlButton:PGLoc(@"BRSlot.PG.Spin", NSLocalizedString(@"BRPenguinParadeSlot.Spin", nil)) color:PGC(0x087C2D) action:@selector(spinTapped)];
    [self.spinButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [self.spinButton setTitleColor:[UIColor colorWithWhite:1 alpha:.85] forState:UIControlStateDisabled];
    self.spinButton.layer.borderColor = PGC(0xA8F7C0).CGColor;
    self.spinButton.titleLabel.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBlack];
    self.spinButton.layer.borderWidth = 2.5;
    // Spin is the hero control: a glossy sheen across its top half and
    // a green glow in place of the plain drop shadow.
    ((PGControlButton *)self.spinButton).glossGradient.hidden = NO;
    self.spinButton.layer.shadowColor = PGC(0x2BD97B).CGColor;
    self.spinButton.layer.shadowOpacity = .5;
    self.spinButton.layer.shadowRadius = 16;
    self.spinButton.layer.shadowOffset = CGSizeMake(0, 4);
    // A soft shadow band across the button's middle, so the top gloss and
    // the bottom edge read as separate depths.
    self.spinMidShadow = [CAGradientLayer layer];
    self.spinMidShadow.colors = @[(id)UIColor.clearColor.CGColor, (id)[UIColor colorWithWhite:0 alpha:.22].CGColor, (id)UIColor.clearColor.CGColor];
    self.spinMidShadow.locations = @[@0.2, @0.5, @0.8];
    self.spinMidShadow.startPoint = CGPointMake(.5, 0);
    self.spinMidShadow.endPoint = CGPointMake(.5, 1);
    [self.spinButton.layer addSublayer:self.spinMidShadow];
    // Snowflakes flanking the SPIN label, tracking the title as it widens
    // for FREE SPINS.
    for (NSInteger side = 0; side < 2; side++) {
        UIImageView *flake = [[UIImageView alloc] initWithImage:(self.midnightFoundry ? PGFoundrySpark() : PGSnowImage())];
        flake.translatesAutoresizingMaskIntoConstraints = NO;
        flake.contentMode = UIViewContentModeScaleAspectFit;
        flake.userInteractionEnabled = NO;
        [self.spinButton addSubview:flake];
        [NSLayoutConstraint activateConstraints:@[
            [flake.widthAnchor constraintEqualToConstant:16],
            [flake.heightAnchor constraintEqualToConstant:16],
            [flake.centerYAnchor constraintEqualToAnchor:self.spinButton.titleLabel.centerYAnchor],
            side == 0 ? [flake.trailingAnchor constraintEqualToAnchor:self.spinButton.titleLabel.leadingAnchor constant:-10] : [flake.leadingAnchor constraintEqualToAnchor:self.spinButton.titleLabel.trailingAnchor constant:10]
        ]];
    }
    UILongPressGestureRecognizer *forceBonusHold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(forceBonusHold:)];
    forceBonusHold.minimumPressDuration = 10.0;
    forceBonusHold.cancelsTouchesInView = YES;
    [self.spinButton addGestureRecognizer:forceBonusHold];
    UILongPressGestureRecognizer *spinHold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(spinHeld:)];
    spinHold.minimumPressDuration = 1.0;
    [self.spinButton addGestureRecognizer:spinHold];
    forceBonusHold.delegate = self;
    spinHold.delegate = self;

    // Snow settled along the cabinet's top edge, and a decorative
    // arrow at each side of the reels. Neither takes touches.
    UIImageView *snowCap = [[UIImageView alloc] initWithImage:[[self slotArt] snowCapWithSize:CGSizeMake(400, 36)]];
    snowCap.translatesAutoresizingMaskIntoConstraints = NO;
    snowCap.contentMode = UIViewContentModeScaleToFill;
    snowCap.userInteractionEnabled = NO;
    UILabel *leftArrow = [UILabel new];
    leftArrow.translatesAutoresizingMaskIntoConstraints = NO;
    leftArrow.text = @"◀";
    leftArrow.font = [UIFont systemFontOfSize:15 weight:UIFontWeightHeavy];
    leftArrow.textColor = [PGGold() colorWithAlphaComponent:.8];
    leftArrow.shadowColor = [UIColor colorWithWhite:0 alpha:.6];
    leftArrow.shadowOffset = CGSizeMake(0, 1);
    leftArrow.userInteractionEnabled = NO;
    UILabel *rightArrow = [UILabel new];
    rightArrow.translatesAutoresizingMaskIntoConstraints = NO;
    rightArrow.text = @"▶";
    rightArrow.font = [UIFont systemFontOfSize:15 weight:UIFontWeightHeavy];
    rightArrow.textColor = [PGGold() colorWithAlphaComponent:.8];
    rightArrow.shadowColor = [UIColor colorWithWhite:0 alpha:.6];
    rightArrow.shadowOffset = CGSizeMake(0, 1);
    rightArrow.userInteractionEnabled = NO;

    [content addSubview:self.sceneryView]; [content addSubview:headerPenguin]; [content addSubview:titleExtrusion]; [content addSubview:title]; [content addSubview:subtitle];
    if (vipExtrusion) [content addSubview:vipExtrusion];
    if (self.vipTitleLabel) [content addSubview:self.vipTitleLabel];
    if (self.vipTitleLabel) {
        self.vipTitleCenterX = [self.vipTitleLabel.centerXAnchor constraintEqualToAnchor:title.centerXAnchor];
        [NSLayoutConstraint activateConstraints:@[
            self.vipTitleCenterX,
            [self.vipTitleLabel.centerYAnchor constraintEqualToAnchor:title.centerYAnchor constant:-2],
            [vipExtrusion.centerXAnchor constraintEqualToAnchor:self.vipTitleLabel.centerXAnchor constant:3],
            [vipExtrusion.centerYAnchor constraintEqualToAnchor:self.vipTitleLabel.centerYAnchor constant:3],
        ]];
    }
    [content bringSubviewToFront:headerPenguin];
    self.headerPenguinLeading = [headerPenguin.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:18];
    [content addSubview:self.infoCard]; [content addSubview:self.meterView];
    [content addSubview:self.machine]; [content addSubview:snowCap]; [content addSubview:leftArrow]; [content addSubview:rightArrow];
    [content addSubview:messagePanel];
    [content addSubview:controls]; [content addSubview:self.spinButton];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
        // Landscape: the machine stops growing at its portrait width and
    // centers, instead of stretching to the full screen width. On
    // portrait-width screens the full-width rule wins and nothing changes.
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
        self.headerPenguinLeading,
        [headerPenguin.topAnchor constraintEqualToAnchor:content.topAnchor constant:4],
        [headerPenguin.widthAnchor constraintEqualToConstant:68],
        [headerPenguin.heightAnchor constraintEqualToConstant:95],
        [titleExtrusion.topAnchor constraintEqualToAnchor:title.topAnchor constant:3],
        [titleExtrusion.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [titleExtrusion.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        self.infoInsetTop = [info.topAnchor constraintEqualToAnchor:self.infoCard.topAnchor constant:10],
        self.infoInsetBottom = [info.bottomAnchor constraintEqualToAnchor:self.infoCard.bottomAnchor constant:-10],
        self.infoInsetLeading = [info.leadingAnchor constraintEqualToAnchor:self.infoCard.leadingAnchor constant:14],
        self.infoInsetTrailing = [info.trailingAnchor constraintEqualToAnchor:self.infoCard.trailingAnchor constant:-14],
        self.meterHeightConstraint = [self.meterView.heightAnchor constraintGreaterThanOrEqualToConstant:44],
        [reelStack.topAnchor constraintEqualToAnchor:self.machine.topAnchor constant:12],
        [reelStack.bottomAnchor constraintEqualToAnchor:self.machine.bottomAnchor constant:-12],
        [reelStack.leadingAnchor constraintEqualToAnchor:self.machine.leadingAnchor constant:12],
        [reelStack.trailingAnchor constraintEqualToAnchor:self.machine.trailingAnchor constant:-12],
        [snowCap.leadingAnchor constraintEqualToAnchor:self.machine.leadingAnchor constant:-4],
        [snowCap.trailingAnchor constraintEqualToAnchor:self.machine.trailingAnchor constant:4],
        [snowCap.bottomAnchor constraintEqualToAnchor:self.machine.topAnchor constant:12],
        [snowCap.heightAnchor constraintEqualToConstant:20],
        [leftArrow.centerYAnchor constraintEqualToAnchor:self.machine.centerYAnchor],
        [leftArrow.centerXAnchor constraintEqualToAnchor:self.machine.leadingAnchor constant:8],
        [rightArrow.centerYAnchor constraintEqualToAnchor:self.machine.centerYAnchor],
        [rightArrow.centerXAnchor constraintEqualToAnchor:self.machine.trailingAnchor constant:-8],
        [self.messageLabel.heightAnchor constraintGreaterThanOrEqualToConstant:36],
    ]];
    // Portrait: the original scrolling column, unchanged.
    self.portraitConstraints = @[
        [title.topAnchor constraintEqualToAnchor:content.topAnchor constant:6],
        // Fixed at the penguin's home offset (18 + 68 + 4), not tied to the
        // penguin's trailing edge: the walk animates the penguin's leading
        // constraint, and a title anchored to it slid and narrowed along
        // with the penguin instead of staying put while it paces past.
        [title.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:90],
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
        [self.machine.topAnchor constraintEqualToAnchor:self.meterView.bottomAnchor constant:12],
        [self.machine.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [self.machine.widthAnchor constraintLessThanOrEqualToConstant:432],
        machineWidthFull,
        [messagePanel.topAnchor constraintEqualToAnchor:self.machine.bottomAnchor constant:10],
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
        [title.heightAnchor constraintLessThanOrEqualToConstant:64],
        [titleExtrusion.heightAnchor constraintLessThanOrEqualToConstant:64],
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

    // Ambient snowfall over the whole screen, kept gentle: a few
    // small flakes drifting down with a slight sideways wander. It is
    // a layer, so it never intercepts touches, and it sits above the
    // scroll content but below any overlay added later.
    self.snowEmitter = [CAEmitterLayer layer];
    self.snowEmitter.emitterShape = kCAEmitterLayerLine;
    self.snowEmitter.renderMode = kCAEmitterLayerUnordered;
    CAEmitterCell *flake = [CAEmitterCell emitterCell];
    flake.contents = (id)(self.midnightFoundry ? PGFoundrySpark() : PGSnowImage()).CGImage;
    flake.birthRate = 5;
    flake.lifetime = 16; flake.lifetimeRange = 4;
    flake.velocity = 34; flake.velocityRange = 18;
    flake.emissionLongitude = M_PI_2; flake.emissionRange = .35;
    flake.yAcceleration = 10;
    flake.xAcceleration = 2;
    flake.spin = 1; flake.spinRange = 2;
    flake.scale = .8; flake.scaleRange = .45;
    flake.alphaRange = .35; flake.alphaSpeed = -.02;
    self.snowEmitter.emitterCells = @[flake];
    [self.view.layer insertSublayer:self.snowEmitter below:self.scroll.layer];

    [self refreshBanner];
}

#pragma mark Reel layout

- (void)layoutReelsIfNeeded {
    if (self.reelViews.count != PG_REELS) return;
    CGFloat width = self.reelViews[0].bounds.size.width;
    if (width < 10 || _reelsMoving) return;
    if (_stripsBuilt && fabs(width - _cellSize) < 0.5) return;
    _cellSize = width;
    _stripsBuilt = YES;
    for (NSInteger r = 0; r < PG_REELS; r++) {
        [self configureStripForReel:r final:_board[r] old:_board[r] fillers:0];
        for (NSInteger row = 0; row < PG_ROWS; row++) {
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
        if (i == 0) symbol = PGFiller(NO);
        else if (i <= 3) symbol = fin[i - 1];
        else if (i < 4 + K) symbol = PGFiller(YES);
        else symbol = old[i - (4 + K)];
        cell.image = [[self slotArt] imageForSymbol:(PGSymbol)symbol size:imageSize];
    }
    strip.frame = CGRectMake(0, -s, s, total * s);
}

/// Seamless blur: a repeating pattern slid by exactly one period, forever, until
/// the result arrives.
- (void)startReelLoops {
    _reelsMoving = YES;
    CGFloat s = _cellSize, inset = s * 0.05;
    CGSize imageSize = CGSizeMake(s - 2 * inset, s - 2 * inset);
    NSInteger P = kPGLoopPeriod, total = P + 3;
    for (NSInteger r = 0; r < PG_REELS; r++) {
        UIView *strip = self.strips[r];
        NSMutableArray<UIImageView *> *cells = self.stripCells[r];
        int pattern[kPGLoopPeriod];
        for (NSInteger i = 0; i < P; i++) pattern[i] = PGFiller(NO);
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
            cell.image = [[self slotArt] imageForSymbol:(PGSymbol)pattern[i % P] size:imageSize];
        }
        strip.frame = CGRectMake(0, -(CGFloat)P * s, s, total * s);
        CABasicAnimation *loop = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
        loop.fromValue = @0;
        loop.toValue = @((CGFloat)P * s);
        loop.duration = P / kPGLoopSpeed;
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

- (NSArray<NSNumber *> *)activeBets { return self.vipMode ? PGVIPBets() : PGBets(); }
- (NSString *)betDefaultsKey { return [self slotDefaultsKey:self.vipMode ? kPGVIPBetKey : kPGBetKey]; }
- (NSInteger)betPerLine { return [self activeBets][_betIndex].integerValue; }

- (void)refreshLabels {
    self.balanceLabel.text = [NSString stringWithFormat:PGLoc(@"BRSlot.Balance.Value", NSLocalizedString(@"BRPenguinParadeSlot.LdEzCoins", nil)), EZCommaBalance(_balance)];
    NSInteger lines = _bonusMode ? _bonusLines : _lines, bet = _bonusMode ? _bonusBet : [self betPerLine];
    [self.betButton setTitle:[NSString stringWithFormat:PGLoc(@"BRSlot.PG.Bet", NSLocalizedString(@"BRPenguinParadeSlot.BetLineNLd", nil)), (long)bet] forState:UIControlStateNormal];
    [self.maxButton setTitle:[NSString stringWithFormat:PGLoc(@"BRSlot.PG.MaxBet", NSLocalizedString(@"BRPenguinParadeSlot.MaxBetNLdSpin", nil)), (long)(PG_MAX_LINES * [self activeBets].lastObject.integerValue)] forState:UIControlStateNormal];
    self.totalBetLabel.text = _bonusMode ? PGLoc(@"BRSlot.PG.FreeNoWager", NSLocalizedString(@"BRPenguinParadeSlot.FreeSpinsNoWagerTaken", nil))
        : [NSString stringWithFormat:PGLoc(@"BRSlot.PG.TotalBet", @"TOTAL BET  %ld COINS"), (long)(lines * bet)];
}

- (void)refreshBanner {
    if (_bonusMode) {
        NSString *mult = _bonusMult > 0 ? [NSString stringWithFormat:@"%ld", (long)_bonusMult] : @"?";
        self.bannerLabel.text = [NSString stringWithFormat:PGLoc(@"BRSlot.PG.FreeSpinsLeft", NSLocalizedString(@"BRPenguinParadeSlot.FreeSpinsLdLeftWon", nil)), (long)_freeRemaining, mult, PGNum(_bonusTotal)];
        self.bannerLabel.textColor = PGC(0xFFE48F);
        // The free-spin readout needs the whole bar.
        self.meterEggStack.hidden = YES;
        self.meterChevron.hidden = YES;
        self.bannerLeading.constant = self.landscapeLayoutActive ? 8 : 18;
        self.bannerTrailing.constant = self.landscapeLayoutActive ? -8 : -18;
        for (UIImageView *egg in self.meterEggViews) [egg.layer removeAnimationForKey:@"pgEggShine"];
    } else {
        self.bannerLabel.text = PGT(@"BRSlot.PG.Hint", NSLocalizedString(@"BRPenguinParadeSlot.3GoldenEggsTriggersBonusGame", nil), NSLocalizedString(@"BRPenguinParadeSlot.3MoltenCoresUnlockFreeSpins", nil));
        self.bannerLabel.textColor = PGGold();
        // In the landscape rail the eggs and chevron leave no room
        // for the hint, so the text takes the whole pill there.
        self.meterEggStack.hidden = self.landscapeLayoutActive;
        self.meterChevron.hidden = self.landscapeLayoutActive;
        self.bannerLeading.constant = self.landscapeLayoutActive ? 8 : 86;
        self.bannerTrailing.constant = self.landscapeLayoutActive ? -8 : -32;
        // A slow shine rolling across the three eggs, one after another.
        for (NSUInteger i = 0; i < self.meterEggViews.count; i++) {
            CALayer *layer = self.meterEggViews[i].layer;
            if ([layer animationForKey:@"pgEggShine"]) continue;
            CABasicAnimation *shine = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
            shine.fromValue = @1; shine.toValue = @1.08;
            shine.duration = .55; shine.autoreverses = YES; shine.repeatCount = HUGE_VALF;
            shine.beginTime = CACurrentMediaTime() + i * .16;
            [layer addAnimation:shine forKey:@"pgEggShine"];
        }
    }
}

/// A springy pop on the win figure and a flash of the card's glow
/// whenever a win lands.
- (void)pulseWin {
    self.winLabel.transform = CGAffineTransformMakeScale(1.25, 1.25);
    [UIView animateWithDuration:.45 delay:0 usingSpringWithDamping:.4 initialSpringVelocity:.6 options:0 animations:^{
        self.winLabel.transform = CGAffineTransformIdentity;
    } completion:nil];
    CABasicAnimation *glow = [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
    glow.fromValue = @.35; glow.toValue = @.95;
    glow.duration = .22; glow.autoreverses = YES; glow.repeatCount = 1;
    [self.infoCard.layer addAnimation:glow forKey:@"pgWinGlow"];
}

- (void)setMessage:(NSString *)text highlight:(BOOL)highlight {
    self.messageLabel.text = text;
    self.messageLabel.textColor = highlight ? PGC(0xFFD86B) : [UIColor colorWithWhite:.85 alpha:1];
}

- (void)updateControls {
    BOOL idle = !_busy && !_bonusMode && _freeRemaining == 0 && !_pickPending;
    for (UIButton *button in @[self.betButton, self.maxButton]) {
        button.enabled = idle;
        button.alpha = idle ? 1 : 0.65;
    }
    // SPIN stays live while busy: a tap slam-stops the reveal (once
    // the server has answered) and respins; while auto-spinning it
    // stops auto-spin instead.
    self.spinButton.enabled = YES;
    self.spinButton.alpha = 1;
    // While auto-spin runs, the spin button stays live so a tap can stop
    // it, and its title reads STOP.
    if (_autoSpin) { self.spinButton.enabled = YES; self.spinButton.alpha = 1; }
    [self.spinButton setTitle:_autoSpin ? PGLoc(@"BRSlot.PG.AutoSpin.Stop", NSLocalizedString(@"BRPenguinParadeSlot.Stop", nil)) : (_bonusMode ? PGLoc(@"BRSlot.PG.FreeSpinsButton", NSLocalizedString(@"BRPenguinParadeSlot.FreeSpins", nil)) : PGLoc(@"BRSlot.PG.Spin", NSLocalizedString(@"BRPenguinParadeSlot.Spin", nil))) forState:UIControlStateNormal];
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
    _lines = PG_MAX_LINES;
    _betIndex = (NSInteger)[self activeBets].count - 1;
    [NSUserDefaults.standardUserDefaults setInteger:_lines forKey:[self slotDefaultsKey:kPGLinesKey]];
    [NSUserDefaults.standardUserDefaults setInteger:_betIndex forKey:[self betDefaultsKey]];
    [self refreshLabels];
    [self checkBalanceSilently];
    [self spinTapped];
}
// Silent balance verification: refreshes the cached balance the spin path
// trusts. Runs on screen entry and whenever the bet changes; never blocks
// a spin and never puts a "checking" message on screen.
- (void)checkBalanceSilently {
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        if (self->_busy || self->_leaving) return;
        self->_balance = balance;
        self->_balanceChecked = YES;
        [self refreshLabels];
    }];
}


- (void)showPays {
    PGPaytableViewController *pays = [PGPaytableViewController new];
    pays.midnightFoundry = self.midnightFoundry;
    pays.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:pays animated:YES completion:nil];
}

- (void)showCoinStore {
    if (self.presentedViewController) return;
    EZCoinStoreViewController *store = [EZCoinStoreViewController new];
    store.showLowCoinsWarning = YES;
    store.triggeringFeatureName = PGT(@"BRSlot.PG.StoreFeature", @"Penguin Parade", @"Midnight Foundry");
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:store];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

#pragma mark Server

- (void)request:(NSDictionary *)payload completion:(void (^)(NSDictionary *result, NSString *error, NSInteger status))completion {
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *authError) {
        if (!token) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, PGT(@"BRSlot.PG.SignIn", @"Please sign in to play Penguin Parade.", @"Please sign in to play Midnight Foundry."), 401); });
            return;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[EZSupabaseURL stringByAppendingString:(self.midnightFoundry ? @"/functions/v1/ez-midnight-foundry-spin" : @"/functions/v1/ez-penguin-parade-spin")]]];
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
            else if (status < 200 || status >= 300) error = PGString(result[@"reason"]) ?: PGString(result[@"error"]) ?: PGLoc(@"BRSlot.PG.RequestFailed", @"The request failed. Your balance is unchanged.");
            dispatch_async(dispatch_get_main_queue(), ^{ completion(result, error, status); });
        }] resume];
    }];
}

/// Syncs balance and any in-progress bonus, and resumes it if the player left
/// mid-way (including an egg pick that was never made).
- (void)refreshState {
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        if (self->_busy) return;
        self->_balance = balance;
        self->_balanceChecked = YES;
        [self refreshLabels];
    }];
    [self request:@{@"action": @"status"} completion:^(NSDictionary *result, NSString *error, NSInteger status) {
        if (self->_leaving || self->_busy || !result || error) return;
        self->_freeRemaining = PGInteger(result[@"free_spins_remaining"]);
        self->_pickPending = PGBool(result[@"pick_pending"]);
        self->_bonusMult = PGInteger(result[@"multiplier"]);
        self->_bonusTotal = PGInteger(result[@"bonus_total"]);
        if (result[@"meter_eggs"]) {
            if (PGInteger(result[@"meter_size"]) > 0) self->_meterSize = PGInteger(result[@"meter_size"]);
            self->_meterEggs = MAX(0, MIN(self->_meterSize, PGInteger(result[@"meter_eggs"])));
            [self updateMeterAnimated:YES];
        }
        if (self->_freeRemaining > 0) {
            self->_bonusLines = MAX(1, MIN(PG_MAX_LINES, PGInteger(result[@"lines"])));
            self->_bonusBet = PGInteger(result[@"bet_per_line"]) ?: 1;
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
    }];
}

- (void)resumeBonus {
    if (_busy || _freeRemaining <= 0) return;
    _busy = YES;
    [self enterBonusMode];
    [self setMessage:PGLoc(@"BRSlot.PG.Resuming", NSLocalizedString(@"BRPenguinParadeSlot.ResumingYourFreeSpins", nil)) highlight:YES];
    if (_pickPending) [self after:0.8 do:^{ [self presentCardPick]; }];
    else [self after:1.0 do:^{ [self beginSpinFree:YES]; }];
}

#pragma mark Spinning

// Test back door: a 10-second hold on SPIN arms a forced bonus for
// the next paid spin (a heavy buzz confirms it armed). The server
// honors force_bonus only for the owner's accounts, so for every
// other player the hold does nothing at all.
- (void)forceBonusHold:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    // _busy no longer blocks the arm: a 10-second hold now starts
    // auto-spin at the 1-second mark, and the arm simply lands on
    // whichever paid spin comes next.
    if (_pickPending) return;
    _forceBonusArmed = YES;
    [self haptic:UIImpactFeedbackStyleHeavy];
}

// Both SPIN-button holds track the same touch. Without simultaneous
// recognition the 1-second hold recognizer fails the 10-second one
// on every press (the default exclusivity between recognizers on
// one view), so the long hold could never land once the shorter
// hold existed.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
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
/// idle again. It stops on a tap, on leaving, on a spin error, and
/// when the balance cannot cover the bet.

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
    for (int r = 0; r < PG_REELS; r++)
        for (int row = 0; row < PG_ROWS; row++) _board[r][row] = _grid[r][row];
    [self finishSpin];
}

- (void)spinHeld:(UILongPressGestureRecognizer *)press {
    if (press.state != UIGestureRecognizerStateBegan) return;
    if (_busy || _bonusMode || _freeRemaining > 0 || _pickPending || _autoSpin) return;
    _spinHoldConsumed = YES;
    _autoSpin = YES;
    [self updateControls];
    [self haptic:UIImpactFeedbackStyleMedium];
    [self setMessage:PGLoc(@"BRSlot.PG.AutoSpin.On", NSLocalizedString(@"BRPenguinParadeSlot.AutoSpinOnTapSpinTo", nil)) highlight:YES];
    [self autoSpinNext];
}

- (void)ez_stopAutoSpinOnBackground {
    [self stopAutoSpin];
}

- (void)stopAutoSpin {
    if (!_autoSpin) return;
    _autoSpin = NO;
    [self updateControls];
    [self setMessage:PGLoc(@"BRSlot.PG.AutoSpin.Off", NSLocalizedString(@"BRPenguinParadeSlot.AutoSpinOff", nil)) highlight:NO];
}

- (void)autoSpinNext {
    if (!_autoSpin || _leaving || _busy || _bonusMode || _freeRemaining > 0 || _pickPending) return;
    NSInteger wager = _lines * [self betPerLine];
    if (_balanceChecked && _balance < wager) {
        [self stopAutoSpin];
        [self setMessage:[NSString stringWithFormat:PGLoc(@"BRSlot.PG.NeedCoins", NSLocalizedString(@"BRPenguinParadeSlot.YouNeedLdCoinsForThat", nil)), (long)wager] highlight:NO];
        [self showCoinStore];
        return;
    }
    [self fireSpin];
}

- (void)fireSpin {
    if (_busy || _bonusMode || _freeRemaining > 0 || _pickPending) return;
    NSInteger wager = _lines * [self betPerLine];
    if (_balanceChecked) {
        // Balance was verified on entry, after the last settled spin, or on
        // the last bet change — trust the cache and fire immediately
        // instead of waiting on a round trip.
        if (_balance < wager) {
            [self setMessage:[NSString stringWithFormat:PGLoc(@"BRSlot.PG.NeedCoins", NSLocalizedString(@"BRPenguinParadeSlot.YouNeedLdCoinsForThat", nil)), (long)wager] highlight:NO];
            [self showCoinStore];
            return;
        }
        [self beginSpinFree:NO];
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
            [self beginSpinFree:NO];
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
            [self setMessage:[NSString stringWithFormat:PGLoc(@"BRSlot.PG.NeedCoins", NSLocalizedString(@"BRPenguinParadeSlot.YouNeedLdCoinsForThat", nil)), (long)wager] highlight:NO];
            [self showCoinStore];
            return;
        }
        [self beginSpinFree:NO];
    }];
}

- (void)beginSpinFree:(BOOL)free {

    _winGen++;                   // cancel any win presentation still playing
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
    [self setMessage:PGLoc(@"BRSlot.Spinning", NSLocalizedString(@"BRPenguinParadeSlot.Spinning", nil)) highlight:NO];
    [self startReelLoops];
    [self.audio playSpinStart];
    [self haptic:UIImpactFeedbackStyleMedium];

    NSUInteger epoch = _epoch;
    NSMutableDictionary *spinBody = [@{@"lines": @(lines), @"bet_per_line": @(bet)} mutableCopy];
    if (_forceBonusArmed && !free) { spinBody[@"force_bonus"] = @YES; _forceBonusArmed = NO; }
    if (self.vipMode) spinBody[@"vip"] = @YES;
    [self request:spinBody completion:^(NSDictionary *result, NSString *error, NSInteger status) {
        if (self->_epoch != epoch || self->_leaving) return;
        if (error || ![self parseResult:result]) {
            [self failSpin:error ?: PGLoc(@"BRSlot.PG.BadResponse", @"Unexpected response. Your balance is unchanged.") status:status];
            return;
        }
        [self revealResult:result];
    }];
}

- (void)failSpin:(NSString *)message status:(NSInteger)status {
    [EZAppErrorReporter reportSource:(self.midnightFoundry ? @"midnight_foundry" : @"penguin_parade") code:@"spin_failed" message:message];
    _autoSpin = NO;
    _balanceChecked = NO;
    [self stopReelLoops];
    _reelsMoving = NO;
    [self.audio stopDrumRoll];
    _stripsBuilt = NO;
    [self layoutReelsIfNeeded];                 // puts the previous board back
    _busy = NO;
    [self updateControls];
    [self setMessage:message highlight:NO];
    self.messageLabel.textColor = UIColor.systemOrangeColor;
    [self refreshState];                        // the server may have settled; re-sync
    if (status == 402) [self showCoinStore];
    if (_freeRemaining > 0 || _bonusMode) _busy = NO;
}

- (BOOL)parseResult:(NSDictionary *)result {
    NSArray *reels = result[@"reels"];
    if (![reels isKindOfClass:NSArray.class] || reels.count != PG_REELS) return NO;
    int grid[PG_REELS][PG_ROWS], perReel[PG_REELS] = {0}, eggs = 0;
    for (NSInteger c = 0; c < PG_REELS; c++) {
        NSArray *column = reels[c];
        if (![column isKindOfClass:NSArray.class] || column.count != PG_ROWS) return NO;
        for (NSInteger row = 0; row < PG_ROWS; row++) {
            if (![column[row] isKindOfClass:NSString.class]) return NO;
            NSUInteger index = [PGSymbolNames() indexOfObject:column[row]];
            if (index == NSNotFound) return NO;
            grid[c][row] = (int)index;
            if (index == PGSymbolEgg) { perReel[c]++; eggs++; }
        }
    }
    memcpy(_grid, grid, sizeof(grid));
    memcpy(_eggsOnReel, perReel, sizeof(perReel));
    _eggTotal = eggs;
    return YES;
}

/// Lands the reels left to right. Once two eggs are showing, every remaining
/// reel takes longer so the drum roll has time to build.
- (void)revealResult:(NSDictionary *)result {
    self.result = result;
    [EZRewardsManager.shared syncSoon];   // rewards: count this round and roll its item drop on the server
    if (_slamRespin) { [self slamSettleNow]; return; }
    [self stopReelLoops];
    CGFloat s = _cellSize;
    double stopAt[PG_REELS];
    double t = 0.7;
    int eggsBefore = 0;
    for (int r = 0; r < PG_REELS; r++) {
        if (r > 0) {
            t += 0.30;
            if (eggsBefore >= 2 && eggsBefore < PG_MAX_SCATTERS) t += 0.65;
        }
        stopAt[r] = t;
        eggsBefore += _eggsOnReel[r];
    }
    NSUInteger epoch = _epoch;
    NSUInteger revealGen = _winGen;
    for (NSInteger r = 0; r < PG_REELS; r++) {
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
    for (int row = 0; row < PG_ROWS; row++) _board[reel][row] = _grid[reel][row];
    int before = 0;
    for (int r = 0; r < reel; r++) before += _eggsOnReel[r];
    int here = _eggsOnReel[reel];
    int total = before + here;
    [self.audio playReelStop:reel];
    [self haptic:here ? UIImpactFeedbackStyleHeavy : UIImpactFeedbackStyleLight];

    // Same bell for every egg, one pentatonic step higher each time.
    int k = 0;
    for (int row = 0; row < PG_ROWS; row++) {
        if (_grid[reel][row] != PGSymbolEgg) continue;
        NSInteger noteIndex = before + k;
        NSInteger rowCopy = row;
        [self after:0.05 + k * 0.17 do:^{
            [self.audio playScatterNoteAtIndex:noteIndex];
            [self pulseEggAtReel:reel row:rowCopy];
        }];
        k++;
    }
    // The drum roll starts with the second egg and grows with each one after.
    if (total >= 2 && total < PG_MAX_SCATTERS && reel < PG_REELS - 1) {
        NSInteger level = MIN(3, total - 1);
        [self after:(here ? 0.3 + here * 0.1 : 0) do:^{ [self.audio startDrumRollLevel:level]; }];
    }
    if (total == PG_MAX_SCATTERS && here > 0) {
        [self.audio stopDrumRoll];
        [self after:0.3 + here * 0.17 do:^{ [self celebrateEggs:PG_MAX_SCATTERS]; }];
    }
    if (reel == PG_REELS - 1) {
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
    NSInteger awarded = PGInteger(res[@"free_spins_awarded"]);
    NSInteger balance = PGInteger(res[@"balance"]);
    _lastAwarded = awarded;
    _freeRemaining = PGInteger(res[@"free_spins_remaining"]);
    _pickPending = PGBool(res[@"pick_pending"]);
    if (free) {
        _bonusTotal = PGInteger(res[@"bonus_total"]);
    } else if (awarded > 0) {
        _bonusLines = _lines; _bonusBet = [self betPerLine]; _bonusMult = 0; _bonusTotal = 0;
    }
    [EZEntitlementManager.shared applyKnownBalance:balance];

    NSTimeInterval wait = 0;
    if (awarded > 0 && _eggTotal < PG_MAX_SCATTERS) {
        if (_eggTotal >= 4) [self.audio playCrash];
        [self.audio playBonusFanfare];
        [self celebrateEggs:_eggTotal];
    } else if (_eggTotal == 2) {
        [self.audio playNearMissSigh];
    }
    // Ordinary settled spin with no eggs to feed the meter: payout is
    // already credited, so SPIN re-enables right now while the win
    // lines celebrate; tapping it cancels the presentation and spins
    // again. Egg/meter and bonus/pick sequences keep their lockout.
    if (!free && awarded == 0 && !_pickPending && _freeRemaining == 0 && _eggTotal == 0 && !PGBool(res[@"meter_filled"])) {
        _winFromBalance = _balance; _winFromSet = YES;
        _balance = balance - PGInteger(res[@"meter_payout"]);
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
    wait = MAX(0, _celebrationEnd - CACurrentMediaTime());
    NSUInteger winGen = _winGen;
    [self after:wait + 0.15 do:^{
        if (winGen != self->_winGen) return;
        [self presentWinsThen:^{ [self feedMeterThen:^{ [self afterSpin]; }]; }];
    }];
}

- (void)afterSpin {
    BOOL triggered = _lastAwarded > 0;
    if (_spinFree) {
        if (_freeRemaining > 0) {
            if (triggered) {
                [self setMessage:[NSString stringWithFormat:PGLoc(@"BRSlot.PG.MoreSpins", NSLocalizedString(@"BRPenguinParadeSlot.LdMoreFreeSpins", nil)), (long)_lastAwarded] highlight:YES];
            }
            [self refreshBanner];
            [self after:triggered ? 1.7 : 0.9 do:^{ [self beginSpinFree:YES]; }];
        } else {
            [self showSummary];
        }
        return;
    }
    if (triggered) {
        [self highlightEggsSticky];
        [self enterBonusMode];
        [self after:0.7 do:^{ [self presentCardPick]; }];
        return;
    }
    _busy = NO;
    [self updateControls];
    if (_autoSpin) {
        [self after:0.45 do:^{ [self autoSpinNext]; }];
        return;
    }
    if (_balance <= 0) [self after:0.5 do:^{ [self showCoinStore]; }];
}

#pragma mark Egg meter

- (CGFloat)meterFillWidthForEggs:(NSInteger)eggs {
    CGFloat w = self.meterView.bounds.size.width, h = self.meterView.bounds.size.height;
    if (eggs <= 0 || _meterSize <= 0) return 0;
    return MIN(w, MAX(h * 0.7, w * MIN(1.0, (CGFloat)eggs / _meterSize)));   // never a sliver
}

- (void)updateMeterAnimated:(BOOL)animated {
    CGFloat w = self.meterView.bounds.size.width, h = self.meterView.bounds.size.height;
    if (w < 1) return;
    self.meterGradient.frame = CGRectMake(0, 0, w, h);          // fixed, so colour maps to meter position
    [NSUserDefaults.standardUserDefaults setInteger:_meterEggs forKey:[self slotDefaultsKey:kPGMeterKey]];
    CGRect target = CGRectMake(0, 0, [self meterFillWidthForEggs:_meterEggs], h);
    if (animated) {
        [UIView animateWithDuration:0.28 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseOut animations:^{ self.meterFill.frame = target; } completion:nil];
    } else {
        self.meterFill.frame = target;
    }
    // Nearly full: the rim pulses to tease the explosion.
    BOOL near = _meterSize > 0 && (CGFloat)_meterEggs / _meterSize >= 0.85;
    if (near && ![self.meterView.layer animationForKey:@"pgNear"]) {
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"borderColor"];
        pulse.fromValue = (id)[PGGold() colorWithAlphaComponent:.65].CGColor;
        pulse.toValue = (id)UIColor.whiteColor.CGColor;
        pulse.duration = 0.5; pulse.autoreverses = YES; pulse.repeatCount = HUGE_VALF;
        [self.meterView.layer addAnimation:pulse forKey:@"pgNear"];
    } else if (!near) {
        [self.meterView.layer removeAnimationForKey:@"pgNear"];
    }
}

/// A small flourish on the meter each time an egg lands in it.
- (void)bumpMeter {
    [UIView animateWithDuration:0.09 animations:^{ self.meterView.transform = CGAffineTransformMakeScale(1.035, 1.12); }
                     completion:^(BOOL f) { [UIView animateWithDuration:0.16 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:0 options:0 animations:^{ self.meterView.transform = CGAffineTransformIdentity; } completion:nil]; }];
}

/// After the wins: every golden egg on the board flies off its reel into the
/// meter with a whoosh. If that fills the meter, it explodes and pays out.
- (void)feedMeterThen:(dispatch_block_t)completion {
    NSDictionary *res = self.result;
    if (PGInteger(res[@"meter_size"]) > 0) _meterSize = PGInteger(res[@"meter_size"]);
    BOOL hasMeter = res[@"meter_eggs"] != nil;
    BOOL filled = PGBool(res[@"meter_filled"]);
    NSInteger payout = PGInteger(res[@"meter_payout"]);
    NSInteger after = MAX(0, MIN(_meterSize, PGInteger(res[@"meter_eggs"])));
    NSInteger finalBalance = PGInteger(res[@"balance"]);
    if (!hasMeter || _eggTotal <= 0) {
        if (hasMeter) { _meterEggs = after; [self updateMeterAnimated:YES]; }
        completion();
        return;
    }
    // Where every egg starts: its cell, in screen coordinates.
    NSMutableArray<NSValue *> *starts = [NSMutableArray array];
    CGFloat s = _cellSize;
    for (int r = 0; r < PG_REELS; r++) for (int row = 0; row < PG_ROWS; row++) {
        if (_grid[r][row] != PGSymbolEgg) continue;
        CGRect cell = [self.reelViews[r] convertRect:CGRectMake(0, row * s, s, s) toView:self.view];
        [starts addObject:[NSValue valueWithCGRect:CGRectInset(cell, s * 0.05, s * 0.05)]];
    }
    NSInteger count = starts.count;
    NSInteger before = _meterEggs;
    __block NSInteger arrived = 0;
    NSUInteger epoch = _epoch;
    for (NSInteger k = 0; k < count; k++) {
        CGRect start = starts[k].CGRectValue;
        NSTimeInterval delay = k * 0.15;
        [self after:delay do:^{
            if (self->_leaving || self->_epoch != epoch) return;
            UIImageView *egg = [[UIImageView alloc] initWithImage:[[self slotArt] imageForSymbol:PGSymbolEgg size:start.size]];
            egg.frame = start;
            egg.layer.shadowColor = PGC(0xFFD86B).CGColor;
            egg.layer.shadowOpacity = 1; egg.layer.shadowRadius = 12; egg.layer.shadowOffset = CGSizeZero;
            [self.view addSubview:egg];
            [self.audio playEggWhooshAtIndex:k];

            NSInteger expected = MIN(self->_meterSize, before + k + 1);
            CGPoint edge = [self.meterView convertPoint:CGPointMake([self meterFillWidthForEggs:expected] - 10, self.meterView.bounds.size.height / 2) toView:self.view];
            CGPoint from = egg.center;
            CGPoint control = CGPointMake((from.x + edge.x) / 2 + (k % 2 ? 60 : -60), MIN(from.y, edge.y) - 70);
            UIBezierPath *path = [UIBezierPath bezierPath];
            [path moveToPoint:from];
            [path addQuadCurveToPoint:edge controlPoint:control];

            // Sparkle trail: little glows left behind along the arc.
            for (int t = 1; t <= 6; t++) {
                [self after:0.07 * t do:^{
                    CGPoint here = egg.layer.presentationLayer ? egg.layer.presentationLayer.position : egg.center;
                    UIView *spark = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 8)];
                    spark.center = here;
                    spark.layer.cornerRadius = 4;
                    spark.backgroundColor = PGC(0xFFE48F);
                    spark.layer.shadowColor = PGC(0xFFE48F).CGColor; spark.layer.shadowOpacity = 1; spark.layer.shadowRadius = 5; spark.layer.shadowOffset = CGSizeZero;
                    [self.view insertSubview:spark belowSubview:egg];
                    [UIView animateWithDuration:0.35 animations:^{ spark.alpha = 0; spark.transform = CGAffineTransformMakeScale(0.2, 0.2); } completion:^(BOOL f) { [spark removeFromSuperview]; }];
                }];
            }
            CAKeyframeAnimation *fly = [CAKeyframeAnimation animationWithKeyPath:@"position"];
            fly.path = path.CGPath;
            fly.duration = 0.5;
            fly.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.55 :0.0 :0.8 :0.6];   // ease-in: it accelerates into the meter
            fly.fillMode = kCAFillModeForwards; fly.removedOnCompletion = NO;
            CABasicAnimation *shrink = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
            shrink.fromValue = @1.0; shrink.toValue = @0.3; shrink.duration = 0.5;
            shrink.fillMode = kCAFillModeForwards; shrink.removedOnCompletion = NO;
            CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
            spin.fromValue = @0; spin.toValue = @(M_PI * (k % 2 ? 2 : -2)); spin.duration = 0.5;
            spin.fillMode = kCAFillModeForwards; spin.removedOnCompletion = NO;
            [CATransaction begin];
            [CATransaction setCompletionBlock:^{
                [egg removeFromSuperview];
                if (self->_leaving || self->_epoch != epoch) return;
                self->_meterEggs = expected;
                [self updateMeterAnimated:YES];
                [self bumpMeter];
                [self haptic:UIImpactFeedbackStyleLight];
                arrived++;
                if (arrived == count) {
                    [self after:0.25 do:^{
                        if (self->_leaving || self->_epoch != epoch) return;
                        if (filled) {
                            self->_meterEggs = self->_meterSize;
                            [self updateMeterAnimated:YES];
                            [self explodeMeterWithPayout:payout newBalance:finalBalance remainder:after completion:completion];
                        } else {
                            self->_meterEggs = after;
                            [self updateMeterAnimated:YES];
                            completion();
                        }
                    }];
                }
            }];
            [egg.layer addAnimation:fly forKey:@"fly"];
            [egg.layer addAnimation:shrink forKey:@"shrink"];
            [egg.layer addAnimation:spin forKey:@"spin"];
            [CATransaction commit];
        }];
    }
}

/// Meter full: it charges, shakes, flashes and bursts into eggs, coins and ice
/// shards, a coin shower falls, the prize counts up and the meter starts over.
- (void)explodeMeterWithPayout:(NSInteger)payout newBalance:(NSInteger)newBalance remainder:(NSInteger)remainder completion:(dispatch_block_t)completion {
    UIView *host = self.view;
    CGPoint center = [self.meterView.superview convertPoint:self.meterView.center toView:host];
    NSUInteger epoch = _epoch;
    self.bannerLabel.text = PGT(@"BRSlot.PG.MeterFull", NSLocalizedString(@"BRPenguinParadeSlot.EggMeterFull", nil), NSLocalizedString(@"BRPenguinParadeSlot.ForgeMeterFull", nil));
    self.bannerLabel.textColor = UIColor.whiteColor;
    [self.audio playMeterCharge];
    [self haptic:UIImpactFeedbackStyleMedium];

    // 1. Charge: the meter trembles harder and glows.
    CAKeyframeAnimation *shake = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
    NSMutableArray *xs = [NSMutableArray array];
    for (int i = 0; i < 36; i++) [xs addObject:@((i % 2 ? 1 : -1) * (1.0 + 7.0 * i / 36.0))];
    [xs addObject:@0];
    shake.values = xs; shake.duration = 1.3;
    [self.meterView.layer addAnimation:shake forKey:@"pgShake"];
    self.meterView.layer.masksToBounds = NO;
    self.meterView.layer.shadowColor = PGC(0xFFE48F).CGColor;
    self.meterView.layer.shadowOffset = CGSizeZero;
    CABasicAnimation *glow = [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
    glow.fromValue = @0; glow.toValue = @1; glow.duration = 1.3; glow.fillMode = kCAFillModeForwards; glow.removedOnCompletion = NO;
    [self.meterView.layer addAnimation:glow forKey:@"pgGlow"];
    self.meterView.layer.shadowRadius = 22;
    for (int i = 0; i < 4; i++) {            // rising white flashes on the fill
        [self after:0.2 + i * 0.3 do:^{
            [UIView animateWithDuration:0.12 animations:^{ self.meterFill.alpha = 0.45; } completion:^(BOOL f) { [UIView animateWithDuration:0.12 animations:^{ self.meterFill.alpha = 1; }]; }];
            [self haptic:UIImpactFeedbackStyleLight];
        }];
    }

    // 2. Boom.
    [self after:1.4 do:^{
        if (self->_leaving || self->_epoch != epoch) { completion(); return; }
        [self.audio playMeterBoom];
        [self haptic:UIImpactFeedbackStyleHeavy];
        [self after:0.12 do:^{ [self haptic:UIImpactFeedbackStyleHeavy]; }];

        UIView *flash = [[UIView alloc] initWithFrame:host.bounds];
        flash.backgroundColor = UIColor.whiteColor; flash.userInteractionEnabled = NO; flash.alpha = 0.9;
        [host addSubview:flash];
        [UIView animateWithDuration:0.55 animations:^{ flash.alpha = 0; } completion:^(BOOL f) { [flash removeFromSuperview]; }];

        for (int i = 0; i < 3; i++) {        // expanding shock rings
            UIView *ring = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 60, 60)];
            ring.center = center; ring.userInteractionEnabled = NO;
            ring.layer.cornerRadius = 30;
            ring.layer.borderWidth = 5 - i;
            ring.layer.borderColor = (i == 1 ? PGTColor(0x6FD6FF, 0xFF7A1E) : PGC(0xFFE48F)).CGColor;
            ring.alpha = 0.95;
            [host addSubview:ring];
            [UIView animateWithDuration:0.9 delay:0.1 * i options:UIViewAnimationOptionCurveEaseOut animations:^{
                ring.transform = CGAffineTransformMakeScale(12 + i * 3, 12 + i * 3);
                ring.alpha = 0;
            } completion:^(BOOL f) { [ring removeFromSuperview]; }];
        }

        // One-shot burst of eggs, coins and ice shards from the meter.
        CAEmitterLayer *burst = [CAEmitterLayer layer];
        burst.frame = host.bounds;
        burst.emitterPosition = center;
        burst.emitterShape = kCAEmitterLayerPoint;
        burst.renderMode = kCAEmitterLayerAdditive;
        NSMutableArray *cells = [NSMutableArray array];
        UIImage *eggImage = [[self slotArt] imageForSymbol:PGSymbolEgg size:CGSizeMake(34, 34)];
        for (NSNumber *kind in @[@0, @1, @2]) {
            CAEmitterCell *cell = [CAEmitterCell emitterCell];
            cell.contents = (id)(kind.intValue == 0 ? eggImage : PGParticleImage(kind.intValue == 1)).CGImage;
            cell.birthRate = 90; cell.lifetime = 2.6;
            cell.velocity = 380; cell.velocityRange = 170;
            cell.emissionRange = 2 * M_PI;
            cell.yAcceleration = 420;
            cell.spin = 3; cell.spinRange = 6;
            cell.scale = kind.intValue == 0 ? 0.7 : 0.55; cell.scaleRange = 0.3;
            cell.alphaSpeed = -0.3;
            [cells addObject:cell];
        }
        burst.emitterCells = cells;
        [host.layer addSublayer:burst];
        [self after:0.14 do:^{ burst.birthRate = 0; }];
        [self after:3.0 do:^{ [burst removeFromSuperlayer]; }];

        [UIView animateWithDuration:0.25 delay:0 usingSpringWithDamping:0.35 initialSpringVelocity:0 options:0 animations:^{
            self.meterView.transform = CGAffineTransformMakeScale(1.08, 1.4);
        } completion:^(BOOL f) { [UIView animateWithDuration:0.4 animations:^{ self.meterView.transform = CGAffineTransformIdentity; }]; }];
        [self startConfettiIn:host duration:3.2 intensity:1.8];

        // Prize banner.
        UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, MIN(host.bounds.size.width - 40, 320), 130)];
        card.center = CGPointMake(host.bounds.size.width / 2, CGRectGetMidY([self.machine convertRect:self.machine.bounds toView:host]));
        card.backgroundColor = [PGTColor(0x0A2344, 0x2A1410) colorWithAlphaComponent:.94];
        card.layer.cornerRadius = 26; card.layer.borderWidth = 3; card.layer.borderColor = PGGold().CGColor;
        card.layer.shadowColor = PGC(0xFFE48F).CGColor; card.layer.shadowOpacity = 1; card.layer.shadowRadius = 24; card.layer.shadowOffset = CGSizeZero;
        card.userInteractionEnabled = NO;
        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(8, 12, card.bounds.size.width - 16, 34)];
        title.text = PGT(@"BRSlot.PG.MeterBoom", NSLocalizedString(@"BRPenguinParadeSlot.EggSplosion", nil), NSLocalizedString(@"BRPenguinParadeSlot.ForgeSurge", nil));
        title.font = [UIFont systemFontOfSize:30 weight:UIFontWeightBlack];
        title.textColor = PGTColor(0xBFE6FF, 0xFFD9A0); title.textAlignment = NSTextAlignmentCenter;
        UILabel *prize = [[UILabel alloc] initWithFrame:CGRectMake(8, 52, card.bounds.size.width - 16, 56)];
        prize.font = [UIFont monospacedDigitSystemFontOfSize:44 weight:UIFontWeightBlack];
        prize.textColor = PGC(0xFFE48F); prize.textAlignment = NSTextAlignmentCenter;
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
            [self countLabel:prize from:0 to:payout duration:1.4 formatter:^NSString *(NSInteger v) { return [NSString stringWithFormat:@"+%@", PGNum(v)]; }];
            NSInteger fromBalance = self->_balance;
            [self countLabel:self.balanceLabel from:fromBalance to:newBalance duration:1.4 formatter:^NSString *(NSInteger v) {
                return [NSString stringWithFormat:PGLoc(@"BRSlot.Balance.Value", NSLocalizedString(@"BRPenguinParadeSlot.LdEzCoins", nil)), EZCommaBalance(v)];
            }];
            self->_balance = newBalance;
            self->_balanceChecked = YES;
        }];
        [self setMessage:[NSString stringWithFormat:PGT(@"BRSlot.PG.MeterWon", NSLocalizedString(@"BRPenguinParadeSlot.EggMeterBonusLdCoins", nil), NSLocalizedString(@"BRPenguinParadeSlot.ForgeMeterBonusLdCoins", nil)), (long)payout] highlight:YES];

        // 3. Reset: the card leaves and the meter drains back to the remainder.
        [self after:3.6 do:^{
            [UIView animateWithDuration:0.35 animations:^{ card.alpha = 0; card.transform = CGAffineTransformMakeScale(1.15, 1.15); } completion:^(BOOL f) { [card removeFromSuperview]; }];
            [self.meterView.layer removeAnimationForKey:@"pgGlow"];
            [self.meterView.layer removeAnimationForKey:@"pgShake"];
            self.meterView.layer.shadowOpacity = 0;
            self.meterView.layer.masksToBounds = YES;
            self->_meterEggs = remainder;
            [UIView animateWithDuration:0.9 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
                self.meterFill.frame = CGRectMake(0, 0, [self meterFillWidthForEggs:remainder], self.meterView.bounds.size.height);
            } completion:nil];
            [self updateMeterAnimated:YES];
            [self refreshBanner];
            [self after:1.0 do:completion];
        }];
    }];
}

#pragma mark Wins and highlights

static NSArray<UIColor *> *PGLineColors(void) {
    return @[PGC(0xFFD60A), PGC(0x30D158), PGC(0x64D2FF), PGC(0xFF453A), PGC(0xBF5AF2), PGC(0xFF9F0A), PGC(0x5E5CE6), PGC(0xFF375F), PGC(0xA7F432)];
}

- (void)clearHighlights {
    for (NSInteger r = 0; r < PG_REELS; r++) {
        for (UIView *mark in self.highlights[r]) { mark.hidden = YES; [mark.layer removeAllAnimations]; }
        for (UIImageView *cell in self.stripCells[r]) { [cell.layer removeAllAnimations]; cell.transform = CGAffineTransformIdentity; }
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

- (void)highlightEggsSticky {
    for (NSInteger r = 0; r < PG_REELS; r++)
        for (NSInteger row = 0; row < PG_ROWS; row++)
            if (_grid[r][row] == PGSymbolEgg) [self lightCellAtReel:r row:row color:PGGold() pulse:YES];
}

- (void)presentWinsThen:(dispatch_block_t)completion {
    NSUInteger winGen = _winGen;
    NSDictionary *res = self.result;
    NSInteger payout = PGInteger(res[@"payout"]);
    NSInteger balance = PGInteger(res[@"balance"]) - PGInteger(res[@"meter_payout"]);   // meter prize lands with the explosion
    NSInteger bet = PGInteger(res[@"bet_per_line"]) ?: 1;
    NSInteger lines = PGInteger(res[@"lines"]) ?: 1;
    NSInteger fromBalance = _winFromSet ? _winFromBalance : _balance;
    _winFromSet = NO;
    _balance = balance;
    _balanceChecked = YES;
    NSArray *winners = [res[@"winning_lines"] isKindOfClass:NSArray.class] ? res[@"winning_lines"] : @[];
    if (payout <= 0) {
        [self refreshLabels];
        [self setMessage:_spinFree ? PGLoc(@"BRSlot.PG.FreeNoWin", NSLocalizedString(@"BRPenguinParadeSlot.FreeSpinNoWin", nil))
                                   : [NSString stringWithFormat:PGLoc(@"BRSlot.PG.NoWin", @"No win · −%ld coins"), (long)_spinWager] highlight:NO];
        [self after:_spinFree ? 0.5 : 0.2 do:^{ if (winGen == self->_winGen) completion(); }];
        return;
    }
    if (PGBool(res[@"is_jackpot"])) {
        [BRSlotCelebration celebrateJackpotInView:self.view payout:payout totalBet:MAX(1, lines * bet)];
        self.winGIF.fileBaseName = self.midnightFoundry ? @"midnight-foundry-big-win" : @"penguin-parade-big-win";
        [self.winGIF captureCelebration];
        [self.audio playBonusFanfare];
    } else if ([BRSlotCelebration celebrateBigWinInView:self.view payout:payout totalBet:MAX(1, lines * bet)]) {
        self.winGIF.fileBaseName = self.midnightFoundry ? @"midnight-foundry-big-win" : @"penguin-parade-big-win";
        [self.winGIF captureCelebration];
        [self.audio playBonusFanfare];
    }
    [self.audio playWinForPayoutRatio:(double)payout / (double)MAX(1, lines * bet)];
    [BRSlotChrome presentWinCountUpInView:self.view overView:self.machine title:NSLocalizedString(@"BRSlot.Win.Winner", nil) amount:payout];
    [self countLabel:self.winLabel from:0 to:payout duration:0.55 formatter:^NSString *(NSInteger v) { return PGNum(v); }];
    [self pulseWin];
    [self countLabel:self.balanceLabel from:fromBalance to:balance duration:0.55 formatter:^NSString *(NSInteger v) {
        return [NSString stringWithFormat:PGLoc(@"BRSlot.Balance.Value", NSLocalizedString(@"BRPenguinParadeSlot.LdEzCoins", nil)), EZCommaBalance(v)];
    }];
    [self setMessage:[NSString stringWithFormat:PGLoc(@"BRSlot.PG.WonCoins", NSLocalizedString(@"BRPenguinParadeSlot.WonLdCoins", nil)), (long)payout] highlight:YES];

    NSArray<UIColor *> *palette = PGLineColors();
    NSTimeInterval per = _spinFree ? 0.55 : 0.7;
    BOOL oneByOne = winners.count <= 3;
    for (NSUInteger i = 0; i < winners.count; i++) {
        NSDictionary *line = winners[i];
        if (![line isKindOfClass:NSDictionary.class]) continue;
        NSArray *rows = [line[@"rows"] isKindOfClass:NSArray.class] ? line[@"rows"] : @[];
        NSInteger matches = MIN(5, MAX(0, PGInteger(line[@"matches"])));
        NSInteger lineIndex = MAX(0, PGInteger(line[@"index"]));
        UIColor *color = palette[lineIndex % (NSInteger)palette.count];
        NSString *symbolName = [line[@"symbol"] isKindOfClass:NSString.class] ? line[@"symbol"] : @"";
        NSString *detail = [NSString stringWithFormat:PGLoc(@"BRSlot.PG.WinLine", @"Line %ld · %ld× %@ · +%@"),
                            (long)(lineIndex + 1), (long)matches,
                            [[self slotArt] nameForSymbol:(PGSymbol)MAX(0, MIN(PGSymbolEgg, (NSInteger)[PGSymbolNames() indexOfObject:symbolName]))],
                            PGNum(PGInteger(line[@"coins"]))];
        void (^show)(void) = ^{
            if (winGen != self->_winGen) return;
            if (oneByOne) [self clearHighlights];
            for (NSInteger col = 0; col < matches && col < (NSInteger)rows.count; col++) {
                NSInteger row = PGInteger(rows[col]);
                if (row >= 0 && row < PG_ROWS) [self lightCellAtReel:col row:row color:color pulse:oneByOne];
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
        if (self->_lastAwarded <= 0) [self clearHighlights];   // keep eggs lit if a bonus follows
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

#pragma mark Egg effects

- (void)pulseEggAtReel:(NSInteger)reel row:(NSInteger)row {
    CGFloat s = _cellSize;
    UIView *reelView = self.reelViews[reel];
    CGRect slot = [reelView convertRect:CGRectMake(0, row * s, s, s) toView:self.machine];
    CGRect frame = CGRectInset(slot, s * 0.05, s * 0.05);
    UIImageView *copy = [[UIImageView alloc] initWithImage:[[self slotArt] imageForSymbol:PGSymbolEgg size:frame.size]];
    copy.frame = frame;
    copy.layer.shadowColor = PGC(0xFFD86B).CGColor;
    copy.layer.shadowOpacity = 1; copy.layer.shadowRadius = 14; copy.layer.shadowOffset = CGSizeZero;
    UIView *ring = [[UIView alloc] initWithFrame:CGRectMake(0, 0, slot.size.width, slot.size.width)];
    ring.center = CGPointMake(CGRectGetMidX(slot), CGRectGetMidY(slot));
    ring.layer.cornerRadius = slot.size.width / 2;
    ring.layer.borderWidth = 3;
    ring.layer.borderColor = PGC(0xFFD86B).CGColor;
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

/// 3 or 4 eggs: banner and a short confetti burst. 5 eggs: alarm, flashing
/// light, shaking cabinet, swinging bells and a long confetti shower.
- (void)celebrateEggs:(NSInteger)eggs {
    NSTimeInterval duration = eggs >= 5 ? 5.4 : eggs == 4 ? 3.8 : 3.2;
    NSTimeInterval end = CACurrentMediaTime() + duration;
    if (end < _celebrationEnd - 0.2) return;           // already celebrating something bigger
    _celebrationEnd = end;
    if (eggs >= 5) [self.audio playAlarmCelebration];
    UINotificationFeedbackGenerator *generator = [UINotificationFeedbackGenerator new];
    [generator notificationOccurred:UINotificationFeedbackTypeSuccess];

    [self.celebrationOverlay removeFromSuperview];
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.userInteractionEnabled = NO;
    [self.view addSubview:overlay];
    self.celebrationOverlay = overlay;
    CGFloat width = overlay.bounds.size.width;

    UILabel *main = [UILabel new];
    main.text = [NSString stringWithFormat:PGT(@"BRSlot.PG.Eggs", NSLocalizedString(@"BRPenguinParadeSlot.LdGoldenEggs", nil), NSLocalizedString(@"BRPenguinParadeSlot.LdMoltenCores", nil)), (long)eggs];
    main.font = [UIFont systemFontOfSize:eggs >= 5 ? 40 : 34 weight:UIFontWeightBlack];
    main.textColor = PGC(0xFFE48F);
    main.textAlignment = NSTextAlignmentCenter;
    main.layer.shadowColor = PGTColor(0x4FB7F0, 0xFF8A2E).CGColor;
    main.layer.shadowOpacity = 1; main.layer.shadowRadius = 8; main.layer.shadowOffset = CGSizeZero;
    main.frame = CGRectMake(0, 0, width, 50);
    UILabel *sub = [UILabel new];
    sub.text = PGLoc(@"BRSlot.PG.EggsSub", NSLocalizedString(@"BRPenguinParadeSlot.FreeSpinsUnlocked", nil));
    sub.font = [UIFont systemFontOfSize:15 weight:UIFontWeightHeavy];
    sub.textColor = UIColor.whiteColor;
    sub.textAlignment = NSTextAlignmentCenter;
    sub.frame = CGRectMake(0, 48, width, 22);
    UIView *banner = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 76)];
    banner.backgroundColor = [PGTColor(0x0F2E55, 0x3A1C14) colorWithAlphaComponent:.9];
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

    if (eggs >= 5) {
        UIView *flash = [[UIView alloc] initWithFrame:overlay.bounds];
        flash.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        flash.alpha = 0.3;
        flash.backgroundColor = PGTColor(0x2AA8FF, 0xFF6A1E);
        [overlay insertSubview:flash atIndex:0];
        CABasicAnimation *strobe = [CABasicAnimation animationWithKeyPath:@"backgroundColor"];
        strobe.fromValue = (id)PGTColor(0x2AA8FF, 0xFF6A1E).CGColor; strobe.toValue = (id)PGC(0xFFC83A).CGColor;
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
            bell.text = @"🔔";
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
        cell.contents = (id)PGParticleImage(coin.boolValue).CGImage;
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
        self.machine.layer.borderColor = PGC(0xFFE066).CGColor;
        self.machine.backgroundColor = PGTColor(0x1A5A9A, 0x5A2A1E);
    }];
    self.machine.layer.shadowOpacity = 0.85;
    self.background.gradientLayer.colors = @[(id)PGTColor(0x1A5A9A, 0x6A2A1A).CGColor, (id)PGC(0x2A0508).CGColor];
    [self.audio startThemeBonus:YES];
}

- (void)exitBonusMode {
    _bonusMode = NO;
    [UIView animateWithDuration:0.4 animations:^{
        self.machine.layer.borderColor = PGTColor(0x9FE4FF, 0xC77A4E).CGColor;
        self.machine.backgroundColor = PGTColor(0x0F2E55, 0x302027);
    }];
    self.machine.layer.shadowOpacity = 0;
    self.background.gradientLayer.colors = @[(id)PGTColor(0x12447A, 0x42252C).CGColor, (id)PGTColor(0x041226, 0x161219).CGColor];
    [self.audio startThemeBonus:NO];
    [self refreshLabels];
    [self refreshBanner];
    [self updateControls];
}

#pragma mark Egg hatch

/// One bonus "slot": a penguin on an ice floe holding an egg. The egg hides a
/// chick; the chick wears the multiplier. Every sub-view is kept in a parallel
/// array indexed by identity — never viewWithTag: (the unit's own tag is its
/// identity 0/1/2, which would collide with sub-view tags).
- (UIView *)makeHatchUnitAtIdentity:(NSInteger)identity width:(CGFloat)w {
    CGFloat h = w * 1.6;
    UIView *unit = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    unit.tag = identity;

    UIImageView *floe = [[UIImageView alloc] initWithImage:[[self slotArt] floeWithSize:CGSizeMake(w * 1.1, w * 0.33)]];
    floe.frame = CGRectMake(-w * 0.05, h - w * 0.33, w * 1.1, w * 0.33);
    [unit addSubview:floe];

    CGFloat penguinH = w * 1.4;
    CGFloat penguinTop = h - penguinH - w * 0.12;
    UIImageView *penguin = [[UIImageView alloc] initWithImage:[[self slotArt] bonusPenguinWithVariant:identity size:CGSizeMake(w, penguinH)]];
    penguin.frame = CGRectMake(0, penguinTop, w, penguinH);
    [unit addSubview:penguin];

    CGPoint eggCenter = CGPointMake(w / 2, penguinTop + penguinH * 0.64);
    CGFloat e = w * 0.6;
    UIImageView *egg = [[UIImageView alloc] initWithImage:[[self slotArt] eggWithStage:0 size:CGSizeMake(e, e)]];
    egg.bounds = CGRectMake(0, 0, e, e);
    egg.center = eggCenter;
    [unit addSubview:egg];

    CGFloat c = w * 0.84;
    UIImageView *chick = [[UIImageView alloc] initWithImage:[[self slotArt] hatchlingWithSize:CGSizeMake(c, c)]];
    chick.bounds = CGRectMake(0, 0, c, c);
    chick.center = CGPointMake(eggCenter.x, eggCenter.y - w * 0.04);
    chick.hidden = YES;
    chick.transform = CGAffineTransformMakeScale(0.2, 0.2);
    [unit addSubview:chick];

    CGSize shell = CGSizeMake(e * 0.9, e * 0.54);
    UIImageView *shellTop = [[UIImageView alloc] initWithImage:[[self slotArt] shellHalfTop:YES size:shell]];
    shellTop.bounds = CGRectMake(0, 0, shell.width, shell.height);
    shellTop.center = CGPointMake(eggCenter.x, eggCenter.y - e * 0.2);
    shellTop.hidden = YES;
    UIImageView *shellBottom = [[UIImageView alloc] initWithImage:[[self slotArt] shellHalfTop:NO size:shell]];
    shellBottom.bounds = CGRectMake(0, 0, shell.width, shell.height);
    shellBottom.center = CGPointMake(eggCenter.x, eggCenter.y + e * 0.24);
    shellBottom.hidden = YES;
    [unit addSubview:shellBottom];
    [unit addSubview:shellTop];

    UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(w * 0.1, eggCenter.y + w * 0.02, w * 0.8, w * 0.34)];
    badge.textAlignment = NSTextAlignmentCenter;
    badge.font = [UIFont systemFontOfSize:w * 0.28 weight:UIFontWeightBlack];
    badge.textColor = PGC(0x14305A);
    badge.backgroundColor = [UIColor colorWithWhite:1 alpha:.95];
    badge.layer.cornerRadius = w * 0.17;
    badge.layer.borderWidth = 2.5;
    badge.layer.borderColor = PGGold().CGColor;
    badge.clipsToBounds = YES;
    badge.adjustsFontSizeToFitWidth = YES;
    badge.minimumScaleFactor = 0.6;
    badge.alpha = 0;
    [unit addSubview:badge];

    [self.pickEggs addObject:egg];
    [self.pickChicks addObject:chick];
    [self.pickShellTops addObject:shellTop];
    [self.pickShellBottoms addObject:shellBottom];
    [self.pickValues addObject:badge];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(cardTapped:)];
    [unit addGestureRecognizer:tap];
    return unit;
}

- (void)presentCardPick {
    [self.pickOverlay removeFromSuperview];
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = self.midnightFoundry ? [UIColor colorWithRed:.09 green:.035 blue:.03 alpha:.94] : [UIColor colorWithRed:.02 green:.07 blue:.16 alpha:.92];
    overlay.alpha = 0;
    [self.view addSubview:overlay];
    self.pickOverlay = overlay;
    _pickEnabled = NO; _pickInFlight = NO;
    CGFloat width = overlay.bounds.size.width, height = overlay.bounds.size.height;

    NSInteger spins = MAX(1, _freeRemaining);
    self.pickTitle = [[UILabel alloc] initWithFrame:CGRectMake(16, height * 0.12, width - 32, 44)];
    self.pickTitle.text = [NSString stringWithFormat:PGLoc(@"BRSlot.PG.Pick.Title", NSLocalizedString(@"BRPenguinParadeSlot.LdFreeSpins", nil)), (long)spins];
    self.pickTitle.font = [UIFont systemFontOfSize:34 weight:UIFontWeightBlack];
    self.pickTitle.textColor = PGTColor(0xBFE6FF, 0xFFD9A0);
    self.pickTitle.textAlignment = NSTextAlignmentCenter;
    self.pickSubtitle = [[UILabel alloc] initWithFrame:CGRectMake(16, CGRectGetMaxY(self.pickTitle.frame), width - 32, 30)];
    self.pickSubtitle.text = PGT(@"BRSlot.PG.Pick.Subtitle", NSLocalizedString(@"BRPenguinParadeSlot.PickAnEgg", nil), NSLocalizedString(@"BRPenguinParadeSlot.PickACore", nil));
    self.pickSubtitle.font = [UIFont systemFontOfSize:22 weight:UIFontWeightHeavy];
    self.pickSubtitle.textColor = PGGold();
    self.pickSubtitle.textAlignment = NSTextAlignmentCenter;
    self.pickPrompt = [[UILabel alloc] initWithFrame:CGRectMake(24, CGRectGetMaxY(self.pickSubtitle.frame) + 6, width - 48, 44)];
    self.pickPrompt.numberOfLines = 2;
    self.pickPrompt.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.pickPrompt.textColor = [UIColor colorWithWhite:1 alpha:.88];
    self.pickPrompt.textAlignment = NSTextAlignmentCenter;
    self.pickPrompt.text = PGT(@"BRSlot.PG.Pick.Shuffling", NSLocalizedString(@"BRPenguinParadeSlot.ThePenguinsAreShufflingTheEggs", nil), NSLocalizedString(@"BRPenguinParadeSlot.WatchCloselyTheForgeBotsAre", nil));
    [overlay addSubview:self.pickTitle]; [overlay addSubview:self.pickSubtitle]; [overlay addSubview:self.pickPrompt];

    CGFloat unitWidth = MIN(104, (width - 56) / 3), unitHeight = unitWidth * 1.6;
    self.pickCards = [NSMutableArray array];
    self.pickSlots = [NSMutableArray array];
    self.pickEggs = [NSMutableArray array];
    self.pickChicks = [NSMutableArray array];
    self.pickShellTops = [NSMutableArray array];
    self.pickShellBottoms = [NSMutableArray array];
    self.pickValues = [NSMutableArray array];
    for (NSInteger i = 0; i < 3; i++) {
        _slotCenters[i] = CGPointMake(width / 2 + (i - 1) * (unitWidth + 10), height * 0.56);
        UIView *unit = [self makeHatchUnitAtIdentity:i width:unitWidth];
        unit.center = CGPointMake(_slotCenters[i].x, height + unitHeight);
        [overlay addSubview:unit];
        [self.pickCards addObject:unit];
        [self.pickSlots addObject:unit];
        [UIView animateWithDuration:0.55 delay:0.12 * i usingSpringWithDamping:0.7 initialSpringVelocity:0 options:0 animations:^{
            unit.center = self->_slotCenters[i];
        } completion:^(BOOL finished) { if (finished) [self.audio playPenguinHonk]; }];
    }
    [UIView animateWithDuration:0.3 animations:^{ overlay.alpha = 1; }];
    [self.audio playBonusFanfare];
    [self after:1.2 do:^{ [self shuffleStep:0 of:11]; }];
}

/// Theatrical shuffle: the server decides what each egg hides only when one is
/// picked, so the shuffle changes nothing about the odds.
- (void)shuffleStep:(NSInteger)step of:(NSInteger)total {
    if (!self.pickOverlay) return;
    if (step >= total) {
        _pickEnabled = YES;
        self.pickPrompt.text = PGT(@"BRSlot.PG.Pick.Prompt", NSLocalizedString(@"BRPenguinParadeSlot.PickAPenguinOneEggHatches", nil), NSLocalizedString(@"BRPenguinParadeSlot.TapABotToCrackOpen", nil));
        return;
    }
    NSInteger a = arc4random_uniform(3);
    NSInteger b = (a + 1 + arc4random_uniform(2)) % 3;
    UIView *unitA = self.pickSlots[a], *unitB = self.pickSlots[b];
    self.pickSlots[a] = unitB;
    self.pickSlots[b] = unitA;
    NSTimeInterval duration = 0.36 - 0.18 * ((double)step / MAX(1, total - 1));
    CGPoint ca = _slotCenters[a], cb = _slotCenters[b];
    CGPoint mid = CGPointMake((ca.x + cb.x) / 2, (ca.y + cb.y) / 2);
    [self.pickOverlay bringSubviewToFront:unitA];
    if (step % 3 == 0) [self.audio playPenguinHonk];
    [UIView animateKeyframesWithDuration:duration delay:0 options:UIViewKeyframeAnimationOptionCalculationModeLinear animations:^{
        [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:0.5 animations:^{
            unitA.center = CGPointMake(mid.x, mid.y - 24);
            unitB.center = CGPointMake(mid.x, mid.y + 24);
            unitA.transform = CGAffineTransformMakeRotation(0.12);
            unitB.transform = CGAffineTransformMakeRotation(-0.12);
        }];
        [UIView addKeyframeWithRelativeStartTime:0.5 relativeDuration:0.5 animations:^{
            unitA.center = cb;
            unitB.center = ca;
            unitA.transform = CGAffineTransformIdentity;
            unitB.transform = CGAffineTransformIdentity;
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
    [self.audio playPenguinHonk];
    [self haptic:UIImpactFeedbackStyleMedium];
    UIView *unit = tap.view;
    [UIView animateWithDuration:0.15 animations:^{ unit.transform = CGAffineTransformMakeTranslation(0, -12); }
                     completion:^(BOOL f) { [UIView animateWithDuration:0.15 animations:^{ unit.transform = CGAffineTransformIdentity; }]; }];
    self.pickPrompt.text = PGT(@"BRSlot.PG.Pick.Wait", NSLocalizedString(@"BRPenguinParadeSlot.ListeningToTheEgg", nil), NSLocalizedString(@"BRPenguinParadeSlot.OpeningTheCore", nil));
    [self request:@{@"action": @"pick", @"card": @(identity)} completion:^(NSDictionary *result, NSString *error, NSInteger status) {
        if (self->_leaving) return;
        NSArray *cards = result[@"cards"];
        if (error || ![cards isKindOfClass:NSArray.class] || cards.count != 3) {
            self->_pickInFlight = NO;
            if (status == 409) {                 // nothing to pick; re-sync and close
                [self closePickOverlayThen:^{ self->_busy = NO; [self refreshState]; }];
                return;
            }
            self.pickPrompt.text = PGT(@"BRSlot.PG.Pick.Retry", NSLocalizedString(@"BRPenguinParadeSlot.CouldnTReachTheServerTap", nil), NSLocalizedString(@"BRPenguinParadeSlot.CouldnTReachTheServerTap350D", nil));
            return;
        }
        self->_pickEnabled = NO;
        [self revealPick:result identity:identity];
    }];
}

/// Wobble, crack, burst: egg `i` hatches into a chick wearing its value.
- (void)hatchEgg:(NSInteger)i value:(NSInteger)value chirp:(BOOL)chirp {
    UIImageView *egg = self.pickEggs[i];
    UIImageView *chick = self.pickChicks[i];
    UIImageView *top = self.pickShellTops[i], *bottom = self.pickShellBottoms[i];
    UILabel *badge = self.pickValues[i];
    CGFloat e = egg.bounds.size.width;
    badge.text = [NSString stringWithFormat:@"×%ld", (long)value];

    // Wobble.
    [UIView animateKeyframesWithDuration:0.6 delay:0 options:0 animations:^{
        static const CGFloat angles[5] = { -0.22, 0.22, -0.3, 0.3, 0 };
        for (int k = 0; k < 5; k++)
            [UIView addKeyframeWithRelativeStartTime:k * 0.2 relativeDuration:0.2 animations:^{ egg.transform = CGAffineTransformMakeRotation(angles[k]); }];
    } completion:nil];
    // Cracks.
    [self after:0.45 do:^{ egg.image = [[self slotArt] eggWithStage:1 size:CGSizeMake(e, e)]; }];
    [self after:0.75 do:^{ egg.image = [[self slotArt] eggWithStage:2 size:CGSizeMake(e, e)]; }];
    // Burst.
    [self after:1.05 do:^{
        egg.hidden = YES;
        top.hidden = NO; bottom.hidden = NO; chick.hidden = NO;
        [UIView animateWithDuration:0.55 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:0.8 options:0 animations:^{
            chick.transform = CGAffineTransformIdentity;
        } completion:nil];
        [UIView animateWithDuration:0.5 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            top.center = CGPointMake(top.center.x - e * 0.5, top.center.y - e * 0.55);
            top.transform = CGAffineTransformMakeRotation(-0.9);
            top.alpha = 0;
            bottom.center = CGPointMake(bottom.center.x + e * 0.5, bottom.center.y + e * 0.15);
            bottom.transform = CGAffineTransformMakeRotation(0.8);
            bottom.alpha = 0;
        } completion:nil];
        [UIView animateWithDuration:0.3 delay:0.25 options:0 animations:^{ badge.alpha = 1; } completion:nil];
        badge.transform = CGAffineTransformMakeScale(0.4, 0.4);
        [UIView animateWithDuration:0.45 delay:0.25 usingSpringWithDamping:0.55 initialSpringVelocity:0.6 options:0 animations:^{ badge.transform = CGAffineTransformIdentity; } completion:nil];
        if (chirp) { [self.audio playHatchlingChirp]; [self haptic:UIImpactFeedbackStyleHeavy]; }
    }];
    [self after:0.45 do:^{ if (chirp) [self.audio playEggCrack]; }];
}

- (void)revealPick:(NSDictionary *)result identity:(NSInteger)identity {
    NSArray *cards = result[@"cards"];
    NSInteger multiplier = PGInteger(result[@"multiplier"]);
    // Values stay bound to identity: the penguin the player tapped
    // (pickCards[identity]) shows cards[identity], the value the server
    // recorded for this pick; the other two show what they would have been.
    _bonusMult = multiplier;
    _pickPending = NO;
    UIView *picked = self.pickCards[identity];
    [self.pickOverlay bringSubviewToFront:picked];
    self.pickPrompt.text = PGT(@"BRSlot.PG.Pick.Hatching", NSLocalizedString(@"BRPenguinParadeSlot.SomethingSHatching", nil), NSLocalizedString(@"BRPenguinParadeSlot.CrackingTheCoreOpen", nil));
    [self.audio playEggWobble];

    // 1. ALL THREE eggs hatch together so the player sees what every egg held.
    for (NSInteger i = 0; i < 3; i++) [self hatchEgg:i value:PGInteger(cards[i]) chirp:(i == identity)];

    // 2. Hold on the full reveal, then the two unpicked penguins fade and the
    // picked one takes centre stage, still showing its value.
    [self after:2.9 do:^{
        for (NSInteger i = 0; i < 3; i++) {
            if (i == identity) continue;
            UIView *unit = self.pickCards[i];
            [UIView animateWithDuration:0.35 animations:^{ unit.alpha = 0; } completion:^(BOOL finished) { unit.hidden = YES; }];
        }
        [UIView animateWithDuration:0.35 animations:^{
            picked.center = self->_slotCenters[1];
            picked.transform = CGAffineTransformMakeScale(1.18, 1.18);
        }];
    }];
    // 3. A beat with only the winner, then celebrate the multiplier.
    [self after:3.9 do:^{
        [self.audio playMultiplierReveal:multiplier];
        [self haptic:UIImpactFeedbackStyleHeavy];
        self.pickPrompt.text = [NSString stringWithFormat:PGLoc(@"BRSlot.PG.Pick.Result", NSLocalizedString(@"BRPenguinParadeSlot.YourMultiplierLd", nil)), (long)multiplier];
        self.pickPrompt.textColor = PGC(0xFFE48F);
        self.pickPrompt.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBlack];
    }];
    [self after:5.0 do:^{
        [self closePickOverlayThen:^{
            [self refreshBanner];
            [self setMessage:[NSString stringWithFormat:PGLoc(@"BRSlot.PG.BonusStart", NSLocalizedString(@"BRPenguinParadeSlot.LdFreeSpinsBegin", nil)), (long)multiplier] highlight:YES];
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
    overlay.backgroundColor = [UIColor colorWithRed:.02 green:.07 blue:.16 alpha:.88];
    overlay.alpha = 0;
    [self.view addSubview:overlay];
    self.summaryOverlay = overlay;
    CGFloat width = overlay.bounds.size.width, height = overlay.bounds.size.height;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, height * 0.30, width - 32, 44)];
    title.text = PGLoc(@"BRSlot.PG.Summary.Title", NSLocalizedString(@"BRPenguinParadeSlot.FreeSpinsComplete", nil));
    title.font = [UIFont systemFontOfSize:26 weight:UIFontWeightBlack];
    title.textColor = PGC(0xFFE48F);
    title.textAlignment = NSTextAlignmentCenter;
    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(16, CGRectGetMaxY(title.frame) + 4, width - 32, 24)];
    sub.text = [NSString stringWithFormat:PGLoc(@"BRSlot.PG.Summary.Sub", NSLocalizedString(@"BRPenguinParadeSlot.LdTotalWin", nil)), (long)MAX(1, mult)];
    sub.font = [UIFont systemFontOfSize:15 weight:UIFontWeightHeavy];
    sub.textColor = PGGold();
    sub.textAlignment = NSTextAlignmentCenter;
    UILabel *amount = [[UILabel alloc] initWithFrame:CGRectMake(16, CGRectGetMaxY(sub.frame) + 10, width - 32, 64)];
    amount.text = [NSString stringWithFormat:@"🪙 %@", PGNum(0)];
    amount.font = [UIFont monospacedDigitSystemFontOfSize:48 weight:UIFontWeightBlack];
    amount.textColor = UIColor.whiteColor;
    amount.textAlignment = NSTextAlignmentCenter;
    amount.adjustsFontSizeToFitWidth = YES;
    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(16, CGRectGetMaxY(amount.frame) + 12, width - 32, 20)];
    hint.text = PGLoc(@"BRSlot.PG.Summary.Tap", NSLocalizedString(@"BRPenguinParadeSlot.TapToContinue", nil));
    hint.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    hint.textColor = [UIColor colorWithWhite:1 alpha:.6];
    hint.textAlignment = NSTextAlignmentCenter;
    [overlay addSubview:title]; [overlay addSubview:sub]; [overlay addSubview:amount]; [overlay addSubview:hint];
    [overlay addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissSummary)]];
    [UIView animateWithDuration:0.35 animations:^{ overlay.alpha = 1; }];
    if (total > 0) {
        [self.audio playWinForPayoutRatio:30];
        [self countLabel:amount from:0 to:total duration:1.4 formatter:^NSString *(NSInteger v) { return [NSString stringWithFormat:@"🪙 %@", PGNum(v)]; }];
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
    [self updateControls];
    [self setMessage:PGLoc(@"BRSlot.PG.Idle", NSLocalizedString(@"BRPenguinParadeSlot.Match3OrMoreSymbolsFrom", nil)) highlight:NO];
    [self refreshState];
    if (_autoSpin) [self after:0.45 do:^{ [self autoSpinNext]; }];
}


- (BRWinGIFRecorder *)winGIF {
    if (!_winGIF) _winGIF = [[BRWinGIFRecorder alloc] initWithHostViewController:self fileBaseName:@"penguin-parade-big-win"];
    return _winGIF;
}

@end
