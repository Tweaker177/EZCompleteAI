// EZMediaPlayerManager.m
// EZCompleteUI v1.4
//
// Purpose:
//   Implementation of the app's shared audio player described in
//   EZMediaPlayerManager.h. Read that header first for what it offers and why.
//
//   How it is put together (for newcomers):
//     - One AVPlayer lives for the whole life of the app. "Playing a song"
//       means swapping the AVPlayerItem inside it.
//     - -state is never stored by hand-waving: -refreshStateAndPublish works it
//       out from the facts (is there a current item? did the file fail to load?
//       what does AVPlayer say it is doing?) every time something changes.
//       That keeps the buttons in the UI honest even when the system pauses us
//       (a phone call, unplugged headphones).
//     - After every change, -publishChange updates the lock-screen entry and
//       posts EZMediaPlayerDidUpdateNotification for any UI that is listening.
//     - Lock-screen buttons are registered once, the first time something plays.
//
//   Edge cases handled on purpose:
//     - The audio session cannot be activated: the item becomes Failed with an
//       explanation instead of silently not playing.
//     - The file is corrupt or a remote URL fails: Failed with a message; the
//       Up Next list is left alone so the user can skip to the next item.
//     - A call or Siri interrupts playback: it resumes afterward only if the
//       user hadn't paused it themselves and the system says resuming is OK.
//     - Headphones or a Bluetooth speaker disconnect: playback pauses, as
//       users expect, instead of blasting out of the phone speaker.
//     - Callbacks arrive on background threads (KVO, lock-screen buttons):
//       they all hop to the main queue before touching any state.
//     - Items with a custom speed keep it after pause/resume and seeking.
//
// Changes from v1.4:
//   - Up Next now belongs to whoever set it (the Music screen's playlist).
//     Finishing an item only advances the queue when the item was part of
//     that flow; a one-shot clip, sound or chat song that ends now stops
//     instead of rolling into the queued songs.
//   - The player re-asserts the non-mixable Playback category on resume and
//     while an item is playing, so another feature's mixable session can no
//     longer cost the song its lock-screen / Control Center presence.
//   - Lock screen: a stop command, which unloads the item and releases the
//     audio session.
//   - Previous restores the queue rule the earlier item had while it was
//     playing (recorded with the history), not the current item's rule.
//   - Publishing the lock-screen entry now re-asserts the audio session
//     claim in the same step, and a one-shot probe reports the session
//     state the device actually holds shortly after an item starts.
//
// Changes from v1.0:
//   - Per-item playback speed (pitch preserved).
//   - skipBySeconds:, playPrevious and a short play history.
//
// Changes from v1.2:
//   - -replaceUpNext: and -removeItemWithIdentifier:. The will-start
//     notification was removed (no screen has its own player to stop anymore).
//
// Changes from v1.1:
//   - Lock-screen artwork (EZMediaPlayerItem.artwork). When a song's cover
//     finishes generating while it is playing, the lock screen is refreshed.
//
// Changes from v1.0 (continued):
//   - Lock screen: previous/next track commands (no +/-15s skip buttons;
//     seeking back 15s cannot cross into the previous song, which is what
//     the back button is for). Previous restarts the item when it has
//     played a few seconds, otherwise goes to the earlier item; next
//     advances Up Next / the community playlist.

#import "EZMediaPlayerManager.h"
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import "EZMusicArtworkService.h"
#import "EZMusicService.h"
#import "BRRemoteImageLoader.h"
#import "EZAppErrorReporter.h"
#import "helpers.h"

NSNotificationName const EZMediaPlayerDidUpdateNotification = @"EZMediaPlayerDidUpdateNotification";

// KVO contexts. Their addresses identify who the callback is for.
static void *kPlayerItemStatusContext = &kPlayerItemStatusContext;
static void *kPlayerTimeControlContext = &kPlayerTimeControlContext;

// "Previous" restarts the item if it has played longer than this.
static const NSTimeInterval kEZMediaPlayerRestartThreshold = 3.0;
// How many earlier items "previous" can walk back through.
static const NSUInteger kEZMediaPlayerHistoryLimit = 20;

#pragma mark - EZMediaPlayerItem

@implementation EZMediaPlayerItem

+ (instancetype)itemWithIdentifier:(NSString *)identifier
                             title:(NSString *)title
                          subtitle:(NSString *)subtitle
                           fileURL:(NSURL *)fileURL
                      durationHint:(NSTimeInterval)durationHint {
    EZMediaPlayerItem *item = [[self alloc] init];
    item->_identifier = [identifier copy];
    item->_title = title.length > 0 ? [title copy] : @"Audio";
    item->_subtitle = [subtitle copy];
    item->_fileURL = fileURL;
    item->_durationHint = MAX(durationHint, 0);
    item->_playbackRate = 1.0f;
    return item;
}

+ (instancetype)itemWithIdentifier:(NSString *)identifier
                             title:(NSString *)title
                          subtitle:(NSString *)subtitle
                           fileURL:(NSURL *)fileURL
                      durationHint:(NSTimeInterval)durationHint
                      playbackRate:(float)playbackRate {
    EZMediaPlayerItem *item = [self itemWithIdentifier:identifier title:title subtitle:subtitle
                                               fileURL:fileURL durationHint:durationHint];
    // AVPlayer supports roughly 0.5x-2x with pitch correction; stay in range.
    item->_playbackRate = (isfinite(playbackRate) && playbackRate > 0) ? MIN(MAX(playbackRate, 0.5f), 2.0f) : 1.0f;
    return item;
}

@end

#pragma mark - EZMediaPlayerManager

