#import "EZFirstRunTutorialViewController.h"
#import "EZAuthManager.h"
#import "EZCoinStoreViewController.h"
#import "EZEntitlementManager.h"
#import "EZMusicViewController.h"
#import "ElevenLabsCloneViewController.h"
#import "EZPhotoGalleryViewController.h"
#import "TextToSpeechViewController.h"
#import "EZDubbingViewController.h"
#import "BRSlotGamePickerViewController.h"
#import "BRBlackjackLobbyViewController.h"
#import "EZCasinoAccessManager.h"

// Guided first-run onboarding. Every question's answers steer toward the
// preferred outcome: what do you want to do, one tailored follow-up, a
// show screen naming what they get, then straight into that feature —
// the moment of magic first. The sale comes after: on return home the
// which-plan choice appears (recommended vs alternative), never a
// yes/no "do you want a plan" gate. A quiet Skip/Later exits at any
// point and never blocks app use.
//
// Gating is unchanged from the tutorial this replaces: account-scoped
// completion flag, shown once after verified sign-in. Existing users who
// completed the tutorial are not re-onboarded.

static NSString *const kEZTutorialCompletedPrefix = @"EZFirstRunTutorialCompleted.";
static NSString *const kEZOnboardingPlanPendingPrefix = @"EZOnboardingPlanPending.";

typedef NS_ENUM(NSInteger, EZOnboardingFeature) {
    EZOnboardingFeatureSong = 0,
    EZOnboardingFeatureCloneVoice,
    EZOnboardingFeatureAnimatedImage,
    EZOnboardingFeatureReadAloud,
    EZOnboardingFeatureSpeakLanguage,
    EZOnboardingFeatureAskQuestion,
    EZOnboardingFeatureSlots,
    EZOnboardingFeatureBlackjack,
    EZOnboardingFeatureMusicVideo,
};

typedef NS_ENUM(NSInteger, EZOnboardingStep) {
    EZOnboardingStepQuestion = 0,
    EZOnboardingStepFollowUp,
    EZOnboardingStepShow,
    EZOnboardingStepPlan,
};

@interface EZFirstRunTutorialViewController ()
@property (nonatomic, assign) EZOnboardingStep step;
@property (nonatomic, assign) EZOnboardingFeature feature;
@property (nonatomic, copy) NSString *followUpAnswer;
@property (nonatomic, copy) NSString *followUpLanguageCode;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *bodyLabel;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *optionsStack;
@property (nonatomic, strong) UIButton *skipButton;
@property (nonatomic, copy) NSArray<NSString *> *planCardTiers; // Store tier ID per plan card, indexed by card tag (0 recommended, 1 alternative)
@end

@implementation EZFirstRunTutorialViewController

+ (NSString *)completionKey {
    NSString *userID = EZAuthManager.shared.userId ?: @"default";
    return [kEZTutorialCompletedPrefix stringByAppendingString:userID];
}

+ (NSString *)planPendingKey {
    NSString *userID = EZAuthManager.shared.userId ?: @"default";
    return [kEZOnboardingPlanPendingPrefix stringByAppendingString:userID];
}

+ (BOOL)shouldShowTutorial {
    if (!EZAuthManager.shared.isLoggedIn) return NO;
    return ![[NSUserDefaults standardUserDefaults] boolForKey:[self completionKey]];
}

+ (BOOL)shouldShowPlanChoice {
    if (!EZAuthManager.shared.isLoggedIn) return NO;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (![defaults boolForKey:[self completionKey]]) return NO;
    NSTimeInterval landedAt = [defaults doubleForKey:[self planPendingKey]];
    if (landedAt <= 0) return NO;
    NSTimeInterval pendingAge = [[NSDate date] timeIntervalSince1970] - landedAt;
    // A pending choice left unshown for over a week is stale — the
    // moment has passed, so clear it silently instead of surfacing
    // the which-plan screen out of nowhere on some later return home.
    if (pendingAge > 7 * 24 * 60 * 60) {
        [defaults removeObjectForKey:[self planPendingKey]];
        return NO;
    }
    // Give the feature its moment first: eligible a minute after landing,
    // presented on the next return home.
    return pendingAge > 60;
}

+ (instancetype)planChoiceViewController {
    EZFirstRunTutorialViewController *vc = [self new];
    vc.step = EZOnboardingStepPlan;
    return vc;
}

#pragma mark - Content

