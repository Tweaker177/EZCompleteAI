// AppDelegate.m
// EZCompleteUI
//
// Purpose:
//   Application entry point. Initializes the main window, kicks off session
//   restoration at launch (showing LoginViewController while the check runs),
//   and handles incoming deep links for the password reset flow.
//
// Changes:
//   - Added application:openURL:options: to handle ezcomplete:// deep links
//     for the password reset flow. Tokens are applied via EZAuthManager which
//     posts EZPasswordResetReadyNotification — LoginViewController observes
//     this and switches to its password-reset UI state.
//   - Fixed race condition: restoreSessionWithCompletion: now checks
//     isInPasswordRecoveryMode before transitioning to ViewController. Without
//     this guard, a previously-logged-in user tapping the reset link would see
//     the recovery URL handled, then have ViewController transition on top of
//     it 300-500ms later when the async session restore completed.
//   - Added fallback URL parsing for direct Supabase redirects (no edge function):
//     when the edge function is unreachable or not yet deployed, Supabase puts
//     tokens in the URL fragment (ezcomplete://#access_token=...&type=recovery)
//     rather than as query params on the password-reset host. Both formats are
//     handled so the reset flow works with or without the edge function deployed.

#import "AppDelegate.h"
#import "EZTheme.h"
#import "ViewController.h"
#import "EZKeyVault.h"
#import "LoginViewController.h"
#import "EZAuthManager.h"
#import "EZReferralManager.h"
#import "EZPhotoGalleryViewController.h"
#import "helpers.h"
#import "EZAudioEditorViewController.h"
#import "EZSoundLibraryManager.h"
#import "EZTTSClipEditViewController.h"
#import "EZCoinStoreViewController.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <UserNotifications/UserNotifications.h>

static NSString *const kPendingExternalImageAskPath = @"EZPendingExternalImageAskPath";
static NSString *const kPendingExternalDocumentPath = @"EZPendingExternalDocumentPath";
static NSString *const kPendingSharedImageAskPaths = @"EZPendingSharedImageAskPaths";
static NSString *const kEZShareAppGroup = @"group.com.i0stweak3r.ezcompleteui";
static NSString *const kEZShareManifestName = @"pending-image-import.plist";


@interface AppDelegate () <UNUserNotificationCenterDelegate>
@property (nonatomic, assign) BOOL sessionRestoreResolved;
@property (nonatomic, strong, nullable) UINavigationController *pendingAudioImportNav;
@property (nonatomic, assign) BOOL pendingDailyCoinsClaim;
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {

    [EZKeyVault seedSupportEmailIfNeeded];
    // Must be set before launch finishes or a cold-launch notification
    // tap is never delivered to didReceiveNotificationResponse.
    [UNUserNotificationCenter currentNotificationCenter].delegate = self;
    return YES;
}

- (UISceneConfiguration *)application:(UIApplication *)application
    configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
                                   options:(UISceneConnectionOptions *)options {
    // Only the application role gets our scene delegate. When an external
    // display connects (AirPlay mirroring, cable), the system also offers a
    // noninteractive external-display scene; assigning SceneDelegate to it
    // made the app build a second login/chat window on that display, which
    // replaces the mirror with an empty blue background. Declining to
    // provide a delegate for any other role is how the app opts out, and
    // the system then mirrors the primary display as expected.
    if (![connectingSceneSession.role
            isEqualToString:UIWindowSceneSessionRoleApplication]) {
        return [[UISceneConfiguration alloc]
            initWithName:nil
             sessionRole:connectingSceneSession.role];
    }
    UISceneConfiguration *configuration =
        [[UISceneConfiguration alloc] initWithName:@"Default Configuration"
                                       sessionRole:connectingSceneSession.role];
    configuration.delegateClass = NSClassFromString(@"SceneDelegate");
    return configuration;
}

