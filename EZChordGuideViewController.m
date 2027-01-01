// EZChordGuideViewController.m
// "How to play X on Y": on-device chord analysis (chroma template
// matching + Viterbi smoothing — a prototype, not BTC/Basic Pitch
// yet), optional Whisper lyrics, easy/original/skilled variation
// shaping, play-along
// with speed + key transpose, PDF/text/MIDI export, and a History tab
// that saves each guide with its audio for reopening. Analysis is
// free and local; only the optional lyric transcription uses coins.

#import "EZChordGuideViewController.h"
#import "EZTheme.h"
#import "EZAuthManager.h"
#import "EZSupabaseConfig.h"
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Speech/Speech.h>
#import <float.h>

static NSString *EZCG(NSString *key, NSString *fallback) {
    return NSLocalizedStringWithDefaultValue(key, nil, [NSBundle mainBundle], fallback, nil);
}

// The Play Along scrubber must not read as another settings slider:
// the speed slider directly below it is a gold track with a round
// gold knob, so the scrubber is a tick ruler with a white playhead
// handle instead — an I-beam bar flanked by chevrons pointing both
// ways, the universal "drag me forwards or backwards" shape. No
// gold track at all; ticks already played light up ice blue, the
// rest stay faint, and the chevrons turn gold only while a finger
// is on the handle.
static const CGFloat kEZScrubberThumbWidth = 46.0;

@interface EZChordScrubberRulerView : UIView
@property (nonatomic, assign) double progress;  // 0...1
@end

@implementation EZChordScrubberRulerView
- (void)setProgress:(double)progress {
    double clamped = MIN(1.0, MAX(0.0, progress));
    if (fabs(clamped - _progress) < 0.001) return;
    _progress = clamped;
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    // The slider thumb center travels inset by half the thumb width
    // at each end, so the ruler spans that same travel and the lit
    // ticks always end exactly under the playhead bar.
    CGFloat inset = kEZScrubberThumbWidth / 2.0;
    CGFloat left = inset;
    CGFloat right = CGRectGetWidth(rect) - inset;
    if (right <= left) return;
    CGFloat midY = CGRectGetMidY(rect);
    CGFloat playheadX = left + (right - left) * (CGFloat)self.progress;
    CGContextSetLineCap(ctx, kCGLineCapRound);
    // Faint baseline the ticks hang from.
    CGContextSetStrokeColorWithColor(ctx,
        [[UIColor whiteColor] colorWithAlphaComponent:0.14].CGColor);
    CGContextSetLineWidth(ctx, 1.0);
    CGContextMoveToPoint(ctx, left, midY);
    CGContextAddLineToPoint(ctx, right, midY);
    CGContextStrokePath(ctx);
    UIColor *played = [UIColor colorWithRed:0.55 green:0.85 blue:1.0 alpha:0.95];
    UIColor *upcoming = [[UIColor whiteColor] colorWithAlphaComponent:0.30];
    CGFloat spacing = 8.0;
    NSInteger tick = 0;
    for (CGFloat x = left; x <= right + 0.5; x += spacing, tick++) {
        BOOL major = (tick % 5 == 0);
        CGFloat half = major ? 9.0 : 5.0;
        CGContextSetStrokeColorWithColor(ctx,
            (x <= playheadX ? played : upcoming).CGColor);
        CGContextSetLineWidth(ctx, major ? 2.0 : 1.5);
        CGContextMoveToPoint(ctx, x, midY - half);
        CGContextAddLineToPoint(ctx, x, midY + half);
        CGContextStrokePath(ctx);
    }
}
@end

static UIImage *EZChordScrubberThumbImage(BOOL highlighted) {
    CGSize size = CGSizeMake(kEZScrubberThumbWidth, 40.0);
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *rendererContext) {
        CGContextRef ctx = rendererContext.CGContext;
        CGFloat midX = size.width / 2.0;
        CGFloat midY = size.height / 2.0;
        UIColor *chevronColor = highlighted
            ? [EZTheme goldColor]
            : [UIColor colorWithRed:0.55 green:0.85 blue:1.0 alpha:1.0];
        // Chevrons pointing outwards, away from the bar: drag either
        // way to scrub.
        CGContextSetStrokeColorWithColor(ctx, chevronColor.CGColor);
        CGContextSetLineWidth(ctx, 3.5);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextMoveToPoint(ctx, midX - 13.0, midY - 8.0);
        CGContextAddLineToPoint(ctx, midX - 20.0, midY);
        CGContextAddLineToPoint(ctx, midX - 13.0, midY + 8.0);
        CGContextStrokePath(ctx);
        CGContextMoveToPoint(ctx, midX + 13.0, midY - 8.0);
        CGContextAddLineToPoint(ctx, midX + 20.0, midY);
        CGContextAddLineToPoint(ctx, midX + 13.0, midY + 8.0);
        CGContextStrokePath(ctx);
        // The playhead itself: a tall white I-beam, nothing like the
        // round knob on the speed slider below.
        CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
        UIBezierPath *bar = [UIBezierPath
            bezierPathWithRoundedRect:CGRectMake(midX - 2.5, 3.0, 5.0,
                                                 size.height - 6.0)
                         cornerRadius:2.5];
        [bar fill];
        UIBezierPath *topCap = [UIBezierPath
            bezierPathWithRoundedRect:CGRectMake(midX - 7.0, 3.0, 14.0, 4.0)
                         cornerRadius:2.0];
        [topCap fill];
        UIBezierPath *bottomCap = [UIBezierPath
            bezierPathWithRoundedRect:CGRectMake(midX - 7.0,
                                                 size.height - 7.0,
                                                 14.0, 4.0)
                         cornerRadius:2.0];
        [bottomCap fill];
    }];
}

static UIImage *EZChordScrubberClearTrackImage(void) {
    static UIImage *image; static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIGraphicsImageRendererFormat *format =
            [UIGraphicsImageRendererFormat defaultFormat];
        format.opaque = NO;
        UIGraphicsImageRenderer *renderer =
            [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(1, 1)
                                                   format:format];
        image = [renderer imageWithActions:
            ^(UIGraphicsImageRendererContext *rendererContext) {
            [[UIColor clearColor] setFill];
            UIRectFill(CGRectMake(0, 0, 1, 1));
        }];
    });
    return image;
}
static NSArray<NSString *> *EZNoteNames(void) {
    return @[@"C", @"C#", @"D", @"D#", @"E", @"F", @"F#", @"G", @"G#", @"A", @"A#", @"B"];
}
// quality index: 0 maj, 1 min, 2 dom7, 3 maj7, 4 min7, 5 dim, 6 aug, 7 sus4
static NSArray<NSString *> *EZQualitySuffixes(void) {
    return @[@"", @"m", @"7", @"maj7", @"m7", @"dim", @"aug", @"sus4"];
}
static const int kEZQualityTones[8][4] = {
    {0, 4, 7, -1}, {0, 3, 7, -1}, {0, 4, 7, 10},
    {0, 4, 7, 11}, {0, 3, 7, 10}, {0, 3, 6, -1},
    {0, 4, 8, -1}, {0, 5, 7, -1},
};

// Basic audio-to-MIDI: per-frame note salience (fundamental plus
// weighted harmonics, with octave/fifth suppression so a note's
// overtones do not spawn duplicate notes above it) segmented into
// note events, and band-onset drum hits (kick/snare/hat) classified
// by which frequency band jumped. A prototype transcription, not
// Basic Pitch: dense mixes will contain wrong and missing notes.
static int EZCompareFloats(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

static NSArray<NSDictionary *> *EZMidiNoteEvents(
        const float *salience, const float *fundamental,
        NSUInteger frameCount, NSUInteger noteCount, int firstNote,
        double frameSeconds, double offsetSeconds) {
    float *adjusted = calloc(frameCount * noteCount, sizeof(float));
    unsigned char *active = calloc(frameCount * noteCount, 1);
    float *frameMax = calloc(frameCount, sizeof(float));
    if (!adjusted || !active || !frameMax) {
        free(adjusted); free(active); free(frameMax);
        return @[];
    }
    float globalMax = 0;
    for (NSUInteger f = 0; f < frameCount; f++) {
        for (NSUInteger i = 0; i < noteCount; i++) {
            float value = salience[f * noteCount + i];
            // The fundamental must carry the salience: a candidate
            // whose energy is only harmonics of other notes is a
            // subharmonic ghost, not a played note.
            if (fundamental[f * noteCount + i] <= 0.38f * value) value = 0;
            else {
                if (i >= 12) value -= 0.65f * salience[f * noteCount + i - 12];
                if (i >= 19) value -= 0.30f * salience[f * noteCount + i - 19];
                value = MAX(0, value);
            }
            adjusted[f * noteCount + i] = value;
            frameMax[f] = MAX(frameMax[f], value);
            globalMax = MAX(globalMax, value);
        }
    }
    if (globalMax <= 0) {
        free(adjusted); free(active); free(frameMax);
        return @[];
    }
    for (NSUInteger f = 0; f < frameCount; f++) {
        float threshold = MAX(0.20f * frameMax[f], 0.045f * globalMax);
        for (NSUInteger i = 0; i < noteCount; i++) {
            float value = adjusted[f * noteCount + i];
            if (value <= threshold) continue;
            // Local maximum across semitones: spectral leakage
            // otherwise lights up both neighbors of every note.
            if (i > 0 && value < adjusted[f * noteCount + i - 1]) continue;
            if (i + 1 < noteCount &&
                value < adjusted[f * noteCount + i + 1]) continue;
            active[f * noteCount + i] = 1;
        }
    }
    NSMutableArray<NSDictionary *> *events = [NSMutableArray array];
    for (NSUInteger i = 0; i < noteCount; i++) {
        NSUInteger f = 0;
        while (f < frameCount) {
            if (!active[f * noteCount + i]) { f++; continue; }
            NSUInteger start = f;
            float peak = 0;
            while (f < frameCount &&
                   (active[f * noteCount + i] ||
                    (f + 1 < frameCount && active[(f + 1) * noteCount + i]))) {
                peak = MAX(peak, adjusted[f * noteCount + i]);
                f++;
            }
            double seconds = (f - start) * frameSeconds;
            if (seconds >= 0.09) {
                NSInteger velocity = (NSInteger)lround(
                    40 + 70 * peak / globalMax);
                [events addObject:@{
                    @"start": @(start * frameSeconds + offsetSeconds),
                    @"end": @(f * frameSeconds + offsetSeconds),
                    @"note": @(firstNote + (int)i),
                    @"velocity": @(MAX(1, MIN(127, velocity))),
                }];
            }
        }
    }
    free(adjusted); free(active); free(frameMax);
    [events sortUsingComparator:^NSComparisonResult(
            NSDictionary *a, NSDictionary *b) {
        double sa = [a[@"start"] doubleValue];
        double sb = [b[@"start"] doubleValue];
        if (sa != sb) return sa < sb ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"note"] compare:b[@"note"]];
    }];
    return events;
}

static NSArray<NSDictionary *> *EZMidiDrumEvents(
        const float *bands, NSUInteger frameCount,
        double frameSeconds, double offsetSeconds) {
    // bands[f][0..2] = RMS in low (kick), mid (snare body), and
    // high (hat/snare noise) ranges. Onsets are band-energy jumps,
    // normalized per band so a quiet hat can still register beside
    // a loud kick; classification is by which bands jumped.
    float *onset = calloc(frameCount * 3, sizeof(float));
    float *column = malloc(sizeof(float) * frameCount);
    if (!onset || !column) { free(onset); free(column); return @[]; }
    float scale[3] = {0, 0, 0};
    for (int b = 0; b < 3; b++) {
        for (NSUInteger f = 0; f < frameCount; f++) {
            float jump = f ? bands[f * 3 + b] - bands[(f - 1) * 3 + b] : 0;
            onset[f * 3 + b] = MAX(0, jump);
            column[f] = onset[f * 3 + b];
        }
        qsort(column, frameCount, sizeof(float), EZCompareFloats);
        scale[b] = column[(NSUInteger)(0.99 * (frameCount - 1))];
    }
    free(column);
    NSMutableArray<NSDictionary *> *events = [NSMutableArray array];
    NSInteger lastHit = -100;
    for (NSUInteger f = 1; f + 1 < frameCount; f++) {
        float norm[3], score = 0;
        for (int b = 0; b < 3; b++) {
            norm[b] = scale[b] > 0 ? onset[f * 3 + b] / scale[b] : 0;
            score = MAX(score, norm[b]);
        }
        if (score <= 0.35f) continue;
        float prev = 0, next = 0;
        for (int b = 0; b < 3; b++) {
            if (scale[b] > 0) {
                prev = MAX(prev, onset[(f - 1) * 3 + b] / scale[b]);
                next = MAX(next, onset[(f + 1) * 3 + b] / scale[b]);
            }
        }
        if (score < prev || score < next) continue;
        if ((NSInteger)f - lastHit <= 3) continue;
        lastHit = (NSInteger)f;
        // Kick owns the low band; a snare jumps mid and high
        // together; a hat jumps high alone.
        int note = 42;
        if (norm[0] >= norm[1] && norm[0] >= norm[2]) note = 36;
        else if (norm[1] > 0.12f) note = 38;
        NSInteger velocity = (NSInteger)lround(
            50 + 60 * MIN(score, 1.2f) / 1.2f);
        [events addObject:@{
            @"start": @(f * frameSeconds + offsetSeconds),
            @"note": @(note),
            @"velocity": @(MAX(1, MIN(127, velocity))),
        }];
    }
    free(onset);
    return events;
}

// Instrument picker behind the single Instrument pill, laid out like
// the dubbing source picker: one inset-grouped list, checkmark on the
// current instrument. No system action sheet.
@interface EZChordInstrumentPickerViewController : UITableViewController
@property (nonatomic, strong) NSArray<NSString *> *titles;
@property (nonatomic, assign) NSInteger selectedIndex;
@property (nonatomic, copy, nullable) void (^onSelect)(NSInteger index);
@end

@implementation EZChordInstrumentPickerViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = EZCG(@"EZChordGuide.Instrument", @"Instrument");
    self.view.backgroundColor = [EZTheme backgroundColor];
    self.tableView.backgroundColor = [EZTheme backgroundColor];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                             target:self action:@selector(dismissPicker)];
}

- (void)dismissPicker {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.titles.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell =
        [tableView dequeueReusableCellWithIdentifier:@"EZChordInstrumentCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleDefault
          reuseIdentifier:@"EZChordInstrumentCell"];
    }
    cell.backgroundColor = [EZTheme cardColor];
    cell.textLabel.text = self.titles[(NSUInteger)indexPath.row];
    cell.textLabel.font =
        [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
    cell.textLabel.textColor = [EZTheme primaryTextColor];
    cell.accessoryType = indexPath.row == self.selectedIndex
        ? UITableViewCellAccessoryCheckmark
        : UITableViewCellAccessoryNone;
    cell.tintColor = [EZTheme goldColor];
    return cell;
}

- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    void (^onSelect)(NSInteger) = self.onSelect;
    NSInteger index = indexPath.row;
    [self dismissViewControllerAnimated:YES completion:^{
        if (onSelect) onSelect(index);
    }];
}

@end

@interface EZChordGuideViewController () <UIDocumentPickerDelegate, UITextFieldDelegate, UITextViewDelegate, UIPickerViewDelegate, UIPickerViewDataSource, AVAudioRecorderDelegate>
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, strong) UITextField *songField;
@property (nonatomic, strong) UILabel *fileLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *nowChordLabel;
@property (nonatomic, strong) UITextView *guideView;
@property (nonatomic, strong) UIButton *guideLockButton;
@property (nonatomic, assign) BOOL guideEditing;
@property (nonatomic, copy) NSString *customGuideText;
@property (nonatomic, strong) UITextView *lyricsInput;
@property (nonatomic, strong) UIButton *instrumentButton;
@property (nonatomic, assign) NSInteger selectedInstrument;
@property (nonatomic, strong) UISegmentedControl *variationControl;
@property (nonatomic, strong) UISwitch *whisperSwitch;
@property (nonatomic, strong) UISlider *speedSlider;
@property (nonatomic, strong) UILabel *speedLabel;
@property (nonatomic, strong) UIStepper *keyStepper;
@property (nonatomic, strong) UILabel *keyLabel;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) UILabel *playbackCurrentTimeLabel;
@property (nonatomic, strong) UILabel *playbackDurationLabel;
@property (nonatomic, strong) UISlider *playbackPositionSlider;
@property (nonatomic, strong) EZChordScrubberRulerView *playbackRulerView;
@property (nonatomic, assign) BOOL scrubbingPlayback;
@property (nonatomic, assign) double playbackDuration;
@property (nonatomic, strong) NSURL *audioURL;
@property (nonatomic, strong) NSArray<NSDictionary *> *segments;   // start,end,root,quality,confidence
@property (nonatomic, strong) NSArray<NSDictionary *> *lyricLines; // start,text
// YES only when the lyric timing came from recognized, explicit, or
// transcribed vocal times. An even spread with no anchors is not
// evidence that vocals start after an intro, so guideText must not
// label one from it.
@property (nonatomic, assign) BOOL lyricTimingAnchored;
@property (nonatomic, strong) SFSpeechRecognizer *lyricAlignRecognizer;
@property (nonatomic, strong) SFSpeechRecognitionTask *lyricAlignTask;
@property (nonatomic, copy) NSString *detectedKey;
@property (nonatomic, assign) double detectedTempo;
@property (nonatomic, assign) double duration;
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioPlayerNode *playerNode;
@property (nonatomic, strong) AVAudioUnitTimePitch *timePitch;
@property (nonatomic, strong) AVAudioFile *playFile;
@property (nonatomic, assign) BOOL playing;
@property (nonatomic, assign) BOOL playbackScheduled;
@property (nonatomic, assign) NSUInteger playbackGeneration;
@property (nonatomic, assign) double playbackRate;
@property (nonatomic, assign) double playOffset;
@property (nonatomic, assign) NSTimeInterval playStartedAt;
// Wall time of the user's last Play/Restart tap, and whether an
// audio-session interruption is in progress. The configuration-
// change recovery below may only auto-resume a tap the user just
// made, never a route loss or interruption mid-song.
@property (nonatomic, assign) NSTimeInterval lastPlayTapAt;
@property (nonatomic, assign) BOOL playbackInterrupted;
@property (nonatomic, strong) NSTimer *tickTimer;
@property (nonatomic, strong) AVAudioRecorder *recorder;
@property (nonatomic, strong) UIButton *pickAudioButton;
@property (nonatomic, strong) UIButton *recordButton;
@property (nonatomic, strong) UIButton *analyzeButton;
@property (nonatomic, strong) UIView *recordingPanel;
@property (nonatomic, strong) UILabel *recordingStateLabel;
@property (nonatomic, strong) UILabel *recordingTimerLabel;
@property (nonatomic, strong) UIProgressView *recordingLevelView;
@property (nonatomic, strong) UILabel *recordingLevelLabel;
@property (nonatomic, strong) UILabel *recordingFileLabel;
@property (nonatomic, strong) UIButton *recordPauseButton;
@property (nonatomic, strong) UIButton *recordStopButton;
@property (nonatomic, strong) NSTimer *recordTimer;
@property (nonatomic, assign) BOOL recordStartPending;
@property (nonatomic, assign) BOOL recordPaused;
@property (nonatomic, assign) NSUInteger recordStartGeneration;
@property (nonatomic, copy) NSString *recordingTitle;
@property (nonatomic, copy) NSString *recordingFileTitle;
@property (nonatomic, assign) float recordingPeakDB;
@property (nonatomic, assign) float recordingDisplayLevel;
@property (nonatomic, assign) BOOL analyzing;
@property (nonatomic, assign) BOOL exportingGuide;
@property (nonatomic, strong) NSArray<NSDictionary *> *cachedMidiNotes;
@property (nonatomic, strong) NSArray<NSDictionary *> *cachedMidiDrums;
@property (nonatomic, strong) NSURL *cachedMidiURL;
@property (nonatomic, assign) NSUInteger analysisGeneration;
// Menu, Tuner, Chord Workshop, History
@property (nonatomic, strong) NSArray<UIButton *> *menuButtons;
@property (nonatomic, assign) NSInteger selectedTab;
@property (nonatomic, strong) NSArray<UIView *> *guideSubviews;
@property (nonatomic, strong) UIStackView *tunerStack;
@property (nonatomic, strong) UIStackView *workshopStack;
@property (nonatomic, strong) UIStackView *historyStack;
@property (nonatomic, strong) UIStackView *historyListStack;
@property (nonatomic, strong) UILabel *historyStatusLabel;
@property (nonatomic, strong) NSArray<NSDictionary *> *historyEntries;
@property (nonatomic, copy) NSString *pendingDeleteHistoryID;
@property (nonatomic, copy) NSString *currentHistoryID;
// Assigned at the first save attempt and reused on retry, so a
// failed first save is retried by later edits instead of being
// stranded with no ID. Distinct from historySaveSuppressed, which
// means the user deleted this guide's entry on purpose.
@property (nonatomic, copy) NSString *pendingHistoryID;
@property (nonatomic, assign) BOOL historySaveSuppressed;
@property (nonatomic, assign) BOOL historySaveInFlight;
@property (nonatomic, assign) BOOL historySaveQueued;
@property (nonatomic, copy) NSString *historyActionInFlightID;
@property (nonatomic, strong) NSMutableSet<NSString *> *deletedHistoryIDs;
@property (nonatomic, assign) BOOL historySaveScheduled;
@property (nonatomic, strong) NSArray<UIButton *> *stringButtons;
@property (nonatomic, strong) UILabel *tunerNoteLabel;
@property (nonatomic, strong) UILabel *tunerDirectionLabel;
@property (nonatomic, strong) UILabel *tunerCentsLabel;
@property (nonatomic, strong) UISlider *tunerNeedle;
@property (nonatomic, assign) NSInteger tunerString;
@property (nonatomic, strong) AVAudioEngine *tunerEngine;
@property (nonatomic, assign) double tunerCents;
@property (nonatomic, assign) BOOL tunerHasCents;
@property (nonatomic, assign) NSInteger tunerLockCount;
@property (nonatomic, assign) BOOL tunerLocked;
@property (nonatomic, assign) NSTimeInterval referenceUntil;
@property (nonatomic, assign) NSTimeInterval lastTunerReadingAt;
@property (nonatomic, strong) AVAudioPlayer *hitPlayer;
@property (nonatomic, strong) UIPickerView *workshopPicker;
@property (nonatomic, strong) UILabel *workshopChordLabel;
@property (nonatomic, strong) UILabel *workshopFingeringLabel;
@end

@implementation EZChordGuideViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = EZCG(@"EZChordGuide.Title", @"Chord Guide");
    self.view.backgroundColor = [EZTheme backgroundColor];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:EZCG(@"EZChordGuide.Export", @"Export")
                style:UIBarButtonItemStylePlain target:self action:@selector(exportGuide)];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(closeTapped)];

    self.scrollView = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    self.scrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.scrollView];
    self.stack = [[UIStackView alloc] init];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = 12;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:self.stack];
    [NSLayoutConstraint activateConstraints:@[
        [self.stack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:16],
        [self.stack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-24],
        [self.stack.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:16],
        [self.stack.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-16],
    ]];

    [self addLabel:EZCG(@"EZChordGuide.Intro",
        @"Pick or record a song. Chords are detected on this device; add lyrics or transcribe them, then play along at your speed and key.")
              size:15 color:[EZTheme secondaryTextColor]];

    self.songField = [[UITextField alloc] init];
    self.songField.placeholder = EZCG(@"EZChordGuide.SongName", @"Song name");
    self.songField.textColor = [EZTheme primaryTextColor];
    self.songField.backgroundColor = [EZTheme cardColor];
    self.songField.layer.cornerRadius = 10;
    self.songField.delegate = self;
    [self.songField addTarget:self action:@selector(songFieldChanged)
             forControlEvents:UIControlEventEditingChanged];
    self.songField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 1)];
    self.songField.leftViewMode = UITextFieldViewModeAlways;
    [self.songField.heightAnchor constraintEqualToConstant:46].active = YES;
    [self.stack addArrangedSubview:self.songField];

    UIStackView *pickRow = [self rowStack];
    self.pickAudioButton = [self button:EZCG(@"EZChordGuide.PickAudio", @"Pick Audio")
                                 action:@selector(pickAudio)];
    [pickRow addArrangedSubview:self.pickAudioButton];
    self.recordButton = [self button:EZCG(@"EZChordGuide.Record", @"Record")
                              action:@selector(toggleRecord)];
    [pickRow addArrangedSubview:self.recordButton];
    [self.stack addArrangedSubview:pickRow];
    self.fileLabel = [self addLabel:@"" size:13 color:[EZTheme secondaryTextColor]];

    // Recording is never silent or invisible: while it runs (or is
    // paused) this panel stays under the Record button with a pulsing
    // state, elapsed time, live input level, the exact destination
    // filename, and Pause/Resume + Stop controls.
    self.recordingPanel = [[UIView alloc] init];
    self.recordingPanel.backgroundColor = [EZTheme cardColor];
    self.recordingPanel.layer.cornerRadius = 14;
    self.recordingPanel.layer.borderWidth = 1;
    self.recordingPanel.layer.borderColor =
        [UIColor systemRedColor].CGColor;
    self.recordingPanel.hidden = YES;
    UIStackView *recordingStack = [[UIStackView alloc] init];
    recordingStack.axis = UILayoutConstraintAxisVertical;
    recordingStack.spacing = 10;
    recordingStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.recordingPanel addSubview:recordingStack];
    [NSLayoutConstraint activateConstraints:@[
        [recordingStack.topAnchor
            constraintEqualToAnchor:self.recordingPanel.topAnchor constant:14],
        [recordingStack.bottomAnchor
            constraintEqualToAnchor:self.recordingPanel.bottomAnchor constant:-14],
        [recordingStack.leadingAnchor
            constraintEqualToAnchor:self.recordingPanel.leadingAnchor constant:14],
        [recordingStack.trailingAnchor
            constraintEqualToAnchor:self.recordingPanel.trailingAnchor constant:-14],
    ]];
    UIStackView *recordingStateRow = [self rowStack];
    self.recordingStateLabel = [[UILabel alloc] init];
    self.recordingStateLabel.font = [UIFont boldSystemFontOfSize:20];
    self.recordingStateLabel.textColor = [UIColor systemRedColor];
    self.recordingStateLabel.numberOfLines = 0;
    [recordingStateRow addArrangedSubview:self.recordingStateLabel];
    self.recordingTimerLabel = [[UILabel alloc] init];
    self.recordingTimerLabel.font =
        [UIFont monospacedDigitSystemFontOfSize:24 weight:UIFontWeightBold];
    self.recordingTimerLabel.textColor = [EZTheme primaryTextColor];
    self.recordingTimerLabel.textAlignment = NSTextAlignmentRight;
    self.recordingTimerLabel.text = @"0:00.0";
    [recordingStateRow addArrangedSubview:self.recordingTimerLabel];
    [recordingStack addArrangedSubview:recordingStateRow];

    UILabel *inputLevelLabel = [[UILabel alloc] init];
    inputLevelLabel.text = EZCG(@"EZChordGuide.RecordInputLevel",
                                @"Input level");
    inputLevelLabel.font = [UIFont boldSystemFontOfSize:13];
    inputLevelLabel.textColor = [EZTheme goldColor];
    [recordingStack addArrangedSubview:inputLevelLabel];
    self.recordingLevelView =
        [[UIProgressView alloc] initWithProgressViewStyle:
            UIProgressViewStyleDefault];
    self.recordingLevelView.trackTintColor = [EZTheme hairlineColor];
    self.recordingLevelView.progressTintColor = [UIColor systemGreenColor];
    self.recordingLevelView.progress = 0;
    [self.recordingLevelView.heightAnchor
        constraintEqualToConstant:12].active = YES;
    [recordingStack addArrangedSubview:self.recordingLevelView];
    self.recordingLevelLabel = [[UILabel alloc] init];
    self.recordingLevelLabel.font = [UIFont systemFontOfSize:15];
    self.recordingLevelLabel.textColor = [EZTheme primaryTextColor];
    self.recordingLevelLabel.numberOfLines = 0;
    [recordingStack addArrangedSubview:self.recordingLevelLabel];
    self.recordingFileLabel = [[UILabel alloc] init];
    self.recordingFileLabel.font = [UIFont systemFontOfSize:13];
    self.recordingFileLabel.textColor = [EZTheme secondaryTextColor];
    self.recordingFileLabel.numberOfLines = 0;
    [recordingStack addArrangedSubview:self.recordingFileLabel];

    UIStackView *recordingButtonRow = [self rowStack];
    self.recordPauseButton =
        [self button:[@"❚❚ " stringByAppendingString:
                         EZCG(@"EZChordGuide.Pause", @"Pause")]
              action:@selector(pauseResumeGuideRecording)];
    self.recordPauseButton.titleLabel.numberOfLines = 2;
    self.recordPauseButton.titleLabel.lineBreakMode =
        NSLineBreakByWordWrapping;
    [recordingButtonRow addArrangedSubview:self.recordPauseButton];
    self.recordStopButton =
        [self button:EZCG(@"EZChordGuide.RecordStop", @"■ Stop")
              action:@selector(stopGuideRecording)];
    self.recordStopButton.backgroundColor = [UIColor systemRedColor];
    [self.recordStopButton setTitleColor:[UIColor whiteColor]
                                forState:UIControlStateNormal];
    self.recordStopButton.titleLabel.numberOfLines = 2;
    self.recordStopButton.titleLabel.lineBreakMode =
        NSLineBreakByWordWrapping;
    self.recordStopButton.enabled = NO;
    self.recordStopButton.alpha = 0.45;
    [recordingButtonRow addArrangedSubview:self.recordStopButton];
    [recordingStack addArrangedSubview:recordingButtonRow];
    [self.stack addArrangedSubview:self.recordingPanel];

    // Instrument is one dubbing-style pill (60pt, full-oval ends,
    // outlined so it reads as a choice, not an action) showing the
    // current instrument; tapping it opens the instrument picker
    // sheet. Six segmented names never fit one row anyway.
    [self addLabel:EZCG(@"EZChordGuide.Instrument", @"Instrument") size:13 color:[EZTheme goldColor]];
    self.selectedInstrument = 0;
    self.instrumentButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.instrumentButton setTitle:[self instrumentName]
                           forState:UIControlStateNormal];
    [self.instrumentButton setTitleColor:[EZTheme primaryTextColor]
                                forState:UIControlStateNormal];
    [self.instrumentButton setTitleColor:[EZTheme secondaryTextColor]
                                forState:UIControlStateDisabled];
    self.instrumentButton.titleLabel.font =
        [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    self.instrumentButton.titleLabel.adjustsFontSizeToFitWidth = YES;
    self.instrumentButton.titleLabel.minimumScaleFactor = 0.6;
    self.instrumentButton.titleLabel.numberOfLines = 1;
    self.instrumentButton.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.instrumentButton.backgroundColor = [EZTheme cardColor];
    self.instrumentButton.layer.cornerRadius = 30;
    self.instrumentButton.layer.borderWidth = 2;
    self.instrumentButton.layer.borderColor = [EZTheme goldColor].CGColor;
    self.instrumentButton.clipsToBounds = YES;
    [self.instrumentButton.heightAnchor constraintEqualToConstant:60].active = YES;
    [self.instrumentButton addTarget:self action:@selector(chooseInstrument)
                    forControlEvents:UIControlEventTouchUpInside];
    [self.instrumentButton addTarget:self action:@selector(buttonTouchDown:)
                    forControlEvents:UIControlEventTouchDown];
    [self.instrumentButton addTarget:self action:@selector(buttonTouchUp:)
                    forControlEvents:(UIControlEventTouchUpInside |
                                      UIControlEventTouchUpOutside |
                                      UIControlEventTouchCancel)];
    [self.stack addArrangedSubview:self.instrumentButton];

    // Skill level and comfort were two controls asking the same
    // question; one guide variation replaces both: Easy simplifies
    // to triads, Original keeps the detected chords, Skilled &
    // creative keeps every extension and adds creative practice.
    [self addLabel:EZCG(@"EZChordGuide.Variation", @"Guide variation") size:13 color:[EZTheme goldColor]];
    self.variationControl = [[UISegmentedControl alloc] initWithItems:@[
        EZCG(@"EZChordGuide.EasyChords", @"Easy chords"),
        EZCG(@"EZChordGuide.Original", @"Original"),
        EZCG(@"EZChordGuide.SkilledCreative", @"Skilled & creative")]];
    self.variationControl.selectedSegmentIndex = 0;
    self.variationControl.apportionsSegmentWidthsByContent = YES;
    [self styleSegmented:self.variationControl];
    [self.variationControl addTarget:self action:@selector(settingsChanged)
                    forControlEvents:UIControlEventValueChanged];
    [self.stack addArrangedSubview:self.variationControl];

    [self addLabel:EZCG(@"EZChordGuide.LyricsOptional", @"Lyrics (optional — paste them, or transcribe)")
              size:13 color:[EZTheme goldColor]];
    self.lyricsInput = [[UITextView alloc] init];
    self.lyricsInput.backgroundColor = [EZTheme cardColor];
    self.lyricsInput.textColor = [EZTheme primaryTextColor];
    self.lyricsInput.layer.cornerRadius = 10;
    self.lyricsInput.font = [UIFont systemFontOfSize:15];
    self.lyricsInput.delegate = self;
    [self.lyricsInput.heightAnchor constraintEqualToConstant:80].active = YES;
    [self.stack addArrangedSubview:self.lyricsInput];

    // Every keyboard gets a Done dismiss; the lyrics text view has no
    // Return-to-dismiss, so without this it traps the form.
    UIToolbar *doneBar = [[UIToolbar alloc]
        initWithFrame:CGRectMake(0, 0, 0, 44)];
    doneBar.items = @[
        [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                 target:nil action:nil],
        [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                 target:self
                                 action:@selector(keyboardDoneTapped)],
    ];
    [doneBar sizeToFit];
    self.songField.inputAccessoryView = doneBar;
    self.lyricsInput.inputAccessoryView = doneBar;
    self.scrollView.keyboardDismissMode =
        UIScrollViewKeyboardDismissModeInteractive;

    UIStackView *whisperRow = [self rowStack];
    UILabel *whisperLabel = [[UILabel alloc] init];
    whisperLabel.text = EZCG(@"EZChordGuide.TranscribeLyrics",
        @"Transcribe lyrics from the audio (uses coins)");
    whisperLabel.textColor = [EZTheme primaryTextColor];
    whisperLabel.numberOfLines = 0;
    whisperLabel.font = [UIFont systemFontOfSize:14];
    self.whisperSwitch = [[UISwitch alloc] init];
    self.whisperSwitch.onTintColor = [EZTheme goldColor];
    [self.whisperSwitch addTarget:self action:@selector(whisperChanged)
                 forControlEvents:UIControlEventValueChanged];
    [whisperRow addArrangedSubview:whisperLabel];
    [whisperRow addArrangedSubview:self.whisperSwitch];
    [self.stack addArrangedSubview:whisperRow];

    self.analyzeButton = [self button:EZCG(@"EZChordGuide.MakeGuide", @"Make My Guide")
                               action:@selector(analyzeTapped)];
    [self.analyzeButton setBackgroundImage:[EZTheme primaryGradientImage]
                                  forState:UIControlStateNormal];
    [self.analyzeButton setTitleColor:[EZTheme userBubbleTextColor]
                             forState:UIControlStateNormal];
    [self.stack addArrangedSubview:self.analyzeButton];
    self.statusLabel = [self addLabel:@"" size:13 color:[EZTheme secondaryTextColor]];

    self.nowChordLabel = [self addLabel:@"" size:34 color:[EZTheme goldColor]];
    self.nowChordLabel.textAlignment = NSTextAlignmentCenter;
    self.nowChordLabel.font = [UIFont boldSystemFontOfSize:34];

    UIStackView *playRow = [self rowStack];
    self.playButton = [self button:EZCG(@"EZChordGuide.PlayAlong", @"Play Along")
                            action:@selector(togglePlay)];
    [playRow addArrangedSubview:self.playButton];
    [playRow addArrangedSubview:[self button:EZCG(@"EZChordGuide.Restart", @"Restart")
                                     action:@selector(restartPlay)]];
    [self.stack addArrangedSubview:playRow];

    // The guide is written in timestamps, so Play Along always shows
    // where it is in the song: current time, total time, and a
    // scrubber to jump straight to a section that needs practice.
    UIStackView *playbackTimeRow = [self rowStack];
    self.playbackCurrentTimeLabel = [[UILabel alloc] init];
    self.playbackCurrentTimeLabel.font =
        [UIFont monospacedDigitSystemFontOfSize:14
                                         weight:UIFontWeightSemibold];
    self.playbackCurrentTimeLabel.textColor = [EZTheme primaryTextColor];
    self.playbackCurrentTimeLabel.text = @"0:00";
    [playbackTimeRow addArrangedSubview:self.playbackCurrentTimeLabel];
    self.playbackDurationLabel = [[UILabel alloc] init];
    self.playbackDurationLabel.font =
        [UIFont monospacedDigitSystemFontOfSize:14
                                         weight:UIFontWeightRegular];
    self.playbackDurationLabel.textColor = [EZTheme secondaryTextColor];
    self.playbackDurationLabel.textAlignment = NSTextAlignmentRight;
    self.playbackDurationLabel.text = @"0:00";
    [playbackTimeRow addArrangedSubview:self.playbackDurationLabel];
    [self.stack addArrangedSubview:playbackTimeRow];

    // Scrubber over its tick ruler, deliberately unlike the gold
    // speed slider below: no track fill at all, the ruler carries
    // the position, and the handle is a playhead bar with chevrons.
    UIView *scrubberContainer = [[UIView alloc] init];
    [scrubberContainer.heightAnchor constraintEqualToConstant:44.0].active = YES;
    self.playbackRulerView = [[EZChordScrubberRulerView alloc] init];
    self.playbackRulerView.backgroundColor = [UIColor clearColor];
    self.playbackRulerView.opaque = NO;
    self.playbackRulerView.userInteractionEnabled = NO;
    self.playbackRulerView.translatesAutoresizingMaskIntoConstraints = NO;
    [scrubberContainer addSubview:self.playbackRulerView];
    [NSLayoutConstraint activateConstraints:@[
        [self.playbackRulerView.leadingAnchor
            constraintEqualToAnchor:scrubberContainer.leadingAnchor],
        [self.playbackRulerView.trailingAnchor
            constraintEqualToAnchor:scrubberContainer.trailingAnchor],
        [self.playbackRulerView.topAnchor
            constraintEqualToAnchor:scrubberContainer.topAnchor],
        [self.playbackRulerView.bottomAnchor
            constraintEqualToAnchor:scrubberContainer.bottomAnchor],
    ]];
    self.playbackPositionSlider = [[UISlider alloc] init];
    self.playbackPositionSlider.minimumValue = 0;
    self.playbackPositionSlider.maximumValue = 1;
    self.playbackPositionSlider.value = 0;
    self.playbackPositionSlider.continuous = YES;
    [self.playbackPositionSlider
        setMinimumTrackImage:EZChordScrubberClearTrackImage()
                    forState:UIControlStateNormal];
    [self.playbackPositionSlider
        setMaximumTrackImage:EZChordScrubberClearTrackImage()
                    forState:UIControlStateNormal];
    [self.playbackPositionSlider
        setThumbImage:EZChordScrubberThumbImage(NO)
             forState:UIControlStateNormal];
    [self.playbackPositionSlider
        setThumbImage:EZChordScrubberThumbImage(YES)
             forState:UIControlStateHighlighted];
    self.playbackPositionSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [scrubberContainer addSubview:self.playbackPositionSlider];
    [NSLayoutConstraint activateConstraints:@[
        [self.playbackPositionSlider.leadingAnchor
            constraintEqualToAnchor:scrubberContainer.leadingAnchor],
        [self.playbackPositionSlider.trailingAnchor
            constraintEqualToAnchor:scrubberContainer.trailingAnchor],
        [self.playbackPositionSlider.centerYAnchor
            constraintEqualToAnchor:scrubberContainer.centerYAnchor],
        [self.playbackPositionSlider.heightAnchor
            constraintEqualToAnchor:scrubberContainer.heightAnchor],
    ]];
    self.playbackPositionSlider.accessibilityLabel =
        EZCG(@"EZChordGuide.PlayAlong", @"Play Along");
    [self.playbackPositionSlider addTarget:self
                                    action:@selector(playbackScrubChanged)
                          forControlEvents:UIControlEventValueChanged];
    [self.playbackPositionSlider addTarget:self
                                    action:@selector(playbackScrubEnded)
                          forControlEvents:(UIControlEventTouchUpInside |
                                            UIControlEventTouchUpOutside)];
    [self.playbackPositionSlider addTarget:self
                                    action:@selector(playbackScrubCancelled)
                          forControlEvents:UIControlEventTouchCancel];
    [self.stack addArrangedSubview:scrubberContainer];
    [self updatePlaybackPositionUI];

    self.speedLabel = [self addLabel:@"" size:13 color:[EZTheme secondaryTextColor]];
    self.speedSlider = [[UISlider alloc] init];
    self.speedSlider.minimumValue = 0.5;
    self.speedSlider.maximumValue = 1.25;
    self.speedSlider.value = 1.0;
    self.speedSlider.minimumTrackTintColor = [EZTheme goldColor];
    [self.speedSlider setThumbImage:[EZTheme sliderThumbImage] forState:UIControlStateNormal];
    [self.speedSlider addTarget:self action:@selector(speedChanged)
               forControlEvents:UIControlEventValueChanged];
    [self.stack addArrangedSubview:self.speedSlider];
    [self speedChanged];

    UIStackView *keyRow = [self rowStack];
    self.keyLabel = [[UILabel alloc] init];
    self.keyLabel.textColor = [EZTheme primaryTextColor];
    self.keyLabel.font = [UIFont systemFontOfSize:15];
    self.keyStepper = [[UIStepper alloc] init];
    self.keyStepper.minimumValue = -6;
    self.keyStepper.maximumValue = 6;
    self.keyStepper.stepValue = 1;
    self.keyStepper.tintColor = [EZTheme goldColor];
    [self.keyStepper addTarget:self action:@selector(keyChanged)
              forControlEvents:UIControlEventValueChanged];
    [keyRow addArrangedSubview:self.keyLabel];
    [keyRow addArrangedSubview:self.keyStepper];
    [self.stack addArrangedSubview:keyRow];
    [self keyChanged];

    UIStackView *guideHeader = [self rowStack];
    guideHeader.distribution = UIStackViewDistributionFill;
    UILabel *guideHeaderLabel = [[UILabel alloc] init];
    guideHeaderLabel.text = EZCG(@"EZChordGuide.GuideOutput", @"Musical guide");
    guideHeaderLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    guideHeaderLabel.textColor = [EZTheme primaryTextColor];
    [guideHeader addArrangedSubview:guideHeaderLabel];
    [guideHeader addArrangedSubview:[[UIView alloc] init]];
    self.guideLockButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.guideLockButton.tintColor = [EZTheme goldColor];
    self.guideLockButton.accessibilityLabel = EZCG(@"EZChordGuide.UnlockGuide", @"Unlock guide for editing");
    [self.guideLockButton setImage:[UIImage systemImageNamed:@"lock.fill"] forState:UIControlStateNormal];
    [self.guideLockButton addTarget:self action:@selector(toggleGuideEditing)
                   forControlEvents:UIControlEventTouchUpInside];
    [self.guideLockButton.widthAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [self.guideLockButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [guideHeader addArrangedSubview:self.guideLockButton];
    [self updateGuideLockButton];
    [self.stack addArrangedSubview:guideHeader];

    self.guideView = [[UITextView alloc] init];
    self.guideView.inputAccessoryView = doneBar;
    self.guideView.delegate = self;
    self.guideView.editable = NO;
    self.guideView.backgroundColor = [EZTheme cardColor];
    self.guideView.textColor = [EZTheme primaryTextColor];
    self.guideView.layer.cornerRadius = 12;
    self.guideView.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightRegular];
    self.guideView.textContainerInset = UIEdgeInsetsMake(14, 14, 14, 14);
    [self.guideView.heightAnchor constraintEqualToConstant:520].active = YES;
    [self.stack addArrangedSubview:self.guideView];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(audioSessionInterrupted:)
                   name:AVAudioSessionInterruptionNotification object:nil];
    [center addObserver:self selector:@selector(engineConfigurationChanged:)
                   name:AVAudioEngineConfigurationChangeNotification object:nil];
    [self buildTunerAndWorkshop];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isBeingDismissed || self.isMovingFromParentViewController) {
        [self flushScheduledHistorySave];
        [self stopPlayback];
        [self stopTuner];
        [self.hitPlayer stop];
        // Closing finalizes the take into recorded_audio instead of
        // abandoning it in a temporary file.
        [self finishGuideRecordingLoadAsCurrent:NO];
        [self.tickTimer invalidate];
        [[AVAudioSession sharedInstance] setActive:NO
            withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                  error:nil];
    }
}

