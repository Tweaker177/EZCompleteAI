// BRBlackjackTableViewController.m
// EZCompleteUI v2.1
//
// Purpose:
//   See BRBlackjackTableViewController.h.
//
//   How it works, for anyone new to this file:
//     - The server owns the game. We send intents (bet, hit, stand, double,
//       split) and receive a "view" dictionary describing the whole table. The
//       view never contains the shoe or the dealer's hole card, and it tells us
//       which buttons are legal right now (seat["actions"]), so this screen never
//       has to re-implement blackjack rules.
//     - We poll "state" about every 1.5s, passing the last version and dealer
//       line number we saw. The server answers {unchanged:true} when nothing
//       happened, which keeps idle polling cheap. Every successful response
//       updates the screen.
//     - Timers (betting / turn countdown) are computed locally from the
//       server's phase_deadline, corrected by the clock difference between
//       the server and this device, so a wrong device clock can't mislead.
//     - Actions carry expected_version. If the table moved on (someone else
//       acted, a timer fired) the server rejects the action and sends the
//       current view, and we simply redraw: no stuck buttons.
//     - The dealer also calls the game like a real dealer ("Place your bets",
//       "No more bets", "Dealer shows nine", "Seat three, soft seventeen",
//       "Blackjack", "Bust", "Dealer has eighteen"). The app compares each new
//       table state with the previous one (announceChangesFrom:to:) and chains
//       short pre-rendered clips from a fixed library (action dealer_clips).
//       Because the library is fixed, the voice costs the same however many
//       cards are dealt. Captions show even when the voice is muted.
//     - The whole table scales with the number of players (tableScale). Heads
//       up, cards, seats and the dealer are drawn larger; with a full table
//       they shrink so every seat stays readable, and the seat row scrolls only
//       when even the smallest size doesn't fit. The scale is the smaller of
//       what the width allows (seats side by side) and what the height allows
//       (space between the header and the bet panel). See computeTableScale.
//     - A seat has one hand, or two after a split (seat["hand2"]). The hand
//       currently being played is seat["active_hand"] (0 or 1).
//     - Besides the call-outs, the dealer (Lucky Lou) chats only when a player
//       is clearly talking to him. That line arrives in view["dealer"]["line"] with an mp3 URL; we show it in a speech
//       bubble and play it unless the player muted him.
//     - Payouts: when a round settles with winnings the shown balance is held at
//       its old value, coins fly from the player's seat to the balance, then the
//       number counts up to the real balance.
//     - Card ids 0..51: rank = id % 13 (0 = Ace, 9...12 = 10, J, Q, K),
//       suit = id / 13 (spades, hearts, diamonds, clubs).
//
// Changes from v2.1:
//   - Apple voice fallback: a call-out that can't be spoken with the dealer's clips
//     (still rendering, or the voice service is down) is read by the built-in voice
//     instead of staying silent. Muting or the slot sound toggle silences both.
//
// Changes from v2.0:
//   - Table zoom: dealer, cards and seat panels scale with the player count and
//     the screen size (tableScale). Dealer cards squeeze together when he has
//     many cards so they never run off the screen. Long hands (6+ cards) overlap more.
//   - Dealer call-outs (BRBlackjackAnnouncer): table calls and every hand total,
//     with captions in the dealer bubble. Seat panels now show their seat number.
//
// Changes from v1.0:
//   - Bigger cards, bigger balance display, and an avatar for the dealer.
//   - Dealer speaks rarely: a speech bubble plus an ElevenLabs voice clip played
//     only when the server publishes a new line (it does so after table chat).
//     Speaker button in the header mutes him. Chat sends ping the server.
//   - Payout animation: coins fly into the balance, which then counts up.
//   - Splitting: Split button, two-hand seat layout, per-hand results.
//   - Kept the repo's NSNull-safe reads (BRBlackjackBool) and the join-retry
//     guard that stops a retry after the player left.
//   - Buttons now follow the server's per-seat "actions" flags; seat result and
//     haptics use total stake (both hands) so doubles and splits are correct.

#import "BRBlackjackTableViewController.h"
#import "helpers.h"
#import <AVFoundation/AVFoundation.h>
#import "BRBlackjackAPI.h"
#import "BRSlotChatBar.h"
#import "EZRewardsManager.h"
#import "EZEntitlementManager.h"
#import "EZSupabaseConfig.h"

// Defined in BRSlotChatBar.m: the shared "game sounds" switch.
extern BOOL BRSlotSoundEnabled(void);


// Picker card hero art as a lightly blurred backdrop at 0.85 alpha, like the
// Plunder/Mandarin/Phoenix machines. Blur is baked into the image; a
// dark blur material over the art crushed it to invisibility.
static UIView *BRBlackjackTableBackdrop(NSString *name) {
    static NSMutableDictionary<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    UIImage *image = cache[name];
    if (!image) {
        NSString *path = [NSBundle.mainBundle pathForResource:[name stringByAppendingString:@".jpg"] ofType:@"b64" inDirectory:@"PickerArt"];
        NSString *encoded = path ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] : nil;
        NSData *data = encoded.length ? [[NSData alloc] initWithBase64EncodedString:encoded options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
        image = data.length ? [UIImage imageWithData:data] : nil;
        if (!image) return nil;
        // Blur via the shared helper: iOS 15 must not create a
        // CIContext here (GLContext segfault on A9 hardware).
        image = EZBlurredBackdropImage(image) ?: image;
        cache[name] = image;
    }
    UIView *backdrop = [UIView new];
    backdrop.userInteractionEnabled = NO;
    backdrop.isAccessibilityElement = NO;
    UIImageView *art = [[UIImageView alloc] initWithImage:image];
    art.frame = backdrop.bounds;
    art.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    art.contentMode = UIViewContentModeScaleAspectFill;
    art.alpha = 0.85;
    [backdrop addSubview:art];
    UIView *tint = [[UIView alloc] initWithFrame:backdrop.bounds];
    tint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tint.backgroundColor = [UIColor colorWithWhite:0 alpha:.07];
    tint.userInteractionEnabled = NO;
    [backdrop addSubview:tint];
    return backdrop;
}

static const NSTimeInterval kPollInterval = 1.5;
static const NSTimeInterval kMaxPollBackoff = 6.0;
// Space reserved at the bottom of the screen for the collapsed chat bar.
static const CGFloat kChatBarReservedHeight = 60.0;
// Card and seat sizing. Cards are 1.4x as tall as they are wide.
static const CGFloat kDealerCardWidth = 74.0;
static const CGFloat kDeckCardWidth = 54.0;
static const CGFloat kSeatCardWidth = 58.0;
static const CGFloat kSplitCardWidth = 42.0;
static const CGFloat kSeatWidth = 172.0;
static const CGFloat kSeatPanelHeight = 240.0;
static const CGFloat kSeatSpacing = 14.0;
static const CGFloat kBetPanelHeight = 150.0;
static const CGFloat kDealerAvatarSize = 68.0;
// Height of everything between the timer line and the seat row at scale 1:
// the dealer card row (74 x 1.4 = 104), total label (22), room for a one-line speech bubble (38), gaps (16).
static const CGFloat kDealerAreaBaseHeight = 180.0;
static const CGFloat kMinTableScale = 0.75;
static const CGFloat kMaxTableScale = 1.8;
static const CGFloat kMaxDealerScale = 1.8;
// Bottom reserve while the action buttons (46pt) are the visible panel,
// instead of the full bet panel: the playing phase gets the difference
// as table room, which is when the cards matter most.
static const CGFloat kActionPanelReserveHeight = 56.0;
// Posted by BRSlotChatBar (object = room id) after a message was sent.
static NSString * const kChatMessageSentNotification = @"BRSlotChatMessageSentNotification";
static NSString * const kDealerVoiceMutedKey = @"BRBlackjackDealerVoiceMuted";
static NSString * const kLastBetKey = @"BRBlackjackLastBet";

#pragma mark - Card helpers

static NSString *BRBlackjackRankText(NSInteger cardID) {
    static NSArray<NSString *> *ranks;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ranks = @[@"A", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9", @"10", @"J", @"Q", @"K"]; });
    return ranks[(NSUInteger)(cardID % 13)];
}

static NSString *BRBlackjackSuitText(NSInteger cardID) {
    static NSArray<NSString *> *suits;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ suits = @[@"♠", @"♥", @"♦", @"♣"]; });
    return suits[(NSUInteger)(cardID / 13) % 4];
}

/// The EZ card back art, decoded once from its bundled .b64.
static UIImage *BRBlackjackCardBackImage(void) {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSBundle.mainBundle pathForResource:@"cardback.jpg" ofType:@"b64" inDirectory:@"PickerArt"];
        NSString *encoded = path ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] : nil;
        NSData *data = encoded.length ? [[NSData alloc] initWithBase64EncodedString:encoded options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
        image = data.length ? [UIImage imageWithData:data] : nil;
    });
    return image;
}

/// A small white playing card. cardID < 0 draws the face-down hole card.
static UIView *BRBlackjackCardView(NSInteger cardID, CGFloat width) {
    UILabel *card = [UILabel new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.textAlignment = NSTextAlignmentCenter;
    card.numberOfLines = 2;
    card.layer.cornerRadius = MAX(5, width * 0.09);
    card.layer.borderWidth = 1;
    card.layer.borderColor = [UIColor colorWithWhite:0 alpha:.35].CGColor;
    card.clipsToBounds = YES;
    card.font = [UIFont systemFontOfSize:width * 0.42 weight:UIFontWeightHeavy];
    if (cardID < 0) {
        card.backgroundColor = [UIColor colorWithRed:.30 green:.08 blue:.38 alpha:1];
        card.text = @"♠";
        card.textColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:.85];
        card.layer.borderWidth = MAX(1, width * 0.02);
        card.layer.borderColor = [UIColor colorWithWhite:0 alpha:.35].CGColor;
        card.accessibilityLabel = NSLocalizedString(@"BRBlackjackTable.FaceDownCard", nil);
        UIImage *back = BRBlackjackCardBackImage();
        if (back) {
            card.text = nil;
            UIImageView *art = [[UIImageView alloc] initWithImage:back];
            art.translatesAutoresizingMaskIntoConstraints = NO;
            art.contentMode = UIViewContentModeScaleAspectFill;
            art.clipsToBounds = YES;
            [card addSubview:art];
            [NSLayoutConstraint activateConstraints:@[
                [art.topAnchor constraintEqualToAnchor:card.topAnchor],
                [art.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
                [art.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
                [art.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
            ]];
        }
    } else {
        BOOL red = (cardID / 13) == 1 || (cardID / 13) == 2;
        card.backgroundColor = UIColor.whiteColor;
        card.textColor = red ? [UIColor colorWithRed:.78 green:.08 blue:.12 alpha:1] : UIColor.blackColor;
        card.text = [NSString stringWithFormat:@"%@\n%@", BRBlackjackRankText(cardID), BRBlackjackSuitText(cardID)];
        card.accessibilityLabel = [NSString stringWithFormat:NSLocalizedString(@"BRBlackjackTable.OfSuit", nil), BRBlackjackRankText(cardID), BRBlackjackSuitText(cardID)];
    }
    [card.widthAnchor constraintEqualToConstant:width].active = YES;
    [card.heightAnchor constraintEqualToConstant:width * 1.4].active = YES;
    return card;
}

static NSArray *BRBlackjackArray(id value) { return [value isKindOfClass:[NSArray class]] ? value : @[]; }
static NSDictionary *BRBlackjackDict(id value) { return [value isKindOfClass:[NSDictionary class]] ? value : @{}; }
static NSInteger BRBlackjackInt(id value) { return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0; }
static BOOL BRBlackjackBool(id value) { return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : NO; }
static NSString *BRBlackjackString(id value) { return [value isKindOfClass:[NSString class]] ? value : @""; }

#pragma mark - Dealer call-outs

/// Prepares audio for dealer speech. Ambient respects the silent switch and mixes
/// with other audio; an existing playback session (ez-music) is left alone.
static void BRBlackjackActivateAudioSession(void) {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    if (![session.category isEqualToString:AVAudioSessionCategoryPlayback] && ![session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        [session setCategory:AVAudioSessionCategoryAmbient error:nil];
    }
    [session setActive:YES error:nil];
}

/// Plays the dealer's call-outs. Each call-out is a short list of clip keys
/// ("seat3", "soft", "n17") played back to back, with a caption shown meanwhile.
/// Clips are downloaded once per session from the library the server renders
/// (see the dealer_clips action). If a clip or the whole library is missing, or
/// the voice is off, the caption alone is shown at a readable pace, so the game
/// never waits on audio.
static const NSUInteger kMaxQueuedCalls = 3;
static const NSInteger kMaxManifestAttempts = 8;

@interface BRBlackjackAnnouncer : NSObject <AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate>
@property (nonatomic, copy) NSString *tableID;
@property (nonatomic) BOOL voiceEnabled; // turning it off also cuts off anything being spoken
@property (nonatomic, copy) void (^captionHandler)(NSString *caption);
@property (nonatomic, copy) void (^speakingHandler)(BOOL speaking);
@property (nonatomic, copy) void (^idleHandler)(void);
- (instancetype)initWithTableID:(NSString *)tableID;
- (void)loadClips;
- (NSString *)nameClipKeyForName:(NSString *)name;
- (BOOL)hasNameClipForName:(NSString *)name;
- (void)ensureNameClipForName:(NSString *)name;
- (void)enqueueKeys:(NSArray<NSString *> *)keys caption:(NSString *)caption;
- (void)flushQueue;
- (BOOL)isIdle;
- (NSUInteger)queuedCallCount;
- (void)stop;
@end

@implementation BRBlackjackAnnouncer {
    NSMutableDictionary<NSString *, NSURL *> *_clipURLs;
    NSMutableDictionary<NSString *, NSData *> *_clipData;
    NSMutableSet<NSString *> *_requestedKeys;
    NSMutableArray<NSDictionary *> *_queue;
    NSArray<NSString *> *_currentKeys;
    NSUInteger _currentIndex;
    BOOL _busy;
    BOOL _stopped;
    BOOL _currentHadAudio;
    NSUInteger _flushGeneration;
    NSUInteger _callGeneration;   // invalidates a clip/speech watchdog once its call moves on
    BOOL _ignoreSpeechCallback;   // a watchdog-cancelled utterance must not advance the next call
    NSInteger _manifestAttempts;
    AVAudioPlayer *_player;
    AVSpeechSynthesizer *_appleVoice;   // fallback when the dealer's clips aren't available
    AVSpeechUtterance *_currentUtterance;   // the utterance in flight, so a stale callback can be told from its successor's
    BOOL _voiceEnabled;
}

- (instancetype)initWithTableID:(NSString *)tableID {
    self = [super init];
    if (self) {
        _tableID = [tableID copy];
        _clipURLs = [NSMutableDictionary dictionary];
        _clipData = [NSMutableDictionary dictionary];
        _requestedKeys = [NSMutableSet set];
        _queue = [NSMutableArray array];
    }
    return self;
}

- (BOOL)voiceEnabled { return _voiceEnabled; }

- (void)setVoiceEnabled:(BOOL)voiceEnabled {
    if (_voiceEnabled && !voiceEnabled) {
        // Presence is the in-flight test, not isPlaying / isSpeaking:
        // _player is cleared the moment a clip finishes, fails to
        // decode, or is cut by the watchdog, and _currentUtterance is
        // cleared the same way, so either one still being set means
        // its call has not advanced yet. During an audio interruption
        // the player exists but isPlaying is NO (and a paused
        // utterance reports not speaking), so testing playback state
        // took neither advance branch below, the watchdog then found
        // _player already nil and stood down, and the announcer
        // stayed busy forever with the table frozen behind it.
        BOOL wasPlayingClip = _player != nil;
        BOOL wasSpeaking = _currentUtterance != nil;
        [_player stop];
        _player = nil;
        if (wasSpeaking) {
            _ignoreSpeechCallback = YES;
            _currentUtterance = nil;
        }
        [_appleVoice stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        _voiceEnabled = voiceEnabled;
        if (wasSpeaking && _busy && !_stopped) {
            // Do not rely on the cancel callback whose absence is
            // exactly what the speech watchdog exists for; advance
            // now and ignore that callback if it does arrive.
            _callGeneration += 1;
            if (self.speakingHandler) self.speakingHandler(NO);
            [self playNextCallAfter:0.3];
        } else if (wasPlayingClip && _busy && !_stopped) {
            // Stopping a player never calls its delegate, so without this
            // the announcer stayed busy forever after muting mid-clip --
            // and while it is busy the table holds every new same-phase
            // state behind it, so the screen froze at the last shown
            // state. Advance past the cut clip; the rest of the call
            // plays out as silent captions.
            _callGeneration += 1;
            _currentIndex += 1;
            [self playCurrentKey];
        }
        return;
    }
    _voiceEnabled = voiceEnabled;
}

- (BOOL)hasAllClips:(NSArray<NSString *> *)keys {
    for (NSString *key in keys) if (_clipData[key] == nil) return NO;
    return YES;
}

/// Fetches the clip manifest and downloads every clip. When the server is still
/// rendering the library the manifest is incomplete, so ask again a few times.
- (void)loadClips {
    if (_stopped) return;
    _manifestAttempts += 1;
    __weak typeof(self) weakSelf = self;
    // Ask for the clip library in the language the app itself is running
    // in, so the dealer's spoken calls match the captions on screen. The
    // server renders any missing language's library on first request and
    // the manifest retries below pick the clips up as they land.
    NSString *locale = [NSBundle mainBundle].preferredLocalizations.firstObject ?: @"en";
    [BRBlackjackAPI performAction:@"dealer_clips" params:@{ @"table_id": self.tableID, @"locale": locale } completion:^(NSDictionary *json, NSInteger status, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self->_stopped) return;
        NSDictionary *clips = BRBlackjackDict(json[@"clips"]);
        NSString *trustedHost = [NSURL URLWithString:EZSupabaseURL].host;
        for (NSString *key in clips) {
            NSURL *url = [NSURL URLWithString:BRBlackjackString(clips[key])];
            if (![url.scheme isEqualToString:@"https"] || ![url.host isEqualToString:trustedHost]) continue;
            self->_clipURLs[key] = url;
            [self downloadClipForKey:key];
        }
        BOOL complete = BRBlackjackBool(json[@"complete"]);
        if (!complete && self->_manifestAttempts < kMaxManifestAttempts) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf loadClips]; });
        }
    }];
}

