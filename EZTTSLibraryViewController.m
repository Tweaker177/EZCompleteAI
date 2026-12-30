//
//  EZTTSLibraryViewController.m
//  EZTTSLibrary
//
// Purpose:
//   "History" list of every saved Text to Speech clip: play, favorite, edit,
//   regenerate, delete, share and combine several clips into one.
//
// Changes (playback moved to the shared player):
//   - Clips now play through EZMediaPlayerManager instead of a private
//     AVAudioPlayer. That gives them lock-screen / Control Center controls
//     (play, pause, skip +/-15s, scrub), background playback, and a clip keeps
//     playing after leaving this screen.
//   - The row buttons and progress bars mirror the shared player; the screen
//     no longer owns a player, a timer or any playback state of its own.
//   - Tapping the play button of the clip that is already loaded pauses or
//     resumes it (it used to stop it).
//

#import "EZTTSLibraryViewController.h"
#import "EZTheme.h"
#import "EZTTSLibraryManager.h"
#import "EZTTSLibraryClipCell.h"
#import "EZTTSClipEditViewController.h"
#import "EZShareTrimViewController.h"
#import "TextToSpeechViewController.h"
#import "EZMediaPlayerManager.h"
#import "EZCommunityTTSViewController.h"
#import "EZMusicService.h"
#import "EZEntitlementManager.h"
#import "helpers.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>

// Prefix for EZMediaPlayerItem identifiers made here. The shared player is used
// by other screens too, so this tells us which current item is one of our clips.
static NSString * const kEZTTSPlayerIdentifierPrefix = @"tts-clip:";

static NSString * const kEZClipCellReuseID = @"EZTTSLibraryClipCell";

// Palette names kept for the existing call sites; every value now
// comes from EZTheme so this screen matches the rest of the app.
static UIColor *EZTTSNeonBackground(void) { return [EZTheme chatBackgroundColor]; }
static UIColor *EZTTSNeonField(void) { return [EZTheme backgroundColor]; }
static UIColor *EZTTSNeonViolet(void) { return [EZTheme goldColor]; }
static UIColor *EZTTSNeonCyan(void) { return [EZTheme goldColor]; }
static UIColor *EZTTSNeonPink(void) { return [EZTheme goldColor]; }
static UIColor *EZTTSNeonText(void) { return [EZTheme primaryTextColor]; }
static UIColor *EZTTSNeonDimText(void) { return [EZTheme secondaryTextColor]; }


// Styled options sheet for a clip's actions, matching the music
// player's options sheet: EZTheme background, one icon row per action,
// hairline separators, a Done button and a grabber. Replaces the stock
// UIAlertController action sheet, which ignored the app theme.
@interface EZTTSOptionsSheetViewController : UIViewController
@property (nonatomic, copy) NSString *heading;
@property (nonatomic, copy) NSArray<NSDictionary *> *options;
@end

@implementation EZTTSOptionsSheetViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.heading;
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(doneTapped)];

    UIScrollView *scrollView = [[UIScrollView alloc] init];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scrollView];
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scrollView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [scrollView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [stack.topAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.bottomAnchor],
        [stack.widthAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.widthAnchor],
    ]];

    NSInteger index = 0;
    for (NSDictionary *option in self.options) {
        if (index > 0) {
            UIView *hairline = [[UIView alloc] init];
            hairline.backgroundColor = [EZTheme hairlineColor];
            [hairline.heightAnchor constraintEqualToConstant:1.0 / UIScreen.mainScreen.scale].active = YES;
            [stack addArrangedSubview:hairline];
        }
        UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
        row.tag = index;
        [row addTarget:self action:@selector(optionTapped:) forControlEvents:UIControlEventTouchUpInside];
        UIImageView *iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:option[@"icon"]]];
        iconView.tintColor = [EZTheme primaryTextColor];
        iconView.contentMode = UIViewContentModeScaleAspectFit;
        iconView.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:iconView];
        UILabel *titleLabel = [[UILabel alloc] init];
        titleLabel.text = option[@"title"];
        titleLabel.font = [UIFont systemFontOfSize:17];
        titleLabel.textColor = [EZTheme primaryTextColor];
        titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:titleLabel];
        [NSLayoutConstraint activateConstraints:@[
            [row.heightAnchor constraintEqualToConstant:54],
            [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:20],
            [iconView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [iconView.widthAnchor constraintEqualToConstant:24],
            [iconView.heightAnchor constraintEqualToConstant:24],
            [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
            [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor constant:-20],
            [titleLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        ]];
        row.accessibilityLabel = option[@"title"];
        [stack addArrangedSubview:row];
        index += 1;
    }
}

- (void)optionTapped:(UIButton *)sender {
    NSDictionary *option = self.options[(NSUInteger)sender.tag];
    void (^handler)(void) = option[@"handler"];
    [self dismissViewControllerAnimated:YES completion:^{
        if (handler) handler();
    }];
}

- (void)doneTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end


@interface EZTTSLibraryViewController () <UITableViewDataSource, UITableViewDelegate, UISearchResultsUpdating>

@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, strong) UILabel *emptyStateLabel;

// Header above the list: the search field, the All / Favorites /
// Recent filter chips, and the recordings count.
@property (nonatomic, strong) UIView *headerView;
@property (nonatomic, strong) NSArray<UIButton *> *chipButtons;
@property (nonatomic, strong) UILabel *countLabel;
/// 0 = All, 1 = Favorites, 2 = Recent.
@property (nonatomic, assign) NSInteger filterMode;

@property (nonatomic, copy) NSArray<EZTTSManifestEntry *> *clips;
/// UUIDs of rows whose prompt title is expanded past the two-line wrap.
@property (nonatomic, strong) NSMutableSet<NSString *> *expandedClipUUIDs;

// Combine feature: UUIDs of clips picked in the History screen's multi-select mode,
// in the order the user tapped them — that tap order becomes the concatenation order.
@property (nonatomic, strong) NSMutableArray<NSString *> *selectedUUIDsInOrder;
@property (nonatomic, strong) UIBarButtonItem *selectBarButtonItem;
@property (nonatomic, strong) UIBarButtonItem *combineBarButtonItem;

@end

