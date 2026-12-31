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
#import "BRTextInputSheetViewController.h"
#import "WaveformView.h"
#import "helpers.h"
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static CGFloat const kEZMinSelectionFractionToShowActions = 0.02;
static const Float64 kEZSceneBackgroundTailSeconds = 3.0;
static NSUInteger const kEZClipUndoMaxSnapshots = 10;
// A punch-in take may run well past the original clip end ("record
// however long within reason"); 10 minutes a take and a punch-in at
// most 10 minutes past the current end keep the mix buffer sane.
static const NSTimeInterval kEZOverdubMaxTakeSeconds = 600.0;
static const NSTimeInterval kEZOverdubMaxPunchPastEndSeconds = 600.0;

// Accent name kept for the existing call sites; the value is now the
// shared EZTheme gold so the editor matches the rest of the app.
static UIColor *EZEditElectricBlue(void) {
    return [EZTheme goldColor];
}

typedef NS_ENUM(NSInteger, EZEffectKind) {
    EZEffectKindNone = 0,
    EZEffectKindPitch,
    EZEffectKindReverb,
    EZEffectKindEcho,
    EZEffectKindEQ,
    EZEffectKindFilter,
    EZEffectKindReverse,
    EZEffectKindCompressor,
    EZEffectKindOverdub,
};

@interface EZTTSClipEditViewController () <AVAudioPlayerDelegate, UIGestureRecognizerDelegate>

- (void)exportTappedNow;

@property (nonatomic, strong) EZTTSManifestEntry *entry;

/// Non-nil when the editor was opened on a generated sound instead of
/// a TTS clip. The editor then works on a mirror entry (self.entry)
/// for display and persistence, and all archiving goes through
/// EZSoundLibraryManager (see the host-library seam below).
@property (nonatomic, strong, nullable) EZSoundManifestEntry *soundEntry;
/// The audio file being edited: the library original while clean, or
/// the on-disk draft (EZClipDrafts/<uuid>/draft.<ext>) once an edit
/// lands. Edits never touch the library until Save — Save as New
/// archives a fresh entry, Overwrite Original replaces this one.
@property (nonatomic, strong) NSURL *audioURL;
/// The library file behind the entry being edited (the overwrite
/// target; also what Discard returns to).
@property (nonatomic, strong) NSURL *originalAudioURL;
/// YES while the draft differs from the original. The draft survives
/// leaving the editor (and relaunch), so unsaved edits are recoverable
/// until they are saved, overwritten, or explicitly discarded.
@property (nonatomic, assign) BOOL hasUnsavedEdits;
@property (nonatomic, strong) UIBarButtonItem *saveButtonItem;
@property (nonatomic, strong) UIBarButtonItem *exportButtonItem;
@property (nonatomic, strong) UILabel *unsavedLabel;
@property (nonatomic, strong, nullable) NSTimer *savedFeedbackTimer;
/// Metadata edits staged with the draft, persisted only on Save.
@property (nonatomic, strong, nullable) NSNumber *pendingBackgroundLevel;
@property (nonatomic, strong, nullable) NSNumber *pendingPlaybackRate;
@property (nonatomic, assign) BOOL saveInProgress;
@property (nonatomic, assign) BOOL exitAfterSave;
// Styled choice card (Save options / discard confirmation) — never a
// system alert or action sheet.
@property (nonatomic, strong, nullable) UIView *choiceOverlay;
@property (nonatomic, strong, nullable) NSArray<void (^)(void)> *choiceHandlers;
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
// Set by Cut/Delete/Paste: where the markers land once the edited
// audio replaces the draft (the join point, or the pasted region).
@property (nonatomic, assign) BOOL hasPendingSelectionAfterEdit;
@property (nonatomic, assign) CGFloat pendingSelectionStart;
@property (nonatomic, assign) CGFloat pendingSelectionEnd;
@property (nonatomic, strong) UIButton *insertSilenceButton;
@property (nonatomic, strong) UIButton *normalizeButton;
@property (nonatomic, strong) UIButton *trimButton;
@property (nonatomic, strong) UIButton *fadeInButton;
@property (nonatomic, strong) UIButton *fadeOutButton;
@property (nonatomic, strong) UIButton *cutButton;
@property (nonatomic, strong) UIButton *pasteButton;
@property (nonatomic, strong) UIButton *deleteRegionButton;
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
@property (nonatomic, strong) UIBarButtonItem *redoButtonItem;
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
// Into the draft like every other edit in this editor (the pre-edit
// audio is kept on the undo stack, so any of them can be walked back;
// nothing reaches the library until Save).
@property (nonatomic, strong) UILabel *effectsSectionLabel;
@property (nonatomic, assign) EZEffectKind selectedEffect;
@property (nonatomic, strong) NSArray<UIButton *> *effectChips;
@property (nonatomic, strong) NSArray<UIColor *> *effectChipColors;
@property (nonatomic, strong) UILabel *effectsHintLabel;
@property (nonatomic, strong) UIView *effectPanel;
@property (nonatomic, strong) UILabel *effectStatusLabel;
@property (nonatomic, strong) NSArray<UILabel *> *effectSliderNameLabels;
@property (nonatomic, strong) NSArray<UILabel *> *effectSliderValueLabels;
@property (nonatomic, strong) NSArray<UISlider *> *effectSliders;
@property (nonatomic, strong) NSArray<UIButton *> *eqPresetButtons;
@property (nonatomic, strong) UIButton *overdubRecordButton;
@property (nonatomic, strong) UIButton *effectPreviewButton;
@property (nonatomic, strong) UIButton *effectApplyButton;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *effectSliderValues;
@property (nonatomic, strong, nullable) NSTimer *effectPreviewDebounceTimer;
@property (nonatomic, assign) NSUInteger effectPreviewGeneration;
// Overdub draft: every punch-in take is saved to disk the moment it
// stops (file + precise punch-in time + duration), so leaving the
// editor never loses unapplied takes. A take is anchored to an
// absolute time in the clip — it does not have to start at zero, and
// it may run past the original end; Apply extends the clip to fit.
@property (nonatomic, strong, nullable) AVAudioRecorder *overdubRecorder;
@property (nonatomic, strong, nullable) NSTimer *overdubTimer;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *overdubDraftTakes;
@property (nonatomic, assign) NSTimeInterval overdubPunchInTime;
@property (nonatomic, assign) BOOL overdubPunchInEdited;
@property (nonatomic, assign) NSTimeInterval overdubPunchOutTime; // < 0 = off
@property (nonatomic, assign) NSTimeInterval overdubRecordingStartTime;
@property (nonatomic, strong) UIButton *overdubPunchInButton;
@property (nonatomic, strong) UIButton *overdubPunchOutButton;
@property (nonatomic, strong) UIButton *overdubDeleteLastTakeButton;
@property (nonatomic, strong) UIButton *overdubDiscardDraftButton;
@property (nonatomic, strong) UILabel *overdubDraftLabel;
// YES while an overdub mix preview plays: it may be longer than the
// clip (takes past the end), so playback runs to the file's end
// instead of stopping at the end marker.
@property (nonatomic, assign) BOOL previewPlaysToEnd;
@property (nonatomic, assign) NSTimeInterval overdubAuditionTime; // < 0 = none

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
@property (nonatomic, assign) NSUInteger clipEditGeneration;   // bumps on every successful draft edit
@property (nonatomic, assign) NSUInteger pendingNoiseGeneration;

@end

@implementation EZTTSClipEditViewController

- (instancetype)initWithEntry:(EZTTSManifestEntry *)entry {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _entry = entry;
        _selectedVoiceID = entry.voiceID ?: @"";
        _selectedVoiceName = entry.voiceName;
        _originalAudioURL = [[EZTTSLibraryManager sharedManager] absoluteURLForEntry:entry];
        _libraryRootURL = [[EZTTSLibraryManager sharedManager] libraryRootURL];
        [self recoverDraftIfPresent];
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
        _originalAudioURL = [[EZSoundLibraryManager sharedManager] absoluteURLForEntry:entry];
        _libraryRootURL = nil;
        [self recoverDraftIfPresent];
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



#pragma mark - Draft edits (nothing saves until Save)

/// Root of the host library (TTS or Sounds), whichever opened us.
- (NSURL *)hostLibraryRootURL {
    return self.soundEntry ? [EZSoundLibraryManager sharedManager].libraryRootURL
                           : self.libraryRootURL;
}

/// On-disk draft for this clip: EZClipDrafts/<uuid>/draft.<ext> under
/// the host library root (manifest-indexed, so invisible to the
/// library). Writing every edit here — never to the library — is what
/// makes unsaved edits recoverable across leaving the editor and
/// relaunch, until Save/Overwrite commits them or Discard deletes them.
- (NSURL *)draftDirectoryURLCreating:(BOOL)create {
    NSURL *root = [self hostLibraryRootURL];
    if (!root || self.entry.uuid.length == 0) return nil;
    NSURL *dir = [[root URLByAppendingPathComponent:@"EZClipDrafts" isDirectory:YES]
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
- (NSURL *)existingDraftURL {
    NSURL *dir = [self draftDirectoryURLCreating:NO];
    if (!dir) return nil;
    for (NSURL *file in [[NSFileManager defaultManager]
             contentsOfDirectoryAtURL:dir includingPropertiesForKeys:nil options:0 error:nil]) {
        // draft.json is the overdub take model sharing this directory —
        // it is never the edit-draft audio.
        if ([file.lastPathComponent hasPrefix:@"draft."] &&
            ![file.lastPathComponent isEqualToString:@"draft.json"]) return file;
    }
    return nil;
}
- (void)deleteDraft {
    // Remove only the edit-draft audio. The same directory holds the
    // overdub draft (draft.json + take files), which has its own
    // Discard — saving/discarding edits must not destroy saved takes.
    NSURL *dir = [self draftDirectoryURLCreating:NO];
    if (!dir) return;
    for (NSURL *file in [[NSFileManager defaultManager]
             contentsOfDirectoryAtURL:dir includingPropertiesForKeys:nil options:0 error:nil]) {
        if ([file.lastPathComponent hasPrefix:@"draft."] &&
            ![file.lastPathComponent isEqualToString:@"draft.json"]) {
            [[NSFileManager defaultManager] removeItemAtURL:file error:nil];
        }
    }
}

/// Called from init: a leftover draft means the last session left with
/// unsaved edits — reopen on them, still unsaved, instead of silently
/// dropping or silently saving them.
- (void)recoverDraftIfPresent {
    NSURL *draft = [self existingDraftURL];
    if (draft) {
        _audioURL = draft;
        _hasUnsavedEdits = YES;
    } else {
        _audioURL = _originalAudioURL;
        _hasUnsavedEdits = NO;
    }
}

/// The entry as the editor should display it for the working audio:
/// same identity/metadata, duration/size measured from the draft.
/// Nothing here is persisted — the manifest still describes the
/// original until Save.
- (EZTTSManifestEntry *)workingEntryForAudioURL:(NSURL *)url dataLength:(NSUInteger)dataLength {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSTimeInterval duration = CMTimeGetSeconds(asset.duration);
    if (!isfinite(duration) || duration < 0) duration = self.entry.duration;
    return [[EZTTSManifestEntry alloc] initWithUUID:self.entry.uuid
                                             created:self.entry.created
                                            provider:self.entry.provider
                                           voiceName:self.entry.voiceName
                                             voiceID:self.entry.voiceID
                                               model:self.entry.model
                                              prompt:self.entry.prompt
                                             preview:self.entry.preview
                                            filename:self.entry.filename
                                        relativePath:self.entry.relativePath
                                            duration:duration
                                          sampleRate:self.entry.sampleRate
                                            fileSize:dataLength
                                            favorite:self.entry.isFavorite
                                                tags:self.entry.tags
                                            metadata:self.entry.metadata];
}

- (void)refreshSaveUI {
    self.saveButtonItem.enabled = self.hasUnsavedEdits && !self.saveInProgress;
    if (self.hasUnsavedEdits) {
        [self.savedFeedbackTimer invalidate];
        self.savedFeedbackTimer = nil;
        self.unsavedLabel.text = NSLocalizedString(@"EZTTSEdit.UnsavedEdits", nil);
        self.unsavedLabel.hidden = NO;
    } else if (!self.savedFeedbackTimer) {
        self.unsavedLabel.hidden = YES;
    }
    [self.view setNeedsLayout];
}

/// Every edit in this editor funnels through here. It now writes the
/// DRAFT only: the library original is untouched until the user taps
/// Save and picks Save as New or Overwrite Original. Unless the caller
/// is Undo/Redo itself, the current working audio is snapshotted first so
/// the edit can be walked back, and a landed edit clears the redo stack
/// (a fresh edit forks the history, so there is nothing to redo into).
/// Landing back on the original's exact
/// bytes (e.g. undoing the only edit) clears the draft — nothing is
/// unsaved anymore.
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
    // Only read the original when sizes match — equality is the
    // undo-to-original case, everything else is a draft write.
    NSNumber *originalSize = nil;
    [self.originalAudioURL getResourceValue:&originalSize
                                     forKey:NSURLFileSizeKey error:nil];
    NSData *originalData = (originalSize &&
        originalSize.unsignedLongLongValue == data.length)
        ? [NSData dataWithContentsOfURL:self.originalAudioURL] : nil;
    NSError *writeError = nil;
    if (originalData && [data isEqualToData:originalData]) {
        [self deleteDraft];
        self.audioURL = self.originalAudioURL;
        self.hasUnsavedEdits = NO;
        self.pendingBackgroundLevel = nil;
        self.pendingPlaybackRate = nil;
    } else {
        NSURL *dir = [self draftDirectoryURLCreating:YES];
        NSString *ext = extension.length > 0 ? extension : @"m4a";
        NSURL *draftURL = dir ? [dir URLByAppendingPathComponent:
            [NSString stringWithFormat:@"draft.%@", ext]] : nil;
        if (!draftURL || ![data writeToURL:draftURL options:NSDataWritingAtomic error:&writeError]) {
            if (!writeError) {
                writeError = [self errorWithCode:-44
                                         message:NSLocalizedString(@"EZTTSEdit.CouldnTSaveEdits", nil)];
            }
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, writeError); });
            return;
        }
        // One draft file per clip, whatever container the last edit used.
        for (NSURL *file in [[NSFileManager defaultManager]
                 contentsOfDirectoryAtURL:dir includingPropertiesForKeys:nil options:0 error:nil]) {
            if ([file.lastPathComponent hasPrefix:@"draft."] &&
                ![file.lastPathComponent isEqualToString:@"draft.json"] &&
                ![file.lastPathComponent isEqualToString:draftURL.lastPathComponent]) {
                [[NSFileManager defaultManager] removeItemAtURL:file error:nil];
            }
        }
        self.audioURL = draftURL;
        self.hasUnsavedEdits = YES;
    }
    if (snapshotForUndo) [self clearRedoSnapshots];
    self.clipEditGeneration++;
    EZTTSManifestEntry *working = [self workingEntryForAudioURL:self.audioURL
                                                     dataLength:data.length];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshSaveUI];
        completion(working, nil);
    });
}

#pragma mark - Save / discard

- (void)saveTapped:(id)sender {
    if (!self.hasUnsavedEdits || self.saveInProgress) return;
    __weak typeof(self) weakSelf = self;
    [self presentChoiceCardWithTitle:NSLocalizedString(@"EZTTSEdit.SaveEdits", nil)
                             message:nil
                             buttons:@[
        @{@"title": NSLocalizedString(@"EZTTSEdit.SaveAsNew", nil),
          @"primary": @YES,
          @"handler": ^{ [weakSelf performSaveAsNew]; }},
        @{@"title": NSLocalizedString(@"EZTTSEdit.OverwriteOriginal", nil),
          @"handler": ^{ [weakSelf performOverwriteOriginal]; }},
        @{@"title": NSLocalizedString(@"EZTTSEdit.Cancel", nil),
          @"handler": ^{ weakSelf.exitAfterSave = NO; }},
    ]];
}

/// Metadata as it should land on save: staged level/rate applied.
/// Save-as-new drops the scene-layer links — the mix is baked into the
/// draft, and pointing the new entry at the original's dry layers
/// would let a later background remix silently undo every other edit.
- (NSDictionary<NSString *, id> *)metadataForSaveAsNew:(BOOL)asNew {
    NSMutableDictionary<NSString *, id> *meta =
        [self.entry.metadata mutableCopy] ?: [NSMutableDictionary dictionary];
    // Saved editor output is edited audio wherever it is exported
    // from later (library swipe, file explorer) — the export gate
    // reads this flag; overwrite marks it in the library managers.
    meta[@"edited"] = @YES;
    if (self.pendingBackgroundLevel) meta[@"sceneBackgroundLevel"] = self.pendingBackgroundLevel;
    if (self.pendingPlaybackRate) meta[@"playbackRate"] = self.pendingPlaybackRate;
    if (asNew) {
        [meta removeObjectsForKeys:@[@"sceneNarrationPath", @"sceneBackgroundPath",
                                     @"sceneBackgroundLevel"]];
        NSString *baseTitle = [meta[@"title"] isKindOfClass:NSString.class] &&
            [meta[@"title"] length] > 0 ? meta[@"title"]
            : (self.entry.preview.length > 0 ? self.entry.preview : self.entry.prompt);
        if (baseTitle.length > 0) {
            meta[@"title"] = [NSString stringWithFormat:
                NSLocalizedString(@"EZTTSEdit.EditedTitleFormat", nil), baseTitle];
        }
    }
    return meta;
}

