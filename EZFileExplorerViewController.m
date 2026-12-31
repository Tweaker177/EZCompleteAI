// EZFileExplorerViewController.m
// EZCompleteUI
//
// Conventions matched to the rest of the app:
//   - Programmatic Auto Layout, no storyboards.
//   - NSLocalizedString with dotted keys (EZFileExplorer.*), present in
//     every Localizable.strings.
//   - Private helpers prefixed ez_ (cf. EZInsuranceFilePreviewViewController).
//   - Delete never deletes: files move to Documents/.ez-trash, and
//     permanent erase lives only in the Trash folder, confirmed.

#import "EZFileExplorerViewController.h"
#import "EZFileItem.h"
#import "EZFileInfoViewController.h"
#import "EZInsuranceFilePreviewViewController.h"
#import "EZTextFileEditorViewController.h"
#import "EZArchiveService.h"

#import <QuickLook/QuickLook.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "EZTheme.h"
#import "helpers.h"
#import "EZEntitlementManager.h"
#import "EZCoinStoreViewController.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, EZFileExplorerMode) {
    EZFileExplorerModeHome = 0,
    EZFileExplorerModeFolder,
};

typedef NS_ENUM(NSInteger, EZFileExplorerSortMode) {
    EZFileExplorerSortByName = 0,
    EZFileExplorerSortByDate,
    EZFileExplorerSortBySize,
};

static NSString * const kEZFileExplorerSortDefaultsKey = @"EZFileExplorerSortMode";
static NSString * const kEZTrashFolderName = @".ez-trash";
static NSString * const kEZAppGroupIdentifier = @"group.com.i0stweak3r.ezcompleteui";

@interface EZFileExplorerViewController ()
    <UITableViewDataSource, UITableViewDelegate,
     UISearchResultsUpdating, QLPreviewControllerDataSource,
     UIDocumentPickerDelegate>

@property (nonatomic, assign) EZFileExplorerMode mode;
@property (nonatomic, strong, nullable) NSURL *rootURL; // folder mode only
@property (nonatomic, assign) BOOL readOnly;
@property (nonatomic, assign) BOOL isTrashFolder;

@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UIRefreshControl *refreshControl;

@property (nonatomic, copy) NSArray<EZFileItem *> *allItems;   // folder mode: unfiltered scan
@property (nonatomic, copy) NSArray<EZFileItem *> *items;      // folder mode: filtered + sorted
@property (nonatomic, copy) NSArray<EZFileItem *> *appRoots;   // home mode
@property (nonatomic, copy) NSArray<EZFileItem *> *dubbingRoots; // home mode
@property (nonatomic, copy) NSArray<EZFileItem *> *deviceRoots; // home mode, probed
@property (nonatomic, copy, nullable) NSError *scanError;
@property (nonatomic, assign) NSUInteger scanGeneration;
@property (nonatomic, assign) EZFileExplorerSortMode sortMode;
@property (nonatomic, strong, nullable) NSURL *previewURL;
@property (nonatomic, strong, nullable) UIBarButtonItem *addButtonItem;
@property (nonatomic, strong, nullable) UIBarButtonItem *pasteButtonItem;
@property (nonatomic, strong, nullable) UIBarButtonItem *selectButtonItem;
@property (nonatomic, strong, nullable) UIBarButtonItem *createZipItem;
@property (nonatomic, strong, nullable) UIBarButtonItem *extractItem;
@property (nonatomic, strong, nullable) UIBarButtonItem *duplicateSelectionItem;
@property (nonatomic, strong, nullable) UIBarButtonItem *clipboardSelectionItem;
@property (nonatomic, strong, nullable) UIBarButtonItem *moveSelectionItem;
@property (nonatomic, strong, nullable) UIBarButtonItem *shareSelectionItem;
@property (nonatomic, strong, nullable) UIBarButtonItem *trashSelectionItem;
@property (nonatomic, strong, nullable) UIBarButtonItem *restoreSelectionItem;
@property (nonatomic, strong, nullable) UIBarButtonItem *deleteSelectionItem;
@property (nonatomic, strong, nullable) UIBarButtonItem *selectionCountItem;
@property (nonatomic, strong, nullable) UILabel *selectionCountLabel;
@property (nonatomic, strong, nullable) UIView *progressOverlay;
@property (nonatomic, strong, nullable) UIProgressView *progressBar;
@property (nonatomic, strong, nullable) UILabel *progressTitleLabel;
@property (nonatomic, strong, nullable) UILabel *progressEntryLabel;
@property (nonatomic, strong, nullable) UIButton *progressCancelButton;

@end


#pragma mark - Copy clipboard

/// URLs copied in the explorer, waiting to be pasted. Class-level so
/// the clipboard survives navigation between folders (each folder is
/// its own view controller); it is not persisted across app launches.
static NSArray<NSURL *> *EZFileExplorerClipboardURLs = nil;

/// YES while a duplicate/paste/move batch is running on the background
/// queue. Class-level (like the clipboard) so navigating to another
/// folder mid-operation cannot start a second, racing batch; only
/// ever touched on the main thread, where operations begin and end.
static BOOL EZFileExplorerFileOperationInFlight = NO;
static NSString * const kEZFileExplorerFileOperationFinishedNotification =
    @"EZFileExplorerFileOperationFinished";

#pragma mark - Folder picker (Move destination)

/// Styled folder browser for choosing a Move destination: starts at
/// the app's storage roots, drills into subfolders, and confirms with
/// "Move Here". Folders being moved (and anything inside them) are
/// shown disabled so a folder can never be moved into itself.
@interface EZFileExplorerFolderPickerViewController : UIViewController
    <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, copy, nullable) NSURL *currentURL; // nil = root list
@property (nonatomic, copy, nullable) NSString *currentTitle;
@property (nonatomic, copy) NSArray<EZFileItem *> *roots;
@property (nonatomic, copy) NSArray<NSURL *> *excludedURLs;
@property (nonatomic, copy, nullable) NSURL *sourceParentURL;
@property (nonatomic, copy) void (^completion)(NSURL * _Nullable destination);
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, copy) NSArray<EZFileItem *> *folders;
@property (nonatomic, strong, nullable) UIBarButtonItem *moveHereItem;
@end

@implementation EZFileExplorerFolderPickerViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.title = self.currentTitle
        ?: NSLocalizedString(@"EZFileExplorer.MoveTitle", @"Move destination picker title");
    self.navigationItem.standardAppearance = [EZTheme navigationBarAppearance];
    self.navigationItem.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    self.navigationController.navigationBar.tintColor = [EZTheme goldColor];

    if (!self.currentURL) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
            initWithTitle:NSLocalizedString(@"EZFileExplorer.Cancel", @"Cancel button")
                    style:UIBarButtonItemStylePlain
                   target:self
                   action:@selector(ez_cancelTapped)];
    }
    self.moveHereItem = [[UIBarButtonItem alloc]
        initWithTitle:NSLocalizedString(@"EZFileExplorer.MoveHere", @"Move here button")
                style:UIBarButtonItemStyleDone
               target:self
               action:@selector(ez_moveHereTapped)];
    self.moveHereItem.enabled = [self ez_canMoveHere];
    self.navigationItem.rightBarButtonItem = self.moveHereItem;

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero
                                                  style:UITableViewStylePlain];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.backgroundColor = [EZTheme chatBackgroundColor];
    self.tableView.separatorColor = [EZTheme hairlineColor];
    self.tableView.tintColor = [EZTheme goldColor];
    [self.view addSubview:self.tableView];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.tableView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.tableView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];

    if (self.currentURL) {
        self.folders = @[];
        __weak typeof(self) weakSelf = self;
        [EZFileItem scanDirectoryAtURL:self.currentURL
                            completion:^(NSArray<EZFileItem *> *items, NSError *error) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            NSMutableArray<EZFileItem *> *folders = [NSMutableArray array];
            for (EZFileItem *item in items) {
                // Hidden folders (the trash internals, app bookkeeping)
                // are not move destinations.
                if (item.isDirectory && ![item.name hasPrefix:@"."]) {
                    [folders addObject:item];
                }
            }
            [folders sortUsingComparator:^NSComparisonResult(EZFileItem *a, EZFileItem *b) {
                return [a.displayName localizedCaseInsensitiveCompare:b.displayName];
            }];
            self.folders = folders;
            [self.tableView reloadData];
        }];
    } else {
        self.folders = self.roots;
    }
}

- (BOOL)ez_isExcludedURL:(NSURL *)url {
    for (NSURL *excluded in self.excludedURLs) {
        if ([url.path isEqualToString:excluded.path] ||
            [url.path hasPrefix:[excluded.path stringByAppendingString:@"/"]]) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)ez_canMoveHere {
    if (!self.currentURL) return NO;
    if ([self ez_isExcludedURL:self.currentURL]) return NO;
    // Moving into the folder the items already live in is a no-op.
    if (self.sourceParentURL &&
        [self.currentURL.path isEqualToString:self.sourceParentURL.path]) return NO;
    return YES;
}

- (void)ez_cancelTapped {
    if (self.completion) self.completion(nil);
}

- (void)ez_moveHereTapped {
    if ([self ez_canMoveHere] && self.completion) self.completion(self.currentURL);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.folders.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"EZFolderPickerCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:@"EZFolderPickerCell"];
        cell.backgroundColor = [EZTheme cardColor];
        cell.textLabel.textColor = [EZTheme primaryTextColor];
        cell.tintColor = [EZTheme goldColor];
    }
    EZFileItem *item = self.folders[(NSUInteger)indexPath.row];
    BOOL excluded = [self ez_isExcludedURL:item.url];
    cell.textLabel.text = item.displayName;
    cell.textLabel.textColor = excluded
        ? [EZTheme secondaryTextColor] : [EZTheme primaryTextColor];
    cell.imageView.image = [UIImage systemImageNamed:@"folder"];
    cell.accessoryType = excluded
        ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = excluded
        ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    EZFileItem *item = self.folders[(NSUInteger)indexPath.row];
    if ([self ez_isExcludedURL:item.url]) return;
    EZFileExplorerFolderPickerViewController *next =
        [[EZFileExplorerFolderPickerViewController alloc] init];
    next.currentURL = item.url;
    next.currentTitle = item.displayName;
    next.roots = self.roots;
    next.excludedURLs = self.excludedURLs;
    next.sourceParentURL = self.sourceParentURL;
    next.completion = self.completion;
    [self.navigationController pushViewController:next animated:YES];
}

@end

@implementation EZFileExplorerViewController

#pragma mark - Init

- (instancetype)init {
    self = [super init];
    if (self) {
        _mode = EZFileExplorerModeHome;
        _allItems = @[];
        _items = @[];
        _appRoots = @[];
        _dubbingRoots = @[];
        _deviceRoots = @[];
        _sortMode = (EZFileExplorerSortMode)[[NSUserDefaults standardUserDefaults]
            integerForKey:kEZFileExplorerSortDefaultsKey];
        self.title = NSLocalizedString(@"EZNav.Files", @"Files screen title");
    }
    return self;
}

- (instancetype)initWithRootURL:(NSURL *)rootURL {
    return [self initWithRootURL:rootURL title:nil readOnly:NO];
}

- (instancetype)initWithRootURL:(NSURL *)rootURL
                          title:(nullable NSString *)title
                       readOnly:(BOOL)readOnly {
    self = [super init];
    if (self) {
        _mode = EZFileExplorerModeFolder;
        _rootURL = rootURL;
        _readOnly = readOnly;
        _allItems = @[];
        _items = @[];
        _appRoots = @[];
        _dubbingRoots = @[];
        _deviceRoots = @[];
        _sortMode = (EZFileExplorerSortMode)[[NSUserDefaults standardUserDefaults]
            integerForKey:kEZFileExplorerSortDefaultsKey];
        self.title = title ?: rootURL.lastPathComponent;
    }
    return self;
}

#pragma mark - Root locations (home mode)

+ (NSURL *)ez_documentsURL {
    return [[NSFileManager defaultManager]
        URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
}

+ (NSURL *)ez_trashURL {
    return [[self ez_documentsURL] URLByAppendingPathComponent:kEZTrashFolderName];
}

- (NSArray<EZFileItem *> *)ez_buildAppRoots {
    NSMutableArray<EZFileItem *> *roots = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];

    NSURL *docs = [[self class] ez_documentsURL];
    EZFileItem *docsItem = [EZFileItem rootItemWithURL:docs
                                   displayNameOverride:NSLocalizedString(@"EZFileExplorer.Documents",
                                                                         @"Documents root name")];
    if (docsItem) [roots addObject:docsItem];

    NSURL *library = [fm URLsForDirectory:NSLibraryDirectory
                                inDomains:NSUserDomainMask].firstObject;
    EZFileItem *libraryItem = [EZFileItem rootItemWithURL:library
                                      displayNameOverride:NSLocalizedString(@"EZFileExplorer.Library",
                                                                            @"Library root name")];
    if (libraryItem) [roots addObject:libraryItem];

    NSURL *tmp = [NSURL fileURLWithPath:NSTemporaryDirectory()];
    EZFileItem *tmpItem = [EZFileItem rootItemWithURL:tmp
                                  displayNameOverride:NSLocalizedString(@"EZFileExplorer.Temporary",
                                                                        @"Temporary files root name")];
    if (tmpItem) [roots addObject:tmpItem];

    NSURL *group = [fm containerURLForSecurityApplicationGroupIdentifier:kEZAppGroupIdentifier];
    if (group) {
        EZFileItem *groupItem = [EZFileItem rootItemWithURL:group
                                        displayNameOverride:NSLocalizedString(@"EZFileExplorer.SharedContainer",
                                                                              @"App group container root name")];
        if (groupItem) [roots addObject:groupItem];
    }

    // Trash is always listed, even before anything has been trashed —
    // an absent folder just means an empty trash. Its item is built by
    // hand because rootItemWithURL: returns nil for a path that does
    // not exist yet.
    NSURL *trash = [[self class] ez_trashURL];
    EZFileItem *trashItem = [EZFileItem rootItemWithURL:trash
                                    displayNameOverride:NSLocalizedString(@"EZFileExplorer.Trash",
                                                                          @"Trash root name")];
    if (!trashItem) {
        trashItem = [[EZFileItem alloc] initWithURL:trash
                                     resourceValues:@{ NSURLIsDirectoryKey: @YES }
                                          childCount:0
                                 displayNameOverride:NSLocalizedString(@"EZFileExplorer.Trash",
                                                                       @"Trash root name")];
    }
    [roots addObject:trashItem];
    return roots;
}

