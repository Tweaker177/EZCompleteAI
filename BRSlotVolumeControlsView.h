#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Per-machine Music / Sound FX volume sliders, shared by every slot
/// machine. Values persist in NSUserDefaults keyed by machine id
/// (BRSlotVolume.<machine>.music / .fx), so each machine keeps its own
/// mix. The host supplies localized labels and applies changes live
/// through `changeHandler`; mute stays the host's own toggle and
/// silences everything regardless of these levels.
@interface BRSlotVolumeControlsView : UIView

/// Fired on every slider movement with the new 0...1 levels, already
/// persisted. Apply immediately; no restart.
@property (nonatomic, copy, nullable) void (^changeHandler)(float musicVolume, float effectsVolume);

- (instancetype)initWithMachineID:(NSString *)machineID
                     musicLabel:(NSString *)musicLabel
                   effectsLabel:(NSString *)effectsLabel
                  defaultMusic:(float)defaultMusic
                defaultEffects:(float)defaultEffects;

/// Stored level for a machine, or the default when never adjusted.
+ (float)musicVolumeForMachineID:(NSString *)machineID defaultVolume:(float)defaultVolume;
+ (float)effectsVolumeForMachineID:(NSString *)machineID defaultVolume:(float)defaultVolume;

@end

NS_ASSUME_NONNULL_END