- (UILabel *)addLabel:(NSString *)text size:(CGFloat)size color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:size];
    label.textColor = color;
    label.numberOfLines = 0;
    [self.stack addArrangedSubview:label];
    return label;
}

- (UIStackView *)rowStack {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 10;
    row.distribution = UIStackViewDistributionFillEqually;
    row.alignment = UIStackViewAlignmentCenter;
    return row;
}

- (UIButton *)button:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:[EZTheme goldColor] forState:UIControlStateNormal];
    [button setTitleColor:[UIColor whiteColor]
                 forState:UIControlStateHighlighted];
    [button setTitleColor:[EZTheme secondaryTextColor]
                 forState:UIControlStateDisabled];
    button.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    button.backgroundColor = [EZTheme cardColor];
    button.layer.cornerRadius = 12;
    button.layer.borderWidth = 1;
    button.layer.borderColor = [EZTheme hairlineColor].CGColor;
    [button.heightAnchor constraintEqualToConstant:50].active = YES;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    // A press must be visible before the action lands: the button
    // visibly depresses on touch-down and springs back on release.
    [button addTarget:self action:@selector(buttonTouchDown:)
     forControlEvents:UIControlEventTouchDown];
    [button addTarget:self action:@selector(buttonTouchUp:)
     forControlEvents:(UIControlEventTouchUpInside |
                       UIControlEventTouchUpOutside |
                       UIControlEventTouchCancel)];
    return button;
}

- (void)buttonTouchDown:(UIButton *)sender {
    [UIView animateWithDuration:0.08 animations:^{
        sender.transform = CGAffineTransformMakeScale(0.97, 0.97);
        sender.alpha = 0.82;
    }];
}

- (void)buttonTouchUp:(UIButton *)sender {
    [UIView animateWithDuration:0.14 animations:^{
        sender.transform = CGAffineTransformIdentity;
        sender.alpha = sender.enabled ? 1.0 : 0.45;
    }];
}

- (void)styleSegmented:(UISegmentedControl *)control {
    control.backgroundColor = [EZTheme cardColor];
    [control setBackgroundImage:[EZTheme selectedSegmentGradientImage]
                       forState:UIControlStateSelected barMetrics:UIBarMetricsDefault];
    [control setTitleTextAttributes:@{NSForegroundColorAttributeName: [EZTheme secondaryTextColor]}
                           forState:UIControlStateNormal];
    [control setTitleTextAttributes:@{NSForegroundColorAttributeName: [EZTheme userBubbleTextColor]}
                           forState:UIControlStateSelected];
}

- (void)closeTapped {
    [self flushScheduledHistorySave];
    [self stopPlayback];
    [self stopTuner];
    [self.hitPlayer stop];
    [self finishGuideRecordingLoadAsCurrent:NO];
    [[AVAudioSession sharedInstance] setActive:NO
        withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
              error:nil];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)keyboardDoneTapped {
    [self.view endEditing:YES];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

- (void)songFieldChanged {
    [self scheduleHistorySave];
}

- (void)whisperChanged {
    [self scheduleHistorySave];
}

- (void)textViewDidChange:(UITextView *)textView {
    if (textView == self.lyricsInput) {
        [self scheduleHistorySave];
    } else if (textView == self.guideView && self.guideEditing) {
        self.customGuideText = textView.text ?: @"";
        [self scheduleHistorySave];
    }
}

#pragma mark - Input

- (void)pickAudio {
    if ([self guideRecordingActive]) return;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeAudio, UTTypeMovie] asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    [self setAudioURL:url];
}

- (void)setAudioURL:(NSURL *)url {
    [self setAudioURL:url
          displayName:url.lastPathComponent
            songTitle:url.lastPathComponent.stringByDeletingPathExtension];
}

- (void)setAudioURL:(NSURL *)url
        displayName:(NSString *)displayName
          songTitle:(NSString *)songTitle {
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(saveCurrentGuideToHistory)
                                               object:nil];
    self.historySaveScheduled = NO;
    self.currentHistoryID = nil;
    self.pendingHistoryID = nil;
    self.historySaveSuppressed = NO;
    self.historySaveQueued = NO;
    self.analysisGeneration++;
    self.analyzing = NO;
    [self.lyricAlignTask cancel];
    self.lyricAlignTask = nil;
    self.cachedMidiNotes = nil;
    self.cachedMidiDrums = nil;
    self.cachedMidiURL = nil;
    _audioURL = url;
    self.fileLabel.text = displayName;
    // A newly picked/recorded song is a new guide: always take its
    // name. Keeping the previous song's title made every History
    // entry carry the first song's name, so new entries looked like
    // they had replaced the ones before them.
    self.songField.text = songTitle;
    self.segments = nil;
    self.lyricLines = nil;
    self.lyricTimingAnchored = NO;
    self.duration = 0;
    self.playbackDuration = 0;
    self.customGuideText = nil;
    self.guideEditing = NO;
    [self.guideView resignFirstResponder];
    self.guideView.editable = NO;
    self.guideView.text = @"";
    [self updateGuideLockButton];
    self.nowChordLabel.text = @"";
    // The engine graph is built for the previous file's format; tear it
    // down so Play Along rebuilds it for this file instead of silently
    // scheduling a nil/stale file on the old graph.
    [self stopPlayback];
    [self loadPlaybackDurationForURL:url];
}

#pragma mark - Guide recording

- (BOOL)guideRecordingActive {
    return self.recordStartPending || self.recorder != nil;
}

- (NSString *)formattedRecordingTime:(NSTimeInterval)seconds {
    if (!isfinite(seconds) || seconds < 0) seconds = 0;
    NSInteger whole = (NSInteger)floor(seconds);
    NSInteger tenths = (NSInteger)floor((seconds - whole) * 10.0);
    if (tenths > 9) tenths = 9;
    return [NSString stringWithFormat:@"%ld:%02ld.%ld",
        (long)(whole / 60), (long)(whole % 60), (long)tenths];
}

- (NSString *)sanitizedRecordingTitle:(NSString *)title {
    NSString *trimmed =
        [title stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed.length) return @"";
    NSCharacterSet *unsafe =
        [NSCharacterSet characterSetWithCharactersInString:@"/:\\?%*|\"<>"];
    NSArray<NSString *> *parts =
        [trimmed componentsSeparatedByCharactersInSet:unsafe];
    NSString *clean = [parts componentsJoinedByString:@" "];
    clean = [[clean componentsSeparatedByCharactersInSet:
                 [NSCharacterSet whitespaceAndNewlineCharacterSet]]
                componentsJoinedByString:@" "];
    while ([clean containsString:@"  "]) {
        clean = [clean stringByReplacingOccurrencesOfString:@"  "
                                                 withString:@" "];
    }
    clean = [clean stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // The date/time suffix still has to fit in a filesystem filename;
    // the full title remains in the song field and History.
    if (clean.length > 100) {
        NSRange range = [clean rangeOfComposedCharacterSequencesForRange:
                            NSMakeRange(0, 100)];
        clean = [[clean substringWithRange:range]
            stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    return clean;
}

- (nullable NSURL *)newGuideRecordingURLForTitle:(NSString *)title
                                            date:(NSDate *)date {
    NSURL *documents = [[NSFileManager defaultManager]
        URLsForDirectory:NSDocumentDirectory
               inDomains:NSUserDomainMask].firstObject;
    if (!documents) return nil;
    NSURL *folder = [documents URLByAppendingPathComponent:@"recorded_audio"
                                                isDirectory:YES];
    NSError *error = nil;
    if (![[NSFileManager defaultManager]
            createDirectoryAtURL:folder
     withIntermediateDirectories:YES
                      attributes:nil
                           error:&error]) {
        return nil;
    }
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale currentLocale];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterShortStyle;
    NSString *stamp = [formatter stringFromDate:date];
    stamp = [stamp stringByReplacingOccurrencesOfString:@"/"
                                             withString:@"-"];
    stamp = [stamp stringByReplacingOccurrencesOfString:@":"
                                             withString:@"."];
    NSString *baseTitle = title.length ? title :
        EZCG(@"EZChordGuide.UntitledRecording", @"Untitled Recording");
    NSString *base = [NSString stringWithFormat:@"%@ — %@",
                         baseTitle, stamp];
    NSURL *url = [[folder URLByAppendingPathComponent:base]
                     URLByAppendingPathExtension:@"m4a"];
    NSInteger suffix = 2;
    while ([[NSFileManager defaultManager] fileExistsAtPath:url.path]) {
        NSString *uniqueBase =
            [NSString stringWithFormat:@"%@ %ld", base, (long)suffix++];
        url = [[folder URLByAppendingPathComponent:uniqueBase]
                  URLByAppendingPathExtension:@"m4a"];
    }
    return url;
}

- (void)updateGuideRecordingUI {
    BOOL starting = self.recordStartPending;
    BOOL recording = self.recorder.isRecording;
    BOOL paused = self.recorder != nil && self.recordPaused;
    BOOL active = starting || self.recorder != nil;

    self.recordingPanel.hidden = !active;
    self.pickAudioButton.enabled = !active;
    self.pickAudioButton.alpha = active ? 0.45 : 1.0;
    self.analyzeButton.enabled = !active;
    self.analyzeButton.alpha = active ? 0.45 : 1.0;
    self.playButton.enabled = !active;
    self.playButton.alpha = active ? 0.45 : 1.0;
    [self updatePlaybackPositionUI];
    self.songField.enabled = !active;
    self.instrumentButton.enabled = !active;
    self.instrumentButton.alpha = active ? 0.45 : 1.0;
    self.variationControl.enabled = !active;
    self.variationControl.alpha = active ? 0.45 : 1.0;
    self.navigationItem.rightBarButtonItem.enabled =
        !active && !self.exportingGuide;

    self.recordButton.enabled = !starting;
    self.recordButton.alpha = starting ? 0.45 : 1.0;
    [self.recordButton setBackgroundImage:nil
                                 forState:UIControlStateNormal];
    if (starting) {
        [self.recordButton
            setTitle:EZCG(@"EZChordGuide.RecordStarting", @"Starting…")
            forState:UIControlStateNormal];
        self.recordButton.backgroundColor = [EZTheme cardColor];
        [self.recordButton setTitleColor:[EZTheme goldColor]
                                forState:UIControlStateNormal];
        self.recordingStateLabel.text =
            EZCG(@"EZChordGuide.RecordStarting", @"Starting…");
        self.recordingStateLabel.textColor = [EZTheme goldColor];
    } else if (recording) {
        [self.recordButton
            setTitle:EZCG(@"EZChordGuide.RecordStop", @"■ Stop")
            forState:UIControlStateNormal];
        self.recordButton.backgroundColor = [UIColor systemRedColor];
        [self.recordButton setTitleColor:[UIColor whiteColor]
                                forState:UIControlStateNormal];
        self.recordingStateLabel.text =
            EZCG(@"EZChordGuide.RecordingNow", @"● Recording");
        self.recordingStateLabel.textColor = [UIColor systemRedColor];
    } else if (paused) {
        [self.recordButton
            setTitle:EZCG(@"EZChordGuide.RecordResume", @"▶ Resume")
            forState:UIControlStateNormal];
        self.recordButton.backgroundColor = [EZTheme goldColor];
        [self.recordButton setTitleColor:[EZTheme userBubbleTextColor]
                                forState:UIControlStateNormal];
        self.recordingStateLabel.text =
            EZCG(@"EZChordGuide.RecordingPaused", @"❚❚ Paused");
        self.recordingStateLabel.textColor = [EZTheme goldColor];
    } else {
        [self.recordButton
            setTitle:EZCG(@"EZChordGuide.Record", @"Record")
            forState:UIControlStateNormal];
        self.recordButton.backgroundColor = [EZTheme cardColor];
        [self.recordButton setTitleColor:[EZTheme goldColor]
                                forState:UIControlStateNormal];
    }

    [self.recordPauseButton
        setTitle:(paused
            ? EZCG(@"EZChordGuide.RecordResume", @"▶ Resume")
            : [@"❚❚ " stringByAppendingString:
                  EZCG(@"EZChordGuide.Pause", @"Pause")])
        forState:UIControlStateNormal];
    self.recordPauseButton.enabled = recording || paused;
    self.recordPauseButton.alpha =
        self.recordPauseButton.enabled ? 1.0 : 0.45;
    self.recordStopButton.enabled = active;
    self.recordStopButton.alpha = active ? 1.0 : 0.45;

    [self.recordingStateLabel.layer removeAllAnimations];
    self.recordingStateLabel.alpha = 1.0;
    if (recording) {
        [UIView animateWithDuration:0.55
                              delay:0
                            options:(UIViewAnimationOptionAutoreverse |
                                     UIViewAnimationOptionRepeat |
                                     UIViewAnimationOptionAllowUserInteraction)
                         animations:^{
            self.recordingStateLabel.alpha = 0.35;
        } completion:nil];
    }
    if (self.recorder) {
        self.recordingTimerLabel.text =
            [self formattedRecordingTime:self.recorder.currentTime];
        NSString *saving = [NSString stringWithFormat:
            EZCG(@"EZChordGuide.RecordSavingTo",
                 @"Saving to recorded_audio/%@"),
            self.recorder.url.lastPathComponent];
        self.recordingFileLabel.text = saving;
        self.fileLabel.text = saving;
    }
}

- (void)startGuideRecordingTimer {
    [self.recordTimer invalidate];
    self.recordTimer =
        [NSTimer scheduledTimerWithTimeInterval:0.1
                                         target:self
                                       selector:@selector(guideRecordingTick)
                                       userInfo:nil
                                        repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.recordTimer
                              forMode:NSRunLoopCommonModes];
    [self guideRecordingTick];
}

- (void)guideRecordingTick {
    if (!self.recorder) return;
    self.recordingTimerLabel.text =
        [self formattedRecordingTime:self.recorder.currentTime];
    if (!self.recorder.isRecording) return;
    [self.recorder updateMeters];
    float average = [self.recorder averagePowerForChannel:0];
    float peak = [self.recorder peakPowerForChannel:0];
    if (!isfinite(average)) average = -160.0f;
    if (!isfinite(peak)) peak = -160.0f;
    // Peak-hold with decay: the meter answers "how loud was that
    // hit?" without flickering back to zero between strums.
    self.recordingPeakDB = MAX(peak, self.recordingPeakDB - 1.5f);
    float normalized = (self.recordingPeakDB + 60.0f) / 60.0f;
    normalized = MAX(0.0f, MIN(1.0f, normalized));
    self.recordingDisplayLevel =
        MAX(normalized, self.recordingDisplayLevel * 0.82f);
    [self.recordingLevelView setProgress:self.recordingDisplayLevel
                                animated:NO];
    self.recordingLevelView.accessibilityValue =
        [NSString stringWithFormat:@"%ld%%",
            (long)lroundf(self.recordingDisplayLevel * 100.0f)];

    NSString *levelText = nil;
    UIColor *levelColor = nil;
    if (peak >= -1.0f) {
        levelText = EZCG(@"EZChordGuide.RecordLevelClipping",
            @"Clipping — move back or play softer");
        levelColor = [UIColor systemRedColor];
    } else if (average > -12.0f || peak > -3.0f) {
        levelText = EZCG(@"EZChordGuide.RecordLevelTooLoud",
            @"Too loud — move back or play softer");
        levelColor = [UIColor systemOrangeColor];
    } else if (peak < -24.0f) {
        levelText = EZCG(@"EZChordGuide.RecordLevelTooQuiet",
            @"Too quiet — move closer or play louder");
        levelColor = [EZTheme goldColor];
    } else {
        levelText = EZCG(@"EZChordGuide.RecordLevelGood",
            @"Good level");
        levelColor = [UIColor systemGreenColor];
    }
    self.recordingLevelLabel.text =
        [NSString stringWithFormat:@"%@ · %.0f dB", levelText,
            MAX(-60.0f, peak)];
    self.recordingLevelLabel.textColor = levelColor;
    self.recordingLevelView.progressTintColor = levelColor;
}

- (void)toggleRecord {
    if (self.recordStartPending) return;
    if (self.recorder.isRecording) {
        [self finishGuideRecordingLoadAsCurrent:YES];
        return;
    }
    if (self.recorder && self.recordPaused) {
        [self pauseResumeGuideRecording];
        return;
    }
    [self.view endEditing:YES];
    [self stopPlayback];
    [self stopTuner];
    [self.hitPlayer stop];
    self.recordStartPending = YES;
    NSUInteger startGeneration = ++self.recordStartGeneration;
    self.recordingTitle =
        [self.songField.text stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    self.recordingFileTitle =
        [self sanitizedRecordingTitle:self.recordingTitle];
    self.recordingTimerLabel.text = @"0:00.0";
    self.recordingLevelView.progress = 0;
    self.recordingDisplayLevel = 0;
    self.recordingPeakDB = -160.0f;
    self.recordingLevelLabel.text = @"";
    self.recordingFileLabel.text = @"";
    [self updateGuideRecordingUI];

    AVAudioSession *session = [AVAudioSession sharedInstance];
    __weak typeof(self) weakSelf = self;
    [session requestRecordPermission:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            // The callback can land after the screen/tab changed;
            // never start recording behind another surface.
            if (startGeneration != strongSelf.recordStartGeneration ||
                strongSelf.isBeingDismissed ||
                !strongSelf.view.window ||
                strongSelf.selectedTab != 0) {
                strongSelf.recordStartPending = NO;
                [strongSelf updateGuideRecordingUI];
                return;
            }
            if (!granted) {
                strongSelf.recordStartPending = NO;
                [strongSelf updateGuideRecordingUI];
                strongSelf.statusLabel.text =
                    EZCG(@"EZChordGuide.MicDenied",
                        @"Microphone permission is off for EZCompleteAI in Settings.");
                return;
            }
            NSError *error = nil;
            if (![session setCategory:AVAudioSessionCategoryPlayAndRecord
                                 mode:AVAudioSessionModeDefault
                              options:AVAudioSessionCategoryOptionDefaultToSpeaker
                                error:&error] ||
                ![session setActive:YES error:&error]) {
                strongSelf.recordStartPending = NO;
                [strongSelf updateGuideRecordingUI];
                strongSelf.statusLabel.text =
                    EZCG(@"EZChordGuide.RecordFailed",
                        @"Recording could not start. Check microphone permission and try again.");
                return;
            }
            NSURL *url = [strongSelf
                newGuideRecordingURLForTitle:strongSelf.recordingFileTitle
                                        date:[NSDate date]];
            NSDictionary *settings = @{
                AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                AVSampleRateKey: @44100,
                AVNumberOfChannelsKey: @1,
                AVEncoderBitRateKey: @128000,
                AVEncoderAudioQualityKey: @(AVAudioQualityHigh),
            };
            AVAudioRecorder *recorder = url
                ? [[AVAudioRecorder alloc] initWithURL:url
                                              settings:settings
                                                 error:&error]
                : nil;
            recorder.delegate = strongSelf;
            recorder.meteringEnabled = YES;
            if (!recorder || ![recorder prepareToRecord] ||
                ![recorder record]) {
                strongSelf.recordStartPending = NO;
                strongSelf.recorder = nil;
                strongSelf.recordPaused = NO;
                [strongSelf updateGuideRecordingUI];
                strongSelf.statusLabel.text =
                    EZCG(@"EZChordGuide.RecordFailed",
                        @"Recording could not start. Check microphone permission and try again.");
                return;
            }
            strongSelf.recorder = recorder;
            strongSelf.recordPaused = NO;
            strongSelf.recordStartPending = NO;
            strongSelf.recordingPeakDB = -160.0f;
            strongSelf.recordingDisplayLevel = 0;
            [strongSelf updateGuideRecordingUI];
            [strongSelf startGuideRecordingTimer];
            strongSelf.statusLabel.text =
                EZCG(@"EZChordGuide.RecordingNow", @"● Recording");
        });
    }];
}

- (void)pauseResumeGuideRecording {
    if (!self.recorder) return;
    if (self.recorder.isRecording) {
        [self.recorder pause];
        self.recordPaused = YES;
        [self.recordTimer invalidate];
        self.recordTimer = nil;
        [self guideRecordingTick];
        self.recordingLevelLabel.text =
            EZCG(@"EZChordGuide.RecordingPaused", @"❚❚ Paused");
        self.recordingLevelLabel.textColor = [EZTheme goldColor];
        self.statusLabel.text =
            EZCG(@"EZChordGuide.RecordingPaused", @"❚❚ Paused");
    } else if (self.recordPaused) {
        NSError *error = nil;
        AVAudioSession *session = [AVAudioSession sharedInstance];
        if (![session setCategory:AVAudioSessionCategoryPlayAndRecord
                             mode:AVAudioSessionModeDefault
                          options:AVAudioSessionCategoryOptionDefaultToSpeaker
                            error:&error] ||
            ![session setActive:YES error:&error] ||
            ![self.recorder record]) {
            self.statusLabel.text =
                EZCG(@"EZChordGuide.RecordFailed",
                    @"Recording could not start. Check microphone permission and try again.");
            return;
        }
        self.recordPaused = NO;
        self.recordingPeakDB = -160.0f;
        self.recordingDisplayLevel = 0;
        [self startGuideRecordingTimer];
        self.statusLabel.text =
            EZCG(@"EZChordGuide.RecordingNow", @"● Recording");
    }
    [self updateGuideRecordingUI];
}

- (void)stopGuideRecording {
    [self finishGuideRecordingLoadAsCurrent:YES];
}

- (void)finishGuideRecordingLoadAsCurrent:(BOOL)loadAsCurrent {
    self.recordStartGeneration++;
    if (!self.recorder) {
        self.recordStartPending = NO;
        self.recordPaused = NO;
        [self.recordTimer invalidate];
        self.recordTimer = nil;
        [self updateGuideRecordingUI];
        return;
    }
    AVAudioRecorder *recorder = self.recorder;
    NSURL *url = recorder.url;
    NSTimeInterval duration = recorder.currentTime;
    NSString *title = self.recordingTitle;
    [recorder stop];
    recorder.delegate = nil;
    self.recorder = nil;
    self.recordPaused = NO;
    self.recordStartPending = NO;
    [self.recordTimer invalidate];
    self.recordTimer = nil;
    [self updateGuideRecordingUI];

    NSDictionary *attributes =
        [[NSFileManager defaultManager] attributesOfItemAtPath:url.path
                                                         error:nil];
    unsigned long long fileSize = [attributes fileSize];
    if (!loadAsCurrent) return;
    if (!url || duration <= 0 || fileSize == 0) {
        self.statusLabel.text =
            EZCG(@"EZChordGuide.RecordFailed",
                @"Recording could not start. Check microphone permission and try again.");
        return;
    }
    NSString *songTitle = title.length ? title :
        EZCG(@"EZChordGuide.UntitledRecording", @"Untitled Recording");
    NSString *saved = [NSString stringWithFormat:
        EZCG(@"EZChordGuide.RecordSavedTo",
             @"Saved to recorded_audio/%@ · %@"),
        url.lastPathComponent,
        [self formattedRecordingTime:duration]];
    [self setAudioURL:url displayName:saved songTitle:songTitle];
    self.statusLabel.text =
        EZCG(@"EZChordGuide.Recorded",
             @"Recording saved — tap Make My Guide.");
}

