// EZCommunityTTSViewController.m
// EZCompleteUI
//
// Purpose:
//   The Featured TTS playlist screen. See the header for the rules.
//   Playback rides the shared media player with remote-URL items,
//   exactly like the TTS library plays its local clips.

#import "EZCommunityTTSViewController.h"

#import "EZCommunityTTSQueueViewController.h"
#import "EZMediaPlayerManager.h"
#import "EZMusicCommentsViewController.h"
#import "EZMusicService.h"
#import "EZTheme.h"

static NSString * const kEZCommunityTTSItemPrefix = @"ezcommunitytts:";

@interface EZCommunityTTSViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *emptyStateLabel;
@property (nonatomic, copy) NSArray<NSDictionary *> *clips;
// Last playing-item identifier seen on a player tick; the tick reload below
// only rebuilds the table when this changes.
@property (nonatomic, copy) NSString *lastPlayingIdentifier;
@end

@implementation EZCommunityTTSViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZCommunityTTS.FeaturedTts", nil);
    self.view.backgroundColor = [EZTheme backgroundColor];
    self.clips = @[];

    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStylePlain];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.backgroundColor = [EZTheme backgroundColor];
    self.tableView.separatorColor = [EZTheme hairlineColor];
    self.tableView.rowHeight = 72;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    [self.view addSubview:self.tableView];

    UIRefreshControl *refreshControl = [[UIRefreshControl alloc] init];
    [refreshControl addTarget:self action:@selector(reloadClips) forControlEvents:UIControlEventValueChanged];
    self.tableView.refreshControl = refreshControl;

    self.emptyStateLabel = [[UILabel alloc] init];
    self.emptyStateLabel.text = NSLocalizedString(@"EZCommunityTTS.NoFeaturedClipsYetNshareOne", nil);
    self.emptyStateLabel.numberOfLines = 0;
    self.emptyStateLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyStateLabel.textColor = [EZTheme secondaryTextColor];
    self.emptyStateLabel.font = [UIFont systemFontOfSize:15];
    self.emptyStateLabel.hidden = YES;
    [self.view addSubview:self.emptyStateLabel];

    // The curation queue rides along for the admin, same as the songs:
    // the button exists only when this device holds the admin secret.
    NSString *secret = [[NSUserDefaults standardUserDefaults] stringForKey:@"EZAdminSecret"];
    if (secret.length) {
        self.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:NSLocalizedString(@"EZCommunityTTS.Queue", nil)
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(openQueue)];
    }

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(sharedPlayerDidUpdate:)
                                                 name:EZMediaPlayerDidUpdateNotification
                                               object:nil];
    [self reloadClips];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    CGFloat margin = 32;
    self.emptyStateLabel.frame = CGRectMake(margin, self.view.safeAreaInsets.top + 60,
                                            self.view.bounds.size.width - margin * 2, 90);
}

- (void)openQueue {
    NSString *secret = [[NSUserDefaults standardUserDefaults] stringForKey:@"EZAdminSecret"];
    if (!secret.length) return;
    EZCommunityTTSQueueViewController *queue = [[EZCommunityTTSQueueViewController alloc] initWithAdminSecret:secret];
    [self.navigationController pushViewController:queue animated:YES];
}

- (void)reloadClips {
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] fetchCommunityTTSWithCompletion:^(NSArray<NSDictionary *> *clips, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.tableView.refreshControl endRefreshing];
            if (error) {
                // A failed load is not an empty library: keep the old rows
                // and say so, instead of showing "No Featured clips yet"
                // with no way to retry.
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZCommunityTTS.CouldnTLoadFeaturedClips", nil)
                                                                                 message:error.localizedDescription
                                                                          preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:alert animated:YES completion:nil];
                return;
            }
            weakSelf.clips = clips ?: @[];
            weakSelf.emptyStateLabel.hidden = weakSelf.clips.count > 0;
            [weakSelf.tableView reloadData];
        });
    }];
}

