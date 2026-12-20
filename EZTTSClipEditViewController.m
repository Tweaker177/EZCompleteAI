//
//  EZTTSClipEditViewController.m
//  EZTTSLibrary
//
// Change: starting a preview here stops any clip still playing from the shared
// player (EZMediaPlayerManager), so the two never overlap.

#import "EZTTSClipEditViewController.h"
#import "EZTheme.h"
#import "EZEntitlementManager.h"
#import "EZTTSLibraryManager.h"
#import "EZSoundLibraryManager.h"
#import "EZSoundManifestEntry.h"
#import "EZMediaPlayerManager.h"
#import "TextToSpeechViewController.h"
#import "EZVoicePickerViewController.h"
#import "EZWaveformRangeSelector.h"
#import "WaveformView.h"
#import "helpers.h"
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>

static CGFloat const kEZMinSelectionFractionToShowActions = 0.02;
static const Float64 kEZSceneBackgroundTailSeconds = 3.0;
static NSUInteger const kEZClipUndoMaxSnapshots = 10;

// Accent name kept for the existing call sites; the value is now the
// shared EZTheme gold so the editor matches the rest of the app.
static UIColor *EZEditElectricBlue(void) {
    return [EZTheme goldColor];
}

@interface EZTTSClipEditViewController () <AVAudioPlayerDelegate, UIGestureRecognizerDelegate>

- (void)exportTappedNow;

@property (nonatomic, strong) EZTTSManifestEntry *entry;

/// Non-nil when the editor was opened on a generated sound instead of
/// a TTS clip. The editor then works on a mirror entry (self.entry)
/// for display and persistence, and all archiving goes through
/// EZSoundLibraryManager (see the host-library seam below).
@property (nonatomic, strong, nullable) EZSoundManifestEntry *soundEntry;
/// The audio file being edited, resolved once at init and refreshed
/// after an in-place replace swaps the file underneath the entry.
@property (nonatomic, strong) NSURL *audioURL;
/// Root for scene-asset lookups (TTS clips only; nil for sounds).
@property (nonatomic, strong, nullable) NSURL *libraryRootURL;

@property (nonatomic, strong) UIScrollView *scrollView;
// Transport bar at the very top of the editor: seek back 10s, play/pause,
// seek forward 10s, over the same preview player the speed preview uses.
@property (nonatomic, strong) UIView *transportBar;
@property (nonatomic, strong) UIButton *transportSeekBackButton;
@property (nonatomic, strong) UIButton *transportPlayPauseButton;
@property (nonatomic, strong) UIButton *transportSeekForwardButton;
@property (nonatomic, strong) UILabel *transportTimeLabel;
@property (nonatomic, strong, nullable) NSTimer *transportTimer;
@property (nonatomic, strong) UIView *promptContainer;
@property (nonatomic, strong) UILabel *promptLabel;
@property (nonatomic, strong) UIImageView *promptDisclosureImage;
@property (nonatomic, strong) UIButton *promptCopyButton;
// "Copied" pill shown next to the copy button for a couple of seconds
// after a tap; the button icon swaps to a checkmark for the same span.
@property (nonatomic, strong) UILabel *promptCopiedLabel;
@property (nonatomic, strong, nullable) NSTimer *promptCopiedTimer;
@property (nonatomic) BOOL promptExpanded;

// Waveform + range selection — at the top of the screen, directly under the prompt.
@property (nonatomic, strong) UILabel *waveformSectionLabel;
@property (nonatomic, strong) WaveformView *editWaveformView;
@property (nonatomic, strong) EZWaveformRangeSelector *rangeSelector;
@property (nonatomic, strong) UILabel *selectionTimeLabel;
// Waveform zoom window, in clip fractions (0/1 = whole clip). Pinch zooms
// around the pinch center, a horizontal drag pans when zoomed, double-tap
// resets. Selection fractions are untouched by zoom, so trim/fade times
// are identical at any magnification.
@property (nonatomic, assign) CGFloat zoomWindowStart;
@property (nonatomic, assign) CGFloat zoomWindowLength;
@property (nonatomic, assign) CGFloat pinchStartWindowStart;
@property (nonatomic, assign) CGFloat pinchStartWindowLength;
@property (nonatomic, assign) CGFloat pinchAnchorFraction;
@property (nonatomic, assign) CGFloat panStartWindowStart;
@property (nonatomic, assign) CGFloat dragStartSelectionStart;
@property (nonatomic, assign) CGFloat dragStartSelectionEnd;
// Set by Trim: once the trimmed audio lands, markers reset to the new
// clip's full range instead of pointing into the old timeline.
@property (nonatomic, assign) BOOL resetSelectionAfterEdit;
@property (nonatomic, strong) UIButton *insertSilenceButton;
@property (nonatomic, strong) UIButton *normalizeButton;
@property (nonatomic, strong) UIButton *trimButton;
@property (nonatomic, strong) UIButton *fadeInButton;
@property (nonatomic, strong) UIButton *fadeOutButton;
@property (nonatomic, strong) UIButton *loopButton;
// Loop mode: previews loop the current selection, and the range selector
// draws a bar across the top connecting the handles.
@property (nonatomic, assign) BOOL loopSelectionEnabled;
// Drives the waveform playhead and enforces the selection end while any
// preview plays — playback never sounds outside the start/end markers.
@property (nonatomic, strong, nullable) NSTimer *playbackTimer;
@property (nonatomic, assign) BOOL transportShowingPause;
@property (nonatomic, strong) UIActivityIndicatorView *exportSpinner;

@property (nonatomic, strong) UILabel *backgroundSectionLabel;
@property (nonatomic, strong) UISlider *backgroundLevelSlider;
@property (nonatomic, strong) UILabel *backgroundLevelLabel;

// Speed
@property (nonatomic, strong) UILabel *speedSectionLabel;
@property (nonatomic, strong) UIBarButtonItem *undoButtonItem;
@property (nonatomic, strong) UISlider *speedSlider;
@property (nonatomic, strong) UILabel *speedValueLabel;
@property (nonatomic, strong) UIButton *speedApplyButton;

// Change voice
@property (nonatomic, strong) UILabel *voiceSectionLabel;
@property (nonatomic, strong) UIButton *voiceButton;
@property (nonatomic, strong) UIButton *regenerateWithVoiceButton;
@property (nonatomic, copy) NSString *selectedVoiceID;
@property (nonatomic, copy, nullable) NSString *selectedVoiceName;

@property (nonatomic, strong, nullable) AVAudioPlayer *previewPlayer;
// Set by the reverb/echo buttons: once the render lands, play the
// selection back so the effect is audible right away in the editor.
@property (nonatomic, assign) BOOL auditionAfterEdit;

// Effects — apply inside the green/red markers when a partial selection is
// set (echo a single word), or to the whole clip when the markers span it.
// In place like every other edit in this editor (the pre-edit audio is kept
// on the undo stack, so any of them can be walked back).
@property (nonatomic, strong) UILabel *effectsSectionLabel;
@property (nonatomic, strong) UILabel *pitchValueLabel;
@property (nonatomic, strong) UISlider *pitchSlider;
@property (nonatomic, strong) UIButton *applyPitchButton;
@property (nonatomic, strong) UIButton *reverbButton;
@property (nonatomic, strong) UIButton *echoButton;
@property (nonatomic, strong) UIButton *eqButton;

// Noise removal: profile captured from a selection, spectral subtraction
// applied to the selection (or whole clip), previewed before applying.
@property (nonatomic, strong) UILabel *noiseSectionLabel;
@property (nonatomic, strong) UILabel *noiseStatusLabel;
@property (nonatomic, strong) UIButton *captureNoiseButton;
@property (nonatomic, strong) UIButton *removeNoiseButton;
@property (nonatomic, strong) UISlider *noiseStrengthSlider;
@property (nonatomic, strong) UILabel *noiseStrengthLabel;
@property (nonatomic, strong) UIView *noisePreviewRow;
@property (nonatomic, strong) UIButton *noiseBeforeButton;
@property (nonatomic, strong) UIButton *noiseAfterButton;
@property (nonatomic, strong) UIButton *noiseApplyButton;
@property (nonatomic, strong) UIButton *noiseCancelButton;
@property (nonatomic, strong, nullable) NSData *noiseProfileData; // float magnitudes, FFT/2+1
@property (nonatomic, strong, nullable) NSData *pendingNoiseData;
@property (nonatomic, strong, nullable) NSURL *pendingNoiseURL;
@property (nonatomic, strong, nullable) NSURL *pendingNoiseSourceURL;
@property (nonatomic, assign) NSUInteger clipEditGeneration;   // bumps on every successful in-place edit
@property (nonatomic, assign) NSUInteger pendingNoiseGeneration;

@end

@implementation EZTTSClipEditViewController

- (instancetype)initWithEntry:(EZTTSManifestEntry *)entry {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _entry = entry;
        _selectedVoiceID = entry.voiceID ?: @"";
        _selectedVoiceName = entry.voiceName;
        _audioURL = [[EZTTSLibraryManager sharedManager] absoluteURLForEntry:entry];
        _libraryRootURL = [[EZTTSLibraryManager sharedManager] libraryRootURL];
    }
    return self;
}

- (instancetype)initWithSoundEntry:(EZSoundManifestEntry *)entry {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _soundEntry = entry;
        _entry = [self mirrorEntryForSoundEntry:entry];
        _selectedVoiceID = @"";
        _selectedVoiceName = nil;
        _audioURL = [[EZSoundLibraryManager sharedManager] absoluteURLForEntry:entry];
        _libraryRootURL = nil;
    }
    return self;
}

#pragma mark - Host library seam (TTS library or Sounds library)

/// The editor edits one audio file; which library archives the results
/// depends on how it was opened. For a sound, the editor displays and
/// tracks a detached EZTTSManifestEntry mirror of the sound entry —
/// every field the editing tools read exists on both entry types —
/// while the real persistence lands in the Sounds library.

- (EZTTSManifestEntry *)mirrorEntryForSoundEntry:(EZSoundManifestEntry *)sound {
    // EZTTSManifestEntry marks -init NS_UNAVAILABLE; the mirror is
    // built through the designated initializer in one shot (sounds
    // have no voice name/ID, so those two stay nil).
    return [[EZTTSManifestEntry alloc] initWithUUID:sound.uuid
                                             created:sound.created
                                            provider:sound.provider
                                           voiceName:nil
                                             voiceID:nil
                                               model:sound.model
                                              prompt:sound.prompt
                                             preview:sound.preview
                                            filename:sound.filename
                                        relativePath:sound.relativePath
                                            duration:sound.duration
                                          sampleRate:sound.sampleRate
                                            fileSize:sound.fileSize
                                            favorite:sound.isFavorite
                                                tags:sound.tags
                                            metadata:sound.metadata];
}



