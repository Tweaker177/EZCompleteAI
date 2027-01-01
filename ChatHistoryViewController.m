// ChatHistoryViewController.m
// EZCompleteUI
//
// Purpose:
//   The slide-out drawer: search, a New Chat button, the Create & Library
//   feature cards, a Have Fun row (Slots opens the slot picker, Blackjack
//   and Roulette open their lobbies), the recent chat threads, and a bottom
//   bar with Settings and the coin balance.
//
//   Feature and game cards fire the same navigation actions the old list
//   rows did, plus gameBlackjack / gameRoulette for the two lobbies.

#import "ChatHistoryViewController.h"
#import "BRGameArtStore.h"
#import "helpers.h"
#import "EZTheme.h"
#import "EZEntitlementManager.h"
#import "EZDubbingViewController.h"
#import "EZChordGuideViewController.h"
#import "EZAudioEditorViewController.h"
#import "MemoriesViewController.h"
#import "EZRewardsManager.h"
#import "BRTextInputSheetViewController.h"

static NSString * const kCellID        = @"EZThreadCell";
static NSString * const kNewChatCellID = @"EZDrawerNewChatCell";
static NSString * const kGridCellID    = @"EZDrawerGridCell";
static NSString * const kGamesCellID   = @"EZDrawerGamesCell";

static const NSInteger kSectionNewChat  = 0;
static const NSInteger kSectionFeatures = 1;
static const NSInteger kSectionGames    = 2;
static const NSInteger kSectionThreads  = 3;

@interface ChatHistoryViewController () <UISearchBarDelegate>
@property (nonatomic, strong) NSArray<EZChatThread *> *allThreads;
@property (nonatomic, strong) NSArray<EZChatThread *> *threads;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, assign) NSUInteger reloadGeneration;
@property (nonatomic, assign) BOOL loadingThreads;
@property (nonatomic, assign) BOOL reloadQueued;
@property (nonatomic, assign) BOOL recentExpanded;
@property (nonatomic, strong) UIView *bottomBar;
@property (nonatomic, strong) UIView *restoreOverlayView;
@property (nonatomic, strong) UIView *restoreCardView;
@property (nonatomic, assign) BOOL restoreDismissing;
@property (nonatomic, strong) UILabel *coinBarLabel;
@property (nonatomic, assign) CGFloat bottomBarHeight;
@end

// The game picker's color grading, shared with the drawer cards so a
// game wears the same colors in both places.
static UIColor *EZDrawerLighten(UIColor *color, CGFloat amount) {
    CGFloat r, g, b, a;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) return color;
    return [UIColor colorWithRed:r + (1 - r) * amount green:g + (1 - g) * amount blue:b + (1 - b) * amount alpha:a];
}

static UIColor *EZDrawerDarken(UIColor *color, CGFloat amount) {
    CGFloat r, g, b, a;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) return color;
    CGFloat scale = 1 - amount;
    return [UIColor colorWithRed:r * scale green:g * scale blue:b * scale alpha:a];
}

// Picker hero art (Resources/PickerArt/*.jpg.b64), decoded once and
// cached; the Have Fun cards wear it as their full background, the
// same art the game picker shows for that game.
static UIImage *EZDrawerPickerArt(NSString *name) {
    if (!name.length) return nil;
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [[NSCache alloc] init]; });
    UIImage *cached = [cache objectForKey:name];
    if (cached) return cached;
    UIImage *image = [BRGameArtStore imageNamed:name];
    if (image) [cache setObject:image forKey:name];
    return image;
}

// A card whose background is a vertical gradient — the game's color
// lightened at the top, darkened at the bottom, like the game
// picker's cards.
@interface EZGradientCardView : UIView
- (void)setGradientTopColor:(UIColor *)topColor bottomColor:(UIColor *)bottomColor;
@end

@implementation EZGradientCardView {
    CAGradientLayer *_gradientLayer;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _gradientLayer = [CAGradientLayer layer];
        _gradientLayer.startPoint = CGPointMake(0.5, 0);
        _gradientLayer.endPoint = CGPointMake(0.5, 1);
        [self.layer insertSublayer:_gradientLayer atIndex:0];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _gradientLayer.frame = self.bounds;
}

- (void)setGradientTopColor:(UIColor *)topColor bottomColor:(UIColor *)bottomColor {
    _gradientLayer.colors = @[(id)topColor.CGColor, (id)bottomColor.CGColor];
}

@end

@implementation ChatHistoryViewController

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Lifecycle
// ─────────────────────────────────────────────────────────────────────────────

- (void)viewDidLoad {
    [super viewDidLoad];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(gameArtDidDownload) name:BRGameArtStoreDidDownloadNotification object:nil];

    // Wordmark in place of the centered nav title, styled like the
    // design mockup: "EZ" in gold, the rest in white, at the leading
    // edge of the bar.
    UILabel *wordmark = [[UILabel alloc] init];
    NSString *appName = NSLocalizedString(@"EZNav.AppTitle", nil);
    NSMutableAttributedString *wordmarkText = [[NSMutableAttributedString alloc] initWithString:appName];
    [wordmarkText addAttribute:NSFontAttributeName
                         value:[UIFont systemFontOfSize:20 weight:UIFontWeightBold]
                         range:NSMakeRange(0, appName.length)];
    [wordmarkText addAttribute:NSForegroundColorAttributeName
                         value:[EZTheme primaryTextColor]
                         range:NSMakeRange(0, appName.length)];
    if ([appName hasPrefix:@"EZ"]) {
        [wordmarkText addAttribute:NSForegroundColorAttributeName
                             value:[EZTheme goldColor]
                             range:NSMakeRange(0, 2)];
    }
    wordmark.attributedText = wordmarkText;
    [wordmark sizeToFit];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:wordmark];

    // Left to right: brain opens Memories, gift box opens Winter
    // Rewards, X closes the drawer back to the active chat.
    // rightBarButtonItems runs right-to-left, so X comes first here.
    UIBarButtonItem *memoriesItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"brain.head.profile"]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(openMemories)];
    memoriesItem.tintColor = [EZTheme goldColor];
    memoriesItem.accessibilityLabel = NSLocalizedString(@"EZNav.Memories", nil);
    UIBarButtonItem *closeItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"xmark"]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(closeDrawerTapped)];
    closeItem.tintColor = [EZTheme goldColor];
    closeItem.accessibilityLabel = NSLocalizedString(@"EZNav.Close", nil);
    self.navigationItem.rightBarButtonItems = @[
        closeItem,
        [EZRewardsManager.shared barButtonItemPresentingFrom:self],
        memoriesItem,
    ];

    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:kCellID];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:kNewChatCellID];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:kGridCellID];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:kGamesCellID];
    self.tableView.rowHeight          = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 70;
    self.view.backgroundColor      = [EZTheme chatBackgroundColor];
    self.tableView.backgroundColor = [EZTheme chatBackgroundColor];
    self.tableView.separatorColor  = [EZTheme hairlineColor];
    self.tableView.tintColor       = [EZTheme goldColor];

    [self setupSearchBar];
    self.tableView.tableHeaderView = self.searchBar;
    [self setupBottomBar];
    [self reload];
}

