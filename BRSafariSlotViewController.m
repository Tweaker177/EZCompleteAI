// BRSafariSlotViewController.m
// EZCompleteUI — Safari
//
// Client half of the `ez-safari-spin` edge function. The server owns the reels,
// every payout, the film-roll meter and all EZ Coins; this screen renders what
// it is told and stages the drama:
//   - reels blur while the request is in flight, then land left to right
//   - each camera that lands clicks a shutter one pentatonic step higher and the
//     remaining reels slow down for tension
//   - sun wilds rise after the reels stop; neighbouring wild reels merge into
//     one big sunset that covers all three rows
//   - a winning line of 3+ boars, monkeys, giraffes, elephants or leopards plays
//     that animal's call (Resources/sounds/sf-<animal>.caf, optional)
//   - after the wins, every camera flies into the film-roll meter; a full roll
//     pays out
//   - 3+ cameras on a paid spin start PHOTO SAFARI: free spins that auto-play on
//     the reels while each animal that completes a winning line is photographed
//     into the Field Journal; the multiplier rises with the animals collected (the multiplier equals the animal count: x2 at two up to x5 for all five)
//     applied to everything the free spins won
//   - hold SPIN for a second to auto-spin; big wins are snapshotted into a

// All art and music are generated in code (BRSafariArt / BRSafariAudio).

#import "BRSafariSlotViewController.h"
#import "BRSlotChatBar.h"
#import "BRSafariArt.h"
#import "BRSafariAudio.h"
#import "EZAuthManager.h"
#import "EZEntitlementManager.h"
#import "EZSupabaseConfig.h"
#import "EZAppErrorReporter.h"
#import "EZCoinStoreViewController.h"
#import "EZRewardsManager.h"

#import "BRWinGIFRecorder.h"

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


#define SFLoc(key, en) NSLocalizedStringWithDefaultValue(key, nil, NSBundle.mainBundle, en, nil)

#define SF_REELS 5
#define SF_ROWS 3
#define SF_MAX_LINES 9
#define SF_MAX_CAMERA 5

static NSString *const kSFMutedKey = @"BRSafariMuted";
static NSString *const kSFLinesKey = @"BRSafariLines";
static NSString *const kSFBetKey = @"BRSafariBetIndex";
static NSString *const kSFVIPBetKey = @"BRSafariVIPBetIndex";
static NSString *const kSFMeterKey = @"BRSafariMeterFilm";   // display cache only; the server owns the real count
static const NSInteger kSFLoopPeriod = 8;        // cells in the seamless blur loop
static const CGFloat kSFLoopSpeed = 22.0;        // cells per second while blurring
static const CGFloat kSFCarW = 40, kSFCarH = 40;   // the camera that rides the film strip

static NSArray<NSNumber *> *SFBets(void) { return @[@1, @5, @10, @15, @25]; }
static NSArray<NSNumber *> *SFVIPBets(void) { return @[@1, @5, @10, @15, @25, @50, @75, @125]; }

static UIColor *SFC(uint32_t hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0 green:((hex >> 8) & 0xFF) / 255.0 blue:(hex & 0xFF) / 255.0 alpha:1];
}
static UIColor *SFGold(void) { return SFC(0xFFC93C); }

static NSArray<UIColor *> *SFLineColors(void);

static NSString *SFNum(NSInteger n) {
    static NSNumberFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ formatter = [NSNumberFormatter new]; formatter.numberStyle = NSNumberFormatterDecimalStyle; });
    return [formatter stringFromNumber:@(n)] ?: [NSString stringWithFormat:@"%ld", (long)n];
}

/// NSNull-safe JSON readers: a null or mistyped value must fail closed.
static NSInteger SFInteger(id value) { return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0; }
static BOOL SFBool(id value) { return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : NO; }
static NSString *SFString(id value) { return [value isKindOfClass:NSString.class] && ((NSString *)value).length ? value : nil; }

/// Random symbol for the blur. Nitro only appears when `allowNitro`, and the
/// flag never does, so a stopped reel never shows a stray scatter or wild
/// next to the real result.
static int SFFiller(BOOL allowNitro) {
    if (allowNitro && arc4random_uniform(18) == 0) return SFSymbolCamera;
    return (int)arc4random_uniform(SFSymbolSun);
}

/// Confetti and burst pieces: 0 a gold coin, 1 a cyan diamond, 2 a red diamond.
static UIImage *SFParticleImage(int kind) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 2;
    CGSize size = CGSizeMake(18, 18);
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        if (kind == 0) {
            UIBezierPath *path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(1, 1, 16, 16)];
            [path appendPath:[UIBezierPath bezierPathWithRect:CGRectMake(6.5, 6.5, 5, 5)]];
            path.usesEvenOddFillRule = YES;
            [SFGold() setFill]; [path fill];
            [SFC(0x9A6A08) setStroke]; path.lineWidth = 1; [path stroke];
        } else {
            UIBezierPath *path = [UIBezierPath bezierPath];
            [path moveToPoint:CGPointMake(9, 1)]; [path addLineToPoint:CGPointMake(15, 9)];
            [path addLineToPoint:CGPointMake(9, 17)]; [path addLineToPoint:CGPointMake(3, 9)]; [path closePath];
            [(kind == 1 ? SFC(0xFFE08A) : SFC(0xE0861A)) setFill]; [path fill];
            [UIColor.whiteColor setStroke]; path.lineWidth = 1.2; [path stroke];
        }
    }];
}

/// Heavy italic system font (UIFont has no italic-with-weight initialiser).
static UIFont *SFItalic(CGFloat size, UIFontWeight weight) {
    UIFont *base = [UIFont systemFontOfSize:size weight:weight];
    UIFontDescriptor *descriptor = [base.fontDescriptor fontDescriptorWithSymbolicTraits:UIFontDescriptorTraitItalic];
    return descriptor ? [UIFont fontWithDescriptor:descriptor size:size] : base;
}

/// A tiling safari-print pattern colour (16 x 16 pt tile): amber with dark rosettes.
static UIColor *SFChequerColor(void) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 2;
    UIImage *tile = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(16, 16) format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [SFC(0xE8A93A) setFill]; UIRectFill(CGRectMake(0, 0, 16, 16));
        [SFC(0x2B1A0E) setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(1, 2, 6, 5)] fill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(9, 9, 6, 5)] fill];
        [SFC(0xE8A93A) setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(2.5, 3.5, 3, 2)] fill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(10.5, 10.5, 3, 2)] fill];
    }];
    return [UIColor colorWithPatternImage:tile];
}

#pragma mark - Gradient view

@interface SFGradientView : UIView
@property (nonatomic, readonly) CAGradientLayer *gradientLayer;
@end
@implementation SFGradientView
+ (Class)layerClass { return [CAGradientLayer class]; }
- (CAGradientLayer *)gradientLayer { return (CAGradientLayer *)self.layer; }
@end

#pragma mark - Gradient button

/// A button filled with a vertical gradient, with an optional glossy sheen
/// across its top half and a small press-down scale while it is held.
@interface SFControlButton : UIButton
@property (nonatomic, strong) CAGradientLayer *fillGradient;
@property (nonatomic, strong) CAGradientLayer *glossGradient;
@end

@implementation SFControlButton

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
static const int kSFPays[8][3] = {
    {4, 13, 41}, {7, 17, 52}, {10, 27, 79}, {13, 37, 105},
    {20, 61, 166}, {34, 106, 316}, {64, 200, 636}, {127, 421, 1578}
};

@interface SFPaytableViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@end

@implementation SFPaytableViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = SFC(0x1B1208);
    UISheetPresentationController *sheet = self.sheetPresentationController;
    if (sheet) {
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = SFLoc(@"BRSlot.SF.Pays.Title", @"Safari Pays");
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightHeavy];
    title.textColor = SFGold();
    title.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:title];

    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    self.table.backgroundColor = UIColor.clearColor;
    self.table.separatorColor = [SFGold() colorWithAlphaComponent:.25];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.allowsSelection = NO;
    self.table.rowHeight = 62;
    UILabel *footer = [UILabel new];
    footer.numberOfLines = 0;
    footer.textColor = [UIColor colorWithWhite:1 alpha:.82];
    footer.font = [UIFont systemFontOfSize:13];
    footer.text = SFLoc(@"BRSlot.SF.Pays.Rules",
        @"HOW TO PLAY\n\n• 9 paylines. Matching symbols pay left to right from reel 1: 3, 4 or 5 in a row. Prizes multiply your bet per line.\n• SUN WILDS substitute for every symbol except the camera. Sometimes whole reels turn into a sunset and rise in; neighbouring wild reels join into one big sun. A line that starts with 3 or more suns pays as the acacia.\n• ANIMAL CALLS: a winning line of 3 or more boars, monkeys, giraffes, elephants or leopards makes that animal call out.\n• CAMERAS pay nothing on their own, but every one that lands (on any spin) flies into the film-roll meter above the reels. A full roll pays 4 to 5 times your total bet, then starts over. It remembers its level between visits.\n• PHOTO SAFARI: land 3, 4 or 5 cameras on one paid spin to win 10, 15 or 25 free spins. More cameras retrigger.\n• Suns rise far more often in free spins. Every animal that completes a winning line during free spins is photographed into your Field Journal, once. The multiplier equals the number of animals — two make it ×2, three ×3, four ×4, and the full set of five ×5 — and it applies to everything the free spins win.\n• Hold SPIN for a second to start auto-spin. Tap SPIN again to stop.\n• Spins and payouts are decided on the server.");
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

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return SFSymbolCount; }

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"pay"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"pay"];
    SFSymbol symbol = (SFSymbol)(SFSymbolCount - 1 - path.row);   // camera, sun, then leopard down to the weakest
    cell.backgroundColor = UIColor.clearColor;
    cell.imageView.image = [BRSafariArt imageForSymbol:symbol size:CGSizeMake(46, 46)];
    cell.textLabel.textColor = SFGold();
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    cell.detailTextLabel.textColor = [UIColor colorWithWhite:1 alpha:.85];
    cell.detailTextLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    cell.detailTextLabel.numberOfLines = 2;
    cell.textLabel.text = [BRSafariArt nameForSymbol:symbol];
    if (symbol == SFSymbolCamera) {
        cell.detailTextLabel.text = SFLoc(@"BRSlot.SF.Pays.Camera", @"Scatter · fills the film roll · a full roll pays 4–5× your bet · 3+ start Photo Safari");
    } else if (symbol == SFSymbolSun) {
        cell.detailTextLabel.text = SFLoc(@"BRSlot.SF.Pays.Sun", @"Wild · expands over whole reels · replaces everything but the camera · 3+ suns from reel 1 pay as the acacia");
    } else {
        cell.detailTextLabel.text = [NSString stringWithFormat:SFLoc(@"BRSlot.SF.Pays.Row", @"3×  %d    4×  %d    5×  %d   (× bet per line)"),
                                     kSFPays[symbol][0], kSFPays[symbol][1], kSFPays[symbol][2]];
    }
    return cell;
}

@end

#pragma mark - Main screen

@interface BRSafariSlotViewController ()
@property (nonatomic, strong) BRSafariAudio *audio;
@property (nonatomic, strong) BRSlotChatBar *chatBar;
@property (nonatomic, strong) SFGradientView *background;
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
@property (nonatomic, strong) SFGradientView *infoCard;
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
@property (nonatomic, strong) UIView *journalPanel, *journalIntro;
@property (nonatomic, strong) NSArray<UIImageView *> *journalSlots;
@property (nonatomic, strong) NSArray<UILabel *> *journalChecks;
@property (nonatomic, strong) UILabel *journalMultLabel, *journalStatusLabel, *journalWinLabel, *journalWinSplash;
@property (nonatomic, copy) dispatch_block_t journalIntroThen;
@property (nonatomic, assign) BOOL journalSkipRequested;
@property (nonatomic, strong) BRWinGIFRecorder *winGIF;
@end

@implementation BRSafariSlotViewController {
    int _grid[SF_REELS][SF_ROWS];       // the result being revealed
    int _board[SF_REELS][SF_ROWS];      // what the reels currently show
    int _cameraOnReel[SF_REELS];
    int _cameraTotal;
    BOOL _wildReel[SF_REELS];           // reels that turn to flags this spin
    BOOL _wildCovered[SF_REELS];        // reels currently hidden under a flag block
    NSInteger _lines, _betIndex;
    NSInteger _meterFilm, _meterSize;  // meter as displayed (server-authoritative)
    NSInteger _balance;                 // what the label shows
    BOOL _balanceChecked;               // _balance verified by the server (entry, settle, or bet change)
    NSInteger _spinWager;
    BOOL _busy, _leaving, _stripsBuilt, _reelsMoving, _meterBusy;
    BOOL _autoSpin, _spinHoldConsumed;
    BOOL _journalStamped[5];            // animals photographed so far in this bonus
    NSInteger _journalMult;
    NSUInteger _epoch;
    NSUInteger _winGen;
    BOOL _spinSettled, _slamRespin, _slamHold;   // tap SPIN mid-reveal: settle, hold result 1s, respin
    NSInteger _spinsToBust;
    CGFloat _cellSize;
}