// One row per opening option: title key, icon, card color, and the
// tailored follow-up (question key + answer keys). Every answer leads
// into the same feature; the follow-up learns how the app is most
// useful to this customer and personalizes the landing where it can.
- (NSArray<NSString *> *)dubbingLanguageNameKeys {
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSDictionary *item in [EZDubbingViewController supportedLanguages]) {
        [keys addObject:item[@"nameKey"]];
    }
    return keys;
}

- (NSArray<NSDictionary *> *)featureRows {
    return @[
        @{ @"title": @"EZOnboard.Option.MakeSong", @"icon": @"music.note",
           @"color": [UIColor colorWithRed:0.13 green:0.10 blue:0.48 alpha:1],
           @"followUp": @"EZOnboard.Song.Style",
           @"answers": @[@"EZOnboard.Song.Pop", @"EZOnboard.Song.HipHop",
                         @"EZOnboard.Song.Rock", @"EZOnboard.Song.Chill"] },
        @{ @"title": @"EZOnboard.Option.CloneVoice", @"icon": @"person.2.fill",
           @"color": [UIColor colorWithRed:0.04 green:0.23 blue:0.27 alpha:1],
           @"followUp": @"EZOnboard.Clone.Whose",
           @"answers": @[@"EZOnboard.Clone.MyOwn", @"EZOnboard.Clone.Character",
                         @"EZOnboard.Clone.ForVideos"] },
        @{ @"title": @"EZOnboard.Option.AnimatedImage", @"icon": @"photo.on.rectangle.angled",
           @"color": [UIColor colorWithRed:0.45 green:0.08 blue:0.38 alpha:1],
           @"followUp": @"EZOnboard.Image.Kind",
           @"answers": @[@"EZOnboard.Image.Portrait", @"EZOnboard.Image.Landscape",
                         @"EZOnboard.Image.Funny"] },
        @{ @"title": @"EZOnboard.Option.ReadAloud", @"icon": @"mic.fill",
           @"color": [UIColor colorWithRed:0.05 green:0.34 blue:0.38 alpha:1],
           @"followUp": @"EZOnboard.Read.What",
           @"answers": @[@"EZOnboard.Read.Story", @"EZOnboard.Read.Script",
                         @"EZOnboard.Read.StudyNotes"] },
        @{ @"title": @"EZOnboard.Option.SpeakLanguage", @"icon": @"captions.bubble.fill",
           @"color": [UIColor colorWithRed:0.25 green:0.15 blue:0.40 alpha:1],
           @"followUp": @"EZOnboard.Language.Which",
           // Every language the dubbing screen offers, from its own
           // list — never a shorter onboarding-only subset.
           @"answers": [self dubbingLanguageNameKeys] },
        @{ @"title": @"EZOnboard.Option.AskQuestion", @"icon": @"ellipsis.bubble.fill",
           @"color": [UIColor colorWithRed:0.05 green:0.26 blue:0.45 alpha:1],
           @"followUp": @"EZOnboard.Ask.Kind",
           @"answers": @[@"EZOnboard.Ask.Writing", @"EZOnboard.Ask.MathScience",
                         @"EZOnboard.Ask.Everyday"] },
        @{ @"title": @"EZOnboard.Option.FunSlots", @"icon": @"gamecontroller.fill",
           @"color": [UIColor colorWithRed:0.17 green:0.12 blue:0.03 alpha:1],
           @"followUp": @"EZOnboard.Fun.HowOften",
           @"answers": @[@"EZOnboard.Fun.EveryDay", @"EZOnboard.Fun.FewTimesWeek",
                         @"EZOnboard.Fun.JustForFun"] },
        @{ @"title": @"EZOnboard.Option.FunBlackjack", @"icon": @"suit.spade.fill",
           @"color": [UIColor colorWithRed:0.03 green:0.30 blue:0.17 alpha:1],
           @"followUp": @"EZOnboard.Fun.HowOften",
           @"answers": @[@"EZOnboard.Fun.EveryDay", @"EZOnboard.Fun.FewTimesWeek",
                         @"EZOnboard.Fun.JustForFun"] },
        @{ @"title": @"EZOnboard.Option.MusicVideo", @"icon": @"film.fill",
           @"color": [UIColor colorWithRed:0.34 green:0.08 blue:0.16 alpha:1],
           @"followUp": @"EZOnboard.Video.Feature",
           @"answers": @[@"EZOnboard.Video.MyPhotos", @"EZOnboard.Video.MySong",
                         @"EZOnboard.Video.Both"] },
    ];
}

