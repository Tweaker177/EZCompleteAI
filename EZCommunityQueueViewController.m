// EZCommunityQueueViewController.m
// EZCompleteUI
//
// Implementation of the Community Playlist curation queue. See the
// header. Rows are built in code (this is a small admin tool, like
// BRCommunityAdminViewController); approving or rejecting removes the
// row on success and explains itself on failure. Below the queue, an
// "On playlist" section lists the live songs with a Remove action, and
// a "Removed" section keeps the taken-down songs — data intact, plays
// and likes included — with a Restore action. The playlist section is
// editable: the Reorder button puts it in drag mode and the order is
// saved to the server as it changes, and every live row shows its
// artwork state (live, on file but unpublished, or none) with a
// Publish art action when a stored cover just needs its public copy.
//
// Previewing: one play button in the bar at the top plays whichever
// submission is selected — tapping a row selects it and starts its
// preview. The preview streams from the signed URL the server mints
// for the queue; it is not a play (nothing is counted) and the song
// stays private unless it is approved.
//
// Below the song sections, the same three states repeat for Featured
// TTS voice clips (waiting / on playlist / removed), moderated through
// the same service calls the standalone TTS queue used. A waiting
// clip's row tap plays its signed preview.

#import "EZCommunityQueueViewController.h"
#import "EZMusicService.h"
#import "EZMediaPlayerManager.h"
#import "EZTheme.h"

@interface EZCommunityQueueViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, copy) NSString *adminSecret;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) NSArray<NSDictionary *> *submissions;
@property (nonatomic, strong) NSArray<NSDictionary *> *approvedSongs;
@property (nonatomic, strong) NSArray<NSDictionary *> *removedSongs;
@property (nonatomic, strong) NSArray<NSDictionary *> *ttsSubmissions;
@property (nonatomic, strong) NSArray<NSDictionary *> *ttsApprovedClips;
@property (nonatomic, strong) NSArray<NSDictionary *> *ttsRemovedClips;
@property (nonatomic, strong) UIButton *previewButton;
@property (nonatomic, strong) UILabel *previewTitleLabel;
@property (nonatomic, copy) NSString *selectedSongID;
@property (nonatomic, strong) NSMutableSet<NSString *> *actionsInFlight;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *artCache;
@property (nonatomic, strong) NSMutableSet<NSString *> *artFetchesInFlight;
@property (nonatomic) BOOL reorderSaveInFlight;
@property (nonatomic) BOOL reorderDirty;
@end

@implementation EZCommunityQueueViewController

- (instancetype)initWithAdminSecret:(NSString *)secret {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _adminSecret = [secret copy];
        _submissions = @[];
        _approvedSongs = @[];
        _removedSongs = @[];
        _ttsSubmissions = @[];
        _ttsApprovedClips = @[];
        _ttsRemovedClips = @[];
        _actionsInFlight = [NSMutableSet set];
        _artCache = [NSMutableDictionary dictionary];
        _artFetchesInFlight = [NSMutableSet set];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Featured Queue";
    self.view.backgroundColor = [EZTheme chatBackgroundColor];

    // The one preview control: a slim bar above the list showing the
    // selected submission, with the single play/pause button.
    UIView *previewBar = [[UIView alloc] init];
    previewBar.translatesAutoresizingMaskIntoConstraints = NO;
    previewBar.backgroundColor = [EZTheme chatBackgroundColor];
    [self.view addSubview:previewBar];

    self.previewButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.previewButton setImage:[UIImage systemImageNamed:@"play.circle.fill"
                                          withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:30]]
                        forState:UIControlStateNormal];
    self.previewButton.tintColor = [EZTheme goldColor];
    self.previewButton.accessibilityLabel = @"Play preview";
    self.previewButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.previewButton addTarget:self action:@selector(previewButtonTapped) forControlEvents:UIControlEventTouchUpInside];
    [previewBar addSubview:self.previewButton];

    self.previewTitleLabel = [[UILabel alloc] init];
    self.previewTitleLabel.text = @"Select a song to preview";
    self.previewTitleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.previewTitleLabel.textColor = [EZTheme primaryTextColor];
    self.previewTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [previewBar addSubview:self.previewTitleLabel];

    UIView *hairline = [[UIView alloc] init];
    hairline.translatesAutoresizingMaskIntoConstraints = NO;
    hairline.backgroundColor = [EZTheme hairlineColor];
    [previewBar addSubview:hairline];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.rowHeight = 76;
    self.tableView.estimatedRowHeight = 76;
    self.tableView.backgroundColor = [EZTheme chatBackgroundColor];
    self.tableView.separatorColor = [EZTheme hairlineColor];
    self.tableView.tableFooterView = [[UIView alloc] init];
    [self.view addSubview:self.tableView];

    self.emptyLabel = [[UILabel alloc] init];
    self.emptyLabel.text = @"Nothing waiting for review.";
    self.emptyLabel.font = [UIFont systemFontOfSize:15];
    self.emptyLabel.textColor = [EZTheme secondaryTextColor];
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.numberOfLines = 0;
    self.tableView.backgroundView = self.emptyLabel;
    self.emptyLabel.hidden = YES;

    UIRefreshControl *refresh = [[UIRefreshControl alloc] init];
    [refresh addTarget:self action:@selector(loadQueue) forControlEvents:UIControlEventValueChanged];
    self.tableView.refreshControl = refresh;

    // The playlist section is drag-reorderable; the button toggles the
    // table's editing mode, where only live rows can move.
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Reorder"
                                                                              style:UIBarButtonItemStylePlain
                                                                             target:self
                                                                             action:@selector(toggleReorder)];

    // The preview button's glyph follows the shared player. Only the
    // preview bar refreshes on player updates — reloading the table
    // here (the notification fires ~4x/sec during playback) rebuilds
    // cells mid-touch, which swallows Approve/Remove taps and then
    // lets a burst of them land on the wrong rows.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(playerDidUpdate)
                                                 name:EZMediaPlayerDidUpdateNotification
                                               object:nil];

    [NSLayoutConstraint activateConstraints:@[
        [previewBar.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [previewBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [previewBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [previewBar.heightAnchor constraintEqualToConstant:56],
        [self.previewButton.leadingAnchor constraintEqualToAnchor:previewBar.leadingAnchor constant:12],
        [self.previewButton.centerYAnchor constraintEqualToAnchor:previewBar.centerYAnchor],
        [self.previewButton.widthAnchor constraintEqualToConstant:44],
        [self.previewButton.heightAnchor constraintEqualToConstant:44],
        [self.previewTitleLabel.leadingAnchor constraintEqualToAnchor:self.previewButton.trailingAnchor constant:8],
        [self.previewTitleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:previewBar.trailingAnchor constant:-16],
        [self.previewTitleLabel.centerYAnchor constraintEqualToAnchor:previewBar.centerYAnchor],
        [hairline.leadingAnchor constraintEqualToAnchor:previewBar.leadingAnchor],
        [hairline.trailingAnchor constraintEqualToAnchor:previewBar.trailingAnchor],
        [hairline.bottomAnchor constraintEqualToAnchor:previewBar.bottomAnchor],
        [hairline.heightAnchor constraintEqualToConstant:1],
        [self.tableView.topAnchor constraintEqualToAnchor:previewBar.bottomAnchor],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    [self loadQueue];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // A preview belongs to the review session: closing the queue stops
    // it instead of leaving an unlisted song playing with no surface
    // that can show or stop it.
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    if ([player.currentItem.identifier hasPrefix:@"community-preview:"] ||
        [player.currentItem.identifier hasPrefix:@"ezttspreview:"]) [player stop];
}

- (void)playerDidUpdate {
    [self refreshPreviewBar];
}

- (void)loadQueue {
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] fetchCommunityAdminListsWithAdminSecret:self.adminSecret
        completion:^(NSArray<NSDictionary *> *submissions, NSArray<NSDictionary *> *approved, NSArray<NSDictionary *> *removed, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf.tableView.refreshControl endRefreshing];
        if (error) {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Couldn't Load Queue"
                                                                             message:error.localizedDescription
                                                                      preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:alert animated:YES completion:nil];
            return;
        }
        strongSelf.submissions = submissions ?: @[];
        strongSelf.approvedSongs = approved ?: @[];
        strongSelf.removedSongs = removed ?: @[];
        // Keep the selection if it is still waiting; otherwise fall
        // back to the first submission so the one button always has a
        // song once the queue is non-empty.
        if (![strongSelf submissionForSongID:strongSelf.selectedSongID]) {
            id firstID = strongSelf.submissions.firstObject[@"id"];
            strongSelf.selectedSongID = [firstID isKindOfClass:[NSString class]] ? firstID : nil;
        }
        [strongSelf refreshEmptyLabel];
        [strongSelf.tableView reloadData];
        [strongSelf refreshPreviewBar];
    }];

    [[EZMusicService sharedService] fetchCommunityTTSAdminListsWithAdminSecret:self.adminSecret
        completion:^(NSArray<NSDictionary *> *submissions, NSArray<NSDictionary *> *approved, NSArray<NSDictionary *> *removed, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || error) return;
        strongSelf.ttsSubmissions = submissions ?: @[];
        strongSelf.ttsApprovedClips = approved ?: @[];
        strongSelf.ttsRemovedClips = removed ?: @[];
        [strongSelf refreshEmptyLabel];
        [strongSelf.tableView reloadData];
    }];
}

