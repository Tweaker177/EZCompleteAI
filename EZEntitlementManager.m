// EZEntitlementManager.m
// EZCompleteUI
//
// Purpose:
//   iOS client wrapper around the Supabase Edge Function "check-entitlement".
//   Responsible for packaging feature-check and usage-logging requests, caching
//   the coin balance locally for immediate UI updates, and handling post-completion
//   accounting (image counts, token refunds). The actual entitlement logic and
//   ledger writes happen server-side in the edge function.
//
//   EZAuthManager provides the JWT for every request — never read accessToken
//   directly. Always call getValidAccessToken: so expired tokens are refreshed
//   before a request is sent.
//
// Changes:
//   - postEntitlementBody: now calls [EZAuthManager shared] getValidAccessToken:
//     instead of reading the raw accessToken property, which could be expired
//     after the app has been backgrounded. This is the fix for the "invalid token"
//     error users saw on the first action after returning from background.
//   - Factored the actual network call into executeEntitlementRequest:token:
//     retryOnAuthFailure:completion: (private). If the edge function returns HTTP
//     401 (token accepted by the device but rejected server-side), the method
//     refreshes the session and retries once before surfacing an error to the caller.
//     This handles the edge case where the device clock drift or a server-side
//     token revocation causes a rejection even after a local expiry check passes.
//   - Added a richer checkEntitlementForFeature:quantity:prompt:model:quality:size:
//     isEdit:completion: overload. The original 5-param version never sent quality,
//     size, or is_edit at all — only the flattened feature-tier string (image_low/
//     medium/high) — so an image request's pre-flight cost estimate was always
//     computed as if quality were unknown, which check-entitlement's estimator
//     conservatively (and, without the real value, correctly) treats as "high."
//     Every image request was being estimated at high-quality cost regardless of
//     what was actually selected, edit or not. The 5-param version now just
//     delegates to the new one with quality/size/isEdit omitted, for callers with
//     no meaningful quality/size concept — no duplicated request-building logic.

#import "EZEntitlementManager.h"
#import "EZAuthManager.h"
#import "EZCoinStoreViewController.h"
#import "EZTTSLibraryManager.h"
#import "EZSoundLibraryManager.h"
#import "EZMusicLibraryManager.h"
#import "EZTheme.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>

static NSString *const kSupabaseURL = @"https://spuoimtqofhbdzosrbng.supabase.co";
// Persisted purchase flag, keyed to the account the server verified it
// for, so a paying user who relaunches offline still exports (the
// header's promise). EZAuthManager signOut removes both keys.
static NSString *const kEZHasEverPurchasedKey = @"EZEntitlement.hasEverPurchased";
static NSString *const kEZHasEverPurchasedAccountKey =
    @"EZEntitlement.hasEverPurchasedAccountID";
// Persisted access expiry (epoch seconds), same account keying as
// the purchase flag: an offline relaunch honours access only while
// the stamped expiry is still in the future.
static NSString *const kEZAccessExpiresAtKey =
    @"EZEntitlement.accessExpiresAt";

@interface EZEntitlementManager ()
@property (nonatomic, readwrite, nullable) NSNumber *coinBalance;
@property (nonatomic, readwrite, nullable) NSString *currentTier;
@property (nonatomic, readwrite, nullable) NSString *currentStatus;
@property (nonatomic, readwrite) BOOL hasEverPurchased;
@property (nonatomic, readwrite, nullable) NSDate *accessExpiresAt;
/// Server-decided access_active from the last response; nil until
/// the server has answered.
@property (nonatomic, strong, nullable) NSNumber *serverAccessActive;
@property (nonatomic, readwrite, nullable) NSString *lastLogID;
/// The paywall card currently on screen, if any — a second gate firing
/// while one is up must not stack another card under it.
@property (nonatomic, weak, nullable) UIView *purchaseGateOverlay;
/// YES while a gate's refresh-before-deny round trip is running, so a
/// double tap cannot run `proceed` (or the paywall) twice.
@property (nonatomic) BOOL purchaseGateCheckInFlight;
/// Account the cached hasEverPurchased belongs to. The flag is only
/// honoured while this matches the signed-in account, so switching
/// accounts never inherits the previous account's purchase.
@property (nonatomic, copy, nullable) NSString *hasEverPurchasedAccountID;
/// YES once the server has confirmed hasEverPurchased in this
/// session (as opposed to the persisted value from an earlier
/// launch). Only a session-verified purchase skips the export
/// round trip; the persisted value is the offline fallback.
@property (nonatomic) BOOL hasEverPurchasedVerifiedThisSession;
/// YES while an export gate's check_export round trip is running.
/// Further export taps queue their proceed blocks instead of being
/// silently swallowed.
@property (nonatomic) BOOL exportGateCheckInFlight;
/// Server-decided watermark-removal eligibility from the last
/// check-entitlement response (watermark_removal_allowed); nil
/// until the server has answered, when the tier allowlist in
/// canRemoveWatermark is the fallback.
@property (nonatomic, strong, nullable) NSNumber *serverWatermarkRemovalAllowed;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *pendingExportRequests;
- (nullable UIViewController *)ez_fallbackPresenter;
+ (double)ez_measuredDurationOfFileAtURL:(NSURL *)url;
- (NSMutableDictionary<NSString *, NSMutableDictionary *> *)
    ez_manifestClassificationByFilename;
- (BOOL)ez_lookupManifestFilename:(NSString *)filename
             inClassification:(NSDictionary<NSString *, NSMutableDictionary *> *)byFilename
                             kind:(EZExportKind *)kind
                           edited:(BOOL *)edited
                         duration:(double *)duration;
@end

@implementation EZEntitlementManager

// ── Singleton ─────────────────────────────────────────────────────────────────

+ (instancetype)shared {
    static EZEntitlementManager *sharedInstance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ sharedInstance = [[self alloc] init]; });
    return sharedInstance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _coinBalance   = nil;
        _currentTier   = nil;
        _currentStatus = nil;
        // Restore the persisted purchase flag with the account it was
        // verified for; the getter refuses it for any other account.
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        _hasEverPurchasedAccountID =
            [defaults stringForKey:kEZHasEverPurchasedAccountKey];
        _hasEverPurchased = _hasEverPurchasedAccountID.length > 0 &&
            [defaults boolForKey:kEZHasEverPurchasedKey];
        NSTimeInterval accessExpiry =
            [defaults doubleForKey:kEZAccessExpiresAtKey];
        _accessExpiresAt = (_hasEverPurchasedAccountID.length > 0 &&
                            accessExpiry > 0)
            ? [NSDate dateWithTimeIntervalSince1970:accessExpiry] : nil;
        _lastLogID     = nil;
    }
    return self;
}

- (BOOL)hasEverPurchased {
    if (!_hasEverPurchased) return NO;
    NSString *currentAccountID = [EZAuthManager shared].userId;
    // Signed out, or a different account than the one the server
    // verified the purchase for: the cached flag does not apply.
    if (!currentAccountID.length ||
        ![currentAccountID isEqualToString:self.hasEverPurchasedAccountID])
        return NO;
    return YES;
}

- (BOOL)hasActiveAccess {
    // A different account than the one the cached state was verified
    // for inherits nothing (same rule as hasEverPurchased).
    NSString *currentAccountID = [EZAuthManager shared].userId;
    if (!currentAccountID.length ||
        (self.hasEverPurchasedAccountID.length > 0 &&
         ![currentAccountID isEqualToString:self.hasEverPurchasedAccountID]))
        return NO;
    if (self.serverAccessActive)
        return self.serverAccessActive.boolValue;
    if (self.accessExpiresAt)
        return [self.accessExpiresAt timeIntervalSinceNow] > 0;
    // No expiry stamped yet (older server / grant not landed): the
    // legacy ever-purchased flag decides, so nobody is locked out
    // by the tracking deploy itself.
    return self.hasEverPurchased;
}