/// Replaces the audio underneath the SAME entry — the save convention for
/// every edit in this editor. The entry keeps its position, title, favorite
/// flag, and metadata; self.audioURL is refreshed to the replacement file
/// either way. Unless the caller is Undo itself, the current audio is
/// snapshotted first so the edit can be walked back.
- (void)replaceEditedAudioData:(NSData *)data
                     extension:(NSString *)extension
                    completion:(void (^)(EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion {
    [self replaceEditedAudioData:data extension:extension snapshotForUndo:YES completion:completion];
}
- (void)replaceEditedAudioData:(NSData *)data
                     extension:(NSString *)extension
               snapshotForUndo:(BOOL)snapshotForUndo
                    completion:(void (^)(EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion {
    if (snapshotForUndo) [self snapshotCurrentAudioForUndo];
    if (self.soundEntry) {
        [[EZSoundLibraryManager sharedManager] replaceAudioForSoundUUID:self.soundEntry.uuid
                                                                 withData:data
                                                                extension:extension
                                                               completion:^(EZSoundManifestEntry *updated, NSError *error) {
            if (updated) {
                self.clipEditGeneration++;
                self.soundEntry = updated;
                self.audioURL = [[EZSoundLibraryManager sharedManager] absoluteURLForEntry:updated];
            }
            completion(updated ? [self mirrorEntryForSoundEntry:updated] : nil, error);
        }];
        return;
    }
    [[EZTTSLibraryManager sharedManager] replaceAudioForClipUUID:self.entry.uuid
                                                          withData:data
                                                         extension:extension
                                                        completion:^(EZTTSManifestEntry *updated, NSError *error) {
        if (updated) {
            self.clipEditGeneration++;
            self.audioURL = [[EZTTSLibraryManager sharedManager] absoluteURLForEntry:updated];
        }
        completion(updated, error);
    }];
}

#pragma mark - Undo (in-place edits)

/// On-disk undo history for this clip: the audio as it was before each
/// in-place edit, oldest first, kept in a subfolder of the host library's
/// root (both libraries index by manifest, so the extra folder is invisible
/// to them). Survives leaving the editor; capped at kEZClipUndoMaxSnapshots.
- (NSURL *)undoDirectoryURLCreating:(BOOL)create {
    NSURL *root = self.soundEntry ? [EZSoundLibraryManager sharedManager].libraryRootURL
                                  : self.libraryRootURL;
    if (!root || self.entry.uuid.length == 0) return nil;
    NSURL *dir = [[root URLByAppendingPathComponent:@"EZClipUndo" isDirectory:YES]
        URLByAppendingPathComponent:self.entry.uuid isDirectory:YES];
    if (create) {
        [[NSFileManager defaultManager] createDirectoryAtURL:dir
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:nil];
    } else if (![[NSFileManager defaultManager] fileExistsAtPath:dir.path]) {
        return nil;
    }
    return dir;
}
- (NSArray<NSURL *> *)undoSnapshotURLs {
    NSURL *dir = [self undoDirectoryURLCreating:NO];
    if (!dir) return @[];
    NSArray<NSURL *> *files = [[NSFileManager defaultManager]
        contentsOfDirectoryAtURL:dir
      includingPropertiesForKeys:@[NSURLContentModificationDateKey]
                         options:0
                           error:nil];
    NSMutableArray<NSURL *> *snapshots = [NSMutableArray array];
    for (NSURL *file in files) {
        if ([file.lastPathComponent hasPrefix:@"undo-"]) [snapshots addObject:file];
    }
    [snapshots sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        NSDate *da = nil, *db = nil;
        [a getResourceValue:&da forKey:NSURLContentModificationDateKey error:nil];
        [b getResourceValue:&db forKey:NSURLContentModificationDateKey error:nil];
        return [(da ?: [NSDate distantPast]) compare:(db ?: [NSDate distantPast])];
    }];
    return snapshots;
}
- (void)snapshotCurrentAudioForUndo {
    NSURL *dir = [self undoDirectoryURLCreating:YES];
    NSData *data = self.audioURL ? [NSData dataWithContentsOfURL:self.audioURL] : nil;
    if (!dir || !data) {
        EZLogf(EZLogLevelWarning, @"TTSLibrary", @"Undo snapshot skipped: current audio unreadable.");
        return;
    }
    NSString *ext = self.audioURL.pathExtension.length > 0 ? self.audioURL.pathExtension : @"m4a";
    NSString *name = [NSString stringWithFormat:@"undo-%lld.%@",
                      (long long)([NSDate date].timeIntervalSince1970 * 1000.0), ext];
    if (![data writeToURL:[dir URLByAppendingPathComponent:name] atomically:YES]) {
        EZLogf(EZLogLevelWarning, @"TTSLibrary", @"Undo snapshot failed to write.");
        return;
    }
    NSArray<NSURL *> *snapshots = [self undoSnapshotURLs];
    while (snapshots.count > kEZClipUndoMaxSnapshots) {
        [[NSFileManager defaultManager] removeItemAtURL:snapshots.firstObject error:nil];
        snapshots = [snapshots subarrayWithRange:NSMakeRange(1, snapshots.count - 1)];
    }
}
- (void)refreshUndoButton {
    self.undoButtonItem.enabled = [self undoSnapshotURLs].count > 0;
}
- (void)handleUndoTapped {
    NSArray<NSURL *> *snapshots = [self undoSnapshotURLs];
    NSURL *latest = snapshots.lastObject;
    if (!latest) { [self refreshUndoButton]; return; }
    NSData *data = [NSData dataWithContentsOfURL:latest];
    if (!data) {
        [[NSFileManager defaultManager] removeItemAtURL:latest error:nil];
        [self refreshUndoButton];
        return;
    }
    [self.previewPlayer stop];
    self.previewPlayer = nil;
    [self stopPlaybackTimer];
    [self updatePlayhead];
    [self beginEffectUI];
    self.speedSlider.enabled = NO;
    self.backgroundLevelSlider.enabled = NO;
    NSString *ext = latest.pathExtension.length > 0 ? latest.pathExtension : @"m4a";
    [self replaceEditedAudioData:data extension:ext snapshotForUndo:NO
                      completion:^(EZTTSManifestEntry * _Nullable entry, NSError * _Nullable error) {
        if (!error) [[NSFileManager defaultManager] removeItemAtURL:latest error:nil];
        self.speedSlider.enabled = YES;
        self.backgroundLevelSlider.enabled = YES;
        [self endExportUIWithEntry:entry error:error];
    }];
}

/// Persists the legacy playback-rate metadata ("playbackRate"). The editor
/// now bakes speed into the audio itself (see handleSpeedApplyTapped)
/// and keeps this cleared to 1.0 so list playback never applies a rate
/// twice; the managers still honor it for clips saved before the bake.
- (void)persistPlaybackRate:(float)rate {
    if (self.soundEntry) {
        [[EZSoundLibraryManager sharedManager] setPlaybackRate:rate
                                                  forSoundUUID:self.soundEntry.uuid
                                                    completion:^(EZSoundManifestEntry *entry, NSError *error) {
            if (error) {
                EZLogf(EZLogLevelWarning, @"SoundLibrary", @"Failed to persist playback rate: %@", error.localizedDescription);
                return;
            }
            EZLogf(EZLogLevelInfo, @"SoundLibrary", @"Saved playback rate %.2fx for sound %@", rate, entry.uuid);
        }];
        return;
    }
    [[EZTTSLibraryManager sharedManager] setPlaybackRate:rate
                                              forClipUUID:self.entry.uuid
                                               completion:^(EZTTSManifestEntry * _Nullable entry, NSError * _Nullable error) {
        if (error) {
            EZLogf(EZLogLevelWarning, @"TTSLibrary", @"Failed to persist playback rate: %@", error.localizedDescription);
            return;
        }
        EZLogf(EZLogLevelInfo, @"TTSLibrary", @"Saved playback rate %.2fx for clip %@", rate, entry.uuid);
    }];
}

#pragma mark - Lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"EZTTSEdit.EditClip", nil);
    self.view.backgroundColor = [EZTheme chatBackgroundColor];
    self.view.tintColor = EZEditElectricBlue();

    self.scrollView = [[UIScrollView alloc] init];
    [self.view addSubview:self.scrollView];

    [self setupTransportBar];

    self.promptContainer = [[UIView alloc] init];
    self.promptContainer.backgroundColor = [EZTheme cardColor];
    self.promptContainer.layer.cornerRadius = 12;
    self.promptContainer.layer.borderWidth = 1.0;
    self.promptContainer.layer.borderColor = [EZEditElectricBlue() colorWithAlphaComponent:0.35].CGColor;
    self.promptContainer.userInteractionEnabled = YES;
    UITapGestureRecognizer *promptTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handlePromptTapped:)];
    promptTap.delegate = self;
    [self.promptContainer addGestureRecognizer:promptTap];
    [self.scrollView addSubview:self.promptContainer];

    self.promptLabel = [self sectionBodyLabel];
    // The prompt box always shows the prompt. A rename only sets the
    // display title (metadata[@"title"]) — showing it here made a
    // rename look like it deleted the prompt. Title/preview are only
    // a fallback for entries with no prompt (e.g. imported audio).
    NSString *displayTitle = self.entry.metadata[@"title"];
    if (self.entry.prompt.length > 0) {
        self.promptLabel.text = self.entry.prompt;
    } else if ([displayTitle isKindOfClass:[NSString class]] && displayTitle.length > 0) {
        self.promptLabel.text = displayTitle;
    } else {
        self.promptLabel.text = self.entry.preview ?: @"";
    }
    self.promptLabel.numberOfLines = 3;
    self.promptLabel.lineBreakMode = NSLineBreakByClipping;
    [self.promptContainer addSubview:self.promptLabel];
    self.promptDisclosureImage = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.down"]];
    self.promptDisclosureImage.tintColor = [EZTheme secondaryTextColor];
    self.promptDisclosureImage.contentMode = UIViewContentModeCenter;
    [self.promptContainer addSubview:self.promptDisclosureImage];
    // Copy lives inside the prompt container, next to the text it copies;
    // the top-right bar button is Export.
    self.promptCopyButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.promptCopyButton setImage:[UIImage systemImageNamed:@"doc.on.doc" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
    self.promptCopyButton.tintColor = EZEditElectricBlue();
    self.promptCopyButton.accessibilityLabel = NSLocalizedString(@"EZTTSEdit.CopyPrompt", nil);
    [self.promptCopyButton addTarget:self action:@selector(copyPromptTapped:) forControlEvents:UIControlEventTouchUpInside];
    [self.promptContainer addSubview:self.promptCopyButton];
    // Hidden until a copy lands; styled in the editor's gold-on-navy
    // language, never a system alert.
    self.promptCopiedLabel = [[UILabel alloc] init];
    self.promptCopiedLabel.text = NSLocalizedString(@"EZTTSEdit.PromptCopied", nil);
    self.promptCopiedLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    self.promptCopiedLabel.textColor = EZEditElectricBlue();
    self.promptCopiedLabel.textAlignment = NSTextAlignmentCenter;
    self.promptCopiedLabel.backgroundColor = [EZEditElectricBlue() colorWithAlphaComponent:0.16];
    self.promptCopiedLabel.layer.cornerRadius = 12;
    self.promptCopiedLabel.layer.masksToBounds = YES;
    self.promptCopiedLabel.alpha = 0;
    self.promptCopiedLabel.hidden = YES;
    self.promptCopiedLabel.userInteractionEnabled = NO;
    [self.promptContainer addSubview:self.promptCopiedLabel];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                                                               style:UIBarButtonItemStylePlain
                                                                              target:self
                                                                              action:@selector(exportTapped:)];
    self.navigationItem.rightBarButtonItem.accessibilityLabel = NSLocalizedString(@"EZTTSEdit.ExportClip", nil);
    self.navigationItem.rightBarButtonItem.tintColor = EZEditElectricBlue();
    self.navigationItem.standardAppearance = [EZTheme navigationBarAppearance];
    self.navigationItem.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    self.navigationController.navigationBar.tintColor = [EZTheme goldColor];
    self.navigationItem.leftItemsSupplementBackButton = YES;
    self.undoButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"arrow.uturn.backward"]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(handleUndoTapped)];
    self.undoButtonItem.accessibilityLabel = NSLocalizedString(@"EZTTSEdit.UndoLastEdit", nil);
    self.navigationItem.leftBarButtonItem = self.undoButtonItem;
    [self refreshUndoButton];

    // Waveform sits directly under the prompt text now — it's the most important thing
    // on this screen, so it gets first billing.
    [self setupWaveformSection];
    if ([self hasEditableBackgroundAudio]) [self setupBackgroundAudioSection];
    [self setupSpeedSection];
    if (!self.soundEntry) [self setupVoiceSection];
    [self setupEffectsSection];

    [self loadWaveform];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Left-edge scrubbing on the waveform must not trigger the
    // navigation controller's interactive pop and leave the editor.
    // The back button still pops; the gesture is restored on disappear
    // so the rest of the stack keeps its edge swipe.
    self.navigationController.interactivePopGestureRecognizer.enabled = NO;
    [self startTransportTimer];
    [self refreshTransportBar];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // A render finishing after the editor is gone must not start
    // playback, and the flag must not fire on a later unrelated edit.
    self.auditionAfterEdit = NO;
    self.navigationController.interactivePopGestureRecognizer.enabled = YES;
    [self stopTransportTimer];
    [self.previewPlayer stop];
    self.previewPlayer = nil;
    [self stopPlaybackTimer];
    [self updatePlayhead];
}

- (UILabel *)sectionHeaderLabel {
    UILabel *label = [[UILabel alloc] init];
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.5;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textColor = [EZEditElectricBlue() colorWithAlphaComponent:0.90];
    return label;
}

- (UILabel *)sectionBodyLabel {
    UILabel *label = [[UILabel alloc] init];
    label.font = [UIFont systemFontOfSize:15];
    label.numberOfLines = 3;
    return label;
}

- (void)handlePromptTapped:(UITapGestureRecognizer *)gesture {
    self.promptExpanded = !self.promptExpanded;
    self.promptLabel.numberOfLines = self.promptExpanded ? 0 : 3;
    self.promptDisclosureImage.image = [UIImage systemImageNamed:self.promptExpanded ? @"chevron.up" : @"chevron.down"];
    [UIView animateWithDuration:0.2 animations:^{ [self.view setNeedsLayout]; [self.view layoutIfNeeded]; }];
}

- (void)copyPromptTapped:(id)sender {
    UIPasteboard.generalPasteboard.string = self.entry.prompt ?: @"";
    UINotificationFeedbackGenerator *feedback = [[UINotificationFeedbackGenerator alloc] init];
    [feedback notificationOccurred:UINotificationFeedbackTypeSuccess];

    // Visible confirmation: the icon becomes a checkmark and the
    // "Copied" pill slides in beside it, then both revert after two
    // seconds. A re-tap restarts the span instead of stacking timers.
    [self.promptCopiedTimer invalidate];
    [self.promptCopyButton.layer removeAllAnimations];
    [self.promptCopiedLabel.layer removeAllAnimations];
    [self.promptCopyButton setImage:[UIImage systemImageNamed:@"checkmark" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
    self.promptCopyButton.accessibilityLabel = NSLocalizedString(@"EZTTSEdit.PromptCopied", nil);
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,
                                    NSLocalizedString(@"EZTTSEdit.PromptCopied", nil));
    self.promptCopiedLabel.hidden = NO;
    self.promptCopiedLabel.alpha = 0;
    self.promptCopiedLabel.transform = CGAffineTransformMakeTranslation(6, 0);
    self.promptCopyButton.transform = CGAffineTransformMakeScale(0.7, 0.7);
    [UIView animateWithDuration:0.35
                          delay:0
         usingSpringWithDamping:0.6
          initialSpringVelocity:0.8
                        options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.promptCopyButton.transform = CGAffineTransformIdentity;
        self.promptCopiedLabel.alpha = 1;
        self.promptCopiedLabel.transform = CGAffineTransformIdentity;
    } completion:nil];
    __weak typeof(self) weakSelf = self;
    self.promptCopiedTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                             repeats:NO
                                                               block:^(NSTimer *timer) {
        [weakSelf hidePromptCopiedFeedback];
    }];
}

