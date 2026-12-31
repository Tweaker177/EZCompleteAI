// helpers.h
// EZCompleteUI
//
// Replacement header focused on safer routing, saner memory metadata,
// and backwards-compatible decoding of legacy memory entries.
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, EZLogLevel) {
    EZLogLevelDebug   = 0,
    EZLogLevelInfo    = 1,
    EZLogLevelWarning = 2,
    EZLogLevelError   = 3,
};

NSString *EZLogGetPath(void);
void EZLog(EZLogLevel level, NSString *tag, NSString *message);
// Log redaction: collapses image payloads (data: URLs and long base64
// runs, anywhere in a string or nested in dictionaries/arrays) to a
// short "<image attached: <mime>, <size>>" placeholder with the decoded
// byte size. Anything that can carry an image must pass through one of
// these before it is logged. EZLog/EZHelperLog additionally cap every
// entry at 8192 chars as a backstop.
NSString *EZLogRedactedString(NSString *text);
id EZLogRedactedObject(id object);
// Result-facing sibling of the log redactor, sharing the same
// detection: data: URLs, long base64 runs, and line-wrapped base64
// blocks collapse to a short "[base64 omitted, ~<size>]" marker with
// the decoded byte size. Used on text that is about to be handed to
// a model (e.g. a local file result) so binary bulk never rides into
// the conversation as page after page of base64, while the text
// around a blob stays intact and complete.
NSString *EZBase64RedactedString(NSString *text);
#define EZLogf(level, tag, fmt, ...) EZLog((level),(tag),[NSString stringWithFormat:(fmt),##__VA_ARGS__])
void EZLogRotateIfNeeded(NSUInteger maxBytes);

/// Lightly blurred, slightly saturated copy of picker art for use as a
/// screen backdrop. On iOS 16+ this is the usual Core Image gaussian;
/// on iOS 15 it must NOT touch CIContext at all: on A9 hardware
/// (iPhone8,2, iOS 15.8.8) creating one -- even with
/// kCIContextUseSoftwareRenderer -- still enters the GLContext path
/// and segfaults under memory pressure in viewDidLoad (7.2.62 crash).
/// The iOS 15 path approximates the blur on the CPU by downscaling
/// hard and letting the image view scale it back up. Returns the
/// original image if anything fails; never nil for non-nil input.
UIImage * _Nullable EZBlurredBackdropImage(UIImage * _Nullable image);

/// Activates an audio session suitable for audible app playback.  Call this
/// immediately before AVAudioPlayer or AVSpeechSynthesizer playback so a
/// previous recording/dictation session cannot leave output muted.
BOOL EZActivatePlaybackAudioSession(NSError * _Nullable * _Nullable error);

/// Installs the standard Done bar above the keyboard for a text field
/// or text view, so every keyboard in the app can be dismissed with
/// the check/Done button — multi-line views (Return inserts a
/// newline), number pads (no Return key at all), and single-line
/// fields whose Return key has no delegate action otherwise trap the
/// keyboard over the buttons underneath. The system Done item is
/// localized by iOS, so no strings are needed. An input that already
/// has an accessory view keeps it.
void EZInstallKeyboardDoneBar(id _Nullable input);

/// Height of the input accessory view (the Done bar) on whichever
/// input is currently first responder in `view`'s window, or 0 when
/// there is none. Keyboard notification frames report the keyboard
/// itself; the accessory bar sits above that frame, so layout that
/// lifts content by the reported frame alone leaves the bottom of
/// the content covered by the bar.
CGFloat EZKeyboardAccessoryHeight(UIView * _Nullable view);

/// How much of `view`'s height the keyboard covers, counting the
/// accessory bar above it. `keyboardFrameInWindow` is the frame from
/// a keyboard notification (UIKeyboardFrameEndUserInfoKey). Returns
/// 0 when the keyboard does not overlap the view at all, so a
/// floating or hardware keyboard never lifts content.
CGFloat EZKeyboardOverlapInView(UIView * _Nullable view,
                                CGRect keyboardFrameInWindow);

NSString *EZHelperLogGetPath(void);
void EZHelperLog(NSString *tag, NSString *message);
void EZHelperLogRotateIfNeeded(NSUInteger maxBytes);

/// Display/write cleanup for log text: removes a legacy
/// "SYSTEM PROMPT:" section (including any EXAMPLES inside it) up to
/// the next QUERY / USER MESSAGE / RESPONSE section, renaming a legacy
/// USER MESSAGE header to QUERY. Helper entries announce the helper,
/// the query and the memories instead of repeating the standing
/// system prompt on every call.
NSString *EZLogTextByRemovingSystemPromptSections(NSString *text);

