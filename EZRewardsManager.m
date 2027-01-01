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
//   - Drops now celebrate in the middle of the screen (merged per item, big text,
//     confetti). A task that becomes ready mid-game gets a celebration card with a
//     Claim button. Shared snow helpers for themed campaigns.

#import "EZRewardsManager.h"
#import "EZRewardsViewController.h"
#import "EZAuthManager.h"
#import "EZSupabaseConfig.h"
#import "EZTheme.h"
#import "EZCoinPotView.h"
#import "EZEntitlementManager.h"
#import "EZCoinStoreViewController.h"

NSNotificationName const EZRewardsDidUpdateNotification = @"EZRewardsDidUpdateNotification";
NSNotificationName const EZRewardsDidDropNotification = @"EZRewardsDidDropNotification";

static const NSTimeInterval kRewardsRequestTimeout = 12.0;
static const NSTimeInterval kRewardsDebounce = 1.5;
static const NSTimeInterval kCelebrationSeconds = 3.0;
static const NSInteger kMaxCelebrations = 3;

static NSDictionary *RWDict(id v) { return [v isKindOfClass:NSDictionary.class] ? v : nil; }
static NSArray *RWArray(id v) { return [v isKindOfClass:NSArray.class] ? v : nil; }
static NSString *RWString(id v) { return [v isKindOfClass:NSString.class] ? v : @""; }
static NSInteger RWInt(id v) { return [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 0; }
static BOOL RWBool(id v) { return [v respondsToSelector:@selector(boolValue)] && [v boolValue]; }
static BOOL RWIsNumber(id v) { return [v isKindOfClass:NSNumber.class]; }

/// Full-window container that lets touches through everywhere except its subviews.
@interface RWPassthroughView : UIView
@end
@implementation RWPassthroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

@interface EZRewardsManager ()
@property (nonatomic, readwrite, nullable) NSDictionary *latest;
@property (nonatomic) BOOL syncInFlight;
@property (nonatomic) BOOL syncQueued;
@property (nonatomic, strong) NSMutableArray<EZRewardsCompletion> *queuedSyncCompletions;
@property (nonatomic, strong, nullable) NSTimer *debounce;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *pendingBanners;   // @{@"kind": @"drop"|@"task", @"data": NSDictionary}
@property (nonatomic) BOOL showingBanner;
@property (nonatomic, strong) NSMutableSet<NSString *> *knownDoneTasks;          // task ids already seen ready or claimed
@property (nonatomic) BOOL haveTaskBaseline;
@property (nonatomic) BOOL snowflakeOfferInFlight;
@property (nonatomic) NSInteger lastSnowflakeAutoRetryCost;
@property (nonatomic, strong, nullable) NSDate *lastSnowflakeAutoRetryDate;
- (void)showNextBanner;
- (BOOL)rewardsScreenIsVisible;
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
        _knownDoneTasks = [NSMutableSet set];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appBecameActive)
                                                     name:UIApplicationDidBecomeActiveNotification object:nil];
    }
    return self;
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }

- (BOOL)campaignActive { return RWDict(self.latest[@"campaign"]) != nil; }

static NSString * const kItemAnnouncementsKey = @"EZRewardsItemAnnouncementsEnabled";

- (BOOL)itemAnnouncementsEnabled {
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:kItemAnnouncementsKey];
    return [stored isKindOfClass:NSNumber.class] ? [stored boolValue] : YES;
}

- (void)setItemAnnouncementsEnabled:(BOOL)enabled {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:kItemAnnouncementsKey];
}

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
    [self performAction:action params:params attempt:attempt
        completionWithStatus:^(NSDictionary *json, NSString *errorMessage, NSInteger status) {
        completion(errorMessage ? nil : json, errorMessage);
    }];
}

/// Same request, but the caller also gets the HTTP status and the parsed
/// body on failure (the snowflake redeem needs both to spot a 409).
- (void)performAction:(NSString *)action params:(NSDictionary *)params attempt:(NSInteger)attempt
    completionWithStatus:(void (^)(NSDictionary *json, NSString *errorMessage, NSInteger status))completion {
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *tokenError) {
        if (token.length == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, NSLocalizedStringWithDefaultValue(@"EZRewards.Error.SignIn", nil, NSBundle.mainBundle, @"Sign in to see your rewards.", nil), 0);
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
            // Only reads and syncs retry, plus the snowflake redeem: it
            // carries an idempotency key, so a retry cannot spend twice.
            // A claim that timed out may already have paid, so it reports
            // the failure and lets the player refresh instead.
            BOOL safeToRetry = ![action isEqualToString:@"claim"];
            if (transient && safeToRetry && attempt < 2) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [self performAction:action params:params attempt:attempt + 1 completionWithStatus:completion];
                });
                return;
            }
            id parsed = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSDictionary *json = RWDict(parsed);
            NSString *message = nil;
            if (networkError) {
                message = NSLocalizedStringWithDefaultValue(@"EZRewards.Error.Network", nil, NSBundle.mainBundle, @"Connection problem. Try again in a moment.", nil);
            } else if (!(status >= 200 && status < 300 && json)) {
                message = RWString(json[@"reason"]).length ? RWString(json[@"reason"])
                    : NSLocalizedStringWithDefaultValue(@"EZRewards.Error.Generic", nil, NSBundle.mainBundle, @"Rewards are temporarily unavailable.", nil);
            }
            dispatch_async(dispatch_get_main_queue(), ^{ completion(json, message, status); });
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

    // One celebration per item per sync: a catch-up sync that found 12 drops says
    // "12 Snowflakes" once instead of replaying twelve cards.
    NSArray *drops = RWArray(json[@"new_drops"]);
    if (drops.count > 0) {
        [[NSNotificationCenter defaultCenter] postNotificationName:EZRewardsDidDropNotification object:self
                                                          userInfo:@{@"drops": drops}];
        NSMutableArray<NSString *> *order = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSMutableDictionary *> *merged = [NSMutableDictionary dictionary];
        for (id raw in drops) {
            NSDictionary *drop = RWDict(raw);
            if (!drop) continue;
            NSString *itemId = RWString(drop[@"item_id"]);
            NSMutableDictionary *entry = merged[itemId];
            if (!entry) {
                entry = [NSMutableDictionary dictionaryWithDictionary:@{@"item_id": itemId, @"qty": @0, @"doubled": @NO}];
                merged[itemId] = entry;
                [order addObject:itemId];
            }
            entry[@"qty"] = @(RWInt(entry[@"qty"]) + RWInt(drop[@"qty"]));
            if ([drop[@"doubled"] respondsToSelector:@selector(boolValue)] && [drop[@"doubled"] boolValue]) entry[@"doubled"] = @YES;
        }
        if (self.itemAnnouncementsEnabled) {
            for (NSString *itemId in order) {
                [self.pendingBanners addObject:@{@"kind": @"drop", @"data": merged[itemId]}];
            }
        }
    }

    // A task that just reached its target during play gets its own celebration.
    // The first answer of a session only records what is already done.
    BOOL screenOpen = [self rewardsScreenIsVisible];
    for (id raw in RWArray(json[@"tasks"])) {
        NSDictionary *task = RWDict(raw);
        NSString *taskId = RWString(task[@"id"]);
        BOOL ready = [task[@"ready"] respondsToSelector:@selector(boolValue)] && [task[@"ready"] boolValue];
        BOOL claimed = [task[@"claimed"] respondsToSelector:@selector(boolValue)] && [task[@"claimed"] boolValue];
        if (taskId.length == 0 || !(ready || claimed) || [self.knownDoneTasks containsObject:taskId]) continue;
        [self.knownDoneTasks addObject:taskId];
        if (ready && self.haveTaskBaseline && !screenOpen) {
            [self.pendingBanners addObject:@{@"kind": @"task", @"data": task}];
        }
    }
    if (RWDict(json[@"campaign"])) self.haveTaskBaseline = YES;

    [self showNextBanner];
}