@interface EZMediaPlayerManager ()
@property (nonatomic) EZMediaPlayerState state;
@property (nonatomic, strong, nullable) EZMediaPlayerItem *currentItem;
@property (nonatomic, copy, nullable) NSString *errorMessage;
@property (nonatomic, strong) AVPlayer *player;
// The AVPlayerItem we are currently watching, kept so its observers can be
// removed exactly once when it is replaced.
@property (nonatomic, strong, nullable) AVPlayerItem *observedPlayerItem;
@property (nonatomic, strong) NSMutableArray<EZMediaPlayerItem *> *queue;
// Items that played before the current one, oldest first. Used by -playPrevious.
@property (nonatomic, strong) NSMutableArray<EZMediaPlayerItem *> *history;
// The queue-flow flag each history item had while it was current, kept in
// step with `history`: going back to an item restores ITS rule for what
// happens when it ends, not the rule of whatever replaced it.
@property (nonatomic, strong) NSMutableArray<NSNumber *> *historyAdvancesQueue;
// The Featured (community) list the Music screen handed over, in play
// order — the raw song dictionaries the list endpoint returned. Kept so
// a community song that finishes can roll into the next one with no
// screen alive (see -continueCommunityPlaylist).
@property (nonatomic, copy, nullable) NSArray<NSDictionary *> *communitySongs;
// The song id whose continuation stream is being minted right now, or
// nil. While set, an empty-queue -playNext waits instead of stopping.
@property (nonatomic, copy, nullable) NSString *communityContinuationID;
@property (nonatomic, assign) NSInteger communityContinuationOffset;
@property (nonatomic, assign) NSUInteger communityContinuationGeneration;
@property (nonatomic, strong) id timeObserver;
@property (nonatomic, assign) BOOL commandsConfigured;
// YES once the user (or the lock screen) paused on purpose. An interruption
// that ends must not restart something the user had paused.
@property (nonatomic, assign) BOOL userRequestedPause;
// YES when the loaded item belongs to the Up Next flow (the Music screen's
// playlist), so finishing it should start the next queued item. One-shot
// items played through -playItem: (a TTS clip, a sound, a chat song card)
// leave this NO: when they finish, playback simply stops instead of
// rolling into whatever playlist happens to still be queued.
@property (nonatomic, assign) BOOL currentItemAdvancesQueue;
// Loading watchdog: generation bumps on every fresh start so a stale
// timer never acts on a newer item; retries counts automatic reloads
// of the same item after it sat in Loading too long.
@property (nonatomic, assign) NSUInteger loadingGeneration;
@property (nonatomic, assign) NSUInteger loadingRetries;
- (void)startItem:(EZMediaPlayerItem *)item recordingHistory:(BOOL)recordHistory advancesQueue:(BOOL)advancesQueue preservingRetryCount:(BOOL)preserve;
- (void)scheduleLoadingWatchdogForItem:(EZMediaPlayerItem *)item generation:(NSUInteger)generation;
@end

@implementation EZMediaPlayerManager

+ (instancetype)sharedManager {
    static EZMediaPlayerManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ manager = [[self alloc] initPrivate]; });
    return manager;
}

- (instancetype)initPrivate {
    self = [super init];
    if (!self) return nil;

    _queue = [NSMutableArray array];
    _history = [NSMutableArray array];
    _repeatMode = (EZMediaRepeatMode)[[NSUserDefaults standardUserDefaults]
        integerForKey:@"EZMediaPlayerRepeatMode"];
    _shuffleEnabled = [[NSUserDefaults standardUserDefaults]
        boolForKey:@"EZMediaPlayerShuffleEnabled"];
    _historyAdvancesQueue = [NSMutableArray array];
    _player = [[AVPlayer alloc] init];
    // Stop (rather than blank or loop) when an item ends; we decide what is next.
    _player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
    [_player addObserver:self forKeyPath:@"timeControlStatus"
                 options:NSKeyValueObservingOptionNew context:kPlayerTimeControlContext];

    __weak typeof(self) weakSelf = self;
    _timeObserver = [_player addPeriodicTimeObserverForInterval:CMTimeMake(1, 4)
                                                          queue:dispatch_get_main_queue()
                                                     usingBlock:^(CMTime time) {
        [weakSelf playbackTick];
    }];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(audioSessionInterrupted:)
                   name:AVAudioSessionInterruptionNotification object:nil];
    [center addObserver:self selector:@selector(audioRouteChanged:)
                   name:AVAudioSessionRouteChangeNotification object:nil];
    [center addObserver:self selector:@selector(musicArtworkDidUpdate:)
                   name:EZMusicArtworkDidUpdateNotification object:nil];
    [center addObserver:self selector:@selector(appDidEnterBackground:)
                   name:UIApplicationDidEnterBackgroundNotification object:nil];
    return self;
}

#pragma mark - Read-only state

- (NSArray<EZMediaPlayerItem *> *)upNext {
    return [self.queue copy];
}

- (BOOL)isCurrentItemWithIdentifier:(NSString *)identifier {
    return identifier.length > 0 && [self.currentItem.identifier isEqualToString:identifier];
}

- (NSTimeInterval)duration {
    AVPlayerItem *playerItem = self.observedPlayerItem;
    if (playerItem.status == AVPlayerItemStatusReadyToPlay) {
        CMTime itemDuration = playerItem.duration;
        double seconds = CMTIME_IS_NUMERIC(itemDuration) ? CMTimeGetSeconds(itemDuration) : 0;
        if (isfinite(seconds) && seconds > 0) return seconds;
    }
    return self.currentItem.durationHint;
}

- (NSTimeInterval)currentTime {
    if (!self.currentItem) return 0;
    CMTime playerTime = self.player.currentTime;
    double seconds = CMTIME_IS_NUMERIC(playerTime) ? CMTimeGetSeconds(playerTime) : 0;
    if (!isfinite(seconds) || seconds < 0) return 0;
    double length = self.duration;
    return length > 0 ? MIN(seconds, length) : seconds;
}