- (BOOL)canRemoveWatermark {
    // The server's word wins when it has answered; the allowlist
    // below mirrors it for the window before the first response.
    if (self.serverWatermarkRemovalAllowed)
        return self.serverWatermarkRemovalAllowed.boolValue;
    if (!self.hasActiveAccess) return NO;
    // $20/mo-or-higher tiers and their annual equivalents. Basic
    // ($5/wk), Standard ($10) and Pro ($15) stay watermarked.
    static NSSet<NSString *> *tiers;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        tiers = [NSSet setWithObjects:
            @"ultra", @"ultra_annual",
            @"power", @"power_annual",
            @"enterprise", @"enterprise_annual", nil];
    });
    return [tiers containsObject:self.currentTier ?: @""];
}

- (BOOL)hasActiveSubscription {
    if (![self.currentStatus isEqualToString:@"active"]) return NO;
    if (self.currentTier.length == 0) return NO;
    // "basic" is also the free welcome-row tier name, so it only proves a
    // paid subscription when the account has actually purchased (the
    // grandfathered $4.99/mo Basic plan). Every other tier name —
    // basic_weekly, standard, pro, ultra, power, enterprise and their
    // annual variants — exists only as a paid plan.
    if ([self.currentTier isEqualToString:@"basic"] && !self.hasEverPurchased)
        return NO;
    return YES;
}

// ── Feature key mapping ───────────────────────────────────────────────────────
// Returns the string identifier the edge function expects for each feature.
// Keep this in sync with the feature enum in EZEntitlementManager.h and the
// feature keys defined in the check-entitlement edge function.

- (NSString *)featureStringForFeature:(EZFeature)feature {
    switch (feature) {
        case EZFeatureChatMini:        return @"chat_mini";
        case EZFeatureChatGPT4o:       return @"chat_standard";
        case EZFeatureImageLow:        return @"image_low";
        case EZFeatureImageMedium:     return @"image_medium";
        case EZFeatureImageHigh:       return @"image_high";
        case EZFeatureDalle3Standard:  return @"dalle3_standard";
        case EZFeatureDalle3HD:        return @"dalle3_hd";
        case EZFeatureSora10s:         return @"sora_10s";
        case EZFeatureSoraPro10s:      return @"sora_pro_10s";
        case EZFeatureTTS500Chars:     return @"tts";
        case EZFeatureVoiceClone:      return @"voice_clone";
        case EZFeatureWhisperMinute:   return @"whisper_minute";
    }
}

// ── Internal POST with auth + retry ──────────────────────────────────────────
// Gets a validated (possibly freshly refreshed) token, then delegates to
// executeEntitlementRequest:. Callers never need to think about token state.

- (void)postEntitlementBody:(NSDictionary *)bodyDict
                 completion:(void(^)(NSDictionary * _Nullable json, NSError * _Nullable error))completion {
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *authError) {
        if (!token) {
            // Auth manager couldn't produce a valid token — session is gone
            NSError *noTokenError = authError ?: [NSError errorWithDomain:@"EZEntitlement"
                code:401 userInfo:@{NSLocalizedDescriptionKey: @"Not logged in."}];
            // getValidAccessToken: already dispatches to main queue
            completion(nil, noTokenError);
            return;
        }
        [self executeEntitlementRequest:bodyDict
                                  token:token
                     retryOnAuthFailure:YES
                             completion:completion];
    }];
}

// ── Network execution with 401 retry ─────────────────────────────────────────
// Separated from postEntitlementBody: so the retry path can call back in with
// a fresh token and retryOnAuthFailure:NO to prevent infinite loops.
//
// Why retry at all: getValidAccessToken: validates expiry locally, but the server
// can still reject a token due to clock skew, a revocation, or a Supabase key
// rotation. One retry with a freshly issued token covers these cases cleanly.

- (void)executeEntitlementRequest:(NSDictionary *)bodyDict
                            token:(NSString *)bearerToken
               retryOnAuthFailure:(BOOL)shouldRetry
                       completion:(void(^)(NSDictionary * _Nullable json, NSError * _Nullable error))completion {
    NSURL *endpointURL = [NSURL URLWithString:[kSupabaseURL
        stringByAppendingString:@"/functions/v1/check-entitlement"]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:endpointURL];
    request.HTTPMethod      = @"POST";
    request.timeoutInterval = 15;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:[NSString stringWithFormat:@"Bearer %@", bearerToken]
   forHTTPHeaderField:@"Authorization"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:bodyDict options:0 error:nil];

    [[[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *responseBody, NSURLResponse *urlResponse, NSError *networkError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (networkError) {
                completion(nil, networkError);
                return;
            }

            NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)urlResponse;
            NSDictionary *json = [NSJSONSerialization
                JSONObjectWithData:responseBody ?: [NSData data] options:0 error:nil];
            // A non-dictionary payload (array, string, or a bare `null`)
            // must never reach the field reads below: NSNull answers
            // neither boolValue nor objectForKeyedSubscript:, so an
            // unguarded read would crash. Treat it as no payload.
            if (![json isKindOfClass:NSDictionary.class]) json = nil;

            if (httpResponse.statusCode == 401 && shouldRetry) {
                // The server rejected our token. Force a session refresh and retry once.
                // This handles clock skew and server-side revocations that pass local
                // expiry checks but fail server-side validation.
                [[EZAuthManager shared] refreshSessionIfNeeded:^(NSString *freshToken, NSError *refreshError) {
                    if (freshToken) {
                        [self executeEntitlementRequest:bodyDict
                                                  token:freshToken
                                     retryOnAuthFailure:NO  // Never retry more than once
                                             completion:completion];
                    } else {
                        // Session is truly gone — surface a clear error
                        NSError *sessionError = [NSError errorWithDomain:@"EZEntitlement"
                            code:401 userInfo:@{NSLocalizedDescriptionKey:
                                @"Session expired. Please sign in again."}];
                        completion(nil, sessionError);
                    }
                }];
                return;
            }

            completion(json, nil);
        });
    }] resume];
}

// ── Prompt truncation ─────────────────────────────────────────────────────────
// Logs just enough of the prompt to identify the request server-side (first
// sentence up to 120 chars). Avoids sending full prompts to the accounting layer.

- (NSString *)truncatePrompt:(NSString *)prompt {
    if (!prompt.length) return @"";

    NSUInteger characterLimit = 120;
    NSRange searchRange = NSMakeRange(0, MIN(prompt.length, characterLimit));
    NSCharacterSet *sentenceEnders = [NSCharacterSet characterSetWithCharactersInString:@".?!\n"];
    NSRange sentenceEnd = [prompt rangeOfCharacterFromSet:sentenceEnders options:0 range:searchRange];

    if (sentenceEnd.location != NSNotFound && sentenceEnd.location > 10) {
        return [prompt substringToIndex:sentenceEnd.location + 1];
    }
    if (prompt.length <= characterLimit) return prompt;
    // Cut on a composed-character boundary: a hard cut at 120 can split
    // a surrogate pair (emoji), leaving a lone surrogate that
    // NSJSONSerialization refuses — the whole request body then encodes
    // to nil and the check fails spuriously.
    NSRange safeRange = [prompt rangeOfComposedCharacterSequencesForRange:
        NSMakeRange(0, characterLimit)];
    return [[prompt substringWithRange:safeRange] stringByAppendingString:@"…"];
}

// ── Apply server response fields ──────────────────────────────────────────────
// Only updates cached values when the server actually returned them —
// never overwrites a valid cached value with nil or a missing key.