#pragma mark Lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    _lines = SF_MAX_LINES; // lines fixed at max; no lines picker
    _betIndex = [[defaults objectForKey:[self betDefaultsKey]] isKindOfClass:NSNumber.class] ? MAX(0, MIN((NSInteger)[self activeBets].count - 1, [defaults integerForKey:[self betDefaultsKey]])) : 0;
    _meterSize = 50;
    _meterFilm = MAX(0, MIN(_meterSize, [defaults integerForKey:kSFMeterKey]));
    self.reelViews = [NSMutableArray array];
    self.strips = [NSMutableArray array];
    self.stripCells = [NSMutableArray array];
    self.highlights = [NSMutableArray array];
    self.wildMarks = [NSMutableArray array];
    self.wildBlocks = [NSMutableArray array];
    for (int r = 0; r < SF_REELS; r++) for (int row = 0; row < SF_ROWS; row++) _board[r][row] = SFFiller(NO);

    [self buildUI];
    [EZRewardsManager.shared attachBoostIndicatorToView:self.view];
    self.audio = [BRSafariAudio new];
    self.audio.muted = [defaults boolForKey:kSFMutedKey];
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
    self.headerCarView.hidden = landscape;  // the header elephant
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
        self.sceneryView.image = [BRSafariArt backdropWithSize:CGSizeMake(width + 20, 250)];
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
    CGFloat home = 18, far = MAX(home + 40, self.view.bounds.size.width - 18 - 36);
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
    if (!self.chatBar) { self.chatBar = [[BRSlotChatBar alloc] initWithRoomID:@"safari-slots"]; self.chatBar.hostViewController = self; [self.chatBar attachToView:self.view]; }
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
        if (self.journalPanel) [self.journalPanel removeFromSuperview];
        if (self.journalIntro) [self.journalIntro removeFromSuperview];
        self.journalIntroThen = nil;
        _autoSpin = NO;
        [self refreshSpinButtonTitle];
        [_winGIF reset];
    }
}

- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
    [BRSafariArt purgeCache];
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
    button.tintColor = SFGold();
    button.backgroundColor = [SFC(0xFFFFFF) colorWithAlphaComponent:.10];
    button.layer.cornerRadius = 9;
    button.layer.borderWidth = 1;
    button.layer.borderColor = [SFGold() colorWithAlphaComponent:.55].CGColor;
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
    SFControlButton *button = [SFControlButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.titleLabel.numberOfLines = 2;
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightHeavy];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:SFGold() forState:UIControlStateNormal];
    [button setTitleColor:[UIColor colorWithWhite:1 alpha:.85] forState:UIControlStateDisabled];
    CGFloat hue = 0, saturation = 0, brightness = 0, alpha = 1;
    [color getHue:&hue saturation:&saturation brightness:&brightness alpha:&alpha];
    UIColor *top = [UIColor colorWithHue:hue saturation:MAX(0, saturation - .08) brightness:MIN(1, brightness + .22) alpha:1];
    UIColor *bottom = [UIColor colorWithHue:hue saturation:saturation brightness:MAX(0, brightness - .12) alpha:1];
    button.fillGradient.colors = @[(id)top.CGColor, (id)color.CGColor, (id)bottom.CGColor];
    button.backgroundColor = UIColor.clearColor;
    button.layer.cornerRadius = 14;
    button.layer.borderWidth = 1.5;
    button.layer.borderColor = [SFGold() colorWithAlphaComponent:.8].CGColor;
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
    cap.textColor = [SFGold() colorWithAlphaComponent:.8];
    cap.textAlignment = alignment;
    UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = SFGold();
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
    self.view.backgroundColor = SFC(0x0B0805);
    self.background = [[SFGradientView alloc] initWithFrame:self.view.bounds];
    self.background.userInteractionEnabled = NO;
    self.background.gradientLayer.colors = @[(id)SFC(0x3A2A1C).CGColor, (id)SFC(0x0B0805).CGColor];
    [self.view insertSubview:self.background atIndex:0];

    self.navigationItem.hidesBackButton = YES;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:[self navButton:SFLoc(@"BRSlot.Picker.Back", @"‹  BRAINROT") action:@selector(backTapped)]];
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
    titleExtrusion.attributedText = [[NSAttributedString alloc] initWithString:(self.vipMode ? @"WILD SAFARI VIP" : @"WILD SAFARI") attributes:@{
        NSFontAttributeName: SFItalic(38, UIFontWeightBlack),
        NSForegroundColorAttributeName: SFC(0x4A2A08), NSStrokeColorAttributeName: SFC(0x4A2A08), NSStrokeWidthAttributeName: @-4}];
    titleExtrusion.adjustsFontSizeToFitWidth = YES; titleExtrusion.minimumScaleFactor = .6;
    titleExtrusion.userInteractionEnabled = NO;

    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.textAlignment = NSTextAlignmentCenter;
    title.numberOfLines = 1;
    title.attributedText = [[NSAttributedString alloc] initWithString:(self.vipMode ? @"WILD SAFARI VIP" : @"WILD SAFARI") attributes:@{
        NSFontAttributeName: SFItalic(38, UIFontWeightBlack),
        NSForegroundColorAttributeName: SFC(0xFFFFFF), NSStrokeColorAttributeName: SFC(0xE0861A), NSStrokeWidthAttributeName: @-3}];
    title.adjustsFontSizeToFitWidth = YES; title.minimumScaleFactor = .6;
    title.layer.shadowColor = SFC(0xFFB347).CGColor;
    title.layer.shadowOpacity = .75; title.layer.shadowRadius = 10; title.layer.shadowOffset = CGSizeZero;
    UIImageView *headerCar = [[UIImageView alloc] initWithImage:[BRSafariArt imageForSymbol:SFSymbolElephant size:CGSizeMake(36, 36)]];
    self.headerCarView = headerCar;
    headerCar.translatesAutoresizingMaskIntoConstraints = NO;
    headerCar.contentMode = UIViewContentModeScaleAspectFit;
    headerCar.userInteractionEnabled = NO;
    headerCar.isAccessibilityElement = NO;
    UILabel *subtitle = [UILabel new];
    self.subtitleLabel = subtitle;
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    subtitle.textAlignment = NSTextAlignmentCenter;
    subtitle.attributedText = [[NSAttributedString alloc] initWithString:@"9 LINES · SUN WILDS · PHOTO SAFARI" attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightHeavy],
        NSForegroundColorAttributeName: [UIColor colorWithRed:1 green:.96 blue:.86 alpha:.95], NSKernAttributeName: @1}];
    subtitle.adjustsFontSizeToFitWidth = YES;
    subtitle.minimumScaleFactor = .7;
    // The landscape left rail is 140pt wide; let the title and
    // subtitle shrink to fit it instead of truncating.
    titleExtrusion.minimumScaleFactor = .35;
    title.minimumScaleFactor = .35;
    subtitle.minimumScaleFactor = .5;

    self.balanceLabel = [UILabel new];
    self.winLabel = [UILabel new];
    UIView *balanceBlock = [self statBlockCaption:SFLoc(@"BRSlot.SF.Balance", @"BALANCE") value:self.balanceLabel alignment:NSTextAlignmentLeft icon:SFParticleImage(0)];
    UIView *winBlock = [self statBlockCaption:SFLoc(@"BRSlot.SF.Win", @"WIN") value:self.winLabel alignment:NSTextAlignmentRight icon:[UIImage systemImageNamed:@"camera.fill"]];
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
    self.infoCard = [[SFGradientView alloc] init];
    self.infoCard.translatesAutoresizingMaskIntoConstraints = NO;
    self.infoCard.gradientLayer.colors = @[(id)SFC(0x4A3420).CGColor, (id)SFC(0x1B1208).CGColor];
    self.infoCard.gradientLayer.startPoint = CGPointMake(.5, 0);
    self.infoCard.gradientLayer.endPoint = CGPointMake(.5, 1);
    self.infoCard.layer.cornerRadius = 16;
    self.infoCard.layer.borderWidth = 1.5;
    self.infoCard.layer.borderColor = [SFGold() colorWithAlphaComponent:.55].CGColor;
    self.infoCard.layer.shadowColor = SFC(0xE0861A).CGColor;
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
    self.bannerLabel.textColor = SFGold();
    self.bannerLabel.shadowColor = [UIColor colorWithWhite:0 alpha:.75];
    self.bannerLabel.shadowOffset = CGSizeMake(0, 1);
    self.trackView = [UIImageView new];
    self.trackView.translatesAutoresizingMaskIntoConstraints = NO;
    self.trackView.contentMode = UIViewContentModeScaleToFill;
    self.trackView.clipsToBounds = YES;
    self.trackView.layer.cornerRadius = 10;
    self.trackView.layer.borderWidth = 1.5;
    self.trackView.layer.borderColor = [SFGold() colorWithAlphaComponent:.65].CGColor;
    self.meterFill = [UIView new];
    self.meterFill.clipsToBounds = YES;
    self.meterFill.layer.cornerRadius = 9;
    self.meterGradient = [CAGradientLayer layer];
    self.meterGradient.colors = @[(id)[SFC(0xC8861E) colorWithAlphaComponent:.0].CGColor, (id)[SFC(0xFFE08A) colorWithAlphaComponent:.75].CGColor, (id)[SFC(0xFFFFFF) colorWithAlphaComponent:.95].CGColor];
    self.meterGradient.startPoint = CGPointMake(0, .5); self.meterGradient.endPoint = CGPointMake(1, .5);
    [self.meterFill.layer addSublayer:self.meterGradient];
    [self.trackView addSubview:self.meterFill];
    self.meterCar = [[UIImageView alloc] initWithImage:[BRSafariArt meterCameraWithSize:CGSizeMake(kSFCarW, kSFCarH)]];
    self.meterCar.contentMode = UIViewContentModeScaleAspectFit;
    self.meterCar.frame = CGRectMake(6, 6, kSFCarW, kSFCarH);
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
    self.machine.backgroundColor = SFC(0x2A1D12);
    self.machine.layer.cornerRadius = 22;
    self.machine.layer.borderWidth = 4;
    self.machine.layer.borderColor = SFC(0xE0861A).CGColor;
    self.machine.layer.shadowColor = SFC(0xFFB347).CGColor;
    self.machine.layer.shadowRadius = 18;
    self.machine.layer.shadowOffset = CGSizeZero;
    self.machine.layer.shadowOpacity = 0;
    UIStackView *reelStack = [UIStackView new];
    reelStack.translatesAutoresizingMaskIntoConstraints = NO;
    reelStack.axis = UILayoutConstraintAxisHorizontal;
    reelStack.distribution = UIStackViewDistributionFillEqually;
    reelStack.spacing = 4;
    [self.machine addSubview:reelStack];
    for (int r = 0; r < SF_REELS; r++) {
        UIView *reel = [UIView new];
        reel.clipsToBounds = YES;
        reel.layer.cornerRadius = 8;
        reel.layer.borderWidth = 1.5;
        reel.layer.borderColor = [SFGold() colorWithAlphaComponent:.85].CGColor;
        SFGradientView *paper = [[SFGradientView alloc] initWithFrame:CGRectZero];
        paper.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        paper.gradientLayer.colors = @[(id)SFC(0xFFF6E0).CGColor, (id)SFC(0xE8D6AE).CGColor];
        [reel addSubview:paper];
        UIView *strip = [UIView new];
        [reel addSubview:strip];
        NSMutableArray<UIView *> *marks = [NSMutableArray array];
        for (int row = 0; row < SF_ROWS; row++) {
            UIView *mark = [UIView new];
            mark.hidden = YES;
            mark.userInteractionEnabled = NO;
            mark.layer.borderWidth = 3;
            mark.layer.cornerRadius = 8;
            [reel addSubview:mark];
            [marks addObject:mark];
        }
        SFGradientView *shade = [[SFGradientView alloc] initWithFrame:CGRectZero];
        shade.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        shade.userInteractionEnabled = NO;
        shade.gradientLayer.colors = @[(id)[SFC(0x8A5A2A) colorWithAlphaComponent:.14].CGColor, (id)[UIColor clearColor].CGColor,
                                       (id)[UIColor clearColor].CGColor, (id)[SFC(0x8A5A2A) colorWithAlphaComponent:.10].CGColor];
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
    self.totalBetLabel.textColor = [SFGold() colorWithAlphaComponent:.85];
    self.totalBetLabel.adjustsFontSizeToFitWidth = YES; self.totalBetLabel.minimumScaleFactor = .7;

    UIView *messagePanel = [UIView new];
    messagePanel.translatesAutoresizingMaskIntoConstraints = NO;
    messagePanel.layer.cornerRadius = 14;
    messagePanel.layer.borderWidth = 1;
    messagePanel.layer.borderColor = [SFGold() colorWithAlphaComponent:.6].CGColor;
    messagePanel.backgroundColor = [SFC(0x3A2916) colorWithAlphaComponent:.85];
    messagePanel.clipsToBounds = YES;
    UIVisualEffectView *panelFrost = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    panelFrost.translatesAutoresizingMaskIntoConstraints = NO;
    panelFrost.contentView.backgroundColor = [SFC(0x1B1208) colorWithAlphaComponent:.35];
    [messagePanel addSubview:panelFrost];
    for (NSInteger side = 0; side < 2; side++) {
        UIView *chequer = [UIView new];
        chequer.translatesAutoresizingMaskIntoConstraints = NO;
        chequer.backgroundColor = SFChequerColor();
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

    UIColor *steel = SFC(0x5A4326);
    self.oddsButton = [self controlButton:NSLocalizedString(@"BRSlot.Navigation.Odds", nil) color:steel action:@selector(showPays)];
    self.betButton = [self controlButton:@"" color:steel action:@selector(cycleBet)];
    self.maxButton = [self controlButton:@"" color:SFC(0xDF9900) action:@selector(maxBet)];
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
    [self.maxButton setTitleColor:SFC(0x342000) forState:UIControlStateNormal];
    [self.maxButton setTitleColor:[SFC(0x342000) colorWithAlphaComponent:.85] forState:UIControlStateDisabled];
    self.maxButton.tintColor = SFC(0x342000);
    UIStackView *controls = [[UIStackView alloc] initWithArrangedSubviews:@[self.betButton, self.oddsButton, self.maxButton]];
    controls.translatesAutoresizingMaskIntoConstraints = NO;
    controls.axis = UILayoutConstraintAxisHorizontal;
    controls.distribution = UIStackViewDistributionFillEqually;
    controls.spacing = 10;
    self.controlsStack = controls;
    self.spinButton = [self controlButton:SFLoc(@"BRSlot.SF.Spin", @"SPIN") color:SFC(0x2E8B3A) action:@selector(spinTapped)];
    [self.spinButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [self.spinButton setTitleColor:[UIColor colorWithWhite:1 alpha:.85] forState:UIControlStateDisabled];
    self.spinButton.layer.borderColor = SFC(0xFFE08A).CGColor;
    self.spinButton.titleLabel.font = SFItalic(22, UIFontWeightBlack);
    UILongPressGestureRecognizer *spinHold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(spinHeld:)];
    spinHold.minimumPressDuration = 1.0;
    [self.spinButton addGestureRecognizer:spinHold];
    self.spinButton.layer.borderWidth = 2.5;
    ((SFControlButton *)self.spinButton).glossGradient.hidden = NO;
    self.spinButton.layer.shadowColor = SFC(0x7CFF8A).CGColor;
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
        chequer.backgroundColor = SFChequerColor();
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
        kerb.backgroundColor = SFChequerColor();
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
        [headerCar.widthAnchor constraintEqualToConstant:36],
        [headerCar.heightAnchor constraintEqualToConstant:36],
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
    if (self.reelViews.count != SF_REELS) return;
    CGFloat width = self.reelViews[0].bounds.size.width;
    if (width < 10 || _reelsMoving) return;
    if (_stripsBuilt && fabs(width - _cellSize) < 0.5) return;
    _cellSize = width;
    _stripsBuilt = YES;
    for (NSInteger r = 0; r < SF_REELS; r++) {
        [self configureStripForReel:r final:_board[r] old:_board[r] fillers:0];
        for (NSInteger row = 0; row < SF_ROWS; row++) {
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
        if (i == 0) symbol = SFFiller(NO);
        else if (i <= 3) symbol = fin[i - 1];
        else if (i < 4 + K) symbol = SFFiller(YES);
        else symbol = old[i - (4 + K)];
        cell.image = [BRSafariArt imageForSymbol:(SFSymbol)symbol size:imageSize];
    }
    strip.frame = CGRectMake(0, -s, s, total * s);
}

/// Seamless blur: a repeating pattern slid by exactly one period, forever, until
/// the result arrives.
- (void)startReelLoops {
    _reelsMoving = YES;
    CGFloat s = _cellSize, inset = s * 0.05;
    CGSize imageSize = CGSizeMake(s - 2 * inset, s - 2 * inset);
    NSInteger P = kSFLoopPeriod, total = P + 3;
    for (NSInteger r = 0; r < SF_REELS; r++) {
        UIView *strip = self.strips[r];
        NSMutableArray<UIImageView *> *cells = self.stripCells[r];
        int pattern[kSFLoopPeriod];
        for (NSInteger i = 0; i < P; i++) pattern[i] = SFFiller(NO);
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
            cell.image = [BRSafariArt imageForSymbol:(SFSymbol)pattern[i % P] size:imageSize];
        }
        strip.frame = CGRectMake(0, -(CGFloat)P * s, s, total * s);
        CABasicAnimation *loop = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
        loop.fromValue = @0;
        loop.toValue = @((CGFloat)P * s);
        loop.duration = P / kSFLoopSpeed;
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

- (NSArray<NSNumber *> *)activeBets { return self.vipMode ? SFVIPBets() : SFBets(); }
- (NSString *)betDefaultsKey { return self.vipMode ? kSFVIPBetKey : kSFBetKey; }
- (NSInteger)betPerLine { return [self activeBets][_betIndex].integerValue; }

- (void)refreshLabels {
    self.balanceLabel.text = [NSString stringWithFormat:SFLoc(@"BRSlot.Balance.Value", @"🪙 %@"), EZCommaBalance(_balance)];
    NSInteger lines = _lines, bet = [self betPerLine];
    [self.betButton setTitle:[NSString stringWithFormat:SFLoc(@"BRSlot.SF.Bet", @"BET / LINE\n%ld"), (long)bet] forState:UIControlStateNormal];
    [self.maxButton setTitle:[NSString stringWithFormat:SFLoc(@"BRSlot.SF.MaxBet", @"MAX BET\n%ld + SPIN"), (long)(SF_MAX_LINES * [self activeBets].lastObject.integerValue)] forState:UIControlStateNormal];
    self.totalBetLabel.text = [NSString stringWithFormat:SFLoc(@"BRSlot.SF.TotalBet", @"TOTAL BET  %ld COINS"), (long)(lines * bet)];
}

- (void)refreshBanner {
    self.bannerLabel.text = [NSString stringWithFormat:SFLoc(@"BRSlot.SF.Hint", @"FILM ROLL  %ld / %ld  ·  FULL ROLL PAYS 4–5× YOUR BET"), (long)_meterFilm, (long)_meterSize];
    self.bannerLabel.textColor = SFGold();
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
    self.messageLabel.textColor = highlight ? SFC(0xFFD86B) : [UIColor colorWithWhite:.85 alpha:1];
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
    _lines = SF_MAX_LINES;
    _betIndex = (NSInteger)[self activeBets].count - 1;
    [NSUserDefaults.standardUserDefaults setInteger:_lines forKey:kSFLinesKey];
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
    SFPaytableViewController *pays = [SFPaytableViewController new];
    pays.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:pays animated:YES completion:nil];
}

- (void)showCoinStore {
    if (self.presentedViewController) return;
    EZCoinStoreViewController *store = [EZCoinStoreViewController new];
    store.showLowCoinsWarning = YES;
    store.triggeringFeatureName = SFLoc(@"BRSlot.SF.StoreFeature", @"Safari");
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:store];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

#pragma mark Server

- (void)request:(NSDictionary *)payload completion:(void (^)(NSDictionary *result, NSString *error, NSInteger status))completion {
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *authError) {
        if (!token) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, SFLoc(@"BRSlot.SF.SignIn", @"Please sign in to play Safari."), 401); });
            return;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/ez-safari-spin"]]];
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
            else if (status < 200 || status >= 300) error = SFString(result[@"reason"]) ?: SFString(result[@"error"]) ?: SFLoc(@"BRSlot.SF.RequestFailed", @"The request failed. Your balance is unchanged.");
            dispatch_async(dispatch_get_main_queue(), ^{ completion(result, error, status); });
        }] resume];
    }];
}

