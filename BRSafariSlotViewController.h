#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Safari: five reels, nine paylines, expanding sun wilds.
///
/// Wild suns drop in as whole reels (neighbouring wild reels merge into one big
/// sunset). Cameras fill a film-roll meter; 3+ cameras on a paid spin start
/// PHOTO SAFARI, free spins where each animal that completes a winning line is
/// photographed into the Field Journal and raises the win multiplier. A winning
/// line of 3+ of an animal plays that animal's call from Resources/sounds
/// (sf-monkey, sf-elephant, sf-giraffe, sf-leopard, sf-boar).
///
/// The client half of the `ez-safari-spin` edge function. The server owns every
/// reel, payout, the meter and all EZ Coins; this screen renders what it is
/// told. Art and music are generated in code.
@interface BRSafariSlotViewController : UIViewController
/// VIP mode: extended bet ladder (to 125/line) and richer line pays.
@property (nonatomic) BOOL vipMode;
@end

NS_ASSUME_NONNULL_END