- (void)dealloc {
    // The restore card is parented to the window, not to this view — if
    // the drawer goes away while the card is up, nothing else removes it.
    [self.restoreOverlayView removeFromSuperview];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.restoreOverlayView) {
        [self dismissRestoreCardWithCompletion:nil];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshCoinBar];
    // coinBalance is only a cache — nil on a fresh launch until some
    // entitlement response lands — so fetch the real balance every time
    // the drawer opens instead of showing whatever stale value (or 0)
    // the cache happens to hold.
    __weak typeof(self) weakSelf = self;
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
        [weakSelf refreshCoinBar];
    }];
    [self reload];
}

// First-play art downloads land one file at a time; coalesce the
// reloads so a fresh install does not reload the drawer per image.
- (void)gameArtDidDownload {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reloadForDownloadedArt) object:nil];
    [self performSelector:@selector(reloadForDownloadedArt) withObject:nil afterDelay:0.5];
}
- (void)reloadForDownloadedArt { [self.tableView reloadData]; }

- (void)reload {
    // viewDidLoad and viewWillAppear both land here on first open, and
    // the drawer is retained for the life of the app. Coalesce instead
    // of running two full archive scans at once; a mutation during a
    // scan queues one trailing pass via reloadAfterMutation.
    if (self.loadingThreads) return;
    NSUInteger generation = ++self.reloadGeneration;
    self.loadingThreads = YES;
    [self.tableView reloadData];
    for (UIBarButtonItem *item in self.navigationItem.rightBarButtonItems) {
        item.enabled = YES;
    }
    // Thread JSON files can be very large because they contain full message
    // history and image metadata. Keep that filesystem/JSON work off the main
    // queue so the navigation drawer can slide in immediately.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<EZChatThread *> *loadedThreads = @[];
        @try {
            loadedThreads = EZThreadList() ?: @[];
        } @catch (NSException *exception) {
            // An uncaught throw on this queue crashes the app the
            // moment history opens; an empty list with a log line
            // is recoverable, a crash is not.
            EZLogf(EZLogLevelError, @"HISTORY",
                   @"Thread list load failed: %@", exception.name);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.reloadGeneration) {
                self.loadingThreads = NO;
                return;
            }
            self.allThreads = loadedThreads;
            self.loadingThreads = NO;
            [self applySearchFilter];
            if (self.reloadQueued) {
                self.reloadQueued = NO;
                [self reload];
            }
        });
    });
}

- (void)reloadAfterMutation {
    if (self.loadingThreads) {
        self.reloadQueued = YES;
        return;
    }
    [self reload];
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Search
// ─────────────────────────────────────────────────────────────────────────────

- (void)setupSearchBar {
    if (self.searchBar) return;
    self.searchBar                     = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 52)];
    self.searchBar.autoresizingMask    = UIViewAutoresizingFlexibleWidth;
    self.searchBar.placeholder         = NSLocalizedStringWithDefaultValue(@"EZNav.SearchPlaceholder", nil, [NSBundle mainBundle], @"Search chats & features", nil);
    self.searchBar.delegate            = self;
    EZInstallKeyboardDoneBar(self.searchBar.searchTextField);
    self.searchBar.showsCancelButton   = NO;
    self.searchBar.barStyle            = UIBarStyleBlack;
    self.searchBar.tintColor           = [EZTheme goldColor];
    // No bar of its own: without this the search bar paints its default
    // bar background as a band across the drawer (visible in the first
    // build's screenshot) instead of blending into the drawer.
    self.searchBar.backgroundColor     = [EZTheme chatBackgroundColor];
    self.searchBar.backgroundImage     = [[UIImage alloc] init];
    if (@available(iOS 13.0, *)) {
        self.searchBar.searchTextField.backgroundColor = [EZTheme cardColor];
        self.searchBar.searchTextField.textColor       = [EZTheme primaryTextColor];
    }
}

- (NSString *)searchText {
    return [self.searchBar.text stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

- (BOOL)isSearching {
    return [self searchText].length > 0;
}

- (void)applySearchFilter {
    NSString *text = [self searchText];
    if (text.length == 0) {
        self.threads = self.allThreads;
    } else {
        NSPredicate *predicate = [NSPredicate predicateWithBlock:^BOOL(EZChatThread *thread, NSDictionary *bindings) {
            NSString *title = thread.title ?: @"";
            return [title rangeOfString:text options:NSCaseInsensitiveSearch].location != NSNotFound;
        }];
        self.threads = [self.allThreads filteredArrayUsingPredicate:predicate];
    }
    [self.tableView reloadData];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self applySearchFilter];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Drawer content (features & games)
// ─────────────────────────────────────────────────────────────────────────────

// Each entry: title, subtitle, SF Symbol icon, navigation action.
- (NSArray<NSDictionary *> *)featureItems {
    // No subtitles on these cards: every one of them only restated
    // what the title already says, and the title gets the room instead.
    // Every card wears a color now, drawn from the game picker's
    // palette so the drawer and the casino grade the same way.
    return @[
        @{ @"title": NSLocalizedString(@"EZNav.PhotoGallery", nil),
           @"icon": @"photo.on.rectangle.angled", @"action": @"gallery",
           @"color": [UIColor colorWithRed:0.45 green:0.08 blue:0.38 alpha:1] },
        @{ @"title": NSLocalizedString(@"EZNav.TextToSpeech", nil),
           @"icon": @"mic.fill", @"action": @"tts",
           @"color": [UIColor colorWithRed:0.05 green:0.34 blue:0.38 alpha:1] },
        @{ @"title": NSLocalizedStringWithDefaultValue(@"EZNav.Music", nil, [NSBundle mainBundle], @"Music", nil),
           @"icon": @"music.note", @"action": @"music",
           @"color": [UIColor colorWithRed:0.13 green:0.10 blue:0.48 alpha:1] },
        @{ @"title": NSLocalizedStringWithDefaultValue(@"EZNav.Dubbing", nil, [NSBundle mainBundle], @"Dubbing", nil),
           @"icon": @"captions.bubble.fill", @"action": @"dubbing",
           @"color": [UIColor colorWithRed:0.25 green:0.15 blue:0.40 alpha:1] },
        @{ @"title": NSLocalizedStringWithDefaultValue(@"EZNav.ChordGuide", nil, [NSBundle mainBundle], @"Chord Guide", nil),
           @"icon": @"music.note.list", @"action": @"chordGuide",
           @"color": [UIColor colorWithRed:0.36 green:0.22 blue:0.04 alpha:1] },
        @{ @"title": NSLocalizedString(@"EZNav.Files", nil),
           @"icon": @"folder.fill", @"action": @"files",
           @"color": [UIColor colorWithRed:0.04 green:0.09 blue:0.22 alpha:1] },
        @{ @"title": NSLocalizedString(@"EZNav.Sounds", nil),
           @"icon": @"waveform", @"action": @"sounds",
           @"color": [UIColor colorWithRed:0.05 green:0.26 blue:0.45 alpha:1] },
        @{ @"title": NSLocalizedString(@"EZNav.VoiceCloning", nil),
           @"icon": @"person.2.fill", @"action": @"cloning",
           @"color": [UIColor colorWithRed:0.04 green:0.23 blue:0.27 alpha:1] },
        @{ @"title": NSLocalizedString(@"EZAudioEditor.Title", nil),
           @"icon": @"scissors", @"action": @"audioEditor",
           @"color": [UIColor colorWithRed:0.34 green:0.08 blue:0.16 alpha:1] },
    ];
}

// Slots opens the existing slot game picker; Blackjack and Roulette open
// their lobbies directly.
- (NSArray<NSDictionary *> *)gameItems {
    return @[
        // Card art backgrounds, no icons: Slots wears the Classic card
        // (there is no generic slots art).
        @{ @"title": NSLocalizedStringWithDefaultValue(@"EZNav.Game.Slots", nil, [NSBundle mainBundle], @"Slots", nil),
           @"art": @"classic", @"action": @"brainRot",
           @"color": [UIColor colorWithRed:0.17 green:0.12 blue:0.03 alpha:1] },
        // The table games carry their game-picker card art over
        // their picker colors (deep green felt, deep red).
        @{ @"title": NSLocalizedStringWithDefaultValue(@"BRSlot.Picker.Blackjack.Title", nil, [NSBundle mainBundle], @"Blackjack", nil),
           @"art": @"blackjack", @"action": @"gameBlackjack",
           @"color": [UIColor colorWithRed:0.03 green:0.30 blue:0.17 alpha:1] },
        @{ @"title": NSLocalizedStringWithDefaultValue(@"BRSlot.Picker.Roulette.Title", nil, [NSBundle mainBundle], @"Roulette", nil),
           @"art": @"roulette", @"action": @"gameRoulette",
           @"color": [UIColor colorWithRed:0.45 green:0.06 blue:0.10 alpha:1] },
    ];
}

- (NSArray<NSDictionary *> *)filteredItems:(NSArray<NSDictionary *> *)items {
    NSString *text = [self searchText];
    if (text.length == 0) return items;
    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    for (NSDictionary *item in items) {
        NSString *title = item[@"title"] ?: @"";
        if ([title rangeOfString:text options:NSCaseInsensitiveSearch].location != NSNotFound) {
            [matches addObject:item];
        }
    }
    return matches;
}

- (void)closeDrawerTapped {
    // Back to the chat that was already open — no new chat, no reload.
    if (self.closeHandler) self.closeHandler();
}

- (void)openMemories {
    MemoriesViewController *memories = [[MemoriesViewController alloc] init];
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:memories];
    navigation.navigationBar.standardAppearance = [EZTheme navigationBarAppearance];
    navigation.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    navigation.navigationBar.tintColor = [EZTheme goldColor];
    [self presentViewController:navigation animated:YES completion:nil];
}

- (void)drawerCardTapped:(UITapGestureRecognizer *)gesture {
    NSString *action = gesture.view.accessibilityIdentifier;
    if ([action isEqualToString:@"dubbing"]) {
        EZDubbingViewController *dubbing = [[EZDubbingViewController alloc] init];
        UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:dubbing];
        navigation.navigationBar.standardAppearance = [EZTheme navigationBarAppearance];
        navigation.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
        navigation.navigationBar.tintColor = [EZTheme goldColor];
        [self presentViewController:navigation animated:YES completion:nil];
        return;
    }
    if ([action isEqualToString:@"chordGuide"]) {
        EZChordGuideViewController *guide = [[EZChordGuideViewController alloc] init];
        UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:guide];
        navigation.navigationBar.standardAppearance = [EZTheme navigationBarAppearance];
        navigation.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
        navigation.navigationBar.tintColor = [EZTheme goldColor];
        [self presentViewController:navigation animated:YES completion:nil];
        return;
    }
    if ([action isEqualToString:@"audioEditor"]) {
        EZAudioEditorViewController *editor = [[EZAudioEditorViewController alloc] init];
        UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:editor];
        navigation.navigationBar.standardAppearance = [EZTheme navigationBarAppearance];
        navigation.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
        navigation.navigationBar.tintColor = [EZTheme goldColor];
        [self presentViewController:navigation animated:YES completion:nil];
        return;
    }
    if (action.length > 0 && self.navigationActionHandler) {
        self.navigationActionHandler(action);
    }
}