#pragma mark - View lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.035 green:0.045 blue:0.12 alpha:1.0];

    self.skipButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.skipButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    [self.skipButton setTitleColor:[UIColor colorWithWhite:0.65 alpha:1]
                          forState:UIControlStateNormal];
    [self.skipButton addTarget:self action:@selector(skipTapped)
              forControlEvents:UIControlEventTouchUpInside];
    self.skipButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.skipButton];

    self.titleLabel = [UILabel new];
    self.titleLabel.font = [UIFont systemFontOfSize:30 weight:UIFontWeightBold];
    self.titleLabel.textColor = UIColor.whiteColor;
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.titleLabel.numberOfLines = 0;
    self.titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.titleLabel];

    self.bodyLabel = [UILabel new];
    self.bodyLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
    self.bodyLabel.textColor = [UIColor colorWithWhite:0.82 alpha:1];
    self.bodyLabel.textAlignment = NSTextAlignmentCenter;
    self.bodyLabel.numberOfLines = 0;
    self.bodyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.bodyLabel];

    self.scrollView = [UIScrollView new];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.scrollView];

    self.optionsStack = [UIStackView new];
    self.optionsStack.axis = UILayoutConstraintAxisVertical;
    self.optionsStack.spacing = 12;
    self.optionsStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:self.optionsStack];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.skipButton.topAnchor constraintEqualToAnchor:safe.topAnchor constant:10],
        [self.skipButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],

        [self.titleLabel.topAnchor constraintEqualToAnchor:safe.topAnchor constant:52],
        [self.titleLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:28],
        [self.titleLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-28],

        [self.bodyLabel.topAnchor constraintEqualToAnchor:self.titleLabel.bottomAnchor constant:10],
        [self.bodyLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:32],
        [self.bodyLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-32],

        [self.scrollView.topAnchor constraintEqualToAnchor:self.bodyLabel.bottomAnchor constant:24],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],

        [self.optionsStack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor],
        [self.optionsStack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor],
        [self.optionsStack.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:24],
        [self.optionsStack.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-24],
    ]];

    [self refreshStepAnimated:NO];
}

#pragma mark - Building blocks

