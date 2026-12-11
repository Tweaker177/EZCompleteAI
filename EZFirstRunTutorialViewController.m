#import "EZFirstRunTutorialViewController.h"
#import "EZAuthManager.h"
#import "EZCoinStoreViewController.h"

// Simple first-run walkthrough: four pages — welcome, the chat text entry,
// the navigation menu, and the coin store. It replaces the retired ten-page
// tutorial whose code-drawn screens no longer matched the app. The demos here
// are plain schematics built from the app's real labels (the menu rows use the
// drawer's own EZNav strings), so they cannot drift from what users see.

static NSString *const kEZTutorialCompletedPrefix = @"EZFirstRunTutorialCompleted.";

@interface EZFirstRunTutorialViewController ()
@property (nonatomic, assign) NSInteger pageIndex;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *bodyLabel;
@property (nonatomic, strong) UIImageView *heroIcon;
@property (nonatomic, strong) UIView *chatDemoView;
@property (nonatomic, strong) UIView *menuDemoView;
@property (nonatomic, strong) UIView *storeDemoView;
@property (nonatomic, strong) UIPageControl *pageControl;
@property (nonatomic, strong) UIButton *backButton;
@property (nonatomic, strong) UIButton *nextButton;
@property (nonatomic, strong) NSLayoutConstraint *welcomeTitleTopConstraint;
@property (nonatomic, strong) NSLayoutConstraint *demoTitleTopConstraint;
@end

@implementation EZFirstRunTutorialViewController

+ (NSString *)completionKey {
    NSString *userID = EZAuthManager.shared.userId ?: @"default";
    return [kEZTutorialCompletedPrefix stringByAppendingString:userID];
}

+ (BOOL)shouldShowTutorial {
    if (!EZAuthManager.shared.isLoggedIn) return NO;
    return ![[NSUserDefaults standardUserDefaults] boolForKey:[self completionKey]];
}

#pragma mark - Small building blocks

