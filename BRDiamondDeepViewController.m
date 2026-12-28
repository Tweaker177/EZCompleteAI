#import "BRDiamondDeepViewController.h"
#import "BRGameArtStore.h"
#import "helpers.h"
#import "EZAuthManager.h"
#import "EZRewardsManager.h"
#import "EZEntitlementManager.h"
#import "EZSupabaseConfig.h"
#import "EZAppErrorReporter.h"
#import "EZCoinStoreViewController.h"
#import "BRSlotChatBar.h"
#import "BRWinGIFRecorder.h"
#import <AVFoundation/AVFoundation.h>

// Client half of ez-diamond-spin. The server owns the reels, the lines and
// every coin; this screen only renders what it is told. Symbol art ships as
// base64 JPEG text in Resources/PickerArt, with drawn symbols as fallback. Sounds look
// for dm_<name> first and fall back to the Plunder Bay pb_<name> files.

#define DMString(key, def) NSLocalizedStringWithDefaultValue(key, nil, NSBundle.mainBundle, def, nil)
static NSString *const kDMBetKey = @"BRDiamondDeepBetIndex";
static const NSInteger kDMReels = 7;
static const NSInteger kDMFloodCount = 18;          // winning indexes for one symbol, wilds included
static const NSTimeInterval kDMFloodDuration = 2.2; // grow, spin, flash, then fade to the paylines
static const NSTimeInterval kDMFloodFadeStart = 1.65;
static const NSInteger kDMHeights[7] = {2, 3, 5, 5, 5, 3, 2};

static NSArray<NSString *> *DMSymbols(void) {
    return @[@"diamond", @"ruby", @"emerald", @"sapphire", @"gold", @"minecart", @"lantern", @"pickaxe", @"wild", @"scatter"];
}
static NSArray<NSNumber *> *DMBets(void) { return @[@10, @20, @50, @100, @200, @500, @1000]; }
static NSInteger DMInteger(id v) { return [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 0; }
static BOOL DMBool(id v) { return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : NO; }
static UIColor *DMRGB(CGFloat r, CGFloat g, CGFloat b) { return [UIColor colorWithRed:r green:g blue:b alpha:1]; }
static UIColor *DMGold(void) { return DMRGB(1, .80, .25); }
static UIColor *DMIce(void) { return DMRGB(.45, .90, 1); }
static void DMAfter(NSTimeInterval s, dispatch_block_t block) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(s * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}
static NSString *DMComma(NSInteger v) {
    return [NSNumberFormatter localizedStringFromNumber:@(v) numberStyle:NSNumberFormatterDecimalStyle];
}

@interface BRDiamondDeepViewController ()
@property (nonatomic, strong) NSArray<NSArray<UIImageView *> *> *reels;
@property (nonatomic, strong) UIView *machineView;
@property (nonatomic, strong) CAShapeLayer *frameLayer;
@property (nonatomic, strong) UIImageView *backdropView;
@property (nonatomic, strong) CAGradientLayer *backdropLayer;
@property (nonatomic, strong) UILabel *titleLabel, *balanceLabel, *bonusLabel, *messageLabel;
@property (nonatomic, strong) UIButton *backButton, *betButton, *oddsButton, *maxButton, *spinButton;
@property (nonatomic, strong) UIView *winOverlay;
@property (nonatomic, strong) UIView *floodView;
@property (nonatomic, strong) NSArray *floodLines;
@property (nonatomic) NSUInteger floodCelebration;
@property (nonatomic) BOOL floodLinesStarted;
@property (nonatomic, strong) BRSlotChatBar *chatBar;
@property (nonatomic, strong) BRWinGIFRecorder *winGIF;
@property (nonatomic, strong) NSMutableDictionary<NSString *, AVAudioPlayer *> *players;
@property (nonatomic, strong) NSArray<NSArray<NSString *> *> *preSpinBoard;
@property (nonatomic, strong) NSDictionary *pendingResult;
@property (nonatomic) NSInteger betIndex, freeSpins, bonusTotal, knownBalance, autoRemaining, scatterStep;
@property (nonatomic) BOOL spinning, slamRequested, settled, balanceChecked, autoActive, holdConsumed, showingBigWin;
@property (nonatomic) NSUInteger animationID, celebrationID, scheduleToken;
@end

@implementation BRDiamondDeepViewController

#pragma mark - Symbol art

+ (UIImage *)bundledArtNamed:(NSString *)name {
    return [BRGameArtStore imageNamed:name];
}

+ (UIImage *)imageForSymbol:(NSString *)symbol {
    static NSMutableDictionary<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    if (cache[symbol]) return cache[symbol];
    UIImage *image = [self bundledArtNamed:[@"diamond-" stringByAppendingString:symbol]]
        ?: [UIImage imageNamed:[@"mine_" stringByAppendingString:symbol]];
    if (image) {
        cache[symbol] = image;
        return image;
    }
    // Art still downloading on first play: drawn fallback for now,
    // deliberately not cached so the real tile replaces it once the
    // download lands and the grid redraws.
    return [self drawSymbol:symbol];
}

+ (UIImage *)drawSymbol:(NSString *)symbol {
    NSDictionary<NSString *, UIColor *> *gems = @{ @"diamond": DMRGB(.62, .93, 1), @"ruby": DMRGB(.93, .12, .27),
        @"emerald": DMRGB(.05, .78, .42), @"sapphire": DMRGB(.16, .36, .95), @"gold": DMRGB(1, .72, .10) };
    NSDictionary<NSString *, NSString *> *emoji = @{ @"minecart": @"🛒", @"lantern": @"🏮", @"pickaxe": @"⛏️", @"wild": @"🧨", @"scatter": @"🕳️" };
    CGSize size = CGSizeMake(120, 120);
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        UIColor *fill = [symbol isEqualToString:@"wild"] ? DMRGB(.45, .08, .05) : [symbol isEqualToString:@"scatter"] ? DMRGB(.28, .10, .45) : DMRGB(.10, .09, .13);
        [fill setFill];
        [[UIBezierPath bezierPathWithRect:CGRectMake(0, 0, 120, 120)] fill];
        UIColor *gem = gems[symbol];
        if (gem) {
            CGFloat h, s, b, a;
            [gem getHue:&h saturation:&s brightness:&b alpha:&a];
            CGPoint outer[6] = {{36, 18}, {84, 18}, {110, 48}, {60, 108}, {10, 48}, {36, 18}};
            CGPoint mid[4] = {{10, 48}, {42, 48}, {78, 48}, {110, 48}};
            CGPoint tip = {60, 108};
            void (^facet)(CGPoint, CGPoint, CGPoint, CGFloat) = ^(CGPoint p, CGPoint q, CGPoint r, CGFloat light) {
                UIBezierPath *path = [UIBezierPath bezierPath];
                [path moveToPoint:p]; [path addLineToPoint:q]; [path addLineToPoint:r]; [path closePath];
                [[UIColor colorWithHue:h saturation:MAX(0, s - MAX(0, light)) brightness:MIN(1, b + light * .5) alpha:1] setFill];
                [path fill];
            };
            CGContextSetShadowWithColor(c, CGSizeZero, 14, gem.CGColor);
            facet(outer[0], outer[1], mid[1], .25);
            CGContextSetShadowWithColor(c, CGSizeZero, 0, NULL);
            facet(outer[1], mid[2], mid[1], .45);
            facet(outer[1], outer[2], mid[2], .05);
            facet(mid[2], outer[2], mid[3], -.15);
            facet(outer[0], mid[1], mid[0], -.05);
            facet(mid[0], mid[1], tip, -.20);
            facet(mid[1], mid[2], tip, .15);
            facet(mid[2], mid[3], tip, -.45);
            [UIColor.whiteColor setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(42, 25, 10, 6)] fill];
        } else {
            NSString *glyph = emoji[symbol] ?: @"?";
            NSDictionary *attrs = @{ NSFontAttributeName: [UIFont systemFontOfSize:70], NSForegroundColorAttributeName: UIColor.whiteColor };
            CGSize g = [glyph sizeWithAttributes:attrs];
            BOOL labelled = [symbol isEqualToString:@"wild"] || [symbol isEqualToString:@"scatter"];
            [glyph drawAtPoint:CGPointMake((120 - g.width) / 2, (120 - g.height) / 2 - (labelled ? 10 : 0)) withAttributes:attrs];
            if (labelled) {
                NSString *word = [symbol isEqualToString:@"wild"] ? @"WILD" : @"BONUS";
                NSDictionary *wa = @{ NSFontAttributeName: [UIFont systemFontOfSize:24 weight:UIFontWeightBlack], NSForegroundColorAttributeName: DMGold() };
                [word drawAtPoint:CGPointMake((120 - [word sizeWithAttributes:wa].width) / 2, 88) withAttributes:wa];
            }
        }
    }];
}