- (UIButton *)optionCardWithTitle:(NSString *)title icon:(NSString *)icon
                            color:(UIColor *)color tag:(NSInteger)tag
                           action:(SEL)action {
    UIButton *card = [UIButton buttonWithType:UIButtonTypeSystem];
    card.tag = tag;
    card.backgroundColor = color;
    card.layer.cornerRadius = 16;
    card.layer.borderWidth = 1;
    card.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [card.heightAnchor constraintGreaterThanOrEqualToConstant:60].active = YES;
    [card addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];

    UIImageView *iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:icon]];
    iconView.tintColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.userInteractionEnabled = NO;
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:iconView];

    UILabel *label = [UILabel new];
    label.text = title;
    label.textColor = UIColor.whiteColor;
    label.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    label.numberOfLines = 0;
    label.userInteractionEnabled = NO;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:label];

    [NSLayoutConstraint activateConstraints:@[
        [iconView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [iconView.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:26],
        [iconView.heightAnchor constraintEqualToConstant:26],
        [label.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
        [label.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [label.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [label.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14],
    ]];
    return card;
}

- (UIButton *)primaryButtonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    button.titleLabel.numberOfLines = 0;
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    [button setTitleColor:[UIColor colorWithRed:0.05 green:0.06 blue:0.16 alpha:1]
                 forState:UIControlStateNormal];
    button.backgroundColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];
    button.layer.cornerRadius = 16;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:58].active = YES;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

#pragma mark - Steps

- (void)refreshStepAnimated:(BOOL)animated {
    void (^changes)(void) = ^{
        for (UIView *view in [self.optionsStack.arrangedSubviews copy]) {
            [self.optionsStack removeArrangedSubview:view];
            [view removeFromSuperview];
        }
        switch (self.step) {
            case EZOnboardingStepQuestion: [self buildQuestionStep]; break;
            case EZOnboardingStepFollowUp: [self buildFollowUpStep]; break;
            case EZOnboardingStepShow: [self buildShowStep]; break;
            case EZOnboardingStepPlan: [self buildPlanStep]; break;
        }
        [self.scrollView setContentOffset:CGPointZero animated:NO];
    };
    if (animated) {
        [UIView transitionWithView:self.view duration:0.22
                           options:UIViewAnimationOptionTransitionCrossDissolve
                        animations:changes completion:nil];
    } else {
        changes();
    }
}

- (void)buildQuestionStep {
    [self.skipButton setTitle:NSLocalizedString(@"EZTutorial.Skip", nil)
                     forState:UIControlStateNormal];
    self.titleLabel.text = NSLocalizedString(@"EZOnboard.WhatWouldYouLike", nil);
    self.bodyLabel.text = NSLocalizedString(@"EZOnboard.PickOne", nil);
    NSArray<NSDictionary *> *rows = [self featureRows];
    for (NSInteger i = 0; i < (NSInteger)rows.count; i++) {
        NSDictionary *row = rows[(NSUInteger)i];
        [self.optionsStack addArrangedSubview:
            [self optionCardWithTitle:NSLocalizedString(row[@"title"], nil)
                                 icon:row[@"icon"] color:row[@"color"] tag:i
                               action:@selector(featureTapped:)]];
    }
}

- (void)buildFollowUpStep {
    [self.skipButton setTitle:NSLocalizedString(@"EZTutorial.Skip", nil)
                     forState:UIControlStateNormal];
    NSDictionary *row = [self featureRows][(NSUInteger)self.feature];
    self.titleLabel.text = NSLocalizedString(row[@"followUp"], nil);
    self.bodyLabel.text = NSLocalizedString(row[@"title"], nil);
    NSArray<NSString *> *answers = row[@"answers"];
    for (NSInteger i = 0; i < (NSInteger)answers.count; i++) {
        [self.optionsStack addArrangedSubview:
            [self optionCardWithTitle:NSLocalizedString(answers[(NSUInteger)i], nil)
                                 icon:@"chevron.right"
                                color:[UIColor colorWithWhite:1 alpha:0.08] tag:i
                               action:@selector(followUpTapped:)]];
    }
}

- (void)buildShowStep {
    [self.skipButton setTitle:NSLocalizedString(@"EZTutorial.Skip", nil)
                     forState:UIControlStateNormal];
    NSDictionary *row = [self featureRows][(NSUInteger)self.feature];
    self.titleLabel.text = NSLocalizedString(@"EZOnboard.Show.Title", nil);
    self.bodyLabel.text = [NSString stringWithFormat:
        NSLocalizedString(@"EZOnboard.Show.Body", nil),
        NSLocalizedString(row[@"title"], nil)];
    UIImageView *hero = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:row[@"icon"]]];
    hero.tintColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];
    hero.contentMode = UIViewContentModeScaleAspectFit;
    hero.translatesAutoresizingMaskIntoConstraints = NO;
    [hero.heightAnchor constraintEqualToConstant:96].active = YES;
    [self.optionsStack addArrangedSubview:hero];
    [self.optionsStack addArrangedSubview:
        [self primaryButtonWithTitle:NSLocalizedString(@"EZOnboard.Show.LetsGo", nil)
                              action:@selector(letsGoTapped)]];
}

- (UIView *)planCardWithName:(NSString *)name coins:(NSString *)coins
                       price:(NSString *)price recommended:(BOOL)recommended
                         tag:(NSInteger)tag {
    UIButton *card = [UIButton buttonWithType:UIButtonTypeSystem];
    card.tag = tag;
    card.backgroundColor = recommended
        ? [UIColor colorWithRed:0.13 green:0.10 blue:0.48 alpha:1]
        : [UIColor colorWithWhite:1 alpha:0.08];
    card.layer.cornerRadius = 18;
    card.layer.borderWidth = recommended ? 2 : 1;
    card.layer.borderColor = recommended
        ? [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1].CGColor
        : [UIColor colorWithWhite:1 alpha:0.16].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [card addTarget:self action:@selector(planTapped:)
   forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 2;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.userInteractionEnabled = NO;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:stack];

    if (recommended) {
        UILabel *badge = [UILabel new];
        badge.text = NSLocalizedString(@"EZOnboard.Plan.Recommended", nil);
        badge.textColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];
        badge.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
        badge.numberOfLines = 0;
        badge.textAlignment = NSTextAlignmentCenter;
        [stack addArrangedSubview:badge];
    }
    UILabel *nameLabel = [UILabel new];
    nameLabel.text = name;
    nameLabel.textColor = UIColor.whiteColor;
    nameLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    nameLabel.numberOfLines = 0;
    nameLabel.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:nameLabel];

    UILabel *coinsLabel = [UILabel new];
    coinsLabel.text = coins;
    coinsLabel.textColor = UIColor.whiteColor;
    coinsLabel.font = [UIFont systemFontOfSize:recommended ? 56 : 40 weight:UIFontWeightHeavy];
    coinsLabel.numberOfLines = 0;
    coinsLabel.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:coinsLabel];

    UILabel *perLabel = [UILabel new];
    perLabel.text = NSLocalizedString(@"EZOnboard.Plan.CoinsAMonth", nil);
    perLabel.textColor = [UIColor colorWithWhite:0.82 alpha:1];
    perLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    perLabel.numberOfLines = 0;
    perLabel.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:perLabel];

    UILabel *priceLabel = [UILabel new];
    priceLabel.text = price;
    priceLabel.textColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];
    priceLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    priceLabel.numberOfLines = 0;
    priceLabel.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:priceLabel];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:18],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-18],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
    ]];
    return card;
}

