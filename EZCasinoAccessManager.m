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

+ (void)checkCasinoAccessFromPresenter:(UIViewController *)presenter
                            completion:(void (^)(BOOL allowed))completion {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/functions/v1/ez-casino-access", EZSupabaseURL]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 6;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
    NSString *token = EZAuthManager.shared.accessToken;
    if (token.length) {
        [request setValue:[NSString stringWithFormat:@"Bearer %@", token]
       forHTTPHeaderField:@"Authorization"];
    }
    request.HTTPBody = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];

    __weak UIViewController *weakPresenter = presenter;
    NSURLSessionDataTask *task = [NSURLSession.sharedSession
        dataTaskWithRequest:request
          completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
              BOOL blocked = NO;
              if (!error && data.length) {
                  id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                  if ([parsed isKindOfClass:NSDictionary.class]) {
                      NSDictionary *payload = (NSDictionary *)parsed;
                      id allowed = payload[@"casino_allowed"];
                      if ([allowed isKindOfClass:NSNumber.class]) {
                          NSNumber *allowedNumber = (NSNumber *)allowed;
                          blocked = !allowedNumber.boolValue;
                      }
                  }
              }
              dispatch_async(dispatch_get_main_queue(), ^{
                  if (blocked) {
                      UIViewController *host = weakPresenter;
                      while (host.presentedViewController) host = host.presentedViewController;
                      if (host) {
                          [host presentViewController:[EZCasinoBlockedViewController new]
                                             animated:YES
                                           completion:nil];
                      }
                  }
                  if (completion) completion(!blocked);
              });
          }];
    [task resume];
}

@end
