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
// for dm_<name> first and fall back to the Plunder Bay pb_<name> files. The two
// recorded diamond-mining theme tracks stream from the shared-game-assets
// bucket and cache on disk, alternating entry to entry and at each track's
// end; the bonus song takes over during free spins and brainrot-theme2
// during a flood, and the theme resumes after either.

#define DMString(key, def) NSLocalizedStringWithDefaultValue(key, nil, NSBundle.mainBundle, def, nil)
static NSString *const kDMBetKey = @"BRDiamondDeepBetIndex";
static NSString *const kDMThemeIndexKey = @"BRDiamondDeepThemeIndex";
static NSArray<NSString *> *DMThemeURLs(void) {
    return @[@"https://spuoimtqofhbdzosrbng.supabase.co/storage/v1/object/public/shared-game-assets/diamond-deep-theme.m4a",
             @"https://spuoimtqofhbdzosrbng.supabase.co/storage/v1/object/public/shared-game-assets/diamond-deep-theme-2.m4a"];
}
static const NSInteger kDMReels = 7;
static const NSInteger kDMFloodCount = 18;          // winning indexes for one symbol, wilds included
// Flood sequence: the symbol grows and spins for 0.9s while everything
// else blacks out, revels alone on the blackout until 4.2s, then fades
// over 0.6s into the paylines, and only then does the count-up run.
// Reduced motion holds the blackout still until 1.8s, then the same fade.
static const NSTimeInterval kDMFloodGrowDuration = 0.9;
static const NSTimeInterval kDMFloodFadeDuration = 0.6;
static const NSTimeInterval kDMFloodFadeStart = 4.2;
static const NSTimeInterval kDMFloodDuration = 4.8;
static const NSTimeInterval kDMFloodReducedFadeStart = 1.8;
static const NSTimeInterval kDMFloodReducedDuration = 2.4;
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

@interface BRDiamondDeepViewController () <AVAudioPlayerDelegate>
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
// The win presentation (big-win celebration and count-up) waits behind
// the flood and runs once, when the flood fades out or SPIN skips it.
@property (nonatomic, copy) dispatch_block_t floodDeferredWin;
@property (nonatomic) BOOL floodWinPresented;
@property (nonatomic) NSTimeInterval floodWinHold;
@property (nonatomic) NSUInteger celebrationEndToken, storePromptToken;
@property (nonatomic) BOOL storePromptPending;
@property (nonatomic, strong) BRSlotChatBar *chatBar;
@property (nonatomic, strong) BRWinGIFRecorder *winGIF;
@property (nonatomic, strong) NSMutableDictionary<NSString *, AVAudioPlayer *> *players;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, AVAudioPlayer *> *themePlayers;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *themeLoading;
@property (nonatomic) NSInteger themeIndex;
@property (nonatomic) BOOL themeChosen;
@property (nonatomic, strong) NSArray<NSArray<NSString *> *> *preSpinBoard;
@property (nonatomic, strong) NSDictionary *pendingResult;
@property (nonatomic) NSInteger betIndex, freeSpins, bonusTotal, knownBalance, autoRemaining, scatterStep;
// The scatter sting rings for about a second and a half while hits
// land 0.17s apart, so each pitch step gets two players: successive
// hits overlap and climb instead of cutting each other off.
@property (nonatomic, strong) NSMutableArray<NSMutableArray<AVAudioPlayer *> *> *scatterPlayers;
@property (nonatomic) NSUInteger scatterPlayerIndex;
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
    [nc addObserver:self selector:@selector(gameArtDownloaded:) name:BRGameArtStoreDidDownloadNotification object:nil];
    NSNumber *saved = [NSUserDefaults.standardUserDefaults objectForKey:kDMBetKey];
    self.betIndex = [saved isKindOfClass:NSNumber.class] ? MAX(0, MIN((NSInteger)DMBets().count - 1, saved.integerValue)) : 1;
    [self buildUI];
    [self setupAudio];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:YES animated:animated];
    // The backdrop is built once in buildUI; if its art was still
    // downloading on first entry, pick it up on re-entry.
    if (!self.backdropView.image) {
        self.backdropView.image =
            [BRDiamondDeepViewController bundledArtNamed:@"diamond-backdrop"];
    }
}