- (void)hidePromptCopiedFeedback {
    self.promptCopiedTimer = nil;
    [self.promptCopyButton setImage:[UIImage systemImageNamed:@"doc.on.doc" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
    self.promptCopyButton.accessibilityLabel = NSLocalizedString(@"EZTTSEdit.CopyPrompt", nil);
    [UIView animateWithDuration:0.25 animations:^{
        self.promptCopiedLabel.alpha = 0;
    } completion:^(BOOL finished) {
        // A re-tap during the fade removed this animation and showed
        // the pill again; only hide it if the fade actually finished.
        if (finished) self.promptCopiedLabel.hidden = YES;
    }];
}

// The copy button sits inside the prompt container: its taps copy and
// must not also toggle the container's tap-to-expand.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    return ![touch.view isDescendantOfView:self.promptCopyButton];
}

/// Export = the share sheet with the clip's export file, the same
/// hand-off the library's Share action uses (friendly filename, out of
/// the library folder). Works for TTS clips and generated sounds.
/// Exporting from the editor is a paid feature: any purchase unlocks it.
/// Editing and preview stay free.
- (void)exportTapped:(id)sender {
    __weak typeof(self) weakSelf = self;
    [[EZEntitlementManager shared]
        requirePurchaseGate:EZPurchaseGateRequirementEverPurchased
                  presenter:self
                      title:NSLocalizedString(@"EZPurchaseGate.Title", nil)
                    message:NSLocalizedString(@"EZPurchaseGate.SoundExportMessage", nil)
               primaryTitle:nil
                featureName:NSLocalizedString(@"EZAudioEditor.Title", nil)
                    proceed:^{
        [weakSelf exportTappedNow];
    }];
}

- (void)exportTappedNow {
    NSURL *exportURL = self.soundEntry
        ? [[EZSoundLibraryManager sharedManager] exportURLForSoundWithUUID:self.soundEntry.uuid]
        : [[EZTTSLibraryManager sharedManager] exportURLForClipWithUUID:self.entry.uuid];
    if (!exportURL) {
        [self presentErrorAlert:[self errorWithCode:-43 message:NSLocalizedString(@"EZTTSEdit.ThatClipSAudioFileCould", nil)] title:NSLocalizedString(@"EZTTSEdit.CouldnTExportClip", nil)];
        return;
    }
    UIActivityViewController *activityVC = [[UIActivityViewController alloc] initWithActivityItems:@[exportURL]
                                                                             applicationActivities:nil];
    // Required on iPad — presented as a popover there, anchored to the bar button.
    if (activityVC.popoverPresentationController) {
        activityVC.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItem;
    }
    [self presentViewController:activityVC animated:YES completion:nil];
}

#pragma mark - Waveform + range selection section

- (void)setupWaveformSection {
    self.waveformSectionLabel = [self sectionHeaderLabel];
    self.waveformSectionLabel.text = NSLocalizedString(@"EZTTSEdit.WaveformDragToSelectARange", nil);
    [self.scrollView addSubview:self.waveformSectionLabel];

    self.editWaveformView = [[WaveformView alloc] init];
    self.editWaveformView.symmetric = YES;
    self.editWaveformView.lineWidth = 1.5;
    self.editWaveformView.waveColor = [[EZTheme goldColor] colorWithAlphaComponent:0.55];
    self.editWaveformView.progressColor = EZEditElectricBlue();
    self.editWaveformView.userInteractionEnabled = NO; // purely visual — the range selector overlaid on top handles touches
    [self.scrollView addSubview:self.editWaveformView];

    self.rangeSelector = [[EZWaveformRangeSelector alloc] init];
    self.rangeSelector.loopBarColor = [EZTheme goldColor];
    // Default to the whole clip selected — most of the range-based tools (Trim aside)
    // make sense applied to the entire clip out of the box, and it avoids the confusing
    // "both handles stuck together selecting nothing" starting state.
    self.rangeSelector.startFraction = 0.0;
    self.rangeSelector.endFraction = 1.0;
    [self.rangeSelector addTarget:self action:@selector(handleRangeChanged:) forControlEvents:UIControlEventValueChanged];
    [self.rangeSelector addTarget:self action:@selector(handleRangeDragBegan:) forControlEvents:UIControlEventEditingDidBegin];
    [self.rangeSelector addTarget:self action:@selector(handleRangeDragEnded:) forControlEvents:UIControlEventEditingDidEnd];
    [self.scrollView addSubview:self.rangeSelector];

    self.zoomWindowStart = 0.0;
    self.zoomWindowLength = 1.0;
    self.dragStartSelectionStart = 0.0;
    self.dragStartSelectionEnd = 1.0;
    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(handleWaveformPinch:)];
    pinch.delegate = self;
    [self.rangeSelector addGestureRecognizer:pinch];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleWaveformPan:)];
    pan.delegate = self;
    pan.maximumNumberOfTouches = 1;
    [self.rangeSelector addGestureRecognizer:pan];
    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleWaveformDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    doubleTap.delegate = self;
    [self.rangeSelector addGestureRecognizer:doubleTap];

    self.selectionTimeLabel = [[UILabel alloc] init];
    self.selectionTimeLabel.adjustsFontSizeToFitWidth = YES;
    self.selectionTimeLabel.minimumScaleFactor = 0.5;
    self.selectionTimeLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    self.selectionTimeLabel.textColor = [EZTheme secondaryTextColor];
    self.selectionTimeLabel.textAlignment = NSTextAlignmentCenter;
    [self.scrollView addSubview:self.selectionTimeLabel];

    self.insertSilenceButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Silence", nil) systemImage:@"speaker.slash.fill" color:[UIColor systemOrangeColor]];
    [self.insertSilenceButton addTarget:self action:@selector(handleInsertSilenceTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.insertSilenceButton];

    self.normalizeButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Normalize", nil) systemImage:@"waveform.path.ecg" color:[UIColor systemTealColor]];
    [self.normalizeButton addTarget:self action:@selector(handleNormalizeTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.normalizeButton];

    self.trimButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Trim", nil) systemImage:@"scissors" color:[UIColor systemPinkColor]];
    [self.trimButton addTarget:self action:@selector(handleTrimTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.trimButton];

    self.fadeInButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.FadeIn", nil) systemImage:@"speaker.wave.1.fill" color:[UIColor systemGreenColor]];
    [self.fadeInButton addTarget:self action:@selector(handleFadeInTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.fadeInButton];

    self.fadeOutButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.FadeOut", nil) systemImage:@"speaker.wave.3.fill" color:[UIColor systemIndigoColor]];
    [self.fadeOutButton addTarget:self action:@selector(handleFadeOutTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.fadeOutButton];

    // Loop is a mode, not a one-shot action, so it stays visible even when
    // the selection is too small for the edit actions to show.
    self.loopButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Loop", nil) systemImage:@"repeat" color:EZEditElectricBlue()];
    self.loopButton.hidden = NO;
    self.loopButton.accessibilityValue = NSLocalizedString(@"EZTTSEdit.Off", nil);
    [self.loopButton addTarget:self action:@selector(handleLoopTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.loopButton];

    self.exportSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.exportSpinner.hidesWhenStopped = YES;
    [self.scrollView addSubview:self.exportSpinner];

    [self updateSelectionTimeLabel];
    [self updateActionRowVisibility];
    [self updatePlayhead];
}

- (void)applyZoomWindow {
    [self.editWaveformView setVisibleWindowStart:self.zoomWindowStart length:self.zoomWindowLength];
    [self.rangeSelector setVisibleWindowStart:self.zoomWindowStart length:self.zoomWindowLength];
}

- (CGFloat)minimumZoomWindowLength {
    // Closeup floor: half a second of audio across the waveform, so
    // individual transients are visible without zooming into noise.
    NSTimeInterval duration = self.entry.duration;
    if (duration <= 0) return 0.01;
    return MAX(0.002, MIN(1.0, 0.5 / duration));
}

- (void)handleWaveformPinch:(UIPinchGestureRecognizer *)recognizer {
    CGFloat width = self.rangeSelector.bounds.size.width;
    if (width <= 0) return;
    CGFloat centerX = [recognizer locationInView:self.rangeSelector].x;
    if (recognizer.state == UIGestureRecognizerStateBegan) {
        self.pinchStartWindowStart = self.zoomWindowStart;
        self.pinchStartWindowLength = self.zoomWindowLength;
        self.pinchAnchorFraction = self.zoomWindowStart + centerX / width * self.zoomWindowLength;
        self.scrollView.scrollEnabled = NO;
        // A tracking cancellation may already have started scrub
        // preview; a pinch is not a selection, so pause it in place —
        // the playhead stays where it stopped for fine tuning.
        [self pausePreview];
        // The first finger may have grabbed a handle before the pinch
        // recognized; put the selection back where it was.
        self.rangeSelector.startFraction = self.dragStartSelectionStart;
        self.rangeSelector.endFraction = self.dragStartSelectionEnd;
        [self updateSelectionTimeLabel];
    } else if (recognizer.state == UIGestureRecognizerStateChanged) {
        CGFloat length = self.pinchStartWindowLength / MAX(0.05, recognizer.scale);
        length = MAX([self minimumZoomWindowLength], MIN(1.0, length));
        CGFloat start = self.pinchAnchorFraction - centerX / width * length;
        self.zoomWindowLength = length;
        self.zoomWindowStart = MAX(0.0, MIN(start, 1.0 - length));
        [self applyZoomWindow];
    } else if (recognizer.state == UIGestureRecognizerStateEnded ||
               recognizer.state == UIGestureRecognizerStateCancelled ||
               recognizer.state == UIGestureRecognizerStateFailed) {
        self.scrollView.scrollEnabled = YES;
    }
}

- (void)handleWaveformPan:(UIPanGestureRecognizer *)recognizer {
    CGFloat width = self.rangeSelector.bounds.size.width;
    if (width <= 0 || self.zoomWindowLength >= 0.999) return;
    if (recognizer.state == UIGestureRecognizerStateBegan) {
        self.panStartWindowStart = self.zoomWindowStart;
        self.scrollView.scrollEnabled = NO;
    } else if (recognizer.state == UIGestureRecognizerStateChanged) {
        CGFloat delta = -[recognizer translationInView:self.rangeSelector].x / width * self.zoomWindowLength;
        self.zoomWindowStart = MAX(0.0, MIN(self.panStartWindowStart + delta, 1.0 - self.zoomWindowLength));
        [self applyZoomWindow];
    } else if (recognizer.state == UIGestureRecognizerStateEnded ||
               recognizer.state == UIGestureRecognizerStateCancelled ||
               recognizer.state == UIGestureRecognizerStateFailed) {
        self.scrollView.scrollEnabled = YES;
    }
}

- (void)handleWaveformDoubleTap:(UITapGestureRecognizer *)recognizer {
    self.zoomWindowStart = 0.0;
    self.zoomWindowLength = 1.0;
    [self applyZoomWindow];
}

/// The waveform pan only claims horizontal drags while zoomed and away
/// from the handles; vertical drags keep scrolling the page, and a drag
/// starting on a handle keeps moving that handle.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (![gestureRecognizer isKindOfClass:[UIPanGestureRecognizer class]]) return YES;
    if (self.zoomWindowLength >= 0.999) return NO;
    UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)gestureRecognizer;
    CGPoint velocity = [pan velocityInView:self.rangeSelector];
    if (fabs(velocity.x) < fabs(velocity.y)) return NO;
    CGFloat width = self.rangeSelector.bounds.size.width;
    if (width <= 0) return NO;
    CGFloat touchX = [pan locationInView:self.rangeSelector].x;
    CGFloat startX = (self.rangeSelector.startFraction - self.zoomWindowStart) / self.zoomWindowLength * width;
    CGFloat endX = (self.rangeSelector.endFraction - self.zoomWindowStart) / self.zoomWindowLength * width;
    return MIN(fabs(touchX - startX), fabs(touchX - endX)) > 30.0;
}

- (void)loadWaveform {
    // A (possibly) new file underneath: back to the whole-clip view.
    self.zoomWindowStart = 0.0;
    self.zoomWindowLength = 1.0;
    [self applyZoomWindow];
    [self updatePlayhead];
    NSURL *audioURL = self.audioURL;
    [self.editWaveformView loadAudioFileAtURL:audioURL completion:^(BOOL success, NSError * _Nullable error) {
        if (!success) {
            EZLogf(EZLogLevelWarning, @"TTSLibrary", @"Edit-view waveform render failed: %@", error.localizedDescription);
        }
    }];
}

- (void)handleRangeChanged:(EZWaveformRangeSelector *)selector {
    if (!self.previewPlayer.isPlaying) {
        // Keep the playhead where playback stopped while it still sits
        // inside the selection (fine-tuning a marker against that spot);
        // otherwise park it on the start marker.
        AVAudioPlayer *player = self.previewPlayer;
        BOOL inside = player && player.duration > 0 &&
            player.currentTime >= [self selectionStartTimeForPlayer:player] &&
            player.currentTime <= [self selectionEndTimeForPlayer:player];
        if (inside) {
            [self updatePlayhead];
        } else {
            self.editWaveformView.progressStart = selector.startFraction;
            [self.editWaveformView setProgress:selector.startFraction animated:NO];
        }
    }
    [self updateSelectionTimeLabel];
    [self updateActionRowVisibility];
    [self updateEffectsSectionLabel];
}

/// YES when the markers cover less than (essentially) the whole clip, so
/// effects should land only between them.
- (BOOL)hasPartialSelection {
    return self.rangeSelector.startFraction > 0.0005 ||
           self.rangeSelector.endFraction < 0.9995;
}

- (void)updateEffectsSectionLabel {
    if (!self.effectsSectionLabel) return;
    self.effectsSectionLabel.text = NSLocalizedString(
        [self hasPartialSelection] ? @"EZTTSEdit.EffectsAppliedToSelection"
                                   : @"EZTTSEdit.EffectsAppliedToWholeClip", nil);
}

- (void)handleRangeDragBegan:(EZWaveformRangeSelector *)selector {
    self.dragStartSelectionStart = selector.startFraction;
    self.dragStartSelectionEnd = selector.endFraction;
    // Pause whatever's playing immediately so it doesn't keep sounding
    // from the old selection while the user drags to a new one. The
    // player and playhead stay put until the drag ends and the fresh
    // selection previews from its start marker.
    [self pausePreview];
}

- (void)handleRangeDragEnded:(EZWaveformRangeSelector *)selector {
    // dragStartSelection* is the pre-drag snapshot handleRangeDragBegan:
    // took; overwriting it here would defeat the pinch restore when a
    // pinch cancels handle tracking (cancel also lands in this handler).
    [self startScrubPreviewFromFraction:selector.startFraction];
}

- (void)handleLoopTapped {
    self.loopSelectionEnabled = !self.loopSelectionEnabled;
    self.rangeSelector.loopEnabled = self.loopSelectionEnabled;
    UIButtonConfiguration *config = self.loopButton.configuration;
    config.baseBackgroundColor = [EZEditElectricBlue() colorWithAlphaComponent:self.loopSelectionEnabled ? 0.50 : 0.16];
    self.loopButton.configuration = config;
    self.loopButton.accessibilityValue = self.loopSelectionEnabled ? @"On" : NSLocalizedString(@"EZTTSEdit.Off", nil);
}

- (void)startPlaybackTimer {
    [self stopPlaybackTimer];
    self.playbackTimer = [NSTimer scheduledTimerWithTimeInterval:0.03
                                                           target:self
                                                         selector:@selector(playbackTimerFired:)
                                                         userInfo:nil
                                                          repeats:YES];
    // Common modes: default-mode timers stall while the editor scrolls,
    // letting playback run past the end marker.
    [[NSRunLoop mainRunLoop] addTimer:self.playbackTimer forMode:NSRunLoopCommonModes];
}

- (void)stopPlaybackTimer {
    [self.playbackTimer invalidate];
    self.playbackTimer = nil;
}

/// Selection bounds in seconds for a player. Fractions are read live, so
/// the markers always mean the same audio the user sees selected.
- (NSTimeInterval)selectionStartTimeForPlayer:(AVAudioPlayer *)player {
    NSTimeInterval duration = player.duration > 0 ? player.duration : self.entry.duration;
    return duration * self.rangeSelector.startFraction;
}

- (NSTimeInterval)selectionEndTimeForPlayer:(AVAudioPlayer *)player {
    NSTimeInterval duration = player.duration > 0 ? player.duration : self.entry.duration;
    return duration * self.rangeSelector.endFraction;
}

/// Moves the waveform playhead to the player's position (or the start
/// marker when nothing is loaded), with the played-region tint spanning
/// only from the start marker to the playhead.
- (void)updatePlayhead {
    AVAudioPlayer *player = self.previewPlayer;
    CGFloat fraction = self.rangeSelector.startFraction;
    if (player && player.duration > 0) {
        fraction = (CGFloat)(player.currentTime / player.duration);
    }
    self.editWaveformView.progressStart = self.rangeSelector.startFraction;
    [self.editWaveformView setProgress:fraction animated:NO];
}

/// Pauses in place: playhead stays where playback stopped so the user
/// can fine-tune the markers against that exact spot, then resume.
- (void)pausePreview {
    [self.previewPlayer pause];
    [self stopPlaybackTimer];
    [self updatePlayhead];
    [self refreshTransportBar];
}

/// While a preview plays, move the playhead along the waveform and stop
/// (or loop) exactly at the end marker — playback never sounds outside
/// the selection. Self-cleans when the preview is released elsewhere.
- (void)playbackTimerFired:(NSTimer *)timer {
    AVAudioPlayer *player = self.previewPlayer;
    if (!player) { [self stopPlaybackTimer]; return; }
    // Anticipatory threshold: at 2x rate a 30 ms tick spans 60 ms of
    // audio, so stopping at end-0.01 sounds past the marker.
    NSTimeInterval lookahead = 0.03 * MAX(1.0, (double)player.rate) + 0.01;
    if (player.isPlaying && player.currentTime >= [self selectionEndTimeForPlayer:player] - lookahead) {
        if (self.loopSelectionEnabled) {
            player.currentTime = [self selectionStartTimeForPlayer:player];
        } else {
            [player pause];
            player.currentTime = [self selectionEndTimeForPlayer:player];
            [self stopPlaybackTimer];
        }
    }
    [self updatePlayhead];
    [self refreshTransportBar];
}

- (void)updateActionRowVisibility {
    BOOL hasSelection = (self.rangeSelector.endFraction - self.rangeSelector.startFraction) > kEZMinSelectionFractionToShowActions;
    self.insertSilenceButton.hidden = !hasSelection;
    self.normalizeButton.hidden = !hasSelection;
    self.trimButton.hidden = !hasSelection;
    self.fadeInButton.hidden = !hasSelection;
    self.fadeOutButton.hidden = !hasSelection;
}

- (void)updateSelectionTimeLabel {
    NSTimeInterval start = self.entry.duration * self.rangeSelector.startFraction;
    NSTimeInterval end = self.entry.duration * self.rangeSelector.endFraction;
    self.selectionTimeLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZTTSEdit.Selection", nil),
        [self formattedTime:start], [self formattedTime:end], [self formattedTime:end - start]];
}

#pragma mark - Background scene mix

- (NSURL *)sceneAssetURLForMetadataKey:(NSString *)key {
    NSString *relativePath = [self.entry.metadata[key] isKindOfClass:NSString.class] ? self.entry.metadata[key] : nil;
    if (!relativePath.length || [relativePath hasPrefix:@"/"] || [relativePath containsString:@".."]) return nil;
    NSURL *url = [self.libraryRootURL URLByAppendingPathComponent:relativePath];
    return [[NSFileManager defaultManager] fileExistsAtPath:url.path] ? url : nil;
}

- (BOOL)hasEditableBackgroundAudio {
    return [self sceneAssetURLForMetadataKey:@"sceneNarrationPath"] != nil &&
           [self sceneAssetURLForMetadataKey:@"sceneBackgroundPath"] != nil;
}

- (void)setupBackgroundAudioSection {
    self.backgroundSectionLabel = [self sectionHeaderLabel];
    self.backgroundSectionLabel.text = NSLocalizedString(@"EZTTSEdit.BackgroundAudioSavesToThisClip", nil);
    [self.scrollView addSubview:self.backgroundSectionLabel];
    self.backgroundLevelLabel = [[UILabel alloc] init];
    self.backgroundLevelLabel.adjustsFontSizeToFitWidth = YES;
    self.backgroundLevelLabel.minimumScaleFactor = 0.5;
    self.backgroundLevelLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightRegular];
    self.backgroundLevelLabel.textAlignment = NSTextAlignmentRight;
    [self.scrollView addSubview:self.backgroundLevelLabel];
    self.backgroundLevelSlider = [[UISlider alloc] init];
    self.backgroundLevelSlider.minimumValue = 0.0;
    self.backgroundLevelSlider.maximumValue = 1.0;
    self.backgroundLevelSlider.tintColor = EZEditElectricBlue();
    id saved = self.entry.metadata[@"sceneBackgroundLevel"];
    self.backgroundLevelSlider.value = [saved isKindOfClass:NSNumber.class] ? [saved floatValue] : 0.5f;
    [self.backgroundLevelSlider addTarget:self action:@selector(handleBackgroundLevelChanged:) forControlEvents:UIControlEventValueChanged];
    [self.backgroundLevelSlider addTarget:self action:@selector(handleBackgroundLevelReleased:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
    [self.scrollView addSubview:self.backgroundLevelSlider];
    [self updateBackgroundLevelLabel];
}

- (void)updateBackgroundLevelLabel {
    self.backgroundLevelLabel.text = [NSString stringWithFormat:@"%.0f%%", self.backgroundLevelSlider.value * 100.0f];
}

- (void)handleBackgroundLevelChanged:(UISlider *)slider { [self updateBackgroundLevelLabel]; }

- (void)handleBackgroundLevelReleased:(UISlider *)slider {
    NSURL *narrationURL = [self sceneAssetURLForMetadataKey:@"sceneNarrationPath"];
    NSURL *backgroundURL = [self sceneAssetURLForMetadataKey:@"sceneBackgroundPath"];
    if (!narrationURL || !backgroundURL) return;
    slider.enabled = NO;
    [self.exportSpinner startAnimating];
    [self remixNarrationURL:narrationURL backgroundURL:backgroundURL level:slider.value completion:^(NSData *audioData, NSError *error) {
        if (error || !audioData.length) {
            slider.enabled = YES; [self.exportSpinner stopAnimating];
            [self presentErrorAlert:error ?: [self errorWithCode:-40 message:NSLocalizedString(@"EZTTSEdit.CouldNotRenderTheNewBackground", nil)] title:NSLocalizedString(@"EZTTSEdit.CouldnTUpdateBackgroundAudio", nil)];
            return;
        }
        [self replaceEditedAudioData:audioData extension:@"m4a" completion:^(EZTTSManifestEntry *entry, NSError *replaceError) {
            if (replaceError) { slider.enabled = YES; [self.exportSpinner stopAnimating]; [self presentErrorAlert:replaceError title:NSLocalizedString(@"EZTTSEdit.CouldnTUpdateBackgroundAudio", nil)]; return; }
            [[EZTTSLibraryManager sharedManager] setSceneBackgroundLevel:slider.value forClipUUID:self.entry.uuid completion:^(EZTTSManifestEntry *updated, NSError *metadataError) {
                slider.enabled = YES; [self.exportSpinner stopAnimating];
                if (metadataError) { [self presentErrorAlert:metadataError title:NSLocalizedString(@"EZTTSEdit.CouldnTSaveBackgroundLevel", nil)]; return; }
                self.entry = updated; [self.previewPlayer stop]; self.previewPlayer = nil; [self stopPlaybackTimer]; [self loadWaveform]; [self refreshUndoButton]; [self updatePlayhead]; [self refreshTransportBar];
            }];
        }];
    }];
}

- (void)remixNarrationURL:(NSURL *)narrationURL backgroundURL:(NSURL *)backgroundURL level:(float)level completion:(void (^)(NSData * _Nullable, NSError * _Nullable))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        AVURLAsset *narration = [AVURLAsset URLAssetWithURL:narrationURL options:nil];
        AVURLAsset *background = [AVURLAsset URLAssetWithURL:backgroundURL options:nil];
        AVAssetTrack *voiceTrack = [[narration tracksWithMediaType:AVMediaTypeAudio] firstObject];
        AVAssetTrack *backgroundTrack = [[background tracksWithMediaType:AVMediaTypeAudio] firstObject];
        CMTime narrationDuration = narration.duration;
        CMTime tailDuration = CMTimeMakeWithSeconds(kEZSceneBackgroundTailSeconds, 600);
        CMTime mixDuration = CMTimeAdd(narrationDuration, tailDuration);
        if (!voiceTrack || !backgroundTrack || !CMTIME_IS_NUMERIC(narrationDuration) || CMTIME_COMPARE_INLINE(narrationDuration, <=, kCMTimeZero) || CMTIME_COMPARE_INLINE(background.duration, <=, kCMTimeZero)) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, [self errorWithCode:-41 message:NSLocalizedString(@"EZTTSEdit.TheOriginalSceneLayersAreUnavailable", nil)]); }); return;
        }
        AVMutableComposition *composition = [AVMutableComposition composition]; NSError *insertError = nil;
        AVMutableCompositionTrack *voice = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        [voice insertTimeRange:CMTimeRangeMake(kCMTimeZero, narrationDuration) ofTrack:voiceTrack atTime:kCMTimeZero error:&insertError];
        AVMutableCompositionTrack *bed = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        for (CMTime cursor = kCMTimeZero; !insertError && CMTIME_COMPARE_INLINE(cursor, <, mixDuration); ) {
            CMTime part = CMTimeMinimum(background.duration, CMTimeSubtract(mixDuration, cursor));
            [bed insertTimeRange:CMTimeRangeMake(kCMTimeZero, part) ofTrack:backgroundTrack atTime:cursor error:&insertError]; cursor = CMTimeAdd(cursor, part);
        }
        if (insertError) { dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, insertError); }); return; }
        // The level is a crossfade position, not a bed-only gain (the
        // voice used to stay at full volume wherever the slider sat).
        // Constant-power curve: the middle is both layers at equal
        // volume (about 0.71 each), the far left is voice only, the far
        // right is bed only. The bed still fades out over the tail.
        float clampedLevel = MAX(0.0f, MIN(1.0f, level));
        float crossfadeAngle = clampedLevel * (float)M_PI_2;
        float voiceGain = cosf(crossfadeAngle);
        float bedGain = sinf(crossfadeAngle);
        AVMutableAudioMixInputParameters *voiceMix = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:voice];
        [voiceMix setVolume:voiceGain atTime:kCMTimeZero];
        AVMutableAudioMixInputParameters *bedMix = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:bed];
        [bedMix setVolume:bedGain atTime:kCMTimeZero];
        [bedMix setVolumeRampFromStartVolume:bedGain toEndVolume:0.0 timeRange:CMTimeRangeMake(narrationDuration, tailDuration)];
        AVMutableAudioMix *mix = [AVMutableAudioMix audioMix]; mix.inputParameters = @[voiceMix, bedMix];
        NSURL *output = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"scene_remix_%@.m4a", NSUUID.UUID.UUIDString]]];
        AVAssetExportSession *exporter = [[AVAssetExportSession alloc] initWithAsset:composition presetName:AVAssetExportPresetAppleM4A]; exporter.outputURL = output; exporter.outputFileType = AVFileTypeAppleM4A; exporter.audioMix = mix;
        [exporter exportAsynchronouslyWithCompletionHandler:^{
            NSData *data = exporter.status == AVAssetExportSessionStatusCompleted ? [NSData dataWithContentsOfURL:output] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{ completion(data, exporter.error); });
        }];
    });
}

