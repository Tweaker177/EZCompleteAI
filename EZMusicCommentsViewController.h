// EZMusicCommentsViewController.h
// EZCompleteUI
//
// Purpose:
//   The comment thread for one track, opened from the full-screen
//   player's bottom-left button. One system covers both kinds of
//   track the player can show:
//     - "community": a Featured song; songID is its community_songs
//       id and the thread is public — anyone who can play the song
//       can read and post.
//     - "entry": one of the player's own library songs; songID is its
//       music_entries id. Only the owner can reach those, so the
//       thread is effectively private to them.
//   All traffic goes through ez-community-music (EZMusicService),
//   which resolves each commenter's display name server-side.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface EZMusicCommentsViewController : UIViewController

/// "community" or "entry" — see the header note.
@property (nonatomic, copy) NSString *songSource;
/// community_songs.id or music_entries.id, matching songSource.
@property (nonatomic, copy) NSString *songID;
/// Shown as the screen title when set.
@property (nonatomic, copy, nullable) NSString *trackTitle;

@end

NS_ASSUME_NONNULL_END
