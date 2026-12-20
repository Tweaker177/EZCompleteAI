// EZMusicService.h
// EZCompleteUI v1.1
//
// Purpose:
//   Network client for the ez-music Supabase Edge Function (ElevenLabs
//   text-to-music). It contains no pricing, no API keys and no billing logic:
//   the server decides what a song costs, charges coins, generates the audio
//   and stores it. This class only sends what the user picked and reports
//   what the server says, so a modified app cannot change a price.
//
//   Songs are generated in the background on the server. -startGeneration...
//   returns as soon as coins are reserved, and -pollGenerationWithID:... checks
//   progress until every variant is finished. If the app is closed mid-way,
//   the song still finishes and shows up in -fetchLibrary... next launch.
//
//   Networking behavior handled here so view controllers don't have to:
//     - Attaches a valid (refreshed if needed) access token to every request.
//     - Retries dropped connections and 502/503/504 responses. This is safe
//       for generation because every request carries a generation ID the server
//       uses to avoid charging twice.
//     - Retries once on HTTP 401 after refreshing the session.
//     - Always calls completion blocks on the main queue.
//
// Changes from v1.0:
//   - Documented that the library paging cursor is inclusive, so callers must
//     de-duplicate by entry id (first used by EZMusicViewController).
//
// v1.0:
//   - Initial version.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString * const EZMusicServiceErrorDomain;

/// userInfo key holding the server's machine-readable error code, for example
/// "insufficient_coins", "too_many_active" or "prompt_rejected".
extern NSString * const EZMusicServiceServerCodeKey;

typedef NS_ENUM(NSInteger, EZMusicServiceErrorCode) {
    EZMusicServiceErrorNotSignedIn   = 1,
    EZMusicServiceErrorNetwork       = 2,
    EZMusicServiceErrorServer        = 3,   // The server rejected or failed the request.
    EZMusicServiceErrorBadResponse   = 4,   // The reply was not the JSON we expected.
    EZMusicServiceErrorPollTimedOut  = 5,
    EZMusicServiceErrorInvalidInput  = 6,
};

/// Handle returned by polling so the screen can stop checking when it goes away.
@interface EZMusicPollToken : NSObject
@property (nonatomic, readonly, getter=isCancelled) BOOL cancelled;
- (void)cancel;
@end

@interface EZMusicService : NSObject

+ (instancetype)sharedService;
- (instancetype)init NS_UNAVAILABLE;

/// Current prices and limits (coins_per_minute, min/max duration, variant limit,
/// output formats). For showing a price quote only; the server recomputes the
/// real charge on every request.
- (void)fetchConfigWithCompletion:(void (^)(NSDictionary * _Nullable config,
                                            NSError * _Nullable error))completion;

/// Sends rendered video(s) directly to the Video-to-Music route. Completion is
/// the generated audio data, ready for the gallery to mux into its MP4.
/// Priced server-side like a song (music_config coins per minute of
/// video, reserved before the provider call, refunded on failure); the
/// finished track also lands in the user's AI Music library.
- (void)generateMusicForVideoURLs:(NSArray<NSURL *> *)videoURLs
                       description:(nullable NSString *)description
                        completion:(void (^)(NSData * _Nullable audioData, NSError * _Nullable error))completion;

/// Reserves coins and starts generation. Provide either `prompt` or `compositionPlan`.
/// For prompt mode `durationSeconds` is required; for a plan the server sums the
/// section durations. On success `entries` holds one dictionary per variant with
/// entry_id, variant_index and status, and `balance` is the user's new coin
/// balance (also applied to EZEntitlementManager).
- (void)startGenerationWithPrompt:(nullable NSString *)prompt
                  compositionPlan:(nullable NSDictionary *)compositionPlan
                            title:(nullable NSString *)title
                  durationSeconds:(NSInteger)durationSeconds
                     variantCount:(NSInteger)variantCount
                forceInstrumental:(BOOL)forceInstrumental
                       completion:(void (^)(NSString * _Nullable generationID,
                                            NSArray<NSDictionary *> * _Nullable entries,
                                            NSInteger balance,
                                            NSError * _Nullable error))completion;