- (void)setSymbol:(NSString *)symbol onTile:(UIImageView *)tile {
    tile.accessibilityIdentifier = symbol;
    tile.accessibilityLabel = symbol;
    tile.image = [BRDiamondDeepViewController imageForSymbol:symbol];
}

#pragma mark - Lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];
    [EZRewardsManager.shared attachBoostIndicatorToView:self.view];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(appWillResign) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(soundSettingChanged) name:BRSlotSoundSettingChangedNotification object:nil];
    NSNumber *saved = [NSUserDefaults.standardUserDefaults objectForKey:kDMBetKey];
    self.betIndex = [saved isKindOfClass:NSNumber.class] ? MAX(0, MIN((NSInteger)DMBets().count - 1, saved.integerValue)) : 1;
    [self buildUI];
    [self setupAudio];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:YES animated:animated];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self refreshState];
    if (!self.chatBar) {
        self.chatBar = [[BRSlotChatBar alloc] initWithRoomID:@"diamond-deep"];
        self.chatBar.hostViewController = self;
        [self.chatBar attachToView:self.view];
    }
    [self.chatBar start];
    if (self.freeSpins > 0) [self playSound:@"bonus_song" loop:YES volume:.32];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.navigationController setNavigationBarHidden:NO animated:animated];
    self.scheduleToken++;
    [self stopAutoSpin];
    [self stopAllSounds];
    [self.floodView removeFromSuperview];
    self.floodView = nil;
    self.floodLinesStarted = YES;
    if (self.isMovingFromParentViewController || self.isBeingDismissed || self.navigationController.isBeingDismissed) {
        [_winGIF reset];
        [self.chatBar stop];
    }
}

// Nobody should keep wagering while not looking at the machine.
- (void)appWillResign {
    self.scheduleToken++;
    [self stopAutoSpin];
    [self stopAllSounds];
}
- (void)appDidBecomeActive {
    if (!self.view.window || self.freeSpins == 0) return;
    [self playSound:@"bonus_song" loop:YES volume:.32];
    [self scheduleNextSpin];
}

#pragma mark - UI

- (UIButton *)button:(NSString *)title color:(UIColor *)color action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = .5;
    b.backgroundColor = color;
    b.layer.cornerRadius = 13;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [BRSlotChrome applyToButton:b baseColor:color];
    [self.view addSubview:b];
    return b;
}

- (UILabel *)label:(NSString *)text size:(CGFloat)size color:(UIColor *)color {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = [UIFont systemFontOfSize:size weight:UIFontWeightBlack];
    l.textColor = color;
    l.textAlignment = NSTextAlignmentCenter;
    l.numberOfLines = 2;
    l.adjustsFontSizeToFitWidth = YES;
    l.minimumScaleFactor = .55;
    [self.view addSubview:l];
    return l;
}

