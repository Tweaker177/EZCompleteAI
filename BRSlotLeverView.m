#import "BRSlotLeverView.h"

// Pull geometry: the knob travels this far down its track; releasing at
// or past the threshold fraction counts as a completed pull.
static const CGFloat kBRLeverTravel = 72.0;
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
        // The whole 36pt-wide strip is the hit area and nothing wider:
        // touches beside it still reach the reels and rails.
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
    [NSLayoutConstraint activateConstraints:@[
        [self.leadingAnchor constraintEqualToAnchor:machineView.trailingAnchor
                                           constant:-overlap],
        [self.centerYAnchor constraintEqualToAnchor:machineView.centerYAnchor],
        [self.widthAnchor constraintEqualToConstant:36],
        [self.heightAnchor constraintEqualToConstant:132],
    ]];
}

#pragma mark Drawing

- (CGPoint)knobCenter {
    CGFloat progress = MAX(-0.08, MIN(1.08, self.pullProgress));
    // The knob rides down the track and leans a few points outward as
    // the arm rotates about its hub at the bottom of the track.
    return CGPointMake(CGRectGetMidX(self.bounds) + progress * 3,
                       22 + progress * kBRLeverTravel);
}

- (void)drawRect:(CGRect)rect {
    CGContextRef context = UIGraphicsGetCurrentContext();
    if (!context) return;
    BOOL enabled = self.enabled;
    CGFloat centerX = CGRectGetMidX(self.bounds);

    // Track: dark cabinet-purple slot with the app's gold border.
    CGRect track = CGRectMake(centerX - 10, 6, 20, CGRectGetHeight(self.bounds) - 12);
    UIBezierPath *trackPath = [UIBezierPath bezierPathWithRoundedRect:track cornerRadius:10];
    [[UIColor colorWithRed:.10 green:.03 blue:.18 alpha:.92] setFill];
    [trackPath fill];
    [[UIColor colorWithRed:1 green:.72 blue:.12 alpha:enabled ? .9 : .35] setStroke];
    trackPath.lineWidth = 2;
    [trackPath stroke];

    // Arm: gold shaft from the hub at the bottom of the track up to the
    // knob, so the shaft angle follows the finger as the knob descends.
    CGPoint knob = [self knobCenter];
    CGPoint hub = CGPointMake(centerX, CGRectGetHeight(self.bounds) - 16);
    CGContextSetLineCap(context, kCGLineCapRound);
    CGContextSetLineWidth(context, 6);
    CGContextSetStrokeColorWithColor(context,
        [UIColor colorWithRed:1 green:.72 blue:.12 alpha:enabled ? 1 : .4].CGColor);
    CGContextMoveToPoint(context, hub.x, hub.y);
    CGContextAddLineToPoint(context, knob.x, knob.y);
    CGContextStrokePath(context);

    // Hub.
    CGRect hubRect = CGRectMake(hub.x - 7, hub.y - 7, 14, 14);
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
    // The knob follows the finger down the track; pushing up past rest
    // does nothing (a real lever only pulls one way).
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