- (void)audioRecorderEncodeErrorDidOccur:(AVAudioRecorder *)recorder
                                   error:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (recorder != self.recorder) return;
        [self finishGuideRecordingLoadAsCurrent:YES];
        self.statusLabel.text =
            EZCG(@"EZChordGuide.RecordFailed",
                @"Recording could not start. Check microphone permission and try again.");
    });
}

#pragma mark - Analysis (on-device chroma)

- (void)analyzeTapped {
    if (self.analyzing || [self guideRecordingActive]) return;
    if (!self.audioURL) {
        self.statusLabel.text = EZCG(@"EZChordGuide.PickFirst", @"Pick or record audio first.");
        return;
    }
    [self.view endEditing:YES];
    self.analyzing = YES;
    self.statusLabel.text = EZCG(@"EZChordGuide.Analyzing", @"Listening for chords…");
    NSURL *url = self.audioURL;
    NSUInteger generation = ++self.analysisGeneration;
    BOOL wantWhisper = self.whisperSwitch.isOn && !self.lyricsInput.text.length;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *result = [self analyzeAudioURL:url];
        dispatch_async(dispatch_get_main_queue(), ^{
            // A different file picked mid-analysis supersedes this
            // run; applying its result (or transcribing its audio)
            // would charge for a file the user already replaced.
            if (generation != self.analysisGeneration) return;
            if (![url isEqual:self.audioURL]) {
                self.analyzing = NO;
                return;
            }
            if (!result) {
                self.analyzing = NO;
                self.statusLabel.text = EZCG(@"EZChordGuide.AnalyzeFailed",
                    @"Could not read that audio. Try an m4a, mp3, or wav file.");
                return;
            }
            self.segments = result[@"segments"];
            self.cachedMidiNotes = result[@"midiNotes"];
            self.cachedMidiDrums = result[@"midiDrums"];
            self.cachedMidiURL = url;
            self.detectedKey = result[@"key"];
            self.detectedTempo = [result[@"tempo"] doubleValue];
            self.duration = [result[@"duration"] doubleValue];
            if (self.playbackDuration <= 0) {
                self.playbackDuration = self.duration;
            }
            [self updatePlaybackPositionUI];
            if (self.lyricsInput.text.length) {
                // Pasted lines carry no timing, and spreading them
                // evenly from the first chord puts the first line
                // over the intro and every line after it on the
                // wrong chord. Align them to the audio instead
                // (on-device, no coins); analyzing stays YES until
                // finishGuide, same as the Whisper path.
                [self alignPastedLyrics:self.lyricsInput.text url:url
                             completion:^{
                    if (generation != self.analysisGeneration) return;
                    if (![url isEqual:self.audioURL]) {
                        self.analyzing = NO;
                        return;
                    }
                    [self finishGuide];
                }];
            } else if (wantWhisper) {
                // analyzing stays YES until finishGuide: clearing it
                // here let a second tap fire a second coin-charged
                // transcription while the first was still running.
                self.statusLabel.text = EZCG(@"EZChordGuide.Transcribing", @"Transcribing lyrics…");
                [self transcribeLyricsForURL:url completion:^{
                    if (generation != self.analysisGeneration) return;
                    if (![url isEqual:self.audioURL]) {
                        self.analyzing = NO;
                        return;
                    }
                    [self finishGuide];
                }];
            } else {
                self.lyricLines = @[];
                [self finishGuide];
            }
        });
    });
}

- (NSArray<NSDictionary *> *)segmentsApplyingRepeatedVersePrior:(NSArray<NSDictionary *> *)sourceSegments {
    if (!self.lyricTimingAnchored || sourceSegments.count < 4 ||
        self.lyricLines.count < 4) return sourceSegments;

    NSMutableArray<NSDictionary *> *headers = [NSMutableArray array];
    for (NSDictionary *line in self.lyricLines) {
        NSString *text = [line[@"text"] isKindOfClass:[NSString class]]
            ? [line[@"text"] stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
        if (text.length < 3 || ![text hasPrefix:@"["] || ![text hasSuffix:@"]"]) continue;
        NSString *label = [[text substringWithRange:NSMakeRange(1, text.length - 2)] lowercaseString];
        label = [label stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        [headers addObject:@{@"label": label, @"start": line[@"start"] ?: @0}];
    }
    if (headers.count < 2) return sourceSegments;

    NSDictionary *verseOne = nil;
    NSDictionary *verseTwo = nil;
    NSMutableArray<NSDictionary *> *unnumbered = [NSMutableArray array];
    for (NSDictionary *header in headers) {
        NSString *label = header[@"label"];
        if ([label isEqualToString:@"verse 1"] ||
            [label isEqualToString:@"verse one"]) {
            if (!verseOne) verseOne = header;
        } else if ([label isEqualToString:@"verse 2"] ||
                   [label isEqualToString:@"verse two"]) {
            if (!verseTwo) verseTwo = header;
        } else if ([label isEqualToString:@"verse"]) {
            [unnumbered addObject:header];
        }
    }
    if (!verseOne && !verseTwo && unnumbered.count >= 2) {
        verseOne = unnumbered[0];
        verseTwo = unnumbered[1];
    }
    if (!verseOne || !verseTwo) return sourceSegments;
    double firstStart = [verseOne[@"start"] doubleValue];
    double secondStart = [verseTwo[@"start"] doubleValue];
    if (secondStart <= firstStart) return sourceSegments;
    double firstEnd = DBL_MAX;
    double secondEnd = self.duration > 0 ? self.duration : DBL_MAX;
    for (NSDictionary *header in headers) {
        double t = [header[@"start"] doubleValue];
        if (t > firstStart + 0.01) firstEnd = MIN(firstEnd, t);
        if (t > secondStart + 0.01) secondEnd = MIN(secondEnd, t);
    }
    if (firstEnd <= firstStart || secondEnd <= secondStart) return sourceSegments;

    NSMutableArray<NSNumber *> *firstIndices = [NSMutableArray array];
    NSMutableArray<NSNumber *> *secondIndices = [NSMutableArray array];
    for (NSUInteger i = 0; i < sourceSegments.count; i++) {
        NSDictionary *segment = sourceSegments[i];
        double t = [segment[@"start"] doubleValue];
        if (t >= firstStart && t < firstEnd) [firstIndices addObject:@(i)];
        if (t >= secondStart && t < secondEnd) [secondIndices addObject:@(i)];
    }
    if (firstIndices.count < 2 || firstIndices.count != secondIndices.count)
        return sourceSegments;

    NSMutableArray<NSDictionary *> *corrected = [sourceSegments mutableCopy];
    for (NSUInteger i = 0; i < firstIndices.count; i++) {
        NSUInteger firstIndex = firstIndices[i].unsignedIntegerValue;
        NSUInteger secondIndex = secondIndices[i].unsignedIntegerValue;
        NSDictionary *first = sourceSegments[firstIndex];
        NSDictionary *second = sourceSegments[secondIndex];
        NSInteger firstRoot = [first[@"root"] integerValue];
        NSInteger firstQuality = [first[@"quality"] integerValue];
        if (firstRoot == [second[@"root"] integerValue] &&
            firstQuality == [second[@"quality"] integerValue]) continue;
        double firstConfidence = [first[@"confidence"] doubleValue];
        double secondConfidence = [second[@"confidence"] doubleValue];
        if (firstConfidence < 0.4 || secondConfidence + 0.12 >= firstConfidence) continue;
        NSMutableDictionary *replacement = [second mutableCopy];
        replacement[@"root"] = @(firstRoot);
        replacement[@"quality"] = @(firstQuality);
        replacement[@"progressionPrior"] = @YES;
        corrected[secondIndex] = replacement;
    }
    return corrected;
}

- (void)finishGuide {
    self.analyzing = NO;
    self.customGuideText = nil;
    self.guideEditing = NO;
    self.guideView.editable = NO;
    [self.guideView resignFirstResponder];
    [self updateGuideLockButton];
    self.segments = [self segmentsApplyingRepeatedVersePrior:self.segments];
    self.statusLabel.text = EZCG(@"EZChordGuide.Done",
        @"Guide ready. Chord detection is a prototype — trust your ear where it disagrees.");
    [self rebuildGuide];
    [self saveCurrentGuideToHistoryExplicit:YES];
}

// Chroma per 0.25s -> template scores -> Viterbi smoothing.
// Returns segments/key/tempo/duration, or nil if unreadable.
- (NSDictionary *)analyzeAudioURL:(NSURL *)url {
    NSError *error = nil;
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:url error:&error];
    if (!file || file.length == 0) return nil;
    AVAudioFormat *format = file.processingFormat;
    double sampleRate = format.sampleRate;
    AVAudioFrameCount totalFrames = (AVAudioFrameCount)MIN(file.length, (AVAudioFramePosition)(sampleRate * 900));
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format
                                                             frameCapacity:totalFrames];
    if (!buffer || ![file readIntoBuffer:buffer error:&error]) return nil;
    NSUInteger channels = format.channelCount;
    NSUInteger frames = buffer.frameLength;
    if (frames < sampleRate) return nil;
    // Low-sample-rate audio (8 kHz for 1s is 8000 frames) passes
    // the check above but is shorter than one FFT window; the
    // frameCount subtraction below would underflow NSUInteger.
    if (frames <= 8192) return nil;
    float *mono = malloc(sizeof(float) * frames);
    if (!mono) return nil;
    for (NSUInteger i = 0; i < frames; i++) {
        float sum = 0;
        for (NSUInteger c = 0; c < channels; c++) sum += buffer.floatChannelData[c][i];
        mono[i] = sum / channels;
    }

    // 8192: at 4096 a bin is ~11 Hz wide, wider than a semitone
    // below ~180 Hz, so bass roots rounded into the wrong pitch
    // class. Hop stays 2048 so block timing is unchanged.
    const NSUInteger fftSize = 8192, hop = 2048;
    vDSP_Length log2n = 13;
    FFTSetup setup = vDSP_create_fftsetup(log2n, FFT_RADIX2);
    float *window = malloc(sizeof(float) * fftSize);
    float *real = calloc(fftSize / 2, sizeof(float));
    float *imag = calloc(fftSize / 2, sizeof(float));
    float *windowed = malloc(sizeof(float) * fftSize);
    float *mags = malloc(sizeof(float) * (fftSize / 2));
    if (!setup || !window || !real || !imag || !windowed || !mags) {
        if (setup) vDSP_destroy_fftsetup(setup);
        free(window); free(real); free(imag); free(windowed); free(mags);
        free(mono);
        return nil;
    }
    vDSP_hann_window(window, fftSize, vDSP_HANN_NORM);

    double frameSeconds = (double)hop / sampleRate;
    NSUInteger frameCount = (frames - fftSize) / hop;
    if (!frameCount) {
        vDSP_destroy_fftsetup(setup);
        free(window); free(real); free(imag); free(windowed); free(mags);
        free(mono);
        return nil;
    }
    // Bins in 55-12000 Hz (plus one neighbor each side for the peak
    // check): chroma reads up to 4000, MIDI note salience reads
    // harmonics, and drum bands read the high range for hats.
    NSUInteger binLow = (NSUInteger)MAX(1.0,
        floor(55.0 * fftSize / sampleRate) - 1);
    NSUInteger binHigh = (NSUInteger)MIN((double)(fftSize / 2 - 1),
        ceil(12000.0 * fftSize / sampleRate) + 1);
    // chroma[frame][12], energy[frame]
    float *chroma = calloc(frameCount * 12, sizeof(float));
    float *energy = calloc(frameCount, sizeof(float));
    // MIDI transcription state per frame: note salience and
    // fundamental magnitude for notes 41-84, plus drum band RMS.
    const int midiFirstNote = 41;
    const NSUInteger midiNoteCount = 44;
    float *noteSalience = calloc(frameCount * midiNoteCount, sizeof(float));
    float *noteFundamental = calloc(frameCount * midiNoteCount, sizeof(float));
    float *drumBands = calloc(frameCount * 3, sizeof(float));
    if (!chroma || !energy || !noteSalience || !noteFundamental || !drumBands) {
        vDSP_destroy_fftsetup(setup);
        free(window); free(real); free(imag); free(windowed); free(mags);
        free(mono); free(chroma); free(energy);
        free(noteSalience); free(noteFundamental); free(drumBands);
        return nil;
    }
    for (NSUInteger f = 0; f < frameCount; f++) {
        float *src = mono + f * hop;
        vDSP_vmul(src, 1, window, 1, windowed, 1, fftSize);
        DSPSplitComplex split = {real, imag};
        vDSP_ctoz((DSPComplex *)windowed, 2, &split, 1, fftSize / 2);
        vDSP_fft_zrip(setup, &split, 1, log2n, FFT_FORWARD);
        float e = 0;
        for (NSUInteger bin = binLow; bin <= binHigh; bin++)
            mags[bin] = sqrtf(real[bin] * real[bin] + imag[bin] * imag[bin]);
        {
            double bandSum[3] = {0, 0, 0};
            NSUInteger bandCount[3] = {0, 0, 0};
            for (NSUInteger bin = binLow; bin <= binHigh; bin++) {
                double freq = (double)bin * sampleRate / fftSize;
                int band = freq < 150 ? 0 : (freq < 2500 ? 1 :
                            (freq >= 6000 ? 2 : -1));
                if (band < 0) continue;
                bandSum[band] += (double)mags[bin] * mags[bin];
                bandCount[band]++;
            }
            for (int band = 0; band < 3; band++)
                drumBands[f * 3 + band] = bandCount[band]
                    ? sqrtf((float)(bandSum[band] / bandCount[band])) : 0;
            static const float harmonicWeights[4] = {1, 0.5f, 0.33f, 0.25f};
            for (NSUInteger i = 0; i < midiNoteCount; i++) {
                double f0 = 440.0 * pow(2.0,
                    (midiFirstNote + (int)i - 69) / 12.0);
                float salience = 0;
                for (int h = 1; h <= 4; h++) {
                    NSUInteger bin = (NSUInteger)lround(
                        f0 * h * fftSize / sampleRate);
                    if (bin < 1 || bin + 1 >= fftSize / 2) continue;
                    float mag = MAX(mags[bin - 1],
                                    MAX(mags[bin], mags[bin + 1]));
                    salience += harmonicWeights[h - 1] * mag;
                    if (h == 1)
                        noteFundamental[f * midiNoteCount + i] = mag;
                }
                noteSalience[f * midiNoteCount + i] = salience;
            }
        }
        for (NSUInteger bin = 2; bin + 1 < fftSize / 2; bin++) {
            double freq = (double)bin * sampleRate / fftSize;
            if (freq < 55 || freq > 4000) continue;
            float mag = mags[bin];
            if (mag <= 0) continue;
            // Spectral peaks only. Summing every bin let leakage and
            // the noise floor vote in every pitch class, and higher
            // pitch classes own more bins per octave, so diffuse
            // mixes drifted toward A#/B regardless of the song.
            if (mag <= mags[bin - 1] || mag < mags[bin + 1]) continue;
            double midi = 69 + 12 * log2(freq / 440.0);
            int pitchClass = ((int)lround(midi) % 12 + 12) % 12;
            // Bass notes weigh more: roots live down low.
            float weight = freq < 300 ? 1.6f : (freq < 1200 ? 1.0f : 0.5f);
            chroma[f * 12 + pitchClass] += log1pf(mag) * weight;
            e += mag;
        }
        energy[f] = e;
    }
    vDSP_destroy_fftsetup(setup);
    free(window); free(real); free(imag); free(windowed); free(mags); free(mono);

    // Frame times are window starts; a sound registers as it
    // reaches the window center, so event times shift by roughly
    // half a window to line up with the audio.
    NSArray<NSDictionary *> *midiNotes = EZMidiNoteEvents(
        noteSalience, noteFundamental, frameCount, midiNoteCount,
        midiFirstNote, frameSeconds,
        (fftSize / 2 - hop / 2) / sampleRate);
    NSArray<NSDictionary *> *midiDrums = EZMidiDrumEvents(
        drumBands, frameCount, frameSeconds,
        (fftSize / 2) / sampleRate);
    free(noteSalience); free(noteFundamental); free(drumBands);

    // Aggregate to 0.25s blocks.
    NSUInteger blockFrames = MAX(1, (NSUInteger)lround(0.25 / frameSeconds));
    NSUInteger blockCount = frameCount / blockFrames;
    if (blockCount < 4) { free(chroma); free(energy); return nil; }
    float *blocks = calloc(blockCount * 12, sizeof(float));
    float *blockEnergy = calloc(blockCount, sizeof(float));
    float totalChroma[12] = {0};
    float maxEnergy = 0;
    for (NSUInteger b = 0; b < blockCount; b++) {
        for (NSUInteger f = b * blockFrames; f < (b + 1) * blockFrames && f < frameCount; f++) {
            for (int pc = 0; pc < 12; pc++) blocks[b * 12 + pc] += chroma[f * 12 + pc];
            blockEnergy[b] += energy[f];
        }
        maxEnergy = MAX(maxEnergy, blockEnergy[b]);
    }
    for (NSUInteger b = 0; b < blockCount; b++) {
        float norm = 0;
        for (int pc = 0; pc < 12; pc++) norm += blocks[b * 12 + pc];
        if (norm > 0) {
            for (int pc = 0; pc < 12; pc++) blocks[b * 12 + pc] /= norm;
            // Key chroma sums normalized blocks weighted by
            // compressed energy: near-silent blocks (intro hiss,
            // gaps) used to vote as loudly as the chorus, but the
            // loudest section still cannot own the key outright.
            float vote = maxEnergy > 0
                ? sqrtf(blockEnergy[b] / maxEnergy) : 0;
            for (int pc = 0; pc < 12; pc++)
                totalChroma[pc] += blocks[b * 12 + pc] * vote;
        }
    }
    free(chroma); free(energy);

    // Template scores for 12 roots x 8 qualities (+ no-chord = 96).
    const int states = 97;
    float *scores = calloc(blockCount * states, sizeof(float));
    for (NSUInteger b = 0; b < blockCount; b++) {
        for (int root = 0; root < 12; root++) {
            for (int q = 0; q < 8; q++) {
                float inChord = 0, outChord = 0;
                BOOL member[12] = {0};
                for (int t = 0; t < 4; t++) {
                    int tone = kEZQualityTones[q][t];
                    if (tone >= 0) member[(root + tone) % 12] = YES;
                }
                for (int pc = 0; pc < 12; pc++) {
                    if (member[pc]) inChord += blocks[b * 12 + pc];
                    else outChord += blocks[b * 12 + pc];
                }
                float score = inChord - 0.55f * outChord;
                if (q >= 2) score -= 0.03f; // prefer plain triads on ties
                scores[b * states + root * 8 + q] = score;
            }
        }
        float quiet = maxEnergy > 0 ? 1.0f - blockEnergy[b] / maxEnergy : 0;
        scores[b * states + 96] = quiet > 0.92f ? 0.25f : -0.4f;
    }

    // Viterbi with a switch penalty so chords hold instead of flickering.
    const float switchPenalty = 0.16f;
    float *dp = calloc(blockCount * states, sizeof(float));
    short *back = calloc(blockCount * states, sizeof(short));
    for (int s = 0; s < states; s++) dp[s] = scores[s];
    for (NSUInteger b = 1; b < blockCount; b++) {
        // best previous overall, for switch transitions
        int bestPrev = 0;
        for (int s = 1; s < states; s++)
            if (dp[(b - 1) * states + s] > dp[(b - 1) * states + bestPrev]) bestPrev = s;
        for (int s = 0; s < states; s++) {
            float stay = dp[(b - 1) * states + s];
            float jump = dp[(b - 1) * states + bestPrev] - switchPenalty;
            if (stay >= jump) {
                dp[b * states + s] = stay + scores[b * states + s];
                back[b * states + s] = (short)s;
            } else {
                dp[b * states + s] = jump + scores[b * states + s];
                back[b * states + s] = (short)bestPrev;
            }
        }
    }
    int *path = malloc(sizeof(int) * blockCount);
    int last = 0;
    for (int s = 1; s < states; s++)
        if (dp[(blockCount - 1) * states + s] > dp[(blockCount - 1) * states + last]) last = s;
    for (NSInteger b = (NSInteger)blockCount - 1; b >= 0; b--) {
        path[b] = last;
        last = back[b * states + last];
    }

    NSMutableArray *segments = [NSMutableArray array];
    double blockSeconds = 0.25;
    NSUInteger start = 0;
    for (NSUInteger b = 1; b <= blockCount; b++) {
        if (b == blockCount || path[b] != path[start]) {
            int state = path[start];
            if (state != 96 && (b - start) * blockSeconds >= 0.5) {
                float conf = 0;
                for (NSUInteger i = start; i < b; i++) conf += scores[i * states + state];
                conf /= (b - start);
                [segments addObject:@{
                    @"start": @(start * blockSeconds),
                    @"end": @(b * blockSeconds),
                    @"root": @(state / 8), @"quality": @(state % 8),
                    @"confidence": @(MAX(0.0f, MIN(1.0f, conf))),
                }];
            }
            start = b;
        }
    }
    free(blocks); free(scores); free(dp); free(back); free(path);
    if (!segments.count) return nil;

    // Key: Krumhansl-Schmuckler profiles against total chroma,
    // scored by Pearson correlation. A raw dot product is biased:
    // the minor profile sums higher than the major one, so diffuse
    // full-mix chroma scored "minor" almost regardless of the song
    // (C major and Eb major both came out A#m, Bb came out Dm).
    static const float majorProfile[12] = {6.35,2.23,3.48,2.33,4.38,4.09,2.52,5.19,2.39,3.66,2.29,2.88};
    static const float minorProfile[12] = {6.33,2.68,3.52,5.38,2.60,3.53,2.54,4.75,3.98,2.69,3.34,3.17};
    float chromaMean = 0;
    for (int pc = 0; pc < 12; pc++) chromaMean += totalChroma[pc];
    chromaMean /= 12;
    float chromaVar = 0;
    for (int pc = 0; pc < 12; pc++) {
        float d = totalChroma[pc] - chromaMean;
        chromaVar += d * d;
    }
    float bestScore = -2; int bestRoot = 0; BOOL bestMinor = NO;
    for (int root = 0; root < 12; root++) {
        const float *profiles[2] = {majorProfile, minorProfile};
        for (int minor = 0; minor < 2; minor++) {
            const float *profile = profiles[minor];
            float profileMean = 0;
            for (int pc = 0; pc < 12; pc++) profileMean += profile[pc];
            profileMean /= 12;
            float cov = 0, profileVar = 0;
            for (int pc = 0; pc < 12; pc++) {
                float pd = profile[pc] - profileMean;
                cov += (totalChroma[(root + pc) % 12] - chromaMean) * pd;
                profileVar += pd * pd;
            }
            float denom = sqrtf(chromaVar * profileVar);
            float score = denom > 0 ? cov / denom : -2;
            if (score > bestScore) {
                bestScore = score; bestRoot = root; bestMinor = minor == 1;
            }
        }
    }
    // Conventional enharmonic key names: Eb/Bb/Ab, not D#/A#/G#.
    static NSString *const majorKeyNames[12] = {
        @"C", @"Db", @"D", @"Eb", @"E", @"F",
        @"F#", @"G", @"Ab", @"A", @"Bb", @"B"};
    static NSString *const minorKeyNames[12] = {
        @"Cm", @"C#m", @"Dm", @"Ebm", @"Em", @"Fm",
        @"F#m", @"Gm", @"G#m", @"Am", @"Bbm", @"Bm"};
    NSString *key = bestMinor ? minorKeyNames[bestRoot]
                              : majorKeyNames[bestRoot];

    // Tempo: autocorrelation of block-energy onsets, 60-180 BPM.
    double tempo = 0;
    {
        NSUInteger n = blockCount;
        float *onset = calloc(n, sizeof(float));
        for (NSUInteger b = 1; b < n; b++)
            onset[b] = MAX(0, blockEnergy[b] - blockEnergy[b - 1]);
        double best = 0;
        for (double bpm = 60; bpm <= 180; bpm += 1) {
            NSUInteger lag = (NSUInteger)lround(60.0 / bpm / blockSeconds);
            if (lag < 1 || lag >= n) continue;
            double sum = 0;
            for (NSUInteger b = lag; b < n; b++) sum += onset[b] * onset[b - lag];
            if (sum > best) { best = sum; tempo = bpm; }
        }
        free(onset);
    }
    free(blockEnergy);

    return @{
        @"segments": segments, @"key": key, @"tempo": @(tempo),
        @"duration": @(frames / sampleRate),
        @"midiNotes": midiNotes, @"midiDrums": midiDrums,
    };
}

// Pasted lyrics parsed into sung lines and section headers.
// A header ("[verse 1]") is not sung: it used to consume one
// distribution slot, shifting every real line one slot later.
// A leading LRC timestamp ("[0:24] Jenny...") is kept as the
// line's explicit start.
- (NSArray<NSDictionary *> *)parsePastedLyrics:(NSString *)text {
    NSMutableArray *parsed = [NSMutableArray array];
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:
             [NSCharacterSet newlineCharacterSet]]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (!line.length) continue;
        double explicitStart = -1;
        if ([line hasPrefix:@"["]) {
            NSRange close = [line rangeOfString:@"]"];
            if (close.location != NSNotFound && close.location > 1) {
                NSString *inside = [line substringWithRange:
                    NSMakeRange(1, close.location - 1)];
                NSArray *parts = [inside componentsSeparatedByString:@":"];
                if (parts.count == 2 &&
                    [parts[0] rangeOfCharacterFromSet:
                        [[NSCharacterSet decimalDigitCharacterSet]
                            invertedSet]].location == NSNotFound &&
                    [parts[1] doubleValue] >= 0 &&
                    [parts[1] rangeOfCharacterFromSet:
                        [[NSCharacterSet characterSetWithCharactersInString:
                            @"0123456789."] invertedSet]].location ==
                        NSNotFound) {
                    explicitStart = [parts[0] doubleValue] * 60 +
                        [parts[1] doubleValue];
                    line = [[line substringFromIndex:close.location + 1]
                        stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceCharacterSet]];
                    if (!line.length) continue;
                }
            }
        }
        // Bracketed section labels only: a parenthesized line is
        // usually a sung backing vocal, not a header.
        BOOL header = explicitStart < 0 &&
            [line hasPrefix:@"["] && [line hasSuffix:@"]"];
        NSMutableDictionary *entry = [@{@"text": line,
            @"header": @(header)} mutableCopy];
        if (explicitStart >= 0) entry[@"start"] = @(explicitStart);
        [parsed addObject:entry];
    }
    return parsed;
}

// A lyric that starts on a chord change belongs to that chord.
// Recognition timestamps lag the onset a little and Whisper
// segment starts run a little early, so a start within 0.6s of
// a segment boundary is pulled onto the boundary instead of
// landing under the neighbouring chord.
- (double)snapLyricStartToChordChange:(double)t {
    double best = t, bestDistance = 0.6;
    for (NSDictionary *seg in self.segments) {
        double start = [seg[@"start"] doubleValue];
        double distance = fabs(t - start);
        if (distance <= bestDistance) {
            bestDistance = distance;
            best = start;
        }
    }
    return best;
}

// Assemble timed lyric lines from parsed entries and one start
// time per sung line. Headers ride at the next sung line's time
// (or the previous line's, when trailing) and print above it.
- (NSArray<NSDictionary *> *)lyricLinesFromParsed:(NSArray<NSDictionary *> *)parsed
                                       sungTimes:(NSArray<NSNumber *> *)sungTimes {
    NSMutableArray *timed = [NSMutableArray array];
    NSUInteger sungIndex = 0;
    double lastTime = sungTimes.count ? [sungTimes.firstObject doubleValue] : 0;
    for (NSDictionary *entry in parsed) {
        double t;
        if ([entry[@"header"] boolValue]) {
            t = sungIndex < sungTimes.count
                ? [sungTimes[sungIndex] doubleValue] : lastTime;
        } else {
            t = sungIndex < sungTimes.count
                ? [sungTimes[sungIndex] doubleValue] : lastTime;
            sungIndex++;
            lastTime = t;
        }
        if (!isfinite(t) || t < 0) t = lastTime;
        double snapped = [self snapLyricStartToChordChange:t];
        // Starts must never run backwards: guideText interleaves in
        // order, so a decreasing start prints its line late.
        if (![entry[@"header"] boolValue])
            lastTime = MAX(lastTime, snapped);
        [timed addObject:@{@"start": @(MAX(snapped, lastTime)),
                            @"text": entry[@"text"]}];
    }
    return timed;
}