- (NSString *)nameClipKeyForName:(NSString *)name {
    return [NSString stringWithFormat:@"name:%@", name];
}

- (BOOL)hasNameClipForName:(NSString *)name {
    return name.length > 0 && _clipData[[self nameClipKeyForName:name]] != nil;
}

// Name clips render on the server in this table's dealer's voice,
// once per name; the answer is a storage URL like any other clip.
- (void)ensureNameClipForName:(NSString *)name {
    if (name.length == 0 || _stopped) return;
    NSString *key = [self nameClipKeyForName:name];
    if (_clipData[key] != nil || [_requestedKeys containsObject:key]) return;
    [_requestedKeys addObject:key];
    __weak typeof(self) weakSelf = self;
    [BRBlackjackAPI performAction:@"dealer_name_clip" params:@{ @"table_id": self.tableID, @"name": name } completion:^(NSDictionary *json, NSInteger status, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self->_stopped) return;
        NSURL *url = [NSURL URLWithString:BRBlackjackString(json[@"url"])];
        NSString *trustedHost = [NSURL URLWithString:EZSupabaseURL].host;
        if (![url.scheme isEqualToString:@"https"] || ![url.host isEqualToString:trustedHost]) {
            [self->_requestedKeys removeObject:key]; // not seated / not rendered: allow a later retry
            return;
        }
        self->_clipURLs[key] = url;
        [self->_requestedKeys removeObject:key];
        [self downloadClipForKey:key];
    }];
}

- (void)downloadClipForKey:(NSString *)key {
    if (_clipData[key] != nil || [_requestedKeys containsObject:key]) return;
    [_requestedKeys addObject:key];
    NSURL *url = _clipURLs[key];
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        BOOL usable = data.length > 0 && !error && [(NSHTTPURLResponse *)response isKindOfClass:[NSHTTPURLResponse class]] && ((NSHTTPURLResponse *)response).statusCode == 200;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (usable) self->_clipData[key] = data;
            else [self->_requestedKeys removeObject:key]; // allow a retry on the next manifest pass
        });
    }] resume];
}

- (BOOL)isIdle {
    return !_busy && _queue.count == 0;
}

- (NSUInteger)queuedCallCount {
    return _queue.count;
}

- (void)enqueueKeys:(NSArray<NSString *> *)keys caption:(NSString *)caption {
    if (_stopped || keys.count == 0) return;
    // After time away or a burst of play, drop the oldest calls instead of
    // talking about hands that are long gone.
    while (_queue.count >= kMaxQueuedCalls) [_queue removeObjectAtIndex:0];
    [_queue addObject:@{ @"keys": keys, @"caption": caption ?: @"" }];
    if (!_busy) [self playNextCall];
}

- (void)playNextCall {
    if (_stopped || _queue.count == 0) {
        _busy = NO;
        if (self.speakingHandler) self.speakingHandler(NO);
        if (self.idleHandler) self.idleHandler();
        return;
    }
    _busy = YES;
    NSDictionary *call = _queue.firstObject;
    [_queue removeObjectAtIndex:0];
    _currentKeys = call[@"keys"];
    _currentIndex = 0;
    _currentHadAudio = NO;
    if (self.captionHandler) self.captionHandler(call[@"caption"]);
    if (self.voiceEnabled && ![self hasAllClips:_currentKeys]) {
        [self speakWithAppleVoice:call[@"caption"]];
        return;
    }
    [self playCurrentKey];
}

/// Fallback used while the dealer's clips are still being rendered, or if the
/// voice service is unavailable: the built-in voice reads the caption.
- (void)speakWithAppleVoice:(NSString *)text {
    NSString *spoken = [[text stringByReplacingOccurrencesOfString:@":" withString:@","] stringByReplacingOccurrencesOfString:@"!" withString:@"."];
    if (spoken.length == 0) { [self playNextCallAfter:0.8]; return; }
    if (!_appleVoice) _appleVoice = [[AVSpeechSynthesizer alloc] init];
    _appleVoice.delegate = self;
    BRBlackjackActivateAudioSession();
    AVSpeechUtterance *utterance = [AVSpeechUtterance speechUtteranceWithString:spoken];
    // Speak in the language the caption was localized to.
    NSString *language = NSLocale.preferredLanguages.firstObject;
    utterance.voice = [AVSpeechSynthesisVoice voiceWithLanguage:language] ?: [AVSpeechSynthesisVoice voiceWithLanguage:@"en-US"];
    utterance.rate = AVSpeechUtteranceDefaultSpeechRate;
    _currentHadAudio = YES;
    if (self.speakingHandler) self.speakingHandler(YES);
    _ignoreSpeechCallback = NO;
    _currentUtterance = utterance;
    NSUInteger generation = ++_callGeneration;
    // Watchdog: if the synthesizer never calls back (interruption, a
    // voice that cannot load), the announcer would stay busy forever
    // and the table would hold every new state behind it -- the
    // screen froze even though the game kept settling. The limit
    // scales with the caption so a real utterance is never cut.
    NSTimeInterval limit = MAX(12.0, (NSTimeInterval)spoken.length * 0.15 + 4.0);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(limit * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self->_stopped || !self->_busy || generation != self->_callGeneration) return;
        self->_ignoreSpeechCallback = YES;
        self->_currentUtterance = nil;
        [self->_appleVoice stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        if (self.speakingHandler) self.speakingHandler(NO);
        [self playNextCallAfter:0.3];
    });
    [_appleVoice speakUtterance:utterance];
}

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didFinishSpeechUtterance:(AVSpeechUtterance *)utterance {
    // A callback for an utterance the watchdog, a mute, or a flush
    // already moved past must not advance the call that replaced
    // it: the ignore flag alone could not tell the two apart once
    // the next utterance reset it, so identity decides.
    if (utterance != _currentUtterance) return;
    _currentUtterance = nil;
    if (_ignoreSpeechCallback) { _ignoreSpeechCallback = NO; return; }
    _callGeneration += 1; // the watchdog for this utterance is done
    if (self.speakingHandler) self.speakingHandler(NO);
    [self playNextCallAfter:0.3];
}

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didCancelSpeechUtterance:(AVSpeechUtterance *)utterance {
    if (utterance != _currentUtterance) return;
    _currentUtterance = nil;
    if (_ignoreSpeechCallback) { _ignoreSpeechCallback = NO; return; }
    _callGeneration += 1;
    if (self.speakingHandler) self.speakingHandler(NO);
    [self playNextCallAfter:0.3]; // muted mid-call: carry on silently with captions
}

- (void)playNextCallAfter:(NSTimeInterval)delay {
    NSUInteger generation = _flushGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self && generation == self->_flushGeneration) [self playNextCall];
    });
}

- (void)playCurrentKey {
    if (_stopped) return;
    if (_currentIndex >= _currentKeys.count) {
        // A short breath after spoken calls; silent calls stay up long enough to read.
        if (self.speakingHandler) self.speakingHandler(NO);
        [self playNextCallAfter:_currentHadAudio ? 0.3 : 0.8];
        return;
    }
    NSData *data = self.voiceEnabled ? _clipData[_currentKeys[_currentIndex]] : nil;
    AVAudioPlayer *player = data ? [[AVAudioPlayer alloc] initWithData:data error:nil] : nil;
    if (!player) { // no clip for this word: skip it
        _currentIndex += 1;
        [self playCurrentKey];
        return;
    }
    BRBlackjackActivateAudioSession();
    player.delegate = self;
    [player prepareToPlay];
    if (![player play]) {
        // A clip that cannot start never calls the audio delegate, so
        // without this the announcer would stay busy forever — and while
        // it is busy the table holds every new state behind it, so the
        // screen looks frozen at the last shown state even though bets
        // keep settling on the server. Skip the word like a missing clip.
        _currentIndex += 1;
        [self playCurrentKey];
        return;
    }
    _player = player;
    if (!_currentHadAudio && self.speakingHandler) self.speakingHandler(YES);
    _currentHadAudio = YES;
    NSUInteger generation = ++_callGeneration;
    // Watchdog: a clip that starts but never finishes (audio-session
    // interruption, route change) never calls the delegate either,
    // with the same frozen-table result as a clip that cannot start.
    // A clip cannot legitimately play past its own duration, so
    // duration plus a breath is a safe bound.
    NSTimeInterval limit = player.duration + 2.0;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(limit * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self->_stopped || !self->_busy || generation != self->_callGeneration) return;
        if (self->_player != player) return;
        [player stop];
        self->_player = nil;
        self->_currentIndex += 1;
        [self playCurrentKey];
    });
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    if (player != _player) return;
    _player = nil;
    _callGeneration += 1; // the watchdog for this clip is done
    _currentIndex += 1;
    [self playCurrentKey];
}

- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)player error:(NSError *)error {
    if (player != _player) return;
    // A decode error never calls audioPlayerDidFinishPlaying: -- skip
    // the word like a missing clip instead of staying busy forever.
    _callGeneration += 1;
    _player = nil;
    _currentIndex += 1;
    [self playCurrentKey];
}

/// Drops every queued call and cuts the one playing. Narration never
/// crosses a phase boundary: without this the last hand's play-by-play
/// (a "Dealer busts" caption included) kept talking over the next hand
/// while the newest state waited behind it.
- (void)flushQueue {
    _flushGeneration += 1;
    _callGeneration += 1;
    [_queue removeAllObjects];
    [_player stop];
    _player = nil;
    _currentUtterance = nil;
    _appleVoice.delegate = nil; // its cancel callback must not dequeue the new phase's calls
    [_appleVoice stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    _currentKeys = nil;
    _busy = NO;
    if (self.speakingHandler) self.speakingHandler(NO);
}

- (void)stop {
    _stopped = YES;
    _callGeneration += 1;
    [_queue removeAllObjects];
    [_player stop];
    _player = nil;
    _currentUtterance = nil;
    _appleVoice.delegate = nil;
    [_appleVoice stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    _busy = NO;
}

@end

#pragma mark - Controller

@interface BRBlackjackTableViewController () <AVAudioPlayerDelegate>
@property (nonatomic, copy) NSString *tableID;
@property (nonatomic, copy) NSString *tableName;

// Server state
@property (nonatomic, copy) NSDictionary *tableState;       // latest "view" from the server
@property (nonatomic) NSInteger lastVersion;
@property (nonatomic) NSInteger lastLineSeq;                // newest dealer line already shown (-1 = none seen yet)
@property (nonatomic) NSTimeInterval serverClockOffset;     // serverNow - deviceNow, seconds
@property (nonatomic) BOOL hasJoined;
@property (nonatomic) BOOL leaving;

// Networking / timers
@property (nonatomic) BOOL requestInFlight;
@property (nonatomic) BOOL actionInFlight;
@property (nonatomic) NSTimeInterval pollDelay;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, strong) NSTimer *countdownTimer;

// Betting UI state
@property (nonatomic) NSInteger pendingBet;
@property (nonatomic) NSInteger lastSettledRound;

// Balance display and payout animation
@property (nonatomic) NSInteger displayedBalance;           // what the pill shows right now
@property (nonatomic) NSInteger pendingBalance;             // real balance while the display is held
@property (nonatomic) BOOL holdingBalanceForPayout;
@property (nonatomic) BOOL hasShownBalance;
@property (nonatomic, strong) NSTimer *balanceTimer;
@property (nonatomic) NSInteger countFrom;
@property (nonatomic) NSInteger countTo;
@property (nonatomic) NSTimeInterval countStart;

// Dealer voice
@property (nonatomic, strong) AVAudioPlayer *dealerAudioPlayer;
@property (nonatomic) BOOL dealerVoiceMuted;
@property (nonatomic) NSInteger bubbleToken;
@property (nonatomic) NSTimeInterval lastChatPingTime;

// UI
@property (nonatomic, strong) UIView *balancePill;
@property (nonatomic, strong) UILabel *balanceLabel;
@property (nonatomic, strong) UIButton *voiceButton;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *timerLabel;
@property (nonatomic, strong) UIView *dealerAvatarView;
@property (nonatomic, strong) UILabel *dealerAvatarFace;
@property (nonatomic, strong) UILabel *dealerNameLabel;
@property (nonatomic, strong) NSLayoutConstraint *dealerAvatarWidthConstraint;
@property (nonatomic, strong) NSLayoutConstraint *dealerAvatarHeightConstraint;
@property (nonatomic, strong) NSLayoutConstraint *dealerCardsHeightConstraint;
@property (nonatomic, strong) NSLayoutConstraint *seatsHeightConstraint;
@property (nonatomic) CGFloat tableScale;                   // 1.0 = original size; see computeTableScale
@property (nonatomic, strong) UIView *dealerBubble;
@property (nonatomic, strong) UILabel *dealerBubbleLabel;
@property (nonatomic, strong) UIStackView *dealerCardsStack;
@property (nonatomic, strong) UIView *deckView;
@property (nonatomic, strong) NSLayoutConstraint *deckWidthConstraint;
@property (nonatomic, strong) NSLayoutConstraint *deckHeightConstraint;
// Deal animation bookkeeping: which cards are already on the felt, so only
// newly dealt cards fly from the deck.
@property (nonatomic, strong) NSMutableSet<NSString *> *knownCardKeys;
@property (nonatomic, strong) NSMutableSet<NSString *> *currentCardKeys;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *pendingDealAnimations;
@property (nonatomic, strong) NSMutableArray<UIView *> *dealClones;
@property (nonatomic) BOOL dealSeeded;
@property (nonatomic) BOOL dealAnimating;
@property (nonatomic) BOOL dealRenderDeferred;
@property (nonatomic) NSInteger dealRound;
@property (nonatomic) BOOL prevHoleHidden;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *prevSplitSeats;
@property (nonatomic) NSInteger dealGeneration;
@property (nonatomic, strong) UILabel *dealerTotalLabel;
@property (nonatomic, strong) UIScrollView *seatsScroll;
@property (nonatomic, strong) UIStackView *seatsStack;
@property (nonatomic, weak) UIView *mySeatView;             // payout chips start here
@property (nonatomic, strong) UIView *betPanel;
@property (nonatomic, strong) UILabel *betAmountLabel;
@property (nonatomic, strong) UIStackView *chipStack;
@property (nonatomic, strong) UIButton *betMinusButton;
@property (nonatomic, strong) UIButton *betPlusButton;
@property (nonatomic, strong) UIButton *placeBetButton;
@property (nonatomic, strong) UIStackView *actionPanel;
@property (nonatomic, strong) UIButton *hitButton;
@property (nonatomic, strong) UIButton *standButton;
@property (nonatomic, strong) UIButton *doubleButton;
@property (nonatomic, strong) UIButton *splitButton;
@property (nonatomic, strong) BRSlotChatBar *chatBar;
@property (nonatomic, strong) BRBlackjackAnnouncer *announcer;
@property (nonatomic, strong) NSDictionary *pendingResponse;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *stiffHitSeats; // seats that hit on 12-20 this round (for the well-played calls)
@property (nonatomic, strong) NSMutableSet<NSNumber *> *hardHitSeats; // seats that hit on 16+ this round (for the close-push call)
@property (nonatomic) BOOL skipNextAnnouncements;           // set after time away so old events aren't replayed
@end

@implementation BRBlackjackTableViewController

- (instancetype)initWithTableID:(NSString *)tableID tableName:(NSString *)tableName {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _tableID = [tableID copy];
        _tableName = [tableName copy] ?: @"Blackjack";
        _pollDelay = kPollInterval;
        _lastVersion = -1;
        _lastLineSeq = -1;
        _lastSettledRound = -1;
        _tableState = @{};
        _knownCardKeys = [NSMutableSet set];
        _currentCardKeys = [NSMutableSet set];
        _pendingDealAnimations = [NSMutableArray array];
        _dealClones = [NSMutableArray array];
        _prevSplitSeats = [NSMutableSet set];
        _dealRound = -1;
        _dealerVoiceMuted = [[NSUserDefaults standardUserDefaults] boolForKey:kDealerVoiceMutedKey];
    }
    return self;
}

#pragma mark Lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableScale = 1.0;
    self.view.backgroundColor = [UIColor colorWithRed:.03 green:.22 blue:.14 alpha:1];
    UIView *backdrop = BRBlackjackTableBackdrop(@"blackjack");
    if (backdrop) { backdrop.frame = self.view.bounds; backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight; [self.view insertSubview:backdrop atIndex:0]; }
    self.title = self.tableName;
    [self buildInterface];
    [self buildAnnouncer];

    // Stop polling in the background; resume (and resync) when active again.
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appWillResignActive) name:UIApplicationWillResignActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    // The chat bar announces each sent message so the dealer can consider replying.
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(chatMessageSent:) name:kChatMessageSentNotification object:nil];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // Pin the game sheet while a table is on top: a downward scroll
    // inside the table used to grab the page sheet's pull-to-dismiss
    // and throw the whole game away into chat. The back button is the
    // way out; viewWillDisappear unpins, so the lobby underneath
    // keeps its normal swipe-to-close.
    self.navigationController.modalInPresentation = YES;
    if (!self.chatBar) {
        // Room id matches the server's dealer chat ("bj:<table id>").
        self.chatBar = [[BRSlotChatBar alloc] initWithRoomID:[@"bj:" stringByAppendingString:self.tableID]];
        self.chatBar.hostViewController = self;
        [self.chatBar attachToView:self.view];
    }
    [self.chatBar start];
    [self startTimers];
    if (!self.hasJoined) [self joinTable];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    self.navigationController.modalInPresentation = NO;
    // The expanded chat (or any alert) is presented over this screen; the
    // table must keep updating behind it, so only wind down when really leaving.
    if (self.presentedViewController != nil && !self.isMovingFromParentViewController) return;
    [self.chatBar stop];
    [self stopTimers];
    [self stopDealerAudio];
    [self.announcer stop];
    // Popped off the navigation stack (not just covered by a sheet): free the seat.
    if (self.isMovingFromParentViewController || self.isBeingDismissed || self.navigationController == nil) {
        [self leaveTableSilently];
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self stopTimers];
    [self.balanceTimer invalidate];
    [self.dealerAudioPlayer stop];
}

- (void)appWillResignActive { [self stopTimers]; [self stopDealerAudio]; [self skipDealAnimation]; }

