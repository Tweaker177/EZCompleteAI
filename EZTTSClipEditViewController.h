//
//  EZTTSClipEditViewController.h
//  EZTTSLibrary
//
//  Expanded editing view for a single archived clip — or, via
//  -initWithSoundEntry:, a generated sound from the Sounds library:
//   - Waveform range tools: insert silence, trim to the selection,
//     fade the selection in or out, and peak-normalize the selection.
//   - Speed: baked into the audio on Apply.
//   - Effects (pitch, reverb, echo, EQ, filter, reverse, compressor,
//     overdub): applied to the selection or the whole clip.
//   - Change voice (TTS clips only): hands off to the compose screen,
//     prefilled, for an actual regeneration (voice changes require new
//     audio — nothing in this view fakes that).
//   - Background scene level (TTS scene clips only).
//  Save convention in both libraries: edits go to an on-disk draft
//  and nothing reaches the library until Save, which offers Save as
//  New (fresh entry, original untouched) or Overwrite Original. The
//  draft survives leaving the editor, so unsaved edits are
//  recoverable until saved or explicitly discarded; leaving with
//  unsaved edits asks Keep Editing / Save / Discard in a styled card.
//

#import <UIKit/UIKit.h>
#import "EZTTSManifestEntry.h"

@class EZSoundManifestEntry;

NS_ASSUME_NONNULL_BEGIN

@interface EZTTSClipEditViewController : UIViewController

- (instancetype)initWithEntry:(EZTTSManifestEntry *)entry;

/// Opens the editor on a generated sound instead of a TTS clip. Every
/// editing tool works the same and results archive into the Sounds
/// library under the same save convention; the Change Voice section is
/// hidden (it regenerates speech, which makes no sense for a sound)
/// and the background-scene section never applies.
- (instancetype)initWithSoundEntry:(EZSoundManifestEntry *)entry;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