- (void)buildPlanStep {
    [self.skipButton setTitle:NSLocalizedString(@"EZOnboard.Plan.Later", nil)
                     forState:UIControlStateNormal];
    self.titleLabel.text = NSLocalizedString(@"EZOnboard.Plan.Title", nil);
    self.bodyLabel.text = NSLocalizedString(@"EZOnboard.Plan.Body", nil);

    // Same preselection rule as the coin store: never bought anything
    // gets Ultra recommended, anyone who has bought before gets Power.
    // The other plan is the alternative. The choice is which plan.
    BOOL everPurchased = [EZEntitlementManager shared].hasEverPurchased;
    NSDictionary *ultra = @{
        @"name": NSLocalizedString(@"EZCoinStore.Tier.Ultra", nil),
        @"coins": @"2,000",
        @"price": NSLocalizedString(@"EZCoinStore.Tier.UltraPrice", nil),
        @"tier": @"ultra",
    };
    NSDictionary *power = @{
        @"name": NSLocalizedString(@"EZCoinStore.Tier.Power", nil),
        @"coins": @"7,000",
        @"price": NSLocalizedString(@"EZOnboard.Plan.PowerPrice", nil),
        @"tier": @"power",
    };
    NSDictionary *recommended = everPurchased ? power : ultra;
    NSDictionary *alternative = everPurchased ? ultra : power;
    // Remember which store tier each card stands for, by card tag, so
    // the tap can carry the user's actual choice into the store.
    self.planCardTiers = @[recommended[@"tier"], alternative[@"tier"]];
    [self.optionsStack addArrangedSubview:
        [self planCardWithName:recommended[@"name"] coins:recommended[@"coins"]
                         price:recommended[@"price"] recommended:YES tag:0]];
    [self.optionsStack addArrangedSubview:
        [self planCardWithName:alternative[@"name"] coins:alternative[@"coins"]
                         price:alternative[@"price"] recommended:NO tag:1]];
}

#pragma mark - Actions

- (void)featureTapped:(UIButton *)sender {
    self.feature = (EZOnboardingFeature)sender.tag;
    self.step = EZOnboardingStepFollowUp;
    [self refreshStepAnimated:YES];
}

- (void)followUpTapped:(UIButton *)sender {
    NSDictionary *row = [self featureRows][(NSUInteger)self.feature];
    NSArray<NSString *> *answers = row[@"answers"];
    if (sender.tag >= 0 && sender.tag < (NSInteger)answers.count) {
        self.followUpAnswer = NSLocalizedString(answers[(NSUInteger)sender.tag], nil);
        if (self.feature == EZOnboardingFeatureSpeakLanguage) {
            // Carry the code, not the localized name, so the dubbing
            // screen opens with exactly this language selected.
            self.followUpLanguageCode =
                [EZDubbingViewController supportedLanguages][(NSUInteger)sender.tag][@"code"];
        }
    }
    self.step = EZOnboardingStepShow;
    [self refreshStepAnimated:YES];
}

- (void)markCompleted {
    [[NSUserDefaults standardUserDefaults] setBool:YES
                                            forKey:[EZFirstRunTutorialViewController completionKey]];
}

- (void)skipTapped {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (self.step == EZOnboardingStepPlan) {
        [defaults removeObjectForKey:[EZFirstRunTutorialViewController planPendingKey]];
    } else {
        [self markCompleted];
    }
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)letsGoTapped {
    [self markCompleted];
    // The which-plan choice waits until they return home from the
    // feature — moment of magic first, then the sale.
    [[NSUserDefaults standardUserDefaults]
        setDouble:[[NSDate date] timeIntervalSince1970]
           forKey:[EZFirstRunTutorialViewController planPendingKey]];
    __weak UIViewController *presenter = self.presentingViewController;
    EZOnboardingFeature feature = self.feature;
    NSString *answer = self.followUpAnswer;
    NSString *languageCode = self.followUpLanguageCode;
    [self dismissViewControllerAnimated:YES completion:^{
        if (!presenter) return;
        [EZFirstRunTutorialViewController landInFeature:feature
                                                 answer:answer
                                           languageCode:languageCode
                                              presenter:presenter];
    }];
}