- (void)appDidBecomeActive {
    if (self.viewIfLoaded.window == nil || self.leaving) return;
    self.lastVersion = -1; // force a full redraw after time away
    self.skipNextAnnouncements = YES; // don't narrate everything that happened meanwhile
    [self startTimers];
    [self pollNow];
}

#pragma mark Interface construction

- (UIButton *)pillButtonWithTitle:(NSString *)title color:(UIColor *)color action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [button setTitleColor:[UIColor colorWithWhite:1 alpha:.4] forState:UIControlStateDisabled];
    button.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    button.backgroundColor = color;
    button.layer.cornerRadius = 12;
    [button.heightAnchor constraintEqualToConstant:46].active = YES;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UILabel *)labelWithSize:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color {
    UILabel *label = [UILabel new];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.textColor = color;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.7;
    return label;
}

- (void)buildInterface {
    UIColor *gold = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;

    // Header row: leave button and the dealer-voice toggle flank the
    // balance pill. The table name lives only in the navigation bar —
    // an in-view copy of it used to sit on its own row here, and the
    // board gets that space back.
    UIButton *leaveButton = [UIButton buttonWithType:UIButtonTypeSystem];
    leaveButton.translatesAutoresizingMaskIntoConstraints = NO;
    [leaveButton setTitle:NSLocalizedStringWithDefaultValue(@"BRBlackjack.Leave", nil, NSBundle.mainBundle, @"Leave", nil) forState:UIControlStateNormal];
    [leaveButton setTitleColor:gold forState:UIControlStateNormal];
    leaveButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    [leaveButton addTarget:self action:@selector(leaveTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:leaveButton];

    self.voiceButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.voiceButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.voiceButton.titleLabel.font = [UIFont systemFontOfSize:22];
    [self.voiceButton addTarget:self action:@selector(toggleDealerVoice) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.voiceButton];
    [self updateVoiceButton];

    // Balance: large pill on the header row. Payout chips fly into it.
    self.balancePill = [UIView new];
    self.balancePill.translatesAutoresizingMaskIntoConstraints = NO;
    self.balancePill.backgroundColor = [gold colorWithAlphaComponent:.16];
    self.balancePill.layer.cornerRadius = 24;
    self.balancePill.layer.borderWidth = 2;
    self.balancePill.layer.borderColor = gold.CGColor;
    [self.view addSubview:self.balancePill];
    self.balanceLabel = [self labelWithSize:30 weight:UIFontWeightBlack color:gold];
    self.balanceLabel.textAlignment = NSTextAlignmentCenter;
    self.balanceLabel.minimumScaleFactor = 0.6;
    [self.balancePill addSubview:self.balanceLabel];
    self.balancePill.isAccessibilityElement = YES;
    self.balancePill.accessibilityLabel = NSLocalizedString(@"BRBlackjackTable.CoinBalance", nil);

    // Status + countdown
    self.statusLabel = [self labelWithSize:16 weight:UIFontWeightSemibold color:[UIColor colorWithWhite:1 alpha:.92]];
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.numberOfLines = 2;
    [self.view addSubview:self.statusLabel];
    self.timerLabel = [self labelWithSize:13 weight:UIFontWeightMedium color:[UIColor colorWithWhite:1 alpha:.65]];
    self.timerLabel.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:self.timerLabel];

    // Dealer: avatar + name on the left, cards beside him
    self.dealerAvatarView = [UIView new];
    self.dealerAvatarView.translatesAutoresizingMaskIntoConstraints = NO;
    self.dealerAvatarView.backgroundColor = [UIColor colorWithRed:.12 green:.07 blue:.25 alpha:1];
    self.dealerAvatarView.layer.cornerRadius = 34;
    self.dealerAvatarView.layer.borderWidth = 3;
    self.dealerAvatarView.layer.borderColor = gold.CGColor;
    UILabel *avatarFace = [UILabel new];
    avatarFace.translatesAutoresizingMaskIntoConstraints = NO;
    avatarFace.text = @"🤵";
    avatarFace.font = [UIFont systemFontOfSize:38];
    self.dealerAvatarFace = avatarFace;
    [self.dealerAvatarView addSubview:avatarFace];
    [NSLayoutConstraint activateConstraints:@[
        [avatarFace.centerXAnchor constraintEqualToAnchor:self.dealerAvatarView.centerXAnchor],
        [avatarFace.centerYAnchor constraintEqualToAnchor:self.dealerAvatarView.centerYAnchor],
    ]];
    self.dealerAvatarWidthConstraint = [self.dealerAvatarView.widthAnchor constraintEqualToConstant:kDealerAvatarSize];
    self.dealerAvatarHeightConstraint = [self.dealerAvatarView.heightAnchor constraintEqualToConstant:kDealerAvatarSize];
    [NSLayoutConstraint activateConstraints:@[self.dealerAvatarWidthConstraint, self.dealerAvatarHeightConstraint]];
    self.dealerAvatarView.isAccessibilityElement = YES;
    self.dealerAvatarView.accessibilityLabel = NSLocalizedString(@"BRBlackjackTable.DealerLuckyLou", nil);
    UILabel *dealerName = [self labelWithSize:12 weight:UIFontWeightBold color:[UIColor colorWithWhite:1 alpha:.85]];
    self.dealerNameLabel = dealerName;
    dealerName.text = NSLocalizedString(@"BRBlackjackTable.LuckyLou", nil);
    dealerName.textAlignment = NSTextAlignmentCenter;
    UIStackView *avatarColumn = [[UIStackView alloc] initWithArrangedSubviews:@[self.dealerAvatarView, dealerName]];
    avatarColumn.axis = UILayoutConstraintAxisVertical;
    avatarColumn.alignment = UIStackViewAlignmentCenter;
    avatarColumn.spacing = 4;

    self.dealerCardsStack = [UIStackView new];
    self.dealerCardsStack.alignment = UIStackViewAlignmentCenter;
    self.dealerCardsHeightConstraint = [self.dealerCardsStack.heightAnchor constraintEqualToConstant:kDealerCardWidth * 1.4];
    self.dealerCardsHeightConstraint.active = YES;
    // The shoe/deck sits beside the dealer; dealt cards fly from it.
    self.deckView = [UIView new];
    self.deckView.translatesAutoresizingMaskIntoConstraints = NO;
    // Fixed card size, independent of table scale: autoresizing backs inside
    // a not-yet-laid-out deckView inflated them well past the deck bounds,
    // overlapping the seat row during betting.
    for (NSInteger i = 2; i >= 0; i--) {
        UIView *back = BRBlackjackCardView(-1, kDeckCardWidth);
        back.translatesAutoresizingMaskIntoConstraints = YES;
        back.autoresizingMask = UIViewAutoresizingNone;
        back.frame = CGRectMake(i * 2.5, i * 2.5, kDeckCardWidth, kDeckCardWidth * 1.4);
        back.layer.shadowColor = UIColor.blackColor.CGColor;
        back.layer.shadowOpacity = .35;
        back.layer.shadowRadius = 3;
        back.layer.shadowOffset = CGSizeMake(1, 2);
        [self.deckView addSubview:back];
    }
    self.deckWidthConstraint = [self.deckView.widthAnchor constraintEqualToConstant:kDeckCardWidth + 6];
    self.deckHeightConstraint = [self.deckView.heightAnchor constraintEqualToConstant:kDeckCardWidth * 1.4 + 6];
    [NSLayoutConstraint activateConstraints:@[self.deckWidthConstraint, self.deckHeightConstraint]];
    self.deckView.isAccessibilityElement = YES;
    self.deckView.accessibilityLabel = NSLocalizedStringWithDefaultValue(@"BRBlackjack.Deck", nil, NSBundle.mainBundle, @"Deck", nil);
    UIStackView *dealerRow = [[UIStackView alloc] initWithArrangedSubviews:@[avatarColumn, self.dealerCardsStack, self.deckView]];
    dealerRow.translatesAutoresizingMaskIntoConstraints = NO;
    dealerRow.spacing = 16;
    dealerRow.alignment = UIStackViewAlignmentCenter;
    [self.deckView setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [self.deckView setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [self.view addSubview:dealerRow];
    UITapGestureRecognizer *skipTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(skipDealAnimation)];
    skipTap.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:skipTap];

    self.dealerTotalLabel = [self labelWithSize:18 weight:UIFontWeightHeavy color:UIColor.whiteColor];
    self.dealerTotalLabel.textAlignment = NSTextAlignmentCenter;
    self.dealerBubble = [UIView new];
    self.dealerBubble.backgroundColor = [UIColor colorWithWhite:1 alpha:.96];
    self.dealerBubble.layer.cornerRadius = 14;
    self.dealerBubble.hidden = YES;
    self.dealerBubbleLabel = [UILabel new];
    self.dealerBubbleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.dealerBubbleLabel.numberOfLines = 3;
    self.dealerBubbleLabel.textAlignment = NSTextAlignmentCenter;
    self.dealerBubbleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.dealerBubbleLabel.textColor = [UIColor colorWithWhite:.1 alpha:1];
    [self.dealerBubble addSubview:self.dealerBubbleLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.dealerBubbleLabel.topAnchor constraintEqualToAnchor:self.dealerBubble.topAnchor constant:8],
        [self.dealerBubbleLabel.bottomAnchor constraintEqualToAnchor:self.dealerBubble.bottomAnchor constant:-8],
        [self.dealerBubbleLabel.leadingAnchor constraintEqualToAnchor:self.dealerBubble.leadingAnchor constant:14],
        [self.dealerBubbleLabel.trailingAnchor constraintEqualToAnchor:self.dealerBubble.trailingAnchor constant:-14],
    ]];
    UIStackView *dealerInfo = [[UIStackView alloc] initWithArrangedSubviews:@[self.dealerTotalLabel, self.dealerBubble]];
    dealerInfo.translatesAutoresizingMaskIntoConstraints = NO;
    dealerInfo.axis = UILayoutConstraintAxisVertical;
    dealerInfo.alignment = UIStackViewAlignmentCenter;
    dealerInfo.spacing = 4;
    [self.view addSubview:dealerInfo];

    // Seats: a horizontally scrolling row so cards can be large even with 5 players
    self.seatsScroll = [UIScrollView new];
    self.seatsScroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.seatsScroll.showsHorizontalScrollIndicator = NO;
    self.seatsScroll.alwaysBounceHorizontal = NO;
    [self.view addSubview:self.seatsScroll];
    self.seatsHeightConstraint = [self.seatsScroll.heightAnchor constraintEqualToConstant:kSeatPanelHeight];
    self.seatsHeightConstraint.active = YES;
    self.seatsStack = [UIStackView new];
    self.seatsStack.translatesAutoresizingMaskIntoConstraints = NO;
    self.seatsStack.axis = UILayoutConstraintAxisHorizontal;
    self.seatsStack.spacing = kSeatSpacing;
    self.seatsStack.alignment = UIStackViewAlignmentTop;
    [self.seatsScroll addSubview:self.seatsStack];

    // Betting panel
    self.betPanel = [UIView new];
    self.betPanel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.betPanel];
    self.chipStack = [UIStackView new];
    self.chipStack.translatesAutoresizingMaskIntoConstraints = NO;
    self.chipStack.distribution = UIStackViewDistributionFillEqually;
    self.chipStack.spacing = 8;
    [self.betPanel addSubview:self.chipStack];
    self.betMinusButton = [self pillButtonWithTitle:@"−" color:[UIColor colorWithWhite:1 alpha:.14] action:@selector(betMinusTapped)];
    self.betPlusButton = [self pillButtonWithTitle:@"+" color:[UIColor colorWithWhite:1 alpha:.14] action:@selector(betPlusTapped)];
    self.betAmountLabel = [self labelWithSize:24 weight:UIFontWeightBlack color:gold];
    self.betAmountLabel.textAlignment = NSTextAlignmentCenter;
    self.placeBetButton = [self pillButtonWithTitle:NSLocalizedStringWithDefaultValue(@"BRBlackjack.PlaceBet", nil, NSBundle.mainBundle, @"Place bet", nil)
                                              color:[UIColor colorWithRed:.12 green:.55 blue:.28 alpha:1] action:@selector(placeBetTapped)];
    [self.betPanel addSubview:self.betMinusButton];
    [self.betPanel addSubview:self.betPlusButton];
    [self.betPanel addSubview:self.betAmountLabel];
    [self.betPanel addSubview:self.placeBetButton];

    // Action panel
    self.hitButton = [self pillButtonWithTitle:NSLocalizedStringWithDefaultValue(@"BRBlackjack.Hit", nil, NSBundle.mainBundle, @"Hit", nil)
                                         color:[UIColor colorWithRed:.12 green:.55 blue:.28 alpha:1] action:@selector(hitTapped)];
    self.standButton = [self pillButtonWithTitle:NSLocalizedStringWithDefaultValue(@"BRBlackjack.Stand", nil, NSBundle.mainBundle, @"Stand", nil)
                                           color:[UIColor colorWithRed:.70 green:.20 blue:.18 alpha:1] action:@selector(standTapped)];
    self.doubleButton = [self pillButtonWithTitle:NSLocalizedStringWithDefaultValue(@"BRBlackjack.Double", nil, NSBundle.mainBundle, @"Double", nil)
                                            color:[UIColor colorWithRed:.55 green:.38 blue:.05 alpha:1] action:@selector(doubleTapped)];
    self.splitButton = [self pillButtonWithTitle:NSLocalizedStringWithDefaultValue(@"BRBlackjack.Split", nil, NSBundle.mainBundle, @"Split", nil)
                                           color:[UIColor colorWithRed:.35 green:.22 blue:.60 alpha:1] action:@selector(splitTapped)];
    self.splitButton.hidden = YES;
    self.actionPanel = [[UIStackView alloc] initWithArrangedSubviews:@[self.hitButton, self.standButton, self.doubleButton, self.splitButton]];
    self.actionPanel.translatesAutoresizingMaskIntoConstraints = NO;
    self.actionPanel.distribution = UIStackViewDistributionFillEqually;
    self.actionPanel.spacing = 8;
    [self.view addSubview:self.actionPanel];

    [NSLayoutConstraint activateConstraints:@[
        [leaveButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [leaveButton.centerYAnchor constraintEqualToAnchor:self.balancePill.centerYAnchor],
        [self.voiceButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [self.voiceButton.centerYAnchor constraintEqualToAnchor:self.balancePill.centerYAnchor],

        [self.balancePill.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [self.balancePill.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [self.balancePill.heightAnchor constraintEqualToConstant:48],
        [self.balancePill.widthAnchor constraintGreaterThanOrEqualToConstant:170],
        [self.balanceLabel.topAnchor constraintEqualToAnchor:self.balancePill.topAnchor constant:4],
        [self.balanceLabel.bottomAnchor constraintEqualToAnchor:self.balancePill.bottomAnchor constant:-4],
        [self.balanceLabel.leadingAnchor constraintEqualToAnchor:self.balancePill.leadingAnchor constant:22],
        [self.balanceLabel.trailingAnchor constraintEqualToAnchor:self.balancePill.trailingAnchor constant:-22],

        [self.statusLabel.topAnchor constraintEqualToAnchor:self.balancePill.bottomAnchor constant:8],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [self.timerLabel.topAnchor constraintEqualToAnchor:self.statusLabel.bottomAnchor constant:2],
        [self.timerLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [self.timerLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],

        [dealerRow.topAnchor constraintEqualToAnchor:self.timerLabel.bottomAnchor constant:16],
        [dealerRow.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [dealerInfo.topAnchor constraintEqualToAnchor:dealerRow.bottomAnchor constant:8],
        [dealerInfo.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [dealerInfo.leadingAnchor constraintGreaterThanOrEqualToAnchor:safe.leadingAnchor constant:24],
        [dealerInfo.trailingAnchor constraintLessThanOrEqualToAnchor:safe.trailingAnchor constant:-24],

        [self.seatsScroll.topAnchor constraintEqualToAnchor:dealerInfo.bottomAnchor constant:16],
        [self.seatsScroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [self.seatsScroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
        [self.seatsStack.topAnchor constraintEqualToAnchor:self.seatsScroll.contentLayoutGuide.topAnchor],
        [self.seatsStack.bottomAnchor constraintEqualToAnchor:self.seatsScroll.contentLayoutGuide.bottomAnchor],
        [self.seatsStack.leadingAnchor constraintEqualToAnchor:self.seatsScroll.contentLayoutGuide.leadingAnchor],
        [self.seatsStack.trailingAnchor constraintEqualToAnchor:self.seatsScroll.contentLayoutGuide.trailingAnchor],
        [self.seatsStack.heightAnchor constraintEqualToAnchor:self.seatsScroll.frameLayoutGuide.heightAnchor],
        [self.seatsStack.widthAnchor constraintGreaterThanOrEqualToAnchor:self.seatsScroll.frameLayoutGuide.widthAnchor],

        [self.actionPanel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [self.actionPanel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [self.actionPanel.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-kChatBarReservedHeight],

        [self.betPanel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [self.betPanel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [self.betPanel.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-kChatBarReservedHeight],
        [self.betPanel.heightAnchor constraintEqualToConstant:kBetPanelHeight],
        [self.chipStack.topAnchor constraintEqualToAnchor:self.betPanel.topAnchor],
        [self.chipStack.leadingAnchor constraintEqualToAnchor:self.betPanel.leadingAnchor],
        [self.chipStack.trailingAnchor constraintEqualToAnchor:self.betPanel.trailingAnchor],
        [self.chipStack.heightAnchor constraintEqualToConstant:40],
        [self.betMinusButton.leadingAnchor constraintEqualToAnchor:self.betPanel.leadingAnchor],
        [self.betMinusButton.topAnchor constraintEqualToAnchor:self.chipStack.bottomAnchor constant:10],
        [self.betMinusButton.widthAnchor constraintEqualToConstant:56],
        [self.betPlusButton.trailingAnchor constraintEqualToAnchor:self.betPanel.trailingAnchor],
        [self.betPlusButton.centerYAnchor constraintEqualToAnchor:self.betMinusButton.centerYAnchor],
        [self.betPlusButton.widthAnchor constraintEqualToConstant:56],
        [self.betAmountLabel.centerYAnchor constraintEqualToAnchor:self.betMinusButton.centerYAnchor],
        [self.betAmountLabel.leadingAnchor constraintEqualToAnchor:self.betMinusButton.trailingAnchor constant:8],
        [self.betAmountLabel.trailingAnchor constraintEqualToAnchor:self.betPlusButton.leadingAnchor constant:-8],
        [self.placeBetButton.topAnchor constraintEqualToAnchor:self.betMinusButton.bottomAnchor constant:10],
        [self.placeBetButton.leadingAnchor constraintEqualToAnchor:self.betPanel.leadingAnchor],
        [self.placeBetButton.trailingAnchor constraintEqualToAnchor:self.betPanel.trailingAnchor],
    ]];
    // Dealer-row side margins at 999, not required: at 9+ dealer
    // cards the required card widths can exceed the safe width minus
    // these margins on narrow screens, and centerX (required, above)
    // is the constraint that must win that fight.
    NSLayoutConstraint *dealerLeading = [dealerRow.leadingAnchor constraintGreaterThanOrEqualToAnchor:safe.leadingAnchor constant:8];
    dealerLeading.priority = 999;
    dealerLeading.active = YES;
    NSLayoutConstraint *dealerTrailing = [dealerRow.trailingAnchor constraintLessThanOrEqualToAnchor:safe.trailingAnchor constant:-8];
    dealerTrailing.priority = 999;
    dealerTrailing.active = YES;
    self.betPanel.hidden = YES;
    self.actionPanel.hidden = YES;
    [self setDisplayedBalance:0];
}


#pragma mark Networking

- (void)joinTable {
    if (self.requestInFlight) return;
    self.requestInFlight = YES;
    self.statusLabel.text = NSLocalizedStringWithDefaultValue(@"BRBlackjack.Joining", nil, NSBundle.mainBundle, @"Taking a seat…", nil);
    __weak typeof(self) weakSelf = self;
    [BRBlackjackAPI performAction:@"join" params:@{ @"table_id": self.tableID } completion:^(NSDictionary *json, NSInteger status, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.requestInFlight = NO;
        if (error) {
            // A dead join (table full, hand live elsewhere...) can't be retried
            // meaningfully: tell the player and go back to the lobby.
            if (status >= 400 && status < 500) {
                [self showFatalError:error];
            } else {
                self.statusLabel.text = error;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    // The player may have left while the retry was pending:
                    // rejoining then would take a seat nobody ever leaves.
                    if (self.viewIfLoaded.window == nil) return;
                    [self joinTable];
                });
            }
            return;
        }
        self.hasJoined = YES;
        [self applyResponse:json];
    }];
}

- (void)pollNow {
    if (!self.hasJoined || self.requestInFlight || self.leaving) return;
    self.requestInFlight = YES;
    NSMutableDictionary *params = [@{ @"table_id": self.tableID } mutableCopy];
    if (self.lastVersion >= 0) params[@"since_version"] = @(self.lastVersion);
    if (self.lastLineSeq >= 0) params[@"since_line_seq"] = @(self.lastLineSeq);
    __weak typeof(self) weakSelf = self;
    [BRBlackjackAPI performAction:@"state" params:params completion:^(NSDictionary *json, NSInteger status, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.requestInFlight = NO;
        if (error) {
            // Back off while the connection is bad, then recover on its own.
            self.pollDelay = MIN(self.pollDelay * 1.6, kMaxPollBackoff);
            [self restartPollTimer];
            if (status == 0) self.timerLabel.text = error;
            if (status == 409 && json[@"view"]) [self applyResponse:json];
            return;
        }
        if (self.pollDelay != kPollInterval) { self.pollDelay = kPollInterval; [self restartPollTimer]; }
        if (![json[@"unchanged"] respondsToSelector:@selector(boolValue)] || !BRBlackjackBool(json[@"unchanged"])) {
            [self applyResponse:json];
        } else if (json[@"server_now"]) {
            [self updateClockOffsetFromServerNow:json[@"server_now"]];
        }
    }];
}

/// Sends a player action and redraws from the answer. Buttons stay disabled
/// until the answer arrives so a double-tap can't send two actions.
- (void)sendAction:(NSString *)action params:(NSDictionary *)extra {
    [self sendAction:action params:extra completion:nil];
}

- (void)sendAction:(NSString *)action params:(NSDictionary *)extra
        completion:(void (^)(NSDictionary *json, NSInteger status, NSString *error))completion {
    if (self.actionInFlight || self.leaving) return;
    self.actionInFlight = YES;
    [self refreshControls];
    NSMutableDictionary *params = [@{ @"table_id": self.tableID } mutableCopy];
    [params addEntriesFromDictionary:extra ?: @{}];
    __weak typeof(self) weakSelf = self;
    [BRBlackjackAPI performAction:action params:params completion:^(NSDictionary *json, NSInteger status, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.actionInFlight = NO;
        if (json[@"view"]) [self applyResponse:json]; // success, or a race: both carry the current table
        if (error) {
            self.statusLabel.text = error;
            [self refreshControls];
            if (status == 402) { // out of coins: refresh the shown balance from the server
                [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {}];
            }
        }
        if (completion) completion(json, status, error);
    }];
}

- (void)leaveTableSilently {
    if (self.leaving || !self.hasJoined) return;
    self.leaving = YES;
    [self stopTimers];
    // Fire and forget: the server refunds a bet placed before the deal and
    // auto-stands (still paying out) a hand already in play.
    [BRBlackjackAPI performAction:@"leave" params:@{ @"table_id": self.tableID } completion:^(NSDictionary *json, NSInteger status, NSString *error) {
        [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {}];
    }];
}

#pragma mark Applying server state

- (void)updateClockOffsetFromServerNow:(id)serverNowValue {
    NSString *text = BRBlackjackString(serverNowValue);
    NSDate *serverDate = [self dateFromServerString:text];
    if (serverDate) self.serverClockOffset = [serverDate timeIntervalSinceNow];
}

- (NSDate *)dateFromServerString:(NSString *)text {
    if (text.length == 0) return nil;
    static NSISO8601DateFormatter *withFraction, *plain;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        withFraction = [NSISO8601DateFormatter new];
        withFraction.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
        plain = [NSISO8601DateFormatter new];
    });
    return [withFraction dateFromString:text] ?: [plain dateFromString:text];
}

- (void)applyResponse:(NSDictionary *)json {
    NSDictionary *view = BRBlackjackDict(json[@"view"]);
    if (view.count == 0) return;
    NSInteger version = BRBlackjackInt(BRBlackjackDict(view[@"table"])[@"version"]);
    // Ignore a response older than what's already on screen (out-of-order replies).
    if (version < self.lastVersion) return;
    self.lastVersion = version;
    // The table only advances once the dealer finishes talking. The
    // call-outs are saved clips played locally, so there is nothing to
    // wait on but the playing itself: while the announcer is still
    // working through the previous step's calls, hold the newest state
    // here and put it on screen the moment the voice drains (see
    // applyPendingResponseIfReady). Without this the cards and the
    // win/lose reveal land mid-sentence.
    if (self.tableState.count > 0 && ![self.announcer isIdle]) {
        // Narration never crosses a phase boundary, so a phase change
        // cuts the playing call-outs instead of holding the new state
        // behind them (announceChangesFrom:to: only runs once the
        // queue has already drained, which is too late to cut anything).
        NSString *currentPhase = BRBlackjackString(BRBlackjackDict(self.tableState[@"table"])[@"phase"]);
        NSString *incomingPhase = BRBlackjackString(BRBlackjackDict(view[@"table"])[@"phase"]);
        if ([incomingPhase isEqualToString:currentPhase]) {
            self.pendingResponse = json;
            return;
        }
        [self.announcer flushQueue];
        // Any state held behind the narration just cut is older than
        // this one; applying it later would rewind the table.
        self.pendingResponse = nil;
    }
    [self applyView:view];
}

/// Puts a held state on screen once the announcer has finished playing.
- (void)applyPendingResponseIfReady {
    if (!self.pendingResponse || self.leaving) return;
    if (![self.announcer isIdle]) return;
    NSDictionary *json = self.pendingResponse;
    self.pendingResponse = nil;
    NSDictionary *view = BRBlackjackDict(json[@"view"]);
    if (view.count) [self applyView:view];
}

- (void)applyView:(NSDictionary *)view {
    NSDictionary *previousView = self.tableState;
    self.tableState = view;
    [self handleDealerLineInView:view];
    [self updateClockOffsetFromServerNow:BRBlackjackDict(view[@"table"])[@"server_now"]];

    NSString *name = BRBlackjackString(BRBlackjackDict(view[@"table"])[@"name"]);
    if (name.length) { self.tableName = name; self.title = name; }

    // Who's dealing this table (server-sent): name + avatar emoji.
    // Older servers send no host block and the defaults stay.
    NSDictionary *host = BRBlackjackDict(view[@"host"]);
    NSString *hostName = BRBlackjackString(host[@"name"]);
    if (hostName.length) {
        self.dealerNameLabel.text = hostName;
        self.dealerAvatarView.accessibilityLabel = [NSString stringWithFormat:NSLocalizedString(@"BRBlackjackTable.Dealer", nil), hostName];
    }
    NSString *hostEmoji = BRBlackjackString(host[@"emoji"]);
    if (hostEmoji.length) self.dealerAvatarFace.text = hostEmoji;

    // Play-by-play narration speaks names: make sure every seated
    // player's name clip is on its way (rendered once, server-side).
    for (NSDictionary *rawSeat in BRBlackjackArray(view[@"seats"])) {
        NSString *seatedName = BRBlackjackString(BRBlackjackDict(rawSeat)[@"display_name"]);
        if (seatedName.length) [self.announcer ensureNameClipForName:seatedName];
    }

    if (self.pendingBet == 0) [self resetPendingBet];
    [self renderTable];
    [self announceChangesFrom:previousView to:view];
    [self announceResultIfNeeded];
}

/// Shows a dealer line the first time its sequence number is seen. The first
/// response after joining only records the current number, so a line spoken
/// before this player sat down is never replayed.
- (void)handleDealerLineInView:(NSDictionary *)view {
    NSDictionary *dealer = BRBlackjackDict(view[@"dealer"]);
    id sequenceValue = dealer[@"line_seq"];
    if (![sequenceValue isKindOfClass:[NSNumber class]]) return;
    NSInteger sequence = [sequenceValue integerValue];
    if (self.lastLineSeq >= 0 && sequence > self.lastLineSeq) {
        [self dealerSaysLine:BRBlackjackString(dealer[@"line"]) audioURLString:BRBlackjackString(dealer[@"audio_url"])];
    }
    self.lastLineSeq = MAX(self.lastLineSeq, sequence);
}

- (NSDictionary *)mySeat {
    for (NSDictionary *seat in BRBlackjackArray(self.tableState[@"seats"])) {
        if (BRBlackjackBool(BRBlackjackDict(seat)[@"is_me"])) return seat;
    }
    return nil;
}

- (NSString *)phase { return BRBlackjackString(BRBlackjackDict(self.tableState[@"table"])[@"phase"]); }
#pragma mark Rendering

- (void)clearStack:(UIStackView *)stack {
    for (UIView *subview in [stack.arrangedSubviews copy]) { [stack removeArrangedSubview:subview]; [subview removeFromSuperview]; }
}

- (void)fillCardStack:(UIStackView *)stack cards:(NSArray *)cards hiddenExtra:(BOOL)hidden width:(CGFloat)width overlap:(CGFloat)overlap {
    [self fillCardStack:stack cards:cards hiddenExtra:hidden width:width overlap:overlap keyPrefix:nil orderBase:0];
}

/// keyPrefix identifies the hand (@"dealer", @"seat3h0"); orderBase orders the
/// initial deal (first cards around the table, dealer last, then second cards).
- (void)fillCardStack:(UIStackView *)stack cards:(NSArray *)cards hiddenExtra:(BOOL)hidden width:(CGFloat)width overlap:(CGFloat)overlap keyPrefix:(NSString *)keyPrefix orderBase:(NSInteger)orderBase {
    [self clearStack:stack];
    stack.spacing = -overlap;
    NSInteger index = 0;
    for (id card in cards) {
        NSInteger cardID = BRBlackjackInt(card);
        UIView *cardView = BRBlackjackCardView(cardID, width);
        [stack addArrangedSubview:cardView];
        if (keyPrefix) {
            NSString *key = [NSString stringWithFormat:@"%@:%ld:%ld", keyPrefix, (long)index, (long)cardID];
            [self noteCardKey:key view:cardView cardID:cardID width:width order:orderBase + index * 100];
        }
        index++;
    }
    if (hidden) {
        UIView *hole = BRBlackjackCardView(-1, width);
        [stack addArrangedSubview:hole];
        if (keyPrefix) {
            NSString *key = [NSString stringWithFormat:@"%@:%ld:hole", keyPrefix, (long)index];
            [self noteCardKey:key view:hole cardID:-1 width:width order:orderBase + index * 100];
        }
    }
}

- (void)noteCardKey:(NSString *)key view:(UIView *)view cardID:(NSInteger)cardID width:(CGFloat)width order:(NSInteger)order {
    [self.currentCardKeys addObject:key];
    if ([self.knownCardKeys containsObject:key]) return;
    [self.knownCardKeys addObject:key];
    if (!self.dealSeeded || UIAccessibilityIsReduceMotionEnabled()) return;
    // The hole card flipping face-up animates in place, not from the deck.
    BOOL flipInPlace = [key hasPrefix:@"dealer:1:"] && cardID >= 0 && self.prevHoleHidden;
    view.alpha = 0;
    [self.pendingDealAnimations addObject:@{ @"view": view, @"cardID": @(cardID), @"width": @(width),
                                              @"order": @(order), @"flip": @(flipInPlace) }];
}

/// Tap anywhere skips the dealing pace: clones vanish, cards land instantly.
- (void)skipDealAnimation {
    if (!self.dealAnimating) return;
    self.dealGeneration++;
    for (UIView *clone in self.dealClones) [clone removeFromSuperview];
    [self.dealClones removeAllObjects];
    for (NSDictionary *item in self.pendingDealAnimations) ((UIView *)item[@"view"]).alpha = 1;
    [self.pendingDealAnimations removeAllObjects];
    self.dealAnimating = NO;
    if (self.dealRenderDeferred) { self.dealRenderDeferred = NO; [self renderTableCards]; }
}

- (void)runPendingDealAnimations {
    if (self.pendingDealAnimations.count == 0) return;
    [self.view layoutIfNeeded];
    NSArray<NSDictionary *> *items = [self.pendingDealAnimations sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"order"] compare:b[@"order"]];
    }];
    // Keep the items in pendingDealAnimations while they fly:
    // skipDealAnimation restores alpha from that list, and clearing it
    // here left tap-to-skip with nothing to restore, so the real cards
    // stayed invisible. finishDealAnimation clears it; renders defer
    // while dealAnimating, so nothing new is noted in the meantime.
    self.dealAnimating = YES;
    NSInteger generation = ++self.dealGeneration;
    CGRect deckFrame = [self.deckView convertRect:self.deckView.bounds toView:self.view];
    __block NSInteger remaining = (NSInteger)items.count;
    NSTimeInterval stagger = items.count > 1 ? 0.17 : 0;
    [items enumerateObjectsUsingBlock:^(NSDictionary *item, NSUInteger idx, BOOL *stop) {
        UIView *target = item[@"view"];
        NSInteger cardID = [item[@"cardID"] integerValue];
        CGFloat width = [item[@"width"] doubleValue];
        BOOL flipInPlace = [item[@"flip"] boolValue];
        CGRect targetFrame = [target convertRect:target.bounds toView:self.view];
        if (CGRectIsEmpty(targetFrame)) { target.alpha = 1; if (--remaining == 0) [self finishDealAnimation:generation]; return; }
        UIView *clone = [UIView new];
        clone.frame = flipInPlace ? targetFrame : deckFrame;
        clone.layer.shadowColor = UIColor.blackColor.CGColor;
        clone.layer.shadowOpacity = .4;
        clone.layer.shadowRadius = 5;
        clone.layer.shadowOffset = CGSizeMake(2, 4);
        clone.userInteractionEnabled = NO;
        UIView *back = BRBlackjackCardView(-1, width);
        back.translatesAutoresizingMaskIntoConstraints = YES;
        back.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        back.frame = clone.bounds;
        [clone addSubview:back];
        [self.view addSubview:clone];
        [self.dealClones addObject:clone];
        NSTimeInterval delay = idx * stagger;
        void (^land)(void) = ^{
            if (generation != self.dealGeneration) return;
            target.alpha = 1;
            [clone removeFromSuperview];
            [self.dealClones removeObject:clone];
            if (--remaining == 0) [self finishDealAnimation:generation];
        };
        void (^flip)(void) = ^{
            if (generation != self.dealGeneration) return;
            if (cardID < 0) { land(); return; } // hole card lands face-down
            UIView *face = BRBlackjackCardView(cardID, width);
            face.translatesAutoresizingMaskIntoConstraints = YES;
            face.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            face.frame = clone.bounds;
            [UIView transitionWithView:clone duration:.28 options:UIViewAnimationOptionTransitionFlipFromLeft animations:^{
                [back removeFromSuperview];
                [clone addSubview:face];
            } completion:^(BOOL done) { land(); }];
        };
        if (flipInPlace) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), flip);
        } else {
            clone.transform = CGAffineTransformMakeRotation(-.12);
            [UIView animateWithDuration:.38 delay:delay options:UIViewAnimationOptionCurveEaseOut animations:^{
                clone.frame = targetFrame;
                clone.transform = CGAffineTransformIdentity;
            } completion:^(BOOL done) { flip(); }];
        }
    }];
}

- (void)finishDealAnimation:(NSInteger)generation {
    if (generation != self.dealGeneration) return;
    [self.pendingDealAnimations removeAllObjects];
    self.dealAnimating = NO;
    if (self.dealRenderDeferred) { self.dealRenderDeferred = NO; [self renderTableCards]; }
}

- (void)renderTable {
    NSDictionary *tableInfo = BRBlackjackDict(self.tableState[@"table"]);
    NSString *phase = [self phase];
    NSDictionary *mine = [self mySeat];

    // Balance. At the moment a round settles with a payout, hold the old number
    // so the chips can fly in and the count-up can play (see announceResultIfNeeded).
    NSNumber *balance = BRBlackjackDict(self.tableState[@"me"])[@"balance"];
    if ([balance isKindOfClass:[NSNumber class]]) {
        NSInteger newBalance = balance.integerValue;
        NSInteger round = BRBlackjackInt(tableInfo[@"round_no"]);
        BOOL settlingWithPayout = [phase isEqualToString:@"results"] && round != self.lastSettledRound && BRBlackjackInt(mine[@"payout"]) > 0 && self.hasShownBalance;
        if (settlingWithPayout) {
            self.pendingBalance = newBalance;
            self.holdingBalanceForPayout = YES;
        } else if (!self.holdingBalanceForPayout) {
            [self.balanceTimer invalidate];
            [self setDisplayedBalance:newBalance];
        } else {
            self.pendingBalance = newBalance;
        }
        self.hasShownBalance = YES;
    }

    [self refreshTableScale];
    [self renderTableCards];
    [self renderStatusLine];
    [self refreshControls];
}

#pragma mark Table zoom

/// Scale shared by the dealer, cards and seat panels. 1.0 is the original size.
/// It is the smaller of two limits: how wide each seat can be if every player sits
/// side by side, and how much vertical room is left between the header and the
/// bet panel. Never below kMinTableScale (the seat row scrolls instead).
/// Rounded to 5% steps so tiny layout changes don't cause constant redraws.
- (CGFloat)computeTableScale {
    CGRect safeFrame = self.view.safeAreaLayoutGuide.layoutFrame;
    if (safeFrame.size.width <= 0 || CGRectGetMaxY(self.timerLabel.frame) <= 0) return self.tableScale;
    NSInteger seatCount = MAX(1, (NSInteger)BRBlackjackArray(self.tableState[@"seats"]).count);
    CGFloat rowWidth = safeFrame.size.width - 16;
    CGFloat widthScale = (rowWidth - kSeatSpacing * (seatCount - 1)) / seatCount / kSeatWidth;
    CGFloat top = CGRectGetMaxY(self.timerLabel.frame) + 16;
    // Reserve only what the visible bottom panel actually occupies: the
    // bet panel is tall, the action row is short, and during results
    // neither is up. Reserving the bet panel's height in every phase
    // shrank the cards for the whole round.
    CGFloat panelReserve = (self.betPanel && !self.betPanel.hidden) ? kBetPanelHeight
        : (self.actionPanel && !self.actionPanel.hidden) ? kActionPanelReserveHeight : 10;
    CGFloat bottom = CGRectGetMaxY(safeFrame) - kChatBarReservedHeight - panelReserve - 10;
    CGFloat heightScale = (bottom - top) / (kDealerAreaBaseHeight + kSeatPanelHeight);
    CGFloat scale = MIN(widthScale, heightScale);
    scale = MAX(kMinTableScale, MIN(kMaxTableScale, scale));
    return floor(scale * 20.0) / 20.0;
}

/// The dealer grows a little less than the seats so his cards and avatar still fit across the screen.
- (CGFloat)dealerScale {
    return MIN(self.tableScale, kMaxDealerScale);
}

/// Recomputes the scale and resizes the fixed-size parts (avatar, dealer card row,
/// seat row height). Returns YES when the scale changed, so callers redraw cards and seats.
- (BOOL)refreshTableScale {
    CGFloat scale = [self computeTableScale];
    if (fabs(scale - self.tableScale) < 0.001) return NO;
    self.tableScale = scale;
    CGFloat dealerScale = [self dealerScale];
    CGFloat avatarSize = kDealerAvatarSize * dealerScale;
    self.dealerAvatarWidthConstraint.constant = avatarSize;
    self.dealerAvatarHeightConstraint.constant = avatarSize;
    self.dealerAvatarView.layer.cornerRadius = avatarSize / 2;
    self.dealerAvatarFace.font = [UIFont systemFontOfSize:38 * dealerScale];
    self.dealerNameLabel.font = [UIFont systemFontOfSize:12 * MIN(dealerScale, 1.3) weight:UIFontWeightBold];
    self.dealerTotalLabel.font = [UIFont systemFontOfSize:18 * dealerScale weight:UIFontWeightHeavy];
    self.dealerCardsHeightConstraint.constant = kDealerCardWidth * dealerScale * 1.4;
    // Deck stays card-sized at every table scale (see creation).
    self.seatsHeightConstraint.constant = kSeatPanelHeight * scale;
    return YES;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // Rotation, split-screen or a new player count can change the right size.
    if ([self refreshTableScale] && self.tableState.count > 0) [self renderTableCards];
}

/// Draws the dealer's hand and every seat at the current scale.
- (void)renderTableCards {
    // While cards are flying, hold the felt still; the newest state renders
    // when the deal lands (or instantly on tap-skip).
    if (self.dealAnimating) { self.dealRenderDeferred = YES; return; }
    NSDictionary *tableInfo = BRBlackjackDict(self.tableState[@"table"]);
    NSInteger round = BRBlackjackInt(tableInfo[@"round_no"]);
    if (self.dealSeeded && round != self.dealRound) {
        [self.knownCardKeys removeAllObjects];
        [self.prevSplitSeats removeAllObjects];
        self.prevHoleHidden = NO;
    }
    self.dealRound = round;
    [self.currentCardKeys removeAllObjects];
    // A split moves the second card to hand 2 — that card slides, it is not
    // dealt again, so pre-mark it known; only the new card to hand 1 flies.
    for (NSDictionary *seat in BRBlackjackArray(self.tableState[@"seats"])) {
        NSDictionary *second = BRBlackjackDict(seat[@"hand2"]);
        NSNumber *seatNo = @(BRBlackjackInt(seat[@"seat_no"]));
        if (second.count > 0 && ![self.prevSplitSeats containsObject:seatNo]) {
            [self.prevSplitSeats addObject:seatNo];
            NSArray *moved = BRBlackjackArray(second[@"cards"]);
            if (moved.count > 0) {
                [self.knownCardKeys addObject:[NSString stringWithFormat:@"seat%ldh1:0:%ld",
                    (long)seatNo.integerValue, (long)BRBlackjackInt(moved[0])]];
            }
        }
    }
    NSDictionary *dealer = BRBlackjackDict(self.tableState[@"dealer"]);
    CGFloat dealerScale = [self dealerScale];

    // Dealer. With many cards the overlap grows so the hand never runs off screen.
    NSArray *dealerCards = BRBlackjackArray(dealer[@"cards"]);
    BOOL holeHidden = BRBlackjackBool(dealer[@"hole_hidden"]);
    CGFloat dealerCardWidth = kDealerCardWidth * dealerScale;
    CGFloat overlap = 12 * dealerScale;
    NSInteger shownCards = (NSInteger)dealerCards.count + (holeHidden ? 1 : 0);
    CGFloat roomForCards = self.view.safeAreaLayoutGuide.layoutFrame.size.width - 16 - kDealerAvatarSize * dealerScale - 16 - (kDeckCardWidth + 6) - 16;
    if (shownCards > 1 && roomForCards > dealerCardWidth) {
        CGFloat fittingStep = (roomForCards - dealerCardWidth) / (shownCards - 1);
        overlap = MIN(dealerCardWidth * 0.75, MAX(overlap, dealerCardWidth - fittingStep));
    }
    [self fillCardStack:self.dealerCardsStack cards:dealerCards hiddenExtra:holeHidden width:dealerCardWidth overlap:overlap keyPrefix:@"dealer" orderBase:90];
    id dealerTotal = dealer[@"total"];
    self.dealerTotalLabel.text = [dealerTotal isKindOfClass:[NSNumber class]] ? [NSString stringWithFormat:@"%@", dealerTotal] : @"";

    // Seats, centered when they fit and scrollable when they don't
    [self clearStack:self.seatsStack];
    self.mySeatView = nil;
    NSInteger activeSeat = [tableInfo[@"active_seat"] isKindOfClass:[NSNumber class]] ? BRBlackjackInt(tableInfo[@"active_seat"]) : -1;
    UIView *leadingSpacer = [UIView new];
    UIView *trailingSpacer = [UIView new];
    [self.seatsStack addArrangedSubview:leadingSpacer];
    for (NSDictionary *seat in BRBlackjackArray(self.tableState[@"seats"])) {
        [self.seatsStack addArrangedSubview:[self viewForSeat:BRBlackjackDict(seat) active:BRBlackjackInt(seat[@"seat_no"]) == activeSeat]];
    }
    [self.seatsStack addArrangedSubview:trailingSpacer];
    [leadingSpacer.widthAnchor constraintEqualToAnchor:trailingSpacer.widthAnchor].active = YES;
    self.prevHoleHidden = holeHidden;
    // Forget cards no longer on the felt (split moves, cleared rounds) so a
    // later card landing in the same slot still deals in.
    self.knownCardKeys = [self.currentCardKeys mutableCopy];
    if (!self.dealSeeded) self.dealSeeded = YES;
    [self runPendingDealAnimations];
}

/// Seat total stake: both hands after a split, otherwise the single bet.
- (NSInteger)totalBetForSeat:(NSDictionary *)seat {
    id total = seat[@"total_bet"];
    return [total isKindOfClass:[NSNumber class]] ? [total integerValue] : BRBlackjackInt(seat[@"bet"]);
}

- (NSString *)shortResultWord:(NSString *)result {
    if ([result isEqualToString:@"blackjack"]) return @"Blackjack";
    if ([result isEqualToString:@"win"]) return @"Win";
    if ([result isEqualToString:@"push"]) return @"Push";
    if ([result isEqualToString:@"bust"]) return @"Bust";
    if ([result isEqualToString:@"lose"]) return @"Lose";
    return @"";
}

/// One hand: its cards and a summary line (total, stake, result). Works for a
/// seat dictionary (first hand) and for seat["hand2"] because they share key names.
- (UIView *)handBlockForHand:(NSDictionary *)hand cardWidth:(CGFloat)cardWidth marker:(BOOL)marker showResult:(BOOL)showResult keyPrefix:(NSString *)keyPrefix orderBase:(NSInteger)orderBase {
    NSArray *cards = BRBlackjackArray(hand[@"cards"]);
    UIStackView *cardStack = [UIStackView new];
    cardStack.translatesAutoresizingMaskIntoConstraints = NO;
    cardStack.alignment = UIStackViewAlignmentCenter;
    [self fillCardStack:cardStack cards:cards hiddenExtra:NO width:cardWidth overlap:cards.count > 5 ? cardWidth * 0.65 : (cards.count > 3 ? cardWidth * 0.5 : cardWidth * 0.2) keyPrefix:keyPrefix orderBase:orderBase];
    UIView *cardHolder = [UIView new];
    cardHolder.translatesAutoresizingMaskIntoConstraints = NO;
    [cardHolder addSubview:cardStack];
    [NSLayoutConstraint activateConstraints:@[
        [cardStack.centerXAnchor constraintEqualToAnchor:cardHolder.centerXAnchor],
        [cardStack.topAnchor constraintEqualToAnchor:cardHolder.topAnchor],
        [cardStack.bottomAnchor constraintEqualToAnchor:cardHolder.bottomAnchor],
        [cardStack.leadingAnchor constraintGreaterThanOrEqualToAnchor:cardHolder.leadingAnchor],
        [cardStack.trailingAnchor constraintLessThanOrEqualToAnchor:cardHolder.trailingAnchor],
        [cardHolder.heightAnchor constraintEqualToConstant:cardWidth * 1.4],
    ]];

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    id totalValue = hand[@"total"];
    if ([totalValue isKindOfClass:[NSNumber class]]) {
        BOOL soft = BRBlackjackBool(hand[@"soft"]) && BRBlackjackInt(totalValue) < 21;
        [parts addObject:soft ? [NSString stringWithFormat:@"soft %@", totalValue] : [NSString stringWithFormat:@"%@", totalValue]];
    }
    NSInteger bet = BRBlackjackInt(hand[@"bet"]);
    if (bet > 0) [parts addObject:[NSString stringWithFormat:@"🪙%ld%@", (long)bet, BRBlackjackBool(hand[@"doubled"]) ? @"×2" : @""]];
    if (showResult) {
        NSString *word = [self shortResultWord:BRBlackjackString(hand[@"result"])];
        if (word.length) [parts addObject:word];
    }
    UILabel *summary = [self labelWithSize:(cardWidth > kSplitCardWidth * self.tableScale ? 15 : 13) * self.tableScale weight:UIFontWeightHeavy color:UIColor.whiteColor];
    summary.textAlignment = NSTextAlignmentCenter;
    summary.text = [(marker ? @"▶ " : @"") stringByAppendingString:[parts componentsJoinedByString:@" · "]];

    UIStackView *block = [[UIStackView alloc] initWithArrangedSubviews:@[cardHolder, summary]];
    block.translatesAutoresizingMaskIntoConstraints = NO;
    block.axis = UILayoutConstraintAxisVertical;
    block.spacing = 5;
    return block;
}

- (UIView *)viewForSeat:(NSDictionary *)seat active:(BOOL)active {
    BOOL mine = BRBlackjackBool(seat[@"is_me"]);
    UIColor *gold = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithWhite:0 alpha:.28];
    card.layer.cornerRadius = 12;
    card.layer.borderWidth = (active || mine) ? 2 : 0;
    card.layer.borderColor = (active ? [UIColor colorWithRed:.3 green:.95 blue:.5 alpha:1] : gold).CGColor;
    CGFloat scale = self.tableScale;
    [card.widthAnchor constraintEqualToConstant:kSeatWidth * scale].active = YES;
    if (mine) self.mySeatView = card;

    UILabel *name = [self labelWithSize:14 * scale weight:UIFontWeightBold color:mine ? gold : UIColor.whiteColor];
    NSInteger seatNumber = BRBlackjackInt(seat[@"seat_no"]) + 1; // spoken and shown as "seat N"
    name.text = mine ? [NSString stringWithFormat:@"%@ · %ld", NSLocalizedStringWithDefaultValue(@"BRBlackjack.You", nil, NSBundle.mainBundle, @"You", nil), (long)seatNumber]
                     : [NSString stringWithFormat:@"%ld · %@", (long)seatNumber, BRBlackjackString(seat[@"display_name"])];
    name.adjustsFontSizeToFitWidth = YES;
    name.minimumScaleFactor = 0.7;
    name.textAlignment = NSTextAlignmentCenter;

    NSDictionary *secondHand = BRBlackjackDict(seat[@"hand2"]);
    BOOL split = secondHand.count > 0;
    NSInteger activeHand = BRBlackjackInt(seat[@"active_hand"]);
    NSString *phase = [self phase];
    BOOL settled = [phase isEqualToString:@"results"];

    NSMutableArray<UIView *> *rows = [NSMutableArray arrayWithObject:name];
    if (split) {
        NSInteger seatNo = BRBlackjackInt(seat[@"seat_no"]);
        [rows addObject:[self handBlockForHand:seat cardWidth:kSplitCardWidth * scale marker:active && activeHand == 0 showResult:settled keyPrefix:[NSString stringWithFormat:@"seat%ldh0", (long)seatNo] orderBase:seatNo]];
        [rows addObject:[self handBlockForHand:secondHand cardWidth:kSplitCardWidth * scale marker:active && activeHand == 1 showResult:settled keyPrefix:[NSString stringWithFormat:@"seat%ldh1", (long)seatNo] orderBase:seatNo]];
    } else {
        NSInteger seatNo = BRBlackjackInt(seat[@"seat_no"]);
        [rows addObject:[self handBlockForHand:seat cardWidth:kSeatCardWidth * scale marker:NO showResult:NO keyPrefix:[NSString stringWithFormat:@"seat%ldh0", (long)seatNo] orderBase:seatNo]];
    }

    UILabel *result = [self labelWithSize:14 * scale weight:UIFontWeightHeavy color:UIColor.whiteColor];
    result.textAlignment = NSTextAlignmentCenter;
    result.adjustsFontSizeToFitWidth = YES;
    result.minimumScaleFactor = 0.7;
    result.text = [self resultTextForSeat:seat];
    NSInteger net = BRBlackjackInt(seat[@"payout"]) - [self totalBetForSeat:seat];
    NSString *resultKey = BRBlackjackString(seat[@"result"]);
    BOOL positive = split ? net > 0 : ([resultKey isEqualToString:@"win"] || [resultKey isEqualToString:@"blackjack"]);
    BOOL negative = split ? net < 0 : ([resultKey isEqualToString:@"lose"] || [resultKey isEqualToString:@"bust"]);
    if (positive) result.textColor = [UIColor colorWithRed:.45 green:1 blue:.55 alpha:1];
    else if (negative) result.textColor = [UIColor colorWithRed:1 green:.5 blue:.5 alpha:1];
    [rows addObject:result];

    UIStackView *column = [[UIStackView alloc] initWithArrangedSubviews:rows];
    column.translatesAutoresizingMaskIntoConstraints = NO;
    column.axis = UILayoutConstraintAxisVertical;
    column.spacing = 6;
    [card addSubview:column];
    [NSLayoutConstraint activateConstraints:@[
        [column.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
        [column.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
        [column.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:8],
        [column.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-8],
    ]];
    card.isAccessibilityElement = YES;
    card.accessibilityLabel = [NSString stringWithFormat:NSLocalizedString(@"BRBlackjackTable.StakeLd", nil), name.text,
        split ? @"two hands, " : @"", [self resultTextForSeat:seat], (long)[self totalBetForSeat:seat]];
    return card;
}

- (NSString *)resultTextForSeat:(NSDictionary *)seat {
    NSString *result = BRBlackjackString(seat[@"result"]);
    NSInteger payout = BRBlackjackInt(seat[@"payout"]);
    NSInteger stake = [self totalBetForSeat:seat];
    BOOL split = BRBlackjackDict(seat[@"hand2"]).count > 0;
    if (result.length > 0 && split) {
        NSInteger net = payout - stake;
        if (net > 0) return [NSString stringWithFormat:@"Split +%ld", (long)net];
        if (net < 0) return [NSString stringWithFormat:@"Split −%ld", (long)-net];
        return @"Split · even";
    }
    if ([result isEqualToString:@"blackjack"]) return [NSString stringWithFormat:@"Blackjack +%ld", (long)(payout - stake)];
    if ([result isEqualToString:@"win"]) return [NSString stringWithFormat:@"Win +%ld", (long)(payout - stake)];
    if ([result isEqualToString:@"push"]) return @"Push";
    if ([result isEqualToString:@"bust"]) return @"Bust";
    if ([result isEqualToString:@"lose"]) return @"Lose";
    NSString *status = BRBlackjackString(seat[@"status"]);
    if ([status isEqualToString:@"stood"]) return @"Stand";
    if (BRBlackjackBool(seat[@"leaving"])) return @"Leaving";
    return @"";
}

- (BOOL)isMyTurn {
    NSDictionary *tableInfo = BRBlackjackDict(self.tableState[@"table"]);
    NSDictionary *mine = [self mySeat];
    id active = tableInfo[@"active_seat"];
    return mine && [[self phase] isEqualToString:@"playing"] && [active isKindOfClass:[NSNumber class]]
        && BRBlackjackInt(active) == BRBlackjackInt(mine[@"seat_no"]);
}

- (void)renderStatusLine {
    NSString *phase = [self phase];
    NSDictionary *mine = [self mySeat];
    NSString *text = @"";
    if (!mine) {
        text = NSLocalizedStringWithDefaultValue(@"BRBlackjack.Spectating", nil, NSBundle.mainBundle, @"Watching — a seat will open next round.", nil);
    } else if ([phase isEqualToString:@"idle"]) {
        text = NSLocalizedStringWithDefaultValue(@"BRBlackjack.Idle", nil, NSBundle.mainBundle, @"Place a bet to start a round.", nil);
    } else if ([phase isEqualToString:@"betting"]) {
        text = BRBlackjackInt(mine[@"bet"]) > 0
            ? NSLocalizedStringWithDefaultValue(@"BRBlackjack.BetPlaced", nil, NSBundle.mainBundle, @"Bet placed. Waiting for the deal…", nil)
            : NSLocalizedStringWithDefaultValue(@"BRBlackjack.Betting", nil, NSBundle.mainBundle, @"Place your bet!", nil);
    } else if ([phase isEqualToString:@"playing"]) {
        BOOL splitHand = BRBlackjackDict(mine[@"hand2"]).count > 0;
        text = [self isMyTurn]
            ? (splitHand ? [NSString stringWithFormat:NSLocalizedStringWithDefaultValue(@"BRBlackjack.YourTurnHand", nil, NSBundle.mainBundle, @"Your turn — hand %ld of 2", nil), (long)BRBlackjackInt(mine[@"active_hand"]) + 1]
                         : NSLocalizedStringWithDefaultValue(@"BRBlackjack.YourTurn", nil, NSBundle.mainBundle, @"Your turn", nil))
            : (BRBlackjackInt(mine[@"bet"]) > 0
               ? NSLocalizedStringWithDefaultValue(@"BRBlackjack.WaitTurn", nil, NSBundle.mainBundle, @"Waiting for other players…", nil)
               : NSLocalizedStringWithDefaultValue(@"BRBlackjack.SittingOut", nil, NSBundle.mainBundle, @"Sitting this round out.", nil));
    } else if ([phase isEqualToString:@"results"]) {
        text = [self resultTextForSeat:mine];
        if (text.length == 0) text = NSLocalizedStringWithDefaultValue(@"BRBlackjack.RoundOver", nil, NSBundle.mainBundle, @"Round over.", nil);
    }
    self.statusLabel.text = text;
    [self updateCountdown];
}


- (void)refreshControls {
    NSString *phase = [self phase];
    NSDictionary *mine = [self mySeat];
    NSDictionary *tableInfo = BRBlackjackDict(self.tableState[@"table"]);
    NSInteger balance = BRBlackjackInt(BRBlackjackDict(self.tableState[@"me"])[@"balance"]);
    BOOL canBet = mine && BRBlackjackInt(mine[@"bet"]) == 0 && ([phase isEqualToString:@"idle"] || [phase isEqualToString:@"betting"]) && !BRBlackjackBool(mine[@"leaving"]);
    BOOL myTurn = [self isMyTurn];

    self.betPanel.hidden = !canBet;
    self.actionPanel.hidden = !myTurn;
    // The visible panel sets the scale's bottom reserve, so a phase
    // change can mean a bigger table: re-measure and redraw now rather
    // than waiting for the next layout pass.
    if ([self refreshTableScale] && self.tableState.count > 0) [self renderTableCards];

    if (canBet) {
        [self rebuildChipsForTable:tableInfo];
        self.betAmountLabel.text = [NSString stringWithFormat:@"🪙 %ld", (long)self.pendingBet];
        BOOL affordable = self.pendingBet <= balance;
        self.placeBetButton.enabled = !self.actionInFlight && affordable && self.pendingBet > 0;
        self.placeBetButton.alpha = self.placeBetButton.enabled ? 1 : 0.5;
        [self.placeBetButton setTitle:affordable ? NSLocalizedStringWithDefaultValue(@"BRBlackjack.PlaceBet", nil, NSBundle.mainBundle, @"Place bet", nil)
                                                 : NSLocalizedStringWithDefaultValue(@"BRBlackjack.NotEnough", nil, NSBundle.mainBundle, @"Not enough coins", nil)
                             forState:UIControlStateNormal];
        self.betMinusButton.enabled = !self.actionInFlight && self.pendingBet > [self minBet];
        self.betPlusButton.enabled = !self.actionInFlight && self.pendingBet < MIN([self maxBet], MAX(balance, [self minBet]));
    }
    if (myTurn) {
        // The server decides what is legal (double needs two cards and coins,
        // split needs a pair and coins); we only mirror its answer.
        NSDictionary *actions = BRBlackjackDict(mine[@"actions"]);
        self.hitButton.enabled = !self.actionInFlight && BRBlackjackBool(actions[@"hit"]);
        self.standButton.enabled = !self.actionInFlight && BRBlackjackBool(actions[@"stand"]);
        self.doubleButton.enabled = !self.actionInFlight && BRBlackjackBool(actions[@"double"]);
        self.splitButton.hidden = !BRBlackjackBool(actions[@"split"]);
        self.splitButton.enabled = !self.actionInFlight && BRBlackjackBool(actions[@"split"]);
        for (UIButton *button in @[self.hitButton, self.standButton, self.doubleButton, self.splitButton]) button.alpha = button.enabled ? 1 : 0.5;
    }
}

#pragma mark Bet helpers

- (NSInteger)minBet { return MAX(1, BRBlackjackInt(BRBlackjackDict(self.tableState[@"table"])[@"min_bet"])); }
- (NSInteger)maxBet { return MAX([self minBet], BRBlackjackInt(BRBlackjackDict(self.tableState[@"table"])[@"max_bet"])); }
- (NSInteger)betStep { return MAX(1, BRBlackjackInt(BRBlackjackDict(self.tableState[@"table"])[@"bet_step"])); }
- (NSInteger)betIncrement { return MAX([self betStep], ([self minBet] / [self betStep]) * [self betStep]); }

/// Snaps an amount into the table's min/max and onto its bet step grid.
- (NSInteger)snappedBet:(NSInteger)amount {
    NSInteger step = [self betStep];
    NSInteger snapped = (amount / step) * step;
    return MAX([self minBet], MIN([self maxBet], snapped));
}

/// The bet panel opens on the most recent bet actually placed (persisted
/// across hands and sessions), snapped to this table's min/max/step and
/// clamped to the current balance. First visit (nothing stored) opens on
/// the table minimum. Placing a smaller bet overwrites the stored amount,
/// so lowering the bet is how the remembered amount is cleared.
- (void)resetPendingBet {
    NSInteger balance = BRBlackjackInt(BRBlackjackDict(self.tableState[@"me"])[@"balance"]);
    NSInteger lastBet = [[NSUserDefaults standardUserDefaults] integerForKey:kLastBetKey];
    self.pendingBet = [self snappedBet:lastBet > 0 ? lastBet : [self minBet]];
    if (balance > 0 && balance < self.pendingBet) {
        // Clamp to what the balance covers, on the step grid; if the
        // balance can't cover even the minimum, keep the minimum so the
        // panel shows the real entry price with Place bet disabled.
        self.pendingBet = balance >= [self minBet] ? [self snappedBet:balance] : [self minBet];
    }
}

- (void)rebuildChipsForTable:(NSDictionary *)tableInfo {
    NSInteger minBet = [self minBet], maxBet = [self maxBet];
    NSMutableOrderedSet<NSNumber *> *values = [NSMutableOrderedSet orderedSet];
    for (NSNumber *fraction in @[@0, @0.1, @0.25, @1]) {
        NSInteger value = fraction.doubleValue == 0 ? minBet : [self snappedBet:(NSInteger)(maxBet * fraction.doubleValue)];
        [values addObject:@(value)];
    }
    NSString *signature = [[values.array valueForKey:@"stringValue"] componentsJoinedByString:@","];
    if ([signature isEqualToString:self.chipStack.accessibilityIdentifier ?: @""]) return;
    self.chipStack.accessibilityIdentifier = signature;
    [self clearStack:self.chipStack];
    for (NSNumber *value in values) {
        UIButton *chip = [self pillButtonWithTitle:[NSString stringWithFormat:@"%@", value] color:[UIColor colorWithRed:.45 green:.12 blue:.55 alpha:1] action:@selector(chipTapped:)];
        chip.tag = value.integerValue;
        chip.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightHeavy];
        [self.chipStack addArrangedSubview:chip];
    }
}

- (void)chipTapped:(UIButton *)chip { self.pendingBet = [self snappedBet:chip.tag]; [self refreshControls]; }
- (void)betMinusTapped { self.pendingBet = [self snappedBet:self.pendingBet - [self betIncrement]]; [self refreshControls]; }
- (void)betPlusTapped { self.pendingBet = [self snappedBet:self.pendingBet + [self betIncrement]]; [self refreshControls]; }

#pragma mark Actions

- (void)placeBetTapped {
    NSInteger amount = self.pendingBet;
    [self sendAction:@"bet" params:@{ @"amount": @(amount) }
          completion:^(NSDictionary *json, NSInteger status, NSString *error) {
        // Remember the bet only once the server's returned state
        // confirms it was placed; a rejected bet must not become
        // the amount the panel opens on next hand.
        NSDictionary *view = BRBlackjackDict(json[@"view"]);
        for (NSDictionary *rawSeat in BRBlackjackArray(view[@"seats"])) {
            NSDictionary *seat = BRBlackjackDict(rawSeat);
            if (BRBlackjackBool(seat[@"is_me"]) && BRBlackjackInt(seat[@"bet"]) == amount) {
                [[NSUserDefaults standardUserDefaults] setInteger:amount forKey:kLastBetKey];
                break;
            }
        }
    }];
}

- (void)hitTapped { [self guardedAction:@"hit"]; }
- (void)standTapped { [self guardedAction:@"stand"]; }
- (void)doubleTapped { [self guardedAction:@"double"]; }
- (void)splitTapped { [self guardedAction:@"split"]; }

/// Common-sense check: plays that are textbook blunders (doubling a hard
/// 12 or more, hitting a hard 17 or more, standing on 11 or less, splitting
/// 10s or 5s) get one confirmation before they go to the server. Soft hands
/// are exempt: doubling a soft 20 against a weak dealer is a real play.
- (void)guardedAction:(NSString *)action {
    NSString *warning = [self senselessPlayWarningForAction:action];
    if (!warning) { [self sendAction:action params:@{ @"expected_version": @(self.lastVersion) }]; return; }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedStringWithDefaultValue(@"BRBlackjack.GuardTitle", nil, NSBundle.mainBundle, @"Are you sure?", nil)
        message:warning preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringWithDefaultValue(@"BRBlackjack.GuardAnyway", nil, NSBundle.mainBundle, @"Do it anyway", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *alertAction) {
        [self sendAction:action params:@{ @"expected_version": @(self.lastVersion) }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSString *)senselessPlayWarningForAction:(NSString *)action {
    NSDictionary *mine = [self mySeat];
    if (!mine) return nil;
    NSDictionary *hand = mine;
    NSDictionary *second = BRBlackjackDict(mine[@"hand2"]);
    if (second.count && BRBlackjackInt(mine[@"active_hand"]) == 1) hand = second;
    id totalValue = hand[@"total"];
    if (![totalValue isKindOfClass:[NSNumber class]]) return nil;
    NSInteger total = [totalValue integerValue];
    BOOL soft = BRBlackjackBool(hand[@"soft"]);
    if ([action isEqualToString:@"double"] && !soft && total >= 12) {
        return total >= 20
            ? [NSString stringWithFormat:NSLocalizedStringWithDefaultValue(@"BRBlackjack.GuardDouble20", nil, NSBundle.mainBundle, @"Double down on hard %ld? Only an ace helps \u2014 every other card busts you.", nil), (long)total]
            : [NSString stringWithFormat:NSLocalizedStringWithDefaultValue(@"BRBlackjack.GuardDouble", nil, NSBundle.mainBundle, @"Double down on hard %ld? That busts with most of the deck.", nil), (long)total];
    }
    if ([action isEqualToString:@"hit"] && !soft && total >= 17) {
        return [NSString stringWithFormat:NSLocalizedStringWithDefaultValue(@"BRBlackjack.GuardHit", nil, NSBundle.mainBundle, @"Hit on hard %ld? Almost any card busts you.", nil), (long)total];
    }
    if ([action isEqualToString:@"stand"] && !soft && total <= 11) {
        return [NSString stringWithFormat:NSLocalizedStringWithDefaultValue(@"BRBlackjack.GuardStand", nil, NSBundle.mainBundle, @"Stand on %ld? You can't bust by hitting \u2014 the card is free.", nil), (long)total];
    }
    if ([action isEqualToString:@"split"]) {
        NSArray *cards = BRBlackjackArray(hand[@"cards"]);
        if (cards.count == 2) {
            NSInteger r0 = BRBlackjackInt(cards[0]) % 13, r1 = BRBlackjackInt(cards[1]) % 13;
            if (r0 >= 9 && r1 >= 9) return NSLocalizedStringWithDefaultValue(@"BRBlackjack.GuardSplit20", nil, NSBundle.mainBundle, @"Split a made 20? That's one of the best hands in the game \u2014 splitting it throws it away.", nil);
            if (r0 == 4 && r1 == 4) return NSLocalizedStringWithDefaultValue(@"BRBlackjack.GuardSplit5s", nil, NSBundle.mainBundle, @"Split 5s? Played as a 10 this is a strong hand \u2014 splitting makes two weak ones.", nil);
        }
    }
    return nil;
}

- (void)leaveTapped {
    NSDictionary *mine = [self mySeat];
    NSString *phase = [self phase];
    BOOL handLive = BRBlackjackInt(mine[@"bet"]) > 0 && [phase isEqualToString:@"playing"];
    void (^leave)(void) = ^{
        [self leaveTableSilently];
        if (self.navigationController && self.navigationController.viewControllers.firstObject != self) [self.navigationController popViewControllerAnimated:YES];
        else [self dismissViewControllerAnimated:YES completion:nil];
    };
    if (!handLive) { leave(); return; }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedStringWithDefaultValue(@"BRBlackjack.LeaveTitle", nil, NSBundle.mainBundle, @"Leave mid-hand?", nil)
        message:NSLocalizedStringWithDefaultValue(@"BRBlackjack.LeaveMessage", nil, NSBundle.mainBundle, @"Your hand will stand automatically and still be paid out if it wins.", nil)
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringWithDefaultValue(@"BRBlackjack.Leave", nil, NSBundle.mainBundle, @"Leave", nil) style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) { leave(); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showFatalError:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedStringWithDefaultValue(@"BRBlackjack.CantJoin", nil, NSBundle.mainBundle, @"Can't join table", nil)
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"OK", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        self.leaving = YES; // nothing to release server-side
        [self.navigationController popViewControllerAnimated:YES];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark Results feedback

- (void)announceResultIfNeeded {
    if (![[self phase] isEqualToString:@"results"]) return;
    NSInteger round = BRBlackjackInt(BRBlackjackDict(self.tableState[@"table"])[@"round_no"]);
    if (round == self.lastSettledRound) return;
    self.lastSettledRound = round;
    [EZRewardsManager.shared syncSoon];   // rewards: count this round and roll its item drop on the server
    NSDictionary *mine = [self mySeat];
    NSString *result = BRBlackjackString(mine[@"result"]);
    if (result.length == 0) { [self releaseBalanceHold]; return; }
    // Judge by money, not by the first hand's label, so splits and doubles feel right.
    NSInteger payout = BRBlackjackInt(mine[@"payout"]);
    NSInteger stake = [self totalBetForSeat:mine];
    UINotificationFeedbackGenerator *haptics = [UINotificationFeedbackGenerator new];
    if (payout > stake) [haptics notificationOccurred:UINotificationFeedbackTypeSuccess];
    else if (payout < stake) [haptics notificationOccurred:UINotificationFeedbackTypeError];
    // Keep the shared balance (picker, slots, usage log) in step with the table.
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger balance) {}];
    [self resetPendingBet];

    // Payout: chips fly from the player's seat into the balance, then the number counts up.
    if (self.holdingBalanceForPayout && self.mySeatView) {
        NSInteger chipCount = [result isEqualToString:@"blackjack"] ? 12 : (payout > stake ? 8 : 4);
        __weak typeof(self) weakSelf = self;
        [self flyChipsFromView:self.mySeatView toView:self.balancePill count:chipCount completion:^{ [weakSelf releaseBalanceHold]; }];
        // Safety net: never leave the balance frozen if an animation is interrupted.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf releaseBalanceHold]; });
    } else {
        [self releaseBalanceHold];
    }
}

#pragma mark Balance display and payout animation

- (void)setDisplayedBalance:(NSInteger)balance {
    _displayedBalance = balance;
    static NSNumberFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ formatter = [NSNumberFormatter new]; formatter.numberStyle = NSNumberFormatterDecimalStyle; });
    self.balanceLabel.text = [NSString stringWithFormat:@"🪙 %@", [formatter stringFromNumber:@(balance)]];
    self.balancePill.accessibilityValue = [formatter stringFromNumber:@(balance)];
}

/// Ends the "hold" set when a payout round settles and counts the displayed
/// balance up to the real one. Safe to call more than once.
- (void)releaseBalanceHold {
    if (!self.holdingBalanceForPayout) return;
    self.holdingBalanceForPayout = NO;
    [self countBalanceTo:self.pendingBalance];
}

- (void)countBalanceTo:(NSInteger)target {
    [self.balanceTimer invalidate];
    self.balanceTimer = nil;
    if (UIAccessibilityIsReduceMotionEnabled() || target == self.displayedBalance) { [self setDisplayedBalance:target]; return; }
    self.countFrom = self.displayedBalance;
    self.countTo = target;
    self.countStart = CACurrentMediaTime();
    self.balanceTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 60.0 target:self selector:@selector(balanceCountTick) userInfo:nil repeats:YES];
}

