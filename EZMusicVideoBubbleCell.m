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
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>

@implementation EZMusicVideoBubbleCell {
    UIImageView *_thumbnailView;
    UIImageView *_playBadge;
    UILabel *_titleLabel;
    UILabel *_subtitleLabel;
    UIButton *_shareButton;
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
        [_subtitleLabel.trailingAnchor constraintEqualToAnchor:_titleLabel.trailingAnchor],
        [_subtitleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:container.bottomAnchor constant:-12],

        [_shareButton.topAnchor constraintEqualToAnchor:container.topAnchor constant:8],
        [_shareButton.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-10],
        [_shareButton.widthAnchor constraintEqualToConstant:36],
        [_shareButton.heightAnchor constraintEqualToConstant:36],

        [playButton.topAnchor constraintEqualToAnchor:container.topAnchor],
        [playButton.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [playButton.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
        [playButton.trailingAnchor constraintEqualToAnchor:_shareButton.leadingAnchor],
    ]];
    return self;
}

- (void)configureWithTitle:(NSString *)title
                 videoPath:(NSString *)videoPath
           durationSeconds:(NSInteger)durationSeconds
      presentingController:(UIViewController *)presentingController {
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

- (void)shareTapped {
    if (!_videoPath.length ||
        ![[NSFileManager defaultManager] fileExistsAtPath:_videoPath]) return;
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:_videoPath]]
          applicationActivities:nil];
    share.popoverPresentationController.sourceView = _shareButton;
    share.popoverPresentationController.sourceRect = _shareButton.bounds;
    [_presentingController presentViewController:share animated:YES completion:nil];
}

@end