- (void)buildUI {
    self.view.backgroundColor = UIColor.blackColor;
    self.backdropView = [[UIImageView alloc] initWithImage:[BRDiamondDeepViewController bundledArtNamed:@"diamond-backdrop"]];
    self.backdropView.contentMode = UIViewContentModeScaleAspectFill;
    self.backdropView.clipsToBounds = YES;
    [self.view addSubview:self.backdropView];
    self.backdropLayer = [CAGradientLayer layer];
    self.backdropLayer.colors = @[(id)[UIColor colorWithRed:.01 green:.02 blue:.06 alpha:.58].CGColor,
                                  (id)[UIColor colorWithRed:.02 green:.05 blue:.12 alpha:.42].CGColor,
                                  (id)[UIColor colorWithRed:.05 green:.03 blue:.01 alpha:.68].CGColor];
    [self.view.layer insertSublayer:self.backdropLayer above:self.backdropView.layer];

    self.titleLabel = [self label:DMString(@"BRSlot.Diamond.Heading", @"💎 Diamond Deep") size:30 color:DMIce()];
    self.balanceLabel = [self label:NSLocalizedString(@"BRSlot.Balance.Loading", nil) size:16 color:UIColor.whiteColor];
    self.bonusLabel = [self label:@"" size:12 color:DMGold()];
    self.messageLabel = [self label:DMString(@"BRSlot.Diamond.Description", @"30 lines pay from the left AND the right") size:14 color:[UIColor colorWithWhite:.85 alpha:1]];

    self.machineView = [UIView new];
    [self.view addSubview:self.machineView];
    self.frameLayer = [CAShapeLayer layer];
    self.frameLayer.fillColor = [UIColor colorWithWhite:0 alpha:.65].CGColor;
    self.frameLayer.strokeColor = DMIce().CGColor;
    self.frameLayer.lineWidth = 3;
    self.frameLayer.lineJoin = kCALineJoinRound;
    self.frameLayer.shadowColor = DMIce().CGColor;
    self.frameLayer.shadowOpacity = .7;
    self.frameLayer.shadowRadius = 10;
    self.frameLayer.shadowOffset = CGSizeZero;
    [self.machineView.layer addSublayer:self.frameLayer];

    NSMutableArray *reels = [NSMutableArray array];
    for (NSInteger col = 0; col < kDMReels; col++) {
        NSMutableArray *tiles = [NSMutableArray array];
        for (NSInteger row = 0; row < kDMHeights[col]; row++) {
            UIImageView *tile = [UIImageView new];
            tile.clipsToBounds = YES;
            tile.layer.cornerRadius = 6;
            tile.isAccessibilityElement = YES;
            [self setSymbol:DMSymbols()[(col * 3 + row) % 8] onTile:tile];
            [self.machineView addSubview:tile];
            [tiles addObject:tile];
        }
        [reels addObject:tiles];
    }
    self.reels = reels;

    self.backButton = [self button:NSLocalizedString(@"BRSlot.Navigation.Back", nil) color:[UIColor colorWithWhite:0 alpha:.6] action:@selector(backTapped)];
    self.betButton = [self button:@"" color:DMRGB(.08, .34, .52) action:@selector(cycleBet)];
    self.oddsButton = [self button:NSLocalizedString(@"BRSlot.Navigation.Odds", nil) color:DMRGB(.25, .18, .35) action:@selector(showOdds)];
    self.maxButton = [self button:[NSString stringWithFormat:DMString(@"BRSlot.Diamond.MaxBet", @"Max bet %@"), DMComma(DMBets().lastObject.integerValue)] color:DMRGB(.45, .28, .08) action:@selector(maxBet)];
    self.spinButton = [self button:NSLocalizedString(@"BRSlot.Control.Spin", nil) color:DMRGB(.05, .45, .70) action:@selector(spinTapped)];
    self.spinButton.titleLabel.font = [UIFont systemFontOfSize:21 weight:UIFontWeightBlack];
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(spinHeld:)];
    hold.minimumPressDuration = 1.0;
    [self.spinButton addGestureRecognizer:hold];
    [self updateControls];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.backdropView.frame = self.view.bounds;
    self.backdropLayer.frame = self.view.bounds;
    CGRect safe = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    safe.size.height -= 44;   // room for the chat bar
    CGFloat x = CGRectGetMinX(safe), y = CGRectGetMinY(safe), w = safe.size.width, h = safe.size.height;
    // The cabinet is 7 cells wide and 5 tall, plus a margin for the gem outline.
    CGRect area;
    if (w > h) {
        CGFloat rail = 160;
        self.backButton.frame = CGRectMake(x + 8, y + 4, 80, 36);
        self.titleLabel.frame = CGRectMake(x + 8, y + 44, rail - 16, 52);
        self.bonusLabel.frame = CGRectMake(x + 8, y + 100, rail - 16, 48);
        self.messageLabel.frame = CGRectMake(x + 8, y + 152, rail - 16, MAX(30, h - 156));
        CGFloat rx = x + w - rail + 8, cw = rail - 16;
        self.balanceLabel.frame = CGRectMake(rx, y + 4, cw, 40);
        CGFloat each = MIN(44, (h - 44 - 64 - 24) / 3);
        self.betButton.frame = CGRectMake(rx, y + 48, cw, each);
        self.oddsButton.frame = CGRectOffset(self.betButton.frame, 0, each + 6);
        self.maxButton.frame = CGRectOffset(self.oddsButton.frame, 0, each + 6);
        self.spinButton.frame = CGRectMake(rx, y + h - 66, cw, 62);
        area = CGRectMake(x + rail, y, w - rail * 2, h);
    } else {
        self.backButton.frame = CGRectMake(x + 12, y + 6, 80, 36);
        self.titleLabel.frame = CGRectMake(x + 12, y + 44, w - 24, 40);
        self.balanceLabel.frame = CGRectMake(x + 12, y + 86, w - 24, 24);
        self.bonusLabel.frame = CGRectMake(x + 12, y + 112, w - 24, 34);
        self.spinButton.frame = CGRectMake(x + 16, y + h - 60, w - 32, 54);
        CGFloat bw = (w - 32 - 16) / 3, by = y + h - 116;
        self.betButton.frame = CGRectMake(x + 16, by, bw, 48);
        self.oddsButton.frame = CGRectMake(x + 24 + bw, by, bw, 48);
        self.maxButton.frame = CGRectMake(x + 32 + bw * 2, by, bw, 48);
        self.messageLabel.frame = CGRectMake(x + 16, by - 44, w - 32, 38);
        area = CGRectMake(x + 6, y + 150, w - 12, CGRectGetMinY(self.messageLabel.frame) - y - 154);
    }
    [self layoutCabinetInRect:area];
}

- (void)layoutCabinetInRect:(CGRect)area {
    CGFloat gap = 3, pad = 9;
    CGFloat cell = floor(MIN((area.size.width - pad * 2 - gap * 6) / 7, (area.size.height - pad * 4 - gap * 4) / 5));
    if (cell <= 0) return;
    CGFloat step = cell + gap;
    CGSize size = CGSizeMake(step * 7 - gap + pad * 2, step * 5 - gap + pad * 4);
    self.machineView.frame = CGRectMake(CGRectGetMidX(area) - size.width / 2, CGRectGetMidY(area) - size.height / 2, size.width, size.height);
    CGFloat mid = size.height / 2;
    for (NSInteger col = 0; col < kDMReels; col++) {
        CGFloat top = mid - (kDMHeights[col] * step - gap) / 2;
        for (NSInteger row = 0; row < kDMHeights[col]; row++) {
            UIImageView *tile = self.reels[col][row];
            // bounds/center, not frame: tiles may be mid-scale animation.
            tile.bounds = CGRectMake(0, 0, cell, cell);
            tile.center = CGPointMake(pad + col * step + cell / 2, top + row * step + cell / 2);
        }
    }
    // Gem-cut outline around the diamond of reels.
    CGFloat half2 = step - gap / 2 + pad, half5 = step * 2.5 - gap / 2 + pad;
    CGFloat x2 = pad + step * 2, x5 = pad + step * 5 - gap;
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(1, mid - half2)];
    [path addLineToPoint:CGPointMake(x2, mid - half5)];
    [path addLineToPoint:CGPointMake(x5, mid - half5)];
    [path addLineToPoint:CGPointMake(size.width - 1, mid - half2)];
    [path addLineToPoint:CGPointMake(size.width - 1, mid + half2)];
    [path addLineToPoint:CGPointMake(x5, mid + half5)];
    [path addLineToPoint:CGPointMake(x2, mid + half5)];
    [path addLineToPoint:CGPointMake(1, mid + half2)];
    [path closePath];
    self.frameLayer.path = path.CGPath;
}

- (NSInteger)betCoins { return DMBets()[self.betIndex].integerValue; }