/// As above, with optional written lyrics and a local audio reference.  `referenceMode`
/// is either `style` (make new music guided by it) or `source` (keep the clip in
/// the result and compose after it).  The audio is sent only to our authenticated
/// music function; the ElevenLabs key never reaches the app.
- (void)startGenerationWithPrompt:(NSString *)prompt
                            lyrics:(nullable NSString *)lyrics
                      referenceURL:(nullable NSURL *)referenceURL
                     referenceMode:(nullable NSString *)referenceMode
                            title:(nullable NSString *)title
                  durationSeconds:(NSInteger)durationSeconds
                     variantCount:(NSInteger)variantCount
                forceInstrumental:(BOOL)forceInstrumental
                       completion:(void (^)(NSString * _Nullable generationID,
                                            NSArray<NSDictionary *> * _Nullable entries,
                                            NSInteger balance,
                                            NSError * _Nullable error))completion;

/// Checks a generation every few seconds until no variant is "pending". `progress`
/// is called after every successful check with the latest entry dictionaries.
/// `completion` receives the final entries (some may be "failed"; failed variants
/// were already refunded by the server) or an error if checking kept failing or
/// the overall wait limit passed.
- (EZMusicPollToken *)pollGenerationWithID:(NSString *)generationID
                                  progress:(nullable void (^)(NSArray<NSDictionary *> *entries))progress
                                completion:(void (^)(NSArray<NSDictionary *> * _Nullable entries,
                                                     NSError * _Nullable error))completion;

/// Newest-first library page. Pass the last entry's created_at as `before` to page.
/// The cursor is inclusive (the server uses <=) so rows that share a timestamp are
/// never skipped; the next page can therefore repeat the last row or two, and the
/// caller must de-duplicate by entry id.
- (void)fetchLibraryBefore:(nullable NSString *)beforeTimestamp
                     limit:(NSInteger)limit
                completion:(void (^)(NSArray<NSDictionary *> * _Nullable entries,
                                     NSError * _Nullable error))completion;

#pragma mark - Community playlist (ez-community-music)

/// Submits one of the signed-in user's own finished songs to the
/// community curation queue. Nothing goes public on submit: the song
/// appears on the Community playlist only after the admin approves it.
/// `artistCredit` may be empty, in which case the server falls back to
/// the player's display name. There is no unshare.
- (void)submitSongToCommunity:(NSString *)entryID
                 artistCredit:(nullable NSString *)artistCredit
                       lyrics:(nullable NSString *)lyrics
                   completion:(void (^)(NSError * _Nullable error))completion;

/// Publishes one of the signed-in user's own finished songs: it becomes
/// public on their creator profile right away (no review queue — that
/// is only for Featured). `artistCredit` may be empty, in which case
/// the server falls back to the player's display name. Lyrics and the
/// on-device cover ride along the same way they do on a Featured
/// submit, since this device is the only place they live.
- (void)publishSong:(NSString *)entryID
       artistCredit:(nullable NSString *)artistCredit
             lyrics:(nullable NSString *)lyrics
         completion:(void (^)(NSError * _Nullable error))completion;

/// Makes a published song private again. The song itself stays in the
/// library and can be published again later.
- (void)unpublishSong:(NSString *)entryID
           completion:(void (^)(NSError * _Nullable error))completion;

/// Takes the owner's own song off the Featured playlist. The song
/// stays in the library, and stays published if it was published.
- (void)removeSongFromFeatured:(NSString *)entryID
                    completion:(void (^)(NSError * _Nullable error))completion;

/// The signed-in user's own publications, so the library can show the
/// right Publish / Unpublish / Remove from Featured state per song.
/// Each dictionary carries kind, id, source_entry_id (the library
/// entry it came from), title, status, visibility, featured and slug.
- (void)fetchMyPublicationsWithCompletion:(void (^)(NSArray<NSDictionary *> * _Nullable publications,
                                                     NSError * _Nullable error))completion;

