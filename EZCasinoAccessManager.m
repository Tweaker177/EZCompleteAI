// EZCasinoAccessManager.m
// EZCompleteUI

#import "EZCasinoAccessManager.h"
#import "EZAuthManager.h"
#import "EZSupabaseConfig.h"

/// Styled explanation card in the app's purple-and-gold language, matching
/// the slot picker's message sheet. Never a stock system alert.
@interface EZCasinoBlockedViewController : UIViewController
@end

@implementation EZCasinoBlockedViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:.07 green:.03 blue:.16 alpha:1];
    UISheetPresentationController *sheet = self.sheetPresentationController;
    if (sheet) {
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent];
        sheet.prefersGrabberVisible = YES;
    }
    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = NSLocalizedStringWithDefaultValue(@"EZCasino.Blocked.Title", nil, NSBundle.mainBundle,
                                                   @"Casino games aren't available here", nil);
    title.font = [UIFont systemFontOfSize:22 weight:UIFontWeightHeavy];
    title.textColor = [UIColor colorWithRed:1 green:.78 blue:.18 alpha:1];
    title.textAlignment = NSTextAlignmentCenter;
    title.numberOfLines = 0;
    [self.view addSubview:title];

    UILabel *body = [UILabel new];
    body.translatesAutoresizingMaskIntoConstraints = NO;
    body.text = NSLocalizedStringWithDefaultValue(@"EZCasino.Blocked.Body", nil, NSBundle.mainBundle,
                                                  @"Washington law doesn't allow casino-style games played with purchased coins, so slots, blackjack, and roulette are turned off while you're in Washington. Everything else in EZCompleteAI still works, and your coins are safe.", nil);
    body.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    body.textColor = [UIColor colorWithWhite:1 alpha:.92];
    body.textAlignment = NSTextAlignmentCenter;
    body.numberOfLines = 0;
    [self.view addSubview:body];

    UIButton *ok = [UIButton buttonWithType:UIButtonTypeSystem];
    ok.translatesAutoresizingMaskIntoConstraints = NO;
    [ok setTitle:NSLocalizedStringWithDefaultValue(@"EZCasino.Blocked.Button", nil, NSBundle.mainBundle,
                                                  @"Got it", nil)
        forState:UIControlStateNormal];
    [ok setTitleColor:[UIColor colorWithRed:.13 green:.05 blue:.23 alpha:1] forState:UIControlStateNormal];
    ok.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightHeavy];
    ok.titleLabel.textAlignment = NSTextAlignmentCenter;
    ok.backgroundColor = [UIColor colorWithRed:1 green:.78 blue:.18 alpha:1];
    ok.layer.cornerRadius = 14;
    [ok addTarget:self action:@selector(dismissCard) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:ok];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:safe.topAnchor constant:28],
        [title.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:24],
        [title.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-24],
        [body.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:14],
        [body.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:24],
        [body.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-24],
        [ok.topAnchor constraintEqualToAnchor:body.bottomAnchor constant:28],
        [ok.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [ok.widthAnchor constraintGreaterThanOrEqualToConstant:160],
        [ok.heightAnchor constraintEqualToConstant:50],
        [ok.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-24],
    ]];
}

- (void)dismissCard { [self dismissViewControllerAnimated:YES completion:nil]; }

@end

@implementation EZCasinoAccessManager

// Session state, main queue only. An allowed answer is cached for the
// session (the region does not change under a running app in any way
// that should re-gate every tap); a blocked answer is not cached, so
// leaving Washington and tapping again re-checks. While a check runs,
// later callers join it instead of firing their own request.
static BOOL EZCasinoAllowedThisSession = NO;
static NSMutableArray<void (^)(BOOL)> *EZCasinoPendingCompletions = nil;
// Presenter for each pending completion, parallel to the completions
// array. Retained for the length of the check so identity comparison
// cannot be fooled by a deallocated presenter's address being reused.
// Entries are presenters, or NSNull for a nil presenter, so a nil
// presenter is recorded and deduped like any other.
static NSMutableArray<id> *EZCasinoPendingPresenters = nil;
static __weak UIViewController *EZCasinoPendingPresenter = nil;
static __weak UIView *EZCasinoCheckingView = nil;

+ (UIViewController *)topmostFrom:(UIViewController *)presenter {
    UIViewController *host = presenter;
    while (host.presentedViewController &&
           !host.presentedViewController.isBeingDismissed) {
        host = host.presentedViewController;
    }
    return host;
}

