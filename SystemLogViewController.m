// SystemLogViewController.m
// EZCompleteUI

#import "SystemLogViewController.h"
#import "helpers.h"

@interface SystemLogViewController () <UISearchBarDelegate>
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UIBarButtonItem *excludeButton;
@property (nonatomic, strong) NSTimer *searchDebounceTimer;
@property (nonatomic, copy) NSString *rawLog;
@property (nonatomic, strong) NSArray<NSString *> *entries;
@property (nonatomic, assign) BOOL excludesTerms;
@property (nonatomic, assign) NSInteger filterGeneration;
@end

@implementation SystemLogViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"SystemLog.SystemLog", nil);
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    [self setupSearchBar];
    [self setupTextView];
    [self setupBarButtons];
    [self loadLog];
}

- (void)setupSearchBar {
    self.searchBar = [UISearchBar new];
    self.searchBar.placeholder = NSLocalizedString(@"SystemLog.TagsOrTextSeparatedByCommas", nil);
    self.searchBar.searchBarStyle = UISearchBarStyleMinimal;
    self.searchBar.barStyle = UIBarStyleBlack;
    self.searchBar.returnKeyType = UIReturnKeySearch;
    self.searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    self.searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.searchBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.searchBar.delegate = self;
    EZInstallKeyboardDoneBar(self.searchBar.searchTextField);
    [self.view addSubview:self.searchBar];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.searchBar.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.searchBar.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.searchBar.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
    ]];
}

- (void)setupTextView {
    self.textView = [[UITextView alloc] initWithFrame:CGRectZero];
    self.textView.translatesAutoresizingMaskIntoConstraints = NO;
    self.textView.editable = NO;
    self.textView.selectable = YES;
    self.textView.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    self.textView.backgroundColor = [UIColor clearColor];
    self.textView.textContainerInset = UIEdgeInsetsMake(12, 12, 12, 12);
    self.textView.alwaysBounceVertical = YES;
    [self.view addSubview:self.textView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.textView.topAnchor constraintEqualToAnchor:self.searchBar.bottomAnchor],
        [self.textView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.textView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.textView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];
}

- (void)setupBarButtons {
    UIBarButtonItem *shareItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                             target:self
                             action:@selector(shareLog)];
    UIBarButtonItem *refreshItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                             target:self
                             action:@selector(loadLog)];
    self.excludeButton = [[UIBarButtonItem alloc]
        initWithTitle:NSLocalizedString(@"SystemLog.Exclude", nil)
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(excludeButtonTapped)];
    [self updateExcludeButtonAppearance];
    self.navigationItem.rightBarButtonItems = @[shareItem, refreshItem, self.excludeButton];
}

- (void)updateExcludeButtonAppearance {
    self.excludeButton.title = self.excludesTerms ? NSLocalizedString(@"SystemLog.Exclude5D8A", nil) : NSLocalizedString(@"SystemLog.Exclude", nil);
    self.excludeButton.tintColor = self.excludesTerms ? [UIColor systemRedColor] : nil;
}

- (void)excludeButtonTapped {
    self.excludesTerms = !self.excludesTerms;
    [self updateExcludeButtonAppearance];
    [self applyFilter];
}

- (void)loadLog {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *path = EZLogGetPath();
        NSString *raw  = [NSString stringWithContentsOfFile:path
                                                    encoding:NSUTF8StringEncoding
                                                       error:nil];
        if (!raw) raw = @"(System log unavailable)";
        // Legacy entries could carry a standing system prompt (with
        // examples); strip it per entry so the viewer announces
        // helper/query/memories sections instead.
        NSMutableArray<NSString *> *cleaned = [NSMutableArray array];
        for (NSString *entry in [self entriesFromLogText:raw]) {
            [cleaned addObject:EZLogTextByRemovingSystemPromptSections(entry)];
        }
        NSArray<NSString *> *entries = [cleaned copy];
        raw = [entries componentsJoinedByString:@"\n"];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.rawLog = raw;
            self.entries = entries;
            [self applyFilter];
        });
    });
}

// The log is a list of entries, not lines: an entry starts at a
// timestamped line ("[2026-11-23 06:30:08] ...") and runs until the
// next one, so a filter keeps or drops an entry's continuation lines
// (request bodies, stack traces) together with the entry itself.
- (NSArray<NSString *> *)entriesFromLogText:(NSString *)raw {
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    NSMutableString *current = nil;
    for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
        if ([self lineStartsEntry:line] && current.length) {
            [entries addObject:[current copy]];
            current = nil;
        }
        if (!current) current = [NSMutableString string];
        if (current.length) [current appendString:@"\n"];
        [current appendString:line];
    }
    if (current.length) [entries addObject:[current copy]];
    return entries;
}