- (void)refreshEmptyLabel {
    self.emptyLabel.hidden = (self.submissions.count + self.approvedSongs.count + self.removedSongs.count
        + self.ttsSubmissions.count + self.ttsApprovedClips.count + self.ttsRemovedClips.count) > 0;
}

#pragma mark - Preview

- (NSDictionary *)submissionForSongID:(NSString *)songID {
    if (!songID.length) return nil;
    for (NSDictionary *submission in self.submissions) {
        NSString *otherID = [submission[@"id"] isKindOfClass:[NSString class]] ? submission[@"id"] : @"";
        if ([otherID isEqualToString:songID]) return submission;
    }
    return nil;
}

- (void)refreshPreviewBar {
    NSDictionary *submission = [self submissionForSongID:self.selectedSongID];
    NSString *title = [submission[@"title"] isKindOfClass:[NSString class]] ? submission[@"title"] : nil;
    self.previewTitleLabel.text = title.length ? title : @"Select a song to preview";
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    NSString *previewID = [@"community-preview:" stringByAppendingString:self.selectedSongID ?: @""];
    BOOL playing = self.selectedSongID.length && [player isCurrentItemWithIdentifier:previewID] && player.state == EZMediaPlayerStatePlaying;
    [self.previewButton setImage:[UIImage systemImageNamed:playing ? @"pause.circle.fill" : @"play.circle.fill"
                                          withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:30]]
                        forState:UIControlStateNormal];
    self.previewButton.accessibilityLabel = playing ? @"Pause preview" : @"Play preview";
    self.previewButton.enabled = (submission != nil);
}

// The single button: pauses or resumes the selected song's preview,
// or starts it when something else (or nothing) is in the player.
- (void)previewButtonTapped {
    NSDictionary *submission = [self submissionForSongID:self.selectedSongID];
    if (!submission) return;
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    NSString *previewID = [@"community-preview:" stringByAppendingString:self.selectedSongID];
    if ([player isCurrentItemWithIdentifier:previewID] && player.state != EZMediaPlayerStateFailed) {
        [player togglePlayPause];
        return;
    }
    [self startPreviewForSubmission:submission];
}

// Streams the pending song from its signed preview URL. Previewing is
// not a play: nothing is counted, and the song stays private unless it
// is approved.
- (void)startPreviewForSubmission:(NSDictionary *)submission {
    NSString *songID = [submission[@"id"] isKindOfClass:[NSString class]] ? submission[@"id"] : @"";
    NSString *previewURL = [submission[@"preview_url"] isKindOfClass:[NSString class]] ? submission[@"preview_url"] : @"";
    if (!songID.length) return;
    if (!previewURL.length) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"No Preview"
                                                                         message:@"This submission has no preview. Pull to refresh the queue and try again."
                                                                  preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    NSString *title = [submission[@"title"] isKindOfClass:[NSString class]] ? submission[@"title"] : @"Untitled song";
    NSString *artist = [submission[@"artist_credit"] isKindOfClass:[NSString class]] ? submission[@"artist_credit"] : @"";
    NSTimeInterval duration = [submission[@"duration_ms"] isKindOfClass:[NSNumber class]] ? [submission[@"duration_ms"] doubleValue] / 1000.0 : 0;
    EZMediaPlayerItem *item = [EZMediaPlayerItem itemWithIdentifier:[@"community-preview:" stringByAppendingString:songID]
                                                              title:title
                                                           subtitle:artist
                                                            fileURL:[NSURL URLWithString:previewURL]
                                                       durationHint:duration];
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    [player playItem:item];
    [player replaceUpNext:@[]];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 6;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return self.submissions.count ? @"Waiting for review" : nil;
    if (section == 1) return self.approvedSongs.count ? @"On playlist" : nil;
    if (section == 2) return self.removedSongs.count ? @"Removed" : nil;
    if (section == 3) return self.ttsSubmissions.count ? @"Voice clips — waiting for review" : nil;
    if (section == 4) return self.ttsApprovedClips.count ? @"Voice clips — on playlist" : nil;
    return self.ttsRemovedClips.count ? @"Voice clips — removed" : nil;
}