- (void)sceneDidConnectWithWindow:(UIWindow *)window {
    self.window = window;

    // Try to restore existing session. Guard against the race condition where
    // application:openURL:options: fires between didFinishLaunching returning
    // and this async completion running: if a password reset deep link was
    // received, isInPasswordRecoveryMode will already be YES and we must NOT
    // transition away from the reset UI that LoginViewController just set up.
    [[EZAuthManager shared] restoreSessionWithCompletion:^(BOOL loggedIn) {
        self.sessionRestoreResolved = YES;
        if (loggedIn && ![[EZAuthManager shared] isInPasswordRecoveryMode]) {
            // Redeem a referral code stashed at sign-up (e.g. sign-up
            // needed email confirmation, so no session existed then).
            // Silent and idempotent — no-op when nothing is stashed.
            [EZReferralManager applyPendingReferralCode];
            ViewController *vc = [[ViewController alloc] init];
            [UIView transitionWithView:self.window
                              duration:0.3
                               options:UIViewAnimationOptionTransitionCrossDissolve
                            animations:^{ self.window.rootViewController = vc; }
                            completion:^(BOOL finished) {
                                [self presentPendingAudioImportIfNeeded];
                                [self openDailyCoinsStoreIfPending];
                            }];
        } else {
            [self presentPendingAudioImportIfNeeded];
        }
        // Not logged in, or in recovery mode — LoginViewController stays
    }];

    [self importImagesStagedByShareExtension];
}

// The Share Extension has its own sandbox. It stages files in the shared App
// Group, and the main app promptly copies them into its own temporary area
// before passing them to the regular multi-image attachment pipeline.
- (void)importImagesStagedByShareExtension {
    NSURL *container = [[NSFileManager defaultManager]
        containerURLForSecurityApplicationGroupIdentifier:kEZShareAppGroup];
    NSURL *manifestURL = [container URLByAppendingPathComponent:kEZShareManifestName];
    NSDictionary *manifest = [NSDictionary dictionaryWithContentsOfURL:manifestURL];
    NSString *folderName = [manifest[@"folder"] isKindOfClass:[NSString class]] ? manifest[@"folder"] : nil;
    NSArray *files = [manifest[@"files"] isKindOfClass:[NSArray class]] ? manifest[@"files"] : nil;
    if (!folderName.length || !files.count) return;

    NSURL *sourceFolder = [[container URLByAppendingPathComponent:@"ShareInbox" isDirectory:YES]
        URLByAppendingPathComponent:folderName isDirectory:YES];
    NSString *destinationFolder = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"shared-photos-%@", NSUUID.UUID.UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:destinationFolder
                              withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (id value in files) {
        if (![value isKindOfClass:[NSString class]]) continue;
        NSString *name = value;
        NSURL *source = [sourceFolder URLByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfURL:source];
        if (!data.length || ![UIImage imageWithData:data]) continue;
        NSString *path = [destinationFolder stringByAppendingPathComponent:name];
        if ([data writeToFile:path atomically:YES]) [paths addObject:path];
    }
    [[NSFileManager defaultManager] removeItemAtURL:sourceFolder error:nil];
    [[NSFileManager defaultManager] removeItemAtURL:manifestURL error:nil];
    if (!paths.count) return;
    [[NSUserDefaults standardUserDefaults] setObject:paths forKey:kPendingSharedImageAskPaths];
    if ([self.window.rootViewController isKindOfClass:[ViewController class]]) {
        [[NSNotificationCenter defaultCenter] postNotificationName:EZAttachImageToChat object:nil
                                                          userInfo:@{ @"filePaths": paths }];
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:kPendingSharedImageAskPaths];
    }
}

