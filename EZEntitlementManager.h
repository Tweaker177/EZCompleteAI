// EZEntitlementManager.h
// EZCompleteUI

#import <Foundation/Foundation.h>

@class UIViewController;

NS_ASSUME_NONNULL_BEGIN

/// What a purchase gate demands before its action may proceed.
/// EZAI Pass access model: EverPurchased and
/// EverPurchasedOrActiveSubscription now mean ACTIVE ACCESS
/// (access_expires_at in the future — a one-time pass, a recurring
/// period, or the grandfather window), not "bought once, forever".
/// ActiveSubscription stays subscription-only (premium image
/// quality); WatermarkSubscription is active access on a $20+ tier.
typedef NS_ENUM(NSInteger, EZPurchaseGateRequirement) {
    EZPurchaseGateRequirementEverPurchased,
    EZPurchaseGateRequirementEverPurchasedOrActiveSubscription,
    EZPurchaseGateRequirementActiveSubscription,
    /// Active subscription on a $20/mo-or-higher tier (Ultra $20,
    /// Power $49.99, Max $99.99, and their annual equivalents).
    /// A lapsed subscription, a cheaper tier, or a one-time top-up
    /// never satisfies it.
    EZPurchaseGateRequirementWatermarkSubscription,
};

typedef NS_ENUM(NSInteger, EZFeature) {
    EZFeatureChatMini,
    EZFeatureChatGPT4o,
    EZFeatureImageLow,
    EZFeatureImageMedium,
    EZFeatureImageHigh,
    EZFeatureDalle3Standard,
    EZFeatureDalle3HD,
    EZFeatureSora10s,
    EZFeatureSoraPro10s,
    EZFeatureTTS500Chars,
    EZFeatureVoiceClone,
    EZFeatureWhisperMinute,
};

@interface EZEntitlementManager : NSObject

/// nil until the first successful server response.
/// Use integerValue to read the balance, and always check for nil before displaying.
@property (nonatomic, readonly, nullable) NSNumber *coinBalance;

/// nil until the first successful server response.
/// Always check for nil or compare with a known tier string before displaying.
@property (nonatomic, readonly, nullable) NSString *currentTier;

/// nil until the first successful server response.
/// Known values: "active", "cancelled", "suspended", "expired", "coins_only".
/// Always check for nil before comparing.
@property (nonatomic, readonly, nullable) NSString *currentStatus;

/// Whether the account has completed any paid purchase. This remains YES after
/// a subscription expires or is cancelled.
@property (nonatomic, readonly) BOOL hasEverPurchased;

/// When the account's paid access (EZAI Pass / subscription period /
/// grandfather window) ends, from the last server response; nil
/// until the server has answered or when no access was ever granted.
/// Generation credits never expire; this clock gates export and the
/// other purchase gates, not generation with credits.
@property (nonatomic, readonly, nullable) NSDate *accessExpiresAt;

/// Whether paid access is active right now: the server's
/// access_active when it has answered, else accessExpiresAt in the
/// future, else the legacy ever-purchased flag (a server that has
/// not stamped an expiry yet must not lock a purchaser out).
@property (nonatomic, readonly) BOOL hasActiveAccess;

/// Whether a paid subscription is active right now, from the last server
/// response. "basic" alone does not prove it — that tier name is also the
/// free welcome row — so a basic account only counts when it has also
/// purchased (the grandfathered paid Basic plan). Cancelled, suspended,
/// expired and coins-only accounts are NO, however much they bought before.
@property (nonatomic, readonly) BOOL hasActiveSubscription;

/// Whether the active subscription is a $20/mo-or-higher tier
/// (ultra / power / enterprise, monthly or annual), from the last
/// server response. This is the watermark-removal entitlement:
/// annual equivalents count as their tier, whatever sale price was
/// paid, because the tier — not the amount charged — is the plan.
@property (nonatomic, readonly) BOOL canRemoveWatermark;

/// The ez_usage_log row ID returned by the last successful check call.
/// Automatically used by completeUsageLog: and refundTokensForTier:
/// so actual API results get written back to the log row.
@property (nonatomic, readonly, nullable) NSString *lastLogID;

+ (instancetype)shared;

// ── Flat-rate checks ──────────────────────────────────────────────────────────

/// Basic flat-rate check — no metadata.
- (void)checkEntitlementForFeature:(EZFeature)feature
                        completion:(void(^)(BOOL allowed,
                                           NSInteger balance,
                                           NSString * _Nullable reason))completion;

