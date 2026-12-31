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
#import "EZPhotoGalleryViewController.h"
#import "EZPhotoGalleryAnalysisService.h"
#import "EZMusicVideoRenderer.h"
#import "helpers.h"
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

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

// ── Timeline editor support ──────────────────────────────────────────
// The scene log doubles as a tangible timeline: every cut shows its
// thumbnail, timing, and lyric, a cut's visual can be replaced from
// the gallery, Files, or a fresh generation, and Re-render encodes
// the edited timeline over the song audio. Handlers on the cell let
// the chat layer own delivery, generation (model choice), and audio
// resolution; everything visual lives here.

typedef void (^EZMVRerenderHandler)(NSString *title, NSDictionary *inputLog,
                                    NSString *videoPath, NSInteger durationSeconds);
typedef void (^EZMVGenerateSceneHandler)(NSString *prompt, NSDictionary *inputLog,
    void (^completion)(NSString * _Nullable path, NSString * _Nullable errorText));
typedef void (^EZMVAudioResolver)(NSDictionary *inputLog,
    void (^completion)(NSURL * _Nullable audioURL));

static NSString *EZMVDocumentsDirectory(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
        NSUserDomainMask, YES).firstObject ?: @"";
}

/// Resolves a log path to an existing absolute path confined under
/// Documents, or nil when the file is gone or the path would escape
/// Documents. A stale absolute path from another install resolves
/// by its part below Documents; an absolute path outside Documents
/// and any ".." escape are rejected outright. A bare filename (no
/// directory part) may still be found in the gallery / attachments
/// folders, where older logs recorded names only -- a path that
/// names a folder never falls back to a same-named file elsewhere.
static NSString * _Nullable EZMVResolveLogPath(NSString *path) {
    if (![path isKindOfClass:[NSString class]] || !path.length) return nil;
    NSString *documents = EZMVDocumentsDirectory().stringByStandardizingPath;
    if (!documents.length) return nil;
    NSString *relative = path.stringByStandardizingPath;
    // Only an absolute path from another install resolves by its part
    // below Documents; a relative path that merely contains a
    // Documents folder names that folder and must keep it.
    if ([relative hasPrefix:@"/"]) {
        NSRange marker = [relative rangeOfString:@"/Documents/"
            options:NSBackwardsSearch];
        if (marker.location != NSNotFound) {
            relative = [relative substringFromIndex:
                marker.location + marker.length];
        }
    }
    if (!relative.length || [relative hasPrefix:@"/"] ||
        [relative isEqualToString:@".."] ||
        [relative hasPrefix:@"../"] ||
        [relative containsString:@"/../"]) {
        return nil;
    }
    NSFileManager *files = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithObject:
        [documents stringByAppendingPathComponent:relative]];
    if (![relative containsString:@"/"]) {
        [candidates addObject:[EZPhotoGalleryDirectory()
            stringByAppendingPathComponent:relative]];
        [candidates addObject:[[documents
            stringByAppendingPathComponent:@"EZAttachments"]
            stringByAppendingPathComponent:relative]];
    }
    NSString *prefix = [documents stringByAppendingString:@"/"];
    for (NSString *candidate in candidates) {
        NSString *standard = candidate.stringByStandardizingPath;
        if (![standard hasPrefix:prefix]) continue;
        BOOL isDirectory = NO;
        if ([files fileExistsAtPath:standard isDirectory:&isDirectory] &&
            !isDirectory) return standard;
    }
    return nil;
}

/// Log-path form for an absolute path: root-relative below Documents
/// when possible, else EZPhotoGallery/<basename> (the same identity
/// the create_music_video log persists).
static NSString *EZMVLogPathForAbsolutePath(NSString *absolutePath) {
    NSString *standard = absolutePath.stringByStandardizingPath ?: @"";
    NSString *documents = EZMVDocumentsDirectory().stringByStandardizingPath;
    NSString *prefix = [documents stringByAppendingString:@"/"];
    if (documents.length && [standard hasPrefix:prefix]) {
        return [standard substringFromIndex:prefix.length];
    }
    return [NSString stringWithFormat:@"EZPhotoGallery/%@",
        standard.lastPathComponent ?: @""];
}

static BOOL EZMVIsVideoPath(NSString *path) {
    return [@[@"mp4", @"mov", @"m4v", @"avi", @"webm"]
        containsObject:path.pathExtension.lowercaseString ?: @""];
}

static BOOL EZMVIsGIFPath(NSString *path) {
    return [path.pathExtension.lowercaseString isEqualToString:@"gif"] ||
        EZFileIsAnimatedGIF(path);
}

static NSString *EZMVFormatTime(double seconds) {
    if (!isfinite(seconds) || seconds < 0) seconds = 0;
    NSInteger total = (NSInteger)llround(seconds);
    return [NSString stringWithFormat:@"%ld:%02ld",
        (long)(total / 60), (long)(total % 60)];
}

static double EZMVEntryDouble(NSDictionary *entry, NSString *key, double fallback) {
    id value = entry[key];
    return [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : fallback;
}

// Thumbnails are cached by path + modification time so a replaced
// file never serves the old cut's frame, and decoded off-main:
// ImageIO first frame for stills/GIFs (downsampled), an
// AVAssetImageGenerator frame for video.
static NSCache<NSString *, UIImage *> *EZMVThumbnailCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 240;
    });
    return cache;
}

static NSString *EZMVThumbnailKey(NSString *path, double videoTime) {
    NSDate *modified = [[NSFileManager defaultManager]
        attributesOfItemAtPath:path error:nil][NSFileModificationDate];
    return [NSString stringWithFormat:@"%@|%f|%.1f", path,
        modified.timeIntervalSince1970, EZMVIsVideoPath(path) ? videoTime : 0];
}

static UIImage * _Nullable EZMVDecodeThumbnail(NSString *path, double videoTime) {
    if (EZMVIsVideoPath(path)) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:
            [NSURL fileURLWithPath:path] options:nil];
        AVAssetImageGenerator *generator =
            [[AVAssetImageGenerator alloc] initWithAsset:asset];
        generator.appliesPreferredTrackTransform = YES;
        generator.maximumSize = CGSizeMake(216, 216);
        generator.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(1, 600);
        generator.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(1, 600);
        double at = MAX(0, videoTime);
        Float64 duration = CMTimeGetSeconds(asset.duration);
        if (isfinite(duration) && duration > 0) at = MIN(at, MAX(0, duration - 0.05));
        CGImageRef frame = [generator
            copyCGImageAtTime:CMTimeMakeWithSeconds(at, 600)
                   actualTime:nil error:nil];
        UIImage *image = frame ? [UIImage imageWithCGImage:frame] : nil;
        if (frame) CGImageRelease(frame);
        return image;
    }
    CGImageSourceRef source = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!source) return nil;
    NSDictionary *options = @{
        (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (NSString *)kCGImageSourceThumbnailMaxPixelSize: @216,
    };
    CGImageRef frame = CGImageSourceCreateThumbnailAtIndex(source, 0,
        (__bridge CFDictionaryRef)options);
    CFRelease(source);
    UIImage *image = frame ? [UIImage imageWithCGImage:frame] : nil;
    if (frame) CGImageRelease(frame);
    return image;
}

/// Calls completion on the main queue with the thumbnail (or nil).
/// The token identifies this exact file version so a reused row can
/// drop a late result for a cut it no longer shows.
static void EZMVLoadThumbnail(NSString *path, double videoTime,
                              void (^completion)(UIImage * _Nullable image,
                                                 NSString *token)) {
    NSString *token = EZMVThumbnailKey(path, videoTime);
    UIImage *cached = [EZMVThumbnailCache() objectForKey:token];
    if (cached) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(cached, token); });
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *image = EZMVDecodeThumbnail(path, videoTime);
        if (image) [EZMVThumbnailCache() setObject:image forKey:token];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(image, token); });
    });
}