/// The dubbing feature's local folders, surfaced directly so finished
/// dubs and retained originals are reachable without drilling through
/// Library/Application Support. Created when missing, like Trash, so
/// the section is stable before the first dub.
- (NSArray<EZFileItem *> *)ez_buildDubbingRoots {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *appSupport = [fm URLsForDirectory:NSApplicationSupportDirectory
                                   inDomains:NSUserDomainMask].firstObject;
    if (!appSupport) return @[];
    NSArray<NSArray<NSString *> *> *folders = @[
        @[ @"EZDubbingOutputs",  @"EZFileExplorer.DubbingOutputs" ],
        @[ @"EZDubbingSources",  @"EZFileExplorer.DubbingSources" ],
        @[ @"EZDubbingIncoming", @"EZFileExplorer.DubbingIncoming" ],
    ];
    NSMutableArray<EZFileItem *> *roots = [NSMutableArray array];
    for (NSArray<NSString *> *folder in folders) {
        NSURL *url = [appSupport URLByAppendingPathComponent:folder[0]
                                                 isDirectory:YES];
        [fm createDirectoryAtURL:url
            withIntermediateDirectories:YES
                             attributes:nil
                                  error:nil];
        NSString *name = NSLocalizedString(folder[1], @"Dubbing folder root name");
        EZFileItem *item = [EZFileItem rootItemWithURL:url
                                   displayNameOverride:name];
        if (!item) {
            item = [[EZFileItem alloc] initWithURL:url
                                     resourceValues:@{ NSURLIsDirectoryKey: @YES }
                                          childCount:0
                                 displayNameOverride:name];
        }
        [roots addObject:item];
    }
    return roots;
}

/// Friendly face for a dubbing folder's contents: on disk these are
/// job-id filenames, which mean nothing to a person. Returns nil for
/// any other folder (real names show there). The row's date/size line
/// tells same-named files apart.
- (nullable NSString *)ez_dubbingDisplayNameForItem:(EZFileItem *)item
                                          inFolder:(NSURL *)folder {
    if (item.isDirectory) return nil;
    NSString *folderName = folder.lastPathComponent;
    BOOL isAudio = [@[@"wav", @"m4a", @"mp3", @"aac", @"flac", @"caf"]
        containsObject:item.name.pathExtension.lowercaseString];
    NSString *base = nil;
    if ([folderName isEqualToString:@"EZDubbingOutputs"]) {
        base = NSLocalizedString(@"EZFileExplorer.DubbedVideoFile",
                                 @"Dubbed video file name");
    } else if ([folderName isEqualToString:@"EZDubbingSources"]) {
        base = isAudio
            ? NSLocalizedString(@"EZFileExplorer.OriginalAudioFile",
                                @"Original audio file name")
            : NSLocalizedString(@"EZFileExplorer.OriginalVideoFile",
                                @"Original video file name");
    } else if ([folderName isEqualToString:@"EZDubbingIncoming"]) {
        base = isAudio
            ? NSLocalizedString(@"EZFileExplorer.IncomingAudioFile",
                                @"Incoming audio file name")
            : NSLocalizedString(@"EZFileExplorer.IncomingVideoFile",
                                @"Incoming video file name");
    } else {
        return nil;
    }
    NSString *ext = item.name.pathExtension;
    return ext.length ? [base stringByAppendingPathExtension:ext] : base;
}

/// Friendly face for the app's own folders in Documents: on disk they
/// carry internal names (EZThreads, TTSLibrary, …) that mean nothing
/// to a person. Display only — the path never changes, and Get Info
/// still shows the real name and path. Returns nil for anything else
/// (real names show there), including same-named folders elsewhere.
- (nullable NSString *)ez_appFolderDisplayNameForItem:(EZFileItem *)item
                                             inFolder:(NSURL *)folder {
    if (!item.isDirectory) return nil;
    if (![folder.standardizedURL.path
            isEqualToString:[[self class] ez_documentsURL].standardizedURL.path]) {
        return nil;
    }
    static NSDictionary<NSString *, NSString *> *keys;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keys = @{
            @"EZPhotoGallery": @"EZFileExplorer.Folder.PhotoGallery",
            @"EZThreads":      @"EZFileExplorer.Folder.Chats",
            @"Inbox":          @"EZFileExplorer.Folder.Inbox",
            @"TTSLibrary":     @"EZFileExplorer.Folder.VoiceLibrary",
            @"EZSounds":       @"EZFileExplorer.Folder.Sounds",
            @"EZMusic":        @"EZFileExplorer.Folder.Music",
            @"EZAttachments":  @"EZFileExplorer.Folder.Attachments",
            @"BRGames":        @"EZFileExplorer.Folder.Games",
        };
    });
    NSString *key = keys[item.name];
    return key ? NSLocalizedString(key, @"App folder display name") : nil;
}

- (NSArray<EZFileItem *> *)ez_probeDeviceRoots {
    // Probed, never assumed: on a stock install all three fail the
    // readability check and the Device section simply never appears.
    // Read-only even when readable — writes outside the container are
    // out of scope for this feature.
    NSArray<NSArray<NSString *> *> *candidates = @[
        @[ @"/var/mobile/Documents", @"EZFileExplorer.Documents" ],
        @[ @"/var/mobile/Media",     @"EZFileExplorer.Media" ],
        @[ @"/var/mobile/Library",   @"EZFileExplorer.Library" ],
    ];
    NSMutableArray<EZFileItem *> *roots = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSArray<NSString *> *candidate in candidates) {
        NSString *path = candidate[0];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:path isDirectory:&isDir] || !isDir) continue;
        if (![fm isReadableFileAtPath:path]) continue;
        EZFileItem *item = [EZFileItem rootItemWithURL:[NSURL fileURLWithPath:path]
                                   displayNameOverride:NSLocalizedString(candidate[1],
                                                                         @"Device root name")];
        if (item) [roots addObject:item];
    }
    return roots;
}

#pragma mark - Lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    // A batch started in another folder disables this folder's
    // duplicate/move/paste controls; re-enable them when it finishes.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(ez_refreshFileOperationControls)
                                                 name:kEZFileExplorerFileOperationFinishedNotification
                                               object:nil];

    if (self.mode == EZFileExplorerModeHome) {
        self.appRoots = [self ez_buildAppRoots];
        self.dubbingRoots = [self ez_buildDubbingRoots];
        self.deviceRoots = [self ez_probeDeviceRoots];
    }

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero
                                                  style:UITableViewStylePlain];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.tableView.backgroundColor = [EZTheme chatBackgroundColor];
    self.tableView.separatorColor = [EZTheme hairlineColor];
    self.tableView.tintColor = [EZTheme goldColor];
    [self.view addSubview:self.tableView];

    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self
                            action:@selector(ez_reload)
                  forControlEvents:UIControlEventValueChanged];
    self.tableView.refreshControl = self.refreshControl;
    self.refreshControl.tintColor = [EZTheme goldColor];

    self.spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.spinner.hidesWhenStopped = YES;
    self.spinner.color = [EZTheme goldColor];
    [self.view addSubview:self.spinner];

    self.emptyLabel = [[UILabel alloc] init];
    self.emptyLabel.adjustsFontSizeToFitWidth = YES;
    self.emptyLabel.minimumScaleFactor = 0.5;
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.emptyLabel.textColor = [EZTheme secondaryTextColor];
    self.emptyLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.hidden = YES;
    [self.view addSubview:self.emptyLabel];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.tableView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.tableView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [self.spinner.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [self.spinner.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [self.emptyLabel.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [self.emptyLabel.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [self.emptyLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:32],
        [self.emptyLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-32],
    ]];

    // Search filters the current listing in place (flat, current folder
    // only — recursive search is a later phase).
    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.searchController.searchBar.placeholder =
        NSLocalizedString(@"EZFileExplorer.SearchPlaceholder", @"Search field placeholder");
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
    self.searchController.searchBar.barStyle = UIBarStyleBlack;
    self.searchController.searchBar.tintColor = [EZTheme goldColor];
    self.searchController.searchBar.searchTextField.backgroundColor = [EZTheme cardColor];
    self.searchController.searchBar.searchTextField.textColor = [EZTheme primaryTextColor];
    EZInstallKeyboardDoneBar(self.searchController.searchBar.searchTextField);

    if (self.mode == EZFileExplorerModeFolder) {
        UIBarButtonItem *sortItem = [[UIBarButtonItem alloc]
            initWithImage:[UIImage systemImageNamed:@"arrow.up.arrow.down"]
                    style:UIBarButtonItemStylePlain
                   target:self
                   action:@selector(ez_sortTapped)];
        sortItem.accessibilityLabel = NSLocalizedString(@"EZFileExplorer.Sort",
                                                        NSLocalizedString(@"EZFileExplorer.SortButton", nil));
        if (!self.readOnly) {
            self.selectButtonItem = [[UIBarButtonItem alloc]
                initWithTitle:NSLocalizedString(@"EZFileExplorer.Select",
                                                NSLocalizedString(@"EZFileExplorer.SelectButton", nil))
                        style:UIBarButtonItemStylePlain
                       target:self
                       action:@selector(ez_selectTapped)];
            self.navigationItem.rightBarButtonItems = @[self.selectButtonItem, sortItem];
        } else {
            self.navigationItem.rightBarButtonItem = sortItem;
        }
        [self ez_setupToolbar];
    }

    // When this screen is the root of a presented navigation controller
    // (the usual case — it is opened from the chat screen), there is no
    // back button to leave by, so give it an explicit Done.
    if (self.navigationController.presentingViewController &&
        self.navigationController.viewControllers.firstObject == self) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
            initWithTitle:NSLocalizedString(@"EZFileExplorer.Done", @"Done button")
                    style:UIBarButtonItemStyleDone
                   target:self
                   action:@selector(ez_doneTapped)];
    }

    self.navigationItem.standardAppearance = [EZTheme navigationBarAppearance];
    self.navigationItem.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    self.navigationController.navigationBar.tintColor = [EZTheme goldColor];
    UIToolbarAppearance *toolbarAppearance = [UIToolbarAppearance new];
    [toolbarAppearance configureWithOpaqueBackground];
    toolbarAppearance.backgroundColor = [EZTheme cardColor];
    self.navigationController.toolbar.standardAppearance = toolbarAppearance;
    self.navigationController.toolbar.scrollEdgeAppearance = toolbarAppearance;
    self.navigationController.toolbar.tintColor = [EZTheme goldColor];
    [self ez_reload];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // The toolbar belongs to this screen only — shown while a folder
    // with toolbar actions is on top, hidden everywhere else (home,
    // Get Info, the chat screen behind us never sees it: different nav).
    if (self.mode == EZFileExplorerModeFolder && !self.editing) {
        [self ez_setupToolbar];
    }
    self.navigationController.toolbarHidden = self.toolbarItems.count == 0;
    // Files change underneath us constantly (other features write into
    // Documents), so a rescan on appear beats a stale listing. Skipped
    // during multi-select — rescanning mid-selection would drop the
    // user's picks.
    if (!self.tableView.editing) [self ez_reload];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    self.navigationController.toolbarHidden = YES;
}

- (void)ez_doneTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - Loading

- (void)ez_reload {
    if (self.mode == EZFileExplorerModeHome) {
        // Roots are cheap to rebuild and their counts go stale too.
        self.appRoots = [self ez_buildAppRoots];
        self.dubbingRoots = [self ez_buildDubbingRoots];
        self.deviceRoots = [self ez_probeDeviceRoots];
        [self.tableView reloadData];
        [self.refreshControl endRefreshing];
        [self ez_updateEmptyState];
        return;
    }
    NSUInteger generation = ++self.scanGeneration;
    if (self.items.count == 0) [self.spinner startAnimating];
    NSURL *root = self.rootURL;
    __weak typeof(self) weakSelf = self;
    [EZFileItem scanDirectoryAtURL:root
                        completion:^(NSArray<EZFileItem *> *items,
                                     NSError * _Nullable error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || generation != self.scanGeneration) return;
        [self.spinner stopAnimating];
        [self.refreshControl endRefreshing];
        self.scanError = error;
        BOOL inDocuments = [root.standardizedURL.path
            isEqualToString:[[self class] ez_documentsURL].standardizedURL.path];
        NSMutableArray<EZFileItem *> *faced = [NSMutableArray arrayWithCapacity:items.count];
        for (EZFileItem *item in items) {
            // Only the app's own trash folder stays out of Documents —
            // Trash has its own root on the home screen. Other dot
            // entries are the user's files and stay visible.
            if (inDocuments && [item.name isEqualToString:kEZTrashFolderName]) continue;
            NSString *friendly = [self ez_appFolderDisplayNameForItem:item
                                                             inFolder:root]
                ?: [self ez_dubbingDisplayNameForItem:item inFolder:root];
            [faced addObject:friendly
                ? [item itemWithDisplayNameOverride:friendly] : item];
        }
        self.allItems = faced;
        [self ez_applyFilterAndSort];
        [self ez_updateEmptyState];
    }];
}

- (NSString *)ez_searchText {
    return self.searchController.searchBar.text ?: @"";
}