- (void)planTapped:(UIButton *)sender {
    [[NSUserDefaults standardUserDefaults]
        removeObjectForKey:[EZFirstRunTutorialViewController planPendingKey]];
    // The card the user tapped is the choice: carry its tier into
    // the store instead of letting the store re-derive a default
    // from purchase history, which would silently undo a tap on
    // the alternative plan.
    NSString *chosenTier = nil;
    if (sender.tag >= 0 && sender.tag < (NSInteger)self.planCardTiers.count) {
        chosenTier = self.planCardTiers[(NSUInteger)sender.tag];
    }
    __weak UIViewController *presenter = self.presentingViewController;
    [self dismissViewControllerAnimated:YES completion:^{
        if (!presenter) return;
        // The existing store carries the purchase flow; onboarding
        // does not fork payment logic. It only tells the store
        // which plan was chosen here.
        EZCoinStoreViewController *store = [EZCoinStoreViewController new];
        store.preselectedPlanTier = chosenTier;
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:store];
        nav.modalPresentationStyle = UIModalPresentationFormSheet;
        [presenter presentViewController:nav animated:YES completion:nil];
    }];
}

#pragma mark - Landing

+ (void)presentInNav:(UIViewController *)vc presenter:(UIViewController *)presenter
           pageSheet:(BOOL)pageSheet {
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    if (pageSheet) nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [presenter presentViewController:nav animated:YES completion:nil];
}

+ (void)landInFeature:(EZOnboardingFeature)feature answer:(NSString *)answer
         languageCode:(NSString *)languageCode presenter:(UIViewController *)presenter {
    switch (feature) {
        case EZOnboardingFeatureSong: {
            EZMusicViewController *music = [EZMusicViewController new];
            if (answer.length) {
                music.initialPrompt = [NSString stringWithFormat:
                    NSLocalizedString(@"EZOnboard.Song.Prefill", nil), answer];
            }
            [self presentInNav:music presenter:presenter pageSheet:NO];
            break;
        }
        case EZOnboardingFeatureCloneVoice:
            [self presentInNav:[ElevenLabsCloneViewController new]
                     presenter:presenter pageSheet:NO];
            break;
        case EZOnboardingFeatureAnimatedImage:
            [self presentInNav:[EZPhotoGalleryViewController new]
                     presenter:presenter pageSheet:YES];
            break;
        case EZOnboardingFeatureReadAloud:
            [self presentInNav:[TextToSpeechViewController new]
                     presenter:presenter pageSheet:NO];
            break;
        case EZOnboardingFeatureSpeakLanguage: {
            EZDubbingViewController *dubbing = [EZDubbingViewController new];
            dubbing.preselectedLanguageCode = languageCode;
            [self presentInNav:dubbing presenter:presenter pageSheet:NO];
            break;
        }
        case EZOnboardingFeatureAskQuestion:
            // Chat is home; dismissing onboarding already lands them there.
            break;
        case EZOnboardingFeatureSlots:
        case EZOnboardingFeatureBlackjack: {
            // Casino surfaces enter through the same Washington region
            // gate as the drawer entries; a blocked user gets the
            // styled explanation card and lands back home.
            __weak UIViewController *weakPresenter = presenter;
            [EZCasinoAccessManager checkCasinoAccessFromPresenter:presenter
                                                       completion:^(BOOL allowed) {
                if (!allowed || !weakPresenter) return;
                UIViewController *game = feature == EZOnboardingFeatureSlots
                    ? [BRSlotGamePickerViewController new]
                    : [BRBlackjackLobbyViewController new];
                [self presentInNav:game presenter:weakPresenter pageSheet:YES];
            }];
            break;
        }
        case EZOnboardingFeatureMusicVideo: {
            EZPhotoGalleryViewController *gallery = [EZPhotoGalleryViewController new];
            gallery.musicVideoPickMode = YES;
            [self presentInNav:gallery presenter:presenter pageSheet:YES];
            break;
        }
    }
}

@end