+ (NSString *)formattedTime:(NSTimeInterval)seconds {
    NSInteger total = (NSInteger)llround(MAX(seconds, 0));
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

#pragma mark - Starting, queueing, stopping

- (void)playItem:(EZMediaPlayerItem *)item {
    [self startItem:item recordingHistory:YES advancesQueue:NO];
}

/// `recordHistory` is NO when going back, so "previous" doesn't pile up the
/// item we just left as if it were new history.
- (void)startItem:(EZMediaPlayerItem *)item recordingHistory:(BOOL)recordHistory advancesQueue:(BOOL)advancesQueue {
    [self startItem:item recordingHistory:recordHistory advancesQueue:advancesQueue preservingRetryCount:NO];
}

- (void)startItem:(EZMediaPlayerItem *)item recordingHistory:(BOOL)recordHistory advancesQueue:(BOOL)advancesQueue preservingRetryCount:(BOOL)preserve {
    if (!item || !item.fileURL) return;
    if (!preserve) self.loadingRetries = 0;
    NSUInteger generation = ++self.loadingGeneration;

    if (recordHistory && self.currentItem && ![self.currentItem.identifier isEqualToString:item.identifier]) {
        [self.history addObject:self.currentItem];
        [self.historyAdvancesQueue addObject:@(self.currentItemAdvancesQueue)];
        if (self.history.count > kEZMediaPlayerHistoryLimit) {
            [self.history removeObjectAtIndex:0];
            [self.historyAdvancesQueue removeObjectAtIndex:0];
        }
    }

    [self detachObservedItem];
    self.currentItem = item;
    self.currentItemAdvancesQueue = advancesQueue;
    self.errorMessage = nil;
    self.userRequestedPause = NO;
    // It is playing now, so it should not also wait in line.
    NSMutableArray *remaining = [NSMutableArray array];
    for (EZMediaPlayerItem *queued in self.queue) {
        if (![queued.identifier isEqualToString:item.identifier]) [remaining addObject:queued];
    }
    self.queue = remaining;

    NSError *sessionError = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    // No MixWithOthers here: a mixable session never becomes the Now
    // Playing app, so the lock screen and Control Center show no player
    // for the song. The slot machines set their own mixable category when
    // they start their audio; whichever feature started audio most
    // recently owns the session policy while it plays.
    [session setCategory:AVAudioSessionCategoryPlayback error:&sessionError];
    if (!sessionError) [session setActive:YES error:&sessionError];
    if (sessionError) {
        EZLogf(EZLogLevelWarning, @"Player", @"Audio session setup failed: %@", sessionError.localizedDescription);
        [self.player replaceCurrentItemWithPlayerItem:nil];
        self.errorMessage = @"The audio output couldn't be started. Close other audio apps and try again.";
        [self refreshStateAndPublish];
        return;
    }

    AVPlayerItem *playerItem = [AVPlayerItem playerItemWithURL:item.fileURL];
    // Keeps voices natural when a clip plays faster or slower than normal.
    playerItem.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;
    [playerItem addObserver:self forKeyPath:@"status"
                    options:NSKeyValueObservingOptionNew context:kPlayerItemStatusContext];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(playerItemDidPlayToEnd:)
                   name:AVPlayerItemDidPlayToEndTimeNotification object:playerItem];
    [center addObserver:self selector:@selector(playerItemFailedToPlayToEnd:)
                   name:AVPlayerItemFailedToPlayToEndTimeNotification object:playerItem];
    self.observedPlayerItem = playerItem;

    // A local file has nothing to buffer; waiting to minimize stalling
    // can leave it parked in Loading. Streams keep the default.
    self.player.automaticallyWaitsToMinimizeStalling = !item.fileURL.isFileURL;
    [self configureRemoteCommandsIfNeeded];
    [self.player replaceCurrentItemWithPlayerItem:playerItem];
    [self startPlayerAtCurrentItemRate];   // Begins as soon as the file is ready.
    [self refreshStateAndPublish];
    [self scheduleNowPlayingProbeForItem:item];
    [self scheduleLoadingWatchdogForItem:item generation:generation];
}

/// If an item sits in Loading for 10 seconds it is not coming: report
/// the device's facts (waiting reason, item status/error, file vs
/// stream), reload it once automatically, and only then surface a
/// failure instead of spinning forever.
- (void)scheduleLoadingWatchdogForItem:(EZMediaPlayerItem *)item generation:(NSUInteger)generation {
    NSString *identifier = item.identifier;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        EZMediaPlayerManager *strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf.loadingGeneration) return;
        if (![strongSelf.currentItem.identifier isEqualToString:identifier]) return;
        if (strongSelf.state != EZMediaPlayerStateLoading || strongSelf.userRequestedPause) return;
        AVPlayerItem *playerItem = strongSelf.observedPlayerItem;
        NSString *message = [NSString stringWithFormat:@"scheme=%@ itemStatus=%ld timeControl=%ld waiting=%@ error=%@ retries=%lu",
                             item.fileURL.scheme ?: @"?",
                             (long)playerItem.status,
                             (long)strongSelf.player.timeControlStatus,
                             strongSelf.player.reasonForWaitingToPlay ?: @"none",
                             playerItem.error.localizedDescription ?: @"none",
                             (unsigned long)strongSelf.loadingRetries];
        [EZAppErrorReporter reportSource:@"player_loading_stuck" code:@"stuck" message:message];
        EZLogf(EZLogLevelWarning, @"Player", @"Loading stuck: %@", message);
        if (strongSelf.loadingRetries < 1) {
            strongSelf.loadingRetries += 1;
            [strongSelf startItem:item recordingHistory:NO
                    advancesQueue:strongSelf.currentItemAdvancesQueue
           preservingRetryCount:YES];
        } else {
            // Stop the player too: if the item later becomes ready it
            // would otherwise start sounding under a Failed state,
            // where the play/pause toggle is a no-op.
            [strongSelf.player pause];
            strongSelf.errorMessage = @"This audio couldn't be played. Check your connection and try again.";
            [strongSelf refreshStateAndPublish];
        }
    });
}

/// -play always starts at 1x, so a custom speed is applied right after it.
- (void)startPlayerAtCurrentItemRate {
    [self.player play];
    float rate = self.currentItem.playbackRate;
    if (rate > 0 && fabsf(rate - 1.0f) > 0.001f) self.player.rate = rate;
}

- (void)enqueueItem:(EZMediaPlayerItem *)item {
    if (!item || !item.fileURL) return;
    if (!self.currentItem) { [self startItem:item recordingHistory:YES advancesQueue:YES]; return; }
    if ([item.identifier isEqualToString:self.currentItem.identifier]) return;
    for (EZMediaPlayerItem *queued in self.queue) {
        if ([queued.identifier isEqualToString:item.identifier]) return;
    }
    [self.queue addObject:item];
    [self publishChange];
}

- (void)setRepeatMode:(EZMediaRepeatMode)repeatMode {
    _repeatMode = repeatMode;
    [[NSUserDefaults standardUserDefaults] setInteger:repeatMode
                                               forKey:@"EZMediaPlayerRepeatMode"];
    [self publishChange];
}