- (void)ez_applyFilterAndSort {
    NSString *query = [self ez_searchText];
    NSArray<EZFileItem *> *source = self.allItems;
    if (query.length) {
        NSMutableArray<EZFileItem *> *filtered = [NSMutableArray array];
        for (EZFileItem *item in source) {
            if ([item.name rangeOfString:query
                                 options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound ||
                [item.displayName rangeOfString:query
                                        options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound) {
                [filtered addObject:item];
            }
        }
        source = filtered;
    }
    EZFileExplorerSortMode mode = self.sortMode;
    self.items = [source sortedArrayUsingComparator:
        ^NSComparisonResult(EZFileItem *a, EZFileItem *b) {
            if (a.isDirectory != b.isDirectory) {
                return a.isDirectory ? NSOrderedAscending : NSOrderedDescending;
            }
            switch (mode) {
                case EZFileExplorerSortByDate: {
                    NSDate *da = a.modifiedDate ?: [NSDate distantPast];
                    NSDate *db = b.modifiedDate ?: [NSDate distantPast];
                    NSComparisonResult byDate = [db compare:da]; // newest first
                    if (byDate != NSOrderedSame) return byDate;
                    break;
                }
                case EZFileExplorerSortBySize: {
                    if (!a.isDirectory && a.fileSize != b.fileSize) {
                        return a.fileSize > b.fileSize ? NSOrderedAscending
                                                       : NSOrderedDescending;
                    }
                    break;
                }
                case EZFileExplorerSortByName:
                    break;
            }
            NSComparisonResult byName =
                [a.displayName localizedCaseInsensitiveCompare:b.displayName];
            if (byName != NSOrderedSame) return byName;
            NSDate *da = a.modifiedDate ?: [NSDate distantPast];
            NSDate *db = b.modifiedDate ?: [NSDate distantPast];
            return [db compare:da]; // same friendly name: newest first
        }];
    [self.tableView reloadData];
}

- (void)ez_updateEmptyState {
    BOOL hasContent;
    NSString *text = nil;
    if (self.mode == EZFileExplorerModeHome) {
        hasContent = (self.appRoots.count + self.dubbingRoots.count + self.deviceRoots.count) > 0;
    } else if (self.scanError) {
        hasContent = NO;
        text = NSLocalizedString(@"EZFileExplorer.LoadFailed",
                                 @"Folder could not be read");
    } else if ([self ez_searchText].length && self.allItems.count > 0) {
        hasContent = self.items.count > 0;
        text = [NSString stringWithFormat:
            NSLocalizedString(@"EZFileExplorer.NoResults", @"No search results"),
            [self ez_searchText]];
    } else {
        hasContent = self.items.count > 0;
        text = NSLocalizedString(@"EZFileExplorer.Empty", @"Empty folder");
    }
    self.emptyLabel.text = text;
    self.emptyLabel.hidden = hasContent;
}

#pragma mark - UISearchResultsUpdating

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    if (self.mode == EZFileExplorerModeFolder) {
        [self ez_applyFilterAndSort];
    } else {
        [self.tableView reloadData];
    }
    [self ez_updateEmptyState];
}

#pragma mark - Sorting

- (void)ez_sortTapped {
    NSString *check = @" ✓";
    NSString *(^titleFor)(EZFileExplorerSortMode, NSString *, NSString *) =
        ^NSString *(EZFileExplorerSortMode m, NSString *key, NSString *comment) {
        NSString *base = NSLocalizedString(key, comment);
        return self.sortMode == m ? [base stringByAppendingString:check] : base;
    };
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZFileExplorer.SortBy", @"Sort sheet title")
                         message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction
        actionWithTitle:titleFor(EZFileExplorerSortByName,
                                 @"EZFileExplorer.SortName", @"Sort by name")
                  style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *a) { [self ez_setSortMode:EZFileExplorerSortByName]; }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:titleFor(EZFileExplorerSortByDate,
                                 @"EZFileExplorer.SortDate", @"Sort by date")
                  style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *a) { [self ez_setSortMode:EZFileExplorerSortByDate]; }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:titleFor(EZFileExplorerSortBySize,
                                 @"EZFileExplorer.SortSize", @"Sort by size")
                  style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *a) { [self ez_setSortMode:EZFileExplorerSortBySize]; }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Cancel", NSLocalizedString(@"EZFileExplorer.CancelButton", nil))
                  style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItem;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)ez_setSortMode:(EZFileExplorerSortMode)mode {
    self.sortMode = mode;
    [[NSUserDefaults standardUserDefaults] setInteger:mode
                                               forKey:kEZFileExplorerSortDefaultsKey];
    [self ez_applyFilterAndSort];
}

#pragma mark - Table data source

- (NSArray<EZFileItem *> *)ez_homeRootsForSection:(NSInteger)section {
    NSArray<EZFileItem *> *roots = section == 0 ? self.appRoots
        : section == 1 ? self.dubbingRoots : self.deviceRoots;
    NSString *query = [self ez_searchText];
    if (!query.length) return roots;
    NSMutableArray<EZFileItem *> *filtered = [NSMutableArray array];
    for (EZFileItem *item in roots) {
        if ([item.displayName rangeOfString:query
                                    options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound) {
            [filtered addObject:item];
        }
    }
    return filtered;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    if (self.mode == EZFileExplorerModeHome) {
        return self.deviceRoots.count > 0 ? 3 : 2;
    }
    return 1;
}

- (nullable NSString *)tableView:(UITableView *)tableView
    titleForHeaderInSection:(NSInteger)section {
    if (self.mode != EZFileExplorerModeHome) return nil;
    if ([self ez_homeRootsForSection:section].count == 0) return nil;
    if (section == 0) {
        return NSLocalizedString(@"EZFileExplorer.SectionApp",
                                 @"App section header");
    }
    if (section == 1) {
        return NSLocalizedString(@"EZFileExplorer.SectionDubbing",
                                 @"Dubbing section header");
    }
    return NSLocalizedString(@"EZFileExplorer.SectionDevice",
                             @"Device section header");
}

- (void)tableView:(UITableView *)tableView
    willDisplayHeaderView:(UIView *)view
               forSection:(NSInteger)section {
    UITableViewHeaderFooterView *header = (UITableViewHeaderFooterView *)view;
    header.textLabel.textColor = [EZTheme secondaryTextColor];
    header.contentView.backgroundColor = [UIColor clearColor];
}

- (NSInteger)tableView:(UITableView *)tableView
    numberOfRowsInSection:(NSInteger)section {
    if (self.mode == EZFileExplorerModeHome) {
        return (NSInteger)[self ez_homeRootsForSection:section].count;
    }
    return (NSInteger)self.items.count;
}

- (EZFileItem *)ez_itemAtIndexPath:(NSIndexPath *)indexPath {
    if (self.mode == EZFileExplorerModeHome) {
        return [self ez_homeRootsForSection:indexPath.section][(NSUInteger)indexPath.row];
    }
    return self.items[(NSUInteger)indexPath.row];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString * const kCellID = @"EZFileExplorerCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:kCellID];
        cell.backgroundColor = [UIColor clearColor];
        UIView *selectedBG = [[UIView alloc] init];
        selectedBG.backgroundColor = [EZTheme cardColor];
        cell.selectedBackgroundView = selectedBG;
    }
    EZFileItem *item = [self ez_itemAtIndexPath:indexPath];
    UIListContentConfiguration *cfg = [UIListContentConfiguration cellConfiguration];
    cfg.text = item.displayName;
    cfg.image = [UIImage systemImageNamed:[self ez_symbolNameForItem:item]];
    cfg.textProperties.color = [EZTheme primaryTextColor];
    cfg.secondaryTextProperties.color = [EZTheme secondaryTextColor];
    cfg.imageProperties.tintColor = item.isDirectory ? [EZTheme goldColor] : [EZTheme secondaryTextColor];
    if (item.isDirectory) {
        cfg.secondaryText = [self ez_folderDetailForItem:item];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        NSString *size = [NSByteCountFormatter stringFromByteCount:(long long)item.fileSize
                                                        countStyle:NSByteCountFormatterCountStyleFile];
        NSString *date = item.modifiedDate
            ? [NSDateFormatter localizedStringFromDate:item.modifiedDate
                                             dateStyle:NSDateFormatterShortStyle
                                             timeStyle:NSDateFormatterShortStyle]
            : @"";
        cfg.secondaryText = date.length
            ? [NSString stringWithFormat:@"%@ • %@", size, date]
            : size;
        cell.accessoryType = UITableViewCellAccessoryNone;
    }
    cell.contentConfiguration = cfg;
    cell.accessibilityLabel = item.displayName;
    return cell;
}

- (NSString *)ez_folderDetailForItem:(EZFileItem *)item {
    NSString *folder = NSLocalizedString(@"EZFileExplorer.Folder", @"Folder row detail");
    if (item.childCount == 1) {
        return [NSString stringWithFormat:@"%@ — %@",
                folder,
                NSLocalizedString(@"EZFileExplorer.ItemCountOne", @"One item")];
    }
    if (item.childCount > 1) {
        return [NSString stringWithFormat:@"%@ — %@",
                folder,
                [NSString stringWithFormat:
                    NSLocalizedString(@"EZFileExplorer.ItemCountMany", @"Item count"),
                    (long)item.childCount]];
    }
    return folder;
}

- (void)tableView:(UITableView *)tableView
    didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.editing) [self ez_updateSelectionState];
}

#pragma mark - Table delegate / navigation

- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.editing) {
        [self ez_updateSelectionState];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    EZFileItem *item = [self ez_itemAtIndexPath:indexPath];
    if (item.isDirectory) {
        [self ez_pushFolderForItem:item fromHomeSection:indexPath.section];
    } else {
        [self ez_openFileItem:item];
    }
}

- (void)ez_pushFolderForItem:(EZFileItem *)item fromHomeSection:(NSInteger)section {
    BOOL readOnly = self.readOnly;
    NSString *title = item.displayName;
    if (self.mode == EZFileExplorerModeHome) {
        readOnly = (section == 1); // Device roots are always read-only
        // Opening Trash is a mode of its own (restore / permanent delete
        // live there), flagged on the pushed instance.
        EZFileExplorerViewController *next =
            [[EZFileExplorerViewController alloc] initWithRootURL:item.url
                                                            title:title
                                                         readOnly:readOnly];
        next.isTrashFolder = [item.url.path isEqualToString:[[self class] ez_trashURL].path];
        if (next.isTrashFolder) {
            // First visit: make sure the folder actually exists so the
            // listing is a real (empty) folder, not a scan error.
            [[NSFileManager defaultManager] createDirectoryAtURL:item.url
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:nil];
        }
        [self.navigationController pushViewController:next animated:YES];
        return;
    }
    EZFileExplorerViewController *next =
        [[EZFileExplorerViewController alloc] initWithRootURL:item.url
                                                        title:title
                                                     readOnly:readOnly];
    // Trash is trash no matter how it was reached — deriving the flag
    // from the URL alone (not from the parent's flag) means opening
    // .ez-trash from inside Documents gets the same Restore / Empty
    // Trash actions as opening it from Home. The trailing-slash match
    // keeps a sibling like ".ez-trash2" from counting as trash.
    NSString *trashPath = [[self class] ez_trashURL].path;
    next.isTrashFolder = [item.url.path isEqualToString:trashPath] ||
        [item.url.path hasPrefix:[trashPath stringByAppendingString:@"/"]];
    [self.navigationController pushViewController:next animated:YES];
}

#pragma mark - Opening files

- (void)ez_openFileItem:(EZFileItem *)item {
    if ([item isRARArchive]) {
        [self ez_presentRARExplanationForItem:item];
        return;
    }
    if ([item isUnsupportedArchive]) {
        // QuickLook can't show these either — an honest explanation
        // (and Open in…) beats a blank preview page.
        [self ez_presentUnsupportedExplanationForItem:item
                                       compressionName:[self ez_compressionNameForItem:item]];
        return;
    }
    if ([item isMediaFile]) {
        EZInsuranceFilePreviewViewController *preview =
            [[EZInsuranceFilePreviewViewController alloc]
                initWithFileURL:item.url
                       mimeType:item.contentType.preferredMIMEType
                          title:item.displayName
                          notes:nil];
        [self presentViewController:preview animated:YES completion:nil];
        return;
    }
    if ([item isTextFile]) {
        // The editor enforces its own rails (>2 MB, non-UTF-8, binary)
        // and honors this folder's read-only flag as a viewer.
        EZTextFileEditorViewController *editor =
            [[EZTextFileEditorViewController alloc] initWithFileURL:item.url
                                                           readOnly:self.readOnly];
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:editor];
        [self presentViewController:nav animated:YES completion:nil];
        return;
    }
    // Everything else — PDFs, Office docs, audio — goes through QuickLook.
    [self ez_presentQuickLookForURL:item.url];
}

- (void)ez_presentQuickLookForURL:(NSURL *)url {
    self.previewURL = url;
    QLPreviewController *ql = [[QLPreviewController alloc] init];
    ql.dataSource = self;
    [self presentViewController:ql animated:YES completion:nil];
}

- (NSInteger)numberOfPreviewItemsInPreviewController:(QLPreviewController *)controller {
    return self.previewURL ? 1 : 0;
}

- (id<QLPreviewItem>)previewController:(QLPreviewController *)controller
                  previewItemAtIndex:(NSInteger)index {
    return self.previewURL;
}

- (void)ez_presentRARExplanationForItem:(EZFileItem *)item {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZFileExplorer.RARTitle",
                                                   @"RAR explanation title")
                         message:NSLocalizedString(@"EZFileExplorer.RARMessage",
                                                   @"RAR explanation body")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.OpenIn", @"Open in… button")
                  style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *a) {
        [self ez_shareItem:item fromRect:CGRectNull];
    }]];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.OK", @"OK button")
                  style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