- (void)tableView:(UITableView *)tableView willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section {
    UITableViewHeaderFooterView *header = (UITableViewHeaderFooterView *)view;
    header.textLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    header.textLabel.textColor = [EZTheme secondaryTextColor];
    header.contentView.backgroundColor = [EZTheme chatBackgroundColor];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return (NSInteger)self.submissions.count;
    if (section == 1) return (NSInteger)self.approvedSongs.count;
    if (section == 2) return (NSInteger)self.removedSongs.count;
    if (section == 3) return (NSInteger)self.ttsSubmissions.count;
    if (section == 4) return (NSInteger)self.ttsApprovedClips.count;
    return (NSInteger)self.ttsRemovedClips.count;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    // Playlist rows carry a third line (artwork state) and two actions.
    // Voice-clip rows add the spoken text under the credit line.
    if (indexPath.section >= 3) return 100;
    return indexPath.section == 1 ? 118 : 76;
}

#pragma mark - Reordering the playlist

- (void)toggleReorder {
    BOOL editing = !self.tableView.editing;
    [self.tableView setEditing:editing animated:YES];
    self.navigationItem.rightBarButtonItem.title = editing ? @"Done" : @"Reorder";
    // Cells rebuild so the row buttons step aside for the drag handles.
    [self.tableView reloadData];
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 1;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return YES;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    return NO;
}

// A drag can never carry a live row out of the playlist section.
- (NSIndexPath *)tableView:(UITableView *)tableView targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)sourceIndexPath toProposedIndexPath:(NSIndexPath *)proposedDestinationIndexPath {
    if (proposedDestinationIndexPath.section == 1) return proposedDestinationIndexPath;
    NSInteger row = proposedDestinationIndexPath.section < 1 ? 0 : (NSInteger)self.approvedSongs.count - 1;
    return [NSIndexPath indexPathForRow:MAX(0, row) inSection:1];
}

- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)sourceIndexPath toIndexPath:(NSIndexPath *)destinationIndexPath {
    if (sourceIndexPath.section != 1 || destinationIndexPath.section != 1) return;
    if (sourceIndexPath.row == destinationIndexPath.row) return;
    NSMutableArray<NSDictionary *> *rows = [self.approvedSongs mutableCopy];
    NSDictionary *song = rows[(NSUInteger)sourceIndexPath.row];
    [rows removeObjectAtIndex:(NSUInteger)sourceIndexPath.row];
    [rows insertObject:song atIndex:(NSUInteger)destinationIndexPath.row];
    self.approvedSongs = rows;
    [self persistPlaylistOrder];
}

