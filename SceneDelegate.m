// SceneDelegate.m
// EZCompleteUI
//
// Owns the window under the UIScene lifecycle (required by the iOS 27 SDK,
// available since iOS 13; deployment target is 15, so no availability gate).
// Launch routing itself stays in AppDelegate: this class creates the window,
// hands it over, then forwards cold-launch URL contexts, warm deep links,
// and lifecycle events to the same handlers the app-delegate lifecycle used.

#import "SceneDelegate.h"
#import "AppDelegate.h"
#import "EZTheme.h"
#import "LoginViewController.h"

@implementation SceneDelegate

- (void)scene:(UIScene *)scene
    willConnectToSession:(UISceneSession *)session
                 options:(UISceneConnectionOptions *)connectionOptions {
    if (![scene isKindOfClass:[UIWindowScene class]]) return;
    // Never build a window for a non-application scene (external display):
    // a window there replaces screen mirroring with that window's content
    // instead of mirroring the phone. Declining leaves the system to
    // mirror the primary display. AppDelegate already withholds this
    // delegate from such scenes; this guard keeps it true regardless.
    if (![session.role isEqualToString:UIWindowSceneSessionRoleApplication]) return;
    UIWindowScene *windowScene = (UIWindowScene *)scene;

    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    // Global tint: alerts, action sheets, and any control that inherits the
    // window tint use the theme gold instead of leftover system blue.
    self.window.tintColor = [EZTheme goldColor];

    // Show login screen while the session check runs.
    self.window.rootViewController = [[LoginViewController alloc] init];
    [self.window makeKeyAndVisible];

    AppDelegate *appDelegate =
        (AppDelegate *)[UIApplication sharedApplication].delegate;
    [appDelegate sceneDidConnectWithWindow:self.window];

    // A custom auth URL or an Open In file can launch a terminated app;
    // route it through the same handler used for a warm app so signup
    // confirmation, password reset, and file import all work cold.
    for (UIOpenURLContext *context in connectionOptions.URLContexts) {
        [appDelegate handleOpenURL:context.URL];
    }
}

- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)URLContexts {
    AppDelegate *appDelegate =
        (AppDelegate *)[UIApplication sharedApplication].delegate;
    for (UIOpenURLContext *context in URLContexts) {
        [appDelegate handleOpenURL:context.URL];
    }
}

- (void)sceneDidBecomeActive:(UIScene *)scene {
    if (![scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) return;
    // Short delay so ViewController.viewDidLoad is guaranteed to have run.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:@"EZAppDidBecomeActive" object:nil];
    });
}

- (void)sceneDidEnterBackground:(UIScene *)scene {
    if (![scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) return;
    UIApplication *application = [UIApplication sharedApplication];
    __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
    bgTask = [application beginBackgroundTaskWithExpirationHandler:^{
        [application endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [application endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    });
}

@end