/// Display name of the compression an archive uses, from its
/// extension chain — the explanation strings name it so "can't
/// extract yet" is specific instead of mysterious.
- (NSString *)ez_compressionNameForItem:(EZFileItem *)item {
    NSString *name = item.name.lowercaseString;
    if ([name hasSuffix:@".7z"]) return @"7-Zip";
    if ([name hasSuffix:@".zst"]) return @"Zstandard";
    if ([name hasSuffix:@".bz2"] || [name hasSuffix:@".bzip2"]) return @"bzip2";
    if ([name hasSuffix:@".lz4"]) return @"LZ4";
    if ([name hasSuffix:@".lzma"]) return @"LZMA";
    if ([name hasSuffix:@".xz"]) return @"XZ";
    return @"";
}

/// The plan's xz/zst rule: an archive this build can't decode gets an
/// explanation and an Open in… escape hatch — never a silent failure.
/// Deb packages phrase it around the package; standalone archives
/// around the file.
- (void)ez_presentUnsupportedExplanationForItem:(EZFileItem *)item
                              compressionName:(NSString *)compressionName {
    NSString *format = compressionName.length
        ? compressionName
        : [self ez_compressionNameForItem:item];
    NSString *messageKey = [item isDebPackage]
        ? @"EZFileExplorer.DebUnsupportedMessage"
        : @"EZFileExplorer.UnsupportedMessage";
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZFileExplorer.UnsupportedTitle",
                                                   @"Unsupported compression title")
                         message:[NSString stringWithFormat:
            NSLocalizedString(messageKey, @"Unsupported compression body"),
            format]
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.OpenIn", @"Open in… button")
                  style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *a) {
        [self ez_shareItem:item fromRect:CGRectNull];
    }]];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.OK", @"OK button")
                  style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Row actions (swipe + context menu)

- (BOOL)ez_canModifyItem:(EZFileItem *)item {
    // Write actions exist only where writes are allowed at all, and
    // not while a duplicate/paste/move batch is running — the batch
    // may be touching these very files from another folder's screen.
    return !self.readOnly && !EZFileExplorerFileOperationInFlight;
}

- (BOOL)ez_canTrashItem:(EZFileItem *)item {
    // "Move to Trash" makes no sense while browsing the trash itself —
    // restoring and permanent erase are the trash folder's own actions
    // (P1), so the move action is hidden there rather than dead.
    if (self.readOnly || self.isTrashFolder || EZFileExplorerFileOperationInFlight) return NO;
    NSString *trashPath = [[self class] ez_trashURL].path;
    BOOL insideTrash = [item.url.path isEqualToString:trashPath] ||
        [item.url.path hasPrefix:[trashPath stringByAppendingString:@"/"]];
    return !insideTrash;
}

- (nullable UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.mode == EZFileExplorerModeHome) return nil;
    EZFileItem *item = [self ez_itemAtIndexPath:indexPath];
    NSMutableArray<UIContextualAction *> *actions = [NSMutableArray array];

    UIContextualAction *share = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
                            title:NSLocalizedString(@"EZFileExplorer.Share", @"Share action")
                          handler:^(__kindof UIContextualAction *action,
                                    __kindof UIView *sourceView,
                                    void (^completion)(BOOL)) {
        CGRect rect = [tableView rectForRowAtIndexPath:indexPath];
        [self ez_shareItem:item fromRect:rect];
        completion(YES);
    }];
    share.image = [UIImage systemImageNamed:@"square.and.arrow.up"];
    share.backgroundColor = [EZTheme cardColor];
    [actions addObject:share];

    if ([self ez_canTrashItem:item]) {
        UIContextualAction *trash = [UIContextualAction
            contextualActionWithStyle:UIContextualActionStyleDestructive
                                title:NSLocalizedString(@"EZFileExplorer.MoveToTrash",
                                                        @"Move to trash action")
                              handler:^(__kindof UIContextualAction *action,
                                        __kindof UIView *sourceView,
                                        void (^completion)(BOOL)) {
            [self ez_moveItemToTrash:item];
            completion(YES);
        }];
        trash.image = [UIImage systemImageNamed:@"trash"];
        [actions insertObject:trash atIndex:0];
    }
    if (self.isTrashFolder && !self.readOnly) {
        UIContextualAction *restore = [UIContextualAction
            contextualActionWithStyle:UIContextualActionStyleNormal
                                title:NSLocalizedString(@"EZFileExplorer.Restore",
                                                        @"Restore action")
                              handler:^(__kindof UIContextualAction *action,
                                        __kindof UIView *sourceView,
                                        void (^completion)(BOOL)) {
            [self ez_restoreItem:item];
            completion(YES);
        }];
        restore.image = [UIImage systemImageNamed:@"arrow.uturn.backward"];
        restore.backgroundColor = [UIColor systemGreenColor];
        [actions addObject:restore];

        UIContextualAction *delete = [UIContextualAction
            contextualActionWithStyle:UIContextualActionStyleDestructive
                                title:NSLocalizedString(@"EZFileExplorer.DeletePermanently",
                                                        @"Delete permanently action")
                              handler:^(__kindof UIContextualAction *action,
                                        __kindof UIView *sourceView,
                                        void (^completion)(BOOL)) {
            [self ez_deletePermanentlyItem:item];
            completion(YES);
        }];
        delete.image = [UIImage systemImageNamed:@"trash.slash"];
        [actions insertObject:delete atIndex:0];
    }
    return [UISwipeActionsConfiguration configurationWithActions:actions];
}

- (nullable UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.mode == EZFileExplorerModeHome) return nil;
    EZFileItem *item = [self ez_itemAtIndexPath:indexPath];
    UIContextualAction *info = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
                            title:NSLocalizedString(@"EZFileExplorer.GetInfo", @"Get Info action")
                          handler:^(__kindof UIContextualAction *action,
                                    __kindof UIView *sourceView,
                                    void (^completion)(BOOL)) {
        [self ez_showInfoForItem:item];
        completion(YES);
    }];
    info.image = [UIImage systemImageNamed:@"info.circle"];
    info.backgroundColor = [UIColor systemGrayColor];
    return [UISwipeActionsConfiguration configurationWithActions:@[info]];
}

- (nullable UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
                                        point:(CGPoint)point {
    if (self.mode == EZFileExplorerModeHome) return nil;
    EZFileItem *item = [self ez_itemAtIndexPath:indexPath];
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
        previewProvider:nil
         actionProvider:^UIMenu * _Nullable(NSArray<UIMenuElement *> * _Nonnull suggested) {
        NSMutableArray<UIAction *> *menuActions = [NSMutableArray array];
        [menuActions addObject:[UIAction
            actionWithTitle:NSLocalizedString(@"EZFileExplorer.Share", @"Share action")
                      image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                 identifier:nil
                    handler:^(__kindof UIAction *a) {
            [self ez_shareItem:item fromRect:[tableView rectForRowAtIndexPath:indexPath]];
        }]];
        [menuActions addObject:[UIAction
            actionWithTitle:NSLocalizedString(@"EZFileExplorer.GetInfo", @"Get Info action")
                      image:[UIImage systemImageNamed:@"info.circle"]
                 identifier:nil
                    handler:^(__kindof UIAction *a) {
            [self ez_showInfoForItem:item];
        }]];
        if (!item.isDirectory && !self.readOnly &&
            ([item isZipArchive] || [item isTarArchive] ||
             [item isDebPackage] || [item isUnsupportedArchive])) {
            [menuActions addObject:[UIAction
                actionWithTitle:NSLocalizedString(@"EZFileExplorer.Extract", @"Extract action")
                          image:[UIImage systemImageNamed:@"arrow.up.bin"]
                     identifier:nil
                        handler:^(__kindof UIAction *a) {
                if ([item isUnsupportedArchive]) {
                    [self ez_presentUnsupportedExplanationForItem:item
                        compressionName:[self ez_compressionNameForItem:item]];
                    return;
                }
                [self ez_extractArchives:@[item] then:^{
                    [self ez_reload];
                }];
            }]];
        }
        if ([self ez_canModifyItem:item]) {
            [menuActions addObject:[UIAction
                actionWithTitle:NSLocalizedString(@"EZFileExplorer.Rename", @"Rename action")
                          image:[UIImage systemImageNamed:@"pencil"]
                     identifier:nil
handler:^(__kindof UIAction *a) {
                [self ez_renameItem:item];
            }                        ]];
            [menuActions addObject:[UIAction
                actionWithTitle:NSLocalizedString(@"EZFileExplorer.Duplicate", @"Duplicate action")
                          image:[UIImage systemImageNamed:@"plus.square.on.square"]
                     identifier:nil
                        handler:^(__kindof UIAction *a) {
                [self ez_duplicateItem:item];
            }]];
            [menuActions addObject:[UIAction
                actionWithTitle:NSLocalizedString(@"EZFileExplorer.Move", @"Move action")
                          image:[UIImage systemImageNamed:@"folder"]
                     identifier:nil
                        handler:^(__kindof UIAction *a) {
                [self ez_moveItems:@[item]];
            }]];
            if (self.isTrashFolder) {
                [menuActions addObject:[UIAction
                    actionWithTitle:NSLocalizedString(@"EZFileExplorer.Restore",
                                                      @"Restore action")
                              image:[UIImage systemImageNamed:@"arrow.uturn.backward"]
                         identifier:nil
                            handler:^(__kindof UIAction *a) {
                    [self ez_restoreItem:item];
                }]];
                UIAction *delete = [UIAction
                    actionWithTitle:NSLocalizedString(@"EZFileExplorer.DeletePermanently",
                                                      @"Delete permanently action")
                              image:[UIImage systemImageNamed:@"trash.slash"]
                         identifier:nil
                            handler:^(__kindof UIAction *a) {
                    [self ez_deletePermanentlyItem:item];
                }];
                delete.attributes = UIMenuElementAttributesDestructive;
                [menuActions addObject:delete];
            }
        }
        [menuActions addObject:[UIAction
            actionWithTitle:NSLocalizedString(@"EZFileExplorer.Copy", @"Copy action")
                      image:[UIImage systemImageNamed:@"doc.on.doc"]
                 identifier:nil
                    handler:^(__kindof UIAction *a) {
            [self ez_copyItems:@[item]];
        }]];
        if ([self ez_canTrashItem:item]) {
            UIAction *trash = [UIAction
                actionWithTitle:NSLocalizedString(@"EZFileExplorer.MoveToTrash",
                                                  @"Move to trash action")
                          image:[UIImage systemImageNamed:@"trash"]
                     identifier:nil
                        handler:^(__kindof UIAction *a) {
                [self ez_moveItemToTrash:item];
            }];
            trash.attributes = UIMenuElementAttributesDestructive;
            [menuActions addObject:trash];
        }
        return [UIMenu menuWithTitle:@"" children:menuActions];
    }];
}

#pragma mark - File actions

/// Sharing library audio out of the app is export, under the same
/// server-decided rule as the editor and library Share actions:
/// edited audio and sounds/songs need a purchase, an unedited TTS
/// clip is free up to 15 seconds and needs a purchase past that.
/// Everything else in the explorer shares freely. Returns YES when
/// the caller may share at once; NO when the gate decision continues
/// asynchronously and `proceed` runs only on allow.
- (BOOL)ez_passExportGateForItems:(NSArray<EZFileItem *> *)items proceed:(void (^)(void))proceed {
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (EZFileItem *item in items) {
        // Videos gate by extension wherever they sit; library audio
        // gates by folder/manifest as before.
        if (item.url && ([self ez_urlMayBeGatedContent:item.url] ||
                         [EZEntitlementManager isVideoFileURL:item.url] ||
                         item.isDirectory))
            [urls addObject:item.url];
    }
    if (urls.count == 0) return YES;
    BOOL gated = [[EZEntitlementManager shared]
        requireExportGateForFileURLs:urls presenter:self proceed:proceed];
    return !gated;
}

/// Whether a URL sits inside one of the purchase-gated library
/// roots (Documents/EZMusic, EZSounds, TTSLibrary) — the same
/// classification EZFileItem isPurchaseGatedContent applies.
- (BOOL)ez_urlIsInsideLibraryRoots:(NSURL *)url {
    NSString *path = url.standardizedURL.path;
    if (!path.length) return NO;
    NSURL *documents = [[self class] ez_documentsURL];
    for (NSString *folder in @[@"EZMusic", @"EZSounds", @"TTSLibrary"]) {
        NSString *root = [documents URLByAppendingPathComponent:folder
                                                    isDirectory:YES]
            .standardizedURL.path;
        if (root.length &&
            ([path isEqualToString:root] ||
             [path hasPrefix:[root stringByAppendingString:@"/"]]))
            return YES;
    }
    return NO;
}

/// Whether a URL may be gated content: inside a library root, or in
/// the trash, where a gated file lost its path classification and
/// only the entitlement manager's manifest match can tell. Trash
/// files matching no manifest are the user's own and pass freely.
- (BOOL)ez_urlMayBeGatedContent:(NSURL *)url {
    if ([self ez_urlIsInsideLibraryRoots:url]) return YES;
    NSString *trashPath = [[self class] ez_trashURL].standardizedURL.path;
    NSString *path = url.standardizedURL.path;
    return trashPath.length && path.length &&
        ([path isEqualToString:trashPath] ||
         [path hasPrefix:[trashPath stringByAppendingString:@"/"]]);
}

/// Relocating gated content out of the library roots is the same
/// export Share gates: copy/paste/move/duplicate/restore to a
/// non-library folder, then share from there, walked straight past
/// the paywall because classification is by path. Gate the
/// relocation when a gated (or trash, manifest-checked) source
/// lands outside the library roots; moves that stay inside the
/// roots — and the move into the trash itself, which is deletion,
/// not export — stay free. Same return contract as
/// ez_passExportGateForItems:proceed:.
- (BOOL)ez_passExportGateForSourceURLs:(NSArray<NSURL *> *)sources
                destinationDirectory:(NSURL *)destinationDirectory
                             proceed:(void (^)(void))proceed {
    if ([self ez_urlIsInsideLibraryRoots:destinationDirectory])
        return YES;
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSURL *source in sources) {
        if ([self ez_urlMayBeGatedContent:source]) [urls addObject:source];
    }
    if (urls.count == 0) return YES;
    BOOL gated = [[EZEntitlementManager shared]
        requireExportGateForFileURLs:urls presenter:self proceed:proceed];
    return !gated;
}