- (NSString *)formattedTime:(NSTimeInterval)seconds {
    NSInteger total = (NSInteger)round(MAX(0, seconds));
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

#pragma mark - Insert Silence (reuses the selection start as the insertion point and its
#pragma mark   width as the silence duration — the same underlying composition-splice logic
#pragma mark   as before, just driven by the range selector instead of a separate duration picker)

- (void)handleInsertSilenceTapped {
    CGFloat fraction = self.rangeSelector.startFraction;
    NSTimeInterval silenceDuration = self.entry.duration * (self.rangeSelector.endFraction - self.rangeSelector.startFraction);
    if (silenceDuration <= 0) return;

    [self beginExportUI];
    [self insertSilenceAtFraction:fraction duration:silenceDuration completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        [self endExportUIWithEntry:newEntry error:error];
    }];
}

/// Splices a true silent gap into a copy of the clip using AVMutableComposition (an
/// empty time range on a composition track plays back as silence — no separately
/// generated silent audio file is needed), then exports and writes the result
/// back over the same clip.
- (void)insertSilenceAtFraction:(CGFloat)fraction
                        duration:(NSTimeInterval)silenceDuration
                      completion:(void (^)(EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion
{
    NSURL *sourceURL = self.audioURL;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:sourceURL options:nil];
    AVAssetTrack *sourceTrack = [[asset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    if (!sourceTrack) {
        completion(nil, [self errorWithCode:-1 message:NSLocalizedString(@"EZTTSEdit.NoAudioTrackFoundInThe", nil)]);
        return;
    }

    CMTime totalDuration = asset.duration;
    int32_t timescale = sourceTrack.naturalTimeScale > 0 ? sourceTrack.naturalTimeScale : 44100;
    CMTime insertTime = CMTimeMakeWithSeconds(CMTimeGetSeconds(totalDuration) * fraction, timescale);
    CMTime silenceTime = CMTimeMakeWithSeconds(silenceDuration, timescale);

    AVMutableComposition *composition = [AVMutableComposition composition];
    AVMutableCompositionTrack *compTrack = [composition addMutableTrackWithMediaType:AVMediaTypeAudio
                                                                       preferredTrackID:kCMPersistentTrackID_Invalid];

    NSError *insertError;
    [compTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, insertTime) ofTrack:sourceTrack atTime:kCMTimeZero error:&insertError];
    if (insertError) { completion(nil, insertError); return; }

    [compTrack insertEmptyTimeRange:CMTimeRangeMake(insertTime, silenceTime)];

    CMTime secondPartDuration = CMTimeSubtract(totalDuration, insertTime);
    CMTime secondPartDestination = CMTimeAdd(insertTime, silenceTime);
    [compTrack insertTimeRange:CMTimeRangeMake(insertTime, secondPartDuration) ofTrack:sourceTrack atTime:secondPartDestination error:&insertError];
    if (insertError) { completion(nil, insertError); return; }

    [self exportComposition:composition completion:completion];
}

#pragma mark - Trim (keeps only the selected range, discards the rest)

- (void)handleTrimTapped {
    CGFloat start = self.rangeSelector.startFraction;
    CGFloat end = self.rangeSelector.endFraction;
    self.resetSelectionAfterEdit = YES;

    [self beginExportUI];
    [self trimToStartFraction:start endFraction:end completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        [self endExportUIWithEntry:newEntry error:error];
    }];
}

- (void)trimToStartFraction:(CGFloat)startFraction
                  endFraction:(CGFloat)endFraction
                   completion:(void (^)(EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion
{
    NSURL *sourceURL = self.audioURL;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:sourceURL options:nil];
    AVAssetTrack *sourceTrack = [[asset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    if (!sourceTrack) {
        completion(nil, [self errorWithCode:-1 message:NSLocalizedString(@"EZTTSEdit.NoAudioTrackFoundInThe", nil)]);
        return;
    }

    CMTime totalDuration = asset.duration;
    int32_t timescale = sourceTrack.naturalTimeScale > 0 ? sourceTrack.naturalTimeScale : 44100;
    CMTime startTime = CMTimeMakeWithSeconds(CMTimeGetSeconds(totalDuration) * startFraction, timescale);
    CMTime endTime = CMTimeMakeWithSeconds(CMTimeGetSeconds(totalDuration) * endFraction, timescale);
    CMTime selectionDuration = CMTimeSubtract(endTime, startTime);

    AVMutableComposition *composition = [AVMutableComposition composition];
    AVMutableCompositionTrack *compTrack = [composition addMutableTrackWithMediaType:AVMediaTypeAudio
                                                                       preferredTrackID:kCMPersistentTrackID_Invalid];
    NSError *insertError;
    [compTrack insertTimeRange:CMTimeRangeMake(startTime, selectionDuration) ofTrack:sourceTrack atTime:kCMTimeZero error:&insertError];
    if (insertError) { completion(nil, insertError); return; }

    [self exportComposition:composition completion:completion];
}

#pragma mark - Normalize (real peak analysis + gain applied only within the selection)

- (void)handleNormalizeTapped {
    // Every edit in this editor applies to this clip in place now (the
    // pre-edit audio is snapshotted for Undo), so there is no save-as-new
    // choice to offer — partial selections work exactly like full ones.
    [self performNormalizeStart:self.rangeSelector.startFraction
                            end:self.rangeSelector.endFraction];
}

- (void)performNormalizeStart:(CGFloat)start end:(CGFloat)end {
    [self beginExportUI];
    [self normalizeStartFraction:start endFraction:end completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        [self endExportUIWithEntry:newEntry error:error];
    }];
}

/// Reads the full clip into a PCM buffer, finds the peak sample magnitude within the
/// selected frame range, scales just those samples so that peak lands near -1 dBFS
/// (0.891 linear), then writes the whole buffer back out. Runs off the main thread since
/// it touches every sample in the file.
- (void)normalizeStartFraction:(CGFloat)startFraction
                     endFraction:(CGFloat)endFraction
                      completion:(void (^)(EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion
{
    NSURL *sourceURL = self.audioURL;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *openError;
        AVAudioFile *audioFile = [[AVAudioFile alloc] initForReading:sourceURL error:&openError];
        if (!audioFile) { [self finishBackgroundWork:completion entry:nil error:openError]; return; }

        AVAudioFormat *format = audioFile.processingFormat;
        AVAudioFrameCount frameCount = (AVAudioFrameCount)audioFile.length;
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frameCount];
        if (!buffer) {
            [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-20 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateAnAudioBuffer", nil)]];
            return;
        }

        NSError *readError;
        if (![audioFile readIntoBuffer:buffer error:&readError]) {
            [self finishBackgroundWork:completion entry:nil error:readError];
            return;
        }
        buffer.frameLength = frameCount;

        AVAudioFrameCount startFrame = (AVAudioFrameCount)round(frameCount * startFraction);
        AVAudioFrameCount endFrame = MIN((AVAudioFrameCount)round(frameCount * endFraction), frameCount);
        if (startFrame >= endFrame || !buffer.floatChannelData) {
            [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-21 message:NSLocalizedString(@"EZTTSEdit.SelectionIsTooSmallToNormalize", nil)]];
            return;
        }

        float peak = 0.0f;
        for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
            float *samples = buffer.floatChannelData[ch];
            for (AVAudioFrameCount i = startFrame; i < endFrame; i++) {
                float v = fabsf(samples[i]);
                if (v > peak) peak = v;
            }
        }

        if (peak < 0.0001f) {
            [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-22 message:NSLocalizedString(@"EZTTSEdit.ThatSectionIsSilentNothingTo", nil)]];
            return;
        }

        float targetPeak = 0.891f; // ~ -1 dBFS headroom
        float gain = MIN(targetPeak / peak, 20.0f); // capped so a near-silent selection doesn't blow out

        for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
            float *samples = buffer.floatChannelData[ch];
            for (AVAudioFrameCount i = startFrame; i < endFrame; i++) {
                float v = samples[i] * gain;
                samples[i] = MAX(-1.0f, MIN(1.0f, v));
            }
        }

        NSString *tempName = [NSString stringWithFormat:@"normalize_%.0f.caf", [[NSDate date] timeIntervalSince1970]];
        NSURL *outputURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tempName]];
        [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];

        NSError *writeSetupError;
        AVAudioFile *outputFile = [[AVAudioFile alloc] initForWriting:outputURL
                                                              settings:format.settings
                                                          commonFormat:format.commonFormat
                                                           interleaved:format.isInterleaved
                                                                 error:&writeSetupError];
        if (!outputFile) { [self finishBackgroundWork:completion entry:nil error:writeSetupError]; return; }

        NSError *writeError;
        if (![outputFile writeFromBuffer:buffer error:&writeError]) {
            [self finishBackgroundWork:completion entry:nil error:writeError];
            return;
        }

        NSData *audioData = [NSData dataWithContentsOfURL:outputURL];
        if (!audioData) {
            [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-23 message:NSLocalizedString(@"EZTTSEdit.CouldnTReadBackTheNormalized", nil)]];
            return;
        }

        [self replaceEditedAudioData:audioData extension:@"caf" completion:completion];
    });
}


#pragma mark - Fade In / Fade Out (volume ramp across the selection)

- (void)handleFadeInTapped {
    [self performFadeIn:YES];
}

- (void)handleFadeOutTapped {
    [self performFadeIn:NO];
}

- (void)performFadeIn:(BOOL)fadeIn {
    [self beginExportUI];
    [self fadeStartFraction:self.rangeSelector.startFraction
                endFraction:self.rangeSelector.endFraction
                     fadeIn:fadeIn
                 completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        [self endExportUIWithEntry:newEntry error:error];
    }];
}

/// Reads the full clip into a PCM buffer and scales the samples inside
/// the selected frame range by a linear ramp: fade in goes from silence
/// at the selection start to full volume at its end, fade out from full
/// volume at the start to silence at the end. Samples outside the
/// selection are untouched. Writes the whole buffer back out the same
/// way Normalize does, so the fade lands in place and Undo walks it back.
- (void)fadeStartFraction:(CGFloat)startFraction
              endFraction:(CGFloat)endFraction
                   fadeIn:(BOOL)fadeIn
               completion:(void (^)(EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion
{
    NSURL *sourceURL = self.audioURL;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *openError;
        AVAudioFile *audioFile = [[AVAudioFile alloc] initForReading:sourceURL error:&openError];
        if (!audioFile) { [self finishBackgroundWork:completion entry:nil error:openError]; return; }

        AVAudioFormat *format = audioFile.processingFormat;
        AVAudioFrameCount frameCount = (AVAudioFrameCount)audioFile.length;
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frameCount];
        if (!buffer) {
            [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateAnAudioBuffer", nil)]];
            return;
        }

        NSError *readError;
        if (![audioFile readIntoBuffer:buffer error:&readError]) {
            [self finishBackgroundWork:completion entry:nil error:readError];
            return;
        }
        buffer.frameLength = frameCount;

        AVAudioFrameCount startFrame = (AVAudioFrameCount)round(frameCount * startFraction);
        AVAudioFrameCount endFrame = MIN((AVAudioFrameCount)round(frameCount * endFraction), frameCount);
        if (startFrame >= endFrame || !buffer.floatChannelData) {
            [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-31 message:NSLocalizedString(@"EZTTSEdit.SelectionIsTooSmallToFade", nil)]];
            return;
        }

        AVAudioFrameCount span = endFrame - startFrame;
        for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
            float *samples = buffer.floatChannelData[ch];
            for (AVAudioFrameCount i = startFrame; i < endFrame; i++) {
                float position = span > 1 ? (float)(i - startFrame) / (float)(span - 1) : 1.0f;
                float gain = fadeIn ? position : 1.0f - position;
                samples[i] *= gain;
            }
        }

        NSString *tempName = [NSString stringWithFormat:@"fade_%.0f.caf", [[NSDate date] timeIntervalSince1970]];
        NSURL *outputURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tempName]];
        [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];

        NSError *writeSetupError;
        AVAudioFile *outputFile = [[AVAudioFile alloc] initForWriting:outputURL
                                                              settings:format.settings
                                                          commonFormat:format.commonFormat
                                                           interleaved:format.isInterleaved
                                                                 error:&writeSetupError];
        if (!outputFile) { [self finishBackgroundWork:completion entry:nil error:writeSetupError]; return; }

        NSError *writeError;
        if (![outputFile writeFromBuffer:buffer error:&writeError]) {
            [self finishBackgroundWork:completion entry:nil error:writeError];
            return;
        }

        NSData *audioData = [NSData dataWithContentsOfURL:outputURL];
        if (!audioData) {
            [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-32 message:NSLocalizedString(@"EZTTSEdit.CouldnTReadBackTheFadedAudio", nil)]];
            return;
        }

        [self replaceEditedAudioData:audioData extension:@"caf" completion:completion];
    });
}

- (void)finishBackgroundWork:(void (^)(EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion
                        entry:(EZTTSManifestEntry * _Nullable)entry
                        error:(NSError * _Nullable)error
{
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(entry, error);
    });
}

#pragma mark - Shared export plumbing (Insert Silence + Trim both build a composition
#pragma mark   and just need it exported to m4a and written back over the same clip)

