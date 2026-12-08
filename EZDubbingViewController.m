#import "EZDubbingViewController.h"
#import "EZDubbingAudioPreparer.h"
#import "EZDubbingService.h"
#import "EZAuthManager.h"
#import "EZEntitlementManager.h"
#import "EZTheme.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface EZDubbingViewController () <UIDocumentPickerDelegate, UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UILabel *fileLabel;
@property (nonatomic, strong) UILabel *languageLabel;
@property (nonatomic, strong) UILabel *messageLabel;
@property (nonatomic, strong) UIButton *chooseButton;
@property (nonatomic, strong) UIButton *languageButton;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, copy) NSArray<NSDictionary *> *jobs;
@property (nonatomic, strong) NSURL *wavURL;
@property (nonatomic, copy) NSString *language;
@property (nonatomic) NSTimeInterval duration;
@property (nonatomic) BOOL busy;
@end

@implementation EZDubbingViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Dubbing V1";
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.jobs = @[];
    self.language = @"es";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(refresh)];

    self.fileLabel = [self label:@"Choose an audio or video file (up to 10 minutes)." size:14];
    self.languageLabel = [self label:@"Target language: Spanish" size:14];
    self.messageLabel = [self label:@"125 coins per minute per language, prorated and rounded up. The output is audio only." size:13];
    self.chooseButton = [self button:@"Choose file" action:@selector(chooseFile)];
    self.languageButton = [self button:@"Change language" action:@selector(chooseLanguage)];
    self.startButton = [self button:@"Create dub" action:@selector(startDub)];
    UIStackView *controls = [[UIStackView alloc] initWithArrangedSubviews:@[self.fileLabel, self.chooseButton, self.languageLabel, self.languageButton, self.messageLabel, self.startButton]];
    controls.axis = UILayoutConstraintAxisVertical;
    controls.spacing = 8;
    controls.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:controls];
    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.backgroundColor = UIColor.clearColor;
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.table];
    [NSLayoutConstraint activateConstraints:@[
        [controls.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [controls.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [controls.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [self.table.topAnchor constraintEqualToAnchor:controls.bottomAnchor constant:12],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    [self refresh];
}

- (UILabel *)label:(NSString *)text size:(CGFloat)size {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.numberOfLines = 0;
    label.textColor = [EZTheme primaryTextColor];
    label.font = [UIFont preferredFontForTextStyle:size < 14 ? UIFontTextStyleFootnote : UIFontTextStyleSubheadline];
    return label;
}

- (UIButton *)button:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.tintColor = [EZTheme goldColor];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)setBusy:(BOOL)busy {
    _busy = busy;
    self.chooseButton.enabled = !busy;
    self.languageButton.enabled = !busy;
    self.startButton.enabled = !busy;
    self.navigationItem.rightBarButtonItem.enabled = !busy;
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)alert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSString *)pendingKey {
    NSString *userID = [EZAuthManager shared].userId;
    return userID.length ? [@"EZDubbing.pending." stringByAppendingString:userID] : nil;
}

- (NSDictionary *)pending {
    NSString *key = [self pendingKey];
    id value = key ? [[NSUserDefaults standardUserDefaults] objectForKey:key] : nil;
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

- (void)chooseFile {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio, UTTypeMovie] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *source = urls.firstObject;
    if (!source) return;
    self.busy = YES;
    self.messageLabel.text = @"Preparing audio…";
    [EZDubbingAudioPreparer prepareURL:source completion:^(NSURL *wavURL, NSTimeInterval duration, NSError *error) {
        self.busy = NO;
        if (error || !wavURL) {
            self.messageLabel.text = @"125 coins per minute per language, prorated and rounded up.";
            [self alert:@"Could not prepare audio" message:error.localizedDescription ?: @"Please choose another file."];
            return;
        }
        if (self.wavURL) [[NSFileManager defaultManager] removeItemAtURL:self.wavURL error:nil];
        self.wavURL = wavURL;
        self.duration = duration;
        self.fileLabel.text = [NSString stringWithFormat:@"%@ · %.1f seconds", source.lastPathComponent, duration];
        self.messageLabel.text = [NSString stringWithFormat:@"Estimated cost: %ld coins per language. Output is audio only.", (long)ceil(duration * 125.0 / 60.0)];
    }];
}

- (void)chooseLanguage {
    NSArray *languages = @[@[@"Spanish", @"es"], @[@"English", @"en"], @[@"French", @"fr"], @[@"German", @"de"], @[@"Italian", @"it"], @[@"Portuguese", @"pt"], @[@"Hindi", @"hi"], @[@"Japanese", @"ja"], @[@"Korean", @"ko"], @[@"Chinese", @"zh"], @[@"Arabic", @"ar"], @[@"Russian", @"ru"]];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Target language" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSArray *item in languages) {
        [sheet addAction:[UIAlertAction actionWithTitle:item[0] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            self.language = item[1];
            self.languageLabel.text = [@"Target language: " stringByAppendingString:item[0]];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.languageButton;
    sheet.popoverPresentationController.sourceRect = self.languageButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)startDub {
    if (![self pendingKey]) { [self alert:@"Sign in required" message:@"Sign in before creating a dub."]; return; }
    NSDictionary *pending = [self pending];
    if (pending) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Unconfirmed submission" message:@"A previous upload has not been confirmed. Retry the same job to avoid a duplicate charge." preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Retry same job" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { [self submitPending:pending]; }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    if (!self.wavURL) { [self alert:@"Choose a file" message:@"Choose audio or video to dub first."]; return; }
    NSInteger estimate = (NSInteger)ceil(self.duration * 125.0 / 60.0);
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"Create dub?" message:[NSString stringWithFormat:@"Estimated cost: %ld coins for %@. The server verifies the duration and final charge.", (long)estimate, self.language] preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:@"Create" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *key = [self pendingKey];
        if (!key || [self pending]) { [self alert:@"Unable to start" message:@"Check your account and any unconfirmed submission."]; return; }
        NSString *jobID = NSUUID.UUID.UUIDString.lowercaseString;
        NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
        NSURL *folder = [root URLByAppendingPathComponent:@"EZDubbingPending" isDirectory:YES];
        NSError *error = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} error:&error]) {
            [self alert:@"Could not save submission" message:error.localizedDescription]; return;
        }
        NSURL *saved = [folder URLByAppendingPathComponent:[jobID stringByAppendingPathExtension:@"wav"]];
        if (![[NSFileManager defaultManager] moveItemAtURL:self.wavURL toURL:saved error:&error]) {
            [self alert:@"Could not save submission" message:error.localizedDescription]; return;
        }
        self.wavURL = nil;
        NSDictionary *entry = @{@"id":jobID, @"language":self.language, @"file":saved.lastPathComponent, @"user": [EZAuthManager shared].userId, @"duration": @(self.duration)};
        [[NSUserDefaults standardUserDefaults] setObject:entry forKey:key];
        self.fileLabel.text = @"Submission saved for recovery.";
        [self submitPending:entry];
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)submitPending:(NSDictionary *)pending {
    NSString *jobID = [pending[@"id"] isKindOfClass:NSString.class] ? pending[@"id"] : nil;
    NSString *language = [pending[@"language"] isKindOfClass:NSString.class] ? pending[@"language"] : nil;
    NSString *file = [pending[@"file"] isKindOfClass:NSString.class] ? pending[@"file"] : nil;
    NSString *user = [pending[@"user"] isKindOfClass:NSString.class] ? pending[@"user"] : nil;
    if (!jobID.length || !language.length || !file.length || ![file isEqualToString:file.lastPathComponent] || ![user isEqualToString:[EZAuthManager shared].userId]) {
        [self alert:@"Recovery unavailable" message:@"The saved submission is invalid or belongs to a different account."]; return;
    }
    NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *wav = [[root URLByAppendingPathComponent:@"EZDubbingPending" isDirectory:YES] URLByAppendingPathComponent:file];
    self.busy = YES;
    self.messageLabel.text = @"Submitting dub…";
    [[EZDubbingService sharedService] startJob:jobID language:language wavURL:wav completion:^(NSDictionary *result, NSError *error) {
        self.busy = NO;
        NSDictionary *job = [result[@"job"] isKindOfClass:NSDictionary.class] ? result[@"job"] : nil;
        // A 402 is returned by the reservation RPC before any debit or provider
        // submission. Release the pending record so the user can add coins or
        // choose another file; retain the prepared WAV for another attempt.
        if (error && [error.domain isEqualToString:@"EZDubbingService"] && error.code == 402 &&
            [user isEqualToString:[EZAuthManager shared].userId]) {
            NSString *key = [@"EZDubbing.pending." stringByAppendingString:user];
            NSDictionary *saved = [[NSUserDefaults standardUserDefaults] objectForKey:key];
            if ([saved[@"id"] isEqualToString:jobID]) {
                [[NSUserDefaults standardUserDefaults] removeObjectForKey:key];
                if (self.wavURL) [[NSFileManager defaultManager] removeItemAtURL:self.wavURL error:nil];
                self.wavURL = wav;
                self.language = language;
                NSNumber *savedDuration = [pending[@"duration"] isKindOfClass:NSNumber.class] ? pending[@"duration"] : nil;
                if (savedDuration) self.duration = savedDuration.doubleValue;
                self.fileLabel.text = @"Prepared audio retained. Add coins and try again.";
            }
            self.messageLabel.text = @"Not enough coins. No coins were charged.";
            [self alert:@"Not enough coins" message:error.localizedDescription];
            return;
        }
        if (error || ![job[@"id"] isEqualToString:jobID]) {
            self.messageLabel.text = @"Submission unconfirmed. Retry the same job before starting another.";
            [self alert:@"Submission not confirmed" message:error.localizedDescription ?: @"Retry the same job to check its status safely."];
            return;
        }
        NSString *key = [@"EZDubbing.pending." stringByAppendingString:user];
        NSDictionary *saved = [[NSUserDefaults standardUserDefaults] objectForKey:key];
        if ([saved[@"id"] isEqualToString:jobID]) {
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:key];
            [[NSFileManager defaultManager] removeItemAtURL:wav error:nil];
        }
        self.messageLabel.text = @"Submission received. Tap a job below to refresh its status.";
        [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {}];
        [self refresh];
    }];
}

