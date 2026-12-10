// EZRewardsManager.m
// EZCompleteUI v1.0
//
// Purpose:
//   See EZRewardsManager.h. Talks to /functions/v1/ez-rewards with the same
//   auth, retry and error handling as BRBlackjackAPI, keeps the last answer
//   and shows a short banner for each item drop.
//
// Changes from v0 (new file):
//   - Initial version.

#import "EZRewardsManager.h"
#import "EZRewardsViewController.h"
#import "EZAuthManager.h"
#import "EZSupabaseConfig.h"
#import "EZTheme.h"

NSNotificationName const EZRewardsDidUpdateNotification = @"EZRewardsDidUpdateNotification";
NSNotificationName const EZRewardsDidDropNotification = @"EZRewardsDidDropNotification";

static const NSTimeInterval kRewardsRequestTimeout = 12.0;
static const NSTimeInterval kRewardsDebounce = 1.5;
static const NSTimeInterval kBannerSeconds = 2.4;
static const NSInteger kMaxBanners = 3;

static NSDictionary *RWDict(id v) { return [v isKindOfClass:NSDictionary.class] ? v : nil; }
static NSArray *RWArray(id v) { return [v isKindOfClass:NSArray.class] ? v : nil; }
static NSString *RWString(id v) { return [v isKindOfClass:NSString.class] ? v : @""; }
static NSInteger RWInt(id v) { return [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 0; }

@interface EZRewardsManager ()
@property (nonatomic, readwrite, nullable) NSDictionary *latest;
@property (nonatomic) BOOL syncInFlight;
@property (nonatomic) BOOL syncQueued;
@property (nonatomic, strong) NSMutableArray<EZRewardsCompletion> *queuedSyncCompletions;
@property (nonatomic, strong, nullable) NSTimer *debounce;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *pendingBanners;
@property (nonatomic) BOOL showingBanner;
@end

@implementation EZRewardsManager

+ (instancetype)shared {
    static EZRewardsManager *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[EZRewardsManager alloc] init]; });
    return shared;
}

- (instancetype)init {
    if ((self = [super init])) {
        _pendingBanners = [NSMutableArray array];
        _queuedSyncCompletions = [NSMutableArray array];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appBecameActive)
                                                     name:UIApplicationDidBecomeActiveNotification object:nil];
    }
    return self;
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }

- (BOOL)campaignActive { return RWDict(self.latest[@"campaign"]) != nil; }

- (void)appBecameActive { [self syncSoon]; }

#pragma mark - Network

+ (NSURLSession *)session {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        configuration.timeoutIntervalForRequest = kRewardsRequestTimeout;
        configuration.waitsForConnectivity = NO;
        session = [NSURLSession sessionWithConfiguration:configuration];
    });
    return session;
}

- (void)performAction:(NSString *)action params:(NSDictionary *)params attempt:(NSInteger)attempt
           completion:(EZRewardsCompletion)completion {
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *tokenError) {
        if (token.length == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, NSLocalizedStringWithDefaultValue(@"EZRewards.Error.SignIn", nil, NSBundle.mainBundle, @"Sign in to see your rewards.", nil));
            });
            return;
        }
        NSMutableDictionary *body = [NSMutableDictionary dictionaryWithDictionary:params ?: @{}];
        body[@"action"] = action;
        NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        NSURL *url = [NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/ez-rewards"]];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.HTTPMethod = @"POST";
        request.HTTPBody = bodyData;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
        [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];

        [[[EZRewardsManager session] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) {
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            BOOL transient = networkError != nil || status == 502 || status == 503 || status == 504;
            // Only reads and syncs retry. A claim that timed out may already have paid,
            // so it reports the failure and lets the player refresh instead.
            BOOL safeToRetry = ![action isEqualToString:@"claim"];
            if (transient && safeToRetry && attempt < 2) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [self performAction:action params:params attempt:attempt + 1 completion:completion];
                });
                return;
            }
            id parsed = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSDictionary *json = RWDict(parsed);
            NSString *message = nil;
            if (networkError) {
                message = NSLocalizedStringWithDefaultValue(@"EZRewards.Error.Network", nil, NSBundle.mainBundle, @"Connection problem. Try again in a moment.", nil);
                json = nil;
            } else if (!(status >= 200 && status < 300 && json)) {
                message = RWString(json[@"reason"]).length ? RWString(json[@"reason"])
                    : NSLocalizedStringWithDefaultValue(@"EZRewards.Error.Generic", nil, NSBundle.mainBundle, @"Rewards are temporarily unavailable.", nil);
                json = nil;
            }
            dispatch_async(dispatch_get_main_queue(), ^{ completion(json, message); });
        }] resume];
    }];
}

