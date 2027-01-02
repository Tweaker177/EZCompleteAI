#import "BRSlotLeverView.h"

// Pull geometry: the hub sits outside the cabinet frame (mount plate
// flush against its right edge) and the arm pivots clockwise through a
// full 90 degrees, from pointing straight up beside the cabinet to
// pointing right away from it. Arm and knob stay outside the frame
// for the whole swing — never over the reels. The arm is short so the
// reserved gutter stays narrow; the finger drag that maps to the
// swing is longer than the arm, and releasing at or past the
// threshold fraction counts as a completed pull.
static const CGFloat kBRLeverArmLength = 38.0;
static const CGFloat kBRLeverTravel = 76.0;
static const CGFloat kBRLeverPullThreshold = 0.55;
static const CGFloat kBRLeverTapSlop = 10.0;
static void *kBRLeverMirrorContext = &kBRLeverMirrorContext;

@interface BRSlotLeverView ()
@property (nonatomic) CGFloat pullProgress;   // 0 = knob up (rest), 1 = fully pulled
@property (nonatomic) CGFloat touchStartY;
@property (nonatomic) BOOL trackingPull;
@property (nonatomic) BOOL firedForCurrentTouch;
@property (nonatomic, strong) CADisplayLink *springLink;
@property (nonatomic) CGFloat springVelocity;
@property (nonatomic) CGFloat springTarget;
@property (nonatomic) CGFloat springDampingRatio;
@property (nonatomic) BOOL springThenRest;
@property (nonatomic, weak) UIScrollView *heldScrollView;
@property (nonatomic) BOOL heldScrollWasEnabled;
@end

@implementation BRSlotLeverView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        // Hit-testing is narrowed to the arm itself in hitTest:, so the
        // transparent part of this view never blocks anything beside it.
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitButton;
        self.accessibilityLabel = NSLocalizedStringWithDefaultValue(
            @"BRSlot.Lever.AccessibilityLabel", nil, NSBundle.mainBundle,
            @"Pull lever to spin", nil);
    }
    return self;
}

- (void)dealloc {
    [_springLink invalidate];
    [self stopMirroringSpinButton:self.mirroredSpinButton];
}

#pragma mark Mirroring the SPIN button

- (void)setMirroredSpinButton:(UIButton *)mirroredSpinButton {
    if (_mirroredSpinButton == mirroredSpinButton) {
        [self syncWithMirroredSpinButton];
        return;
    }
    [self stopMirroringSpinButton:_mirroredSpinButton];
    _mirroredSpinButton = mirroredSpinButton;
    if (mirroredSpinButton) {
        [mirroredSpinButton addObserver:self forKeyPath:@"enabled"
                                options:NSKeyValueObservingOptionNew
                                context:kBRLeverMirrorContext];
        [mirroredSpinButton addObserver:self forKeyPath:@"alpha"
                                options:NSKeyValueObservingOptionNew
                                context:kBRLeverMirrorContext];
    }
    [self syncWithMirroredSpinButton];
}