- (void)refresh {
    if (![EZAuthManager shared].isLoggedIn) { self.jobs = @[]; [self.table reloadData]; return; }
    NSString *user = [EZAuthManager shared].userId;
    [[EZDubbingService sharedService] fetchLibrary:^(NSArray<NSDictionary *> *jobs, NSError *error) {
        if (![user isEqualToString:[EZAuthManager shared].userId]) return;
        if (error) { self.messageLabel.text = error.localizedDescription; return; }
        self.jobs = jobs ?: @[];
        [self.table reloadData];
    }];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return self.jobs.count; }
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section { return @"Dubbing library — tap to refresh or share"; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"dub"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"dub"];
    NSDictionary *job = self.jobs[(NSUInteger)indexPath.row];
    NSString *language = [job[@"target_language"] isKindOfClass:NSString.class] ? job[@"target_language"] : @"?";
    NSString *status = [job[@"status"] isKindOfClass:NSString.class] ? job[@"status"] : @"unknown";
    cell.textLabel.text = [NSString stringWithFormat:@"%@ · %@", language.uppercaseString, status];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ coins · %@", job[@"coins_reserved"] ?: @0, job[@"created_at"] ?: @""];
    cell.backgroundColor = UIColor.clearColor;
    cell.textLabel.textColor = [EZTheme primaryTextColor];
    cell.detailTextLabel.textColor = [EZTheme secondaryTextColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.busy) return;
    NSDictionary *job = self.jobs[(NSUInteger)indexPath.row];
    NSString *jobID = [job[@"id"] isKindOfClass:NSString.class] ? job[@"id"] : nil;
    if (!jobID.length) return;
    self.busy = YES;
    [[EZDubbingService sharedService] fetchStatus:jobID completion:^(NSDictionary *updated, NSError *error) {
        self.busy = NO;
        if (error) { [self alert:@"Could not refresh" message:error.localizedDescription]; return; }
        [self refresh];
        [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {}];
        NSString *status = [updated[@"status"] isKindOfClass:NSString.class] ? updated[@"status"] : @"unknown";
        if ([status isEqualToString:@"complete"]) { [self shareJob:jobID]; return; }
        NSString *detail = [updated[@"error_text"] isKindOfClass:NSString.class] ? updated[@"error_text"] : nil;
        [self alert:@"Dubbing status" message:detail.length ? detail : [NSString stringWithFormat:@"Status: %@. Tap again later to check progress.", status]];
    }];
}