/// Syncs the balance and the film roll (the meter lives on the server).
- (void)refreshState {
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        if (self->_busy) return;
        self->_balance = balance;
        self->_balanceChecked = YES;
        [self refreshLabels];
    }];
    [self request:@{@"action": @"status"} completion:^(NSDictionary *result, NSString *error, NSInteger status) {
        if (self->_leaving || self->_busy || !result || error) return;
        if (result[@"meter_film"]) {
            if (SFInteger(result[@"meter_size"]) > 0) self->_meterSize = SFInteger(result[@"meter_size"]);
            self->_meterFilm = MAX(0, MIN(self->_meterSize, SFInteger(result[@"meter_film"])));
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
    if (_spinSettled && self.result && !_autoSpin && !_leaving && !_meterBusy && ![self hasFreeSpins] && _cameraTotal == 0) {
        // Ordinary spin already settled: _busy here only covers the win
        // presentation, so this tap is a respin, not a slam. Bumping
        // _winGen cancels the pending presentation chain (presentWinsThen:
        // and dropWildsThen: both check it), so afterSpin never runs for
        // this spin; settle the balance/meter state it would have synced
        // (syncSoon already ran in finishSpin) before firing.
        _slamRespin = NO;
        _winGen++;
        _balance = SFInteger(self.result[@"balance"]) - SFInteger(self.result[@"meter_payout"]) - SFInteger(self.result[@"bonus_payout"]);
        _balanceChecked = YES;
        if (SFInteger(self.result[@"meter_size"]) > 0) _meterSize = SFInteger(self.result[@"meter_size"]);
        if (self.result[@"meter_film"]) { _meterFilm = MAX(0, MIN(_meterSize, SFInteger(self.result[@"meter_film"]))); [self updateMeterAnimated:YES]; }
        [BRSlotCelebration dismissCelebrationsInView:self.view];
        [BRSlotChrome finishAndDismissWinCountUpInView:self.view];
        [self clearHighlights];
        _busy = NO;
        [self refreshLabels];
        [self updateControls];
        [self fireSpin];
        return;
    }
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
    for (int r = 0; r < SF_REELS; r++)
        for (int row = 0; row < SF_ROWS; row++) _board[r][row] = _grid[r][row];
    [self finishSpin];
}

- (void)spinHeld:(UILongPressGestureRecognizer *)press {
    if (press.state != UIGestureRecognizerStateBegan) return;
    if (_busy || _autoSpin) return;
    _spinHoldConsumed = YES;
    _autoSpin = YES;
    [self refreshSpinButtonTitle];
    [self haptic:UIImpactFeedbackStyleMedium];
    [self setMessage:SFLoc(@"BRSlot.SF.AutoSpin.On", @"Auto-spin on — tap SPIN to stop") highlight:YES];
    [self autoSpinNext];
}

- (void)refreshSpinButtonTitle {
    [self.spinButton setTitle:_autoSpin ? SFLoc(@"BRSlot.SF.AutoSpin.Stop", @"STOP") : SFLoc(@"BRSlot.SF.Spin", @"SPIN") forState:UIControlStateNormal];
}

- (void)stopAutoSpin {
    if (!_autoSpin) return;
    _autoSpin = NO;
    [self refreshSpinButtonTitle];
    [self updateControls];
    [self setMessage:SFLoc(@"BRSlot.SF.AutoSpin.Off", @"Auto-spin off") highlight:NO];
}

- (void)autoSpinNext {
    if (!_autoSpin || _leaving || _busy) return;
    NSInteger wager = _lines * [self betPerLine];
    if (_balanceChecked && _balance < wager) {
        [self stopAutoSpin];
        [self setMessage:[NSString stringWithFormat:SFLoc(@"BRSlot.SF.NeedCoins", @"You need %ld coins for that bet."), (long)wager] highlight:NO];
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
            [self setMessage:[NSString stringWithFormat:SFLoc(@"BRSlot.SF.NeedCoins", @"You need %ld coins for that bet."), (long)wager] highlight:NO];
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
            [self setMessage:[NSString stringWithFormat:SFLoc(@"BRSlot.SF.NeedCoins", @"You need %ld coins for that bet."), (long)wager] highlight:NO];
            [self showCoinStore];
            return;
        }
        [self beginSpin];
    }];
}