// Saves the full ordered id list. One save at a time: a drag that
// lands while a save is in flight marks the order dirty and the
// completion re-saves, so the last order set is always the one that
// reaches the server. A failed save resyncs from the server rather
// than leaving the screen showing an order nobody else has.
- (void)persistPlaylistOrder {
    if (self.reorderSaveInFlight) { self.reorderDirty = YES; return; }
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (NSDictionary *song in self.approvedSongs) {
        id value = song[@"id"];
        if ([value isKindOfClass:[NSString class]]) [ids addObject:value];
    }
    if (!ids.count) return;
    self.reorderSaveInFlight = YES;
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] reorderCommunitySongs:ids adminSecret:self.adminSecret
        completion:^(NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.reorderSaveInFlight = NO;
        if (error) {
            strongSelf.reorderDirty = NO;
            [strongSelf loadQueue];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Couldn't Save Order"
                                                                             message:error.localizedDescription
                                                                      preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:alert animated:YES completion:nil];
            return;
        }
        if (strongSelf.reorderDirty) {
            strongSelf.reorderDirty = NO;
            [strongSelf persistPlaylistOrder];
        }
    }];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 1) return [self approvedCellForRow:(NSUInteger)indexPath.row];
    if (indexPath.section == 2) return [self removedCellForRow:(NSUInteger)indexPath.row];
    if (indexPath.section >= 3) return [self ttsCellForSection:indexPath.section row:(NSUInteger)indexPath.row];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.backgroundColor = [UIColor clearColor];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    NSDictionary *submission = self.submissions[(NSUInteger)indexPath.row];
    NSString *title = [submission[@"title"] isKindOfClass:[NSString class]] ? submission[@"title"] : @"Untitled song";
    NSString *artist = [submission[@"artist_credit"] isKindOfClass:[NSString class]] ? submission[@"artist_credit"] : @"";
    NSString *songID = [submission[@"id"] isKindOfClass:[NSString class]] ? submission[@"id"] : @"";
    BOOL selected = songID.length && [songID isEqualToString:self.selectedSongID];

    UILabel *titleLabel = [UILabel new];
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    // The selected row is the one the preview button plays.
    titleLabel.textColor = selected ? [EZTheme goldColor] : [EZTheme primaryTextColor];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:titleLabel];

    UILabel *artistLabel = [UILabel new];
    artistLabel.text = artist;
    artistLabel.font = [UIFont systemFontOfSize:13];
    artistLabel.textColor = [EZTheme secondaryTextColor];
    artistLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:artistLabel];

    UIButton *approveButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [approveButton setTitle:@"Approve" forState:UIControlStateNormal];
    [approveButton setTitleColor:[UIColor systemGreenColor] forState:UIControlStateNormal];
    approveButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    approveButton.translatesAutoresizingMaskIntoConstraints = NO;
    [approveButton addTarget:self action:@selector(approveTapped:) forControlEvents:UIControlEventTouchUpInside];
    [cell.contentView addSubview:approveButton];

    UIButton *rejectButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [rejectButton setTitle:@"Reject" forState:UIControlStateNormal];
    [rejectButton setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
    rejectButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    rejectButton.translatesAutoresizingMaskIntoConstraints = NO;
    [rejectButton addTarget:self action:@selector(rejectTapped:) forControlEvents:UIControlEventTouchUpInside];
    [cell.contentView addSubview:rejectButton];
    if ([self.actionsInFlight containsObject:songID]) { approveButton.enabled = NO; rejectButton.enabled = NO; }

    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:12],
        [titleLabel.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [artistLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
        [artistLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [artistLabel.trailingAnchor constraintLessThanOrEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [approveButton.topAnchor constraintEqualToAnchor:artistLabel.bottomAnchor constant:4],
        [approveButton.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [rejectButton.topAnchor constraintEqualToAnchor:approveButton.topAnchor],
        [rejectButton.leadingAnchor constraintEqualToAnchor:approveButton.trailingAnchor constant:24],
    ]];
    return cell;
}

// A song row for the two list sections below the queue: title, artist
// with its play and like counts, and one action button — Remove on the
// playlist (behind a confirmation), Restore in Removed.
- (UITableViewCell *)songCellForSong:(NSDictionary *)song
                         buttonTitle:(NSString *)buttonTitle
                         buttonColor:(UIColor *)buttonColor
                              action:(SEL)action {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.backgroundColor = [UIColor clearColor];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    NSString *title = [song[@"title"] isKindOfClass:[NSString class]] ? song[@"title"] : @"Untitled song";
    NSString *artist = [song[@"artist_credit"] isKindOfClass:[NSString class]] ? song[@"artist_credit"] : @"";
    NSNumber *plays = [song[@"play_count"] isKindOfClass:[NSNumber class]] ? song[@"play_count"] : nil;
    NSNumber *likes = [song[@"like_count"] isKindOfClass:[NSNumber class]] ? song[@"like_count"] : nil;
    NSString *counts = (plays || likes)
        ? [NSString stringWithFormat:@"%@ plays · %@ likes", plays ?: @0, likes ?: @0] : @"";
    NSString *secondLine = counts.length
        ? (artist.length ? [NSString stringWithFormat:@"%@ · %@", artist, counts] : counts)
        : artist;

    UILabel *titleLabel = [UILabel new];
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    titleLabel.textColor = [EZTheme primaryTextColor];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:titleLabel];

    UILabel *detailLabel = [UILabel new];
    detailLabel.text = secondLine;
    detailLabel.font = [UIFont systemFontOfSize:13];
    detailLabel.textColor = [EZTheme secondaryTextColor];
    detailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:detailLabel];

    UIButton *actionButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [actionButton setTitle:buttonTitle forState:UIControlStateNormal];
    [actionButton setTitleColor:buttonColor forState:UIControlStateNormal];
    actionButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    actionButton.translatesAutoresizingMaskIntoConstraints = NO;
    [actionButton addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [cell.contentView addSubview:actionButton];
    id cellSongID = song[@"id"];
    if ([cellSongID isKindOfClass:[NSString class]] && [self.actionsInFlight containsObject:cellSongID]) actionButton.enabled = NO;

    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:12],
        [titleLabel.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [detailLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
        [detailLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [detailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [actionButton.topAnchor constraintEqualToAnchor:detailLabel.bottomAnchor constant:4],
        [actionButton.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
    ]];
    return cell;
}

// A live playlist row: cover thumbnail (or its absence, stated), the
// title and counts, the artwork state, and the row's actions — Remove,
// plus Publish art when a stored cover has no public copy yet. While
// the table is in reorder mode the buttons step aside for the drag
// handles.
- (UITableViewCell *)approvedCellForRow:(NSUInteger)row {
    NSDictionary *song = self.approvedSongs[row];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.backgroundColor = [UIColor clearColor];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    NSString *songID = [song[@"id"] isKindOfClass:[NSString class]] ? song[@"id"] : @"";
    NSString *title = [song[@"title"] isKindOfClass:[NSString class]] ? song[@"title"] : @"Untitled song";
    NSString *artist = [song[@"artist_credit"] isKindOfClass:[NSString class]] ? song[@"artist_credit"] : @"";
    NSNumber *plays = [song[@"play_count"] isKindOfClass:[NSNumber class]] ? song[@"play_count"] : nil;
    NSNumber *likes = [song[@"like_count"] isKindOfClass:[NSNumber class]] ? song[@"like_count"] : nil;
    NSString *counts = (plays || likes)
        ? [NSString stringWithFormat:@"%@ plays · %@ likes", plays ?: @0, likes ?: @0] : @"";
    NSString *secondLine = counts.length
        ? (artist.length ? [NSString stringWithFormat:@"%@ · %@", artist, counts] : counts)
        : artist;
    NSString *imageURL = [song[@"image_url"] isKindOfClass:[NSString class]] ? song[@"image_url"] : nil;
    BOOL hasCover = [song[@"has_cover"] isKindOfClass:[NSNumber class]] ? [song[@"has_cover"] boolValue] : NO;
    BOOL inFlight = songID.length && [self.actionsInFlight containsObject:songID];

    UIImageView *thumb = [[UIImageView alloc] init];
    thumb.translatesAutoresizingMaskIntoConstraints = NO;
    thumb.contentMode = UIViewContentModeScaleAspectFill;
    thumb.clipsToBounds = YES;
    thumb.layer.cornerRadius = 6;
    UIImage *cached = songID.length ? self.artCache[songID] : nil;
    if (cached) {
        thumb.image = cached;
        thumb.backgroundColor = [UIColor clearColor];
    } else {
        thumb.image = [UIImage systemImageNamed:imageURL.length ? @"photo" : @"photo.slash"];
        thumb.tintColor = [EZTheme secondaryTextColor];
        thumb.backgroundColor = [[EZTheme secondaryTextColor] colorWithAlphaComponent:0.12];
        if (imageURL.length) [self loadArtForSongID:songID urlString:imageURL];
    }
    [cell.contentView addSubview:thumb];

    UILabel *titleLabel = [UILabel new];
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    titleLabel.textColor = [EZTheme primaryTextColor];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:titleLabel];

    UILabel *detailLabel = [UILabel new];
    detailLabel.text = secondLine;
    detailLabel.font = [UIFont systemFontOfSize:13];
    detailLabel.textColor = [EZTheme secondaryTextColor];
    detailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:detailLabel];

    UILabel *artLabel = [UILabel new];
    artLabel.text = imageURL.length ? @"Art live"
                  : hasCover ? @"Art on file — not published"
                             : @"No art on file";
    artLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    artLabel.textColor = imageURL.length ? [UIColor systemGreenColor] : [UIColor systemOrangeColor];
    artLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:artLabel];

    [NSLayoutConstraint activateConstraints:@[
        [thumb.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
        [thumb.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:12],
        [thumb.widthAnchor constraintEqualToConstant:44],
        [thumb.heightAnchor constraintEqualToConstant:44],
        [titleLabel.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10],
        [titleLabel.leadingAnchor constraintEqualToAnchor:thumb.trailingAnchor constant:12],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [detailLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
        [detailLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [detailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [artLabel.topAnchor constraintEqualToAnchor:detailLabel.bottomAnchor constant:2],
        [artLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [artLabel.trailingAnchor constraintLessThanOrEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
    ]];

    if (!self.tableView.editing) {
        UIButton *removeButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [removeButton setTitle:@"Remove" forState:UIControlStateNormal];
        [removeButton setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
        removeButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        removeButton.translatesAutoresizingMaskIntoConstraints = NO;
        removeButton.enabled = !inFlight;
        [removeButton addTarget:self action:@selector(removeTapped:) forControlEvents:UIControlEventTouchUpInside];
        [cell.contentView addSubview:removeButton];
        [NSLayoutConstraint activateConstraints:@[
            [removeButton.topAnchor constraintEqualToAnchor:artLabel.bottomAnchor constant:6],
            [removeButton.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        ]];
        if (hasCover && !imageURL.length) {
            UIButton *publishButton = [UIButton buttonWithType:UIButtonTypeSystem];
            [publishButton setTitle:@"Publish art" forState:UIControlStateNormal];
            [publishButton setTitleColor:[EZTheme goldColor] forState:UIControlStateNormal];
            publishButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
            publishButton.translatesAutoresizingMaskIntoConstraints = NO;
            publishButton.enabled = !inFlight;
            [publishButton addTarget:self action:@selector(publishArtTapped:) forControlEvents:UIControlEventTouchUpInside];
            [cell.contentView addSubview:publishButton];
            [NSLayoutConstraint activateConstraints:@[
                [publishButton.topAnchor constraintEqualToAnchor:removeButton.topAnchor],
                [publishButton.leadingAnchor constraintEqualToAnchor:removeButton.trailingAnchor constant:24],
            ]];
        }
    }
    return cell;
}

// Fetches a live song's public cover once and caches it; the row
// reloads when it lands. Covers are small and the playlist is short,
// so a plain session fetch is all this needs.
- (void)loadArtForSongID:(NSString *)songID urlString:(NSString *)urlString {
    if (!songID.length || !urlString.length) return;
    if (self.artCache[songID] || [self.artFetchesInFlight containsObject:songID]) return;
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return;
    [self.artFetchesInFlight addObject:songID];
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithURL:url
                                 completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        UIImage *image = data ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf.artFetchesInFlight removeObject:songID];
            if (!image) return;
            strongSelf.artCache[songID] = image;
            for (NSUInteger i = 0; i < strongSelf.approvedSongs.count; i++) {
                id other = strongSelf.approvedSongs[i][@"id"];
                if ([other isKindOfClass:[NSString class]] && [other isEqualToString:songID]) {
                    [strongSelf.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:(NSInteger)i inSection:1]]
                                                withRowAnimation:UITableViewRowAnimationNone];
                    break;
                }
            }
        });
    }] resume];
}