// First play on a fresh install: the backdrop art downloads in
// the background, so swap it in when it lands instead of leaving
// the plain gradient for the whole visit.
- (void)gameArtDownloaded:(NSNotification *)notification {
    if (![notification.userInfo[@"name"] isEqualToString:@"diamond-backdrop"]) return;
    if (!self.backdropView.image) {
        self.backdropView.image =
            [BRDiamondDeepViewController bundledArtNamed:@"diamond-backdrop"];
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // Reassert the playback session on every entry: recording or chat
    // audio elsewhere can leave a record category behind, which
    // routes the machine to the earpiece instead of the speaker.
    [AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    [AVAudioSession.sharedInstance setActive:YES error:nil];
    [self refreshState];
    if (!self.chatBar) {
        self.chatBar = [[BRSlotChatBar alloc] initWithRoomID:@"diamond-deep"];
        self.chatBar.hostViewController = self;
        [self.chatBar attachToView:self.view];
    }
    [self.chatBar start];
    [self syncMusic];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.navigationController setNavigationBarHidden:NO animated:animated];
    self.scheduleToken++;
    [self stopAutoSpin];
    [self stopAllSounds];
    [self pauseThemeMusic];
    [self removeFloodOverlay];
    self.floodDeferredWin = nil;
    self.floodWinPresented = YES;
    self.floodLinesStarted = YES;
    self.storePromptToken++;
    self.storePromptPending = NO;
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
    [self pauseThemeMusic];
}
- (void)appDidBecomeActive {
    if (!self.view.window) return;
    [self syncMusic];
    if (self.freeSpins == 0 || self.floodView) return;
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
    // Tapping SPIN skips the flood straight to the paylines and count-up.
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
        }
        [self syncMusic];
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
    [self playSound:@"reel_stop" loop:NO volume:.5];
    // The supplied sting for every shaft scatter, one pentatonic step
    // higher for each successive hit this spin inside the same octave,
    // staggered when a column lands more than one so every hit is
    // heard climbing.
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
    // More than one dynamite wild used in a single winning payline
    // fires the Plunder Bay cannon with the count-up reveal below,
    // so on a flood win it waits out the blackout like the coins.
    BOOL dynamiteCannon = [self hasMultiDynamiteLine:result[@"reels"] winningLines:result[@"winning_lines"]];
    // A pickaxe in a winning payline rings the supplied pickaxe
    // sample once with the count-up reveal below, however many
    // pickaxe lines the spin made, so on a flood win it waits out
    // the blackout like the coins instead of playing under it.
    BOOL pickaxeWin = [self hasSymbolLine:@"pickaxe" reels:result[@"reels"] winningLines:result[@"winning_lines"]];
    // A mine cart in a winning payline rolls the supplied cart
    // sample once with the count-up reveal below, however many
    // cart lines the spin made, so on a flood win it waits out
    // the blackout like the coins instead of playing under it.
    BOOL cartWin = [self hasSymbolLine:@"minecart" reels:result[@"reels"] winningLines:result[@"winning_lines"]];
    if (awarded) {
        // With a flood, brainrot-theme2 takes over for the celebration
        // and the bonus song resumes when it ends; without one the
        // bonus song starts right away, as before.
        if (!flood) [self syncMusic];
        self.messageLabel.text = [NSString stringWithFormat:DMString(@"BRSlot.Diamond.Awarded", @"⛏️ %ld FREE SPINS! +%ld coins"), (long)awarded, (long)payout];
    } else if (payout > 0) {
        self.messageLabel.text = [NSString stringWithFormat:DMString(@"BRSlot.Diamond.Won", @"Won %ld coins on %ld lines"), (long)payout, (long)lines.count];
    } else {
        self.messageLabel.text = DMString(@"BRSlot.Diamond.NoWin", @"No ore this time.");
    }
    self.messageLabel.textColor = (payout || awarded) ? UIColor.systemYellowColor : [UIColor colorWithWhite:.8 alpha:1];
    BOOL bonusOver = wasFree && self.freeSpins == 0;
    NSInteger total = self.bonusTotal;
    if (bonusOver) { self.bonusTotal = 0; [self stopSound:@"bonus_song"]; [self syncMusic]; }

    NSUInteger celebration = ++self.celebrationID;
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    NSTimeInterval floodDuration = flood ? (reduceMotion ? kDMFloodReducedDuration : kDMFloodDuration) : 0;
    NSTimeInterval floodFadeStart = flood ? (reduceMotion ? kDMFloodReducedFadeStart : kDMFloodFadeStart) : 0;
    // The shared celebration fires at 20x the bet. Without a flood it
    // fires now, exactly as before. With a flood it would be hidden
    // under the blackout, so it waits with the count-up; the same 20x
    // test only sizes the hold here, and the deferred call still
    // decides for itself when it runs.
    BOOL big = NO;
    if (!flood) {
        big = payout > 0 && [BRSlotCelebration celebrateBigWinInView:self.view payout:payout totalBet:bet];
        if (big || DMBool(result[@"is_jackpot"])) [self.winGIF captureCelebration];
    } else if ((payout > 0 && payout / bet >= 20) || DMBool(result[@"is_jackpot"])) {
        // Capture from the flood's first moment, so the GIF frames hold
        // the grow, the blackout, and the flashing hero.
        [self.winGIF captureCelebration];
    }

    // Every payout gets the shared WINNER count-up the other machines
    // show. A free-spins award carries its own titled count-up instead,
    // so the two never stack. This presentation runs immediately on an
    // ordinary win; on a flood win it is deferred whole until the
    // flood fades out or SPIN skips it, so no card ever shows through
    // the blackout. Hold further spins while it is on screen; an
    // ordinary win's count-up does not block SPIN, which finishes and
    // dismisses it.
    NSTimeInterval firstHold = 0;
    if (awarded || (payout > 0 && (big || flood)))
        firstHold = [BRSlotChrome winCountUpDurationForAmount:payout] + 2.1;
    NSTimeInterval winHold = firstHold;
    if (bonusOver && total > 0) {
        // Let this spin's own count-up land before the haul replaces it.
        NSTimeInterval wait = firstHold;
        if (!wait && payout > 0 && !awarded) wait = [BRSlotChrome winCountUpDurationForAmount:payout] + .75;
        winHold = wait + [BRSlotChrome winCountUpDurationForAmount:total] + 2.1;
    }
    dispatch_block_t presentWin = ^{
        // Bells and coins ring with the count-up reveal, never under
        // the flood blackout. A flood already rang its own bells as
        // the symbol started growing, so the award bells only ring
        // here when there was no flood. Same order as the web page.
        if (awarded && !flood) [self playSound:@"bells" loop:NO volume:.9];
        if (payout > 0) [self playSound:@"coins" loop:NO volume:.7];
        if (dynamiteCannon) [self playSound:@"cannon" loop:NO volume:.9];
        if (pickaxeWin) [self playSound:@"pickaxe" loop:NO volume:.8];
        if (cartWin) [self playSound:@"cart" loop:NO volume:.9];
        if (flood) [BRSlotCelebration celebrateBigWinInView:self.view payout:payout totalBet:bet];
        if (awarded) [self showCountUp:[NSString stringWithFormat:DMString(@"BRSlot.Diamond.BonusTitle", @"%ld FREE SPINS"), (long)awarded] amount:payout];
        else if (payout > 0)
            [BRSlotChrome presentWinCountUpInView:self.view overView:self.machineView title:NSLocalizedString(@"BRSlot.Win.Winner", nil) amount:payout];
        if (bonusOver && total > 0) {
            NSTimeInterval wait = firstHold;
            if (!wait && payout > 0 && !awarded) wait = [BRSlotChrome winCountUpDurationForAmount:payout] + .75;
            DMAfter(wait, ^{
                if (self.view.window && self.celebrationID == celebration && !self.floodView)
                    [self showCountUp:DMString(@"BRSlot.Diamond.BonusDone", @"BONUS HAUL") amount:total];
            });
        }
    };
    NSTimeInterval hold = floodDuration + winHold;
    self.showingBigWin = hold > 0;
    [self updateControls];
    // Eighteen or more winning indexes for one symbol, wilds included:
    // that symbol grows from its outer winning tile while everything
    // else blacks out, revels alone for a few seconds to the brainrot
    // theme, then fades into the payline cycle and the count-up.
    if (flood) [self presentSymbolFlood:flood lines:lines celebration:celebration
                            duration:floodDuration fadeStart:floodFadeStart
                         deferredWin:presentWin winHold:winHold];
    else {
        presentWin();
        if (lines.count) [self celebrate:lines index:0 celebration:celebration];
    }
    // Show a few lines before the next automatic spin, without sitting through all 30.
    NSTimeInterval lineTime = floodFadeStart + MIN((NSInteger)lines.count, 4) * .6;
    if (hold > 0) {
        [self scheduleCelebrationEndAfter:MAX(hold, lineTime)];
    } else {
        // Automatic spins still let an ordinary count-up finish landing.
        NSTimeInterval countTime = payout > 0 ? [BRSlotChrome winCountUpDurationForAmount:payout] : 0;
        DMAfter(MAX(lineTime, countTime), ^{ if (self.celebrationID == celebration) [self scheduleNextSpin]; });
    }
    if (balance < self.betCoins && self.freeSpins == 0) {
        [self stopAutoSpin];
        // The store prompt waits out the flood and the count-up; it
        // never pops over the blackout.
        if (balance == 0) [self scheduleStorePromptAfter:MAX(hold, 1)];
    }
}