- (void)finishSaveWithError:(NSError *)error {
    self.saveInProgress = NO;
    [self.exportSpinner stopAnimating];
    [self refreshSaveUI];
    if (error) {
        self.exitAfterSave = NO;
        __weak typeof(self) weakSelf = self;
        [self presentChoiceCardWithTitle:NSLocalizedString(@"EZTTSEdit.CouldnTSaveEdits", nil)
                                 message:error.localizedDescription
                                 buttons:@[
            @{@"title": NSLocalizedString(@"EZTTSEdit.OK", nil), @"primary": @YES,
              @"handler": ^{ (void)weakSelf; }},
        ]];
        return;
    }
    // Brief "Saved" pill where the unsaved pill sat.
    self.unsavedLabel.text = NSLocalizedString(@"EZSounds.Saved", nil);
    self.unsavedLabel.hidden = NO;
    [self.savedFeedbackTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.savedFeedbackTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:NO
        block:^(NSTimer *timer) {
            weakSelf.savedFeedbackTimer = nil;
            [weakSelf refreshSaveUI];
        }];
    [self.view setNeedsLayout];
    if (self.exitAfterSave) {
        self.exitAfterSave = NO;
        [self leaveEditor];
    }
}

/// Commit the draft as a brand-new library entry and keep editing
/// THAT entry; the original is untouched.
- (void)performSaveAsNew {
    NSData *data = [NSData dataWithContentsOfURL:self.audioURL];
    if (!data.length) {
        [self finishSaveWithError:[self errorWithCode:-45
            message:NSLocalizedString(@"EZTTSEdit.ThatClipSAudioFileCould", nil)]];
        return;
    }
    self.saveInProgress = YES;
    [self refreshSaveUI];
    [self.exportSpinner startAnimating];
    NSString *ext = self.audioURL.pathExtension.length > 0 ? self.audioURL.pathExtension : @"m4a";
    NSDictionary<NSString *, id> *metadata = [self metadataForSaveAsNew:YES];
    __weak typeof(self) weakSelf = self;
    if (self.soundEntry) {
        [[EZSoundLibraryManager sharedManager] saveAudioData:data
                                                      prompt:self.entry.prompt ?: @""
                                                    provider:self.entry.provider ?: @"import"
                                                       model:self.entry.model
                                                   extension:ext
                                                    metadata:metadata
                                                  completion:^(EZSoundManifestEntry *saved, NSError *error) {
            if (!saved) { [weakSelf finishSaveWithError:error]; return; }
            [weakSelf deleteDraft]; // under the original's uuid, before the swap
            weakSelf.soundEntry = saved;
            weakSelf.entry = [weakSelf mirrorEntryForSoundEntry:saved];
            weakSelf.originalAudioURL =
                [[EZSoundLibraryManager sharedManager] absoluteURLForEntry:saved];
            [weakSelf adoptSavedAudio];
        }];
        return;
    }
    [[EZTTSLibraryManager sharedManager] saveAudioData:data
                                                prompt:self.entry.prompt ?: @""
                                             voiceName:self.entry.voiceName
                                               voiceID:self.entry.voiceID
                                              provider:self.entry.provider ?: @"import"
                                                 model:self.entry.model
                                             extension:ext
                                              metadata:metadata
                                            completion:^(EZTTSManifestEntry *saved, NSError *error) {
        if (!saved) { [weakSelf finishSaveWithError:error]; return; }
        [weakSelf deleteDraft]; // under the original's uuid, before the swap
        weakSelf.entry = saved;
        weakSelf.originalAudioURL =
            [[EZTTSLibraryManager sharedManager] absoluteURLForEntry:saved];
        [weakSelf adoptSavedAudio];
    }];
}

/// Commit the draft over the original entry (same position, title,
/// favorite). The pre-edit undo snapshots stay, so even an overwrite
/// can be walked back from the editor.
- (void)performOverwriteOriginal {
    NSData *data = [NSData dataWithContentsOfURL:self.audioURL];
    if (!data.length) {
        [self finishSaveWithError:[self errorWithCode:-46
            message:NSLocalizedString(@"EZTTSEdit.ThatClipSAudioFileCould", nil)]];
        return;
    }
    self.saveInProgress = YES;
    [self refreshSaveUI];
    [self.exportSpinner startAnimating];
    NSString *ext = self.audioURL.pathExtension.length > 0 ? self.audioURL.pathExtension : @"m4a";
    __weak typeof(self) weakSelf = self;
    void (^applyPendingMetadata)(void) = ^{
        // Staged metadata lands only now, with the audio it describes.
        if (weakSelf.pendingBackgroundLevel && !weakSelf.soundEntry) {
            [[EZTTSLibraryManager sharedManager]
                setSceneBackgroundLevel:weakSelf.pendingBackgroundLevel.floatValue
                           forClipUUID:weakSelf.entry.uuid completion:nil];
        }
        if (weakSelf.pendingPlaybackRate) {
            [weakSelf persistPlaybackRateNow:weakSelf.pendingPlaybackRate.floatValue];
        }
    };
    if (self.soundEntry) {
        [[EZSoundLibraryManager sharedManager] replaceAudioForSoundUUID:self.soundEntry.uuid
                                                                 withData:data
                                                                extension:ext
                                                               completion:^(EZSoundManifestEntry *updated, NSError *error) {
            if (!updated) { [weakSelf finishSaveWithError:error]; return; }
            weakSelf.soundEntry = updated;
            weakSelf.entry = [weakSelf mirrorEntryForSoundEntry:updated];
            weakSelf.originalAudioURL =
                [[EZSoundLibraryManager sharedManager] absoluteURLForEntry:updated];
            applyPendingMetadata();
            [weakSelf adoptSavedAudio];
        }];
        return;
    }
    [[EZTTSLibraryManager sharedManager] replaceAudioForClipUUID:self.entry.uuid
                                                          withData:data
                                                         extension:ext
                                                        completion:^(EZTTSManifestEntry *updated, NSError *error) {
        if (!updated) { [weakSelf finishSaveWithError:error]; return; }
        weakSelf.entry = updated;
        weakSelf.originalAudioURL =
            [[EZTTSLibraryManager sharedManager] absoluteURLForEntry:updated];
        applyPendingMetadata();
        [weakSelf adoptSavedAudio];
    }];
}

/// After either save: the saved file is the new original, the draft
/// and staged metadata are gone, and the editor is clean.
- (void)adoptSavedAudio {
    [self deleteDraft];
    self.audioURL = self.originalAudioURL;
    self.hasUnsavedEdits = NO;
    self.pendingBackgroundLevel = nil;
    self.pendingPlaybackRate = nil;
    self.clipEditGeneration++;
    [self.previewPlayer stop];
    self.previewPlayer = nil;
    [self stopPlaybackTimer];
    [self loadWaveform];
    [self refreshUndoRedoButtons];
    [self updatePlayhead];
    [self refreshTransportBar];
    [self finishSaveWithError:nil];
}

/// Throw the draft (and its undo/redo trail) away and return to the
/// original. Only ever reached from the discard confirmation.
- (void)discardUnsavedEdits {
    [self deleteDraft];
    NSURL *undoDir = [self undoDirectoryURLCreating:NO];
    if (undoDir) [[NSFileManager defaultManager] removeItemAtURL:undoDir error:nil];
    self.audioURL = self.originalAudioURL;
    self.hasUnsavedEdits = NO;
    self.pendingBackgroundLevel = nil;
    self.pendingPlaybackRate = nil;
    self.clipEditGeneration++;
    NSData *originalData = self.originalAudioURL
        ? [NSData dataWithContentsOfURL:self.originalAudioURL] : nil;
    self.entry = [self workingEntryForAudioURL:self.originalAudioURL
                                    dataLength:originalData.length];
    [self.previewPlayer stop];
    self.previewPlayer = nil;
    [self stopPlaybackTimer];
    [self loadWaveform];
    [self refreshUndoRedoButtons];
    [self updatePlayhead];
    [self refreshTransportBar];
    [self refreshSaveUI];
}

- (void)leaveEditor {
    if (self.navigationController.viewControllers.count > 1) {
        [self.navigationController popViewControllerAnimated:YES];
    } else if (self.presentingViewController) {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

/// Back button: leaving with unsaved edits asks first, in the app's
/// own styled card — Keep Editing, Save (either kind, then leave), or
/// Discard. The draft is on disk either way, so even a force-quit
/// here recovers the edits next open; Discard is the only way they die.
- (void)backTapped:(id)sender {
    if (self.overdubRecorder.isRecording) [self stopOverdubRecording];
    if (!self.hasUnsavedEdits) {
        [self leaveEditor];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [self presentChoiceCardWithTitle:NSLocalizedString(@"EZTTSEdit.UnsavedEdits", nil)
                             message:NSLocalizedString(@"EZTTSEdit.UnsavedEditsMessage", nil)
                             buttons:@[
        @{@"title": NSLocalizedString(@"EZFileExplorer.Editor.KeepEditing", nil),
          @"primary": @YES, @"handler": ^{ (void)weakSelf; }},
        @{@"title": NSLocalizedString(@"EZTTSLib.Save", nil),
          @"handler": ^{
              weakSelf.exitAfterSave = YES;
              [weakSelf saveTapped:nil];
          }},
        @{@"title": NSLocalizedString(@"EZFileExplorer.Editor.Discard", nil),
          @"destructive": @YES,
          @"handler": ^{
              [weakSelf discardUnsavedEdits];
              [weakSelf leaveEditor];
          }},
    ]];
}

#pragma mark - Styled choice card

/// Dim + card + full-width buttons in the editor's gold-on-navy
/// language. Buttons: dictionaries of title / primary / destructive /
/// handler. Tapping the dim cancels (no handler runs).
- (void)presentChoiceCardWithTitle:(NSString *)title
                           message:(nullable NSString *)message
                           buttons:(NSArray<NSDictionary *> *)buttons {
    [self dismissChoiceCard];
    NSMutableArray<void (^)(void)> *handlers = [NSMutableArray array];
    for (NSDictionary *button in buttons) {
        void (^handler)(void) = button[@"handler"];
        [handlers addObject:handler ?: ^{ }];
    }
    self.choiceHandlers = handlers;

    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    [overlay addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(choiceOverlayTapped:)]];
    self.choiceOverlay = overlay;

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [EZTheme cardColor];
    card.layer.cornerRadius = 18;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [EZEditElectricBlue() colorWithAlphaComponent:0.35].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:card];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    titleLabel.textColor = [EZTheme primaryTextColor];
    titleLabel.textAlignment = NSTextAlignmentCenter;
    titleLabel.numberOfLines = 0;
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:titleLabel];

    UILabel *messageLabel = [[UILabel alloc] init];
    messageLabel.text = message;
    messageLabel.font = [UIFont systemFontOfSize:14];
    messageLabel.textColor = [EZTheme secondaryTextColor];
    messageLabel.textAlignment = NSTextAlignmentCenter;
    messageLabel.numberOfLines = 0;
    messageLabel.hidden = message.length == 0;
    messageLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:messageLabel];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:stack];

    [buttons enumerateObjectsUsingBlock:^(NSDictionary *spec, NSUInteger idx, BOOL *stop) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.tag = (NSInteger)idx;
        BOOL primary = [spec[@"primary"] boolValue];
        BOOL destructive = [spec[@"destructive"] boolValue];
        UIButtonConfiguration *config = primary
            ? [UIButtonConfiguration filledButtonConfiguration]
            : [UIButtonConfiguration tintedButtonConfiguration];
        config.title = spec[@"title"];
        config.cornerStyle = UIButtonConfigurationCornerStyleLarge;
        config.contentInsets = NSDirectionalEdgeInsetsMake(12, 16, 12, 16);
        UIColor *accent = destructive ? [UIColor systemRedColor] : EZEditElectricBlue();
        config.baseBackgroundColor = primary ? accent
            : [accent colorWithAlphaComponent:0.16];
        config.baseForegroundColor = primary ? [UIColor blackColor] : accent;
        button.configuration = config;
        button.titleLabel.numberOfLines = 0;
        button.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
        button.titleLabel.textAlignment = NSTextAlignmentCenter;
        [button addTarget:self action:@selector(choiceButtonTapped:)
         forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:button];
    }];

    NSLayoutConstraint *cardWidth =
        [card.widthAnchor constraintEqualToConstant:340];
    cardWidth.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        cardWidth,
        [card.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:overlay.leadingAnchor constant:28],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:overlay.trailingAnchor constant:-28],
        [card.widthAnchor constraintLessThanOrEqualToConstant:380],
        [titleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:20],
        [titleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [titleLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [messageLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor
                                               constant:message.length > 0 ? 8 : 0],
        [messageLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [messageLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [stack.topAnchor constraintEqualToAnchor:messageLabel.bottomAnchor constant:18],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20],
    ]];

    overlay.alpha = 0;
    [self.view addSubview:overlay];
    [UIView animateWithDuration:0.2 animations:^{ overlay.alpha = 1; }];
}
- (void)dismissChoiceCard {
    [self.choiceOverlay removeFromSuperview];
    self.choiceOverlay = nil;
    self.choiceHandlers = nil;
}
- (void)choiceOverlayTapped:(UITapGestureRecognizer *)gesture {
    if (gesture.view == self.choiceOverlay &&
        [gesture locationInView:self.choiceOverlay].y >= 0 &&
        gesture.view.subviews.count > 0 &&
        !CGRectContainsPoint(gesture.view.subviews.firstObject.frame,
                             [gesture locationInView:self.choiceOverlay])) {
        self.exitAfterSave = NO;
        [self dismissChoiceCard];
    }
}
- (void)choiceButtonTapped:(UIButton *)button {
    void (^handler)(void) = button.tag < (NSInteger)self.choiceHandlers.count
        ? self.choiceHandlers[button.tag] : nil;
    [self dismissChoiceCard];
    if (handler) handler();
}

#pragma mark - Undo / Redo (draft edits)

/// On-disk undo/redo history for this clip: the audio as it was before
/// each draft edit (undo- snapshots, oldest first) and the audio Undo
/// stepped away from (redo- snapshots, so Redo can step back into it),
/// kept in a subfolder of the host library's root (both libraries index
/// by manifest, so the extra folder is invisible to them). Survives
/// leaving the editor; each stack is capped at kEZClipUndoMaxSnapshots.
/// Any fresh edit clears the redo stack.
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
- (NSArray<NSURL *> *)snapshotURLsWithPrefix:(NSString *)prefix {
    NSURL *dir = [self undoDirectoryURLCreating:NO];
    if (!dir) return @[];
    NSArray<NSURL *> *files = [[NSFileManager defaultManager]
        contentsOfDirectoryAtURL:dir
      includingPropertiesForKeys:@[NSURLContentModificationDateKey]
                         options:0
                           error:nil];
    NSMutableArray<NSURL *> *snapshots = [NSMutableArray array];
    for (NSURL *file in files) {
        if ([file.lastPathComponent hasPrefix:prefix]) [snapshots addObject:file];
    }
    [snapshots sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        NSDate *da = nil, *db = nil;
        [a getResourceValue:&da forKey:NSURLContentModificationDateKey error:nil];
        [b getResourceValue:&db forKey:NSURLContentModificationDateKey error:nil];
        NSComparisonResult byDate =
            [(da ?: [NSDate distantPast]) compare:(db ?: [NSDate distantPast])];
        if (byDate != NSOrderedSame) return byDate;
        // Names start with the millisecond timestamp, so they break
        // same-moment ties in the order the snapshots were taken.
        return [a.lastPathComponent compare:b.lastPathComponent];
    }];
    return snapshots;
}
- (NSArray<NSURL *> *)undoSnapshotURLs {
    return [self snapshotURLsWithPrefix:@"undo-"];
}
- (NSArray<NSURL *> *)redoSnapshotURLs {
    return [self snapshotURLsWithPrefix:@"redo-"];
}
/// Snapshots the current working audio onto the named stack and
/// returns the snapshot file (nil if it could not be written), so a
/// failed Undo/Redo can take its own snapshot back off the stack.
- (NSURL *)snapshotCurrentAudioWithPrefix:(NSString *)prefix {
    NSURL *dir = [self undoDirectoryURLCreating:YES];
    NSData *data = self.audioURL ? [NSData dataWithContentsOfURL:self.audioURL] : nil;
    if (!dir || !data) {
        EZLogf(EZLogLevelWarning, @"TTSLibrary", @"%@snapshot skipped: current audio unreadable.", prefix);
        return nil;
    }
    NSString *ext = self.audioURL.pathExtension.length > 0 ? self.audioURL.pathExtension : @"m4a";
    NSString *name = [NSString stringWithFormat:@"%@%lld-%@.%@", prefix,
                      (long long)([NSDate date].timeIntervalSince1970 * 1000.0),
                      [[NSUUID UUID].UUIDString substringToIndex:8], ext];
    NSURL *snapshotURL = [dir URLByAppendingPathComponent:name];
    if (![data writeToURL:snapshotURL atomically:YES]) {
        EZLogf(EZLogLevelWarning, @"TTSLibrary", @"%@snapshot failed to write.", prefix);
        return nil;
    }
    NSArray<NSURL *> *snapshots = [self snapshotURLsWithPrefix:prefix];
    while (snapshots.count > kEZClipUndoMaxSnapshots) {
        [[NSFileManager defaultManager] removeItemAtURL:snapshots.firstObject error:nil];
        snapshots = [snapshots subarrayWithRange:NSMakeRange(1, snapshots.count - 1)];
    }
    return snapshotURL;
}
- (void)snapshotCurrentAudioForUndo {
    [self snapshotCurrentAudioWithPrefix:@"undo-"];
}
- (void)clearRedoSnapshots {
    for (NSURL *file in [self redoSnapshotURLs]) {
        [[NSFileManager defaultManager] removeItemAtURL:file error:nil];
    }
}
- (void)refreshUndoRedoButtons {
    self.undoButtonItem.enabled = [self undoSnapshotURLs].count > 0;
    self.redoButtonItem.enabled = [self redoSnapshotURLs].count > 0;
}
/// Shared Undo/Redo step: snapshot the current audio onto the opposite
/// stack, then land the newest snapshot from this stack. On failure
/// the opposite snapshot comes back off and this stack is untouched,
/// so the button can simply be tapped again.
- (void)stepToLatestSnapshotFromUndoStack:(BOOL)fromUndoStack {
    if (self.overdubRecorder.isRecording) return;
    NSArray<NSURL *> *snapshots = fromUndoStack ? [self undoSnapshotURLs]
                                                : [self redoSnapshotURLs];
    NSURL *latest = snapshots.lastObject;
    if (!latest) { [self refreshUndoRedoButtons]; return; }
    NSData *data = [NSData dataWithContentsOfURL:latest];
    if (!data) {
        [[NSFileManager defaultManager] removeItemAtURL:latest error:nil];
        [self refreshUndoRedoButtons];
        return;
    }
    NSURL *oppositeSnapshot =
        [self snapshotCurrentAudioWithPrefix:fromUndoStack ? @"redo-" : @"undo-"];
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
        if (!error) {
            [[NSFileManager defaultManager] removeItemAtURL:latest error:nil];
        } else if (oppositeSnapshot) {
            [[NSFileManager defaultManager] removeItemAtURL:oppositeSnapshot error:nil];
        }
        self.speedSlider.enabled = YES;
        self.backgroundLevelSlider.enabled = YES;
        [self endExportUIWithEntry:entry error:error];
    }];
}
- (void)handleUndoTapped {
    [self stepToLatestSnapshotFromUndoStack:YES];
}
- (void)handleRedoTapped {
    [self stepToLatestSnapshotFromUndoStack:NO];
}