/// Full-size animated image for a GIF: authored frame delays summed
/// into the loop duration. Decoded frames are byte-budgeted: at
/// 1024px a square frame decodes to 1024*1024*4 = 4 MiB, so the old
/// flat 120-frame cap could hold 120*4 MiB = 480 MiB for one scene.
/// A 64 MiB total budget caps that frame size at 16 frames; smaller
/// frames keep proportionally more (up to 120), sampled evenly over
/// the loop so the animation and its duration are preserved.
static UIImage * _Nullable EZMVAnimatedGIFImage(NSString *path) {
    CGImageSourceRef source = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!source) return nil;
    size_t count = CGImageSourceGetCount(source);
    if (count <= 1) {
        CFRelease(source);
        return EZImageFromFilePathWithMaxDimension(path, 2048);
    }
    double totalDelay = 0;
    // Budget from the largest frame, not frame 0: a GIF whose later
    // frames are bigger than its first would otherwise decode past
    // the byte budget below.
    double pixelWidth = 0;
    double pixelHeight = 0;
    for (size_t i = 0; i < count; i++) {
        NSDictionary *properties = (__bridge_transfer NSDictionary *)
            CGImageSourceCopyPropertiesAtIndex(source, i, NULL);
        NSDictionary *gif = properties[(NSString *)kCGImagePropertyGIFDictionary];
        NSNumber *delay = gif[(NSString *)kCGImagePropertyGIFUnclampedDelayTime]
            ?: gif[(NSString *)kCGImagePropertyGIFDelayTime];
        double seconds = delay ? delay.doubleValue : 0.1;
        totalDelay += seconds > 0.001 ? seconds : 0.1;
        id widthValue = properties[
            (NSString *)kCGImagePropertyPixelWidth];
        id heightValue = properties[
            (NSString *)kCGImagePropertyPixelHeight];
        double frameWidth = [widthValue isKindOfClass:[NSNumber class]]
            ? [widthValue doubleValue] : 0;
        double frameHeight = [heightValue isKindOfClass:[NSNumber class]]
            ? [heightValue doubleValue] : 0;
        if (frameWidth > 0 && frameHeight > 0 &&
            frameWidth * frameHeight > pixelWidth * pixelHeight) {
            pixelWidth = frameWidth;
            pixelHeight = frameHeight;
        }
    }
    if (!(pixelWidth > 0) || !(pixelHeight > 0)) {
        pixelWidth = pixelHeight = 1024;
    }
    double scale = MIN(1.0, 1024.0 / MAX(pixelWidth, pixelHeight));
    double bytesPerFrame = MAX(1.0,
        pixelWidth * scale * pixelHeight * scale * 4.0);
    size_t maxFrames = (size_t)MAX(2.0, MIN(120.0,
        floor(64.0 * 1024 * 1024 / bytesPerFrame)));
    size_t stride = count > maxFrames
        ? (count + maxFrames - 1) / maxFrames : 1;
    NSDictionary *options = @{
        (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (NSString *)kCGImageSourceThumbnailMaxPixelSize: @1024,
    };
    NSMutableArray<UIImage *> *frames = [NSMutableArray array];
    for (size_t i = 0; i < count; i += stride) {
        CGImageRef frame = CGImageSourceCreateThumbnailAtIndex(source, i,
            (__bridge CFDictionaryRef)options);
        if (frame) {
            [frames addObject:[UIImage imageWithCGImage:frame]];
            CGImageRelease(frame);
        }
    }
    CFRelease(source);
    if (!frames.count) return nil;
    if (frames.count == 1) return frames.firstObject;
    return [UIImage animatedImageWithImages:frames
                                   duration:MAX(totalDelay, 0.1)];
}

static UIButton *EZMVGoldButton(NSString *title, BOOL filled) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    button.layer.cornerRadius = 12;
    button.clipsToBounds = YES;
    if (filled) {
        [button setBackgroundImage:[EZTheme primaryGradientImage]
                          forState:UIControlStateNormal];
        [button setTitleColor:[EZTheme userBubbleTextColor]
                     forState:UIControlStateNormal];
    } else {
        button.backgroundColor = [EZTheme cardColor];
        [button setTitleColor:[EZTheme goldColor]
                     forState:UIControlStateNormal];
        button.layer.borderColor = [EZTheme hairlineColor].CGColor;
        button.layer.borderWidth = 1;
    }
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

// ── Full-scene viewer ────────────────────────────────────────────────
// Tap a timeline thumbnail: stills and GIFs (animated) open here in
// the app's own styled viewer with pinch zoom; video cuts play in
// AVPlayerViewController instead.

@interface EZMusicVideoSceneViewerViewController : UIViewController <UIScrollViewDelegate>
- (instancetype)initWithPath:(NSString *)path title:(NSString *)title;
@end

@implementation EZMusicVideoSceneViewerViewController {
    NSString *_path;
    NSString *_sceneTitle;
    UIScrollView *_scrollView;
    UIImageView *_imageView;
    UIActivityIndicatorView *_spinner;
    UILabel *_missingLabel;
}

- (instancetype)initWithPath:(NSString *)path title:(NSString *)title {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _path = [path copy] ?: @"";
    _sceneTitle = [title copy] ?: @"";
    self.modalPresentationStyle = UIModalPresentationPageSheet;
    return self;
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

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = _sceneTitle;
    titleLabel.font = [UIFont boldSystemFontOfSize:20];
    titleLabel.textColor = [EZTheme primaryTextColor];
    titleLabel.textAlignment = NSTextAlignmentCenter;
    titleLabel.numberOfLines = 0;
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:titleLabel];

    _scrollView = [[UIScrollView alloc] init];
    _scrollView.minimumZoomScale = 1;
    _scrollView.maximumZoomScale = 4;
    _scrollView.delegate = self;
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_scrollView];

    _imageView = [[UIImageView alloc] init];
    _imageView.contentMode = UIViewContentModeScaleAspectFit;
    [_scrollView addSubview:_imageView];

    _spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    _spinner.color = [EZTheme goldColor];
    _spinner.hidesWhenStopped = YES;
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_spinner];

    _missingLabel = [[UILabel alloc] init];
    _missingLabel.text = NSLocalizedString(@"EZMusicVideo.FileMissing", nil);
    _missingLabel.font = [UIFont systemFontOfSize:16];
    _missingLabel.textColor = [EZTheme secondaryTextColor];
    _missingLabel.textAlignment = NSTextAlignmentCenter;
    _missingLabel.numberOfLines = 0;
    _missingLabel.hidden = YES;
    _missingLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_missingLabel];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [closeButton.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [closeButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [closeButton.heightAnchor constraintEqualToConstant:40],

        [titleLabel.topAnchor constraintEqualToAnchor:closeButton.bottomAnchor constant:4],
        [titleLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [titleLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],

        [_scrollView.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:12],
        [_scrollView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [_scrollView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [_scrollView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],

        [_spinner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_spinner.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],

        [_missingLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_missingLabel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [_missingLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:safe.leadingAnchor constant:32],
        [_missingLabel.trailingAnchor constraintLessThanOrEqualToAnchor:safe.trailingAnchor constant:-32],
    ]];

    NSString *path = _path;
    if (!path.length ||
        ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        _missingLabel.hidden = NO;
        return;
    }
    [_spinner startAnimating];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *image = EZMVIsGIFPath(path)
            ? EZMVAnimatedGIFImage(path)
            : EZImageFromFilePathWithMaxDimension(path, 2048);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf->_spinner stopAnimating];
            strongSelf->_imageView.image = image;
            strongSelf->_missingLabel.hidden = image != nil;
            [strongSelf.view setNeedsLayout];
        });
    });
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (_scrollView.zoomScale <= 1.001) {
        _imageView.frame = _scrollView.bounds;
        _scrollView.contentSize = _scrollView.bounds.size;
    }
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return _imageView;
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

// ── Replace-scene sheet ──────────────────────────────────────────────
// Styled card sheet (never a stock action sheet): pick an existing
// visual from the gallery or Files, or generate a new scene from a
// prompt. Gallery/Files presentation is handed back to the log
// viewer so this sheet is fully dismissed before the picker opens;
// generation runs inline here with its quote and progress state.

@interface EZMusicVideoReplaceSheetViewController : UIViewController <UITextViewDelegate>
@property (nonatomic, copy) void (^onReplacePath)(NSString *path, BOOL everywhere);
@property (nonatomic, copy) void (^onChooseGallery)(BOOL everywhere);
@property (nonatomic, copy) void (^onChooseFiles)(BOOL everywhere);
- (instancetype)initWithSceneTitle:(NSString *)sceneTitle
                             lyric:(NSString *)lyric
                          inputLog:(NSDictionary *)inputLog
                   generateHandler:(EZMVGenerateSceneHandler)generateHandler;
@end

@implementation EZMusicVideoReplaceSheetViewController {
    NSString *_sceneTitle;
    NSString *_lyric;
    NSDictionary *_inputLog;
    EZMVGenerateSceneHandler _generateHandler;
    UISwitch *_everywhereSwitch;
    UIView *_generateSection;
    UITextView *_promptView;
    UIButton *_generateButton;
    UIActivityIndicatorView *_spinner;
    UILabel *_errorLabel;
    NSMutableArray<UIButton *> *_optionButtons;
    BOOL _generating;
}

- (instancetype)initWithSceneTitle:(NSString *)sceneTitle
                             lyric:(NSString *)lyric
                          inputLog:(NSDictionary *)inputLog
                   generateHandler:(EZMVGenerateSceneHandler)generateHandler {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _sceneTitle = [sceneTitle copy] ?: @"";
    _lyric = [lyric copy] ?: @"";
    _inputLog = [inputLog copy] ?: @{};
    _generateHandler = [generateHandler copy];
    _optionButtons = [NSMutableArray array];
    self.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15, *)) {
        UISheetPresentationController *sheet = self.sheetPresentationController;
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                          UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    return self;
}