- (void)acceptResponse:(NSDictionary *)json {
    if (RWDict(json[@"campaign"])) {
        self.latest = json;
    } else {
        self.latest = nil;
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:EZRewardsDidUpdateNotification object:self];
    NSArray *drops = RWArray(json[@"new_drops"]);
    if (drops.count > 0) {
        [[NSNotificationCenter defaultCenter] postNotificationName:EZRewardsDidDropNotification object:self
                                                          userInfo:@{@"drops": drops}];
        for (NSDictionary *drop in drops) {
            if (RWDict(drop)) [self.pendingBanners addObject:drop];
        }
        [self showNextBanner];
    }
}

#pragma mark - Public

- (void)syncSoon {
    if (!EZAuthManager.shared.isLoggedIn) return;
    [self.debounce invalidate];
    self.debounce = [NSTimer scheduledTimerWithTimeInterval:kRewardsDebounce repeats:NO block:^(NSTimer *timer) {
        [self syncNow:nil];
    }];
}

- (void)syncNow:(EZRewardsCompletion)completion {
    if (!EZAuthManager.shared.isLoggedIn) {
        if (completion) completion(nil, nil);
        return;
    }
    if (self.syncInFlight) {
        self.syncQueued = YES;
        if (completion) [self.queuedSyncCompletions addObject:completion];
        return;
    }
    self.syncInFlight = YES;
    [self performAction:@"sync" params:nil attempt:1 completion:^(NSDictionary *json, NSString *errorMessage) {
        self.syncInFlight = NO;
        if (json) [self acceptResponse:json];
        if (completion) completion(json, errorMessage);
        NSArray<EZRewardsCompletion> *queued = [self.queuedSyncCompletions copy];
        [self.queuedSyncCompletions removeAllObjects];
        for (EZRewardsCompletion queuedCompletion in queued) queuedCompletion(json, errorMessage);
        if (self.syncQueued) {
            self.syncQueued = NO;
            [self syncNow:nil];
        }
    }];
}

- (void)claimTask:(NSString *)taskId completion:(EZRewardsCompletion)completion {
    [self performAction:@"claim" params:@{@"task_id": taskId ?: @""} attempt:1 completion:^(NSDictionary *json, NSString *errorMessage) {
        if (json) [self acceptResponse:json];
        completion(json, errorMessage);
    }];
}

- (void)presentFrom:(UIViewController *)presenter {
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[[EZRewardsViewController alloc] init]];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [presenter presentViewController:nav animated:YES completion:nil];
}

- (UIBarButtonItem *)barButtonItemPresentingFrom:(UIViewController *)presenter {
    __weak UIViewController *weakPresenter = presenter;
    UIImage *image = [UIImage systemImageNamed:@"gift.fill"];
    UIAction *action = [UIAction actionWithTitle:@"Rewards" image:image identifier:nil handler:^(__kindof UIAction *a) {
        UIViewController *strongPresenter = weakPresenter;
        if (strongPresenter) [self presentFrom:strongPresenter];
    }];
    UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithPrimaryAction:action];
    item.tintColor = EZTheme.goldColor;
    item.accessibilityLabel = @"Rewards";
    return item;
}

+ (UIColor *)colorFromHex:(NSString *)hex fallback:(UIColor *)fallback {
    NSString *s = [RWString(hex) stringByReplacingOccurrencesOfString:@"#" withString:@""];
    if (s.length != 6) return fallback;
    unsigned int rgb = 0;
    if (![[NSScanner scannerWithString:s] scanHexInt:&rgb]) return fallback;
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0 green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0 alpha:1];
}

