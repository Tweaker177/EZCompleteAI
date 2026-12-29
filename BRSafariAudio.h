// BRSafariAudio.h
// EZCompleteUI — Safari slot
//
// Music and effects are synthesized in code: a marimba / bamboo-flute / log-drum
// groove in A minor pentatonic, drum-and-wind reel sounds, camera shutters, a
// journal-stamp chime and bell fanfares. The animal calls are optional sound
// files in Resources/sounds/ named sf-monkey, sf-elephant, sf-giraffe,
// sf-leopard and sf-boar (caf, mp3, m4a or wav).

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface BRSafariAudio : NSObject

@property (nonatomic, readonly) BOOL ready;
@property (nonatomic, assign) BOOL muted;
@property (nonatomic, copy, nullable) dispatch_block_t onReady;

- (void)prepare;
- (void)shutdown;
- (void)resume;

// Music
- (void)startThemeTurbo:(BOOL)turbo;   // YES = faster bonus tempo
- (void)stopTheme;
- (void)duckTheme:(BOOL)duck;

// Reels
- (void)playSpinStart;
- (void)playReelStop:(NSInteger)reelIndex;

// Cameras (scatters)
/// 0...4. One pentatonic step higher per camera.
- (void)playShutterAtIndex:(NSInteger)index;
- (void)playNearMissSigh;
/// Anticipation log-drum roll from the second camera until the spin settles.
- (void)startDrumRollLevel:(NSInteger)level;
- (void)stopDrumRoll;
/// A camera flying off the reels into the film meter; `index` raises the pitch.
- (void)playFilmWhooshAtIndex:(NSInteger)index;
- (void)playMeterCharge;
- (void)playMeterBoom;

// Wild suns
- (void)playWildDrop;
- (void)playSunFanfare;
/// All five reels suns (about 5 seconds).
- (void)playJackpotCelebration;

// Field journal (free spins)
- (void)playJournalStamp;

// Animals
/// animal: "monkey", "elephant", "giraffe", "leopard" or "boar". Plays
/// Resources/sounds/sf-<animal>.(caf|mp3|m4a|wav); silent if absent.
- (void)playAnimalCall:(NSString *)animal;
- (void)stopAnimalCalls;

// Wins
/// ratio = payout / total bet.
- (void)playWinForPayoutRatio:(double)ratio;

@end

NS_ASSUME_NONNULL_END