- (void)stopMirroringSpinButton:(UIButton *)button {
    if (!button) return;
    [button removeObserver:self forKeyPath:@"enabled" context:kBRLeverMirrorContext];
    [button removeObserver:self forKeyPath:@"alpha" context:kBRLeverMirrorContext];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if (context == kBRLeverMirrorContext) {
        [self syncWithMirroredSpinButton];
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (void)syncWithMirroredSpinButton {
    UIButton *button = self.mirroredSpinButton;
    if (!button) return;
    // Exact mirror: enabled and alpha copy SPIN's, so the lever dims
    // and goes inert in precisely the states SPIN does — and stays
    // live mid-spin, where SPIN's tap settles the reveal.
    self.enabled = button.enabled;
    self.alpha = button.alpha;
}

- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    self.accessibilityTraits = enabled
        ? UIAccessibilityTraitButton
        : (UIAccessibilityTraitButton | UIAccessibilityTraitNotEnabled);
    if (!enabled && self.trackingPull) {
        // Losing the enabled state mid-drag cancels the pull silently;
        // the knob springs back and nothing fires.
        self.trackingPull = NO;
        [self releaseHeldScrollView];
        [self springBackToRest];
    }
    [self setNeedsDisplay];
}

#pragma mark Installation

- (void)installBesideMachineView:(UIView *)machineView
                    inSuperview:(UIView *)superview {
    self.translatesAutoresizingMaskIntoConstraints = NO;
    [superview addSubview:self];
    // The view starts exactly at the cabinet's trailing edge: mount
    // plate flush against the frame, hub/arm/knob entirely to its
    // right. Width covers hub offset + arm + knob radius at full pull.
    [NSLayoutConstraint activateConstraints:@[
        [self.leadingAnchor constraintEqualToAnchor:machineView.trailingAnchor],
        [self.centerYAnchor constraintEqualToAnchor:machineView.centerYAnchor],
        [self.widthAnchor constraintEqualToConstant:66],
        [self.heightAnchor constraintEqualToConstant:112],
    ]];
}

#pragma mark Drawing

- (CGPoint)hubCenter {
    // 15pt right of the cabinet frame: knob radius is 13, so even at
    // rest (arm straight up) the knob's left edge clears the frame.
    return CGPointMake(15, CGRectGetHeight(self.bounds) - 28);
}

- (CGPoint)knobCenter {
    CGFloat progress = MAX(-0.08, MIN(1.08, self.pullProgress));
    // 90-degree clockwise swing about the hub: rest points straight up
    // beside the cabinet, fully pulled points right away from it.
    // x only grows from the hub, so the knob never enters the frame.
    CGFloat angle = progress * M_PI_2;
    CGPoint hub = [self hubCenter];
    return CGPointMake(hub.x + sin(angle) * kBRLeverArmLength,
                       hub.y - cos(angle) * kBRLeverArmLength);
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.enabled || self.hidden || self.alpha < 0.01) return nil;
    // Only the arm, knob and hub take touches; the rest of the view is
    // transparent swing room beside the cabinet.
    CGPoint hub = [self hubCenter];
    CGPoint knob = [self knobCenter];
    CGFloat dx = knob.x - hub.x, dy = knob.y - hub.y;
    CGFloat lengthSquared = dx * dx + dy * dy;
    CGFloat t = lengthSquared > 0
        ? MAX(0, MIN(1, ((point.x - hub.x) * dx + (point.y - hub.y) * dy) / lengthSquared))
        : 0;
    CGPoint nearest = CGPointMake(hub.x + t * dx, hub.y + t * dy);
    CGFloat distance = hypot(point.x - nearest.x, point.y - nearest.y);
    return distance <= 24 ? self : nil;
}