- (UILabel *)demoLabel:(NSString *)text color:(UIColor *)color font:(CGFloat)size weight:(UIFontWeight)weight {
    UILabel *label = [UILabel new];
    label.text = text;
    label.textColor = color;
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

- (UIView *)skeletonBar:(CGFloat)width color:(UIColor *)color {
    UIView *bar = [UIView new];
    bar.backgroundColor = color;
    bar.layer.cornerRadius = 3;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    [bar.widthAnchor constraintEqualToConstant:width].active = YES;
    [bar.heightAnchor constraintEqualToConstant:6].active = YES;
    return bar;
}

- (UIView *)demoPanel:(CGFloat)height {
    UIView *panel = [UIView new];
    panel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    panel.layer.cornerRadius = 18;
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    [panel.heightAnchor constraintEqualToConstant:height].active = YES;
    return panel;
}

#pragma mark - View lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.035 green:0.045 blue:0.12 alpha:1.0];

    UIButton *skip = [UIButton buttonWithType:UIButtonTypeSystem];
    [skip setTitle:NSLocalizedString(@"EZTutorial.Skip", nil) forState:UIControlStateNormal];
    skip.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [skip setTitleColor:[UIColor colorWithRed:0.08 green:0.90 blue:0.72 alpha:1] forState:UIControlStateNormal];
    [skip addTarget:self action:@selector(finishTutorial) forControlEvents:UIControlEventTouchUpInside];
    skip.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:skip];

    self.heroIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"sparkles"]];
    self.heroIcon.tintColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];
    self.heroIcon.contentMode = UIViewContentModeScaleAspectFit;
    self.heroIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.heroIcon];

    self.titleLabel = [UILabel new];
    self.titleLabel.adjustsFontSizeToFitWidth = YES;
    self.titleLabel.minimumScaleFactor = 0.5;
    self.titleLabel.font = [UIFont systemFontOfSize:28 weight:UIFontWeightBold];
    self.titleLabel.textColor = UIColor.whiteColor;
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.titleLabel.numberOfLines = 0;
    self.titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.titleLabel];

    self.bodyLabel = [UILabel new];
    self.bodyLabel.adjustsFontSizeToFitWidth = YES;
    self.bodyLabel.minimumScaleFactor = 0.5;
    self.bodyLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightRegular];
    self.bodyLabel.textColor = [UIColor colorWithWhite:0.82 alpha:1];
    self.bodyLabel.textAlignment = NSTextAlignmentCenter;
    self.bodyLabel.numberOfLines = 0;
    self.bodyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.bodyLabel];

    [self buildChatDemo];
    [self buildMenuDemo];
    [self buildStoreDemo];
    [self.view addSubview:self.chatDemoView];
    [self.view addSubview:self.menuDemoView];
    [self.view addSubview:self.storeDemoView];

    self.pageControl = [UIPageControl new];
    self.pageControl.numberOfPages = 4;
    self.pageControl.currentPageIndicatorTintColor = [UIColor colorWithRed:0.08 green:0.90 blue:0.72 alpha:1];
    self.pageControl.pageIndicatorTintColor = [UIColor colorWithWhite:1 alpha:0.25];
    self.pageControl.userInteractionEnabled = NO;
    self.pageControl.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.pageControl];

    self.backButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.backButton setTitle:NSLocalizedString(@"EZTutorial.Back", nil) forState:UIControlStateNormal];
    self.backButton.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    [self.backButton setTitleColor:[UIColor colorWithWhite:0.82 alpha:1] forState:UIControlStateNormal];
    [self.backButton addTarget:self action:@selector(backTapped) forControlEvents:UIControlEventTouchUpInside];
    self.backButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.backButton];

    self.nextButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.nextButton setTitle:NSLocalizedString(@"EZTutorial.Next", nil) forState:UIControlStateNormal];
    self.nextButton.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    [self.nextButton setTitleColor:[UIColor colorWithRed:0.08 green:0.90 blue:0.72 alpha:1] forState:UIControlStateNormal];
    [self.nextButton addTarget:self action:@selector(nextTapped) forControlEvents:UIControlEventTouchUpInside];
    self.nextButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.nextButton];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [skip.topAnchor constraintEqualToAnchor:safe.topAnchor constant:10],
        [skip.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],

        [self.heroIcon.topAnchor constraintEqualToAnchor:safe.topAnchor constant:48],
        [self.heroIcon.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.heroIcon.widthAnchor constraintEqualToConstant:64],
        [self.heroIcon.heightAnchor constraintEqualToConstant:64],

        [self.titleLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:28],
        [self.titleLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-28],

        [self.bodyLabel.topAnchor constraintEqualToAnchor:self.titleLabel.bottomAnchor constant:10],
        [self.bodyLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:32],
        [self.bodyLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-32],

        [self.chatDemoView.topAnchor constraintEqualToAnchor:self.bodyLabel.bottomAnchor constant:26],
        [self.chatDemoView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [self.chatDemoView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],

        [self.menuDemoView.topAnchor constraintEqualToAnchor:self.bodyLabel.bottomAnchor constant:26],
        [self.menuDemoView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [self.menuDemoView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],

        [self.storeDemoView.topAnchor constraintEqualToAnchor:self.bodyLabel.bottomAnchor constant:26],
        [self.storeDemoView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [self.storeDemoView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],

        [self.pageControl.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.pageControl.bottomAnchor constraintEqualToAnchor:self.backButton.topAnchor constant:-10],

        [self.backButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [self.backButton.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-18],

        [self.nextButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
        [self.nextButton.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-18],
    ]];

    // The welcome page puts its title under the hero icon; demo pages start
    // their title near the top so the panel gets the room.
    self.welcomeTitleTopConstraint = [self.titleLabel.topAnchor constraintEqualToAnchor:self.heroIcon.bottomAnchor constant:18];
    self.demoTitleTopConstraint = [self.titleLabel.topAnchor constraintEqualToAnchor:safe.topAnchor constant:56];

    [self refreshPageAnimated:NO];
}

#pragma mark - Demo panels

// Two bubbles over the real composer's shape: a pill text field with the
// app's own placeholder, and the send button beside it.
- (void)buildChatDemo {
    UIView *panel = [self demoPanel:264];
    self.chatDemoView = panel;

    UIView *userBubble = [UIView new];
    userBubble.backgroundColor = [UIColor colorWithRed:0.08 green:0.55 blue:0.48 alpha:1];
    userBubble.layer.cornerRadius = 14;
    userBubble.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:userBubble];
    UIView *userBar = [self skeletonBar:110 color:[UIColor colorWithWhite:1 alpha:0.75]];
    [userBubble addSubview:userBar];

    UIView *replyBubble = [UIView new];
    replyBubble.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
    replyBubble.layer.cornerRadius = 14;
    replyBubble.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:replyBubble];
    UIView *replyBar1 = [self skeletonBar:170 color:[UIColor colorWithWhite:1 alpha:0.55]];
    UIView *replyBar2 = [self skeletonBar:130 color:[UIColor colorWithWhite:1 alpha:0.4]];
    [replyBubble addSubview:replyBar1];
    [replyBubble addSubview:replyBar2];

    UIView *composer = [UIView new];
    composer.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    composer.layer.cornerRadius = 21;
    composer.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:composer];

    UILabel *placeholder = [self demoLabel:NSLocalizedString(@"EZFirstRunTutorial.TypeAMessage", nil) color:[UIColor colorWithWhite:0.75 alpha:1] font:15 weight:UIFontWeightRegular];
    [composer addSubview:placeholder];

    UIView *sendCircle = [UIView new];
    sendCircle.backgroundColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];
    sendCircle.layer.cornerRadius = 15;
    sendCircle.translatesAutoresizingMaskIntoConstraints = NO;
    [composer addSubview:sendCircle];
    UIImageView *sendIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.up"]];
    sendIcon.tintColor = [UIColor colorWithRed:0.05 green:0.06 blue:0.16 alpha:1];
    sendIcon.contentMode = UIViewContentModeScaleAspectFit;
    sendIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [sendCircle addSubview:sendIcon];

    [NSLayoutConstraint activateConstraints:@[
        [userBubble.topAnchor constraintEqualToAnchor:panel.topAnchor constant:20],
        [userBubble.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-16],
        [userBubble.widthAnchor constraintEqualToConstant:150],
        [userBubble.heightAnchor constraintEqualToConstant:38],
        [userBar.leadingAnchor constraintEqualToAnchor:userBubble.leadingAnchor constant:12],
        [userBar.centerYAnchor constraintEqualToAnchor:userBubble.centerYAnchor],

        [replyBubble.topAnchor constraintEqualToAnchor:userBubble.bottomAnchor constant:14],
        [replyBubble.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:16],
        [replyBubble.widthAnchor constraintEqualToConstant:210],
        [replyBubble.heightAnchor constraintEqualToConstant:56],
        [replyBar1.leadingAnchor constraintEqualToAnchor:replyBubble.leadingAnchor constant:12],
        [replyBar1.topAnchor constraintEqualToAnchor:replyBubble.topAnchor constant:14],
        [replyBar2.leadingAnchor constraintEqualToAnchor:replyBubble.leadingAnchor constant:12],
        [replyBar2.topAnchor constraintEqualToAnchor:replyBar1.bottomAnchor constant:10],

        [composer.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:14],
        [composer.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-14],
        [composer.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor constant:-16],
        [composer.heightAnchor constraintEqualToConstant:42],

        [placeholder.leadingAnchor constraintEqualToAnchor:composer.leadingAnchor constant:14],
        [placeholder.centerYAnchor constraintEqualToAnchor:composer.centerYAnchor],

        [sendCircle.trailingAnchor constraintEqualToAnchor:composer.trailingAnchor constant:-6],
        [sendCircle.centerYAnchor constraintEqualToAnchor:composer.centerYAnchor],
        [sendCircle.widthAnchor constraintEqualToConstant:30],
        [sendCircle.heightAnchor constraintEqualToConstant:30],
        [sendIcon.centerXAnchor constraintEqualToAnchor:sendCircle.centerXAnchor],
        [sendIcon.centerYAnchor constraintEqualToAnchor:sendCircle.centerYAnchor],
        [sendIcon.widthAnchor constraintEqualToConstant:15],
        [sendIcon.heightAnchor constraintEqualToConstant:15],
    ]];
}