// ── Free-coins-ready notification ────────────────────────────────────────────
// The store schedules this reminder with destination "daily-coins" when a
// claim cooldown ends. Tapping it opens the store and claims, so the
// celebration popup appears. Without a delegate the tap did nothing.

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    // Only the free-coins reminder banners in the foreground; every other
    // notification keeps the old no-delegate behavior (nothing shown).
    UNNotificationContent *content = notification.request.content;
    BOOL isDailyCoins =
        [notification.request.identifier
            isEqualToString:@"com.i0stweak3r.ezcompleteui.daily-coins-ready"] ||
        ([content.userInfo[@"destination"] isKindOfClass:NSString.class] &&
         [content.userInfo[@"destination"] isEqualToString:@"daily-coins"]);
    completionHandler(isDailyCoins
        ? (UNNotificationPresentationOptionBanner |
           UNNotificationPresentationOptionSound)
        : UNNotificationPresentationOptionNone);
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
    didReceiveNotificationResponse:(UNNotificationResponse *)response
             withCompletionHandler:(void (^)(void))completionHandler {
    UNNotificationContent *content = response.notification.request.content;
    BOOL isDailyCoins =
        [response.notification.request.identifier
            isEqualToString:@"com.i0stweak3r.ezcompleteui.daily-coins-ready"] ||
        ([content.userInfo[@"destination"] isKindOfClass:NSString.class] &&
         [content.userInfo[@"destination"] isEqualToString:@"daily-coins"]);
    if (isDailyCoins) {
        self.pendingDailyCoinsClaim = YES;
        [self openDailyCoinsStoreIfPending];
    }
    completionHandler();
}

- (void)openDailyCoinsStoreIfPending {
    if (!self.pendingDailyCoinsClaim) return;
    // Cold launch: session restore may still swap the root view
    // controller, which would discard a sheet presented on the login
    // screen. Hold the claim until restore resolves logged in.
    if (!self.sessionRestoreResolved ||
        ![self.window.rootViewController isKindOfClass:[ViewController class]]) {
        return;
    }
    self.pendingDailyCoinsClaim = NO;

    UIViewController *presenter = self.window.rootViewController;
    while (presenter.presentedViewController &&
           !presenter.presentedViewController.isBeingDismissed) {
        presenter = presenter.presentedViewController;
    }
    if (presenter.presentedViewController) {
        // Topmost controller is mid-dismissal; presenting now would be
        // dropped. Retry once the dismissal has finished.
        self.pendingDailyCoinsClaim = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self openDailyCoinsStoreIfPending];
        });
        return;
    }

    // Store already open: claim in place instead of stacking a second one.
    UIViewController *top = presenter;
    if ([top isKindOfClass:[UINavigationController class]]) {
        top = ((UINavigationController *)top).topViewController;
    }
    if ([top isKindOfClass:[EZCoinStoreViewController class]]) {
        [(EZCoinStoreViewController *)top claimDailyCoinsFromNotification];
        return;
    }

    EZCoinStoreViewController *store = [[EZCoinStoreViewController alloc] init];
    [store claimDailyCoinsFromNotification];
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:store];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    [presenter presentViewController:nav animated:YES completion:nil];
}

- (void)presentPendingAudioImportIfNeeded {
    UINavigationController *nav = self.pendingAudioImportNav;
    if (!nav) return;
    self.pendingAudioImportNav = nil;
    UIViewController *presenter = self.window.rootViewController;
    while (presenter.presentedViewController) {
        presenter = presenter.presentedViewController;
    }
    [presenter presentViewController:nav animated:YES completion:nil];
}