- (void)ez_shareItem:(EZFileItem *)item fromRect:(CGRect)rect {
    __weak typeof(self) weakSelf = self;
    if (![self ez_passExportGateForItems:@[item] proceed:^{ [weakSelf ez_shareItemNow:item fromRect:rect]; }]) return;
    [self ez_shareItemNow:item fromRect:rect];
}

- (void)ez_shareItemNow:(EZFileItem *)item fromRect:(CGRect)rect {
    id shareItem = EZShareItemForFilePath(item.url.path) ?: (id)item.url;
    UIActivityViewController *avc = [[UIActivityViewController alloc]
        initWithActivityItems:@[shareItem] applicationActivities:nil];
    if (avc.popoverPresentationController) {
        avc.popoverPresentationController.sourceView = self.tableView;
        avc.popoverPresentationController.sourceRect =
            CGRectIsNull(rect) ? self.tableView.bounds : rect;
    }
    [self presentViewController:avc animated:YES completion:nil];
}

- (void)ez_showInfoForItem:(EZFileItem *)item {
    EZFileInfoViewController *info = [[EZFileInfoViewController alloc]
        initWithFileItem:item];
    [self.navigationController pushViewController:info animated:YES];
}

/// A destination URL for `name` inside `directory` that does not exist
/// yet — collisions get " 2", " 3", … appended before the extension
/// instead of overwriting anything. Rename/move/import/duplicate all
/// share this, per the feature's never-overwrite rule.
+ (NSURL *)ez_uniqueURLForName:(NSString *)name inDirectory:(NSURL *)directory {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *candidate = [directory URLByAppendingPathComponent:name];
    if (![fm fileExistsAtPath:candidate.path]) return candidate;
    NSString *base = name.stringByDeletingPathExtension;
    NSString *ext = name.pathExtension;
    for (NSInteger i = 2; i < 10000; i++) {
        NSString *alt = ext.length
            ? [NSString stringWithFormat:@"%@ %ld.%@", base, (long)i, ext]
            : [NSString stringWithFormat:@"%@ %ld", base, (long)i];
        candidate = [directory URLByAppendingPathComponent:alt];
        if (![fm fileExistsAtPath:candidate.path]) return candidate;
    }
    return candidate;
}

- (NSURL *)ez_uniqueURLForName:(NSString *)name inDirectory:(NSURL *)directory {
    return [[self class] ez_uniqueURLForName:name inDirectory:directory];
}

#pragma mark - Async file operations (duplicate / paste / move)

/// Runs one duplicate/paste/move batch off the main thread — copying a
/// large folder synchronously froze the UI for the whole copy. The
/// styled progress card shows the current entry and the fraction of
/// items done; there is no Cancel because NSFileManager copies cannot
/// be interrupted. `work` runs on a background queue and must not touch
/// UI (reportProgress hops to the main thread); it returns the first
/// error, if any. `completion` runs on the main thread after the card
/// is dismissed. A second batch while one is in flight is refused —
/// the toolbar entry points are disabled for the duration, so this is
/// only a backstop.
- (void)ez_runFileOperationWithTitle:(NSString *)title
                                work:(NSError * _Nullable (^)(void (^reportProgress)(double fraction, NSString *entry)))work
                          completion:(void (^)(NSError * _Nullable firstError))completion {
    if (EZFileExplorerFileOperationInFlight) return;
    EZFileExplorerFileOperationInFlight = YES;
    [self ez_showProgressWithTitle:title showsCancel:NO];
    [self ez_refreshFileOperationControls];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *firstError = work(^(double fraction, NSString *entry) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf ez_updateProgress:fraction entry:entry];
            });
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            EZFileExplorerFileOperationInFlight = NO;
            [[NSNotificationCenter defaultCenter]
                postNotificationName:kEZFileExplorerFileOperationFinishedNotification
                              object:nil];
            if (!self) return;
            [self ez_hideProgress];
            [self ez_refreshFileOperationControls];
            if (completion) completion(firstError);
        });
    });
}

/// Duplicate/move/paste entry points that live outside the progress
/// overlay's reach (toolbars) are disabled while a batch runs; the
/// overlay itself blocks the table, so row actions need no gating.
- (void)ez_refreshFileOperationControls {
    BOOL enabled = !EZFileExplorerFileOperationInFlight;
    self.pasteButtonItem.enabled = enabled;
    if (self.editing) [self ez_updateSelectionState];
}

- (void)ez_renameItem:(EZFileItem *)item {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZFileExplorer.Rename", @"Rename title")
                         message:nil
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        EZInstallKeyboardDoneBar(textField);
        textField.text = item.name;
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Save", @"Save button")
                  style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *a) {
        __strong typeof(weakSelf) self = weakSelf;
        NSString *newName = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!self || !newName.length || [newName isEqualToString:item.name]) return;
        if ([newName containsString:@"/"]) {
            [self ez_presentErrorWithMessage:
                NSLocalizedString(@"EZFileExplorer.InvalidName",
                                  @"Name contains a slash")];
            return;
        }
        NSURL *directory = item.url.URLByDeletingLastPathComponent;
        NSURL *destination = [self ez_uniqueURLForName:newName inDirectory:directory];
        NSError *error = nil;
        if (![[NSFileManager defaultManager] moveItemAtURL:item.url
                                                     toURL:destination
                                                     error:&error]) {
            [self ez_presentError:error];
            return;
        }
        if (![destination.lastPathComponent isEqualToString:newName]) {
            [self ez_presentNotice:[NSString stringWithFormat:
                NSLocalizedString(@"EZFileExplorer.RenamedNotice",
                                  @"Renamed with suffix notice"),
                newName, destination.lastPathComponent]];
        }
        [self ez_reload];
    }]];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Cancel", NSLocalizedString(@"EZFileExplorer.CancelButton", nil))
                  style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)ez_duplicateItem:(EZFileItem *)item {
    [self ez_duplicateItems:@[item]];
}


/// Duplicates every item in place ("name copy.ext", then "name copy 2"
/// on collision, via the shared never-overwrite naming).
- (void)ez_duplicateItems:(NSArray<EZFileItem *> *)items {
    NSArray<EZFileItem *> *batch = [items copy];
    NSMutableArray<NSURL *> *escaping = [NSMutableArray array];
    for (EZFileItem *item in batch) {
        NSURL *parent = item.url.URLByDeletingLastPathComponent;
        if (item.url && [self ez_urlMayBeGatedContent:item.url] &&
            ![self ez_urlIsInsideLibraryRoots:parent])
            [escaping addObject:item.url];
    }
    if (escaping.count) {
        __weak typeof(self) weakGateSelf = self;
        BOOL gated = [[EZEntitlementManager shared]
            requireExportGateForFileURLs:escaping
                               presenter:self
                                 proceed:^{
            [weakGateSelf ez_duplicateItemsNow:batch];
        }];
        if (gated) return;
    }
    [self ez_duplicateItemsNow:batch];
}

- (void)ez_duplicateItemsNow:(NSArray<EZFileItem *> *)batch {
    __weak typeof(self) weakSelf = self;
    [self ez_runFileOperationWithTitle:
            NSLocalizedString(@"EZFileExplorer.Duplicate", @"Duplicate action")
        work:^NSError *(void (^reportProgress)(double, NSString *)) {
        NSError *firstError = nil;
        NSUInteger index = 0;
        for (EZFileItem *item in batch) {
            reportProgress(batch.count ? (double)index / (double)batch.count : 1,
                           item.name);
            index++;
            NSString *base = item.name.stringByDeletingPathExtension;
            NSString *ext = item.name.pathExtension;
            NSString *copyName = ext.length
                ? [NSString stringWithFormat:@"%@ copy.%@", base, ext]
                : [NSString stringWithFormat:@"%@ copy", base];
            NSURL *directory = item.url.URLByDeletingLastPathComponent;
            NSURL *destination = [EZFileExplorerViewController
                ez_uniqueURLForName:copyName inDirectory:directory];
            NSError *error = nil;
            if (![[NSFileManager defaultManager] copyItemAtURL:item.url
                                                         toURL:destination
                                                         error:&error] && !firstError) {
                firstError = error;
            }
        }
        return firstError;
    } completion:^(NSError *firstError) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (self.editing) [self setEditing:NO animated:YES];
        [self ez_reload];
        if (firstError) [self ez_presentError:firstError];
    }];
}

/// Copies items to the explorer clipboard. The Paste button then
/// appears in every writable folder's toolbar until the clipboard is
/// replaced; pasting keeps the clipboard so it can be pasted again.
- (void)ez_copyItems:(NSArray<EZFileItem *> *)items {
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (EZFileItem *item in items) [urls addObject:item.url];
    EZFileExplorerClipboardURLs = [urls copy];
    if (self.editing) [self setEditing:NO animated:YES];
    [self ez_setupToolbar];
    self.navigationController.toolbarHidden = self.toolbarItems.count == 0;
    [self ez_presentNotice:[NSString stringWithFormat:
        NSLocalizedString(@"EZFileExplorer.CopiedCount", @"Copied count notice"),
        (long)urls.count]];
}

- (void)ez_pasteTapped {
    if (!self.rootURL || self.readOnly || self.isTrashFolder) return;
    // Snapshot both inputs: the clipboard and the destination folder
    // must not change under the background batch.
    NSArray<NSURL *> *sources = [EZFileExplorerClipboardURLs copy] ?: @[];
    NSURL *destinationDirectory = self.rootURL;
    // Pasting gated library content into a non-library folder is
    // export by relocation: gate it before the copy lands somewhere
    // Share no longer classifies as gated.
    __weak typeof(self) weakGateSelf = self;
    if (![self ez_passExportGateForSourceURLs:sources
                       destinationDirectory:destinationDirectory
                                    proceed:^{
        [weakGateSelf ez_pasteSources:sources
                        toDirectory:destinationDirectory];
    }]) return;
    [self ez_pasteSources:sources toDirectory:destinationDirectory];
}

- (void)ez_pasteSources:(NSArray<NSURL *> *)sources
            toDirectory:(NSURL *)destinationDirectory {
    NSString *invalidDestinationMessage =
        NSLocalizedString(@"EZFileExplorer.InvalidDestination",
                          @"Folder into itself error");
    __weak typeof(self) weakSelf = self;
    [self ez_runFileOperationWithTitle:
            NSLocalizedString(@"EZFileExplorer.Paste", @"Paste button")
        work:^NSError *(void (^reportProgress)(double, NSString *)) {
        NSError *firstError = nil;
        NSUInteger index = 0;
        for (NSURL *source in sources) {
            reportProgress(sources.count ? (double)index / (double)sources.count : 1,
                           source.lastPathComponent);
            index++;
            // Never paste a folder into itself or its own subtree.
            if ([destinationDirectory.path isEqualToString:source.path] ||
                [destinationDirectory.path hasPrefix:[source.path stringByAppendingString:@"/"]]) {
                if (!firstError) {
                    firstError = [NSError errorWithDomain:NSCocoaErrorDomain
                                                     code:NSFileWriteInvalidFileNameError
                                                 userInfo:@{ NSLocalizedDescriptionKey:
                        invalidDestinationMessage }];
                }
                continue;
            }
            NSURL *destination = [EZFileExplorerViewController
                ez_uniqueURLForName:source.lastPathComponent
                        inDirectory:destinationDirectory];
            NSError *error = nil;
            if (![[NSFileManager defaultManager] copyItemAtURL:source
                                                         toURL:destination
                                                         error:&error] && !firstError) {
                firstError = error;
            }
        }
        return firstError;
    } completion:^(NSError *firstError) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self ez_reload];
        if (firstError) [self ez_presentError:firstError];
    }];
}