/// Stages the legacy playback-rate metadata ("playbackRate") with the
/// draft while edits are unsaved — it lands on Save, and Discard drops
/// it with the audio it describes. With a clean editor there is no
/// draft to stage into, so it persists immediately as before.
- (void)persistPlaybackRate:(float)rate {
    if (self.hasUnsavedEdits) {
        self.pendingPlaybackRate = @(rate);
        return;
    }
    [self persistPlaybackRateNow:rate];
}

/// Persists the legacy playback-rate metadata ("playbackRate"). The editor
/// now bakes speed into the audio itself (see handleSpeedApplyTapped)
/// and keeps this cleared to 1.0 so list playback never applies a rate
/// twice; the managers still honor it for clips saved before the bake.
- (void)persistPlaybackRateNow:(float)rate {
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
    self.exportButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                                                               style:UIBarButtonItemStylePlain
                                                                              target:self
                                                                              action:@selector(exportTapped:)];
    self.exportButtonItem.accessibilityLabel = NSLocalizedString(@"EZTTSEdit.ExportClip", nil);
    self.exportButtonItem.tintColor = EZEditElectricBlue();
    // Save is the only way edits reach the library; it stays disabled
    // until the draft differs from the original.
    self.saveButtonItem = [[UIBarButtonItem alloc] initWithTitle:NSLocalizedString(@"EZTTSLib.Save", nil)
                                                           style:UIBarButtonItemStyleDone
                                                          target:self
                                                          action:@selector(saveTapped:)];
    self.saveButtonItem.tintColor = EZEditElectricBlue();
    self.navigationItem.rightBarButtonItems = @[self.saveButtonItem, self.exportButtonItem];
    self.navigationItem.standardAppearance = [EZTheme navigationBarAppearance];
    self.navigationItem.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    self.navigationController.navigationBar.tintColor = [EZTheme goldColor];
    // Custom back button (instead of the system one) so leaving with
    // unsaved edits can ask Keep Editing / Save / Discard first. The
    // edge-swipe pop is already disabled in viewWillAppear.
    self.navigationItem.hidesBackButton = YES;
    UIBarButtonItem *backButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"chevron.left"
                              withConfiguration:[UIImageSymbolConfiguration
                                  configurationWithPointSize:17 weight:UIImageSymbolWeightSemibold]]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(backTapped:)];
    backButtonItem.accessibilityLabel = NSLocalizedString(@"EZTutorial.Back", nil);
    backButtonItem.tintColor = EZEditElectricBlue();
    self.undoButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"arrow.uturn.backward"]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(handleUndoTapped)];
    self.undoButtonItem.accessibilityLabel = NSLocalizedString(@"EZTTSEdit.UndoLastEdit", nil);
    self.redoButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"arrow.uturn.forward"]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(handleRedoTapped)];
    self.redoButtonItem.accessibilityLabel = NSLocalizedString(@"EZTTSEdit.RedoLastEdit", nil);
    self.navigationItem.leftBarButtonItems = @[backButtonItem, self.undoButtonItem, self.redoButtonItem];
    [self refreshUndoRedoButtons];

    // "Unsaved edits" pill floating over the bottom of the editor
    // while the draft is dirty (also how a recovered draft announces
    // itself on open); flips to "Saved" briefly after a save.
    self.unsavedLabel = [[UILabel alloc] init];
    self.unsavedLabel.text = NSLocalizedString(@"EZTTSEdit.UnsavedEdits", nil);
    self.unsavedLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.unsavedLabel.textColor = [UIColor blackColor];
    self.unsavedLabel.textAlignment = NSTextAlignmentCenter;
    self.unsavedLabel.backgroundColor = EZEditElectricBlue();
    self.unsavedLabel.layer.cornerRadius = 14;
    self.unsavedLabel.layer.masksToBounds = YES;
    self.unsavedLabel.userInteractionEnabled = NO;
    self.unsavedLabel.hidden = YES;
    [self.view addSubview:self.unsavedLabel];
    if (self.hasUnsavedEdits) {
        // Recovered draft: duration/size on screen describe the draft,
        // not the untouched original in the library.
        NSData *draftData = [NSData dataWithContentsOfURL:self.audioURL];
        self.entry = [self workingEntryForAudioURL:self.audioURL
                                        dataLength:draftData.length];
    }
    [self refreshSaveUI];

    // Waveform sits directly under the prompt text now — it's the most important thing
    // on this screen, so it gets first billing.
    [self setupWaveformSection];
    if ([self hasEditableBackgroundAudio]) [self setupBackgroundAudioSection];
    [self setupSpeedSection];
    if (!self.soundEntry) [self setupVoiceSection];
    [self loadOverdubDraft];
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
    [self.effectPreviewDebounceTimer invalidate];
    self.effectPreviewDebounceTimer = nil;
    self.effectPreviewGeneration++;
    if (self.overdubRecorder.isRecording) [self stopOverdubRecording];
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
/// Export gate, same rule as every other export surface (library
/// swipe, file explorer): edited audio needs a purchase, an unedited
/// TTS clip is free up to 15 seconds and needs a purchase past that,
/// and sounds need a purchase. The server decides; editing and
/// preview stay free.
- (void)exportTapped:(id)sender {
    BOOL edited = self.hasUnsavedEdits ||
        [EZEntitlementManager exportEntryIsEditedWithMetadata:self.entry.metadata
                                                     provider:self.entry.provider
                                                         uuid:self.entry.uuid
                                               libraryRootURL:[self hostLibraryRootURL]];
    // Measure what would actually export (the draft when unsaved),
    // not the original entry's duration.
    double duration = self.entry.duration;
    if (self.audioURL) {
        double measured = CMTimeGetSeconds(
            [AVURLAsset URLAssetWithURL:self.audioURL options:nil].duration);
        if (isfinite(measured) && measured > 0) duration = measured;
    }
    NSString *message = edited
        ? NSLocalizedString(@"EZPurchaseGate.EditedExportMessage", nil)
        : (self.soundEntry
            ? NSLocalizedString(@"EZPurchaseGate.SoundExportMessage", nil)
            : NSLocalizedString(@"EZPurchaseGate.LongTTSExportMessage", nil));
    __weak typeof(self) weakSelf = self;
    [[EZEntitlementManager shared]
        requireExportGateForKind:(self.soundEntry ? EZExportKindSound
                                                   : EZExportKindTTS)
                          edited:edited
                 durationSeconds:duration
                       presenter:self
                         message:message
                     featureName:NSLocalizedString(@"EZAudioEditor.Title", nil)
                         proceed:^{
        [weakSelf exportTappedNow];
    }];
}

- (void)exportTappedNow {
    // Export what you hear: with unsaved edits that is the draft,
    // copied out under the clip's own filename (never "draft.caf").
    // Exporting does not save — the draft stays unsaved.
    NSURL *exportURL = nil;
    if (self.hasUnsavedEdits) {
        NSString *name = self.entry.filename.length > 0
            ? [self.entry.filename.stringByDeletingPathExtension
                  stringByAppendingPathExtension:self.audioURL.pathExtension ?: @"m4a"]
            : self.audioURL.lastPathComponent;
        NSURL *tempURL = [NSURL fileURLWithPath:
            [NSTemporaryDirectory() stringByAppendingPathComponent:name]];
        [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
        if ([[NSFileManager defaultManager] copyItemAtURL:self.audioURL
                                                    toURL:tempURL error:nil]) {
            exportURL = tempURL;
        }
    } else {
        exportURL = self.soundEntry
            ? [[EZSoundLibraryManager sharedManager] exportURLForSoundWithUUID:self.soundEntry.uuid]
            : [[EZTTSLibraryManager sharedManager] exportURLForClipWithUUID:self.entry.uuid];
    }
    if (!exportURL) {
        [self presentErrorAlert:[self errorWithCode:-43 message:NSLocalizedString(@"EZTTSEdit.ThatClipSAudioFileCould", nil)] title:NSLocalizedString(@"EZTTSEdit.CouldnTExportClip", nil)];
        return;
    }
    UIActivityViewController *activityVC = [[UIActivityViewController alloc] initWithActivityItems:@[exportURL]
                                                                             applicationActivities:nil];
    // Required on iPad — presented as a popover there, anchored to the bar button.
    if (activityVC.popoverPresentationController) {
        activityVC.popoverPresentationController.barButtonItem = self.exportButtonItem;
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

    // Cut/Paste/Delete work on the region between the start/end
    // markers: Delete is the opposite of Trim (the marked region goes,
    // the rest joins), Cut is Delete plus keeping the region on the
    // clipboard, and Paste inserts the cut audio at the start marker.
    self.cutButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Cut", nil) systemImage:@"scissors" color:[UIColor systemPurpleColor]];
    self.cutButton.accessibilityHint = NSLocalizedString(@"EZTTSEdit.CutHint", nil);
    [self.cutButton addTarget:self action:@selector(handleCutTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.cutButton];

    self.pasteButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Paste", nil) systemImage:@"doc.on.clipboard" color:[UIColor systemGreenColor]];
    self.pasteButton.accessibilityHint = NSLocalizedString(@"EZTTSEdit.PasteHint", nil);
    [self.pasteButton addTarget:self action:@selector(handlePasteTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.pasteButton];

    self.deleteRegionButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.DeleteRegion", nil) systemImage:@"trash.fill" color:[UIColor systemRedColor]];
    self.deleteRegionButton.accessibilityHint = NSLocalizedString(@"EZTTSEdit.DeleteRegionHint", nil);
    [self.deleteRegionButton addTarget:self action:@selector(handleDeleteRegionTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.scrollView addSubview:self.deleteRegionButton];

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
    self.effectPreviewGeneration++;
    // Until a precise punch-in time is typed, it follows the start
    // marker, so dragging the marker is the quick way to set it.
    if (self.selectedEffect == EZEffectKindOverdub &&
        !self.overdubPunchInEdited && !self.overdubRecorder.isRecording) {
        self.overdubPunchInTime = self.entry.duration * selector.startFraction;
        [self refreshOverdubPanelUI];
    }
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
    if (self.overdubRecorder.isRecording) return; // pausing would break take alignment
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
    if (self.overdubRecorder.isRecording) {
        // The clip ending does not end the take: playback parks at
        // the clip end and recording keeps going until Stop, the
        // punch-out time, or the take cap.
        if (player.isPlaying &&
            player.currentTime >= player.duration - lookahead) {
            [player pause];
            player.currentTime = player.duration;
        }
        [self updatePlayhead];
        [self refreshTransportBar];
        return;
    }
    if (self.previewPlaysToEnd && player.isPlaying) {
        if (player.currentTime >= player.duration - lookahead) {
            [player pause];
            player.currentTime = player.duration;
            [self stopPlaybackTimer];
        }
        [self updatePlayhead];
        [self refreshTransportBar];
        return;
    }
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
    // Cut/Delete need something left outside the markers to join —
    // deleting the whole clip would leave nothing. Paste only needs
    // cut audio waiting on the clipboard, whatever the markers span.
    BOOL canRemoveRegion = hasSelection && [self hasPartialSelection];
    self.cutButton.hidden = !canRemoveRegion;
    self.deleteRegionButton.hidden = !canRemoveRegion;
    self.pasteButton.hidden = ![self hasCutAudioOnClipboard];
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
    self.backgroundSectionLabel.text = NSLocalizedString(@"EZTTSEdit.BackgroundAudio", nil);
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
            slider.enabled = YES; [self.exportSpinner stopAnimating];
            if (replaceError) { [self presentErrorAlert:replaceError title:NSLocalizedString(@"EZTTSEdit.CouldnTUpdateBackgroundAudio", nil)]; return; }
            // The remix is a draft edit like any other: the level is
            // staged with it and only persists on Save.
            self.pendingBackgroundLevel = @(slider.value);
            if (entry) self.entry = entry;
            [self.previewPlayer stop]; self.previewPlayer = nil; [self stopPlaybackTimer]; [self loadWaveform]; [self refreshUndoRedoButtons]; [self updatePlayhead]; [self refreshTransportBar];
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


#pragma mark - Cut / Paste / Delete Region (the marked region is removed
#pragma mark   and the audio on both sides joins — the opposite of Trim)

/// Cut audio lives in Documents so Paste works in another clip and
/// after relaunch, not just in the editor session that cut it.
- (NSURL *)cutAudioClipboardURL {
    NSURL *documents = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory
                                                               inDomains:NSUserDomainMask].firstObject;
    NSURL *folder = [documents URLByAppendingPathComponent:@"EZAudioClipboard" isDirectory:YES];
    return [folder URLByAppendingPathComponent:@"cut.m4a"];
}

- (BOOL)hasCutAudioOnClipboard {
    NSURL *url = [self cutAudioClipboardURL];
    return url && [[NSFileManager defaultManager] fileExistsAtPath:url.path];
}

/// Markers after a region edit: a small selection straddling the join
/// point (or the pasted region), so playback previews exactly where
/// the edit landed.
- (void)setPendingSelectionStart:(CGFloat)start end:(CGFloat)end {
    self.pendingSelectionStart = MAX(0.0, MIN(1.0, start));
    self.pendingSelectionEnd = MAX(0.0, MIN(1.0, end));
    if (self.pendingSelectionEnd - self.pendingSelectionStart < 0.02) {
        self.pendingSelectionEnd = MIN(1.0, self.pendingSelectionStart + 0.02);
        self.pendingSelectionStart = MAX(0.0, self.pendingSelectionEnd - 0.02);
    }
    self.hasPendingSelectionAfterEdit = YES;
}

- (void)handleDeleteRegionTapped {
    CGFloat start = self.rangeSelector.startFraction;
    CGFloat end = self.rangeSelector.endFraction;
    NSTimeInterval duration = self.entry.duration;
    NSTimeInterval remaining = duration * (1.0 - (end - start));
    if (duration <= 0 || remaining <= 0) return;
    CGFloat join = (CGFloat)((duration * start) / remaining);
    [self setPendingSelectionStart:join end:join];
    [self beginExportUI];
    [self deleteRegionStartFraction:start endFraction:end completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        [self endExportUIWithEntry:newEntry error:error];
    }];
}

- (void)handleCutTapped {
    CGFloat start = self.rangeSelector.startFraction;
    CGFloat end = self.rangeSelector.endFraction;
    NSTimeInterval duration = self.entry.duration;
    NSTimeInterval remaining = duration * (1.0 - (end - start));
    if (duration <= 0 || remaining <= 0) return;
    CGFloat join = (CGFloat)((duration * start) / remaining);
    [self setPendingSelectionStart:join end:join];
    [self beginExportUI];
    // Clipboard first: if saving the cut region fails, the clip is
    // untouched instead of losing the region to a failed cut.
    [self exportSelectionToClipboardStartFraction:start endFraction:end completion:^(NSError * _Nullable error) {
        if (error) {
            [self endExportUIWithEntry:nil error:error];
            return;
        }
        [self deleteRegionStartFraction:start endFraction:end completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable deleteError) {
            [self endExportUIWithEntry:newEntry error:deleteError];
        }];
    }];
}

- (void)exportSelectionToClipboardStartFraction:(CGFloat)startFraction
                                    endFraction:(CGFloat)endFraction
                                     completion:(void (^)(NSError * _Nullable))completion
{
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.audioURL options:nil];
    AVAssetTrack *sourceTrack = [[asset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    if (!sourceTrack) {
        completion([self errorWithCode:-1 message:NSLocalizedString(@"EZTTSEdit.NoAudioTrackFoundInThe", nil)]);
        return;
    }
    CMTime totalDuration = asset.duration;
    int32_t timescale = sourceTrack.naturalTimeScale > 0 ? sourceTrack.naturalTimeScale : 44100;
    CMTime startTime = CMTimeMakeWithSeconds(CMTimeGetSeconds(totalDuration) * startFraction, timescale);
    CMTime endTime = CMTimeMakeWithSeconds(CMTimeGetSeconds(totalDuration) * endFraction, timescale);

    NSURL *clipboardURL = [self cutAudioClipboardURL];
    NSURL *tempURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"cut_%@.m4a", NSUUID.UUID.UUIDString]]];
    AVAssetExportSession *exportSession = [[AVAssetExportSession alloc] initWithAsset:asset
                                                                             presetName:AVAssetExportPresetAppleM4A];
    exportSession.outputURL = tempURL;
    exportSession.outputFileType = AVFileTypeAppleM4A;
    exportSession.timeRange = CMTimeRangeMake(startTime, CMTimeSubtract(endTime, startTime));
    [exportSession exportAsynchronouslyWithCompletionHandler:^{
        NSError *error = exportSession.error;
        if (exportSession.status == AVAssetExportSessionStatusCompleted && !error) {
            NSFileManager *files = [NSFileManager defaultManager];
            [files createDirectoryAtURL:clipboardURL.URLByDeletingLastPathComponent
            withIntermediateDirectories:YES attributes:nil error:&error];
            if (!error) {
                [files removeItemAtURL:clipboardURL error:nil];
                [files moveItemAtURL:tempURL toURL:clipboardURL error:&error];
            }
            if (!error) {
                // Also hand the audio to the system pasteboard so it
                // can leave the app; the file above stays the source
                // Paste reads, so a pasteboard change elsewhere can
                // never break Paste here.
                NSData *data = [NSData dataWithContentsOfURL:clipboardURL];
                if (data) {
                    [UIPasteboard.generalPasteboard setData:data
                                         forPasteboardType:UTTypeMPEG4Audio.identifier];
                }
            }
        } else if (!error) {
            error = [self errorWithCode:-40 message:NSLocalizedString(@"EZTTSEdit.CouldntCutThatRegion", nil)];
        }
        [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(error); });
    }];
}

