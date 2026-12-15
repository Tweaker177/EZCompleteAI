//
//  EZAudioEditorViewController.m
//  EZCompleteUI
//

#import "EZAudioEditorViewController.h"
#import "EZTheme.h"
#import "EZSoundLibraryManager.h"
#import "EZSoundManifestEntry.h"
#import "EZTTSLibraryManager.h"
#import "EZTTSManifestEntry.h"
#import "EZTTSClipEditViewController.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface EZAudioEditorViewController () <UITableViewDataSource, UITableViewDelegate,
                                           UIDocumentPickerDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, copy) NSArray<EZTTSManifestEntry *> *ttsEntries;
@property (nonatomic, copy) NSArray<EZSoundManifestEntry *> *soundEntries;
@end

@implementation EZAudioEditorViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZAudioEditor.Title", nil);
    self.view.backgroundColor = [EZTheme chatBackgroundColor];

    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds
                                                  style:UITableViewStyleInsetGrouped];
    self.tableView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.backgroundColor = [EZTheme chatBackgroundColor];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    [self.view addSubview:self.tableView];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.statusLabel.textColor = [EZTheme goldColor];
    self.statusLabel.backgroundColor = [EZTheme cardColor];
    self.statusLabel.layer.cornerRadius = 12;
    self.statusLabel.layer.masksToBounds = YES;
    self.statusLabel.hidden = YES;
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.statusLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.statusLabel.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-16],
        [self.statusLabel.heightAnchor constraintGreaterThanOrEqualToConstant:44],
    ]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Presented modally (drawer, Open In) the hub is the nav root and
    // needs its own way out; pushed from Sounds it must not dismiss
    // the whole sheet, so Done only appears at the root.
    BOOL isRoot = self.navigationController.viewControllers.firstObject == self;
    self.navigationItem.leftBarButtonItem = isRoot
        ? [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                        target:self
                                                        action:@selector(closeTapped)]
        : nil;
    self.ttsEntries = [[EZTTSLibraryManager sharedManager] allClipsSortedByDateDescending];
    self.soundEntries = [[EZSoundLibraryManager sharedManager] allSoundsSortedByDateDescending];
    [self.tableView reloadData];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)showStatus:(NSString *)text {
    self.statusLabel.text = text;
    self.statusLabel.hidden = text.length == 0;
}

#pragma mark - Import

- (void)importAudio {
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio]
                                                                    asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    NSString *name = url.lastPathComponent.length ? url.lastPathComponent : @"Imported audio";
    NSString *ext = url.pathExtension.lowercaseString;
    [self showStatus:NSLocalizedString(@"EZAudioEditor.Importing", nil)];
    __weak typeof(self) weakSelf = self;
    // Reading a long imported file can take seconds and hundreds of
    // megabytes; never do it on the main thread.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!data.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf showStatus:NSLocalizedString(@"EZAudioEditor.ImportFailed", nil)];
        });
        return;
    }
    [[EZSoundLibraryManager sharedManager]
        saveAudioData:data
               prompt:name
             provider:@"import"
                model:nil
            extension:ext.length ? ext : @"m4a"
             metadata:@{@"title": name.stringByDeletingPathExtension,
                        @"imported": @YES}
           completion:^(EZSoundManifestEntry *entry, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (!entry) {
            [self showStatus:NSLocalizedString(@"EZAudioEditor.ImportFailed", nil)];
            return;
        }
        [self showStatus:nil];
        EZTTSClipEditViewController *editor =
            [[EZTTSClipEditViewController alloc] initWithSoundEntry:entry];
        [self.navigationController pushViewController:editor animated:YES];
    }];
    });
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return NSLocalizedString(@"EZAudioEditor.ImportSection", nil);
        case 1: return NSLocalizedString(@"EZAudioEditor.TTSSection", nil);
        default: return NSLocalizedString(@"EZAudioEditor.FXSection", nil);
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    if (section == 1) return MAX((NSInteger)self.ttsEntries.count, 1);
    return MAX((NSInteger)self.soundEntries.count, 1);
}

- (NSString *)durationText:(double)seconds {
    NSInteger total = MAX((NSInteger)0, (NSInteger)lround(seconds));
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"EZAudioEditorCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:reuse];
    }
    cell.backgroundColor = [EZTheme cardColor];
    cell.textLabel.textColor = [EZTheme primaryTextColor];
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.textColor = [EZTheme secondaryTextColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    if (indexPath.section == 0) {
        cell.textLabel.text = NSLocalizedString(@"EZAudioEditor.Import", nil);
        cell.detailTextLabel.text = NSLocalizedString(@"EZAudioEditor.ImportDetail", nil);
        cell.imageView.image = [UIImage systemImageNamed:@"square.and.arrow.down"];
        cell.imageView.tintColor = [EZTheme goldColor];
        return cell;
    }
    cell.imageView.image = [UIImage systemImageNamed:@"waveform"];
    cell.imageView.tintColor = [EZTheme goldColor];

    if (indexPath.section == 1) {
        if (!self.ttsEntries.count) {
            cell.textLabel.text = NSLocalizedString(@"EZAudioEditor.NoTTS", nil);
            cell.detailTextLabel.text = nil;
            cell.accessoryType = UITableViewCellAccessoryNone;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        EZTTSManifestEntry *entry = self.ttsEntries[indexPath.row];
        id rawTitle = entry.metadata[@"title"];
        NSString *title = [rawTitle isKindOfClass:NSString.class] ? rawTitle : nil;
        cell.textLabel.text = title.length ? title
            : (entry.preview.length ? entry.preview : entry.prompt);
        cell.detailTextLabel.text = [self durationText:entry.duration];
        return cell;
    }

    if (!self.soundEntries.count) {
        cell.textLabel.text = NSLocalizedString(@"EZAudioEditor.NoFX", nil);
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    EZSoundManifestEntry *entry = self.soundEntries[indexPath.row];
    id rawTitle = entry.metadata[@"title"];
        NSString *title = [rawTitle isKindOfClass:NSString.class] ? rawTitle : nil;
    cell.textLabel.text = title.length ? title
        : (entry.preview.length ? entry.preview : entry.prompt);
    cell.detailTextLabel.text = [self durationText:entry.duration];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        [self importAudio];
        return;
    }
    EZTTSClipEditViewController *editor = nil;
    if (indexPath.section == 1) {
        if (indexPath.row >= (NSInteger)self.ttsEntries.count) return;
        editor = [[EZTTSClipEditViewController alloc]
                     initWithEntry:self.ttsEntries[indexPath.row]];
    } else {
        if (indexPath.row >= (NSInteger)self.soundEntries.count) return;
        editor = [[EZTTSClipEditViewController alloc]
                     initWithSoundEntry:self.soundEntries[indexPath.row]];
    }
    [self.navigationController pushViewController:editor animated:YES];
}

@end