- (void)exportComposition:(AVMutableComposition *)composition
                completion:(void (^)(EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion
{
    NSString *tempName = [NSString stringWithFormat:@"edit_%.0f.m4a", [[NSDate date] timeIntervalSince1970]];
    NSURL *exportURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tempName]];
    [[NSFileManager defaultManager] removeItemAtURL:exportURL error:nil];

    AVAssetExportSession *exportSession = [[AVAssetExportSession alloc] initWithAsset:composition
                                                                             presetName:AVAssetExportPresetAppleM4A];
    exportSession.outputURL = exportURL;
    exportSession.outputFileType = AVFileTypeAppleM4A;

    [exportSession exportAsynchronouslyWithCompletionHandler:^{
        if (exportSession.status != AVAssetExportSessionStatusCompleted) {
            NSError *exportError = exportSession.error ?: [self errorWithCode:-2 message:NSLocalizedString(@"EZTTSEdit.ExportDidNotComplete", nil)];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, exportError); });
            return;
        }

        NSError *readError;
        NSData *audioData = [NSData dataWithContentsOfURL:exportURL options:0 error:&readError];
        if (!audioData) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, readError); });
            return;
        }

        [self replaceEditedAudioData:audioData extension:@"m4a" completion:completion];
    }];
}

- (NSError *)errorWithCode:(NSInteger)code message:(NSString *)message {
    return [NSError errorWithDomain:@"EZTTSClipEditViewController" code:code userInfo:@{NSLocalizedDescriptionKey: message}];
}

- (void)beginExportUI {
    self.insertSilenceButton.enabled = NO;
    self.normalizeButton.enabled = NO;
    self.trimButton.enabled = NO;
    self.fadeInButton.enabled = NO;
    self.fadeOutButton.enabled = NO;
    self.undoButtonItem.enabled = NO;
    [self.exportSpinner startAnimating];
}

- (void)endExportUIWithEntry:(EZTTSManifestEntry * _Nullable)entry
                       error:(NSError * _Nullable)error
{
    dispatch_async(dispatch_get_main_queue(), ^{
        self.insertSilenceButton.enabled = YES;
        self.normalizeButton.enabled = YES;
        self.trimButton.enabled = YES;
        self.fadeInButton.enabled = YES;
        self.fadeOutButton.enabled = YES;
        self.applyPitchButton.enabled = YES;
        self.reverbButton.enabled = YES;
        self.echoButton.enabled = YES;
        self.eqButton.enabled = YES;
        [self.exportSpinner stopAnimating];
        if (error) {
            self.auditionAfterEdit = NO;
            self.resetSelectionAfterEdit = NO;
            [self presentErrorAlert:error title:NSLocalizedString(@"EZTTSEdit.CouldnTCompleteThatEdit", nil)];
            [self refreshUndoButton];
            return;
        }
        // Every edit lands on this same clip now: sync the screen with the
        // updated entry and redraw the waveform. No confirmation alert —
        // the change is simply there, and Undo can walk it back.
        if (entry) self.entry = entry;
        if (self.resetSelectionAfterEdit) {
            self.resetSelectionAfterEdit = NO;
            // Markers back to the trimmed clip's full range (end first:
            // the start setter clamps against the current end). Zoom
            // resets inside loadWaveform, and the waveform/peaks reload
            // from the trimmed file, so duration, markers, and view all
            // describe the new clip.
            self.rangeSelector.endFraction = 1.0;
            self.rangeSelector.startFraction = 0.0;
            self.dragStartSelectionStart = 0.0;
            self.dragStartSelectionEnd = 1.0;
            [self updateSelectionTimeLabel];
            [self updateActionRowVisibility];
        }
        // The edit replaced the audio file, but previewPlayer still holds
        // the pre-edit audio loaded in memory — resuming it would play
        // the clip without the effect just applied (reverb/echo sounded
        // like they did nothing until leaving the editor). Drop it so
        // the next play loads the edited file.
        [self.previewPlayer stop];
        self.previewPlayer = nil;
        [self stopPlaybackTimer];
        [self loadWaveform];
        [self refreshUndoButton];
        [self updatePlayhead];
        [self refreshTransportBar];
        if (self.auditionAfterEdit) {
            self.auditionAfterEdit = NO;
            [self startScrubPreviewFromFraction:self.rangeSelector.startFraction];
        }
    });
}

#pragma mark - Speed section

- (void)setupSpeedSection {
    self.speedSectionLabel = [self sectionHeaderLabel];
    self.speedSectionLabel.text = NSLocalizedString(@"EZTTSEdit.Speed", nil);
    [self.scrollView addSubview:self.speedSectionLabel];

    self.speedSlider = [[UISlider alloc] init];
    self.speedSlider.minimumValue = 0.5;
    self.speedSlider.maximumValue = 2.0;
    self.speedSlider.tintColor = EZEditElectricBlue();
    id storedRate = self.entry.metadata[@"playbackRate"];
    self.speedSlider.value = [storedRate isKindOfClass:[NSNumber class]] ? [storedRate floatValue] : 1.0f;
    [self.speedSlider addTarget:self action:@selector(handleSpeedSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [self.scrollView addSubview:self.speedSlider];

    self.speedValueLabel = [[UILabel alloc] init];
    self.speedValueLabel.adjustsFontSizeToFitWidth = YES;
    self.speedValueLabel.minimumScaleFactor = 0.5;
    self.speedValueLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightRegular];
    self.speedValueLabel.textAlignment = NSTextAlignmentRight;
    [self updateSpeedValueLabel];
    [self.scrollView addSubview:self.speedValueLabel];

    self.speedApplyButton = [self actionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Apply", nil) systemImage:@"checkmark.circle"];
    [self.speedApplyButton addTarget:self action:@selector(handleSpeedApplyTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.speedApplyButton];
}

- (void)updateSpeedValueLabel {
    self.speedValueLabel.text = [NSString stringWithFormat:@"%.2fx", self.speedSlider.value];
}

- (void)handleSpeedSliderChanged:(UISlider *)slider {
    [self updateSpeedValueLabel];
    if (self.previewPlayer) {
        self.previewPlayer.rate = slider.value;
    }
}

/// The slider alone changes nothing but its own readout (and the rate
/// of a preview already playing, so the speed can be auditioned first).
/// Only Apply bakes the staged rate into the clip's audio — in place,
/// undoable — instead of storing a playback-only flag that other
/// players ignore. The render scales its frame count by 1/rate so
/// nothing is padded or cut off.
- (void)handleSpeedApplyTapped {
    float rate = self.speedSlider.value;
    if (fabsf(rate - 1.0f) < 0.005f) {
        [self persistPlaybackRate:1.0f];
        return;
    }
    if (self.previewPlayer) {
        [self.previewPlayer stop];
        self.previewPlayer = nil;
        [self stopPlaybackTimer];
        [self updatePlayhead];
    }
    AVAudioUnitTimePitch *rateUnit = [[AVAudioUnitTimePitch alloc] init];
    rateUnit.rate = rate;
    self.speedSlider.enabled = NO;
    // A partial-selection speed bake changes the clip's duration, so the
    // old marker fractions would point at different audio afterwards.
    if ([self hasPartialSelection]) self.resetSelectionAfterEdit = YES;
    [self beginExportUI];
    [self applyEffectNodes:@[rateUnit] tailSeconds:0 frameScale:(1.0 / rate)
            selectionStart:self.rangeSelector.startFraction
              selectionEnd:self.rangeSelector.endFraction
                completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        self.speedSlider.enabled = YES;
        if (!error) {
            // The rate now lives in the audio itself: clear the legacy
            // playback-only flag so list playback doesn't apply it twice,
            // and re-baseline the slider on the baked clip.
            [self persistPlaybackRate:1.0f];
            self.speedSlider.value = 1.0f;
            [self updateSpeedValueLabel];
        }
        [self endExportUIWithEntry:newEntry error:error];
    }];
}

#pragma mark - Transport bar

- (void)setupTransportBar {
    self.transportBar = [[UIView alloc] init];
    [self.scrollView addSubview:self.transportBar];

    UIImageSymbolConfiguration *seekConfig = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold];

    self.transportSeekBackButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.transportSeekBackButton setImage:[UIImage systemImageNamed:@"gobackward.10" withConfiguration:seekConfig] forState:UIControlStateNormal];
    self.transportSeekBackButton.tintColor = [EZTheme goldColor];
    self.transportSeekBackButton.accessibilityLabel = NSLocalizedString(@"EZTTSEdit.Back10Seconds", nil);
    [self.transportSeekBackButton addTarget:self action:@selector(transportSeekBackTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.transportBar addSubview:self.transportSeekBackButton];

    self.transportPlayPauseButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.transportPlayPauseButton.tintColor = [EZTheme goldColor];
    self.transportPlayPauseButton.accessibilityLabel = NSLocalizedString(@"EZTTSEdit.PlayOrPause", nil);
    self.transportPlayPauseButton.accessibilityHint = NSLocalizedString(@"EZTTSEdit.PlaysOnlyBetweenMarkers", nil);
    [self.transportPlayPauseButton addTarget:self action:@selector(transportPlayPauseTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.transportBar addSubview:self.transportPlayPauseButton];

    self.transportSeekForwardButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.transportSeekForwardButton setImage:[UIImage systemImageNamed:@"goforward.10" withConfiguration:seekConfig] forState:UIControlStateNormal];
    self.transportSeekForwardButton.tintColor = [EZTheme goldColor];
    self.transportSeekForwardButton.accessibilityLabel = NSLocalizedString(@"EZTTSEdit.Forward10Seconds", nil);
    [self.transportSeekForwardButton addTarget:self action:@selector(transportSeekForwardTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.transportBar addSubview:self.transportSeekForwardButton];

    self.transportTimeLabel = [[UILabel alloc] init];
    self.transportTimeLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.transportTimeLabel.textColor = [EZTheme secondaryTextColor];
    self.transportTimeLabel.textAlignment = NSTextAlignmentCenter;
    [self.transportBar addSubview:self.transportTimeLabel];

    self.transportShowingPause = YES; // sentinel: force first icon set
    [self refreshTransportBar];
}

- (void)startTransportTimer {
    [self stopTransportTimer];
    self.transportTimer = [NSTimer scheduledTimerWithTimeInterval:0.05
                                                           target:self
                                                         selector:@selector(refreshTransportBar)
                                                         userInfo:nil
                                                          repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.transportTimer forMode:NSRunLoopCommonModes];
}

- (void)stopTransportTimer {
    [self.transportTimer invalidate];
    self.transportTimer = nil;
}

- (void)refreshTransportBar {
    AVAudioPlayer *player = self.previewPlayer;
    if (player.isPlaying != self.transportShowingPause) {
        self.transportShowingPause = player.isPlaying;
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:30 weight:UIImageSymbolWeightSemibold];
        [self.transportPlayPauseButton setImage:[UIImage systemImageNamed:(player.isPlaying ? @"pause.fill" : @"play.fill") withConfiguration:config]
                                       forState:UIControlStateNormal];
    }
    // Time reads against the selection: playhead position / end marker.
    NSTimeInterval current = player ? player.currentTime
                                    : self.entry.duration * self.rangeSelector.startFraction;
    NSTimeInterval end = self.entry.duration * self.rangeSelector.endFraction;
    self.transportTimeLabel.text = [NSString stringWithFormat:@"%@ / %@",
        [self formattedTime:current], [self formattedTime:end]];
}

- (void)transportPlayPauseTapped {
    AVAudioPlayer *player = self.previewPlayer;
    if (!player) {
        [self startScrubPreviewFromFraction:self.rangeSelector.startFraction];
    } else if (player.isPlaying) {
        [self pausePreview];
    } else {
        // Resume where the playhead stopped, unless it sits outside the
        // selection or parked on the end marker — then start over from
        // the start marker.
        NSTimeInterval start = [self selectionStartTimeForPlayer:player];
        NSTimeInterval end = [self selectionEndTimeForPlayer:player];
        if (player.currentTime < start || player.currentTime >= end - 0.02) {
            player.currentTime = start;
        }
        [player play];
        [self startPlaybackTimer];
    }
    [self updatePlayhead];
    [self refreshTransportBar];
}

- (void)transportSeekBackTapped { [self seekTransportBy:-10.0]; }
- (void)transportSeekForwardTapped { [self seekTransportBy:10.0]; }

- (void)seekTransportBy:(NSTimeInterval)delta {
    AVAudioPlayer *player = self.previewPlayer;
    if (player) {
        // Seeks stay inside the markers, same as playback.
        NSTimeInterval start = [self selectionStartTimeForPlayer:player];
        NSTimeInterval end = [self selectionEndTimeForPlayer:player];
        NSTimeInterval target = player.currentTime + delta;
        player.currentTime = MAX(start, MIN(target, MAX(start, end - 0.05)));
        [self updatePlayhead];
        [self refreshTransportBar];
        return;
    }
    // Nothing loaded yet: start a preview at the seek point, clamped
    // into the selection.
    NSTimeInterval start = self.entry.duration * self.rangeSelector.startFraction;
    NSTimeInterval end = self.entry.duration * self.rangeSelector.endFraction;
    NSTimeInterval target = MAX(start, MIN(start + delta, MAX(start, end - 0.05)));
    CGFloat fraction = self.entry.duration > 0 ? (CGFloat)(target / self.entry.duration)
                                               : self.rangeSelector.startFraction;
    [self startScrubPreviewFromFraction:fraction];
    [self refreshTransportBar];
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    if (player == self.previewPlayer) {
        if (self.loopSelectionEnabled) {
            // The selection runs to the end of the clip, so the player
            // finished instead of the playback timer catching the end
            // first — restart the loop from the selection start.
            player.currentTime = [self selectionStartTimeForPlayer:player];
            [player play];
            [self startPlaybackTimer];
            return;
        }
        // Park on the end marker with the playhead showing it; pressing
        // play again restarts from the start marker.
        [self stopPlaybackTimer];
        player.currentTime = [self selectionEndTimeForPlayer:player];
        [self updatePlayhead];
        [self refreshTransportBar];
    }
}

/// Plays the clip starting from a given point — used both by the range selector's
/// scrub-to-preview and the speed preview button. Only one preview is ever audible at a
/// time; whichever control triggers this one takes over.
- (void)startScrubPreviewFromFraction:(CGFloat)fraction {
    // A clip may still be playing from History; the preview takes over.
    [[EZMediaPlayerManager sharedManager] stop];
    NSError *sessionError = nil;
    if (!EZActivatePlaybackAudioSession(&sessionError)) {
        [self presentErrorAlert:sessionError title:NSLocalizedString(@"EZTTSEdit.CouldnTStartAudioPlayback", nil)];
        return;
    }

    NSURL *audioURL = self.audioURL;
    NSError *error;
    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:audioURL error:&error];
    if (!player) {
        EZLogf(EZLogLevelWarning, @"TTSLibrary", @"Preview failed to load: %@", error.localizedDescription);
        return;
    }
    player.delegate = self;
    player.enableRate = YES;
    player.rate = self.speedSlider.value;
    // Every preview is confined to the selection: in loop mode it always
    // starts at the start marker, otherwise at the requested point
    // clamped between the markers.
    NSTimeInterval duration = player.duration > 0 ? player.duration : self.entry.duration;
    // Clamp inside the end marker like seek does, so scrubbing to the
    // marker does not start playback outside the selection.
    CGFloat endLimit = self.rangeSelector.endFraction;
    if (duration > 0) endLimit = MAX(self.rangeSelector.startFraction,
                                     endLimit - (CGFloat)(0.05 / duration));
    CGFloat startFraction = self.loopSelectionEnabled
        ? self.rangeSelector.startFraction
        : MAX(self.rangeSelector.startFraction,
              MIN(fraction, endLimit));
    player.currentTime = MAX(0, duration * startFraction);
    [player prepareToPlay];
    if (![player play]) {
        NSError *playbackError = [self errorWithCode:-31 message:NSLocalizedString(@"EZTTSEdit.TheAudioPlayerCouldNotStart", nil)];
        [self presentErrorAlert:playbackError title:NSLocalizedString(@"EZTTSEdit.CouldnTPreviewClip", nil)];
        return;
    }
    self.previewPlayer = player;
    [self startPlaybackTimer];
    [self updatePlayhead];
    [self refreshTransportBar];
}

#pragma mark - Change voice section

