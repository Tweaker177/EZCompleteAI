//
//  EZFeaturedSoundsQueueViewController.m
//  EZCompleteUI
//

#import "EZFeaturedSoundsQueueViewController.h"
#import "EZMusicService.h"
#import "EZMediaPlayerManager.h"
#import "EZTheme.h"

static NSString * const kEZSoundPreviewPlayerPrefix = @"ezsoundpreview:";

@interface EZFeaturedSoundsQueueViewController ()
@property (nonatomic, copy) NSString *adminSecret;
@property (nonatomic, copy) NSArray<NSDictionary *> *submissions;
@property (nonatomic, copy) NSArray<NSDictionary *> *approved;
@property (nonatomic, copy) NSArray<NSDictionary *> *removed;
@end

@implementation EZFeaturedSoundsQueueViewController

- (instancetype)initWithAdminSecret:(NSString *)secret {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _adminSecret = [secret copy];
        _submissions = @[];
        _approved = @[];
        _removed = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZSoundsQueue.FeaturedSoundsQueue", nil);
    self.tableView.backgroundColor = [EZTheme backgroundColor];
    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(reloadLists) forControlEvents:UIControlEventValueChanged];
    [self reloadLists];
}

- (void)reloadLists {
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] fetchFeaturedSoundAdminListsWithAdminSecret:self.adminSecret
        completion:^(NSArray<NSDictionary *> *submissions, NSArray<NSDictionary *> *approved, NSArray<NSDictionary *> *removed, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.refreshControl endRefreshing];
            if (!error) {
                weakSelf.submissions = submissions ?: @[];
                weakSelf.approved = approved ?: @[];
                weakSelf.removed = removed ?: @[];
            }
            [weakSelf.tableView reloadData];
        });
    }];
}

- (NSArray<NSDictionary *> *)rowsForSection:(NSInteger)section {
    if (section == 0) return self.submissions;
    if (section == 1) return self.approved;
    return self.removed;
}

- (NSString *)string:(id)value {
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)[self rowsForSection:section].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"Waiting for review";
    if (section == 1) return @"In the library";
    return @"Removed";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString * const reuseID = @"EZFeaturedSoundQueueCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuseID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuseID];
        cell.backgroundColor = [EZTheme cardColor];
        cell.textLabel.numberOfLines = 0;
        cell.detailTextLabel.numberOfLines = 0;
    }
    NSDictionary *sound = [self rowsForSection:indexPath.section][indexPath.row];
    cell.textLabel.text = [self string:sound[@"title"]];
    cell.textLabel.textColor = [EZTheme primaryTextColor];
    NSMutableArray<NSString *> *bits = [NSMutableArray array];
    NSString *artist = [self string:sound[@"artist_credit"]];
    if (artist.length) [bits addObject:artist];
    NSString *prompt = [self string:sound[@"prompt"]];
    if (prompt.length) [bits addObject:prompt];
    cell.detailTextLabel.text = [bits componentsJoinedByString:@" · "];
    cell.detailTextLabel.textColor = [EZTheme secondaryTextColor];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 0) return;
    NSDictionary *sound = self.submissions[indexPath.row];
    NSString *urlString = [self string:sound[@"preview_url"]];
    NSURL *url = urlString.length ? [NSURL URLWithString:urlString] : nil;
    if (!url) return;
    EZMediaPlayerItem *item = [EZMediaPlayerItem itemWithIdentifier:[kEZSoundPreviewPlayerPrefix stringByAppendingString:[self string:sound[@"id"]]]
                                                              title:[self string:sound[@"title"]]
                                                           subtitle:NSLocalizedString(@"EZSoundsQueue.ReviewPreview", nil)
                                                            fileURL:url
                                                       durationHint:0];
    [[EZMediaPlayerManager sharedManager] playItem:item];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
 trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *sound = [self rowsForSection:indexPath.section][indexPath.row];
    NSString *soundID = [self string:sound[@"id"]];
    if (!soundID.length) return nil;
    __weak typeof(self) weakSelf = self;
    NSMutableArray<UIContextualAction *> *actions = [NSMutableArray array];
    if (indexPath.section == 0) {
        UIContextualAction *approve = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
            title:@"Approve" handler:^(__unused UIContextualAction *action, __unused UIView *sourceView, void (^completion)(BOOL)) {
                [[EZMusicService sharedService] moderateFeaturedSound:soundID approve:YES adminSecret:weakSelf.adminSecret
                    completion:^(NSError *error) { if (!error) [weakSelf reloadLists]; }];
                completion(YES);
            }];
        approve.backgroundColor = [UIColor systemGreenColor];
        UIContextualAction *reject = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
            title:@"Reject" handler:^(__unused UIContextualAction *action, __unused UIView *sourceView, void (^completion)(BOOL)) {
                [[EZMusicService sharedService] moderateFeaturedSound:soundID approve:NO adminSecret:weakSelf.adminSecret
                    completion:^(NSError *error) { if (!error) [weakSelf reloadLists]; }];
                completion(YES);
            }];
        [actions addObjectsFromArray:@[approve, reject]];
    } else if (indexPath.section == 1) {
        UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
            title:@"Remove" handler:^(__unused UIContextualAction *action, __unused UIView *sourceView, void (^completion)(BOOL)) {
                [[EZMusicService sharedService] removeFeaturedSound:soundID adminSecret:weakSelf.adminSecret
                    completion:^(NSError *error) { if (!error) [weakSelf reloadLists]; }];
                completion(YES);
            }];
        [actions addObject:remove];
    } else {
        UIContextualAction *restore = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
            title:@"Restore" handler:^(__unused UIContextualAction *action, __unused UIView *sourceView, void (^completion)(BOOL)) {
                [[EZMusicService sharedService] moderateFeaturedSound:soundID approve:YES adminSecret:weakSelf.adminSecret
                    completion:^(NSError *error) { if (!error) [weakSelf reloadLists]; }];
                completion(YES);
            }];
        restore.backgroundColor = [UIColor systemGreenColor];
        [actions addObject:restore];
    }
    return [UISwipeActionsConfiguration configurationWithActions:actions];
}

@end