#pragma mark - Public

- (BOOL)luckyCharmActive {
    id boosts = self.latest[@"boosts"];
    if (![boosts isKindOfClass:NSDictionary.class]) return NO;
    id expiry = boosts[@"lucky"];
    if (![expiry isKindOfClass:NSString.class]) return NO;
    static NSISO8601DateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ formatter = [NSISO8601DateFormatter new]; formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds; });
    NSDate *ends = [formatter dateFromString:expiry];
    if (!ends) { formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime; ends = [formatter dateFromString:expiry]; formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds; }
    return ends && ends.timeIntervalSinceNow > 0;
}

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

- (void)activateBoostType:(NSString *)type seconds:(NSInteger)seconds completion:(EZRewardsCompletion)completion {
    [self performAction:@"activate" params:@{@"boost_type": type ?: @"", @"seconds": @(seconds)} attempt:1 completion:^(NSDictionary *json, NSString *errorMessage) {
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
    UIAction *action = [UIAction actionWithTitle:NSLocalizedString(@"EZRewards.Rewards", nil) image:image identifier:nil handler:^(__kindof UIAction *a) {
        UIViewController *strongPresenter = weakPresenter;
        if (strongPresenter) [self presentFrom:strongPresenter];
    }];
    UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithPrimaryAction:action];
    item.tintColor = EZTheme.goldColor;
    item.accessibilityLabel = NSLocalizedString(@"EZRewards.Rewards", nil);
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

#pragma mark - Theme helpers

static UILabel *RWLabel(NSString *text, CGFloat size, UIFontWeight weight, UIColor *color) {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.textColor = color;
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    return label;
}

/// Full-width card button. The title wraps at full size instead of
/// shrinking or truncating in long locales.
static UIButton *RWButton(NSString *title, UIColor *background, UIColor *foreground) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:foreground forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    button.titleLabel.numberOfLines = 0;
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    button.titleLabel.adjustsFontSizeToFitWidth = NO;
    button.backgroundColor = background;
    button.layer.cornerRadius = 12;
    button.contentEdgeInsets = UIEdgeInsetsMake(12, 14, 12, 14);
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:48].active = YES;
    return button;
}

static UIImage *RWDotImage(CGFloat diameter) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 2;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(diameter, diameter) format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [UIColor.whiteColor setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(0, 0, diameter, diameter)] fill];
    }];
}

static UIImage *RWSparkImage(void) {
    UIImage *symbol = [UIImage systemImageNamed:@"sparkle" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightBold]];
    return [symbol imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
}

/// One soft six-arm flake, same look as the Penguin Parade snowfall.

#pragma mark - Boost indicator

+ (UIImage *)cloverImage {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
        format.scale = 3;
        image = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(26, 26) format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            CGContextRef c = ctx.CGContext;
            CGContextTranslateCTM(c, 13, 12);
            // Stem.
            [[UIColor colorWithRed:.16 green:.55 blue:.25 alpha:1] setStroke];
            UIBezierPath *stem = [UIBezierPath bezierPath];
            [stem moveToPoint:CGPointMake(0, 2)];
            [stem addQuadCurveToPoint:CGPointMake(3.5, 12) controlPoint:CGPointMake(1, 8)];
            stem.lineWidth = 2;
            stem.lineCapStyle = kCGLineCapRound;
            [stem stroke];
            // Four heart-shaped leaves.
            for (int k = 0; k < 4; k++) {
                CGContextSaveGState(c);
                CGContextRotateCTM(c, k * M_PI_2 + M_PI_4);
                [[UIColor colorWithRed:.20 green:.72 blue:.32 alpha:1] setFill];
                UIBezierPath *leaf = [UIBezierPath bezierPath];
                [leaf moveToPoint:CGPointMake(0, -1)];
                [leaf addCurveToPoint:CGPointMake(0, -9.5) controlPoint1:CGPointMake(-5.5, -3) controlPoint2:CGPointMake(-4.5, -9.5)];
                [leaf addCurveToPoint:CGPointMake(0, -1) controlPoint1:CGPointMake(4.5, -9.5) controlPoint2:CGPointMake(5.5, -3)];
                [leaf fill];
                [[UIColor colorWithRed:.12 green:.45 blue:.20 alpha:.55] setStroke];
                leaf.lineWidth = .8;
                [leaf stroke];
                CGContextRestoreGState(c);
            }
            [[UIColor colorWithRed:.35 green:.85 blue:.45 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(-1.6, -1.6, 3.2, 3.2)] fill];
        }];
    });
    return image;
}

+ (UIImage *)doubleDropImage {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
        format.scale = 3;
        image = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(26, 26) format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            CGContextRef c = ctx.CGContext;
            for (int pass = 0; pass < 2; pass++) {
                CGContextSaveGState(c);
                CGContextTranslateCTM(c, pass == 0 ? 9 : 17, pass == 0 ? 10 : 16);
                [[UIColor colorWithRed:.56 green:.83 blue:.96 alpha:pass == 0 ? .75 : 1] setStroke];
                for (int k = 0; k < 3; k++) {
                    CGContextSaveGState(c);
                    CGContextRotateCTM(c, k * M_PI / 3);
                    UIBezierPath *arm = [UIBezierPath bezierPath];
                    [arm moveToPoint:CGPointMake(0, -6)];
                    [arm addLineToPoint:CGPointMake(0, 6)];
                    arm.lineWidth = 1.8;
                    arm.lineCapStyle = kCGLineCapRound;
                    [arm stroke];
                    CGContextRestoreGState(c);
                }
                CGContextRestoreGState(c);
            }
        }];
    });
    return image;
}

+ (UIImage *)rareDropImage {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
        format.scale = 3;
        image = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(26, 26) format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            CGContextRef c = ctx.CGContext;
            CGContextTranslateCTM(c, 13, 13);
            UIBezierPath *star = [UIBezierPath bezierPath];
            for (int k = 0; k < 10; k++) {
                CGFloat radius = (k % 2 == 0) ? 10.5 : 4.4;
                CGFloat angle = -M_PI_2 + k * M_PI / 5;
                CGPoint point = CGPointMake(radius * cos(angle), radius * sin(angle));
                if (k == 0) [star moveToPoint:point]; else [star addLineToPoint:point];
            }
            [star closePath];
            [[UIColor colorWithRed:1 green:.83 blue:.35 alpha:1] setFill];
            [star fill];
            [[UIColor colorWithRed:.85 green:.60 blue:.10 alpha:1] setStroke];
            star.lineWidth = 1;
            [star stroke];
        }];
    });
    return image;
}