// The real drawer in miniature: wordmark, the gold New Chat banner, the
// Create & Library card grid, the Have Fun game cards, and the bottom bar
// — same labels, icons, and colors the drawer itself uses, so the demo
// cannot drift from what users see. The gold + on the bottom bar gets a
// ring: it is the coin store entry new users could not find.
- (UIView *)demoFeatureCard:(NSString *)title icon:(NSString *)icon color:(UIColor *)color {
    UIView *card = [UIView new];
    card.backgroundColor = color;
    card.layer.cornerRadius = 12;
    card.layer.borderWidth = 1;
    card.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [card.heightAnchor constraintEqualToConstant:38].active = YES;

    UIImageView *iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:icon]];
    iconView.tintColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:iconView];

    UILabel *label = [self demoLabel:title color:UIColor.whiteColor font:13 weight:UIFontWeightBold];
    label.numberOfLines = 2;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.7;
    [card addSubview:label];

    [NSLayoutConstraint activateConstraints:@[
        [iconView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:10],
        [iconView.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:18],
        [iconView.heightAnchor constraintEqualToConstant:18],
        [label.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:8],
        [label.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-8],
        [label.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
    ]];
    return card;
}

- (UIView *)demoGameCard:(NSString *)title subtitle:(NSString *)subtitle icon:(NSString *)icon color:(UIColor *)color {
    UIView *card = [UIView new];
    card.backgroundColor = color;
    card.layer.cornerRadius = 12;
    card.layer.borderWidth = 1;
    card.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [card.heightAnchor constraintEqualToConstant:58].active = YES;

    UIImageView *iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:icon]];
    iconView.tintColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:iconView];

    UILabel *label = [self demoLabel:title color:UIColor.whiteColor font:13 weight:UIFontWeightBold];
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.7;
    [card addSubview:label];

    [NSLayoutConstraint activateConstraints:@[
        [iconView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:10],
        [iconView.topAnchor constraintEqualToAnchor:card.topAnchor constant:8],
        [iconView.widthAnchor constraintEqualToConstant:20],
        [iconView.heightAnchor constraintEqualToConstant:20],
        [label.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:10],
        [label.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-6],
    ]];
    if (subtitle.length) {
        UILabel *sub = [self demoLabel:subtitle
                                 color:[UIColor colorWithWhite:0.72 alpha:1] font:10 weight:UIFontWeightRegular];
        [card addSubview:sub];
        [NSLayoutConstraint activateConstraints:@[
            [sub.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:10],
            [sub.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-7],
            [label.bottomAnchor constraintEqualToAnchor:sub.topAnchor constant:-1],
        ]];
    } else {
        [label.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-9].active = YES;
    }
    return card;
}