- (void)applyResponseFields:(NSDictionary *)json {
    // Type-check every field: a server shape change must never put
    // an NSNull or wrong-class value into a typed property, where the
    // next balance/tier read on any screen would crash.
    if ([json[@"balance"] isKindOfClass:[NSNumber class]]) {
        self.coinBalance = json[@"balance"];
    }
    if ([json[@"tier"] isKindOfClass:[NSString class]]) {
        self.currentTier = json[@"tier"];
    }
    if ([json[@"status"] isKindOfClass:[NSString class]]) {
        self.currentStatus = json[@"status"];
        if ([self.currentStatus isEqualToString:@"coins_only"] &&
            (!json[@"tier"] || json[@"tier"] == [NSNull null])) {
            self.currentTier = nil;
        }
    }
    if ([json[@"watermark_removal_allowed"] respondsToSelector:@selector(boolValue)]) {
        self.serverWatermarkRemovalAllowed =
            @([json[@"watermark_removal_allowed"] boolValue]);
    }
    if ([json[@"has_ever_purchased"] respondsToSelector:@selector(boolValue)]) {
        BOOL purchased = [json[@"has_ever_purchased"] boolValue];
        NSString *accountID = [EZAuthManager shared].userId;
        self.hasEverPurchased = purchased;
        self.hasEverPurchasedAccountID = accountID;
        self.hasEverPurchasedVerifiedThisSession = YES;
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        if (accountID.length > 0) {
            [defaults setBool:purchased forKey:kEZHasEverPurchasedKey];
            [defaults setObject:accountID
                         forKey:kEZHasEverPurchasedAccountKey];
        } else {
            [defaults removeObjectForKey:kEZHasEverPurchasedKey];
            [defaults removeObjectForKey:kEZHasEverPurchasedAccountKey];
        }
    }
    if ([json[@"access_active"] respondsToSelector:@selector(boolValue)] &&
        json[@"access_active"] != [NSNull null]) {
        self.serverAccessActive = @([json[@"access_active"] boolValue]);
    }
    if ([json[@"access_expires_at"] isKindOfClass:[NSString class]]) {
        NSDateFormatter *iso = [[NSDateFormatter alloc] init];
        iso.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        iso.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX";
        NSDate *expiry = [iso dateFromString:json[@"access_expires_at"]];
        if (!expiry) {
            iso.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssXXXXX";
            expiry = [iso dateFromString:json[@"access_expires_at"]];
        }
        if (expiry) {
            self.accessExpiresAt = expiry;
            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            [defaults setDouble:[expiry timeIntervalSince1970]
                         forKey:kEZAccessExpiresAtKey];
        }
    } else if (json[@"access_expires_at"] == [NSNull null] &&
               [json[@"access_active"] respondsToSelector:@selector(boolValue)]) {
        // Server answered: no access stamped for this account.
        self.accessExpiresAt = nil;
        [[NSUserDefaults standardUserDefaults]
            removeObjectForKey:kEZAccessExpiresAtKey];
    }
    if ([json[@"log_id"] isKindOfClass:[NSString class]]) {
        self.lastLogID = json[@"log_id"];
    } else if ([json[@"log_id"] isKindOfClass:[NSNumber class]]) {
        self.lastLogID = [json[@"log_id"] stringValue];
    }
}

// ── Flat-rate check: basic ────────────────────────────────────────────────────
// Convenience overload for single-unit checks with no metadata.

- (void)checkEntitlementForFeature:(EZFeature)feature
                        completion:(void(^)(BOOL allowed,
                                           NSInteger balance,
                                           NSString * _Nullable reason))completion {
    [self checkEntitlementForFeature:feature
                            quantity:1
                              prompt:nil
                               model:nil
                          completion:completion];
}

// ── Flat-rate check: quantity + metadata ─────────────────────────────────────

- (void)checkEntitlementForFeature:(EZFeature)feature
                          quantity:(NSInteger)quantity
                            prompt:(NSString *)prompt
                             model:(NSString *)model
                        completion:(void(^)(BOOL allowed,
                                           NSInteger balance,
                                           NSString * _Nullable reason))completion {
    // Delegates to the richer overload below with quality/size omitted —
    // for callers with no meaningful quality/size concept (flat-rate
    // non-image features). Kept as a thin wrapper rather than duplicating
    // the request-building logic, so there's one place that builds it.
    [self checkEntitlementForFeature:feature quantity:quantity prompt:prompt model:model
                              quality:nil size:nil isEdit:NO completion:completion];
}

// ── Richer flat-rate check: also forwards quality/size ──────────────────────
// Added because image requests were being estimated as "high" quality
// regardless of what was actually selected: the 5-param version above never
// sent quality or size at all, only the flattened feature-tier string
// (image_low/medium/high) — and check-entitlement's own cost estimator
// falls back to "high" whenever quality is missing (a deliberate
// conservative default for genuinely-unknown quality, not meant to apply
// when the real quality is known and simply never got forwarded). The
// caller already has the real quality/size sitting in local variables read
// from NSUserDefaults right before this call — this just actually sends
// them.
- (void)checkEntitlementForFeature:(EZFeature)feature
                          quantity:(NSInteger)quantity
                            prompt:(NSString *)prompt
                             model:(NSString *)model
                           quality:(nullable NSString *)quality
                              size:(nullable NSString *)size
                            isEdit:(BOOL)isEdit
                        completion:(void(^)(BOOL allowed,
                                           NSInteger balance,
                                           NSString * _Nullable reason))completion {
    NSMutableDictionary *requestBody = [@{
        @"action":   @"check",
        @"feature":  [self featureStringForFeature:feature],
        @"quantity": @(MAX(1, quantity)),
        @"is_edit":  @(isEdit),
    } mutableCopy];
    if (prompt.length  > 0) requestBody[@"prompt"]      = [self truncatePrompt:prompt];
    if (model.length   > 0) requestBody[@"model"]       = model;
    // Field names must match check-entitlement's estimateImageApiCost
    // params exactly — it reads body.img_quality / body.img_size, not
    // body.quality / body.size.
    if (quality.length > 0) requestBody[@"img_quality"] = quality;
    if (size.length    > 0) requestBody[@"img_size"]    = size;

    [self postEntitlementBody:requestBody completion:^(NSDictionary *json, NSError *error) {
        if (error) {
            completion(NO, self.coinBalance.integerValue, error.localizedDescription ?: @"Network error");
            return;
        }
        BOOL allowed = [json[@"allowed"] respondsToSelector:@selector(boolValue)]
            ? [json[@"allowed"] boolValue] : NO;
        NSString *reason = [json[@"reason"] isKindOfClass:NSString.class]
            ? json[@"reason"] : nil;
        [self applyResponseFields:json];
        completion(allowed, self.coinBalance.integerValue, reason);
    }];
}

// ── Token-based check: full metadata ─────────────────────────────────────────

- (void)checkEntitlementForFeature:(EZFeature)feature
                   estimatedTokens:(NSInteger)estimatedTokens
                        featureTier:(NSString *)featureTier
                             prompt:(NSString *)prompt
                              model:(NSString *)model
                         completion:(void(^)(BOOL allowed,
                                            NSInteger balance,
                                            NSString * _Nullable reason))completion {
    NSMutableDictionary *requestBody = [@{
        @"action":  @"check",
        @"feature": featureTier ?: [self featureStringForFeature:feature],
    } mutableCopy];
    if (estimatedTokens > 0) requestBody[@"estimated_tokens"] = @(estimatedTokens);
    if (prompt.length   > 0) requestBody[@"prompt"] = [self truncatePrompt:prompt];
    if (model.length    > 0) requestBody[@"model"]  = model;

    // Match ez-chat's per-model billing categories for the GPT-6 additions.
    if ([model isEqualToString:@"gpt-6-sol"]) requestBody[@"feature"] = @"chat_standard";
    else if ([model isEqualToString:@"gpt-6-luna"]) requestBody[@"feature"] = @"chat_mini";

    [self postEntitlementBody:requestBody completion:^(NSDictionary *json, NSError *error) {
        if (error) {
            completion(NO, self.coinBalance.integerValue, error.localizedDescription ?: @"Network error");
            return;
        }
        BOOL allowed = [json[@"allowed"] respondsToSelector:@selector(boolValue)]
            ? [json[@"allowed"] boolValue] : NO;
        NSString *reason = [json[@"reason"] isKindOfClass:NSString.class]
            ? json[@"reason"] : nil;
        [self applyResponseFields:json];
        completion(allowed, self.coinBalance.integerValue, reason);
    }];
}

