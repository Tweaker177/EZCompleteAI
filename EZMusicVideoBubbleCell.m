// EZMusicVideoBubbleCell.m
// EZCompleteUI
//
// Thumbnail is grabbed from the video itself (first second) on a
// background queue; a reused row ignores a late thumbnail for a
// different file. Play presents AVPlayerViewController; Share is the
// system share sheet. No stock alerts anywhere: a missing file just
// dims the card and says so in the subtitle.

#import "EZMusicVideoBubbleCell.h"
#import "EZTheme.h"
#import "EZEntitlementManager.h"
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>

// ── Scene-log viewer ─────────────────────────────────────────────────
// Readable rendering of the persisted input log: summary fields, every
// scene prompt numbered (with model/synthesized origin when recorded),
// lyrics, timeline, resolved sources, then the full log as pretty
// JSON. Copy and Share move only this text -- never the video, never
// the whole thread.

static NSString *EZMVLogString(id value) {
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

static NSArray *EZMVLogArray(id value) {
    return [value isKindOfClass:[NSArray class]] ? value : @[];
}

static NSNumber *EZMVLogNumber(id value) {
    return [value isKindOfClass:[NSNumber class]] ? value : @0;
}

@interface EZMusicVideoLogViewController : UIViewController
- (instancetype)initWithTitle:(NSString *)title inputLog:(NSDictionary *)inputLog;
@end

@implementation EZMusicVideoLogViewController {
    NSString *_videoTitle;
    NSDictionary *_inputLog;
    NSString *_logText;
    UITextView *_textView;
    UIButton *_copyButton;
    UIButton *_shareButton;
}

- (instancetype)initWithTitle:(NSString *)title inputLog:(NSDictionary *)inputLog {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _videoTitle = [title copy] ?: @"";
    _inputLog = [inputLog copy] ?: @{};
    // The log text can run to hundreds of prompts plus a JSON copy
    // of the whole log; building it here froze the tap on the main
    // thread. viewDidLoad builds it off-main instead.
    self.modalPresentationStyle = UIModalPresentationPageSheet;
    return self;
}

- (NSString *)buildLogTextWithTitle:(NSString *)videoTitle
                           inputLog:(NSDictionary *)inputLog {
    NSMutableString *text = [NSMutableString string];
    if (videoTitle.length) [text appendFormat:@"%@\n\n", videoTitle];
    if (!inputLog.count) {
        [text appendString:NSLocalizedString(@"EZMusicVideo.NoSceneLog", nil)];
        return text;
    }

    // Summary: the exact recorded fields, in a stable order, only
    // when present. Field names stay as recorded -- this is a log.
    NSArray<NSString *> *summaryKeys = @[
        @"title", @"artist", @"audio_source", @"audio_path",
        @"audio_mode", @"music_prompt", @"duration_seconds",
        @"estimated_seconds", @"transition", @"seconds_per_image",
        @"lyric_sync", @"lyrics_supplied", @"needed_images",
        @"image_count", @"generated_image_count",
        @"generated_processing", @"generated_image_model",
        @"generated_image_quality", @"generated_image_size",
        @"generated_image_format", @"generated_image_background",
        @"generated_image_moderation", @"repeat_policy",
    ];
    for (NSString *key in summaryKeys) {
        id value = inputLog[key];
        if (!value || value == [NSNull null]) continue;
        if ([value isKindOfClass:[NSString class]] &&
            ![value length]) continue;
        [text appendFormat:@"%@: %@\n", key, value];
    }

    // Scene prompts: the exact prompts generation used when recorded;
    // older logs only kept what the model requested, so say which.
    NSArray *usedPrompts = EZMVLogArray(inputLog[@"generate_prompts_used"]);
    NSArray *requestedPrompts =
        EZMVLogArray(inputLog[@"generate_prompts_requested"]);
    NSArray *prompts = usedPrompts.count ? usedPrompts : requestedPrompts;
    NSArray *origins = EZMVLogArray(inputLog[@"generate_prompt_sources"]);
    if (prompts.count) {
        [text appendFormat:@"\n%@ (%lu)%@\n",
            NSLocalizedString(@"EZMusicVideo.ScenePrompts", nil),
            (unsigned long)prompts.count,
            usedPrompts.count ? @""
                : NSLocalizedString(@"EZMusicVideo.RequestedByModel", nil)];
        NSUInteger index = 0;
        for (id raw in prompts) {
            index++;
            NSString *origin = index - 1 < origins.count
                ? EZMVLogString(origins[index - 1]) : @"";
            [text appendFormat:@"\n%lu.%@ %@\n", (unsigned long)index,
                origin.length
                    ? [NSString stringWithFormat:@" [%@]", origin] : @"",
                EZMVLogString(raw)];
        }
        NSString *suffix = EZMVLogString(inputLog[@"generate_prompt_suffix"]);
        if (suffix.length) {
            NSString *note = [NSString stringWithFormat:
                NSLocalizedString(@"EZMusicVideo.PromptSuffixNote", nil),
                suffix];
            [text appendFormat:@"\n%@\n", note];
        }
    }

    NSString *lyrics = EZMVLogString(inputLog[@"lyrics"]);
    if (lyrics.length) [text appendFormat:@"\nlyrics:\n%@\n", lyrics];

    NSArray *timeline = EZMVLogArray(inputLog[@"planned_timeline"]);
    NSString *timelineKey = @"planned_timeline";
    if (!timeline.count) {
        timeline = EZMVLogArray(inputLog[@"timeline_requested"]);
        timelineKey = @"timeline_requested";
    }
    if (timeline.count) {
        [text appendFormat:@"\n%@ (%lu)\n", timelineKey,
            (unsigned long)timeline.count];
        NSUInteger index = 0;
        for (id raw in timeline) {
            if (![raw isKindOfClass:[NSDictionary class]]) continue;
            index++;
            NSDictionary *entry = raw;
            [text appendFormat:@"%lu. %@s +%@s %@ %@\n",
                (unsigned long)index,
                EZMVLogNumber(entry[@"start_seconds"]),
                EZMVLogNumber(entry[@"duration_seconds"]),
                EZMVLogString(entry[@"lyric"]),
                EZMVLogString(entry[@"path"]).lastPathComponent ?: @""];
        }
    }

    NSArray *resolved = EZMVLogArray(inputLog[@"resolved_sources"]);
    if (resolved.count) {
        [text appendFormat:@"\nresolved_sources (%lu)\n",
            (unsigned long)resolved.count];
        NSUInteger index = 0;
        for (id raw in resolved) {
            index++;
            [text appendFormat:@"%lu. %@\n", (unsigned long)index,
                EZMVLogString(raw)];
        }
    }

    NSArray *excluded = EZMVLogArray(inputLog[@"excluded_visible_text"]);
    if (excluded.count) {
        [text appendFormat:@"\nexcluded_visible_text (%lu)\n",
            (unsigned long)excluded.count];
        for (id raw in excluded) {
            [text appendFormat:@"- %@\n", EZMVLogString(raw)];
        }
    }

    NSData *json = [NSJSONSerialization dataWithJSONObject:inputLog
        options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
          error:nil];
    if (json.length) {
        NSString *jsonText =
            [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
        if (jsonText.length) {
            [text appendFormat:@"\ninput_log (JSON)\n%@\n", jsonText];
        }
    }
    return text;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [EZTheme backgroundColor];

    UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [closeButton setTitle:NSLocalizedString(@"EZNav.Close", nil)
                 forState:UIControlStateNormal];
    [closeButton setTitleColor:[EZTheme goldColor]
                      forState:UIControlStateNormal];
    closeButton.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    closeButton.translatesAutoresizingMaskIntoConstraints = NO;
    [closeButton addTarget:self action:@selector(closeTapped)
          forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:closeButton];

    _copyButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_copyButton setImage:[UIImage systemImageNamed:@"doc.on.doc"]
                 forState:UIControlStateNormal];
    _copyButton.tintColor = [EZTheme goldColor];
    _copyButton.accessibilityLabel = NSLocalizedString(@".Copy", nil);
    _copyButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_copyButton addTarget:self action:@selector(copyTapped)
          forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_copyButton];

    _shareButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_shareButton setImage:[UIImage systemImageNamed:@"square.and.arrow.up"]
                  forState:UIControlStateNormal];
    _shareButton.tintColor = [EZTheme goldColor];
    _shareButton.accessibilityLabel =
        NSLocalizedString(@"EZMusicVideo.ShareLog", nil);
    _shareButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_shareButton addTarget:self action:@selector(shareTapped)
           forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_shareButton];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = NSLocalizedString(@"EZMusicVideo.SceneLog", nil);
    titleLabel.font = [UIFont boldSystemFontOfSize:24];
    titleLabel.textColor = [EZTheme primaryTextColor];
    titleLabel.textAlignment = NSTextAlignmentCenter;
    titleLabel.numberOfLines = 0;
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:titleLabel];

    UITextView *textView = [[UITextView alloc] init];
    _textView = textView;
    textView.text = _videoTitle;
    textView.editable = NO;
    textView.selectable = YES;
    textView.font = [UIFont systemFontOfSize:14];
    textView.textColor = [EZTheme primaryTextColor];
    textView.backgroundColor = [EZTheme cardColor];
    textView.layer.cornerRadius = 10;
    textView.textContainerInset = UIEdgeInsetsMake(12, 12, 12, 12);
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:textView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [closeButton.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [closeButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [closeButton.heightAnchor constraintEqualToConstant:40],

        [_shareButton.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [_shareButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [_shareButton.widthAnchor constraintEqualToConstant:40],
        [_shareButton.heightAnchor constraintEqualToConstant:40],

        [_copyButton.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [_copyButton.trailingAnchor constraintEqualToAnchor:_shareButton.leadingAnchor constant:-8],
        [_copyButton.widthAnchor constraintEqualToConstant:40],
        [_copyButton.heightAnchor constraintEqualToConstant:40],

        [titleLabel.topAnchor constraintEqualToAnchor:closeButton.bottomAnchor constant:8],
        [titleLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [titleLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],

        [textView.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:12],
        [textView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [textView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [textView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
    ]];
    [self buildLogTextInBackground];
}

// Builds the log text off the main thread and fills it in when
// ready. Copy/Share tapped first build it on demand instead (see
// ensureLogText), so neither ever waits on or misses the text.
- (void)buildLogTextInBackground {
    NSString *title = _videoTitle;
    NSDictionary *inputLog = _inputLog;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *text = [weakSelf buildLogTextWithTitle:title
                                                inputLog:inputLog];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || strongSelf->_logText) return;
            strongSelf->_logText = [text copy];
            strongSelf->_inputLog = nil;
            strongSelf->_textView.text = strongSelf->_logText;
        });
    });
}

- (NSString *)ensureLogText {
    if (!_logText) {
        _logText = [[self buildLogTextWithTitle:_videoTitle
                                       inputLog:_inputLog] copy];
        _inputLog = nil;
        _textView.text = _logText;
    }
    return _logText;
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)copyTapped {
    [UIPasteboard generalPasteboard].string = [self ensureLogText];
    [_copyButton setImage:[UIImage systemImageNamed:@"checkmark"]
                 forState:UIControlStateNormal];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf->_copyButton
            setImage:[UIImage systemImageNamed:@"doc.on.doc"]
            forState:UIControlStateNormal];
    });
}