/// Moves items to a folder chosen in the styled folder picker.
/// Collisions get the shared " 2", " 3" suffix — never an overwrite —
/// and a renamed landing is reported like rename does.
- (void)ez_moveItems:(NSArray<EZFileItem *> *)items {
    if (!items.count || self.readOnly) return;
    NSMutableArray<EZFileItem *> *roots = [NSMutableArray array];
    for (EZFileItem *root in [self ez_buildAppRoots]) {
        // The trash has its own Move to Trash action; it is not a
        // general move destination.
        if (![root.url.path isEqualToString:[[self class] ez_trashURL].path]) {
            [roots addObject:root];
        }
    }
    NSMutableArray<NSURL *> *excluded = [NSMutableArray array];
    for (EZFileItem *item in items) {
        if (item.isDirectory) [excluded addObject:item.url];
    }
    EZFileExplorerFolderPickerViewController *picker =
        [[EZFileExplorerFolderPickerViewController alloc] init];
    picker.roots = roots;
    picker.excludedURLs = excluded;
    picker.sourceParentURL = self.rootURL;
    __weak typeof(self) weakSelf = self;
    picker.completion = ^(NSURL *destination) {
        __strong typeof(weakSelf) self = weakSelf;
        [self dismissViewControllerAnimated:YES completion:nil];
        if (!self || !destination) return;
        NSArray<EZFileItem *> *batch = [items copy];
        // Moving gated library content to a non-library folder is
        // export by relocation — gate it like Share. Moves staying
        // inside the library roots stay free.
        NSMutableArray<NSURL *> *sourceURLs = [NSMutableArray array];
        for (EZFileItem *item in batch) {
            if (item.url) [sourceURLs addObject:item.url];
        }
        __weak typeof(self) weakGateSelf = self;
        if (![self ez_passExportGateForSourceURLs:sourceURLs
                           destinationDirectory:destination
                                        proceed:^{
            [weakGateSelf ez_moveItemsNow:batch toDirectory:destination];
        }]) return;
        [self ez_moveItemsNow:batch toDirectory:destination];
    };
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:picker];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)ez_moveItemsNow:(NSArray<EZFileItem *> *)batch
            toDirectory:(NSURL *)destination {
    NSString *renamedFormat =
        NSLocalizedString(@"EZFileExplorer.MovedRenamedNotice",
                          @"Moved with suffix notice");
    __block NSString *renamedNotice = nil;
    __weak typeof(self) weakOpSelf = self;
    [self ez_runFileOperationWithTitle:
            NSLocalizedString(@"EZFileExplorer.Move", @"Move action")
        work:^NSError *(void (^reportProgress)(double, NSString *)) {
        NSError *firstError = nil;
        NSUInteger index = 0;
        for (EZFileItem *item in batch) {
            reportProgress(batch.count ? (double)index / (double)batch.count : 1,
                           item.name);
            index++;
            NSURL *parent = item.url.URLByDeletingLastPathComponent;
            if ([destination.path isEqualToString:parent.path]) continue;
            if ([destination.path isEqualToString:item.url.path] ||
                [destination.path hasPrefix:[item.url.path stringByAppendingString:@"/"]]) {
                continue;
            }
            NSURL *target = [EZFileExplorerViewController
                ez_uniqueURLForName:item.name inDirectory:destination];
            NSError *error = nil;
            if (![[NSFileManager defaultManager] moveItemAtURL:item.url
                                                         toURL:target
                                                         error:&error]) {
                if (!firstError) firstError = error;
                continue;
            }
            if (!renamedNotice &&
                ![target.lastPathComponent isEqualToString:item.name]) {
                renamedNotice = [NSString stringWithFormat:renamedFormat,
                    item.name, target.lastPathComponent];
            }
        }
        return firstError;
    } completion:^(NSError *firstError) {
        __strong typeof(weakOpSelf) self = weakOpSelf;
        if (!self) return;
        if (self.editing) [self setEditing:NO animated:YES];
        [self ez_reload];
        if (firstError) {
            [self ez_presentError:firstError];
        } else if (renamedNotice) {
            [self ez_presentNotice:renamedNotice];
        }
    }];
}

/// Moves one URL into the trash folder under a unique name. The
/// caller handles presentation (alerts, reloads) so batch operations
/// can move many items and report once.
- (BOOL)ez_moveURLToTrash:(NSURL *)url error:(NSError **)error {
    NSURL *trash = [[self class] ez_trashURL];
    [[NSFileManager defaultManager] createDirectoryAtURL:trash
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];
    NSURL *destination = [self ez_uniqueURLForName:url.lastPathComponent
                                       inDirectory:trash];
    return [[NSFileManager defaultManager] moveItemAtURL:url
                                                   toURL:destination
                                                   error:error];
}

- (void)ez_moveItemToTrash:(EZFileItem *)item {
    // Already inside the trash? Permanent deletion is a separate,
    // confirmed action that only exists in the Trash folder (P1) — a
    // plain "move to trash" from here would be a no-op move onto
    // itself, so don't offer it there.
    NSString *trashPath = [[self class] ez_trashURL].path;
    BOOL insideTrash = [item.url.path isEqualToString:trashPath] ||
        [item.url.path hasPrefix:[trashPath stringByAppendingString:@"/"]];
    if (insideTrash) return;
    NSError *error = nil;
    if (![self ez_moveURLToTrash:item.url error:&error]) {
        [self ez_presentError:error];
        return;
    }
    [self ez_reload];
}

#pragma mark - Toolbar (create / import / empty trash)

- (void)ez_setupToolbar {
    NSMutableArray<UIBarButtonItem *> *items = [NSMutableArray array];
    if (self.isTrashFolder) {
        if (!self.readOnly) {
            UIBarButtonItem *empty = [[UIBarButtonItem alloc]
                initWithTitle:NSLocalizedString(@"EZFileExplorer.EmptyTrash",
                                                NSLocalizedString(@"EZFileExplorer.EmptyTrashButton", nil))
                        style:UIBarButtonItemStylePlain
                       target:self
                       action:@selector(ez_emptyTrashTapped)];
            empty.tintColor = [UIColor systemRedColor];
            [items addObject:[[UIBarButtonItem alloc]
                initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                     target:nil action:nil]];
            [items addObject:empty];
        }
    } else if (!self.readOnly) {
        self.addButtonItem = [[UIBarButtonItem alloc]
            initWithImage:[UIImage systemImageNamed:@"plus"]
                    style:UIBarButtonItemStylePlain
                   target:self
                   action:@selector(ez_addTapped)];
        self.addButtonItem.accessibilityLabel =
            NSLocalizedString(@"EZFileExplorer.Add", @"Add button");
        [items addObject:self.addButtonItem];
        NSUInteger clipboardCount = EZFileExplorerClipboardURLs.count;
        if (clipboardCount) {
            NSString *pasteTitle = clipboardCount == 1
                ? NSLocalizedString(@"EZFileExplorer.Paste", @"Paste button")
                : [NSString stringWithFormat:
                    NSLocalizedString(@"EZFileExplorer.PasteCount", @"Paste count button"),
                    (long)clipboardCount];
            self.pasteButtonItem = [[UIBarButtonItem alloc]
                initWithTitle:pasteTitle
                        style:UIBarButtonItemStylePlain
                       target:self
                       action:@selector(ez_pasteTapped)];
            self.pasteButtonItem.enabled = !EZFileExplorerFileOperationInFlight;
            [items addObject:[[UIBarButtonItem alloc]
                initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                     target:nil action:nil]];
            [items addObject:self.pasteButtonItem];
        }
    }
    self.toolbarItems = items;
}

- (void)ez_addTapped {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:nil message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.NewFolder", @"New folder")
                  style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *a) { [self ez_newFolder]; }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.NewTextFile", @"New text file")
                  style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *a) { [self ez_newTextFile]; }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.ImportFiles", @"Import files")
                  style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *a) { [self ez_importFiles]; }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Cancel", NSLocalizedString(@"EZFileExplorer.CancelButton", nil))
                  style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.barButtonItem = self.addButtonItem;
    [self presentViewController:sheet animated:YES completion:nil];
}

/// Shared name prompt for New Folder / New Text File. The handler gets
/// the trimmed name (non-empty — the Create action stays disabled
/// until the field has text? No: alerts can't easily gate on text
/// without a text-change hookup, so an empty submission simply
/// defaults to the suggested name).
- (void)ez_promptForNameWithTitle:(NSString *)title
                    suggestedName:(NSString *)suggestedName
                          handler:(void (^)(NSString *name))handler {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title message:nil
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        EZInstallKeyboardDoneBar(textField);
        textField.text = suggestedName;
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Create", @"Create button")
                  style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *a) {
        NSString *name = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!name.length) name = suggestedName;
        if ([name containsString:@"/"]) {
            [self ez_presentErrorWithMessage:
                NSLocalizedString(@"EZFileExplorer.InvalidName",
                                  @"Name contains a slash")];
            return;
        }
        handler(name);
    }]];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Cancel", NSLocalizedString(@"EZFileExplorer.CancelButton", nil))
                  style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)ez_newFolder {
    [self ez_promptForNameWithTitle:NSLocalizedString(@"EZFileExplorer.NewFolder",
                                                      @"New folder")
                      suggestedName:NSLocalizedString(@"EZFileExplorer.UntitledFolder",
                                                      @"Untitled folder name")
                            handler:^(NSString *name) {
        NSURL *destination = [self ez_uniqueURLForName:name inDirectory:self.rootURL];
        NSError *error = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtURL:destination
                                      withIntermediateDirectories:NO
                                                       attributes:nil
                                                            error:&error]) {
            [self ez_presentError:error];
            return;
        }
        if (![destination.lastPathComponent isEqualToString:name]) {
            [self ez_presentNotice:[NSString stringWithFormat:
                NSLocalizedString(@"EZFileExplorer.CreatedNotice",
                                  @"Created with suffix notice"),
                name, destination.lastPathComponent]];
        }
        [self ez_reload];
    }];
}

- (void)ez_newTextFile {
    [self ez_promptForNameWithTitle:NSLocalizedString(@"EZFileExplorer.NewTextFile",
                                                      @"New text file")
                      suggestedName:NSLocalizedString(@"EZFileExplorer.UntitledFile",
                                                      @"Untitled file name")
                            handler:^(NSString *name) {
        NSURL *destination = [self ez_uniqueURLForName:name inDirectory:self.rootURL];
        if (![[NSFileManager defaultManager] createFileAtPath:destination.path
                                                     contents:[NSData data]
                                                   attributes:nil]) {
            [self ez_presentError:nil];
            return;
        }
        [self ez_reload];
        // Straight into the editor — creating an empty text file and
        // then hunting for it in the list would be a two-step chore.
        EZTextFileEditorViewController *editor =
            [[EZTextFileEditorViewController alloc] initWithFileURL:destination
                                                           readOnly:NO];
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:editor];
        [self presentViewController:nav animated:YES completion:nil];
    }];
}

- (void)ez_importFiles {
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSString *firstWanted = nil, *firstActual = nil;
    NSError *firstError = nil;
    for (NSURL *source in urls) {
        NSURL *destination = [self ez_uniqueURLForName:source.lastPathComponent
                                           inDirectory:self.rootURL];
        NSError *error = nil;
        if ([[NSFileManager defaultManager] copyItemAtURL:source
                                                    toURL:destination
                                                    error:&error]) {
            if (!firstWanted &&
                ![destination.lastPathComponent isEqualToString:source.lastPathComponent]) {
                firstWanted = source.lastPathComponent;
                firstActual = destination.lastPathComponent;
            }
        } else if (!firstError) {
            firstError = error;
        }
    }
    [self ez_reload];
    if (firstError) {
        [self ez_presentError:firstError];
    } else if (firstWanted) {
        [self ez_presentNotice:[NSString stringWithFormat:
            NSLocalizedString(@"EZFileExplorer.RenamedNotice",
                              @"Renamed with suffix notice"),
            firstWanted, firstActual]];
    }
}

#pragma mark - Trash folder actions

- (void)ez_restoreItem:(EZFileItem *)item {
    // Restoring gated content lands it in Documents, outside the
    // library roots — export by relocation, gated like Share. The
    // entitlement manager's manifest match decides; the user's own
    // trashed files restore freely.
    NSURL *docs = [[self class] ez_documentsURL];
    __weak typeof(self) weakGateSelf = self;
    if (![self ez_passExportGateForSourceURLs:(item.url ? @[item.url] : @[])
                       destinationDirectory:docs
                                    proceed:^{
        [weakGateSelf ez_restoreItemNow:item];
    }]) return;
    [self ez_restoreItemNow:item];
}

- (void)ez_restoreItemNow:(EZFileItem *)item {
    // There is deliberately no restore manifest, so "restore" lands the
    // item back in Documents — and the notice says exactly that, with
    // the final name, rather than pretending the original spot is known.
    NSURL *docs = [[self class] ez_documentsURL];
    NSURL *destination = [self ez_uniqueURLForName:item.name inDirectory:docs];
    NSError *error = nil;
    if (![[NSFileManager defaultManager] moveItemAtURL:item.url
                                                 toURL:destination
                                                 error:&error]) {
        [self ez_presentError:error];
        return;
    }
    [self ez_reload];
    [self ez_presentNotice:[NSString stringWithFormat:
        NSLocalizedString(@"EZFileExplorer.RestoredNotice", @"Restored notice"),
        destination.lastPathComponent]];
}