- (void)attachBoostIndicatorToView:(UIView *)view {
    if (!view || [view viewWithTag:0xE2B0057]) return;
    UIView *pill = [UIView new];
    pill.tag = 0xE2B0057;
    pill.backgroundColor = [UIColor colorWithRed:.05 green:.03 blue:.12 alpha:.72];
    pill.layer.cornerRadius = 17;
    pill.layer.borderWidth = 1;
    pill.layer.borderColor = [UIColor colorWithRed:.96 green:.77 blue:.26 alpha:.55].CGColor;
    pill.userInteractionEnabled = NO;
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:pill];
    [NSLayoutConstraint activateConstraints:@[
        [pill.trailingAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [pill.bottomAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.bottomAnchor constant:-12],
        [pill.heightAnchor constraintEqualToConstant:34],
    ]];
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 6;
    row.alignment = UIStackViewAlignmentCenter;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [pill addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:9],
        [row.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-9],
        [row.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
    ]];
    __weak UIView *weakPill = pill;
    __weak UIStackView *weakRow = row;
    __weak EZRewardsManager *weakSelf = self;
    void (^refresh)(void) = ^{
        EZRewardsManager *strongSelf = weakSelf;
        UIView *strongPill = weakPill;
        UIStackView *strongRow = weakRow;
        if (!strongSelf || !strongPill || !strongRow) return;
        for (UIView *sub in strongRow.arrangedSubviews.copy) { [strongRow removeArrangedSubview:sub]; [sub removeFromSuperview]; }
        NSDictionary *boosts = [strongSelf.latest[@"boosts"] isKindOfClass:NSDictionary.class] ? strongSelf.latest[@"boosts"] : @{};
        NSArray *order = @[@"lucky", @"double", @"rare"];
        NSDictionary *icons = @{@"lucky": [EZRewardsManager cloverImage], @"double": [EZRewardsManager doubleDropImage], @"rare": [EZRewardsManager rareDropImage]};
        NSInteger shown = 0;
        for (NSString *key in order) {
            id expiry = boosts[key];
            if (![expiry isKindOfClass:NSString.class]) continue;
            static NSISO8601DateFormatter *formatter;
            static dispatch_once_t once;
            dispatch_once(&once, ^{ formatter = [NSISO8601DateFormatter new]; formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds; });
            NSDate *ends = [formatter dateFromString:expiry];
            if (!ends) { formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime; ends = [formatter dateFromString:expiry]; formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds; }
            if (!ends || ends.timeIntervalSinceNow <= 0) continue;
            UIImageView *icon = [[UIImageView alloc] initWithImage:icons[key]];
            icon.contentMode = UIViewContentModeScaleAspectFit;
            [icon.widthAnchor constraintEqualToConstant:24].active = YES;
            [icon.heightAnchor constraintEqualToConstant:24].active = YES;
            [strongRow addArrangedSubview:icon];
            shown++;
        }
        strongPill.hidden = shown == 0;
        if (shown > 0) [strongPill.superview bringSubviewToFront:strongPill];
    };
    refresh();
    // Callers attach from viewDidLoad and keep adding content over the
    // pill; re-front once that synchronous setup has finished.
    dispatch_async(dispatch_get_main_queue(), ^{ refresh(); });
    __block id observer = [[NSNotificationCenter defaultCenter] addObserverForName:EZRewardsDidUpdateNotification object:self queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) { refresh(); }];
    // Boosts expire on their own clock; re-check once a minute while on screen.
    // Once the pill is gone, stop the timer and drop the observer instead
    // of leaving one registered on the shared manager per screen opened.
    // Weak, not __block: a __block timer variable is retained by
    // its own block, so timer -> block -> __block storage ->
    // timer leaked one timer/observer pair per screen opened,
    // even after invalidation.
    __weak NSTimer *weakTimer;
    NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:60 repeats:YES block:^(__unused NSTimer *t) {
        if (!weakPill) {
            [weakTimer invalidate];
            if (observer) [[NSNotificationCenter defaultCenter] removeObserver:observer];
            observer = nil;
            return;
        }
        refresh();
    }];
    weakTimer = timer;
}

+ (UIImage *)snowflakeImage {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
        format.scale = 2;
        image = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(14, 14) format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            CGContextRef c = ctx.CGContext;
            CGContextTranslateCTM(c, 7, 7);
            [[UIColor colorWithWhite:1 alpha:.95] setStroke];
            for (int k = 0; k < 3; k++) {
                CGContextSaveGState(c);
                CGContextRotateCTM(c, k * M_PI / 3);
                UIBezierPath *arm = [UIBezierPath bezierPath];
                [arm moveToPoint:CGPointMake(0, -5.5)];
                [arm addLineToPoint:CGPointMake(0, 5.5)];
                arm.lineWidth = 1.4;
                arm.lineCapStyle = kCGLineCapRound;
                [arm stroke];
                CGContextRestoreGState(c);
            }
            [UIColor.whiteColor setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(-1.2, -1.2, 2.4, 2.4)] fill];
        }];
    });
    return image;
}

+ (CAEmitterLayer *)snowEmitterLayer {
    CAEmitterLayer *layer = [CAEmitterLayer layer];
    layer.emitterShape = kCAEmitterLayerLine;
    layer.renderMode = kCAEmitterLayerUnordered;

    CAEmitterCell *flake = [CAEmitterCell emitterCell];
    flake.contents = (id)[self snowflakeImage].CGImage;
    flake.birthRate = 9;
    flake.lifetime = 18; flake.lifetimeRange = 5;
    flake.velocity = 38; flake.velocityRange = 22;
    flake.emissionLongitude = M_PI_2; flake.emissionRange = .4;
    flake.yAcceleration = 8; flake.xAcceleration = 3;
    flake.spin = 1; flake.spinRange = 2;
    flake.scale = 1.0; flake.scaleRange = .6;
    flake.alphaRange = .35;

    CAEmitterCell *dust = [CAEmitterCell emitterCell];
    dust.contents = (id)RWDotImage(6).CGImage;
    dust.birthRate = 16;
    dust.lifetime = 16; dust.lifetimeRange = 4;
    dust.velocity = 30; dust.velocityRange = 18;
    dust.emissionLongitude = M_PI_2; dust.emissionRange = .5;
    dust.yAcceleration = 6; dust.xAcceleration = 2;
    dust.scale = .7; dust.scaleRange = .5;
    dust.alphaRange = .4; dust.color = [UIColor colorWithWhite:1 alpha:.85].CGColor;

    layer.emitterCells = @[flake, dust];
    return layer;
}

+ (void)sizeSnowEmitter:(CAEmitterLayer *)emitter toBounds:(CGRect)bounds {
    emitter.frame = bounds;
    emitter.emitterPosition = CGPointMake(CGRectGetWidth(bounds) / 2, -12);
    emitter.emitterSize = CGSizeMake(CGRectGetWidth(bounds), 2);
}

