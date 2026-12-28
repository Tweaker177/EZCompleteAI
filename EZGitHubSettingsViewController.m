// EZGitHubSettingsViewController.m
// EZCompleteUI v1.0
//
// See EZGitHubSettingsViewController.h.

#import "EZGitHubSettingsViewController.h"
#import "helpers.h"
#import "EZGitHubService.h"
#import <SafariServices/SafariServices.h>

static NSString * const kEZGitHubNewTokenURL = @"https://github.com/settings/personal-access-tokens/new";

@interface EZGitHubSettingsViewController () <UITextFieldDelegate>
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;

@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *statusDetailLabel;

// Shown while not connected.
@property (nonatomic, strong) UIStackView *connectStack;
@property (nonatomic, strong) UITextField *tokenField;
@property (nonatomic, strong) UIButton *connectButton;

// Shown while connected.
@property (nonatomic, strong) UIStackView *connectedStack;
@property (nonatomic, strong) UISwitch *writesSwitch;
@property (nonatomic, strong) UIButton *disconnectButton;

@property (nonatomic, assign) BOOL busy;
@end

@implementation EZGitHubSettingsViewController

// ── Setup ───────────────────────────────────────────────────────────────────

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZGitHubSettings.Github", nil);
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    if (self.navigationController && self.navigationController.viewControllers.firstObject == self) {
        self.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                          target:self action:@selector(dismissSelf)];
    }

    self.scrollView = [UIScrollView new];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.scrollView.alwaysBounceVertical = YES;
    [self.view addSubview:self.scrollView];

    self.stack = [UIStackView new];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = 14;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:self.stack];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

        [self.stack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:20],
        [self.stack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-30],
        [self.stack.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:20],
        [self.stack.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-20],
    ]];

    // Status line.
    self.statusLabel = [self labelWithText:NSLocalizedString(@"EZGitHubSettings.Checking", nil) font:[UIFont boldSystemFontOfSize:17]
                                     color:[UIColor labelColor]];
    [self.stack addArrangedSubview:self.statusLabel];

    // One line under the status for the facts behind it: when the token
    // expires, or that the saved token expired and a new one is needed.
    self.statusDetailLabel = [self labelWithText:@""
                                            font:[UIFont systemFontOfSize:13]
                                           color:[UIColor secondaryLabelColor]];
    self.statusDetailLabel.hidden = YES;
    [self.stack addArrangedSubview:self.statusDetailLabel];

    [self.stack addArrangedSubview:[self labelWithText:
        @"Connect GitHub so the chat models can read your repositories: browse files, search code, "
         "review pull requests, and save a repo as a zip. Your token is stored encrypted on the server "
         "and is never shown to the models or sent back to this app."
                                                  font:[UIFont systemFontOfSize:14]
                                                 color:[UIColor secondaryLabelColor]]];

    [self buildConnectSection];
    [self buildConnectedSection];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.hidesWhenStopped = YES;
    [self.stack addArrangedSubview:self.spinner];

    // Until the status check answers, show neither section rather than
    // claiming "Not connected" (or "Connected") before GitHub has been asked.
    self.connectStack.hidden = YES;
    self.connectedStack.hidden = YES;
    [self reload];
}