- (void)setupVoiceSection {
    self.voiceSectionLabel = [self sectionHeaderLabel];
    self.voiceSectionLabel.text = NSLocalizedString(@"EZTTSEdit.ChangeVoice", nil);
    [self.scrollView addSubview:self.voiceSectionLabel];

    self.voiceButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.voiceButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    self.voiceButton.titleLabel.font = [UIFont systemFontOfSize:15];
    self.voiceButton.backgroundColor = [EZTheme cardColor];
    self.voiceButton.layer.cornerRadius = 8;
    self.voiceButton.layer.borderWidth = 1.0;
    self.voiceButton.layer.borderColor = [EZEditElectricBlue() colorWithAlphaComponent:0.3].CGColor;
    self.voiceButton.contentEdgeInsets = UIEdgeInsetsMake(0, 12, 0, 12);
    [self updateVoiceButtonTitle];
    [self.voiceButton addTarget:self action:@selector(handleVoiceButtonTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.voiceButton];

    self.regenerateWithVoiceButton = [self actionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.RegenerateWithThisVoice", nil) systemImage:@"arrow.clockwise"];
    [self.regenerateWithVoiceButton addTarget:self action:@selector(handleRegenerateWithVoiceTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.regenerateWithVoiceButton];
}

- (void)updateVoiceButtonTitle {
    NSString *display = self.selectedVoiceName.length > 0 ? self.selectedVoiceName : self.selectedVoiceID;
    if (display.length == 0) display = @"Choose a voice…";
    [self.voiceButton setTitle:[NSString stringWithFormat:@"🎙️  %@   ›", display] forState:UIControlStateNormal];
}

- (void)handleVoiceButtonTapped {
    EZVoicePickerViewController *picker = [[EZVoicePickerViewController alloc] init];
    __weak typeof(self) weakSelf = self;
    picker.onVoiceSelected = ^(NSString *voiceID, NSString * _Nullable voiceName) {
        weakSelf.selectedVoiceID = voiceID;
        weakSelf.selectedVoiceName = voiceName;
        [weakSelf updateVoiceButtonTitle];
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:picker];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)handleRegenerateWithVoiceTapped {
    if (self.selectedVoiceID.length == 0) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZTTSEdit.ChooseAVoiceFirst", nil)
                                                                         message:NSLocalizedString(@"EZTTSEdit.TapTheVoiceFieldAboveTo", nil)
                                                                  preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    TextToSpeechViewController *composeVC = [[TextToSpeechViewController alloc] init];
    [composeVC prefillWithText:self.entry.prompt voiceID:self.selectedVoiceID voiceName:self.selectedVoiceName];
    [self.navigationController pushViewController:composeVC animated:YES];
}

#pragma mark - Effects (apply inside the markers, or whole clip at full span)

- (void)setupEffectsSection {
    self.effectsSectionLabel = [self sectionHeaderLabel];
    [self updateEffectsSectionLabel];
    [self.scrollView addSubview:self.effectsSectionLabel];

    self.pitchValueLabel = [[UILabel alloc] init];
    self.pitchValueLabel.adjustsFontSizeToFitWidth = YES;
    self.pitchValueLabel.minimumScaleFactor = 0.5;
    self.pitchValueLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightRegular];
    self.pitchValueLabel.textAlignment = NSTextAlignmentRight;
    [self.scrollView addSubview:self.pitchValueLabel];

    self.pitchSlider = [[UISlider alloc] init];
    self.pitchSlider.minimumValue = -1200; // cents: -12 semitones
    self.pitchSlider.maximumValue = 1200;  // +12 semitones
    self.pitchSlider.value = 0;
    self.pitchSlider.tintColor = EZEditElectricBlue();
    self.pitchSlider.minimumValueImage = [UIImage systemImageNamed:@"arrow.down"];
    self.pitchSlider.maximumValueImage = [UIImage systemImageNamed:@"arrow.up"];
    [self.pitchSlider addTarget:self action:@selector(handlePitchSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [self.scrollView addSubview:self.pitchSlider];
    [self updatePitchValueLabel];

    self.applyPitchButton = [self actionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.ApplyPitchShift", nil) systemImage:@"waveform"];
    [self.applyPitchButton addTarget:self action:@selector(handlePitchApplyTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.applyPitchButton];

    self.reverbButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Reverb", nil) systemImage:@"circle.dashed" color:[UIColor systemPurpleColor]];
    self.reverbButton.hidden = NO; // unlike the range-tools row, these three are always available
    [self.reverbButton addTarget:self action:@selector(handleReverbTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.reverbButton];

    self.echoButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Echo", nil) systemImage:@"waveform.path.ecg.rectangle" color:[UIColor systemOrangeColor]];
    self.echoButton.hidden = NO;
    [self.echoButton addTarget:self action:@selector(handleEchoTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.echoButton];

    self.eqButton = [self smallActionButtonWithTitle:@"EQ" systemImage:@"slider.horizontal.3" color:[UIColor systemTealColor]];
    self.eqButton.hidden = NO;
    [self.eqButton addTarget:self action:@selector(handleEQTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.eqButton];

    self.noiseSectionLabel = [self sectionHeaderLabel];
    self.noiseSectionLabel.text = NSLocalizedString(@"EZTTSEdit.NoiseRemoval", nil);
    [self.scrollView addSubview:self.noiseSectionLabel];
    self.noiseStatusLabel = [[UILabel alloc] init];
    self.noiseStatusLabel.font = [UIFont systemFontOfSize:13];
    self.noiseStatusLabel.textColor = [UIColor secondaryLabelColor];
    self.noiseStatusLabel.numberOfLines = 0;
    self.noiseStatusLabel.text = NSLocalizedString(@"EZTTSEdit.SelectNoiseOnlyAudioThenCapture", nil);
    [self.scrollView addSubview:self.noiseStatusLabel];
    self.captureNoiseButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.CaptureNoise", nil) systemImage:@"waveform.badge.magnifyingglass" color:[UIColor systemCyanColor]];
    self.captureNoiseButton.hidden = NO;
    [self.captureNoiseButton addTarget:self action:@selector(handleCaptureNoiseTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.captureNoiseButton];
    self.removeNoiseButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.RemoveNoise", nil) systemImage:@"waveform.slash" color:[UIColor systemCyanColor]];
    self.removeNoiseButton.hidden = NO;
    self.removeNoiseButton.enabled = NO;
    [self.removeNoiseButton addTarget:self action:@selector(handleRemoveNoiseTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.removeNoiseButton];
    self.noiseStrengthLabel = [[UILabel alloc] init];
    self.noiseStrengthLabel.font = [UIFont systemFontOfSize:13];
    self.noiseStrengthLabel.text = NSLocalizedString(@"EZTTSEdit.Strength", nil);
    [self.scrollView addSubview:self.noiseStrengthLabel];
    self.noiseStrengthSlider = [[UISlider alloc] init];
    self.noiseStrengthSlider.minimumValue = 0;
    self.noiseStrengthSlider.maximumValue = 100;
    self.noiseStrengthSlider.value = 70;
    self.noiseStrengthSlider.tintColor = EZEditElectricBlue();
    [self.scrollView addSubview:self.noiseStrengthSlider];
    self.noisePreviewRow = [[UIView alloc] init];
    self.noisePreviewRow.hidden = YES;
    [self.scrollView addSubview:self.noisePreviewRow];
    self.noiseBeforeButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Before", nil) systemImage:@"play.fill" color:[UIColor secondaryLabelColor]];
    self.noiseBeforeButton.hidden = NO;
    [self.noiseBeforeButton addTarget:self action:@selector(handleNoiseBeforeTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.noisePreviewRow addSubview:self.noiseBeforeButton];
    self.noiseAfterButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.After", nil) systemImage:@"play.fill" color:[UIColor systemGreenColor]];
    self.noiseAfterButton.hidden = NO;
    [self.noiseAfterButton addTarget:self action:@selector(handleNoiseAfterTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.noisePreviewRow addSubview:self.noiseAfterButton];
    self.noiseApplyButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Apply", nil) systemImage:@"checkmark" color:EZEditElectricBlue()];
    self.noiseApplyButton.hidden = NO;
    [self.noiseApplyButton addTarget:self action:@selector(handleNoiseApplyTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.noisePreviewRow addSubview:self.noiseApplyButton];
    self.noiseCancelButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Cancel", nil) systemImage:@"xmark" color:[UIColor systemRedColor]];
    self.noiseCancelButton.hidden = NO;
    [self.noiseCancelButton addTarget:self action:@selector(handleNoiseCancelTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.noisePreviewRow addSubview:self.noiseCancelButton];
}

- (void)updatePitchValueLabel {
    float semitones = self.pitchSlider.value / 100.0f;
    self.pitchValueLabel.text = [NSString stringWithFormat:@"%+.1f st", semitones];
}

- (void)handlePitchSliderChanged:(UISlider *)slider {
    [self updatePitchValueLabel];
}

- (void)handlePitchApplyTapped {
    if (fabsf(self.pitchSlider.value) < 1) return; // no meaningful shift to apply
    AVAudioUnitTimePitch *pitchUnit = [[AVAudioUnitTimePitch alloc] init];
    pitchUnit.pitch = self.pitchSlider.value; // cents — tempo (rate) stays 1.0, untouched
    pitchUnit.rate = 1.0;

    [self beginEffectUI];
    [self applyEffectNodes:@[pitchUnit] tailSeconds:0.2 frameScale:1.0
            selectionStart:self.rangeSelector.startFraction
              selectionEnd:self.rangeSelector.endFraction
                completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        [self endExportUIWithEntry:newEntry error:error];
    }];
}

- (void)handleReverbTapped {
    AVAudioUnitReverb *reverb = [[AVAudioUnitReverb alloc] init];
    [reverb loadFactoryPreset:AVAudioUnitReverbPresetMediumHall];
    reverb.wetDryMix = 35;

    self.auditionAfterEdit = YES;
    [self beginEffectUI];
    [self applyEffectNodes:@[reverb] tailSeconds:2.5 frameScale:1.0
            selectionStart:self.rangeSelector.startFraction
              selectionEnd:self.rangeSelector.endFraction
                completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        [self endExportUIWithEntry:newEntry error:error];
    }];
}

- (void)handleEchoTapped {
    AVAudioUnitDelay *delay = [[AVAudioUnitDelay alloc] init];
    delay.delayTime = 0.32;
    delay.feedback = 32;
    delay.lowPassCutoff = 15000;
    delay.wetDryMix = 30;

    self.auditionAfterEdit = YES;
    [self beginEffectUI];
    [self applyEffectNodes:@[delay] tailSeconds:2.0 frameScale:1.0
            selectionStart:self.rangeSelector.startFraction
              selectionEnd:self.rangeSelector.endFraction
                completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        [self endExportUIWithEntry:newEntry error:error];
    }];
}

- (void)handleEQTapped {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZTTSEdit.ChooseAnEqPreset", nil)
                                                                      message:nil
                                                               preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSString *preset in @[@"Bass Boost", @"Treble Boost", @"Vocal Clarity"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:preset style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [weakSelf applyEQPreset:preset];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZTTSEdit.Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)applyEQPreset:(NSString *)preset {
    AVAudioUnitEQ *eq = [[AVAudioUnitEQ alloc] initWithNumberOfBands:3];
    AVAudioUnitEQFilterParameters *low = eq.bands[0];
    AVAudioUnitEQFilterParameters *mid = eq.bands[1];
    AVAudioUnitEQFilterParameters *high = eq.bands[2];

    low.filterType = AVAudioUnitEQFilterTypeLowShelf;
    low.frequency = 200;
    low.bypass = NO;
    mid.filterType = AVAudioUnitEQFilterTypeParametric;
    mid.frequency = 1000;
    mid.bandwidth = 1.0;
    mid.bypass = NO;
    high.filterType = AVAudioUnitEQFilterTypeHighShelf;
    high.frequency = 6000;
    high.bypass = NO;

    if ([preset isEqualToString:@"Bass Boost"]) {
        low.gain = 8; mid.gain = 0; high.gain = -2;
    } else if ([preset isEqualToString:@"Treble Boost"]) {
        low.gain = -2; mid.gain = 0; high.gain = 8;
    } else { // Vocal Clarity
        low.gain = -3; mid.gain = 4; high.gain = 3;
    }

    [self beginEffectUI];
    [self applyEffectNodes:@[eq] tailSeconds:0.2 frameScale:1.0
            selectionStart:self.rangeSelector.startFraction
              selectionEnd:self.rangeSelector.endFraction
                completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        [self endExportUIWithEntry:newEntry error:error];
    }];
}

#pragma mark - Noise removal (noise profile + spectral subtraction)

static const NSUInteger kEZNoiseFFTSize = 2048;
static const NSUInteger kEZNoiseHop = 512;

// Average magnitude spectrum of samples[start..<end] across channels.
// Returns float[kEZNoiseFFTSize/2+1] in NSData, or nil if too short.
- (NSData *)noiseProfileFromBuffer:(AVAudioPCMBuffer *)buffer
                        startFrame:(NSUInteger)startFrame
                          endFrame:(NSUInteger)endFrame {
    NSUInteger bins = kEZNoiseFFTSize / 2 + 1;
    if (!buffer.floatChannelData) return nil;
    if (endFrame <= startFrame || endFrame - startFrame < kEZNoiseFFTSize) return nil;
    float *profile = calloc(bins, sizeof(float));
    float *window = malloc(kEZNoiseFFTSize * sizeof(float));
    vDSP_hann_window(window, kEZNoiseFFTSize, vDSP_HANN_DENORM);
    FFTSetup setup = vDSP_create_fftsetup(11, FFT_RADIX2);
    float *real = malloc(kEZNoiseFFTSize / 2 * sizeof(float));
    float *imag = malloc(kEZNoiseFFTSize / 2 * sizeof(float));
    float *frame = malloc(kEZNoiseFFTSize * sizeof(float));
    DSPSplitComplex split = { real, imag };
    NSUInteger frames = 0;
    AVAudioChannelCount channels = buffer.format.channelCount;
    for (NSUInteger pos = startFrame; pos + kEZNoiseFFTSize <= endFrame; pos += kEZNoiseHop) {
        for (AVAudioChannelCount ch = 0; ch < channels; ch++) {
            vDSP_vmul(buffer.floatChannelData[ch] + pos, 1, window, 1, frame, 1, kEZNoiseFFTSize);
            vDSP_ctoz((DSPComplex *)frame, 2, &split, 1, kEZNoiseFFTSize / 2);
            vDSP_fft_zrip(setup, &split, 1, 11, FFT_FORWARD);
            // zrip packs DC in real[0] and Nyquist in imag[0].
            profile[0] += fabsf(real[0]) / kEZNoiseFFTSize;
            profile[bins - 1] += fabsf(imag[0]) / kEZNoiseFFTSize;
            for (NSUInteger bin = 1; bin < bins - 1; bin++) {
                profile[bin] += sqrtf(real[bin] * real[bin] + imag[bin] * imag[bin]) / kEZNoiseFFTSize;
            }
            frames++;
        }
    }
    if (frames > 0) {
        float scale = 1.0f / frames;
        vDSP_vsmul(profile, 1, &scale, profile, 1, bins);
    }
    vDSP_destroy_fftsetup(setup);
    free(window); free(real); free(imag); free(frame);
    if (frames == 0) { free(profile); return nil; }
    return [NSData dataWithBytesNoCopy:profile length:bins * sizeof(float) freeWhenDone:YES];
}

// Spectral subtraction in place on one channel region. Over-subtraction
// (alpha) with a spectral floor and gain smoothing across time/frequency
// keeps musical noise down.
- (void)subtractNoiseProfile:(const float *)profile
                   fromSamples:(float *)samples
                         count:(NSUInteger)count
                         alpha:(float)alpha {
    if (count < kEZNoiseFFTSize) return;
    NSUInteger bins = kEZNoiseFFTSize / 2 + 1;
    float floorGain = 0.08f;
    float *window = malloc(kEZNoiseFFTSize * sizeof(float));
    vDSP_hann_window(window, kEZNoiseFFTSize, vDSP_HANN_DENORM);
    float *output = calloc(count + kEZNoiseFFTSize, sizeof(float));
    float *windowSum = calloc(count + kEZNoiseFFTSize, sizeof(float));
    float *frame = malloc(kEZNoiseFFTSize * sizeof(float));
    float *real = malloc(kEZNoiseFFTSize / 2 * sizeof(float));
    float *imag = malloc(kEZNoiseFFTSize / 2 * sizeof(float));
    float *gain = malloc(bins * sizeof(float));
    float *prevGain = malloc(bins * sizeof(float));
    for (NSUInteger bin = 0; bin < bins; bin++) prevGain[bin] = 1.0f;
    FFTSetup setup = vDSP_create_fftsetup(11, FFT_RADIX2);
    DSPSplitComplex split = { real, imag };
    for (NSUInteger pos = 0; pos + kEZNoiseFFTSize <= count + kEZNoiseHop; pos += kEZNoiseHop) {
        for (NSUInteger i = 0; i < kEZNoiseFFTSize; i++) {
            NSUInteger idx = pos + i;
            frame[i] = (idx < count ? samples[idx] : 0.0f) * window[i];
        }
        vDSP_ctoz((DSPComplex *)frame, 2, &split, 1, kEZNoiseFFTSize / 2);
        vDSP_fft_zrip(setup, &split, 1, 11, FFT_FORWARD);
        for (NSUInteger bin = 0; bin < bins; bin++) {
            float mag;
            if (bin == 0) mag = fabsf(real[0]);
            else if (bin == bins - 1) mag = fabsf(imag[0]);
            else mag = sqrtf(real[bin] * real[bin] + imag[bin] * imag[bin]);
            mag /= kEZNoiseFFTSize;
            float g = 1.0f - alpha * profile[bin] / MAX(mag, 1e-9f);
            g = MAX(g, floorGain);
            g = MIN(g, 1.0f);
            gain[bin] = 0.7f * prevGain[bin] + 0.3f * g;
            prevGain[bin] = gain[bin];
        }
        // 3-tap frequency smoothing.
        float prev = gain[0];
        for (NSUInteger bin = 1; bin < bins - 1; bin++) {
            float cur = gain[bin];
            gain[bin] = 0.25f * prev + 0.5f * cur + 0.25f * gain[bin + 1];
            prev = cur;
        }
        real[0] *= gain[0];
        imag[0] *= gain[bins - 1];
        for (NSUInteger bin = 1; bin < bins - 1; bin++) {
            real[bin] *= gain[bin];
            imag[bin] *= gain[bin];
        }
        vDSP_fft_zrip(setup, &split, 1, 11, FFT_INVERSE);
        vDSP_ztoc(&split, 1, (DSPComplex *)frame, 2, kEZNoiseFFTSize / 2);
        float scale = 1.0f / (2.0f * kEZNoiseFFTSize);
        vDSP_vsmul(frame, 1, &scale, frame, 1, kEZNoiseFFTSize);
        for (NSUInteger i = 0; i < kEZNoiseFFTSize; i++) {
            output[pos + i] += frame[i] * window[i];
            windowSum[pos + i] += window[i] * window[i];
        }
        if (pos + kEZNoiseFFTSize >= count && pos >= count) break;
    }
    NSUInteger fade = MIN((NSUInteger)256, count / 4);
    for (NSUInteger i = 0; i < count; i++) {
        float cleaned = windowSum[i] > 1e-6f ? output[i] / windowSum[i] : samples[i];
        cleaned = MAX(-1.0f, MIN(1.0f, cleaned));
        if (fade > 0 && i < fade) {
            float t = (float)i / fade;
            samples[i] = samples[i] * (1.0f - t) + cleaned * t;
        } else if (fade > 0 && i >= count - fade) {
            float t = (float)(count - 1 - i) / fade;
            samples[i] = samples[i] * (1.0f - t) + cleaned * t;
        } else {
            samples[i] = cleaned;
        }
    }
    vDSP_destroy_fftsetup(setup);
    free(window); free(output); free(windowSum); free(frame);
    free(real); free(imag); free(gain); free(prevGain);
}

- (AVAudioPCMBuffer *)readFullBufferFromURL:(NSURL *)url error:(NSError **)error {
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:url error:error];
    if (!file || file.length <= 0 || file.length > UINT32_MAX) return nil;
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat
                                                              frameCapacity:(AVAudioFrameCount)file.length];
    // Trust the frames actually read; forcing frameLength to the
    // header length exposes uninitialized samples on a short read.
    if (!buffer || ![file readIntoBuffer:buffer error:error] ||
        buffer.frameLength == 0) return nil;
    return buffer;
}

- (void)handleCaptureNoiseTapped {
    NSURL *sourceURL = self.audioURL;
    CGFloat start = self.rangeSelector.startFraction;
    CGFloat end = self.rangeSelector.endFraction;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *error = nil;
        AVAudioPCMBuffer *buffer = [self readFullBufferFromURL:sourceURL error:&error];
        NSData *profile = nil;
        if (buffer) {
            NSUInteger startFrame = MIN((NSUInteger)round(buffer.frameLength * start),
                                        (NSUInteger)buffer.frameLength);
            NSUInteger endFrame = MIN((NSUInteger)round(buffer.frameLength * end), (NSUInteger)buffer.frameLength);
            profile = [self noiseProfileFromBuffer:buffer startFrame:startFrame endFrame:endFrame];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (profile) {
                self.noiseProfileData = profile;
                self.removeNoiseButton.enabled = YES;
                self.noiseStatusLabel.text = NSLocalizedString(@"EZTTSEdit.NoiseSampleCapturedSelectAudioToClean", nil);
            } else {
                self.noiseStatusLabel.text = NSLocalizedString(@"EZTTSEdit.SelectALongerNoiseOnlySection", nil);
            }
            [self.view setNeedsLayout];
        });
    });
}

- (void)handleRemoveNoiseTapped {
    if (!self.noiseProfileData) return;
    NSURL *sourceURL = self.audioURL;
    NSData *profileData = self.noiseProfileData;
    CGFloat start = self.rangeSelector.startFraction;
    CGFloat end = self.rangeSelector.endFraction;
    float alpha = 0.4f + 1.6f * (self.noiseStrengthSlider.value / 100.0f);
    self.removeNoiseButton.enabled = NO;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *error = nil;
        AVAudioPCMBuffer *buffer = [self readFullBufferFromURL:sourceURL error:&error];
        NSData *audioData = nil;
        NSURL *outputURL = nil;
        if (buffer && buffer.floatChannelData) {
            NSUInteger startFrame = MIN((NSUInteger)round(buffer.frameLength * start),
                                        (NSUInteger)buffer.frameLength);
            NSUInteger endFrame = MIN((NSUInteger)round(buffer.frameLength * end), (NSUInteger)buffer.frameLength);
            if (endFrame <= startFrame || endFrame - startFrame < kEZNoiseFFTSize) {
                startFrame = 0; endFrame = buffer.frameLength;
            }
            const float *profile = profileData.bytes;
            for (AVAudioChannelCount ch = 0; ch < buffer.format.channelCount; ch++) {
                [self subtractNoiseProfile:profile
                               fromSamples:buffer.floatChannelData[ch] + startFrame
                                     count:endFrame - startFrame
                                     alpha:alpha];
            }
            NSString *tempName = [NSString stringWithFormat:@"denoise_%.0f.caf", [[NSDate date] timeIntervalSince1970]];
            outputURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tempName]];
            [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
            AVAudioFile *outputFile = [[AVAudioFile alloc] initForWriting:outputURL
                                                                  settings:buffer.format.settings
                                                              commonFormat:buffer.format.commonFormat
                                                               interleaved:buffer.format.isInterleaved
                                                                     error:&error];
            if (outputFile && [outputFile writeFromBuffer:buffer error:&error]) {
                audioData = [NSData dataWithContentsOfURL:outputURL];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.removeNoiseButton.enabled = YES;
            if (audioData) {
                self.pendingNoiseData = audioData;
                self.pendingNoiseURL = outputURL;
                self.pendingNoiseSourceURL = sourceURL;
                self.pendingNoiseGeneration = self.clipEditGeneration;
                self.noisePreviewRow.hidden = NO;
                self.noiseStatusLabel.text = NSLocalizedString(@"EZTTSEdit.PreviewThenApply", nil);
            } else {
                self.noiseStatusLabel.text = NSLocalizedString(@"EZTTSEdit.NoiseRemovalFailed", nil);
            }
            [self.view setNeedsLayout];
        });
    });
}

- (void)playNoisePreviewURL:(NSURL *)url {
    if (!url) return;
    [[EZMediaPlayerManager sharedManager] stop];
    [self.previewPlayer stop];
    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil];
    if (!player) return;
    player.delegate = self;
    player.enableRate = YES;
    // Before/after previews obey the markers too.
    player.currentTime = [self selectionStartTimeForPlayer:player];
    self.previewPlayer = player;
    [player play];
    [self startPlaybackTimer];
    [self updatePlayhead];
    [self refreshTransportBar];
}
- (void)handleNoiseBeforeTapped { [self playNoisePreviewURL:self.audioURL]; }
- (void)handleNoiseAfterTapped { [self playNoisePreviewURL:self.pendingNoiseURL]; }
- (void)handleNoiseApplyTapped {
    NSData *data = self.pendingNoiseData;
    if (!data) return;
    // Another edit may have replaced the clip while this preview was
    // waiting; applying would overwrite that newer clip with audio
    // denoised from the old one.
    // URL equality alone is not content identity: a same-name,
    // same-extension edit overwrites in place at the same path.
    BOOL stale = ![self.pendingNoiseSourceURL isEqual:self.audioURL] ||
                 self.pendingNoiseGeneration != self.clipEditGeneration;
    self.noisePreviewRow.hidden = YES;
    self.pendingNoiseData = nil;
    self.pendingNoiseURL = nil;
    self.pendingNoiseSourceURL = nil;
    if (stale) {
        self.noiseStatusLabel.text = NSLocalizedString(@"EZTTSEdit.NoiseRemovalFailed", nil);
        [self.view setNeedsLayout];
        return;
    }
    [self beginExportUI];
    [self replaceEditedAudioData:data extension:@"caf"
                      completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        [self endExportUIWithEntry:newEntry error:error];
    }];
    [self.view setNeedsLayout];
}
- (void)handleNoiseCancelTapped {
    [self.previewPlayer stop];
    self.previewPlayer = nil;
    [self stopPlaybackTimer];
    [self updatePlayhead];
    [self refreshTransportBar];
    self.noisePreviewRow.hidden = YES;
    self.pendingNoiseData = nil;
    self.pendingNoiseURL = nil;
    self.pendingNoiseSourceURL = nil;
    [self.view setNeedsLayout];
}

- (void)beginEffectUI {
    // Don't keep sounding the pre-effect audio while it renders.
    [self.previewPlayer stop];
    self.previewPlayer = nil;
    [self stopPlaybackTimer];
    [self refreshTransportBar];
    self.applyPitchButton.enabled = NO;
    self.reverbButton.enabled = NO;
    self.echoButton.enabled = NO;
    self.eqButton.enabled = NO;
    [self beginExportUI];
}

/// Runs audio through an offline AVAudioEngine graph containing the given
/// effect node(s), then writes the result back over the same clip. This is
/// the one piece of plumbing all four effects (and the speed bake) share —
/// each just configures its own AVAudioUnit and hands it to this.
///
/// Selection: when the green/red markers span less than the whole clip,
/// only the marked region is rendered through the effect and composited
/// back into the untouched audio around it, with a short raised-cosine
/// crossfade at each marker so the edit doesn't click (echo/reverb tails
/// are cut at the red marker — nothing outside the markers changes). At
/// full span the whole clip renders exactly as before. `tailSeconds`
/// extends a full-span render past the source's natural length so decay
/// isn't cut off; `frameScale` scales the rendered region's length for
/// nodes that change duration (the speed bake renders region/rate frames
/// and splices it in, shifting what follows); effects pass 1.0.
- (void)applyEffectNodes:(NSArray<AVAudioUnit *> *)effectNodes
              tailSeconds:(NSTimeInterval)tailSeconds
               frameScale:(CGFloat)frameScale
           selectionStart:(CGFloat)selectionStart
             selectionEnd:(CGFloat)selectionEnd
               completion:(void (^)(EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion
{
    NSURL *sourceURL = self.audioURL;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *openError;
        AVAudioFile *sourceFile = [[AVAudioFile alloc] initForReading:sourceURL error:&openError];
        if (!sourceFile) { [self finishBackgroundWork:completion entry:nil error:openError]; return; }

        AVAudioFormat *format = sourceFile.processingFormat;
        AVAudioFrameCount sourceFrameCount = (AVAudioFrameCount)sourceFile.length;
        AVAudioPCMBuffer *sourceBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:sourceFrameCount];
        if (!sourceBuffer) { [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]]; return; }

        NSError *readError;
        if (![sourceFile readIntoBuffer:sourceBuffer error:&readError]) { [self finishBackgroundWork:completion entry:nil error:readError]; return; }
        sourceBuffer.frameLength = sourceFrameCount;

        // Marked region, in frames. Full span (within a hair) keeps the
        // original whole-clip render, tail and all.
        AVAudioFrameCount startFrame = (AVAudioFrameCount)round(sourceFrameCount * MAX(0.0, MIN(1.0, selectionStart)));
        AVAudioFrameCount endFrame = MIN((AVAudioFrameCount)round(sourceFrameCount * MAX(0.0, MIN(1.0, selectionEnd))), sourceFrameCount);
        BOOL partial = (selectionStart > 0.0005 || selectionEnd < 0.9995) &&
                       startFrame < endFrame;
        AVAudioFrameCount regionFrames = partial ? (endFrame - startFrame) : sourceFrameCount;

        // What actually goes through the effect: the region alone when
        // partial, so audio outside the markers never even enters the graph.
        AVAudioPCMBuffer *inputBuffer = sourceBuffer;
        if (partial) {
            if (!sourceBuffer.floatChannelData) {
                [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]];
                return;
            }
            inputBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:regionFrames];
            if (!inputBuffer || !inputBuffer.floatChannelData) {
                [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]];
                return;
            }
            for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
                memcpy(inputBuffer.floatChannelData[ch],
                       sourceBuffer.floatChannelData[ch] + startFrame,
                       regionFrames * sizeof(float));
            }
            inputBuffer.frameLength = regionFrames;
        }

        AVAudioEngine *engine = [[AVAudioEngine alloc] init];
        AVAudioPlayerNode *player = [[AVAudioPlayerNode alloc] init];
        [engine attachNode:player];
        for (AVAudioUnit *node in effectNodes) { [engine attachNode:node]; }

        AVAudioNode *previous = player;
        for (AVAudioUnit *node in effectNodes) {
            [engine connect:previous to:node format:format];
            previous = node;
        }
        [engine connect:previous to:engine.mainMixerNode format:format];

        NSError *manualRenderError;
        BOOL enabled = [engine enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline
                                                    format:format
                                         maximumFrameCount:4096
                                                     error:&manualRenderError];
        if (!enabled) { [self finishBackgroundWork:completion entry:nil error:manualRenderError]; return; }

        [engine prepare];
        NSError *startError;
        if (![engine startAndReturnError:&startError]) { [self finishBackgroundWork:completion entry:nil error:startError]; return; }

        [player scheduleBuffer:inputBuffer completionHandler:nil];
        [player play];

        // Partial renders stop at the red marker: no tail past it.
        AVAudioFrameCount totalFramesToRender = partial
            ? (AVAudioFrameCount)round(regionFrames * frameScale)
            : (AVAudioFrameCount)(sourceFrameCount * frameScale) + (AVAudioFrameCount)(tailSeconds * format.sampleRate);
        if (totalFramesToRender == 0) totalFramesToRender = 1;

        // Partial: collect the rendered region in memory for compositing.
        // Full span: stream straight to the output file as before, so a
        // long imported clip never needs a second full-size buffer.
        AVAudioPCMBuffer *effectedBuffer = nil;
        AVAudioFile *outputFile = nil;
        NSURL *outputURL = nil;
        if (partial) {
            effectedBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:totalFramesToRender];
            if (!effectedBuffer || !effectedBuffer.floatChannelData) {
                [engine stop];
                [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]];
                return;
            }
            effectedBuffer.frameLength = totalFramesToRender;
            // Zeroed up front: a short render must composite silence,
            // never unrendered buffer contents.
            for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
                memset(effectedBuffer.floatChannelData[ch], 0,
                       totalFramesToRender * sizeof(float));
            }
        } else {
            NSString *tempName = [NSString stringWithFormat:@"effect_%.0f.caf", [[NSDate date] timeIntervalSince1970]];
            outputURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tempName]];
            [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
            NSError *writeSetupError;
            outputFile = [[AVAudioFile alloc] initForWriting:outputURL
                                                    settings:format.settings
                                                commonFormat:format.commonFormat
                                                 interleaved:format.isInterleaved
                                                       error:&writeSetupError];
            if (!outputFile) { [engine stop]; [self finishBackgroundWork:completion entry:nil error:writeSetupError]; return; }
        }

        AVAudioFrameCount framesRendered = 0;
        AVAudioPCMBuffer *renderBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:engine.manualRenderingFormat
                                                                        frameCapacity:engine.manualRenderingMaximumFrameCount];
        NSError *renderLoopError = nil;
        while (framesRendered < totalFramesToRender) {
            AVAudioFrameCount framesThisPass = MIN(engine.manualRenderingMaximumFrameCount, totalFramesToRender - framesRendered);
            renderBuffer.frameLength = framesThisPass;

            NSError *renderError;
            AVAudioEngineManualRenderingStatus status = [engine renderOffline:framesThisPass toBuffer:renderBuffer error:&renderError];
            if (status == AVAudioEngineManualRenderingStatusError) {
                renderLoopError = renderError ?: [self errorWithCode:-31 message:NSLocalizedString(@"EZTTSEdit.OfflineRenderingFailed", nil)];
                break;
            }

            if (partial) {
                if (!renderBuffer.floatChannelData) {
                    renderLoopError = [self errorWithCode:-31 message:NSLocalizedString(@"EZTTSEdit.OfflineRenderingFailed", nil)];
                    break;
                }
                // InsufficientData still rendered renderBuffer.frameLength
                // valid frames; copy those, the rest stays silence.
                AVAudioFrameCount framesToCopy = status == AVAudioEngineManualRenderingStatusInsufficientDataFromInputNode
                    ? MIN(renderBuffer.frameLength, framesThisPass) : framesThisPass;
                AVAudioChannelCount channels = MIN(format.channelCount, engine.manualRenderingFormat.channelCount);
                for (AVAudioChannelCount ch = 0; ch < channels; ch++) {
                    memcpy(effectedBuffer.floatChannelData[ch] + framesRendered,
                           renderBuffer.floatChannelData[ch],
                           framesToCopy * sizeof(float));
                }
                framesRendered += framesToCopy;
                if (status == AVAudioEngineManualRenderingStatusInsufficientDataFromInputNode) break;
                continue;
            } else {
                NSError *chunkWriteError;
                if (![outputFile writeFromBuffer:renderBuffer error:&chunkWriteError]) {
                    renderLoopError = chunkWriteError;
                    break;
                }
            }

            framesRendered += framesThisPass;
            if (status == AVAudioEngineManualRenderingStatusInsufficientDataFromInputNode) {
                break; // player has nothing more to give — tail has fully decayed
            }
        }
        [engine stop];

        if (renderLoopError) { [self finishBackgroundWork:completion entry:nil error:renderLoopError]; return; }

        if (partial) {
            // Composite: untouched audio outside the markers, effected
            // region inside, raised-cosine crossfade at each marker that
            // has audio beyond it. A duration-changing region (speed)
            // splices in and shifts the tail of the clip instead.
            AVAudioFrameCount effectedFrames = totalFramesToRender;
            AVAudioFrameCount outputFrames = (frameScale == 1.0)
                ? sourceFrameCount
                : sourceFrameCount - regionFrames + effectedFrames;
            AVAudioPCMBuffer *outputBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:outputFrames];
            if (!outputBuffer || !outputBuffer.floatChannelData) {
                [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]];
                return;
            }
            outputBuffer.frameLength = outputFrames;

            AVAudioFrameCount fadeFrames = MIN((AVAudioFrameCount)(0.015 * format.sampleRate),
                                               MIN(regionFrames, effectedFrames) / 2);
            for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
                float *source = sourceBuffer.floatChannelData[ch];
                float *effected = effectedBuffer.floatChannelData[ch];
                float *output = outputBuffer.floatChannelData[ch];
                if (frameScale == 1.0) {
                    memcpy(output, source, sourceFrameCount * sizeof(float));
                    for (AVAudioFrameCount i = 0; i < regionFrames; i++) {
                        float weight = 1.0f;
                        if (fadeFrames > 0 && startFrame > 0 && i < fadeFrames) {
                            weight = MIN(weight, 0.5f - 0.5f * cosf((float)M_PI * i / fadeFrames));
                        }
                        if (fadeFrames > 0 && endFrame < sourceFrameCount && i >= regionFrames - fadeFrames) {
                            weight = MIN(weight, 0.5f + 0.5f * cosf((float)M_PI * (i - (regionFrames - fadeFrames)) / fadeFrames));
                        }
                        output[startFrame + i] = source[startFrame + i] * (1.0f - weight) + effected[i] * weight;
                    }
                } else {
                    memcpy(output, source, startFrame * sizeof(float));
                    memcpy(output + startFrame, effected, effectedFrames * sizeof(float));
                    memcpy(output + startFrame + effectedFrames, source + endFrame,
                           (sourceFrameCount - endFrame) * sizeof(float));
                    // Short edge fades at the splice joints so the shifted
                    // audio doesn't click against what surrounds it.
                    if (fadeFrames > 0 && startFrame > 0) {
                        for (AVAudioFrameCount i = 0; i < fadeFrames; i++) {
                            output[startFrame + i] *= 0.5f - 0.5f * cosf((float)M_PI * i / fadeFrames);
                        }
                    }
                    if (fadeFrames > 0 && endFrame < sourceFrameCount) {
                        for (AVAudioFrameCount i = 0; i < fadeFrames; i++) {
                            output[startFrame + effectedFrames - fadeFrames + i] *=
                                0.5f + 0.5f * cosf((float)M_PI * i / fadeFrames);
                        }
                    }
                }
            }

            NSString *tempName = [NSString stringWithFormat:@"effect_%.0f.caf", [[NSDate date] timeIntervalSince1970]];
            outputURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tempName]];
            [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
            NSError *writeSetupError;
            outputFile = [[AVAudioFile alloc] initForWriting:outputURL
                                                    settings:format.settings
                                                commonFormat:format.commonFormat
                                                 interleaved:format.isInterleaved
                                                       error:&writeSetupError];
            if (!outputFile) { [self finishBackgroundWork:completion entry:nil error:writeSetupError]; return; }
            NSError *writeError;
            if (![outputFile writeFromBuffer:outputBuffer error:&writeError]) {
                [self finishBackgroundWork:completion entry:nil error:writeError];
                return;
            }
        }

        NSData *audioData = [NSData dataWithContentsOfURL:outputURL];
        if (!audioData) { [self finishBackgroundWork:completion entry:nil error:[self errorWithCode:-32 message:NSLocalizedString(@"EZTTSEdit.CouldnTReadBackTheProcessed", nil)]]; return; }

        [self replaceEditedAudioData:audioData extension:@"caf" completion:completion];
    });
}