- (void)shareTapped {
    NSString *logText = [self ensureLogText];
    NSString *base = _videoTitle.length ? _videoTitle : @"music-video";
    NSCharacterSet *unsafe = [NSCharacterSet
        characterSetWithCharactersInString:@"/\\:?%*|\"<>"];
    base = [[base componentsSeparatedByCharactersInSet:unsafe]
        componentsJoinedByString:@"-"];
    base = [base stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!base.length) base = @"music-video";
    // Cap the whole component at the 255-byte filename limit,
    // composed-character-safe, and make it unique per export so
    // concurrent shares never overwrite each other's file.
    NSString *suffix = [NSString stringWithFormat:@"-scene-log-%@.txt",
        [NSUUID UUID].UUIDString];
    NSUInteger budget = 255 - [suffix lengthOfBytesUsingEncoding:
        NSUTF8StringEncoding];
    NSMutableString *capped = [NSMutableString string];
    __block NSUInteger used = 0;
    [base enumerateSubstringsInRange:NSMakeRange(0, base.length)
                             options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *substring, NSRange range,
                                       NSRange enclosingRange, BOOL *stop) {
        NSUInteger bytes = [substring lengthOfBytesUsingEncoding:
            NSUTF8StringEncoding];
        if (used + bytes > budget) { *stop = YES; return; }
        used += bytes;
        [capped appendString:substring];
    }];
    if (!capped.length) [capped appendString:@"music-video"];
    NSString *name = [capped stringByAppendingString:suffix];
    NSURL *url = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    // If the file write fails, share the text itself rather than
    // silently doing nothing.
    NSArray *items = [logText writeToURL:url atomically:YES
                                encoding:NSUTF8StringEncoding error:nil]
        ? @[url] : @[logText];
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:items applicationActivities:nil];
    share.popoverPresentationController.sourceView = _shareButton;
    share.popoverPresentationController.sourceRect = _shareButton.bounds;
    [self presentViewController:share animated:YES completion:nil];
}