- (void)setShuffleEnabled:(BOOL)shuffleEnabled {
    _shuffleEnabled = shuffleEnabled;
    [[NSUserDefaults standardUserDefaults] setBool:shuffleEnabled
                                            forKey:@"EZMediaPlayerShuffleEnabled"];
    if (shuffleEnabled) [self shuffleQueue];
    [self publishChange];
}

- (void)shuffleQueue {
    for (NSUInteger i = self.queue.count; i > 1; i--) {
        [self.queue exchangeObjectAtIndex:i - 1
                      withObjectAtIndex:arc4random_uniform((uint32_t)i)];
    }
}

- (void)playNext {
    BOOL rebuiltForRepeatAll = NO;
    if (self.queue.count == 0) {
        // A community song at the end of its stream rolls into the next
        // song on its list instead of stopping (see
        // -continueCommunityPlaylist). This runs before repeat-all:
        // continuation already wraps the list, and rebuilding from
        // history first would loop the first two songs forever.
        if ([self continueCommunityPlaylist]) return;
        // Repeat-all: the queue starts over from what already played
        // (queue-advancing history only, oldest first), with the song
        // that just ended going to the back of the line. A one-song
        // playlist has empty history and still repeats.
        if (self.repeatMode == EZMediaRepeatModeAll &&
            self.currentItemAdvancesQueue && self.currentItem) {
            NSMutableArray<EZMediaPlayerItem *> *again = [NSMutableArray array];
            for (NSUInteger i = 0; i < self.history.count; i++) {
                if (i < self.historyAdvancesQueue.count &&
                    self.historyAdvancesQueue[i].boolValue) {
                    [again addObject:self.history[i]];
                }
            }
            [again addObject:self.currentItem];
            [self.history removeAllObjects];
            [self.historyAdvancesQueue removeAllObjects];
            self.queue = again;
            if (self.shuffleEnabled) [self shuffleQueue];
            rebuiltForRepeatAll = YES;
        } else {
            [self clearCurrentItemDeactivatingSession:YES];
            return;
        }
    }
    EZMediaPlayerItem *next = self.queue.firstObject;
    [self.queue removeObjectAtIndex:0];
    // After a repeat-all rebuild the outgoing song is already in the
    // queue; recording it into history again would play it twice at
    // the loop boundary.
    [self startItem:next recordingHistory:!rebuiltForRepeatAll advancesQueue:YES];
}

- (void)updateCommunityPlaylistSongs:(NSArray<NSDictionary *> *)songs {
    if (![songs isKindOfClass:[NSArray class]]) { self.communitySongs = nil; return; }
    // Elements come from parsed JSON; a non-dictionary entry would crash
    // the subscript reads in -advanceCommunityPlaylistBy:.
    NSMutableArray<NSDictionary *> *cleaned = [NSMutableArray arrayWithCapacity:songs.count];
    for (id song in songs) {
        if ([song isKindOfClass:[NSDictionary class]]) [cleaned addObject:song];
    }
    self.communitySongs = cleaned;
}

/// Rolls a finished (or skipped-past) community song into the next song
/// on the list the Music screen handed over, wrapping at the end of the
/// list like the screen's own steppers. The next song's stream is minted
/// by the server as the song starts — the play is registered in that
/// call, exactly like a row tap — so counts only ever reflect songs
/// actually started. Returns YES when a continuation is under way,
/// including one already in flight (the caller then leaves the finished
/// item loaded instead of unloading it); NO when the current item is
/// not a community song or the list gives no next song, and the caller
/// stops as usual.
- (BOOL)continueCommunityPlaylist {
    return [self advanceCommunityPlaylistBy:1 recordingHistory:YES insertLeavingIntoQueue:NO];
}

