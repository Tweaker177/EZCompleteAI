#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// One-time, account-scoped guided onboarding displayed after a verified
/// sign-in: ask what the user came to do, ask one tailored follow-up, show
/// them what they get, land them in that feature, then — once they return
/// home — ask which plan, never whether they want one.
@interface EZFirstRunTutorialViewController : UIViewController
+ (BOOL)shouldShowTutorial;
/// YES after onboarding landed the user in a feature and the which-plan
/// choice has not been shown yet this account.
+ (BOOL)shouldShowPlanChoice;
/// The which-plan screen on its own, for presentation on return home.
+ (instancetype)planChoiceViewController;
@end

NS_ASSUME_NONNULL_END
