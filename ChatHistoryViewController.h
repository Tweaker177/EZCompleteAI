// ChatHistoryViewController.h
// EZCompleteUI

#import <UIKit/UIKit.h>
#import "helpers.h"

NS_ASSUME_NONNULL_BEGIN

@protocol ChatHistoryViewControllerDelegate <NSObject>
- (void)chatHistoryDidSelectThread:(EZChatThread *)thread;
@optional
/// A saved thread was renamed from the restore card and the new title
/// is already persisted. The delegate only needs this when the renamed
/// thread is the active one, so its in-memory copy (and title label)
/// does not overwrite the rename on the next save.
- (void)chatHistoryDidRenameThreadID:(NSString *)threadID title:(NSString *)title;
@end

@interface ChatHistoryViewController : UITableViewController
@property (nonatomic, weak, nullable) id<ChatHistoryViewControllerDelegate> delegate;
/// Invoked for the compact navigation choices shown above Recent Chats.
@property (nonatomic, copy, nullable) void (^navigationActionHandler)(NSString *action);
/// Lets this controller work inside the main screen's slide-out drawer.
@property (nonatomic, copy, nullable) dispatch_block_t closeHandler;
@end

NS_ASSUME_NONNULL_END