/// Moves within the community list by `offset` songs (wrapping), minting
/// the target's stream the same way auto-advance does. Used for next
/// (+1, via -continueCommunityPlaylist) and for previous (-1) when there
/// is no play history to go back through — e.g. the first song tapped in
/// the list, where "back" should still reach the song before it.
- (BOOL)advanceCommunityPlaylistBy:(NSInteger)offset
                  recordingHistory:(BOOL)recordingHistory
             insertLeavingIntoQueue:(BOOL)insertLeaving {
    NSString *identifier = self.currentItem.identifier;
    if (![identifier hasPrefix:@"community:"]) return NO;
    if (self.communityContinuationID) {
        // A stream is already being minted. Same direction: one step is
        // already coming, don't stop underneath it. Opposite direction:
        // the newer tap wins — supersede the in-flight mint (its
        // completion sees the generation move and stands down).
        if ((offset > 0) == (self.communityContinuationOffset > 0)) return YES;
        self.communityContinuationGeneration += 1;
        self.communityContinuationID = nil;
    }
    NSString *songID = [identifier substringFromIndex:@"community:".length];
    NSUInteger index = NSNotFound;
    for (NSUInteger i = 0; i < self.communitySongs.count; i++) {
        id candidate = self.communitySongs[i][@"id"];
        if ([candidate isKindOfClass:[NSString class]] && [candidate isEqualToString:songID]) { index = i; break; }
    }
    if (index == NSNotFound || self.communitySongs.count < 2) return NO;
    NSInteger count = (NSInteger)self.communitySongs.count;
    NSUInteger nextIndex = (NSUInteger)(((NSInteger)index + offset) % count + count) % (NSUInteger)count;
    if (offset > 0 && self.shuffleEnabled) {
        // Auto-advance honors shuffle like manual Next does: a random
        // song that isn't the one that just ended.
        do {
            nextIndex = arc4random_uniform((uint32_t)self.communitySongs.count);
        } while (nextIndex == index);
    }
    NSDictionary *nextSong = self.communitySongs[nextIndex];
    id nextRawID = nextSong[@"id"];
    if (![nextRawID isKindOfClass:[NSString class]] || [nextRawID length] == 0) return NO;
    NSString *nextID = nextRawID;
    self.communityContinuationID = nextID;
    self.communityContinuationOffset = offset;
    NSUInteger generation = ++self.communityContinuationGeneration;
    // Auto-advance starts from an item that already ended; a manual
    // previous/next starts from one still loaded and recoverable. A
    // failed mint may only unload the former.
    double length = self.duration;
    BOOL itemAlreadyEnded = (length > 0 && self.currentTime >= length - 1.0);
    __weak typeof(self) weakSelf = self;
    [[EZMusicService sharedService] registerCommunityPlayForSong:nextID
        completion:^(NSURL *streamURL, NSInteger playCount, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        // A newer opposite-direction tap superseded this mint.
        if (generation != strongSelf.communityContinuationGeneration) return;
        if ([strongSelf.communityContinuationID isEqualToString:nextID]) strongSelf.communityContinuationID = nil;
        // Whatever the user started while the stream was minted wins.
        if (![strongSelf.currentItem.identifier isEqualToString:identifier]) return;
        if (error || !streamURL) {
            // Transient failure: leave a still-loaded song playing so
            // the user can retry; only an item that had already ended
            // unloads, as auto-advance always has.
            if (itemAlreadyEnded) [strongSelf clearCurrentItemDeactivatingSession:YES];
            return;
        }
        BOOL pausedByUser = strongSelf.userRequestedPause;
        NSString *title = [nextSong[@"title"] isKindOfClass:[NSString class]] ? nextSong[@"title"] : @"";
        if (title.length == 0) title = @"Untitled song";
        NSString *artist = [nextSong[@"artist_credit"] isKindOfClass:[NSString class]] ? nextSong[@"artist_credit"] : @"";
        NSNumber *durationMs = [nextSong[@"duration_ms"] isKindOfClass:[NSNumber class]] ? nextSong[@"duration_ms"] : nil;
        EZMediaPlayerItem *item = [EZMediaPlayerItem itemWithIdentifier:[@"community:" stringByAppendingString:nextID]
                                                                  title:title
                                                               subtitle:artist
                                                                fileURL:streamURL
                                                           durationHint:durationMs.doubleValue / 1000.0];
        EZMediaPlayerItem *leaving = strongSelf.currentItem;
        [strongSelf startItem:item recordingHistory:recordingHistory advancesQueue:YES];
        // Pausing while the stream minted must not be overridden.
        if (pausedByUser) [strongSelf pause];
        if (insertLeaving && leaving && ![leaving.identifier isEqualToString:item.identifier]) {
            // The song we went back from is next in line again.
            [strongSelf.queue insertObject:leaving atIndex:0];
            [strongSelf publishChange];
        }
        NSString *coverURL = [nextSong[@"image_url"] isKindOfClass:[NSString class]] ? nextSong[@"image_url"] : @"";
        if (coverURL.length) {
            [[BRRemoteImageLoader shared] loadImageFromURLString:coverURL
                completion:^(UIImage *image) {
                EZMediaPlayerItem *live = strongSelf.currentItem;
                if (image && [live.identifier isEqualToString:item.identifier] && !live.artwork) {
                    live.artwork = image;
                    [strongSelf publishChange];
                }
            }];
        }
    }];
    return YES;
}

- (void)replaceUpNext:(NSArray<EZMediaPlayerItem *> *)items {
    NSMutableArray<EZMediaPlayerItem *> *cleaned = [NSMutableArray array];
    NSMutableSet<NSString *> *seenIdentifiers = [NSMutableSet set];
    if (self.currentItem) [seenIdentifiers addObject:self.currentItem.identifier];
    for (EZMediaPlayerItem *item in items) {
        if (![item isKindOfClass:[EZMediaPlayerItem class]] || !item.fileURL) continue;
        if ([seenIdentifiers containsObject:item.identifier]) continue;
        [seenIdentifiers addObject:item.identifier];
        [cleaned addObject:item];
    }
    self.queue = cleaned;
    if (self.shuffleEnabled) [self shuffleQueue];
    // Only the Music screen replaces Up Next, right after starting a song:
    // that anchors the playlist on the loaded song, so when it finishes the
    // queue rolls on. A one-shot that is loaded later turns this back off
    // (see -playItem:) without clearing the queue itself.
    if (self.currentItem) self.currentItemAdvancesQueue = YES;
    [self publishChange];
}

- (void)removeItemWithIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return;
    BOOL isCurrent = [self.currentItem.identifier isEqualToString:identifier];
    BOOL (^matches)(EZMediaPlayerItem *, NSUInteger, BOOL *) = ^BOOL(EZMediaPlayerItem *item, NSUInteger index, BOOL *stop) {
        return [item.identifier isEqualToString:identifier];
    };
    [self.queue removeObjectsAtIndexes:[self.queue indexesOfObjectsPassingTest:matches]];
    NSIndexSet *historyIndexes = [self.history indexesOfObjectsPassingTest:matches];
    [self.history removeObjectsAtIndexes:historyIndexes];
    [self.historyAdvancesQueue removeObjectsAtIndexes:historyIndexes];
    if (isCurrent) {
        [self playNext];   // Starts the next item, or stops and releases the session.
    } else {
        [self publishChange];
    }
}

- (void)playPrevious {
    if (!self.currentItem) return;
    EZMediaPlayerItem *previous = self.history.lastObject;
    if (self.currentTime > kEZMediaPlayerRestartThreshold) {
        [self seekToSeconds:0];
        return;
    }
    if (!previous) {
        // Nothing in history (first song tapped): go to the song before
        // this one in the community list instead of just restarting.
        if ([self advanceCommunityPlaylistBy:-1 recordingHistory:NO insertLeavingIntoQueue:YES]) return;
        [self seekToSeconds:0];
        return;
    }
    EZMediaPlayerItem *leaving = self.currentItem;
    BOOL previousAdvancesQueue = self.historyAdvancesQueue.lastObject.boolValue;
    [self.history removeLastObject];
    [self.historyAdvancesQueue removeLastObject];
    [self startItem:previous recordingHistory:NO advancesQueue:previousAdvancesQueue];
    // The one we left is next in line again.
    [self.queue insertObject:leaving atIndex:0];
    [self publishChange];
}

- (void)stop {
    [self.history removeAllObjects];
    [self.historyAdvancesQueue removeAllObjects];
    [self.queue removeAllObjects];
    [self clearCurrentItemDeactivatingSession:NO];
}

