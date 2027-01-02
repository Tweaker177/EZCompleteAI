#import "BRSlotLeverView.h"

// Pull geometry: the arm pivots on its hub through a full 90 degrees,
// from pointing straight up flush with the cabinet's right edge to
// pointing left across the cabinet edge. The finger drag that maps to
// that swing is the knob's vertical drop, one arm length; releasing at
// or past the threshold fraction counts as a completed pull.
static const CGFloat kBRLeverArmLength = 84.0;
static const CGFloat kBRLeverTravel = kBRLeverArmLength;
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
        // transparent part of this view never blocks the reels.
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
                    inSuperview:(UIView *)superview
                        overlap:(CGFloat)overlap {
    self.translatesAutoresizingMaskIntoConstraints = NO;
    [superview addSubview:self];
    // The hub sits `overlap` points inside the cabinet's trailing edge,
    // with its mount plate flush against that edge: no floating gap.
    // The view extends left over the cabinet edge only so the arm has
    // room to swing its 90 degrees; it is transparent and hit-testing
    // follows the arm, so the reels underneath stay reachable.
    [NSLayoutConstraint activateConstraints:@[
        [self.trailingAnchor constraintEqualToAnchor:machineView.trailingAnchor
                                            constant:18 - overlap],
        [self.centerYAnchor constraintEqualToAnchor:machineView.centerYAnchor],
        [self.widthAnchor constraintEqualToConstant:124],
        [self.heightAnchor constraintEqualToConstant:150],
    ]];
}

#pragma mark Drawing

- (CGPoint)hubCenter {
    return CGPointMake(CGRectGetWidth(self.bounds) - 18,
                       CGRectGetHeight(self.bounds) - 38);
}

- (CGPoint)knobCenter {
    CGFloat progress = MAX(-0.08, MIN(1.08, self.pullProgress));
    // 90-degree swing about the hub: rest points straight up along the
    // cabinet edge, fully pulled points left across the edge.
    CGFloat angle = progress * M_PI_2;
    CGPoint hub = [self hubCenter];
    return CGPointMake(hub.x - sin(angle) * kBRLeverArmLength,
                       hub.y - cos(angle) * kBRLeverArmLength);
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.enabled || self.hidden || self.alpha < 0.01) return nil;
    // Only the arm, knob and hub take touches; the rest of the view is
    // transparent swing room over the cabinet and must not block reels.
    CGPoint hub = [self hubCenter];
    CGPoint knob = [self knobCenter];
    CGFloat dx = knob.x - hub.x, dy = knob.y - hub.y;
    CGFloat lengthSquared = dx * dx + dy * dy;
    CGFloat t = lengthSquared > 0
        ? MAX(0, MIN(1, ((point.x - hub.x) * dx + (point.y - hub.y) * dy) / lengthSquared))
        : 0;
    CGPoint nearest = CGPointMake(hub.x + t * dx, hub.y + t * dy);
    CGFloat distance = hypot(point.x - nearest.x, point.y - nearest.y);
    return distance <= 28 ? self : nil;
}

- (void)drawRect:(CGRect)rect {
    CGContextRef context = UIGraphicsGetCurrentContext();
    if (!context) return;
    BOOL enabled = self.enabled;
    CGPoint hub = [self hubCenter];

    // Mount plate: bolted flush to the cabinet's right edge, running
    // from the hub to the view's trailing edge with no gap, so the
    // lever reads as attached to the machine, not floating beside it.
    CGRect plate = CGRectMake(hub.x - 11, hub.y - 30,
                              CGRectGetWidth(self.bounds) - (hub.x - 11), 60);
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

    // Hub.
    CGRect hubRect = CGRectMake(hub.x - 10, hub.y - 10, 20, 20);
    [[UIColor colorWithRed:.45 green:.28 blue:.08 alpha:enabled ? 1 : .4] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:hubRect] fill];
    [[UIColor colorWithRed:1 green:.85 blue:.35 alpha:enabled ? 1 : .4] setStroke];
    UIBezierPath *hubRing = [UIBezierPath bezierPathWithOvalInRect:hubRect];
    hubRing.lineWidth = 2;
    [hubRing stroke];

    // Knob: gold ball with a red core and a white highlight, matching
    // the Classic machine's original lever knob.
    CGFloat knobRadius = 16;
    CGRect knobRect = CGRectMake(knob.x - knobRadius, knob.y - knobRadius,
                                 knobRadius * 2, knobRadius * 2);
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGFloat goldAlpha = enabled ? 1 : .45;
    NSArray *goldColors = @[
        (id)[UIColor colorWithRed:1 green:.88 blue:.42 alpha:goldAlpha].CGColor,
        (id)[UIColor colorWithRed:.85 green:.55 blue:.08 alpha:goldAlpha].CGColor,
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

    CGRect coreRect = CGRectInset(knobRect, 9, 9);
    [[UIColor colorWithRed:.9 green:.12 blue:.32 alpha:enabled ? 1 : .45] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:coreRect] fill];
    [[UIColor colorWithWhite:1 alpha:enabled ? .95 : .4] setStroke];
    UIBezierPath *knobRing = [UIBezierPath bezierPathWithOvalInRect:knobRect];
    knobRing.lineWidth = 2;
    [knobRing stroke];

    CGRect highlightRect = CGRectMake(knob.x - 9, knob.y - 11, 8, 6);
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
    // Drag maps to rotation: one arm length of downward finger travel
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
