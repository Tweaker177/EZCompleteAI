//
//  EZFeaturedSoundsQueueViewController.h
//  EZCompleteUI
//
//  Admin curation for Featured Sounds: sounds users shared from their
//  Sounds library wait here for review. Approve publishes a sound to
//  the library; reject drops it; remove takes a live sound down
//  (restorable). Mirrors the Featured TTS queue; opened from the
//  Featured Sounds screen when this device holds the admin secret.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZFeaturedSoundsQueueViewController : UITableViewController

- (instancetype)initWithAdminSecret:(NSString *)secret;

@end

NS_ASSUME_NONNULL_END
