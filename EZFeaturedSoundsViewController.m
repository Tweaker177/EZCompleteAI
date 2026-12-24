//
//  EZFeaturedSoundsViewController.m
//  EZCompleteUI
//

#import "EZFeaturedSoundsViewController.h"
#import "EZFeaturedSoundsQueueViewController.h"
#import "EZMusicService.h"
#import "EZMediaPlayerManager.h"
#import "EZSoundLibraryManager.h"
#import "EZTheme.h"

static NSString * const kEZFeaturedSoundPlayerPrefix = @"ezfeaturedsound:";

@interface EZFeaturedSoundsViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *priceLabel;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, copy) NSArray<NSDictionary *> *sounds;
@property (nonatomic, assign) NSInteger priceCoins;
@property (nonatomic, assign) BOOL isSubscriber;
@property (nonatomic, strong) NSMutableSet<NSString *> *downloadingIDs;
// Last playing-item identifier seen on a player tick; the tick reload below
// only rebuilds the table when this changes.
@property (nonatomic, copy) NSString *lastPlayingIdentifier;
@end

@implementation EZFeaturedSoundsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZFeaturedSounds.FeaturedSounds", nil);
    self.view.backgroundColor = [EZTheme backgroundColor];
    self.sounds = @[];
    self.priceCoins = 10;
    self.downloadingIDs = [NSMutableSet set];

    // The download price is stated once here, not repeated as an
    // amount on every row's download button.
    self.priceLabel = [[UILabel alloc] init];
    self.priceLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.priceLabel.numberOfLines = 0;
    self.priceLabel.textColor = [EZTheme secondaryTextColor];
    self.priceLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    [self.view addSubview:self.priceLabel];
    // Hidden until the first successful load: priceCoins/isSubscriber
    // are only guesses before that, and a subscriber must never be
    // shown a per-download price (or a failed load leave the guess up).
    self.priceLabel.hidden = YES;

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.backgroundColor = [EZTheme backgroundColor];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 96;
    [self.view addSubview:self.tableView];

    UIRefreshControl *refreshControl = [[UIRefreshControl alloc] init];
    [refreshControl addTarget:self action:@selector(reloadSounds) forControlEvents:UIControlEventValueChanged];
    self.tableView.refreshControl = refreshControl;

    self.emptyLabel = [[UILabel alloc] init];
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.emptyLabel.text = NSLocalizedString(@"EZFeaturedSounds.NoFeaturedSoundsYetNsoundsAppear", nil);
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.textColor = [EZTheme secondaryTextColor];
    self.emptyLabel.font = [UIFont systemFontOfSize:15];
    self.emptyLabel.hidden = YES;
    [self.view addSubview:self.emptyLabel];

    [NSLayoutConstraint activateConstraints:@[
        [self.priceLabel.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [self.priceLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [self.priceLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [self.tableView.topAnchor constraintEqualToAnchor:self.priceLabel.bottomAnchor constant:8],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.emptyLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.emptyLabel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [self.emptyLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:32],
        [self.emptyLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-32],
    ]];

    NSString *secret = [[NSUserDefaults standardUserDefaults] stringForKey:@"EZAdminSecret"];
    if (secret.length) {
        self.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:NSLocalizedString(@"EZFeaturedSounds.Queue", nil)
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(openQueue)];
    }

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(playerDidUpdate)
                                                 name:EZMediaPlayerDidUpdateNotification
                                               object:nil];
    [self reloadSounds];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)updatePriceLabel {
    self.priceLabel.text = self.isSubscriber
        ? NSLocalizedString(@"EZFeaturedSounds.DownloadsFreeSubscriber", nil)
        : [NSString stringWithFormat:NSLocalizedString(@"EZFeaturedSounds.DownloadPriceEach", nil),
                                     (long)self.priceCoins];
}

- (void)openQueue {
    NSString *secret = [[NSUserDefaults standardUserDefaults] stringForKey:@"EZAdminSecret"];
    if (!secret.length) return;
    EZFeaturedSoundsQueueViewController *queue =
        [[EZFeaturedSoundsQueueViewController alloc] initWithAdminSecret:secret];
    [self.navigationController pushViewController:queue animated:YES];
}

- (void)playerDidUpdate {
    // The player posts this four times a second while audio plays; rebuilding
    // the whole table on every tick recreates the Download button mid-tap
    // and drops the tap. Only the playing state changes on a tick, so reload
    // only when the playing item actually changed.
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    NSString *playing = @"";
    if (player.state == EZMediaPlayerStatePlaying) playing = player.currentItem.identifier ?: @"";
    if ([playing isEqualToString:self.lastPlayingIdentifier ?: @""]) return;
    self.lastPlayingIdentifier = playing;
    [self.tableView reloadData];
}