#pragma mark - Drop banner

- (NSDictionary *)itemNamed:(NSString *)itemId {
    for (id entry in RWArray(self.latest[@"items"])) {
        NSDictionary *item = RWDict(entry);
        if (item && [RWString(item[@"id"]) isEqualToString:itemId]) return item;
    }
    return nil;
}

- (UIWindow *)activeWindow {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) return window;
        }
    }
    return nil;
}

- (void)showNextBanner {
    if (self.showingBanner || self.pendingBanners.count == 0) return;
    NSDictionary *drop = self.pendingBanners.firstObject;
    [self.pendingBanners removeObjectAtIndex:0];
    // A long catch-up sync should not queue minutes of banners.
    if (self.pendingBanners.count > kMaxBanners) {
        [self.pendingBanners removeObjectsInRange:NSMakeRange(kMaxBanners, self.pendingBanners.count - kMaxBanners)];
    }
    UIWindow *window = [self activeWindow];
    if (!window) { [self.pendingBanners removeAllObjects]; return; }

    NSDictionary *item = [self itemNamed:RWString(drop[@"item_id"])];
    NSInteger qty = RWInt(drop[@"qty"]);
    NSString *name = RWString(qty == 1 ? item[@"name"] : item[@"plural"]);
    if (name.length == 0) name = @"items";

    UIImage *symbol = [UIImage systemImageNamed:RWString(item[@"symbol"])] ?: [UIImage systemImageNamed:@"circle.fill"];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[symbol imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    icon.tintColor = [EZRewardsManager colorFromHex:RWString(item[@"color"]) fallback:EZTheme.goldColor];
    icon.contentMode = UIViewContentModeScaleAspectFit;
    [icon.widthAnchor constraintEqualToConstant:28].active = YES;
    [icon.heightAnchor constraintEqualToConstant:28].active = YES;

    UILabel *label = [[UILabel alloc] init];
    label.numberOfLines = 2;
    label.textColor = EZTheme.primaryTextColor;
    label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    BOOL doubled = [drop[@"doubled"] respondsToSelector:@selector(boolValue)] && [drop[@"doubled"] boolValue];
    label.text = [NSString stringWithFormat:@"+%ld %@%@", (long)qty, name, doubled ? @"  (Double Drops)" : @""];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[icon, label]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 10;
    row.alignment = UIStackViewAlignmentCenter;
    row.layoutMarginsRelativeArrangement = YES;
    row.layoutMargins = UIEdgeInsetsMake(10, 14, 10, 16);
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *banner = [[UIView alloc] init];
    banner.backgroundColor = EZTheme.cardColor;
    banner.layer.cornerRadius = 14;
    banner.layer.borderWidth = 1;
    banner.layer.borderColor = EZTheme.goldColor.CGColor;
    banner.translatesAutoresizingMaskIntoConstraints = NO;
    banner.isAccessibilityElement = YES;
    banner.accessibilityLabel = label.text;
    banner.userInteractionEnabled = NO;
    [banner addSubview:row];
    [window addSubview:banner];
    [NSLayoutConstraint activateConstraints:@[
        [row.topAnchor constraintEqualToAnchor:banner.topAnchor],
        [row.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor],
        [row.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor],
        [banner.centerXAnchor constraintEqualToAnchor:window.centerXAnchor],
        [banner.topAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.topAnchor constant:8],
        [banner.widthAnchor constraintLessThanOrEqualToAnchor:window.widthAnchor constant:-32],
    ]];
    banner.alpha = 0;
    banner.transform = CGAffineTransformMakeTranslation(0, -16);
    self.showingBanner = YES;
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    [UIView animateWithDuration:reduceMotion ? 0 : 0.25 animations:^{
        banner.alpha = 1;
        banner.transform = CGAffineTransformIdentity;
    } completion:^(BOOL finished) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kBannerSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:reduceMotion ? 0 : 0.25 animations:^{
                banner.alpha = 0;
            } completion:^(BOOL done) {
                [banner removeFromSuperview];
                self.showingBanner = NO;
                [self showNextBanner];
            }];
        });
    }];
}

@end