- (void)showBalance:(NSInteger)balance {
    self.knownBalance = balance;
    self.balanceChecked = YES;
    self.balanceLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Balance.Value", nil), DMComma(balance)];
}

- (void)updateControls {
    [self.betButton setTitle:[NSString stringWithFormat:DMString(@"BRSlot.Diamond.Bet", @"Bet %@"), DMComma(self.betCoins)] forState:UIControlStateNormal];
    BOOL canBet = !self.spinning && !self.showingBigWin && self.freeSpins == 0 && !self.autoActive;
    self.betButton.enabled = self.maxButton.enabled = canBet;
    NSString *spin = NSLocalizedString(@"BRSlot.Control.Spin", nil);
    [self.spinButton setTitle:self.autoActive ? [NSString stringWithFormat:@"%@ %ld", spin, (long)self.autoRemaining] : spin forState:UIControlStateNormal];
    BOOL bonus = self.freeSpins > 0;
    self.bonusLabel.text = bonus
        ? [NSString stringWithFormat:DMString(@"BRSlot.Diamond.FreeLeft", @"⛏️ DEEP VEIN: %ld free spins • line wins 2×"), (long)self.freeSpins]
        : DMString(@"BRSlot.Diamond.ScatterReward", @"3 / 4 / 5 shafts = 10 / 20 / 30 free spins");
    UIColor *accent = bonus ? DMGold() : DMIce();
    self.frameLayer.strokeColor = accent.CGColor;
    self.frameLayer.shadowColor = accent.CGColor;
    self.frameLayer.fillColor = (bonus ? [UIColor colorWithRed:.16 green:.07 blue:.01 alpha:.85] : [UIColor colorWithWhite:0 alpha:.65]).CGColor;
    if (bonus && ![self.frameLayer animationForKey:@"pulse"]) {
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"shadowRadius"];
        pulse.fromValue = @8; pulse.toValue = @28; pulse.duration = .5;
        pulse.autoreverses = YES; pulse.repeatCount = HUGE_VALF;
        [self.frameLayer addAnimation:pulse forKey:@"pulse"];
    } else if (!bonus) {
        [self.frameLayer removeAnimationForKey:@"pulse"];
    }
}

#pragma mark - Actions

- (void)backTapped {
    if (self.navigationController.viewControllers.count > 1) [self.navigationController popViewControllerAnimated:YES];
    else [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)cycleBet {
    if (self.spinning || self.showingBigWin || self.freeSpins > 0 || self.autoActive) return;
    self.betIndex = (self.betIndex + 1) % (NSInteger)DMBets().count;
    [NSUserDefaults.standardUserDefaults setInteger:self.betIndex forKey:kDMBetKey];
    [self updateControls];
}

- (void)maxBet {
    if (self.spinning || self.showingBigWin || self.freeSpins > 0 || self.autoActive) return;
    self.betIndex = (NSInteger)DMBets().count - 1;
    [NSUserDefaults.standardUserDefaults setInteger:self.betIndex forKey:kDMBetKey];
    [self updateControls];
    [self spin];
}

- (void)spinTapped {
    // The release that ends a long press also fires this; swallow it.
    if (self.holdConsumed) { self.holdConsumed = NO; return; }
    // Tapping SPIN skips the symbol flood straight to the paylines.
    if (self.floodView) { [self finishSymbolFlood]; return; }
    if (self.autoActive) { [self stopAutoSpin]; return; }
    if (self.spinning) { [self slamStop]; return; }
    [self spin];
}

- (void)spinHeld:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    if (self.autoActive || self.spinning || self.showingBigWin || self.freeSpins > 0) return;
    self.holdConsumed = YES;
    self.autoActive = YES;
    self.autoRemaining = 10;
    [self fireAutoSpin];
}

- (void)fireAutoSpin {
    if (!self.autoActive) return;
    if (self.autoRemaining <= 0) { [self stopAutoSpin]; return; }
    self.autoRemaining--;
    [self spin];
}

- (void)stopAutoSpin {
    self.autoActive = NO;
    self.autoRemaining = 0;
    [self updateControls];
}

// One scheduler for both free spins and paid auto-spin. Free spins go first.
- (void)scheduleNextSpin {
    if (self.spinning || self.showingBigWin || (self.freeSpins == 0 && !self.autoActive)) return;
    NSUInteger token = ++self.scheduleToken;
    DMAfter(.9, ^{
        if (self.scheduleToken != token || self.spinning || self.showingBigWin || !self.view.window || self.presentedViewController) return;
        if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
        if (self.freeSpins > 0) [self spin]; else [self fireAutoSpin];
    });
}

#pragma mark - Server

- (void)request:(NSDictionary *)payload completion:(void (^)(NSDictionary *, NSString *))completion {
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *authError) {
        if (!token) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, DMString(@"BRSlot.Diamond.SignIn", @"Sign in to play.")); });
            return;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/ez-diamond-spin"]]];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 25;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
        [request setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
        [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) {
            id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSDictionary *result = [json isKindOfClass:NSDictionary.class] ? json : nil;
            NSString *error = networkError.localizedDescription;
            if (!error && result) {
                id reason = result[@"reason"] ?: result[@"error"];
                if ([reason isKindOfClass:NSString.class]) error = reason;
            }
            dispatch_async(dispatch_get_main_queue(), ^{ completion(result, error); });
        }] resume];
    }];
}

- (void)refreshState {
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        if (!self.spinning) [self showBalance:balance];
    }];
    [self request:@{ @"action": @"status" } completion:^(NSDictionary *result, NSString *error) {
        if (self.spinning) return;
        if (error) { self.messageLabel.text = error; return; }
        self.freeSpins = DMInteger(result[@"free_spins_remaining"]);
        if (self.freeSpins > 0) {
            NSUInteger found = [DMBets() indexOfObject:@(DMInteger(result[@"bet_coins"]))];
            if (found != NSNotFound) self.betIndex = found;
            [self playSound:@"bonus_song" loop:YES volume:.32];
        }
        [self updateControls];
        [self scheduleNextSpin];
    }];
}

#pragma mark - Spin

