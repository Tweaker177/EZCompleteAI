//
//  EZTTSLibraryClipCell.m
//  EZTTSLibrary
//

#import "EZTTSLibraryClipCell.h"
#import "EZTheme.h"
#import "WaveformView.h"
#import "helpers.h"

static NSString * const kEZClipCellPlayGlyph  = @"play.fill";
static NSString * const kEZClipCellPauseGlyph = @"pause.fill";
static NSString * const kEZClipCellStarGlyph       = @"star";
static NSString * const kEZClipCellStarFilledGlyph = @"star.fill";

// Palette names kept for the existing call sites; every value now
// comes from EZTheme so this screen matches the rest of the app.
static UIColor *EZTTSNeonPanel(void) { return [EZTheme cardColor]; }
static UIColor *EZTTSNeonViolet(void) { return [EZTheme goldColor]; }
static UIColor *EZTTSNeonCyan(void) { return [EZTheme goldColor]; }
static UIColor *EZTTSNeonPink(void) { return [EZTheme goldColor]; }
static UIColor *EZTTSNeonText(void) { return [EZTheme primaryTextColor]; }
static UIColor *EZTTSNeonDimText(void) { return [EZTheme secondaryTextColor]; }


@interface EZTTSLibraryClipCell ()

@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) UIButton *favoriteButton;
@property (nonatomic, strong) UIButton *shareButton;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIImageView *voiceIcon;
@property (nonatomic, strong) UILabel *voiceLabel;
@property (nonatomic, strong) UIImageView *durationIcon;
@property (nonatomic, strong) UILabel *durationLabel;
@property (nonatomic, strong) UIImageView *dateIcon;
@property (nonatomic, strong) UILabel *dateLabel;
@property (nonatomic, strong) WaveformView *waveformView;

@property (nonatomic, copy) NSString *currentAudioPath; // guards against stale async waveform loads

@end

@implementation EZTTSLibraryClipCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        // Default selection style: with SelectionStyleNone the table's
        // multi-select editing mode shows no check circles at all, which
        // made Select mode look broken — no visible way to pick clips.
        self.selectionStyle = UITableViewCellSelectionStyleDefault;
        self.backgroundColor = [UIColor clearColor];
        self.contentView.backgroundColor = [UIColor clearColor];

        // The row floats as a card on the screen background.
        _cardView = [[UIView alloc] init];
        _cardView.backgroundColor = EZTTSNeonPanel();
        _cardView.layer.cornerRadius = 18;
        _cardView.clipsToBounds = YES;
        [self.contentView addSubview:_cardView];

        _playButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _playButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.08];
        _playButton.layer.cornerRadius = 24;
        _playButton.tintColor = EZTTSNeonPink();
        [_playButton setImage:[self playGlyphImagePlaying:NO] forState:UIControlStateNormal];
        [_playButton addTarget:self action:@selector(handlePlayTapped) forControlEvents:UIControlEventTouchUpInside];
        [_cardView addSubview:_playButton];

        _favoriteButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_favoriteButton setImage:[UIImage systemImageNamed:kEZClipCellStarGlyph] forState:UIControlStateNormal];
        _favoriteButton.tintColor = EZTTSNeonDimText();
        [_favoriteButton addTarget:self action:@selector(handleFavoriteTapped) forControlEvents:UIControlEventTouchUpInside];
        [_cardView addSubview:_favoriteButton];

        _shareButton = [UIButton buttonWithType:UIButtonTypeSystem];
        UIImageSymbolConfiguration *menuConfig = [UIImageSymbolConfiguration configurationWithPointSize:16
                                                                                                 weight:UIImageSymbolWeightSemibold];
        [_shareButton setImage:[[UIImage systemImageNamed:@"ellipsis"] imageWithConfiguration:menuConfig] forState:UIControlStateNormal];
        _shareButton.tintColor = EZTTSNeonDimText();
        _shareButton.accessibilityLabel = NSLocalizedString(@"EZTTSLibraryClipCell.ShareAndMore", nil);
        [_shareButton addTarget:self action:@selector(handleShareTapped) forControlEvents:UIControlEventTouchUpInside];
        [_cardView addSubview:_shareButton];

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        _titleLabel.textColor = EZTTSNeonText();
        _titleLabel.numberOfLines = 2;
        _titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
        _titleLabel.userInteractionEnabled = YES;
        [_titleLabel addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTitleTapped)]];
        [_cardView addSubview:_titleLabel];

        _waveformView = [[WaveformView alloc] init];
        _waveformView.symmetric = YES;
        _waveformView.lineWidth = 1.5;
        _waveformView.waveColor = [[UIColor whiteColor] colorWithAlphaComponent:0.35];
        _waveformView.progressColor = EZTTSNeonCyan();
        [_cardView addSubview:_waveformView];

        _voiceIcon = [self metaIconWithSystemName:@"person.fill"];
        _durationIcon = [self metaIconWithSystemName:@"clock"];
        _dateIcon = [self metaIconWithSystemName:@"calendar"];
        [_cardView addSubview:_voiceIcon];
        [_cardView addSubview:_durationIcon];
        [_cardView addSubview:_dateIcon];

        _voiceLabel = [self metaLabel];
        _voiceLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _durationLabel = [self metaLabel];
        _dateLabel = [self metaLabel];
        [_cardView addSubview:_voiceLabel];
        [_cardView addSubview:_durationLabel];
        [_cardView addSubview:_dateLabel];
    }
    return self;
}