- (void)reloadSounds {
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] fetchFeaturedSoundsWithCompletion:^(NSArray<NSDictionary *> *sounds,
                                                                          NSInteger priceCoins,
                                                                          BOOL subscriber,
                                                                          NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.tableView.refreshControl endRefreshing];
            if (error) {
                // A failed load is not an empty library: keep the old rows
                // and say so, instead of showing "No featured sounds yet"
                // with no way to retry.
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZFeaturedSounds.CouldnTLoadFeaturedSounds", nil)
                                                                                 message:error.localizedDescription
                                                                          preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:alert animated:YES completion:nil];
                return;
            }
            weakSelf.sounds = sounds ?: @[];
            weakSelf.priceCoins = priceCoins;
            weakSelf.isSubscriber = subscriber;
            [weakSelf updatePriceLabel];
            weakSelf.priceLabel.hidden = NO;
            weakSelf.emptyLabel.hidden = weakSelf.sounds.count > 0;
            [weakSelf.tableView reloadData];
        });
    }];
}

#pragma mark - Helpers

- (NSString *)string:(id)value {
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

- (NSString *)durationLabel:(NSDictionary *)sound {
    id raw = sound[@"duration_ms"];
    if (![raw respondsToSelector:@selector(doubleValue)]) return @"";
    NSInteger seconds = (NSInteger)llround([raw doubleValue] / 1000.0);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(seconds / 60), (long)(seconds % 60)];
}

- (BOOL)isPlayingSound:(NSDictionary *)sound {
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    NSString *wanted = [kEZFeaturedSoundPlayerPrefix stringByAppendingString:[self string:sound[@"id"]]];
    return [player.currentItem.identifier isEqualToString:wanted] &&
           player.state == EZMediaPlayerStatePlaying;
}

#pragma mark - Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.sounds.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString * const reuseID = @"EZFeaturedSoundCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuseID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuseID];
        cell.backgroundColor = [EZTheme cardColor];
        cell.textLabel.numberOfLines = 0;
        cell.detailTextLabel.numberOfLines = 0;
    }
    NSDictionary *sound = self.sounds[indexPath.row];
    cell.textLabel.text = [self string:sound[@"title"]];
    cell.textLabel.textColor = [EZTheme primaryTextColor];
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];

    NSMutableArray<NSString *> *bits = [NSMutableArray array];
    NSString *artist = [self string:sound[@"artist_credit"]];
    if (artist.length) [bits addObject:artist];
    NSString *duration = [self durationLabel:sound];
    if (duration.length) [bits addObject:duration];
    id previews = sound[@"preview_count"];
    if ([previews respondsToSelector:@selector(integerValue)])
        [bits addObject:[NSString stringWithFormat:@"%ld previews", (long)[previews integerValue]]];
    id downloads = sound[@"download_count"];
    if ([downloads respondsToSelector:@selector(integerValue)])
        [bits addObject:[NSString stringWithFormat:@"%ld downloads", (long)[downloads integerValue]]];
    NSString *prompt = [self string:sound[@"prompt"]];
    if (prompt.length) [bits addObject:[NSString stringWithFormat:@"“%@”", prompt]];
    cell.detailTextLabel.text = [bits componentsJoinedByString:@" · "];
    cell.detailTextLabel.textColor = [EZTheme secondaryTextColor];

    NSString *soundID = [self string:sound[@"id"]];
    BOOL owned = [sound[@"owned_by_me"] respondsToSelector:@selector(boolValue)] && [sound[@"owned_by_me"] boolValue];
    UIButton *download = [UIButton buttonWithType:UIButtonTypeSystem];
    NSString *label;
    if ([self.downloadingIDs containsObject:soundID]) label = @"Saving…";
    else if (owned) label = @"↓ Owned";
    else if (self.isSubscriber) label = @"↓ Free";
    else label = [@"↓ " stringByAppendingString:NSLocalizedString(@".Download", nil)];
    [download setTitle:label forState:UIControlStateNormal];
    [download setTitleColor:[EZTheme goldColor] forState:UIControlStateNormal];
    download.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    download.tag = indexPath.row;
    [download sizeToFit];
    CGRect frame = download.frame;
    frame.size.width += 16;
    frame.size.height = 36;
    download.frame = frame;
    [download addTarget:self action:@selector(downloadTapped:) forControlEvents:UIControlEventTouchUpInside];
    cell.accessoryView = download;

    cell.imageView.image = [UIImage systemImageNamed:[self isPlayingSound:sound] ? @"pause.circle.fill" : @"play.circle.fill"];
    cell.imageView.tintColor = [EZTheme goldColor];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *sound = self.sounds[indexPath.row];
    NSString *soundID = [self string:sound[@"id"]];
    if (!soundID.length) return;
    EZMediaPlayerManager *player = [EZMediaPlayerManager sharedManager];
    NSString *identifier = [kEZFeaturedSoundPlayerPrefix stringByAppendingString:soundID];
    if ([player.currentItem.identifier isEqualToString:identifier]) {
        [player togglePlayPause];
        return;
    }
    NSString *urlString = [self string:sound[@"preview_url"]];
    NSURL *url = urlString.length ? [NSURL URLWithString:urlString] : nil;
    if (!url) return;
    id rawDuration = sound[@"duration_ms"];
    NSTimeInterval hint = [rawDuration respondsToSelector:@selector(doubleValue)] ? [rawDuration doubleValue] / 1000.0 : 0;
    EZMediaPlayerItem *item = [EZMediaPlayerItem itemWithIdentifier:identifier
                                                              title:[self string:sound[@"title"]]
                                                           subtitle:[self string:sound[@"artist_credit"]]
                                                            fileURL:url
                                                       durationHint:hint];
    [player playItem:item];
    [[EZMusicService sharedService] registerFeaturedSoundPreview:soundID completion:^(__unused NSInteger previewCount, __unused NSError *error) {}];
}

