// EZRewardsViewController.m
// EZCompleteUI v1.0
//
// Purpose:
//   See EZRewardsViewController.h.
//
// Changes from v0 (new file):
//   - Initial version.

#import "EZRewardsViewController.h"
#import "EZRewardsManager.h"
#import "EZTheme.h"

static NSDictionary *RVDict(id v) { return [v isKindOfClass:NSDictionary.class] ? v : nil; }
static NSArray *RVArray(id v) { return [v isKindOfClass:NSArray.class] ? v : nil; }
static NSString *RVString(id v) { return [v isKindOfClass:NSString.class] ? v : @""; }
static NSInteger RVInt(id v) { return [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 0; }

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

    self.scrollView = [[UIScrollView alloc] init];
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
    card.backgroundColor = EZTheme.cardColor;
    card.layer.cornerRadius = 12;
    card.layer.borderWidth = 1;
    card.layer.borderColor = EZTheme.hairlineColor.CGColor;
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
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (RVInt(reward[@"coins"]) > 0) [parts addObject:[NSString stringWithFormat:@"%@ coins", RVFormat(RVInt(reward[@"coins"]))]];
    NSDictionary *packs = RVDict(reward[@"packs"]);
    if (RVInt(packs[@"giving"]) > 0) [parts addObject:[NSString stringWithFormat:@"%ld giving like pack%@", (long)RVInt(packs[@"giving"]), RVInt(packs[@"giving"]) == 1 ? @"" : @"s"]];
    if (RVInt(packs[@"receiving"]) > 0) [parts addObject:[NSString stringWithFormat:@"%ld receiving like pack%@", (long)RVInt(packs[@"receiving"]), RVInt(packs[@"receiving"]) == 1 ? @"" : @"s"]];
    NSDictionary *boosts = RVDict(reward[@"boost"]);
    for (NSString *key in [boosts.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *name = RVString(RVDict(catalog[key])[@"name"]);
        NSInteger minutes = MAX(1, RVInt(boosts[key]) / 60);
        [parts addObject:[NSString stringWithFormat:@"%@ for %ld min", name.length ? name : key, (long)minutes]];
    }
    return [parts componentsJoinedByString:@"  ·  "];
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
        box.accessibilityLabel = [NSString stringWithFormat:@"%@, %@, %ld collected", RVString(item[@"name"]), RVString(item[@"rarity"]), (long)RVInt(item[@"count"])];
        [row addArrangedSubview:box];
    }
    return [self cardContaining:row];
}

- (UIView *)boostsForStatus:(NSDictionary *)status {
    NSDictionary *boosts = RVDict(status[@"boosts"]);
    NSDictionary *catalog = RVDict(status[@"boost_catalog"]);
    UIStackView *list = [[UIStackView alloc] init];
    list.axis = UILayoutConstraintAxisVertical;
    list.spacing = 8;
    NSInteger shown = 0;
    for (NSString *key in [boosts.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDate *ends = RVParseDate(RVString(boosts[key]));
        if (!ends || [ends timeIntervalSinceNow] <= 0) continue;
        NSInteger minutes = MAX(1, (NSInteger)ceil([ends timeIntervalSinceNow] / 60.0));
        NSDictionary *info = RVDict(catalog[key]);
        UIStackView *line = [[UIStackView alloc] init];
        line.axis = UILayoutConstraintAxisVertical;
        line.spacing = 1;
        [line addArrangedSubview:[self labelWithText:[NSString stringWithFormat:@"%@  ·  %ld min left", RVString(info[@"name"]).length ? RVString(info[@"name"]) : key, (long)minutes]
                                                size:15 weight:UIFontWeightSemibold color:EZTheme.goldColor]];
        [line addArrangedSubview:[self labelWithText:RVString(info[@"desc"]) size:13 weight:UIFontWeightRegular color:EZTheme.secondaryTextColor]];
        [list addArrangedSubview:line];
        shown++;
    }
    if (shown == 0) {
        [list addArrangedSubview:[self labelWithText:@"No boosts running. Finish tasks to earn them." size:14 weight:UIFontWeightRegular color:EZTheme.secondaryTextColor]];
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
    UILabel *title = [self labelWithText:RVString(task[@"title"]) size:15 weight:UIFontWeightSemibold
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
                    UINotificationFeedbackGenerator *haptic = [[UINotificationFeedbackGenerator alloc] init];
                    [haptic notificationOccurred:UINotificationFeedbackTypeSuccess];
                }
            }];
        }] forControlEvents:UIControlEventTouchUpInside];
        [box addArrangedSubview:button];
    } else if (claimed) {
        [box addArrangedSubview:[self labelWithText:@"Claimed" size:13 weight:UIFontWeightSemibold color:EZTheme.secondaryTextColor]];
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
        NSString *text = self.errorMessage ?: (self.loadedOnce ? @"No event is running right now. Check back soon." : @"");
        if (text.length) [self.stack addArrangedSubview:[self labelWithText:text size:16 weight:UIFontWeightMedium color:EZTheme.secondaryTextColor]];
        return;
    }
    NSDictionary *catalog = RVDict(status[@"boost_catalog"]);
    [self.stack addArrangedSubview:[self headerForCampaign:campaign]];
    [self.stack addArrangedSubview:[self walletRowForStatus:status]];
    [self.stack addArrangedSubview:[self sectionTitle:@"COLLECTION"]];
    [self.stack addArrangedSubview:[self collectionForItems:RVArray(status[@"items"]) ?: @[]]];
    [self.stack addArrangedSubview:[self sectionTitle:@"BOOSTS"]];
    [self.stack addArrangedSubview:[self boostsForStatus:status]];
    [self.stack addArrangedSubview:[self sectionTitle:@"TASKS"]];
    NSMutableArray *tasks = [NSMutableArray array];
    for (id entry in RVArray(status[@"tasks"])) if (RVDict(entry)) [tasks addObject:entry];
    // Ready first, open next, claimed last; the server's order breaks ties.
    [tasks sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger ra = ([a[@"ready"] respondsToSelector:@selector(boolValue)] && [a[@"ready"] boolValue]) ? 0 : (([a[@"claimed"] respondsToSelector:@selector(boolValue)] && [a[@"claimed"] boolValue]) ? 2 : 1);
        NSInteger rb = ([b[@"ready"] respondsToSelector:@selector(boolValue)] && [b[@"ready"] boolValue]) ? 0 : (([b[@"claimed"] respondsToSelector:@selector(boolValue)] && [b[@"claimed"] boolValue]) ? 2 : 1);
        return ra < rb ? NSOrderedAscending : (ra > rb ? NSOrderedDescending : NSOrderedSame);
    }];
    for (NSDictionary *task in tasks) [self.stack addArrangedSubview:[self taskCard:task catalog:catalog]];
}

@end