- (void)deleteRegionStartFraction:(CGFloat)startFraction
                      endFraction:(CGFloat)endFraction
                       completion:(void (^)(EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion
{
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.audioURL options:nil];
    AVAssetTrack *sourceTrack = [[asset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    if (!sourceTrack) {
        completion(nil, [self errorWithCode:-1 message:NSLocalizedString(@"EZTTSEdit.NoAudioTrackFoundInThe", nil)]);
        return;
    }
    CMTime totalDuration = asset.duration;
    int32_t timescale = sourceTrack.naturalTimeScale > 0 ? sourceTrack.naturalTimeScale : 44100;
    CMTime startTime = CMTimeMakeWithSeconds(CMTimeGetSeconds(totalDuration) * startFraction, timescale);
    CMTime endTime = CMTimeMakeWithSeconds(CMTimeGetSeconds(totalDuration) * endFraction, timescale);

    AVMutableComposition *composition = [AVMutableComposition composition];
    AVMutableCompositionTrack *compTrack = [composition addMutableTrackWithMediaType:AVMediaTypeAudio
                                                                       preferredTrackID:kCMPersistentTrackID_Invalid];
    NSError *insertError;
    if (CMTimeCompare(startTime, kCMTimeZero) > 0) {
        [compTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, startTime)
                           ofTrack:sourceTrack atTime:kCMTimeZero error:&insertError];
        if (insertError) { completion(nil, insertError); return; }
    }
    CMTime tailDuration = CMTimeSubtract(totalDuration, endTime);
    if (CMTimeCompare(tailDuration, kCMTimeZero) > 0) {
        [compTrack insertTimeRange:CMTimeRangeMake(endTime, tailDuration)
                           ofTrack:sourceTrack atTime:startTime error:&insertError];
        if (insertError) { completion(nil, insertError); return; }
    }
    if (CMTimeCompare(composition.duration, kCMTimeZero) <= 0) {
        completion(nil, [self errorWithCode:-41 message:NSLocalizedString(@"EZTTSEdit.DeletingThatRegionWouldLeaveNothing", nil)]);
        return;
    }
    [self exportComposition:composition completion:completion];
}

- (void)handlePasteTapped {
    NSURL *clipboardURL = [self cutAudioClipboardURL];
    if (![self hasCutAudioOnClipboard]) return;
    AVURLAsset *clipAsset = [AVURLAsset URLAssetWithURL:clipboardURL options:nil];
    NSTimeInterval clipDuration = CMTimeGetSeconds(clipAsset.duration);
    NSTimeInterval duration = self.entry.duration;
    CGFloat start = self.rangeSelector.startFraction;
    if (duration > 0 && clipDuration > 0) {
        NSTimeInterval newDuration = duration + clipDuration;
        [self setPendingSelectionStart:(CGFloat)((duration * start) / newDuration)
                                   end:(CGFloat)((duration * start + clipDuration) / newDuration)];
    }
    [self beginExportUI];
    [self pasteClipboardAtFraction:start completion:^(EZTTSManifestEntry * _Nullable newEntry, NSError * _Nullable error) {
        [self endExportUIWithEntry:newEntry error:error];
    }];
}

/// Inserts the cut audio at the start marker, pushing the audio after
/// it later — nothing is overwritten, and the pasted region ends up
/// selected so it can be previewed, trimmed, or cut again right away.
- (void)pasteClipboardAtFraction:(CGFloat)fraction
                      completion:(void (^)(EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion
{
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.audioURL options:nil];
    AVAssetTrack *sourceTrack = [[asset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    AVURLAsset *clipAsset = [AVURLAsset URLAssetWithURL:[self cutAudioClipboardURL] options:nil];
    AVAssetTrack *clipTrack = [[clipAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    if (!sourceTrack || !clipTrack) {
        completion(nil, [self errorWithCode:-42 message:NSLocalizedString(@"EZTTSEdit.NothingToPasteCutARegionFirst", nil)]);
        return;
    }
    CMTime totalDuration = asset.duration;
    CMTime clipDuration = clipAsset.duration;
    int32_t timescale = sourceTrack.naturalTimeScale > 0 ? sourceTrack.naturalTimeScale : 44100;
    CMTime insertTime = CMTimeMakeWithSeconds(CMTimeGetSeconds(totalDuration) * fraction, timescale);

    AVMutableComposition *composition = [AVMutableComposition composition];
    AVMutableCompositionTrack *compTrack = [composition addMutableTrackWithMediaType:AVMediaTypeAudio
                                                                       preferredTrackID:kCMPersistentTrackID_Invalid];
    NSError *insertError;
    if (CMTimeCompare(insertTime, kCMTimeZero) > 0) {
        [compTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, insertTime)
                           ofTrack:sourceTrack atTime:kCMTimeZero error:&insertError];
        if (insertError) { completion(nil, insertError); return; }
    }
    [compTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, clipDuration)
                       ofTrack:clipTrack atTime:insertTime error:&insertError];
    if (insertError) { completion(nil, insertError); return; }
    CMTime tailDuration = CMTimeSubtract(totalDuration, insertTime);
    if (CMTimeCompare(tailDuration, kCMTimeZero) > 0) {
        [compTrack insertTimeRange:CMTimeRangeMake(insertTime, tailDuration)
                           ofTrack:sourceTrack
                            atTime:CMTimeAdd(insertTime, clipDuration) error:&insertError];
        if (insertError) { completion(nil, insertError); return; }
    }
    [self exportComposition:composition completion:completion];
}

#pragma mark - Normalize (real peak analysis + gain applied only within the selection)

- (void)handleNormalizeTapped {
    // Every edit in this editor lands in the draft (the pre-edit audio
    // is snapshotted for Undo); Save offers Save as New or Overwrite
    // Original — partial selections work exactly like full ones.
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
    self.cutButton.enabled = NO;
    self.pasteButton.enabled = NO;
    self.deleteRegionButton.enabled = NO;
    self.undoButtonItem.enabled = NO;
    self.redoButtonItem.enabled = NO;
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
        self.cutButton.enabled = YES;
        self.pasteButton.enabled = YES;
        self.deleteRegionButton.enabled = YES;
        for (UIButton *chip in self.effectChips) chip.enabled = YES;
        for (UISlider *slider in self.effectSliders) slider.enabled = YES;
        for (UIButton *preset in self.eqPresetButtons) preset.enabled = YES;
        self.overdubRecordButton.enabled = YES;
        self.overdubPunchInButton.enabled = YES;
        self.overdubPunchOutButton.enabled = YES;
        [self refreshOverdubPanelUI];
        self.effectPreviewButton.enabled = YES;
        [self updateEffectApplyEnabled];
        [self.exportSpinner stopAnimating];
        if (error) {
            self.auditionAfterEdit = NO;
            self.resetSelectionAfterEdit = NO;
            self.hasPendingSelectionAfterEdit = NO;
            [self updateActionRowVisibility];
            [self presentErrorAlert:error title:NSLocalizedString(@"EZTTSEdit.CouldnTCompleteThatEdit", nil)];
            [self refreshUndoRedoButtons];
            return;
        }
        // Every edit lands in the draft: sync the screen with the
        // working entry and redraw the waveform. No confirmation —
        // the change is simply there (unsaved until Save), and Undo
        // can walk it back.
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
        if (self.hasPendingSelectionAfterEdit) {
            self.hasPendingSelectionAfterEdit = NO;
            // End first: the start setter clamps against the current end.
            self.rangeSelector.endFraction = self.pendingSelectionEnd;
            self.rangeSelector.startFraction = self.pendingSelectionStart;
            self.dragStartSelectionStart = self.rangeSelector.startFraction;
            self.dragStartSelectionEnd = self.rangeSelector.endFraction;
            [self updateSelectionTimeLabel];
        }
        [self updateActionRowVisibility];
        // The edit replaced the audio file, but previewPlayer still holds
        // the pre-edit audio loaded in memory — resuming it would play
        // the clip without the effect just applied (reverb/echo sounded
        // like they did nothing until leaving the editor). Drop it so
        // the next play loads the edited file.
        [self.previewPlayer stop];
        self.previewPlayer = nil;
        [self stopPlaybackTimer];
        [self loadWaveform];
        [self refreshUndoRedoButtons];
        [self updatePlayhead];
        [self refreshTransportBar];
        if (self.auditionAfterEdit) {
            self.auditionAfterEdit = NO;
            CGFloat auditionFraction = self.rangeSelector.startFraction;
            if (self.overdubAuditionTime >= 0 && self.entry.duration > 0) {
                auditionFraction = MAX(0.0, MIN(1.0,
                    (CGFloat)(self.overdubAuditionTime / self.entry.duration)));
                self.overdubAuditionTime = -1;
            }
            [self startScrubPreviewFromFraction:auditionFraction];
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
    if (self.previewPlayer && !self.overdubRecorder.isRecording) {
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
    if (self.overdubRecorder.isRecording) return;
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
    if (self.overdubRecorder.isRecording) return;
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
        if (self.overdubRecorder.isRecording) {
            // Clip finished under a still-running take; the take
            // continues into the extension until the user stops it.
            [self updatePlayhead];
            [self refreshTransportBar];
            return;
        }
        if (self.previewPlaysToEnd) {
            [self stopPlaybackTimer];
            [self updatePlayhead];
            [self refreshTransportBar];
            return;
        }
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
    self.previewPlaysToEnd = NO;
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

#pragma mark - Effects (chip + one panel at a time; apply inside the markers,
#pragma mark   or whole clip at full span)

/// Tapping a chip opens only that effect's controls in the panel below
/// the chips, with Preview + Apply. Slider moves render a debounced
/// preview of the selection (nothing is baked); Apply renders through
/// the same selection compositing as before and lands in place on the
/// undo stack. Reverse / compressor / overdub have no AVAudioUnit, so
/// they transform the selection buffer directly and composite the same
/// way (partial selection touches only the marked region).
- (void)setupEffectsSection {
    self.effectsSectionLabel = [self sectionHeaderLabel];
    [self updateEffectsSectionLabel];
    [self.scrollView addSubview:self.effectsSectionLabel];

    self.selectedEffect = EZEffectKindNone;
    self.effectSliderValues = [NSMutableDictionary dictionary];
    NSArray<NSDictionary *> *chipSpecs = @[
        @{@"kind": @(EZEffectKindPitch),      @"title": NSLocalizedString(@"EZTTSEdit.Pitch", nil),      @"image": @"waveform",                        @"color": EZEditElectricBlue()},
        @{@"kind": @(EZEffectKindReverb),     @"title": NSLocalizedString(@"EZTTSEdit.Reverb", nil),     @"image": @"circle.dashed",                   @"color": [UIColor systemPurpleColor]},
        @{@"kind": @(EZEffectKindEcho),       @"title": NSLocalizedString(@"EZTTSEdit.Echo", nil),       @"image": @"waveform.path.ecg.rectangle",     @"color": [UIColor systemOrangeColor]},
        @{@"kind": @(EZEffectKindEQ),         @"title": @"EQ",                                            @"image": @"slider.horizontal.3",             @"color": [UIColor systemTealColor]},
        @{@"kind": @(EZEffectKindFilter),     @"title": NSLocalizedString(@"EZTTSEdit.Filter", nil),     @"image": @"line.3.horizontal.decrease.circle", @"color": [UIColor systemIndigoColor]},
        @{@"kind": @(EZEffectKindReverse),    @"title": NSLocalizedString(@"EZTTSEdit.Reverse", nil),    @"image": @"arrow.left.arrow.right",          @"color": [UIColor systemPinkColor]},
        @{@"kind": @(EZEffectKindCompressor), @"title": NSLocalizedString(@"EZTTSEdit.Compressor", nil), @"image": @"arrow.down.right.and.arrow.up.left", @"color": [UIColor systemGreenColor]},
        @{@"kind": @(EZEffectKindOverdub),    @"title": NSLocalizedString(@"EZTTSEdit.Overdub", nil),    @"image": @"mic.fill",                        @"color": [UIColor systemRedColor]},
    ];
    NSMutableArray<UIButton *> *chips = [NSMutableArray array];
    NSMutableArray<UIColor *> *chipColors = [NSMutableArray array];
    for (NSDictionary *spec in chipSpecs) {
        UIButton *chip = [self smallActionButtonWithTitle:spec[@"title"]
                                              systemImage:spec[@"image"]
                                                    color:spec[@"color"]];
        chip.hidden = NO;
        chip.tag = [spec[@"kind"] integerValue];
        [chip addTarget:self action:@selector(handleEffectChipTapped:)
       forControlEvents:UIControlEventTouchUpInside];
        [self.scrollView addSubview:chip];
        [chips addObject:chip];
        [chipColors addObject:spec[@"color"]];
    }
    self.effectChips = chips;
    self.effectChipColors = chipColors;

    self.effectsHintLabel = [[UILabel alloc] init];
    self.effectsHintLabel.font = [UIFont systemFontOfSize:13];
    self.effectsHintLabel.textColor = [UIColor secondaryLabelColor];
    self.effectsHintLabel.numberOfLines = 0;
    self.effectsHintLabel.text = NSLocalizedString(@"EZTTSEdit.TapAnEffectToOpenItsControls", nil);
    [self.scrollView addSubview:self.effectsHintLabel];

    // The one panel every effect shares; configureEffectPanel shows
    // only the rows the selected effect needs.
    self.effectPanel = [[UIView alloc] init];
    self.effectPanel.backgroundColor = [EZTheme cardColor];
    self.effectPanel.layer.cornerRadius = 12;
    self.effectPanel.layer.borderWidth = 1.0;
    self.effectPanel.layer.borderColor = [EZEditElectricBlue() colorWithAlphaComponent:0.35].CGColor;
    self.effectPanel.hidden = YES;
    [self.scrollView addSubview:self.effectPanel];

    self.effectStatusLabel = [[UILabel alloc] init];
    self.effectStatusLabel.font = [UIFont systemFontOfSize:13];
    self.effectStatusLabel.textColor = [UIColor secondaryLabelColor];
    self.effectStatusLabel.numberOfLines = 0;
    [self.effectPanel addSubview:self.effectStatusLabel];

    NSMutableArray<UILabel *> *names = [NSMutableArray array];
    NSMutableArray<UILabel *> *values = [NSMutableArray array];
    NSMutableArray<UISlider *> *sliders = [NSMutableArray array];
    for (NSInteger row = 0; row < 3; row++) {
        UILabel *name = [[UILabel alloc] init];
        name.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        name.numberOfLines = 1;
        [self.effectPanel addSubview:name];
        [names addObject:name];
        UILabel *value = [[UILabel alloc] init];
        value.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
        value.textAlignment = NSTextAlignmentRight;
        value.numberOfLines = 1;
        [self.effectPanel addSubview:value];
        [values addObject:value];
        UISlider *slider = [[UISlider alloc] init];
        slider.tag = row;
        slider.tintColor = EZEditElectricBlue();
        [slider addTarget:self action:@selector(handleEffectSliderChanged:)
         forControlEvents:UIControlEventValueChanged];
        [self.effectPanel addSubview:slider];
        [sliders addObject:slider];
    }
    self.effectSliderNameLabels = names;
    self.effectSliderValueLabels = values;
    self.effectSliders = sliders;

    NSMutableArray<UIButton *> *presets = [NSMutableArray array];
    NSArray<NSString *> *presetTitles = @[
        NSLocalizedString(@"EZTTSEdit.BassBoost", nil),
        NSLocalizedString(@"EZTTSEdit.TrebleBoost", nil),
        NSLocalizedString(@"EZTTSEdit.VocalClarity", nil),
    ];
    for (NSInteger i = 0; i < 3; i++) {
        UIButton *preset = [self smallActionButtonWithTitle:presetTitles[i]
                                                systemImage:@"slider.horizontal.3"
                                                      color:[UIColor systemTealColor]];
        preset.hidden = YES;
        preset.tag = i;
        [preset addTarget:self action:@selector(handleEQPresetTapped:)
         forControlEvents:UIControlEventTouchUpInside];
        [self.effectPanel addSubview:preset];
        [presets addObject:preset];
    }
    self.eqPresetButtons = presets;

    self.overdubRecordButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Record", nil)
                                                    systemImage:@"record.circle"
                                                          color:[UIColor systemRedColor]];
    self.overdubRecordButton.hidden = YES;
    [self.overdubRecordButton addTarget:self action:@selector(handleOverdubRecordTapped)
                       forControlEvents:UIControlEventTouchUpInside];
    [self.effectPanel addSubview:self.overdubRecordButton];

    self.overdubPunchInButton = [self smallActionButtonWithTitle:@""
                                                     systemImage:@"arrow.right.to.line"
                                                           color:[UIColor systemRedColor]];
    [self.overdubPunchInButton addTarget:self action:@selector(handleOverdubPunchInTapped)
                        forControlEvents:UIControlEventTouchUpInside];
    [self.effectPanel addSubview:self.overdubPunchInButton];
    self.overdubPunchOutButton = [self smallActionButtonWithTitle:@""
                                                      systemImage:@"arrow.left.to.line"
                                                            color:[UIColor systemRedColor]];
    [self.overdubPunchOutButton addTarget:self action:@selector(handleOverdubPunchOutTapped)
                         forControlEvents:UIControlEventTouchUpInside];
    [self.effectPanel addSubview:self.overdubPunchOutButton];
    self.overdubDraftLabel = [[UILabel alloc] init];
    self.overdubDraftLabel.font = [UIFont monospacedDigitSystemFontOfSize:13
                                                                   weight:UIFontWeightRegular];
    self.overdubDraftLabel.textColor = [UIColor secondaryLabelColor];
    self.overdubDraftLabel.numberOfLines = 0;
    [self.effectPanel addSubview:self.overdubDraftLabel];
    self.overdubDeleteLastTakeButton =
        [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.DeleteLastTake", nil)
                             systemImage:@"arrow.uturn.backward"
                                   color:[UIColor systemOrangeColor]];
    [self.overdubDeleteLastTakeButton addTarget:self
                                         action:@selector(handleOverdubDeleteLastTakeTapped)
                               forControlEvents:UIControlEventTouchUpInside];
    [self.effectPanel addSubview:self.overdubDeleteLastTakeButton];
    self.overdubDiscardDraftButton =
        [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.DiscardDraft", nil)
                             systemImage:@"trash"
                                   color:[UIColor systemRedColor]];
    [self.overdubDiscardDraftButton addTarget:self
                                       action:@selector(handleOverdubDiscardDraftTapped)
                             forControlEvents:UIControlEventTouchUpInside];
    [self.effectPanel addSubview:self.overdubDiscardDraftButton];

    self.effectPreviewButton = [self smallActionButtonWithTitle:NSLocalizedString(@"EZTTSEdit.Preview", nil)
                                                    systemImage:@"play.fill"
                                                          color:[UIColor systemGreenColor]];
    self.effectPreviewButton.hidden = NO;
    [self.effectPreviewButton addTarget:self action:@selector(handleEffectPreviewTapped)
                       forControlEvents:UIControlEventTouchUpInside];
    [self.effectPanel addSubview:self.effectPreviewButton];

    NSString *applyTitle = [NSLocalizedString(@"EZTTSEdit.Apply", nil)
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    self.effectApplyButton = [self smallActionButtonWithTitle:applyTitle
                                                  systemImage:@"checkmark"
                                                        color:EZEditElectricBlue()];
    self.effectApplyButton.hidden = NO;
    [self.effectApplyButton addTarget:self action:@selector(handleEffectApplyTapped)
                     forControlEvents:UIControlEventTouchUpInside];
    [self.effectPanel addSubview:self.effectApplyButton];

    [self setupNoiseSection];
}

- (void)handleEffectChipTapped:(UIButton *)chip {
    if (self.overdubRecorder.isRecording) return;
    // Tapping the open chip closes its panel; any other chip swaps
    // the panel to that effect (values are kept per effect).
    self.selectedEffect = (self.selectedEffect == chip.tag)
        ? EZEffectKindNone : (EZEffectKind)chip.tag;
    [self.effectPreviewDebounceTimer invalidate];
    self.effectPreviewDebounceTimer = nil;
    self.effectPreviewGeneration++;
    [self configureEffectPanel];
}

- (void)configureEffectPanel {
    BOOL open = self.selectedEffect != EZEffectKindNone;
    self.effectPanel.hidden = !open;
    self.effectsHintLabel.hidden = open;
    for (NSUInteger i = 0; i < self.effectChips.count; i++) {
        UIButton *chip = self.effectChips[i];
        UIButtonConfiguration *config = chip.configuration;
        CGFloat alpha = (open && chip.tag == self.selectedEffect) ? 0.50 : 0.16;
        config.baseBackgroundColor = [self.effectChipColors[i] colorWithAlphaComponent:alpha];
        chip.configuration = config;
    }
    if (!open) { [self.view setNeedsLayout]; return; }

    switch (self.selectedEffect) {
        case EZEffectKindFilter:
            self.effectStatusLabel.text = NSLocalizedString(@"EZTTSEdit.FilterHint", nil); break;
        case EZEffectKindReverse:
            self.effectStatusLabel.text = NSLocalizedString(@"EZTTSEdit.ReverseHint", nil); break;
        case EZEffectKindOverdub:
            if (!self.overdubPunchInEdited && !self.overdubRecorder.isRecording) {
                self.overdubPunchInTime =
                    self.entry.duration * self.rangeSelector.startFraction;
            }
            self.effectStatusLabel.text = self.overdubDraftTakes.count > 0
                ? NSLocalizedString(@"EZTTSEdit.OverdubReady", nil)
                : NSLocalizedString(@"EZTTSEdit.OverdubHint", nil); break;
        case EZEffectKindEQ:
            self.effectStatusLabel.text = NSLocalizedString(@"EZTTSEdit.ChooseAnEqPreset", nil); break;
        default:
            self.effectStatusLabel.text = NSLocalizedString(@"EZTTSEdit.PreviewThenApply", nil); break;
    }

    NSInteger rows = [self effectSliderCountForKind:self.selectedEffect];
    for (NSInteger row = 0; row < 3; row++) {
        BOOL visible = row < rows;
        self.effectSliderNameLabels[row].hidden = !visible;
        self.effectSliderValueLabels[row].hidden = !visible;
        self.effectSliders[row].hidden = !visible;
        if (visible) [self configureEffectSliderRow:row];
    }
    for (UIButton *preset in self.eqPresetButtons) {
        preset.hidden = self.selectedEffect != EZEffectKindEQ;
    }
    BOOL overdubOpen = self.selectedEffect == EZEffectKindOverdub;
    self.overdubRecordButton.hidden = !overdubOpen;
    self.overdubPunchInButton.hidden = !overdubOpen;
    self.overdubPunchOutButton.hidden = !overdubOpen;
    self.overdubDraftLabel.hidden = !overdubOpen;
    self.overdubDeleteLastTakeButton.hidden = !overdubOpen;
    self.overdubDiscardDraftButton.hidden = !overdubOpen;
    if (overdubOpen) [self refreshOverdubPanelUI];
    [self updateEffectSliderValueLabels];
    [self updateEffectApplyEnabled];
    [self.view setNeedsLayout];
}

- (NSInteger)effectSliderCountForKind:(EZEffectKind)kind {
    switch (kind) {
        case EZEffectKindPitch: case EZEffectKindFilter:
        case EZEffectKindOverdub: return 1;
        case EZEffectKindReverb: return 2;
        case EZEffectKindEcho: case EZEffectKindEQ:
        case EZEffectKindCompressor: return 3;
        default: return 0; // Reverse: Preview / Apply only
    }
}

- (NSString *)effectValueKeyForKind:(EZEffectKind)kind row:(NSInteger)row {
    return [NSString stringWithFormat:@"%ld-%ld", (long)kind, (long)row];
}

- (float)effectSliderValueForKind:(EZEffectKind)kind row:(NSInteger)row {
    return self.effectSliders[row].value;
}

/// Range, default, and name for one slider row of the open effect.
/// A value the user already set for this effect wins over the default,
/// so switching chips and back keeps their settings.
- (void)configureEffectSliderRow:(NSInteger)row {
    EZEffectKind kind = self.selectedEffect;
    UISlider *slider = self.effectSliders[row];
    UILabel *name = self.effectSliderNameLabels[row];
    float minValue = 0, maxValue = 100, defaultValue = 0;
    switch (kind) {
        case EZEffectKindPitch:
            name.text = NSLocalizedString(@"EZTTSEdit.Pitch", nil);
            minValue = -1200; maxValue = 1200; defaultValue = 0; break;
        case EZEffectKindReverb:
            if (row == 0) { name.text = NSLocalizedString(@"EZTTSEdit.WetMix", nil); defaultValue = 35; }
            else { name.text = NSLocalizedString(@"EZTTSEdit.RoomSize", nil); defaultValue = 50; }
            break;
        case EZEffectKindEcho:
            if (row == 0) { name.text = NSLocalizedString(@"EZTTSEdit.DelayTime", nil);
                            minValue = 0.05f; maxValue = 1.0f; defaultValue = 0.32f; }
            else if (row == 1) { name.text = NSLocalizedString(@"EZTTSEdit.Feedback", nil);
                                 maxValue = 80; defaultValue = 32; }
            else { name.text = NSLocalizedString(@"EZTTSEdit.WetMix", nil);
                   maxValue = 80; defaultValue = 30; }
            break;
        case EZEffectKindEQ:
            name.text = NSLocalizedString(row == 0 ? @"EZTTSEdit.Bass"
                                        : row == 1 ? @"EZTTSEdit.Mid"
                                                   : @"EZTTSEdit.Treble", nil);
            minValue = -12; maxValue = 12; defaultValue = 0; break;
        case EZEffectKindFilter:
            name.text = NSLocalizedString(@"EZTTSEdit.Filter", nil);
            minValue = -100; maxValue = 100; defaultValue = 0; break;
        case EZEffectKindCompressor:
            if (row == 0) { name.text = NSLocalizedString(@"EZTTSEdit.Threshold", nil);
                            minValue = -40; maxValue = 0; defaultValue = -18; }
            else if (row == 1) { name.text = NSLocalizedString(@"EZTTSEdit.Ratio", nil);
                                 minValue = 1; maxValue = 10; defaultValue = 3; }
            else { name.text = NSLocalizedString(@"EZTTSEdit.MakeupGain", nil);
                   maxValue = 12; defaultValue = 0; }
            break;
        case EZEffectKindOverdub:
            name.text = NSLocalizedString(@"EZTTSEdit.RecordingLevel", nil);
            maxValue = 150; defaultValue = 100; break;
        default: break;
    }
    slider.minimumValue = minValue;
    slider.maximumValue = maxValue;
    NSNumber *saved = self.effectSliderValues[[self effectValueKeyForKind:kind row:row]];
    slider.value = saved ? saved.floatValue : defaultValue;
}

/// Bipolar filter cutoff for a slider value: left of center is a
/// high-pass whose cutoff rises toward the left edge (60 Hz → 3 kHz),
/// right of center is a low-pass whose cutoff falls toward the right
/// edge (12 kHz → 200 Hz), and the center dead zone is no filter.
- (float)filterCutoffForSliderValue:(float)value {
    float amount = MIN(1.0f, fabsf(value) / 100.0f);
    if (value < 0) return 60.0f * powf(50.0f, amount);
    return 12000.0f * powf(200.0f / 12000.0f, amount);
}

- (void)updateEffectSliderValueLabels {
    EZEffectKind kind = self.selectedEffect;
    NSInteger rows = [self effectSliderCountForKind:kind];
    for (NSInteger row = 0; row < rows; row++) {
        float value = self.effectSliders[row].value;
        NSString *text = nil;
        switch (kind) {
            case EZEffectKindPitch:
                text = [NSString stringWithFormat:@"%+.1f st", value / 100.0f]; break;
            case EZEffectKindEcho:
                text = row == 0 ? [NSString stringWithFormat:@"%.2f s", value]
                                : [NSString stringWithFormat:@"%.0f%%", value]; break;
            case EZEffectKindEQ:
                text = [NSString stringWithFormat:@"%+.0f dB", value]; break;
            case EZEffectKindFilter:
                if (fabsf(value) < 4.0f) {
                    text = NSLocalizedString(@"EZTTSEdit.Off", nil);
                } else {
                    text = [NSString stringWithFormat:@"%@ %.0f Hz",
                        NSLocalizedString(value < 0 ? @"EZTTSEdit.HighPass"
                                                    : @"EZTTSEdit.LowPass", nil),
                        [self filterCutoffForSliderValue:value]];
                }
                break;
            case EZEffectKindCompressor:
                text = row == 0 ? [NSString stringWithFormat:@"%.0f dB", value]
                     : row == 1 ? [NSString stringWithFormat:@"%.1f:1", value]
                                : [NSString stringWithFormat:@"+%.0f dB", value]; break;
            default:
                text = [NSString stringWithFormat:@"%.0f%%", value]; break;
        }
        self.effectSliderValueLabels[row].text = text;
    }
}

- (void)updateEffectApplyEnabled {
    BOOL enabled = self.selectedEffect != EZEffectKindOverdub || self.overdubDraftTakes.count > 0;
    if (self.overdubRecorder.isRecording) enabled = NO;
    self.effectApplyButton.enabled = enabled;
    self.effectApplyButton.alpha = enabled ? 1.0 : 0.4;
}

- (void)handleEffectSliderChanged:(UISlider *)slider {
    // Snap the bipolar filter (and pitch) into the center dead zone so
    // "no effect" is easy to land on exactly.
    if ((self.selectedEffect == EZEffectKindFilter && fabsf(slider.value) < 4.0f) ||
        (self.selectedEffect == EZEffectKindPitch && fabsf(slider.value) < 25.0f)) {
        slider.value = 0;
    }
    self.effectSliderValues[[self effectValueKeyForKind:self.selectedEffect row:slider.tag]] =
        @(slider.value);
    [self updateEffectSliderValueLabels];
    // Audition the new setting: a preview render is debounced so a
    // drag renders once it settles, then plays the selection.
    [self scheduleEffectPreview];
}

- (void)handleEQPresetTapped:(UIButton *)preset {
    // Presets stage the three band sliders (and preview); Apply bakes.
    float gains[3][3] = {{8, 0, -2}, {-2, 0, 8}, {-3, 4, 3}};
    for (NSInteger row = 0; row < 3; row++) {
        self.effectSliders[row].value = gains[preset.tag][row];
        self.effectSliderValues[[self effectValueKeyForKind:EZEffectKindEQ row:row]] =
            @(gains[preset.tag][row]);
    }
    [self updateEffectSliderValueLabels];
    [self scheduleEffectPreview];
}

- (void)scheduleEffectPreview {
    if (self.selectedEffect == EZEffectKindNone || self.overdubRecorder.isRecording) return;
    if (self.selectedEffect == EZEffectKindOverdub && self.overdubDraftTakes.count == 0) return;
    [self.effectPreviewDebounceTimer invalidate];
    self.effectPreviewDebounceTimer =
        [NSTimer scheduledTimerWithTimeInterval:0.45
                                         target:self
                                       selector:@selector(effectPreviewDebounceFired:)
                                       userInfo:nil
                                        repeats:NO];
    [[NSRunLoop mainRunLoop] addTimer:self.effectPreviewDebounceTimer
                              forMode:NSRunLoopCommonModes];
}

- (void)effectPreviewDebounceFired:(NSTimer *)timer {
    self.effectPreviewDebounceTimer = nil;
    [self renderEffectPreview];
}

- (void)handleEffectPreviewTapped {
    [self.effectPreviewDebounceTimer invalidate];
    self.effectPreviewDebounceTimer = nil;
    [self renderEffectPreview];
}

/// AVAudioUnit(s) for the open effect at its current slider values, or
/// nil when the setting is a no-op (pitch/filter centered) or the
/// effect is buffer-based (reverse/compressor/overdub).
- (NSArray<AVAudioUnit *> *)effectNodesForSelectedEffectTailSeconds:(NSTimeInterval *)tailSeconds {
    *tailSeconds = 0.2;
    switch (self.selectedEffect) {
        case EZEffectKindPitch: {
            float cents = [self effectSliderValueForKind:EZEffectKindPitch row:0];
            if (fabsf(cents) < 1.0f) return nil;
            AVAudioUnitTimePitch *pitch = [[AVAudioUnitTimePitch alloc] init];
            pitch.pitch = cents;
            pitch.rate = 1.0;
            return @[pitch];
        }
        case EZEffectKindReverb: {
            AVAudioUnitReverb *reverb = [[AVAudioUnitReverb alloc] init];
            float room = [self effectSliderValueForKind:EZEffectKindReverb row:1];
            AVAudioUnitReverbPreset preset = room < 20 ? AVAudioUnitReverbPresetSmallRoom
                : room < 40 ? AVAudioUnitReverbPresetMediumRoom
                : room < 60 ? AVAudioUnitReverbPresetLargeRoom
                : room < 80 ? AVAudioUnitReverbPresetMediumHall
                            : AVAudioUnitReverbPresetCathedral;
            [reverb loadFactoryPreset:preset];
            reverb.wetDryMix = [self effectSliderValueForKind:EZEffectKindReverb row:0];
            *tailSeconds = 2.5;
            return @[reverb];
        }
        case EZEffectKindEcho: {
            AVAudioUnitDelay *delay = [[AVAudioUnitDelay alloc] init];
            delay.delayTime = [self effectSliderValueForKind:EZEffectKindEcho row:0];
            delay.feedback = [self effectSliderValueForKind:EZEffectKindEcho row:1];
            delay.lowPassCutoff = 15000;
            delay.wetDryMix = [self effectSliderValueForKind:EZEffectKindEcho row:2];
            *tailSeconds = 2.0;
            return @[delay];
        }
        case EZEffectKindEQ: {
            AVAudioUnitEQ *eq = [[AVAudioUnitEQ alloc] initWithNumberOfBands:3];
            float frequencies[3] = {200, 1000, 6000};
            AVAudioUnitEQFilterType types[3] = {AVAudioUnitEQFilterTypeLowShelf,
                                                AVAudioUnitEQFilterTypeParametric,
                                                AVAudioUnitEQFilterTypeHighShelf};
            for (NSInteger band = 0; band < 3; band++) {
                AVAudioUnitEQFilterParameters *params = eq.bands[band];
                params.filterType = types[band];
                params.frequency = frequencies[band];
                params.bandwidth = 1.0;
                params.gain = [self effectSliderValueForKind:EZEffectKindEQ row:band];
                params.bypass = NO;
            }
            return @[eq];
        }
        case EZEffectKindFilter: {
            float value = [self effectSliderValueForKind:EZEffectKindFilter row:0];
            if (fabsf(value) < 4.0f) return nil;
            AVAudioUnitEQ *filter = [[AVAudioUnitEQ alloc] initWithNumberOfBands:1];
            AVAudioUnitEQFilterParameters *params = filter.bands[0];
            params.filterType = value < 0 ? AVAudioUnitEQFilterTypeHighPass
                                          : AVAudioUnitEQFilterTypeLowPass;
            params.frequency = [self filterCutoffForSliderValue:value];
            params.bandwidth = 0.7;
            params.gain = 0;
            params.bypass = NO;
            return @[filter];
        }
        default:
            return nil;
    }
}

- (void)playEffectPreviewURL:(NSURL *)url {
    if (!url) return;
    [[EZMediaPlayerManager sharedManager] stop];
    [self.previewPlayer stop];
    NSError *sessionError = nil;
    if (!EZActivatePlaybackAudioSession(&sessionError)) {
        self.effectStatusLabel.text = NSLocalizedString(@"EZTTSEdit.PreviewFailed", nil);
        [self.view setNeedsLayout];
        return;
    }
    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil];
    if (!player) {
        self.effectStatusLabel.text = NSLocalizedString(@"EZTTSEdit.PreviewFailed", nil);
        [self.view setNeedsLayout];
        return;
    }
    player.delegate = self;
    player.enableRate = YES;
    player.rate = 1.0; // audition the effect itself, not the speed staging
    if (self.selectedEffect == EZEffectKindOverdub &&
        self.overdubDraftTakes.count > 0) {
        // The mix may run past the original end; start at the first
        // punch-in and play the whole rendered file.
        NSTimeInterval earliest = DBL_MAX;
        for (NSDictionary *take in self.overdubDraftTakes) {
            earliest = MIN(earliest, [take[@"start"] doubleValue]);
        }
        player.currentTime = MAX(0, MIN(earliest, player.duration - 0.05));
        self.previewPlaysToEnd = YES;
    } else {
        self.previewPlaysToEnd = NO;
        // Preview renders carry the whole clip with only the selection
        // effected (partial) or the whole clip effected (full span), so
        // the markers bound playback exactly like any other preview.
        player.currentTime = [self selectionStartTimeForPlayer:player];
    }
    self.previewPlayer = player;
    [player play];
    [self startPlaybackTimer];
    [self updatePlayhead];
    [self refreshTransportBar];
}

/// Renders the open effect at its current settings to a temp file and
/// plays the selection — the clip itself is untouched until Apply.
- (void)renderEffectPreview {
    EZEffectKind kind = self.selectedEffect;
    if (kind == EZEffectKindNone || self.overdubRecorder.isRecording) return;
    if (kind == EZEffectKindOverdub && self.overdubDraftTakes.count == 0) {
        // Nothing recorded yet: Preview plays from the punch-in point.
        CGFloat fraction = self.entry.duration > 0
            ? (CGFloat)(self.overdubPunchInTime / self.entry.duration) : 0;
        [self startScrubPreviewFromFraction:MAX(0.0, MIN(1.0, fraction))];
        return;
    }
    NSUInteger generation = ++self.effectPreviewGeneration;
    NSUInteger clipGeneration = self.clipEditGeneration;
    __weak typeof(self) weakSelf = self;
    void (^finish)(NSURL *, EZTTSManifestEntry *, NSError *) =
        ^(NSURL *url, EZTTSManifestEntry *entry, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != weakSelf.effectPreviewGeneration ||
                clipGeneration != weakSelf.clipEditGeneration) return;
            if (error || !url) {
                weakSelf.effectStatusLabel.text =
                    NSLocalizedString(@"EZTTSEdit.PreviewFailed", nil);
                [weakSelf.view setNeedsLayout];
                return;
            }
            [weakSelf playEffectPreviewURL:url];
        });
    };
    if (kind == EZEffectKindReverse || kind == EZEffectKindCompressor) {
        [self renderTransformedEffect:kind previewOnly:YES completion:finish];
        return;
    }
    if (kind == EZEffectKindOverdub) {
        [self renderOverdubMixPreviewOnly:YES completion:finish];
        return;
    }
    NSTimeInterval tail = 0;
    NSArray<AVAudioUnit *> *nodes = [self effectNodesForSelectedEffectTailSeconds:&tail];
    if (!nodes) { // centered pitch/filter: the preview is the dry selection
        [self startScrubPreviewFromFraction:self.rangeSelector.startFraction];
        return;
    }
    [self renderEffectNodes:nodes tailSeconds:tail frameScale:1.0
             selectionStart:self.rangeSelector.startFraction
               selectionEnd:self.rangeSelector.endFraction
                previewOnly:YES completion:finish];
}

- (void)handleEffectApplyTapped {
    EZEffectKind kind = self.selectedEffect;
    if (kind == EZEffectKindNone || self.overdubRecorder.isRecording) return;
    [self.effectPreviewDebounceTimer invalidate];
    self.effectPreviewDebounceTimer = nil;
    self.effectPreviewGeneration++;

    if (kind == EZEffectKindOverdub && self.overdubDraftTakes.count == 0) {
        self.effectStatusLabel.text = NSLocalizedString(@"EZTTSEdit.OverdubHint", nil);
        [self.view setNeedsLayout];
        return;
    }
    BOOL bufferEffect = kind == EZEffectKindReverse ||
                        kind == EZEffectKindCompressor ||
                        kind == EZEffectKindOverdub;
    NSTimeInterval tail = 0;
    NSArray<AVAudioUnit *> *nodes = bufferEffect
        ? nil : [self effectNodesForSelectedEffectTailSeconds:&tail];
    if (!bufferEffect && !nodes) {
        self.effectStatusLabel.text = NSLocalizedString(@"EZTTSEdit.NoChangeToApply", nil);
        [self.view setNeedsLayout];
        return;
    }

    self.auditionAfterEdit = YES;
    // An overdub Apply can lengthen the clip; markers reset to the
    // new full range instead of pointing into the old timeline.
    if (kind == EZEffectKindOverdub) self.resetSelectionAfterEdit = YES;
    [self beginEffectUI];
    __weak typeof(self) weakSelf = self;
    void (^finish)(NSURL *, EZTTSManifestEntry *, NSError *) =
        ^(NSURL *url, EZTTSManifestEntry *entry, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!error && kind == EZEffectKindOverdub) {
                NSTimeInterval earliest = DBL_MAX;
                for (NSDictionary *take in weakSelf.overdubDraftTakes) {
                    earliest = MIN(earliest, [take[@"start"] doubleValue]);
                }
                weakSelf.overdubAuditionTime =
                    earliest == DBL_MAX ? -1 : earliest;
                // The draft is baked in; a second Apply must not
                // stack it, so the saved draft is cleared with it.
                [weakSelf clearOverdubDraft];
                weakSelf.effectStatusLabel.text =
                    NSLocalizedString(@"EZTTSEdit.OverdubHint", nil);
                [weakSelf refreshOverdubPanelUI];
                [weakSelf.view setNeedsLayout];
            }
            [weakSelf endExportUIWithEntry:entry error:error];
        });
    };
    if (kind == EZEffectKindOverdub) {
        [self renderOverdubMixPreviewOnly:NO completion:finish];
    } else if (bufferEffect) {
        [self renderTransformedEffect:kind previewOnly:NO completion:finish];
    } else {
        [self renderEffectNodes:nodes tailSeconds:tail frameScale:1.0
                 selectionStart:self.rangeSelector.startFraction
                   selectionEnd:self.rangeSelector.endFraction
                    previewOnly:NO completion:finish];
    }
}

#pragma mark - Reverse / compressor (selection buffer transform)

/// Reads the clip, transforms only the marked region in a copy
/// (whole clip at full span), then either writes a preview file or
/// bakes in place through replaceEditedAudioData (undo snapshot).
- (void)renderTransformedEffect:(EZEffectKind)kind
                    previewOnly:(BOOL)previewOnly
                     completion:(void (^)(NSURL * _Nullable,
                                          EZTTSManifestEntry * _Nullable,
                                          NSError * _Nullable))completion {
    NSURL *sourceURL = self.audioURL;
    CGFloat startFraction = self.rangeSelector.startFraction;
    CGFloat endFraction = self.rangeSelector.endFraction;
    float thresholdDb = [self effectSliderValueForKind:EZEffectKindCompressor row:0];
    float ratio = MAX(1.0f, [self effectSliderValueForKind:EZEffectKindCompressor row:1]);
    float makeupDb = [self effectSliderValueForKind:EZEffectKindCompressor row:2];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *openError = nil;
        AVAudioFile *sourceFile = [[AVAudioFile alloc] initForReading:sourceURL error:&openError];
        if (!sourceFile) { completion(nil, nil, openError); return; }
        AVAudioFormat *format = sourceFile.processingFormat;
        AVAudioFrameCount frameCount = (AVAudioFrameCount)sourceFile.length;
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format
                                                                 frameCapacity:frameCount];
        NSError *readError = nil;
        if (!buffer || ![sourceFile readIntoBuffer:buffer error:&readError]) {
            completion(nil, nil, readError ?:
                [self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]);
            return;
        }
        buffer.frameLength = frameCount;
        if (!buffer.floatChannelData || frameCount == 0) {
            completion(nil, nil,
                [self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]);
            return;
        }
        AVAudioFrameCount startFrame = (AVAudioFrameCount)round(frameCount *
            MAX(0.0, MIN(1.0, startFraction)));
        AVAudioFrameCount endFrame = MIN((AVAudioFrameCount)round(frameCount *
            MAX(0.0, MIN(1.0, endFraction))), frameCount);
        if (startFrame >= endFrame) { startFrame = 0; endFrame = frameCount; }

        if (kind == EZEffectKindReverse) {
            AVAudioFrameCount region = endFrame - startFrame;
            for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
                float *samples = buffer.floatChannelData[ch];
                for (AVAudioFrameCount i = 0; i < region / 2; i++) {
                    float held = samples[startFrame + i];
                    samples[startFrame + i] = samples[endFrame - 1 - i];
                    samples[endFrame - 1 - i] = held;
                }
            }
        } else { // Compressor: linked envelope, gain from threshold/ratio
            double sampleRate = format.sampleRate > 0 ? format.sampleRate : 44100;
            float attackCoeff = expf(-1.0f / (0.005f * (float)sampleRate));
            float releaseCoeff = expf(-1.0f / (0.150f * (float)sampleRate));
            float envelope = 0;
            for (AVAudioFrameCount i = startFrame; i < endFrame; i++) {
                float peak = 0;
                for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
                    peak = MAX(peak, fabsf(buffer.floatChannelData[ch][i]));
                }
                float coeff = peak > envelope ? attackCoeff : releaseCoeff;
                envelope = coeff * envelope + (1.0f - coeff) * peak;
                float envelopeDb = 20.0f * log10f(MAX(envelope, 1e-9f));
                float overDb = envelopeDb - thresholdDb;
                float gainDb = makeupDb;
                if (overDb > 0) gainDb -= overDb - overDb / ratio;
                float gain = powf(10.0f, gainDb / 20.0f);
                for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
                    float sample = buffer.floatChannelData[ch][i] * gain;
                    buffer.floatChannelData[ch][i] = MAX(-1.0f, MIN(1.0f, sample));
                }
            }
        }
        [self finishTransformedBuffer:buffer format:format
                          previewOnly:previewOnly completion:completion];
    });
}