- (void)buildMenuDemo {
    UIView *panel = [self demoPanel:420];
    self.menuDemoView = panel;
    UIColor *gold = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];

    // Wordmark row: EZ gold, the rest white, close mark at the right.
    UILabel *wordmark = [UILabel new];
    wordmark.translatesAutoresizingMaskIntoConstraints = NO;
    NSMutableAttributedString *mark = [[NSMutableAttributedString alloc]
        initWithString:NSLocalizedString(@"EZNav.AppTitle", nil)
            attributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:15 weight:UIFontWeightBold],
                          NSForegroundColorAttributeName: UIColor.whiteColor }];
    [mark addAttribute:NSForegroundColorAttributeName value:gold range:NSMakeRange(0, 2)];
    wordmark.attributedText = mark;
    [panel addSubview:wordmark];

    UILabel *closeMark = [self demoLabel:@"✕" color:UIColor.whiteColor font:15 weight:UIFontWeightBold];
    [panel addSubview:closeMark];

    // The gold New Chat banner.
    UIView *banner = [UIView new];
    banner.backgroundColor = gold;
    banner.layer.cornerRadius = 12;
    banner.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:banner];
    UIImageView *bannerIcon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"ellipsis.bubble.fill"]];
    bannerIcon.tintColor = UIColor.blackColor;
    bannerIcon.contentMode = UIViewContentModeScaleAspectFit;
    bannerIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [banner addSubview:bannerIcon];
    UILabel *bannerLabel = [self demoLabel:NSLocalizedString(@"EZNav.NewChat", nil)
                                     color:UIColor.blackColor font:15 weight:UIFontWeightSemibold];
    [banner addSubview:bannerLabel];

    UILabel *createHeader = [self demoLabel:
        NSLocalizedStringWithDefaultValue(@"EZNav.CreateLibrary", nil, [NSBundle mainBundle], @"CREATE & LIBRARY", nil)
        color:[UIColor colorWithWhite:0.6 alpha:1] font:11 weight:UIFontWeightSemibold];
    [panel addSubview:createHeader];

    // The Create & Library grid: two columns, the drawer's own order.
    NSArray<NSArray *> *features = @[
        @[ NSLocalizedString(@"EZNav.PhotoGallery", nil), @"photo.on.rectangle.angled",
           [UIColor colorWithRed:0.45 green:0.08 blue:0.38 alpha:1] ],
        @[ NSLocalizedString(@"EZNav.TextToSpeech", nil), @"mic.fill",
           [UIColor colorWithRed:0.05 green:0.34 blue:0.38 alpha:1] ],
        @[ NSLocalizedStringWithDefaultValue(@"EZNav.Music", nil, [NSBundle mainBundle], @"Music", nil),
           @"music.note", [UIColor colorWithRed:0.13 green:0.10 blue:0.48 alpha:1] ],
        @[ NSLocalizedStringWithDefaultValue(@"EZNav.Dubbing", nil, [NSBundle mainBundle], @"Dubbing", nil),
           @"captions.bubble.fill", [UIColor colorWithRed:0.25 green:0.15 blue:0.40 alpha:1] ],
        @[ NSLocalizedString(@"EZNav.Files", nil), @"folder.fill",
           [UIColor colorWithRed:0.04 green:0.09 blue:0.22 alpha:1] ],
        @[ NSLocalizedString(@"EZNav.Sounds", nil), @"waveform",
           [UIColor colorWithRed:0.05 green:0.26 blue:0.45 alpha:1] ],
        @[ NSLocalizedString(@"EZNav.VoiceCloning", nil), @"person.2.fill",
           [UIColor colorWithRed:0.04 green:0.23 blue:0.27 alpha:1] ],
        @[ NSLocalizedString(@"EZNav.Memories", nil), @"brain.head.profile",
           [UIColor colorWithRed:0.34 green:0.08 blue:0.16 alpha:1] ],
    ];
    UIStackView *grid = [[UIStackView alloc] init];
    grid.axis = UILayoutConstraintAxisVertical;
    grid.spacing = 8;
    grid.distribution = UIStackViewDistributionFillEqually;
    grid.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:grid];
    for (NSUInteger row = 0; row < features.count / 2; row++) {
        UIStackView *rowStack = [[UIStackView alloc] init];
        rowStack.axis = UILayoutConstraintAxisHorizontal;
        rowStack.spacing = 8;
        rowStack.distribution = UIStackViewDistributionFillEqually;
        for (NSUInteger col = 0; col < 2; col++) {
            NSArray *item = features[row * 2 + col];
            [rowStack addArrangedSubview:[self demoFeatureCard:item[0] icon:item[1] color:item[2]]];
        }
        [grid addArrangedSubview:rowStack];
    }

    UILabel *funHeader = [self demoLabel:
        NSLocalizedStringWithDefaultValue(@"EZNav.HaveFun", nil, [NSBundle mainBundle], @"HAVE FUN", nil)
        color:[UIColor colorWithWhite:0.6 alpha:1] font:11 weight:UIFontWeightSemibold];
    [panel addSubview:funHeader];

    UIStackView *games = [[UIStackView alloc] init];
    games.axis = UILayoutConstraintAxisHorizontal;
    games.spacing = 8;
    games.distribution = UIStackViewDistributionFillEqually;
    games.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:games];
    [games addArrangedSubview:[self demoGameCard:
        NSLocalizedStringWithDefaultValue(@"EZNav.Game.Slots", nil, [NSBundle mainBundle], @"Slots", nil)
        subtitle:nil icon:@"gamecontroller.fill"
        color:[UIColor colorWithRed:0.17 green:0.12 blue:0.03 alpha:1]]];
    [games addArrangedSubview:[self demoGameCard:
        NSLocalizedStringWithDefaultValue(@"BRSlot.Picker.Blackjack.Title", nil, [NSBundle mainBundle], @"Blackjack", nil)
        subtitle:NSLocalizedStringWithDefaultValue(@"EZNav.Game.Blackjack.Sub", nil, [NSBundle mainBundle], @"Pays 3:2", nil)
        icon:@"suit.spade.fill"
        color:[UIColor colorWithRed:0.03 green:0.30 blue:0.17 alpha:1]]];
    [games addArrangedSubview:[self demoGameCard:
        NSLocalizedStringWithDefaultValue(@"BRSlot.Picker.Roulette.Title", nil, [NSBundle mainBundle], @"Roulette", nil)
        subtitle:NSLocalizedStringWithDefaultValue(@"EZNav.Game.Roulette.Sub", nil, [NSBundle mainBundle], @"Pays 35:1", nil)
        icon:@"lifepreserver.fill"
        color:[UIColor colorWithRed:0.45 green:0.06 blue:0.10 alpha:1]]];

    // Bottom bar: Settings at the left, balance and the gold + at the right.
    UIView *hairline = [UIView new];
    hairline.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
    hairline.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:hairline];

    UIImageView *gear = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"gearshape.fill"]];
    gear.tintColor = gold;
    gear.contentMode = UIViewContentModeScaleAspectFit;
    gear.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:gear];
    UILabel *settings = [self demoLabel:NSLocalizedString(@"EZNav.Settings", nil)
                                  color:UIColor.whiteColor font:14 weight:UIFontWeightMedium];
    [panel addSubview:settings];
    UILabel *chevron = [self demoLabel:@"›" color:[UIColor colorWithWhite:0.6 alpha:1]
                                  font:15 weight:UIFontWeightRegular];
    [panel addSubview:chevron];

    UIView *coin = [UIView new];
    coin.backgroundColor = gold;
    coin.layer.cornerRadius = 8;
    coin.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:coin];
    UILabel *balance = [self demoLabel:@"1,000" color:UIColor.whiteColor
                                  font:14 weight:UIFontWeightSemibold];
    [panel addSubview:balance];
    UILabel *plus = [self demoLabel:@"+" color:UIColor.blackColor font:17 weight:UIFontWeightBold];
    plus.backgroundColor = gold;
    plus.textAlignment = NSTextAlignmentCenter;
    plus.layer.cornerRadius = 14;
    plus.layer.masksToBounds = YES;
    plus.layer.borderWidth = 2;
    plus.layer.borderColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:0.55].CGColor;
    [panel addSubview:plus];

    [NSLayoutConstraint activateConstraints:@[
        [wordmark.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:16],
        [wordmark.topAnchor constraintEqualToAnchor:panel.topAnchor constant:12],
        [closeMark.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-16],
        [closeMark.centerYAnchor constraintEqualToAnchor:wordmark.centerYAnchor],

        [banner.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:14],
        [banner.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-14],
        [banner.topAnchor constraintEqualToAnchor:wordmark.bottomAnchor constant:10],
        [banner.heightAnchor constraintEqualToConstant:38],
        [bannerIcon.centerYAnchor constraintEqualToAnchor:banner.centerYAnchor],
        [bannerIcon.widthAnchor constraintEqualToConstant:20],
        [bannerIcon.heightAnchor constraintEqualToConstant:20],
        [bannerIcon.leadingAnchor constraintEqualToAnchor:banner.centerXAnchor constant:-52],
        [bannerLabel.leadingAnchor constraintEqualToAnchor:bannerIcon.trailingAnchor constant:8],
        [bannerLabel.centerYAnchor constraintEqualToAnchor:banner.centerYAnchor],

        [createHeader.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:16],
        [createHeader.topAnchor constraintEqualToAnchor:banner.bottomAnchor constant:12],

        [grid.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:14],
        [grid.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-14],
        [grid.topAnchor constraintEqualToAnchor:createHeader.bottomAnchor constant:7],

        [funHeader.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:16],
        [funHeader.topAnchor constraintEqualToAnchor:grid.bottomAnchor constant:11],

        [games.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:14],
        [games.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-14],
        [games.topAnchor constraintEqualToAnchor:funHeader.bottomAnchor constant:7],

        [hairline.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [hairline.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [hairline.topAnchor constraintEqualToAnchor:games.bottomAnchor constant:11],
        [hairline.heightAnchor constraintEqualToConstant:0.5],

        [gear.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:16],
        [gear.topAnchor constraintEqualToAnchor:hairline.bottomAnchor constant:10],
        [gear.widthAnchor constraintEqualToConstant:18],
        [gear.heightAnchor constraintEqualToConstant:18],
        [settings.leadingAnchor constraintEqualToAnchor:gear.trailingAnchor constant:7],
        [settings.centerYAnchor constraintEqualToAnchor:gear.centerYAnchor],
        [chevron.leadingAnchor constraintEqualToAnchor:settings.trailingAnchor constant:5],
        [chevron.centerYAnchor constraintEqualToAnchor:gear.centerYAnchor],

        [plus.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-14],
        [plus.centerYAnchor constraintEqualToAnchor:gear.centerYAnchor],
        [plus.widthAnchor constraintEqualToConstant:28],
        [plus.heightAnchor constraintEqualToConstant:28],
        [balance.trailingAnchor constraintEqualToAnchor:plus.leadingAnchor constant:-8],
        [balance.centerYAnchor constraintEqualToAnchor:gear.centerYAnchor],
        [coin.trailingAnchor constraintEqualToAnchor:balance.leadingAnchor constant:-6],
        [coin.centerYAnchor constraintEqualToAnchor:gear.centerYAnchor],
        [coin.widthAnchor constraintEqualToConstant:16],
        [coin.heightAnchor constraintEqualToConstant:16],
    ]];
}

// The store in one panel: a balance line, the gold website button, a plan
// card, and the gift box claim — the shapes that make up the real store.
- (void)buildStoreDemo {
    UIView *panel = [self demoPanel:312];
    self.storeDemoView = panel;

    UIView *coin = [UIView new];
    coin.backgroundColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];
    coin.layer.cornerRadius = 11;
    coin.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:coin];

    UILabel *balance = [self demoLabel:@"1,000" color:UIColor.whiteColor font:16 weight:UIFontWeightSemibold];
    [panel addSubview:balance];

    UIView *webButton = [UIView new];
    webButton.backgroundColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];
    webButton.layer.cornerRadius = 24;
    webButton.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:webButton];
    UILabel *webTitle = [self demoLabel:NSLocalizedStringWithDefaultValue(@"EZCoinStore.WebStore.Title", nil, [NSBundle mainBundle], @"Buy coins on our website", nil)
                                   color:[UIColor colorWithRed:0.05 green:0.06 blue:0.16 alpha:1] font:16 weight:UIFontWeightHeavy];
    webTitle.textAlignment = NSTextAlignmentCenter;
    [webButton addSubview:webTitle];

    UIView *card = [UIView new];
    card.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    card.layer.cornerRadius = 14;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:card];
    UILabel *cardTitle = [self demoLabel:NSLocalizedString(@"EZTutorial.CoinStore.Title", nil)
                                   color:UIColor.whiteColor font:16 weight:UIFontWeightBold];
    [card addSubview:cardTitle];
    UIView *cardBar = [self skeletonBar:150 color:[UIColor colorWithWhite:1 alpha:0.45]];
    [card addSubview:cardBar];

    // The 4-hour claim: a gift box and what it pays — coins and spins, both.
    UIView *giftCircle = [UIView new];
    giftCircle.backgroundColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:0.16];
    giftCircle.layer.cornerRadius = 17;
    giftCircle.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:giftCircle];
    UIImageView *giftIcon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"gift.fill"]];
    giftIcon.tintColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.1 alpha:1];
    giftIcon.contentMode = UIViewContentModeScaleAspectFit;
    giftIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [giftCircle addSubview:giftIcon];
    UILabel *giftLabel = [self demoLabel:
        NSLocalizedStringWithDefaultValue(@"EZTutorial.CoinStore.FreeClaim", nil, [NSBundle mainBundle],
                                          @"Free coins + free spins every 4 hours", nil)
        color:UIColor.whiteColor font:15 weight:UIFontWeightSemibold];
    giftLabel.adjustsFontSizeToFitWidth = YES;
    giftLabel.minimumScaleFactor = 0.75;
    [panel addSubview:giftLabel];

    [NSLayoutConstraint activateConstraints:@[
        [coin.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:18],
        [coin.topAnchor constraintEqualToAnchor:panel.topAnchor constant:18],
        [coin.widthAnchor constraintEqualToConstant:22],
        [coin.heightAnchor constraintEqualToConstant:22],
        [balance.leadingAnchor constraintEqualToAnchor:coin.trailingAnchor constant:8],
        [balance.centerYAnchor constraintEqualToAnchor:coin.centerYAnchor],

        [webButton.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:16],
        [webButton.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-16],
        [webButton.topAnchor constraintEqualToAnchor:coin.bottomAnchor constant:18],
        [webButton.heightAnchor constraintEqualToConstant:48],
        [webTitle.centerXAnchor constraintEqualToAnchor:webButton.centerXAnchor],
        [webTitle.centerYAnchor constraintEqualToAnchor:webButton.centerYAnchor],

        [card.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:16],
        [card.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-16],
        [card.topAnchor constraintEqualToAnchor:webButton.bottomAnchor constant:16],
        [card.heightAnchor constraintEqualToConstant:76],
        [cardTitle.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [cardTitle.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [cardBar.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [cardBar.topAnchor constraintEqualToAnchor:cardTitle.bottomAnchor constant:12],

        [giftCircle.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:16],
        [giftCircle.topAnchor constraintEqualToAnchor:card.bottomAnchor constant:14],
        [giftCircle.widthAnchor constraintEqualToConstant:34],
        [giftCircle.heightAnchor constraintEqualToConstant:34],
        [giftIcon.centerXAnchor constraintEqualToAnchor:giftCircle.centerXAnchor],
        [giftIcon.centerYAnchor constraintEqualToAnchor:giftCircle.centerYAnchor],
        [giftIcon.widthAnchor constraintEqualToConstant:19],
        [giftIcon.heightAnchor constraintEqualToConstant:19],
        [giftLabel.leadingAnchor constraintEqualToAnchor:giftCircle.trailingAnchor constant:10],
        [giftLabel.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-14],
        [giftLabel.centerYAnchor constraintEqualToAnchor:giftCircle.centerYAnchor],
    ]];
}

#pragma mark - Paging

- (void)refreshPageAnimated:(BOOL)animated {
    NSArray<NSString *> *titles = @[
        NSLocalizedString(@"EZTutorial.Welcome.Title", nil),
        NSLocalizedString(@"EZTutorial.Chat.Title", nil),
        NSLocalizedString(@"EZTutorial.Navigate.Title", nil),
        NSLocalizedString(@"EZTutorial.CoinStore.Title", nil)
    ];
    NSArray<NSString *> *bodies = @[
        NSLocalizedString(@"EZTutorial.Welcome.Body", nil),
        NSLocalizedString(@"EZTutorial.Chat.Body", nil),
        NSLocalizedString(@"EZTutorial.Navigate.Body", nil),
        NSLocalizedString(@"EZTutorial.CoinStore.Body", nil)
    ];
    void (^changes)(void) = ^{
        self.titleLabel.text = titles[(NSUInteger)self.pageIndex];
        self.bodyLabel.text = bodies[(NSUInteger)self.pageIndex];
        self.pageControl.currentPage = self.pageIndex;
        self.backButton.hidden = self.pageIndex == 0;
        NSString *next = self.pageIndex == self.pageControl.numberOfPages - 1
            ? NSLocalizedString(@"EZTutorial.GetStarted", nil) : NSLocalizedString(@"EZTutorial.Next", nil);
        [self.nextButton setTitle:next forState:UIControlStateNormal];
        self.heroIcon.hidden = self.pageIndex != 0;
        self.welcomeTitleTopConstraint.active = self.pageIndex == 0;
        self.demoTitleTopConstraint.active = self.pageIndex != 0;
        self.chatDemoView.hidden = self.pageIndex != 1;
        self.menuDemoView.hidden = self.pageIndex != 2;
        self.storeDemoView.hidden = self.pageIndex != 3;
    };
    if (animated) [UIView transitionWithView:self.view duration:0.22 options:UIViewAnimationOptionTransitionCrossDissolve animations:changes completion:nil];
    else changes();
}

- (void)nextTapped { if (self.pageIndex + 1 < self.pageControl.numberOfPages) { self.pageIndex++; [self refreshPageAnimated:YES]; } else [self finishTutorial]; }
- (void)backTapped { if (self.pageIndex > 0) { self.pageIndex--; [self refreshPageAnimated:YES]; } }

- (void)finishTutorial {
    BOOL shouldOpenCoinStore = self.pageIndex == self.pageControl.numberOfPages - 1;
    __weak UIViewController *presenter = self.presentingViewController;
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:[EZFirstRunTutorialViewController completionKey]];
    [self dismissViewControllerAnimated:YES completion:^{
        if (!shouldOpenCoinStore || !presenter) return;
        EZCoinStoreViewController *store = [EZCoinStoreViewController new];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:store];
        nav.modalPresentationStyle = UIModalPresentationFormSheet;
        [presenter presentViewController:nav animated:YES completion:nil];
    }];
}

@end