// The end of a held celebration, rescheduled when SPIN skips the flood
// so the skip does not leave auto and free spins waiting out the full
// flood timing. The token keeps a superseded timer from clearing a
// newer celebration's hold.
- (void)scheduleCelebrationEndAfter:(NSTimeInterval)delay {
    NSUInteger token = ++self.celebrationEndToken;
    DMAfter(delay, ^{
        if (self.celebrationEndToken != token) return;
        self.showingBigWin = NO;
        [self updateControls];
        [self scheduleNextSpin];
    });
}

- (void)scheduleStorePromptAfter:(NSTimeInterval)delay {
    NSUInteger token = ++self.storePromptToken;
    self.storePromptPending = YES;
    DMAfter(delay, ^{
        if (self.storePromptToken != token) return;
        self.storePromptPending = NO;
        if (self.view.window && !self.floodView) [self showCoinStore];
    });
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

// A payline that used more than one dynamite wild to make its win:
// count the wild cells inside each winning line's own cells, so two
// dynamites spread across two different lines do not fire it.
- (BOOL)hasMultiDynamiteLine:(id)reels winningLines:(id)payload {
    if (![reels isKindOfClass:NSArray.class] || [reels count] != (NSUInteger)kDMReels ||
        ![payload isKindOfClass:NSArray.class]) return NO;
    for (id win in payload) {
        if (![win isKindOfClass:NSDictionary.class] ||
            ![win[@"cells"] isKindOfClass:NSArray.class]) continue;
        NSInteger dynamite = 0;
        for (id cell in win[@"cells"]) {
            if (![cell isKindOfClass:NSArray.class] || [cell count] != 2) continue;
            NSInteger col = DMInteger(cell[0]), row = DMInteger(cell[1]);
            if (col < 0 || col >= kDMReels || row < 0 || row >= kDMHeights[col] ||
                ![reels[col] isKindOfClass:NSArray.class] ||
                row >= (NSInteger)[reels[col] count]) continue;
            if ([reels[col][row] isEqual:@"wild"]) dynamite++;
        }
        if (dynamite > 1) return YES;
    }
    return NO;
}

// Whether a symbol took part in a winning payline: the line names
// it as its symbol, or one of its tiles sits in the line's own
// cells. A tile that merely landed on the board without a line
// through it does not count. A line completed by dynamite wilds
// still names the symbol it paid as, so it counts too.
- (BOOL)hasSymbolLine:(NSString *)symbol reels:(id)reels winningLines:(id)payload {
    if (![reels isKindOfClass:NSArray.class] || [reels count] != (NSUInteger)kDMReels ||
        ![payload isKindOfClass:NSArray.class]) return NO;
    for (id win in payload) {
        if (![win isKindOfClass:NSDictionary.class]) continue;
        if ([win[@"symbol"] isEqual:symbol]) return YES;
        if (![win[@"cells"] isKindOfClass:NSArray.class]) continue;
        for (id cell in win[@"cells"]) {
            if (![cell isKindOfClass:NSArray.class] || [cell count] != 2) continue;
            NSInteger col = DMInteger(cell[0]), row = DMInteger(cell[1]);
            if (col < 0 || col >= kDMReels || row < 0 || row >= kDMHeights[col] ||
                ![reels[col] isKindOfClass:NSArray.class] ||
                row >= (NSInteger)[reels[col] count]) continue;
            if ([reels[col][row] isEqual:symbol]) return YES;
        }
    }
    return NO;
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

- (void)presentSymbolFlood:(NSDictionary *)flood lines:(NSArray *)lines celebration:(NSUInteger)celebration
                  duration:(NSTimeInterval)duration fadeStart:(NSTimeInterval)fadeStart
               deferredWin:(dispatch_block_t)deferredWin winHold:(NSTimeInterval)winHold {
    [self removeFloodOverlay];
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    UIImageView *tile = self.reels[[flood[@"col"] integerValue]][[flood[@"row"] integerValue]];
    // The blackout covers the whole screen, chat bar, balance and
    // controls included, with only the hero symbol above it. It takes
    // no touches itself, so SPIN stays tappable to skip; the other
    // controls are disabled below so nothing fires blind under it.
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.userInteractionEnabled = NO;
    UIView *blackout = [[UIView alloc] initWithFrame:overlay.bounds];
    blackout.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    blackout.backgroundColor = UIColor.blackColor;
    blackout.alpha = 0;
    blackout.userInteractionEnabled = NO;
    UIImageView *hero = [[UIImageView alloc] initWithImage:[BRDiamondDeepViewController imageForSymbol:(NSString *)flood[@"symbol"]]];
    hero.contentMode = UIViewContentModeScaleAspectFill;
    // Unclipped so the white shadow reads as a glow around the symbol.
    hero.clipsToBounds = NO;
    hero.layer.cornerRadius = 16;
    hero.layer.shadowColor = UIColor.whiteColor.CGColor;
    hero.layer.shadowOpacity = .9;
    hero.layer.shadowRadius = 34;
    hero.layer.shadowOffset = CGSizeZero;
    hero.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                            UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    CGRect tileFrame = [tile convertRect:tile.bounds toView:self.view];
    hero.bounds = CGRectMake(0, 0, tileFrame.size.width, tileFrame.size.height);
    hero.center = CGPointMake(CGRectGetMidX(tileFrame), CGRectGetMidY(tileFrame));
    UIView *flash = [[UIView alloc] initWithFrame:overlay.bounds];
    flash.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    flash.backgroundColor = UIColor.whiteColor;
    flash.alpha = 0;
    flash.userInteractionEnabled = NO;
    [overlay addSubview:blackout];
    [overlay addSubview:hero];
    [overlay addSubview:flash];
    [self.view addSubview:overlay];
    self.floodView = overlay;
    self.floodLines = lines;
    self.floodCelebration = celebration;
    self.floodLinesStarted = NO;
    self.floodDeferredWin = deferredWin;
    self.floodWinPresented = NO;
    self.floodWinHold = winHold;
    self.backButton.enabled = NO;
    self.oddsButton.enabled = NO;
    self.chatBar.userInteractionEnabled = NO;
    [self playSound:@"bells" loop:NO volume:.8];
    [self playFloodMusic];

    CGFloat side = MIN(MAX(self.machineView.bounds.size.width, self.machineView.bounds.size.height),
                       MIN(self.view.bounds.size.width, self.view.bounds.size.height) * .96);
    CGPoint screenCenter = CGPointMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds));
    NSTimeInterval grow = reduceMotion ? .4 : kDMFloodGrowDuration;
    [UIView animateKeyframesWithDuration:duration delay:0 options:0 animations:^{
        // Grow from the outer winning tile to board size or larger,
        // centered on screen, spinning one full turn and landing
        // upright, while everything else blacks out behind it.
        // Reduced motion grows gently with no spin at all.
        [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:grow / duration animations:^{
            blackout.alpha = 1;
            hero.bounds = CGRectMake(0, 0, side, side);
            hero.center = screenCenter;
            if (!reduceMotion) hero.transform = CGAffineTransformMakeRotation(M_PI * 2);
        }];
        if (!reduceMotion) {
            // Revel: a scale and flash pulse about every 0.6s, well
            // under two a second, while the blackout holds.
            for (NSTimeInterval pulse = kDMFloodGrowDuration; pulse + .3 < fadeStart; pulse += .6) {
                [UIView addKeyframeWithRelativeStartTime:pulse / duration relativeDuration:.3 / duration animations:^{
                    hero.transform = CGAffineTransformMakeScale(1.07, 1.07);
                    flash.alpha = .32;
                }];
                [UIView addKeyframeWithRelativeStartTime:(pulse + .3) / duration relativeDuration:.3 / duration animations:^{
                    hero.transform = CGAffineTransformIdentity;
                    flash.alpha = 0;
                }];
            }
            // A white flash as the fade out begins.
            [UIView addKeyframeWithRelativeStartTime:fadeStart / duration relativeDuration:.15 / duration animations:^{
                flash.alpha = .8;
            }];
        }
        // Fade the blackout and hero out together, revealing the board
        // and the payline cycle that starts as the fade begins.
        [UIView addKeyframeWithRelativeStartTime:fadeStart / duration
                                relativeDuration:kDMFloodFadeDuration / duration
                                      animations:^{ overlay.alpha = 0; }];
    } completion:nil];
    DMAfter(fadeStart, ^{ if (self.floodView == overlay) [self startFloodPaylines]; });
    DMAfter(duration, ^{
        if (self.floodView != overlay) return;
        [self removeFloodOverlay];
        [self runDeferredFloodWin];
    });
}

