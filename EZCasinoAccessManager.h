// EZCasinoAccessManager.h
// EZCompleteUI
//
// Region gate for the casino games. Washington law treats purchasable
// virtual currency wagered on chance as a "thing of value"
// (RCW 9.46.0285; Kater v. Churchill Downs), so casino games are not
// offered to users located in Washington. The check is server-side IP
// region (ez-casino-access); the server also records the result for the
// signed-in account and enforces it on every casino coin debit, so this
// client gate is presentation, not the only line of defense.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZCasinoAccessManager : NSObject

/// Checks casino availability for the current network region. Calls back
/// on the main queue. When blocked, presents the styled explanation card
/// from `presenter` and calls back NO. Concurrent checks coalesce into
/// one request (double-taps cannot stack cards or duplicate the entry),
/// a checking spinner shows while it runs, and an allowed result is
/// cached for the session. Only a genuine network failure fails open
/// for presentation; an HTTP error or a malformed reply is retried once
/// and then treated as not allowed, never silently as allowed. The
/// server-side debit gate still applies to accounts already flagged.
+ (void)checkCasinoAccessFromPresenter:(UIViewController *)presenter
                            completion:(void (^)(BOOL allowed))completion;

@end

NS_ASSUME_NONNULL_END
