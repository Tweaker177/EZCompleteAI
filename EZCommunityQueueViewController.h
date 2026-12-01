// EZCommunityQueueViewController.h
// EZCompleteUI
//
// Purpose:
//   Admin-only curation queue for the Community Playlist. Lists songs
//   players submitted from their libraries and lets the admin approve
//   (the song goes live on everyone's Community playlist) or reject
//   (it never appears) each one. Reached from the Music screen's
//   Community tab, and only when an admin secret is saved on this
//   device — the server re-checks the secret on every call anyway
//   (JWT + x-admin-secret, the get-admin-ledger pattern).

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZCommunityQueueViewController : UIViewController

- (instancetype)initWithAdminSecret:(NSString *)secret NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSString *)nibNameOrNil bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
