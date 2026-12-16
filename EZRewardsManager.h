// EZRewardsManager.h
// EZCompleteUI v1.0
//
// Purpose:
//   Client side of the ez-rewards Edge Function: collectible items that drop
//   while you play, tasks that pay coins / likes / boosts, and timed boosts.
//   The server decides everything. It reads the player's own coin ledger to
//   find new stakes and wins, rolls the drops, and pays task rewards. This
//   class only asks it to sync, claim and report status, caches the last
//   answer, and shows a small banner when an item drops.
//
//   Call -syncSoon after a game round settles. It is debounced, safe to call
//   from any game screen and a no-op when signed out or no event is running.
//
// Changes from v0 (new file):
//   - Initial version.
//   - Centered drop celebration, in-game task celebration with Claim, snow helpers.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Posted on the main queue whenever `latest` changes.
extern NSNotificationName const EZRewardsDidUpdateNotification;
/// Posted when a sync produced item drops. userInfo[@"drops"] is the server's new_drops array.
extern NSNotificationName const EZRewardsDidDropNotification;

/// Always runs on the main queue. errorMessage is player-facing text, nil on success.
typedef void (^EZRewardsCompletion)(NSDictionary * _Nullable json, NSString * _Nullable errorMessage);

/// Runs on the main queue. Used for the snowflake prompt's retry / fallback.
typedef void (^EZRewardsSnowflakeBlock)(void);

@interface EZRewardsManager : NSObject

+ (instancetype)shared;

/// Last response from status / sync / claim that carried a campaign. nil until the first answer.
@property (nonatomic, readonly, nullable) NSDictionary *latest;

/// YES when the last answer reported a running campaign.
@property (nonatomic, readonly) BOOL campaignActive;

/// YES while a lucky-charm boost is running (from the last server answer).
@property (nonatomic, readonly) BOOL luckyCharmActive;

/// Player preference: show the celebration card when an item drops.
/// Default YES. Turning it off silences only the announcement; drops
/// still collect and count toward tasks.
@property (nonatomic) BOOL itemAnnouncementsEnabled;

/// Debounced sync for use right after a round settles.
- (void)syncSoon;

/// Syncs immediately (or queues one behind the request already running).
- (void)syncNow:(nullable EZRewardsCompletion)completion;

/// Claims a finished task. The server validates progress and pays out.
/// Boost rewards bank into inventory; they do not start until activated.
- (void)claimTask:(NSString *)taskId completion:(EZRewardsCompletion)completion;

/// Mid-screen coin-pot celebration for a claimed coin reward: coins fly
/// into the pot, then it auto-dismisses after a couple of seconds (the
/// dismiss button ends it sooner). No-op for non-coin rewards.
- (void)showCoinPotCelebrationForReward:(nullable NSDictionary *)reward;

/// Activates one owned charm of `type` lasting `seconds`. Extends the
/// remaining time when that boost is already running.
- (void)activateBoostType:(NSString *)type seconds:(NSInteger)seconds completion:(EZRewardsCompletion)completion;

/// Insufficient-coins rescue: quotes `cost` against the player's snowflakes
/// (4 snowflakes = 1 coin; the quote syncs server-side, so fresh drops
/// count). When the flakes cover the exact shortfall, a styled card shows
/// the cost, balance, shortfall and the exact snowflakes needed, and only
/// spends them if the player taps Redeem. A successful redeem refreshes
/// the coin balance and runs `retry` so the feature starts again. When
/// the flakes cannot cover it (or the quote fails), `fallback` runs so
/// the caller's existing store / status behaviour is unchanged. Tapping
/// Not now runs neither block. Safe to call from the main queue.
- (void)offerSnowflakeRedemptionForCost:(NSInteger)cost
                              presenter:(UIViewController *)presenter
                                  retry:(nullable EZRewardsSnowflakeBlock)retry
                               fallback:(nullable EZRewardsSnowflakeBlock)fallback;

/// As above, plus `declined` runs when the player taps Not now or
/// Get Coins, so a caller holding state (a loading spinner, a pending
/// completion) can always settle it.
- (void)offerSnowflakeRedemptionForCost:(NSInteger)cost
                              presenter:(UIViewController *)presenter
                                  retry:(nullable EZRewardsSnowflakeBlock)retry
                               fallback:(nullable EZRewardsSnowflakeBlock)fallback
                               declined:(nullable EZRewardsSnowflakeBlock)declined;

/// Presents the rewards screen modally from `presenter`.
- (void)presentFrom:(UIViewController *)presenter;

/// A gift-icon bar button that presents the rewards screen from `presenter`.
- (UIBarButtonItem *)barButtonItemPresentingFrom:(UIViewController *)presenter;

/// Pins a small boost indicator to the bottom-right of `view`: a four-leaf
/// clover while the lucky charm runs, a x2 flake for double drops and a
/// golden star for rare drops. Hidden when no boost is active. Safe to
/// call once per screen; it keeps itself current.
- (void)attachBoostIndicatorToView:(UIView *)view;

/// Shared winter look: the soft six-arm flake used by the Penguin Parade slot.
+ (UIImage *)snowflakeImage;

/// A gentle snowfall emitter. Add it to a layer and call +sizeSnowEmitter:toBounds: when the size changes.
+ (CAEmitterLayer *)snowEmitterLayer;
+ (void)sizeSnowEmitter:(CAEmitterLayer *)emitter toBounds:(CGRect)bounds;

/// "30 coins  ·  1 giving like pack  ·  Double Drops for 30 min" for a task reward.
+ (NSString *)rewardTextForReward:(nullable NSDictionary *)reward catalog:(nullable NSDictionary *)catalog;

/// "#RRGGBB" to a color, or `fallback` when the string is not valid.
+ (UIColor *)colorFromHex:(nullable NSString *)hex fallback:(UIColor *)fallback;

@end

NS_ASSUME_NONNULL_END