- (void)buildConnectSection {
    self.connectStack = [UIStackView new];
    self.connectStack.axis = UILayoutConstraintAxisVertical;
    self.connectStack.spacing = 12;

    [self.connectStack addArrangedSubview:[self labelWithText:
        @"1. Create a fine-grained token at github.com, limited to the repositories you want to share.\n"
         "2. For read-only access give it Contents: Read (add Pull requests: Read and Issues: Read to list those).\n"
         "3. To let the models propose changes, also give it Contents and Pull requests: Read and write. Leave Workflows off.\n"
         "4. Paste it below."
                                                              font:[UIFont systemFontOfSize:13]
                                                             color:[UIColor secondaryLabelColor]]];

    UIButton *create = [self filledButtonWithTitle:NSLocalizedString(@"EZGitHubSettings.CreateATokenOnGithub", nil)
                                            color:[UIColor systemGrayColor]
                                           action:@selector(openTokenPage)];
    [self.connectStack addArrangedSubview:create];

    self.tokenField = [UITextField new];
    EZInstallKeyboardDoneBar(self.tokenField);
    self.tokenField.borderStyle = UITextBorderStyleRoundedRect;
    self.tokenField.placeholder = NSLocalizedString(@"EZGitHubSettings.GithubPat", nil);
    self.tokenField.secureTextEntry = YES;
    self.tokenField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.tokenField.autocorrectionType = UITextAutocorrectionTypeNo;
    self.tokenField.spellCheckingType = UITextSpellCheckingTypeNo;
    self.tokenField.clearButtonMode = UITextFieldViewModeWhileEditing;
    self.tokenField.returnKeyType = UIReturnKeyGo;
    self.tokenField.font = [UIFont systemFontOfSize:15];
    self.tokenField.delegate = self;
    [self.tokenField.heightAnchor constraintEqualToConstant:44].active = YES;
    [self.connectStack addArrangedSubview:self.tokenField];

    self.connectButton = [self filledButtonWithTitle:NSLocalizedString(@"EZGitHubSettings.ConnectGithub", nil)
                                              color:[UIColor systemBlueColor]
                                             action:@selector(connectTapped)];
    [self.connectStack addArrangedSubview:self.connectButton];

    [self.stack addArrangedSubview:self.connectStack];
}

- (void)buildConnectedSection {
    self.connectedStack = [UIStackView new];
    self.connectedStack.axis = UILayoutConstraintAxisVertical;
    self.connectedStack.spacing = 12;

    UILabel *writesTitle = [self labelWithText:NSLocalizedString(@"EZGitHubSettings.AllowChangesBranchesCommitsPullRequests", nil)
                                          font:[UIFont systemFontOfSize:15]
                                         color:[UIColor labelColor]];
    self.writesSwitch = [UISwitch new];
    [self.writesSwitch addTarget:self action:@selector(writesToggled:) forControlEvents:UIControlEventValueChanged];
    [self.writesSwitch setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[writesTitle, self.writesSwitch]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 12;
    row.alignment = UIStackViewAlignmentCenter;
    [self.connectedStack addArrangedSubview:row];

    [self.connectedStack addArrangedSubview:[self labelWithText:
        @"Off by default. When on, the models can propose changes, but nothing happens until you approve each one "
         "in the app. They can never commit straight to your default branch, merge, or edit workflow files."
                                                           font:[UIFont systemFontOfSize:13]
                                                          color:[UIColor secondaryLabelColor]]];

    self.disconnectButton = [self filledButtonWithTitle:NSLocalizedString(@"EZGitHubSettings.DisconnectGithub", nil)
                                                 color:[UIColor systemRedColor]
                                                action:@selector(disconnectTapped)];
    [self.connectedStack addArrangedSubview:self.disconnectButton];

    [self.stack addArrangedSubview:self.connectedStack];
}

// ── View helpers ────────────────────────────────────────────────────────────

- (UILabel *)labelWithText:(NSString *)text font:(UIFont *)font color:(UIColor *)color {
    UILabel *label = [UILabel new];
    label.text = text;
    label.font = font;
    label.textColor = color;
    label.numberOfLines = 0;
    return label;
}

- (UIButton *)filledButtonWithTitle:(NSString *)title color:(UIColor *)color action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.backgroundColor = color;
    button.tintColor = [UIColor whiteColor];
    button.layer.cornerRadius = 10;
    button.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [button.heightAnchor constraintEqualToConstant:44].active = YES;
    return button;
}

// ── State ───────────────────────────────────────────────────────────────────

- (void)setBusy:(BOOL)busy {
    _busy = busy;
    if (busy) [self.spinner startAnimating]; else [self.spinner stopAnimating];
    self.connectButton.enabled = !busy;
    self.disconnectButton.enabled = !busy;
    self.writesSwitch.enabled = !busy;
    self.tokenField.enabled = !busy;
}