/// Comments on one track. `source` is "community" (a Featured song,
/// songID = community_songs.id; the thread is public) or "entry"
/// (one of the caller's own library songs, songID = music_entries.id;
/// only the owner can reach those). Each comment dictionary carries
/// id, display_name, body, created_at and mine.
- (void)fetchCommentsForSongSource:(NSString *)source
                            songID:(NSString *)songID
                        completion:(void (^)(NSArray<NSDictionary *> * _Nullable comments,
                                             NSError * _Nullable error))completion;

/// Posts a comment and returns the stored comment (same shape as
/// fetchComments returns, with the caller's display name resolved).
- (void)postCommentForSongSource:(NSString *)source
                          songID:(NSString *)songID
                            body:(NSString *)body
                      completion:(void (^)(NSDictionary * _Nullable comment,
                                           NSError * _Nullable error))completion;

/// Deletes one of the caller's own comments.
- (void)deleteComment:(NSString *)commentID
           completion:(void (^)(NSError * _Nullable error))completion;

/// Approved community songs, newest first. Each dictionary carries id,
/// title, artist_credit, duration_ms, play_count, like_count,
/// liked_by_me and stream_url (a public streaming URL; nothing is
/// downloaded until the song is played).
- (void)fetchCommunitySongsWithCompletion:(void (^)(NSArray<NSDictionary *> * _Nullable songs,
                                                    NSError * _Nullable error))completion;

/// One like per user per song; liking again is a no-op that still
/// succeeds. There is no unlike.
- (void)likeCommunitySong:(NSString *)songID
               completion:(void (^)(NSInteger likeCount, NSError * _Nullable error))completion;

/// Counts a play (call when playback starts) and returns the stream URL
/// plus the new play count.
- (void)registerCommunityPlayForSong:(NSString *)songID
                          completion:(void (^)(NSURL * _Nullable streamURL,
                                               NSInteger playCount,
                                               NSError * _Nullable error))completion;

/// Admin only: the pending curation queue. Requires the admin secret
/// saved by the admin tools (sent as x-admin-secret next to the JWT).
- (void)fetchCommunityQueueWithAdminSecret:(NSString *)secret
                                completion:(void (^)(NSArray<NSDictionary *> * _Nullable submissions,
                                                     NSError * _Nullable error))completion;

/// Admin only: approve (copies the audio into the public bucket and the
/// song goes live) or reject (it never appears) a queued submission.
- (void)moderateCommunitySong:(NSString *)songID
                      approve:(BOOL)approve
                 adminSecret:(NSString *)secret
                   completion:(void (^)(NSError * _Nullable error))completion;

/// Admin only: one call returns the curation screen's three lists —
/// the pending queue, the songs live on the playlist, and the removed
/// songs (off the playlist, data kept, restorable).
- (void)fetchCommunityAdminListsWithAdminSecret:(NSString *)secret
                                     completion:(void (^)(NSArray<NSDictionary *> * _Nullable submissions,
                                                          NSArray<NSDictionary *> * _Nullable approved,
                                                          NSArray<NSDictionary *> * _Nullable removed,
                                                          NSError * _Nullable error))completion;

/// Admin only: take a song off the playlist. Nothing is deleted — the
/// listing, its plays and its likes are all kept; the song just stops
/// appearing and streaming, and it can be restored from the admin
/// screen (restoring is an approve). There is still no unshare for
/// submitters; this is a curation tool.
- (void)removeCommunitySong:(NSString *)songID
               adminSecret:(NSString *)secret
                 completion:(void (^)(NSError * _Nullable error))completion;

/// Admin only: persist the playlist order after a drag — the full
/// ordered id list of the live songs; each song's position becomes
/// the order users see.
- (void)reorderCommunitySongs:(NSArray<NSString *> *)orderedSongIDs
                  adminSecret:(NSString *)secret
                   completion:(void (^)(NSError * _Nullable error))completion;