@implementation EZTTSLibraryViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZTTSLib.History", nil);
    self.view.backgroundColor = EZTTSNeonBackground();
    self.clips = @[];

    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStylePlain];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.rowHeight = 126;
    self.tableView.backgroundColor = EZTTSNeonBackground();
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.tintColor = EZTTSNeonCyan();
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    [self.tableView registerClass:[EZTTSLibraryClipCell class] forCellReuseIdentifier:kEZClipCellReuseID];
    [self.view addSubview:self.tableView];

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;

    // The search field lives in this screen's own header (above the
    // filter chips), not in the navigation bar.
    self.headerView = [[UIView alloc] init];
    [self.view addSubview:self.headerView];

    UISearchBar *searchBar = self.searchController.searchBar;
    searchBar.placeholder = NSLocalizedString(@"EZTTSLib.SearchByPromptVoiceOrTag", nil);
    searchBar.searchBarStyle = UISearchBarStyleMinimal;
    searchBar.backgroundImage = [[UIImage alloc] init];
    searchBar.tintColor = EZTTSNeonCyan();
    searchBar.searchTextField.backgroundColor = EZTTSNeonField();
    searchBar.searchTextField.textColor = EZTTSNeonText();
    searchBar.searchTextField.keyboardAppearance = UIKeyboardAppearanceDark;
    searchBar.searchTextField.layer.cornerRadius = 12;
    searchBar.searchTextField.clipsToBounds = YES;
    EZInstallKeyboardDoneBar(searchBar.searchTextField);
    [self.headerView addSubview:searchBar];

    NSArray<NSString *> *chipTitles = @[ NSLocalizedString(@"EZTTSLib.All", nil), NSLocalizedString(@"EZTTSLib.Favorites", nil), NSLocalizedString(@"EZTTSLib.Recent", nil) ];
    NSMutableArray<UIButton *> *chips = [NSMutableArray array];
    for (NSUInteger i = 0; i < chipTitles.count; i++) {
        UIButton *chip = [UIButton buttonWithType:UIButtonTypeSystem];
        chip.tag = (NSInteger)i;
        chip.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        chip.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [chip setTitle:chipTitles[i] forState:UIControlStateNormal];
        // No icons on the chips: a button carrying an image plus edge
        // insets under-reports its fitting size, which truncated the
        // Favorites and Recent titles three builds in a row. Text-only
        // chips size exactly (the All chip never truncated).
        chip.contentEdgeInsets = UIEdgeInsetsMake(0, 14, 0, 14);
        chip.layer.cornerRadius = 16;
        chip.clipsToBounds = YES;
        [chip addTarget:self action:@selector(chipTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self.headerView addSubview:chip];
        [chips addObject:chip];
    }
    self.chipButtons = chips;
    [self updateChipStyles];

    self.countLabel = [[UILabel alloc] init];
    [self.headerView addSubview:self.countLabel];

    self.emptyStateLabel = [[UILabel alloc] init];
    self.emptyStateLabel.adjustsFontSizeToFitWidth = YES;
    self.emptyStateLabel.minimumScaleFactor = 0.5;
    self.emptyStateLabel.text = NSLocalizedString(@"EZTTSLib.NoArchivedClipsYetGenerateSomething", nil);
    self.emptyStateLabel.textColor = EZTTSNeonDimText();
    self.emptyStateLabel.font = [UIFont systemFontOfSize:15];
    self.emptyStateLabel.numberOfLines = 0;
    self.emptyStateLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyStateLabel.hidden = YES;
    [self.view addSubview:self.emptyStateLabel];

    self.selectedUUIDsInOrder = [NSMutableArray array];
    self.tableView.allowsMultipleSelectionDuringEditing = YES;

    self.selectBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:NSLocalizedString(@"EZTTSLib.Select", nil)
                                                                  style:UIBarButtonItemStylePlain
                                                                 target:self
                                                                 action:@selector(selectButtonTapped)];
    self.navigationItem.rightBarButtonItem = self.selectBarButtonItem;

    self.combineBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:NSLocalizedString(@"EZTTSLib.Combine", nil)
                                                                   style:UIBarButtonItemStyleDone
                                                                  target:self
                                                                  action:@selector(combineButtonTapped)];
    self.combineBarButtonItem.enabled = NO;
    self.selectBarButtonItem.tintColor = EZTTSNeonCyan();
    self.combineBarButtonItem.tintColor = EZTTSNeonPink();

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:NSLocalizedString(@"EZTTSLib.Featured", nil)
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(openFeaturedTTS)];
    self.navigationItem.leftBarButtonItem.tintColor = EZTTSNeonCyan();

    // Compact titles on both items: they ride on the TTS screen's nav bar
    // beside its Create/History segments, and full-size titles crowd the
    // segments into truncation.
    NSDictionary *barTitleAttrs = @{ NSFontAttributeName: [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold] };
    [self.selectBarButtonItem setTitleTextAttributes:barTitleAttrs forState:UIControlStateNormal];
    [self.selectBarButtonItem setTitleTextAttributes:barTitleAttrs forState:UIControlStateHighlighted];
    [self.navigationItem.leftBarButtonItem setTitleTextAttributes:barTitleAttrs forState:UIControlStateNormal];
    [self.navigationItem.leftBarButtonItem setTitleTextAttributes:barTitleAttrs forState:UIControlStateHighlighted];
}

- (void)openFeaturedTTS {
    EZCommunityTTSViewController *featured = [[EZCommunityTTSViewController alloc] init];
    [self.navigationController pushViewController:featured animated:YES];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    CGFloat width = self.view.bounds.size.width;
    CGFloat top = self.view.safeAreaInsets.top;
    CGFloat headerHeight = 128;
    self.headerView.frame = CGRectMake(0, top, width, headerHeight);
    self.searchController.searchBar.frame = CGRectMake(12, 4, width - 24, 44);
    CGFloat chipX = 16;
    for (UIButton *chip in self.chipButtons) {
        // Let the button size itself — it knows its own title, image
        // and insets. Hand-measured widths kept coming up short and
        // truncating the titles.
        [chip sizeToFit];
        CGFloat chipWidth = chip.bounds.size.width;
        chip.frame = CGRectMake(chipX, 56, chipWidth, 32);
        chipX += chipWidth + 8;
    }
    self.countLabel.frame = CGRectMake(16, 98, width - 32, 24);
    self.tableView.frame = CGRectMake(0, top + headerHeight, width,
                                      self.view.bounds.size.height - top - headerHeight);
    CGFloat margin = 32;
    self.emptyStateLabel.frame = CGRectMake(margin, top + headerHeight + 40,
                                             width - margin * 2, 80);
}

#pragma mark - Filter chips

- (void)chipTapped:(UIButton *)sender {
    // A reload during multi-select editing clears the table's checkmarks
    // while selectedUUIDsInOrder keeps the uuids, so Combine stays enabled
    // for selections with no visible checkmarks. Chips wait until editing ends.
    if (self.tableView.isEditing) return;
    self.filterMode = sender.tag;
    [self updateChipStyles];
    [self reloadClips];
}

- (void)updateChipStyles {
    for (UIButton *chip in self.chipButtons) {
        BOOL selected = (chip.tag == self.filterMode);
        chip.backgroundColor = selected ? EZTTSNeonViolet() : EZTTSNeonField();
        [chip setTitleColor:selected ? [UIColor blackColor] : EZTTSNeonDimText() forState:UIControlStateNormal];
        chip.tintColor = selected ? [UIColor blackColor] : EZTTSNeonDimText();
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:EZMediaPlayerDidUpdateNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(sharedPlayerDidUpdate:)
                                                 name:EZMediaPlayerDidUpdateNotification
                                               object:nil];
    // Clips may have changed since last time this screen was shown (new generations,
    // deletes elsewhere) — always refresh from the source of truth on appear.
    [self reloadClips];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // Playback is intentionally NOT stopped here: a clip keeps playing after
    // leaving this screen. Only the UI updates are paused.
    [[NSNotificationCenter defaultCenter] removeObserver:self name:EZMediaPlayerDidUpdateNotification object:nil];
    if (self.tableView.isEditing) {
        [self setSelectionModeActive:NO];
    }
}

#pragma mark - Data

- (void)reloadClips {
    NSString *query = self.searchController.searchBar.text;
    NSArray<EZTTSManifestEntry *> *shown = [self visibleClipsForQuery:query];
    self.clips = shown;
    [self updateHeaderForClips:shown query:query];
    [self.tableView reloadData];
}