/// Writes a transformed whole-clip buffer to a temp CAF; preview
/// returns its URL, Apply reads it back and replaces the clip audio
/// in place (snapshotForUndo inside replaceEditedAudioData).
- (void)finishTransformedBuffer:(AVAudioPCMBuffer *)buffer
                         format:(AVAudioFormat *)format
                    previewOnly:(BOOL)previewOnly
                     completion:(void (^)(NSURL * _Nullable,
                                          EZTTSManifestEntry * _Nullable,
                                          NSError * _Nullable))completion {
    NSString *tempName = [NSString stringWithFormat:@"effect_%@.caf", NSUUID.UUID.UUIDString];
    NSURL *outputURL = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:tempName]];
    NSError *writeError = nil;
    AVAudioFile *outputFile = [[AVAudioFile alloc] initForWriting:outputURL
                                                         settings:format.settings
                                                     commonFormat:format.commonFormat
                                                      interleaved:format.isInterleaved
                                                            error:&writeError];
    if (!outputFile || ![outputFile writeFromBuffer:buffer error:&writeError]) {
        completion(nil, nil, writeError ?:
            [self errorWithCode:-32 message:NSLocalizedString(@"EZTTSEdit.CouldnTReadBackTheProcessed", nil)]);
        return;
    }
    outputFile = nil; // close before reading back / handing to a player
    if (previewOnly) { completion(outputURL, nil, nil); return; }
    NSData *audioData = [NSData dataWithContentsOfURL:outputURL];
    if (!audioData) {
        completion(nil, nil,
            [self errorWithCode:-32 message:NSLocalizedString(@"EZTTSEdit.CouldnTReadBackTheProcessed", nil)]);
        return;
    }
    [self replaceEditedAudioData:audioData extension:@"caf"
                      completion:^(EZTTSManifestEntry *entry, NSError *error) {
        completion(nil, entry, error);
    }];
}

