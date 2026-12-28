// BRPenguinParadeAudio.h
// EZCompleteUI — Penguin Parade 
//
// Recorded theme songs stream from the shared-game-assets storage
// bucket and cache on disk (the synthesized theme covers until one
// lands). Penguin Parade has two that alternate: each entry starts the
// track that did not play last, and when a track ends the other takes
// over, so a long session hears both. Midnight Foundry has one track
// that restarts itself at the end.
// Effects are synthesized in code: penguin honks, egg knocks, cracks
// and chick chirps. Each scatter egg hits the same bass stab, pitched up a
// pentatonic step; a drum roll builds from the second egg, and five eggs
// trigger an alarm-and-bells celebration.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface BRPenguinParadeAudio : NSObject

/// YES once every sound has been synthesized and the engine is running.
@property (nonatomic, readonly) BOOL ready;
/// Mutes/unmutes everything without tearing the engine down. This is
/// the global slot sound setting; it silences music and effects alike,
/// whatever the two toggles below say.
@property (nonatomic, assign) BOOL muted;
/// Theme music only (the recorded tracks, or the synthesized theme
/// covering for them). Default YES.
@property (nonatomic, assign) BOOL musicEnabled;
/// Spin/win/scatter and every other effect only. Default YES.
@property (nonatomic, assign) BOOL soundEffectsEnabled;
/// Called on the main queue when synthesis finishes.
@property (nonatomic, copy, nullable) dispatch_block_t onReady;

/// The Midnight Foundry variant: same engine, industrial sound set
/// (recorded foundry theme, impacts and fanfares instead of the
/// music box).
- (instancetype)initForMidnightFoundry;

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
/// 0...4. Same bass stab each time, one pentatonic step higher per egg.
- (void)playScatterNoteAtIndex:(NSInteger)index;
/// level 1...3. Call again with a higher level as more eggs land.
- (void)startDrumRollLevel:(NSInteger)level;
- (void)stopDrumRoll;
- (void)playCrash;
- (void)playBonusFanfare;
/// Five eggs: siren, ringing bells, taiko and gongs (about 5 seconds).
- (void)playAlarmCelebration;
- (void)playNearMissSigh;

// Egg meter
/// An egg flying off the reels into the meter; `index` raises the pitch for each successive egg.
- (void)playEggWhooshAtIndex:(NSInteger)index;
- (void)playMeterCharge;
- (void)playMeterBoom;

// Wins
/// ratio = payout / total bet.
- (void)playWinForPayoutRatio:(double)ratio;

// Egg-hatch bonus
- (void)playPenguinHonk;
- (void)playEggWobble;
- (void)playEggCrack;
- (void)playHatchlingChirp;
- (void)playMultiplierReveal:(NSInteger)multiplier;

@end

NS_ASSUME_NONNULL_END