- (void)startFloodPaylines {
    if (self.floodLinesStarted) return;
    self.floodLinesStarted = YES;
    if (self.floodLines.count && self.celebrationID == self.floodCelebration)
        [self celebrate:self.floodLines index:0 celebration:self.floodCelebration];
}

// The count-up and big-win celebration held behind the flood, run
// exactly once: at the end of the fade, or immediately on a SPIN skip.
- (void)runDeferredFloodWin {
    if (self.floodWinPresented) return;
    self.floodWinPresented = YES;
    dispatch_block_t deferredWin = self.floodDeferredWin;
    self.floodDeferredWin = nil;
    if (deferredWin) deferredWin();
    // The flood song keeps playing through the count-up. If it already
    // ended, or never started, the bonus song or the machine theme
    // carries on instead, whichever fits the free spins left.
    [self syncMusic];
}

// Drops the blackout and hero and hands the controls back. The
// deferred win is left alone; callers that cancel the celebration
// clear it themselves.
- (void)removeFloodOverlay {
    [self.floodView.layer removeAllAnimations];
    [self.floodView removeFromSuperview];
    self.floodView = nil;
    self.backButton.enabled = YES;
    self.oddsButton.enabled = YES;
    self.chatBar.userInteractionEnabled = YES;
}

// SPIN tap during the flood: drop the blackout and go straight to the
// paylines and the count-up. The music keeps playing through it.
- (void)finishSymbolFlood {
    if (!self.floodView) return;
    [self removeFloodOverlay];
    [self startFloodPaylines];
    [self runDeferredFloodWin];
    // The held celebration now ends from the skip, not from the full
    // flood timing, and a waiting store prompt follows the count-up.
    NSTimeInterval lineTime = MIN((NSInteger)self.floodLines.count, 4) * .6;
    [self scheduleCelebrationEndAfter:MAX(self.floodWinHold, lineTime)];
    if (self.storePromptPending) [self scheduleStorePromptAfter:MAX(self.floodWinHold, .5)];
}