- (void)balanceCountTick {
    const NSTimeInterval duration = 0.7;
    double progress = MIN(1.0, (CACurrentMediaTime() - self.countStart) / duration);
    double eased = 1.0 - pow(1.0 - progress, 3.0);
    [self setDisplayedBalance:(NSInteger)llround(self.countFrom + (self.countTo - self.countFrom) * eased)];
    if (progress >= 1.0) { [self.balanceTimer invalidate]; self.balanceTimer = nil; [self setDisplayedBalance:self.countTo]; }
}

- (void)pulseBalancePill {
    [UIView animateWithDuration:0.12 animations:^{ self.balancePill.transform = CGAffineTransformMakeScale(1.1, 1.1); }
                     completion:^(BOOL finished) {
        [UIView animateWithDuration:0.18 delay:0 usingSpringWithDamping:0.6 initialSpringVelocity:0 options:0
                         animations:^{ self.balancePill.transform = CGAffineTransformIdentity; } completion:nil];
    }];
}

/// Flies `count` coin emoji along curved paths from one view to another, one
/// after another, pulsing the target as each lands. Respects Reduce Motion.
- (void)flyChipsFromView:(UIView *)source toView:(UIView *)target count:(NSInteger)count completion:(void (^)(void))completion {
    if (UIAccessibilityIsReduceMotionEnabled() || !source.window || !target.window || count <= 0) { completion(); return; }
    CGPoint start = [self.view convertPoint:CGPointMake(CGRectGetMidX(source.bounds), CGRectGetMidY(source.bounds)) fromView:source];
    CGPoint end = [self.view convertPoint:CGPointMake(CGRectGetMidX(target.bounds), CGRectGetMidY(target.bounds)) fromView:target];
    __block NSInteger landed = 0;
    for (NSInteger i = 0; i < count; i++) {
        UILabel *chip = [UILabel new];
        chip.text = @"🪙";
        chip.font = [UIFont systemFontOfSize:30];
        [chip sizeToFit];
        chip.center = start;
        chip.alpha = 0;
        chip.userInteractionEnabled = NO;
        [self.view addSubview:chip];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.07 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIBezierPath *path = [UIBezierPath bezierPath];
            [path moveToPoint:start];
            CGPoint control = CGPointMake((start.x + end.x) / 2.0 + ((CGFloat)arc4random_uniform(100) - 50),
                                          MIN(start.y, end.y) - 60 - (CGFloat)arc4random_uniform(50));
            [path addQuadCurveToPoint:end controlPoint:control];
            CAKeyframeAnimation *move = [CAKeyframeAnimation animationWithKeyPath:@"position"];
            move.path = path.CGPath;
            move.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
            CABasicAnimation *shrink = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
            shrink.fromValue = @1.0;
            shrink.toValue = @0.55;
            CAAnimationGroup *group = [CAAnimationGroup animation];
            group.animations = @[move, shrink];
            group.duration = 0.75;
            chip.alpha = 1;
            [CATransaction begin];
            [CATransaction setCompletionBlock:^{
                [chip removeFromSuperview];
                landed++;
                [self pulseBalancePill];
                if (landed == count) completion();
            }];
            chip.layer.position = end; // final model value so the chip doesn't snap back
            [chip.layer addAnimation:group forKey:@"fly"];
            [CATransaction commit];
        });
    }
}