- (UIButton *)optionButtonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *button = EZMVGoldButton(title, NO);
    [button addTarget:self action:action
     forControlEvents:UIControlEventTouchUpInside];
    [button.heightAnchor constraintEqualToConstant:52].active = YES;
    [_optionButtons addObject:button];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [EZTheme backgroundColor];

    UIScrollView *scrollView = [[UIScrollView alloc] init];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scrollView];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scrollView addSubview:stack];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = [NSString stringWithFormat:@"%@ — %@",
        NSLocalizedString(@"EZMusicVideo.Replace", nil), _sceneTitle];
    titleLabel.font = [UIFont boldSystemFontOfSize:22];
    titleLabel.textColor = [EZTheme primaryTextColor];
    titleLabel.textAlignment = NSTextAlignmentCenter;
    titleLabel.numberOfLines = 0;
    [stack addArrangedSubview:titleLabel];

    if (_lyric.length) {
        UILabel *lyricLabel = [[UILabel alloc] init];
        lyricLabel.text = _lyric;
        lyricLabel.font = [UIFont italicSystemFontOfSize:15];
        lyricLabel.textColor = [EZTheme secondaryTextColor];
        lyricLabel.textAlignment = NSTextAlignmentCenter;
        lyricLabel.numberOfLines = 0;
        [stack addArrangedSubview:lyricLabel];
    }

    [stack addArrangedSubview:[self
        optionButtonWithTitle:NSLocalizedString(@"EZMusicVideo.FromGallery", nil)
                       action:@selector(galleryTapped)]];
    [stack addArrangedSubview:[self
        optionButtonWithTitle:NSLocalizedString(@"EZMusicVideo.FromFiles", nil)
                       action:@selector(filesTapped)]];
    if (_generateHandler) {
        [stack addArrangedSubview:[self
            optionButtonWithTitle:NSLocalizedString(@"EZMusicVideo.GenerateNewScene", nil)
                           action:@selector(generateSectionTapped)]];
    }

    // Generate section, revealed in place: prompt, quote, Generate.
    _generateSection = [[UIView alloc] init];
    _generateSection.hidden = YES;
    _generateSection.translatesAutoresizingMaskIntoConstraints = NO;
    UIStackView *generateStack = [[UIStackView alloc] init];
    generateStack.axis = UILayoutConstraintAxisVertical;
    generateStack.spacing = 10;
    generateStack.translatesAutoresizingMaskIntoConstraints = NO;
    [_generateSection addSubview:generateStack];
    [generateStack.topAnchor constraintEqualToAnchor:_generateSection.topAnchor].active = YES;
    [generateStack.leadingAnchor constraintEqualToAnchor:_generateSection.leadingAnchor].active = YES;
    [generateStack.trailingAnchor constraintEqualToAnchor:_generateSection.trailingAnchor].active = YES;
    [generateStack.bottomAnchor constraintEqualToAnchor:_generateSection.bottomAnchor].active = YES;

    _promptView = [[UITextView alloc] init];
    _promptView.text = _lyric;
    _promptView.font = [UIFont systemFontOfSize:16];
    _promptView.textColor = [EZTheme primaryTextColor];
    _promptView.backgroundColor = [EZTheme cardColor];
    _promptView.layer.cornerRadius = 12;
    _promptView.layer.borderColor = [EZTheme hairlineColor].CGColor;
    _promptView.layer.borderWidth = 1;
    _promptView.textContainerInset = UIEdgeInsetsMake(10, 10, 10, 10);
    _promptView.delegate = self;
    _promptView.translatesAutoresizingMaskIntoConstraints = NO;
    [_promptView.heightAnchor constraintEqualToConstant:110].active = YES;
    UIToolbar *keyboardBar = [[UIToolbar alloc]
        initWithFrame:CGRectMake(0, 0, 0, 44)];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                             target:nil action:nil];
    UIBarButtonItem *done = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(keyboardDoneTapped)];
    keyboardBar.items = @[flex, done];
    _promptView.inputAccessoryView = keyboardBar;
    [generateStack addArrangedSubview:_promptView];

    UILabel *quoteLabel = [[UILabel alloc] init];
    quoteLabel.text = NSLocalizedString(@"EZMusicVideo.GenerateQuote", nil);
    quoteLabel.font = [UIFont systemFontOfSize:14];
    quoteLabel.textColor = [EZTheme secondaryTextColor];
    quoteLabel.textAlignment = NSTextAlignmentCenter;
    quoteLabel.numberOfLines = 0;
    [generateStack addArrangedSubview:quoteLabel];

    _generateButton = EZMVGoldButton(
        NSLocalizedString(@"EZMusicVideo.Generate", nil), YES);
    [_generateButton addTarget:self action:@selector(generateTapped)
              forControlEvents:UIControlEventTouchUpInside];
    [_generateButton.heightAnchor constraintEqualToConstant:52].active = YES;
    [generateStack addArrangedSubview:_generateButton];

    _spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.color = [EZTheme goldColor];
    _spinner.hidesWhenStopped = YES;
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [generateStack addArrangedSubview:_spinner];

    _errorLabel = [[UILabel alloc] init];
    _errorLabel.font = [UIFont systemFontOfSize:14];
    _errorLabel.textColor = [UIColor colorWithRed:1 green:0.45 blue:0.4 alpha:1];
    _errorLabel.textAlignment = NSTextAlignmentCenter;
    _errorLabel.numberOfLines = 0;
    _errorLabel.hidden = YES;
    [generateStack addArrangedSubview:_errorLabel];

    [stack addArrangedSubview:_generateSection];

    // Replace-everywhere toggle: off by default, so a replacement
    // touches only this cut unless the user asks for every repeat.
    UIView *everywhereRow = [[UIView alloc] init];
    everywhereRow.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *everywhereLabel = [[UILabel alloc] init];
    everywhereLabel.text =
        NSLocalizedString(@"EZMusicVideo.ReplaceEverywhere", nil);
    everywhereLabel.font = [UIFont systemFontOfSize:15];
    everywhereLabel.textColor = [EZTheme primaryTextColor];
    everywhereLabel.numberOfLines = 0;
    everywhereLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [everywhereRow addSubview:everywhereLabel];
    _everywhereSwitch = [[UISwitch alloc] init];
    _everywhereSwitch.on = NO;
    _everywhereSwitch.onTintColor = [EZTheme goldColor];
    _everywhereSwitch.translatesAutoresizingMaskIntoConstraints = NO;
    [everywhereRow addSubview:_everywhereSwitch];
    [NSLayoutConstraint activateConstraints:@[
        [everywhereLabel.leadingAnchor constraintEqualToAnchor:everywhereRow.leadingAnchor],
        [everywhereLabel.topAnchor constraintEqualToAnchor:everywhereRow.topAnchor constant:6],
        [everywhereLabel.bottomAnchor constraintEqualToAnchor:everywhereRow.bottomAnchor constant:-6],
        [everywhereLabel.trailingAnchor constraintEqualToAnchor:_everywhereSwitch.leadingAnchor constant:-12],
        [_everywhereSwitch.trailingAnchor constraintEqualToAnchor:everywhereRow.trailingAnchor],
        [_everywhereSwitch.centerYAnchor constraintEqualToAnchor:everywhereRow.centerYAnchor],
    ]];
    [stack addArrangedSubview:everywhereRow];

    UIButton *cancelButton = EZMVGoldButton(
        NSLocalizedString(@"EZMusic.Action.Cancel", nil), NO);
    [cancelButton setTitleColor:[EZTheme secondaryTextColor]
                       forState:UIControlStateNormal];
    [cancelButton addTarget:self action:@selector(cancelTapped)
           forControlEvents:UIControlEventTouchUpInside];
    [cancelButton.heightAnchor constraintEqualToConstant:52].active = YES;
    [_optionButtons addObject:cancelButton];
    [stack addArrangedSubview:cancelButton];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scrollView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scrollView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scrollView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],

        [stack.topAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor constant:20],
        [stack.leadingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.trailingAnchor constant:-20],
        [stack.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.bottomAnchor constant:-20],
        [stack.widthAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.widthAnchor constant:-40],
    ]];
    [self updateGenerateButton];
}

- (void)updateGenerateButton {
    NSString *prompt = [_promptView.text stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    _generateButton.enabled = prompt.length > 0 && !_generating;
    _generateButton.alpha = _generateButton.enabled ? 1 : 0.45;
}

- (void)textViewDidChange:(UITextView *)textView {
    [self updateGenerateButton];
}

- (void)keyboardDoneTapped {
    [self.view endEditing:YES];
}

- (void)setGenerating:(BOOL)generating {
    _generating = generating;
    if (generating) [_spinner startAnimating];
    else [_spinner stopAnimating];
    for (UIButton *button in _optionButtons) {
        button.enabled = !generating;
        button.alpha = generating ? 0.45 : 1;
    }
    _everywhereSwitch.enabled = !generating;
    _promptView.editable = !generating;
    self.modalInPresentation = generating;
    [self updateGenerateButton];
}

- (void)galleryTapped {
    BOOL everywhere = _everywhereSwitch.on;
    void (^choose)(BOOL) = self.onChooseGallery;
    [self dismissViewControllerAnimated:YES completion:^{
        if (choose) choose(everywhere);
    }];
}

- (void)filesTapped {
    BOOL everywhere = _everywhereSwitch.on;
    void (^choose)(BOOL) = self.onChooseFiles;
    [self dismissViewControllerAnimated:YES completion:^{
        if (choose) choose(everywhere);
    }];
}

- (void)generateSectionTapped {
    _generateSection.hidden = NO;
    if (@available(iOS 15, *)) {
        [self.sheetPresentationController animateChanges:^{
            self.sheetPresentationController.selectedDetentIdentifier =
                UISheetPresentationControllerDetentIdentifierLarge;
        }];
    }
    [_promptView becomeFirstResponder];
}

- (void)generateTapped {
    if (_generating || !_generateHandler) return;
    NSString *prompt = [_promptView.text stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!prompt.length) return;
    [self.view endEditing:YES];
    _errorLabel.hidden = YES;
    [self setGenerating:YES];
    BOOL everywhere = _everywhereSwitch.on;
    __weak typeof(self) weakSelf = self;
    // Exactly the typed prompt: suffix and model choice belong to
    // the handler, which knows the generation settings.
    _generateHandler(prompt, _inputLog,
        ^(NSString * _Nullable path, NSString * _Nullable errorText) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf setGenerating:NO];
            if (path.length) {
                void (^replace)(NSString *, BOOL) = strongSelf.onReplacePath;
                [strongSelf dismissViewControllerAnimated:YES completion:^{
                    if (replace) replace(path, everywhere);
                }];
            } else {
                strongSelf->_errorLabel.text = errorText.length ? errorText
                    : NSLocalizedString(@"EZMusicVideo.GenerateQuote", nil);
                strongSelf->_errorLabel.hidden = NO;
            }
        });
    });
}