- (void)celebrate:(NSArray<NSArray *> *)lines index:(NSUInteger)index celebration:(NSUInteger)celebration {
    if (self.celebrationID != celebration || !self.view.window) return;
    NSArray *palette = @[DMGold(), DMIce(), DMRGB(1, .3, .6), DMRGB(.4, 1, .55), DMRGB(.75, .5, 1)];
    for (NSArray<UIImageView *> *col in self.reels) for (UIImageView *tile in col) { tile.alpha = .35; tile.layer.borderWidth = 0; }
    UIColor *color = palette[index % palette.count];
    for (NSArray *cell in lines[index % lines.count]) {
        UIImageView *tile = self.reels[[cell[0] integerValue]][[cell[1] integerValue]];
        // A dynamite wild that took part in this winning line has fired:
        // black smoke curls up off it, twirling into the air. Once per
        // line, on its first showing, not on every cycle repeat.
        if (index < lines.count && [tile.accessibilityIdentifier isEqualToString:@"wild"])
            [self emitDynamiteSmokeFromTile:tile];
        tile.alpha = 1;
        tile.layer.borderWidth = 3;
        tile.layer.borderColor = color.CGColor;
        [UIView animateWithDuration:.2 animations:^{ tile.transform = CGAffineTransformMakeScale(1.12, 1.12); }
                         completion:^(BOOL done) { [UIView animateWithDuration:.25 animations:^{ tile.transform = CGAffineTransformIdentity; }]; }];
    }
    DMAfter(.6, ^{ [self celebrate:lines index:index + 1 celebration:celebration]; });
}