/// The list the table should show for the current filter mode. Every
/// code path that recomputes the rows must use this same recipe —
/// mixing recipes (a filtered list here, the full list there) is what
/// desynced the row counts and crashed the table on a favorite toggle.
- (NSArray<EZTTSManifestEntry *> *)visibleClipsForQuery:(NSString *)query {
    NSArray<EZTTSManifestEntry *> *base = [[EZTTSLibraryManager sharedManager] searchClipsWithQuery:query];
    if (self.filterMode == 1) {
        NSMutableArray<EZTTSManifestEntry *> *favorites = [NSMutableArray array];
        for (EZTTSManifestEntry *entry in base) {
            if (entry.isFavorite) [favorites addObject:entry];
        }
        return [self partitionedPinnedFirst:favorites];
    } else if (self.filterMode == 2) {
        // Recent: pure newest-first, no pinning.
        return [base sortedArrayUsingComparator:^NSComparisonResult(EZTTSManifestEntry *a, EZTTSManifestEntry *b) {
            return [b.created compare:a.created];
        }];
    }
    return [self partitionedPinnedFirst:base];
}

- (void)updateHeaderForClips:(NSArray<EZTTSManifestEntry *> *)shown query:(NSString *)query {
    NSString *name = self.filterMode == 1 ? NSLocalizedString(@"EZTTSLib.Favorites", nil) : @"Your recordings";
    NSMutableAttributedString *countText = [[NSMutableAttributedString alloc]
        initWithString:[NSString stringWithFormat:@"%@ ", name]
            attributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:17 weight:UIFontWeightBold],
                          NSForegroundColorAttributeName: EZTTSNeonText() }];
    [countText appendAttributedString:[[NSAttributedString alloc]
        initWithString:[NSString stringWithFormat:@"(%lu)", (unsigned long)shown.count]
            attributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:15 weight:UIFontWeightRegular],
                          NSForegroundColorAttributeName: EZTTSNeonDimText() }]];
    self.countLabel.attributedText = countText;

    if (shown.count == 0) {
        if (query.length) {
            self.emptyStateLabel.text = NSLocalizedString(@"EZTTSLib.NoClipsMatchYourSearch", nil);
        } else if (self.filterMode == 1) {
            self.emptyStateLabel.text = NSLocalizedString(@"EZTTSLib.NoFavoritesYetU2014TapA", nil);
        } else {
            self.emptyStateLabel.text = NSLocalizedString(@"EZTTSLib.NoArchivedClipsYetU2014Generate", nil);
        }
    }
    self.emptyStateLabel.hidden = (shown.count > 0);
}

/// Pins favorites to the top, ordered by when each was pinned (most recent pin first) —
/// not by creation date. That's what makes pin order fully user-controllable: pinning
/// (or re-pinning) something always sends it above every other pinned clip.
- (NSArray<EZTTSManifestEntry *> *)partitionedPinnedFirst:(NSArray<EZTTSManifestEntry *> *)sorted {
    NSMutableArray<EZTTSManifestEntry *> *pinned = [NSMutableArray array];
    NSMutableArray<EZTTSManifestEntry *> *unpinned = [NSMutableArray array];
    for (EZTTSManifestEntry *entry in sorted) {
        if (entry.isFavorite) {
            [pinned addObject:entry];
        } else {
            [unpinned addObject:entry];
        }
    }

    NSArray<EZTTSManifestEntry *> *pinnedByPinRecency = [pinned sortedArrayUsingComparator:^NSComparisonResult(EZTTSManifestEntry *a, EZTTSManifestEntry *b) {
        double aTime = [self pinnedAtTimestampForEntry:a];
        double bTime = [self pinnedAtTimestampForEntry:b];
        if (aTime == bTime) return NSOrderedSame;
        return aTime > bTime ? NSOrderedAscending : NSOrderedDescending; // most recent pin first
    }];

    return [pinnedByPinRecency arrayByAddingObjectsFromArray:unpinned];
}

/// Falls back to creation date for clips favorited before this feature existed (no
/// `pinnedAt` in their metadata yet), so old favorites still sort sensibly instead of
/// all colliding at the same default value.
- (double)pinnedAtTimestampForEntry:(EZTTSManifestEntry *)entry {
    id pinnedAt = entry.metadata[@"pinnedAt"];
    if ([pinnedAt isKindOfClass:[NSNumber class]]) return [pinnedAt doubleValue];
    return entry.created.timeIntervalSince1970;
}

#pragma mark - UISearchResultsUpdating

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [self reloadClips];
}

#pragma mark - UITableViewDataSource

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.clips.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    EZTTSLibraryClipCell *cell = [tableView dequeueReusableCellWithIdentifier:kEZClipCellReuseID forIndexPath:indexPath];
    EZTTSManifestEntry *entry = self.clips[indexPath.row];
    NSURL *audioURL = [[EZTTSLibraryManager sharedManager] absoluteURLForEntry:entry];

    [cell configureWithEntry:entry audioURL:audioURL];
    cell.titleExpanded = [self.expandedClipUUIDs containsObject:entry.uuid];
    [cell setPlaying:[self isClipUUIDActivelyPlaying:entry.uuid]];
    if ([self isClipUUIDLoaded:entry.uuid]) [cell setPlaybackProgress:[self currentPlaybackProgress] animated:NO];

    __weak typeof(self) weakSelf = self;
    cell.onPlayTapped = ^{ [weakSelf togglePlaybackForEntry:entry]; };
    cell.onFavoriteTapped = ^{ [weakSelf toggleFavoriteForEntry:entry]; };
    __weak typeof(cell) weakCell = cell;
    cell.onShareTapped = ^{
        __strong typeof(weakCell) strongCell = weakCell;
        if (!strongCell) return;
        [weakSelf presentClipActionsForEntry:entry sourceView:strongCell];
    };
    cell.onTitleTapped = ^{
        if (weakSelf.tableView.isEditing) return;
        if (!weakSelf.expandedClipUUIDs) weakSelf.expandedClipUUIDs = [NSMutableSet set];
        if ([weakSelf.expandedClipUUIDs containsObject:entry.uuid]) {
            [weakSelf.expandedClipUUIDs removeObject:entry.uuid];
        } else {
            [weakSelf.expandedClipUUIDs addObject:entry.uuid];
        }
        // The row may have moved since this cell was configured — an
        // animated favorite move/delete relocates the cell without
        // reconfiguring it, so the captured path is stale. Resolve the
        // live path instead, or the reload hits the wrong row (or throws
        // when the stale row is past the end of the list).
        NSIndexPath *live = [weakSelf indexPathForClipUUID:entry.uuid];
        if (!live) return;
        [weakSelf.tableView reloadRowsAtIndexPaths:@[live] withRowAnimation:UITableViewRowAnimationAutomatic];
    };

    return cell;
}

/// Card rows: the fixed chrome (padding, waveform, meta row, card
/// gap) plus the title's shown height — up to two wrapped lines, or
/// every line when expanded. The waveform keeps its size throughout.
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    EZTTSManifestEntry *entry = self.clips[indexPath.row];
    NSString *title = entry.metadata[@"title"];
    if (![title isKindOfClass:[NSString class]] || title.length == 0) {
        title = entry.preview.length > 0 ? entry.preview : entry.prompt;
    }
    UIFont *font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    CGFloat lineHeight = ceil(font.lineHeight);
    CGFloat textWidth = tableView.bounds.size.width - 186;
    CGRect measured = [title boundingRectWithSize:CGSizeMake(textWidth, CGFLOAT_MAX)
                                          options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                       attributes:@{NSFontAttributeName: font}
                                          context:nil];
    CGFloat fullHeight = MAX(lineHeight, ceil(measured.size.height));
    BOOL expanded = [self.expandedClipUUIDs containsObject:entry.uuid];
    CGFloat shownHeight = expanded ? fullHeight : MIN(fullHeight, lineHeight * 2);
    // Card chrome around the title: 12 top + 6 + 30 waveform + 7 + 15
    // meta row + 12 bottom, plus the 12pt gap between cards. (The sum is
    // 94, not 106 — every card row was 12pt too tall.)
    return 94 + shownHeight;
}