- (void)spin {
    if (self.spinning || self.showingBigWin) return;
    [BRSlotChrome finishAndDismissWinCountUpInView:self.view];
    [self.winOverlay removeFromSuperview];
    self.winOverlay = nil;
    [self clearHighlights];
    if (self.freeSpins == 0 && self.balanceChecked && self.knownBalance < self.betCoins) {
        [self failWith:[NSString stringWithFormat:DMString(@"BRSlot.Diamond.NeedCoins", @"You need %ld coins to spin."), (long)self.betCoins]];
        [self showCoinStore];
        return;
    }
    self.scheduleToken++;
    self.spinning = YES;
    self.slamRequested = NO;
    self.settled = NO;
    self.pendingResult = nil;
    self.messageLabel.text = NSLocalizedString(@"BRSlot.Spinning", nil);
    self.messageLabel.textColor = [UIColor colorWithWhite:.85 alpha:1];
    [self updateControls];
    NSMutableArray *before = [NSMutableArray array];
    for (NSArray<UIImageView *> *col in self.reels) [before addObject:[col valueForKey:@"accessibilityIdentifier"]];
    self.preSpinBoard = before;
    [self playSound:@"whoosh" loop:NO volume:.6];
    [self playSound:@"slot_reels" loop:YES volume:.7];
    [self shuffleTick:++self.animationID fromColumn:0];
    [self request:@{ @"bet_coins": @(self.betCoins) } completion:^(NSDictionary *result, NSString *error) {
        if (error || ![self isValidReels:result[@"reels"]]) {
            [EZAppErrorReporter reportSource:@"diamond_deep" code:@"spin_failed" message:error ?: @"invalid reels"];
            [self failWith:error ?: DMString(@"BRSlot.Diamond.SpinFailed", @"Spin failed. Check your balance and try again.")];
            [self refreshState];
            if ([error.localizedLowercaseString containsString:@"insufficient"]) [self showCoinStore];
            return;
        }
        [self reveal:result];
    }];
}

- (BOOL)isValidReels:(id)reels {
    if (![reels isKindOfClass:NSArray.class] || [reels count] != (NSUInteger)kDMReels) return NO;
    for (NSInteger col = 0; col < kDMReels; col++) {
        id column = reels[col];
        if (![column isKindOfClass:NSArray.class] || [column count] != (NSUInteger)kDMHeights[col]) return NO;
        for (id s in column) if (![s isKindOfClass:NSString.class] || ![DMSymbols() containsObject:s]) return NO;
    }
    return YES;
}

- (void)shuffleTick:(NSUInteger)animationID fromColumn:(NSInteger)first {
    if (!self.spinning || self.animationID != animationID || self.settled) return;
    for (NSInteger col = first; col < kDMReels; col++)
        for (UIImageView *tile in self.reels[col]) if (tile.tag == 0) [self setSymbol:DMSymbols()[arc4random_uniform(10)] onTile:tile];
    DMAfter(.09, ^{ [self shuffleTick:animationID fromColumn:first]; });
}

- (void)slamStop {
    self.slamRequested = YES;
    if (self.pendingResult) [self settleNow];
}

// Reels land left to right; the ones still spinning keep shuffling.
- (void)reveal:(NSDictionary *)result {
    self.pendingResult = result;
    self.preSpinBoard = nil;
    self.scatterStep = 0;
    if (self.slamRequested) { [self settleNow]; return; }
    NSUInteger revealID = ++self.animationID;
    [self shuffleTick:revealID fromColumn:0];
    for (NSInteger col = 0; col < kDMReels; col++) {
        DMAfter(.15 + col * .22, ^{
            if (self.animationID != revealID || self.settled) return;
            [self landColumn:col symbols:result[@"reels"][col]];
        });
    }
    // Starting a fresh shuffle chain per landed column keeps only unlanded reels moving.
    DMAfter(.15 + kDMReels * .22 + .15, ^{
        if (self.animationID != revealID || self.settled) return;
        [self settleNow];
    });
}

- (void)landColumn:(NSInteger)col symbols:(NSArray<NSString *> *)symbols {
    NSArray<UIImageView *> *tiles = self.reels[col];
    BOOL full = [NSSet setWithArray:symbols].count == 1;
    for (NSInteger row = 0; row < (NSInteger)tiles.count; row++) {
        UIImageView *tile = tiles[row];
        [tile.layer removeAllAnimations];
        [self setSymbol:symbols[row] onTile:tile];
        tile.tag = 1;   // landed: the shuffle leaves it alone
        if (full || [symbols[row] isEqualToString:@"scatter"]) {
            tile.layer.borderWidth = 2.5;
            tile.layer.borderColor = DMGold().CGColor;
        }
        tile.transform = CGAffineTransformMakeTranslation(0, -10);
        [UIView animateWithDuration:.3 delay:0 usingSpringWithDamping:.45 initialSpringVelocity:.4 options:0
                         animations:^{ tile.transform = CGAffineTransformIdentity; } completion:nil];
    }
    // Same boom for every shaft scatter, one pentatonic step higher for
    // each successive hit this spin, staggered when a column lands more
    // than one so every hit is heard climbing.
    NSInteger hits = 0;
    for (NSString *symbol in symbols) if ([symbol isEqualToString:@"scatter"]) hits++;
    for (NSInteger hit = 0; hit < hits; hit++) {
        NSInteger step = self.scatterStep++;
        DMAfter(hit * .17, ^{ [self playScatterHitAtStep:step]; });
    }
}

- (void)settleNow {
    NSDictionary *result = self.pendingResult;
    if (!result || self.settled) return;
    self.settled = YES;
    self.animationID++;
    for (NSInteger col = 0; col < kDMReels; col++) {
        BOOL landed = self.reels[col].firstObject.tag == 1;
        if (!landed) [self landColumn:col symbols:result[@"reels"][col]];
    }
    for (NSArray<UIImageView *> *col in self.reels) for (UIImageView *tile in col) tile.tag = 0;
    [self settle:result];
}