// Black smoke off a fired dynamite: a short train of soft puffs that
// rise off the top of the tile, swelling, fading and twirling as they
// climb, alternating their curl so the column corkscrews.
- (void)emitDynamiteSmokeFromTile:(UIImageView *)tile {
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    CGFloat cell = tile.bounds.size.width;
    if (cell <= 0) return;
    for (NSInteger puff = 0; puff < 6; puff++) {
        CGFloat size = cell * (.30 + puff * .06);
        UIView *smoke = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size, size)];
        smoke.tag = 777;
        smoke.userInteractionEnabled = NO;
        smoke.backgroundColor = [UIColor colorWithWhite:.04 alpha:.62];
        smoke.layer.cornerRadius = size / 2;
        smoke.layer.shadowColor = UIColor.blackColor.CGColor;
        smoke.layer.shadowOpacity = .55;
        smoke.layer.shadowRadius = size * .35;
        smoke.layer.shadowOffset = CGSizeZero;
        CGPoint start = CGPointMake(tile.center.x, tile.center.y - cell * .34);
        smoke.center = start;
        smoke.alpha = 0;
        smoke.transform = CGAffineTransformMakeScale(.55, .55);
        [self.machineView addSubview:smoke];
        CGFloat sway = cell * .38 * (puff % 2 ? -1 : 1);
        CGFloat rise = cell * 2.3;
        [UIView animateKeyframesWithDuration:1.7 delay:puff * .11
                                     options:UIViewKeyframeAnimationOptionCalculationModeLinear
                                  animations:^{
            [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:.18 animations:^{
                smoke.alpha = .85;
                smoke.center = CGPointMake(start.x + sway * .35, start.y - rise * .16);
                smoke.transform = CGAffineTransformRotate(CGAffineTransformMakeScale(.85, .85), 1.1);
            }];
            [UIView addKeyframeWithRelativeStartTime:.18 relativeDuration:.32 animations:^{
                smoke.center = CGPointMake(start.x - sway * .55, start.y - rise * .48);
                smoke.transform = CGAffineTransformRotate(CGAffineTransformMakeScale(1.25, 1.25), 2.9);
            }];
            [UIView addKeyframeWithRelativeStartTime:.5 relativeDuration:.5 animations:^{
                smoke.alpha = 0;
                smoke.center = CGPointMake(start.x + sway * .3, start.y - rise);
                smoke.transform = CGAffineTransformRotate(CGAffineTransformMakeScale(1.9, 1.9), 5.6);
            }];
        } completion:^(BOOL done) { [smoke removeFromSuperview]; }];
    }
}

- (void)clearHighlights {
    self.celebrationID++;
    [self removeFloodOverlay];
    self.floodDeferredWin = nil;
    self.floodWinPresented = YES;
    self.floodLines = nil;
    self.floodLinesStarted = NO;
    // A new spin, or a failed one, ends the celebration music; the
    // bonus song resumes if free spins remain.
    [self stopFloodMusic];
    for (UIView *smoke in [self.machineView.subviews copy])
        if (smoke.tag == 777) { [smoke.layer removeAllAnimations]; [smoke removeFromSuperview]; }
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
    if (self.floodView) {
        // Never over the blackout: ask again once the flood is gone.
        DMAfter(.6, ^{ if (self.view.window && !self.presentedViewController) [self showCoinStore]; });
        return;
    }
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
    [AVAudioSession.sharedInstance setActive:YES error:nil];
    self.players = [NSMutableDictionary dictionary];
    self.themePlayers = [NSMutableDictionary dictionary];
    self.themeLoading = [NSMutableSet set];
    // "cannon" resolves through the pb_ prefix to Plunder Bay's
    // pb_cannon sample, the same file that machine fires.
    for (NSString *name in @[@"whoosh", @"slot_reels", @"reel_stop", @"boom", @"bells", @"coins", @"bonus_song", @"cannon", @"pickaxe", @"cart"]) {
        NSURL *url = nil;
        for (NSString *prefix in @[@"dm_", @"pb_"]) {
            for (NSString *ext in @[@"mp3", @"caf"]) {
                NSString *file = [prefix stringByAppendingString:name];
                url = url ?: [NSBundle.mainBundle URLForResource:file withExtension:ext subdirectory:@"sounds"]
                          ?: [NSBundle.mainBundle URLForResource:file withExtension:ext];
            }
        }
        // Sounds with no bundled audio file ride as base64 text
        // (dm_pickaxe.mp3.b64 and dm_cart.mp3.b64 are the supplied
        // samples exactly as sent, untrimmed and at their original
        // pitch) and decode
        // here; the player then behaves like every other sound.
        NSData *data = nil;
        if (!url) {
            for (NSString *prefix in @[@"dm_", @"pb_"]) {
                NSString *file = [prefix stringByAppendingFormat:@"%@.mp3", name];
                NSURL *b64URL = [NSBundle.mainBundle URLForResource:file withExtension:@"b64" subdirectory:@"sounds"]
                    ?: [NSBundle.mainBundle URLForResource:file withExtension:@"b64"];
                NSString *b64 = b64URL ? [NSString stringWithContentsOfURL:b64URL
                    encoding:NSUTF8StringEncoding error:nil] : nil;
                if (b64) {
                    data = [[NSData alloc] initWithBase64EncodedString:b64
                        options:NSDataBase64DecodingIgnoreUnknownCharacters];
                    if (data) break;
                }
            }
        }
        AVAudioPlayer *player = url ? [[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil]
            : (data ? [[AVAudioPlayer alloc] initWithData:data error:nil] : nil);
        if (player) {
            // Scatter hits pitch this player up the pentatonic scale;
            // enableRate only takes effect when set before prepareToPlay.
            if ([name isEqualToString:@"boom"]) player.enableRate = YES;
            [player prepareToPlay];
            self.players[name] = player;
        }
    }
    // The big-win song Penny and Classic play, held for the flood
    // celebration. It lives in the players dictionary so stopAllSounds
    // and the sound setting silence it like every other sound here.
    NSURL *themeURL = [NSBundle.mainBundle URLForResource:@"brainrot-theme2" withExtension:@"mp3" subdirectory:@"sounds"]
        ?: [NSBundle.mainBundle URLForResource:@"brainrot-theme2" withExtension:@"mp3"];
    AVAudioPlayer *theme = themeURL ? [[AVAudioPlayer alloc] initWithContentsOfURL:themeURL error:nil] : nil;
    if (theme) {
        theme.delegate = self;
        theme.numberOfLoops = 0;
        theme.volume = .5;
        [theme prepareToPlay];
        self.players[@"brainrot_theme2"] = theme;
    }
}

#pragma mark - Theme music

// Two recorded diamond-mining tracks. Each entry starts the track that
// did not play last, and when a track ends the other takes over, so a
// long session hears both. They download once into Caches and play
// from disk after that; until the chosen track lands the machine is
// quiet rather than substituting another machine's music.
- (void)chooseThemeTrackIfNeeded {
    if (self.themeChosen) return;
    self.themeChosen = YES;
    NSNumber *last = [NSUserDefaults.standardUserDefaults objectForKey:kDMThemeIndexKey];
    self.themeIndex = last ? (MAX(0, last.integerValue) + 1) % (NSInteger)DMThemeURLs().count : 0;
    [NSUserDefaults.standardUserDefaults setInteger:self.themeIndex forKey:kDMThemeIndexKey];
}

- (NSURL *)themeCacheURLAtIndex:(NSInteger)index {
    NSURL *caches = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    return [caches URLByAppendingPathComponent:DMThemeURLs()[(NSUInteger)index].lastPathComponent];
}

- (BOOL)loadThemeTrackAtIndex:(NSInteger)index fromURL:(NSURL *)url {
    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil];
    if (!player || player.duration <= 5) return NO;
    player.delegate = self;
    player.numberOfLoops = 0;   // the delegate hands over to the other track
    player.volume = .28;
    [player prepareToPlay];
    self.themePlayers[@(index)] = player;
    if (index == self.themeIndex) [self syncMusic];
    return YES;
}