#pragma mark - Shared UI helpers

- (UIButton *)actionButtonWithTitle:(NSString *)title systemImage:(NSString *)imageName {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button setImage:[UIImage systemImageNamed:imageName] forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    button.tintColor = EZEditElectricBlue();
    return button;
}

- (UIButton *)smallActionButtonWithTitle:(NSString *)title systemImage:(NSString *)imageName color:(UIColor *)color {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *config = [UIButtonConfiguration filledButtonConfiguration];
    config.title = title;
    config.image = [UIImage systemImageNamed:imageName];
    config.imagePadding = 4;
    config.imagePlacement = NSDirectionalRectEdgeTop;
    config.baseBackgroundColor = [color colorWithAlphaComponent:0.16];
    config.baseForegroundColor = color;
    config.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    // Default filled insets (16pt a side) starve the title in a
    // 4-across row and wrap it mid-word ("Normaliz/e"). Slim insets,
    // full-size text, word wrap only — never squeeze or truncate.
    config.contentInsets = NSDirectionalEdgeInsetsMake(6, 6, 6, 6);
    config.titleTextAttributesTransformer =
        ^NSDictionary<NSAttributedStringKey,id> * _Nonnull(NSDictionary<NSAttributedStringKey,id> * _Nonnull attrs) {
        NSMutableDictionary *m = [attrs mutableCopy];
        m[NSFontAttributeName] = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        return m;
    };
    button.configuration = config;
    button.titleLabel.numberOfLines = 2;
    button.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    button.titleLabel.adjustsFontSizeToFitWidth = NO;
    button.hidden = YES;
    return button;
}