/// Unloads the current item. When `deactivate` is YES the audio session is
/// released too, so music from other apps can resume.
- (void)clearCurrentItemDeactivatingSession:(BOOL)deactivate {
    [self detachObservedItem];
    [self.player replaceCurrentItemWithPlayerItem:nil];
    self.currentItem = nil;
    self.currentItemAdvancesQueue = NO;
    self.errorMessage = nil;
    self.userRequestedPause = NO;
    if (deactivate) {
        [[AVAudioSession sharedInstance] setActive:NO
                                       withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                             error:nil];
    }
    [self refreshStateAndPublish];
}

- (void)detachObservedItem {
    AVPlayerItem *playerItem = self.observedPlayerItem;
    if (!playerItem) return;
    [playerItem removeObserver:self forKeyPath:@"status" context:kPlayerItemStatusContext];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:playerItem];
    [center removeObserver:self name:AVPlayerItemFailedToPlayToEndTimeNotification object:playerItem];
    self.observedPlayerItem = nil;
}

#pragma mark - Transport

- (void)togglePlayPause {
    if (self.state == EZMediaPlayerStatePlaying || self.state == EZMediaPlayerStateLoading) {
        [self pause];
    } else if (self.state == EZMediaPlayerStatePaused) {
        [self resume];
    }
}

- (void)pause {
    if (!self.currentItem) return;
    self.userRequestedPause = YES;
    [self.player pause];
    [self refreshStateAndPublish];
}

- (void)resume {
    if (!self.currentItem || self.state == EZMediaPlayerStateFailed) return;
    self.userRequestedPause = NO;
    NSError *sessionError = nil;
    // Re-assert the category, not just activation: another feature may have
    // switched the shared session to a mixable category while this item was
    // paused, and a mixable session never becomes the Now Playing app — the
    // song would play with no lock-screen or Control Center controls.
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:&sessionError];
    if (!sessionError) [[AVAudioSession sharedInstance] setActive:YES error:&sessionError];
    if (sessionError) {
        EZLogf(EZLogLevelWarning, @"Player", @"Could not reactivate audio session: %@", sessionError.localizedDescription);
    }
    [self startPlayerAtCurrentItemRate];
    [self refreshStateAndPublish];
}

- (void)seekToFraction:(double)fraction {
    if (!self.currentItem || self.state == EZMediaPlayerStateFailed) return;
    double length = self.duration;
    if (length <= 0) return;
    double clamped = MIN(MAX(fraction, 0.0), 1.0);
    [self seekToSeconds:clamped * length];
}

/// Seeks to an absolute position. Position 0 works even before the length is known.
- (void)seekToSeconds:(NSTimeInterval)seconds {
    if (!self.currentItem || self.state == EZMediaPlayerStateFailed) return;
    CMTime target = CMTimeMakeWithSeconds(MAX(seconds, 0), 600);
    __weak typeof(self) weakSelf = self;
    [self.player seekToTime:target toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
          completionHandler:^(BOOL finished) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf publishChange]; });
    }];
}

- (void)skipBySeconds:(NSTimeInterval)seconds {
    if (!self.currentItem || self.state == EZMediaPlayerStateFailed) return;
    double length = self.duration;
    double target = self.currentTime + seconds;
    if (length > 0 && target >= length - 0.1) {
        // Skipped past the end: same as finishing, including the queue rule.
        if (self.currentItemAdvancesQueue) [self playNext];
        else [self clearCurrentItemDeactivatingSession:YES];
        return;
    }
    [self seekToSeconds:target];
}

#pragma mark - State

/// Works out the state from the facts and tells everyone. Call after any change.
- (void)refreshStateAndPublish {
    AVPlayerItem *playerItem = self.observedPlayerItem;
    EZMediaPlayerState newState;

    if (!self.currentItem) {
        newState = EZMediaPlayerStateIdle;
    } else {
        if (playerItem.status == AVPlayerItemStatusFailed && self.errorMessage.length == 0) {
            self.errorMessage = [self friendlyMessageForError:playerItem.error];
        }
        if (self.errorMessage.length > 0) {
            newState = EZMediaPlayerStateFailed;
        } else if (!playerItem || playerItem.status == AVPlayerItemStatusUnknown) {
            newState = EZMediaPlayerStateLoading;
        } else {
            switch (self.player.timeControlStatus) {
                case AVPlayerTimeControlStatusPlaying:
                    newState = EZMediaPlayerStatePlaying; break;
                case AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate:
                    newState = EZMediaPlayerStateLoading; break;
                default:
                    newState = EZMediaPlayerStatePaused; break;
            }
        }
    }
    self.state = newState;
    if (newState == EZMediaPlayerStatePlaying || newState == EZMediaPlayerStatePaused)
        [self reclaimPlaybackCategoryIfNeeded];
    [self publishChange];
}

- (NSString *)friendlyMessageForError:(NSError *)error {
    NSString *reason = error.localizedDescription;
    return reason.length > 0 ? [NSString stringWithFormat:@"This audio couldn't be played: %@", reason]
                             : @"This audio couldn't be played.";
}

- (void)publishChange {
    [self updateNowPlayingInfo];
    [self updateRemoteCommandAvailability];
    [[NSNotificationCenter defaultCenter] postNotificationName:EZMediaPlayerDidUpdateNotification object:self];
}

/// Four times a second while playing, so progress bars move smoothly.
- (void)playbackTick {
    if (self.state != EZMediaPlayerStatePlaying) return;
    [self reclaimPlaybackCategoryIfNeeded];
    [[NSNotificationCenter defaultCenter] postNotificationName:EZMediaPlayerDidUpdateNotification object:self];
}

/// Other features share the audio session and set a mixable category for
/// their own sounds. While an item from this player is sounding, take the
/// policy back: a mixable session never becomes the Now Playing app, so a
/// song that loses the category also loses its lock-screen and Control
/// Center presence. Only acts when the category is actually wrong, so a
/// feature's short sound effect is at most cut once, on the next tick.
- (void)reclaimPlaybackCategoryIfNeeded {
    if (!self.currentItem) return;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    BOOL mixable = (session.categoryOptions & AVAudioSessionCategoryOptionMixWithOthers) != 0;
    if ([session.category isEqualToString:AVAudioSessionCategoryPlayback] && !mixable) return;
    NSError *sessionError = nil;
    [session setCategory:AVAudioSessionCategoryPlayback error:&sessionError];
    if (!sessionError) [session setActive:YES error:&sessionError];
    if (sessionError) {
        EZLogf(EZLogLevelWarning, @"Player", @"Could not reclaim playback category: %@", sessionError.localizedDescription);
    }
}