#pragma mark Dealer voice and speech bubble

- (void)updateVoiceButton {
    [self.voiceButton setTitle:self.dealerVoiceMuted ? @"🔇" : @"🔊" forState:UIControlStateNormal];
    self.voiceButton.accessibilityLabel = self.dealerVoiceMuted ? NSLocalizedString(@"BRBlackjackTable.UnmuteDealerVoice", nil) : NSLocalizedString(@"BRBlackjackTable.MuteDealerVoice", nil);
}

- (void)toggleDealerVoice {
    self.dealerVoiceMuted = !self.dealerVoiceMuted;
    [[NSUserDefaults standardUserDefaults] setBool:self.dealerVoiceMuted forKey:kDealerVoiceMutedKey];
    self.announcer.voiceEnabled = !self.dealerVoiceMuted && BRSlotSoundEnabled();
    if (self.dealerVoiceMuted) [self stopDealerAudio];
    [self updateVoiceButton];
}

- (void)stopDealerAudio {
    [self.dealerAudioPlayer stop];
    self.dealerAudioPlayer = nil;
    [self setDealerTalking:NO];
}

/// Speech bubble above the dealer. Chat replies stay up for a while; table
/// call-outs only for a moment. A newer bubble cancels the older one's timer.
- (void)showDealerBubbleText:(NSString *)text duration:(NSTimeInterval)duration {
    self.dealerBubbleLabel.text = text;
    self.dealerBubble.hidden = NO;
    self.dealerBubble.alpha = 0;
    [UIView animateWithDuration:0.2 animations:^{ self.dealerBubble.alpha = 1; }];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, [NSLocalizedString(@"BRBlackjackTable.Dealer17AF", nil) stringByAppendingString:text]);
    NSInteger token = ++self.bubbleToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(duration * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || token != self.bubbleToken) return;
        [UIView animateWithDuration:0.3 animations:^{ self.dealerBubble.alpha = 0; } completion:^(BOOL finished) {
            if (token == self.bubbleToken) self.dealerBubble.hidden = YES;
        }];
    });
}