@end

@implementation EZMusicVideoBubbleCell {
    UIImageView *_thumbnailView;
    UIImageView *_playBadge;
    UILabel *_titleLabel;
    UILabel *_subtitleLabel;
    UIButton *_shareButton;
    UIButton *_logButton;
    NSLayoutConstraint *_subtitleTrailingToLog;
    NSLayoutConstraint *_subtitleTrailingToContainer;
    NSString *_cardTitle;
    NSDictionary *_inputLog;
    NSString *_videoPath;
    __weak UIViewController *_presentingController;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.selectionStyle = UITableViewCellSelectionStyleNone;

    // Same dark card look as the song card so generated items match.
    UIView *container = [[UIView alloc] init];
    container.backgroundColor = [EZTheme cardColor];
    container.layer.cornerRadius = 10;
    container.layer.borderColor = [UIColor colorWithWhite:0.3 alpha:1.0].CGColor;
    container.layer.borderWidth = 0.5;
    container.clipsToBounds = YES;
    container.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:container];

    _thumbnailView = [[UIImageView alloc] init];
    _thumbnailView.contentMode = UIViewContentModeScaleAspectFill;
    _thumbnailView.clipsToBounds = YES;
    _thumbnailView.backgroundColor = [EZTheme backgroundColor];
    _thumbnailView.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:_thumbnailView];

    _playBadge = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"play.circle.fill"]];
    _playBadge.tintColor = [UIColor colorWithWhite:1.0 alpha:0.92];
    _playBadge.translatesAutoresizingMaskIntoConstraints = NO;
    [_thumbnailView addSubview:_playBadge];

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.adjustsFontSizeToFitWidth = YES;
    _titleLabel.minimumScaleFactor = 0.5;
    _titleLabel.font = [UIFont boldSystemFontOfSize:15];
    _titleLabel.textColor = [EZTheme primaryTextColor];
    _titleLabel.numberOfLines = 2;
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:_titleLabel];

    _subtitleLabel = [[UILabel alloc] init];
    _subtitleLabel.adjustsFontSizeToFitWidth = YES;
    _subtitleLabel.minimumScaleFactor = 0.5;
    _subtitleLabel.font = [UIFont systemFontOfSize:12];
    _subtitleLabel.textColor = [EZTheme secondaryTextColor];
    _subtitleLabel.numberOfLines = 2;
    _subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:_subtitleLabel];

    _shareButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_shareButton setImage:[UIImage systemImageNamed:@"square.and.arrow.up"]
                  forState:UIControlStateNormal];
    _shareButton.tintColor = [EZTheme goldColor];
    _shareButton.accessibilityLabel = NSLocalizedString(@"EZMusicVideo.Share", nil);
    _shareButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_shareButton addTarget:self action:@selector(shareTapped)
           forControlEvents:UIControlEventTouchUpInside];
    [container addSubview:_shareButton];

    UIButton *playButton = [UIButton buttonWithType:UIButtonTypeCustom];
    playButton.accessibilityLabel = NSLocalizedString(@"EZMusicVideo.Play", nil);
    playButton.translatesAutoresizingMaskIntoConstraints = NO;
    [playButton addTarget:self action:@selector(playTapped)
         forControlEvents:UIControlEventTouchUpInside];
    [container addSubview:playButton];

    _logButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_logButton setImage:[UIImage systemImageNamed:@"list.bullet.rectangle"]
                forState:UIControlStateNormal];
    _logButton.tintColor = [EZTheme goldColor];
    _logButton.accessibilityLabel =
        NSLocalizedString(@"EZMusicVideo.ViewLog", nil);
    _logButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_logButton addTarget:self action:@selector(logTapped)
         forControlEvents:UIControlEventTouchUpInside];
    [container addSubview:_logButton];

    [NSLayoutConstraint activateConstraints:@[
        [container.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:4],
        [container.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-4],
        [container.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12],
        [container.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12],

        [_thumbnailView.topAnchor constraintEqualToAnchor:container.topAnchor],
        [_thumbnailView.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [_thumbnailView.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
        [_thumbnailView.widthAnchor constraintEqualToConstant:76],
        [_thumbnailView.heightAnchor constraintGreaterThanOrEqualToConstant:96],

        [_playBadge.centerXAnchor constraintEqualToAnchor:_thumbnailView.centerXAnchor],
        [_playBadge.centerYAnchor constraintEqualToAnchor:_thumbnailView.centerYAnchor],
        [_playBadge.widthAnchor constraintEqualToConstant:34],
        [_playBadge.heightAnchor constraintEqualToConstant:34],

        [_titleLabel.topAnchor constraintEqualToAnchor:container.topAnchor constant:12],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:_thumbnailView.trailingAnchor constant:12],
        [_titleLabel.trailingAnchor constraintEqualToAnchor:_shareButton.leadingAnchor constant:-8],

        [_subtitleLabel.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:4],
        [_subtitleLabel.leadingAnchor constraintEqualToAnchor:_titleLabel.leadingAnchor],
        [_subtitleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:container.bottomAnchor constant:-12],

        [_shareButton.topAnchor constraintEqualToAnchor:container.topAnchor constant:8],
        [_shareButton.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-10],
        [_shareButton.widthAnchor constraintEqualToConstant:36],
        [_shareButton.heightAnchor constraintEqualToConstant:36],

        [playButton.topAnchor constraintEqualToAnchor:container.topAnchor],
        [playButton.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [playButton.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
        [playButton.trailingAnchor constraintEqualToAnchor:_shareButton.leadingAnchor],

        [_logButton.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-8],
        [_logButton.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-10],
        [_logButton.widthAnchor constraintEqualToConstant:36],
        [_logButton.heightAnchor constraintEqualToConstant:36],
    ]];
    // The subtitle gives up the log button's width only when the
    // button is actually there; configure swaps these.
    _subtitleTrailingToLog = [_subtitleLabel.trailingAnchor
        constraintEqualToAnchor:_logButton.leadingAnchor constant:-8];
    _subtitleTrailingToContainer = [_subtitleLabel.trailingAnchor
        constraintEqualToAnchor:container.trailingAnchor constant:-12];
    _subtitleTrailingToLog.active = YES;
    return self;
}

- (void)configureWithTitle:(NSString *)title
                 videoPath:(NSString *)videoPath
           durationSeconds:(NSInteger)durationSeconds
                  inputLog:(NSDictionary *)inputLog
      presentingController:(UIViewController *)presentingController {
    _cardTitle = [title copy] ?: @"";
    _inputLog = [inputLog isKindOfClass:[NSDictionary class]]
        ? [inputLog copy] : @{};
    _logButton.hidden = !_inputLog.count;
    _subtitleTrailingToLog.active = !_logButton.hidden;
    _subtitleTrailingToContainer.active = _logButton.hidden;
    _videoPath = [videoPath copy];
    _presentingController = presentingController;
    _titleLabel.text = title.length ? title : NSLocalizedString(@"EZMusicVideo.Title", nil);

    BOOL exists = videoPath.length > 0 &&
        [[NSFileManager defaultManager] fileExistsAtPath:videoPath];
    NSMutableString *subtitle = [NSMutableString stringWithString:
        NSLocalizedString(@"EZMusicVideo.SavedInGallery", nil)];
    if (durationSeconds > 0) {
        [subtitle appendFormat:@" • %ld:%02ld",
            (long)(durationSeconds / 60), (long)(durationSeconds % 60)];
    }
    _subtitleLabel.text = exists ? subtitle
        : NSLocalizedString(@"EZMusicVideo.FileMissing", nil);
    _playBadge.hidden = !exists;
    _shareButton.enabled = exists;

    _thumbnailView.image = nil;
    if (!exists) return;
    NSString *path = _videoPath;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
        AVAssetImageGenerator *generator =
            [[AVAssetImageGenerator alloc] initWithAsset:asset];
        generator.appliesPreferredTrackTransform = YES;
        generator.maximumSize = CGSizeMake(240, 426);
        CGImageRef frame = [generator copyCGImageAtTime:CMTimeMakeWithSeconds(0.5, 600)
                                             actualTime:nil error:nil];
        UIImage *thumbnail = frame ? [UIImage imageWithCGImage:frame] : nil;
        if (frame) CGImageRelease(frame);
        dispatch_async(dispatch_get_main_queue(), ^{
            // The row may have been reused for another video meanwhile.
            if ([self->_videoPath isEqualToString:path]) {
                self->_thumbnailView.image = thumbnail;
            }
        });
    });
}