/// A human date ("Jan 1, 2027") in the user's locale and time zone from the
/// server's ISO expiry string, or nil when it cannot be parsed. Raw ISO
/// timestamps never reach the screen.
- (NSString *)humanDateFromTokenExpiry:(NSString *)tokenExpiresAt {
    if (tokenExpiresAt.length == 0) return nil;
    NSDate *date = nil;
    NSISO8601DateFormatter *iso = [NSISO8601DateFormatter new];
    iso.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    date = [iso dateFromString:tokenExpiresAt];
    if (!date) {
        iso.formatOptions = NSISO8601DateFormatWithInternetDateTime;
        date = [iso dateFromString:tokenExpiresAt];
    }
    if (!date) {
        // GitHub's raw header form, in case an older server passes it through.
        NSDateFormatter *header = [NSDateFormatter new];
        header.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        header.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
        header.dateFormat = @"yyyy-MM-dd HH:mm:ss 'UTC'";
        date = [header dateFromString:tokenExpiresAt];
    }
    if (!date) return nil;
    NSDateFormatter *human = [NSDateFormatter new];
    human.dateStyle = NSDateFormatterMediumStyle;
    human.timeStyle = NSDateFormatterNoStyle;
    return [human stringFromDate:date];
}

- (void)applyConnected:(BOOL)connected
                 login:(NSString *)login
           allowWrites:(BOOL)allowWrites
            tokenState:(NSString *)tokenState
        tokenExpiresAt:(NSString *)tokenExpiresAt {
    // A saved token GitHub rejects is not a connection, however recently it
    // worked: say the token expired, say not connected, and show the
    // reconnect form instead of the connected controls.
    BOOL tokenExpired = [tokenState isEqualToString:@"expired"];
    BOOL tokenRejected = tokenExpired || [tokenState isEqualToString:@"invalid"];
    BOOL showConnected = connected && !tokenRejected;
    self.connectStack.hidden = showConnected;
    self.connectedStack.hidden = !showConnected;
    self.writesSwitch.on = allowWrites;
    [self.connectButton setTitle:NSLocalizedString(tokenRejected
                                                       ? @"EZGitHubSettings.ReconnectGithub"
                                                       : @"EZGitHubSettings.ConnectGithub", nil)
                        forState:UIControlStateNormal];

    NSString *expiryDate = [self humanDateFromTokenExpiry:tokenExpiresAt];
    NSString *detail = nil;
    self.statusLabel.textColor = [UIColor labelColor];
    if (showConnected) {
        self.statusLabel.text = login.length
            ? [NSString stringWithFormat:NSLocalizedString(@"EZGitHubSettings.ConnectedAs", nil), login]
            : NSLocalizedString(@"EZGitHubSettings.ConnectedToGithub", nil);
        if ([tokenState isEqualToString:@"unknown"]) {
            detail = NSLocalizedString(@"EZGitHubSettings.CouldntVerifyToken", nil);
        } else if (expiryDate.length > 0) {
            detail = [NSString stringWithFormat:NSLocalizedString(@"EZGitHubSettings.TokenExpiresOn", nil),
                      expiryDate];
        }
    } else if (tokenRejected) {
        self.statusLabel.text = NSLocalizedString(@"EZGitHubSettings.NotConnectedTokenExpired", nil);
        self.statusLabel.textColor = [UIColor systemOrangeColor];
        if (tokenExpired && login.length > 0 && expiryDate.length > 0) {
            detail = [NSString stringWithFormat:NSLocalizedString(@"EZGitHubSettings.SavedTokenExpiredOn", nil),
                      login, expiryDate];
        } else if (tokenExpired && login.length > 0) {
            detail = [NSString stringWithFormat:NSLocalizedString(@"EZGitHubSettings.SavedTokenExpired", nil),
                      login];
        } else if (login.length > 0) {
            // No stored expiry to check against, so GitHub's rejection means
            // the token expired or was revoked; the detail says both.
            detail = [NSString stringWithFormat:NSLocalizedString(@"EZGitHubSettings.SavedTokenRejected", nil),
                      login];
        } else {
            detail = NSLocalizedString(@"EZGitHubSettings.PasteNewTokenToReconnect", nil);
        }
    } else {
        self.statusLabel.text = NSLocalizedString(@"EZGitHubSettings.NotConnected", nil);
    }
    self.statusDetailLabel.text = detail;
    self.statusDetailLabel.hidden = detail.length == 0;
}