// ── Token-based check: no metadata ───────────────────────────────────────────

- (void)checkEntitlementForFeature:(EZFeature)feature
                   estimatedTokens:(NSInteger)estimatedTokens
                        featureTier:(NSString *)featureTier
                         completion:(void(^)(BOOL allowed,
                                            NSInteger balance,
                                            NSString * _Nullable reason))completion {
    [self checkEntitlementForFeature:feature
                     estimatedTokens:estimatedTokens
                          featureTier:featureTier
                               prompt:nil
                                model:nil
                           completion:completion];
}

// ── Post-completion: image/video results ─────────────────────────────────────
// Call after image/Sora generation completes to log actual output count.

- (void)completeUsageLogWithImagesReturned:(NSInteger)imagesReturned
                                 errorText:(NSString *)errorText {
    NSString *logID = self.lastLogID;
    if (!logID.length) return;

    NSMutableDictionary *requestBody = [@{
        @"action": @"complete_usage",
        @"log_id": logID,
    } mutableCopy];
    if (imagesReturned > 0) requestBody[@"images_returned"] = @(imagesReturned);
    if (errorText.length)   requestBody[@"error_text"]      = errorText;

    [self postEntitlementBody:requestBody completion:^(NSDictionary *json, NSError *error) {
        if (error) NSLog(@"[EZEntitlement] complete_usage error: %@", error.localizedDescription);
    }];
}

// ── Post-completion: token refund ─────────────────────────────────────────────
// Call after a chat completion to refund the difference between the estimated
// token count charged upfront and the actual tokens consumed.

- (void)refundTokensForTier:(NSString *)tier
            estimatedTokens:(NSInteger)estimatedTokens
               actualTokens:(NSInteger)actualTokens
               inputTokens:(NSInteger)inputTokens
              outputTokens:(NSInteger)outputTokens {
    if (actualTokens >= estimatedTokens && !self.lastLogID.length) return;

    NSMutableDictionary *requestBody = [@{
        @"action":           @"refund_tokens",
        @"tier":             tier ?: @"chat_standard",
        @"estimated_tokens": @(estimatedTokens),
        @"actual_tokens":    @(actualTokens),
    } mutableCopy];
    if (inputTokens  > 0)         requestBody[@"input_tokens"]  = @(inputTokens);
    if (outputTokens > 0)         requestBody[@"output_tokens"] = @(outputTokens);
    if (self.lastLogID.length > 0) requestBody[@"log_id"]       = self.lastLogID;

    [self postEntitlementBody:requestBody completion:^(NSDictionary *json, NSError *error) {
        if (error) {
            NSLog(@"[EZEntitlement] Refund network error: %@", error.localizedDescription);
            return;
        }
        [self applyResponseFields:json];
        NSInteger refundedCoins = [json[@"refunded"] respondsToSelector:@selector(integerValue)]
            ? [json[@"refunded"] integerValue] : 0;
        if (refundedCoins > 0) {
            NSLog(@"[EZEntitlement] Refunded %ld coins, balance now: %ld",
                  (long)refundedCoins, (long)self.coinBalance.integerValue);
        }
    }];
}

// ── Legacy refund (no input/output split) ────────────────────────────────────

- (void)refundTokensForTier:(NSString *)tier
            estimatedTokens:(NSInteger)estimatedTokens
               actualTokens:(NSInteger)actualTokens {
    [self refundTokensForTier:tier
              estimatedTokens:estimatedTokens
                 actualTokens:actualTokens
                 inputTokens:0
                outputTokens:0];
}

// ── Direct balance apply ──────────────────────────────────────────────────────
// Use when the balance is already known from a prior response to avoid a
// redundant network round-trip (e.g., after a successful sign-in that includes
// balance data).

- (void)applyKnownBalance:(NSInteger)balance {
    self.coinBalance = @(balance);
}

// ── Balance refresh ───────────────────────────────────────────────────────────

- (void)refreshBalanceWithCompletion:(void(^ _Nullable)(NSInteger balance))completion {
    [self postEntitlementBody:@{@"action": @"check_balance"}
                   completion:^(NSDictionary *json, NSError *error) {
        if (error) {
            if (completion) completion(self.coinBalance.integerValue);
            return;
        }
        [self applyResponseFields:json];
        if (completion) completion(self.coinBalance.integerValue);
    }];
}

- (void)refreshSubscriptionStatusWithCompletion:(void(^)(BOOL refreshed,
                                                         NSInteger balance))completion {
    [self postEntitlementBody:@{@"action": @"check_balance"}
                   completion:^(NSDictionary *json, NSError *error) {
        BOOL hasSubscriptionState = !error &&
            [json[@"status"] isKindOfClass:NSString.class];
        if (hasSubscriptionState) [self applyResponseFields:json];
        if (completion) completion(hasSubscriptionState, self.coinBalance.integerValue);
    }];
}

// ── Purchase gates ────────────────────────────────────────────────────────────
// One gate for every paid-feature denial, in the music export paywall's
// shape: refresh the cached purchase flag before denying, then a styled
// card in the app's design language (never a system alert) whose primary
// button routes to the coin store and whose close / Not Now buttons are
// the "not now" path.

- (BOOL)satisfiesPurchaseGate:(EZPurchaseGateRequirement)requirement {
    switch (requirement) {
        case EZPurchaseGateRequirementEverPurchased:
        case EZPurchaseGateRequirementEverPurchasedOrActiveSubscription:
            // One shared check: active EZAI Pass / subscription /
            // grandfather access. Generation with credits is not
            // gated here; export and paid features are.
            return self.hasActiveAccess;
        case EZPurchaseGateRequirementActiveSubscription:
            return self.hasActiveSubscription;
        case EZPurchaseGateRequirementWatermarkSubscription:
            return self.canRemoveWatermark;
    }
    return NO;
}

- (void)requirePurchaseGate:(EZPurchaseGateRequirement)requirement
                  presenter:(UIViewController *)presenter
                      title:(NSString *)title
                    message:(NSString *)message
               primaryTitle:(NSString *)primaryTitle
                featureName:(NSString *)featureName
                    proceed:(void (^)(void))proceed {
    // Watermark removal always re-verifies: a cached tier must not
    // keep the perk alive after a lapse the client hasn't seen yet.
    if (requirement != EZPurchaseGateRequirementWatermarkSubscription &&
        [self satisfiesPurchaseGate:requirement]) {
        if (proceed) proceed();
        return;
    }
    if (self.purchaseGateCheckInFlight || self.purchaseGateOverlay) return;
    self.purchaseGateCheckInFlight = YES;
    __weak UIViewController *weakPresenter = presenter;
    __weak typeof(self) weakSelf = self;
    [self refreshSubscriptionStatusWithCompletion:^(__unused BOOL refreshed,
                                                    __unused NSInteger balance) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.purchaseGateCheckInFlight = NO;
            UIViewController *strongPresenter = weakPresenter;
            if ([strongSelf satisfiesPurchaseGate:requirement]) {
                if (proceed) proceed();
                return;
            }
            if (!strongPresenter || !strongPresenter.view.window)
                strongPresenter = [strongSelf ez_fallbackPresenter];
            if (!strongPresenter) return;
            [strongSelf presentPurchaseGatePaywallFromPresenter:strongPresenter
                                                          title:title
                                                        message:message
                                                   primaryTitle:primaryTitle
                                                    featureName:featureName];
        });
    }];
}

