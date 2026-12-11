// EZCommunityTTSQueueViewController.m
// EZCompleteUI
//
// Purpose:
//   Admin curation for Featured TTS. See the header.

#import "EZCommunityTTSQueueViewController.h"

#import "EZMediaPlayerManager.h"
#import "EZMusicService.h"
#import "EZTheme.h"

@interface EZCommunityTTSQueueViewController ()
@property (nonatomic, copy) NSString *adminSecret;
@property (nonatomic, copy) NSArray<NSDictionary *> *submissions;
@property (nonatomic, copy) NSArray<NSDictionary *> *approvedClips;
@property (nonatomic, copy) NSArray<NSDictionary *> *removedClips;
@end

@implementation EZCommunityTTSQueueViewController

- (instancetype)initWithAdminSecret:(NSString *)secret {
    self = [super initWithStyle:UITableViewStylePlain];
    if (self) {
        _adminSecret = [secret copy];
        _submissions = @[];
        _approvedClips = @[];
        _removedClips = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZTTSQueue.FeaturedTtsQueue", nil);
    self.view.backgroundColor = [EZTheme backgroundColor];
    self.tableView.backgroundColor = [EZTheme backgroundColor];
    self.tableView.separatorColor = [EZTheme hairlineColor];
    self.tableView.rowHeight = 76;
    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(reloadLists) forControlEvents:UIControlEventValueChanged];
    [self reloadLists];
}

- (void)reloadLists {
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] fetchCommunityTTSAdminListsWithAdminSecret:self.adminSecret
                                                                    completion:^(NSArray<NSDictionary *> *submissions,
                                                                                 NSArray<NSDictionary *> *approved,
                                                                                 NSArray<NSDictionary *> *removed,
                                                                                 NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.refreshControl endRefreshing];
            if (error) {
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZTTSQueue.CouldnTLoadTheQueue", nil)
                                                                                 message:error.localizedDescription
                                                                          preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:alert animated:YES completion:nil];
                return;
            }
            weakSelf.submissions = submissions ?: @[];
            weakSelf.approvedClips = approved ?: @[];
            weakSelf.removedClips = removed ?: @[];
            [weakSelf.tableView reloadData];
        });
    }];
}

- (NSDictionary *)clipAtIndexPath:(NSIndexPath *)indexPath {
    NSArray<NSDictionary *> *list = indexPath.section == 0 ? self.submissions
                                  : indexPath.section == 1 ? self.approvedClips
                                                           : self.removedClips;
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)list.count) return nil;
    return list[(NSUInteger)indexPath.row];
}