- (void)sharedPlayerDidUpdate:(NSNotification *)note {
    // The player posts this four times a second while audio plays; rebuilding
    // the whole table on every tick recreates the Like / download buttons
    // mid-tap and drops the tap. Only the playing glyph changes on a tick,
    // so reload only when the playing item actually changed.
    NSString *playing = [EZMediaPlayerManager sharedManager].currentItem.identifier ?: @"";
    if ([playing isEqualToString:self.lastPlayingIdentifier ?: @""]) return;
    self.lastPlayingIdentifier = playing;
    [self.tableView reloadData];
}

- (NSString *)durationTextForMs:(NSInteger)ms {
    NSInteger s = MAX(0, ms / 1000);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(s / 60), (long)(s % 60)];
}

#pragma mark - UITableView

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.clips.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString * const reuseID = @"EZCommunityTTSCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuseID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuseID];
    }
    NSDictionary *clip = self.clips[(NSUInteger)indexPath.row];
    NSString *clipID = [clip[@"id"] isKindOfClass:[NSString class]] ? clip[@"id"] : @"";
    NSString *title = [clip[@"title"] isKindOfClass:[NSString class]] ? clip[@"title"] : NSLocalizedString(@"EZCommunityTTS.UntitledClip", nil);
    NSString *artist = [clip[@"artist_credit"] isKindOfClass:[NSString class]] ? clip[@"artist_credit"] : @"";
    NSString *voice = [clip[@"voice_name"] isKindOfClass:[NSString class]] ? clip[@"voice_name"] : @"";
    NSInteger durationMs = [clip[@"duration_ms"] respondsToSelector:@selector(integerValue)] ? [clip[@"duration_ms"] integerValue] : 0;
    NSInteger plays = [clip[@"play_count"] respondsToSelector:@selector(integerValue)] ? [clip[@"play_count"] integerValue] : 0;
    NSInteger likes = [clip[@"like_count"] respondsToSelector:@selector(integerValue)] ? [clip[@"like_count"] integerValue] : 0;
    BOOL liked = [clip[@"liked_by_me"] respondsToSelector:@selector(boolValue)] ? [clip[@"liked_by_me"] boolValue] : NO;

    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    BOOL isCurrent = [player.currentItem.identifier isEqualToString:[kEZCommunityTTSItemPrefix stringByAppendingString:clipID]];
    cell.textLabel.text = isCurrent ? [@"♪ " stringByAppendingString:title] : title;
    cell.textLabel.textColor = [EZTheme primaryTextColor];
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    cell.backgroundColor = [EZTheme backgroundColor];

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (artist.length) [parts addObject:artist];
    if (voice.length) [parts addObject:voice];
    [parts addObject:[self durationTextForMs:durationMs]];
    [parts addObject:[NSString stringWithFormat:@"%ld plays", (long)plays]];
    cell.detailTextLabel.text = [parts componentsJoinedByString:@" · "];
    cell.detailTextLabel.textColor = [EZTheme secondaryTextColor];

    // Like + comments buttons ride in the accessory view.
    UIView *accessory = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 108, 44)];
    UIButton *likeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    likeButton.frame = CGRectMake(0, 0, 58, 44);
    likeButton.tag = indexPath.row;
    [likeButton setTitle:[NSString stringWithFormat:@"%@ %ld", liked ? @"♥" : @"♡", (long)likes] forState:UIControlStateNormal];
    [likeButton setTitleColor:liked ? [UIColor systemPinkColor] : [EZTheme secondaryTextColor] forState:UIControlStateNormal];
    likeButton.titleLabel.font = [UIFont systemFontOfSize:15];
    [likeButton addTarget:self action:@selector(likeTapped:) forControlEvents:UIControlEventTouchUpInside];
    [accessory addSubview:likeButton];

    UIButton *commentsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    commentsButton.frame = CGRectMake(58, 0, 50, 44);
    commentsButton.tag = indexPath.row;
    [commentsButton setTitle:@"💬" forState:UIControlStateNormal];
    commentsButton.titleLabel.font = [UIFont systemFontOfSize:16];
    [commentsButton addTarget:self action:@selector(commentsTapped:) forControlEvents:UIControlEventTouchUpInside];
    [accessory addSubview:commentsButton];
    cell.accessoryView = accessory;

    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *clip = self.clips[(NSUInteger)indexPath.row];
    NSString *clipID = [clip[@"id"] isKindOfClass:[NSString class]] ? clip[@"id"] : @"";
    if (!clipID.length) return;

    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    if ([player.currentItem.identifier isEqualToString:[kEZCommunityTTSItemPrefix stringByAppendingString:clipID]]
        && player.state != EZMediaPlayerStateFailed) {
        [player togglePlayPause];
        return;
    }

    NSString *title = [clip[@"title"] isKindOfClass:[NSString class]] ? clip[@"title"] : NSLocalizedString(@"EZCommunityTTS.UntitledClip", nil);
    NSString *voice = [clip[@"voice_name"] isKindOfClass:[NSString class]] ? clip[@"voice_name"] : @"";
    NSInteger durationMs = [clip[@"duration_ms"] respondsToSelector:@selector(integerValue)] ? [clip[@"duration_ms"] integerValue] : 0;

    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] registerCommunityTTSPlay:clipID
                                                  completion:^(NSURL *streamURL, NSInteger playCount, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSURL *url = streamURL;
            if (!url) {
                NSString *fallback = [clip[@"stream_url"] isKindOfClass:[NSString class]] ? clip[@"stream_url"] : nil;
                url = fallback ? [NSURL URLWithString:fallback] : nil;
            }
            if (!url) {
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZCommunityTTS.CouldnTPlayClip", nil)
                                                                                 message:error.localizedDescription ?: NSLocalizedString(@"EZCommunityTTS.ThatClipCouldnTBeLoaded", nil)
                                                                          preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:alert animated:YES completion:nil];
                return;
            }
            NSString *subtitle = voice.length ? [NSString stringWithFormat:NSLocalizedString(@"EZCommunityTTS.TextToSpeech", nil), voice] : NSLocalizedString(@"EZCommunityTTS.TextToSpeech7F95", nil);
            [player playItem:[EZMediaPlayerItem itemWithIdentifier:[kEZCommunityTTSItemPrefix stringByAppendingString:clipID]
                                                              title:title
                                                           subtitle:subtitle
                                                            fileURL:url
                                                       durationHint:durationMs / 1000.0]];
            if (playCount > 0) {
                NSMutableArray<NSDictionary *> *updated = [weakSelf.clips mutableCopy];
                NSUInteger idx = [updated indexOfObject:clip];
                if (idx != NSNotFound) {
                    NSMutableDictionary *row = [clip mutableCopy];
                    row[@"play_count"] = @(playCount);
                    updated[idx] = row;
                    weakSelf.clips = updated;
                }
            }
            [weakSelf.tableView reloadData];
        });
    }];
}