/// Admin only: publish a live song's stored cover — the private cover
/// is copied into the public bucket so the song shows its art without
/// another approval round. Fails when the song has no cover on file.
- (void)publishCommunityArtForSong:(NSString *)songID
                       adminSecret:(NSString *)secret
                        completion:(void (^)(NSString * _Nullable imageURL,
                                             NSError * _Nullable error))completion;

#pragma mark - Community TTS (ez-community-music)

/// Submits one of the signed-in user's own TTS clips to the Featured
/// TTS curation queue. TTS clips live only on this device, so unlike a
/// song share the audio bytes themselves ride in the payload (25 MB
/// max, enforced server-side). `clipUUID` is the clip's manifest uuid
/// and dedupes re-shares of the same clip. Nothing goes public on
/// submit: the clip appears on the Featured TTS playlist only after
/// the admin approves it.
- (void)submitTTSClipWithTitle:(NSString *)title
                  artistCredit:(nullable NSString *)artistCredit
                     voiceName:(nullable NSString *)voiceName
                          text:(nullable NSString *)text
                    durationMs:(NSInteger)durationMs
                      clipUUID:(nullable NSString *)clipUUID
                     audioData:(NSData *)audioData
                 fileExtension:(NSString *)fileExtension
                    completion:(void (^)(NSError * _Nullable error))completion;

/// Approved Featured TTS clips, playlist order. Each dictionary
/// carries id, title, artist_credit, voice_name, text, duration_ms,
/// play_count, like_count, liked_by_me and stream_url.
- (void)fetchCommunityTTSWithCompletion:(void (^)(NSArray<NSDictionary *> * _Nullable clips,
                                                  NSError * _Nullable error))completion;

/// One like per user per clip; liking again is a no-op that still
/// succeeds. There is no unlike.
- (void)likeCommunityTTS:(NSString *)ttsID
              completion:(void (^)(NSInteger likeCount, NSError * _Nullable error))completion;

/// Counts a play (call when playback starts) and returns the stream
/// URL plus the new play count.
- (void)registerCommunityTTSPlay:(NSString *)ttsID
                      completion:(void (^)(NSURL * _Nullable streamURL,
                                               NSInteger playCount,
                                               NSError * _Nullable error))completion;

/// Admin only: the Featured TTS curation screen's three lists — the
/// pending queue (with short-lived preview URLs), the clips live on
/// the playlist, and the removed clips.
- (void)fetchCommunityTTSAdminListsWithAdminSecret:(NSString *)secret
                                        completion:(void (^)(NSArray<NSDictionary *> * _Nullable submissions,
                                                             NSArray<NSDictionary *> * _Nullable approved,
                                                             NSArray<NSDictionary *> * _Nullable removed,
                                                             NSError * _Nullable error))completion;

/// Admin only: approve (publishes the clip's audio and lists it;
/// approving a removed clip restores it) or reject a queued clip.
- (void)moderateCommunityTTS:(NSString *)ttsID
                     approve:(BOOL)approve
                 adminSecret:(NSString *)secret
                  completion:(void (^)(NSError * _Nullable error))completion;

/// Admin only: take a clip off the playlist. Nothing is deleted; the
/// clip can be restored from the admin screen (restoring is an
/// approve).
- (void)removeCommunityTTS:(NSString *)ttsID
               adminSecret:(NSString *)secret
                completion:(void (^)(NSError * _Nullable error))completion;

#pragma mark - Featured Sounds (ez-community-music)

/// Submits one of the signed-in user's own sounds to the Featured
/// Sounds curation queue. Sounds live only on this device, so the
/// audio bytes ride in the payload (25 MB max, server-enforced).
/// `clipUUID` is the sound's manifest uuid and dedupes re-shares.
/// Nothing goes public on submit: the sound joins the library only
/// after the admin approves it.
- (void)submitSoundWithTitle:(NSString *)title
                      prompt:(nullable NSString *)prompt
                        tags:(nullable NSArray<NSString *> *)tags
                artistCredit:(nullable NSString *)artistCredit
                  durationMs:(NSInteger)durationMs
                    clipUUID:(nullable NSString *)clipUUID
                   audioData:(NSData *)audioData
               fileExtension:(NSString *)fileExtension
                  completion:(void (^)(NSError * _Nullable error))completion;