- (void)shareJob:(NSString *)jobID {
    self.busy = YES;
    [[EZDubbingService sharedService] fetchDownloadURL:jobID completion:^(NSURL *url, NSError *error) {
        if (error || !url) { self.busy = NO; [self alert:@"Download unavailable" message:error.localizedDescription ?: @"Please try again."]; return; }
        [[[NSURLSession sharedSession] downloadTaskWithURL:url completionHandler:^(NSURL *temporary, NSURLResponse *response, NSError *downloadError) {
            NSURL *destination = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"dub-%@.flac", jobID]]];
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSError *copyError = downloadError;
            if (!copyError && status >= 200 && status < 300 && temporary) {
                [[NSFileManager defaultManager] removeItemAtURL:destination error:nil];
                if (![[NSFileManager defaultManager] copyItemAtURL:temporary toURL:destination error:&copyError] && !copyError) copyError = [NSError errorWithDomain:@"EZDubbing" code:1 userInfo:nil];
            } else if (!copyError) copyError = [NSError errorWithDomain:@"EZDubbing" code:status userInfo:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.busy = NO;
                if (copyError) { [self alert:@"Download failed" message:copyError.localizedDescription ?: @"Please try again."]; return; }
                UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[destination] applicationActivities:nil];
                share.popoverPresentationController.sourceView = self.view;
                share.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
                share.completionWithItemsHandler = ^(UIActivityType type, BOOL completed, NSArray *items, NSError *activityError) { [[NSFileManager defaultManager] removeItemAtURL:destination error:nil]; };
                [self presentViewController:share animated:YES completion:nil];
            });
        }] resume];
    }];
}

- (void)dealloc {
    if (_wavURL) [[NSFileManager defaultManager] removeItemAtURL:_wavURL error:nil];
}
@end