#pragma mark - Overdub (punch-in takes saved as a draft, then mixed)

- (void)setSmallButton:(UIButton *)button title:(NSString *)title {
    UIButtonConfiguration *config = button.configuration;
    config.title = title;
    button.configuration = config;
}

/// Precise timeline time for punch-in/out and take lists: m:ss.cc.
- (NSString *)preciseTimeString:(NSTimeInterval)seconds {
    NSInteger centiseconds = (NSInteger)llround(MAX(0, seconds) * 100.0);
    NSInteger minutes = centiseconds / 6000;
    NSInteger rest = centiseconds - minutes * 6000;
    return [NSString stringWithFormat:@"%ld:%02ld.%02ld",
        (long)minutes, (long)(rest / 100), (long)(rest % 100)];
}

/// Parses "90", "90.25", or "1:30.25" (comma decimal accepted too).
/// Returns NO for anything else so a typo never moves a punch point.
- (BOOL)parsePreciseTime:(NSString *)text seconds:(NSTimeInterval *)outSeconds {
    NSString *clean = [[text stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceCharacterSet]]
        stringByReplacingOccurrencesOfString:@"," withString:@"."];
    if (clean.length == 0) return NO;
    NSArray<NSString *> *parts = [clean componentsSeparatedByString:@":"];
    if (parts.count > 2) return NO;
    double total = 0;
    for (NSUInteger i = 0; i < parts.count; i++) {
        NSString *part = parts[i];
        if (part.length == 0) return NO;
        NSScanner *scanner = [NSScanner scannerWithString:part];
        double value = 0;
        if (![scanner scanDouble:&value] || !scanner.isAtEnd || value < 0) return NO;
        BOOL isSecondsPart = i == parts.count - 1;
        if (!isSecondsPart && value != floor(value)) return NO;
        if (parts.count == 2 && isSecondsPart && value >= 60.0) return NO;
        total = total * 60.0 + value;
    }
    if (outSeconds) *outSeconds = total;
    return YES;
}

#pragma mark - Overdub draft model (saved takes, restored on reopen)