- (void)reload {
    self.busy = YES;
    __weak typeof(self) weakSelf = self;
    [[EZGitHubService sharedService] fetchStatusWithCompletion:^(BOOL connected, NSString *login, BOOL allowWrites, NSString *tokenState, NSString *tokenExpiresAt, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.busy = NO;
        if (error) {
            strongSelf.statusLabel.text = NSLocalizedString(@"EZGitHubSettings.CouldnTCheckGithubStatus", nil);
            // A failed first check must not leave a dead screen with neither
            // section showing; the connect form is the way out.
            if (strongSelf.connectStack.hidden && strongSelf.connectedStack.hidden) {
                strongSelf.connectStack.hidden = NO;
            }
            [strongSelf showMessage:error.localizedDescription title:NSLocalizedString(@"EZGitHubSettings.Github", nil)];
            return;
        }
        [strongSelf applyConnected:connected login:login allowWrites:allowWrites
                        tokenState:tokenState tokenExpiresAt:tokenExpiresAt];
    }];
}

// ── Actions ─────────────────────────────────────────────────────────────────

- (void)dismissSelf {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)openTokenPage {
    NSURL *url = [NSURL URLWithString:kEZGitHubNewTokenURL];
    if (!url) return;
    SFSafariViewController *safari = [[SFSafariViewController alloc] initWithURL:url];
    [self presentViewController:safari animated:YES completion:nil];
}

- (void)connectTapped {
    [self.view endEditing:YES];
    NSString *token = [self.tokenField.text stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (token.length == 0) {
        [self showMessage:NSLocalizedString(@"EZGitHubSettings.PasteYourGithubTokenFirst", nil) title:NSLocalizedString(@"EZGitHubSettings.Github", nil)];
        return;
    }
    self.busy = YES;
    __weak typeof(self) weakSelf = self;
    [[EZGitHubService sharedService] connectWithToken:token
                                           completion:^(NSString *login, NSString *expiresAt, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.busy = NO;
        if (error) {
            [strongSelf showMessage:error.localizedDescription title:NSLocalizedString(@"EZGitHubSettings.CouldnTConnect", nil)];
            return;
        }
        strongSelf.tokenField.text = @"";   // the token is never kept on the device
        // Reload rather than assuming: reconnecting preserves the saved
        // allow-writes choice on the server, and the status check reports
        // the new token's expiry for the detail line.
        [strongSelf reload];
        if (expiresAt.length > 0) {
            [strongSelf showMessage:[NSString stringWithFormat:NSLocalizedString(@"EZGitHubSettings.ThisTokenExpiresReconnectWithA", nil), expiresAt]
                              title:@"GitHub connected"];
        }
    }];
}

- (void)writesToggled:(UISwitch *)sender {
    BOOL desired = sender.isOn;
    self.busy = YES;
    __weak typeof(self) weakSelf = self;
    [[EZGitHubService sharedService] setAllowWrites:desired completion:^(BOOL allowWrites, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.busy = NO;
        if (error) {
            strongSelf.writesSwitch.on = !desired;   // put the switch back to what the server has
            [strongSelf showMessage:error.localizedDescription title:NSLocalizedString(@"EZGitHubSettings.CouldnTUpdate", nil)];
            return;
        }
        strongSelf.writesSwitch.on = allowWrites;
    }];
}

- (void)disconnectTapped {
    UIAlertController *confirm = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZGitHubSettings.DisconnectGithubE037", nil)
                         message:NSLocalizedString(@"EZGitHubSettings.TheSavedTokenAndAnySaved", nil)
                  preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZGitHubSettings.Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [confirm addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZGitHubSettings.Disconnect", nil) style:UIAlertActionStyleDestructive
                                              handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.busy = YES;
        [[EZGitHubService sharedService] disconnectWithCompletion:^(NSError *error) {
            strongSelf.busy = NO;
            if (error) {
                [strongSelf showMessage:error.localizedDescription title:NSLocalizedString(@"EZGitHubSettings.CouldnTDisconnect", nil)];
                return;
            }
            [strongSelf applyConnected:NO login:nil allowWrites:NO
                            tokenState:@"none" tokenExpiresAt:nil];
        }];
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)showMessage:(NSString *)message title:(NSString *)title {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// ── UITextFieldDelegate ─────────────────────────────────────────────────────

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self connectTapped];
    return YES;
}

@end