- (void)settle:(NSDictionary *)result {
    [self stopSound:@"slot_reels"];
    [EZRewardsManager.shared syncSoon];
    NSInteger payout = DMInteger(result[@"payout"]), balance = DMInteger(result[@"balance"]);
    NSInteger awarded = DMInteger(result[@"free_spins_awarded"]);
    BOOL wasFree = DMBool(result[@"was_free_spin"]);
    NSInteger bet = MAX(1, DMInteger(result[@"bet_coins"]));
    self.freeSpins = DMInteger(result[@"free_spins_remaining"]);
    if (wasFree) self.bonusTotal += payout;
    [EZEntitlementManager.shared applyKnownBalance:balance];
    [self showBalance:balance];
    self.pendingResult = nil;
    self.spinning = NO;

    NSArray *lines = [self winningCellsFrom:result[@"winning_lines"]];
    NSDictionary *flood = [self symbolFloodFromReels:result[@"reels"] winningLines:result[@"winning_lines"]];
    if (awarded) {
        [self playSound:@"bells" loop:NO volume:.9];
        [self playSound:@"bonus_song" loop:YES volume:.32];
        self.messageLabel.text = [NSString stringWithFormat:DMString(@"BRSlot.Diamond.Awarded", @"⛏️ %ld FREE SPINS! +%ld coins"), (long)awarded, (long)payout];
    } else if (payout > 0) {
        self.messageLabel.text = [NSString stringWithFormat:DMString(@"BRSlot.Diamond.Won", @"Won %ld coins on %ld lines"), (long)payout, (long)lines.count];
    } else {
        self.messageLabel.text = DMString(@"BRSlot.Diamond.NoWin", @"No ore this time.");
    }
    self.messageLabel.textColor = (payout || awarded) ? UIColor.systemYellowColor : [UIColor colorWithWhite:.8 alpha:1];
    if (payout > 0) [self playSound:@"coins" loop:NO volume:.7];

    BOOL bonusOver = wasFree && self.freeSpins == 0;
    NSInteger total = self.bonusTotal;
    if (bonusOver) { self.bonusTotal = 0; [self stopSound:@"bonus_song"]; }

    BOOL big = payout > 0 && [BRSlotCelebration celebrateBigWinInView:self.view payout:payout totalBet:bet];
    if (big || DMBool(result[@"is_jackpot"])) [self.winGIF captureCelebration];

    // Every payout gets the shared WINNER count-up the other machines
    // show. A free-spins award carries its own titled count-up instead,
    // so the two never stack. Hold further spins while a big-win or
    // bonus count-up is on screen; an ordinary win's count-up does not
    // block SPIN, which finishes and dismisses it.
    NSTimeInterval hold = 0;
    if (awarded) hold = [self showCountUp:[NSString stringWithFormat:DMString(@"BRSlot.Diamond.BonusTitle", @"%ld FREE SPINS"), (long)awarded] amount:payout];
    else if (payout > 0) {
        [BRSlotChrome presentWinCountUpInView:self.view overView:self.machineView title:NSLocalizedString(@"BRSlot.Win.Winner", nil) amount:payout];
        if (big) hold = [BRSlotChrome winCountUpDurationForAmount:payout] + 2.1;
    }
    if (bonusOver && total > 0) {
        // Let this spin's own count-up land before the haul replaces it.
        NSTimeInterval wait = hold;
        if (!wait && payout > 0 && !awarded) wait = [BRSlotChrome winCountUpDurationForAmount:payout] + .75;
        hold = wait + [BRSlotChrome winCountUpDurationForAmount:total] + 2.1;
        DMAfter(wait, ^{ if (self.view.window) [self showCountUp:DMString(@"BRSlot.Diamond.BonusDone", @"BONUS HAUL") amount:total]; });
    }
    if (flood) hold = MAX(hold, kDMFloodDuration);
    self.showingBigWin = hold > 0;
    [self updateControls];
    NSUInteger celebration = ++self.celebrationID;
    // Eighteen or more winning indexes for one symbol, wilds included:
    // that symbol grows from its outer winning tile to the size of the
    // diamond board, spins, flashes, and fades into the payline cycle.
    // The count-up runs over it; the lines wait for the fade.
    if (flood) [self presentSymbolFlood:flood lines:lines celebration:celebration];
    else if (lines.count) [self celebrate:lines index:0 celebration:celebration];
    // Show a few lines before the next automatic spin, without sitting through all 30.
    NSTimeInterval lineTime = (flood ? kDMFloodFadeStart : 0) + MIN((NSInteger)lines.count, 4) * .6;
    if (hold > 0) {
        DMAfter(MAX(hold, lineTime), ^{ self.showingBigWin = NO; [self updateControls]; [self scheduleNextSpin]; });
    } else {
        // Automatic spins still let an ordinary count-up finish landing.
        NSTimeInterval countTime = payout > 0 ? [BRSlotChrome winCountUpDurationForAmount:payout] : 0;
        DMAfter(MAX(lineTime, countTime), ^{ if (self.celebrationID == celebration) [self scheduleNextSpin]; });
    }
    if (balance < self.betCoins && self.freeSpins == 0) {
        [self stopAutoSpin];
        if (balance == 0) DMAfter(MAX(hold, 1), ^{ if (self.view.window) [self showCoinStore]; });
    }
}

- (NSTimeInterval)showCountUp:(NSString *)title amount:(NSInteger)amount {
    [self.winOverlay removeFromSuperview];
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.userInteractionEnabled = NO;
    self.winOverlay = overlay;
    [self.view addSubview:overlay];
    UIView *card = [BRSlotChrome winCountUpWithTitle:title amount:amount width:self.view.bounds.size.width - 32];
    card.frame = [BRSlotChrome winCountUpFrameInView:self.view overView:self.machineView];
    [overlay addSubview:card];
    NSTimeInterval hold = [BRSlotChrome winCountUpDurationForAmount:amount] + 2.1;
    DMAfter(hold, ^{ if (self.winOverlay == overlay) { [overlay removeFromSuperview]; self.winOverlay = nil; } });
    return hold;
}

// Server payload -> arrays of [col,row], with every index range-checked.
- (NSArray<NSArray *> *)winningCellsFrom:(id)payload {
    NSMutableArray *lines = [NSMutableArray array];
    if (![payload isKindOfClass:NSArray.class]) return lines;
    for (id win in payload) {
        if (![win isKindOfClass:NSDictionary.class] || ![win[@"cells"] isKindOfClass:NSArray.class]) continue;
        NSMutableArray *cells = [NSMutableArray array];
        for (id cell in win[@"cells"]) {
            if (![cell isKindOfClass:NSArray.class] || [cell count] != 2) continue;
            NSInteger col = DMInteger(cell[0]), row = DMInteger(cell[1]);
            if (col >= 0 && col < kDMReels && row >= 0 && row < kDMHeights[col]) [cells addObject:@[@(col), @(row)]];
        }
        if (cells.count) [lines addObject:cells];
    }
    return lines;
}