- (void)cancelTapped {
    if (_generating) return;
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

// ── Timeline row ─────────────────────────────────────────────────────
// One cut: 72×72 thumbnail, scene number + time range, the lyric it
// illustrates (full text, never shrunk to fit), and its own Replace
// button. Edited cuts carry a gold badge; a missing file dims the
// thumbnail and says so.

@interface EZMusicVideoTimelineCell : UITableViewCell
- (void)configureWithIndex:(NSUInteger)index
                     title:(NSString *)title
                     lyric:(NSString *)lyric
                    edited:(BOOL)edited
              resolvedPath:(NSString * _Nullable)resolvedPath
             thumbnailTime:(double)thumbnailTime
            replaceHandler:(void (^)(NSUInteger index))replaceHandler;
@end

@implementation EZMusicVideoTimelineCell {
    UIImageView *_thumbnailView;
    UILabel *_titleLabel;
    UILabel *_statusLabel;
    UILabel *_lyricLabel;
    UIButton *_replaceButton;
    NSUInteger _index;
    NSString *_thumbnailToken;
    void (^_replaceHandler)(NSUInteger index);
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style
              reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];
    self.selectionStyle = UITableViewCellSelectionStyleNone;

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [EZTheme cardColor];
    card.layer.cornerRadius = 12;
    card.layer.borderColor = [EZTheme hairlineColor].CGColor;
    card.layer.borderWidth = 1;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:card];

    _thumbnailView = [[UIImageView alloc] init];
    _thumbnailView.contentMode = UIViewContentModeScaleAspectFill;
    _thumbnailView.clipsToBounds = YES;
    _thumbnailView.layer.cornerRadius = 8;
    _thumbnailView.backgroundColor = [EZTheme backgroundColor];
    _thumbnailView.tintColor = [EZTheme secondaryTextColor];
    _thumbnailView.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:_thumbnailView];

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.font = [UIFont boldSystemFontOfSize:15];
    _titleLabel.textColor = [EZTheme primaryTextColor];
    _titleLabel.numberOfLines = 0;
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _statusLabel = [[UILabel alloc] init];
    _statusLabel.font = [UIFont boldSystemFontOfSize:12];
    _statusLabel.textColor = [EZTheme goldColor];
    _statusLabel.numberOfLines = 0;
    _statusLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _lyricLabel = [[UILabel alloc] init];
    _lyricLabel.font = [UIFont systemFontOfSize:14];
    _lyricLabel.textColor = [EZTheme secondaryTextColor];
    _lyricLabel.numberOfLines = 0;
    _lyricLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *labels = [[UIStackView alloc]
        initWithArrangedSubviews:@[_titleLabel, _statusLabel, _lyricLabel]];
    labels.axis = UILayoutConstraintAxisVertical;
    labels.spacing = 3;
    labels.alignment = UIStackViewAlignmentFill;
    labels.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:labels];

    _replaceButton = EZMVGoldButton(
        NSLocalizedString(@"EZMusicVideo.Replace", nil), NO);
    _replaceButton.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [_replaceButton addTarget:self action:@selector(replaceTapped)
             forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:_replaceButton];

    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:5],
        [card.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-5],
        [card.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16],
        [card.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16],

        [_thumbnailView.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
        [_thumbnailView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [_thumbnailView.widthAnchor constraintEqualToConstant:72],
        [_thumbnailView.heightAnchor constraintEqualToConstant:72],
        [_thumbnailView.bottomAnchor constraintLessThanOrEqualToAnchor:card.bottomAnchor constant:-12],

        [labels.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
        [labels.leadingAnchor constraintEqualToAnchor:_thumbnailView.trailingAnchor constant:12],
        [labels.trailingAnchor constraintEqualToAnchor:_replaceButton.leadingAnchor constant:-10],
        [labels.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],

        [_replaceButton.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
        [_replaceButton.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [_replaceButton.widthAnchor constraintGreaterThanOrEqualToConstant:84],
        [_replaceButton.heightAnchor constraintEqualToConstant:40],
    ]];
    return self;
}

- (void)configureWithIndex:(NSUInteger)index
                     title:(NSString *)title
                     lyric:(NSString *)lyric
                    edited:(BOOL)edited
              resolvedPath:(NSString * _Nullable)resolvedPath
             thumbnailTime:(double)thumbnailTime
            replaceHandler:(void (^)(NSUInteger index))replaceHandler {
    _index = index;
    _replaceHandler = [replaceHandler copy];
    _titleLabel.text = title;
    _lyricLabel.text = lyric;
    _lyricLabel.hidden = !lyric.length;

    NSMutableArray<NSString *> *status = [NSMutableArray array];
    if (edited) {
        [status addObject:NSLocalizedString(@"EZMusicVideo.Edited", nil)];
    }
    if (!resolvedPath) {
        [status addObject:NSLocalizedString(@"EZMusicVideo.FileMissing", nil)];
    }
    _statusLabel.text = [status componentsJoinedByString:@" • "];
    _statusLabel.hidden = !status.count;
    _statusLabel.textColor = resolvedPath
        ? [EZTheme goldColor]
        : [UIColor colorWithRed:1 green:0.45 blue:0.4 alpha:1];

    _thumbnailView.image = [UIImage systemImageNamed:@"photo"];
    _thumbnailView.contentMode = UIViewContentModeCenter;
    _thumbnailView.alpha = resolvedPath ? 1 : 0.35;
    _thumbnailToken = resolvedPath
        ? EZMVThumbnailKey(resolvedPath, thumbnailTime) : nil;
    if (!resolvedPath) return;
    __weak typeof(self) weakSelf = self;
    EZMVLoadThumbnail(resolvedPath, thumbnailTime,
        ^(UIImage * _Nullable image, NSString *token) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !image) return;
        // A reused row may already show a different cut (or this
        // cut's replacement); only the exact file version this
        // configuration asked for may land.
        if (![strongSelf->_thumbnailToken isEqualToString:token]) return;
        strongSelf->_thumbnailView.contentMode = UIViewContentModeScaleAspectFill;
        strongSelf->_thumbnailView.image = image;
    });
}

- (void)replaceTapped {
    if (_replaceHandler) _replaceHandler(_index);
}

@end

@interface EZMusicVideoLogViewController : UIViewController
    <UITableViewDataSource, UITableViewDelegate,
     UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate>
- (instancetype)initWithTitle:(NSString *)title
                    videoPath:(NSString *)videoPath
                     inputLog:(NSDictionary *)inputLog
              rerenderHandler:(EZMVRerenderHandler)rerenderHandler
              generateHandler:(EZMVGenerateSceneHandler)generateHandler
                audioResolver:(EZMVAudioResolver)audioResolver;
@end

@implementation EZMusicVideoLogViewController {
    NSString *_videoTitle;
    NSString *_videoPath;
    NSDictionary *_inputLog;
    EZMVRerenderHandler _rerenderHandler;
    EZMVGenerateSceneHandler _generateHandler;
    EZMVAudioResolver _audioResolver;
    NSString *_logText;
    UITextView *_textView;
    UIButton *_copyButton;
    UIButton *_shareButton;
    UISegmentedControl *_segmentedControl;
    UITableView *_tableView;
    UIView *_bottomBar;
    UIButton *_rerenderButton;
    UISwitch *_removeWatermarkSwitch;
    BOOL _removeWatermark;
    UILabel *_errorLabel;
    UIView *_progressOverlay;
    UILabel *_progressLabel;
    UIView *_discardOverlay;
    NSLayoutConstraint *_contentBottomToBar;
    NSLayoutConstraint *_contentBottomToSafe;
    // Editable timeline: mutable copies of the log's entries (or a
    // uniform fallback built from its sources). Edits replace the
    // path only; timing, lyric, captions, and source ranges ride
    // along untouched.
    NSMutableArray<NSMutableDictionary *> *_cuts;
    // Planned entries past the 300s render ceiling. They are not
    // shown or rendered (the renderer caps at 300s, and a missing
    // tail file must not block a re-render it never appears in),
    // but they are re-appended when the log is persisted so a
    // re-render never permanently drops the tail of a long song.
    NSMutableArray<NSMutableDictionary *> *_preservedTailCuts;
    NSMutableSet<NSNumber *> *_editedIndexes;
    NSMutableArray<NSDictionary *> *_sceneEdits;
    BOOL _dirty;
    BOOL _rendering;
    BOOL _copying;
    NSUInteger _pendingReplaceIndex;
    BOOL _pendingEverywhere;
}