- (void)publishArtTapped:(UIButton *)sender {
    sender.enabled = NO;
    [self publishArtForSongID:[self songIDForButton:sender]];
}

// Publishes the song's stored cover, under the same one-action-at-a-
// time lock as every other moderation action.
- (void)publishArtForSongID:(NSString *)songID {
    if (![self beginActionForSongID:songID]) return;
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] publishCommunityArtForSong:songID adminSecret:self.adminSecret
        completion:^(NSString *imageURL, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf endActionForSongID:songID];
        if (error) {
            [strongSelf.tableView reloadData];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Couldn't Publish Art"
                                                                             message:error.localizedDescription
                                                                      preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:alert animated:YES completion:nil];
            return;
        }
        NSMutableArray<NSDictionary *> *rows = [strongSelf.approvedSongs mutableCopy];
        for (NSUInteger i = 0; i < rows.count; i++) {
            id other = rows[i][@"id"];
            if ([other isKindOfClass:[NSString class]] && [other isEqualToString:songID]) {
                NSMutableDictionary *updated = [rows[i] mutableCopy];
                if (imageURL.length) updated[@"image_url"] = imageURL;
                rows[i] = updated;
                break;
            }
        }
        strongSelf.approvedSongs = rows;
        [strongSelf.tableView reloadData];
    }];
}

- (UITableViewCell *)removedCellForRow:(NSUInteger)row {
    return [self songCellForSong:self.removedSongs[row]
                     buttonTitle:@"Restore"
                     buttonColor:[UIColor systemGreenColor]
                          action:@selector(restoreTapped:)];
}

// Tapping a row selects that submission and starts its preview.
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section >= 3) {
        // Only a waiting clip previews from its row; live and removed
        // clips are already public or settled.
        if (indexPath.section == 3) [self playTTSPreviewAtRow:(NSUInteger)indexPath.row];
        return;
    }
    if (indexPath.section != 0) return;
    if (indexPath.row >= (NSInteger)self.submissions.count) return;
    NSDictionary *submission = self.submissions[(NSUInteger)indexPath.row];
    NSString *songID = [submission[@"id"] isKindOfClass:[NSString class]] ? submission[@"id"] : @"";
    if (!songID.length) return;
    self.selectedSongID = songID;
    [self.tableView reloadData];
    [self startPreviewForSubmission:submission];
    [self refreshPreviewBar];
}

#pragma mark - Swipe actions