+ (NSString *)rewardTextForReward:(NSDictionary *)reward catalog:(NSDictionary *)catalog {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSNumberFormatter *formatter = [[NSNumberFormatter alloc] init];
    formatter.numberStyle = NSNumberFormatterDecimalStyle;
    NSInteger coins = RWInt(reward[@"coins"]);
    if (coins > 0) [parts addObject:[NSString stringWithFormat:NSLocalizedString(@"EZRewards.Coins", nil), [formatter stringFromNumber:@(coins)]]];
    NSDictionary *packs = RWDict(reward[@"packs"]);
    NSInteger giving = RWInt(packs[@"giving"]);
    NSInteger receiving = RWInt(packs[@"receiving"]);
    if (giving > 0) [parts addObject:[NSString stringWithFormat:NSLocalizedString(@"EZRewards.LdGivingLikePack", nil), (long)giving, giving == 1 ? @"" : @"s"]];
    if (receiving > 0) [parts addObject:[NSString stringWithFormat:NSLocalizedString(@"EZRewards.LdReceivingLikePack", nil), (long)receiving, receiving == 1 ? @"" : @"s"]];
    NSInteger snowflakes = RWInt(RWDict(reward[@"items"])[@"flake"]);
    if (snowflakes > 0) [parts addObject:[NSString stringWithFormat:NSLocalizedString(@"EZRewards.Snowflakes", nil), [formatter stringFromNumber:@(snowflakes)]]];
    NSDictionary *boosts = RWDict(reward[@"boost"]);
    NSDictionary *boostCounts = RWDict(reward[@"boost_count"]);
    for (NSString *key in [boosts.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *name = RWString(RWDict(RWDict(catalog)[key])[@"name"]);
        NSInteger minutes = MAX(1, RWInt(boosts[key]) / 60);
        NSInteger boostCount = RWInt(boostCounts[key]);
        if (boostCount > 1) {
            [parts addObject:[NSString stringWithFormat:NSLocalizedString(@"EZRewards.ForLdMinCount", nil), name.length ? name : key, (long)minutes, (long)boostCount]];
        } else {
            [parts addObject:[NSString stringWithFormat:NSLocalizedString(@"EZRewards.ForLdMin", nil), name.length ? name : key, (long)minutes]];
        }
    }
    return [parts componentsJoinedByString:@"  ·  "];
}


#pragma mark - Snowflake redemption

/// Quotes `cost` against the player's snowflakes. The server syncs first,
/// so drops that just landed already count; no client sync is needed.
- (void)quoteSnowflakeCost:(NSInteger)cost
                completion:(void (^)(NSDictionary *quote, NSString *errorMessage, NSInteger status))completion {
    [self performAction:@"quote" params:@{@"cost": @(cost)} attempt:1
        completionWithStatus:^(NSDictionary *json, NSString *errorMessage, NSInteger status) {
        completion(RWDict(json[@"quote"]), errorMessage, status);
    }];
}

- (void)redeemSnowflakeCost:(NSInteger)cost
             idempotencyKey:(NSString *)idempotencyKey
                 completion:(void (^)(NSDictionary *json, NSString *errorMessage, NSInteger status))completion {
    [self performAction:@"redeem"
                 params:@{@"cost": @(cost), @"idempotency_key": idempotencyKey ?: @""}
                attempt:1
        completionWithStatus:completion];
}

- (void)offerSnowflakeRedemptionForCost:(NSInteger)cost
                              presenter:(UIViewController *)presenter
                                  retry:(EZRewardsSnowflakeBlock)retry
                               fallback:(EZRewardsSnowflakeBlock)fallback {
    [self offerSnowflakeRedemptionForCost:cost presenter:presenter
                                    retry:retry fallback:fallback declined:nil];
}

- (void)offerSnowflakeRedemptionForCost:(NSInteger)cost
                              presenter:(UIViewController *)presenter
                                  retry:(EZRewardsSnowflakeBlock)retry
                               fallback:(EZRewardsSnowflakeBlock)fallback
                               declined:(EZRewardsSnowflakeBlock)declined {
    if (cost <= 0 || !presenter || self.snowflakeOfferInFlight) {
        if (fallback) fallback();
        return;
    }
    self.snowflakeOfferInFlight = YES;
    __weak typeof(self) weakSelf = self;
    __weak UIViewController *weakPresenter = presenter;
    // Every exit goes through here so the in-flight flag always clears
    // before the caller's retry / fallback runs.
    void (^finishWith)(EZRewardsSnowflakeBlock) = ^(EZRewardsSnowflakeBlock block) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) strongSelf.snowflakeOfferInFlight = NO;
        if (block) block();
    };

    [self quoteSnowflakeCost:cost completion:^(NSDictionary *quote, NSString *errorMessage, NSInteger status) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        UIViewController *strongPresenter = weakPresenter;
        if (!strongSelf || !strongPresenter || errorMessage || !quote ||
            !RWIsNumber(quote[@"balance"]) || !RWIsNumber(quote[@"shortfall"]) ||
            !RWIsNumber(quote[@"snowflakes"]) || !RWIsNumber(quote[@"snowflakes_needed"])) {
            finishWith(fallback);
            return;
        }
        NSInteger shortfall = RWInt(quote[@"shortfall"]);
        if (shortfall <= 0) {
            // Apply the quote's balance first: preflight callers check
            // the cached balance, so retrying on the stale value would
            // just re-offer and land in the store dialog.
            [[EZEntitlementManager shared] applyKnownBalance:RWInt(quote[@"balance"])];
            // The cached balance was stale and the player can already
            // afford this. Retry once; if the feature still reports
            // insufficient for the same cost right after, fall through
            // instead of looping between the feature and this quote.
            BOOL justRetried = strongSelf.lastSnowflakeAutoRetryCost == cost &&
                strongSelf.lastSnowflakeAutoRetryDate &&
                [strongSelf.lastSnowflakeAutoRetryDate timeIntervalSinceNow] > -120;
            if (justRetried || !retry) {
                finishWith(fallback);
                return;
            }
            strongSelf.lastSnowflakeAutoRetryCost = cost;
            strongSelf.lastSnowflakeAutoRetryDate = [NSDate date];
            finishWith(retry);
            return;
        }
        if (!RWBool(quote[@"can_cover"]) || RWInt(quote[@"snowflakes_needed"]) <= 0) {
            finishWith(fallback);
            return;
        }
        [strongSelf showSnowflakeCardForCost:cost quote:quote presenter:strongPresenter
                                       retry:retry fallback:fallback declined:declined finish:finishWith];
    }];
}

