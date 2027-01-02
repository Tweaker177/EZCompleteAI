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

/// Adds the lever to `superview`, pinned to the machine's right edge:
/// its leading edge sits `overlap` points inside the cabinet's trailing
/// edge (over the cabinet border, like the Classic machine's original
/// lever), vertically centred on the machine. Fixed 36x132pt: a narrow
/// strip at the cabinet edge that leaves the reels and the control
/// rails clear. The host is responsible for keeping that strip inside
/// its layout (cabinet insets / landscape machine width).
- (void)installBesideMachineView:(UIView *)machineView
                    inSuperview:(UIView *)superview
                        overlap:(CGFloat)overlap;

@end

NS_ASSUME_NONNULL_END
