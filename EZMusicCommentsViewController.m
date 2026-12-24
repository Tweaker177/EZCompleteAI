// EZMusicCommentsViewController.m
// EZCompleteUI
//
// The track comment thread: a simple list (display name, time,
// body) with a composer bar pinned above the keyboard. Comments
// load and post through EZMusicService's community actions; the
// server caps bodies at 500 characters and resolves display names.
// A signed-in user can delete their own comments (swipe a row).

#import "EZMusicCommentsViewController.h"
#import "helpers.h"
#import "EZMusicService.h"
#import "EZTheme.h"

#define EZMusicText(key, english) \
    NSLocalizedStringWithDefaultValue((key), nil, [NSBundle mainBundle], (english), nil)

static NSString *EZCommentsString(id value) {
    return [value isKindOfClass:NSString.class] ? (NSString *)value : @"";
}

#pragma mark - Cell

@interface EZMusicCommentCell : UITableViewCell
- (void)configureWithName:(NSString *)name time:(NSString *)time body:(NSString *)body;
@end

@implementation EZMusicCommentCell {
    UILabel *_nameLabel;
    UILabel *_timeLabel;
    UILabel *_bodyLabel;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];
    self.selectionStyle = UITableViewCellSelectionStyleNone;

    _nameLabel = [UILabel new];
    _nameLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    _nameLabel.textColor = [EZTheme secondaryTextColor];
    _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_nameLabel];

    _timeLabel = [UILabel new];
    _timeLabel.font = [UIFont systemFontOfSize:12];
    _timeLabel.textColor = [EZTheme secondaryTextColor];
    _timeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_timeLabel];

    _bodyLabel = [UILabel new];
    _bodyLabel.font = [UIFont systemFontOfSize:15];
    _bodyLabel.textColor = [EZTheme primaryTextColor];
    _bodyLabel.numberOfLines = 0;
    _bodyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_bodyLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_nameLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16],
        [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10],
        [_timeLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor constant:8],
        [_timeLabel.centerYAnchor constraintEqualToAnchor:_nameLabel.centerYAnchor],
        [_timeLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.contentView.trailingAnchor constant:-16],
        [_bodyLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
        [_bodyLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16],
        [_bodyLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:3],
        [_bodyLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10],
    ]];
    return self;
}

- (void)configureWithName:(NSString *)name time:(NSString *)time body:(NSString *)body {
    _nameLabel.text = name;
    _timeLabel.text = time;
    _bodyLabel.text = body;
}

@end

#pragma mark - View controller

@interface EZMusicCommentsViewController () <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UIView *composerBar;
@property (nonatomic, strong) UITextField *composerField;
@property (nonatomic, strong) UIButton *postButton;
@property (nonatomic, strong) NSLayoutConstraint *composerBottom;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *comments;
@property (nonatomic, assign) BOOL posting;
@end