- (nullable UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
                leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    EZTTSManifestEntry *entry = self.clips[indexPath.row];
    __weak typeof(self) weakSelf = self;

    UIContextualAction *share = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                           title:NSLocalizedString(@"EZTTSLib.Share", nil)
                                                                         handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        [weakSelf presentShareSheetForEntry:entry sourceView:sourceView];
        completionHandler(YES);
    }];
    share.image = [UIImage systemImageNamed:@"square.and.arrow.up"];
    // UIKit renders swipe action titles and template icons in white.
    share.backgroundColor = [EZTheme cardColor];
    return [UISwipeActionsConfiguration configurationWithActions:@[share]];
}

- (nullable UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
                trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    EZTTSManifestEntry *entry = self.clips[indexPath.row];
    __weak typeof(self) weakSelf = self;

    UIContextualAction *delete = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                            title:@"Delete"
                                                                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        [weakSelf deleteEntry:entry completion:^(BOOL success) {
            completionHandler(success);
        }];
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[delete]];
}

#pragma mark - UITableViewDelegate

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) {
        EZTTSManifestEntry *entry = self.clips[indexPath.row];
        // Guard against double-adding — shouldn't happen via UI, but keeps the order
        // list authoritative if selection state and the array ever drift.
        if (![self.selectedUUIDsInOrder containsObject:entry.uuid]) {
            [self.selectedUUIDsInOrder addObject:entry.uuid];
        }
        [self updateCombineButtonState];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    EZTTSManifestEntry *entry = self.clips[indexPath.row];
    [self togglePlaybackForEntry:entry];
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (!tableView.isEditing) return;
    EZTTSManifestEntry *entry = self.clips[indexPath.row];
    [self.selectedUUIDsInOrder removeObject:entry.uuid];
    [self updateCombineButtonState];
}

#pragma mark - Regenerate / Edit

/// "Regenerate" doesn't call any network code itself — it sends the user to the compose
/// screen with the same prompt and voice already filled in, one tap from a new clip.
/// This deliberately avoids duplicating -performTTSWithText:...'s network/auth logic
/// onto this screen; that method reads its voice/speed from live UI fields on the
/// compose screen, so reusing it safely means reusing that screen.
- (void)regenerateEntry:(EZTTSManifestEntry *)entry {
    TextToSpeechViewController *composeVC = [[TextToSpeechViewController alloc] init];
    [composeVC prefillWithText:entry.prompt voiceID:entry.voiceID voiceName:entry.voiceName];
    [self.navigationController pushViewController:composeVC animated:YES];
}

- (void)editEntry:(EZTTSManifestEntry *)entry {
    EZTTSClipEditViewController *editVC = [[EZTTSClipEditViewController alloc] initWithEntry:entry];
    [self.navigationController pushViewController:editVC animated:YES];
}

#pragma mark - Mutations

- (void)toggleFavoriteForEntry:(EZTTSManifestEntry *)entry {
    NSIndexPath *oldIndexPath = [self indexPathForClipUUID:entry.uuid];
    EZTTSLibraryManager *manager = [EZTTSLibraryManager sharedManager];
    __weak typeof(self) weakSelf = self;
    void (^completion)(EZTTSManifestEntry *, NSError *) = ^(EZTTSManifestEntry *updated, NSError *error) {
        if (error) {
            [weakSelf presentErrorAlert:error title:NSLocalizedString(@"EZTTSLib.CouldnTUpdateFavorite", nil)];
            return;
        }
        [weakSelf applyFavoriteChange:updated fromIndexPath:oldIndexPath];
    };
    if (entry.isFavorite) {
        [manager unfavoriteClipWithUUID:entry.uuid completion:completion];
    } else {
        [manager favoriteClipWithUUID:entry.uuid completion:completion];
    }
}