+ (void)showCheckingFromPresenter:(UIViewController *)presenter {
    UIViewController *host = [self topmostFrom:presenter];
    if (!host.view.window || EZCasinoCheckingView) return;
    UIView *pill = [UIView new];
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    pill.backgroundColor = [[UIColor colorWithRed:.07 green:.03 blue:.16 alpha:1]
        colorWithAlphaComponent:.92];
    pill.layer.cornerRadius = 22;
    pill.layer.borderWidth = 1.5;
    pill.layer.borderColor = [UIColor colorWithRed:1 green:.78 blue:.18 alpha:.9].CGColor;
    pill.userInteractionEnabled = NO;
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    spinner.color = [UIColor colorWithRed:1 green:.78 blue:.18 alpha:1];
    [spinner startAnimating];
    [pill addSubview:spinner];
    [host.view addSubview:pill];
    [NSLayoutConstraint activateConstraints:@[
        [pill.centerXAnchor constraintEqualToAnchor:host.view.centerXAnchor],
        [pill.centerYAnchor constraintEqualToAnchor:host.view.centerYAnchor],
        [pill.widthAnchor constraintEqualToConstant:64],
        [pill.heightAnchor constraintEqualToConstant:44],
        [spinner.centerXAnchor constraintEqualToAnchor:pill.centerXAnchor],
        [spinner.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
    ]];
    EZCasinoCheckingView = pill;
}

+ (void)finishWithAllowed:(BOOL)allowed
     presentBlockedCard:(BOOL)presentCard
         cacheAsAllowed:(BOOL)cacheAsAllowed {
    [EZCasinoCheckingView removeFromSuperview];
    EZCasinoCheckingView = nil;
    // Only a definitive allowed answer caches; a network fail-open
    // must not allow the rest of the session unchecked.
    if (allowed && cacheAsAllowed) EZCasinoAllowedThisSession = YES;
    NSArray<void (^)(BOOL)> *completions = [EZCasinoPendingCompletions copy];
    UIViewController *presenter = EZCasinoPendingPresenter;
    EZCasinoPendingCompletions = nil;
    EZCasinoPendingPresenters = nil;
    EZCasinoPendingPresenter = nil;
    if (!allowed && presentCard) {
        UIViewController *host = [self topmostFrom:presenter];
        // Never stack a second card, and never present into a hierarchy
        // that is mid-dismissal or off screen.
        if (host.view.window && !host.isBeingDismissed &&
            ![host isKindOfClass:EZCasinoBlockedViewController.class]) {
            [host presentViewController:[EZCasinoBlockedViewController new]
                               animated:YES
                             completion:nil];
        }
    }
    for (void (^completion)(BOOL) in completions) completion(allowed);
}

+ (void)checkCasinoAccessFromPresenter:(UIViewController *)presenter
                            completion:(void (^)(BOOL allowed))completion {
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (EZCasinoAllowedThisSession) { completion(YES); return; }
        if (EZCasinoPendingCompletions) {
            // The checking pill is touch-transparent, so extra taps
            // land here while a check runs. A presenter that is
            // already waiting gets no second completion: its first
            // one performs the entry, and a duplicate would push a
            // second copy of the destination on top of it. A
            // different presenter still queues and fires normally.
            id presenterKey = presenter ?: NSNull.null;
            for (id pending in EZCasinoPendingPresenters) {
                if (pending == presenterKey) return;
            }
            [EZCasinoPendingCompletions addObject:[completion copy]];
            [EZCasinoPendingPresenters addObject:presenterKey];
            return;
        }
        EZCasinoPendingCompletions = [NSMutableArray arrayWithObject:[completion copy]];
        EZCasinoPendingPresenters = [NSMutableArray array];
        [EZCasinoPendingPresenters addObject:presenter ?: NSNull.null];
        EZCasinoPendingPresenter = presenter;
        [self showCheckingFromPresenter:presenter];
        [self performCheckRetried:NO];
    });
}

// One attempt. A definitive answer is a 2xx reply whose casino_allowed
// is a number. A genuine network failure (no reply at all) keeps the
// documented fail-open. Anything else — HTTP error, unreadable body,
// missing or mistyped casino_allowed — is unknown: retry once with a
// fresh token, then fail closed rather than silently allowing.
+ (void)performCheckRetried:(BOOL)retried {
    // getValidAccessToken: refreshes first when the session is close to
    // expiry, like every slot surface. No token (signed out, or refresh
    // refused) still runs the check without Authorization: the region
    // answer comes from the request IP either way.
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *tokenError) {
        (void)tokenError;
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/functions/v1/ez-casino-access", EZSupabaseURL]];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 6;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
        if (token.length) {
            [request setValue:[NSString stringWithFormat:@"Bearer %@", token]
           forHTTPHeaderField:@"Authorization"];
        }
        request.HTTPBody = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
        NSURLSessionDataTask *task = [NSURLSession.sharedSession
            dataTaskWithRequest:request
              completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                  dispatch_async(dispatch_get_main_queue(), ^{
                      if (error) {
                          [self finishWithAllowed:YES presentBlockedCard:NO
                                   cacheAsAllowed:NO];
                          return;
                      }
                      NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
                          ? ((NSHTTPURLResponse *)response).statusCode : 0;
                      id parsed = data.length
                          ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil]
                          : nil;
                      id allowed = [parsed isKindOfClass:NSDictionary.class]
                          ? ((NSDictionary *)parsed)[@"casino_allowed"] : nil;
                      if (status >= 200 && status < 300 &&
                          [allowed isKindOfClass:NSNumber.class]) {
                          BOOL isAllowed = [(NSNumber *)allowed boolValue];
                          [self finishWithAllowed:isAllowed
                             presentBlockedCard:!isAllowed
                                   cacheAsAllowed:isAllowed];
                          return;
                      }
                      if (!retried) {
                          [self performCheckRetried:YES];
                          return;
                      }
                      [self finishWithAllowed:NO presentBlockedCard:YES
                               cacheAsAllowed:NO];
                  });
              }];
        [task resume];
    }];
}

@end