#pragma mark - Download

- (void)downloadTapped:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.sounds.count) return;
    NSDictionary *sound = self.sounds[sender.tag];
    NSString *soundID = [self string:sound[@"id"]];
    if (!soundID.length || [self.downloadingIDs containsObject:soundID]) return;
    [self.downloadingIDs addObject:soundID];
    [self.tableView reloadData];

    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] downloadFeaturedSound:soundID
                                               completion:^(NSURL *downloadURL, NSInteger chargedCoins, NSInteger balance, NSError *error) {
        if (error || !downloadURL) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf.downloadingIDs removeObject:soundID];
                [weakSelf.tableView reloadData];
                [weakSelf showMessage:(error.localizedDescription ?: NSLocalizedString(@"EZFeaturedSounds.ThatDownloadDidnTGoThrough", nil))
                                title:@"Couldn't download"];
            });
            return;
        }
        NSURLSessionDownloadTask *task = [[NSURLSession sharedSession] downloadTaskWithURL:downloadURL
            completionHandler:^(NSURL *location, __unused NSURLResponse *response, NSError *dlError) {
            if (dlError || !location) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf.downloadingIDs removeObject:soundID];
                    [weakSelf.tableView reloadData];
                    [weakSelf showMessage:NSLocalizedString(@"EZFeaturedSounds.TheFileDidnTArriveIf", nil)
                                    title:@"Download failed"];
                });
                return;
            }
            NSData *data = [NSData dataWithContentsOfURL:location];
            NSString *ext = downloadURL.pathExtension.lowercaseString;
            if (!ext.length || ext.length > 5) ext = @"mp3";
            NSString *title = [weakSelf string:sound[@"title"]];
            [[EZSoundLibraryManager sharedManager] saveAudioData:data
                                                          prompt:[weakSelf string:sound[@"prompt"]]
                                                        provider:@"featured"
                                                           model:nil
                                                       extension:ext
                                                        metadata:@{@"title": title.length ? title : @"Featured sound",
                                                                   @"featured_sound_id": soundID}
                                                      completion:^(__unused EZSoundManifestEntry *entry, NSError *saveError) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf.downloadingIDs removeObject:soundID];
                    if (saveError) {
                        [weakSelf showMessage:NSLocalizedString(@"EZFeaturedSounds.TheFileDownloadedButCouldnT", nil)
                                        title:@"Save failed"];
                    } else {
                        NSString *message = chargedCoins > 0
                            ? [NSString stringWithFormat:@"Saved to your Sounds library. %ld coins charged — new balance %ld.", (long)chargedCoins, (long)balance]
                            : @"Saved to your Sounds library.";
                        [weakSelf showMessage:message title:NSLocalizedString(@"EZFeaturedSounds.Downloaded", nil)];
                    }
                    [weakSelf reloadSounds];
                });
            }];
        }];
        [task resume];
    }];
}

- (void)showMessage:(NSString *)message title:(NSString *)title {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