- (void)playTapped {
    if (!_videoPath.length ||
        ![[NSFileManager defaultManager] fileExistsAtPath:_videoPath]) return;
    AVPlayer *player = [AVPlayer playerWithURL:[NSURL fileURLWithPath:_videoPath]];
    AVPlayerViewController *controller = [[AVPlayerViewController alloc] init];
    controller.player = player;
    [_presentingController presentViewController:controller animated:YES completion:^{
        [player play];
    }];
}

- (void)logTapped {
    if (!_inputLog.count || !_presentingController) return;
    EZMusicVideoLogViewController *viewer =
        [[EZMusicVideoLogViewController alloc] initWithTitle:_cardTitle
                                                    inputLog:_inputLog];
    [_presentingController presentViewController:viewer
                                        animated:YES completion:nil];
}

- (UIViewController *)topPresenter {
    UIViewController *presenter = _presentingController;
    if (!presenter) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (window.isKeyWindow) {
                    presenter = window.rootViewController;
                    break;
                }
            }
            if (presenter) break;
        }
    }
    while (presenter.presentedViewController &&
           !presenter.presentedViewController.isBeingDismissed)
        presenter = presenter.presentedViewController;
    return presenter;
}

- (void)shareTapped {
    if (!_videoPath.length ||
        ![[NSFileManager defaultManager] fileExistsAtPath:_videoPath]) return;
    // The video carries the song: sharing it out is a music export,
    // gated like every other song export (server decides).
    __weak typeof(self) weakSelf = self;
    [[EZEntitlementManager shared]
        requireExportGateForKind:EZExportKindMusic
                          edited:NO
                 durationSeconds:0
                       presenter:[self topPresenter]
                         message:NSLocalizedString(@"EZMusic.Paywall.ExportMessage", nil)
                     featureName:NSLocalizedString(@"EZCoinStore.Feature.AIMusic", nil)
                         proceed:^{
        [weakSelf shareTappedNow];
    }];
}

- (void)shareTappedNow {
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:_videoPath]]
          applicationActivities:nil];
    share.popoverPresentationController.sourceView = _shareButton;
    share.popoverPresentationController.sourceRect = _shareButton.bounds;
    [[self topPresenter] presentViewController:share animated:YES completion:nil];
}

@end