- (instancetype)initWithTitle:(NSString *)title
                    videoPath:(NSString *)videoPath
                     inputLog:(NSDictionary *)inputLog
              rerenderHandler:(EZMVRerenderHandler)rerenderHandler
              generateHandler:(EZMVGenerateSceneHandler)generateHandler
                audioResolver:(EZMVAudioResolver)audioResolver {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _videoTitle = [title copy] ?: @"";
    _videoPath = [videoPath copy] ?: @"";
    _inputLog = [inputLog copy] ?: @{};
    _rerenderHandler = [rerenderHandler copy];
    _generateHandler = [generateHandler copy];
    _audioResolver = [audioResolver copy];
    // This item's own watermark choice, recorded in its log when a
    // re-render removed it. Never a global preference.
    _removeWatermark = [_inputLog[@"remove_watermark"]
        respondsToSelector:@selector(boolValue)] &&
        [_inputLog[@"remove_watermark"] boolValue] &&
        [EZEntitlementManager shared].canRemoveWatermark;
    _editedIndexes = [NSMutableSet set];
    _sceneEdits = [NSMutableArray array];
    _cuts = [self buildCutsFromInputLog:_inputLog];
    // The log text can run to hundreds of prompts plus a JSON copy
    // of the whole log; building it here froze the tap on the main
    // thread. viewDidLoad builds it off-main instead.
    self.modalPresentationStyle = UIModalPresentationPageSheet;
    return self;
}

/// Timeline cuts from the log. planned_timeline entries are kept as
/// mutable copies exactly as recorded; when the log has none (older
/// or uniform renders), cuts are rebuilt uniformly from
/// resolved_sources (else the requested image paths that still
/// resolve) at seconds_per_image, covering the estimated/requested
/// duration when known, else one cut per source.
- (NSMutableArray<NSMutableDictionary *> *)buildCutsFromInputLog:(NSDictionary *)inputLog {
    NSMutableArray<NSMutableDictionary *> *cuts = [NSMutableArray array];
    double secondsPerImage = EZMVEntryDouble(inputLog, @"seconds_per_image", 0);
    if (!isfinite(secondsPerImage) || secondsPerImage <= 0) {
        secondsPerImage = 3.5;
    }
    // Same 1-4s pacing the model path enforces; a logged value
    // outside it must not stretch or shred the rebuilt timeline.
    secondsPerImage = MAX(1.0, MIN(4.0, secondsPerImage));
    // Render ceiling: 300s at the 1s minimum pacing is at most 300
    // cuts, however large the logged total or timeline claims to be.
    // Entries past the ceiling are preserved separately (see
    // _preservedTailCuts) instead of being dropped from the log.
    const double maxTotalSeconds = 300;
    const NSUInteger maxCuts = 300;
    _preservedTailCuts = [NSMutableArray array];

    double cursor = 0;
    BOOL tailStarted = NO;
    for (id raw in EZMVLogArray(inputLog[@"planned_timeline"])) {
        if (![raw isKindOfClass:[NSDictionary class]]) continue;
        if (tailStarted || cuts.count >= maxCuts ||
            cursor >= maxTotalSeconds) {
            tailStarted = YES;
            [_preservedTailCuts addObject:[raw mutableCopy]];
            continue;
        }
        NSMutableDictionary *entry = [raw mutableCopy];
        // A planned entry with a missing/empty path stays as a
        // missing-file row (Replace can fix it; re-render names it)
        // instead of silently dropping that stretch of the song.
        if (![entry[@"path"] isKindOfClass:[NSString class]]) {
            entry[@"path"] = @"";
        }
        double start = EZMVEntryDouble(entry, @"start_seconds", cursor);
        double duration = EZMVEntryDouble(entry, @"duration_seconds",
            secondsPerImage);
        if (!isfinite(start) || start < 0) start = cursor;
        if (!isfinite(duration) || duration <= 0) {
            duration = secondsPerImage;
        }
        if (start >= maxTotalSeconds) {
            tailStarted = YES;
            [_preservedTailCuts addObject:entry];
            continue;
        }
        // An entry crossing the ceiling keeps its true duration in
        // the log; only the render copy is clamped to 300s (see
        // rerenderTapped), so persisting cannot shorten it.
        entry[@"start_seconds"] = @(start);
        entry[@"duration_seconds"] = @(duration);
        cursor = MAX(cursor, start + duration);
        [cuts addObject:entry];
    }
    if (cuts.count) return cuts;

    NSMutableArray<NSString *> *sources = [NSMutableArray array];
    for (id raw in EZMVLogArray(inputLog[@"resolved_sources"])) {
        NSString *path = EZMVLogString(raw);
        if (path.length) [sources addObject:path];
    }
    if (!sources.count) {
        for (id raw in EZMVLogArray(inputLog[@"image_paths_requested"])) {
            NSString *path = EZMVLogString(raw);
            if (path.length && EZMVResolveLogPath(path)) {
                [sources addObject:path];
            }
        }
    }
    if (!sources.count) return cuts;

    double total = EZMVEntryDouble(inputLog, @"estimated_seconds", 0);
    if (!isfinite(total) || total <= 0) {
        total = EZMVEntryDouble(inputLog, @"duration_seconds", 0);
    }
    if (!isfinite(total) || total < 0) total = 0;
    total = MIN(total, maxTotalSeconds);
    // This timeline is synthetic, so it is capped at the ceiling
    // outright: with no known total, one cut per source at up to
    // 4s each would otherwise build (and persist) far past 300s.
    NSUInteger count = MIN(sources.count,
        (NSUInteger)floor(maxTotalSeconds / secondsPerImage));
    if (total > 0) {
        count = MIN(maxCuts,
            (NSUInteger)MAX(1.0, ceil(total / secondsPerImage)));
    }
    for (NSUInteger i = 0; i < count; i++) {
        double start = i * secondsPerImage;
        double duration = secondsPerImage;
        if (total > 0 && i == count - 1) duration = MAX(0.1, total - start);
        [cuts addObject:[@{
            @"path": sources[i % sources.count],
            @"start_seconds": @(start),
            @"duration_seconds": @(duration),
            @"lyric": @"",
        } mutableCopy]];
    }
    return cuts;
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

    _segmentedControl = [[UISegmentedControl alloc] initWithItems:@[
        NSLocalizedString(@"EZMusicVideo.Timeline", nil),
        NSLocalizedString(@"EZMusicVideo.SceneLog", nil),
    ]];
    _segmentedControl.backgroundColor = [EZTheme cardColor];
    [_segmentedControl setBackgroundImage:[EZTheme selectedSegmentGradientImage]
                                 forState:UIControlStateSelected
                               barMetrics:UIBarMetricsDefault];
    [_segmentedControl setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [EZTheme secondaryTextColor]}
        forState:UIControlStateNormal];
    [_segmentedControl setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [EZTheme userBubbleTextColor]}
        forState:UIControlStateSelected];
    _segmentedControl.selectedSegmentIndex = _cuts.count ? 0 : 1;
    if (!_cuts.count) {
        [_segmentedControl setEnabled:NO forSegmentAtIndex:0];
    }
    _segmentedControl.translatesAutoresizingMaskIntoConstraints = NO;
    [_segmentedControl addTarget:self action:@selector(segmentChanged)
                forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:_segmentedControl];

    UIView *contentView = [[UIView alloc] init];
    contentView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:contentView];

    _tableView = [[UITableView alloc] initWithFrame:CGRectZero
                                              style:UITableViewStylePlain];
    _tableView.backgroundColor = [UIColor clearColor];
    _tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    _tableView.dataSource = self;
    _tableView.delegate = self;
    _tableView.rowHeight = UITableViewAutomaticDimension;
    _tableView.estimatedRowHeight = 104;
    [_tableView registerClass:[EZMusicVideoTimelineCell class]
        forCellReuseIdentifier:@"EZMusicVideoTimelineCell"];
    _tableView.translatesAutoresizingMaskIntoConstraints = NO;
    [contentView addSubview:_tableView];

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
    [contentView addSubview:textView];

    _errorLabel = [[UILabel alloc] init];
    _errorLabel.font = [UIFont systemFontOfSize:14];
    _errorLabel.textColor = [UIColor colorWithRed:1 green:0.45 blue:0.4 alpha:1];
    _errorLabel.textAlignment = NSTextAlignmentCenter;
    _errorLabel.numberOfLines = 0;
    _errorLabel.hidden = YES;
    _errorLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_errorLabel];

    _bottomBar = [[UIView alloc] init];
    _bottomBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_bottomBar];

    _rerenderButton = EZMVGoldButton(
        NSLocalizedString(@"EZMusicVideo.ReRender", nil), YES);
    [_rerenderButton addTarget:self action:@selector(rerenderTapped)
              forControlEvents:UIControlEventTouchUpInside];
    [_bottomBar addSubview:_rerenderButton];

    UILabel *watermarkLabel = [[UILabel alloc] init];
    watermarkLabel.text = NSLocalizedString(@"EZWatermark.RemoveWatermark", nil);
    watermarkLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    watermarkLabel.textColor = [EZTheme primaryTextColor];
    watermarkLabel.numberOfLines = 2;
    watermarkLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_bottomBar addSubview:watermarkLabel];
    _removeWatermarkSwitch = [[UISwitch alloc] init];
    _removeWatermarkSwitch.on = _removeWatermark;
    _removeWatermarkSwitch.onTintColor = [EZTheme goldColor];
    _removeWatermarkSwitch.translatesAutoresizingMaskIntoConstraints = NO;
    [_removeWatermarkSwitch addTarget:self
                               action:@selector(removeWatermarkToggled:)
                     forControlEvents:UIControlEventValueChanged];
    [_bottomBar addSubview:_removeWatermarkSwitch];
    [NSLayoutConstraint activateConstraints:@[
        [watermarkLabel.topAnchor constraintEqualToAnchor:_bottomBar.topAnchor constant:8],
        [watermarkLabel.leadingAnchor constraintEqualToAnchor:_bottomBar.leadingAnchor constant:20],
        [watermarkLabel.trailingAnchor constraintEqualToAnchor:_removeWatermarkSwitch.leadingAnchor constant:-12],
        [watermarkLabel.heightAnchor constraintEqualToConstant:40],
        [_removeWatermarkSwitch.centerYAnchor constraintEqualToAnchor:watermarkLabel.centerYAnchor],
        [_removeWatermarkSwitch.trailingAnchor constraintEqualToAnchor:_bottomBar.trailingAnchor constant:-20],
    ]];
    [self updateRerenderButton];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    _contentBottomToBar = [contentView.bottomAnchor
        constraintEqualToAnchor:_errorLabel.topAnchor constant:-8];
    _contentBottomToSafe = [contentView.bottomAnchor
        constraintEqualToAnchor:safe.bottomAnchor constant:-16];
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

        [_segmentedControl.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:12],
        [_segmentedControl.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [_segmentedControl.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [_segmentedControl.heightAnchor constraintEqualToConstant:38],

        [contentView.topAnchor constraintEqualToAnchor:_segmentedControl.bottomAnchor constant:12],
        [contentView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [contentView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],

        [_tableView.topAnchor constraintEqualToAnchor:contentView.topAnchor],
        [_tableView.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor],
        [_tableView.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor],
        [_tableView.bottomAnchor constraintEqualToAnchor:contentView.bottomAnchor],

        [textView.topAnchor constraintEqualToAnchor:contentView.topAnchor],
        [textView.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor constant:16],
        [textView.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor constant:-16],
        [textView.bottomAnchor constraintEqualToAnchor:contentView.bottomAnchor],

        [_errorLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [_errorLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [_errorLabel.bottomAnchor constraintEqualToAnchor:_bottomBar.topAnchor constant:-6],

        [_bottomBar.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_bottomBar.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_bottomBar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [_bottomBar.heightAnchor constraintEqualToConstant:128],

        [_rerenderButton.topAnchor constraintEqualToAnchor:_bottomBar.topAnchor constant:66],
        [_rerenderButton.leadingAnchor constraintEqualToAnchor:_bottomBar.leadingAnchor constant:20],
        [_rerenderButton.trailingAnchor constraintEqualToAnchor:_bottomBar.trailingAnchor constant:-20],
        [_rerenderButton.heightAnchor constraintEqualToConstant:52],
    ]];
    [self applySegmentVisibility];
    [self buildLogTextInBackground];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Swipe-to-dismiss attempts while modalInPresentation is on
    // (dirty edits, rendering, copying) land here so the styled
    // discard confirmation can answer instead of silence.
    self.presentationController.delegate = self;
    [self updateModalInPresentation];
}

- (void)segmentChanged {
    [self applySegmentVisibility];
}

- (void)applySegmentVisibility {
    BOOL timeline = _segmentedControl.selectedSegmentIndex == 0;
    _tableView.hidden = !timeline;
    _textView.hidden = timeline;
    _bottomBar.hidden = !timeline;
    _errorLabel.hidden = !timeline || !_errorLabel.text.length;
    _contentBottomToBar.active = timeline;
    _contentBottomToSafe.active = !timeline;
}

- (void)showInlineError:(NSString *)message {
    _errorLabel.text = message;
    _errorLabel.hidden = !message.length ||
        _segmentedControl.selectedSegmentIndex != 0;
}

- (void)updateRerenderButton {
    _rerenderButton.enabled = _cuts.count > 0 && !_rendering && !_copying;
    _rerenderButton.alpha = _rerenderButton.enabled ? 1 : 0.45;
    // Unsaved edits get the emphasized treatment: a bright border
    // over the gold fill until the re-render lands.
    _rerenderButton.layer.borderColor = [UIColor whiteColor].CGColor;
    _rerenderButton.layer.borderWidth = _dirty ? 2 : 0;
    _removeWatermarkSwitch.enabled = !_rendering && !_copying;
}

- (void)removeWatermarkToggled:(UISwitch *)sender {
    if (!sender.on) {
        _removeWatermark = NO;
        return;
    }
    // Anyone may check the switch; non-subscribers only get the
    // paid-feature popup and the switch snaps back off.
    sender.on = NO;
    __weak typeof(self) weakSelf = self;
    [[EZEntitlementManager shared]
        requireWatermarkRemovalGateWithPresenter:self
                                         proceed:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_removeWatermark = YES;
        strongSelf->_removeWatermarkSwitch.on = YES;
    }];
}

/// Swipe-dismiss is blocked while there is anything to lose or
/// anything in flight; the discard confirmation (close button or
/// swipe attempt) is the only way out with unsaved edits.
- (void)updateModalInPresentation {
    self.modalInPresentation = _dirty || _rendering || _copying;
}

// Builds the log text off the main thread and fills it in when
// ready. Copy/Share tapped first build it on demand instead (see
// ensureLogText), so neither ever waits on or misses the text. The
// input log itself stays: the timeline edits and re-renders from it.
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
            strongSelf->_textView.text = strongSelf->_logText;
        });
    });
}