/// Human name for a helper pipeline stage tag, e.g. "Stage3-Ranker"
/// becomes "Memory ranker helper". Used to announce which helper
/// produced a log entry.
NSString *EZHelperDisplayNameForStageTag(NSString *stageTag);

/// Color for a log section header line ("HELPER:", "QUERY:",
/// "MEMORIES:", "RESPONSE:", ...), or nil for an unrecognized header.
/// Shared by the Helper Log and System Log so sections read the same
/// in both viewers.
UIColor * _Nullable EZLogSectionColorForHeader(NSString *header);

typedef NS_ENUM(NSInteger, EZRoutingTier) {
    EZRoutingTierDirect       = 1,
    EZRoutingTierSimple       = 2,
    EZRoutingTierMemory       = 3,
    EZRoutingTierFullHistory  = 4,
    EZRoutingTierFullThread   = 5,
};

@interface EZContextResult : NSObject
@property (nonatomic, assign) EZRoutingTier tier;
@property (nonatomic, assign) BOOL needsContext;
@property (nonatomic, copy) NSString *reason;
@property (nonatomic, copy) NSString *finalPrompt;
@property (nonatomic, assign) NSInteger estimatedTokens;
@property (nonatomic, copy, nullable) NSString *shortCircuitAnswer;
@property (nonatomic, strong, nullable) NSArray<NSDictionary *> *injectedHistory;
@property (nonatomic, assign) float confidence;
@end

@interface EZChatThread : NSObject
@property (nonatomic, copy) NSString *threadID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *displayText;
@property (nonatomic, strong) NSArray<NSDictionary *> *chatContext;
@property (nonatomic, copy) NSString *modelName;
@property (nonatomic, copy) NSString *createdAt;
@property (nonatomic, copy) NSString *updatedAt;
@property (nonatomic, strong) NSArray<NSString *> *attachmentPaths;
@property (nonatomic, copy, nullable) NSString *lastImageLocalPath;
@property (nonatomic, copy, nullable) NSString *lastVideoLocalPath;
- (NSDictionary *)toDictionary;
+ (nullable instancetype)fromDictionary:(NSDictionary *)dict;
@end

/// Backwards compatible analyzer. `chatKey` now acts only as a fallback current-thread ID.
void analyzePromptForContext(NSString *userPrompt,
                             NSString * _Nullable memoryContext,
                             NSString *apiKey,
                             NSString * _Nullable chatKey,
                             void (^completion)(EZContextResult *result));

/// Attachment-aware routing variant. `imageDataURLs` contains prepared image
/// data URLs for the current unsent turn; files are represented in userPrompt
/// by their extracted text.
void analyzePromptForContextWithImages(NSString *userPrompt,
                                       NSString * _Nullable memoryContext,
                                       NSArray<NSString *> * _Nullable imageDataURLs,
                                       NSString *apiKey,
                                       NSString * _Nullable chatKey,
                                       void (^completion)(EZContextResult *result));

NSString *EZMemoryGetPath(void);

/// Legacy-compatible wrapper. `chatKey` is treated as promptID.
void createMemoryFromCompletion(NSString *userPrompt,
                                NSString *assistantReply,
                                NSString *apiKey,
                                NSString * _Nullable chatKey,
                                NSArray<NSString *> * _Nullable attachmentPaths,
                                void (^completion)(NSString * _Nullable entry));

/// Preferred API for new code.
/// `promptID` identifies the summarized exchange.
/// `threadID` identifies the source thread containing the real full context.
void EZCreateMemoryEntry(NSString *userPrompt,
                         NSString *assistantReply,
                         NSString *apiKey,
                         NSString * _Nullable promptID,
                         NSString * _Nullable threadID,
                         NSArray<NSString *> * _Nullable attachmentPaths,
                         void (^completion)(NSString * _Nullable entry));

/// Song variant: the caller that finished a song passes its entry ID, which
/// is stored on the memory as structured data (songEntryIDs) — guaranteed by
/// code, never left for the summarizer to keep or drop in the prose summary.
void EZCreateSongMemory(NSString *userPrompt,
                        NSString *assistantReply,
                        NSString *apiKey,
                        NSString * _Nullable threadID,
                        NSString * _Nullable entryID,
                        void (^completion)(NSString * _Nullable entry));

/// Sound variant: the caller that created a sound passes its entry ID, which
/// is stored on the memory as structured data (soundEntryIDs) — guaranteed by
/// code, never left for the summarizer to keep or drop in the prose summary.
void EZCreateSoundMemory(NSString *userPrompt,
                         NSString *assistantReply,
                         NSString *apiKey,
                         NSString * _Nullable threadID,
                         NSString * _Nullable entryID,
                         void (^completion)(NSString * _Nullable entry));

