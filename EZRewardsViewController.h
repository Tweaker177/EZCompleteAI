// EZRewardsViewController.h
// EZCompleteUI v1.0
//
// Purpose:
//   The rewards screen: the running campaign, the player's collection, active
//   boosts and the task list with Claim buttons. Everything it shows comes
//   from EZRewardsManager's cached server answer, so it never computes drops
//   or progress itself. Present it with -[EZRewardsManager presentFrom:].
//
// Changes from v0 (new file):
//   - Initial version.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZRewardsViewController : UIViewController
@end

NS_ASSUME_NONNULL_END