#pragma mark - KVO and AVFoundation notifications

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if (context == kPlayerItemStatusContext || context == kPlayerTimeControlContext) {
        // AVFoundation can call this on any thread.
        dispatch_async(dispatch_get_main_queue(), ^{ [self refreshStateAndPublish]; });
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (void)playerItemDidPlayToEnd:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (note.object != self.observedPlayerItem) return;   // a stale item
        if (self.repeatMode == EZMediaRepeatModeOne && self.currentItemAdvancesQueue) {
            [self seekToSeconds:0];
            [self resume];
            return;
        }
        if (self.currentItemAdvancesQueue) {
            [self playNext];   // With nothing queued this unloads and releases the session.
        } else {
            // A one-shot finished. The Up Next list belongs to the Music
            // screen's playlist; a clip or sound ending must not start it.
            [self clearCurrentItemDeactivatingSession:YES];
        }
    });
}

- (void)playerItemFailedToPlayToEnd:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (note.object != self.observedPlayerItem) return;
        self.errorMessage = [self friendlyMessageForError:note.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey]];
        [self refreshStateAndPublish];
    });
}

- (void)appDidEnterBackground:(NSNotification *)note {
    // The lock screen is decided as the app leaves. While this player is
    // playing, the playback tick keeps the session policy reclaimed; while
    // it is paused no tick runs, so a feature that flipped the shared
    // session to a mixable or Ambient category in the meantime would
    // leave the loaded song with no lock-screen or Control Center
    // presence. Take the policy back on the way out.
    if (self.currentItem) [self reclaimPlaybackCategoryIfNeeded];
}

- (void)audioSessionInterrupted:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        AVAudioSessionInterruptionType type =
            [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
        // AVPlayer pauses itself when an interruption begins and the KVO above
        // updates the buttons. On the way back, only restart what the user
        // hadn't paused on purpose, and only if the system says that is OK.
        if (type == AVAudioSessionInterruptionTypeEnded && self.currentItem && !self.userRequestedPause) {
            AVAudioSessionInterruptionOptions options =
                [note.userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
            if (options & AVAudioSessionInterruptionOptionShouldResume) [self resume];
        }
    });
}

/// A cover finished generating. Song items use the song's entry ID as their
/// identifier, so if it is the one loaded, show the cover on the lock screen.
- (void)musicArtworkDidUpdate:(NSNotification *)note {
    NSString *entryID = note.userInfo[EZMusicArtworkEntryIDKey];
    EZMediaPlayerItem *item = self.currentItem;
    if (entryID.length == 0 || !item || ![item.identifier isEqualToString:entryID]) return;
    item.artwork = [[EZMusicArtworkService sharedService] cachedArtworkForEntryID:entryID];
    [self publishChange];
}

- (void)audioRouteChanged:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        AVAudioSessionRouteChangeReason reason =
            [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
        // Headphones unplugged or a Bluetooth speaker turned off.
        if (reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable &&
            self.state == EZMediaPlayerStatePlaying) {
            [self pause];
        }
    });
}

#pragma mark - Lock screen and Control Center

- (void)configureRemoteCommandsIfNeeded {
    if (self.commandsConfigured) return;
    self.commandsConfigured = YES;
    [[UIApplication sharedApplication] beginReceivingRemoteControlEvents];

    MPRemoteCommandCenter *commandCenter = [MPRemoteCommandCenter sharedCommandCenter];
    [commandCenter.playCommand addTarget:self action:@selector(handlePlayCommand:)];
    [commandCenter.pauseCommand addTarget:self action:@selector(handlePauseCommand:)];
    [commandCenter.togglePlayPauseCommand addTarget:self action:@selector(handleTogglePlayPauseCommand:)];
    [commandCenter.stopCommand addTarget:self action:@selector(handleStopCommand:)];
    [commandCenter.nextTrackCommand addTarget:self action:@selector(handleNextTrackCommand:)];
    [commandCenter.previousTrackCommand addTarget:self action:@selector(handlePreviousTrackCommand:)];
    [commandCenter.changePlaybackPositionCommand addTarget:self action:@selector(handleChangePositionCommand:)];
    // No +/-15s skip buttons: iOS shows those instead of previous/next
    // track whenever the skip commands are enabled, and a 15s seek back
    // can never reach the previous song. Track buttons only.
    commandCenter.skipForwardCommand.enabled = NO;
    commandCenter.skipBackwardCommand.enabled = NO;
    commandCenter.seekForwardCommand.enabled = NO;
    commandCenter.seekBackwardCommand.enabled = NO;
}

- (MPRemoteCommandHandlerStatus)handlePreviousTrackCommand:(MPRemoteCommandEvent *)event {
    if (!self.currentItem) return MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
    dispatch_async(dispatch_get_main_queue(), ^{ [self playPrevious]; });
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)handlePlayCommand:(MPRemoteCommandEvent *)event {
    if (!self.currentItem) return MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
    dispatch_async(dispatch_get_main_queue(), ^{ [self resume]; });
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)handlePauseCommand:(MPRemoteCommandEvent *)event {
    if (!self.currentItem) return MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
    dispatch_async(dispatch_get_main_queue(), ^{ [self pause]; });
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)handleTogglePlayPauseCommand:(MPRemoteCommandEvent *)event {
    if (!self.currentItem) return MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
    dispatch_async(dispatch_get_main_queue(), ^{ [self togglePlayPause]; });
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)handleStopCommand:(MPRemoteCommandEvent *)event {
    if (!self.currentItem) return MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self stop];
        [[AVAudioSession sharedInstance] setActive:NO
                                       withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                             error:nil];
    });
    return MPRemoteCommandHandlerStatusSuccess;
}