// Assign each sung line to a chord slot (a segment start, with
// long held chords split at the median segment length) instead
// of spreading lines evenly over the timeline. Even spreading
// smeared every instrumental gap -- the intro, a turnaround bar
// between sections -- across all the lines, so each line landed
// a little later than the last until it sat under the wrong
// chord. Here lines prefer consecutive slots, an anchor (a
// recognized word time, or an explicit LRC time) pulls its line
// to the slot it was sung on, and a gap is absorbed as skipped
// slots right before the next anchored line, where the
// instrumental bars actually are. Unanchored lines between
// anchors interpolate between them, lines before the first
// anchor extrapolate backwards at the anchored line rate (so a
// real intro stays an intro), and lines after the last anchor
// spread over the remaining timeline at whichever is wider, the
// anchored rate or the remaining-timeline spread, instead of
// compressing into consecutive slots when recognition stopped
// partway through the song. With no anchors at all there is no
// vocal-entry evidence, so the lines are assigned directly to
// evenly spaced slots from the first slot to the last.
- (NSArray<NSNumber *> *)sungTimesAssigningAnchors:(NSArray *)anchors
                                           weights:(NSArray<NSNumber *> *)weights {
    NSUInteger count = anchors.count;
    if (!count || !self.segments.count) return nil;
    NSMutableArray<NSNumber *> *durations = [NSMutableArray array];
    for (NSDictionary *seg in self.segments) {
        double d = [seg[@"end"] doubleValue] - [seg[@"start"] doubleValue];
        if (d > 0) [durations addObject:@(d)];
    }
    if (!durations.count) return nil;
    [durations sortUsingSelector:@selector(compare:)];
    double bar = [durations[durations.count / 2] doubleValue];
    bar = MAX(0.75, MIN(8.0, bar));
    NSMutableArray<NSNumber *> *slotStarts = [NSMutableArray array];
    NSMutableArray<NSNumber *> *slotEnds = [NSMutableArray array];
    for (NSDictionary *seg in self.segments) {
        double start = [seg[@"start"] doubleValue];
        double end = [seg[@"end"] doubleValue];
        if (end <= start) continue;
        NSInteger pieces = (NSInteger)lround((end - start) / bar);
        pieces = MAX(1, MIN(16, pieces));
        for (NSInteger p = 0; p < pieces; p++) {
            [slotStarts addObject:@(start + (end - start) * p / pieces)];
            [slotEnds addObject:@(start + (end - start) * (p + 1) / pieces)];
        }
    }
    NSUInteger slots = slotStarts.count;
    if (!slots) return nil;
    // Direct even assignment: the no-anchor result, and also the
    // fallback if a DP allocation fails, so a memory failure can
    // never silently clear the lyrics.
    NSArray<NSNumber *> *(^evenTimes)(void) = ^{
        NSMutableArray<NSNumber *> *times =
            [NSMutableArray arrayWithCapacity:count];
        for (NSUInteger i = 0; i < count; i++) {
            NSUInteger slot = count > 1
                ? (NSUInteger)lround((double)i * (slots - 1) / (count - 1))
                : 0;
            if (slot >= slots) slot = slots - 1;
            [times addObject:slotStarts[slot]];
        }
        return times;
    };
    BOOL anyAnchor = NO;
    for (id anchor in anchors)
        if (anchor != [NSNull null]) { anyAnchor = YES; break; }
    if (!anyAnchor) return evenTimes();

    // Expected slot per line, used as the prior for unanchored
    // lines. Anchored lines get the slot containing their anchor.
    double *expected = malloc(sizeof(double) * count);
    if (!expected) return evenTimes();
    NSMutableArray<NSNumber *> *rates = [NSMutableArray array];
    NSInteger firstAnchored = -1, lastAnchored = -1;
    double firstSlot = 0, lastSlot = 0;
    NSInteger previousLine = -1;
    double previousSlot = 0;
    for (NSUInteger i = 0; i < count; i++) {
        expected[i] = 0;
        id anchor = anchors[i];
        if (anchor == [NSNull null]) continue;
        double a = [anchor doubleValue];
        NSUInteger slot = slots - 1;
        for (NSUInteger j = 0; j < slots; j++) {
            if (a < [slotEnds[j] doubleValue]) { slot = j; break; }
        }
        expected[i] = (double)slot;
        if (firstAnchored < 0) {
            firstAnchored = (NSInteger)i;
            firstSlot = (double)slot;
        }
        lastAnchored = (NSInteger)i;
        lastSlot = (double)slot;
        if (previousLine >= 0 && (NSInteger)i > previousLine) {
            [rates addObject:@(((double)slot - previousSlot) /
                               ((double)i - (double)previousLine))];
        }
        previousLine = (NSInteger)i;
        previousSlot = (double)slot;
    }
    // Median anchored spacing, so one instrumental gap between
    // two anchors does not set the rate for the whole song.
    double rate = 1.0;
    if (rates.count) {
        [rates sortUsingSelector:@selector(compare:)];
        rate = MAX(0.5, [rates[rates.count / 2] doubleValue]);
    }
    previousLine = -1;
    previousSlot = 0;
    for (NSUInteger i = 0; i < count; i++) {
        if (anchors[i] == [NSNull null]) continue;
        if (previousLine >= 0) {
            for (NSInteger k = previousLine + 1; k < (NSInteger)i; k++) {
                expected[k] = previousSlot +
                    (expected[i] - previousSlot) *
                    ((double)k - (double)previousLine) /
                    ((double)i - (double)previousLine);
            }
        }
        previousLine = (NSInteger)i;
        previousSlot = expected[i];
    }
    // Lines before the first anchor compress into the slots
    // actually available before it instead of extrapolating at
    // the full rate and clamping onto slot 0, which piled the
    // whole first verse at 0:00 whenever the first trusted
    // anchor sat only a few bars in.
    if (firstAnchored > 0) {
        double step = MIN(rate, firstSlot / (double)firstAnchored);
        for (NSInteger i = 0; i < firstAnchored; i++)
            expected[i] = MAX(0, firstSlot - (firstAnchored - i) * step);
    }
    if (lastAnchored >= 0 && lastAnchored < (NSInteger)count - 1) {
        double spread = ((double)slots - 1 - lastSlot) /
            ((double)count - 1 - (double)lastAnchored);
        double step = MAX(rate, spread);
        for (NSUInteger i = (NSUInteger)lastAnchored + 1; i < count; i++)
            expected[i] = MIN((double)slots - 1,
                              lastSlot + ((double)i - lastAnchored) * step);
    }

    if (slots > NSUIntegerMax / count ||
        count * slots > NSUIntegerMax / sizeof(double)) {
        free(expected);
        return evenTimes();
    }
    double *dp = malloc(sizeof(double) * count * slots);
    int *back = malloc(sizeof(int) * count * slots);
    double *prefix = malloc(sizeof(double) * slots);
    int *prefixArg = malloc(sizeof(int) * slots);
    if (!dp || !back || !prefix || !prefixArg) {
        free(dp); free(back); free(prefix); free(prefixArg);
        free(expected);
        return evenTimes();
    }
    // Each skipped slot costs this much. It must stay below the
    // unanchored prior's pull toward the expected slot, or
    // trailing lines compress into consecutive slots again.
    const double skipCost = 0.35;
    for (NSUInteger i = 0; i < count; i++) {
        if (i > 0) {
            for (NSUInteger j = 0; j < slots; j++) {
                double value = dp[(i - 1) * slots + j] - skipCost * (double)j;
                if (j == 0 || value < prefix[j - 1]) {
                    prefix[j] = value;
                    prefixArg[j] = (int)j;
                } else {
                    prefix[j] = prefix[j - 1];
                    prefixArg[j] = prefixArg[j - 1];
                }
            }
        }
        for (NSUInteger j = 0; j < slots; j++) {
            double node = 0;
            id anchor = anchors[i];
            if (anchor != [NSNull null]) {
                // Slot-interval distance: zero anywhere inside the
                // slot the anchor was sung in, then the distance
                // to the nearest edge. The linear term and the
                // outside constant make landing in the neighbouring
                // slot cost more than a skipped slot saves, so an
                // anchor in the second half of a slot, or exactly
                // on its end boundary, still takes that slot.
                double a = [anchor doubleValue];
                double start = [slotStarts[j] doubleValue];
                double end = [slotEnds[j] doubleValue];
                double d = 0, asymmetry = 1.0;
                BOOL outside = NO;
                if (a < start) {
                    d = (start - a) / bar;
                    asymmetry = 1.5;
                    outside = YES;
                } else if (a >= end) {
                    d = (a - end) / bar;
                    outside = YES;
                }
                double weight = i < weights.count
                    ? [weights[i] doubleValue] : 3.0;
                node = weight * MIN(d + 2.0 * d * d, 10.0) * asymmetry +
                    (outside ? 0.2 * weight : 0);
            } else {
                double d = (double)j - expected[i];
                node = 0.12 * MIN(d * d, 64.0);
            }
            if (i == 0) {
                dp[j] = node;
                back[j] = -1;
                continue;
            }
            // Step costs: consecutive slot free, same slot (two
            // lines in one bar) a little, each skipped slot
            // (instrumental bar) a little more.
            double best = dp[(i - 1) * slots + j] + 0.8;
            int bestK = (int)j;
            if (j >= 1 && dp[(i - 1) * slots + j - 1] < best) {
                best = dp[(i - 1) * slots + j - 1];
                bestK = (int)j - 1;
            }
            if (j >= 2) {
                double skip = skipCost * ((double)j - 1) + prefix[j - 2];
                if (skip < best) {
                    best = skip;
                    bestK = prefixArg[j - 2];
                }
            }
            dp[i * slots + j] = best + node;
            back[i * slots + j] = bestK;
        }
    }
    NSUInteger last = 0;
    for (NSUInteger j = 1; j < slots; j++)
        if (dp[(count - 1) * slots + j] < dp[(count - 1) * slots + last])
            last = j;
    NSMutableArray<NSNumber *> *times =
        [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) [times addObject:@0];
    NSInteger slot = (NSInteger)last;
    for (NSInteger i = (NSInteger)count - 1; i >= 0; i--) {
        double start = [slotStarts[(NSUInteger)slot] doubleValue];
        double end = [slotEnds[(NSUInteger)slot] doubleValue];
        double t = start;
        id anchor = anchors[(NSUInteger)i];
        if (anchor != [NSNull null]) {
            double a = [anchor doubleValue];
            // An anchor inside the assigned slot is the line's
            // real start (mid-bar entry, recognition lag); one
            // outside it was pulled to this slot on purpose.
            if (a >= start && a < end) t = a;
        }
        times[(NSUInteger)i] = @(t);
        slot = back[(NSUInteger)i * slots + (NSUInteger)slot];
        if (slot < 0) slot = 0;
    }
    free(dp); free(back); free(prefix); free(prefixArg);
    free(expected);
    // Unanchored lines that landed in the same chord slot all
    // took the slot's start, printing as a block under one
    // chord. Spread each unanchored run evenly in time between
    // the anchored lines bounding it (the song start/end at
    // the edges) so every line carries its own start and
    // interleaves under the chord it is actually sung over.
    // Anchored lines keep their recognized times exactly.
    double songEnd = self.duration > 0 ? self.duration
        : [slotEnds.lastObject doubleValue];
    NSInteger runStart = -1;
    for (NSUInteger i = 0; i <= count; i++) {
        BOOL anchored = i < count && anchors[i] != [NSNull null];
        if (!anchored && i < count) {
            if (runStart < 0) runStart = (NSInteger)i;
            continue;
        }
        if (runStart >= 0) {
            NSUInteger runCount = i - (NSUInteger)runStart;
            double to = i < count ? [times[i] doubleValue] : songEnd;
            // A run before the first anchor starts one typical
            // line-length per line before that anchor, not at
            // 0:00: whatever precedes that start is the
            // instrumental intro, and guideText labels it as
            // such instead of printing vocals over it.
            double typicalLine = MAX(1.5, MIN(4.0, rate * bar));
            double from = runStart > 0
                ? [times[(NSUInteger)runStart - 1] doubleValue]
                : MAX(0, to - (double)runCount * typicalLine);
            if (to > from) {
                for (NSUInteger k = 0; k < runCount; k++) {
                    double t = from + (to - from) *
                        ((double)k + (runStart > 0 ? 1.0 : 0.0)) /
                        ((double)runCount + (runStart > 0 ? 1.0 : 0.0));
                    // Never move a line earlier than the slot
                    // assignment put it when that assignment was
                    // already past the run's even position and
                    // still before the bounding anchor: the DP
                    // knew about instrumental gaps the even
                    // spread does not.
                    double assigned =
                        [times[(NSUInteger)runStart + k] doubleValue];
                    if (assigned > t && assigned < to) t = assigned;
                    times[(NSUInteger)runStart + k] = @(t);
                }
            }
            runStart = -1;
        }
    }
    // Final monotonic guard for the spread above.
    double floorTime = 0;
    for (NSUInteger i = 0; i < count; i++) {
        double t = MAX([times[i] doubleValue], floorTime);
        times[i] = @(t);
        floorTime = t;
    }
    return times;
}

- (NSArray<NSString *> *)normalizedLyricTokens:(NSString *)text {
    NSMutableArray *tokens = [NSMutableArray array];
    NSCharacterSet *keep = [NSCharacterSet alphanumericCharacterSet];
    for (NSString *word in [text.lowercaseString
             componentsSeparatedByCharactersInSet:
                 [NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
        NSString *token = [[word componentsSeparatedByCharactersInSet:
            [keep invertedSet]] componentsJoinedByString:@""];
        if (token.length) [tokens addObject:token];
    }
    return tokens;
}

// Force-align the pasted tokens to the recognized words as one
// sequence (not line by line): a repeated "Jenny" or a common
// first word cannot steal an earlier line's position, and words
// the recognizer hallucinates over the intro are gapped instead
// of anchoring the first line at zero. Returns one anchor per
// sung line (NSNull when a line matched too little to trust),
// or nil when nothing matched at all.
- (NSArray *)anchorsMatchingWords:(NSArray<NSDictionary *> *)words
                           parsed:(NSArray<NSDictionary *> *)parsed {
    NSMutableArray<NSString *> *pasted = [NSMutableArray array];
    NSMutableArray<NSNumber *> *pastedLine = [NSMutableArray array];
    NSMutableArray<NSNumber *> *pastedOffset = [NSMutableArray array];
    NSMutableArray *anchors = [NSMutableArray array];
    NSUInteger sungIndex = 0;
    for (NSDictionary *entry in parsed) {
        // Parsed entries are dictionaries this class builds, but
        // a value that crossed JSON or a restore can carry
        // NSNull (or another type) where a number or string
        // belongs, and NSNull answers neither boolValue nor
        // doubleValue. Treat anything mistyped as missing
        // instead of crashing guide preparation on it.
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        id header = entry[@"header"];
        if ([header isKindOfClass:[NSNumber class]] &&
            [header boolValue]) continue;
        id explicitStart = entry[@"start"];
        BOOL validStart =
            [explicitStart isKindOfClass:[NSNumber class]] &&
            isfinite([explicitStart doubleValue]) &&
            [explicitStart doubleValue] >= 0;
        [anchors addObject:validStart ? explicitStart
                                      : [NSNull null]];
        id entryText = entry[@"text"];
        NSArray<NSString *> *tokens = [self normalizedLyricTokens:
            [entryText isKindOfClass:[NSString class]]
                ? entryText : @""];
        for (NSUInteger t = 0; t < tokens.count; t++) {
            [pasted addObject:tokens[t]];
            [pastedLine addObject:@(sungIndex)];
            [pastedOffset addObject:@(t)];
        }
        sungIndex++;
    }
    // Same guard for the recognized words: a token that is not
    // a string cannot match, and a start that is not a finite
    // number (NSNull included) must never reach matchedTime,
    // where doubleValue on it crashed. Dropping the word gaps
    // it in the alignment, which the DP already handles.
    NSMutableArray<NSDictionary *> *cleanWords =
        [NSMutableArray arrayWithCapacity:words.count];
    for (NSDictionary *word in words) {
        if (![word isKindOfClass:[NSDictionary class]]) continue;
        id token = word[@"token"];
        id wordStart = word[@"start"];
        if (![token isKindOfClass:[NSString class]] ||
            ![(NSString *)token length]) continue;
        if (![wordStart isKindOfClass:[NSNumber class]] ||
            !isfinite([wordStart doubleValue]) ||
            [wordStart doubleValue] < 0) continue;
        [cleanWords addObject:@{@"token": token,
                                 @"start": wordStart}];
    }
    words = cleanWords;
    NSUInteger pCount = pasted.count, rCount = words.count;
    if (!pCount || !rCount ||
        (double)(pCount + 1) * (rCount + 1) > 6000000) {
        for (id anchor in anchors)
            if ([anchor isKindOfClass:[NSNumber class]])
                return anchors;
        return nil;
    }
    NSUInteger cols = rCount + 1;
    // The cell cap above bounds this allocation; on failure the
    // explicit anchors still stand and the caller falls back to
    // an even assignment for the rest, never to no lyrics.
    float *dp = malloc(sizeof(float) * (pCount + 1) * cols);
    if (!dp) {
        for (id anchor in anchors)
            if ([anchor isKindOfClass:[NSNumber class]])
                return anchors;
        return nil;
    }
    for (NSUInteger i = 0; i <= pCount; i++) dp[i * cols] = -2.0f * i;
    for (NSUInteger j = 0; j <= rCount; j++) dp[j] = -1.0f * j;
    for (NSUInteger i = 1; i <= pCount; i++) {
        for (NSUInteger j = 1; j <= rCount; j++) {
            BOOL equal = [pasted[i - 1]
                isEqualToString:words[j - 1][@"token"]];
            float diagonal = dp[(i - 1) * cols + j - 1] +
                (equal ? 3.0f : -2.0f);
            float missing = dp[(i - 1) * cols + j] - 2.0f;
            float extra = dp[i * cols + j - 1] - 1.0f;
            dp[i * cols + j] = MAX(diagonal, MAX(missing, extra));
        }
    }
    NSMutableArray<NSNumber *> *matchedTime =
        [NSMutableArray arrayWithCapacity:pCount];
    for (NSUInteger i = 0; i < pCount; i++)
        [matchedTime addObject:@(-1)];
    NSInteger i = (NSInteger)pCount, j = (NSInteger)rCount;
    while (i > 0 && j > 0) {
        BOOL equal = [pasted[(NSUInteger)i - 1]
            isEqualToString:words[(NSUInteger)j - 1][@"token"]];
        float here = dp[(NSUInteger)i * cols + (NSUInteger)j];
        // A repeated chorus recognized once ties between matching
        // the first pasted occurrence and the last one. Gapping
        // this pasted token on a tie hands the recognized words
        // to the earliest pasted occurrence instead of letting
        // the final chorus steal the first chorus's anchors.
        if (equal && here == dp[(NSUInteger)(i - 1) * cols +
                                (NSUInteger)(j - 1)] + 3.0f &&
            here == dp[(NSUInteger)(i - 1) * cols +
                       (NSUInteger)j] - 2.0f) {
            i--;
        } else if (equal && here == dp[(NSUInteger)(i - 1) * cols +
                                (NSUInteger)(j - 1)] + 3.0f) {
            matchedTime[(NSUInteger)i - 1] =
                words[(NSUInteger)j - 1][@"start"];
            i--; j--;
        } else if (here == dp[(NSUInteger)(i - 1) * cols +
                              (NSUInteger)j] - 2.0f) {
            i--;
        } else {
            j--;
        }
    }
    free(dp);
    NSMutableArray<NSNumber *> *lineMatched =
        [NSMutableArray arrayWithCapacity:sungIndex];
    NSMutableArray<NSNumber *> *lineTokens =
        [NSMutableArray arrayWithCapacity:sungIndex];
    NSMutableArray<NSNumber *> *lineDistinctive =
        [NSMutableArray arrayWithCapacity:sungIndex];
    for (NSUInteger line = 0; line < sungIndex; line++) {
        [lineMatched addObject:@0];
        [lineTokens addObject:@0];
        [lineDistinctive addObject:@NO];
    }
    // Words that appear in nearly every song cannot anchor a
    // line on their own: a recognizer hallucination or a common
    // word from a neighbouring line matches them anywhere. A
    // matched token outside this set, at least three letters
    // long, is distinctive enough to carry an anchor.
    static NSSet<NSString *> *commonTokens = nil;
    static dispatch_once_t commonOnce;
    dispatch_once(&commonOnce, ^{
        commonTokens = [NSSet setWithObjects:
            @"i", @"you", @"me", @"my", @"we", @"the", @"a", @"an",
            @"and", @"or", @"but", @"oh", @"ooh", @"yeah", @"know",
            @"dont", @"cant", @"wont", @"im", @"youre", @"its",
            @"it", @"is", @"are", @"was", @"be", @"to", @"of",
            @"in", @"on", @"for", @"with", @"that", @"this",
            @"all", @"so", @"just", @"like", @"do", @"did",
            @"have", @"has", @"will", @"would", @"can", @"could",
            @"there", @"here", @"what", @"when", @"where", @"who",
            @"how", @"not", @"no", @"yes", nil];
    });
    NSMutableArray *lineAnchor = [anchors mutableCopy];
    for (NSUInteger t = 0; t < pCount; t++) {
        NSUInteger line = [pastedLine[t] unsignedIntegerValue];
        lineTokens[line] = @(lineTokens[line].unsignedIntegerValue + 1);
        id matched = matchedTime[t];
        double time = [matched isKindOfClass:[NSNumber class]]
            ? [matched doubleValue] : -1;
        if (!isfinite(time) || time < 0) continue;
        lineMatched[line] = @(lineMatched[line].unsignedIntegerValue + 1);
        if (pasted[t].length >= 3 &&
            ![commonTokens containsObject:pasted[t]])
            lineDistinctive[line] = @YES;
        if (![lineAnchor[line] isKindOfClass:[NSNumber class]]) {
            double start = time -
                0.35 * [pastedOffset[t] doubleValue];
            lineAnchor[line] = @(MAX(0, start));
        }
    }
    NSUInteger trusted = 0;
    double previous = -1;
    NSInteger previousLine = -1;
    for (NSUInteger line = 0; line < sungIndex; line++) {
        if ([anchors[line] isKindOfClass:[NSNumber class]]) {
            trusted++;
            previous = [anchors[line] doubleValue];
            previousLine = (NSInteger)line;
            continue;
        }
        NSUInteger matched = lineMatched[line].unsignedIntegerValue;
        NSUInteger total = lineTokens[line].unsignedIntegerValue;
        // Trust needs a distinctive matched token plus either a
        // meaningful fraction of the line matched (at least a
        // quarter, at least two tokens) or a single distinctive
        // token carrying a very short line. Common words alone
        // -- "I know", "oh I know" -- never anchor, however many
        // of them matched, and two matched tokens in a long line
        // are not enough either; neighbouring anchors carry
        // those lines by interpolation instead.
        BOOL trust =
            [lineAnchor[line] isKindOfClass:[NSNumber class]] &&
            lineDistinctive[line].boolValue &&
            ((matched >= 2 && matched * 4 >= total) ||
             (matched == 1 && total <= 3));
        // Density plausibility: an anchor for a later line that
        // leaves no room for the lines before it is a mis-match
        // (a repeated line recognized at its later occurrence, or
        // hallucinated words over the intro), not a vocal entry.
        // Trusting it extrapolated every preceding line backwards
        // and clamped them all onto 0:00 under the first chord,
        // however long the instrumental intro actually was. A
        // sung line needs roughly a second; require that much
        // room since the previous trusted line (or the start).
        // lineAnchor holds NSNull for a line nothing matched;
        // NSNull does not respond to doubleValue, so reading it
        // unguarded crashed guide preparation on any pasted
        // lyric line the recognizer did not match.
        double anchorTime =
            [lineAnchor[line] isKindOfClass:[NSNumber class]]
                ? [lineAnchor[line] doubleValue] : -1;
        double roomStart = previousLine >= 0 ? previous : 0;
        NSUInteger linesSince = previousLine >= 0
            ? line - (NSUInteger)previousLine : line;
        BOOL plausible = anchorTime >=
            roomStart + (double)linesSince * 0.9;
        if (trust && plausible && anchorTime > previous) {
            anchors[line] = lineAnchor[line];
            previous = anchorTime;
            previousLine = (NSInteger)line;
            trusted++;
        }
    }
    return trusted ? anchors : nil;
}

// Align pasted lyrics to the recording with on-device speech
// recognition: free, nothing leaves the device, and the vocal
// entry (after any intro) anchors the lines to the chords they
// are actually sung over. Any failure falls back to assigning
// the lines to chord slots with no anchors.
- (void)alignPastedLyrics:(NSString *)text url:(NSURL *)url
               completion:(void (^)(void))completion {
    NSArray<NSDictionary *> *parsed = [self parsePastedLyrics:text];
    NSUInteger sung = 0, explicit = 0;
    for (NSDictionary *entry in parsed) {
        if ([entry[@"header"] boolValue]) continue;
        sung++;
        if (entry[@"start"]) explicit++;
    }
    NSUInteger alignGeneration = self.analysisGeneration;
    void (^assign)(NSArray *) = ^(NSArray *anchors) {
        // A new song / History guide superseded this alignment
        // while recognition ran: never overwrite its lyrics with
        // this song's, and never run the assignment against the
        // new song's segments. The caller's generation check
        // drops the completion.
        if (alignGeneration != self.analysisGeneration ||
            ![url isEqual:self.audioURL]) {
            completion();
            return;
        }
        if (!anchors) {
            NSMutableArray *nulls = [NSMutableArray array];
            for (NSDictionary *entry in parsed) {
                if ([entry[@"header"] boolValue]) continue;
                [nulls addObject:entry[@"start"] ?: [NSNull null]];
            }
            anchors = nulls;
        }
        NSMutableArray *weights = [NSMutableArray array];
        NSUInteger index = 0;
        for (NSDictionary *entry in parsed) {
            if ([entry[@"header"] boolValue]) continue;
            BOOL explicitLine = entry[@"start"] != nil &&
                anchors && anchors[index] != [NSNull null];
            [weights addObject:@(explicitLine ? 6.0 : 3.0)];
            index++;
        }
        NSArray *times = [self sungTimesAssigningAnchors:anchors
                                                 weights:weights];
        BOOL anyAnchor = NO;
        for (id anchor in anchors)
            if (anchor != [NSNull null]) { anyAnchor = YES; break; }
        self.lyricTimingAnchored = anyAnchor && times != nil;
        self.lyricLines = times
            ? [self lyricLinesFromParsed:parsed sungTimes:times]
            : @[];
        completion();
    };
    void (^fallback)(void) = ^{
        NSMutableArray *anchors = [NSMutableArray array];
        for (NSDictionary *entry in parsed) {
            if ([entry[@"header"] boolValue]) continue;
            [anchors addObject:entry[@"start"] ?: [NSNull null]];
        }
        assign(anchors);
    };
    if (!sung || !self.segments.count) {
        self.lyricLines = @[];
        self.lyricTimingAnchored = NO;
        completion();
        return;
    }
    if (explicit * 2 >= sung) { fallback(); return; }
    self.statusLabel.text = EZCG(@"EZChordGuide.AligningLyrics",
        @"Aligning lyrics…");
    void (^run)(void) = ^{
        if (alignGeneration != self.analysisGeneration ||
            ![url isEqual:self.audioURL]) {
            completion();
            return;
        }
        SFSpeechRecognizer *recognizer = [[SFSpeechRecognizer alloc]
            initWithLocale:[NSLocale currentLocale]];
        if (!recognizer || !recognizer.supportsOnDeviceRecognition) {
            SFSpeechRecognizer *english = [[SFSpeechRecognizer alloc]
                initWithLocale:[NSLocale localeWithLocaleIdentifier:@"en-US"]];
            if (english.supportsOnDeviceRecognition) recognizer = english;
        }
        if (!recognizer || !recognizer.isAvailable ||
            !recognizer.supportsOnDeviceRecognition) {
            fallback();
            return;
        }
        SFSpeechURLRecognitionRequest *request =
            [[SFSpeechURLRecognitionRequest alloc] initWithURL:url];
        request.requiresOnDeviceRecognition = YES;
        request.shouldReportPartialResults = YES;
        // Distinctive words only: handing the recognizer every
        // full lyric line biases it toward reporting those lines
        // over the intro, and long contextual lists can fail the
        // request outright, silently dropping to the fallback.
        NSMutableArray *context = [NSMutableArray array];
        NSMutableSet *seen = [NSMutableSet set];
        for (NSDictionary *entry in parsed) {
            if ([entry[@"header"] boolValue]) continue;
            for (NSString *token in
                     [self normalizedLyricTokens:entry[@"text"]]) {
                if (token.length >= 4 && ![seen containsObject:token]) {
                    [seen addObject:token];
                    [context addObject:token];
                    if (context.count >= 50) break;
                }
            }
            if (context.count >= 50) break;
        }
        request.contextualStrings = context;
        __block BOOL finished = NO;
        __block NSArray<NSDictionary *> *bestWords = @[];
        __block NSTimeInterval lastPartialRebuild = 0;
        void (^finish)(void) = ^{
            if (finished) return;
            finished = YES;
            // A stale finish (watchdog or a late result for a
            // superseded song) must not cancel the newer song's
            // recognition task, which now lives in the same
            // properties.
            if (alignGeneration != self.analysisGeneration ||
                ![url isEqual:self.audioURL]) {
                completion();
                return;
            }
            [self.lyricAlignTask cancel];
            self.lyricAlignTask = nil;
            self.lyricAlignRecognizer = nil;
            // The token alignment is the one expensive step here
            // and it reads only the captured words and parsed
            // lyrics, so it runs off the main thread; the
            // assignment itself stays on main with the segments.
            NSArray<NSDictionary *> *words = bestWords;
            dispatch_async(dispatch_get_global_queue(
                QOS_CLASS_USER_INITIATED, 0), ^{
                NSArray *anchors = [self anchorsMatchingWords:words
                                                       parsed:parsed];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (alignGeneration != self.analysisGeneration ||
                        ![url isEqual:self.audioURL]) {
                        completion();
                    } else if (anchors) {
                        assign(anchors);
                    } else {
                        fallback();
                    }
                });
            });
        };
        self.lyricAlignRecognizer = recognizer;
        self.lyricAlignTask = [recognizer
            recognitionTaskWithRequest:request
            resultHandler:^(SFSpeechRecognitionResult *result,
                            NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (finished) return;
                // Partial results arrive constantly and rebuilding
                // the whole word list each time is O(n^2) on the
                // main queue; coarse rebuilds still insure against
                // a hung task, and the final result always rebuilds.
                NSTimeInterval now = [NSDate date].timeIntervalSince1970;
                if (result && (error || result.isFinal ||
                               now - lastPartialRebuild >= 1.5)) {
                    lastPartialRebuild = now;
                    NSMutableArray *words = [NSMutableArray array];
                    for (SFTranscriptionSegment *segment in
                             result.bestTranscription.segments) {
                        for (NSString *token in
                                 [self normalizedLyricTokens:segment.substring])
                            [words addObject:@{@"token": token,
                                                @"start": @(segment.timestamp)}];
                    }
                    if (words.count >= bestWords.count) bestWords = words;
                }
                if (error || result.isFinal) finish();
            });
        }];
        // Watchdog: a hung recognition must not hang the guide.
        // Partial words collected by then still anchor the lines
        // they cover; the rest take consecutive chord slots.
        double watchdog = MAX(60, MIN(self.duration + 60, 300));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(watchdog * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{ finish(); });
    };
    if ([SFSpeechRecognizer authorizationStatus] ==
            SFSpeechRecognizerAuthorizationStatusAuthorized) {
        run();
    } else if ([SFSpeechRecognizer authorizationStatus] ==
            SFSpeechRecognizerAuthorizationStatusNotDetermined) {
        [SFSpeechRecognizer requestAuthorization:
            ^(SFSpeechRecognizerAuthorizationStatus status) {
            dispatch_async(dispatch_get_main_queue(), ^{
                // The prompt can outlive the song that asked: a
                // stale grant must not start recognition for the
                // old audio over the new song's alignment.
                if (alignGeneration != self.analysisGeneration ||
                    ![url isEqual:self.audioURL]) {
                    completion();
                } else if (status ==
                        SFSpeechRecognizerAuthorizationStatusAuthorized) {
                    run();
                } else {
                    fallback();
                }
            });
        }];
    } else {
        fallback();
    }
}

- (void)transcribeLyricsForURL:(NSURL *)url completion:(void (^)(void))completion {
    NSString *token = [EZAuthManager shared].accessToken;
    // Size-check from file attributes and read/encode off the main
    // thread: a large movie pick used to be read whole (and base64'd)
    // on main before the 24 MB guard ever ran.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *attrs = [[NSFileManager defaultManager]
            attributesOfItemAtPath:url.path error:nil];
        unsigned long long fileSize = [attrs[NSFileSize] unsignedLongLongValue];
        NSData *data = (fileSize > 0 && fileSize <= 24 * 1024 * 1024)
            ? [NSData dataWithContentsOfURL:url] : nil;
        if (!data.length || !token.length) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.lyricLines = @[];
                completion();
            });
            return;
        }
        NSURL *endpoint = [NSURL URLWithString:
            [NSString stringWithFormat:@"%@/functions/v1/ez-whisper", EZSupabaseURL]];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:endpoint];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 180;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:[NSString stringWithFormat:@"Bearer %@", token]
       forHTTPHeaderField:@"Authorization"];
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
            @"audio_b64": [data base64EncodedStringWithOptions:0],
            @"filename": url.lastPathComponent ?: @"song.m4a",
            @"timestamps": @YES,
        } options:0 error:nil];
        [[[NSURLSession sharedSession] dataTaskWithRequest:request
            completionHandler:^(NSData *body, NSURLResponse *response, NSError *error) {
                id parsed = body.length
                    ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
                NSDictionary *json = [parsed isKindOfClass:[NSDictionary class]]
                    ? parsed : @{};
                // Whisper returns segment AND word timestamps
                // (ez-whisper asks for both granularities). A
                // segment start can sit at the top of an
                // instrumental intro, well before the first sung
                // word, so each line is anchored to the first
                // word inside its segment instead. A segment
                // carrying several lyric lines is split and its
                // lines spread across the segment by length, so
                // a whole verse never prints under one chord.
                NSMutableArray<NSNumber *> *wordStarts =
                    [NSMutableArray array];
                for (id word in [json[@"words"] isKindOfClass:[NSArray class]]
                         ? json[@"words"] : @[]) {
                    if ([word isKindOfClass:[NSDictionary class]] &&
                        [word[@"start"] isKindOfClass:[NSNumber class]])
                        [wordStarts addObject:word[@"start"]];
                }
                [wordStarts sortUsingSelector:@selector(compare:)];
                NSMutableArray *lines = [NSMutableArray array];
                for (id seg in [json[@"segments"] isKindOfClass:[NSArray class]] ? json[@"segments"] : @[]) {
                    if (![seg isKindOfClass:[NSDictionary class]]) continue;
                    NSString *text = [seg[@"text"] isKindOfClass:[NSString class]]
                        ? [seg[@"text"] stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
                    if (!text.length) continue;
                    double segStart = [seg[@"start"] isKindOfClass:[NSNumber class]]
                        ? [seg[@"start"] doubleValue] : 0;
                    double segEnd = [seg[@"end"] isKindOfClass:[NSNumber class]]
                        ? [seg[@"end"] doubleValue] : segStart;
                    if (segEnd < segStart) segEnd = segStart;
                    // First word at/after the segment start (a
                    // small tolerance for rounding) and before
                    // its end is the vocal onset for this line.
                    double onset = segStart;
                    for (NSNumber *wordStart in wordStarts) {
                        double w = [wordStart doubleValue];
                        if (w >= segStart - 0.25 && w <= segEnd + 0.25) {
                            // Clamp to the segment end: the 0.25s
                            // tolerance can put the first word past
                            // segEnd, and an onset beyond it made
                            // the per-line spread below run
                            // backwards (segEnd - onset < 0).
                            onset = MIN(segEnd, MAX(segStart, w));
                            break;
                        }
                        if (w > segEnd + 0.25) break;
                    }
                    NSMutableArray<NSString *> *parts =
                        [NSMutableArray array];
                    for (NSString *part in [text
                             componentsSeparatedByCharactersInSet:
                                 [NSCharacterSet newlineCharacterSet]]) {
                        NSString *trimmed = [part
                            stringByTrimmingCharactersInSet:
                                [NSCharacterSet
                                    whitespaceCharacterSet]];
                        if (trimmed.length) [parts addObject:trimmed];
                    }
                    if (!parts.count) parts = [@[text] mutableCopy];
                    double totalChars = 0;
                    for (NSString *part in parts)
                        totalChars += MAX(1, (double)part.length);
                    double cursor = onset;
                    for (NSString *part in parts) {
                        [lines addObject:@{@"start": @(cursor),
                                            @"text": part}];
                        cursor += (segEnd - onset) *
                            MAX(1, (double)part.length) / totalChars;
                    }
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    // Degenerate timestamps (every line at zero,
                    // or a span far too short for the line
                    // count) are not evidence vocals start at
                    // 0:00. Spread those lines over the song by
                    // length and mark the timing unanchored, so
                    // no intro is invented and no verse clusters
                    // under the first chord. A real first-word
                    // onset still anchors the spread's start.
                    double firstStart = lines.count
                        ? [lines.firstObject[@"start"] doubleValue] : 0;
                    double lastStart = lines.count
                        ? [lines.lastObject[@"start"] doubleValue] : 0;
                    BOOL degenerate = lines.count > 3 &&
                        (lastStart - firstStart <
                             (double)lines.count * 0.9);
                    NSMutableArray *snapped = [NSMutableArray array];
                    double floorTime = 0;
                    if (degenerate && self.duration > firstStart) {
                        double totalChars = 0;
                        for (NSDictionary *line in lines)
                            totalChars += MAX(1,
                                (double)[line[@"text"] length]);
                        double cursor = firstStart;
                        for (NSDictionary *line in lines) {
                            [snapped addObject:@{
                                @"start": @(cursor),
                                @"text": line[@"text"]}];
                            cursor += (self.duration - firstStart) *
                                MAX(1, (double)[line[@"text"] length]) /
                                totalChars;
                        }
                        self.lyricLines = snapped;
                        self.lyricTimingAnchored = firstStart > 1.0;
                    } else {
                        for (NSDictionary *line in lines) {
                            double t = MAX(floorTime,
                                [self snapLyricStartToChordChange:
                                    [line[@"start"] doubleValue]]);
                            floorTime = t;
                            [snapped addObject:@{@"start": @(t),
                                                  @"text": line[@"text"]}];
                        }
                        self.lyricLines = snapped;
                        // Degenerate timestamps with no known
                        // duration to spread over (the fallthrough
                        // above) are not anchored timing: claiming
                        // anchored here invented a 0:00 vocal entry
                        // from timestamps that prove nothing.
                        self.lyricTimingAnchored =
                            snapped.count > 0 && !degenerate;
                    }
                    completion();
                });
            }] resume];
    });
}