- (void)prepareThemeTracks {
    [self chooseThemeTrackIfNeeded];
    for (NSInteger index = 0; index < (NSInteger)DMThemeURLs().count; index++) {
        if (self.themePlayers[@(index)] || [self.themeLoading containsObject:@(index)]) continue;
        NSURL *cacheURL = [self themeCacheURLAtIndex:index];
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:cacheURL.path error:nil];
        if ([attrs[NSFileSize] unsignedLongLongValue] > 100000) {
            if ([self loadThemeTrackAtIndex:index fromURL:cacheURL]) continue;
            [[NSFileManager defaultManager] removeItemAtURL:cacheURL error:nil];
        }
        [self.themeLoading addObject:@(index)];
        __weak typeof(self) weakSelf = self;
        NSURLSessionDownloadTask *task = [[NSURLSession sharedSession]
            downloadTaskWithURL:[NSURL URLWithString:DMThemeURLs()[(NSUInteger)index]]
            completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;
                NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
                BOOL moved = NO;
                if (!error && location && (!http || http.statusCode == 200)) {
                    [[NSFileManager defaultManager] removeItemAtURL:cacheURL error:nil];
                    moved = [[NSFileManager defaultManager] moveItemAtURL:location toURL:cacheURL error:nil];
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self.themeLoading removeObject:@(index)];
                    // A bad download must not stay cached: delete it so
                    // the next entry retries instead of staying silent.
                    if (moved && [self loadThemeTrackAtIndex:index fromURL:cacheURL]) return;
                    if (moved) [[NSFileManager defaultManager] removeItemAtURL:cacheURL error:nil];
                    // The chosen track could not land; if the other one
                    // is already here, play it rather than staying quiet.
                    if (index == self.themeIndex) {
                        NSInteger other = 1 - index;
                        if (self.themePlayers[@(other)]) {
                            self.themeIndex = other;
                            [NSUserDefaults.standardUserDefaults setInteger:other forKey:kDMThemeIndexKey];
                            [self syncMusic];
                        }
                    }
                });
            }];
        [task resume];
    }
}

- (void)pauseThemeMusic {
    for (AVAudioPlayer *player in self.themePlayers.allValues) [player pause];
}

// The one place that decides what music plays: brainrot-theme2 owns a
// flood and its count-up, the bonus song owns free spins, and the
// diamond theme plays the rest of the time the machine is in front of
// the player with sound on. Pausing keeps each track's place, so
// returning from the bonus or the background resumes mid-track.
- (void)syncMusic {
    AVAudioPlayer *theme = self.themePlayers[@(self.themeIndex)];
    BOOL canPlay = BRSlotSoundEnabled() && self.view.window &&
        UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    if (!canPlay || self.floodView || self.players[@"brainrot_theme2"].isPlaying) {
        [self pauseThemeMusic];
        // Still fetch the tracks while the flood song plays, so the
        // theme is ready the moment it hands back.
        if (canPlay) [self prepareThemeTracks];
        return;
    }
    if (self.freeSpins > 0) {
        [self pauseThemeMusic];
        [self prepareThemeTracks];
        [self playSound:@"bonus_song" loop:YES volume:.32];
        return;
    }
    [self stopSound:@"bonus_song"];
    [self prepareThemeTracks];
    theme = self.themePlayers[@(self.themeIndex)];
    for (AVAudioPlayer *player in self.themePlayers.allValues)
        if (player != theme) [player pause];
    if (theme && !theme.isPlaying) [theme play];
}

// The flood's music: brainrot-theme2 from the moment the symbol starts
// growing, loud enough to be the moment, continuing through the
// count-up. It takes over from the bonus song, which resumes when the
// theme ends if free spins remain.
- (void)playFloodMusic {
    AVAudioPlayer *theme = self.players[@"brainrot_theme2"];
    BOOL canPlay = theme != nil && BRSlotSoundEnabled() && self.view.window &&
        UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    [self pauseThemeMusic];
    if (!canPlay) {
        // No flood song to take over with: the bonus song carries on.
        if (self.freeSpins > 0) [self playSound:@"bonus_song" loop:YES volume:.32];
        return;
    }
    [self stopSound:@"bonus_song"];
    [self playSound:@"brainrot_theme2" loop:NO volume:.5];
}