// The same actions the row buttons carry, one swipe away. The song id
// is captured when the swipe begins, so a row shift mid-gesture can
// never redirect an action onto a different song. A full swipe never
// fires the first action — removing a song always takes the explicit
// tap, and its confirmation.
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.editing) return nil;
    if (indexPath.section >= 3) return [self ttsSwipeConfigurationForRowAtIndexPath:indexPath];
    NSArray<NSDictionary *> *rows = indexPath.section == 0 ? self.submissions
                                : indexPath.section == 1 ? self.approvedSongs
                                                         : self.removedSongs;
    if (indexPath.row >= (NSInteger)rows.count) return nil;
    NSDictionary *song = rows[(NSUInteger)indexPath.row];
    id rawID = song[@"id"];
    NSString *songID = [rawID isKindOfClass:[NSString class]] ? rawID : @"";
    if (!songID.length) return nil;
    NSMutableArray<UIContextualAction *> *actions = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    if (indexPath.section == 0) {
        UIContextualAction *approve = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
            title:@"Approve" handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
                [weakSelf moderateSongID:songID approve:YES];
                completion(YES);
            }];
        approve.backgroundColor = [UIColor systemGreenColor];
        UIContextualAction *reject = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
            title:@"Reject" handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
                [weakSelf moderateSongID:songID approve:NO];
                completion(YES);
            }];
        [actions addObject:reject];
        [actions addObject:approve];
    } else if (indexPath.section == 1) {
        UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
            title:@"Remove" handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
                [weakSelf confirmRemoveSongID:songID fromButton:nil];
                completion(YES);
            }];
        [actions addObject:remove];
        NSString *imageURL = [song[@"image_url"] isKindOfClass:[NSString class]] ? song[@"image_url"] : nil;
        BOOL hasCover = [song[@"has_cover"] isKindOfClass:[NSNumber class]] ? [song[@"has_cover"] boolValue] : NO;
        if (hasCover && !imageURL.length) {
            UIContextualAction *publish = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                title:@"Publish art" handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
                    [weakSelf publishArtForSongID:songID];
                    completion(YES);
                }];
            publish.backgroundColor = [EZTheme goldColor];
            [actions addObject:publish];
        }
    } else {
        UIContextualAction *restore = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
            title:@"Restore" handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
                [weakSelf restoreSongID:songID];
                completion(YES);
            }];
        restore.backgroundColor = [UIColor systemGreenColor];
        [actions addObject:restore];
    }
    UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:actions];
    config.performsFirstActionWithFullSwipe = NO;
    return config;
}

#pragma mark - Moderation

// Rows are resolved from the tapped button's cell at tap time, never
// from a stored row number — deleting a row shifts every row below it.
// The section picks which list the row belongs to.
- (NSString *)songIDForButton:(UIButton *)button {
    UIView *view = button.superview;
    while (view && ![view isKindOfClass:[UITableViewCell class]]) view = view.superview;
    NSIndexPath *indexPath = view ? [self.tableView indexPathForCell:(UITableViewCell *)view] : nil;
    if (!indexPath) return nil;
    NSArray<NSDictionary *> *rows = indexPath.section == 0 ? self.submissions
                                : indexPath.section == 1 ? self.approvedSongs
                                                         : self.removedSongs;
    if (indexPath.row >= (NSInteger)rows.count) return nil;
    id value = rows[(NSUInteger)indexPath.row][@"id"];
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

// One moderation action per song at a time: while a song's action is
// in flight, further taps for that song are ignored, so a burst of
// taps can never dispatch a second action — or land on a shifted row.
- (BOOL)beginActionForSongID:(NSString *)songID {
    if (!songID.length) return NO;
    if ([self.actionsInFlight containsObject:songID]) return NO;
    [self.actionsInFlight addObject:songID];
    return YES;
}

- (void)endActionForSongID:(NSString *)songID {
    if (songID.length) [self.actionsInFlight removeObject:songID];
}

- (void)approveTapped:(UIButton *)sender {
    sender.enabled = NO;
    [self moderateSongID:[self songIDForButton:sender] approve:YES];
}

- (void)rejectTapped:(UIButton *)sender {
    sender.enabled = NO;
    [self moderateSongID:[self songIDForButton:sender] approve:NO];
}

- (void)moderateSongID:(NSString *)songID approve:(BOOL)approve {
    if (![self beginActionForSongID:songID]) return;
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] moderateCommunitySong:songID approve:approve adminSecret:self.adminSecret
        completion:^(NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf endActionForSongID:songID];
        if (error) {
            [strongSelf.tableView reloadData];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:approve ? @"Couldn't Approve" : @"Couldn't Reject"
                                                                             message:error.localizedDescription
                                                                      preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:alert animated:YES completion:nil];
            return;
        }
        NSMutableArray<NSDictionary *> *remaining = [strongSelf.submissions mutableCopy];
        for (NSUInteger i = 0; i < remaining.count; i++) {
            NSString *otherID = [remaining[i][@"id"] isKindOfClass:[NSString class]] ? remaining[i][@"id"] : @"";
            if ([otherID isEqualToString:songID]) {
                [remaining removeObjectAtIndex:i];
                strongSelf.submissions = remaining;
                [strongSelf.tableView deleteRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:(NSInteger)i inSection:0]]
                                            withRowAnimation:UITableViewRowAnimationAutomatic];
                break;
            }
        }
        // If the decided song was the selected one, the selection moves
        // to whatever is first now (or clears with the queue).
        if ([strongSelf.selectedSongID isEqualToString:songID]) {
            id firstID = strongSelf.submissions.firstObject[@"id"];
            strongSelf.selectedSongID = [firstID isKindOfClass:[NSString class]] ? firstID : nil;
            [strongSelf refreshPreviewBar];
        }
        [strongSelf refreshEmptyLabel];
    }];
}

#pragma mark - Removal

- (void)removeTapped:(UIButton *)sender {
    NSString *songID = [self songIDForButton:sender];
    if (!songID.length) return;
    sender.enabled = NO;
    [self confirmRemoveSongID:songID fromButton:sender];
}

// The removal confirmation, shared by the row button and the swipe
// action. Cancelling re-enables the button that asked (a swipe passes
// no button).
- (void)confirmRemoveSongID:(NSString *)songID fromButton:(UIButton *)button {
    NSString *title = @"this song";
    for (NSDictionary *song in self.approvedSongs) {
        if ([song[@"id"] isEqualToString:songID]) {
            if ([song[@"title"] isKindOfClass:[NSString class]] && [song[@"title"] length]) title = song[@"title"];
            break;
        }
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Remove from playlist?"
        message:[NSString stringWithFormat:@"\"%@\" will come off the playlist. Nothing is deleted — its plays and likes are kept, and you can restore it from the Removed list.", title]
        preferredStyle:UIAlertControllerStyleAlert];
    __weak UIButton *weakButton = button;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) { weakButton.enabled = YES; }]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Remove" style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [weakSelf removeSongID:songID];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)removeSongID:(NSString *)songID {
    if (![self beginActionForSongID:songID]) return;
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] removeCommunitySong:songID adminSecret:self.adminSecret
        completion:^(NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf endActionForSongID:songID];
        if (error) {
            [strongSelf.tableView reloadData];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Couldn't Remove"
                                                                             message:error.localizedDescription
                                                                      preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:alert animated:YES completion:nil];
            return;
        }
        // The song moves to the Removed list, data and all.
        NSMutableArray<NSDictionary *> *live = [strongSelf.approvedSongs mutableCopy];
        NSMutableArray<NSDictionary *> *gone = [strongSelf.removedSongs mutableCopy];
        for (NSUInteger i = 0; i < live.count; i++) {
            NSString *otherID = [live[i][@"id"] isKindOfClass:[NSString class]] ? live[i][@"id"] : @"";
            if ([otherID isEqualToString:songID]) {
                [gone insertObject:live[i] atIndex:0];
                [live removeObjectAtIndex:i];
                break;
            }
        }
        strongSelf.approvedSongs = live;
        strongSelf.removedSongs = gone;
        [strongSelf.tableView reloadData];
        [strongSelf refreshEmptyLabel];
    }];
}