#pragma mark - Guide text

- (NSInteger)transpose { return (NSInteger)self.keyStepper.value; }
- (NSInteger)instrument {
    return MAX(0, MIN(5, self.selectedInstrument));
}
- (NSInteger)variation {
    return MAX(0, MIN(2, self.variationControl.selectedSegmentIndex));
}
// Legacy skill/comfort values derive from the one variation control
// (Easy = beginner/easy, Original = intermediate/original, Skilled &
// creative = advanced/stretch), so saved guides keep both fields for
// older builds and the shaping below reads the same as before.
- (NSInteger)skill { return [self variation]; }
- (NSInteger)comfort { return [self variation]; }
- (NSArray<NSString *> *)instrumentNames {
    return @[
        EZCG(@"EZChordGuide.Guitar", @"Guitar"),
        EZCG(@"EZChordGuide.Piano", @"Piano"),
        EZCG(@"EZChordGuide.Bass", @"Bass"),
        EZCG(@"EZChordGuide.Trumpet", @"Trumpet"),
        EZCG(@"EZChordGuide.Ukulele", @"Ukulele"),
        EZCG(@"EZChordGuide.Violin", @"Violin")];
}
- (NSString *)instrumentName {
    return [self instrumentNames][(NSUInteger)[self instrument]];
}
- (NSString *)variationName {
    return [self.variationControl
        titleForSegmentAtIndex:[self variation]] ?: @"";
}

- (void)chooseInstrument {
    if (self.presentedViewController || [self guideRecordingActive]) return;
    EZChordInstrumentPickerViewController *picker =
        [[EZChordInstrumentPickerViewController alloc] init];
    picker.titles = [self instrumentNames];
    picker.selectedIndex = [self instrument];
    __weak typeof(self) weakSelf = self;
    picker.onSelect = ^(NSInteger index) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.selectedInstrument = MAX(0, MIN(5, index));
        [strongSelf.instrumentButton
            setTitle:[strongSelf instrumentName]
            forState:UIControlStateNormal];
        [strongSelf settingsChanged];
    };
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:picker];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.navigationBar.standardAppearance = [EZTheme navigationBarAppearance];
    nav.navigationBar.scrollEdgeAppearance = [EZTheme navigationBarAppearance];
    nav.navigationBar.tintColor = [EZTheme goldColor];
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = nav.sheetPresentationController;
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                          UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    [self presentViewController:nav animated:YES completion:nil];
}

// Quality after variation shaping: Easy simplifies extensions to
// triads; Original and Skilled & creative keep everything detected.
- (NSInteger)shapedQuality:(NSInteger)quality {
    if (self.comfort == 2) return quality;
    if (self.comfort == 0 || self.skill == 0) {
        if (quality == 2 || quality == 3) return 0;
        if (quality == 4) return 1;
        if (quality == 5) return 1;
        if (quality == 6 || quality == 7) return 0;
    }
    return quality;
}

- (NSString *)chordNameRoot:(NSInteger)root quality:(NSInteger)quality {
    NSInteger r = ((root + self.transpose) % 12 + 12) % 12;
    if (self.instrument == 3) r = (r + 2) % 12; // Bb trumpet written pitch
    return [NSString stringWithFormat:@"%@%@",
        EZNoteNames()[r], EZQualitySuffixes()[[self shapedQuality:quality]]];
}

- (NSString *)timeString:(double)seconds {
    return [NSString stringWithFormat:@"%d:%02d",
        (int)seconds / 60, (int)seconds % 60];
}

// Guitar voicings: every chord gets the same candidate set — an open
// shape where one exists, an E/Em-shape barre (root on the low E
// string) and an A/Am-shape barre (root on the A string) — instead of
// the old rule that only plain minor triads could use the A string
// and everything else (m7 included) was forced onto the low E string,
// which produced jumps like Gmaj7 fret 3 -> Dm7 fret 10 -> Am7 fret 5
// when Dm7 sits at fret 5 in Am shape, right where Am7 already is.
// A barre at fret 0 is the open shape itself, so it is written as its
// fingering digits rather than jumping to fret 12.
- (NSDictionary<NSString *, NSString *> *)guitarOpenShapes {
    static NSDictionary<NSString *, NSString *> *shapes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shapes = @{
            @"C": @"x32010", @"D": @"xx0232", @"E": @"022100", @"G": @"320003",
            @"A": @"x02220", @"Am": @"x02210", @"Em": @"022000", @"Dm": @"xx0231",
            @"Cadd9": @"x32033", @"G7": @"320001", @"D7": @"xx0212", @"A7": @"x02020",
            @"E7": @"020100", @"B7": @"x21202", @"C7": @"x32310",
            @"Bm": @"x24432", @"F": @"133211",
            @"Am7": @"x02010", @"Em7": @"020000", @"Dm7": @"xx0211",
            @"Cmaj7": @"x32000", @"Gmaj7": @"320002", @"Amaj7": @"x02120",
            @"Dmaj7": @"xx0222", @"Emaj7": @"021100", @"Fmaj7": @"xx3210",
            @"Dsus4": @"xx0233", @"Asus4": @"x02230", @"Esus4": @"022200",
        };
    });
    return shapes;
}

- (void)addGuitarCandidateLabel:(NSString *)label
                          frets:(NSArray<NSNumber *> *)frets
                             to:(NSMutableArray<NSDictionary *> *)candidates
                           seen:(NSMutableSet<NSString *> *)seen {
    NSMutableString *key = [NSMutableString string];
    NSInteger position = 0;
    BOOL open = NO;
    for (NSNumber *fret in frets) {
        [key appendFormat:@"%ld,", (long)[fret integerValue]];
        if ([fret integerValue] == 0) open = YES;
        if ([fret integerValue] > 0 &&
            (position == 0 || [fret integerValue] < position)) {
            position = [fret integerValue];
        }
    }
    if ([seen containsObject:key]) return;
    [seen addObject:key];
    [candidates addObject:@{
        @"label": label,
        @"frets": frets,
        @"position": @(position),
        @"open": @(open),
    }];
}

// root is the displayed root (transpose already applied), quality is
// the shaped quality. Every candidate's pitch classes match the
// quality tones; open shapes may omit the fifth.
- (NSArray<NSDictionary *> *)guitarVoicingCandidatesForRoot:(NSInteger)root
                                                    quality:(NSInteger)quality
                                                       name:(NSString *)name {
    // Fret offsets from the barre fret, low E to high E; -1 = muted.
    static const int kEShapeOffsets[8][6] = {
        {0, 2, 2, 1, 0, 0},   // maj
        {0, 2, 2, 0, 0, 0},   // min
        {0, 2, 0, 1, 0, 0},   // dom7
        {0, 2, 1, 1, 0, 0},   // maj7
        {0, 2, 0, 0, 0, 0},   // min7
        {0, 1, 2, 0, -1, -1}, // dim
        {0, -1, 2, 1, 1, 0},  // aug
        {0, 2, 2, 2, 0, 0},   // sus4
    };
    static const int kAShapeOffsets[8][6] = {
        {-1, 0, 2, 2, 2, 0},  // maj
        {-1, 0, 2, 2, 1, 0},  // min
        {-1, 0, 2, 0, 2, 0},  // dom7
        {-1, 0, 2, 1, 2, 0},  // maj7
        {-1, 0, 2, 0, 1, 0},  // min7
        {-1, 0, 1, 2, 1, -1}, // dim
        {-1, -1, -1, -1, -1, -1}, // aug: no A shape, E shape only
        {-1, 0, 2, 2, 3, 0},  // sus4
    };
    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *openShape = [self guitarOpenShapes][name];
    if (openShape) {
        NSMutableArray<NSNumber *> *frets = [NSMutableArray array];
        for (NSUInteger i = 0; i < openShape.length; i++) {
            unichar c = [openShape characterAtIndex:i];
            [frets addObject:(c == 'x' ? @(-1) : @(c - '0'))];
        }
        [self addGuitarCandidateLabel:openShape frets:frets
                                   to:candidates seen:seen];
    }
    BOOL minorFamily = (quality == 1 || quality == 4);
    for (int family = 0; family < 2; family++) {
        if (family == 1 && quality == 6) continue; // aug stays E shape
        NSInteger fret = family == 0 ? (root - 4 + 12) % 12
                                     : (root - 9 + 12) % 12;
        NSMutableArray<NSNumber *> *frets = [NSMutableArray array];
        for (int string = 0; string < 6; string++) {
            int offset = family == 0 ? kEShapeOffsets[quality][string]
                                     : kAShapeOffsets[quality][string];
            [frets addObject:(offset < 0 ? @(-1) : @(fret + offset))];
        }
        NSString *label;
        if (fret == 0) {
            NSMutableString *digits = [NSMutableString string];
            for (NSNumber *f in frets) {
                if ([f integerValue] < 0) [digits appendString:@"x"];
                else [digits appendFormat:@"%ld", (long)[f integerValue]];
            }
            label = digits;
        } else {
            NSString *shapeName = family == 0
                ? (minorFamily ? @"Em-shape" : @"E-shape")
                : (minorFamily ? @"Am-shape" : @"A-shape");
            label = [NSString stringWithFormat:@"%@ barre, fret %ld",
                        shapeName, (long)fret];
        }
        [self addGuitarCandidateLabel:label frets:frets
                                   to:candidates seen:seen];
    }
    return candidates;
}

// Standing cost of one voicing before hand movement between chords.
// Easy prefers open shapes; Original and Skilled & creative prefer
// barre continuity (the way the recording was most likely played),
// with a slight pull toward lower positions either way.
- (double)guitarVoicingCost:(NSDictionary *)candidate {
    if ([candidate[@"open"] boolValue]) {
        NSInteger variation = [self variation];
        return variation == 0 ? 0.0 : (variation == 1 ? 2.5 : 3.5);
    }
    double cost = [candidate[@"position"] doubleValue] * 0.15;
    if ([self variation] == 0) cost += 1.5;
    return cost;
}

// One voicing per unique chord, chosen together so the hand moves as
// little as possible across the song's actual chord changes instead
// of each chord being fingered in isolation. Transition weights grow
// with how often a change occurs but cap out, so a chorus repeating
// more times does not flip the whole set to open shapes. Coordinate
// descent from structured and deterministic random starts keeps the
// result out of local optima (a lone high barre dragging its
// neighbours up the neck with it).
- (NSDictionary<NSString *, NSString *> *)guitarVoicingsForGuide {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *indexByName =
        [NSMutableDictionary dictionary];
    NSMutableArray<NSArray<NSDictionary *> *> *candidatesByChord =
        [NSMutableArray array];
    for (NSDictionary *seg in self.segments) {
        NSInteger root = [seg[@"root"] integerValue];
        NSInteger quality = [seg[@"quality"] integerValue];
        NSString *name = [self chordNameRoot:root quality:quality];
        if (indexByName[name]) continue;
        indexByName[name] = @(names.count);
        [names addObject:name];
        NSInteger r = ((root + self.transpose) % 12 + 12) % 12;
        [candidatesByChord addObject:
            [self guitarVoicingCandidatesForRoot:r
                                         quality:[self shapedQuality:quality]
                                            name:name]];
    }
    NSUInteger count = names.count;
    if (!count) return @{};
    NSMutableArray<NSMutableDictionary<NSNumber *, NSNumber *> *> *counts =
        [NSMutableArray array];
    for (NSUInteger i = 0; i < count; i++) {
        [counts addObject:[NSMutableDictionary dictionary]];
    }
    NSString *previous = nil;
    for (NSDictionary *seg in self.segments) {
        NSString *name = [self chordNameRoot:[seg[@"root"] integerValue]
                                     quality:[seg[@"quality"] integerValue]];
        if (previous && ![name isEqualToString:previous]) {
            NSNumber *from = indexByName[previous];
            NSNumber *to = indexByName[name];
            counts[[from unsignedIntegerValue]][to] =
                @([counts[[from unsignedIntegerValue]][to] integerValue] + 1);
            counts[[to unsignedIntegerValue]][from] =
                @([counts[[to unsignedIntegerValue]][from] integerValue] + 1);
        }
        previous = name;
    }
    NSMutableArray<NSArray<NSDictionary *> *> *neighbours =
        [NSMutableArray array];
    NSMutableArray<NSArray<NSNumber *> *> *positions = [NSMutableArray array];
    NSMutableArray<NSArray<NSNumber *> *> *costs = [NSMutableArray array];
    for (NSUInteger i = 0; i < count; i++) {
        NSMutableArray<NSDictionary *> *list = [NSMutableArray array];
        for (NSNumber *other in counts[i]) {
            double weight = MIN(1.0,
                0.5 * sqrt([counts[i][other] doubleValue]));
            [list addObject:@{@"index": other, @"weight": @(weight)}];
        }
        [neighbours addObject:list];
        NSMutableArray<NSNumber *> *pos = [NSMutableArray array];
        NSMutableArray<NSNumber *> *cost = [NSMutableArray array];
        for (NSDictionary *candidate in candidatesByChord[i]) {
            [pos addObject:candidate[@"position"]];
            [cost addObject:@([self guitarVoicingCost:candidate])];
        }
        [positions addObject:pos];
        [costs addObject:cost];
    }
    NSArray<NSNumber *> *bestChoice = nil;
    double bestTotal = 1e100;
    unsigned int rng = 42;
    for (int restart = 0; restart < 67; restart++) {
        NSMutableArray<NSNumber *> *choice = [NSMutableArray array];
        for (NSUInteger i = 0; i < count; i++) {
            NSUInteger pick = 0;
            if (restart < 3) {
                double bestValue = 1e100;
                for (NSUInteger c = 0; c < candidatesByChord[i].count; c++) {
                    double value;
                    if (restart == 0) {
                        value = [costs[i][c] doubleValue];
                    } else if (restart == 1) {
                        value = [positions[i][c] doubleValue];
                    } else {
                        NSDictionary *candidate = candidatesByChord[i][c];
                        value = ([candidate[@"open"] boolValue] ? 0.0 : 100.0) +
                            [positions[i][c] doubleValue];
                    }
                    if (value < bestValue) { bestValue = value; pick = c; }
                }
            } else {
                rng = rng * 1664525u + 1013904223u;
                pick = (rng >> 16) % candidatesByChord[i].count;
            }
            [choice addObject:@(pick)];
        }
        for (int pass = 0; pass < 16; pass++) {
            BOOL changed = NO;
            for (NSUInteger i = 0; i < count; i++) {
                NSUInteger best = [choice[i] unsignedIntegerValue];
                double bestValue = 1e100;
                for (NSUInteger c = 0; c < candidatesByChord[i].count; c++) {
                    double value = [costs[i][c] doubleValue];
                    for (NSDictionary *neighbour in neighbours[i]) {
                        NSUInteger other =
                            [neighbour[@"index"] unsignedIntegerValue];
                        NSUInteger otherPick =
                            [choice[other] unsignedIntegerValue];
                        value += [neighbour[@"weight"] doubleValue] *
                            fabs([positions[i][c] doubleValue] -
                                 [positions[other][otherPick] doubleValue]);
                    }
                    if (value < bestValue) { bestValue = value; best = c; }
                }
                if (best != [choice[i] unsignedIntegerValue]) {
                    choice[i] = @(best);
                    changed = YES;
                }
            }
            if (!changed) break;
        }
        double total = 0;
        for (NSUInteger i = 0; i < count; i++) {
            NSUInteger pick = [choice[i] unsignedIntegerValue];
            total += [costs[i][pick] doubleValue];
            for (NSDictionary *neighbour in neighbours[i]) {
                NSUInteger other = [neighbour[@"index"] unsignedIntegerValue];
                if (other <= i) continue;
                NSUInteger otherPick = [choice[other] unsignedIntegerValue];
                total += [neighbour[@"weight"] doubleValue] *
                    fabs([positions[i][pick] doubleValue] -
                         [positions[other][otherPick] doubleValue]);
            }
        }
        if (total < bestTotal - 1e-9) {
            bestTotal = total;
            bestChoice = [choice copy];
        }
    }
    NSMutableDictionary<NSString *, NSString *> *voicings =
        [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < count; i++) {
        NSUInteger pick = [bestChoice[i] unsignedIntegerValue];
        NSDictionary *candidate = candidatesByChord[i][pick];
        voicings[names[i]] = [NSString stringWithFormat:@"%@  %@",
                                 names[i], candidate[@"label"]];
    }
    return voicings;
}

- (NSString *)fingeringForRoot:(NSInteger)root quality:(NSInteger)quality {
    NSInteger r = ((root + self.transpose) % 12 + 12) % 12;
    NSInteger q = [self shapedQuality:quality];
    NSString *name = [self chordNameRoot:root quality:quality];
    NSMutableArray *tones = [NSMutableArray array];
    for (int t = 0; t < 4; t++) {
        int tone = kEZQualityTones[q][t];
        if (tone >= 0) [tones addObject:EZNoteNames()[(r + tone) % 12]];
    }
    NSString *toneList = [tones componentsJoinedByString:@"-"];
    switch (self.instrument) {
        case 0: { // guitar: cheapest single voicing; the guide list
                  // itself picks voicings together by hand movement
                  // (guitarVoicingsForGuide).
            NSArray<NSDictionary *> *candidates =
                [self guitarVoicingCandidatesForRoot:r quality:q name:name];
            NSDictionary *best = nil;
            double bestCost = 1e100;
            for (NSDictionary *candidate in candidates) {
                double cost = [self guitarVoicingCost:candidate];
                if (cost < bestCost) { bestCost = cost; best = candidate; }
            }
            return [NSString stringWithFormat:@"%@  %@", name, best[@"label"]];
        }
        case 1: // piano
            return [NSString stringWithFormat:@"%@  %@ (left hand %@)",
                name, toneList, EZNoteNames()[r]];
        case 2: // bass
            return [NSString stringWithFormat:@"%@  root %@, fifth %@",
                name, EZNoteNames()[r], EZNoteNames()[(r + 7) % 12]];
        case 3: // trumpet (written)
            return [NSString stringWithFormat:@"%@  arpeggio %@", name, toneList];
        case 4: { // ukulele
            static NSDictionary *shapes;
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                shapes = @{
                    @"C": @"0003", @"D": @"2220", @"E": @"1402", @"F": @"2010",
                    @"G": @"0232", @"A": @"2100", @"Am": @"2000", @"Em": @"0432",
                    @"Dm": @"2210", @"G7": @"0212", @"C7": @"0001", @"A7": @"0100",
                };
            });
            NSString *shape = shapes[name];
            return shape ? [NSString stringWithFormat:@"%@  %@", name, shape]
                         : [NSString stringWithFormat:@"%@  tones %@", name, toneList];
        }
        default: // violin
            return [NSString stringWithFormat:@"%@  arpeggio %@, root on a strong beat",
                name, toneList];
    }
}

- (NSString *)guideText {
    if (self.customGuideText != nil) return self.customGuideText;
    if (!self.segments.count) return @"";
    NSString *song = self.songField.text.length ? self.songField.text
        : EZCG(@"EZChordGuide.Untitled", @"Untitled Song");
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"%@\n%@\n\n",
        [NSString stringWithFormat:EZCG(@"EZChordGuide.HowToPlay", @"How to Play %@ on %@"),
            song, [self instrumentName]],
        [@"" stringByPaddingToLength:44 withString:@"=" startingAtIndex:0]];
    [out appendFormat:@"%@: %@   %@ ~%.0f BPM   %@: %@\n",
        EZCG(@"EZChordGuide.Key", @"Key"), self.detectedKey ?: @"?",
        EZCG(@"EZChordGuide.Tempo", @"Tempo"), self.detectedTempo,
        EZCG(@"EZChordGuide.Variation", @"Guide variation"),
        [self variationName]];
    if (self.transpose != 0) {
        [out appendFormat:@"%@: %+ld %@\n",
            EZCG(@"EZChordGuide.Transposed", @"Transposed"),
            (long)self.transpose, EZCG(@"EZChordGuide.Semitones", @"semitones")];
    }
    if (self.instrument == 3) {
        [out appendFormat:@"%@\n", EZCG(@"EZChordGuide.TrumpetNote",
            @"Chords below are written pitch for Bb trumpet (a whole step above concert).")];
    }
    // Unique chords + fingerings
    NSMutableArray *seen = [NSMutableArray array];
    for (NSDictionary *seg in self.segments) {
        NSString *name = [self chordNameRoot:[seg[@"root"] integerValue]
                                     quality:[seg[@"quality"] integerValue]];
        if (![seen containsObject:name]) [seen addObject:name];
    }
    [out appendFormat:@"\n%@ (%lu)\n", EZCG(@"EZChordGuide.ChordsUsed", @"Chords used"),
        (unsigned long)seen.count];
    NSDictionary<NSString *, NSString *> *voicings =
        self.instrument == 0 ? [self guitarVoicingsForGuide] : nil;
    NSMutableSet *done = [NSMutableSet set];
    for (NSDictionary *seg in self.segments) {
        NSString *name = [self chordNameRoot:[seg[@"root"] integerValue]
                                     quality:[seg[@"quality"] integerValue]];
        if ([done containsObject:name]) continue;
        [done addObject:name];
        NSString *fingering = voicings[name];
        [out appendFormat:@"  %@\n", fingering ?:
            [self fingeringForRoot:[seg[@"root"] integerValue]
                           quality:[seg[@"quality"] integerValue]]];
    }
    if (self.instrument == 0 && self.comfort == 0) {
        NSInteger capo = [self suggestedCapo];
        if (capo > 0) {
            [out appendFormat:@"%@: %ld\n",
                EZCG(@"EZChordGuide.CapoTip", @"Easier: capo"), (long)capo];
        }
    }
    [out appendFormat:@"\n%@\n", [self practiceTip]];
    [out appendFormat:@"\n%@\n%@\n",
        EZCG(@"EZChordGuide.PlayAlongSection", @"Play Along"),
        [@"" stringByPaddingToLength:44 withString:@"-" startingAtIndex:0]];

    // A chord-only intro before the first lyric collapses to one
    // line ("Intro — play these chords two times: Gmaj7 – Dm7 –
    // Am7 – Em7") instead of repeating the progression in the
    // timeline with the words apparently starting at zero. The
    // timeline then starts at the vocal entry chord.
    NSUInteger firstSegment = 0;
    // Only label an intro when the first lyric time came from
    // recognized, explicit, or transcribed vocals. An even
    // spread with no anchors starts at the first chord anyway,
    // and anything before an estimated first line is not
    // evidence that vocals start there.
    if (self.lyricLines.count && self.lyricTimingAnchored) {
        double firstLyric =
            [self.lyricLines.firstObject[@"start"] doubleValue];
        NSMutableArray<NSString *> *intro = [NSMutableArray array];
        for (NSDictionary *seg in self.segments) {
            if ([seg[@"end"] doubleValue] > firstLyric + 0.01) break;
            [intro addObject:
                [self chordNameRoot:[seg[@"root"] integerValue]
                            quality:[seg[@"quality"] integerValue]]];
        }
        if (intro.count >= 1 &&
            intro.count < self.segments.count) {
            NSUInteger period = 0;
            for (NSUInteger p = 1; p * 2 <= intro.count; p++) {
                BOOL repeats = YES;
                for (NSUInteger i = p; i < intro.count; i++)
                    if (![intro[i] isEqualToString:intro[i % p]])
                        repeats = NO;
                if (repeats) { period = p; break; }
            }
            if (period >= 2 && intro.count % period == 0) {
                NSArray *cycle = [intro subarrayWithRange:
                    NSMakeRange(0, period)];
                [out appendFormat:@"%@\n",
                    [NSString stringWithFormat:
                        EZCG(@"EZChordGuide.IntroRepeat",
                             @"Intro — play these chords %ld times: %@"),
                        (long)(intro.count / period),
                        [cycle componentsJoinedByString:@" – "]]];
            } else {
                NSMutableArray<NSString *> *listed =
                    [NSMutableArray array];
                if (period == 1) {
                    // A single repeated chord: list every repeat
                    // ("Intro: C – C") so the count survives
                    // instead of collapsing to one chord, and a
                    // one-chord intro lists that chord once.
                    [listed addObjectsFromArray:intro];
                } else {
                    for (NSString *name in intro)
                        if (![name isEqualToString:listed.lastObject])
                            [listed addObject:name];
                }
                [out appendFormat:@"%@\n",
                    [NSString stringWithFormat:
                        EZCG(@"EZChordGuide.IntroChords", @"Intro: %@"),
                        [listed componentsJoinedByString:@" – "]]];
            }
            firstSegment = intro.count;
        }
    }

    // Chord timeline with lyric lines interleaved at their times.
    NSUInteger lyricIndex = 0;
    NSString *previousChord = nil;
    for (NSUInteger segmentIndex = firstSegment;
         segmentIndex < self.segments.count; segmentIndex++) {
        NSDictionary *seg = self.segments[segmentIndex];
        double start = [seg[@"start"] doubleValue];
        while (lyricIndex < self.lyricLines.count &&
               [self.lyricLines[lyricIndex][@"start"] doubleValue] < start - 0.01) {
            [out appendFormat:@"      %@\n", self.lyricLines[lyricIndex][@"text"]];
            lyricIndex++;
        }
        NSString *name = [self chordNameRoot:[seg[@"root"] integerValue]
                                     quality:[seg[@"quality"] integerValue]];
        if (![name isEqualToString:previousChord]) {
            [out appendFormat:@"[%@] %@\n", [self timeString:start], name];
            previousChord = name;
        }
        while (lyricIndex < self.lyricLines.count &&
               [self.lyricLines[lyricIndex][@"start"] doubleValue] <
                   [seg[@"end"] doubleValue]) {
            [out appendFormat:@"      %@\n", self.lyricLines[lyricIndex][@"text"]];
            lyricIndex++;
        }
    }
    while (lyricIndex < self.lyricLines.count) {
        [out appendFormat:@"      %@\n", self.lyricLines[lyricIndex][@"text"]];
        lyricIndex++;
    }
    [out appendFormat:@"\n%@\n", EZCG(@"EZChordGuide.AccuracyNote",
        @"Prototype detection: chords and lyrics can be wrong, especially in dense mixes. Correct by ear.")];
    [out appendFormat:@"%@\n", EZCG(@"EZChordGuide.MIDIExportNote",
        @"Export includes a basic MIDI file with detected notes and drums. It is a prototype transcription — correct it by ear.")];
    return out;
}

- (NSInteger)suggestedCapo {
    // Capo that turns the most unique chords into open shapes.
    NSSet *open = [NSSet setWithObjects:@"C", @"D", @"E", @"G", @"A",
                   @"Am", @"Em", @"Dm", nil];
    NSMutableSet *unique = [NSMutableSet set];
    for (NSDictionary *seg in self.segments) {
        [unique addObject:@([seg[@"root"] integerValue] * 8 +
                             [self shapedQuality:[seg[@"quality"] integerValue]])];
    }
    NSInteger bestCapo = 0, bestCount = -1;
    for (NSInteger capo = 0; capo <= 5; capo++) {
        NSInteger count = 0;
        for (NSNumber *code in unique) {
            NSInteger root = [code integerValue] / 8;
            NSInteger q = [code integerValue] % 8;
            NSInteger r = ((root + self.transpose - capo) % 12 + 12) % 12;
            NSString *name = [NSString stringWithFormat:@"%@%@",
                EZNoteNames()[r], EZQualitySuffixes()[q]];
            if ([open containsObject:name]) count++;
        }
        if (count > bestCount) { bestCount = count; bestCapo = capo; }
    }
    return bestCapo;
}

- (NSString *)practiceTip {
    if (self.skill == 0) {
        return EZCG(@"EZChordGuide.TipBeginner",
            @"Practice: one strum/note per chord change at 50% speed, then add rhythm.");
    }
    if (self.skill == 1) {
        return EZCG(@"EZChordGuide.TipIntermediate",
            @"Practice: loop each change at 75% speed; keep the rhythm hand moving.");
    }
    return EZCG(@"EZChordGuide.TipAdvanced",
        @"Practice: add 9ths/13ths and inversions; anticipate changes by an eighth note.");
}

- (void)updateGuideLockButton {
    BOOL unlocked = self.guideEditing;
    NSString *symbol = unlocked ? @"lock.open" : @"lock.fill";
    NSString *label = unlocked
        ? EZCG(@"EZChordGuide.LockGuide", @"Lock guide and save edits")
        : EZCG(@"EZChordGuide.UnlockGuide", @"Unlock guide for editing");
    [self.guideLockButton setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    self.guideLockButton.accessibilityLabel = label;
    self.guideLockButton.accessibilityHint = label;
    BOOL hasGuide = self.segments.count > 0;
    self.guideLockButton.enabled = hasGuide;
    self.guideLockButton.alpha = hasGuide ? 1.0 : 0.35;
}

- (void)toggleGuideEditing {
    if (!self.segments.count) return;
    if (self.guideEditing) {
        [self.guideView resignFirstResponder];
        self.guideEditing = NO;
        self.guideView.editable = NO;
        [self updateGuideLockButton];
        [self scheduleHistorySave];
        self.statusLabel.text = EZCG(@"EZChordGuide.EditsLockedPending", @"Guide locked.");
        return;
    }
    self.guideEditing = YES;
    self.guideView.editable = YES;
    [self updateGuideLockButton];
    [self.guideView becomeFirstResponder];
    self.statusLabel.text = EZCG(@"EZChordGuide.Editing", @"Editing guide. Tap the lock when finished.");
}

- (void)rebuildGuide {
    NSString *text = [self guideText];
    // Reassigning identical text while editing resets the cursor and
    // discards the undo stack, so leave the text view alone then.
    if (!(self.guideEditing && [self.guideView.text isEqualToString:text])) {
        self.guideView.text = text;
    }
    [self updateGuideLockButton];
}

- (void)settingsChanged {
    if (self.segments.count) [self rebuildGuide];
    [self scheduleHistorySave];
}

#pragma mark - Play along

- (NSString *)formattedPlaybackTime:(double)seconds {
    if (!isfinite(seconds) || seconds < 0) seconds = 0;
    NSInteger whole = (NSInteger)floor(seconds);
    if (whole >= 3600) {
        return [NSString stringWithFormat:@"%ld:%02ld:%02ld",
            (long)(whole / 3600), (long)((whole % 3600) / 60),
            (long)(whole % 60)];
    }
    return [NSString stringWithFormat:@"%ld:%02ld",
        (long)(whole / 60), (long)(whole % 60)];
}

- (double)knownPlaybackDuration {
    // Once the file is open its frame count is exact; asset/history
    // durations are only the pre-play estimate for the scrubber.
    if (self.playFile && self.playFile.processingFormat.sampleRate > 0) {
        return self.playFile.length /
            self.playFile.processingFormat.sampleRate;
    }
    double duration = self.playbackDuration;
    if (!isfinite(duration) || duration < 0) return 0;
    return duration;
}

- (void)loadPlaybackDurationForURL:(NSURL *)url {
    if (!url) return;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    __weak typeof(self) weakSelf = self;
    [asset loadValuesAsynchronouslyForKeys:@[@"duration"]
                         completionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || ![url isEqual:strongSelf.audioURL]) return;
            NSError *error = nil;
            if ([asset statusOfValueForKey:@"duration" error:&error] !=
                    AVKeyValueStatusLoaded) {
                return;
            }
            double seconds = CMTimeGetSeconds(asset.duration);
            if (!isfinite(seconds) || seconds <= 0) return;
            strongSelf.playbackDuration =
                MAX(strongSelf.playbackDuration, seconds);
            [strongSelf updatePlaybackPositionUI];
        });
    }];
}

- (void)updateNowChordForTime:(double)time {
    for (NSDictionary *seg in self.segments) {
        if (time >= [seg[@"start"] doubleValue] &&
            time < [seg[@"end"] doubleValue]) {
            self.nowChordLabel.text =
                [self chordNameRoot:[seg[@"root"] integerValue]
                            quality:[seg[@"quality"] integerValue]];
            return;
        }
    }
    self.nowChordLabel.text = @"";
}

- (void)updatePlaybackPositionUI {
    if (!self.playbackPositionSlider) return;
    double duration = [self knownPlaybackDuration];
    double position = self.scrubbingPlayback
        ? self.playbackPositionSlider.value
        : [self currentPlayTime];
    if (!isfinite(position) || position < 0) position = 0;
    if (duration > 0) position = MIN(position, duration);
    self.playbackCurrentTimeLabel.text =
        [self formattedPlaybackTime:position];
    self.playbackDurationLabel.text =
        [self formattedPlaybackTime:duration];
    self.playbackPositionSlider.maximumValue =
        (float)MAX(duration, 1.0);
    if (!self.scrubbingPlayback) {
        self.playbackPositionSlider.value = (float)position;
    }
    self.playbackRulerView.progress =
        duration > 0 ? position / duration : 0;
    BOOL enabled = self.audioURL && duration > 0 &&
        ![self guideRecordingActive];
    self.playbackPositionSlider.enabled = enabled;
    self.playbackPositionSlider.alpha = enabled ? 1.0 : 0.45;
    self.playbackRulerView.alpha = enabled ? 1.0 : 0.45;
    self.playbackPositionSlider.accessibilityValue =
        [NSString stringWithFormat:@"%@ / %@",
            self.playbackCurrentTimeLabel.text,
            self.playbackDurationLabel.text];
}

