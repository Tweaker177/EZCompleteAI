#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZSystemCell : UITableViewCell
@property (nonatomic, strong) UILabel *messageLabel;
/// Styled chip: strips raw [System: ...] / [Error: ...] brackets.
- (void)configureWithText:(NSString *)text;
@end

NS_ASSUME_NONNULL_END