- (NSString *)durationTextForMs:(NSInteger)ms {
    NSInteger s = MAX(0, ms / 1000);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(s / 60), (long)(s % 60)];
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return self.submissions.count ? @"Waiting for review" : nil;
    if (section == 1) return self.approvedClips.count ? @"On playlist" : nil;
    return self.removedClips.count ? @"Removed" : nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return (NSInteger)self.submissions.count;
    if (section == 1) return (NSInteger)self.approvedClips.count;
    return (NSInteger)self.removedClips.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString * const reuseID = @"EZCommunityTTSQueueCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuseID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuseID];
        cell.detailTextLabel.numberOfLines = 2;
    }
    NSDictionary *clip = [self clipAtIndexPath:indexPath];
    NSString *title = [clip[@"title"] isKindOfClass:[NSString class]] ? clip[@"title"] : @"Untitled clip";
    NSString *artist = [clip[@"artist_credit"] isKindOfClass:[NSString class]] ? clip[@"artist_credit"] : @"";
    NSString *voice = [clip[@"voice_name"] isKindOfClass:[NSString class]] ? clip[@"voice_name"] : @"";
    NSString *text = [clip[@"text"] isKindOfClass:[NSString class]] ? clip[@"text"] : @"";
    NSInteger durationMs = [clip[@"duration_ms"] respondsToSelector:@selector(integerValue)] ? [clip[@"duration_ms"] integerValue] : 0;

    cell.textLabel.text = title;
    cell.textLabel.textColor = [EZTheme primaryTextColor];
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    cell.backgroundColor = [EZTheme backgroundColor];

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (artist.length) [parts addObject:artist];
    if (voice.length) [parts addObject:voice];
    [parts addObject:[self durationTextForMs:durationMs]];
    NSString *line1 = [parts componentsJoinedByString:@" · "];
    cell.detailTextLabel.text = text.length ? [NSString stringWithFormat:@"%@\n“%@”", line1, text] : line1;
    cell.detailTextLabel.textColor = [EZTheme secondaryTextColor];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 0) return;
    NSDictionary *clip = [self clipAtIndexPath:indexPath];
    NSString *preview = [clip[@"preview_url"] isKindOfClass:[NSString class]] ? clip[@"preview_url"] : nil;
    NSString *clipID = [clip[@"id"] isKindOfClass:[NSString class]] ? clip[@"id"] : @"";
    if (!preview.length || !clipID.length) return;
    NSString *title = [clip[@"title"] isKindOfClass:[NSString class]] ? clip[@"title"] : @"Untitled clip";
    [[EZMediaPlayerManager sharedManager] playItem:
        [EZMediaPlayerItem itemWithIdentifier:[@"ezttspreview:" stringByAppendingString:clipID]
                                        title:title
                                     subtitle:NSLocalizedString(@"EZTTSQueue.FeaturedTtsReviewPreview", nil)
                                      fileURL:[NSURL URLWithString:preview]
                                 durationHint:0]];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
 trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *clip = [self clipAtIndexPath:indexPath];
    NSString *clipID = [clip[@"id"] isKindOfClass:[NSString class]] ? clip[@"id"] : @"";
    if (!clipID.length) return nil;
    __weak typeof(self) weakSelf = self;

    if (indexPath.section == 0) {
        UIContextualAction *approve = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                                title:@"Approve"
                                                                              handler:^(__unused UIContextualAction *action, __unused UIView *sourceView, void (^completion)(BOOL)) {
            [[EZMusicService sharedService] moderateCommunityTTS:clipID approve:YES adminSecret:weakSelf.adminSecret
                                                      completion:^(NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{ if (!error) [weakSelf reloadLists]; });
            }];
            completion(YES);
        }];
        approve.backgroundColor = [UIColor systemGreenColor];
        UIContextualAction *reject = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                               title:@"Reject"
                                                                             handler:^(__unused UIContextualAction *action, __unused UIView *sourceView, void (^completion)(BOOL)) {
            [[EZMusicService sharedService] moderateCommunityTTS:clipID approve:NO adminSecret:weakSelf.adminSecret
                                                      completion:^(NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{ if (!error) [weakSelf reloadLists]; });
            }];
            completion(YES);
        }];
        return [UISwipeActionsConfiguration configurationWithActions:@[reject, approve]];
    }

    if (indexPath.section == 1) {
        UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                               title:@"Remove"
                                                                             handler:^(__unused UIContextualAction *action, __unused UIView *sourceView, void (^completion)(BOOL)) {
            [[EZMusicService sharedService] removeCommunityTTS:clipID adminSecret:weakSelf.adminSecret
                                                    completion:^(NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{ if (!error) [weakSelf reloadLists]; });
            }];
            completion(YES);
        }];
        return [UISwipeActionsConfiguration configurationWithActions:@[remove]];
    }

    UIContextualAction *restore = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                            title:@"Restore"
                                                                          handler:^(__unused UIContextualAction *action, __unused UIView *sourceView, void (^completion)(BOOL)) {
        [[EZMusicService sharedService] moderateCommunityTTS:clipID approve:YES adminSecret:weakSelf.adminSecret
                                                  completion:^(NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (!error) [weakSelf reloadLists]; });
        }];
        completion(YES);
    }];
    restore.backgroundColor = [UIColor systemGreenColor];
    return [UISwipeActionsConfiguration configurationWithActions:@[restore]];
}

@end