- (UIImage *)playGlyphImagePlaying:(BOOL)playing {
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:17
                                                                                         weight:UIImageSymbolWeightSemibold];
    return [[UIImage systemImageNamed:playing ? kEZClipCellPauseGlyph : kEZClipCellPlayGlyph]
            imageWithConfiguration:config];
}

- (UIImageView *)metaIconWithSystemName:(NSString *)name {
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:11
                                                                                         weight:UIImageSymbolWeightSemibold];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[[UIImage systemImageNamed:name] imageWithConfiguration:config]];
    icon.tintColor = EZTTSNeonDimText();
    icon.contentMode = UIViewContentModeScaleAspectFit;
    return icon;
}

- (UILabel *)metaLabel {
    UILabel *label = [[UILabel alloc] init];
    label.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    label.textColor = EZTTSNeonDimText();
    label.numberOfLines = 1;
    return label;
}

- (void)layoutSubviews {
    [super layoutSubviews];

    // Card floats with side margins and a gap between rows.
    self.cardView.frame = CGRectInset(self.contentView.bounds, 16, 6);
    CGFloat width = self.cardView.bounds.size.width;
    CGFloat height = self.cardView.bounds.size.height;

    self.playButton.frame = CGRectMake(14, (height - 48) / 2.0, 48, 48);

    CGFloat menuSize = 30;
    CGFloat favSize = 28;
    self.shareButton.frame = CGRectMake(width - 12 - menuSize, 10, menuSize, menuSize);
    self.favoriteButton.frame = CGRectMake(CGRectGetMinX(self.shareButton.frame) - favSize - 2, 11, favSize, favSize);

    CGFloat textX = CGRectGetMaxX(self.playButton.frame) + 12;
    CGFloat textWidth = CGRectGetMinX(self.favoriteButton.frame) - 6 - textX;

    // Title first, then the waveform, then the voice / duration / date
    // meta row chaining off the title's real height; the controller
    // grows the row to match, so the waveform keeps its height in
    // every state.
    CGFloat titleHeight = [self.titleLabel sizeThatFits:CGSizeMake(textWidth, CGFLOAT_MAX)].height;
    self.titleLabel.frame = CGRectMake(textX, 12, textWidth, titleHeight);

    CGFloat waveY = CGRectGetMaxY(self.titleLabel.frame) + 6;
    self.waveformView.frame = CGRectMake(textX, waveY, width - textX - 14, 30);

    CGFloat metaY = CGRectGetMaxY(self.waveformView.frame) + 7;
    // Duration and date always get their full width; the voice label
    // takes whatever room is left and truncates, so a long voice name
    // can never push the date off the card.
    CGFloat durationWidth = [self.durationLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, 15)].width;
    CGFloat dateWidth = [self.dateLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, 15)].width;
    CGFloat voiceNatural = [self.voiceLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, 15)].width;
    CGFloat reserved = (12 + 4 + durationWidth + 14) + (12 + 4 + dateWidth);
    CGFloat voiceWidth = MIN(voiceNatural, MAX(width - 14 - textX - (12 + 4) - 14 - reserved, 0));
    CGFloat x = textX;
    NSArray<NSArray *> *pairs = @[ @[self.voiceIcon, self.voiceLabel, @(voiceWidth)],
                                   @[self.durationIcon, self.durationLabel, @(durationWidth)],
                                   @[self.dateIcon, self.dateLabel, @(dateWidth)] ];
    for (NSArray *pair in pairs) {
        UIImageView *icon = pair[0];
        UILabel *label = pair[1];
        CGFloat labelWidth = [pair[2] floatValue];
        icon.frame = CGRectMake(x, metaY + 1, 12, 12);
        x += 12 + 4;
        label.frame = CGRectMake(x, metaY, labelWidth, 15);
        x += labelWidth + 14;
    }
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.onPlayTapped = nil;
    self.onFavoriteTapped = nil;
    self.onShareTapped = nil;
    self.onTitleTapped = nil;
    _titleExpanded = NO;
    _titleLabel.numberOfLines = 2;
    self.currentAudioPath = nil;
    [self.waveformView clear];
    [self setPlaying:NO];
}