- (void)beginSpin {
    [BRSlotChrome finishAndDismissWinCountUpInView:self.view];
    _winGen++; _spinSettled = NO; _slamRespin = NO; self.result = nil;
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
    [self setMessage:SFLoc(@"BRSlot.Spinning", @"Spinning…") highlight:NO];
    [self startReelLoops];
    [self.audio playSpinStart];
    [self haptic:UIImpactFeedbackStyleMedium];

    NSUInteger epoch = _epoch;
    NSMutableDictionary *spinBody = [@{@"lines": @(lines), @"bet_per_line": @(bet)} mutableCopy]; if (self.vipMode) spinBody[@"vip"] = @YES; [self request:spinBody completion:^(NSDictionary *result, NSString *error, NSInteger status) {
        if (self->_epoch != epoch || self->_leaving) return;
        if (error || ![self parseResult:result]) {
            [self failSpin:error ?: SFLoc(@"BRSlot.SF.BadResponse", @"Unexpected response. Your balance is unchanged.") status:status];
            return;
        }
        [self revealResult:result];
    }];
}

- (void)failSpin:(NSString *)message status:(NSInteger)status {
    [EZAppErrorReporter reportSource:@"safari_slots" code:@"spin_failed" message:message];
    _autoSpin = NO;
    [self refreshSpinButtonTitle];
    _balanceChecked = NO;
    [self stopReelLoops];
    _reelsMoving = NO;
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
    if (![reels isKindOfClass:NSArray.class] || reels.count != SF_REELS) return NO;
    int grid[SF_REELS][SF_ROWS], perReel[SF_REELS] = {0}, nitros = 0;
    for (NSInteger c = 0; c < SF_REELS; c++) {
        NSArray *column = reels[c];
        if (![column isKindOfClass:NSArray.class] || column.count != SF_ROWS) return NO;
        for (NSInteger row = 0; row < SF_ROWS; row++) {
            if (![column[row] isKindOfClass:NSString.class]) return NO;
            NSInteger index = [BRSafariArt symbolForServerName:column[row]];
            if (index < 0) return NO;
            grid[c][row] = (int)index;
            if (index == SFSymbolCamera) { perReel[c]++; nitros++; }
        }
    }
    // A reel is a flag reel only if the server says so AND all three cells really are flags.
    BOOL wild[SF_REELS] = {NO};
    NSArray *wildList = [result[@"wild_reels"] isKindOfClass:NSArray.class] ? result[@"wild_reels"] : @[];
    for (id entry in wildList) {
        NSInteger r = SFInteger(entry);
        if (r < 0 || r >= SF_REELS) continue;
        BOOL all = YES;
        for (int row = 0; row < SF_ROWS; row++) if (grid[r][row] != SFSymbolSun) all = NO;
        wild[r] = all;
    }
    memcpy(_grid, grid, sizeof(grid));
    memcpy(_cameraOnReel, perReel, sizeof(perReel));
    memcpy(_wildReel, wild, sizeof(wild));
    _cameraTotal = nitros;
    return YES;
}

/// Lands the reels left to right. Once two nitro canisters are showing, every
/// remaining reel takes longer so the engine has time to build. Flag reels land
/// on throwaway symbols; the flags fall in over them once the reels are down.
- (void)revealResult:(NSDictionary *)result {
    self.result = result;
    if (_slamRespin) { [self slamSettleNow]; return; }
    [self stopReelLoops];
    CGFloat s = _cellSize;
    double stopAt[SF_REELS];
    double t = 0.7;
    int before = 0;
    for (int r = 0; r < SF_REELS; r++) {
        if (r > 0) {
            t += 0.30;
            if (before >= 2 && before < SF_MAX_CAMERA) t += 0.65;
        }
        stopAt[r] = t;
        before += _cameraOnReel[r];
    }
    NSUInteger epoch = _epoch;
    NSUInteger revealGen = _winGen;
    for (NSInteger r = 0; r < SF_REELS; r++) {
        NSInteger K = MAX(6, lround(stopAt[r] * 11.0));
        int shown[SF_ROWS];
        for (int row = 0; row < SF_ROWS; row++) shown[row] = _wildReel[r] ? SFFiller(NO) : _grid[r][row];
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
    for (int row = 0; row < SF_ROWS; row++) _board[reel][row] = _grid[reel][row];
    int before = 0;
    for (int r = 0; r < reel; r++) before += _cameraOnReel[r];
    int here = _cameraOnReel[reel];
    int total = before + here;
    [self.audio playReelStop:reel];
    [self haptic:here ? UIImpactFeedbackStyleHeavy : UIImpactFeedbackStyleLight];

    // Same zing for every canister, one pentatonic step higher each time.
    int k = 0;
    for (int row = 0; row < SF_ROWS; row++) {
        if (_grid[reel][row] != SFSymbolCamera) continue;
        NSInteger noteIndex = before + k;
        NSInteger rowCopy = row;
        [self after:0.05 + k * 0.17 do:^{
            [self.audio playShutterAtIndex:noteIndex];
            [self pulseCameraAtReel:reel row:rowCopy];
        }];
        k++;
    }
    // The log-drum roll starts with the second camera and grows with each one after,
    // while the remaining reels take longer to land (see revealResult:).
    if (total >= 2 && total < SF_MAX_CAMERA && reel < SF_REELS - 1) {
        NSInteger level = MIN(3, total - 1);
        NSUInteger rollGen = _winGen;
        [self after:(here ? 0.3 + here * 0.1 : 0) do:^{
            // A slam-settle (or a newer spin) in the delay must not
            // leave the roll starting over a settled board.
            if (!self->_spinSettled && rollGen == self->_winGen)
                [self.audio startDrumRollLevel:level];
        }];
    }
    if (total == SF_MAX_CAMERA && here > 0) [self.audio stopDrumRoll];
    if (reel == SF_REELS - 1) {
        NSUInteger finishGen = _winGen; [self after:(here ? 0.45 + here * 0.17 : 0.3) do:^{ if (finishGen == self->_winGen) [self finishSpin]; }];
    }
}

- (void)finishSpin {
    if (_spinSettled) return;
    _spinSettled = YES;
    [self.audio stopDrumRoll];
    // Two cameras is one short of the Photo Safari: the near-miss sigh.
    if (_cameraTotal == 2 && ![self hasFreeSpins]) [self.audio playNearMissSigh];
    _reelsMoving = NO;
    [self layoutReelsIfNeeded];
    NSInteger balance = SFInteger(self.result[@"balance"]);
    [EZEntitlementManager.shared applyKnownBalance:balance];
    [EZRewardsManager.shared syncSoon];   // rewards: count this round and roll its item drop on the server
    if (_slamRespin && ![self hasFreeSpins] && _cameraTotal == 0) {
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
    [self dropWildsThen:^{
        [self presentWinsThen:^{ [self feedMeterThen:^{ [self playFreeSpinsThen:^{ [self afterSpin]; }]; }]; }];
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

#pragma mark - Photo Safari (free spins)

/// The five animals: Field Journal slots (in order, matching the server) and the symbols that call out
/// on a winning line of 3+ (Resources/sounds/sf-<name>.*; 4-5 monkeys use sf-monkey2).
static NSArray<NSString *> *SFAnimalNames(void) { return @[@"monkey", @"elephant", @"boar", @"giraffe", @"leopard"]; }
static SFSymbol SFAnimalSymbolAt(NSInteger i) {
    static const SFSymbol symbols[5] = { SFSymbolMonkey, SFSymbolElephant, SFSymbolBoar, SFSymbolGiraffe, SFSymbolLeopard };
    return symbols[MAX(0, MIN(4, i))];
}

/// The paid spin's free_spins block, when the server ran the bonus.
- (NSDictionary *)freeSpinsBlock {
    return [self.result[@"free_spins"] isKindOfClass:NSDictionary.class] ? self.result[@"free_spins"] : nil;
}

- (BOOL)hasFreeSpins {
    NSArray *spins = [self.freeSpinsBlock[@"spins"] isKindOfClass:NSArray.class] ? self.freeSpinsBlock[@"spins"] : nil;
    return spins.count > 0;
}

/// The animal whose call should play for a winning line (3+ of an animal), or nil.
- (NSString *)animalForLine:(NSDictionary *)line {
    if (![line isKindOfClass:NSDictionary.class] || SFInteger(line[@"matches"]) < 3) return nil;
    NSString *symbol = SFString(line[@"symbol"]);
    if (![SFAnimalNames() containsObject:symbol ?: @""]) return nil;
    // Four or five monkeys get their own, bigger call (falls back to the plain one if the file is missing).
    if ([symbol isEqualToString:@"monkey"] && SFInteger(line[@"matches"]) >= 4) return @"monkey2";
    return symbol;
}

/// Plays each distinct animal's call once (staggered) for the winning lines that earn one.
- (void)playAnimalCallsForLines:(NSArray *)lines {
    NSMutableOrderedSet<NSString *> *animals = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *line in lines) { NSString *a = [self animalForLine:line]; if (a) [animals addObject:a]; }
    NSUInteger k = 0;
    for (NSString *animal in animals) {
        [self after:0.15 + 0.55 * k++ do:^{ [self.audio playAnimalCall:animal]; }];
    }
}

- (void)playFreeSpinsThen:(dispatch_block_t)completion {
    if (![self hasFreeSpins]) { completion(); return; }
    NSDictionary *fs = self.freeSpinsBlock;
    NSArray *spins = fs[@"spins"];
    self.journalSkipRequested = NO;
    for (int i = 0; i < 5; i++) _journalStamped[i] = NO;
    _journalMult = 1;
    [self.audio startThemeTurbo:YES];
    [self journalShowIntroThen:^{
        [self buildJournalPanel];
        self.journalPanel.alpha = 0;
        [UIView animateWithDuration:0.3 animations:^{ self.journalPanel.alpha = 1; }];
        [self journalPlaySpinAtIndex:0 spins:spins completion:^{
            [self.audio startThemeTurbo:NO];
            completion();
        }];
    }];
}

#pragma mark Journal intro

- (void)journalShowIntroThen:(dispatch_block_t)then {
    NSDictionary *fs = self.freeSpinsBlock;
    NSInteger awarded = SFInteger(fs[@"awarded"]);
    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.62];
    overlay.alpha = 0;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(20, 0, W - 40, 292)];
    card.center = CGPointMake(W / 2, H * 0.44);
    card.backgroundColor = [SFC(0x1B1208) colorWithAlphaComponent:0.98];
    card.layer.cornerRadius = 22; card.layer.borderWidth = 2; card.layer.borderColor = SFGold().CGColor;
    card.layer.shadowColor = SFC(0xFFB347).CGColor; card.layer.shadowOpacity = 0.7; card.layer.shadowRadius = 22; card.layer.shadowOffset = CGSizeZero;
    [overlay addSubview:card];

    UIImageView *camera = [[UIImageView alloc] initWithImage:[BRSafariArt imageForSymbol:SFSymbolCamera size:CGSizeMake(64, 64)]];
    camera.frame = CGRectMake((card.bounds.size.width - 64) / 2, 14, 64, 64);
    [card addSubview:camera];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(10, 82, card.bounds.size.width - 20, 34)];
    title.text = SFLoc(@"BRSlot.SF.Bonus.Title", @"PHOTO SAFARI");
    title.font = SFItalic(30, UIFontWeightBlack);
    title.textColor = SFGold(); title.textAlignment = NSTextAlignmentCenter;
    title.adjustsFontSizeToFitWidth = YES; title.minimumScaleFactor = 0.6;
    [card addSubview:title];
    UILabel *count = [[UILabel alloc] initWithFrame:CGRectMake(10, 118, card.bounds.size.width - 20, 44)];
    count.text = [NSString stringWithFormat:SFLoc(@"BRSlot.SF.Bonus.Spins", @"%ld FREE SPINS"), (long)awarded];
    count.font = [UIFont systemFontOfSize:34 weight:UIFontWeightBlack];
    count.textColor = UIColor.whiteColor; count.textAlignment = NSTextAlignmentCenter;
    count.adjustsFontSizeToFitWidth = YES; count.minimumScaleFactor = 0.6;
    [card addSubview:count];
    UILabel *rules = [[UILabel alloc] initWithFrame:CGRectMake(18, 164, card.bounds.size.width - 36, 52)];
    rules.numberOfLines = 3;
    rules.text = SFLoc(@"BRSlot.SF.Bonus.Rules", @"Every animal that completes a winning line gets photographed into your Field Journal. The multiplier equals the number of animals: two make it ×2, three ×3, four ×4 and all five ×5 on every free-spin win.");
    rules.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    rules.textColor = [UIColor colorWithWhite:1 alpha:0.82]; rules.textAlignment = NSTextAlignmentCenter;
    rules.adjustsFontSizeToFitWidth = YES; rules.minimumScaleFactor = 0.8;
    [card addSubview:rules];
    CGFloat slot = MIN(46, (card.bounds.size.width - 32 - 4 * 8) / 5);
    CGFloat x0 = (card.bounds.size.width - (slot * 5 + 32)) / 2;
    for (int i = 0; i < 5; i++) {
        UIImageView *a = [[UIImageView alloc] initWithImage:[BRSafariArt imageForSymbol:SFAnimalSymbolAt(i) size:CGSizeMake(slot, slot)]];
        a.frame = CGRectMake(x0 + i * (slot + 8), 226, slot, slot);
        a.alpha = 0;
        [card addSubview:a];
        [UIView animateWithDuration:0.3 delay:0.5 + i * 0.22 options:0 animations:^{ a.alpha = 1; } completion:nil];
        [self after:0.5 + i * 0.22 do:^{ [self.audio playShutterAtIndex:i]; }];
    }
    UILabel *tap = [[UILabel alloc] initWithFrame:CGRectMake(10, 272, card.bounds.size.width - 20, 16)];
    tap.text = SFLoc(@"BRSlot.SF.Bonus.Tap", @"tap to start");
    tap.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    tap.textColor = [UIColor colorWithWhite:1 alpha:0.45]; tap.textAlignment = NSTextAlignmentCenter;
    [card addSubview:tap];

    [overlay addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(journalIntroTapped)]];
    self.journalIntro = overlay;
    self.journalIntroThen = then;
    [self.view addSubview:overlay];
    card.transform = CGAffineTransformMakeScale(0.7, 0.7);
    [UIView animateWithDuration:0.4 delay:0 usingSpringWithDamping:0.6 initialSpringVelocity:0 options:0 animations:^{
        overlay.alpha = 1; card.transform = CGAffineTransformIdentity;
    } completion:nil];
    [self.audio playSunFanfare];
    [self haptic:UIImpactFeedbackStyleHeavy];
    [self setMessage:SFLoc(@"BRSlot.SF.Bonus.Starting", @"📸 Photo Safari!") highlight:YES];
    [self after:(UIAccessibilityIsReduceMotionEnabled() ? 1.8 : 4.2) do:^{ [self journalEndIntro]; }];
}