/// Recomputes the pinned-first ordering against the latest data, then animates just the
/// one row that changed from `oldIndexPath` to its new position — everything else on
/// screen stays exactly where it is, so this doesn't retrigger waveform loads or reset
/// scroll position for unrelated rows.
- (void)applyFavoriteChange:(EZTTSManifestEntry *)updatedEntry fromIndexPath:(nullable NSIndexPath *)oldIndexPath {
    NSString *query = self.searchController.searchBar.text;
    NSUInteger oldCount = self.clips.count;
    // `oldIndexPath` was captured when the star was tapped, but the persist
    // is async — a search edit, a delete, or a chip tap in between can
    // shrink or reorder the list, leaving the path stale (a move/delete
    // of row 4 in a list that is now 2 rows long throws). Re-resolve it
    // against the list on screen now; if the clip is gone from it, fall
    // through to the plain reload instead of animating a stale row.
    if (oldIndexPath) {
        oldIndexPath = [self indexPathForClipUUID:updatedEntry.uuid];
    }
    NSArray<EZTTSManifestEntry *> *newClips = [self visibleClipsForQuery:query];

    NSIndexPath *newIndexPath = nil;
    NSUInteger idx = [newClips indexOfObjectPassingTest:^BOOL(EZTTSManifestEntry *e, NSUInteger i, BOOL *stop) {
        return [e.uuid isEqualToString:updatedEntry.uuid];
    }];
    if (idx != NSNotFound) newIndexPath = [NSIndexPath indexPathForRow:idx inSection:0];

    self.clips = newClips;
    [self updateHeaderForClips:newClips query:query];

    __weak typeof(self) weakSelf = self;
    if (oldIndexPath && newIndexPath && [oldIndexPath isEqual:newIndexPath]) {
        // Same row, only the star changed — refresh that one cell.
        [self.tableView reloadRowsAtIndexPaths:@[oldIndexPath] withRowAnimation:UITableViewRowAnimationNone];
    } else if (oldIndexPath && newIndexPath && newClips.count == oldCount) {
        [self.tableView performBatchUpdates:^{
            [self.tableView moveRowAtIndexPath:oldIndexPath toIndexPath:newIndexPath];
        } completion:^(BOOL finished) {
            // The move animation relocates the existing cell instance as-is — its star
            // glyph still reflects the pre-toggle state, so patch just that in place.
            EZTTSLibraryClipCell *cell = (EZTTSLibraryClipCell *)[weakSelf.tableView cellForRowAtIndexPath:newIndexPath];
            [cell setFavorite:updatedEntry.isFavorite];
        }];
    } else if (oldIndexPath && !newIndexPath && newClips.count == oldCount - 1) {
        // The clip left the filtered list (un-starred on the Favorites
        // filter) — delete its row.
        [self.tableView performBatchUpdates:^{
            [self.tableView deleteRowsAtIndexPaths:@[oldIndexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
        } completion:nil];
    } else if (!oldIndexPath && newIndexPath && newClips.count == oldCount + 1) {
        [self.tableView performBatchUpdates:^{
            [self.tableView insertRowsAtIndexPaths:@[newIndexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
        } completion:nil];
    } else {
        // Anything unexpected — fall back to a plain reload rather than
        // risk an inconsistent table state.
        [self.tableView reloadData];
    }
}

- (void)deleteEntry:(EZTTSManifestEntry *)entry completion:(void (^)(BOOL success))completion {
    if ([self isClipUUIDLoaded:entry.uuid]) {
        [self stopPlayback];
    }
    [[EZTTSLibraryManager sharedManager] deleteClipWithUUID:entry.uuid completion:^(BOOL success, NSError * _Nullable error) {
        if (!success) {
            [self presentErrorAlert:error title:NSLocalizedString(@"EZTTSLib.CouldnTDeleteClip", nil)];
            completion(NO);
            return;
        }
        [self reloadClips];
        completion(YES);
    }];
}

#pragma mark - Playback

- (void)togglePlaybackForEntry:(EZTTSManifestEntry *)entry {
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];

    // Same clip as the one already loaded: pause or resume it.
    if ([self isClipUUIDLoaded:entry.uuid] && player.state != EZMediaPlayerStateFailed) {
        [player togglePlayPause];
        return;
    }

    NSURL *audioURL = [[EZTTSLibraryManager sharedManager] absoluteURLForEntry:entry];
    if (!audioURL || ![[NSFileManager defaultManager] fileExistsAtPath:audioURL.path]) {
        NSError *missingError = [NSError errorWithDomain:@"EZTTSLibrary"
                                                    code:-2
                                                userInfo:@{ NSLocalizedDescriptionKey: @"This clip's audio file is missing. Try regenerating it." }];
        [self presentErrorAlert:missingError title:NSLocalizedString(@"EZTTSLib.CouldnTPlayClip", nil)];
        return;
    }

    id storedRate = entry.metadata[@"playbackRate"];
    float rate = [storedRate isKindOfClass:[NSNumber class]] ? [storedRate floatValue] : 1.0f;
    NSString *title = entry.preview.length > 0 ? entry.preview : entry.prompt;
    if (title.length > 60) title = [[title substringToIndex:60] stringByAppendingString:@"…"];
    NSString *subtitle = entry.voiceName.length > 0
        ? [NSString stringWithFormat:@"Text to Speech · %@", entry.voiceName]
        : @"Text to Speech";

    [player playItem:[EZMediaPlayerItem itemWithIdentifier:[kEZTTSPlayerIdentifierPrefix stringByAppendingString:entry.uuid]
                                                     title:title
                                                  subtitle:subtitle
                                                   fileURL:audioURL
                                              durationHint:entry.duration
                                              playbackRate:rate]];
}

/// Stops the shared player, but only when what is loaded is one of this
/// screen's clips (the player is shared with chat songs and other screens).
- (void)stopPlayback {
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    if (player.currentItem && [player.currentItem.identifier hasPrefix:kEZTTSPlayerIdentifierPrefix]) {
        [player stop];
    }
}

#pragma mark - Shared player mirroring

/// YES if this clip is the one loaded in the shared player (playing, paused or loading).
- (BOOL)isClipUUIDLoaded:(NSString *)uuid {
    if (uuid.length == 0) return NO;
    return [[EZMediaPlayerManager sharedManager]
            isCurrentItemWithIdentifier:[kEZTTSPlayerIdentifierPrefix stringByAppendingString:uuid]];
}

/// YES if this clip is loaded and not paused or failed, which is what the row
/// button's "playing" look means.
- (BOOL)isClipUUIDActivelyPlaying:(NSString *)uuid {
    if (![self isClipUUIDLoaded:uuid]) return NO;
    EZMediaPlayerState state = [EZMediaPlayerManager sharedManager].state;
    return state == EZMediaPlayerStatePlaying || state == EZMediaPlayerStateLoading;
}

- (CGFloat)currentPlaybackProgress {
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    return player.duration > 0 ? (CGFloat)(player.currentTime / player.duration) : 0;
}

/// Called whenever the shared player changes (and ~4x a second while playing).
/// Walks the visible rows so each shows its own play state and progress, which
/// also clears the old row when another clip or a chat song takes over.
- (void)sharedPlayerDidUpdate:(NSNotification *)notification {
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    for (NSIndexPath *indexPath in self.tableView.indexPathsForVisibleRows) {
        if (indexPath.row >= (NSInteger)self.clips.count) continue;
        EZTTSManifestEntry *entry = self.clips[indexPath.row];
        EZTTSLibraryClipCell *cell = (EZTTSLibraryClipCell *)[self.tableView cellForRowAtIndexPath:indexPath];
        if (![cell isKindOfClass:[EZTTSLibraryClipCell class]]) continue;
        BOOL loaded = [self isClipUUIDLoaded:entry.uuid];
        [cell setPlaying:[self isClipUUIDActivelyPlaying:entry.uuid]];
        [cell setPlaybackProgress:(loaded ? [self currentPlaybackProgress] : 0) animated:NO];
    }
    if ([self isCurrentClipFailed:player]) {
        // The shared player has no UI of its own. Show the reason once, then
        // unload the clip so the alert doesn't repeat on every update.
        NSString *reason = player.errorMessage ?: NSLocalizedString(@"EZTTSLib.TheClipCouldnTBePlayed", nil);
        [player stop];
        NSError *error = [NSError errorWithDomain:@"EZTTSLibrary" code:-3
                                         userInfo:@{ NSLocalizedDescriptionKey: reason }];
        [self presentErrorAlert:error title:NSLocalizedString(@"EZTTSLib.CouldnTPlayClip", nil)];
    }
}

- (BOOL)isCurrentClipFailed:(EZMediaPlayerManager *)player {
    return player.state == EZMediaPlayerStateFailed &&
           [player.currentItem.identifier hasPrefix:kEZTTSPlayerIdentifierPrefix];
}

#pragma mark - Cell lookup helpers

- (nullable NSIndexPath *)indexPathForClipUUID:(NSString *)uuid {
    NSUInteger idx = [self.clips indexOfObjectPassingTest:^BOOL(EZTTSManifestEntry *entry, NSUInteger i, BOOL *stop) {
        return [entry.uuid isEqualToString:uuid];
    }];
    if (idx == NSNotFound) return nil;
    return [NSIndexPath indexPathForRow:idx inSection:0];
}

#pragma mark - Multi-select mode

- (void)selectButtonTapped {
    [self setSelectionModeActive:!self.tableView.isEditing];
}

- (void)setSelectionModeActive:(BOOL)active {
    if (active) {
        [self stopPlayback]; // don't let a playing clip fight with picking clips to combine
    } else {
        [self.selectedUUIDsInOrder removeAllObjects];
    }
    [self.tableView setEditing:active animated:YES];
    self.selectBarButtonItem.title = active ? NSLocalizedString(@"EZTTSLib.Cancel", nil) : NSLocalizedString(@"EZTTSLib.Select", nil);

    if (active) {
        UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                                                target:nil action:NULL];
        self.toolbarItems = @[flex, self.combineBarButtonItem];
        // This controller is a child embedded in the TTS screen, and a
        // navigation controller's toolbar shows the TOP controller's
        // items — setting them only here left the toolbar empty, so the
        // Combine button never appeared and merge was unreachable.
        // Mirror them onto the parent so they actually render.
        self.parentViewController.toolbarItems = self.toolbarItems;
    } else {
        self.parentViewController.toolbarItems = nil;
    }
    [self.navigationController setToolbarHidden:!active animated:YES];
    [self updateCombineButtonState];
}

- (void)updateCombineButtonState {
    NSUInteger count = self.selectedUUIDsInOrder.count;
    self.combineBarButtonItem.enabled = (count >= 2);
    self.combineBarButtonItem.title = count > 0
        ? [NSString stringWithFormat:@"Combine (%lu)", (unsigned long)count]
        : NSLocalizedString(@"EZTTSLib.Combine", nil);
}

#pragma mark - Combine

- (void)combineButtonTapped {
    if (self.selectedUUIDsInOrder.count < 2) return;

    // Snapshot the order now — selectedUUIDsInOrder keeps mutating as the user taps,
    // and this button action shouldn't race with that.
    NSArray<NSString *> *orderedUUIDs = [self.selectedUUIDsInOrder copy];
    EZTTSLibraryManager *manager = [EZTTSLibraryManager sharedManager];

    NSMutableArray<EZTTSManifestEntry *> *orderedEntries = [NSMutableArray arrayWithCapacity:orderedUUIDs.count];
    for (NSString *uuid in orderedUUIDs) {
        EZTTSManifestEntry *entry = [manager clipWithUUID:uuid];
        if (entry) [orderedEntries addObject:entry];
    }
    if (orderedEntries.count < 2) {
        [self presentErrorAlert:[NSError errorWithDomain:@"EZTTSLibraryViewController" code:-2
            userInfo:@{NSLocalizedDescriptionKey: @"Some selected clips could no longer be found."}]
                            title:@"Couldn't combine"];
        return;
    }

    UIAlertController *progress = [UIAlertController alertControllerWithTitle:nil
                                                                        message:NSLocalizedString(@"EZTTSLib.CombiningClipsNN", nil)
                                                                 preferredStyle:UIAlertControllerStyleAlert];
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.color = EZTTSNeonCyan();
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [progress.view addSubview:spinner];
    [NSLayoutConstraint activateConstraints:@[
        [spinner.centerXAnchor constraintEqualToAnchor:progress.view.centerXAnchor],
        [spinner.bottomAnchor constraintEqualToAnchor:progress.view.bottomAnchor constant:-20]
    ]];
    [spinner startAnimating];
    [self presentViewController:progress animated:YES completion:nil];

    __weak typeof(self) weakSelf = self;
    [self exportCombinedAudioForEntries:orderedEntries completion:^(NSURL * _Nullable outputURL, NSError * _Nullable error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [progress dismissViewControllerAnimated:YES completion:^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                if (error || !outputURL) {
                    [strongSelf presentErrorAlert:error ?: [NSError errorWithDomain:@"EZTTSLibraryViewController" code:-3
                        userInfo:@{NSLocalizedDescriptionKey: @"Could not combine the selected clips."}]
                                              title:@"Combine failed"];
                    return;
                }
                [strongSelf archiveAndPlayCombinedAudioAtURL:outputURL fromEntries:orderedEntries];
            }];
        });
    }];
}

