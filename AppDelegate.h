// AppDelegate.h
// EZCompleteUI

#import <UIKit/UIKit.h>

@interface AppDelegate : UIResponder <UIApplicationDelegate>
// Owned by SceneDelegate under the UIScene lifecycle; weak here so launch
// routing (session restore, deep links, share import) can reach the window.
@property (nonatomic, weak) UIWindow *window;
// Called by SceneDelegate once the window exists and is key.
- (void)sceneDidConnectWithWindow:(UIWindow *)window;
// Single entry for ezcomplete:// deep links and Open In files, cold or warm.
- (BOOL)handleOpenURL:(NSURL *)url;
// A tapped free-coins notification is waiting for a logged-in root view
// controller; call after any login path swaps the root to the main UI.
- (void)openDailyCoinsStoreIfPending;
@end