- (void)playbackScrubChanged {
    if (!self.audioURL || [self guideRecordingActive]) return;
    self.scrubbingPlayback = YES;
    double target = self.playbackPositionSlider.value;
    // Preview the timestamp and chord under the thumb while dragging;
    // the audio itself seeks once, on release, instead of rescheduling
    // the player node for every movement.
    [self updatePlaybackPositionUI];
    [self updateNowChordForTime:target];
    // VoiceOver/switch adjustments change the value without a touch
    // to end, so commit those immediately instead of stranding the
    // scrubber in its preview state.
    if (!self.playbackPositionSlider.isTracking) {
        [self playbackScrubEnded];
    }
}

- (void)playbackScrubCancelled {
    self.scrubbingPlayback = NO;
    [self updatePlaybackPositionUI];
    [self updateNowChordForTime:[self currentPlayTime]];
}

- (void)playbackScrubEnded {
    if (!self.scrubbingPlayback) return;
    self.scrubbingPlayback = NO;
    if (!self.audioURL || [self guideRecordingActive]) {
        [self updatePlaybackPositionUI];
        return;
    }
    double duration = [self knownPlaybackDuration];
    double target = self.playbackPositionSlider.value;
    if (!isfinite(target) || target < 0) target = 0;
    if (duration > 0) {
        // Seeking to the very end plays the last moment instead of
        // wrapping back to the start.
        target = MIN(target, MAX(0, duration - 0.05));
    }
    if (self.playing) {
        if ([self prepareEngine]) {
            [self scheduleFromOffset:target];
        } else {
            // prepareEngine failed before scheduling: park paused at
            // the target instead of leaving playing=YES with the old
            // start time, which made the clock jump past the target
            // while the button still said Pause.
            self.playing = NO;
            self.playbackScheduled = NO;
            self.playOffset = target;
            [self updatePlayButtonTitle];
            [self updatePlaybackPositionUI];
            [self updateNowChordForTime:target];
        }
        return;
    }
    // Paused or not started yet: park at the new position. A paused
    // scheduled segment still holds the old position, so drop it;
    // the next Play tap schedules from here.
    self.playbackGeneration++;
    [self.playerNode stop];
    self.playbackScheduled = NO;
    self.playOffset = target;
    [self updatePlaybackPositionUI];
    [self updateNowChordForTime:target];
}

- (void)speedChanged {
    self.speedLabel.text = [NSString stringWithFormat:@"%@  %.0f%%",
        EZCG(@"EZChordGuide.Speed", @"Speed"), self.speedSlider.value * 100];
    if (self.playing) {
        // Rebase at the old rate so the chord clock does not jump when
        // the slider moves mid-song.
        self.playOffset = [self currentPlayTime];
        self.playStartedAt = [NSDate date].timeIntervalSince1970;
    }
    self.playbackRate = self.speedSlider.value;
    if (self.timePitch) self.timePitch.rate = self.speedSlider.value;
    [self scheduleHistorySave];
}

- (void)keyChanged {
    NSInteger semis = [self transpose];
    self.keyLabel.text = semis == 0
        ? EZCG(@"EZChordGuide.KeyOriginal", @"Key: original")
        : [NSString stringWithFormat:@"%@: %+ld %@",
            EZCG(@"EZChordGuide.Key", @"Key"), (long)semis,
            EZCG(@"EZChordGuide.Semitones", @"semitones")];
    if (self.timePitch) self.timePitch.pitch = semis * 100;
    if (self.segments.count) [self rebuildGuide];
    [self scheduleHistorySave];
}

- (void)showPlaybackFailed {
    self.statusLabel.text = EZCG(@"EZChordGuide.PlaybackFailed",
        @"Could not play that audio. Try picking the file again.");
}

- (void)updatePlayButtonTitle {
    [self.playButton setTitle:self.playing
        ? EZCG(@"EZChordGuide.Pause", @"Pause")
        : EZCG(@"EZChordGuide.PlayAlong", @"Play Along")
                     forState:UIControlStateNormal];
}

- (void)startTickTimer {
    if (!self.tickTimer) {
        self.tickTimer = [[NSTimer alloc]
            initWithFireDate:[NSDate date] interval:0.1 target:self
                    selector:@selector(tick) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:self.tickTimer
                                  forMode:NSRunLoopCommonModes];
    }
}

// Full teardown: the graph is built for one file's format, so a new
// file (or a failed start) must not reuse it.
- (void)stopPlayback {
    self.playbackGeneration++;
    [self.playerNode stop];
    [self.engine stop];
    self.engine = nil;
    self.playerNode = nil;
    self.timePitch = nil;
    self.playFile = nil;
    self.playing = NO;
    self.playbackScheduled = NO;
    self.playOffset = 0;
    [self.tickTimer invalidate];
    self.tickTimer = nil;
    [self updatePlayButtonTitle];
    [self updatePlaybackPositionUI];
}

- (BOOL)prepareEngine {
    if (!self.audioURL) return NO;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *error = nil;
    if (![session setCategory:AVAudioSessionCategoryPlayback
                         mode:AVAudioSessionModeDefault options:0 error:&error] ||
        ![session setActive:YES error:&error]) {
        [self showPlaybackFailed];
        return NO;
    }
    if (self.engine && self.playFile &&
        [self.playFile.url isEqual:self.audioURL]) {
        // Same file: reuse the graph, but an interruption or route
        // change may have stopped the engine underneath us.
        if (!self.engine.isRunning &&
            ![self.engine startAndReturnError:&error]) {
            double offset = self.playOffset;
            [self stopPlayback];
            self.playOffset = offset;
            [self updatePlaybackPositionUI];
            [self showPlaybackFailed];
            return NO;
        }
        [self updatePlaybackPositionUI];
        return YES;
    }
    // Rebuilding the graph tears playback down; keep a position the
    // user scrubbed to before ever pressing Play.
    double requestedOffset = self.playOffset;
    [self stopPlayback];
    self.playFile = [[AVAudioFile alloc] initForReading:self.audioURL error:&error];
    if (!self.playFile || self.playFile.length == 0) {
        self.playFile = nil;
        self.playOffset = requestedOffset;
        [self updatePlaybackPositionUI];
        [self showPlaybackFailed];
        return NO;
    }
    if (self.playFile.processingFormat.sampleRate > 0) {
        self.playbackDuration = self.playFile.length /
            self.playFile.processingFormat.sampleRate;
        if (requestedOffset >= self.playbackDuration) {
            requestedOffset = MAX(0, self.playbackDuration - 0.05);
        }
    }
    self.playOffset = requestedOffset;
    self.engine = [[AVAudioEngine alloc] init];
    self.playerNode = [[AVAudioPlayerNode alloc] init];
    self.timePitch = [[AVAudioUnitTimePitch alloc] init];
    self.playbackRate = self.speedSlider.value;
    self.timePitch.rate = self.playbackRate;
    self.timePitch.pitch = [self transpose] * 100;
    [self.engine attachNode:self.playerNode];
    [self.engine attachNode:self.timePitch];
    // Both legs must carry the file's sample rate explicitly.
    // Connecting timePitch -> mixer with format:nil leaves the
    // unit's output bus at whatever rate it was created with (the
    // session/hardware rate, e.g. 44.1 kHz), so a 48 kHz song is
    // rendered as if its samples were 44.1 kHz: slower and about
    // 1.5 semitones low at Key: original, masked by transposing
    // +1. The mirror case (44.1 kHz file, 48 kHz route) plays
    // sharp and fast. With the file rate on both legs, the mixer
    // does the sample-rate conversion to the hardware. Stereo (or
    // the file's own channel count when higher) so a mono
    // recording does not force a mono mixer input; the player
    // node adds channels when scheduling file segments.
    AVAudioFormat *fileFormat = self.playFile.processingFormat;
    AVAudioFormat *graphFormat = [[AVAudioFormat alloc]
        initStandardFormatWithSampleRate:fileFormat.sampleRate
                                channels:(AVAudioChannelCount)MAX(2u,
                                    fileFormat.channelCount)];
    if (!graphFormat) graphFormat = fileFormat;
    [self.engine connect:self.playerNode to:self.timePitch
                   format:graphFormat];
    [self.engine connect:self.timePitch to:self.engine.mainMixerNode
                   format:graphFormat];
    if (![self.engine startAndReturnError:&error]) {
        [self stopPlayback];
        self.playOffset = requestedOffset;
        [self updatePlaybackPositionUI];
        [self showPlaybackFailed];
        return NO;
    }
    [self updatePlaybackPositionUI];
    return YES;
}

// An interruption (call, Siri) or a route change stops the engine
// underneath the UI; sync the button/offset instead of leaving
// "Pause" up over silence.
- (void)audioSessionInterrupted:(NSNotification *)note {
    NSNumber *type = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (type.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded) {
        self.playbackInterrupted = NO;
        return;
    }
    if (type.unsignedIntegerValue != AVAudioSessionInterruptionTypeBegan) return;
    // Set before the playing check: a configuration change may have
    // already flipped playing to NO with a recovery queued, and that
    // recovery must not restart playback (or surface a failure)
    // during the call.
    self.playbackInterrupted = YES;
    if (self.recorder.isRecording) {
        // Pause the take and say so; Resume continues the same file
        // from the same elapsed time instead of silently losing the
        // interruption gap or claiming to still be recording.
        [self pauseResumeGuideRecording];
    }
    if (self.tunerEngine) {
        // The engine stops itself; leaving the UI claiming to listen
        // over a dead engine strands the user until they re-tap.
        [self stopTuner];
        self.tunerDirectionLabel.text =
            EZCG(@"EZChordGuide.TunerListening", @"Play your string…");
        self.tunerDirectionLabel.textColor = [EZTheme primaryTextColor];
    }
    if (!self.playing) return;
    self.playOffset = [self currentPlayTime];
    self.playing = NO;
    // The scheduled segment does not survive an interruption; the
    // next Play tap must reschedule, not resume silence.
    self.playbackScheduled = NO;
    [self updatePlayButtonTitle];
    [self updatePlaybackPositionUI];
}

- (void)engineConfigurationChanged:(NSNotification *)note {
    if (note.object == self.tunerEngine) {
        [self stopTuner];
        if (self.selectedTab == 1 && self.view.window) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.selectedTab == 1) {
                    [self beginTunerEngine];
                }
            });
        }
        return;
    }
    if (note.object != self.engine) return;
    BOOL wasPlaying = self.playing;
    if (wasPlaying) self.playOffset = [self currentPlayTime];
    self.playing = NO;
    // Scheduled buffers do not survive a configuration change.
    self.playbackScheduled = NO;
    [self updatePlayButtonTitle];
    [self updatePlaybackPositionUI];
    if (!wasPlaying || !self.audioURL) return;
    // Only the fresh-tap case below may auto-resume. The same
    // notification fires when headphones are unplugged or a
    // Bluetooth route drops mid-song, and resuming then blasts the
    // song from the speaker; it also accompanies interruptions.
    // Those stay paused, as before, for the user to resume.
    if (self.playbackInterrupted ||
        [NSDate date].timeIntervalSince1970 - self.lastPlayTapAt > 3.0) {
        return;
    }
    // The first Play Along on a freshly picked/recorded song is
    // exactly when this fires: prepareEngine switches the session
    // to Playback (from PlayAndRecord after recording, or from
    // whatever the app last used), the route/hardware format
    // changes under the just-started engine, and the engine stops
    // itself — so the first tap played silence and only a second
    // pick/tap, after the route had settled, ever made sound.
    // Recover in place instead of stranding the user: restart the
    // engine and reschedule from the saved offset. The generation
    // check keeps this from resurrecting playback the user has
    // already replaced (new pick, close) or restarted by hand.
    double offset = self.playOffset;
    NSUInteger generation = self.playbackGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf.playbackGeneration ||
            strongSelf.playing || !strongSelf.engine ||
            !strongSelf.audioURL || strongSelf.playbackInterrupted ||
            strongSelf.selectedTab != 0 || !strongSelf.view.window ||
            [UIApplication sharedApplication].applicationState !=
                UIApplicationStateActive) {
            // Tab switched, backgrounded, or interrupted in the gap:
            // stay paused instead of playing behind another tab or
            // on the lock screen.
            return;
        }
        if ([strongSelf prepareEngine]) {
            [strongSelf scheduleFromOffset:offset];
        }
    });
}

- (void)togglePlay {
    if ([self guideRecordingActive]) return;
    if (self.playing) {
        [self.playerNode pause];
        self.playOffset = [self currentPlayTime];
        self.playing = NO;
        [self updatePlayButtonTitle];
        [self updatePlaybackPositionUI];
        return;
    }
    if (!self.audioURL) {
        self.statusLabel.text = EZCG(@"EZChordGuide.PickFirst", @"Pick or record audio first.");
        return;
    }
    self.lastPlayTapAt = [NSDate date].timeIntervalSince1970;
    self.playbackInterrupted = NO;
    if (![self prepareEngine]) return;
    if (self.playbackScheduled) {
        // Paused mid-song with the segment still scheduled: resume it
        // instead of stopping and rescheduling from the pause point.
        self.playStartedAt = [NSDate date].timeIntervalSince1970;
        [self.playerNode play];
        self.playing = YES;
        [self updatePlayButtonTitle];
        [self startTickTimer];
        [self tick];
        return;
    }
    [self scheduleFromOffset:self.playOffset];
}

- (void)scheduleFromOffset:(double)offset {
    if (!self.playFile || self.playFile.length == 0 ||
        !self.playerNode || !self.engine) {
        [self showPlaybackFailed];
        return;
    }
    double sampleRate = self.playFile.processingFormat.sampleRate;
    double fileDuration = sampleRate > 0 ? self.playFile.length / sampleRate : 0;
    self.playbackDuration = fileDuration;
    if (!isfinite(offset) || offset < 0 || offset >= fileDuration) {
        offset = 0;
    }
    AVAudioFramePosition startFrame = (AVAudioFramePosition)(offset * sampleRate);
    AVAudioFrameCount count =
        (AVAudioFrameCount)MAX(0, self.playFile.length - startFrame);
    if (count == 0) {
        [self showPlaybackFailed];
        return;
    }
    // Stopping the node fires the previous segment's completion; the
    // generation check keeps that stale callback from flipping the
    // state of the segment scheduled here.
    NSUInteger generation = ++self.playbackGeneration;
    [self.playerNode stop];
    __weak typeof(self) weakSelf = self;
    [self.playerNode scheduleSegment:self.playFile startingFrame:startFrame
                          frameCount:count atTime:nil
                   completionCallbackType:AVAudioPlayerNodeCompletionDataPlayedBack
                   completionHandler:^(AVAudioPlayerNodeCompletionCallbackType type) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != weakSelf.playbackGeneration) return;
            if (type == AVAudioPlayerNodeCompletionDataPlayedBack) {
                weakSelf.playing = NO;
                weakSelf.playbackScheduled = NO;
                // Leave the timer at the end; Play from there wraps
                // to the start in scheduleFromOffset:.
                weakSelf.playOffset = [weakSelf knownPlaybackDuration];
                weakSelf.nowChordLabel.text = @"";
                [weakSelf updatePlayButtonTitle];
                [weakSelf updatePlaybackPositionUI];
            }
        });
    }];
    self.playOffset = offset;
    self.playbackRate = self.speedSlider.value;
    self.timePitch.rate = self.playbackRate;
    // A configuration change can stop the engine between
    // prepareEngine and here (the fresh-pick first tap); scheduling
    // on a stopped engine is fine, so start it now instead of
    // failing a tap the user already made.
    if (!self.engine.isRunning) {
        NSError *error = nil;
        if (![self.engine startAndReturnError:&error]) {
            self.playing = NO;
            self.playbackScheduled = NO;
            [self updatePlayButtonTitle];
            [self updatePlaybackPositionUI];
            [self showPlaybackFailed];
            return;
        }
    }
    self.playStartedAt = [NSDate date].timeIntervalSince1970;
    [self.playerNode play];
    self.playing = YES;
    self.playbackScheduled = YES;
    [self updatePlayButtonTitle];
    [self startTickTimer];
    [self tick];
}

- (double)currentPlayTime {
    double position = self.playOffset;
    if (self.playing) {
        double rate = self.playbackRate > 0
            ? self.playbackRate : self.speedSlider.value;
        double elapsed =
            ([NSDate date].timeIntervalSince1970 - self.playStartedAt) * rate;
        position += elapsed;
    }
    if (!isfinite(position) || position < 0) return 0;
    double duration = [self knownPlaybackDuration];
    if (duration > 0) position = MIN(position, duration);
    return position;
}

- (void)restartPlay {
    if (!self.audioURL) {
        self.statusLabel.text = EZCG(@"EZChordGuide.PickFirst", @"Pick or record audio first.");
        return;
    }
    self.lastPlayTapAt = [NSDate date].timeIntervalSince1970;
    self.playbackInterrupted = NO;
    if ([self prepareEngine]) [self scheduleFromOffset:0];
}

- (void)tick {
    if (!self.playing) return;
    double t = [self currentPlayTime];
    if (!self.scrubbingPlayback) {
        [self updatePlaybackPositionUI];
        [self updateNowChordForTime:t];
    }
}

#pragma mark - Menu, Guitar Tuner, Chord Workshop

static NSArray<NSString *> *EZTunerStringNames(void) {
    return @[@"E2", @"A2", @"D3", @"G3", @"B3", @"E4"];
}
static const double kEZTunerFrequencies[6] = {82.41, 110.00, 146.83, 196.00, 246.94, 329.63};
static const int kEZOpenStringMIDI[6] = {40, 45, 50, 55, 59, 64};

- (UILabel *)labelInStack:(UIStackView *)stack text:(NSString *)text
                     size:(CGFloat)size color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:size];
    label.textColor = color;
    label.numberOfLines = 0;
    [stack addArrangedSubview:label];
    return label;
}

- (UIStackView *)sectionStack {
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    return stack;
}

- (void)buildTunerAndWorkshop {
    self.guideSubviews = [self.stack.arrangedSubviews copy];
    self.historyEntries = @[];
    // Four full tab names do not fit one segmented row in every
    // locale without truncating, so the tabs are a two-by-two grid
    // whose labels can wrap to a second line at full size.
    NSArray<NSString *> *tabTitles = @[
        EZCG(@"EZChordGuide.MenuGuide", @"Guide"),
        EZCG(@"EZChordGuide.MenuTuner", @"Guitar Tuner"),
        EZCG(@"EZChordGuide.MenuWorkshop", @"Chord Workshop"),
        EZCG(@"EZChordGuide.MenuHistory", @"History")];
    NSMutableArray<UIButton *> *menuButtons = [NSMutableArray array];
    UIStackView *menuStack = [self sectionStack];
    menuStack.spacing = 10;
    for (NSInteger row = 0; row < 2; row++) {
        UIStackView *rowStack = [self rowStack];
        for (NSInteger col = 0; col < 2; col++) {
            NSInteger index = row * 2 + col;
            UIButton *button = [self button:tabTitles[index]
                                     action:@selector(menuButtonTapped:)];
            button.tag = index;
            button.titleLabel.numberOfLines = 2;
            button.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
            button.titleLabel.font = [UIFont boldSystemFontOfSize:15];
            [rowStack addArrangedSubview:button];
            [menuButtons addObject:button];
        }
        [menuStack addArrangedSubview:rowStack];
    }
    self.menuButtons = menuButtons;
    self.selectedTab = 0;
    [self updateMenuButtons];
    [self.stack insertArrangedSubview:menuStack atIndex:0];

    // --- Guitar Tuner ---
    self.tunerStack = [self sectionStack];
    [self labelInStack:self.tunerStack
                  text:EZCG(@"EZChordGuide.TunerIntro",
                      @"Tap a string to hear it, then play yours. Tune up or down until it locks in.")
                  size:15 color:[EZTheme secondaryTextColor]];
    NSMutableArray<UIButton *> *buttons = [NSMutableArray array];
    for (NSInteger row = 0; row < 2; row++) {
        UIStackView *rowStack = [self rowStack];
        for (NSInteger col = 0; col < 3; col++) {
            NSInteger index = row * 3 + col;
            UIButton *button = [self button:EZTunerStringNames()[index]
                                     action:@selector(tunerStringTapped:)];
            button.tag = index;
            [button.heightAnchor constraintEqualToConstant:64].active = YES;
            [rowStack addArrangedSubview:button];
            [buttons addObject:button];
        }
        [self.tunerStack addArrangedSubview:rowStack];
    }
    self.stringButtons = buttons;
    self.tunerNoteLabel = [self labelInStack:self.tunerStack text:@""
                                        size:44 color:[EZTheme goldColor]];
    self.tunerNoteLabel.font = [UIFont boldSystemFontOfSize:44];
    self.tunerNoteLabel.textAlignment = NSTextAlignmentCenter;
    self.tunerDirectionLabel = [self labelInStack:self.tunerStack text:@""
                                             size:22 color:[EZTheme primaryTextColor]];
    self.tunerDirectionLabel.font = [UIFont boldSystemFontOfSize:22];
    self.tunerDirectionLabel.textAlignment = NSTextAlignmentCenter;
    self.tunerNeedle = [[UISlider alloc] init];
    self.tunerNeedle.minimumValue = -50;
    self.tunerNeedle.maximumValue = 50;
    self.tunerNeedle.value = 0;
    self.tunerNeedle.userInteractionEnabled = NO;
    self.tunerNeedle.minimumTrackTintColor = [EZTheme goldColor];
    self.tunerNeedle.maximumTrackTintColor = [EZTheme cardColor];
    [self.tunerNeedle setThumbImage:[EZTheme sliderThumbImage]
                           forState:UIControlStateNormal];
    [self.tunerStack addArrangedSubview:self.tunerNeedle];
    self.tunerCentsLabel = [self labelInStack:self.tunerStack text:@""
                                         size:15 color:[EZTheme secondaryTextColor]];
    self.tunerCentsLabel.textAlignment = NSTextAlignmentCenter;
    [self.tunerStack addArrangedSubview:
        [self button:EZCG(@"EZChordGuide.ReferenceTone", @"Play Reference")
              action:@selector(playReferenceTone)]];
    // E2 is the default string; show it selected so Play Reference
    // before any tap is not a mystery tone.
    UIButton *firstString = buttons.firstObject;
    firstString.backgroundColor = [EZTheme goldColor];
    [firstString setTitleColor:[EZTheme userBubbleTextColor]
                      forState:UIControlStateNormal];
    self.tunerNoteLabel.text = [NSString stringWithFormat:@"%@ · %.1f Hz",
        EZTunerStringNames()[0], kEZTunerFrequencies[0]];
    self.tunerStack.hidden = YES;
    [self.stack addArrangedSubview:self.tunerStack];

    // --- Chord Workshop ---
    self.workshopStack = [self sectionStack];
    [self labelInStack:self.workshopStack
                  text:EZCG(@"EZChordGuide.WorkshopIntro",
                      @"Pick a chord, see the guitar fingering, then strum it or hear it note by note.")
                  size:15 color:[EZTheme secondaryTextColor]];
    self.workshopPicker = [[UIPickerView alloc] init];
    self.workshopPicker.delegate = self;
    self.workshopPicker.dataSource = self;
    self.workshopPicker.backgroundColor = [EZTheme cardColor];
    self.workshopPicker.layer.cornerRadius = 12;
    [self.workshopPicker.heightAnchor constraintEqualToConstant:150].active = YES;
    [self.workshopStack addArrangedSubview:self.workshopPicker];
    self.workshopChordLabel = [self labelInStack:self.workshopStack text:@""
                                            size:40 color:[EZTheme goldColor]];
    self.workshopChordLabel.font = [UIFont boldSystemFontOfSize:40];
    self.workshopChordLabel.textAlignment = NSTextAlignmentCenter;
    self.workshopFingeringLabel = [self labelInStack:self.workshopStack text:@""
                                                size:18 color:[EZTheme primaryTextColor]];
    self.workshopFingeringLabel.font =
        [UIFont monospacedSystemFontOfSize:18 weight:UIFontWeightSemibold];
    self.workshopFingeringLabel.textAlignment = NSTextAlignmentCenter;
    UIStackView *playRow = [self rowStack];
    [playRow addArrangedSubview:
        [self button:EZCG(@"EZChordGuide.Strum", @"Strum")
              action:@selector(workshopStrum)]];
    [playRow addArrangedSubview:
        [self button:EZCG(@"EZChordGuide.Arpeggio", @"Arpeggio")
              action:@selector(workshopArpeggio)]];
    [self.workshopStack addArrangedSubview:playRow];
    self.workshopStack.hidden = YES;
    [self.stack addArrangedSubview:self.workshopStack];
    [self updateWorkshop];

    // --- History ---
    self.historyStack = [self sectionStack];
    [self labelInStack:self.historyStack
                  text:EZCG(@"EZChordGuide.HistoryIntro",
                      @"Songs you transcribe are saved here with their audio, so you can reopen a guide without analyzing it again.")
                  size:15 color:[EZTheme secondaryTextColor]];
    self.historyStatusLabel = [self labelInStack:self.historyStack text:@""
                                            size:14 color:[EZTheme secondaryTextColor]];
    self.historyListStack = [self sectionStack];
    [self.historyStack addArrangedSubview:self.historyListStack];
    self.historyStack.hidden = YES;
    [self.stack addArrangedSubview:self.historyStack];
}

- (void)updateMenuButtons {
    for (UIButton *button in self.menuButtons) {
        BOOL selected = (button.tag == self.selectedTab);
        [button setBackgroundImage:selected ? [EZTheme primaryGradientImage] : nil
                          forState:UIControlStateNormal];
        button.backgroundColor = selected ? [UIColor clearColor] : [EZTheme cardColor];
        [button setTitleColor:selected ? [EZTheme userBubbleTextColor]
                                       : [EZTheme goldColor]
                     forState:UIControlStateNormal];
        button.accessibilityTraits = selected
            ? (button.accessibilityTraits | UIAccessibilityTraitSelected)
            : (button.accessibilityTraits & ~UIAccessibilityTraitSelected);
    }
}

- (void)menuButtonTapped:(UIButton *)sender {
    [self selectTab:sender.tag];
}

- (void)selectTab:(NSInteger)tab {
    if (tab < 0 || tab > 3) return;
    [self.view endEditing:YES];
    if (tab != 0 && self.selectedTab == 0) {
        [self flushScheduledHistorySave];
        // Guide audio must not keep running behind the other tabs
        // (its controls are hidden, and play-along would bleed into
        // the tuner microphone).
        if (self.recorder || self.recordStartPending) {
            [self finishGuideRecordingLoadAsCurrent:YES];
        }
        if (self.playing) [self togglePlay];
    }
    self.selectedTab = tab;
    [self updateMenuButtons];
    for (UIView *view in self.guideSubviews) view.hidden = (tab != 0);
    // The recording panel is a Guide subview, but it is conditional:
    // returning to Guide (including opening a History entry, which
    // ends in selectTab:0) must not resurrect it when nothing is
    // recording. Re-derive its state instead of unhiding it with
    // the rest of the Guide surface.
    if (tab == 0) {
        [self updateGuideRecordingUI];
    } else {
        self.recordingPanel.hidden = YES;
    }
    self.tunerStack.hidden = (tab != 1);
    self.workshopStack.hidden = (tab != 2);
    self.historyStack.hidden = (tab != 3);
    if (tab != 1) [self stopTuner];
    if (tab == 0) {
        UIBarButtonItem *exportItem = [[UIBarButtonItem alloc]
            initWithTitle:EZCG(@"EZChordGuide.Export", @"Export")
                    style:UIBarButtonItemStylePlain target:self
                   action:@selector(exportGuide)];
        // Re-tapping Guide rebuilds this button; it must come
        // back disabled while recording or exporting, not
        // enabled-but-dead.
        exportItem.enabled = ![self guideRecordingActive] &&
            !self.exportingGuide;
        self.navigationItem.rightBarButtonItem = exportItem;
    } else {
        self.navigationItem.rightBarButtonItem = nil;
    }
    if (tab == 3) [self refreshHistory];
    self.scrollView.contentOffset = CGPointZero;
}

#pragma mark Synthesized guitar hits (Karplus-Strong)

// One plucked string: a short pick burst circulating in a delay line
// with frequency-dependent damping, plus a gentle body low-pass.
- (void)renderPluck:(float *)mix frames:(NSUInteger)frames start:(NSUInteger)start
          frequency:(double)frequency sampleRate:(double)sampleRate gain:(float)gain {
    NSUInteger period = (NSUInteger)lround(sampleRate / frequency);
    if (period < 2 || start >= frames) return;
    float *line = calloc(period, sizeof(float));
    if (!line) return;
    unsigned int seed = (unsigned int)(frequency * 1000.0) + 12345;
    for (NSUInteger i = 0; i < period; i++) {
        seed = seed * 1664525u + 1013904223u;
        line[i] = ((float)((seed >> 9) & 0x7FFF) / 16383.5f) - 1.0f;
    }
    // Brighter strings ring longer; bass strings decay faster.
    double decay = 0.996 - MIN(0.004, 60.0 / frequency * 0.001);
    NSUInteger index = 0;
    float body = 0;
    for (NSUInteger n = start; n < frames; n++) {
        float current = line[index];
        float next = line[(index + 1) % period];
        float filtered = (float)(decay * 0.5 * (current + next));
        line[index] = filtered;
        body += 0.18f * (current - body);
        double t = (double)(n - start) / sampleRate;
        float envelope = (float)exp(-t * 1.4);
        mix[n] += gain * envelope * (0.75f * current + 0.45f * body);
        index = (index + 1) % period;
    }
    free(line);
}

- (void)playPlucks:(NSArray<NSNumber *> *)frequencies stagger:(double)stagger {
    if (!frequencies.count) return;
    double sampleRate = 44100;
    double seconds = 3.0 + stagger * (double)frequencies.count;
    NSUInteger frames = (NSUInteger)(seconds * sampleRate);
    float *mix = calloc(frames, sizeof(float));
    if (!mix) return;
    float gain = 0.85f / sqrtf((float)frequencies.count);
    for (NSUInteger i = 0; i < frequencies.count; i++) {
        [self renderPluck:mix frames:frames
                    start:(NSUInteger)(stagger * (double)i * sampleRate)
                frequency:[frequencies[i] doubleValue]
               sampleRate:sampleRate gain:gain];
    }
    float peak = 0;
    for (NSUInteger n = 0; n < frames; n++) peak = MAX(peak, fabsf(mix[n]));
    float scale = peak > 0.001f ? 0.92f / peak : 1.0f;
    NSMutableData *data = [NSMutableData dataWithLength:44 + frames * 2];
    unsigned char *bytes = data.mutableBytes;
    memcpy(bytes, "RIFF", 4);
    unsigned int chunkSize = (unsigned int)(36 + frames * 2);
    memcpy(bytes + 4, &chunkSize, 4);
    memcpy(bytes + 8, "WAVEfmt ", 8);
    unsigned int fmtSize = 16, rate = (unsigned int)sampleRate, byteRate = rate * 2;
    unsigned short format = 1, channels = 1, blockAlign = 2, bits = 16;
    memcpy(bytes + 16, &fmtSize, 4);
    memcpy(bytes + 20, &format, 2);
    memcpy(bytes + 22, &channels, 2);
    memcpy(bytes + 24, &rate, 4);
    memcpy(bytes + 28, &byteRate, 4);
    memcpy(bytes + 32, &blockAlign, 2);
    memcpy(bytes + 34, &bits, 2);
    memcpy(bytes + 36, "data", 4);
    unsigned int dataSize = (unsigned int)(frames * 2);
    memcpy(bytes + 40, &dataSize, 4);
    short *samples = (short *)(bytes + 44);
    for (NSUInteger n = 0; n < frames; n++) {
        float value = MAX(-1.0f, MIN(1.0f, mix[n] * scale));
        samples[n] = (short)lroundf(value * 32767.0f);
    }
    free(mix);
    AVAudioSession *session = [AVAudioSession sharedInstance];
    if (self.tunerEngine.isRunning) {
        // Keep the microphone route alive for the reference tone.
        [session setCategory:AVAudioSessionCategoryPlayAndRecord
                        mode:AVAudioSessionModeDefault
                     options:AVAudioSessionCategoryOptionDefaultToSpeaker error:nil];
    } else {
        // A Workshop strum must not leave the whole app in
        // PlayAndRecord after the screen closes.
        [session setCategory:AVAudioSessionCategoryPlayback
                        mode:AVAudioSessionModeDefault options:0 error:nil];
    }
    [session setActive:YES error:nil];
    [self.hitPlayer stop];
    self.hitPlayer = [[AVAudioPlayer alloc] initWithData:data error:nil];
    [self.hitPlayer play];
}

#pragma mark Tuner

- (void)tunerStringTapped:(UIButton *)sender {
    self.tunerString = sender.tag;
    for (UIButton *button in self.stringButtons) {
        BOOL selected = (button == sender);
        button.backgroundColor = selected ? [EZTheme goldColor] : [EZTheme cardColor];
        [button setTitleColor:selected ? [EZTheme userBubbleTextColor]
                                       : [EZTheme goldColor]
                     forState:UIControlStateNormal];
    }
    self.tunerHasCents = NO;
    self.tunerLockCount = 0;
    self.tunerLocked = NO;
    self.tunerNoteLabel.text = [NSString stringWithFormat:@"%@ · %.1f Hz",
        EZTunerStringNames()[self.tunerString],
        kEZTunerFrequencies[self.tunerString]];
    self.tunerDirectionLabel.text =
        EZCG(@"EZChordGuide.TunerListening", @"Play your string…");
    self.tunerDirectionLabel.textColor = [EZTheme primaryTextColor];
    self.tunerCentsLabel.text = @"";
    self.tunerNeedle.value = 0;
    [self playReferenceTone];
    [self startTunerListening];
}

- (void)playReferenceTone {
    // Ignore the microphone while the reference hit rings through the
    // speaker, or the tuner would lock onto its own tone.
    // The pluck renders 3s and is still ~14% of peak at 1.4s, loud
    // enough through the speaker to false-lock the tuner on its own
    // reference; gate the microphone past the audible tail.
    self.referenceUntil = [NSDate date].timeIntervalSince1970 + 2.6;
    [self playPlucks:@[@(kEZTunerFrequencies[self.tunerString])] stagger:0];
}