/// Quantity-aware flat-rate check with usage metadata.
/// prompt (first 500 chars) and model stored in ez_usage_log.
- (void)checkEntitlementForFeature:(EZFeature)feature
                          quantity:(NSInteger)quantity
                            prompt:(nullable NSString *)prompt
                             model:(nullable NSString *)model
                        completion:(void(^)(BOOL allowed,
                                           NSInteger balance,
                                           NSString * _Nullable reason))completion;

// ── Token-based checks ────────────────────────────────────────────────────────

/// Full token-based check with usage metadata — preferred for chat.
- (void)checkEntitlementForFeature:(EZFeature)feature
                   estimatedTokens:(NSInteger)estimatedTokens
                        featureTier:(NSString *)featureTier
                             prompt:(nullable NSString *)prompt
                              model:(nullable NSString *)model
                         completion:(void(^)(BOOL allowed,
                                            NSInteger balance,
                                            NSString * _Nullable reason))completion;

/// Legacy token-based check — no metadata.
- (void)checkEntitlementForFeature:(EZFeature)feature
                   estimatedTokens:(NSInteger)estimatedTokens
                        featureTier:(NSString *)featureTier
                         completion:(void(^)(BOOL allowed,
                                            NSInteger balance,
                                            NSString * _Nullable reason))completion;

/// Quantity-aware flat-rate check with quality/size/edit metadata — used
/// for images, where quality and size materially change the real cost.
/// quality/size are sent to check-entitlement as img_quality/img_size
/// (see that action's own code) — pass nil for non-image features, which
/// still works correctly via the estimator's own fallback. isEdit affects
/// the cost estimate for image edits specifically (adds reference-image
/// input token cost on top of the base per-image fee).
- (void)checkEntitlementForFeature:(EZFeature)feature
                          quantity:(NSInteger)quantity
                            prompt:(nullable NSString *)prompt
                             model:(nullable NSString *)model
                           quality:(nullable NSString *)quality
                              size:(nullable NSString *)size
                            isEdit:(BOOL)isEdit
                        completion:(void(^)(BOOL allowed,
                                           NSInteger balance,
                                           NSString * _Nullable reason))completion;
// ── Post-completion updates ───────────────────────────────────────────────────

/// Call after image/sora API returns. Uses lastLogID automatically.
/// imagesReturned = 0 for non-image. errorText = nil on success.
- (void)completeUsageLogWithImagesReturned:(NSInteger)imagesReturned
                                 errorText:(nullable NSString *)errorText;

/// Full refund with actual token split — computes precise api_cost_usd.
- (void)refundTokensForTier:(nullable NSString *)tier
            estimatedTokens:(NSInteger)estimatedTokens
               actualTokens:(NSInteger)actualTokens
               inputTokens:(NSInteger)inputTokens
              outputTokens:(NSInteger)outputTokens;

/// Legacy refund — estimates 70/30 input/output split.
- (void)refundTokensForTier:(nullable NSString *)tier
            estimatedTokens:(NSInteger)estimatedTokens
               actualTokens:(NSInteger)actualTokens;

/// Directly apply a known-good balance from a server response.
/// Use only when you have a trusted balance value (e.g. capture-paypal-order response)
/// and want to avoid a racing refreshBalance call overwriting it.
- (void)applyKnownBalance:(NSInteger)balance;

/// Read-only balance refresh — no coin deduction. The completion is
/// optional: fire-and-forget callers pass nil and the refreshed balance
/// still lands on coinBalance.
- (void)refreshBalanceWithCompletion:(void(^ _Nullable)(NSInteger balance))completion;

/// Refreshes subscription state without deducting coins. `refreshed` is NO
/// when the server could not confirm the user's current tier and status.
- (void)refreshSubscriptionStatusWithCompletion:(void(^)(BOOL refreshed,
                                                         NSInteger balance))completion;

// ── Purchase gates ────────────────────────────────────────────────────────────

/// Runs `proceed` when the account satisfies `requirement`, refreshing the
/// purchase/subscription state first when the cached answer is no — a
/// purchase that just landed is never blocked by a stale flag (the music
/// export gate's pattern). Otherwise shows the styled paywall card (never
/// a system alert) whose primary button routes to the coin store.
/// `primaryTitle` nil shows the localized "View Store"; `featureName` is
/// the localized feature label handed to the store. Main queue only.
- (void)requirePurchaseGate:(EZPurchaseGateRequirement)requirement
                  presenter:(UIViewController *)presenter
                      title:(NSString *)title
                    message:(NSString *)message
               primaryTitle:(nullable NSString *)primaryTitle
                featureName:(nullable NSString *)featureName
                    proceed:(void (^)(void))proceed;