/// On-disk draft for this clip, beside the undo history: take files
/// plus draft.json ({punchIn, punchInEdited, punchOut, takes[]},
/// each take {file, start, duration} in precise seconds). The
/// libraries index by manifest, so the extra folder is invisible.
- (NSURL *)overdubDraftDirectoryURLCreating:(BOOL)create {
    NSURL *root = self.soundEntry ? [EZSoundLibraryManager sharedManager].libraryRootURL
                                  : self.libraryRootURL;
    if (!root || self.entry.uuid.length == 0) return nil;
    NSURL *dir = [[root URLByAppendingPathComponent:@"EZClipDrafts" isDirectory:YES]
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

- (void)loadOverdubDraft {
    self.overdubDraftTakes = [NSMutableArray array];
    self.overdubPunchInTime = 0;
    self.overdubPunchInEdited = NO;
    self.overdubPunchOutTime = -1;
    self.overdubAuditionTime = -1;
    NSURL *dir = [self overdubDraftDirectoryURLCreating:NO];
    NSData *data = dir ? [NSData dataWithContentsOfURL:
        [dir URLByAppendingPathComponent:@"draft.json"]] : nil;
    NSDictionary *draft = data
        ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![draft isKindOfClass:[NSDictionary class]]) return;
    NSTimeInterval maxPunch = MAX(0, self.entry.duration) + 600;
    if ([draft[@"punchIn"] isKindOfClass:[NSNumber class]] &&
        isfinite([draft[@"punchIn"] doubleValue])) {
        self.overdubPunchInTime = MIN(maxPunch, MAX(0, [draft[@"punchIn"] doubleValue]));
    }
    self.overdubPunchInEdited = [draft[@"punchInEdited"] isKindOfClass:[NSNumber class]]
        ? [draft[@"punchInEdited"] boolValue] : NO;
    if ([draft[@"punchOut"] isKindOfClass:[NSNumber class]] &&
        isfinite([draft[@"punchOut"] doubleValue])) {
        double punchOut = [draft[@"punchOut"] doubleValue];
        self.overdubPunchOutTime = punchOut < 0 ? -1 : MIN(maxPunch + 600, punchOut);
    }
    NSArray *takes = [draft[@"takes"] isKindOfClass:[NSArray class]]
        ? draft[@"takes"] : @[];
    for (id raw in takes) {
        if (![raw isKindOfClass:[NSDictionary class]]) continue;
        NSString *file = [raw[@"file"] isKindOfClass:[NSString class]]
            ? raw[@"file"] : nil;
        if (file.length == 0 || [file containsString:@"/"]) continue;
        NSURL *takeURL = [dir URLByAppendingPathComponent:file];
        if (![[NSFileManager defaultManager] fileExistsAtPath:takeURL.path]) continue;
        double takeStart = [raw[@"start"] isKindOfClass:[NSNumber class]]
            ? [raw[@"start"] doubleValue] : 0;
        double takeDuration = [raw[@"duration"] isKindOfClass:[NSNumber class]]
            ? [raw[@"duration"] doubleValue] : 0;
        if (!isfinite(takeStart)) takeStart = 0;
        if (!isfinite(takeDuration)) takeDuration = 0;
        [self.overdubDraftTakes addObject:@{
            @"file": file,
            @"start": @(MIN(maxPunch, MAX(0, takeStart))),
            @"duration": @(MIN(600, MAX(0, takeDuration))),
        }];
    }
}

/// Writes the draft model after every change (take stopped/deleted,
/// punch times edited), so a crash or leaving the editor loses
/// nothing that was recorded.
- (void)saveOverdubDraft {
    NSURL *dir = [self overdubDraftDirectoryURLCreating:YES];
    if (!dir) return;
    NSDictionary *draft = @{
        @"version": @1,
        @"punchIn": @(self.overdubPunchInTime),
        @"punchInEdited": @(self.overdubPunchInEdited),
        @"punchOut": @(self.overdubPunchOutTime),
        @"takes": self.overdubDraftTakes ?: @[],
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:draft options:0 error:nil];
    [data writeToURL:[dir URLByAppendingPathComponent:@"draft.json"] atomically:YES];
}

/// Deletes the saved draft (after a successful Apply, or Discard).
- (void)clearOverdubDraft {
    NSURL *dir = [self overdubDraftDirectoryURLCreating:NO];
    if (dir) {
        for (NSDictionary *take in self.overdubDraftTakes) {
            [[NSFileManager defaultManager] removeItemAtURL:
                [dir URLByAppendingPathComponent:take[@"file"]] error:nil];
        }
        [[NSFileManager defaultManager] removeItemAtURL:
            [dir URLByAppendingPathComponent:@"draft.json"] error:nil];
    }
    self.overdubDraftTakes = [NSMutableArray array];
}

- (void)refreshOverdubPanelUI {
    if (!self.overdubPunchInButton) return;
    [self setSmallButton:self.overdubPunchInButton title:[NSString stringWithFormat:
        NSLocalizedString(@"EZTTSEdit.PunchIn", nil),
        [self preciseTimeString:self.overdubPunchInTime]]];
    NSString *punchOutText = self.overdubPunchOutTime >= 0
        ? [self preciseTimeString:self.overdubPunchOutTime]
        : NSLocalizedString(@"EZTTSEdit.Off", nil);
    [self setSmallButton:self.overdubPunchOutButton title:[NSString stringWithFormat:
        NSLocalizedString(@"EZTTSEdit.PunchOut", nil), punchOutText]];
    if (self.overdubDraftTakes.count == 0) {
        self.overdubDraftLabel.text = @"";
    } else {
        NSMutableString *text = [NSMutableString stringWithFormat:
            NSLocalizedString(@"EZTTSEdit.DraftTakes", nil),
            (long)self.overdubDraftTakes.count];
        for (NSUInteger i = 0; i < self.overdubDraftTakes.count; i++) {
            NSDictionary *take = self.overdubDraftTakes[i];
            NSTimeInterval start = [take[@"start"] doubleValue];
            NSTimeInterval duration = [take[@"duration"] doubleValue];
            [text appendFormat:@"\n%lu. %@ + %@ → %@",
                (unsigned long)(i + 1),
                [self preciseTimeString:start],
                [self preciseTimeString:duration],
                [self preciseTimeString:start + duration]];
        }
        self.overdubDraftLabel.text = text;
    }
    BOOL hasTakes = self.overdubDraftTakes.count > 0;
    BOOL recording = self.overdubRecorder.isRecording;
    self.overdubDeleteLastTakeButton.enabled = hasTakes && !recording;
    self.overdubDeleteLastTakeButton.alpha = hasTakes ? 1.0 : 0.4;
    self.overdubDiscardDraftButton.enabled = hasTakes && !recording;
    self.overdubDiscardDraftButton.alpha = hasTakes ? 1.0 : 0.4;
    self.overdubPunchInButton.enabled = !recording;
    self.overdubPunchOutButton.enabled = !recording;
    [self updateEffectApplyEnabled];
    [self.view setNeedsLayout];
}

- (void)handleOverdubPunchInTapped {
    if (self.overdubRecorder.isRecording) return;
    __weak typeof(self) weakSelf = self;
    BRTextInputSheetViewController *sheet = [BRTextInputSheetViewController
        sheetWithTitle:NSLocalizedString(@"EZTTSEdit.PunchInTitle", nil)
              subtitle:NSLocalizedString(@"EZTTSEdit.PunchInHint", nil)
           initialText:[self preciseTimeString:self.overdubPunchInTime]
           placeholder:@"0:00.00"
             multiline:NO
        characterLimit:12
            completion:^(BRTextInputSheetResult result, NSString * _Nullable text) {
        if (result != BRTextInputSheetResultSaved) return;
        NSString *trimmed = [text stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (trimmed.length == 0) {
            // Cleared: back to following the start marker.
            weakSelf.overdubPunchInEdited = NO;
            weakSelf.overdubPunchInTime =
                weakSelf.entry.duration * weakSelf.rangeSelector.startFraction;
        } else {
            NSTimeInterval seconds = 0;
            if (![weakSelf parsePreciseTime:trimmed seconds:&seconds]) {
                weakSelf.effectStatusLabel.text =
                    NSLocalizedString(@"EZTTSEdit.InvalidTime", nil);
                [weakSelf.view setNeedsLayout];
                return;
            }
            NSTimeInterval latest = weakSelf.entry.duration +
                kEZOverdubMaxPunchPastEndSeconds;
            weakSelf.overdubPunchInTime = MAX(0, MIN(seconds, latest));
            weakSelf.overdubPunchInEdited = YES;
        }
        [weakSelf saveOverdubDraft];
        [weakSelf refreshOverdubPanelUI];
    }];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)handleOverdubPunchOutTapped {
    if (self.overdubRecorder.isRecording) return;
    __weak typeof(self) weakSelf = self;
    NSString *initial = self.overdubPunchOutTime >= 0
        ? [self preciseTimeString:self.overdubPunchOutTime] : @"";
    BRTextInputSheetViewController *sheet = [BRTextInputSheetViewController
        sheetWithTitle:NSLocalizedString(@"EZTTSEdit.PunchOutTitle", nil)
              subtitle:NSLocalizedString(@"EZTTSEdit.PunchOutHint", nil)
           initialText:initial
           placeholder:@"0:00.00"
             multiline:NO
        characterLimit:12
            completion:^(BRTextInputSheetResult result, NSString * _Nullable text) {
        if (result != BRTextInputSheetResultSaved) return;
        NSString *trimmed = [text stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (trimmed.length == 0) {
            weakSelf.overdubPunchOutTime = -1; // record until Stop
        } else {
            NSTimeInterval seconds = 0;
            if (![weakSelf parsePreciseTime:trimmed seconds:&seconds] ||
                seconds <= weakSelf.overdubPunchInTime) {
                weakSelf.effectStatusLabel.text =
                    NSLocalizedString(@"EZTTSEdit.InvalidTime", nil);
                [weakSelf.view setNeedsLayout];
                return;
            }
            weakSelf.overdubPunchOutTime = MIN(seconds,
                weakSelf.overdubPunchInTime + kEZOverdubMaxTakeSeconds);
        }
        [weakSelf saveOverdubDraft];
        [weakSelf refreshOverdubPanelUI];
    }];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)handleOverdubDeleteLastTakeTapped {
    if (self.overdubRecorder.isRecording ||
        self.overdubDraftTakes.count == 0) return;
    NSDictionary *take = self.overdubDraftTakes.lastObject;
    NSURL *dir = [self overdubDraftDirectoryURLCreating:NO];
    if (dir) {
        [[NSFileManager defaultManager] removeItemAtURL:
            [dir URLByAppendingPathComponent:take[@"file"]] error:nil];
    }
    [self.overdubDraftTakes removeLastObject];
    [self saveOverdubDraft];
    self.effectStatusLabel.text = self.overdubDraftTakes.count > 0
        ? NSLocalizedString(@"EZTTSEdit.OverdubReady", nil)
        : NSLocalizedString(@"EZTTSEdit.OverdubHint", nil);
    [self refreshOverdubPanelUI];
}

- (void)handleOverdubDiscardDraftTapped {
    if (self.overdubRecorder.isRecording) return;
    [self clearOverdubDraft];
    [self saveOverdubDraft]; // punch times survive a discard
    self.effectStatusLabel.text =
        NSLocalizedString(@"EZTTSEdit.OverdubHint", nil);
    [self refreshOverdubPanelUI];
}

- (void)handleOverdubRecordTapped {
    if (self.overdubRecorder.isRecording) {
        [self stopOverdubRecording];
        return;
    }
    AVAudioSession *session = [AVAudioSession sharedInstance];
    if (session.recordPermission == AVAudioSessionRecordPermissionUndetermined) {
        __weak typeof(self) weakSelf = self;
        [session requestRecordPermission:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) [weakSelf startOverdubRecording];
                else [weakSelf showOverdubMicDenied];
            });
        }];
        return;
    }
    if (session.recordPermission != AVAudioSessionRecordPermissionGranted) {
        [self showOverdubMicDenied];
        return;
    }
    [self startOverdubRecording];
}

/// Denied mic is a styled in-panel message, never a system alert.
- (void)showOverdubMicDenied {
    self.effectStatusLabel.text =
        NSLocalizedString(@"ElevenLabsClone.MicrophoneDeniedMessage", nil);
    [self.view setNeedsLayout];
}

/// Starts a punch-in take at the precise punch-in time — anywhere in
/// the clip, or past its end. The clip plays from there for as long
/// as it lasts; recording continues past the end until Stop, the
/// punch-out time, or the 10-minute take cap.
- (void)startOverdubRecording {
    [[EZMediaPlayerManager sharedManager] stop];
    [self.previewPlayer stop];
    self.previewPlayer = nil;
    self.previewPlaysToEnd = NO;
    [self stopPlaybackTimer];

    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *sessionError = nil;
    [session setCategory:AVAudioSessionCategoryPlayAndRecord
                    mode:AVAudioSessionModeDefault
                 options:AVAudioSessionCategoryOptionDefaultToSpeaker
                   error:&sessionError];
    [session setActive:YES error:&sessionError];
    if (sessionError) {
        self.effectStatusLabel.text = NSLocalizedString(@"EZTTSEdit.PreviewFailed", nil);
        [self.view setNeedsLayout];
        return;
    }

    NSTimeInterval punchIn = MAX(0, MIN(self.overdubPunchInTime,
        self.entry.duration + kEZOverdubMaxPunchPastEndSeconds));
    self.overdubPunchInTime = punchIn;
    self.overdubRecordingStartTime = punchIn;

    // The take records straight into the draft folder, so it is
    // already saved the moment it stops.
    NSURL *dir = [self overdubDraftDirectoryURLCreating:YES];
    if (!dir) {
        self.effectStatusLabel.text = NSLocalizedString(@"EZTTSEdit.PreviewFailed", nil);
        [self.view setNeedsLayout];
        return;
    }
    NSString *takeName = [NSString stringWithFormat:@"take-%lld.caf",
        (long long)([NSDate date].timeIntervalSince1970 * 1000.0)];
    NSURL *takeURL = [dir URLByAppendingPathComponent:takeName];
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVSampleRateKey: @48000,
        AVNumberOfChannelsKey: @1,
        AVLinearPCMBitDepthKey: @32,
        AVLinearPCMIsFloatKey: @YES,
        AVLinearPCMIsBigEndianKey: @NO,
        AVEncoderAudioQualityKey: @(AVAudioQualityHigh),
    };
    NSError *recorderError = nil;
    AVAudioRecorder *recorder = [[AVAudioRecorder alloc] initWithURL:takeURL
                                                            settings:settings
                                                               error:&recorderError];
    // Playback only exists while the punch-in is inside the clip;
    // past the end the take records over silence (the extension).
    AVAudioPlayer *player = nil;
    if (punchIn < self.entry.duration - 0.02) {
        player = [[AVAudioPlayer alloc] initWithContentsOfURL:self.audioURL
                                                        error:&recorderError];
    }
    if (!recorder || ![recorder prepareToRecord] ||
        (punchIn < self.entry.duration - 0.02 && !player)) {
        self.effectStatusLabel.text = NSLocalizedString(@"EZTTSEdit.PreviewFailed", nil);
        [self.view setNeedsLayout];
        return;
    }
    self.overdubRecorder = recorder;
    if (player) {
        player.delegate = self;
        player.enableRate = YES;
        player.rate = 1.0;
        player.currentTime = punchIn;
        [player prepareToPlay];
        self.previewPlayer = player;
    }

    // Start both on the same clock tick so the take lines up with
    // the punch-in time it was sung over.
    NSTimeInterval delay = 0.15;
    BOOL recording = [recorder recordAtTime:recorder.deviceCurrentTime + delay];
    BOOL playing = player
        ? [player playAtTime:player.deviceCurrentTime + delay] : YES;
    if (!recording) recording = [recorder record];
    if (player && !playing) playing = [player play];
    if (!recording || !playing) {
        [recorder stop];
        [player stop];
        [[NSFileManager defaultManager] removeItemAtURL:takeURL error:nil];
        self.overdubRecorder = nil;
        self.previewPlayer = nil;
        self.effectStatusLabel.text = NSLocalizedString(@"EZTTSEdit.PreviewFailed", nil);
        [self.view setNeedsLayout];
        return;
    }

    [self setSmallButton:self.overdubRecordButton
                   title:NSLocalizedString(@"EZTTSEdit.Stop", nil)];
    self.effectStatusLabel.text = [NSString stringWithFormat:
        NSLocalizedString(@"EZTTSEdit.RecordingOverdubAt", nil),
        [self preciseTimeString:0], [self preciseTimeString:punchIn]];
    for (UIButton *chip in self.effectChips) chip.enabled = NO;
    self.effectPreviewButton.enabled = NO;
    [self refreshOverdubPanelUI];
    [self startPlaybackTimer];
    [self.overdubTimer invalidate];
    self.overdubTimer = [NSTimer scheduledTimerWithTimeInterval:0.1
                                                          target:self
                                                        selector:@selector(overdubTimerFired:)
                                                        userInfo:nil
                                                         repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.overdubTimer forMode:NSRunLoopCommonModes];
    [self.view setNeedsLayout];
}

- (void)overdubTimerFired:(NSTimer *)timer {
    if (!self.overdubRecorder.isRecording) return;
    NSTimeInterval elapsed = self.overdubRecorder.currentTime;
    NSTimeInterval timeline = self.overdubRecordingStartTime + elapsed;
    self.effectStatusLabel.text = [NSString stringWithFormat:
        NSLocalizedString(@"EZTTSEdit.RecordingOverdubAt", nil),
        [self preciseTimeString:elapsed],
        [self preciseTimeString:timeline]];
    BOOL punchOutReached = self.overdubPunchOutTime >= 0 &&
        timeline >= self.overdubPunchOutTime;
    if (punchOutReached || elapsed >= kEZOverdubMaxTakeSeconds) {
        [self stopOverdubRecording];
    }
}

- (void)stopOverdubRecording {
    AVAudioRecorder *recorder = self.overdubRecorder;
    if (!recorder) return;
    NSTimeInterval recorded = recorder.currentTime;
    NSURL *takeURL = recorder.url;
    [recorder stop];
    [self.overdubTimer invalidate];
    self.overdubTimer = nil;
    [self.previewPlayer pause];
    [self stopPlaybackTimer];
    [self updatePlayhead];
    [self refreshTransportBar];
    NSError *sessionError = nil;
    EZActivatePlaybackAudioSession(&sessionError);
    self.overdubRecorder = nil;

    // A take under a tenth of a second is a stray tap, not a take.
    // Anything longer joins the saved draft at its punch-in time;
    // recording again punches in another take instead of replacing.
    if (recorded > 0.1) {
        [self.overdubDraftTakes addObject:@{
            @"file": takeURL.lastPathComponent,
            @"start": @(self.overdubRecordingStartTime),
            @"duration": @(recorded),
        }];
        [self saveOverdubDraft];
    } else {
        [[NSFileManager defaultManager] removeItemAtURL:takeURL error:nil];
    }
    [self setSmallButton:self.overdubRecordButton
                   title:NSLocalizedString(@"EZTTSEdit.Record", nil)];
    self.effectStatusLabel.text = self.overdubDraftTakes.count > 0
        ? NSLocalizedString(@"EZTTSEdit.OverdubReady", nil)
        : NSLocalizedString(@"EZTTSEdit.OverdubHint", nil);
    for (UIButton *chip in self.effectChips) chip.enabled = YES;
    self.effectPreviewButton.enabled = YES;
    [self refreshOverdubPanelUI];
    [self.view setNeedsLayout];
}