- (void)startTunerListening {
    if (self.tunerEngine.isRunning) return;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    __weak typeof(self) weakSelf = self;
    [session requestRecordPermission:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!granted) {
                weakSelf.tunerDirectionLabel.text =
                    EZCG(@"EZChordGuide.MicDenied",
                        @"Microphone permission is off for EZCompleteAI in Settings.");
                return;
            }
            // Permission callbacks are async even when already
            // granted; the user may have left the Tuner tab (or the
            // screen) by the time this lands.
            if (weakSelf.selectedTab != 1 ||
                !weakSelf.view.window) return;
            [weakSelf beginTunerEngine];
        });
    }];
}

- (void)beginTunerEngine {
    if (self.tunerEngine.isRunning) return;
    if (self.selectedTab != 1 || !self.view.window) return;
    [self stopTuner];
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *error = nil;
    if (![session setCategory:AVAudioSessionCategoryPlayAndRecord
                         mode:AVAudioSessionModeDefault
                      options:AVAudioSessionCategoryOptionDefaultToSpeaker
                        error:&error] ||
        ![session setActive:YES error:&error]) {
        self.tunerDirectionLabel.text =
            EZCG(@"EZChordGuide.MicDenied",
                @"Microphone permission is off for EZCompleteAI in Settings.");
        return;
    }
    self.tunerEngine = [[AVAudioEngine alloc] init];
    AVAudioInputNode *input = self.tunerEngine.inputNode;
    AVAudioFormat *format = [input outputFormatForBus:0];
    if (format.sampleRate <= 0 || format.channelCount == 0) {
        self.tunerEngine = nil;
        self.tunerDirectionLabel.text =
            EZCG(@"EZChordGuide.MicDenied",
                @"Microphone permission is off for EZCompleteAI in Settings.");
        return;
    }
    __weak typeof(self) weakSelf = self;
    [input installTapOnBus:0 bufferSize:8192 format:format
                     block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        [weakSelf analyzeTunerBuffer:buffer];
    }];
    [self.tunerEngine prepare];
    if (![self.tunerEngine startAndReturnError:&error]) {
        [self stopTuner];
        self.tunerDirectionLabel.text =
            EZCG(@"EZChordGuide.MicDenied",
                @"Microphone permission is off for EZCompleteAI in Settings.");
    }
}

- (void)stopTuner {
    if (!self.tunerEngine) return;
    [self.tunerEngine.inputNode removeTapOnBus:0];
    [self.tunerEngine stop];
    self.tunerEngine = nil;
}

// Normalized autocorrelation on a decimated buffer; the first strong
// peak wins so harmonics do not pull the reading an octave up.
- (void)analyzeTunerBuffer:(AVAudioPCMBuffer *)buffer {
    if ([NSDate date].timeIntervalSince1970 < self.referenceUntil) return;
    if (!buffer.floatChannelData || buffer.frameLength < 4096) return;
    const float *samples = buffer.floatChannelData[0];
    NSUInteger count = buffer.frameLength / 2;
    double sampleRate = buffer.format.sampleRate / 2.0;
    float *x = malloc(count * sizeof(float));
    if (!x) return;
    double mean = 0;
    for (NSUInteger i = 0; i < count; i++) mean += samples[i * 2];
    mean /= (double)count;
    double energy = 0;
    for (NSUInteger i = 0; i < count; i++) {
        x[i] = (float)(samples[i * 2] - mean);
        energy += (double)x[i] * x[i];
    }
    double rms = sqrt(energy / (double)count);
    if (rms < 0.008) { free(x); [self clearStaleTunerReading]; return; }
    NSUInteger minLag = (NSUInteger)(sampleRate / 420.0);
    NSUInteger maxLag = MIN(count / 2, (NSUInteger)(sampleRate / 55.0));
    double best = 0;
    NSUInteger bestLag = 0;
    double *corr = calloc(maxLag + 2, sizeof(double));
    if (!corr) { free(x); return; }
    for (NSUInteger lag = minLag; lag <= maxLag; lag++) {
        double sum = 0, e1 = 0, e2 = 0;
        NSUInteger n = count - lag;
        for (NSUInteger i = 0; i < n; i++) {
            sum += (double)x[i] * x[i + lag];
            e1 += (double)x[i] * x[i];
            e2 += (double)x[i + lag] * x[i + lag];
        }
        corr[lag] = (e1 > 0 && e2 > 0) ? sum / sqrt(e1 * e2) : 0;
        if (corr[lag] > best) { best = corr[lag]; bestLag = lag; }
    }
    free(x);
    if (best < 0.82 || bestLag == 0) {
        free(corr);
        [self clearStaleTunerReading];
        return;
    }
    NSUInteger lag = bestLag;
    for (NSUInteger candidate = minLag + 1; candidate < bestLag; candidate++) {
        if (corr[candidate] >= best * 0.92 &&
            corr[candidate] >= corr[candidate - 1] &&
            corr[candidate] >= corr[candidate + 1]) {
            lag = candidate;
            break;
        }
    }
    double shift = 0;
    if (lag > minLag && lag < maxLag) {
        double a = corr[lag - 1], b = corr[lag], c = corr[lag + 1];
        double denom = a - 2 * b + c;
        if (fabs(denom) > 0.000001) shift = 0.5 * (a - c) / denom;
    }
    free(corr);
    double frequency = sampleRate / ((double)lag + shift);
    double target = kEZTunerFrequencies[self.tunerString];
    double cents = 1200.0 * log2(frequency / target);
    while (cents > 600) cents -= 1200;
    while (cents < -600) cents += 1200;
    if (fabs(cents) > 220) { // some other string/note, not this one
        [self clearStaleTunerReading];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self showTunerCents:cents];
    });
}

// Silence or an unpitched buffer must not leave "In tune — locked"
// parked forever, and lock buffers must not accumulate across gaps.
- (void)clearStaleTunerReading {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.tunerHasCents) return;
        if ([NSDate date].timeIntervalSince1970 -
                self.lastTunerReadingAt < 0.6) return;
        self.tunerHasCents = NO;
        self.tunerLockCount = 0;
        self.tunerLocked = NO;
        self.tunerNeedle.value = 0;
        self.tunerCentsLabel.text = @"";
        self.tunerDirectionLabel.text =
            EZCG(@"EZChordGuide.TunerListening", @"Play your string…");
        self.tunerDirectionLabel.textColor = [EZTheme primaryTextColor];
    });
}

- (void)showTunerCents:(double)cents {
    self.lastTunerReadingAt = [NSDate date].timeIntervalSince1970;
    if (!self.tunerHasCents || fabs(cents - self.tunerCents) > 60) {
        self.tunerCents = cents;
    } else {
        self.tunerCents += 0.35 * (cents - self.tunerCents);
    }
    self.tunerHasCents = YES;
    double shown = self.tunerCents;
    self.tunerNeedle.value = (float)MAX(-50.0, MIN(50.0, shown));
    self.tunerCentsLabel.text = [NSString stringWithFormat:@"%+.0f %@",
        shown, EZCG(@"EZChordGuide.Cents", @"cents")];
    if (fabs(shown) <= 5) {
        self.tunerLockCount++;
    } else {
        self.tunerLockCount = 0;
        if (fabs(shown) > 12) self.tunerLocked = NO;
    }
    if (self.tunerLockCount >= 5) {
        if (!self.tunerLocked) {
            self.tunerLocked = YES;
            UINotificationFeedbackGenerator *haptic =
                [[UINotificationFeedbackGenerator alloc] init];
            [haptic notificationOccurred:UINotificationFeedbackTypeSuccess];
        }
        self.tunerDirectionLabel.text =
            EZCG(@"EZChordGuide.InTune", @"In tune — locked");
        self.tunerDirectionLabel.textColor = [EZTheme goldColor];
    } else if (fabs(shown) <= 5) {
        self.tunerDirectionLabel.text =
            EZCG(@"EZChordGuide.InTune", @"In tune — locked");
        self.tunerDirectionLabel.textColor = [EZTheme primaryTextColor];
    } else if (shown < 0) {
        self.tunerDirectionLabel.text =
            EZCG(@"EZChordGuide.TuneUp", @"Tune up ↑");
        self.tunerDirectionLabel.textColor = [EZTheme primaryTextColor];
    } else {
        self.tunerDirectionLabel.text =
            EZCG(@"EZChordGuide.TuneDown", @"Tune down ↓");
        self.tunerDirectionLabel.textColor = [EZTheme primaryTextColor];
    }
}

#pragma mark Chord Workshop

- (NSInteger)numberOfComponentsInPickerView:(UIPickerView *)pickerView {
    return 2;
}

- (NSInteger)pickerView:(UIPickerView *)pickerView
    numberOfRowsInComponent:(NSInteger)component {
    return component == 0 ? 12 : 8;
}

- (NSAttributedString *)pickerView:(UIPickerView *)pickerView
             attributedTitleForRow:(NSInteger)row
                      forComponent:(NSInteger)component {
    NSString *title = component == 0 ? EZNoteNames()[row]
        : @[@"maj", @"min", @"7", @"maj7", @"m7", @"dim", @"aug", @"sus4"][row];
    return [[NSAttributedString alloc] initWithString:title attributes:@{
        NSForegroundColorAttributeName: [EZTheme primaryTextColor],
        NSFontAttributeName: [UIFont boldSystemFontOfSize:20],
    }];
}

- (void)pickerView:(UIPickerView *)pickerView didSelectRow:(NSInteger)row
       inComponent:(NSInteger)component {
    [self updateWorkshop];
}

// Frets low E to high E, -1 = muted. Same candidate set as the guide
// (open shape, E/Em-shape barre, A/Am-shape barre); a single picked
// chord lands on the lowest position, open shapes preferred, so
// Cmaj7 is the open shape or A shape at fret 3 rather than E shape
// at fret 8, and m7 chords are no longer forced onto the low E
// string.
- (NSArray<NSNumber *> *)workshopFretsForRoot:(NSInteger)root quality:(NSInteger)quality {
    NSString *name = [NSString stringWithFormat:@"%@%@",
        EZNoteNames()[root], EZQualitySuffixes()[quality]];
    NSArray<NSDictionary *> *candidates =
        [self guitarVoicingCandidatesForRoot:root quality:quality name:name];
    NSDictionary *best = nil;
    double bestValue = 1e100;
    for (NSDictionary *candidate in candidates) {
        double value = [candidate[@"position"] doubleValue] -
            ([candidate[@"open"] boolValue] ? 0.5 : 0.0);
        if (value < bestValue) { bestValue = value; best = candidate; }
    }
    NSArray<NSNumber *> *frets = best[@"frets"];
    return frets;
}

- (void)updateWorkshop {
    NSInteger root = [self.workshopPicker selectedRowInComponent:0];
    NSInteger quality = [self.workshopPicker selectedRowInComponent:1];
    if (root < 0) root = 0;
    if (quality < 0) quality = 0;
    NSString *name = [NSString stringWithFormat:@"%@%@",
        EZNoteNames()[root], EZQualitySuffixes()[quality]];
    self.workshopChordLabel.text = name;
    NSArray<NSNumber *> *frets = [self workshopFretsForRoot:root quality:quality];
    NSMutableString *shape = [NSMutableString string];
    for (NSNumber *fret in frets) {
        if ([fret integerValue] < 0) [shape appendString:@"x"];
        else [shape appendFormat:@"%ld", (long)[fret integerValue]];
        [shape appendString:@" "];
    }
    NSMutableArray *tones = [NSMutableArray array];
    for (int t = 0; t < 4; t++) {
        int tone = kEZQualityTones[quality][t];
        if (tone >= 0) [tones addObject:EZNoteNames()[(root + tone) % 12]];
    }
    self.workshopFingeringLabel.text = [NSString stringWithFormat:@"%@ %@  ·  %@",
        EZCG(@"EZChordGuide.Fingering", @"Fingering"), shape,
        [tones componentsJoinedByString:@"-"]];
}

- (void)workshopPlayWithStagger:(double)stagger {
    NSInteger root = [self.workshopPicker selectedRowInComponent:0];
    NSInteger quality = [self.workshopPicker selectedRowInComponent:1];
    NSArray<NSNumber *> *frets = [self workshopFretsForRoot:MAX(0, root)
                                                     quality:MAX(0, quality)];
    NSMutableArray<NSNumber *> *frequencies = [NSMutableArray array];
    for (NSUInteger string = 0; string < frets.count; string++) {
        NSInteger fret = [frets[string] integerValue];
        if (fret < 0) continue;
        double midi = kEZOpenStringMIDI[string] + fret;
        [frequencies addObject:@(440.0 * pow(2.0, (midi - 69.0) / 12.0))];
    }
    [self playPlucks:frequencies stagger:stagger];
}

- (void)workshopStrum { [self workshopPlayWithStagger:0.045]; }
- (void)workshopArpeggio { [self workshopPlayWithStagger:0.24]; }


#pragma mark - History

- (dispatch_queue_t)historyQueue {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.i0stweak3r.ezcompleteai.chord-history",
                                      DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

- (NSURL *)historyDirectoryURL {
    NSURL *documents = [[NSFileManager defaultManager]
        URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    return [documents URLByAppendingPathComponent:@"EZChordGuides" isDirectory:YES];
}

- (BOOL)isValidHistoryID:(NSString *)historyID {
    return historyID.length &&
        [[NSUUID alloc] initWithUUIDString:historyID] != nil;
}

- (NSURL *)historyEntryURLForID:(NSString *)historyID {
    return [[self historyDirectoryURL] URLByAppendingPathComponent:historyID
                                                      isDirectory:YES];
}

- (NSDictionary *)historyDictionaryAtURL:(NSURL *)url {
    // A guide/metadata file is small; refuse to load an unbounded
    // file into memory if one is ever corrupted or replaced.
    NSDictionary *attributes = [[NSFileManager defaultManager]
        attributesOfItemAtPath:url.path error:nil];
    NSNumber *fileSize = attributes[NSFileSize];
    if ([fileSize isKindOfClass:[NSNumber class]] &&
        fileSize.unsignedLongLongValue > 32 * 1024 * 1024) {
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (!data.length) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [json isKindOfClass:[NSDictionary class]] ? json : nil;
}

- (BOOL)writeHistoryDictionary:(NSDictionary *)dictionary toURL:(NSURL *)url {
    if (![NSJSONSerialization isValidJSONObject:dictionary]) return NO;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dictionary
                                                   options:0 error:nil];
    return data.length &&
        [data writeToURL:url options:NSDataWritingAtomic error:nil];
}

- (BOOL)historyNumber:(id)value doubleValue:(double *)outValue {
    if (![value isKindOfClass:[NSNumber class]]) return NO;
    double number = [value doubleValue];
    if (!isfinite(number)) return NO;
    if (outValue) *outValue = number;
    return YES;
}

- (NSInteger)historyInteger:(id)value fallback:(NSInteger)fallback
                        min:(NSInteger)min max:(NSInteger)max {
    double number = 0;
    if (![self historyNumber:value doubleValue:&number]) return fallback;
    // Clamp in double first: lround(1e308) is undefined behavior.
    number = MAX((double)min, MIN((double)max, number));
    return (NSInteger)lround(number);
}

// The History list reads only this small metadata file per entry.
// The full guide (segments, lyrics, audio) is parsed on open.
- (NSDictionary *)historyMetadataForID:(NSString *)historyID {
    NSURL *url = [[self historyEntryURLForID:historyID]
        URLByAppendingPathComponent:@"metadata.json"];
    NSDictionary *raw = [self historyDictionaryAtURL:url];
    double createdAt = 0;
    if (!raw || ![self historyNumber:raw[@"createdAt"] doubleValue:&createdAt] ||
        createdAt < 946684800 ||
        createdAt > [NSDate date].timeIntervalSince1970 + 7 * 86400) {
        return nil;
    }
    NSString *title = [raw[@"title"] isKindOfClass:[NSString class]]
        ? [raw[@"title"] stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    if (!title.length) title = EZCG(@"EZChordGuide.Untitled", @"Untitled Song");
    NSString *key = [raw[@"detectedKey"] isKindOfClass:[NSString class]]
        ? raw[@"detectedKey"] : @"";
    double tempo = 0;
    double duration = 0;
    [self historyNumber:raw[@"detectedTempo"] doubleValue:&tempo];
    [self historyNumber:raw[@"duration"] doubleValue:&duration];
    return @{
        @"id": historyID,
        @"createdAt": @(createdAt),
        @"title": title,
        @"instrument": @([self historyInteger:raw[@"instrument"]
                                      fallback:0 min:0 max:5]),
        @"variation": @([self historyInteger:raw[@"variation"]
                                     fallback:-1 min:-1 max:2]),
        @"detectedKey": key,
        @"detectedTempo": @(MAX(0, MIN(400, tempo))),
        @"duration": @(MAX(0, MIN(86400, duration))),
    };
}

- (NSDictionary *)historyGuideForID:(NSString *)historyID {
    NSURL *entryURL = [self historyEntryURLForID:historyID];
    NSDictionary *raw = [self historyDictionaryAtURL:
        [entryURL URLByAppendingPathComponent:@"guide.json"]];
    double version = 0;
    if (!raw || ![self historyNumber:raw[@"version"] doubleValue:&version] ||
        version != 1) {
        return nil;
    }
    if (![raw[@"segments"] isKindOfClass:[NSArray class]]) return nil;
    NSMutableArray<NSDictionary *> *segments = [NSMutableArray array];
    for (id item in raw[@"segments"]) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        double start = 0, end = 0, root = 0, quality = 0, confidence = 0;
        if (![self historyNumber:item[@"start"] doubleValue:&start] ||
            ![self historyNumber:item[@"end"] doubleValue:&end] ||
            ![self historyNumber:item[@"root"] doubleValue:&root] ||
            ![self historyNumber:item[@"quality"] doubleValue:&quality] ||
            start < 0 || end <= start ||
            root < 0 || root > 11 || quality < 0 || quality > 7) {
            continue;
        }
        [self historyNumber:item[@"confidence"] doubleValue:&confidence];
        [segments addObject:@{
            @"start": @(start), @"end": @(end),
            @"root": @((NSInteger)lround(root)),
            @"quality": @((NSInteger)lround(quality)),
            @"confidence": @(MAX(0, MIN(1, confidence))),
        }];
    }
    if (!segments.count) return nil;

    NSMutableArray<NSDictionary *> *lyricLines = [NSMutableArray array];
    if ([raw[@"lyricLines"] isKindOfClass:[NSArray class]]) {
        for (id item in raw[@"lyricLines"]) {
            if (![item isKindOfClass:[NSDictionary class]] ||
                ![item[@"text"] isKindOfClass:[NSString class]]) {
                continue;
            }
            double start = 0;
            if (![self historyNumber:item[@"start"] doubleValue:&start] ||
                start < 0) {
                continue;
            }
            [lyricLines addObject:@{@"start": @(start), @"text": item[@"text"]}];
        }
    }

    NSString *audioFileName = [raw[@"audioFileName"] isKindOfClass:[NSString class]]
        ? [(NSString *)raw[@"audioFileName"] lastPathComponent] : @"";
    if (!audioFileName.length || [audioFileName isEqualToString:@"."] ||
        [audioFileName isEqualToString:@".."]) {
        return nil;
    }
    NSURL *audioURL = [entryURL URLByAppendingPathComponent:audioFileName];
    NSDictionary *attributes = [[NSFileManager defaultManager]
        attributesOfItemAtPath:audioURL.path error:nil];
    NSNumber *fileSize = attributes[NSFileSize];
    if (![fileSize isKindOfClass:[NSNumber class]] ||
        fileSize.unsignedLongLongValue == 0) {
        return nil;
    }
    AVAudioFile *audioFile = [[AVAudioFile alloc] initForReading:audioURL error:nil];
    if (!audioFile || audioFile.length == 0) return nil;

    NSString *title = [raw[@"title"] isKindOfClass:[NSString class]]
        ? [raw[@"title"] stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    if (!title.length) title = EZCG(@"EZChordGuide.Untitled", @"Untitled Song");
    NSString *key = [raw[@"detectedKey"] isKindOfClass:[NSString class]]
        ? raw[@"detectedKey"] : @"";
    NSString *lyricsInput = [raw[@"lyricsInput"] isKindOfClass:[NSString class]]
        ? raw[@"lyricsInput"] : @"";
    double tempo = 0, duration = 0, speed = 1;
    [self historyNumber:raw[@"detectedTempo"] doubleValue:&tempo];
    [self historyNumber:raw[@"duration"] doubleValue:&duration];
    [self historyNumber:raw[@"speed"] doubleValue:&speed];
    NSInteger legacySkill =
        [self historyInteger:raw[@"skill"] fallback:0 min:0 max:2];
    NSInteger legacyComfort =
        [self historyInteger:raw[@"comfort"] fallback:0 min:0 max:2];
    // Guides saved before the variation control carry skill/comfort.
    // Derive the variation that reproduces the old shaping exactly:
    // stretch kept every extension, otherwise easy or beginner
    // simplified to triads (advanced + easy simplified too, so the
    // easy end wins over advanced), everything else was original.
    NSInteger variation = [self historyInteger:raw[@"variation"]
                                      fallback:-1 min:-1 max:2];
    if (variation < 0) {
        variation = legacyComfort == 2 ? 2
            : (legacyComfort == 0 || legacySkill == 0) ? 0
            : legacySkill == 2 ? 2 : 1;
    }
    return @{
        @"id": historyID,
        @"title": title,
        @"instrument": @([self historyInteger:raw[@"instrument"]
                                      fallback:0 min:0 max:5]),
        @"variation": @(variation),
        @"skill": @(legacySkill),
        @"comfort": @(legacyComfort),
        @"transpose": @([self historyInteger:raw[@"transpose"]
                                     fallback:0 min:-6 max:6]),
        @"speed": @(MAX(0.5, MIN(1.25, speed))),
        @"detectedKey": key,
        @"detectedTempo": @(MAX(0, MIN(400, tempo))),
        @"duration": @(MAX(0, MIN(86400, duration))),
        @"lyricsInput": lyricsInput,
        @"whisper": @([raw[@"whisper"] isKindOfClass:[NSNumber class]] &&
                      [raw[@"whisper"] boolValue]),
        @"segments": segments,
        @"lyricLines": lyricLines,
        // Earlier versions stored an empty string even for unedited guides.
        // The explicit marker distinguishes a deliberately empty new edit.
        @"customGuideText": [raw[@"customGuideText"] isKindOfClass:[NSString class]] &&
            ([(NSString *)raw[@"customGuideText"] length] > 0 ||
             ([raw[@"customGuideTextIsExplicit"] isKindOfClass:[NSNumber class]] &&
              [raw[@"customGuideTextIsExplicit"] boolValue]))
            ? raw[@"customGuideText"] : [NSNull null],
        // Guides saved before this flag existed have no vocal-
        // timing evidence on record, so they do not get an
        // intro label until they are analyzed again.
        @"lyricTimingAnchored":
            @([raw[@"lyricTimingAnchored"] isKindOfClass:[NSNumber class]] &&
              [raw[@"lyricTimingAnchored"] boolValue]),
        @"audioURL": audioURL,
    };
}

// Identity of the audio source a saved entry was copied from
// (path + size + mtime), persisted in guide.json so a metadata-only
// edit can tell the saved copy is already current instead of
// re-copying the whole audio file on every debounced save.
- (NSDictionary *)historySourceIdentityForURL:(NSURL *)url {
    NSDictionary *attributes = [[NSFileManager defaultManager]
        attributesOfItemAtPath:url.path error:nil];
    NSNumber *fileSize = attributes[NSFileSize];
    NSDate *modified = attributes[NSFileModificationDate];
    if (![fileSize isKindOfClass:[NSNumber class]] ||
        ![modified isKindOfClass:[NSDate class]]) {
        return nil;
    }
    return @{
        @"path": url.path ?: @"",
        @"size": fileSize,
        @"mtimeMs": @(llround(modified.timeIntervalSince1970 * 1000)),
    };
}

- (BOOL)historySourceIdentity:(NSDictionary *)a
              matchesIdentity:(NSDictionary *)b {
    if (![a isKindOfClass:[NSDictionary class]] ||
        ![b isKindOfClass:[NSDictionary class]]) {
        return NO;
    }
    return [a[@"path"] isKindOfClass:[NSString class]] &&
        [a[@"path"] isEqualToString:b[@"path"]] &&
        [a[@"size"] isKindOfClass:[NSNumber class]] &&
        [a[@"size"] isEqualToNumber:b[@"size"]] &&
        [a[@"mtimeMs"] isKindOfClass:[NSNumber class]] &&
        [a[@"mtimeMs"] isEqualToNumber:b[@"mtimeMs"]];
}

- (BOOL)historyIDWasDeleted:(NSString *)historyID {
    if (!historyID) return NO;
    @synchronized (self) {
        return [self.deletedHistoryIDs containsObject:historyID];
    }
}

- (void)scheduleHistorySave {
    if (self.historySaveSuppressed || !self.segments.count) return;
    if (!self.currentHistoryID.length && !self.pendingHistoryID.length) return;
    self.historySaveScheduled = YES;
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(saveCurrentGuideToHistory)
                                               object:nil];
    [self performSelector:@selector(saveCurrentGuideToHistory)
               withObject:nil afterDelay:0.8];
}

- (void)flushScheduledHistorySave {
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(saveCurrentGuideToHistory)
                                               object:nil];
    if (!self.historySaveScheduled) return;
    self.historySaveScheduled = NO;
    [self saveCurrentGuideToHistory];
}

- (void)saveCurrentGuideToHistory {
    [self saveCurrentGuideToHistoryExplicit:NO];
}

// Explicit saves (a guide was just made) clear the user-deleted
// suppression and assign the pending ID; scheduled saves only run
// for an entry that already exists or is already pending retry.
- (void)saveCurrentGuideToHistoryExplicit:(BOOL)explicitSave {
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(saveCurrentGuideToHistory)
                                               object:nil];
    self.historySaveScheduled = NO;
    if (explicitSave) self.historySaveSuppressed = NO;
    if (self.historySaveSuppressed) return;
    NSURL *sourceURL = self.audioURL;
    if (!sourceURL || !self.segments.count) return;
    NSUInteger saveGeneration = self.analysisGeneration;
    if (self.historySaveInFlight) {
        // Coalesce: one follow-up save with the latest state when
        // the in-flight one lands, instead of concurrent saves
        // racing the same entry (or minting duplicate entries).
        self.historySaveQueued = YES;
        return;
    }

    NSString *existingID = [self isValidHistoryID:self.currentHistoryID]
        ? self.currentHistoryID : nil;
    if (!existingID && [self isValidHistoryID:self.pendingHistoryID]) {
        existingID = self.pendingHistoryID;
    }
    if (!existingID) {
        if (!explicitSave) return;
        self.pendingHistoryID = [NSUUID UUID].UUIDString;
        existingID = self.pendingHistoryID;
    }
    NSString *historyID = existingID;
    if ([self historyIDWasDeleted:historyID]) return;
    BOOL updating = [historyID isEqualToString:self.currentHistoryID];
    NSString *title = [self.songField.text
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!title.length) title = EZCG(@"EZChordGuide.Untitled", @"Untitled Song");
    NSString *extension = sourceURL.pathExtension.lowercaseString;
    if (!extension.length || extension.length > 10 ||
        [extension rangeOfCharacterFromSet:
            [NSCharacterSet alphanumericCharacterSet].invertedSet].location != NSNotFound) {
        extension = @"m4a";
    }
    NSString *audioFileName = [@"audio." stringByAppendingString:extension];
    NSDictionary *sourceIdentity =
        [self historySourceIdentityForURL:sourceURL];
    NSMutableDictionary *guide = [@{
        @"version": @1,
        @"title": title,
        @"instrument": @([self instrument]),
        @"variation": @([self variation]),
        @"skill": @([self skill]),
        @"comfort": @([self comfort]),
        @"transpose": @([self transpose]),
        @"speed": @(self.speedSlider.value),
        @"detectedKey": self.detectedKey ?: @"",
        @"detectedTempo": @(self.detectedTempo),
        @"duration": @(self.duration),
        @"lyricsInput": self.lyricsInput.text ?: @"",
        @"whisper": @(self.whisperSwitch.isOn),
        @"segments": [self.segments copy],
        @"lyricLines": self.lyricLines ? [self.lyricLines copy] : @[],
        @"lyricTimingAnchored": @(self.lyricTimingAnchored),
        @"audioFileName": audioFileName,
    } mutableCopy];
    if (self.customGuideText != nil) {
        guide[@"customGuideText"] = self.customGuideText;
        guide[@"customGuideTextIsExplicit"] = @YES;
    }
    if (sourceIdentity) guide[@"sourceIdentity"] = sourceIdentity;
    NSMutableDictionary *metadata = [@{
        @"createdAt": @([NSDate date].timeIntervalSince1970),
        @"title": title,
        @"instrument": @([self instrument]),
        @"variation": @([self variation]),
        @"detectedKey": self.detectedKey ?: @"",
        @"detectedTempo": @(self.detectedTempo),
        @"duration": @(self.duration),
    } mutableCopy];
    NSURL *entryURL = [self historyEntryURLForID:historyID];
    self.historySaveInFlight = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async([self historyQueue], ^{
        NSFileManager *fileManager = [NSFileManager defaultManager];
        // Deleted while this save sat in the queue: do not resurrect.
        BOOL success = ![self historyIDWasDeleted:historyID];
        if (success) {
            success = [fileManager createDirectoryAtURL:entryURL
                             withIntermediateDirectories:YES
                                              attributes:nil error:nil];
        }
        if (success) {
            NSDictionary *existing = [self historyDictionaryAtURL:
                [entryURL URLByAppendingPathComponent:@"metadata.json"]];
            double createdAt = 0;
            if ([self historyNumber:existing[@"createdAt"]
                            doubleValue:&createdAt] && createdAt > 0) {
                metadata[@"createdAt"] = @(createdAt);
            }
        }
        NSURL *audioURL = [entryURL URLByAppendingPathComponent:audioFileName];
        NSURL *backupURL = nil;
        BOOL audioReplaced = NO;
        // Skip the copy when the saved audio already came from this
        // exact source file: a settings/title/lyrics edit then
        // writes only the JSON instead of the whole audio again.
        BOOL audioCurrent = [sourceURL.path isEqualToString:audioURL.path];
        if (success && !audioCurrent && sourceIdentity) {
            NSDictionary *existingGuide = [self historyDictionaryAtURL:
                [entryURL URLByAppendingPathComponent:@"guide.json"]];
            NSDictionary *savedIdentity = existingGuide[@"sourceIdentity"];
            NSDictionary *audioAttributes = [fileManager
                attributesOfItemAtPath:audioURL.path error:nil];
            NSNumber *audioSize = audioAttributes[NSFileSize];
            audioCurrent =
                [self historySourceIdentity:sourceIdentity
                            matchesIdentity:savedIdentity] &&
                [audioSize isKindOfClass:[NSNumber class]] &&
                audioSize.unsignedLongLongValue > 0;
        }
        if (success && !audioCurrent) {
            NSURL *temporaryURL = [entryURL URLByAppendingPathComponent:
                [NSString stringWithFormat:@"audio-%@.%@",
                    [NSUUID UUID].UUIDString, extension]];
            success = [fileManager copyItemAtURL:sourceURL
                                           toURL:temporaryURL error:nil];
            // Keep the old audio under a backup name until the new
            // entry is fully written; a failure below restores it
            // instead of leaving the entry with no (or partial) audio.
            if (success && [fileManager fileExistsAtPath:audioURL.path]) {
                backupURL = [entryURL URLByAppendingPathComponent:
                    [NSString stringWithFormat:@"audio-backup-%@.%@",
                        [NSUUID UUID].UUIDString, extension]];
                success = [fileManager moveItemAtURL:audioURL
                                               toURL:backupURL error:nil];
                if (!success) backupURL = nil;
            }
            if (success) {
                success = [fileManager moveItemAtURL:temporaryURL
                                               toURL:audioURL error:nil];
                audioReplaced = success;
            }
            if (!success) [fileManager removeItemAtURL:temporaryURL error:nil];
        }
        // Same for guide.json: if the metadata write fails after
        // the guide landed, the restored old audio must not be
        // paired with the new guide's source identity (a later
        // save would then wrongly skip re-copying the audio).
        NSURL *guideURL = [entryURL URLByAppendingPathComponent:@"guide.json"];
        NSURL *guideBackupURL = nil;
        if (success && backupURL &&
            [fileManager fileExistsAtPath:guideURL.path]) {
            guideBackupURL = [entryURL URLByAppendingPathComponent:
                @"guide-backup.json"];
            [fileManager removeItemAtURL:guideBackupURL error:nil];
            if (![fileManager copyItemAtURL:guideURL
                                      toURL:guideBackupURL error:nil]) {
                guideBackupURL = nil;
            }
        }
        if (success) {
            success = [self writeHistoryDictionary:guide toURL:guideURL];
        }
        // Metadata goes last: its presence means the entry is complete.
        if (success) {
            success = [self writeHistoryDictionary:metadata toURL:
                [entryURL URLByAppendingPathComponent:@"metadata.json"]];
        }
        if (success) {
            if (guideBackupURL) {
                [fileManager removeItemAtURL:guideBackupURL error:nil];
            }
            for (NSString *name in [fileManager
                     contentsOfDirectoryAtPath:entryURL.path error:nil]) {
                if (([name hasPrefix:@"audio."] || [name hasPrefix:@"audio-"]) &&
                    ![name isEqualToString:audioFileName]) {
                    [fileManager removeItemAtURL:
                        [entryURL URLByAppendingPathComponent:name] error:nil];
                }
            }
        } else if (backupURL) {
            if (audioReplaced) {
                [fileManager removeItemAtURL:audioURL error:nil];
            }
            [fileManager moveItemAtURL:backupURL toURL:audioURL error:nil];
            if (guideBackupURL) {
                [fileManager removeItemAtURL:guideURL error:nil];
                [fileManager moveItemAtURL:guideBackupURL
                                     toURL:guideURL error:nil];
            }
        } else if (![fileManager fileExistsAtPath:
                        [entryURL URLByAppendingPathComponent:@"metadata.json"].path]) {
            // Incomplete first save: remove the partial entry. The
            // pending ID is kept, so the next edit retries the save.
            [fileManager removeItemAtURL:entryURL error:nil];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.historySaveInFlight = NO;
            BOOL queued = strongSelf.historySaveQueued;
            strongSelf.historySaveQueued = NO;
            // Generation, not just path: picking a new song bumps it
            // even when the picker reuses the same file path, so a
            // late save for the old song can never claim the new
            // guide's identity and overwrite its History entry.
            BOOL sameAudio = saveGeneration == strongSelf.analysisGeneration &&
                [strongSelf.audioURL.path isEqualToString:sourceURL.path];
            if (success && sameAudio &&
                ![strongSelf historyIDWasDeleted:historyID]) {
                strongSelf.currentHistoryID = historyID;
                if ([strongSelf.pendingHistoryID isEqualToString:historyID]) {
                    strongSelf.pendingHistoryID = nil;
                }
                if (!updating && strongSelf.selectedTab == 0 &&
                    !strongSelf.analyzing) {
                    strongSelf.statusLabel.text = [NSString stringWithFormat:@"%@\n%@",
                        EZCG(@"EZChordGuide.Done",
                            @"Guide ready. Chord detection is a prototype — trust your ear where it disagrees."),
                        EZCG(@"EZChordGuide.HistorySaved", @"Saved to History.")];
                }
                NSString *currentTitle = [strongSelf.songField.text
                    stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (!currentTitle.length) {
                    currentTitle = EZCG(@"EZChordGuide.Untitled", @"Untitled Song");
                }
                if (queued ||
                    ![currentTitle isEqualToString:title] ||
                    [strongSelf instrument] != [guide[@"instrument"] integerValue] ||
                    [strongSelf skill] != [guide[@"skill"] integerValue] ||
                    [strongSelf comfort] != [guide[@"comfort"] integerValue] ||
                    [strongSelf variation] != [guide[@"variation"] integerValue] ||
                    [strongSelf transpose] != [guide[@"transpose"] integerValue] ||
                    fabs(strongSelf.speedSlider.value -
                         [guide[@"speed"] doubleValue]) > 0.001 ||
                    strongSelf.whisperSwitch.isOn !=
                        [guide[@"whisper"] boolValue] ||
                    ![(strongSelf.lyricsInput.text ?: @"") isEqualToString:
                        guide[@"lyricsInput"]] ||
                    ![(strongSelf.customGuideText ?: (id)[NSNull null])
                        isEqual:(guide[@"customGuideText"] ?: (id)[NSNull null])]) {
                    [strongSelf scheduleHistorySave];
                }
            } else if (!success && sameAudio && !strongSelf.analyzing) {
                strongSelf.statusLabel.text =
                    EZCG(@"EZChordGuide.HistorySaveFailed",
                        @"Guide ready, but it could not be saved to History.");
                // The pending ID stays assigned, so the next edit
                // (or a queued save) retries instead of stranding it.
                if (queued) [strongSelf scheduleHistorySave];
            }
            if (success && strongSelf.selectedTab == 3) {
                [strongSelf refreshHistory];
            }
        });
    });
}