- (void)ez_deletePermanentlyItem:(EZFileItem *)item {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZFileExplorer.DeletePermanently",
                                                   @"Delete permanently title")
                         message:[NSString stringWithFormat:
            NSLocalizedString(@"EZFileExplorer.DeleteForeverMessage",
                              @"Delete forever body"), item.displayName]
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Cancel", NSLocalizedString(@"EZFileExplorer.CancelButton", nil))
                  style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Delete", @"Delete button")
                  style:UIAlertActionStyleDestructive
                handler:^(__unused UIAlertAction *a) {
        NSError *error = nil;
        if (![[NSFileManager defaultManager] removeItemAtURL:item.url error:&error]) {
            [self ez_presentError:error];
            return;
        }
        [self ez_reload];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)ez_emptyTrashTapped {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZFileExplorer.EmptyTrash",
                                                   NSLocalizedString(@"EZFileExplorer.EmptyTrashTitle", nil))
                         message:NSLocalizedString(@"EZFileExplorer.EmptyTrashMessage",
                                                   NSLocalizedString(@"EZFileExplorer.EmptyTrashBody", nil))
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Cancel", NSLocalizedString(@"EZFileExplorer.CancelButton", nil))
                  style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.EmptyTrash",
                                          NSLocalizedString(@"EZFileExplorer.EmptyTrashButton", nil))
                  style:UIAlertActionStyleDestructive
                handler:^(__unused UIAlertAction *a) {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSError *firstError = nil;
        for (NSURL *child in [fm contentsOfDirectoryAtURL:self.rootURL
                               includingPropertiesForKeys:nil
                                                  options:0
                                                    error:nil]) {
            NSError *error = nil;
            if (![fm removeItemAtURL:child error:&error] && !firstError) {
                firstError = error;
            }
        }
        [self ez_reload];
        if (firstError) [self ez_presentError:firstError];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Multi-select (P2)

- (void)ez_selectTapped {
    [self setEditing:!self.editing animated:YES];
}

- (void)setEditing:(BOOL)editing animated:(BOOL)animated {
    [super setEditing:editing animated:animated];
    [self.tableView setEditing:editing animated:animated];
    self.selectButtonItem.title = editing
        ? NSLocalizedString(@"EZFileExplorer.Done", @"Done button")
        : NSLocalizedString(@"EZFileExplorer.Select", NSLocalizedString(@"EZFileExplorer.SelectButton", nil));
    if (editing) {
        [self ez_setupSelectionToolbar];
    } else {
        for (NSIndexPath *path in self.tableView.indexPathsForSelectedRows ?: @[]) {
            [self.tableView deselectRowAtIndexPath:path animated:NO];
        }
        [self ez_setupToolbar];
    }
    [self ez_updateSelectionState];
}

- (void)ez_setupSelectionToolbar {
    if (!self.selectionCountItem) {
        self.selectionCountLabel = [[UILabel alloc] init];
        self.selectionCountLabel.adjustsFontSizeToFitWidth = YES;
        self.selectionCountLabel.minimumScaleFactor = 0.5;
        self.selectionCountLabel.font =
            [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        self.selectionCountLabel.textColor = [EZTheme secondaryTextColor];
        self.selectionCountItem = [[UIBarButtonItem alloc]
            initWithCustomView:self.selectionCountLabel];
        self.duplicateSelectionItem = [[UIBarButtonItem alloc]
            initWithImage:[UIImage systemImageNamed:@"plus.square.on.square"]
                    style:UIBarButtonItemStylePlain
                   target:self action:@selector(ez_duplicateSelectionTapped)];
        self.duplicateSelectionItem.accessibilityLabel =
            NSLocalizedString(@"EZFileExplorer.Duplicate", @"Duplicate action");
        self.clipboardSelectionItem = [[UIBarButtonItem alloc]
            initWithImage:[UIImage systemImageNamed:@"doc.on.doc"]
                    style:UIBarButtonItemStylePlain
                   target:self action:@selector(ez_copySelectionTapped)];
        self.clipboardSelectionItem.accessibilityLabel =
            NSLocalizedString(@"EZFileExplorer.Copy", @"Copy action");
        self.moveSelectionItem = [[UIBarButtonItem alloc]
            initWithImage:[UIImage systemImageNamed:@"folder"]
                    style:UIBarButtonItemStylePlain
                   target:self action:@selector(ez_moveSelectionTapped)];
        self.moveSelectionItem.accessibilityLabel =
            NSLocalizedString(@"EZFileExplorer.Move", @"Move action");
        self.createZipItem = [[UIBarButtonItem alloc]
            initWithTitle:NSLocalizedString(@"EZFileExplorer.CreateZIP", @"Create ZIP")
                    style:UIBarButtonItemStylePlain
                   target:self action:@selector(ez_createZIPTapped)];
        self.extractItem = [[UIBarButtonItem alloc]
            initWithTitle:NSLocalizedString(@"EZFileExplorer.Extract", @"Extract")
                    style:UIBarButtonItemStylePlain
                   target:self action:@selector(ez_extractSelectionTapped)];
        self.shareSelectionItem = [[UIBarButtonItem alloc]
            initWithImage:[UIImage systemImageNamed:@"square.and.arrow.up"]
                    style:UIBarButtonItemStylePlain
                   target:self action:@selector(ez_shareSelectionTapped)];
        self.shareSelectionItem.accessibilityLabel =
            NSLocalizedString(@"EZFileExplorer.Share", @"Share action");
        self.trashSelectionItem = [[UIBarButtonItem alloc]
            initWithImage:[UIImage systemImageNamed:@"trash"]
                    style:UIBarButtonItemStylePlain
                   target:self action:@selector(ez_trashSelectionTapped)];
        self.trashSelectionItem.accessibilityLabel =
            NSLocalizedString(@"EZFileExplorer.MoveToTrash", @"Move to trash action");
        self.restoreSelectionItem = [[UIBarButtonItem alloc]
            initWithTitle:NSLocalizedString(@"EZFileExplorer.Restore", @"Restore action")
                    style:UIBarButtonItemStylePlain
                   target:self action:@selector(ez_restoreSelectionTapped)];
        self.deleteSelectionItem = [[UIBarButtonItem alloc]
            initWithTitle:NSLocalizedString(@"EZFileExplorer.DeletePermanently",
                                            @"Delete permanently action")
                    style:UIBarButtonItemStylePlain
                   target:self action:@selector(ez_deleteSelectionTapped)];
        self.deleteSelectionItem.tintColor = [UIColor systemRedColor];
    }
    UIBarButtonItem *flex = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                             target:nil action:nil];
    if (self.isTrashFolder) {
        self.toolbarItems = @[self.selectionCountItem, flex,
                              self.clipboardSelectionItem, self.moveSelectionItem,
                              self.restoreSelectionItem, self.deleteSelectionItem];
    } else {
        self.toolbarItems = @[self.selectionCountItem, flex,
                              self.duplicateSelectionItem, self.clipboardSelectionItem,
                              self.moveSelectionItem,
                              self.createZipItem, self.extractItem,
                              self.shareSelectionItem, self.trashSelectionItem];
    }
}

- (NSArray<EZFileItem *> *)ez_selectedItems {
    NSMutableArray<EZFileItem *> *selected = [NSMutableArray array];
    NSArray<NSIndexPath *> *paths = [self.tableView.indexPathsForSelectedRows
        sortedArrayUsingComparator:^NSComparisonResult(NSIndexPath *a, NSIndexPath *b) {
            return a.row < b.row ? NSOrderedAscending : NSOrderedDescending;
        }];
    for (NSIndexPath *path in paths ?: @[]) {
        if (path.row < (NSInteger)self.items.count) {
            [selected addObject:self.items[(NSUInteger)path.row]];
        }
    }
    return selected;
}

- (void)ez_updateSelectionState {
    if (!self.editing) return;
    NSArray<EZFileItem *> *selected = [self ez_selectedItems];
    NSUInteger count = selected.count;
    self.selectionCountLabel.text = [NSString stringWithFormat:
        NSLocalizedString(@"EZFileExplorer.SelectedCount", @"Selected count"),
        (long)count];
    [self.selectionCountLabel sizeToFit];
    BOOL any = count > 0;
    BOOL anyExtractable = NO;
    for (EZFileItem *item in selected) {
        if ([item isZipArchive] || [item isTarArchive] ||
            [item isDebPackage] || [item isUnsupportedArchive]) {
            anyExtractable = YES;
            break;
        }
    }
    self.duplicateSelectionItem.enabled = any && !EZFileExplorerFileOperationInFlight;
    self.clipboardSelectionItem.enabled = any;
    self.moveSelectionItem.enabled = any && !EZFileExplorerFileOperationInFlight;
    self.createZipItem.enabled = any && !EZFileExplorerFileOperationInFlight;
    self.extractItem.enabled = anyExtractable && !EZFileExplorerFileOperationInFlight;
    self.shareSelectionItem.enabled = any;
    self.trashSelectionItem.enabled = any && !EZFileExplorerFileOperationInFlight;
    self.restoreSelectionItem.enabled = any && !EZFileExplorerFileOperationInFlight;
    self.deleteSelectionItem.enabled = any && !EZFileExplorerFileOperationInFlight;
}

- (void)ez_duplicateSelectionTapped {
    NSArray<EZFileItem *> *selected = [self ez_selectedItems];
    if (selected.count) [self ez_duplicateItems:selected];
}

- (void)ez_copySelectionTapped {
    NSArray<EZFileItem *> *selected = [self ez_selectedItems];
    if (selected.count) [self ez_copyItems:selected];
}

- (void)ez_moveSelectionTapped {
    NSArray<EZFileItem *> *selected = [self ez_selectedItems];
    if (selected.count) [self ez_moveItems:selected];
}

- (void)ez_createZIPTapped {
    NSArray<EZFileItem *> *selected = [self ez_selectedItems];
    if (!selected.count) return;
    // A ZIP of the EZMusic / EZSounds folder is the same export Share
    // gates: the archive lands in the browsed folder, so zipping from
    // the parent folder would put the whole library in Documents and
    // share it straight past the paywall. Gate the selection first.
    __weak typeof(self) weakSelf = self;
    // Proceed goes to ez_createZIPNow:, never back into this method:
    // re-entering here re-ran the async gate, which re-ran
    // check_export forever and the name prompt never appeared.
    if (![self ez_passExportGateForItems:selected
                                 proceed:^{
        [weakSelf ez_createZIPNow:selected];
    }]) return;
    [self ez_createZIPNow:selected];
}

- (void)ez_createZIPNow:(NSArray<EZFileItem *> *)selected {
    [self ez_promptForNameWithTitle:NSLocalizedString(@"EZFileExplorer.CreateZIP",
                                                      @"Create ZIP")
                      suggestedName:NSLocalizedString(@"EZFileExplorer.ArchiveName",
                                                      @"Default archive name")
                            handler:^(NSString *name) {
        if (![name.pathExtension.lowercaseString isEqualToString:@"zip"]) {
            name = [name stringByAppendingPathExtension:@"zip"];
        }
        NSURL *destination = [self ez_uniqueURLForName:name inDirectory:self.rootURL];
        NSMutableArray<NSURL *> *urls = [NSMutableArray array];
        for (EZFileItem *item in selected) [urls addObject:item.url];
        [self ez_showProgressWithTitle:
            NSLocalizedString(@"EZFileExplorer.CreatingZIP", @"Creating ZIP progress")];
        __weak typeof(self) weakSelf = self;
        [[EZArchiveService sharedService]
            createZIPAtURL:destination
              fromItemURLs:urls
                  progress:^(double fraction, NSString *entry) {
            [weakSelf ez_updateProgress:fraction entry:entry];
        } completion:^(BOOL success, NSError *error) {
            __strong typeof(weakSelf) self = weakSelf;
            [self ez_hideProgress];
            if (!success && error.code != EZArchiveServiceErrorCancelled) {
                [self ez_presentErrorWithMessage:
                    NSLocalizedString(@"EZFileExplorer.CreateZIPFailed",
                                      @"Create ZIP failed")];
                return;
            }
            // Success — and cancellation, whose partial ZIP the service
            // already deleted — both just leave a refreshed listing.
            [self setEditing:NO animated:YES];
            [self ez_reload];
        }];
    }];
}

- (void)ez_extractSelectionTapped {
    NSMutableArray<EZFileItem *> *archives = [NSMutableArray array];
    EZFileItem *firstUnsupported = nil;
    for (EZFileItem *item in [self ez_selectedItems]) {
        if ([item isZipArchive] || [item isTarArchive] || [item isDebPackage]) {
            [archives addObject:item];
        } else if ([item isUnsupportedArchive] && !firstUnsupported) {
            firstUnsupported = item;
        }
    }
    if (!archives.count && !firstUnsupported) return;
    __weak typeof(self) weakSelf = self;
    void (^finish)(void) = ^{
        [weakSelf setEditing:NO animated:YES];
        [weakSelf ez_reload];
        if (firstUnsupported) {
            [weakSelf ez_presentUnsupportedExplanationForItem:firstUnsupported
                compressionName:[weakSelf ez_compressionNameForItem:firstUnsupported]];
        }
    };
    if (archives.count) {
        [self ez_extractArchives:archives then:finish];
    } else {
        finish();
    }
}

/// Extracts each archive into its own folder next to it ("Name", with
/// the usual never-overwrite suffixing), one at a time — password
/// prompts and progress stay per-archive so a failure is attributable
/// to the archive that caused it. The chain stops at the first hard
/// failure; skipped-entry reports accumulate and are summarized once
/// at the end.
- (void)ez_extractArchives:(NSArray<EZFileItem *> *)archives
                      then:(void (^)(void))done {
    [self ez_extractNextArchive:[archives mutableCopy]
                       skipped:[NSMutableArray array]
                          then:done];
}

- (void)ez_extractNextArchive:(NSMutableArray<EZFileItem *> *)queue
                      skipped:(NSMutableArray<NSString *> *)skipped
                         then:(void (^)(void))done {
    EZFileItem *item = queue.firstObject;
    if (!item) {
        if (skipped.count) {
            NSString *list = [[skipped subarrayWithRange:
                NSMakeRange(0, MIN(skipped.count, (NSUInteger)5))]
                componentsJoinedByString:@"\n"];
            [self ez_presentNotice:[NSString stringWithFormat:@"%@\n%@",
                [NSString stringWithFormat:
                    NSLocalizedString(@"EZFileExplorer.ExtractSkipped",
                                      @"Skipped entries summary"),
                    (long)skipped.count],
                list]];
        }
        if (done) done();
        return;
    }
    [queue removeObjectAtIndex:0];
    // Double extensions first: "backup.tar.gz" extracts to "backup",
    // not "backup.tar" (stringByDeletingPathExtension strips one).
    NSString *base = item.name;
    if ([base.lowercaseString hasSuffix:@".tar.gz"]) {
        base = base.stringByDeletingPathExtension.stringByDeletingPathExtension;
    } else {
        base = base.stringByDeletingPathExtension;
    }
    NSURL *destination = [self ez_uniqueURLForName:base inDirectory:self.rootURL];
    if ([EZArchiveService archiveRequiresPassword:item.url]) {
        [self ez_promptForPasswordForItem:item
                                    then:^(NSString *password) {
            if (!password) { // cancelled: skip this archive, keep going
                [self ez_extractNextArchive:queue skipped:skipped then:done];
                return;
            }
            if (![EZArchiveService isPasswordValid:password forArchiveAtURL:item.url]) {
                [self ez_presentErrorWithMessage:
                    NSLocalizedString(@"EZFileExplorer.WrongPassword",
                                      NSLocalizedString(@"EZFileExplorer.WrongPasswordMessage", nil))];
                if (done) done();
                return;
            }
            [self ez_runExtractionOfItem:item
                            toDirectory:destination
                               password:password
                                  queue:queue
                                skipped:skipped
                                   then:done];
        }];
        return;
    }
    [self ez_runExtractionOfItem:item
                    toDirectory:destination
                       password:nil
                          queue:queue
                        skipped:skipped
                           then:done];
}

- (void)ez_runExtractionOfItem:(EZFileItem *)item
                 toDirectory:(NSURL *)destination
                    password:(nullable NSString *)password
                       queue:(NSMutableArray<EZFileItem *> *)queue
                     skipped:(NSMutableArray<NSString *> *)skipped
                        then:(void (^)(void))done {
    [self ez_showProgressWithTitle:
        NSLocalizedString(@"EZFileExplorer.Extracting", @"Extracting progress")];
    __weak typeof(self) weakSelf = self;
    EZArchiveProgressBlock progressBlock = ^(double fraction, NSString *entry) {
        [weakSelf ez_updateProgress:fraction entry:entry];
    };
    EZArchiveExtractCompletion completionBlock =
        ^(BOOL success, NSArray<NSString *> *entrySkipped, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        [self ez_hideProgress];
        if (!success) {
            // The folder was created for this extraction — remove the
            // partial output so a failed extract leaves no debris that
            // looks like a result.
            [[NSFileManager defaultManager] removeItemAtURL:destination error:nil];
            if (error.code == EZArchiveServiceErrorCancelled) {
                // The user asked for this stop; nothing to report.
            } else if (error.code == EZArchiveServiceErrorUnsupportedCompression) {
                NSString *format = error.userInfo[EZArchiveServiceCompressionFormatKey]
                    ?: [self ez_compressionNameForItem:item];
                [self ez_presentUnsupportedExplanationForItem:item
                                              compressionName:format];
            } else {
                [self ez_presentErrorWithMessage:[NSString stringWithFormat:
                    NSLocalizedString(@"EZFileExplorer.ExtractFailed",
                                      NSLocalizedString(@"EZFileExplorer.ExtractFailedMessage", nil)),
                    item.displayName]];
            }
            if (done) done();
            return;
        }
        [skipped addObjectsFromArray:entrySkipped];
        [self ez_extractNextArchive:queue skipped:skipped then:done];
    };
    EZArchiveService *service = [EZArchiveService sharedService];
    if ([item isDebPackage]) {
        [service extractDebAtURL:item.url
                   toDirectory:destination
                      progress:progressBlock
                    completion:completionBlock];
    } else if ([item isTarArchive]) {
        [service extractTarAtURL:item.url
                   toDirectory:destination
                      progress:progressBlock
                    completion:completionBlock];
    } else {
        [service extractZIPAtURL:item.url
                   toDirectory:destination
                      password:password
                      progress:progressBlock
                    completion:completionBlock];
    }
}

- (void)ez_promptForPasswordForItem:(EZFileItem *)item
                               then:(void (^)(NSString *_Nullable password))next {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZFileExplorer.PasswordTitle",
                                                   NSLocalizedString(@"EZFileExplorer.PasswordPromptTitle", nil))
                         message:[NSString stringWithFormat:
            NSLocalizedString(@"EZFileExplorer.PasswordMessage",
                              NSLocalizedString(@"EZFileExplorer.PasswordPromptBody", nil)), item.displayName]
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        EZInstallKeyboardDoneBar(textField);
        textField.secureTextEntry = YES;
        textField.placeholder = NSLocalizedString(@"EZFileExplorer.PasswordPlaceholder",
                                                  NSLocalizedString(@"EZFileExplorer.PasswordFieldPlaceholder", nil));
    }];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Cancel", NSLocalizedString(@"EZFileExplorer.CancelButton", nil))
                  style:UIAlertActionStyleCancel
                handler:^(__unused UIAlertAction *a) { next(nil); }]];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Unlock", @"Unlock button")
                  style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *a) {
        next(alert.textFields.firstObject.text ?: @"");
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)ez_shareSelectionTapped {
    NSArray<EZFileItem *> *selected = [self ez_selectedItems];
    __weak typeof(self) weakSelf = self;
    if (![self ez_passExportGateForItems:selected proceed:^{ [weakSelf ez_shareSelectionNow]; }]) return;
    [self ez_shareSelectionNow];
}