/// Concatenates the given entries' audio, in the order provided, into a single track
/// via AVMutableComposition, then exports to a temp .m4a. m4a is used for the export
/// regardless of the sources' original formats — AVAssetExportPresetAppleM4A is always
/// available for an audio-only composition, and AVFoundation transparently decodes and
/// resamples each source (mp3, wav, whatever mix) while assembling the timeline, so
/// mismatched source formats/sample rates aren't a problem.
/// Runs entirely off the main thread: asset track/duration access below is synchronous
/// I/O, and this can be called right after the user taps Combine.
- (void)exportCombinedAudioForEntries:(NSArray<EZTTSManifestEntry *> *)entries
                            completion:(void (^)(NSURL * _Nullable outputURL, NSError * _Nullable error))completion
{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        EZTTSLibraryManager *manager = [EZTTSLibraryManager sharedManager];
        AVMutableComposition *composition = [AVMutableComposition composition];
        AVMutableCompositionTrack *track = [composition addMutableTrackWithMediaType:AVMediaTypeAudio
                                                                      preferredTrackID:kCMPersistentTrackID_Invalid];

        CMTime cursor = kCMTimeZero;
        for (EZTTSManifestEntry *entry in entries) {
            NSURL *sourceURL = [manager absoluteURLForEntry:entry];
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:sourceURL options:nil];
            NSArray<AVAssetTrack *> *audioTracks = [asset tracksWithMediaType:AVMediaTypeAudio];
            if (audioTracks.count == 0) {
                EZLogf(EZLogLevelWarning, @"TTSLibrary", @"Combine: skipping clip %@ — no audio track found", entry.uuid);
                continue;
            }
            AVAssetTrack *sourceTrack = audioTracks.firstObject;
            CMTimeRange range = CMTimeRangeMake(kCMTimeZero, asset.duration);
            NSError *insertError;
            BOOL inserted = [track insertTimeRange:range ofTrack:sourceTrack atTime:cursor error:&insertError];
            if (!inserted) {
                EZLogf(EZLogLevelWarning, @"TTSLibrary", @"Combine: failed to append clip %@: %@", entry.uuid, insertError.localizedDescription);
                continue;
            }
            cursor = CMTimeAdd(cursor, asset.duration);
        }

        if (CMTimeCompare(cursor, kCMTimeZero) == 0) {
            completion(nil, [NSError errorWithDomain:@"EZTTSLibraryViewController" code:-4
                userInfo:@{NSLocalizedDescriptionKey: @"None of the selected clips could be read."}]);
            return;
        }

        NSString *filename = [NSString stringWithFormat:@"combine_%lld.m4a", (long long)[[NSDate date] timeIntervalSince1970]];
        NSURL *outputURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:filename]];
        [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil]; // exporter refuses to overwrite

        AVAssetExportSession *exportSession = [[AVAssetExportSession alloc] initWithAsset:composition
                                                                                presetName:AVAssetExportPresetAppleM4A];
        exportSession.outputURL = outputURL;
        exportSession.outputFileType = AVFileTypeAppleM4A;

        [exportSession exportAsynchronouslyWithCompletionHandler:^{
            switch (exportSession.status) {
                case AVAssetExportSessionStatusCompleted:
                    completion(outputURL, nil);
                    break;
                case AVAssetExportSessionStatusCancelled:
                    completion(nil, [NSError errorWithDomain:@"EZTTSLibraryViewController" code:-5
                        userInfo:@{NSLocalizedDescriptionKey: @"Export was cancelled."}]);
                    break;
                default:
                    completion(nil, exportSession.error ?: [NSError errorWithDomain:@"EZTTSLibraryViewController" code:-6
                        userInfo:@{NSLocalizedDescriptionKey: @"Export failed."}]);
                    break;
            }
        }];
    });
}