- (void)presentErrorAlert:(NSError *)error title:(NSString *)title {
    EZLogf(EZLogLevelError, @"TTSLibrary", @"%@: %@", title, error.localizedDescription);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                     message:error.localizedDescription
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Layout

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    CGFloat margin = 20;
    CGFloat width = self.view.bounds.size.width - margin * 2;
    CGFloat y = self.view.safeAreaInsets.top + 16;

    self.scrollView.frame = self.view.bounds;

    self.transportBar.frame = CGRectMake(margin, y, width, 66);
    CGFloat transportCenterX = width / 2.0;
    self.transportPlayPauseButton.frame = CGRectMake(transportCenterX - 22, 0, 44, 44);
    self.transportSeekBackButton.frame = CGRectMake(transportCenterX - 106, 0, 44, 44);
    self.transportSeekForwardButton.frame = CGRectMake(transportCenterX + 62, 0, 44, 44);
    self.transportTimeLabel.frame = CGRectMake(0, 46, width, 14);
    y = CGRectGetMaxY(self.transportBar.frame) + 14;

    CGFloat promptTextWidth = width - 48;
    CGFloat promptTextHeight = [self.promptLabel sizeThatFits:CGSizeMake(promptTextWidth, CGFLOAT_MAX)].height;
    CGFloat collapsedHeight = 60;
    CGFloat promptHeight = self.promptExpanded ? MAX(collapsedHeight, ceil(promptTextHeight) + 24) : collapsedHeight;
    self.promptContainer.frame = CGRectMake(margin, y, width, promptHeight);
    self.promptLabel.frame = CGRectMake(12, 10, promptTextWidth, promptHeight - 20);
    self.promptDisclosureImage.frame = CGRectMake(width - 32, 8, 24, 24);
    self.promptCopyButton.frame = CGRectMake(width - 32, promptHeight - 30, 24, 24);
    // The "Copied" pill sits just left of the copy button, sized to
    // its localized text at full size — never squeezed or truncated.
    CGFloat promptCopiedWidth = ceil([self.promptCopiedLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, 24)].width) + 16;
    self.promptCopiedLabel.frame = CGRectMake(width - 32 - 6 - promptCopiedWidth, promptHeight - 30, promptCopiedWidth, 24);
    y = CGRectGetMaxY(self.promptContainer.frame) + 20;

    // Waveform section — first, right under the prompt.
    self.waveformSectionLabel.frame = CGRectMake(margin, y, width, 16);
    y = CGRectGetMaxY(self.waveformSectionLabel.frame) + 10;
    self.editWaveformView.frame = CGRectMake(margin, y, width, 70);
    self.rangeSelector.frame = self.editWaveformView.frame;
    y = CGRectGetMaxY(self.editWaveformView.frame) + 6;
    self.selectionTimeLabel.frame = CGRectMake(margin, y, width, 16);
    y = CGRectGetMaxY(self.selectionTimeLabel.frame) + 12;

    // Action row widths follow the localized titles at full size —
    // equal quarters wrapped long labels mid-word (de
    // "Normalisieren", ru "Нормализовать" are the longest). Each
    // button gets its measured title width plus insets; leftover
    // space is shared equally. Only if the titles genuinely cannot
    // fit one line (narrow screen, long locale) does the row grow
    // taller for a second full-size line, wrapping at word breaks.
    NSArray<UIButton *> *actionButtons = @[self.insertSilenceButton, self.normalizeButton,
                                           self.trimButton, self.loopButton];
    UIFont *actionFont = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    NSMutableArray<NSNumber *> *desiredWidths = [NSMutableArray array];
    CGFloat desiredTotal = 0;
    for (UIButton *button in actionButtons) {
        NSString *title = button.configuration.title ?: @"";
        CGFloat textWidth = ceil([title sizeWithAttributes:@{NSFontAttributeName: actionFont}].width);
        CGFloat desired = textWidth + 12; // 6pt content insets a side
        [desiredWidths addObject:@(desired)];
        desiredTotal += desired;
    }
    CGFloat actionAvailable = width - 24; // three 8pt gaps
    CGFloat actionButtonHeight = 56;
    NSMutableArray<NSNumber *> *actionWidths = [NSMutableArray array];
    if (desiredTotal <= actionAvailable) {
        CGFloat extra = floor((actionAvailable - desiredTotal) / actionButtons.count);
        CGFloat assigned = 0;
        for (NSUInteger i = 0; i < actionButtons.count; i++) {
            CGFloat w = (i == actionButtons.count - 1)
                ? actionAvailable - assigned
                : desiredWidths[i].doubleValue + extra;
            [actionWidths addObject:@(w)];
            assigned += w;
        }
    } else {
        actionButtonHeight = 72; // icon + two full-size title lines
        CGFloat assigned = 0;
        for (NSUInteger i = 0; i < actionButtons.count; i++) {
            CGFloat w = (i == actionButtons.count - 1)
                ? actionAvailable - assigned
                : floor(actionAvailable * desiredWidths[i].doubleValue / desiredTotal);
            [actionWidths addObject:@(w)];
            assigned += w;
        }
    }
    CGFloat actionX = margin;
    for (NSUInteger i = 0; i < actionButtons.count; i++) {
        CGFloat w = actionWidths[i].doubleValue;
        actionButtons[i].frame = CGRectMake(actionX, y, w, actionButtonHeight);
        actionX += w + 8;
    }
    CGFloat fadeButtonWidth = (width - 8) / 2.0;
    CGFloat fadeButtonHeight = 56;
    CGFloat fadeY = y + actionButtonHeight + 8;
    self.fadeInButton.frame = CGRectMake(margin, fadeY, fadeButtonWidth, fadeButtonHeight);
    self.fadeOutButton.frame = CGRectMake(margin + fadeButtonWidth + 8, fadeY, fadeButtonWidth, fadeButtonHeight);
    self.exportSpinner.center = CGPointMake(self.view.bounds.size.width / 2.0, y + actionButtonHeight / 2.0);
    y = fadeY + fadeButtonHeight + 28;

    if (self.backgroundSectionLabel) {
        self.backgroundSectionLabel.frame = CGRectMake(margin, y, width, 16);
        y = CGRectGetMaxY(self.backgroundSectionLabel.frame) + 8;
        self.backgroundLevelLabel.frame = CGRectMake(margin, y, 52, 24);
        self.backgroundLevelSlider.frame = CGRectMake(margin + 60, y, width - 60, 24);
        y = CGRectGetMaxY(self.backgroundLevelSlider.frame) + 28;
    }

    // Speed section
    self.speedSectionLabel.frame = CGRectMake(margin, y, width, 16);
    y = CGRectGetMaxY(self.speedSectionLabel.frame) + 8;
    self.speedValueLabel.frame = CGRectMake(margin, y, 60, 24);
    self.speedSlider.frame = CGRectMake(margin + 68, y, width - 68, 24);
    y = CGRectGetMaxY(self.speedSlider.frame) + 10;
    self.speedApplyButton.frame = CGRectMake(margin, y, width, 32);
    y = CGRectGetMaxY(self.speedApplyButton.frame) + 28;

    // Voice section (TTS clips only — absent entirely for sounds)
    if (self.voiceSectionLabel) {
        self.voiceSectionLabel.frame = CGRectMake(margin, y, width, 16);
        y = CGRectGetMaxY(self.voiceSectionLabel.frame) + 8;
        self.voiceButton.frame = CGRectMake(margin, y, width, 40);
        y = CGRectGetMaxY(self.voiceButton.frame) + 10;
        self.regenerateWithVoiceButton.frame = CGRectMake(margin, y, width, 32);
        y = CGRectGetMaxY(self.regenerateWithVoiceButton.frame) + 28;
    }

    // Effects section
    self.effectsSectionLabel.frame = CGRectMake(margin, y, width, 16);
    y = CGRectGetMaxY(self.effectsSectionLabel.frame) + 8;
    self.pitchValueLabel.frame = CGRectMake(margin, y, 70, 24);
    self.pitchSlider.frame = CGRectMake(margin + 78, y, width - 78, 24);
    y = CGRectGetMaxY(self.pitchSlider.frame) + 10;
    self.applyPitchButton.frame = CGRectMake(margin, y, width, 32);
    y = CGRectGetMaxY(self.applyPitchButton.frame) + 20;

    CGFloat effectButtonWidth = (width - 16) / 3.0;
    CGFloat effectButtonHeight = 56;
    self.reverbButton.frame = CGRectMake(margin, y, effectButtonWidth, effectButtonHeight);
    self.echoButton.frame = CGRectMake(margin + effectButtonWidth + 8, y, effectButtonWidth, effectButtonHeight);
    self.eqButton.frame = CGRectMake(margin + (effectButtonWidth + 8) * 2, y, effectButtonWidth, effectButtonHeight);
    y += effectButtonHeight + 28;

    self.noiseSectionLabel.frame = CGRectMake(margin, y, width, 16);
    y = CGRectGetMaxY(self.noiseSectionLabel.frame) + 8;
    CGSize statusSize = [self.noiseStatusLabel sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)];
    self.noiseStatusLabel.frame = CGRectMake(margin, y, width, statusSize.height);
    y = CGRectGetMaxY(self.noiseStatusLabel.frame) + 10;
    CGFloat noiseButtonWidth = (width - 8) / 2.0;
    self.captureNoiseButton.frame = CGRectMake(margin, y, noiseButtonWidth, effectButtonHeight);
    self.removeNoiseButton.frame = CGRectMake(margin + noiseButtonWidth + 8, y, noiseButtonWidth, effectButtonHeight);
    y += effectButtonHeight + 12;
    self.noiseStrengthLabel.frame = CGRectMake(margin, y, 80, 24);
    self.noiseStrengthSlider.frame = CGRectMake(margin + 88, y, width - 88, 24);
    y = CGRectGetMaxY(self.noiseStrengthSlider.frame) + 12;
    if (!self.noisePreviewRow.hidden) {
        self.noisePreviewRow.frame = CGRectMake(margin, y, width, effectButtonHeight);
        CGFloat previewWidth = (width - 24) / 4.0;
        self.noiseBeforeButton.frame = CGRectMake(0, 0, previewWidth, effectButtonHeight);
        self.noiseAfterButton.frame = CGRectMake(previewWidth + 8, 0, previewWidth, effectButtonHeight);
        self.noiseApplyButton.frame = CGRectMake((previewWidth + 8) * 2, 0, previewWidth, effectButtonHeight);
        self.noiseCancelButton.frame = CGRectMake((previewWidth + 8) * 3, 0, previewWidth, effectButtonHeight);
        y += effectButtonHeight + 12;
    }
    y += 28;

    self.scrollView.contentSize = CGSizeMake(self.view.bounds.size.width, y);
}

@end