- (NSString *)ensureLogText {
    if (!_logText) {
        _logText = [[self buildLogTextWithTitle:_videoTitle
                                       inputLog:_inputLog] copy];
        _textView.text = _logText;
    }
    return _logText;
}

// ── Timeline table ───────────────────────────────────────────────────

- (NSString *)sceneTitleForIndex:(NSUInteger)index {
    return [NSString stringWithFormat:
        NSLocalizedString(@"EZMusicVideo.SceneNumber", nil),
        (unsigned long)(index + 1)];
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_cuts.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    EZMusicVideoTimelineCell *cell = [tableView
        dequeueReusableCellWithIdentifier:@"EZMusicVideoTimelineCell"
                             forIndexPath:indexPath];
    NSUInteger index = (NSUInteger)indexPath.row;
    NSDictionary *entry = _cuts[index];
    double start = EZMVEntryDouble(entry, @"start_seconds", 0);
    double duration = MAX(0, EZMVEntryDouble(entry, @"duration_seconds", 0));
    NSString *title = [NSString stringWithFormat:@"%@  •  %@–%@",
        [self sceneTitleForIndex:index],
        EZMVFormatTime(start), EZMVFormatTime(start + duration)];
    double thumbnailTime = EZMVEntryDouble(entry, @"source_start_seconds", 0.5);
    __weak typeof(self) weakSelf = self;
    [cell configureWithIndex:index
                       title:title
                       lyric:EZMVLogString(entry[@"lyric"])
                      edited:[_editedIndexes containsObject:@(index)]
                resolvedPath:EZMVResolveLogPath(EZMVLogString(entry[@"path"]))
               thumbnailTime:thumbnailTime
              replaceHandler:^(NSUInteger replaceIndex) {
        [weakSelf replaceTappedForIndex:replaceIndex];
    }];
    return cell;
}

- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    NSUInteger index = (NSUInteger)indexPath.row;
    if (index >= _cuts.count) return;
    NSString *resolved = EZMVResolveLogPath(
        EZMVLogString(_cuts[index][@"path"]));
    NSString *sceneTitle = [self sceneTitleForIndex:index];
    if (resolved && EZMVIsVideoPath(resolved)) {
        AVPlayer *player = [AVPlayer playerWithURL:
            [NSURL fileURLWithPath:resolved]];
        AVPlayerViewController *controller =
            [[AVPlayerViewController alloc] init];
        controller.player = player;
        [self presentViewController:controller animated:YES completion:^{
            [player play];
        }];
        return;
    }
    EZMusicVideoSceneViewerViewController *viewer =
        [[EZMusicVideoSceneViewerViewController alloc]
            initWithPath:resolved ?: @"" title:sceneTitle];
    [self presentViewController:viewer animated:YES completion:nil];
}

// ── Replace flow ─────────────────────────────────────────────────────