/// Deterministic backfill for music videos finished before completion
/// indexing existed: scans saved threads for successful music-video
/// events with no memory naming the video file, and writes those
/// memories directly (no summarizer call, no charge). Idempotent —
/// deduplicated by video filename. Returns how many were added.
NSUInteger EZBackfillMusicVideoMemories(void);

/// Explicit fact save for the chat memory tool (update_memory): stores
/// `fact` verbatim as an important-memory entry WITHOUT the summarizer, so what the
/// user asked to remember is exactly what is kept and later recalled.
/// The entry also carries the fact under `explicitFact` so a later
/// forget can match it exactly. completion reports whether a new entry
/// was written (NO when the fact was empty or already stored).
void EZCreateExplicitMemory(NSString *fact,
                            NSString * _Nullable threadID,
                            void (^completion)(BOOL saved));

/// Forget counterpart: removes every important-memory entry whose stored fact
/// (explicitFact) or summary contains `text`, case-insensitive.
/// completion reports how many entries were removed.
void EZForgetMemoryMatching(NSString *text,
                            void (^completion)(NSUInteger removed));

/// Snapshot-scoped forget for the confirmation gate: removes exactly
/// the entries in `entries` — the copies EZMemoryEntriesMatching
/// returned when the prompt was built — and nothing else. An entry
/// saved after the dry run survives even if it would match today.
/// Entries are identified by the pair (timestamp, explicitFact),
/// falling back to (timestamp, summary); snapshot entries that no
/// longer exist are no-ops. Like EZForgetMemoryMatching, the needle
/// is registered first so an in-flight save stays invalidated.
/// completion reports how many entries were removed.
void EZForgetMemoryEntries(NSString *text,
                           NSArray<NSDictionary *> *entries,
                           void (^completion)(NSUInteger removed));

/// Dry run for the forget confirmation gate: returns copies of the
/// entries a forget of `text` WOULD remove, changing nothing — no
/// deletion, no registration. The gate shows these to the user so what
/// they confirm is exactly what would go.
NSArray<NSDictionary *> *EZMemoryEntriesMatching(NSString *text);

/// Registers `text`'s needle in the forget registry immediately, so an
/// in-flight explicit save of the fact is invalidated even before any
/// deletion happens. EZForgetMemoryMatching registers as part of the
/// delete; the confirmation gate calls this up front, because the user
/// may take time to decide and the fact must not resurrect meanwhile.
void EZRegisterForgetNeedle(NSString *text);

/// Removes `text`'s needle from the forget registry — the rollback the
/// gate runs when the user declines a forget, so the state ends up
/// exactly as it was before the request: nothing deleted, nothing
/// blocked.
void EZUnregisterForgetNeedle(NSString *text);

/// Concludes a forget request for `text` by resolving any save the
/// forget HELD back while the user decided (see EZCreateExplicitMemory:
/// a save invalidated by a registered needle is now held, not dropped).
/// forgotten=YES discards the held saves — confirmed forgets, and
/// forgets that matched nothing stored (no prompt ever appears for
/// those, so they conclude as confirmed). forgotten=NO appends each
/// held save to its store through the normal append path, restoring
/// exactly what the user chose to keep. Held saves live only in
/// memory: if the app exits before resolution they are lost, exactly
/// as the old drop behaved.
void EZResolveForgetNeedle(NSString *text, BOOL forgotten);

/// ── Important memories (Memory Summary) ──────────────────────────────
/// Facts saved through the chat memory tool live in their own store
/// (ezui_important_memories.json), separate from the automatic per-turn
/// summaries in ezui_memory.json: they are the user's standing "always
/// remember this" list, shown and edited on the Settings → Memory
/// Summary screen, and injected into every chat send as a block.

/// Full path to the important-memories store file.
NSString *EZImportantMemoryGetPath(void);

/// One-time migration: moves every summaries entry carrying an
/// `explicitFact` (saved by the memory tool before the stores split)
/// into the important store, preserving order and all keys. Guarded by
/// a defaults flag; safe to call repeatedly — the store functions run
/// it automatically before first use.
void EZMigrateExplicitMemoriesIfNeeded(void);

/// The always-in-context block for outgoing chat sends: a header line
/// plus one "- <fact>" line per stored fact, oldest first. nil when
/// the important store is empty.
NSString * _Nullable EZImportantMemoryContextBlock(void);

/// All important-memory entries in file order (oldest first).
NSArray<NSDictionary *> *EZImportantMemoryLoadAll(void);

/// Appends a fact (trimmed; empty facts and identical duplicates are
/// refused, mirroring EZCreateExplicitMemory).
void EZImportantMemoryAddFact(NSString *fact);

/// Replaces the fact at `index`, updating both its summary and
/// explicitFact text; the original timestamp is kept. Out-of-range
/// indices and empty replacements are no-ops.
void EZImportantMemoryReplaceFactAtIndex(NSUInteger index, NSString *newFact);