- (void)requireWatermarkRemovalGateWithPresenter:(UIViewController *)presenter
                                         proceed:(void (^)(void))proceed {
    [self requirePurchaseGate:EZPurchaseGateRequirementWatermarkSubscription
                    presenter:presenter
                        title:NSLocalizedString(@"EZPurchaseGate.WatermarkTitle", nil)
                      message:NSLocalizedString(@"EZPurchaseGate.WatermarkMessage", nil)
                 primaryTitle:nil
                  featureName:NSLocalizedString(@"EZPurchaseGate.WatermarkFeature", nil)
                      proceed:proceed];
}

+ (BOOL)isVideoFileURL:(NSURL *)url {
    static NSSet<NSString *> *videoExtensions;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        videoExtensions = [NSSet setWithObjects:
            @"mp4", @"mov", @"m4v", @"avi", @"webm", @"mkv", nil];
    });
    return [videoExtensions containsObject:url.pathExtension.lowercaseString ?: @""];
}

- (void)requireVideoExportGateWithPresenter:(UIViewController *)presenter
                                    proceed:(void (^)(void))proceed {
    // Server-decided like every other export: check_export kind
    // "video" allows only ever-purchased accounts. Offline, the
    // export gate's verified-purchase fallback still applies.
    [self requireExportGateForKind:EZExportKindVideo
                            edited:YES
                   durationSeconds:0
                         presenter:presenter
                           message:NSLocalizedString(@"EZPurchaseGate.VideoExportMessage", nil)
                       featureName:NSLocalizedString(@"EZPurchaseGate.VideoExportFeature", nil)
                           proceed:proceed];
}

+ (BOOL)exportEntryIsEditedWithMetadata:(NSDictionary<NSString *, id> *)metadata
                               provider:(NSString *)provider
                                   uuid:(NSString *)uuid
                         libraryRootURL:(NSURL *)libraryRootURL {
    if ([metadata[@"edited"] respondsToSelector:@selector(boolValue)] &&
        [metadata[@"edited"] boolValue]) return YES;
    if ([provider isEqualToString:@"combined"]) return YES;
    NSString *title = [metadata[@"title"] isKindOfClass:NSString.class]
        ? metadata[@"title"] : nil;
    if ([title containsString:@"(Edited)"]) return YES;
    // Pre-flag saves: an overwrite kept its undo snapshots and an
    // unsaved draft sits in EZClipDrafts — either means the editor
    // has touched this entry, so it exports as edited.
    if (libraryRootURL && uuid.length > 0) {
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *folder in @[@"EZClipUndo", @"EZClipDrafts"]) {
            NSURL *dir = [[libraryRootURL URLByAppendingPathComponent:folder
                                                           isDirectory:YES]
                URLByAppendingPathComponent:uuid isDirectory:YES];
            NSArray<NSString *> *files =
                [fm contentsOfDirectoryAtPath:dir.path error:nil];
            for (NSString *file in files) {
                // draft.json is the overdub take model sharing the
                // drafts directory, not an editor draft — the
                // editor's existingDraftURL excludes it the same
                // way. Counting it paywalled unedited short TTS
                // clips that merely had overdub takes.
            if ([file hasPrefix:@"undo-"] ||
                ([file hasPrefix:@"draft."] &&
                 ![file isEqualToString:@"draft.json"]))
                    return YES;
            }
        }
    }
    return NO;
}

/// The presenter to use when the caller handed us none (or one that
/// is off screen): the topmost controller of the key window, so a
/// paywall — or a proceed that needs to present — is never silently
/// dropped because a cell lost its presenting controller.
- (nullable UIViewController *)ez_fallbackPresenter {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) { window = candidate; break; }
        }
        if (window) break;
    }
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController &&
           !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

/// Actual duration of an audio file on disk, or 0 when it cannot be
/// measured. A manifest entry with a zero/missing duration must not
/// over-gate a short unedited TTS clip the file itself proves short.
+ (double)ez_measuredDurationOfFileAtURL:(NSURL *)url {
    if (!url) return 0;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    double seconds = CMTimeGetSeconds(asset.duration);
    return (seconds > 0 && isfinite(seconds)) ? seconds : 0;
}

- (void)requireExportGateForKind:(EZExportKind)kind
                          edited:(BOOL)edited
                 durationSeconds:(double)durationSeconds
                       presenter:(UIViewController *)presenter
                         message:(NSString *)message
                     featureName:(nullable NSString *)featureName
                         proceed:(void (^)(void))proceed {
    // A paywall card is already on screen: that is the feedback for
    // this tap, and stacking a second check (or a share sheet)
    // under it helps no one.
    if (self.purchaseGateOverlay && self.purchaseGateOverlay.window) return;
    // A purchase the server already verified this session exports at
    // once — no round trip per share — and the state refreshes in
    // the background so a later change still lands.
    if (self.hasActiveAccess && self.hasEverPurchasedVerifiedThisSession) {
        [self refreshBalanceWithCompletion:nil];
        if (proceed) proceed();
        return;
    }
    // A check is already running: queue this tap behind it instead
    // of silently swallowing it. A queued tap re-runs its own gate
    // when the running check allows — it never rides on another
    // item's decision (a song queued behind a free short TTS clip
    // must not share free). On deny the one paywall answers all.
    if (self.exportGateCheckInFlight) {
        if (!self.pendingExportRequests)
            self.pendingExportRequests = [NSMutableArray array];
        NSMutableDictionary *request = [@{
            @"kind": @(kind),
            @"edited": @(edited),
            @"duration": @(durationSeconds),
            @"message": message ?: @"",
        } mutableCopy];
        if (presenter) request[@"presenter"] = presenter;
        if (featureName) request[@"featureName"] = featureName;
        if (proceed) request[@"proceed"] = [proceed copy];
        [self.pendingExportRequests addObject:request];
        return;
    }
    BOOL freeShortTTS = kind == EZExportKindTTS && !edited &&
        durationSeconds > 0 && durationSeconds <= 15.0;
    NSString *kindString = kind == EZExportKindTTS ? @"tts"
        : (kind == EZExportKindSound ? @"sound"
        : (kind == EZExportKindVideo ? @"video" : @"music"));
    self.exportGateCheckInFlight = YES;
    __weak UIViewController *weakPresenter = presenter;
    __weak typeof(self) weakSelf = self;
    [self postEntitlementBody:@{
        @"action": @"check_export",
        @"kind": kindString,
        @"edited": @(edited),
        @"duration_seconds": @(durationSeconds),
    } completion:^(NSDictionary *json, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.exportGateCheckInFlight = NO;
            NSArray<NSDictionary *> *queued =
                [strongSelf.pendingExportRequests copy] ?: @[];
            [strongSelf.pendingExportRequests removeAllObjects];
            void (^rerunQueued)(void) = ^{
                for (NSDictionary *request in queued) {
                    [strongSelf requireExportGateForKind:
                            (EZExportKind)[request[@"kind"] integerValue]
                                                  edited:[request[@"edited"] boolValue]
                                         durationSeconds:[request[@"duration"] doubleValue]
                                               presenter:request[@"presenter"]
                                                 message:request[@"message"]
                                             featureName:request[@"featureName"]
                                                 proceed:request[@"proceed"]];
                }
            };
            UIViewController *strongPresenter = weakPresenter;
            if (!strongPresenter || !strongPresenter.view.window)
                strongPresenter = [strongSelf ez_fallbackPresenter];
            id allowedValue = json[@"allowed"];
            if (!error && [allowedValue respondsToSelector:@selector(boolValue)]) {
                [strongSelf applyResponseFields:json];
                if ([allowedValue boolValue]) {
                    if (proceed) proceed();
                    rerunQueued();
                    return;
                }
                if (strongPresenter) {
                    [strongSelf presentPurchaseGatePaywallFromPresenter:strongPresenter
                                                                  title:NSLocalizedString(@"EZPurchaseGate.Title", nil)
                                                                message:message
                                                           primaryTitle:nil
                                                            featureName:featureName];
                }
                return;
            }
            // Server unreachable (or signed out): the free case and a
            // purchase the server already verified on an earlier
            // response (this session or a persisted one from a
            // previous launch, for this same account) still export;
            // everything else fails closed instead of trusting the
            // cached flag to open the gate.
            if (freeShortTTS || strongSelf.hasActiveAccess) {
                if (proceed) proceed();
                rerunQueued();
                return;
            }
            if (strongPresenter) {
                [strongSelf presentPurchaseGatePaywallFromPresenter:strongPresenter
                                                              title:NSLocalizedString(@"EZPurchaseGate.Title", nil)
                                                            message:NSLocalizedString(@"EZPurchaseGate.ExportCheckFailedMessage", nil)
                                                       primaryTitle:nil
                                                        featureName:featureName];
            }
        });
    }];
}

