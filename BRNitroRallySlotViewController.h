#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Nitro Rally: five reels, nine paylines, a racing theme.
///
/// Every nitro canister that lands (on any spin) flies up into a track-shaped
/// meter and nudges a race car toward the finish line; when the car arrives
/// the meter pays 4-5x the bet. Flag wilds drop in as whole reels, and
/// neighbouring wild reels merge into one big waving flag.
///
/// The client half of the `ez-nitro-rally-spin` edge function (see
/// NitroRallyServer/). The server owns every reel, payout, the meter and all
/// EZ Coins; this screen renders what it is told. Art and sound are generated
/// in code, so there are no asset files.
@interface BRNitroRallySlotViewController : UIViewController
/// VIP machine (Silver+, 50,000 VIP points): extra bet rungs to 275 a line
/// (2,475 a spin) and richer line pays. Set before the view loads.
@property (nonatomic, assign) BOOL vipMode;
@end

NS_ASSUME_NONNULL_END
