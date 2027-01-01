// EZRewardsViewController.m
// EZCompleteUI v1.0
//
// Purpose:
//   See EZRewardsViewController.h.
//
// Changes from v0 (new file):
//   - Initial version.
//   - Campaign theme: gradient sky, falling snow and snow drift, translucent cards.
//     Read from campaign.theme {bgTop, bgBottom, card, snow}; no theme keeps the plain look.

#import "EZRewardsViewController.h"
#import "EZRewardsManager.h"
#import "EZTheme.h"

static NSDictionary *RVDict(id v) { return [v isKindOfClass:NSDictionary.class] ? v : nil; }
static NSArray *RVArray(id v) { return [v isKindOfClass:NSArray.class] ? v : nil; }
static NSString *RVString(id v) { return [v isKindOfClass:NSString.class] ? v : @""; }
static NSInteger RVInt(id v) { return [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 0; }
static BOOL RVBool(id v) { return [v respondsToSelector:@selector(boolValue)] && [v boolValue]; }

static NSString *RVFormat(NSInteger n) {
    static NSNumberFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [[NSNumberFormatter alloc] init];
        formatter.numberStyle = NSNumberFormatterDecimalStyle;
    });
    return [formatter stringFromNumber:@(n)] ?: [NSString stringWithFormat:@"%ld", (long)n];
}

static NSDate *RVParseDate(NSString *s) {
    if (s.length == 0) return nil;
    NSISO8601DateFormatter *withFraction = [[NSISO8601DateFormatter alloc] init];
    withFraction.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    NSDate *date = [withFraction dateFromString:s];
    if (date) return date;
    NSISO8601DateFormatter *plain = [[NSISO8601DateFormatter alloc] init];
    return [plain dateFromString:s];
}

@interface EZRewardsViewController ()
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, copy, nullable) NSString *errorMessage;
@property (nonatomic) BOOL loadedOnce;
@property (nonatomic, strong) CAGradientLayer *skyLayer;
@property (nonatomic, strong) CAShapeLayer *driftLayer;
@property (nonatomic, strong, nullable) CAEmitterLayer *snowLayer;
@property (nonatomic, strong, nullable) UIColor *themedCardColor;
@property (nonatomic, copy, nullable) NSString *appliedThemeKey;
@property (nonatomic, copy, nullable) NSString *activateMessage;
@end

@implementation EZRewardsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedStringWithDefaultValue(@"EZRewards.Title", nil, NSBundle.mainBundle, @"Rewards", nil);
    self.view.backgroundColor = EZTheme.backgroundColor;
    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                           target:self action:@selector(doneTapped)];
    done.tintColor = EZTheme.goldColor;
    self.navigationItem.rightBarButtonItem = done;
    UINavigationBarAppearance *appearance = [[UINavigationBarAppearance alloc] init];
    [appearance configureWithOpaqueBackground];
    appearance.backgroundColor = EZTheme.backgroundColor;
    appearance.titleTextAttributes = @{NSForegroundColorAttributeName: EZTheme.primaryTextColor};
    self.navigationItem.standardAppearance = appearance;
    self.navigationItem.scrollEdgeAppearance = appearance;

    // Themed background layers sit under everything and stay hidden until a campaign supplies a theme.
    self.skyLayer = [CAGradientLayer layer];
    self.skyLayer.startPoint = CGPointMake(0.5, 0);
    self.skyLayer.endPoint = CGPointMake(0.5, 1);
    self.skyLayer.hidden = YES;
    [self.view.layer insertSublayer:self.skyLayer atIndex:0];
    self.driftLayer = [CAShapeLayer layer];
    self.driftLayer.fillColor = [UIColor colorWithWhite:1 alpha:0.2].CGColor;
    self.driftLayer.hidden = YES;
    [self.view.layer insertSublayer:self.driftLayer above:self.skyLayer];

    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.backgroundColor = UIColor.clearColor;
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.alwaysBounceVertical = YES;
    [self.view addSubview:self.scrollView];

    self.stack = [[UIStackView alloc] init];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = 14;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:self.stack];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.color = EZTheme.goldColor;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.spinner.hidesWhenStopped = YES;
    [self.view addSubview:self.spinner];

    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.stack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:16],
        [self.stack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-32],
        [self.stack.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:16],
        [self.stack.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-16],
        [self.spinner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.spinner.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
    ]];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(rewardsChanged)
                                                 name:EZRewardsDidUpdateNotification object:nil];
    [self rebuild];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    self.skyLayer.frame = bounds;
    if (self.snowLayer) [EZRewardsManager sizeSnowEmitter:self.snowLayer toBounds:bounds];
    // A soft rolling snow drift along the bottom edge.
    CGFloat w = CGRectGetWidth(bounds), h = CGRectGetHeight(bounds);
    UIBezierPath *drift = [UIBezierPath bezierPath];
    [drift moveToPoint:CGPointMake(0, h)];
    [drift addLineToPoint:CGPointMake(0, h - 46)];
    [drift addCurveToPoint:CGPointMake(w * 0.5, h - 40) controlPoint1:CGPointMake(w * 0.18, h - 74) controlPoint2:CGPointMake(w * 0.34, h - 24)];
    [drift addCurveToPoint:CGPointMake(w, h - 52) controlPoint1:CGPointMake(w * 0.68, h - 58) controlPoint2:CGPointMake(w * 0.86, h - 78)];
    [drift addLineToPoint:CGPointMake(w, h)];
    [drift closePath];
    self.driftLayer.path = drift.CGPath;
}