- (void)showSnowflakeCardForCost:(NSInteger)cost
                           quote:(NSDictionary *)initialQuote
                       presenter:(UIViewController *)presenter
                           retry:(EZRewardsSnowflakeBlock)retry
                        fallback:(EZRewardsSnowflakeBlock)fallback
                        declined:(EZRewardsSnowflakeBlock)declined
                          finish:(void (^)(EZRewardsSnowflakeBlock))finish {
    UIWindow *window = presenter.view.window ?: [self activeWindow];
    if (!window) {
        finish(fallback);
        return;
    }
    UIColor *accent = [UIColor colorWithRed:0.56 green:0.83 blue:0.96 alpha:1];
    UIColor *navy = [UIColor colorWithRed:0.05 green:0.11 blue:0.24 alpha:1];

    UIView *overlay = [[UIView alloc] initWithFrame:window.bounds];
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.alpha = 0;
    [window addSubview:overlay];

    UIView *card = [self celebrationCardWithAccent:accent];
    [overlay addSubview:card];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = NO;
    [card addSubview:scroll];

    UIImage *flake = [UIImage systemImageNamed:@"snowflake"
                            withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:34 weight:UIImageSymbolWeightBold]];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[flake imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    icon.tintColor = accent;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    [icon.heightAnchor constraintEqualToConstant:44].active = YES;

    UILabel *title = RWLabel(NSLocalizedString(@"EZRewards.SnowRedeem.Title", nil), 20, UIFontWeightHeavy, UIColor.whiteColor);
    UILabel *costLabel = RWLabel(@"", 15, UIFontWeightMedium, [UIColor colorWithWhite:1 alpha:0.9]);
    UILabel *balanceLabel = RWLabel(@"", 15, UIFontWeightMedium, [UIColor colorWithWhite:1 alpha:0.9]);
    UILabel *shortfallLabel = RWLabel(@"", 15, UIFontWeightMedium, [UIColor colorWithWhite:1 alpha:0.9]);
    UILabel *amountLabel = RWLabel(@"", 16, UIFontWeightSemibold, EZTheme.goldColor);
    UILabel *rateLabel = RWLabel(@"", 13, UIFontWeightMedium, [UIColor colorWithWhite:1 alpha:0.65]);
    UILabel *beforeAfterLabel = RWLabel(@"", 15, UIFontWeightMedium, accent);
    UILabel *statusLabel = RWLabel(@"", 13, UIFontWeightMedium, [UIColor colorWithRed:1 green:0.55 blue:0.5 alpha:1]);
    statusLabel.hidden = YES;
    for (UILabel *label in @[costLabel, balanceLabel, shortfallLabel]) label.textAlignment = NSTextAlignmentLeft;

    UIButton *redeemButton = RWButton(@"", EZTheme.goldColor, navy);
    UIButton *getCoinsButton = RWButton(NSLocalizedString(@"EZRewards.SnowRedeem.GetCoins", nil),
                                        [UIColor colorWithWhite:1 alpha:0.14], UIColor.whiteColor);
    UIButton *notNowButton = RWButton(NSLocalizedString(@"EZRewards.SnowRedeem.NotNow", nil),
                                      UIColor.clearColor, [UIColor colorWithWhite:1 alpha:0.75]);

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        icon, title, costLabel, balanceLabel, shortfallLabel, amountLabel,
        rateLabel, beforeAfterLabel, statusLabel, redeemButton, getCoinsButton, notNowButton]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    [stack setCustomSpacing:12 afterView:title];
    [stack setCustomSpacing:14 afterView:beforeAfterLabel];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    NSLayoutConstraint *preferredWidth = [card.widthAnchor constraintEqualToAnchor:overlay.widthAnchor constant:-32];
    preferredWidth.priority = UILayoutPriorityDefaultHigh;
    // The card wraps the content when it fits and caps at the safe area
    // (scrolling) when long locales or a short screen need more room.
    NSLayoutConstraint *fitHeight = [scroll.heightAnchor constraintEqualToAnchor:stack.heightAnchor];
    fitHeight.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        [card.widthAnchor constraintLessThanOrEqualToConstant:360],
        preferredWidth,
        fitHeight,
        [card.topAnchor constraintGreaterThanOrEqualToAnchor:overlay.safeAreaLayoutGuide.topAnchor constant:16],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:overlay.safeAreaLayoutGuide.bottomAnchor constant:-16],
        [scroll.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [scroll.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
        [scroll.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [scroll.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    // Weak aliases for the blocks below: the overlay hierarchy owns the
    // views, and button actions must not retain them back into a cycle.
    __weak UILabel *weakCostLabel = costLabel;
    __weak UILabel *weakBalanceLabel = balanceLabel;
    __weak UILabel *weakShortfallLabel = shortfallLabel;
    __weak UILabel *weakAmountLabel = amountLabel;
    __weak UILabel *weakRateLabel = rateLabel;
    __weak UILabel *weakBeforeAfterLabel = beforeAfterLabel;
    __weak UILabel *weakStatusLabel = statusLabel;
    __weak UIButton *weakRedeemButton = redeemButton;
    __weak UIButton *weakGetCoinsButton = getCoinsButton;
    __weak UIButton *weakNotNowButton = notNowButton;
    __weak UIView *weakOverlay = overlay;

    __block NSDictionary *quote = initialQuote;
    __block NSString *redeemKey = NSUUID.UUID.UUIDString.lowercaseString;
    __block BOOL busy = NO;
    __block BOOL dismissed = NO;

    void (^updateLabels)(void) = ^{
        NSInteger balance = RWInt(quote[@"balance"]);
        NSInteger shortfall = RWInt(quote[@"shortfall"]);
        NSInteger flakes = RWInt(quote[@"snowflakes"]);
        NSInteger needed = RWInt(quote[@"snowflakes_needed"]);
        NSInteger rate = RWIsNumber(quote[@"rate"]) && RWInt(quote[@"rate"]) > 0 ? RWInt(quote[@"rate"]) : 4;
        weakCostLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZRewards.SnowRedeem.Cost", nil), (long)cost];
        weakBalanceLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZRewards.SnowRedeem.Balance", nil), (long)balance];
        weakShortfallLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZRewards.SnowRedeem.Shortfall", nil), (long)shortfall];
        weakAmountLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZRewards.SnowRedeem.Amount", nil),
                            (long)needed, (long)shortfall];
        weakRateLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZRewards.SnowRedeem.Rate", nil), (long)rate];
        weakBeforeAfterLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZRewards.SnowRedeem.BeforeAfter", nil),
                                 (long)flakes, (long)MAX(0, flakes - needed)];
        [weakRedeemButton setTitle:[NSString stringWithFormat:NSLocalizedString(@"EZRewards.SnowRedeem.RedeemButton", nil), (long)needed]
                      forState:UIControlStateNormal];
    };
    updateLabels();

    __weak typeof(self) weakSelf = self;
    __weak UIViewController *weakPresenter = presenter;
    void (^dismissThen)(EZRewardsSnowflakeBlock) = ^(EZRewardsSnowflakeBlock block) {
        if (dismissed) return;
        dismissed = YES;
        BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
        [UIView animateWithDuration:reduceMotion ? 0 : 0.25 animations:^{
            weakOverlay.alpha = 0;
        } completion:^(BOOL finished) {
            [weakOverlay removeFromSuperview];
            finish(block);
        }];
    };

    [notNowButton addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) {
        if (!busy) dismissThen(declined);
    }] forControlEvents:UIControlEventTouchUpInside];

    [getCoinsButton addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) {
        if (busy) return;
        dismissThen(^{
            if (declined) declined();
            UIViewController *top = weakPresenter;
            while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
                top = top.presentedViewController;
            }
            if (!top) return;
            EZCoinStoreViewController *store = [[EZCoinStoreViewController alloc] init];
            store.showLowCoinsWarning = YES;
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:store];
            nav.modalPresentationStyle = UIModalPresentationFormSheet;
            [top presentViewController:nav animated:YES completion:nil];
        });
    }] forControlEvents:UIControlEventTouchUpInside];

    [redeemButton addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || busy) return;
        busy = YES;
        weakStatusLabel.hidden = YES;
        weakRedeemButton.enabled = NO;
        weakGetCoinsButton.enabled = NO;
        weakNotNowButton.enabled = NO;
        [weakRedeemButton setTitle:NSLocalizedString(@"EZRewards.SnowRedeem.Redeeming", nil)
                      forState:UIControlStateNormal];

        void (^failWithStatus)(NSString *) = ^(NSString *text) {
            busy = NO;
            weakStatusLabel.text = text;
            weakStatusLabel.hidden = NO;
            weakRedeemButton.enabled = YES;
            weakGetCoinsButton.enabled = YES;
            weakNotNowButton.enabled = YES;
            updateLabels();
            [weakRedeemButton setTitle:NSLocalizedString(@"EZRewards.TryAgain", nil)
                              forState:UIControlStateNormal];
        };

        [strongSelf redeemSnowflakeCost:cost idempotencyKey:redeemKey
                             completion:^(NSDictionary *json, NSString *errorMessage, NSInteger status) {
            if (status == 409) {
                // Balance or flakes moved since the quote. Re-quote and
                // show the new exact amount for a fresh confirmation;
                // never redeem at an amount the player did not see.
                [strongSelf quoteSnowflakeCost:cost
                                    completion:^(NSDictionary *newQuote, NSString *quoteError, NSInteger quoteStatus) {
                    if (quoteError || !newQuote || !RWIsNumber(newQuote[@"balance"]) ||
                        !RWIsNumber(newQuote[@"shortfall"]) || !RWIsNumber(newQuote[@"snowflakes"]) ||
                        !RWIsNumber(newQuote[@"snowflakes_needed"])) {
                        failWithStatus(NSLocalizedString(@"EZRewards.SnowRedeem.Failed", nil));
                        return;
                    }
                    if (RWInt(newQuote[@"shortfall"]) <= 0) {
                        [[EZEntitlementManager shared] applyKnownBalance:RWInt(newQuote[@"balance"])];
                        strongSelf.lastSnowflakeAutoRetryCost = cost;
                        strongSelf.lastSnowflakeAutoRetryDate = [NSDate date];
                        dismissThen(retry ?: fallback);
                        return;
                    }
                    if (!RWBool(newQuote[@"can_cover"]) || RWInt(newQuote[@"snowflakes_needed"]) <= 0) {
                        dismissThen(fallback);
                        return;
                    }
                    quote = newQuote;
                    redeemKey = NSUUID.UUID.UUIDString.lowercaseString;
                    busy = NO;
                    weakRedeemButton.enabled = YES;
                    weakGetCoinsButton.enabled = YES;
                    weakNotNowButton.enabled = YES;
                    updateLabels();
                    weakStatusLabel.text = NSLocalizedString(@"EZRewards.SnowRedeem.Changed", nil);
                    weakStatusLabel.hidden = NO;
                }];
                return;
            }
            BOOL redeemed = RWBool(json[@"redeemed"]) || RWInt(json[@"coins_credited"]) > 0;
            if (errorMessage || !redeemed) {
                // Same idempotency key on the next tap, so a request that
                // landed but whose answer was lost cannot spend twice.
                failWithStatus(NSLocalizedString(@"EZRewards.SnowRedeem.Failed", nil));
                return;
            }
            strongSelf.lastSnowflakeAutoRetryCost = cost;
            strongSelf.lastSnowflakeAutoRetryDate = [NSDate date];
            BOOL haveBalance = RWIsNumber(json[@"balance"]);
            if (haveBalance) {
                [[EZEntitlementManager shared] applyKnownBalance:RWInt(json[@"balance"])];
                if (RWDict(strongSelf.latest)) {
                    NSMutableDictionary *latest = [strongSelf.latest mutableCopy];
                    latest[@"balance"] = json[@"balance"];
                    strongSelf.latest = latest;
                    [[NSNotificationCenter defaultCenter]
                        postNotificationName:EZRewardsDidUpdateNotification object:strongSelf];
                }
            }
            // Refresh the collection counts behind the retry; the quote
            // already synced server-side, so this only catches the
            // client cache up and cannot replay drop celebrations.
            [strongSelf syncNow:nil];
            if (haveBalance) {
                dismissThen(retry);
            } else {
                [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {
                    dispatch_async(dispatch_get_main_queue(), ^{ dismissThen(retry); });
                }];
            }
        }];
    }] forControlEvents:UIControlEventTouchUpInside];

    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    if (!reduceMotion) card.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [UIView animateWithDuration:reduceMotion ? 0 : 0.3 delay:0 usingSpringWithDamping:0.82
          initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseOut animations:^{
        overlay.alpha = 1;
        card.transform = CGAffineTransformIdentity;
    } completion:nil];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,
                                    NSLocalizedString(@"EZRewards.SnowRedeem.Title", nil));
}

