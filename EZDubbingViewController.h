#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN
@interface EZDubbingViewController : UIViewController
// The one source of truth for dubbing target languages, in picker
// order: dictionaries with @"nameKey" (localizable) and @"code".
// Onboarding offers exactly this list.
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)supportedLanguages;
// Language code chosen before presentation (e.g. in onboarding);
// the Create tab opens with it already selected.
@property (nonatomic, copy, nullable) NSString *preselectedLanguageCode;
// Audio/video file chosen before presentation (e.g. from the chat
// Attach picker); the Create tab opens with it already preparing,
// so the user only picks a language and taps Create Dub.
@property (nonatomic, strong, nullable) NSURL *preselectedSourceURL;
@end
NS_ASSUME_NONNULL_END