/// Applies campaign.theme once per distinct theme: gradient sky, snowfall and card tint.
- (void)applyThemeForCampaign:(NSDictionary *)campaign {
    NSDictionary *theme = RVDict(campaign[@"theme"]);
    NSString *key = theme ? [NSString stringWithFormat:@"%@|%@|%@|%@", RVString(theme[@"bgTop"]), RVString(theme[@"bgBottom"]),
                             RVString(theme[@"card"]), RVBool(theme[@"snow"]) ? @"snow" : @""] : @"";
    if ([key isEqualToString:self.appliedThemeKey ?: @""] && self.appliedThemeKey) return;
    self.appliedThemeKey = key;

    UINavigationBarAppearance *appearance = [[UINavigationBarAppearance alloc] init];
    [appearance configureWithOpaqueBackground];
    appearance.titleTextAttributes = @{NSForegroundColorAttributeName: EZTheme.primaryTextColor};
    if (!theme) {
        self.skyLayer.hidden = YES;
        self.driftLayer.hidden = YES;
        [self.snowLayer removeFromSuperlayer];
        self.snowLayer = nil;
        self.themedCardColor = nil;
        self.view.backgroundColor = EZTheme.backgroundColor;
        appearance.backgroundColor = EZTheme.backgroundColor;
    } else {
        UIColor *top = [EZRewardsManager colorFromHex:RVString(theme[@"bgTop"]) fallback:EZTheme.backgroundColor];
        UIColor *bottom = [EZRewardsManager colorFromHex:RVString(theme[@"bgBottom"]) fallback:top];
        self.view.backgroundColor = top;
        self.skyLayer.colors = @[(id)top.CGColor, (id)bottom.CGColor];
        self.skyLayer.hidden = NO;
        self.driftLayer.hidden = !RVBool(theme[@"snow"]);
        UIColor *card = [EZRewardsManager colorFromHex:RVString(theme[@"card"]) fallback:EZTheme.cardColor];
        self.themedCardColor = [card colorWithAlphaComponent:0.78];
        appearance.backgroundColor = top;
        [self.snowLayer removeFromSuperlayer];
        self.snowLayer = nil;
        if (RVBool(theme[@"snow"])) {
            self.snowLayer = [EZRewardsManager snowEmitterLayer];
            [self.view.layer insertSublayer:self.snowLayer above:self.driftLayer];
            [EZRewardsManager sizeSnowEmitter:self.snowLayer toBounds:self.view.bounds];
        }
    }
    self.navigationItem.standardAppearance = appearance;
    self.navigationItem.scrollEdgeAppearance = appearance;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!EZRewardsManager.shared.latest) [self.spinner startAnimating];
    [EZRewardsManager.shared syncNow:^(NSDictionary *json, NSString *errorMessage) {
        self.loadedOnce = YES;
        self.errorMessage = errorMessage;
        [self.spinner stopAnimating];
        [self rebuild];
    }];
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }

