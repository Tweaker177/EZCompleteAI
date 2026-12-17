#import "EZSystemCell.h"
#import "EZTheme.h"

@implementation EZSystemCell {
    UIView *_chipView;
}
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];
    self.selectionStyle  = UITableViewCellSelectionStyleNone;

    _chipView = [UIView new];
    _chipView.backgroundColor = [[EZTheme cardColor] colorWithAlphaComponent:0.92];
    _chipView.layer.cornerRadius = 14;
    _chipView.layer.borderWidth = 0.5;
    _chipView.layer.borderColor = [[EZTheme goldColor] colorWithAlphaComponent:0.35].CGColor;
    _chipView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_chipView];

    _messageLabel                = [[UILabel alloc] init];
    _messageLabel.numberOfLines  = 0;
    _messageLabel.textAlignment  = NSTextAlignmentCenter;
    _messageLabel.font           = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    _messageLabel.textColor      = [EZTheme secondaryTextColor];
    _messageLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_chipView addSubview:_messageLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_chipView.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:4],
        [_chipView.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-4],
        [_chipView.centerXAnchor constraintEqualToAnchor:self.contentView.centerXAnchor],
        [_chipView.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.contentView.leadingAnchor constant:24],
        [_chipView.trailingAnchor constraintLessThanOrEqualToAnchor:self.contentView.trailingAnchor constant:-24],
        [_messageLabel.topAnchor constraintEqualToAnchor:_chipView.topAnchor constant:6],
        [_messageLabel.bottomAnchor constraintEqualToAnchor:_chipView.bottomAnchor constant:-6],
        [_messageLabel.leadingAnchor constraintEqualToAnchor:_chipView.leadingAnchor constant:12],
        [_messageLabel.trailingAnchor constraintEqualToAnchor:_chipView.trailingAnchor constant:-12],
    ]];
    return self;
}

- (void)configureWithText:(NSString *)text {
    // Callers pass msg[@"text"] ?: @"", which does not catch NSNull.
    NSString *display = [text isKindOfClass:[NSString class]] ? text : @"";
    // Raw plumbing prefixes never reach the user: "[System: X]" -> "X",
    // "[Error: X]" -> "⚠️ X", "[Attached file: name]" -> "📎 name".
    static NSArray<NSString *> *prefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[@"[System: ", @"[Error: ", @"[TTS Error: ", @"[TTS: ",
                     @"[Dictation Error]: ", @"[Attached file: "];
    });
    for (NSString *prefix in prefixes) {
        if ([display hasPrefix:prefix]) {
            display = [display substringFromIndex:prefix.length];
            if ([display hasSuffix:@"]"]) display = [display substringToIndex:display.length - 1];
            if ([prefix containsString:@"Error"]) display = [@"⚠️ " stringByAppendingString:display];
            if ([prefix containsString:@"Attached"]) display = [@"📎 " stringByAppendingString:display];
            break;
        }
    }
    _messageLabel.text = display;
    _chipView.hidden = display.length == 0;
}
@end
