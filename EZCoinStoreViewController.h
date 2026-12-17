// EZCoinStoreViewController.h
// EZCompleteUI
//
// Gamified coin store — subscription tiers and one-time coin top-ups.
// Launches from Settings "Subscribe / Manage" button and from the
// low-coins popup whenever a feature is blocked by insufficient balance.

#import <UIKit/UIKit.h>
#import <SafariServices/SafariServices.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZCoinStoreViewController : UIViewController

@property (nonatomic, assign) BOOL showLowCoinsWarning;
    /// If YES, shows a "Not enough coins" banner at the top of the store.

@property (nonatomic, strong, nullable) NSTimer *countdownTimer;
    // Fires every second to tick the "Next: Xh Ym Xs" label

@property (nonatomic, copy, nullable) NSString *triggeringFeatureName;
    /// Optional: the feature name that triggered the low-coins state (e.g. "GPT-5 chat")

/// The free-coins-ready notification was tapped: as soon as the status
/// check confirms a claim is available, claim it so the celebration
/// popup appears without another tap. If the cooldown is still running
/// (stale notification), the store just shows the countdown.
- (void)claimDailyCoinsFromNotification;

@property (nonatomic, copy, nullable) NSString *preselectedPlanTier;
    /// Optional tier ID (e.g. @"ultra" or @"power") the caller already
    /// had the user choose, such as the onboarding which-plan screen.
    /// When set before presentation it wins over the purchase-history
    /// default for both the recommended and the selected plan, and
    /// counts as a touched selection so entitlement refreshes do not
    /// override it. The user can still tap a different plan in the store.
@end

NS_ASSUME_NONNULL_END