- (void)doneTapped { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)rewardsChanged { [self rebuild]; }

#pragma mark - Building blocks

- (UILabel *)labelWithText:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.textColor = color;
    label.numberOfLines = 0;
    return label;
}

- (UIView *)cardContaining:(UIView *)content {
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = self.themedCardColor ?: EZTheme.cardColor;
    card.layer.cornerRadius = 12;
    card.layer.borderWidth = 1;
    card.layer.borderColor = (self.themedCardColor ? [UIColor colorWithRed:0.56 green:0.83 blue:0.96 alpha:0.35] : EZTheme.hairlineColor).CGColor;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
    ]];
    return card;
}

- (UILabel *)sectionTitle:(NSString *)text {
    return [self labelWithText:text size:13 weight:UIFontWeightSemibold color:EZTheme.secondaryTextColor];
}

- (NSString *)rewardTextForReward:(NSDictionary *)reward catalog:(NSDictionary *)catalog {
    return [EZRewardsManager rewardTextForReward:reward catalog:catalog];
}

#pragma mark - Sections

- (UIView *)headerForCampaign:(NSDictionary *)campaign {
    UIStackView *box = [[UIStackView alloc] init];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 4;
    [box addArrangedSubview:[self labelWithText:RVString(campaign[@"name"]) size:26 weight:UIFontWeightBold color:EZTheme.primaryTextColor]];
    NSString *tagline = RVString(campaign[@"tagline"]);
    if (tagline.length) [box addArrangedSubview:[self labelWithText:tagline size:15 weight:UIFontWeightRegular color:EZTheme.secondaryTextColor]];
    NSDate *ends = RVParseDate(RVString(campaign[@"ends_at"]));
    if (ends) {
        NSInteger days = (NSInteger)ceil([ends timeIntervalSinceNow] / 86400.0);
        NSString *text = days <= 1 ? @"Ends today or tomorrow" : [NSString stringWithFormat:@"Ends in %ld days", (long)days];
        [box addArrangedSubview:[self labelWithText:text size:13 weight:UIFontWeightMedium color:EZTheme.goldColor]];
    }
    // Snowman and evergreen beside the header text, only when the
    // campaign theme has snow (Winter Market), so other campaigns
    // keep the plain header.
    NSDictionary *theme = RVDict(campaign[@"theme"]);
    if (RVBool(theme[@"snow"])) {
        UILabel *art = [[UILabel alloc] init];
        art.text = @"\u26C4\uFE0F\U0001F332";
        art.font = [UIFont systemFontOfSize:64];
        art.textAlignment = NSTextAlignmentRight;
        [art setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[box, art]];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.alignment = UIStackViewAlignmentCenter;
        row.spacing = 8;
        return row;
    }
    return box;
}

- (UIView *)walletRowForStatus:(NSDictionary *)status {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 12;
    row.distribution = UIStackViewDistributionFillEqually;
    NSArray *pairs = @[@[@"Coins", RVFormat(RVInt(status[@"balance"]))],
                       @[@"Rounds", RVFormat(RVInt(status[@"rounds"]))],
                       @[@"Wagered", RVFormat(RVInt(status[@"wagered"]))]];
    for (NSArray *pair in pairs) {
        UIStackView *box = [[UIStackView alloc] init];
        box.axis = UILayoutConstraintAxisVertical;
        box.spacing = 2;
        [box addArrangedSubview:[self labelWithText:pair[1] size:20 weight:UIFontWeightBold color:EZTheme.goldColor]];
        [box addArrangedSubview:[self labelWithText:pair[0] size:12 weight:UIFontWeightRegular color:EZTheme.secondaryTextColor]];
        [row addArrangedSubview:box];
    }
    return [self cardContaining:row];
}