/// Gentle pulsing on the avatar while the dealer is speaking.
- (void)setDealerTalking:(BOOL)talking {
    if (!talking) {
        [self.dealerAvatarView.layer removeAnimationForKey:@"talk"];
        return;
    }
    if ([self.dealerAvatarView.layer animationForKey:@"talk"] || UIAccessibilityIsReduceMotionEnabled()) return;
    CABasicAnimation *talk = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    talk.fromValue = @1.0; talk.toValue = @1.08; talk.duration = 0.22; talk.autoreverses = YES; talk.repeatCount = HUGE_VALF;
    [self.dealerAvatarView.layer addAnimation:talk forKey:@"talk"];
}

/// Shows the dealer's line in a speech bubble and, unless muted, speaks it.
/// Only the Supabase storage host is trusted as an audio source.
- (void)dealerSaysLine:(NSString *)line audioURLString:(NSString *)audioURLString {
    if (line.length == 0) return;
    [self showDealerBubbleText:line duration:10];
    __weak typeof(self) weakSelf = self;

    BOOL canSpeak = !self.dealerVoiceMuted && BRSlotSoundEnabled() && audioURLString.length > 0;
    NSURL *audioURL = canSpeak ? [NSURL URLWithString:audioURLString] : nil;
    NSString *trustedHost = [NSURL URLWithString:EZSupabaseURL].host;
    if (!audioURL || ![audioURL.scheme isEqualToString:@"https"] || ![audioURL.host isEqualToString:trustedHost]) {
        [self bounceDealerAvatar];
        return;
    }
    [[[NSURLSession sharedSession] dataTaskWithURL:audioURL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (data.length == 0 || error) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || self.dealerVoiceMuted || self.leaving) return;
            BRBlackjackActivateAudioSession();
            AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithData:data error:nil];
            if (!player) return;
            [self stopDealerAudio];
            player.delegate = self;
            [player prepareToPlay];
            [player play];
            self.dealerAudioPlayer = player;
            [self setDealerTalking:YES];
        });
    }] resume];
}