- (void)journalIntroTapped { [self journalEndIntro]; }

- (void)journalEndIntro {
    dispatch_block_t then = self.journalIntroThen;
    if (!then) return;
    self.journalIntroThen = nil;
    UIView *overlay = self.journalIntro;
    self.journalIntro = nil;
    [UIView animateWithDuration:0.3 animations:^{ overlay.alpha = 0; } completion:^(BOOL f) { [overlay removeFromSuperview]; }];
    then();
}

#pragma mark Journal panel

- (void)buildJournalPanel {
    [self.journalPanel removeFromSuperview];
    CGFloat width = self.view.bounds.size.width - 20;
    CGFloat top = self.view.safeAreaInsets.top + 4;
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(10, top, width, 138)];
    panel.backgroundColor = [SFC(0x1B1208) colorWithAlphaComponent:0.97];
    panel.layer.cornerRadius = 16; panel.layer.borderWidth = 1.5; panel.layer.borderColor = [SFGold() colorWithAlphaComponent:0.7].CGColor;
    panel.layer.shadowColor = UIColor.blackColor.CGColor; panel.layer.shadowOpacity = 0.5; panel.layer.shadowRadius = 14; panel.layer.shadowOffset = CGSizeMake(0, 6);
    [self.view addSubview:panel];
    self.journalPanel = panel;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, width - 120, 24)];
    title.text = SFLoc(@"BRSlot.SF.Bonus.PanelTitle", @"📸 FIELD JOURNAL");
    title.font = [UIFont systemFontOfSize:16 weight:UIFontWeightHeavy];
    title.textColor = SFGold(); title.adjustsFontSizeToFitWidth = YES; title.minimumScaleFactor = 0.7;
    [panel addSubview:title];

    UIButton *skip = [UIButton buttonWithType:UIButtonTypeSystem];
    skip.frame = CGRectMake(width - 92, 8, 80, 26);
    [skip setTitle:SFLoc(@"BRSlot.SF.Bonus.Skip", @"SKIP ▸▸") forState:UIControlStateNormal];
    skip.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightHeavy];
    skip.tintColor = SFGold();
    skip.layer.cornerRadius = 8; skip.layer.borderWidth = 1; skip.layer.borderColor = [SFGold() colorWithAlphaComponent:0.5].CGColor;
    [skip addTarget:self action:@selector(journalSkipTapped) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:skip];

    CGFloat badgeW = 74;
    CGFloat slot = MIN(48, (width - 28 - badgeW - 12 - 4 * 6) / 5);
    NSMutableArray<UIImageView *> *slots = [NSMutableArray array];
    NSMutableArray<UILabel *> *checks = [NSMutableArray array];
    for (int i = 0; i < 5; i++) {
        UIImageView *iv = [[UIImageView alloc] initWithImage:[BRSafariArt imageForSymbol:SFAnimalSymbolAt(i) size:CGSizeMake(slot, slot)]];
        iv.frame = CGRectMake(14 + i * (slot + 6), 40, slot, slot);
        iv.alpha = 0.22;
        [panel addSubview:iv];
        UILabel *check = [[UILabel alloc] initWithFrame:CGRectMake(CGRectGetMaxX(iv.frame) - 14, CGRectGetMaxY(iv.frame) - 14, 18, 18)];
        check.text = @"✓"; check.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBlack];
        check.textColor = UIColor.whiteColor; check.textAlignment = NSTextAlignmentCenter;
        check.backgroundColor = SFC(0x2E9E48); check.layer.cornerRadius = 9; check.clipsToBounds = YES;
        check.hidden = YES;
        [panel addSubview:check];
        [slots addObject:iv]; [checks addObject:check];
    }
    self.journalSlots = slots; self.journalChecks = checks;

    UILabel *cap = [[UILabel alloc] initWithFrame:CGRectMake(width - badgeW - 12, 38, badgeW, 14)];
    cap.text = SFLoc(@"BRSlot.SF.Bonus.Mult", @"MULTIPLIER");
    cap.font = [UIFont systemFontOfSize:9 weight:UIFontWeightHeavy];
    cap.textColor = [UIColor colorWithWhite:1 alpha:0.55]; cap.textAlignment = NSTextAlignmentCenter;
    [panel addSubview:cap];
    self.journalMultLabel = [[UILabel alloc] initWithFrame:CGRectMake(width - badgeW - 12, 50, badgeW, 44)];
    self.journalMultLabel.text = @"×1";
    self.journalMultLabel.font = SFItalic(38, UIFontWeightBlack);
    self.journalMultLabel.textColor = SFGold(); self.journalMultLabel.textAlignment = NSTextAlignmentCenter;
    self.journalMultLabel.adjustsFontSizeToFitWidth = YES; self.journalMultLabel.minimumScaleFactor = 0.6;
    [panel addSubview:self.journalMultLabel];

    self.journalStatusLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 104, width - 130, 24)];
    self.journalStatusLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    self.journalStatusLabel.textColor = [UIColor colorWithWhite:1 alpha:0.9];
    self.journalStatusLabel.adjustsFontSizeToFitWidth = YES; self.journalStatusLabel.minimumScaleFactor = 0.7;
    self.journalStatusLabel.text = SFLoc(@"BRSlot.SF.Bonus.Hint", @"Photograph every animal!");
    [panel addSubview:self.journalStatusLabel];
    self.journalWinLabel = [[UILabel alloc] initWithFrame:CGRectMake(width - 124, 104, 112, 24)];
    self.journalWinLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightHeavy];
    self.journalWinLabel.textColor = [UIColor colorWithWhite:1 alpha:0.45]; self.journalWinLabel.textAlignment = NSTextAlignmentRight;
    self.journalWinLabel.text = @"WIN +0";
    [panel addSubview:self.journalWinLabel];
}

- (void)journalSkipTapped { self.journalSkipRequested = YES; }

- (void)journalMarkAnimalAtIndex:(NSInteger)i animated:(BOOL)animated {
    if (i < 0 || i >= 5 || !self.journalSlots) return;
    _journalStamped[i] = YES;
    UIImageView *slot = self.journalSlots[i];
    UILabel *check = self.journalChecks[i];
    check.hidden = NO;
    void (^apply)(void) = ^{ slot.alpha = 1; };
    if (!animated) { apply(); return; }
    slot.transform = CGAffineTransformMakeScale(1.5, 1.5);
    [UIView animateWithDuration:0.4 delay:0 usingSpringWithDamping:0.45 initialSpringVelocity:0 options:0 animations:^{ apply(); slot.transform = CGAffineTransformIdentity; } completion:nil];
}

- (void)journalSetMultiplier:(NSInteger)mult animated:(BOOL)animated {
    mult = MAX(1, mult);
    self.journalMultLabel.text = [NSString stringWithFormat:@"×%ld", (long)mult];
    BOOL up = mult > _journalMult;
    _journalMult = mult;
    if (up && animated) {
        [UIView animateWithDuration:0.18 animations:^{ self.journalMultLabel.transform = CGAffineTransformMakeScale(1.5, 1.5); } completion:^(BOOL f) {
            [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.45 initialSpringVelocity:0 options:0 animations:^{ self.journalMultLabel.transform = CGAffineTransformIdentity; } completion:nil];
        }];
    }
}

#pragma mark Journal play

/// Lands one free spin's reels: no balance or meter side effects (the round was
/// settled by the server with the paid spin); presentation only.
- (void)journalRevealThen:(dispatch_block_t)completion {
    [self stopReelLoops];
    [self removeWildBlocksAnimated:YES];
    [self journalHideWinSplash];
    NSUInteger epoch = _epoch;
    CGFloat s = _cellSize;
    if (UIAccessibilityIsReduceMotionEnabled() || s < 10) {
        for (int r = 0; r < SF_REELS; r++) {
            int shown[SF_ROWS];
            for (int row = 0; row < SF_ROWS; row++) shown[row] = _wildReel[r] ? SFFiller(NO) : _grid[r][row];
            [self configureStripForReel:r final:shown old:_board[r] fillers:0];
            for (int row = 0; row < SF_ROWS; row++) _board[r][row] = _grid[r][row];
        }
        completion();
        return;
    }
    double stopAt[SF_REELS];
    double t = 1.1;
    int before = 0;
    for (int r = 0; r < SF_REELS; r++) {
        if (r > 0) {
            t += 0.4;
            if (before >= 2 && before < SF_MAX_CAMERA) t += 0.55;
        }
        stopAt[r] = t;
        before += _cameraOnReel[r];
    }
    __block NSInteger stopped = 0;
    for (NSInteger r = 0; r < SF_REELS; r++) {
        NSInteger K = MAX(6, lround(stopAt[r] * 11.0));
        int shown[SF_ROWS];
        for (int row = 0; row < SF_ROWS; row++) shown[row] = _wildReel[r] ? SFFiller(NO) : _grid[r][row];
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
            for (int row = 0; row < SF_ROWS; row++) self->_board[r][row] = self->_grid[r][row];
            stopped++;
            if (stopped == SF_REELS) completion();
        }];
    }
}

- (void)journalPlaySpinAtIndex:(NSInteger)index spins:(NSArray *)spins completion:(dispatch_block_t)completion {
    if (self.journalSkipRequested) { [self journalSkipToFinishWithSpins:spins completion:completion]; return; }
    if (index >= (NSInteger)spins.count) { [self journalFinishWithCompletion:completion]; return; }
    NSDictionary *entry = [spins[index] isKindOfClass:NSDictionary.class] ? spins[index] : nil;
    if (!entry || ![self parseResult:entry]) {
        [self journalPlaySpinAtIndex:index + 1 spins:spins completion:completion];
        return;
    }
    self.journalStatusLabel.text = [NSString stringWithFormat:SFLoc(@"BRSlot.SF.Bonus.Spin", @"Spin %ld of %ld"), (long)(index + 1), (long)spins.count];
    [self.audio playSpinStart];
    [self journalRevealThen:^{
        if (self.journalSkipRequested) { [self journalSkipToFinishWithSpins:spins completion:completion]; return; }
        [self dropWildsThen:^{
            if (self.journalSkipRequested) { [self journalSkipToFinishWithSpins:spins completion:completion]; return; }
            [self journalPresentEntry:entry then:^{
                [self journalPlaySpinAtIndex:index + 1 spins:spins completion:completion];
            }];
        }];
    }];
}

