// EZCommunityQueueViewController.m
// EZCompleteUI
//
// Implementation of the Community Playlist curation queue. See the
// header. Rows are built in code (this is a small admin tool, like
// BRCommunityAdminViewController); approving or rejecting removes the
// row on success and explains itself on failure.

#import "EZCommunityQueueViewController.h"
#import "EZMusicService.h"
#import "EZMediaPlayerManager.h"
#import "EZTheme.h"

@interface EZCommunityQueueViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, copy) NSString *adminSecret;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) NSArray<NSDictionary *> *submissions;
@end

@implementation EZCommunityQueueViewController

- (instancetype)initWithAdminSecret:(NSString *)secret {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _adminSecret = [secret copy];
        _submissions = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Community Queue";
    self.view.backgroundColor = [EZTheme chatBackgroundColor];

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

    // Preview glyphs follow the shared player; the queue is a small
    // admin list, so a full reload per player update is cheap.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(playerDidUpdate)
                                                 name:EZMediaPlayerDidUpdateNotification
                                               object:nil];

    [NSLayoutConstraint activateConstraints:@[
        [self.tableView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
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
    if ([player.currentItem.identifier hasPrefix:@"community-preview:"]) [player stop];
}

- (void)playerDidUpdate {
    [self.tableView reloadData];
}

- (void)loadQueue {
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] fetchCommunityQueueWithAdminSecret:self.adminSecret
        completion:^(NSArray<NSDictionary *> *submissions, NSError *error) {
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
        strongSelf.emptyLabel.hidden = (strongSelf.submissions.count > 0);
        [strongSelf.tableView reloadData];
    }];
}

#pragma mark - Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.submissions.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.backgroundColor = [UIColor clearColor];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    NSDictionary *submission = self.submissions[(NSUInteger)indexPath.row];
    NSString *title = [submission[@"title"] isKindOfClass:[NSString class]] ? submission[@"title"] : @"Untitled song";
    NSString *artist = [submission[@"artist_credit"] isKindOfClass:[NSString class]] ? submission[@"artist_credit"] : @"";
    NSString *songID = [submission[@"id"] isKindOfClass:[NSString class]] ? submission[@"id"] : @"";

    // Preview: stream the pending song before deciding on it. The
    // identifier is kept apart from the live playlist's "community:"
    // items so a preview never surfaces as a published song anywhere.
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    NSString *previewID = [@"community-preview:" stringByAppendingString:songID];
    BOOL previewPlaying = [player isCurrentItemWithIdentifier:previewID] && player.state == EZMediaPlayerStatePlaying;
    UIButton *playButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [playButton setImage:[UIImage systemImageNamed:previewPlaying ? @"pause.circle.fill" : @"play.circle.fill"
                                  withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:30]]
                forState:UIControlStateNormal];
    playButton.tintColor = [EZTheme goldColor];
    playButton.accessibilityLabel = previewPlaying ? @"Pause preview" : @"Play preview";
    playButton.translatesAutoresizingMaskIntoConstraints = NO;
    [playButton addTarget:self action:@selector(playTapped:) forControlEvents:UIControlEventTouchUpInside];
    [cell.contentView addSubview:playButton];

    UILabel *titleLabel = [UILabel new];
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    titleLabel.textColor = [EZTheme primaryTextColor];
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

    [NSLayoutConstraint activateConstraints:@[
        [playButton.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:12],
        [playButton.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        [playButton.widthAnchor constraintEqualToConstant:44],
        [playButton.heightAnchor constraintEqualToConstant:44],
        [titleLabel.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:12],
        [titleLabel.leadingAnchor constraintEqualToAnchor:playButton.trailingAnchor constant:8],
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

#pragma mark - Moderation

// Rows are resolved from the tapped button's cell at tap time, never
// from a stored row number — deleting a row shifts every row below it.
- (NSString *)songIDForButton:(UIButton *)button {
    UIView *view = button.superview;
    while (view && ![view isKindOfClass:[UITableViewCell class]]) view = view.superview;
    NSIndexPath *indexPath = view ? [self.tableView indexPathForCell:(UITableViewCell *)view] : nil;
    if (!indexPath || indexPath.row >= (NSInteger)self.submissions.count) return nil;
    id value = self.submissions[(NSUInteger)indexPath.row][@"id"];
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

- (NSDictionary *)submissionForButton:(UIButton *)button {
    UIView *view = button.superview;
    while (view && ![view isKindOfClass:[UITableViewCell class]]) view = view.superview;
    NSIndexPath *indexPath = view ? [self.tableView indexPathForCell:(UITableViewCell *)view] : nil;
    if (!indexPath || indexPath.row >= (NSInteger)self.submissions.count) return nil;
    return self.submissions[(NSUInteger)indexPath.row];
}

// Streams the pending song from its signed preview URL. Previewing is
// not a play: nothing is counted, and the song stays private unless it
// is approved.
- (void)playTapped:(UIButton *)sender {
    NSDictionary *submission = [self submissionForButton:sender];
    NSString *songID = [submission[@"id"] isKindOfClass:[NSString class]] ? submission[@"id"] : @"";
    if (!songID.length) return;
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    NSString *previewID = [@"community-preview:" stringByAppendingString:songID];
    if ([player isCurrentItemWithIdentifier:previewID] && player.state != EZMediaPlayerStateFailed) {
        [player togglePlayPause];
        return;
    }
    NSString *previewURL = [submission[@"preview_url"] isKindOfClass:[NSString class]] ? submission[@"preview_url"] : @"";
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
    EZMediaPlayerItem *item = [EZMediaPlayerItem itemWithIdentifier:previewID
                                                              title:title
                                                           subtitle:artist
                                                            fileURL:[NSURL URLWithString:previewURL]
                                                       durationHint:duration];
    [player playItem:item];
    [player replaceUpNext:@[]];
}

- (void)approveTapped:(UIButton *)sender {
    [self moderateSongID:[self songIDForButton:sender] approve:YES];
}

- (void)rejectTapped:(UIButton *)sender {
    [self moderateSongID:[self songIDForButton:sender] approve:NO];
}

- (void)moderateSongID:(NSString *)songID approve:(BOOL)approve {
    if (!songID.length) return;
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] moderateCommunitySong:songID approve:approve adminSecret:self.adminSecret
        completion:^(NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (error) {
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
        strongSelf.emptyLabel.hidden = (strongSelf.submissions.count > 0);
    }];
}

@end