- (void)replaceTappedForIndex:(NSUInteger)index {
    if (index >= _cuts.count || _rendering || _copying) return;
    [self showInlineError:nil];
    EZMusicVideoReplaceSheetViewController *sheet =
        [[EZMusicVideoReplaceSheetViewController alloc]
            initWithSceneTitle:[self sceneTitleForIndex:index]
                         lyric:EZMVLogString(_cuts[index][@"lyric"])
                      inputLog:_inputLog
               generateHandler:_generateHandler];
    __weak typeof(self) weakSelf = self;
    sheet.onReplacePath = ^(NSString *path, BOOL everywhere) {
        [weakSelf applyReplacementPath:path toIndex:index everywhere:everywhere];
    };
    sheet.onChooseGallery = ^(BOOL everywhere) {
        [weakSelf chooseFromGalleryForIndex:index everywhere:everywhere];
    };
    sheet.onChooseFiles = ^(BOOL everywhere) {
        [weakSelf chooseFromFilesForIndex:index everywhere:everywhere];
    };
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)chooseFromGalleryForIndex:(NSUInteger)index everywhere:(BOOL)everywhere {
    EZPhotoGalleryViewController *gallery =
        [[EZPhotoGalleryViewController alloc] init];
    __weak typeof(self) weakSelf = self;
    gallery.onSelectMediaURL = ^(NSURL *fileURL) {
        // The gallery dismisses itself on selection; apply once
        // that dismissal has landed so the table reload is visible.
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf applyReplacementPath:fileURL.path
                                   toIndex:index everywhere:everywhere];
        });
    };
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:gallery];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15, *)) {
        UISheetPresentationController *sheet = nav.sheetPresentationController;
        sheet.detents = @[UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)chooseFromFilesForIndex:(NSUInteger)index everywhere:(BOOL)everywhere {
    _pendingReplaceIndex = index;
    _pendingEverywhere = everywhere;
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[UTTypeImage, UTTypeMovie, UTTypeGIF]
                                asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *picked = urls.firstObject;
    NSUInteger index = _pendingReplaceIndex;
    BOOL everywhere = _pendingEverywhere;
    [controller dismissViewControllerAnimated:YES completion:^{
        if (!picked) return;
        // Size first, on metadata only: an unreadable/empty pick
        // fails here instead of after a whole-file copy. No size
        // rejection: the copy runs in the background with progress.
        NSDictionary *attributes = [[NSFileManager defaultManager]
            attributesOfItemAtPath:picked.path error:nil];
        if (![attributes[NSFileSize] unsignedLongLongValue]) {
            [self showInlineError:NSLocalizedString(
                @"EZMusicVideo.SceneCopyFailed", nil)];
            return;
        }
        // Copy into the gallery under a unique name so the cut
        // keeps pointing at a file the app owns.
        NSString *directory = EZPhotoGalleryDirectory();
        NSString *base = picked.path.lastPathComponent.stringByDeletingPathExtension;
        if (!base.length) base = @"scene";
        NSString *extension = picked.path.pathExtension;
        NSString *name = [NSString stringWithFormat:@"%@-%@%@",
            base, [NSUUID UUID].UUIDString,
            extension.length ? [@"." stringByAppendingString:extension] : @""];
        NSString *destination = [directory stringByAppendingPathComponent:name];
        [self setCopying:YES];
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [[NSFileManager defaultManager] createDirectoryAtPath:directory
                withIntermediateDirectories:YES attributes:nil error:nil];
            BOOL copied = [[NSFileManager defaultManager]
                copyItemAtPath:picked.path toPath:destination error:nil];
            if (!copied) {
                [[NSFileManager defaultManager]
                    removeItemAtPath:destination error:nil];
            } else {
                [[EZPhotoGalleryAnalysisService sharedService]
                    recordOrigin:@"attached" forPath:destination];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf setCopying:NO];
                if (copied) {
                    [strongSelf applyReplacementPath:destination
                                             toIndex:index
                                          everywhere:everywhere];
                } else {
                    [strongSelf showInlineError:NSLocalizedString(
                        @"EZMusicVideo.SceneCopyFailed", nil)];
                }
            });
        });
    }];
}

/// Applies a replacement visual to one cut (or every cut showing the
/// same original path). Only the path changes: timing, lyric,
/// captions, and lyric timing are preserved; a video source range
/// is kept for a video replacement and cleared for a still/GIF,
/// where it would point into nothing.
- (void)applyReplacementPath:(NSString *)absolutePath
                     toIndex:(NSUInteger)index
                  everywhere:(BOOL)everywhere {
    if (!absolutePath.length || index >= _cuts.count) return;
    NSString *fromPath = EZMVLogString(_cuts[index][@"path"]);
    NSString *toPath = EZMVLogPathForAbsolutePath(absolutePath);
    BOOL replacementIsVideo = EZMVIsVideoPath(absolutePath);
    for (NSUInteger i = 0; i < _cuts.count; i++) {
        if (i != index &&
            !(everywhere &&
              [EZMVLogString(_cuts[i][@"path"]) isEqualToString:fromPath])) {
            continue;
        }
        _cuts[i][@"path"] = toPath;
        if (!replacementIsVideo) {
            [_cuts[i] removeObjectForKey:@"source_start_seconds"];
            [_cuts[i] removeObjectForKey:@"source_end_seconds"];
        }
        [_editedIndexes addObject:@(i)];
    }
    if (everywhere) {
        for (NSMutableDictionary *tailCut in _preservedTailCuts) {
            if (![EZMVLogString(tailCut[@"path"])
                    isEqualToString:fromPath]) continue;
            tailCut[@"path"] = toPath;
            if (!replacementIsVideo) {
                [tailCut removeObjectForKey:@"source_start_seconds"];
                [tailCut removeObjectForKey:@"source_end_seconds"];
            }
        }
    }
    [_sceneEdits addObject:@{
        @"cut_index": @(index + 1),
        @"from_path": fromPath,
        @"to_path": toPath,
        @"everywhere": @(everywhere),
        @"at": [[NSISO8601DateFormatter new]
            stringFromDate:[NSDate date]],
    }];
    _dirty = YES;
    [self updateModalInPresentation];
    [self showInlineError:nil];
    [self updateRerenderButton];
    [_tableView reloadData];
}

// ── Re-render ────────────────────────────────────────────────────────

- (void)setRendering:(BOOL)rendering {
    _rendering = rendering;
    [self updateRerenderButton];
    if (rendering) {
        if (!_progressOverlay) {
            _progressOverlay = [[UIView alloc] init];
            _progressOverlay.backgroundColor =
                [UIColor colorWithWhite:0 alpha:0.55];
            _progressOverlay.translatesAutoresizingMaskIntoConstraints = NO;
            UIStackView *stack = [[UIStackView alloc] init];
            stack.axis = UILayoutConstraintAxisVertical;
            stack.spacing = 14;
            stack.alignment = UIStackViewAlignmentCenter;
            stack.translatesAutoresizingMaskIntoConstraints = NO;
            UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
                initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
            spinner.color = [EZTheme goldColor];
            [spinner startAnimating];
            UILabel *label = [[UILabel alloc] init];
            _progressLabel = label;
            label.text = NSLocalizedString(@"EZMusicVideo.ReRendering", nil);
            label.font = [UIFont boldSystemFontOfSize:17];
            label.textColor = [EZTheme primaryTextColor];
            label.textAlignment = NSTextAlignmentCenter;
            label.numberOfLines = 0;
            [stack addArrangedSubview:spinner];
            [stack addArrangedSubview:label];
            [_progressOverlay addSubview:stack];
            [NSLayoutConstraint activateConstraints:@[
                [stack.centerXAnchor constraintEqualToAnchor:_progressOverlay.centerXAnchor],
                [stack.centerYAnchor constraintEqualToAnchor:_progressOverlay.centerYAnchor],
                [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:_progressOverlay.leadingAnchor constant:32],
                [stack.trailingAnchor constraintLessThanOrEqualToAnchor:_progressOverlay.trailingAnchor constant:-32],
            ]];
        }
        // Only install on first show: re-adding an overlay that is
        // already up (copy during render, render after render)
        // would stack another set of edge constraints each time.
        // Removal deactivates them, so a later show reinstalls.
        if (_progressOverlay.superview != self.view) {
            [self.view addSubview:_progressOverlay];
            [NSLayoutConstraint activateConstraints:@[
                [_progressOverlay.topAnchor constraintEqualToAnchor:self.view.topAnchor],
                [_progressOverlay.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
                [_progressOverlay.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
                [_progressOverlay.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
            ]];
        }
        _progressLabel.text =
            NSLocalizedString(@"EZMusicVideo.ReRendering", nil);
        // The renderer has no cancellation, so the overlay blocks
        // interaction (including Close) until it finishes.
    } else if (!_copying) {
        [_progressOverlay removeFromSuperview];
    } else {
        _progressLabel.text =
            NSLocalizedString(@"EZMusicVideo.CopyingScene", nil);
    }
    [self updateModalInPresentation];
    [self updateRerenderButton];
}

/// Background scene-file copy: same blocking progress overlay as
/// rendering, with its own label, until the copy lands or fails.
- (void)setCopying:(BOOL)copying {
    _copying = copying;
    if (copying) {
        // Build/show the overlay through the rendering path's
        // layout, then swap the label to the copy text.
        BOOL wasRendering = _rendering;
        [self setRendering:YES];
        _rendering = wasRendering;
        _progressLabel.text =
            NSLocalizedString(@"EZMusicVideo.CopyingScene", nil);
    } else if (!_rendering) {
        [_progressOverlay removeFromSuperview];
    }
    [self updateModalInPresentation];
    [self updateRerenderButton];
}

- (NSURL * _Nullable)fallbackAudioURL {
    for (NSString *key in @[@"audio_resolved_path", @"audio_path"]) {
        NSString *resolved = EZMVResolveLogPath(EZMVLogString(_inputLog[key]));
        if (resolved) return [NSURL fileURLWithPath:resolved];
    }
    return nil;
}

- (EZMusicVideoTransition)transitionFromInputLog {
    NSString *name = EZMVLogString(_inputLog[@"transition"]).lowercaseString;
    if ([name isEqualToString:@"blend"]) return EZMusicVideoTransitionBlend;
    if ([name isEqualToString:@"cube"]) return EZMusicVideoTransitionCube;
    if ([name isEqualToString:@"flip"]) return EZMusicVideoTransitionFlip;
    if ([name isEqualToString:@"curl"]) return EZMusicVideoTransitionCurl;
    return EZMusicVideoTransitionAuto;
}

- (void)rerenderTapped {
    if (!_cuts.count || _rendering || _copying) return;
    [self showInlineError:nil];

    // Every cut must resolve before encoding starts; name the first
    // missing scene instead of failing inside the renderer.
    NSMutableArray<NSDictionary *> *renderTimeline = [NSMutableArray array];
    for (NSUInteger i = 0; i < _cuts.count; i++) {
        NSString *resolved = EZMVResolveLogPath(
            EZMVLogString(_cuts[i][@"path"]));
        if (!resolved) {
            [self showInlineError:[NSString stringWithFormat:@"%@ — %@",
                [self sceneTitleForIndex:i],
                NSLocalizedString(@"EZMusicVideo.FileMissing", nil)]];
            [_tableView scrollToRowAtIndexPath:
                [NSIndexPath indexPathForRow:(NSInteger)i inSection:0]
                atScrollPosition:UITableViewScrollPositionMiddle animated:YES];
            return;
        }
        NSMutableDictionary *entry = [_cuts[i] mutableCopy];
        entry[@"path"] = resolved;
        // The log keeps a ceiling-crossing entry's true duration;
        // the render copy ends at the renderer's 300s cap.
        double start = EZMVEntryDouble(entry, @"start_seconds", 0);
        double duration = EZMVEntryDouble(entry, @"duration_seconds", 0);
        if (start < 300 && start + duration > 300) {
            entry[@"duration_seconds"] = @(300 - start);
        }
        [renderTimeline addObject:entry];
    }

    [self setRendering:YES];
    __weak typeof(self) weakSelf = self;
    void (^startRender)(NSURL * _Nullable) = ^(NSURL * _Nullable audioURL) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (!audioURL) {
            [strongSelf setRendering:NO];
            [strongSelf showInlineError:
                NSLocalizedString(@"EZMusicVideo.AudioMissing", nil)];
            return;
        }
        NSString *title = EZMVLogString(strongSelf->_inputLog[@"title"]);
        if (!title.length) title = strongSelf->_videoTitle;
        NSString *artist = EZMVLogString(strongSelf->_inputLog[@"artist"]);
        [EZMusicVideoRenderer renderWithTimeline:renderTimeline
                                        audioURL:audioURL
                                      transition:[strongSelf transitionFromInputLog]
                              maxDurationSeconds:300
                                 outputDirectory:EZPhotoGalleryDirectory()
                                           title:title.length ? title : nil
                                          artist:artist.length ? artist : nil
                                watermarkEnabled:!(strongSelf->_removeWatermark &&
                                    [EZEntitlementManager shared].canRemoveWatermark)
                                      completion:^(NSURL * _Nullable videoURL,
                                                   NSError * _Nullable error) {
            __strong typeof(weakSelf) innerSelf = weakSelf;
            if (!innerSelf) return;
            [innerSelf setRendering:NO];
            if (!videoURL) {
                NSString *message = error.localizedDescription.length
                    ? [NSString stringWithFormat:NSLocalizedString(
                        @"EZMusicVideo.RerenderFailed", nil),
                        error.localizedDescription]
                    : NSLocalizedString(
                        @"EZMusicVideo.RerenderFailedNoDetail", nil);
                [innerSelf showInlineError:message];
                return;
            }
            [innerSelf finishRerenderWithVideoURL:videoURL title:title];
        }];
    };

    if (_audioResolver) {
        _audioResolver(_inputLog, ^(NSURL * _Nullable audioURL) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                startRender(audioURL ?: [strongSelf fallbackAudioURL]);
            });
        });
    } else {
        startRender([self fallbackAudioURL]);
    }
}