- (void)journalPresentEntry:(NSDictionary *)entry then:(dispatch_block_t)then {
    NSInteger payout = SFInteger(entry[@"payout"]);
    NSArray *winners = [entry[@"winning_lines"] isKindOfClass:NSArray.class] ? entry[@"winning_lines"] : @[];
    NSArray<UIColor *> *palette = SFLineColors();
    for (NSDictionary *line in winners) {
        if (![line isKindOfClass:NSDictionary.class]) continue;
        NSArray *rows = [line[@"rows"] isKindOfClass:NSArray.class] ? line[@"rows"] : @[];
        NSInteger matches = MIN(5, MAX(0, SFInteger(line[@"matches"])));
        UIColor *color = palette[MAX(0, SFInteger(line[@"index"])) % (NSInteger)palette.count];
        for (NSInteger col = 0; col < matches && col < (NSInteger)rows.count; col++) {
            NSInteger row = SFInteger(rows[col]);
            if (row >= 0 && row < SF_ROWS) [self lightCellAtReel:col row:row color:color pulse:NO];
        }
    }
    self.journalWinLabel.text = [NSString stringWithFormat:SFLoc(@"BRSlot.SF.Bonus.WinReadout", @"WIN +%ld"), (long)payout];
    self.journalWinLabel.textColor = payout > 0 ? SFGold() : [UIColor colorWithWhite:1 alpha:0.45];
    if (payout > 0) {
        [self setMessage:[NSString stringWithFormat:SFLoc(@"BRSlot.SF.Bonus.SpinWin", @"Free spin +%ld"), (long)payout] highlight:YES];
        [self.audio playWinForPayoutRatio:(double)payout / (double)MAX(1, _spinWager)];
        [self playAnimalCallsForLines:winners];
        [self journalShowWinSplash:payout];
    }
    NSArray *stamped = [entry[@"stamped"] isKindOfClass:NSArray.class] ? entry[@"stamped"] : @[];
    NSInteger mult = SFInteger(entry[@"multiplier"]);
    NSInteger added = SFInteger(entry[@"spins_added"]);
    BOOL rm = UIAccessibilityIsReduceMotionEnabled();
    [self after:(payout > 0 ? (rm ? 0.3 : 1.2) : 0.15) do:^{
        [self journalStampNames:stamped winners:winners then:^{
            if (mult > self->_journalMult) {
                [self journalSetMultiplier:mult animated:YES];
                [self.audio playSunFanfare];
                [self haptic:UIImpactFeedbackStyleMedium];
                self.journalStatusLabel.text = [NSString stringWithFormat:SFLoc(@"BRSlot.SF.Bonus.MultiplierUp", @"Multiplier ×%ld!"), (long)mult];
            }
            if (added > 0) {
                self.journalStatusLabel.text = [NSString stringWithFormat:SFLoc(@"BRSlot.SF.Bonus.Added", @"+%ld FREE SPINS!"), (long)added];
                [self.audio playShutterAtIndex:3];
                [self haptic:UIImpactFeedbackStyleHeavy];
            }
            NSTimeInterval hold = (added > 0 || stamped.count > 0) ? 1.3 : (payout > 0 ? 1.0 : 0.45);
            [self after:hold do:^{
                [self clearHighlights];
                then();
            }];
        }];
    }];
}

/// Each newly photographed animal flies from its winning line into its journal slot.
- (void)journalStampNames:(NSArray *)names winners:(NSArray *)winners then:(dispatch_block_t)then {
    NSMutableArray<NSNumber *> *indexes = [NSMutableArray array];
    for (id name in names) {
        NSUInteger i = [name isKindOfClass:NSString.class] ? [SFAnimalNames() indexOfObject:name] : NSNotFound;
        if (i != NSNotFound && !_journalStamped[i]) [indexes addObject:@(i)];
    }
    if (indexes.count == 0 || !self.journalSlots) { then(); return; }
    BOOL rm = UIAccessibilityIsReduceMotionEnabled();
    CGFloat s = _cellSize;
    for (NSUInteger k = 0; k < indexes.count; k++) {
        NSInteger i = indexes[k].integerValue;
        NSString *name = SFAnimalNames()[i];
        CGRect from = [self.machine convertRect:self.machine.bounds toView:self.view];
        from = CGRectMake(CGRectGetMidX(from) - s / 2, CGRectGetMidY(from) - s / 2, s, s);
        for (NSDictionary *line in winners) {
            if (![line isKindOfClass:NSDictionary.class] || ![SFString(line[@"symbol"]) isEqualToString:name]) continue;
            NSArray *rows = [line[@"rows"] isKindOfClass:NSArray.class] ? line[@"rows"] : @[];
            if (rows.count == 0) continue;
            NSInteger row = SFInteger(rows[0]);
            if (row >= 0 && row < SF_ROWS) from = [self.reelViews[0] convertRect:CGRectMake(0, row * s, s, s) toView:self.view];
            break;
        }
        [self after:(rm ? 0.05 : 0.15 + k * 0.7) do:^{
            UIImageView *slotView = self.journalSlots[i];
            CGRect target = [slotView convertRect:slotView.bounds toView:self.view];
            UIImageView *copy = [[UIImageView alloc] initWithImage:[BRSafariArt imageForSymbol:SFAnimalSymbolAt(i) size:from.size]];
            copy.frame = from;
            copy.layer.shadowColor = UIColor.whiteColor.CGColor; copy.layer.shadowOpacity = 1; copy.layer.shadowRadius = 14; copy.layer.shadowOffset = CGSizeZero;
            [self.view addSubview:copy];
            // Camera flash over the animal.
            UIView *flash = [[UIView alloc] initWithFrame:CGRectInset(from, -6, -6)];
            flash.backgroundColor = UIColor.whiteColor; flash.layer.cornerRadius = 14; flash.alpha = 0.95; flash.userInteractionEnabled = NO;
            [self.view insertSubview:flash belowSubview:copy];
            [UIView animateWithDuration:0.4 animations:^{ flash.alpha = 0; } completion:^(BOOL f) { [flash removeFromSuperview]; }];
            [self.audio playShutterAtIndex:MIN(4, (NSInteger)k)];
            [UIView animateWithDuration:(rm ? 0.1 : 0.55) delay:(rm ? 0 : 0.12) options:UIViewAnimationOptionCurveEaseInOut animations:^{
                copy.frame = target;
            } completion:^(BOOL f) {
                [copy removeFromSuperview];
                if (self->_leaving) return;
                [self journalMarkAnimalAtIndex:i animated:!rm];
                [self.audio playJournalStamp];
                [self haptic:UIImpactFeedbackStyleMedium];
                self.journalStatusLabel.text = [NSString stringWithFormat:SFLoc(@"BRSlot.SF.Bonus.Photographed", @"%@ photographed!"), [BRSafariArt nameForSymbol:SFAnimalSymbolAt(i)]];
            }];
        }];
    }
    [self after:(rm ? 0.3 : 0.15 + indexes.count * 0.7 + 0.5) do:then];
}

- (void)journalShowWinSplash:(NSInteger)payout {
    if (!self.journalWinSplash) {
        UILabel *splash = [[UILabel alloc] initWithFrame:self.machine.bounds];
        splash.font = [UIFont systemFontOfSize:44 weight:UIFontWeightBlack];
        splash.textColor = SFGold(); splash.textAlignment = NSTextAlignmentCenter;
        splash.layer.shadowColor = UIColor.blackColor.CGColor; splash.layer.shadowOpacity = 0.65; splash.layer.shadowRadius = 9; splash.layer.shadowOffset = CGSizeMake(0, 3);
        splash.userInteractionEnabled = NO; splash.adjustsFontSizeToFitWidth = YES; splash.minimumScaleFactor = 0.6;
        [self.machine addSubview:splash];
        self.journalWinSplash = splash;
    }
    UILabel *splash = self.journalWinSplash;
    splash.frame = self.machine.bounds;
    splash.text = [NSString stringWithFormat:SFLoc(@"BRSlot.SF.Bonus.WinSplash", @"WIN +%ld"), (long)payout];
    [self.machine bringSubviewToFront:splash];
    splash.alpha = 0; splash.transform = CGAffineTransformMakeScale(0.6, 0.6);
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.55 initialSpringVelocity:0 options:0 animations:^{ splash.alpha = 1; splash.transform = CGAffineTransformIdentity; } completion:nil];
}

- (void)journalHideWinSplash {
    UILabel *splash = self.journalWinSplash;
    [UIView animateWithDuration:0.2 animations:^{ splash.alpha = 0; }];
}

- (void)journalSkipToFinishWithSpins:(NSArray *)spins completion:(dispatch_block_t)completion {
    NSDictionary *last = spins.lastObject;
    if ([last isKindOfClass:NSDictionary.class] && [self parseResult:last]) {
        for (int r = 0; r < SF_REELS; r++) for (int row = 0; row < SF_ROWS; row++) _board[r][row] = _grid[r][row];
        _stripsBuilt = NO;
        [self layoutReelsIfNeeded];
    }
    [self removeWildBlocksAnimated:NO];
    [self clearHighlights];
    NSDictionary *fs = self.freeSpinsBlock;
    for (id name in ([fs[@"journal"] isKindOfClass:NSArray.class] ? fs[@"journal"] : @[])) {
        NSUInteger i = [name isKindOfClass:NSString.class] ? [SFAnimalNames() indexOfObject:name] : NSNotFound;
        if (i != NSNotFound) [self journalMarkAnimalAtIndex:(NSInteger)i animated:NO];
    }
    [self journalSetMultiplier:SFInteger(fs[@"journal_multiplier"]) animated:NO];
    [self after:0.3 do:^{ [self journalFinishWithCompletion:completion]; }];
}

#pragma mark Journal finish

- (void)journalFinishWithCompletion:(dispatch_block_t)completion {
    [self journalHideWinSplash];
    NSDictionary *fs = self.freeSpinsBlock;
    self.journalStatusLabel.text = SFLoc(@"BRSlot.SF.Bonus.Done", @"📸 Safari complete!");
    [self journalSetMultiplier:SFInteger(fs[@"journal_multiplier"]) animated:NO];
    [self.audio playSunFanfare];
    BOOL rm = UIAccessibilityIsReduceMotionEnabled();
    if (!rm) [self startConfettiIn:self.journalPanel duration:1.6 intensity:1.0];
    [self after:(rm ? 0.6 : 1.4) do:^{ [self journalShowRecapWithCompletion:completion]; }];
}