- (void)refreshHistory {
    // Capture on the main thread; the sweep below must never delete
    // the entry currently open or pending its first save.
    NSString *protectedCurrentID = self.currentHistoryID;
    NSString *protectedPendingID = self.pendingHistoryID;
    __weak typeof(self) weakSelf = self;
    // Same serial queue as saves and deletes: a refresh queued after
    // a save reads the finished entry, refreshes apply in order
    // instead of a stale snapshot overwriting a newer list (which
    // made entries that were just there disappear), and a refresh
    // can no longer interleave with a save/open/delete and bring a
    // just-deleted card back. There is no cap on saved guides;
    // every entry directory is listed.
    dispatch_async([self historyQueue], ^{
        NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
        NSURL *directory = [weakSelf historyDirectoryURL];
        NSFileManager *fileManager = [NSFileManager defaultManager];
        NSArray<NSURL *> *contents = [fileManager
            contentsOfDirectoryAtURL:directory
          includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                             options:NSDirectoryEnumerationSkipsHiddenFiles
                               error:nil];
        for (NSURL *url in contents) {
            NSNumber *isDirectory = nil;
            [url getResourceValue:&isDirectory
                           forKey:NSURLIsDirectoryKey error:nil];
            if (!isDirectory.boolValue) continue;
            NSString *historyID = url.lastPathComponent;
            if (![weakSelf isValidHistoryID:historyID]) continue;
            NSURL *metadataURL =
                [url URLByAppendingPathComponent:@"metadata.json"];
            if (![fileManager fileExistsAtPath:metadataURL.path]) {
                // Orphan from an incomplete save (metadata is
                // written last, so its absence means the entry
                // never completed). Sweep it, unless it is the
                // guide currently open or awaiting its first save.
                if (![historyID isEqualToString:protectedCurrentID] &&
                    ![historyID isEqualToString:protectedPendingID]) {
                    [fileManager removeItemAtURL:url error:nil];
                }
                continue;
            }
            // Stale temp/backup audio from an interrupted save.
            for (NSString *name in [fileManager
                     contentsOfDirectoryAtPath:url.path error:nil]) {
                if ([name hasPrefix:@"audio-"]) {
                    [fileManager removeItemAtURL:
                        [url URLByAppendingPathComponent:name] error:nil];
                }
            }
            NSDictionary *metadata = [weakSelf historyMetadataForID:historyID];
            if (metadata) [entries addObject:metadata];
        }
        [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a,
                                                         NSDictionary *b) {
            return [b[@"createdAt"] compare:a[@"createdAt"]];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            // A delete that landed while this refresh ran wins.
            NSMutableArray<NSDictionary *> *live = [NSMutableArray array];
            for (NSDictionary *entry in entries) {
                if (![strongSelf historyIDWasDeleted:entry[@"id"]]) {
                    [live addObject:entry];
                }
            }
            strongSelf.historyEntries = live;
            [strongSelf renderHistoryEntries];
        });
    });
}

- (NSString *)historyInstrumentName:(NSInteger)instrument {
    return [self instrumentNames][(NSUInteger)MAX(0, MIN(5, instrument))];
}

- (NSString *)historyVariationName:(NSInteger)variation {
    NSArray<NSString *> *keys = @[
        @"EZChordGuide.EasyChords", @"EZChordGuide.Original",
        @"EZChordGuide.SkilledCreative"];
    NSArray<NSString *> *fallbacks = @[
        @"Easy chords", @"Original", @"Skilled & creative"];
    NSInteger index = MAX(0, MIN(2, variation));
    return EZCG(keys[(NSUInteger)index], fallbacks[(NSUInteger)index]);
}

- (void)renderHistoryEntries {
    for (UIView *view in [self.historyListStack.arrangedSubviews copy]) {
        [self.historyListStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    self.historyStatusLabel.text = self.historyEntries.count ? @"" :
        EZCG(@"EZChordGuide.HistoryEmpty",
            @"No saved guides yet. Make a guide and it will appear here.");
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterShortStyle;
    formatter.locale = [NSLocale currentLocale];

    for (NSUInteger index = 0; index < self.historyEntries.count; index++) {
        NSDictionary *entry = self.historyEntries[index];
        UIView *card = [[UIView alloc] init];
        card.backgroundColor = [EZTheme cardColor];
        card.layer.cornerRadius = 12;
        card.layer.borderWidth = 1;
        card.layer.borderColor = [EZTheme hairlineColor].CGColor;
        UIStackView *cardStack = [self sectionStack];
        cardStack.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:cardStack];
        [NSLayoutConstraint activateConstraints:@[
            [cardStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
            [cardStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14],
            [cardStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
            [cardStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        ]];
        UILabel *titleLabel = [self labelInStack:cardStack text:entry[@"title"]
                                            size:17 color:[EZTheme primaryTextColor]];
        titleLabel.font = [UIFont boldSystemFontOfSize:17];
        NSMutableArray<NSString *> *details = [NSMutableArray arrayWithObject:
            [self historyInstrumentName:[entry[@"instrument"] integerValue]]];
        if ([entry[@"variation"] integerValue] >= 0) {
            [details addObject:[self historyVariationName:
                [entry[@"variation"] integerValue]]];
        }
        if ([entry[@"detectedKey"] length]) [details addObject:entry[@"detectedKey"]];
        if ([entry[@"detectedTempo"] doubleValue] > 0) {
            [details addObject:[NSString stringWithFormat:@"%.0f BPM",
                [entry[@"detectedTempo"] doubleValue]]];
        }
        if ([entry[@"duration"] doubleValue] > 0) {
            [details addObject:[self timeString:[entry[@"duration"] doubleValue]]];
        }
        [self labelInStack:cardStack
                      text:[details componentsJoinedByString:@" · "]
                      size:13 color:[EZTheme secondaryTextColor]];
        NSDate *created = [NSDate dateWithTimeIntervalSince1970:
            [entry[@"createdAt"] doubleValue]];
        [self labelInStack:cardStack text:[formatter stringFromDate:created]
                      size:13 color:[EZTheme secondaryTextColor]];

        if ([self.pendingDeleteHistoryID isEqualToString:entry[@"id"]]) {
            [self labelInStack:cardStack
                          text:[NSString stringWithFormat:
                              EZCG(@"EZChordGuide.HistoryDeleteMessage",
                                  @"Delete “%@” and its saved audio?"),
                              entry[@"title"]]
                          size:14 color:[EZTheme primaryTextColor]];
            UIStackView *row = [self rowStack];
            UIButton *confirm = [self button:
                EZCG(@"EZChordGuide.HistoryConfirmDelete", @"Delete Guide")
                                      action:@selector(historyConfirmDeleteTapped:)];
            confirm.tag = (NSInteger)index;
            [confirm setTitleColor:[UIColor systemRedColor]
                          forState:UIControlStateNormal];
            [row addArrangedSubview:confirm];
            UIButton *cancel = [self button:
                EZCG(@"EZChordGuide.HistoryCancel", @"Cancel")
                                     action:@selector(historyCancelDeleteTapped:)];
            cancel.tag = (NSInteger)index;
            [row addArrangedSubview:cancel];
            for (UIButton *button in row.arrangedSubviews) {
                button.titleLabel.numberOfLines = 2;
                button.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
                button.titleLabel.font = [UIFont boldSystemFontOfSize:15];
                button.enabled = ![self.historyActionInFlightID
                    isEqualToString:entry[@"id"]];
            }
            [cardStack addArrangedSubview:row];
        } else {
            UIStackView *row = [self rowStack];
            UIButton *open = [self button:
                EZCG(@"EZChordGuide.HistoryOpen", @"Open")
                                   action:@selector(historyOpenTapped:)];
            open.tag = (NSInteger)index;
            [open setBackgroundImage:[EZTheme primaryGradientImage]
                            forState:UIControlStateNormal];
            [open setTitleColor:[EZTheme userBubbleTextColor]
                       forState:UIControlStateNormal];
            [row addArrangedSubview:open];
            UIButton *delete = [self button:
                EZCG(@"EZChordGuide.HistoryDelete", @"Delete")
                                     action:@selector(historyDeleteTapped:)];
            delete.tag = (NSInteger)index;
            [delete setTitleColor:[UIColor systemRedColor]
                         forState:UIControlStateNormal];
            [row addArrangedSubview:delete];
            for (UIButton *button in row.arrangedSubviews) {
                button.titleLabel.numberOfLines = 2;
                button.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
                button.titleLabel.font = [UIFont boldSystemFontOfSize:15];
                button.enabled = ![self.historyActionInFlightID
                    isEqualToString:entry[@"id"]];
            }
            [cardStack addArrangedSubview:row];
        }
        [self.historyListStack addArrangedSubview:card];
    }
}

- (void)historyOpenTapped:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.historyEntries.count) return;
    NSString *historyID = self.historyEntries[sender.tag][@"id"];
    if ([self.historyActionInFlightID isEqualToString:historyID]) return;
    self.historyActionInFlightID = historyID;
    [self renderHistoryEntries];
    self.historyStatusLabel.text = @"";
    __weak typeof(self) weakSelf = self;
    dispatch_async([self historyQueue], ^{
        NSDictionary *guide = [weakSelf historyGuideForID:historyID];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if ([strongSelf.historyActionInFlightID
                    isEqualToString:historyID]) {
                strongSelf.historyActionInFlightID = nil;
            }
            if (!guide || [strongSelf historyIDWasDeleted:historyID]) {
                [strongSelf renderHistoryEntries];
                strongSelf.historyStatusLabel.text =
                    EZCG(@"EZChordGuide.HistoryLoadFailed",
                        @"Could not load that saved guide.");
                return;
            }
            [strongSelf applyHistoryGuide:guide];
        });
    });
}

- (void)applyHistoryGuide:(NSDictionary *)guide {
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(saveCurrentGuideToHistory)
                                               object:nil];
    self.historySaveScheduled = NO;
    self.pendingHistoryID = nil;
    self.historySaveSuppressed = NO;
    self.historySaveQueued = NO;
    self.analysisGeneration++;
    self.analyzing = NO;
    [self.lyricAlignTask cancel];
    self.lyricAlignTask = nil;
    self.cachedMidiNotes = nil;
    self.cachedMidiDrums = nil;
    self.cachedMidiURL = nil;
    [self stopPlayback];
    [self stopTuner];
    [self.hitPlayer stop];
    [self finishGuideRecordingLoadAsCurrent:NO];
    self.segments = nil;
    self.lyricLines = nil;
    self.lyricTimingAnchored = NO;
    self.currentHistoryID = guide[@"id"];
    _audioURL = guide[@"audioURL"];
    self.songField.text = guide[@"title"];
    self.fileLabel.text = EZCG(@"EZChordGuide.HistorySavedAudio", @"Saved audio");
    self.selectedInstrument = [guide[@"instrument"] integerValue];
    [self.instrumentButton setTitle:[self instrumentName]
                           forState:UIControlStateNormal];
    self.variationControl.selectedSegmentIndex =
        [guide[@"variation"] integerValue];
    self.lyricsInput.text = guide[@"lyricsInput"];
    self.detectedKey = [guide[@"detectedKey"] length] ? guide[@"detectedKey"] : nil;
    self.detectedTempo = [guide[@"detectedTempo"] doubleValue];
    self.duration = [guide[@"duration"] doubleValue];
    self.playbackDuration = MAX(0, self.duration);
    self.speedSlider.value = [guide[@"speed"] floatValue];
    self.keyStepper.value = [guide[@"transpose"] doubleValue];
    [self speedChanged];
    [self keyChanged];
    self.segments = guide[@"segments"];
    self.lyricLines = guide[@"lyricLines"];
    self.customGuideText = [guide[@"customGuideText"] isKindOfClass:[NSString class]]
        ? guide[@"customGuideText"] : nil;
    self.guideEditing = NO;
    self.guideView.editable = NO;
    self.lyricTimingAnchored = [guide[@"lyricTimingAnchored"] boolValue];
    self.whisperSwitch.on = !self.lyricsInput.text.length &&
        !self.lyricLines.count && [guide[@"whisper"] boolValue];
    self.nowChordLabel.text = @"";
    [self rebuildGuide];
    [self updatePlaybackPositionUI];
    [self loadPlaybackDurationForURL:self.audioURL];
    self.statusLabel.text = EZCG(@"EZChordGuide.HistoryLoaded",
        @"Saved guide loaded — audio and chords restored.");
    [self selectTab:0];
}

- (void)historyDeleteTapped:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.historyEntries.count) return;
    if ([self.historyActionInFlightID
            isEqualToString:self.historyEntries[sender.tag][@"id"]]) return;
    self.pendingDeleteHistoryID = self.historyEntries[sender.tag][@"id"];
    [self renderHistoryEntries];
}

- (void)historyCancelDeleteTapped:(UIButton *)sender {
    self.pendingDeleteHistoryID = nil;
    [self renderHistoryEntries];
}

- (void)historyConfirmDeleteTapped:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.historyEntries.count) return;
    NSString *historyID = self.historyEntries[sender.tag][@"id"];
    if ([self.historyActionInFlightID isEqualToString:historyID]) return;
    self.historyActionInFlightID = historyID;
    self.pendingDeleteHistoryID = nil;
    [self renderHistoryEntries];
    NSURL *entryURL = [self historyEntryURLForID:historyID];
    BOOL deletingCurrent = [self.currentHistoryID isEqualToString:historyID];
    NSURL *currentAudioURL = self.audioURL;
    NSString *entryPrefix = [entryURL.path stringByAppendingString:@"/"];
    BOOL currentAudioInside = deletingCurrent &&
        [currentAudioURL.path hasPrefix:entryPrefix];
    __weak typeof(self) weakSelf = self;
    dispatch_async([self historyQueue], ^{
        NSFileManager *fileManager = [NSFileManager defaultManager];
        NSURL *temporaryAudioURL = nil;
        BOOL success = YES;
        if (currentAudioInside) {
            NSString *extension = currentAudioURL.pathExtension.length
                ? currentAudioURL.pathExtension : @"m4a";
            temporaryAudioURL = [NSURL fileURLWithPath:
                [NSTemporaryDirectory() stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"chord-history-%@.%@",
                        [NSUUID UUID].UUIDString, extension]]];
            success = [fileManager copyItemAtURL:currentAudioURL
                                           toURL:temporaryAudioURL error:nil];
        }
        if (success) {
            success = [fileManager removeItemAtURL:entryURL error:nil];
        }
        if (!success && temporaryAudioURL) {
            [fileManager removeItemAtURL:temporaryAudioURL error:nil];
            temporaryAudioURL = nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if ([strongSelf.historyActionInFlightID
                    isEqualToString:historyID]) {
                strongSelf.historyActionInFlightID = nil;
            }
            if (success) {
                @synchronized (strongSelf) {
                    if (!strongSelf.deletedHistoryIDs) {
                        strongSelf.deletedHistoryIDs = [NSMutableSet set];
                    }
                    [strongSelf.deletedHistoryIDs addObject:historyID];
                }
                NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
                for (NSDictionary *entry in strongSelf.historyEntries) {
                    if (![entry[@"id"] isEqualToString:historyID]) {
                        [entries addObject:entry];
                    }
                }
                strongSelf.historyEntries = entries;
                // Re-check against the guide open NOW, not the one
                // open when Delete was tapped: an Open that landed
                // meanwhile must not leave currentHistoryID (or the
                // audio URL) pointing into the deleted directory.
                BOOL deletingCurrentNow =
                    [strongSelf.currentHistoryID isEqualToString:historyID] ||
                    [strongSelf.pendingHistoryID isEqualToString:historyID];
                if (deletingCurrentNow || deletingCurrent) {
                    [NSObject cancelPreviousPerformRequestsWithTarget:strongSelf
                        selector:@selector(saveCurrentGuideToHistory) object:nil];
                    strongSelf.historySaveScheduled = NO;
                    strongSelf.historySaveQueued = NO;
                    strongSelf.currentHistoryID = nil;
                    strongSelf.pendingHistoryID = nil;
                    // The user deleted this entry on purpose; later
                    // edits must not silently re-save it. Making the
                    // guide again is the explicit way back.
                    strongSelf.historySaveSuppressed = YES;
                    if (temporaryAudioURL) {
                        strongSelf.analysisGeneration++;
                        strongSelf.analyzing = NO;
                        strongSelf->_audioURL = temporaryAudioURL;
                        strongSelf.fileLabel.text =
                            EZCG(@"EZChordGuide.HistorySavedAudio", @"Saved audio");
                    } else if ([strongSelf.audioURL.path
                                   hasPrefix:entryPrefix]) {
                        strongSelf->_audioURL = nil;
                    }
                }
            }
            [strongSelf renderHistoryEntries];
            if (!success) {
                strongSelf.historyStatusLabel.text =
                    EZCG(@"EZChordGuide.HistoryDeleteFailed",
                        @"Could not delete that saved guide.");
            }
        });
    });
}

#pragma mark - Export

- (void)appendVLQ:(NSUInteger)value toData:(NSMutableData *)data {
    // MIDI delta-times are at most 4 bytes; cap instead of writing
    // past the stack buffer on an out-of-range tick.
    if (value > 0x0FFFFFFF) value = 0x0FFFFFFF;
    unsigned char bytes[5];
    int count = 0;
    bytes[count++] = value & 0x7F;
    value >>= 7;
    while (value) {
        bytes[count++] = 0x80 | (value & 0x7F);
        value >>= 7;
    }
    for (int i = count - 1; i >= 0; i--)
        [data appendBytes:&bytes[i] length:1];
}

- (void)appendBigEndian:(NSUInteger)value
                 length:(NSUInteger)length
                 toData:(NSMutableData *)data {
    for (NSInteger i = (NSInteger)length - 1; i >= 0; i--) {
        unsigned char byte = (value >> (i * 8)) & 0xFF;
        [data appendBytes:&byte length:1];
    }
}

// One track from tick-sorted events. Each event is a dictionary
// with tick, bytes (NSData of the status/data bytes after the
// delta), and order (note-offs sort before note-ons at a tick).
- (NSData *)midiTrackWithName:(NSString *)name
                       events:(NSArray<NSDictionary *> *)events {
    NSMutableData *track = [NSMutableData data];
    NSData *nameData = [name dataUsingEncoding:NSUTF8StringEncoding];
    [self appendVLQ:0 toData:track];
    unsigned char nameMeta[2] = {0xFF, 0x03};
    [track appendBytes:nameMeta length:2];
    [self appendVLQ:nameData.length toData:track];
    [track appendData:nameData];
    NSArray<NSDictionary *> *sorted = [events sortedArrayUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSUInteger ta = [a[@"tick"] unsignedIntegerValue];
            NSUInteger tb = [b[@"tick"] unsignedIntegerValue];
            if (ta != tb) return ta < tb ? NSOrderedAscending
                                         : NSOrderedDescending;
            return [a[@"order"] compare:b[@"order"]];
        }];
    NSUInteger lastTick = 0;
    for (NSDictionary *event in sorted) {
        NSUInteger tick = [event[@"tick"] unsignedIntegerValue];
        [self appendVLQ:tick - lastTick toData:track];
        lastTick = tick;
        [track appendData:event[@"bytes"]];
    }
    [self appendVLQ:0 toData:track];
    unsigned char endMeta[3] = {0xFF, 0x2F, 0x00};
    [track appendBytes:endMeta length:3];
    NSMutableData *chunk = [NSMutableData data];
    [chunk appendData:[@"MTrk" dataUsingEncoding:NSASCIIStringEncoding]];
    [self appendBigEndian:track.length length:4 toData:chunk];
    [chunk appendData:track];
    return chunk;
}

// Standard MIDI File, format 1: conductor track (tempo, lyrics),
// detected notes on channel 1, detected drums on channel 10.
// Seconds convert through the detected tempo, so the file plays
// in time with the audio at that tempo in a DAW. The guide's key
// transpose applies to notes, never to drums.
- (NSData *)midiDataForNotes:(NSArray<NSDictionary *> *)notes
                       drums:(NSArray<NSDictionary *> *)drums
                       tempo:(double)tempo
                   transpose:(NSInteger)transpose
                      lyrics:(NSArray<NSDictionary *> *)lyrics
                        song:(NSString *)song {
    if (!notes.count && !drums.count) return nil;
    double bpm = tempo >= 30 && tempo <= 300 ? tempo : 120;
    const double ticksPerSecond = bpm / 60.0 * 480;
    NSMutableArray<NSDictionary *> *conductor = [NSMutableArray array];
    NSUInteger microsPerBeat = (NSUInteger)lround(60000000.0 / bpm);
    unsigned char tempoBytes[6] = {0xFF, 0x51, 0x03,
        (unsigned char)(microsPerBeat >> 16),
        (unsigned char)(microsPerBeat >> 8),
        (unsigned char)microsPerBeat};
    [conductor addObject:@{@"tick": @0, @"order": @0,
        @"bytes": [NSData dataWithBytes:tempoBytes length:6]}];
    unsigned char timeBytes[7] = {0xFF, 0x58, 0x04, 0x04, 0x02, 0x24, 0x08};
    [conductor addObject:@{@"tick": @0, @"order": @1,
        @"bytes": [NSData dataWithBytes:timeBytes length:7]}];
    for (NSDictionary *line in lyrics) {
        NSString *text = [line[@"text"] isKindOfClass:[NSString class]]
            ? line[@"text"] : nil;
        if (!text.length) continue;
        NSData *textData = [text dataUsingEncoding:NSUTF8StringEncoding];
        NSMutableData *lyric = [NSMutableData data];
        unsigned char lyricMeta[2] = {0xFF, 0x05};
        [lyric appendBytes:lyricMeta length:2];
        [self appendVLQ:textData.length toData:lyric];
        [lyric appendData:textData];
        double lyricStart = [line[@"start"] doubleValue];
        if (!isfinite(lyricStart)) lyricStart = 0;
        NSUInteger tick = (NSUInteger)lround(
            MAX(0, MIN(86400, lyricStart)) * ticksPerSecond);
        [conductor addObject:@{@"tick": @(tick), @"order": @2,
                               @"bytes": lyric}];
    }
    NSMutableArray<NSDictionary *> *noteEvents = [NSMutableArray array];
    unsigned char programBytes[2] = {0xC0, 0x00};
    [noteEvents addObject:@{@"tick": @0, @"order": @0,
        @"bytes": [NSData dataWithBytes:programBytes length:2]}];
    for (NSDictionary *event in notes) {
        NSInteger note = [event[@"note"] integerValue] + transpose;
        if (note < 0 || note > 127) continue;
        NSInteger velocity = MAX(1, MIN(127,
            [event[@"velocity"] integerValue]));
        double start = [event[@"start"] doubleValue];
        double end = [event[@"end"] doubleValue];
        if (!isfinite(start)) start = 0;
        if (!isfinite(end)) end = start + 0.05;
        start = MAX(0, MIN(86400, start));
        end = MAX(start + 0.05, MIN(86400, end));
        unsigned char onBytes[3] = {0x90, (unsigned char)note,
                                    (unsigned char)velocity};
        unsigned char offBytes[3] = {0x80, (unsigned char)note, 0};
        [noteEvents addObject:@{
            @"tick": @((NSUInteger)lround(start * ticksPerSecond)),
            @"order": @2,
            @"bytes": [NSData dataWithBytes:onBytes length:3]}];
        [noteEvents addObject:@{
            @"tick": @((NSUInteger)lround(end * ticksPerSecond)),
            @"order": @1,
            @"bytes": [NSData dataWithBytes:offBytes length:3]}];
    }
    NSMutableArray<NSDictionary *> *drumEvents = [NSMutableArray array];
    for (NSDictionary *event in drums) {
        NSInteger note = [event[@"note"] integerValue];
        if (note < 0 || note > 127) continue;
        NSInteger velocity = MAX(1, MIN(127,
            [event[@"velocity"] integerValue]));
        double start = [event[@"start"] doubleValue];
        if (!isfinite(start)) start = 0;
        start = MAX(0, MIN(86400, start));
        unsigned char onBytes[3] = {0x99, (unsigned char)note,
                                    (unsigned char)velocity};
        unsigned char offBytes[3] = {0x89, (unsigned char)note, 0};
        [drumEvents addObject:@{
            @"tick": @((NSUInteger)lround(start * ticksPerSecond)),
            @"order": @2,
            @"bytes": [NSData dataWithBytes:onBytes length:3]}];
        [drumEvents addObject:@{
            @"tick": @((NSUInteger)lround(
                (start + 0.12) * ticksPerSecond)),
            @"order": @1,
            @"bytes": [NSData dataWithBytes:offBytes length:3]}];
    }
    NSMutableData *data = [NSMutableData data];
    [data appendData:[@"MThd" dataUsingEncoding:NSASCIIStringEncoding]];
    [self appendBigEndian:6 length:4 toData:data];
    [self appendBigEndian:1 length:2 toData:data];   // format 1
    [self appendBigEndian:3 length:2 toData:data];   // tracks
    [self appendBigEndian:480 length:2 toData:data]; // ticks per beat
    [data appendData:[self midiTrackWithName:song events:conductor]];
    [data appendData:[self midiTrackWithName:@"Notes" events:noteEvents]];
    [data appendData:[self midiTrackWithName:@"Drums" events:drumEvents]];
    return data;
}

- (void)presentExportItems:(NSArray<NSURL *> *)items {
    if (!items.count) {
        self.statusLabel.text = EZCG(@"EZChordGuide.AnalyzeFailed",
            @"Could not read that audio. Try an m4a, mp3, or wav file.");
        return;
    }
    if (!self.view.window) return;
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:items applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.view;
    [self presentViewController:share animated:YES completion:nil];
}

- (void)exportGuide {
    if ([self guideRecordingActive] || self.exportingGuide) return;
    NSString *text = [self guideText];
    if (!text.length) {
        self.statusLabel.text = EZCG(@"EZChordGuide.MakeFirst", @"Make the guide first.");
        return;
    }
    NSString *song = self.songField.text.length ? self.songField.text : @"Song";
    NSString *base = [NSString stringWithFormat:@"How to Play %@ on %@",
        song, [self instrumentName]];
    NSString *safe = [[base componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"/:"]]
        componentsJoinedByString:@"-"];
    // A very long title would exceed the 255-byte filename limit
    // and the export files would silently never be written.
    if (safe.length > 80)
        safe = [safe substringToIndex:
            [safe rangeOfComposedCharacterSequencesForRange:
                NSMakeRange(0, 80)].length];
    NSURL *txtURL = [NSURL fileURLWithPath:[NSTemporaryDirectory()
        stringByAppendingPathComponent:[safe stringByAppendingPathExtension:@"txt"]]];
    NSURL *pdfURL = [NSURL fileURLWithPath:[NSTemporaryDirectory()
        stringByAppendingPathComponent:[safe stringByAppendingPathExtension:@"pdf"]]];
    NSString *midiBase = [[song componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"/:"]]
        componentsJoinedByString:@"-"];
    if (midiBase.length > 80)
        midiBase = [midiBase substringToIndex:
            [midiBase rangeOfComposedCharacterSequencesForRange:
                NSMakeRange(0, 80)].length];
    NSURL *midiURL = [NSURL fileURLWithPath:[NSTemporaryDirectory()
        stringByAppendingPathComponent:
            [[midiBase stringByAppendingString:@" - Notes and Drums"]
                stringByAppendingPathExtension:@"mid"]]];
    [text writeToURL:txtURL atomically:YES encoding:NSUTF8StringEncoding error:nil];

    UIGraphicsPDFRenderer *renderer = [[UIGraphicsPDFRenderer alloc]
        initWithBounds:CGRectMake(0, 0, 612, 792)];
    NSDictionary *attrs = @{
        NSFontAttributeName: [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular],
        NSForegroundColorAttributeName: [UIColor blackColor],
    };
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    [renderer writePDFToURL:pdfURL withActions:^(UIGraphicsPDFRendererContext *ctx) {
        CGFloat y = 48;
        [ctx beginPage];
        for (NSString *line in lines) {
            if (y > 792 - 60) { [ctx beginPage]; y = 48; }
            [line drawAtPoint:CGPointMake(48, y) withAttributes:attrs];
            y += 15;
        }
    } error:nil];
    NSMutableArray<NSURL *> *items = [NSMutableArray array];
    for (NSURL *url in @[pdfURL, txtURL]) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:url.path]) {
            [items addObject:url];
        }
    }
    // The MIDI file is optional and additive: it is transcribed
    // from the guide's audio (so History guides get one too, with
    // no stored events to go stale), and if transcription finds
    // nothing the guide still exports exactly as before.
    NSURL *audioURL = self.audioURL;
    if (!audioURL) {
        [self presentExportItems:items];
        return;
    }
    self.exportingGuide = YES;
    self.navigationItem.rightBarButtonItem.enabled = NO;
    self.statusLabel.text = EZCG(@"EZChordGuide.PreparingMIDI",
        @"Preparing guide and MIDI…");
    double tempo = self.detectedTempo;
    NSInteger transpose = [self transpose];
    NSArray<NSDictionary *> *lyrics = self.lyricLines ?: @[];
    NSUInteger exportGeneration = self.analysisGeneration;
    // Reuse the events the guide analysis already computed; only a
    // History guide (no cached events for this audio) re-analyzes.
    NSArray<NSDictionary *> *cachedNotes =
        [self.cachedMidiURL isEqual:audioURL] ? self.cachedMidiNotes : nil;
    NSArray<NSDictionary *> *cachedDrums =
        [self.cachedMidiURL isEqual:audioURL] ? self.cachedMidiDrums : nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *result = cachedNotes ? nil
            : [self analyzeAudioURL:audioURL];
        NSData *midi = [self midiDataForNotes:cachedNotes ?: result[@"midiNotes"] ?: @[]
                                        drums:cachedDrums ?: result[@"midiDrums"] ?: @[]
                                        tempo:tempo
                                    transpose:transpose
                                       lyrics:lyrics
                                         song:song];
        BOOL wroteMIDI = midi &&
            [midi writeToURL:midiURL atomically:YES];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.exportingGuide = NO;
            self.navigationItem.rightBarButtonItem.enabled =
                ![self guideRecordingActive];
            if (exportGeneration != self.analysisGeneration ||
                ![audioURL isEqual:self.audioURL]) return;
            self.statusLabel.text = EZCG(@"EZChordGuide.Done",
                @"Guide ready. Chord detection is a prototype — trust your ear where it disagrees.");
            if (wroteMIDI) [items addObject:midiURL];
            [self presentExportItems:items];
        });
    });
}

@end