- (void)ez_shareSelectionNow {
    NSMutableArray *items = [NSMutableArray array];
    for (EZFileItem *item in [self ez_selectedItems]) {
        id shareItem = EZShareItemForFilePath(item.url.path);
        if (shareItem) [items addObject:shareItem];
    }
    if (!items.count) return;
    UIActivityViewController *avc = [[UIActivityViewController alloc]
        initWithActivityItems:items applicationActivities:nil];
    if (avc.popoverPresentationController) {
        avc.popoverPresentationController.sourceView = self.view;
        avc.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX(self.view.bounds),
                       CGRectGetMaxY(self.view.bounds) - 60, 1, 1);
    }
    [self presentViewController:avc animated:YES completion:nil];
}

- (void)ez_trashSelectionTapped {
    NSError *firstError = nil;
    for (EZFileItem *item in [self ez_selectedItems]) {
        NSError *error = nil;
        if (![self ez_moveURLToTrash:item.url error:&error] && !firstError) {
            firstError = error;
        }
    }
    [self setEditing:NO animated:YES];
    [self ez_reload];
    if (firstError) [self ez_presentError:firstError];
}

- (void)ez_restoreSelectionTapped {
    NSArray<EZFileItem *> *selected = [self ez_selectedItems];
    NSURL *docs = [[self class] ez_documentsURL];
    NSMutableArray<NSURL *> *sourceURLs = [NSMutableArray array];
    for (EZFileItem *item in selected) {
        if (item.url) [sourceURLs addObject:item.url];
    }
    __weak typeof(self) weakGateSelf = self;
    if (![self ez_passExportGateForSourceURLs:sourceURLs
                       destinationDirectory:docs
                                    proceed:^{
        [weakGateSelf ez_restoreItemsNow:selected];
    }]) return;
    [self ez_restoreItemsNow:selected];
}

- (void)ez_restoreItemsNow:(NSArray<EZFileItem *> *)selected {
    NSURL *docs = [[self class] ez_documentsURL];
    NSError *firstError = nil;
    for (EZFileItem *item in selected) {
        NSURL *destination = [self ez_uniqueURLForName:item.name inDirectory:docs];
        NSError *error = nil;
        if (![[NSFileManager defaultManager] moveItemAtURL:item.url
                                                     toURL:destination
                                                     error:&error] && !firstError) {
            firstError = error;
        }
    }
    [self setEditing:NO animated:YES];
    [self ez_reload];
    if (firstError) [self ez_presentError:firstError];
}

- (void)ez_deleteSelectionTapped {
    NSArray<EZFileItem *> *selected = [self ez_selectedItems];
    if (!selected.count) return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZFileExplorer.DeletePermanently",
                                                   @"Delete permanently title")
                         message:[NSString stringWithFormat:
            NSLocalizedString(@"EZFileExplorer.DeleteMultipleMessage",
                              @"Delete multiple body"), (long)selected.count]
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Cancel", NSLocalizedString(@"EZFileExplorer.CancelButton", nil))
                  style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.Delete", @"Delete button")
                  style:UIAlertActionStyleDestructive
                handler:^(__unused UIAlertAction *a) {
        NSError *firstError = nil;
        for (EZFileItem *item in selected) {
            NSError *error = nil;
            if (![[NSFileManager defaultManager] removeItemAtURL:item.url
                                                            error:&error] && !firstError) {
                firstError = error;
            }
        }
        [self setEditing:NO animated:YES];
        [self ez_reload];
        if (firstError) [self ez_presentError:firstError];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Progress overlay

/// A small modal progress card (dim + centered panel). Archive work is
/// usually seconds, but a multi-hundred-MB ZIP without feedback reads
/// as a hang — and a hang reads as a bug.
- (void)ez_showProgressWithTitle:(NSString *)title {
    [self ez_showProgressWithTitle:title showsCancel:YES];
}

- (void)ez_showProgressWithTitle:(NSString *)title showsCancel:(BOOL)showsCancel {
    [self ez_hideProgress];
    UIView *overlay = [[UIView alloc] init];
    overlay.translatesAutoresizingMaskIntoConstraints = NO;
    overlay.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.35];

    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [EZTheme cardColor];
    card.layer.cornerRadius = 14;

    self.progressTitleLabel = [[UILabel alloc] init];
    self.progressTitleLabel.adjustsFontSizeToFitWidth = YES;
    self.progressTitleLabel.minimumScaleFactor = 0.5;
    self.progressTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.progressTitleLabel.font =
        [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    self.progressTitleLabel.text = title;
    self.progressTitleLabel.textAlignment = NSTextAlignmentCenter;
    self.progressTitleLabel.textColor = [EZTheme primaryTextColor];

    self.progressEntryLabel = [[UILabel alloc] init];
    self.progressEntryLabel.adjustsFontSizeToFitWidth = YES;
    self.progressEntryLabel.minimumScaleFactor = 0.5;
    self.progressEntryLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.progressEntryLabel.font =
        [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.progressEntryLabel.textColor = [EZTheme secondaryTextColor];
    self.progressEntryLabel.textAlignment = NSTextAlignmentCenter;
    self.progressEntryLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

    self.progressBar = [[UIProgressView alloc]
        initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.progressBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.progressBar.progressTintColor = [EZTheme goldColor];
    self.progressBar.trackTintColor = [EZTheme hairlineColor];
    self.progressBar.progress = 0;

    // Long operations can be cancelled (plan safety rail) — the
    // service stops at the next chunk/entry boundary and its
    // completion dismisses this card.
    self.progressCancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.progressCancelButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.progressCancelButton setTitle:NSLocalizedString(@"EZFileExplorer.Cancel",
                                                          NSLocalizedString(@"EZFileExplorer.CancelButton", nil))
                               forState:UIControlStateNormal];
    [self.progressCancelButton addTarget:self
                                  action:@selector(ez_cancelOperationTapped)
                        forControlEvents:UIControlEventTouchUpInside];

    self.progressCancelButton.hidden = !showsCancel;
    [card addSubview:self.progressTitleLabel];
    [card addSubview:self.progressEntryLabel];
    [card addSubview:self.progressBar];
    if (showsCancel) [card addSubview:self.progressCancelButton];
    [overlay addSubview:card];
    [self.view addSubview:overlay];
    [NSLayoutConstraint activateConstraints:@[
        [overlay.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [overlay.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [overlay.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [overlay.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [card.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:270],
        [self.progressTitleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:18],
        [self.progressTitleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [self.progressTitleLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [self.progressBar.topAnchor constraintEqualToAnchor:self.progressTitleLabel.bottomAnchor constant:14],
        [self.progressBar.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [self.progressBar.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [self.progressEntryLabel.topAnchor constraintEqualToAnchor:self.progressBar.bottomAnchor constant:10],
        [self.progressEntryLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [self.progressEntryLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
    ]];
    if (showsCancel) {
        [NSLayoutConstraint activateConstraints:@[
            [self.progressCancelButton.topAnchor constraintEqualToAnchor:self.progressEntryLabel.bottomAnchor constant:6],
            [self.progressCancelButton.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
            [self.progressCancelButton.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
        ]];
    } else {
        [self.progressEntryLabel.bottomAnchor
            constraintEqualToAnchor:card.bottomAnchor constant:-18].active = YES;
    }
    self.progressOverlay = overlay;
}

- (void)ez_cancelOperationTapped {
    self.progressCancelButton.enabled = NO;
    [[EZArchiveService sharedService] cancelCurrentOperation];
}

- (void)ez_updateProgress:(double)fraction entry:(NSString *)entry {
    if (!self.progressOverlay) return;
    self.progressBar.progress = (float)fraction;
    self.progressEntryLabel.text = entry;
}

- (void)ez_hideProgress {
    [self.progressOverlay removeFromSuperview];
    self.progressOverlay = nil;
    self.progressBar = nil;
    self.progressTitleLabel = nil;
    self.progressEntryLabel = nil;
    self.progressCancelButton = nil;
}

#pragma mark - Alerts

/// Batch completions can land after the user navigated away from the
/// originating folder; presenting from a covered VC is dropped by UIKit
/// with only a console warning, so results (especially partial-failure
/// errors) must go to whatever is actually on screen.
- (UIViewController *)ez_alertPresenter {
    UIViewController *presenter = self.view.window ? self : self.navigationController.topViewController;
    if (!presenter) presenter = self;
    while (presenter.presentedViewController) presenter = presenter.presentedViewController;
    return presenter.view.window ? presenter : self;
}

- (void)ez_presentError:(nullable NSError *)error {
    [self ez_presentErrorWithMessage:error.localizedDescription];
}

- (void)ez_presentErrorWithMessage:(nullable NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZFileExplorer.Error", @"Error title")
                         message:message.length ? message
                             : NSLocalizedString(@"EZFileExplorer.ActionFailed",
                                                 NSLocalizedString(@"EZFileExplorer.GenericFailureMessage", nil))
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.OK", @"OK button")
                  style:UIAlertActionStyleDefault handler:nil]];
    [[self ez_alertPresenter] presentViewController:alert animated:YES completion:nil];
}

- (void)ez_presentNotice:(NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:nil
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZFileExplorer.OK", @"OK button")
                  style:UIAlertActionStyleDefault handler:nil]];
    [[self ez_alertPresenter] presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Icons

- (NSString *)ez_symbolNameForItem:(EZFileItem *)item {
    if (item.isDirectory) return @"folder";
    if ([item isRARArchive] || [item isArchiveFile]) return @"archivebox";
    UTType *t = item.contentType;
    if ([t conformsToType:UTTypeImage]) return @"photo";
    if ([t conformsToType:UTTypeMovie]) return @"film";
    if ([t conformsToType:UTTypeAudio]) return @"waveform";
    if ([t conformsToType:UTTypePDF]) return @"doc.richtext";
    if ([t conformsToType:UTTypeSpreadsheet]) return @"tablecells";
    if ([t conformsToType:UTTypePresentation]) return @"rectangle.on.rectangle";
    if ([t conformsToType:UTTypeSourceCode]) return @"chevron.left.forwardslash.chevron.right";
    if ([item isTextFile]) return @"doc.text";
    if ([t conformsToType:UTTypeText]) return @"doc.text";
    return @"doc";
}

@end

NS_ASSUME_NONNULL_END
