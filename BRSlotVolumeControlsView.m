#import "BRSlotVolumeControlsView.h"

@interface BRSlotVolumeControlsView ()
@property (nonatomic, copy) NSString *machineID;
@property (nonatomic, strong) UISlider *musicSlider, *effectsSlider;
@end

@implementation BRSlotVolumeControlsView

+ (NSString *)keyForMachineID:(NSString *)machineID kind:(NSString *)kind {
    return [NSString stringWithFormat:@"BRSlotVolume.%@.%@", machineID, kind];
}

+ (float)storedVolumeForMachineID:(NSString *)machineID kind:(NSString *)kind defaultVolume:(float)defaultVolume {
    NSNumber *stored = [NSUserDefaults.standardUserDefaults objectForKey:[self keyForMachineID:machineID kind:kind]];
    if (![stored isKindOfClass:NSNumber.class]) return defaultVolume;
    return MAX(0.0f, MIN(1.0f, stored.floatValue));
}

+ (float)musicVolumeForMachineID:(NSString *)machineID defaultVolume:(float)defaultVolume {
    return [self storedVolumeForMachineID:machineID kind:@"music" defaultVolume:defaultVolume];
}

+ (float)effectsVolumeForMachineID:(NSString *)machineID defaultVolume:(float)defaultVolume {
    return [self storedVolumeForMachineID:machineID kind:@"fx" defaultVolume:defaultVolume];
}

- (instancetype)initWithMachineID:(NSString *)machineID
                     musicLabel:(NSString *)musicLabel
                   effectsLabel:(NSString *)effectsLabel
                  defaultMusic:(float)defaultMusic
                defaultEffects:(float)defaultEffects {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    _machineID = [machineID copy];
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.backgroundColor = [UIColor colorWithRed:0.07 green:0.03 blue:0.18 alpha:0.97];
    self.layer.cornerRadius = 18;
    self.layer.borderWidth = 1.5;
    self.layer.borderColor = [UIColor colorWithRed:0.85 green:0.65 blue:0.25 alpha:0.9].CGColor;
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = 0.5;
    self.layer.shadowRadius = 14;
    self.layer.shadowOffset = CGSizeMake(0, 6);

    _musicSlider = [self sliderWithValue:[self.class musicVolumeForMachineID:machineID defaultVolume:defaultMusic]
                                   label:musicLabel];
    _effectsSlider = [self sliderWithValue:[self.class effectsVolumeForMachineID:machineID defaultVolume:defaultEffects]
                                     label:effectsLabel];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self rowWithLabel:musicLabel slider:_musicSlider],
        [self rowWithLabel:effectsLabel slider:_effectsSlider],
    ]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    [self addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.topAnchor constant:16],
        [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-16],
        [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:18],
        [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-18],
    ]];
    return self;
}

- (UISlider *)sliderWithValue:(float)value label:(NSString *)label {
    UISlider *slider = [UISlider new];
    slider.translatesAutoresizingMaskIntoConstraints = NO;
    slider.minimumValue = 0;
    slider.maximumValue = 1;
    slider.value = value;
    slider.continuous = YES;
    slider.minimumTrackTintColor = [UIColor colorWithRed:0.95 green:0.75 blue:0.30 alpha:1];
    slider.maximumTrackTintColor = [UIColor colorWithWhite:1 alpha:0.25];
    slider.accessibilityLabel = label;
    [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    return slider;
}

- (UIView *)rowWithLabel:(NSString *)text slider:(UISlider *)slider {
    UILabel *label = [UILabel new];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = text;
    label.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    label.textColor = [UIColor colorWithRed:0.95 green:0.80 blue:0.45 alpha:1];
    label.adjustsFontSizeToFitWidth = NO;
    [label setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [label setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, slider]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;
    return row;
}

- (void)sliderChanged:(UISlider *)sender {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setFloat:self.musicSlider.value
                forKey:[self.class keyForMachineID:self.machineID kind:@"music"]];
    [defaults setFloat:self.effectsSlider.value
                forKey:[self.class keyForMachineID:self.machineID kind:@"fx"]];
    if (self.changeHandler) self.changeHandler(self.musicSlider.value, self.effectsSlider.value);
}

@end