// Copies an Open In / Files-provider item while its security-scoped access is
// valid. Images keep their established image-edit route; text documents go to
// the normal chat file-analysis pipeline, ready for a question.
- (BOOL)acceptIncomingFileURL:(NSURL *)url {
    if (!url.isFileURL) return NO;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!data.length) return NO;

    NSString *fileName = url.lastPathComponent.length ? url.lastPathComponent : @"open-in-document.txt";
    NSString *destination = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"open-in-%@-%@", NSUUID.UUID.UUIDString, fileName]];
    if (![data writeToFile:destination atomically:YES]) return NO;

    UTType *incomingType = [UTType typeWithFilenameExtension:url.pathExtension];
    if ([incomingType conformsToType:UTTypeAudio]) {
        NSString *name = fileName;
        [[EZSoundLibraryManager sharedManager]
            saveAudioData:data
                   prompt:name
                 provider:@"import"
                    model:nil
                extension:url.pathExtension.lowercaseString.length
                    ? url.pathExtension.lowercaseString : @"m4a"
                 metadata:@{@"title": name.stringByDeletingPathExtension,
                            @"imported": @YES}
               completion:^(EZSoundManifestEntry *entry, NSError *error) {
            // Even if archiving failed, the person opened this file
            // here on purpose: land them in the editor hub (where
            // Import can retry) instead of silently doing nothing.
            EZAudioEditorViewController *hub = [[EZAudioEditorViewController alloc] init];
            UINavigationController *nav =
                [[UINavigationController alloc] initWithRootViewController:hub];
            if (entry) {
                EZTTSClipEditViewController *editor =
                    [[EZTTSClipEditViewController alloc] initWithSoundEntry:entry];
                [nav pushViewController:editor animated:NO];
            }
            // Cold launch: session restore may still swap the root
            // view controller, which would discard a nav presented on
            // the login screen. Hold it until restore resolves.
            if (!self.sessionRestoreResolved &&
                [self.window.rootViewController isKindOfClass:[LoginViewController class]]) {
                self.pendingAudioImportNav = nav;
                return;
            }
            UIViewController *presenter = self.window.rootViewController;
            while (presenter.presentedViewController) {
                presenter = presenter.presentedViewController;
            }
            [presenter presentViewController:nav animated:YES completion:nil];
        }];
        return YES;
    }

    if ([UIImage imageWithData:data]) {
        // Open In is conversational by default. Gallery's explicit Edit with
        // AI action is the sole route that should enter image-edit mode
        // without first reading the person's prompt.
        [[NSUserDefaults standardUserDefaults] setObject:destination forKey:kPendingExternalImageAskPath];
        if ([self.window.rootViewController isKindOfClass:[ViewController class]]) {
            [[NSNotificationCenter defaultCenter] postNotificationName:EZAttachImageToChat
                                                                object:nil
                                                              userInfo:@{ @"filePath": destination }];
        }
        return YES;
    }

    [[NSUserDefaults standardUserDefaults] setObject:destination forKey:kPendingExternalDocumentPath];
    if ([self.window.rootViewController isKindOfClass:[ViewController class]]) {
        [[NSNotificationCenter defaultCenter] postNotificationName:EZAttachExternalDocumentToChat
                                                            object:nil
                                                          userInfo:@{ @"filePath": destination }];
    }
    return YES;
}

// ── Deep link handler ─────────────────────────────────────────────────────────
// Called by iOS when any ezcomplete:// URL is opened — from Mail, Safari, or
// LiveContainer's open-url forwarding. Handles password recovery and completed
// email-confirmation callbacks.
//
// Two URL formats are supported:
//
//   Via edge function (preferred — provides branded page + LiveContainer fallbacks):
//     ezcomplete://password-reset?access_token=...&refresh_token=...
//     Tokens arrive as query parameters on the "password-reset" host.
//
//   Direct Supabase redirect (fallback — works without edge function deployed):
//     ezcomplete://#access_token=...&refresh_token=...&type=recovery
//     Tokens arrive in the URL fragment with no host. Only the "recovery" type
//     is handled; other Supabase auth callbacks (magic links etc.) are ignored.
//
// Routing after tokens are extracted:
//   - LoginViewController already root: EZPasswordResetReadyNotification fires
//     and LoginVC shows the reset overlay immediately.
//   - ViewController is root (user was logged in): transition to a fresh
//     LoginViewController which detects isInPasswordRecoveryMode in viewDidLoad.