#pragma mark - Celebrations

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

- (BOOL)rewardsScreenIsVisible {
    UIViewController *vc = [self activeWindow].rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if ([vc isKindOfClass:UINavigationController.class]) vc = ((UINavigationController *)vc).topViewController;
    return [vc isKindOfClass:EZRewardsViewController.class];
}

- (UIView *)celebrationCardWithAccent:(UIColor *)accent {
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor colorWithRed:0.05 green:0.11 blue:0.24 alpha:0.96];
    card.layer.cornerRadius = 18;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = accent.CGColor;
    card.layer.shadowColor = accent.CGColor;
    card.layer.shadowOpacity = 0.55;
    card.layer.shadowRadius = 14;
    card.layer.shadowOffset = CGSizeZero;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    return card;
}

/// Pins a compact card to the top of the screen, under the status bar, so the reels stay visible.
- (void)placeCard:(UIView *)card inOverlay:(UIView *)overlay content:(UIView *)content window:(UIWindow *)window {
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [overlay addSubview:card];
    NSLayoutConstraint *preferred = [card.widthAnchor constraintEqualToAnchor:overlay.widthAnchor constant:-24];
    preferred.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:10],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [card.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [card.topAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.topAnchor constant:8],
        [card.widthAnchor constraintLessThanOrEqualToConstant:340],
        preferred,
    ]];
}

/// The card drops in from above the screen and settles with a small bounce.
- (void)dropIn:(UIView *)card {
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    CGFloat distance = CGRectGetMaxY(card.frame) + 24;
    card.transform = CGAffineTransformMakeTranslation(0, -distance);
    [UIView animateWithDuration:0.65 delay:0 usingSpringWithDamping:0.6 initialSpringVelocity:6
                        options:UIViewAnimationOptionCurveEaseOut animations:^{
        card.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)pulse:(UIView *)view {
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    pulse.fromValue = @1.0;
    pulse.toValue = @1.15;
    pulse.duration = 0.5;
    pulse.autoreverses = YES;
    pulse.repeatCount = 6;
    pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [view.layer addAnimation:pulse forKey:@"pulse"];
}

/// A short sparkle burst from the card's icon. Small and brief, nothing falls across the reels.
- (void)sparkleInOverlay:(UIView *)overlay from:(CGPoint)origin accent:(UIColor *)accent {
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    CAEmitterLayer *sparks = [CAEmitterLayer layer];
    sparks.frame = overlay.bounds;
    sparks.emitterPosition = origin;
    sparks.emitterShape = kCAEmitterLayerPoint;
    sparks.renderMode = kCAEmitterLayerAdditive;
    NSMutableArray *cells = [NSMutableArray array];
    for (UIColor *color in @[accent, UIColor.whiteColor, EZTheme.goldColor]) {
        CAEmitterCell *cell = [CAEmitterCell emitterCell];
        cell.contents = (id)RWSparkImage().CGImage;
        cell.color = color.CGColor;
        cell.birthRate = 28;
        cell.lifetime = 0.9; cell.lifetimeRange = 0.3;
        cell.velocity = 110; cell.velocityRange = 40;
        cell.emissionRange = 2 * M_PI;
        cell.scale = 0.45; cell.scaleRange = 0.25; cell.scaleSpeed = -0.2;
        cell.alphaSpeed = -1.0;
        cell.spin = 2; cell.spinRange = 4;
        [cells addObject:cell];
    }
    sparks.emitterCells = cells;
    sparks.birthRate = 1;
    [overlay.layer addSublayer:sparks];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ sparks.birthRate = 0; });
}