- (void)drawRect:(CGRect)rect {
    CGContextRef context = UIGraphicsGetCurrentContext();
    if (!context) return;
    BOOL enabled = self.enabled;
    CGPoint hub = [self hubCenter];

    // Mount plate: its left edge is flush with the cabinet frame (the
    // view's leading edge), so the lever reads as attached to the
    // machine while hub, arm and knob stay outside the frame.
    CGRect plate = CGRectMake(0, hub.y - 26, 30, 52);
    UIBezierPath *platePath = [UIBezierPath bezierPathWithRoundedRect:plate cornerRadius:8];
    [[UIColor colorWithRed:.10 green:.03 blue:.18 alpha:.92] setFill];
    [platePath fill];
    [[UIColor colorWithRed:1 green:.72 blue:.12 alpha:enabled ? .9 : .35] setStroke];
    platePath.lineWidth = 2;
    [platePath stroke];

    // Arm: gold shaft from the hub to the knob, rotating the full
    // 90 degrees as the pull progresses.
    CGPoint knob = [self knobCenter];
    CGContextSetLineCap(context, kCGLineCapRound);
    CGContextSetLineWidth(context, 6);
    CGContextSetStrokeColorWithColor(context,
        [UIColor colorWithRed:1 green:.72 blue:.12 alpha:enabled ? 1 : .4].CGColor);
    CGContextMoveToPoint(context, hub.x, hub.y);
    CGContextAddLineToPoint(context, knob.x, knob.y);
    CGContextStrokePath(context);

    // Hub: a small flat pivot bolt on the mount plate — deliberately
    // much smaller than the knob and a different shape/colour, so the
    // lever never reads as two balls.
    CGRect hubRect = CGRectMake(hub.x - 6, hub.y - 6, 12, 12);
    [[UIColor colorWithRed:.16 green:.10 blue:.24 alpha:enabled ? 1 : .4] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:hubRect] fill];
    [[UIColor colorWithRed:1 green:.72 blue:.12 alpha:enabled ? .9 : .35] setStroke];
    UIBezierPath *hubRing = [UIBezierPath bezierPathWithOvalInRect:hubRect];
    hubRing.lineWidth = 1.5;
    [hubRing stroke];
    CGRect boltRect = CGRectMake(hub.x - 2, hub.y - 2, 4, 4);
    [[UIColor colorWithRed:1 green:.85 blue:.35 alpha:enabled ? 1 : .4] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:boltRect] fill];

    // Knob: the only large ball — solid red with a white highlight.
    CGFloat knobRadius = 13;
    CGRect knobRect = CGRectMake(knob.x - knobRadius, knob.y - knobRadius,
                                 knobRadius * 2, knobRadius * 2);
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGFloat ballAlpha = enabled ? 1 : .45;
    NSArray *goldColors = @[
        (id)[UIColor colorWithRed:1 green:.55 blue:.45 alpha:ballAlpha].CGColor,
        (id)[UIColor colorWithRed:.78 green:.08 blue:.12 alpha:ballAlpha].CGColor,
    ];
    CGGradientRef gold = CGGradientCreateWithColors(colorSpace,
        (__bridge CFArrayRef)goldColors, NULL);
    CGContextSaveGState(context);
    CGContextAddEllipseInRect(context, knobRect);
    CGContextClip(context);
    CGContextDrawRadialGradient(context, gold,
        CGPointMake(knob.x - 5, knob.y - 6), 2,
        knob, knobRadius * 1.4, 0);
    CGContextRestoreGState(context);
    CGGradientRelease(gold);
    CGColorSpaceRelease(colorSpace);

    [[UIColor colorWithWhite:1 alpha:enabled ? .95 : .4] setStroke];
    UIBezierPath *knobRing = [UIBezierPath bezierPathWithOvalInRect:knobRect];
    knobRing.lineWidth = 2;
    [knobRing stroke];

    CGRect highlightRect = CGRectMake(knob.x - 7, knob.y - 9, 7, 5);
    [[UIColor colorWithWhite:1 alpha:enabled ? .75 : .3] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:highlightRect] fill];
}

#pragma mark Pull handling

- (void)setPullProgress:(CGFloat)pullProgress {
    // A small negative range lets the spring overshoot past rest.
    _pullProgress = MAX(-0.08, MIN(1.08, pullProgress));
    [self setNeedsDisplay];
}

// pullProgress is not a Core Animation property, so the spring is
// integrated by hand on a display link: stiffness with a damping ratio
// under 1 gives the knob its overshoot past rest before it settles.
- (void)startSpringTo:(CGFloat)target dampingRatio:(CGFloat)dampingRatio thenRest:(BOOL)thenRest {
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [self stopSpring];
        self.pullProgress = 0;
        return;
    }
    self.springTarget = target;
    self.springDampingRatio = dampingRatio;
    self.springThenRest = thenRest;
    if (!self.springLink) {
        self.springLink = [CADisplayLink displayLinkWithTarget:self
                                                       selector:@selector(springTick:)];
        [self.springLink addToRunLoop:NSRunLoop.mainRunLoop
                              forMode:NSRunLoopCommonModes];
    }
}