- (UIView *)collectionForItems:(NSArray *)items {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 10;
    row.distribution = UIStackViewDistributionFillEqually;
    for (id entry in items) {
        NSDictionary *item = RVDict(entry);
        if (!item) continue;
        UIImage *symbol = [UIImage systemImageNamed:RVString(item[@"symbol"])] ?: [UIImage systemImageNamed:@"circle.fill"];
        UIImageView *icon = [[UIImageView alloc] initWithImage:[symbol imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
        icon.tintColor = [EZRewardsManager colorFromHex:RVString(item[@"color"]) fallback:EZTheme.goldColor];
        icon.contentMode = UIViewContentModeScaleAspectFit;
        [icon.heightAnchor constraintEqualToConstant:34].active = YES;

        UIStackView *box = [[UIStackView alloc] init];
        box.axis = UILayoutConstraintAxisVertical;
        box.alignment = UIStackViewAlignmentCenter;
        box.spacing = 3;
        [box addArrangedSubview:icon];
        [box addArrangedSubview:[self labelWithText:RVFormat(RVInt(item[@"count"])) size:20 weight:UIFontWeightBold color:EZTheme.primaryTextColor]];
        UILabel *name = [self labelWithText:RVString(item[@"name"]) size:12 weight:UIFontWeightMedium color:EZTheme.secondaryTextColor];
        name.textAlignment = NSTextAlignmentCenter;
        [box addArrangedSubview:name];
        UILabel *rarity = [self labelWithText:RVString(item[@"rarity"]).uppercaseString size:10 weight:UIFontWeightSemibold color:EZTheme.goldColor];
        rarity.textAlignment = NSTextAlignmentCenter;
        [box addArrangedSubview:rarity];
        box.isAccessibilityElement = YES;
        box.accessibilityLabel = [NSString stringWithFormat:NSLocalizedString(@"EZRewards.LdCollected", nil), RVString(item[@"name"]), RVString(item[@"rarity"]), (long)RVInt(item[@"count"])];
        [row addArrangedSubview:box];
    }
    return [self cardContaining:row];
}

/// Shown only when the server marks an item spendable: snowflakes can
/// cover AI features when the player is short on coins, at the rate the
/// server reports in snowflake_redeem (4 snowflakes = 1 coin).
- (UIView *)snowflakeRedeemNoteForStatus:(NSDictionary *)status {
    BOOL spendable = NO;
    for (id entry in RVArray(status[@"items"])) {
        NSDictionary *item = RVDict(entry);
        if (item && RVBool(item[@"spendable"])) { spendable = YES; break; }
    }
    if (!spendable) return nil;
    NSDictionary *redeem = RVDict(status[@"snowflake_redeem"]);
    NSInteger rate = [redeem[@"rate"] isKindOfClass:NSNumber.class] && RVInt(redeem[@"rate"]) > 0
        ? RVInt(redeem[@"rate"]) : 4;
    UIImage *flake = [UIImage systemImageNamed:@"snowflake"
                            withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightBold]];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[flake imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    icon.tintColor = [UIColor colorWithRed:0.56 green:0.83 blue:0.96 alpha:1];
    icon.contentMode = UIViewContentModeScaleAspectFit;
    [icon.widthAnchor constraintEqualToConstant:30].active = YES;
    [icon setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UILabel *note = [self labelWithText:[NSString stringWithFormat:
                        NSLocalizedString(@"EZRewards.SnowRedeem.RewardsNote", nil), (long)rate]
                                   size:14 weight:UIFontWeightMedium color:EZTheme.primaryTextColor];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[icon, note]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    return [self cardContaining:row];
}

- (UIView *)announcementsToggleRow {
    UIStackView *texts = [[UIStackView alloc] init];
    texts.axis = UILayoutConstraintAxisVertical;
    texts.spacing = 2;
    [texts addArrangedSubview:[self labelWithText:NSLocalizedString(@"EZRewards.ItemFoundAnnouncements", nil)
                                             size:16 weight:UIFontWeightSemibold color:EZTheme.primaryTextColor]];
    [texts addArrangedSubview:[self labelWithText:NSLocalizedString(@"EZRewards.CelebrationCardsWhenItemsDrop", nil)
                                             size:13 weight:UIFontWeightRegular color:EZTheme.secondaryTextColor]];
    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = EZRewardsManager.shared.itemAnnouncementsEnabled;
    toggle.onTintColor = EZTheme.goldColor;
    toggle.accessibilityLabel = NSLocalizedString(@"EZRewards.ItemFoundAnnouncements", nil);
    [toggle addTarget:self action:@selector(announcementsToggleChanged:) forControlEvents:UIControlEventValueChanged];
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 12;
    row.alignment = UIStackViewAlignmentCenter;
    [row addArrangedSubview:texts];
    [row addArrangedSubview:toggle];
    return [self cardContaining:row];
}

- (void)announcementsToggleChanged:(UISwitch *)toggle {
    EZRewardsManager.shared.itemAnnouncementsEnabled = toggle.on;
}

- (UIView *)boostsForStatus:(NSDictionary *)status {
    NSDictionary *boosts = RVDict(status[@"boosts"]);
    NSDictionary *catalog = RVDict(status[@"boost_catalog"]);
    NSArray *inventory = RVArray(status[@"boost_inventory"]) ?: @[];
    UIStackView *list = [[UIStackView alloc] init];
    list.axis = UILayoutConstraintAxisVertical;
    list.spacing = 10;
    NSInteger shown = 0;
    // Running boosts first, with time left.
    for (NSString *key in [boosts.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDate *ends = RVParseDate(RVString(boosts[key]));
        if (!ends || [ends timeIntervalSinceNow] <= 0) continue;
        NSInteger minutes = MAX(1, (NSInteger)ceil([ends timeIntervalSinceNow] / 60.0));
        NSDictionary *info = RVDict(catalog[key]);
        UIStackView *line = [[UIStackView alloc] init];
        line.axis = UILayoutConstraintAxisVertical;
        line.spacing = 1;
        NSString *name = RVString(info[@"name"]).length ? RVString(info[@"name"]) : key;
        [line addArrangedSubview:[self labelWithText:[NSString stringWithFormat:NSLocalizedString(@"EZRewards.MinLeft", nil), name, (long)minutes]
                                                size:15 weight:UIFontWeightSemibold color:EZTheme.goldColor]];
        [line addArrangedSubview:[self labelWithText:RVString(info[@"desc"]) size:13 weight:UIFontWeightRegular color:EZTheme.secondaryTextColor]];
        [list addArrangedSubview:line];
        shown++;
    }
    // Owned charms wait here until the player activates one.
    for (id entry in inventory) {
        NSDictionary *charm = RVDict(entry);
        if (!charm) continue;
        NSString *type = RVString(charm[@"type"]);
        NSInteger seconds = RVInt(charm[@"seconds"]);
        NSInteger count = RVInt(charm[@"count"]);
        if (type.length == 0 || seconds <= 0 || count <= 0) continue;
        NSDictionary *info = RVDict(catalog[type]);
        NSString *name = RVString(info[@"name"]).length ? RVString(info[@"name"]) : type;
        UIStackView *row = [[UIStackView alloc] init];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.spacing = 10;
        row.alignment = UIStackViewAlignmentCenter;
        UIStackView *text = [[UIStackView alloc] init];
        text.axis = UILayoutConstraintAxisVertical;
        text.spacing = 1;
        NSInteger minutes = MAX(1, seconds / 60);
        [text addArrangedSubview:[self labelWithText:[NSString stringWithFormat:NSLocalizedString(@"EZRewards.CharmRow", nil), name, (long)minutes, (long)count]
                                                size:15 weight:UIFontWeightSemibold color:EZTheme.primaryTextColor]];
        if (RVString(info[@"desc"]).length) {
            [text addArrangedSubview:[self labelWithText:RVString(info[@"desc"]) size:13 weight:UIFontWeightRegular color:EZTheme.secondaryTextColor]];
        }
        [row addArrangedSubview:text];
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:NSLocalizedStringWithDefaultValue(@"EZRewards.Activate", nil, NSBundle.mainBundle, @"Activate", nil) forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        [button setTitleColor:EZTheme.backgroundColor forState:UIControlStateNormal];
        button.backgroundColor = EZTheme.goldColor;
        button.layer.cornerRadius = 10;
        button.contentEdgeInsets = UIEdgeInsetsMake(8, 16, 8, 16);
        [button setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [button setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        __weak typeof(self) weakSelf = self;
        __weak UIButton *weakButton = button;
        [button addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            weakButton.enabled = NO;
            [EZRewardsManager.shared activateBoostType:type seconds:seconds completion:^(NSDictionary *json, NSString *errorMessage) {
                weakSelf.activateMessage = errorMessage;
                if (errorMessage) {
                    weakButton.enabled = YES;
                    [weakSelf rebuild];
                    [EZRewardsManager.shared syncNow:nil];
                } else {
                    UINotificationFeedbackGenerator *haptic = [[UINotificationFeedbackGenerator alloc] init];
                    [haptic notificationOccurred:UINotificationFeedbackTypeSuccess];
                }
            }];
        }] forControlEvents:UIControlEventTouchUpInside];
        [row addArrangedSubview:button];
        [list addArrangedSubview:row];
        shown++;
    }
    if (self.activateMessage.length) {
        [list addArrangedSubview:[self labelWithText:self.activateMessage size:13 weight:UIFontWeightMedium color:EZTheme.goldColor]];
    }
    if (shown == 0) {
        [list addArrangedSubview:[self labelWithText:NSLocalizedString(@"EZRewards.NoCharmsYet", nil) size:14 weight:UIFontWeightRegular color:EZTheme.secondaryTextColor]];
    }
    return [self cardContaining:list];
}

- (UIView *)taskCard:(NSDictionary *)task catalog:(NSDictionary *)catalog {
    NSInteger target = MAX(1, RVInt(task[@"target"]));
    NSInteger progress = RVInt(task[@"progress"]);
    BOOL claimed = [task[@"claimed"] respondsToSelector:@selector(boolValue)] && [task[@"claimed"] boolValue];
    BOOL ready = [task[@"ready"] respondsToSelector:@selector(boolValue)] && [task[@"ready"] boolValue];

    UIStackView *box = [[UIStackView alloc] init];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 8;

    UIStackView *top = [[UIStackView alloc] init];
    top.axis = UILayoutConstraintAxisHorizontal;
    top.spacing = 8;
    top.alignment = UIStackViewAlignmentFirstBaseline;
    NSString *taskTitle = [RVString(task[@"id"]) isEqualToString:@"likes10"]
        ? NSLocalizedStringWithDefaultValue(@"EZRewards.Give10Likes", nil, NSBundle.mainBundle, @"Give 10 likes", nil)
        : ([RVString(task[@"id"]) isEqualToString:@"l3_win50k"]
            ? NSLocalizedStringWithDefaultValue(@"EZRewards.WinOver50000", nil, NSBundle.mainBundle, @"Win over 50,000 coins", nil)
            : ([RVString(task[@"id"]) isEqualToString:@"l3_wager100k"]
                ? NSLocalizedStringWithDefaultValue(@"EZRewards.Wager100000", nil, NSBundle.mainBundle, @"Wager 100,000 coins in total", nil)
                : RVString(task[@"title"])));
    UILabel *title = [self labelWithText:taskTitle size:15 weight:UIFontWeightSemibold
                                   color:claimed ? EZTheme.secondaryTextColor : EZTheme.primaryTextColor];
    UILabel *count = [self labelWithText:[NSString stringWithFormat:@"%@ / %@", RVFormat(progress), RVFormat(target)]
                                    size:13 weight:UIFontWeightMedium color:EZTheme.secondaryTextColor];
    [count setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [count setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [top addArrangedSubview:title];
    [top addArrangedSubview:count];
    [box addArrangedSubview:top];

    UIProgressView *bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    bar.progressTintColor = EZTheme.goldColor;
    bar.trackTintColor = [UIColor colorWithWhite:1 alpha:0.12];
    bar.progress = MIN(1.0f, (float)progress / (float)target);
    [box addArrangedSubview:bar];

    NSString *rewardText = [self rewardTextForReward:RVDict(task[@"reward"]) catalog:catalog];
    if (rewardText.length) {
        [box addArrangedSubview:[self labelWithText:rewardText size:13 weight:UIFontWeightRegular color:EZTheme.secondaryTextColor]];
    }

    if (ready) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:NSLocalizedStringWithDefaultValue(@"EZRewards.Claim", nil, NSBundle.mainBundle, @"Claim reward", nil) forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        [button setTitleColor:EZTheme.backgroundColor forState:UIControlStateNormal];
        button.backgroundColor = EZTheme.goldColor;
        button.layer.cornerRadius = 10;
        [button.heightAnchor constraintEqualToConstant:40].active = YES;
        NSString *taskId = RVString(task[@"id"]);
        NSDictionary *reward = RVDict(task[@"reward"]);
        __weak typeof(self) weakSelf = self;
        __weak UIButton *weakButton = button;
        [button addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            weakButton.enabled = NO;
            [EZRewardsManager.shared claimTask:taskId completion:^(NSDictionary *json, NSString *errorMessage) {
                if (errorMessage) {
                    weakButton.enabled = YES;
                    [weakSelf showMessage:errorMessage];
                    [EZRewardsManager.shared syncNow:nil];
                } else {
                    [EZRewardsManager.shared showCoinPotCelebrationForReward:reward];
                    UINotificationFeedbackGenerator *haptic = [[UINotificationFeedbackGenerator alloc] init];
                    [haptic notificationOccurred:UINotificationFeedbackTypeSuccess];
                }
            }];
        }] forControlEvents:UIControlEventTouchUpInside];
        [box addArrangedSubview:button];
    } else if (claimed) {
        [box addArrangedSubview:[self labelWithText:NSLocalizedString(@"EZRewards.Claimed", nil) size:13 weight:UIFontWeightSemibold color:EZTheme.secondaryTextColor]];
    }
    UIView *card = [self cardContaining:box];
    card.alpha = claimed ? 0.6 : 1.0;
    return card;
}

- (void)showMessage:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Rebuild

- (void)rebuild {
    for (UIView *view in [self.stack.arrangedSubviews copy]) {
        [self.stack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NSDictionary *status = EZRewardsManager.shared.latest;
    NSDictionary *campaign = RVDict(status[@"campaign"]);
    if (!campaign) {
        NSString *text = self.errorMessage ?: (self.loadedOnce ? NSLocalizedString(@"EZRewards.NoEventIsRunningRightNow", nil) : @"");
        if (text.length) [self.stack addArrangedSubview:[self labelWithText:text size:16 weight:UIFontWeightMedium color:EZTheme.secondaryTextColor]];
        return;
    }
    [self applyThemeForCampaign:campaign];
    NSDictionary *catalog = RVDict(status[@"boost_catalog"]);
    [self.stack addArrangedSubview:[self headerForCampaign:campaign]];
    [self.stack addArrangedSubview:[self walletRowForStatus:status]];
    [self.stack addArrangedSubview:[self sectionTitle:NSLocalizedString(@"EZRewards.Collection", nil)]];
    [self.stack addArrangedSubview:[self collectionForItems:RVArray(status[@"items"]) ?: @[]]];
    UIView *snowflakeNote = [self snowflakeRedeemNoteForStatus:status];
    if (snowflakeNote) [self.stack addArrangedSubview:snowflakeNote];
    [self.stack addArrangedSubview:[self announcementsToggleRow]];
    [self.stack addArrangedSubview:[self sectionTitle:NSLocalizedString(@"EZRewards.Boosts", nil)]];
    [self.stack addArrangedSubview:[self boostsForStatus:status]];
    NSInteger tier = RVInt(status[@"tier"]);
    [self.stack addArrangedSubview:[self sectionTitle:tier > 1 ? [NSString stringWithFormat:NSLocalizedString(@"EZRewards.TasksTierLd", nil), (long)tier] : NSLocalizedString(@"EZRewards.Tasks", nil)]];
    NSMutableArray *tasks = [NSMutableArray array];
    for (id entry in RVArray(status[@"tasks"])) if (RVDict(entry)) [tasks addObject:entry];
    // Ready first, open next, claimed last; the server's order breaks ties.
    [tasks sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger ra = ([a[@"ready"] respondsToSelector:@selector(boolValue)] && [a[@"ready"] boolValue]) ? 0 : (([a[@"claimed"] respondsToSelector:@selector(boolValue)] && [a[@"claimed"] boolValue]) ? 2 : 1);
        NSInteger rb = ([b[@"ready"] respondsToSelector:@selector(boolValue)] && [b[@"ready"] boolValue]) ? 0 : (([b[@"claimed"] respondsToSelector:@selector(boolValue)] && [b[@"claimed"] boolValue]) ? 2 : 1);
        return ra < rb ? NSOrderedAscending : (ra > rb ? NSOrderedDescending : NSOrderedSame);
    }];
    NSDictionary *likesTask = nil;
    NSDictionary *bigWinTask = nil;
    NSDictionary *wagerTask = nil;
    for (NSDictionary *task in tasks) {
        if ([RVString(task[@"id"]) isEqualToString:@"likes10"]) { likesTask = task; continue; }
        if ([RVString(task[@"id"]) isEqualToString:@"l3_win50k"]) { bigWinTask = task; continue; }
        if ([RVString(task[@"id"]) isEqualToString:@"l3_wager100k"]) { wagerTask = task; continue; }
        [self.stack addArrangedSubview:[self taskCard:task catalog:catalog]];
    }
    // Level 3 group: at tier 3 the header above already names it,
    // so no second identical header. Below tier 3 the header is
    // marked locked so the group does not read as already open.
    // A claimable Level 3 task comes before the static referral
    // and share cards instead of being buried under them.
    if (tier < 3) {
        NSString *tier3Title = [NSString stringWithFormat:
            NSLocalizedString(@"EZRewards.TasksTierLd", nil), (long)3];
        [self.stack addArrangedSubview:[self sectionTitle:
            [@"🔒 " stringByAppendingString:tier3Title]]];
    }
    NSMutableArray *level3Tasks = [NSMutableArray array];
    if (likesTask) [level3Tasks addObject:likesTask];
    if (bigWinTask) [level3Tasks addObject:bigWinTask];
    if (wagerTask) [level3Tasks addObject:wagerTask];
    for (NSDictionary *task in level3Tasks) {
        if (RVBool(task[@"ready"])) {
            [self.stack addArrangedSubview:[self taskCard:task catalog:catalog]];
        }
    }
    [self.stack addArrangedSubview:[self cardContaining:[self labelWithText:NSLocalizedString(@"EZSettings.FriendsWhoSignUpWithYour", nil) size:14 weight:UIFontWeightRegular color:EZTheme.secondaryTextColor]]];
    [self.stack addArrangedSubview:[self cardContaining:[self labelWithText:NSLocalizedStringWithDefaultValue(@"EZRewards.ShareWinReward", nil, NSBundle.mainBundle, @"Share a big win on the website: your first approved share earns 25 coins, a 5-minute lucky charm, and a likes-received powerup.", nil) size:14 weight:UIFontWeightRegular color:EZTheme.secondaryTextColor]]];
    for (NSDictionary *task in level3Tasks) {
        if (!RVBool(task[@"ready"])) {
            [self.stack addArrangedSubview:[self taskCard:task catalog:catalog]];
        }
    }
    NSInteger locked = RVInt(status[@"locked_count"]);
    if (locked > 0) {
        UILabel *note = [self labelWithText:[NSString stringWithFormat:@"%ld more task%@ unlock when you finish these.", (long)locked, locked == 1 ? @"" : @"s"]
                                       size:13 weight:UIFontWeightMedium color:EZTheme.goldColor];
        note.textAlignment = NSTextAlignmentCenter;
        [self.stack addArrangedSubview:note];
    }
}

@end