- (void)journalShowRecapWithCompletion:(dispatch_block_t)completion {
    NSDictionary *res = self.result;
    NSDictionary *fs = self.freeSpinsBlock;
    NSInteger lineWins = SFInteger(fs[@"line_wins"]);
    NSInteger mult = MAX(1, SFInteger(fs[@"journal_multiplier"]));
    NSArray *journal = [fs[@"journal"] isKindOfClass:NSArray.class] ? fs[@"journal"] : @[];
    NSInteger bonus = SFInteger(fs[@"bonus_payout"]);
    NSInteger finalBalance = SFInteger(res[@"balance"]);
    NSInteger basePayout = SFInteger(res[@"payout"]) - bonus;
    BOOL rm = UIAccessibilityIsReduceMotionEnabled();

    UIView *panel = self.journalPanel;
    self.journalPanel = nil;
    [UIView animateWithDuration:0.35 animations:^{ panel.alpha = 0; } completion:^(BOOL f) { [panel removeFromSuperview]; }];

    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(24, 0, W - 48, 228)];
    card.center = CGPointMake(W / 2, H * 0.44);
    card.backgroundColor = [SFC(0x1B1208) colorWithAlphaComponent:0.98];
    card.layer.cornerRadius = 18; card.layer.borderWidth = 1.5; card.layer.borderColor = [SFGold() colorWithAlphaComponent:0.7].CGColor;
    card.layer.shadowColor = UIColor.blackColor.CGColor; card.layer.shadowOpacity = 0.5; card.layer.shadowRadius = 16; card.layer.shadowOffset = CGSizeMake(0, 8);
    CGFloat cw = card.bounds.size.width - 32;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 14, cw, 26)];
    title.text = SFLoc(@"BRSlot.SF.Bonus.Complete", @"📸 PHOTO SAFARI COMPLETE");
    title.font = [UIFont systemFontOfSize:19 weight:UIFontWeightHeavy]; title.textColor = SFGold(); title.textAlignment = NSTextAlignmentCenter;
    title.adjustsFontSizeToFitWidth = YES; title.minimumScaleFactor = 0.6;
    [card addSubview:title];
    UILabel *winsCaption = [[UILabel alloc] initWithFrame:CGRectMake(16, 46, cw, 18)];
    winsCaption.text = SFLoc(@"BRSlot.SF.Bonus.RecapWins", @"Free spins winnings");
    winsCaption.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold]; winsCaption.textColor = [UIColor colorWithWhite:1 alpha:0.6]; winsCaption.textAlignment = NSTextAlignmentCenter;
    [card addSubview:winsCaption];
    UILabel *winsValue = [[UILabel alloc] initWithFrame:CGRectMake(16, 66, cw, 44)];
    winsValue.font = [UIFont systemFontOfSize:36 weight:UIFontWeightBlack]; winsValue.textColor = UIColor.whiteColor; winsValue.textAlignment = NSTextAlignmentCenter;
    winsValue.adjustsFontSizeToFitWidth = YES; winsValue.minimumScaleFactor = 0.6; winsValue.text = @"0";
    [card addSubview:winsValue];
    UILabel *multLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 114, cw, 32)];
    multLabel.text = [NSString stringWithFormat:SFLoc(@"BRSlot.SF.Bonus.RecapMultiplier", @"Journal ×%ld · %ld of 5 animals"), (long)mult, (long)MIN(5, (NSInteger)journal.count)];
    multLabel.font = [UIFont systemFontOfSize:21 weight:UIFontWeightBlack]; multLabel.textColor = SFGold(); multLabel.textAlignment = NSTextAlignmentCenter;
    multLabel.adjustsFontSizeToFitWidth = YES; multLabel.minimumScaleFactor = 0.6;
    multLabel.alpha = 0; multLabel.transform = CGAffineTransformMakeScale(0.6, 0.6);
    [card addSubview:multLabel];
    CGFloat slot = 30, x0 = (card.bounds.size.width - (slot * 5 + 4 * 6)) / 2;
    for (int i = 0; i < 5; i++) {
        UIImageView *a = [[UIImageView alloc] initWithImage:[BRSafariArt imageForSymbol:SFAnimalSymbolAt(i) size:CGSizeMake(slot, slot)]];
        a.frame = CGRectMake(x0 + i * (slot + 6), 152, slot, slot);
        a.alpha = [journal containsObject:SFAnimalNames()[i]] ? 1 : 0.2;
        [card addSubview:a];
    }
    UILabel *totalCaption = [[UILabel alloc] initWithFrame:CGRectMake(16, 192, cw, 20)];
    totalCaption.text = bonus > 0 ? SFLoc(@"BRSlot.SF.Bonus.RecapTotal", @"Bonus total") : SFLoc(@"BRSlot.SF.Bonus.RecapNone", @"No line wins for the multiplier to multiply");
    totalCaption.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold]; totalCaption.textColor = [UIColor colorWithWhite:1 alpha:0.6]; totalCaption.textAlignment = NSTextAlignmentCenter;
    totalCaption.alpha = 0;
    [card addSubview:totalCaption];

    card.alpha = 0; card.transform = CGAffineTransformMakeScale(0.9, 0.9);
    [self.view addSubview:card];
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.6 initialSpringVelocity:0 options:0 animations:^{ card.alpha = 1; card.transform = CGAffineTransformIdentity; } completion:nil];

    // Stage one: the winnings on their own, no multiplier yet.
    [self countLabel:winsValue from:0 to:lineWins duration:(rm ? 0.3 : 1.4) formatter:^NSString *(NSInteger v) { return SFNum(v); }];
    [self after:(rm ? 0.6 : 1.5) do:^{
        if (bonus <= 0) {
            totalCaption.alpha = 1;
            [self after:1.6 do:^{ [self journalDismissRecap:card basePayout:basePayout bonus:bonus finalBalance:finalBalance completion:completion]; }];
            return;
        }
        // Stage two: the journal multiplier arrives.
        [UIView animateWithDuration:0.4 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:0 options:0 animations:^{ multLabel.alpha = 1; multLabel.transform = CGAffineTransformIdentity; } completion:nil];
        [self.audio playSunFanfare];
        [self haptic:UIImpactFeedbackStyleMedium];
        totalCaption.alpha = 1;
        // Stage three: the winnings count up into the multiplied total.
        [self after:0.8 do:^{
            winsValue.textColor = SFGold();
            [self countLabel:winsValue from:lineWins to:bonus duration:(rm ? 0.4 : 3.0) formatter:^NSString *(NSInteger v) { return SFNum(v); }];
            [self.audio playWinForPayoutRatio:(double)bonus / (double)MAX(1, self->_spinWager)];
            if (!rm) [self startConfettiIn:card duration:1.4 intensity:0.9];
            [self after:(rm ? 0.8 : 3.6) do:^{ [self journalDismissRecap:card basePayout:basePayout bonus:bonus finalBalance:finalBalance completion:completion]; }];
        }];
    }];
}

- (void)journalDismissRecap:(UIView *)card basePayout:(NSInteger)basePayout bonus:(NSInteger)bonus finalBalance:(NSInteger)finalBalance completion:(dispatch_block_t)completion {
    NSDictionary *res = self.result;
    [UIView animateWithDuration:0.35 animations:^{ card.alpha = 0; card.transform = CGAffineTransformMakeScale(0.92, 0.92); } completion:^(BOOL f) { [card removeFromSuperview]; }];
    if (bonus > 0) {
        NSDictionary *fs = self.freeSpinsBlock;
        [self setMessage:[NSString stringWithFormat:SFLoc(@"BRSlot.SF.Bonus.Result", @"📸 Safari bonus · %ld × %ld = %ld coins!"), (long)SFInteger(fs[@"line_wins"]), (long)MAX(1, SFInteger(fs[@"journal_multiplier"])), (long)bonus] highlight:YES];
        [self countLabel:self.winLabel from:basePayout to:SFInteger(res[@"payout"]) duration:0.8 formatter:^NSString *(NSInteger v) { return SFNum(v); }];
        NSInteger from = _balance;
        _balance = finalBalance;
        _balanceChecked = YES;
        [self countLabel:self.balanceLabel from:from to:finalBalance duration:0.8 formatter:^NSString *(NSInteger v) {
            return [NSString stringWithFormat:SFLoc(@"BRSlot.Balance.Value", @"🪙 %@"), EZCommaBalance(v)];
        }];
        [self pulseWin];
    } else {
        [self setMessage:SFLoc(@"BRSlot.SF.Bonus.NoBonus", @"📸 Safari finished — no line wins to multiply.") highlight:NO];
        _balance = finalBalance;
        _balanceChecked = YES;
        [self refreshLabels];
    }
    [self after:0.9 do:^{
        if (bonus > 0 && [BRSlotCelebration celebrateBigWinInView:self.view payout:bonus totalBet:MAX(1, self->_spinWager)]) {
            [self.audio playSunFanfare];
            [self.winGIF captureCelebration];
            [self after:2.4 do:completion];
        } else {
            completion();
        }
    }];
}


- (BRWinGIFRecorder *)winGIF {
    if (!_winGIF) _winGIF = [[BRWinGIFRecorder alloc] initWithHostViewController:self fileBaseName:@"safari-big-win"];
    return _winGIF;
}

#pragma mark Sun wilds

/// Contiguous runs of wild reels, as {first, count} pairs.
- (NSArray<NSArray<NSNumber *> *> *)wildGroups {
    NSMutableArray *groups = [NSMutableArray array];
    int r = 0;
    while (r < SF_REELS) {
        if (!_wildReel[r]) { r++; continue; }
        int start = r;
        while (r < SF_REELS && _wildReel[r]) r++;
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
    BOOL jackpot = SFBool(self.result[@"is_jackpot"]);
    [self setMessage:SFLoc(@"BRSlot.SF.WildsIncoming", @"☀️ THE SUN IS RISING!") highlight:YES];
    NSTimeInterval at = 0.15;
    for (NSUInteger g = 0; g < groups.count; g++) {
        NSInteger start = groups[g][0].integerValue, count = groups[g][1].integerValue;
        BOOL last = (g == groups.count - 1);
        [self after:at do:^{
            if (winGen != self->_winGen) return;
            CGRect target = [self blockFrameForGroupStart:start count:count];
            UIImageView *block = [[UIImageView alloc] initWithImage:[BRSafariArt sunBlockWithReels:count size:target.size]];
            block.contentMode = UIViewContentModeScaleToFill;
            block.userInteractionEnabled = NO;
            block.layer.shadowColor = SFC(0xFFFFFF).CGColor;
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
                if (winGen != self->_winGen) return;
                [self haptic:UIImpactFeedbackStyleHeavy];
                UIView *ring = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 40, 40)];
                ring.center = CGPointMake(CGRectGetMidX(target), CGRectGetMaxY(target) - 10);
                ring.layer.cornerRadius = 20; ring.layer.borderWidth = 3;
                ring.layer.borderColor = SFGold().CGColor;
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
                if (self->_epoch != epoch || winGen != self->_winGen) return;
                [self.audio playSunFanfare];
                if (jackpot) {
                    CABasicAnimation *shake = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
                    shake.fromValue = @-5; shake.toValue = @5; shake.duration = 0.05; shake.autoreverses = YES; shake.repeatCount = 40;
                    [self.machine.layer addAnimation:shake forKey:@"nrShake"];
                }
            }];
            [self after:at + 0.95 do:^{ if (winGen == self->_winGen) completion(); }];
        }
    }
}

- (void)relayoutWildBlocks {
    for (UIImageView *block in self.wildBlocks) {
        NSInteger start = block.tag >> 8, count = block.tag & 0xFF;
        if (start < 0 || count < 1 || start + count > SF_REELS) continue;
        block.frame = [self blockFrameForGroupStart:start count:count];
    }
}