- (void)bounceDealerAvatar {
    [UIView animateWithDuration:0.12 animations:^{ self.dealerAvatarView.transform = CGAffineTransformMakeScale(1.12, 1.12); }
                     completion:^(BOOL finished) {
        [UIView animateWithDuration:0.2 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:0 options:0
                         animations:^{ self.dealerAvatarView.transform = CGAffineTransformIdentity; } completion:nil];
    }];
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    if (player == self.dealerAudioPlayer) { self.dealerAudioPlayer = nil; [self.dealerAvatarView.layer removeAnimationForKey:@"talk"]; }
}

#pragma mark Dealer call-outs

/// Creates the announcer and starts downloading the clip library.
- (void)buildAnnouncer {
    self.announcer = [[BRBlackjackAnnouncer alloc] initWithTableID:self.tableID];
    __weak typeof(self) weakSelf = self;
    self.announcer.captionHandler = ^(NSString *caption) {
        [weakSelf showDealerBubbleText:caption duration:3.0];
    };
    self.announcer.speakingHandler = ^(BOOL speaking) {
        [weakSelf setDealerTalking:speaking];
    };
    self.announcer.idleHandler = ^{
        [weakSelf applyPendingResponseIfReady];
    };
    [self.announcer loadClips];
}

/// Localized dealer-speech caption (BRBlackjack.Speech.* keys). The English
/// fallback is the exact caption the announcer has always shown.
static NSString *BRBlackjackSpeech(NSString *key, NSString *fallback) {
    return NSLocalizedStringWithDefaultValue(key, nil, NSBundle.mainBundle, fallback, nil);
}

/// Clip key for a card's rank as the dealer's up card: ace, or the card's value (face cards say "ten").
static NSString *BRBlackjackRankKey(NSInteger cardID) {
    NSInteger rank = cardID % 13;
    return rank == 0 ? @"ace" : [NSString stringWithFormat:@"n%ld", (long)MIN(rank + 1, 10)];
}

static NSString *BRBlackjackRankWord(NSInteger cardID) {
    NSInteger rank = cardID % 13;
    return rank == 0 ? BRBlackjackSpeech(@"BRBlackjack.Speech.RankAce", @"an ace") : [NSString stringWithFormat:@"%ld", (long)MIN(rank + 1, 10)];
}

- (void)queueCall:(NSMutableArray<NSDictionary *> *)calls keys:(NSArray<NSString *> *)keys caption:(NSString *)caption {
    [calls addObject:@{ @"keys": keys, @"caption": caption }];
}

/// Compliments and quips: nice to hear, never worth evicting a seat
/// total or the dealer's result from the capped queue (see the
/// enqueue loop in announceChangesFrom:to:).
- (void)queueOptionalCall:(NSMutableArray<NSDictionary *> *)calls keys:(NSArray<NSString *> *)keys caption:(NSString *)caption {
    [calls addObject:@{ @"keys": keys, @"caption": caption, @"optional": @YES }];
}