/// Removes the fact at `index`. Out-of-range indices are a no-op.
void EZImportantMemoryDeleteAtIndex(NSUInteger index);

NSString *loadMemoryContext(NSInteger maxEntries);
NSArray<NSDictionary *> *EZMemoryLoadAll(void);
NSString *EZThreadSearchMemory(NSString *query, NSString *apiKey);
NSString *EZThreadSearchMemoryInChat(NSString *query, NSString *apiKey, NSString * _Nullable chatKey);
BOOL clearMemoryLog(void);

NSString *EZThreadStoreDir(void);
void EZThreadSave(EZChatThread *thread, void (^ _Nullable completion)(BOOL success));
/// Renames a saved thread in place: loads it, replaces title and
/// displayText, and writes it back WITHOUT touching updatedAt, so a
/// rename does not jump the thread to the top of Recent Chats.
/// completion (main thread) reports whether the write landed; an empty
/// or whitespace-only name is refused.
void EZThreadRename(NSString *threadID, NSString *newTitle,
                    void (^ _Nullable completion)(BOOL success));
/// YES when a title is an internal placeholder (prompt wrapper or an
/// "Attachment: <UUID>" filename) rather than a name anyone chose.
BOOL EZThreadTitleIsInternalPlaceholder(NSString * _Nullable title);
/// Title derived from a first user message: whitespace collapsed to one
/// line, then cut at a word boundary (never mid-word or mid-character)
/// with an ellipsis when it runs long.
NSString *EZThreadDerivedTitle(NSString * _Nullable text);
EZChatThread * _Nullable EZThreadLoad(NSString *threadID);
NSArray<EZChatThread *> *EZThreadList(void);
BOOL EZThreadDelete(NSString *threadID);
NSArray<NSDictionary *> * _Nullable EZThreadLoadContext(NSString *threadID, NSInteger tokenBudget);

NSString * _Nullable EZAttachmentSave(NSData *data, NSString *fileName);
NSString * _Nullable EZAttachmentPath(NSString *savedFileName);
// Image-only storage. Gallery uploads, generations, and edits belong here,
// never in EZAttachments.
NSString *EZPhotoGalleryDirectory(void);
NSString * _Nullable EZPhotoGallerySave(NSData *data, NSString *fileName);
/// Same save, with the item's origin ("generated", "edited", or "attached")
/// recorded in the gallery manifest for the default folders. The plain
/// save infers the origin from the file name when it can.
NSString * _Nullable EZPhotoGallerySaveWithOrigin(NSData *data, NSString *fileName,
                                                  NSString * _Nullable origin);
/// Best-effort origin from a gallery file name alone, or nil when the name
/// says nothing. Used for items saved before origins were recorded.
NSString * _Nullable EZGalleryOriginForFileName(NSString *fileName);
NSString * _Nullable EZPhotoGalleryPath(NSString *savedFileName);
// Loads an image file for display. GIF files come back as an animated
// image (frames and timing decoded via ImageIO); every other format
// loads as a normal still. Use this wherever a saved image is shown —
// chat grids, the gallery, full-screen views — so generated GIFs play
// instead of sitting on their first frame.
UIImage * _Nullable EZImageFromFilePath(NSString *path);
// Same, with decoded frames capped to maxDimension pixels on the long
// edge (0 = no explicit cap). Grid/thumbnail callers pass a small cap so
// a screenful of full-size images — or one many-frame GIF, whose frames
// all stay decoded in an animated UIImage — cannot stack up gigabytes.
UIImage * _Nullable EZImageFromFilePathWithMaxDimension(NSString *path, CGFloat maxDimension);
// YES when the file's bytes are a GIF with more than one frame, whatever
// its filename says. Export paths check this so an animated GIF leaves
// the app as a GIF instead of a flattened still.
BOOL EZFileIsAnimatedGIF(NSString * _Nullable path);
// Activity item for sharing the file at path. Animated GIFs come back as
// an item source vending the original bytes under the GIF type (a bare
// file URL lets some extensions infer a still from the first frame, and
// a UIImage always flattens to one frame); anything else is its file URL.
id _Nullable EZShareItemForFilePath(NSString * _Nullable path);
// Copies the image file to the pasteboard. Animated GIFs copy as GIF
// data so pasting keeps the animation; stills copy as images.
BOOL EZCopyImageFileToPasteboard(NSString * _Nullable path);

NSString *EZHelperStats(void);

NSString * _Nullable EZCallHelperModel(NSString *systemPrompt,
                                       NSString *userMessage,
                                       NSString *apiKey,
                                       NSInteger maxTokens);

NS_ASSUME_NONNULL_END
