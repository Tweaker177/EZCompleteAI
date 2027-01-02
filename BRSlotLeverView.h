#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// The side lever shared by every slot machine. Dragging the knob down
/// past the pull threshold (or tapping it) fires `pullHandler` exactly
/// once; the host wires that to the very same action its SPIN button
/// uses, so slam-settle / auto-spin-stop behaviour matches SPIN tap for
/// tap. The lever mirrors the SPIN button's enabled state and alpha, so
/// it is live exactly when SPIN is live (including mid-spin, where a
/// SPIN tap settles the reveal instead of being disabled).
@interface BRSlotLeverView : UIControl

/// Fired once per completed pull or tap. Never fired while disabled.
@property (nonatomic, copy, nullable) void (^pullHandler)(void);

/// The machine's SPIN button. The lever follows its `enabled` and
/// `alpha` (observed, so scattered assignments in the host stay in sync
/// without the host having to notify the lever).
@property (nonatomic, weak, nullable) UIButton *mirroredSpinButton;

/// Re-read the mirrored button's state now (also happens automatically
/// whenever the button's enabled/alpha changes).
- (void)syncWithMirroredSpinButton;

/// Adds the lever to `superview`, mounted flush against the machine's
/// right edge: the mount plate's left edge touches the cabinet frame
/// and the hub, arm and knob all sit OUTSIDE the frame, vertically
/// centred on the machine. Pulling rotates the arm a full 90 degrees
/// clockwise about the hub, from pointing up beside the cabinet to
/// pointing right away from it, so neither arm nor knob ever covers
/// the reels at rest or mid-pull. The host must reserve the lever's
/// width (66pt) to the right of the cabinet.
- (void)installBesideMachineView:(UIView *)machineView
                    inSuperview:(UIView *)superview;

@end

NS_ASSUME_NONNULL_END