/// Archives the merged file through the same manager path every other generated clip
/// goes through — saveAudioData:... — so it shows up in History like any other entry,
/// then plays it back and exits selection mode.
- (void)archiveAndPlayCombinedAudioAtURL:(NSURL *)fileURL fromEntries:(NSArray<EZTTSManifestEntry *> *)entries {
    NSData *audioData = [NSData dataWithContentsOfURL:fileURL];
    [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil]; // manager writes its own permanent copy

    if (!audioData || audioData.length == 0) {
        [self presentErrorAlert:[NSError errorWithDomain:@"EZTTSLibraryViewController" code:-7
            userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"EZTTSLib.TheCombinedAudioCameBackEmpty", nil)}]
                            title:@"Combine failed"];
        return;
    }

    NSMutableArray<NSString *> *promptFragments = [NSMutableArray arrayWithCapacity:entries.count];
    for (EZTTSManifestEntry *entry in entries) {
        [promptFragments addObject:entry.prompt.length > 0 ? entry.prompt : @"…"];
    }
    NSString *combinedPrompt = [NSString stringWithFormat:NSLocalizedString(@"EZTTSLib.CombinedLuClips", nil),
                                 (unsigned long)entries.count,
                                 [promptFragments componentsJoinedByString:@" | "]];

    EZTTSManifestEntry *firstEntry = entries.firstObject;
    __weak typeof(self) weakSelf = self;
    [[EZTTSLibraryManager sharedManager] saveAudioData:audioData
                                                  prompt:combinedPrompt
                                               voiceName:firstEntry.voiceName
                                                 voiceID:firstEntry.voiceID
                                                provider:@"combined"
                                                   model:nil
                                               extension:@"m4a"
                                                metadata:@{@"edited": @YES}
                                              completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf setSelectionModeActive:NO];
            [strongSelf reloadClips];
            if (error || !newEntry) {
                [strongSelf presentErrorAlert:error ?: [NSError errorWithDomain:@"EZTTSLibraryViewController" code:-8
                    userInfo:@{NSLocalizedDescriptionKey: @"Could not save the combined clip."}]
                                          title:@"Combine failed"];
                return;
            }
            [strongSelf togglePlaybackForEntry:newEntry];
        });
    }];
}

#pragma mark - Clip actions (share button menu)

/// One menu behind the row's share button: the plain share sheet, plus
/// the actions that used to be their own row buttons (Edit, Regenerate)
/// and Rename.
- (void)presentClipActionsForEntry:(EZTTSManifestEntry *)entry sourceView:(UIView *)sourceView {
    __weak typeof(self) weakSelf = self;
    NSArray<NSDictionary *> *options = @[
        @{ @"title": NSLocalizedString(@"EZTTSLib.Share", nil), @"icon": @"square.and.arrow.up",
           @"handler": ^{ [weakSelf presentShareSheetForEntry:entry sourceView:sourceView]; } },
        @{ @"title": @"Share to Featured", @"icon": @"star",
           @"handler": ^{ [weakSelf presentFeaturedShareForEntry:entry]; } },
        @{ @"title": @"Edit", @"icon": @"pencil",
           @"handler": ^{ [weakSelf editEntry:entry]; } },
        @{ @"title": @"Regenerate", @"icon": @"arrow.clockwise",
           @"handler": ^{ [weakSelf regenerateEntry:entry]; } },
        @{ @"title": @"Rename", @"icon": @"tag",
           @"handler": ^{ [weakSelf presentRenameAlertForEntry:entry]; } },
    ];
    NSString *heading = entry.metadata[@"title"];
    if (![heading isKindOfClass:[NSString class]] || heading.length == 0) {
        heading = entry.preview.length > 0 ? entry.preview : entry.prompt;
    }
    EZTTSOptionsSheetViewController *sheet = [[EZTTSOptionsSheetViewController alloc] init];
    sheet.heading = heading;
    sheet.options = options;
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:sheet];
    navigation.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        NSMutableArray<UISheetPresentationControllerDetent *> *detents = [NSMutableArray array];
        if (@available(iOS 16.0, *)) {
            CGFloat height = 116 + options.count * 54.0;
            [detents addObject:[UISheetPresentationControllerDetent customDetentWithIdentifier:@"options"
                                                                                        resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> context) {
                return MIN(height, context.maximumDetentValue * 0.85);
            }]];
        }
        [detents addObject:UISheetPresentationControllerDetent.largeDetent];
        navigation.sheetPresentationController.detents = detents;
        navigation.sheetPresentationController.prefersGrabberVisible = YES;
    }
    [self presentViewController:navigation animated:YES completion:nil];
}

- (void)presentRenameAlertForEntry:(EZTTSManifestEntry *)entry {
    NSString *current = entry.metadata[@"title"];
    if (![current isKindOfClass:[NSString class]] || current.length == 0) {
        current = entry.preview.length > 0 ? entry.preview : entry.prompt;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZTTSLib.RenameClip", nil)
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        EZInstallKeyboardDoneBar(textField);
        textField.text = current;
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZTTSLib.Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZTTSLib.Save", nil) style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSString *title = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (title.length == 0) {
            // The alert dismisses regardless of the early return, so say so
            // instead of vanishing with nothing renamed.
            [weakSelf presentErrorAlert:[NSError errorWithDomain:@"EZTTSLibrary" code:-3
                userInfo:@{NSLocalizedDescriptionKey: @"Give the clip a name first."}]
                                  title:@"Couldn't rename clip"];
            return;
        }
        [[EZTTSLibraryManager sharedManager] renameClipWithUUID:entry.uuid
                                                          title:title
                                                     completion:^(EZTTSManifestEntry * _Nullable updated, NSError * _Nullable error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error || !updated) {
                    [weakSelf presentErrorAlert:error ?: [NSError errorWithDomain:@"EZTTSLibrary" code:-9
                        userInfo:@{NSLocalizedDescriptionKey: @"Could not rename the clip."}]
                                          title:@"Couldn't rename clip"];
                    return;
                }
                [weakSelf reloadClips];
            });
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Sharing

