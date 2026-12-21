// BRNitroRallyAudio.h
// EZCompleteUI — Nitro Rally
//
// Music and most effects are synthesized in code: a driving synthwave
// groove, tyre thumps, a flag-drop thud with flutter, and siren-and-bells
// for an all-flags jackpot. Two real race-car samples ride as .b64 text:
// a short rev burst for each nitro canister (pitched up per canister,
// replacing the old synth zing) and a longer drive-by that opens and
// closes the free-spins race.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface BRNitroRallyAudio : NSObject

/// YES once every sound has been synthesized and the engine is running.
@property (nonatomic, readonly) BOOL ready;
/// Mutes/unmutes everything without tearing the engine down.
@property (nonatomic, assign) BOOL muted;
/// Called on the main queue when synthesis finishes.
@property (nonatomic, copy, nullable) dispatch_block_t onReady;

- (void)prepare;
- (void)shutdown;
- (void)resume;

// Music
- (void)startThemeTurbo:(BOOL)turbo;
- (void)stopTheme;
- (void)duckTheme:(BOOL)duck;

// Reels
- (void)playSpinStart;
- (void)playReelStop:(NSInteger)reelIndex;

// Nitro build-up
/// 0...4. Race-car rev burst, one pentatonic step higher per canister.
- (void)playNitroNoteAtIndex:(NSInteger)index;
/// The longer race-car drive-by: free-spins race intro and exit.
- (void)playRaceCarDriveBy;
/// Cuts the drive-by short (race intro skipped).
- (void)stopRaceCarDriveBy;
/// level 1...3. Plays Resources/sounds/engine-rev.caf (louder/higher per level); silent if the file is absent.
- (void)startRevLevel:(NSInteger)level;
- (void)stopRev;
- (void)playCrash;
- (void)playNearMissSigh;

// Flag wilds
- (void)playWildDrop;
- (void)playFlagFanfare;
/// All five reels flags: siren, bells and engine flybys (about 5 seconds).
- (void)playJackpotCelebration;

// Nitro meter
/// A canister flying off the reels into the meter; `index` raises the pitch.
- (void)playNitroWhooshAtIndex:(NSInteger)index;
- (void)playMeterCharge;
- (void)playMeterBoom;

// Wins
/// ratio = payout / total bet.
- (void)playWinForPayoutRatio:(double)ratio;

@end

NS_ASSUME_NONNULL_END