/// Per-item watermark-removal gate: re-verifies the subscription
/// with the server, runs `proceed` only for Ultra/Power/Max, and
/// otherwise shows the styled paid-feature popup. There is no
/// global watermark preference; each video item carries its own
/// switch and its own choice. Main queue only.
- (void)requireWatermarkRemovalGateWithPresenter:(UIViewController *)presenter
                                         proceed:(void (^)(void))proceed;

/// Video export gate: sharing or saving a video out of the app
/// requires a purchase (ever purchased, like edited-audio export).
/// Runs `proceed` on allow; otherwise the styled paywall card.
/// Main queue only.
- (void)requireVideoExportGateWithPresenter:(UIViewController *)presenter
                                    proceed:(void (^)(void))proceed;

/// Whether a file URL is a video the export gate covers, by
/// extension (mp4/mov/m4v/avi/webm/mkv).
+ (BOOL)isVideoFileURL:(NSURL *)url;

/// The styled paywall card on its own, for a denial the server already
/// decided (e.g. a subscription-required error code): same card and store
/// routing as requirePurchaseGate:…, without re-checking access.
- (void)presentPurchaseGatePaywallFromPresenter:(UIViewController *)presenter
                                          title:(NSString *)title
                                        message:(NSString *)message
                                   primaryTitle:(nullable NSString *)primaryTitle
                                    featureName:(nullable NSString *)featureName;

/// What kind of audio an export gate is deciding on. The server owns
/// the rule (check-entitlement action "check_export"): edited audio of
/// any kind and generated sounds/songs export only after a purchase;
/// an unedited TTS clip exports free up to 15 seconds, and longer
/// unedited TTS needs a purchase too.
typedef NS_ENUM(NSInteger, EZExportKind) {
    EZExportKindTTS,
    EZExportKindSound,
    EZExportKindMusic,
    EZExportKindVideo,
};

/// Server-decided export gate: asks check-entitlement whether this
/// export may proceed, then runs `proceed`, or shows the styled
/// paywall card with `message`. A purchase the server already
/// verified this session proceeds at once (state refreshes in the
/// background); taps during a check queue behind it instead of
/// being swallowed, and a nil/off-screen presenter falls back to
/// the key window's top controller. Offline, a previously
/// server-verified purchase — including the persisted flag from an
/// earlier launch, honoured only for the account it was verified
/// for — and the free short-unedited-TTS case still proceed;
/// anything else fails closed with a check-your-connection card.
/// Main queue only.
- (void)requireExportGateForKind:(EZExportKind)kind
                          edited:(BOOL)edited
                 durationSeconds:(double)durationSeconds
                       presenter:(UIViewController *)presenter
                         message:(NSString *)message
                     featureName:(nullable NSString *)featureName
                         proceed:(void (^)(void))proceed;

/// Whether a library entry counts as edited for the export gate: the
/// explicit metadata flag new saves write, a combined clip, a legacy
/// "(Edited)" title, or leftover editor draft/undo files under the
/// host library root (pre-flag overwrites). `metadata`/`provider`/
/// `uuid` come from the manifest entry; `libraryRootURL` is the host
/// library's root (TTSLibrary or EZSounds).
+ (BOOL)exportEntryIsEditedWithMetadata:(nullable NSDictionary<NSString *, id> *)metadata
                               provider:(nullable NSString *)provider
                                   uuid:(nullable NSString *)uuid
                         libraryRootURL:(nullable NSURL *)libraryRootURL;

/// Export gate for file-explorer style surfaces: classifies each URL
/// by library folder (TTSLibrary / EZSounds / EZMusic) — trash
/// contents by manifest filename, since their path no longer says
/// they were gated — looks the
/// manifest entry up by filename for edited/duration, and applies
/// the same server-decided rule as requireExportGateForKind:….
/// Returns YES when the gate applies and the decision continues
/// asynchronously (`proceed` runs only on allow); NO when nothing
/// in `urls` is gated audio and the caller may share at once.
- (BOOL)requireExportGateForFileURLs:(NSArray<NSURL *> *)urls
                           presenter:(UIViewController *)presenter
                             proceed:(void (^)(void))proceed;

/// Whether a server error/reason value is the subscription-required denial
/// (machine code or its human-readable form), so image generation can show
/// the paywall instead of a raw error string.
+ (BOOL)isSubscriptionRequiredServerCode:(nullable NSString *)code;

@end

NS_ASSUME_NONNULL_END