// The flood celebration counts winning indexes, not raw symbols on the
// board: for each symbol, the distinct grid cells in that symbol's
// winning lines. Wild cells in those lines count toward the symbol they
// completed, so ten rubies plus eight wilds in ruby wins is eighteen.
// Wilds that took part in any win also count as their own symbol, and
// scatters count when they award. At eighteen or more, that symbol
// grows from its outer winning tile to the size of the diamond board.
- (NSDictionary *)symbolFloodFromReels:(id)reels winningLines:(id)payload {
    if (![reels isKindOfClass:NSArray.class] || [reels count] != (NSUInteger)kDMReels) return nil;
    for (NSArray *column in reels) if (![column isKindOfClass:NSArray.class]) return nil;
    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *winning =
        [NSMutableDictionary dictionary];
    for (NSString *symbol in DMSymbols()) winning[symbol] = [NSMutableSet set];
    if ([payload isKindOfClass:NSArray.class]) {
        for (id win in payload) {
            if (![win isKindOfClass:NSDictionary.class] ||
                ![win[@"cells"] isKindOfClass:NSArray.class]) continue;
            NSMutableArray<NSArray *> *cells = [NSMutableArray array];
            for (id cell in win[@"cells"]) {
                if (![cell isKindOfClass:NSArray.class] || [cell count] != 2) continue;
                NSInteger col = DMInteger(cell[0]), row = DMInteger(cell[1]);
                if (col >= 0 && col < kDMReels && row >= 0 && row < kDMHeights[col] &&
                    row < (NSInteger)[reels[col] count])
                    [cells addObject:@[@(col), @(row)]];
            }
            if (!cells.count) continue;
            NSString *symbol = [win[@"symbol"] isKindOfClass:NSString.class] ? win[@"symbol"] : nil;
            if (!symbol || !winning[symbol] || [symbol isEqualToString:@"wild"] ||
                [symbol isEqualToString:@"scatter"]) {
                // Older payloads without a symbol: the first non-wild
                // cell in the run names the symbol the wilds completed.
                symbol = nil;
                for (NSArray *cell in cells) {
                    id landed = reels[[cell[0] integerValue]][[cell[1] integerValue]];
                    if ([landed isKindOfClass:NSString.class] &&
                        ![landed isEqualToString:@"wild"] &&
                        ![landed isEqualToString:@"scatter"]) { symbol = landed; break; }
                }
            }
            if (!symbol || !winning[symbol]) continue;
            for (NSArray *cell in cells) {
                NSInteger col = [cell[0] integerValue], row = [cell[1] integerValue];
                NSString *key = [NSString stringWithFormat:@"%ld,%ld", (long)col, (long)row];
                [winning[symbol] addObject:key];
                if ([reels[col][row] isEqual:@"wild"]) [winning[@"wild"] addObject:key];
            }
        }
    }
    NSInteger scatters = 0;
    for (NSArray *column in reels)
        for (id symbol in column) if ([symbol isEqual:@"scatter"]) scatters++;
    if (scatters >= 3) {
        for (NSInteger col = 0; col < kDMReels; col++)
            for (NSInteger row = 0; row < (NSInteger)[reels[col] count] && row < kDMHeights[col]; row++)
                if ([reels[col][row] isEqual:@"scatter"])
                    [winning[@"scatter"] addObject:
                        [NSString stringWithFormat:@"%ld,%ld", (long)col, (long)row]];
    }
    NSString *best = nil;
    NSInteger bestCount = 0;
    for (NSString *symbol in DMSymbols()) {
        if ((NSInteger)winning[symbol].count > bestCount) {
            best = symbol;
            bestCount = (NSInteger)winning[symbol].count;
        }
    }
    if (!best || bestCount < kDMFloodCount) return nil;
    // Grow from the outer winning tile that actually shows the symbol,
    // so a ruby flood never starts on a dynamite tile.
    NSInteger bestCol = 0, bestRow = 0;
    CGFloat bestScore = -1;
    for (NSInteger col = 0; col < kDMReels; col++) {
        NSArray *column = reels[col];
        for (NSInteger row = 0; row < (NSInteger)column.count && row < kDMHeights[col]; row++) {
            if (![column[row] isEqual:best]) continue;
            NSString *key = [NSString stringWithFormat:@"%ld,%ld", (long)col, (long)row];
            if (![winning[best] containsObject:key]) continue;
            CGFloat dx = col - (kDMReels - 1) / 2.0;
            CGFloat dy = row - (kDMHeights[col] - 1) / 2.0;
            CGFloat score = dx * dx + dy * dy;
            if (score > bestScore) { bestScore = score; bestCol = col; bestRow = row; }
        }
    }
    return @{ @"symbol": best, @"count": @(bestCount), @"col": @(bestCol), @"row": @(bestRow) };
}

- (void)presentSymbolFlood:(NSDictionary *)flood lines:(NSArray *)lines celebration:(NSUInteger)celebration {
    [self.floodView removeFromSuperview];
    UIImageView *tile = self.reels[[flood[@"col"] integerValue]][[flood[@"row"] integerValue]];
    UIView *overlay = [[UIView alloc] initWithFrame:self.machineView.bounds];
    overlay.userInteractionEnabled = NO;
    overlay.clipsToBounds = YES;
    overlay.layer.cornerRadius = 18;
    UIImageView *hero = [[UIImageView alloc] initWithImage:[BRDiamondDeepViewController imageForSymbol:(NSString *)flood[@"symbol"]]];
    hero.contentMode = UIViewContentModeScaleAspectFill;
    hero.clipsToBounds = YES;
    hero.layer.cornerRadius = 12;
    hero.bounds = tile.bounds;
    hero.center = tile.center;
    UIView *flash = [[UIView alloc] initWithFrame:overlay.bounds];
    flash.backgroundColor = UIColor.whiteColor;
    flash.alpha = 0;
    flash.userInteractionEnabled = NO;
    [overlay addSubview:hero];
    [overlay addSubview:flash];
    [self.machineView addSubview:overlay];
    self.floodView = overlay;
    self.floodLines = lines;
    self.floodCelebration = celebration;
    self.floodLinesStarted = NO;
    [self playSound:@"bells" loop:NO volume:.8];
    CGRect board = overlay.bounds;
    CGPoint boardCenter = CGPointMake(CGRectGetMidX(board), CGRectGetMidY(board));
    [UIView animateKeyframesWithDuration:kDMFloodDuration delay:0 options:0 animations:^{
        // Grow from the outer winning tile to the whole board while
        // spinning one full turn, landing upright at board size.
        [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:.62 animations:^{
            hero.bounds = board;
            hero.center = boardCenter;
            hero.transform = CGAffineTransformMakeRotation(M_PI * 2);
        }];
        [UIView addKeyframeWithRelativeStartTime:.55 relativeDuration:.12 animations:^{ flash.alpha = .85; }];
        [UIView addKeyframeWithRelativeStartTime:.67 relativeDuration:.10 animations:^{ flash.alpha = 0; }];
        // Fade out over the board so the paylines show through.
        [UIView addKeyframeWithRelativeStartTime:.75 relativeDuration:.25 animations:^{ overlay.alpha = 0; }];
    } completion:^(BOOL finished) {
        if (self.floodView == overlay) { [overlay removeFromSuperview]; self.floodView = nil; }
    }];
    DMAfter(kDMFloodFadeStart, ^{ if (self.floodView == overlay) [self startFloodPaylines]; });
}

- (void)startFloodPaylines {
    if (self.floodLinesStarted) return;
    self.floodLinesStarted = YES;
    if (self.floodLines.count && self.celebrationID == self.floodCelebration)
        [self celebrate:self.floodLines index:0 celebration:self.floodCelebration];
}

// SPIN tap during the flood: drop the overlay and go straight to paylines.
- (void)finishSymbolFlood {
    [self.floodView removeFromSuperview];
    self.floodView = nil;
    [self startFloodPaylines];
}