- (void)stopFloodMusic {
    [self.players[@"brainrot_theme2"] stop];
    [self syncMusic];
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    if (player == self.players[@"brainrot_theme2"]) {
        [self syncMusic];
        return;
    }
    // A theme track ended: hand over to the other one. If it has not
    // landed yet, replay the finished track rather than going silent;
    // its download hands over when it arrives, and if that download
    // fails the fallback in prepareThemeTracks switches back here.
    for (NSNumber *index in self.themePlayers.allKeys) {
        if (self.themePlayers[index] != player) continue;
        NSInteger finished = index.integerValue;
        NSInteger next = (finished + 1) % (NSInteger)DMThemeURLs().count;
        self.themeIndex = next;
        [NSUserDefaults.standardUserDefaults setInteger:next forKey:kDMThemeIndexKey];
        if (!self.themePlayers[@(next)]) {
            player.currentTime = 0;
            [player play];
        }
        [self syncMusic];
        return;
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
// The supplied diamond-mining scatter sting, bundled as base64 text
// like the symbol art (the snapshot push is text only) and decoded on
// first use. The first hit is the sample exactly as supplied, full
// length and original pitch; successive hits use pitch-shifted
// renders of that same sample at the pentatonic steps above it, all
// inside the same octave and all the same full length, so climbing
// never speeds the sting up or cuts its tail off. Pool players also
// live in the players dictionary, so stopAllSounds and the sound
// setting silence them like every other sound here. The old boom
// stays loaded as the fallback if the sting is ever missing from the
// bundle.
- (void)setupScatterPlayers {
    self.scatterPlayers = [NSMutableArray array];
    NSArray<NSString *> *files = @[@"dm_scatter.mp3", @"dm_scatter_s2.mp3",
        @"dm_scatter_s4.mp3", @"dm_scatter_s7.mp3", @"dm_scatter_s9.mp3"];
    NSData *original = nil;
    for (NSUInteger step = 0; step < files.count; step++) {
        NSURL *url = [NSBundle.mainBundle URLForResource:files[step] withExtension:@"b64" subdirectory:@"sounds"]
            ?: [NSBundle.mainBundle URLForResource:files[step] withExtension:@"b64"];
        NSString *b64 = url ? [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil] : nil;
        NSData *data = b64 ? [[NSData alloc] initWithBase64EncodedString:b64
            options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
        if (step == 0) original = data;
        // A missing shifted render falls back to the original sample at
        // its own pitch rather than going silent.
        data = data ?: original;
        NSMutableArray<AVAudioPlayer *> *pool = [NSMutableArray array];
        for (NSInteger i = 0; data && i < 2; i++) {
            AVAudioPlayer *sting = [[AVAudioPlayer alloc] initWithData:data error:nil];
            if (!sting) break;
            sting.numberOfLoops = 0;
            sting.volume = .7;
            [sting prepareToPlay];
            [pool addObject:sting];
            self.players[[NSString stringWithFormat:@"scatter%lu_%ld", (unsigned long)step, (long)i]] = sting;
        }
        [self.scatterPlayers addObject:pool];
    }
    if (!original) [self.scatterPlayers removeAllObjects];
}
// Each successive shaft scatter this spin rings the sting one major
// pentatonic step higher than the last (0, 2, 4, 7, 9 semitones),
// staying inside the sample's own octave: hits past the fifth hold
// the top step instead of climbing into the next octave.
- (void)playScatterHitAtStep:(NSInteger)step {
    if (!BRSlotSoundEnabled() || !self.view.window || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (!self.scatterPlayers) [self setupScatterPlayers];
    AVAudioPlayer *p = nil;
    NSArray<AVAudioPlayer *> *pool = self.scatterPlayers.count
        ? self.scatterPlayers[MIN(MAX(step, 0), (NSInteger)self.scatterPlayers.count - 1)] : nil;
    if (pool.count) {
        // Prefer a player that is not still ringing the previous hit.
        for (NSUInteger i = 0; i < pool.count; i++) {
            AVAudioPlayer *candidate = pool[(self.scatterPlayerIndex + i) % pool.count];
            if (!candidate.isPlaying) { p = candidate; break; }
        }
        p = p ?: pool[self.scatterPlayerIndex % pool.count];
        self.scatterPlayerIndex++;
        p.volume = .7;
    } else {
        p = self.players[@"boom"];
        if (!p) return;
        static const NSInteger scale[5] = { 0, 2, 4, 7, 9 };
        p.rate = powf(2.0f, (float)scale[MIN(MAX(step, 0), 4)] / 12.0f);
        p.volume = .35;
    }
    p.numberOfLoops = 0;
    p.currentTime = 0;
    [p play];
}
- (void)stopSound:(NSString *)name { [self.players[name] stop]; }
- (void)stopAllSounds { for (AVAudioPlayer *p in self.players.allValues) [p stop]; }
- (void)soundSettingChanged {
    if (!BRSlotSoundEnabled()) { [self stopAllSounds]; [self pauseThemeMusic]; return; }
    if (!self.view.window) return;
    if (self.floodView) [self playFloodMusic];
    else [self syncMusic];
}

@end