/// Whether a bare filename is a library entry (TTS clip, sound, or
/// song) by manifest match, and how the export gate classifies it.
/// This is the provenance test for files that left their library
/// folder — above all the trash, where the path alone no longer
/// says the file was gated content. A file matching no manifest is
/// the user's own and exports freely.
- (NSMutableDictionary<NSString *, NSMutableDictionary *> *)
    ez_manifestClassificationByFilename {
    // One pass over the manifests, filename -> classification, so a
    // trash folder's children are dictionary lookups instead of each
    // rescanning every TTS clip, sound, and song (with a URL built
    // per song) on the main thread. Priority and tie-breaking match
    // the old per-file scan exactly: TTS before sound before music,
    // and within a kind the first (newest) entry with a filename
    // wins, so later entries only fill filenames still absent. The
    // edited flag is deliberately not resolved here — it can touch
    // the filesystem — only the inputs it needs are carried, and the
    // lookup resolves and memoizes it for filenames actually asked.
    NSMutableDictionary<NSString *, NSMutableDictionary *> *byFilename =
        [NSMutableDictionary dictionary];
    NSURL *ttsRoot = [EZTTSLibraryManager sharedManager].libraryRootURL;
    for (EZTTSManifestEntry *candidate in
             [[EZTTSLibraryManager sharedManager] allClipsSortedByDateDescending]) {
        if (!candidate.filename.length || byFilename[candidate.filename]) continue;
        NSMutableDictionary *hit = [@{
            @"kind": @(EZExportKindTTS),
            @"duration": @(candidate.duration),
        } mutableCopy];
        if (candidate.metadata) hit[@"metadata"] = candidate.metadata;
        if (candidate.provider) hit[@"provider"] = candidate.provider;
        if (candidate.uuid) hit[@"uuid"] = candidate.uuid;
        if (ttsRoot) hit[@"libraryRootURL"] = ttsRoot;
        byFilename[candidate.filename] = hit;
    }
    NSURL *soundRoot = [EZSoundLibraryManager sharedManager].libraryRootURL;
    for (EZSoundManifestEntry *candidate in
             [[EZSoundLibraryManager sharedManager] allSoundsSortedByDateDescending]) {
        if (!candidate.filename.length || byFilename[candidate.filename]) continue;
        NSMutableDictionary *hit = [@{
            @"kind": @(EZExportKindSound),
            @"duration": @(candidate.duration),
        } mutableCopy];
        if (candidate.metadata) hit[@"metadata"] = candidate.metadata;
        if (candidate.provider) hit[@"provider"] = candidate.provider;
        if (candidate.uuid) hit[@"uuid"] = candidate.uuid;
        if (soundRoot) hit[@"libraryRootURL"] = soundRoot;
        byFilename[candidate.filename] = hit;
    }
    EZMusicLibraryManager *music = [EZMusicLibraryManager sharedManager];
    for (NSString *entryID in [music localSongEntryIDs]) {
        NSString *filename = [music localSongURLForEntryID:entryID].lastPathComponent;
        if (!filename.length || byFilename[filename]) continue;
        byFilename[filename] = [@{
            @"kind": @(EZExportKindMusic),
            @"duration": @0,
        } mutableCopy];
    }
    return byFilename;
}

- (BOOL)ez_lookupManifestFilename:(NSString *)filename
             inClassification:(NSDictionary<NSString *, NSMutableDictionary *> *)byFilename
                             kind:(EZExportKind *)kind
                           edited:(BOOL *)edited
                         duration:(double *)duration {
    if (!filename.length) return NO;
    NSMutableDictionary *hit = byFilename[filename];
    if (!hit) return NO;
    *kind = (EZExportKind)[hit[@"kind"] integerValue];
    NSNumber *editedValue = hit[@"edited"];
    if (editedValue) {
        *edited = [editedValue boolValue];
    } else {
        *edited = [EZEntitlementManager
            exportEntryIsEditedWithMetadata:hit[@"metadata"]
                                   provider:hit[@"provider"]
                                       uuid:hit[@"uuid"]
                             libraryRootURL:hit[@"libraryRootURL"]];
        hit[@"edited"] = @(*edited);
    }
    *duration = [hit[@"duration"] doubleValue];
    return YES;
}

- (BOOL)requireExportGateForFileURLs:(NSArray<NSURL *> *)urls
                           presenter:(UIViewController *)presenter
                             proceed:(void (^)(void))proceed {
    // A video anywhere in the set (or inside a shared folder) makes
    // this a video export: purchase required, whatever folder it
    // sits in — extension, not path, so relocating it first does
    // not walk past the gate. The audio classification below then
    // still runs for any gated audio riding along.
    BOOL hasVideo = NO;
    for (NSURL *url in urls) {
        if ([EZEntitlementManager isVideoFileURL:url]) { hasVideo = YES; break; }
        BOOL isDirectory = NO;
        if ([[NSFileManager defaultManager] fileExistsAtPath:url.path
                                                 isDirectory:&isDirectory] &&
            isDirectory) {
            NSDirectoryEnumerator<NSURL *> *walk =
                [[NSFileManager defaultManager]
                    enumeratorAtURL:url
         includingPropertiesForKeys:nil
                            options:NSDirectoryEnumerationSkipsHiddenFiles
                       errorHandler:nil];
            for (NSURL *child in walk) {
                if ([EZEntitlementManager isVideoFileURL:child]) {
                    hasVideo = YES; break;
                }
            }
            if (hasVideo) break;
        }
    }
    if (!hasVideo)
        return [self ez_requireAudioExportGateForFileURLs:urls
                                                presenter:presenter
                                                  proceed:proceed];
    __weak typeof(self) weakSelf = self;
    [self requireVideoExportGateWithPresenter:presenter proceed:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (![strongSelf ez_requireAudioExportGateForFileURLs:urls
                                                     presenter:presenter
                                                       proceed:proceed] &&
            proceed) {
            proceed();
        }
    }];
    return YES;
}