- (void)fadeOutAndRemove:(UIView *)overlay slideUp:(UIView *)card completion:(dispatch_block_t)completion {
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    [UIView animateWithDuration:reduceMotion ? 0 : 0.3 animations:^{
        overlay.alpha = 0;
        if (!reduceMotion) card.transform = CGAffineTransformMakeTranslation(0, -(CGRectGetMaxY(card.frame) + 24));
    } completion:^(BOOL finished) {
        [overlay removeFromSuperview];
        if (completion) completion();
    }];
}

- (void)showDropCelebration:(NSDictionary *)drop window:(UIWindow *)window done:(dispatch_block_t)done {
    NSDictionary *item = [self itemNamed:RWString(drop[@"item_id"])];
    NSInteger qty = MAX(1, RWInt(drop[@"qty"]));
    NSString *name = RWString(qty == 1 ? item[@"name"] : item[@"plural"]);
    if (name.length == 0) name = @"items";
    BOOL doubled = [drop[@"doubled"] respondsToSelector:@selector(boolValue)] && [drop[@"doubled"] boolValue];
    UIColor *accent = [EZRewardsManager colorFromHex:RWString(item[@"color"]) fallback:EZTheme.goldColor];

    // Gameplay stays tappable underneath: the overlay never takes touches.
    UIView *overlay = [[UIView alloc] initWithFrame:window.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.userInteractionEnabled = NO;
    [window addSubview:overlay];

    UIImage *symbol = [UIImage systemImageNamed:RWString(item[@"symbol"])
                              withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:30 weight:UIImageSymbolWeightBold]]
                      ?: [UIImage systemImageNamed:@"circle.fill"];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[symbol imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    icon.tintColor = accent;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    [icon.widthAnchor constraintEqualToConstant:44].active = YES;
    [icon.heightAnchor constraintEqualToConstant:44].active = YES;

    UILabel *title = RWLabel(doubled ? NSLocalizedString(@"EZRewards.CongratsDoubleDrops", nil) : NSLocalizedString(@"EZRewards.Congrats", nil), 20, UIFontWeightHeavy, EZTheme.goldColor);
    UILabel *subtitle = RWLabel([NSString stringWithFormat:NSLocalizedString(@"EZRewards.YouVeFoundLd", nil), (long)qty, name], 16, UIFontWeightSemibold, UIColor.whiteColor);
    title.textAlignment = NSTextAlignmentLeft;
    subtitle.textAlignment = NSTextAlignmentLeft;
    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[title, subtitle]];
    text.axis = UILayoutConstraintAxisVertical;
    text.spacing = 1;

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[icon, text]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;

    UIView *card = [self celebrationCardWithAccent:accent];
    card.isAccessibilityElement = YES;
    card.accessibilityLabel = [NSString stringWithFormat:NSLocalizedString(@"EZRewards.CongratsYouVeFoundLd", nil), (long)qty, name];
    [self placeCard:card inOverlay:overlay content:row window:window];
    [overlay layoutIfNeeded];
    [self dropIn:card];
    [self pulse:icon];
    CGPoint iconCenter = [overlay convertPoint:CGPointMake(CGRectGetMidX(icon.bounds), CGRectGetMidY(icon.bounds)) fromView:icon];
    [self sparkleInOverlay:overlay from:iconCenter accent:accent];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, card.accessibilityLabel);
    UINotificationFeedbackGenerator *haptic = [[UINotificationFeedbackGenerator alloc] init];
    [haptic notificationOccurred:UINotificationFeedbackTypeSuccess];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCelebrationSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self fadeOutAndRemove:overlay slideUp:card completion:done];
    });
}

- (void)showTaskCelebration:(NSDictionary *)task window:(UIWindow *)window done:(dispatch_block_t)done {
    NSString *taskId = RWString(task[@"id"]);
    NSString *rewardText = [EZRewardsManager rewardTextForReward:RWDict(task[@"reward"]) catalog:RWDict(self.latest[@"boost_catalog"])];
    UIColor *accent = EZTheme.goldColor;
    UIColor *navy = [UIColor colorWithRed:0.05 green:0.11 blue:0.24 alpha:1];

    // Pinned to the top like the drop card, with no dimming. Only the card itself takes touches.
    RWPassthroughView *overlay = [[RWPassthroughView alloc] initWithFrame:window.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [window addSubview:overlay];

    UIImage *trophy = [UIImage systemImageNamed:@"trophy.fill"
                              withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:28 weight:UIImageSymbolWeightBold]];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[trophy imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    icon.tintColor = accent;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    [icon.widthAnchor constraintEqualToConstant:40].active = YES;
    [icon.heightAnchor constraintEqualToConstant:40].active = YES;

    UILabel *title = RWLabel(NSLocalizedString(@"EZRewards.TaskComplete", nil), 20, UIFontWeightHeavy, accent);
    UILabel *taskLabel = RWLabel(RWString(task[@"title"]), 15, UIFontWeightSemibold, UIColor.whiteColor);
    UILabel *rewardLabel = RWLabel(rewardText, 13, UIFontWeightMedium, [UIColor colorWithRed:0.56 green:0.83 blue:0.96 alpha:1]);
    UILabel *status = RWLabel(@"", 13, UIFontWeightMedium, [UIColor colorWithRed:1 green:0.55 blue:0.5 alpha:1]);
    for (UILabel *label in @[title, taskLabel, rewardLabel, status]) label.textAlignment = NSTextAlignmentLeft;
    status.hidden = YES;
    rewardLabel.hidden = rewardText.length == 0;

    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[title, taskLabel, rewardLabel, status]];
    text.axis = UILayoutConstraintAxisVertical;
    text.spacing = 1;

    UIStackView *top = [[UIStackView alloc] initWithArrangedSubviews:@[icon, text]];
    top.axis = UILayoutConstraintAxisHorizontal;
    top.alignment = UIStackViewAlignmentCenter;
    top.spacing = 12;

    UIButton *claim = [UIButton buttonWithType:UIButtonTypeSystem];
    [claim setTitle:NSLocalizedString(@"EZRewards.ClaimReward", nil) forState:UIControlStateNormal];
    claim.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    [claim setTitleColor:navy forState:UIControlStateNormal];
    claim.backgroundColor = accent;
    claim.layer.cornerRadius = 11;
    [claim.heightAnchor constraintEqualToConstant:40].active = YES;

    UIButton *later = [UIButton buttonWithType:UIButtonTypeSystem];
    [later setTitle:NSLocalizedString(@"EZRewards.Later", nil) forState:UIControlStateNormal];
    later.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    [later setTitleColor:[UIColor colorWithWhite:1 alpha:0.75] forState:UIControlStateNormal];
    later.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    later.layer.cornerRadius = 11;
    [later.heightAnchor constraintEqualToConstant:40].active = YES;
    [later.widthAnchor constraintEqualToConstant:84].active = YES;

    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[claim, later]];
    buttons.axis = UILayoutConstraintAxisHorizontal;
    buttons.spacing = 8;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[top, buttons]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;

    UIView *card = [self celebrationCardWithAccent:accent];
    [self placeCard:card inOverlay:overlay content:stack window:window];
    [overlay layoutIfNeeded];
    [self dropIn:card];
    [self pulse:icon];
    CGPoint iconCenter = [overlay convertPoint:CGPointMake(CGRectGetMidX(icon.bounds), CGRectGetMidY(icon.bounds)) fromView:icon];
    [self sparkleInOverlay:overlay from:iconCenter accent:accent];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,
                                    [NSString stringWithFormat:NSLocalizedString(@"EZRewards.TaskCompleteADFE", nil), RWString(task[@"title"])]);
    UINotificationFeedbackGenerator *haptic = [[UINotificationFeedbackGenerator alloc] init];
    [haptic notificationOccurred:UINotificationFeedbackTypeSuccess];

    __block BOOL finished = NO;
    __block BOOL claimInFlight = NO;
    __block NSUInteger dismissGeneration = 0;
    dispatch_block_t finish = ^{
        if (finished) return;
        finished = YES;
        [self fadeOutAndRemove:overlay slideUp:card completion:done];
    };
    // The card no longer dims the game, so ignoring it must not leave it
    // pinned over the top of the screen forever or stall every later
    // celebration behind it (showingBanner only clears when done runs).
    // Dismiss it like Later after a few seconds unless a claim is in
    // flight; a failed claim re-arms the timer (generation-guarded, so
    // Try again gets a full window) instead of the original timer
    // cutting it short.
    dispatch_block_t scheduleAutoDismiss = ^{
        NSUInteger generation = ++dismissGeneration;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!finished && !claimInFlight && generation == dismissGeneration) finish();
        });
    };
    scheduleAutoDismiss();
    [later addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) { finish(); }] forControlEvents:UIControlEventTouchUpInside];

    __weak UIButton *weakClaim = claim;
    [claim addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) {
        UIButton *button = weakClaim;
        claimInFlight = YES;
        button.enabled = NO;
        status.hidden = YES;
        [button setTitle:NSLocalizedString(@"EZRewards.Claiming", nil) forState:UIControlStateNormal];
        [self claimTask:taskId completion:^(NSDictionary *json, NSString *errorMessage) {
            if (errorMessage) {
                claimInFlight = NO;
                scheduleAutoDismiss();
                status.text = errorMessage;
                status.hidden = NO;
                [button setTitle:NSLocalizedString(@"EZRewards.TryAgain", nil) forState:UIControlStateNormal];
                button.enabled = YES;
                return;
            }
            [self showCoinPotCelebrationForReward:RWDict(task[@"reward"])];
            title.text = NSLocalizedString(@"EZRewards.Claimed", nil);
            taskLabel.text = rewardText.length ? rewardText : NSLocalizedString(@"EZRewards.RewardAdded", nil);
            rewardLabel.hidden = YES;
            buttons.hidden = YES;
            [self sparkleInOverlay:overlay from:iconCenter accent:accent];
            UINotificationFeedbackGenerator *claimedHaptic = [[UINotificationFeedbackGenerator alloc] init];
            [claimedHaptic notificationOccurred:UINotificationFeedbackTypeSuccess];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ finish(); });
        }];
    }] forControlEvents:UIControlEventTouchUpInside];
}