/// Featured TTS share: the clip lives only on this device, so the
/// audio bytes upload with the submission (the server caps them at
/// 25 MB, the storage bucket's own per-file ceiling). Share =
/// submit, not publish — the clip joins the public
/// Featured TTS playlist only after the admin approves it.
- (void)presentFeaturedShareForEntry:(EZTTSManifestEntry *)entry {
    NSString *defaultTitle = entry.metadata[@"title"];
    if (![defaultTitle isKindOfClass:[NSString class]] || defaultTitle.length == 0) {
        defaultTitle = entry.preview.length > 0 ? entry.preview : entry.prompt;
    }
    if (defaultTitle.length > 60) defaultTitle = [[defaultTitle substringToIndex:60] stringByAppendingString:@"…"];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZTTSLib.ShareToFeaturedTts", nil)
                                                                   message:NSLocalizedString(@"EZTTSLib.YourClipGoesToTheReview", nil)
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        EZInstallKeyboardDoneBar(textField);
        textField.text = defaultTitle;
        textField.placeholder = NSLocalizedString(@"EZTTSLib.Title", nil);
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        EZInstallKeyboardDoneBar(textField);
        textField.placeholder = NSLocalizedString(@"EZTTSLib.ArtistCreditBlankYourDisplayName", nil);
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZTTSLib.Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZTTSLib.Share", nil) style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSString *title = [alert.textFields[0].text stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *credit = [alert.textFields[1].text stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (title.length == 0) {
            // The alert dismisses regardless of the early return, so say so
            // instead of vanishing with nothing shared.
            [weakSelf presentErrorAlert:[NSError errorWithDomain:@"EZTTSLibrary" code:-3
                userInfo:@{NSLocalizedDescriptionKey: @"Give the clip a title first."}]
                                  title:NSLocalizedString(@"EZTTSLib.CouldnTShareClip", nil)];
            return;
        }

        NSURL *audioURL = [[EZTTSLibraryManager sharedManager] absoluteURLForEntry:entry];
        // Size first: an over-cap clip was fully read into memory before
        // being rejected, and the read of up to 25 MB froze the sheet.
        NSDictionary *attrs = audioURL ? [[NSFileManager defaultManager] attributesOfItemAtPath:audioURL.path error:nil] : nil;
        unsigned long long fileSize = [attrs[NSFileSize] unsignedLongLongValue];
        if (fileSize == 0) {
            [weakSelf presentErrorAlert:[NSError errorWithDomain:@"EZTTSLibrary" code:-2
                userInfo:@{NSLocalizedDescriptionKey: @"This clip's audio file is missing."}]
                                  title:NSLocalizedString(@"EZTTSLib.CouldnTShareClip", nil)];
            return;
        }
        NSString *ext = audioURL.pathExtension.lowercaseString ?: @"mp3";
        if (fileSize > 25 * 1024 * 1024) {
            // Over the sharing cap: instead of a dead end, open the trim
            // timeline so the user can pick the stretch that fits.
            EZShareTrimViewController *trimmer = [[EZShareTrimViewController alloc]
                initWithAudioURL:audioURL
                        maxBytes:25 * 1024 * 1024
                      completion:^(NSURL *trimmedURL, NSTimeInterval trimmedDuration) {
                if (!trimmedURL) return; // cancelled — nothing shared
                // The read of up to 25 MB ran on the main thread — do it
                // off-thread, and delete the temp file once it is in
                // memory: every trim left a ~25 MB file behind in tmp.
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    NSData *trimmedData = [NSData dataWithContentsOfURL:trimmedURL];
                    [[NSFileManager defaultManager] removeItemAtURL:trimmedURL error:nil];
                    if (!trimmedData.length) {
                        // The trimmer only finishes with a verified
                        // under-cap file, so an empty export is the only
                        // reachable failure here — say so, instead of
                        // blaming the size limit.
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [weakSelf presentErrorAlert:[NSError errorWithDomain:@"EZTTSLibrary" code:-11
                                userInfo:@{NSLocalizedDescriptionKey: @"The trimmed clip couldn't be read."}]
                                                  title:NSLocalizedString(@"EZTTSLib.CouldnTShareClip", nil)];
                        });
                        return;
                    }
                    if (trimmedData.length > 25 * 1024 * 1024) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [weakSelf presentErrorAlert:[NSError errorWithDomain:@"EZTTSLibrary" code:-11
                                userInfo:@{NSLocalizedDescriptionKey: @"The trimmed clip is still over the 25 MB sharing limit."}]
                                                  title:@"Clip too large"];
                        });
                        return;
                    }
                    NSString *trimmedExt = trimmedURL.pathExtension.lowercaseString ?: @"m4a";
                    [weakSelf submitFeaturedShareForEntry:entry title:title credit:credit
                                                audioData:trimmedData ext:trimmedExt duration:trimmedDuration];
                });
            }];
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:trimmer];
            [weakSelf presentViewController:nav animated:YES completion:nil];
            return;
        }
        // The read + base64 of up to 25 MB froze the share sheet — read
        // off the main thread; the submit encodes off-thread too.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *readError = nil;
            NSData *audioData = [NSData dataWithContentsOfURL:audioURL options:0 error:&readError];
            if (!audioData.length) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf presentErrorAlert:readError ?: [NSError errorWithDomain:@"EZTTSLibrary" code:-2
                        userInfo:@{NSLocalizedDescriptionKey: @"This clip's audio file is missing."}]
                                          title:NSLocalizedString(@"EZTTSLib.CouldnTShareClip", nil)];
                });
                return;
            }
            [weakSelf submitFeaturedShareForEntry:entry title:title credit:credit
                                        audioData:audioData ext:ext duration:entry.duration];
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)submitFeaturedShareForEntry:(EZTTSManifestEntry *)entry
                              title:(NSString *)title
                             credit:(NSString *)credit
                          audioData:(NSData *)audioData
                                ext:(NSString *)ext
                           duration:(NSTimeInterval)duration {
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] submitTTSClipWithTitle:title
                                              artistCredit:credit.length ? credit : nil
                                                 voiceName:entry.voiceName
                                                      text:entry.prompt
                                                durationMs:(NSInteger)llround(duration * 1000.0)
                                                  clipUUID:entry.uuid
                                                 audioData:audioData
                                             fileExtension:ext
                                                completion:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                [weakSelf presentErrorAlert:error title:NSLocalizedString(@"EZTTSLib.CouldnTShareClip", nil)];
                return;
            }
            UIAlertController *done = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZTTSLib.SentForReview", nil)
                                                                            message:NSLocalizedString(@"EZTTSLib.YourClipIsInTheFeatured", nil)
                                                                     preferredStyle:UIAlertControllerStyleAlert];
            [done addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [weakSelf presentViewController:done animated:YES completion:nil];
        });
    }];
}

- (void)presentShareSheetForEntry:(EZTTSManifestEntry *)entry sourceView:(UIView *)sourceView {
    // Same export rule as the editor: edited clips need a purchase,
    // unedited clips are free up to 15 seconds, longer needs a
    // purchase. The server decides — exiting the editor and swiping
    // Share here is not a way around it.
    BOOL edited = [EZEntitlementManager
        exportEntryIsEditedWithMetadata:entry.metadata
                               provider:entry.provider
                                   uuid:entry.uuid
                         libraryRootURL:[EZTTSLibraryManager sharedManager].libraryRootURL];
    // A zero/missing manifest duration is not evidence the clip is
    // long: measure the file itself before gating on it, so a short
    // unedited clip is not paywalled by a missing number.
    double duration = entry.duration;
    if (!edited && duration <= 0) {
        NSURL *fileURL = [[EZTTSLibraryManager sharedManager]
            absoluteURLForEntry:entry];
        if (fileURL) {
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL
                                                    options:nil];
            double measured = CMTimeGetSeconds(asset.duration);
            if (measured > 0 && isfinite(measured)) duration = measured;
        }
    }
    __weak typeof(self) weakSelf = self;
    [[EZEntitlementManager shared]
        requireExportGateForKind:EZExportKindTTS
                          edited:edited
                 durationSeconds:duration
                       presenter:self
                         message:(edited
                             ? NSLocalizedString(@"EZPurchaseGate.EditedExportMessage", nil)
                             : NSLocalizedString(@"EZPurchaseGate.LongTTSExportMessage", nil))
                     featureName:NSLocalizedString(@"EZTTSLib.Share", nil)
                         proceed:^{
        [weakSelf presentShareSheetNowForEntry:entry sourceView:sourceView];
    }];
}

- (void)presentShareSheetNowForEntry:(EZTTSManifestEntry *)entry sourceView:(UIView *)sourceView {
    NSURL *exportURL = [[EZTTSLibraryManager sharedManager] exportURLForClipWithUUID:entry.uuid];
    if (!exportURL) {
        NSError *missing = [NSError errorWithDomain:@"EZTTSLibraryViewController"
                                                 code:-1
                                             userInfo:@{NSLocalizedDescriptionKey: @"That clip's audio file could not be found on disk."}];
        [self presentErrorAlert:missing title:NSLocalizedString(@"EZTTSLib.CouldnTShareClip", nil)];
        return;
    }

    UIActivityViewController *activityVC = [[UIActivityViewController alloc] initWithActivityItems:@[exportURL]
                                                                                applicationActivities:nil];
    // Required on iPad — UIActivityViewController is presented as a popover there, and
    // without an anchor it throws at presentation time.
    if (activityVC.popoverPresentationController) {
        activityVC.popoverPresentationController.sourceView = sourceView;
        activityVC.popoverPresentationController.sourceRect = sourceView.bounds;
    }
    [self presentViewController:activityVC animated:YES completion:nil];
}

#pragma mark - Errors

- (void)presentErrorAlert:(NSError *)error title:(NSString *)title {
    EZLogf(EZLogLevelError, @"TTSLibrary", @"%@: %@", title, error.localizedDescription);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                     message:error.localizedDescription
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
