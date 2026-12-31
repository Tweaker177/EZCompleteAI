#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Stack of tappable GitHub link-preview cards, shared by chat bubbles
/// and memory cards so a GitHub link gets its own block in both places.
/// Presentation only: no GitHub token is sent to Link Presentation, so
/// private pages may show the fallback card.
@interface EZGitHubLinkPreviewsView : UIView
@property (nonatomic, readonly) BOOL hasPreviews;
/// Extracts deduplicated https://github.com links from text.
- (void)configureWithText:(nullable NSString *)text
           preferredWidth:(CGFloat)preferredWidth;
/// preferredWidth 0 fills the available width (memory cards); chat
/// passes its card width.
- (void)configureWithURLs:(NSArray<NSURL *> *)urls
           preferredWidth:(CGFloat)preferredWidth;
- (void)clearPreviews;
@end

@interface EZBubbleCell : UITableViewCell <UIGestureRecognizerDelegate>
- (void)configureWithText:(NSString *)text isUser:(BOOL)isUser;
- (void)configureWithText:(NSString *)text
                   isUser:(BOOL)isUser
                timestamp:(nullable NSString *)timestamp
                  chatKey:(nullable NSString *)chatKey
                 threadID:(nullable NSString *)threadID;
/// Tapback-style reaction badge on the bubble (nil hides it). Set on
/// every configure pass so reused cells never keep a stale reaction.
- (void)setReactionEmoji:(nullable NSString *)emoji;
/// Play/pause button shown next to a chat-TTS bubble (nil-safe: hidden
/// unless the view controller marks the row as spoken). Set on every
/// configure pass, like the reaction badge. The tap block receives the
/// cell so the owner can resolve the row at tap time (reuse-safe).
@property (nonatomic, copy, nullable) void (^ttsButtonTapped)(EZBubbleCell *cell);
- (void)setTTSPlaybackVisible:(BOOL)visible playing:(BOOL)playing;
/// Play/pause button shown next to a chat sound bubble (a sound the
/// create_sound tool made). Same contract as the TTS button; a row
/// shows at most one of the two, since a turn is never both.
@property (nonatomic, copy, nullable) void (^soundButtonTapped)(EZBubbleCell *cell);
- (void)setSoundPlaybackVisible:(BOOL)visible playing:(BOOL)playing;
@end

NS_ASSUME_NONNULL_END