- (BOOL)lineStartsEntry:(NSString *)line {
    if (line.length < 6 || [line characterAtIndex:0] != '[') return NO;
    for (NSInteger i = 1; i <= 4; i++) {
        unichar c = [line characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
    }
    return [line characterAtIndex:5] == '-';
}

- (NSArray<NSString *> *)activeFilterTerms {
    NSMutableArray<NSString *> *terms = [NSMutableArray array];
    for (NSString *rawTerm in [self.searchBar.text componentsSeparatedByString:@","]) {
        NSString *term = [rawTerm stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (term.length) [terms addObject:term];
    }
    return terms;
}

// Colored rendering: entry headers by level/tag, and section
// headers (HELPER / QUERY / MEMORIES / RESPONSE / ...) in the same
// section colors the Helper Log uses, bold on a tint of the color.
- (NSAttributedString *)attributedLogText:(NSString *)text {
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc]
        initWithString:text ?: @""
            attributes:@{
                NSFontAttributeName :
                    [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular],
                NSForegroundColorAttributeName : [UIColor labelColor],
            }];
    NSUInteger location = 0;
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSRange lineRange = NSMakeRange(location, line.length);
        location += line.length + 1;
        if (!line.length) continue;
        // Section header?
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location != NSNotFound && colon.location <= 15) {
            UIColor *color = EZLogSectionColorForHeader(
                [line substringToIndex:colon.location + 1]);
            if (color) {
                [attr addAttributes:@{
                    NSForegroundColorAttributeName : color,
                    NSBackgroundColorAttributeName :
                        [color colorWithAlphaComponent:0.14],
                    NSFontAttributeName :
                        [UIFont monospacedSystemFontOfSize:13
                                                    weight:UIFontWeightBold],
                } range:lineRange];
                continue;
            }
        }
        // Entry header: [timestamp] [LEVEL] [TAG] message
        if ([self lineStartsEntry:line]) {
            UIColor *color = [UIColor systemBlueColor];
            if ([line containsString:@"[ERROR]"] ||
                [line containsString:@"[ERR  ]"]) {
                color = [UIColor systemRedColor];
            } else if ([line containsString:@"[WARN ]"] ||
                       [line containsString:@"[WARNING]"]) {
                color = [UIColor systemOrangeColor];
            } else if ([line containsString:@"[TRIAGE]"] ||
                       [line containsString:@"[MEMORY]"] ||
                       [line containsString:@"[HELPERLOG]"]) {
                color = [UIColor systemPurpleColor];
            }
            // Header is the first three bracketed fields:
            // [timestamp] [LEVEL] [TAG]
            NSUInteger headerLength = line.length;
            NSUInteger searchFrom = 0;
            for (NSInteger field = 0; field < 3; field++) {
                NSRange close = [line rangeOfString:@"]" options:0
                    range:NSMakeRange(searchFrom, line.length - searchFrom)];
                if (close.location == NSNotFound) break;
                headerLength = NSMaxRange(close);
                searchFrom = headerLength;
                if (searchFrom >= line.length) break;
            }
            [attr addAttributes:@{
                NSForegroundColorAttributeName : color,
                NSFontAttributeName :
                    [UIFont monospacedSystemFontOfSize:13
                                                weight:UIFontWeightSemibold],
            } range:NSMakeRange(lineRange.location, headerLength)];
        }
    }
    return attr;
}

// Same semantics as the admin ledger's filter: comma-separated terms,
// a row matches when any term appears in it; with Exclude on, a row
// matching any term is hidden instead.
- (void)applyFilter {
    NSArray<NSString *> *terms = [self activeFilterTerms];
    NSInteger generation = ++self.filterGeneration;
    NSArray<NSString *> *entries = self.entries;
    NSString *rawLog = self.rawLog;
    BOOL exclude = self.excludesTerms;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *text = rawLog ?: @"";
        NSUInteger keptCount = entries.count;
        if (terms.count && entries) {
            NSMutableArray<NSString *> *kept = [NSMutableArray array];
            for (NSString *entry in entries) {
                BOOL matches = NO;
                for (NSString *term in terms) {
                    if ([entry rangeOfString:term
                                      options:NSCaseInsensitiveSearch].location != NSNotFound) {
                        matches = YES;
                        break;
                    }
                }
                if (matches != exclude) [kept addObject:entry];
            }
            text = [kept componentsJoinedByString:@"\n"];
            keptCount = kept.count;
        }
        NSAttributedString *attributed = [self attributedLogText:text];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.filterGeneration) return;
            self.title = terms.count
                ? [NSString stringWithFormat:NSLocalizedString(@"SystemLog.SystemLogLuLu", nil),
                   (unsigned long)keptCount, (unsigned long)entries.count]
                : NSLocalizedString(@"SystemLog.SystemLog", nil);
            self.textView.attributedText = attributed;
            [self scrollTextViewToBottom];
        });
    });
}

#pragma mark - UISearchBarDelegate

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self.searchDebounceTimer invalidate];
    self.searchDebounceTimer = [NSTimer scheduledTimerWithTimeInterval:0.3
                                                                 target:self
                                                               selector:@selector(applyFilter)
                                                               userInfo:nil
                                                                repeats:NO];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [self.searchDebounceTimer invalidate];
    [self applyFilter];
    [searchBar resignFirstResponder];
}

- (void)shareLog {
    NSString *path = EZLogGetPath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        [self showAlertWithTitle:NSLocalizedString(@"SystemLog.LogMissing", nil) message:NSLocalizedString(@"SystemLog.SystemLogFileNotFound", nil)];
        return;
    }
    // Share the cleaned text the viewer shows (no legacy system
    // prompts/examples), not the raw file.
    NSString *cleaned = self.rawLog.length ? self.rawLog
        : EZLogTextByRemovingSystemPromptSections(
              [NSString stringWithContentsOfFile:path
                                        encoding:NSUTF8StringEncoding
                                           error:nil] ?: @"");
    NSString *cleanPath = [NSTemporaryDirectory()
        stringByAppendingPathComponent:@"ezui_system.log"];
    [cleaned writeToFile:cleanPath atomically:YES
                encoding:NSUTF8StringEncoding error:nil];
    NSURL *fileURL = [NSURL fileURLWithPath:cleanPath];
    UIActivityViewController *ac = [[UIActivityViewController alloc]
        initWithActivityItems:@[fileURL] applicationActivities:nil];
    ac.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.firstObject;
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)scrollTextViewToBottom {
    UITextView *tv = self.textView;
    if (!tv.text.length) return;
    NSRange bottom = NSMakeRange(tv.text.length - 1, 1);
    [tv scrollRangeToVisible:bottom];
}

- (void)showAlertWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