- (void)restoreTapped:(UIButton *)sender {
    sender.enabled = NO;
    [self restoreSongID:[self songIDForButton:sender]];
}

// Restoring is an approve: the server flips a removed song back to
// approved, and its public copy never left the bucket.
- (void)restoreSongID:(NSString *)songID {
    if (![self beginActionForSongID:songID]) return;
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] moderateCommunitySong:songID approve:YES adminSecret:self.adminSecret
        completion:^(NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf endActionForSongID:songID];
        if (error) {
            [strongSelf.tableView reloadData];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Couldn't Restore"
                                                                             message:error.localizedDescription
                                                                      preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:alert animated:YES completion:nil];
            return;
        }
        NSMutableArray<NSDictionary *> *live = [strongSelf.approvedSongs mutableCopy];
        NSMutableArray<NSDictionary *> *gone = [strongSelf.removedSongs mutableCopy];
        for (NSUInteger i = 0; i < gone.count; i++) {
            NSString *otherID = [gone[i][@"id"] isKindOfClass:[NSString class]] ? gone[i][@"id"] : @"";
            if ([otherID isEqualToString:songID]) {
                [live insertObject:gone[i] atIndex:0];
                [gone removeObjectAtIndex:i];
                break;
            }
        }
        strongSelf.approvedSongs = live;
        strongSelf.removedSongs = gone;
        [strongSelf.tableView reloadData];
        [strongSelf refreshEmptyLabel];
    }];
}

#pragma mark - Featured TTS clips

// The clip lists mirror the song lists one for one: sections 3, 4, 5
// are waiting, on playlist, and removed.
- (NSDictionary *)ttsClipAtSection:(NSInteger)section row:(NSUInteger)row {
    NSArray<NSDictionary *> *list = section == 3 ? self.ttsSubmissions
                                  : section == 4 ? self.ttsApprovedClips
                                                 : self.ttsRemovedClips;
    if (row >= list.count) return nil;
    return list[row];
}

- (NSString *)ttsDurationTextForMs:(NSInteger)ms {
    NSInteger s = MAX(0, ms / 1000);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(s / 60), (long)(s % 60)];
}

// Same button-to-row resolution as the song actions.
- (NSString *)clipIDForButton:(UIButton *)button {
    UIView *view = button.superview;
    while (view && ![view isKindOfClass:[UITableViewCell class]]) view = view.superview;
    NSIndexPath *indexPath = view ? [self.tableView indexPathForCell:(UITableViewCell *)view] : nil;
    if (!indexPath || indexPath.section < 3) return nil;
    NSDictionary *clip = [self ttsClipAtSection:indexPath.section row:(NSUInteger)indexPath.row];
    id value = clip[@"id"];
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

// A voice-clip row: title, the credit line (artist, voice, length),
// the spoken text in quotes when there is any, and the section's
// actions — Approve and Reject while waiting, Remove on the playlist,
// Restore in Removed.
- (UITableViewCell *)ttsCellForSection:(NSInteger)section row:(NSUInteger)row {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.backgroundColor = [UIColor clearColor];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    NSDictionary *clip = [self ttsClipAtSection:section row:row];
    NSString *title = [clip[@"title"] isKindOfClass:[NSString class]] ? clip[@"title"] : @"Untitled clip";
    NSString *artist = [clip[@"artist_credit"] isKindOfClass:[NSString class]] ? clip[@"artist_credit"] : @"";
    NSString *voice = [clip[@"voice_name"] isKindOfClass:[NSString class]] ? clip[@"voice_name"] : @"";
    NSString *text = [clip[@"text"] isKindOfClass:[NSString class]] ? clip[@"text"] : @"";
    NSInteger durationMs = [clip[@"duration_ms"] respondsToSelector:@selector(integerValue)] ? [clip[@"duration_ms"] integerValue] : 0;
    NSString *clipID = [clip[@"id"] isKindOfClass:[NSString class]] ? clip[@"id"] : @"";
    BOOL inFlight = clipID.length && [self.actionsInFlight containsObject:clipID];

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (artist.length) [parts addObject:artist];
    if (voice.length) [parts addObject:voice];
    [parts addObject:[self ttsDurationTextForMs:durationMs]];
    NSString *detail = [parts componentsJoinedByString:@" · "];
    if (text.length) detail = [NSString stringWithFormat:@"%@\n\u201C%@\u201D", detail, text];

    UILabel *titleLabel = [UILabel new];
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    titleLabel.textColor = [EZTheme primaryTextColor];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:titleLabel];

    UILabel *detailLabel = [UILabel new];
    detailLabel.text = detail;
    detailLabel.font = [UIFont systemFontOfSize:13];
    detailLabel.textColor = [EZTheme secondaryTextColor];
    detailLabel.numberOfLines = 2;
    detailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:detailLabel];

    UIButton *firstButton = [UIButton buttonWithType:UIButtonTypeSystem];
    firstButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    firstButton.translatesAutoresizingMaskIntoConstraints = NO;
    firstButton.enabled = !inFlight;
    [cell.contentView addSubview:firstButton];

    UIButton *secondButton = nil;
    if (section == 3) {
        [firstButton setTitle:@"Approve" forState:UIControlStateNormal];
        [firstButton setTitleColor:[UIColor systemGreenColor] forState:UIControlStateNormal];
        [firstButton addTarget:self action:@selector(ttsApproveTapped:) forControlEvents:UIControlEventTouchUpInside];
        secondButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [secondButton setTitle:@"Reject" forState:UIControlStateNormal];
        [secondButton setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
        secondButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        secondButton.translatesAutoresizingMaskIntoConstraints = NO;
        secondButton.enabled = !inFlight;
        [secondButton addTarget:self action:@selector(ttsRejectTapped:) forControlEvents:UIControlEventTouchUpInside];
        [cell.contentView addSubview:secondButton];
    } else if (section == 4) {
        [firstButton setTitle:@"Remove" forState:UIControlStateNormal];
        [firstButton setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
        [firstButton addTarget:self action:@selector(ttsRemoveTapped:) forControlEvents:UIControlEventTouchUpInside];
    } else {
        [firstButton setTitle:@"Restore" forState:UIControlStateNormal];
        [firstButton setTitleColor:[UIColor systemGreenColor] forState:UIControlStateNormal];
        [firstButton addTarget:self action:@selector(ttsRestoreTapped:) forControlEvents:UIControlEventTouchUpInside];
    }

    NSMutableArray<NSLayoutConstraint *> *constraints = [@[
        [titleLabel.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:12],
        [titleLabel.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [detailLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
        [detailLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [detailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [firstButton.topAnchor constraintEqualToAnchor:detailLabel.bottomAnchor constant:4],
        [firstButton.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
    ] mutableCopy];
    if (secondButton) {
        [constraints addObjectsFromArray:@[
            [secondButton.topAnchor constraintEqualToAnchor:firstButton.topAnchor],
            [secondButton.leadingAnchor constraintEqualToAnchor:firstButton.trailingAnchor constant:24],
        ]];
    }
    [NSLayoutConstraint activateConstraints:constraints];
    return cell;
}

// A waiting clip's preview streams from the signed URL the server
// mints for the queue; like the song previews it is not a play and
// nothing is counted.
- (void)playTTSPreviewAtRow:(NSUInteger)row {
    NSDictionary *clip = [self ttsClipAtSection:3 row:row];
    NSString *preview = [clip[@"preview_url"] isKindOfClass:[NSString class]] ? clip[@"preview_url"] : nil;
    NSString *clipID = [clip[@"id"] isKindOfClass:[NSString class]] ? clip[@"id"] : @"";
    if (!preview.length || !clipID.length) return;
    NSString *title = [clip[@"title"] isKindOfClass:[NSString class]] ? clip[@"title"] : @"Untitled clip";
    NSInteger durationMs = [clip[@"duration_ms"] respondsToSelector:@selector(integerValue)] ? [clip[@"duration_ms"] integerValue] : 0;
    [[EZMediaPlayerManager sharedManager] playItem:
        [EZMediaPlayerItem itemWithIdentifier:[@"ezttspreview:" stringByAppendingString:clipID]
                                        title:title
                                     subtitle:@"Featured TTS · review preview"
                                      fileURL:[NSURL URLWithString:preview]
                                 durationHint:durationMs / 1000.0]];
}

- (UISwipeActionsConfiguration *)ttsSwipeConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *clip = [self ttsClipAtSection:indexPath.section row:(NSUInteger)indexPath.row];
    NSString *clipID = [clip[@"id"] isKindOfClass:[NSString class]] ? clip[@"id"] : @"";
    if (!clipID.length) return nil;
    NSMutableArray<UIContextualAction *> *actions = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    if (indexPath.section == 3) {
        UIContextualAction *approve = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
            title:@"Approve" handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
                [weakSelf moderateClipID:clipID approve:YES];
                completion(YES);
            }];
        approve.backgroundColor = [UIColor systemGreenColor];
        UIContextualAction *reject = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
            title:@"Reject" handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
                [weakSelf moderateClipID:clipID approve:NO];
                completion(YES);
            }];
        [actions addObject:reject];
        [actions addObject:approve];
    } else if (indexPath.section == 4) {
        UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
            title:@"Remove" handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
                [weakSelf confirmRemoveClipID:clipID fromButton:nil];
                completion(YES);
            }];
        [actions addObject:remove];
    } else {
        UIContextualAction *restore = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
            title:@"Restore" handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
                [weakSelf moderateClipID:clipID approve:YES];
                completion(YES);
            }];
        restore.backgroundColor = [UIColor systemGreenColor];
        [actions addObject:restore];
    }
    UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:actions];
    config.performsFirstActionWithFullSwipe = NO;
    return config;
}