/// Whether Next has anywhere to go. At the true end the button stays
/// visible (so iOS keeps showing track buttons) but must not unload
/// the current item — an accidental lock-screen Next would lose the
/// clip and its position. End-of-item advance still stops as before;
/// that path calls -playNext directly, not this handler.
- (BOOL)hasNextTrack {
    if (!self.currentItem) return NO;
    if (self.queue.count > 0) return YES;
    if ([self.currentItem.identifier hasPrefix:@"community:"] &&
        self.communitySongs.count >= 2) return YES;
    return self.repeatMode == EZMediaRepeatModeAll &&
           self.currentItemAdvancesQueue;
}

- (MPRemoteCommandHandlerStatus)handleNextTrackCommand:(MPRemoteCommandEvent *)event {
    if (![self hasNextTrack]) return MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
    dispatch_async(dispatch_get_main_queue(), ^{ [self playNext]; });
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)handleChangePositionCommand:(MPChangePlaybackPositionCommandEvent *)event {
    if (!self.currentItem) return MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
    NSTimeInterval requestedPosition = event.positionTime;
    dispatch_async(dispatch_get_main_queue(), ^{
        double length = self.duration;
        if (length > 0) [self seekToFraction:requestedPosition / length];
    });
    return MPRemoteCommandHandlerStatusSuccess;
}

- (void)updateRemoteCommandAvailability {
    if (!self.commandsConfigured) return;
    MPRemoteCommandCenter *commandCenter = [MPRemoteCommandCenter sharedCommandCenter];
    BOOL hasItem = (self.currentItem != nil);
    commandCenter.playCommand.enabled = hasItem;
    commandCenter.pauseCommand.enabled = hasItem;
    commandCenter.togglePlayPauseCommand.enabled = hasItem;
    commandCenter.stopCommand.enabled = hasItem;
    commandCenter.changePlaybackPositionCommand.enabled = hasItem;
    // Always offer track buttons while something is loaded: previous
    // restarts the item (or goes back through history / the community
    // list), next advances the queue / community list and stops at the
    // true end. Skip-interval commands stay disabled so iOS never swaps
    // these for +/-15s seek buttons.
    commandCenter.nextTrackCommand.enabled = hasItem;
    commandCenter.previousTrackCommand.enabled = hasItem;
    commandCenter.skipForwardCommand.enabled = NO;
    commandCenter.skipBackwardCommand.enabled = NO;
    commandCenter.seekForwardCommand.enabled = NO;
    commandCenter.seekBackwardCommand.enabled = NO;
}

- (void)updateNowPlayingInfo {
    MPNowPlayingInfoCenter *infoCenter = [MPNowPlayingInfoCenter defaultCenter];
    EZMediaPlayerItem *item = self.currentItem;
    if (!item) {
        infoCenter.nowPlayingInfo = nil;
        return;
    }
    // Publish and claim as one operation. iOS only surfaces the Now
    // Playing card for an app whose session is an active, non-mixable
    // Playback session at the moment the info lands; other features
    // share this session and can leave it mixable or inactive between
    // the play call and a later republish (a cover arriving, a seek
    // finishing), so re-assert the claim here instead of trusting that
    // an earlier setup still holds.
    AVAudioSession *session = [AVAudioSession sharedInstance];
    BOOL mixable = (session.categoryOptions & AVAudioSessionCategoryOptionMixWithOthers) != 0;
    NSError *sessionError = nil;
    if (![session.category isEqualToString:AVAudioSessionCategoryPlayback] || mixable) {
        [session setCategory:AVAudioSessionCategoryPlayback error:&sessionError];
    }
    if (!sessionError) [session setActive:YES error:&sessionError];
    if (sessionError) {
        EZLogf(EZLogLevelWarning, @"Player", @"Could not claim session for Now Playing: %@", sessionError.localizedDescription);
    }
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = item.title;
    info[MPMediaItemPropertyArtist] = item.subtitle.length > 0 ? item.subtitle : @"EZCompleteAI";
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(self.currentTime);
    info[MPNowPlayingInfoPropertyPlaybackRate] = @(self.state == EZMediaPlayerStatePlaying ? item.playbackRate : 0.0);
    info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = @(item.playbackRate);
    double length = self.duration;
    if (length > 0) info[MPMediaItemPropertyPlaybackDuration] = @(length);
    UIImage *artworkImage = item.artwork;
    if (artworkImage) {
        // The block is called by the system at whatever size it needs; the
        // stored cover is small and square, so returning it as-is is fine.
        info[MPMediaItemPropertyArtwork] = [[MPMediaItemArtwork alloc]
            initWithBoundsSize:artworkImage.size
                requestHandler:^UIImage * _Nonnull(CGSize size) { return artworkImage; }];
    }
    infoCenter.nowPlayingInfo = info;
}

/// One-shot diagnostic for the missing lock-screen / Control Center
/// player: two seconds after an item starts, read back the session
/// category and the published info and report what the device actually
/// holds. The card has been reported missing on builds where every
/// setup step in this file reads correct, so the next step needs the
/// device's own facts instead of another guess. Fires once per started
/// item, and only while that item is still the loaded one.
- (void)scheduleNowPlayingProbeForItem:(EZMediaPlayerItem *)item {
    NSString *identifier = item.identifier;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        EZMediaPlayerManager *strongSelf = weakSelf;
        if (!strongSelf || ![strongSelf.currentItem.identifier isEqualToString:identifier]) return;
        AVAudioSession *session = [AVAudioSession sharedInstance];
        NSDictionary *info = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
        BOOL categoryOK = [session.category isEqualToString:AVAudioSessionCategoryPlayback] &&
                          (session.categoryOptions & AVAudioSessionCategoryOptionMixWithOthers) == 0;
        NSString *message = [NSString stringWithFormat:@"category=%@ options=%lu state=%ld info=%@ title=%@",
                             session.category, (unsigned long)session.categoryOptions,
                             (long)strongSelf.state, info ? @"set" : @"nil",
                             info[MPMediaItemPropertyTitle] ? @"set" : @"missing"];
        [EZAppErrorReporter reportSource:@"now_playing_probe"
                                    code:(categoryOK && info) ? @"probe_ok" : @"probe_bad"
                                 message:message];
    });
}

@end
