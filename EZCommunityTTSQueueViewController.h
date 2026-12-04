// EZCommunityTTSQueueViewController.h
// EZCompleteUI
//
// Purpose:
//   Admin curation for Featured TTS, the counterpart of
//   EZCommunityQueueViewController for songs: a "Waiting for review"
//   section (approve publishes the clip's audio and lists it; reject
//   drops it), an "On playlist" section with Remove, and a "Removed"
//   section with Restore (restoring is an approve — nothing is ever
//   deleted). Tapping a waiting row streams a short-lived signed
//   preview URL so the reviewer can listen before deciding.
//   All traffic goes through ez-community-music's admin_tts_* actions
//   with the admin secret riding as x-admin-secret next to the JWT.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZCommunityTTSQueueViewController : UITableViewController

- (instancetype)initWithAdminSecret:(NSString *)secret;

@end

NS_ASSUME_NONNULL_END