- (void)ttsApproveTapped:(UIButton *)sender {
    sender.enabled = NO;
    [self moderateClipID:[self clipIDForButton:sender] approve:YES];
}

- (void)ttsRejectTapped:(UIButton *)sender {
    sender.enabled = NO;
    [self moderateClipID:[self clipIDForButton:sender] approve:NO];
}

- (void)ttsRestoreTapped:(UIButton *)sender {
    sender.enabled = NO;
    [self moderateClipID:[self clipIDForButton:sender] approve:YES];
}

// Clip moderation resyncs the whole queue on success — the lists are
// small, and a fresh fetch can never show a clip in the wrong state.
- (void)moderateClipID:(NSString *)clipID approve:(BOOL)approve {
    if (![self beginActionForSongID:clipID]) return;
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] moderateCommunityTTS:clipID approve:approve adminSecret:self.adminSecret
        completion:^(NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf endActionForSongID:clipID];
        if (error) {
            [strongSelf.tableView reloadData];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:approve ? @"Couldn't Approve" : @"Couldn't Reject"
                                                                             message:error.localizedDescription
                                                                      preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:alert animated:YES completion:nil];
            return;
        }
        [strongSelf loadQueue];
    }];
}

- (void)ttsRemoveTapped:(UIButton *)sender {
    NSString *clipID = [self clipIDForButton:sender];
    if (!clipID.length) return;
    sender.enabled = NO;
    [self confirmRemoveClipID:clipID fromButton:sender];
}

- (void)confirmRemoveClipID:(NSString *)clipID fromButton:(UIButton *)button {
    NSString *title = @"this clip";
    for (NSDictionary *clip in self.ttsApprovedClips) {
        if ([clip[@"id"] isEqualToString:clipID]) {
            if ([clip[@"title"] isKindOfClass:[NSString class]] && [clip[@"title"] length]) title = clip[@"title"];
            break;
        }
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Remove from playlist?"
        message:[NSString stringWithFormat:@"\u201C%@\u201D will come off the Featured TTS playlist. Nothing is deleted — its plays and likes are kept, and you can restore it from the Removed list.", title]
        preferredStyle:UIAlertControllerStyleAlert];
    __weak UIButton *weakButton = button;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) { weakButton.enabled = YES; }]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Remove" style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [weakSelf removeClipID:clipID];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)removeClipID:(NSString *)clipID {
    if (![self beginActionForSongID:clipID]) return;
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] removeCommunityTTS:clipID adminSecret:self.adminSecret
        completion:^(NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf endActionForSongID:clipID];
        if (error) {
            [strongSelf.tableView reloadData];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Couldn't Remove"
                                                                             message:error.localizedDescription
                                                                      preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:alert animated:YES completion:nil];
            return;
        }
        [strongSelf loadQueue];
    }];
}

@end