- (void)celebrate:(NSArray<NSArray *> *)lines index:(NSUInteger)index celebration:(NSUInteger)celebration {
    if (self.celebrationID != celebration || !self.view.window) return;
    NSArray *palette = @[DMGold(), DMIce(), DMRGB(1, .3, .6), DMRGB(.4, 1, .55), DMRGB(.75, .5, 1)];
    for (NSArray<UIImageView *> *col in self.reels) for (UIImageView *tile in col) { tile.alpha = .35; tile.layer.borderWidth = 0; }
    UIColor *color = palette[index % palette.count];
    for (NSArray *cell in lines[index % lines.count]) {
        UIImageView *tile = self.reels[[cell[0] integerValue]][[cell[1] integerValue]];
        tile.alpha = 1;
        tile.layer.borderWidth = 3;
        tile.layer.borderColor = color.CGColor;
        [UIView animateWithDuration:.2 animations:^{ tile.transform = CGAffineTransformMakeScale(1.12, 1.12); }
                         completion:^(BOOL done) { [UIView animateWithDuration:.25 animations:^{ tile.transform = CGAffineTransformIdentity; }]; }];
    }
    DMAfter(.6, ^{ [self celebrate:lines index:index + 1 celebration:celebration]; });
}

- (void)clearHighlights {
    self.celebrationID++;
    [self.floodView removeFromSuperview];
    self.floodView = nil;
    self.floodLines = nil;
    self.floodLinesStarted = NO;
    for (NSArray<UIImageView *> *col in self.reels) for (UIImageView *tile in col) {
        [tile.layer removeAllAnimations];
        tile.transform = CGAffineTransformIdentity;
        tile.alpha = 1;
        tile.tag = 0;
        tile.layer.borderWidth = 0;
    }
}

- (void)failWith:(NSString *)message {
    self.animationID++;
    self.scheduleToken++;
    self.spinning = NO;
    self.pendingResult = nil;
    self.balanceChecked = NO;
    [self stopSound:@"slot_reels"];
    [self clearHighlights];
    if (self.preSpinBoard.count == (NSUInteger)kDMReels) {
        for (NSInteger col = 0; col < kDMReels; col++)
            for (NSInteger row = 0; row < kDMHeights[col]; row++) [self setSymbol:self.preSpinBoard[col][row] onTile:self.reels[col][row]];
        self.preSpinBoard = nil;
    }
    [self stopAutoSpin];
    self.messageLabel.text = message;
    self.messageLabel.textColor = UIColor.systemOrangeColor;
}

#pragma mark - Sheets

- (void)showCoinStore {
    if (self.presentedViewController) return;
    EZCoinStoreViewController *store = [EZCoinStoreViewController new];
    store.showLowCoinsWarning = YES;
    store.triggeringFeatureName = DMString(@"BRSlot.Diamond.StoreFeature", @"Diamond Deep");
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:store];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)showOdds {
    [self stopAutoSpin];
    UIViewController *sheet = [UIViewController new];
    sheet.view.backgroundColor = DMRGB(.03, .05, .13);
    UITextView *text = [[UITextView alloc] initWithFrame:sheet.view.bounds];
    text.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    text.editable = NO;
    text.backgroundColor = UIColor.clearColor;
    text.textColor = UIColor.whiteColor;
    text.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightMedium];
    text.textContainerInset = UIEdgeInsetsMake(24, 16, 28, 16);
    text.text = DMString(@"BRSlot.Diamond.OddsText",
        @"DIAMOND DEEP\n30 lines, paid from the left and from the right.\n3 or more in a row wins. 7 in a row pays once.\n"
        @"Line pays are x total bet (3 / 4 / 5 / 6 / 7):\n\n"
        @"Diamond   .3  1   2.5  8    40\nRuby      .2  .6  1.7  5    20\nEmerald   .1  .4  1.2  3.5  12\n"
        @"Sapphire  .1  .4  1.2  3.5  12\nGold      .1  .3  .8   2    8\nMine cart .1  .2  .5   1.2  5\n"
        @"Lantern   .1  .2  .4   1    4\nPickaxe   .1  .1  .3   .8   3\n\n"
        @"Dynamite is WILD on reels 2-6.\nWhole reels can fill with one symbol.\n\n"
        @"MINE SHAFT SCATTERS (anywhere)\n3 = 2x bet + 10 free spins\n4 = 5x bet + 20 free spins\n5 = 25x bet + 30 free spins\n\n"
        @"Free spins: line wins 2x, reels fill more often, can retrigger.\n\nTheoretical return about 94.5%. Line wins are capped at 1,000x bet per spin (before the free-spin 2x).");
    [sheet.view addSubview:text];
    sheet.modalPresentationStyle = UIModalPresentationPageSheet;
    sheet.sheetPresentationController.prefersGrabberVisible = YES;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (BRWinGIFRecorder *)winGIF {
    if (!_winGIF) _winGIF = [[BRWinGIFRecorder alloc] initWithHostViewController:self fileBaseName:@"diamond-deep-big-win"];
    return _winGIF;
}

#pragma mark - Audio

- (void)setupAudio {
    [AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    self.players = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"whoosh", @"slot_reels", @"boom", @"bells", @"coins", @"bonus_song"]) {
        NSURL *url = nil;
        for (NSString *prefix in @[@"dm_", @"pb_"]) {
            for (NSString *ext in @[@"mp3", @"caf"]) {
                NSString *file = [prefix stringByAppendingString:name];
                url = url ?: [NSBundle.mainBundle URLForResource:file withExtension:ext subdirectory:@"sounds"]
                          ?: [NSBundle.mainBundle URLForResource:file withExtension:ext];
            }
        }
        AVAudioPlayer *player = url ? [[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil] : nil;
        if (player) {
            // Scatter hits pitch this player up the pentatonic scale;
            // enableRate only takes effect when set before prepareToPlay.
            if ([name isEqualToString:@"boom"]) player.enableRate = YES;
            [player prepareToPlay];
            self.players[name] = player;
        }
    }
}

- (void)playSound:(NSString *)name loop:(BOOL)loop volume:(float)volume {
    if (!BRSlotSoundEnabled() || !self.view.window || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    AVAudioPlayer *p = self.players[name];
    if (loop && p.isPlaying) return;
    p.numberOfLoops = loop ? -1 : 0;
    p.volume = volume;
    p.currentTime = 0;
    [p play];
}
// Each successive shaft scatter this spin rings the same boom one major
// pentatonic step higher (0, 2, 4, 7, 9 semitones, then the next octave).
- (void)playScatterHitAtStep:(NSInteger)step {
    if (!BRSlotSoundEnabled() || !self.view.window || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    AVAudioPlayer *p = self.players[@"boom"];
    if (!p) return;
    static const NSInteger scale[5] = { 0, 2, 4, 7, 9 };
    NSInteger semitones = scale[step % 5] + 12 * (step / 5);
    p.numberOfLoops = 0;
    p.volume = .35;
    p.rate = powf(2.0f, (float)semitones / 12.0f);
    p.currentTime = 0;
    [p play];
}
- (void)stopSound:(NSString *)name { [self.players[name] stop]; }
- (void)stopAllSounds { for (AVAudioPlayer *p in self.players.allValues) [p stop]; }
- (void)soundSettingChanged { if (!BRSlotSoundEnabled()) [self stopAllSounds]; }

@end