/// Mixes every draft take into the clip at its precise punch-in
/// time. Takes may run past the original end — the output buffer
/// grows to the latest take end, so the applied clip's length
/// becomes punch-in + take wherever that is longer than the
/// original (silence fills any gap). Linear resample to the clip
/// rate, short edge fades on each take, whole mix pulled down only
/// if the sum would clip. Preview writes a temp file; Apply bakes
/// in place on the undo stack and clears the draft.
- (void)renderOverdubMixPreviewOnly:(BOOL)previewOnly
                         completion:(void (^)(NSURL * _Nullable,
                                              EZTTSManifestEntry * _Nullable,
                                              NSError * _Nullable))completion {
    NSArray<NSDictionary *> *takes = [self.overdubDraftTakes copy];
    NSURL *dir = [self overdubDraftDirectoryURLCreating:NO];
    NSURL *sourceURL = self.audioURL;
    if (takes.count == 0 || !dir) {
        completion(nil, nil,
            [self errorWithCode:-33 message:NSLocalizedString(@"EZTTSEdit.OverdubHint", nil)]);
        return;
    }
    float level = [self effectSliderValueForKind:EZEffectKindOverdub row:0] / 100.0f;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *openError = nil;
        AVAudioFile *sourceFile = [[AVAudioFile alloc] initForReading:sourceURL error:&openError];
        if (!sourceFile) { completion(nil, nil, openError); return; }
        AVAudioFormat *format = sourceFile.processingFormat;
        double sampleRate = format.sampleRate > 0 ? format.sampleRate : 44100;
        AVAudioFrameCount sourceFrames = (AVAudioFrameCount)sourceFile.length;
        if (sourceFrames == 0) {
            completion(nil, nil,
                [self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]);
            return;
        }
        // Read every take first and size the output to the latest
        // take end, so the clip extends instead of clipping takes.
        NSMutableArray<AVAudioPCMBuffer *> *takeBuffers = [NSMutableArray array];
        NSMutableArray<NSNumber *> *takeStartFrames = [NSMutableArray array];
        int64_t outputFrames64 = sourceFrames;
        NSTimeInterval sourceDuration = sourceFrames / sampleRate;
        for (NSDictionary *take in takes) {
            NSURL *takeURL = [dir URLByAppendingPathComponent:take[@"file"]];
            AVAudioFile *takeFile = [[AVAudioFile alloc] initForReading:takeURL
                                                                 error:&openError];
            if (!takeFile) { completion(nil, nil, openError); return; }
            AVAudioFrameCount takeFrames = (AVAudioFrameCount)takeFile.length;
            AVAudioPCMBuffer *takeBuffer = [[AVAudioPCMBuffer alloc]
                initWithPCMFormat:takeFile.processingFormat
                    frameCapacity:MAX(takeFrames, 1)];
            NSError *readError = nil;
            if (!takeBuffer ||
                (takeFrames > 0 &&
                 ![takeFile readIntoBuffer:takeBuffer error:&readError])) {
                completion(nil, nil, readError ?:
                    [self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]);
                return;
            }
            takeBuffer.frameLength = takeFrames;
            NSTimeInterval start = MAX(0, MIN([take[@"start"] doubleValue],
                sourceDuration + kEZOverdubMaxPunchPastEndSeconds));
            int64_t startFrame = llround(start * sampleRate);
            double rateRatio = takeFile.processingFormat.sampleRate / sampleRate;
            int64_t mixFrames = MIN((int64_t)(takeFrames / MAX(rateRatio, 0.01)),
                (int64_t)llround(kEZOverdubMaxTakeSeconds * sampleRate));
            outputFrames64 = MAX(outputFrames64, startFrame + mixFrames);
            [takeBuffers addObject:takeBuffer];
            [takeStartFrames addObject:@(startFrame)];
        }
        AVAudioFrameCount outputFrames = (AVAudioFrameCount)outputFrames64;
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format
                                                                 frameCapacity:outputFrames];
        AVAudioPCMBuffer *sourceBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format
                                                                       frameCapacity:sourceFrames];
        NSError *readError = nil;
        if (!buffer || !sourceBuffer ||
            ![sourceFile readIntoBuffer:sourceBuffer error:&readError]) {
            completion(nil, nil, readError ?:
                [self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]);
            return;
        }
        buffer.frameLength = outputFrames;
        sourceBuffer.frameLength = sourceFrames;
        if (!buffer.floatChannelData || !sourceBuffer.floatChannelData) {
            completion(nil, nil,
                [self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]);
            return;
        }
        for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
            memset(buffer.floatChannelData[ch], 0,
                   outputFrames * sizeof(float));
            memcpy(buffer.floatChannelData[ch],
                   sourceBuffer.floatChannelData[ch],
                   sourceFrames * sizeof(float));
        }
        for (NSUInteger t = 0; t < takeBuffers.count; t++) {
            AVAudioPCMBuffer *takeBuffer = takeBuffers[t];
            AVAudioFormat *takeFormat = takeBuffer.format;
            AVAudioFrameCount takeFrames = takeBuffer.frameLength;
            if (takeFrames == 0 || !takeBuffer.floatChannelData) continue;
            int64_t startFrame = [takeStartFrames[t] longLongValue];
            double rateRatio = takeFormat.sampleRate / sampleRate;
            int64_t mixFrames = MIN((int64_t)(takeFrames / MAX(rateRatio, 0.01)),
                (int64_t)llround(kEZOverdubMaxTakeSeconds * sampleRate));
            mixFrames = MIN(mixFrames, outputFrames64 - startFrame);
            if (mixFrames <= 0) continue;
            int64_t fadeFrames = MIN((int64_t)(0.010 * sampleRate), mixFrames / 2);
            for (int64_t i = 0; i < mixFrames; i++) {
                double takePosition = i * rateRatio;
                AVAudioFrameCount takeIndex = MIN((AVAudioFrameCount)takePosition,
                                                  takeFrames - 1);
                float fraction = (float)(takePosition - takeIndex);
                AVAudioFrameCount nextIndex = MIN(takeIndex + 1, takeFrames - 1);
                float fade = 1.0f;
                if (fadeFrames > 0 && i < fadeFrames) {
                    fade = MIN(fade, 0.5f - 0.5f * cosf((float)M_PI * i / fadeFrames));
                }
                if (fadeFrames > 0 && i >= mixFrames - fadeFrames) {
                    fade = MIN(fade, 0.5f + 0.5f *
                        cosf((float)M_PI * (i - (mixFrames - fadeFrames)) / fadeFrames));
                }
                for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
                    AVAudioChannelCount takeChannel =
                        MIN(ch, takeFormat.channelCount - 1);
                    float sample = takeBuffer.floatChannelData[takeChannel][takeIndex] * (1.0f - fraction) +
                                   takeBuffer.floatChannelData[takeChannel][nextIndex] * fraction;
                    buffer.floatChannelData[ch][startFrame + i] +=
                        sample * level * fade;
                }
            }
        }
        float peak = 0;
        for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
            for (AVAudioFrameCount i = 0; i < outputFrames; i++) {
                peak = MAX(peak, fabsf(buffer.floatChannelData[ch][i]));
            }
        }
        if (peak > 0.99f) {
            float scale = 0.99f / peak;
            for (AVAudioChannelCount ch = 0; ch < format.channelCount; ch++) {
                for (AVAudioFrameCount i = 0; i < outputFrames; i++) {
                    buffer.floatChannelData[ch][i] *= scale;
                }
            }
        }
        [self finishTransformedBuffer:buffer format:format
                          previewOnly:previewOnly completion:completion];
    });
}

- (void)setupNoiseSection {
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
    for (UIButton *chip in self.effectChips) chip.enabled = NO;
    for (UISlider *slider in self.effectSliders) slider.enabled = NO;
    for (UIButton *preset in self.eqPresetButtons) preset.enabled = NO;
    self.overdubRecordButton.enabled = NO;
    self.overdubPunchInButton.enabled = NO;
    self.overdubPunchOutButton.enabled = NO;
    self.overdubDeleteLastTakeButton.enabled = NO;
    self.overdubDiscardDraftButton.enabled = NO;
    self.effectPreviewButton.enabled = NO;
    self.effectApplyButton.enabled = NO;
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
/// Apply path kept for the speed bake: render and bake in place.
- (void)applyEffectNodes:(NSArray<AVAudioUnit *> *)effectNodes
              tailSeconds:(NSTimeInterval)tailSeconds
               frameScale:(CGFloat)frameScale
           selectionStart:(CGFloat)selectionStart
             selectionEnd:(CGFloat)selectionEnd
               completion:(void (^)(EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion
{
    [self renderEffectNodes:effectNodes tailSeconds:tailSeconds frameScale:frameScale
             selectionStart:selectionStart selectionEnd:selectionEnd previewOnly:NO
                 completion:^(NSURL *url, EZTTSManifestEntry *entry, NSError *error) {
        completion(entry, error);
    }];
}

/// previewOnly renders the identical selection compositing to a temp
/// file and hands back its URL without touching the clip; otherwise
/// the render replaces the clip audio in place (undo snapshot).
- (void)renderEffectNodes:(NSArray<AVAudioUnit *> *)effectNodes
              tailSeconds:(NSTimeInterval)tailSeconds
               frameScale:(CGFloat)frameScale
           selectionStart:(CGFloat)selectionStart
             selectionEnd:(CGFloat)selectionEnd
              previewOnly:(BOOL)previewOnly
               completion:(void (^)(NSURL * _Nullable, EZTTSManifestEntry * _Nullable, NSError * _Nullable))completion
{
    NSURL *sourceURL = self.audioURL;
    void (^finish)(EZTTSManifestEntry *, NSError *) =
        ^(EZTTSManifestEntry *entry, NSError *error) { completion(nil, entry, error); };

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *openError;
        AVAudioFile *sourceFile = [[AVAudioFile alloc] initForReading:sourceURL error:&openError];
        if (!sourceFile) { [self finishBackgroundWork:finish entry:nil error:openError]; return; }

        AVAudioFormat *format = sourceFile.processingFormat;
        AVAudioFrameCount sourceFrameCount = (AVAudioFrameCount)sourceFile.length;
        AVAudioPCMBuffer *sourceBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:sourceFrameCount];
        if (!sourceBuffer) { [self finishBackgroundWork:finish entry:nil error:[self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]]; return; }

        NSError *readError;
        if (![sourceFile readIntoBuffer:sourceBuffer error:&readError]) { [self finishBackgroundWork:finish entry:nil error:readError]; return; }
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
                [self finishBackgroundWork:finish entry:nil error:[self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]];
                return;
            }
            inputBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:regionFrames];
            if (!inputBuffer || !inputBuffer.floatChannelData) {
                [self finishBackgroundWork:finish entry:nil error:[self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]];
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
        if (!enabled) { [self finishBackgroundWork:finish entry:nil error:manualRenderError]; return; }

        [engine prepare];
        NSError *startError;
        if (![engine startAndReturnError:&startError]) { [self finishBackgroundWork:finish entry:nil error:startError]; return; }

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
                [self finishBackgroundWork:finish entry:nil error:[self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]];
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
            NSString *tempName = [NSString stringWithFormat:@"effect_%@.caf", NSUUID.UUID.UUIDString];
            outputURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tempName]];
            [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
            NSError *writeSetupError;
            outputFile = [[AVAudioFile alloc] initForWriting:outputURL
                                                    settings:format.settings
                                                commonFormat:format.commonFormat
                                                 interleaved:format.isInterleaved
                                                       error:&writeSetupError];
            if (!outputFile) { [engine stop]; [self finishBackgroundWork:finish entry:nil error:writeSetupError]; return; }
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

        if (renderLoopError) { [self finishBackgroundWork:finish entry:nil error:renderLoopError]; return; }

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
                [self finishBackgroundWork:finish entry:nil error:[self errorWithCode:-30 message:NSLocalizedString(@"EZTTSEdit.CouldnTAllocateASourceBuffer", nil)]];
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

            NSString *tempName = [NSString stringWithFormat:@"effect_%@.caf", NSUUID.UUID.UUIDString];
            outputURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tempName]];
            [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
            NSError *writeSetupError;
            outputFile = [[AVAudioFile alloc] initForWriting:outputURL
                                                    settings:format.settings
                                                commonFormat:format.commonFormat
                                                 interleaved:format.isInterleaved
                                                       error:&writeSetupError];
            if (!outputFile) { [self finishBackgroundWork:finish entry:nil error:writeSetupError]; return; }
            NSError *writeError;
            if (![outputFile writeFromBuffer:outputBuffer error:&writeError]) {
                [self finishBackgroundWork:finish entry:nil error:writeError];
                return;
            }
        }

        outputFile = nil; // close before reading back / preview playback
        NSData *audioData = previewOnly ? nil : [NSData dataWithContentsOfURL:outputURL];
        if (!previewOnly && outputURL) {
            [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
        }
        if (!previewOnly && !audioData) { [self finishBackgroundWork:finish entry:nil error:[self errorWithCode:-32 message:NSLocalizedString(@"EZTTSEdit.CouldnTReadBackTheProcessed", nil)]]; return; }

        if (previewOnly) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(outputURL, nil, nil); });
            return;
        }
        [self replaceEditedAudioData:audioData extension:@"caf"
                          completion:^(EZTTSManifestEntry *entry, NSError *error) {
            completion(nil, entry, error);
        }];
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
    CGFloat regionButtonWidth = (width - 16) / 3.0;
    CGFloat regionY = fadeY + fadeButtonHeight + 8;
    self.cutButton.frame = CGRectMake(margin, regionY, regionButtonWidth, fadeButtonHeight);
    self.pasteButton.frame = CGRectMake(margin + regionButtonWidth + 8, regionY, regionButtonWidth, fadeButtonHeight);
    self.deleteRegionButton.frame = CGRectMake(margin + (regionButtonWidth + 8) * 2, regionY, regionButtonWidth, fadeButtonHeight);
    y = regionY + fadeButtonHeight + 28;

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

    // Effects section: chip grid, then only the open effect's panel.
    self.effectsSectionLabel.frame = CGRectMake(margin, y, width, 16);
    y = CGRectGetMaxY(self.effectsSectionLabel.frame) + 8;
    CGFloat chipWidth = (width - 24) / 4.0;
    CGFloat chipHeight = 64; // icon + two full-size title lines
    for (NSUInteger i = 0; i < self.effectChips.count; i++) {
        CGFloat chipX = margin + (i % 4) * (chipWidth + 8);
        CGFloat chipY = y + (i / 4) * (chipHeight + 8);
        self.effectChips[i].frame = CGRectMake(chipX, chipY, chipWidth, chipHeight);
    }
    y += chipHeight * 2 + 8 + 12;
    if (self.effectPanel.hidden) {
        CGSize hintSize = [self.effectsHintLabel sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)];
        self.effectsHintLabel.frame = CGRectMake(margin, y, width, hintSize.height);
        y = CGRectGetMaxY(self.effectsHintLabel.frame) + 28;
    } else {
        CGFloat panelWidth = width;
        CGFloat innerWidth = panelWidth - 24;
        CGFloat panelY = 12;
        CGSize statusSize = [self.effectStatusLabel sizeThatFits:CGSizeMake(innerWidth, CGFLOAT_MAX)];
        self.effectStatusLabel.frame = CGRectMake(12, panelY, innerWidth, statusSize.height);
        panelY = CGRectGetMaxY(self.effectStatusLabel.frame) + 10;
        NSInteger rows = [self effectSliderCountForKind:self.selectedEffect];
        for (NSInteger row = 0; row < rows; row++) {
            self.effectSliderNameLabels[row].frame =
                CGRectMake(12, panelY, innerWidth - 104, 18);
            self.effectSliderValueLabels[row].frame =
                CGRectMake(12 + innerWidth - 100, panelY, 100, 18);
            self.effectSliders[row].frame = CGRectMake(12, panelY + 18, innerWidth, 24);
            panelY += 48;
        }
        if (self.selectedEffect == EZEffectKindEQ) {
            CGFloat presetWidth = (innerWidth - 16) / 3.0;
            for (NSInteger i = 0; i < 3; i++) {
                self.eqPresetButtons[i].frame =
                    CGRectMake(12 + i * (presetWidth + 8), panelY, presetWidth, 56);
            }
            panelY += 56 + 12;
        }
        if (self.selectedEffect == EZEffectKindOverdub) {
            CGFloat punchWidth = (innerWidth - 8) / 2.0;
            self.overdubPunchInButton.frame = CGRectMake(12, panelY, punchWidth, 52);
            self.overdubPunchOutButton.frame =
                CGRectMake(12 + punchWidth + 8, panelY, punchWidth, 52);
            panelY += 52 + 12;
            self.overdubRecordButton.frame = CGRectMake(12, panelY, innerWidth, 52);
            panelY += 52 + 12;
            if (self.overdubDraftTakes.count > 0) {
                CGSize draftSize = [self.overdubDraftLabel
                    sizeThatFits:CGSizeMake(innerWidth, CGFLOAT_MAX)];
                self.overdubDraftLabel.frame =
                    CGRectMake(12, panelY, innerWidth, draftSize.height);
                panelY += draftSize.height + 12;
                self.overdubDeleteLastTakeButton.frame =
                    CGRectMake(12, panelY, punchWidth, 52);
                self.overdubDiscardDraftButton.frame =
                    CGRectMake(12 + punchWidth + 8, panelY, punchWidth, 52);
                panelY += 52 + 12;
            }
        }
        CGFloat previewWidth = (innerWidth - 8) / 2.0;
        self.effectPreviewButton.frame = CGRectMake(12, panelY, previewWidth, 52);
        self.effectApplyButton.frame =
            CGRectMake(12 + previewWidth + 8, panelY, previewWidth, 52);
        panelY += 52 + 12;
        self.effectPanel.frame = CGRectMake(margin, y, panelWidth, panelY);
        y = CGRectGetMaxY(self.effectPanel.frame) + 28;
    }

    CGFloat effectButtonHeight = 56;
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

    if (!self.unsavedLabel.hidden) {
        CGFloat pillWidth = ceil([self.unsavedLabel sizeThatFits:
            CGSizeMake(CGFLOAT_MAX, 28)].width) + 28;
        self.unsavedLabel.frame = CGRectMake(
            (self.view.bounds.size.width - pillWidth) / 2.0,
            self.view.bounds.size.height - self.view.safeAreaInsets.bottom - 44,
            pillWidth, 28);
        [self.view bringSubviewToFront:self.unsavedLabel];
    }
    if (self.choiceOverlay) {
        self.choiceOverlay.frame = self.view.bounds;
        [self.view bringSubviewToFront:self.choiceOverlay];
    }
}

@end