- (BOOL)ez_requireAudioExportGateForFileURLs:(NSArray<NSURL *> *)urls
                                   presenter:(UIViewController *)presenter
                                     proceed:(void (^)(void))proceed {
    static NSSet<NSString *> *audioExtensions;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        audioExtensions = [NSSet setWithObjects:
            @"mp3", @"m4a", @"wav", @"caf", @"aac", @"flac", @"ogg", nil];
    });
    // Pick the strictest gated item: one purchase-required file in a
    // multi-share gates the whole share; a lone short unedited TTS
    // clip still goes through the (free) server decision.
    BOOL found = NO, foundRequiresPurchase = NO;
    // Built on the first trash item and reused for every trash child
    // in this call; a share with no trash never pays for it.
    NSMutableDictionary<NSString *, NSMutableDictionary *> *manifestByFilename = nil;
    EZExportKind kind = EZExportKindSound;
    BOOL edited = NO;
    double duration = 0;
    for (NSURL *url in urls) {
        NSArray<NSString *> *parts = url.standardizedURL.pathComponents;
        BOOL isTTS = [parts containsObject:@"TTSLibrary"];
        BOOL isSound = [parts containsObject:@"EZSounds"];
        BOOL isMusic = [parts containsObject:@"EZMusic"];
        // The trash (.ez-trash in Documents) is outside every
        // library root, so a gated file moved there lost its path
        // classification and could be shared/restored straight past
        // the gate. Trash contents are classified by manifest
        // filename instead; a file matching no manifest is the
        // user's own and stays free.
        BOOL isTrash = [parts containsObject:@".ez-trash"];
        if (!isTTS && !isSound && !isMusic && !isTrash) continue;
        BOOL isDirectory = NO;
        [[NSFileManager defaultManager] fileExistsAtPath:url.path
                                             isDirectory:&isDirectory];
        if (!isDirectory &&
            ![audioExtensions containsObject:url.pathExtension.lowercaseString])
            continue; // manifest/waveform/cache files are not audio export
        EZExportKind itemKind = isTTS ? EZExportKindTTS
            : (isSound ? EZExportKindSound : EZExportKindMusic);
        BOOL itemEdited = isDirectory; // a whole library folder exports everything in it
        double itemDuration = 0;
        if (isTrash && !isTTS && !isSound && !isMusic) {
            // Provenance by manifest filename. A trashed folder is
            // gated when anything inside it is a library entry.
            BOOL matched = NO;
            if (!manifestByFilename)
                manifestByFilename = [self ez_manifestClassificationByFilename];
            if (isDirectory) {
                NSDirectoryEnumerator<NSURL *> *walk =
                    [[NSFileManager defaultManager]
                        enumeratorAtURL:url
             includingPropertiesForKeys:nil
                                options:NSDirectoryEnumerationSkipsHiddenFiles
                           errorHandler:nil];
                for (NSURL *child in walk) {
                    if (![audioExtensions containsObject:
                            child.pathExtension.lowercaseString]) continue;
                    EZExportKind childKind = EZExportKindSound;
                    double childDuration = 0;
                    if ([self ez_lookupManifestFilename:child.lastPathComponent
                                       inClassification:manifestByFilename
                                                   kind:&childKind
                                                 edited:&itemEdited
                                               duration:&childDuration]) {
                        matched = YES;
                        itemKind = childKind;
                        itemEdited = YES; // a folder exports everything in it
                        itemDuration = childDuration;
                        break;
                    }
                }
            } else {
                matched = [self ez_lookupManifestFilename:url.lastPathComponent
                                         inClassification:manifestByFilename
                                                     kind:&itemKind
                                                   edited:&itemEdited
                                                 duration:&itemDuration];
            }
            if (!matched) continue;
        }
        if (isTTS && !isDirectory) {
            EZTTSManifestEntry *entry = nil;
            for (EZTTSManifestEntry *candidate in
                     [[EZTTSLibraryManager sharedManager] allClipsSortedByDateDescending]) {
                if ([candidate.filename isEqualToString:url.lastPathComponent]) {
                    entry = candidate; break;
                }
            }
            if (entry) {
                itemEdited = [EZEntitlementManager
                    exportEntryIsEditedWithMetadata:entry.metadata
                                           provider:entry.provider
                                               uuid:entry.uuid
                                     libraryRootURL:[EZTTSLibraryManager sharedManager].libraryRootURL];
                itemDuration = entry.duration;
            } else {
                itemEdited = YES; // unknown provenance fails closed
            }
        } else if (isSound && !isDirectory) {
            for (EZSoundManifestEntry *candidate in
                     [[EZSoundLibraryManager sharedManager] allSoundsSortedByDateDescending]) {
                if ([candidate.filename isEqualToString:url.lastPathComponent]) {
                    itemEdited = [EZEntitlementManager
                        exportEntryIsEditedWithMetadata:candidate.metadata
                                               provider:candidate.provider
                                                   uuid:candidate.uuid
                                         libraryRootURL:[EZSoundLibraryManager sharedManager].libraryRootURL];
                    itemDuration = candidate.duration;
                    break;
                }
            }
        }
        // A zero/missing manifest duration is not evidence the clip
        // is long: measure the file itself before gating on it.
        if (itemKind == EZExportKindTTS && !itemEdited &&
            itemDuration <= 0 && !isDirectory) {
            itemDuration = [EZEntitlementManager
                ez_measuredDurationOfFileAtURL:url];
        }
        BOOL requiresPurchase = itemEdited || itemKind != EZExportKindTTS ||
            itemDuration <= 0 || itemDuration > 15.0;
        if (!found || (requiresPurchase && !foundRequiresPurchase)) {
            found = YES;
            foundRequiresPurchase = requiresPurchase;
            kind = itemKind;
            edited = itemEdited;
            duration = itemDuration;
            if (requiresPurchase) break;
        }
    }
    if (!found) return NO;
    NSString *message = edited
        ? NSLocalizedString(@"EZPurchaseGate.EditedExportMessage", nil)
        : (kind == EZExportKindTTS
            ? NSLocalizedString(@"EZPurchaseGate.LongTTSExportMessage", nil)
            : (kind == EZExportKindMusic
                ? NSLocalizedString(@"EZMusic.Paywall.ExportMessage", nil)
                : NSLocalizedString(@"EZPurchaseGate.SoundExportMessage", nil)));
    [self requireExportGateForKind:kind
                            edited:edited
                   durationSeconds:duration
                         presenter:presenter
                           message:message
                       featureName:nil
                           proceed:proceed];
    return YES;
}

+ (BOOL)isSubscriptionRequiredServerCode:(NSString *)code {
    if (![code isKindOfClass:NSString.class] || code.length == 0) return NO;
    NSString *normalized = code.lowercaseString;
    static NSSet<NSString *> *codes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        codes = [NSSet setWithObjects:
            @"subscription_required_high_quality",
            @"subscription_required",
            @"active_subscription_required",
            @"purchase_required",
            @"quality_requires_subscription",
            @"high_quality_requires_subscription",
            @"image_quality_requires_subscription",
            @"subscription_required_for_quality",
            nil];
    });
    if ([codes containsObject:normalized]) return YES;
    return [normalized containsString:@"subscription_required"] ||
           [normalized containsString:@"subscription required"] ||
           [normalized containsString:@"requires an active subscription"] ||
           [normalized containsString:@"requires an active ezcomplete subscription"];
}

- (void)presentPurchaseGateCoinStoreFromPresenter:(UIViewController *)presenter
                                      featureName:(NSString *)featureName {
    EZCoinStoreViewController *store = [[EZCoinStoreViewController alloc] init];
    // This is a purchase gate, not a low balance: no "not enough coins"
    // banner, but the store still knows which feature sent the user here.
    store.showLowCoinsWarning = NO;
    store.triggeringFeatureName = featureName;
    UINavigationController *navigation =
        [[UINavigationController alloc] initWithRootViewController:store];
    navigation.modalPresentationStyle = UIModalPresentationFormSheet;
    // Present from the topmost controller; presenting from one that
    // already has a sheet up silently drops the store. If that controller
    // is mid-dismissal, wait for it and try again.
    UIViewController *top = presenter;
    while (top.presentedViewController &&
           !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    if (top.presentedViewController) {
        __weak UIViewController *weakPresenter = presenter;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            UIViewController *strongPresenter = weakPresenter;
            if (!strongSelf || !strongPresenter) return;
            [strongSelf presentPurchaseGateCoinStoreFromPresenter:strongPresenter
                                                      featureName:featureName];
        });
        return;
    }
    [top presentViewController:navigation animated:YES completion:nil];
}