// Splits a multi-word title into two lines at the space nearest the
// middle of the string. One-word titles (and titles already carrying
// a line break) pass through unchanged. Works on the localized
// string as-is, so no per-language layout is needed.
- (NSString *)twoLineTitle:(NSString *)title {
    if (!title || [title containsString:@"\n"]) return title;
    NSRange spaceRange = [title rangeOfString:@" "];
    if (spaceRange.location == NSNotFound) return title;
    NSUInteger middle = title.length / 2;
    NSUInteger best = spaceRange.location;
    NSUInteger searchFrom = spaceRange.location + 1;
    while (searchFrom < title.length) {
        NSRange next = [title rangeOfString:@" "
                                    options:0
                                      range:NSMakeRange(searchFrom, title.length - searchFrom)];
        if (next.location == NSNotFound) break;
        if (labs((NSInteger)next.location - (NSInteger)middle) < labs((NSInteger)best - (NSInteger)middle)) {
            best = next.location;
        }
        searchFrom = next.location + 1;
    }
    return [[[title substringToIndex:best] stringByAppendingString:@"\n"]
        stringByAppendingString:[title substringFromIndex:best + 1]];
}

- (UIView *)cardWithIcon:(NSString *)icon
                     art:(NSString *)art
                   title:(NSString *)title
                subtitle:(NSString *)subtitle
                  action:(NSString *)action
                vertical:(BOOL)vertical
                   color:(UIColor *)color {
    UIImage *artImage = EZDrawerPickerArt(art);
    UIView *card = color ? [[EZGradientCardView alloc] init] : [[UIView alloc] init];
    if (color) {
        // Game-picker treatment: the game's gradient, its wider
        // corners, and the picker's hairline border.
        [(EZGradientCardView *)card setGradientTopColor:EZDrawerLighten(color, 0.30)
                                            bottomColor:EZDrawerDarken(color, 0.45)];
        card.layer.cornerRadius = 18;
        if (artImage) {
            // Art cards get a light gold frame so the image stands
            // out from the drawer background.
            card.layer.borderWidth = 1.5;
            card.layer.borderColor = [[EZTheme goldColor] colorWithAlphaComponent:0.55].CGColor;
        } else {
            card.layer.borderWidth = 1;
            card.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;
        }
    } else {
        card.backgroundColor = [EZTheme cardColor];
        card.layer.cornerRadius = 14;
    }
    card.layer.masksToBounds = YES;
    if (artImage) {
        // Full-card art background under a bottom scrim so the title
        // and subtitle stay readable; the gradient color underneath
        // is the fallback if the art ever fails to decode.
        UIImageView *artView = [[UIImageView alloc] initWithImage:artImage];
        artView.contentMode = UIViewContentModeScaleAspectFill;
        artView.clipsToBounds = YES;
        artView.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:artView];
        EZGradientCardView *scrim = [[EZGradientCardView alloc] init];
        [scrim setGradientTopColor:[UIColor colorWithRed:0.02 green:0.02 blue:0.10 alpha:0.05]
                       bottomColor:[UIColor colorWithRed:0.02 green:0.02 blue:0.10 alpha:0.88]];
        scrim.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:scrim];
        [NSLayoutConstraint activateConstraints:@[
            [artView.topAnchor constraintEqualToAnchor:card.topAnchor],
            [artView.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
            [artView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
            [artView.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
            [scrim.topAnchor constraintEqualToAnchor:card.topAnchor],
            [scrim.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
            [scrim.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
            [scrim.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
        ]];
    }
    card.accessibilityIdentifier = action;
    card.userInteractionEnabled = YES;
    [card addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(drawerCardTapped:)]];

    // Art cards carry no icon; feature cards keep their gold glyph.
    UIImageView *iconView = nil;
    if (icon.length) {
        iconView = [[UIImageView alloc] initWithImage:
            [UIImage systemImageNamed:icon]];
        iconView.tintColor = [EZTheme goldColor];
        iconView.contentMode = UIViewContentModeScaleAspectFit;
        iconView.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:iconView];
    }

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.textColor = [EZTheme primaryTextColor];
    titleLabel.adjustsFontSizeToFitWidth = YES;
    titleLabel.minimumScaleFactor = 0.7;
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:titleLabel];
    if (vertical) {
        titleLabel.text = title;
        // Game card titles sit centered on the card, so a short
        // title lines up with the longer ones beside it.
        titleLabel.textAlignment = NSTextAlignmentCenter;
        // Colored game cards take the picker's title weight too.
        titleLabel.font = color ? [UIFont systemFontOfSize:16 weight:UIFontWeightBlack]
                                : [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        titleLabel.numberOfLines = 1;
    } else {
        // A multi-word title goes on two lines — split at the space
        // nearest the middle of the string, so the lines come out
        // balanced in any language — and the font steps up a size
        // with the extra room. Single-word titles stay on one line.
        titleLabel.text = [self twoLineTitle:title];
        titleLabel.textAlignment = NSTextAlignmentCenter;
        titleLabel.font = color ? [UIFont systemFontOfSize:17 weight:UIFontWeightBlack]
                                : [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
        titleLabel.numberOfLines = 2;
        titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    }

    // The subtitle is optional: most cards have none, and the title
    // takes the full card. When one is present it wraps to a second
    // line rather than truncating, and the card grows to fit (both
    // layouts pin the last label to the card's bottom edge).
    UILabel *subtitleLabel = nil;
    if (subtitle.length) {
        subtitleLabel = [[UILabel alloc] init];
        subtitleLabel.text = subtitle;
        subtitleLabel.font = [UIFont systemFontOfSize:12];
        // On a colored card the second line is the picker's premise
        // gray; on a plain card it is the theme's secondary text.
        subtitleLabel.textColor = artImage ? [UIColor colorWithWhite:0.88 alpha:1]
                                  : color ? [UIColor colorWithWhite:0.72 alpha:1]
                                        : [EZTheme secondaryTextColor];
        subtitleLabel.numberOfLines = 2;
        subtitleLabel.lineBreakMode = NSLineBreakByWordWrapping;
        subtitleLabel.textAlignment = NSTextAlignmentCenter;
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:subtitleLabel];
    }

    if (vertical) {
        NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray array];
        if (iconView) {
            [constraints addObjectsFromArray:@[
                [iconView.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
                [iconView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
                [iconView.widthAnchor constraintEqualToConstant:26],
                [iconView.heightAnchor constraintEqualToConstant:26],
                [titleLabel.topAnchor constraintEqualToAnchor:iconView.bottomAnchor constant:8],
            ]];
        } else {
            // No icon: the art fills the card and the title sits in
            // the scrim at the bottom (pinned below). Taller than
            // the feature cards so the art stands out.
            [constraints addObject:[card.heightAnchor constraintGreaterThanOrEqualToConstant:136]];
        }
        // Symmetric insets, so the centered title is centered on
        // the card itself.
        [constraints addObjectsFromArray:@[
            [titleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:8],
            [titleLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-8],
        ]];
        if (subtitleLabel) {
            [constraints addObjectsFromArray:@[
                [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
                [subtitleLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
                [subtitleLabel.trailingAnchor constraintEqualToAnchor:titleLabel.trailingAnchor],
                [subtitleLabel.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
            ]];
        } else {
            [constraints addObject:[titleLabel.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12]];
        }
        [NSLayoutConstraint activateConstraints:constraints];
    } else {
        // The icon and title center on the card as one group, so
        // every home button lines up the same way regardless of
        // title length.
        UILayoutGuide *group = [[UILayoutGuide alloc] init];
        [card addLayoutGuide:group];
        NSMutableArray<NSLayoutConstraint *> *constraints = [@[
            [group.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
            [group.leadingAnchor constraintEqualToAnchor:iconView.leadingAnchor],
            [group.trailingAnchor constraintEqualToAnchor:titleLabel.trailingAnchor],
            [iconView.leadingAnchor constraintGreaterThanOrEqualToAnchor:card.leadingAnchor constant:8],
            [iconView.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
            [iconView.widthAnchor constraintEqualToConstant:24],
            [iconView.heightAnchor constraintEqualToConstant:24],
            [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:10],
            [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:card.trailingAnchor constant:-8],
            // Room for the icon and margins, so a long title shrinks
            // to fit instead of pushing the group off center.
            [titleLabel.widthAnchor constraintLessThanOrEqualToAnchor:card.widthAnchor constant:-50],
        ] mutableCopy];
        if (subtitleLabel) {
            [constraints addObjectsFromArray:@[
                [titleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
                [subtitleLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
                [subtitleLabel.trailingAnchor constraintEqualToAnchor:titleLabel.trailingAnchor],
                [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
                [subtitleLabel.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
            ]];
        } else {
            [constraints addObject:[titleLabel.centerYAnchor constraintEqualToAnchor:card.centerYAnchor]];
        }
        [NSLayoutConstraint activateConstraints:constraints];
    }
    return card;
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Bottom bar (Settings + coins)
// ─────────────────────────────────────────────────────────────────────────────

- (void)setupBottomBar {
    if (self.bottomBar) return;
    UIView *bar = [[UIView alloc] init];
    bar.backgroundColor = [EZTheme chatBackgroundColor];
    bar.layer.zPosition = 10;

    UIView *hairline = [[UIView alloc] init];
    hairline.backgroundColor = [EZTheme hairlineColor];
    hairline.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:hairline];

    UIButton *settingsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [settingsButton setImage:[UIImage systemImageNamed:@"gearshape.fill"]
                    forState:UIControlStateNormal];
    [settingsButton setTitle:[NSString stringWithFormat:@" %@ ",
        NSLocalizedString(@"EZNav.Settings", nil)] forState:UIControlStateNormal];
    [settingsButton setTitleColor:[EZTheme primaryTextColor] forState:UIControlStateNormal];
    settingsButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    settingsButton.tintColor = [EZTheme goldColor];
    settingsButton.accessibilityIdentifier = @"settings";
    [settingsButton addTarget:self action:@selector(bottomBarButtonTapped:)
             forControlEvents:UIControlEventTouchUpInside];
    settingsButton.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:settingsButton];

    UIImageView *chevron = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"chevron.right"]];
    chevron.tintColor = [EZTheme secondaryTextColor];
    chevron.contentMode = UIViewContentModeScaleAspectFit;
    chevron.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:chevron];

    self.coinBarLabel = [[UILabel alloc] init];
    self.coinBarLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.coinBarLabel.textColor = [EZTheme primaryTextColor];
    self.coinBarLabel.numberOfLines = 1;
    self.coinBarLabel.adjustsFontSizeToFitWidth = YES;
    self.coinBarLabel.minimumScaleFactor = 0.8;
    self.coinBarLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:self.coinBarLabel];

    UIButton *plusButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [plusButton setTitle:@"+" forState:UIControlStateNormal];
    [plusButton setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
    plusButton.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    plusButton.backgroundColor = [EZTheme goldColor];
    plusButton.layer.cornerRadius = 14;
    plusButton.layer.masksToBounds = YES;
    plusButton.accessibilityIdentifier = @"coinStore";
    plusButton.accessibilityLabel = NSLocalizedString(@"EZNav.CoinStore", nil);
    [plusButton addTarget:self action:@selector(bottomBarButtonTapped:)
         forControlEvents:UIControlEventTouchUpInside];
    plusButton.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:plusButton];

    [NSLayoutConstraint activateConstraints:@[
        [hairline.topAnchor constraintEqualToAnchor:bar.topAnchor],
        [hairline.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor],
        [hairline.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor],
        [hairline.heightAnchor constraintEqualToConstant:0.5],
        [settingsButton.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:16],
        [settingsButton.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [chevron.leadingAnchor constraintEqualToAnchor:settingsButton.trailingAnchor constant:2],
        [chevron.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [chevron.widthAnchor constraintEqualToConstant:10],
        [chevron.heightAnchor constraintEqualToConstant:14],
        [plusButton.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-16],
        [plusButton.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [plusButton.widthAnchor constraintEqualToConstant:28],
        [plusButton.heightAnchor constraintEqualToConstant:28],
        [self.coinBarLabel.trailingAnchor constraintEqualToAnchor:plusButton.leadingAnchor constant:-8],
        [self.coinBarLabel.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        // A big balance shrinks to fit its side instead of sliding
        // under the Settings button.
        [self.coinBarLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:chevron.trailingAnchor constant:12],
    ]];

    self.bottomBar = bar;
    [self.tableView addSubview:bar];
    [self refreshCoinBar];
}

- (void)bottomBarButtonTapped:(UIButton *)sender {
    NSString *action = sender.accessibilityIdentifier;
    if (action.length > 0 && self.navigationActionHandler) {
        self.navigationActionHandler(action);
    }
}

- (void)refreshCoinBar {
    NSNumber *balance = [EZEntitlementManager shared].coinBalance;
    NSNumberFormatter *formatter = [[NSNumberFormatter alloc] init];
    formatter.numberStyle = NSNumberFormatterDecimalStyle;
    NSString *text = [formatter stringFromNumber:balance ?: @0] ?: @"0";
    self.coinBarLabel.text = [NSString stringWithFormat:@"🪙 %@", text];
}

// The bar rides as a table subview pinned to the visible bottom edge, so it
// stays put while the sections scroll under it.
- (void)layoutBottomBar {
    if (!self.bottomBar) return;
    CGFloat barHeight = 56 + self.view.safeAreaInsets.bottom;
    if (fabs(barHeight - self.bottomBarHeight) > 0.5) {
        self.bottomBarHeight = barHeight;
        UIEdgeInsets insets = self.tableView.contentInset;
        insets.bottom = barHeight;
        self.tableView.contentInset = insets;
        self.tableView.scrollIndicatorInsets = insets;
    }
    CGRect bounds = self.tableView.bounds;
    self.bottomBar.frame = CGRectMake(0,
        self.tableView.contentOffset.y + bounds.size.height - barHeight,
        bounds.size.width, barHeight);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutBottomBar];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    [self layoutBottomBar];
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Table view data source
// ─────────────────────────────────────────────────────────────────────────────

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 4;
}

- (NSUInteger)visibleThreadCount {
    if ([self isSearching] || self.recentExpanded) return self.threads.count;
    return MIN((NSUInteger)2, self.threads.count);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == kSectionThreads) {
        return self.threads.count == 0 ? 1 : (NSInteger)[self visibleThreadCount];
    }
    return 1;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == kSectionNewChat) return 76;
    if (indexPath.section == kSectionFeatures) {
        NSUInteger count = [self filteredItems:[self featureItems]].count;
        if (count == 0) return 0;
        NSUInteger rows = (count + 1) / 2;
        return rows * 76 + (rows - 1) * 10 + 20;
    }
    if (indexPath.section == kSectionGames) {
        return [self filteredItems:[self gameItems]].count == 0 ? 0 : 118;
    }
    return UITableViewAutomaticDimension;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    if (section == kSectionNewChat) return 0;
    if (section == kSectionFeatures) {
        return [self filteredItems:[self featureItems]].count == 0 ? 0 : 30;
    }
    if (section == kSectionGames) {
        return [self filteredItems:[self gameItems]].count == 0 ? 0 : 30;
    }
    return 36;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    if (section == kSectionNewChat) return nil;
    NSString *title = nil;
    if (section == kSectionFeatures) {
        title = NSLocalizedStringWithDefaultValue(@"EZNav.CreateLibrary", nil, [NSBundle mainBundle], @"CREATE & LIBRARY", nil);
    } else if (section == kSectionGames) {
        title = NSLocalizedStringWithDefaultValue(@"EZNav.HaveFun", nil, [NSBundle mainBundle], @"HAVE FUN", nil);
    } else {
        title = NSLocalizedString(@"EZNav.RecentChats", nil);
    }
    UIView *header = [[UIView alloc] init];
    header.backgroundColor = [EZTheme chatBackgroundColor];
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textColor = [EZTheme secondaryTextColor];
    label.numberOfLines = 1;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.85;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [label.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:header.trailingAnchor constant:-16],
    ]];
    if (section == kSectionThreads && ![self isSearching] && self.threads.count > 2) {
        UIButton *seeAll = [UIButton buttonWithType:UIButtonTypeSystem];
        NSString *text = self.recentExpanded
            ? NSLocalizedStringWithDefaultValue(@"EZNav.ShowLess", nil, [NSBundle mainBundle], @"Show less", nil)
            : NSLocalizedStringWithDefaultValue(@"EZNav.SeeAll", nil, [NSBundle mainBundle], @"See all", nil);
        [seeAll setTitle:[text stringByAppendingString:@" ›"] forState:UIControlStateNormal];
        [seeAll setTitleColor:[EZTheme goldColor] forState:UIControlStateNormal];
        seeAll.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        [seeAll addTarget:self action:@selector(toggleRecentExpanded)
         forControlEvents:UIControlEventTouchUpInside];
        seeAll.translatesAutoresizingMaskIntoConstraints = NO;
        [header addSubview:seeAll];
        [NSLayoutConstraint activateConstraints:@[
            [seeAll.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-16],
            [seeAll.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
            // The section title never slides under the button.
            [label.trailingAnchor constraintLessThanOrEqualToAnchor:seeAll.leadingAnchor constant:-8],
        ]];
    }
    return header;
}

// The Games button beside New Chat scrolls the drawer down to the
// Have Fun section, so the game cards are one tap away instead of a
// scroll past every Create & Library card.
- (void)gamesButtonTapped {
    [self.view endEditing:YES];
    if ([self isSearching]) {
        // A search can filter the game cards out entirely; clearing
        // it first guarantees the section being scrolled to exists.
        self.searchBar.text = @"";
        [self applySearchFilter];
    }
    [self.tableView layoutIfNeeded];
    CGRect gamesRect = [self.tableView rectForSection:kSectionGames];
    CGFloat topInset = self.tableView.adjustedContentInset.top;
    CGFloat targetY = gamesRect.origin.y - topInset;
    CGFloat maxY = self.tableView.contentSize.height
        + self.tableView.adjustedContentInset.bottom
        - self.tableView.bounds.size.height;
    targetY = MIN(targetY, MAX(-topInset, maxY));
    targetY = MAX(targetY, -topInset);
    [self.tableView setContentOffset:CGPointMake(0, targetY)
                            animated:!UIAccessibilityIsReduceMotionEnabled()];
}

- (void)toggleRecentExpanded {
    self.recentExpanded = !self.recentExpanded;
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:kSectionThreads]
                    withRowAnimation:UITableViewRowAnimationAutomatic];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {

    if (indexPath.section == kSectionNewChat) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kNewChatCellID
                                                                 forIndexPath:indexPath];
        cell.backgroundColor = [UIColor clearColor];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        if (cell.contentView.subviews.count == 0) {
            UIView *banner = [[UIView alloc] init];
            banner.backgroundColor = [EZTheme goldColor];
            banner.layer.cornerRadius = 14;
            banner.layer.masksToBounds = YES;
            banner.translatesAutoresizingMaskIntoConstraints = NO;
            [cell.contentView addSubview:banner];

            UIImageView *icon = [[UIImageView alloc] initWithImage:
                [UIImage systemImageNamed:@"ellipsis.bubble.fill"]];
            icon.tintColor = [UIColor blackColor];
            icon.contentMode = UIViewContentModeScaleAspectFit;
            icon.translatesAutoresizingMaskIntoConstraints = NO;
            [banner addSubview:icon];

            UILabel *label = [[UILabel alloc] init];
            label.text = NSLocalizedString(@"EZNav.NewChat", nil);
            label.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
            label.textColor = [UIColor blackColor];
            label.numberOfLines = 1;
            label.adjustsFontSizeToFitWidth = YES;
            label.minimumScaleFactor = 0.8;
            label.translatesAutoresizingMaskIntoConstraints = NO;
            [banner addSubview:label];

            // Games sits beside New Chat at the top of the drawer
            // and scrolls down to the Have Fun section on tap.
            UIButton *gamesButton = [UIButton buttonWithType:UIButtonTypeSystem];
            gamesButton.backgroundColor = [EZTheme cardColor];
            gamesButton.layer.cornerRadius = 14;
            gamesButton.layer.borderWidth = 1.5;
            gamesButton.layer.borderColor = [[EZTheme goldColor] colorWithAlphaComponent:0.55].CGColor;
            gamesButton.layer.masksToBounds = YES;
            gamesButton.tintColor = [EZTheme goldColor];
            [gamesButton setImage:[UIImage systemImageNamed:@"gamecontroller.fill"]
                         forState:UIControlStateNormal];
            [gamesButton setTitle:NSLocalizedStringWithDefaultValue(@"EZNav.Games", nil, [NSBundle mainBundle], @"Games", nil)
                         forState:UIControlStateNormal];
            [gamesButton setTitleColor:[EZTheme primaryTextColor] forState:UIControlStateNormal];
            gamesButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
            gamesButton.titleLabel.adjustsFontSizeToFitWidth = YES;
            gamesButton.titleLabel.minimumScaleFactor = 0.8;
            gamesButton.imageEdgeInsets = UIEdgeInsetsMake(0, 0, 0, 6);
            gamesButton.titleEdgeInsets = UIEdgeInsetsMake(0, 6, 0, 0);
            gamesButton.accessibilityIdentifier = @"gamesScroll";
            [gamesButton addTarget:self action:@selector(gamesButtonTapped)
                  forControlEvents:UIControlEventTouchUpInside];
            gamesButton.translatesAutoresizingMaskIntoConstraints = NO;
            [cell.contentView addSubview:gamesButton];

            [NSLayoutConstraint activateConstraints:@[
                [banner.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
                [banner.trailingAnchor constraintEqualToAnchor:gamesButton.leadingAnchor constant:-10],
                [banner.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10],
                [banner.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10],
                [gamesButton.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
                [gamesButton.topAnchor constraintEqualToAnchor:banner.topAnchor],
                [gamesButton.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor],
                [gamesButton.widthAnchor constraintEqualToConstant:128],
                [icon.centerYAnchor constraintEqualToAnchor:banner.centerYAnchor],
                [icon.widthAnchor constraintEqualToConstant:22],
                [icon.heightAnchor constraintEqualToConstant:22],
                [label.centerYAnchor constraintEqualToAnchor:banner.centerYAnchor],
                [label.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:8],
                [label.trailingAnchor constraintLessThanOrEqualToAnchor:banner.trailingAnchor constant:-12],
            ]];
            // Center the icon + label pair as one group, whatever
            // width the localized label comes out.
            UILayoutGuide *group = [[UILayoutGuide alloc] init];
            [banner addLayoutGuide:group];
            [NSLayoutConstraint activateConstraints:@[
                [group.centerXAnchor constraintEqualToAnchor:banner.centerXAnchor],
                [group.leadingAnchor constraintEqualToAnchor:icon.leadingAnchor],
                [group.trailingAnchor constraintEqualToAnchor:label.trailingAnchor],
                [icon.leadingAnchor constraintGreaterThanOrEqualToAnchor:banner.leadingAnchor constant:12],
            ]];
        }
        return cell;
    }

    if (indexPath.section == kSectionFeatures) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kGridCellID
                                                                 forIndexPath:indexPath];
        cell.backgroundColor = [UIColor clearColor];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        for (UIView *sub in [cell.contentView.subviews copy]) [sub removeFromSuperview];

        NSArray<NSDictionary *> *items = [self filteredItems:[self featureItems]];
        UIStackView *column = [[UIStackView alloc] init];
        column.axis = UILayoutConstraintAxisVertical;
        column.spacing = 10;
        column.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.contentView addSubview:column];
        [NSLayoutConstraint activateConstraints:@[
            [column.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [column.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
            [column.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10],
            [column.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10],
        ]];
        for (NSUInteger i = 0; i < items.count; i += 2) {
            UIStackView *row = [[UIStackView alloc] init];
            row.axis = UILayoutConstraintAxisHorizontal;
            row.spacing = 10;
            row.distribution = UIStackViewDistributionFillEqually;
            NSDictionary *first = items[i];
            [row addArrangedSubview:[self cardWithIcon:first[@"icon"]
                                                   art:first[@"art"]
                                                 title:first[@"title"]
                                              subtitle:first[@"subtitle"]
                                                action:first[@"action"]
                                              vertical:NO
                                                 color:first[@"color"]]];
            if (i + 1 < items.count) {
                NSDictionary *second = items[i + 1];
                [row addArrangedSubview:[self cardWithIcon:second[@"icon"]
                                                       art:second[@"art"]
                                                     title:second[@"title"]
                                                  subtitle:second[@"subtitle"]
                                                    action:second[@"action"]
                                                  vertical:NO
                                                     color:second[@"color"]]];
            } else {
                [row addArrangedSubview:[[UIView alloc] init]];
            }
            [column addArrangedSubview:row];
            [NSLayoutConstraint activateConstraints:@[
                // A floor, not a fixed height: a subtitle that wraps to
                // two lines grows its row instead of clipping.
                [row.heightAnchor constraintGreaterThanOrEqualToConstant:76],
            ]];
        }
        return cell;
    }

    if (indexPath.section == kSectionGames) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kGamesCellID
                                                                 forIndexPath:indexPath];
        cell.backgroundColor = [UIColor clearColor];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        for (UIView *sub in [cell.contentView.subviews copy]) [sub removeFromSuperview];

        NSArray<NSDictionary *> *items = [self filteredItems:[self gameItems]];
        UIStackView *row = [[UIStackView alloc] init];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.spacing = 10;
        row.distribution = UIStackViewDistributionFillEqually;
        row.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.contentView addSubview:row];
        [NSLayoutConstraint activateConstraints:@[
            [row.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [row.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
            [row.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:8],
            [row.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-8],
        ]];
        for (NSDictionary *item in items) {
            [row addArrangedSubview:[self cardWithIcon:item[@"icon"]
                                                   art:item[@"art"]
                                                 title:item[@"title"]
                                              subtitle:item[@"subtitle"]
                                                action:item[@"action"]
                                              vertical:YES
                                                 color:item[@"color"]]];
        }
        return cell;
    }

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellID forIndexPath:indexPath];
    // Reset reused state
    cell.accessoryType          = UITableViewCellAccessoryNone;
    cell.userInteractionEnabled = YES;
    cell.selectionStyle         = UITableViewCellSelectionStyleDefault;
    cell.backgroundColor        = [UIColor clearColor];
    UIView *threadSelBG = [[UIView alloc] init];
    threadSelBG.backgroundColor = [EZTheme cardColor];
    cell.selectedBackgroundView = threadSelBG;

    if (self.threads.count == 0) {
        // Empty state row
        if (@available(iOS 14.0, *)) {
            UIListContentConfiguration *cfg = cell.defaultContentConfiguration;
            cfg.text                  = self.loadingThreads ? NSLocalizedString(@"EZDrawer.LoadingConversations", nil) : NSLocalizedString(@"EZDrawer.NoSavedConversations", nil);
            cfg.textProperties.color  = [EZTheme secondaryTextColor];
            cell.contentConfiguration = cfg;
        } else {
            cell.textLabel.text      = self.loadingThreads ? NSLocalizedString(@"EZDrawer.LoadingConversations", nil) : NSLocalizedString(@"EZDrawer.NoSavedConversations", nil);
            cell.textLabel.textColor = [EZTheme secondaryTextColor];
        }
        cell.userInteractionEnabled = NO;
        cell.selectionStyle         = UITableViewCellSelectionStyleNone;
        return cell;
    }

    EZChatThread *thread = self.threads[(NSUInteger)indexPath.row];

    // Format relative date
    NSDateFormatter *fmt    = [[NSDateFormatter alloc] init];
    fmt.dateStyle           = NSDateFormatterShortStyle;
    fmt.timeStyle           = NSDateFormatterShortStyle;
    fmt.doesRelativeDateFormatting = YES;

    // Parse the ISO-8601 updatedAt string back to NSDate for formatting
    NSDateFormatter *isoFmt = [[NSDateFormatter alloc] init];
    isoFmt.dateFormat       = @"yyyy-MM-dd'T'HH:mm:ss";
    isoFmt.locale           = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    NSDate *updated         = [isoFmt dateFromString:thread.updatedAt];
    NSString *dateStr       = updated ? [fmt stringFromDate:updated] : thread.updatedAt;
    NSString *subtitle      = [NSString stringWithFormat:@"%@  •  %@",
                               thread.modelName ?: @"?", dateStr ?: @""];

    if (@available(iOS 14.0, *)) {
        UIListContentConfiguration *cfg  = cell.defaultContentConfiguration;
        cfg.text                         = thread.title ?: NSLocalizedString(@"EZDrawer.Untitled", nil);
        cfg.textProperties.color         = [EZTheme primaryTextColor];
        cfg.textProperties.numberOfLines = 2;
        cfg.secondaryText                = subtitle;
        cfg.secondaryTextProperties.color = [EZTheme secondaryTextColor];
        cell.contentConfiguration        = cfg;
    } else {
        cell.textLabel.text              = thread.title ?: NSLocalizedString(@"EZDrawer.Untitled", nil);
        cell.textLabel.numberOfLines     = 2;
        cell.textLabel.textColor         = [EZTheme primaryTextColor];
        cell.detailTextLabel.text        = subtitle;
        cell.detailTextLabel.textColor   = [EZTheme secondaryTextColor];
    }
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Table view delegate
// ─────────────────────────────────────────────────────────────────────────────

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == kSectionNewChat) {
        if (self.navigationActionHandler) self.navigationActionHandler(@"newChat");
        return;
    }
    if (indexPath.section != kSectionThreads) return;
    if (self.threads.count == 0) return;

    EZChatThread *stub = self.threads[(NSUInteger)indexPath.row];
    [self showRestoreConfirmationForThread:stub];
}

// Custom card in place of the stock "Restore Conversation?" alert: dark
// panel over a dimmed screen, gold Restore, outlined Rename, quiet
// Cancel. Restore loads the thread and hands it to the delegate, Rename
// opens the styled text-entry sheet and persists the new title (the
// thread stays in Recent Chats under its new name), Cancel (or a tap
// outside the card) does nothing.
- (void)showRestoreConfirmationForThread:(EZChatThread *)stub {
    if (self.restoreOverlayView) return;
    [self.view endEditing:YES];
    UIView *host = self.view.window ?: self.view;

    UIView *overlay = [[UIView alloc] initWithFrame:host.bounds];
    overlay.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.alpha = 0;
    [host addSubview:overlay];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [EZTheme cardColor];
    card.layer.cornerRadius = 24;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:card];
    self.restoreOverlayView = overlay;
    self.restoreCardView = card;

    UILabel *title = [[UILabel alloc] init];
    title.text = NSLocalizedString(@"EZDrawer.RestoreConversation", nil);
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    title.textColor = [EZTheme primaryTextColor];
    title.textAlignment = NSTextAlignmentCenter;
    title.numberOfLines = 0;
    title.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *message = [[UILabel alloc] init];
    message.text = NSLocalizedString(@"EZDrawer.YourCurrentChatHasBeenSaved", nil);
    message.font = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
    message.textColor = [EZTheme secondaryTextColor];
    message.textAlignment = NSTextAlignmentCenter;
    message.numberOfLines = 0;
    message.translatesAutoresizingMaskIntoConstraints = NO;

    UIButton *restoreButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [restoreButton setTitle:NSLocalizedString(@"EZDrawer.Restore", nil) forState:UIControlStateNormal];
    [restoreButton setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
    restoreButton.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    restoreButton.backgroundColor = [EZTheme goldColor];
    restoreButton.layer.cornerRadius = 25;
    restoreButton.translatesAutoresizingMaskIntoConstraints = NO;

    UIButton *renameButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [renameButton setTitle:NSLocalizedString(@"EZDrawer.Rename", nil) forState:UIControlStateNormal];
    [renameButton setTitleColor:[EZTheme goldColor] forState:UIControlStateNormal];
    renameButton.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    renameButton.layer.cornerRadius = 25;
    renameButton.layer.borderWidth = 1;
    renameButton.layer.borderColor = [EZTheme goldColor].CGColor;
    renameButton.translatesAutoresizingMaskIntoConstraints = NO;

    UIButton *cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancelButton setTitle:NSLocalizedString(@"EZDrawer.Cancel", nil) forState:UIControlStateNormal];
    [cancelButton setTitleColor:[EZTheme secondaryTextColor] forState:UIControlStateNormal];
    cancelButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    cancelButton.translatesAutoresizingMaskIntoConstraints = NO;

    [card addSubview:title];
    [card addSubview:message];
    [card addSubview:restoreButton];
    [card addSubview:renameButton];
    [card addSubview:cancelButton];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        [card.widthAnchor constraintLessThanOrEqualToConstant:340],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:overlay.leadingAnchor constant:24],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:overlay.trailingAnchor constant:-24],

        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:24],
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],

        [message.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8],
        [message.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [message.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],

        [restoreButton.topAnchor constraintEqualToAnchor:message.bottomAnchor constant:20],
        [restoreButton.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [restoreButton.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [restoreButton.heightAnchor constraintEqualToConstant:50],

        [renameButton.topAnchor constraintEqualToAnchor:restoreButton.bottomAnchor constant:10],
        [renameButton.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [renameButton.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [renameButton.heightAnchor constraintEqualToConstant:50],

        [cancelButton.topAnchor constraintEqualToAnchor:renameButton.bottomAnchor constant:8],
        [cancelButton.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [cancelButton.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [cancelButton.heightAnchor constraintEqualToConstant:44],
        [cancelButton.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
    ]];

    __weak typeof(self) weakSelf = self;
    [restoreButton addAction:[UIAction actionWithHandler:^(UIAction *action) {
        [weakSelf dismissRestoreCardWithCompletion:^{
            // Load full thread with messages off the main queue: a long
            // thread is a multi-megabyte JSON parse (vision turns inline
            // base64), and doing it in this completion froze/jetsammed
            // the app on the restore tap.
            NSString *threadID = stub.threadID;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                EZChatThread *full = EZThreadLoad(threadID);
                dispatch_async(dispatch_get_main_queue(), ^{
            if (!full) {
                UIAlertController *err = [UIAlertController
                    alertControllerWithTitle:NSLocalizedString(@"EZDrawer.Error", nil)
                                     message:NSLocalizedString(@"EZDrawer.CouldNotLoadThisConversation", nil)
                              preferredStyle:UIAlertControllerStyleAlert];
                [err addAction:[UIAlertAction actionWithTitle:@"OK"
                                                       style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:err animated:YES completion:nil];
                return;
            }
            EZLogf(EZLogLevelInfo, @"HISTORY", @"Restoring thread: %@", full.threadID);
            if (weakSelf.closeHandler) weakSelf.closeHandler();
            [weakSelf.delegate chatHistoryDidSelectThread:full];
                });
            });
        }];
    }] forControlEvents:UIControlEventPrimaryActionTriggered];

    [renameButton addAction:[UIAction actionWithHandler:^(UIAction *action) {
        [weakSelf dismissRestoreCardWithCompletion:^{
            [weakSelf presentRenameSheetForThread:stub];
        }];
    }] forControlEvents:UIControlEventPrimaryActionTriggered];

    [cancelButton addAction:[UIAction actionWithHandler:^(UIAction *action) {
        [weakSelf dismissRestoreCardWithCompletion:nil];
    }] forControlEvents:UIControlEventPrimaryActionTriggered];

    UITapGestureRecognizer *tapOut = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(restoreOverlayTapped:)];
    tapOut.cancelsTouchesInView = NO;
    [overlay addGestureRecognizer:tapOut];

    card.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0 options:0 animations:^{
        overlay.alpha = 1;
        card.transform = CGAffineTransformIdentity;
    } completion:nil];
}

// Styled text entry for renaming a saved thread from the restore card.
// Saving persists the title to the thread's file (order in Recent Chats
// unchanged) and refreshes the list so the new name is what shows.
- (void)presentRenameSheetForThread:(EZChatThread *)stub {
    NSString *current = stub.title ?: @"";
    // A placeholder/default title is not a name to edit — start empty
    // and let the placeholder show instead of pre-filling it.
    if ([current isEqualToString:NSLocalizedString(@"EZThread.NewConversation", nil)] ||
        [current isEqualToString:@"New Conversation"] ||
        EZThreadTitleIsInternalPlaceholder(current)) {
        current = @"";
    }
    __weak typeof(self) weakSelf = self;
    BRTextInputSheetViewController *sheet = [BRTextInputSheetViewController
        sheetWithTitle:NSLocalizedString(@".RenameThread", nil)
              subtitle:nil
           initialText:current
           placeholder:NSLocalizedString(@".ThreadName", nil)
             multiline:NO
        characterLimit:0
            completion:^(BRTextInputSheetResult result, NSString * _Nullable resultText) {
        if (result != BRTextInputSheetResultSaved) return;
        NSString *newTitle = [resultText stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (newTitle.length == 0 || [newTitle isEqualToString:stub.title]) return;
        EZThreadRename(stub.threadID, newTitle, ^(BOOL success) {
            if (!success) return;
            stub.title = newTitle;
            stub.displayText = newTitle;
            EZLogf(EZLogLevelInfo, @"HISTORY", @"Renamed thread %@ to: %@",
                   stub.threadID, newTitle);
            if ([weakSelf.delegate respondsToSelector:
                    @selector(chatHistoryDidRenameThreadID:title:)]) {
                [weakSelf.delegate chatHistoryDidRenameThreadID:stub.threadID
                                                           title:newTitle];
            }
            [weakSelf reloadAfterMutation];
        });
    }];
    sheet.saveButtonTitle = NSLocalizedString(@".SaveName", nil);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)dismissRestoreCardWithCompletion:(void (^)(void))completion {
    // A second tap inside the 0.2s fade used to take the nil path below
    // and run the restore completion a second time, before the first
    // deferred one — the thread loaded and handed to the delegate twice.
    if (self.restoreDismissing) return;
    UIView *overlay = self.restoreOverlayView;
    UIView *card = self.restoreCardView;
    self.restoreOverlayView = nil;
    self.restoreCardView = nil;
    if (!overlay) {
        if (completion) completion();
        return;
    }
    self.restoreDismissing = YES;
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.2 animations:^{
        overlay.alpha = 0;
        card.transform = CGAffineTransformMakeScale(0.95, 0.95);
    } completion:^(BOOL finished) {
        [overlay removeFromSuperview];
        weakSelf.restoreDismissing = NO;
        if (completion) completion();
    }];
}

- (void)restoreOverlayTapped:(UITapGestureRecognizer *)gesture {
    CGPoint point = [gesture locationInView:self.restoreOverlayView];
    if (!CGRectContainsPoint(self.restoreCardView.frame, point)) {
        [self dismissRestoreCardWithCompletion:nil];
    }
}

// Swipe-to-delete individual thread
- (BOOL)tableView:(UITableView *)tableView
canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == kSectionThreads && self.threads.count > 0;
}

- (void)tableView:(UITableView *)tableView
commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == kSectionThreads && editingStyle == UITableViewCellEditingStyleDelete && self.threads.count > 0) {
        EZChatThread *thread = self.threads[(NSUInteger)indexPath.row];
        EZLogf(EZLogLevelInfo, @"HISTORY", @"Deleting thread: %@", thread.threadID);
        EZThreadDelete(thread.threadID);
        [self reloadAfterMutation];
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Delete All
// ─────────────────────────────────────────────────────────────────────────────

- (void)confirmDeleteAll {
    if (self.threads.count == 0) return;
    NSString *msg = [NSString stringWithFormat:
        @"Permanently delete all %lu saved conversations? This cannot be undone.",
        (unsigned long)self.threads.count];

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZDrawer.DeleteAllHistory", nil)
                         message:msg
                  preferredStyle:UIAlertControllerStyleAlert];

    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZDrawer.DeleteAll", nil)
                                               style:UIAlertActionStyleDestructive
                                             handler:^(UIAlertAction *a) {
        for (EZChatThread *t in self.threads) EZThreadDelete(t.threadID);
        EZLog(EZLogLevelInfo, @"HISTORY", @"All threads deleted by user");
        [self reloadAfterMutation];
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZDrawer.Cancel", nil)
                                               style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