@implementation EZMusicCommentsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [EZTheme backgroundColor];
    self.title = self.trackTitle.length ? self.trackTitle
        : EZMusicText(@"EZMusic.Comments.Title", @"Comments");
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(dismissTapped)];
    self.comments = [NSMutableArray array];
    [self buildUI];
    [self loadComments];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillChange:)
                                                 name:UIKeyboardWillShowNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillChange:)
                                                 name:UIKeyboardWillHideNotification object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)buildUI {
    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.backgroundColor = [UIColor clearColor];
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.tableView registerClass:EZMusicCommentCell.class forCellReuseIdentifier:@"comment"];
    [self.view addSubview:self.tableView];

    self.emptyLabel = [UILabel new];
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.emptyLabel.text = EZMusicText(@"EZMusic.Comments.Empty", @"No comments yet. Start the conversation.");
    self.emptyLabel.font = [UIFont systemFontOfSize:15];
    self.emptyLabel.textColor = [EZTheme secondaryTextColor];
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.hidden = YES;
    [self.view addSubview:self.emptyLabel];

    self.composerBar = [UIView new];
    self.composerBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.composerBar.backgroundColor = [EZTheme cardColor];
    [self.view addSubview:self.composerBar];

    self.composerField = [UITextField new];
    EZInstallKeyboardDoneBar(self.composerField);
    self.composerField.translatesAutoresizingMaskIntoConstraints = NO;
    self.composerField.placeholder = EZMusicText(@"EZMusic.Comments.Placeholder", @"Add a comment...");
    self.composerField.font = [UIFont systemFontOfSize:15];
    self.composerField.textColor = [EZTheme primaryTextColor];
    self.composerField.returnKeyType = UIReturnKeySend;
    self.composerField.delegate = self;
    [self.composerField addTarget:self action:@selector(composerChanged) forControlEvents:UIControlEventEditingChanged];
    [self.composerBar addSubview:self.composerField];

    self.postButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.postButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.postButton setTitle:EZMusicText(@"EZMusic.Comments.Post", @"Post") forState:UIControlStateNormal];
    self.postButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.postButton.enabled = NO;
    [self.postButton addTarget:self action:@selector(postTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.composerBar addSubview:self.postButton];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    self.composerBottom = [self.composerBar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor];
    [NSLayoutConstraint activateConstraints:@[
        [self.composerBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.composerBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        self.composerBottom,
        [self.composerField.leadingAnchor constraintEqualToAnchor:self.composerBar.leadingAnchor constant:16],
        [self.composerField.topAnchor constraintEqualToAnchor:self.composerBar.topAnchor constant:10],
        [self.composerField.bottomAnchor constraintEqualToAnchor:self.composerBar.bottomAnchor constant:-10],
        [self.postButton.leadingAnchor constraintEqualToAnchor:self.composerField.trailingAnchor constant:12],
        [self.postButton.trailingAnchor constraintEqualToAnchor:self.composerBar.trailingAnchor constant:-16],
        [self.postButton.centerYAnchor constraintEqualToAnchor:self.composerField.centerYAnchor],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.composerBar.topAnchor],
        [self.emptyLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.emptyLabel.centerYAnchor constraintEqualToAnchor:self.tableView.centerYAnchor],
        [self.emptyLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:32],
        [self.emptyLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-32],
    ]];
}

#pragma mark Loading and posting

- (void)loadComments {
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] fetchCommentsForSongSource:self.songSource
                                                        songID:self.songID
                                                    completion:^(NSArray<NSDictionary *> *comments, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (error) {
            strongSelf.emptyLabel.text = EZMusicText(@"EZMusic.Comments.LoadFailed", @"Couldn't load comments. Pull to try again later.");
            strongSelf.emptyLabel.hidden = NO;
            return;
        }
        [strongSelf.comments removeAllObjects];
        if (comments) [strongSelf.comments addObjectsFromArray:comments];
        strongSelf.emptyLabel.text = EZMusicText(@"EZMusic.Comments.Empty", @"No comments yet. Start the conversation.");
        strongSelf.emptyLabel.hidden = strongSelf.comments.count > 0;
        [strongSelf.tableView reloadData];
        [strongSelf scrollToBottomAnimated:NO];
    }];
}

- (void)composerChanged {
    NSString *text = [self.composerField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    self.postButton.enabled = text.length > 0 && !self.posting;
}

- (void)postTapped {
    NSString *text = [self.composerField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!text.length || self.posting) return;
    self.posting = YES;
    [self composerChanged];
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] postCommentForSongSource:self.songSource
                                                      songID:self.songID
                                                        body:text
                                                  completion:^(NSDictionary *comment, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.posting = NO;
        if (error || !comment) {
            [strongSelf composerChanged];
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:EZMusicText(@"EZMusic.Comments.PostFailedTitle", @"Couldn't Post")
                                 message:error.localizedDescription ?: EZMusicText(@"EZMusic.Comments.PostFailedMessage", @"Please try again.")
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:EZMusicText(@"EZMusic.Action.OK", @"OK") style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:alert animated:YES completion:nil];
            return;
        }
        strongSelf.composerField.text = @"";
        [strongSelf composerChanged];
        [strongSelf.comments addObject:comment];
        strongSelf.emptyLabel.hidden = YES;
        [strongSelf.tableView reloadData];
        [strongSelf scrollToBottomAnimated:YES];
    }];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self postTapped];
    return NO;
}