- (void)stopSpring {
    [self.springLink invalidate];
    self.springLink = nil;
    self.springVelocity = 0;
}

- (void)springTick:(CADisplayLink *)link {
    CGFloat dt = MIN(link.duration, 0.032);
    if (dt <= 0) dt = 1.0 / 60.0;
    const CGFloat stiffness = 190.0;
    CGFloat damping = 2 * self.springDampingRatio * sqrt(stiffness);
    CGFloat displacement = self.pullProgress - self.springTarget;
    CGFloat acceleration = -stiffness * displacement - damping * self.springVelocity;
    self.springVelocity += acceleration * dt;
    self.pullProgress += self.springVelocity * dt;
    if (fabs(displacement) < 0.002 && fabs(self.springVelocity) < 0.02) {
        self.pullProgress = self.springTarget;
        if (self.springThenRest) {
            self.springThenRest = NO;
            self.springTarget = 0;
            self.springDampingRatio = 0.45;
        } else {
            [self stopSpring];
        }
    }
}

- (void)firePull {
    if (!self.enabled || self.firedForCurrentTouch) return;
    self.firedForCurrentTouch = YES;
    if (self.pullHandler) self.pullHandler();
}

- (void)springBackToRest {
    // Reduce Motion is honoured inside startSpringTo: the knob returns
    // instantly, with no spring and no overshoot.
    [self startSpringTo:0 dampingRatio:0.45 thenRest:NO];
}

- (void)animateTapPull {
    [self startSpringTo:1 dampingRatio:0.7 thenRest:YES];
}

// The lever usually sits inside the machine's scroll view, and a
// vertical pull is exactly what that scroll view wants to turn into a
// scroll. Hold scrolling for the duration of the touch so the drag
// moves the knob, then hand it back.
- (void)holdEnclosingScrollView {
    for (UIView *view = self.superview; view; view = view.superview) {
        if ([view isKindOfClass:UIScrollView.class]) {
            self.heldScrollView = (UIScrollView *)view;
            self.heldScrollWasEnabled = self.heldScrollView.scrollEnabled;
            self.heldScrollView.scrollEnabled = NO;
            return;
        }
    }
}

- (void)releaseHeldScrollView {
    if (self.heldScrollView) self.heldScrollView.scrollEnabled = self.heldScrollWasEnabled;
    self.heldScrollView = nil;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    if (!self.enabled) return;
    [self holdEnclosingScrollView];
    [self stopSpring];
    self.trackingPull = YES;
    self.firedForCurrentTouch = NO;
    self.touchStartY = [touches.anyObject locationInView:self].y;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesMoved:touches withEvent:event];
    if (!self.trackingPull || !self.enabled) return;
    CGFloat delta = [touches.anyObject locationInView:self].y - self.touchStartY;
    // Drag maps to rotation: kBRLeverTravel of downward finger travel
    // swings the arm its full 90 degrees. Pushing up past rest does
    // nothing (a real lever only pulls one way).
    self.pullProgress = delta / kBRLeverTravel;
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    if (!self.trackingPull) return;
    self.trackingPull = NO;
    [self releaseHeldScrollView];
    if (!self.enabled) {
        [self springBackToRest];
        return;
    }
    CGFloat delta = [touches.anyObject locationInView:self].y - self.touchStartY;
    if (delta <= kBRLeverTapSlop) {
        // A tap: same single fire as SPIN, with a quick pull animation.
        [self firePull];
        [self animateTapPull];
    } else if (self.pullProgress >= kBRLeverPullThreshold) {
        [self firePull];
        [self springBackToRest];
    } else {
        // Short pull: no spin, the knob just springs back.
        [self springBackToRest];
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    self.trackingPull = NO;
    [self releaseHeldScrollView];
    [self springBackToRest];
}

#pragma mark Accessibility

- (BOOL)accessibilityActivate {
    if (!self.enabled) return NO;
    self.firedForCurrentTouch = NO;
    [self firePull];
    [self animateTapPull];
    return YES;
}

@end