- (void)showCoinPotCelebrationForReward:(NSDictionary *)reward {
    NSInteger coins = RWInt(reward[@"coins"]);
    if (coins <= 0) return;
    UIWindow *window = [self activeWindow];
    if (!window) return;
    NSInteger newBalance = RWInt(self.latest[@"balance"]);

    UIView *overlay = [[UIView alloc] initWithFrame:window.bounds];
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.alpha = 0;
    [window addSubview:overlay];

    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 280, 320)];
    card.center = CGPointMake(CGRectGetMidX(overlay.bounds), CGRectGetMidY(overlay.bounds));
    card.backgroundColor = [UIColor colorWithRed:0.08 green:0.08 blue:0.14 alpha:1.0];
    card.layer.cornerRadius = 24;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.0 alpha:0.6].CGColor;
    card.transform = CGAffineTransformMakeScale(0.7, 0.7);
    [overlay addSubview:card];

    EZCoinPotView *pot = [[EZCoinPotView alloc] initWithFrame:CGRectMake(90, 20, 100, 110)];
    pot.coinImage = [UIImage imageNamed:@"EZCoin"];
    [card addSubview:pot];

    UILabel *headline = [[UILabel alloc] initWithFrame:CGRectMake(20, 138, 240, 30)];
    headline.adjustsFontSizeToFitWidth = YES;
    headline.minimumScaleFactor = 0.5;
    headline.text = NSLocalizedString(@"EZCoinStore.Celebration.CoinsAdded", nil);
    headline.font = [UIFont boldSystemFontOfSize:20];
    headline.textColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.0 alpha:1.0];
    headline.textAlignment = NSTextAlignmentCenter;
    [card addSubview:headline];

    UILabel *amount = [[UILabel alloc] initWithFrame:CGRectMake(20, 172, 240, 28)];
    amount.adjustsFontSizeToFitWidth = YES;
    amount.minimumScaleFactor = 0.5;
    amount.text = [NSString stringWithFormat:NSLocalizedString(@"EZCoinStore.Celebration.AmountFormat", nil), (long)coins];
    amount.font = [UIFont boldSystemFontOfSize:26];
    amount.textColor = UIColor.whiteColor;
    amount.textAlignment = NSTextAlignmentCenter;
    [card addSubview:amount];

    UIButton *dismiss = [UIButton buttonWithType:UIButtonTypeSystem];
    dismiss.frame = CGRectMake(40, 248, 200, 44);
    dismiss.backgroundColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.0 alpha:1.0];
    dismiss.layer.cornerRadius = 12;
    dismiss.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [dismiss setTitle:NSLocalizedString(@"EZCoinStore.Celebration.Sweet", nil) forState:UIControlStateNormal];
    [dismiss setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    [card addSubview:dismiss];

    __block BOOL dismissed = NO;
    void (^dismissNow)(void) = ^{
        if (dismissed) return;
        dismissed = YES;
        [UIView animateWithDuration:0.25 animations:^{ overlay.alpha = 0; }
                         completion:^(BOOL done) { [overlay removeFromSuperview]; }];
    };
    [dismiss addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) { dismissNow(); }]
      forControlEvents:UIControlEventTouchUpInside];

    [UIView animateWithDuration:0.4 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0.5 options:0
                     animations:^{ overlay.alpha = 1; card.transform = CGAffineTransformIdentity; }
                     completion:^(BOOL done) {
        [pot updateBalance:MAX(0, newBalance - coins) includedCoins:MAX(1, newBalance) animated:NO];
        [pot animateCoinToss:coins completion:^{
            [pot updateBalance:newBalance includedCoins:MAX(1, newBalance) animated:YES];
        }];
        // Auto-dismiss a couple of seconds after the coins land.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ dismissNow(); });
    }];
}

- (void)showNextBanner {
    if (self.showingBanner || self.pendingBanners.count == 0) return;
    UIWindow *window = [self activeWindow];
    if (!window) { [self.pendingBanners removeAllObjects]; return; }

    // A long catch-up should not queue minutes of drop cards. Task cards always stay.
    NSInteger dropsKept = 0;
    for (NSInteger i = 0; i < (NSInteger)self.pendingBanners.count; ) {
        if ([self.pendingBanners[i][@"kind"] isEqualToString:@"drop"] && ++dropsKept > kMaxCelebrations) {
            [self.pendingBanners removeObjectAtIndex:i];
        } else {
            i++;
        }
    }

    NSDictionary *next = self.pendingBanners.firstObject;
    [self.pendingBanners removeObjectAtIndex:0];
    self.showingBanner = YES;
    dispatch_block_t done = ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            self.showingBanner = NO;
            [self showNextBanner];
        });
    };
    if ([next[@"kind"] isEqualToString:@"task"]) {
        [self showTaskCelebration:next[@"data"] window:window done:done];
    } else {
        [self showDropCelebration:next[@"data"] window:window done:done];
    }
}

@end