/// Calls one hand: "Seat 3, soft 17", "You have 20", "Seat 2, bust", "You have blackjack".
/// withSpeaker is NO for the second hand of a split, which only says its total.
- (void)queueHandCall:(NSMutableArray<NSDictionary *> *)calls seat:(NSDictionary *)seat hand:(NSDictionary *)hand
              isNatural:(BOOL)natural withSpeaker:(BOOL)withSpeaker {
    BOOL mine = BRBlackjackBool(seat[@"is_me"]);
    NSInteger seatNumber = BRBlackjackInt(seat[@"seat_no"]) + 1;
    id totalValue = hand[@"total"];
    if (![totalValue isKindOfClass:[NSNumber class]]) return;
    NSInteger total = [totalValue integerValue];

    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    NSString *speakerText = @"";
    // Play-by-play: with the player's name clip downloaded, the call
    // is "<Name> has seventeen" instead of "Seat 2: seventeen".
    NSString *displayName = BRBlackjackString(seat[@"display_name"]);
    BOOL nameMode = NO;
    if (withSpeaker) {
        if (mine) { [keys addObject:@"you_have"]; speakerText = BRBlackjackSpeech(@"BRBlackjack.Speech.YouHavePrefix", @"You have "); }
        else if (displayName.length && [self.announcer hasNameClipForName:displayName]) {
            [keys addObject:[self.announcer nameClipKeyForName:displayName]];
            speakerText = [NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.NameHasFormat", @"%@ has "), displayName];
            nameMode = YES;
        }
        else if (seatNumber >= 1 && seatNumber <= 8) { [keys addObject:[NSString stringWithFormat:@"seat%ld", (long)seatNumber]]; speakerText = [NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.SeatPrefix", @"Seat %ld: "), (long)seatNumber]; }
    }
    NSString *what;
    if (natural) {
        if (nameMode) [keys addObject:@"has"];
        [keys addObject:@"blackjack"];
        what = BRBlackjackSpeech(@"BRBlackjack.Speech.BlackjackBang", @"blackjack!");
    } else if (total > 21) {
        // "You have bust" sounds wrong: drop the speaker for the player's own bust.
        if (mine && withSpeaker) { [keys removeAllObjects]; speakerText = @""; }
        if (nameMode) {
            [keys addObject:@"busts"];
            speakerText = [NSString stringWithFormat:@"%@ ", displayName];
            what = BRBlackjackSpeech(@"BRBlackjack.Speech.BustsVerb", @"busts");
        } else {
            [keys addObject:@"bust"];
            what = mine ? BRBlackjackSpeech(@"BRBlackjack.Speech.BustBang", @"Bust!") : BRBlackjackSpeech(@"BRBlackjack.Speech.BustLower", @"bust");
        }
    } else {
        BOOL soft = BRBlackjackBool(hand[@"soft"]) && total < 21;
        if (nameMode) [keys addObject:@"has"];
        if (soft) [keys addObject:@"soft"];
        [keys addObject:[NSString stringWithFormat:@"n%ld", (long)total]];
        what = soft ? [NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.SoftTotal", @"soft %ld"), (long)total] : [NSString stringWithFormat:@"%ld", (long)total];
    }
    [self queueCall:calls keys:keys caption:[speakerText stringByAppendingString:what]];

    // A natural or a made 21 earns a compliment about half the time.
    if (natural || total == 21) {
        NSArray<NSDictionary *> *pool = @[
            @{ @"keys": @[@"p21_quip1"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.P21Quip1", @"There you go!") },
            @{ @"keys": @[@"p21_quip2"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.P21Quip2", @"Way to go!") },
            @{ @"keys": @[@"p21_quip3"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.P21Quip3", @"Very nice!") },
        ];
        if (arc4random_uniform(2) == 0) {
            NSDictionary *pick = pool[arc4random_uniform((uint32_t)pool.count)];
            NSString *displayName = BRBlackjackString(seat[@"display_name"]);
            NSString *prefix = mine ? @"" : (displayName.length ? [NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.NamePrefixFormat", @"%@: "), displayName]
                                                                 : [NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.SeatPrefix", @"Seat %ld: "), (long)seatNumber]);
            [self queueOptionalCall:calls keys:pick[@"keys"] caption:[prefix stringByAppendingString:pick[@"caption"]]];
        }
    }
}

/// Compares the table before and after an update and queues the dealer's calls.
/// Works from state alone, so it needs no server events and tolerates missed polls
/// (it simply reads out the totals as they are now).
/// Dealer 21 gets some variety: the plain call is in the rotation
/// twice, and Lucky Lou has five quips for it (d21_quip clips) that
/// share the rest. Picked fresh every hand. If a quip clip has not
/// rendered yet the announcer shows its caption without audio.
// "<Name> stands." / "<Name> doubles." — name clip + verb clip when
// the name is in, seat-number clips otherwise. The player's own
// action is called by name too; without the name clip it waits.
- (void)queueActionCall:(NSMutableArray<NSDictionary *> *)calls seat:(NSDictionary *)seat verbKey:(NSString *)verbKey verb:(NSString *)verb {
    NSString *displayName = BRBlackjackString(seat[@"display_name"]);
    if (displayName.length && [self.announcer hasNameClipForName:displayName]) {
        [self queueCall:calls keys:@[[self.announcer nameClipKeyForName:displayName], verbKey]
                caption:[NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.ActionNameFormat", @"%@ %@."), displayName, verb]];
    } else if (!BRBlackjackBool(seat[@"is_me"])) {
        NSInteger seatNumber = BRBlackjackInt(seat[@"seat_no"]) + 1;
        if (seatNumber >= 1 && seatNumber <= 8) {
            [self queueCall:calls keys:@[[NSString stringWithFormat:@"seat%ld", (long)seatNumber], verbKey]
                    caption:[NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.ActionSeatFormat", @"Seat %ld %@."), (long)seatNumber, verb]];
        }
    }
}

// "<Name>, it's on you." when the turn moves to a seat.
- (void)queueTurnCall:(NSMutableArray<NSDictionary *> *)calls seat:(NSDictionary *)seat {
    NSString *displayName = BRBlackjackString(seat[@"display_name"]);
    if (displayName.length && [self.announcer hasNameClipForName:displayName]) {
        [self queueCall:calls keys:@[[self.announcer nameClipKeyForName:displayName], @"its_on_you"]
                caption:[NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.TurnNameFormat", @"%@, it's on you."), displayName]];
    } else if (BRBlackjackBool(seat[@"is_me"])) {
        [self queueCall:calls keys:@[@"its_on_you"] caption:BRBlackjackSpeech(@"BRBlackjack.Speech.TurnYou", @"It's on you.")];
    } else {
        NSInteger seatNumber = BRBlackjackInt(seat[@"seat_no"]) + 1;
        if (seatNumber >= 1 && seatNumber <= 8) {
            [self queueCall:calls keys:@[[NSString stringWithFormat:@"seat%ld", (long)seatNumber], @"its_on_you"]
                    caption:[NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.TurnSeatFormat", @"Seat %ld, it's on you."), (long)seatNumber]];
        }
    }
}

- (void)queueDealer21Call:(NSMutableArray<NSDictionary *> *)calls natural:(BOOL)natural {
    NSDictionary *plain = natural
        ? @{ @"keys": @[@"dealer_blackjack"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.DealerBlackjack", @"Dealer has blackjack") }
        : @{ @"keys": @[@"dealer_has", @"n21"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.DealerHas21", @"Dealer has 21") };
    NSArray<NSDictionary *> *options = @[
        plain, plain,
        @{ @"keys": @[@"d21_quip1"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.D21Quip1", @"Twenty-one for the dealer. Tough break, guys.") },
        @{ @"keys": @[@"d21_quip2"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.D21Quip2", @"Dealer has twenty-one. Sorry about that, folks.") },
        @{ @"keys": @[@"d21_quip3"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.D21Quip3", @"Twenty-one. The house does it again.") },
        @{ @"keys": @[@"d21_quip4"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.D21Quip4", @"Dealer gets twenty-one. The house sends its regards.") },
        @{ @"keys": @[@"d21_quip5"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.D21Quip5", @"Ooh, twenty-one for me. Tough one, guys.") },
    ];
    NSDictionary *pick = options[arc4random_uniform((uint32_t)options.count)];
    [self queueCall:calls keys:pick[@"keys"] caption:pick[@"caption"]];
}

- (void)announceChangesFrom:(NSDictionary *)oldView to:(NSDictionary *)newView {
    if (self.skipNextAnnouncements) { self.skipNextAnnouncements = NO; return; }
    if (oldView.count == 0 || self.leaving) return;

    NSDictionary *oldTable = BRBlackjackDict(oldView[@"table"]);
    NSDictionary *newTable = BRBlackjackDict(newView[@"table"]);
    NSString *oldPhase = BRBlackjackString(oldTable[@"phase"]);
    NSString *newPhase = BRBlackjackString(newTable[@"phase"]);
    BOOL seated = [self mySeat] != nil;
    NSMutableArray<NSDictionary *> *calls = [NSMutableArray array];

    if (![newPhase isEqualToString:oldPhase]) {
        // New phase, clean slate: flush the old phase's backlog and
        // clear its caption so nothing stale shows over this hand.
        [self.announcer flushQueue];
        self.bubbleToken += 1;
        self.dealerBubble.hidden = YES;
    }

    if ([newPhase isEqualToString:@"betting"] && ![oldPhase isEqualToString:@"betting"]) {
        [self.stiffHitSeats removeAllObjects];
        [self.hardHitSeats removeAllObjects];
        if (seated) [self queueCall:calls keys:@[@"place_bets"] caption:BRBlackjackSpeech(@"BRBlackjack.Speech.PlaceBets", @"Place your bets")];
    }

    BOOL dealtThisUpdate = ([oldPhase isEqualToString:@"idle"] || [oldPhase isEqualToString:@"betting"])
        && ([newPhase isEqualToString:@"playing"] || [newPhase isEqualToString:@"results"]);
    NSDictionary *newDealer = BRBlackjackDict(newView[@"dealer"]);
    NSArray *newDealerCards = BRBlackjackArray(newDealer[@"cards"]);
    if (dealtThisUpdate) {
        [self queueCall:calls keys:@[@"no_more_bets"] caption:BRBlackjackSpeech(@"BRBlackjack.Speech.NoMoreBets", @"No more bets")];
        if (newDealerCards.count > 0) {
            NSInteger upCard = BRBlackjackInt(newDealerCards[0]);
            [self queueCall:calls keys:@[@"dealer_shows", BRBlackjackRankKey(upCard)]
                    caption:[NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.DealerShowsFormat", NSLocalizedString(@"BRBlackjackTable.DealerShows", nil)), BRBlackjackRankWord(upCard)]];
            // A 5 or 6 up is a bust card waiting to happen, and Lou
            // knows it: half the time he says so.
            NSInteger upRank = upCard % 13;
            if ((upRank == 4 || upRank == 5) && arc4random_uniform(2) == 0) {
                NSArray<NSDictionary *> *pool = @[
                    @{ @"keys": @[@"dweak_quip1"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.DWeakQuip1", @"Dealer's going to bust.") },
                    @{ @"keys": @[@"dweak_quip2"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.DWeakQuip2", @"Have some faith.") },
                ];
                NSDictionary *pick = pool[arc4random_uniform((uint32_t)pool.count)];
                [self queueOptionalCall:calls keys:pick[@"keys"] caption:pick[@"caption"]];
            }
        }
    }

    // Seats, in table order: any hand whose card count grew gets its total called.
    NSMutableDictionary<NSNumber *, NSDictionary *> *oldSeats = [NSMutableDictionary dictionary];
    for (NSDictionary *seat in BRBlackjackArray(oldView[@"seats"])) oldSeats[@(BRBlackjackInt(BRBlackjackDict(seat)[@"seat_no"]))] = BRBlackjackDict(seat);
    for (NSDictionary *rawSeat in BRBlackjackArray(newView[@"seats"])) {
        NSDictionary *seat = BRBlackjackDict(rawSeat);
        NSDictionary *oldSeat = oldSeats[@(BRBlackjackInt(seat[@"seat_no"]))] ?: @{};
        NSInteger oldCount = BRBlackjackArray(oldSeat[@"cards"]).count;
        NSInteger newCount = BRBlackjackArray(seat[@"cards"]).count;
        NSDictionary *secondHand = BRBlackjackDict(seat[@"hand2"]);
        BOOL justSplit = secondHand.count > 0 && BRBlackjackDict(oldSeat[@"hand2"]).count == 0;
        if (justSplit) {
            NSString *splitName = BRBlackjackString(seat[@"display_name"]);
            if (!BRBlackjackBool(seat[@"is_me"]) && splitName.length && [self.announcer hasNameClipForName:splitName]) {
                [self queueCall:calls keys:@[[self.announcer nameClipKeyForName:splitName], @"split"] caption:[NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.SplitNameFormat", @"%@ splits"), splitName]];
            } else {
                [self queueCall:calls keys:@[@"split"] caption:BRBlackjackBool(seat[@"is_me"]) ? BRBlackjackSpeech(@"BRBlackjack.Speech.SplitYou", @"You split") : [NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.SplitSeatFormat", @"Seat %ld splits"), (long)BRBlackjackInt(seat[@"seat_no"]) + 1]];
            }
            [self queueHandCall:calls seat:seat hand:seat isNatural:NO withSpeaker:YES];
            [self queueHandCall:calls seat:seat hand:secondHand isNatural:NO withSpeaker:NO];
            continue;
        }
        // Play-by-play order within one state diff must match play
        // order: the action (double) is announced BEFORE the total
        // it produced, and standing AFTER the final total. Queueing
        // totals first made a double to 21 call "21" then "doubles".
        NSDictionary *oldSecond = BRBlackjackDict(oldSeat[@"hand2"]);
        BOOL doubledNow = !BRBlackjackBool(oldSeat[@"doubled"]) && BRBlackjackBool(seat[@"doubled"]);
        BOOL secondDoubledNow = !BRBlackjackBool(oldSecond[@"doubled"]) && BRBlackjackBool(secondHand[@"doubled"]);
        if (doubledNow) {
            [self queueActionCall:calls seat:seat verbKey:@"doubles" verb:BRBlackjackSpeech(@"BRBlackjack.Speech.VerbDoubles", @"doubles")];
        }
        if (newCount > oldCount) {
            // Remember hitting on a stiff hand (12-20): if this seat
            // goes on to win, the dealer calls it well played.
            id oldTotal = oldSeat[@"total"];
            NSInteger hitFrom = [oldTotal isKindOfClass:[NSNumber class]] ? [oldTotal integerValue] : 0;
            if (hitFrom >= 12 && hitFrom <= 20) {
                if (!self.stiffHitSeats) self.stiffHitSeats = [NSMutableSet set];
                [self.stiffHitSeats addObject:@(BRBlackjackInt(seat[@"seat_no"]))];
            }
            if (hitFrom >= 16) {
                if (!self.hardHitSeats) self.hardHitSeats = [NSMutableSet set];
                [self.hardHitSeats addObject:@(BRBlackjackInt(seat[@"seat_no"]))];
            }
            BOOL natural = [BRBlackjackString(seat[@"status"]) isEqualToString:@"blackjack"] && newCount == 2;
            [self queueHandCall:calls seat:seat hand:seat isNatural:natural withSpeaker:YES];
        }
        if (secondDoubledNow) {
            [self queueActionCall:calls seat:seat verbKey:@"doubles" verb:BRBlackjackSpeech(@"BRBlackjack.Speech.VerbDoubles", @"doubles")];
        }
        NSInteger oldSecondCount = BRBlackjackArray(BRBlackjackDict(oldSeat[@"hand2"])[@"cards"]).count;
        if (secondHand.count > 0 && BRBlackjackArray(secondHand[@"cards"]).count > oldSecondCount) {
            [self queueHandCall:calls seat:seat hand:secondHand isNatural:NO withSpeaker:NO];
        }
        if (![BRBlackjackString(seat[@"status"]) isEqualToString:BRBlackjackString(oldSeat[@"status"])]
            && [BRBlackjackString(seat[@"status"]) isEqualToString:@"stood"]) {
            [self queueActionCall:calls seat:seat verbKey:@"stands" verb:BRBlackjackSpeech(@"BRBlackjack.Speech.VerbStands", @"stands")];
        }
        if (![BRBlackjackString(secondHand[@"status"]) isEqualToString:BRBlackjackString(oldSecond[@"status"])]
            && [BRBlackjackString(secondHand[@"status"]) isEqualToString:@"stood"]) {
            [self queueActionCall:calls seat:seat verbKey:@"stands" verb:BRBlackjackSpeech(@"BRBlackjack.Speech.VerbStands", @"stands")];
        }
    }

    // The turn moving to a new seat gets a call: "<Name>, it's on you."
    if ([newPhase isEqualToString:@"playing"]) {
        id oldActive = oldTable[@"active_seat"];
        id newActive = newTable[@"active_seat"];
        NSInteger oldActiveSeat = [oldActive isKindOfClass:[NSNumber class]] ? [oldActive integerValue] : -1;
        NSInteger newActiveSeat = [newActive isKindOfClass:[NSNumber class]] ? [newActive integerValue] : -1;
        if (newActiveSeat >= 0 && newActiveSeat != oldActiveSeat) {
            for (NSDictionary *rawSeat in BRBlackjackArray(newView[@"seats"])) {
                NSDictionary *seat = BRBlackjackDict(rawSeat);
                if (BRBlackjackInt(seat[@"seat_no"]) == newActiveSeat) { [self queueTurnCall:calls seat:seat]; break; }
            }
        }
    }

    // Dealer's final hand once the cards are turned over.
    if ([newPhase isEqualToString:@"results"] && ![oldPhase isEqualToString:@"results"] && newDealerCards.count >= 2) {
        id totalValue = newDealer[@"total"];
        NSInteger dealerTotal = [totalValue isKindOfClass:[NSNumber class]] ? [totalValue integerValue] : 0;
        if (dealerTotal == 21) {
            [self queueDealer21Call:calls natural:(newDealerCards.count == 2)];
        } else if (dealerTotal > 21) {
            [self queueCall:calls keys:@[@"dealer_busts"] caption:BRBlackjackSpeech(@"BRBlackjack.Speech.DealerBusts", @"Dealer busts")];
        } else if (dealerTotal >= 2) {
            [self queueCall:calls keys:@[@"dealer_has", [NSString stringWithFormat:@"n%ld", (long)dealerTotal]]
                    caption:[NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.DealerHasFormat", NSLocalizedString(@"BRBlackjackTable.DealerHasLd", nil)), (long)dealerTotal]];
        }

        // Situational lines for my own hand: how it was played, not
        // just how it ended. One at most, and it takes the place of a
        // well-played compliment for my seat when both would fit.
        NSDictionary *mySeat = nil;
        for (NSDictionary *rawSeat in BRBlackjackArray(newView[@"seats"])) {
            NSDictionary *seat = BRBlackjackDict(rawSeat);
            if (BRBlackjackBool(seat[@"is_me"])) { mySeat = seat; break; }
        }
        BOOL situationalQuipped = NO;
        if (mySeat && BRBlackjackDict(mySeat[@"hand2"]).count == 0 && [self totalBetForSeat:mySeat] > 0) {
            NSString *myResult = BRBlackjackString(mySeat[@"result"]);
            if ([myResult isEqualToString:@"push"] && [self.hardHitSeats containsObject:@(BRBlackjackInt(mySeat[@"seat_no"]))]) {
                // Hit on sixteen or more and still only pushed.
                [self queueOptionalCall:calls keys:@[@"pushclose_quip1"] caption:BRBlackjackSpeech(@"BRBlackjack.Speech.PushCloseQuip1", @"Well, that one was close.")];
                situationalQuipped = YES;
            } else if ([myResult isEqualToString:@"push"]) {
                NSArray<NSDictionary *> *pool = @[
                    @{ @"keys": @[@"push_quip1"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.PushQuip1", @"If it's not easy money, at least you got even money.") },
                    @{ @"keys": @[@"push_quip2"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.PushQuip2", @"It beats losing.") },
                ];
                NSDictionary *pick = pool[arc4random_uniform((uint32_t)pool.count)];
                [self queueOptionalCall:calls keys:pick[@"keys"] caption:pick[@"caption"]];
                situationalQuipped = YES;
            } else if ([BRBlackjackString(mySeat[@"status"]) isEqualToString:@"stood"]) {
                id myTotalValue = mySeat[@"total"];
                NSInteger myTotal = [myTotalValue isKindOfClass:[NSNumber class]] ? [myTotalValue integerValue] : 0;
                BOOL stoodLowWon   = [myResult isEqualToString:@"win"]  && myTotal > 0 && myTotal <= 16;
                BOOL stoodHighLost = [myResult isEqualToString:@"lose"] && myTotal >= 19;
                if (stoodLowWon || stoodHighLost) {
                    [self queueOptionalCall:calls keys:@[@"luck_quip1"] caption:BRBlackjackSpeech(@"BRBlackjack.Speech.LuckQuip1", @"Can you believe it? Some luck, huh?")];
                    situationalQuipped = YES;
                }
            }
        }

        // Well played: a win that came from hitting a stiff hand or
        // from a double down earns a word from the dealer (max two
        // per round, so a hot table doesn't turn into a speech).
        NSInteger compliments = 0;
        for (NSDictionary *rawSeat in BRBlackjackArray(newView[@"seats"])) {
            if (compliments >= 2) break;
            NSDictionary *seat = BRBlackjackDict(rawSeat);
            if (situationalQuipped && BRBlackjackBool(seat[@"is_me"])) continue;
            id payoutValue = seat[@"payout"];
            NSInteger payout = [payoutValue isKindOfClass:[NSNumber class]] ? [payoutValue integerValue] : 0;
            if (payout <= [self totalBetForSeat:seat]) continue;
            BOOL doubled = BRBlackjackBool(seat[@"doubled"]) || BRBlackjackBool(BRBlackjackDict(seat[@"hand2"])[@"doubled"]);
            BOOL stiffHit = [self.stiffHitSeats containsObject:@(BRBlackjackInt(seat[@"seat_no"]))];
            if (!doubled && !stiffHit) continue;
            NSArray<NSDictionary *> *pool = @[
                @{ @"keys": @[@"wp_quip1"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.WPQuip1", @"Well played.") },
                @{ @"keys": @[@"p21_quip3"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.P21Quip3", @"Very nice!") },
                @{ @"keys": @[@"wp_quip2"], @"caption": BRBlackjackSpeech(@"BRBlackjack.Speech.WPQuip2", @"This isn't your first time at a table.") },
            ];
            NSDictionary *pick = pool[arc4random_uniform((uint32_t)pool.count)];
            NSString *displayName = BRBlackjackString(seat[@"display_name"]);
            NSString *prefix = BRBlackjackBool(seat[@"is_me"]) ? @"" : (displayName.length ? [NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.NamePrefixFormat", @"%@: "), displayName]
                                                                                           : [NSString stringWithFormat:BRBlackjackSpeech(@"BRBlackjack.Speech.SeatPrefix", @"Seat %ld: "), (long)BRBlackjackInt(seat[@"seat_no"]) + 1]);
            [self queueOptionalCall:calls keys:pick[@"keys"] caption:[prefix stringByAppendingString:pick[@"caption"]]];
            compliments += 1;
        }
        [self.stiffHitSeats removeAllObjects];
        [self.hardHitSeats removeAllObjects];
    }

    self.announcer.voiceEnabled = !self.dealerVoiceMuted && BRSlotSoundEnabled();
    for (NSDictionary *call in calls) {
        // A compliment or quip enqueued into a full queue would evict
        // the oldest queued call — a seat total or the dealer's
        // result. Optional calls only go in when there is room.
        if (BRBlackjackBool(call[@"optional"]) && [self.announcer queuedCallCount] >= kMaxQueuedCalls) continue;
        [self.announcer enqueueKeys:call[@"keys"] caption:call[@"caption"]];
    }
}

/// Tells the server a player chatted so the dealer can decide whether to reply
/// (he usually won't). Throttled so a burst of messages sends one ping.
- (void)chatMessageSent:(NSNotification *)notification {
    if (![notification.object isEqual:[@"bj:" stringByAppendingString:self.tableID]]) return;
    NSTimeInterval now = CACurrentMediaTime();
    if (now - self.lastChatPingTime < 5.0) return;
    self.lastChatPingTime = now;
    [BRBlackjackAPI performAction:@"chat_ping" params:@{ @"table_id": self.tableID } completion:^(NSDictionary *json, NSInteger status, NSString *error) {}];
}


#pragma mark Timers

- (void)startTimers {
    [self stopTimers];
    if (self.leaving) return;
    [self restartPollTimer];
    self.countdownTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 target:self selector:@selector(updateCountdown) userInfo:nil repeats:YES];
}

- (void)restartPollTimer {
    [self.pollTimer invalidate];
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:self.pollDelay target:self selector:@selector(pollNow) userInfo:nil repeats:YES];
}

- (void)stopTimers {
    [self.pollTimer invalidate]; self.pollTimer = nil;
    [self.countdownTimer invalidate]; self.countdownTimer = nil;
}

- (void)updateCountdown {
    NSString *phase = [self phase];
    NSString *deadlineText = BRBlackjackString(BRBlackjackDict(self.tableState[@"table"])[@"phase_deadline"]);
    NSDate *deadline = [self dateFromServerString:deadlineText];
    if (!deadline || [phase isEqualToString:@"idle"]) { if (self.timerLabel.text.length && !([self.timerLabel.text hasPrefix:NSLocalizedString(@"BRBlackjackTable.Connection", nil)] || [self.timerLabel.text hasPrefix:NSLocalizedString(@"BRBlackjack.Error.Network", nil)])) self.timerLabel.text = @""; return; }
    // Convert the server deadline into device time using the measured clock offset.
    NSTimeInterval remaining = [deadline timeIntervalSinceNow] - self.serverClockOffset;
    NSInteger seconds = MAX(0, (NSInteger)ceil(remaining));
    NSString *label = [phase isEqualToString:@"betting"] ? @"Betting closes in" : [phase isEqualToString:@"playing"] ? @"Time to act" : @"Next round in";
    self.timerLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRBlackjackTable.Lds", nil), label, (long)seconds];
    // The server advances lazily on the next poll once the deadline passes; nudge it.
    if (remaining < -0.3 && !self.requestInFlight) [self pollNow];
}

@end