- (BOOL)handleOpenURL:(NSURL *)url {

    if (url.isFileURL) return [self acceptIncomingFileURL:url];

    if (![url.scheme isEqualToString:@"ezcomplete"]) return NO;

    if ([url.host isEqualToString:@"shared-images"]) {
        [self importImagesStagedByShareExtension];
        return YES;
    }

    NSString *accessToken  = nil;
    NSString *refreshToken = nil;
    NSString *callbackType = nil;

    if ([url.host isEqualToString:@"password-reset"]) {
        // ── Edge function format ───────────────────────────────────────────────
        // ezcomplete://password-reset?access_token=...&refresh_token=...
        NSURLComponents *components = [NSURLComponents componentsWithURL:url
                                                resolvingAgainstBaseURL:NO];
        for (NSURLQueryItem *item in components.queryItems) {
            if ([item.name isEqualToString:@"access_token"])  accessToken  = item.value;
            if ([item.name isEqualToString:@"refresh_token"]) refreshToken = item.value;
            if ([item.name isEqualToString:@"type"])          callbackType = item.value;
        }

    } else if ([url.host isEqualToString:@"auth"]) {
        NSURLComponents *components = [NSURLComponents componentsWithURL:url
                                                resolvingAgainstBaseURL:NO];
        for (NSURLQueryItem *item in components.queryItems) {
            if ([item.name isEqualToString:@"access_token"])  accessToken  = item.value;
            if ([item.name isEqualToString:@"refresh_token"]) refreshToken = item.value;
            if ([item.name isEqualToString:@"type"])          callbackType = item.value;
        }

    } else if (url.fragment.length) {
        // ── Direct Supabase fallback format ───────────────────────────────────
        // ezcomplete://#access_token=...&refresh_token=...&type=recovery
        //
        // The URL fragment is not sent to any server — iOS passes the full URL
        // including fragment to this method. We reuse NSURLComponents query
        // parsing by temporarily treating the fragment as a query string.
        NSURLComponents *fragmentComponents = [[NSURLComponents alloc] init];
        fragmentComponents.query = url.fragment;

        NSMutableDictionary<NSString *, NSString *> *fragmentParams =
            [NSMutableDictionary dictionaryWithCapacity:fragmentComponents.queryItems.count];
        for (NSURLQueryItem *item in fragmentComponents.queryItems) {
            if (item.value) fragmentParams[item.name] = item.value;
        }

        accessToken  = fragmentParams[@"access_token"];
        refreshToken = fragmentParams[@"refresh_token"];
        callbackType = fragmentParams[@"type"];
    }

    if (!accessToken.length || !refreshToken.length) {
        NSLog(@"[AppDelegate] Password reset URL missing tokens — ignoring. URL: %@", url);
        return NO;
    }

    if ([callbackType isEqualToString:@"recovery"] || [url.host isEqualToString:@"password-reset"]) {
        // Store recovery tokens and post EZPasswordResetReadyNotification.
        // LoginViewController observes this notification and shows the reset overlay.
        [[EZAuthManager shared] applyPasswordResetTokens:accessToken
                                            refreshToken:refreshToken];
    } else if ([callbackType isEqualToString:@"signup"] ||
               [callbackType isEqualToString:@"email_change"]) {
        // Supabase has already verified the email before issuing these tokens.
        // Persist the session so the user is taken straight into the app.
        [[EZAuthManager shared] saveSession:@{
            @"access_token": accessToken,
            @"refresh_token": refreshToken,
        }];
        self.sessionRestoreResolved = YES;
        ViewController *mainVC = [[ViewController alloc] init];
        [UIView transitionWithView:self.window duration:0.3
                           options:UIViewAnimationOptionTransitionCrossDissolve
                        animations:^{ self.window.rootViewController = mainVC; }
                        completion:^(BOOL finished) {
                            [self openDailyCoinsStoreIfPending];
                        }];
        return YES;
    } else {
        NSLog(@"[AppDelegate] Unsupported auth callback type '%@'.", callbackType);
        return NO;
    }

    if (![self.window.rootViewController isKindOfClass:[LoginViewController class]]) {
        // ViewController is showing (user was previously logged in). Transition
        // to a fresh LoginViewController — its viewDidLoad detects
        // isInPasswordRecoveryMode and calls showPasswordResetEntryState directly.
        LoginViewController *resetLoginVC = [[LoginViewController alloc] init];
        [UIView transitionWithView:self.window
                          duration:0.3
                           options:UIViewAnimationOptionTransitionCrossDissolve
                        animations:^{ self.window.rootViewController = resetLoginVC; }
                        completion:nil];
    }

    return YES;
}

@end