- (void)scrollToBottomAnimated:(BOOL)animated {
    if (!self.comments.count) return;
    NSIndexPath *last = [NSIndexPath indexPathForRow:(NSInteger)self.comments.count - 1 inSection:0];
    [self.tableView scrollToRowAtIndexPath:last atScrollPosition:UITableViewScrollPositionBottom animated:animated];
}

- (void)dismissTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)keyboardWillChange:(NSNotification *)note {
    BOOL show = [note.name isEqualToString:UIKeyboardWillShowNotification];
    CGRect frame = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGFloat overlap = show ? MAX(0, CGRectGetMaxY(self.view.bounds) - CGRectGetMinY([self.view convertRect:frame fromView:nil])) : 0;
    // The composer sits on the safe area; only the part of the
    // keyboard above the home-indicator inset needs offsetting.
    self.composerBottom.constant = -MAX(0, overlap - self.view.safeAreaInsets.bottom);
    [UIView animateWithDuration:0.25 animations:^{ [self.view layoutIfNeeded]; }];
}

#pragma mark Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.comments.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    EZMusicCommentCell *cell = [tableView dequeueReusableCellWithIdentifier:@"comment" forIndexPath:indexPath];
    NSDictionary *comment = self.comments[(NSUInteger)indexPath.row];
    [cell configureWithName:EZCommentsString(comment[@"display_name"])
                       time:[self timeLabelForISO:EZCommentsString(comment[@"created_at"])]
                       body:EZCommentsString(comment[@"body"])];
    return cell;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *comment = self.comments[(NSUInteger)indexPath.row];
    if (![comment[@"mine"] boolValue]) return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *delete = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:EZMusicText(@"EZMusic.Comments.Delete", @"Delete")
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^done)(BOOL)) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) { done(NO); return; }
        NSString *commentID = EZCommentsString(comment[@"id"]);
        [[EZMusicService sharedService] deleteComment:commentID completion:^(NSError *error) {
            if (!error) {
                [strongSelf.comments removeObject:comment];
                [strongSelf.tableView reloadData];
                strongSelf.emptyLabel.hidden = strongSelf.comments.count > 0;
            }
            done(!error);
        }];
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[delete]];
}

- (NSString *)timeLabelForISO:(NSString *)iso {
    if (!iso.length) return @"";
    static NSISO8601DateFormatter *parser = nil;
    static NSDateFormatter *day = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        parser = [NSISO8601DateFormatter new];
        parser.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
        day = [NSDateFormatter new];
        day.dateStyle = NSDateFormatterShortStyle;
    });
    NSDate *date = [parser dateFromString:iso];
    if (!date) {
        parser.formatOptions = NSISO8601DateFormatWithInternetDateTime;
        date = [parser dateFromString:iso];
        parser.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    }
    if (!date) return @"";
    NSTimeInterval age = -[date timeIntervalSinceNow];
    if (age < 60) return EZMusicText(@"EZMusic.Comments.Now", @"now");
    if (age < 3600) return [NSString stringWithFormat:EZMusicText(@"EZMusic.Comments.Minutes", @"%dm"), (int)(age / 60)];
    if (age < 86400) return [NSString stringWithFormat:EZMusicText(@"EZMusic.Comments.Hours", @"%dh"), (int)(age / 3600)];
    if (age < 7 * 86400) return [NSString stringWithFormat:EZMusicText(@"EZMusic.Comments.Days", @"%dd"), (int)(age / 86400)];
    return [day stringFromDate:date];
}

@end