- (void)presentPurchaseGatePaywallFromPresenter:(UIViewController *)presenter
                                          title:(NSString *)title
                                        message:(NSString *)message
                                   primaryTitle:(NSString *)primaryTitle
                                    featureName:(NSString *)featureName {
    // An overlay left on a view that left the window (presenter
    // dismissed mid-check) is invisible and undismissible; clear it
    // instead of letting it disable every later gate.
    if (self.purchaseGateOverlay && !self.purchaseGateOverlay.window)
        self.purchaseGateOverlay = nil;
    if (self.purchaseGateOverlay) return;
    if (!presenter || !presenter.view.window)
        presenter = [self ez_fallbackPresenter];
    if (!presenter) return;
    // Host on the window: a table-backed presenter (Image Settings)
    // would otherwise scroll the card with its content. No window
    // means the presenter is off screen — don't park an invisible
    // overlay on its view.
    UIView *host = presenter.view.window;
    if (!host) return;
    UIView *overlay = [[UIView alloc] initWithFrame:host.bounds];
    overlay.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.48];
    self.purchaseGateOverlay = overlay;
    [host addSubview:overlay];

    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = EZTheme.cardColor;
    card.layer.cornerRadius = 22;
    [overlay addSubview:card];

    UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    closeButton.translatesAutoresizingMaskIntoConstraints = NO;
    [closeButton setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
                 forState:UIControlStateNormal];
    closeButton.tintColor = EZTheme.secondaryTextColor;
    closeButton.accessibilityLabel =
        NSLocalizedString(@"EZSubscription.NotNow", nil);
    [card addSubview:closeButton];

    UILabel *heading = [UILabel new];
    heading.translatesAutoresizingMaskIntoConstraints = NO;
    heading.text = title;
    heading.textColor = EZTheme.primaryTextColor;
    heading.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    heading.numberOfLines = 0;
    [card addSubview:heading];

    UILabel *body = [UILabel new];
    body.translatesAutoresizingMaskIntoConstraints = NO;
    body.text = message;
    body.textColor = EZTheme.secondaryTextColor;
    body.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    body.numberOfLines = 0;
    // On a short screen (landscape, large text) the body gives up
    // height first so the buttons stay on screen.
    [body setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                          forAxis:UILayoutConstraintAxisVertical];
    [card addSubview:body];

    UIButton *primary = [UIButton buttonWithType:UIButtonTypeSystem];
    primary.translatesAutoresizingMaskIntoConstraints = NO;
    [primary setTitle:primaryTitle.length
        ? primaryTitle
        : NSLocalizedString(@"EZPurchaseGate.ViewStore", nil)
             forState:UIControlStateNormal];
    primary.titleLabel.font =
        [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    primary.titleLabel.numberOfLines = 0;
    primary.titleLabel.textAlignment = NSTextAlignmentCenter;
    primary.backgroundColor = EZTheme.goldColor;
    primary.tintColor = EZTheme.userBubbleTextColor;
    [primary setTitleColor:EZTheme.userBubbleTextColor
                  forState:UIControlStateNormal];
    primary.layer.cornerRadius = 12;
    [card addSubview:primary];

    UIButton *notNow = [UIButton buttonWithType:UIButtonTypeSystem];
    notNow.translatesAutoresizingMaskIntoConstraints = NO;
    [notNow setTitle:NSLocalizedString(@"EZSubscription.NotNow", nil)
            forState:UIControlStateNormal];
    notNow.titleLabel.font =
        [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    notNow.titleLabel.numberOfLines = 0;
    notNow.titleLabel.textAlignment = NSTextAlignmentCenter;
    notNow.tintColor = EZTheme.goldColor;
    [notNow setTitleColor:EZTheme.goldColor forState:UIControlStateNormal];
    notNow.layer.cornerRadius = 12;
    notNow.layer.borderWidth = 1;
    notNow.layer.borderColor = EZTheme.goldColor.CGColor;
    [card addSubview:notNow];

    __weak typeof(self) weakSelf = self;
    __weak UIViewController *weakPresenter = presenter;
    __weak UIView *weakOverlay = overlay;
    void (^dismissCard)(void) = ^{
        [weakOverlay removeFromSuperview];
        if (weakSelf.purchaseGateOverlay == weakOverlay)
            weakSelf.purchaseGateOverlay = nil;
    };
    [closeButton addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        dismissCard();
    }] forControlEvents:UIControlEventTouchUpInside];
    [notNow addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        dismissCard();
    }] forControlEvents:UIControlEventTouchUpInside];
    [primary addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        dismissCard();
        __strong typeof(weakSelf) strongSelf = weakSelf;
        UIViewController *strongPresenter = weakPresenter;
        if (!strongSelf || !strongPresenter) return;
        [strongSelf presentPurchaseGateCoinStoreFromPresenter:strongPresenter
                                                  featureName:featureName];
    }] forControlEvents:UIControlEventTouchUpInside];

    NSLayoutConstraint *cardCenterY =
        [card.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor];
    cardCenterY.priority = UILayoutPriorityRequired - 1;
    [NSLayoutConstraint activateConstraints:@[
        [card.leadingAnchor constraintEqualToAnchor:overlay.leadingAnchor
                                           constant:28],
        [card.trailingAnchor constraintEqualToAnchor:overlay.trailingAnchor
                                            constant:-28],
        cardCenterY,
        [card.topAnchor constraintGreaterThanOrEqualToAnchor:overlay.topAnchor
                                                    constant:24],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:overlay.bottomAnchor
                                                    constant:-24],
        [closeButton.topAnchor constraintEqualToAnchor:card.topAnchor
                                              constant:12],
        [closeButton.trailingAnchor constraintEqualToAnchor:card.trailingAnchor
                                                   constant:-12],
        [closeButton.widthAnchor constraintEqualToConstant:28],
        [closeButton.heightAnchor constraintEqualToConstant:28],
        [heading.topAnchor constraintEqualToAnchor:card.topAnchor constant:22],
        [heading.leadingAnchor constraintEqualToAnchor:card.leadingAnchor
                                              constant:20],
        [heading.trailingAnchor constraintEqualToAnchor:closeButton.leadingAnchor
                                               constant:-8],
        [body.topAnchor constraintEqualToAnchor:heading.bottomAnchor constant:9],
        [body.leadingAnchor constraintEqualToAnchor:heading.leadingAnchor],
        [body.trailingAnchor constraintEqualToAnchor:card.trailingAnchor
                                            constant:-20],
        [primary.topAnchor constraintEqualToAnchor:body.bottomAnchor constant:22],
        [primary.leadingAnchor constraintEqualToAnchor:heading.leadingAnchor],
        [primary.trailingAnchor constraintEqualToAnchor:body.trailingAnchor],
        [primary.heightAnchor constraintGreaterThanOrEqualToConstant:46],
        [notNow.topAnchor constraintEqualToAnchor:primary.bottomAnchor constant:10],
        [notNow.leadingAnchor constraintEqualToAnchor:primary.leadingAnchor],
        [notNow.trailingAnchor constraintEqualToAnchor:primary.trailingAnchor],
        [notNow.heightAnchor constraintGreaterThanOrEqualToConstant:46],
        [notNow.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-18],
    ]];
    overlay.alpha = 0;
    [UIView animateWithDuration:0.18 animations:^{ overlay.alpha = 1; }];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,
                                    message);
}

@end