/// The public library: approved sounds with short-lived preview URLs,
/// plus the current download price and whether the signed-in user is
/// a subscriber (subscribers download free). Each sound dictionary
/// carries owned_by_me so owned sounds show as free re-downloads.
- (void)fetchFeaturedSoundsWithCompletion:(void (^)(NSArray<NSDictionary *> * _Nullable sounds,
                                                     NSInteger priceCoins,
                                                     BOOL subscriber,
                                                     NSError * _Nullable error))completion;

/// Counts a preview play of a library sound.
- (void)registerFeaturedSoundPreview:(NSString *)soundID
                          completion:(void (^)(NSInteger previewCount, NSError * _Nullable error))completion;

/// Downloads a library sound. The server enforces the price: active
/// subscribers and previous buyers are charged nothing; everyone else
/// pays the library price in coins (402 error when the balance is
/// short). On success the completion gets a short-lived signed URL
/// for the actual audio file, the coins charged (0 when free) and the
/// balance after any charge.
- (void)downloadFeaturedSound:(NSString *)soundID
                   completion:(void (^)(NSURL * _Nullable downloadURL,
                                          NSInteger chargedCoins,
                                          NSInteger balance,
                                          NSError * _Nullable error))completion;

/// Admin only: the Featured Sounds curation lists — pending queue
/// (with preview URLs), live library, removed sounds.
- (void)fetchFeaturedSoundAdminListsWithAdminSecret:(NSString *)secret
                                         completion:(void (^)(NSArray<NSDictionary *> * _Nullable submissions,
                                                              NSArray<NSDictionary *> * _Nullable approved,
                                                              NSArray<NSDictionary *> * _Nullable removed,
                                                              NSError * _Nullable error))completion;

/// Admin only: approve (lists the sound; approving a removed sound
/// restores it) or reject a queued sound.
- (void)moderateFeaturedSound:(NSString *)soundID
                      approve:(BOOL)approve
                  adminSecret:(NSString *)secret
                   completion:(void (^)(NSError * _Nullable error))completion;

/// Admin only: take a sound out of the library. Nothing is deleted;
/// restoring is an approve.
- (void)removeFeaturedSound:(NSString *)soundID
                adminSecret:(NSString *)secret
                 completion:(void (^)(NSError * _Nullable error))completion;

#pragma mark - Song lyrics (ez-community-music)

/// Saves manually added/edited lyrics to the song's Featured row.
/// Name the song by its community id (`songID`, when playing from the
/// Featured playlist) or by the owner's library entry id (`entryID` —
/// the server resolves it through the share record). Only the song's
/// submitter may edit; pass the admin secret as well when this device
/// holds it (the admin curates). `updated` is NO, without an error,
/// when an entry id was never shared — the lyrics still save locally.
- (void)updateLyricsForSongID:(nullable NSString *)songID
                      entryID:(nullable NSString *)entryID
                       lyrics:(NSString *)lyrics
                  adminSecret:(nullable NSString *)secret
                   completion:(void (^)(BOOL updated, NSError * _Nullable error))completion;

/// Short-lived signed URL for playback, or for saving the file when `forDownload` is YES.
- (void)fetchPlaybackURLForEntryID:(NSString *)entryID
                       forDownload:(BOOL)forDownload
                        completion:(void (^)(NSURL * _Nullable url,
                                             NSError * _Nullable error))completion;

- (void)setFavorite:(BOOL)isFavorite
         forEntryID:(NSString *)entryID
         completion:(void (^)(NSError * _Nullable error))completion;

/// Renames an entry. Backed by ez-music's "rename" action.
- (void)renameEntryID:(NSString *)entryID
              toTitle:(NSString *)title
           completion:(void (^)(NSError * _Nullable error))completion;

/// Deletes a finished or failed entry and its audio file.
- (void)deleteEntryID:(NSString *)entryID
           completion:(void (^)(NSError * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