/// Success: persist the edited timeline into a copy of the log
/// (log-path form, scene_edits appended, sources refreshed), hand
/// the new video to the chat layer, and dismiss. The handler
/// delivers the card; this viewer does not present a player.
- (void)finishRerenderWithVideoURL:(NSURL *)videoURL title:(NSString *)title {
    NSMutableDictionary *updatedLog = [_inputLog mutableCopy]
        ?: [NSMutableDictionary dictionary];
    NSMutableArray<NSDictionary *> *editedEntries = [NSMutableArray array];
    NSMutableArray<NSString *> *uniqueSources = [NSMutableArray array];
    // Edited cuts first, then the preserved past-ceiling tail, so
    // planned_timeline and resolved_sources keep the whole song.
    for (NSMutableDictionary *cut in
            [_cuts arrayByAddingObjectsFromArray:_preservedTailCuts]) {
        NSMutableDictionary *entry = [cut mutableCopy];
        NSString *resolved = EZMVResolveLogPath(EZMVLogString(entry[@"path"]));
        NSString *logPath = resolved
            ? EZMVLogPathForAbsolutePath(resolved)
            : EZMVLogString(entry[@"path"]);
        entry[@"path"] = logPath;
        [editedEntries addObject:[entry copy]];
        if (logPath.length && ![uniqueSources containsObject:logPath]) {
            [uniqueSources addObject:logPath];
        }
    }
    updatedLog[@"planned_timeline"] = editedEntries;
    updatedLog[@"planned_timeline_count"] = @(editedEntries.count);
    NSMutableArray *sceneEdits = [EZMVLogArray(_inputLog[@"scene_edits"])
        mutableCopy];
    [sceneEdits addObjectsFromArray:_sceneEdits];
    updatedLog[@"scene_edits"] = sceneEdits;
    updatedLog[@"resolved_sources"] = uniqueSources;
    updatedLog[@"remove_watermark"] = @(_removeWatermark &&
        [EZEntitlementManager shared].canRemoveWatermark);

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoURL options:nil];
    Float64 seconds = CMTimeGetSeconds(asset.duration);
    NSInteger duration = isfinite(seconds) && seconds > 0
        ? (NSInteger)llround(seconds) : 0;

    _dirty = NO;
    [self updateModalInPresentation];
    EZMVRerenderHandler handler = _rerenderHandler;
    NSDictionary *logCopy = [updatedLog copy];
    NSString *videoPath = videoURL.path ?: @"";
    [self dismissViewControllerAnimated:YES completion:^{
        if (handler) handler(title, logCopy, videoPath, duration);
    }];
}

- (void)closeTapped {
    if (_rendering || _copying) return;
    if (_dirty) {
        [self showDiscardConfirmation];
        return;
    }
    [self dismissViewControllerAnimated:YES completion:nil];
}

/// Swipe attempt while modalInPresentation blocks dismissal: with
/// unsaved edits it gets the same confirmation as Close; while
/// rendering/copying the progress overlay already says why.
- (void)presentationControllerDidAttemptToDismiss:
    (UIPresentationController *)presentationController {
    if (_dirty && !_rendering && !_copying) {
        [self showDiscardConfirmation];
    }
}

/// Styled discard confirmation (never a stock alert): unsaved scene
/// edits -- including paid generated scenes -- are only lost when
/// the user picks Discard here.
- (void)showDiscardConfirmation {
    if (_discardOverlay) return;
    UIView *overlay = [[UIView alloc] init];
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    overlay.translatesAutoresizingMaskIntoConstraints = NO;
    _discardOverlay = overlay;

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [EZTheme backgroundColor];
    card.layer.cornerRadius = 16;
    card.layer.borderColor = [EZTheme hairlineColor].CGColor;
    card.layer.borderWidth = 1;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:card];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = NSLocalizedString(
        @"EZMusicVideo.DiscardEditsTitle", nil);
    titleLabel.font = [UIFont boldSystemFontOfSize:19];
    titleLabel.textColor = [EZTheme primaryTextColor];
    titleLabel.textAlignment = NSTextAlignmentCenter;
    titleLabel.numberOfLines = 0;

    UILabel *messageLabel = [[UILabel alloc] init];
    messageLabel.text = NSLocalizedString(
        @"EZMusicVideo.DiscardEditsMessage", nil);
    messageLabel.font = [UIFont systemFontOfSize:15];
    messageLabel.textColor = [EZTheme secondaryTextColor];
    messageLabel.textAlignment = NSTextAlignmentCenter;
    messageLabel.numberOfLines = 0;

    UIButton *keepButton = EZMVGoldButton(NSLocalizedString(
        @"EZMusicVideo.KeepEditing", nil), YES);
    [keepButton addTarget:self action:@selector(keepEditingTapped)
         forControlEvents:UIControlEventTouchUpInside];
    [keepButton.heightAnchor constraintEqualToConstant:52].active = YES;

    UIButton *discardButton = EZMVGoldButton(NSLocalizedString(
        @"EZMusicVideo.DiscardEdits", nil), NO);
    [discardButton setTitleColor:
        [UIColor colorWithRed:1 green:0.45 blue:0.4 alpha:1]
        forState:UIControlStateNormal];
    [discardButton addTarget:self action:@selector(discardEditsTapped)
            forControlEvents:UIControlEventTouchUpInside];
    [discardButton.heightAnchor constraintEqualToConstant:52].active = YES;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        titleLabel, messageLabel, keepButton, discardButton]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:stack];

    [self.view addSubview:overlay];
    [NSLayoutConstraint activateConstraints:@[
        [overlay.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [overlay.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [overlay.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [overlay.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [card.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:
            overlay.leadingAnchor constant:24],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:
            overlay.trailingAnchor constant:-24],
        [card.widthAnchor constraintLessThanOrEqualToConstant:420],
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:20],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20],
    ]];
}

- (void)keepEditingTapped {
    [_discardOverlay removeFromSuperview];
    _discardOverlay = nil;
}

- (void)discardEditsTapped {
    [_discardOverlay removeFromSuperview];
    _discardOverlay = nil;
    _dirty = NO;
    [self updateModalInPresentation];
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
        [[EZMusicVideoLogViewController alloc]
            initWithTitle:_cardTitle
                videoPath:_videoPath ?: @""
                 inputLog:_inputLog
          rerenderHandler:self.musicVideoRerenderHandler
          generateHandler:self.musicVideoGenerateSceneHandler
            audioResolver:self.musicVideoAudioResolver];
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
