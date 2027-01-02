// BRStarlightOdysseyAudio.h
// EZCompleteUI — Starlight Odyssey slot
//
// The music is the supplied recording (so_theme.mp3.b64.part1...21 in
// Resources/sounds, exactly as sent, looping); the sound effects are
// synthesized in code, with laser sweeps, blips and glassy chimes. The
// synthesized arpeggio remains only as a fallback if the music parts are
// ever missing. The scatter notes climb a
// pentatonic scale, a drum roll builds from the second warp star, and five
// stars trigger a klaxon-and-chimes celebration. The recorded sounds are
// the shuttle launch that plays when the free-spins bonus triggers, the
// rocket launch that plays when rockets land on a winning payline, and the
// moon recordings that play when a moon line lands (the short one for
// three or four across, the long one for five) and the satellite radio
// recording that plays when satellites land on a winning payline; they
// ride as base64 text in Resources/sounds
// (so_shuttle_launch.mp3.b64.part1/2, so_rocket_launch.mp3.b64.part1/2/3,
// so_moon_hit.mp3.b64.part1/2/3, so_moon_short.m4a.b64.part1,
// so_satellite_radio.mp3.b64.part1/2),
// exactly as supplied, and decode on first use.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface BRStarlightOdysseyAudio : NSObject

/// YES once every sound has been synthesized and the engine is running.
@property (nonatomic, readonly) BOOL ready;
/// Mutes/unmutes everything without tearing the engine down.
@property (nonatomic, assign) BOOL muted;
/// Per-machine mix levels, 0...1, applied live. Defaults are the
/// shipped mix: music 0.80, effects scale 0.65 (reel-stop and the
/// warp-star bell keep their lower relative levels under the scale).
/// Mute silences everything regardless of these.
@property (nonatomic, assign) float musicVolume;
@property (nonatomic, assign) float effectsVolume;
/// Called on the main queue when synthesis finishes.
@property (nonatomic, copy, nullable) dispatch_block_t onReady;

/// Starts background synthesis and brings up the audio engine. Safe to call
/// more than once.
- (void)prepare;
/// Stops everything and releases the engine.
- (void)shutdown;
/// Restarts the engine (and the music, if it was playing) after the app comes
/// back from the background or another app took the audio session.
- (void)resume;

// Music
- (void)startThemeBonus:(BOOL)bonus;
- (void)stopTheme;
/// Lowers the music so effects and the drum roll read clearly.
- (void)duckTheme:(BOOL)duck;

// Reels
- (void)playSpinStart;
- (void)playReelStop:(NSInteger)reelIndex;

// Scatter build-up
/// 0...4. Same bell each time, one pentatonic step higher per hat.
- (void)playScatterNoteAtIndex:(NSInteger)index;
/// level 1...3. Call again with a higher level as more hats land.
- (void)startDrumRollLevel:(NSInteger)level;
- (void)stopDrumRoll;
- (void)playCrash;
- (void)playBonusFanfare;
/// The supplied shuttle-launch recording, played when the free-spins bonus
/// triggers (3+ warp stars, retriggers included). Ducks the theme while it
/// plays and restarts cleanly if it retriggers over itself. Falls back to
/// the synthesized fanfare if the recording is ever missing from the bundle.
- (void)playBonusLaunch;
/// Five hats: siren, ringing bells, taiko and gongs (about 5 seconds).
- (void)playAlarmCelebration;
- (void)playNearMissSigh;

// Wins
/// The supplied rocket-launch recording, layered over the usual fanfare
/// and win sounds when rockets land on a winning payline. Ducks the theme
/// while it plays and restarts cleanly if it retriggers over itself. If
/// the recording is ever missing from the bundle this is silent and the
/// fanfare and win sounds that already played carry the moment on their
/// own.
- (void)playRocketLaunch;
/// ratio = payout / total bet.
- (void)playWinForPayoutRatio:(double)ratio;
/// The supplied long moon recording, layered over the usual win sounds
/// when a moon line lands five across. Ducks the theme while it plays
/// and restarts cleanly if it retriggers over itself. If the recording is
/// ever missing from the bundle this is silent and the win sounds that
/// already played carry the moment on their own.
- (void)playMoonHit;
/// The supplied short moon recording, layered over the usual win sounds
/// when the longest moon line lands three or four across. Same ducking,
/// retrigger and missing-recording behaviour as the long one, through
/// its own player, so the two never cut each other off.
- (void)playMoonShort;
/// The supplied satellite radio recording, layered over the usual win
/// sounds when satellites land on a winning payline. The longest line
/// sets how much of the eight-second recording plays: three seconds
/// for three satellites, four for four, and five for five, fading out
/// over the last half second so the trim never chops mid-sound. Ducks
/// the theme while it plays and restarts cleanly if it retriggers over
/// itself, through its own player, so it coexists with the rocket and
/// moon recordings. If the recording is ever missing from the bundle
/// this is silent and the win sounds carry the moment on their own.
- (void)playSatelliteRadioForMatches:(NSInteger)matches;

// Hat shuffle bonus
- (void)playCardFlip;
- (void)playCardPick;
- (void)playMultiplierReveal:(NSInteger)multiplier;

@end

NS_ASSUME_NONNULL_END