#pragma mark - Configuration

- (void)configureWithEntry:(EZTTSManifestEntry *)entry audioURL:(NSURL *)audioURL {
    NSString *title = entry.metadata[@"title"];
    if (![title isKindOfClass:[NSString class]] || title.length == 0) {
        title = entry.preview.length > 0 ? entry.preview : entry.prompt;
    }
    self.titleLabel.text = title;

    NSString *voiceText = entry.voiceName;
    if (voiceText.length == 0 || (entry.voiceID.length && [voiceText isEqualToString:entry.voiceID])) {
        voiceText = @"Unknown voice";
    }
    self.voiceLabel.text = voiceText;
    self.durationLabel.text = [self formattedDuration:entry.duration];
    self.dateLabel.text = [self formattedDate:entry.created];
    [self setFavorite:entry.isFavorite];
    [self setNeedsLayout];

    [self.waveformView clear];
    self.currentAudioPath = audioURL.path;
    __weak typeof(self) weakSelf = self;
    NSString *pathAtLoadTime = audioURL.path;
    [self.waveformView loadAudioFileAtURL:audioURL completion:^(BOOL success, NSError * _Nullable error) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        // The cell may have been reused for a different row by the time this returns —
        // only apply the result if it's still showing the clip we asked for.
        if (![strongSelf.currentAudioPath isEqualToString:pathAtLoadTime]) return;
        if (!success) {
            EZLogf(EZLogLevelWarning, @"TTSLibrary", @"Waveform render failed for %@: %@", pathAtLoadTime.lastPathComponent, error.localizedDescription);
        }
    }];
}

- (void)setPlaying:(BOOL)playing {
    [self.playButton setImage:[self playGlyphImagePlaying:playing] forState:UIControlStateNormal];
    if (!playing) {
        [self.waveformView setProgress:0 animated:NO];
    }
}

- (void)setFavorite:(BOOL)favorite {
    UIImage *starImage = [UIImage systemImageNamed:favorite ? kEZClipCellStarFilledGlyph : kEZClipCellStarGlyph];
    [self.favoriteButton setImage:starImage forState:UIControlStateNormal];
    self.favoriteButton.tintColor = favorite ? EZTTSNeonViolet() : EZTTSNeonDimText();
}

- (void)setPlaybackProgress:(CGFloat)progress animated:(BOOL)animated {
    [self.waveformView setProgress:progress animated:animated];
}

#pragma mark - Actions

- (void)handlePlayTapped {
    if (self.onPlayTapped) self.onPlayTapped();
}

- (void)handleFavoriteTapped {
    if (self.onFavoriteTapped) self.onFavoriteTapped();
}

- (void)handleShareTapped {
    if (self.onShareTapped) self.onShareTapped();
}

- (void)handleTitleTapped {
    if (self.onTitleTapped) self.onTitleTapped();
}

- (void)setTitleExpanded:(BOOL)titleExpanded {
    _titleExpanded = titleExpanded;
    _titleLabel.numberOfLines = titleExpanded ? 0 : 2;
    [self setNeedsLayout];
}

#pragma mark - Formatting

- (NSString *)formattedDuration:(double)seconds {
    if (seconds <= 0) return @"--:--";
    NSInteger total = (NSInteger)round(seconds);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

- (NSString *)formattedDate:(NSDate *)date {
    static NSDateFormatter *formatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateStyle = NSDateFormatterMediumStyle;
        formatter.timeStyle = NSDateFormatterNoStyle;
    });
    return [formatter stringFromDate:date];
}

@end