- (void)removeWildBlocksAnimated:(BOOL)animated {
    for (int r = 0; r < SF_REELS; r++) _wildCovered[r] = NO;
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

#pragma mark Film roll meter

- (CGFloat)carMinX { return 6; }
- (CGFloat)carMaxX {
    CGFloat w = self.trackView.bounds.size.width;
    return MAX([self carMinX], w * 0.945 - kSFCarW * 0.9);       // nose reaches the chequered strip
}
- (CGFloat)carXForFilm:(NSInteger)n {
    if (_meterSize <= 0) return [self carMinX];
    CGFloat p = MAX(0, MIN(1.0, (CGFloat)n / _meterSize));
    return [self carMinX] + ([self carMaxX] - [self carMinX]) * p;
}

- (void)updateMeterAnimated:(BOOL)animated {
    CGFloat w = self.trackView.bounds.size.width, h = self.trackView.bounds.size.height;
    if (w < 1) return;
    if (!self.trackView.image || fabs(self.trackView.image.size.width - w) > 1) {
        self.trackView.image = [BRSafariArt filmTrackWithSize:CGSizeMake(w, h)];
    }
    if (_meterBusy) return;                       // the finish-line sequence owns the car
    [NSUserDefaults.standardUserDefaults setInteger:_meterFilm forKey:kSFMeterKey];
    CGFloat x = [self carXForFilm:_meterFilm];
    CGRect carFrame = CGRectMake(x, (h - kSFCarH) / 2, kSFCarW, kSFCarH);
    CGRect fillFrame = CGRectMake(0, (h - 18) / 2, x + kSFCarW * 0.5, 18);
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
    BOOL near = _meterSize > 0 && (CGFloat)_meterFilm / _meterSize >= 0.85;
    if (near && ![self.trackView.layer animationForKey:@"nrNear"]) {
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"borderColor"];
        pulse.fromValue = (id)[SFGold() colorWithAlphaComponent:.65].CGColor;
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
    if (SFInteger(res[@"meter_size"]) > 0) _meterSize = SFInteger(res[@"meter_size"]);
    BOOL hasMeter = res[@"meter_film"] != nil;
    BOOL filled = SFBool(res[@"meter_filled"]);
    NSInteger payout = SFInteger(res[@"meter_payout"]);
    NSInteger after = MAX(0, MIN(_meterSize, SFInteger(res[@"meter_film"])));
    NSInteger finalBalance = SFInteger(res[@"balance"]) - SFInteger(res[@"bonus_payout"]);   // the safari bonus lands later, at the end of the bonus
    if (!hasMeter || _cameraTotal <= 0) {
        if (hasMeter) { _meterFilm = after; [self updateMeterAnimated:YES]; }
        completion();
        return;
    }
    NSMutableArray<NSValue *> *starts = [NSMutableArray array];
    CGFloat s = _cellSize;
    for (int r = 0; r < SF_REELS; r++) for (int row = 0; row < SF_ROWS; row++) {
        if (_grid[r][row] != SFSymbolCamera) continue;
        CGRect cell = [self.reelViews[r] convertRect:CGRectMake(0, row * s, s, s) toView:self.view];
        [starts addObject:[NSValue valueWithCGRect:CGRectInset(cell, s * 0.05, s * 0.05)]];
    }
    NSInteger count = starts.count;
    NSInteger before = _meterFilm;
    __block NSInteger arrived = 0;
    NSUInteger epoch = _epoch;
    for (NSInteger k = 0; k < count; k++) {
        CGRect start = starts[k].CGRectValue;
        NSTimeInterval delay = k * 0.15;
        [self after:delay do:^{
            if (self->_leaving || self->_epoch != epoch) return;
            UIImageView *can = [[UIImageView alloc] initWithImage:[BRSafariArt imageForSymbol:SFSymbolCamera size:start.size]];
            can.frame = start;
            can.layer.shadowColor = SFC(0xFFE08A).CGColor;
            can.layer.shadowOpacity = 1; can.layer.shadowRadius = 12; can.layer.shadowOffset = CGSizeZero;
            [self.view addSubview:can];
            [self.audio playFilmWhooshAtIndex:k];

            NSInteger expected = MIN(self->_meterSize, before + k + 1);
            CGPoint target = [self.trackView convertPoint:CGPointMake([self carXForFilm:expected] + kSFCarW * 0.5, self.trackView.bounds.size.height / 2) toView:self.view];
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
                    spark.backgroundColor = (t % 2) ? SFC(0xFFF0B0) : SFC(0xFFD86B);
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
                self->_meterFilm = expected;
                [self updateMeterAnimated:YES];
                [self bumpMeter];
                [self haptic:UIImpactFeedbackStyleLight];
                arrived++;
                if (arrived == count) {
                    [self after:0.25 do:^{
                        if (self->_leaving || self->_epoch != epoch) return;
                        if (filled) {
                            self->_meterFilm = self->_meterSize;
                            [self updateMeterAnimated:YES];
                            [self launchCarWithPayout:payout newBalance:finalBalance remainder:after completion:completion];
                        } else {
                            self->_meterFilm = after;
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
    self.bannerLabel.text = SFLoc(@"BRSlot.SF.MeterFull", @"FILM ROLL FULL!");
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
            self.meterCar.frame = CGRectMake(trackW + 10, self.meterCar.frame.origin.y, kSFCarW, kSFCarH);
            self.meterFill.frame = CGRectMake(0, self.meterFill.frame.origin.y, trackW + 10 + kSFCarW, 18);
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
                ring.layer.borderColor = (i == 1 ? SFC(0xFFE08A) : SFC(0xFFE48F)).CGColor;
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
            UIImage *canImage = [BRSafariArt imageForSymbol:SFSymbolCamera size:CGSizeMake(34, 34)];
            for (NSNumber *kind in @[@0, @1, @2, @3]) {
                CAEmitterCell *cell = [CAEmitterCell emitterCell];
                cell.contents = (id)(kind.intValue == 3 ? canImage : SFParticleImage(kind.intValue)).CGImage;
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
            card.backgroundColor = [SFC(0x1B1208) colorWithAlphaComponent:.94];
            card.layer.cornerRadius = 26; card.layer.borderWidth = 3; card.layer.borderColor = SFGold().CGColor;
            card.layer.shadowColor = SFC(0xFFB347).CGColor; card.layer.shadowOpacity = 1; card.layer.shadowRadius = 24; card.layer.shadowOffset = CGSizeZero;
            card.userInteractionEnabled = NO;
            UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(8, 12, card.bounds.size.width - 16, 34)];
            title.text = SFLoc(@"BRSlot.SF.MeterBoom", @"ROLL COMPLETE!");
            title.font = SFItalic(28, UIFontWeightBlack);
            title.textColor = SFC(0xFFFFFF); title.textAlignment = NSTextAlignmentCenter;
            title.adjustsFontSizeToFitWidth = YES; title.minimumScaleFactor = .6;
            UILabel *prize = [[UILabel alloc] initWithFrame:CGRectMake(8, 52, card.bounds.size.width - 16, 56)];
            prize.font = [UIFont monospacedDigitSystemFontOfSize:44 weight:UIFontWeightBlack];
            prize.textColor = SFC(0xFFE48F); prize.textAlignment = NSTextAlignmentCenter;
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
                [self countLabel:prize from:0 to:payout duration:1.4 formatter:^NSString *(NSInteger v) { return [NSString stringWithFormat:@"+%@", SFNum(v)]; }];
                NSInteger fromBalance = self->_balance;
                [self countLabel:self.balanceLabel from:fromBalance to:newBalance duration:1.4 formatter:^NSString *(NSInteger v) {
                    return [NSString stringWithFormat:SFLoc(@"BRSlot.Balance.Value", @"🪙 %@"), EZCommaBalance(v)];
                }];
                self->_balance = newBalance;
                self->_balanceChecked = YES;
            }];
            [self setMessage:[NSString stringWithFormat:SFLoc(@"BRSlot.SF.MeterWon", @"Film roll bonus: %ld coins!"), (long)payout] highlight:YES];

            // 3. Reset: the card leaves and a fresh car rolls onto the start line.
            [self after:3.6 do:^{
                [UIView animateWithDuration:0.35 animations:^{ card.alpha = 0; card.transform = CGAffineTransformMakeScale(1.15, 1.15); } completion:^(BOOL f) { [card removeFromSuperview]; }];
                [self.meterCar.layer removeAnimationForKey:@"nrCarShake"];
                self.trackView.layer.borderColor = [SFGold() colorWithAlphaComponent:.65].CGColor;
                self->_meterFilm = remainder;
                self->_meterBusy = NO;
                CGFloat startX = -kSFCarW - 8;
                self.meterCar.frame = CGRectMake(startX, self.meterCar.frame.origin.y, kSFCarW, kSFCarH);
                self.meterFill.frame = CGRectMake(0, self.meterFill.frame.origin.y, 0, 18);
                [self updateMeterAnimated:YES];
                [self after:1.0 do:completion];
            }];
        }];
    }];
}

#pragma mark Wins and highlights

static NSArray<UIColor *> *SFLineColors(void) {
    return @[SFC(0xFFD60A), SFC(0x30D158), SFC(0x64D2FF), SFC(0xFF453A), SFC(0xBF5AF2), SFC(0xFF9F0A), SFC(0x5E5CE6), SFC(0xFF375F), SFC(0xA7F432)];
}

- (void)clearHighlights {
    for (NSInteger r = 0; r < SF_REELS; r++) {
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
    NSInteger payout = SFInteger(res[@"payout"]) - SFInteger(res[@"bonus_payout"]);   // the safari bonus lands at the end of the free spins
    NSInteger balance = SFInteger(res[@"balance"]) - SFInteger(res[@"meter_payout"]) - SFInteger(res[@"bonus_payout"]);   // meter prize lands with the finish-line burst
    NSInteger bet = SFInteger(res[@"bet_per_line"]) ?: 1;
    NSInteger lines = SFInteger(res[@"lines"]) ?: 1;
    NSInteger fromBalance = _balance;
    _balance = balance;
    _balanceChecked = YES;
    NSArray *winners = [res[@"winning_lines"] isKindOfClass:NSArray.class] ? res[@"winning_lines"] : @[];
    if (payout <= 0) {
        [self refreshLabels];
        if ([self hasFreeSpins]) {
            [self setMessage:SFLoc(@"BRSlot.SF.Race.Starting", @"📸 Photo Safari!") highlight:YES];
        } else {
            [self setMessage:[NSString stringWithFormat:SFLoc(@"BRSlot.SF.NoWin", @"No win · −%ld coins"), (long)_spinWager] highlight:NO];
        }
        [self after:0.2 do:^{ if (winGen == self->_winGen) completion(); }];
        return;
    }
    BOOL celebrated = NO;
    if (SFBool(res[@"is_jackpot"])) {
        [BRSlotCelebration celebrateJackpotInView:self.view payout:payout totalBet:MAX(1, lines * bet)];
        [self.audio playJackpotCelebration];
        [self.winGIF captureCelebration];
        celebrated = YES;
    } else if ([BRSlotCelebration celebrateBigWinInView:self.view payout:payout totalBet:MAX(1, lines * bet)]) {
        [self.audio playSunFanfare];
        [self.winGIF captureCelebration];
        celebrated = YES;
    }
    [self.audio playWinForPayoutRatio:(double)payout / (double)MAX(1, lines * bet)];
    [BRSlotChrome presentWinCountUpInView:self.view overView:self.machine title:NSLocalizedString(@"BRSlot.Win.Winner", nil) amount:payout];
    [self countLabel:self.winLabel from:0 to:payout duration:0.55 formatter:^NSString *(NSInteger v) { return SFNum(v); }];
    [self pulseWin];
    [self countLabel:self.balanceLabel from:fromBalance to:balance duration:0.55 formatter:^NSString *(NSInteger v) {
        return [NSString stringWithFormat:SFLoc(@"BRSlot.Balance.Value", @"🪙 %@"), EZCommaBalance(v)];
    }];
    [self setMessage:[NSString stringWithFormat:SFLoc(@"BRSlot.SF.WonCoins", @"Won %ld coins!"), (long)payout] highlight:YES];

    NSArray<UIColor *> *palette = SFLineColors();
    NSTimeInterval per = 0.7;
    BOOL oneByOne = winners.count <= 3;
    for (NSUInteger i = 0; i < winners.count; i++) {
        NSDictionary *line = winners[i];
        if (![line isKindOfClass:NSDictionary.class]) continue;
        NSArray *rows = [line[@"rows"] isKindOfClass:NSArray.class] ? line[@"rows"] : @[];
        NSInteger matches = MIN(5, MAX(0, SFInteger(line[@"matches"])));
        NSInteger lineIndex = MAX(0, SFInteger(line[@"index"]));
        UIColor *color = palette[lineIndex % (NSInteger)palette.count];
        NSInteger symbolIndex = [BRSafariArt symbolForServerName:SFString(line[@"symbol"]) ?: @""];
        NSString *detail = [NSString stringWithFormat:SFLoc(@"BRSlot.SF.WinLine", @"Line %ld · %ld× %@ · +%@"),
                            (long)(lineIndex + 1), (long)matches,
                            symbolIndex >= 0 ? [BRSafariArt nameForSymbol:(SFSymbol)symbolIndex] : @"",
                            SFNum(SFInteger(line[@"coins"]))];
        NSString *animal = [self animalForLine:line];
        void (^show)(void) = ^{
            if (winGen != self->_winGen) return;
            if (oneByOne) { [self clearHighlights]; if (animal) [self.audio playAnimalCall:animal]; }
            for (NSInteger col = 0; col < matches && col < (NSInteger)rows.count; col++) {
                NSInteger row = SFInteger(rows[col]);
                if (row >= 0 && row < SF_ROWS) [self lightCellAtReel:col row:row color:color pulse:oneByOne];
            }
            if (oneByOne) [self setMessage:detail highlight:YES];
        };
        if (oneByOne) [self after:i * per do:show]; else show();
    }
    if (!oneByOne) [self playAnimalCallsForLines:winners];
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

#pragma mark Camera effects

- (void)pulseCameraAtReel:(NSInteger)reel row:(NSInteger)row {
    CGFloat s = _cellSize;
    UIView *reelView = self.reelViews[reel];
    CGRect slot = [reelView convertRect:CGRectMake(0, row * s, s, s) toView:self.machine];
    CGRect frame = CGRectInset(slot, s * 0.05, s * 0.05);
    UIImageView *copy = [[UIImageView alloc] initWithImage:[BRSafariArt imageForSymbol:SFSymbolCamera size:frame.size]];
    copy.frame = frame;
    copy.layer.shadowColor = SFC(0xFFE08A).CGColor;
    copy.layer.shadowOpacity = 1; copy.layer.shadowRadius = 14; copy.layer.shadowOffset = CGSizeZero;
    UIView *ring = [[UIView alloc] initWithFrame:CGRectMake(0, 0, slot.size.width, slot.size.width)];
    ring.center = CGPointMake(CGRectGetMidX(slot), CGRectGetMidY(slot));
    ring.layer.cornerRadius = slot.size.width / 2;
    ring.layer.borderWidth = 3;
    ring.layer.borderColor = SFC(0xFFE08A).CGColor;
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
        cell.contents = (id)SFParticleImage(kind.intValue).CGImage;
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

@end