- (void)likeTapped:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.clips.count) return;
    NSDictionary *clip = self.clips[(NSUInteger)sender.tag];
    NSString *clipID = [clip[@"id"] isKindOfClass:[NSString class]] ? clip[@"id"] : @"";
    if (!clipID.length) return;
    if ([clip[@"liked_by_me"] respondsToSelector:@selector(boolValue)] && [clip[@"liked_by_me"] boolValue]) return;
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] likeCommunityTTS:clipID completion:^(NSInteger likeCount, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) return;
            NSMutableArray<NSDictionary *> *updated = [weakSelf.clips mutableCopy];
            NSUInteger idx = [updated indexOfObject:clip];
            if (idx != NSNotFound) {
                NSMutableDictionary *row = [clip mutableCopy];
                row[@"like_count"] = @(likeCount);
                row[@"liked_by_me"] = @YES;
                updated[idx] = row;
                weakSelf.clips = updated;
            }
            [weakSelf.tableView reloadData];
        });
    }];
}

- (void)commentsTapped:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.clips.count) return;
    NSDictionary *clip = self.clips[(NSUInteger)sender.tag];
    NSString *clipID = [clip[@"id"] isKindOfClass:[NSString class]] ? clip[@"id"] : @"";
    if (!clipID.length) return;
    EZMusicCommentsViewController *comments = [[EZMusicCommentsViewController alloc] init];
    comments.songSource = @"community_tts";
    comments.songID = clipID;
    comments.trackTitle = [clip[@"title"] isKindOfClass:[NSString class]] ? clip[@"title"] : nil;
    [self.navigationController pushViewController:comments animated:YES];
}

@end
